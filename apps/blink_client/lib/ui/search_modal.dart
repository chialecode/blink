import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_explorer_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/search_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';

/// Live full-text search modal opened via `Ctrl+K` or the rail search button.
class BlinkSearchModal extends StatefulWidget {
  const BlinkSearchModal({
    required this.controller,
    required this.onClose,
    this.workspace,
    this.onSelectHit,
    this.onSelectFileHit,
    super.key,
  }) : assert(
         workspace != null || onSelectHit != null || onSelectFileHit != null,
         'Either workspace or onSelectHit/onSelectFileHit must be provided.',
       );

  final BlinkSearchController controller;
  final BlinkWorkspaceController? workspace;
  final ValueChanged<FtsSearchHit>? onSelectHit;
  final ValueChanged<FileSearchHit>? onSelectFileHit;
  final VoidCallback onClose;

  @override
  State<BlinkSearchModal> createState() => _BlinkSearchModalState();
}

class _BlinkSearchModalState extends State<BlinkSearchModal> {
  late final TextEditingController _inputController = TextEditingController(
    text: widget.controller.query,
  );
  final FocusNode _focusNode = FocusNode();
  final Map<String, EntryKind> _entryKindCache = <String, EntryKind>{};
  final Set<String> _resolvingIds = <String>{};

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_resolveHitKinds);
    _resolveHitKinds();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _focusNode.requestFocus();
      }
    });
  }

  @override
  void didUpdateWidget(covariant BlinkSearchModal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_resolveHitKinds);
      widget.controller.addListener(_resolveHitKinds);
      _resolveHitKinds();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_resolveHitKinds);
    _inputController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _resolveHitKinds() {
    final vault = widget.workspace?.vault ?? widget.controller.vaultProvider();
    if (vault == null || !vault.isOpen) {
      return;
    }
    final toResolve = <String>[];
    for (final hit in widget.controller.hits) {
      if (hit.docKind != 'entry') {
        continue;
      }
      if (_entryKindCache.containsKey(hit.docId) ||
          _resolvingIds.contains(hit.docId)) {
        continue;
      }
      if (_lookupKnownEntryKind(hit.docId) != null) {
        continue;
      }
      _resolvingIds.add(hit.docId);
      toResolve.add(hit.docId);
    }
    if (toResolve.isEmpty) {
      return;
    }
    unawaited(_fetchEntryKinds(vault, toResolve));
  }

  Future<void> _fetchEntryKinds(VaultManager vault, List<String> ids) async {
    var updated = false;
    for (final id in ids) {
      try {
        final entry = await vault.raw.getEntryById(id, includeDeleted: true);
        if (entry != null) {
          _entryKindCache[id] = entry.entryKind;
          updated = true;
        }
      } catch (_) {
      } finally {
        _resolvingIds.remove(id);
      }
    }
    if (updated && mounted) {
      setState(() {});
    }
  }

  EntryKind? _lookupKnownEntryKind(String entryId) {
    final cached = _entryKindCache[entryId];
    if (cached != null) {
      return cached;
    }
    final ws = widget.workspace;
    if (ws == null) {
      return null;
    }
    for (final note in ws.noteEntries) {
      if (note.id == entryId) {
        return note.entryKind;
      }
    }
    for (final memo in ws.memoEntries) {
      if (memo.id == entryId) {
        return memo.entryKind;
      }
    }
    return null;
  }

  void _handleSelectFileHit(FileSearchHit hit) {
    if (widget.onSelectFileHit != null) {
      widget.onSelectFileHit!(hit);
      return;
    }
    widget.onClose();
    final ws = widget.workspace;
    if (ws == null) {
      return;
    }
    ws.fileWorkspace.openFile(hit.fileId, activate: true, revealInTree: true);
    ws.setDestination(BlinkNavDestination.explorer);
  }

  void _handleRevealFileHit(FileSearchHit hit) {
    widget.onClose();
    widget.workspace?.revealFileInExplorerTree(hit.osRelPath);
  }

  void _handleSelectHit(FtsSearchHit hit) {
    if (widget.onSelectHit != null) {
      widget.onSelectHit!(hit);
      return;
    }
    widget.onClose();
    final ws = widget.workspace;
    if (ws == null) {
      return;
    }
    if (hit.docKind == 'entry') {
      unawaited(ws.openEntryById(hit.docId));
    } else if (hit.docKind == 'task') {
      ws.setDestination(BlinkNavDestination.tasks);
    }
  }

  ({String label, Color fg, Color bg}) _badgeForHit(
    FtsSearchHit hit,
    BlinkColorTokens tokens,
  ) {
    if (hit.docKind == 'task') {
      return (label: '待办', fg: tokens.statusWarn, bg: tokens.statusWarnSubtle);
    }
    final kind = _lookupKnownEntryKind(hit.docId);
    if (kind != null && BlinkWorkspaceController.isNoteKind(kind)) {
      return (label: '笔记', fg: tokens.accentPrimary, bg: tokens.accentSubtle);
    }
    return (label: '小记', fg: tokens.accentPrimary, bg: tokens.accentSubtle);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return Dialog(
      key: const Key('search_modal'),
      backgroundColor: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 32),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 520),
        child: ListenableBuilder(
          listenable: widget.controller,
          builder: (context, _) {
            final isFileMode = widget.controller.isFileVaultActive;
            final hits = widget.controller.hits;
            final fileHits = widget.controller.fileHits;
            final isEmptyResults = isFileMode ? fileHits.isEmpty : hits.isEmpty;
            final error = widget.controller.errorMessage;
            final includePrivate =
                widget.controller.scope == PrivacyScope.localWithPrivate;
            final includeExcluded = widget.controller.includeExcludedScopes;

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 12, 10),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        Icons.search_rounded,
                        size: 20,
                        color: tokens.textSecondary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          key: const Key('search_modal_input'),
                          controller: _inputController,
                          focusNode: _focusNode,
                          style: BlinkTypography.editorBody(tokens),
                          decoration: InputDecoration(
                            hintText: '搜索笔记、小记与待办…',
                            hintStyle: BlinkTypography.body(
                              tokens,
                              color: tokens.textMuted,
                            ),
                            border: InputBorder.none,
                            isDense: true,
                          ),
                          onChanged: widget.controller.setQuery,
                        ),
                      ),
                      TextButton(
                        key: const Key('search_scope_toggle'),
                        onPressed: () {
                          widget.controller.setScope(
                            includePrivate
                                ? PrivacyScope.normalOnly
                                : PrivacyScope.localWithPrivate,
                          );
                        },
                        child: Text(
                          includePrivate ? '含私密内容' : '不含私密',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: includePrivate
                                ? tokens.privacyPrivate
                                : tokens.textSecondary,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭 (Esc)',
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
                if (isFileMode) ...<Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        FilterChip(
                          key: const Key('search_include_excluded_toggle'),
                          selected: includeExcluded,
                          showCheckmark: false,
                          visualDensity: VisualDensity.compact,
                          backgroundColor: tokens.canvas,
                          selectedColor: tokens.accentSubtle,
                          side: BorderSide(
                            color: includeExcluded
                                ? tokens.accentPrimary
                                : tokens.borderHairline,
                          ),
                          avatar: Icon(
                            includeExcluded
                                ? Icons.rule_folder_rounded
                                : Icons.rule_folder_outlined,
                            size: 14,
                            color: includeExcluded
                                ? tokens.accentPrimary
                                : tokens.textSecondary,
                          ),
                          label: Text(
                            includeExcluded ? '已包含元文档与排除目录' : '包含元文档与排除目录',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: includeExcluded
                                  ? tokens.accentPrimary
                                  : tokens.textSecondary,
                            ),
                          ),
                          onSelected:
                              widget.controller.setIncludeExcludedScopes,
                        ),
                        if (!includeExcluded)
                          Text(
                            '默认排除工作区元文档及排除目录',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.textMuted,
                            ),
                          ),
                      ],
                    ),
                  ),
                  Divider(height: 1, color: tokens.borderHairline),
                ],
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: Text(
                      error,
                      style: BlinkTypography.body(
                        tokens,
                        color: tokens.statusErr,
                      ),
                    ),
                  )
                else if (widget.controller.query.trim().isEmpty)
                  Expanded(
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          '输入关键词即可实时搜索本地笔记、小记与待办。',
                          textAlign: TextAlign.center,
                          style: BlinkTypography.body(
                            tokens,
                            color: tokens.textMuted,
                          ),
                        ),
                      ),
                    ),
                  )
                else if (widget.controller.isSearching)
                  const Expanded(
                    child: Center(
                      child: SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  )
                else if (isEmptyResults)
                  Expanded(
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            '未找到匹配结果',
                            style: BlinkTypography.body(
                              tokens,
                              color: tokens.textMuted,
                            ),
                          ),
                          if (isFileMode && !includeExcluded) ...<Widget>[
                            const SizedBox(height: 8),
                            TextButton(
                              key: const Key(
                                'search_empty_include_excluded_button',
                              ),
                              onPressed: () => widget.controller
                                  .setIncludeExcludedScopes(true),
                              child: const Text('包含元文档与排除目录重新搜索'),
                            ),
                          ],
                        ],
                      ),
                    ),
                  )
                else if (isFileMode)
                  Expanded(
                    child: ListView.separated(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: fileHits.length,
                      separatorBuilder: (_, _) =>
                          Divider(height: 1, color: tokens.borderHairline),
                      itemBuilder: (context, index) {
                        final hit = fileHits[index];
                        final isPrivate = hit.isPrivate;
                        final isTask = hit.docKind == 'task';
                        final isBlink = hit.docKind == 'blink';
                        final badgeLabel = isTask
                            ? '待办'
                            : isBlink
                            ? '小记'
                            : '笔记';
                        final badgeFg = isTask
                            ? tokens.statusWarn
                            : tokens.accentPrimary;
                        final badgeBg = isTask
                            ? tokens.statusWarnSubtle
                            : tokens.accentSubtle;
                        final baseName = pathBasename(hit.relPath);
                        final title =
                            (hit.fileTitle != null &&
                                hit.fileTitle!.trim().isNotEmpty)
                            ? hit.fileTitle!.trim()
                            : FileTreeNode.formatDisplayName(
                                baseName,
                                isFile: true,
                              );
                        final slash = hit.relPath.lastIndexOf('/');
                        final folder = slash < 0
                            ? '根目录'
                            : hit.relPath.substring(0, slash);
                        return InkWell(
                          key: Key('search_file_hit_${hit.fileId}'),
                          onTap: () => _handleSelectFileHit(hit),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 10,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Row(
                                  children: <Widget>[
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: badgeBg,
                                        borderRadius: BorderRadius.circular(
                                          999,
                                        ),
                                      ),
                                      child: Text(
                                        badgeLabel,
                                        style: BlinkTypography.badge(
                                          color: badgeFg,
                                        ),
                                      ),
                                    ),
                                    if (isPrivate) ...<Widget>[
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: tokens.privacySubtle,
                                          borderRadius: BorderRadius.circular(
                                            999,
                                          ),
                                        ),
                                        child: Text(
                                          '🔒 私密',
                                          style: BlinkTypography.badge(
                                            color: tokens.privacyPrivate,
                                          ),
                                        ),
                                      ),
                                    ],
                                    if (hit.isWorkspaceMetaDoc) ...<Widget>[
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: tokens.sidebar,
                                          borderRadius: BorderRadius.circular(
                                            999,
                                          ),
                                        ),
                                        child: Text(
                                          '元文档',
                                          style: BlinkTypography.badge(
                                            color: tokens.textSecondary,
                                          ),
                                        ),
                                      ),
                                    ] else if (hit.isExcludedScope) ...<Widget>[
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: tokens.statusWarnSubtle,
                                          borderRadius: BorderRadius.circular(
                                            999,
                                          ),
                                        ),
                                        child: Text(
                                          '排除目录',
                                          style: BlinkTypography.badge(
                                            color: tokens.statusWarn,
                                          ),
                                        ),
                                      ),
                                    ],
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        '$title · $folder',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: BlinkTypography.metaLabel(
                                          tokens,
                                          color: tokens.textSecondary,
                                        ),
                                      ),
                                    ),
                                    IconButton(
                                      key: Key(
                                        'search_file_reveal_${hit.fileId}',
                                      ),
                                      tooltip: '在文件树中显示',
                                      visualDensity: VisualDensity.compact,
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 26,
                                        minHeight: 26,
                                      ),
                                      onPressed: () =>
                                          _handleRevealFileHit(hit),
                                      icon: Icon(
                                        Icons.account_tree_outlined,
                                        size: 15,
                                        color: tokens.textMuted,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  hit.snippet,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: BlinkTypography.body(tokens),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  )
                else
                  Expanded(
                    child: ListView.separated(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: hits.length,
                      separatorBuilder: (_, _) =>
                          Divider(height: 1, color: tokens.borderHairline),
                      itemBuilder: (context, index) {
                        final hit = hits[index];
                        final isPrivate =
                            hit.privacyLevel == PrivacyLevel.private;
                        final badge = _badgeForHit(hit, tokens);
                        return InkWell(
                          key: Key('search_hit_${hit.docId}'),
                          onTap: () => _handleSelectHit(hit),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 10,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Row(
                                  children: <Widget>[
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: badge.bg,
                                        borderRadius: BorderRadius.circular(
                                          999,
                                        ),
                                      ),
                                      child: Text(
                                        badge.label,
                                        style: BlinkTypography.badge(
                                          color: badge.fg,
                                        ),
                                      ),
                                    ),
                                    if (isPrivate) ...<Widget>[
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: tokens.privacySubtle,
                                          borderRadius: BorderRadius.circular(
                                            999,
                                          ),
                                        ),
                                        child: Text(
                                          '🔒 私密',
                                          style: BlinkTypography.badge(
                                            color: tokens.privacyPrivate,
                                          ),
                                        ),
                                      ),
                                    ],
                                    const Spacer(),
                                    Text(
                                      _formatShortTime(hit.updatedAtUtc),
                                      style:
                                          BlinkTypography.metaLabel(
                                            tokens,
                                            color: tokens.textMuted,
                                          ).copyWith(
                                            fontFeatures:
                                                BlinkTypography.tabularFigures,
                                          ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  hit.snippet,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: BlinkTypography.body(tokens),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  static String _formatShortTime(DateTime utc) {
    final local = utc.toLocal();
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$m-$d $hh:$mm';
  }
}
