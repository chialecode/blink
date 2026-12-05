import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_explorer_controller.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';
import 'package:blink_client/ui/file_info_viewer.dart';

/// Generalized `44px` multi-tab bar supporting any [VaultFileRecord]
/// (Markdown, images, PDFs, audio/video, generic files) (`DEC-035`,
/// `docs/ui.md` §4.5).
class BlinkFileTabBar extends StatefulWidget {
  const BlinkFileTabBar({
    required this.workspace,
    this.onExpandSidebar,
    this.showExpandSidebarButton = false,
    this.onBeforeSwitchOrCloseTab,
    this.onNewNote,
    this.onRevealInTree,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final VoidCallback? onExpandSidebar;
  final bool showExpandSidebarButton;
  final Future<void> Function()? onBeforeSwitchOrCloseTab;
  final Future<void> Function()? onNewNote;
  final ValueChanged<String>? onRevealInTree;

  @override
  State<BlinkFileTabBar> createState() => _BlinkFileTabBarState();
}

class _BlinkFileTabBarState extends State<BlinkFileTabBar> {
  final ScrollController _scrollController = ScrollController();
  final Map<String, GlobalKey> _tabKeys = <String, GlobalKey>{};
  String? _lastRevealedActiveId;
  int _lastTabCount = 0;
  double? _lastMaxTabsWidth;
  bool _revealScheduled = false;

  FileWorkspaceController get _fileWorkspace => widget.workspace.fileWorkspace;

  @override
  void initState() {
    super.initState();
    if (_fileWorkspace.activeTabFileId != null) {
      _scheduleRevealActiveTab();
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  GlobalKey _keyForTab(String fileId) =>
      _tabKeys.putIfAbsent(fileId, GlobalKey.new);

  void _pruneClosedTabKeys(List<OpenFileTab> tabs) {
    final openIds = <String>{for (final tab in tabs) tab.fileId};
    _tabKeys.removeWhere((id, _) => !openIds.contains(id));
  }

  void _scheduleRevealActiveTab() {
    if (_revealScheduled) {
      return;
    }
    _revealScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealScheduled = false;
      _revealActiveTabNow();
    });
  }

  void _revealActiveTabNow() {
    if (!mounted || !_scrollController.hasClients) {
      return;
    }
    final activeId = _fileWorkspace.activeTabFileId;
    if (activeId == null) {
      return;
    }
    final tabContext = _tabKeys[activeId]?.currentContext;
    if (tabContext == null || !tabContext.mounted) {
      return;
    }
    final renderObject = tabContext.findRenderObject();
    if (renderObject == null || !renderObject.attached) {
      return;
    }
    final viewport = RenderAbstractViewport.maybeOf(renderObject);
    if (viewport == null) {
      return;
    }
    final position = _scrollController.position;
    final revealStart = viewport
        .getOffsetToReveal(renderObject, 0.0)
        .offset
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    final revealEnd = viewport
        .getOffsetToReveal(renderObject, 1.0)
        .offset
        .clamp(position.minScrollExtent, position.maxScrollExtent);

    if (revealEnd > revealStart) {
      if (position.pixels != revealStart) {
        unawaited(
          Scrollable.ensureVisible(
            tabContext,
            alignment: 0.0,
            alignmentPolicy: ScrollPositionAlignmentPolicy.explicit,
            duration: Duration.zero,
          ),
        );
      }
    } else if (position.pixels < revealEnd) {
      unawaited(
        Scrollable.ensureVisible(
          tabContext,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          duration: Duration.zero,
        ),
      );
    } else if (position.pixels > revealStart) {
      unawaited(
        Scrollable.ensureVisible(
          tabContext,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
          duration: Duration.zero,
        ),
      );
    }
  }

  void _handleTabStripPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_scrollController.hasClients) {
      return;
    }
    final position = _scrollController.position;
    if (position.maxScrollExtent <= 0) {
      return;
    }
    if (event.scrollDelta.dx != 0 || event.scrollDelta.dy == 0) {
      return;
    }
    final delta = event.scrollDelta.dy;
    GestureBinding.instance.pointerSignalResolver.register(event, (
      PointerSignalEvent resolved,
    ) {
      if (!mounted || !_scrollController.hasClients) {
        return;
      }
      final pos = _scrollController.position;
      final target = (pos.pixels + delta).clamp(
        pos.minScrollExtent,
        pos.maxScrollExtent,
      );
      if (target != pos.pixels) {
        pos.jumpTo(target);
      }
    });
  }

  Future<void> _flushBeforeTabAction() async {
    final hook =
        widget.onBeforeSwitchOrCloseTab ?? widget.workspace.flushPendingDrafts;
    try {
      await hook();
    } catch (_) {}
  }

