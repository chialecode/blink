import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:blink_client/app/blink_theme.dart';

/// Active autocomplete trigger kind (`docs/ui.md` §2.2 Rule 4).
enum AutocompleteTriggerKind { wikiLink, tag, contextBind, slash }

/// Immutable trigger span parsed at the collapsed cursor position.
@immutable
class AutocompleteTrigger {
  const AutocompleteTrigger({
    required this.kind,
    required this.triggerStart,
    required this.triggerEnd,
    required this.query,
  });

  final AutocompleteTriggerKind kind;
  final int triggerStart;
  final int triggerEnd;
  final String query;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AutocompleteTrigger &&
          kind == other.kind &&
          triggerStart == other.triggerStart &&
          triggerEnd == other.triggerEnd &&
          query == other.query;

  @override
  int get hashCode => Object.hash(kind, triggerStart, triggerEnd, query);
}

/// Single selectable autocomplete suggestion rendered inside `OverlayPortal`.
@immutable
class AutocompleteCandidate {
  const AutocompleteCandidate({
    required this.label,
    required this.subtitle,
    required this.insertText,
    this.isPrivate = false,
  });

  final String label;
  final String subtitle;
  final String insertText;
  final bool isPrivate;
}

class _StyledSegment {
  const _StyledSegment(this.start, this.end, this.style);

  final int start;
  final int end;
  final TextStyle style;
}

/// CJK-IME-safe BFM v1 `TextEditingController` enforcing `SPK-02` Rules 1-4:
/// 1. Zero `TextEditingValue` mutation while `value.composing.isValid && !value.composing.isCollapsed`.
/// 2. Strictly 1:1 UTF-16 length-preserving `buildTextSpan` (NO `WidgetSpan`,
///    NO character insertion/deletion) that preserves `TextDecoration.underline`
///    on `withComposing && value.isComposingRangeValid`.
/// 3. IME-first keyboard handling helper returning `KeyEventResult.ignored` for
///    `Enter`/`Space`/`Tab`/`Esc`/arrows while composing is active.
/// 4. Atomic single-value replacement with `composing: TextRange.empty` when
///    selecting an `OverlayPortal` autocomplete candidate.
class BlinkSyntaxTextController extends TextEditingController {
  BlinkSyntaxTextController({
    super.text,
    this.dimInlineMarkers = true,
    this.enableBlockPrefixes = true,
    this.enableInlineSyntax = true,
    this.overrideBaseStyle,
  });

  /// Whether Markdown syntax markers (`**`, `*`, `~~`, `` ` ``, `==`, `[](url)`)
  /// are visually dimmed with `tokens.textMuted` while keeping 1:1 UTF-16 length.
  final bool dimInlineMarkers;

  /// Whether line-level structural prefixes (`# `, `> `, `- `, `1. `, `- [ ] `)
  /// receive line-start syntax styling. Enabled in Source mode; disabled inside
  /// active WYSIWYG blocks where structural prefixes are rendered outside the
  /// `TextField`.
  bool enableBlockPrefixes;

  /// Whether inline Markdown tokens (`**`, `*`, `~~`, `` ` ``, `==`, `#tag`,
  /// `[[...]]`) receive inline styling. Disabled inside fenced code blocks so
  /// code comments and operators render cleanly in monospace.
  bool enableInlineSyntax;

  /// Optional typography override (e.g. `BlinkTypography.heading1(tokens)` for
  /// an active WYSIWYG heading block) while preserving inline syntax dimming.
  TextStyle? overrideBaseStyle;

