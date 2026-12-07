import 'dart:async';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart' show SizedBox;

import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/global_tasks_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/sync_controller.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/secret_store.dart';

export 'package:blink_client/application/global_tasks_controller.dart'
    show BlinkGlobalTasksController;
export 'package:blink_client/platform/desktop_settings.dart'
    show NoteEditorMode, RegisteredVaultEntry;

/// Outcome of jumping from a cross-vault [GlobalVaultTask] back to its source
/// Markdown file (and optional 0-based line index).
@immutable
class TaskSourceJumpResult {
  const TaskSourceJumpResult({
    required this.success,
    this.file,
    this.lineIndex,
    this.errorMessage,
  });

  final bool success;

  /// Resolved Format 2 file record for the task's source Markdown file.
  final VaultFileRecord? file;

  /// Optional 0-based Markdown line index for line-level editor jump.
  final int? lineIndex;

  /// Honest Chinese error description when [success] is `false`.
  final String? errorMessage;
}

/// Primary navigation destinations in BLINK's Feishu-style adaptive shell.
///
/// Desktop left rail order (`docs/ui.md` §4.5):
/// `explorer` (`文件`, first & desktop home) → `memos` (`小记`) → `notes` (`笔记`)
/// → `tasks` (`待办`) → `files` (`媒体`) → `settings` (`设置`).
enum BlinkNavDestination { explorer, memos, notes, tasks, files, settings }

/// Independent categories inside the Settings module.
enum SettingsCategory { general, filesAndFolders, storage, sync, about }

/// Sidebar filter modes for Quick Memos (`小记`).
enum MemoFilterKind { all, today, privateOnly, tag, trash }

/// Sidebar filter modes for Long-Form Notes (`笔记`).
enum NoteFilterKind { all, privateOnly, tag, trash }

/// Coordinates the active Format 2 [FileVault], navigation, editor mode,
/// sidebar layout state, multi-vault registry switching, theme surface
/// preference, sync orchestration, and shutdown flushing (`INV-02`, `DEC-040`).
class BlinkWorkspaceController extends ChangeNotifier {
  BlinkWorkspaceController({
    required this.lifecycle,
    BlinkFilePicker? filePicker,
    OsShellLauncher? shellLauncher,
    FileOpenerRegistry? openerRegistry,
    FileVault? initialFileVault,
    BlinkSyncController? syncController,
    BlinkSecretStore? secretStore,
    LanDiscovery? lanDiscovery,
    CrossVaultTaskService? globalTaskService,
    BlinkNavDestination? initialDestination,
    SettingsCategory initialSettingsCategory = SettingsCategory.general,
    NoteEditorMode? initialNoteEditorMode,
    bool? isMobilePlatformOverride,
    bool? runInactiveTasksInIsolate,
  }) : filePicker = filePicker ?? createDefaultBlinkFilePicker(),
       shellLauncher =
           shellLauncher ??
           createDefaultOsShellLauncher(quietOverride: lifecycle.isQuiet),
       openerRegistry = openerRegistry ?? _createPlaceholderOpenerRegistry(),
       _usesPlaceholderOpenerRegistry = openerRegistry == null,
       _fileVault = initialFileVault,
       _hasExplicitInitialDestination = initialDestination != null,
       _isMobilePlatform =
           isMobilePlatformOverride ?? (Platform.isAndroid || Platform.isIOS),
       _destination =
           initialDestination ??
           ((isMobilePlatformOverride ?? (Platform.isAndroid || Platform.isIOS))
               ? BlinkNavDestination.memos
               : BlinkNavDestination.explorer),
       _selectedSettingsCategory = initialSettingsCategory,
       _lastSyncedDefaultEditorMode = lifecycle.settings.defaultNoteEditorMode,
       _noteEditorMode =
           initialNoteEditorMode ?? lifecycle.settings.defaultNoteEditorMode,
       _ownsSyncController = syncController == null {
    lifecycle.addListener(_onLifecycleChanged);
    _fileWorkspace = FileWorkspaceController(
      lifecycle: lifecycle,
      filePicker: this.filePicker,
      shellLauncher: this.shellLauncher,
      openerRegistry: this.openerRegistry,
      onBanner: (message, {bool isError = false}) =>
          showBanner(message, isError: isError),
    );
    _fileWorkspace.addListener(_onFileWorkspaceChanged);
    _syncController =
        syncController ??
        BlinkSyncController(
          paths: lifecycle.paths,
          expectedChannel: lifecycle.buildInfo.isProductionChannel
              ? BlinkChannel.blink
              : BlinkChannel.blinkDev,
          secretStore: secretStore,
          lanDiscovery: lanDiscovery,
          isQuiet: lifecycle.isQuiet,
          onVaultDataChanged: () => unawaited(refreshAll()),
        );
    _globalTasks = BlinkGlobalTasksController(
      targetsProvider: _buildCrossVaultTargets,
      expectedChannelProvider: () => expectedChannel,
      activeFileVaultProvider: () => _fileVault,
      activeFileSyncEngineProvider: () => _syncController.fileSyncEngine,
      flushDrafts: flushPendingDrafts,
      reloadOpenTabIfOpen: (fileId, {String? notice}) =>
          _fileWorkspace.reloadOpenTabFromDiskIfOpen(fileId, notice: notice),
      onActiveVaultMutated: () async {
        if (_fileVault != null && _fileVault!.isOpen) {
          await _fileWorkspace.refreshAll();
        }
      },
      onBanner: (message, {bool isError = false}) =>
          showBanner(message, isError: isError),
      taskService: globalTaskService,
      runInactiveInIsolate: runInactiveTasksInIsolate ?? !lifecycle.isQuiet,
    );
  }

  static const String _unsupportedLegacyFormatMessage =
      '当前数据文件夹为不再支持的旧版格式，未做任何改动。';

  static FileOpenerRegistry _createPlaceholderOpenerRegistry() =>
      FileOpenerRegistry.standard(
        markdownBuilder: (_, _) => const SizedBox.shrink(),
        imageBuilder: (_, _) => const SizedBox.shrink(),
        fileInfoBuilder: (_, _) => const SizedBox.shrink(),
      );

  final DesktopLifecycleController lifecycle;
  final BlinkFilePicker filePicker;
  final OsShellLauncher shellLauncher;
  final FileOpenerRegistry openerRegistry;
  bool _usesPlaceholderOpenerRegistry;
  final bool _isMobilePlatform;
  final bool _hasExplicitInitialDestination;
  late final FileWorkspaceController _fileWorkspace;
  late final BlinkSyncController _syncController;
  late final BlinkGlobalTasksController _globalTasks;
  final bool _ownsSyncController;

  BlinkSyncController get sync => _syncController;
  FileWorkspaceController get fileWorkspace => _fileWorkspace;
  BlinkGlobalTasksController get globalTasks => _globalTasks;
  bool get usesPlaceholderOpenerRegistry => _usesPlaceholderOpenerRegistry;

  void markBuiltInOpenersInstalled() {
    _usesPlaceholderOpenerRegistry = false;
  }

  FileVault? _fileVault;
  bool _ownsFileVault = false;
  BlinkNavDestination _destination;
  SettingsCategory _selectedSettingsCategory;
  NoteEditorMode _lastSyncedDefaultEditorMode;
  NoteEditorMode _noteEditorMode;
  bool _sidebarCollapsed = false;

  MemoFilterKind _selectedMemoFilter = MemoFilterKind.all;
  String? _selectedMemoTag;
  NoteFilterKind _selectedNoteFilter = NoteFilterKind.all;
  String? _selectedNoteTag;

  bool _searchModalOpen = false;
  bool _isLoading = false;
  bool _isDisposed = false;
  bool _vaultSwitchInFlight = false;
  int _vaultSwitchEpoch = 0;
  List<DerivedFileTask>? _lastObservedFileTasks;
  int _lastObservedRulesRevision = 0;

  BlinkErrorCode? _vaultErrorCode;
  String? _vaultErrorMessage;
  String? _bannerMessage;
  bool _bannerIsError = false;

  final Set<Future<void> Function()> _draftFlushHooks =
      <Future<void> Function()>{};
  StreamSubscription<DerivationReport>? _fileVaultDerivationSub;
  StreamSubscription<ScanReport>? _fileVaultReconcileSub;
  StreamSubscription<VaultRulesConfig>? _fileVaultRulesSub;

  FileVault? get fileVault => _fileVault;

  bool get hasOpenVault => _fileVault != null && _fileVault!.isOpen;
  bool get isCriticalOperationRunning => false;
  BlinkNavDestination get destination => _destination;
  SettingsCategory get selectedSettingsCategory => _selectedSettingsCategory;
  NoteEditorMode get noteEditorMode => _noteEditorMode;
  NoteEditorMode get defaultNoteEditorMode =>
      lifecycle.settings.defaultNoteEditorMode;
  bool get sidebarCollapsed => _sidebarCollapsed;

  MemoFilterKind get selectedMemoFilter => _selectedMemoFilter;
  String? get selectedMemoTag => _selectedMemoTag;
  NoteFilterKind get selectedNoteFilter => _selectedNoteFilter;
  String? get selectedNoteTag => _selectedNoteTag;

  bool get searchModalOpen => _searchModalOpen;
  bool get isLoading => _isLoading;

  BlinkErrorCode? get vaultErrorCode => _vaultErrorCode;
  String? get vaultErrorMessage => _vaultErrorMessage;
  String? get bannerMessage => _bannerMessage;
  bool get bannerIsError => _bannerIsError;

