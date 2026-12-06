import 'dart:io';
import 'dart:isolate';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../errors/blink_error.dart';
import '../migration/migration_log_store.dart';
import '../migration/migration_models.dart';
import '../models/blink_models.dart';
import '../vault/vault_schema.dart';
import 'file_vault_layout.dart';
import 'file_vault_meta.dart';
import 'file_vault_models.dart';
import 'path_rules.dart' as path_rules;

/// Lightweight descriptor of an already-registered vault used for pure-Dart
/// path deduplication and overlap validation (`INV-02`, `INV-06`).
@immutable
final class RegisteredVaultRef {
  const RegisteredVaultRef({
    required this.id,
    required this.path,
    this.vaultId,
    this.displayName,
  });

  /// Stable client registry identifier.
  final String id;

  /// On-disk vault root directory path.
  final String path;

  /// Optional `vault_id` cached from `vault.json`.
  final String? vaultId;

  /// Optional user-facing display label.
  final String? displayName;
}

/// Relationship between two canonicalized vault directory paths.
enum VaultPathOverlapKind {
  /// Disjoint directories.
  none,

  /// Both paths resolve to the exact same directory.
  samePath,

  /// Candidate directory sits inside an existing registered vault directory.
  insideExisting,

  /// Candidate directory contains an existing registered vault directory.
  containsExisting,
}

/// Honest read-only classification of a candidate or registered vault directory
/// (`INV-06`, `INV-07`, `INV-11`).
enum VaultInspectionStatus {
  /// Valid format 2 file-native vault matching `expectedChannel`.
  readyFormat2,

  /// Valid format 1 database vault matching `expectedChannel`.
  readyFormat1,

  /// Directory exists and is readable, with no `vault.json` and no `.blink/`
  /// or format 1 `db/blink.db` (eligible for initializing a new vault).
  emptyOrUnregistered,

  /// Directory does not exist on disk (or its drive/volume is unmounted).
  directoryMissing,

  /// Directory exists (or path points to a non-directory) and cannot be read.
  directoryUnreadable,

  /// Vault internal structure exists without a root `vault.json`.
  vaultJsonMissing,

  /// `vault.json` is malformed JSON or has invalid field types (left untouched).
  vaultJsonInvalid,

  /// `vault.json` belongs to the opposite BLINK channel (`INV-06`).
  channelMismatch,

  /// `format_version` or `schema_version` exceeds what this build supports.
  requiresNewerBlink,

  /// `.blink/migration.json` reports an unfinished `committing`/`rolling_back`.
  migrationInProgress,

  /// Internal SQLite `vault_meta` identity disagrees with root `vault.json`.
  dbIdentityMismatch,

  /// Directory sits inside an ancestor vault or contains a descendant vault.
  nestedVaultConflict,

  /// Unexpected filesystem or SQLite I/O failure.
  ioError,
}

/// Read-only inspection snapshot of a vault directory (`INV-01`, `INV-11`).
@immutable
final class VaultInspectionResult {
  const VaultInspectionResult({
    required this.directory,
    required this.canonicalPath,
    required this.status,
    this.probe,
    this.vaultId,
    this.channel,
    this.formatVersion,
    this.schemaVersion,
    this.hasInternalDir = false,
    this.hasMainDb = false,
    this.hasRulesFile = false,
    this.errorCode,
    this.diagnosticCode,
    this.errorMessage,
    this.conflictingPath,
  });

  final Directory directory;
  final String canonicalPath;
  final VaultInspectionStatus status;
  final VaultJsonProbe? probe;
  final String? vaultId;
  final BlinkChannel? channel;
  final int? formatVersion;
  final int? schemaVersion;
  final bool hasInternalDir;
  final bool hasMainDb;
  final bool hasRulesFile;
  final BlinkErrorCode? errorCode;
  final String? diagnosticCode;
  final String? errorMessage;
  final String? conflictingPath;

  bool get isReady =>
      status == VaultInspectionStatus.readyFormat2 ||
      status == VaultInspectionStatus.readyFormat1;

  bool get isFormat2 => status == VaultInspectionStatus.readyFormat2;

  bool get isFormat1 => status == VaultInspectionStatus.readyFormat1;
}

/// Complete registration validation outcome combining registry overlap checks,
/// bidirectional nested-vault disk guards (`INV-06`), and read-only inspection.
@immutable
final class VaultRegistrationValidation {
  const VaultRegistrationValidation({
    required this.isValid,
    required this.inspection,
    this.overlapKind = VaultPathOverlapKind.none,
    this.conflictingVaultId,
    this.conflictingPath,
    this.errorCode,
    this.diagnosticCode,
    this.errorMessage,
  });

  final bool isValid;
  final VaultInspectionResult inspection;
  final VaultPathOverlapKind overlapKind;
  final String? conflictingVaultId;
  final String? conflictingPath;
  final BlinkErrorCode? errorCode;
  final String? diagnosticCode;
  final String? errorMessage;
}

/// Pure-Dart multi-vault path canonicalization, bidirectional nested-vault
/// guard, channel probe, and registration validator (`INV-02`, `INV-06`, `INV-11`).
///
/// Every method is strictly read-only: it NEVER creates directories, creates or
/// renames `vault.json`, or creates SQLite WAL/SHM sidecars.
abstract final class VaultDirectoryValidator {
  static const int defaultDescendantMaxDepth = 12;
  static const int defaultDescendantMaxDirs = 50000;

