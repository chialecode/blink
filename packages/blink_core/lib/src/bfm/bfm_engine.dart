import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:meta/meta.dart';

import '../models/blink_models.dart';
import '../utils/uuid_v7.dart';

/// Parsed endogenous task line inside a BFM v1 document.
@immutable
final class BfmTaskItem {
  const BfmTaskItem({
    required this.lineIndex,
    required this.status,
    required this.title,
  });

  final int lineIndex;
  final TaskStatus status;
  final String title;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BfmTaskItem &&
          lineIndex == other.lineIndex &&
          status == other.status &&
          title == other.title;

  @override
  int get hashCode => Object.hash(lineIndex, status, title);
}

/// Parsed BFM v1 link, book context bind, or AI read-only embed pointer.
@immutable
final class BfmParsedLink {
  const BfmParsedLink({
    required this.targetKind,
    this.targetId,
    this.anchor,
    required this.label,
    required this.isContextBind,
  });

  final BfmLinkTargetKind targetKind;
  final String? targetId;
  final String? anchor;
  final String label;
  final bool isContextBind;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BfmParsedLink &&
          targetKind == other.targetKind &&
          targetId == other.targetId &&
          anchor == other.anchor &&
          label == other.label &&
          isContextBind == other.isContextBind;

  @override
  int get hashCode =>
      Object.hash(targetKind, targetId, anchor, label, isContextBind);
}

/// Parsed BFM v1 audio timestamp (`@t[mm:ss]` or `@t[hh:mm:ss]`).
@immutable
final class BfmTimestamp {
  const BfmTimestamp({required this.seconds, required this.displayText});

  final int seconds;
  final String displayText;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BfmTimestamp &&
          seconds == other.seconds &&
          displayText == other.displayText;

  @override
  int get hashCode => Object.hash(seconds, displayText);
}

/// Parsed ATX Markdown heading (`#`..`######`) used for file outlines.
@immutable
final class BfmHeading {
  const BfmHeading({
    required this.level,
    required this.title,
    required this.lineIndex,
  });

  final int level;
  final String title;
  final int lineIndex;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BfmHeading &&
          level == other.level &&
          title == other.title &&
          lineIndex == other.lineIndex;

  @override
  int get hashCode => Object.hash(level, title, lineIndex);
}

/// Syntax kind of a link or embed occurrence extracted from Markdown.
enum BfmRawLinkKind {
  wikilink('wikilink'),
  wikiEmbed('wiki_embed'),
  markdownLink('markdown_link'),
  markdownImage('markdown_image'),
  legacyEntry('legacy_entry'),
  legacyBook('legacy_book'),
  legacyBlob('legacy_blob'),
  aiEmbed('ai_embed');

  const BfmRawLinkKind(this.wireValue);

  final String wireValue;

