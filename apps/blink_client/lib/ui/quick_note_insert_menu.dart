import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/editor_controller.dart';

/// Quick-input actions offered by the Quick Notes (`小记`) `+` menu
/// (`docs/ui.md` §4.1).
enum QuickNoteInsertAction {
  todo,
  bulletList,
  orderedList,
  heading,
  quote,
  codeBlock,
  tag,
  wikiLink,
  highlight,
  privateTag,
}

/// Visual and behavioral metadata for a single Quick Notes `+` menu entry.
@immutable
class QuickNoteInsertOption {
  const QuickNoteInsertOption({
    required this.action,
    required this.id,
    required this.label,
    required this.syntaxHint,
    required this.icon,
    required this.isBlockGroup,
    this.isPrivacy = false,
  });

  final QuickNoteInsertAction action;
  final String id;
  final String label;
  final String syntaxHint;
  final IconData icon;
  final bool isBlockGroup;
  final bool isPrivacy;

  Key get menuItemKey => Key('quick_note_insert_$id');
}

/// Optional extra action row rendered in the mobile Quick Notes `+` bottom
/// sheet (e.g. legacy format-1 attachment & privacy controls).
@immutable
class QuickNoteSheetExtraAction {
  const QuickNoteSheetExtraAction({
    required this.itemKey,
    required this.icon,
    required this.label,
    required this.onTap,
    this.subtitle,
    this.enabled = true,
    this.iconColor,
    this.labelColor,
  });

  final Key itemKey;
  final IconData icon;
  final String label;
  final String? subtitle;
  final bool enabled;
  final Color? iconColor;
  final Color? labelColor;
  final VoidCallback onTap;
}

/// Ordered catalogue of Quick Notes (`小记`) quick-input options grounded in
/// BLINK's Markdown syntax (`docs/design/data-and-sync.md` §2, `docs/ui.md` §4.1).
const List<QuickNoteInsertOption> kQuickNoteInsertOptions =
    <QuickNoteInsertOption>[
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.todo,
        id: 'todo',
        label: '待办',
        syntaxHint: '- [ ]',
        icon: Icons.check_box_outlined,
        isBlockGroup: true,
      ),
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.bulletList,
        id: 'bullet_list',
        label: '无序列表',
        syntaxHint: '- ',
        icon: Icons.format_list_bulleted_rounded,
        isBlockGroup: true,
      ),
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.orderedList,
        id: 'ordered_list',
        label: '有序列表',
        syntaxHint: '1.',
        icon: Icons.format_list_numbered_rounded,
        isBlockGroup: true,
      ),
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.heading,
        id: 'heading',
        label: '标题',
        syntaxHint: '#',
        icon: Icons.title_rounded,
        isBlockGroup: true,
      ),
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.quote,
        id: 'quote',
        label: '引用',
        syntaxHint: '>',
        icon: Icons.format_quote_rounded,
        isBlockGroup: true,
      ),
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.codeBlock,
        id: 'code_block',
        label: '代码块',
        syntaxHint: '```',
        icon: Icons.code_rounded,
        isBlockGroup: true,
      ),
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.tag,
        id: 'tag',
        label: '标签',
        syntaxHint: '#标签',
        icon: Icons.tag_rounded,
        isBlockGroup: false,
      ),
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.wikiLink,
        id: 'wiki_link',
        label: '双链',
        syntaxHint: '[[]]',
        icon: Icons.link_rounded,
        isBlockGroup: false,
      ),
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.highlight,
        id: 'highlight',
        label: '高亮',
        syntaxHint: '==',
        icon: Icons.highlight_rounded,
        isBlockGroup: false,
      ),
      QuickNoteInsertOption(
        action: QuickNoteInsertAction.privateTag,
        id: 'private_tag',
        label: '私密标记',
        syntaxHint: '#private',
        icon: Icons.lock_outline_rounded,
        isBlockGroup: false,
        isPrivacy: true,
      ),
    ];

/// Pure, CJK-IME-safe (`SPK-02` Rule 1) Markdown quick-insertion engine shared
/// across desktop, mobile, and global Quick Capture Quick Notes composers.
abstract final class QuickNoteInsertHelper {
  static const BfmEngine _bfm = BfmEngine();

