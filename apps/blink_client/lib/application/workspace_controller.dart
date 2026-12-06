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
import 'package:blink_client/platform/android/android_platform.dart';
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
/// note/entry (and optional 0-based Markdown line index).
@immutable
class TaskSourceJumpResult {
  const TaskSourceJumpResult({
    required this.success,
    this.file,
    this.legacyEntryId,
    this.lineIndex,
    this.errorMessage,
  });

  final bool success;

  /// Resolved format 2 file record when jumping to a file-native task source.
  final VaultFileRecord? file;

  /// Resolved legacy format 1 entry ID when jumping to a format 1 task source.
  final String? legacyEntryId;

  /// Optional 0-based Markdown line index for line-level editor jump.
  final int? lineIndex;

  /// Honest Chinese error description when [success] is `false`.
  final String? errorMessage;
}

/// Active storage format of the currently attached data folder.
enum VaultStorageFormat { unknown, format2FileNative, legacyFormat1 }

/// Primary navigation destinations in BLINK's Feishu-style adaptive shell.
///
/// Desktop left rail order (`docs/ui.md` §4.5):
/// `explorer` (`文件`, first & desktop home) → `memos` (`小记`) → `notes` (`笔记`)
/// → `tasks` (`待办`) → `files` (`媒体`, legacy format 1 `附件`) → `settings` (`设置`).
enum BlinkNavDestination { explorer, memos, notes, tasks, files, settings }

/// Independent categories inside the Settings module.
enum SettingsCategory { general, filesAndFolders, storage, sync, about }

/// Sidebar filter modes for Quick Memos (`小记`).
enum MemoFilterKind { all, today, privateOnly, tag, trash }

/// Sidebar filter modes for Long-Form Notes (`笔记`).
enum NoteFilterKind { all, privateOnly, tag, trash }