  /// Canonicalizes [rawPath] into an absolute, symlink-resolved (up to the
  /// deepest existing ancestor), separator-normalized key suitable for
  /// cross-platform overlap comparisons.
  ///
  /// On case-insensitive platforms (`Windows` / `macOS` by default), applies
  /// Unicode NFC + locale-independent CaseFolding C+F via
  /// `path_rules.canonicalKey`.
  static String canonicalizeDirectoryPath(
    String rawPath, {
    bool? caseInsensitive,
  }) {
    final stripped = path_rules.stripExtendedLengthPrefix(rawPath);
    if (stripped.trim().isEmpty) {
      return '';
    }
    final resolved = _resolveAbsoluteWithBestEffortSymlinks(stripped);
    final trimmed = _trimTrailingSeparators(resolved);
    final ci = caseInsensitive ?? (Platform.isWindows || Platform.isMacOS);
    return ci ? path_rules.canonicalKey(trimmed) : trimmed;
  }

  /// Compares two directory paths on segment boundaries after canonicalization.
  static VaultPathOverlapKind compareDirectoryPaths(
    String candidatePath,
    String existingPath, {
    bool? caseInsensitive,
  }) {
    final candidate = canonicalizeDirectoryPath(
      candidatePath,
      caseInsensitive: caseInsensitive,
    );
    final existing = canonicalizeDirectoryPath(
      existingPath,
      caseInsensitive: caseInsensitive,
    );
    if (candidate.isEmpty || existing.isEmpty) {
      return VaultPathOverlapKind.none;
    }
    if (candidate == existing) {
      return VaultPathOverlapKind.samePath;
    }
    if (_isStrictDescendant(candidate, existing)) {
      return VaultPathOverlapKind.insideExisting;
    }
    if (_isStrictDescendant(existing, candidate)) {
      return VaultPathOverlapKind.containsExisting;
    }
    return VaultPathOverlapKind.none;
  }

  /// Checks whether [candidatePath] duplicates, sits inside, or contains any
  /// entry in [existing] (optionally skipping [ignoreId]).
  static ({VaultPathOverlapKind kind, RegisteredVaultRef? conflict})
  checkOverlap(
    String candidatePath,
    Iterable<RegisteredVaultRef> existing, {
    String? ignoreId,
    bool? caseInsensitive,
  }) {
    for (final entry in existing) {
      if (ignoreId != null && entry.id == ignoreId) {
        continue;
      }
      final kind = compareDirectoryPaths(
        candidatePath,
        entry.path,
        caseInsensitive: caseInsensitive,
      );
      if (kind != VaultPathOverlapKind.none) {
        return (kind: kind, conflict: entry);
      }
    }
    return (kind: VaultPathOverlapKind.none, conflict: null);
  }

  /// Walks ancestor directories of [candidateDir] (both the logical parent
  /// chain and the symlink-resolved parent chain) and returns the first
  /// ancestor containing a `vault.json` with [VaultJsonProbe.marksVaultRoot],
  /// or `null` when none exists (`INV-06`).
  static Future<String?> findAncestorVaultRoot(Directory candidateDir) async {
    final raw = path_rules.stripExtendedLengthPrefix(candidateDir.path);
    if (raw.trim().isEmpty) {
      return null;
    }
    final logicalAbs = _trimTrailingSeparators(p.normalize(p.absolute(raw)));
    final resolvedAbs = _trimTrailingSeparators(
      _resolveAbsoluteWithBestEffortSymlinks(raw),
    );
    final chains = <String>[
      logicalAbs,
      if (resolvedAbs != logicalAbs) resolvedAbs,
    ];
    final visited = <String>{};
    for (final start in chains) {
      var previous = start;
      var current = _trimTrailingSeparators(p.dirname(previous));
      while (current != previous) {
        final key = Platform.isWindows || Platform.isMacOS
            ? path_rules.canonicalKey(current)
            : current;
        if (visited.add(key)) {
          final vaultJson = File(
            path_rules.toExtendedLengthPath(
              p.join(current, FileVaultLayout.vaultJsonFileName),
            ),
          );
          final probe = await FileVaultMetaStore.probe(vaultJson);
          if (probe.marksVaultRoot) {
            return current;
          }
        }
        previous = current;
        current = _trimTrailingSeparators(p.dirname(previous));
      }
    }
    return null;
  }

  /// Searches subdirectories below [candidateDir] (never following symlinks or
  /// junctions on descendants, `INV-12`) in a background isolate and returns
  /// the absolute path of the first nested directory containing a `vault.json`
  /// with [VaultJsonProbe.marksVaultRoot], or `null` when none is found
  /// (`INV-06`).
  ///
  /// Resolves symlinks and Windows directory junctions on [candidateDir] itself
  /// first so a symlinked root cannot bypass the descendant nested-vault guard.
  /// Does NOT inspect [candidateDir] itself; only strict descendants.
  static Future<String?> findDescendantVaultRoot(
    Directory candidateDir, {
    int maxDepth = defaultDescendantMaxDepth,
    int maxDirsVisited = defaultDescendantMaxDirs,
  }) async {
    final raw = path_rules.stripExtendedLengthPrefix(candidateDir.path);
    if (raw.trim().isEmpty) {
      return null;
    }
    final resolvedAbs = _trimTrailingSeparators(
      _resolveAbsoluteWithBestEffortSymlinks(raw),
    );
    final resolvedIo = path_rules.toExtendedLengthPath(resolvedAbs);
    final type = _safeEntityTypeSync(resolvedIo, followLinks: true);
    if (type != FileSystemEntityType.directory) {
      return null;
    }
    return Isolate.run<String?>(
      () => _findDescendantVaultRootSync(
        resolvedAbs,
        maxDepth: maxDepth,
        maxDirsVisited: maxDirsVisited,
      ),
    );
  }

