import 'dart:convert';

import 'package:characters/characters.dart';
import 'package:meta/meta.dart';

import '../bfm/bfm_engine.dart';
import '../files/file_vault_derivation_models.dart';
import '../files/path_rules.dart' as rules;
import '../models/blink_models.dart';
import '../sync/file_sync_path_mapper.dart';
import 'migration_models.dart';

/// Maximum UTF-8 byte budget for sanitized migrated diary note title stems
/// (`SPK-FV-05` §6.3 #3: `<= 120` UTF-8 bytes so paths stay comfortable on all OS).
const int migratedDiaryStemMaxUtf8Bytes = 120;

/// Maximum UTF-16 code unit budget for migrated diary note title stems.
const int migratedDiaryStemMaxUtf16Units = 120;

/// Pure deterministic mapper from format 1 entries/blobs/links to format 2
/// relative paths and transformed Markdown (`docs/design/file-vault.md` §10,
/// `SPK-FV-05` §6.3).
abstract final class MigrationMapper {
  static const BfmEngine _bfm = BfmEngine();

  static final RegExp _leadingHeadingHashesRe = RegExp(r'^#{1,6}\s+');
  static final RegExp _trailingHeadingHashesRe = RegExp(r'\s+#+\s*$');
  static final RegExp _blinkBlobWikiTargetRe = RegExp(
    r'^blink-blob://([0-9a-fA-F]{64})$',
  );
  static final RegExp _fenceLineRe = RegExp(r'^[ ]{0,3}(`{3,}|~{3,})');

  /// MIME type (base type before `;`) to file extension (`SPK-FV-05` §6.3 #1).
  static const Map<String, String> _mimeToExtension = <String, String>{
    'image/png': '.png',
    'image/jpeg': '.jpg',
    'image/jpg': '.jpg',
    'image/webp': '.webp',
    'image/gif': '.gif',
    'image/bmp': '.bmp',
    'image/svg+xml': '.svg',
    'image/heic': '.heic',
    'image/heif': '.heic',
    'image/avif': '.avif',
    'audio/mp4': '.m4a',
    'audio/x-m4a': '.m4a',
    'audio/m4a': '.m4a',
    'audio/mpeg': '.mp3',
    'audio/mp3': '.mp3',
    'audio/aac': '.aac',
    'audio/ogg': '.ogg',
    'audio/opus': '.opus',
    'audio/wav': '.wav',
    'audio/x-wav': '.wav',
    'audio/flac': '.flac',
    'audio/x-flac': '.flac',
    'video/mp4': '.mp4',
    'video/x-m4v': '.m4v',
    'video/quicktime': '.mov',
    'video/webm': '.webm',
    'video/x-matroska': '.mkv',
    'application/pdf': '.pdf',
    'application/epub+zip': '.epub',
    'text/plain': '.txt',
    'text/markdown': '.md',
  };

  /// Resolves extension (including leading `.`) for [mimeType], stripping
  /// optional MIME parameters (e.g. `application/x-custom; charset=binary` -> `.bin`).
  static String extensionForMime(String mimeType) {
    final semi = mimeType.indexOf(';');
    final base = (semi >= 0 ? mimeType.substring(0, semi) : mimeType)
        .trim()
        .toLowerCase();
    return _mimeToExtension[base] ?? '.bin';
  }

  /// Applies [offsetMinutes] to [utc] returning a UTC-flagged [DateTime] whose
  /// year/month/day/hour/minute/second fields represent the target wall clock.
  static DateTime wallClockAtOffset(DateTime utc, int offsetMinutes) =>
      utc.toUtc().add(Duration(minutes: offsetMinutes));

