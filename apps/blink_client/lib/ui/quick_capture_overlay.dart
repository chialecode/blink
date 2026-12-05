import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/editor_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/quick_note_insert_menu.dart';

/// Floating global Quick Capture capsule (`Ctrl/Cmd + N` outside `小记` mode)
/// (`docs/ui.md` §4.5, `SPK-02` CJK IME safe).
///
/// - `Ctrl/Cmd + Enter`: saves a new Blink (`<blinksDir>/YYYY/MM/...`) and shows
///   a bottom toast `"已存入小记"` with a `查看` action button.
/// - `Esc` (or scrim click): closes the overlay while preserving the in-progress
///   draft inside [FileWorkspaceController.quickCaptureDraftText].
class BlinkQuickCaptureOverlay extends StatefulWidget {
  const BlinkQuickCaptureOverlay({
    required this.workspace,
    required this.onClose,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final VoidCallback onClose;

  @override
  State<BlinkQuickCaptureOverlay> createState() =>
      _BlinkQuickCaptureOverlayState();
}

class _BlinkQuickCaptureOverlayState extends State<BlinkQuickCaptureOverlay> {
  static const BfmEngine _bfm = BfmEngine();

  late final BlinkSyntaxTextController _textController;
  final FocusNode _focusNode = FocusNode();
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    final initialText = widget.workspace.fileWorkspace.quickCaptureDraftText;
    _textController = BlinkSyntaxTextController(text: initialText);
    _textController.addListener(_onTextChanged);
    _focusNode.onKeyEvent = _handleKeyEvent;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _focusNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _textController.removeListener(_onTextChanged);
    _textController.dispose();
    _focusNode.onKeyEvent = null;
    _focusNode.dispose();
    super.dispose();
  }

  void _onTextChanged() {
    // SPK-02 Rule 1: never mutate or push draft changes mid-IME composition.
    if (BlinkSyntaxTextController.isValueComposing(_textController.value)) {
      return;
    }
    widget.workspace.fileWorkspace.updateQuickCaptureDraft(
      text: _textController.text,
    );
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        !_textController.isComposing) {
      _dismissPreservingDraft();
      return KeyEventResult.handled;
    }
    return BlinkSyntaxTextController.handleImeFirstKeyEvent(
      _textController.value,
      event,
      onSubmit: () => unawaited(_submit()),
    );
  }

  void _dismissPreservingDraft() {
    widget.workspace.fileWorkspace.updateQuickCaptureDraft(
      text: _textController.text,
    );
    widget.onClose();
  }

