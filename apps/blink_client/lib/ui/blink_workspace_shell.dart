import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_brand_mark.dart';
import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/editor_controller.dart';
import 'package:blink_client/application/external_changes_controller.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/search_controller.dart';
import 'package:blink_client/application/tasks_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/default_file_openers.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';
import 'package:blink_client/ui/external_changes_panel.dart';
import 'package:blink_client/ui/file_explorer_sidebar.dart';
import 'package:blink_client/ui/file_history_panel.dart';
import 'package:blink_client/ui/file_mode_views.dart';
import 'package:blink_client/ui/files_page.dart';
import 'package:blink_client/ui/memos_page.dart';
import 'package:blink_client/ui/mobile_files_page.dart';
import 'package:blink_client/ui/notes_page.dart';
import 'package:blink_client/ui/quick_capture_overlay.dart';
import 'package:blink_client/ui/search_modal.dart';
import 'package:blink_client/ui/settings_page.dart';
import 'package:blink_client/ui/sync_conflict_dialog.dart';
import 'package:blink_client/ui/sync_status_capsule.dart';
import 'package:blink_client/ui/tasks_page.dart';
import 'package:blink_client/ui/vault_switcher_dialog.dart';

class _SwitchVaultIntent extends Intent {
  const _SwitchVaultIntent();
}

/// Feishu-style 4-breakpoint adaptive workspace shell (`docs/ui.md` §1):
/// - `>= 1280px`: `60px` icon rail + collapsible `260px` resource sidebar + main panel
/// - `960..1279px`: `60px` icon rail + collapsible `232px` resource sidebar + main panel
/// - `600..959px`: `52px` icon rail + contextual sidebar drawer + main panel
/// - `< 600px`: minimal `52px` 4-tab bottom nav (`小记`/`文件`/`待办`/`设置`;
///   legacy format 1 keeps `笔记`) + drawer
class BlinkWorkspaceShell extends StatefulWidget {
  const BlinkWorkspaceShell({required this.workspace, super.key});

  final BlinkWorkspaceController workspace;

  @override
  State<BlinkWorkspaceShell> createState() => _BlinkWorkspaceShellState();
}

