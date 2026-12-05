import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:blink_core/blink_core.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/media_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';
import 'package:blink_client/ui/file_info_viewer.dart';

/// Format 2 Media Mode sidebar (`媒体`, `docs/ui.md` §4.5):
/// - Real-time filter counts (`全部媒体`, `图片`, `视频`, `音频`, `未被笔记引用`)
/// - Folder filter with per-folder counts
/// - Space usage statistics
///
/// "未被笔记引用" is strictly a filter hint and NEVER auto-deletes any file.
class BlinkMediaSidebar extends StatelessWidget {
  const BlinkMediaSidebar({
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
        final activeFilter = fileWorkspace.mediaFilter;
        final activeFolder = fileWorkspace.mediaFolderFilter;

        // Per-folder counts for folder filter.
        final folderCounts = <String, int>{};
        for (final item in all) {
          final parent = FileWorkspaceController.parentFolderOf(item.osRelPath);
          if (parent.isNotEmpty) {
            folderCounts[parent] = (folderCounts[parent] ?? 0) + 1;
          }
        }
        final folders = folderCounts.keys.toList()..sort();

        final filtered = fileWorkspace.filteredMedia;
        final filteredBytes = filtered.fold<int>(
          0,
          (sum, item) => sum + item.byteSize,
        );
        final isFiltered =
            activeFilter != FileMediaFilter.all || activeFolder != null;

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
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.controlLabel(tokens).copyWith(
                        color: selected
                            ? tokens.accentPrimary
                            : tokens.textPrimary,
                      ),
                    ),
                  ),
                  Text(
                    '$count',
                    key: Key('${(itemKey as ValueKey<String>).value}_count'),
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: selected ? tokens.accentPrimary : tokens.textMuted,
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
                              key: const Key('media_folder_filter_clear'),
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
                        key: Key('media_folder_filter_$folder'),
                        borderRadius: BorderRadius.circular(6),
                        onTap: () {
                          fileWorkspace.setMediaFolderFilter(
                            activeFolder == folder ? null : folder,
                          );
                          onItemSelected?.call();
                        },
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
                              const SizedBox(width: 6),
                              Text(
                                '${folderCounts[folder] ?? 0}',
                                style:
                                    BlinkTypography.metaLabel(
                                      tokens,
                                      color: tokens.textMuted,
                                    ).copyWith(
                                      fontFeatures:
                                          BlinkTypography.tabularFigures,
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
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '共 ${all.length} 项 · ${formatByteSize(fileWorkspace.totalMediaBytes)}',
                    key: const Key('media_space_usage_summary'),
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textSecondary,
                    ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                  ),
                  if (isFiltered) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      '当前筛选 ${filtered.length} 项 · ${formatByteSize(filteredBytes)}',
                      key: const Key('media_filtered_usage_summary'),
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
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

/// Format 2 Media Mode main panel (`媒体`, `docs/ui.md` §4.5, `SPK-FV-02`):
/// - Single flat `SliverVariedExtentList.builder` mixing `40px` monthly headers,
///   `172px` (`160px` square tile) image/video rows, and `64px` audio list rows
/// - Two-tier `.blink/cache/thumbs/` disk LRU + bounded memory LRU + LIFO 4
/// - Multi-select batch move & move-to-trash
/// - Top-right `+ 导入` primary button
class BlinkMediaModePage extends StatefulWidget {
  const BlinkMediaModePage({
    required this.workspace,
    this.isMobile = false,
    this.onOpenDrawer,
    this.onExpandSidebar,
    this.showExpandSidebarButton = false,
    this.thumbnailCacheOverride,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final bool isMobile;
  final VoidCallback? onOpenDrawer;
  final VoidCallback? onExpandSidebar;
  final bool showExpandSidebarButton;
  final MediaThumbnailCache? thumbnailCacheOverride;

  @override
  State<BlinkMediaModePage> createState() => _BlinkMediaModePageState();
}

class _BlinkMediaModePageState extends State<BlinkMediaModePage> {
  late final MediaModeController _mediaController;
  MediaThumbnailCache? _ownedThumbCache;
  String? _thumbCacheRootPath;

  @override
  void initState() {
    super.initState();
    _mediaController = MediaModeController(
      fileWorkspace: widget.workspace.fileWorkspace,
    );
    _syncThumbCache();
  }

  @override
  void didUpdateWidget(covariant BlinkMediaModePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workspace != widget.workspace ||
        oldWidget.isMobile != widget.isMobile) {
      _syncThumbCache();
    }
  }

  MediaThumbnailCache? _syncThumbCache() {
    if (widget.thumbnailCacheOverride != null) {
      return widget.thumbnailCacheOverride;
    }
    final vault = widget.workspace.fileVault;
    if (vault == null || !vault.isOpen) {
      _ownedThumbCache?.dispose();
      _ownedThumbCache = null;
      _thumbCacheRootPath = null;
      return null;
    }
    final nextCachePath = vault.layout.cacheDir.path;
    if (_ownedThumbCache != null && _thumbCacheRootPath == nextCachePath) {
      return _ownedThumbCache;
    }
    _ownedThumbCache?.dispose();
    _ownedThumbCache = MediaThumbnailCache(
      cacheRootDir: vault.layout.cacheDir,
      isMobile: widget.isMobile,
    );
    _thumbCacheRootPath = nextCachePath;
    return _ownedThumbCache;
  }

  @override
  void dispose() {
    _ownedThumbCache?.dispose();
    _mediaController.dispose();
    super.dispose();
  }

  String _activeFilterLabel(FileMediaFilter filter) => switch (filter) {
    FileMediaFilter.all => '全部媒体',
    FileMediaFilter.image => '图片',
    FileMediaFilter.video => '视频',
    FileMediaFilter.audio => '音频',
    FileMediaFilter.unreferenced => '未被笔记引用',
  };

  void _openMediaInTab(VaultFileRecord item) {
    widget.workspace.fileWorkspace.openFile(
      item.fileId,
      activate: true,
      revealInTree: true,
    );
    widget.workspace.setDestination(BlinkNavDestination.explorer);
  }

  Future<void> _importMedia() async {
    await widget.workspace.fileWorkspace.pickAndImportExternalFile(
      targetFolderOsRelPath:
          widget.workspace.lifecycle.settings.attachmentsFolder,
    );
  }

  Future<void> _showMoveDialog({List<String>? explicitFileIds}) async {
    final fileWorkspace = widget.workspace.fileWorkspace;
    final activeVault = widget.workspace.fileVault;
    if (activeVault == null || !activeVault.isOpen) {
      return;
    }

    final folders = <String>{
      '',
      widget.workspace.lifecycle.settings.attachmentsFolder,
      ...fileWorkspace.mediaFolders,
    };
    // Include top-level directories from vault root as convenient targets.
    try {
      for (final entity in activeVault.layout.root.listSync(
        followLinks: false,
      )) {
        if (entity is Directory) {
          final name = pathBasename(entity.path);
          if (!FileVaultLayout.isHiddenName(name) &&
              name != FileVaultLayout.internalDirName) {
            folders.add(name);
          }
        }
      }
    } catch (_) {}

    final sortedFolders = folders.toList()..sort();
    final initialTarget = sortedFolders.firstWhere(
      (f) => f.isNotEmpty,
      orElse: () => '',
    );
    final chosen = await showDialog<String>(
      context: context,
      builder: (_) => _MediaMoveDialog(
        sortedFolders: sortedFolders,
        initialTarget: initialTarget,
      ),
    );

    if (chosen == null || !mounted) {
      return;
    }

    if (explicitFileIds != null && explicitFileIds.isNotEmpty) {
      _mediaController.clearSelection();
      for (final id in explicitFileIds) {
        _mediaController.toggleSelect(id);
      }
    }
    await _mediaController.moveSelectedToFolder(chosen, updateLinks: true);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final fileWorkspace = widget.workspace.fileWorkspace;
    final trailingInset = BlinkWindowChromeScope.trailingInsetOf(context);
    final thumbCache = _syncThumbCache();

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        fileWorkspace,
        _mediaController,
      ]),
      builder: (context, _) {
        final items = fileWorkspace.filteredMedia;
        final fileVault = workspaceVault;
        final unrefIds = fileWorkspace.unreferencedMediaIds;
        final activeFilter = fileWorkspace.mediaFilter;
        final activeFolder = fileWorkspace.mediaFolderFilter;
        final privacyMap = fileVault != null && fileVault.isOpen
            ? fileVault.privacy.getPrivacyMap(items.map((e) => e.fileId))
            : const <String, FilePrivacyState>{};

        final titleText = activeFolder == null
            ? '${_activeFilterLabel(activeFilter)} (${items.length})'
            : '${_activeFilterLabel(activeFilter)} · $activeFolder (${items.length})';

        return ColoredBox(
          key: const Key('file_media_page'),
          color: tokens.canvas,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildHeader(
                context,
                tokens,
                titleText: titleText,
                trailingInset: trailingInset,
                items: items,
              ),
              if (activeFilter == FileMediaFilter.unreferenced)
                Container(
                  key: const Key('media_unreferenced_hint'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.sidebar,
                    border: Border(
                      bottom: BorderSide(
                        color: tokens.borderHairline,
                        width: 1,
                      ),
                    ),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        Icons.info_outline_rounded,
                        size: 15,
                        color: tokens.textSecondary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '以下媒体当前未被任何笔记引用（仅筛选提示，绝不会自动删除）。如需整理可多选后移动或移入回收站。',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (_mediaController.isSelectionMode)
                _buildBatchActionBar(tokens, items),
              Expanded(
                child: items.isEmpty
                    ? _buildEmptyState(tokens, activeFilter)
                    : LayoutBuilder(
                        builder: (context, constraints) {
                          const horizontalPadding = 20.0;
                          const spacing = 12.0;
                          final tileSize = widget.isMobile ? 112.0 : 160.0;
                          final usableWidth = math.max(
                            tileSize,
                            constraints.maxWidth - horizontalPadding * 2,
                          );
                          final columns = math.max(
                            1,
                            ((usableWidth + spacing) / (tileSize + spacing))
                                .floor(),
                          );
                          final rows = buildMediaGridRows(
                            items,
                            columns: columns,
                            tileSize: tileSize,
                            rowSpacing: spacing,
                          );

                          return CustomScrollView(
                            key: const Key('media_scroll_view'),
                            slivers: <Widget>[
                              SliverPadding(
                                padding: const EdgeInsets.fromLTRB(
                                  horizontalPadding,
                                  12,
                                  horizontalPadding,
                                  24,
                                ),
                                sliver: SliverVariedExtentList.builder(
                                  key: const Key('media_varied_extent_list'),
                                  itemCount: rows.length,
                                  addAutomaticKeepAlives: false,
                                  itemExtentBuilder: (index, _) =>
                                      rows[index].extent,
                                  itemBuilder: (context, index) {
                                    final row = rows[index];
                                    return switch (row) {
                                      MediaMonthHeaderRow() =>
                                        _buildMonthHeaderRow(tokens, row),
                                      MediaVisualGridRow() =>
                                        _buildVisualGridRow(
                                          tokens,
                                          row: row,
                                          spacing: spacing,
                                          fileVault: fileVault,
                                          thumbCache: thumbCache,
                                          unrefIds: unrefIds,
                                          privacyMap: privacyMap,
                                        ),
                                      MediaAudioListRow() => _buildAudioListRow(
                                        tokens,
                                        row: row,
                                        fileVault: fileVault,
                                        unrefIds: unrefIds,
                                        isPrivate:
                                            privacyMap[row.item.fileId]
                                                ?.isPrivate ??
                                            false,
                                      ),
                                    };
                                  },
                                ),
                              ),
                            ],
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

  FileVault? get workspaceVault => widget.workspace.fileVault;

  Widget _buildHeader(
    BuildContext context,
    BlinkColorTokens tokens, {
    required String titleText,
    required double trailingInset,
    required List<VaultFileRecord> items,
  }) {
    final fileWorkspace = widget.workspace.fileWorkspace;
    return Container(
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
                    titleText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BlinkTypography.heroHeading(tokens),
                  ),
                ),
              ),
              if (items.isNotEmpty) ...<Widget>[
                OutlinedButton.icon(
                  key: const Key('media_select_mode_button'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 0,
                    ),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: _mediaController.toggleSelectionMode,
                  icon: Icon(
                    _mediaController.isSelectionMode
                        ? Icons.close_rounded
                        : Icons.checklist_rounded,
                    size: 15,
                  ),
                  label: Text(_mediaController.isSelectionMode ? '完成' : '多选'),
                ),
                const SizedBox(width: 8),
              ],
              FilledButton.icon(
                key: const Key('files_import_button'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 0,
                  ),
                  minimumSize: const Size(0, 30),
                ),
                onPressed: fileWorkspace.hasOpenVault
                    ? () => unawaited(_importMedia())
                    : null,
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('导入'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBatchActionBar(
    BlinkColorTokens tokens,
    List<VaultFileRecord> visibleItems,
  ) {
    final visibleIds = visibleItems.map((e) => e.fileId).toSet();
    final count = _mediaController.selectedFileIds
        .where(visibleIds.contains)
        .length;
    final allSelected = visibleItems.isNotEmpty && count >= visibleItems.length;
    return Container(
      key: const Key('media_batch_action_bar'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      decoration: BoxDecoration(
        color: tokens.accentSubtle,
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: Row(
        children: <Widget>[
          Text(
            '已选 $count 项',
            key: const Key('media_batch_selected_count'),
            style: BlinkTypography.controlLabel(tokens)
                .copyWith(color: tokens.accentPrimary),
          ),
          const SizedBox(width: 12),
          TextButton(
            key: const Key('media_batch_select_all_button'),
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            onPressed: () {
              if (allSelected) {
                _mediaController.clearSelection();
              } else {
                _mediaController.selectAll(visibleItems);
              }
            },
            child: Text(allSelected ? '取消全选' : '全选'),
          ),
          const Spacer(),
          OutlinedButton.icon(
            key: const Key('media_batch_move_button'),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              minimumSize: const Size(0, 30),
            ),
            onPressed: count > 0 ? () => unawaited(_showMoveDialog()) : null,
            icon: const Icon(Icons.drive_file_move_outlined, size: 15),
            label: const Text('移动到…'),
          ),
          const SizedBox(width: 8),
          OutlinedButton.icon(
            key: const Key('media_batch_trash_button'),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              minimumSize: const Size(0, 30),
              foregroundColor: tokens.statusErr,
            ),
            onPressed: count > 0
                ? () => unawaited(_mediaController.trashSelected())
                : null,
            icon: const Icon(Icons.delete_outline_rounded, size: 15),
            label: const Text('移入回收站'),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(BlinkColorTokens tokens, FileMediaFilter filter) {
    final msg = switch (filter) {
      FileMediaFilter.unreferenced => '所有媒体文件均已被笔记引用',
      FileMediaFilter.image => '暂无图片文件',
      FileMediaFilter.video => '暂无视频文件',
      FileMediaFilter.audio => '暂无音频文件',
      FileMediaFilter.all => '暂无媒体文件，点击右上角「+ 导入」添加图片、视频或音频',
    };
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.perm_media_outlined, size: 36, color: tokens.textMuted),
            const SizedBox(height: 10),
            Text(
              msg,
              textAlign: TextAlign.center,
              style: BlinkTypography.body(tokens, color: tokens.textMuted),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMonthHeaderRow(
    BlinkColorTokens tokens,
    MediaMonthHeaderRow row,
  ) {
    return Container(
      key: Key('media_month_header_${row.yearMonthKey}'),
      height: row.extent,
      alignment: Alignment.bottomLeft,
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: <Widget>[
          Text(
            row.label,
            style: BlinkTypography.sectionHeading(tokens)
                .copyWith(fontSize: 15),
          ),
          const SizedBox(width: 8),
          Text(
            '${row.itemCount} 项',
            style: BlinkTypography.metaLabel(
              tokens,
              color: tokens.textMuted,
            ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
          ),
          const SizedBox(width: 12),
          Expanded(child: Divider(height: 1, color: tokens.borderHairline)),
        ],
      ),
    );
  }

  Widget _buildVisualGridRow(
    BlinkColorTokens tokens, {
    required MediaVisualGridRow row,
    required double spacing,
    required FileVault? fileVault,
    required MediaThumbnailCache? thumbCache,
    required Set<String> unrefIds,
    required Map<String, FilePrivacyState> privacyMap,
  }) {
    return Padding(
      padding: EdgeInsets.only(bottom: spacing),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (var i = 0; i < row.items.length; i++) ...<Widget>[
            if (i > 0) SizedBox(width: spacing),
            SizedBox(
              width: row.tileSize,
              height: row.tileSize,
              child: _MediaVisualTile(
                key: ValueKey<String>(
                  'tile_${row.items[i].fileId}_${row.items[i].mtimeMs}',
                ),
                record: row.items[i],
                diskFile: fileVault?.layout.fileOf(row.items[i].osRelPath),
                thumbCache: thumbCache,
                duration: _mediaController.durationFor(
                  row.items[i],
                  fileVault?.layout.fileOf(row.items[i].osRelPath),
                ),
                isSelected: _mediaController.isSelected(row.items[i].fileId),
                selectionMode: _mediaController.isSelectionMode,
                isPrivate: privacyMap[row.items[i].fileId]?.isPrivate ?? false,
                isUnreferenced: unrefIds.contains(row.items[i].fileId),
                onTap: () {
                  if (_mediaController.isSelectionMode) {
                    _mediaController.toggleSelect(row.items[i].fileId);
                  } else {
                    _openMediaInTab(row.items[i]);
                  }
                },
                onToggleSelect: () =>
                    _mediaController.toggleSelect(row.items[i].fileId),
                onAction: (action) =>
                    _handleItemMenuAction(row.items[i], action),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAudioListRow(
    BlinkColorTokens tokens, {
    required MediaAudioListRow row,
    required FileVault? fileVault,
    required Set<String> unrefIds,
    required bool isPrivate,
  }) {
    final item = row.item;
    final diskFile = fileVault?.layout.fileOf(item.osRelPath);
    final duration = _mediaController.durationFor(item, diskFile);
    final baseName = pathBasename(item.relPath);
    final folder = FileWorkspaceController.parentFolderOf(item.relPath);
    final selected = _mediaController.isSelected(item.fileId);
    final isUnref = unrefIds.contains(item.fileId);

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        key: Key('file_media_item_${item.fileId}'),
        borderRadius: BorderRadius.circular(10),
        onTap: () {
          if (_mediaController.isSelectionMode) {
            _mediaController.toggleSelect(item.fileId);
          } else {
            _openMediaInTab(item);
          }
        },
        onLongPress: () => _mediaController.toggleSelect(item.fileId),
        child: Container(
          height: 56,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: selected ? tokens.accentSubtle : tokens.sidebar,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected ? tokens.accentPrimary : tokens.borderHairline,
              width: 1,
            ),
          ),
          child: Row(
            children: <Widget>[
              if (_mediaController.isSelectionMode) ...<Widget>[
                Checkbox(
                  key: Key('media_select_checkbox_${item.fileId}'),
                  value: selected,
                  visualDensity: VisualDensity.compact,
                  onChanged: (_) => _mediaController.toggleSelect(item.fileId),
                ),
                const SizedBox(width: 4),
              ],
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: tokens.canvas,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: tokens.borderHairline, width: 1),
                ),
                alignment: Alignment.center,
                child: Icon(
                  Icons.audiotrack_rounded,
                  size: 18,
                  color: tokens.accentPrimary,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            baseName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: BlinkTypography.controlLabel(tokens),
                          ),
                        ),
                        if (isPrivate) ...<Widget>[
                          const SizedBox(width: 6),
                          Icon(
                            Icons.lock_rounded,
                            size: 12,
                            color: tokens.privacyPrivate,
                          ),
                        ],
                        if (isUnref) ...<Widget>[
                          const SizedBox(width: 6),
                          Text(
                            '未引用',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.textMuted,
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${folder.isEmpty ? "根目录" : folder} · '
                      '${formatByteSize(item.byteSize)}'
                      '${duration != null ? " · ${formatMediaDuration(duration)}" : ""}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                  ],
                ),
              ),
              _buildItemMoreMenu(tokens, item),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildItemMoreMenu(BlinkColorTokens tokens, VaultFileRecord item) {
    return PopupMenuButton<String>(
      key: Key('media_item_more_${item.fileId}'),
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
      icon: Icon(Icons.more_horiz_rounded, size: 16, color: tokens.textMuted),
      onSelected: (action) => _handleItemMenuAction(item, action),
      itemBuilder: (_) => <PopupMenuEntry<String>>[
        const PopupMenuItem<String>(value: 'open', child: Text('在标签页打开')),
        const PopupMenuItem<String>(value: 'select', child: Text('选择此项')),
        const PopupMenuItem<String>(value: 'move', child: Text('移动到…')),
        const PopupMenuItem<String>(
          value: 'reveal_tree',
          child: Text('在文件树中显示'),
        ),
        const PopupMenuItem<String>(value: 'open_os', child: Text('用系统默认程序打开')),
        const PopupMenuDivider(),
        PopupMenuItem<String>(
          value: 'trash',
          child: Text(
            '移入回收站',
            style: BlinkTypography.body(tokens, color: tokens.statusErr),
          ),
        ),
      ],
    );
  }

  void _handleItemMenuAction(VaultFileRecord item, String action) {
    switch (action) {
      case 'open':
        _openMediaInTab(item);
      case 'select':
        _mediaController.toggleSelect(item.fileId);
      case 'move':
        unawaited(_showMoveDialog(explicitFileIds: <String>[item.fileId]));
      case 'reveal_tree':
        widget.workspace.revealFileInExplorerTree(item.osRelPath);
      case 'open_os':
        unawaited(
          widget.workspace.fileWorkspace.openWithDefaultApp(item.osRelPath),
        );
      case 'trash':
        unawaited(widget.workspace.fileWorkspace.moveToTrash(item.osRelPath));
    }
  }
}

class _MediaVisualTile extends StatefulWidget {
  const _MediaVisualTile({
    required this.record,
    required this.diskFile,
    required this.thumbCache,
    required this.duration,
    required this.isSelected,
    required this.selectionMode,
    required this.isPrivate,
    required this.isUnreferenced,
    required this.onTap,
    required this.onToggleSelect,
    required this.onAction,
    super.key,
  });

  final VaultFileRecord record;
  final File? diskFile;
  final MediaThumbnailCache? thumbCache;
  final Duration? duration;
  final bool isSelected;
  final bool selectionMode;
  final bool isPrivate;
  final bool isUnreferenced;
  final VoidCallback onTap;
  final VoidCallback onToggleSelect;
  final ValueChanged<String> onAction;

  @override
  State<_MediaVisualTile> createState() => _MediaVisualTileState();
}

class _MediaVisualTileState extends State<_MediaVisualTile> {
  MediaThumbnailResult? _thumb;
  ThumbnailCancelToken? _cancelToken;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _loadThumbIfNeeded();
  }

  @override
  void didUpdateWidget(covariant _MediaVisualTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.record.fileId != widget.record.fileId ||
        oldWidget.record.mtimeMs != widget.record.mtimeMs ||
        oldWidget.record.byteSize != widget.record.byteSize ||
        oldWidget.thumbCache != widget.thumbCache) {
      _cancelToken?.cancel();
      _thumb = null;
      _loadThumbIfNeeded();
    }
  }

  void _loadThumbIfNeeded() {
    if (widget.record.kind != VaultFileKind.image) {
      return;
    }
    final cache = widget.thumbCache;
    final file = widget.diskFile;
    if (cache == null || file == null) {
      return;
    }
    final memHit = cache.peekMemory(widget.record);
    if (memHit != null) {
      _thumb = memHit;
      return;
    }
    final token = ThumbnailCancelToken();
    _cancelToken = token;
    unawaited(
      cache
          .loadThumbnail(
            record: widget.record,
            diskFile: file,
            cancelToken: token,
          )
          .then((result) {
            if (mounted && !token.isCancelled) {
              setState(() {
                _thumb = result;
              });
            }
          }),
    );
  }

  @override
  void dispose() {
    _cancelToken?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final isVideo = widget.record.kind == VaultFileKind.video;
    final baseName = pathBasename(widget.record.relPath);
    final extBadge = pathExtension(widget.record.relPath)
        .replaceFirst('.', '')
        .toUpperCase();
    final showCheckbox = widget.selectionMode || _hovered || widget.isSelected;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: Key('file_media_item_${widget.record.fileId}'),
          borderRadius: BorderRadius.circular(10),
          onTap: widget.onTap,
          onLongPress: widget.onToggleSelect,
          child: Container(
            decoration: BoxDecoration(
              color: tokens.sidebar,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: widget.isSelected
                    ? tokens.accentPrimary
                    : tokens.borderHairline,
                width: widget.isSelected ? 2 : 1,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                // Thumbnail or poster background.
                _buildPreviewSurface(tokens, isVideo: isVideo),

                // Top-left selection checkbox.
                if (showCheckbox)
                  Positioned(
                    top: 6,
                    left: 6,
                    child: InkWell(
                      key: Key('media_select_checkbox_${widget.record.fileId}'),
                      borderRadius: BorderRadius.circular(6),
                      onTap: widget.onToggleSelect,
                      child: Container(
                        width: 22,
                        height: 22,
                        decoration: BoxDecoration(
                          color: widget.isSelected
                              ? tokens.accentPrimary
                              : tokens.canvas.withValues(alpha: 0.9),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: widget.isSelected
                                ? tokens.accentPrimary
                                : tokens.borderHairline,
                          ),
                        ),
                        alignment: Alignment.center,
                        child: widget.isSelected
                            ? Icon(
                                Icons.check_rounded,
                                size: 15,
                                color: tokens.canvas,
                              )
                            : null,
                      ),
                    ),
                  ),

                // Top-right private lock / more menu.
                Positioned(
                  top: 4,
                  right: 4,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (widget.isPrivate)
                        Container(
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                            color: tokens.canvas.withValues(alpha: 0.9),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Icon(
                            Icons.lock_rounded,
                            size: 12,
                            color: tokens.privacyPrivate,
                          ),
                        ),
                      if (_hovered && !widget.selectionMode)
                        Container(
                          margin: const EdgeInsets.only(left: 4),
                          decoration: BoxDecoration(
                            color: tokens.canvas.withValues(alpha: 0.9),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: PopupMenuButton<String>(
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
                              minimumSize: const Size(24, 24),
                              fixedSize: const Size(24, 24),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            icon: Icon(
                              Icons.more_horiz_rounded,
                              size: 15,
                              color: tokens.textSecondary,
                            ),
                            onSelected: widget.onAction,
                            itemBuilder: (_) => <PopupMenuEntry<String>>[
                              const PopupMenuItem<String>(
                                value: 'open',
                                child: Text('在标签页打开'),
                              ),
                              const PopupMenuItem<String>(
                                value: 'select',
                                child: Text('选择此项'),
                              ),
                              const PopupMenuItem<String>(
                                value: 'move',
                                child: Text('移动到…'),
                              ),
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
                        ),
                    ],
                  ),
                ),

                // Video duration badge (bottom-right above filename bar).
                if (isVideo)
                  Positioned(
                    right: 6,
                    bottom: 30,
                    child: Container(
                      key: Key('media_video_duration_${widget.record.fileId}'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: BlinkBrandColors.ground.withValues(alpha: 0.88),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const Icon(
                            Icons.play_arrow_rounded,
                            size: 12,
                            color: BlinkBrandColors.glyph,
                          ),
                          const SizedBox(width: 2),
                          Text(
                            widget.duration != null
                                ? formatMediaDuration(widget.duration!)
                                : (extBadge.isEmpty ? '视频' : extBadge),
                            style:
                                BlinkTypography.badge(
                                  color: BlinkBrandColors.glyph,
                                ).copyWith(
                                  fontSize: 11,
                                  fontFeatures: BlinkTypography.tabularFigures,
                                ),
                          ),
                        ],
                      ),
                    ),
                  ),

                // Bottom caption strip.
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    height: 26,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      color: tokens.canvas.withValues(alpha: 0.92),
                      border: Border(
                        top: BorderSide(color: tokens.borderHairline, width: 1),
                      ),
                    ),
                    alignment: Alignment.centerLeft,
                    child: Text(
                      baseName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textPrimary,
                      ).copyWith(fontSize: 11.5),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPreviewSurface(
    BlinkColorTokens tokens, {
    required bool isVideo,
  }) {
    if (isVideo) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 26),
        child: ColoredBox(
          color: tokens.aiDerived,
          child: Center(
            child: Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: tokens.canvas,
                shape: BoxShape.circle,
                border: Border.all(color: tokens.borderHairline, width: 1),
              ),
              alignment: Alignment.center,
              child: Icon(
                Icons.play_arrow_rounded,
                size: 24,
                color: tokens.accentPrimary,
              ),
            ),
          ),
        ),
      );
    }

    final thumb = _thumb;
    if (thumb != null && thumb.bytes != null) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 26),
        child: Image.memory(
          thumb.bytes!,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => _buildFallbackIcon(tokens),
        ),
      );
    }
    if (thumb != null && thumb.sanitizedSvg != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(10, 10, 10, 34),
        child: SvgPicture.string(
          thumb.sanitizedSvg!,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => _buildFallbackIcon(tokens),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 26),
      child: _buildFallbackIcon(tokens),
    );
  }

  Widget _buildFallbackIcon(BlinkColorTokens tokens) {
    return Center(
      child: Icon(
        iconForVaultFileKind(
          widget.record.kind,
          fileName: widget.record.relPath,
        ),
        size: 28,
        color: tokens.textMuted,
      ),
    );
  }
}

class _MediaMoveDialog extends StatefulWidget {
  const _MediaMoveDialog({
    required this.sortedFolders,
    required this.initialTarget,
  });

  final List<String> sortedFolders;
  final String initialTarget;

  @override
  State<_MediaMoveDialog> createState() => _MediaMoveDialogState();
}

class _MediaMoveDialogState extends State<_MediaMoveDialog> {
  late final TextEditingController _controller;
  late String _selectedFolder;

  @override
  void initState() {
    super.initState();
    _selectedFolder = widget.initialTarget;
    _controller = TextEditingController(text: widget.initialTarget);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return AlertDialog(
      key: const Key('media_move_dialog'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      title: Text('移动媒体到文件夹', style: BlinkTypography.sectionHeading(tokens)),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              key: const Key('media_move_folder_input'),
              controller: _controller,
              decoration: const InputDecoration(
                labelText: '目标文件夹路径（留空表示根目录）',
                hintText: '例如：相册/2026',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              onChanged: (val) {
                setState(() {
                  _selectedFolder = val.trim();
                });
              },
            ),
            const SizedBox(height: 12),
            Text(
              '现有文件夹',
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 200),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (final folder in widget.sortedFolders)
                      InkWell(
                        key: Key(
                          'media_move_choice_${folder.isEmpty ? "root" : folder}',
                        ),
                        borderRadius: BorderRadius.circular(6),
                        onTap: () {
                          setState(() {
                            _selectedFolder = folder;
                            _controller.text = folder;
                          });
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: _selectedFolder == folder
                                ? tokens.accentSubtle
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Row(
                            children: <Widget>[
                              Icon(
                                Icons.folder_outlined,
                                size: 16,
                                color: _selectedFolder == folder
                                    ? tokens.accentPrimary
                                    : tokens.textSecondary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  folder.isEmpty ? '根目录' : folder,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: BlinkTypography.body(
                                    tokens,
                                    color: _selectedFolder == folder
                                        ? tokens.accentPrimary
                                        : tokens.textPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('media_move_confirm_button'),
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('确认移动'),
        ),
      ],
    );
  }
}