  BlinkChannel get expectedChannel => lifecycle.buildInfo.isProductionChannel
      ? BlinkChannel.blink
      : BlinkChannel.blinkDev;

  DesktopSurfacePreference? get surfaceMode => lifecycle.settings.surfaceMode;

  /// All registered portable data folders persisted in `desktop.json`.
  List<RegisteredVaultEntry> get registeredVaults =>
      lifecycle.settings.registeredVaults;

  /// `true` when `BLINK_VAULT_DIR` pins this process to one vault directory,
  /// disabling runtime vault switching and default-vault changes.
  bool get isVaultSwitchingLocked => lifecycle.paths.hasVaultDirOverride;

  /// Honest reason explaining why vault switching is disabled (`null` when unlocked).
  String? get vaultSwitchLockReason => isVaultSwitchingLocked
      ? '当前进程已通过环境变量 BLINK_VAULT_DIR 锁定数据文件夹，暂不支持切换或修改默认数据文件夹。'
      : null;

  /// Monotonic counter incremented after each completed vault switch.
  int get vaultSwitchEpoch => _vaultSwitchEpoch;

  /// Currently active registered vault entry, if resolved in [registeredVaults].
  RegisteredVaultEntry? get activeRegisteredVault {
    if (isVaultSwitchingLocked) {
      return _findRegisteredVaultByPath(lifecycle.paths.vaultDirOverride!.path);
    }
    final active = lifecycle.settings.activeRegisteredVault;
    if (active != null) {
      return active;
    }
    final openPath = _currentOpenVaultPath;
    if (openPath != null) {
      return _findRegisteredVaultByPath(openPath);
    }
    return null;
  }

  /// Registered entry marked as the default startup vault, if resolved.
  RegisteredVaultEntry? get defaultRegisteredVault {
    final configured = lifecycle.settings.defaultRegisteredVault;
    if (configured != null) {
      return configured;
    }
    return _findRegisteredVaultByPath(lifecycle.paths.defaultVaultDir.path);
  }

  /// User-facing display name of the currently active data folder.
  String get activeVaultDisplayName {
    final activeEntry = activeRegisteredVault;
    if (activeEntry != null && activeEntry.displayName.trim().isNotEmpty) {
      return activeEntry.displayName;
    }
    final openPath = _currentOpenVaultPath;
    if (openPath != null) {
      return _defaultDisplayNameForPath(openPath);
    }
    return _defaultDisplayNameForPath(effectiveVaultDir.path);
  }

  /// Effective vault directory honoring startup priority (`docs/design/file-vault.md` §14.1):
  /// `BLINK_VAULT_DIR` override > `activeVaultId` > `defaultVaultId` >
  /// `customVaultPath` > `defaultVaultDir`.
  Directory get effectiveVaultDir {
    if (lifecycle.paths.hasVaultDirOverride) {
      return lifecycle.paths.vaultDirOverride!;
    }
    final active = lifecycle.settings.activeRegisteredVault;
    if (active != null && active.path.trim().isNotEmpty) {
      return Directory(active.path.trim());
    }
    final fallbackDefault = lifecycle.settings.defaultRegisteredVault;
    if (fallbackDefault != null && fallbackDefault.path.trim().isNotEmpty) {
      return Directory(fallbackDefault.path.trim());
    }
    return lifecycle.paths.resolveEffectiveVaultDir(
      customVaultPath: lifecycle.settings.customVaultPath,
    );
  }

  String? get _currentOpenVaultPath {
    final currentFv = _fileVault;
    if (currentFv != null && currentFv.isOpen) {
      return currentFv.layout.root.path;
    }
    return null;
  }

  String? get _currentOpenVaultId {
    final currentFv = _fileVault;
    if (currentFv != null && currentFv.isOpen) {
      return currentFv.meta.vaultId;
    }
    return null;
  }

  static String _defaultDisplayNameForPath(String rawPath) {
    final base = pathBasename(rawPath).trim();
    if (base.isEmpty ||
        base == '/' ||
        base == r'\' ||
        (base.length == 2 && base.endsWith(':'))) {
      return '默认数据文件夹';
    }
    return base;
  }

  static String _normalizeDisplayName(
    String? displayName, {
    required String fallbackPath,
  }) {
    final trimmed = displayName?.trim() ?? '';
    if (trimmed.isNotEmpty) {
      return trimmed;
    }
    return _defaultDisplayNameForPath(fallbackPath);
  }

  RegisteredVaultEntry? _findRegisteredVaultByPath(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    for (final entry in registeredVaults) {
      if (VaultDirectoryValidator.compareDirectoryPaths(entry.path, trimmed) ==
          VaultPathOverlapKind.samePath) {
        return entry;
      }
    }
    return null;
  }

  List<RegisteredVaultRef> _registeredVaultRefs() => registeredVaults
      .map(
        (entry) => RegisteredVaultRef(
          id: entry.id,
          path: entry.path,
          vaultId: entry.vaultId,
          displayName: entry.displayName,
        ),
      )
      .toList(growable: false);

  List<CrossVaultTarget> _buildCrossVaultTargets() {
    final targets = <CrossVaultTarget>[];
    final seenCanonical = <String>{};
    for (final entry in registeredVaults) {
      final canonical = VaultDirectoryValidator.canonicalizeDirectoryPath(
        entry.path,
      );
      if (canonical.isNotEmpty) {
        seenCanonical.add(canonical);
      }
      targets.add(
        CrossVaultTarget(
          id: entry.id,
          displayName: entry.displayName,
          directory: Directory(entry.path),
          expectedVaultId: entry.vaultId,
          syncEnabled: _syncController.isSyncEnabledForVault(entry.vaultId),
        ),
      );
    }

    // Always include the live open vault when it is outside the persisted
    // registry (for example under `BLINK_VAULT_DIR` override or pre-injected
    // test vaults).
    final openPath = _currentOpenVaultPath;
    if (openPath != null) {
      final openCanonical = VaultDirectoryValidator.canonicalizeDirectoryPath(
        openPath,
      );
      if (openCanonical.isEmpty || !seenCanonical.contains(openCanonical)) {
        final openVaultId = _currentOpenVaultId;
        targets.insert(
          0,
          CrossVaultTarget(
            id: '_active_override',
            displayName: activeVaultDisplayName,
            directory: Directory(openPath),
            expectedVaultId: openVaultId,
            syncEnabled: _syncController.isSyncEnabledForVault(openVaultId),
          ),
        );
      }
    }
    return targets;
  }

  void _onLifecycleChanged() {
    final nextDefault = lifecycle.settings.defaultNoteEditorMode;
    if (nextDefault != _lastSyncedDefaultEditorMode) {
      _lastSyncedDefaultEditorMode = nextDefault;
      _noteEditorMode = nextDefault;
    }
    _safeNotify();
  }

  void _onFileWorkspaceChanged() {
    final nextTasks = _fileWorkspace.allTasks;
    final nextRulesRev = _fileWorkspace.vaultRulesRevision;
    if (!identical(nextTasks, _lastObservedFileTasks) ||
        nextRulesRev != _lastObservedRulesRevision) {
      _lastObservedFileTasks = nextTasks;
      _lastObservedRulesRevision = nextRulesRev;
      if (hasOpenVault && !_vaultSwitchInFlight) {
        _globalTasks.scheduleRefresh();
      }
    }
    _safeNotify();
  }

  /// Adds a draft-flush callback invoked on vault switch and shutdown
  /// (`INV-07`, `AC-02`). Callers MUST pair with [removeDraftFlushHook] in
  /// `dispose()` so disposed editors never overwrite newer files (`INV-01`).
  void addDraftFlushHook(Future<void> Function() hook) {
    _draftFlushHooks.add(hook);
  }

  /// Removes a draft-flush callback previously added via [addDraftFlushHook].
  void removeDraftFlushHook(Future<void> Function() hook) {
    _draftFlushHooks.remove(hook);
  }

  /// Flushes all currently registered draft-flush hooks in registration order.
  Future<void> flushPendingDrafts() async {
    final firstError = await _runDraftFlushHooks();
    if (firstError != null) {
      throw firstError;
    }
  }

  Future<Object?> _runDraftFlushHooks() async {
    Object? firstError;
    for (final hook in List<Future<void> Function()>.of(_draftFlushHooks)) {
      try {
        await hook();
      } catch (error) {
        firstError ??= error;
      }
    }
    return firstError;
  }