class _BlinkWorkspaceShellState extends State<BlinkWorkspaceShell>
    with WidgetsBindingObserver {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final FocusNode _memoComposerFocusNode = FocusNode();

  late final BlinkEditorController _memoEditorController =
      BlinkEditorController(vaultProvider: () => widget.workspace.vault);
  late final BlinkSearchController _searchController = BlinkSearchController(
    vaultProvider: () => widget.workspace.vault,
    fileVaultProvider: () => widget.workspace.fileVault,
  );
  late final BlinkTasksController _tasksController = BlinkTasksController(
    vaultProvider: () => widget.workspace.vault,
  );
  late final BlinkFilesController _filesController = BlinkFilesController();
  late final BlinkExternalChangesController _externalChangesController =
      BlinkExternalChangesController(
        onUnreadCountChanged: (count) {
          widget.workspace.fileWorkspace.explorer.setPendingExternalChangeCount(
            count,
          );
        },
        onRefreshWorkspace: () async {
          await widget.workspace.refreshAll();
        },
        onBanner: (message, {bool isError = false}) {
          widget.workspace.showBanner(message, isError: isError);
        },
      );

  VaultManager? _lastBoundVault;
  FileVault? _lastBoundFileVault;
  int _lastVaultSwitchEpoch = 0;
  late BlinkNavDestination _lastObservedDestination;
  bool _lastLayoutIsMobile = false;
  bool _suppressNextMobileSettingsAutoOpen = false;
  SettingsCategory? _pendingMobileSettingsCategory;
  int _mobileSettingsDeepLinkNonce = 0;
  VaultMigrationStatusSnapshot? _migrationStatus;
  String? _lastMigrationInspectedPath;
  VaultStorageFormat? _lastMigrationInspectedFormat;
  bool _searchDialogVisible = false;
  bool _vaultSwitcherDialogVisible = false;

  void _ensureOpenersInstalled() {
    if (widget.workspace.usesPlaceholderOpenerRegistry) {
      ensureBuiltInFileOpenersRegistered(
        registry: widget.workspace.openerRegistry,
        workspaceProvider: () => widget.workspace,
      );
      widget.workspace.markBuiltInOpenersInstalled();
    }
  }

  @override
  void initState() {
    super.initState();
    _ensureOpenersInstalled();
    _lastVaultSwitchEpoch = widget.workspace.vaultSwitchEpoch;
    _lastObservedDestination = widget.workspace.destination;
    WidgetsBinding.instance.addObserver(this);
    widget.workspace.addDraftFlushHook(_memoEditorController.flushDraftNow);
    widget.workspace.addListener(_onWorkspaceChanged);
    _syncVaultBinding();
  }

  @override
  void didUpdateWidget(covariant BlinkWorkspaceShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.workspace, widget.workspace)) {
      oldWidget.workspace.removeListener(_onWorkspaceChanged);
      oldWidget.workspace.removeDraftFlushHook(
        _memoEditorController.flushDraftNow,
      );
      _ensureOpenersInstalled();
      _lastVaultSwitchEpoch = widget.workspace.vaultSwitchEpoch;
      _lastObservedDestination = widget.workspace.destination;
      widget.workspace.addDraftFlushHook(_memoEditorController.flushDraftNow);
      widget.workspace.addListener(_onWorkspaceChanged);
      _syncVaultBinding();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.workspace.removeListener(_onWorkspaceChanged);
    widget.workspace.removeDraftFlushHook(_memoEditorController.flushDraftNow);
    _memoComposerFocusNode.dispose();
    _memoEditorController.dispose();
    _searchController.dispose();
    _tasksController.dispose();
    _filesController.dispose();
    _externalChangesController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_memoEditorController.flushDraftNow());
    } else if (state == AppLifecycleState.resumed) {
      widget.workspace.sync.onAppResumed();
      if (widget.workspace.isFileNativeMode) {
        unawaited(_externalChangesController.scanNow());
      }
      if (widget.workspace.destination == BlinkNavDestination.tasks) {
        unawaited(widget.workspace.globalTasks.refresh());
      }
    }
  }

  Future<void> _openExternalChangesPanel() async {
    if (!mounted || !widget.workspace.isFileNativeMode) {
      return;
    }
    await showBlinkExternalChangesDialog(
      context: context,
      controller: _externalChangesController,
      onOpenFile: (fileId) {
        widget.workspace.fileWorkspace.openFile(
          fileId,
          activate: true,
          revealInTree: true,
        );
      },
    );
  }

  Future<void> _openFileHistoryPanel(VaultFileRecord file) async {
    if (!mounted || !widget.workspace.isFileNativeMode) {
      return;
    }
    await showBlinkFileHistoryDialog(
      context: context,
      workspace: widget.workspace,
      file: file,
    );
  }

  Future<void> _openMigrationDialog() async {
    if (!mounted) {
      return;
    }
    await showBlinkMigrationDialog(
      context: context,
      workspace: widget.workspace,
      onCompleted: () => unawaited(_refreshMigrationStatus(force: true)),
    );
  }

  Future<void> _refreshMigrationStatus({bool force = false}) async {
    final vaultDir = widget.workspace.effectiveVaultDir;
    final format = widget.workspace.storageFormat;
    if (!force &&
        _lastMigrationInspectedPath == vaultDir.path &&
        _lastMigrationInspectedFormat == format) {
      return;
    }
    _lastMigrationInspectedPath = vaultDir.path;
    _lastMigrationInspectedFormat = format;

    // Fast synchronous pre-check so normal vaults with no `.blink/migration.json`
    // avoid spawning background async file handles on every mount/rebuild.
    final phase = MigrationLogStore.probePhaseSync(vaultDir);
    if (phase == null) {
      if (mounted && _migrationStatus != null) {
        setState(() => _migrationStatus = null);
      }
      return;
    }

    final deviceId =
        widget.workspace.fileVault?.deviceId ??
        widget.workspace.vault?.localDeviceId ??
        'unknown-device';
    try {
      final snap = await const VaultMigrationService().inspectStatus(
        vaultDir: vaultDir,
        expectedChannel: widget.workspace.expectedChannel,
        localDeviceId: deviceId,
      );
      if (mounted) {
        setState(() => _migrationStatus = snap);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _migrationStatus = null);
      }
    }
  }

  Future<void> _openSyncConflictDialog() async {
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (_) => BlinkSyncConflictDialog(sync: widget.workspace.sync),
    );
  }

  void _openSettingsCategory(SettingsCategory category) {
    final alreadyOnSettings =
        widget.workspace.destination == BlinkNavDestination.settings;
    _suppressNextMobileSettingsAutoOpen = false;
    if (_lastLayoutIsMobile) {
      _pendingMobileSettingsCategory = category;
      _mobileSettingsDeepLinkNonce++;
    }
    widget.workspace.openSettingsCategory(category);
    if (alreadyOnSettings && _lastLayoutIsMobile && mounted) {
      setState(() {});
    }
  }

  Future<void> _openVaultSwitcherDialog() async {
    if (_vaultSwitcherDialogVisible || !mounted) {
      return;
    }
    _vaultSwitcherDialogVisible = true;
    try {
      await showBlinkVaultSwitcherDialog(
        context,
        workspace: widget.workspace,
        isMobilePlatform: _lastLayoutIsMobile,
        onManageVaults: () => _openSettingsCategory(SettingsCategory.storage),
      );
    } finally {
      _vaultSwitcherDialogVisible = false;
    }
  }

  void _onWorkspaceChanged() {
    final nextDestination = widget.workspace.destination;
    if (nextDestination != _lastObservedDestination) {
      final prevDestination = _lastObservedDestination;
      _lastObservedDestination = nextDestination;
      if (nextDestination == BlinkNavDestination.tasks) {
        unawaited(widget.workspace.globalTasks.refresh());
      }
      if (nextDestination == BlinkNavDestination.settings) {
        final suppressed = _suppressNextMobileSettingsAutoOpen;
        _suppressNextMobileSettingsAutoOpen = false;
        if (!suppressed &&
            prevDestination != BlinkNavDestination.settings &&
            _lastLayoutIsMobile) {
          _pendingMobileSettingsCategory =
              widget.workspace.selectedSettingsCategory;
          _mobileSettingsDeepLinkNonce++;
        }
      } else {
        _suppressNextMobileSettingsAutoOpen = false;
        _pendingMobileSettingsCategory = null;
      }
    }
    _syncVaultBinding();
  }

  void _syncVaultBinding() {
    final currentEpoch = widget.workspace.vaultSwitchEpoch;
    if (currentEpoch != _lastVaultSwitchEpoch) {
      _lastVaultSwitchEpoch = currentEpoch;
      _searchController.clear();
    }
    final current = widget.workspace.vault;
    if (!identical(current, _lastBoundVault)) {
      _lastBoundVault = current;
      _searchController.clear();
      unawaited(_tasksController.bindVault(current));
      unawaited(_memoEditorController.loadInboxDraft(resetIfMissing: true));
      if (current != null &&
          _lastLayoutIsMobile &&
          widget.workspace.destination == BlinkNavDestination.explorer) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              _lastLayoutIsMobile &&
              widget.workspace.isLegacyFormat1 &&
              widget.workspace.destination == BlinkNavDestination.explorer) {
            widget.workspace.setDestination(BlinkNavDestination.notes);
          }
        });
      }
    }
    final currentFileVault = widget.workspace.fileVault;
    if (!identical(currentFileVault, _lastBoundFileVault)) {
      _lastBoundFileVault = currentFileVault;
      unawaited(
        _externalChangesController.bindVault(
          currentFileVault,
          fileWorkspace: widget.workspace.fileWorkspace,
        ),
      );
    }
    unawaited(_refreshMigrationStatus());
  }

  Future<void> _openSearchModal() async {
    if (_searchDialogVisible || !mounted) {
      return;
    }
    _searchDialogVisible = true;
    widget.workspace.setSearchModalOpen(true);
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: true,
        builder: (dialogContext) {
          return BlinkSearchModal(
            controller: _searchController,
            workspace: widget.workspace,
            onClose: () => Navigator.of(dialogContext).pop(),
            onSelectHit: (hit) {
              Navigator.of(dialogContext).pop();
              unawaited(_jumpToSearchHit(hit));
            },
          );
        },
      );
    } finally {
      _searchDialogVisible = false;
      widget.workspace.setSearchModalOpen(false);
    }
  }

  Future<void> _jumpToSearchHit(FtsSearchHit hit) async {
    if (hit.docKind == 'entry') {
      await _jumpToEntryId(hit.docId);
    } else if (hit.docKind == 'task') {
      widget.workspace.setDestination(BlinkNavDestination.tasks);
    }
  }

  Future<void> _jumpToEntryId(String entryId) async {
    await widget.workspace.openEntryById(entryId);
  }

  void _handleNewShortcut() {
    if (widget.workspace.destination == BlinkNavDestination.memos) {
      if (widget.workspace.selectedMemoFilter == MemoFilterKind.trash) {
        widget.workspace.selectMemoFilter(MemoFilterKind.all);
      }
      if (!widget.workspace.isFileNativeMode) {
        unawaited(_memoEditorController.startNewEntry());
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _memoComposerFocusNode.requestFocus();
        }
      });
      return;
    }
    widget.workspace.fileWorkspace.openQuickCapture();
  }

  void _handleNewNoteShortcut() {
    unawaited(_flushAndCreateNote());
  }

  void _handleRevealActiveTabShortcut() {
    if (!widget.workspace.isFileNativeMode) {
      return;
    }
    final activeTab = widget.workspace.fileWorkspace.activeTab;
    if (activeTab == null) {
      return;
    }
    widget.workspace.revealFileInExplorerTree(activeTab.osRelPath);
  }

  Future<void> _flushAndCreateNote() async {
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    if (widget.workspace.isFileNativeMode) {
      final inExplorer =
          widget.workspace.destination == BlinkNavDestination.explorer;
      final folder = inExplorer
          ? widget.workspace.fileWorkspace.explorer.selectedFolderForNewItem
          : null;
      final created = await widget.workspace.fileWorkspace.createNewNote(
        folderOsRelPath: folder,
      );
      if (created != null &&
          widget.workspace.destination != BlinkNavDestination.explorer &&
          widget.workspace.destination != BlinkNavDestination.notes) {
        widget.workspace.setDestination(BlinkNavDestination.explorer);
      }
      return;
    }
    await widget.workspace.createNote();
  }

  Future<void> _flushAndCloseNoteTab(String noteId) async {
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    widget.workspace.closeNoteTab(noteId);
  }

  Future<void> _flushAndCycleNoteTab({required bool reverse}) async {
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    widget.workspace.cycleNoteTab(reverse: reverse);
  }

  Future<void> _flushAndCloseFileTab(String fileId) async {
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    widget.workspace.fileWorkspace.closeTab(fileId);
  }

  Future<void> _flushAndCycleFileTab({required bool reverse}) async {
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    widget.workspace.fileWorkspace.cycleTab(reverse: reverse);
  }

  KeyEventResult _handleShellKeyEvent(FocusNode node, KeyEvent event) {
    final isCtrlOrMeta =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (!isCtrlOrMeta) {
      return KeyEventResult.ignored;
    }

    if (widget.workspace.isFileNativeMode) {
      final inWorkbench =
          widget.workspace.destination == BlinkNavDestination.explorer ||
          widget.workspace.destination == BlinkNavDestination.notes;
      if (!inWorkbench) {
        return KeyEventResult.ignored;
      }
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.keyW) {
        final activeId = widget.workspace.fileWorkspace.activeTabFileId;
        if (activeId != null) {
          unawaited(_flushAndCloseFileTab(activeId));
          return KeyEventResult.handled;
        }
      }
      if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
          event.logicalKey == LogicalKeyboardKey.tab) {
        unawaited(
          _flushAndCycleFileTab(
            reverse: HardwareKeyboard.instance.isShiftPressed,
          ),
        );
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (widget.workspace.destination != BlinkNavDestination.notes) {
      return KeyEventResult.ignored;
    }

    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.keyW) {
      final activeId = widget.workspace.selectedNoteId;
      if (activeId != null &&
          widget.workspace.openNoteTabIds.contains(activeId)) {
        unawaited(_flushAndCloseNoteTab(activeId));
        return KeyEventResult.handled;
      }
    }

    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        event.logicalKey == LogicalKeyboardKey.tab) {
      unawaited(
        _flushAndCycleNoteTab(
          reverse: HardwareKeyboard.instance.isShiftPressed,
        ),
      );
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  void _handleToggleNoteEditorModeShortcut() {
    if (widget.workspace.isFileNativeMode) {
      final inWorkbench =
          widget.workspace.destination == BlinkNavDestination.explorer ||
          widget.workspace.destination == BlinkNavDestination.notes;
      final activeTab = widget.workspace.fileWorkspace.activeTab;
      if (!inWorkbench ||
          activeTab == null ||
          activeTab.openerId != FileOpenerIds.markdownEditor ||
          activeTab.kind != VaultFileKind.markdown) {
        return;
      }
      widget.workspace.toggleNoteEditorMode();
      return;
    }
    if (widget.workspace.destination != BlinkNavDestination.notes) {
      return;
    }
    widget.workspace.toggleNoteEditorMode();
  }

  void _dismissOverlaysShortcut() {
    if (widget.workspace.fileWorkspace.quickCaptureOpen) {
      widget.workspace.fileWorkspace.closeQuickCapture();
      return;
    }
    if (_memoEditorController.showAutocomplete) {
      _memoEditorController.dismissAutocomplete();
      return;
    }
    if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
      _scaffoldKey.currentState?.closeDrawer();
      return;
    }
    if (widget.workspace.fileWorkspace.activeToast != null) {
      widget.workspace.fileWorkspace.clearToast();
      return;
    }
    widget.workspace.clearBanner();
  }

  Future<void> _attachBlobToNewNote(MediaBlob blob) async {
    final created = await widget.workspace.createNote(
      imageBlobSha256s: <String>[blob.sha256],
    );
    if (created != null) {
      widget.workspace.setDestination(BlinkNavDestination.notes);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return Actions(
      actions: <Type, Action<Intent>>{
        _SwitchVaultIntent: CallbackAction<_SwitchVaultIntent>(
          onInvoke: (_) {
            unawaited(_openVaultSwitcherDialog());
            return null;
          },
        ),
      },
      child: Shortcuts(
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.keyO, control: true, shift: true):
              _SwitchVaultIntent(),
          SingleActivator(LogicalKeyboardKey.keyO, meta: true, shift: true):
              _SwitchVaultIntent(),
        },
        child: CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            const SingleActivator(LogicalKeyboardKey.keyN, control: true):
                _handleNewShortcut,
            const SingleActivator(LogicalKeyboardKey.keyN, meta: true):
                _handleNewShortcut,
            const SingleActivator(
              LogicalKeyboardKey.keyN,
              control: true,
              shift: true,
            ): _handleNewNoteShortcut,
            const SingleActivator(
              LogicalKeyboardKey.keyN,
              meta: true,
              shift: true,
            ): _handleNewNoteShortcut,
            const SingleActivator(
              LogicalKeyboardKey.keyE,
              control: true,
              shift: true,
            ): _handleRevealActiveTabShortcut,
            const SingleActivator(
              LogicalKeyboardKey.keyE,
              meta: true,
              shift: true,
            ): _handleRevealActiveTabShortcut,
            const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
                unawaited(_openSearchModal()),
            const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () =>
                unawaited(_openSearchModal()),
            const SingleActivator(LogicalKeyboardKey.backslash, control: true):
                widget.workspace.toggleSidebarCollapsed,
            const SingleActivator(LogicalKeyboardKey.backslash, meta: true):
                widget.workspace.toggleSidebarCollapsed,
            const SingleActivator(LogicalKeyboardKey.slash, control: true):
                _handleToggleNoteEditorModeShortcut,
            const SingleActivator(LogicalKeyboardKey.slash, meta: true):
                _handleToggleNoteEditorModeShortcut,
            const SingleActivator(LogicalKeyboardKey.escape):
                _dismissOverlaysShortcut,
          },
          child: Focus(
            autofocus: true,
            onKeyEvent: _handleShellKeyEvent,
            child: ListenableBuilder(
              listenable: Listenable.merge(<Listenable>[
                widget.workspace,
                widget.workspace.fileWorkspace,
                widget.workspace.lifecycle,
                widget.workspace.sync,
                _externalChangesController,
              ]),
              builder: (context, _) {
                return LayoutBuilder(
                  builder: (context, constraints) {
                    final width = constraints.maxWidth;
                    final isWideDesktop = width >= 1280;
                    final isStandardDesktop = width >= 960 && width < 1280;
                    final isCompactTablet = width >= 600 && width < 960;
                    final isMobile = width < 600;
                    _lastLayoutIsMobile = isMobile;
                    if (!isMobile) {
                      _pendingMobileSettingsCategory = null;
                    }

                    final isDesktopWithSidebar =
                        isWideDesktop || isStandardDesktop;
                    final showPersistentSidebar =
                        isDesktopWithSidebar &&
                        !widget.workspace.sidebarCollapsed;
                    final showExpandSidebarButton =
                        isDesktopWithSidebar &&
                        widget.workspace.sidebarCollapsed;
                    final railWidth = isCompactTablet ? 52.0 : 60.0;
                    final sidebarWidth = isWideDesktop ? 260.0 : 232.0;

                    final lifecycle = widget.workspace.lifecycle;
                    final useImmersiveChrome =
                        !isMobile && lifecycle.useImmersiveWindowChrome;
                    final showTrailingCaptionButtons =
                        useImmersiveChrome &&
                        lifecycle.showTrailingWindowCaptionButtons;
                    final trailingCaptionInset = showTrailingCaptionButtons
                        ? kBlinkWindowCaptionWidth
                        : 0.0;
                    final leadingTrafficLightInset =
                        useImmersiveChrome &&
                            lifecycle.usesLeadingSystemWindowControls
                        ? kBlinkMacTrafficLightTopInset
                        : 0.0;

                    final showGlobalSyncBanner =
                        BlinkSyncStatusCapsule.shouldShowGlobalBanner(
                          widget.workspace.sync.uiStatus,
                        );
                    final showBannerMessage =
                        widget.workspace.bannerMessage != null;
                    final showVaultErrorBanner =
                        widget.workspace.vaultErrorMessage != null &&
                        (widget.workspace.destination !=
                                BlinkNavDestination.settings ||
                            widget.workspace.selectedSettingsCategory !=
                                SettingsCategory.storage);
                    final hasTopGlobalBanner =
                        showGlobalSyncBanner ||
                        showBannerMessage ||
                        showVaultErrorBanner;

                    final syncBannerAtTop = showGlobalSyncBanner;
                    final statusBannerAtTop =
                        !showGlobalSyncBanner && showBannerMessage;
                    final vaultErrorBannerAtTop =
                        !showGlobalSyncBanner &&
                        !showBannerMessage &&
                        showVaultErrorBanner;

                    final onStartDrag = useImmersiveChrome
                        ? () => unawaited(lifecycle.startWindowDrag())
                        : null;
                    final onToggleMaximize = useImmersiveChrome
                        ? () => unawaited(lifecycle.toggleMaximizeWindow())
                        : null;
                    final onShowSystemMenu = useImmersiveChrome
                        ? (Offset position) => unawaited(
                            lifecycle.showWindowSystemMenu(position),
                          )
                        : null;

                    final activePage = _buildActivePage(
                      isMobile: isMobile,
                      isCompactTablet: isCompactTablet,
                      showPersistentSidebar: showPersistentSidebar,
                      showExpandSidebarButton: showExpandSidebarButton,
                    );

                    final workspaceContent = Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        if (showGlobalSyncBanner)
                          BlinkSyncStatusCapsule(
                            sync: widget.workspace.sync,
                            compact: isMobile,
                            trailingChromeInset: syncBannerAtTop
                                ? trailingCaptionInset
                                : 0.0,
                            enableWindowDrag:
                                syncBannerAtTop && useImmersiveChrome,
                            onOpenConflicts: () =>
                                unawaited(_openSyncConflictDialog()),
                            onOpenSyncSettings: () =>
                                _openSettingsCategory(SettingsCategory.sync),
                          ),
                        if (showBannerMessage)
                          _StatusBanner(
                            message: widget.workspace.bannerMessage!,
                            isError: widget.workspace.bannerIsError,
                            onDismiss: widget.workspace.clearBanner,
                            trailingChromeInset: statusBannerAtTop
                                ? trailingCaptionInset
                                : 0.0,
                            enableWindowDrag:
                                statusBannerAtTop && useImmersiveChrome,
                          ),
                        if (showVaultErrorBanner)
                          _StatusBanner(
                            message: widget.workspace.vaultErrorMessage!,
                            isError: true,
                            actionLabel: '前往设置',
                            onAction: () =>
                                _openSettingsCategory(SettingsCategory.storage),
                            onDismiss: widget.workspace.clearVaultError,
                            trailingChromeInset: vaultErrorBannerAtTop
                                ? trailingCaptionInset
                                : 0.0,
                            enableWindowDrag:
                                vaultErrorBannerAtTop && useImmersiveChrome,
                          ),
                        Expanded(
                          child:
                              hasTopGlobalBanner && showTrailingCaptionButtons
                              ? BlinkWindowChromeScope(
                                  enabled: useImmersiveChrome,
                                  trailingCaptionInset: 0.0,
                                  onStartDrag: onStartDrag,
                                  onToggleMaximize: onToggleMaximize,
                                  onShowSystemMenu: onShowSystemMenu,
                                  child: activePage,
                                )
                              : activePage,
                        ),
                      ],
                    );

                    return BlinkWindowChromeScope(
                      enabled: useImmersiveChrome,
                      trailingCaptionInset: trailingCaptionInset,
                      leadingTrafficLightInset: leadingTrafficLightInset,
                      onStartDrag: onStartDrag,
                      onToggleMaximize: onToggleMaximize,
                      onShowSystemMenu: onShowSystemMenu,
                      onMaximizeButtonBoundsChanged: showTrailingCaptionButtons
                          ? lifecycle.updateMaximizeButtonBounds
                          : null,
                      child: Scaffold(
                        key: _scaffoldKey,
                        backgroundColor: tokens.canvas,
                        drawer: (isCompactTablet || isMobile)
                            ? Drawer(
                                backgroundColor: tokens.sidebar,
                                surfaceTintColor: Colors.transparent,
                                child: SafeArea(
                                  child: _buildContextualSidebar(
                                    isDrawer: true,
                                  ),
                                ),
                              )
                            : null,
                        bottomNavigationBar:
                            isMobile &&
                                MediaQuery.viewInsetsOf(context).bottom == 0
                            ? _buildMobileBottomBar(tokens)
                            : null,
                        body: SafeArea(
                          top: isMobile,
                          bottom: false,
                          child: Stack(
                            children: <Widget>[
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: <Widget>[
                                  if (!isMobile) ...<Widget>[
                                    _buildNavigationRail(
                                      tokens,
                                      railWidth,
                                      isCompactTablet: isCompactTablet,
                                      leadingTrafficLightInset:
                                          leadingTrafficLightInset,
                                    ),
                                    VerticalDivider(
                                      key: const Key('pane_divider_rail'),
                                      width: 1,
                                      thickness: 1,
                                      color: tokens.borderHairline,
                                    ),
                                  ],
                                  if (showPersistentSidebar) ...<Widget>[
                                    SizedBox(
                                      key: const Key('resource_sidebar_pane'),
                                      width: sidebarWidth,
                                      child: ColoredBox(
                                        color: tokens.sidebar,
                                        child: _buildContextualSidebar(
                                          isDrawer: false,
                                        ),
                                      ),
                                    ),
                                    VerticalDivider(
                                      key: const Key('pane_divider_sidebar'),
                                      width: 1,
                                      thickness: 1,
                                      color: tokens.borderHairline,
                                    ),
                                  ],
                                  Expanded(child: workspaceContent),
                                ],
                              ),
                              if (showTrailingCaptionButtons)
                                Positioned(
                                  top: 0,
                                  right: 0,
                                  height: kBlinkWindowChromeHeaderHeight,
                                  child: BlinkWindowCaptionButtons(
                                    isMaximized: lifecycle.isWindowMaximized,
                                    onMinimize: () =>
                                        unawaited(lifecycle.minimizeWindow()),
                                    onToggleMaximize: () => unawaited(
                                      lifecycle.toggleMaximizeWindow(),
                                    ),
                                    onClose: () => unawaited(
                                      lifecycle.handleCloseButtonPressed(),
                                    ),
                                  ),
                                ),
                              if (widget.workspace.fileWorkspace.activeToast !=
                                  null)
                                Positioned(
                                  left: 0,
                                  right: 0,
                                  bottom: 18,
                                  child: Center(
                                    child: _FileActionToastBar(
                                      toast: widget
                                          .workspace
                                          .fileWorkspace
                                          .activeToast!,
                                      onDismiss: widget
                                          .workspace
                                          .fileWorkspace
                                          .clearToast,
                                    ),
                                  ),
                                ),
                              if (widget
                                  .workspace
                                  .fileWorkspace
                                  .quickCaptureOpen)
                                BlinkQuickCaptureOverlay(
                                  workspace: widget.workspace,
                                  onClose: widget
                                      .workspace
                                      .fileWorkspace
                                      .closeQuickCapture,
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContextualSidebar({required bool isDrawer}) {
    void closeDrawerIfNeeded() {
      if (isDrawer) {
        _scaffoldKey.currentState?.closeDrawer();
      }
    }

    final onCollapse = isDrawer
        ? null
        : () => widget.workspace.setSidebarCollapsed(true);

    final isFileNative = widget.workspace.isFileNativeMode;

    switch (widget.workspace.destination) {
      case BlinkNavDestination.explorer:
        return BlinkFileExplorerSidebar(
          workspace: widget.workspace,
          externalChanges: _externalChangesController,
          isDrawer: isDrawer,
          onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
          onCollapse: onCollapse,
          onOpenExternalChanges: () {
            closeDrawerIfNeeded();
            unawaited(_openExternalChangesPanel());
          },
          onOpenHistory: (file) {
            closeDrawerIfNeeded();
            unawaited(_openFileHistoryPanel(file));
          },
          onOpenMigration: () {
            closeDrawerIfNeeded();
            unawaited(_openMigrationDialog());
          },
          onManageVaults: () {
            closeDrawerIfNeeded();
            _openSettingsCategory(SettingsCategory.storage);
          },
        );
      case BlinkNavDestination.memos:
        if (isFileNative) {
          return BlinkFileMemosSidebar(
            workspace: widget.workspace,
            isDrawer: isDrawer,
            onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
            onCollapse: onCollapse,
          );
        }
        return BlinkMemosSidebar(
          workspace: widget.workspace,
          isDrawer: isDrawer,
          onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
          onCollapse: onCollapse,
        );
      case BlinkNavDestination.notes:
        if (isFileNative) {
          return BlinkFileNotesSidebar(
            workspace: widget.workspace,
            isDrawer: isDrawer,
            onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
            onCollapse: onCollapse,
          );
        }
        return BlinkNotesSidebar(
          workspace: widget.workspace,
          isDrawer: isDrawer,
          onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
          onCollapse: onCollapse,
        );
      case BlinkNavDestination.tasks:
        if (isFileNative || widget.workspace.registeredVaults.length > 1) {
          return BlinkFileTasksSidebar(
            workspace: widget.workspace,
            isDrawer: isDrawer,
            onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
            onCollapse: onCollapse,
          );
        }
        return BlinkTasksSidebar(
          controller: _tasksController,
          isDrawer: isDrawer,
          onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
          onCollapse: onCollapse,
        );
      case BlinkNavDestination.files:
        if (isFileNative) {
          return BlinkFileMediaSidebar(
            workspace: widget.workspace,
            isDrawer: isDrawer,
            onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
            onCollapse: onCollapse,
          );
        }
        return BlinkFilesSidebar(
          workspace: widget.workspace,
          controller: _filesController,
          isDrawer: isDrawer,
          onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
          onCollapse: onCollapse,
        );
      case BlinkNavDestination.settings:
        return BlinkSettingsSidebar(
          workspace: widget.workspace,
          isDrawer: isDrawer,
          onItemSelected: isDrawer ? closeDrawerIfNeeded : null,
          onCollapse: onCollapse,
        );
    }
  }

  Widget _buildNavigationRail(
    BlinkColorTokens tokens,
    double width, {
    required bool isCompactTablet,
    required double leadingTrafficLightInset,
  }) {
    final active = widget.workspace.destination;
    final itemWidth = width - (isCompactTablet ? 8 : 10);

    Widget railIconAction({
      required Key itemKey,
      required IconData icon,
      required String tooltip,
      required VoidCallback onTap,
      bool selected = false,
    }) {
      return Tooltip(
        message: tooltip,
        child: InkWell(
          key: itemKey,
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Container(
            width: itemWidth,
            height: 36,
            margin: const EdgeInsets.symmetric(vertical: 2),
            decoration: BoxDecoration(
              color: selected ? tokens.accentSubtle : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              icon,
              size: 19,
              color: selected ? tokens.accentPrimary : tokens.textSecondary,
            ),
          ),
        ),
      );
    }

    Widget railDestination({
      required Key itemKey,
      required BlinkNavDestination destination,
      required IconData icon,
      required String label,
    }) {
      final selected = active == destination;
      final fg = selected ? tokens.accentPrimary : tokens.textSecondary;
      return Tooltip(
        message: label,
        child: InkWell(
          key: itemKey,
          borderRadius: BorderRadius.circular(8),
          onTap: () {
            if (destination == BlinkNavDestination.settings) {
              _suppressNextMobileSettingsAutoOpen = true;
            }
            widget.workspace.setDestination(destination);
          },
          child: Container(
            width: itemWidth,
            padding: const EdgeInsets.symmetric(vertical: 6),
            margin: const EdgeInsets.symmetric(vertical: 2),
            decoration: BoxDecoration(
              color: selected ? tokens.accentSubtle : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(icon, size: 19, color: fg),
                const SizedBox(height: 2),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: fg,
                  ).copyWith(fontSize: 10.5, height: 1.1),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      key: const Key('desktop_nav_rail'),
      width: width,
      color: tokens.sidebar,
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        children: <Widget>[
          BlinkWindowDragArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (leadingTrafficLightInset > 0)
                  SizedBox(height: leadingTrafficLightInset),
                const SizedBox(
                  height: kBlinkWindowChromeHeaderHeight,
                  width: double.infinity,
                  child: Center(
                    child: IgnorePointer(
                      child: BlinkBrandMark(
                        key: Key('rail_brand_mark'),
                        size: 28,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          if (isCompactTablet) ...<Widget>[
            railIconAction(
              itemKey: const Key('open_sidebar_drawer_button'),
              icon: Icons.menu_rounded,
              tooltip: '展开侧边栏',
              onTap: () => _scaffoldKey.currentState?.openDrawer(),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: SizedBox(
                width: 24,
                child: Divider(height: 1, color: tokens.borderHairline),
              ),
            ),
          ],
          railDestination(
            itemKey: const Key('nav_explorer'),
            destination: BlinkNavDestination.explorer,
            icon: Icons.folder_outlined,
            label: '文件',
          ),
          railDestination(
            itemKey: const Key('nav_memos'),
            destination: BlinkNavDestination.memos,
            icon: Icons.bolt_rounded,
            label: '小记',
          ),
          railDestination(
            itemKey: const Key('nav_notes'),
            destination: BlinkNavDestination.notes,
            icon: Icons.description_outlined,
            label: '笔记',
          ),
          railDestination(
            itemKey: const Key('nav_tasks'),
            destination: BlinkNavDestination.tasks,
            icon: Icons.check_circle_outline_rounded,
            label: '待办',
          ),
          railDestination(
            itemKey: const Key('nav_files'),
            destination: BlinkNavDestination.files,
            icon: Icons.perm_media_outlined,
            label: '媒体',
          ),
          const Spacer(),
          if (widget.workspace.requiresMigration ||
              _migrationStatus?.needsRecovery == true ||
              _migrationStatus?.rollbackEligibility?.eligible == true)
            _buildDesktopRailMigrationAction(
              tokens: tokens,
              itemWidth: itemWidth,
            ),
          railIconAction(
            itemKey: const Key('open_search_button'),
            icon: Icons.search_rounded,
            tooltip: '全局搜索 (Ctrl+K)',
            onTap: () => unawaited(_openSearchModal()),
          ),
          BlinkSyncRailDot(
            sync: widget.workspace.sync,
            onTap: () {
              if (widget.workspace.sync.openConflictCount > 0) {
                unawaited(_openSyncConflictDialog());
              } else {
                widget.workspace.openSettingsCategory(SettingsCategory.sync);
              }
            },
          ),
          railDestination(
            itemKey: const Key('nav_settings'),
            destination: BlinkNavDestination.settings,
            icon: Icons.settings_outlined,
            label: '设置',
          ),
        ],
      ),
    );
  }

  Widget _buildDesktopRailMigrationAction({
    required BlinkColorTokens tokens,
    required double itemWidth,
  }) {
    final needsRecovery = _migrationStatus?.needsRecovery == true;
    final isRollbackWindow =
        !widget.workspace.requiresMigration &&
        !needsRecovery &&
        _migrationStatus?.rollbackEligibility?.eligible == true;
    final tooltip = needsRecovery
        ? '恢复未完成的格式迁移'
        : isRollbackWindow
        ? '迁移 30 天回滚与旧档管理'
        : '升级为文件目录（format 2）';
    final dotColor = needsRecovery ? tokens.statusWarn : tokens.accentPrimary;

    return Tooltip(
      message: tooltip,
      child: InkWell(
        key: const Key('desktop_rail_migration_entry'),
        borderRadius: BorderRadius.circular(8),
        onTap: () => unawaited(_openMigrationDialog()),
        child: Container(
          width: itemWidth,
          height: 36,
          margin: const EdgeInsets.symmetric(vertical: 2),
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              Icon(
                needsRecovery
                    ? Icons.restore_rounded
                    : Icons.drive_file_move_outlined,
                size: 19,
                color: dotColor,
              ),
              Positioned(
                top: 6,
                right: 10,
                child: Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMobileBottomBar(BlinkColorTokens tokens) {
    final active = widget.workspace.destination;
    final useFileExplorerTab = !widget.workspace.isLegacyFormat1;

    Widget tab({
      required Key itemKey,
      required BlinkNavDestination destination,
      required IconData icon,
      required String label,
      bool? selectedOverride,
    }) {
      final selected = selectedOverride ?? (active == destination);
      final color = selected ? tokens.accentPrimary : tokens.textSecondary;
      return Expanded(
        child: InkWell(
          key: itemKey,
          onTap: () {
            if (destination == BlinkNavDestination.notes) {
              widget.workspace.clearPendingMobileNoteOpen();
            }
            if (destination == BlinkNavDestination.settings) {
              _suppressNextMobileSettingsAutoOpen = true;
            }
            widget.workspace.setDestination(destination);
          },
          child: SizedBox(
            height: 52,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                Icon(icon, size: 20, color: color),
                const SizedBox(height: 2),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: BlinkTypography.metaLabel(tokens, color: color),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return SafeArea(
      top: false,
      child: Container(
        key: const Key('mobile_bottom_nav'),
        decoration: BoxDecoration(
          color: tokens.sidebar,
          border: Border(
            top: BorderSide(color: tokens.borderHairline, width: 1),
          ),
        ),
        child: Row(
          children: <Widget>[
            tab(
              itemKey: const Key('nav_memos'),
              destination: BlinkNavDestination.memos,
              icon: Icons.bolt_rounded,
              label: '小记',
            ),
            if (useFileExplorerTab)
              tab(
                itemKey: const Key('nav_explorer'),
                destination: BlinkNavDestination.explorer,
                icon: Icons.folder_outlined,
                label: '文件',
                selectedOverride:
                    active == BlinkNavDestination.explorer ||
                    active == BlinkNavDestination.notes,
              )
            else
              tab(
                itemKey: const Key('nav_notes'),
                destination: BlinkNavDestination.notes,
                icon: Icons.description_outlined,
                label: '笔记',
                selectedOverride:
                    active == BlinkNavDestination.notes ||
                    active == BlinkNavDestination.explorer,
              ),
            tab(
              itemKey: const Key('nav_tasks'),
              destination: BlinkNavDestination.tasks,
              icon: Icons.check_circle_outline_rounded,
              label: '待办',
            ),
            tab(
              itemKey: const Key('nav_settings'),
              destination: BlinkNavDestination.settings,
              icon: Icons.settings_outlined,
              label: '设置',
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildActivePage({
    required bool isMobile,
    required bool isCompactTablet,
    required bool showPersistentSidebar,
    required bool showExpandSidebarButton,
  }) {
    final openDrawer = (isMobile || isCompactTablet)
        ? () => _scaffoldKey.currentState?.openDrawer()
        : null;
    void expandSidebar() => widget.workspace.setSidebarCollapsed(false);
    void openSearch() => unawaited(_openSearchModal());

    final isFileNative = widget.workspace.isFileNativeMode;

    switch (widget.workspace.destination) {
      case BlinkNavDestination.explorer:
        if (!isFileNative) {
          final legacyPage = BlinkLegacyExplorerPage(
            workspace: widget.workspace,
            onExpandSidebar: expandSidebar,
            showExpandSidebarButton: showExpandSidebarButton,
          );
          if (isMobile ||
              (!widget.workspace.requiresMigration &&
                  _migrationStatus?.needsRecovery != true)) {
            return legacyPage;
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(child: legacyPage),
              _DesktopLegacyMigrationBar(
                needsRecovery: _migrationStatus?.needsRecovery == true,
                onOpenMigration: () => unawaited(_openMigrationDialog()),
              ),
            ],
          );
        }
        if (isMobile) {
          return BlinkMobileFilesPage(
            workspace: widget.workspace,
            onOpenSearch: openSearch,
            onManageVaults: () =>
                _openSettingsCategory(SettingsCategory.storage),
          );
        }
        return BlinkFileTabWorkbench(
          workspace: widget.workspace,
          onExpandSidebar: expandSidebar,
          showExpandSidebarButton: showExpandSidebarButton,
          onNewNote: _flushAndCreateNote,
          onOpenHistory: (file) => unawaited(_openFileHistoryPanel(file)),
        );
      case BlinkNavDestination.memos:
        if (isFileNative) {
          return BlinkFileMemosPage(
            workspace: widget.workspace,
            isMobile: isMobile,
            onOpenDrawer: openDrawer,
            onExpandSidebar: expandSidebar,
            showExpandSidebarButton: showExpandSidebarButton,
            onOpenSearch: openSearch,
            composerFocusNode: _memoComposerFocusNode,
          );
        }
        return BlinkMemosPage(
          workspace: widget.workspace,
          isMobile: isMobile,
          onOpenDrawer: openDrawer,
          onExpandSidebar: expandSidebar,
          showExpandSidebarButton: showExpandSidebarButton,
          onOpenSearch: openSearch,
          composerFocusNode: _memoComposerFocusNode,
          editor: _memoEditorController,
        );
      case BlinkNavDestination.notes:
        if (isFileNative) {
          if (isMobile) {
            return BlinkMobileFilesPage(
              workspace: widget.workspace,
              onOpenSearch: openSearch,
              onManageVaults: () =>
                  _openSettingsCategory(SettingsCategory.storage),
            );
          }
          return BlinkFileTabWorkbench(
            workspace: widget.workspace,
            onExpandSidebar: expandSidebar,
            showExpandSidebarButton: showExpandSidebarButton,
            onNewNote: _flushAndCreateNote,
            onOpenHistory: (file) => unawaited(_openFileHistoryPanel(file)),
          );
        }
        return BlinkNotesPage(
          workspace: widget.workspace,
          isMobile: isMobile,
          onOpenDrawer: openDrawer,
          onExpandSidebar: expandSidebar,
          showExpandSidebarButton: showExpandSidebarButton,
          onOpenSearch: openSearch,
        );
      case BlinkNavDestination.tasks:
        if (isFileNative || widget.workspace.registeredVaults.length > 1) {
          return BlinkFileTasksPage(
            workspace: widget.workspace,
            isMobile: isMobile,
            onOpenDrawer: openDrawer,
            onExpandSidebar: expandSidebar,
            showExpandSidebarButton: showExpandSidebarButton,
          );
        }
        return BlinkTasksPage(
          controller: _tasksController,
          workspace: widget.workspace,
          onJumpToEntry: (entryId) => unawaited(_jumpToEntryId(entryId)),
          showInlineFilters: !showPersistentSidebar,
          isMobile: isMobile,
          onOpenDrawer: openDrawer,
          onOpenSearch: openSearch,
          onExpandSidebar: expandSidebar,
          showExpandSidebarButton: showExpandSidebarButton,
        );
      case BlinkNavDestination.files:
        if (isFileNative) {
          return BlinkFileMediaPage(
            workspace: widget.workspace,
            isMobile: isMobile,
            onOpenDrawer: openDrawer,
            onExpandSidebar: expandSidebar,
            showExpandSidebarButton: showExpandSidebarButton,
          );
        }
        return BlinkFilesPage(
          workspace: widget.workspace,
          controller: _filesController,
          onAttachToNewEntry: (blob) => unawaited(_attachBlobToNewNote(blob)),
          showInlineFilters: !showPersistentSidebar,
          isMobile: isMobile,
          onOpenDrawer: openDrawer,
          onExpandSidebar: expandSidebar,
          showExpandSidebarButton: showExpandSidebarButton,
        );
      case BlinkNavDestination.settings:
        return BlinkSettingsPage(
          workspace: widget.workspace,
          isMobile: isMobile,
          showCompactCategorySwitcher: isCompactTablet,
          onOpenDrawer: isCompactTablet ? openDrawer : null,
          onExpandSidebar: expandSidebar,
          showExpandSidebarButton: showExpandSidebarButton,
          initialMobileCategoryToOpen: isMobile
              ? _pendingMobileSettingsCategory
              : null,
          initialMobileCategoryNonce: _mobileSettingsDeepLinkNonce,
          onMobileCategoryOpened: () {
            _pendingMobileSettingsCategory = null;
          },
        );
    }
  }
}

class _DesktopLegacyMigrationBar extends StatelessWidget {
  const _DesktopLegacyMigrationBar({
    required this.needsRecovery,
    required this.onOpenMigration,
  });

  final bool needsRecovery;
  final VoidCallback onOpenMigration;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final accent = needsRecovery ? tokens.statusWarn : tokens.accentPrimary;
    final bg = needsRecovery ? tokens.statusWarnSubtle : tokens.accentSubtle;

    return Container(
      key: const Key('desktop_legacy_explorer_migration_bar'),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            needsRecovery
                ? Icons.restore_rounded
                : Icons.drive_file_move_outlined,
            size: 18,
            color: accent,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              needsRecovery
                  ? '检测到未完成的数据文件夹格式迁移任务，点击立即恢复到一致状态。'
                  : '可一键演练并升级为文件即正本目录（format 2），默认先完整备份且 30 天内支持无损恢复。',
              style: BlinkTypography.metaLabel(tokens, color: accent),
            ),
          ),
          const SizedBox(width: 12),
          FilledButton(
            key: const Key('desktop_legacy_explorer_open_migration_button'),
            onPressed: onOpenMigration,
            child: Text(needsRecovery ? '立即恢复迁移' : '升级为文件目录'),
          ),
        ],
      ),
    );
  }
}

class _FileActionToastBar extends StatelessWidget {
  const _FileActionToastBar({required this.toast, required this.onDismiss});

  final FileActionToast toast;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Material(
      key: const Key('file_action_toast'),
      color: tokens.canvas,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: toast.isError ? tokens.statusErr : tokens.borderHairline,
          width: 1,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              toast.isError
                  ? Icons.error_outline_rounded
                  : Icons.check_circle_outline_rounded,
              size: 16,
              color: toast.isError ? tokens.statusErr : tokens.accentPrimary,
            ),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: Text(
                toast.message,
                key: const Key('file_action_toast_message'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: BlinkTypography.controlLabel(tokens),
              ),
            ),
            if (toast.actionLabel != null &&
                toast.onAction != null) ...<Widget>[
              const SizedBox(width: 8),
              TextButton(
                key: const Key('file_action_toast_action'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: () {
                  final fn = toast.onAction;
                  onDismiss();
                  if (fn != null) {
                    unawaited(fn());
                  }
                },
                child: Text(toast.actionLabel!),
              ),
            ],
            IconButton(
              key: const Key('file_action_toast_dismiss'),
              tooltip: '关闭',
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
              onPressed: onDismiss,
              icon: Icon(
                Icons.close_rounded,
                size: 15,
                color: tokens.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({
    required this.message,
    required this.isError,
    required this.onDismiss,
    this.actionLabel,
    this.onAction,
    this.trailingChromeInset = 0.0,
    this.enableWindowDrag = false,
  });

  final String message;
  final bool isError;
  final VoidCallback onDismiss;
  final String? actionLabel;
  final VoidCallback? onAction;
  final double trailingChromeInset;
  final bool enableWindowDrag;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final bg = isError ? tokens.statusErrSubtle : tokens.accentSubtle;
    final fg = isError ? tokens.statusErr : tokens.accentPrimary;

    return Container(
      constraints: BoxConstraints(
        minHeight: trailingChromeInset > 0 ? kBlinkWindowChromeHeaderHeight : 0,
      ),
      decoration: BoxDecoration(
        color: bg,
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: BlinkWindowDragArea(
        enabled: enableWindowDrag,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            8,
            trailingChromeInset > 0 ? 8 + trailingChromeInset : 16,
            8,
          ),
          child: Row(
            children: <Widget>[
              IgnorePointer(
                child: Icon(
                  isError
                      ? Icons.error_outline_rounded
                      : Icons.info_outline_rounded,
                  size: 16,
                  color: fg,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: IgnorePointer(
                  child: Text(
                    message,
                    style: BlinkTypography.metaLabel(tokens, color: fg),
                  ),
                ),
              ),
              if (actionLabel != null && onAction != null)
                TextButton(onPressed: onAction, child: Text(actionLabel!)),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '关闭提示',
                onPressed: onDismiss,
                icon: Icon(Icons.close_rounded, size: 16, color: fg),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