  static final RegExp _leadingIndentPattern = RegExp(r'^[ \t]*');
  static final RegExp _taskPrefixPattern = RegExp(
    r'^[-*][ \t]+\[[ xX>\-]\][ \t]+',
  );
  static final RegExp _bulletPrefixPattern = RegExp(r'^[-*][ \t]+');
  static final RegExp _orderedPrefixPattern = RegExp(r'^(\d+)\.[ \t]+');
  static final RegExp _headingPrefixPattern = RegExp(r'^#{1,6}[ \t]+');
  static final RegExp _quotePrefixPattern = RegExp(r'^>[ \t]?');

  /// Computes the next [TextEditingValue] after applying [action] to [current].
  ///
  /// Returns `null` without mutating anything when IME pre-edit composition is
  /// active (`SPK-02` Rule 1).
  static TextEditingValue? transform(
    TextEditingValue current,
    QuickNoteInsertAction action, {
    TextSelection? fallbackSelection,
  }) {
    if (BlinkSyntaxTextController.isValueComposing(current)) {
      return null;
    }

    final text = current.text;
    final rawSelection = current.selection.isValid
        ? current.selection
        : (fallbackSelection != null &&
                  fallbackSelection.isValid &&
                  fallbackSelection.start >= 0 &&
                  fallbackSelection.end <= text.length
              ? fallbackSelection
              : TextSelection.collapsed(offset: text.length));
    final start = rawSelection.start.clamp(0, text.length);
    final end = rawSelection.end.clamp(start, text.length);

    return switch (action) {
      QuickNoteInsertAction.todo ||
      QuickNoteInsertAction.bulletList ||
      QuickNoteInsertAction.orderedList ||
      QuickNoteInsertAction.heading ||
      QuickNoteInsertAction.quote => _applyLinePrefix(
        text: text,
        start: start,
        end: end,
        action: action,
      ),
      QuickNoteInsertAction.codeBlock => _applyCodeBlock(
        text: text,
        start: start,
        end: end,
      ),
      QuickNoteInsertAction.tag => _applyTag(
        text: text,
        start: start,
        end: end,
      ),
      QuickNoteInsertAction.wikiLink => _applyInlinePair(
        text: text,
        start: start,
        end: end,
        open: '[[',
        close: ']]',
      ),
      QuickNoteInsertAction.highlight => _applyInlinePair(
        text: text,
        start: start,
        end: end,
        open: '==',
        close: '==',
      ),
      QuickNoteInsertAction.privateTag => _applyPrivateTag(
        current: current,
        end: end,
      ),
    };
  }

  /// Applies [action] to [controller] when IME composition is inactive.
  ///
  /// Returns `false` if blocked by active IME composition.
  static bool apply(
    TextEditingController controller,
    QuickNoteInsertAction action, {
    TextSelection? fallbackSelection,
  }) {
    final next = transform(
      controller.value,
      action,
      fallbackSelection: fallbackSelection,
    );
    if (next == null) {
      return false;
    }
    if (next != controller.value) {
      controller.value = next;
    }
    return true;
  }

  static TextEditingValue _applyLinePrefix({
    required String text,
    required int start,
    required int end,
    required QuickNoteInsertAction action,
  }) {
    if (start == end) {
      final prevNl = start > 0 ? text.lastIndexOf('\n', start - 1) : -1;
      final lineStart = prevNl < 0 ? 0 : prevNl + 1;
      final nextNl = text.indexOf('\n', start);
      final lineEnd = nextNl < 0 ? text.length : nextNl;
      final beforeOnLine = text.substring(lineStart, start);

      if (beforeOnLine.trim().isEmpty) {
        final line = text.substring(lineStart, lineEnd);
        final indent = _leadingIndentPattern.firstMatch(line)?.group(0) ?? '';
        final body = line.substring(indent.length);
        final bodyStart = lineStart + indent.length;

        final existingLen = _matchingTargetPrefixLength(body, action);
        if (existingLen > 0) {
          return TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: bodyStart + existingLen),
            composing: TextRange.empty,
          );
        }
        final ordinal = action == QuickNoteInsertAction.orderedList
            ? _nextOrdinalFromLineBefore(text, lineStart)
            : 1;
        final prefix = _prefixForAction(action, ordinal: ordinal);
        final cleanedBody = _stripConflictingListPrefixIfApplicable(
          body,
          action,
        );
        final replacement = '$indent$prefix$cleanedBody';
        final nextText = text.replaceRange(lineStart, lineEnd, replacement);
        return TextEditingValue(
          text: nextText,
          selection: TextSelection.collapsed(offset: bodyStart + prefix.length),
          composing: TextRange.empty,
        );
      }