  static BfmRawLinkKind? tryParse(String? raw) {
    if (raw == null) {
      return null;
    }
    for (final value in BfmRawLinkKind.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// A single link or embed occurrence with exact UTF-16 offsets in the source text.
@immutable
final class BfmRawLinkOccurrence {
  const BfmRawLinkOccurrence({
    required this.kind,
    required this.lineIndex,
    required this.startOffset,
    required this.endOffset,
    required this.rawMatch,
    required this.rawTarget,
    this.displayText,
    this.anchor,
    this.title,
    this.legacyId,
    this.isAngleBracketed = false,
    this.isBookContextBind = false,
  });

  final BfmRawLinkKind kind;
  final int lineIndex;
  final int startOffset;
  final int endOffset;
  final String rawMatch;
  final String rawTarget;
  final String? displayText;
  final String? anchor;
  final String? title;
  final String? legacyId;
  final bool isAngleBracketed;
  final bool isBookContextBind;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BfmRawLinkOccurrence &&
          kind == other.kind &&
          lineIndex == other.lineIndex &&
          startOffset == other.startOffset &&
          endOffset == other.endOffset &&
          rawMatch == other.rawMatch &&
          rawTarget == other.rawTarget &&
          displayText == other.displayText &&
          anchor == other.anchor &&
          title == other.title &&
          legacyId == other.legacyId &&
          isAngleBracketed == other.isAngleBracketed &&
          isBookContextBind == other.isBookContextBind;

  @override
  int get hashCode => Object.hash(
    kind,
    lineIndex,
    startOffset,
    endOffset,
    rawMatch,
    rawTarget,
    displayText,
    anchor,
    title,
    legacyId,
    isAngleBracketed,
    isBookContextBind,
  );
}

/// Single-pass extraction output used by format 2 Markdown derivation (`SPK-FV-02`).
@immutable
final class BfmIndexExtraction {
  BfmIndexExtraction({
    required this.document,
    required this.plainText,
    this.title,
    required List<BfmHeading> headings,
    required List<BfmRawLinkOccurrence> linkOccurrences,
  }) : headings = List<BfmHeading>.unmodifiable(headings),
       linkOccurrences = List<BfmRawLinkOccurrence>.unmodifiable(
         linkOccurrences,
       );

  final BfmDocument document;
  final String plainText;
  final String? title;
  final List<BfmHeading> headings;
  final List<BfmRawLinkOccurrence> linkOccurrences;
}

/// Structured analysis result produced by [BfmEngine.parse].
@immutable
final class BfmDocument {
  BfmDocument({
    required this.rawMd,
    required List<String> tags,
    required this.hasPrivateToken,
    required List<BfmParsedLink> links,
    required List<BfmTaskItem> tasks,
    required List<BfmTimestamp> timestamps,
    required List<String> aiEmbedIds,
    this.sourceRefId,
    required this.isSimpleFastPath,
  }) : tags = List<String>.unmodifiable(tags),
       links = List<BfmParsedLink>.unmodifiable(links),
       tasks = List<BfmTaskItem>.unmodifiable(tasks),
       timestamps = List<BfmTimestamp>.unmodifiable(timestamps),
       aiEmbedIds = List<String>.unmodifiable(aiEmbedIds);

  final String rawMd;
  final List<String> tags;
  final bool hasPrivateToken;
  final List<BfmParsedLink> links;
  final List<BfmTaskItem> tasks;
  final List<BfmTimestamp> timestamps;
  final List<String> aiEmbedIds;
  final String? sourceRefId;
  final bool isSimpleFastPath;
}

/// Callback resolving a BFM link to a mirror-relative Markdown link target.
typedef MirrorLinkResolver = String Function(
  BfmParsedLink link,
  PrivacyLevel currentEntryPrivacy,
);

/// Pure Dart BFM v1 (BLINK Flavored Markdown) parser, plain-text extractor,
/// Surface 1 semantic HTML compiler, and 10-year GFM mirror exporter.
class BfmEngine {
  const BfmEngine();

  static const BlinkHtmlSanitizer _sanitizer = BlinkHtmlSanitizer();

  /// Parses all 9 BFM v1 primitives + CJK-friendly emphasis (`#650`).
  BfmDocument parse(String bodyMd) {
    final normalized = _normalizeLineEndings(bodyMd);
    final lines = normalized.split('\n');

    final tags = <String>[];
    final seenTags = <String>{};
    var hasPrivateToken = false;
    final links = <BfmParsedLink>[];
    final tasks = <BfmTaskItem>[];
    final timestamps = <BfmTimestamp>[];
    final aiEmbedIds = <String>[];
    String? sourceRefId;

    var hasComplexBlock = false;
    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.isEmpty) {
        continue;
      }
      final firstUnit = _firstNonSpaceUnit(line);
      if (firstUnit < 0) {
        continue;
      }
      if (firstUnit == _backtickUnit || firstUnit == _tildeUnit) {
        final fenceMatch = _fencePattern.firstMatch(line);
        if (fenceMatch != null) {
          hasComplexBlock = true;
          final marker = fenceMatch.group(1)!;
          if (!inFence) {
            inFence = true;
            fenceChar = marker[0];
            fenceLen = marker.length;
          } else if (marker[0] == fenceChar &&
              marker.length >= fenceLen &&
              line.trim().length == marker.length) {
            inFence = false;
          }
          continue;
        }
      }
      if (inFence) {
        continue;
      }

      final mask = _scanLineCharFlags(line);

      if (!hasComplexBlock) {
        if ((firstUnit == _gtUnit && _calloutStartPattern.hasMatch(line)) ||
            (firstUnit == _colonUnit && _foldStartPattern.hasMatch(line)) ||
            ((mask & _flagDollar) != 0 &&
                (_blockMathFencePattern.hasMatch(line) ||
                    _singleLineBlockMathPattern.hasMatch(line))) ||
            (firstUnit == _lBracketUnit &&
                _footnoteDefPattern.hasMatch(line)) ||
            ((mask & _flagDash) != 0 &&
                _tableSeparatorPattern.hasMatch(line)) ||
            ((mask & _flagLt) != 0 && _detailsTagPattern.hasMatch(line))) {
          hasComplexBlock = true;
        }
      }

      if ((firstUnit == _dashUnit || firstUnit == _starUnit) &&
          (mask & _flagLBracket) != 0) {
        final taskMatch = _taskLinePattern.firstMatch(line);
        if (taskMatch != null) {
          final marker = taskMatch.group(3)!;
          final status = TaskStatus.fromBfmMarker(marker);
          if (status != null) {
            tasks.add(
              BfmTaskItem(
                lineIndex: i,
                status: status,
                title: taskMatch.group(4)!.trim(),
              ),
            );
          }
        }
      }

      // Fast path: lines without `[`, `@`, or `#` cannot contain links, embeds,
      // book binds, timestamps, `#private`, or `#tags`.
      if ((mask & (_flagLBracket | _flagAt | _flagHash)) == 0) {
        continue;
      }

      var text = line;
      if ((mask & _flagBacktick) != 0) {
        text = _maskInlineCodeSpans(text).masked;
      }
      if ((mask & _flagColon) != 0 &&
          (text.contains('http://') || text.contains('https://'))) {
        text = _maskUrls(text).masked;
      }

      // 1. AI read-only embeds `![[ai:<uuid>|label]]`
      if ((mask & _flagLBracket) != 0 && text.contains('![[ai:')) {
        text = text.replaceAllMapped(_aiEmbedPattern, (m) {
          hasComplexBlock = true;
          final id = m.group(1)!;
          final label = (m.group(2) ?? '').trim();
          aiEmbedIds.add(id);
          links.add(
            BfmParsedLink(
              targetKind: BfmLinkTargetKind.ai,
              targetId: id,
              label: label.isEmpty ? 'AI 派生视图' : label,
              isContextBind: false,
            ),
          );
          return ' ';
        });
      }

      // 2. Wiki links `[[...]]`
      if ((mask & _flagLBracket) != 0 && text.contains('[[')) {
        text = text.replaceAllMapped(_wikiLinkPattern, (m) {
          final parsed = _parseWikiLinkInner(m.group(1)!);
          if (parsed != null) {
            links.add(parsed);
          }
          return ' ';
        });
      }

      // 3. `@book:<uuid>(#anchor)?(|label)?`
      if ((mask & _flagAt) != 0 && text.contains('@book:')) {
        text = text.replaceAllMapped(_bookBindPattern, (m) {
          final id = m.group(1)!;
          final anchor = m.group(2);
          final rawLabel = m.group(3)?.trim();
          final label = (rawLabel == null || rawLabel.isEmpty) ? id : rawLabel;
          sourceRefId ??= id;
          links.add(
            BfmParsedLink(
              targetKind: BfmLinkTargetKind.source,
              targetId: id,
              anchor: anchor,
              label: label,
              isContextBind: true,
            ),
          );
          return ' ';
        });
      }

      // 4. `@t[mm:ss]` / `@t[hh:mm:ss]`
      if ((mask & _flagAt) != 0 && text.contains('@t[')) {
        text = text.replaceAllMapped(_timestampPattern, (m) {
          final ts = _parseTimestamp(m.group(1)!);
          if (ts != null) {
            timestamps.add(ts);
          }
          return ' ';
        });
      }

      // 5. `#private` & `#tags` (skip markdown heading prefix `# Heading`)
      if ((mask & _flagHash) != 0 && text.contains('#')) {
        final tagScanLine = firstUnit == _hashUnit
            ? text.replaceFirst(_headingPrefixPattern, '')
            : text;
        if (tagScanLine.contains('#')) {
          for (final match in _hashTokenPattern.allMatches(tagScanLine)) {
            final rawTag = match.group(1)!;
            if (_isHexColorToken(rawTag)) {
              continue;
            }
            if (rawTag.toLowerCase() == 'private') {
              hasPrivateToken = true;
              continue;
            }
            final normalizedTag = rawTag.toLowerCase();
            if (_isValidTagPath(normalizedTag) && seenTags.add(normalizedTag)) {
              tags.add(normalizedTag);
            }
          }
        }
      }
    }

    return BfmDocument(
      rawMd: bodyMd,
      tags: tags,
      hasPrivateToken: hasPrivateToken,
      links: links,
      tasks: tasks,
      timestamps: timestamps,
      aiEmbedIds: aiEmbedIds,
      sourceRefId: sourceRefId,
      isSimpleFastPath: !hasComplexBlock,
    );
  }

  /// Single-pass Markdown extraction for format 2 indexing (`SPK-FV-02`):
  /// computes [BfmDocument], FTS5 plain text, ATX heading outline, and all
  /// link/embed occurrences with exact UTF-16 offsets in [bodyMd] in one scan.
  BfmIndexExtraction extractForIndex(String bodyMd) {
    final tags = <String>[];
    final seenTags = <String>{};
    var hasPrivateToken = false;
    final links = <BfmParsedLink>[];
    final tasks = <BfmTaskItem>[];
    final timestamps = <BfmTimestamp>[];
    final aiEmbedIds = <String>[];
    String? sourceRefId;

    final headings = <BfmHeading>[];
    String? firstTitle;
    final linkOccurrences = <BfmRawLinkOccurrence>[];
    final bodyOut = <String>[];
    final footnotesOut = <String>[];

    var hasComplexBlock = false;
    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;
    var inBlockMath = false;

    final length = bodyMd.length;
    var pos = 0;
    var lineIndex = 0;

    while (pos <= length) {
      final lineStart = pos;
      var lineEnd = pos;
      while (lineEnd < length) {
        final unit = bodyMd.codeUnitAt(lineEnd);
        if (unit == 0x0A || unit == 0x0D) {
          break;
        }
        lineEnd++;
      }
      final rawLine = bodyMd.substring(lineStart, lineEnd);
      if (lineEnd < length) {
        if (bodyMd.codeUnitAt(lineEnd) == 0x0D &&
            lineEnd + 1 < length &&
            bodyMd.codeUnitAt(lineEnd + 1) == 0x0A) {
          pos = lineEnd + 2;
        } else {
          pos = lineEnd + 1;
        }
      } else {
        pos = length + 1;
      }
      final currentLineIndex = lineIndex++;

      if (rawLine.isEmpty) {
        continue;
      }
      final firstUnit = _firstNonSpaceUnit(rawLine);
      if (firstUnit < 0) {
        continue;
      }

      // Fenced code blocks.
      if (firstUnit == _backtickUnit || firstUnit == _tildeUnit) {
        final fenceMatch = _fencePattern.firstMatch(rawLine);
        if (fenceMatch != null) {
          hasComplexBlock = true;
          final marker = fenceMatch.group(1)!;
          if (!inFence) {
            inFence = true;
            fenceChar = marker[0];
            fenceLen = marker.length;
          } else if (marker[0] == fenceChar &&
              marker.length >= fenceLen &&
              rawLine.trim().length == marker.length) {
            inFence = false;
          }
          continue;
        }
      }
      if (inFence) {
        final trimmed = rawLine.trim();
        if (trimmed.isNotEmpty) {
          bodyOut.add(trimmed);
        }
        continue;
      }

      final mask = _scanLineCharFlags(rawLine);

      // Block math `$$ ... $$` (for both parse complex check and plain text).
      if ((mask & _flagDollar) != 0 &&
          _blockMathFencePattern.hasMatch(rawLine)) {
        hasComplexBlock = true;
        inBlockMath = !inBlockMath;
        continue;
      }
      if (inBlockMath) {
        final trimmed = rawLine.trim();
        if (trimmed.isNotEmpty) {
          bodyOut.add(trimmed);
        }
        // Still run parse extraction only if needed (math body rarely has tags,
        // wait: parse() does NOT skip block math, so check inline tokens if any).
        if ((mask & (_flagLBracket | _flagAt | _flagHash)) != 0) {
          _extractBfmInlineTokens(
            rawLine,
            firstUnit: firstUnit,
            mask: mask,
            tags: tags,
            seenTags: seenTags,
            links: links,
            timestamps: timestamps,
            aiEmbedIds: aiEmbedIds,
            onPrivate: () => hasPrivateToken = true,
            onComplex: () => hasComplexBlock = true,
            onSourceRef: (id) => sourceRefId ??= id,
          );
        }
        continue;
      }

      if ((mask & _flagDollar) != 0) {
        final singleMath = _singleLineBlockMathPattern.firstMatch(rawLine);
        if (singleMath != null) {
          hasComplexBlock = true;
          final expr = singleMath.group(1)!.trim();
          if (expr.isNotEmpty) {
            bodyOut.add(expr);
          }
          if ((mask & (_flagLBracket | _flagAt | _flagHash)) != 0) {
            _extractBfmInlineTokens(
              rawLine,
              firstUnit: firstUnit,
              mask: mask,
              tags: tags,
              seenTags: seenTags,
              links: links,
              timestamps: timestamps,
              aiEmbedIds: aiEmbedIds,
              onPrivate: () => hasPrivateToken = true,
              onComplex: () => hasComplexBlock = true,
              onSourceRef: (id) => sourceRefId ??= id,
            );
          }
          continue;
        }
      }

      // Headings (ATX `# .. ######`) for outline & file title.
      if (firstUnit == _hashUnit) {
        final headingMatch = _atxHeadingPattern.firstMatch(rawLine);
        if (headingMatch != null) {
          final level = headingMatch.group(1)!.length;
          final headingText = _stripInlineToPlainText(headingMatch.group(2)!);
          if (headingText.isNotEmpty) {
            headings.add(
              BfmHeading(
                level: level,
                title: headingText,
                lineIndex: currentLineIndex,
              ),
            );
            firstTitle ??= headingText;
          }
        }
      }

      // Complex block detection.
      var matchedBlockPlain = false;
      if (firstUnit == _colonUnit) {
        final foldStart = _foldStartPattern.firstMatch(rawLine);
        if (foldStart != null) {
          hasComplexBlock = true;
          final title = (foldStart.group(1) ?? '').trim();
          if (title.isNotEmpty) {
            bodyOut.add(_stripInlineToPlainText(title));
          }
          matchedBlockPlain = true;
        } else if (_foldEndPattern.hasMatch(rawLine)) {
          matchedBlockPlain = true;
        }
      } else if (firstUnit == _gtUnit) {
        final calloutStart = _calloutStartPattern.firstMatch(rawLine);
        if (calloutStart != null) {
          hasComplexBlock = true;
          final title = (calloutStart.group(3) ?? '').trim();
          if (title.isNotEmpty) {
            bodyOut.add(_stripInlineToPlainText(title));
          }
          matchedBlockPlain = true;
        }
      } else if (firstUnit == _lBracketUnit) {
        final fnDef = _footnoteDefPattern.firstMatch(rawLine);
        if (fnDef != null) {
          hasComplexBlock = true;
          final fnText = _stripInlineToPlainText(fnDef.group(2)!);
          if (fnText.isNotEmpty) {
            footnotesOut.add(fnText);
          }
          matchedBlockPlain = true;
        }
      }

      if (!hasComplexBlock &&
          (((mask & _flagDash) != 0 &&
                  _tableSeparatorPattern.hasMatch(rawLine)) ||
              ((mask & _flagLt) != 0 &&
                  _detailsTagPattern.hasMatch(rawLine)))) {
        hasComplexBlock = true;
      }

      // Tasks.
      RegExpMatch? taskMatch;
      if ((firstUnit == _dashUnit || firstUnit == _starUnit) &&
          (mask & _flagLBracket) != 0) {
        taskMatch = _taskLinePattern.firstMatch(rawLine);
        if (taskMatch != null) {
          final marker = taskMatch.group(3)!;
          final status = TaskStatus.fromBfmMarker(marker);
          if (status != null) {
            tasks.add(
              BfmTaskItem(
                lineIndex: currentLineIndex,
                status: status,
                title: taskMatch.group(4)!.trim(),
              ),
            );
          }
        }
      }

      // BFM inline tokens (`tags`, `hasPrivateToken`, `links`, `timestamps`, `aiEmbedIds`).
      if ((mask & (_flagLBracket | _flagAt | _flagHash)) != 0) {
        _extractBfmInlineTokens(
          rawLine,
          firstUnit: firstUnit,
          mask: mask,
          tags: tags,
          seenTags: seenTags,
          links: links,
          timestamps: timestamps,
          aiEmbedIds: aiEmbedIds,
          onPrivate: () => hasPrivateToken = true,
          onComplex: () => hasComplexBlock = true,
          onSourceRef: (id) => sourceRefId ??= id,
        );
      }

      // Link & embed occurrences with exact UTF-16 offsets in `bodyMd`.
      if ((mask & (_flagLBracket | _flagAt | _flagColon)) != 0) {
        _extractLineLinkOccurrences(
          rawLine,
          lineIndex: currentLineIndex,
          lineStartOffset: lineStart,
          mask: mask,
          out: linkOccurrences,
        );
      }

      // Plain text extraction for FTS5.
      if (!matchedBlockPlain) {
        var line = rawLine;
        var effectiveFirst = firstUnit;
        if (effectiveFirst == _gtUnit) {
          line = line.replaceFirst(_blockquotePrefixPattern, '');
          effectiveFirst = _firstNonSpaceUnit(line);
        }
        if (effectiveFirst == _hashUnit) {
          line = line.replaceFirst(_headingPrefixPattern, '');
        }
        if (taskMatch != null && identical(line, rawLine)) {
          line = taskMatch.group(4)!;
        } else {
          final lineTask =
              (effectiveFirst == _dashUnit || effectiveFirst == _starUnit) &&
                  line.contains('[')
              ? _taskLinePattern.firstMatch(line)
              : null;
          if (lineTask != null) {
            line = lineTask.group(4)!;
          } else if (effectiveFirst == _dashUnit ||
              effectiveFirst == _starUnit ||
              effectiveFirst == _plusUnit ||
              (effectiveFirst >= _digit0Unit &&
                  effectiveFirst <= _digit9Unit)) {
            line = line.replaceFirst(_listMarkerPrefixPattern, '');
          }
        }
        if ((mask & _flagDash) != 0 && _tableSeparatorPattern.hasMatch(line)) {
          continue;
        }
        if ((mask & _flagLt) != 0) {
          line = line.replaceAll(_detailsSummaryStripPattern, ' ');
        }
        final plain = _stripInlineToPlainText(line);
        if (plain.isNotEmpty) {
          bodyOut.add(plain);
        }
      }
    }

    final combined = <String>[...bodyOut, ...footnotesOut];
    final joinedPlain = combined.join('\n');
    final plainText = (joinedPlain.contains('  ') || joinedPlain.contains('\t'))
        ? joinedPlain.replaceAll(_multiHorizWsPattern, ' ').trim()
        : joinedPlain.trim();

    return BfmIndexExtraction(
      document: BfmDocument(
        rawMd: bodyMd,
        tags: tags,
        hasPrivateToken: hasPrivateToken,
        links: links,
        tasks: tasks,
        timestamps: timestamps,
        aiEmbedIds: aiEmbedIds,
        sourceRefId: sourceRefId,
        isSimpleFastPath: !hasComplexBlock,
      ),
      plainText: plainText,
      title: firstTitle,
      headings: headings,
      linkOccurrences: linkOccurrences,
    );
  }

  void _extractBfmInlineTokens(
    String line, {
    required int firstUnit,
    required int mask,
    required List<String> tags,
    required Set<String> seenTags,
    required List<BfmParsedLink> links,
    required List<BfmTimestamp> timestamps,
    required List<String> aiEmbedIds,
    required void Function() onPrivate,
    required void Function() onComplex,
    required void Function(String id) onSourceRef,
  }) {
    var text = line;
    if ((mask & _flagBacktick) != 0) {
      text = _maskInlineCodeSpans(text).masked;
    }
    if ((mask & _flagColon) != 0 &&
        (text.contains('http://') || text.contains('https://'))) {
      text = _maskUrls(text).masked;
    }

    if ((mask & _flagLBracket) != 0 && text.contains('![[ai:')) {
      text = text.replaceAllMapped(_aiEmbedPattern, (m) {
        onComplex();
        final id = m.group(1)!;
        final label = (m.group(2) ?? '').trim();
        aiEmbedIds.add(id);
        links.add(
          BfmParsedLink(
            targetKind: BfmLinkTargetKind.ai,
            targetId: id,
            label: label.isEmpty ? 'AI 派生视图' : label,
            isContextBind: false,
          ),
        );
        return ' ';
      });
    }

    if ((mask & _flagLBracket) != 0 && text.contains('[[')) {
      text = text.replaceAllMapped(_wikiLinkPattern, (m) {
        final parsed = _parseWikiLinkInner(m.group(1)!);
        if (parsed != null) {
          links.add(parsed);
        }
        return ' ';
      });
    }

    if ((mask & _flagAt) != 0 && text.contains('@book:')) {
      text = text.replaceAllMapped(_bookBindPattern, (m) {
        final id = m.group(1)!;
        final anchor = m.group(2);
        final rawLabel = m.group(3)?.trim();
        final label = (rawLabel == null || rawLabel.isEmpty) ? id : rawLabel;
        onSourceRef(id);
        links.add(
          BfmParsedLink(
            targetKind: BfmLinkTargetKind.source,
            targetId: id,
            anchor: anchor,
            label: label,
            isContextBind: true,
          ),
        );
        return ' ';
      });
    }

    if ((mask & _flagAt) != 0 && text.contains('@t[')) {
      text = text.replaceAllMapped(_timestampPattern, (m) {
        final ts = _parseTimestamp(m.group(1)!);
        if (ts != null) {
          timestamps.add(ts);
        }
        return ' ';
      });
    }

    if ((mask & _flagHash) != 0 && text.contains('#')) {
      final tagScanLine = firstUnit == _hashUnit
          ? text.replaceFirst(_headingPrefixPattern, '')
          : text;
      if (tagScanLine.contains('#')) {
        for (final match in _hashTokenPattern.allMatches(tagScanLine)) {
          final rawTag = match.group(1)!;
          if (_isHexColorToken(rawTag)) {
            continue;
          }
          if (rawTag.toLowerCase() == 'private') {
            onPrivate();
            continue;
          }
          final normalizedTag = rawTag.toLowerCase();
          if (_isValidTagPath(normalizedTag) && seenTags.add(normalizedTag)) {
            tags.add(normalizedTag);
          }
        }
      }
    }
  }

  /// Removes standalone `#private` tag tokens outside fenced code blocks,
  /// inline code spans, URLs, wiki links, AI embeds, and context binds while
  /// preserving all other Markdown syntax and original line endings.
  String stripPrivateTokens(String bodyMd) {
    if (bodyMd.isEmpty) {
      return bodyMd;
    }
    final usesCrlf = bodyMd.contains('\r\n');
    final separator = usesCrlf ? '\r\n' : '\n';
    final lines = _normalizeLineEndings(bodyMd).split('\n');

    final processed = <({String text, bool droppedPrivateOnly})>[];
    var changed = false;
    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;

    for (final line in lines) {
      final fenceMatch = _fencePattern.firstMatch(line);
      if (fenceMatch != null) {
        final marker = fenceMatch.group(1)!;
        if (!inFence) {
          inFence = true;
          fenceChar = marker[0];
          fenceLen = marker.length;
        } else if (marker[0] == fenceChar &&
            marker.length >= fenceLen &&
            line.trim().length == marker.length) {
          inFence = false;
        }
        processed.add((text: line, droppedPrivateOnly: false));
        continue;
      }
      if (inFence) {
        processed.add((text: line, droppedPrivateOnly: false));
        continue;
      }

      final stripped = _stripPrivateTokensFromLine(line);
      if (stripped.changed) {
        changed = true;
      }
      processed.add((
        text: stripped.text,
        droppedPrivateOnly: stripped.wasPrivateOnlyLine,
      ));
    }

    if (!changed) {
      return bodyMd;
    }

    final outLines = <String>[];
    var prevWasDropped = false;
    for (var i = 0; i < processed.length; i++) {
      final item = processed[i];
      if (item.droppedPrivateOnly) {
        if (outLines.isNotEmpty &&
            outLines.last.trim().isEmpty &&
            i + 1 < processed.length &&
            processed[i + 1].text.trim().isEmpty &&
            !processed[i + 1].droppedPrivateOnly) {
          outLines.removeLast();
        }
        prevWasDropped = true;
        continue;
      }
      if (prevWasDropped && outLines.isEmpty && item.text.trim().isEmpty) {
        prevWasDropped = false;
        continue;
      }
      prevWasDropped = false;
      outLines.add(item.text);
    }

    if (prevWasDropped) {
      while (outLines.isNotEmpty && outLines.last.trim().isEmpty) {
        outLines.removeLast();
      }
    }

    return outLines.join(separator);
  }

  ({String text, bool changed, bool wasPrivateOnlyLine})
  _stripPrivateTokensFromLine(String line) {
    final codeMask = _maskInlineCodeSpans(line);
    final urlMask = _maskUrls(codeMask.masked);
    final protectedTokens = <String, String>{};
    var protectedIdx = 0;

    String maskProtected(String raw) {
      final key = '\uE014PROT${protectedIdx++}\uE015';
      protectedTokens[key] = raw;
      return key;
    }

    var text = urlMask.masked;
    text = text.replaceAllMapped(
      _aiEmbedPattern,
      (m) => maskProtected(m.group(0)!),
    );
    text = text.replaceAllMapped(
      _wikiLinkPattern,
      (m) => maskProtected(m.group(0)!),
    );
    text = text.replaceAllMapped(
      _bookBindPattern,
      (m) => maskProtected(m.group(0)!),
    );
    text = text.replaceAllMapped(
      _timestampPattern,
      (m) => maskProtected(m.group(0)!),
    );

    final headingMatch = _headingPrefixPattern.firstMatch(text);
    final headingPrefix = headingMatch?.group(0) ?? '';
    var body = headingMatch != null
        ? text.substring(headingPrefix.length)
        : text;

    var strippedAny = false;
    while (true) {
      final matches = _hashTokenPattern
          .allMatches(body)
          .where((m) => m.group(1)!.toLowerCase() == 'private')
          .toList(growable: false);
      if (matches.isEmpty) {
        break;
      }
      strippedAny = true;
      for (final m in matches.reversed) {
        final before = body.substring(0, m.start);
        final after = body.substring(m.end);
        final beforeEndsWs =
            before.isNotEmpty &&
            (before.endsWith(' ') || before.endsWith('\t'));
        final afterStartsWs =
            after.isNotEmpty &&
            (after.startsWith(' ') || after.startsWith('\t'));

        if (before.trim().isEmpty) {
          body = '$before${after.replaceFirst(_leadingHorizWsPattern, '')}';
        } else if (after.trim().isEmpty) {
          body =
              '${before.replaceFirst(_trailingHorizWsPattern, '')}${after.replaceFirst(_leadingHorizWsPattern, '')}';
        } else if (beforeEndsWs && afterStartsWs) {
          body =
              '${before.replaceFirst(_trailingHorizWsPattern, '')} ${after.replaceFirst(_leadingHorizWsPattern, '')}';
        } else {
          body = '$before$after';
        }
      }
    }
    if (!strippedAny) {
      return (text: line, changed: false, wasPrivateOnlyLine: false);
    }

    var restored = '$headingPrefix$body';
    for (final entry in protectedTokens.entries) {
      restored = restored.replaceAll(entry.key, entry.value);
    }
    restored = urlMask.restore(restored);
    restored = codeMask.restore(restored);

    final wasPrivateOnly = headingPrefix.isEmpty && restored.trim().isEmpty;
    if (wasPrivateOnly) {
      return (text: '', changed: true, wasPrivateOnlyLine: true);
    }
    return (text: restored, changed: true, wasPrivateOnlyLine: false);
  }

  /// Extracts FTS5 plain text: strips UUIDs, `#private`, `@t[...]`, `![[ai:...]]`
  /// (`INV-01` / `INV-09`), and Markdown/BFM syntax markers.
  String toPlainText(String bodyMd) {
    final normalized = _normalizeLineEndings(bodyMd);
    final lines = normalized.split('\n');
    final bodyOut = <String>[];
    final footnotesOut = <String>[];

    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;
    var inBlockMath = false;

    for (final rawLine in lines) {
      if (rawLine.isEmpty) {
        continue;
      }
      final firstUnit = _firstNonSpaceUnit(rawLine);
      if (firstUnit < 0) {
        continue;
      }
      if (firstUnit == _backtickUnit || firstUnit == _tildeUnit) {
        final fenceMatch = _fencePattern.firstMatch(rawLine);
        if (fenceMatch != null) {
          final marker = fenceMatch.group(1)!;
          if (!inFence) {
            inFence = true;
            fenceChar = marker[0];
            fenceLen = marker.length;
          } else if (marker[0] == fenceChar &&
              marker.length >= fenceLen &&
              rawLine.trim().length == marker.length) {
            inFence = false;
          }
          continue;
        }
      }
      if (inFence) {
        final trimmed = rawLine.trim();
        if (trimmed.isNotEmpty) {
          bodyOut.add(trimmed);
        }
        continue;
      }

      final mask = _scanLineCharFlags(rawLine);

      if ((mask & _flagDollar) != 0 &&
          _blockMathFencePattern.hasMatch(rawLine)) {
        inBlockMath = !inBlockMath;
        continue;
      }
      if (inBlockMath) {
        final trimmed = rawLine.trim();
        if (trimmed.isNotEmpty) {
          bodyOut.add(trimmed);
        }
        continue;
      }

      if ((mask & _flagDollar) != 0) {
        final singleMath = _singleLineBlockMathPattern.firstMatch(rawLine);
        if (singleMath != null) {
          final expr = singleMath.group(1)!.trim();
          if (expr.isNotEmpty) {
            bodyOut.add(expr);
          }
          continue;
        }
      }

      if (firstUnit == _colonUnit) {
        final foldStart = _foldStartPattern.firstMatch(rawLine);
        if (foldStart != null) {
          final title = (foldStart.group(1) ?? '').trim();
          if (title.isNotEmpty) {
            bodyOut.add(_stripInlineToPlainText(title));
          }
          continue;
        }
        if (_foldEndPattern.hasMatch(rawLine)) {
          continue;
        }
      }

      if (firstUnit == _gtUnit) {
        final calloutStart = _calloutStartPattern.firstMatch(rawLine);
        if (calloutStart != null) {
          final title = (calloutStart.group(3) ?? '').trim();
          if (title.isNotEmpty) {
            bodyOut.add(_stripInlineToPlainText(title));
          }
          continue;
        }
      }

      if (firstUnit == _lBracketUnit) {
        final fnDef = _footnoteDefPattern.firstMatch(rawLine);
        if (fnDef != null) {
          final fnText = _stripInlineToPlainText(fnDef.group(2)!);
          if (fnText.isNotEmpty) {
            footnotesOut.add(fnText);
          }
          continue;
        }
      }

      var line = rawLine;
      var effectiveFirst = firstUnit;
      // Strip blockquote prefix.
      if (effectiveFirst == _gtUnit) {
        line = line.replaceFirst(_blockquotePrefixPattern, '');
        effectiveFirst = _firstNonSpaceUnit(line);
      }
      // Strip heading hashes.
      if (effectiveFirst == _hashUnit) {
        line = line.replaceFirst(_headingPrefixPattern, '');
      }
      // Strip task prefix or unordered/ordered list marker.
      if ((effectiveFirst == _dashUnit || effectiveFirst == _starUnit) &&
          line.contains('[')) {
        final taskMatch = _taskLinePattern.firstMatch(line);
        if (taskMatch != null) {
          line = taskMatch.group(4)!;
        } else {
          line = line.replaceFirst(_listMarkerPrefixPattern, '');
        }
      } else if (effectiveFirst == _dashUnit ||
          effectiveFirst == _starUnit ||
          effectiveFirst == _plusUnit ||
          (effectiveFirst >= _digit0Unit && effectiveFirst <= _digit9Unit)) {
        line = line.replaceFirst(_listMarkerPrefixPattern, '');
      }
      // Skip table separator rows.
      if ((mask & _flagDash) != 0 && _tableSeparatorPattern.hasMatch(line)) {
        continue;
      }
      // Strip raw <details>/<summary> tags.
      if ((mask & _flagLt) != 0) {
        line = line.replaceAll(_detailsSummaryStripPattern, ' ');
      }

      final plain = _stripInlineToPlainText(line);
      if (plain.isNotEmpty) {
        bodyOut.add(plain);
      }
    }

    final combined = <String>[...bodyOut, ...footnotesOut];
    final joined = combined.join('\n');
    return (joined.contains('  ') || joined.contains('\t'))
        ? joined.replaceAll(_multiHorizWsPattern, ' ').trim()
        : joined.trim();
  }

  /// Compiles BFM v1 to sanitized Surface 1 semantic HTML using locked `<blink-*>` tags
  /// (`HtmlProducer.userBfm`), redacting links targeting [privateTargetIds] under
  /// [PrivacyScope.normalOnly] (`INV-03`, `INV-13`).
  String toSemanticHtml(
    String bodyMd, {
    PrivacyScope viewerScope = PrivacyScope.localWithPrivate,
    Set<String> privateTargetIds = const <String>{},
  }) {
    final normalized = _normalizeLineEndings(bodyMd);
    final rawHtml = _compileDocumentToRawHtml(
      normalized,
      viewerScope: viewerScope,
      privateTargetIds: privateTargetIds,
    );
    final sanitized = _sanitizer.sanitize(
      rawHtml,
      options: SanitizeOptions(
        profile: SanitizeProfile.surface1Native,
        producer: HtmlProducer.userBfm,
        privacyScope: viewerScope,
      ),
    );
    return sanitized.html;
  }

  /// Convenience alias for [toSemanticHtml].
  String compileToHtml(
    String bodyMd, {
    PrivacyScope viewerScope = PrivacyScope.localWithPrivate,
    Set<String> privateTargetIds = const <String>{},
  }) => toSemanticHtml(
    bodyMd,
    viewerScope: viewerScope,
    privateTargetIds: privateTargetIds,
  );

  /// Redacts cross-privacy BFM references (`[[entry:<privateId>...]]`, `@book:<privateId>...`,
  /// `![[ai:<privateId>...]]`) inside raw Markdown before returning a `normal` entry to a
  /// `normal_only` external AI reader (`INV-03`).
  String redactPrivateReferences(
    String bodyMd, {
    required Set<String> privateTargetIds,
  }) {
    if (privateTargetIds.isEmpty) {
      return bodyMd;
    }
    final lines = _normalizeLineEndings(bodyMd).split('\n');
    final out = <String>[];
    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;

    for (final line in lines) {
      final fenceMatch = _fencePattern.firstMatch(line);
      if (fenceMatch != null) {
        final marker = fenceMatch.group(1)!;
        if (!inFence) {
          inFence = true;
          fenceChar = marker[0];
          fenceLen = marker.length;
        } else if (marker[0] == fenceChar &&
            marker.length >= fenceLen &&
            line.trim().length == marker.length) {
          inFence = false;
        }
        out.add(line);
        continue;
      }
      if (inFence) {
        out.add(line);
        continue;
      }

      final masked = _maskInlineCodeSpans(line);
      var text = masked.masked;
      text = text.replaceAllMapped(_aiEmbedPattern, (m) {
        final id = m.group(1)!;
        if (privateTargetIds.contains(id)) {
          return '[private-ref]';
        }
        return m.group(0)!;
      });
      text = text.replaceAllMapped(_wikiLinkPattern, (m) {
        final parsed = _parseWikiLinkInner(m.group(1)!);
        if (parsed != null &&
            parsed.targetId != null &&
            privateTargetIds.contains(parsed.targetId)) {
          return '[private-ref]';
        }
        return m.group(0)!;
      });
      text = text.replaceAllMapped(_bookBindPattern, (m) {
        final id = m.group(1)!;
        if (privateTargetIds.contains(id)) {
          return '[private-ref]';
        }
        return m.group(0)!;
      });
      out.add(masked.restore(text));
    }
    return out.join('\n');
  }

  /// Compiles BFM v1 to 10-year readable standard GFM per `docs/design/data-and-sync.md` §5.3.
  String toMirrorMarkdown(
    String bodyMd, {
    required MirrorLinkResolver linkResolver,
    required PrivacyLevel entryPrivacy,
    Set<String> privateTargetIds = const <String>{},
  }) {
    final lines = _normalizeLineEndings(bodyMd).split('\n');
    final out = <String>[];
    var i = 0;
    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;

    while (i < lines.length) {
      final line = lines[i];
      final fenceMatch = _fencePattern.firstMatch(line);
      if (fenceMatch != null) {
        final marker = fenceMatch.group(1)!;
        if (!inFence) {
          inFence = true;
          fenceChar = marker[0];
          fenceLen = marker.length;
        } else if (marker[0] == fenceChar &&
            marker.length >= fenceLen &&
            line.trim().length == marker.length) {
          inFence = false;
        }
        out.add(line);
        i += 1;
        continue;
      }
      if (inFence) {
        out.add(line);
        i += 1;
        continue;
      }

      // Fold block -> standard `<details><summary>...</summary>`.
      final foldStart = _foldStartPattern.firstMatch(line);
      if (foldStart != null) {
        final title = (foldStart.group(1) ?? '').trim();
        final summary = title.isEmpty ? '折叠内容' : title;
        final inner = <String>[];
        i += 1;
        while (i < lines.length && !_foldEndPattern.hasMatch(lines[i])) {
          inner.add(lines[i]);
          i += 1;
        }
        if (i < lines.length && _foldEndPattern.hasMatch(lines[i])) {
          i += 1;
        }
        final innerMirror = toMirrorMarkdown(
          inner.join('\n'),
          linkResolver: linkResolver,
          entryPrivacy: entryPrivacy,
          privateTargetIds: privateTargetIds,
        );
        out.add('<details><summary>${_escapeHtml(summary)}</summary>');
        if (innerMirror.isNotEmpty) {
          out.add('');
          out.add(innerMirror);
          out.add('');
        }
        out.add('</details>');
        continue;
      }

      // Callout -> standard Markdown blockquote header.
      final calloutStart = _calloutStartPattern.firstMatch(line);
      if (calloutStart != null) {
        final kind = calloutStart.group(1)!.toLowerCase();
        final rawTitle = (calloutStart.group(3) ?? '').trim();
        final prefix = _calloutMirrorLabel(kind);
        final header = rawTitle.isEmpty ? prefix : '$prefix · $rawTitle';
        out.add('> **$header**');
        i += 1;
        while (i < lines.length && _blockquoteLinePattern.hasMatch(lines[i])) {
          final innerLine = _blockquoteLinePattern
              .firstMatch(lines[i])!
              .group(1)!;
          final converted = _convertInlineForMirror(
            innerLine,
            linkResolver: linkResolver,
            entryPrivacy: entryPrivacy,
            privateTargetIds: privateTargetIds,
          );
          out.add('> $converted');
          i += 1;
        }
        continue;
      }

      // Endogenous task checkbox downgrade (`[>]` and `[-]`).
      final taskMatch = _taskLinePattern.firstMatch(line);
      if (taskMatch != null) {
        final indent = taskMatch.group(1)!;
        final bullet = taskMatch.group(2)!;
        final marker = taskMatch.group(3)!;
        final title = _convertInlineForMirror(
          taskMatch.group(4)!,
          linkResolver: linkResolver,
          entryPrivacy: entryPrivacy,
          privateTargetIds: privateTargetIds,
        );
        if (marker == '>') {
          out.add('$indent$bullet [ ] [顺延] $title');
        } else if (marker == '-') {
          out.add('$indent$bullet [x] ~~[放弃]~~ $title');
        } else {
          out.add('$indent$bullet [$marker] $title');
        }
        i += 1;
        continue;
      }

      out.add(
        _convertInlineForMirror(
          line,
          linkResolver: linkResolver,
          entryPrivacy: entryPrivacy,
          privateTargetIds: privateTargetIds,
        ),
      );
      i += 1;
    }

    return out.join('\n');
  }

  /// Updates a single endogenous task checkbox (`lineIndex`) in [bodyMd] without
  /// altering any other byte.
  String toggleTaskLine(
    String bodyMd, {
    required int lineIndex,
    required TaskStatus newStatus,
  }) {
    final usesCrlf = bodyMd.contains('\r\n');
    final separator = usesCrlf ? '\r\n' : '\n';
    final lines = bodyMd.split(separator);
    if (lineIndex < 0 || lineIndex >= lines.length) {
      throw RangeError.range(lineIndex, 0, lines.length - 1, 'lineIndex');
    }
    final line = lines[lineIndex];
    final match = _taskLinePattern.firstMatch(line);
    if (match == null) {
      throw ArgumentError.value(
        lineIndex,
        'lineIndex',
        'Line $lineIndex is not a BFM v1 task item',
      );
    }
    final indent = match.group(1)!;
    final bullet = match.group(2)!;
    final title = match.group(4)!;
    // Preserve exact spacing between bullet and `[` and between `]` and title.
    final bracketStart = line.indexOf('[', indent.length + bullet.length);
    if (bracketStart < 0 || bracketStart + 2 >= line.length) {
      lines[lineIndex] = '$indent$bullet [${newStatus.bfmMarker}] $title';
    } else {
      lines[lineIndex] =
          '${line.substring(0, bracketStart + 1)}'
          '${newStatus.bfmMarker}'
          '${line.substring(bracketStart + 2)}';
    }
    return lines.join(separator);
  }

  String _compileDocumentToRawHtml(
    String normalized, {
    required PrivacyScope viewerScope,
    required Set<String> privateTargetIds,
    bool collectFootnotes = true,
  }) {
    final lines = normalized.split('\n');
    final footnoteDefs = <String, String>{};
    final footnoteOrder = <String>[];
    final bodyLines = <String>[];

    // Pass 1: extract top-level footnote definitions outside fenced code blocks.
    if (collectFootnotes) {
      var inFence = false;
      var fenceChar = '';
      var fenceLen = 0;
      for (final line in lines) {
        final fenceMatch = _fencePattern.firstMatch(line);
        if (fenceMatch != null) {
          final marker = fenceMatch.group(1)!;
          if (!inFence) {
            inFence = true;
            fenceChar = marker[0];
            fenceLen = marker.length;
          } else if (marker[0] == fenceChar &&
              marker.length >= fenceLen &&
              line.trim().length == marker.length) {
            inFence = false;
          }
          bodyLines.add(line);
          continue;
        }
        if (!inFence) {
          final fnDef = _footnoteDefPattern.firstMatch(line);
          if (fnDef != null) {
            final id = fnDef.group(1)!;
            final content = fnDef.group(2)!.trim();
            if (!footnoteDefs.containsKey(id)) {
              footnoteOrder.add(id);
            }
            footnoteDefs[id] = content;
            continue;
          }
        }
        bodyLines.add(line);
      }
    } else {
      bodyLines.addAll(lines);
    }

    final fnNumbers = <String, int>{};
    for (var idx = 0; idx < footnoteOrder.length; idx++) {
      fnNumbers[footnoteOrder[idx]] = idx + 1;
    }

    // Pass 2: segment into standard Markdown chunks vs custom BFM blocks
    // (callout, fold, block math, task lists).
    final htmlChunks = <String>[];
    final mdBuffer = <String>[];

    void flushMdBuffer() {
      if (mdBuffer.isEmpty) {
        return;
      }
      final chunk = mdBuffer.join('\n');
      mdBuffer.clear();
      if (chunk.trim().isEmpty) {
        return;
      }
      htmlChunks.add(
        _compileMarkdownChunk(
          chunk,
          viewerScope: viewerScope,
          privateTargetIds: privateTargetIds,
          footnoteNumbers: fnNumbers,
        ),
      );
    }

    var i = 0;
    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;

    while (i < bodyLines.length) {
      final line = bodyLines[i];
      final fenceMatch = _fencePattern.firstMatch(line);
      if (fenceMatch != null) {
        final marker = fenceMatch.group(1)!;
        if (!inFence) {
          inFence = true;
          fenceChar = marker[0];
          fenceLen = marker.length;
        } else if (marker[0] == fenceChar &&
            marker.length >= fenceLen &&
            line.trim().length == marker.length) {
          inFence = false;
        }
        mdBuffer.add(line);
        i += 1;
        continue;
      }
      if (inFence) {
        mdBuffer.add(line);
        i += 1;
        continue;
      }

      // Block math `$$ ... $$`
      if (_blockMathFencePattern.hasMatch(line)) {
        flushMdBuffer();
        final mathLines = <String>[];
        i += 1;
        while (i < bodyLines.length &&
            !_blockMathFencePattern.hasMatch(bodyLines[i])) {
          mathLines.add(bodyLines[i]);
          i += 1;
        }
        if (i < bodyLines.length &&
            _blockMathFencePattern.hasMatch(bodyLines[i])) {
          i += 1;
        }
        htmlChunks.add(
          '<blink-math display="block">${_escapeHtml(mathLines.join('\n').trim())}</blink-math>',
        );
        continue;
      }

      final singleBlockMath = _singleLineBlockMathPattern.firstMatch(line);
      if (singleBlockMath != null) {
        flushMdBuffer();
        htmlChunks.add(
          '<blink-math display="block">${_escapeHtml(singleBlockMath.group(1)!.trim())}</blink-math>',
        );
        i += 1;
        continue;
      }

      // Fold block `:::fold Title ... :::`
      final foldStart = _foldStartPattern.firstMatch(line);
      if (foldStart != null) {
        flushMdBuffer();
        final rawTitle = (foldStart.group(1) ?? '').trim();
        final summary = rawTitle.isEmpty ? '折叠内容' : rawTitle;
        final inner = <String>[];
        i += 1;
        while (i < bodyLines.length &&
            !_foldEndPattern.hasMatch(bodyLines[i])) {
          inner.add(bodyLines[i]);
          i += 1;
        }
        if (i < bodyLines.length && _foldEndPattern.hasMatch(bodyLines[i])) {
          i += 1;
        }
        final innerHtml = _compileDocumentToRawHtml(
          inner.join('\n'),
          viewerScope: viewerScope,
          privateTargetIds: privateTargetIds,
          collectFootnotes: false,
        );
        htmlChunks.add(
          '<details><summary>${_escapeHtml(summary)}</summary>$innerHtml</details>',
        );
        continue;
      }

      // Callout block `> [!type](-|+)? Title`
      final calloutStart = _calloutStartPattern.firstMatch(line);
      if (calloutStart != null) {
        flushMdBuffer();
        final kind = calloutStart.group(1)!.toLowerCase();
        final foldFlag = calloutStart.group(2);
        final rawTitle = (calloutStart.group(3) ?? '').trim();
        final title = rawTitle.isEmpty ? _calloutDefaultTitle(kind) : rawTitle;
        final inner = <String>[];
        i += 1;
        while (i < bodyLines.length &&
            _blockquoteLinePattern.hasMatch(bodyLines[i])) {
          inner.add(_blockquoteLinePattern.firstMatch(bodyLines[i])!.group(1)!);
          i += 1;
        }
        final innerHtml = _compileDocumentToRawHtml(
          inner.join('\n'),
          viewerScope: viewerScope,
          privateTargetIds: privateTargetIds,
          collectFootnotes: false,
        );
        if (foldFlag == '-' || foldFlag == '+') {
          final openAttr = foldFlag == '+' ? ' open' : '';
          htmlChunks.add(
            '<details class="callout callout-$kind"$openAttr>'
            '<summary>${_escapeHtml(title)}</summary>$innerHtml</details>',
          );
        } else {
          htmlChunks.add(
            '<aside class="callout callout-$kind">'
            '<p class="callout-title">${_escapeHtml(title)}</p>$innerHtml</aside>',
          );
        }
        continue;
      }

      // Endogenous task list group
      if (_taskLinePattern.hasMatch(line)) {
        flushMdBuffer();
        final items = StringBuffer('<ul class="task-list">');
        while (i < bodyLines.length &&
            _taskLinePattern.hasMatch(bodyLines[i])) {
          final m = _taskLinePattern.firstMatch(bodyLines[i])!;
          final status =
              TaskStatus.fromBfmMarker(m.group(3)!) ?? TaskStatus.open;
          final itemHtml = _compileInlineFragment(
            m.group(4)!.trim(),
            viewerScope: viewerScope,
            privateTargetIds: privateTargetIds,
            footnoteNumbers: fnNumbers,
          );
          items.write(
            '<li class="task-item" data-task-status="${status.wireValue}">$itemHtml</li>',
          );
          i += 1;
        }
        items.write('</ul>');
        htmlChunks.add(items.toString());
        continue;
      }

      mdBuffer.add(line);
      i += 1;
    }

    flushMdBuffer();

    if (collectFootnotes && footnoteOrder.isNotEmpty) {
      final fnBuf = StringBuffer('<section class="footnotes"><ol>');
      for (final id in footnoteOrder) {
        final safeId = _sanitizeFootnoteId(id);
        final contentHtml = _compileInlineFragment(
          footnoteDefs[id] ?? '',
          viewerScope: viewerScope,
          privateTargetIds: privateTargetIds,
          footnoteNumbers: fnNumbers,
        );
        fnBuf.write('<li id="fn-$safeId">$contentHtml</li>');
      }
      fnBuf.write('</ol></section>');
      htmlChunks.add(fnBuf.toString());
    }

    return htmlChunks.join('\n');
  }

  String _compileMarkdownChunk(
    String chunk, {
    required PrivacyScope viewerScope,
    required Set<String> privateTargetIds,
    required Map<String, int> footnoteNumbers,
  }) {
    final placeholders = <String, String>{};
    var nextId = 0;

    String registerPlaceholder(String html) {
      final token = '\uE020PH${nextId++}\uE021';
      placeholders[token] = html;
      return token;
    }

    final lines = chunk.split('\n');
    final processedLines = <String>[];
    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;

    for (final line in lines) {
      final fenceMatch = _fencePattern.firstMatch(line);
      if (fenceMatch != null) {
        final marker = fenceMatch.group(1)!;
        if (!inFence) {
          inFence = true;
          fenceChar = marker[0];
          fenceLen = marker.length;
        } else if (marker[0] == fenceChar &&
            marker.length >= fenceLen &&
            line.trim().length == marker.length) {
          inFence = false;
        }
        processedLines.add(line);
        continue;
      }
      if (inFence) {
        processedLines.add(line);
        continue;
      }

      processedLines.add(
        _preprocessInlineLine(
          line,
          viewerScope: viewerScope,
          privateTargetIds: privateTargetIds,
          footnoteNumbers: footnoteNumbers,
          registerPlaceholder: registerPlaceholder,
        ),
      );
    }

    final compiled = md.markdownToHtml(
      processedLines.join('\n'),
      extensionSet: md.ExtensionSet.gitHubWeb,
      encodeHtml: false,
    );

    var restored = compiled;
    // Restore placeholders (reverse order handles nested placeholders if any).
    for (final entry in placeholders.entries.toList().reversed) {
      restored = restored.replaceAll(entry.key, entry.value);
    }
    return restored.trim();
  }

  String _compileInlineFragment(
    String text, {
    required PrivacyScope viewerScope,
    required Set<String> privateTargetIds,
    required Map<String, int> footnoteNumbers,
  }) {
    final html = _compileMarkdownChunk(
      text,
      viewerScope: viewerScope,
      privateTargetIds: privateTargetIds,
      footnoteNumbers: footnoteNumbers,
    );
    if (html.startsWith('<p>') &&
        html.endsWith('</p>') &&
        html.indexOf('<p>', 3) < 0) {
      return html.substring(3, html.length - 4);
    }
    return html;
  }

  String _preprocessInlineLine(
    String line, {
    required PrivacyScope viewerScope,
    required Set<String> privateTargetIds,
    required Map<String, int> footnoteNumbers,
    required String Function(String html) registerPlaceholder,
  }) {
    final codeMask = _maskInlineCodeSpans(line);
    var text = codeMask.masked;

    // Protect allowed `<details>`, `<details open>`, `</details>`, `<summary>`, `</summary>`.
    text = text.replaceAllMapped(_allowedRawDetailsPattern, (m) {
      return registerPlaceholder(m.group(0)!.toLowerCase());
    });

    // Escape all remaining raw HTML tags and HTML comments as opaque placeholders
    // so package:markdown cannot decode `&lt;` entities back into live HTML tags.
    text = text.replaceAllMapped(_htmlCommentPattern, (m) {
      return registerPlaceholder(_escapeHtml(m.group(0)!));
    });
    text = text.replaceAllMapped(_rawHtmlTagPattern, (m) {
      return registerPlaceholder(_escapeHtml(m.group(0)!));
    });

    // 1. AI embed `![[ai:<uuid>|label]]`
    text = text.replaceAllMapped(_aiEmbedPattern, (m) {
      final id = m.group(1)!;
      final label = (m.group(2) ?? '').trim();
      final display = label.isEmpty ? 'AI 派生视图' : label;
      if (viewerScope == PrivacyScope.normalOnly &&
          privateTargetIds.contains(id)) {
        return registerPlaceholder('[private-ref]');
      }
      return registerPlaceholder(
        '<blink-embed id="$id" kind="ai">${_escapeHtml(display)}</blink-embed>',
      );
    });

    // 2. Wiki links `[[...]]`
    text = text.replaceAllMapped(_wikiLinkPattern, (m) {
      final parsed = _parseWikiLinkInner(m.group(1)!);
      if (parsed == null) {
        return m.group(0)!;
      }
      if (viewerScope == PrivacyScope.normalOnly &&
          parsed.targetId != null &&
          privateTargetIds.contains(parsed.targetId)) {
        return registerPlaceholder('[private-ref]');
      }
      final attrs = StringBuffer();
      if (parsed.anchor != null) {
        attrs.write(' anchor="${_escapeAttr(parsed.anchor!)}"');
      }
      if (parsed.targetId != null) {
        attrs.write(' id="${_escapeAttr(parsed.targetId!)}"');
      }
      attrs.write(' kind="${parsed.targetKind.wireValue}"');
      return registerPlaceholder(
        '<blink-ref$attrs>${_escapeHtml(parsed.label)}</blink-ref>',
      );
    });

    // 3. `@book:<uuid>(#anchor)?(|label)?`
    text = text.replaceAllMapped(_bookBindPattern, (m) {
      final id = m.group(1)!;
      final anchor = m.group(2);
      final rawLabel = m.group(3)?.trim();
      final label = (rawLabel == null || rawLabel.isEmpty) ? id : rawLabel;
      if (viewerScope == PrivacyScope.normalOnly &&
          privateTargetIds.contains(id)) {
        return registerPlaceholder('[private-ref]');
      }
      final attrs = StringBuffer();
      if (anchor != null) {
        attrs.write(' anchor="${_escapeAttr(anchor)}"');
      }
      attrs.write(' data-bind="context" id="$id" kind="source"');
      return registerPlaceholder(
        '<blink-ref$attrs>${_escapeHtml(label)}</blink-ref>',
      );
    });

    // 4. `@t[mm:ss]` / `@t[hh:mm:ss]`
    text = text.replaceAllMapped(_timestampPattern, (m) {
      final ts = _parseTimestamp(m.group(1)!);
      if (ts == null) {
        return m.group(0)!;
      }
      return registerPlaceholder(
        '<blink-time sec="${ts.seconds}">${_escapeHtml(ts.displayText)}</blink-time>',
      );
    });

    // 5. Inline math `$...$` (strict non-whitespace inner boundaries, not currency `$5`)
    text = text.replaceAllMapped(_inlineMathPattern, (m) {
      final expr = m.group(1)!;
      return registerPlaceholder(
        '<blink-math display="inline">${_escapeHtml(expr)}</blink-math>',
      );
    });

    // 6. Highlight `==...==`
    text = text.replaceAllMapped(_markPattern, (m) {
      final inner = _restoreMaskedCodeAsHtml(
        _escapeHtml(m.group(1)!),
        codeMask,
      );
      return registerPlaceholder('<mark>$inner</mark>');
    });

    // 7. Footnote inline reference `[^id]`
    text = text.replaceAllMapped(_footnoteRefPattern, (m) {
      final id = m.group(1)!;
      final safeId = _sanitizeFootnoteId(id);
      final displayNum = footnoteNumbers[id]?.toString() ?? id;
      return registerPlaceholder(
        '<sup><a href="#fn-$safeId">[${_escapeHtml(displayNum)}]</a></sup>',
      );
    });

    // 8. Protect URLs before scanning `#tags` / `#private`
    final urlMask = _maskUrls(text);
    text = urlMask.masked;

    // Preserve markdown ATX heading prefix `# ` at start of line
    final headingMatch = _headingPrefixPattern.firstMatch(text);
    final headingPrefix = headingMatch?.group(0) ?? '';
    var bodyAfterHeading = headingMatch != null
        ? text.substring(headingPrefix.length)
        : text;

    bodyAfterHeading = bodyAfterHeading.replaceAllMapped(_hashTokenPattern, (
      m,
    ) {
      final rawTag = m.group(1)!;
      if (_isHexColorToken(rawTag)) {
        return m.group(0)!;
      }
      if (rawTag.toLowerCase() == 'private') {
        return registerPlaceholder(
          '<blink-tag data-privacy="private" name="private">🔒 #private</blink-tag>',
        );
      }
      if (!_isValidTagPath(rawTag)) {
        return m.group(0)!;
      }
      return registerPlaceholder(
        '<blink-tag name="${_escapeAttr(rawTag)}">#${_escapeHtml(rawTag)}</blink-tag>',
      );
    });

    text = urlMask.restore('$headingPrefix$bodyAfterHeading');

    // 9. CJK-friendly emphasis (`#650`): resolve `***...***`, `**...**`, `*...*`
    // touching CJK / fullwidth punctuation so `这是**“中文”**测试` and `**结论。**下句` render cleanly.
    text = _applyCjkEmphasis(
      text,
      codeMask: codeMask,
      registerPlaceholder: registerPlaceholder,
    );

    return codeMask.restore(text);
  }

  String _applyCjkEmphasis(
    String text, {
    required _MaskedText codeMask,
    required String Function(String html) registerPlaceholder,
  }) {
    var out = text;
    // Bold + italic `***...***` when touching CJK or CJK punctuation.
    out = out.replaceAllMapped(_cjkBoldItalicPattern, (m) {
      final inner = _restoreMaskedCodeAsHtml(m.group(1)!, codeMask);
      if (!_containsCjkOrFullwidth(m.group(0)!) &&
          !_isAdjacentToCjk(out, m.start, m.end)) {
        return m.group(0)!;
      }
      return registerPlaceholder('<em><strong>$inner</strong></em>');
    });
    // Bold `**...**`
    out = out.replaceAllMapped(_cjkBoldPattern, (m) {
      final inner = _restoreMaskedCodeAsHtml(m.group(1)!, codeMask);
      if (!_containsCjkOrFullwidth(m.group(0)!) &&
          !_isAdjacentToCjk(out, m.start, m.end)) {
        return m.group(0)!;
      }
      return registerPlaceholder('<strong>$inner</strong>');
    });
    // Italic `*...*` (skip list bullet `* ` at start of line)
    out = out.replaceAllMapped(_cjkItalicPattern, (m) {
      final inner = _restoreMaskedCodeAsHtml(m.group(1)!, codeMask);
      if (!_containsCjkOrFullwidth(m.group(0)!) &&
          !_isAdjacentToCjk(out, m.start, m.end)) {
        return m.group(0)!;
      }
      return registerPlaceholder('<em>$inner</em>');
    });
    return out;
  }

  String _stripInlineToPlainText(String line) {
    final mask = _scanLineCharFlags(line);
    if ((mask & _inlinePlainStripMask) == 0) {
      return (line.contains('  ') || line.contains('\t'))
          ? line.replaceAll(_multiHorizWsPattern, ' ').trim()
          : line.trim();
    }
    var text = line;
    // Strip inline code backticks while preserving code content.
    if ((mask & _flagBacktick) != 0) {
      text = text.replaceAllMapped(_inlineCodeStripPattern, (m) => m.group(1)!);
    }
    // Strip AI embeds completely (`INV-01` / `INV-09`).
    if ((mask & _flagLBracket) != 0) {
      if (text.contains('![[ai:')) {
        text = text.replaceAll(_aiEmbedPattern, ' ');
      }
      // Wiki links -> label only (strip UUID & anchor).
      if (text.contains('[[')) {
        text = text.replaceAllMapped(_wikiLinkPattern, (m) {
          final parsed = _parseWikiLinkInner(m.group(1)!);
          return parsed?.label ?? '';
        });
      }
    }
    if ((mask & _flagAt) != 0) {
      // `@book:<uuid>|Label` -> Label only.
      if (text.contains('@book:')) {
        text = text.replaceAllMapped(_bookBindPattern, (m) {
          final label = m.group(3)?.trim();
          return (label == null || label.isEmpty) ? '' : label;
        });
      }
      // Strip `@t[...]` audio timestamps completely.
      if (text.contains('@t[')) {
        text = text.replaceAll(_timestampPattern, ' ');
      }
    }
    // Inline math -> keep expression, strip `$`.
    if ((mask & _flagDollar) != 0) {
      text = text.replaceAllMapped(_inlineMathPattern, (m) => m.group(1)!);
    }
    // Highlight `==...==` -> keep text.
    if ((mask & _flagEquals) != 0 && text.contains('==')) {
      text = text.replaceAllMapped(_markPattern, (m) => m.group(1)!);
    }
    if ((mask & _flagLBracket) != 0) {
      // Footnote inline markers `[^1]` -> strip.
      if (text.contains('[^')) {
        text = text.replaceAll(_footnoteRefPattern, '');
      }
      // Standard Markdown links `[text](url)` -> keep `text`.
      if (text.contains('](')) {
        text = text.replaceAllMapped(_mdLinkStripPattern, (m) => m.group(1)!);
      }
    }
    // `#private` -> strip; `#parent/child` -> `parent child`.
    if ((mask & _flagHash) != 0 && text.contains('#')) {
      if ((mask & _flagColon) != 0 &&
          (text.contains('http://') || text.contains('https://'))) {
        final urlMask = _maskUrls(text);
        var tagClean = urlMask.masked.replaceAllMapped(_hashTokenPattern, (m) {
          final rawTag = m.group(1)!;
          if (_isHexColorToken(rawTag)) {
            return m.group(0)!;
          }
          if (rawTag.toLowerCase() == 'private') {
            return ' ';
          }
          return rawTag.replaceAll('/', ' ');
        });
        text = urlMask.restore(tagClean);
      } else {
        text = text.replaceAllMapped(_hashTokenPattern, (m) {
          final rawTag = m.group(1)!;
          if (_isHexColorToken(rawTag)) {
            return m.group(0)!;
          }
          if (rawTag.toLowerCase() == 'private') {
            return ' ';
          }
          return rawTag.replaceAll('/', ' ');
        });
      }
    }
    // Strip emphasis / strikethrough delimiters.
    if ((mask & _flagEmphasis) != 0) {
      text = text.replaceAll(_emphasisDelimiterStripPattern, '');
    }
    return (text.contains('  ') || text.contains('\t'))
        ? text.replaceAll(_multiHorizWsPattern, ' ').trim()
        : text.trim();
  }

  String _convertInlineForMirror(
    String line, {
    required MirrorLinkResolver linkResolver,
    required PrivacyLevel entryPrivacy,
    required Set<String> privateTargetIds,
  }) {
    final codeMask = _maskInlineCodeSpans(line);
    var text = codeMask.masked;

    // 1. AI embed `![[ai:<uuid>|label]]`
    text = text.replaceAllMapped(_aiEmbedPattern, (m) {
      final id = m.group(1)!;
      final label = (m.group(2) ?? '').trim();
      final display = label.isEmpty ? 'AI 派生视图' : label;
      if (entryPrivacy == PrivacyLevel.normal &&
          privateTargetIds.contains(id)) {
        return '[$display (私密条目)]';
      }
      final link = BfmParsedLink(
        targetKind: BfmLinkTargetKind.ai,
        targetId: id,
        label: display,
        isContextBind: false,
      );
      final resolved = linkResolver(link, entryPrivacy);
      return resolved;
    });

    // 2. Wiki links `[[...]]`
    text = text.replaceAllMapped(_wikiLinkPattern, (m) {
      final parsed = _parseWikiLinkInner(m.group(1)!);
      if (parsed == null) {
        return m.group(0)!;
      }
      if (entryPrivacy == PrivacyLevel.normal &&
          parsed.targetId != null &&
          privateTargetIds.contains(parsed.targetId)) {
        return '[${parsed.label} (私密条目)]';
      }
      return linkResolver(parsed, entryPrivacy);
    });

    // 3. `@book:<uuid>(#anchor)?(|label)?`
    text = text.replaceAllMapped(_bookBindPattern, (m) {
      final id = m.group(1)!;
      final anchor = m.group(2);
      final rawLabel = m.group(3)?.trim();
      final label = (rawLabel == null || rawLabel.isEmpty) ? id : rawLabel;
      if (entryPrivacy == PrivacyLevel.normal &&
          privateTargetIds.contains(id)) {
        return '[$label (私密条目)]';
      }
      final link = BfmParsedLink(
        targetKind: BfmLinkTargetKind.source,
        targetId: id,
        anchor: anchor,
        label: label,
        isContextBind: true,
      );
      return linkResolver(link, entryPrivacy);
    });

    // 4. `@t[14:25]` -> `` `14:25` ``
    text = text.replaceAllMapped(_timestampPattern, (m) {
      final ts = _parseTimestamp(m.group(1)!);
      if (ts == null) {
        return m.group(0)!;
      }
      return '`${ts.displayText}`';
    });

    // 5. `==highlight==` -> `<mark>highlight</mark>`
    text = text.replaceAllMapped(
      _markPattern,
      (m) => '<mark>${m.group(1)!}</mark>',
    );

    return codeMask.restore(text);
  }
}

BfmParsedLink? _parseWikiLinkInner(String inner) {
  final trimmed = inner.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  final pipeIdx = trimmed.indexOf('|');
  final targetSpec = (pipeIdx >= 0 ? trimmed.substring(0, pipeIdx) : trimmed)
      .trim();
  final explicitLabel = pipeIdx >= 0
      ? trimmed.substring(pipeIdx + 1).trim()
      : '';

  final typedMatch = _typedTargetPattern.firstMatch(targetSpec);
  if (typedMatch != null) {
    final rawKind = typedMatch.group(1)!;
    final id = typedMatch.group(2)!;
    final anchor = typedMatch.group(3);
    if (!isValidUuidV7(id)) {
      return null;
    }
    final kind = switch (rawKind) {
      'entry' => BfmLinkTargetKind.entry,
      'ann' => BfmLinkTargetKind.annotation,
      'book' => BfmLinkTargetKind.source,
      _ => null,
    };
    if (kind == null) {
      return null;
    }
    final label = explicitLabel.isNotEmpty
        ? explicitLabel
        : (anchor != null && anchor.isNotEmpty ? anchor : id);
    return BfmParsedLink(
      targetKind: kind,
      targetId: id,
      anchor: anchor,
      label: label,
      isContextBind: false,
    );
  }

  final label = explicitLabel.isNotEmpty ? explicitLabel : targetSpec;
  return BfmParsedLink(
    targetKind: BfmLinkTargetKind.titleQuery,
    label: label,
    isContextBind: false,
  );
}

BfmTimestamp? _parseTimestamp(String raw) {
  final parts = raw.split(':');
  if (parts.length == 2) {
    final mm = int.tryParse(parts[0]);
    final ss = int.tryParse(parts[1]);
    if (mm == null || ss == null || mm < 0 || ss < 0 || ss >= 60) {
      return null;
    }
    return BfmTimestamp(seconds: mm * 60 + ss, displayText: raw);
  }
  if (parts.length == 3) {
    final hh = int.tryParse(parts[0]);
    final mm = int.tryParse(parts[1]);
    final ss = int.tryParse(parts[2]);
    if (hh == null ||
        mm == null ||
        ss == null ||
        hh < 0 ||
        mm < 0 ||
        mm >= 60 ||
        ss < 0 ||
        ss >= 60) {
      return null;
    }
    return BfmTimestamp(seconds: hh * 3600 + mm * 60 + ss, displayText: raw);
  }
  return null;
}

String _normalizeLineEndings(String text) =>
    text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

bool _isHexColorToken(String raw) => _hexColorOnlyPattern.hasMatch(raw);

bool _isValidTagPath(String tag) {
  if (tag.isEmpty || tag.length > 64) {
    return false;
  }
  if (tag.startsWith('/') || tag.endsWith('/') || tag.contains('//')) {
    return false;
  }
  return true;
}

String _sanitizeFootnoteId(String id) =>
    id.replaceAll(_footnoteIdUnsafePattern, '-');

String _calloutDefaultTitle(String kind) => switch (kind) {
  'note' => '笔记',
  'insight' => '洞察',
  'tension' => '张力',
  'quote' => '引用',
  'warning' => '提示',
  _ => kind,
};

String _calloutMirrorLabel(String kind) => switch (kind) {
  'note' => '📝 笔记',
  'insight' => '💡 洞察',
  'tension' => '⚡ 张力',
  'quote' => '💬 引用',
  'warning' => '⚠️ 提示',
  _ => kind,
};

bool _containsCjkOrFullwidth(String text) {
  for (final rune in text.runes) {
    if (_isCjkOrFullwidthRune(rune)) {
      return true;
    }
  }
  return false;
}

bool _isAdjacentToCjk(String fullText, int start, int end) {
  if (start > 0 && _isCjkOrFullwidthRune(fullText.codeUnitAt(start - 1))) {
    return true;
  }
  if (end < fullText.length &&
      _isCjkOrFullwidthRune(fullText.codeUnitAt(end))) {
    return true;
  }
  return false;
}

bool _isCjkOrFullwidthRune(int rune) =>
    (rune >= 0x2E80 && rune <= 0x9FFF) ||
    (rune >= 0x3000 && rune <= 0x303F) ||
    (rune >= 0xAC00 && rune <= 0xD7AF) ||
    (rune >= 0xF900 && rune <= 0xFAFF) ||
    (rune >= 0xFE10 && rune <= 0xFE6F) ||
    (rune >= 0xFF00 && rune <= 0xFFEF) ||
    (rune >= 0x20000 && rune <= 0x2FA1F) ||
    rune == 0x2018 ||
    rune == 0x2019 ||
    rune == 0x201C ||
    rune == 0x201D ||
    rune == 0x2014 ||
    rune == 0x2026 ||
    rune == 0x00B7;

String _escapeHtml(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

String _escapeAttr(String value) =>
    _escapeHtml(value).replaceAll('"', '&quot;');

final class _MaskedText {
  const _MaskedText(this.masked, this._tokens);

  final String masked;
  final Map<String, String> _tokens;

  String restore(String input) {
    var result = input;
    for (final entry in _tokens.entries) {
      result = result.replaceAll(entry.key, entry.value);
    }
    return result;
  }
}

String _restoreMaskedCodeAsHtml(String input, _MaskedText codeMask) {
  var result = input;
  for (final entry in codeMask._tokens.entries) {
    if (!result.contains(entry.key)) {
      continue;
    }
    final match = _inlineCodeSpanPattern.firstMatch(entry.value);
    final rawCode = match != null ? match.group(2)! : entry.value;
    result = result.replaceAll(
      entry.key,
      '<code>${_escapeHtml(rawCode)}</code>',
    );
  }
  return result;
}

_MaskedText _maskInlineCodeSpans(String input) {
  final tokens = <String, String>{};
  var idx = 0;
  final masked = input.replaceAllMapped(_inlineCodeSpanPattern, (m) {
    final key = '\uE010CODE${idx++}\uE011';
    tokens[key] = m.group(0)!;
    return key;
  });
  return _MaskedText(masked, tokens);
}

_MaskedText _maskUrls(String input) {
  final tokens = <String, String>{};
  var idx = 0;
  final masked = input.replaceAllMapped(_urlPattern, (m) {
    final key = '\uE012URL${idx++}\uE013';
    tokens[key] = m.group(0)!;
    return key;
  });
  return _MaskedText(masked, tokens);
}

final RegExp _fencePattern = RegExp(r'^[ \t]{0,3}(`{3,}|~{3,})');
final RegExp _calloutStartPattern = RegExp(
  r'^[ \t]*>[ \t]*\[!(note|insight|tension|quote|warning)\]([+-])?(?:[ \t]+(.*))?$',
  caseSensitive: false,
);
final RegExp _blockquoteLinePattern = RegExp(r'^[ \t]*>[ \t]?(.*)$');
final RegExp _foldStartPattern = RegExp(r'^:::fold(?:[ \t]+(.*))?$');
final RegExp _foldEndPattern = RegExp(r'^:::[ \t]*$');
final RegExp _blockMathFencePattern = RegExp(r'^[ \t]*\$\$[ \t]*$');
final RegExp _singleLineBlockMathPattern = RegExp(
  r'^[ \t]*\$\$([^$\n]+?)\$\$[ \t]*$',
);
final RegExp _footnoteDefPattern = RegExp(
  r'^\[\^([A-Za-z0-9_-]{1,32})\]:[ \t]+(.+)$',
);
final RegExp _footnoteRefPattern = RegExp(r'\[\^([A-Za-z0-9_-]{1,32})\]');
final RegExp _tableSeparatorPattern = RegExp(
  r'^[ \t]*\|?(?:[ \t]*:?-{3,}:?[ \t]*\|)+[ \t]*:?-{3,}:?[ \t]*\|?[ \t]*$',
);
final RegExp _detailsTagPattern = RegExp(
  r'</?(?:details|summary)\b',
  caseSensitive: false,
);
final RegExp _allowedRawDetailsPattern = RegExp(
  r'<(?:details(?:\s+open)?|/details|summary|/summary)>',
  caseSensitive: false,
);
final RegExp _htmlCommentPattern = RegExp(r'<!--[\s\S]*?-->');
final RegExp _rawHtmlTagPattern = RegExp(
  r'</?[A-Za-z][A-Za-z0-9:-]*(?:\s+[^<>]*)?/?>',
);
final RegExp _taskLinePattern = RegExp(
  r'^([ \t]*)([-*])[ \t]+\[([ xX>\-])\][ \t]+(.+)$',
);
final RegExp _headingPrefixPattern = RegExp(r'^[ \t]{0,3}#{1,6}[ \t]+');
final RegExp _inlineCodeSpanPattern = RegExp(r'(`+)([^\n]*?)\1');
final RegExp _urlPattern = RegExp(r'https?://[^\s<>()]+');
final RegExp _aiEmbedPattern = RegExp(
  r'!\[\[ai:([0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})(?:\|([^\]]*))?\]\]',
);
final RegExp _wikiLinkPattern = RegExp(r'(?<!\!)\[\[([^\[\]\n]+)\]\]');
final RegExp _typedTargetPattern = RegExp(
  r'^(entry|ann|book):([0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})'
  r'(?:#(p[1-9][0-9]*|ch-[a-zA-Z0-9_-]+(?:/b-[0-9]{4}-[0-9a-f]{8})?))?$',
);
final RegExp _bookBindPattern = RegExp(
  r'@book:([0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})'
  r'(?:#(p[1-9][0-9]*|ch-[a-zA-Z0-9_-]+(?:/b-[0-9]{4}-[0-9a-f]{8})?))?'
  r'(?:\|([^\s\n]+))?',
);
final RegExp _timestampPattern = RegExp(
  r'@t\[([0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?)\]',
);
final RegExp _inlineMathPattern = RegExp(
  r'(?<!\\)(?<!\$)\$(?!\s)((?:[^$\n\\]|\\.)+?)(?<!\s)\$(?!\$)(?!\d)',
);
final RegExp _markPattern = RegExp(r'==(?=\S)([^=\n]+?)(?<=\S)==');
final RegExp _hashTokenPattern = RegExp(
  r'(?<![A-Za-z0-9_/&])#([\p{L}\p{N}_-]+(?:/[\p{L}\p{N}_-]+)*)',
  unicode: true,
);
final RegExp _hexColorOnlyPattern = RegExp(
  r'^(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$',
);
final RegExp _cjkBoldItalicPattern = RegExp(
  r'(?<!\*)\*\*\*(?!\s|\*)([^\n*]+?)(?<!\s)\*\*\*(?!\*)',
);
final RegExp _cjkBoldPattern = RegExp(
  r'(?<!\*)\*\*(?!\s|\*)([^\n]+?)(?<!\s)\*\*(?!\*)',
);
final RegExp _cjkItalicPattern = RegExp(
  r'(?<!\*)\*(?!\s|\*)([^\n*]+?)(?<!\s)\*(?!\*)',
);

// Hoisted static RegExps (`SPK-FV-02`: zero per-line RegExp allocation).
final RegExp _leadingHorizWsPattern = RegExp(r'^[ \t]+');
final RegExp _trailingHorizWsPattern = RegExp(r'[ \t]+$');
final RegExp _blockquotePrefixPattern = RegExp(r'^[ \t]*>[ \t]?');
final RegExp _listMarkerPrefixPattern = RegExp(r'^[ \t]*(?:[-*+]|\d+\.)[ \t]+');
final RegExp _detailsSummaryStripPattern = RegExp(
  r'</?(?:details|summary)(?:\s+open)?>',
  caseSensitive: false,
);
final RegExp _multiHorizWsPattern = RegExp(r'[ \t]{2,}');
final RegExp _inlineCodeStripPattern = RegExp(r'`+([^`]+)`+');
final RegExp _mdLinkStripPattern = RegExp(r'!?\[([^\]]+)\]\([^)]+\)');
final RegExp _emphasisDelimiterStripPattern = RegExp(r'(\*\*\*|\*\*|~~|\*)');
final RegExp _footnoteIdUnsafePattern = RegExp(r'[^A-Za-z0-9_:-]');
final RegExp _atxHeadingPattern = RegExp(
  r'^[ \t]{0,3}(#{1,6})[ \t]+(.+?)(?:[ \t]+#+[ \t]*)?$',
);
final RegExp _blinkBlobTargetPattern = RegExp(
  r'^blink-blob://([0-9a-fA-F]{64})$',
);
final RegExp _bareBlinkBlobPattern = RegExp(r'blink-blob://([0-9a-fA-F]{64})');
final RegExp _externalSchemePattern = RegExp(
  r'^(?:https?|mailto|tel|ftp|data):',
  caseSensitive: false,
);
final RegExp _trailingMdTitlePattern = RegExp(
  r'''[ \t]+(?:"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)')$''',
);

// Character bitmask constants for zero-allocation line fast paths.
const int _backtickUnit = 0x60; // `
const int _tildeUnit = 0x7E; // ~
const int _gtUnit = 0x3E; // >
const int _ltUnit = 0x3C; // <
const int _colonUnit = 0x3A; // :
const int _lBracketUnit = 0x5B; // [
const int _rBracketUnit = 0x5D; // ]
const int _lParenUnit = 0x28; // (
const int _rParenUnit = 0x29; // )
const int _bangUnit = 0x21; // !
const int _atUnit = 0x40; // @
const int _hashUnit = 0x23; // #
const int _dollarUnit = 0x24; // $
const int _equalsUnit = 0x3D; // =
const int _starUnit = 0x2A; // *
const int _dashUnit = 0x2D; // -
const int _plusUnit = 0x2B; // +
const int _digit0Unit = 0x30;
const int _digit9Unit = 0x39;

const int _flagBacktick = 1 << 0;
const int _flagColon = 1 << 1;
const int _flagLBracket = 1 << 2;
const int _flagAt = 1 << 3;
const int _flagHash = 1 << 4;
const int _flagDollar = 1 << 5;
const int _flagEquals = 1 << 6;
const int _flagEmphasis = 1 << 7;
const int _flagLt = 1 << 8;
const int _flagDash = 1 << 9;

const int _inlinePlainStripMask =
    _flagBacktick |
    _flagLBracket |
    _flagAt |
    _flagHash |
    _flagDollar |
    _flagEquals |
    _flagEmphasis;

int _firstNonSpaceUnit(String line) {
  final len = line.length;
  for (var i = 0; i < len; i++) {
    final u = line.codeUnitAt(i);
    if (u != 0x20 && u != 0x09) {
      return u;
    }
  }
  return -1;
}

int _scanLineCharFlags(String line) {
  var mask = 0;
  final len = line.length;
  for (var i = 0; i < len; i++) {
    final u = line.codeUnitAt(i);
    if (u > 0x7E) {
      continue;
    }
    switch (u) {
      case _backtickUnit:
        mask |= _flagBacktick;
      case _colonUnit:
        mask |= _flagColon;
      case _lBracketUnit:
        mask |= _flagLBracket;
      case _atUnit:
        mask |= _flagAt;
      case _hashUnit:
        mask |= _flagHash;
      case _dollarUnit:
        mask |= _flagDollar;
      case _equalsUnit:
        mask |= _flagEquals;
      case _starUnit:
      case _tildeUnit:
        mask |= _flagEmphasis;
      case _ltUnit:
        mask |= _flagLt;
      case _dashUnit:
        mask |= _flagDash;
    }
  }
  return mask;
}

void _extractLineLinkOccurrences(
  String line, {
  required int lineIndex,
  required int lineStartOffset,
  required int mask,
  required List<BfmRawLinkOccurrence> out,
}) {
  // Compute inline code ranges so tokens inside `` `...` `` are ignored.
  final codeRanges = <(int, int)>[];
  if ((mask & _flagBacktick) != 0) {
    for (final m in _inlineCodeSpanPattern.allMatches(line)) {
      codeRanges.add((m.start, m.end));
    }
  }

  _extractLineLinkOccurrencesRange(
    line,
    rangeStart: 0,
    rangeEnd: line.length,
    lineIndex: lineIndex,
    lineStartOffset: lineStartOffset,
    codeRanges: codeRanges,
    out: out,
  );
}

void _extractLineLinkOccurrencesRange(
  String line, {
  required int rangeStart,
  required int rangeEnd,
  required int lineIndex,
  required int lineStartOffset,
  required List<(int, int)> codeRanges,
  required List<BfmRawLinkOccurrence> out,
}) {
  int skipCodeSpan(int index) {
    for (final (start, end) in codeRanges) {
      if (index >= start && index < end) {
        return end < rangeEnd ? end : rangeEnd;
      }
    }
    return index;
  }

  bool overlapsCode(int start, int end) {
    for (final (cStart, cEnd) in codeRanges) {
      if (start < cEnd && end > cStart) {
        return true;
      }
    }
    return false;
  }

  var i = rangeStart;
  while (i < rangeEnd) {
    final afterCode = skipCodeSpan(i);
    if (afterCode != i) {
      i = afterCode;
      continue;
    }
    final u = line.codeUnitAt(i);

    // 1. Wiki embed `![[...]]` (including `![[ai:<uuid>]]`) or Markdown image `![alt](dest)`.
    if (u == _bangUnit &&
        i + 1 < rangeEnd &&
        line.codeUnitAt(i + 1) == _lBracketUnit) {
      if (i + 2 < rangeEnd && line.codeUnitAt(i + 2) == _lBracketUnit) {
        final close = _findWikiClose(line, i + 3, rangeEnd);
        if (close > i + 3 && !overlapsCode(i, close + 2)) {
          final rawMatch = line.substring(i, close + 2);
          final inner = line.substring(i + 3, close);
          final occ = _buildWikiOccurrence(
            isEmbed: true,
            inner: inner,
            rawMatch: rawMatch,
            lineIndex: lineIndex,
            startOffset: lineStartOffset + i,
            endOffset: lineStartOffset + close + 2,
          );
          if (occ != null) {
            out.add(occ);
          }
          i = close + 2;
          continue;
        }
      }
      final parsed = _parseStandardMarkdownLinkAt(
        line,
        start: i,
        rangeEnd: rangeEnd,
        isImage: true,
        lineIndex: lineIndex,
        lineStartOffset: lineStartOffset,
        skipCodeSpan: skipCodeSpan,
        overlapsCode: overlapsCode,
      );
      if (parsed != null) {
        if (parsed.occurrence != null) {
          out.add(parsed.occurrence!);
        }
        if (parsed.labelEnd > parsed.labelStart) {
          _extractLineLinkOccurrencesRange(
            line,
            rangeStart: parsed.labelStart,
            rangeEnd: parsed.labelEnd,
            lineIndex: lineIndex,
            lineStartOffset: lineStartOffset,
            codeRanges: codeRanges,
            out: out,
          );
        }
        i = parsed.nextIndex;
        continue;
      }
    }

    // 2. Wiki link `[[...]]` or Standard Markdown link `[text](dest)`.
    if (u == _lBracketUnit) {
      if (i + 1 < rangeEnd && line.codeUnitAt(i + 1) == _lBracketUnit) {
        final close = _findWikiClose(line, i + 2, rangeEnd);
        if (close > i + 2 && !overlapsCode(i, close + 2)) {
          final rawMatch = line.substring(i, close + 2);
          final inner = line.substring(i + 2, close);
          final occ = _buildWikiOccurrence(
            isEmbed: false,
            inner: inner,
            rawMatch: rawMatch,
            lineIndex: lineIndex,
            startOffset: lineStartOffset + i,
            endOffset: lineStartOffset + close + 2,
          );
          if (occ != null) {
            out.add(occ);
          }
          i = close + 2;
          continue;
        }
      }
      if (!(i + 1 < rangeEnd && line.codeUnitAt(i + 1) == 0x5E /* ^ */ )) {
        final parsed = _parseStandardMarkdownLinkAt(
          line,
          start: i,
          rangeEnd: rangeEnd,
          isImage: false,
          lineIndex: lineIndex,
          lineStartOffset: lineStartOffset,
          skipCodeSpan: skipCodeSpan,
          overlapsCode: overlapsCode,
        );
        if (parsed != null) {
          if (parsed.occurrence != null) {
            out.add(parsed.occurrence!);
          }
          // Recursively scan the `[label]` interior so nested images/wikilinks
          // (e.g. `[![badge](secret.png)](https://...)`, `[go [[secret]]](...)`)
          // are never skipped for privacy redaction, referenced-media tracking,
          // or rename rewrites.
          if (parsed.labelEnd > parsed.labelStart) {
            _extractLineLinkOccurrencesRange(
              line,
              rangeStart: parsed.labelStart,
              rangeEnd: parsed.labelEnd,
              lineIndex: lineIndex,
              lineStartOffset: lineStartOffset,
              codeRanges: codeRanges,
              out: out,
            );
          }
          i = parsed.nextIndex;
          continue;
        }
      }
    }

    // 3. `@book:<uuid>(#anchor)?(|label)?`
    if (u == _atUnit && line.startsWith('@book:', i)) {
      final m = _bookBindPattern.matchAsPrefix(line, i);
      if (m != null && m.end <= rangeEnd && !overlapsCode(m.start, m.end)) {
        final id = m.group(1)!;
        final anchor = m.group(2);
        final label = m.group(3)?.trim();
        out.add(
          BfmRawLinkOccurrence(
            kind: BfmRawLinkKind.legacyBook,
            lineIndex: lineIndex,
            startOffset: lineStartOffset + m.start,
            endOffset: lineStartOffset + m.end,
            rawMatch: m.group(0)!,
            rawTarget: 'book:$id',
            displayText: (label == null || label.isEmpty) ? null : label,
            anchor: anchor,
            legacyId: id,
            isBookContextBind: true,
          ),
        );
        i = m.end;
        continue;
      }
    }

    // 4. Bare `blink-blob://<sha256>`
    if (u == 0x62 /* b */ && line.startsWith('blink-blob://', i)) {
      final m = _bareBlinkBlobPattern.matchAsPrefix(line, i);
      if (m != null && m.end <= rangeEnd && !overlapsCode(m.start, m.end)) {
        final sha = m.group(1)!.toLowerCase();
        out.add(
          BfmRawLinkOccurrence(
            kind: BfmRawLinkKind.legacyBlob,
            lineIndex: lineIndex,
            startOffset: lineStartOffset + m.start,
            endOffset: lineStartOffset + m.end,
            rawMatch: m.group(0)!,
            rawTarget: 'blink-blob://$sha',
            legacyId: sha,
          ),
        );
        i = m.end;
        continue;
      }
    }

    i++;
  }
}

/// Finds the closing `]]` of a wikilink/embed starting at [contentStart],
/// rejecting nested `[` or single `]` inside the target (matching
/// `_wikiLinkPattern`'s `[^\[\]\n]+` semantics).
int _findWikiClose(String line, int contentStart, int rangeEnd) {
  for (var k = contentStart; k < rangeEnd; k++) {
    final u = line.codeUnitAt(k);
    if (u == _lBracketUnit) {
      return -1;
    }
    if (u == _rBracketUnit) {
      if (k + 1 < rangeEnd && line.codeUnitAt(k + 1) == _rBracketUnit) {
        return k > contentStart ? k : -1;
      }
      return -1;
    }
  }
  return -1;
}

BfmRawLinkOccurrence? _buildWikiOccurrence({
  required bool isEmbed,
  required String inner,
  required String rawMatch,
  required int lineIndex,
  required int startOffset,
  required int endOffset,
}) {
  final trimmed = inner.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  final pipeIdx = trimmed.indexOf('|');
  final targetSpec = (pipeIdx >= 0 ? trimmed.substring(0, pipeIdx) : trimmed)
      .trim();
  final explicitLabel = pipeIdx >= 0
      ? trimmed.substring(pipeIdx + 1).trim()
      : null;
  final displayText = (explicitLabel == null || explicitLabel.isEmpty)
      ? null
      : explicitLabel;

  if (isEmbed) {
    final aiMatch = _aiEmbedPattern.firstMatch(rawMatch);
    if (aiMatch != null &&
        aiMatch.start == 0 &&
        aiMatch.end == rawMatch.length) {
      final id = aiMatch.group(1)!;
      return BfmRawLinkOccurrence(
        kind: BfmRawLinkKind.aiEmbed,
        lineIndex: lineIndex,
        startOffset: startOffset,
        endOffset: endOffset,
        rawMatch: rawMatch,
        rawTarget: 'ai:$id',
        displayText: displayText,
        legacyId: id,
      );
    }
  } else {
    final typedMatch = _typedTargetPattern.firstMatch(targetSpec);
    if (typedMatch != null) {
      final rawKind = typedMatch.group(1)!;
      final id = typedMatch.group(2)!;
      final anchor = typedMatch.group(3);
      if (isValidUuidV7(id)) {
        if (rawKind == 'entry') {
          return BfmRawLinkOccurrence(
            kind: BfmRawLinkKind.legacyEntry,
            lineIndex: lineIndex,
            startOffset: startOffset,
            endOffset: endOffset,
            rawMatch: rawMatch,
            rawTarget: 'entry:$id',
            displayText: displayText,
            anchor: anchor,
            legacyId: id,
          );
        }
        if (rawKind == 'book') {
          return BfmRawLinkOccurrence(
            kind: BfmRawLinkKind.legacyBook,
            lineIndex: lineIndex,
            startOffset: startOffset,
            endOffset: endOffset,
            rawMatch: rawMatch,
            rawTarget: 'book:$id',
            displayText: displayText,
            anchor: anchor,
            legacyId: id,
          );
        }
      }
    }
  }

  final hashIdx = targetSpec.indexOf('#');
  final rawTarget =
      (hashIdx >= 0 ? targetSpec.substring(0, hashIdx) : targetSpec).trim();
  final rawAnchor = hashIdx >= 0
      ? targetSpec.substring(hashIdx + 1).trim()
      : null;
  if (rawTarget.isEmpty) {
    return null;
  }
  return BfmRawLinkOccurrence(
    kind: isEmbed ? BfmRawLinkKind.wikiEmbed : BfmRawLinkKind.wikilink,
    lineIndex: lineIndex,
    startOffset: startOffset,
    endOffset: endOffset,
    rawMatch: rawMatch,
    rawTarget: rawTarget,
    displayText: displayText,
    anchor: (rawAnchor == null || rawAnchor.isEmpty) ? null : rawAnchor,
  );
}

({
  BfmRawLinkOccurrence? occurrence,
  int labelStart,
  int labelEnd,
  int nextIndex,
})?
_parseStandardMarkdownLinkAt(
  String line, {
  required int start,
  required int rangeEnd,
  required bool isImage,
  required int lineIndex,
  required int lineStartOffset,
  required int Function(int index) skipCodeSpan,
  required bool Function(int start, int end) overlapsCode,
}) {
  final labelStart = isImage ? start + 2 : start + 1;
  var j = labelStart;
  var bracketDepth = 1;
  while (j < rangeEnd && bracketDepth > 0) {
    final afterCode = skipCodeSpan(j);
    if (afterCode != j) {
      j = afterCode;
      continue;
    }
    final u = line.codeUnitAt(j);
    if (u == 0x5C /* \ */ && j + 1 < rangeEnd) {
      j += 2;
      continue;
    }
    if (u == _lBracketUnit) {
      bracketDepth++;
    } else if (u == _rBracketUnit) {
      bracketDepth--;
      if (bracketDepth == 0) {
        break;
      }
    }
    j++;
  }
  if (bracketDepth != 0 ||
      j + 1 >= rangeEnd ||
      line.codeUnitAt(j + 1) != _lParenUnit) {
    return null;
  }
  final labelEnd = j;
  final parenStart = j + 1;

  // Scan balanced parentheses inside `(...)`, respecting angle brackets and quotes.
  var k = parenStart + 1;
  var parenDepth = 1;
  var inAngle = false;
  var quoteChar = 0;
  while (k < rangeEnd && parenDepth > 0) {
    final u = line.codeUnitAt(k);
    if (u == 0x5C /* \ */ && k + 1 < rangeEnd) {
      k += 2;
      continue;
    }
    if (quoteChar != 0) {
      if (u == quoteChar) {
        quoteChar = 0;
      }
      k++;
      continue;
    }
    if (inAngle) {
      if (u == _gtUnit) {
        inAngle = false;
      }
      k++;
      continue;
    }
    if (u == _ltUnit && k == parenStart + 1) {
      inAngle = true;
      k++;
      continue;
    }
    if (u == 0x22 /* " */ || u == 0x27 /* ' */ ) {
      quoteChar = u;
      k++;
      continue;
    }
    if (u == _lParenUnit) {
      parenDepth++;
    } else if (u == _rParenUnit) {
      parenDepth--;
      if (parenDepth == 0) {
        break;
      }
    }
    k++;
  }
  if (parenDepth != 0) {
    return null;
  }
  final endIndex = k + 1;
  if (overlapsCode(start, labelStart) || overlapsCode(labelEnd, endIndex)) {
    return null;
  }

  final rawLabel = line.substring(labelStart, labelEnd);
  final rawInside = line.substring(parenStart + 1, k).trim();
  if (rawInside.isEmpty) {
    return (
      occurrence: null,
      labelStart: labelStart,
      labelEnd: labelEnd,
      nextIndex: endIndex,
    );
  }

  var isAngleBracketed = false;
  String destSpec;
  String? title;
  if (rawInside.startsWith('<')) {
    final gt = rawInside.indexOf('>');
    if (gt <= 1) {
      return (
        occurrence: null,
        labelStart: labelStart,
        labelEnd: labelEnd,
        nextIndex: endIndex,
      );
    }
    isAngleBracketed = true;
    destSpec = rawInside.substring(1, gt).trim();
    final rest = rawInside.substring(gt + 1).trim();
    if (rest.isNotEmpty) {
      final titleMatch = _trailingMdTitlePattern.firstMatch(' $rest');
      if (titleMatch != null) {
        title = titleMatch.group(1) ?? titleMatch.group(2);
      }
    }
  } else {
    final titleMatch = _trailingMdTitlePattern.firstMatch(rawInside);
    if (titleMatch != null) {
      title = titleMatch.group(1) ?? titleMatch.group(2);
      destSpec = rawInside.substring(0, titleMatch.start).trim();
    } else {
      destSpec = rawInside;
    }
  }

  if (destSpec.isEmpty) {
    return (
      occurrence: null,
      labelStart: labelStart,
      labelEnd: labelEnd,
      nextIndex: endIndex,
    );
  }

  final rawMatch = line.substring(start, endIndex);
  final blobMatch = _blinkBlobTargetPattern.firstMatch(destSpec);
  if (blobMatch != null) {
    final sha = blobMatch.group(1)!.toLowerCase();
    return (
      occurrence: BfmRawLinkOccurrence(
        kind: BfmRawLinkKind.legacyBlob,
        lineIndex: lineIndex,
        startOffset: lineStartOffset + start,
        endOffset: lineStartOffset + endIndex,
        rawMatch: rawMatch,
        rawTarget: 'blink-blob://$sha',
        displayText: rawLabel.isEmpty ? null : rawLabel,
        title: title,
        legacyId: sha,
        isAngleBracketed: isAngleBracketed,
      ),
      labelStart: labelStart,
      labelEnd: labelEnd,
      nextIndex: endIndex,
    );
  }

  if (_externalSchemePattern.hasMatch(destSpec)) {
    return (
      occurrence: null,
      labelStart: labelStart,
      labelEnd: labelEnd,
      nextIndex: endIndex,
    );
  }

  final hashIdx = destSpec.indexOf('#');
  final rawPath = (hashIdx >= 0 ? destSpec.substring(0, hashIdx) : destSpec)
      .trim();
  final rawAnchor = hashIdx >= 0
      ? destSpec.substring(hashIdx + 1).trim()
      : null;
  if (rawPath.isEmpty) {
    // Pure in-document anchor `#heading`.
    return (
      occurrence: null,
      labelStart: labelStart,
      labelEnd: labelEnd,
      nextIndex: endIndex,
    );
  }

  return (
    occurrence: BfmRawLinkOccurrence(
      kind: isImage
          ? BfmRawLinkKind.markdownImage
          : BfmRawLinkKind.markdownLink,
      lineIndex: lineIndex,
      startOffset: lineStartOffset + start,
      endOffset: lineStartOffset + endIndex,
      rawMatch: rawMatch,
      rawTarget: rawPath,
      displayText: rawLabel.isEmpty ? null : rawLabel,
      anchor: (rawAnchor == null || rawAnchor.isEmpty) ? null : rawAnchor,
      title: title,
      isAngleBracketed: isAngleBracketed,
    ),
    labelStart: labelStart,
    labelEnd: labelEnd,
    nextIndex: endIndex,
  );
}
