import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';

/// Client-side state controller for cross-vault global tasks (`#95`, `INV-02`,
/// `INV-03`, `INV-07`, `INV-11`).
///
/// Aggregates tasks across all registered vaults (active + inactive, format 2
/// file-native and legacy format 1) via [CrossVaultTaskService], supports
/// instant client-side filtering by vault / status / `#private`, reports
/// unavailable vaults honestly without blocking healthy vaults, and performs
/// hardened atomic checkbox toggling with active-tab reload.
class BlinkGlobalTasksController extends ChangeNotifier {
  BlinkGlobalTasksController({
    required this._targetsProvider,
    required this._expectedChannelProvider,
    required this._activeFileVaultProvider,
    required this._activeFileSyncEngineProvider,
    required this._activeLegacyVaultProvider,
    required this._flushDrafts,
    required this._reloadOpenTabIfOpen,
    this._onActiveVaultMutated,
    this._onBanner,
    CrossVaultTaskService? taskService,
    this._privacyScope = PrivacyScope.localWithPrivate,
    this._runInactiveInIsolate = true,
  }) : _taskService = taskService ?? CrossVaultTaskService();

  final List<CrossVaultTarget> Function() _targetsProvider;
  final BlinkChannel Function() _expectedChannelProvider;
  final FileVault? Function() _activeFileVaultProvider;
  final FileSyncEngine? Function() _activeFileSyncEngineProvider;
  final VaultManager? Function() _activeLegacyVaultProvider;
  final Future<void> Function() _flushDrafts;
  final Future<void> Function(String fileId, {String? notice})
  _reloadOpenTabIfOpen;
  final Future<void> Function()? _onActiveVaultMutated;
  final void Function(String message, {bool isError})? _onBanner;
  final CrossVaultTaskService _taskService;
  final PrivacyScope _privacyScope;
  final bool _runInactiveInIsolate;

  String? _selectedVaultEntryId;
  TaskStatus? _statusFilter;
  bool _privateOnly = false;

  List<GlobalVaultTask> _allTasks = const <GlobalVaultTask>[];
  List<GlobalVaultTask> _filteredTasks = const <GlobalVaultTask>[];
  List<VaultTaskReport> _vaultReports = const <VaultTaskReport>[];
  List<VaultTaskReport> _unavailableVaults = const <VaultTaskReport>[];
  Map<String, int> _totalTaskCountByVault = const <String, int>{};
  Map<TaskStatus, int> _statusCounts = _emptyStatusCounts();
  int _totalInSelectedVaultScope = 0;
  int _privateCountInSelectedVaultScope = 0;

  bool _isLoading = false;
  String? _lastError;
  bool _isDisposed = false;

  // Coalesced refresh state (at most 1 in-flight + 1 queued pass; zero Timers).
  bool _refreshInFlight = false;
  bool _refreshQueued = false;
  Completer<void>? _currentRefreshCompleter;
  Completer<void>? _queuedRefreshCompleter;

  static Map<TaskStatus, int> _emptyStatusCounts() =>
      Map<TaskStatus, int>.unmodifiable(<TaskStatus, int>{
        for (final status in TaskStatus.values) status: 0,
      });

  /// Selected registry entry ID to filter by, or `null` for all accessible vaults.
  String? get selectedVaultEntryId => _selectedVaultEntryId;

  /// Active task status filter, or `null` for all statuses.
  TaskStatus? get statusFilter => _statusFilter;

  /// Whether only `#private` tasks are shown.
  bool get privateOnly => _privateOnly;

  /// All tasks aggregated across every registered accessible vault (respecting
  /// each vault's `.blink-rules.json` exclude-from-tasks rules).
  List<GlobalVaultTask> get allTasks => _allTasks;

  /// Tasks matching [selectedVaultEntryId], [statusFilter], and [privateOnly].
  List<GlobalVaultTask> get filteredTasks => _filteredTasks;

  /// Per-vault health and task-count reports from the latest refresh (`INV-11`).
  List<VaultTaskReport> get vaultReports => _vaultReports;

  /// Subset of [vaultReports] where [VaultTaskReport.isAvailable] is `false`.
  List<VaultTaskReport> get unavailableVaults => _unavailableVaults;

  /// `true` when at least one registered vault could not be queried cleanly.
  bool get hasUnavailableVaults => _unavailableVaults.isNotEmpty;

  /// `true` when any vault is unavailable or has a `.blink-rules.json` warning.
  bool get hasWarnings => _vaultReports.any((report) => report.hasWarning);

