import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:blink_core/blink_core.dart';
import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/path_utils.dart';

// =============================================================================
// 1. Flat SliverVariedExtentList Row Model (`SPK-FV-02`)
// =============================================================================

/// Single virtualized row inside the flat `SliverVariedExtentList.builder`
/// used by the Media Mode main panel (`SPK-FV-02`, `docs/ui.md` §4.5).
@immutable
sealed class MediaGridRow {
  const MediaGridRow({required this.extent});

  /// Fixed vertical extent of this row in logical pixels.
  final double extent;
}

/// Monthly section header row (`40px`, e.g. `2026年12月 · 12 项`).
@immutable
final class MediaMonthHeaderRow extends MediaGridRow {
  const MediaMonthHeaderRow({
    required this.yearMonthKey,
    required this.label,
    required this.itemCount,
    super.extent = 40.0,
  });

  final String yearMonthKey;
  final String label;
  final int itemCount;
}

/// Multi-column image/video thumbnail row (`160px` desktop tiles + `12px` gap = `172px`).
@immutable
final class MediaVisualGridRow extends MediaGridRow {
  const MediaVisualGridRow({
    required this.yearMonthKey,
    required this.items,
    required this.columns,
    required this.tileSize,
    required super.extent,
  });

  final String yearMonthKey;
  final List<VaultFileRecord> items;
  final int columns;
  final double tileSize;
}

/// Single audio file list row (`64px`).
@immutable
final class MediaAudioListRow extends MediaGridRow {
  const MediaAudioListRow({
    required this.yearMonthKey,
    required this.item,
    super.extent = 64.0,
  });

  final String yearMonthKey;
  final VaultFileRecord item;
}

/// Projects filtered media files into a single flat list of monthly headers,
/// multi-column visual thumbnail rows, and audio list rows for
/// `SliverVariedExtentList.builder` (`SPK-FV-02`).
List<MediaGridRow> buildMediaGridRows(
  List<VaultFileRecord> items, {
  required int columns,
  double tileSize = 160.0,
  double rowSpacing = 12.0,
}) {
  if (items.isEmpty) {
    return const <MediaGridRow>[];
  }
  final safeColumns = math.max(1, columns);
  final visualExtent = tileSize + rowSpacing;

  // Group by local YYYY-MM based on `createdAt` (fallback `mtimeMs`).
  final grouped = <String, List<VaultFileRecord>>{};
  for (final item in items) {
    final dt = mediaTimestampOf(item);
    final key =
        '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}';
    grouped.putIfAbsent(key, () => <VaultFileRecord>[]).add(item);
  }

  final sortedMonths = grouped.keys.toList()..sort((a, b) => b.compareTo(a));
  final rows = <MediaGridRow>[];

  for (final ym in sortedMonths) {
    final monthItems = grouped[ym]!
      ..sort((a, b) => mediaTimestampOf(b).compareTo(mediaTimestampOf(a)));
    final parts = ym.split('-');
    final label = parts.length == 2
        ? '${parts[0]}年${int.parse(parts[1])}月'
        : ym;

    rows.add(
      MediaMonthHeaderRow(
        yearMonthKey: ym,
        label: label,
        itemCount: monthItems.length,
      ),
    );

    final visuals = monthItems
        .where(
          (f) => f.kind == VaultFileKind.image || f.kind == VaultFileKind.video,
        )
        .toList(growable: false);
    final audios = monthItems
        .where((f) => f.kind == VaultFileKind.audio)
        .toList(growable: false);

    for (var i = 0; i < visuals.length; i += safeColumns) {
      final end = math.min(i + safeColumns, visuals.length);
      rows.add(
        MediaVisualGridRow(
          yearMonthKey: ym,
          items: visuals.sublist(i, end),
          columns: safeColumns,
          tileSize: tileSize,
          extent: visualExtent,
        ),
      );
    }

    for (final audio in audios) {
      rows.add(MediaAudioListRow(yearMonthKey: ym, item: audio));
    }
  }

  return List<MediaGridRow>.unmodifiable(rows);
}

/// Resolves the canonical local timestamp used for monthly grouping (`createdAt`
/// per `file-vault.md` §3, falling back to `mtimeMs`).
DateTime mediaTimestampOf(VaultFileRecord record) {
  final parsed = DateTime.tryParse(record.createdAt);
  if (parsed != null) {
    return parsed.toLocal();
  }
  return DateTime.fromMillisecondsSinceEpoch(record.mtimeMs).toLocal();
}

// =============================================================================
// 2. Timestamps (`@t[mm:ss]`) & Strictly Read-Only Container Duration Probe
// =============================================================================

final RegExp _blinkTimestampPattern = RegExp(
  r'^(?:@t\[)?(\d{1,3}):([0-5]\d)(?::([0-5]\d))?\]?$',
  caseSensitive: false,
);

/// Parses `@t[mm:ss]`, `@t[hh:mm:ss]`, `mm:ss`, or `hh:mm:ss` into a [Duration].
Duration? parseBlinkTimestamp(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  final match = _blinkTimestampPattern.firstMatch(trimmed);
  if (match == null) {
    return null;
  }
  final first = int.tryParse(match.group(1)!);
  final second = int.tryParse(match.group(2)!);
  final thirdRaw = match.group(3);
  if (first == null || second == null) {
    return null;
  }
  if (thirdRaw != null) {
    final third = int.tryParse(thirdRaw);
    if (third == null) {
      return null;
    }
    return Duration(hours: first, minutes: second, seconds: third);
  }
  return Duration(minutes: first, seconds: second);
}

/// Formats a media duration as `mm:ss` (or `h:mm:ss` when `>= 1h`).
String formatMediaDuration(Duration duration) {
  final totalSeconds = math.max(0, duration.inSeconds);
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final ss = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    final mm = minutes.toString().padLeft(2, '0');
    return '$hours:$mm:$ss';
  }
  final mm = minutes.toString().padLeft(2, '0');
  return '$mm:$ss';
}

/// Formats a position as BFM v1 `@t[mm:ss]` (or `@t[h:mm:ss]`) timestamp syntax.
String formatBlinkTimestampTag(Duration position) =>
    '@t[${formatMediaDuration(position)}]';

bool _isRegularFileNoFollow(String path) {
  try {
    return FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.file;
  } on FileSystemException {
    return false;
  }
}

bool _isSymlinkNoFollow(String path) {
  try {
    return FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link;
  } on FileSystemException {
    return false;
  }
}

String _normalizePathForContainment(String rawPath) {
  final slash = rawPath.replaceAll('\\', '/');
  final collapsed = slash.replaceAll(RegExp(r'/+'), '/');
  final trimmed = collapsed.length > 1 && collapsed.endsWith('/')
      ? collapsed.substring(0, collapsed.length - 1)
      : collapsed;
  return Platform.isWindows ? trimmed.toLowerCase() : trimmed;
}

/// Top-level helper executed on a background Isolate to enforce the
/// `.blink/cache/thumbs/` disk LRU budget without blocking the UI Isolate.
int _evictDiskCacheDirSync(String thumbsDirPath, int diskMaxBytes) {
  final thumbsDir = Directory(thumbsDirPath);
  if (_isSymlinkNoFollow(thumbsDirPath) || !thumbsDir.existsSync()) {
    return 0;
  }
  final entries = <({File file, int size, DateTime modified})>[];
  var totalBytes = 0;
  final staleCutoff = DateTime.now().subtract(const Duration(seconds: 60));
  try {
    for (final entity in thumbsDir.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) {
        continue;
      }
      if (!_isRegularFileNoFollow(entity.path)) {
        continue;
      }
      final stat = entity.statSync();
      if (entity.path.endsWith('.blink-tmp')) {
        if (stat.modified.isBefore(staleCutoff)) {
          try {
            entity.deleteSync();
          } catch (_) {}
        }
        continue;
      }
      totalBytes += stat.size;
      entries.add((file: entity, size: stat.size, modified: stat.modified));
    }
  } on FileSystemException {
    return 0;
  }

  if (totalBytes <= diskMaxBytes) {
    return 0;
  }

  // Oldest modified first.
  entries.sort((a, b) => a.modified.compareTo(b.modified));
  var evicted = 0;
  for (final entry in entries) {
    if (totalBytes <= diskMaxBytes) {
      break;
    }
    try {
      if (_isRegularFileNoFollow(entry.file.path)) {
        entry.file.deleteSync();
        totalBytes -= entry.size;
        evicted++;
      }
    } catch (_) {}
  }
  return evicted;
}

