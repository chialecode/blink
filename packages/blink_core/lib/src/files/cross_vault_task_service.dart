import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../errors/blink_error.dart';
import '../models/blink_models.dart';
import '../sync/file_sync_engine.dart';
import '../sync/file_sync_models.dart';
import 'file_vault.dart';
import 'file_vault_derivation_models.dart';
import 'file_vault_layout.dart';
import 'file_vault_meta.dart';
import 'file_vault_models.dart';
import 'path_rules.dart' as path_rules;
import 'vault_directory_validator.dart';
import 'vault_rules.dart';

/// Descriptor of one registered vault participating in cross-vault task
/// aggregation or task mutation (`INV-02`).
@immutable
final class CrossVaultTarget {
  const CrossVaultTarget({
    required this.id,
    required this.displayName,
    required this.directory,
    this.expectedVaultId,
    this.syncEnabled = false,
  });

  /// Stable registry entry identifier (owned by the client settings registry).
  final String id;

  /// User-facing vault display name surfaced on tasks and status banners.
  final String displayName;

  /// Root directory of the vault on disk.
  final Directory directory;

  /// Optional `vault_id` expected in `vault.json` (flags silent folder swaps).
  final String? expectedVaultId;

  /// Whether multi-device sync is enabled for this vault (ensures `file.put`
  /// outbox capture on inactive-vault task toggles).
  final bool syncEnabled;
}

/// Filter criteria for [CrossVaultTaskService.queryTasks].
@immutable
final class CrossVaultTaskQuery {
  const CrossVaultTaskQuery({
    this.statuses,
    this.privacyFilter,
    this.focusDate,
    this.vaultTargetIds,
    this.scope = PrivacyScope.localWithPrivate,
    this.includeExcluded = false,
  });

  final List<TaskStatus>? statuses;
  final PrivacyLevel? privacyFilter;
  final String? focusDate;

  /// Optional subset of [CrossVaultTarget.id] values; `null` aggregates across
  /// every registered target.
  final Set<String>? vaultTargetIds;

  /// Privacy scope enforced at the SQL view boundary (`INV-03`).
  final PrivacyScope scope;

  /// Whether to include files excluded from tasks by `.blink-rules.json`
  /// Layer 2 rules (meta docs / `excludeFromTasks` directory scopes).
  final bool includeExcluded;
}

/// Per-vault availability / error outcome for honest `INV-11` reporting.
enum VaultTaskLoadState {
  /// Tasks loaded cleanly from this vault.
  ok,

  /// Vault folder missing, unmounted, unreadable, or `vault.json` missing/corrupt.
  unavailable,

  /// Vault belongs to the opposite BLINK channel (`INV-06`).
  channelMismatch,

  /// Vault format or schema version is unsupported (obsolete legacy `< 2` or
  /// newer than this build supports).
  formatUnsupported,

  /// Format 2 `.blink/db/blink.db` (or task schema) has not been initialized yet.
  indexNotBuilt,

  /// Vault database `vault_id` disagrees with `vault.json` or registered identity.
  dbIdentityMismatch,

  /// Unexpected filesystem or SQLite error while querying this vault.
  ioError,
}

/// One task aggregated across registered vaults, carrying full vault attribution
/// and exact source location for checkbox toggling and jump-to-source.
@immutable
final class GlobalVaultTask {
  const GlobalVaultTask({
    required this.vaultTargetId,
    required this.vaultId,
    required this.vaultDisplayName,
    required this.vaultPath,
    required this.title,
    required this.status,
    required this.privacyLevel,
    required this.sourceDisplayName,
    this.focusDate,
    this.fileId,
    this.relPath,
    this.osRelPath,
    this.lineIndex,
    this.normalizedText,
    this.occurrenceIndex,
  });

  final String vaultTargetId;
  final String vaultId;
  final String vaultDisplayName;
  final String vaultPath;

  final String title;
  final TaskStatus status;
  final PrivacyLevel privacyLevel;
  final String sourceDisplayName;
  final String? focusDate;

  // Format 2 file-native source locator.
  final String? fileId;
  final String? relPath;
  final String? osRelPath;
  final int? lineIndex;
  final String? normalizedText;
  final int? occurrenceIndex;

  bool get isPrivate => privacyLevel == PrivacyLevel.private;

  /// Deterministic task fingerprint for format 2 tasks.
  TaskFingerprint? get fingerprint {
    if (fileId == null || normalizedText == null || occurrenceIndex == null) {
      return null;
    }
    return TaskFingerprint(
      fileId: fileId!,
      normalizedText: normalizedText!,
      occurrenceIndex: occurrenceIndex!,
    );
  }

  /// Stable cross-vault key uniquely identifying this task item.
  String get globalKey => '$vaultTargetId:f2:$fileId:$lineIndex';

  GlobalVaultTask copyWith({
    TaskStatus? status,
    int? lineIndex,
    String? focusDate,
    bool clearFocusDate = false,
  }) => GlobalVaultTask(
    vaultTargetId: vaultTargetId,
    vaultId: vaultId,
    vaultDisplayName: vaultDisplayName,
    vaultPath: vaultPath,
    title: title,
    status: status ?? this.status,
    privacyLevel: privacyLevel,
    sourceDisplayName: sourceDisplayName,
    focusDate: clearFocusDate ? null : (focusDate ?? this.focusDate),
    fileId: fileId,
    relPath: relPath,
    osRelPath: osRelPath,
    lineIndex: lineIndex ?? this.lineIndex,
    normalizedText: normalizedText,
    occurrenceIndex: occurrenceIndex,
  );
}