  /// Total task count keyed by registry entry ID (`CrossVaultTarget.id`).
  Map<String, int> get totalTaskCountByVault => _totalTaskCountByVault;

  /// Total task count across all accessible vaults.
  int get totalTaskCount => _allTasks.length;

  /// Per-status counts within the currently selected vault scope (and honoring
  /// [privateOnly] so status badges match the displayed list).
  Map<TaskStatus, int> get statusCounts => _statusCounts;

  /// Total task count within the currently selected vault scope (and honoring
  /// [privateOnly]).
  int get totalInSelectedVaultScope => _totalInSelectedVaultScope;

  /// Count of `#private` tasks within the currently selected vault scope
  /// (independent of [privateOnly] so the private filter badge stays informative).
  int get privateCountInSelectedVaultScope => _privateCountInSelectedVaultScope;

  /// `true` while a cross-vault query pass is running.
  bool get isLoading => _isLoading;

  /// Latest user-facing error message from a query or task toggle, if any.
  String? get lastError => _lastError;

  /// Returns [filteredTasks] matching [status].
  List<GlobalVaultTask> tasksForStatus(TaskStatus status) => _filteredTasks
      .where((task) => task.status == status)
      .toList(growable: false);

  /// Returns the latest [VaultTaskReport] for [vaultEntryId], if available.
  VaultTaskReport? reportForVault(String vaultEntryId) {
    for (final report in _vaultReports) {
      if (report.targetId == vaultEntryId) {
        return report;
      }
    }
    return null;
  }

  /// Selects a single registered vault to filter by, or `null` for all vaults.
  void setVaultFilter(String? vaultEntryId) {
    final trimmed = vaultEntryId?.trim();
    final normalized = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    if (_selectedVaultEntryId == normalized) {
      return;
    }
    _selectedVaultEntryId = normalized;
    _recomputeDerivedViews();
    _safeNotify();
  }

  /// Selects a [TaskStatus] filter, or `null` for all statuses.
  void setStatusFilter(TaskStatus? status) {
    if (_statusFilter == status) {
      return;
    }
    _statusFilter = status;
    _recomputeDerivedViews();
    _safeNotify();
  }

  /// Toggles whether only `#private` tasks are displayed.
  void setPrivateOnly(bool value) {
    if (_privateOnly == value) {
      return;
    }
    _privateOnly = value;
    _recomputeDerivedViews();
    _safeNotify();
  }

  /// Clears any transient error message.
  void clearError() {
    if (_lastError == null) {
      return;
    }
    _lastError = null;
    _safeNotify();
  }

  /// Schedules a coalesced background refresh without awaiting its completion.
  void scheduleRefresh() {
    if (_isDisposed) {
      return;
    }
    unawaited(refresh());
  }

  /// Refreshes cross-vault tasks and per-vault health reports.
  ///
  /// Concurrent calls coalesce cleanly into at most one in-flight pass plus
  /// one queued follow-up pass so rapid file saves never spawn redundant
  /// background isolates.
  Future<void> refresh({bool force = false}) {
    if (_isDisposed) {
      return Future<void>.value();
    }
    if (_refreshInFlight) {
      _refreshQueued = true;
      _queuedRefreshCompleter ??= Completer<void>();
      return _queuedRefreshCompleter!.future;
    }
    _refreshInFlight = true;
    final initialCompleter = Completer<void>();
    _currentRefreshCompleter = initialCompleter;
    unawaited(_drainRefreshLoop(clearErrorOnStart: force));
    return initialCompleter.future;
  }

  Future<void> _drainRefreshLoop({required bool clearErrorOnStart}) async {
    var shouldClearError = clearErrorOnStart;
    try {
      while (!_isDisposed) {
        _refreshQueued = false;
        final passCompleter = _currentRefreshCompleter;
        await _runRefreshPass(clearError: shouldClearError);
        shouldClearError = false;
        if (passCompleter != null && !passCompleter.isCompleted) {
          passCompleter.complete();
        }
        if (!_refreshQueued || _isDisposed) {
          break;
        }
        _currentRefreshCompleter = _queuedRefreshCompleter ?? Completer<void>();
        _queuedRefreshCompleter = null;
      }
    } finally {
      _refreshInFlight = false;
      _refreshQueued = false;
      if (_currentRefreshCompleter != null &&
          !_currentRefreshCompleter!.isCompleted) {
        _currentRefreshCompleter!.complete();
      }
      if (_queuedRefreshCompleter != null &&
          !_queuedRefreshCompleter!.isCompleted) {
        _queuedRefreshCompleter!.complete();
      }
      _currentRefreshCompleter = null;
      _queuedRefreshCompleter = null;
    }
  }