  /// Opens the configured Format 2 [FileVault] (if one was not pre-injected),
  /// seeds/syncs the multi-vault registry in `desktop.json`, subscribes to
  /// reactive streams, refreshes global tasks, and hooks clean shutdown flush
  /// into [lifecycle] (`DEC-040`).
  ///
  /// Any directory whose `vault.json` specifies `format_version < 2` is refused
  /// honestly with zero disk writes (`INV-01`, `INV-11`).
  Future<void> initialize() async {
    lifecycle.setSyncShutdownHook(_syncController.stopForShutdown);
    lifecycle.setShutdownFlushHook(flushAndCloseForShutdown);
    await _syncController.initialize();
    _seedVaultRegistryIfNeeded();
    if (_fileVault != null) {
      _ownsFileVault = false;
      _syncOpenedVaultIdentityIntoRegistry(
        _fileVault!.layout.root.path,
        _fileVault!.meta.vaultId,
      );
      await _attachFileVault(_fileVault!, isInitialAttach: true);
      await _globalTasks.refresh(force: true);
      return;
    }

    _isLoading = true;
    _safeNotify();
    try {
      final targetDir = effectiveVaultDir;
      if (lifecycle.paths.isForbiddenTargetPath(targetDir.path)) {
        _vaultErrorCode = BlinkErrorCode.channelMismatch;
        _vaultErrorMessage =
            '通道隔离保护（channel_mismatch）：所配置的数据文件夹与受保护通道目录重叠，已拒绝打开。';
        return;
      }
      final vaultJson = File(
        pathJoin(targetDir.path, FileVaultLayout.vaultJsonFileName),
      );
      final probe = await FileVaultMetaStore.probe(vaultJson);
      switch (probe.kind) {
        case VaultJsonKind.format2:
          final opened = await FileVault.open(_buildFileVaultConfig(targetDir));
          _ownsFileVault = true;
          _vaultErrorCode = null;
          _vaultErrorMessage = null;
          _syncOpenedVaultIdentityIntoRegistry(
            opened.layout.root.path,
            opened.meta.vaultId,
          );
          await _attachFileVault(opened, isInitialAttach: true);
        case VaultJsonKind.missing:
          final created = await FileVault.create(
            _buildFileVaultConfig(targetDir),
          );
          _ownsFileVault = true;
          _vaultErrorCode = null;
          _vaultErrorMessage = null;
          _syncOpenedVaultIdentityIntoRegistry(
            created.layout.root.path,
            created.meta.vaultId,
          );
          await _attachFileVault(created, isInitialAttach: true);
        case VaultJsonKind.format1:
          _vaultErrorCode = BlinkErrorCode.protocolMismatch;
          _vaultErrorMessage = _unsupportedLegacyFormatMessage;
        case VaultJsonKind.newer:
          _vaultErrorCode = BlinkErrorCode.protocolMismatch;
          _vaultErrorMessage =
              '版本不兼容（protocol_mismatch）：目标数据文件夹由更新版本的 BLINK 创建，请先升级客户端。';
        case VaultJsonKind.invalid:
          _vaultErrorCode = BlinkErrorCode.ioError;
          _vaultErrorMessage =
              '数据文件夹配置异常（vault.json 无法读取或格式无效）：已保持原文件不动，请检查目录。';
      }
    } on BlinkException catch (error) {
      _vaultErrorCode = error.code;
      _vaultErrorMessage = _formatVaultError(error);
    } catch (error) {
      _vaultErrorCode = BlinkErrorCode.ioError;
      _vaultErrorMessage = '无法打开数据文件夹：$error';
    } finally {
      _isLoading = false;
      _safeNotify();
    }
    await _globalTasks.refresh(force: true);
  }

  void _seedVaultRegistryIfNeeded() {
    final settings = lifecycle.settings;
    if (settings.registeredVaults.isEmpty) {
      final nowUtc = DateTime.now().toUtc();
      final defaultPath = lifecycle.paths.defaultVaultDir.path;
      final defaultProbe = FileVaultMetaStore.probeSync(
        File(pathJoin(defaultPath, FileVaultLayout.vaultJsonFileName)),
      );
      final defaultEntry = RegisteredVaultEntry(
        id: generateUuidV7(),
        path: defaultPath,
        displayName: _defaultDisplayNameForPath(defaultPath),
        vaultId:
            defaultProbe.kind == VaultJsonKind.format2 &&
                defaultProbe.channel == expectedChannel
            ? defaultProbe.vaultId
            : null,
        createdAtUtc: nowUtc,
      );
      final seeded = <RegisteredVaultEntry>[defaultEntry];
      var activeId = defaultEntry.id;
      var defaultId = defaultEntry.id;

      final customPath = settings.customVaultPath?.trim();
      if (customPath != null &&
          customPath.isNotEmpty &&
          !lifecycle.paths.isSameCanonicalPath(customPath, defaultPath) &&
          !lifecycle.paths.isForbiddenTargetPath(customPath) &&
          !lifecycle.paths.pathsOverlap(customPath, defaultPath)) {
        final customProbe = FileVaultMetaStore.probeSync(
          File(pathJoin(customPath, FileVaultLayout.vaultJsonFileName)),
        );
        final customEntry = RegisteredVaultEntry(
          id: generateUuidV7(),
          path: customPath,
          displayName: _defaultDisplayNameForPath(customPath),
          vaultId:
              customProbe.kind == VaultJsonKind.format2 &&
                  customProbe.channel == expectedChannel
              ? customProbe.vaultId
              : null,
          createdAtUtc: nowUtc,
        );
        seeded.add(customEntry);
        activeId = customEntry.id;
        defaultId = customEntry.id;
      }

      lifecycle.updateVaultRegistry(
        registeredVaults: seeded,
        activeVaultId: activeId,
        defaultVaultId: defaultId,
      );
      return;
    }

    // Repair dangling activeVaultId / defaultVaultId references without
    // overriding valid persisted selections.
    final resolvedDefault =
        settings.defaultRegisteredVault ??
        _findRegisteredVaultByPath(lifecycle.paths.defaultVaultDir.path) ??
        settings.registeredVaults.first;
    final resolvedActive = settings.activeRegisteredVault ?? resolvedDefault;
    if (settings.activeVaultId != resolvedActive.id ||
        settings.defaultVaultId != resolvedDefault.id) {
      lifecycle.updateVaultRegistry(
        registeredVaults: settings.registeredVaults,
        activeVaultId: resolvedActive.id,
        defaultVaultId: resolvedDefault.id,
        customVaultPath: isVaultSwitchingLocked
            ? settings.customVaultPath
            : null,
        clearCustomVaultPath:
            isVaultSwitchingLocked && settings.customVaultPath == null,
      );
    }
  }

  void _syncOpenedVaultIdentityIntoRegistry(
    String openedPath,
    String openedVaultId,
  ) {
    final trimmedId = openedVaultId.trim();
    if (trimmedId.isEmpty) {
      return;
    }
    final current = registeredVaults;
    final idx = current.indexWhere(
      (entry) =>
          VaultDirectoryValidator.compareDirectoryPaths(
            entry.path,
            openedPath,
          ) ==
          VaultPathOverlapKind.samePath,
    );
    if (idx < 0 || current[idx].vaultId == trimmedId) {
      return;
    }
    final updated = List<RegisteredVaultEntry>.of(current);
    updated[idx] = updated[idx].copyWith(vaultId: trimmedId);
    final settings = lifecycle.settings;
    lifecycle.updateVaultRegistry(
      registeredVaults: updated,
      activeVaultId: settings.activeVaultId,
      defaultVaultId: settings.defaultVaultId,
      customVaultPath: isVaultSwitchingLocked ? settings.customVaultPath : null,
      clearCustomVaultPath:
          isVaultSwitchingLocked && settings.customVaultPath == null,
    );
  }

  FileVaultConfig _buildFileVaultConfig(Directory vaultDir) => FileVaultConfig(
    vaultDir: vaultDir,
    expectedChannel: expectedChannel,
    folders: lifecycle.settings.fileVaultFolders,
    scannerConfig: VaultScannerConfig(
      includeHidden: lifecycle.settings.showHiddenFiles,
    ),
  );

  Future<void> _attachFileVault(
    FileVault vault, {
    bool isInitialAttach = false,
  }) async {
    await _cancelSubscriptions();
    _fileVault = vault;
    if (isInitialAttach &&
        !_hasExplicitInitialDestination &&
        !_isMobilePlatform) {
      _destination = BlinkNavDestination.explorer;
    }
    await _fileWorkspace.attachVault(vault, startWatcher: !lifecycle.isQuiet);
    _lastObservedFileTasks = _fileWorkspace.allTasks;
    _lastObservedRulesRevision = _fileWorkspace.vaultRulesRevision;
    _fileVaultDerivationSub = vault.derivationReports.listen((_) {
      if (!_vaultSwitchInFlight) {
        _globalTasks.scheduleRefresh();
      }
    }, onError: (_) {});
    _fileVaultReconcileSub = vault.reconcileReports.listen((_) {
      if (!_vaultSwitchInFlight) {
        _globalTasks.scheduleRefresh();
      }
    }, onError: (_) {});
    _fileVaultRulesSub = vault.rulesChanges.listen((_) {
      if (!_vaultSwitchInFlight) {
        _globalTasks.scheduleRefresh();
      }
    }, onError: (_) {});
    await _syncController.ensureFileVaultAttached(
      vault,
      vaultDisplayName: activeVaultDisplayName,
    );
    _safeNotify();
  }

  Future<void> refreshAll() async {
    if (_fileVault != null && _fileVault!.isOpen) {
      await _fileWorkspace.refreshAll();
      _safeNotify();
    }
  }

  void setDestination(BlinkNavDestination next) {
    if (_destination == next) {
      return;
    }
    _destination = next;
    _safeNotify();
  }

  /// Switches to File Explorer mode, ensures the sidebar is expanded, and
  /// reveals/highlights [osRelPath] in the directory tree (`Ctrl/Cmd+Shift+E`
  /// and `⋯ → 在文件树中显示`).
  void revealFileInExplorerTree(String osRelPath) {
    if (!hasOpenVault) {
      return;
    }
    _destination = BlinkNavDestination.explorer;
    _sidebarCollapsed = false;
    _fileWorkspace.explorer.revealPath(osRelPath);
    _safeNotify();
  }