  /// Formats [utc] with an explicit UTC offset [offsetMinutes] as ISO-8601
  /// (`2026-12-04T15:30:12.000+08:00`, `docs/design/file-vault.md` §3).
  static String formatTimestampWithOffset(DateTime utc, int offsetMinutes) {
    final wall = wallClockAtOffset(utc, offsetMinutes);
    String two(int v) => v.toString().padLeft(2, '0');
    String three(int v) => v.toString().padLeft(3, '0');
    final sign = offsetMinutes < 0 ? '-' : '+';
    final absMin = offsetMinutes.abs();
    final oh = two(absMin ~/ 60);
    final om = two(absMin % 60);
    return '${wall.year.toString().padLeft(4, '0')}-${two(wall.month)}-'
        '${two(wall.day)}T${two(wall.hour)}:${two(wall.minute)}:'
        '${two(wall.second)}.${three(wall.millisecond)}$sign$oh:$om';
  }

  /// Preserves an existing offset string if it already contains an explicit
  /// timezone offset (`+HH:MM` / `-HH:MM`), otherwise formats with
  /// [fallbackOffsetMinutes].
  static String preserveOrFormatOffsetTimestamp(
    String rawCreatedAt,
    int fallbackOffsetMinutes,
  ) {
    final trimmed = rawCreatedAt.trim();
    if (_explicitOffsetSuffixRe.hasMatch(trimmed)) {
      return trimmed;
    }
    final parsed = DateTime.tryParse(trimmed);
    if (parsed == null) {
      return formatTimestampWithOffset(
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        fallbackOffsetMinutes,
      );
    }
    return formatTimestampWithOffset(parsed.toUtc(), fallbackOffsetMinutes);
  }

  static final RegExp _explicitOffsetSuffixRe = RegExp(r'[+-]\d{2}:\d{2}$');

  /// Formats wall-clock date as `YYYY-MM-DD`.
  static String formatWallDate(DateTime utc, int offsetMinutes) {
    final wall = wallClockAtOffset(utc, offsetMinutes);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${wall.year.toString().padLeft(4, '0')}-${two(wall.month)}-${two(wall.day)}';
  }

  /// Computes a memo (`blink` / `voice_note` / `photo_note`) vault-relative path
  /// `<blinksDir>/<YYYY>/<MM>/<YYYY-MM-DD HHmmss>.md` using [tzOffsetMinutes],
  /// deduplicating case-insensitively against [takenCanonicalKeys].
  static ({String relPath, bool deduped}) allocateMemoPath({
    required DateTime createdAtUtc,
    required int tzOffsetMinutes,
    required FileVaultFolderSettings folders,
    required Set<String> takenCanonicalKeys,
  }) {
    final wall = wallClockAtOffset(createdAtUtc, tzOffsetMinutes);
    String two(int v) => v.toString().padLeft(2, '0');
    final year = wall.year.toString().padLeft(4, '0');
    final month = two(wall.month);
    final day = two(wall.day);
    final hh = two(wall.hour);
    final mm = two(wall.minute);
    final ss = two(wall.second);

    final dir = '${folders.normalizedBlinksDir}/$year/$month';
    final desiredName = '$year-$month-$day $hh$mm$ss.md';
    final chosenName = rules.dedupeName(desiredName, (candidate) {
      final candidateKey = rules.canonicalKey('$dir/$candidate');
      return takenCanonicalKeys.contains(candidateKey);
    });
    final relPath = '$dir/$chosenName';
    takenCanonicalKeys.add(rules.canonicalKey(relPath));
    return (relPath: relPath, deduped: chosenName != desiredName);
  }