/// Structured per-vault health and task-count report returned alongside
/// [CrossVaultTasksSnapshot] (`INV-11`).
@immutable
final class VaultTaskReport {
  const VaultTaskReport({
    required this.targetId,
    required this.displayName,
    required this.path,
    required this.state,
    this.vaultId,
    this.taskCount = 0,
    this.errorCode,
    this.diagnosticCode,
    this.errorMessage,
    this.rulesLoadError,
  });

  final String targetId;
  final String displayName;
  final String path;
  final VaultTaskLoadState state;
  final String? vaultId;
  final int taskCount;
  final BlinkErrorCode? errorCode;
  final String? diagnosticCode;
  final String? errorMessage;
  final String? rulesLoadError;

  bool get isAvailable => state == VaultTaskLoadState.ok;

  bool get hasWarning => !isAvailable || rulesLoadError != null;
}

/// Aggregated cross-vault task snapshot (`INV-03`, `INV-11`).
@immutable
final class CrossVaultTasksSnapshot {
  CrossVaultTasksSnapshot({
    required List<GlobalVaultTask> tasks,
    required List<VaultTaskReport> vaultReports,
  }) : tasks = List<GlobalVaultTask>.unmodifiable(tasks),
       vaultReports = List<VaultTaskReport>.unmodifiable(vaultReports);

  final List<GlobalVaultTask> tasks;
  final List<VaultTaskReport> vaultReports;

  List<VaultTaskReport> get unavailableVaults =>
      vaultReports.where((r) => !r.isAvailable).toList(growable: false);

  bool get hasUnavailableVaults => vaultReports.any((r) => !r.isAvailable);

  bool get hasWarnings => vaultReports.any((r) => r.hasWarning);
}

/// Aggregates tasks across all registered format 2 vaults (active + inactive)
/// and atomically writes back checkbox status toggles without leaking SQLite
/// handles or violating `INV-01`/`INV-03`/`INV-06`/`INV-07`/`INV-11`.
final class CrossVaultTaskService {
  CrossVaultTaskService();

  final Map<String, Future<void>> _vaultWriteChains = <String, Future<void>>{};

  /// Queries tasks across [targets] matching [query].
  ///
  /// - Active open [activeFileVault] is queried directly in-process with zero
  ///   duplicate SQLite handles.
  /// - Inactive vaults are inspected and queried strictly read-only
  ///   (`OpenMode.readOnly` + `PRAGMA query_only=ON`) in a background isolate
  ///   when [runInactiveInIsolate] is `true`, closing every handle in `finally`.
  /// - Unavailable, mismatched, or failing vaults are reported individually in
  ///   [CrossVaultTasksSnapshot.vaultReports] without blocking healthy vaults.
  Future<CrossVaultTasksSnapshot> queryTasks({
    required List<CrossVaultTarget> targets,
    required BlinkChannel expectedChannel,
    CrossVaultTaskQuery query = const CrossVaultTaskQuery(),
    FileVault? activeFileVault,
    bool runInactiveInIsolate = true,
  }) async {
    final activeF2Key = (activeFileVault != null && activeFileVault.isOpen)
        ? VaultDirectoryValidator.canonicalizeDirectoryPath(
            activeFileVault.layout.root.path,
          )
        : null;

    final filteredTargets = <CrossVaultTarget>[];
    final seenCanonical = <String>{};
    for (final target in targets) {
      if (query.vaultTargetIds != null &&
          !query.vaultTargetIds!.contains(target.id)) {
        continue;
      }
      final canonical = VaultDirectoryValidator.canonicalizeDirectoryPath(
        target.directory.path,
      );
      if (canonical.isNotEmpty && !seenCanonical.add(canonical)) {
        continue;
      }
      filteredTargets.add(target);
    }

    if (filteredTargets.isEmpty) {
      return CrossVaultTasksSnapshot(
        tasks: const <GlobalVaultTask>[],
        vaultReports: const <VaultTaskReport>[],
      );
    }

    final resultsByIndex =
        List<({List<GlobalVaultTask> tasks, VaultTaskReport report})?>.filled(
          filteredTargets.length,
          null,
        );
    final inactiveSlots = <int>[];
    final inactiveInputs = <_InactiveVaultQueryInput>[];

    for (var i = 0; i < filteredTargets.length; i++) {
      final target = filteredTargets[i];
      final canonical = VaultDirectoryValidator.canonicalizeDirectoryPath(
        target.directory.path,
      );
      if (activeF2Key != null &&
          canonical == activeF2Key &&
          activeFileVault != null &&
          activeFileVault.isOpen) {
        resultsByIndex[i] = _queryActiveFormat2Vault(
          target: target,
          vault: activeFileVault,
          expectedChannel: expectedChannel,
          query: query,
        );
      } else {
        // Wait for any in-flight inactive-vault write to finish checkpointing
        // before opening a read-only handle on the same database.
        final pendingWrite = _vaultWriteChains[canonical];
        if (pendingWrite != null) {
          await pendingWrite;
        }
        inactiveSlots.add(i);
        inactiveInputs.add(
          _InactiveVaultQueryInput(
            targetId: target.id,
            displayName: target.displayName,
            path: target.directory.path,
            expectedVaultId: target.expectedVaultId,
            expectedChannelWire: expectedChannel.wireValue,
            statusWires: query.statuses
                ?.map((s) => s.wireValue)
                .toList(growable: false),
            privacyFilterWire: query.privacyFilter?.wireValue,
            focusDate: query.focusDate,
            normalOnly: query.scope == PrivacyScope.normalOnly,
            includeExcluded: query.includeExcluded,
          ),
        );
      }
    }

    if (inactiveInputs.isNotEmpty) {
      final inactiveResults = runInactiveInIsolate
          ? await Isolate.run<List<_InactiveVaultQueryOutput>>(
              () => _queryInactiveVaultsSync(inactiveInputs),
            )
          : _queryInactiveVaultsSync(inactiveInputs);
      for (var j = 0; j < inactiveSlots.length; j++) {
        final out = inactiveResults[j];
        resultsByIndex[inactiveSlots[j]] = (
          tasks: out.tasks,
          report: out.report,
        );
      }
    }

    final allTasks = <GlobalVaultTask>[];
    final allReports = <VaultTaskReport>[];
    for (final slot in resultsByIndex) {
      if (slot == null) {
        continue;
      }
      allTasks.addAll(slot.tasks);
      allReports.add(slot.report);
    }

    return CrossVaultTasksSnapshot(tasks: allTasks, vaultReports: allReports);
  }