  /// Opens the current effective data folder in the OS file manager.
  Future<void> openVaultDirectoryInSystemExplorer() async {
    if (hasOpenVault) {
      await _fileWorkspace.openVaultRootInSystemExplorer();
      return;
    }
    final result = await shellLauncher.openDirectory(effectiveVaultDir.path);
    if (!result.ok) {
      showBanner(result.errorMessage ?? '无法打开数据文件夹。', isError: true);
    }
  }

  void selectSettingsCategory(SettingsCategory category) {
    if (_selectedSettingsCategory == category) {
      return;
    }
    _selectedSettingsCategory = category;
    _safeNotify();
  }

  void openSettingsCategory(SettingsCategory category) {
    final changed =
        _destination != BlinkNavDestination.settings ||
        _selectedSettingsCategory != category;
    if (!changed) {
      return;
    }
    _destination = BlinkNavDestination.settings;
    _selectedSettingsCategory = category;
    _safeNotify();
  }

  void setNoteEditorMode(NoteEditorMode mode, {bool persist = true}) {
    final modeChanged = _noteEditorMode != mode;
    final defaultChanged =
        persist && lifecycle.settings.defaultNoteEditorMode != mode;
    if (!modeChanged && !defaultChanged) {
      return;
    }
    _noteEditorMode = mode;
    if (persist) {
      _lastSyncedDefaultEditorMode = mode;
      lifecycle.updateDefaultNoteEditorMode(mode);
    }
    _safeNotify();
  }

  void toggleNoteEditorMode({bool persist = true}) {
    final next = _noteEditorMode == NoteEditorMode.wysiwyg
        ? NoteEditorMode.source
        : NoteEditorMode.wysiwyg;
    setNoteEditorMode(next, persist: persist);
  }

  void setDefaultNoteEditorMode(NoteEditorMode mode) {
    setNoteEditorMode(mode, persist: true);
  }

  void toggleSidebarCollapsed() {
    _sidebarCollapsed = !_sidebarCollapsed;
    _safeNotify();
  }

  void setSidebarCollapsed(bool collapsed) {
    if (_sidebarCollapsed == collapsed) {
      return;
    }
    _sidebarCollapsed = collapsed;
    _safeNotify();
  }

  void selectMemoFilter(MemoFilterKind filter, {String? tag}) {
    final nextTag = filter == MemoFilterKind.tag ? tag : null;
    if (_selectedMemoFilter == filter && _selectedMemoTag == nextTag) {
      return;
    }
    _selectedMemoFilter = filter;
    _selectedMemoTag = nextTag;
    _safeNotify();
  }

  void selectNoteFilter(NoteFilterKind filter, {String? tag}) {
    final nextTag = filter == NoteFilterKind.tag ? tag : null;
    if (_selectedNoteFilter == filter && _selectedNoteTag == nextTag) {
      return;
    }
    _selectedNoteFilter = filter;
    _selectedNoteTag = nextTag;
    _safeNotify();
  }

  void setSearchModalOpen(bool open) {
    if (_searchModalOpen == open) {
      return;
    }
    _searchModalOpen = open;
    _safeNotify();
  }

  void setSurfaceMode(DesktopSurfacePreference? mode) {
    lifecycle.updateSurfaceMode(mode);
    _safeNotify();
  }

  void clearBanner() {
    if (_bannerMessage == null) {
      return;
    }
    _bannerMessage = null;
    _bannerIsError = false;
    _safeNotify();
  }

  void showBanner(String message, {bool isError = false}) {
    _bannerMessage = message;
    _bannerIsError = isError;
    _safeNotify();
  }

  void clearVaultError() {
    if (_vaultErrorCode == null && _vaultErrorMessage == null) {
      return;
    }
    _vaultErrorCode = null;
    _vaultErrorMessage = null;
    _safeNotify();
  }

  // ---------------------------------------------------------------------------
  // Multi-Vault Registry CRUD, Safe Switching & Cross-Vault Source Jump (#95)
  // ---------------------------------------------------------------------------

  void _setVaultError(BlinkErrorCode code, String message) {
    _vaultErrorCode = code;
    _vaultErrorMessage = message;
    showBanner(message, isError: true);
  }

  String _formatRegistrationError(VaultRegistrationValidation validation) {
    final conflictLabel = _conflictVaultDisplayLabel(
      conflictVaultId: validation.conflictingVaultId,
      conflictPath: validation.conflictingPath,
    );
    switch (validation.overlapKind) {
      case VaultPathOverlapKind.samePath:
        return '该数据文件夹已在列表中（$conflictLabel），无需重复添加。';
      case VaultPathOverlapKind.insideExisting:
        return '目标目录位于已有数据文件夹（$conflictLabel）内部，已按隔离规则拒绝嵌套。';
      case VaultPathOverlapKind.containsExisting:
        return '目标目录包含另一个数据文件夹（$conflictLabel），已按隔离规则拒绝嵌套。';
      case VaultPathOverlapKind.none:
        break;
    }
    if (validation.diagnosticCode == FileVaultDiagnosticCodes.nestedVault) {
      return '目标目录位于另一个 BLINK 数据文件夹内部，已按隔离规则拒绝嵌套。';
    }
    if (validation.diagnosticCode ==
        FileVaultDiagnosticCodes.vaultContainsNestedVault) {
      return '目标目录包含另一个嵌套的 BLINK 数据文件夹，已按隔离规则拒绝。';
    }
    if (validation.diagnosticCode ==
        FileVaultDiagnosticCodes.vaultAlreadyExists) {
      return '目标目录已包含数据文件夹（vault.json 或 .blink），请改用“添加已有数据文件夹”。';
    }
    if (validation.diagnosticCode ==
            FileVaultDiagnosticCodes.format1RequiresMigration ||
        validation.diagnosticCode == 'unsupported_vault_format') {
      return _unsupportedLegacyFormatMessage;
    }
    return _formatInspectionError(validation.inspection);
  }

  String _formatInspectionError(VaultInspectionResult inspection) {
    switch (inspection.status) {
      case VaultInspectionStatus.channelMismatch:
        return '通道锁冲突（channel_mismatch）：目标目录属于其他通道，当前通道为 '
            '${expectedChannel.wireValue}，已拒绝跨通道打开。';
      case VaultInspectionStatus.requiresNewerBlink:
        return '版本不兼容（protocol_mismatch）：目标数据文件夹由更新版本的 BLINK 创建，请先升级客户端。';
      case VaultInspectionStatus.readyFormat1:
      case VaultInspectionStatus.migrationInProgress:
        return _unsupportedLegacyFormatMessage;
      case VaultInspectionStatus.dbIdentityMismatch:
        return '目标数据文件夹的数据库身份与 vault.json 不一致，已保持原文件不动。';
      case VaultInspectionStatus.vaultJsonInvalid:
        return '数据文件夹配置异常（vault.json 无法读取或格式无效）：已保持原文件不动，请检查目录。';
      case VaultInspectionStatus.vaultJsonMissing:
        return '目标目录存在内部数据但缺少根目录 vault.json，已保持原文件不动。';
      case VaultInspectionStatus.directoryMissing:
        return '目标数据文件夹不存在或磁盘未挂载。';
      case VaultInspectionStatus.directoryUnreadable:
        return '目标数据文件夹无法读取，请检查访问权限。';
      case VaultInspectionStatus.nestedVaultConflict:
        if (inspection.diagnosticCode ==
            FileVaultDiagnosticCodes.vaultContainsNestedVault) {
          return '目标目录包含另一个嵌套的 BLINK 数据文件夹，已按隔离规则拒绝。';
        }
        return '目标目录位于另一个 BLINK 数据文件夹内部，已按隔离规则拒绝嵌套。';
      case VaultInspectionStatus.ioError:
        return inspection.errorMessage != null &&
                inspection.errorMessage!.trim().isNotEmpty
            ? '读取数据文件夹失败：${inspection.errorMessage}'
            : '读取数据文件夹失败。';
      case VaultInspectionStatus.readyFormat2:
      case VaultInspectionStatus.emptyOrUnregistered:
        return inspection.errorMessage ?? '数据文件夹校验未通过。';
    }
  }

  String _conflictVaultDisplayLabel({
    String? conflictVaultId,
    String? conflictPath,
  }) {
    if (conflictVaultId != null) {
      final match = lifecycle.settings.findRegisteredVaultById(conflictVaultId);
      if (match != null) {
        return match.displayName;
      }
    }
    if (conflictPath != null && conflictPath.trim().isNotEmpty) {
      return _defaultDisplayNameForPath(conflictPath);
    }
    return '其他数据文件夹';
  }

  /// Registers an existing Format 2 vault directory, or initializes an existing
  /// plain folder as a new Format 2 vault (`allowInitializePlainFolder`).
  ///
  /// Enforces channel forbidden paths, registry overlap, bidirectional
  /// nested-vault guards, unsupported legacy format rejection, and DB identity
  /// verification (`INV-06`, `INV-11`, `DEC-040`).
  /// When [switchImmediately] is `false` and a Format 2 vault has no
  /// `.blink/db/blink.db` yet, runs a one-shot `open -> scanAndDerive -> close`
  /// so cross-vault global tasks see its tasks immediately.
  Future<RegisteredVaultEntry?> registerExistingVault({
    required String path,
    String? displayName,
    bool switchImmediately = false,
  }) async {
    if (_isDisposed) {
      return null;
    }
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      _setVaultError(BlinkErrorCode.invalidArgument, '数据文件夹路径不能为空。');
      return null;
    }
    if (switchImmediately && isVaultSwitchingLocked) {
      _setVaultError(BlinkErrorCode.invalidArgument, vaultSwitchLockReason!);
      return null;
    }
    if (lifecycle.paths.isForbiddenTargetPath(trimmed)) {
      _setVaultError(
        BlinkErrorCode.channelMismatch,
        '通道隔离保护（channel_mismatch）：目标目录与受保护通道目录重叠，已拒绝添加。',
      );
      return null;
    }