/// Strictly read-only (`INV-01`), bounded-read container header probe returning
/// media duration for common MP4/M4A/MOV, WAV, and FLAC files without reading
/// large payloads into memory, touching OS audio devices, or following symlinks
/// (`INV-12`).
Duration? probeMediaDurationSync(File file) {
  if (!_isRegularFileNoFollow(file.path)) {
    return null;
  }
  RandomAccessFile? raf;
  try {
    final length = file.lengthSync();
    if (length < 12) {
      return null;
    }
    raf = file.openSync(mode: FileMode.read);
    final header = raf.readSync(12);
    if (header.length < 12) {
      return null;
    }

    // WAV: `RIFF` + size + `WAVE`
    if (header[0] == 0x52 &&
        header[1] == 0x49 &&
        header[2] == 0x46 &&
        header[3] == 0x46 &&
        header[8] == 0x57 &&
        header[9] == 0x41 &&
        header[10] == 0x56 &&
        header[11] == 0x45) {
      return _probeWavDuration(raf, length);
    }

    // FLAC: `fLaC`
    if (header[0] == 0x66 &&
        header[1] == 0x4C &&
        header[2] == 0x61 &&
        header[3] == 0x43) {
      return _probeFlacDuration(raf, length);
    }

    // ISO BMFF (MP4/M4V/M4A/MOV): box type at bytes 4..7 is `ftyp` or `moov` or `wide` or `mdat`
    final boxType = String.fromCharCodes(header.sublist(4, 8));
    if (boxType == 'ftyp' ||
        boxType == 'moov' ||
        boxType == 'free' ||
        boxType == 'wide' ||
        boxType == 'mdat') {
      return _probeIsoBmffDuration(raf, length);
    }
  } catch (_) {
    return null;
  } finally {
    try {
      raf?.closeSync();
    } catch (_) {}
  }
  return null;
}

Duration? _probeWavDuration(RandomAccessFile raf, int fileLength) {
  var offset = 12;
  int? byteRate;
  int? dataBytes;
  var chunksVisited = 0;

  while (offset + 8 <= fileLength && chunksVisited < 64) {
    chunksVisited++;
    raf.setPositionSync(offset);
    final chunkHdr = raf.readSync(8);
    if (chunkHdr.length < 8) {
      break;
    }
    final bd = ByteData.sublistView(chunkHdr);
    final id = String.fromCharCodes(chunkHdr.sublist(0, 4));
    final size = bd.getUint32(4, Endian.little);
    if (id == 'fmt ' && size >= 16 && offset + 8 + 16 <= fileLength) {
      final fmt = raf.readSync(16);
      if (fmt.length >= 16) {
        final fmtBd = ByteData.sublistView(fmt);
        byteRate = fmtBd.getUint32(8, Endian.little);
      }
    } else if (id == 'data') {
      dataBytes = size;
    }
    if (byteRate != null && byteRate > 0 && dataBytes != null) {
      final ms = (dataBytes * 1000) ~/ byteRate;
      return Duration(milliseconds: ms);
    }
    final paddedSize = size + (size.isOdd ? 1 : 0);
    offset += 8 + paddedSize;
  }
  return null;
}

Duration? _probeFlacDuration(RandomAccessFile raf, int fileLength) {
  if (fileLength < 42) {
    return null;
  }
  raf.setPositionSync(4);
  final blockHdr = raf.readSync(4);
  if (blockHdr.length < 4) {
    return null;
  }
  final blockType = blockHdr[0] & 0x7F;
  final blockSize = (blockHdr[1] << 16) | (blockHdr[2] << 8) | blockHdr[3];
  if (blockType != 0 || blockSize < 34) {
    return null;
  }
  final info = raf.readSync(34);
  if (info.length < 34) {
    return null;
  }
  // Bytes 10..17 contain sample rate (20 bits), channels (3), bps (5), total samples (36).
  final sampleRate =
      (info[10] << 12) | (info[11] << 4) | ((info[12] & 0xF0) >> 4);
  final totalSamples =
      ((info[13] & 0x0F) << 32) |
      (info[14] << 24) |
      (info[15] << 16) |
      (info[16] << 8) |
      info[17];
  if (sampleRate <= 0 || totalSamples <= 0) {
    return null;
  }
  final ms = (totalSamples * 1000) ~/ sampleRate;
  return Duration(milliseconds: ms);
}

Duration? _probeIsoBmffDuration(RandomAccessFile raf, int fileLength) {
  var offset = 0;
  var boxesVisited = 0;

  while (offset + 8 <= fileLength && boxesVisited < 128) {
    boxesVisited++;
    raf.setPositionSync(offset);
    final hdr = raf.readSync(8);
    if (hdr.length < 8) {
      break;
    }
    final bd = ByteData.sublistView(hdr);
    var size = bd.getUint32(0, Endian.big);
    final type = String.fromCharCodes(hdr.sublist(4, 8));
    var headerLen = 8;
    if (size == 1 && offset + 16 <= fileLength) {
      final ext = raf.readSync(8);
      if (ext.length < 8) {
        break;
      }
      size = ByteData.sublistView(ext).getUint64(0, Endian.big);
      headerLen = 16;
    } else if (size == 0) {
      size = fileLength - offset;
    }
    if (size < headerLen) {
      break;
    }
    if (type == 'moov') {
      return _probeMvhdInsideMoov(
        raf,
        offset + headerLen,
        math.min(fileLength, offset + size),
      );
    }
    offset += size;
  }
  return null;
}

Duration? _probeMvhdInsideMoov(
  RandomAccessFile raf,
  int startOffset,
  int endOffset,
) {
  var offset = startOffset;
  var boxesVisited = 0;
  while (offset + 8 <= endOffset && boxesVisited < 64) {
    boxesVisited++;
    raf.setPositionSync(offset);
    final hdr = raf.readSync(8);
    if (hdr.length < 8) {
      break;
    }
    final bd = ByteData.sublistView(hdr);
    var size = bd.getUint32(0, Endian.big);
    final type = String.fromCharCodes(hdr.sublist(4, 8));
    if (size == 0) {
      size = endOffset - offset;
    }
    if (size < 8) {
      break;
    }
    if (type == 'mvhd' && offset + 28 <= endOffset) {
      final payloadLen = math.min(36, endOffset - (offset + 8));
      final payload = raf.readSync(payloadLen);
      if (payload.length < 20) {
        return null;
      }
      final version = payload[0];
      final pbd = ByteData.sublistView(payload);
      if (version == 0 && payload.length >= 20) {
        final timescale = pbd.getUint32(12, Endian.big);
        final durationUnits = pbd.getUint32(16, Endian.big);
        if (timescale > 0 && durationUnits > 0) {
          return Duration(milliseconds: (durationUnits * 1000) ~/ timescale);
        }
      } else if (version == 1 && payload.length >= 32) {
        final timescale = pbd.getUint32(20, Endian.big);
        final durationUnits = pbd.getUint64(24, Endian.big);
        if (timescale > 0 && durationUnits > 0) {
          return Duration(milliseconds: (durationUnits * 1000) ~/ timescale);
        }
      }
      return null;
    }
    offset += size;
  }
  return null;
}