  /// Atomically updates [task]'s status to [newStatus] in [target], updating
  /// source Markdown, history, derived index, and sync outbox consistently
  /// (`INV-01`, `INV-07`).
  Future<GlobalVaultTask> updateTaskStatus({
    required GlobalVaultTask task,
    required CrossVaultTarget target,
    required TaskStatus newStatus,
    required BlinkChannel expectedChannel,
    FileVault? activeFileVault,
    FileSyncEngine? activeFileSyncEngine,
    String? deviceId,
    String? deviceName,
  }) async {
    if (task.vaultTargetId != target.id) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Task vaultTargetId does not match target.id',
      );
    }

    final canonicalTarget = VaultDirectoryValidator.canonicalizeDirectoryPath(
      target.directory.path,
    );
    final activeF2Key = (activeFileVault != null && activeFileVault.isOpen)
        ? VaultDirectoryValidator.canonicalizeDirectoryPath(
            activeFileVault.layout.root.path,
          )
        : null;

    // 1. Active open format 2 vault (preserves EchoSuppressor + VaultPathLock).
    if (activeF2Key != null &&
        canonicalTarget == activeF2Key &&
        activeFileVault != null &&
        activeFileVault.isOpen) {
      if (task.fileId == null || task.lineIndex == null) {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message: 'Task does not carry a valid format 2 file/line locator',
        );
      }
      if (activeFileVault.meta.channel != expectedChannel) {
        throw BlinkException(
          code: BlinkErrorCode.channelMismatch,
          message:
              'Active vault channel "${activeFileVault.meta.channel.wireValue}" '
              'does not match expected "${expectedChannel.wireValue}"',
        );
      }
      final prevSha = activeFileVault.index.byId(task.fileId!)?.contentSha256;
      final updated = await activeFileVault.repository.updateTaskStatus(
        fileId: task.fileId!,
        lineIndex: task.lineIndex!,
        status: newStatus,
        expectedFingerprint: task.fingerprint,
      );
      if (activeFileSyncEngine != null) {
        await _recordFilePutIfEligible(
          activeFileSyncEngine,
          updated.fileId,
          baseSha256: prevSha,
        );
      } else if (target.syncEnabled ||
          _hasFileSyncTables(activeFileVault.mainDatabase)) {
        final transientSync = FileSyncEngine(
          vault: activeFileVault,
          config: FileSyncConfig(targetCapabilities: _hostSyncCapabilities()),
        );
        try {
          await _recordFilePutIfEligible(
            transientSync,
            updated.fileId,
            baseSha256: prevSha,
          );
        } finally {
          await transientSync.dispose();
        }
      }
      return _globalTaskFromDerived(
        target: target,
        vaultId: activeFileVault.meta.vaultId,
        derived: updated,
      );
    }

    // 2. Inactive vaults (serialized per canonical vault path).
    return _runSerializedForVault<GlobalVaultTask>(canonicalTarget, () async {
      final rootDir = Directory(
        path_rules.stripExtendedLengthPrefix(target.directory.path),
      );
      if (!await rootDir.exists()) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message: 'Vault folder is missing or unavailable',
          retryable: true,
          diagnostics: const <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.vaultUnavailable,
              message: 'vault directory not found',
            ),
          ],
        );
      }

      return _updateInactiveFormat2Task(
        task: task,
        target: target,
        newStatus: newStatus,
        expectedChannel: expectedChannel,
        deviceId: deviceId,
        deviceName: deviceName,
      );
    });
  }

  // ---------------------------------------------------------------------------
  // Active vault queries
  // ---------------------------------------------------------------------------

  ({List<GlobalVaultTask> tasks, VaultTaskReport report})
  _queryActiveFormat2Vault({
    required CrossVaultTarget target,
    required FileVault vault,
    required BlinkChannel expectedChannel,
    required CrossVaultTaskQuery query,
  }) {
    if (vault.meta.channel != expectedChannel) {
      return (
        tasks: const <GlobalVaultTask>[],
        report: VaultTaskReport(
          targetId: target.id,
          displayName: target.displayName,
          path: target.directory.path,
          vaultId: vault.meta.vaultId,
          state: VaultTaskLoadState.channelMismatch,
          errorCode: BlinkErrorCode.channelMismatch,
          errorMessage:
              'Vault channel "${vault.meta.channel.wireValue}" does not match '
              'expected "${expectedChannel.wireValue}"',
        ),
      );
    }
    if (query.scope == PrivacyScope.normalOnly &&
        query.privacyFilter == PrivacyLevel.private) {
      return (
        tasks: const <GlobalVaultTask>[],
        report: VaultTaskReport(
          targetId: target.id,
          displayName: target.displayName,
          path: target.directory.path,
          vaultId: vault.meta.vaultId,
          state: VaultTaskLoadState.ok,
          taskCount: 0,
          rulesLoadError: vault.rulesLoadError,
        ),
      );
    }

    try {
      final rawTasks = vault.repository.listTasks(
        statuses: query.statuses,
        focusDate: query.focusDate,
        scope: query.scope,
        includeExcluded: query.includeExcluded,
      );
      final mapped = <GlobalVaultTask>[];
      for (final item in rawTasks) {
        if (query.privacyFilter != null &&
            item.privacyLevel != query.privacyFilter) {
          continue;
        }
        mapped.add(
          _globalTaskFromDerived(
            target: target,
            vaultId: vault.meta.vaultId,
            derived: item,
          ),
        );
      }
      return (
        tasks: mapped,
        report: VaultTaskReport(
          targetId: target.id,
          displayName: target.displayName,
          path: target.directory.path,
          vaultId: vault.meta.vaultId,
          state: VaultTaskLoadState.ok,
          taskCount: mapped.length,
          rulesLoadError: vault.rulesLoadError,
        ),
      );
    } on BlinkException catch (error) {
      return (
        tasks: const <GlobalVaultTask>[],
        report: VaultTaskReport(
          targetId: target.id,
          displayName: target.displayName,
          path: target.directory.path,
          vaultId: vault.meta.vaultId,
          state: VaultTaskLoadState.ioError,
          errorCode: error.code,
          diagnosticCode: error.diagnostics.isEmpty
              ? null
              : error.diagnostics.first.code,
          errorMessage: error.message,
        ),
      );
    } catch (error) {
      return (
        tasks: const <GlobalVaultTask>[],
        report: VaultTaskReport(
          targetId: target.id,
          displayName: target.displayName,
          path: target.directory.path,
          vaultId: vault.meta.vaultId,
          state: VaultTaskLoadState.ioError,
          errorCode: BlinkErrorCode.ioError,
          errorMessage: '$error',
        ),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Inactive vault updates
  // ---------------------------------------------------------------------------

  Future<GlobalVaultTask> _updateInactiveFormat2Task({
    required GlobalVaultTask task,
    required CrossVaultTarget target,
    required TaskStatus newStatus,
    required BlinkChannel expectedChannel,
    String? deviceId,
    String? deviceName,
  }) async {
    if (task.fileId == null || task.lineIndex == null) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Task does not carry a valid format 2 file/line locator',
      );
    }
    final layout = FileVaultLayout(target.directory);
    final meta = await FileVaultMetaStore.load(
      layout.vaultJsonFile,
      expectedChannel: expectedChannel,
    );
    if (target.expectedVaultId != null &&
        target.expectedVaultId != meta.vaultId) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Vault identity at ${target.displayName} changed on disk',
        diagnostics: const <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.dbIdentityMismatch,
            message: 'vault_id does not match registered expectedVaultId',
            path: 'vault.json',
          ),
        ],
      );
    }

    final vault = await FileVault.open(
      FileVaultConfig(
        vaultDir: target.directory,
        expectedChannel: expectedChannel,
        deviceId: deviceId,
        deviceName: deviceName,
      ),
    );
    try {
      final existingRecord = vault.index.byId(task.fileId!);
      if (existingRecord == null || existingRecord.isDeleted) {
        throw BlinkException(
          code: BlinkErrorCode.notFound,
          message: 'File ${task.fileId} not found in vault',
        );
      }
      if (vault.rulesMatcher.isIgnored(existingRecord.osRelPath)) {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message: 'Task source file is excluded by .blink-rules.json',
        );
      }
      final prevSha = existingRecord.contentSha256;
      final updated = await vault.repository.updateTaskStatus(
        fileId: task.fileId!,
        lineIndex: task.lineIndex!,
        status: newStatus,
        expectedFingerprint: task.fingerprint,
      );

      if (target.syncEnabled || _hasFileSyncTables(vault.mainDatabase)) {
        final syncEngine = FileSyncEngine(
          vault: vault,
          config: FileSyncConfig(targetCapabilities: _hostSyncCapabilities()),
        );
        try {
          await _recordFilePutIfEligible(
            syncEngine,
            updated.fileId,
            baseSha256: prevSha,
          );
        } finally {
          await syncEngine.dispose();
        }
      }

      return _globalTaskFromDerived(
        target: target,
        vaultId: vault.meta.vaultId,
        derived: updated,
      );
    } finally {
      await vault.close();
    }
  }

  // ---------------------------------------------------------------------------
  // Serialization & sync helpers
  // ---------------------------------------------------------------------------

  Future<T> _runSerializedForVault<T>(
    String canonicalPath,
    Future<T> Function() action,
  ) async {
    final previous = _vaultWriteChains[canonicalPath] ?? Future<void>.value();
    final gate = Completer<void>();
    _vaultWriteChains[canonicalPath] = gate.future;
    try {
      await previous;
      return await action();
    } finally {
      if (identical(_vaultWriteChains[canonicalPath], gate.future)) {
        _vaultWriteChains.remove(canonicalPath);
      }
      gate.complete();
    }
  }

  static bool _hasFileSyncTables(Database db) {
    final rows = db.select(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('sync_oplog', 'outbox_ops', 'file_sync_meta')",
    );
    return rows.length == 3;
  }

  static Future<void> _recordFilePutIfEligible(
    FileSyncEngine engine,
    String fileId, {
    required String? baseSha256,
  }) async {
    final record = engine.vault.index.byId(fileId);
    if (record == null ||
        record.isDeleted ||
        engine.vault.rulesMatcher.isIgnored(record.osRelPath)) {
      return;
    }
    try {
      await engine.recordFilePut(
        fileId,
        baseSha256: baseSha256,
        opOrigin: 'app',
      );
    } on BlinkException catch (error) {
      // Oversized files stay intact locally and already logged an honest
      // `sync_notices` row inside `recordFilePut`; never fail the local toggle.
      final isOversized = error.diagnostics.any(
        (d) => d.code == FileSyncDiagnosticCodes.fileSizeLimitExceeded,
      );
      if (!isOversized) {
        rethrow;
      }
    }
  }

  static SyncTargetPlatformCapabilities _hostSyncCapabilities() {
    if (Platform.isWindows) {
      return const SyncTargetPlatformCapabilities.windowsNtfs();
    }
    if (Platform.isMacOS) {
      return const SyncTargetPlatformCapabilities.macOsApfs();
    }
    return const SyncTargetPlatformCapabilities.linuxPosix();
  }

  static GlobalVaultTask _globalTaskFromDerived({
    required CrossVaultTarget target,
    required String vaultId,
    required DerivedFileTask derived,
  }) => GlobalVaultTask(
    vaultTargetId: target.id,
    vaultId: vaultId,
    vaultDisplayName: target.displayName,
    vaultPath: target.directory.path,
    title: derived.title,
    status: derived.status,
    privacyLevel: derived.privacyLevel,
    sourceDisplayName: _deriveFormat2SourceTitle(
      fileTitle: derived.fileTitle,
      relPath: derived.relPath,
    ),
    focusDate: derived.focusDate,
    fileId: derived.fileId,
    relPath: derived.relPath,
    osRelPath: derived.osRelPath,
    lineIndex: derived.lineIndex,
    normalizedText: derived.normalizedText,
    occurrenceIndex: derived.occurrenceIndex,
  );
}

