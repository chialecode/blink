import 'dart:async';
import 'dart:io';

import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../bfm/bfm_engine.dart';
import '../errors/blink_error.dart';
import '../models/blink_models.dart';
import '../utils/atomic_io.dart';
import '../utils/uuid_v7.dart';
import '../vault/vault_config.dart';
import '../vault/vault_schema.dart';
import 'echo_suppressor.dart';
import 'file_derivation_engine.dart';
import 'file_hashing.dart';
import 'file_link_service.dart';
import 'file_privacy_service.dart';
import 'file_vault_derivation_models.dart';
import 'file_vault_external_ai.dart';
import 'file_vault_layout.dart';
import 'file_vault_meta.dart';
import 'file_vault_models.dart';
import 'file_vault_repository.dart';
import 'file_vault_schema.dart';
import 'file_vault_search.dart';
import 'folder_notes.dart';
import 'history_store.dart';
import 'path_rules.dart' as path_rules;
import 'trash_store.dart';
import 'vault_directory_validator.dart';
import 'vault_file_index.dart';
import 'vault_file_writer.dart';
import 'vault_rules.dart';
import 'vault_scanner.dart';
import 'vault_watcher.dart';

/// Result of applying or reloading `<BLINK_VAULT_DIR>/.blink-rules.json`.
@immutable
final class VaultRulesApplyResult {
  const VaultRulesApplyResult({
    required this.rules,
    required this.scan,
    required this.derivation,
  });

  final VaultRulesConfig rules;
  final ScanReport scan;
  final DerivationReport derivation;
}

/// Options for [FileVault.open] / [FileVault.create].
@immutable
final class FileVaultConfig {
  const FileVaultConfig({
    required this.vaultDir,
    required this.expectedChannel,
    this.deviceId,
    this.deviceName,
    this.folders = const FileVaultFolderSettings(),
    this.autoDeriveOnWatch = true,
    this.scannerConfig = const VaultScannerConfig(),
    this.watcherConfig = const VaultWatcherConfig(),
    this.caseInsensitive,
    this.watchFactory,
    this.clock,
  });

  final Directory vaultDir;
  final BlinkChannel expectedChannel;
  final String? deviceId;
  final String? deviceName;
  final FileVaultFolderSettings folders;

  /// When `true` (default), watcher-driven scan passes automatically update
  /// derived tables, sticky privacy, and FTS5, and emit external move notices.
  final bool autoDeriveOnWatch;
  final VaultScannerConfig scannerConfig;
  final VaultWatcherConfig watcherConfig;

  /// Optional override for case-insensitive path matching (such as folder-note
  /// recognition); defaults to platform convention (`Windows`/`macOS` = `true`).
  final bool? caseInsensitive;

  /// Test hook forwarded to [DefaultVaultWatcher].
  final VaultWatchStreamFactory? watchFactory;

  /// Test hook forwarded to every component.
  final VaultClock? clock;
}

