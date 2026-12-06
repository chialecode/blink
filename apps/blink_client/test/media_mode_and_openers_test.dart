import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/media_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/media_mode_page.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/ui/default_file_openers.dart';

import 'test_helpers.dart';

/// Valid 1x1 red PNG image bytes (68 bytes).
final Uint8List _validPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

/// Builds a minimal valid ISO BMFF (`.mp4`) header (`ftyp` + `moov`/`mvhd`)
/// with an exact deterministic [durationSeconds] for read-only probe tests.
Uint8List _buildSyntheticMp4Bytes({required int durationSeconds}) {
  final out = BytesBuilder();
  // ftyp box (20 bytes): size=20, 'ftyp', 'isom', minor=0, compat='isom'
  final ftyp = ByteData(20)
    ..setUint32(0, 20, Endian.big)
    ..setUint32(4, 0x66747970, Endian.big) // ftyp
    ..setUint32(8, 0x69736F6D, Endian.big) // isom
    ..setUint32(12, 0, Endian.big)
    ..setUint32(16, 0x69736F6D, Endian.big);
  out.add(ftyp.buffer.asUint8List());

  // mvhd v0 box (108 bytes total: 8 hdr + 100 payload; timescale=1000, duration=ms)
  final mvhd = ByteData(108)
    ..setUint32(0, 108, Endian.big)
    ..setUint32(4, 0x6D766864, Endian.big) // mvhd
    ..setUint8(8, 0) // version 0
    ..setUint32(8 + 12, 1000, Endian.big) // timescale = 1000 Hz
    ..setUint32(8 + 16, durationSeconds * 1000, Endian.big);

  // moov container box (8 + 108 = 116 bytes)
  final moovHdr = ByteData(8)
    ..setUint32(0, 116, Endian.big)
    ..setUint32(4, 0x6D6F6F76, Endian.big); // moov
  out.add(moovHdr.buffer.asUint8List());
  out.add(mvhd.buffer.asUint8List());
  return out.toBytes();
}

/// Builds a minimal valid RIFF WAVE (`.wav`) file with exact [durationSeconds].
Uint8List _buildSyntheticWavBytes({required int durationSeconds}) {
  const sampleRate = 8000;
  const channels = 1;
  const bitsPerSample = 8;
  const byteRate = sampleRate * channels * (bitsPerSample ~/ 8);
  final dataBytes = byteRate * durationSeconds;
  final totalSize = 36 + dataBytes;

  final header = ByteData(44)
    ..setUint32(0, 0x52494646, Endian.big) // RIFF
    ..setUint32(4, totalSize, Endian.little)
    ..setUint32(8, 0x57415645, Endian.big) // WAVE
    ..setUint32(12, 0x666D7420, Endian.big) // fmt
    ..setUint32(16, 16, Endian.little) // PCM chunk size
    ..setUint16(20, 1, Endian.little) // audio format = PCM
    ..setUint16(22, channels, Endian.little)
    ..setUint32(24, sampleRate, Endian.little)
    ..setUint32(28, byteRate, Endian.little)
    ..setUint16(32, 1, Endian.little) // block align
    ..setUint16(34, bitsPerSample, Endian.little)
    ..setUint32(36, 0x64617461, Endian.big) // data
    ..setUint32(40, dataBytes, Endian.little);

  // Keep payload tiny in tests while recording header duration cleanly.
  final bb = BytesBuilder()
    ..add(header.buffer.asUint8List())
    ..add(Uint8List(16));
  return bb.toBytes();
}

class _NoopWindowAdapter implements DesktopWindowAdapter {
  @override
  Future<WindowGeometrySnapshot?> captureGeometry() async => null;

  @override
  Future<void> configure({
    required String title,
    required double minWidth,
    required double minHeight,
    required VoidCallback onCloseRequested,
  }) async {}

  @override
  Future<void> destroy() async {}

  @override
  Future<void> hideToTray() async {}

  @override
  Future<bool> isVisible() async => true;

  @override
  Future<void> minimizeToTaskbar() async {}

  @override
  Future<void> showAndFocus() async {}
}

class _NoopTrayAdapter implements DesktopTrayAdapter {
  @override
  Future<void> destroy() async {}

  @override
  Future<bool> init({
    required String iconAssetPath,
    required String tooltip,
    required VoidCallback onOpen,
    required VoidCallback onQuit,
  }) async => true;

  @override
  Future<void> recreate() async {}
}

class _FixedFilePicker implements BlinkFilePicker {
  _FixedFilePicker(this.fileToReturn);

  String? fileToReturn;

  @override
  Future<String?> pickDirectory({
    String? title,
    String? initialDirectory,
  }) async => null;

  @override
  Future<String?> pickFileToOpen({
    String? title,
    String? initialDirectory,
  }) async => fileToReturn;

  @override
  Future<String?> pickFileToSave({
    String? title,
    String? suggestedFileName,
  }) async => null;
}

class _MediaFixture {
  _MediaFixture({
    required this.tempRoot,
    required this.lifecycle,
    required this.shellLauncher,
    required this.filePicker,
    required this.workspace,
  });

  final Directory tempRoot;
  final DesktopLifecycleController lifecycle;
  final RecordingOsShellLauncher shellLauncher;
  final _FixedFilePicker filePicker;
  final BlinkWorkspaceController workspace;

  FileVault get fileVault => workspace.fileVault!;