// =============================================================================
// 3. Two-Tier Thumbnail Cache (`.blink/cache/thumbs/`, Disk & Memory LRU, LIFO 4)
// =============================================================================

/// Cached thumbnail payload held in the bounded memory LRU.
@immutable
class MediaThumbnailResult {
  const MediaThumbnailResult.raster({
    required this.bytes,
    required this.estimatedRgbaBytes,
    this.fromDiskCache = false,
  }) : sanitizedSvg = null,
       errorMessage = null;

  const MediaThumbnailResult.svg({
    required this.sanitizedSvg,
    required this.estimatedRgbaBytes,
  }) : bytes = null,
       fromDiskCache = false,
       errorMessage = null;

  const MediaThumbnailResult.failed(this.errorMessage)
    : bytes = null,
      sanitizedSvg = null,
      estimatedRgbaBytes = 0,
      fromDiskCache = false;

  final Uint8List? bytes;
  final String? sanitizedSvg;
  final int estimatedRgbaBytes;
  final bool fromDiskCache;
  final String? errorMessage;

  bool get isSuccess => bytes != null || sanitizedSvg != null;
}

/// Optional injectable raster thumbnail generator for deterministic testing.
typedef RasterThumbnailBuilder =
    Future<({Uint8List pngBytes, int width, int height})?> Function(
      File sourceFile,
      int maxDimension,
    );

/// Cancellation token for viewport LIFO thumbnail loading.
class ThumbnailCancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

/// Two-tier thumbnail cache matching `SPK-FV-02` thresholds:
/// - Disk LRU in `<vault>/.blink/cache/thumbs/<key[0:2]>/<key>_320.png`:
///   desktop `512 MiB` / mobile `128 MiB`
/// - Memory LRU:
///   desktop `64 MiB` (`<= 200` items) / mobile `32 MiB` (`<= 100` items)
/// - Viewport LIFO concurrency semaphore:
///   desktop `4` / mobile `2` (cancels off-screen queued jobs)
class MediaThumbnailCache {
  MediaThumbnailCache({
    required Directory cacheRootDir,
    bool isMobile = false,
    int? diskMaxBytes,
    int? memoryMaxBytes,
    int? memoryMaxItems,
    int? maxConcurrent,
    this.thumbnailMaxDim = 320,
    RasterThumbnailBuilder? rasterBuilder,
  }) : thumbsDir = Directory(pathJoin(cacheRootDir.path, 'thumbs')),
       diskMaxBytes =
           diskMaxBytes ??
           (isMobile ? mobileDiskMaxBytes : desktopDiskMaxBytes),
       memoryMaxBytes =
           memoryMaxBytes ??
           (isMobile ? mobileMemoryMaxBytes : desktopMemoryMaxBytes),
       memoryMaxItems =
           memoryMaxItems ??
           (isMobile ? mobileMemoryMaxItems : desktopMemoryMaxItems),
       maxConcurrent =
           maxConcurrent ??
           (isMobile ? mobileMaxConcurrent : desktopMaxConcurrent),
       _rasterBuilder = rasterBuilder ?? _defaultRasterThumbnailBuilder;

  static const int desktopDiskMaxBytes = 512 * 1024 * 1024;
  static const int mobileDiskMaxBytes = 128 * 1024 * 1024;
  static const int desktopMemoryMaxBytes = 64 * 1024 * 1024;
  static const int mobileMemoryMaxBytes = 32 * 1024 * 1024;
  static const int desktopMemoryMaxItems = 200;
  static const int mobileMemoryMaxItems = 100;
  static const int desktopMaxConcurrent = 4;
  static const int mobileMaxConcurrent = 2;

  final Directory thumbsDir;
  final int diskMaxBytes;
  final int memoryMaxBytes;
  final int memoryMaxItems;
  final int maxConcurrent;
  final int thumbnailMaxDim;
  final RasterThumbnailBuilder _rasterBuilder;

  final LinkedHashMap<String, MediaThumbnailResult> _memoryLru =
      LinkedHashMap<String, MediaThumbnailResult>();
  int _memoryUsedBytes = 0;

  // Viewport LIFO concurrency queue.
  final List<_PendingThumbJob> _lifoQueue = <_PendingThumbJob>[];
  int _activeWorkers = 0;
  int _peakConcurrentWorkers = 0;
  bool _disposed = false;

  // Throttled background Isolate disk LRU eviction state.
  static final RegExp _safeHexKeyPattern = RegExp(r'^[0-9a-fA-F]{16,64}$');
  static const int _diskEvictionWriteStride = 32;
  static const int _svgIsolateThresholdBytes = 128 * 1024;
  static const Duration _svgSanitizeTimeout = Duration(seconds: 3);
  static int _tmpWriteSeq = 0;

  int _writesSinceEviction = 0;
  int _bytesWrittenSinceEviction = 0;
  int _scheduledEvictionCount = 0;
  Future<int>? _backgroundEviction;

  int get memoryEntryCount => _memoryLru.length;
  int get memoryUsedBytes => _memoryUsedBytes;
  int get activeWorkerCount => _activeWorkers;
  int get peakConcurrentWorkers => _peakConcurrentWorkers;
  int get queuedCount => _lifoQueue.length;
  int get scheduledEvictionCount => _scheduledEvictionCount;

  /// Computes a stable filesystem-safe hex cache key for [record].
  static String cacheKeyFor(VaultFileRecord record) {
    final sha = record.contentSha256;
    if (sha != null && _safeHexKeyPattern.hasMatch(sha)) {
      return sha.toLowerCase();
    }
    return _fnv1a64Hex('${record.fileId}|${record.byteSize}|${record.mtimeMs}');
  }

  /// Resolves `.blink/cache/thumbs/<key[0:2]>/<key>_320.png` after enforcing a
  /// strict hexadecimal key whitelist and containment strictly inside [thumbsDir].
  File diskCacheFileFor(String cacheKey) {
    if (!_safeHexKeyPattern.hasMatch(cacheKey)) {
      throw ArgumentError.value(
        cacheKey,
        'cacheKey',
        'Thumbnail cache key must be 16-64 hexadecimal characters',
      );
    }
    final normalizedKey = cacheKey.toLowerCase();
    final shard = normalizedKey.substring(0, 2);
    final candidatePath = pathJoin(
      pathJoin(thumbsDir.path, shard),
      '${normalizedKey}_$thumbnailMaxDim.png',
    );
    final rootPrefix = '${_normalizePathForContainment(thumbsDir.path)}/';
    final candidateNorm = _normalizePathForContainment(candidatePath);
    if (!candidateNorm.startsWith(rootPrefix) ||
        candidateNorm.split('/').contains('..')) {
      throw ArgumentError.value(
        cacheKey,
        'cacheKey',
        'Resolved thumbnail cache path escapes thumbsDir',
      );
    }
    return File(candidatePath);
  }

  /// Returns an already-cached memory thumbnail if present (promoting LRU).
  MediaThumbnailResult? peekMemory(VaultFileRecord record) {
    final key = cacheKeyFor(record);
    final hit = _memoryLru.remove(key);
    if (hit != null) {
      _memoryLru[key] = hit;
    }
    return hit;
  }

  /// Loads a thumbnail for [record] with memory LRU -> disk LRU -> LIFO decode.
  Future<MediaThumbnailResult> loadThumbnail({
    required VaultFileRecord record,
    required File diskFile,
    ThumbnailCancelToken? cancelToken,
  }) {
    if (_disposed) {
      return Future<MediaThumbnailResult>.value(
        const MediaThumbnailResult.failed('缓存已关闭'),
      );
    }
    final memHit = peekMemory(record);
    if (memHit != null) {
      return Future<MediaThumbnailResult>.value(memHit);
    }

    final completer = Completer<MediaThumbnailResult>();
    final job = _PendingThumbJob(
      record: record,
      diskFile: diskFile,
      cancelToken: cancelToken,
      completer: completer,
    );
    _lifoQueue.add(job);
    _pumpQueue();
    return completer.future;
  }