  Future<void> _runRefreshPass({required bool clearError}) async {
    if (_isDisposed) {
      return;
    }
    _isLoading = true;
    if (clearError) {
      _lastError = null;
    }
    _safeNotify();

    try {
      final targets = _targetsProvider();
      final activeFileVault = _activeFileVaultProvider();
      final activeLegacyVault = _activeLegacyVaultProvider();
      final snapshot = await _taskService.queryTasks(
        targets: targets,
        expectedChannel: _expectedChannelProvider(),
        query: CrossVaultTaskQuery(
          scope: _privacyScope,
          includeExcluded: false,
        ),
        activeFileVault: activeFileVault,
        activeLegacyVault: activeLegacyVault,
        runInactiveInIsolate: _runInactiveInIsolate,
      );
      if (_isDisposed) {
        return;
      }

      _allTasks = snapshot.tasks;
      _vaultReports = snapshot.vaultReports;
      _unavailableVaults = snapshot.unavailableVaults;

      // If the previously selected vault was removed from the registry, reset
      // cleanly to "all vaults" so the view is never stranded on a deleted ID.
      if (_selectedVaultEntryId != null &&
          !targets.any((target) => target.id == _selectedVaultEntryId)) {
        _selectedVaultEntryId = null;
      }

      _recomputeDerivedViews();
    } catch (error) {
      if (_isDisposed) {
        return;
      }
      _lastError = '刷新跨库待办失败：$error';
    } finally {
      if (!_isDisposed) {
        _isLoading = false;
        _safeNotify();
      }
    }
  }

  /// Atomically updates [task]'s status to [newStatus] in its owning vault
  /// (active or inactive, format 2 or format 1).
  ///
  /// When [task] belongs to the currently active vault, flushes pending drafts
  /// first, updates via [CrossVaultTaskService.updateTaskStatus] with the live
  /// [FileSyncEngine], reloads any clean open tab for the modified file, and
  /// refreshes active workspace caches and global tasks.
  Future<bool> toggleTaskStatus(
    GlobalVaultTask task,
    TaskStatus newStatus,
  ) async {
    if (_isDisposed) {
      return false;
    }
    if (task.status == newStatus) {
      return true;
    }

    final target = _findTargetById(task.vaultTargetId);
    if (target == null) {
      const msg = '找不到该待办所属的数据文件夹，请刷新后重试。';
      _lastError = msg;
      _onBanner?.call(msg, isError: true);
      _safeNotify();
      return false;
    }

    final activeFv = _activeFileVaultProvider();
    final activeLegacy = _activeLegacyVaultProvider();
    final isTargetActiveF2 =
        activeFv != null &&
        activeFv.isOpen &&
        VaultDirectoryValidator.compareDirectoryPaths(
              target.directory.path,
              activeFv.layout.root.path,
            ) ==
            VaultPathOverlapKind.samePath;
    final isTargetActiveF1 =
        activeLegacy != null &&
        activeLegacy.isOpen &&
        VaultDirectoryValidator.compareDirectoryPaths(
              target.directory.path,
              activeLegacy.config.vaultDir.path,
            ) ==
            VaultPathOverlapKind.samePath;

    if (isTargetActiveF2 || isTargetActiveF1) {
      try {
        await _flushDrafts();
      } catch (error) {
        final msg = '保存当前草稿失败，已中止更新待办：$error';
        _lastError = msg;
        _onBanner?.call(msg, isError: true);
        _safeNotify();
        return false;
      }
    }

    try {
      await _taskService.updateTaskStatus(
        task: task,
        target: target,
        newStatus: newStatus,
        expectedChannel: _expectedChannelProvider(),
        activeFileVault: isTargetActiveF2 ? activeFv : null,
        activeFileSyncEngine: isTargetActiveF2
            ? _activeFileSyncEngineProvider()
            : null,
        activeLegacyVault: isTargetActiveF1 ? activeLegacy : null,
      );
      if (_isDisposed) {
        return true;
      }

      _lastError = null;
      if (isTargetActiveF2 && task.fileId != null && task.fileId!.isNotEmpty) {
        await _reloadOpenTabIfOpen(task.fileId!);
      }
      if (isTargetActiveF2 || isTargetActiveF1) {
        await _onActiveVaultMutated?.call();
      }
      await refresh(force: true);
      return true;
    } on BlinkException catch (error) {
      if (_isDisposed) {
        return false;
      }
      final msg = _formatToggleError(error);
      _lastError = msg;
      _onBanner?.call(msg, isError: true);
      _safeNotify();
      // Re-query on conflict so stale task lines update to latest disk state.
      if (error.code == BlinkErrorCode.conflictPreserved) {
        unawaited(refresh());
      }
      return false;
    } catch (error) {
      if (_isDisposed) {
        return false;
      }
      final msg = '更新待办状态失败：$error';
      _lastError = msg;
      _onBanner?.call(msg, isError: true);
      _safeNotify();
      return false;
    }
  }