  /// Extracts a clean first-line title for a `diary` entry and allocates
  /// `<notesDir>/<title>.md` (case-insensitively deduplicated against
  /// [takenCanonicalKeys]).
  static ({
    String relPath,
    String rawFirstLine,
    String sanitizedStem,
    bool renamed,
    bool deduped,
    String? renameReason,
  })
  allocateDiaryPath({
    required String bodyMd,
    required FileVaultFolderSettings folders,
    required Set<String> takenCanonicalKeys,
  }) {
    final rawFirstLine = _extractFirstNonEmptyLine(bodyMd);
    var cleaned = rawFirstLine
        .replaceFirst(_leadingHeadingHashesRe, '')
        .replaceFirst(_trailingHeadingHashesRe, '')
        .trim();

    String? reason;
    if (cleaned.isEmpty) {
      cleaned = '未命名笔记';
      reason = 'empty_title_fallback';
    }

    final beforeSanitize = cleaned;
    var stem = rules.sanitizeFileName(cleaned, fallback: '未命名笔记');
    if (stem != beforeSanitize && reason == null) {
      reason = rules.isWindowsReservedName(beforeSanitize)
          ? 'win_reserved'
          : 'sanitized_chars';
    }

    // Enforce comfortable <= 120 UTF-8 bytes & <= 120 UTF-16 units budget by
    // grapheme cluster (never splits ZWJ emoji or surrogate pairs, `SPK-FV-05`).
    final truncated = _truncateStemByGrapheme(
      stem,
      maxUtf8Bytes: migratedDiaryStemMaxUtf8Bytes,
      maxUtf16Units: migratedDiaryStemMaxUtf16Units,
    );
    if (truncated != stem) {
      stem = truncated.isEmpty ? '未命名笔记' : truncated;
      if (rules.isWindowsReservedName(stem)) {
        stem = '_$stem';
      }
      reason ??= 'title_truncated';
    }

    // Re-check reserved name combined with `.md` (e.g. `aux.txt` -> `_aux.txt.md`).
    var desiredName = '$stem.md';
    if (rules.isWindowsReservedName(desiredName)) {
      stem = '_$stem';
      desiredName = '$stem.md';
      reason ??= 'win_reserved';
    }

    final dir = folders.normalizedNotesDir;
    final chosenName = rules.dedupeName(desiredName, (candidate) {
      final candidateKey = rules.canonicalKey('$dir/$candidate');
      return takenCanonicalKeys.contains(candidateKey);
    });
    final deduped = chosenName != desiredName;
    if (deduped && reason == null) {
      reason = 'duplicate_name';
    }
    final relPath = '$dir/$chosenName';
    takenCanonicalKeys.add(rules.canonicalKey(relPath));
    return (
      relPath: relPath,
      rawFirstLine: rawFirstLine,
      sanitizedStem: stem,
      renamed: reason != null,
      deduped: deduped,
      renameReason: reason,
    );
  }

  /// Allocates a sibling conflict copy path for an open format 1
  /// `sync_conflicts` record (`SPK-FV-05` §6.3 #8).
  static ({String relPath, bool deduped}) allocateConflictCopyPath({
    required String mainRelPath,
    required String remoteDeviceName,
    required DateTime conflictCreatedAtUtc,
    required int tzOffsetMinutes,
    required Set<String> takenCanonicalKeys,
  }) {
    final localStampIso = formatTimestampWithOffset(
      conflictCreatedAtUtc,
      tzOffsetMinutes,
    );
    final desiredRel = FileSyncPathMapper.buildConflictCopyLogicalPath(
      mainLogicalRelPath: mainRelPath,
      losingDeviceName: remoteDeviceName.trim().isEmpty
          ? 'BLINK'
          : remoteDeviceName.trim(),
      losingOpLocalTime: localStampIso,
      losingFallbackUtc: conflictCreatedAtUtc,
    );
    final slash = desiredRel.lastIndexOf('/');
    final parent = slash < 0 ? '' : desiredRel.substring(0, slash);
    final desiredName = slash < 0
        ? desiredRel
        : desiredRel.substring(slash + 1);
    final chosenName = rules.dedupeName(desiredName, (candidate) {
      final candidateRel = parent.isEmpty ? candidate : '$parent/$candidate';
      return takenCanonicalKeys.contains(rules.canonicalKey(candidateRel));
    });
    final finalRel = parent.isEmpty ? chosenName : '$parent/$chosenName';
    takenCanonicalKeys.add(rules.canonicalKey(finalRel));
    return (relPath: finalRel, deduped: chosenName != desiredName);
  }

