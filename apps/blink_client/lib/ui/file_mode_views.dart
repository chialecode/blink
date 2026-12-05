import 'dart:async';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/editor_controller.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/bfm_preview_view.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';
import 'package:blink_client/ui/file_info_viewer.dart';
import 'package:blink_client/ui/file_tab_bar.dart';

/// Shared generalized multi-tab workbench for format 2 `文件` and `笔记` modes
/// (`DEC-035`, `docs/ui.md` §4.5).
///
/// Renders [BlinkFileTabBar] above whichever [FileOpener] is active for the
/// current tab (Markdown editor, Image Viewer, File Info fallback, or future
/// wave openers), or [BlinkFileEmptyTabCanvas] when all tabs are closed.
class BlinkFileTabWorkbench extends StatelessWidget {
  const BlinkFileTabWorkbench({
    required this.workspace,
    this.onExpandSidebar,
    this.showExpandSidebarButton = false,
    this.onNewNote,
    this.onOpenHistory,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final VoidCallback? onExpandSidebar;
  final bool showExpandSidebarButton;
  final Future<void> Function()? onNewNote;
  final ValueChanged<VaultFileRecord>? onOpenHistory;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final fileWorkspace = workspace.fileWorkspace;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[workspace, fileWorkspace]),
      builder: (context, _) {
        final activeTab = fileWorkspace.activeTab;
        final fileVault = workspace.fileVault;

        Widget body;
        if (activeTab == null || fileVault == null || !fileVault.isOpen) {
          body = BlinkFileEmptyTabCanvas(
            fileWorkspace: fileWorkspace,
            onNewNote: () {
              if (onNewNote != null) {
                unawaited(onNewNote!());
              } else {
                unawaited(fileWorkspace.createNewNote());
              }
            },
          );
        } else {
          final opener = workspace.openerRegistry.resolveOpener(
            activeTab.record,
            preferredId: activeTab.openerId,
          );
          final availableOpeners = workspace.openerRegistry.openersFor(
            activeTab.record,
          );
          final diskFile = fileVault.layout.fileOf(activeTab.osRelPath);
          final siblings = fileWorkspace.siblingFilesFor(
            activeTab.record,
            kind: activeTab.kind == VaultFileKind.image
                ? VaultFileKind.image
                : null,
          );
          final openerCtx = FileOpenerContext(
            file: activeTab.record,
            diskFile: diskFile,
            vault: fileVault,
            isPrivate: activeTab.isPrivate,
            availableOpeners: availableOpeners,
            activeOpenerId: opener.id,
            shellLauncher: workspace.shellLauncher,
            siblingFiles: siblings,
            onSwitchOpener: (nextId) =>
                fileWorkspace.switchTabOpener(activeTab.fileId, nextId),
            onOpenFile: (targetFileId) => fileWorkspace.openFile(
              targetFileId,
              activate: true,
              revealInTree: true,
            ),
            onRevealInTree: workspace.revealFileInExplorerTree,
            onRevealInSystemExplorer: fileWorkspace.revealInSystemExplorer,
            onOpenWithDefaultApp: fileWorkspace.openWithDefaultApp,
            onCopyPath: fileWorkspace.copyPath,
            onCopyImageFile: fileWorkspace.copyImageFile,
            onMoveToTrash: (relPath) async {
              await fileWorkspace.moveToTrash(relPath);
            },
            onNotifyBanner: (msg, {bool isError = false}) =>
                workspace.showBanner(msg, isError: isError),
            onOpenHistory: onOpenHistory,
          );
          body = opener.buildView(context, openerCtx);
        }

        return ColoredBox(
          key: const Key('file_tab_workbench'),
          color: tokens.canvas,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              BlinkFileTabBar(
                workspace: workspace,
                onExpandSidebar: onExpandSidebar,
                showExpandSidebarButton: showExpandSidebarButton,
                onBeforeSwitchOrCloseTab: workspace.flushPendingDrafts,
                onNewNote: onNewNote,
                onRevealInTree: workspace.revealFileInExplorerTree,
              ),
              Expanded(child: body),
            ],
          ),
        );
      },
    );
  }
}