  /// Strictly read-only inspection of [dir] against [expectedChannel].
  ///
  /// Never creates directories, writes `vault.json`, renames corrupt files, or
  /// creates SQLite WAL/SHM sidecars (`INV-01`, `INV-07`, `INV-11`).
  static Future<VaultInspectionResult> inspect(
    Directory dir, {
    required BlinkChannel expectedChannel,
    bool checkAncestors = true,
    bool checkDescendants = false,
    bool checkDbIdentity = false,
    bool? caseInsensitive,
  }) async {
    final raw = path_rules.stripExtendedLengthPrefix(dir.path);
    final normalizedDir = Directory(
      raw.trim().isEmpty ? '' : p.normalize(p.absolute(raw)),
    );
    final canonical = canonicalizeDirectoryPath(
      raw,
      caseInsensitive: caseInsensitive,
    );

    if (raw.trim().isEmpty) {
      return VaultInspectionResult(
        directory: normalizedDir,
        canonicalPath: canonical,
        status: VaultInspectionStatus.directoryMissing,
        errorCode: BlinkErrorCode.invalidArgument,
        diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
        errorMessage: 'Vault path must not be empty',
      );
    }

    final rootIo = path_rules.toExtendedLengthPath(normalizedDir.path);
    final rootType = _safeEntityTypeSync(rootIo, followLinks: true);
    if (rootType == FileSystemEntityType.notFound) {
      return VaultInspectionResult(
        directory: normalizedDir,
        canonicalPath: canonical,
        status: VaultInspectionStatus.directoryMissing,
        errorCode: BlinkErrorCode.ioError,
        diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
        errorMessage: 'Vault folder is missing or its volume is not mounted',
      );
    }
    if (rootType != FileSystemEntityType.directory) {
      return VaultInspectionResult(
        directory: normalizedDir,
        canonicalPath: canonical,
        status: VaultInspectionStatus.directoryUnreadable,
        errorCode: BlinkErrorCode.ioError,
        diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
        errorMessage: 'Vault path is not a directory',
      );
    }

    // Confirm the directory itself is readable (catches permission denied or
    // offline network shares without mutating anything).
    try {
      await Directory(rootIo).list(followLinks: false).take(1).drain<void>();
    } on FileSystemException catch (error) {
      return VaultInspectionResult(
        directory: normalizedDir,
        canonicalPath: canonical,
        status: VaultInspectionStatus.directoryUnreadable,
        errorCode: BlinkErrorCode.ioError,
        diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
        errorMessage: 'Vault folder cannot be read: $error',
      );
    }

    final layout = FileVaultLayout(normalizedDir);
    final hasInternalDir =
        _safeEntityTypeSync(
          path_rules.toExtendedLengthPath(layout.internalDir.path),
        ) ==
        FileSystemEntityType.directory;
    final hasFormat2Db =
        _safeEntityTypeSync(
          path_rules.toExtendedLengthPath(layout.mainDbFile.path),
        ) ==
        FileSystemEntityType.file;
    final legacyMainDbFile = File(p.join(normalizedDir.path, 'db', 'blink.db'));
    final hasFormat1Db =
        _safeEntityTypeSync(
          path_rules.toExtendedLengthPath(legacyMainDbFile.path),
        ) ==
        FileSystemEntityType.file;
    final hasRulesFile =
        _safeEntityTypeSync(
          path_rules.toExtendedLengthPath(layout.rulesFile.path),
        ) ==
        FileSystemEntityType.file;

    // 1. Check unfinished migration/rollback commit before touching DB state.
    final migrationPhase = MigrationLogStore.probePhaseSync(normalizedDir);
    if (migrationPhase == MigrationPhase.committing ||
        migrationPhase == MigrationPhase.rollingBack) {
      return VaultInspectionResult(
        directory: normalizedDir,
        canonicalPath: canonical,
        status: VaultInspectionStatus.migrationInProgress,
        hasInternalDir: hasInternalDir,
        hasMainDb: hasFormat2Db || hasFormat1Db,
        hasRulesFile: hasRulesFile,
        errorCode: BlinkErrorCode.ioError,
        diagnosticCode: FileVaultDiagnosticCodes.vaultMigrationInProgress,
        errorMessage:
            'Vault has an incomplete migration (${migrationPhase!.wireValue}); '
            'open it directly to finish recovery',
      );
    }

    // 2. Optional bidirectional nested-vault checks (`INV-06`).
    if (checkAncestors) {
      final ancestor = await findAncestorVaultRoot(normalizedDir);
      if (ancestor != null) {
        return VaultInspectionResult(
          directory: normalizedDir,
          canonicalPath: canonical,
          status: VaultInspectionStatus.nestedVaultConflict,
          hasInternalDir: hasInternalDir,
          hasMainDb: hasFormat2Db || hasFormat1Db,
          hasRulesFile: hasRulesFile,
          errorCode: BlinkErrorCode.invalidArgument,
          diagnosticCode: FileVaultDiagnosticCodes.nestedVault,
          errorMessage: 'Vault folder lies inside another BLINK vault',
          conflictingPath: ancestor,
        );
      }
    }
    if (checkDescendants) {
      final descendant = await findDescendantVaultRoot(normalizedDir);
      if (descendant != null) {
        return VaultInspectionResult(
          directory: normalizedDir,
          canonicalPath: canonical,
          status: VaultInspectionStatus.nestedVaultConflict,
          hasInternalDir: hasInternalDir,
          hasMainDb: hasFormat2Db || hasFormat1Db,
          hasRulesFile: hasRulesFile,
          errorCode: BlinkErrorCode.invalidArgument,
          diagnosticCode: FileVaultDiagnosticCodes.vaultContainsNestedVault,
          errorMessage: 'Folder contains another nested BLINK vault',
          conflictingPath: descendant,
        );
      }
    }

    // 3. Probe root `vault.json` (read-only).
    final probe = await FileVaultMetaStore.probe(
      File(path_rules.toExtendedLengthPath(layout.vaultJsonFile.path)),
    );

    switch (probe.kind) {
      case VaultJsonKind.missing:
        if (hasInternalDir || hasFormat1Db) {
          return VaultInspectionResult(
            directory: normalizedDir,
            canonicalPath: canonical,
            status: VaultInspectionStatus.vaultJsonMissing,
            probe: probe,
            hasInternalDir: hasInternalDir,
            hasMainDb: hasFormat2Db || hasFormat1Db,
            hasRulesFile: hasRulesFile,
            errorCode: BlinkErrorCode.ioError,
            diagnosticCode: FileVaultDiagnosticCodes.vaultJsonMissing,
            errorMessage:
                'vault.json is missing while internal vault data exists',
          );
        }
        return VaultInspectionResult(
          directory: normalizedDir,
          canonicalPath: canonical,
          status: VaultInspectionStatus.emptyOrUnregistered,
          probe: probe,
          hasInternalDir: false,
          hasMainDb: false,
          hasRulesFile: hasRulesFile,
        );

      case VaultJsonKind.invalid:
        return VaultInspectionResult(
          directory: normalizedDir,
          canonicalPath: canonical,
          status: VaultInspectionStatus.vaultJsonInvalid,
          probe: probe,
          vaultId: probe.vaultId,
          channel: probe.channel,
          formatVersion: probe.formatVersion,
          schemaVersion: probe.schemaVersion,
          hasInternalDir: hasInternalDir,
          hasMainDb: hasFormat2Db || hasFormat1Db,
          hasRulesFile: hasRulesFile,
          errorCode: BlinkErrorCode.ioError,
          diagnosticCode: FileVaultDiagnosticCodes.vaultJsonInvalid,
          errorMessage:
              'vault.json is invalid (${probe.error}); left untouched',
        );

      case VaultJsonKind.newer:
        return VaultInspectionResult(
          directory: normalizedDir,
          canonicalPath: canonical,
          status: VaultInspectionStatus.requiresNewerBlink,
          probe: probe,
          vaultId: probe.vaultId,
          channel: probe.channel,
          formatVersion: probe.formatVersion,
          schemaVersion: probe.schemaVersion,
          hasInternalDir: hasInternalDir,
          hasMainDb: hasFormat2Db || hasFormat1Db,
          hasRulesFile: hasRulesFile,
          errorCode: BlinkErrorCode.protocolMismatch,
          diagnosticCode: FileVaultDiagnosticCodes.requiresNewerBlink,
          errorMessage:
              'Vault requires a newer BLINK (format=${probe.formatVersion})',
        );

      case VaultJsonKind.format1:
        final schemaVersion = probe.schemaVersion!;
        if (schemaVersion > currentVaultSchemaVersion) {
          return VaultInspectionResult(
            directory: normalizedDir,
            canonicalPath: canonical,
            status: VaultInspectionStatus.requiresNewerBlink,
            probe: probe,
            vaultId: probe.vaultId,
            channel: probe.channel,
            formatVersion: probe.formatVersion,
            schemaVersion: schemaVersion,
            hasInternalDir: hasInternalDir,
            hasMainDb: hasFormat1Db,
            hasRulesFile: hasRulesFile,
            errorCode: BlinkErrorCode.protocolMismatch,
            diagnosticCode: FileVaultDiagnosticCodes.requiresNewerBlink,
            errorMessage:
                'Format 1 vault requires a newer BLINK (schema=$schemaVersion)',
          );
        }
        if (probe.channel != expectedChannel) {
          return VaultInspectionResult(
            directory: normalizedDir,
            canonicalPath: canonical,
            status: VaultInspectionStatus.channelMismatch,
            probe: probe,
            vaultId: probe.vaultId,
            channel: probe.channel,
            formatVersion: probe.formatVersion,
            schemaVersion: schemaVersion,
            hasInternalDir: hasInternalDir,
            hasMainDb: hasFormat1Db,
            hasRulesFile: hasRulesFile,
            errorCode: BlinkErrorCode.channelMismatch,
            errorMessage:
                'Vault channel "${probe.channel?.wireValue}" does not match '
                'expected channel "${expectedChannel.wireValue}"',
          );
        }
        if (checkDbIdentity && hasFormat1Db) {
          final dbIssue = _verifyDbIdentityReadOnly(
            dbFile: legacyMainDbFile,
            expectedVaultId: probe.vaultId!,
            expectedChannel: expectedChannel,
            maxSchemaVersion: currentVaultSchemaVersion,
          );
          if (dbIssue != null) {
            return VaultInspectionResult(
              directory: normalizedDir,
              canonicalPath: canonical,
              status: dbIssue.status,
              probe: probe,
              vaultId: probe.vaultId,
              channel: probe.channel,
              formatVersion: probe.formatVersion,
              schemaVersion: schemaVersion,
              hasInternalDir: hasInternalDir,
              hasMainDb: true,
              hasRulesFile: hasRulesFile,
              errorCode: dbIssue.errorCode,
              diagnosticCode: dbIssue.diagnosticCode,
              errorMessage: dbIssue.message,
            );
          }
        }
        return VaultInspectionResult(
          directory: normalizedDir,
          canonicalPath: canonical,
          status: VaultInspectionStatus.readyFormat1,
          probe: probe,
          vaultId: probe.vaultId,
          channel: probe.channel,
          formatVersion: probe.formatVersion,
          schemaVersion: schemaVersion,
          hasInternalDir: hasInternalDir,
          hasMainDb: hasFormat1Db,
          hasRulesFile: hasRulesFile,
        );

      case VaultJsonKind.format2:
        final schemaVersion = probe.schemaVersion!;
        if (schemaVersion > fileVaultSchemaVersion) {
          return VaultInspectionResult(
            directory: normalizedDir,
            canonicalPath: canonical,
            status: VaultInspectionStatus.requiresNewerBlink,
            probe: probe,
            vaultId: probe.vaultId,
            channel: probe.channel,
            formatVersion: probe.formatVersion,
            schemaVersion: schemaVersion,
            hasInternalDir: hasInternalDir,
            hasMainDb: hasFormat2Db,
            hasRulesFile: hasRulesFile,
            errorCode: BlinkErrorCode.protocolMismatch,
            diagnosticCode: FileVaultDiagnosticCodes.requiresNewerBlink,
            errorMessage:
                'Vault requires a newer BLINK (schema=$schemaVersion)',
          );
        }
        if (schemaVersion < fileVaultSchemaVersion) {
          return VaultInspectionResult(
            directory: normalizedDir,
            canonicalPath: canonical,
            status: VaultInspectionStatus.vaultJsonInvalid,
            probe: probe,
            vaultId: probe.vaultId,
            channel: probe.channel,
            formatVersion: probe.formatVersion,
            schemaVersion: schemaVersion,
            hasInternalDir: hasInternalDir,
            hasMainDb: hasFormat2Db,
            hasRulesFile: hasRulesFile,
            errorCode: BlinkErrorCode.ioError,
            diagnosticCode: FileVaultDiagnosticCodes.vaultJsonInvalid,
            errorMessage:
                'format 2 vault.json has schema_version $schemaVersion < '
                '$fileVaultSchemaVersion; left untouched',
          );
        }
        if (probe.channel != expectedChannel) {
          return VaultInspectionResult(
            directory: normalizedDir,
            canonicalPath: canonical,
            status: VaultInspectionStatus.channelMismatch,
            probe: probe,
            vaultId: probe.vaultId,
            channel: probe.channel,
            formatVersion: probe.formatVersion,
            schemaVersion: schemaVersion,
            hasInternalDir: hasInternalDir,
            hasMainDb: hasFormat2Db,
            hasRulesFile: hasRulesFile,
            errorCode: BlinkErrorCode.channelMismatch,
            errorMessage:
                'Vault channel "${probe.channel?.wireValue}" does not match '
                'expected channel "${expectedChannel.wireValue}"',
          );
        }
        if (checkDbIdentity && hasFormat2Db) {
          final dbIssue = _verifyDbIdentityReadOnly(
            dbFile: layout.mainDbFile,
            expectedVaultId: probe.vaultId!,
            expectedChannel: expectedChannel,
            maxSchemaVersion: fileVaultSchemaVersion,
          );
          if (dbIssue != null) {
            return VaultInspectionResult(
              directory: normalizedDir,
              canonicalPath: canonical,
              status: dbIssue.status,
              probe: probe,
              vaultId: probe.vaultId,
              channel: probe.channel,
              formatVersion: probe.formatVersion,
              schemaVersion: schemaVersion,
              hasInternalDir: hasInternalDir,
              hasMainDb: true,
              hasRulesFile: hasRulesFile,
              errorCode: dbIssue.errorCode,
              diagnosticCode: dbIssue.diagnosticCode,
              errorMessage: dbIssue.message,
            );
          }
        }
        return VaultInspectionResult(
          directory: normalizedDir,
          canonicalPath: canonical,
          status: VaultInspectionStatus.readyFormat2,
          probe: probe,
          vaultId: probe.vaultId,
          channel: probe.channel,
          formatVersion: probe.formatVersion,
          schemaVersion: schemaVersion,
          hasInternalDir: hasInternalDir,
          hasMainDb: hasFormat2Db,
          hasRulesFile: hasRulesFile,
        );
    }
  }