    final validation = await VaultDirectoryValidator.validateForRegistration(
      candidateDir: Directory(trimmed),
      expectedChannel: expectedChannel,
      existingVaults: _registeredVaultRefs(),
      allowCreateNew: false,
      allowFormat1Existing: false,
      allowInitializePlainFolder: true,
      checkDbIdentity: true,
    );
    if (!validation.isValid) {
      _setVaultError(
        validation.errorCode ?? BlinkErrorCode.invalidArgument,
        _formatRegistrationError(validation),
      );
      return null;
    }

    final canonicalDir = validation.inspection.directory;
    String? resolvedVaultId = validation.inspection.vaultId;
    try {
      if (validation.inspection.status ==
          VaultInspectionStatus.emptyOrUnregistered) {
        final created = await FileVault.create(
          _buildFileVaultConfig(canonicalDir),
        );
        try {
          await created.scanAndDerive();
          resolvedVaultId = created.meta.vaultId;
        } finally {
          await created.close();
        }
      } else if (validation.inspection.status ==
              VaultInspectionStatus.readyFormat2 &&
          !validation.inspection.hasMainDb &&
          !switchImmediately) {
        final bootstrapped = await FileVault.open(
          _buildFileVaultConfig(canonicalDir),
        );
        try {
          await bootstrapped.scanAndDerive();
          resolvedVaultId = bootstrapped.meta.vaultId;
        } finally {
          await bootstrapped.close();
        }
      }
    } on BlinkException catch (error) {
      _setVaultError(error.code, _formatVaultError(error));
      return null;
    } catch (error) {
      _setVaultError(BlinkErrorCode.ioError, '初始化数据文件夹失败：$error');
      return null;
    }

    final entry = RegisteredVaultEntry(
      id: generateUuidV7(),
      path: canonicalDir.path,
      displayName: _normalizeDisplayName(
        displayName,
        fallbackPath: canonicalDir.path,
      ),
      vaultId: resolvedVaultId,
      createdAtUtc: DateTime.now().toUtc(),
    );

    final settings = lifecycle.settings;
    final nextList = <RegisteredVaultEntry>[...registeredVaults, entry];
    lifecycle.updateVaultRegistry(
      registeredVaults: nextList,
      activeVaultId: settings.activeVaultId ?? entry.id,
      defaultVaultId: settings.defaultVaultId ?? entry.id,
      customVaultPath: isVaultSwitchingLocked ? settings.customVaultPath : null,
      clearCustomVaultPath:
          isVaultSwitchingLocked && settings.customVaultPath == null,
    );

    if (switchImmediately) {
      final switched = await switchToRegisteredVault(entry.id);
      if (!switched) {
        return null;
      }
      return lifecycle.settings.findRegisteredVaultById(entry.id) ?? entry;
    }

