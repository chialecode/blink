import 'dart:async';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';

/// Application controller coordinating format 1 -> format 2 vault migration,
/// startup recovery, 30-day rollback, and `.blink/legacy/` archive cleanup
/// (`docs/design/file-vault.md` §10, `SPK-FV-05`).
///
/// Decoupled from `BlinkWorkspaceController` via lifecycle hooks
/// ([onPauseVaultWork], [onResumeVaultWork], [onVaultFormatChanged]) so the
/// migration flow stays modular and testable independently of `#73`.
final class BlinkMigrationController extends ChangeNotifier {
  BlinkMigrationController({
    required this.vaultDir,
    required this.expectedChannel,
    required this.localDeviceId,
    this.localDeviceName,
    this.isAndroidCoRooted = false,
    this.folders = const FileVaultFolderSettings(),
    this.service = const VaultMigrationService(),
    this.clock,
    this.tzOffsetMinutes,
    this.availableDiskBytesProvider,
    this.onPauseVaultWork,
    this.onResumeVaultWork,
    this.onVaultFormatChanged,
  });

  final Directory vaultDir;
  final BlinkChannel expectedChannel;
  final String localDeviceId;
  final String? localDeviceName;
  final bool isAndroidCoRooted;
  final FileVaultFolderSettings folders;
  final VaultMigrationService service;
  final VaultClock? clock;
  final int? tzOffsetMinutes;
  final DiskFreeBytesProvider? availableDiskBytesProvider;

  /// Invoked right before backup/migration/rollback starts so the host app
  /// closes SQLite handles and pauses local editing, quick capture, and sync.
  final Future<void> Function()? onPauseVaultWork;

  /// Invoked after migration/rollback finishes or fails so the host app can
  /// resume normal workspace operations.
  final Future<void> Function()? onResumeVaultWork;

  /// Invoked after a migration commit or rollback flips the vault format.
  final Future<void> Function(int newFormatVersion)? onVaultFormatChanged;

  VaultMigrationStatusSnapshot? _status;
  MigrationDryRunReport? _dryRunReport;
  MigrationProgress? _progress;
  MigrationResult? _lastMigrationResult;
  MigrationRecoveryResult? _lastRecoveryResult;
  RollbackResult? _lastRollbackResult;
  LegacyCleanupResult? _lastCleanupResult;
  bool _isBusy = false;
  bool _isPausedForMigration = false;
  String? _lastError;
  String? _lastNotice;
  bool _disposed = false;

  VaultMigrationStatusSnapshot? get status => _status;
  MigrationDryRunReport? get dryRunReport => _dryRunReport;
  MigrationProgress? get progress => _progress;
  MigrationResult? get lastMigrationResult => _lastMigrationResult;
  MigrationRecoveryResult? get lastRecoveryResult => _lastRecoveryResult;
  RollbackResult? get lastRollbackResult => _lastRollbackResult;
  LegacyCleanupResult? get lastCleanupResult => _lastCleanupResult;
  bool get isBusy => _isBusy;

  /// `true` while local editing, quick capture, and sync are paused during
  /// backup, build, commit, recovery, or rollback (`docs/design/file-vault.md` §10).
  bool get isPausedForMigration => _isPausedForMigration;

  String? get lastError => _lastError;
  String? get lastNotice => _lastNotice;

  MigrationConfig _buildConfig() => MigrationConfig(
    vaultDir: vaultDir,
    expectedChannel: expectedChannel,
    localDeviceId: localDeviceId,
    localDeviceName: localDeviceName,
    folders: folders,
    clock: clock,
    tzOffsetMinutes: tzOffsetMinutes,
    isAndroidCoRooted: isAndroidCoRooted,
    availableDiskBytesProvider: availableDiskBytesProvider,
  );

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  /// Refreshes current vault format, active migration log, 5-gate rollback
  /// eligibility, and `.blink/legacy/` archive size.
  Future<VaultMigrationStatusSnapshot?> refreshStatus() async {
    try {
      final snapshot = await service.inspectStatus(
        vaultDir: vaultDir,
        expectedChannel: expectedChannel,
        localDeviceId: localDeviceId,
        nowUtc: (clock ?? DateTime.now)().toUtc(),
      );
      _status = snapshot;
      _safeNotify();
      return snapshot;
    } catch (error) {
      _lastError = _friendlyError(error);
      _safeNotify();
      return null;
    }
  }

