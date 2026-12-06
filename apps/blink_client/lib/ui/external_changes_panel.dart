import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/external_changes_controller.dart';
import 'package:blink_client/ui/external_modify_banner.dart';

/// Opens the External Changes Review dialog (`外部改动审阅`) for a format 2
/// file-native vault (`docs/design/file-vault.md` §6, §8; `docs/ui.md` §4.5).
Future<void> showBlinkExternalChangesDialog({
  required BuildContext context,
  required BlinkExternalChangesController controller,
  ValueChanged<String>? onOpenFile,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) {
      final tokens = BlinkColorTokens.of(dialogContext);
      final viewport = MediaQuery.sizeOf(dialogContext);
      final maxWidth = viewport.width >= 960 ? 900.0 : viewport.width - 24;
      final maxHeight = viewport.height * 0.86;
      return Dialog(
        key: const Key('external_changes_dialog'),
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
          child: BlinkExternalChangesPanel(
            controller: controller,
            onOpenFile: (fileId) {
              Navigator.of(dialogContext).pop();
              onOpenFile?.call(fileId);
            },
            onClose: () => Navigator.of(dialogContext).pop(),
          ),
        ),
      );
    },
  );
}

/// Interactive review workbench for external additions, modifications, renames,
/// deletions, pending bulk external delete batches, and sticky-privacy
/// downgrade review events.
class BlinkExternalChangesPanel extends StatefulWidget {
  const BlinkExternalChangesPanel({
    required this.controller,
    this.onOpenFile,
    this.onClose,
    super.key,
  });

  final BlinkExternalChangesController controller;
  final ValueChanged<String>? onOpenFile;
  final VoidCallback? onClose;

  @override
  State<BlinkExternalChangesPanel> createState() =>
      _BlinkExternalChangesPanelState();
}

class _BlinkExternalChangesPanelState extends State<BlinkExternalChangesPanel> {
  String? _selectedChangeId;
  String? _inFlightChangeId;
  ExternalChangeDiffPreview? _loadedPreview;
  bool _loadingPreview = false;
  int _previewEpoch = 0;