    _vaultErrorCode = null;
    _vaultErrorMessage = null;
    await _globalTasks.refresh(force: true);
    showBanner('已添加数据文件夹“${entry.displayName}”。');
    _safeNotify();
    return entry;
  }

  /// Creates a brand-new Format 2 file-native vault at [path], validates
  /// forbidden channel paths / registry overlap / bidirectional nested vaults,
  /// registers it, and optionally switches to it immediately.
  Future<RegisteredVaultEntry?> createAndRegisterVault({
    required String path,
    String? displayName,
    bool switchImmediately = true,
  }) async {
    if (_isDisposed) {
      return null;
    }
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      _setVaultError(BlinkErrorCode.invalidArgument, '新建数据文件夹路径不能为空。');
      return null;
    }
    if (switchImmediately && isVaultSwitchingLocked) {
      _setVaultError(BlinkErrorCode.invalidArgument, vaultSwitchLockReason!);
      return null;
    }
    if (lifecycle.paths.isForbiddenTargetPath(trimmed)) {
      _setVaultError(
        BlinkErrorCode.channelMismatch,
        '通道隔离保护（channel_mismatch）：目标目录与受保护通道目录重叠，已拒绝新建。',
      );
      return null;
    }

    final validation = await VaultDirectoryValidator.validateForRegistration(
      candidateDir: Directory(trimmed),
      expectedChannel: expectedChannel,
      existingVaults: _registeredVaultRefs(),
      allowCreateNew: true,
      checkDbIdentity: true,
    );
    if (!validation.isValid) {
      _setVaultError(
        validation.errorCode ?? BlinkErrorCode.invalidArgument,
        _formatRegistrationError(validation),
      );
      return null;
    }

    final canonicalDir = validation.inspection.directory;
    String createdVaultId;
    try {
      final created = await FileVault.create(
        _buildFileVaultConfig(canonicalDir),
      );
      try {
        if (!switchImmediately) {
          await created.scanAndDerive();
        }
        createdVaultId = created.meta.vaultId;
      } finally {
        await created.close();
      }
    } on BlinkException catch (error) {
      _setVaultError(error.code, _formatVaultError(error));
      return null;
    } catch (error) {
      _setVaultError(BlinkErrorCode.ioError, '新建数据文件夹失败：$error');
      return null;
    }

    final entry = RegisteredVaultEntry(
      id: generateUuidV7(),
      path: canonicalDir.path,
      displayName: _normalizeDisplayName(
        displayName,
        fallbackPath: canonicalDir.path,
      ),
      vaultId: createdVaultId,
      createdAtUtc: DateTime.now().toUtc(),
    );

    final settings = lifecycle.settings;
    final nextList = <RegisteredVaultEntry>[...registeredVaults, entry];
    lifecycle.updateVaultRegistry(
      registeredVaults: nextList,
      activeVaultId: settings.activeVaultId ?? entry.id,
      defaultVaultId: settings.defaultVaultId ?? entry.id,
      customVaultPath: isVaultSwitchingLocked ? settings.customVaultPath : null,
      clearCustomVaultPath:
          isVaultSwitchingLocked && settings.customVaultPath == null,
    );

    if (switchImmediately) {
      final switched = await switchToRegisteredVault(entry.id);
      if (!switched) {
        return null;
      }
      return lifecycle.settings.findRegisteredVaultById(entry.id) ?? entry;
    }

    _vaultErrorCode = null;
    _vaultErrorMessage = null;
    await _globalTasks.refresh(force: true);
    showBanner('已新建数据文件夹“${entry.displayName}”。');
    _safeNotify();
    return entry;
  }

  /// Creates and registers a managed Format 2 vault under
  /// [BlinkPaths.managedVaultsRootDir] (which stays outside the co-rooted
  /// default vault on Android, `INV-06`) by sanitizing and deduplicating
  /// [displayName].
  Future<RegisteredVaultEntry?> createManagedVault({
    required String displayName,
    bool switchImmediately = true,
  }) async {
    if (_isDisposed) {
      return null;
    }
    final trimmedName = displayName.trim();
    if (trimmedName.isEmpty) {
      _setVaultError(BlinkErrorCode.invalidArgument, '数据文件夹名称不能为空。');
      return null;
    }
    if (switchImmediately && isVaultSwitchingLocked) {
      _setVaultError(BlinkErrorCode.invalidArgument, vaultSwitchLockReason!);
      return null;
    }

    final managedRoot = lifecycle.paths.managedVaultsRootDir;
    if (lifecycle.paths.isForbiddenTargetPath(managedRoot.path)) {
      _setVaultError(
        BlinkErrorCode.channelMismatch,
        '通道隔离保护（channel_mismatch）：托管数据文件夹根目录与受保护通道目录重叠，已拒绝新建。',
      );
      return null;
    }

    var cleanFolder = sanitizeFileName(trimmedName, fallback: '数据文件夹');
    while (cleanFolder.startsWith('.')) {
      cleanFolder = cleanFolder.substring(1).trim();
    }
    if (cleanFolder.isEmpty ||
        FileVaultLayout.isBlinkTempName(cleanFolder) ||
        cleanFolder.toLowerCase() == FileVaultLayout.internalDirName ||
        cleanFolder.toLowerCase() == FileVaultLayout.vaultJsonFileName) {
      cleanFolder = '数据文件夹';
    }

    final existingKeys = <String>{};
    if (managedRoot.existsSync()) {
      try {
        for (final entity in managedRoot.listSync(followLinks: false)) {
          existingKeys.add(
            canonicalKey(toLogicalRelPath(pathBasename(entity.path))),
          );
        }
      } on FileSystemException {
        // Proceed; createAndRegisterVault will surface any real I/O failure.
      }
    }

    final existingRefs = _registeredVaultRefs();
    final uniqueFolder = dedupeName(cleanFolder, (candidate) {
      if (existingKeys.contains(canonicalKey(toLogicalRelPath(candidate)))) {
        return true;
      }
      final candidatePath = pathJoin(managedRoot.path, candidate);
      return VaultDirectoryValidator.checkOverlap(
            candidatePath,
            existingRefs,
          ).kind !=
          VaultPathOverlapKind.none;
    });

    final targetPath = pathJoin(managedRoot.path, uniqueFolder);
    return createAndRegisterVault(
      path: targetPath,
      displayName: trimmedName,
      switchImmediately: switchImmediately,
    );
  }

  /// Renames the user-facing display label of registered vault [entryId].
  /// Does not rename or move the underlying directory on disk (`INV-01`).
  Future<bool> renameRegisteredVault(
    String entryId,
    String newDisplayName,
  ) async {
    if (_isDisposed) {
      return false;
    }
    final trimmed = newDisplayName.trim();
    if (trimmed.isEmpty) {
      showBanner('数据文件夹名称不能为空。', isError: true);
      return false;
    }
    final current = registeredVaults;
    final idx = current.indexWhere((entry) => entry.id == entryId);
    if (idx < 0) {
      showBanner('找不到对应的数据文件夹记录。', isError: true);
      return false;
    }
    if (current[idx].displayName == trimmed) {
      return true;
    }
    final updated = List<RegisteredVaultEntry>.of(current);
    updated[idx] = updated[idx].copyWith(displayName: trimmed);
    final settings = lifecycle.settings;
    lifecycle.updateVaultRegistry(
      registeredVaults: updated,
      activeVaultId: settings.activeVaultId,
      defaultVaultId: settings.defaultVaultId,
      customVaultPath: isVaultSwitchingLocked ? settings.customVaultPath : null,
      clearCustomVaultPath:
          isVaultSwitchingLocked && settings.customVaultPath == null,
    );
    if (activeRegisteredVault?.id == entryId) {
      _syncController.setActiveVaultDisplayName(trimmed);
    }
    await _globalTasks.refresh(force: true);
    showBanner('已重命名数据文件夹为“$trimmed”。');
    _safeNotify();
    return true;
  }

  /// Sets [entryId] as the default startup vault. Blocked when
  /// [isVaultSwitchingLocked] is `true`.
  Future<bool> setDefaultRegisteredVault(String entryId) async {
    if (_isDisposed) {
      return false;
    }
    if (isVaultSwitchingLocked) {
      showBanner(vaultSwitchLockReason!, isError: true);
      return false;
    }
    final entry = lifecycle.settings.findRegisteredVaultById(entryId);
    if (entry == null) {
      showBanner('找不到对应的数据文件夹记录。', isError: true);
      return false;
    }
    if (lifecycle.settings.defaultVaultId == entryId) {
      return true;
    }
    lifecycle.updateVaultRegistry(
      registeredVaults: registeredVaults,
      activeVaultId: lifecycle.settings.activeVaultId,
      defaultVaultId: entryId,
    );
    showBanner('已将“${entry.displayName}”设为默认数据文件夹。');
    _safeNotify();
    return true;
  }

  /// Removes [entryId] from the client registry ONLY.
  ///
  /// - **NEVER** deletes or moves any files on disk (`INV-01`).
  /// - **NEVER** deletes OS SecretStore credentials (`INV-08`).
  /// - Refuses removing the last remaining registered vault.
  /// - If [entryId] is currently active, switches to the default/fallback vault
  ///   FIRST and aborts removal if switching fails.
  Future<bool> removeRegisteredVault(String entryId) async {
    if (_isDisposed) {
      return false;
    }
    final current = registeredVaults;
    final target = lifecycle.settings.findRegisteredVaultById(entryId);
    if (target == null) {
      showBanner('找不到对应的数据文件夹记录。', isError: true);
      return false;
    }
    if (current.length <= 1) {
      showBanner('至少需要保留一个已登记的数据文件夹，无法移除最后一项。', isError: true);
      return false;
    }

    final remaining = current
        .where((entry) => entry.id != entryId)
        .toList(growable: false);
    final openPath = _currentOpenVaultPath;
    final isCurrentlyActive =
        activeRegisteredVault?.id == entryId ||
        lifecycle.settings.activeVaultId == entryId ||
        (openPath != null &&
            VaultDirectoryValidator.compareDirectoryPaths(
                  openPath,
                  target.path,
                ) ==
                VaultPathOverlapKind.samePath);

    if (isCurrentlyActive) {
      if (isVaultSwitchingLocked) {
        showBanner(vaultSwitchLockReason!, isError: true);
        return false;
      }
      final fallback = _pickFallbackVault(remaining);
      final switched = await switchToRegisteredVault(fallback.id);
      if (!switched) {
        return false;
      }
    }

    final latestRemaining = registeredVaults
        .where((entry) => entry.id != entryId)
        .toList(growable: false);
    if (latestRemaining.isEmpty) {
      return false;
    }

    final settings = lifecycle.settings;
    final nextActiveId =
        (settings.activeVaultId != null &&
            latestRemaining.any((entry) => entry.id == settings.activeVaultId))
        ? settings.activeVaultId!
        : latestRemaining.first.id;
    final nextDefaultId =
        (settings.defaultVaultId != null &&
            latestRemaining.any((entry) => entry.id == settings.defaultVaultId))
        ? settings.defaultVaultId!
        : nextActiveId;

    lifecycle.updateVaultRegistry(
      registeredVaults: latestRemaining,
      activeVaultId: nextActiveId,
      defaultVaultId: nextDefaultId,
      customVaultPath: isVaultSwitchingLocked ? settings.customVaultPath : null,
      clearCustomVaultPath:
          isVaultSwitchingLocked && settings.customVaultPath == null,
    );

    await _globalTasks.refresh(force: true);
    showBanner('已从列表移除“${target.displayName}”（磁盘文件未删除）。');
    _safeNotify();
    return true;
  }

  RegisteredVaultEntry _pickFallbackVault(
    List<RegisteredVaultEntry> candidates,
  ) {
    final configuredDefault = lifecycle.settings.defaultRegisteredVault;
    if (configuredDefault != null &&
        candidates.any((entry) => entry.id == configuredDefault.id)) {
      return configuredDefault;
    }
    for (final entry in candidates) {
      if (lifecycle.paths.isSameCanonicalPath(
        entry.path,
        lifecycle.paths.defaultVaultDir.path,
      )) {
        return entry;
      }
    }
    return candidates.first;
  }

  /// Safely switches the active vault to the registered entry [entryId].
  Future<bool> switchToRegisteredVault(
    String entryId, {
    bool awaitGlobalTasksRefresh = true,
  }) async {
    if (_isDisposed) {
      return false;
    }
    if (isVaultSwitchingLocked) {
      _setVaultError(BlinkErrorCode.invalidArgument, vaultSwitchLockReason!);
      return false;
    }
    final entry = lifecycle.settings.findRegisteredVaultById(entryId);
    if (entry == null) {
      _setVaultError(BlinkErrorCode.notFound, '找不到对应的数据文件夹记录。');
      return false;
    }
    final canInitDefault =
        entry.vaultId == null &&
        lifecycle.paths.isSameCanonicalPath(
          entry.path,
          lifecycle.paths.defaultVaultDir.path,
        );
    return _performVaultSwitch(
      targetPath: entry.path,
      targetEntry: entry,
      allowInitializeIfMissing: canInitDefault,
      emitSamePathBanner: false,
      awaitGlobalTasksRefresh: awaitGlobalTasksRefresh,
    );
  }

  /// Switches the active `<BLINK_VAULT_DIR>` folder by path (integrated with
  /// the multi-vault registry). On `channel_mismatch`, `protocol_mismatch`,
  /// nested/overlap, or I/O errors, preserves the existing open vault and
  /// surfaces an honest diagnostic banner (`INV-06`, `INV-11`).
  Future<bool> switchVaultDirectory(String newPath) async {
    if (_isDisposed) {
      return false;
    }
    final trimmed = newPath.trim();
    if (trimmed.isEmpty) {
      return false;
    }
    if (isVaultSwitchingLocked) {
      showBanner(vaultSwitchLockReason!, isError: true);
      return false;
    }
    final existingEntry = _findRegisteredVaultByPath(trimmed);
    return _performVaultSwitch(
      targetPath: existingEntry?.path ?? trimmed,
      targetEntry: existingEntry,
      allowInitializeIfMissing: true,
      emitSamePathBanner: true,
    );
  }

  /// Alias for [switchVaultDirectory].
  Future<bool> switchVaultPath(String rawPath) => switchVaultDirectory(rawPath);

  Future<bool> _performVaultSwitch({
    required String targetPath,
    required RegisteredVaultEntry? targetEntry,
    required bool allowInitializeIfMissing,
    required bool emitSamePathBanner,
    bool awaitGlobalTasksRefresh = true,
  }) async {
    final trimmed = targetPath.trim();
    if (trimmed.isEmpty || _isDisposed) {
      return false;
    }
    if (_vaultSwitchInFlight) {
      showBanner('正在切换数据文件夹，请稍候。', isError: true);
      return false;
    }
    if (isVaultSwitchingLocked) {
      _setVaultError(BlinkErrorCode.invalidArgument, vaultSwitchLockReason!);
      return false;
    }
    if (lifecycle.paths.isForbiddenTargetPath(trimmed)) {
      _setVaultError(
        BlinkErrorCode.channelMismatch,
        '通道隔离保护（channel_mismatch）：目标目录与受保护通道目录重叠，已拒绝切换。',
      );
      return false;
    }

    // 1. Short-circuit if target is already the active open vault.
    final currentVaultPath = _currentOpenVaultPath;
    if (currentVaultPath != null &&
        VaultDirectoryValidator.compareDirectoryPaths(
              currentVaultPath,
              trimmed,
            ) ==
            VaultPathOverlapKind.samePath) {
      _vaultErrorCode = null;
      _vaultErrorMessage = null;
      if (targetEntry != null &&
          lifecycle.settings.activeVaultId != targetEntry.id) {
        lifecycle.updateVaultRegistry(
          registeredVaults: registeredVaults,
          activeVaultId: targetEntry.id,
          defaultVaultId: lifecycle.settings.defaultVaultId,
        );
      }
      if (emitSamePathBanner) {
        showBanner('当前已打开该数据文件夹。');
      } else {
        _safeNotify();
      }
      return true;
    }

    // Reject path overlap against other registered vaults when switching by raw path.
    if (targetEntry == null) {
      final overlap = VaultDirectoryValidator.checkOverlap(
        trimmed,
        _registeredVaultRefs(),
      );
      if (overlap.kind == VaultPathOverlapKind.insideExisting ||
          overlap.kind == VaultPathOverlapKind.containsExisting) {
        final conflictLabel = _conflictVaultDisplayLabel(
          conflictVaultId: overlap.conflict?.id,
          conflictPath: overlap.conflict?.path,
        );
        final msg = overlap.kind == VaultPathOverlapKind.insideExisting
            ? '目标目录位于已登记的数据文件夹（$conflictLabel）内部，已按隔离规则拒绝嵌套。'
            : '目标目录包含已登记的数据文件夹（$conflictLabel），已按隔离规则拒绝嵌套。';
        _setVaultError(BlinkErrorCode.invalidArgument, msg);
        return false;
      }
    }

    _vaultSwitchInFlight = true;
    _isLoading = true;
    _safeNotify();

    FileVault? nextFileVault;
    try {
      // 2. Flush drafts FIRST while the old vault is still open (`INV-01`, `INV-07`).
      final previousFileVault = _fileVault;
      final previousFileVaultOwned = _ownsFileVault;

      final flushError = await _runDraftFlushHooks();
      if (flushError != null) {
        final msg = flushError is BlinkException
            ? '切库前保存当前草稿失败：${flushError.message}，已取消切换以保留未保存内容。'
            : '切库前保存当前草稿失败，已取消切换以保留未保存内容。';
        _setVaultError(
          flushError is BlinkException
              ? flushError.code
              : BlinkErrorCode.ioError,
          msg,
        );
        return false;
      }

      // 3. Probe & open target vault BEFORE detaching the old vault so any
      //    failure keeps the old vault open and completely unharmed.
      final targetDir = Directory(trimmed);
      final inspection = await VaultDirectoryValidator.inspect(
        targetDir,
        expectedChannel: expectedChannel,
        checkAncestors: true,
        checkDescendants: false,
        checkDbIdentity: true,
      );

      switch (inspection.status) {
        case VaultInspectionStatus.readyFormat2:
          nextFileVault = await FileVault.open(
            _buildFileVaultConfig(inspection.directory),
          );
        case VaultInspectionStatus.readyFormat1:
        case VaultInspectionStatus.migrationInProgress:
          _setVaultError(
            BlinkErrorCode.protocolMismatch,
            _unsupportedLegacyFormatMessage,
          );
          return false;
        case VaultInspectionStatus.directoryMissing:
        case VaultInspectionStatus.emptyOrUnregistered:
          if (!allowInitializeIfMissing) {
            final msg =
                inspection.status == VaultInspectionStatus.directoryMissing
                ? '目标数据文件夹不存在或磁盘未挂载，已保留当前数据文件夹。'
                : '目标数据文件夹的 vault.json 已缺失，已保留原目录不动。';
            _setVaultError(BlinkErrorCode.ioError, msg);
            return false;
          }
          // Enforce descendant nested-vault guard before creating a brand-new vault.
          final descendant =
              await VaultDirectoryValidator.findDescendantVaultRoot(
                inspection.directory,
              );
          if (descendant != null) {
            _setVaultError(
              BlinkErrorCode.invalidArgument,
              '目标目录包含另一个嵌套的 BLINK 数据文件夹，已按隔离规则拒绝。',
            );
            return false;
          }
          nextFileVault = await FileVault.create(
            _buildFileVaultConfig(inspection.directory),
          );
        case VaultInspectionStatus.channelMismatch:
        case VaultInspectionStatus.requiresNewerBlink:
        case VaultInspectionStatus.dbIdentityMismatch:
        case VaultInspectionStatus.vaultJsonInvalid:
        case VaultInspectionStatus.vaultJsonMissing:
        case VaultInspectionStatus.directoryUnreadable:
        case VaultInspectionStatus.nestedVaultConflict:
        case VaultInspectionStatus.ioError:
          _setVaultError(
            inspection.errorCode ?? BlinkErrorCode.ioError,
            _formatInspectionError(inspection),
          );
          return false;
      }

      // 4. Detach old vault cleanly (sync bounded wait, file workspace).
      await _cancelSubscriptions();
      await _syncController.detachVault();
      await _fileWorkspace.attachVault(null);
      _selectedMemoFilter = MemoFilterKind.all;
      _selectedMemoTag = null;
      _selectedNoteFilter = NoteFilterKind.all;
      _selectedNoteTag = null;
      _searchModalOpen = false;
      _vaultErrorCode = null;
      _vaultErrorMessage = null;

      // 5. Persist active vault + synced `vaultId` before attaching sync so
      //    `activeVaultDisplayName` is immediately accurate.
      _commitSwitchedVaultToRegistry(
        targetEntry: targetEntry,
        openedPath: nextFileVault.layout.root.path,
        openedVaultId: nextFileVault.meta.vaultId,
      );

      // Attach new vault & sync.
      final attached = nextFileVault;
      nextFileVault = null;
      _ownsFileVault = true;
      await _attachFileVault(attached);

      _vaultSwitchEpoch++;

      // 6. Close previous owned vault cleanly (`wal_checkpoint(TRUNCATE)`).
      if (previousFileVault != null &&
          previousFileVaultOwned &&
          previousFileVault.isOpen) {
        await previousFileVault.close();
      }

      // 7. Refresh cross-vault global tasks and announce switch.
      if (awaitGlobalTasksRefresh) {
        await _globalTasks.refresh(force: true);
      } else {
        _globalTasks.scheduleRefresh();
      }
      showBanner('已切换至“$activeVaultDisplayName”。');
      return true;
    } on BlinkException catch (error) {
      await _closeUnattachedVault(nextFileVault);
      _setVaultError(error.code, _formatVaultError(error));
      return false;
    } catch (error) {
      await _closeUnattachedVault(nextFileVault);
      _setVaultError(BlinkErrorCode.ioError, '切换数据文件夹失败：$error');
      return false;
    } finally {
      _vaultSwitchInFlight = false;
      _isLoading = false;
      _safeNotify();
    }
  }

  void _commitSwitchedVaultToRegistry({
    required RegisteredVaultEntry? targetEntry,
    required String openedPath,
    required String openedVaultId,
  }) {
    final current = List<RegisteredVaultEntry>.of(registeredVaults);
    String activeId;
    var matchedIdx = targetEntry != null
        ? current.indexWhere((entry) => entry.id == targetEntry.id)
        : -1;
    if (matchedIdx < 0) {
      matchedIdx = current.indexWhere(
        (entry) =>
            VaultDirectoryValidator.compareDirectoryPaths(
              entry.path,
              openedPath,
            ) ==
            VaultPathOverlapKind.samePath,
      );
    }
    if (matchedIdx >= 0) {
      current[matchedIdx] = current[matchedIdx].copyWith(
        vaultId: openedVaultId,
      );
      activeId = current[matchedIdx].id;
    } else {
      final created = RegisteredVaultEntry(
        id: generateUuidV7(),
        path: openedPath,
        displayName: _defaultDisplayNameForPath(openedPath),
        vaultId: openedVaultId,
        createdAtUtc: DateTime.now().toUtc(),
      );
      current.add(created);
      activeId = created.id;
    }

    lifecycle.updateVaultRegistry(
      registeredVaults: current,
      activeVaultId: activeId,
      defaultVaultId: lifecycle.settings.defaultVaultId ?? activeId,
    );
  }

  static Future<void> _closeUnattachedVault(FileVault? fileVault) async {
    if (fileVault != null && fileVault.isOpen) {
      try {
        await fileVault.close();
      } catch (_) {}
    }
  }

  Future<bool> pickAndSwitchVaultDirectory() async {
    final dirPath = await filePicker.pickDirectory(title: '选择 BLINK 数据文件夹');
    if (dirPath == null || dirPath.trim().isEmpty) {
      return false;
    }
    return switchVaultDirectory(dirPath);
  }

  /// Resets the active data folder back to the channel's default vault
  /// directory (`paths.defaultVaultDir`), clearing `customVaultPath` to `null`.
  Future<bool> resetToDefaultVault() async {
    if (_isDisposed) {
      return false;
    }
    if (isVaultSwitchingLocked) {
      showBanner(vaultSwitchLockReason!, isError: true);
      return false;
    }
    final defaultPath = lifecycle.paths.defaultVaultDir.path;
    final defaultEntry = _findRegisteredVaultByPath(defaultPath);
    final ok = defaultEntry != null
        ? await switchToRegisteredVault(defaultEntry.id)
        : await switchVaultDirectory(defaultPath);
    if (ok) {
      lifecycle.updateCustomVaultPath(null);
      _safeNotify();
    }
    return ok;
  }

  /// Alias for [resetToDefaultVault].
  Future<bool> resetVaultToDefault() => resetToDefaultVault();

  /// Jumps from a cross-vault [GlobalVaultTask] back to its source Markdown
  /// file (and exact 0-based line index).
  ///
  /// - Flushes active drafts first (`INV-07`).
  /// - If [task] belongs to a non-active vault, performs a safe vault switch
  ///   first and aborts cleanly if the switch fails.
  /// - Resolves the [VaultFileRecord] by `fileId` (with `osRelPath`/`relPath`
  ///   fallback if re-indexed), optionally opens it in the desktop multi-tab
  ///   workspace with [targetLineIndex] and navigates to
  ///   [BlinkNavDestination.explorer], and returns the resolved record + line so
  ///   mobile UI can push `BlinkMobileFullscreenOpenerPage` directly.
  Future<TaskSourceJumpResult> jumpToTaskSource(
    GlobalVaultTask task, {
    bool openInDesktopWorkspace = true,
  }) async {
    if (_isDisposed) {
      return const TaskSourceJumpResult(
        success: false,
        errorMessage: '工作区已关闭。',
      );
    }

    final flushError = await _runDraftFlushHooks();
    if (flushError != null) {
      final msg = flushError is BlinkException
          ? '跳转前保存当前草稿失败：${flushError.message}，已取消跳转以保留未保存内容。'
          : '跳转前保存当前草稿失败，已取消跳转以保留未保存内容。';
      showBanner(msg, isError: true);
      return TaskSourceJumpResult(success: false, errorMessage: msg);
    }

    final currentOpenPath = _currentOpenVaultPath;
    final alreadyActive =
        currentOpenPath != null &&
        VaultDirectoryValidator.compareDirectoryPaths(
              currentOpenPath,
              task.vaultPath,
            ) ==
            VaultPathOverlapKind.samePath;

    if (!alreadyActive) {
      if (isVaultSwitchingLocked) {
        final msg = vaultSwitchLockReason!;
        showBanner(msg, isError: true);
        return TaskSourceJumpResult(success: false, errorMessage: msg);
      }
      final switched = await switchToRegisteredVault(
        task.vaultTargetId,
        awaitGlobalTasksRefresh: false,
      );
      if (!switched) {
        final msg =
            _vaultErrorMessage ?? '无法切换到数据文件夹“${task.vaultDisplayName}”。';
        return TaskSourceJumpResult(success: false, errorMessage: msg);
      }
    }

    final activeFv = _fileVault;
    if (activeFv == null || !activeFv.isOpen) {
      const msg = '目标数据文件夹未能正常打开，无法定位原笔记。';
      showBanner(msg, isError: true);
      return const TaskSourceJumpResult(success: false, errorMessage: msg);
    }

    VaultFileRecord? record;
    if (task.fileId != null && task.fileId!.isNotEmpty) {
      final byId = activeFv.repository.getFile(task.fileId!);
      if (byId != null && !byId.isDeleted) {
        record = byId;
      }
    }
    if (record == null &&
        task.osRelPath != null &&
        task.osRelPath!.isNotEmpty) {
      record = activeFv.index.activeByOsRelPath(task.osRelPath!);
      if (record == null) {
        final byCanonical = activeFv.index.activeByCanonicalKeyOf(
          task.osRelPath!,
        );
        if (byCanonical.isNotEmpty) {
          record = byCanonical.first;
        }
      }
    }
    if (record == null && task.relPath != null && task.relPath!.isNotEmpty) {
      record = activeFv.index.activeByOsRelPath(task.relPath!);
      if (record == null) {
        final byCanonical = activeFv.index.activeByCanonicalKeyOf(
          task.relPath!,
        );
        if (byCanonical.isNotEmpty) {
          record = byCanonical.first;
        }
      }
    }

    if (record == null) {
      const msg = '找不到该待办所在的源笔记，可能已被移动或删除。';
      showBanner(msg, isError: true);
      return const TaskSourceJumpResult(success: false, errorMessage: msg);
    }
    if (activeFv.rulesMatcher.isIgnored(record.osRelPath)) {
      const msg = '该文件已被工作区忽略规则排除，无法直接打开。';
      showBanner(msg, isError: true);
      return const TaskSourceJumpResult(success: false, errorMessage: msg);
    }

    final targetLine = _resolveLatestLineIndexForJump(
      activeFv,
      record.fileId,
      task,
    );
    if (openInDesktopWorkspace) {
      _fileWorkspace.openFile(
        record.fileId,
        activate: true,
        revealInTree: true,
        targetLineIndex: targetLine,
      );
      setDestination(BlinkNavDestination.explorer);
    }
    return TaskSourceJumpResult(
      success: true,
      file: record,
      lineIndex: targetLine,
    );
  }

  static int? _resolveLatestLineIndexForJump(
    FileVault activeFv,
    String fileId,
    GlobalVaultTask task,
  ) {
    final fp = task.fingerprint;
    if (fp != null) {
      final currentTasks = activeFv.repository.listTasks(
        scope: PrivacyScope.localWithPrivate,
        includeExcluded: true,
      );
      for (final item in currentTasks) {
        if (item.fileId == fileId &&
            item.normalizedText == fp.normalizedText &&
            item.occurrenceIndex == fp.occurrenceIndex) {
          return item.lineIndex;
        }
      }
    }
    return task.lineIndex;
  }

  Future<VaultBackupResult?> createHotBackup() async {
    if (_fileVault != null && _fileVault!.isOpen) {
      return _fileWorkspace.createHotBackup();
    }
    return null;
  }

  Future<bool> rebuildDerivedStores({bool clearAiTables = false}) async {
    if (_fileVault != null && _fileVault!.isOpen) {
      return _fileWorkspace.rebuildDerivedIndex();
    }
    return false;
  }

  /// Shutdown flush hook wired into [DesktopLifecycleController]:
  /// stops embedded sync host/SSE cleanly, flushes active editor drafts, and
  /// checkpoints/closes SQLite WAL cleanly (`INV-07`).
  Future<void> flushAndCloseForShutdown() async {
    Object? firstError;
    try {
      await _syncController.stopForShutdown();
    } catch (error) {
      firstError ??= error;
    }
    firstError ??= await _runDraftFlushHooks();
    final activeFileVault = _fileVault;
    if (activeFileVault != null && activeFileVault.isOpen) {
      try {
        await activeFileVault.close();
      } catch (error) {
        firstError ??= error;
      }
    }
    if (firstError != null) {
      throw firstError;
    }
  }

  String _formatVaultError(BlinkException error) {
    switch (error.code) {
      case BlinkErrorCode.channelMismatch:
        return '通道锁冲突（channel_mismatch）：目标目录属于其他通道，当前通道为 '
            '${expectedChannel.wireValue}，已拒绝跨通道打开。';
      case BlinkErrorCode.protocolMismatch:
        final isLegacy = error.diagnostics.any(
          (diagnostic) =>
              diagnostic.code ==
                  FileVaultDiagnosticCodes.format1RequiresMigration ||
              diagnostic.code == 'unsupported_vault_format',
        );
        if (isLegacy) {
          return _unsupportedLegacyFormatMessage;
        }
        return '版本不兼容（protocol_mismatch）：目标数据文件夹由更新版本的 BLINK 创建，请先升级客户端。';
      default:
        return '打开数据文件夹失败（${error.code.wireCode}）：${error.message}';
    }
  }

  Future<void> _cancelSubscriptions() async {
    await _fileVaultDerivationSub?.cancel();
    await _fileVaultReconcileSub?.cancel();
    await _fileVaultRulesSub?.cancel();
    _fileVaultDerivationSub = null;
    _fileVaultReconcileSub = null;
    _fileVaultRulesSub = null;
  }

  void _safeNotify() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _draftFlushHooks.clear();
    lifecycle.removeListener(_onLifecycleChanged);
    _fileWorkspace.removeListener(_onFileWorkspaceChanged);
    _globalTasks.dispose();
    _fileWorkspace.dispose();
    unawaited(_cancelSubscriptions());
    if (_ownsSyncController) {
      _syncController.dispose();
    }
    if (_ownsFileVault && _fileVault != null && _fileVault!.isOpen) {
      unawaited(_fileVault!.close());
    }
    super.dispose();
  }
}

/// Infers a canonical MIME type from a local file path extension.
String inferMimeTypeFromPath(String filePath) {
  final lower = filePath.toLowerCase();
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.gif')) return 'image/gif';
  if (lower.endsWith('.pdf')) return 'application/pdf';
  if (lower.endsWith('.epub')) return 'application/epub+zip';
  if (lower.endsWith('.md') || lower.endsWith('.markdown')) {
    return 'text/markdown';
  }
  if (lower.endsWith('.txt')) return 'text/plain';
  if (lower.endsWith('.json')) return 'application/json';
  if (lower.endsWith('.mp3')) return 'audio/mpeg';
  if (lower.endsWith('.m4a')) return 'audio/mp4';
  if (lower.endsWith('.ogg') || lower.endsWith('.opus')) return 'audio/ogg';
  if (lower.endsWith('.wav')) return 'audio/wav';
  return 'application/octet-stream';
}

/// Formats a byte count into a compact human-readable string.
String formatByteSize(int bytes) {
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