  static final RegExp _fenceLinePattern = RegExp(r'^[ \t]*```');
  static final RegExp _headingPrefixPattern = RegExp(r'^(#{1,6}[ \t]+)');
  static final RegExp _calloutPrefixPattern = RegExp(
    r'^([ \t]*>[ \t]*\[![A-Za-z]+\])',
  );
  static final RegExp _quotePrefixPattern = RegExp(r'^([ \t]*>[ \t]?)');
  static final RegExp _taskPrefixPattern = RegExp(
    r'^([ \t]*[-*][ \t]+\[[ xX>\-]\])',
  );
  static final RegExp _bulletPrefixPattern = RegExp(r'^([ \t]*[-*][ \t]+)');
  static final RegExp _orderedPrefixPattern = RegExp(r'^([ \t]*\d+\.[ \t]+)');
  static final RegExp _dividerLinePattern = RegExp(
    r'^[ \t]*(?:---+|\*\*\*+)[ \t]*$',
  );

  static final RegExp _inlineTokenPattern = RegExp(
    r'(`[^`\n]+`|!\[\[ai:[^\]]+\]\]|\[\[[^\]]+\]\]|\[[^\]\n]+\]\([^\)\n]+\)|==[^=\n]+==|\*\*[^*\n]+\*\*|~~[^~\n]+~~|(?<!\*)\*[^*\n]+\*(?!\*)|(?<![\w/#])#(?:private\b|[\p{L}\p{N}_][\p{L}\p{N}_/\-]*))',
    unicode: true,
  );

  /// Whether an OS IME pre-edit composition range is currently active.
  bool get isComposing => isValueComposing(value);

  /// Static check for active IME composition (`SPK-02` Rule 1).
  static bool isValueComposing(TextEditingValue value) =>
      value.composing.isValid && !value.composing.isCollapsed;

  /// `SPK-02` Rule 3: IME-first key event dispatcher for `FocusNode.onKeyEvent`.
  ///
  /// Whenever IME composition is active, returns [KeyEventResult.ignored] for
  /// `Enter`, `Space`, `Tab`, `Esc`, and arrow keys so the OS IME consumes the
  /// candidate-selection keystroke without submitting or hijacking focus.
  static KeyEventResult handleImeFirstKeyEvent(
    TextEditingValue value,
    KeyEvent event, {
    required VoidCallback onSubmit,
    VoidCallback? onDismissOverlay,
    VoidCallback? onSelectNextCandidate,
    VoidCallback? onSelectPreviousCandidate,
    VoidCallback? onAcceptCandidate,
    bool hasOverlay = false,
  }) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    final key = event.logicalKey;
    if (isValueComposing(value)) {
      if (_isImeNavigationOrCommitKey(key)) {
        return KeyEventResult.ignored;
      }
    }

    if (hasOverlay) {
      if (key == LogicalKeyboardKey.escape) {
        onDismissOverlay?.call();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowDown &&
          onSelectNextCandidate != null) {
        onSelectNextCandidate();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp &&
          onSelectPreviousCandidate != null) {
        onSelectPreviousCandidate();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.tab && onAcceptCandidate != null) {
        onAcceptCandidate();
        return KeyEventResult.handled;
      }
    }

