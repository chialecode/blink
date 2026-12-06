import 'dart:async';
import 'dart:math' as math;

import 'package:blink_core/blink_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/external_changes_controller.dart';
import 'package:blink_client/application/file_explorer_controller.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';
import 'package:blink_client/ui/external_changes_panel.dart';
import 'package:blink_client/ui/file_info_viewer.dart';
import 'package:blink_client/ui/vault_switcher_dialog.dart';
import 'package:blink_client/ui/workspace_meta_docs_panel.dart';

/// Fixed height of every virtualized directory tree row (`SPK-FV-02`).
const double kFileTreeRowExtent = 28.0;

/// Minimum pointer travel distance (in logical pixels) before a file-tree row
/// initiates drag-and-drop, preventing accidental moves from mouse jitter
/// during rapid clicks or double-clicks.
const double kFileTreeDragStartSlop = 10.0;

/// Hover duration before a collapsed folder auto-expands during drag-and-drop.
const Duration kExplorerHoverExpandDelay = Duration(milliseconds: 600);

/// Drag payload for moving a file or folder inside the explorer tree.
@immutable
class TreeNodeDragPayload {
  const TreeNodeDragPayload({required this.osRelPath, required this.isFolder});

  final String osRelPath;
  final bool isFolder;
}

/// Drag payload for external OS files/folders dropped onto the explorer tree.
/// Dropping always copies into the target folder and never moves the source.
@immutable
class ExternalFileDropPayload {
  const ExternalFileDropPayload(this.paths);

  final List<String> paths;
}

/// Runs the two-phase rename/move flow (`#70` `planMove` -> optional link
/// rewrite confirmation dialog -> `executeMove` with bottom `撤销` toast).
Future<bool> promptAndExecuteFileMove({
  required BuildContext context,
  required FileWorkspaceController fileWorkspace,
  required String fromOsRelPath,
  required String toOsRelPath,
  Future<void> Function()? onBeforeMutate,
}) async {
  if (onBeforeMutate != null) {
    try {
      await onBeforeMutate();
    } catch (_) {}
  }
  final plan = await fileWorkspace.planMove(
    fromOsRelPath: fromOsRelPath,
    toOsRelPath: toOsRelPath,
  );
  if (plan == null || plan.fromOsRelPath == plan.toOsRelPath) {
    return false;
  }

  var updateLinks = false;
  if (plan.affectedLinkCount > 0) {
    if (!context.mounted) {
      return false;
    }
    final tokens = BlinkColorTokens.of(context);
    final choice = await showDialog<String>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) {
        return AlertDialog(
          key: const Key('move_link_update_dialog'),
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          title: Text(
            '同时更新 ${plan.affectedFileCount} 篇笔记里的链接？',
            style: BlinkTypography.sectionHeading(tokens),
          ),
          content: Text(
            '共有 ${plan.affectedLinkCount} 处引用指向当前路径。选择“更新链接”将同步改写这些笔记中的链接，并支持一键撤销。',
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          ),
          actions: <Widget>[
            TextButton(
              key: const Key('move_link_dialog_cancel'),
              onPressed: () => Navigator.of(dialogContext).pop('cancel'),
              child: const Text('取消'),
            ),
            OutlinedButton(
              key: const Key('move_link_dialog_rename_only'),
              onPressed: () => Navigator.of(dialogContext).pop('rename_only'),
              child: const Text('仅改名'),
            ),
            FilledButton(
              key: const Key('move_link_dialog_update_links'),
              onPressed: () => Navigator.of(dialogContext).pop('update_links'),
              child: const Text('更新链接'),
            ),
          ],
        );
      },
    );
    if (choice == null || choice == 'cancel') {
      return false;
    }
    updateLinks = choice == 'update_links';
  }

  final handle = await fileWorkspace.executeMove(
    plan,
    updateLinks: updateLinks,
  );
  return handle != null;
}

/// Disk-isomorphic, lazy-loading virtualized File Explorer sidebar (`docs/ui.md`
/// §4.5, `SPK-FV-02`).
class BlinkFileExplorerSidebar extends StatefulWidget {
  const BlinkFileExplorerSidebar({
    required this.workspace,
    this.externalChanges,
    this.isDrawer = false,
    this.onItemSelected,
    this.onCollapse,
    this.onOpenExternalChanges,
    this.onOpenHistory,
    this.onOpenMigration,
    this.onManageVaults,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final BlinkExternalChangesController? externalChanges;
  final bool isDrawer;
  final VoidCallback? onItemSelected;
  final VoidCallback? onCollapse;

  /// Callback for opening the `#75` external changes review panel.
  final VoidCallback? onOpenExternalChanges;

  /// Callback for opening the `#75` file version history panel.
  final ValueChanged<VaultFileRecord>? onOpenHistory;

  /// Callback for opening the `#71` format migration page from format 1 placeholder.
  final VoidCallback? onOpenMigration;

  /// Optional override invoked when choosing "管理数据文件夹…" from the header switcher.
  final VoidCallback? onManageVaults;

  @override
  State<BlinkFileExplorerSidebar> createState() =>
      _BlinkFileExplorerSidebarState();
}

class _BlinkFileExplorerSidebarState extends State<BlinkFileExplorerSidebar> {
  final ScrollController _scrollController = ScrollController();
  final FocusNode _treeFocusNode = FocusNode();
  final GlobalKey _vaultSwitcherAnchorKey = GlobalKey();

  int _lastHandledScrollVersion = 0;
  String? _hoveredDropTargetPath;
  Timer? _hoverExpandTimer;
  bool _rootDropHighlight = false;
  Object? _suppressedRootDropData;
  Offset? _suppressedRootDropOffset;

  FileWorkspaceController get _fileWorkspace => widget.workspace.fileWorkspace;
  FileExplorerController get _explorer => _fileWorkspace.explorer;

  @override
  void initState() {
    super.initState();
    _explorer.addListener(_onExplorerChanged);
  }

  @override
  void didUpdateWidget(covariant BlinkFileExplorerSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.workspace, widget.workspace)) {
      oldWidget.workspace.fileWorkspace.explorer.removeListener(
        _onExplorerChanged,
      );
      _explorer.addListener(_onExplorerChanged);
    }
  }

  @override
  void dispose() {
    _hoverExpandTimer?.cancel();
    _explorer.removeListener(_onExplorerChanged);
    _scrollController.dispose();
    _treeFocusNode.dispose();
    super.dispose();
  }