  /// Allocates `<attachmentsDir>/<YYYY>/<MM>/<YYYY-MM-DD HHmmss>-<sha8>.<ext>`
  /// for a format 1 `media_blobs` record.
  static ({String relPath, bool deduped}) allocateAttachmentPath({
    required String sha256,
    required String mimeType,
    required DateTime createdAtUtc,
    required int tzOffsetMinutes,
    required FileVaultFolderSettings folders,
    required Set<String> takenCanonicalKeys,
  }) {
    final wall = wallClockAtOffset(createdAtUtc, tzOffsetMinutes);
    String two(int v) => v.toString().padLeft(2, '0');
    final year = wall.year.toString().padLeft(4, '0');
    final month = two(wall.month);
    final day = two(wall.day);
    final hh = two(wall.hour);
    final mm = two(wall.minute);
    final ss = two(wall.second);
    final sha8 = sha256.length >= 8 ? sha256.substring(0, 8) : sha256;
    final ext = extensionForMime(mimeType);

    final dir = '${folders.normalizedAttachmentsDir}/$year/$month';
    final desiredName = '$year-$month-$day $hh$mm$ss-$sha8$ext';
    final chosenName = rules.dedupeName(desiredName, (candidate) {
      final candidateKey = rules.canonicalKey('$dir/$candidate');
      return takenCanonicalKeys.contains(candidateKey);
    });
    final relPath = '$dir/$chosenName';
    takenCanonicalKeys.add(rules.canonicalKey(relPath));
    return (relPath: relPath, deduped: chosenName != desiredName);
  }