/// Coordinates active [VaultManager], navigation, split memo/note browsing,
/// editor mode, sidebar layout state, attachment/trash operations, theme
/// surface preference, sync orchestration, and shutdown flushing (`INV-02`).
class BlinkWorkspaceController extends ChangeNotifier {
  BlinkWorkspaceController({
    required this.lifecycle,
    BlinkFilePicker? filePicker,
    OsShellLauncher? shellLauncher,
    FileOpenerRegistry? openerRegistry,
    VaultManager? initialVault,
    FileVault? initialFileVault,
    BlinkSyncController? syncController,
    BlinkSecretStore? secretStore,
    LanDiscovery? lanDiscovery,
    CrossVaultTaskService? globalTaskService,
    BlinkNavDestination? initialDestination,
    SettingsCategory initialSettingsCategory = SettingsCategory.general,
    NoteEditorMode? initialNoteEditorMode,
    this.enableMirrorExporter = true,
    bool? preferLegacyFormat1ForNewVault,
    bool? isMobilePlatformOverride,
    bool? runInactiveTasksInIsolate,
  }) : assert(
         initialVault == null || initialFileVault == null,
         'Pass at most one of initialVault (format 1) or initialFileVault (format 2).',
       ),
       filePicker = filePicker ?? createDefaultBlinkFilePicker(),
       shellLauncher =
           shellLauncher ??
           createDefaultOsShellLauncher(quietOverride: lifecycle.isQuiet),
       openerRegistry = openerRegistry ?? _createPlaceholderOpenerRegistry(),
       _usesPlaceholderOpenerRegistry = openerRegistry == null,
       _vault = initialVault,
       _fileVault = initialFileVault,
       _hasExplicitInitialDestination = initialDestination != null,
       _destination =
           initialDestination ??
           (initialFileVault != null
               ? BlinkNavDestination.explorer
               : BlinkNavDestination.memos),
       _selectedSettingsCategory = initialSettingsCategory,
       _lastSyncedDefaultEditorMode = lifecycle.settings.defaultNoteEditorMode,
       _noteEditorMode =
           initialNoteEditorMode ?? lifecycle.settings.defaultNoteEditorMode,
       _preferLegacyFormat1ForNewVault =
           preferLegacyFormat1ForNewVault ?? (initialVault != null),
       _isMobilePlatform =
           isMobilePlatformOverride ?? (Platform.isAndroid || Platform.isIOS),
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
      activeLegacyVaultProvider: () => _vault,
      flushDrafts: flushPendingDrafts,
      reloadOpenTabIfOpen: (fileId, {String? notice}) =>
          _fileWorkspace.reloadOpenTabFromDiskIfOpen(fileId, notice: notice),
      onActiveVaultMutated: () async {
        if (_fileVault != null && _fileVault!.isOpen) {
          await _fileWorkspace.refreshAll();
        } else if (_vault != null && _vault!.isOpen) {
          await refreshAll();
        }
      },
      onBanner: (message, {bool isError = false}) =>
          showBanner(message, isError: isError),
      taskService: globalTaskService,
      runInactiveInIsolate: runInactiveTasksInIsolate ?? !lifecycle.isQuiet,
    );
  }

  static FileOpenerRegistry _createPlaceholderOpenerRegistry() =>
      FileOpenerRegistry.standard(
        markdownBuilder: (_, _) => const SizedBox.shrink(),
        imageBuilder: (_, _) => const SizedBox.shrink(),
        fileInfoBuilder: (_, _) => const SizedBox.shrink(),
      );

  /// Entry kinds surfaced in the Quick Memo (`小记`) chat-capsule stream.
  static const List<EntryKind> memoEntryKinds = <EntryKind>[
    EntryKind.blink,
    EntryKind.voiceNote,
    EntryKind.photoNote,
  ];

  /// Entry kinds surfaced in the Long-Form Note (`笔记`) document view.
  static const List<EntryKind> noteEntryKinds = <EntryKind>[EntryKind.diary];

  static bool isNoteKind(EntryKind kind) => kind == EntryKind.diary;
  static bool isMemoKind(EntryKind kind) => !isNoteKind(kind);

  static const BfmEngine _bfm = BfmEngine();
  static const int _queryLimit = 500;
  static const int _metadataScanLimit = 5000;

  final DesktopLifecycleController lifecycle;
  final BlinkFilePicker filePicker;
  final OsShellLauncher shellLauncher;
  final FileOpenerRegistry openerRegistry;
  bool _usesPlaceholderOpenerRegistry;
  final bool enableMirrorExporter;
  final bool _preferLegacyFormat1ForNewVault;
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

  VaultManager? _vault;
  FileVault? _fileVault;
  bool _ownsFileVault = false;
  BlinkNavDestination _destination;
  SettingsCategory _selectedSettingsCategory;
  NoteEditorMode _lastSyncedDefaultEditorMode;
  NoteEditorMode _noteEditorMode;
  bool _sidebarCollapsed = false;

  MemoFilterKind _selectedMemoFilter = MemoFilterKind.all;
  String? _selectedMemoTag;
  String? _selectedMemoId;

  NoteFilterKind _selectedNoteFilter = NoteFilterKind.all;
  String? _selectedNoteTag;
  String? _selectedNoteId;
  final List<String> _openNoteTabIds = <String>[];
  String? _lastActiveNoteTabId;
  bool _userClosedAllNoteTabs = false;
  String? _pendingMobileNoteOpenId;

  String? _selectedEntryId;
  bool _splitPreviewEnabled = false;
  bool _searchModalOpen = false;
  bool _isLoading = false;
  bool _isDisposed = false;
  bool _ownsVault = false;
  bool _metadataRefreshInFlight = false;
  bool _metadataRefreshQueued = false;
  int _metadataEpoch = 0;
  bool _vaultSwitchInFlight = false;
  int _vaultSwitchEpoch = 0;
  List<DerivedFileTask>? _lastObservedFileTasks;
  int _lastObservedRulesRevision = 0;

  VaultStats? _stats;
  MirrorStatus? _mirrorStatus;
  List<RawEntry> _memoEntries = const <RawEntry>[];
  List<RawEntry> _noteEntries = const <RawEntry>[];
  Map<String, RawEntry> _entriesById = const <String, RawEntry>{};

  int _totalMemoCount = 0;
  int _todayMemoCount = 0;
  int _privateMemoCount = 0;
  int _trashMemoCount = 0;
  Map<String, int> _memoTagCounts = const <String, int>{};

  int _totalNoteCount = 0;
  int _privateNoteCount = 0;
  int _trashNoteCount = 0;
  Map<String, int> _noteTagCounts = const <String, int>{};

  Map<String, int> _tagCounts = const <String, int>{};
  List<MediaBlob> _blobs = const <MediaBlob>[];
  Map<String, List<RawEntry>> _blobReferrers = const <String, List<RawEntry>>{};

  BlinkErrorCode? _vaultErrorCode;
  String? _vaultErrorMessage;
  String? _bannerMessage;
  bool _bannerIsError = false;

  final Set<Future<void> Function()> _draftFlushHooks =
      <Future<void> Function()>{};
  Future<void> Function()? _legacyDraftFlushHook;
  StreamSubscription<VaultStats>? _statsSub;
  StreamSubscription<MirrorStatus>? _mirrorSub;
  StreamSubscription<List<RawEntry>>? _memoEntriesSub;
  StreamSubscription<List<RawEntry>>? _noteEntriesSub;
  StreamSubscription<List<RawTask>>? _legacyTasksSub;
  StreamSubscription<DerivationReport>? _fileVaultDerivationSub;
  StreamSubscription<ScanReport>? _fileVaultReconcileSub;
  StreamSubscription<VaultRulesConfig>? _fileVaultRulesSub;

  VaultManager? get vault => _vault;
  FileVault? get fileVault => _fileVault;

  /// Active vault format (`format2FileNative` or `legacyFormat1`).
  VaultStorageFormat get storageFormat {
    if (_fileVault != null && _fileVault!.isOpen) {
      return VaultStorageFormat.format2FileNative;
    }
    if (_vault != null && _vault!.isOpen) {
      return VaultStorageFormat.legacyFormat1;
    }
    return VaultStorageFormat.unknown;
  }

  /// `true` when operating on a format 2 file-native vault (`DEC-037`).
  bool get isFileNativeMode =>
      storageFormat == VaultStorageFormat.format2FileNative;

  /// `true` when operating on an existing format 1 database vault (exposed for
  /// `#71` migration page handoff while keeping format 1 usable).
  bool get isLegacyFormat1 => storageFormat == VaultStorageFormat.legacyFormat1;

  /// Whether the active data folder can be upgraded to format 2 by `#71`.
  bool get requiresMigration => isLegacyFormat1;

  bool get hasOpenVault =>
      (_fileVault != null && _fileVault!.isOpen) ||
      (_vault != null && _vault!.isOpen);
  bool get isCriticalOperationRunning =>
      _vault?.isCriticalOperationRunning ?? false;
  BlinkNavDestination get destination => _destination;
  SettingsCategory get selectedSettingsCategory => _selectedSettingsCategory;
  NoteEditorMode get noteEditorMode => _noteEditorMode;
  NoteEditorMode get defaultNoteEditorMode =>
      lifecycle.settings.defaultNoteEditorMode;
  bool get sidebarCollapsed => _sidebarCollapsed;

  MemoFilterKind get selectedMemoFilter => _selectedMemoFilter;
  String? get selectedMemoTag => _selectedMemoTag;
  String? get selectedMemoId => _selectedMemoId;
  List<RawEntry> get memoEntries => _memoEntries;
  int get totalMemoCount => _totalMemoCount;
  int get todayMemoCount => _todayMemoCount;
  int get privateMemoCount => _privateMemoCount;
  int get trashMemoCount => _trashMemoCount;
  Map<String, int> get memoTagCounts => _memoTagCounts;

  RawEntry? get selectedMemo {
    final id = _selectedMemoId;
    if (id == null) {
      return null;
    }
    for (final entry in _memoEntries) {
      if (entry.id == id) {
        return entry;
      }
    }
    final cached = _entriesById[id];
    if (cached != null && isMemoKind(cached.entryKind)) {
      return cached;
    }
    return null;
  }

  NoteFilterKind get selectedNoteFilter => _selectedNoteFilter;
  String? get selectedNoteTag => _selectedNoteTag;
  String? get selectedNoteId => _selectedNoteId;
  List<String> get openNoteTabIds => List<String>.unmodifiable(_openNoteTabIds);
  List<RawEntry> get openNoteTabs {
    final resolved = <RawEntry>[];
    for (final id in _openNoteTabIds) {
      final entry = _resolveNoteEntryById(id);
      if (entry != null) {
        resolved.add(entry);
      }
    }
    return List<RawEntry>.unmodifiable(resolved);
  }

  String? get pendingMobileNoteOpenId => _pendingMobileNoteOpenId;
  List<RawEntry> get noteEntries => _noteEntries;

  RawEntry? _resolveNoteEntryById(String id) {
    for (final entry in _noteEntries) {
      if (entry.id == id) {
        return entry;
      }
    }
    final cached = _entriesById[id];
    if (cached != null && isNoteKind(cached.entryKind)) {
      return cached;
    }
    return null;
  }

  /// Consumes and clears the note ID queued for automatic full-screen editor
  /// navigation on mobile (`<600px`) after cross-module jumps (`promoteMemoToNote`,
  /// `openEntryById`, `createNote`).
  String? consumePendingMobileNoteOpenId() {
    final id = _pendingMobileNoteOpenId;
    _pendingMobileNoteOpenId = null;
    return id;
  }

  /// Clears any pending mobile auto-open request (for example when the user
  /// explicitly taps the mobile Notes bottom navigation tab).
  void clearPendingMobileNoteOpen() {
    _pendingMobileNoteOpenId = null;
  }

  int get totalNoteCount => _totalNoteCount;
  int get privateNoteCount => _privateNoteCount;
  int get trashNoteCount => _trashNoteCount;
  Map<String, int> get noteTagCounts => _noteTagCounts;

  RawEntry? get selectedNote {
    final id = _selectedNoteId;
    if (id == null) {
      return null;
    }
    return _resolveNoteEntryById(id);
  }

  String? get selectedEntryId => _selectedEntryId;
  bool get splitPreviewEnabled => _splitPreviewEnabled;
  bool get searchModalOpen => _searchModalOpen;
  bool get isLoading => _isLoading;

  VaultStats? get stats => _stats;
  MirrorStatus? get mirrorStatus => _mirrorStatus;
  List<RawEntry> get entries =>
      _destination == BlinkNavDestination.notes ? _noteEntries : _memoEntries;
  Map<String, int> get tagCounts => _tagCounts;
  List<MediaBlob> get blobs => _blobs;
  Map<String, List<RawEntry>> get blobReferrers => _blobReferrers;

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
  /// legacy `customVaultPath` > `defaultVaultDir`.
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
    final currentLegacy = _vault;
    if (currentLegacy != null && currentLegacy.isOpen) {
      return currentLegacy.config.vaultDir.path;
    }
    return null;
  }

  String? get _currentOpenVaultId {
    final currentFv = _fileVault;
    if (currentFv != null && currentFv.isOpen) {
      return currentFv.meta.vaultId;
    }
    final currentLegacy = _vault;
    if (currentLegacy != null && currentLegacy.isOpen) {
      return currentLegacy.metadata.vaultId;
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
    // registry (for example under `BLINK_VAULT_DIR` override, deferred Android
    // migration recovery, or pre-injected test vaults).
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
  /// `dispose()` so disposed editors never overwrite newer raw entries
  /// (`INV-01`).
  void addDraftFlushHook(Future<void> Function() hook) {
    _draftFlushHooks.add(hook);
  }

  /// Removes a draft-flush callback previously added via [addDraftFlushHook].
  void removeDraftFlushHook(Future<void> Function() hook) {
    _draftFlushHooks.remove(hook);
    if (identical(_legacyDraftFlushHook, hook)) {
      _legacyDraftFlushHook = null;
    }
  }

  /// Registers or clears the single-slot legacy draft flush hook without
  /// clobbering hooks added via [addDraftFlushHook].
  void registerDraftFlushHook(Future<void> Function()? hook) {
    if (_legacyDraftFlushHook != null) {
      _draftFlushHooks.remove(_legacyDraftFlushHook);
    }
    _legacyDraftFlushHook = hook;
    if (hook != null) {
      _draftFlushHooks.add(hook);
    }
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

  /// Opens the configured vault (if one was not pre-injected), seeds/syncs the
  /// multi-vault registry in `desktop.json` (respecting
  /// `paths.deferAppLocalWritesUntilMigrationRecovery`), subscribes to reactive
  /// streams, refreshes global tasks, and hooks clean shutdown flush into
  /// [lifecycle].
  ///
  /// Dual-format behavior (`DEC-037`):
  /// - Fresh folder (no `vault.json`) or format 2 folder → opens/creates
  ///   [FileVault] and defaults desktop startup to [BlinkNavDestination.explorer].
  /// - Existing format 1 folder → opens [VaultManager] read/write as before and
  ///   exposes [requiresMigration] == `true` for `#71` migration page handoff.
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
    if (_vault != null) {
      _ownsVault = false;
      _syncOpenedVaultIdentityIntoRegistry(
        _vault!.config.vaultDir.path,
        _vault!.metadata.vaultId,
      );
      await _attachVault(_vault!);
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
          if (_preferLegacyFormat1ForNewVault) {
            final opened = await VaultManager.open(
              VaultConfig(
                vaultDir: targetDir,
                expectedChannel: expectedChannel,
                enableMirrorExporter: enableMirrorExporter,
              ),
            );
            _ownsVault = true;
            _vaultErrorCode = null;
            _vaultErrorMessage = null;
            _syncOpenedVaultIdentityIntoRegistry(
              opened.config.vaultDir.path,
              opened.metadata.vaultId,
            );
            await _attachVault(opened);
          } else {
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
          }
        case VaultJsonKind.format1:
          final opened = await VaultManager.open(
            VaultConfig(
              vaultDir: targetDir,
              expectedChannel: expectedChannel,
              enableMirrorExporter: enableMirrorExporter,
            ),
          );
          _ownsVault = true;
          _vaultErrorCode = null;
          _vaultErrorMessage = null;
          _syncOpenedVaultIdentityIntoRegistry(
            opened.config.vaultDir.path,
            opened.metadata.vaultId,
          );
          await _attachVault(opened);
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
    if (lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
      return;
    }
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
        vaultId: defaultProbe.channel == expectedChannel
            ? defaultProbe.vaultId
            : null,
        createdAtUtc: nowUtc,
      );
      final seeded = <RegisteredVaultEntry>[defaultEntry];
      var activeId = defaultEntry.id;
      var defaultId = defaultEntry.id;

      final legacyCustom = settings.customVaultPath?.trim();
      if (legacyCustom != null &&
          legacyCustom.isNotEmpty &&
          !lifecycle.paths.isSameCanonicalPath(legacyCustom, defaultPath) &&
          !lifecycle.paths.isForbiddenTargetPath(legacyCustom) &&
          !lifecycle.paths.pathsOverlap(legacyCustom, defaultPath)) {
        final customProbe = FileVaultMetaStore.probeSync(
          File(pathJoin(legacyCustom, FileVaultLayout.vaultJsonFileName)),
        );
        final customEntry = RegisteredVaultEntry(
          id: generateUuidV7(),
          path: legacyCustom,
          displayName: _defaultDisplayNameForPath(legacyCustom),
          vaultId: customProbe.channel == expectedChannel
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
    if (lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
      return;
    }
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
    _vault = null;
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

  Future<void> _attachVault(VaultManager vault) async {
    await _cancelSubscriptions();
    await _fileWorkspace.attachVault(null);
    _lastObservedFileTasks = null;
    _fileVault = null;
    _vault = vault;
    if (_isMobilePlatform && _destination == BlinkNavDestination.explorer) {
      _destination = BlinkNavDestination.notes;
    }
    _mirrorStatus = vault.mirror.currentStatus;
    _statsSub = vault.watchStats().listen((nextStats) {
      _stats = nextStats;
      _safeNotify();
    }, onError: (_) {});
    _mirrorSub = vault.mirror.watchStatus().listen((nextStatus) {
      _mirrorStatus = nextStatus;
      _safeNotify();
    }, onError: (_) {});
    _legacyTasksSub = vault.raw.watchTasks(const TaskQuery()).listen((_) {
      if (!_vaultSwitchInFlight) {
        _globalTasks.scheduleRefresh();
      }
    }, onError: (_) {});
    _resubscribeMemoEntries();
    _resubscribeNoteEntries();
    await refreshAll();
    await _syncController.attachVault(
      vault,
      vaultDisplayName: activeVaultDisplayName,
    );
  }

  void _resubscribeMemoEntries() {
    _memoEntriesSub?.cancel();
    _memoEntriesSub = null;
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return;
    }
    _memoEntriesSub = activeVault.raw
        .watchEntries(_buildMemoEntryQuery())
        .listen((list) {
          _memoEntries = List<RawEntry>.unmodifiable(list);
          _safeNotify();
          _scheduleMetadataRefresh();
        }, onError: (_) {});
  }

  void _resubscribeNoteEntries() {
    _noteEntriesSub?.cancel();
    _noteEntriesSub = null;
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return;
    }
    final isTrash = _selectedNoteFilter == NoteFilterKind.trash;
    _noteEntriesSub = activeVault.raw
        .watchEntries(_buildNoteEntryQuery())
        .listen((list) {
          _noteEntries = _sortNoteEntries(list, isTrash: isTrash);
          _safeNotify();
          _scheduleMetadataRefresh();
        }, onError: (_) {});
  }

  static DateTime _localTodayStartUtc() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day).toUtc();
  }

  static DateTime _localTodayEndUtc() {
    final now = DateTime.now();
    return DateTime(
      now.year,
      now.month,
      now.day + 1,
    ).toUtc().subtract(const Duration(microseconds: 1));
  }

  static bool _isCreatedTodayLocal(RawEntry entry) {
    final localCreated = entry.createdAtUtc.toLocal();
    final now = DateTime.now();
    return localCreated.year == now.year &&
        localCreated.month == now.month &&
        localCreated.day == now.day;
  }

  static List<RawEntry> _sortNoteEntries(
    List<RawEntry> raw, {
    required bool isTrash,
  }) {
    if (isTrash) {
      return List<RawEntry>.unmodifiable(raw);
    }
    final sorted = List<RawEntry>.of(raw)
      ..sort((a, b) {
        final cmp = b.updatedAtUtc.compareTo(a.updatedAtUtc);
        if (cmp != 0) {
          return cmp;
        }
        return b.id.compareTo(a.id);
      });
    return List<RawEntry>.unmodifiable(sorted);
  }

  EntryQuery _buildMemoEntryQuery() {
    switch (_selectedMemoFilter) {
      case MemoFilterKind.all:
        return const EntryQuery(kinds: memoEntryKinds, limit: _queryLimit);
      case MemoFilterKind.today:
        return EntryQuery(
          kinds: memoEntryKinds,
          dateFromUtc: _localTodayStartUtc(),
          dateToUtc: _localTodayEndUtc(),
          limit: _queryLimit,
        );
      case MemoFilterKind.privateOnly:
        return const EntryQuery(
          kinds: memoEntryKinds,
          privacyFilter: PrivacyLevel.private,
          limit: _queryLimit,
        );
      case MemoFilterKind.tag:
        return EntryQuery(
          kinds: memoEntryKinds,
          tag: _selectedMemoTag,
          limit: _queryLimit,
        );
      case MemoFilterKind.trash:
        return const EntryQuery(
          kinds: memoEntryKinds,
          onlyDeleted: true,
          limit: _queryLimit,
        );
    }
  }

  EntryQuery _buildNoteEntryQuery() {
    switch (_selectedNoteFilter) {
      case NoteFilterKind.all:
        return const EntryQuery(kinds: noteEntryKinds, limit: _queryLimit);
      case NoteFilterKind.privateOnly:
        return const EntryQuery(
          kinds: noteEntryKinds,
          privacyFilter: PrivacyLevel.private,
          limit: _queryLimit,
        );
      case NoteFilterKind.tag:
        return EntryQuery(
          kinds: noteEntryKinds,
          tag: _selectedNoteTag,
          limit: _queryLimit,
        );
      case NoteFilterKind.trash:
        return const EntryQuery(
          kinds: noteEntryKinds,
          onlyDeleted: true,
          limit: _queryLimit,
        );
    }
  }

  void _scheduleMetadataRefresh() {
    if (_metadataRefreshInFlight) {
      _metadataRefreshQueued = true;
      return;
    }
    unawaited(_refreshMetadataLists());
  }

  Future<void> refreshAll() async {
    if (_fileVault != null && _fileVault!.isOpen) {
      await _fileWorkspace.refreshAll();
      _safeNotify();
      return;
    }
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return;
    }
    final epoch = _metadataEpoch;
    try {
      final isNoteTrash = _selectedNoteFilter == NoteFilterKind.trash;
      final results = await Future.wait<Object>(<Future<Object>>[
        activeVault.getStats(),
        activeVault.raw.listEntries(_buildMemoEntryQuery()),
        activeVault.raw.listEntries(_buildNoteEntryQuery()),
        activeVault.blobs.listBlobs(limit: _queryLimit),
        activeVault.raw.listEntries(
          const EntryQuery(includeDeleted: true, limit: _metadataScanLimit),
        ),
      ]);
      if (_isDisposed || !identical(_vault, activeVault)) {
        return;
      }
      _stats = results[0] as VaultStats;
      _memoEntries = List<RawEntry>.unmodifiable(results[1] as List<RawEntry>);
      _noteEntries = _sortNoteEntries(
        results[2] as List<RawEntry>,
        isTrash: isNoteTrash,
      );
      _blobs = List<MediaBlob>.unmodifiable(results[3] as List<MediaBlob>);
      if (epoch == _metadataEpoch) {
        _applyMetadataSnapshot(results[4] as List<RawEntry>);
      } else {
        _scheduleMetadataRefresh();
      }
      _mirrorStatus = activeVault.mirror.currentStatus;
      _safeNotify();
    } catch (_) {}
  }

  Future<void> _refreshMetadataLists() async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return;
    }
    _metadataRefreshInFlight = true;
    try {
      do {
        _metadataRefreshQueued = false;
        final currentVault = _vault;
        if (currentVault == null || !currentVault.isOpen || _isDisposed) {
          break;
        }
        final epoch = _metadataEpoch;
        final results = await Future.wait<Object>(<Future<Object>>[
          currentVault.blobs.listBlobs(limit: _queryLimit),
          currentVault.raw.listEntries(
            const EntryQuery(includeDeleted: true, limit: _metadataScanLimit),
          ),
        ]);
        if (_isDisposed || !identical(_vault, currentVault)) {
          break;
        }
        if (epoch != _metadataEpoch) {
          _metadataRefreshQueued = true;
          continue;
        }
        _blobs = List<MediaBlob>.unmodifiable(results[0] as List<MediaBlob>);
        _applyMetadataSnapshot(results[1] as List<RawEntry>);
        _safeNotify();
      } while (_metadataRefreshQueued && !_isDisposed);
    } catch (_) {
    } finally {
      _metadataRefreshInFlight = false;
    }
  }

  void _applyMetadataSnapshot(List<RawEntry> allEntries) {
    final byId = <String, RawEntry>{};
    final memoTags = <String, int>{};
    final noteTags = <String, int>{};
    final allTags = <String, int>{};
    final referrers = <String, List<RawEntry>>{};

    var totalMemos = 0;
    var todayMemos = 0;
    var privateMemos = 0;
    var trashMemos = 0;

    var totalNotes = 0;
    var privateNotes = 0;
    var trashNotes = 0;

    final activeNotes = <RawEntry>[];
    for (final entry in allEntries) {
      byId[entry.id] = entry;
      if (entry.audioBlobSha256 != null && entry.audioBlobSha256!.isNotEmpty) {
        referrers
            .putIfAbsent(entry.audioBlobSha256!, () => <RawEntry>[])
            .add(entry);
      }
      for (final sha in entry.imageBlobSha256s) {
        referrers.putIfAbsent(sha, () => <RawEntry>[]).add(entry);
      }

      final isNote = isNoteKind(entry.entryKind);
      if (entry.isDeleted) {
        if (isNote) {
          trashNotes++;
        } else {
          trashMemos++;
        }
        continue;
      }

      if (isNote) {
        totalNotes++;
        activeNotes.add(entry);
        if (entry.isPrivate) {
          privateNotes++;
        }
      } else {
        totalMemos++;
        if (_isCreatedTodayLocal(entry)) {
          todayMemos++;
        }
        if (entry.isPrivate) {
          privateMemos++;
        }
      }

      final parsed = _bfm.parse(entry.bodyMd);
      for (final tag in parsed.tags) {
        allTags[tag] = (allTags[tag] ?? 0) + 1;
        if (isNote) {
          noteTags[tag] = (noteTags[tag] ?? 0) + 1;
        } else {
          memoTags[tag] = (memoTags[tag] ?? 0) + 1;
        }
      }
    }

    _entriesById = byId;
    _totalMemoCount = totalMemos;
    _todayMemoCount = todayMemos;
    _privateMemoCount = privateMemos;
    _trashMemoCount = trashMemos;
    _memoTagCounts = Map<String, int>.unmodifiable(memoTags);

    _totalNoteCount = totalNotes;
    _privateNoteCount = privateNotes;
    _trashNoteCount = trashNotes;
    _noteTagCounts = Map<String, int>.unmodifiable(noteTags);

    _tagCounts = Map<String, int>.unmodifiable(allTags);
    _blobReferrers = referrers;

    _reconcileNoteTabs(byId: byId, activeNotes: activeNotes);
  }

  void _reconcileNoteTabs({
    required Map<String, RawEntry> byId,
    required List<RawEntry> activeNotes,
  }) {
    final staleTabIds = <String>{};
    for (final id in _openNoteTabIds) {
      final found = byId[id];
      if (found == null || !isNoteKind(found.entryKind) || found.isDeleted) {
        staleTabIds.add(id);
      }
    }
    if (staleTabIds.isNotEmpty) {
      _removeNoteTabsForDeleted(staleTabIds);
    }

    if (_openNoteTabIds.isEmpty &&
        !_userClosedAllNoteTabs &&
        activeNotes.isNotEmpty) {
      RawEntry? initial;
      if (_selectedNoteId != null) {
        final current = byId[_selectedNoteId!];
        if (current != null &&
            isNoteKind(current.entryKind) &&
            !current.isDeleted) {
          initial = current;
        }
      }
      if (initial == null && _selectedNoteFilter != NoteFilterKind.trash) {
        activeNotes.sort((a, b) {
          final cmp = b.updatedAtUtc.compareTo(a.updatedAtUtc);
          return cmp != 0 ? cmp : b.id.compareTo(a.id);
        });
        initial = activeNotes.first;
      }
      if (initial != null) {
        _openNoteTabIds.add(initial.id);
        _lastActiveNoteTabId = initial.id;
        if (_selectedNoteId == null &&
            _selectedNoteFilter != NoteFilterKind.trash) {
          _selectedNoteId = initial.id;
        }
      }
    }
  }

  void _removeNoteTabsForDeleted(Set<String> removedIds) {
    if (removedIds.isEmpty) {
      return;
    }
    final hadOpenTabs = _openNoteTabIds.isNotEmpty;
    int? closedActiveIndex;
    for (var i = 0; i < _openNoteTabIds.length; i++) {
      if (removedIds.contains(_openNoteTabIds[i]) &&
          _openNoteTabIds[i] == _selectedNoteId) {
        closedActiveIndex = i;
        break;
      }
    }
    _openNoteTabIds.removeWhere(removedIds.contains);
    if (hadOpenTabs && _openNoteTabIds.isEmpty) {
      _userClosedAllNoteTabs = true;
    }
    if (_lastActiveNoteTabId != null &&
        removedIds.contains(_lastActiveNoteTabId)) {
      _lastActiveNoteTabId = _openNoteTabIds.isNotEmpty
          ? _openNoteTabIds.first
          : null;
    }
    if (_selectedNoteId != null && removedIds.contains(_selectedNoteId)) {
      if (_openNoteTabIds.isNotEmpty) {
        final idx = (closedActiveIndex ?? 0).clamp(
          0,
          _openNoteTabIds.length - 1,
        );
        final nextId = _openNoteTabIds[idx];
        _selectedNoteId = nextId;
        _selectedEntryId = nextId;
        _lastActiveNoteTabId = nextId;
      } else {
        _selectedNoteId = null;
        if (_selectedEntryId != null && removedIds.contains(_selectedEntryId)) {
          _selectedEntryId = null;
        }
      }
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
    if (!isFileNativeMode) {
      return;
    }
    _destination = BlinkNavDestination.explorer;
    _sidebarCollapsed = false;
    _fileWorkspace.explorer.revealPath(osRelPath);
    _safeNotify();
  }

  /// Opens the current effective data folder in the OS file manager.
  Future<void> openVaultDirectoryInSystemExplorer() async {
    if (isFileNativeMode) {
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
    _selectedMemoFilter = filter;
    _selectedMemoTag = filter == MemoFilterKind.tag ? tag : null;
    if (filter == MemoFilterKind.trash) {
      _selectedMemoId = null;
    }
    _resubscribeMemoEntries();
    _safeNotify();
    unawaited(refreshAll());
  }

  void selectMemo(String? entryId) {
    if (_selectedMemoId == entryId && _selectedEntryId == entryId) {
      return;
    }
    _selectedMemoId = entryId;
    _selectedEntryId = entryId;
    _safeNotify();
  }

  void selectNoteFilter(NoteFilterKind filter, {String? tag}) {
    _selectedNoteFilter = filter;
    _selectedNoteTag = filter == NoteFilterKind.tag ? tag : null;
    if (filter == NoteFilterKind.trash) {
      _selectedNoteId = null;
    } else if (_selectedNoteId == null || selectedNote?.isDeleted == true) {
      if (_openNoteTabIds.isNotEmpty) {
        final restoredId =
            (_lastActiveNoteTabId != null &&
                _openNoteTabIds.contains(_lastActiveNoteTabId))
            ? _lastActiveNoteTabId!
            : _openNoteTabIds.first;
        _selectedNoteId = restoredId;
        _selectedEntryId = restoredId;
      } else if (selectedNote?.isDeleted == true) {
        _selectedNoteId = null;
      }
    }
    _resubscribeNoteEntries();
    _safeNotify();
    unawaited(refreshAll());
  }

  /// Opens [noteId] in the desktop multi-tab bar without duplicating an
  /// already-open tab, optionally activating it immediately.
  void openNoteTab(String noteId, {bool activate = true}) {
    final entry = _resolveNoteEntryById(noteId);
    if (entry != null && entry.isDeleted) {
      if (activate) {
        selectNote(noteId);
      }
      return;
    }
    var changed = false;
    if (_userClosedAllNoteTabs) {
      _userClosedAllNoteTabs = false;
      changed = true;
    }
    if (!_openNoteTabIds.contains(noteId)) {
      _openNoteTabIds.add(noteId);
      changed = true;
    }
    if (activate) {
      if (_selectedNoteId != noteId ||
          _selectedEntryId != noteId ||
          _lastActiveNoteTabId != noteId) {
        _selectedNoteId = noteId;
        _selectedEntryId = noteId;
        _lastActiveNoteTabId = noteId;
        changed = true;
      }
    }
    if (changed) {
      _safeNotify();
    }
  }

  /// Closes [noteId] from the multi-tab bar, activating the adjacent neighbor
  /// tab (or clearing selection if the last tab was closed).
  void closeNoteTab(String noteId) {
    final index = _openNoteTabIds.indexOf(noteId);
    if (index < 0) {
      return;
    }
    _openNoteTabIds.removeAt(index);
    if (_openNoteTabIds.isEmpty) {
      _userClosedAllNoteTabs = true;
      _lastActiveNoteTabId = null;
      if (_selectedNoteId == noteId) {
        _selectedNoteId = null;
        if (_selectedEntryId == noteId) {
          _selectedEntryId = null;
        }
      }
    } else if (_selectedNoteId == noteId) {
      final nextIndex = index < _openNoteTabIds.length
          ? index
          : _openNoteTabIds.length - 1;
      final nextId = _openNoteTabIds[nextIndex];
      _selectedNoteId = nextId;
      _selectedEntryId = nextId;
      _lastActiveNoteTabId = nextId;
    } else if (_lastActiveNoteTabId == noteId) {
      final fallbackIndex = index < _openNoteTabIds.length
          ? index
          : _openNoteTabIds.length - 1;
      _lastActiveNoteTabId = _openNoteTabIds[fallbackIndex];
    }
    _safeNotify();
  }

  /// Keeps only [keepNoteId] open in the multi-tab bar and activates it.
  void closeOtherNoteTabs(String keepNoteId) {
    if (!_openNoteTabIds.contains(keepNoteId)) {
      return;
    }
    final changed =
        _openNoteTabIds.length != 1 ||
        _selectedNoteId != keepNoteId ||
        _selectedEntryId != keepNoteId;
    _openNoteTabIds
      ..clear()
      ..add(keepNoteId);
    _userClosedAllNoteTabs = false;
    _selectedNoteId = keepNoteId;
    _selectedEntryId = keepNoteId;
    _lastActiveNoteTabId = keepNoteId;
    if (changed) {
      _safeNotify();
    }
  }

  /// Closes every tab to the right of [noteId]; activates [noteId] if the
  /// previously active tab was among those closed.
  void closeNoteTabsToRight(String noteId) {
    final index = _openNoteTabIds.indexOf(noteId);
    if (index < 0 || index >= _openNoteTabIds.length - 1) {
      return;
    }
    final removed = _openNoteTabIds.sublist(index + 1).toSet();
    _openNoteTabIds.removeRange(index + 1, _openNoteTabIds.length);
    if (_selectedNoteId != null && removed.contains(_selectedNoteId)) {
      _selectedNoteId = noteId;
      _selectedEntryId = noteId;
      _lastActiveNoteTabId = noteId;
    } else if (_lastActiveNoteTabId != null &&
        removed.contains(_lastActiveNoteTabId)) {
      _lastActiveNoteTabId = noteId;
    }
    _safeNotify();
  }

  /// Cycles the active note tab forward (or backward when [reverse] is true),
  /// wrapping around cleanly. No-op when fewer than two tabs are open.
  void cycleNoteTab({bool reverse = false}) {
    if (_openNoteTabIds.length <= 1) {
      return;
    }
    final currentIdx = _selectedNoteId == null
        ? -1
        : _openNoteTabIds.indexOf(_selectedNoteId!);
    final int nextIdx;
    if (currentIdx < 0) {
      nextIdx = reverse ? _openNoteTabIds.length - 1 : 0;
    } else if (reverse) {
      nextIdx =
          (currentIdx - 1 + _openNoteTabIds.length) % _openNoteTabIds.length;
    } else {
      nextIdx = (currentIdx + 1) % _openNoteTabIds.length;
    }
    final nextId = _openNoteTabIds[nextIdx];
    _selectedNoteId = nextId;
    _selectedEntryId = nextId;
    _lastActiveNoteTabId = nextId;
    _safeNotify();
  }

  void selectNote(String? id) {
    if (id != null) {
      final entry = _resolveNoteEntryById(id);
      final isTrashed =
          entry?.isDeleted == true ||
          _selectedNoteFilter == NoteFilterKind.trash;
      if (!isTrashed) {
        openNoteTab(id, activate: true);
        return;
      }
    }
    if (_selectedNoteId == id && _selectedEntryId == id) {
      return;
    }
    _selectedNoteId = id;
    _selectedEntryId = id;
    _safeNotify();
  }

  void selectEntry(String? entryId) {
    if (_selectedEntryId == entryId) {
      return;
    }
    _selectedEntryId = entryId;
    if (entryId == null) {
      if (_destination == BlinkNavDestination.notes) {
        _selectedNoteId = null;
      } else if (_destination == BlinkNavDestination.memos) {
        _selectedMemoId = null;
      }
    } else {
      final cached = _entriesById[entryId];
      if (cached != null) {
        if (isNoteKind(cached.entryKind)) {
          _selectedNoteId = entryId;
          if (!cached.isDeleted) {
            _userClosedAllNoteTabs = false;
            if (!_openNoteTabIds.contains(entryId)) {
              _openNoteTabIds.add(entryId);
            }
            _lastActiveNoteTabId = entryId;
          }
        } else {
          _selectedMemoId = entryId;
        }
      }
    }
    _safeNotify();
  }

  /// Looks up [entryId] (active or trashed) and automatically routes to `memos`
  /// (`blink`/`voiceNote`/`photoNote`) or `notes` (`diary` + selects note).
  Future<RawEntry?> openEntryById(String entryId) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return null;
    }
    final found = await activeVault.raw.getEntryById(
      entryId,
      includeDeleted: true,
    );
    if (found == null) {
      showBanner('找不到对应内容，可能已被彻底删除。', isError: true);
      return null;
    }

    _metadataEpoch++;
    _entriesById = <String, RawEntry>{..._entriesById, found.id: found};

    if (isNoteKind(found.entryKind)) {
      _destination = BlinkNavDestination.notes;
      if (found.isDeleted) {
        _selectedNoteFilter = NoteFilterKind.trash;
        _selectedNoteTag = null;
      } else {
        if (_selectedNoteFilter == NoteFilterKind.trash ||
            (_selectedNoteFilter == NoteFilterKind.privateOnly &&
                !found.isPrivate) ||
            _selectedNoteFilter == NoteFilterKind.tag) {
          _selectedNoteFilter = NoteFilterKind.all;
          _selectedNoteTag = null;
        }
        _userClosedAllNoteTabs = false;
        if (!_openNoteTabIds.contains(found.id)) {
          _openNoteTabIds.add(found.id);
        }
        _lastActiveNoteTabId = found.id;
      }
      _selectedNoteId = found.id;
      _pendingMobileNoteOpenId = found.id;
      _resubscribeNoteEntries();
    } else {
      _destination = BlinkNavDestination.memos;
      if (found.isDeleted) {
        _selectedMemoFilter = MemoFilterKind.trash;
        _selectedMemoTag = null;
      } else if (_selectedMemoFilter == MemoFilterKind.trash ||
          (_selectedMemoFilter == MemoFilterKind.privateOnly &&
              !found.isPrivate) ||
          _selectedMemoFilter == MemoFilterKind.tag ||
          (_selectedMemoFilter == MemoFilterKind.today &&
              !_isCreatedTodayLocal(found))) {
        _selectedMemoFilter = MemoFilterKind.all;
        _selectedMemoTag = null;
      }
      _selectedMemoId = found.id;
      _resubscribeMemoEntries();
    }

    _selectedEntryId = found.id;
    _searchModalOpen = false;
    _safeNotify();
    await refreshAll();
    return found;
  }

  void toggleSplitPreview() {
    _splitPreviewEnabled = !_splitPreviewEnabled;
    _safeNotify();
  }

  void setSplitPreviewEnabled(bool enabled) {
    if (_splitPreviewEnabled == enabled) {
      return;
    }
    _splitPreviewEnabled = enabled;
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

  Future<RawEntry?> createMemo({
    required String bodyMd,
    bool isPrivate = false,
    List<String> imageBlobSha256s = const <String>[],
    String? audioBlobSha256,
    EntryKind entryKind = EntryKind.blink,
  }) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      showBanner('数据文件夹未就绪，无法保存小记。', isError: true);
      return null;
    }
    final effectiveKind = isNoteKind(entryKind) ? EntryKind.blink : entryKind;
    try {
      final created = await activeVault.raw.createEntry(
        bodyMd: bodyMd,
        entryKind: effectiveKind,
        privacyLocked: isPrivate,
        audioBlobSha256: audioBlobSha256,
        imageBlobSha256s: imageBlobSha256s,
      );
      _entriesById = <String, RawEntry>{..._entriesById, created.id: created};
      if (_selectedMemoFilter == MemoFilterKind.trash) {
        _selectedMemoFilter = MemoFilterKind.all;
        _selectedMemoTag = null;
        _resubscribeMemoEntries();
      }
      await refreshAll();
      return created;
    } on BlinkException catch (error) {
      showBanner('保存小记失败：${error.message}', isError: true);
      return null;
    }
  }

  Future<RawEntry?> updateMemo(
    String entryId, {
    required String bodyMd,
    bool? isPrivate,
    List<String>? imageBlobSha256s,
    bool allowPrivacyDowngrade = false,
  }) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      showBanner('数据文件夹未就绪，无法更新小记。', isError: true);
      return null;
    }
    try {
      final updated = await activeVault.raw.updateEntry(
        id: entryId,
        bodyMd: bodyMd,
        privacyLocked: isPrivate,
        imageBlobSha256s: imageBlobSha256s,
        allowPrivacyDowngrade: allowPrivacyDowngrade,
      );
      _entriesById = <String, RawEntry>{..._entriesById, updated.id: updated};
      await refreshAll();
      return updated;
    } on BlinkException catch (error) {
      showBanner('更新小记失败：${error.message}', isError: true);
      return null;
    }
  }

  Future<RawEntry?> createNote({
    String bodyMd = '',
    bool isPrivate = false,
    List<String> imageBlobSha256s = const <String>[],
  }) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      showBanner('数据文件夹未就绪，无法新建笔记。', isError: true);
      return null;
    }
    try {
      final created = await activeVault.raw.createEntry(
        bodyMd: bodyMd,
        entryKind: EntryKind.diary,
        privacyLocked: isPrivate,
        imageBlobSha256s: imageBlobSha256s,
      );
      _metadataEpoch++;
      _entriesById = <String, RawEntry>{..._entriesById, created.id: created};
      if (_selectedNoteFilter == NoteFilterKind.trash ||
          _selectedNoteFilter == NoteFilterKind.tag ||
          (_selectedNoteFilter == NoteFilterKind.privateOnly &&
              !created.isPrivate)) {
        _selectedNoteFilter = NoteFilterKind.all;
        _selectedNoteTag = null;
        _resubscribeNoteEntries();
      }
      _userClosedAllNoteTabs = false;
      if (!_openNoteTabIds.contains(created.id)) {
        _openNoteTabIds.add(created.id);
      }
      _selectedNoteId = created.id;
      _selectedEntryId = created.id;
      _lastActiveNoteTabId = created.id;
      _pendingMobileNoteOpenId = created.id;
      _safeNotify();
      await refreshAll();
      return created;
    } on BlinkException catch (error) {
      showBanner('新建笔记失败：${error.message}', isError: true);
      return null;
    }
  }

  Future<RawEntry?> updateNote(
    String entryId, {
    required String bodyMd,
    bool? isPrivate,
    List<String>? imageBlobSha256s,
    bool allowPrivacyDowngrade = false,
  }) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      showBanner('数据文件夹未就绪，无法保存笔记。', isError: true);
      return null;
    }
    try {
      final updated = await activeVault.raw.updateEntry(
        id: entryId,
        bodyMd: bodyMd,
        entryKind: EntryKind.diary,
        privacyLocked: isPrivate,
        imageBlobSha256s: imageBlobSha256s,
        allowPrivacyDowngrade: allowPrivacyDowngrade,
      );
      _entriesById = <String, RawEntry>{..._entriesById, updated.id: updated};
      await refreshAll();
      return updated;
    } on BlinkException catch (error) {
      showBanner('保存笔记失败：${error.message}', isError: true);
      return null;
    }
  }

  /// Creates a new long-form note (`EntryKind.diary`) derived from [memo] with
  /// a backlink to the original memo, without modifying or deleting [memo]
  /// (`INV-01`), inheriting `#private` protection when [memo] is private
  /// (`INV-03`), then switches to [BlinkNavDestination.notes] and selects it.
  Future<RawEntry?> promoteMemoToNote(RawEntry memo) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      showBanner('数据文件夹未就绪，无法转为笔记。', isError: true);
      return null;
    }
    final trimmedMemo = memo.bodyMd.trimRight();
    final backlinkLine = '> 来源小记：[[entry:${memo.id}|查看原小记]]';
    final noteBody = trimmedMemo.isEmpty
        ? backlinkLine
        : '$trimmedMemo\n\n$backlinkLine';

    try {
      final created = await activeVault.raw.createEntry(
        bodyMd: noteBody,
        entryKind: EntryKind.diary,
        privacyLocked: memo.isPrivate,
        imageBlobSha256s: memo.imageBlobSha256s,
      );
      _metadataEpoch++;
      _entriesById = <String, RawEntry>{..._entriesById, created.id: created};
      _destination = BlinkNavDestination.notes;
      if (_selectedNoteFilter == NoteFilterKind.trash ||
          _selectedNoteFilter == NoteFilterKind.tag ||
          (_selectedNoteFilter == NoteFilterKind.privateOnly &&
              !created.isPrivate)) {
        _selectedNoteFilter = NoteFilterKind.all;
        _selectedNoteTag = null;
        _resubscribeNoteEntries();
      }
      _userClosedAllNoteTabs = false;
      if (!_openNoteTabIds.contains(created.id)) {
        _openNoteTabIds.add(created.id);
      }
      _selectedNoteId = created.id;
      _selectedEntryId = created.id;
      _lastActiveNoteTabId = created.id;
      _pendingMobileNoteOpenId = created.id;
      showBanner('已转为笔记，原小记保留在记录中。');
      await refreshAll();
      return created;
    } on BlinkException catch (error) {
      showBanner('转为笔记失败：${error.message}', isError: true);
      return null;
    }
  }

  Future<RawEntry?> createEntry({
    required String bodyMd,
    EntryKind entryKind = EntryKind.blink,
    bool privacyLocked = false,
    List<String> imageBlobSha256s = const <String>[],
  }) async {
    if (isNoteKind(entryKind)) {
      return createNote(
        bodyMd: bodyMd,
        isPrivate: privacyLocked,
        imageBlobSha256s: imageBlobSha256s,
      );
    }
    return createMemo(
      bodyMd: bodyMd,
      isPrivate: privacyLocked,
      imageBlobSha256s: imageBlobSha256s,
      entryKind: entryKind,
    );
  }

  Future<RawEntry?> updateEntry({
    required String id,
    required String bodyMd,
    EntryKind? entryKind,
    bool? privacyLocked,
    List<String>? imageBlobSha256s,
    bool allowPrivacyDowngrade = false,
  }) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      showBanner('数据文件夹未就绪，无法更新内容。', isError: true);
      return null;
    }
    try {
      final updated = await activeVault.raw.updateEntry(
        id: id,
        bodyMd: bodyMd,
        entryKind: entryKind,
        privacyLocked: privacyLocked,
        imageBlobSha256s: imageBlobSha256s,
        allowPrivacyDowngrade: allowPrivacyDowngrade,
      );
      _entriesById = <String, RawEntry>{..._entriesById, updated.id: updated};
      await refreshAll();
      return updated;
    } on BlinkException catch (error) {
      showBanner('更新失败：${error.message}', isError: true);
      return null;
    }
  }

  /// Toggles an inline task checkbox line inside [entry] and persists the
  /// updated Markdown so `raw_tasks` and source text stay synchronized.
  Future<RawEntry?> toggleEntryTaskLine(
    RawEntry entry, {
    required int lineIndex,
    required TaskStatus nextStatus,
  }) async {
    final nextBody = _bfm.toggleTaskLine(
      entry.bodyMd,
      lineIndex: lineIndex,
      newStatus: nextStatus,
    );
    if (nextBody == entry.bodyMd) {
      return entry;
    }
    return updateEntry(id: entry.id, bodyMd: nextBody);
  }

  Future<void> softDeleteEntry(String id) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return;
    }
    await activeVault.raw.softDeleteEntry(id);
    _metadataEpoch++;
    if (_selectedMemoId == id) {
      _selectedMemoId = null;
    }
    _removeNoteTabsForDeleted(<String>{id});
    if (_selectedEntryId == id) {
      _selectedEntryId = null;
    }
    if (_pendingMobileNoteOpenId == id) {
      _pendingMobileNoteOpenId = null;
    }
    showBanner('已移入回收站，可随时还原。');
    await refreshAll();
  }

  Future<void> restoreEntry(String id) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return;
    }
    final restored = await activeVault.raw.restoreEntry(id);
    _metadataEpoch++;
    _entriesById = <String, RawEntry>{..._entriesById, restored.id: restored};
    if (isNoteKind(restored.entryKind)) {
      _userClosedAllNoteTabs = false;
      if (!_openNoteTabIds.contains(restored.id)) {
        _openNoteTabIds.add(restored.id);
      }
      if (_selectedNoteId == restored.id) {
        _lastActiveNoteTabId = restored.id;
      }
    }
    showBanner('已从回收站还原。');
    await refreshAll();
  }

  Future<int> purgeEntryPermanently(String id) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return 0;
    }
    final purged = await activeVault.raw.purgeEntryPermanently(id);
    _metadataEpoch++;
    if (_selectedMemoId == id) {
      _selectedMemoId = null;
    }
    _removeNoteTabsForDeleted(<String>{id});
    if (_selectedEntryId == id) {
      _selectedEntryId = null;
    }
    if (_pendingMobileNoteOpenId == id) {
      _pendingMobileNoteOpenId = null;
    }
    if (_entriesById.containsKey(id)) {
      final nextMap = Map<String, RawEntry>.of(_entriesById)..remove(id);
      _entriesById = nextMap;
    }
    showBanner('已彻底删除并清理未引用附件。');
    await refreshAll();
    return purged;
  }

  /// Permanently purges all trashed entries (optionally scoped to [kinds])
  /// and cleans up newly unreferenced blobs (`INV-12`).
  Future<int> emptyTrash({List<EntryKind>? kinds}) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return 0;
    }
    final trashedBefore = await activeVault.raw.listEntries(
      EntryQuery(kinds: kinds, onlyDeleted: true, limit: _metadataScanLimit),
    );
    final purgedIds = <String>{for (final entry in trashedBefore) entry.id};
    final count = await activeVault.raw.emptyTrash(kinds: kinds);
    _metadataEpoch++;
    if (_selectedMemoId != null && purgedIds.contains(_selectedMemoId)) {
      _selectedMemoId = null;
    }
    _removeNoteTabsForDeleted(purgedIds);
    if (_selectedEntryId != null && purgedIds.contains(_selectedEntryId)) {
      _selectedEntryId = null;
    }
    if (_pendingMobileNoteOpenId != null &&
        purgedIds.contains(_pendingMobileNoteOpenId)) {
      _pendingMobileNoteOpenId = null;
    }
    if (purgedIds.isNotEmpty) {
      final nextMap = Map<String, RawEntry>.of(_entriesById)
        ..removeWhere((key, _) => purgedIds.contains(key));
      _entriesById = nextMap;
    }
    showBanner(count > 0 ? '已清空回收站（共彻底删除 $count 条内容并清理未引用附件）。' : '回收站已是空的。');
    await refreshAll();
    return count;
  }

  Future<MediaBlob?> importFileFromPicker({
    bool attachToSelectedEntry = false,
  }) async {
    final picked = await filePicker.pickFileToOpen(title: '选择要导入的附件');
    if (picked == null || picked.trim().isEmpty) {
      return null;
    }
    return importFile(
      File(picked),
      attachToSelectedEntry: attachToSelectedEntry,
    );
  }

  Future<MediaBlob?> importFile(
    File sourceFile, {
    bool attachToSelectedEntry = false,
  }) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      showBanner('数据文件夹未就绪，无法导入附件。', isError: true);
      return null;
    }
    if (!await sourceFile.exists()) {
      showBanner('所选文件不存在，无法导入。', isError: true);
      return null;
    }
    try {
      final mime = inferMimeTypeFromPath(sourceFile.path);
      final blob = await activeVault.blobs.putFile(sourceFile, mimeType: mime);
      final targetEntryId = _destination == BlinkNavDestination.notes
          ? (_selectedNoteId ?? _selectedEntryId)
          : (_selectedMemoId ?? _selectedEntryId);
      if (attachToSelectedEntry && targetEntryId != null) {
        await attachBlobToEntry(targetEntryId, blob.sha256);
      }
      showBanner('附件已去重保存。');
      await refreshAll();
      return blob;
    } on BlinkException catch (error) {
      showBanner('导入附件失败：${error.message}', isError: true);
      return null;
    } catch (error) {
      showBanner('导入附件失败：$error', isError: true);
      return null;
    }
  }

  Future<bool> attachBlobToEntry(String entryId, String sha256) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return false;
    }
    final entry = await activeVault.raw.getEntryById(entryId);
    if (entry == null) {
      return false;
    }
    if (entry.imageBlobSha256s.contains(sha256)) {
      showBanner('该附件已关联到当前内容。');
      return true;
    }
    final nextList = <String>[...entry.imageBlobSha256s, sha256];
    await activeVault.raw.updateEntry(
      id: entry.id,
      bodyMd: entry.bodyMd,
      imageBlobSha256s: nextList,
    );
    showBanner('附件已关联到当前内容。');
    await refreshAll();
    return true;
  }

  Future<File?> exportBlobToPicker(MediaBlob blob) async {
    final ext = extensionForMimeType(blob.mimeType);
    final suggested = 'blink-${blob.sha256.substring(0, 12)}$ext';
    final destPath = await filePicker.pickFileToSave(
      title: '导出附件副本',
      suggestedFileName: suggested,
    );
    if (destPath == null || destPath.trim().isEmpty) {
      return null;
    }
    if (destPath.startsWith('content://') &&
        filePicker is AndroidBlinkFilePicker) {
      final activeVault = _vault;
      if (activeVault == null || !activeVault.isOpen) {
        return null;
      }
      final bytes = await activeVault.blobs.readBytes(blob.sha256);
      if (bytes == null) {
        showBanner('附件原件缺失，无法导出。', isError: true);
        return null;
      }
      final ok = await (filePicker as AndroidBlinkFilePicker).writeBytesToUri(
        destPath,
        bytes,
      );
      if (!ok) {
        showBanner('导出附件失败：无法写入所选位置。', isError: true);
        return null;
      }
      showBanner('已导出附件副本。');
      return File(destPath);
    }
    return exportBlobToFile(blob, File(destPath));
  }

  Future<File?> exportBlobToFile(MediaBlob blob, File destination) async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return null;
    }
    File? tmp;
    try {
      final bytes = await activeVault.blobs.readBytes(blob.sha256);
      if (bytes == null) {
        showBanner('附件原件缺失，无法导出。', isError: true);
        return null;
      }
      await destination.parent.create(recursive: true);
      final uniqueTag = DateTime.now().microsecondsSinceEpoch;
      tmp = File('${destination.path}.blink-tmp-$uniqueTag');
      final raf = await tmp.open(mode: FileMode.writeOnly);
      try {
        await raf.writeFrom(bytes);
        await raf.flush();
      } finally {
        await raf.close();
      }
      await _atomicRenameWithRetry(tmp, destination);
      tmp = null;
      showBanner('已导出附件副本。');
      return destination;
    } catch (error) {
      if (tmp != null) {
        try {
          if (await tmp.exists()) {
            await tmp.delete();
          }
        } catch (_) {}
      }
      showBanner('导出附件失败：$error', isError: true);
      return null;
    }
  }

  static Future<void> _atomicRenameWithRetry(File tmp, File target) async {
    const delays = <int>[10, 25, 50, 100, 200, 400];
    Object? lastError;
    for (var attempt = 0; attempt <= delays.length; attempt++) {
      try {
        await tmp.rename(target.path);
        return;
      } on FileSystemException catch (error) {
        lastError = error;
        if (attempt == delays.length) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: delays[attempt]));
      }
    }
    if (lastError != null) {
      throw lastError;
    }
  }

  Future<int> gcUnreferencedBlobs() async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return 0;
    }
    final removed = await activeVault.blobs.gcUnreferencedBlobs();
    showBanner(removed > 0 ? '已清理 $removed 个未引用附件。' : '当前没有可清理的未引用附件。');
    await refreshAll();
    return removed;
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
    return _formatInspectionError(validation.inspection);
  }

  String _formatInspectionError(VaultInspectionResult inspection) {
    switch (inspection.status) {
      case VaultInspectionStatus.channelMismatch:
        return '通道锁冲突（channel_mismatch）：目标目录属于其他通道，当前通道为 '
            '${expectedChannel.wireValue}，已拒绝跨通道打开。';
      case VaultInspectionStatus.requiresNewerBlink:
        return '版本不兼容（protocol_mismatch）：目标数据文件夹由更新版本的 BLINK 创建，请先升级客户端。';
      case VaultInspectionStatus.migrationInProgress:
        return '目标数据文件夹存在未完成的格式迁移，请先直接打开该目录完成恢复。';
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
      case VaultInspectionStatus.readyFormat1:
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

  /// Registers an existing format 2 / format 1 vault directory, or initializes
  /// an existing plain folder as a new format 2 vault (`allowInitializePlainFolder`).
  ///
  /// Enforces channel forbidden paths, registry overlap, bidirectional
  /// nested-vault guards, and DB identity verification (`INV-06`, `INV-11`).
  /// When [switchImmediately] is `false` and a format 2 vault has no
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
    if (lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
      showBanner('当前存在待恢复的格式迁移，请先完成恢复后再管理数据文件夹。', isError: true);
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
      allowFormat1Existing: true,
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

  /// Creates a brand-new format 2 file-native vault at [path], validates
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
    if (lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
      showBanner('当前存在待恢复的格式迁移，请先完成恢复后再新建数据文件夹。', isError: true);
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

  /// Creates and registers a managed format 2 vault under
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
    if (lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
      showBanner('当前存在待恢复的格式迁移，请先完成恢复后再重命名。', isError: true);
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
    if (lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
      showBanner('当前存在待恢复的格式迁移，请先完成恢复后再修改默认数据文件夹。', isError: true);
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
    if (lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
      showBanner('当前存在待恢复的格式迁移，请先完成恢复后再移除数据文件夹。', isError: true);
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
          lifecycle.settings.activeVaultId != targetEntry.id &&
          !lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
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
    VaultManager? nextLegacyVault;
    try {
      // 2. Flush drafts FIRST while the old vault is still open (`INV-01`, `INV-07`).
      final previousLegacy = _vault;
      final previousLegacyOwned = _ownsVault;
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
      if (previousLegacy != null && previousLegacy.isOpen) {
        try {
          await previousLegacy.mirror.flushNow();
        } catch (_) {}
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
          nextLegacyVault = await VaultManager.open(
            VaultConfig(
              vaultDir: inspection.directory,
              expectedChannel: expectedChannel,
              enableMirrorExporter: enableMirrorExporter,
            ),
          );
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
          if (_preferLegacyFormat1ForNewVault) {
            nextLegacyVault = await VaultManager.open(
              VaultConfig(
                vaultDir: inspection.directory,
                expectedChannel: expectedChannel,
                enableMirrorExporter: enableMirrorExporter,
              ),
            );
          } else {
            nextFileVault = await FileVault.create(
              _buildFileVaultConfig(inspection.directory),
            );
          }
        case VaultInspectionStatus.channelMismatch:
        case VaultInspectionStatus.requiresNewerBlink:
        case VaultInspectionStatus.migrationInProgress:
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

      // 4. Detach old vault cleanly (sync bounded wait, file workspace, format 1 state).
      await _cancelSubscriptions();
      await _syncController.detachVault();
      await _fileWorkspace.attachVault(null);
      _clearLegacyVaultState();
      _searchModalOpen = false;
      _vaultErrorCode = null;
      _vaultErrorMessage = null;

      // 5. Persist active vault + synced `vaultId` before attaching sync so
      //    `activeVaultDisplayName` is immediately accurate.
      final openedPath = nextFileVault != null
          ? nextFileVault.layout.root.path
          : nextLegacyVault!.config.vaultDir.path;
      final openedVaultId = nextFileVault != null
          ? nextFileVault.meta.vaultId
          : nextLegacyVault!.metadata.vaultId;
      _commitSwitchedVaultToRegistry(
        targetEntry: targetEntry,
        openedPath: openedPath,
        openedVaultId: openedVaultId,
      );

      // Attach new vault & sync.
      if (nextFileVault != null) {
        final attached = nextFileVault;
        nextFileVault = null;
        _ownsFileVault = true;
        _ownsVault = false;
        await _attachFileVault(attached);
      } else if (nextLegacyVault != null) {
        final attached = nextLegacyVault;
        nextLegacyVault = null;
        _ownsVault = true;
        _ownsFileVault = false;
        await _attachVault(attached);
      }

      _vaultSwitchEpoch++;

      // 6. Close previous owned vault cleanly (`wal_checkpoint(TRUNCATE)`).
      if (previousLegacy != null &&
          previousLegacyOwned &&
          previousLegacy.isOpen) {
        await previousLegacy.checkpointAndClose();
      }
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
      await _closeUnattachedVaults(nextFileVault, nextLegacyVault);
      _setVaultError(error.code, _formatVaultError(error));
      return false;
    } catch (error) {
      await _closeUnattachedVaults(nextFileVault, nextLegacyVault);
      _setVaultError(BlinkErrorCode.ioError, '切换数据文件夹失败：$error');
      return false;
    } finally {
      _vaultSwitchInFlight = false;
      _isLoading = false;
      _safeNotify();
    }
  }

  void _clearLegacyVaultState() {
    _metadataEpoch++;
    _stats = null;
    _mirrorStatus = null;
    _memoEntries = const <RawEntry>[];
    _noteEntries = const <RawEntry>[];
    _entriesById = const <String, RawEntry>{};
    _totalMemoCount = 0;
    _todayMemoCount = 0;
    _privateMemoCount = 0;
    _trashMemoCount = 0;
    _memoTagCounts = const <String, int>{};
    _totalNoteCount = 0;
    _privateNoteCount = 0;
    _trashNoteCount = 0;
    _noteTagCounts = const <String, int>{};
    _tagCounts = const <String, int>{};
    _blobs = const <MediaBlob>[];
    _blobReferrers = const <String, List<RawEntry>>{};
    _selectedEntryId = null;
    _selectedMemoId = null;
    _selectedNoteId = null;
    _openNoteTabIds.clear();
    _lastActiveNoteTabId = null;
    _userClosedAllNoteTabs = false;
    _pendingMobileNoteOpenId = null;
    _selectedMemoFilter = MemoFilterKind.all;
    _selectedMemoTag = null;
    _selectedNoteFilter = NoteFilterKind.all;
    _selectedNoteTag = null;
  }

  void _commitSwitchedVaultToRegistry({
    required RegisteredVaultEntry? targetEntry,
    required String openedPath,
    required String openedVaultId,
  }) {
    if (lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
      return;
    }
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

  static Future<void> _closeUnattachedVaults(
    FileVault? fileVault,
    VaultManager? legacyVault,
  ) async {
    if (fileVault != null && fileVault.isOpen) {
      try {
        await fileVault.close();
      } catch (_) {}
    }
    if (legacyVault != null && legacyVault.isOpen) {
      try {
        await legacyVault.checkpointAndClose();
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
  /// directory (`paths.defaultVaultDir`), ensuring legacy `customVaultPath` is
  /// cleared to `null`.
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
    if (ok && !lifecycle.paths.deferAppLocalWritesUntilMigrationRecovery) {
      lifecycle.updateCustomVaultPath(null);
      _safeNotify();
    }
    return ok;
  }

  /// Alias for [resetToDefaultVault].
  Future<bool> resetVaultToDefault() => resetToDefaultVault();

  /// Jumps from a cross-vault [GlobalVaultTask] back to its source note/entry
  /// (and exact 0-based Markdown line index).
  ///
  /// - Flushes active drafts first (`INV-07`).
  /// - If [task] belongs to a non-active vault, performs a safe vault switch
  ///   first and aborts cleanly if the switch fails.
  /// - For format 2 vaults, resolves the [VaultFileRecord] by `fileId` (with
  ///   `osRelPath`/`relPath` fallback if re-indexed), optionally opens it in the
  ///   desktop multi-tab workspace with [targetLineIndex] and navigates to
  ///   [BlinkNavDestination.explorer], and returns the resolved record + line so
  ///   mobile UI can push `BlinkMobileFullscreenOpenerPage` directly.
  /// - For format 1 vaults, opens [GlobalVaultTask.legacyOriginEntryId] when
  ///   [openInDesktopWorkspace] is `true` and returns `legacyEntryId`.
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

    if (task.isFormat2) {
      final activeFv = _fileVault;
      if (activeFv == null || !activeFv.isOpen) {
        const msg = '目标数据文件夹未能以文件模式打开，无法定位原笔记。';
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

    // Legacy format 1 source jump.
    final legacyEntryId = task.legacyOriginEntryId;
    if (legacyEntryId == null || legacyEntryId.trim().isEmpty) {
      const msg = '该待办没有关联的原始条目。';
      showBanner(msg, isError: true);
      return const TaskSourceJumpResult(success: false, errorMessage: msg);
    }
    if (openInDesktopWorkspace) {
      final opened = await openEntryById(legacyEntryId);
      if (opened == null) {
        return const TaskSourceJumpResult(
          success: false,
          errorMessage: '找不到对应内容，可能已被彻底删除。',
        );
      }
      return TaskSourceJumpResult(
        success: true,
        legacyEntryId: opened.id,
        lineIndex: task.lineIndex,
      );
    }
    final activeLegacy = _vault;
    if (activeLegacy == null || !activeLegacy.isOpen) {
      const msg = '目标数据文件夹未就绪，无法打开原始内容。';
      showBanner(msg, isError: true);
      return const TaskSourceJumpResult(success: false, errorMessage: msg);
    }
    final entry = await activeLegacy.raw.getEntryById(
      legacyEntryId,
      includeDeleted: true,
    );
    if (entry == null) {
      const msg = '找不到对应内容，可能已被彻底删除。';
      showBanner(msg, isError: true);
      return const TaskSourceJumpResult(success: false, errorMessage: msg);
    }
    return TaskSourceJumpResult(
      success: true,
      legacyEntryId: entry.id,
      lineIndex: task.lineIndex,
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

  /// Re-probes `vault.json` inside [effectiveVaultDir] and opens the active
  /// storage format (format 1 [VaultManager] or format 2 [FileVault]) in place
  /// without mutating `customVaultPath`, emitting a directory-switch banner, or
  /// being blocked by `BLINK_VAULT_DIR` override.
  ///
  /// Used by `#71` / `#75` migration & rollback resume hooks after
  /// [flushAndCloseForShutdown] paused vault I/O.
  Future<bool> reopenEffectiveVault() async {
    if (_isDisposed) {
      return false;
    }
    final targetDir = effectiveVaultDir;
    if (lifecycle.paths.isForbiddenTargetPath(targetDir.path)) {
      _vaultErrorCode = BlinkErrorCode.channelMismatch;
      _vaultErrorMessage =
          '通道隔离保护（channel_mismatch）：所配置的数据文件夹与受保护通道目录重叠，已拒绝打开。';
      showBanner(_vaultErrorMessage!, isError: true);
      _safeNotify();
      return false;
    }

    _isLoading = true;
    _safeNotify();
    try {
      final previousLegacy = _vault;
      final previousFileVault = _fileVault;
      await _cancelSubscriptions();
      await _fileWorkspace.attachVault(null);
      await _syncController.detachVault();
      _vault = null;
      _fileVault = null;
      if (previousLegacy != null && previousLegacy.isOpen) {
        try {
          await previousLegacy.mirror.flushNow();
        } catch (_) {}
        await previousLegacy.checkpointAndClose();
      }
      if (previousFileVault != null && previousFileVault.isOpen) {
        await previousFileVault.close();
      }

      final probe = await FileVaultMetaStore.probe(
        File(pathJoin(targetDir.path, FileVaultLayout.vaultJsonFileName)),
      );
      FileVault? nextFileVault;
      VaultManager? nextLegacyVault;

      switch (probe.kind) {
        case VaultJsonKind.format2:
          nextFileVault = await FileVault.open(
            _buildFileVaultConfig(targetDir),
          );
        case VaultJsonKind.missing:
          if (_preferLegacyFormat1ForNewVault) {
            nextLegacyVault = await VaultManager.open(
              VaultConfig(
                vaultDir: targetDir,
                expectedChannel: expectedChannel,
                enableMirrorExporter: enableMirrorExporter,
              ),
            );
          } else {
            nextFileVault = await FileVault.create(
              _buildFileVaultConfig(targetDir),
            );
          }
        case VaultJsonKind.format1:
          nextLegacyVault = await VaultManager.open(
            VaultConfig(
              vaultDir: targetDir,
              expectedChannel: expectedChannel,
              enableMirrorExporter: enableMirrorExporter,
            ),
          );
        case VaultJsonKind.newer:
          throw BlinkException(
            code: BlinkErrorCode.protocolMismatch,
            message: '目标数据文件夹由更新版本的 BLINK 创建，请先升级客户端。',
          );
        case VaultJsonKind.invalid:
          throw BlinkException(
            code: BlinkErrorCode.ioError,
            message: '目标目录的 vault.json 无效或无法读取，已保持原文件不动。',
          );
      }

      _clearLegacyVaultState();
      _vaultErrorCode = null;
      _vaultErrorMessage = null;

      if (nextFileVault != null) {
        _ownsFileVault = true;
        _ownsVault = false;
        _syncOpenedVaultIdentityIntoRegistry(
          nextFileVault.layout.root.path,
          nextFileVault.meta.vaultId,
        );
        await _attachFileVault(nextFileVault);
      } else if (nextLegacyVault != null) {
        _ownsVault = true;
        _ownsFileVault = false;
        _syncOpenedVaultIdentityIntoRegistry(
          nextLegacyVault.config.vaultDir.path,
          nextLegacyVault.metadata.vaultId,
        );
        await _attachVault(nextLegacyVault);
      }
      await _globalTasks.refresh(force: true);
      return true;
    } on BlinkException catch (error) {
      _vaultErrorCode = error.code;
      _vaultErrorMessage = _formatVaultError(error);
      showBanner(_vaultErrorMessage!, isError: true);
      return false;
    } catch (error) {
      _vaultErrorCode = BlinkErrorCode.ioError;
      _vaultErrorMessage = '重新打开数据文件夹失败：$error';
      showBanner(_vaultErrorMessage!, isError: true);
      return false;
    } finally {
      _isLoading = false;
      _safeNotify();
    }
  }

  Future<VaultBackupResult?> createHotBackup() async {
    if (_fileVault != null && _fileVault!.isOpen) {
      return _fileWorkspace.createHotBackup();
    }
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return null;
    }
    try {
      final result = await activeVault.createHotBackup();
      showBanner('已完成数据备份（${formatByteSize(result.byteSize)}）。');
      return result;
    } on BlinkException catch (error) {
      showBanner('数据备份失败：${error.message}', isError: true);
      return null;
    }
  }

  Future<bool> rebuildDerivedStores({bool clearAiTables = false}) async {
    if (_fileVault != null && _fileVault!.isOpen) {
      return _fileWorkspace.rebuildDerivedIndex();
    }
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return false;
    }
    try {
      await activeVault.rebuildDerivedStores(clearAiTables: clearAiTables);
      showBanner('已重建搜索索引并刷新 Markdown 导出，原内容未作改动。');
      await refreshAll();
      return true;
    } on BlinkException catch (error) {
      showBanner('重建搜索索引失败：${error.message}', isError: true);
      return false;
    }
  }

  Future<bool> flushMirrorNow() async {
    final activeVault = _vault;
    if (activeVault == null || !activeVault.isOpen) {
      return false;
    }
    try {
      await activeVault.mirror.flushNow();
      await activeVault.mirror.rebuildAll();
      _mirrorStatus = activeVault.mirror.currentStatus;
      showBanner('已完成 Markdown 自动导出。');
      await refreshAll();
      return true;
    } catch (error) {
      showBanner('Markdown 导出失败：$error', isError: true);
      return false;
    }
  }

  /// Shutdown flush hook wired into [DesktopLifecycleController]:
  /// stops embedded sync host/SSE cleanly, flushes active editor draft,
  /// flushes debounced mirror exporter, and checkpoints/closes SQLite WAL
  /// cleanly (`INV-07`).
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
    final activeVault = _vault;
    if (activeVault != null && activeVault.isOpen) {
      try {
        await activeVault.mirror.flushNow();
      } catch (error) {
        firstError ??= error;
      }
      try {
        await activeVault.checkpointAndClose();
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
        return '版本不兼容（protocol_mismatch）：目标数据文件夹由更新版本的 BLINK 创建，请先升级客户端。';
      default:
        return '打开数据文件夹失败（${error.code.wireCode}）：${error.message}';
    }
  }

  Future<void> _cancelSubscriptions() async {
    await _statsSub?.cancel();
    await _mirrorSub?.cancel();
    await _memoEntriesSub?.cancel();
    await _noteEntriesSub?.cancel();
    await _legacyTasksSub?.cancel();
    await _fileVaultDerivationSub?.cancel();
    await _fileVaultReconcileSub?.cancel();
    await _fileVaultRulesSub?.cancel();
    _statsSub = null;
    _mirrorSub = null;
    _memoEntriesSub = null;
    _noteEntriesSub = null;
    _legacyTasksSub = null;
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
    _legacyDraftFlushHook = null;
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
    if (_ownsVault && _vault != null && _vault!.isOpen) {
      unawaited(_vault!.checkpointAndClose());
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

/// Returns a suggested file extension for a MIME type when exporting blobs.
String extensionForMimeType(String mimeType) {
  switch (mimeType.toLowerCase()) {
    case 'image/png':
      return '.png';
    case 'image/jpeg':
      return '.jpg';
    case 'image/webp':
      return '.webp';
    case 'image/gif':
      return '.gif';
    case 'application/pdf':
      return '.pdf';
    case 'application/epub+zip':
      return '.epub';
    case 'text/markdown':
      return '.md';
    case 'text/plain':
      return '.txt';
    case 'application/json':
      return '.json';
    case 'audio/mpeg':
      return '.mp3';
    case 'audio/mp4':
      return '.m4a';
    case 'audio/ogg':
      return '.opus';
    case 'audio/wav':
      return '.wav';
    default:
      return '.bin';
  }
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