/// Format 2 file-native vault (`docs/design/file-vault.md`): root `vault.json`
/// (format 2, channel lock) + `.blink/` internal directory + user files.
///
/// Coexists with the format 1 `VaultManager`; it never opens, migrates, or
/// writes into a format 1 vault (`protocol_mismatch` +
/// `vault_format_1_requires_migration`, nothing written).
final class FileVault {
  FileVault._({
    required this.config,
    required this.layout,
    required this.meta,
    required this.deviceId,
    required this.deviceName,
    required this._mainDb,
    required this._ftsDb,
    required VaultRulesConfig initialRules,
    required String? initialRulesLoadError,
  }) : _rules = initialRules,
       _rulesMatcher = VaultRulesMatcher(initialRules),
       _rulesLoadError = initialRulesLoadError {
    final clock = config.clock ?? DateTime.now;
    pathLock = VaultPathLock();
    echo = DefaultEchoSuppressor(pathKey: _composedPathKey, clock: clock);
    index = VaultFileIndex(
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      logicalPath: path_rules.toLogicalRelPath,
      pathKey: _composedPathKey,
      clock: clock,
    );
    history = DefaultHistoryStore(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      deviceId: deviceId,
      clock: clock,
    );
    writer = DefaultVaultFileWriter(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      history: history,
      echo: echo,
      deviceName: deviceName,
      pathKey: _composedPathKey,
      clock: clock,
      pathLock: pathLock,
    );
    trash = DefaultTrashStore(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      echo: echo,
      pathKey: _composedPathKey,
      clock: clock,
      pathLock: pathLock,
    );
    scanner = DefaultVaultScanner(
      layout: layout,
      expectedMeta: meta,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      history: history,
      echo: echo,
      config: config.scannerConfig,
      rulesProvider: () => _rules,
      logicalPath: path_rules.toLogicalRelPath,
      clock: clock,
    );
    watcher = DefaultVaultWatcher(
      layout: layout,
      config: config.watcherConfig,
      rulesProvider: () => _rulesMatcher,
      watchFactory: config.watchFactory,
      clock: clock,
    );
    bfm = const BfmEngine();
    search = SqliteFileVaultSearchService(
      mainDb: _requireMainDb,
      ftsDb: () => ftsDatabase,
      foldersProvider: () => repository.folders,
      rulesProvider: () => _rulesMatcher,
    );
    final privacyImpl = DefaultFilePrivacyService(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      writer: writer,
      echo: echo,
      search: search,
      bfm: bfm,
      clock: clock,
    );
    privacy = privacyImpl;
    final linksImpl = DefaultFileLinkService(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      writer: writer,
      history: history,
      echo: echo,
      pathLock: pathLock,
      bfm: bfm,
      rulesProvider: () => _rulesMatcher,
      caseInsensitive: config.caseInsensitive,
      clock: clock,
    );
    links = linksImpl;
    derivations = DefaultFileDerivationEngine(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      bfm: bfm,
      privacy: privacy,
      links: links,
      search: search,
      resetSearchIndex: resetSearchIndex,
      rulesProvider: () => _rulesMatcher,
      caseInsensitive: config.caseInsensitive,
    );
    privacyImpl.onContentRewritten = (fileId, content, allowDowngrade) async {
      await derivations.deriveFile(
        fileId,
        content: content,
        allowPrivacyDowngrade: allowDowngrade,
      );
    };
    linksImpl.onAfterMove =
        (affectedIds, {movedFiles = const <PlannedFileMove>[]}) async {
          await derivations.deriveAfterMove(
            affectedIds,
            movedFiles: movedFiles,
          );
        };
    repository = DefaultFileVaultRepository(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      writer: writer,
      trash: trash,
      bfm: bfm,
      privacy: privacy,
      links: links,
      derivations: derivations,
      rulesProvider: () => _rulesMatcher,
      folders: config.folders,
      caseInsensitive: config.caseInsensitive,
      clock: clock,
    );
    _externalAiNormal = DefaultFileVaultExternalAiRepository(
      scope: PrivacyScope.normalOnly,
      db: _requireMainDb,
      repository: repository,
      links: links,
      searchService: search,
      bfm: bfm,
    );
    _externalAiPrivate = DefaultFileVaultExternalAiRepository(
      scope: PrivacyScope.localWithPrivate,
      db: _requireMainDb,
      repository: repository,
      links: links,
      searchService: search,
      bfm: bfm,
    );
  }

  static String _composedPathKey(String osRelPath) =>
      path_rules.canonicalKey(path_rules.toLogicalRelPath(osRelPath));

  final FileVaultConfig config;
  final FileVaultLayout layout;
  final FileVaultMeta meta;

  /// Per-installation UUIDv7 persisted in `vault_meta.device_id`.
  final String deviceId;
  final String deviceName;
  final Database _mainDb;
  Database _ftsDb;

  /// Shared per-`pathKey` lock serializing writer and trash operations.
  late final VaultPathLock pathLock;
  late final EchoSuppressor echo;
  late final VaultFileIndex index;
  late final HistoryStore history;
  late final VaultFileWriter writer;
  late final TrashStore trash;
  late final VaultScanner scanner;
  late final VaultWatcher watcher;
  late final BfmEngine bfm;
  late final FileVaultSearchService search;
  late final FilePrivacyService privacy;
  late final FileLinkService links;
  late final FileDerivationEngine derivations;
  late final FileVaultRepository repository;
  late final FileVaultExternalAiRepository _externalAiNormal;
  late final FileVaultExternalAiRepository _externalAiPrivate;