  /// Validates [candidateDir] before registering an existing vault
  /// (`allowCreateNew == false`) or creating/initializing a new vault
  /// (`allowCreateNew == true`).
  ///
  /// Strictly read-only: never writes anything on disk.
  static Future<VaultRegistrationValidation> validateForRegistration({
    required Directory candidateDir,
    required BlinkChannel expectedChannel,
    required Iterable<RegisteredVaultRef> existingVaults,
    required bool allowCreateNew,
    String? ignoreRegistrationId,
    bool allowFormat1Existing = true,
    bool allowInitializePlainFolder = false,
    bool checkDbIdentity = true,
    bool? caseInsensitive,
  }) async {
    final raw = path_rules.stripExtendedLengthPrefix(candidateDir.path);
    final normalizedDir = Directory(
      raw.trim().isEmpty ? '' : p.normalize(p.absolute(raw)),
    );
    final canonical = canonicalizeDirectoryPath(
      raw,
      caseInsensitive: caseInsensitive,
    );

    if (raw.trim().isEmpty) {
      final inspection = VaultInspectionResult(
        directory: normalizedDir,
        canonicalPath: canonical,
        status: VaultInspectionStatus.directoryMissing,
        errorCode: BlinkErrorCode.invalidArgument,
        diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
        errorMessage: 'Vault path must not be empty',
      );
      return VaultRegistrationValidation(
        isValid: false,
        inspection: inspection,
        errorCode: BlinkErrorCode.invalidArgument,
        diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
        errorMessage: inspection.errorMessage,
      );
    }

    // 1. Registry overlap check (same path / inside registered / contains registered).
    final overlap = checkOverlap(
      normalizedDir.path,
      existingVaults,
      ignoreId: ignoreRegistrationId,
      caseInsensitive: caseInsensitive,
    );
    if (overlap.kind != VaultPathOverlapKind.none) {
      final conflict = overlap.conflict!;
      final diagnosticCode = overlap.kind == VaultPathOverlapKind.samePath
          ? FileVaultDiagnosticCodes.vaultPathDuplicate
          : FileVaultDiagnosticCodes.vaultPathOverlap;
      final message = switch (overlap.kind) {
        VaultPathOverlapKind.samePath =>
          'Vault folder is already registered (${conflict.displayName ?? conflict.path})',
        VaultPathOverlapKind.insideExisting =>
          'Folder lies inside an already-registered vault '
              '(${conflict.displayName ?? conflict.path})',
        VaultPathOverlapKind.containsExisting =>
          'Folder contains an already-registered vault '
              '(${conflict.displayName ?? conflict.path})',
        VaultPathOverlapKind.none => '',
      };
      final inspection = VaultInspectionResult(
        directory: normalizedDir,
        canonicalPath: canonical,
        status: VaultInspectionStatus.nestedVaultConflict,
        errorCode: BlinkErrorCode.invalidArgument,
        diagnosticCode: diagnosticCode,
        errorMessage: message,
        conflictingPath: conflict.path,
      );
      return VaultRegistrationValidation(
        isValid: false,
        inspection: inspection,
        overlapKind: overlap.kind,
        conflictingVaultId: conflict.id,
        conflictingPath: conflict.path,
        errorCode: BlinkErrorCode.invalidArgument,
        diagnosticCode: diagnosticCode,
        errorMessage: message,
      );
    }

    // 2. Disk ancestor nested-vault guard (runs even when candidateDir does not
    //    exist yet, e.g. creating a new vault inside an existing vault).
    final ancestor = await findAncestorVaultRoot(normalizedDir);
    if (ancestor != null) {
      final inspection = VaultInspectionResult(
        directory: normalizedDir,
        canonicalPath: canonical,
        status: VaultInspectionStatus.nestedVaultConflict,
        errorCode: BlinkErrorCode.invalidArgument,
        diagnosticCode: FileVaultDiagnosticCodes.nestedVault,
        errorMessage: 'Folder lies inside another BLINK vault',
        conflictingPath: ancestor,
      );
      return VaultRegistrationValidation(
        isValid: false,
        inspection: inspection,
        overlapKind: VaultPathOverlapKind.insideExisting,
        conflictingPath: ancestor,
        errorCode: BlinkErrorCode.invalidArgument,
        diagnosticCode: FileVaultDiagnosticCodes.nestedVault,
        errorMessage: inspection.errorMessage,
      );
    }

    // 3. Disk descendant nested-vault guard (forbids wrapping another vault).
    final descendant = await findDescendantVaultRoot(normalizedDir);
    if (descendant != null) {
      final inspection = VaultInspectionResult(
        directory: normalizedDir,
        canonicalPath: canonical,
        status: VaultInspectionStatus.nestedVaultConflict,
        errorCode: BlinkErrorCode.invalidArgument,
        diagnosticCode: FileVaultDiagnosticCodes.vaultContainsNestedVault,
        errorMessage: 'Folder contains another nested BLINK vault',
        conflictingPath: descendant,
      );
      return VaultRegistrationValidation(
        isValid: false,
        inspection: inspection,
        overlapKind: VaultPathOverlapKind.containsExisting,
        conflictingPath: descendant,
        errorCode: BlinkErrorCode.invalidArgument,
        diagnosticCode: FileVaultDiagnosticCodes.vaultContainsNestedVault,
        errorMessage: inspection.errorMessage,
      );
    }

    // 4. Read-only inspection of `vault.json`, channel, format, and DB identity.
    final inspection = await inspect(
      normalizedDir,
      expectedChannel: expectedChannel,
      checkAncestors: false,
      checkDescendants: false,
      checkDbIdentity: checkDbIdentity,
      caseInsensitive: caseInsensitive,
    );

    if (allowCreateNew) {
      switch (inspection.status) {
        case VaultInspectionStatus.directoryMissing:
        case VaultInspectionStatus.emptyOrUnregistered:
          return VaultRegistrationValidation(
            isValid: true,
            inspection: inspection,
          );
        case VaultInspectionStatus.readyFormat2:
        case VaultInspectionStatus.readyFormat1:
        case VaultInspectionStatus.vaultJsonMissing:
          return VaultRegistrationValidation(
            isValid: false,
            inspection: inspection,
            errorCode: BlinkErrorCode.invalidArgument,
            diagnosticCode: FileVaultDiagnosticCodes.vaultAlreadyExists,
            errorMessage:
                'Folder already contains a vault (vault.json or .blink/)',
          );
        case VaultInspectionStatus.directoryUnreadable:
        case VaultInspectionStatus.vaultJsonInvalid:
        case VaultInspectionStatus.channelMismatch:
        case VaultInspectionStatus.requiresNewerBlink:
        case VaultInspectionStatus.migrationInProgress:
        case VaultInspectionStatus.dbIdentityMismatch:
        case VaultInspectionStatus.nestedVaultConflict:
        case VaultInspectionStatus.ioError:
          return VaultRegistrationValidation(
            isValid: false,
            inspection: inspection,
            conflictingPath: inspection.conflictingPath,
            errorCode: inspection.errorCode ?? BlinkErrorCode.ioError,
            diagnosticCode: inspection.diagnosticCode,
            errorMessage: inspection.errorMessage,
          );
      }
    }

    // Adding an existing vault (`allowCreateNew == false`).
    switch (inspection.status) {
      case VaultInspectionStatus.readyFormat2:
        return VaultRegistrationValidation(
          isValid: true,
          inspection: inspection,
        );
      case VaultInspectionStatus.readyFormat1:
        if (allowFormat1Existing) {
          return VaultRegistrationValidation(
            isValid: true,
            inspection: inspection,
          );
        }
        return VaultRegistrationValidation(
          isValid: false,
          inspection: inspection,
          errorCode: BlinkErrorCode.protocolMismatch,
          diagnosticCode: FileVaultDiagnosticCodes.format1RequiresMigration,
          errorMessage: 'Vault is format 1 and requires migration',
        );
      case VaultInspectionStatus.emptyOrUnregistered:
        if (allowInitializePlainFolder) {
          return VaultRegistrationValidation(
            isValid: true,
            inspection: inspection,
          );
        }
        return VaultRegistrationValidation(
          isValid: false,
          inspection: inspection,
          errorCode: BlinkErrorCode.ioError,
          diagnosticCode: FileVaultDiagnosticCodes.vaultJsonMissing,
          errorMessage: 'Selected folder is not an existing BLINK vault (vault.json missing)',
        );
      case VaultInspectionStatus.directoryMissing:
      case VaultInspectionStatus.directoryUnreadable:
      case VaultInspectionStatus.vaultJsonMissing:
      case VaultInspectionStatus.vaultJsonInvalid:
      case VaultInspectionStatus.channelMismatch:
      case VaultInspectionStatus.requiresNewerBlink:
      case VaultInspectionStatus.migrationInProgress:
      case VaultInspectionStatus.dbIdentityMismatch:
      case VaultInspectionStatus.nestedVaultConflict:
      case VaultInspectionStatus.ioError:
        return VaultRegistrationValidation(
          isValid: false,
          inspection: inspection,
          conflictingPath: inspection.conflictingPath,
          errorCode: inspection.errorCode ?? BlinkErrorCode.ioError,
          diagnosticCode: inspection.diagnosticCode,
          errorMessage: inspection.errorMessage,
        );
    }
  }