// -----------------------------------------------------------------------------
// Isolate-friendly inactive vault read-only query worker
// -----------------------------------------------------------------------------

@immutable
final class _InactiveVaultQueryInput {
  const _InactiveVaultQueryInput({
    required this.targetId,
    required this.displayName,
    required this.path,
    required this.expectedVaultId,
    required this.expectedChannelWire,
    required this.statusWires,
    required this.privacyFilterWire,
    required this.focusDate,
    required this.normalOnly,
    required this.includeExcluded,
  });

  final String targetId;
  final String displayName;
  final String path;
  final String? expectedVaultId;
  final String expectedChannelWire;
  final List<String>? statusWires;
  final String? privacyFilterWire;
  final String? focusDate;
  final bool normalOnly;
  final bool includeExcluded;
}

@immutable
final class _InactiveVaultQueryOutput {
  const _InactiveVaultQueryOutput({required this.tasks, required this.report});

  final List<GlobalVaultTask> tasks;
  final VaultTaskReport report;
}

List<_InactiveVaultQueryOutput> _queryInactiveVaultsSync(
  List<_InactiveVaultQueryInput> inputs,
) {
  final outputs = <_InactiveVaultQueryOutput>[];
  for (final input in inputs) {
    outputs.add(_querySingleInactiveVaultSync(input));
  }
  return outputs;
}

