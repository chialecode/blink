import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/external_changes_controller.dart';

/// Shared line-level text diff viewer used by:
/// - External changes review panel (`external_changes_panel.dart`)
/// - Per-file version history panel (`file_history_panel.dart`)
/// - Open-file external modification compare dialog (`BlinkExternalModifyCompareDialog`)
class BlinkLineDiffView extends StatelessWidget {
  const BlinkLineDiffView({
    required this.diff,
    this.emptyMessage = '两个版本内容完全一致，没有文本差异。',
    super.key,
  });

  final TextLineDiffResult diff;
  final String emptyMessage;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    if (!diff.hasChanges) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            emptyMessage,
            style: BlinkTypography.body(tokens, color: tokens.textMuted),
          ),
        ),
      );
    }

    final mono = BlinkTypography.codeBlock(tokens).copyWith(fontSize: 12.5);
    final lineNumStyle = BlinkTypography.metaLabel(
      tokens,
      color: tokens.textMuted,
    ).copyWith(fontFeatures: BlinkTypography.tabularFigures, fontSize: 11.5);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (diff.truncated)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: tokens.statusWarnSubtle,
              border: Border(
                bottom: BorderSide(color: tokens.borderHairline, width: 1),
              ),
            ),
            child: Text(
              '文件差异较大，已截断部分行以保持流畅预览（共 +${diff.addedCount} / -${diff.removedCount} 行）。',
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.statusWarn,
              ),
            ),
          ),
        Expanded(
          child: ListView.builder(
            key: const Key('blink_line_diff_list'),
            padding: const EdgeInsets.symmetric(vertical: 6),
            itemCount: diff.lines.length,
            itemBuilder: (context, index) {
              final line = diff.lines[index];
              final Color? bgColor;
              final Color markerColor;
              final String marker;
              switch (line.kind) {
                case TextDiffLineKind.added:
                  bgColor = tokens.statusOkSubtle;
                  markerColor = tokens.statusOk;
                  marker = '+';
                case TextDiffLineKind.removed:
                  bgColor = tokens.statusErrSubtle;
                  markerColor = tokens.statusErr;
                  marker = '-';
                case TextDiffLineKind.context:
                  bgColor = null;
                  markerColor = tokens.textMuted;
                  marker = ' ';
              }
              return Container(
                color: bgColor,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 2,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: 34,
                      child: Text(
                        line.oldLineNumber?.toString() ?? '',
                        textAlign: TextAlign.right,
                        style: lineNumStyle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 34,
                      child: Text(
                        line.newLineNumber?.toString() ?? '',
                        textAlign: TextAlign.right,
                        style: lineNumStyle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 14,
                      child: Text(
                        marker,
                        style: mono.copyWith(
                          color: markerColor,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Expanded(
                      child: SelectableText(
                        line.text,
                        style: mono.copyWith(color: tokens.textPrimary),
                      ),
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

/// Quiet bottom lightweight notice shown inside the Markdown editor when a clean
/// file was silently reloaded after an external modification (`docs/ui.md` §4.5).
class BlinkExternalReloadNoticeBar extends StatelessWidget {
  const BlinkExternalReloadNoticeBar({
    required this.message,
    required this.onDismiss,
    super.key,
  });

  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Container(
      key: const Key('editor_external_reload_notice'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      decoration: BoxDecoration(
        color: tokens.sidebar,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.sync_rounded, size: 14, color: tokens.accentPrimary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              message,
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.textSecondary,
              ),
            ),
          ),
          IconButton(
            key: const Key('editor_external_reload_dismiss'),
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            tooltip: '关闭提示',
            onPressed: onDismiss,
            icon: Icon(
              Icons.close_rounded,
              size: 14,
              color: tokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}

/// Amber top banner shown inside the Markdown editor when the open file has
/// unsaved edits and was simultaneously modified on disk by an external tool
/// (`docs/design/file-vault.md` §6, `docs/ui.md` §4.5).
///
/// Offers three lossless choices:
/// - `对比`: line-level diff dialog comparing local unsaved text vs disk text
/// - `保留我的版本`: saves external disk version to a sibling conflict copy
///   and preserves local edits in the original file
/// - `采用外部版本`: records current unsaved local edits into version history
///   and loads the external disk version
class BlinkExternalModifyBanner extends StatelessWidget {
  const BlinkExternalModifyBanner({
    required this.isBusy,
    required this.onCompare,
    required this.onKeepMine,
    required this.onAdoptExternal,
    super.key,
  });

  final bool isBusy;
  final VoidCallback onCompare;
  final VoidCallback onKeepMine;
  final VoidCallback onAdoptExternal;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Container(
      key: const Key('external_modify_conflict_banner'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: tokens.statusWarnSubtle,
        border: Border(
          bottom: BorderSide(
            color: tokens.statusWarn.withValues(alpha: 0.45),
            width: 1,
          ),
        ),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: <Widget>[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.warning_amber_rounded,
                size: 16,
                color: tokens.statusWarn,
              ),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  '该文件已被外部修改，当前有未保存编辑',
                  style: BlinkTypography.controlLabel(tokens)
                      .copyWith(fontSize: 13, color: tokens.statusWarn),
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: <Widget>[
              OutlinedButton(
                key: const Key('external_modify_compare_button'),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                ),
                onPressed: isBusy ? null : onCompare,
                child: const Text('对比'),
              ),
              FilledButton(
                key: const Key('external_modify_keep_mine_button'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                ),
                onPressed: isBusy ? null : onKeepMine,
                child: const Text('保留我的版本'),
              ),
              OutlinedButton(
                key: const Key('external_modify_adopt_external_button'),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                ),
                onPressed: isBusy ? null : onAdoptExternal,
                child: const Text('采用外部版本'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Line-level comparison dialog launched from [BlinkExternalModifyBanner]'s
/// `对比` button.
class BlinkExternalModifyCompareDialog extends StatelessWidget {
  const BlinkExternalModifyCompareDialog({
    required this.filePath,
    required this.localUnsavedText,
    required this.externalDiskText,
    super.key,
  });

  final String filePath;
  final String localUnsavedText;
  final String externalDiskText;

  static Future<String?> show({
    required BuildContext context,
    required String filePath,
    required String localUnsavedText,
    required String externalDiskText,
  }) {
    return showDialog<String>(
      context: context,
      barrierDismissible: true,
      builder: (_) => BlinkExternalModifyCompareDialog(
        filePath: filePath,
        localUnsavedText: localUnsavedText,
        externalDiskText: externalDiskText,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final diff = computeLineDiff(localUnsavedText, externalDiskText);
    final viewport = MediaQuery.sizeOf(context);
    final maxWidth = viewport.width >= 820 ? 780.0 : viewport.width - 24;
    final maxHeight = viewport.height * 0.82;

    return Dialog(
      key: const Key('external_modify_compare_dialog'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      child: SizedBox(
        width: maxWidth,
        height: maxHeight,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 12, 12),
              child: Row(
                children: <Widget>[
                  Icon(
                    Icons.compare_arrows_rounded,
                    size: 19,
                    color: tokens.statusWarn,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '对比我的版本与外部版本',
                          style: BlinkTypography.sectionHeading(tokens),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '$filePath · 绿色 (+) 为外部版本新增，红色 (-) 为本地编辑内容（+${diff.addedCount} / -${diff.removedCount}）',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: BlinkTypography.metaLabel(tokens),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: tokens.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: tokens.borderHairline),
            Expanded(
              child: BlinkLineDiffView(
                diff: diff,
                emptyMessage: '当前未保存内容与磁盘外部版本一致。',
              ),
            ),
            Divider(height: 1, color: tokens.borderHairline),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('暂不处理'),
                  ),
                  OutlinedButton(
                    key: const Key('external_modify_dialog_adopt_external'),
                    onPressed: () =>
                        Navigator.of(context).pop('adopt_external'),
                    child: const Text('采用外部版本'),
                  ),
                  FilledButton(
                    key: const Key('external_modify_dialog_keep_mine'),
                    onPressed: () => Navigator.of(context).pop('keep_mine'),
                    child: const Text('保留我的版本'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