  // ---------------------------------------------------------------------------
  // Private helpers
  // ---------------------------------------------------------------------------

  static String _resolveAbsoluteWithBestEffortSymlinks(String rawPath) {
    final abs = p.normalize(p.absolute(rawPath));
    final trailing = <String>[];
    var probe = abs;
    while (true) {
      final probeIo = path_rules.toExtendedLengthPath(probe);
      final type = _safeEntityTypeSync(probeIo, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        try {
          final resolved = path_rules.stripExtendedLengthPrefix(
            Directory(probeIo).resolveSymbolicLinksSync(),
          );
          if (trailing.isEmpty) {
            return p.normalize(resolved);
          }
          return p.normalize(
            p.joinAll(<String>[resolved, ...trailing.reversed]),
          );
        } on FileSystemException {
          return abs;
        }
      }
      final parent = p.dirname(probe);
      if (parent == probe) {
        return abs;
      }
      trailing.add(p.basename(probe));
      probe = parent;
    }
  }

  static String _trimTrailingSeparators(String path) {
    if (path.isEmpty) {
      return path;
    }
    final rootPrefix = p.rootPrefix(path);
    var end = path.length;
    while (end > rootPrefix.length) {
      final unit = path.codeUnitAt(end - 1);
      if (unit == 0x2F || (Platform.isWindows && unit == 0x5C)) {
        end--;
      } else {
        break;
      }
    }
    return end == path.length ? path : path.substring(0, end);
  }