  /// Convenience toggle switching between [TaskStatus.open] and [TaskStatus.done].
  Future<bool> toggleOpenDone(GlobalVaultTask task) {
    final nextStatus = task.status == TaskStatus.done
        ? TaskStatus.open
        : TaskStatus.done;
    return toggleTaskStatus(task, nextStatus);
  }

  CrossVaultTarget? _findTargetById(String targetId) {
    for (final target in _targetsProvider()) {
      if (target.id == targetId) {
        return target;
      }
    }
    return null;
  }

  void _recomputeDerivedViews() {
    final countByVault = <String, int>{
      for (final report in _vaultReports) report.targetId: 0,
    };
    final countsByStatus = <TaskStatus, int>{
      for (final status in TaskStatus.values) status: 0,
    };
    final filtered = <GlobalVaultTask>[];
    var totalInScope = 0;
    var privateInScope = 0;

    for (final task in _allTasks) {
      countByVault[task.vaultTargetId] =
          (countByVault[task.vaultTargetId] ?? 0) + 1;

      if (_selectedVaultEntryId != null &&
          task.vaultTargetId != _selectedVaultEntryId) {
        continue;
      }

      if (task.isPrivate) {
        privateInScope++;
      }
      if (_privateOnly && !task.isPrivate) {
        continue;
      }

      totalInScope++;
      countsByStatus[task.status] = (countsByStatus[task.status] ?? 0) + 1;

      if (_statusFilter != null && task.status != _statusFilter) {
        continue;
      }
      filtered.add(task);
    }

    _totalTaskCountByVault = Map<String, int>.unmodifiable(countByVault);
    _statusCounts = Map<TaskStatus, int>.unmodifiable(countsByStatus);
    _totalInSelectedVaultScope = totalInScope;
    _privateCountInSelectedVaultScope = privateInScope;
    _filteredTasks = List<GlobalVaultTask>.unmodifiable(filtered);
  }

  static String _formatToggleError(BlinkException error) {
    bool hasDiagnostic(String code) =>
        error.diagnostics.any((diagnostic) => diagnostic.code == code);

    if (error.code == BlinkErrorCode.conflictPreserved ||
        hasDiagnostic(FileVaultDiagnosticCodes.taskLineChanged)) {
      return '源笔记中的该待办行已被外部修改，已取消写回以保护原文件，请刷新后重试。';
    }
    if (error.code == BlinkErrorCode.channelMismatch) {
      return '通道锁冲突（channel_mismatch）：无法修改其他通道的数据文件夹。';
    }
    if (hasDiagnostic(FileVaultDiagnosticCodes.vaultUnavailable)) {
      return '数据文件夹当前不可用（目录缺失或磁盘未挂载），无法更新待办状态。';
    }
    if (hasDiagnostic(FileVaultDiagnosticCodes.vaultMigrationInProgress)) {
      return '该数据文件夹存在未完成的格式迁移，请先切换并完成恢复后再操作。';
    }
    if (hasDiagnostic(FileVaultDiagnosticCodes.dbIdentityMismatch)) {
      return '该数据文件夹的身份与登记记录不一致，已拒绝写回以保护数据。';
    }
    return '更新待办状态失败：${error.message}';
  }

  void _safeNotify() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    if (_currentRefreshCompleter != null &&
        !_currentRefreshCompleter!.isCompleted) {
      _currentRefreshCompleter!.complete();
    }
    if (_queuedRefreshCompleter != null &&
        !_queuedRefreshCompleter!.isCompleted) {
      _queuedRefreshCompleter!.complete();
    }
    super.dispose();
  }
}
