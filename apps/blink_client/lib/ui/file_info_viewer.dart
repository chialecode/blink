import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';

/// Shared icon resolver for any [VaultFileKind] across the explorer tree,
/// generalized multi-tab bar, media grid, and file info views.
IconData iconForVaultFileKind(VaultFileKind kind, {String? fileName}) {
  switch (kind) {
    case VaultFileKind.markdown:
      return Icons.description_outlined;
    case VaultFileKind.text:
      return Icons.text_snippet_outlined;
    case VaultFileKind.image:
      return Icons.image_outlined;
    case VaultFileKind.video:
      return Icons.movie_outlined;
    case VaultFileKind.audio:
      return Icons.audiotrack_rounded;
    case VaultFileKind.ebook:
      final lower = (fileName ?? '').toLowerCase();
      if (lower.endsWith('.pdf')) {
        return Icons.picture_as_pdf_outlined;
      }
      return Icons.menu_book_outlined;
    case VaultFileKind.other:
      final lower = (fileName ?? '').toLowerCase();
      if (lower.endsWith('.zip') ||
          lower.endsWith('.7z') ||
          lower.endsWith('.tar') ||
          lower.endsWith('.gz')) {
        return Icons.folder_zip_outlined;
      }
      return Icons.insert_drive_file_outlined;
  }
}

/// Human-readable Chinese file type description.
String labelForVaultFileKind(VaultFileKind kind, {String? fileName}) {
  final ext = fileName == null ? '' : pathExtension(fileName).toUpperCase();
  final cleanExt = ext.startsWith('.') ? ext.substring(1) : ext;
  switch (kind) {
    case VaultFileKind.markdown:
      return 'Markdown 笔记';
    case VaultFileKind.text:
      return cleanExt.isEmpty ? '纯文本文件' : '纯文本 ($cleanExt)';
    case VaultFileKind.image:
      return cleanExt.isEmpty ? '图片' : '图片 ($cleanExt)';
    case VaultFileKind.video:
      return cleanExt.isEmpty ? '视频' : '视频 ($cleanExt)';
    case VaultFileKind.audio:
      return cleanExt.isEmpty ? '音频' : '音频 ($cleanExt)';
    case VaultFileKind.ebook:
      if (cleanExt == 'PDF') {
        return 'PDF 文档';
      }
      if (cleanExt == 'EPUB') {
        return 'EPUB 电子书';
      }
      return cleanExt.isEmpty ? '电子书' : '$cleanExt 电子书';
    case VaultFileKind.other:
      return cleanExt.isEmpty ? '文件' : '$cleanExt 文件';
  }
}

/// Shared `打开方式 ▾` button used across the 40px bottom toolbars of built-in
/// file viewers and editors (`docs/design/file-vault.md` §11).
class BlinkOpenerSwitchButton extends StatelessWidget {
  const BlinkOpenerSwitchButton({required this.openerContext, super.key});

  final FileOpenerContext openerContext;

  static const String _externalDefaultValue = '__open_with_os_default__';

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final activeOpener = openerContext.availableOpeners
        .where((o) => o.id == openerContext.activeOpenerId)
        .firstOrNull;
    final activeLabel = activeOpener?.displayName ?? '打开方式';

    return PopupMenuButton<String>(
      key: const Key('file_opener_switch_menu'),
      tooltip: '切换打开方式',
      padding: EdgeInsets.zero,
      color: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      onSelected: (value) {
        if (value == _externalDefaultValue) {
          unawaited(
            openerContext.onOpenWithDefaultApp(openerContext.file.osRelPath),
          );
        } else {
          openerContext.onSwitchOpener(value);
        }
      },
      itemBuilder: (_) => <PopupMenuEntry<String>>[
        for (final opener in openerContext.availableOpeners)
          PopupMenuItem<String>(
            key: Key('file_opener_choice_${opener.id}'),
            value: opener.id,
            child: Row(
              children: <Widget>[
                Icon(
                  opener.icon,
                  size: 16,
                  color: opener.id == openerContext.activeOpenerId
                      ? tokens.accentPrimary
                      : tokens.textSecondary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    opener.displayName,
                    style: BlinkTypography.controlLabel(tokens).copyWith(
                      color: opener.id == openerContext.activeOpenerId
                          ? tokens.accentPrimary
                          : tokens.textPrimary,
                    ),
                  ),
                ),
                if (opener.id == openerContext.activeOpenerId) ...<Widget>[
                  const SizedBox(width: 8),
                  Icon(
                    Icons.check_rounded,
                    size: 15,
                    color: tokens.accentPrimary,
                  ),
                ],
              ],
            ),
          ),
        const PopupMenuDivider(),
        PopupMenuItem<String>(
          key: const Key('file_opener_choice_system_default'),
          value: _externalDefaultValue,
          child: Row(
            children: <Widget>[
              Icon(
                Icons.open_in_new_rounded,
                size: 16,
                color: tokens.textSecondary,
              ),
              const SizedBox(width: 8),
              const Text('用系统默认程序打开'),
            ],
          ),
        ),
      ],
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: tokens.sidebar,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: tokens.borderHairline, width: 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              activeLabel,
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(width: 2),
            Icon(
              Icons.arrow_drop_down_rounded,
              size: 16,
              color: tokens.textSecondary,
            ),
          ],
        ),
      ),
    );
  }
}

