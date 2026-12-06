import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/mobile_files_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/file_info_viewer.dart';
import 'package:blink_client/ui/mobile_fullscreen_opener_page.dart';
import 'package:blink_client/ui/vault_switcher_dialog.dart';

/// Mobile (`< 600px`) Files page replacing the legacy Notes bottom tab in M5
/// (`DEC-037`, `docs/ui.md` §4.5).
///
/// Features:
/// - Compact `44px` header + create menu (`新建笔记` / `新建文件夹`)
/// - Inline search bar (instant filename/path + FTS5 body search)
/// - Clickable breadcrumb path (`.blink/` and root `vault.json` always hidden)
/// - 4 scoped filter capsules (`全部` / `笔记` / `媒体` / `书`) with live counts
/// - Horizontal `最近编辑` card strip
/// - Current folder list (folders first, single tap to enter, files with kind
///   icon, private lock badge, size, and deferred placeholder badge)
/// - Long-press bottom action sheet (`重命名`, `移动`, `删除`, `设为/取消私密文件夹`
///   with inherited-child disabled hint, `分享` via injectable adapter, and
///   `释放本机副本` for downloaded large files)
/// - Pushes [BlinkMobileFullscreenOpenerPage] for ready or placeholder files
class BlinkMobileFilesPage extends StatefulWidget {
  const BlinkMobileFilesPage({
    required this.workspace,
    this.controller,
    this.shareAdapter,
    this.onOpenSearch,
    this.onManageVaults,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final MobileFilesController? controller;
  final MobileShareAdapter? shareAdapter;
  final VoidCallback? onOpenSearch;
  final VoidCallback? onManageVaults;

  @override
  State<BlinkMobileFilesPage> createState() => _BlinkMobileFilesPageState();
}

class _BlinkMobileFilesPageState extends State<BlinkMobileFilesPage> {
  late MobileFilesController _controller;
  late bool _ownsController;
  final TextEditingController _searchTextController = TextEditingController();
  int _lastVaultSwitchEpoch = 0;

  @override
  void initState() {
    super.initState();
    _lastVaultSwitchEpoch = widget.workspace.vaultSwitchEpoch;
    widget.workspace.addListener(_onWorkspaceChanged);
    _initController();
  }

  void _onWorkspaceChanged() {
    final currentEpoch = widget.workspace.vaultSwitchEpoch;
    if (currentEpoch != _lastVaultSwitchEpoch) {
      _lastVaultSwitchEpoch = currentEpoch;
      if (_searchTextController.text.isNotEmpty) {
        _searchTextController.clear();
      }
    }
  }

  void _initController() {
    if (widget.controller != null) {
      _controller = widget.controller!;
      _ownsController = false;
    } else {
      _controller = MobileFilesController(
        workspace: widget.workspace,
        shareAdapter: widget.shareAdapter,
      );
      _ownsController = true;
    }
    _searchTextController.text = _controller.searchQuery;
  }

  @override
  void didUpdateWidget(covariant BlinkMobileFilesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.workspace, widget.workspace)) {
      oldWidget.workspace.removeListener(_onWorkspaceChanged);
      _lastVaultSwitchEpoch = widget.workspace.vaultSwitchEpoch;
      widget.workspace.addListener(_onWorkspaceChanged);
    }
    if (!identical(oldWidget.controller, widget.controller) ||
        (!identical(oldWidget.workspace, widget.workspace) &&
            _ownsController)) {
      if (_ownsController) {
        _controller.dispose();
      }
      _initController();
    }
  }

  @override
  void dispose() {
    widget.workspace.removeListener(_onWorkspaceChanged);
    _searchTextController.dispose();
    if (_ownsController) {
      _controller.dispose();
    }
    super.dispose();
  }