      final ordinal = action == QuickNoteInsertAction.orderedList
          ? _nextOrdinalFromLineText(beforeOnLine)
          : 1;
      final prefix = _prefixForAction(action, ordinal: ordinal);
      final inserted = '\n$prefix';
      final nextText = text.replaceRange(start, start, inserted);
      return TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: start + inserted.length),
        composing: TextRange.empty,
      );
    }

    // Non-empty selection: expand to full covered lines and prefix each cleanly.
    final effectiveEnd = (end > start && text[end - 1] == '\n') ? end - 1 : end;
    final prevNl = start > 0 ? text.lastIndexOf('\n', start - 1) : -1;
    final blockStart = prevNl < 0 ? 0 : prevNl + 1;
    final nextNl = text.indexOf('\n', effectiveEnd);
    final blockEnd = nextNl < 0 ? text.length : nextNl;

    final lines = text.substring(blockStart, blockEnd).split('\n');
    final allBlank = lines.every((line) => line.trim().isEmpty);
    var ordinal = 1;
    final transformedLines = <String>[];

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.trim().isEmpty) {
        if (action == QuickNoteInsertAction.quote) {
          transformedLines.add(allBlank && i == 0 ? '> ' : '>');
        } else if (allBlank && i == 0) {
          transformedLines.add(_prefixForAction(action, ordinal: ordinal++));
        } else {
          transformedLines.add(line);
        }
        continue;
      }

      final indent = _leadingIndentPattern.firstMatch(line)?.group(0) ?? '';
      final body = line.substring(indent.length);
      final prefix = _prefixForAction(action, ordinal: ordinal);
      if (action == QuickNoteInsertAction.orderedList) {
        ordinal++;
      }

      if (_matchingTargetPrefixLength(body, action) > 0) {
        if (action == QuickNoteInsertAction.orderedList) {
          final stripped = body.replaceFirst(_orderedPrefixPattern, '');
          transformedLines.add('$indent$prefix$stripped');
        } else {
          transformedLines.add(line);
        }
        continue;
      }

      final cleanedBody = _stripConflictingListPrefixIfApplicable(body, action);
      transformedLines.add('$indent$prefix$cleanedBody');
    }

    final replacement = transformedLines.join('\n');
    final nextText = text.replaceRange(blockStart, blockEnd, replacement);
    return TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(
        offset: blockStart + replacement.length,
      ),
      composing: TextRange.empty,
    );
  }

  static String _prefixForAction(
    QuickNoteInsertAction action, {
    int ordinal = 1,
  }) {
    return switch (action) {
      QuickNoteInsertAction.todo => '- [ ] ',
      QuickNoteInsertAction.bulletList => '- ',
      QuickNoteInsertAction.orderedList => '$ordinal. ',
      QuickNoteInsertAction.heading => '# ',
      QuickNoteInsertAction.quote => '> ',
      _ => '',
    };
  }

  static int _matchingTargetPrefixLength(
    String lineBody,
    QuickNoteInsertAction action,
  ) {
    final Match? match = switch (action) {
      QuickNoteInsertAction.todo => _taskPrefixPattern.firstMatch(lineBody),
      QuickNoteInsertAction.bulletList =>
        _taskPrefixPattern.hasMatch(lineBody)
            ? null
            : _bulletPrefixPattern.firstMatch(lineBody),
      QuickNoteInsertAction.orderedList => _orderedPrefixPattern.firstMatch(
        lineBody,
      ),
      QuickNoteInsertAction.heading => _headingPrefixPattern.firstMatch(
        lineBody,
      ),
      QuickNoteInsertAction.quote => _quotePrefixPattern.firstMatch(lineBody),
      _ => null,
    };
    return match?.end ?? 0;
  }

  static String _stripConflictingListPrefixIfApplicable(
    String body,
    QuickNoteInsertAction action,
  ) {
    final isListAction =
        action == QuickNoteInsertAction.todo ||
        action == QuickNoteInsertAction.bulletList ||
        action == QuickNoteInsertAction.orderedList;
    if (!isListAction) {
      return body;
    }
    if (_taskPrefixPattern.hasMatch(body)) {
      return body.replaceFirst(_taskPrefixPattern, '');
    }
    if (_bulletPrefixPattern.hasMatch(body)) {
      return body.replaceFirst(_bulletPrefixPattern, '');
    }
    if (_orderedPrefixPattern.hasMatch(body)) {
      return body.replaceFirst(_orderedPrefixPattern, '');
    }
    return body;
  }

  static int _nextOrdinalFromLineBefore(String text, int currentLineStart) {
    if (currentLineStart <= 0) {
      return 1;
    }
    final prevLineEnd = currentLineStart - 1;
    final prevLineNl = prevLineEnd > 0
        ? text.lastIndexOf('\n', prevLineEnd - 1)
        : -1;
    final prevLineStart = prevLineNl < 0 ? 0 : prevLineNl + 1;
    final prevLine = text.substring(prevLineStart, prevLineEnd);
    return _nextOrdinalFromLineText(prevLine);
  }

  static int _nextOrdinalFromLineText(String line) {
    final trimmedLeft = line.trimLeft();
    final match = _orderedPrefixPattern.firstMatch(trimmedLeft);
    if (match == null) {
      return 1;
    }
    final parsed = int.tryParse(match.group(1)!);
    if (parsed == null || parsed < 1) {
      return 1;
    }
    return parsed + 1;
  }

  static TextEditingValue _applyCodeBlock({
    required String text,
    required int start,
    required int end,
  }) {
    final needsLeadingNl = start > 0 && text[start - 1] != '\n';
    final needsTrailingNl = end < text.length && text[end] != '\n';
    final lead = needsLeadingNl ? '\n' : '';
    final tail = needsTrailingNl ? '\n' : '';

    if (start == end) {
      final inserted = '$lead```\n\n```$tail';
      final nextText = text.replaceRange(start, end, inserted);
      // Place cursor on the empty line right inside the opening fence.
      final caretOffset = start + lead.length + 4;
      return TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: caretOffset),
        composing: TextRange.empty,
      );
    }

    final rawSelected = text.substring(start, end);
    final selected = rawSelected.endsWith('\n')
        ? rawSelected.substring(0, rawSelected.length - 1)
        : rawSelected;
    final inserted = '$lead```\n$selected\n```$tail';
    final nextText = text.replaceRange(start, end, inserted);
    final caretOffset = start + inserted.length - tail.length;
    return TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: caretOffset),
      composing: TextRange.empty,
    );
  }

  static TextEditingValue _applyTag({
    required String text,
    required int start,
    required int end,
  }) {
    final precededByHash = start > 0 && text[start - 1] == '#';

    if (start == end) {
      if (precededByHash) {
        return TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: start),
          composing: TextRange.empty,
        );
      }
      if (start < text.length && text[start] == '#') {
        return TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: start + 1),
          composing: TextRange.empty,
        );
      }
      final needsLeadingSpace = start > 0 && text[start - 1].trim().isNotEmpty;
      final lead = needsLeadingSpace ? ' ' : '';
      final inserted = '$lead#';
      final nextText = text.replaceRange(start, end, inserted);
      return TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: start + inserted.length),
        composing: TextRange.empty,
      );
    }

    final needsLeadingSpace =
        !precededByHash && start > 0 && text[start - 1].trim().isNotEmpty;
    final lead = needsLeadingSpace ? ' ' : '';
    final selected = text.substring(start, end);
    final String tagged;
    if (precededByHash) {
      tagged = selected.startsWith('#') ? selected.substring(1) : selected;
    } else {
      tagged = selected.startsWith('#') ? selected : '#$selected';
    }
    final hasFollowingSpace = end < text.length && text[end] == ' ';
    final trail = hasFollowingSpace ? '' : ' ';
    final inserted = '$lead$tagged$trail';
    final nextText = text.replaceRange(start, end, inserted);
    final caretOffset = start + inserted.length + (hasFollowingSpace ? 1 : 0);
    return TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: caretOffset),
      composing: TextRange.empty,
    );
  }

  static TextEditingValue _applyInlinePair({
    required String text,
    required int start,
    required int end,
    required String open,
    required String close,
  }) {
    if (start == end) {
      final inserted = '$open$close';
      final nextText = text.replaceRange(start, end, inserted);
      return TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: start + open.length),
        composing: TextRange.empty,
      );
    }

    final selected = text.substring(start, end);
    final alreadyWrapped =
        selected.startsWith(open) &&
        selected.endsWith(close) &&
        selected.length >= open.length + close.length;
    final inserted = alreadyWrapped ? selected : '$open$selected$close';
    final nextText = text.replaceRange(start, end, inserted);
    return TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: start + inserted.length),
      composing: TextRange.empty,
    );
  }

  static TextEditingValue _applyPrivateTag({
    required TextEditingValue current,
    required int end,
  }) {
    final text = current.text;
    if (_bfm.parse(text).hasPrivateToken) {
      return current;
    }
    // Never delete selected prose when adding a `#private` marker; append right
    // after the selection with clean word boundaries.
    final insertPos = end;
    final lead = (insertPos > 0 && text[insertPos - 1].trim().isNotEmpty)
        ? ' '
        : '';
    final hasFollowingSpace = insertPos < text.length && text[insertPos] == ' ';
    final trail = hasFollowingSpace ? '' : ' ';
    final inserted = '$lead#private$trail';
    final nextText = text.replaceRange(insertPos, insertPos, inserted);
    final caretOffset =
        insertPos + inserted.length + (hasFollowingSpace ? 1 : 0);
    return TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: caretOffset),
      composing: TextRange.empty,
    );
  }
}