  static Future<_MediaFixture> create({
    BlinkNavDestination initialDestination = BlinkNavDestination.files,
    BlinkMediaControllerFactory? mediaControllerFactory,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_media_74_');
    final dataRoot = Directory('${tempRoot.path}${Platform.pathSeparator}data')
      ..createSync(recursive: true);
    final paths = BlinkPaths(dataRoot: dataRoot);
    final lifecycle = DesktopLifecycleController(
      buildInfo: BlinkBuildInfo.normalized(channel: 'blink-dev'),
      paths: paths,
      settingsStore: DesktopSettingsStore(file: paths.desktopSettingsFile),
      windowAdapter: _NoopWindowAdapter(),
      trayAdapter: _NoopTrayAdapter(),
    );
    await lifecycle.initializeStartup(
      const LaunchOptions(mode: LaunchMode.normal, quiet: true),
    );
    final shellLauncher = RecordingOsShellLauncher();
    final filePicker = _FixedFilePicker(null);
    late BlinkWorkspaceController workspace;
    final registry = mediaControllerFactory == null
        ? null
        : createDefaultFileOpenerRegistry(
            workspaceProvider: () => workspace,
            mediaControllerFactory: mediaControllerFactory,
          );
    workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: filePicker,
      shellLauncher: shellLauncher,
      openerRegistry: registry,
      enableMirrorExporter: false,
      isMobilePlatformOverride: false,
    );
    await workspace.initialize();
    workspace.setDestination(initialDestination);

    return _MediaFixture(
      tempRoot: tempRoot,
      lifecycle: lifecycle,
      shellLauncher: shellLauncher,
      filePicker: filePicker,
      workspace: workspace,
    );
  }