  /// Runs read-only rehearsal (`dryRun`) with zero disk mutations in [vaultDir].
  Future<MigrationDryRunReport?> runDryRun() async {
    if (_isBusy) {
      return null;
    }
    _isBusy = true;
    _lastError = null;
    _lastNotice = null;
    _progress = const MigrationProgress(
      stage: MigrationProgressStage.dryRunning,
      fraction: 0.25,
      message: '正在只读演练迁移计划（不改动磁盘文件）…',
    );
    _safeNotify();

    try {
      final report = await service.dryRun(_buildConfig());
      _dryRunReport = report;
      _progress = null;
      _lastNotice = report.canProceed
          ? '演练完成：预计生成 ${report.totalGeneratedActiveFiles} 个活动文件与 ${report.totalGeneratedTrashedFiles} 个回收站文件。'
          : '演练发现阻断项，请先处理后再执行迁移。';
      await refreshStatus();
      return report;
    } catch (error) {
      _lastError = _friendlyError(error);
      _progress = MigrationProgress(
        stage: MigrationProgressStage.failed,
        fraction: 0,
        message: _lastError!,
      );
      return null;
    } finally {
      _isBusy = false;
      _safeNotify();
    }
  }

  /// Pauses local editing/capture/sync and executes the full format 1 -> 2 migration.
  Future<MigrationResult?> startMigration() async {
    if (_isBusy) {
      return null;
    }
    _isBusy = true;
    _isPausedForMigration = true;
    _lastError = null;
    _lastNotice = null;
    _progress = const MigrationProgress(
      stage: MigrationProgressStage.flushingDrafts,
      fraction: 0.05,
      message: '已暂停本机编辑、速记与同步，正在准备备份…',
    );
    _safeNotify();

    try {
      await onPauseVaultWork?.call();
      final result = await service.migrate(
        _buildConfig(),
        onProgress: (p) {
          _progress = p;
          _safeNotify();
        },
      );
      _lastMigrationResult = result;
      _lastNotice =
          '迁移已完成：已生成 ${result.log.counts.activeEntries} 条活动内容与 '
          '${result.log.counts.materializedBlobs} 个附件，30 天内支持无损恢复到迁移前。';
      await onVaultFormatChanged?.call(fileVaultFormatVersion);
      await refreshStatus();
      return result;
    } catch (error) {
      _lastError = _friendlyError(error);
      _progress = MigrationProgress(
        stage: MigrationProgressStage.failed,
        fraction: 0,
        message: _lastError!,
      );
      await refreshStatus();
      return null;
    } finally {
      _isPausedForMigration = false;
      _isBusy = false;
      await onResumeVaultWork?.call();
      _safeNotify();
    }
  }

  /// Recovers an interrupted `building`, `committing`, or `rolling_back` run.
  Future<MigrationRecoveryResult?> recoverIfNeeded() async {
    if (_isBusy) {
      return null;
    }
    _isBusy = true;
    _isPausedForMigration = true;
    _lastError = null;
    _lastNotice = null;
    _progress = const MigrationProgress(
      stage: MigrationProgressStage.recovering,
      fraction: 0.4,
      message: '正在按迁移日志幂等前滚恢复…',
    );
    _safeNotify();

    try {
      await onPauseVaultWork?.call();
      final result = await service.recoverInterruptedMigration(
        vaultDir: vaultDir,
        expectedChannel: expectedChannel,
        clock: clock,
      );
      _lastRecoveryResult = result;
      _lastNotice = result.message;
      _progress = null;
      if (result.outcome == MigrationRecoveryOutcome.rolledForwardToFormat2) {
        await onVaultFormatChanged?.call(fileVaultFormatVersion);
      } else if (result.outcome ==
          MigrationRecoveryOutcome.rolledForwardRollbackToFormat1) {
        await onVaultFormatChanged?.call(1);
      }
      await refreshStatus();
      return result;
    } catch (error) {
      _lastError = _friendlyError(error);
      _progress = MigrationProgress(
        stage: MigrationProgressStage.failed,
        fraction: 0,
        message: _lastError!,
      );
      return null;
    } finally {
      _isPausedForMigration = false;
      _isBusy = false;
      await onResumeVaultWork?.call();
      _safeNotify();
    }
  }

