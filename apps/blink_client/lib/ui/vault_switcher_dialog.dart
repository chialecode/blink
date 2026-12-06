import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';

/// Concise, anti-jargon Chinese description for an unavailable vault report
/// (`DEC-033`, `INV-11`), mapped strictly from [VaultTaskReport.state] so raw
/// English engineering messages, internal `.blink/db/blink.db` paths, and
/// SQLite exception strings never leak into user-facing UI.
String describeVaultUnavailableReason(VaultTaskReport? report) {
  if (report == null || report.isAvailable) {
    return '';
  }
  return switch (report.state) {
    VaultTaskLoadState.ok => '',
    VaultTaskLoadState.unavailable => '路径不存在或磁盘未挂载',
    VaultTaskLoadState.channelMismatch => '通道不匹配，已按通道隔离规则跳过',
    VaultTaskLoadState.formatUnsupported => '版本过新，请升级应用后查看',
    VaultTaskLoadState.migrationInProgress => '正在迁移或存在未完成的升级恢复',
    VaultTaskLoadState.indexNotBuilt => '索引尚未建立，切换到该数据文件夹即可自动建立',
    VaultTaskLoadState.dbIdentityMismatch => '目录标识与已登记信息不一致，请检查目录',
    VaultTaskLoadState.ioError => '读取异常，请检查目录访问权限后重试',
  };
}

/// Shows the desktop quick vault switcher modal (`Ctrl/Cmd + Shift + O`).
///
/// Lists all [BlinkWorkspaceController.registeredVaults], highlights the
/// active/default/unavailable states, surfaces an honest lock notice when
/// `BLINK_VAULT_DIR` locks the process, switches safely on click, and provides
/// quick entry points to create or manage data folders.
Future<void> showBlinkVaultSwitcherDialog(
  BuildContext context, {
  required BlinkWorkspaceController workspace,
  VoidCallback? onManageVaults,
  bool isMobilePlatform = false,
}) async {
  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) => _BlinkVaultSwitcherDialog(
      workspace: workspace,
      onManageVaults: onManageVaults,
      isMobilePlatform: isMobilePlatform,
    ),
  );
}

/// Shows a reusable dialog to create and register a new data folder.
///
/// - On mobile (`isMobilePlatform == true`), prompts only for the display name
///   and creates a managed data folder under app-private storage via
///   [BlinkWorkspaceController.createManagedVault].
/// - On desktop (`isMobilePlatform == false`), prompts for display name and
///   optional folder path (with a native folder picker trigger). Leaving the
///   path empty creates a managed data folder under the channel's default
///   vaults root.
Future<RegisteredVaultEntry?> showCreateVaultDialog(
  BuildContext context, {
  required BlinkWorkspaceController workspace,
  bool isMobilePlatform = false,
  bool switchImmediately = true,
}) {
  return showDialog<RegisteredVaultEntry?>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _CreateVaultDialog(
      workspace: workspace,
      isMobilePlatform: isMobilePlatform,
      switchImmediately: switchImmediately,
    ),
  );
}

/// Shows a reusable dialog to rename the display name of [entry] in BLINK's
/// local registry (never renames or moves the underlying folder on disk).
Future<bool> showRenameVaultDialog(
  BuildContext context, {
  required BlinkWorkspaceController workspace,
  required RegisteredVaultEntry entry,
}) async {
  final renamed = await showDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _RenameVaultDialog(workspace: workspace, entry: entry),
  );
  return renamed ?? false;
}

/// Shows a confirmation dialog before removing [entry] from BLINK's list.
///
/// Explicitly guarantees to the user that removing from the list NEVER deletes
/// or moves any files on disk (`INV-01`).
Future<bool> showConfirmRemoveVaultDialog(
  BuildContext context, {
  required BlinkWorkspaceController workspace,
  required RegisteredVaultEntry entry,
}) async {
  final tokens = BlinkColorTokens.of(context);
  final isActive = workspace.activeRegisteredVault?.id == entry.id;
  final confirmed = await showDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) {
      return AlertDialog(
        key: const Key('remove_vault_confirm_dialog'),
        backgroundColor: tokens.canvas,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: tokens.borderHairline, width: 1),
        ),
        title: Text(
          '从列表移除“${entry.displayName}”？',
          style: BlinkTypography.sectionHeading(tokens),
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '仅从 BLINK 列表移除，不删除磁盘上的任何文件。之后随时可以重新添加。',
                style: BlinkTypography.body(
                  tokens,
                  color: tokens.textSecondary,
                ),
              ),
              if (isActive) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  '该数据文件夹正在使用中，移除前将自动切换至其他数据文件夹。',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.statusWarn,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('remove_vault_cancel_button'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('remove_vault_confirm_button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认移出'),
          ),
        ],
      );
    },
  );
  if (confirmed != true) {
    return false;
  }
  return workspace.removeRegisteredVault(entry.id);
}