  bool _isOpen = true;
  VaultRulesConfig _rules;
  VaultRulesMatcher _rulesMatcher;
  String? _rulesLoadError;
  StreamSubscription<VaultChangeBatch>? _batchSub;
  Future<void> _reconcileChain = Future<void>.value();
  final StreamController<ScanReport> _reports =
      StreamController<ScanReport>.broadcast();
  final StreamController<DerivationReport> _derivationReports =
      StreamController<DerivationReport>.broadcast();
  final StreamController<ExternalMoveLinkNotice> _externalMoveNotices =
      StreamController<ExternalMoveLinkNotice>.broadcast();
  final StreamController<ExternalFolderNoteMismatch>
  _externalFolderNoteMismatches =
      StreamController<ExternalFolderNoteMismatch>.broadcast();
  final StreamController<VaultRulesConfig> _rulesChanges =
      StreamController<VaultRulesConfig>.broadcast();

  bool get isOpen => _isOpen;

  bool get isWatching => _batchSub != null;

  /// Active declarative ignore & workspace scope rules loaded from
  /// `<BLINK_VAULT_DIR>/.blink-rules.json` (or defaults when absent).
  VaultRulesConfig get rules => _rules;

  /// Pre-compiled matcher for [rules].
  VaultRulesMatcher get rulesMatcher => _rulesMatcher;

  /// Non-null when `.blink-rules.json` exists on disk but could not be parsed
  /// or validated (defaults are used without overwriting the file, `INV-07`).
  String? get rulesLoadError => _rulesLoadError;

  /// Broadcast stream emitting the new [VaultRulesConfig] whenever rules are
  /// saved or reloaded from disk / sync.
  Stream<VaultRulesConfig> get rulesChanges => _rulesChanges.stream;

  /// Default `PrivacyScope.normalOnly` external AI / MCP facade (`INV-01`, `INV-03`).
  FileVaultExternalAiRepository get externalAi => _externalAiNormal;

  /// Scope-parameterized external AI facade (`normalOnly` or `localWithPrivate`).
  FileVaultExternalAiRepository externalAiWithScope(PrivacyScope scope) =>
      scope == PrivacyScope.localWithPrivate
      ? _externalAiPrivate
      : _externalAiNormal;

  /// Reports of watcher-driven reconcile passes.
  Stream<ScanReport> get reconcileReports => _reports.stream;

  /// Reports emitted when watcher-driven reconcile passes update derived tables.
  Stream<DerivationReport> get derivationReports => _derivationReports.stream;

  /// Non-mutating advisories emitted when external renames/moves affect links.
  Stream<ExternalMoveLinkNotice> get externalMoveNotices =>
      _externalMoveNotices.stream;

  /// Non-mutating advisories emitted when external folder renames break a
  /// folder note's same-name relationship.
  Stream<ExternalFolderNoteMismatch> get externalFolderNoteMismatches =>
      _externalFolderNoteMismatches.stream;

