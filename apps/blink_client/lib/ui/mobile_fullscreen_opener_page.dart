import 'dart:async';
import 'dart:math' as math;

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_explorer_controller.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/mobile_files_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/sync_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/file_info_viewer.dart';
import 'package:blink_client/ui/workspace_meta_docs_panel.dart';

/// Fullscreen mobile (`< 600px`) file viewer/editor and on-demand download
/// screen (`docs/ui.md` §4.5, `docs/design/file-vault.md` §9 & §11).
///
/// Covers the shell's mobile bottom bar via a dedicated Navigator route,
/// protects top/bottom [SafeArea], and switches seamlessly between:
/// 1. Deferred large-file placeholder card (`下载` / progress / honest error + `重试`)
/// 2. Any [FileOpener] registered in [BlinkWorkspaceController.openerRegistry]
///    (Markdown editor, Image viewer, File info / system default, or later waves)
class BlinkMobileFullscreenOpenerPage extends StatefulWidget {
  const BlinkMobileFullscreenOpenerPage({
    required this.workspace,
    required this.initialFileId,
    this.initialOpenerId,
    this.initialLineIndex,
    this.onShareFile,
    this.onRevealFolder,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final String initialFileId;
  final String? initialOpenerId;

  /// Optional 0-based Markdown line index to jump and scroll to on open
  /// (e.g. when jumping from cross-vault Tasks).
  final int? initialLineIndex;
  final Future<MobileShareResult> Function(
    VaultFileRecord record, {
    required bool isPrivate,
  })?
  onShareFile;
  final ValueChanged<String>? onRevealFolder;

  @override
  State<BlinkMobileFullscreenOpenerPage> createState() =>
      _BlinkMobileFullscreenOpenerPageState();
}

class _BlinkMobileFullscreenOpenerPageState
    extends State<BlinkMobileFullscreenOpenerPage> {
  late String _activeFileId = widget.initialFileId;
  String? _preferredOpenerId;
  int? _activeTargetLineIndex;
  int _activeJumpRequestVersion = 0;
  bool _isPopping = false;

  @override
  void initState() {
    super.initState();
    _preferredOpenerId = widget.initialOpenerId;
    if (widget.initialLineIndex != null) {
      _activeTargetLineIndex = widget.initialLineIndex! < 0
          ? 0
          : widget.initialLineIndex!;
      _activeJumpRequestVersion = 1;
    }
    final fileVault = widget.workspace.fileVault;
    if (fileVault != null && fileVault.isOpen) {
      unawaited(widget.workspace.sync.ensureFileVaultAttached(fileVault));
    }
  }

  @override
  void didUpdateWidget(covariant BlinkMobileFullscreenOpenerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialFileId != oldWidget.initialFileId) {
      _activeFileId = widget.initialFileId;
      _preferredOpenerId = widget.initialOpenerId;
      if (widget.initialLineIndex != null) {
        _activeTargetLineIndex = widget.initialLineIndex! < 0
            ? 0
            : widget.initialLineIndex!;
        _activeJumpRequestVersion += 1;
      } else {
        _activeTargetLineIndex = null;
        _activeJumpRequestVersion = 0;
      }
    } else if (widget.initialLineIndex != oldWidget.initialLineIndex &&
        widget.initialLineIndex != null) {
      _activeTargetLineIndex = widget.initialLineIndex! < 0
          ? 0
          : widget.initialLineIndex!;
      _activeJumpRequestVersion += 1;
    }
  }

  Future<void> _handleBack() async {
    if (_isPopping) {
      return;
    }
    _isPopping = true;
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    if (mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    } else {
      _isPopping = false;
    }
  }

  Future<void> _handleDownload(String fileId) async {
    await widget.workspace.sync.downloadFileContent(fileId);
    if (mounted) {
      await widget.workspace.fileWorkspace.refreshAll();
    }
  }

  Future<void> _handleEvictLocalCopy(VaultFileRecord record) async {
    final result = await widget.workspace.sync.evictLocalCopy(record.fileId);
    if (!mounted) {
      return;
    }
    if (result.evicted) {
      widget.workspace.fileWorkspace.showToast('已释放本机副本，需要时可随时重新下载。');
      await widget.workspace.fileWorkspace.refreshAll();
    } else if (result.errorMessage != null) {
      widget.workspace.showBanner(result.errorMessage!, isError: true);
    }
  }

  Future<void> _handleTrash(
    VaultFileRecord record, {
    required bool isPlaceholder,
  }) async {
    if (widget.workspace.sync.isFileDownloading(record.fileId)) {
      widget.workspace.showBanner('文件正在下载中，请等待下载完成后再移入回收站。', isError: true);
      return;
    }
    try {
      await widget.workspace.flushPendingDrafts();
    } catch (_) {}
    var deleted = false;
    if (isPlaceholder) {
      try {
        deleted = await widget.workspace.sync.deletePlaceholderFile(
          record.fileId,
        );
        if (deleted) {
          await widget.workspace.fileWorkspace.refreshAll();
          widget.workspace.fileWorkspace.showToast(
            '已删除：${FileTreeNode.formatDisplayName(pathBasename(record.osRelPath), isFile: true)}',
          );
        }
      } on BlinkException catch (error) {
        widget.workspace.showBanner('删除失败：${error.message}', isError: true);
      }
    } else {
      final item = await widget.workspace.fileWorkspace.moveToTrash(
        record.osRelPath,
      );
      deleted = item != null;
    }
    if (deleted && mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _openMoreSheet(
    BuildContext context, {
    required VaultFileRecord record,
    required bool isPrivate,
    required FileContentTransferState transferState,
    required List<FileOpener> availableOpeners,
    required String? activeOpenerId,
  }) async {
    final tokens = BlinkColorTokens.of(context);
    final canEvict = widget.workspace.sync.canEvictLocalCopy(record);
    final isReady = transferState.isDownloaded;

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
            key: const Key('mobile_opener_more_sheet'),
            padding: const EdgeInsets.fromLTRB(0, 8, 0, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 8),
                    decoration: BoxDecoration(
                      color: tokens.borderHairline,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
                if (isReady) ...<Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                    child: Text(
                      '打开方式',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ),
                    ),
                  ),
                  for (final opener in availableOpeners)
                    ListTile(
                      key: Key('mobile_opener_choice_${opener.id}'),
                      minVerticalPadding: 10,
                      leading: Icon(
                        opener.icon,
                        size: 20,
                        color: opener.id == activeOpenerId
                            ? tokens.accentPrimary
                            : tokens.textSecondary,
                      ),
                      title: Text(
                        opener.displayName,
                        style: BlinkTypography.controlLabel(tokens).copyWith(
                          color: opener.id == activeOpenerId
                              ? tokens.accentPrimary
                              : tokens.textPrimary,
                        ),
                      ),
                      trailing: opener.id == activeOpenerId
                          ? Icon(
                              Icons.check_rounded,
                              size: 18,
                              color: tokens.accentPrimary,
                            )
                          : null,
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        if (mounted) {
                          setState(() {
                            _preferredOpenerId = opener.id;
                          });
                        }
                      },
                    ),
                  ListTile(
                    key: const Key('mobile_opener_choice_system_default'),
                    minVerticalPadding: 10,
                    leading: Icon(
                      Icons.open_in_new_rounded,
                      size: 20,
                      color: tokens.textSecondary,
                    ),
                    title: Text(
                      '用系统默认程序打开',
                      style: BlinkTypography.controlLabel(tokens),
                    ),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      unawaited(
                        widget.workspace.fileWorkspace.openWithDefaultApp(
                          record.osRelPath,
                        ),
                      );
                    },
                  ),
                  Divider(height: 1, color: tokens.borderHairline),
                ],
                if (widget.onShareFile != null)
                  ListTile(
                    key: const Key('mobile_opener_action_share'),
                    enabled: isReady,
                    minVerticalPadding: 10,
                    leading: Icon(
                      Icons.ios_share_rounded,
                      size: 20,
                      color: isReady ? tokens.textSecondary : tokens.textMuted,
                    ),
                    title: Text(
                      '分享',
                      style: BlinkTypography.controlLabel(tokens).copyWith(
                        color: isReady ? tokens.textPrimary : tokens.textMuted,
                      ),
                    ),
                    subtitle: !isReady
                        ? Text(
                            '请先下载到本机后再分享',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.textMuted,
                            ),
                          )
                        : isPrivate
                        ? Text(
                            '私密文件仅交由你选中的本机应用处理',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.privacyPrivate,
                            ),
                          )
                        : null,
                    onTap: isReady
                        ? () {
                            Navigator.of(sheetContext).pop();
                            unawaited(
                              widget.onShareFile!(record, isPrivate: isPrivate),
                            );
                          }
                        : null,
                  ),
                if (canEvict)
                  ListTile(
                    key: const Key('mobile_opener_action_evict'),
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
                      unawaited(_handleEvictLocalCopy(record));
                    },
                  ),
                Divider(height: 1, color: tokens.borderHairline),
                ListTile(
                  key: const Key('mobile_opener_action_trash'),
                  enabled: !transferState.isDownloading,
                  minVerticalPadding: 10,
                  leading: Icon(
                    Icons.delete_outline_rounded,
                    size: 20,
                    color: transferState.isDownloading
                        ? tokens.textMuted
                        : tokens.statusErr,
                  ),
                  title: Text(
                    '移入回收站',
                    style: BlinkTypography.controlLabel(tokens).copyWith(
                      color: transferState.isDownloading
                          ? tokens.textMuted
                          : tokens.statusErr,
                    ),
                  ),
                  subtitle: transferState.isDownloading
                      ? Text(
                          '文件下载完成后可移入回收站',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        )
                      : null,
                  onTap: transferState.isDownloading
                      ? null
                      : () {
                          Navigator.of(sheetContext).pop();
                          unawaited(
                            _handleTrash(record, isPlaceholder: !isReady),
                          );
                        },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (!didPop) {
          unawaited(_handleBack());
        }
      },
      child: Scaffold(
        key: const Key('mobile_fullscreen_opener_page'),
        backgroundColor: tokens.canvas,
        body: SafeArea(
          top: true,
          bottom: true,
          child: ListenableBuilder(
            listenable: Listenable.merge(<Listenable>[
              widget.workspace,
              widget.workspace.fileWorkspace,
              widget.workspace.sync,
            ]),
            builder: (context, _) {
              final fileVault = widget.workspace.fileVault;
              final record = (fileVault != null && fileVault.isOpen)
                  ? fileVault.repository.getFile(_activeFileId)
                  : null;

              if (fileVault == null ||
                  !fileVault.isOpen ||
                  record == null ||
                  record.isDeleted) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _buildTopBar(
                      context,
                      tokens,
                      title: '文件',
                      isPrivate: false,
                      onMore: null,
                    ),
                    Expanded(
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(
                                Icons.insert_drive_file_outlined,
                                size: 38,
                                color: tokens.textMuted,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                '找不到该文件',
                                style: BlinkTypography.sectionHeading(tokens),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '该文件可能已被移动或移入回收站。',
                                textAlign: TextAlign.center,
                                style: BlinkTypography.body(
                                  tokens,
                                  color: tokens.textSecondary,
                                ),
                              ),
                              const SizedBox(height: 16),
                              FilledButton(
                                onPressed: () => unawaited(_handleBack()),
                                child: const Text('返回文件列表'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              }

              final baseName = pathBasename(record.relPath);
              final displayTitle = FileTreeNode.formatDisplayName(
                baseName,
                isFile: true,
              );
              final isPrivate = fileVault.privacy
                  .getPrivacy(record.fileId)
                  .isPrivate;
              final transferState = widget.workspace.sync.fileTransferState(
                record.fileId,
              );
              final availableOpeners = widget.workspace.openerRegistry
                  .openersFor(record);
              final resolvedOpener = transferState.isDownloaded
                  ? widget.workspace.openerRegistry.resolveOpener(
                      record,
                      preferredId: _preferredOpenerId,
                    )
                  : null;

              final Widget body;
              if (!transferState.isDownloaded) {
                body = _buildPlaceholderCard(
                  context,
                  tokens,
                  record: record,
                  baseName: baseName,
                  isPrivate: isPrivate,
                  transferState: transferState,
                );
              } else {
                final diskFile = fileVault.layout.fileOf(record.osRelPath);
                final siblings = widget.workspace.fileWorkspace.siblingFilesFor(
                  record,
                  kind: record.kind == VaultFileKind.image
                      ? VaultFileKind.image
                      : null,
                );
                final openerCtx = FileOpenerContext(
                  file: record,
                  diskFile: diskFile,
                  vault: fileVault,
                  isPrivate: isPrivate,
                  availableOpeners: availableOpeners,
                  activeOpenerId: resolvedOpener!.id,
                  shellLauncher: widget.workspace.shellLauncher,
                  siblingFiles: siblings,
                  onSwitchOpener: (nextId) {
                    if (mounted) {
                      setState(() {
                        _preferredOpenerId = nextId;
                      });
                    }
                  },
                  onOpenFile: (targetFileId) {
                    if (mounted) {
                      setState(() {
                        _activeFileId = targetFileId;
                        _preferredOpenerId = null;
                        _activeTargetLineIndex = null;
                        _activeJumpRequestVersion = 0;
                      });
                    }
                  },
                  onRevealInTree: (osRelPath) {
                    final folder = FileWorkspaceController.parentFolderOf(
                      osRelPath,
                    );
                    widget.onRevealFolder?.call(folder);
                    unawaited(_handleBack());
                  },
                  onRevealInSystemExplorer:
                      widget.workspace.fileWorkspace.revealInSystemExplorer,
                  onOpenWithDefaultApp:
                      widget.workspace.fileWorkspace.openWithDefaultApp,
                  onCopyPath: widget.workspace.fileWorkspace.copyPath,
                  onCopyImageFile: widget.workspace.fileWorkspace.copyImageFile,
                  onMoveToTrash: (osRelPath) async {
                    final item = await widget.workspace.fileWorkspace
                        .moveToTrash(osRelPath);
                    if (item != null &&
                        mounted &&
                        Navigator.of(this.context).canPop()) {
                      Navigator.of(this.context).pop();
                    }
                  },
                  onNotifyBanner: (msg, {bool isError = false}) =>
                      widget.workspace.showBanner(msg, isError: isError),
                  targetLineIndex: _activeTargetLineIndex,
                  jumpRequestVersion: _activeJumpRequestVersion,
                );
                if (resolvedOpener.id == FileOpenerIds.imageViewer &&
                    pathExtension(record.osRelPath).toLowerCase() != '.svg') {
                  body = _MobileFullscreenImageViewer(
                    key: ValueKey<String>('mobile_img_${record.fileId}'),
                    openerContext: openerCtx,
                  );
                } else {
                  body = resolvedOpener.buildView(context, openerCtx);
                }
              }

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _buildTopBar(
                    context,
                    tokens,
                    title: displayTitle,
                    isPrivate: isPrivate,
                    onMore: () => unawaited(
                      _openMoreSheet(
                        context,
                        record: record,
                        isPrivate: isPrivate,
                        transferState: transferState,
                        availableOpeners: availableOpeners,
                        activeOpenerId: resolvedOpener?.id,
                      ),
                    ),
                  ),
                  BlinkReadOnlyScopeBanner(
                    fileId: record.fileId,
                    scope: fileVault.rulesMatcher.scopeForPath(record.relPath),
                    compact: true,
                  ),
                  Expanded(child: body),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(
    BuildContext context,
    BlinkColorTokens tokens, {
    required String title,
    required bool isPrivate,
    required VoidCallback? onMore,
  }) {
    return Container(
      key: const Key('mobile_fullscreen_opener_header'),
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: Row(
        children: <Widget>[
          IconButton(
            key: const Key('mobile_opener_back_button'),
            tooltip: '返回',
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            onPressed: () => unawaited(_handleBack()),
            icon: Icon(
              Icons.arrow_back_rounded,
              size: 20,
              color: tokens.textPrimary,
            ),
          ),
          Expanded(
            child: Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    title,
                    key: const Key('mobile_opener_title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BlinkTypography.sectionHeading(tokens),
                  ),
                ),
                if (isPrivate) ...<Widget>[
                  const SizedBox(width: 6),
                  Icon(
                    Icons.lock_outline_rounded,
                    key: const Key('mobile_opener_private_badge'),
                    size: 15,
                    color: tokens.privacyPrivate,
                  ),
                ],
              ],
            ),
          ),
          if (onMore != null)
            IconButton(
              key: const Key('mobile_opener_more_button'),
              tooltip: '打开方式与更多操作',
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              onPressed: onMore,
              icon: Icon(
                Icons.more_horiz_rounded,
                size: 20,
                color: tokens.textSecondary,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPlaceholderCard(
    BuildContext context,
    BlinkColorTokens tokens, {
    required VaultFileRecord record,
    required String baseName,
    required bool isPrivate,
    required FileContentTransferState transferState,
  }) {
    final kindLabel = labelForVaultFileKind(record.kind, fileName: baseName);
    final isDownloading = transferState.isDownloading;
    final hasError = transferState.hasError;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Container(
            key: const Key('mobile_placeholder_card'),
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(
              color: tokens.sidebar,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: tokens.borderHairline, width: 1),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Center(
                  child: Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      color: tokens.canvas,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: tokens.borderHairline,
                        width: 1,
                      ),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      iconForVaultFileKind(record.kind, fileName: baseName),
                      size: 28,
                      color: tokens.accentPrimary,
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  baseName,
                  key: const Key('mobile_placeholder_name'),
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: BlinkTypography.sectionHeading(tokens),
                ),
                const SizedBox(height: 6),
                Wrap(
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 4,
                  children: <Widget>[
                    Text(
                      kindLabel,
                      key: const Key('mobile_placeholder_kind'),
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textSecondary,
                      ),
                    ),
                    Text(
                      '·',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ),
                    ),
                    Text(
                      formatByteSize(record.byteSize),
                      key: const Key('mobile_placeholder_size'),
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textSecondary,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                    if (isPrivate)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.privacySubtle,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '私密',
                          style: BlinkTypography.badge(
                            color: tokens.privacyPrivate,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Text(
                  '该大文件当前仅同步了名称与信息，尚未占用本机存储空间。点击下方按钮按需下载到本地后将自动打开。',
                  textAlign: TextAlign.center,
                  style: BlinkTypography.body(
                    tokens,
                    color: tokens.textSecondary,
                  ),
                ),
                if (isDownloading) ...<Widget>[
                  const SizedBox(height: 16),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      key: const Key('mobile_placeholder_progress'),
                      value: transferState.progress,
                      minHeight: 6,
                      backgroundColor: tokens.borderHairline,
                      color: tokens.accentPrimary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '正在下载本机副本…',
                    textAlign: TextAlign.center,
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.accentPrimary,
                    ),
                  ),
                ],
                if (hasError && !isDownloading) ...<Widget>[
                  const SizedBox(height: 14),
                  Container(
                    key: const Key('mobile_placeholder_error'),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: tokens.statusErrSubtle,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: tokens.statusErr, width: 1),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Icon(
                          Icons.error_outline_rounded,
                          size: 16,
                          color: tokens.statusErr,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            transferState.errorMessage!,
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.statusErr,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                SizedBox(
                  height: 44,
                  child: FilledButton.icon(
                    key: const Key('mobile_placeholder_download_button'),
                    onPressed: isDownloading
                        ? null
                        : () => unawaited(_handleDownload(record.fileId)),
                    icon: Icon(
                      hasError
                          ? Icons.refresh_rounded
                          : Icons.cloud_download_outlined,
                      size: 18,
                    ),
                    label: Text(
                      isDownloading
                          ? '下载中…'
                          : hasError
                          ? '重试'
                          : '下载',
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
}

/// Touch-first strictly read-only (`INV-01`) fullscreen image viewer for mobile
/// `< 600px` viewports, avoiding desktop toolbar overflow while preserving
/// zoom/pan, fit/actual toggle, view-only rotation, sibling navigation, and
/// honest decode error fallback (`INV-11`).
class _MobileFullscreenImageViewer extends StatefulWidget {
  const _MobileFullscreenImageViewer({required this.openerContext, super.key});

  final FileOpenerContext openerContext;

  @override
  State<_MobileFullscreenImageViewer> createState() =>
      _MobileFullscreenImageViewerState();
}

class _MobileFullscreenImageViewerState
    extends State<_MobileFullscreenImageViewer> {
  static const double _minScale = 0.25;
  static const double _maxScale = 8.0;
  static const int _maxInMemoryBytes = 64 * 1024 * 1024;

  final TransformationController _transformController =
      TransformationController();

  ImageProvider? _imageProvider;
  ImageStream? _imageStream;
  ImageStreamListener? _imageStreamListener;
  int _quarterTurns = 0;
  double _scale = 1.0;
  Size? _naturalSize;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _transformController.addListener(_onTransformChanged);
    _loadImage();
  }

  @override
  void didUpdateWidget(covariant _MobileFullscreenImageViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prev = oldWidget.openerContext.file;
    final next = widget.openerContext.file;
    if (prev.fileId != next.fileId ||
        prev.osRelPath != next.osRelPath ||
        prev.mtimeMs != next.mtimeMs ||
        prev.byteSize != next.byteSize) {
      _quarterTurns = 0;
      _scale = 1.0;
      _transformController.value = Matrix4.identity();
      _loadImage();
    }
  }

  @override
  void dispose() {
    _detachImageStream();
    _transformController.removeListener(_onTransformChanged);
    _transformController.dispose();
    super.dispose();
  }

  void _onTransformChanged() {
    final nextScale = _transformController.value.getMaxScaleOnAxis();
    if ((nextScale - _scale).abs() > 0.01 && mounted) {
      setState(() {
        _scale = nextScale;
      });
    }
  }

  void _detachImageStream() {
    if (_imageStream != null && _imageStreamListener != null) {
      _imageStream!.removeListener(_imageStreamListener!);
    }
    _imageStream = null;
    _imageStreamListener = null;
  }

  void _loadImage() {
    _detachImageStream();
    _imageProvider = null;
    _naturalSize = null;
    _loadError = null;

    final diskFile = widget.openerContext.diskFile;
    if (!diskFile.existsSync()) {
      _loadError = '本机找不到该图片文件，可能已被移动或删除。';
      return;
    }
    try {
      final length = diskFile.lengthSync();
      if (length == 0) {
        _loadError = '图片文件为空（0 字节），无法解码预览。';
        return;
      }
      _imageProvider = length <= _maxInMemoryBytes
          ? MemoryImage(diskFile.readAsBytesSync())
          : FileImage(diskFile);
    } catch (error) {
      _loadError = '读取图片失败：$error';
      return;
    }

    final stream = _imageProvider!.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (ImageInfo info, bool _) {
        if (mounted) {
          setState(() {
            _naturalSize = Size(
              info.image.width.toDouble(),
              info.image.height.toDouble(),
            );
            _loadError = null;
          });
        }
      },
      onError: (Object error, StackTrace? _) {
        if (mounted) {
          setState(() {
            _loadError = '无法解码该图片，文件可能已损坏或格式不受支持。';
          });
        }
      },
    );
    stream.addListener(listener);
    _imageStream = stream;
    _imageStreamListener = listener;
  }

  List<VaultFileRecord> get _siblings => widget.openerContext.siblingFiles
      .where((f) => f.kind == VaultFileKind.image && !f.isDeleted)
      .toList(growable: false);

  void _stepSibling(int delta) {
    final siblings = _siblings;
    if (siblings.length <= 1) {
      return;
    }
    final idx = siblings.indexWhere(
      (f) => f.fileId == widget.openerContext.file.fileId,
    );
    if (idx < 0) {
      return;
    }
    final nextIdx = (idx + delta + siblings.length) % siblings.length;
    widget.openerContext.onOpenFile(siblings[nextIdx].fileId);
  }

  void _resetZoom() {
    _transformController.value = Matrix4.identity();
    setState(() {
      _scale = 1.0;
    });
  }

  void _zoomBy(double factor) {
    final next = (_scale * factor).clamp(_minScale, _maxScale);
    _transformController.value = Matrix4.diagonal3Values(next, next, 1.0);
    setState(() {
      _scale = next;
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final file = widget.openerContext.file;
    final siblings = _siblings;
    final siblingIdx = siblings.indexWhere((f) => f.fileId == file.fileId);
    final canCycle = siblings.length > 1 && siblingIdx >= 0;
    final zoomPct = math.max(1, (_scale * 100).round());

    return ColoredBox(
      key: const Key('blink_image_viewer'),
      color: tokens.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Expanded(
            child: _loadError != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Container(
                        key: const Key('image_viewer_error_fallback'),
                        padding: const EdgeInsets.all(20),
                        decoration: BoxDecoration(
                          color: tokens.sidebar,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: tokens.borderHairline,
                            width: 1,
                          ),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(
                              Icons.broken_image_outlined,
                              size: 36,
                              color: tokens.statusWarn,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              _loadError!,
                              key: const Key('image_viewer_error_reason'),
                              textAlign: TextAlign.center,
                              style: BlinkTypography.body(
                                tokens,
                                color: tokens.textSecondary,
                              ),
                            ),
                            const SizedBox(height: 16),
                            FilledButton.icon(
                              key: const Key(
                                'image_viewer_open_external_button',
                              ),
                              onPressed: () => unawaited(
                                widget.openerContext.onOpenWithDefaultApp(
                                  file.osRelPath,
                                ),
                              ),
                              icon: const Icon(
                                Icons.open_in_new_rounded,
                                size: 16,
                              ),
                              label: const Text('用系统默认程序打开'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                : InteractiveViewer(
                    key: const Key('image_viewer_interactive'),
                    transformationController: _transformController,
                    minScale: _minScale,
                    maxScale: _maxScale,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: RotatedBox(
                          quarterTurns: _quarterTurns,
                          child: _imageProvider == null
                              ? const SizedBox.shrink()
                              : Image(
                                  image: _imageProvider!,
                                  fit: BoxFit.contain,
                                ),
                        ),
                      ),
                    ),
                  ),
          ),
          Container(
            key: const Key('image_viewer_toolbar'),
            height: 48,
            decoration: BoxDecoration(
              color: tokens.sidebar,
              border: Border(
                top: BorderSide(color: tokens.borderHairline, width: 1),
              ),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: <Widget>[
                  IconButton(
                    key: const Key('image_viewer_zoom_out_button'),
                    tooltip: '缩小',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    onPressed: _loadError == null ? () => _zoomBy(0.8) : null,
                    icon: Icon(
                      Icons.remove_rounded,
                      size: 18,
                      color: tokens.textSecondary,
                    ),
                  ),
                  TextButton(
                    key: const Key('image_viewer_zoom_label'),
                    onPressed: _loadError == null ? _resetZoom : null,
                    child: Text(
                      '$zoomPct%',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textPrimary,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                  ),
                  IconButton(
                    key: const Key('image_viewer_zoom_in_button'),
                    tooltip: '放大',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    onPressed: _loadError == null ? () => _zoomBy(1.25) : null,
                    icon: Icon(
                      Icons.add_rounded,
                      size: 18,
                      color: tokens.textSecondary,
                    ),
                  ),
                  IconButton(
                    key: const Key('image_viewer_rotate_button'),
                    tooltip: '旋转 90°（仅视图）',
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    onPressed: _loadError == null
                        ? () => setState(
                            () => _quarterTurns = (_quarterTurns + 1) % 4,
                          )
                        : null,
                    icon: Icon(
                      Icons.rotate_right_rounded,
                      size: 18,
                      color: tokens.textSecondary,
                    ),
                  ),
                  if (canCycle) ...<Widget>[
                    IconButton(
                      key: const Key('image_viewer_prev_button'),
                      tooltip: '上一张',
                      constraints: const BoxConstraints(
                        minWidth: 44,
                        minHeight: 44,
                      ),
                      onPressed: () => _stepSibling(-1),
                      icon: Icon(
                        Icons.chevron_left_rounded,
                        size: 20,
                        color: tokens.textSecondary,
                      ),
                    ),
                    Text(
                      '${siblingIdx + 1}/${siblings.length}',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                    IconButton(
                      key: const Key('image_viewer_next_button'),
                      tooltip: '下一张',
                      constraints: const BoxConstraints(
                        minWidth: 44,
                        minHeight: 44,
                      ),
                      onPressed: () => _stepSibling(1),
                      icon: Icon(
                        Icons.chevron_right_rounded,
                        size: 20,
                        color: tokens.textSecondary,
                      ),
                    ),
                  ],
                  if (_naturalSize != null) ...<Widget>[
                    const SizedBox(width: 8),
                    Text(
                      '${_naturalSize!.width.round()}×${_naturalSize!.height.round()} · ${formatByteSize(file.byteSize)}',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