  Future<void> _activateTab(String fileId) async {
    if (_fileWorkspace.activeTabFileId == fileId) {
      return;
    }
    await _flushBeforeTabAction();
    _fileWorkspace.openFile(fileId, activate: true, revealInTree: true);
  }

  Future<void> _closeTab(String fileId) async {
    await _flushBeforeTabAction();
    _fileWorkspace.closeTab(fileId);
  }

  Future<void> _closeOtherTabs(String keepFileId) async {
    await _flushBeforeTabAction();
    _fileWorkspace.closeOtherTabs(keepFileId);
  }

  Future<void> _closeTabsToRight(String fileId) async {
    await _flushBeforeTabAction();
    _fileWorkspace.closeTabsToRight(fileId);
  }

  Future<void> _createNewTab() async {
    if (!_fileWorkspace.hasOpenVault) {
      return;
    }
    await _flushBeforeTabAction();
    if (widget.onNewNote != null) {
      await widget.onNewNote!();
    } else {
      await _fileWorkspace.createNewNote();
    }
  }

  Future<void> _showTabContextMenu(
    BuildContext context,
    Offset globalPosition, {
    required OpenFileTab tab,
    required int index,
    required int totalCount,
  }) async {
    final tokens = BlinkColorTokens.of(context);
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    final overlaySize = overlayBox?.size ?? const Size(1280, 800);
    final selected = await showMenu<String>(
      context: context,
      color: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        (overlaySize.width - globalPosition.dx).clamp(0.0, overlaySize.width),
        (overlaySize.height - globalPosition.dy).clamp(0.0, overlaySize.height),
      ),
      items: <PopupMenuEntry<String>>[
        const PopupMenuItem<String>(
          key: Key('file_tab_menu_close'),
          value: 'close',
          child: Text('关闭标签页'),
        ),
        PopupMenuItem<String>(
          key: const Key('file_tab_menu_close_others'),
          value: 'close_others',
          enabled: totalCount > 1,
          child: const Text('关闭其他标签页'),
        ),
        PopupMenuItem<String>(
          key: const Key('file_tab_menu_close_right'),
          value: 'close_right',
          enabled: index < totalCount - 1,
          child: const Text('关闭右侧标签页'),
        ),
        const PopupMenuDivider(),
        const PopupMenuItem<String>(
          key: Key('file_tab_menu_reveal'),
          value: 'reveal',
          child: Text('在文件树中显示'),
        ),
      ],
    );
    if (!mounted || selected == null) {
      return;
    }
    switch (selected) {
      case 'close':
        await _closeTab(tab.fileId);
      case 'close_others':
        await _closeOtherTabs(tab.fileId);
      case 'close_right':
        await _closeTabsToRight(tab.fileId);
      case 'reveal':
        if (widget.onRevealInTree != null) {
          widget.onRevealInTree!(tab.osRelPath);
        } else {
          widget.workspace.revealFileInExplorerTree(tab.osRelPath);
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final trailingInset = BlinkWindowChromeScope.trailingInsetOf(context);

    return ListenableBuilder(
      listenable: _fileWorkspace,
      builder: (context, _) {
        final tabs = _fileWorkspace.openTabs;
        final activeId = _fileWorkspace.activeTabFileId;
        final hasExpand =
            widget.showExpandSidebarButton && widget.onExpandSidebar != null;
        _pruneClosedTabKeys(tabs);

        return ColoredBox(
          key: const Key('file_tab_bar'),
          color: tokens.sidebar,
          child: SizedBox(
            height: kBlinkWindowChromeHeaderHeight,
            child: BlinkWindowDragArea(
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    height: 1,
                    child: IgnorePointer(
                      child: ColoredBox(color: tokens.borderHairline),
                    ),
                  ),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final expandWidth = hasExpand ? 40.0 : 8.0;
                      const newButtonWidth = 40.0;
                      const minDragSpace = 36.0;
                      final maxTabsWidth =
                          (constraints.maxWidth -
                                  expandWidth -
                                  newButtonWidth -
                                  minDragSpace -
                                  trailingInset)
                              .clamp(0.0, double.infinity);

                      if (activeId != _lastRevealedActiveId ||
                          tabs.length != _lastTabCount ||
                          maxTabsWidth != _lastMaxTabsWidth) {
                        _lastRevealedActiveId = activeId;
                        _lastTabCount = tabs.length;
                        _lastMaxTabsWidth = maxTabsWidth;
                        if (activeId != null && tabs.isNotEmpty) {
                          _scheduleRevealActiveTab();
                        }
                      }

                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          if (hasExpand)
                            Padding(
                              padding: const EdgeInsets.only(left: 6, right: 2),
                              child: Center(
                                child: IconButton(
                                  key: const Key('file_sidebar_expand_button'),
                                  tooltip: '展开侧边栏 (Ctrl+\\)',
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 32,
                                    minHeight: 32,
                                  ),
                                  onPressed: widget.onExpandSidebar,
                                  icon: Icon(
                                    Icons.menu_open_rounded,
                                    size: 18,
                                    color: tokens.textSecondary,
                                  ),
                                ),
                              ),
                            )
                          else
                            const SizedBox(width: 8),
                          if (tabs.isNotEmpty && maxTabsWidth > 0)
                            Listener(
                              key: const Key('file_tab_strip_scroll_listener'),
                              onPointerSignal: _handleTabStripPointerSignal,
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: maxTabsWidth,
                                ),
                                child: SingleChildScrollView(
                                  controller: _scrollController,
                                  scrollDirection: Axis.horizontal,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: <Widget>[
                                      for (var i = 0; i < tabs.length; i++)
                                        _FileTabItem(
                                          key: _keyForTab(tabs[i].fileId),
                                          tab: tabs[i],
                                          isActive: tabs[i].fileId == activeId,
                                          showTrailingDivider:
                                              i < tabs.length - 1 &&
                                              tabs[i].fileId != activeId &&
                                              tabs[i + 1].fileId != activeId,
                                          onSelect: () => unawaited(
                                            _activateTab(tabs[i].fileId),
                                          ),
                                          onClose: () => unawaited(
                                            _closeTab(tabs[i].fileId),
                                          ),
                                          onSecondaryTapDown: (details) =>
                                              unawaited(
                                                _showTabContextMenu(
                                                  context,
                                                  details.globalPosition,
                                                  tab: tabs[i],
                                                  index: i,
                                                  totalCount: tabs.length,
                                                ),
                                              ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          Padding(
                            padding: EdgeInsets.only(
                              left: 4,
                              top: tabs.isEmpty ? 0 : 6,
                            ),
                            child: Center(
                              child: IconButton(
                                key: const Key('file_tab_new_button'),
                                tooltip: '新建笔记 (Ctrl+Shift+N)',
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 28,
                                  minHeight: 28,
                                ),
                                onPressed: _fileWorkspace.hasOpenVault
                                    ? () => unawaited(_createNewTab())
                                    : null,
                                icon: Icon(
                                  Icons.add_rounded,
                                  size: 18,
                                  color: tokens.textSecondary,
                                ),
                              ),
                            ),
                          ),
                          const Expanded(child: SizedBox.expand()),
                          if (trailingInset > 0) SizedBox(width: trailingInset),
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _FileTabItem extends StatefulWidget {
  const _FileTabItem({
    required this.tab,
    required this.isActive,
    required this.showTrailingDivider,
    required this.onSelect,
    required this.onClose,
    required this.onSecondaryTapDown,
    super.key,
  });

  final OpenFileTab tab;
  final bool isActive;
  final bool showTrailingDivider;
  final VoidCallback onSelect;
  final VoidCallback onClose;
  final GestureTapDownCallback onSecondaryTapDown;

  @override
  State<_FileTabItem> createState() => _FileTabItemState();
}

class _FileTabItemState extends State<_FileTabItem> {
  bool _hovered = false;
  bool _closeHovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final showClose = widget.isActive || _hovered;
    final iconData = iconForVaultFileKind(
      widget.tab.kind,
      fileName: widget.tab.relPath,
    );

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _closeHovered = false;
      }),
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (event) {
          if ((event.buttons & kMiddleMouseButton) != 0) {
            widget.onClose();
          }
        },
        child: GestureDetector(
          key: Key('file_tab_${widget.tab.fileId}'),
          behavior: HitTestBehavior.opaque,
          onTap: widget.onSelect,
          onSecondaryTapDown: widget.onSecondaryTapDown,
          child: Container(
            height: 36,
            margin: const EdgeInsets.only(top: 8),
            constraints: const BoxConstraints(minWidth: 108, maxWidth: 210),
            decoration: BoxDecoration(
              color: widget.isActive
                  ? tokens.canvas
                  : _hovered
                  ? tokens.canvas.withValues(alpha: 0.55)
                  : Colors.transparent,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(8),
              ),
              border: widget.isActive
                  ? Border(
                      top: BorderSide(color: tokens.borderHairline, width: 1),
                      left: BorderSide(color: tokens.borderHairline, width: 1),
                      right: BorderSide(color: tokens.borderHairline, width: 1),
                    )
                  : null,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                const SizedBox(width: 10),
                Icon(
                  iconData,
                  size: 14,
                  color: widget.isActive
                      ? tokens.accentPrimary
                      : tokens.textSecondary,
                ),
                if (widget.tab.isPrivate) ...<Widget>[
                  const SizedBox(width: 4),
                  Icon(
                    Icons.lock_rounded,
                    size: 11,
                    color: tokens.privacyPrivate,
                  ),
                ],
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    widget.tab.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BlinkTypography.controlLabel(tokens).copyWith(
                      fontSize: 12.5,
                      color: widget.isActive
                          ? tokens.textPrimary
                          : tokens.textSecondary,
                      fontWeight: widget.isActive
                          ? FontWeight.w500
                          : FontWeight.w400,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                SizedBox(
                  width: 24,
                  height: 24,
                  child: showClose
                      ? MouseRegion(
                          onEnter: (_) => setState(() => _closeHovered = true),
                          onExit: (_) => setState(() => _closeHovered = false),
                          child: GestureDetector(
                            key: Key('file_tab_close_${widget.tab.fileId}'),
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.onClose,
                            child: Center(
                              child: Container(
                                width: 18,
                                height: 18,
                                decoration: BoxDecoration(
                                  color: _closeHovered
                                      ? tokens.borderHairline
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Icon(
                                  Icons.close_rounded,
                                  size: 13,
                                  color: tokens.textSecondary,
                                ),
                              ),
                            ),
                          ),
                        )
                      : null,
                ),
                const SizedBox(width: 4),
                if (widget.showTrailingDivider)
                  Container(width: 1, height: 16, color: tokens.borderHairline),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Empty workbench canvas rendered when no file tabs are open (`docs/ui.md`
/// §4.5): shows `最近打开` (up to 8 entries) and a primary `新建笔记` CTA.
class BlinkFileEmptyTabCanvas extends StatelessWidget {
  const BlinkFileEmptyTabCanvas({
    required this.fileWorkspace,
    required this.onNewNote,
    super.key,
  });

  final FileWorkspaceController fileWorkspace;
  final VoidCallback onNewNote;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final recent = fileWorkspace.recentFiles;

    return ColoredBox(
      key: const Key('file_empty_tab_canvas'),
      color: tokens.canvas,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(28),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Icon(
                  Icons.folder_copy_outlined,
                  size: 38,
                  color: tokens.textMuted,
                ),
                const SizedBox(height: 12),
                Text(
                  recent.isEmpty ? '开始使用你的数据文件夹' : '暂无打开的标签页',
                  textAlign: TextAlign.center,
                  style: BlinkTypography.heroHeading(tokens),
                ),
                const SizedBox(height: 6),
                Text(
                  '从左侧文件树点选任意文件，或直接新建一篇笔记；按 Ctrl+N 可随时呼出速记。',
                  textAlign: TextAlign.center,
                  style: BlinkTypography.body(
                    tokens,
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: 18),
                Center(
                  child: FilledButton.icon(
                    key: const Key('empty_canvas_new_note_button'),
                    onPressed: fileWorkspace.hasOpenVault ? onNewNote : null,
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('新建笔记'),
                  ),
                ),
                if (recent.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 26),
                  Text(
                    '最近打开',
                    key: const Key('recent_files_heading'),
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textMuted,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    decoration: BoxDecoration(
                      color: tokens.sidebar,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: tokens.borderHairline,
                        width: 1,
                      ),
                    ),
                    child: Column(
                      children: <Widget>[
                        for (var i = 0; i < recent.length; i++) ...<Widget>[
                          if (i > 0)
                            Divider(height: 1, color: tokens.borderHairline),
                          _RecentFileRow(
                            record: recent[i],
                            onTap: () => fileWorkspace.openFile(
                              recent[i].fileId,
                              activate: true,
                              revealInTree: true,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RecentFileRow extends StatelessWidget {
  const _RecentFileRow({required this.record, required this.onTap});

  final VaultFileRecord record;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final baseName = pathBasename(record.relPath);
    final display = FileTreeNode.formatDisplayName(baseName, isFile: true);
    final slash = record.relPath.lastIndexOf('/');
    final folder = slash < 0 ? '根目录' : record.relPath.substring(0, slash);

    return InkWell(
      key: Key('recent_file_${record.fileId}'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Row(
          children: <Widget>[
            Icon(
              iconForVaultFileKind(record.kind, fileName: baseName),
              size: 16,
              color: tokens.accentPrimary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                display,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: BlinkTypography.controlLabel(tokens),
              ),
            ),
            const SizedBox(width: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: Text(
                folder,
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
      ),
    );
  }
}