    final isControlOrMeta =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (isControlOrMeta &&
        (key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter)) {
      onSubmit();
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  static bool _isImeNavigationOrCommitKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter ||
      key == LogicalKeyboardKey.space ||
      key == LogicalKeyboardKey.tab ||
      key == LogicalKeyboardKey.escape ||
      key == LogicalKeyboardKey.arrowUp ||
      key == LogicalKeyboardKey.arrowDown ||
      key == LogicalKeyboardKey.arrowLeft ||
      key == LogicalKeyboardKey.arrowRight;

  /// `SPK-02` Rule 4: Detects `[[`, `#`, or `/` trigger ONLY when
  /// `selection.isCollapsed` and IME composition is inactive.
  static AutocompleteTrigger? detectAutocompleteTrigger(
    TextEditingValue value,
  ) {
    if (isValueComposing(value)) {
      return null;
    }
    if (!value.selection.isValid || !value.selection.isCollapsed) {
      return null;
    }
    final cursor = value.selection.baseOffset;
    if (cursor < 0 || cursor > value.text.length) {
      return null;
    }

    final lineStart = value.text.lastIndexOf('\n', cursor > 0 ? cursor - 1 : 0);
    final segmentStart = lineStart < 0 ? 0 : lineStart + 1;
    final prefix = value.text.substring(segmentStart, cursor);

    // 1. `[[` wikilink trigger (allows spaces & CJK search terms until `]]`).
    final wikiIndex = prefix.lastIndexOf('[[');
    if (wikiIndex >= 0) {
      final afterOpen = prefix.substring(wikiIndex + 2);
      if (!afterOpen.contains(']]') && !afterOpen.contains('\n')) {
        return AutocompleteTrigger(
          kind: AutocompleteTriggerKind.wikiLink,
          triggerStart: segmentStart + wikiIndex,
          triggerEnd: cursor,
          query: afterOpen,
        );
      }
    }

    // 2. `#` tag trigger at line start or after whitespace.
    final hashIndex = prefix.lastIndexOf('#');
    if (hashIndex >= 0) {
      final beforeHash = hashIndex == 0 ? '' : prefix[hashIndex - 1];
      final afterHash = prefix.substring(hashIndex + 1);
      final validBoundary = hashIndex == 0 || beforeHash.trim().isEmpty;
      if (validBoundary &&
          !afterHash.contains(' ') &&
          !afterHash.contains('\t') &&
          !afterHash.startsWith('#')) {
        return AutocompleteTrigger(
          kind: AutocompleteTriggerKind.tag,
          triggerStart: segmentStart + hashIndex,
          triggerEnd: cursor,
          query: afterHash,
        );
      }
    }

    // 3. `@` book/time binding trigger at line start or after whitespace.
    final atIndex = prefix.lastIndexOf('@');
    if (atIndex >= 0) {
      final beforeAt = atIndex == 0 ? '' : prefix[atIndex - 1];
      final afterAt = prefix.substring(atIndex + 1);
      final validBoundary = atIndex == 0 || beforeAt.trim().isEmpty;
      if (validBoundary && !afterAt.contains(' ') && !afterAt.contains('\t')) {
        return AutocompleteTrigger(
          kind: AutocompleteTriggerKind.contextBind,
          triggerStart: segmentStart + atIndex,
          triggerEnd: cursor,
          query: afterAt,
        );
      }
    }

    // 4. `/` BFM snippet trigger at line start or after whitespace.
    final slashIndex = prefix.lastIndexOf('/');
    if (slashIndex >= 0) {
      final beforeSlash = slashIndex == 0 ? '' : prefix[slashIndex - 1];
      final afterSlash = prefix.substring(slashIndex + 1);
      final validBoundary = slashIndex == 0 || beforeSlash.trim().isEmpty;
      if (validBoundary &&
          !afterSlash.contains(' ') &&
          !afterSlash.contains('\t')) {
        return AutocompleteTrigger(
          kind: AutocompleteTriggerKind.slash,
          triggerStart: segmentStart + slashIndex,
          triggerEnd: cursor,
          query: afterSlash,
        );
      }
    }

    return null;
  }

  /// Replaces [trigger] range atomically with [replacement] and clears
  /// `composing` to [TextRange.empty] (`SPK-02` Rules 1 & 4).
  ///
  /// Returns `false` without mutating [value] if IME composition is active.
  bool applyAutocompleteSelection(
    AutocompleteTrigger trigger,
    String replacement,
  ) {
    if (isComposing) {
      return false;
    }
    if (trigger.triggerStart < 0 ||
        trigger.triggerEnd > text.length ||
        trigger.triggerStart > trigger.triggerEnd) {
      return false;
    }
    var replaceEnd = trigger.triggerEnd;
    if (trigger.kind == AutocompleteTriggerKind.wikiLink &&
        replacement.endsWith(']]') &&
        replaceEnd + 2 <= text.length &&
        text.substring(replaceEnd, replaceEnd + 2) == ']]') {
      replaceEnd += 2;
    }
    final nextText = text.replaceRange(
      trigger.triggerStart,
      replaceEnd,
      replacement,
    );
    final nextOffset = trigger.triggerStart + replacement.length;
    value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextOffset),
      composing: TextRange.empty,
    );
    return true;
  }

  /// Safely inserts [snippet] at the current selection when NOT composing.
  bool insertSnippetIfNotComposing(String snippet) {
    if (isComposing) {
      return false;
    }
    final sel = value.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(start, text.length) : text.length;
    final nextText = text.replaceRange(start, end, snippet);
    value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: start + snippet.length),
      composing: TextRange.empty,
    );
    return true;
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final tokens = BlinkColorTokens.of(context);
    final baseStyle =
        overrideBaseStyle ?? style ?? BlinkTypography.editorBody(tokens);
    final source = value.text;
    if (source.isEmpty) {
      return TextSpan(style: baseStyle, text: '');
    }

    final segments = _tokenizeSegments(source, baseStyle, tokens);
    final hasComposingRange =
        withComposing &&
        value.isComposingRangeValid &&
        !value.composing.isCollapsed;
    final composingStart = hasComposingRange
        ? value.composing.start.clamp(0, source.length)
        : -1;
    final composingEnd = hasComposingRange
        ? value.composing.end.clamp(0, source.length)
        : -1;

    final children = <InlineSpan>[];
    for (final seg in segments) {
      if (seg.start >= seg.end) {
        continue;
      }
      if (!hasComposingRange ||
          seg.end <= composingStart ||
          seg.start >= composingEnd) {
        children.add(
          TextSpan(
            text: source.substring(seg.start, seg.end),
            style: seg.style,
          ),
        );
        continue;
      }

      if (seg.start < composingStart) {
        children.add(
          TextSpan(
            text: source.substring(seg.start, composingStart),
            style: seg.style,
          ),
        );
      }

      final overlapStart = seg.start > composingStart
          ? seg.start
          : composingStart;
      final overlapEnd = seg.end < composingEnd ? seg.end : composingEnd;
      if (overlapStart < overlapEnd) {
        children.add(
          TextSpan(
            text: source.substring(overlapStart, overlapEnd),
            style: seg.style.merge(
              const TextStyle(decoration: TextDecoration.underline),
            ),
          ),
        );
      }

      if (seg.end > composingEnd) {
        children.add(
          TextSpan(
            text: source.substring(composingEnd, seg.end),
            style: seg.style,
          ),
        );
      }
    }

    return TextSpan(style: baseStyle, children: children);
  }

  List<_StyledSegment> _tokenizeSegments(
    String source,
    TextStyle baseStyle,
    BlinkColorTokens tokens,
  ) {
    final segments = <_StyledSegment>[];
    var lineStart = 0;
    var inFencedCode = false;

    while (lineStart < source.length) {
      final nlIndex = source.indexOf('\n', lineStart);
      final lineEnd = nlIndex < 0 ? source.length : nlIndex;
      final line = source.substring(lineStart, lineEnd);

      if (enableBlockPrefixes && _fenceLinePattern.hasMatch(line)) {
        inFencedCode = !inFencedCode;
        segments.add(
          _StyledSegment(
            lineStart,
            lineEnd,
            BlinkTypography.codeBlock(tokens, color: tokens.textMuted),
          ),
        );
      } else if (enableBlockPrefixes && inFencedCode) {
        if (lineEnd > lineStart) {
          segments.add(
            _StyledSegment(
              lineStart,
              lineEnd,
              BlinkTypography.codeBlock(tokens),
            ),
          );
        }
      } else {
        _tokenizeLine(segments, line, lineStart, lineEnd, baseStyle, tokens);
      }

      if (nlIndex >= 0) {
        segments.add(_StyledSegment(nlIndex, nlIndex + 1, baseStyle));
        lineStart = nlIndex + 1;
      } else {
        break;
      }
    }

    return segments;
  }

  void _tokenizeLine(
    List<_StyledSegment> segments,
    String line,
    int lineStart,
    int lineEnd,
    TextStyle baseStyle,
    BlinkColorTokens tokens,
  ) {
    if (line.isEmpty) {
      return;
    }

    var contentOffset = 0;
    var lineStyle = baseStyle;

    if (enableBlockPrefixes) {
      if (_dividerLinePattern.hasMatch(line)) {
        segments.add(
          _StyledSegment(
            lineStart,
            lineEnd,
            baseStyle.copyWith(color: tokens.textMuted),
          ),
        );
        return;
      }

      final headingMatch = _headingPrefixPattern.firstMatch(line);
      if (headingMatch != null) {
        final rawPrefix = headingMatch.group(1)!;
        final level = rawPrefix.trimRight().length;
        final headingStyle = BlinkTypography.headingForLevel(tokens, level);
        segments.add(
          _StyledSegment(
            lineStart,
            lineStart + headingMatch.end,
            headingStyle.copyWith(
              color: tokens.textMuted,
              fontWeight: FontWeight.w400,
            ),
          ),
        );
        contentOffset = headingMatch.end;
        lineStyle = headingStyle;
      } else {
        final calloutMatch = _calloutPrefixPattern.firstMatch(line);
        if (calloutMatch != null) {
          segments.add(
            _StyledSegment(
              lineStart,
              lineStart + calloutMatch.end,
              baseStyle.copyWith(
                color: tokens.accentPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
          );
          contentOffset = calloutMatch.end;
          lineStyle = baseStyle.copyWith(color: tokens.textSecondary);
        } else {
          final quoteMatch = _quotePrefixPattern.firstMatch(line);
          if (quoteMatch != null) {
            segments.add(
              _StyledSegment(
                lineStart,
                lineStart + quoteMatch.end,
                baseStyle.copyWith(
                  color: tokens.textMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            );
            contentOffset = quoteMatch.end;
            lineStyle = baseStyle.copyWith(color: tokens.textSecondary);
          } else {
            final taskMatch = _taskPrefixPattern.firstMatch(line);
            if (taskMatch != null) {
              segments.add(
                _StyledSegment(
                  lineStart,
                  lineStart + taskMatch.end,
                  baseStyle.copyWith(
                    color: tokens.accentPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              );
              contentOffset = taskMatch.end;
            } else {
              final bulletMatch = _bulletPrefixPattern.firstMatch(line);
              if (bulletMatch != null) {
                segments.add(
                  _StyledSegment(
                    lineStart,
                    lineStart + bulletMatch.end,
                    baseStyle.copyWith(
                      color: tokens.textMuted,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                );
                contentOffset = bulletMatch.end;
              } else {
                final orderedMatch = _orderedPrefixPattern.firstMatch(line);
                if (orderedMatch != null) {
                  segments.add(
                    _StyledSegment(
                      lineStart,
                      lineStart + orderedMatch.end,
                      baseStyle.copyWith(
                        color: tokens.textMuted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  );
                  contentOffset = orderedMatch.end;
                }
              }
            }
          }
        }
      }
    }

    if (contentOffset >= line.length) {
      return;
    }

    if (!enableInlineSyntax) {
      segments.add(
        _StyledSegment(lineStart + contentOffset, lineEnd, lineStyle),
      );
      return;
    }

    final remainder = line.substring(contentOffset);
    final baseOffset = lineStart + contentOffset;
    var cursor = 0;

    for (final match in _inlineTokenPattern.allMatches(remainder)) {
      if (match.start > cursor) {
        segments.add(
          _StyledSegment(
            baseOffset + cursor,
            baseOffset + match.start,
            lineStyle,
          ),
        );
      }

      final start = baseOffset + match.start;
      final end = baseOffset + match.end;
      final raw = match.group(0)!;
      final markerStyle = dimInlineMarkers
          ? lineStyle.copyWith(color: tokens.textMuted)
          : lineStyle;

      if (raw.startsWith('`') && raw.endsWith('`') && raw.length >= 2) {
        final codeStyle = BlinkTypography.inlineCode(tokens).copyWith(
          fontSize: lineStyle.fontSize != null
              ? (lineStyle.fontSize! * 0.9).clamp(12.0, 22.0)
              : null,
        );
        final tickStyle = dimInlineMarkers
            ? codeStyle.copyWith(color: tokens.textMuted)
            : codeStyle;
        segments.add(_StyledSegment(start, start + 1, tickStyle));
        if (end - 1 > start + 1) {
          segments.add(_StyledSegment(start + 1, end - 1, codeStyle));
        }
        segments.add(_StyledSegment(end - 1, end, tickStyle));
      } else if (raw.startsWith('![[ai:')) {
        segments.add(
          _StyledSegment(
            start,
            end,
            lineStyle.copyWith(color: tokens.textMuted),
          ),
        );
      } else if (raw.startsWith('[[')) {
        _addWikiLinkSegments(segments, start, end, raw, lineStyle, tokens);
      } else if (raw.startsWith('[') && raw.contains('](')) {
        final splitIdx = raw.indexOf('](');
        segments.add(_StyledSegment(start, start + 1, markerStyle));
        if (splitIdx > 1) {
          segments.add(
            _StyledSegment(
              start + 1,
              start + splitIdx,
              lineStyle.copyWith(
                color: tokens.accentPrimary,
                fontWeight: FontWeight.w500,
              ),
            ),
          );
        }
        segments.add(_StyledSegment(start + splitIdx, end, markerStyle));
      } else if (raw.startsWith('==') &&
          raw.endsWith('==') &&
          raw.length >= 4) {
        final markStyle = lineStyle.copyWith(
          backgroundColor: tokens.highlightMark,
        );
        final markMarkerStyle = dimInlineMarkers
            ? markStyle.copyWith(color: tokens.textMuted)
            : markStyle;
        segments.add(_StyledSegment(start, start + 2, markMarkerStyle));
        if (end - 2 > start + 2) {
          segments.add(_StyledSegment(start + 2, end - 2, markStyle));
        }
        segments.add(_StyledSegment(end - 2, end, markMarkerStyle));
      } else if (raw.startsWith('**') &&
          raw.endsWith('**') &&
          raw.length >= 4) {
        segments.add(_StyledSegment(start, start + 2, markerStyle));
        if (end - 2 > start + 2) {
          segments.add(
            _StyledSegment(
              start + 2,
              end - 2,
              lineStyle.copyWith(fontWeight: FontWeight.w600),
            ),
          );
        }
        segments.add(_StyledSegment(end - 2, end, markerStyle));
      } else if (raw.startsWith('~~') &&
          raw.endsWith('~~') &&
          raw.length >= 4) {
        segments.add(_StyledSegment(start, start + 2, markerStyle));
        if (end - 2 > start + 2) {
          segments.add(
            _StyledSegment(
              start + 2,
              end - 2,
              lineStyle.copyWith(
                color: tokens.textMuted,
                decoration: TextDecoration.lineThrough,
              ),
            ),
          );
        }
        segments.add(_StyledSegment(end - 2, end, markerStyle));
      } else if (raw.startsWith('*') && raw.endsWith('*') && raw.length >= 2) {
        segments.add(_StyledSegment(start, start + 1, markerStyle));
        if (end - 1 > start + 1) {
          segments.add(
            _StyledSegment(
              start + 1,
              end - 1,
              lineStyle.copyWith(fontStyle: FontStyle.italic),
            ),
          );
        }
        segments.add(_StyledSegment(end - 1, end, markerStyle));
      } else if (raw.startsWith('#')) {
        final isPrivate = raw.toLowerCase() == '#private';
        segments.add(
          _StyledSegment(
            start,
            end,
            lineStyle.copyWith(
              color: isPrivate ? tokens.privacyPrivate : tokens.accentPrimary,
              fontWeight: isPrivate ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        );
      } else {
        segments.add(_StyledSegment(start, end, lineStyle));
      }

      cursor = match.end;
    }

    if (cursor < remainder.length) {
      segments.add(_StyledSegment(baseOffset + cursor, lineEnd, lineStyle));
    }
  }

  void _addWikiLinkSegments(
    List<_StyledSegment> out,
    int start,
    int end,
    String raw,
    TextStyle baseStyle,
    BlinkColorTokens tokens,
  ) {
    final muted = baseStyle.copyWith(color: tokens.textMuted);
    final accent = baseStyle.copyWith(
      color: tokens.accentPrimary,
      fontWeight: FontWeight.w500,
    );
    final pipeOffset = raw.indexOf('|');
    if (pipeOffset > 2 && pipeOffset < raw.length - 3) {
      // Muted `[[target|` + accented `Label` + muted `]]` (exact 1:1 length).
      out.add(_StyledSegment(start, start + pipeOffset + 1, muted));
      out.add(_StyledSegment(start + pipeOffset + 1, end - 2, accent));
      out.add(_StyledSegment(end - 2, end, muted));
      return;
    }
    out.add(_StyledSegment(start, start + 2, muted));
    if (end - 2 > start + 2) {
      out.add(_StyledSegment(start + 2, end - 2, accent));
    }
    out.add(_StyledSegment(end - 2, end, muted));
  }

  static const List<AutocompleteCandidate> _slashSnippets =
      <AutocompleteCandidate>[
        AutocompleteCandidate(
          label: '/insight',
          subtitle: '插入洞察提示块',
          insertText: '> [!insight] 洞察\n> ',
        ),
        AutocompleteCandidate(
          label: '/note',
          subtitle: '插入说明提示块',
          insertText: '> [!note] 说明\n> ',
        ),
        AutocompleteCandidate(
          label: '/warning',
          subtitle: '插入警示提示块',
          insertText: '> [!warning] 提示\n> ',
        ),
        AutocompleteCandidate(
          label: '/fold',
          subtitle: '插入折叠块',
          insertText: ':::fold 折叠标题\n内容\n:::\n',
        ),
        AutocompleteCandidate(
          label: '/task',
          subtitle: '插入待办项 - [ ]',
          insertText: '- [ ] ',
        ),
        AutocompleteCandidate(
          label: '/mark',
          subtitle: '插入 ==高亮== 片段',
          insertText: '==高亮内容==',
        ),
      ];

  static const List<AutocompleteCandidate> _atSnippets =
      <AutocompleteCandidate>[
        AutocompleteCandidate(
          label: '@t[00:00]',
          subtitle: '插入音频时间戳定位 @t[mm:ss]',
          insertText: '@t[00:00] ',
        ),
        AutocompleteCandidate(
          label: '@book:',
          subtitle: '绑定书目上下文 @book:<id>|《书名》',
          insertText: '@book:',
        ),
      ];

  /// Returns static autocomplete suggestions for slash (`/`) and context-bind
  /// (`@`) triggers shared across Format 2 Markdown editors and quick capture.
  static List<AutocompleteCandidate> queryStaticAutocompleteCandidates(
    AutocompleteTrigger trigger,
  ) {
    final queryLower = trigger.query.trim().toLowerCase();
    final source = switch (trigger.kind) {
      AutocompleteTriggerKind.contextBind => _atSnippets,
      AutocompleteTriggerKind.slash => _slashSnippets,
      AutocompleteTriggerKind.tag ||
      AutocompleteTriggerKind.wikiLink => const <AutocompleteCandidate>[],
    };
    if (source.isEmpty) {
      return const <AutocompleteCandidate>[];
    }
    final nextCandidates = <AutocompleteCandidate>[];
    for (final item in source) {
      if (queryLower.isEmpty ||
          item.label.toLowerCase().contains(queryLower) ||
          item.subtitle.toLowerCase().contains(queryLower)) {
        nextCandidates.add(item);
      }
    }
    return List<AutocompleteCandidate>.unmodifiable(nextCandidates);
  }
}
