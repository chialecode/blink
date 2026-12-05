import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/migration_controller.dart';

/// Dedicated vault format migration & 30-day rollback page
/// (`docs/design/file-vault.md` §10, `SPK-FV-05`).
///
/// Surfaces:
/// - Vault format status & interrupted migration recovery banner
/// - Dry-run rehearsal report (file counts, target folders, renames, link /
///   attachment / `#private` rewrites, blocking issues & warnings)
/// - Dedicated pause notice & live progress indicator during migration/rollback
/// - 30-day rollback panel with all 5 hard-gate checks & confirmation dialog
/// - `.blink/legacy/` archive size & explicit confirmed cleanup panel
class BlinkMigrationPage extends StatefulWidget {
  const BlinkMigrationPage({
    required this.controller,
    this.autoLoadOnInit = true,
    this.onClose,
    super.key,
  });

  final BlinkMigrationController controller;
  final bool autoLoadOnInit;
  final VoidCallback? onClose;

  @override
  State<BlinkMigrationPage> createState() => _BlinkMigrationPageState();
}

class _BlinkMigrationPageState extends State<BlinkMigrationPage> {
  BlinkMigrationController get _ctrl => widget.controller;

  @override
  void initState() {
    super.initState();
    if (widget.autoLoadOnInit) {
      Future<void>.microtask(_ctrl.refreshStatus);
    }
  }

