import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:characters/characters.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../errors/blink_error.dart';
import '../files/file_vault_layout.dart';
import '../files/path_rules.dart' as rules;
import 'file_sync_models.dart';

/// Maximum UTF-8 bytes for a logical conflict-copy filename (`SPK-FV-04` §5.3, `PT-12`).
const int conflictCopyMaxUtf8Bytes = 200;

/// Maximum UTF-16 code units for a logical conflict-copy filename (`SPK-FV-04` §5.3, `PT-12`).
const int conflictCopyMaxUtf16Units = 180;

/// Result of mapping a logical NFC sync path to a locally writable disk path (`SPK-FV-04` §5.4).
@immutable
final class MappedLocalPath {
  const MappedLocalPath({
    required this.relPath,
    required this.canonicalKey,
    required this.localRelPath,
    required this.localCanonicalKey,
    required this.osRelPath,
    this.remapReason,
  });

  final String relPath;
  final String canonicalKey;
  final String localRelPath;
  final String localCanonicalKey;
  final String osRelPath;

  /// One of `null`, `'win_reserved'`, `'invalid_chars'`, `'trailing_dot_space'`,
  /// `'case_collision'`, `'norm_collision'`, `'segment_too_long'`,
  /// `'path_too_long'`, `'parent_remapped'`.
  final String? remapReason;

  bool get isRemapped => remapReason != null;
}

/// Pure-Dart three-path cross-OS mapper, deterministic conflict-copy builder,
/// and runtime filesystem probe implementing `SPK-FV-04` (`PT-01`–`PT-16`).
abstract final class FileSyncPathMapper {
  static final RegExp _localTimePrefix = RegExp(
    r'^(\d{4}-\d{2}-\d{2})T(\d{2}):(\d{2})',
  );

  /// Probes the real volume hosting [layout] using a temporary marker under
  /// `.blink/.fs-probe/` (`SPK-FV-04` §5.3, `< 2 ms`).
  static SyncTargetPlatformCapabilities probeCapabilities(
    FileVaultLayout layout,
  ) {
    final probeDir = Directory(p.join(layout.internalDir.path, '.fs-probe'));
    var caseInsensitive = Platform.isWindows || Platform.isMacOS;
    var normInsensitive = Platform.isMacOS;
    try {
      probeDir.createSync(recursive: true);
      final upper = File(p.join(probeDir.path, 'CaseProbe.tmp'));
      final lower = File(p.join(probeDir.path, 'caseprobe.tmp'));
      if (upper.existsSync()) upper.deleteSync();
      if (lower.existsSync()) lower.deleteSync();
      upper.writeAsStringSync('1');
      caseInsensitive = lower.existsSync();
      if (upper.existsSync()) upper.deleteSync();

      final nfd = File(p.join(probeDir.path, 'e\u0301_probe.tmp'));
      final nfc = File(p.join(probeDir.path, '\u00E9_probe.tmp'));
      if (nfd.existsSync()) nfd.deleteSync();
      if (nfc.existsSync()) nfc.deleteSync();
      nfd.writeAsStringSync('1');
      normInsensitive = nfc.existsSync();
      if (nfd.existsSync()) nfd.deleteSync();
    } catch (_) {
      // Fallback to conservative OS defaults if probe directory is read-only.
    } finally {
      try {
        if (probeDir.existsSync()) {
          probeDir.deleteSync(recursive: true);
        }
      } catch (_) {}
    }

    final rootLen = rules
        .stripExtendedLengthPrefix(p.absolute(layout.root.path))
        .length;
    return SyncTargetPlatformCapabilities(
      isWindows: Platform.isWindows,
      isCaseInsensitive: caseInsensitive,
      isNormalizationInsensitive: normInsensitive,
      vaultRootLength: rootLen,
    );
  }