/// Responsive `+` quick-input trigger button for Quick Notes (`小记`) composers:
/// - Desktop: anchored `PopupMenuButton` with keyboard navigation (`↑`/`↓`/`Enter`/`Esc`),
///   grouped block & inline options, and monospace syntax hints.
/// - Mobile (`isMobile: true`): `>= 44×44dp` touch target opening a responsive
///   2-column bottom sheet (`showQuickNoteInsertSheet`).
class BlinkQuickNoteInsertButton extends StatefulWidget {
  const BlinkQuickNoteInsertButton({
    required this.controller,
    required this.focusNode,
    this.isMobile = false,
    this.compact = false,
    this.enabled = true,
    this.buttonKey = const Key('quick_note_insert_button'),
    this.tooltip = '快捷输入',
    this.onInserted,
    this.mobileExtraActions = const <QuickNoteSheetExtraAction>[],
    super.key,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool isMobile;
  final bool compact;
  final bool enabled;
  final Key buttonKey;
  final String tooltip;
  final ValueChanged<QuickNoteInsertAction>? onInserted;
  final List<QuickNoteSheetExtraAction> mobileExtraActions;

  @override
  State<BlinkQuickNoteInsertButton> createState() =>
      _BlinkQuickNoteInsertButtonState();
}

class _BlinkQuickNoteInsertButtonState
    extends State<BlinkQuickNoteInsertButton> {
  TextSelection? _capturedSelection;
  String? _capturedText;

  void _captureSelectionSnapshot() {
    final val = widget.controller.value;
    if (val.selection.isValid) {
      _capturedSelection = val.selection;
      _capturedText = val.text;
    } else {
      _capturedSelection = null;
      _capturedText = null;
    }
  }

  TextSelection? _validFallbackSelection() {
    if (_capturedSelection != null && _capturedText == widget.controller.text) {
      return _capturedSelection;
    }
    return null;
  }

  void _applyAction(QuickNoteInsertAction action) {
    final applied = QuickNoteInsertHelper.apply(
      widget.controller,
      action,
      fallbackSelection: _validFallbackSelection(),
    );
    _capturedSelection = null;
    _capturedText = null;
    if (!applied) {
      return;
    }
    final expectedText = widget.controller.text;
    final expectedSelection = widget.controller.selection;
    widget.onInserted?.call(action);
    _restoreFocusKeepingSelection(expectedText, expectedSelection);
  }

  void _restoreFocusKeepingSelection(
    String expectedText,
    TextSelection expectedSelection,
  ) {
    if (widget.focusNode.canRequestFocus) {
      widget.focusNode.requestFocus();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      if (!widget.focusNode.hasFocus && widget.focusNode.canRequestFocus) {
        widget.focusNode.requestFocus();
      }
      // Guard against route-pop focus restoration resetting a valid selection
      // when text has not changed and IME composition is inactive.
      final val = widget.controller.value;
      if (!BlinkSyntaxTextController.isValueComposing(val) &&
          val.text == expectedText &&
          expectedSelection.isValid &&
          expectedSelection.end <= val.text.length &&
          val.selection != expectedSelection) {
        widget.controller.selection = expectedSelection;
      }
    });
  }

  Future<void> _openMobileSheet() async {
    _captureSelectionSnapshot();
    final fallback = _validFallbackSelection();
    QuickNoteInsertAction? pickedAction;
    String? expectedText;
    TextSelection? expectedSelection;

    await showQuickNoteInsertSheet(
      context: context,
      onSelectAction: (action) {
        if (!mounted) {
          return;
        }
        pickedAction = action;
        final applied = QuickNoteInsertHelper.apply(
          widget.controller,
          action,
          fallbackSelection: fallback,
        );
        if (applied) {
          expectedText = widget.controller.text;
          expectedSelection = widget.controller.selection;
          widget.onInserted?.call(action);
          if (widget.focusNode.canRequestFocus) {
            widget.focusNode.requestFocus();
          }
        }
      },
      extraActions: widget.mobileExtraActions,
    );

    _capturedSelection = null;
    _capturedText = null;
    if (pickedAction != null &&
        expectedText != null &&
        expectedSelection != null &&
        mounted) {
      _restoreFocusKeepingSelection(expectedText!, expectedSelection!);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    if (widget.isMobile) {
      return IconButton(
        key: widget.buttonKey,
        tooltip: widget.tooltip,
        constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
        onPressed: widget.enabled ? () => unawaited(_openMobileSheet()) : null,
        icon: Icon(
          Icons.add_circle_outline_rounded,
          size: 24,
          color: widget.enabled ? tokens.textSecondary : tokens.textMuted,
        ),
      );
    }

    final size = widget.compact ? 30.0 : 32.0;

    return PopupMenuButton<QuickNoteInsertAction>(
      key: widget.buttonKey,
      enabled: widget.enabled,
      tooltip: widget.tooltip,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 216, maxWidth: 260),
      style: IconButton.styleFrom(
        minimumSize: Size(size, size),
        fixedSize: Size(size, size),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      color: tokens.canvas,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      icon: Icon(
        Icons.add_rounded,
        size: 18,
        color: widget.enabled ? tokens.textSecondary : tokens.textMuted,
      ),
      onOpened: _captureSelectionSnapshot,
      onCanceled: () {
        _capturedSelection = null;
        _capturedText = null;
      },
      onSelected: _applyAction,
      itemBuilder: (menuContext) {
        final menuTokens = BlinkColorTokens.of(menuContext);
        final blockOptions = kQuickNoteInsertOptions
            .where((option) => option.isBlockGroup)
            .toList(growable: false);
        final inlineOptions = kQuickNoteInsertOptions
            .where((option) => !option.isBlockGroup)
            .toList(growable: false);

        PopupMenuItem<QuickNoteInsertAction> buildMenuItem(
          QuickNoteInsertOption option,
        ) {
          final accentColor = option.isPrivacy
              ? menuTokens.privacyPrivate
              : menuTokens.textSecondary;
          final labelColor = option.isPrivacy
              ? menuTokens.privacyPrivate
              : menuTokens.textPrimary;
          return PopupMenuItem<QuickNoteInsertAction>(
            key: option.menuItemKey,
            value: option.action,
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: <Widget>[
                Icon(option.icon, size: 16, color: accentColor),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    option.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BlinkTypography.body(menuTokens, color: labelColor),
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  option.syntaxHint,
                  style: BlinkTypography.monoValue(menuTokens)
                      .copyWith(fontSize: 11.5, color: menuTokens.textMuted),
                ),
              ],
            ),
          );
        }

        return <PopupMenuEntry<QuickNoteInsertAction>>[
          for (final option in blockOptions) buildMenuItem(option),
          const PopupMenuDivider(height: 9),
          for (final option in inlineOptions) buildMenuItem(option),
        ];
      },
    );
  }
}