  /// Creates a new format 2 vault in [FileVaultConfig.vaultDir] (the folder
  /// may already contain user files) and opens it.
  ///
  /// Refuses (`invalidArgument`, nothing written) when the folder already has
  /// a `vault.json` or a `.blink/` directory, lies inside another vault, or
  /// contains a nested vault subfolder (`INV-06`).
  static Future<FileVault> create(FileVaultConfig config) async {
    final layout = FileVaultLayout(config.vaultDir);
    await _assertNotNested(layout);
    await _assertNoDescendantVaults(layout);
    final probe = await FileVaultMetaStore.probe(layout.vaultJsonFile);
    if (probe.kind != VaultJsonKind.missing ||
        await layout.internalDir.exists()) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Folder already contains a vault (vault.json or .blink/)',
        diagnostics: const <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.vaultAlreadyExists,
            message: 'vault.json or .blink/ already present',
          ),
        ],
      );
    }
    await layout.root.create(recursive: true);
    await FileVaultMetaStore.write(
      layout.vaultJsonFile,
      FileVaultMeta.create(channel: config.expectedChannel),
    );
    return open(config);
  }

  /// Opens an existing format 2 vault. Never creates `vault.json`.
  ///
  /// Errors (all thrown as [BlinkException] before anything is written):
  /// root missing → `ioError`/`vault_unavailable`; `vault.json` missing,
  /// invalid, format 1, newer, or other channel → see
  /// [FileVaultMetaStore.load]; inside another vault → `invalidArgument`/
  /// `vault_nested`. After `.blink/` exists: db identity differs from
  /// `vault.json` → `ioError`/`vault_db_identity_mismatch`; db schema newer →
  /// `protocolMismatch`.
  static Future<FileVault> open(FileVaultConfig config) async {
    final layout = FileVaultLayout(config.vaultDir);
    if (!await layout.root.exists()) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Vault folder is missing or unavailable',
        retryable: true,
        diagnostics: const <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.vaultUnavailable,
            message: 'root directory not found',
          ),
        ],
      );
    }
    final meta = await FileVaultMetaStore.load(
      layout.vaultJsonFile,
      expectedChannel: config.expectedChannel,
    );
    await _assertNotNested(layout);

    for (final dir in layout.requiredDirectories) {
      await dir.create(recursive: true);
    }

    Database? mainDb;
    Database? ftsDb;
    try {
      mainDb = sqlite3.open(
        path_rules.toExtendedLengthPath(p.absolute(layout.mainDbFile.path)),
      );
      applyBlinkSqlitePragmas(mainDb);
      _validateOrInitMainDb(mainDb, meta);
      final deviceId = _resolveOrPersistDeviceId(mainDb, config.deviceId);

      ftsDb = sqlite3.open(
        path_rules.toExtendedLengthPath(p.absolute(layout.ftsDbFile.path)),
      );
      applyBlinkSqlitePragmas(ftsDb);
      initializeFileVaultFtsSchema(ftsDb);

      final loadedRules = await VaultRulesStore.load(layout.rulesFile);

      return FileVault._(
        config: config,
        layout: layout,
        meta: meta,
        deviceId: deviceId,
        deviceName: _resolveDeviceName(config.deviceName),
        mainDb: mainDb,
        ftsDb: ftsDb,
        initialRules: loadedRules.config,
        initialRulesLoadError: loadedRules.error,
      );
    } catch (error) {
      ftsDb?.close();
      mainDb?.close();
      if (error is BlinkException) {
        rethrow;
      }
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Failed to open file vault: $error',
        cause: error,
      );
    }
  }

  /// Starts the watcher and serially feeds its batches to the scanner.
  Future<void> startWatching() async {
    _requireMainDb();
    if (_batchSub != null) {
      return;
    }
    _batchSub = watcher.batches.listen((batch) {
      _reconcileChain = _reconcileChain.then((_) async {
        if (!_isOpen) {
          return;
        }
        try {
          final rulesTouched =
              batch.requiresFullScan ||
              batch.dirtyOsRelPaths.any(FileVaultLayout.isRulesFilePath) ||
              batch.moves.any(
                (m) =>
                    FileVaultLayout.isRulesFilePath(m.fromOsRelPath) ||
                    FileVaultLayout.isRulesFilePath(m.toOsRelPath),
              );
          if (rulesTouched) {
            final applied = await reloadRulesFromDisk();
            if (applied != null) {
              if (!_reports.isClosed) {
                _reports.add(applied.scan);
              }
              return;
            }
          }
          final report = await scanner.reconcileChanges(batch);
          if (config.autoDeriveOnWatch &&
              !report.vaultUnavailable &&
              (report.addedFileIds.isNotEmpty ||
                  report.modifiedFileIds.isNotEmpty ||
                  report.movedFiles.isNotEmpty ||
                  report.deletedFileIds.isNotEmpty ||
                  report.prunedIgnoredFileIds.isNotEmpty ||
                  report.pendingDeleteCount > 0)) {
            final derived = await derivations.reconcileScanReport(report);
            if (!_derivationReports.isClosed) {
              _derivationReports.add(derived);
            }
            for (final notice in derived.externalMoveNotices) {
              if (!_externalMoveNotices.isClosed) {
                _externalMoveNotices.add(notice);
              }
            }
            for (final mismatch in derived.externalFolderNoteMismatches) {
              if (!_externalFolderNoteMismatches.isClosed) {
                _externalFolderNoteMismatches.add(mismatch);
              }
            }
          }
          if (!_reports.isClosed) {
            _reports.add(report);
          }
        } catch (error, stackTrace) {
          if (!_reports.isClosed) {
            _reports.addError(error, stackTrace);
          }
        }
      });
    });
    await watcher.start();
  }

  Future<void> stopWatching() async {
    final sub = _batchSub;
    if (sub == null) {
      return;
    }
    _batchSub = null;
    await watcher.stop();
    await sub.cancel();
    await _reconcileChain;
  }

  /// Creates an atomic `VACUUM INTO` hot snapshot (`INV-07`) into [destFile]
  /// (defaults to `.blink/db/backups/blink-<utc>.db`).
  Future<VaultBackupResult> createHotBackup({File? destFile}) async {
    final db = _requireMainDb();
    final nowUtc = (config.clock ?? DateTime.now)().toUtc();
    final target =
        destFile ??
        File(
          p.join(
            layout.backupsDir.path,
            'blink-${formatCompactUtcStamp(nowUtc)}.db',
          ),
        );
    await target.parent.create(recursive: true);
    final tempFile = siblingTempFile(target);
    try {
      final tempSqlPath = path_rules
          .toExtendedLengthPath(p.absolute(tempFile.path))
          .replaceAll("'", "''");
      db.execute("VACUUM INTO '$tempSqlPath';");

      final raf = await tempFile.open(mode: FileMode.append);
      try {
        await raf.flush();
      } finally {
        await raf.close();
      }

      final byteSize = await tempFile.length();
      final sha256Hex = sha256OfFileSync(tempFile);
      await atomicRenameWithRetry(tempFile, target);

      return VaultBackupResult(
        backupFile: target,
        byteSize: byteSize,
        sha256: sha256Hex,
        createdAtUtc: nowUtc,
      );
    } catch (error) {
      try {
        if (await tempFile.exists()) {
          await tempFile.delete();
        }
      } catch (_) {}
      if (error is BlinkException) {
        rethrow;
      }
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'VACUUM INTO hot backup failed: $error',
        retryable: true,
        cause: error,
      );
    }
  }

  /// Wipes only `.blink/index/` and re-initializes an empty `fts.db` schema
  /// (`INV-09`), leaving `.blink/db/blink.db` (`vault_files`, `file_privacy`,
  /// `file_revisions`, etc.) untouched.
  Future<void> resetSearchIndex() async {
    _requireMainDb();
    try {
      checkpointSqliteTruncate(_ftsDb);
    } catch (_) {}
    _ftsDb.close();
    try {
      if (await layout.indexDir.exists()) {
        for (final entity in layout.indexDir.listSync(followLinks: false)) {
          if (entity is Link) {
            await entity.delete();
          } else {
            await entity.delete(recursive: true);
          }
        }
      } else {
        await layout.indexDir.create(recursive: true);
      }
    } finally {
      final reopened = sqlite3.open(
        path_rules.toExtendedLengthPath(p.absolute(layout.ftsDbFile.path)),
      );
      applyBlinkSqlitePragmas(reopened);
      initializeFileVaultFtsSchema(reopened);
      _ftsDb = reopened;
    }
  }

  /// Validates and atomically persists [next] to `<BLINK_VAULT_DIR>/.blink-rules.json`,
  /// then incrementally converges the scanner index, watcher subscriptions,
  /// derived tasks/links, and FTS without ever deleting or moving user files
  /// on disk (`INV-01`, `INV-07`).
  Future<VaultRulesApplyResult> saveRules(VaultRulesConfig next) async {
    _requireMainDb();
    final normalized = next.normalizedAndValidated();
    final encoded = VaultRulesStore.encode(normalized);
    await writer.writeString(
      FileVaultLayout.rulesFileName,
      encoded,
      origin: RevisionOrigin.app,
    );
    return _applyRulesUpdate(normalized, loadError: null);
  }

  /// Reloads `<BLINK_VAULT_DIR>/.blink-rules.json` from disk (for example
  /// after an external edit or file-level sync pull). Returns `null` if the
  /// effective rules are unchanged and [forceReconcile] is `false`.
  Future<VaultRulesApplyResult?> reloadRulesFromDisk({
    bool forceReconcile = false,
  }) async {
    _requireMainDb();
    final loaded = await VaultRulesStore.load(layout.rulesFile);
    final errorChanged = loaded.error != _rulesLoadError;
    _rulesLoadError = loaded.error;
    if (!forceReconcile && loaded.config == _rules) {
      if (errorChanged && !_rulesChanges.isClosed) {
        _rulesChanges.add(_rules);
      }
      return null;
    }
    return _applyRulesUpdate(loaded.config, loadError: loaded.error);
  }

  Future<VaultRulesApplyResult> _applyRulesUpdate(
    VaultRulesConfig next, {
    required String? loadError,
  }) async {
    final previous = _rules;
    _rules = next;
    _rulesMatcher = VaultRulesMatcher(next);
    _rulesLoadError = loadError;
    watcher.refreshRules();

    final scan = await scanner.fullScan();
    final scanDerivation = await derivations.reconcileScanReport(scan);
    final scopeDerivation = await derivations.reconcileRulesScopeChanges(
      previous,
      next,
    );
    final combined = DerivationReport(
      derivedFiles: scanDerivation.derivedFiles + scopeDerivation.derivedFiles,
      removedFiles: scanDerivation.removedFiles + scopeDerivation.removedFiles,
      privacyReviewEvents: <PrivacyReviewEvent>[
        ...scanDerivation.privacyReviewEvents,
        ...scopeDerivation.privacyReviewEvents,
      ],
      externalMoveNotices: <ExternalMoveLinkNotice>[
        ...scanDerivation.externalMoveNotices,
        ...scopeDerivation.externalMoveNotices,
      ],
      externalFolderNoteMismatches: <ExternalFolderNoteMismatch>[
        ...scanDerivation.externalFolderNoteMismatches,
        ...scopeDerivation.externalFolderNoteMismatches,
      ],
    );
    if (!_derivationReports.isClosed) {
      _derivationReports.add(combined);
    }
    for (final notice in combined.externalMoveNotices) {
      if (!_externalMoveNotices.isClosed) {
        _externalMoveNotices.add(notice);
      }
    }
    for (final mismatch in combined.externalFolderNoteMismatches) {
      if (!_externalFolderNoteMismatches.isClosed) {
        _externalFolderNoteMismatches.add(mismatch);
      }
    }
    if (!_rulesChanges.isClosed) {
      _rulesChanges.add(_rules);
    }
    return VaultRulesApplyResult(
      rules: _rules,
      scan: scan,
      derivation: combined,
    );
  }

  /// Runs a full disk scan and reconciles all derived metadata, sticky privacy,
  /// links, and FTS5 for any detected external additions, edits, moves, or deletes.
  Future<({ScanReport scan, DerivationReport derivation})>
  scanAndDerive() async {
    _requireMainDb();
    final previous = _rules;
    final loaded = await VaultRulesStore.load(layout.rulesFile);
    final rulesChanged = loaded.config != _rules;
    final errorChanged = loaded.error != _rulesLoadError;
    _rules = loaded.config;
    _rulesMatcher = VaultRulesMatcher(loaded.config);
    _rulesLoadError = loaded.error;
    if (rulesChanged) {
      watcher.refreshRules();
    }
    final scan = await scanner.fullScan();
    final scanDerivation = await derivations.reconcileScanReport(scan);
    final DerivationReport derivation;
    if (rulesChanged) {
      final scopeDerivation = await derivations.reconcileRulesScopeChanges(
        previous,
        _rules,
      );
      derivation = DerivationReport(
        derivedFiles:
            scanDerivation.derivedFiles + scopeDerivation.derivedFiles,
        removedFiles:
            scanDerivation.removedFiles + scopeDerivation.removedFiles,
        privacyReviewEvents: <PrivacyReviewEvent>[
          ...scanDerivation.privacyReviewEvents,
          ...scopeDerivation.privacyReviewEvents,
        ],
        externalMoveNotices: <ExternalMoveLinkNotice>[
          ...scanDerivation.externalMoveNotices,
          ...scopeDerivation.externalMoveNotices,
        ],
        externalFolderNoteMismatches: <ExternalFolderNoteMismatch>[
          ...scanDerivation.externalFolderNoteMismatches,
          ...scopeDerivation.externalFolderNoteMismatches,
        ],
      );
    } else {
      derivation = scanDerivation;
    }
    if (!_derivationReports.isClosed) {
      _derivationReports.add(derivation);
    }
    for (final notice in derivation.externalMoveNotices) {
      if (!_externalMoveNotices.isClosed) {
        _externalMoveNotices.add(notice);
      }
    }
    for (final mismatch in derivation.externalFolderNoteMismatches) {
      if (!_externalFolderNoteMismatches.isClosed) {
        _externalFolderNoteMismatches.add(mismatch);
      }
    }
    if ((rulesChanged || errorChanged) && !_rulesChanges.isClosed) {
      _rulesChanges.add(_rules);
    }
    return (scan: scan, derivation: derivation);
  }

  /// Wipes ONLY `.blink/index/` and derived tables (`file_headings`,
  /// `file_tags`, `file_tasks`, `file_links`), then rebuilds them from disk
  /// while keeping `vault_files`, `file_privacy`, `file_revisions`,
  /// `file_task_plans`, and `privacy_review_events` intact (`INV-09`).
  Future<DerivationReport> rebuildDerivedIndex() => derivations.rebuildAll();

  /// Stops watching, checkpoints both databases (`TRUNCATE`), and closes them.
  Future<void> close() async {
    if (!_isOpen) {
      return;
    }
    try {
      await stopWatching();
    } finally {
      _isOpen = false;
      try {
        checkpointSqliteTruncate(_ftsDb);
      } catch (_) {}
      try {
        checkpointSqliteTruncate(_mainDb);
      } catch (_) {}
      _ftsDb.close();
      _mainDb.close();
      await _reports.close();
      await _derivationReports.close();
      await _externalMoveNotices.close();
      await _externalFolderNoteMismatches.close();
      await _rulesChanges.close();
    }
  }

  /// Parity alias for [close] (mirrors `VaultManager.checkpointAndClose`).
  Future<void> checkpointAndClose() => close();

  /// Read-only handle for `.blink/index/fts.db` (#70 owns its content).
  Database get ftsDatabase {
    _requireMainDb();
    return _ftsDb;
  }

  /// Main database provider handed to components.
  Database get mainDatabase => _requireMainDb();

  /// Write-transaction runner handed to components (re-entrant: nested calls
  /// join the outer transaction).
  WriteTransactionRunner get writeTransaction => _runWriteTx;

  Database _requireMainDb() {
    if (!_isOpen) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'FileVault is closed',
      );
    }
    return _mainDb;
  }

  T _runWriteTx<T>(T Function(Database db) action) {
    final db = _requireMainDb();
    if (!db.autocommit) {
      return action(db);
    }
    db.execute('BEGIN IMMEDIATE;');
    try {
      final result = action(db);
      db.execute('COMMIT;');
      return result;
    } catch (_) {
      try {
        db.execute('ROLLBACK;');
      } catch (_) {}
      rethrow;
    }
  }

  static void _validateOrInitMainDb(Database db, FileVaultMeta meta) {
    final hasMeta = db
        .select(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'vault_meta'",
        )
        .isNotEmpty;
    if (hasMeta) {
      String? value(String key) {
        final rows = db.select(
          'SELECT value FROM vault_meta WHERE key = ? LIMIT 1',
          <Object?>[key],
        );
        return rows.isEmpty ? null : rows.first['value'] as String;
      }

      final schema = int.tryParse(value('schema_version') ?? '');
      if (schema != null && schema > fileVaultSchemaVersion) {
        throw BlinkException(
          code: BlinkErrorCode.protocolMismatch,
          message:
              'Database schema_version $schema exceeds supported version '
              '$fileVaultSchemaVersion',
          diagnostics: const <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.requiresNewerBlink,
              message: 'blink.db schema is newer',
              path: '.blink/db/blink.db',
            ),
          ],
        );
      }
      final dbVaultId = value('vault_id');
      final dbChannel = value('channel');
      if ((dbVaultId != null && dbVaultId != meta.vaultId) ||
          (dbChannel != null && dbChannel != meta.channel.wireValue)) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message: '.blink/db/blink.db belongs to a different vault or channel',
          diagnostics: const <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.dbIdentityMismatch,
              message: 'vault_meta identity differs from vault.json',
              path: '.blink/db/blink.db',
            ),
          ],
        );
      }
    }

    initializeFileVaultMainSchema(db);
    db.execute('BEGIN IMMEDIATE;');
    try {
      db.execute(
        "INSERT INTO vault_meta (key, value) VALUES ('schema_version', ?) "
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
        <Object?>[fileVaultSchemaVersion.toString()],
      );
      db.execute(
        "INSERT OR IGNORE INTO vault_meta (key, value) VALUES ('format_version', ?)",
        <Object?>[fileVaultFormatVersion.toString()],
      );
      db.execute(
        "INSERT OR IGNORE INTO vault_meta (key, value) VALUES ('vault_id', ?)",
        <Object?>[meta.vaultId],
      );
      db.execute(
        "INSERT OR IGNORE INTO vault_meta (key, value) VALUES ('channel', ?)",
        <Object?>[meta.channel.wireValue],
      );
      db.execute('COMMIT;');
    } catch (_) {
      try {
        db.execute('ROLLBACK;');
      } catch (_) {}
      rethrow;
    }
  }

  static String _resolveOrPersistDeviceId(Database db, String? configured) {
    final trimmed = configured?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      db.execute(
        "INSERT INTO vault_meta (key, value) VALUES ('device_id', ?) "
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
        <Object?>[trimmed],
      );
      return trimmed;
    }
    final rows = db.select(
      "SELECT value FROM vault_meta WHERE key = 'device_id' LIMIT 1",
    );
    if (rows.isNotEmpty) {
      return rows.first['value'] as String;
    }
    final generated = generateUuidV7();
    db.execute(
      "INSERT INTO vault_meta (key, value) VALUES ('device_id', ?)",
      <Object?>[generated],
    );
    return generated;
  }

  static String _resolveDeviceName(String? configured) {
    final trimmed = configured?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      return trimmed;
    }
    try {
      final host = Platform.localHostname.trim();
      if (host.isNotEmpty) {
        return host;
      }
    } catch (_) {}
    return 'BLINK Device';
  }

  /// `INV-06`: refuse a vault folder located inside another vault (any
  /// ancestor whose `vault.json` carries a `channel`).
  static Future<void> _assertNotNested(FileVaultLayout layout) async {
    final ancestor = await VaultDirectoryValidator.findAncestorVaultRoot(
      layout.root,
    );
    if (ancestor != null) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Vault folder lies inside another BLINK vault',
        diagnostics: const <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.nestedVault,
            message: 'an ancestor folder contains vault.json',
          ),
        ],
      );
    }
  }

  /// `INV-06`: refuse creating a vault over a directory that already contains
  /// another nested BLINK vault subfolder (`docs/design/file-vault.md` §2).
  static Future<void> _assertNoDescendantVaults(FileVaultLayout layout) async {
    final descendant = await VaultDirectoryValidator.findDescendantVaultRoot(
      layout.root,
    );
    if (descendant != null) {
      final rel = layout.relPathOf(descendant);
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Folder already contains another nested BLINK vault',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.vaultContainsNestedVault,
            message: 'a subfolder contains vault.json',
            path: rel,
          ),
        ],
      );
    }
  }
}