  Future<void> _submit() async {
    if (_submitting || _textController.isComposing) {
      return;
    }
    final text = _textController.text.trim();
    if (text.isEmpty) {
      return;
    }
    setState(() => _submitting = true);
    try {
      final isPrivate = widget.workspace.fileWorkspace.quickCapturePrivate;
      if (widget.workspace.isFileNativeMode) {
        final created = await widget.workspace.fileWorkspace.createBlink(
          bodyMd: text,
          isPrivate: isPrivate,
        );
        if (created != null && mounted) {
          widget.workspace.fileWorkspace.clearQuickCaptureDraft();
          widget.onClose();
          widget.workspace.fileWorkspace.showToast(
            '已存入小记',
            actionLabel: '查看',
            onAction: () async {
              widget.workspace.setDestination(BlinkNavDestination.memos);
            },
          );
        }
      } else {
        final created = await widget.workspace.createEntry(
          bodyMd: text,
          entryKind: EntryKind.blink,
          privacyLocked: isPrivate,
        );
        if (created != null && mounted) {
          widget.workspace.fileWorkspace.clearQuickCaptureDraft();
          widget.onClose();
          widget.workspace.fileWorkspace.showToast(
            '已存入小记',
            actionLabel: '查看',
            onAction: () async {
              widget.workspace.setDestination(BlinkNavDestination.memos);
            },
          );
        }
      }
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  bool _hasPrivateState() =>
      widget.workspace.fileWorkspace.quickCapturePrivate ||
      _bfm.parse(_textController.text).hasPrivateToken;

  void _toggleQuickCapturePrivate() {
    if (BlinkSyntaxTextController.isValueComposing(_textController.value)) {
      return;
    }
    if (_hasPrivateState()) {
      final currentText = _textController.text;
      final cleaned = _bfm.stripPrivateTokens(currentText);
      if (cleaned != currentText) {
        final nextOffset = _textController.selection.isValid
            ? _textController.selection.baseOffset.clamp(0, cleaned.length)
            : cleaned.length;
        _textController.value = TextEditingValue(
          text: cleaned,
          selection: TextSelection.collapsed(offset: nextOffset),
          composing: TextRange.empty,
        );
      }
      widget.workspace.fileWorkspace.updateQuickCaptureDraft(
        text: cleaned,
        isPrivate: false,
      );
    } else {
      widget.workspace.fileWorkspace.updateQuickCaptureDraft(isPrivate: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        widget.workspace.fileWorkspace,
        _textController,
      ]),
      builder: (context, _) {
        final isPrivate = _hasPrivateState();
        final canSubmit =
            !_submitting && _textController.text.trim().isNotEmpty;

        return Positioned.fill(
          key: const Key('quick_capture_overlay'),
          child: Stack(
            children: <Widget>[
              GestureDetector(
                key: const Key('quick_capture_scrim'),
                behavior: HitTestBehavior.opaque,
                onTap: _dismissPreservingDraft,
                child: ColoredBox(color: Colors.black.withValues(alpha: 0.16)),
              ),
              Align(
                alignment: const Alignment(0, -0.58),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 600),
                    child: Material(
                      key: const Key('quick_capture_card'),
                      color: tokens.canvas,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(
                          color: tokens.borderHairline,
                          width: 1,
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                Icon(
                                  Icons.bolt_rounded,
                                  size: 16,
                                  color: tokens.accentPrimary,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  '速记',
                                  style: BlinkTypography.controlLabel(tokens),
                                ),
                                const Spacer(),
                                IconButton(
                                  key: const Key('quick_capture_close_button'),
                                  tooltip: '关闭（保留草稿，Esc）',
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 28,
                                    minHeight: 28,
                                  ),
                                  onPressed: _dismissPreservingDraft,
                                  icon: Icon(
                                    Icons.close_rounded,
                                    size: 17,
                                    color: tokens.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            TextField(
                              key: const Key('quick_capture_input'),
                              controller: _textController,
                              focusNode: _focusNode,
                              minLines: 3,
                              maxLines: 8,
                              keyboardType: TextInputType.multiline,
                              style: BlinkTypography.editorBody(tokens),
                              decoration: InputDecoration(
                                border: InputBorder.none,
                                isDense: true,
                                hintText: '记下此刻的想法、灵感或待办…',
                                hintStyle: BlinkTypography.body(
                                  tokens,
                                  color: tokens.textMuted,
                                ),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Divider(height: 1, color: tokens.borderHairline),
                            const SizedBox(height: 8),
                            LayoutBuilder(
                              builder: (barContext, barConstraints) {
                                final showShortcutHint =
                                    barConstraints.maxWidth >= 430;
                                return Row(
                                  children: <Widget>[
                                    BlinkQuickNoteInsertButton(
                                      controller: _textController,
                                      focusNode: _focusNode,
                                      compact: true,
                                      onInserted: (action) {
                                        if (action ==
                                            QuickNoteInsertAction.privateTag) {
                                          widget.workspace.fileWorkspace
                                              .updateQuickCaptureDraft(
                                                isPrivate: true,
                                              );
                                        }
                                      },
                                    ),
                                    const SizedBox(width: 4),
                                    IconButton(
                                      key: const Key(
                                        'quick_capture_insert_tag',
                                      ),
                                      tooltip: '插入标签 #',
                                      visualDensity: VisualDensity.compact,
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 30,
                                        minHeight: 30,
                                      ),
                                      onPressed: () {
                                        if (QuickNoteInsertHelper.apply(
                                          _textController,
                                          QuickNoteInsertAction.tag,
                                        )) {
                                          _focusNode.requestFocus();
                                        }
                                      },
                                      icon: Icon(
                                        Icons.tag_rounded,
                                        size: 17,
                                        color: tokens.textSecondary,
                                      ),
                                    ),
                                    IconButton(
                                      key: const Key(
                                        'quick_capture_insert_task',
                                      ),
                                      tooltip: '插入待办 - [ ]',
                                      visualDensity: VisualDensity.compact,
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 30,
                                        minHeight: 30,
                                      ),
                                      onPressed: () {
                                        if (QuickNoteInsertHelper.apply(
                                          _textController,
                                          QuickNoteInsertAction.todo,
                                        )) {
                                          _focusNode.requestFocus();
                                        }
                                      },
                                      icon: Icon(
                                        Icons.check_box_outlined,
                                        size: 17,
                                        color: tokens.textSecondary,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    InkWell(
                                      key: const Key(
                                        'quick_capture_private_toggle',
                                      ),
                                      borderRadius: BorderRadius.circular(999),
                                      onTap: _toggleQuickCapturePrivate,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: isPrivate
                                              ? tokens.privacySubtle
                                              : Colors.transparent,
                                          borderRadius: BorderRadius.circular(
                                            999,
                                          ),
                                          border: Border.all(
                                            color: isPrivate
                                                ? tokens.privacyPrivate
                                                : tokens.borderHairline,
                                            width: 1,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: <Widget>[
                                            Icon(
                                              isPrivate
                                                  ? Icons.lock_rounded
                                                  : Icons.lock_open_rounded,
                                              size: 13,
                                              color: isPrivate
                                                  ? tokens.privacyPrivate
                                                  : tokens.textSecondary,
                                            ),
                                            const SizedBox(width: 4),
                                            Text(
                                              '私密',
                                              style: BlinkTypography.metaLabel(
                                                tokens,
                                                color: isPrivate
                                                    ? tokens.privacyPrivate
                                                    : tokens.textSecondary,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    const Spacer(),
                                    if (showShortcutHint) ...<Widget>[
                                      Text(
                                        'Ctrl+Enter 发送',
                                        style: BlinkTypography.metaLabel(
                                          tokens,
                                          color: tokens.textMuted,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                    ],
                                    FilledButton(
                                      key: const Key(
                                        'quick_capture_submit_button',
                                      ),
                                      onPressed: canSubmit
                                          ? () => unawaited(_submit())
                                          : null,
                                      child: const Text('发送'),
                                    ),
                                  ],
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