/// Calm non-blocking view shown on `文件` destination when an existing format 1
/// vault is open (ready for `#71` migration handoff while keeping format 1 usable).
class BlinkLegacyExplorerPage extends StatelessWidget {
  const BlinkLegacyExplorerPage({
    required this.workspace,
    this.onExpandSidebar,
    this.showExpandSidebarButton = false,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final VoidCallback? onExpandSidebar;
  final bool showExpandSidebarButton;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final trailingInset = BlinkWindowChromeScope.trailingInsetOf(context);

    return ColoredBox(
      key: const Key('legacy_explorer_page'),
      color: tokens.canvas,
      child: Column(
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
              child: Padding(
                padding: EdgeInsets.only(
                  left: 16,
                  right: trailingInset > 0 ? trailingInset : 16,
                ),
                child: Row(
                  children: <Widget>[
                    if (showExpandSidebarButton &&
                        onExpandSidebar != null) ...<Widget>[
                      IconButton(
                        tooltip: '展开侧边栏',
                        visualDensity: VisualDensity.compact,
                        onPressed: onExpandSidebar,
                        icon: Icon(
                          Icons.menu_open_rounded,
                          size: 18,
                          color: tokens.textSecondary,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: IgnorePointer(
                        child: Text(
                          '文件',
                          style: BlinkTypography.heroHeading(tokens),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(
                        Icons.folder_outlined,
                        size: 40,
                        color: tokens.textMuted,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '当前数据文件夹使用旧版格式',
                        textAlign: TextAlign.center,
                        style: BlinkTypography.heroHeading(tokens),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '你的全部小记、笔记、待办与附件仍可正常读写。升级为新版文件目录格式后，即可在“文件”首页直接按文件夹管理 Markdown 与各类媒体文件。',
                        textAlign: TextAlign.center,
                        style: BlinkTypography.body(
                          tokens,
                          color: tokens.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        alignment: WrapAlignment.center,
                        children: <Widget>[
                          FilledButton(
                            onPressed: () => workspace.setDestination(
                              BlinkNavDestination.notes,
                            ),
                            child: const Text('前往笔记'),
                          ),
                          OutlinedButton(
                            onPressed: () => workspace.setDestination(
                              BlinkNavDestination.memos,
                            ),
                            child: const Text('前往小记'),
                          ),
                        ],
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
  }
}

// =============================================================================
// Format 2 Notes Mode Sidebar (`笔记`)
// =============================================================================

/// Format 2 Notes sidebar (`docs/ui.md` §4.5): displays every Markdown/text
/// note outside `<blinksDir>` with its folder path subtitle and `⋯ → 在文件树中显示`.
class BlinkFileNotesSidebar extends StatelessWidget {
  const BlinkFileNotesSidebar({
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
    final fileWorkspace = workspace.fileWorkspace;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[workspace, fileWorkspace]),
      builder: (context, _) {
        final filter = workspace.selectedNoteFilter;
        final selectedTag = workspace.selectedNoteTag;
        final allNotes = fileWorkspace.allNotes;
        final privateCount = allNotes.where((n) => n.isPrivate).length;
        final trashItems = fileWorkspace.trashItems;

        final filteredNotes = allNotes
            .where((note) {
              switch (filter) {
                case NoteFilterKind.all:
                  return true;
                case NoteFilterKind.privateOnly:
                  return note.isPrivate;
                case NoteFilterKind.tag:
                  return selectedTag == null || note.tags.contains(selectedTag);
                case NoteFilterKind.trash:
                  return false;
              }
            })
            .toList(growable: false);

        final tagCounts = <String, int>{};
        for (final note in allNotes) {
          for (final tag in note.tags) {
            tagCounts[tag] = (tagCounts[tag] ?? 0) + 1;
          }
        }
        final sortedTags = tagCounts.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));

        return Column(
          key: const Key('file_notes_sidebar'),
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
                            '笔记',
                            style: BlinkTypography.sectionHeading(tokens),
                          ),
                        ),
                      ),
                      if (!isDrawer && onCollapse != null)
                        IconButton(
                          key: const Key('notes_sidebar_collapse_button'),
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
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: FilledButton.icon(
                key: const Key('new_note_button'),
                onPressed: fileWorkspace.hasOpenVault
                    ? () async {
                        try {
                          await workspace.flushPendingDrafts();
                        } catch (_) {}
                        final created = await fileWorkspace.createNewNote();
                        if (created != null) {
                          onItemSelected?.call();
                        }
                      }
                    : null,
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('新建笔记'),
              ),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  _ModeFilterPill(
                    pillKey: const Key('notes_filter_all'),
                    label: '全部',
                    count: allNotes.length,
                    selected: filter == NoteFilterKind.all,
                    onTap: () => workspace.selectNoteFilter(NoteFilterKind.all),
                  ),
                  _ModeFilterPill(
                    pillKey: const Key('notes_filter_private'),
                    label: '私密',
                    icon: Icons.lock_outline_rounded,
                    count: privateCount,
                    accentOverride: tokens.privacyPrivate,
                    selected: filter == NoteFilterKind.privateOnly,
                    onTap: () =>
                        workspace.selectNoteFilter(NoteFilterKind.privateOnly),
                  ),
                  _ModeFilterPill(
                    pillKey: const Key('notes_filter_trash'),
                    label: '回收站',
                    count: trashItems.length,
                    selected: filter == NoteFilterKind.trash,
                    onTap: () =>
                        workspace.selectNoteFilter(NoteFilterKind.trash),
                  ),
                ],
              ),
            ),
            if (filter == NoteFilterKind.tag &&
                selectedTag != null) ...<Widget>[
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: InputChip(
                    label: Text('#$selectedTag'),
                    backgroundColor: tokens.accentSubtle,
                    side: BorderSide(color: tokens.accentPrimary),
                    labelStyle: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.accentPrimary,
                    ),
                    onDeleted: () =>
                        workspace.selectNoteFilter(NoteFilterKind.all),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 8),
            Divider(height: 1, color: tokens.borderHairline),
            Expanded(
              child: filter == NoteFilterKind.trash
                  ? _buildTrashList(context, tokens, fileWorkspace, trashItems)
                  : filteredNotes.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          filter == NoteFilterKind.privateOnly
                              ? '暂无私密笔记'
                              : '暂无笔记，点击上方新建',
                          textAlign: TextAlign.center,
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        ),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
                      itemCount: filteredNotes.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 4),
                      itemBuilder: (context, index) {
                        final note = filteredNotes[index];
                        final selected =
                            fileWorkspace.activeTabFileId == note.record.fileId;
                        return _FileNoteListTile(
                          note: note,
                          selected: selected,
                          onTap: () async {
                            try {
                              await workspace.flushPendingDrafts();
                            } catch (_) {}
                            fileWorkspace.openFile(
                              note.record.fileId,
                              activate: true,
                              revealInTree: false,
                            );
                            onItemSelected?.call();
                          },
                          onRevealInTree: () => workspace
                              .revealFileInExplorerTree(note.record.osRelPath),
                          onRevealInSystemExplorer: () => unawaited(
                            fileWorkspace.revealInSystemExplorer(
                              note.record.osRelPath,
                            ),
                          ),
                          onMoveToTrash: () => unawaited(
                            fileWorkspace.moveToTrash(note.record.osRelPath),
                          ),
                        );
                      },
                    ),
            ),
            if (sortedTags.isNotEmpty) ...<Widget>[
              Divider(height: 1, color: tokens.borderHairline),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: <Widget>[
                    for (final entry in sortedTags.take(10))
                      InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => workspace.selectNoteFilter(
                          NoteFilterKind.tag,
                          tag: entry.key,
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color:
                                selectedTag == entry.key &&
                                    filter == NoteFilterKind.tag
                                ? tokens.accentSubtle
                                : tokens.canvas,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color:
                                  selectedTag == entry.key &&
                                      filter == NoteFilterKind.tag
                                  ? tokens.accentPrimary
                                  : tokens.borderHairline,
                            ),
                          ),
                          child: Text(
                            '#${entry.key} ${entry.value}',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color:
                                  selectedTag == entry.key &&
                                      filter == NoteFilterKind.tag
                                  ? tokens.accentPrimary
                                  : tokens.textSecondary,
                            ),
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
    );
  }

  Widget _buildTrashList(
    BuildContext context,
    BlinkColorTokens tokens,
    FileWorkspaceController fileWorkspace,
    List<TrashItem> items,
  ) {
    if (items.isEmpty) {
      return Center(
        child: Text(
          '回收站为空',
          style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
        ),
      );
    }
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '回收站共 ${items.length} 项',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textMuted,
                  ),
                ),
              ),
              TextButton(
                key: const Key('file_trash_empty_button'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: tokens.statusErr,
                ),
                onPressed: () => unawaited(
                  _confirmAndEmptyFileTrash(
                    context,
                    fileWorkspace,
                    items.length,
                  ),
                ),
                child: const Text('清空'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
            itemCount: items.length,
            separatorBuilder: (_, _) => const SizedBox(height: 4),
            itemBuilder: (context, index) {
              final item = items[index];
              return Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: tokens.canvas,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: tokens.borderHairline, width: 1),
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            pathBasename(item.originalOsRelPath),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: BlinkTypography.controlLabel(tokens),
                          ),
                          Text(
                            item.originalOsRelPath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      key: Key('file_trash_restore_${item.trashId}'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () => unawaited(
                        fileWorkspace.restoreFromTrash(item.trashId),
                      ),
                      child: const Text('还原'),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _FileNoteListTile extends StatelessWidget {
  const _FileNoteListTile({
    required this.note,
    required this.selected,
    required this.onTap,
    required this.onRevealInTree,
    required this.onRevealInSystemExplorer,
    required this.onMoveToTrash,
  });

  final FileNoteItem note;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onRevealInTree;
  final VoidCallback onRevealInSystemExplorer;
  final VoidCallback onMoveToTrash;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return InkWell(
      key: Key('file_note_tile_${note.record.fileId}'),
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
        decoration: BoxDecoration(
          color: selected ? tokens.accentSubtle : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          note.displayTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: BlinkTypography.controlLabel(tokens).copyWith(
                            color: selected
                                ? tokens.accentPrimary
                                : tokens.textPrimary,
                          ),
                        ),
                      ),
                      if (note.isPrivate) ...<Widget>[
                        const SizedBox(width: 4),
                        Icon(
                          Icons.lock_rounded,
                          size: 12,
                          color: tokens.privacyPrivate,
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: <Widget>[
                      Icon(
                        Icons.folder_outlined,
                        size: 12,
                        color: tokens.textMuted,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          note.folderDisplayPath,
                          key: Key('file_note_folder_${note.record.fileId}'),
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
                ],
              ),
            ),
            PopupMenuButton<String>(
              key: Key('file_note_more_${note.record.fileId}'),
              tooltip: '更多操作',
              padding: EdgeInsets.zero,
              color: tokens.canvas,
              surfaceTintColor: Colors.transparent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(color: tokens.borderHairline, width: 1),
              ),
              style: IconButton.styleFrom(
                minimumSize: const Size(26, 26),
                fixedSize: const Size(26, 26),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: Icon(
                Icons.more_horiz_rounded,
                size: 16,
                color: tokens.textMuted,
              ),
              onSelected: (action) {
                switch (action) {
                  case 'reveal_tree':
                    onRevealInTree();
                  case 'reveal_os':
                    onRevealInSystemExplorer();
                  case 'trash':
                    onMoveToTrash();
                }
              },
              itemBuilder: (_) => <PopupMenuEntry<String>>[
                const PopupMenuItem<String>(
                  key: Key('mode_menu_reveal_in_tree'),
                  value: 'reveal_tree',
                  child: Text('在文件树中显示'),
                ),
                const PopupMenuItem<String>(
                  value: 'reveal_os',
                  child: Text('在系统资源管理器中显示'),
                ),
                const PopupMenuDivider(),
                PopupMenuItem<String>(
                  value: 'trash',
                  child: Text(
                    '移入回收站',
                    style: BlinkTypography.body(
                      tokens,
                      color: tokens.statusErr,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// =============================================================================
// Format 2 Blinks Mode (`小记`)
// =============================================================================

/// Format 2 Blinks sidebar (`小记`): filter pills & tags over `<blinksDir>`.
class BlinkFileMemosSidebar extends StatelessWidget {
  const BlinkFileMemosSidebar({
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
    final fileWorkspace = workspace.fileWorkspace;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[workspace, fileWorkspace]),
      builder: (context, _) {
        final blinks = fileWorkspace.allBlinks;
        final now = DateTime.now();
        final todayCount = blinks
            .where(
              (b) =>
                  b.createdAtLocal.year == now.year &&
                  b.createdAtLocal.month == now.month &&
                  b.createdAtLocal.day == now.day,
            )
            .length;
        final privateCount = blinks.where((b) => b.isPrivate).length;
        final trashCount = fileWorkspace.trashItems.length;
        final filter = workspace.selectedMemoFilter;
        final selectedTag = workspace.selectedMemoTag;

        final tagCounts = <String, int>{};
        for (final item in blinks) {
          for (final tag in item.tags) {
            tagCounts[tag] = (tagCounts[tag] ?? 0) + 1;
          }
        }
        final sortedTags = tagCounts.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));

        Widget filterRow({
          required Key itemKey,
          required MemoFilterKind kind,
          required IconData icon,
          required String label,
          required int count,
          Color? accentOverride,
        }) {
          final selected = filter == kind;
          final fg = selected
              ? (accentOverride ?? tokens.accentPrimary)
              : tokens.textPrimary;
          return InkWell(
            key: itemKey,
            borderRadius: BorderRadius.circular(8),
            onTap: () {
              workspace.selectMemoFilter(kind);
              onItemSelected?.call();
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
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
                        ? (accentOverride ?? tokens.accentPrimary)
                        : tokens.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      style: BlinkTypography.controlLabel(tokens)
                          .copyWith(color: fg),
                    ),
                  ),
                  Text(
                    '$count',
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textMuted,
                    ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                  ),
                ],
              ),
            ),
          );
        }

        return Column(
          key: const Key('file_memos_sidebar'),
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
                            '小记',
                            style: BlinkTypography.sectionHeading(tokens),
                          ),
                        ),
                      ),
                      if (!isDrawer && onCollapse != null)
                        IconButton(
                          tooltip: '收起侧边栏 (Ctrl+\\)',
                          visualDensity: VisualDensity.compact,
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
                padding: const EdgeInsets.all(10),
                children: <Widget>[
                  filterRow(
                    itemKey: const Key('memos_filter_all'),
                    kind: MemoFilterKind.all,
                    icon: Icons.bolt_rounded,
                    label: '全部小记',
                    count: blinks.length,
                  ),
                  filterRow(
                    itemKey: const Key('memos_filter_today'),
                    kind: MemoFilterKind.today,
                    icon: Icons.today_rounded,
                    label: '今日',
                    count: todayCount,
                  ),
                  filterRow(
                    itemKey: const Key('memos_filter_private'),
                    kind: MemoFilterKind.privateOnly,
                    icon: Icons.lock_outline_rounded,
                    label: '私密',
                    count: privateCount,
                    accentOverride: tokens.privacyPrivate,
                  ),
                  filterRow(
                    itemKey: const Key('memos_filter_trash'),
                    kind: MemoFilterKind.trash,
                    icon: Icons.delete_outline_rounded,
                    label: '回收站',
                    count: trashCount,
                  ),
                  if (sortedTags.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 12),
                    Divider(height: 1, color: tokens.borderHairline),
                    const SizedBox(height: 10),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Text(
                        '标签',
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: tokens.textMuted,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (final entry in sortedTags)
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () {
                          workspace.selectMemoFilter(
                            MemoFilterKind.tag,
                            tag: entry.key,
                          );
                          onItemSelected?.call();
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color:
                                filter == MemoFilterKind.tag &&
                                    selectedTag == entry.key
                                ? tokens.accentSubtle
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  '#${entry.key}',
                                  style: BlinkTypography.metaLabel(
                                    tokens,
                                    color:
                                        filter == MemoFilterKind.tag &&
                                            selectedTag == entry.key
                                        ? tokens.accentPrimary
                                        : tokens.textSecondary,
                                  ),
                                ),
                              ),
                              Text(
                                '${entry.value}',
                                style: BlinkTypography.metaLabel(
                                  tokens,
                                  color: tokens.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Format 2 Blinks chat-bubble stream & bottom capture capsule (`小记`).
class BlinkFileMemosPage extends StatefulWidget {
  const BlinkFileMemosPage({
    required this.workspace,
    this.isMobile = false,
    this.onOpenDrawer,
    this.onExpandSidebar,
    this.showExpandSidebarButton = false,
    this.onOpenSearch,
    this.composerFocusNode,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final bool isMobile;
  final VoidCallback? onOpenDrawer;
  final VoidCallback? onExpandSidebar;
  final bool showExpandSidebarButton;
  final VoidCallback? onOpenSearch;
  final FocusNode? composerFocusNode;

  @override
  State<BlinkFileMemosPage> createState() => _BlinkFileMemosPageState();
}

class _BlinkFileMemosPageState extends State<BlinkFileMemosPage> {
  final BlinkSyntaxTextController _composerController =
      BlinkSyntaxTextController();
  FocusNode? _ownedFocusNode;
  bool _isPrivate = false;
  bool _sending = false;
  FileBlinkItem? _editingBlink;

  FocusNode get _focusNode =>
      widget.composerFocusNode ?? (_ownedFocusNode ??= FocusNode());

  @override
  void initState() {
    super.initState();
    _focusNode.onKeyEvent = _handleComposerKeyEvent;
  }

  @override
  void dispose() {
    _focusNode.onKeyEvent = null;
    _ownedFocusNode?.dispose();
    _composerController.dispose();
    super.dispose();
  }

  KeyEventResult _handleComposerKeyEvent(FocusNode node, KeyEvent event) {
    return BlinkSyntaxTextController.handleImeFirstKeyEvent(
      _composerController.value,
      event,
      onSubmit: () => unawaited(_submit()),
    );
  }

  Future<void> _submit() async {
    if (_sending || _composerController.isComposing) {
      return;
    }
    final text = _composerController.text.trim();
    if (text.isEmpty) {
      return;
    }
    setState(() => _sending = true);
    try {
      final fileWorkspace = widget.workspace.fileWorkspace;
      final VaultFileRecord? saved;
      if (_editingBlink != null) {
        final target = _editingBlink!;
        saved = await fileWorkspace.updateMarkdownFile(
          fileId: target.record.fileId,
          bodyMd: text,
          isPrivate: _isPrivate,
          allowPrivacyDowngrade: target.isPrivate && !_isPrivate,
        );
      } else {
        saved = await fileWorkspace.createBlink(
          bodyMd: text,
          isPrivate: _isPrivate,
        );
      }
      if (saved != null) {
        _editingBlink = null;
        _composerController.clear();
        _isPrivate = false;
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final fileWorkspace = widget.workspace.fileWorkspace;
    final trailingInset = BlinkWindowChromeScope.trailingInsetOf(context);

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        widget.workspace,
        fileWorkspace,
      ]),
      builder: (context, _) {
        final filter = widget.workspace.selectedMemoFilter;
        final selectedTag = widget.workspace.selectedMemoTag;
        final now = DateTime.now();
        final filtered = fileWorkspace.allBlinks
            .where((b) {
              switch (filter) {
                case MemoFilterKind.all:
                  return true;
                case MemoFilterKind.today:
                  return b.createdAtLocal.year == now.year &&
                      b.createdAtLocal.month == now.month &&
                      b.createdAtLocal.day == now.day;
                case MemoFilterKind.privateOnly:
                  return b.isPrivate;
                case MemoFilterKind.tag:
                  return selectedTag == null || b.tags.contains(selectedTag);
                case MemoFilterKind.trash:
                  return false;
              }
            })
            .toList(growable: false);

        return ColoredBox(
          key: const Key('file_memos_page'),
          color: tokens.canvas,
          child: Column(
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
                  child: Padding(
                    padding: EdgeInsets.only(
                      left: 16,
                      right: trailingInset > 0 ? trailingInset : 12,
                    ),
                    child: Row(
                      children: <Widget>[
                        if (widget.showExpandSidebarButton &&
                            widget.onExpandSidebar != null) ...<Widget>[
                          IconButton(
                            tooltip: '展开侧边栏',
                            visualDensity: VisualDensity.compact,
                            onPressed: widget.onExpandSidebar,
                            icon: Icon(
                              Icons.menu_open_rounded,
                              size: 18,
                              color: tokens.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ] else if (widget.onOpenDrawer != null) ...<Widget>[
                          IconButton(
                            tooltip: '菜单',
                            visualDensity: VisualDensity.compact,
                            onPressed: widget.onOpenDrawer,
                            icon: Icon(
                              Icons.menu_rounded,
                              size: 18,
                              color: tokens.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: IgnorePointer(
                            child: Text(
                              filter == MemoFilterKind.trash ? '回收站' : '小记',
                              style: BlinkTypography.heroHeading(tokens),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: filter == MemoFilterKind.trash
                    ? _buildTrashBody(tokens, fileWorkspace)
                    : filtered.isEmpty
                    ? Center(
                        child: Text(
                          '在下方记下你的第一条想法吧',
                          style: BlinkTypography.body(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                        itemCount: filtered.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 10),
                        itemBuilder: (context, index) {
                          final blink = filtered[index];
                          return Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 740),
                              child: _FileBlinkCard(
                                blink: blink,
                                onEdit: () {
                                  setState(() {
                                    _editingBlink = blink;
                                    _composerController.text = blink.bodyMd;
                                    _isPrivate = blink.isPrivate;
                                  });
                                  _focusNode.requestFocus();
                                },
                                onPromoteToNote: () => unawaited(
                                  fileWorkspace.promoteBlinkToNote(blink).then((
                                    created,
                                  ) {
                                    if (created != null) {
                                      widget.workspace.setDestination(
                                        BlinkNavDestination.notes,
                                      );
                                    }
                                  }),
                                ),
                                onRevealInTree: () =>
                                    widget.workspace.revealFileInExplorerTree(
                                      blink.record.osRelPath,
                                    ),
                                onOpenAsFile: () {
                                  fileWorkspace.openFile(
                                    blink.record.fileId,
                                    activate: true,
                                    revealInTree: true,
                                  );
                                  widget.workspace.setDestination(
                                    BlinkNavDestination.explorer,
                                  );
                                },
                                onCopy: () async {
                                  await Clipboard.setData(
                                    ClipboardData(text: blink.bodyMd),
                                  );
                                  widget.workspace.showBanner('已复制小记内容。');
                                },
                                onTrash: () => unawaited(
                                  fileWorkspace.moveToTrash(
                                    blink.record.osRelPath,
                                  ),
                                ),
                                onToggleTaskLine: (lineIndex, nextStatus) =>
                                    unawaited(
                                      fileWorkspace.toggleBlinkTaskLine(
                                        blink,
                                        lineIndex: lineIndex,
                                        nextStatus: nextStatus,
                                      ),
                                    ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              if (filter != MemoFilterKind.trash) _buildComposerCapsule(tokens),
            ],
          ),
        );
      },
    );
  }

  Widget _buildTrashBody(
    BlinkColorTokens tokens,
    FileWorkspaceController fileWorkspace,
  ) {
    final items = fileWorkspace.trashItems;
    if (items.isEmpty) {
      return Center(
        child: Text(
          '回收站为空',
          style: BlinkTypography.body(tokens, color: tokens.textMuted),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(20),
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final item = items[index];
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 740),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: tokens.sidebar,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: tokens.borderHairline, width: 1),
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          pathBasename(item.originalOsRelPath),
                          style: BlinkTypography.controlLabel(tokens),
                        ),
                        Text(
                          item.originalOsRelPath,
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  OutlinedButton(
                    onPressed: () =>
                        unawaited(fileWorkspace.restoreFromTrash(item.trashId)),
                    child: const Text('还原'),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    key: Key('file_trash_purge_${item.trashId}'),
                    onPressed: () => unawaited(
                      _confirmAndPurgeFileTrashItem(
                        context,
                        fileWorkspace,
                        item,
                      ),
                    ),
                    child: Text(
                      '彻底删除',
                      style: BlinkTypography.controlLabel(tokens)
                          .copyWith(color: tokens.statusErr),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildComposerCapsule(BlinkColorTokens tokens) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 740),
          child: Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 12, 8),
            decoration: BoxDecoration(
              color: tokens.sidebar,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: tokens.borderHairline, width: 1),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (_editingBlink != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: <Widget>[
                        Text(
                          '正在编辑小记',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.accentPrimary,
                          ),
                        ),
                        const Spacer(),
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () {
                            setState(() {
                              _editingBlink = null;
                              _composerController.clear();
                              _isPrivate = false;
                            });
                          },
                          child: const Text('取消'),
                        ),
                      ],
                    ),
                  ),
                TextField(
                  key: const Key('file_memo_composer_input'),
                  controller: _composerController,
                  focusNode: _focusNode,
                  minLines: 1,
                  maxLines: 6,
                  style: BlinkTypography.editorBody(tokens),
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    isDense: true,
                    hintText: '写一条小记… (Ctrl+Enter 发送)',
                    hintStyle: BlinkTypography.body(
                      tokens,
                      color: tokens.textMuted,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: <Widget>[
                    InkWell(
                      key: const Key('file_memo_private_toggle'),
                      borderRadius: BorderRadius.circular(999),
                      onTap: () => setState(() => _isPrivate = !_isPrivate),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: _isPrivate
                              ? tokens.privacySubtle
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: _isPrivate
                                ? tokens.privacyPrivate
                                : tokens.borderHairline,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(
                              _isPrivate
                                  ? Icons.lock_rounded
                                  : Icons.lock_open_rounded,
                              size: 13,
                              color: _isPrivate
                                  ? tokens.privacyPrivate
                                  : tokens.textSecondary,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '私密',
                              style: BlinkTypography.metaLabel(
                                tokens,
                                color: _isPrivate
                                    ? tokens.privacyPrivate
                                    : tokens.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const Spacer(),
                    FilledButton(
                      key: const Key('file_memo_submit_button'),
                      onPressed: _sending ? null : () => unawaited(_submit()),
                      child: Text(_editingBlink != null ? '保存' : '发送'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FileBlinkCard extends StatelessWidget {
  const _FileBlinkCard({
    required this.blink,
    required this.onEdit,
    required this.onPromoteToNote,
    required this.onRevealInTree,
    required this.onOpenAsFile,
    required this.onCopy,
    required this.onTrash,
    required this.onToggleTaskLine,
  });

  final FileBlinkItem blink;
  final VoidCallback onEdit;
  final VoidCallback onPromoteToNote;
  final VoidCallback onRevealInTree;
  final VoidCallback onOpenAsFile;
  final VoidCallback onCopy;
  final VoidCallback onTrash;
  final void Function(int lineIndex, TaskStatus nextStatus) onToggleTaskLine;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final dt = blink.createdAtLocal;
    final stamp =
        '${dt.year.toString().padLeft(4, '0')}-'
        '${dt.month.toString().padLeft(2, '0')}-'
        '${dt.day.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:'
        '${dt.minute.toString().padLeft(2, '0')}';

    return Container(
      key: Key('file_blink_card_${blink.record.fileId}'),
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 12),
      decoration: BoxDecoration(
        color: tokens.sidebar,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: tokens.borderHairline, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                stamp,
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.textMuted,
                ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
              ),
              if (blink.isPrivate) ...<Widget>[
                const SizedBox(width: 6),
                Icon(
                  Icons.lock_rounded,
                  size: 12,
                  color: tokens.privacyPrivate,
                ),
              ],
              const Spacer(),
              PopupMenuButton<String>(
                key: Key('file_blink_more_${blink.record.fileId}'),
                tooltip: '更多操作',
                padding: EdgeInsets.zero,
                color: tokens.canvas,
                surfaceTintColor: Colors.transparent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: tokens.borderHairline, width: 1),
                ),
                style: IconButton.styleFrom(
                  minimumSize: const Size(26, 26),
                  fixedSize: const Size(26, 26),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: Icon(
                  Icons.more_horiz_rounded,
                  size: 16,
                  color: tokens.textMuted,
                ),
                onSelected: (action) {
                  switch (action) {
                    case 'edit':
                      onEdit();
                    case 'promote':
                      onPromoteToNote();
                    case 'open':
                      onOpenAsFile();
                    case 'reveal_tree':
                      onRevealInTree();
                    case 'copy':
                      onCopy();
                    case 'trash':
                      onTrash();
                  }
                },
                itemBuilder: (_) => <PopupMenuEntry<String>>[
                  const PopupMenuItem<String>(value: 'edit', child: Text('编辑')),
                  const PopupMenuItem<String>(
                    value: 'promote',
                    child: Text('转为笔记'),
                  ),
                  const PopupMenuItem<String>(
                    value: 'open',
                    child: Text('在标签页打开'),
                  ),
                  const PopupMenuItem<String>(
                    key: Key('mode_menu_reveal_in_tree'),
                    value: 'reveal_tree',
                    child: Text('在文件树中显示'),
                  ),
                  const PopupMenuItem<String>(value: 'copy', child: Text('复制')),
                  const PopupMenuDivider(),
                  PopupMenuItem<String>(
                    value: 'trash',
                    child: Text(
                      '移入回收站',
                      style: BlinkTypography.body(
                        tokens,
                        color: tokens.statusErr,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 6),
          BfmPreviewView(
            bodyMd: blink.bodyMd,
            onToggleTaskLine: onToggleTaskLine,
          ),
        ],
      ),
    );
  }
}

/// Confirmation dialog for irreversible format-2 Trash empty (`DEC-034`).
Future<void> _confirmAndEmptyFileTrash(
  BuildContext context,
  FileWorkspaceController fileWorkspace,
  int itemCount,
) async {
  final tokens = BlinkColorTokens.of(context);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) {
      return AlertDialog(
        key: const Key('file_trash_empty_dialog'),
        backgroundColor: tokens.canvas,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: tokens.borderHairline, width: 1),
        ),
        title: Text('清空回收站？', style: BlinkTypography.sectionHeading(tokens)),
        content: Text(
          '将彻底删除回收站中的 $itemCount 项内容，此操作无法撤销。',
          style: BlinkTypography.body(tokens, color: tokens.textSecondary),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('file_trash_empty_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('file_trash_empty_confirm'),
            style: FilledButton.styleFrom(backgroundColor: tokens.statusErr),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清空回收站'),
          ),
        ],
      );
    },
  );
  if (confirmed == true) {
    await fileWorkspace.emptyTrash();
  }
}

/// Confirmation dialog for irreversible single-item format-2 Trash purge
/// (`DEC-034`).
Future<void> _confirmAndPurgeFileTrashItem(
  BuildContext context,
  FileWorkspaceController fileWorkspace,
  TrashItem item,
) async {
  final tokens = BlinkColorTokens.of(context);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) {
      return AlertDialog(
        key: const Key('file_trash_purge_dialog'),
        backgroundColor: tokens.canvas,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: tokens.borderHairline, width: 1),
        ),
        title: Text('彻底删除？', style: BlinkTypography.sectionHeading(tokens)),
        content: Text(
          '将彻底删除“${pathBasename(item.originalOsRelPath)}”，此操作无法撤销。',
          style: BlinkTypography.body(tokens, color: tokens.textSecondary),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('file_trash_purge_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('file_trash_purge_confirm'),
            style: FilledButton.styleFrom(backgroundColor: tokens.statusErr),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('彻底删除'),
          ),
        ],
      );
    },
  );
  if (confirmed == true) {
    await fileWorkspace.purgeTrashItem(item.trashId);
  }
}

// =============================================================================
// Format 2 Tasks Mode (`待办`)
// =============================================================================

/// Format 2 Tasks sidebar (`待办`).
class BlinkFileTasksSidebar extends StatelessWidget {
  const BlinkFileTasksSidebar({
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
    final fileWorkspace = workspace.fileWorkspace;

    return ListenableBuilder(
      listenable: fileWorkspace,
      builder: (context, _) {
        final activeStatus = fileWorkspace.taskStatusFilter;
        final activePrivacy = fileWorkspace.taskPrivacyFilter;

        Widget row({
          required Key itemKey,
          required String label,
          required IconData icon,
          required bool selected,
          required VoidCallback onTap,
        }) {
          return InkWell(
            key: itemKey,
            borderRadius: BorderRadius.circular(8),
            onTap: () {
              onTap();
              onItemSelected?.call();
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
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
                        : tokens.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      style: BlinkTypography.controlLabel(tokens).copyWith(
                        color: selected
                            ? tokens.accentPrimary
                            : tokens.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        return Column(
          key: const Key('file_tasks_sidebar'),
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
                            style: BlinkTypography.sectionHeading(tokens),
                          ),
                        ),
                      ),
                      if (!isDrawer && onCollapse != null)
                        IconButton(
                          tooltip: '收起侧边栏',
                          visualDensity: VisualDensity.compact,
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
                padding: const EdgeInsets.all(10),
                children: <Widget>[
                  row(
                    itemKey: const Key('file_tasks_filter_all'),
                    label: '全部待办',
                    icon: Icons.checklist_rounded,
                    selected: activeStatus == null && activePrivacy == null,
                    onTap: () {
                      fileWorkspace.setTaskStatusFilter(null);
                      fileWorkspace.setTaskPrivacyFilter(null);
                    },
                  ),
                  row(
                    itemKey: const Key('file_tasks_filter_open'),
                    label: '进行中',
                    icon: Icons.radio_button_unchecked_rounded,
                    selected: activeStatus == TaskStatus.open,
                    onTap: () {
                      fileWorkspace.setTaskStatusFilter(TaskStatus.open);
                      fileWorkspace.setTaskPrivacyFilter(null);
                    },
                  ),
                  row(
                    itemKey: const Key('file_tasks_filter_done'),
                    label: '已完成',
                    icon: Icons.check_circle_outline_rounded,
                    selected: activeStatus == TaskStatus.done,
                    onTap: () {
                      fileWorkspace.setTaskStatusFilter(TaskStatus.done);
                      fileWorkspace.setTaskPrivacyFilter(null);
                    },
                  ),
                  row(
                    itemKey: const Key('file_tasks_filter_private'),
                    label: '私密待办',
                    icon: Icons.lock_outline_rounded,
                    selected: activePrivacy == PrivacyLevel.private,
                    onTap: () {
                      fileWorkspace.setTaskStatusFilter(null);
                      fileWorkspace.setTaskPrivacyFilter(PrivacyLevel.private);
                    },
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

/// Format 2 Tasks main list (`待办`), backed by `DerivedFileTask`.
class BlinkFileTasksPage extends StatelessWidget {
  const BlinkFileTasksPage({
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
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final fileWorkspace = workspace.fileWorkspace;
    final trailingInset = BlinkWindowChromeScope.trailingInsetOf(context);

    return ListenableBuilder(
      listenable: fileWorkspace,
      builder: (context, _) {
        final tasks = fileWorkspace.allTasks;
        return ColoredBox(
          key: const Key('file_tasks_page'),
          color: tokens.canvas,
          child: Column(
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
                  child: Padding(
                    padding: EdgeInsets.only(
                      left: 16,
                      right: trailingInset > 0 ? trailingInset : 12,
                    ),
                    child: Row(
                      children: <Widget>[
                        if (showExpandSidebarButton &&
                            onExpandSidebar != null) ...<Widget>[
                          IconButton(
                            tooltip: '展开侧边栏',
                            visualDensity: VisualDensity.compact,
                            onPressed: onExpandSidebar,
                            icon: Icon(
                              Icons.menu_open_rounded,
                              size: 18,
                              color: tokens.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ] else if (onOpenDrawer != null) ...<Widget>[
                          IconButton(
                            tooltip: '菜单',
                            visualDensity: VisualDensity.compact,
                            onPressed: onOpenDrawer,
                            icon: Icon(
                              Icons.menu_rounded,
                              size: 18,
                              color: tokens.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: IgnorePointer(
                            child: Text(
                              '待办 (${tasks.length})',
                              style: BlinkTypography.heroHeading(tokens),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: tasks.isEmpty
                    ? Center(
                        child: Text(
                          '在任意小记或笔记中写下 - [ ] 即可自动汇集到这里',
                          style: BlinkTypography.body(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.all(20),
                        itemCount: tasks.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final task = tasks[index];
                          final isDone = task.status == TaskStatus.done;
                          return Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 740),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: tokens.sidebar,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: tokens.borderHairline,
                                    width: 1,
                                  ),
                                ),
                                child: Row(
                                  children: <Widget>[
                                    InkWell(
                                      key: Key(
                                        'file_task_toggle_${task.fileId}_${task.lineIndex}',
                                      ),
                                      borderRadius: BorderRadius.circular(4),
                                      onTap: () => unawaited(
                                        fileWorkspace.updateTaskStatus(
                                          task,
                                          isDone
                                              ? TaskStatus.open
                                              : TaskStatus.done,
                                        ),
                                      ),
                                      child: Icon(
                                        isDone
                                            ? Icons.check_box_rounded
                                            : Icons
                                                  .check_box_outline_blank_rounded,
                                        size: 19,
                                        color: isDone
                                            ? tokens.statusOk
                                            : tokens.accentPrimary,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: InkWell(
                                        onTap: () {
                                          fileWorkspace.openFile(
                                            task.fileId,
                                            activate: true,
                                            revealInTree: true,
                                          );
                                          workspace.setDestination(
                                            BlinkNavDestination.explorer,
                                          );
                                        },
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: <Widget>[
                                            Text(
                                              task.title,
                                              style:
                                                  BlinkTypography.body(
                                                    tokens,
                                                    color: isDone
                                                        ? tokens.textMuted
                                                        : tokens.textPrimary,
                                                  ).copyWith(
                                                    decoration: isDone
                                                        ? TextDecoration
                                                              .lineThrough
                                                        : null,
                                                  ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              task.relPath,
                                              style: BlinkTypography.metaLabel(
                                                tokens,
                                                color: tokens.textMuted,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    if (task.isPrivate) ...<Widget>[
                                      Icon(
                                        Icons.lock_rounded,
                                        size: 13,
                                        color: tokens.privacyPrivate,
                                      ),
                                      const SizedBox(width: 4),
                                    ],
                                    PopupMenuButton<String>(
                                      key: Key(
                                        'file_task_more_${task.fileId}_${task.lineIndex}',
                                      ),
                                      tooltip: '更多操作',
                                      padding: EdgeInsets.zero,
                                      color: tokens.canvas,
                                      surfaceTintColor: Colors.transparent,
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(10),
                                        side: BorderSide(
                                          color: tokens.borderHairline,
                                          width: 1,
                                        ),
                                      ),
                                      style: IconButton.styleFrom(
                                        minimumSize: const Size(26, 26),
                                        fixedSize: const Size(26, 26),
                                      ),
                                      icon: Icon(
                                        Icons.more_horiz_rounded,
                                        size: 16,
                                        color: tokens.textMuted,
                                      ),
                                      onSelected: (action) {
                                        if (action == 'reveal_tree') {
                                          workspace.revealFileInExplorerTree(
                                            task.osRelPath,
                                          );
                                        }
                                      },
                                      itemBuilder: (_) =>
                                          const <PopupMenuEntry<String>>[
                                            PopupMenuItem<String>(
                                              key: Key(
                                                'mode_menu_reveal_in_tree',
                                              ),
                                              value: 'reveal_tree',
                                              child: Text('在文件树中显示'),
                                            ),
                                          ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// =============================================================================
// Format 2 Media Mode (`媒体`) — Entry surface for #73 (grid & AV in #74)
// =============================================================================

/// Format 2 Media sidebar (`媒体`): filter by image/video/audio/unreferenced,
/// folder filter, space usage, and import (`docs/ui.md` §4.5).
class BlinkFileMediaSidebar extends StatelessWidget {
  const BlinkFileMediaSidebar({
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
    final fileWorkspace = workspace.fileWorkspace;

    return ListenableBuilder(
      listenable: fileWorkspace,
      builder: (context, _) {
        final all = fileWorkspace.allMedia;
        final imgCount = all.where((r) => r.kind == VaultFileKind.image).length;
        final vidCount = all.where((r) => r.kind == VaultFileKind.video).length;
        final audCount = all.where((r) => r.kind == VaultFileKind.audio).length;
        final unrefCount = fileWorkspace.unreferencedMediaIds.length;
        final folders = fileWorkspace.mediaFolders;
        final activeFilter = fileWorkspace.mediaFilter;
        final activeFolder = fileWorkspace.mediaFolderFilter;

        Widget filterRow({
          required Key itemKey,
          required FileMediaFilter filter,
          required IconData icon,
          required String label,
          required int count,
        }) {
          final selected = activeFilter == filter;
          return InkWell(
            key: itemKey,
            borderRadius: BorderRadius.circular(8),
            onTap: () {
              fileWorkspace.setMediaFilter(filter);
              onItemSelected?.call();
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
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
                        : tokens.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      style: BlinkTypography.controlLabel(tokens).copyWith(
                        color: selected
                            ? tokens.accentPrimary
                            : tokens.textPrimary,
                      ),
                    ),
                  ),
                  Text(
                    '$count',
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textMuted,
                    ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                  ),
                ],
              ),
            ),
          );
        }

        return Column(
          key: const Key('file_media_sidebar'),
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
                            '媒体',
                            style: BlinkTypography.sectionHeading(tokens),
                          ),
                        ),
                      ),
                      if (!isDrawer && onCollapse != null)
                        IconButton(
                          tooltip: '收起侧边栏 (Ctrl+\\)',
                          visualDensity: VisualDensity.compact,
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
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: FilledButton.icon(
                key: const Key('files_import_button'),
                onPressed: fileWorkspace.hasOpenVault
                    ? () => unawaited(
                        fileWorkspace.pickAndImportExternalFile(
                          targetFolderOsRelPath:
                              workspace.lifecycle.settings.attachmentsFolder,
                        ),
                      )
                    : null,
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('导入媒体'),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                children: <Widget>[
                  filterRow(
                    itemKey: const Key('files_filter_all'),
                    filter: FileMediaFilter.all,
                    icon: Icons.perm_media_outlined,
                    label: '全部媒体',
                    count: all.length,
                  ),
                  filterRow(
                    itemKey: const Key('files_filter_image'),
                    filter: FileMediaFilter.image,
                    icon: Icons.image_outlined,
                    label: '图片',
                    count: imgCount,
                  ),
                  filterRow(
                    itemKey: const Key('files_filter_video'),
                    filter: FileMediaFilter.video,
                    icon: Icons.movie_outlined,
                    label: '视频',
                    count: vidCount,
                  ),
                  filterRow(
                    itemKey: const Key('files_filter_audio'),
                    filter: FileMediaFilter.audio,
                    icon: Icons.audiotrack_rounded,
                    label: '音频',
                    count: audCount,
                  ),
                  filterRow(
                    itemKey: const Key('files_filter_unreferenced'),
                    filter: FileMediaFilter.unreferenced,
                    icon: Icons.link_off_rounded,
                    label: '未被笔记引用',
                    count: unrefCount,
                  ),
                  if (folders.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 12),
                    Divider(height: 1, color: tokens.borderHairline),
                    const SizedBox(height: 8),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Row(
                        children: <Widget>[
                          Text(
                            '按文件夹筛选',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.textMuted,
                            ),
                          ),
                          const Spacer(),
                          if (activeFolder != null)
                            InkWell(
                              onTap: () =>
                                  fileWorkspace.setMediaFolderFilter(null),
                              child: Text(
                                '清除',
                                style: BlinkTypography.metaLabel(
                                  tokens,
                                  color: tokens.accentPrimary,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 4),
                    for (final folder in folders)
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () => fileWorkspace.setMediaFolderFilter(
                          activeFolder == folder ? null : folder,
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: activeFolder == folder
                                ? tokens.accentSubtle
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Row(
                            children: <Widget>[
                              Icon(
                                Icons.folder_outlined,
                                size: 14,
                                color: activeFolder == folder
                                    ? tokens.accentPrimary
                                    : tokens.textMuted,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  folder,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: BlinkTypography.metaLabel(
                                    tokens,
                                    color: activeFolder == folder
                                        ? tokens.accentPrimary
                                        : tokens.textSecondary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
            Divider(height: 1, color: tokens.borderHairline),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Text(
                '共 ${all.length} 项 · ${formatByteSize(fileWorkspace.totalMediaBytes)}',
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.textMuted,
                ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Format 2 Media main panel (`媒体`): clean media filter view opening images
/// in the built-in Image Viewer tab and video/audio in File Info until `#74`.
class BlinkFileMediaPage extends StatelessWidget {
  const BlinkFileMediaPage({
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
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final fileWorkspace = workspace.fileWorkspace;
    final trailingInset = BlinkWindowChromeScope.trailingInsetOf(context);

    return ListenableBuilder(
      listenable: fileWorkspace,
      builder: (context, _) {
        final items = fileWorkspace.filteredMedia;
        final fileVault = workspace.fileVault;

        return ColoredBox(
          key: const Key('file_media_page'),
          color: tokens.canvas,
          child: Column(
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
                  child: Padding(
                    padding: EdgeInsets.only(
                      left: 16,
                      right: trailingInset > 0 ? trailingInset : 12,
                    ),
                    child: Row(
                      children: <Widget>[
                        if (showExpandSidebarButton &&
                            onExpandSidebar != null) ...<Widget>[
                          IconButton(
                            tooltip: '展开侧边栏',
                            visualDensity: VisualDensity.compact,
                            onPressed: onExpandSidebar,
                            icon: Icon(
                              Icons.menu_open_rounded,
                              size: 18,
                              color: tokens.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ] else if (onOpenDrawer != null) ...<Widget>[
                          IconButton(
                            tooltip: '菜单',
                            visualDensity: VisualDensity.compact,
                            onPressed: onOpenDrawer,
                            icon: Icon(
                              Icons.menu_rounded,
                              size: 18,
                              color: tokens.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: IgnorePointer(
                            child: Text(
                              '媒体 (${items.length})',
                              style: BlinkTypography.heroHeading(tokens),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: items.isEmpty
                    ? Center(
                        child: Text(
                          '当前筛选条件下暂无媒体文件',
                          style: BlinkTypography.body(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.all(20),
                        itemCount: items.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final item = items[index];
                          final baseName = pathBasename(item.relPath);
                          final folder = FileWorkspaceController.parentFolderOf(
                            item.relPath,
                          );
                          final diskFile = fileVault?.layout.fileOf(
                            item.osRelPath,
                          );
                          return Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 780),
                              child: InkWell(
                                key: Key('file_media_item_${item.fileId}'),
                                borderRadius: BorderRadius.circular(10),
                                onTap: () {
                                  fileWorkspace.openFile(
                                    item.fileId,
                                    activate: true,
                                    revealInTree: true,
                                  );
                                  workspace.setDestination(
                                    BlinkNavDestination.explorer,
                                  );
                                },
                                child: Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: tokens.sidebar,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: tokens.borderHairline,
                                      width: 1,
                                    ),
                                  ),
                                  child: Row(
                                    children: <Widget>[
                                      _MediaThumbnailBox(
                                        record: item,
                                        diskFile: diskFile,
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: <Widget>[
                                            Text(
                                              baseName,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style:
                                                  BlinkTypography.controlLabel(
                                                    tokens,
                                                  ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              '${folder.isEmpty ? "根目录" : folder} · '
                                              '${formatByteSize(item.byteSize)}',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: BlinkTypography.metaLabel(
                                                tokens,
                                                color: tokens.textMuted,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      PopupMenuButton<String>(
                                        tooltip: '更多操作',
                                        padding: EdgeInsets.zero,
                                        color: tokens.canvas,
                                        surfaceTintColor: Colors.transparent,
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                          side: BorderSide(
                                            color: tokens.borderHairline,
                                            width: 1,
                                          ),
                                        ),
                                        style: IconButton.styleFrom(
                                          minimumSize: const Size(28, 28),
                                          fixedSize: const Size(28, 28),
                                        ),
                                        icon: Icon(
                                          Icons.more_horiz_rounded,
                                          size: 16,
                                          color: tokens.textMuted,
                                        ),
                                        onSelected: (action) {
                                          switch (action) {
                                            case 'reveal_tree':
                                              workspace
                                                  .revealFileInExplorerTree(
                                                    item.osRelPath,
                                                  );
                                            case 'open_os':
                                              unawaited(
                                                fileWorkspace
                                                    .openWithDefaultApp(
                                                      item.osRelPath,
                                                    ),
                                              );
                                            case 'trash':
                                              unawaited(
                                                fileWorkspace.moveToTrash(
                                                  item.osRelPath,
                                                ),
                                              );
                                          }
                                        },
                                        itemBuilder: (_) =>
                                            <PopupMenuEntry<String>>[
                                              const PopupMenuItem<String>(
                                                value: 'reveal_tree',
                                                child: Text('在文件树中显示'),
                                              ),
                                              const PopupMenuItem<String>(
                                                value: 'open_os',
                                                child: Text('用系统默认程序打开'),
                                              ),
                                              const PopupMenuDivider(),
                                              PopupMenuItem<String>(
                                                value: 'trash',
                                                child: Text(
                                                  '移入回收站',
                                                  style: BlinkTypography.body(
                                                    tokens,
                                                    color: tokens.statusErr,
                                                  ),
                                                ),
                                              ),
                                            ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _MediaThumbnailBox extends StatelessWidget {
  const _MediaThumbnailBox({required this.record, required this.diskFile});

  final VaultFileRecord record;
  final File? diskFile;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        color: tokens.canvas,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: tokens.borderHairline, width: 1),
      ),
      alignment: Alignment.center,
      child: Icon(
        iconForVaultFileKind(record.kind, fileName: record.relPath),
        size: 20,
        color: tokens.accentPrimary,
      ),
    );
  }
}

class _ModeFilterPill extends StatelessWidget {
  const _ModeFilterPill({
    required this.pillKey,
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
    this.icon,
    this.accentOverride,
  });

  final Key pillKey;
  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final IconData? icon;
  final Color? accentOverride;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final accent = accentOverride ?? tokens.accentPrimary;
    return InkWell(
      key: pillKey,
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? tokens.accentSubtle : tokens.canvas,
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
                size: 12,
                color: selected ? accent : tokens.textSecondary,
              ),
              const SizedBox(width: 4),
            ],
            Text(
              '$label $count',
              style: BlinkTypography.metaLabel(
                tokens,
                color: selected ? accent : tokens.textSecondary,
              ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
            ),
          ],
        ),
      ),
    );
  }
}