  /// Rewrites legacy links (`[[entry:<uuid>...]]`, `[[book:<uuid>...]]`,
  /// `@book:<uuid>...`, `blink-blob://<sha256>`), appends deduplicated column
  /// attachment embeds (`audio_blob_sha256`, `image_blob_sha256s`), and ensures
  /// private entries carry a standalone `#private` outside fenced code blocks
  /// (`docs/design/file-vault.md` §10, `SPK-FV-05` §6.3 #4/#6).
  static TransformedEntryBody transformEntryBody({
    required String entryId,
    required String targetRelPath,
    required String rawBodyMd,
    required PrivacyLevel privacyLevel,
    required String? audioBlobSha256,
    required List<String> imageBlobSha256s,
    required Map<String, String> activeEntryRelPathById,
    required Map<String, String> activeSourceFileRelPathById,
    required Map<String, String> blobRelPathBySha256,
    required Set<String> activeBlobShas,
    required bool isTrashedEntry,
  }) {
    final extracted = _bfm.extractForIndex(rawBodyMd);
    final replacements = <_TextReplacement>[];
    final rewrites = <MigrationRewriteItem>[];
    final embeddedBlobShas = <String>{};
    var brokenOrTrashedLinks = 0;

    // Sort occurrences by startOffset ascending and skip nested duplicates.
    final sortedOccs = List<BfmRawLinkOccurrence>.of(extracted.linkOccurrences)
      ..sort((a, b) => a.startOffset.compareTo(b.startOffset));

    var lastEnd = -1;
    for (final occ in sortedOccs) {
      if (occ.startOffset < lastEnd) {
        continue;
      }

      if (occ.kind == BfmRawLinkKind.aiEmbed) {
        // `![[ai:<uuid>]]` points to derived layer and stays untouched.
        continue;
      }

      if (occ.kind == BfmRawLinkKind.legacyEntry) {
        final targetId = occ.legacyId;
        final targetPath = targetId == null
            ? null
            : activeEntryRelPathById[targetId];
        if (targetPath == null) {
          brokenOrTrashedLinks += 1;
          continue;
        }
        final wikiTarget = _wikiTargetForMarkdown(targetPath);
        final anchorSuffix = occ.anchor != null && occ.anchor!.isNotEmpty
            ? '#${occ.anchor}'
            : '';
        final labelSuffix =
            occ.displayText != null && occ.displayText!.isNotEmpty
            ? '|${occ.displayText}'
            : '';
        final replacement = '[[$wikiTarget$anchorSuffix$labelSuffix]]';
        replacements.add(
          _TextReplacement(occ.startOffset, occ.endOffset, replacement),
        );
        rewrites.add(
          MigrationRewriteItem(
            entryId: entryId,
            targetRelPath: targetRelPath,
            kind: 'legacy_entry_link',
            before: occ.rawMatch,
            after: replacement,
          ),
        );
        lastEnd = occ.endOffset;
        continue;
      }

      if (occ.kind == BfmRawLinkKind.legacyBook) {
        final sourceId = occ.legacyId;
        final sourcePath = sourceId == null
            ? null
            : activeSourceFileRelPathById[sourceId];
        if (sourcePath == null) {
          // Keep compatible `[[book:...]]` / `@book:...` when source has no
          // materialized file (e.g. book_record or missing file blob).
          continue;
        }
        final anchorSuffix = occ.anchor != null && occ.anchor!.isNotEmpty
            ? '#${occ.anchor}'
            : '';
        final labelSuffix =
            occ.displayText != null && occ.displayText!.isNotEmpty
            ? '|${occ.displayText}'
            : '';
        final replacement = '[[$sourcePath$anchorSuffix$labelSuffix]]';
        replacements.add(
          _TextReplacement(occ.startOffset, occ.endOffset, replacement),
        );
        rewrites.add(
          MigrationRewriteItem(
            entryId: entryId,
            targetRelPath: targetRelPath,
            kind: 'legacy_book_link',
            before: occ.rawMatch,
            after: replacement,
          ),
        );
        lastEnd = occ.endOffset;
        continue;
      }

      if (occ.kind == BfmRawLinkKind.legacyBlob) {
        final sha = occ.legacyId?.toLowerCase();
        final blobRel = sha == null ? null : blobRelPathBySha256[sha];
        final blobAvailable =
            sha != null &&
            blobRel != null &&
            (isTrashedEntry || activeBlobShas.contains(sha));
        if (!blobAvailable) {
          brokenOrTrashedLinks += 1;
          continue;
        }
        embeddedBlobShas.add(sha);
        final isLinkNotImage =
            occ.rawMatch.startsWith('[') && !occ.rawMatch.startsWith('![');
        final alias = occ.displayText != null && occ.displayText!.isNotEmpty
            ? '|${occ.displayText}'
            : '';
        final replacement = isLinkNotImage
            ? '[[$blobRel$alias]]'
            : '![[$blobRel$alias]]';
        replacements.add(
          _TextReplacement(occ.startOffset, occ.endOffset, replacement),
        );
        rewrites.add(
          MigrationRewriteItem(
            entryId: entryId,
            targetRelPath: targetRelPath,
            kind: 'legacy_blob_link',
            before: occ.rawMatch,
            after: replacement,
          ),
        );
        lastEnd = occ.endOffset;
        continue;
      }

      if (occ.kind == BfmRawLinkKind.wikiEmbed ||
          occ.kind == BfmRawLinkKind.wikilink) {
        final blobMatch = _blinkBlobWikiTargetRe.firstMatch(occ.rawTarget);
        if (blobMatch != null) {
          final sha = blobMatch.group(1)!.toLowerCase();
          final blobRel = blobRelPathBySha256[sha];
          final blobAvailable =
              blobRel != null &&
              (isTrashedEntry || activeBlobShas.contains(sha));
          if (!blobAvailable) {
            brokenOrTrashedLinks += 1;
            continue;
          }
          embeddedBlobShas.add(sha);
          final alias = occ.displayText != null && occ.displayText!.isNotEmpty
              ? '|${occ.displayText}'
              : '';
          final prefix = occ.kind == BfmRawLinkKind.wikiEmbed ? '!' : '';
          final replacement = '$prefix[[$blobRel$alias]]';
          replacements.add(
            _TextReplacement(occ.startOffset, occ.endOffset, replacement),
          );
          rewrites.add(
            MigrationRewriteItem(
              entryId: entryId,
              targetRelPath: targetRelPath,
              kind: 'legacy_blob_link',
              before: occ.rawMatch,
              after: replacement,
            ),
          );
          lastEnd = occ.endOffset;
        }
      }
    }

    var body = _applyReplacements(rawBodyMd, replacements);
    var prependedLineOffset = 0;

    // Append column attachments (`audio_blob_sha256` + `image_blob_sha256s`)
    // that were NOT already embedded via rewritten inline `blink-blob://`.
    final columnShas = <String>[
      if (audioBlobSha256 != null && audioBlobSha256.isNotEmpty)
        audioBlobSha256.toLowerCase(),
      for (final img in imageBlobSha256s)
        if (img.isNotEmpty) img.toLowerCase(),
    ];
    final embedsToAppend = <String>[];
    for (final sha in columnShas) {
      if (!embeddedBlobShas.add(sha)) {
        continue;
      }
      final blobRel = blobRelPathBySha256[sha];
      if (blobRel == null) {
        continue;
      }
      if (!isTrashedEntry && !activeBlobShas.contains(sha)) {
        continue;
      }
      embedsToAppend.add('![[$blobRel]]');
      rewrites.add(
        MigrationRewriteItem(
          entryId: entryId,
          targetRelPath: targetRelPath,
          kind: 'attachment_embed_appended',
          before: '',
          after: '![[$blobRel]]',
        ),
      );
    }

    final endsInFence = _endsInsideUnclosedCodeFence(body);
    if (embedsToAppend.isNotEmpty) {
      final embedBlock = embedsToAppend.join('\n');
      if (body.trim().isEmpty) {
        body = embedBlock;
      } else if (endsInFence) {
        // Prepend above an unclosed code fence so embeds remain live BFM links.
        body = '$embedBlock\n\n$body';
        prependedLineOffset += embedsToAppend.length + 1;
      } else {
        body = '${body.trimRight()}\n\n$embedBlock';
      }
    }

    // Ensure `privacy_level == 'private'` carries a live standalone `#private`
    // token outside code fences (`docs/design/file-vault.md` §10, `SPK-FV-05` §6.3 #4).
    var privateTagAppended = false;
    if (privacyLevel == PrivacyLevel.private &&
        !_bfm.parse(body).hasPrivateToken) {
      final appendedCandidate = body.trim().isEmpty
          ? '#private'
          : '${body.trimRight()}\n\n#private';
      if (_bfm.parse(appendedCandidate).hasPrivateToken) {
        body = appendedCandidate;
        privateTagAppended = true;
        rewrites.add(
          MigrationRewriteItem(
            entryId: entryId,
            targetRelPath: targetRelPath,
            kind: 'private_tag_appended',
            before: '',
            after: '#private',
          ),
        );
      } else {
        // Unclosed code fence swallowed the appended line: safely prepend!
        body = body.isEmpty ? '#private' : '#private\n\n$body';
        prependedLineOffset += 2;
        privateTagAppended = true;
        rewrites.add(
          MigrationRewriteItem(
            entryId: entryId,
            targetRelPath: targetRelPath,
            kind: 'private_tag_prepended',
            before: '',
            after: '#private',
          ),
        );
      }
    }

    return TransformedEntryBody(
      bodyMd: body,
      rewrites: rewrites,
      brokenOrTrashedLinks: brokenOrTrashedLinks,
      privateTagAppended: privateTagAppended,
      prependedLineOffset: prependedLineOffset,
      referencedBlobShas: embeddedBlobShas,
    );
  }