  /// Executes 30-day rollback to format 1 after explicit confirmation.
  Future<RollbackResult?> executeRollback({required bool confirmed}) async {
    if (_isBusy) {
      return null;
    }
    if (!confirmed) {
      _lastError = '请先确认恢复到迁移前操作。';
      _safeNotify();
      return null;
    }
    _isBusy = true;
    _isPausedForMigration = true;
    _lastError = null;
    _lastNotice = null;
    _progress = const MigrationProgress(
      stage: MigrationProgressStage.rollingBack,
      fraction: 0.1,
      message: '已暂停本机编辑、速记与同步，正在恢复到迁移前…',
    );
    _safeNotify();

    try {
      await onPauseVaultWork?.call();
      final result = await service.rollbackMigration(
        vaultDir: vaultDir,
        expectedChannel: expectedChannel,
        localDeviceId: localDeviceId,
        confirmed: confirmed,
        clock: clock,
        onProgress: (p) {
          _progress = p;
          _safeNotify();
        },
      );
      _lastRollbackResult = result;
      _dryRunReport = null;
      _lastNotice =
          '已恢复到迁移前（format 1）：导入 ${result.importedDeltaMarkdownCount} 篇迁移后新增/改动笔记，'
          '保留 ${result.movedDeltaBinaryCount} 个其他新增文件。';
      await onVaultFormatChanged?.call(1);
      await refreshStatus();
      return result;
    } catch (error) {
      _lastError = _friendlyError(error);
      _progress = MigrationProgress(
        stage: MigrationProgressStage.failed,
        fraction: 0,
        message: _lastError!,
      );
      await refreshStatus();
      return null;
    } finally {
      _isPausedForMigration = false;
      _isBusy = false;
      await onResumeVaultWork?.call();
      _safeNotify();
    }
  }

  /// Cleans `.blink/legacy/` archive after explicit confirmation.
  Future<LegacyCleanupResult?> cleanupLegacyArchive({
    required bool confirmed,
  }) async {
    if (_isBusy) {
      return null;
    }
    if (!confirmed) {
      _lastError = '清理迁移旧档需要明确确认。';
      _safeNotify();
      return null;
    }
    _isBusy = true;
    _lastError = null;
    _lastNotice = null;
    _progress = const MigrationProgress(
      stage: MigrationProgressStage.cleaningLegacy,
      fraction: 0.5,
      message: '正在清理 .blink/legacy/ 旧档…',
    );
    _safeNotify();

    try {
      final result = await service.cleanupLegacyArchive(
        vaultDir: vaultDir,
        confirmed: confirmed,
      );
      _lastCleanupResult = result;
      _progress = null;
      _lastNotice = result.removed
          ? '已清理 .blink/legacy/ 旧档，释放 ${formatByteSize(result.reclaimedBytes)}。'
          : '未发现可清理的 .blink/legacy/ 目录。';
      await refreshStatus();
      return result;
    } catch (error) {
      _lastError = _friendlyError(error);
      _progress = MigrationProgress(
        stage: MigrationProgressStage.failed,
        fraction: 0,
        message: _lastError!,
      );
      return null;
    } finally {
      _isBusy = false;
      _safeNotify();
    }
  }

  /// Human-readable byte size formatter (`B` / `KB` / `MB` / `GB`).
  static String formatByteSize(int bytes) {
    if (bytes < 1024) {
      return '$bytes B';
    }
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static String _friendlyError(Object error) {
    if (error is BlinkException) {
      return error.message;
    }
    return error.toString();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
