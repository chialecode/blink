import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/mobile_fullscreen_opener_page.dart';

/// Grouped configuration panel inside `设置 → 文件与文件夹` managing the
/// declarative in-vault rules file `<BLINK_VAULT_DIR>/.blink-rules.json`:
///
/// - Layer 1 complete ignore rules (path prefix, glob, extension)
/// - Single-file sync size protection threshold (`INV-11`)
/// - Layer 2 workspace meta docs / AI rules + quick-open entry
/// - Layer 2 per-directory scopes (exclude tasks, exclude default search &
///   wikilinks, optional non-blocking read-only warning banner)
class BlinkVaultRulesSettingsSection extends StatefulWidget {
  const BlinkVaultRulesSettingsSection({required this.workspace, super.key});

  final BlinkWorkspaceController workspace;

  @override
  State<BlinkVaultRulesSettingsSection> createState() =>
      _BlinkVaultRulesSettingsSectionState();
}

class _BlinkVaultRulesSettingsSectionState
    extends State<BlinkVaultRulesSettingsSection> {
  static const List<int> _syncLimitPresetMb = <int>[25, 50, 100, 250, 500, 0];

  final TextEditingController _limitMbController = TextEditingController();
  bool _saving = false;
  int? _lastSyncedLimitBytes;

  @override
  void initState() {
    super.initState();
    _syncLimitFieldFromVault();
  }

  @override
  void dispose() {
    _limitMbController.dispose();
    super.dispose();
  }

  void _syncLimitFieldFromVault() {
    final limitBytes =
        widget.workspace.fileWorkspace.vaultRules.syncMaxFileSizeBytes;
    if (_lastSyncedLimitBytes == limitBytes) {
      return;
    }
    _lastSyncedLimitBytes = limitBytes;
    if (limitBytes <= 0) {
      _limitMbController.text = '0';
    } else {
      final mb = limitBytes / (1024 * 1024);
      _limitMbController.text = mb == mb.roundToDouble()
          ? mb.round().toString()
          : mb.toStringAsFixed(1);
    }
  }

  Future<bool> _confirmOverwriteCorruptRulesFile(String loadError) async {
    final tokens = BlinkColorTokens.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('vault_rules_overwrite_confirm_dialog'),
        backgroundColor: tokens.canvas,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: tokens.borderHairline, width: 1),
        ),
        title: Text(
          '确认覆盖异常的规则文件？',
          style: BlinkTypography.sectionHeading(tokens),
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Text(
            '当前磁盘上的 ${FileVaultLayout.rulesFileName} 读取异常（$loadError），系统已暂时保留原文件并回退默认规则。\n\n'
            '继续保存将用当前设置页中的规则覆盖磁盘原文件，原损坏内容或高版本规则无法自动保留；如暂不想覆盖，请点击“取消”。',
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('vault_rules_overwrite_cancel_button'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('vault_rules_overwrite_confirm_button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认覆盖保存'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _saveRules(VaultRulesConfig next) async {
    if (_saving) {
      return;
    }
    final loadError = widget.workspace.fileWorkspace.vaultRulesLoadError;
    if (loadError != null) {
      final confirmed = await _confirmOverwriteCorruptRulesFile(loadError);
      if (!confirmed || !mounted) {
        return;
      }
    }
    setState(() => _saving = true);
    try {
      await widget.workspace.fileWorkspace.saveVaultRules(next);
      widget.workspace.sync.refreshOversizedSkippedFiles();
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  Future<void> _applySyncLimitBytes(int bytes) async {
    final current = widget.workspace.fileWorkspace.vaultRules;
    if (current.syncMaxFileSizeBytes == bytes) {
      return;
    }
    await _saveRules(current.copyWith(syncMaxFileSizeBytes: bytes));
  }

  Future<void> _applyCustomLimitMb() async {
    final raw = _limitMbController.text.trim();
    final parsed = double.tryParse(raw);
    if (parsed == null || parsed.isNaN || parsed.isInfinite || parsed < 0) {
      widget.workspace.showBanner('请输入有效的非负 MB 数值（填 0 表示不限制）。', isError: true);
      return;
    }
    final bytes = parsed == 0 ? 0 : (parsed * 1024 * 1024).round();
    await _applySyncLimitBytes(bytes);
  }

  Future<void> _openIgnoreRuleDialog({VaultIgnoreRule? existing}) async {
    final result = await showDialog<VaultIgnoreRule>(
      context: context,
      builder: (_) => _IgnoreRuleEditorDialog(existing: existing),
    );
    if (result == null) {
      return;
    }
    final current = widget.workspace.fileWorkspace.vaultRules;
    final nextList = List<VaultIgnoreRule>.of(current.ignoreRules);
    final idx = nextList.indexWhere((r) => r.id == result.id);
    if (idx >= 0) {
      nextList[idx] = result;
    } else {
      nextList.add(result);
    }
    await _saveRules(current.copyWith(ignoreRules: nextList));
  }

  Future<void> _openMetaDocRuleDialog({WorkspaceMetaDocRule? existing}) async {
    final result = await showDialog<WorkspaceMetaDocRule>(
      context: context,
      builder: (_) => _MetaDocRuleEditorDialog(existing: existing),
    );
    if (result == null) {
      return;
    }
    final current = widget.workspace.fileWorkspace.vaultRules;
    final nextList = List<WorkspaceMetaDocRule>.of(current.metaDocRules);
    final idx = nextList.indexWhere((r) => r.id == result.id);
    if (idx >= 0) {
      nextList[idx] = result;
    } else {
      nextList.add(result);
    }
    await _saveRules(current.copyWith(metaDocRules: nextList));
  }

  Future<void> _openDirectoryScopeDialog({
    VaultDirectoryScopeRule? existing,
  }) async {
    final existingFolders = widget.workspace.fileWorkspace.explorer
        .listAllFolders()
        .take(12)
        .toList(growable: false);
    final result = await showDialog<VaultDirectoryScopeRule>(
      context: context,
      builder: (_) => _DirectoryScopeEditorDialog(
        existing: existing,
        existingFolders: existingFolders,
      ),
    );
    if (result == null) {
      return;
    }
    final current = widget.workspace.fileWorkspace.vaultRules;
    final nextList = List<VaultDirectoryScopeRule>.of(current.directoryScopes);
    final idx = nextList.indexWhere((r) => r.id == result.id);
    if (idx >= 0) {
      nextList[idx] = result;
    } else {
      nextList.add(result);
    }
    await _saveRules(current.copyWith(directoryScopes: nextList));
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final fileWorkspace = widget.workspace.fileWorkspace;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        widget.workspace,
        fileWorkspace,
        widget.workspace.sync,
      ]),
      builder: (context, _) {
        final isFileNative =
            widget.workspace.isFileNativeMode && fileWorkspace.hasOpenVault;
        if (!isFileNative) {
          return Column(
            key: const Key('settings_vault_rules_unavailable'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '忽略规则与工作区元文档分层',
                style: BlinkTypography.controlLabel(tokens),
              ),
              const SizedBox(height: 4),
              Text(
                '升级或打开文件即正本数据文件夹后，可在此配置忽略规则、单文件同步大小上限、工作区元文档与目录作用域（保存于根目录 ${FileVaultLayout.rulesFileName}）。',
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.textMuted,
                ),
              ),
            ],
          );
        }

        _syncLimitFieldFromVault();
        final rules = fileWorkspace.vaultRules;
        final loadError = fileWorkspace.vaultRulesLoadError;
        final metaDocs = fileWorkspace.workspaceMetaDocs;
        final oversizedCount = widget.workspace.sync.oversizedSkippedCount;

        return Column(
          key: const Key('settings_vault_rules_section'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              '忽略规则与工作区元文档分层',
              style: BlinkTypography.sectionHeading(tokens),
            ),
            const SizedBox(height: 4),
            Text(
              '所有规则以声明式 JSON 保存在工作区根目录 ${FileVaultLayout.rulesFileName}，随文件夹迁移并自动多端同步，绝不含凭据；修改规则仅增量收敛索引与同步范围，绝不删除或移动磁盘上的用户文件。',
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.textSecondary,
              ),
            ),
            if (loadError != null) ...<Widget>[
              const SizedBox(height: 10),
              Container(
                key: const Key('vault_rules_load_error_banner'),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: tokens.statusWarnSubtle,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: tokens.borderHairline, width: 1),
                ),
                child: Text(
                  '规则文件读取异常（已保留原文件并回退默认规则）：$loadError',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.statusWarn,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),

            // -----------------------------------------------------------------
            // 1. Layer 1 Complete Ignore Rules
            // -----------------------------------------------------------------
            _buildIgnoreRulesGroup(tokens, rules),
            const SizedBox(height: 18),
            Divider(height: 1, color: tokens.borderHairline),
            const SizedBox(height: 16),

            // -----------------------------------------------------------------
            // 2. Single-File Sync Size Protection Limit
            // -----------------------------------------------------------------
            _buildSyncSizeLimitGroup(tokens, rules, oversizedCount),
            const SizedBox(height: 18),
            Divider(height: 1, color: tokens.borderHairline),
            const SizedBox(height: 16),

            // -----------------------------------------------------------------
            // 3. Layer 2 Workspace Meta Docs / AI Rules
            // -----------------------------------------------------------------
            _buildMetaDocsGroup(tokens, rules, metaDocs),
            const SizedBox(height: 18),
            Divider(height: 1, color: tokens.borderHairline),
            const SizedBox(height: 16),

            // -----------------------------------------------------------------
            // 4. Layer 2 Per-Directory Scopes
            // -----------------------------------------------------------------
            _buildDirectoryScopesGroup(tokens, rules),
          ],
        );
      },
    );
  }

  Widget _buildIgnoreRulesGroup(
    BlinkColorTokens tokens,
    VaultRulesConfig rules,
  ) {
    return Column(
      key: const Key('settings_ignore_rules_section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '完全忽略规则（不入树、不扫描、不建索引、不同步）',
                style: BlinkTypography.controlLabel(tokens),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              key: const Key('settings_add_ignore_rule_button'),
              onPressed: _saving
                  ? null
                  : () => unawaited(_openIgnoreRuleDialog()),
              icon: const Icon(Icons.add_rounded, size: 16),
              label: const Text('添加忽略规则'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '适用于脚本目录、构建产物、大型素材包或归档文件。支持路径/文件夹前缀、通配符与扩展名。',
          style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
        ),
        const SizedBox(height: 10),
        if (rules.ignoreRules.isEmpty)
          Text(
            '当前未配置自定义忽略规则。',
            key: const Key('settings_ignore_rules_empty'),
            style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
          )
        else
          Column(
            children: <Widget>[
              for (final rule in rules.ignoreRules)
                Container(
                  key: Key('settings_ignore_rule_row_${rule.id}'),
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.canvas,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: tokens.borderHairline, width: 1),
                  ),
                  child: Row(
                    children: <Widget>[
                      _SmallPill(
                        label: _ignoreKindLabel(rule.kind),
                        fg: tokens.accentPrimary,
                        bg: tokens.accentSubtle,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              rule.kind == VaultIgnoreRuleKind.extension
                                  ? '.${rule.pattern}'
                                  : rule.pattern,
                              style: BlinkTypography.controlLabel(tokens),
                            ),
                            if (rule.note.isNotEmpty)
                              Text(
                                rule.note,
                                style: BlinkTypography.metaLabel(
                                  tokens,
                                  color: tokens.textMuted,
                                ),
                              ),
                          ],
                        ),
                      ),
                      Switch(
                        key: Key('settings_ignore_rule_toggle_${rule.id}'),
                        value: rule.enabled,
                        onChanged: _saving
                            ? null
                            : (enabled) {
                                final updated = rules.ignoreRules
                                    .map(
                                      (r) => r.id == rule.id
                                          ? r.copyWith(enabled: enabled)
                                          : r,
                                    )
                                    .toList(growable: false);
                                unawaited(
                                  _saveRules(
                                    rules.copyWith(ignoreRules: updated),
                                  ),
                                );
                              },
                      ),
                      IconButton(
                        key: Key('settings_ignore_rule_edit_${rule.id}'),
                        tooltip: '编辑',
                        visualDensity: VisualDensity.compact,
                        onPressed: _saving
                            ? null
                            : () => unawaited(
                                _openIgnoreRuleDialog(existing: rule),
                              ),
                        icon: Icon(
                          Icons.edit_outlined,
                          size: 16,
                          color: tokens.textSecondary,
                        ),
                      ),
                      IconButton(
                        key: Key('settings_ignore_rule_delete_${rule.id}'),
                        tooltip: '删除',
                        visualDensity: VisualDensity.compact,
                        onPressed: _saving
                            ? null
                            : () {
                                final updated = rules.ignoreRules
                                    .where((r) => r.id != rule.id)
                                    .toList(growable: false);
                                unawaited(
                                  _saveRules(
                                    rules.copyWith(ignoreRules: updated),
                                  ),
                                );
                              },
                        icon: Icon(
                          Icons.delete_outline_rounded,
                          size: 16,
                          color: tokens.statusErr,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
      ],
    );
  }

  Widget _buildSyncSizeLimitGroup(
    BlinkColorTokens tokens,
    VaultRulesConfig rules,
    int oversizedCount,
  ) {
    final limitBytes = rules.syncMaxFileSizeBytes;
    final currentLabel = limitBytes <= 0 ? '不限制' : formatByteSize(limitBytes);

    return Column(
      key: const Key('settings_sync_size_limit_section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '单文件同步大小保护上限（当前：$currentLabel）',
          key: const Key('settings_sync_limit_label'),
          style: BlinkTypography.controlLabel(tokens),
        ),
        const SizedBox(height: 4),
        Text(
          '超过此上限的单个文件会跳过首次扫描哈希与多端同步，完整保留在本地并在同步状态中如实提示，不阻塞其他文件同步。',
          style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: <Widget>[
            for (final mb in _syncLimitPresetMb)
              ChoiceChip(
                key: Key('settings_sync_limit_preset_$mb'),
                label: Text(mb == 0 ? '不限制' : '$mb MB'),
                selected: limitBytes == mb * 1024 * 1024,
                showCheckmark: false,
                backgroundColor: tokens.canvas,
                selectedColor: tokens.accentSubtle,
                side: BorderSide(
                  color: limitBytes == mb * 1024 * 1024
                      ? tokens.accentPrimary
                      : tokens.borderHairline,
                ),
                labelStyle: BlinkTypography.metaLabel(
                  tokens,
                  color: limitBytes == mb * 1024 * 1024
                      ? tokens.accentPrimary
                      : tokens.textSecondary,
                ),
                onSelected: _saving
                    ? null
                    : (_) => unawaited(_applySyncLimitBytes(mb * 1024 * 1024)),
              ),
          ],
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            SizedBox(
              width: 140,
              child: TextField(
                key: const Key('settings_sync_limit_mb_input'),
                controller: _limitMbController,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                style: BlinkTypography.body(tokens),
                decoration: const InputDecoration(
                  labelText: '自定义上限 (MB)',
                  hintText: '0 表示不限制',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) => unawaited(_applyCustomLimitMb()),
              ),
            ),
            OutlinedButton(
              key: const Key('settings_sync_limit_apply_button'),
              onPressed: _saving
                  ? null
                  : () => unawaited(_applyCustomLimitMb()),
              child: const Text('应用上限'),
            ),
          ],
        ),
        if (oversizedCount > 0) ...<Widget>[
          const SizedBox(height: 8),
          Text(
            '当前工作区有 $oversizedCount 个文件超过该同步上限，已在同步状态中标记跳过并保留在本地。',
            key: const Key('settings_sync_limit_oversized_hint'),
            style: BlinkTypography.metaLabel(tokens, color: tokens.statusWarn),
          ),
        ],
      ],
    );
  }

  Widget _buildMetaDocsGroup(
    BlinkColorTokens tokens,
    VaultRulesConfig rules,
    List<VaultFileRecord> metaDocs,
  ) {
    return Column(
      key: const Key('settings_meta_docs_section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '工作区元文档 / AI 规则（第 2 层）',
                style: BlinkTypography.controlLabel(tokens),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              key: const Key('settings_add_meta_doc_rule_button'),
              onPressed: _saving
                  ? null
                  : () => unawaited(_openMetaDocRuleDialog()),
              icon: const Icon(Icons.add_rounded, size: 16),
              label: const Text('添加规则'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '标记的文件在磁盘原位供外部 AI 读取，不进入“笔记”视图和“待办”提取，默认排除出常规全文搜索与双链短名竞争。',
          style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
        ),
        const SizedBox(height: 10),
        for (final rule in rules.metaDocRules)
          Container(
            key: Key('settings_meta_doc_rule_row_${rule.id}'),
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: tokens.canvas,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: tokens.borderHairline, width: 1),
            ),
            child: Row(
              children: <Widget>[
                _SmallPill(
                  label: _metaKindLabel(rule.kind),
                  fg: tokens.textSecondary,
                  bg: tokens.sidebar,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    rule.label.isNotEmpty && rule.label != rule.pattern
                        ? '${rule.pattern}（${rule.label}）'
                        : rule.pattern,
                    style: BlinkTypography.controlLabel(tokens),
                  ),
                ),
                Switch(
                  key: Key('settings_meta_doc_switch_${rule.id}'),
                  value: rule.enabled,
                  onChanged: _saving
                      ? null
                      : (enabled) {
                          final updated = rules.metaDocRules
                              .map(
                                (r) => r.id == rule.id
                                    ? r.copyWith(enabled: enabled)
                                    : r,
                              )
                              .toList(growable: false);
                          unawaited(
                            _saveRules(rules.copyWith(metaDocRules: updated)),
                          );
                        },
                ),
                if (!rule.builtIn) ...<Widget>[
                  IconButton(
                    key: Key('settings_meta_doc_edit_${rule.id}'),
                    tooltip: '编辑',
                    visualDensity: VisualDensity.compact,
                    onPressed: _saving
                        ? null
                        : () =>
                              unawaited(_openMetaDocRuleDialog(existing: rule)),
                    icon: Icon(
                      Icons.edit_outlined,
                      size: 16,
                      color: tokens.textSecondary,
                    ),
                  ),
                  IconButton(
                    key: Key('settings_meta_doc_delete_${rule.id}'),
                    tooltip: '删除',
                    visualDensity: VisualDensity.compact,
                    onPressed: _saving
                        ? null
                        : () {
                            final updated = rules.metaDocRules
                                .where((r) => r.id != rule.id)
                                .toList(growable: false);
                            unawaited(
                              _saveRules(rules.copyWith(metaDocRules: updated)),
                            );
                          },
                    icon: Icon(
                      Icons.delete_outline_rounded,
                      size: 16,
                      color: tokens.statusErr,
                    ),
                  ),
                ],
              ],
            ),
          ),
        if (metaDocs.isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          Text(
            '当前工作区已识别的元文档（快速打开编辑）：',
            style: BlinkTypography.metaLabel(
              tokens,
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            key: const Key('settings_meta_docs_quick_open_list'),
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              for (final doc in metaDocs)
                ActionChip(
                  key: Key('settings_open_meta_doc_${doc.relPath}'),
                  avatar: Icon(
                    Icons.description_outlined,
                    size: 15,
                    color: tokens.accentPrimary,
                  ),
                  label: Text(
                    doc.relPath,
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textPrimary,
                    ),
                  ),
                  backgroundColor: tokens.canvas,
                  side: BorderSide(color: tokens.borderHairline, width: 1),
                  onPressed: () {
                    final isCompact = MediaQuery.sizeOf(context).width < 600;
                    if (isCompact) {
                      Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => BlinkMobileFullscreenOpenerPage(
                            workspace: widget.workspace,
                            initialFileId: doc.fileId,
                          ),
                        ),
                      );
                    } else {
                      widget.workspace.fileWorkspace.openFile(
                        doc.fileId,
                        activate: true,
                        revealInTree: true,
                      );
                      widget.workspace.setDestination(
                        BlinkNavDestination.explorer,
                      );
                    }
                  },
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildDirectoryScopesGroup(
    BlinkColorTokens tokens,
    VaultRulesConfig rules,
  ) {
    return Column(
      key: const Key('settings_directory_scopes_section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '目录作用域选项（归档目录 / 脚本生成目录）',
                style: BlinkTypography.controlLabel(tokens),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              key: const Key('settings_add_dir_scope_button'),
              onPressed: _saving
                  ? null
                  : () => unawaited(_openDirectoryScopeDialog()),
              icon: const Icon(Icons.add_rounded, size: 16),
              label: const Text('添加目录作用域'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '按目录分别设置排除待办、默认排除搜索与双链补全，或打开时显示非阻断的只读防误改提示条。',
          style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
        ),
        const SizedBox(height: 10),
        if (rules.directoryScopes.isEmpty)
          Text(
            '当前未配置目录作用域规则。',
            key: const Key('settings_directory_scopes_empty'),
            style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
          )
        else
          Column(
            children: <Widget>[
              for (final scope in rules.directoryScopes)
                Container(
                  key: Key('settings_dir_scope_row_${scope.id}'),
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.canvas,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: tokens.borderHairline, width: 1),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              scope.folderPath,
                              style: BlinkTypography.controlLabel(tokens),
                            ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: <Widget>[
                                if (scope.excludeFromTasks)
                                  _SmallPill(
                                    label: '排除待办',
                                    fg: tokens.textSecondary,
                                    bg: tokens.sidebar,
                                  ),
                                if (scope.excludeFromDefaultSearchAndLinks)
                                  _SmallPill(
                                    label: '排除默认搜索与双链',
                                    fg: tokens.accentPrimary,
                                    bg: tokens.accentSubtle,
                                  ),
                                if (scope.readOnlyNotice)
                                  _SmallPill(
                                    label: '只读防误改提示',
                                    fg: tokens.statusWarn,
                                    bg: tokens.statusWarnSubtle,
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        key: Key('settings_dir_scope_toggle_${scope.id}'),
                        value: scope.enabled,
                        onChanged: _saving
                            ? null
                            : (enabled) {
                                final updated = rules.directoryScopes
                                    .map(
                                      (s) => s.id == scope.id
                                          ? s.copyWith(enabled: enabled)
                                          : s,
                                    )
                                    .toList(growable: false);
                                unawaited(
                                  _saveRules(
                                    rules.copyWith(directoryScopes: updated),
                                  ),
                                );
                              },
                      ),
                      IconButton(
                        key: Key('settings_dir_scope_edit_${scope.id}'),
                        tooltip: '编辑',
                        visualDensity: VisualDensity.compact,
                        onPressed: _saving
                            ? null
                            : () => unawaited(
                                _openDirectoryScopeDialog(existing: scope),
                              ),
                        icon: Icon(
                          Icons.edit_outlined,
                          size: 16,
                          color: tokens.textSecondary,
                        ),
                      ),
                      IconButton(
                        key: Key('settings_dir_scope_delete_${scope.id}'),
                        tooltip: '删除',
                        visualDensity: VisualDensity.compact,
                        onPressed: _saving
                            ? null
                            : () {
                                final updated = rules.directoryScopes
                                    .where((s) => s.id != scope.id)
                                    .toList(growable: false);
                                unawaited(
                                  _saveRules(
                                    rules.copyWith(directoryScopes: updated),
                                  ),
                                );
                              },
                        icon: Icon(
                          Icons.delete_outline_rounded,
                          size: 16,
                          color: tokens.statusErr,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
      ],
    );
  }

  static String _ignoreKindLabel(VaultIgnoreRuleKind kind) => switch (kind) {
    VaultIgnoreRuleKind.pathPrefix => '路径前缀',
    VaultIgnoreRuleKind.glob => '通配符',
    VaultIgnoreRuleKind.extension => '扩展名',
  };

  static String _metaKindLabel(WorkspaceMetaDocRuleKind kind) => switch (kind) {
    WorkspaceMetaDocRuleKind.fileName => '文件名',
    WorkspaceMetaDocRuleKind.exactPath => '精确路径',
    WorkspaceMetaDocRuleKind.folderPrefix => '规则目录',
  };
}

class _SmallPill extends StatelessWidget {
  const _SmallPill({required this.label, required this.fg, required this.bg});

  final String label;
  final Color fg;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(label, style: BlinkTypography.badge(color: fg)),
    );
  }
}

class _IgnoreRuleEditorDialog extends StatefulWidget {
  const _IgnoreRuleEditorDialog({this.existing});

  final VaultIgnoreRule? existing;

  @override
  State<_IgnoreRuleEditorDialog> createState() =>
      _IgnoreRuleEditorDialogState();
}

class _IgnoreRuleEditorDialogState extends State<_IgnoreRuleEditorDialog> {
  late VaultIgnoreRuleKind _kind;
  late final TextEditingController _patternController;
  late final TextEditingController _noteController;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _kind = widget.existing?.kind ?? VaultIgnoreRuleKind.pathPrefix;
    _patternController = TextEditingController(
      text: widget.existing?.pattern ?? '',
    );
    _noteController = TextEditingController(text: widget.existing?.note ?? '');
  }

  @override
  void dispose() {
    _patternController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final hint = switch (_kind) {
      VaultIgnoreRuleKind.pathPrefix => '例如：scripts 或 assets/raw',
      VaultIgnoreRuleKind.glob => '例如：*.log、build/** 或 assets/**/*.psd',
      VaultIgnoreRuleKind.extension => '例如：iso、zip 或 tar.gz',
    };
    return AlertDialog(
      key: const Key('ignore_rule_editor_dialog'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      title: Text(
        widget.existing == null ? '添加完全忽略规则' : '编辑完全忽略规则',
        style: BlinkTypography.sectionHeading(tokens),
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                '命中的文件与文件夹不会出现在文件树，不扫描、不哈希、不建全文索引、不参与同步；但绝不会删除或移动磁盘上的任何原文件。',
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(height: 12),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SegmentedButton<VaultIgnoreRuleKind>(
                  key: const Key('ignore_rule_kind_selector'),
                  showSelectedIcon: false,
                  segments: const <ButtonSegment<VaultIgnoreRuleKind>>[
                    ButtonSegment<VaultIgnoreRuleKind>(
                      value: VaultIgnoreRuleKind.pathPrefix,
                      label: Text('路径前缀'),
                    ),
                    ButtonSegment<VaultIgnoreRuleKind>(
                      value: VaultIgnoreRuleKind.glob,
                      label: Text('通配符'),
                    ),
                    ButtonSegment<VaultIgnoreRuleKind>(
                      value: VaultIgnoreRuleKind.extension,
                      label: Text('扩展名'),
                    ),
                  ],
                  selected: <VaultIgnoreRuleKind>{_kind},
                  onSelectionChanged: (sel) {
                    if (sel.isNotEmpty) {
                      setState(() {
                        _kind = sel.first;
                        _errorText = null;
                      });
                    }
                  },
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('ignore_rule_pattern_input'),
                controller: _patternController,
                autofocus: true,
                style: BlinkTypography.body(tokens),
                decoration: InputDecoration(
                  labelText: '匹配模式',
                  hintText: hint,
                  isDense: true,
                  border: const OutlineInputBorder(),
                  errorText: _errorText,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('ignore_rule_note_input'),
                controller: _noteController,
                style: BlinkTypography.body(tokens),
                decoration: const InputDecoration(
                  labelText: '备注（可选）',
                  hintText: '例如：脚本构建产物、大体积归档包',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('ignore_rule_save_button'),
          onPressed: () {
            try {
              final normalized = VaultIgnoreRule.normalizePattern(
                _kind,
                _patternController.text,
              );
              final existing = widget.existing;
              final rule = existing == null
                  ? VaultIgnoreRule.create(
                      kind: _kind,
                      pattern: normalized,
                      note: _noteController.text,
                    )
                  : existing.copyWith(
                      kind: _kind,
                      pattern: normalized,
                      note: _noteController.text.trim(),
                    );
              Navigator.of(context).pop(rule);
            } on FormatException catch (e) {
              setState(() => _errorText = e.message);
            }
          },
          child: const Text('保存规则'),
        ),
      ],
    );
  }
}

class _MetaDocRuleEditorDialog extends StatefulWidget {
  const _MetaDocRuleEditorDialog({this.existing});

  final WorkspaceMetaDocRule? existing;

  @override
  State<_MetaDocRuleEditorDialog> createState() =>
      _MetaDocRuleEditorDialogState();
}

class _MetaDocRuleEditorDialogState extends State<_MetaDocRuleEditorDialog> {
  late WorkspaceMetaDocRuleKind _kind;
  late final TextEditingController _patternController;
  late final TextEditingController _labelController;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _kind = widget.existing?.kind ?? WorkspaceMetaDocRuleKind.folderPrefix;
    _patternController = TextEditingController(
      text: widget.existing?.pattern ?? '',
    );
    _labelController = TextEditingController(
      text: widget.existing?.label ?? '',
    );
  }

  @override
  void dispose() {
    _patternController.dispose();
    _labelController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final hint = switch (_kind) {
      WorkspaceMetaDocRuleKind.fileName => '例如：COPILOT.md 或 CURSOR.md',
      WorkspaceMetaDocRuleKind.exactPath => '例如：docs/AI_GUIDE.md',
      WorkspaceMetaDocRuleKind.folderPrefix => '例如：ai-rules 或 prompts',
    };
    return AlertDialog(
      key: const Key('meta_doc_rule_editor_dialog'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      title: Text(
        widget.existing == null ? '添加工作区元文档 / 规则目录' : '编辑工作区元文档规则',
        style: BlinkTypography.sectionHeading(tokens),
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SegmentedButton<WorkspaceMetaDocRuleKind>(
                  key: const Key('meta_doc_rule_kind_selector'),
                  showSelectedIcon: false,
                  segments: const <ButtonSegment<WorkspaceMetaDocRuleKind>>[
                    ButtonSegment<WorkspaceMetaDocRuleKind>(
                      value: WorkspaceMetaDocRuleKind.fileName,
                      label: Text('文件名'),
                    ),
                    ButtonSegment<WorkspaceMetaDocRuleKind>(
                      value: WorkspaceMetaDocRuleKind.exactPath,
                      label: Text('精确路径'),
                    ),
                    ButtonSegment<WorkspaceMetaDocRuleKind>(
                      value: WorkspaceMetaDocRuleKind.folderPrefix,
                      label: Text('规则目录'),
                    ),
                  ],
                  selected: <WorkspaceMetaDocRuleKind>{_kind},
                  onSelectionChanged: (sel) {
                    if (sel.isNotEmpty) {
                      setState(() {
                        _kind = sel.first;
                        _errorText = null;
                      });
                    }
                  },
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('meta_doc_rule_pattern_input'),
                controller: _patternController,
                autofocus: true,
                style: BlinkTypography.body(tokens),
                decoration: InputDecoration(
                  labelText: '文件名或路径',
                  hintText: hint,
                  isDense: true,
                  border: const OutlineInputBorder(),
                  errorText: _errorText,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('meta_doc_rule_label_input'),
                controller: _labelController,
                style: BlinkTypography.body(tokens),
                decoration: const InputDecoration(
                  labelText: '显示名称（可选）',
                  hintText: '例如：AI 规则目录',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('meta_doc_rule_save_button'),
          onPressed: () {
            try {
              final normalized = WorkspaceMetaDocRule.normalizePattern(
                _kind,
                _patternController.text,
              );
              final existing = widget.existing;
              final rule = existing == null
                  ? WorkspaceMetaDocRule.create(
                      kind: _kind,
                      pattern: normalized,
                      label: _labelController.text,
                    )
                  : existing.copyWith(
                      kind: _kind,
                      pattern: normalized,
                      label: _labelController.text.trim(),
                    );
              Navigator.of(context).pop(rule);
            } on FormatException catch (e) {
              setState(() => _errorText = e.message);
            }
          },
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _DirectoryScopeEditorDialog extends StatefulWidget {
  const _DirectoryScopeEditorDialog({
    required this.existingFolders,
    this.existing,
  });

  final VaultDirectoryScopeRule? existing;
  final List<String> existingFolders;

  @override
  State<_DirectoryScopeEditorDialog> createState() =>
      _DirectoryScopeEditorDialogState();
}

class _DirectoryScopeEditorDialogState
    extends State<_DirectoryScopeEditorDialog> {
  late final TextEditingController _folderController;
  late final TextEditingController _hintController;
  late bool _excludeFromTasks;
  late bool _excludeFromDefaultSearchAndLinks;
  late bool _readOnlyNotice;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _folderController = TextEditingController(
      text: widget.existing?.folderPath ?? '',
    );
    _hintController = TextEditingController(
      text: widget.existing?.readOnlyHint ?? '',
    );
    _excludeFromTasks = widget.existing?.excludeFromTasks ?? true;
    _excludeFromDefaultSearchAndLinks =
        widget.existing?.excludeFromDefaultSearchAndLinks ?? true;
    _readOnlyNotice = widget.existing?.readOnlyNotice ?? false;
  }

  @override
  void dispose() {
    _folderController.dispose();
    _hintController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return AlertDialog(
      key: const Key('dir_scope_editor_dialog'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      title: Text(
        widget.existing == null ? '添加目录作用域规则' : '编辑目录作用域规则',
        style: BlinkTypography.sectionHeading(tokens),
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                key: const Key('dir_scope_folder_input'),
                controller: _folderController,
                autofocus: true,
                style: BlinkTypography.body(tokens),
                decoration: InputDecoration(
                  labelText: '工作区相对目录路径',
                  hintText: '例如：归档 或 generated/reports',
                  isDense: true,
                  border: const OutlineInputBorder(),
                  errorText: _errorText,
                ),
              ),
              if (widget.existingFolders.isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: <Widget>[
                    for (final folder in widget.existingFolders)
                      ActionChip(
                        label: Text(
                          folder,
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textSecondary,
                          ),
                        ),
                        backgroundColor: tokens.sidebar,
                        side: BorderSide(
                          color: tokens.borderHairline,
                          width: 1,
                        ),
                        onPressed: () {
                          setState(() {
                            _folderController.text = folder;
                            _errorText = null;
                          });
                        },
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 10),
              SwitchListTile(
                key: const Key('dir_scope_exclude_tasks_switch'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(
                  '排除出待办汇总',
                  style: BlinkTypography.controlLabel(tokens),
                ),
                subtitle: Text(
                  '该目录下的清单条目不出现在“待办”视图，已保存的聚焦计划不受破坏',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textMuted,
                  ),
                ),
                value: _excludeFromTasks,
                onChanged: (v) => setState(() => _excludeFromTasks = v),
              ),
              SwitchListTile(
                key: const Key('dir_scope_exclude_search_links_switch'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(
                  '默认排除出双链补全与常规搜索',
                  style: BlinkTypography.controlLabel(tokens),
                ),
                subtitle: Text(
                  '不参与 [[ 短名竞争与常规搜索；可在搜索框内一键开启包含',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textMuted,
                  ),
                ),
                value: _excludeFromDefaultSearchAndLinks,
                onChanged: (v) =>
                    setState(() => _excludeFromDefaultSearchAndLinks = v),
              ),
              SwitchListTile(
                key: const Key('dir_scope_readonly_notice_switch'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(
                  '打开文件时显示只读防误改提示条',
                  style: BlinkTypography.controlLabel(tokens),
                ),
                subtitle: Text(
                  '提醒用户文件可能由外部脚本生成（非阻断，仍可直接编辑）',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textMuted,
                  ),
                ),
                value: _readOnlyNotice,
                onChanged: (v) => setState(() => _readOnlyNotice = v),
              ),
              if (_readOnlyNotice) ...<Widget>[
                const SizedBox(height: 8),
                TextField(
                  key: const Key('dir_scope_readonly_hint_input'),
                  controller: _hintController,
                  style: BlinkTypography.body(tokens),
                  decoration: const InputDecoration(
                    labelText: '自定义提示文案（可选）',
                    hintText: '留空使用默认防误改提示',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('dir_scope_save_button'),
          onPressed: () {
            if (!_excludeFromTasks &&
                !_excludeFromDefaultSearchAndLinks &&
                !_readOnlyNotice) {
              setState(() => _errorText = '请至少启用一项目录作用域选项');
              return;
            }
            try {
              final normalized = VaultDirectoryScopeRule.normalizeFolderPath(
                _folderController.text,
              );
              final existing = widget.existing;
              final rule = existing == null
                  ? VaultDirectoryScopeRule.create(
                      folderPath: normalized,
                      excludeFromTasks: _excludeFromTasks,
                      excludeFromDefaultSearchAndLinks:
                          _excludeFromDefaultSearchAndLinks,
                      readOnlyNotice: _readOnlyNotice,
                      readOnlyHint: _hintController.text,
                    )
                  : existing.copyWith(
                      folderPath: normalized,
                      excludeFromTasks: _excludeFromTasks,
                      excludeFromDefaultSearchAndLinks:
                          _excludeFromDefaultSearchAndLinks,
                      readOnlyNotice: _readOnlyNotice,
                      readOnlyHint: _hintController.text.trim(),
                    );
              Navigator.of(context).pop(rule);
            } on FormatException catch (e) {
              setState(() => _errorText = e.message);
            }
          },
          child: const Text('保存'),
        ),
      ],
    );
  }
}