  void _pumpQueue() {
    while (!_disposed &&
        _activeWorkers < maxConcurrent &&
        _lifoQueue.isNotEmpty) {
      // Pop from the end (LIFO: most recently visible viewport tile goes first).
      final job = _lifoQueue.removeLast();
      if (job.cancelToken?.isCancelled ?? false) {
        if (!job.completer.isCompleted) {
          job.completer.complete(const MediaThumbnailResult.failed('已取消'));
        }
        continue;
      }
      _activeWorkers++;
      if (_activeWorkers > _peakConcurrentWorkers) {
        _peakConcurrentWorkers = _activeWorkers;
      }
      unawaited(_runJob(job));
    }
  }

  Future<void> _runJob(_PendingThumbJob job) async {
    try {
      if (_disposed || (job.cancelToken?.isCancelled ?? false)) {
        if (!job.completer.isCompleted) {
          job.completer.complete(const MediaThumbnailResult.failed('已取消'));
        }
        return;
      }
      final result = await _loadOrGenerate(job.record, job.diskFile);
      if (!job.completer.isCompleted) {
        job.completer.complete(result);
      }
    } catch (error) {
      if (!job.completer.isCompleted) {
        job.completer.complete(MediaThumbnailResult.failed('$error'));
      }
    } finally {
      _activeWorkers--;
      _pumpQueue();
    }
  }

  Future<MediaThumbnailResult> _loadOrGenerate(
    VaultFileRecord record,
    File diskFile,
  ) async {
    final key = cacheKeyFor(record);
    final memHit = _memoryLru.remove(key);
    if (memHit != null) {
      _memoryLru[key] = memHit;
      return memHit;
    }

    if (_isSymlinkNoFollow(diskFile.path)) {
      return const MediaThumbnailResult.failed('出于安全限制，跳过符号链接文件');
    }
    if (!_isRegularFileNoFollow(diskFile.path)) {
      return const MediaThumbnailResult.failed('文件不存在');
    }

    final ext = pathExtension(record.osRelPath).toLowerCase();
    if (ext == '.svg') {
      try {
        final rawLen = diskFile.lengthSync();
        if (rawLen == 0 || rawLen > 5 * 1024 * 1024) {
          return const MediaThumbnailResult.failed('SVG 超限或为空');
        }
        final rawSvg = await diskFile.readAsString();
        final StandaloneSvgSanitizeResult sanitized;
        if (rawLen >= _svgIsolateThresholdBytes) {
          sanitized = await Isolate.run(() => sanitizeStandaloneSvg(rawSvg))
              .timeout(_svgSanitizeTimeout);
        } else {
          sanitized = sanitizeStandaloneSvg(rawSvg);
        }
        if (sanitized.isBlocked || !sanitized.hasDrawableContent) {
          return MediaThumbnailResult.failed(
            sanitized.blockReason ?? 'SVG 不可预览',
          );
        }
        final entry = MediaThumbnailResult.svg(
          sanitizedSvg: sanitized.svg,
          estimatedRgbaBytes: math.max(16 * 1024, sanitized.svg.length * 2),
        );
        _putMemory(key, entry);
        return entry;
      } on TimeoutException {
        return const MediaThumbnailResult.failed('SVG 净化超时');
      } catch (error) {
        return MediaThumbnailResult.failed('读取 SVG 失败：$error');
      }
    }

    // Check disk LRU cache first (`.blink/cache/thumbs/<shard>/<key>_320.png`),
    // strictly refusing to follow symlinks (`INV-12`).
    final thumbFile = diskCacheFileFor(key);
    final cachePathSafe =
        !_isSymlinkNoFollow(thumbsDir.path) &&
        !_isSymlinkNoFollow(thumbFile.parent.path);
    if (cachePathSafe && _isRegularFileNoFollow(thumbFile.path)) {
      try {
        final cachedBytes = await thumbFile.readAsBytes();
        if (cachedBytes.isNotEmpty) {
          // Touch mtime for disk LRU tracking.
          try {
            thumbFile.setLastModifiedSync(DateTime.now());
          } catch (_) {}
          final estRgba = _estimateRgbaBytes(cachedBytes);
          final entry = MediaThumbnailResult.raster(
            bytes: cachedBytes,
            estimatedRgbaBytes: estRgba,
            fromDiskCache: true,
          );
          _putMemory(key, entry);
          return entry;
        }
      } catch (_) {
        // Fall through to regenerate if cache file is unreadable.
      }
    }

    // Generate resized <= 320px thumbnail read-only (`INV-01`).
    final built = await _rasterBuilder(diskFile, thumbnailMaxDim);
    if (built == null || built.pngBytes.isEmpty) {
      return const MediaThumbnailResult.failed('无法解码缩略图');
    }

    final wrote = await _writeDiskCacheAtomic(thumbFile, built.pngBytes);
    if (wrote) {
      _maybeScheduleDiskLruEviction(built.pngBytes.length);
    }

    final estRgba = math.max(4 * 1024, built.width * built.height * 4);
    final entry = MediaThumbnailResult.raster(
      bytes: built.pngBytes,
      estimatedRgbaBytes: estRgba,
      fromDiskCache: false,
    );
    _putMemory(key, entry);
    return entry;
  }

  void _putMemory(String key, MediaThumbnailResult entry) {
    final existing = _memoryLru.remove(key);
    if (existing != null) {
      _memoryUsedBytes -= existing.estimatedRgbaBytes;
    }
    _memoryLru[key] = entry;
    _memoryUsedBytes += entry.estimatedRgbaBytes;

    while (_memoryLru.length > 1 &&
        (_memoryUsedBytes > memoryMaxBytes ||
            _memoryLru.length > memoryMaxItems)) {
      final oldestKey = _memoryLru.keys.first;
      final removed = _memoryLru.remove(oldestKey);
      if (removed != null) {
        _memoryUsedBytes -= removed.estimatedRgbaBytes;
      }
    }
  }

  Future<bool> _writeDiskCacheAtomic(File target, Uint8List bytes) async {
    File? tmp;
    try {
      if (_isSymlinkNoFollow(thumbsDir.path) ||
          _isSymlinkNoFollow(target.parent.path) ||
          _isSymlinkNoFollow(target.path)) {
        return false;
      }
      await target.parent.create(recursive: true);
      if (_isSymlinkNoFollow(target.parent.path)) {
        return false;
      }
      final seq = _tmpWriteSeq++;
      tmp = File(
        '${target.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.$seq.blink-tmp',
      );
      await tmp.writeAsBytes(bytes, flush: true);
      if (_isSymlinkNoFollow(target.path)) {
        try {
          tmp.deleteSync();
        } catch (_) {}
        return false;
      }
      if (_isRegularFileNoFollow(target.path)) {
        try {
          target.deleteSync();
        } catch (_) {}
      }
      await tmp.rename(target.path);
      return true;
    } catch (_) {
      if (tmp != null) {
        try {
          if (_isRegularFileNoFollow(tmp.path)) {
            tmp.deleteSync();
          }
        } catch (_) {}
      }
      // Cache persistence failure is strictly non-fatal (`INV-09`).
      return false;
    }
  }

