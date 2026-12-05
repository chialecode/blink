import 'dart:async';
import 'dart:convert';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/external_changes_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/external_modify_banner.dart';

/// Opens the per-file Version History dialog (`历史版本`) for a format 2 file
/// (`docs/design/file-vault.md` §6, `docs/ui.md` §4.5).
Future<void> showBlinkFileHistoryDialog({
  required BuildContext context,
  required BlinkWorkspaceController workspace,
  required VaultFileRecord file,
  VoidCallback? onRestored,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) {
      final tokens = BlinkColorTokens.of(dialogContext);
      final viewport = MediaQuery.sizeOf(dialogContext);
      final maxWidth = viewport.width >= 960 ? 880.0 : viewport.width - 24;
      final maxHeight = viewport.height * 0.84;
      return Dialog(
        key: const Key('file_history_dialog'),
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
          child: BlinkFileHistoryPanel(
            workspace: workspace,
            file: file,
            onRestored: onRestored,
            onClose: () => Navigator.of(dialogContext).pop(),
          ),
        ),
      );
    },
  );
}

enum _HistoryViewMode { diffVsCurrent, fullSnapshot }

/// Per-file version history viewer & append-only restorer.
///
/// Displays timestamp, origin (`应用`/`外部`/`同步`/`迁移`), and byte size for
/// every revision in `file_revisions`, computes line-level diffs against the
/// active disk version, and restores any textual snapshot by writing a NEW
/// revision without deleting any prior history.
class BlinkFileHistoryPanel extends StatefulWidget {
  const BlinkFileHistoryPanel({
    required this.workspace,
    required this.file,
    this.onRestored,
    this.onClose,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final VaultFileRecord file;
  final VoidCallback? onRestored;
  final VoidCallback? onClose;

  @override
  State<BlinkFileHistoryPanel> createState() => _BlinkFileHistoryPanelState();
}

class _BlinkFileHistoryPanelState extends State<BlinkFileHistoryPanel> {
  List<FileRevision> _revisions = const <FileRevision>[];
  int? _selectedRevisionId;
  String? _currentDiskText;
  String? _currentDiskSha;
  String? _selectedSnapshotText;
  bool _loadingSnapshot = false;
  bool _restoring = false;
  String? _errorText;
  String? _noticeText;
  _HistoryViewMode _viewMode = _HistoryViewMode.diffVsCurrent;
  int _loadEpoch = 0;

  FileVault? get _vault => widget.workspace.fileVault;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_reloadHistory());
      }
    });
  }

  @override
  void didUpdateWidget(covariant BlinkFileHistoryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file.fileId != widget.file.fileId ||
        !identical(oldWidget.workspace, widget.workspace)) {
      _selectedRevisionId = null;
      _noticeText = null;
      _errorText = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_reloadHistory());
        }
      });
    }
  }

  Future<void> _reloadHistory({bool keepSelection = false}) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      if (mounted) {
        setState(() {
          _revisions = const <FileRevision>[];
          _errorText = '数据文件夹未就绪，无法读取历史版本。';
        });
      }
      return;
    }

    final latestRecord = active.index.byId(widget.file.fileId) ?? widget.file;
    final revs = active.history.listRevisions(widget.file.fileId);

    String? diskText;
    final diskFile = active.layout.fileOf(latestRecord.osRelPath);
    if (latestRecord.kind.isTextual && diskFile.existsSync()) {
      try {
        diskText = await diskFile.readAsString();
      } catch (_) {}
    }

    int? nextSelectedId;
    if (keepSelection &&
        _selectedRevisionId != null &&
        revs.any((r) => r.revisionId == _selectedRevisionId)) {
      nextSelectedId = _selectedRevisionId;
    } else if (revs.length >= 2) {
      // Pre-select the most recent previous version when available so a
      // meaningful diff is immediately visible.
      nextSelectedId = revs[1].revisionId;
    } else if (revs.isNotEmpty) {
      nextSelectedId = revs.first.revisionId;
    }

    if (!mounted) {
      return;
    }
    setState(() {
      _revisions = revs;
      _currentDiskText = diskText;
      _currentDiskSha = latestRecord.contentSha256;
      _selectedRevisionId = nextSelectedId;
      _errorText = null;
    });

    final selected = _selectedRevision;
    if (selected != null) {
      await _loadRevisionSnapshot(selected);
    }
  }

  FileRevision? get _selectedRevision {
    final id = _selectedRevisionId;
    if (id == null) {
      return null;
    }
    for (final rev in _revisions) {
      if (rev.revisionId == id) {
        return rev;
      }
    }
    return null;
  }

  Future<void> _loadRevisionSnapshot(FileRevision revision) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final epoch = ++_loadEpoch;
    if (!revision.hasContent) {
      if (mounted) {
        setState(() {
          _selectedSnapshotText = null;
          _loadingSnapshot = false;
        });
      }
      return;
    }
    if (mounted) {
      setState(() => _loadingSnapshot = true);
    }
    final bytes = await active.history.readContent(revision.sha256);
    if (!mounted || epoch != _loadEpoch) {
      return;
    }
    String? decoded;
    if (bytes != null) {
      try {
        decoded = utf8.decode(bytes);
      } catch (_) {
        decoded = utf8.decode(bytes, allowMalformed: true);
      }
    }
    setState(() {
      _selectedSnapshotText = decoded;
      _loadingSnapshot = false;
    });
  }

  Future<void> _restoreSelectedRevision() async {
    final active = _vault;
    final revision = _selectedRevision;
    if (active == null || !active.isOpen || revision == null || _restoring) {
      return;
    }
    setState(() {
      _restoring = true;
      _errorText = null;
      _noticeText = null;
    });
    try {
      try {
        await widget.workspace.flushPendingDrafts();
      } catch (_) {}
      await VaultHistoryMaintenanceService.restoreRevision(
        vault: active,
        file: widget.file,
        revision: revision,
        fileWorkspace: widget.workspace.fileWorkspace,
      );
      if (!mounted) {
        return;
      }
      widget.onRestored?.call();
      widget.workspace.fileWorkspace.showToast('已恢复此历史版本（写入新版本，原有历史完整保留）。');
      await _reloadHistory(keepSelection: false);
      if (mounted) {
        setState(() {
          _noticeText = '已将所选历史版本写入为最新内容，原有历史版本完整保留。';
        });
      }
    } on BlinkException catch (error) {
      if (mounted) {
        setState(() => _errorText = error.message);
      }
    } catch (error) {
      if (mounted) {
        setState(() => _errorText = '恢复失败：$error');
      }
    } finally {
      if (mounted) {
        setState(() => _restoring = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final selected = _selectedRevision;

    return Column(
      key: const Key('file_history_panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 12, 10, 12),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.history_rounded,
                size: 19,
                color: tokens.accentPrimary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '历史版本（共 ${_revisions.length} 个版本）',
                      style: BlinkTypography.sectionHeading(tokens),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.file.osRelPath,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.monoValue(tokens)
                          .copyWith(fontSize: 12, color: tokens.textSecondary),
                    ),
                  ],
                ),
              ),
              if (widget.onClose != null)
                IconButton(
                  key: const Key('file_history_close_button'),
                  tooltip: '关闭',
                  onPressed: widget.onClose,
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
        if (_errorText != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            color: tokens.statusErrSubtle,
            child: Text(
              _errorText!,
              style: BlinkTypography.metaLabel(tokens, color: tokens.statusErr),
            ),
          ),
        if (_noticeText != null)
          Container(
            key: const Key('file_history_restore_notice'),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            color: tokens.statusOkSubtle,
            child: Text(
              _noticeText!,
              style: BlinkTypography.metaLabel(tokens, color: tokens.statusOk),
            ),
          ),
        Expanded(
          child: _revisions.isEmpty
              ? Center(
                  child: Text(
                    '该文件暂无历史版本记录。',
                    style: BlinkTypography.body(
                      tokens,
                      color: tokens.textMuted,
                    ),
                  ),
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final wide = constraints.maxWidth >= 660;
                    final listPane = _buildRevisionList(tokens);
                    final detailPane = _buildRevisionDetail(tokens, selected);
                    if (wide) {
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          SizedBox(
                            width: 260,
                            child: ColoredBox(
                              color: tokens.sidebar,
                              child: listPane,
                            ),
                          ),
                          VerticalDivider(
                            width: 1,
                            thickness: 1,
                            color: tokens.borderHairline,
                          ),
                          Expanded(child: detailPane),
                        ],
                      );
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        SizedBox(
                          height: 180,
                          child: ColoredBox(
                            color: tokens.sidebar,
                            child: listPane,
                          ),
                        ),
                        Divider(height: 1, color: tokens.borderHairline),
                        Expanded(child: detailPane),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildRevisionList(BlinkColorTokens tokens) {
    return ListView.separated(
      key: const Key('file_history_list'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: _revisions.length,
      separatorBuilder: (_, _) =>
          Divider(height: 1, color: tokens.borderHairline),
      itemBuilder: (context, index) {
        final rev = _revisions[index];
        final isSelected = rev.revisionId == _selectedRevisionId;
        final isCurrent = index == 0 && rev.sha256 == _currentDiskSha;
        final originMeta = _originBadge(tokens, rev.origin);

        return InkWell(
          key: Key('file_history_rev_${rev.revisionId}'),
          onTap: () {
            setState(() => _selectedRevisionId = rev.revisionId);
            unawaited(_loadRevisionSnapshot(rev));
          },
          child: Container(
            color: isSelected ? tokens.accentSubtle : Colors.transparent,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        _formatLocalDateTime(rev.seenAtUtc),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BlinkTypography.controlLabel(tokens).copyWith(
                          fontSize: 12.5,
                          fontFeatures: BlinkTypography.tabularFigures,
                        ),
                      ),
                    ),
                    if (isCurrent)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.statusOkSubtle,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          '当前',
                          style: BlinkTypography.badge(color: tokens.statusOk)
                              .copyWith(fontSize: 10.5),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: <Widget>[
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: originMeta.bg,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        originMeta.label,
                        style: BlinkTypography.badge(color: originMeta.fg)
                            .copyWith(fontSize: 10.5),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      formatByteSize(rev.byteSize),
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildRevisionDetail(BlinkColorTokens tokens, FileRevision? selected) {
    if (selected == null) {
      return Center(
        child: Text(
          '在左侧选择一个历史版本查看详情',
          style: BlinkTypography.body(tokens, color: tokens.textMuted),
        ),
      );
    }

    final isSameAsDisk =
        selected.hasContent &&
        _selectedSnapshotText != null &&
        _currentDiskText != null &&
        _selectedSnapshotText == _currentDiskText;
    final canRestore =
        !_restoring &&
        selected.hasContent &&
        _selectedSnapshotText != null &&
        !isSameAsDisk;

    return Column(
      key: const Key('file_history_detail'),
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
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '${_formatLocalDateTime(selected.seenAtUtc)} · 来源：${originLabel(selected.origin)} · ${formatByteSize(selected.byteSize)}',
                    style: BlinkTypography.controlLabel(tokens).copyWith(
                      fontSize: 13,
                      fontFeatures: BlinkTypography.tabularFigures,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '恢复将写入一个新版本，不会删除任何已有历史记录',
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textMuted,
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  if (selected.hasContent)
                    SegmentedButton<_HistoryViewMode>(
                      showSelectedIcon: false,
                      style: SegmentedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      segments: const <ButtonSegment<_HistoryViewMode>>[
                        ButtonSegment<_HistoryViewMode>(
                          value: _HistoryViewMode.diffVsCurrent,
                          label: Text('与当前差异'),
                        ),
                        ButtonSegment<_HistoryViewMode>(
                          value: _HistoryViewMode.fullSnapshot,
                          label: Text('历史全文'),
                        ),
                      ],
                      selected: <_HistoryViewMode>{_viewMode},
                      onSelectionChanged: (next) {
                        if (next.isNotEmpty) {
                          setState(() => _viewMode = next.first);
                        }
                      },
                    ),
                  FilledButton(
                    key: const Key('file_history_restore_button'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: canRestore
                        ? () => unawaited(_restoreSelectedRevision())
                        : null,
                    child: Text(_restoring ? '正在恢复…' : '恢复此版本'),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(child: _buildSnapshotContent(tokens, selected)),
      ],
    );
  }

  Widget _buildSnapshotContent(BlinkColorTokens tokens, FileRevision selected) {
    if (!selected.hasContent) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '非文本文件仅记录版本时间、来源、大小与内容指纹（${selected.sha256.substring(0, 12)}…），不重复保存二进制副本。',
            textAlign: TextAlign.center,
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          ),
        ),
      );
    }
    if (_loadingSnapshot) {
      return Center(
        child: Text(
          '正在加载历史版本内容…',
          style: BlinkTypography.body(tokens, color: tokens.textMuted),
        ),
      );
    }
    final snapshot = _selectedSnapshotText;
    if (snapshot == null) {
      return Center(
        child: Text(
          '该历史版本的正文内容在磁盘上已不可用。',
          style: BlinkTypography.body(tokens, color: tokens.statusWarn),
        ),
      );
    }
    if (_viewMode == _HistoryViewMode.fullSnapshot) {
      return SingleChildScrollView(
        key: const Key('file_history_full_snapshot_view'),
        padding: const EdgeInsets.all(16),
        child: SelectableText(
          snapshot,
          style: BlinkTypography.codeBlock(tokens),
        ),
      );
    }
    final diff = computeLineDiff(_currentDiskText ?? '', snapshot);
    return BlinkLineDiffView(diff: diff, emptyMessage: '所选历史版本与当前磁盘内容一致。');
  }

  /// Plain-Chinese label for [RevisionOrigin] (`应用`/`外部`/`同步`/`迁移`).
  static String originLabel(RevisionOrigin origin) {
    return switch (origin) {
      RevisionOrigin.app => '应用',
      RevisionOrigin.external => '外部',
      RevisionOrigin.sync => '同步',
      RevisionOrigin.migration => '迁移',
    };
  }

  static ({String label, Color fg, Color bg}) _originBadge(
    BlinkColorTokens tokens,
    RevisionOrigin origin,
  ) {
    return switch (origin) {
      RevisionOrigin.app => (
        label: '应用',
        fg: tokens.accentPrimary,
        bg: tokens.accentSubtle,
      ),
      RevisionOrigin.external => (
        label: '外部',
        fg: tokens.statusWarn,
        bg: tokens.statusWarnSubtle,
      ),
      RevisionOrigin.sync => (
        label: '同步',
        fg: tokens.statusOk,
        bg: tokens.statusOkSubtle,
      ),
      RevisionOrigin.migration => (
        label: '迁移',
        fg: tokens.textSecondary,
        bg: tokens.sidebar,
      ),
    };
  }

  static String _formatLocalDateTime(DateTime utc) {
    final local = utc.toLocal();
    final y = local.year.toString().padLeft(4, '0');
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final ss = local.second.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm:$ss';
  }
}