  Future<void> _openFileFullscreen(String fileId) async {
    if (!mounted) {
      return;
    }
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => BlinkMobileFullscreenOpenerPage(
          workspace: widget.workspace,
          initialFileId: fileId,
          onShareFile: (record, {required bool isPrivate}) =>
              _controller.shareFileRecord(record, isPrivate: isPrivate),
          onRevealFolder: (folder) {
            _controller.clearSearch();
            _searchTextController.clear();
            _controller.setFilter(MobileFileFilter.all);
            _controller.enterFolder(folder);
          },
        ),
      ),
    );
    if (mounted) {
      _controller.reload();
    }
  }

  Future<void> _handleTapFileItem(MobileFileItem item) async {
    if (item.isFolder) {
      _controller.enterFolder(item.osRelPath);
      return;
    }
    if (item.isNestedVault) {
      widget.workspace.showBanner('该文件夹包含独立的数据文件夹配置，已按隔离规则锁定。', isError: true);
      return;
    }
    var fileId = item.fileRecord?.fileId;
    if (fileId == null) {
      final opened = await widget.workspace.fileWorkspace.openFileByPath(
        item.osRelPath,
        activate: false,
        revealInTree: false,
      );
      fileId = opened?.fileId;
    }
    if (fileId != null && mounted) {
      await _openFileFullscreen(fileId);
    }
  }

  Future<void> _showCreateMenu(BuildContext context) async {
    final tokens = BlinkColorTokens.of(context);
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: tokens.canvas,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      builder: (sheetContext) {
        return SafeArea(
          top: false,
          child: Column(
            key: const Key('mobile_files_create_sheet'),
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.symmetric(vertical: 8),
                  decoration: BoxDecoration(
                    color: tokens.borderHairline,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              if (!_controller.isAtRoot &&
                  _controller.currentFolderNote == null)
                ListTile(
                  key: const Key('mobile_files_create_folder_note'),
                  leading: Icon(
                    Icons.article_outlined,
                    color: tokens.accentPrimary,
                  ),
                  title: Text(
                    '创建文件夹笔记',
                    style: BlinkTypography.controlLabel(tokens),
                  ),
                  onTap: () => Navigator.of(sheetContext).pop('folder_note'),
                ),
              ListTile(
                key: const Key('mobile_files_new_note'),
                leading: Icon(
                  Icons.note_add_outlined,
                  color: tokens.accentPrimary,
                ),
                title: Text(
                  '新建笔记',
                  style: BlinkTypography.controlLabel(tokens),
                ),
                onTap: () => Navigator.of(sheetContext).pop('note'),
              ),
              ListTile(
                key: const Key('mobile_files_new_folder'),
                leading: Icon(
                  Icons.create_new_folder_outlined,
                  color: tokens.textSecondary,
                ),
                title: Text(
                  '新建文件夹',
                  style: BlinkTypography.controlLabel(tokens),
                ),
                onTap: () => Navigator.of(sheetContext).pop('folder'),
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );

    if (!mounted || action == null) {
      return;
    }
    if (action == 'note') {
      final created = await _controller.createNewNoteInCurrentFolder();
      if (created != null && mounted) {
        await _openFileFullscreen(created.fileId);
      }
    } else if (action == 'folder_note') {
      final created = await _controller.createOrOpenFolderNote(
        _controller.currentFolder,
      );
      if (created != null && mounted) {
        await _openFileFullscreen(created.fileId);
      }
    } else if (action == 'folder') {
      await _promptCreateFolder();
    }
  }

  Future<void> _promptCreateFolder() async {
    final tokens = BlinkColorTokens.of(context);
    final textController = TextEditingController();
    try {
      final name = await showDialog<String>(
        context: context,
        builder: (dialogContext) {
          return AlertDialog(
            key: const Key('mobile_new_folder_dialog'),
            backgroundColor: tokens.canvas,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: tokens.borderHairline, width: 1),
            ),
            title: Text('新建文件夹', style: BlinkTypography.sectionHeading(tokens)),
            content: TextField(
              key: const Key('mobile_new_folder_input'),
              controller: textController,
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
                key: const Key('mobile_new_folder_confirm'),
                onPressed: () =>
                    Navigator.of(dialogContext).pop(textController.text),
                child: const Text('创建'),
              ),
            ],
          );
        },
      );
      if (name != null && name.trim().isNotEmpty && mounted) {
        await _controller.createNewFolderInCurrentFolder(name.trim());
      }
    } finally {
      textController.dispose();
    }
  }

  Future<void> _showItemActionSheet(MobileFileItem item) async {
    if (item.isNestedVault) {
      widget.workspace.showBanner('该文件夹包含独立的数据文件夹配置，已按隔离规则锁定。', isError: true);
      return;
    }
    final tokens = BlinkColorTokens.of(context);
    final isDownloading = item.isFile && item.isDownloading;
    final isVirtualFolder = item.isFolder && item.isVirtualFolder;
    final canMutatePath = !isDownloading && !isVirtualFolder;
    final canShare = item.isFile && item.isDownloaded;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: tokens.canvas,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      builder: (sheetContext) {
        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            key: const Key('mobile_file_action_sheet'),
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(top: 8, bottom: 6),
                    decoration: BoxDecoration(
                      color: tokens.borderHairline,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        item.isFolder
                            ? Icons.folder_outlined
                            : iconForVaultFileKind(
                                item.fileKind ?? VaultFileKind.other,
                                fileName: item.name,
                              ),
                        size: 20,
                        color: item.isPrivate
                            ? tokens.privacyPrivate
                            : tokens.accentPrimary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              item.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: BlinkTypography.controlLabel(tokens),
                            ),
                            Text(
                              item.osRelPath,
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
                    ],
                  ),
                ),
                Divider(height: 1, color: tokens.borderHairline),
                if (item.isFolder && !isVirtualFolder)
                  ListTile(
                    key: Key(
                      item.hasFolderNote
                          ? 'mobile_action_open_folder_note'
                          : 'mobile_action_create_folder_note',
                    ),
                    minVerticalPadding: 10,
                    leading: Icon(
                      Icons.article_outlined,
                      size: 20,
                      color: tokens.accentPrimary,
                    ),
                    title: Text(
                      item.hasFolderNote ? '打开文件夹笔记' : '创建文件夹笔记',
                      style: BlinkTypography.controlLabel(tokens),
                    ),
                    onTap: () async {
                      Navigator.of(sheetContext).pop();
                      final record = await _controller.createOrOpenFolderNote(
                        item.osRelPath,
                      );
                      if (record != null && mounted) {
                        await _openFileFullscreen(record.fileId);
                      }
                    },
                  ),
                ListTile(
                  key: const Key('mobile_action_rename'),
                  enabled: canMutatePath,
                  minVerticalPadding: 10,
                  leading: Icon(
                    Icons.drive_file_rename_outline_rounded,
                    size: 20,
                    color: canMutatePath
                        ? tokens.textSecondary
                        : tokens.textMuted,
                  ),
                  title: Text(
                    '重命名',
                    style: BlinkTypography.controlLabel(tokens).copyWith(
                      color: canMutatePath
                          ? tokens.textPrimary
                          : tokens.textMuted,
                    ),
                  ),
                  subtitle: isDownloading
                      ? Text(
                          '文件下载中，请等待完成后再重命名',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        )
                      : isVirtualFolder
                      ? Text(
                          '该文件夹仅含未下载占位文件，请下载文件后再重命名',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        )
                      : null,
                  onTap: canMutatePath
                      ? () {
                          Navigator.of(sheetContext).pop();
                          unawaited(_promptRenameItem(item));
                        }
                      : null,
                ),
                ListTile(
                  key: const Key('mobile_action_move'),
                  enabled: canMutatePath,
                  minVerticalPadding: 10,
                  leading: Icon(
                    Icons.drive_file_move_outlined,
                    size: 20,
                    color: canMutatePath
                        ? tokens.textSecondary
                        : tokens.textMuted,
                  ),
                  title: Text(
                    '移动',
                    style: BlinkTypography.controlLabel(tokens).copyWith(
                      color: canMutatePath
                          ? tokens.textPrimary
                          : tokens.textMuted,
                    ),
                  ),
                  subtitle: isDownloading
                      ? Text(
                          '文件下载中，请等待完成后再移动',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        )
                      : isVirtualFolder
                      ? Text(
                          '该文件夹仅含未下载占位文件，请下载文件后再移动',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        )
                      : null,
                  onTap: canMutatePath
                      ? () {
                          Navigator.of(sheetContext).pop();
                          unawaited(_promptMoveItem(item));
                        }
                      : null,
                ),
                if (item.isFolder) ...<Widget>[
                  if (item.isInheritedPrivate)
                    ListTile(
                      key: const Key('mobile_action_inherited_private'),
                      enabled: false,
                      minVerticalPadding: 10,
                      leading: Icon(
                        Icons.lock_outline_rounded,
                        size: 20,
                        color: tokens.textMuted,
                      ),
                      title: Text(
                        '私密文件夹（继承自上级）',
                        style: BlinkTypography.controlLabel(tokens)
                            .copyWith(color: tokens.textMuted),
                      ),
                      subtitle: Text(
                        '继承自上级私密文件夹，请在上级目录取消私密标记',
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: tokens.textMuted,
                        ),
                      ),
                    )
                  else
                    ListTile(
                      key: const Key('mobile_action_toggle_private'),
                      enabled: !isVirtualFolder,
                      minVerticalPadding: 10,
                      leading: Icon(
                        item.hasDirectPrivateMarker
                            ? Icons.lock_open_rounded
                            : Icons.lock_outline_rounded,
                        size: 20,
                        color: isVirtualFolder
                            ? tokens.textMuted
                            : tokens.privacyPrivate,
                      ),
                      title: Text(
                        item.hasDirectPrivateMarker ? '取消私密文件夹' : '设为私密文件夹',
                        style: BlinkTypography.controlLabel(tokens).copyWith(
                          color: isVirtualFolder
                              ? tokens.textMuted
                              : tokens.textPrimary,
                        ),
                      ),
                      subtitle: Text(
                        isVirtualFolder
                            ? '该文件夹仅含未下载占位文件，请先下载文件后再设置私密标记'
                            : item.hasDirectPrivateMarker
                            ? '移除本文件夹的私密标记'
                            : '目录内文件将仅限本机隔离，不经云端中继',
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: isVirtualFolder
                              ? tokens.textMuted
                              : tokens.textSecondary,
                        ),
                      ),
                      onTap: !isVirtualFolder
                          ? () {
                              Navigator.of(sheetContext).pop();
                              unawaited(_controller.toggleFolderPrivate(item));
                            }
                          : null,
                    ),
                ],
                ListTile(
                  key: const Key('mobile_action_share'),
                  enabled: canShare || item.isFolder,
                  minVerticalPadding: 10,
                  leading: Icon(
                    Icons.ios_share_rounded,
                    size: 20,
                    color: canShare ? tokens.textSecondary : tokens.textMuted,
                  ),
                  title: Text(
                    '分享',
                    style: BlinkTypography.controlLabel(tokens).copyWith(
                      color: canShare ? tokens.textPrimary : tokens.textMuted,
                    ),
                  ),
                  subtitle: item.isFolder
                      ? Text(
                          '请进入文件夹选择具体文件分享',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        )
                      : !canShare
                      ? Text(
                          '尚未下载到本机，请先下载后再分享',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        )
                      : item.isPrivate
                      ? Text(
                          '私密文件仅交由你选中的本机应用处理',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.privacyPrivate,
                          ),
                        )
                      : null,
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    unawaited(_controller.shareItem(item));
                  },
                ),
                if (item.isFile &&
                    item.canEvictLocalCopy &&
                    item.fileRecord != null)
                  ListTile(
                    key: const Key('mobile_action_evict_local'),
                    minVerticalPadding: 10,
                    leading: Icon(
                      Icons.cloud_done_outlined,
                      size: 20,
                      color: tokens.textSecondary,
                    ),
                    title: Text(
                      '释放本机副本',
                      style: BlinkTypography.controlLabel(tokens),
                    ),
                    subtitle: Text(
                      '仅释放本机空间，不会删除云端与其他设备上的文件',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textSecondary,
                      ),
                    ),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      unawaited(_controller.evictLocalCopy(item.fileRecord!));
                    },
                  ),
                Divider(height: 1, color: tokens.borderHairline),
                ListTile(
                  key: const Key('mobile_action_delete'),
                  enabled: canMutatePath,
                  minVerticalPadding: 10,
                  leading: Icon(
                    Icons.delete_outline_rounded,
                    size: 20,
                    color: canMutatePath ? tokens.statusErr : tokens.textMuted,
                  ),
                  title: Text(
                    '删除',
                    style: BlinkTypography.controlLabel(tokens).copyWith(
                      color: canMutatePath
                          ? tokens.statusErr
                          : tokens.textMuted,
                    ),
                  ),
                  subtitle: Text(
                    isDownloading
                        ? '文件下载中，请等待完成后再删除'
                        : isVirtualFolder
                        ? '请进入文件夹逐一删除未下载占位文件'
                        : item.isPlaceholder
                        ? '删除此未下载文件记录'
                        : '移入回收站，可随时还原',
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textMuted,
                    ),
                  ),
                  onTap: canMutatePath
                      ? () {
                          Navigator.of(sheetContext).pop();
                          unawaited(_controller.deleteItem(item));
                        }
                      : null,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _promptRenameItem(MobileFileItem item) async {
    if (item.isFile && item.isDownloading) {
      widget.workspace.showBanner('文件正在下载中，请等待下载完成后再重命名。', isError: true);
      return;
    }
    if (item.isFolder && item.isVirtualFolder) {
      widget.workspace.showBanner('该文件夹仅含未下载占位文件，请下载文件后再重命名。', isError: true);
      return;
    }
    final isMdFile =
        item.isFile &&
        item.name.length > 3 &&
        item.name.toLowerCase().endsWith('.md');
    final initialText = isMdFile
        ? item.name.substring(0, item.name.length - 3)
        : item.name;
    final caseInsensitive = widget.workspace.fileVault?.config.caseInsensitive;
    final isFolderNoteFile =
        item.isFile &&
        isFolderNotePath(item.osRelPath, caseInsensitive: caseInsensitive);

    final rawNewName = await showDialog<String>(
      context: context,
      builder: (_) => _MobileRenameItemDialog(
        item: item,
        initialText: initialText,
        isMdFile: isMdFile,
        isFolderNoteFile: isFolderNoteFile,
        caseInsensitive: caseInsensitive,
      ),
    );
    if (rawNewName == null || rawNewName.trim().isEmpty || !mounted) {
      return;
    }
    var finalName = sanitizeFileName(rawNewName.trim(), fallback: item.name);
    if (isMdFile && !finalName.toLowerCase().endsWith('.md')) {
      finalName = '$finalName.md';
    }
    if (finalName == item.name) {
      return;
    }
    final destRel = item.parentOsRelPath.isEmpty
        ? finalName
        : '${item.parentOsRelPath}/$finalName';
    if (item.isFile && item.isPlaceholder) {
      await _controller.movePlaceholderItem(item, destRel);
    } else {
      final moved = await _promptAndExecuteMobileMove(
        fromOsRelPath: item.osRelPath,
        toOsRelPath: destRel,
      );
      if (moved && item.isFolder) {
        _controller.remapCurrentFolderAfterMove(item.osRelPath, destRel);
      }
    }
  }

  Future<void> _promptMoveItem(MobileFileItem item) async {
    if (item.isFile && item.isDownloading) {
      widget.workspace.showBanner('文件正在下载中，请等待下载完成后再移动。', isError: true);
      return;
    }
    if (item.isFolder && item.isVirtualFolder) {
      widget.workspace.showBanner('该文件夹仅含未下载占位文件，请下载文件后再移动。', isError: true);
      return;
    }
    final tokens = BlinkColorTokens.of(context);
    final folders = _controller.listMovableDestinationFolders(item);

    final targetFolder = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: tokens.canvas,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      builder: (sheetContext) {
        return SafeArea(
          top: false,
          child: SizedBox(
            key: const Key('mobile_move_sheet'),
            height: 360,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(top: 8, bottom: 6),
                    decoration: BoxDecoration(
                      color: tokens.borderHairline,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                  child: Text(
                    '移动 “${item.displayName}” 到…',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BlinkTypography.sectionHeading(tokens),
                  ),
                ),
                Divider(height: 1, color: tokens.borderHairline),
                Expanded(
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
                            final label = folder.isEmpty ? '全部文件（根目录）' : folder;
                            return ListTile(
                              key: Key(
                                'mobile_move_target_${folder.isEmpty ? "root" : folder}',
                              ),
                              leading: Icon(
                                Icons.folder_outlined,
                                size: 20,
                                color: tokens.textSecondary,
                              ),
                              title: Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: BlinkTypography.controlLabel(tokens),
                              ),
                              onTap: () =>
                                  Navigator.of(sheetContext).pop(folder),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );

    if (targetFolder == null || !mounted) {
      return;
    }
    final destRel = targetFolder.isEmpty
        ? item.name
        : '$targetFolder/${item.name}';
    if (item.isFile && item.isPlaceholder) {
      await _controller.movePlaceholderItem(item, destRel);
    } else {
      final moved = await _promptAndExecuteMobileMove(
        fromOsRelPath: item.osRelPath,
        toOsRelPath: destRel,
      );
      if (moved && item.isFolder) {
        _controller.remapCurrentFolderAfterMove(item.osRelPath, destRel);
      }
    }
  }

  Future<bool> _promptAndExecuteMobileMove({
    required String fromOsRelPath,
    required String toOsRelPath,
  }) async {
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    final plan = await widget.workspace.fileWorkspace.planMove(
      fromOsRelPath: fromOsRelPath,
      toOsRelPath: toOsRelPath,
    );
    if (plan == null || plan.fromOsRelPath == plan.toOsRelPath) {
      return false;
    }

    var updateLinks = false;
    if (plan.affectedLinkCount > 0) {
      if (!mounted) {
        return false;
      }
      final tokens = BlinkColorTokens.of(context);
      final choice = await showDialog<String>(
        context: context,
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
                onPressed: () =>
                    Navigator.of(dialogContext).pop('update_links'),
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

    final handle = await widget.workspace.fileWorkspace.executeMove(
      plan,
      updateLinks: updateLinks,
    );
    _controller.reload();
    return handle != null;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        _controller,
        widget.workspace,
        widget.workspace.globalTasks,
      ]),
      builder: (context, _) {
        final entries = _controller.entries;
        final currentFolderNote = _controller.currentFolderNote;
        final recent = _controller.recentEdited;
        final breadcrumbs = _controller.breadcrumbs;
        final showRecentSection =
            recent.isNotEmpty &&
            _controller.searchQuery.trim().isEmpty &&
            _controller.activeFilter == MobileFileFilter.all &&
            _controller.isAtRoot;

        return ColoredBox(
          key: const Key('mobile_files_page'),
          color: tokens.canvas,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildHeader(context, tokens),
              _buildSearchBar(tokens),
              _buildBreadcrumbs(tokens, breadcrumbs),
              _buildFilterCapsules(tokens),
              Divider(height: 1, color: tokens.borderHairline),
              Expanded(
                child: CustomScrollView(
                  key: const Key('mobile_files_scroll_view'),
                  slivers: <Widget>[
                    if (showRecentSection)
                      SliverToBoxAdapter(
                        child: _buildRecentSection(tokens, recent),
                      ),
                    if (currentFolderNote != null)
                      SliverPadding(
                        padding: EdgeInsets.fromLTRB(
                          12,
                          8,
                          12,
                          entries.isEmpty ? 24 : 2,
                        ),
                        sliver: SliverToBoxAdapter(
                          child: _buildFolderNoteEntryCard(
                            tokens,
                            currentFolderNote,
                          ),
                        ),
                      ),
                    if (entries.isEmpty && currentFolderNote == null)
                      SliverFillRemaining(
                        hasScrollBody: false,
                        child: _buildEmptyState(tokens),
                      )
                    else if (entries.isNotEmpty)
                      SliverPadding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                        sliver: SliverList.separated(
                          itemCount: entries.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 6),
                          itemBuilder: (context, index) {
                            final item = entries[index];
                            return _MobileFileRow(
                              item: item,
                              showFolderSubtitle:
                                  _controller.activeFilter !=
                                      MobileFileFilter.all ||
                                  _controller.searchQuery.trim().isNotEmpty,
                              onTap: () => unawaited(_handleTapFileItem(item)),
                              onLongPress: () =>
                                  unawaited(_showItemActionSheet(item)),
                              onMorePressed: () =>
                                  unawaited(_showItemActionSheet(item)),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _showVaultSwitcherSheet() async {
    final tokens = BlinkColorTokens.of(context);
    final vaults = widget.workspace.registeredVaults;
    final activeId = widget.workspace.activeRegisteredVault?.id;
    final defaultId = widget.workspace.defaultRegisteredVault?.id;
    final isLocked = widget.workspace.isVaultSwitchingLocked;

    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: tokens.canvas,
      isScrollControlled: true,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      builder: (sheetContext) {
        final maxSheetHeight = MediaQuery.sizeOf(sheetContext).height * 0.72;
        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxSheetHeight),
            child: Column(
              key: const Key('mobile_vault_switcher_sheet'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(top: 8, bottom: 6),
                    decoration: BoxDecoration(
                      color: tokens.borderHairline,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                  child: Text(
                    '切换数据文件夹',
                    style: BlinkTypography.sectionHeading(tokens),
                  ),
                ),
                if (isLocked)
                  Container(
                    key: const Key('mobile_vault_switcher_locked_notice'),
                    margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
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
                          Icons.lock_outline_rounded,
                          size: 16,
                          color: tokens.statusWarn,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            widget.workspace.vaultSwitchLockReason ??
                                '当前已锁定数据文件夹，暂不支持切换。',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.statusWarn,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                Divider(height: 1, color: tokens.borderHairline),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: vaults.length,
                    itemBuilder: (context, index) {
                      final entry = vaults[index];
                      final isActive = entry.id == activeId;
                      final isDefault = entry.id == defaultId;
                      final report = widget.workspace.globalTasks
                          .reportForVault(entry.id);
                      final isUnavailable =
                          report != null && !report.isAvailable;

                      return ListTile(
                        key: Key('mobile_vault_switcher_item_${entry.id}'),
                        enabled: !isLocked,
                        minVerticalPadding: 10,
                        leading: Stack(
                          clipBehavior: Clip.none,
                          children: <Widget>[
                            Icon(
                              isActive
                                  ? Icons.folder_open_rounded
                                  : Icons.folder_outlined,
                              size: 22,
                              color: isUnavailable
                                  ? tokens.statusWarn
                                  : isActive
                                  ? tokens.accentPrimary
                                  : tokens.textSecondary,
                            ),
                            if (isUnavailable)
                              Positioned(
                                right: -2,
                                top: -2,
                                child: Container(
                                  key: Key(
                                    'mobile_vault_unavailable_dot_${entry.id}',
                                  ),
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    color: tokens.statusWarn,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        title: Row(
                          children: <Widget>[
                            Flexible(
                              child: Text(
                                entry.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: BlinkTypography.controlLabel(tokens)
                                    .copyWith(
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
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: tokens.sidebar,
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: tokens.borderHairline,
                                  ),
                                ),
                                child: Text(
                                  '默认',
                                  style: BlinkTypography.badge(
                                    color: tokens.textSecondary,
                                  ).copyWith(fontSize: 11),
                                ),
                              ),
                            ],
                          ],
                        ),
                        subtitle: isUnavailable
                            ? Text(
                                describeVaultUnavailableReason(report),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: BlinkTypography.metaLabel(
                                  tokens,
                                  color: tokens.statusWarn,
                                ),
                              )
                            : isActive
                            ? Text(
                                '当前使用',
                                style: BlinkTypography.metaLabel(
                                  tokens,
                                  color: tokens.textMuted,
                                ),
                              )
                            : null,
                        trailing: isActive
                            ? Icon(
                                Icons.check_rounded,
                                key: Key(
                                  'mobile_vault_active_check_${entry.id}',
                                ),
                                size: 20,
                                color: tokens.accentPrimary,
                              )
                            : null,
                        onTap: isLocked
                            ? null
                            : () =>
                                  Navigator.of(sheetContext)
                                      .pop('switch:${entry.id}'),
                      );
                    },
                  ),
                ),
                Divider(height: 1, color: tokens.borderHairline),
                ListTile(
                  key: const Key('mobile_vault_switcher_create'),
                  minVerticalPadding: 10,
                  leading: Icon(
                    Icons.create_new_folder_outlined,
                    size: 20,
                    color: tokens.accentPrimary,
                  ),
                  title: Text(
                    '新建数据文件夹',
                    style: BlinkTypography.controlLabel(tokens),
                  ),
                  onTap: () => Navigator.of(sheetContext).pop('create'),
                ),
                ListTile(
                  key: const Key('mobile_vault_switcher_manage'),
                  minVerticalPadding: 10,
                  leading: Icon(
                    Icons.tune_rounded,
                    size: 20,
                    color: tokens.textSecondary,
                  ),
                  title: Text(
                    '管理数据文件夹',
                    style: BlinkTypography.controlLabel(tokens),
                  ),
                  onTap: () => Navigator.of(sheetContext).pop('manage'),
                ),
                const SizedBox(height: 6),
              ],
            ),
          ),
        );
      },
    );

    if (!mounted || action == null) {
      return;
    }
    if (action == 'create') {
      await showCreateVaultDialog(
        context,
        workspace: widget.workspace,
        isMobilePlatform: true,
        switchImmediately: !widget.workspace.isVaultSwitchingLocked,
      );
      return;
    }
    if (action == 'manage') {
      if (widget.onManageVaults != null) {
        widget.onManageVaults!();
      } else {
        widget.workspace.openSettingsCategory(SettingsCategory.storage);
      }
      return;
    }
    if (action.startsWith('switch:')) {
      final entryId = action.substring('switch:'.length);
      if (entryId != widget.workspace.activeRegisteredVault?.id) {
        await widget.workspace.switchToRegisteredVault(entryId);
      }
    }
  }

  Widget _buildHeader(BuildContext context, BlinkColorTokens tokens) {
    final isLocked = widget.workspace.isVaultSwitchingLocked;
    return Container(
      key: const Key('mobile_files_header'),
      height: 45,
      padding: const EdgeInsets.fromLTRB(6, 0, 4, 0),
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: InkWell(
                key: const Key('mobile_vault_switcher'),
                borderRadius: BorderRadius.circular(8),
                onTap: () => unawaited(_showVaultSwitcherSheet()),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            widget.workspace.activeVaultDisplayName,
                            key: const Key('mobile_vault_switcher_label'),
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
                          size: 18,
                          color: isLocked
                              ? tokens.statusWarn
                              : tokens.textSecondary,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            key: const Key('mobile_files_add_button'),
            tooltip: '新建笔记或文件夹',
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            onPressed: widget.workspace.hasOpenVault
                ? () => unawaited(_showCreateMenu(context))
                : null,
            icon: Icon(
              Icons.add_rounded,
              size: 22,
              color: tokens.accentPrimary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBar(BlinkColorTokens tokens) {
    final hasQuery = _controller.searchQuery.isNotEmpty;
    return Padding(
      key: const Key('mobile_files_search_bar'),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
      child: Container(
        height: 40,
        decoration: BoxDecoration(
          color: tokens.sidebar,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: tokens.borderHairline, width: 1),
        ),
        child: Row(
          children: <Widget>[
            const SizedBox(width: 10),
            Icon(Icons.search_rounded, size: 18, color: tokens.textMuted),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                key: const Key('mobile_files_search_input'),
                controller: _searchTextController,
                textInputAction: TextInputAction.search,
                style: BlinkTypography.body(tokens),
                decoration: InputDecoration(
                  hintText: '搜索文件、文件夹或正文…',
                  hintStyle: BlinkTypography.body(
                    tokens,
                    color: tokens.textMuted,
                  ),
                  border: InputBorder.none,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 8),
                ),
                onChanged: _controller.setSearchQuery,
              ),
            ),
            if (hasQuery)
              IconButton(
                key: const Key('mobile_files_search_clear'),
                tooltip: '清除搜索',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                onPressed: () {
                  _searchTextController.clear();
                  _controller.clearSearch();
                },
                icon: Icon(
                  Icons.close_rounded,
                  size: 16,
                  color: tokens.textSecondary,
                ),
              )
            else
              const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }

  Widget _buildBreadcrumbs(
    BlinkColorTokens tokens,
    List<MobileBreadcrumbSegment> breadcrumbs,
  ) {
    return SizedBox(
      key: const Key('mobile_files_breadcrumbs'),
      height: 36,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        itemCount: breadcrumbs.length,
        separatorBuilder: (_, _) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Icon(
            Icons.chevron_right_rounded,
            size: 16,
            color: tokens.textMuted,
          ),
        ),
        itemBuilder: (context, index) {
          final seg = breadcrumbs[index];
          final isCurrent = index == breadcrumbs.length - 1;
          return Center(
            child: InkWell(
              key: Key(
                'mobile_breadcrumb_${seg.osRelPath.isEmpty ? "root" : seg.osRelPath}',
              ),
              borderRadius: BorderRadius.circular(6),
              onTap: isCurrent
                  ? null
                  : () => _controller.navigateToBreadcrumb(seg.osRelPath),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Text(
                  seg.label,
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: isCurrent
                        ? tokens.textPrimary
                        : tokens.accentPrimary,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildFilterCapsules(BlinkColorTokens tokens) {
    return SizedBox(
      key: const Key('mobile_files_filter_bar'),
      height: 44,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        itemCount: MobileFileFilter.values.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final filter = MobileFileFilter.values[index];
          final selected = _controller.activeFilter == filter;
          final count = _controller.countForFilter(filter);
          return InkWell(
            key: Key('mobile_files_filter_${filter.name}'),
            borderRadius: BorderRadius.circular(999),
            onTap: () => _controller.setFilter(filter),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: selected ? tokens.accentSubtle : tokens.sidebar,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: selected
                      ? tokens.accentPrimary
                      : tokens.borderHairline,
                  width: 1,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    filter.label,
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: selected
                          ? tokens.accentPrimary
                          : tokens.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '$count',
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: selected ? tokens.accentPrimary : tokens.textMuted,
                    ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildRecentSection(
    BlinkColorTokens tokens,
    List<MobileRecentFileItem> recent,
  ) {
    return Column(
      key: const Key('mobile_files_recent_section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
          child: Text(
            '最近编辑',
            style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
          ),
        ),
        SizedBox(
          height: 86,
          child: ListView.separated(
            key: const Key('mobile_files_recent_list'),
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: recent.length,
            separatorBuilder: (_, _) => const SizedBox(width: 8),
            itemBuilder: (context, index) {
              final item = recent[index];
              return InkWell(
                key: Key('mobile_recent_card_${item.record.fileId}'),
                borderRadius: BorderRadius.circular(10),
                onTap: () => unawaited(_openFileFullscreen(item.record.fileId)),
                child: Container(
                  width: 156,
                  padding: const EdgeInsets.all(10),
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
                          Icon(
                            iconForVaultFileKind(
                              item.record.kind,
                              fileName: item.record.relPath,
                            ),
                            size: 16,
                            color: tokens.accentPrimary,
                          ),
                          const Spacer(),
                          if (item.isPrivate)
                            Padding(
                              padding: const EdgeInsets.only(right: 4),
                              child: Icon(
                                Icons.lock_outline_rounded,
                                size: 13,
                                color: tokens.privacyPrivate,
                              ),
                            ),
                          if (item.isPlaceholder || item.isDownloading)
                            Icon(
                              Icons.cloud_download_outlined,
                              size: 14,
                              color: tokens.accentPrimary,
                            ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        item.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BlinkTypography.controlLabel(tokens),
                      ),
                      const Spacer(),
                      Text(
                        item.folderDisplayPath,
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
              );
            },
          ),
        ),
        const SizedBox(height: 6),
      ],
    );
  }

  Widget _buildFolderNoteEntryCard(
    BlinkColorTokens tokens,
    MobileFileItem folderNote,
  ) {
    return Material(
      color: tokens.accentSubtle,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: tokens.accentPrimary.withValues(alpha: 0.35),
          width: 1,
        ),
      ),
      child: InkWell(
        key: const Key('mobile_folder_note_entry'),
        borderRadius: BorderRadius.circular(10),
        onTap: () => unawaited(_handleTapFileItem(folderNote)),
        onLongPress: () => unawaited(_showItemActionSheet(folderNote)),
        child: Container(
          constraints: const BoxConstraints(minHeight: 56),
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.article_outlined,
                size: 22,
                color: folderNote.isPrivate
                    ? tokens.privacyPrivate
                    : tokens.accentPrimary,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            folderNote.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: BlinkTypography.controlLabel(tokens)
                                .copyWith(
                                  color: tokens.accentPrimary,
                                  fontWeight: FontWeight.w500,
                                ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: tokens.canvas,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: tokens.accentPrimary.withValues(
                                alpha: 0.35,
                              ),
                            ),
                          ),
                          child: Text(
                            '文件夹笔记',
                            style: BlinkTypography.badge(
                              color: tokens.accentPrimary,
                            ).copyWith(fontSize: 11),
                          ),
                        ),
                        if (folderNote.isPrivate) ...<Widget>[
                          const SizedBox(width: 6),
                          Icon(
                            Icons.lock_outline_rounded,
                            key: Key(
                              'mobile_item_private_${folderNote.osRelPath}',
                            ),
                            size: 14,
                            color: tokens.privacyPrivate,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '打开当前文件夹导航页',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const Key('mobile_folder_note_more'),
                tooltip: '更多操作',
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                onPressed: () => unawaited(_showItemActionSheet(folderNote)),
                icon: Icon(
                  Icons.more_horiz_rounded,
                  size: 18,
                  color: tokens.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyState(BlinkColorTokens tokens) {
    final hasQuery = _controller.searchQuery.trim().isNotEmpty;
    final filter = _controller.activeFilter;
    final title = hasQuery
        ? '没有找到匹配的文件'
        : filter != MobileFileFilter.all
        ? '暂无${filter.label}文件'
        : '当前文件夹为空';
    final subtitle = hasQuery
        ? '试试更换关键词，或清除搜索条件查看全部文件'
        : filter != MobileFileFilter.all
        ? '切换到“全部”可浏览完整文件夹目录'
        : '点击右上角“+”可在此新建笔记或文件夹';

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              hasQuery ? Icons.search_off_rounded : Icons.folder_open_outlined,
              size: 36,
              color: tokens.textMuted,
            ),
            const SizedBox(height: 10),
            Text(title, style: BlinkTypography.sectionHeading(tokens)),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: BlinkTypography.body(tokens, color: tokens.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

class _MobileFileRow extends StatelessWidget {
  const _MobileFileRow({
    required this.item,
    required this.showFolderSubtitle,
    required this.onTap,
    required this.onLongPress,
    required this.onMorePressed,
  });

  final MobileFileItem item;
  final bool showFolderSubtitle;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onMorePressed;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final rowKey = item.isFolder
        ? Key('mobile_folder_item_${item.osRelPath}')
        : item.isNestedVault
        ? Key('mobile_nested_vault_item_${item.osRelPath}')
        : Key('mobile_file_item_${item.osRelPath}');

    final iconData = item.isNestedVault
        ? Icons.folder_off_outlined
        : item.isFolder
        ? Icons.folder_outlined
        : iconForVaultFileKind(
            item.fileKind ?? VaultFileKind.other,
            fileName: item.name,
          );
    final iconColor = item.isNestedVault
        ? tokens.textMuted
        : item.isPrivate
        ? tokens.privacyPrivate
        : item.isFolder
        ? tokens.accentPrimary
        : tokens.textSecondary;

    final String subtitleText;
    if (item.isNestedVault) {
      subtitleText = '其他数据文件夹（已锁定）';
    } else if (item.isFolder) {
      subtitleText = item.isInheritedPrivate
          ? '继承自上级私密文件夹'
          : item.isPrivate
          ? '私密文件夹'
          : '文件夹';
    } else {
      final sizeLabel = formatByteSize(item.byteSize);
      subtitleText = showFolderSubtitle
          ? '${item.folderDisplayPath} · $sizeLabel'
          : sizeLabel;
    }

    return Material(
      color: tokens.sidebar,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      child: InkWell(
        key: rowKey,
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        onLongPress: item.isNestedVault ? null : onLongPress,
        child: Container(
          constraints: const BoxConstraints(minHeight: 56),
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
          child: Row(
            children: <Widget>[
              Icon(iconData, size: 22, color: iconColor),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            item.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: BlinkTypography.controlLabel(tokens)
                                .copyWith(
                                  color: item.isNestedVault
                                      ? tokens.textMuted
                                      : tokens.textPrimary,
                                ),
                          ),
                        ),
                        if (item.isPrivate) ...<Widget>[
                          const SizedBox(width: 6),
                          Icon(
                            Icons.lock_outline_rounded,
                            key: Key('mobile_item_private_${item.osRelPath}'),
                            size: 14,
                            color: tokens.privacyPrivate,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            subtitleText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                BlinkTypography.metaLabel(
                                  tokens,
                                  color: tokens.textMuted,
                                ).copyWith(
                                  fontFeatures: BlinkTypography.tabularFigures,
                                ),
                          ),
                        ),
                        if (item.isFile &&
                            (item.isPlaceholder ||
                                item.isDownloading)) ...<Widget>[
                          const SizedBox(width: 8),
                          Container(
                            key: Key(
                              'mobile_item_placeholder_badge_${item.osRelPath}',
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: tokens.accentSubtle,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Icon(
                                  Icons.cloud_download_outlined,
                                  size: 12,
                                  color: tokens.accentPrimary,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  item.isDownloading ? '下载中' : '未下载',
                                  style: BlinkTypography.badge(
                                    color: tokens.accentPrimary,
                                  ).copyWith(fontSize: 11),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              if (item.isFolder)
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: tokens.textMuted,
                ),
              if (!item.isNestedVault)
                IconButton(
                  key: Key('mobile_item_more_${item.osRelPath}'),
                  tooltip: '更多操作',
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  onPressed: onMorePressed,
                  icon: Icon(
                    Icons.more_horiz_rounded,
                    size: 18,
                    color: tokens.textSecondary,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MobileRenameItemDialog extends StatefulWidget {
  const _MobileRenameItemDialog({
    required this.item,
    required this.initialText,
    required this.isMdFile,
    required this.isFolderNoteFile,
    required this.caseInsensitive,
  });

  final MobileFileItem item;
  final String initialText;
  final bool isMdFile;
  final bool isFolderNoteFile;
  final bool? caseInsensitive;

  @override
  State<_MobileRenameItemDialog> createState() =>
      _MobileRenameItemDialogState();
}

class _MobileRenameItemDialogState extends State<_MobileRenameItemDialog> {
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
    final item = widget.item;

    return AlertDialog(
      key: const Key('mobile_rename_dialog'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      title: Text(
        item.isFolder ? '重命名文件夹' : '重命名文件',
        style: BlinkTypography.sectionHeading(tokens),
      ),
      content: ValueListenableBuilder<TextEditingValue>(
        valueListenable: _controller,
        builder: (context, value, _) {
          var breaksFolderNote = false;
          final trimmed = value.text.trim();
          if (widget.isFolderNoteFile && trimmed.isNotEmpty) {
            var candidateName = sanitizeFileName(trimmed, fallback: item.name);
            if (widget.isMdFile &&
                !candidateName.toLowerCase().endsWith('.md')) {
              candidateName = '$candidateName.md';
            }
            final candidateDest = item.parentOsRelPath.isEmpty
                ? candidateName
                : '${item.parentOsRelPath}/$candidateName';
            breaksFolderNote = doesRenameBreakFolderNote(
              fromOsRelPath: item.osRelPath,
              toOsRelPath: candidateDest,
              caseInsensitive: widget.caseInsensitive,
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              TextField(
                key: const Key('mobile_rename_input'),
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
                  key: const Key('mobile_rename_folder_note_warning'),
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
          key: const Key('mobile_rename_confirm'),
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('确定'),
        ),
      ],
    );
  }
}