  void _maybeScheduleDiskLruEviction(int writtenBytes) {
    if (_disposed) {
      return;
    }
    _writesSinceEviction++;
    _bytesWrittenSinceEviction += writtenBytes;
    final byteThreshold = math.min(
      4 * 1024 * 1024,
      math.max(1, diskMaxBytes ~/ 4),
    );
    if (_writesSinceEviction < _diskEvictionWriteStride &&
        _bytesWrittenSinceEviction < byteThreshold) {
      return;
    }
    if (_backgroundEviction != null) {
      return;
    }
    _writesSinceEviction = 0;
    _bytesWrittenSinceEviction = 0;
    _scheduledEvictionCount++;
    final thumbsPath = thumbsDir.path;
    final maxBytes = diskMaxBytes;
    late final Future<int> task;
    task = Isolate.run(() => _evictDiskCacheDirSync(thumbsPath, maxBytes))
        .catchError((_) => 0)
        .whenComplete(() {
          if (identical(_backgroundEviction, task)) {
            _backgroundEviction = null;
          }
        });
    _backgroundEviction = task;
    unawaited(task);
  }

  /// Waits for any in-flight throttled background disk eviction to complete.
  Future<void> flushDiskEviction() async {
    final pending = _backgroundEviction;
    if (pending != null) {
      await pending;
    }
  }

  /// Enforces [diskMaxBytes] LRU budget across `.blink/cache/thumbs/` on a
  /// background Isolate without blocking the UI thread.
  Future<int> enforceDiskLruBudget() async {
    await flushDiskEviction();
    _writesSinceEviction = 0;
    _bytesWrittenSinceEviction = 0;
    final thumbsPath = thumbsDir.path;
    final maxBytes = diskMaxBytes;
    return Isolate.run(() => _evictDiskCacheDirSync(thumbsPath, maxBytes));
  }

  /// Clears in-memory LRU cache (safe to call on vault switch or dispose).
  void clearMemory() {
    _memoryLru.clear();
    _memoryUsedBytes = 0;
  }

  void dispose() {
    _disposed = true;
    for (final job in _lifoQueue) {
      if (!job.completer.isCompleted) {
        job.completer.complete(const MediaThumbnailResult.failed('缓存已关闭'));
      }
    }
    _lifoQueue.clear();
    clearMemory();
  }

  static int _estimateRgbaBytes(Uint8List pngBytes) {
    final dims = _probePngDimensions(pngBytes);
    if (dims != null) {
      return math.max(4 * 1024, dims.$1 * dims.$2 * 4);
    }
    return math.max(16 * 1024, pngBytes.length * 4);
  }

  static (int, int)? _probePngDimensions(Uint8List bytes) {
    if (bytes.length >= 24 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      final bd = ByteData.sublistView(bytes);
      final w = bd.getUint32(16, Endian.big);
      final h = bd.getUint32(20, Endian.big);
      if (w > 0 && h > 0) {
        return (w, h);
      }
    }
    return null;
  }