  /// Extracts all valid 64-hex `blink-blob://<sha256>` digests referenced
  /// outside fenced code blocks and inline code spans in [bodyMd].
  static Set<String> extractInlineBlobShas(String bodyMd) {
    final extracted = _bfm.extractForIndex(bodyMd);
    final shas = <String>{};
    for (final occ in extracted.linkOccurrences) {
      if (occ.kind == BfmRawLinkKind.legacyBlob && occ.legacyId != null) {
        shas.add(occ.legacyId!.toLowerCase());
      } else if (occ.kind == BfmRawLinkKind.wikiEmbed ||
          occ.kind == BfmRawLinkKind.wikilink) {
        final m = _blinkBlobWikiTargetRe.firstMatch(occ.rawTarget);
        if (m != null) {
          shas.add(m.group(1)!.toLowerCase());
        }
      }
    }
    return shas;
  }

  static String _wikiTargetForMarkdown(String relPath) {
    if (relPath.toLowerCase().endsWith('.md')) {
      return relPath.substring(0, relPath.length - 3);
    }
    return relPath;
  }

  static String _extractFirstNonEmptyLine(String bodyMd) {
    final normalized = bodyMd.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    for (final line in normalized.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) {
        return trimmed;
      }
    }
    return '';
  }

  static String _truncateStemByGrapheme(
    String stem, {
    required int maxUtf8Bytes,
    required int maxUtf16Units,
  }) {
    if (stem.length <= maxUtf16Units &&
        utf8.encode(stem).length <= maxUtf8Bytes) {
      return stem;
    }
    final buf = StringBuffer();
    var units = 0;
    var bytes = 0;
    for (final cluster in stem.characters) {
      final cBytes = utf8.encode(cluster).length;
      if (units + cluster.length > maxUtf16Units ||
          bytes + cBytes > maxUtf8Bytes) {
        break;
      }
      buf.write(cluster);
      units += cluster.length;
      bytes += cBytes;
    }
    return buf.toString().replaceAll(RegExp(r'[. ]+$'), '');
  }

  static bool _endsInsideUnclosedCodeFence(String bodyMd) {
    final lines = bodyMd
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .split('\n');
    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;
    for (final line in lines) {
      final match = _fenceLineRe.firstMatch(line);
      if (match != null) {
        final marker = match.group(1)!;
        if (!inFence) {
          inFence = true;
          fenceChar = marker[0];
          fenceLen = marker.length;
        } else if (marker[0] == fenceChar &&
            marker.length >= fenceLen &&
            line.trim().length == marker.length) {
          inFence = false;
        }
      }
    }
    return inFence;
  }

  static String _applyReplacements(
    String text,
    List<_TextReplacement> replacements,
  ) {
    if (replacements.isEmpty) {
      return text;
    }
    final sorted = List<_TextReplacement>.of(replacements)
      ..sort((a, b) => b.start.compareTo(a.start));
    var out = text;
    for (final r in sorted) {
      out = out.replaceRange(r.start, r.end, r.replacement);
    }
    return out;
  }
}

/// Output of transforming one format 1 entry's Markdown body for format 2.
@immutable
final class TransformedEntryBody {
  TransformedEntryBody({
    required this.bodyMd,
    required List<MigrationRewriteItem> rewrites,
    required this.brokenOrTrashedLinks,
    required this.privateTagAppended,
    required this.prependedLineOffset,
    required Set<String> referencedBlobShas,
  }) : rewrites = List<MigrationRewriteItem>.unmodifiable(rewrites),
       referencedBlobShas = Set<String>.unmodifiable(referencedBlobShas);

  final String bodyMd;
  final List<MigrationRewriteItem> rewrites;
  final int brokenOrTrashedLinks;
  final bool privateTagAppended;
  final int prependedLineOffset;
  final Set<String> referencedBlobShas;
}

final class _TextReplacement {
  const _TextReplacement(this.start, this.end, this.replacement);

  final int start;
  final int end;
  final String replacement;
}