class _BlinkVaultSwitcherDialog extends StatefulWidget {
  const _BlinkVaultSwitcherDialog({
    required this.workspace,
    this.onManageVaults,
    this.isMobilePlatform = false,
  });

  final BlinkWorkspaceController workspace;
  final VoidCallback? onManageVaults;
  final bool isMobilePlatform;

  @override
  State<_BlinkVaultSwitcherDialog> createState() =>
      _BlinkVaultSwitcherDialogState();
}

class _BlinkVaultSwitcherDialogState extends State<_BlinkVaultSwitcherDialog> {
  String? _switchingEntryId;
  String? _inlineError;

  Future<void> _handleSelectVault(RegisteredVaultEntry entry) async {
    if (_switchingEntryId != null) {
      return;
    }
    if (widget.workspace.isVaultSwitchingLocked) {
      return;
    }
    if (widget.workspace.activeRegisteredVault?.id == entry.id) {
      if (mounted) {
        Navigator.of(context).pop();
      }
      return;
    }
    setState(() {
      _switchingEntryId = entry.id;
      _inlineError = null;
    });
    final switched = await widget.workspace.switchToRegisteredVault(entry.id);
    if (!mounted) {
      return;
    }
    if (switched) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _switchingEntryId = null;
      _inlineError =
          widget.workspace.vaultErrorMessage ??
          widget.workspace.bannerMessage ??
          '无法切换至“${entry.displayName}”，请检查目录是否可访问。';
    });
  }

  Future<void> _handleCreateNew() async {
    if (_switchingEntryId != null) {
      return;
    }
    final created = await showCreateVaultDialog(
      context,
      workspace: widget.workspace,
      isMobilePlatform: widget.isMobilePlatform,
      switchImmediately: !widget.workspace.isVaultSwitchingLocked,
    );
    if (!mounted || created == null) {
      return;
    }
    if (!widget.workspace.isVaultSwitchingLocked) {
      Navigator.of(context).pop();
    }
  }

  void _handleManageVaults() {
    Navigator.of(context).pop();
    if (widget.onManageVaults != null) {
      widget.onManageVaults!();
    } else {
      widget.workspace.openSettingsCategory(SettingsCategory.storage);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        widget.workspace,
        widget.workspace.globalTasks,
      ]),
      builder: (context, _) {
        final vaults = widget.workspace.registeredVaults;
        final activeId = widget.workspace.activeRegisteredVault?.id;
        final defaultId = widget.workspace.defaultRegisteredVault?.id;
        final isLocked = widget.workspace.isVaultSwitchingLocked;

        return Dialog(
          key: const Key('vault_switcher_dialog'),
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460, maxHeight: 540),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 14, 10, 10),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        Icons.folder_copy_outlined,
                        size: 18,
                        color: tokens.accentPrimary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '切换数据文件夹',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: BlinkTypography.sectionHeading(tokens),
                        ),
                      ),
                      if (!widget.isMobilePlatform) ...<Widget>[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: tokens.sidebar,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: tokens.borderHairline),
                          ),
                          child: Text(
                            'Ctrl+Shift+O',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.textMuted,
                            ).copyWith(fontSize: 11),
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],
                      IconButton(
                        key: const Key('vault_switcher_close_button'),
                        tooltip: '关闭',
                        visualDensity: VisualDensity.compact,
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
                if (isLocked)
                  Container(
                    key: const Key('vault_switcher_locked_notice'),
                    margin: const EdgeInsets.fromLTRB(14, 12, 14, 4),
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
                                '当前进程已锁定数据文件夹，暂不支持切换。',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.statusWarn,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (_inlineError != null)
                  Container(
                    key: const Key('vault_switcher_inline_error'),
                    margin: const EdgeInsets.fromLTRB(14, 10, 14, 4),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: tokens.statusErrSubtle,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: tokens.statusErr),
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
                            _inlineError!,
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.statusErr,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                Flexible(
                  child: vaults.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.all(24),
                          child: Center(
                            child: Text(
                              '暂无已登记的数据文件夹',
                              style: BlinkTypography.body(
                                tokens,
                                color: tokens.textMuted,
                              ),
                            ),
                          ),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 10,
                          ),
                          itemCount: vaults.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 4),
                          itemBuilder: (context, index) {
                            final entry = vaults[index];
                            final isActive = entry.id == activeId;
                            final isDefault = entry.id == defaultId;
                            final report = widget.workspace.globalTasks
                                .reportForVault(entry.id);
                            final isUnavailable =
                                report != null && !report.isAvailable;
                            final isBusyThis = _switchingEntryId == entry.id;
                            final canTap =
                                !isLocked && _switchingEntryId == null;

                            return InkWell(
                              key: Key('vault_switcher_item_${entry.id}'),
                              borderRadius: BorderRadius.circular(10),
                              onTap: canTap
                                  ? () => unawaited(_handleSelectVault(entry))
                                  : null,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: isActive
                                      ? tokens.accentSubtle
                                      : tokens.sidebar,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: isActive
                                        ? tokens.accentPrimary.withValues(
                                            alpha: 0.45,
                                          )
                                        : tokens.borderHairline,
                                    width: 1,
                                  ),
                                ),
                                child: Row(
                                  children: <Widget>[
                                    Icon(
                                      isUnavailable
                                          ? Icons.warning_amber_rounded
                                          : isActive
                                          ? Icons.folder_open_rounded
                                          : Icons.folder_outlined,
                                      size: 18,
                                      color: isUnavailable
                                          ? tokens.statusWarn
                                          : isActive
                                          ? tokens.accentPrimary
                                          : tokens.textSecondary,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Row(
                                            children: <Widget>[
                                              Flexible(
                                                child: Text(
                                                  entry.displayName,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style:
                                                      BlinkTypography.controlLabel(
                                                        tokens,
                                                      ).copyWith(
                                                        color: isActive
                                                            ? tokens
                                                                  .accentPrimary
                                                            : tokens
                                                                  .textPrimary,
                                                      ),
                                                ),
                                              ),
                                              if (isDefault) ...<Widget>[
                                                const SizedBox(width: 6),
                                                _VaultPillBadge(
                                                  badgeKey: Key(
                                                    'vault_switcher_default_badge_${entry.id}',
                                                  ),
                                                  label: '默认',
                                                  bg: tokens.canvas,
                                                  fg: tokens.textSecondary,
                                                  borderColor:
                                                      tokens.borderHairline,
                                                ),
                                              ],
                                              if (isUnavailable) ...<Widget>[
                                                const SizedBox(width: 6),
                                                _VaultPillBadge(
                                                  badgeKey: Key(
                                                    'vault_switcher_unavailable_badge_${entry.id}',
                                                  ),
                                                  label: '不可用',
                                                  bg: tokens.statusWarnSubtle,
                                                  fg: tokens.statusWarn,
                                                  borderColor: tokens.statusWarn
                                                      .withValues(alpha: 0.45),
                                                ),
                                              ],
                                            ],
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            entry.path,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style:
                                                BlinkTypography.monoValue(
                                                  tokens,
                                                ).copyWith(
                                                  fontSize: 11.5,
                                                  color: tokens.textMuted,
                                                ),
                                          ),
                                          if (isUnavailable) ...<Widget>[
                                            const SizedBox(height: 2),
                                            Text(
                                              describeVaultUnavailableReason(
                                                report,
                                              ),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: BlinkTypography.metaLabel(
                                                tokens,
                                                color: tokens.statusWarn,
                                              ).copyWith(fontSize: 11),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    if (isBusyThis)
                                      SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: tokens.accentPrimary,
                                        ),
                                      )
                                    else if (isActive)
                                      Icon(
                                        Icons.check_rounded,
                                        key: Key(
                                          'vault_switcher_active_check_${entry.id}',
                                        ),
                                        size: 18,
                                        color: tokens.accentPrimary,
                                      ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
                Divider(height: 1, color: tokens.borderHairline),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.spaceBetween,
                    children: <Widget>[
                      OutlinedButton.icon(
                        key: const Key('vault_switcher_create_button'),
                        onPressed: _switchingEntryId == null
                            ? () => unawaited(_handleCreateNew())
                            : null,
                        icon: const Icon(
                          Icons.create_new_folder_outlined,
                          size: 16,
                        ),
                        label: const Text('新建数据文件夹…'),
                      ),
                      TextButton.icon(
                        key: const Key('vault_switcher_manage_button'),
                        onPressed: _switchingEntryId == null
                            ? _handleManageVaults
                            : null,
                        icon: const Icon(Icons.tune_rounded, size: 16),
                        label: const Text('管理数据文件夹…'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _CreateVaultDialog extends StatefulWidget {
  const _CreateVaultDialog({
    required this.workspace,
    required this.isMobilePlatform,
    required this.switchImmediately,
  });

  final BlinkWorkspaceController workspace;
  final bool isMobilePlatform;
  final bool switchImmediately;

  @override
  State<_CreateVaultDialog> createState() => _CreateVaultDialogState();
}

class _CreateVaultDialogState extends State<_CreateVaultDialog> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _pathController = TextEditingController();
  bool _submitting = false;
  String? _errorMessage;

  @override
  void dispose() {
    _nameController.dispose();
    _pathController.dispose();
    super.dispose();
  }

  Future<void> _pickDirectory() async {
    if (_submitting) {
      return;
    }
    final picked = await widget.workspace.filePicker.pickDirectory(
      title: '选择新建数据文件夹的位置',
    );
    if (!mounted || picked == null || picked.trim().isEmpty) {
      return;
    }
    final trimmed = picked.trim();
    _pathController.text = trimmed;
    if (_nameController.text.trim().isEmpty) {
      final base = pathBasename(trimmed).trim();
      if (base.isNotEmpty) {
        _nameController.text = base;
      }
    }
    if (_errorMessage != null) {
      setState(() => _errorMessage = null);
    }
  }

  Future<void> _submit() async {
    if (_submitting) {
      return;
    }
    final name = _nameController.text.trim();
    final rawPath = _pathController.text.trim();

    if (widget.isMobilePlatform) {
      if (name.isEmpty) {
        setState(() => _errorMessage = '请输入数据文件夹名称。');
        return;
      }
    } else if (name.isEmpty && rawPath.isEmpty) {
      setState(() => _errorMessage = '请输入数据文件夹名称或选择目标路径。');
      return;
    }

    setState(() {
      _submitting = true;
      _errorMessage = null;
    });

    final effectiveSwitch =
        widget.switchImmediately && !widget.workspace.isVaultSwitchingLocked;
    RegisteredVaultEntry? created;
    if (widget.isMobilePlatform || rawPath.isEmpty) {
      created = await widget.workspace.createManagedVault(
        displayName: name,
        switchImmediately: effectiveSwitch,
      );
    } else {
      created = await widget.workspace.createAndRegisterVault(
        path: rawPath,
        displayName: name.isEmpty ? null : name,
        switchImmediately: effectiveSwitch,
      );
    }

    if (!mounted) {
      return;
    }
    if (created != null) {
      Navigator.of(context).pop(created);
      return;
    }
    setState(() {
      _submitting = false;
      _errorMessage =
          widget.workspace.vaultErrorMessage ??
          widget.workspace.bannerMessage ??
          '新建数据文件夹失败，请检查名称与路径。';
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final isLocked = widget.workspace.isVaultSwitchingLocked;

    return AlertDialog(
      key: const Key('create_vault_dialog'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      title: Text('新建数据文件夹', style: BlinkTypography.sectionHeading(tokens)),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              TextField(
                key: const Key('create_vault_name_input'),
                controller: _nameController,
                autofocus: true,
                enabled: !_submitting,
                decoration: InputDecoration(
                  labelText: '显示名称',
                  hintText: '例如：工作笔记、读书库',
                  isDense: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onSubmitted: (_) {
                  if (widget.isMobilePlatform) {
                    unawaited(_submit());
                  }
                },
              ),
              if (widget.isMobilePlatform) ...<Widget>[
                const SizedBox(height: 10),
                Text(
                  '将保存在本机私有存储空间，与现有数据文件夹完全隔离。',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textMuted,
                  ),
                ),
              ] else ...<Widget>[
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        key: const Key('create_vault_path_input'),
                        controller: _pathController,
                        enabled: !_submitting,
                        style: BlinkTypography.monoValue(tokens),
                        decoration: InputDecoration(
                          labelText: '目标文件夹路径（留空则自动创建）',
                          hintText: '留空将创建在默认存储目录内',
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                        onSubmitted: (_) => unawaited(_submit()),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      key: const Key('create_vault_pick_dir_button'),
                      onPressed: _submitting
                          ? null
                          : () => unawaited(_pickDirectory()),
                      child: const Text('选择位置'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  isLocked
                      ? '当前进程已锁定活动数据文件夹，新建后仅添加到列表，不会自动切换。'
                      : '每个数据文件夹的笔记、双链、搜索与多端同步配置相互独立；跨库待办将自动汇总。',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: isLocked ? tokens.statusWarn : tokens.textMuted,
                  ),
                ),
              ],
              if (_errorMessage != null) ...<Widget>[
                const SizedBox(height: 10),
                Container(
                  key: const Key('create_vault_error'),
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.statusErrSubtle,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: tokens.statusErr),
                  ),
                  child: Text(
                    _errorMessage!,
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.statusErr,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const Key('create_vault_cancel_button'),
          onPressed: _submitting ? null : () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('create_vault_confirm_button'),
          onPressed: _submitting ? null : () => unawaited(_submit()),
          child: Text(_submitting ? '创建中…' : '创建'),
        ),
      ],
    );
  }
}

class _RenameVaultDialog extends StatefulWidget {
  const _RenameVaultDialog({required this.workspace, required this.entry});

  final BlinkWorkspaceController workspace;
  final RegisteredVaultEntry entry;

  @override
  State<_RenameVaultDialog> createState() => _RenameVaultDialogState();
}

class _RenameVaultDialogState extends State<_RenameVaultDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.entry.displayName,
  );
  bool _submitting = false;
  String? _errorMessage;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) {
      return;
    }
    final trimmed = _controller.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _errorMessage = '数据文件夹名称不能为空。');
      return;
    }
    setState(() {
      _submitting = true;
      _errorMessage = null;
    });
    final ok = await widget.workspace.renameRegisteredVault(
      widget.entry.id,
      trimmed,
    );
    if (!mounted) {
      return;
    }
    if (ok) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _submitting = false;
      _errorMessage = widget.workspace.bannerMessage ?? '重命名失败，请稍后重试。';
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return AlertDialog(
      key: const Key('rename_vault_dialog'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      title: Text('重命名数据文件夹', style: BlinkTypography.sectionHeading(tokens)),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            TextField(
              key: const Key('rename_vault_name_input'),
              controller: _controller,
              autofocus: true,
              enabled: !_submitting,
              decoration: InputDecoration(
                labelText: '显示名称',
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onSubmitted: (_) => unawaited(_submit()),
            ),
            const SizedBox(height: 8),
            Text(
              '仅修改 BLINK 中的显示名称，不会改名或移动磁盘上的原文件夹。',
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
            if (_errorMessage != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                _errorMessage!,
                key: const Key('rename_vault_error'),
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.statusErr,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const Key('rename_vault_cancel_button'),
          onPressed: _submitting
              ? null
              : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('rename_vault_confirm_button'),
          onPressed: _submitting ? null : () => unawaited(_submit()),
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _VaultPillBadge extends StatelessWidget {
  const _VaultPillBadge({
    required this.label,
    required this.bg,
    required this.fg,
    required this.borderColor,
    this.badgeKey,
  });

  final Key? badgeKey;
  final String label;
  final Color bg;
  final Color fg;
  final Color borderColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: badgeKey,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: borderColor, width: 1),
      ),
      child: Text(
        label,
        style: BlinkTypography.badge(color: fg).copyWith(fontSize: 11),
      ),
    );
  }
}