_InactiveVaultQueryOutput _querySingleInactiveVaultSync(
  _InactiveVaultQueryInput input,
) {
  final expectedChannel = BlinkChannel.tryParse(input.expectedChannelWire);
  if (expectedChannel == null) {
    return _fail(
      input,
      state: VaultTaskLoadState.ioError,
      errorCode: BlinkErrorCode.invalidArgument,
      message: 'Unknown channel "${input.expectedChannelWire}"',
    );
  }

  final rawPath = path_rules.stripExtendedLengthPrefix(input.path);
  if (rawPath.trim().isEmpty) {
    return _fail(
      input,
      state: VaultTaskLoadState.unavailable,
      errorCode: BlinkErrorCode.ioError,
      diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
      message: 'Vault path is empty',
    );
  }

  final dir = Directory(p.normalize(p.absolute(rawPath)));
  final rootIo = path_rules.toExtendedLengthPath(dir.path);
  final rootType = _entityTypeSync(rootIo, followLinks: true);
  if (rootType == FileSystemEntityType.notFound) {
    return _fail(
      input,
      state: VaultTaskLoadState.unavailable,
      errorCode: BlinkErrorCode.ioError,
      diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
      message: 'Vault folder is missing or its drive is not mounted',
    );
  }
  if (rootType != FileSystemEntityType.directory) {
    return _fail(
      input,
      state: VaultTaskLoadState.unavailable,
      errorCode: BlinkErrorCode.ioError,
      diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
      message: 'Vault path is not a readable directory',
    );
  }

  // Verify readability without mutating anything.
  try {
    Directory(rootIo).listSync(followLinks: false);
  } on FileSystemException catch (error) {
    return _fail(
      input,
      state: VaultTaskLoadState.unavailable,
      errorCode: BlinkErrorCode.ioError,
      diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
      message: 'Vault folder cannot be read: $error',
    );
  }

  final layout = FileVaultLayout(dir);
  final probe = FileVaultMetaStore.probeSync(
    File(path_rules.toExtendedLengthPath(layout.vaultJsonFile.path)),
  );
  switch (probe.kind) {
    case VaultJsonKind.missing:
      return _fail(
        input,
        state: VaultTaskLoadState.unavailable,
        errorCode: BlinkErrorCode.ioError,
        diagnosticCode: FileVaultDiagnosticCodes.vaultJsonMissing,
        message: 'vault.json is missing',
      );
    case VaultJsonKind.invalid:
      return _fail(
        input,
        state: VaultTaskLoadState.unavailable,
        errorCode: BlinkErrorCode.ioError,
        diagnosticCode: FileVaultDiagnosticCodes.vaultJsonInvalid,
        message: 'vault.json is invalid (${probe.error}); left untouched',
      );
    case VaultJsonKind.unsupportedLegacy:
      return _fail(
        input,
        vaultId: probe.vaultId,
        state: VaultTaskLoadState.formatUnsupported,
        errorCode: BlinkErrorCode.protocolMismatch,
        diagnosticCode: FileVaultDiagnosticCodes.unsupportedVaultFormat,
        message:
            'Vault uses unsupported legacy format_version=${probe.formatVersion}; '
            'BLINK only supports format $fileVaultFormatVersion (left untouched)',
      );
    case VaultJsonKind.newer:
      return _fail(
        input,
        state: VaultTaskLoadState.formatUnsupported,
        errorCode: BlinkErrorCode.protocolMismatch,
        diagnosticCode: FileVaultDiagnosticCodes.requiresNewerBlink,
        message: 'Vault requires a newer BLINK (format=${probe.formatVersion})',
      );
    case VaultJsonKind.format2:
      return _queryInactiveFormat2Sync(
        input: input,
        layout: layout,
        probe: probe,
        expectedChannel: expectedChannel,
      );
  }
}

