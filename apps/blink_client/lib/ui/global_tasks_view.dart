import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';
import 'package:blink_client/ui/mobile_fullscreen_opener_page.dart';
import 'package:blink_client/ui/vault_switcher_dialog.dart'
    show describeVaultUnavailableReason;

/// Resolves the ordered list of vaults to present in Tasks filter controls.
///
/// Always reflects [BlinkWorkspaceController.registeredVaults], and appends any
/// extra live target reported by [BlinkGlobalTasksController.vaultReports]
/// (for example when `BLINK_VAULT_DIR` locks the process to a directory outside
/// the persisted registry).
List<_VaultFilterItem> _resolveVaultFilterItems(
  BlinkWorkspaceController workspace,
  BlinkGlobalTasksController globalTasks,
) {
  final activeId = workspace.activeRegisteredVault?.id;
  final seenIds = <String>{};
  final items = <_VaultFilterItem>[];

  for (final entry in workspace.registeredVaults) {
    seenIds.add(entry.id);
    final report = globalTasks.reportForVault(entry.id);
    items.add(
      _VaultFilterItem(
        id: entry.id,
        displayName: entry.displayName,
        taskCount: globalTasks.totalTaskCountByVault[entry.id] ?? 0,
        isActive: entry.id == activeId,
        report: report,
      ),
    );
  }

  for (final report in globalTasks.vaultReports) {
    if (seenIds.add(report.targetId)) {
      items.add(
        _VaultFilterItem(
          id: report.targetId,
          displayName: report.displayName,
          taskCount: globalTasks.totalTaskCountByVault[report.targetId] ?? 0,
          isActive: report.targetId == '_active_override',
          report: report,
        ),
      );
    }
  }

  return items;
}

class _VaultFilterItem {
  const _VaultFilterItem({
    required this.id,
    required this.displayName,
    required this.taskCount,
    required this.isActive,
    required this.report,
  });

  final String id;
  final String displayName;
  final int taskCount;
  final bool isActive;
  final VaultTaskReport? report;

  bool get isUnavailable => report != null && !report!.isAvailable;
}

/// Cleans a controller error string to a concise, single-line Chinese message
/// so stack traces never leak into user-facing banners (`INV-11`).
String _sanitizeBannerError(String raw) {
  final firstLine = raw
      .split(RegExp(r'[\r\n]+'))
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty, orElse: () => '');
  if (firstLine.isEmpty) {
    return '待办同步或读写出现异常，请刷新重试。';
  }
  final cleaned = firstLine
      .replaceAll(RegExp(r'（[a-z0-9_]+）'), '')
      .replaceAll(RegExp(r'\([a-z0-9_]+\)'), '')
      .trim();
  if (cleaned.length > 140) {
    return '${cleaned.substring(0, 140)}…';
  }
  return cleaned;
}

String _headingForStatusFilter(TaskStatus? status) {
  switch (status) {
    case null:
      return '待办';
    case TaskStatus.open:
      return '待完成';
    case TaskStatus.deferred:
      return '稍后处理';
    case TaskStatus.done:
      return '已完成';
    case TaskStatus.dropped:
      return '已取消';
  }
}

// =============================================================================
// Desktop / Drawer Global Tasks Sidebar (`BlinkGlobalTasksSidebar`)
// =============================================================================

/// Cross-vault global tasks sidebar (`docs/ui.md` §4.3) supporting:
/// 1. Data-folder filter (`全部数据文件夹` + each registered vault with counts,
///    active marker, and quiet `INV-11` unavailable dot + accessible tooltip)
/// 2. Status filter (`全部待办` / `待完成` / `稍后处理` / `已完成` / `已取消`)
/// 3. `仅看私密 (🔒)` combined toggle
class BlinkGlobalTasksSidebar extends StatelessWidget {
  const BlinkGlobalTasksSidebar({
    required this.workspace,
    this.isDrawer = false,
    this.onItemSelected,
    this.onCollapse,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final bool isDrawer;
  final VoidCallback? onItemSelected;
  final VoidCallback? onCollapse;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final globalTasks = workspace.globalTasks;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[workspace, globalTasks]),
      builder: (context, _) {
        final vaults = _resolveVaultFilterItems(workspace, globalTasks);
        final selectedVaultId = globalTasks.selectedVaultEntryId;
        final activeStatus = globalTasks.statusFilter;
        final privateOnly = globalTasks.privateOnly;
        final statusCounts = globalTasks.statusCounts;

        Widget sectionTitle(String text) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
          );
        }