  Future<void> dispose() async {
    await workspace.flushAndCloseForShutdown();
    workspace.dispose();
    if (tempRoot.existsSync()) {
      try {
        tempRoot.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

void main() {
  group('M5 #74 Media Controller, Thumbnail LRU Cache & Container Probes', () {
    test('parseBlinkTimestamp and formatBlinkTimestampTag handle @t[mm:ss] and h:mm:ss', () {
      expect(
        parseBlinkTimestamp('@t[01:30]'),
        const Duration(minutes: 1, seconds: 30),
      );
      expect(
        parseBlinkTimestamp('@t[1:02:03]'),
        const Duration(hours: 1, minutes: 2, seconds: 3),
      );
      expect(parseBlinkTimestamp('00:45'), const Duration(seconds: 45));
      expect(parseBlinkTimestamp('@t[bad]'), isNull);
      expect(parseBlinkTimestamp('12:99'), isNull);
      expect(
        formatBlinkTimestampTag(const Duration(minutes: 2, seconds: 5)),
        '@t[02:05]',
      );
    });

    test('probeMediaDurationSync reads MP4 mvhd and WAV headers strictly read-only (INV-01)', () {
      final dir = Directory.systemTemp.createTempSync('blink_probe_74_');
      addTearDown(() => dir.deleteSync(recursive: true));

      final mp4Bytes = _buildSyntheticMp4Bytes(durationSeconds: 95);
      final mp4File = File('${dir.path}${Platform.pathSeparator}demo.mp4')
        ..writeAsBytesSync(mp4Bytes);
      expect(probeMediaDurationSync(mp4File), const Duration(seconds: 95));
      expect(mp4File.readAsBytesSync(), equals(mp4Bytes));

      final wavBytes = _buildSyntheticWavBytes(durationSeconds: 12);
      final wavFile = File('${dir.path}${Platform.pathSeparator}voice.wav')
        ..writeAsBytesSync(wavBytes);
      expect(probeMediaDurationSync(wavFile), const Duration(seconds: 12));
      expect(wavFile.readAsBytesSync(), equals(wavBytes));
    });

    test('buildMediaGridRows produces single flat monthly headers + visual rows + audio rows', () {
      VaultFileRecord makeMedia(
        String id,
        VaultFileKind kind,
        String created,
      ) => VaultFileRecord(
        fileId: id,
        relPath: '媒体/$id',
        canonicalKey: '媒体/$id'.toLowerCase(),
        localRelPath: '媒体/$id',
        localCanonicalKey: '媒体/$id'.toLowerCase(),
        osRelPath: '媒体/$id',
        kind: kind,
        ext: kind == VaultFileKind.image
            ? 'png'
            : kind == VaultFileKind.video
            ? 'mp4'
            : 'mp3',
        byteSize: 2048,
        mtimeMs: 1000,
        createdAt: created,
        firstSeenAtUtc: DateTime.utc(2026, 12, 1),
      );

      final items = <VaultFileRecord>[
        makeMedia('i1.png', VaultFileKind.image, '2026-12-05T10:00:00+08:00'),
        makeMedia('i2.png', VaultFileKind.image, '2026-12-04T10:00:00+08:00'),
        makeMedia('v1.mp4', VaultFileKind.video, '2026-12-03T10:00:00+08:00'),
        makeMedia('a1.mp3', VaultFileKind.audio, '2026-12-02T10:00:00+08:00'),
        makeMedia('old.png', VaultFileKind.image, '2026-11-15T10:00:00+08:00'),
      ];

      final rows = buildMediaGridRows(items, columns: 2);
      expect(rows, hasLength(6));
      expect(rows[0], isA<MediaMonthHeaderRow>());
      expect((rows[0] as MediaMonthHeaderRow).label, '2026年12月');
      expect(rows[0].extent, 40.0);

      expect(rows[1], isA<MediaVisualGridRow>());
      expect((rows[1] as MediaVisualGridRow).items, hasLength(2));
      expect(rows[1].extent, 172.0);

      expect(rows[2], isA<MediaVisualGridRow>());
      expect((rows[2] as MediaVisualGridRow).items, hasLength(1));

      expect(rows[3], isA<MediaAudioListRow>());
      expect((rows[3] as MediaAudioListRow).item.fileId, 'a1.mp3');
      expect(rows[3].extent, 64.0);

      expect(rows[4], isA<MediaMonthHeaderRow>());
      expect((rows[4] as MediaMonthHeaderRow).label, '2026年11月');

      expect(rows[5], isA<MediaVisualGridRow>());
      expect((rows[5] as MediaVisualGridRow).items.single.fileId, 'old.png');
    });

    test('MediaThumbnailCache enforces .blink/cache/thumbs disk LRU, memory LRU, LIFO order, cancellation & concurrency <= 4', () async {
      final dir = Directory.systemTemp.createTempSync('blink_thumb_lru_74_');
      addTearDown(() => dir.deleteSync(recursive: true));

      final cacheRoot = Directory('${dir.path}${Platform.pathSeparator}cache');
      final gates = <String, Completer<void>>{};
      final startedOrder = <String>[];

      final cache = MediaThumbnailCache(
        cacheRootDir: cacheRoot,
        diskMaxBytes: 250,
        memoryMaxBytes: 24 * 1024,
        memoryMaxItems: 3,
        maxConcurrent: 4,
        rasterBuilder: (File file, int maxDim) async {
          final name = file.uri.pathSegments.last;
          startedOrder.add(name);
          final gate = gates[name];
          if (gate != null) {
            await gate.future;
          }
          return (
            pngBytes: Uint8List.fromList(
              List<int>.filled(100, name.codeUnitAt(0)),
            ),
            width: 32,
            height: 32,
          );
        },
      );
      addTearDown(cache.dispose);

      VaultFileRecord makeRec(String name, String sha) => VaultFileRecord(
        fileId: 'id_$name',
        relPath: name,
        canonicalKey: name,
        localRelPath: name,
        localCanonicalKey: name,
        osRelPath: name,
        kind: VaultFileKind.image,
        ext: 'png',
        byteSize: 100,
        mtimeMs: 1000,
        contentSha256: sha,
        createdAt: '2026-12-05T10:00:00Z',
        firstSeenAtUtc: DateTime.utc(2026, 12, 5),
      );

      // Enqueue 7 concurrent jobs; first 4 occupy slots, jobs 5..7 wait in LIFO stack.
      final files = <File>[];
      final recs = <VaultFileRecord>[];
      final futures = <Future<MediaThumbnailResult>>[];
      final tokens = <ThumbnailCancelToken>[];
      for (var i = 0; i < 7; i++) {
        final name = 'img_$i.png';
        final f = File('${dir.path}${Platform.pathSeparator}$name')
          ..writeAsBytesSync(_validPngBytes);
        files.add(f);
        recs.add(
          makeRec(name, '${i.toRadixString(16).padLeft(2, '0')}${'a' * 62}'),
        );
        gates[name] = Completer<void>();
        tokens.add(ThumbnailCancelToken());
      }

      for (var i = 0; i < 7; i++) {
        futures.add(
          cache.loadThumbnail(
            record: recs[i],
            diskFile: files[i],
            cancelToken: tokens[i],
          ),
        );
      }
      await Future<void>.delayed(Duration.zero);

      // Concurrency strictly capped at 4.
      expect(cache.activeWorkerCount, 4);
      expect(cache.peakConcurrentWorkers, 4);

      // Cancel queued item 5 (off-screen); item 6 should run before item 4 (LIFO).
      tokens[5].cancel();
      for (final g in gates.values) {
        g.complete();
      }
      final results = await Future.wait(futures);
      expect(cache.peakConcurrentWorkers, lessThanOrEqualTo(4));
      expect(results[5].isSuccess, isFalse); // cancelled cleanly
      expect(startedOrder, isNot(contains('img_5.png')));
      expect(
        startedOrder.indexOf('img_6.png'),
        lessThan(startedOrder.indexOf('img_4.png')),
      );

      // Memory LRU bounded at <= 3 entries and <= 24 KiB.
      expect(cache.memoryEntryCount, lessThanOrEqualTo(3));
      expect(cache.memoryUsedBytes, lessThanOrEqualTo(24 * 1024));

      // Flush throttled background Isolate disk LRU eviction and enforce <= 250 bytes.
      await cache.enforceDiskLruBudget();
      final diskFiles = cache.thumbsDir
          .listSync(recursive: true)
          .whereType<File>()
          .toList();
      final totalDiskBytes = diskFiles.fold<int>(
        0,
        (sum, f) => sum + f.lengthSync(),
      );
      expect(totalDiskBytes, lessThanOrEqualTo(250));
      expect(diskFiles.length, lessThanOrEqualTo(2));
    });

    test('MediaThumbnailCache blocks path traversal keys, throttles disk scans, and refuses symlinks (INV-12)', () async {
      final dir = Directory.systemTemp.createTempSync('blink_thumb_sec_74_');
      addTearDown(() => dir.deleteSync(recursive: true));

      final cacheRoot = Directory('${dir.path}${Platform.pathSeparator}cache');
      final cache = MediaThumbnailCache(
        cacheRootDir: cacheRoot,
        diskMaxBytes: 1024 * 1024,
        memoryMaxBytes: 64 * 1024,
        memoryMaxItems: 8,
        maxConcurrent: 2,
        rasterBuilder: (File file, int maxDim) async => (
          pngBytes: Uint8List.fromList(List<int>.filled(64, 7)),
          width: 16,
          height: 16,
        ),
      );
      addTearDown(() async {
        await cache.flushDiskEviction();
        cache.dispose();
      });

      // 1. Malicious contentSha256 falls back to safe hex key; direct diskCacheFileFor rejects traversal.
      final maliciousRecord = VaultFileRecord(
        fileId: 'bad_sha_file',
        relPath: '媒体/test.png',
        canonicalKey: '媒体/test.png',
        localRelPath: '媒体/test.png',
        localCanonicalKey: '媒体/test.png',
        osRelPath: '媒体/test.png',
        kind: VaultFileKind.image,
        ext: 'png',
        byteSize: 64,
        mtimeMs: 1000,
        contentSha256: '../../../../outside_target',
        createdAt: '2026-12-05T10:00:00Z',
        firstSeenAtUtc: DateTime.utc(2026, 12, 5),
      );
      final safeKey = MediaThumbnailCache.cacheKeyFor(maliciousRecord);
      expect(RegExp(r'^[0-9a-f]{16,64}$').hasMatch(safeKey), isTrue);
      expect(safeKey, isNot(contains('..')));
      expect(
        () => cache.diskCacheFileFor('../../../../outside_target'),
        throwsArgumentError,
      );
      expect(
        () => cache.diskCacheFileFor('not-hex-key-123456'),
        throwsArgumentError,
      );
      expect(() => cache.diskCacheFileFor('deadbeef'), throwsArgumentError);

      // 2. Single small write does NOT trigger full-tree disk LRU scan on every write.
      final regularImg = File('${dir.path}${Platform.pathSeparator}normal.png')
        ..writeAsBytesSync(_validPngBytes);
      final loaded = await cache.loadThumbnail(
        record: maliciousRecord,
        diskFile: regularImg,
      );
      expect(loaded.isSuccess, isTrue);
      expect(cache.scheduledEvictionCount, 0);

      // 3. Symlink rejection (`INV-12`) for both probeMediaDurationSync and MediaThumbnailCache.
      final targetWav = File('${dir.path}${Platform.pathSeparator}real.wav')
        ..writeAsBytesSync(_buildSyntheticWavBytes(durationSeconds: 15));
      final wavLink = Link('${dir.path}${Platform.pathSeparator}link.wav');
      final imgLink = Link('${dir.path}${Platform.pathSeparator}link.png');
      var symlinksSupported = true;
      try {
        wavLink.createSync(targetWav.path);
        imgLink.createSync(regularImg.path);
      } on FileSystemException {
        // Windows without Developer Mode / SeCreateSymbolicLinkPrivilege.
        symlinksSupported = false;
      }
      if (symlinksSupported) {
        expect(probeMediaDurationSync(File(wavLink.path)), isNull);
        final linkRec = VaultFileRecord(
          fileId: 'sym_img',
          relPath: 'link.png',
          canonicalKey: 'link.png',
          localRelPath: 'link.png',
          localCanonicalKey: 'link.png',
          osRelPath: 'link.png',
          kind: VaultFileKind.image,
          ext: 'png',
          byteSize: 64,
          mtimeMs: 1001,
          contentSha256: '11223344556677889900aabbccddeeff',
          createdAt: '2026-12-05T10:00:00Z',
          firstSeenAtUtc: DateTime.utc(2026, 12, 5),
        );
        final symRes = await cache.loadThumbnail(
          record: linkRec,
          diskFile: File(imgLink.path),
        );
        expect(symRes.isSuccess, isFalse);
        expect(symRes.errorMessage, contains('符号链接'));
      }
    });
  });

  group('M5 #74 Media Mode UI (Filters, Unreferenced Safety, SliverVariedExtentList, Multi-Select)', () {
    testWidgets(
      'filters with real-time counts, unreferenced is hint-only (never auto-deleted), single SliverVariedExtentList with video duration badge, and batch move/trash',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_MediaFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        late String refImgId;
        late String unrefImgId;
        late String videoId;
        late String audioId;
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          refImgId = (await fv.writer.writeBytes(
            '相册/封面.png',
            _validPngBytes,
          )).fileId!;
          unrefImgId = (await fv.writer.writeBytes(
            '相册/未引用图.png',
            _validPngBytes,
          )).fileId!;
          videoId = (await fv.writer.writeBytes(
            '视频/演示.mp4',
            _buildSyntheticMp4Bytes(durationSeconds: 75),
          )).fileId!;
          audioId = (await fv.writer.writeBytes(
            '录音/访谈.wav',
            _buildSyntheticWavBytes(durationSeconds: 42),
          )).fileId!;
          // Reference ONLY `相册/封面.png` from a note and derive its link edge.
          final noteRes = await fv.writer.writeString(
            '笔记/引用测试.md',
            '# 引用\n\n![[相册/封面.png]]\n',
          );
          await fv.derivations.deriveFile(noteRes.fileId!);
          await fv.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('file_media_sidebar')),
        );

        // Sidebar real-time counts: all=4, image=2, video=1, audio=1, unreferenced=3.
        expect(find.byKey(const Key('file_media_sidebar')), findsOneWidget);
        expect(
          find.byKey(const Key('media_varied_extent_list')),
          findsOneWidget,
        );
        expect(find.byType(SliverVariedExtentList), findsOneWidget);
        expect(
          tester
              .widget<Text>(find.byKey(const Key('files_filter_all_count')))
              .data,
          '4',
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('files_filter_image_count')))
              .data,
          '2',
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('files_filter_video_count')))
              .data,
          '1',
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('files_filter_audio_count')))
              .data,
          '1',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const Key('files_filter_unreferenced_count')),
              )
              .data,
          '3',
        );

        // Video tile displays probed duration badge `01:15`.
        expect(
          find.byKey(Key('media_video_duration_$videoId')),
          findsOneWidget,
        );
        expect(find.text('01:15'), findsOneWidget);

        // Filter to `未被笔记引用`: shows hint banner, keeps refImg out, NEVER auto-deletes unreferenced files.
        await tester.tap(find.byKey(const Key('files_filter_unreferenced')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('media_unreferenced_hint')),
          findsOneWidget,
        );
        expect(find.byKey(Key('file_media_item_$refImgId')), findsNothing);
        expect(find.byKey(Key('file_media_item_$unrefImgId')), findsOneWidget);
        expect(
          fixture.fileVault.layout.fileOf('相册/未引用图.png').existsSync(),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.fileOf('视频/演示.mp4').existsSync(),
          isTrue,
        );

        // Filter by folder `录音` -> shows only audio file.
        await tester.tap(find.byKey(const Key('files_filter_all')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('media_folder_filter_录音')));
        await tester.pumpAndSettle();
        expect(find.byKey(Key('file_media_item_$audioId')), findsOneWidget);
        expect(find.byKey(Key('file_media_item_$refImgId')), findsNothing);

        // Clear folder filter.
        await tester.tap(find.byKey(const Key('media_folder_filter_clear')));
        await tester.pumpAndSettle();

        // Multi-select batch MOVE (`相册/未引用图.png` -> `归档`).
        await tester.tap(find.byKey(const Key('media_select_mode_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(Key('media_select_checkbox_$unrefImgId')));
        await tester.pumpAndSettle();
        expect(find.text('已选 1 项'), findsOneWidget);

        await tester.tap(find.byKey(const Key('media_batch_move_button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('media_move_dialog')), findsOneWidget);
        await tester.enterText(
          find.byKey(const Key('media_move_folder_input')),
          '归档',
        );
        await tester.tap(find.byKey(const Key('media_move_confirm_button')));
        await pumpUntil(
          tester,
          () =>
              fixture.fileVault.layout.fileOf('归档/未引用图.png').existsSync() &&
              !fixture.fileVault.layout.fileOf('相册/未引用图.png').existsSync() &&
              fixture.workspace.fileWorkspace.allMedia.any(
                (m) => m.osRelPath == '归档/未引用图.png',
              ) &&
              find
                  .byKey(const Key('media_batch_move_button'))
                  .evaluate()
                  .isEmpty,
        );

        expect(
          fixture.fileVault.layout.fileOf('归档/未引用图.png').existsSync(),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.fileOf('相册/未引用图.png').existsSync(),
          isFalse,
        );

        // Multi-select batch TRASH (`归档/未引用图.png` -> `.blink/trash/`).
        await tester.tap(find.byKey(const Key('media_select_mode_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(Key('media_select_checkbox_$unrefImgId')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('media_batch_trash_button')));
        await pumpUntil(
          tester,
          () =>
              !fixture.fileVault.layout.fileOf('归档/未引用图.png').existsSync() &&
              fixture.workspace.fileWorkspace.trashItems.length == 1,
        );

        expect(
          fixture.fileVault.layout.fileOf('归档/未引用图.png').existsSync(),
          isFalse,
        );
        expect(fixture.workspace.fileWorkspace.trashItems, hasLength(1));

        // Single-click video item opens Video Player tab cleanly.
        await tester.tap(find.byKey(Key('file_media_item_$videoId')));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('blink_video_player_viewer')),
        );
        expect(fixture.workspace.destination, BlinkNavDestination.explorer);
        expect(
          find.byKey(const Key('blink_video_player_viewer')),
          findsOneWidget,
        );
      },
    );
  });

  group(
    'M5 #74 SVG Safe Rendering & Malicious SVG Blocking in Image Viewer',
    () {
      testWidgets(
        'renders safe colorful SVG via flutter_svg, sanitizes active scripts without modifying disk (INV-01), and hard-blocks XXE/Billion Laughs with OS default fallback (INV-11)',
        (WidgetTester tester) async {
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = const Size(1280, 800);
          addTearDown(tester.view.reset);

          final fixture = await tester.runAsync(
            () => _MediaFixture.create(
              initialDestination: BlinkNavDestination.explorer,
            ),
          );
          addTearDown(() async {
            await tester.runAsync(fixture!.dispose);
          });

          const cleanSvg = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 80" width="120" height="80">
  <rect x="0" y="0" width="120" height="80" fill="#1E60D5"/>
  <circle cx="60" cy="40" r="24" fill="#FFFFFF"/>
</svg>
''';
          const scriptSvg = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" onload="alert(1)">
  <script>alert('xss')</script>
  <rect x="10" y="10" width="80" height="80" fill="#1F883D"/>
</svg>
''';
          const xxeSvg = '''
<!DOCTYPE svg [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><text>&xxe;</text></svg>
''';

          late String cleanSvgId;
          late String scriptSvgId;
          late String xxeSvgId;
          await tester.runAsync(() async {
            final fv = fixture!.fileVault;
            cleanSvgId = (await fv.writer.writeString(
              '矢量/图标.svg',
              cleanSvg,
            )).fileId!;
            scriptSvgId = (await fv.writer.writeString(
              '矢量/带脚本.svg',
              scriptSvg,
            )).fileId!;
            xxeSvgId = (await fv.writer.writeString(
              '矢量/恶意实体.svg',
              xxeSvg,
            )).fileId!;
            await fv.scanAndDerive();
            await fixture.workspace.fileWorkspace.refreshAll();
          });

          await tester.pumpWidget(
            BlinkApp(
              controller: fixture!.lifecycle,
              workspaceController: fixture.workspace,
            ),
          );
          await tester.pumpAndSettle();

          // 1. Clean colorful SVG renders natively via SvgPicture.string.
          fixture.workspace.fileWorkspace.openFile(cleanSvgId, activate: true);
          await pumpUntilFound(
            tester,
            find.byKey(const Key('image_viewer_svg_picture')),
          );
          expect(
            find.byKey(const Key('image_viewer_svg_picture')),
            findsOneWidget,
          );
          expect(find.byType(SvgPicture), findsOneWidget);
          expect(
            find.byKey(const Key('image_viewer_error_fallback')),
            findsNothing,
          );
          expect(find.textContaining('120 × 80'), findsOneWidget);
          expect(
            fixture.fileVault.layout.fileOf('矢量/图标.svg').readAsStringSync(),
            cleanSvg,
          );

          // 2. SVG with <script> & onload is sanitized in-memory (original file on disk UNTOUCHED per INV-01).
          fixture.workspace.fileWorkspace.openFile(scriptSvgId, activate: true);
          await pumpUntilFound(
            tester,
            find.byKey(const Key('image_viewer_svg_picture')),
          );
          expect(
            find.byKey(const Key('image_viewer_svg_picture')),
            findsOneWidget,
          );
          expect(
            find.byKey(const Key('image_viewer_svg_sanitized_badge')),
            findsOneWidget,
          );
          expect(
            fixture.fileVault.layout.fileOf('矢量/带脚本.svg').readAsStringSync(),
            scriptSvg,
          );

          // 3. XXE / DOCTYPE SVG is hard-blocked with honest reason & OS default fallback.
          fixture.workspace.fileWorkspace.openFile(xxeSvgId, activate: true);
          await pumpUntilFound(
            tester,
            find.byKey(const Key('image_viewer_error_fallback')),
          );
          expect(
            find.byKey(const Key('image_viewer_error_fallback')),
            findsOneWidget,
          );
          expect(find.textContaining('DTD'), findsOneWidget);
          await tester.tap(
            find.byKey(const Key('image_viewer_open_external_button')),
          );
          await tester.pumpAndSettle();
          expect(
            fixture.shellLauncher.openedFiles.any(
              (p) => p.endsWith('恶意实体.svg'),
            ),
            isTrue,
          );
        },
      );
    },
  );

  group('M5 #74 Video & Audio Openers (Controls, @t[mm:ss], INV-01 Read-Only, Linux/Error Fallback)', () {
    testWidgets(
      'Video Player supports play/pause/Space, speed 0.5x~2.0x, mute, fullscreen, same-folder next/continuous playback, and INV-01 read-only',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final createdControllers = <QuietStubBlinkMediaController>[];
        final fixture = await tester.runAsync(
          () => _MediaFixture.create(
            initialDestination: BlinkNavDestination.explorer,
            mediaControllerFactory: ({required bool isVideo}) {
              final ctrl = QuietStubBlinkMediaController(
                isVideo: isVideo,
                fallbackDuration: const Duration(minutes: 1, seconds: 30),
              );
              createdControllers.add(ctrl);
              return ctrl;
            },
          ),
        );
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        final mp4Bytes1 = _buildSyntheticMp4Bytes(durationSeconds: 90);
        final mp4Bytes2 = _buildSyntheticMp4Bytes(durationSeconds: 45);
        late String vid1Id;
        late String vid2Id;
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          vid1Id = (await fv.writer.writeBytes(
            '课程/01_开篇.mp4',
            mp4Bytes1,
          )).fileId!;
          vid2Id = (await fv.writer.writeBytes(
            '课程/02_深入.mp4',
            mp4Bytes2,
          )).fileId!;
          await fv.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        fixture.workspace.fileWorkspace.openFile(vid1Id, activate: true);
        await pumpUntilFound(
          tester,
          find.byKey(const Key('blink_video_player_viewer')),
        );

        expect(
          find.byKey(const Key('blink_video_player_viewer')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('video_player_controls')), findsOneWidget);
        expect(find.text('1/2'), findsOneWidget);

        final activeCtrl = createdControllers.last;
        expect(activeCtrl.state.isPlaying, isFalse);

        // Play via button.
        await tester.tap(
          find.byKey(const Key('video_player_play_pause_button')),
        );
        await tester.pumpAndSettle();
        expect(activeCtrl.state.isPlaying, isTrue);

        // Space toggles pause.
        await tester.tap(find.byKey(const Key('blink_video_player_viewer')));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(activeCtrl.state.isPlaying, isFalse);

        // Playback speed -> 1.5x.
        await tester.tap(find.byKey(const Key('video_player_speed_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('video_speed_1.5')));
        await tester.pumpAndSettle();
        expect(activeCtrl.state.playbackSpeed, 1.5);
        expect(find.text('1.5x'), findsOneWidget);

        // Mute toggle.
        await tester.tap(find.byKey(const Key('video_player_mute_button')));
        await tester.pumpAndSettle();
        expect(activeCtrl.state.isMuted, isTrue);

        // Enter & exit fullscreen overlay cleanly.
        await tester.tap(
          find.byKey(const Key('video_player_fullscreen_button')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('video_player_fullscreen_overlay')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('video_player_exit_fullscreen_button')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('video_player_fullscreen_overlay')),
          findsNothing,
        );

        // Continuous playback (`连播`): finishing video 1 advances to video 2.
        activeCtrl.simulateComplete();
        await pumpUntil(
          tester,
          () =>
              fixture.workspace.fileWorkspace.activeTabFileId == vid2Id &&
              find.text('2/2').evaluate().isNotEmpty,
        );
        expect(fixture.workspace.fileWorkspace.activeTabFileId, vid2Id);
        expect(find.text('2/2'), findsOneWidget);

        // INV-01: original video files untouched on disk.
        expect(
          fixture.fileVault.layout.fileOf('课程/01_开篇.mp4').readAsBytesSync(),
          equals(mp4Bytes1),
        );
        expect(
          fixture.fileVault.layout.fileOf('课程/02_深入.mp4').readAsBytesSync(),
          equals(mp4Bytes2),
        );
      },
    );

    testWidgets(
      'fullscreen overlay closes cleanly on sibling next and auto-advance without disposed-controller errors',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final createdControllers = <QuietStubBlinkMediaController>[];
        final fixture = await tester.runAsync(
          () => _MediaFixture.create(
            initialDestination: BlinkNavDestination.explorer,
            mediaControllerFactory: ({required bool isVideo}) {
              final ctrl = QuietStubBlinkMediaController(
                isVideo: isVideo,
                fallbackDuration: const Duration(seconds: 40),
              );
              createdControllers.add(ctrl);
              return ctrl;
            },
          ),
        );
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        late String vid1Id;
        late String vid2Id;
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          vid1Id = (await fv.writer.writeBytes(
            '剧集/ep01.mp4',
            _buildSyntheticMp4Bytes(durationSeconds: 40),
          )).fileId!;
          vid2Id = (await fv.writer.writeBytes(
            '剧集/ep02.mp4',
            _buildSyntheticMp4Bytes(durationSeconds: 50),
          )).fileId!;
          await fv.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // 1. Open ep01, enter fullscreen, click Next inside fullscreen.
        fixture.workspace.fileWorkspace.openFile(vid1Id, activate: true);
        await pumpUntilFound(
          tester,
          find.byKey(const Key('video_player_fullscreen_button')),
        );

        await tester.tap(
          find.byKey(const Key('video_player_fullscreen_button')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('video_player_fullscreen_overlay')),
          findsOneWidget,
        );

        await tester.tap(
          find.descendant(
            of: find.byKey(const Key('video_player_fullscreen_overlay')),
            matching: find.byKey(const Key('video_player_next_button')),
          ),
        );
        await pumpUntil(
          tester,
          () =>
              fixture.workspace.fileWorkspace.activeTabFileId == vid2Id &&
              find
                  .byKey(const Key('video_player_fullscreen_overlay'))
                  .evaluate()
                  .isEmpty,
        );

        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('video_player_fullscreen_overlay')),
          findsNothing,
        );
        expect(fixture.workspace.fileWorkspace.activeTabFileId, vid2Id);

        // 2. Switch back to ep01, enter fullscreen, trigger EOF auto-advance.
        fixture.workspace.fileWorkspace.openFile(vid1Id, activate: true);
        await pumpUntil(
          tester,
          () =>
              fixture.workspace.fileWorkspace.activeTabFileId == vid1Id &&
              find
                  .byKey(const Key('video_player_fullscreen_button'))
                  .evaluate()
                  .isNotEmpty,
        );
        final ep1Ctrl = createdControllers.last;

        await tester.tap(
          find.byKey(const Key('video_player_fullscreen_button')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('video_player_fullscreen_overlay')),
          findsOneWidget,
        );

        ep1Ctrl.simulateComplete();
        await pumpUntil(
          tester,
          () =>
              fixture.workspace.fileWorkspace.activeTabFileId == vid2Id &&
              find
                  .byKey(const Key('video_player_fullscreen_overlay'))
                  .evaluate()
                  .isEmpty,
        );

        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('video_player_fullscreen_overlay')),
          findsNothing,
        );
        expect(fixture.workspace.fileWorkspace.activeTabFileId, vid2Id);
      },
    );

    testWidgets(
      'Media Mode prunes invisible selection on filter switch and renders narrow viewport without overflow',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_MediaFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        late String imgId;
        late String vidId;
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          imgId = (await fv.writer.writeBytes(
            '素材/keep_or_trash.png',
            _validPngBytes,
          )).fileId!;
          vidId = (await fv.writer.writeBytes(
            '素材/must_survive.mp4',
            _buildSyntheticMp4Bytes(durationSeconds: 30),
          )).fileId!;
          await fv.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('media_select_mode_button')),
        );

        // Enter multi-select in 全部媒体 and select both the image and the video.
        await tester.tap(find.byKey(const Key('media_select_mode_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(Key('file_media_item_$imgId')));
        await tester.tap(find.byKey(Key('file_media_item_$vidId')));
        await tester.pumpAndSettle();
        expect(find.text('已选 2 项'), findsOneWidget);

        // Switch filter to 图片 only; video selection MUST be pruned immediately.
        await tester.tap(find.byKey(const Key('files_filter_image')));
        await tester.pumpAndSettle();
        expect(find.text('已选 1 项'), findsOneWidget);

        // Batch trash MUST trash ONLY the visible image and leave the invisible video intact.
        await tester.tap(find.byKey(const Key('media_batch_trash_button')));
        await pumpUntil(tester, () {
          final img = fixture.fileVault.repository.getFile(imgId);
          return (img == null || img.isDeleted) &&
              !fixture.fileVault.layout
                  .fileOf('素材/keep_or_trash.png')
                  .existsSync();
        });

        final imgRec = fixture.fileVault.repository.getFile(imgId);
        final vidRec = fixture.fileVault.repository.getFile(vidId);
        expect(imgRec == null || imgRec.isDeleted, isTrue);
        expect(
          fixture.fileVault.layout.fileOf('素材/keep_or_trash.png').existsSync(),
          isFalse,
        );
        expect(vidRec, isNotNull);
        expect(vidRec!.isDeleted, isFalse);
        expect(
          fixture.fileVault.layout.fileOf('素材/must_survive.mp4').existsSync(),
          isTrue,
        );

        // Narrow viewport (< 332px) collapses BlinkMediaModePage to 1 column with zero overflow.
        fixture.workspace.fileWorkspace.setMediaFilter(FileMediaFilter.all);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 300,
                height: 720,
                child: BlinkMediaModePage(workspace: fixture.workspace),
              ),
            ),
          ),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('media_varied_extent_list')),
        );
        expect(
          find.byKey(const Key('media_varied_extent_list')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Audio Player supports play/pause, speed 0.5x~2.0x, @t[mm:ss] seek jump, INV-01 read-only, and honest Linux/error fallback (INV-11)',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final createdControllers = <QuietStubBlinkMediaController>[];
        var simulateLinux = false;
        String? simulateError;

        final fixture = await tester.runAsync(
          () => _MediaFixture.create(
            initialDestination: BlinkNavDestination.explorer,
            mediaControllerFactory: ({required bool isVideo}) {
              final ctrl = QuietStubBlinkMediaController(
                isVideo: isVideo,
                fallbackDuration: const Duration(minutes: 3),
                simulatedUnsupportedReason: simulateLinux
                    ? 'Linux 平台暂未内置音视频播放组件，请使用系统默认程序打开。'
                    : null,
                simulatedError: simulateError,
              );
              createdControllers.add(ctrl);
              return ctrl;
            },
          ),
        );
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        final wavBytes = _buildSyntheticWavBytes(durationSeconds: 180);
        late String audioId;
        late String emptyAudioId;
        late String brokenVidId;
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          audioId = (await fv.writer.writeBytes('播客/访谈.wav', wavBytes)).fileId!;
          emptyAudioId = (await fv.writer.writeBytes(
            '播客/空文件.mp3',
            Uint8List(0),
          )).fileId!;
          brokenVidId = (await fv.writer.writeBytes(
            '播客/损坏视频.mkv',
            Uint8List.fromList('corrupt bytes'.codeUnits),
          )).fileId!;
          await fv.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // 1. Valid audio playback + speed + @t[01:15] jump.
        fixture.workspace.fileWorkspace.openFile(audioId, activate: true);
        await pumpUntilFound(
          tester,
          find.byKey(const Key('blink_audio_player_viewer')),
        );

        expect(
          find.byKey(const Key('blink_audio_player_viewer')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('audio_player_card')), findsOneWidget);

        final audioCtrl = createdControllers.last;
        await tester.tap(
          find.byKey(const Key('audio_player_play_pause_button')),
        );
        await tester.pumpAndSettle();
        expect(audioCtrl.state.isPlaying, isTrue);

        await tester.tap(find.byKey(const Key('audio_player_speed_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('audio_speed_2.0')));
        await tester.pumpAndSettle();
        expect(audioCtrl.state.playbackSpeed, 2.0);

        await tester.enterText(
          find.byKey(const Key('audio_timestamp_jump_input')),
          '@t[01:15]',
        );
        await tester.tap(find.byKey(const Key('audio_timestamp_jump_button')));
        await tester.pumpAndSettle();
        expect(
          audioCtrl.state.position,
          const Duration(minutes: 1, seconds: 15),
        );
        expect(find.text('01:15'), findsOneWidget);

        // INV-01: original audio bytes untouched.
        expect(
          fixture.fileVault.layout.fileOf('播客/访谈.wav').readAsBytesSync(),
          equals(wavBytes),
        );

        // 2. Empty (0-byte) audio shows honest decode failure + 用系统默认程序打开.
        fixture.workspace.fileWorkspace.openFile(emptyAudioId, activate: true);
        await pumpUntilFound(
          tester,
          find.byKey(const Key('audio_player_error_fallback')),
        );
        expect(
          find.byKey(const Key('audio_player_error_fallback')),
          findsOneWidget,
        );
        expect(find.textContaining('0 字节'), findsOneWidget);
        await tester.tap(
          find.byKey(const Key('audio_player_open_external_button')),
        );
        await tester.pumpAndSettle();
        expect(
          fixture.shellLauncher.openedFiles.any((p) => p.endsWith('空文件.mp3')),
          isTrue,
        );

        // 3. Simulated Linux platform unsupported video shows honest fallback + OS default open.
        simulateLinux = true;
        fixture.workspace.fileWorkspace.openFile(brokenVidId, activate: true);
        await pumpUntilFound(
          tester,
          find.byKey(const Key('video_player_error_fallback')),
        );
        expect(
          find.byKey(const Key('video_player_error_fallback')),
          findsOneWidget,
        );
        expect(find.textContaining('Linux'), findsOneWidget);
        await tester.tap(
          find.byKey(const Key('video_player_open_external_button')),
        );
        await tester.pumpAndSettle();
        expect(
          fixture.shellLauncher.openedFiles.any((p) => p.endsWith('损坏视频.mkv')),
          isTrue,
        );
      },
    );
  });
}