_InactiveVaultQueryOutput _queryInactiveFormat2Sync({
  required _InactiveVaultQueryInput input,
  required FileVaultLayout layout,
  required VaultJsonProbe probe,
  required BlinkChannel expectedChannel,
}) {
  final schemaVersion = probe.schemaVersion!;
  final vaultId = probe.vaultId!;
  if (schemaVersion > fileVaultSchemaVersion) {
    return _fail(
      input,
      vaultId: vaultId,
      state: VaultTaskLoadState.formatUnsupported,
      errorCode: BlinkErrorCode.protocolMismatch,
      diagnosticCode: FileVaultDiagnosticCodes.requiresNewerBlink,
      message: 'Vault requires a newer BLINK (schema=$schemaVersion)',
    );
  }
  if (schemaVersion < fileVaultSchemaVersion) {
    return _fail(
      input,
      vaultId: vaultId,
      state: VaultTaskLoadState.unavailable,
      errorCode: BlinkErrorCode.ioError,
      diagnosticCode: FileVaultDiagnosticCodes.vaultJsonInvalid,
      message:
          'format 2 vault.json has schema_version $schemaVersion < '
          '$fileVaultSchemaVersion',
    );
  }
  if (probe.channel != expectedChannel) {
    return _fail(
      input,
      vaultId: vaultId,
      state: VaultTaskLoadState.channelMismatch,
      errorCode: BlinkErrorCode.channelMismatch,
      message:
          'Vault channel "${probe.channel?.wireValue}" does not match '
          'expected "${expectedChannel.wireValue}"',
    );
  }
  if (input.expectedVaultId != null && input.expectedVaultId != vaultId) {
    return _fail(
      input,
      vaultId: vaultId,
      state: VaultTaskLoadState.dbIdentityMismatch,
      errorCode: BlinkErrorCode.ioError,
      diagnosticCode: FileVaultDiagnosticCodes.dbIdentityMismatch,
      message: 'Vault identity at this path differs from registered vault_id',
    );
  }

  final rulesLoad = VaultRulesStore.loadSync(
    File(path_rules.toExtendedLengthPath(layout.rulesFile.path)),
  );
  final matcher = VaultRulesMatcher(rulesLoad.config);

  final dbIoPath = path_rules.toExtendedLengthPath(
    p.absolute(layout.mainDbFile.path),
  );
  if (_entityTypeSync(dbIoPath) != FileSystemEntityType.file) {
    return _fail(
      input,
      vaultId: vaultId,
      state: VaultTaskLoadState.indexNotBuilt,
      errorCode: BlinkErrorCode.notFound,
      diagnosticCode: FileVaultDiagnosticCodes.vaultIndexNotBuilt,
      message:
          'Vault index (.blink/db/blink.db) has not been built yet; '
          'switch to this vault once to index its files',
      rulesLoadError: rulesLoad.error,
    );
  }

  Database? db;
  try {
    db = sqlite3.open(dbIoPath, mode: OpenMode.readOnly);
    db.execute('PRAGMA busy_timeout=5000;');
    db.execute('PRAGMA query_only=ON;');

    final dbCheck = _validateDbMetaSync(
      db: db,
      expectedVaultId: vaultId,
      expectedChannel: expectedChannel,
      maxSchemaVersion: fileVaultSchemaVersion,
    );
    if (dbCheck != null) {
      return _fail(
        input,
        vaultId: vaultId,
        state: dbCheck.state,
        errorCode: dbCheck.errorCode,
        diagnosticCode: dbCheck.diagnosticCode,
        message: dbCheck.message,
        rulesLoadError: rulesLoad.error,
      );
    }

    final requiredObject = input.normalOnly
        ? 'v_normal_file_tasks'
        : 'file_tasks';
    final hasTableOrView = db.select(
      "SELECT 1 FROM sqlite_master WHERE type IN ('table', 'view') "
      'AND name = ? LIMIT 1',
      <Object?>[requiredObject],
    ).isNotEmpty;
    if (!hasTableOrView) {
      return _fail(
        input,
        vaultId: vaultId,
        state: VaultTaskLoadState.indexNotBuilt,
        errorCode: BlinkErrorCode.notFound,
        diagnosticCode: FileVaultDiagnosticCodes.vaultIndexNotBuilt,
        message:
            'Vault task index tables are missing; switch to vault to rebuild',
        rulesLoadError: rulesLoad.error,
      );
    }

    if (input.normalOnly &&
        input.privacyFilterWire == PrivacyLevel.private.wireValue) {
      return _InactiveVaultQueryOutput(
        tasks: const <GlobalVaultTask>[],
        report: VaultTaskReport(
          targetId: input.targetId,
          displayName: input.displayName,
          path: input.path,
          vaultId: vaultId,
          state: VaultTaskLoadState.ok,
          taskCount: 0,
          rulesLoadError: rulesLoad.error,
        ),
      );
    }

    final ResultSet rows;
    final args = <Object?>[];
    if (input.normalOnly) {
      final where = <String>[];
      if (input.statusWires != null && input.statusWires!.isNotEmpty) {
        final ph = List<String>.filled(
          input.statusWires!.length,
          '?',
        ).join(', ');
        where.add('status IN ($ph)');
        args.addAll(input.statusWires!);
      }
      if (input.focusDate != null) {
        where.add('focus_date = ?');
        args.add(input.focusDate);
      }
      final whereSql = where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}';
      rows = db.select(
        'SELECT file_id, line_index, status, title, normalized_text, '
        "occurrence_index, focus_date, rel_path, os_rel_path, file_title, 'normal' AS privacy_level "
        'FROM v_normal_file_tasks $whereSql '
        'ORDER BY rel_path ASC, line_index ASC',
        args,
      );
    } else {
      final where = <String>['vf.deleted_at IS NULL'];
      if (input.statusWires != null && input.statusWires!.isNotEmpty) {
        final ph = List<String>.filled(
          input.statusWires!.length,
          '?',
        ).join(', ');
        where.add('t.status IN ($ph)');
        args.addAll(input.statusWires!);
      }
      if (input.focusDate != null) {
        where.add('p.focus_date = ?');
        args.add(input.focusDate);
      }
      if (input.privacyFilterWire != null) {
        where.add("COALESCE(fp.privacy_level, 'normal') = ?");
        args.add(input.privacyFilterWire);
      }
      rows = db.select(
        'SELECT t.file_id, t.line_index, t.status, t.title, t.normalized_text, '
        't.occurrence_index, p.focus_date, vf.rel_path, vf.os_rel_path, '
        "vf.title AS file_title, COALESCE(fp.privacy_level, 'normal') AS privacy_level "
        'FROM file_tasks t '
        'INNER JOIN vault_files vf ON vf.file_id = t.file_id '
        'LEFT JOIN file_privacy fp ON fp.file_id = vf.file_id '
        'LEFT JOIN file_task_plans p '
        '  ON p.file_id = t.file_id '
        '  AND p.normalized_text = t.normalized_text '
        '  AND p.occurrence_index = t.occurrence_index '
        'WHERE ${where.join(' AND ')} '
        'ORDER BY vf.rel_path ASC, t.line_index ASC',
        args,
      );
    }

    final tasks = <GlobalVaultTask>[];
    for (final row in rows) {
      final relPath = row['rel_path'] as String;
      final osRelPath = row['os_rel_path'] as String;
      if (FileVaultLayout.isRulesFilePath(osRelPath)) {
        continue;
      }
      final fileScope = matcher.scopeForPath(relPath);
      if (fileScope.isIgnored) {
        continue;
      }
      if (!input.includeExcluded && fileScope.excludeFromTasks) {
        continue;
      }
      tasks.add(
        GlobalVaultTask(
          vaultTargetId: input.targetId,
          vaultId: vaultId,
          vaultDisplayName: input.displayName,
          vaultPath: input.path,
          title: row['title'] as String,
          status:
              TaskStatus.tryParse(row['status'] as String) ?? TaskStatus.open,
          privacyLevel:
              PrivacyLevel.tryParse(row['privacy_level'] as String) ??
              PrivacyLevel.normal,
          sourceDisplayName: _deriveFormat2SourceTitle(
            fileTitle: row['file_title'] as String?,
            relPath: relPath,
          ),
          focusDate: row['focus_date'] as String?,
          fileId: row['file_id'] as String,
          relPath: relPath,
          osRelPath: osRelPath,
          lineIndex: row['line_index'] as int,
          normalizedText: row['normalized_text'] as String,
          occurrenceIndex: row['occurrence_index'] as int,
        ),
      );
    }

    return _InactiveVaultQueryOutput(
      tasks: tasks,
      report: VaultTaskReport(
        targetId: input.targetId,
        displayName: input.displayName,
        path: input.path,
        vaultId: vaultId,
        state: VaultTaskLoadState.ok,
        taskCount: tasks.length,
        rulesLoadError: rulesLoad.error,
      ),
    );
  } on SqliteException catch (error) {
    return _fail(
      input,
      vaultId: vaultId,
      state: VaultTaskLoadState.ioError,
      errorCode: BlinkErrorCode.ioError,
      diagnosticCode: FileVaultDiagnosticCodes.vaultUnavailable,
      message: 'Failed to read vault task index: $error',
      rulesLoadError: rulesLoad.error,
    );
  } finally {
    db?.close();
  }
}