  static Future<({Uint8List pngBytes, int width, int height})?>
  _defaultRasterThumbnailBuilder(File sourceFile, int maxDim) async {
    try {
      final len = sourceFile.lengthSync();
      if (len <= 0 || len > 64 * 1024 * 1024) {
        return null;
      }
      final rawBytes = await sourceFile.readAsBytes();
      final pngDims = _probePngDimensions(rawBytes);
      int? targetWidth;
      int? targetHeight;
      if (pngDims != null) {
        if (pngDims.$1 > maxDim || pngDims.$2 > maxDim) {
          if (pngDims.$1 >= pngDims.$2) {
            targetWidth = maxDim;
          } else {
            targetHeight = maxDim;
          }
        }
      } else {
        targetWidth = maxDim;
      }

      final codec = await ui.instantiateImageCodec(
        rawBytes,
        targetWidth: targetWidth,
        targetHeight: targetHeight,
      );
      try {
        final frame = await codec.getNextFrame();
        final image = frame.image;
        try {
          final byteData = await image.toByteData(
            format: ui.ImageByteFormat.png,
          );
          if (byteData == null) {
            return null;
          }
          return (
            pngBytes: byteData.buffer.asUint8List(),
            width: image.width,
            height: image.height,
          );
        } finally {
          image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  static String _fnv1a64Hex(String input) {
    var hash = 0xcbf29ce484222325;
    for (final unit in input.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash.toUnsigned(64).toRadixString(16).padLeft(16, '0');
  }
}

class _PendingThumbJob {
  const _PendingThumbJob({
    required this.record,
    required this.diskFile,
    required this.cancelToken,
    required this.completer,
  });

  final VaultFileRecord record;
  final File diskFile;
  final ThumbnailCancelToken? cancelToken;
  final Completer<MediaThumbnailResult> completer;
}

// =============================================================================
// 4. Media Mode Controller (Selection, Batch Move/Trash, Duration Cache)
// =============================================================================

/// Result of a batch media move or trash operation.
@immutable
class MediaBatchActionResult {
  const MediaBatchActionResult({
    required this.succeeded,
    required this.failed,
    this.rewrittenNotes = 0,
  });

  final int succeeded;
  final int failed;
  final int rewrittenNotes;
}

/// Coordinates Media Mode selection, batch move/trash, and read-only duration
/// caching on top of [FileWorkspaceController].
///
/// Unreferenced media is strictly filter/hint only and is NEVER auto-deleted.
class MediaModeController extends ChangeNotifier {
  MediaModeController({required this.fileWorkspace}) {
    fileWorkspace.addListener(_onFileWorkspaceChanged);
  }

  final FileWorkspaceController fileWorkspace;

  final Set<String> _selectedFileIds = <String>{};
  bool _selectionMode = false;
  bool _batchInProgress = false;
  final Map<String, Duration?> _durationCache = <String, Duration?>{};
  bool _disposed = false;

  void _onFileWorkspaceChanged() {
    if (_disposed || _batchInProgress || _selectedFileIds.isEmpty) {
      return;
    }
    pruneSelection(fileWorkspace.filteredMedia);
  }

  Set<String> get selectedFileIds => Set<String>.unmodifiable(_selectedFileIds);
  bool get isSelectionMode => _selectionMode || _selectedFileIds.isNotEmpty;
  int get selectedCount => _selectedFileIds.length;

  bool isSelected(String fileId) => _selectedFileIds.contains(fileId);

  void toggleSelectionMode() {
    if (isSelectionMode) {
      clearSelection();
    } else {
      _selectionMode = true;
      _safeNotify();
    }
  }

  void toggleSelect(String fileId) {
    if (_selectedFileIds.contains(fileId)) {
      _selectedFileIds.remove(fileId);
    } else {
      _selectedFileIds.add(fileId);
      _selectionMode = true;
    }
    _safeNotify();
  }

  void selectAll(Iterable<VaultFileRecord> items) {
    _selectionMode = true;
    _selectedFileIds
      ..clear()
      ..addAll(items.map((e) => e.fileId));
    _safeNotify();
  }

  void clearSelection() {
    if (!_selectionMode && _selectedFileIds.isEmpty) {
      return;
    }
    _selectionMode = false;
    _selectedFileIds.clear();
    _safeNotify();
  }

  /// Drops stale selected IDs when the underlying file list changes.
  void pruneSelection(Iterable<VaultFileRecord> visibleItems) {
    if (_selectedFileIds.isEmpty) {
      return;
    }
    final valid = visibleItems.map((e) => e.fileId).toSet();
    final before = _selectedFileIds.length;
    _selectedFileIds.removeWhere((id) => !valid.contains(id));
    if (_selectedFileIds.length != before) {
      _safeNotify();
    }
  }

  /// Reads (and caches) video/audio duration strictly read-only (`INV-01`).
  Duration? durationFor(VaultFileRecord record, File? diskFile) {
    if (record.kind != VaultFileKind.video &&
        record.kind != VaultFileKind.audio) {
      return null;
    }
    final cacheKey = '${record.fileId}|${record.mtimeMs}|${record.byteSize}';
    if (_durationCache.containsKey(cacheKey)) {
      return _durationCache[cacheKey];
    }
    if (diskFile == null || !_isRegularFileNoFollow(diskFile.path)) {
      return null;
    }
    final probed = probeMediaDurationSync(diskFile);
    _durationCache[cacheKey] = probed;
    return probed;
  }

  /// Records a known duration discovered by an active [BlinkMediaController].
  void recordDuration(VaultFileRecord record, Duration duration) {
    if (duration <= Duration.zero) {
      return;
    }
    final cacheKey = '${record.fileId}|${record.mtimeMs}|${record.byteSize}';
    if (_durationCache[cacheKey] == duration) {
      return;
    }
    _durationCache[cacheKey] = duration;
    _safeNotify();
  }

  /// Moves all selected media items into [targetFolderOsRelPath] (`''` = vault root).
  Future<MediaBatchActionResult> moveSelectedToFolder(
    String targetFolderOsRelPath, {
    bool updateLinks = true,
  }) async {
    pruneSelection(fileWorkspace.filteredMedia);
    final ids = _selectedFileIds.toList(growable: false);
    if (ids.isEmpty) {
      return const MediaBatchActionResult(succeeded: 0, failed: 0);
    }
    final activeVault = fileWorkspace.vault;
    if (activeVault == null || !activeVault.isOpen) {
      return MediaBatchActionResult(succeeded: 0, failed: ids.length);
    }

    final cleanFolder = targetFolderOsRelPath
        .replaceAll(r'\', '/')
        .split('/')
        .where((s) => s.isNotEmpty)
        .join('/');

    var succeeded = 0;
    var failed = 0;
    var rewritten = 0;

    _batchInProgress = true;
    try {
      for (final fileId in ids) {
        final rec = activeVault.repository.getFile(fileId);
        if (rec == null || rec.isDeleted) {
          failed++;
          continue;
        }
        final baseName = pathBasename(rec.osRelPath);
        final destRel = cleanFolder.isEmpty
            ? baseName
            : '$cleanFolder/$baseName';
        if (destRel == rec.osRelPath) {
          succeeded++;
          continue;
        }
        final plan = await fileWorkspace.planMove(
          fromOsRelPath: rec.osRelPath,
          toOsRelPath: destRel,
        );
        if (plan == null) {
          failed++;
          continue;
        }
        final handle = await fileWorkspace.executeMove(
          plan,
          updateLinks: updateLinks,
        );
        if (handle != null) {
          succeeded++;
          rewritten += handle.rewrittenFiles.length;
        } else {
          failed++;
        }
      }
    } finally {
      _batchInProgress = false;
    }

    clearSelection();
    if (succeeded > 0) {
      final folderLabel = cleanFolder.isEmpty ? '根目录' : cleanFolder;
      fileWorkspace.showToast(
        '已移动 $succeeded 项媒体至 $folderLabel'
        '${failed > 0 ? '（$failed 项失败）' : ''}',
      );
    }
    return MediaBatchActionResult(
      succeeded: succeeded,
      failed: failed,
      rewrittenNotes: rewritten,
    );
  }

  /// Moves all selected media items into `.blink/trash/` (never hard deletes).
  Future<MediaBatchActionResult> trashSelected() async {
    pruneSelection(fileWorkspace.filteredMedia);
    final ids = _selectedFileIds.toList(growable: false);
    if (ids.isEmpty) {
      return const MediaBatchActionResult(succeeded: 0, failed: 0);
    }
    final activeVault = fileWorkspace.vault;
    if (activeVault == null || !activeVault.isOpen) {
      return MediaBatchActionResult(succeeded: 0, failed: ids.length);
    }

    var succeeded = 0;
    var failed = 0;
    _batchInProgress = true;
    try {
      for (final fileId in ids) {
        final rec = activeVault.repository.getFile(fileId);
        if (rec == null || rec.isDeleted) {
          failed++;
          continue;
        }
        final trashed = await fileWorkspace.moveToTrash(rec.osRelPath);
        if (trashed != null) {
          succeeded++;
        } else {
          failed++;
        }
      }
    } finally {
      _batchInProgress = false;
    }

    clearSelection();
    if (succeeded > 0) {
      fileWorkspace.showToast(
        '已将 $succeeded 项媒体移入回收站${failed > 0 ? '（$failed 项失败）' : ''}',
      );
    }
    return MediaBatchActionResult(succeeded: succeeded, failed: failed);
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    fileWorkspace.removeListener(_onFileWorkspaceChanged);
    super.dispose();
  }
}

// =============================================================================
// 5. BlinkMediaController Abstraction (`DEC-038` Plan D1 + Quiet Test Stub)
// =============================================================================

/// Supported playback speed presets (`0.5x` – `2.0x`).
const List<double> kBlinkPlaybackSpeeds = <double>[
  0.5,
  0.75,
  1.0,
  1.25,
  1.5,
  2.0,
];

/// Lifecycle state of [BlinkMediaController].
enum BlinkMediaStatus {
  idle,
  loading,
  ready,
  playing,
  paused,
  completed,
  error,
  unsupported,
}

/// Immutable playback snapshot emitted by [BlinkMediaController].
@immutable
class BlinkMediaState {
  const BlinkMediaState({
    this.status = BlinkMediaStatus.idle,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.buffered = Duration.zero,
    this.volume = 1.0,
    this.isMuted = false,
    this.playbackSpeed = 1.0,
    this.aspectRatio = 16 / 9,
    this.videoSize,
    this.errorMessage,
    this.sourcePath,
  });

  final BlinkMediaStatus status;
  final Duration position;
  final Duration duration;
  final Duration buffered;
  final double volume;
  final bool isMuted;
  final double playbackSpeed;
  final double aspectRatio;
  final Size? videoSize;
  final String? errorMessage;
  final String? sourcePath;

  bool get isPlaying => status == BlinkMediaStatus.playing;
  bool get isPlayable =>
      status == BlinkMediaStatus.ready ||
      status == BlinkMediaStatus.playing ||
      status == BlinkMediaStatus.paused ||
      status == BlinkMediaStatus.completed;
  bool get hasFailure =>
      status == BlinkMediaStatus.error ||
      status == BlinkMediaStatus.unsupported;

  BlinkMediaState copyWith({
    BlinkMediaStatus? status,
    Duration? position,
    Duration? duration,
    Duration? buffered,
    double? volume,
    bool? isMuted,
    double? playbackSpeed,
    double? aspectRatio,
    Size? videoSize,
    String? errorMessage,
    bool clearError = false,
    String? sourcePath,
  }) => BlinkMediaState(
    status: status ?? this.status,
    position: position ?? this.position,
    duration: duration ?? this.duration,
    buffered: buffered ?? this.buffered,
    volume: volume ?? this.volume,
    isMuted: isMuted ?? this.isMuted,
    playbackSpeed: playbackSpeed ?? this.playbackSpeed,
    aspectRatio: aspectRatio ?? this.aspectRatio,
    videoSize: videoSize ?? this.videoSize,
    errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    sourcePath: sourcePath ?? this.sourcePath,
  );
}

/// Strictly read-only (`INV-01`) media playback abstraction (`DEC-038` Plan D1).
///
/// Backed by `video_player` + `video_player_win` on Windows/Android/macOS/iOS,
/// honest unsupported fallback on Linux (`INV-11`), and silent injectable stubs
/// in quiet/test runs (never opening real audio hardware in automated tests).
abstract class BlinkMediaController extends ChangeNotifier {
  BlinkMediaState get state;
  bool get isVideo;

  Future<void> openFile(File file, {Duration? initialPosition});
  Future<void> play();
  Future<void> pause();
  Future<void> togglePlayPause() => state.isPlaying ? pause() : play();
  Future<void> seekTo(Duration position);
  Future<void> setVolume(double volume);
  Future<void> toggleMute();
  Future<void> setPlaybackSpeed(double speed);
  Widget buildVideoSurface(BuildContext context);
}

/// Factory signature creating a [BlinkMediaController] for a video or audio tab.
typedef BlinkMediaControllerFactory = BlinkMediaController Function({
  required bool isVideo,
});

/// Inherited provider letting tests inject a quiet/mock [BlinkMediaControllerFactory]
/// without touching `blink_workspace_shell.dart` or opening OS audio devices.
class BlinkMediaControllerProvider extends InheritedWidget {
  const BlinkMediaControllerProvider({
    required this.factory,
    required super.child,
    super.key,
  });

  final BlinkMediaControllerFactory factory;

  static BlinkMediaControllerFactory? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<BlinkMediaControllerProvider>()
      ?.factory;

  @override
  bool updateShouldNotify(BlinkMediaControllerProvider oldWidget) =>
      factory != oldWidget.factory;
}

/// Detects quiet/headless automated test runs so platform media plugins are
/// never invoked against real OS audio/video devices.
bool isQuietMediaEnvironment() {
  if (Platform.environment['BLINK_QUIET'] == '1') {
    return true;
  }
  final bindingName = WidgetsBinding.instance.runtimeType.toString();
  if (bindingName.contains('Test')) {
    return true;
  }
  return false;
}

/// Default platform [BlinkMediaController] factory (`DEC-038` Plan D1).
BlinkMediaController createPlatformBlinkMediaController({
  required bool isVideo,
  bool? forceLinuxUnsupported,
}) {
  if (forceLinuxUnsupported ?? Platform.isLinux) {
    return UnsupportedBlinkMediaController(
      isVideo: isVideo,
      reason: 'Linux 平台暂未内置音视频播放组件，请使用系统默认程序打开查看或播放。',
    );
  }
  if (isQuietMediaEnvironment()) {
    return QuietStubBlinkMediaController(isVideo: isVideo);
  }
  return VideoPlayerBlinkMediaController(isVideo: isVideo);
}

/// Production [BlinkMediaController] wrapping `video_player` / `video_player_win`.
class VideoPlayerBlinkMediaController extends BlinkMediaController {
  VideoPlayerBlinkMediaController({required this.isVideo});

  @override
  final bool isVideo;

  VideoPlayerController? _controller;
  BlinkMediaState _state = const BlinkMediaState();
  double _volumeBeforeMute = 1.0;
  bool _disposed = false;

  @override
  BlinkMediaState get state => _state;

  @override
  Future<void> openFile(File file, {Duration? initialPosition}) async {
    await _disposeInner();
    _emit(
      BlinkMediaState(status: BlinkMediaStatus.loading, sourcePath: file.path),
    );

    if (_isSymlinkNoFollow(file.path)) {
      _emit(
        BlinkMediaState(
          status: BlinkMediaStatus.error,
          sourcePath: file.path,
          errorMessage: '出于安全限制，内置播放器不跟随符号链接文件。',
        ),
      );
      return;
    }
    if (!_isRegularFileNoFollow(file.path)) {
      _emit(
        BlinkMediaState(
          status: BlinkMediaStatus.error,
          sourcePath: file.path,
          errorMessage: '磁盘上找不到该媒体文件，可能已被移动或删除。',
        ),
      );
      return;
    }
    try {
      if (file.lengthSync() <= 0) {
        _emit(
          BlinkMediaState(
            status: BlinkMediaStatus.error,
            sourcePath: file.path,
            errorMessage: '媒体文件为空（0 字节），无法解码播放。',
          ),
        );
        return;
      }
    } on FileSystemException catch (error) {
      _emit(
        BlinkMediaState(
          status: BlinkMediaStatus.error,
          sourcePath: file.path,
          errorMessage: '无法读取媒体文件：${error.message}',
        ),
      );
      return;
    }

    final vp = VideoPlayerController.file(file);
    _controller = vp;
    try {
      await vp.initialize();
      if (_disposed || !identical(_controller, vp)) {
        try {
          await vp.dispose();
        } catch (_) {}
        return;
      }
      vp.addListener(_onValueChanged);
      if (initialPosition != null && initialPosition > Duration.zero) {
        final dur = vp.value.duration;
        final target = dur > Duration.zero && initialPosition > dur
            ? dur
            : initialPosition;
        await vp.seekTo(target);
        if (_disposed || !identical(_controller, vp)) {
          return;
        }
      }
      _syncFromController(vp);
    } catch (error) {
      if (_disposed || !identical(_controller, vp)) {
        try {
          await vp.dispose();
        } catch (_) {}
        return;
      }
      await _disposeInner();
      _emit(
        BlinkMediaState(
          status: BlinkMediaStatus.error,
          sourcePath: file.path,
          errorMessage: '内置播放器无法解码该文件（可能缺少系统解码器或文件已损坏）：$error',
        ),
      );
    }
  }

  void _onValueChanged() {
    final vp = _controller;
    if (vp == null || _disposed) {
      return;
    }
    _syncFromController(vp);
  }

  void _syncFromController(VideoPlayerController vp) {
    final v = vp.value;
    if (v.hasError) {
      _emit(
        _state.copyWith(
          status: BlinkMediaStatus.error,
          errorMessage: '播放出错：${v.errorDescription ?? "文件已损坏或当前系统缺少对应解码器"}',
        ),
      );
      return;
    }
    final dur = v.duration;
    final pos = v.position;
    final bufferedEnd = v.buffered.isEmpty
        ? Duration.zero
        : v.buffered.last.end;
    final BlinkMediaStatus nextStatus;
    if (!v.isInitialized) {
      nextStatus = BlinkMediaStatus.loading;
    } else if (v.isPlaying) {
      nextStatus = BlinkMediaStatus.playing;
    } else if (dur > Duration.zero && pos >= dur) {
      nextStatus = BlinkMediaStatus.completed;
    } else if (_state.status == BlinkMediaStatus.playing) {
      nextStatus = BlinkMediaStatus.paused;
    } else {
      nextStatus = BlinkMediaStatus.ready;
    }
    final ar = v.aspectRatio > 0 ? v.aspectRatio : (16 / 9);
    _emit(
      _state.copyWith(
        status: nextStatus,
        position: pos,
        duration: dur,
        buffered: bufferedEnd,
        volume: v.volume.clamp(0.0, 1.0),
        isMuted: v.volume <= 0.001,
        playbackSpeed: v.playbackSpeed.clamp(0.5, 2.0),
        aspectRatio: ar,
        videoSize: v.size == Size.zero ? null : v.size,
        clearError: true,
      ),
    );
  }

  @override
  Future<void> play() async {
    final vp = _controller;
    if (vp == null || !_state.isPlayable) {
      return;
    }
    if (_state.status == BlinkMediaStatus.completed) {
      await vp.seekTo(Duration.zero);
    }
    await vp.play();
  }

  @override
  Future<void> pause() async {
    final vp = _controller;
    if (vp == null || !_state.isPlayable) {
      return;
    }
    await vp.pause();
  }

  @override
  Future<void> seekTo(Duration position) async {
    final vp = _controller;
    if (vp == null || !_state.isPlayable) {
      return;
    }
    final clamped = _clampDuration(position, _state.duration);
    await vp.seekTo(clamped);
  }

  @override
  Future<void> setVolume(double volume) async {
    final vp = _controller;
    final clamped = volume.clamp(0.0, 1.0);
    if (clamped > 0.01) {
      _volumeBeforeMute = clamped;
    }
    if (vp != null && _state.isPlayable) {
      await vp.setVolume(clamped);
    }
    _emit(_state.copyWith(volume: clamped, isMuted: clamped <= 0.001));
  }

  @override
  Future<void> toggleMute() async {
    if (_state.isMuted) {
      await setVolume(_volumeBeforeMute > 0.01 ? _volumeBeforeMute : 1.0);
    } else {
      _volumeBeforeMute = _state.volume > 0.01 ? _state.volume : 1.0;
      await setVolume(0.0);
    }
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    final vp = _controller;
    final clamped = speed.clamp(0.5, 2.0);
    if (vp != null && _state.isPlayable) {
      await vp.setPlaybackSpeed(clamped);
    }
    _emit(_state.copyWith(playbackSpeed: clamped));
  }

  @override
  Widget buildVideoSurface(BuildContext context) {
    final vp = _controller;
    if (vp == null || !vp.value.isInitialized) {
      return const SizedBox.shrink();
    }
    return AspectRatio(
      aspectRatio: _state.aspectRatio > 0 ? _state.aspectRatio : (16 / 9),
      child: VideoPlayer(vp),
    );
  }

  Future<void> _disposeInner() async {
    final vp = _controller;
    _controller = null;
    if (vp != null) {
      vp.removeListener(_onValueChanged);
      try {
        await vp.dispose();
      } catch (_) {}
    }
  }

  void _emit(BlinkMediaState next) {
    if (_disposed) {
      return;
    }
    _state = next;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_disposeInner());
    super.dispose();
  }
}

/// Honest unsupported fallback controller (e.g. Linux without GStreamer/libmpv,
/// strictly complying with `DEC-007`, `DEC-038`, and `INV-11`).
class UnsupportedBlinkMediaController extends BlinkMediaController {
  UnsupportedBlinkMediaController({
    required this.isVideo,
    required this.reason,
  });

  @override
  final bool isVideo;
  final String reason;

  BlinkMediaState _state = const BlinkMediaState();
  bool _disposed = false;

  @override
  BlinkMediaState get state => _state;

  @override
  Future<void> openFile(File file, {Duration? initialPosition}) async {
    if (_disposed) {
      return;
    }
    _state = BlinkMediaState(
      status: BlinkMediaStatus.unsupported,
      sourcePath: file.path,
      errorMessage: reason,
    );
    notifyListeners();
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> seekTo(Duration position) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> toggleMute() async {}

  @override
  Future<void> setPlaybackSpeed(double speed) async {}

  @override
  Widget buildVideoSurface(BuildContext context) => const SizedBox.shrink();

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Silent in-memory controller used in quiet mode (`BLINK_QUIET=1`) and
/// automated Flutter widget tests — never opens OS audio/video devices.
class QuietStubBlinkMediaController extends BlinkMediaController {
  QuietStubBlinkMediaController({
    required this.isVideo,
    this.fallbackDuration = const Duration(minutes: 2, seconds: 5),
    this.simulatedVideoSize = const Size(1280, 720),
    this.simulatedError,
    this.simulatedUnsupportedReason,
  });

  @override
  final bool isVideo;
  final Duration fallbackDuration;
  final Size simulatedVideoSize;
  final String? simulatedError;
  final String? simulatedUnsupportedReason;

  BlinkMediaState _state = const BlinkMediaState();
  double _volumeBeforeMute = 1.0;
  bool _disposed = false;

  /// Records every [seekTo] target for test assertions.
  final List<Duration> recordedSeeks = <Duration>[];

  @override
  BlinkMediaState get state => _state;

  @override
  Future<void> openFile(File file, {Duration? initialPosition}) async {
    if (_disposed) {
      return;
    }
    if (simulatedUnsupportedReason != null) {
      _emit(
        BlinkMediaState(
          status: BlinkMediaStatus.unsupported,
          sourcePath: file.path,
          errorMessage: simulatedUnsupportedReason,
        ),
      );
      return;
    }
    if (simulatedError != null) {
      _emit(
        BlinkMediaState(
          status: BlinkMediaStatus.error,
          sourcePath: file.path,
          errorMessage: simulatedError,
        ),
      );
      return;
    }
    if (!file.existsSync()) {
      _emit(
        BlinkMediaState(
          status: BlinkMediaStatus.error,
          sourcePath: file.path,
          errorMessage: '磁盘上找不到该媒体文件，可能已被移动或删除。',
        ),
      );
      return;
    }
    final length = file.lengthSync();
    if (length <= 0) {
      _emit(
        BlinkMediaState(
          status: BlinkMediaStatus.error,
          sourcePath: file.path,
          errorMessage: '媒体文件为空（0 字节），无法解码播放。',
        ),
      );
      return;
    }

    final probed = probeMediaDurationSync(file);
    final duration = probed ?? fallbackDuration;
    final startPos = initialPosition == null
        ? Duration.zero
        : _clampDuration(initialPosition, duration);
    if (initialPosition != null) {
      recordedSeeks.add(startPos);
    }

    _emit(
      BlinkMediaState(
        status: BlinkMediaStatus.ready,
        position: startPos,
        duration: duration,
        buffered: duration,
        volume: 1.0,
        isMuted: false,
        playbackSpeed: 1.0,
        aspectRatio: simulatedVideoSize.width / simulatedVideoSize.height,
        videoSize: isVideo ? simulatedVideoSize : null,
        sourcePath: file.path,
      ),
    );
  }

  @override
  Future<void> play() async {
    if (!_state.isPlayable) {
      return;
    }
    final pos = _state.status == BlinkMediaStatus.completed
        ? Duration.zero
        : _state.position;
    _emit(_state.copyWith(status: BlinkMediaStatus.playing, position: pos));
  }

  @override
  Future<void> pause() async {
    if (!_state.isPlayable) {
      return;
    }
    _emit(_state.copyWith(status: BlinkMediaStatus.paused));
  }

  @override
  Future<void> seekTo(Duration position) async {
    if (!_state.isPlayable) {
      return;
    }
    final clamped = _clampDuration(position, _state.duration);
    recordedSeeks.add(clamped);
    final nextStatus =
        _state.duration > Duration.zero && clamped >= _state.duration
        ? BlinkMediaStatus.completed
        : _state.status;
    _emit(_state.copyWith(position: clamped, status: nextStatus));
  }

  @override
  Future<void> setVolume(double volume) async {
    final clamped = volume.clamp(0.0, 1.0);
    if (clamped > 0.01) {
      _volumeBeforeMute = clamped;
    }
    _emit(_state.copyWith(volume: clamped, isMuted: clamped <= 0.001));
  }

  @override
  Future<void> toggleMute() async {
    if (_state.isMuted) {
      await setVolume(_volumeBeforeMute > 0.01 ? _volumeBeforeMute : 1.0);
    } else {
      _volumeBeforeMute = _state.volume > 0.01 ? _state.volume : 1.0;
      await setVolume(0.0);
    }
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    final clamped = speed.clamp(0.5, 2.0);
    _emit(_state.copyWith(playbackSpeed: clamped));
  }

  /// Helper for tests to simulate playback reaching end of stream.
  void simulateComplete() {
    if (_state.isPlayable) {
      _emit(
        _state.copyWith(
          status: BlinkMediaStatus.completed,
          position: _state.duration,
        ),
      );
    }
  }

  @override
  Widget buildVideoSurface(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return AspectRatio(
      aspectRatio: _state.aspectRatio,
      child: Container(
        key: const Key('video_player_quiet_surface'),
        color: tokens.sidebar,
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              _state.isPlaying
                  ? Icons.play_circle_filled_rounded
                  : Icons.movie_outlined,
              size: 48,
              color: tokens.accentPrimary,
            ),
            const SizedBox(height: 8),
            Text(
              _state.isPlaying ? '正在播放' : '已就绪',
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _emit(BlinkMediaState next) {
    if (_disposed) {
      return;
    }
    _state = next;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

Duration _clampDuration(Duration value, Duration maxDuration) {
  if (value < Duration.zero) {
    return Duration.zero;
  }
  if (maxDuration > Duration.zero && value > maxDuration) {
    return maxDuration;
  }
  return value;
}