/// Opens the mobile Quick Notes (`小记`) quick-input bottom sheet with
/// `>= 44dp` touch targets and responsive 2-column layout.
Future<void> showQuickNoteInsertSheet({
  required BuildContext context,
  required ValueChanged<QuickNoteInsertAction> onSelectAction,
  List<QuickNoteSheetExtraAction> extraActions =
      const <QuickNoteSheetExtraAction>[],
}) async {
  final tokens = BlinkColorTokens.of(context);
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: tokens.canvas,
    showDragHandle: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (sheetContext) {
      final sheetTokens = BlinkColorTokens.of(sheetContext);
      return SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.72,
          ),
          child: SingleChildScrollView(
            key: const Key('quick_note_insert_sheet'),
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    '快捷输入',
                    style: BlinkTypography.sectionHeading(sheetTokens),
                  ),
                ),
                LayoutBuilder(
                  builder: (gridContext, constraints) {
                    const spacing = 8.0;
                    final twoColumns = constraints.maxWidth >= 280;
                    final itemWidth = twoColumns
                        ? (constraints.maxWidth - spacing) / 2
                        : constraints.maxWidth;
                    return Wrap(
                      spacing: spacing,
                      runSpacing: spacing,
                      children: <Widget>[
                        for (final option in kQuickNoteInsertOptions)
                          SizedBox(
                            width: itemWidth,
                            child: _MobileQuickInsertTile(
                              option: option,
                              tokens: sheetTokens,
                              onTap: () {
                                Navigator.of(sheetContext).pop();
                                onSelectAction(option.action);
                              },
                            ),
                          ),
                      ],
                    );
                  },
                ),
                if (extraActions.isNotEmpty) ...<Widget>[
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Divider(
                      height: 1,
                      color: sheetTokens.borderHairline,
                    ),
                  ),
                  for (final extra in extraActions)
                    ListTile(
                      key: extra.itemKey,
                      enabled: extra.enabled,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      leading: Icon(
                        extra.icon,
                        color: extra.iconColor ?? sheetTokens.textPrimary,
                      ),
                      title: Text(
                        extra.label,
                        style: BlinkTypography.controlLabel(sheetTokens)
                            .copyWith(
                              color:
                                  extra.labelColor ?? sheetTokens.textPrimary,
                            ),
                      ),
                      subtitle: extra.subtitle == null
                          ? null
                          : Text(
                              extra.subtitle!,
                              style: BlinkTypography.metaLabel(
                                sheetTokens,
                                color: sheetTokens.textMuted,
                              ),
                            ),
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        extra.onTap();
                      },
                    ),
                ],
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _MobileQuickInsertTile extends StatelessWidget {
  const _MobileQuickInsertTile({
    required this.option,
    required this.tokens,
    required this.onTap,
  });

  final QuickNoteInsertOption option;
  final BlinkColorTokens tokens;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = option.isPrivacy
        ? tokens.privacyPrivate
        : tokens.textSecondary;
    final labelColor = option.isPrivacy
        ? tokens.privacyPrivate
        : tokens.textPrimary;

    return Material(
      color: option.isPrivacy ? tokens.privacySubtle : tokens.sidebar,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: option.isPrivacy
              ? tokens.privacyPrivate
              : tokens.borderHairline,
          width: 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: option.menuItemKey,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            child: Row(
              children: <Widget>[
                Icon(option.icon, size: 17, color: accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    option.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BlinkTypography.controlLabel(tokens)
                        .copyWith(color: labelColor),
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  option.syntaxHint,
                  style: BlinkTypography.monoValue(tokens)
                      .copyWith(fontSize: 11, color: tokens.textMuted),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