/// Strictly read-only (`INV-01`) fallback file info & OS default app opener
/// (`docs/ui.md` §4.5, `docs/design/file-vault.md` §11).
class BlinkFileInfoViewer extends StatelessWidget {
  const BlinkFileInfoViewer({required this.openerContext, super.key});

  final FileOpenerContext openerContext;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final file = openerContext.file;
    final baseName = pathBasename(file.relPath);
    final slash = file.relPath.lastIndexOf('/');
    final folderDisplay = slash < 0
        ? '数据文件夹根目录'
        : file.relPath.substring(0, slash);
    final exists = openerContext.diskFile.existsSync();
    final kindLabel = labelForVaultFileKind(file.kind, fileName: baseName);

    return ColoredBox(
      key: const Key('blink_file_info_viewer'),
      color: tokens.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(28),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 540),
                  child: Container(
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: tokens.sidebar,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: tokens.borderHairline,
                        width: 1,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: <Widget>[
                            Container(
                              width: 48,
                              height: 48,
                              decoration: BoxDecoration(
                                color: tokens.canvas,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: tokens.borderHairline,
                                  width: 1,
                                ),
                              ),
                              alignment: Alignment.center,
                              child: Icon(
                                iconForVaultFileKind(
                                  file.kind,
                                  fileName: baseName,
                                ),
                                size: 26,
                                color: tokens.accentPrimary,
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    baseName,
                                    key: const Key('file_info_name'),
                                    style: BlinkTypography.heroHeading(tokens),
                                  ),
                                  const SizedBox(height: 4),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    children: <Widget>[
                                      Text(
                                        kindLabel,
                                        key: const Key('file_info_kind'),
                                        style: BlinkTypography.metaLabel(
                                          tokens,
                                          color: tokens.textSecondary,
                                        ),
                                      ),
                                      if (openerContext.isPrivate)
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 1,
                                          ),
                                          decoration: BoxDecoration(
                                            color: tokens.privacySubtle,
                                            borderRadius: BorderRadius.circular(
                                              999,
                                            ),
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
                                ],
                              ),
                            ),
                          ],
                        ),
                        if (!exists) ...<Widget>[
                          const SizedBox(height: 16),
                          Container(
                            key: const Key('file_info_missing_notice'),
                            width: double.infinity,
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: tokens.statusErrSubtle,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: tokens.statusErr),
                            ),
                            child: Text(
                              '磁盘上找不到该文件，可能已被外部移动或删除。',
                              style: BlinkTypography.metaLabel(
                                tokens,
                                color: tokens.statusErr,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 18),
                        Divider(height: 1, color: tokens.borderHairline),
                        const SizedBox(height: 14),
                        _MetaRow(
                          label: '文件大小',
                          value: formatByteSize(file.byteSize),
                          valueKey: const Key('file_info_size'),
                          tabular: true,
                        ),
                        _MetaRow(
                          label: '修改时间',
                          value: _formatTimestampMs(file.mtimeMs),
                          valueKey: const Key('file_info_mtime'),
                          tabular: true,
                        ),
                        _MetaRow(
                          label: '创建时间',
                          value: _formatIsoTimestamp(file.createdAt),
                          valueKey: const Key('file_info_created'),
                          tabular: true,
                        ),
                        _MetaRow(
                          label: '所在位置',
                          value: folderDisplay,
                          valueKey: const Key('file_info_location'),
                        ),
                        _MetaRow(
                          label: '相对路径',
                          value: file.relPath,
                          valueKey: const Key('file_info_rel_path'),
                          mono: true,
                        ),
                        const SizedBox(height: 20),
                        Wrap(
                          spacing: 10,
                          runSpacing: 10,
                          children: <Widget>[
                            FilledButton.icon(
                              key: const Key('file_info_open_default_button'),
                              onPressed: exists
                                  ? () => unawaited(
                                      openerContext.onOpenWithDefaultApp(
                                        file.osRelPath,
                                      ),
                                    )
                                  : null,
                              icon: const Icon(
                                Icons.open_in_new_rounded,
                                size: 17,
                              ),
                              label: const Text('用系统默认程序打开'),
                            ),
                            OutlinedButton.icon(
                              key: const Key('file_info_reveal_system_button'),
                              onPressed: () => unawaited(
                                openerContext.onRevealInSystemExplorer(
                                  file.osRelPath,
                                ),
                              ),
                              icon: const Icon(
                                Icons.folder_open_outlined,
                                size: 17,
                              ),
                              label: const Text('在系统资源管理器中显示'),
                            ),
                            OutlinedButton.icon(
                              key: const Key('file_info_copy_path_button'),
                              onPressed: () => unawaited(
                                openerContext.onCopyPath(file.osRelPath),
                              ),
                              icon: const Icon(Icons.copy_rounded, size: 16),
                              label: const Text('复制路径'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          _buildBottomToolbar(context, tokens, file),
        ],
      ),
    );
  }

  Widget _buildBottomToolbar(
    BuildContext context,
    BlinkColorTokens tokens,
    VaultFileRecord file,
  ) {
    return Container(
      key: const Key('file_info_toolbar'),
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.visibility_outlined, size: 15, color: tokens.textMuted),
          const SizedBox(width: 6),
          Text(
            '只读信息 · ${formatByteSize(file.byteSize)}',
            style: BlinkTypography.metaLabel(
              tokens,
              color: tokens.textMuted,
            ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
          ),
          const Spacer(),
          BlinkOpenerSwitchButton(openerContext: openerContext),
          const SizedBox(width: 4),
          PopupMenuButton<String>(
            key: const Key('file_info_more_button'),
            tooltip: '更多操作',
            padding: EdgeInsets.zero,
            style: IconButton.styleFrom(
              minimumSize: const Size(30, 30),
              fixedSize: const Size(30, 30),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            color: tokens.canvas,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(color: tokens.borderHairline, width: 1),
            ),
            icon: Icon(
              Icons.more_horiz_rounded,
              size: 17,
              color: tokens.textSecondary,
            ),
            onSelected: (action) {
              switch (action) {
                case 'reveal_tree':
                  openerContext.onRevealInTree(file.osRelPath);
                case 'reveal_os':
                  unawaited(
                    openerContext.onRevealInSystemExplorer(file.osRelPath),
                  );
                case 'open_os':
                  unawaited(openerContext.onOpenWithDefaultApp(file.osRelPath));
                case 'copy_path':
                  unawaited(openerContext.onCopyPath(file.osRelPath));
                case 'history':
                  openerContext.onOpenHistory?.call(file);
                case 'trash':
                  unawaited(openerContext.onMoveToTrash(file.osRelPath));
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              const PopupMenuItem<String>(
                value: 'reveal_tree',
                child: Text('在文件树中显示'),
              ),
              const PopupMenuItem<String>(
                value: 'reveal_os',
                child: Text('在系统资源管理器中显示'),
              ),
              const PopupMenuItem<String>(
                value: 'open_os',
                child: Text('用系统默认程序打开'),
              ),
              const PopupMenuItem<String>(
                value: 'copy_path',
                child: Text('复制路径'),
              ),
              if (openerContext.onOpenHistory != null)
                const PopupMenuItem<String>(
                  value: 'history',
                  child: Text('历史版本'),
                ),
              const PopupMenuDivider(),
              PopupMenuItem<String>(
                value: 'trash',
                child: Text(
                  '移入回收站',
                  style: BlinkTypography.body(tokens, color: tokens.statusErr),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static String _formatTimestampMs(int mtimeMs) {
    if (mtimeMs <= 0) {
      return '未知';
    }
    return _formatLocalDateTime(
      DateTime.fromMillisecondsSinceEpoch(mtimeMs).toLocal(),
    );
  }

  static String _formatIsoTimestamp(String raw) {
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) {
      return raw.isEmpty ? '未知' : raw;
    }
    return _formatLocalDateTime(parsed.toLocal());
  }

  static String _formatLocalDateTime(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }
}

class _MetaRow extends StatelessWidget {
  const _MetaRow({
    required this.label,
    required this.value,
    this.valueKey,
    this.mono = false,
    this.tabular = false,
  });

  final String label;
  final String value;
  final Key? valueKey;
  final bool mono;
  final bool tabular;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 84,
            child: Text(
              label,
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              key: valueKey,
              style: mono
                  ? BlinkTypography.monoValue(tokens)
                  : BlinkTypography.metaValue(tokens, tabular: tabular),
            ),
          ),
        ],
      ),
    );
  }
}