  /// Validates and normalizes an incoming wire logical `rel_path` (UTF-8 NFC,
  /// `/`-separated, no empty segments, `.` / `..`, `U+0000`, or reserved root entries).
  static String validateLogicalRelPath(
    String rawRelPath, {
    bool allowPrivateMarker = true,
  }) {
    if (rawRelPath.contains('\u0000')) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Sync rel_path must not contain U+0000',
      );
    }
    final normalizedSlashes = rawRelPath;
    if (normalizedSlashes.isEmpty ||
        normalizedSlashes.startsWith('/') ||
        normalizedSlashes.endsWith('/')) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Invalid sync logical rel_path: "$rawRelPath"',
      );
    }
    final segments = normalizedSlashes.split('/');
    for (final seg in segments) {
      if (seg.isEmpty || seg == '.' || seg == '..') {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message: 'Sync rel_path contains invalid segment: "$rawRelPath"',
        );
      }
    }
    final nfc = rules.toNfc(segments.join('/'));
    if (FileVaultLayout.isReservedRootEntry(nfc)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Sync rel_path targets BLINK reserved entry: "$nfc"',
      );
    }
    if (!allowPrivateMarker &&
        segments.last == FileVaultLayout.privateFolderMarker) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Unexpected .blink-private marker path',
      );
    }
    if (FileVaultLayout.isBlinkTempName(segments.last)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Sync rel_path targets temporary write file: "$nfc"',
      );
    }
    return nfc;
  }

  /// Maps a canonical logical NFC [logicalRelPath] to a locally writable
  /// `local_rel_path` / `os_rel_path` on [capabilities] (`SPK-FV-04` §5.4).
  ///
  /// [isDirectory] controls whether the final segment is treated as a folder
  /// (suffix appended at the end) vs a file (suffix inserted before extension).
  /// [directoryCaseCollisionWinner] optionally tells the mapper whether a
  /// parent directory segment collides case-insensitively with another folder
  /// and lost UTF-8 ordering.
  /// [forceLeafCaseCollision] applies `[<sha6>]` to the leaf segment with
  /// `remapReason = 'case_collision'` (`PT-14`).
  /// [isLocalPathTaken] optionally avoids remaining local slot collisions via
  /// `dedupeName`.
  static MappedLocalPath mapLogicalPathForTarget(
    String logicalRelPath, {
    required SyncTargetPlatformCapabilities capabilities,
    bool isDirectory = false,
    bool forceLeafCaseCollision = false,
    bool Function(String parentLocalRel, String logicalSegment)?
    isDirectoryCaseLoser,
    bool Function(String candidateLocalRelPath)? isLocalPathTaken,
  }) {
    final relPath = validateLogicalRelPath(logicalRelPath);
    final canonKey = rules.canonicalKey(relPath);
    final segments = relPath.split('/');
    final mappedSegments = <String>[];
    String? leafReason;
    var ancestorRemapped = false;

    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      final isLeaf = i == segments.length - 1;
      final segIsDir = isDirectory || !isLeaf;
      final parentLocalRel = mappedSegments.join('/');

      var segReason = _detectSegmentIssue(seg, capabilities: capabilities);
      if (segReason == null &&
          capabilities.isCaseInsensitive &&
          segIsDir &&
          isDirectoryCaseLoser != null &&
          isDirectoryCaseLoser(parentLocalRel, seg)) {
        segReason = 'case_collision';
      }
      if (segReason == null && isLeaf && forceLeafCaseCollision) {
        segReason = 'case_collision';
      }

      if (segReason == null) {
        mappedSegments.add(seg);
      } else {
        mappedSegments.add(
          _remapSegment(seg, isDirectory: segIsDir, capabilities: capabilities),
        );
        if (isLeaf) {
          leafReason = segReason;
        } else {
          ancestorRemapped = true;
        }
      }
    }

    String? remapReason =
        leafReason ?? (ancestorRemapped ? 'parent_remapped' : null);

    // Windows full-path > 255 auto-compression to <= 240 (`SPK-FV-04` §5.1 ③).
    if (capabilities.isWindows) {
      final compressed = _compressWindowsLongPath(
        mappedSegments,
        isDirectory: isDirectory,
        capabilities: capabilities,
      );
      if (compressed.changed) {
        mappedSegments
          ..clear()
          ..addAll(compressed.segments);
        remapReason ??= 'path_too_long';
      }
    }

    var localRelPath = mappedSegments.join('/');
    if (isLocalPathTaken != null && isLocalPathTaken(localRelPath)) {
      final parent = mappedSegments.length > 1
          ? mappedSegments.sublist(0, mappedSegments.length - 1).join('/')
          : '';
      final desiredLeaf = mappedSegments.last;
      final dedupedLeaf = rules.dedupeName(desiredLeaf, (candidate) {
        final candidateRel = parent.isEmpty ? candidate : '$parent/$candidate';
        return isLocalPathTaken(candidateRel);
      });
      localRelPath = parent.isEmpty ? dedupedLeaf : '$parent/$dedupedLeaf';
      remapReason ??= forceLeafCaseCollision
          ? 'case_collision'
          : 'norm_collision';
    }

    return MappedLocalPath(
      relPath: relPath,
      canonicalKey: canonKey,
      localRelPath: localRelPath,
      localCanonicalKey: rules.canonicalKey(localRelPath),
      osRelPath: localRelPath,
      remapReason: remapReason,
    );
  }

  /// Deterministically derives a valid 36-char RFC 9562 UUIDv7 for a conflict
  /// copy from the losing operation's [losingClientOpId] (`file-vault.md` §9).
  static String deriveConflictCopyFileId(String losingClientOpId) {
    final digest = crypto.sha256
        .convert(utf8.encode('blink-conflict-copy-v3:$losingClientOpId'))
        .bytes;
    final bytes = Uint8List.fromList(digest.sublist(0, 16));
    bytes[6] = (bytes[6] & 0x0F) | 0x70; // RFC 9562 version 7
    bytes[8] = (bytes[8] & 0x3F) | 0x80; // RFC 9562 variant 10xx
    return _formatUuid(bytes);
  }

  /// Deterministically derives a `sync_conflicts.id` UUIDv7 so duplicate
  /// ingestion never inserts duplicate open conflict rows.
  static String deriveConflictRecordId(
    String mainFileId,
    String conflictCopyFileId,
  ) {
    final digest = crypto.sha256
        .convert(
          utf8.encode('blink-sync-conflict-v3:$mainFileId:$conflictCopyFileId'),
        )
        .bytes;
    final bytes = Uint8List.fromList(digest.sublist(0, 16));
    bytes[6] = (bytes[6] & 0x0F) | 0x70;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
    return _formatUuid(bytes);
  }

  /// Computes the byte-identical logical NFC sibling conflict-copy path
  /// `<parent>/<stem> (冲突副本 <device> <YYYY-MM-DD HHmm>)<ext>` (`PT-12`,
  /// `SPK-FV-04` §5.3, `file-vault.md` §9).
  ///
  /// Uses the losing operation's own offset wall clock [losingOpLocalTime]
  /// (falling back to UTC [losingFallbackUtc]), never the receiver's local
  /// timezone, so devices across timezones converge to the exact same path.
  static String buildConflictCopyLogicalPath({
    required String mainLogicalRelPath,
    required String losingDeviceName,
    String? losingOpLocalTime,
    required DateTime losingFallbackUtc,
  }) {
    final cleanMain = validateLogicalRelPath(mainLogicalRelPath);
    final slash = cleanMain.lastIndexOf('/');
    final parentRel = slash < 0 ? '' : cleanMain.substring(0, slash);
    final fileName = slash < 0 ? cleanMain : cleanMain.substring(slash + 1);
    final (:stem, :ext) = rules.splitStemAndExt(fileName);

    final stamp = formatDeterministicConflictStamp(
      opLocalTime: losingOpLocalTime,
      fallbackUtc: losingFallbackUtc,
    );
    final deviceLabel = sanitizeConflictDeviceLabel(losingDeviceName);
    final suffix = ' (冲突副本 $deviceLabel $stamp)$ext';
    var copyName = _fitConflictSegment(stem, suffix);
    if (rules.isWindowsReservedName(copyName)) {
      copyName = '_$copyName';
    }
    return parentRel.isEmpty ? copyName : '$parentRel/$copyName';
  }

  /// Extracts `YYYY-MM-DD HHmm` from an offset ISO-8601 timestamp string
  /// without converting to the local host timezone (`PT-12`).
  static String formatDeterministicConflictStamp({
    String? opLocalTime,
    required DateTime fallbackUtc,
  }) {
    if (opLocalTime != null) {
      final match = _localTimePrefix.firstMatch(opLocalTime.trim());
      if (match != null) {
        return '${match.group(1)} ${match.group(2)}${match.group(3)}';
      }
    }
    final utc = fallbackUtc.toUtc();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-'
        '${two(utc.day)} ${two(utc.hour)}${two(utc.minute)}';
  }

  /// Sanitizes a peer device name and truncates by grapheme clusters to
  /// `<= 32` UTF-8 bytes and `<= 24` graphemes (`SPK-FV-04` §5.3).
  static String sanitizeConflictDeviceLabel(String rawName) {
    final cleaned = rules.sanitizeFileName(rawName, fallback: 'BLINK');
    final buf = StringBuffer();
    var bytes = 0;
    var graphemes = 0;
    for (final cluster in cleaned.characters) {
      if (graphemes >= 24) {
        break;
      }
      final clusterBytes = utf8.encode(cluster).length;
      if (bytes + clusterBytes > 32) {
        break;
      }
      buf.write(cluster);
      bytes += clusterBytes;
      graphemes += 1;
    }
    final label = buf.toString().trim().replaceAll(RegExp(r'[. ]+$'), '');
    return label.isEmpty ? 'BLINK' : label;
  }

  /// Compares two strings strictly by UTF-8 byte order (for deterministic
  /// directory case-collision winner selection, `SPK-FV-04` §5.3).
  static int compareUtf8Bytes(String a, String b) {
    final bytesA = utf8.encode(a);
    final bytesB = utf8.encode(b);
    final minLen = bytesA.length < bytesB.length
        ? bytesA.length
        : bytesB.length;
    for (var i = 0; i < minLen; i++) {
      final diff = bytesA[i] - bytesB[i];
      if (diff != 0) {
        return diff;
      }
    }
    return bytesA.length - bytesB.length;
  }

  // ---------------------------------------------------------------------------
  // Private helpers.
  // ---------------------------------------------------------------------------

  static String? _detectSegmentIssue(
    String segment, {
    required SyncTargetPlatformCapabilities capabilities,
  }) {
    if (segment.contains('\u0000')) {
      return 'invalid_chars';
    }
    if (capabilities.isWindows) {
      for (var i = 0; i < segment.length; i++) {
        final unit = segment.codeUnitAt(i);
        if (unit < 0x20 || unit == 0x7F || _isWindowsForbiddenChar(unit)) {
          return 'invalid_chars';
        }
      }
      if (segment.endsWith('.') || segment.endsWith(' ')) {
        return 'trailing_dot_space';
      }
      if (rules.isWindowsReservedName(segment)) {
        return 'win_reserved';
      }
      if (segment.length > capabilities.maxSegmentUtf16Units) {
        return 'segment_too_long';
      }
    } else {
      if (utf8.encode(segment).length > capabilities.maxSegmentUtf8Bytes ||
          segment.length > capabilities.maxSegmentUtf16Units) {
        return 'segment_too_long';
      }
    }
    return null;
  }

  static String _remapSegment(
    String originalSegment, {
    required bool isDirectory,
    required SyncTargetPlatformCapabilities capabilities,
  }) {
    final sha6 = crypto.sha256
        .convert(utf8.encode(originalSegment))
        .toString()
        .substring(0, 6);

    final String rawStem;
    final String rawExt;
    if (isDirectory) {
      rawStem = originalSegment;
      rawExt = '';
    } else {
      final split = rules.splitStemAndExt(originalSegment);
      final cleanExt = _replaceUnsafeChars(split.ext, forWindows: true);
      if (split.ext.isNotEmpty &&
          cleanExt == split.ext &&
          !cleanExt.endsWith('.') &&
          !cleanExt.endsWith(' ')) {
        rawStem = split.stem;
        rawExt = split.ext;
      } else {
        rawStem = originalSegment;
        rawExt = '';
      }
    }

    var base = _replaceUnsafeChars(rawStem, forWindows: capabilities.isWindows);
    base = _trimTrailingDotsAndSpaces(base);
    if (base.isEmpty) {
      base = '_unnamed';
    }
    if (capabilities.isWindows && rules.isWindowsReservedName('$base$rawExt')) {
      base = '_$base';
    }

    final tagSuffix = ' [$sha6]$rawExt';
    final maxUtf8 =
        capabilities.maxSegmentUtf8Bytes < rules.safeSegmentMaxUtf8Bytes
        ? capabilities.maxSegmentUtf8Bytes
        : rules.safeSegmentMaxUtf8Bytes;
    final maxUtf16 =
        capabilities.maxSegmentUtf16Units < rules.safeSegmentMaxUtf16Units
        ? capabilities.maxSegmentUtf16Units
        : rules.safeSegmentMaxUtf16Units;

    final candidate = '$base$tagSuffix';
    if (utf8.encode(candidate).length <= maxUtf8 &&
        candidate.length <= maxUtf16) {
      return candidate;
    }

    final truncated = _truncateGraphemes(
      base,
      maxUtf8Bytes: maxUtf8 - utf8.encode(tagSuffix).length,
      maxUtf16Units: maxUtf16 - tagSuffix.length,
    );
    final trimmed = _trimTrailingDotsAndSpaces(truncated);
    final safePrefix = trimmed.isEmpty ? '_unnamed' : trimmed;
    var finalName = '$safePrefix$tagSuffix';
    if (capabilities.isWindows && rules.isWindowsReservedName(finalName)) {
      finalName = '_$finalName';
    }
    return finalName;
  }

  static ({List<String> segments, bool changed}) _compressWindowsLongPath(
    List<String> inputSegments, {
    required bool isDirectory,
    required SyncTargetPlatformCapabilities capabilities,
  }) {
    final segments = List<String>.of(inputSegments);
    int fullLength() =>
        capabilities.vaultRootLength + 1 + segments.join('/').length;

    if (fullLength() <= capabilities.maxWindowsFullPathLength) {
      return (segments: segments, changed: false);
    }

    var changed = false;
    final targetBudget = capabilities.targetWindowsFullPathBudget;
    final uncompressibleIndices = <int>{};

    for (var round = 0; round < segments.length * 4; round++) {
      final excess = fullLength() - targetBudget;
      if (excess <= 0) {
        break;
      }

      // First try picking a segment that can be shortened while preserving its
      // file extension; only drop long extensions as a fallback if nothing else
      // can shrink and the path still exceeds target budget.
      int pickBest({required bool preserveExt}) {
        var bestIdx = -1;
        var bestGain = 0;
        for (var i = 0; i < segments.length; i++) {
          if (uncompressibleIndices.contains(i)) {
            continue;
          }
          final seg = segments[i];
          final segIsDir = isDirectory || i < segments.length - 1;
          final ext = (!preserveExt || segIsDir)
              ? ''
              : rules.splitStemAndExt(seg).ext;
          // Compressed format is `<prefix>~<sha6><ext>`, minimum 1 char prefix.
          final minLen = 1 + 7 + ext.length;
          final maxGain = seg.length - minLen;
          if (maxGain > bestGain) {
            bestGain = maxGain;
            bestIdx = i;
          }
        }
        return bestIdx;
      }

      var preserveExt = true;
      var bestIdx = pickBest(preserveExt: true);
      if (bestIdx < 0) {
        preserveExt = false;
        bestIdx = pickBest(preserveExt: false);
      }
      if (bestIdx < 0) {
        break;
      }

      final seg = segments[bestIdx];
      final segIsDir = isDirectory || bestIdx < segments.length - 1;
      final sha6 = crypto.sha256
          .convert(utf8.encode(seg))
          .toString()
          .substring(0, 6);
      final (:stem, :ext) = (!preserveExt || segIsDir)
          ? (stem: seg, ext: '')
          : rules.splitStemAndExt(seg);
      final tail = '~$sha6$ext';
      final minLen = tail.length + 1;
      final maxLen = seg.length - 1;
      if (minLen > maxLen) {
        uncompressibleIndices.add(bestIdx);
        continue;
      }
      final desiredLen = (seg.length - excess).clamp(minLen, maxLen);
      final maxStemUnits = desiredLen - tail.length;
      if (maxStemUnits <= 0) {
        uncompressibleIndices.add(bestIdx);
        continue;
      }
      final prefix = _trimTrailingDotsAndSpaces(
        _truncateGraphemes(
          stem,
          maxUtf8Bytes: maxStemUnits * 4,
          maxUtf16Units: maxStemUnits,
        ),
      );
      var compressed = '${prefix.isEmpty ? '_' : prefix}$tail';
      if (rules.isWindowsReservedName(compressed)) {
        compressed = '_$compressed';
      }
      if (compressed.length >= seg.length) {
        uncompressibleIndices.add(bestIdx);
        continue;
      }
      segments[bestIdx] = compressed;
      changed = true;
    }

    return (segments: segments, changed: changed);
  }

  static String _fitConflictSegment(String stem, String suffix) {
    final full = '$stem$suffix';
    if (utf8.encode(full).length <= conflictCopyMaxUtf8Bytes &&
        full.length <= conflictCopyMaxUtf16Units) {
      return full;
    }
    final hash4 = crypto.sha256
        .convert(utf8.encode(stem))
        .toString()
        .substring(0, 4);
    final tail = '~$hash4$suffix';
    final maxUtf8 = conflictCopyMaxUtf8Bytes - utf8.encode(tail).length;
    final maxUtf16 = conflictCopyMaxUtf16Units - tail.length;
    if (maxUtf8 <= 0 || maxUtf16 <= 0) {
      return rules.sanitizeFileName(full);
    }
    final prefix = _truncateGraphemes(
      stem,
      maxUtf8Bytes: maxUtf8,
      maxUtf16Units: maxUtf16,
    ).replaceAll(RegExp(r' +$'), '');
    return '$prefix$tail';
  }

  static String _truncateGraphemes(
    String input, {
    required int maxUtf8Bytes,
    required int maxUtf16Units,
  }) {
    if (maxUtf8Bytes <= 0 || maxUtf16Units <= 0) {
      return '';
    }
    final buf = StringBuffer();
    var bytes = 0;
    var units = 0;
    for (final cluster in input.characters) {
      final clusterBytes = utf8.encode(cluster).length;
      if (bytes + clusterBytes > maxUtf8Bytes ||
          units + cluster.length > maxUtf16Units) {
        break;
      }
      buf.write(cluster);
      bytes += clusterBytes;
      units += cluster.length;
    }
    return buf.toString();
  }

  static String _replaceUnsafeChars(String input, {required bool forWindows}) {
    final buf = StringBuffer();
    for (var i = 0; i < input.length; i++) {
      final unit = input.codeUnitAt(i);
      if (unit == 0x00 ||
          (forWindows &&
              (unit < 0x20 || unit == 0x7F || _isWindowsForbiddenChar(unit)))) {
        buf.write('_');
      } else {
        buf.writeCharCode(unit);
      }
    }
    return buf.toString();
  }

  static String _trimTrailingDotsAndSpaces(String input) {
    var end = input.length;
    while (end > 0) {
      final unit = input.codeUnitAt(end - 1);
      if (unit != 0x20 && unit != 0x2E) {
        break;
      }
      end--;
    }
    return end == input.length ? input : input.substring(0, end);
  }

  static bool _isWindowsForbiddenChar(int unit) =>
      unit == 0x3C || // <
      unit == 0x3E || // >
      unit == 0x3A || // :
      unit == 0x22 || // "
      unit == 0x2F || // /
      unit == 0x5C || // \
      unit == 0x7C || // |
      unit == 0x3F || // ?
      unit == 0x2A; // *

  static String _formatUuid(Uint8List bytes) {
    final buffer = StringBuffer();
    for (var i = 0; i < 16; i++) {
      if (i == 4 || i == 6 || i == 8 || i == 10) {
        buffer.write('-');
      }
      buffer.write(bytes[i].toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }
}