  BlinkExternalChangesController get _ctrl => widget.controller;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onControllerChanged);
    final items = _ctrl.fileChanges;
    if (items.isNotEmpty) {
      _selectedChangeId = items.first.id;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      _ctrl.refreshFromVault();
      _syncSelectionAndLoad();
    });
  }

  @override
  void didUpdateWidget(covariant BlinkExternalChangesPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _selectedChangeId = null;
      _inFlightChangeId = null;
      _loadedPreview = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        _syncSelectionAndLoad();
      });
    }
  }

  @override
  void dispose() {
    _ctrl.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) {
      return;
    }
    _syncSelectionAndLoad();
  }

  void _syncSelectionAndLoad() {
    final items = _ctrl.fileChanges;
    if (items.isEmpty) {
      if (_selectedChangeId != null ||
          _loadedPreview != null ||
          _inFlightChangeId != null) {
        setState(() {
          _selectedChangeId = null;
          _inFlightChangeId = null;
          _loadedPreview = null;
          _loadingPreview = false;
        });
      }
      return;
    }
    ExternalFileChangeItem? target;
    if (_selectedChangeId != null) {
      for (final item in items) {
        if (item.id == _selectedChangeId) {
          target = item;
          break;
        }
      }
    }
    target ??= items.first;
    final alreadyLoaded =
        _loadedPreview != null && _loadedPreview!.item == target;
    final alreadyLoading = _inFlightChangeId == target.id;
    final needsReload =
        _selectedChangeId != target.id || (!alreadyLoaded && !alreadyLoading);
    if (needsReload) {
      _selectedChangeId = target.id;
      _inFlightChangeId = target.id;
      unawaited(_loadPreview(target));
    }
  }

  Future<void> _loadPreview(ExternalFileChangeItem item) async {
    final epoch = ++_previewEpoch;
    if (mounted) {
      setState(() => _loadingPreview = true);
    }
    final preview = await _ctrl.loadDiffPreview(item);
    if (!mounted || epoch != _previewEpoch) {
      return;
    }
    setState(() {
      _inFlightChangeId = null;
      _loadedPreview = preview;
      _loadingPreview = false;
    });
  }

  Future<void> _confirmAndKeepPrivate(ExternalPrivacyReviewItem item) async {
    if (!item.isMarkdown) {
      await _ctrl.keepPrivateAndRestoreMarker(item);
      return;
    }
    final tokens = BlinkColorTokens.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          key: const Key('privacy_writeback_confirm_dialog'),
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          title: Text(
            '确认保持私密并写回 #private？',
            style: BlinkTypography.sectionHeading(tokens),
          ),
          content: Text(
            '将在文件 “${item.displayPath}” 末尾重新追加独立的 #private 标签，使文件自身重新携带私密标记（原历史版本完整保留）。',
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('privacy_writeback_confirm_button'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认写回'),
            ),
          ],
        );
      },
    );
    if (confirmed == true && mounted) {
      await _ctrl.keepPrivateAndRestoreMarker(item);
    }
  }

  Future<void> _confirmBulkDelete(PendingBulkDeleteBatch batch) async {
    final tokens = BlinkColorTokens.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          key: const Key('bulk_delete_confirm_dialog'),
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          title: Text(
            '确认外部删除这 ${batch.items.length} 个文件？',
            style: BlinkTypography.sectionHeading(tokens),
          ),
          content: Text(
            '确认后将把这些文件标记为已删除并更新索引与同步状态。文本文件的历史版本仍保留在版本历史中。',
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('bulk_delete_confirm_dialog_ok'),
              style: FilledButton.styleFrom(backgroundColor: tokens.statusErr),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认删除'),
            ),
          ],
        );
      },
    );
    if (confirmed == true && mounted) {
      await _ctrl.confirmBulkDeleteBatch(batch.batchId);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return ListenableBuilder(
      listenable: _ctrl,
      builder: (context, _) {
        final changes = _ctrl.fileChanges;
        final batches = _ctrl.bulkDeleteBatches;
        final privacyReviews = _ctrl.privacyReviews;
        final unreadTotal = _ctrl.unreadCount;

        return Column(
          key: const Key('external_changes_panel'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildHeader(
              tokens,
              unreadTotal,
              hasFileChanges: changes.isNotEmpty,
            ),
            Divider(height: 1, color: tokens.borderHairline),
            if (privacyReviews.isNotEmpty) ...<Widget>[
              _buildPrivacyReviewsSection(tokens, privacyReviews),
              Divider(height: 1, color: tokens.borderHairline),
            ],
            if (batches.isNotEmpty) ...<Widget>[
              _buildBulkDeletesSection(tokens, batches),
              Divider(height: 1, color: tokens.borderHairline),
            ],
            Expanded(
              child: changes.isEmpty
                  ? _buildEmptyChangesState(
                      tokens,
                      hasOtherPending:
                          privacyReviews.isNotEmpty || batches.isNotEmpty,
                    )
                  : _buildFileChangesWorkbench(tokens, changes),
            ),
          ],
        );
      },
    );
  }

  Widget _buildHeader(
    BlinkColorTokens tokens,
    int unreadTotal, {
    required bool hasFileChanges,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 12, 10, 12),
      child: Row(
        children: <Widget>[
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: unreadTotal > 0 ? tokens.statusWarn : tokens.statusOk,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    '外部改动审阅',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BlinkTypography.sectionHeading(tokens),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  key: const Key('external_changes_header_count'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: unreadTotal > 0
                        ? tokens.statusWarnSubtle
                        : tokens.sidebar,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: unreadTotal > 0
                          ? tokens.statusWarn.withValues(alpha: 0.45)
                          : tokens.borderHairline,
                    ),
                  ),
                  child: Text(
                    '$unreadTotal 项待处理',
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: unreadTotal > 0
                          ? tokens.statusWarn
                          : tokens.textSecondary,
                    ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                  ),
                ),
              ],
            ),
          ),
          TextButton.icon(
            key: const Key('external_changes_rescan_button'),
            onPressed: _ctrl.isBusy ? null : () => unawaited(_ctrl.scanNow()),
            icon: const Icon(Icons.refresh_rounded, size: 16),
            label: const Text('重新扫描'),
          ),
          const SizedBox(width: 4),
          OutlinedButton(
            key: const Key('external_changes_undo_all_button'),
            onPressed: (_ctrl.isBusy || !hasFileChanges)
                ? null
                : () => unawaited(_ctrl.undoBatch()),
            child: const Text('全部撤销'),
          ),
          const SizedBox(width: 6),
          OutlinedButton(
            key: const Key('external_changes_mark_all_read_button'),
            onPressed: (_ctrl.isBusy || !hasFileChanges)
                ? null
                : _ctrl.markAllFileChangesRead,
            child: const Text('全部标记已阅'),
          ),
          if (widget.onClose != null) ...<Widget>[
            const SizedBox(width: 4),
            IconButton(
              key: const Key('external_changes_close_button'),
              tooltip: '关闭',
              onPressed: widget.onClose,
              icon: Icon(
                Icons.close_rounded,
                size: 18,
                color: tokens.textSecondary,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPrivacyReviewsSection(
    BlinkColorTokens tokens,
    List<ExternalPrivacyReviewItem> reviews,
  ) {
    return Container(
      key: const Key('external_privacy_reviews_section'),
      color: tokens.privacySubtle,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.lock_outline_rounded,
                size: 16,
                color: tokens.privacyPrivate,
              ),
              const SizedBox(width: 6),
              Text(
                '私密粘滞防外部降级确认（${reviews.length}）',
                style: BlinkTypography.controlLabel(tokens)
                    .copyWith(color: tokens.privacyPrivate),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 160),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: reviews.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (context, index) {
                final item = reviews[index];
                return Container(
                  key: Key('privacy_review_card_${item.event.fileId}'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.canvas,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: tokens.privacyPrivate.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              item.displayPath,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: BlinkTypography.controlLabel(tokens),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${_privacyReasonLabel(item.event.reason)} · 当前仍保持私密保护',
                              style: BlinkTypography.metaLabel(
                                tokens,
                                color: tokens.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        key: Key(
                          'privacy_review_downgrade_${item.event.fileId}',
                        ),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: _ctrl.isBusy
                            ? null
                            : () =>
                                  unawaited(_ctrl.downgradePrivacyReview(item)),
                        child: const Text('取消私密'),
                      ),
                      const SizedBox(width: 6),
                      FilledButton(
                        key: Key('privacy_review_keep_${item.event.fileId}'),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: _ctrl.isBusy
                            ? null
                            : () => unawaited(_confirmAndKeepPrivate(item)),
                        child: Text(item.isMarkdown ? '保持私密并写回标记' : '保持私密'),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBulkDeletesSection(
    BlinkColorTokens tokens,
    List<PendingBulkDeleteBatch> batches,
  ) {
    return Container(
      key: const Key('external_bulk_deletes_section'),
      color: tokens.statusErrSubtle,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (var i = 0; i < batches.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(height: 8),
            _buildBulkDeleteBatchCard(tokens, batches[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildBulkDeleteBatchCard(
    BlinkColorTokens tokens,
    PendingBulkDeleteBatch batch,
  ) {
    final previewPaths = batch.items.take(5).map((e) => e.osRelPath).join('、');
    final suffix = batch.items.length > 5
        ? ' 等共 ${batch.items.length} 个文件'
        : '';

    return Container(
      key: Key('bulk_delete_batch_${batch.batchId}'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: tokens.canvas,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: tokens.statusErr.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.warning_amber_rounded,
                size: 16,
                color: tokens.statusErr,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '检测到批量外部删除（${batch.items.length} 个文件待确认）',
                  style: BlinkTypography.controlLabel(tokens)
                      .copyWith(color: tokens.statusErr),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '确认前不会同步删除或清理索引：$previewPaths$suffix',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: BlinkTypography.metaLabel(
              tokens,
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              FilledButton(
                key: Key('bulk_delete_restore_${batch.batchId}'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: _ctrl.isBusy
                    ? null
                    : () => unawaited(
                        _ctrl.restoreBulkDeleteBatchFromHistory(batch.batchId),
                      ),
                child: const Text('从历史恢复文本文件'),
              ),
              OutlinedButton(
                key: Key('bulk_delete_cancel_${batch.batchId}'),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: _ctrl.isBusy
                    ? null
                    : () =>
                          unawaited(_ctrl.cancelBulkDeleteBatch(batch.batchId)),
                child: const Text('暂不确认'),
              ),
              OutlinedButton(
                key: Key('bulk_delete_confirm_${batch.batchId}'),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: tokens.statusErr,
                  side: BorderSide(color: tokens.statusErr),
                ),
                onPressed: _ctrl.isBusy
                    ? null
                    : () => unawaited(_confirmBulkDelete(batch)),
                child: const Text('确认外部删除'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildFileChangesWorkbench(
    BlinkColorTokens tokens,
    List<ExternalFileChangeItem> changes,
  ) {
    final selectedItem =
        changes.where((c) => c.id == _selectedChangeId).firstOrNull ??
        changes.first;

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 660;
        final listPane = _buildChangesList(tokens, changes, selectedItem);
        final diffPane = _buildChangeDiffDetail(tokens, selectedItem);

        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              SizedBox(
                width: 300,
                child: ColoredBox(color: tokens.sidebar, child: listPane),
              ),
              VerticalDivider(
                width: 1,
                thickness: 1,
                color: tokens.borderHairline,
              ),
              Expanded(child: diffPane),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SizedBox(
              height: 200,
              child: ColoredBox(color: tokens.sidebar, child: listPane),
            ),
            Divider(height: 1, color: tokens.borderHairline),
            Expanded(child: diffPane),
          ],
        );
      },
    );
  }

  Widget _buildChangesList(
    BlinkColorTokens tokens,
    List<ExternalFileChangeItem> changes,
    ExternalFileChangeItem selectedItem,
  ) {
    return ListView.separated(
      key: const Key('external_changes_list'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: changes.length,
      separatorBuilder: (_, _) =>
          Divider(height: 1, color: tokens.borderHairline),
      itemBuilder: (context, index) {
        final item = changes[index];
        final isSelected = item.id == selectedItem.id;
        final badge = _kindBadgeInfo(tokens, item.kind);

        return InkWell(
          key: Key('external_change_row_${item.fileId}'),
          onTap: () {
            setState(() => _selectedChangeId = item.id);
            unawaited(_loadPreview(item));
          },
          child: Container(
            color: isSelected ? tokens.accentSubtle : Colors.transparent,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: badge.bg,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        badge.label,
                        style: BlinkTypography.badge(color: badge.fg)
                            .copyWith(fontSize: 11),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        item.osRelPath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BlinkTypography.controlLabel(tokens)
                            .copyWith(fontSize: 13),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        item.kind == ExternalChangeKind.moved &&
                                item.previousOsRelPath != null
                            ? '原路径：${item.previousOsRelPath}'
                            : _formatTime(item.detectedAtUtc),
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
                    TextButton(
                      key: Key('external_change_undo_${item.fileId}'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(0, 24),
                      ),
                      onPressed: _ctrl.isBusy
                          ? null
                          : () => unawaited(_ctrl.undoChange(item)),
                      child: const Text('撤销'),
                    ),
                    TextButton(
                      key: Key('external_change_mark_read_${item.fileId}'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(0, 24),
                      ),
                      onPressed: _ctrl.isBusy
                          ? null
                          : () => _ctrl.markRead(item.id),
                      child: const Text('已阅'),
                    ),
                  ],
                ),
                if (item.folderNoteMismatch != null) ...<Widget>[
                  const SizedBox(height: 6),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      key: Key(
                        'external_change_sync_folder_note_${item.fileId}',
                      ),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        minimumSize: const Size(0, 26),
                      ),
                      onPressed: _ctrl.isBusy
                          ? null
                          : () => unawaited(_ctrl.syncFolderNoteRename(item)),
                      icon: const Icon(
                        Icons.drive_file_rename_outline_rounded,
                        size: 14,
                      ),
                      label: const Text('同步改名文件夹笔记'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildChangeDiffDetail(
    BlinkColorTokens tokens,
    ExternalFileChangeItem item,
  ) {
    final badge = _kindBadgeInfo(tokens, item.kind);
    final preview = _loadedPreview != null && _loadedPreview!.item.id == item.id
        ? _loadedPreview
        : null;
    final undoLabel = switch (item.kind) {
      ExternalChangeKind.added => '移入回收站（撤销）',
      ExternalChangeKind.modified => '恢复上一版本（撤销）',
      ExternalChangeKind.moved => '恢复原路径（撤销）',
      ExternalChangeKind.deleted => '从历史恢复（撤销）',
    };

    return Column(
      key: const Key('external_change_diff_pane'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Container(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          decoration: BoxDecoration(
            color: tokens.canvas,
            border: Border(
              bottom: BorderSide(color: tokens.borderHairline, width: 1),
            ),
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: <Widget>[
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: badge.bg,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          badge.label,
                          style: BlinkTypography.badge(color: badge.fg)
                              .copyWith(fontSize: 11),
                        ),
                      ),
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 320),
                        child: Text(
                          item.osRelPath,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: BlinkTypography.controlLabel(tokens),
                        ),
                      ),
                    ],
                  ),
                  if (preview?.diff != null) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      '+${preview!.diff!.addedCount} 行 / -${preview.diff!.removedCount} 行',
                      style: BlinkTypography.metaLabel(
                        tokens,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                  ],
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: <Widget>[
                  if (item.folderNoteMismatch != null)
                    FilledButton.icon(
                      key: const Key('external_change_detail_sync_folder_note'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: _ctrl.isBusy
                          ? null
                          : () => unawaited(_ctrl.syncFolderNoteRename(item)),
                      icon: const Icon(
                        Icons.drive_file_rename_outline_rounded,
                        size: 15,
                      ),
                      label: const Text('同步改名文件夹笔记'),
                    ),
                  if (item.kind != ExternalChangeKind.deleted &&
                      widget.onOpenFile != null)
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () => widget.onOpenFile!(item.fileId),
                      child: const Text('打开文件'),
                    ),
                  OutlinedButton(
                    key: const Key('external_change_detail_mark_read'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: _ctrl.isBusy
                        ? null
                        : () => _ctrl.markRead(item.id),
                    child: const Text('标记已阅'),
                  ),
                  FilledButton(
                    key: const Key('external_change_detail_undo'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: _ctrl.isBusy
                        ? null
                        : () => unawaited(_ctrl.undoChange(item)),
                    child: Text(undoLabel),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: _loadingPreview && preview == null
              ? Center(
                  child: Text(
                    '正在加载差异预览…',
                    style: BlinkTypography.body(
                      tokens,
                      color: tokens.textMuted,
                    ),
                  ),
                )
              : preview?.diff != null
              ? BlinkLineDiffView(diff: preview!.diff!)
              : Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      preview?.summaryMessage ?? '暂无可预览的文本差异。',
                      textAlign: TextAlign.center,
                      style: BlinkTypography.body(
                        tokens,
                        color: tokens.textSecondary,
                      ),
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  Widget _buildEmptyChangesState(
    BlinkColorTokens tokens, {
    required bool hasOtherPending,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.check_circle_outline_rounded,
              size: 36,
              color: tokens.statusOk,
            ),
            const SizedBox(height: 10),
            Text(
              hasOtherPending ? '暂无其他文件改动，请先处理上方待确认项' : '当前没有未读的外部改动',
              style: BlinkTypography.controlLabel(tokens)
                  .copyWith(color: tokens.textSecondary),
            ),
            const SizedBox(height: 6),
            Text(
              '外部程序或编码代理修改文本文件后，所有变更都会进入版本历史并汇集于此供你审阅或一键撤销。',
              textAlign: TextAlign.center,
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
          ],
        ),
      ),
    );
  }

  static ({String label, Color fg, Color bg}) _kindBadgeInfo(
    BlinkColorTokens tokens,
    ExternalChangeKind kind,
  ) {
    return switch (kind) {
      ExternalChangeKind.added => (
        label: '新建',
        fg: tokens.statusOk,
        bg: tokens.statusOkSubtle,
      ),
      ExternalChangeKind.modified => (
        label: '修改',
        fg: tokens.statusWarn,
        bg: tokens.statusWarnSubtle,
      ),
      ExternalChangeKind.moved => (
        label: '改名/移动',
        fg: tokens.accentPrimary,
        bg: tokens.accentSubtle,
      ),
      ExternalChangeKind.deleted => (
        label: '删除',
        fg: tokens.statusErr,
        bg: tokens.statusErrSubtle,
      ),
    };
  }

  static String _privacyReasonLabel(PrivacyReviewReason reason) {
    return switch (reason) {
      PrivacyReviewReason.tagRemoved => '外部改动移除了正文中的 #private 标签',
      PrivacyReviewReason.movedOutOfPrivateFolder => '文件被外部移出了私密文件夹',
      PrivacyReviewReason.privateMarkerRemoved => '所在文件夹的私密标记被外部移除',
      PrivacyReviewReason.unreferencedByPrivate => '不再被任何私密笔记引用',
    };
  }

  static String _formatTime(DateTime utc) {
    final local = utc.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final ss = local.second.toString().padLeft(2, '0');
    return '$hh:$mm:$ss';
  }
}