        Widget vaultRow({
          required Key itemKey,
          required String label,
          required int count,
          required bool selected,
          required VoidCallback onTap,
          bool isAllRow = false,
          bool isActive = false,
          bool isUnavailable = false,
          String? unavailableReason,
          Key? unavailableDotKey,
        }) {
          final fg = selected ? tokens.accentPrimary : tokens.textPrimary;
          final iconColor = selected
              ? tokens.accentPrimary
              : isUnavailable
              ? tokens.statusWarn
              : tokens.textSecondary;

          return Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: InkWell(
              key: itemKey,
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                onTap();
                onItemSelected?.call();
              },
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: selected ? tokens.accentSubtle : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      isAllRow
                          ? Icons.folder_copy_outlined
                          : isUnavailable
                          ? Icons.folder_off_outlined
                          : Icons.folder_outlined,
                      size: 16,
                      color: iconColor,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BlinkTypography.controlLabel(tokens)
                            .copyWith(color: fg),
                      ),
                    ),
                    if (isActive) ...<Widget>[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: selected ? tokens.canvas : tokens.accentSubtle,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          '当前',
                          style: BlinkTypography.badge(
                            color: tokens.accentPrimary,
                          ).copyWith(fontSize: 10.5),
                        ),
                      ),
                    ],
                    if (isUnavailable && unavailableReason != null) ...<Widget>[
                      const SizedBox(width: 6),
                      Tooltip(
                        message: '不可用：$unavailableReason',
                        child: Semantics(
                          label: '不可用：$unavailableReason',
                          child: Container(
                            key: unavailableDotKey,
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: tokens.statusWarn,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    Text(
                      '$count',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: selected
                            ? tokens.accentPrimary
                            : tokens.textMuted,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        Widget statusRow({
          required Key itemKey,
          required TaskStatus? status,
          required IconData icon,
          required String label,
          required int count,
          Color? iconAccent,
        }) {
          final selected = activeStatus == status;
          final fg = selected ? tokens.accentPrimary : tokens.textPrimary;
          return Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: InkWell(
              key: itemKey,
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                globalTasks.setStatusFilter(status);
                onItemSelected?.call();
              },
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: selected ? tokens.accentSubtle : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      icon,
                      size: 16,
                      color: selected
                          ? tokens.accentPrimary
                          : (iconAccent ?? tokens.textSecondary),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BlinkTypography.controlLabel(tokens)
                            .copyWith(color: fg),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '$count',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: selected
                            ? tokens.accentPrimary
                            : tokens.textMuted,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        return Column(
          key: const Key('global_tasks_sidebar'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Container(
              height: kBlinkWindowChromeHeaderHeight,
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: tokens.borderHairline, width: 1),
                ),
              ),
              child: BlinkWindowDragArea(
                enabled: !isDrawer,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: IgnorePointer(
                          child: Text(
                            '待办',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: BlinkTypography.sectionHeading(tokens),
                          ),
                        ),
                      ),
                      if (!isDrawer && onCollapse != null)
                        IconButton(
                          key: const Key('tasks_sidebar_collapse_button'),
                          tooltip: '收起侧边栏 (Ctrl+\\)',
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 32,
                            minHeight: 32,
                          ),
                          onPressed: onCollapse,
                          icon: Icon(
                            Icons.keyboard_double_arrow_left_rounded,
                            size: 18,
                            color: tokens.textSecondary,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 14),
                children: <Widget>[
                  sectionTitle('数据文件夹'),
                  vaultRow(
                    itemKey: const Key('global_tasks_vault_all'),
                    label: '全部数据文件夹',
                    count: globalTasks.totalTaskCount,
                    selected: selectedVaultId == null,
                    isAllRow: true,
                    onTap: () => globalTasks.setVaultFilter(null),
                  ),
                  for (final vault in vaults)
                    vaultRow(
                      itemKey: Key('global_tasks_vault_${vault.id}'),
                      label: vault.displayName,
                      count: vault.taskCount,
                      selected: selectedVaultId == vault.id,
                      isActive: vault.isActive,
                      isUnavailable: vault.isUnavailable,
                      unavailableReason: vault.isUnavailable
                          ? describeVaultUnavailableReason(vault.report)
                          : null,
                      unavailableDotKey: Key(
                        'global_tasks_vault_unavailable_${vault.id}',
                      ),
                      onTap: () => globalTasks.setVaultFilter(vault.id),
                    ),
                  const SizedBox(height: 10),
                  Divider(height: 1, color: tokens.borderHairline),
                  const SizedBox(height: 10),
                  sectionTitle('状态筛选'),
                  statusRow(
                    itemKey: const Key('global_tasks_status_all'),
                    status: null,
                    icon: Icons.checklist_rounded,
                    label: '全部待办',
                    count: globalTasks.totalInSelectedVaultScope,
                  ),
                  statusRow(
                    itemKey: const Key('global_tasks_status_open'),
                    status: TaskStatus.open,
                    icon: Icons.radio_button_unchecked_rounded,
                    label: '待完成',
                    count: statusCounts[TaskStatus.open] ?? 0,
                  ),
                  statusRow(
                    itemKey: const Key('global_tasks_status_deferred'),
                    status: TaskStatus.deferred,
                    icon: Icons.schedule_rounded,
                    label: '稍后处理',
                    count: statusCounts[TaskStatus.deferred] ?? 0,
                    iconAccent: tokens.statusWarn,
                  ),
                  statusRow(
                    itemKey: const Key('global_tasks_status_done'),
                    status: TaskStatus.done,
                    icon: Icons.check_circle_outline_rounded,
                    label: '已完成',
                    count: statusCounts[TaskStatus.done] ?? 0,
                    iconAccent: tokens.statusOk,
                  ),
                  statusRow(
                    itemKey: const Key('global_tasks_status_dropped'),
                    status: TaskStatus.dropped,
                    icon: Icons.remove_circle_outline_rounded,
                    label: '已取消',
                    count: statusCounts[TaskStatus.dropped] ?? 0,
                  ),
                  const SizedBox(height: 10),
                  Divider(height: 1, color: tokens.borderHairline),
                  const SizedBox(height: 8),
                  InkWell(
                    key: const Key('global_tasks_private_only'),
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => globalTasks.setPrivateOnly(!privateOnly),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: privateOnly
                            ? tokens.privacySubtle
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: <Widget>[
                          Icon(
                            Icons.lock_outline_rounded,
                            size: 16,
                            color: privateOnly
                                ? tokens.privacyPrivate
                                : tokens.textSecondary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '仅看私密 (🔒)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: BlinkTypography.controlLabel(tokens)
                                  .copyWith(
                                    color: privateOnly
                                        ? tokens.privacyPrivate
                                        : tokens.textPrimary,
                                  ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '${globalTasks.privateCountInSelectedVaultScope}',
                            style:
                                BlinkTypography.metaLabel(
                                  tokens,
                                  color: privateOnly
                                      ? tokens.privacyPrivate
                                      : tokens.textMuted,
                                ).copyWith(
                                  fontFeatures: BlinkTypography.tabularFigures,
                                ),
                          ),
                          const SizedBox(width: 6),
                          SizedBox(
                            height: 24,
                            child: Switch.adaptive(
                              value: privateOnly,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                              onChanged: globalTasks.setPrivateOnly,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

// =============================================================================
// Desktop + Mobile Global Tasks Main Panel (`BlinkGlobalTasksPage`)
// =============================================================================

/// Cross-vault global tasks main view (`docs/ui.md` §4.3) aggregating tasks
/// across all registered accessible vaults with honest `INV-11` unavailable
/// banners, two-way cross-vault checkbox writeback, and source-note line jump.
class BlinkGlobalTasksPage extends StatefulWidget {
  const BlinkGlobalTasksPage({
    required this.workspace,
    this.isMobile = false,
    this.onOpenDrawer,
    this.onExpandSidebar,
    this.showExpandSidebarButton = false,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final bool isMobile;
  final VoidCallback? onOpenDrawer;
  final VoidCallback? onExpandSidebar;
  final bool showExpandSidebarButton;

  @override
  State<BlinkGlobalTasksPage> createState() => _BlinkGlobalTasksPageState();
}

class _BlinkGlobalTasksPageState extends State<BlinkGlobalTasksPage> {
  final Set<String> _busyTaskKeys = <String>{};
  bool _jumpInFlight = false;

  @override
  void initState() {
    super.initState();
    _scheduleInitialLoadIfNeeded();
  }

  @override
  void didUpdateWidget(covariant BlinkGlobalTasksPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.workspace, widget.workspace)) {
      _scheduleInitialLoadIfNeeded();
    }
  }

  void _scheduleInitialLoadIfNeeded() {
    final gt = widget.workspace.globalTasks;
    if (gt.vaultReports.isEmpty &&
        !gt.isLoading &&
        (widget.workspace.registeredVaults.isNotEmpty ||
            widget.workspace.hasOpenVault)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        final controller = widget.workspace.globalTasks;
        if (controller.vaultReports.isEmpty && !controller.isLoading) {
          unawaited(controller.refresh());
        }
      });
    }
  }

  void _showSnackBar(String message, {bool isError = false}) {
    if (!mounted) {
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) {
      return;
    }
    final tokens = BlinkColorTokens.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: BlinkTypography.body(
            tokens,
            color: isError ? tokens.statusErr : tokens.textPrimary,
          ),
        ),
        backgroundColor: tokens.sidebar,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
            color: isError ? tokens.statusErr : tokens.borderHairline,
            width: 1,
          ),
        ),
      ),
    );
  }

  Future<void> _handleToggleOpenDone(GlobalVaultTask task) async {
    final key = task.globalKey;
    if (!_busyTaskKeys.add(key)) {
      return;
    }
    try {
      await widget.workspace.globalTasks.toggleOpenDone(task);
    } finally {
      _busyTaskKeys.remove(key);
    }
  }

  Future<void> _handleChangeStatus(
    GlobalVaultTask task,
    TaskStatus nextStatus,
  ) async {
    final key = task.globalKey;
    if (!_busyTaskKeys.add(key)) {
      return;
    }
    try {
      await widget.workspace.globalTasks.toggleTaskStatus(task, nextStatus);
    } finally {
      _busyTaskKeys.remove(key);
    }
  }

  Future<void> _handleJumpToTaskSource(GlobalVaultTask task) async {
    if (_jumpInFlight) {
      return;
    }
    _jumpInFlight = true;
    try {
      final result = await widget.workspace.jumpToTaskSource(
        task,
        openInDesktopWorkspace: !widget.isMobile,
      );
      if (!mounted) {
        return;
      }
      if (!result.success) {
        _showSnackBar(
          result.errorMessage ?? '无法打开该待办对应的源笔记，请刷新后重试。',
          isError: true,
        );
        return;
      }
      if (widget.isMobile) {
        if (result.file != null) {
          await Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) => BlinkMobileFullscreenOpenerPage(
                workspace: widget.workspace,
                initialFileId: result.file!.fileId,
                initialLineIndex: result.lineIndex,
              ),
            ),
          );
          if (mounted) {
            widget.workspace.globalTasks.scheduleRefresh();
          }
        } else if (result.legacyEntryId != null &&
            result.legacyEntryId!.isNotEmpty) {
          await widget.workspace.openEntryById(result.legacyEntryId!);
        }
      }
    } finally {
      _jumpInFlight = false;
    }
  }

  Future<void> _handleRevealInTree(GlobalVaultTask task) async {
    final relPath = task.osRelPath ?? task.relPath;
    if (relPath == null || relPath.isEmpty || !task.isFormat2) {
      return;
    }
    if (_jumpInFlight) {
      return;
    }
    _jumpInFlight = true;
    try {
      final activeFv = widget.workspace.fileVault;
      final alreadyActive =
          activeFv != null &&
          activeFv.isOpen &&
          VaultDirectoryValidator.compareDirectoryPaths(
                activeFv.layout.root.path,
                task.vaultPath,
              ) ==
              VaultPathOverlapKind.samePath;

      if (!alreadyActive) {
        if (widget.workspace.isVaultSwitchingLocked) {
          _showSnackBar(
            widget.workspace.vaultSwitchLockReason ?? '当前已锁定数据文件夹，无法切换。',
            isError: true,
          );
          return;
        }
        final switched = await widget.workspace.switchToRegisteredVault(
          task.vaultTargetId,
        );
        if (!mounted) {
          return;
        }
        if (!switched) {
          _showSnackBar(
            widget.workspace.vaultErrorMessage ??
                '无法切换到数据文件夹「${task.vaultDisplayName}」。',
            isError: true,
          );
          return;
        }
      }
      widget.workspace.revealFileInExplorerTree(relPath);
    } finally {
      _jumpInFlight = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final globalTasks = widget.workspace.globalTasks;
    final trailingInset = widget.isMobile
        ? 0.0
        : BlinkWindowChromeScope.trailingInsetOf(context);
    final hPad = widget.isMobile ? 14.0 : 20.0;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[widget.workspace, globalTasks]),
      builder: (context, _) {
        final vaults = _resolveVaultFilterItems(widget.workspace, globalTasks);
        final selectedVaultId = globalTasks.selectedVaultEntryId;
        final selectedVaultItem = selectedVaultId == null
            ? null
            : vaults.cast<_VaultFilterItem?>().firstWhere(
                (v) => v?.id == selectedVaultId,
                orElse: () => null,
              );

        final filteredTasks = globalTasks.filteredTasks;
        final openTasks = globalTasks.tasksForStatus(TaskStatus.open);
        final deferredTasks = globalTasks.tasksForStatus(TaskStatus.deferred);
        final doneTasks = globalTasks.tasksForStatus(TaskStatus.done);
        final droppedTasks = globalTasks.tasksForStatus(TaskStatus.dropped);

        final rulesWarningVaults = globalTasks.vaultReports
            .where((r) => r.isAvailable && r.rulesLoadError != null)
            .toList(growable: false);
        final showWarningBanner =
            globalTasks.hasUnavailableVaults ||
            globalTasks.lastError != null ||
            rulesWarningVaults.isNotEmpty;

        return ColoredBox(
          key: const Key('global_tasks_page'),
          color: tokens.canvas,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildHeader(
                context,
                tokens,
                globalTasks: globalTasks,
                vaults: vaults,
                selectedVaultItem: selectedVaultItem,
                filteredCount: filteredTasks.length,
                hPad: hPad,
                trailingInset: trailingInset,
              ),
              if (showWarningBanner)
                _UnavailableVaultsBanner(
                  unavailableVaults: globalTasks.unavailableVaults,
                  rulesWarningVaults: rulesWarningVaults,
                  lastError: globalTasks.lastError,
                  isLoading: globalTasks.isLoading,
                  isMobile: widget.isMobile,
                  hPad: hPad,
                  onRefresh: () => unawaited(globalTasks.refresh(force: true)),
                  onOpenSettings: () => widget.workspace.openSettingsCategory(
                    SettingsCategory.storage,
                  ),
                ),
              Expanded(
                child: filteredTasks.isEmpty
                    ? _buildEmptyState(
                        tokens,
                        globalTasks: globalTasks,
                        selectedVaultItem: selectedVaultItem,
                      )
                    : SingleChildScrollView(
                        padding: EdgeInsets.all(hPad),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 780),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: <Widget>[
                                if (openTasks.isNotEmpty)
                                  _GlobalTaskGroupSection(
                                    sectionKey: const Key(
                                      'global_tasks_group_open',
                                    ),
                                    title: '待完成（${openTasks.length}）',
                                    tasks: openTasks,
                                    isMobile: widget.isMobile,
                                    onToggleOpenDone: _handleToggleOpenDone,
                                    onChangeStatus: _handleChangeStatus,
                                    onJumpToSource: _handleJumpToTaskSource,
                                    onRevealInTree: _handleRevealInTree,
                                  ),
                                if (deferredTasks.isNotEmpty)
                                  _GlobalTaskGroupSection(
                                    sectionKey: const Key(
                                      'global_tasks_group_deferred',
                                    ),
                                    title: '稍后处理（${deferredTasks.length}）',
                                    tasks: deferredTasks,
                                    isMobile: widget.isMobile,
                                    onToggleOpenDone: _handleToggleOpenDone,
                                    onChangeStatus: _handleChangeStatus,
                                    onJumpToSource: _handleJumpToTaskSource,
                                    onRevealInTree: _handleRevealInTree,
                                  ),
                                if (doneTasks.isNotEmpty)
                                  _GlobalTaskGroupSection(
                                    sectionKey: const Key(
                                      'global_tasks_group_done',
                                    ),
                                    title: '已完成（${doneTasks.length}）',
                                    tasks: doneTasks,
                                    isMobile: widget.isMobile,
                                    onToggleOpenDone: _handleToggleOpenDone,
                                    onChangeStatus: _handleChangeStatus,
                                    onJumpToSource: _handleJumpToTaskSource,
                                    onRevealInTree: _handleRevealInTree,
                                  ),
                                if (droppedTasks.isNotEmpty)
                                  _GlobalTaskGroupSection(
                                    sectionKey: const Key(
                                      'global_tasks_group_dropped',
                                    ),
                                    title: '已取消（${droppedTasks.length}）',
                                    tasks: droppedTasks,
                                    isMobile: widget.isMobile,
                                    onToggleOpenDone: _handleToggleOpenDone,
                                    onChangeStatus: _handleChangeStatus,
                                    onJumpToSource: _handleJumpToTaskSource,
                                    onRevealInTree: _handleRevealInTree,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildHeader(
    BuildContext context,
    BlinkColorTokens tokens, {
    required BlinkGlobalTasksController globalTasks,
    required List<_VaultFilterItem> vaults,
    required _VaultFilterItem? selectedVaultItem,
    required int filteredCount,
    required double hPad,
    required double trailingInset,
  }) {
    final heading = _headingForStatusFilter(globalTasks.statusFilter);
    final subtitle = selectedVaultItem != null
        ? '仅看「${selectedVaultItem.displayName}」的待办，勾选自动写回源笔记'
        : '汇总全部已登记数据文件夹，勾选自动写回源笔记';

    return Container(
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          BlinkWindowDragArea(
            enabled: !widget.isMobile,
            child: Container(
              height: kBlinkWindowChromeHeaderHeight,
              padding: EdgeInsets.only(
                left: hPad,
                right: trailingInset > 0 ? 0 : (widget.isMobile ? 6 : 12),
              ),
              child: Row(
                children: <Widget>[
                  if (widget.showExpandSidebarButton &&
                      widget.onExpandSidebar != null) ...<Widget>[
                    IconButton(
                      key: const Key('tasks_sidebar_expand_button'),
                      tooltip: '展开侧边栏',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      onPressed: widget.onExpandSidebar,
                      icon: Icon(
                        Icons.view_sidebar_outlined,
                        size: 18,
                        color: tokens.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 6),
                  ] else if (!widget.isMobile &&
                      widget.onOpenDrawer != null) ...<Widget>[
                    IconButton(
                      key: const Key('tasks_drawer_open_button'),
                      tooltip: '筛选待办',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      onPressed: widget.onOpenDrawer,
                      icon: Icon(
                        Icons.menu_rounded,
                        size: 19,
                        color: tokens.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  IgnorePointer(
                    child: Text(
                      heading,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.heroHeading(tokens),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: tokens.sidebar,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: tokens.borderHairline,
                          width: 1,
                        ),
                      ),
                      child: Text(
                        '$filteredCount',
                        style:
                            BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.textSecondary,
                            ).copyWith(
                              fontFeatures: BlinkTypography.tabularFigures,
                            ),
                      ),
                    ),
                  ),
                  if (!widget.isMobile) ...<Widget>[
                    const SizedBox(width: 10),
                    Expanded(
                      child: IgnorePointer(
                        child: Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ] else
                    const Spacer(),
                  IconButton(
                    key: const Key('global_tasks_refresh_button'),
                    tooltip: globalTasks.isLoading ? '正在刷新…' : '刷新待办',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: BoxConstraints(
                      minWidth: widget.isMobile ? 44 : 32,
                      minHeight: widget.isMobile ? 44 : 32,
                    ),
                    onPressed: globalTasks.isLoading
                        ? null
                        : () => unawaited(globalTasks.refresh(force: true)),
                    icon: Icon(
                      Icons.refresh_rounded,
                      size: 18,
                      color: globalTasks.isLoading
                          ? tokens.textMuted
                          : tokens.textSecondary,
                    ),
                  ),
                  if (trailingInset > 0) SizedBox(width: trailingInset),
                ],
              ),
            ),
          ),
          if (widget.isMobile)
            _buildMobileFilterBars(
              tokens,
              globalTasks: globalTasks,
              vaults: vaults,
              hPad: hPad,
            ),
        ],
      ),
    );
  }

  Widget _buildMobileFilterBars(
    BlinkColorTokens tokens, {
    required BlinkGlobalTasksController globalTasks,
    required List<_VaultFilterItem> vaults,
    required double hPad,
  }) {
    final selectedVaultId = globalTasks.selectedVaultEntryId;
    final activeStatus = globalTasks.statusFilter;
    final privateOnly = globalTasks.privateOnly;
    final statusCounts = globalTasks.statusCounts;

    return Padding(
      padding: EdgeInsets.fromLTRB(0, 2, 0, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SingleChildScrollView(
            key: const Key('global_tasks_mobile_vault_bar'),
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.symmetric(horizontal: hPad),
            child: Row(
              children: <Widget>[
                _MobileFilterChip(
                  chipKey: const Key('global_tasks_mobile_vault_all'),
                  label: '全部数据文件夹',
                  count: globalTasks.totalTaskCount,
                  icon: Icons.folder_copy_outlined,
                  selected: selectedVaultId == null,
                  onTap: () => globalTasks.setVaultFilter(null),
                ),
                for (final vault in vaults) ...<Widget>[
                  const SizedBox(width: 6),
                  _MobileFilterChip(
                    chipKey: Key('global_tasks_mobile_vault_${vault.id}'),
                    label: vault.displayName,
                    count: vault.taskCount,
                    icon: vault.isUnavailable
                        ? Icons.folder_off_outlined
                        : Icons.folder_outlined,
                    selected: selectedVaultId == vault.id,
                    showWarningDot: vault.isUnavailable,
                    tooltip: vault.isUnavailable
                        ? '不可用：${describeVaultUnavailableReason(vault.report)}'
                        : null,
                    onTap: () => globalTasks.setVaultFilter(vault.id),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            key: const Key('global_tasks_mobile_status_bar'),
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.symmetric(horizontal: hPad),
            child: Row(
              children: <Widget>[
                _MobileFilterChip(
                  chipKey: const Key('global_tasks_mobile_status_all'),
                  label: '全部',
                  count: globalTasks.totalInSelectedVaultScope,
                  selected: activeStatus == null,
                  onTap: () => globalTasks.setStatusFilter(null),
                ),
                const SizedBox(width: 6),
                _MobileFilterChip(
                  chipKey: const Key('global_tasks_mobile_status_open'),
                  label: '待完成',
                  count: statusCounts[TaskStatus.open] ?? 0,
                  selected: activeStatus == TaskStatus.open,
                  onTap: () => globalTasks.setStatusFilter(TaskStatus.open),
                ),
                const SizedBox(width: 6),
                _MobileFilterChip(
                  chipKey: const Key('global_tasks_mobile_status_deferred'),
                  label: '稍后处理',
                  count: statusCounts[TaskStatus.deferred] ?? 0,
                  selected: activeStatus == TaskStatus.deferred,
                  onTap: () => globalTasks.setStatusFilter(TaskStatus.deferred),
                ),
                const SizedBox(width: 6),
                _MobileFilterChip(
                  chipKey: const Key('global_tasks_mobile_status_done'),
                  label: '已完成',
                  count: statusCounts[TaskStatus.done] ?? 0,
                  selected: activeStatus == TaskStatus.done,
                  onTap: () => globalTasks.setStatusFilter(TaskStatus.done),
                ),
                const SizedBox(width: 6),
                _MobileFilterChip(
                  chipKey: const Key('global_tasks_mobile_status_dropped'),
                  label: '已取消',
                  count: statusCounts[TaskStatus.dropped] ?? 0,
                  selected: activeStatus == TaskStatus.dropped,
                  onTap: () => globalTasks.setStatusFilter(TaskStatus.dropped),
                ),
                const SizedBox(width: 6),
                _MobileFilterChip(
                  chipKey: const Key('global_tasks_mobile_private_only'),
                  label: '🔒 仅看私密',
                  count: globalTasks.privateCountInSelectedVaultScope,
                  selected: privateOnly,
                  accentOverride: tokens.privacyPrivate,
                  selectedFillOverride: tokens.privacySubtle,
                  onTap: () => globalTasks.setPrivateOnly(!privateOnly),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(
    BlinkColorTokens tokens, {
    required BlinkGlobalTasksController globalTasks,
    required _VaultFilterItem? selectedVaultItem,
  }) {
    final allVaultsUnavailable =
        globalTasks.vaultReports.isNotEmpty &&
        globalTasks.vaultReports.every((report) => !report.isAvailable);
    final selectedVaultUnavailable =
        selectedVaultItem != null && selectedVaultItem.isUnavailable;

    final IconData icon;
    final Color iconColor;
    final String title;
    final String subtitle;
    final List<Widget> actions = <Widget>[];

    if (selectedVaultUnavailable) {
      icon = Icons.folder_off_outlined;
      iconColor = tokens.statusWarn;
      title = '数据文件夹「${selectedVaultItem.displayName}」当前不可用';
      subtitle =
          '${describeVaultUnavailableReason(selectedVaultItem.report)}。你可以切换查看全部数据文件夹，或前往设置检查该目录。';
      actions.addAll(<Widget>[
        FilledButton(
          onPressed: () => globalTasks.setVaultFilter(null),
          child: const Text('查看全部数据文件夹'),
        ),
        OutlinedButton(
          onPressed: () => unawaited(globalTasks.refresh(force: true)),
          child: const Text('刷新'),
        ),
        OutlinedButton(
          onPressed: () =>
              widget.workspace.openSettingsCategory(SettingsCategory.storage),
          child: const Text('前往设置'),
        ),
      ]);
    } else if (allVaultsUnavailable) {
      icon = Icons.folder_off_outlined;
      iconColor = tokens.statusWarn;
      title = '所有数据文件夹当前均不可用';
      subtitle = '请确认数据文件夹所在磁盘已挂载、路径有效且通道一致后点击刷新，或前往设置检查数据文件夹。';
      actions.addAll(<Widget>[
        FilledButton(
          onPressed: () => unawaited(globalTasks.refresh(force: true)),
          child: const Text('刷新'),
        ),
        OutlinedButton(
          onPressed: () =>
              widget.workspace.openSettingsCategory(SettingsCategory.storage),
          child: const Text('前往设置'),
        ),
      ]);
    } else if (globalTasks.allTasks.isEmpty) {
      icon = Icons.checklist_rounded;
      iconColor = tokens.textMuted;
      title = '暂无待办事项';
      subtitle = '在任意小记或笔记中写下 “- [ ] 待办事项”，即可自动汇总到这里。';
    } else {
      icon = Icons.filter_list_off_rounded;
      iconColor = tokens.textMuted;
      title = '当前筛选下暂无待办';
      subtitle = '可以切换数据文件夹、状态或私密筛选条件查看其余待办。';
      actions.add(
        OutlinedButton(
          key: const Key('global_tasks_reset_filters_button'),
          onPressed: () {
            globalTasks.setVaultFilter(null);
            globalTasks.setStatusFilter(null);
            globalTasks.setPrivateOnly(false);
          },
          child: const Text('重置筛选'),
        ),
      );
    }

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            key: const Key('global_tasks_empty_state'),
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 38, color: iconColor),
              const SizedBox(height: 12),
              Text(
                title,
                textAlign: TextAlign.center,
                style: BlinkTypography.sectionHeading(tokens),
              ),
              const SizedBox(height: 6),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: BlinkTypography.body(
                  tokens,
                  color: tokens.textSecondary,
                ),
              ),
              if (actions.isNotEmpty) ...<Widget>[
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: actions,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// =============================================================================
// Unavailable Vaults Honest Banner (`INV-11`)
// =============================================================================

class _UnavailableVaultsBanner extends StatelessWidget {
  const _UnavailableVaultsBanner({
    required this.unavailableVaults,
    required this.rulesWarningVaults,
    required this.lastError,
    required this.isLoading,
    required this.isMobile,
    required this.hPad,
    required this.onRefresh,
    required this.onOpenSettings,
  });

  final List<VaultTaskReport> unavailableVaults;
  final List<VaultTaskReport> rulesWarningVaults;
  final String? lastError;
  final bool isLoading;
  final bool isMobile;
  final double hPad;
  final VoidCallback onRefresh;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final summaryHeading = unavailableVaults.isNotEmpty
        ? '以下 ${unavailableVaults.length} 个数据文件夹当前不可用（其余数据文件夹照常汇总）：'
        : rulesWarningVaults.isNotEmpty
        ? '部分数据文件夹的排除规则配置存在异常：'
        : '跨数据文件夹待办提示：';

    return Container(
      key: const Key('tasks_unavailable_vaults_banner'),
      padding: EdgeInsets.fromLTRB(hPad, 10, hPad, 10),
      decoration: BoxDecoration(
        color: tokens.statusWarnSubtle,
        border: Border(
          bottom: BorderSide(
            color: tokens.statusWarn.withValues(alpha: 0.35),
            width: 1,
          ),
        ),
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(
                  Icons.warning_amber_rounded,
                  size: 18,
                  color: tokens.statusWarn,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      summaryHeading,
                      style: BlinkTypography.controlLabel(tokens)
                          .copyWith(color: tokens.textPrimary),
                    ),
                    for (final report in unavailableVaults)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          '• ${report.displayName}：${describeVaultUnavailableReason(report)}',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ),
                    for (final report in rulesWarningVaults)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          '• ${report.displayName}：排除规则配置解析失败，已按默认规则汇总',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ),
                    if (lastError != null && lastError!.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          _sanitizeBannerError(lastError!),
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.statusErr,
                          ),
                        ),
                      ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: <Widget>[
                        OutlinedButton.icon(
                          key: const Key('tasks_unavailable_refresh_button'),
                          style: OutlinedButton.styleFrom(
                            visualDensity: isMobile
                                ? VisualDensity.standard
                                : VisualDensity.compact,
                            minimumSize: Size(
                              isMobile ? 44 : 0,
                              isMobile ? 44 : 30,
                            ),
                            tapTargetSize: isMobile
                                ? MaterialTapTargetSize.padded
                                : MaterialTapTargetSize.shrinkWrap,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            side: BorderSide(
                              color: tokens.statusWarn.withValues(alpha: 0.45),
                            ),
                            foregroundColor: tokens.textPrimary,
                          ),
                          onPressed: isLoading ? null : onRefresh,
                          icon: const Icon(Icons.refresh_rounded, size: 14),
                          label: const Text('刷新'),
                        ),
                        TextButton.icon(
                          key: const Key('tasks_unavailable_settings_button'),
                          style: TextButton.styleFrom(
                            visualDensity: isMobile
                                ? VisualDensity.standard
                                : VisualDensity.compact,
                            minimumSize: Size(
                              isMobile ? 44 : 0,
                              isMobile ? 44 : 30,
                            ),
                            tapTargetSize: isMobile
                                ? MaterialTapTargetSize.padded
                                : MaterialTapTargetSize.shrinkWrap,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            foregroundColor: tokens.accentPrimary,
                          ),
                          onPressed: onOpenSettings,
                          icon: const Icon(Icons.settings_outlined, size: 14),
                          label: const Text('前往设置'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// =============================================================================
// Mobile Horizontal Filter Chip
// =============================================================================

class _MobileFilterChip extends StatelessWidget {
  const _MobileFilterChip({
    required this.chipKey,
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
    this.icon,
    this.showWarningDot = false,
    this.tooltip,
    this.accentOverride,
    this.selectedFillOverride,
  });

  final Key chipKey;
  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final IconData? icon;
  final bool showWarningDot;
  final String? tooltip;
  final Color? accentOverride;
  final Color? selectedFillOverride;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final accent = accentOverride ?? tokens.accentPrimary;
    final selectedFill = selectedFillOverride ?? tokens.accentSubtle;

    final chip = Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: chipKey,
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            child: Center(
              child: Container(
                constraints: const BoxConstraints(minHeight: 34),
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: selected ? selectedFill : tokens.sidebar,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: selected ? accent : tokens.borderHairline,
                    width: 1,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (icon != null) ...<Widget>[
                      Icon(
                        icon,
                        size: 13,
                        color: selected
                            ? accent
                            : showWarningDot
                            ? tokens.statusWarn
                            : tokens.textSecondary,
                      ),
                      const SizedBox(width: 4),
                    ],
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 140),
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: selected ? accent : tokens.textPrimary,
                        ),
                      ),
                    ),
                    if (showWarningDot) ...<Widget>[
                      const SizedBox(width: 5),
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: tokens.statusWarn,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ],
                    const SizedBox(width: 5),
                    Text(
                      '$count',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: selected ? accent : tokens.textMuted,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    if (tooltip != null && tooltip!.isNotEmpty) {
      return Tooltip(message: tooltip!, child: chip);
    }
    return chip;
  }
}

// =============================================================================
// Grouped Task Section & Task Row
// =============================================================================

class _GlobalTaskGroupSection extends StatelessWidget {
  const _GlobalTaskGroupSection({
    required this.sectionKey,
    required this.title,
    required this.tasks,
    required this.isMobile,
    required this.onToggleOpenDone,
    required this.onChangeStatus,
    required this.onJumpToSource,
    required this.onRevealInTree,
  });

  final Key sectionKey;
  final String title;
  final List<GlobalVaultTask> tasks;
  final bool isMobile;
  final Future<void> Function(GlobalVaultTask task) onToggleOpenDone;
  final Future<void> Function(GlobalVaultTask task, TaskStatus nextStatus)
  onChangeStatus;
  final Future<void> Function(GlobalVaultTask task) onJumpToSource;
  final Future<void> Function(GlobalVaultTask task) onRevealInTree;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Padding(
      key: sectionKey,
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(title, style: BlinkTypography.sectionHeading(tokens)),
          const SizedBox(height: 8),
          Card(
            child: Column(
              children: <Widget>[
                for (var i = 0; i < tasks.length; i++) ...<Widget>[
                  if (i > 0) Divider(height: 1, color: tokens.borderHairline),
                  _GlobalTaskRow(
                    task: tasks[i],
                    isMobile: isMobile,
                    onToggleOpenDone: () =>
                        unawaited(onToggleOpenDone(tasks[i])),
                    onChangeStatus: (next) =>
                        unawaited(onChangeStatus(tasks[i], next)),
                    onJumpToSource: () => unawaited(onJumpToSource(tasks[i])),
                    onRevealInTree: () => unawaited(onRevealInTree(tasks[i])),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _GlobalTaskRow extends StatelessWidget {
  const _GlobalTaskRow({
    required this.task,
    required this.isMobile,
    required this.onToggleOpenDone,
    required this.onChangeStatus,
    required this.onJumpToSource,
    required this.onRevealInTree,
  });

  final GlobalVaultTask task;
  final bool isMobile;
  final VoidCallback onToggleOpenDone;
  final ValueChanged<TaskStatus> onChangeStatus;
  final VoidCallback onJumpToSource;
  final VoidCallback onRevealInTree;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final isDone = task.status == TaskStatus.done;
    final isDropped = task.status == TaskStatus.dropped;
    final isDeferred = task.status == TaskStatus.deferred;
    final checkboxHitSize = isMobile ? 44.0 : 36.0;
    final moreHitSize = isMobile ? 44.0 : 32.0;
    final canRevealInTree =
        !isMobile &&
        task.isFormat2 &&
        ((task.osRelPath ?? task.relPath)?.isNotEmpty ?? false);

    return Container(
      key: Key('global_task_row_${task.globalKey}'),
      padding: EdgeInsets.symmetric(
        horizontal: isMobile ? 6 : 10,
        vertical: isMobile ? 6 : 8,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          IconButton(
            key: Key('global_task_toggle_${task.globalKey}'),
            tooltip: isDone ? '标为待完成' : '标为已完成',
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: BoxConstraints(
              minWidth: checkboxHitSize,
              minHeight: checkboxHitSize,
            ),
            onPressed: onToggleOpenDone,
            icon: Icon(
              isDone
                  ? Icons.check_box_rounded
                  : isDeferred
                  ? Icons.schedule_rounded
                  : isDropped
                  ? Icons.indeterminate_check_box_outlined
                  : Icons.check_box_outline_blank_rounded,
              size: 20,
              color: isDone
                  ? tokens.statusOk
                  : isDeferred
                  ? tokens.statusWarn
                  : isDropped
                  ? tokens.textMuted
                  : tokens.accentPrimary,
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: InkWell(
              key: Key('global_task_open_${task.globalKey}'),
              borderRadius: BorderRadius.circular(8),
              onTap: onJumpToSource,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      task.title,
                      style:
                          BlinkTypography.body(
                            tokens,
                            color: (isDone || isDropped)
                                ? tokens.textMuted
                                : tokens.textPrimary,
                          ).copyWith(
                            decoration: (isDone || isDropped)
                                ? TextDecoration.lineThrough
                                : null,
                          ),
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Container(
                          key: Key('global_task_vault_badge_${task.globalKey}'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: tokens.sidebar,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: tokens.borderHairline,
                              width: 1,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(
                                Icons.folder_outlined,
                                size: 11,
                                color: tokens.textSecondary,
                              ),
                              const SizedBox(width: 4),
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: isMobile ? 120 : 180,
                                ),
                                child: Text(
                                  task.vaultDisplayName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: BlinkTypography.metaLabel(
                                    tokens,
                                    color: tokens.textSecondary,
                                  ).copyWith(fontSize: 11.5),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Row(
                          key: Key('global_task_source_${task.globalKey}'),
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(
                              Icons.description_outlined,
                              size: 12,
                              color: tokens.textMuted,
                            ),
                            const SizedBox(width: 3),
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: isMobile ? 160 : 280,
                              ),
                              child: Text(
                                task.sourceDisplayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: BlinkTypography.metaLabel(
                                  tokens,
                                  color: tokens.textMuted,
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (task.isPrivate)
                          Container(
                            key: Key('global_task_private_${task.globalKey}'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: tokens.privacySubtle,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              '🔒 私密',
                              style: BlinkTypography.badge(
                                color: tokens.privacyPrivate,
                              ).copyWith(fontSize: 11),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          PopupMenuButton<String>(
            key: Key('global_task_more_${task.globalKey}'),
            tooltip: '更多操作',
            padding: EdgeInsets.zero,
            color: tokens.canvas,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(color: tokens.borderHairline, width: 1),
            ),
            style: IconButton.styleFrom(
              minimumSize: Size(moreHitSize, moreHitSize),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            icon: Icon(
              Icons.more_horiz_rounded,
              size: 18,
              color: tokens.textMuted,
            ),
            onSelected: (action) {
              switch (action) {
                case 'open_source':
                  onJumpToSource();
                case 'reveal_tree':
                  onRevealInTree();
                case 'status_open':
                  onChangeStatus(TaskStatus.open);
                case 'status_deferred':
                  onChangeStatus(TaskStatus.deferred);
                case 'status_done':
                  onChangeStatus(TaskStatus.done);
                case 'status_dropped':
                  onChangeStatus(TaskStatus.dropped);
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              const PopupMenuItem<String>(
                value: 'open_source',
                child: Text('打开源笔记'),
              ),
              if (canRevealInTree)
                const PopupMenuItem<String>(
                  key: Key('mode_menu_reveal_in_tree'),
                  value: 'reveal_tree',
                  child: Text('在文件树中显示'),
                ),
              const PopupMenuDivider(),
              PopupMenuItem<String>(
                value: 'status_open',
                enabled: task.status != TaskStatus.open,
                child: const Text('标为待完成'),
              ),
              PopupMenuItem<String>(
                value: 'status_deferred',
                enabled: task.status != TaskStatus.deferred,
                child: const Text('稍后处理'),
              ),
              PopupMenuItem<String>(
                value: 'status_done',
                enabled: task.status != TaskStatus.done,
                child: const Text('已完成'),
              ),
              PopupMenuItem<String>(
                value: 'status_dropped',
                enabled: task.status != TaskStatus.dropped,
                child: const Text('已取消'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