  Future<void> _confirmAndMigrate() async {
    final report = _ctrl.dryRunReport;
    if (report == null || !report.canProceed) {
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final tokens = BlinkColorTokens.of(ctx);
        return AlertDialog(
          title: const Text('确认开始迁移为文件即正本？'),
          content: Text(
            '迁移过程将先落盘草稿并创建 VACUUM INTO 完整热备份，期间会暂停本机编辑、速记与同步。'
            '预计生成 ${report.totalGeneratedActiveFiles} 个活动文件，'
            '旧数据库与附件将安全归档至 .blink/legacy/（30 天内未以新格式同步前支持恢复）。',
            style: BlinkTypography.body(tokens),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('migration_confirm_execute_dialog_btn'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认开始迁移'),
            ),
          ],
        );
      },
    );
    if (ok == true && mounted) {
      await _ctrl.startMigration();
    }
  }

  Future<void> _confirmAndRollback() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final tokens = BlinkColorTokens.of(ctx);
        return AlertDialog(
          title: const Text('确认恢复到迁移前（format 1）？'),
          content: Text(
            '将从迁移备份与 .blink/legacy/ 还原旧版数据库正本。'
            '迁移后新增或改动的 Markdown 将以“[迁移后版本]”作为新笔记导入（绝不覆盖原条目），'
            '其他新增文件将保留在根目录“迁移后新增文件”文件夹中，不会丢弃任何内容。',
            style: BlinkTypography.body(tokens),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('migration_confirm_rollback_dialog_btn'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认恢复到迁移前'),
            ),
          ],
        );
      },
    );
    if (ok == true && mounted) {
      await _ctrl.executeRollback(confirmed: true);
    }
  }

  Future<void> _confirmAndCleanupLegacy() async {
    final bytes = _ctrl.status?.legacyArchiveBytes ?? 0;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final tokens = BlinkColorTokens.of(ctx);
        return AlertDialog(
          title: const Text('确认清理迁移旧档（.blink/legacy/）？'),
          content: Text(
            '清理后将释放约 ${BlinkMigrationController.formatByteSize(bytes)} 空间，'
            '同时永久放弃“恢复到迁移前（format 1）”能力。当前文件即正本目录、历史版本与热备份不受影响。',
            style: BlinkTypography.body(tokens),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('migration_confirm_cleanup_dialog_btn'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认永久清理'),
            ),
          ],
        );
      },
    );
    if (ok == true && mounted) {
      await _ctrl.cleanupLegacyArchive(confirmed: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return ListenableBuilder(
      listenable: _ctrl,
      builder: (context, _) {
        final status = _ctrl.status;
        final report = _ctrl.dryRunReport;
        final progress = _ctrl.progress;

        return ColoredBox(
          color: tokens.canvas,
          child: SingleChildScrollView(
            key: const Key('migration_page_scroll'),
            padding: const EdgeInsets.all(20),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _buildHeader(tokens, status),
                    const SizedBox(height: 16),
                    if (_ctrl.isPausedForMigration) ...<Widget>[
                      _buildPausedBanner(tokens),
                      const SizedBox(height: 12),
                    ],
                    if (progress != null) ...<Widget>[
                      _buildProgressCard(tokens, progress),
                      const SizedBox(height: 12),
                    ],
                    if (_ctrl.lastError != null) ...<Widget>[
                      _buildBanner(
                        tokens,
                        key: const Key('migration_error_banner'),
                        text: _ctrl.lastError!,
                        color: tokens.statusErr,
                        bgColor: tokens.statusErrSubtle,
                        icon: Icons.error_outline,
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (_ctrl.lastNotice != null) ...<Widget>[
                      _buildBanner(
                        tokens,
                        key: const Key('migration_notice_banner'),
                        text: _ctrl.lastNotice!,
                        color: tokens.statusOk,
                        bgColor: tokens.statusOkSubtle,
                        icon: Icons.check_circle_outline,
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (status?.needsRecovery == true) ...<Widget>[
                      _buildRecoveryCard(tokens, status!),
                      const SizedBox(height: 16),
                    ],
                    if (status == null ||
                        status.isFormat1ReadyToMigrate) ...<Widget>[
                      _buildDryRunAndExecuteSection(tokens, report),
                      const SizedBox(height: 16),
                    ],
                    if (status != null && status.isFormat2) ...<Widget>[
                      _buildRollbackSection(tokens, status),
                      const SizedBox(height: 16),
                      _buildLegacyCleanupSection(tokens, status),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader(
    BlinkColorTokens tokens,
    VaultMigrationStatusSnapshot? status,
  ) {
    final badgeText = status == null
        ? '检测中'
        : (status.needsRecovery
              ? '待前滚恢复'
              : (status.isFormat2 ? '文件即正本（format 2）' : '数据库正本（format 1）'));
    final badgeColor = status?.needsRecovery == true
        ? tokens.statusWarn
        : (status?.isFormat2 == true ? tokens.statusOk : tokens.accentPrimary);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '数据文件夹格式迁移（format 1 → format 2）',
                style: BlinkTypography.heroHeading(tokens),
              ),
              const SizedBox(height: 4),
              Text(
                '将数据库正本一次性迁移为可见目录与 Markdown 文件，默认先只读演练并完整备份。',
                style: BlinkTypography.body(
                  tokens,
                  color: tokens.textSecondary,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        Container(
          key: const Key('migration_format_badge'),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: badgeColor.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: badgeColor.withValues(alpha: 0.35)),
          ),
          child: Text(
            badgeText,
            style: BlinkTypography.badge(color: badgeColor),
          ),
        ),
        if (widget.onClose != null) ...<Widget>[
          const SizedBox(width: 8),
          IconButton(
            tooltip: '关闭',
            onPressed: _ctrl.isBusy ? null : widget.onClose,
            icon: const Icon(Icons.close, size: 18),
          ),
        ],
      ],
    );
  }

  Widget _buildPausedBanner(BlinkColorTokens tokens) => _buildBanner(
    tokens,
    key: const Key('migration_paused_banner'),
    text: '迁移/回滚执行期间已暂停本机编辑、速记与同步，请保持窗口打开直至完成。',
    color: tokens.statusWarn,
    bgColor: tokens.statusWarnSubtle,
    icon: Icons.pause_circle_outline,
  );

  Widget _buildProgressCard(
    BlinkColorTokens tokens,
    MigrationProgress progress,
  ) => _SectionCard(
    key: const Key('migration_progress_card'),
    tokens: tokens,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '执行进度：${progress.message}',
          style: BlinkTypography.controlLabel(tokens),
        ),
        const SizedBox(height: 10),
        LinearProgressIndicator(
          value: progress.stage == MigrationProgressStage.failed
              ? 0
              : progress.fraction.clamp(0.0, 1.0),
          minHeight: 6,
          backgroundColor: tokens.sidebar,
          color: progress.stage == MigrationProgressStage.failed
              ? tokens.statusErr
              : tokens.accentPrimary,
        ),
      ],
    ),
  );

  Widget _buildRecoveryCard(
    BlinkColorTokens tokens,
    VaultMigrationStatusSnapshot status,
  ) => _SectionCard(
    key: const Key('migration_recovery_card'),
    tokens: tokens,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '检测到未完成的迁移任务（${status.activeLog?.phase.wireValue ?? ''}）',
          style: BlinkTypography.sectionHeading(tokens),
        ),
        const SizedBox(height: 6),
        Text(
          '上次迁移或回滚在中途退出。BLINK 可依据 .blink/migration.json 清单幂等恢复到一致状态。',
          style: BlinkTypography.body(tokens, color: tokens.textSecondary),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const Key('migration_recover_btn'),
          onPressed: _ctrl.isBusy ? null : _ctrl.recoverIfNeeded,
          icon: const Icon(Icons.restore, size: 16),
          label: const Text('立即恢复'),
        ),
      ],
    ),
  );

  Widget _buildDryRunAndExecuteSection(
    BlinkColorTokens tokens,
    MigrationDryRunReport? report,
  ) => _SectionCard(
    key: const Key('migration_dry_run_card'),
    tokens: tokens,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '迁移演练报告（只读零改动）',
                style: BlinkTypography.sectionHeading(tokens),
              ),
            ),
            OutlinedButton.icon(
              key: const Key('migration_run_dry_run_btn'),
              onPressed: _ctrl.isBusy ? null : _ctrl.runDryRun,
              icon: const Icon(Icons.fact_check_outlined, size: 16),
              label: Text(report == null ? '开始演练' : '重新演练'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (report == null)
          Text(
            '点击“开始演练”预览即将生成的目录结构、预计文件数、改名与链接/私密改写明细；演练不会改动原数据文件夹中的任何文件。',
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          )
        else ...<Widget>[
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: <Widget>[
              _MetricChip(
                tokens: tokens,
                label: '小记',
                value: '${report.memoCount}',
              ),
              _MetricChip(
                tokens: tokens,
                label: '笔记',
                value: '${report.noteCount}',
              ),
              _MetricChip(
                tokens: tokens,
                label: '冲突副本',
                value: '${report.conflictCopyCount}',
              ),
              _MetricChip(
                tokens: tokens,
                label: '附件',
                value: '${report.attachmentCount}',
              ),
              _MetricChip(
                tokens: tokens,
                label: '回收站',
                value: '${report.totalGeneratedTrashedFiles}',
              ),
              _MetricChip(
                tokens: tokens,
                label: '改写链接',
                value: '${report.linksRewrittenCount}',
              ),
              _MetricChip(
                tokens: tokens,
                label: '补写 #private',
                value: '${report.privateTagAppendCount}',
              ),
              _MetricChip(
                tokens: tokens,
                label: '预计空间',
                value: BlinkMigrationController.formatByteSize(
                  report.estimatedBytesRequired,
                ),
              ),
            ],
          ),
          if (report.targetFolders.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            Text('目标目录清单', style: BlinkTypography.controlLabel(tokens)),
            const SizedBox(height: 4),
            Text(
              report.targetFolders.join(' · '),
              style: BlinkTypography.monoValue(tokens),
            ),
          ],
          if (report.renames.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            Text(
              '改名与重名去重（${report.renames.length} 项）',
              style: BlinkTypography.controlLabel(tokens),
            ),
            const SizedBox(height: 4),
            for (final item in report.renames.take(6))
              Text(
                '• ${item.originalLabel} → ${item.targetRelPath}（${item.reason}）',
                style: BlinkTypography.metaLabel(tokens),
              ),
          ],
          if (report.rewrites.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            Text(
              '链接 / 附件嵌入 / 私密标记改写（${report.rewrites.length} 项）',
              style: BlinkTypography.controlLabel(tokens),
            ),
            const SizedBox(height: 4),
            for (final rw in report.rewrites.take(6))
              Text(
                '• [${rw.kind}] ${rw.targetRelPath}: ${rw.before.isEmpty ? rw.after : '${rw.before} → ${rw.after}'}',
                style: BlinkTypography.metaLabel(tokens),
              ),
          ],
          if (report.warnings.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            for (final w in report.warnings)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      w.blocking
                          ? Icons.block_outlined
                          : Icons.warning_amber_rounded,
                      size: 16,
                      color: w.blocking ? tokens.statusErr : tokens.statusWarn,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '[${w.code}] ${w.message}',
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: w.blocking
                              ? tokens.statusErr
                              : tokens.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              FilledButton.icon(
                key: const Key('migration_start_btn'),
                onPressed: (_ctrl.isBusy || !report.canProceed)
                    ? null
                    : _confirmAndMigrate,
                icon: const Icon(Icons.drive_file_move_outlined, size: 16),
                label: const Text('确认执行迁移'),
              ),
              const SizedBox(width: 12),
              if (!report.canProceed)
                Text(
                  '存在阻断项，无法启动迁移',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.statusErr,
                  ),
                ),
            ],
          ),
        ],
      ],
    ),
  );

  Widget _buildRollbackSection(
    BlinkColorTokens tokens,
    VaultMigrationStatusSnapshot status,
  ) {
    final eligibility = status.rollbackEligibility;
    final canRollback = eligibility?.eligible ?? false;

    return _SectionCard(
      key: const Key('migration_rollback_card'),
      tokens: tokens,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '30 天内恢复到迁移前（回滚）',
            style: BlinkTypography.sectionHeading(tokens),
          ),
          const SizedBox(height: 6),
          Text(
            '仅限执行迁移的本机、30 天内且未与其他设备或云中继发生 format 2 同步时可用。回滚期间会保留所有迁移后新增与改动内容。',
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          ),
          if (eligibility != null) ...<Widget>[
            const SizedBox(height: 12),
            for (final gate in eligibility.gates)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      gate.passed
                          ? Icons.check_circle_outline
                          : Icons.cancel_outlined,
                      size: 16,
                      color: gate.passed ? tokens.statusOk : tokens.statusErr,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        gate.reason,
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: gate.passed
                              ? tokens.textSecondary
                              : tokens.statusErr,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
          const SizedBox(height: 12),
          OutlinedButton.icon(
            key: const Key('migration_rollback_btn'),
            onPressed: (_ctrl.isBusy || !canRollback)
                ? null
                : _confirmAndRollback,
            icon: const Icon(Icons.undo, size: 16),
            label: const Text('恢复到迁移前…'),
          ),
        ],
      ),
    );
  }

  Widget _buildLegacyCleanupSection(
    BlinkColorTokens tokens,
    VaultMigrationStatusSnapshot status,
  ) => _SectionCard(
    key: const Key('migration_legacy_cleanup_card'),
    tokens: tokens,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '迁移旧档清理（.blink/legacy/）',
          style: BlinkTypography.sectionHeading(tokens),
        ),
        const SizedBox(height: 6),
        Text(
          status.hasLegacyArchive
              ? '当前归档占用 ${BlinkMigrationController.formatByteSize(status.legacyArchiveBytes)}（含旧版 db/、index/、blobs/、mirror/）。BLINK 不会自动删除旧档，确认不再需要回滚后可手动清理。'
              : '未检测到 .blink/legacy/ 归档目录（已清理或非迁移库）。',
          style: BlinkTypography.body(tokens, color: tokens.textSecondary),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          key: const Key('migration_cleanup_legacy_btn'),
          onPressed: (_ctrl.isBusy || !status.hasLegacyArchive)
              ? null
              : _confirmAndCleanupLegacy,
          icon: const Icon(Icons.delete_outline, size: 16),
          label: const Text('清理迁移旧档…'),
        ),
      ],
    ),
  );

  Widget _buildBanner(
    BlinkColorTokens tokens, {
    required Key key,
    required String text,
    required Color color,
    required Color bgColor,
    required IconData icon,
  }) => Container(
    key: key,
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
    decoration: BoxDecoration(
      color: bgColor,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: color.withValues(alpha: 0.35)),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 8),
        Expanded(
          child: Text(text, style: BlinkTypography.body(tokens, color: color)),
        ),
      ],
    ),
  );
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.tokens, required this.child, super.key});

  final BlinkColorTokens tokens;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: tokens.canvas,
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: tokens.borderHairline),
    ),
    child: child,
  );
}

class _MetricChip extends StatelessWidget {
  const _MetricChip({
    required this.tokens,
    required this.label,
    required this.value,
  });

  final BlinkColorTokens tokens;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(
      color: tokens.sidebar,
      borderRadius: BorderRadius.circular(6),
      border: Border.all(color: tokens.borderHairline),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text('$label ', style: BlinkTypography.metaLabel(tokens)),
        Text(value, style: BlinkTypography.metaValue(tokens, tabular: true)),
      ],
    ),
  );
}