  static bool _isStrictDescendant(String candidate, String ancestor) {
    if (candidate.length <= ancestor.length) {
      return false;
    }
    if (!candidate.startsWith(ancestor)) {
      return false;
    }
    final lastUnit = ancestor.codeUnitAt(ancestor.length - 1);
    if (lastUnit == 0x2F || (Platform.isWindows && lastUnit == 0x5C)) {
      return true;
    }
    final nextUnit = candidate.codeUnitAt(ancestor.length);
    return nextUnit == 0x2F || (Platform.isWindows && nextUnit == 0x5C);
  }

  static ({
    VaultInspectionStatus status,
    BlinkErrorCode errorCode,
    String? diagnosticCode,
    String message,
  })?
  _verifyDbIdentityReadOnly({
    required File dbFile,
    required String expectedVaultId,
    required BlinkChannel expectedChannel,
    required int maxSchemaVersion,
  }) {
    Database? db;
    try {
      db = sqlite3.open(
        path_rules.toExtendedLengthPath(p.absolute(dbFile.path)),
        mode: OpenMode.readOnly,
      );
      db.execute('PRAGMA busy_timeout=5000;');
      db.execute('PRAGMA query_only=ON;');
      final hasMeta = db
          .select(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'vault_meta'",
          )
          .isNotEmpty;
      if (!hasMeta) {
        return null;
      }
      String? readMeta(String key) {
        final rows = db!.select(
          'SELECT value FROM vault_meta WHERE key = ? LIMIT 1',
          <Object?>[key],
        );
        return rows.isEmpty ? null : rows.first['value'] as String;
      }

      final dbSchema = int.tryParse(readMeta('schema_version') ?? '');
      if (dbSchema != null && dbSchema > maxSchemaVersion) {
        return (
          status: VaultInspectionStatus.requiresNewerBlink,
          errorCode: BlinkErrorCode.protocolMismatch,
          diagnosticCode: FileVaultDiagnosticCodes.requiresNewerBlink,
          message:
              'Database schema_version $dbSchema exceeds supported version '
              '$maxSchemaVersion',
        );
      }
      final dbChannel = readMeta('channel');
      if (dbChannel != null && dbChannel != expectedChannel.wireValue) {
        return (
          status: VaultInspectionStatus.channelMismatch,
          errorCode: BlinkErrorCode.channelMismatch,
          diagnosticCode: null,
          message:
              'Database channel "$dbChannel" does not match expected channel '
              '"${expectedChannel.wireValue}"',
        );
      }
      final dbVaultId = readMeta('vault_id');
      if (dbVaultId != null && dbVaultId != expectedVaultId) {
        return (
          status: VaultInspectionStatus.dbIdentityMismatch,
          errorCode: BlinkErrorCode.ioError,
          diagnosticCode: FileVaultDiagnosticCodes.dbIdentityMismatch,
          message: 'Database vault_id differs from vault.json',
        );
      }
      return null;
    } on SqliteException catch (error) {
      return (
        status: VaultInspectionStatus.ioError,
        errorCode: BlinkErrorCode.ioError,
        diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
        message: 'Failed to inspect vault database: $error',
      );
    } finally {
      db?.close();
    }
  }
}