({
  VaultTaskLoadState state,
  BlinkErrorCode errorCode,
  String? diagnosticCode,
  String message,
})?
_validateDbMetaSync({
  required Database db,
  required String expectedVaultId,
  required BlinkChannel expectedChannel,
  required int maxSchemaVersion,
}) {
  final hasMeta = db
      .select(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'vault_meta' LIMIT 1",
      )
      .isNotEmpty;
  if (!hasMeta) {
    return null;
  }
  String? readValue(String key) {
    final rows = db.select(
      'SELECT value FROM vault_meta WHERE key = ? LIMIT 1',
      <Object?>[key],
    );
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  final dbSchema = int.tryParse(readValue('schema_version') ?? '');
  if (dbSchema != null && dbSchema > maxSchemaVersion) {
    return (
      state: VaultTaskLoadState.formatUnsupported,
      errorCode: BlinkErrorCode.protocolMismatch,
      diagnosticCode: FileVaultDiagnosticCodes.requiresNewerBlink,
      message:
          'Database schema_version $dbSchema exceeds supported version '
          '$maxSchemaVersion',
    );
  }
  final dbChannel = readValue('channel');
  if (dbChannel != null && dbChannel != expectedChannel.wireValue) {
    return (
      state: VaultTaskLoadState.channelMismatch,
      errorCode: BlinkErrorCode.channelMismatch,
      diagnosticCode: null,
      message:
          'Database channel "$dbChannel" does not match expected channel '
          '"${expectedChannel.wireValue}"',
    );
  }
  final dbVaultId = readValue('vault_id');
  if (dbVaultId != null && dbVaultId != expectedVaultId) {
    return (
      state: VaultTaskLoadState.dbIdentityMismatch,
      errorCode: BlinkErrorCode.ioError,
      diagnosticCode: FileVaultDiagnosticCodes.dbIdentityMismatch,
      message: 'Database vault_id differs from vault.json',
    );
  }
  return null;
}

_InactiveVaultQueryOutput _fail(
  _InactiveVaultQueryInput input, {
  required VaultTaskLoadState state,
  required BlinkErrorCode errorCode,
  required String message,
  String? diagnosticCode,
  String? vaultId,
  String? rulesLoadError,
}) => _InactiveVaultQueryOutput(
  tasks: const <GlobalVaultTask>[],
  report: VaultTaskReport(
    targetId: input.targetId,
    displayName: input.displayName,
    path: input.path,
    vaultId: vaultId,
    state: state,
    taskCount: 0,
    errorCode: errorCode,
    diagnosticCode: diagnosticCode,
    errorMessage: message,
    rulesLoadError: rulesLoadError,
  ),
);

String _deriveFormat2SourceTitle({
  required String? fileTitle,
  required String relPath,
}) {
  final trimmedTitle = fileTitle?.trim();
  if (trimmedTitle != null && trimmedTitle.isNotEmpty) {
    return trimmedTitle;
  }
  final slash = relPath.lastIndexOf('/');
  final base = slash < 0 ? relPath : relPath.substring(slash + 1);
  final (:stem, :ext) = path_rules.splitStemAndExt(base);
  return stem.isNotEmpty ? stem : relPath;
}

FileSystemEntityType _entityTypeSync(String path, {bool followLinks = false}) {
  try {
    return FileSystemEntity.typeSync(path, followLinks: followLinks);
  } on FileSystemException {
    return FileSystemEntityType.notFound;
  }
}
