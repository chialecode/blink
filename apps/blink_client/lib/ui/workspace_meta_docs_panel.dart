import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/workspace_controller.dart';

/// Non-blocking read-only guard banner rendered above editors/viewers when a
/// file belongs to a Layer 2 directory configured with `readOnlyNotice: true`.
///
/// Reminds the user that the file may be script-generated or archived, without
/// ever locking editing or blocking IME composition (`INV-01`, issue #96).
class BlinkReadOnlyScopeBanner extends StatefulWidget {
  const BlinkReadOnlyScopeBanner({
    required this.fileId,
    required this.scope,
    this.compact = false,
    super.key,
  });

  final String fileId;
  final VaultFileScope scope;
  final bool compact;

  @override
  State<BlinkReadOnlyScopeBanner> createState() =>
      _BlinkReadOnlyScopeBannerState();
}

class _BlinkReadOnlyScopeBannerState extends State<BlinkReadOnlyScopeBanner> {
  final Set<String> _dismissedFileIds = <String>{};

  @override
  Widget build(BuildContext context) {
    if (!widget.scope.showReadOnlyNotice ||
        _dismissedFileIds.contains(widget.fileId)) {
      return const SizedBox.shrink();
    }
    final tokens = BlinkColorTokens.of(context);
    final folder = widget.scope.readOnlyRuleFolderPath;
    final customHint = widget.scope.readOnlyHint.trim();
    final message = customHint.isNotEmpty
        ? customHint
        : (folder != null && folder.isNotEmpty
              ? '只读防误改提示：此文件位于「$folder」（可能由外部脚本生成或已归档）。您仍可直接编辑，请修改前确认。'
              : '只读防误改提示：此文件位于受保护目录（可能由外部脚本生成）。您仍可直接编辑，请修改前确认。');

    return Semantics(
      container: true,
      label: message,
      child: Container(
        key: const Key('read_only_scope_banner'),
        width: double.infinity,
        padding: EdgeInsets.symmetric(
          horizontal: widget.compact ? 10 : 14,
          vertical: widget.compact ? 7 : 8,
        ),
        decoration: BoxDecoration(
          color: tokens.statusWarnSubtle,
          border: Border(
            bottom: BorderSide(color: tokens.borderHairline, width: 1),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Icon(Icons.shield_outlined, size: 16, color: tokens.statusWarn),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                key: const Key('read_only_scope_banner_text'),
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.statusWarn,
                ),
              ),
            ),
            const SizedBox(width: 6),
            TextButton(
              key: const Key('read_only_scope_banner_dismiss'),
              style: TextButton.styleFrom(
                foregroundColor: tokens.statusWarn,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                minimumSize: const Size(0, 28),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () {
                setState(() => _dismissedFileIds.add(widget.fileId));
              },
              child: Text(
                '本次隐藏',
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.statusWarn,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Lightweight bottom footer entry in the File Mode sidebar providing quick
/// access to Layer 2 workspace meta docs / AI rule files (including
/// BLINK-generated `AGENTS.md`) without cluttering Notes mode or Tasks.
class BlinkWorkspaceMetaDocsBar extends StatelessWidget {
  const BlinkWorkspaceMetaDocsBar({
    required this.workspace,
    this.onFileOpened,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final VoidCallback? onFileOpened;

  Future<void> _openMetaDocsDialog(BuildContext context) async {
    final tokens = BlinkColorTokens.of(context);
    final fileWorkspace = workspace.fileWorkspace;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return ListenableBuilder(
          listenable: fileWorkspace,
          builder: (context, _) {
            final metaDocs = fileWorkspace.workspaceMetaDocs;
            final enabledRules = fileWorkspace.vaultRules.metaDocRules
                .where((r) => r.enabled)
                .toList(growable: false);

            return AlertDialog(
              key: const Key('workspace_meta_docs_dialog'),
              backgroundColor: tokens.canvas,
              surfaceTintColor: Colors.transparent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: tokens.borderHairline, width: 1),
              ),
              title: Row(
                children: <Widget>[
                  Icon(
                    Icons.rule_folder_outlined,
                    size: 18,
                    color: tokens.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '工作区元文档 / AI 规则',
                      style: BlinkTypography.sectionHeading(tokens),
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: 440,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text(
                      '这些文件留在磁盘原位供外部 AI 读取，不进入“笔记”视图和“待办”汇总，默认不参与常规搜索与双链短名竞争。',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (metaDocs.isEmpty)
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: tokens.sidebar,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: tokens.borderHairline,
                            width: 1,
                          ),
                        ),
                        child: Text(
                          enabledRules.isEmpty
                              ? '尚未启用任何工作区元文档规则，可在「设置 → 文件与文件夹」中添加。'
                              : '当前工作区未发现匹配的元文档（已启用：${enabledRules.map((r) => r.pattern).join('、')}）。可在设置中生成 AGENTS.md 或添加规则目录。',
                          key: const Key('workspace_meta_docs_empty_text'),
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        ),
                      )
                    else
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 280),
                        child: SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              for (
                                var i = 0;
                                i < metaDocs.length;
                                i++
                              ) ...<Widget>[
                                if (i > 0)
                                  Divider(
                                    height: 1,
                                    color: tokens.borderHairline,
                                  ),
                                ListTile(
                                  key: Key(
                                    'meta_doc_item_${metaDocs[i].relPath}',
                                  ),
                                  dense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  leading: Icon(
                                    Icons.description_outlined,
                                    size: 17,
                                    color: tokens.accentPrimary,
                                  ),
                                  title: Text(
                                    metaDocs[i].relPath,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: BlinkTypography.controlLabel(tokens),
                                  ),
                                  trailing: Text(
                                    '打开',
                                    style: BlinkTypography.metaLabel(
                                      tokens,
                                      color: tokens.accentPrimary,
                                    ),
                                  ),
                                  onTap: () {
                                    Navigator.of(dialogContext).pop();
                                    fileWorkspace.openFile(
                                      metaDocs[i].fileId,
                                      activate: true,
                                      revealInTree: true,
                                    );
                                    workspace.setDestination(
                                      BlinkNavDestination.explorer,
                                    );
                                    onFileOpened?.call();
                                  },
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              actions: <Widget>[
                TextButton(
                  key: const Key('workspace_meta_docs_manage_rules_button'),
                  onPressed: () {
                    Navigator.of(dialogContext).pop();
                    workspace.selectSettingsCategory(
                      SettingsCategory.filesAndFolders,
                    );
                    workspace.setDestination(BlinkNavDestination.settings);
                    onFileOpened?.call();
                  },
                  child: const Text('管理规则'),
                ),
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('关闭'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final fileWorkspace = workspace.fileWorkspace;

    return ListenableBuilder(
      listenable: fileWorkspace,
      builder: (context, _) {
        if (!fileWorkspace.hasOpenVault) {
          return const SizedBox.shrink();
        }
        final count = fileWorkspace.workspaceMetaDocs.length;
        return Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: tokens.borderHairline, width: 1),
            ),
          ),
          child: InkWell(
            key: const Key('explorer_meta_docs_entry'),
            onTap: () => _openMetaDocsDialog(context),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: <Widget>[
                  Icon(
                    Icons.rule_folder_outlined,
                    size: 15,
                    color: tokens.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '工作区元文档',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textSecondary,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: count > 0 ? tokens.accentSubtle : tokens.canvas,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: tokens.borderHairline,
                        width: 1,
                      ),
                    ),
                    child: Text(
                      '$count',
                      key: const Key('explorer_meta_docs_count'),
                      style: BlinkTypography.badge(
                        color: count > 0
                            ? tokens.accentPrimary
                            : tokens.textMuted,
                      ),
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
}