FileSystemEntityType _safeEntityTypeSync(
  String path, {
  bool followLinks = false,
}) {
  try {
    return FileSystemEntity.typeSync(path, followLinks: followLinks);
  } on FileSystemException {
    return FileSystemEntityType.notFound;
  }
}

/// Top-level BFS walk executed in a background isolate by
/// [VaultDirectoryValidator.findDescendantVaultRoot]. Never follows symlinks
/// or junctions (`INV-12`) and skips `.blink/` and `.git/`.
String? _findDescendantVaultRootSync(
  String rootAbs, {
  required int maxDepth,
  required int maxDirsVisited,
}) {
  if (maxDepth <= 0 || maxDirsVisited <= 0) {
    return null;
  }
  final queue = <(String absPath, int depth)>[];
  var visited = 0;

  void enqueueChildren(String dirAbs, int nextDepth) {
    List<FileSystemEntity> children;
    try {
      children = Directory(path_rules.toExtendedLengthPath(dirAbs))
          .listSync(followLinks: false);
    } on FileSystemException {
      return;
    }
    for (final child in children) {
      if (child is Link || child is! Directory) {
        continue;
      }
      final childClean = path_rules.stripExtendedLengthPrefix(child.path);
      final name = p.basename(childClean);
      if (name == FileVaultLayout.internalDirName || name == '.git') {
        continue;
      }
      queue.add((childClean, nextDepth));
    }
  }

  enqueueChildren(rootAbs, 1);

  var head = 0;
  while (head < queue.length && visited < maxDirsVisited) {
    final (dirAbs, depth) = queue[head++];
    visited++;
    final vaultJson = File(
      path_rules.toExtendedLengthPath(
        p.join(dirAbs, FileVaultLayout.vaultJsonFileName),
      ),
    );
    final probe = FileVaultMetaStore.probeSync(vaultJson);
    if (probe.marksVaultRoot) {
      return dirAbs;
    }
    if (depth < maxDepth) {
      enqueueChildren(dirAbs, depth + 1);
    }
  }
  return null;
}