  void _onExplorerChanged() {
    final version = _explorer.scrollRequestVersion;
    final targetIdx = _explorer.pendingScrollIndex;
    if (version != _lastHandledScrollVersion && targetIdx != null) {
      _lastHandledScrollVersion = version;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollIndexIntoView(targetIdx);
      });
    }
  }

  void _scrollIndexIntoView(int index) {
    if (!mounted || !_scrollController.hasClients) {
      return;
    }
    final position = _scrollController.position;
    final itemTop = index * kFileTreeRowExtent;
    final itemBottom = itemTop + kFileTreeRowExtent;
    final viewportTop = position.pixels;
    final viewportBottom = viewportTop + position.viewportDimension;
    if (itemTop < viewportTop) {
      _scrollController.jumpTo(
        itemTop.clamp(position.minScrollExtent, position.maxScrollExtent),
      );
    } else if (itemBottom > viewportBottom) {
      final target = itemBottom - position.viewportDimension;
      _scrollController.jumpTo(
        target.clamp(position.minScrollExtent, position.maxScrollExtent),
      );
    }
  }

  void _scheduleHoverAutoExpand(FileTreeNode node) {
    if (!node.isFolder || node.isExpanded) {
      return;
    }
    if (_hoveredDropTargetPath == node.osRelPath &&
        (_hoverExpandTimer?.isActive ?? false)) {
      return;
    }
    _hoverExpandTimer?.cancel();
    _hoveredDropTargetPath = node.osRelPath;
    _hoverExpandTimer = Timer(kExplorerHoverExpandDelay, () {
      if (mounted && _hoveredDropTargetPath == node.osRelPath) {
        _explorer.expandFolder(node.osRelPath);
      }
    });
  }

  void _cancelHoverAutoExpand([String? folderPath]) {
    if (folderPath == null || _hoveredDropTargetPath == folderPath) {
      _hoverExpandTimer?.cancel();
      _hoverExpandTimer = null;
      _hoveredDropTargetPath = null;
    }
  }

  bool _canAcceptDragIntoFolder(Object? data, String targetFolderRel) {
    if (data is ExternalFileDropPayload) {
      return data.paths.isNotEmpty;
    }
    if (data is TreeNodeDragPayload) {
      final src = data.osRelPath;
      if (src.isEmpty || src == targetFolderRel) {
        return false;
      }
      if (data.isFolder && targetFolderRel.startsWith('$src/')) {
        return false;
      }
      final currentParent = FileWorkspaceController.parentFolderOf(src);
      if (currentParent == targetFolderRel) {
        return false;
      }
      return true;
    }
    return false;
  }

  Future<void> _handleDropIntoFolder(
    Object data,
    String targetFolderRel,
  ) async {
    _cancelHoverAutoExpand();
    if (!_canAcceptDragIntoFolder(data, targetFolderRel)) {
      return;
    }
    if (data is ExternalFileDropPayload) {
      await _fileWorkspace.importExternalPaths(
        data.paths,
        targetFolderOsRelPath: targetFolderRel,
      );
      return;
    }
    if (data is TreeNodeDragPayload) {
      final baseName = pathBasename(data.osRelPath);
      final destRel = targetFolderRel.isEmpty
          ? baseName
          : '$targetFolderRel/$baseName';
      if (destRel == data.osRelPath || !mounted) {
        return;
      }
      await promptAndExecuteFileMove(
        context: context,
        fileWorkspace: _fileWorkspace,
        fromOsRelPath: data.osRelPath,
        toOsRelPath: destRel,
        onBeforeMutate: widget.workspace.flushPendingDrafts,
      );
    }
  }

  Future<void> _promptNewFolder({String? parentFolderRel}) async {
    final tokens = BlinkColorTokens.of(context);
    final controller = TextEditingController(text: '新建文件夹');
    try {
      final name = await showDialog<String>(
        context: context,
        builder: (dialogContext) {
          return AlertDialog(
            key: const Key('new_folder_dialog'),
            backgroundColor: tokens.canvas,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: tokens.borderHairline, width: 1),
            ),
            title: Text('新建文件夹', style: BlinkTypography.sectionHeading(tokens)),
            content: TextField(
              key: const Key('new_folder_name_input'),
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                hintText: '输入文件夹名称',
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('new_folder_confirm_button'),
                onPressed: () =>
                    Navigator.of(dialogContext).pop(controller.text),
                child: const Text('创建'),
              ),
            ],
          );
        },
      );
      if (name == null || name.trim().isEmpty) {
        return;
      }
      await _fileWorkspace.createNewFolder(
        folderName: name.trim(),
        parentOsRelPath: parentFolderRel ?? _explorer.selectedFolderForNewItem,
      );
    } finally {
      controller.dispose();
    }
  }

  Future<void> _promptRenameNode(FileTreeNode node) async {
    if (node.isNestedVault) {
      return;
    }
    final isMdFile =
        node.isFile &&
        node.name.toLowerCase().endsWith('.md') &&
        node.name.length > 3;
    final initialText = isMdFile
        ? node.name.substring(0, node.name.length - 3)
        : node.name;
    final caseInsensitive = _fileWorkspace.vault?.config.caseInsensitive;
    final isFolderNoteFile =
        node.isFile &&
        isFolderNotePath(node.osRelPath, caseInsensitive: caseInsensitive);
    final rawNewName = await showDialog<String>(
      context: context,
      builder: (_) => _RenameNodeDialog(
        node: node,
        initialText: initialText,
        isMdFile: isMdFile,
        isFolderNoteFile: isFolderNoteFile,
        caseInsensitive: caseInsensitive,
      ),
    );
    if (rawNewName == null || rawNewName.trim().isEmpty || !mounted) {
      return;
    }
    var finalName = sanitizeFileName(rawNewName.trim(), fallback: node.name);
    if (isMdFile && !finalName.toLowerCase().endsWith('.md')) {
      finalName = '$finalName.md';
    }
    if (finalName == node.name) {
      return;
    }
    final destRel = node.parentOsRelPath.isEmpty
        ? finalName
        : '${node.parentOsRelPath}/$finalName';
    await promptAndExecuteFileMove(
      context: context,
      fileWorkspace: _fileWorkspace,
      fromOsRelPath: node.osRelPath,
      toOsRelPath: destRel,
      onBeforeMutate: widget.workspace.flushPendingDrafts,
    );
  }

  Future<void> _promptMoveNode(FileTreeNode node) async {
    if (node.isNestedVault) {
      return;
    }
    final tokens = BlinkColorTokens.of(context);
    final folders = <String>[
      if (node.parentOsRelPath.isNotEmpty) '',
      ..._explorer.listAllFolders().where((folder) {
        if (folder == node.parentOsRelPath) {
          return false;
        }
        if (node.isFolder &&
            (folder == node.osRelPath ||
                folder.startsWith('${node.osRelPath}/'))) {
          return false;
        }
        return true;
      }),
    ];

    final targetFolder = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          key: const Key('move_node_dialog'),
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          title: Text(
            '移动 “${node.displayName}” 到…',
            style: BlinkTypography.sectionHeading(tokens),
          ),
          content: SizedBox(
            width: 340,
            height: 280,
            child: folders.isEmpty
                ? Center(
                    child: Text(
                      '暂无其他可移动的目标文件夹',
                      style: BlinkTypography.body(
                        tokens,
                        color: tokens.textMuted,
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: folders.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, color: tokens.borderHairline),
                    itemBuilder: (context, index) {
                      final folder = folders[index];
                      final label = folder.isEmpty
                          ? '${_explorer.rootFolderName}（根目录）'
                          : folder;
                      return ListTile(
                        key: Key(
                          'move_target_${folder.isEmpty ? "root" : folder}',
                        ),
                        dense: true,
                        leading: Icon(
                          Icons.folder_outlined,
                          size: 18,
                          color: tokens.textSecondary,
                        ),
                        title: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: BlinkTypography.controlLabel(tokens),
                        ),
                        onTap: () => Navigator.of(dialogContext).pop(folder),
                      );
                    },
                  ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
          ],
        );
      },
    );

    if (targetFolder == null || !mounted) {
      return;
    }
    final destRel = targetFolder.isEmpty
        ? node.name
        : '$targetFolder/${node.name}';
    await promptAndExecuteFileMove(
      context: context,
      fileWorkspace: _fileWorkspace,
      fromOsRelPath: node.osRelPath,
      toOsRelPath: destRel,
      onBeforeMutate: widget.workspace.flushPendingDrafts,
    );
  }

  Future<void> _showNodeContextMenu(
    BuildContext context,
    Offset globalPosition,
    FileTreeNode node,
  ) async {
    if (node.isNestedVault) {
      return;
    }
    final tokens = BlinkColorTokens.of(context);
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    final overlaySize = overlayBox?.size ?? const Size(1280, 800);

    final items = <PopupMenuEntry<String>>[
      if (node.isFolder) ...<PopupMenuEntry<String>>[
        if (node.hasFolderNote)
          const PopupMenuItem<String>(
            key: Key('tree_ctx_open_folder_note'),
            value: 'open_folder_note',
            child: Text('打开文件夹笔记'),
          )
        else
          const PopupMenuItem<String>(
            key: Key('tree_ctx_create_folder_note'),
            value: 'create_folder_note',
            child: Text('创建文件夹笔记'),
          ),
        const PopupMenuItem<String>(
          key: Key('tree_ctx_new_note'),
          value: 'new_note',
          child: Text('新建笔记'),
        ),
        const PopupMenuItem<String>(
          key: Key('tree_ctx_new_folder'),
          value: 'new_folder',
          child: Text('新建文件夹'),
        ),
        const PopupMenuItem<String>(
          key: Key('tree_ctx_import'),
          value: 'import',
          child: Text('导入外部文件…'),
        ),
        const PopupMenuDivider(),
      ] else ...<PopupMenuEntry<String>>[
        const PopupMenuItem<String>(
          key: Key('tree_ctx_open'),
          value: 'open',
          child: Text('打开'),
        ),
        const PopupMenuItem<String>(
          key: Key('tree_ctx_open_os'),
          value: 'open_os',
          child: Text('用系统默认程序打开'),
        ),
        const PopupMenuDivider(),
      ],
      const PopupMenuItem<String>(
        key: Key('tree_ctx_rename'),
        value: 'rename',
        child: Text('重命名 (F2)'),
      ),
      const PopupMenuItem<String>(
        key: Key('tree_ctx_move'),
        value: 'move',
        child: Text('移动到…'),
      ),
      const PopupMenuItem<String>(
        key: Key('tree_ctx_duplicate'),
        value: 'duplicate',
        child: Text('复制'),
      ),
      if (node.isFolder) ...<PopupMenuEntry<String>>[
        const PopupMenuDivider(),
        if (node.hasDirectPrivateMarker)
          const PopupMenuItem<String>(
            key: Key('tree_ctx_toggle_private'),
            value: 'toggle_private',
            child: Text('取消私密文件夹'),
          )
        else if (node.isPrivate)
          PopupMenuItem<String>(
            key: const Key('tree_ctx_inherited_private'),
            enabled: false,
            child: Text(
              '继承自上级私密文件夹',
              style: BlinkTypography.body(tokens, color: tokens.textMuted),
            ),
          )
        else
          const PopupMenuItem<String>(
            key: Key('tree_ctx_toggle_private'),
            value: 'toggle_private',
            child: Text('设为私密文件夹'),
          ),
      ],
      if (node.isFile &&
          node.fileRecord != null &&
          widget.onOpenHistory != null) ...<PopupMenuEntry<String>>[
        const PopupMenuDivider(),
        const PopupMenuItem<String>(
          key: Key('tree_ctx_history'),
          value: 'history',
          child: Text('历史版本'),
        ),
      ],
      const PopupMenuDivider(),
      const PopupMenuItem<String>(
        key: Key('tree_ctx_reveal_os'),
        value: 'reveal_os',
        child: Text('在系统资源管理器中显示'),
      ),
      const PopupMenuItem<String>(
        key: Key('tree_ctx_copy_path'),
        value: 'copy_path',
        child: Text('复制路径'),
      ),
      const PopupMenuDivider(),
      PopupMenuItem<String>(
        key: const Key('tree_ctx_delete'),
        value: 'delete',
        child: Text(
          '删除 (Delete)',
          style: BlinkTypography.body(tokens, color: tokens.statusErr),
        ),
      ),
    ];

    final action = await showMenu<String>(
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
      items: items,
    );
    if (!mounted || action == null) {
      return;
    }

    switch (action) {
      case 'open_folder_note':
        await _openFolderNoteRow(node);
      case 'create_folder_note':
        try {
          await widget.workspace.flushPendingDrafts();
        } catch (_) {}
        final created = await _fileWorkspace.createOrOpenFolderNote(
          node.osRelPath,
        );
        if (created != null) {
          widget.onItemSelected?.call();
        }
      case 'new_note':
        try {
          await widget.workspace.flushPendingDrafts();
        } catch (_) {}
        await _fileWorkspace.createNewNote(folderOsRelPath: node.osRelPath);
      case 'new_folder':
        await _promptNewFolder(parentFolderRel: node.osRelPath);
      case 'import':
        await _fileWorkspace.pickAndImportExternalFile(
          targetFolderOsRelPath: node.osRelPath,
        );
      case 'open':
        await _openFileNode(node);
      case 'open_os':
        await _fileWorkspace.openWithDefaultApp(node.osRelPath);
      case 'rename':
        await _promptRenameNode(node);
      case 'move':
        await _promptMoveNode(node);
      case 'duplicate':
        await _fileWorkspace.duplicatePath(node.osRelPath);
      case 'toggle_private':
        await _fileWorkspace.setFolderPrivate(
          node.osRelPath,
          isPrivate: !node.hasDirectPrivateMarker,
        );
      case 'history':
        if (node.fileRecord != null) {
          widget.onOpenHistory?.call(node.fileRecord!);
        }
      case 'reveal_os':
        await _fileWorkspace.revealInSystemExplorer(node.osRelPath);
      case 'copy_path':
        await _fileWorkspace.copyPath(node.osRelPath);
      case 'delete':
        await _fileWorkspace.moveToTrash(node.osRelPath);
    }
  }

  Future<void> _openFolderNoteRow(FileTreeNode node) async {
    final folderNotePath = node.folderNoteOsRelPath;
    if (folderNotePath == null) {
      _explorer.selectPath(node.osRelPath);
      _explorer.toggleFolder(node.osRelPath);
      return;
    }
    _explorer.selectPath(node.osRelPath);
    _explorer.expandFolder(node.osRelPath);
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    await _fileWorkspace.openFileByPath(
      folderNotePath,
      activate: true,
      revealInTree: false,
    );
    widget.onItemSelected?.call();
  }

  Future<void> _openFileNode(FileTreeNode node) async {
    if (node.isNestedVault) {
      widget.workspace.showBanner('该子目录包含独立的 vault.json，已按隔离规则跳过。');
      return;
    }
    if (node.isFolder) {
      if (node.hasFolderNote) {
        await _openFolderNoteRow(node);
      } else {
        _explorer.selectPath(node.osRelPath);
        _explorer.toggleFolder(node.osRelPath);
      }
      return;
    }
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    _explorer.selectPath(node.osRelPath);
    await _fileWorkspace.openFileByPath(
      node.osRelPath,
      activate: true,
      revealInTree: false,
    );
    widget.onItemSelected?.call();
  }

  KeyEventResult _handleTreeKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      _explorer.moveSelectionDown();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _explorer.moveSelectionUp();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _explorer.handleRightArrow();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      _explorer.handleLeftArrow();
      return KeyEventResult.handled;
    }
    final selectedPath = _explorer.selectedPath;
    final selectedNode = selectedPath == null
        ? null
        : _explorer.nodeByPath(selectedPath);
    if (selectedNode == null) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      unawaited(_openFileNode(selectedNode));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f2) {
      unawaited(_promptRenameNode(selectedNode));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete) {
      if (!selectedNode.isNestedVault) {
        unawaited(_fileWorkspace.moveToTrash(selectedNode.osRelPath));
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        widget.workspace,
        widget.workspace.globalTasks,
        _fileWorkspace,
        _explorer,
        if (widget.externalChanges != null) widget.externalChanges!,
      ]),
      builder: (context, _) {
        if (!widget.workspace.isFileNativeMode) {
          return _buildLegacySidebarPlaceholder(tokens);
        }

        final nodes = _explorer.visibleNodes;
        final externalCount =
            widget.externalChanges?.unreadCount ??
            _explorer.pendingExternalChangeCount;
        final VoidCallback? openExternalChanges =
            widget.onOpenExternalChanges ??
            (widget.externalChanges == null
                ? null
                : () => unawaited(
                    showBlinkExternalChangesDialog(
                      context: context,
                      controller: widget.externalChanges!,
                      onOpenFile: (fileId) => _fileWorkspace.openFile(
                        fileId,
                        activate: true,
                        revealInTree: true,
                      ),
                    ),
                  ));

        return Column(
          key: const Key('file_explorer_sidebar'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildHeader(tokens),
            if (externalCount > 0)
              InkWell(
                key: const Key('explorer_external_changes_slot'),
                onTap: openExternalChanges,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.statusWarnSubtle,
                    border: Border(
                      bottom: BorderSide(
                        color: tokens.borderHairline,
                        width: 1,
                      ),
                    ),
                  ),
                  child: Row(
                    children: <Widget>[
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: tokens.statusWarn,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          '外部改动 $externalCount',
                          style:
                              BlinkTypography.metaLabel(
                                tokens,
                                color: tokens.statusWarn,
                              ).copyWith(
                                fontFeatures: BlinkTypography.tabularFigures,
                              ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 15,
                        color: tokens.statusWarn,
                      ),
                    ],
                  ),
                ),
              ),
            Expanded(
              child: DragTarget<Object>(
                key: const Key('explorer_root_drop_target'),
                onWillAcceptWithDetails: (details) {
                  final suppressed =
                      details.data is TreeNodeDragPayload &&
                      identical(_suppressedRootDropData, details.data) &&
                      _suppressedRootDropOffset == details.offset;
                  _suppressedRootDropData = null;
                  _suppressedRootDropOffset = null;
                  if (suppressed) {
                    return false;
                  }
                  final ok = _canAcceptDragIntoFolder(details.data, '');
                  if (ok && !_rootDropHighlight) {
                    setState(() => _rootDropHighlight = true);
                  }
                  return ok;
                },
                onLeave: (_) {
                  if (_rootDropHighlight) {
                    setState(() => _rootDropHighlight = false);
                  }
                },
                onAcceptWithDetails: (details) {
                  if (_rootDropHighlight) {
                    setState(() => _rootDropHighlight = false);
                  }
                  unawaited(_handleDropIntoFolder(details.data, ''));
                },
                builder: (context, _, _) {
                  return Focus(
                    key: const Key('file_explorer_tree_focus'),
                    focusNode: _treeFocusNode,
                    onKeyEvent: _handleTreeKeyEvent,
                    child: DecoratedBox(
                      decoration: _rootDropHighlight
                          ? BoxDecoration(
                              border: Border.all(
                                color: tokens.accentPrimary,
                                width: 1.5,
                              ),
                            )
                          : const BoxDecoration(),
                      child: nodes.isEmpty
                          ? _buildEmptyTreeState(tokens)
                          : CustomScrollView(
                              key: const Key('file_explorer_tree_scroll'),
                              controller: _scrollController,
                              slivers: <Widget>[
                                const SliverPadding(
                                  padding: EdgeInsets.only(top: 6),
                                ),
                                SliverFixedExtentList.builder(
                                  itemExtent: kFileTreeRowExtent,
                                  itemCount: nodes.length,
                                  addAutomaticKeepAlives: false,
                                  itemBuilder: (context, index) =>
                                      _buildTreeRow(
                                        context,
                                        tokens,
                                        nodes[index],
                                      ),
                                ),
                                const SliverPadding(
                                  padding: EdgeInsets.only(bottom: 24),
                                ),
                              ],
                            ),
                    ),
                  );
                },
              ),
            ),
            BlinkWorkspaceMetaDocsBar(
              workspace: widget.workspace,
              onFileOpened: widget.onItemSelected,
            ),
          ],
        );
      },
    );
  }

  Future<void> _openVaultSwitcherMenu() async {
    final tokens = BlinkColorTokens.of(context);
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    final overlaySize = overlayBox?.size ?? const Size(1280, 800);
    final anchorBox =
        _vaultSwitcherAnchorKey.currentContext?.findRenderObject()
            as RenderBox?;

    final RelativeRect position;
    if (anchorBox != null && overlayBox != null) {
      final topLeft = anchorBox.localToGlobal(
        Offset(0, anchorBox.size.height + 4),
        ancestor: overlayBox,
      );
      position = RelativeRect.fromLTRB(
        topLeft.dx.clamp(4.0, overlaySize.width),
        topLeft.dy.clamp(4.0, overlaySize.height),
        (overlaySize.width - topLeft.dx - 240).clamp(0.0, overlaySize.width),
        (overlaySize.height - topLeft.dy).clamp(0.0, overlaySize.height),
      );
    } else {
      position = RelativeRect.fromLTRB(
        12,
        kBlinkWindowChromeHeaderHeight + 4,
        (overlaySize.width - 252).clamp(0.0, overlaySize.width),
        (overlaySize.height - kBlinkWindowChromeHeaderHeight - 4).clamp(
          0.0,
          overlaySize.height,
        ),
      );
    }

    final vaults = widget.workspace.registeredVaults;
    final activeId = widget.workspace.activeRegisteredVault?.id;
    final defaultId = widget.workspace.defaultRegisteredVault?.id;
    final isLocked = widget.workspace.isVaultSwitchingLocked;

    final items = <PopupMenuEntry<String>>[
      if (isLocked) ...<PopupMenuEntry<String>>[
        PopupMenuItem<String>(
          key: const Key('explorer_vault_menu_locked_notice'),
          enabled: false,
          height: 36,
          child: Row(
            children: <Widget>[
              Icon(
                Icons.lock_outline_rounded,
                size: 14,
                color: tokens.statusWarn,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '已由环境变量 BLINK_VAULT_DIR 锁定，暂不支持切换',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.statusWarn,
                  ).copyWith(fontSize: 11.5),
                ),
              ),
            ],
          ),
        ),
        const PopupMenuDivider(),
      ],
      for (final entry in vaults)
        _buildVaultMenuEntry(
          tokens: tokens,
          entry: entry,
          isActive: entry.id == activeId,
          isDefault: entry.id == defaultId,
          report: widget.workspace.globalTasks.reportForVault(entry.id),
          isLocked: isLocked,
        ),
      if (vaults.isNotEmpty) const PopupMenuDivider(),
      PopupMenuItem<String>(
        key: const Key('explorer_vault_menu_create'),
        value: 'create',
        child: Row(
          children: <Widget>[
            Icon(
              Icons.create_new_folder_outlined,
              size: 16,
              color: tokens.textSecondary,
            ),
            const SizedBox(width: 8),
            Text('新建数据文件夹…', style: BlinkTypography.controlLabel(tokens)),
          ],
        ),
      ),
      PopupMenuItem<String>(
        key: const Key('explorer_vault_menu_manage'),
        value: 'manage',
        child: Row(
          children: <Widget>[
            Icon(Icons.tune_rounded, size: 16, color: tokens.textSecondary),
            const SizedBox(width: 8),
            Text('管理数据文件夹…', style: BlinkTypography.controlLabel(tokens)),
          ],
        ),
      ),
    ];

    final selected = await showMenu<String>(
      context: context,
      color: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      constraints: const BoxConstraints(minWidth: 236, maxWidth: 320),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      position: position,
      items: items,
    );
    if (!mounted || selected == null) {
      return;
    }

    if (selected == 'create') {
      await showCreateVaultDialog(
        context,
        workspace: widget.workspace,
        switchImmediately: !widget.workspace.isVaultSwitchingLocked,
      );
      return;
    }
    if (selected == 'manage') {
      if (widget.isDrawer) {
        widget.onItemSelected?.call();
      }
      if (widget.onManageVaults != null) {
        widget.onManageVaults!();
      } else {
        widget.workspace.openSettingsCategory(SettingsCategory.storage);
      }
      return;
    }
    if (selected.startsWith('switch:')) {
      final entryId = selected.substring('switch:'.length);
      if (entryId != widget.workspace.activeRegisteredVault?.id) {
        await widget.workspace.switchToRegisteredVault(entryId);
      }
    }
  }

  PopupMenuItem<String> _buildVaultMenuEntry({
    required BlinkColorTokens tokens,
    required RegisteredVaultEntry entry,
    required bool isActive,
    required bool isDefault,
    required VaultTaskReport? report,
    required bool isLocked,
  }) {
    final isUnavailable = report != null && !report.isAvailable;
    return PopupMenuItem<String>(
      key: Key('explorer_vault_menu_item_${entry.id}'),
      value: 'switch:${entry.id}',
      enabled: !isLocked,
      child: Row(
        children: <Widget>[
          SizedBox(
            width: 18,
            child: isActive
                ? Icon(
                    Icons.check_rounded,
                    size: 16,
                    color: tokens.accentPrimary,
                  )
                : isUnavailable
                ? Icon(
                    Icons.warning_amber_rounded,
                    size: 15,
                    color: tokens.statusWarn,
                  )
                : null,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              entry.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: BlinkTypography.controlLabel(tokens).copyWith(
                color: isLocked
                    ? tokens.textMuted
                    : isActive
                    ? tokens.accentPrimary
                    : tokens.textPrimary,
              ),
            ),
          ),
          if (isDefault) ...<Widget>[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: tokens.sidebar,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: tokens.borderHairline, width: 1),
              ),
              child: Text(
                '默认',
                style: BlinkTypography.badge(color: tokens.textSecondary)
                    .copyWith(fontSize: 10.5),
              ),
            ),
          ],
          if (isUnavailable) ...<Widget>[
            const SizedBox(width: 4),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: tokens.statusWarnSubtle,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: tokens.statusWarn.withValues(alpha: 0.45),
                  width: 1,
                ),
              ),
              child: Text(
                '不可用',
                style: BlinkTypography.badge(color: tokens.statusWarn)
                    .copyWith(fontSize: 10.5),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildVaultSwitcherTrigger(BlinkColorTokens tokens) {
    final isLocked = widget.workspace.isVaultSwitchingLocked;
    return Expanded(
      child: Align(
        alignment: Alignment.centerLeft,
        child: Tooltip(
          message: isLocked
              ? '当前进程已锁定数据文件夹 (BLINK_VAULT_DIR)'
              : '切换数据文件夹 (Ctrl+Shift+O)',
          child: InkWell(
            key: const Key('explorer_vault_switcher'),
            borderRadius: BorderRadius.circular(6),
            onTap: () => unawaited(_openVaultSwitcherMenu()),
            child: Container(
              key: _vaultSwitcherAnchorKey,
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Flexible(
                    child: Text(
                      widget.workspace.activeVaultDisplayName,
                      key: const Key('explorer_root_folder_name'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.sectionHeading(tokens),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    isLocked
                        ? Icons.lock_outline_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 15,
                    color: isLocked ? tokens.statusWarn : tokens.textSecondary,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(BlinkColorTokens tokens) {
    Widget headerIcon({
      required Key buttonKey,
      required String tooltip,
      required IconData icon,
      required VoidCallback? onPressed,
    }) {
      return IconButton(
        key: buttonKey,
        tooltip: tooltip,
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 26, minHeight: 28),
        onPressed: onPressed,
        icon: Icon(icon, size: 16, color: tokens.textSecondary),
      );
    }

    return Container(
      height: kBlinkWindowChromeHeaderHeight,
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: BlinkWindowDragArea(
        enabled: !widget.isDrawer,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 6, 0),
          child: Row(
            children: <Widget>[
              _buildVaultSwitcherTrigger(tokens),
              headerIcon(
                buttonKey: const Key('explorer_new_note_button'),
                tooltip: '新建笔记 (Ctrl+Shift+N)',
                icon: Icons.note_add_outlined,
                onPressed: _fileWorkspace.hasOpenVault
                    ? () => unawaited(() async {
                        try {
                          await widget.workspace.flushPendingDrafts();
                        } catch (_) {}
                        await _fileWorkspace.createNewNote(
                          folderOsRelPath: _explorer.selectedFolderForNewItem,
                        );
                      }())
                    : null,
              ),
              headerIcon(
                buttonKey: const Key('explorer_new_folder_button'),
                tooltip: '新建文件夹',
                icon: Icons.create_new_folder_outlined,
                onPressed: _fileWorkspace.hasOpenVault
                    ? () => unawaited(_promptNewFolder())
                    : null,
              ),
              PopupMenuButton<FileSortBy>(
                key: const Key('explorer_sort_button'),
                tooltip: '排序方式',
                padding: EdgeInsets.zero,
                color: tokens.canvas,
                surfaceTintColor: Colors.transparent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: tokens.borderHairline, width: 1),
                ),
                style: IconButton.styleFrom(
                  minimumSize: const Size(26, 28),
                  fixedSize: const Size(26, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: Icon(
                  Icons.sort_rounded,
                  size: 16,
                  color: tokens.textSecondary,
                ),
                onSelected: _explorer.setSortBy,
                itemBuilder: (_) => <PopupMenuEntry<FileSortBy>>[
                  _sortMenuItem(tokens, FileSortBy.name, '按名称'),
                  _sortMenuItem(tokens, FileSortBy.mtimeDesc, '按修改时间'),
                  _sortMenuItem(tokens, FileSortBy.createdAtDesc, '按创建时间'),
                  _sortMenuItem(tokens, FileSortBy.kind, '按类型'),
                ],
              ),
              headerIcon(
                buttonKey: const Key('explorer_collapse_all_button'),
                tooltip: '全部折叠',
                icon: Icons.unfold_less_rounded,
                onPressed: _explorer.collapseAll,
              ),
              if (!widget.isDrawer && widget.onCollapse != null)
                headerIcon(
                  buttonKey: const Key('explorer_sidebar_collapse_button'),
                  tooltip: '收起侧边栏 (Ctrl+\\)',
                  icon: Icons.keyboard_double_arrow_left_rounded,
                  onPressed: widget.onCollapse,
                ),
            ],
          ),
        ),
      ),
    );
  }

  PopupMenuItem<FileSortBy> _sortMenuItem(
    BlinkColorTokens tokens,
    FileSortBy value,
    String label,
  ) {
    final active = _explorer.sortBy == value;
    return PopupMenuItem<FileSortBy>(
      key: Key('explorer_sort_${value.name}'),
      value: value,
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              style: BlinkTypography.controlLabel(tokens).copyWith(
                color: active ? tokens.accentPrimary : tokens.textPrimary,
              ),
            ),
          ),
          if (active)
            Icon(Icons.check_rounded, size: 15, color: tokens.accentPrimary),
        ],
      ),
    );
  }

  Widget _buildTreeRow(
    BuildContext context,
    BlinkColorTokens tokens,
    FileTreeNode node,
  ) {
    final isActiveFolderNote =
        node.hasFolderNote &&
        _explorer.activeFilePath != null &&
        isFolderNoteOf(
          node.osRelPath,
          _explorer.activeFilePath!,
          caseInsensitive: _fileWorkspace.vault?.config.caseInsensitive,
        );
    final isActiveFile =
        (node.isFile && _explorer.activeFilePath == node.osRelPath) ||
        isActiveFolderNote;
    final isSelected = _explorer.selectedPath == node.osRelPath;
    final isDropHover = _hoveredDropTargetPath == node.osRelPath;

    final fg = node.isNestedVault
        ? tokens.textMuted
        : isActiveFile
        ? tokens.accentPrimary
        : tokens.textPrimary;
    final bg = isDropHover
        ? tokens.accentSubtle
        : isActiveFile
        ? tokens.accentSubtle
        : isSelected
        ? tokens.borderHairline.withValues(alpha: 0.45)
        : Colors.transparent;

    final iconData = node.isNestedVault
        ? Icons.folder_off_outlined
        : node.isFolder
        ? (node.isExpanded ? Icons.folder_open_outlined : Icons.folder_outlined)
        : iconForVaultFileKind(
            node.fileKind ?? VaultFileKind.other,
            fileName: node.name,
          );

    final TextStyle labelStyle = BlinkTypography.controlLabel(tokens).copyWith(
      fontSize: 13,
      color: fg,
      fontWeight: (isActiveFile || node.hasFolderNote)
          ? FontWeight.w500
          : FontWeight.w400,
      decoration: node.hasFolderNote
          ? TextDecoration.underline
          : TextDecoration.none,
      decorationColor: isActiveFolderNote
          ? tokens.accentPrimary
          : tokens.textSecondary.withValues(alpha: 0.55),
      decorationThickness: 1.0,
    );

    Widget rowContent = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        _treeFocusNode.requestFocus();
        unawaited(_openFileNode(node));
      },
      onSecondaryTapDown: (details) {
        _treeFocusNode.requestFocus();
        _explorer.selectPath(node.osRelPath);
        unawaited(_showNodeContextMenu(context, details.globalPosition, node));
      },
      child: Container(
        key: Key('file_tree_row_${node.osRelPath}'),
        height: kFileTreeRowExtent,
        margin: const EdgeInsets.symmetric(horizontal: 6),
        padding: EdgeInsets.only(left: 4.0 + node.depth * 16.0, right: 8),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(6),
          border: isDropHover
              ? Border.all(color: tokens.accentPrimary, width: 1)
              : null,
        ),
        child: Row(
          children: <Widget>[
            if (node.isFolder)
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  key: Key('file_tree_folder_chevron_${node.osRelPath}'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    _treeFocusNode.requestFocus();
                    _explorer.selectPath(node.osRelPath);
                    _explorer.toggleFolder(node.osRelPath);
                  },
                  child: SizedBox(
                    width: 18,
                    height: kFileTreeRowExtent,
                    child: Center(
                      child: Icon(
                        node.isExpanded
                            ? Icons.keyboard_arrow_down_rounded
                            : Icons.keyboard_arrow_right_rounded,
                        size: 15,
                        color: tokens.textMuted,
                      ),
                    ),
                  ),
                ),
              )
            else
              const SizedBox(width: 18, height: 16),
            const SizedBox(width: 2),
            Icon(
              iconData,
              size: 15,
              color: node.isNestedVault
                  ? tokens.textMuted
                  : isActiveFile
                  ? tokens.accentPrimary
                  : tokens.textSecondary,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: node.hasFolderNote
                  ? MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: Text(
                        node.displayName,
                        key: Key('file_tree_folder_name_${node.osRelPath}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: labelStyle,
                      ),
                    )
                  : Text(
                      node.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: labelStyle,
                    ),
            ),
            if (node.isPrivate) ...<Widget>[
              const SizedBox(width: 4),
              Icon(
                Icons.lock_rounded,
                key: Key('file_tree_lock_${node.osRelPath}'),
                size: 12,
                color: tokens.privacyPrivate,
              ),
            ],
            if (node.isNestedVault) ...<Widget>[
              const SizedBox(width: 4),
              Icon(Icons.block_rounded, size: 12, color: tokens.textMuted),
            ],
          ],
        ),
      ),
    );

    if (!node.isNestedVault) {
      final payload = TreeNodeDragPayload(
        osRelPath: node.osRelPath,
        isFolder: node.isFolder,
      );
      rowContent = _SlopDraggable<TreeNodeDragPayload>(
        data: payload,
        dragStartSlop: kFileTreeDragStartSlop,
        maxSimultaneousDrags: 1,
        allowedButtonsFilter: (buttons) => buttons == kPrimaryButton,
        dragAnchorStrategy: pointerDragAnchorStrategy,
        onDragStarted: () {
          _suppressedRootDropData = null;
          _suppressedRootDropOffset = null;
        },
        onDragEnd: (_) {
          _suppressedRootDropData = null;
          _suppressedRootDropOffset = null;
          _cancelHoverAutoExpand();
          if (mounted &&
              (_hoveredDropTargetPath != null || _rootDropHighlight)) {
            setState(() {
              _hoveredDropTargetPath = null;
              _rootDropHighlight = false;
            });
          }
        },
        feedback: Material(
          color: Colors.transparent,
          child: Container(
            key: Key('file_tree_drag_feedback_${node.osRelPath}'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: tokens.canvas,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: tokens.accentPrimary, width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(iconData, size: 14, color: tokens.accentPrimary),
                const SizedBox(width: 6),
                Text(
                  node.displayName,
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textPrimary,
                  ),
                ),
              ],
            ),
          ),
        ),
        childWhenDragging: Opacity(opacity: 0.45, child: rowContent),
        child: rowContent,
      );
    }

    if (node.isFolder) {
      final folderRow = rowContent;
      rowContent = DragTarget<Object>(
        key: Key('file_tree_drop_${node.osRelPath}'),
        onWillAcceptWithDetails: (details) {
          final ok = _canAcceptDragIntoFolder(details.data, node.osRelPath);
          if (ok) {
            _suppressedRootDropData = null;
            _suppressedRootDropOffset = null;
            if (_hoveredDropTargetPath != node.osRelPath) {
              setState(() => _hoveredDropTargetPath = node.osRelPath);
            }
            _scheduleHoverAutoExpand(node);
          } else if (details.data is TreeNodeDragPayload) {
            _suppressedRootDropData = details.data;
            _suppressedRootDropOffset = details.offset;
          }
          return ok;
        },
        onLeave: (_) {
          if (_hoveredDropTargetPath == node.osRelPath) {
            setState(() => _hoveredDropTargetPath = null);
          }
          _cancelHoverAutoExpand(node.osRelPath);
        },
        onAcceptWithDetails: (details) {
          if (_hoveredDropTargetPath == node.osRelPath) {
            setState(() => _hoveredDropTargetPath = null);
          }
          unawaited(_handleDropIntoFolder(details.data, node.osRelPath));
        },
        builder: (context, _, _) => folderRow,
      );
    }

    return rowContent;
  }

  Widget _buildEmptyTreeState(BlinkColorTokens tokens) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.folder_open_outlined, size: 32, color: tokens.textMuted),
            const SizedBox(height: 10),
            Text(
              '数据文件夹为空',
              style: BlinkTypography.controlLabel(tokens)
                  .copyWith(color: tokens.textSecondary),
            ),
            const SizedBox(height: 6),
            Text(
              '点击上方新建笔记或文件夹，也可以直接拖入外部文件。',
              textAlign: TextAlign.center,
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLegacySidebarPlaceholder(BlinkColorTokens tokens) {
    return Column(
      key: const Key('legacy_explorer_sidebar'),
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
            enabled: !widget.isDrawer,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 0),
              child: Row(
                children: <Widget>[
                  _buildVaultSwitcherTrigger(tokens),
                  if (!widget.isDrawer && widget.onCollapse != null)
                    IconButton(
                      tooltip: '收起侧边栏 (Ctrl+\\)',
                      visualDensity: VisualDensity.compact,
                      onPressed: widget.onCollapse,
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
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '当前为旧版格式数据目录',
                  style: BlinkTypography.controlLabel(tokens),
                ),
                const SizedBox(height: 6),
                Text(
                  '既有小记、笔记、待办与附件仍可正常使用；完成目录升级后即可在此直接管理本地文件夹。',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    if (widget.workspace.requiresMigration &&
                        widget.onOpenMigration != null)
                      FilledButton(
                        key: const Key('legacy_sidebar_open_migration_button'),
                        onPressed: widget.onOpenMigration,
                        child: const Text('升级为文件目录'),
                      ),
                    OutlinedButton(
                      onPressed: () => widget.workspace.setDestination(
                        BlinkNavDestination.notes,
                      ),
                      child: const Text('前往笔记'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _RenameNodeDialog extends StatefulWidget {
  const _RenameNodeDialog({
    required this.node,
    required this.initialText,
    required this.isMdFile,
    required this.isFolderNoteFile,
    required this.caseInsensitive,
  });

  final FileTreeNode node;
  final String initialText;
  final bool isMdFile;
  final bool isFolderNoteFile;
  final bool? caseInsensitive;

  @override
  State<_RenameNodeDialog> createState() => _RenameNodeDialogState();
}

class _RenameNodeDialogState extends State<_RenameNodeDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialText,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final node = widget.node;

    return AlertDialog(
      key: const Key('rename_node_dialog'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      title: Text(
        node.isFolder ? '重命名文件夹' : '重命名文件',
        style: BlinkTypography.sectionHeading(tokens),
      ),
      content: ValueListenableBuilder<TextEditingValue>(
        valueListenable: _controller,
        builder: (context, value, _) {
          var breaksFolderNote = false;
          final trimmed = value.text.trim();
          if (widget.isFolderNoteFile && trimmed.isNotEmpty) {
            var candidateName = sanitizeFileName(trimmed, fallback: node.name);
            if (widget.isMdFile &&
                !candidateName.toLowerCase().endsWith('.md')) {
              candidateName = '$candidateName.md';
            }
            final candidateDest = node.parentOsRelPath.isEmpty
                ? candidateName
                : '${node.parentOsRelPath}/$candidateName';
            breaksFolderNote = doesRenameBreakFolderNote(
              fromOsRelPath: node.osRelPath,
              toOsRelPath: candidateDest,
              caseInsensitive: widget.caseInsensitive,
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              TextField(
                key: const Key('rename_node_input'),
                controller: _controller,
                autofocus: true,
                decoration: InputDecoration(
                  hintText: '输入新名称',
                  suffixText: widget.isMdFile ? '.md' : null,
                  isDense: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onSubmitted: (submitted) =>
                    Navigator.of(context).pop(submitted),
              ),
              if (breaksFolderNote) ...<Widget>[
                const SizedBox(height: 10),
                Container(
                  key: const Key('rename_folder_note_warning'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.statusWarnSubtle,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: tokens.statusWarn.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: tokens.statusWarn,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '改名后将不再作为文件夹笔记',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.statusWarn,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          );
        },
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('rename_node_confirm_button'),
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('确定'),
        ),
      ],
    );
  }
}

/// A [Draggable] variant that requires the pointer to move at least
/// [dragStartSlop] logical pixels (or the device hit slop, whichever is larger)
/// before claiming the gesture arena and starting a drag, with zero artificial
/// time delay once the threshold is crossed.
class _SlopDraggable<T extends Object> extends Draggable<T> {
  const _SlopDraggable({
    required super.child,
    required super.feedback,
    super.data,
    super.childWhenDragging,
    super.dragAnchorStrategy,
    super.maxSimultaneousDrags,
    super.onDragStarted,
    super.onDragEnd,
    super.allowedButtonsFilter,
    this.dragStartSlop = kFileTreeDragStartSlop,
  }) : assert(dragStartSlop >= 0);

  final double dragStartSlop;

  @override
  MultiDragGestureRecognizer createRecognizer(
    GestureMultiDragStartCallback onStart,
  ) {
    return _SlopMultiDragGestureRecognizer(
      dragStartSlop: dragStartSlop,
      debugOwner: this,
      allowedButtonsFilter: allowedButtonsFilter,
    )..onStart = onStart;
  }
}

class _SlopMultiDragGestureRecognizer extends MultiDragGestureRecognizer {
  _SlopMultiDragGestureRecognizer({
    required this.dragStartSlop,
    required super.debugOwner,
    super.allowedButtonsFilter,
  }) : assert(dragStartSlop >= 0);

  final double dragStartSlop;

  @override
  MultiDragPointerState createNewPointerState(PointerDownEvent event) {
    return _SlopMultiDragPointerState(
      event.position,
      event.kind,
      gestureSettings,
      dragStartSlop: dragStartSlop,
    );
  }

  @override
  String get debugDescription => 'slop multidrag';
}

class _SlopMultiDragPointerState extends MultiDragPointerState {
  _SlopMultiDragPointerState(
    super.initialPosition,
    super.kind,
    super.gestureSettings, {
    required this.dragStartSlop,
  });

  final double dragStartSlop;
  GestureMultiDragStartCallback? _starter;

  double get _effectiveSlop =>
      math.max(dragStartSlop, computeHitSlop(kind, gestureSettings));

  bool get _hasExceededSlop =>
      pendingDelta != null && pendingDelta!.distance >= _effectiveSlop;

  @override
  void checkForResolutionAfterMove() {
    assert(pendingDelta != null);
    if (!_hasExceededSlop) {
      return;
    }
    if (_starter != null) {
      final starter = _starter!;
      _starter = null;
      starter(initialPosition);
    } else {
      resolve(GestureDisposition.accepted);
    }
  }

  @override
  void accepted(GestureMultiDragStartCallback starter) {
    assert(_starter == null);
    if (_hasExceededSlop) {
      starter(initialPosition);
    } else {
      _starter = starter;
    }
  }

  @override
  void rejected() {
    _starter = null;
    super.rejected();
  }

  @override
  void dispose() {
    _starter = null;
    super.dispose();
  }
}
