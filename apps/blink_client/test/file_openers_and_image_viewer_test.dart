import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';

/// Valid 1x1 red PNG image bytes (68 bytes) for deterministic decode tests.
final Uint8List _validPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

/// Valid 1x1 blue PNG image bytes for sibling switching verification.
final Uint8List _validPngBytes2 = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);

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

class _OpenerFixture {
  _OpenerFixture({
    required this.tempRoot,
    required this.lifecycle,
    required this.shellLauncher,
    required this.workspace,
  });

  final Directory tempRoot;
  final DesktopLifecycleController lifecycle;
  final RecordingOsShellLauncher shellLauncher;
  final BlinkWorkspaceController workspace;

  FileVault get fileVault => workspace.fileVault!;

  static Future<_OpenerFixture> create({
    FileOpenerRegistry? openerRegistry,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_openers_73_');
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
    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: const NoopBlinkFilePicker(),
      shellLauncher: shellLauncher,
      openerRegistry: openerRegistry,
      enableMirrorExporter: false,
      isMobilePlatformOverride: false,
    );
    await workspace.initialize();

    return _OpenerFixture(
      tempRoot: tempRoot,
      lifecycle: lifecycle,
      shellLauncher: shellLauncher,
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

Future<void> _drainIo(WidgetTester tester, {int rounds = 18}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  await tester.pumpAndSettle();
}

void main() {
  group('M5 #73 FileOpenerRegistry, Generalized Tabs & Built-in Openers', () {
    test('FileOpenerRegistry resolves by priority, enforces INV-01 read-only on binary openers, and supports custom extensions', () {
      final registry = FileOpenerRegistry.standard(
        markdownBuilder: (_, _) => const SizedBox.shrink(),
        imageBuilder: (_, _) => const SizedBox.shrink(),
        fileInfoBuilder: (_, _) => const SizedBox.shrink(),
      );

      VaultFileRecord makeRec(String rel, VaultFileKind kind, String ext) =>
          VaultFileRecord(
            fileId: 'id_$rel',
            relPath: rel,
            canonicalKey: rel.toLowerCase(),
            localRelPath: rel,
            localCanonicalKey: rel.toLowerCase(),
            osRelPath: rel,
            kind: kind,
            ext: ext,
            byteSize: 128,
            mtimeMs: 1000,
            createdAt: '2026-12-05T10:00:00.000+08:00',
            firstSeenAtUtc: DateTime.utc(2026, 12, 5),
          );

      final mdRec = makeRec('note.md', VaultFileKind.markdown, 'md');
      final imgRec = makeRec('pic.png', VaultFileKind.image, 'png');
      final pdfRec = makeRec('book.pdf', VaultFileKind.ebook, 'pdf');
      final vidRec = makeRec('clip.mp4', VaultFileKind.video, 'mp4');

      expect(registry.resolveOpener(mdRec).id, FileOpenerIds.markdownEditor);
      expect(registry.resolveOpener(mdRec).isReadOnly, isFalse);

      expect(registry.resolveOpener(imgRec).id, FileOpenerIds.imageViewer);
      expect(registry.resolveOpener(imgRec).isReadOnly, isTrue);
      expect(registry.openersFor(imgRec).map((o) => o.id).toList(), <String>[
        FileOpenerIds.imageViewer,
        FileOpenerIds.fileInfo,
      ]);

      expect(registry.resolveOpener(pdfRec).id, FileOpenerIds.fileInfo);
      expect(registry.resolveOpener(pdfRec).isReadOnly, isTrue);
      expect(registry.resolveOpener(vidRec).id, FileOpenerIds.fileInfo);

      // Registering a future video opener (`#74`) transparently takes priority for `.mp4`.
      registry.register(
        CallbackFileOpener(
          id: 'video_player',
          displayName: '视频播放器',
          icon: Icons.movie_outlined,
          priority: 85,
          isReadOnly: true,
          canOpenPredicate: (f) => f.kind == VaultFileKind.video,
          builder: (_, _) => const SizedBox.shrink(),
        ),
      );
      expect(registry.resolveOpener(vidRec).id, 'video_player');
      expect(
        registry.resolveOpener(vidRec, preferredId: FileOpenerIds.fileInfo).id,
        FileOpenerIds.fileInfo,
      );
    });

    testWidgets(
      'generalized multi-tab workbench: mixed file types, dedupe, Ctrl+Tab/Ctrl+W, middle-click & context menu close, and 最近打开 (max 8)',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_OpenerFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        final fileIds = <String>[];
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          for (var i = 1; i <= 10; i++) {
            final res = await fv.writer.writeString('文档_$i.md', '# 文档 $i');
            fileIds.add(res.fileId!);
          }
          final imgRes = await fv.writer.writeBytes('封面.png', _validPngBytes);
          fileIds.add(imgRes.fileId!);
          final pdfRes = await fv.writer.writeBytes(
            '手册.pdf',
            Uint8List.fromList('%PDF-1.4 sample'.codeUnits),
          );
          fileIds.add(pdfRes.fileId!);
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

        final fw = fixture.workspace.fileWorkspace;

        // Open 10 files sequentially to populate recentFiles (capped at 8).
        for (final id in fileIds.take(10)) {
          fw.openFile(id, activate: true, revealInTree: false);
        }
        expect(fw.recentFiles, hasLength(8));
        expect(fw.recentFiles.first.fileId, fileIds[9]);

        // Close all and keep 3 mixed tabs: Markdown + Image + PDF.
        for (final tab in fw.openTabs.toList()) {
          fw.closeTab(tab.fileId);
        }
        final mdId = fileIds[0];
        final imgId = fileIds[10];
        final pdfId = fileIds[11];
        fw.openFile(mdId, activate: true, revealInTree: false);
        fw.openFile(imgId, activate: true, revealInTree: false);
        fw.openFile(pdfId, activate: true, revealInTree: false);
        // Dedupe check: re-opening mdId focuses existing tab instead of duplicating.
        fw.openFile(mdId, activate: true, revealInTree: false);
        await tester.pumpAndSettle();

        expect(fw.openTabs, hasLength(3));
        expect(fw.activeTabFileId, mdId);
        expect(find.byKey(const Key('blink_markdown_editor')), findsOneWidget);

        // Ctrl+Tab cycles to image tab -> renders BlinkImageViewer.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(fw.activeTabFileId, imgId);
        expect(find.byKey(const Key('blink_image_viewer')), findsOneWidget);

        // Ctrl+Tab cycles to PDF tab -> renders BlinkFileInfoViewer.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(fw.activeTabFileId, pdfId);
        expect(find.byKey(const Key('blink_file_info_viewer')), findsOneWidget);

        // Right-click first tab -> `关闭右侧标签页` closes image & PDF tabs.
        await tester.tap(
          find.byKey(Key('file_tab_$mdId')),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_tab_menu_close_right')));
        await tester.pumpAndSettle();
        expect(fw.openTabs, hasLength(1));
        expect(fw.activeTabFileId, mdId);

        // Ctrl+W closes last tab -> empty canvas renders `最近打开` (max 8) + `新建笔记`.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(fw.openTabs, isEmpty);
        expect(find.byKey(const Key('file_empty_tab_canvas')), findsOneWidget);
        expect(find.byKey(const Key('recent_files_heading')), findsOneWidget);
        expect(fw.recentFiles.length, lessThanOrEqualTo(8));

        // Tapping a recent file reopens it.
        final firstRecent = fw.recentFiles.first;
        await tester.tap(find.byKey(Key('recent_file_${firstRecent.fileId}')));
        await tester.pumpAndSettle();
        expect(fw.openTabs, hasLength(1));
        expect(fw.activeTabFileId, firstRecent.fileId);

        // Middle-click closes the reopened tab.
        await tester.tap(
          find.byKey(Key('file_tab_${firstRecent.fileId}')),
          buttons: kMiddleMouseButton,
        );
        await tester.pumpAndSettle();
        expect(fw.openTabs, isEmpty);
      },
    );

    testWidgets(
      'Image Viewer supports zoom/fit/actual, view-only 90° rotation (INV-01 disk bytes unchanged), same-folder ←/→, copy image/path, and opener switch',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_OpenerFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        late String photoAId;
        late String photoBId;
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          photoAId = (await fv.writer.writeBytes(
            '相册/a.png',
            _validPngBytes,
          )).fileId!;
          photoBId = (await fv.writer.writeBytes(
            '相册/b.png',
            _validPngBytes2,
          )).fileId!;
          await fv.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        final photoAFile = fixture!.fileVault.layout.fileOf('相册/a.png');
        final bytesBefore = photoAFile.readAsBytesSync();

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        fixture.workspace.fileWorkspace.openFile(photoAId, activate: true);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('blink_image_viewer')), findsOneWidget);
        expect(
          find.byKey(const Key('image_viewer_interactive')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('image_viewer_sibling_counter')),
          findsOneWidget,
        );
        expect(find.text('1/2'), findsOneWidget);

        // Zoom in / fit / actual size controls work cleanly.
        // Fix #9: clicking `原始大小` on a small 1x1 PNG keeps 100% (1:1), NEVER shrinks to 10%!
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('image_viewer_actual_button')));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<Text>(find.byKey(const Key('image_viewer_zoom_label')))
              .data,
          '100%',
        );

        await tester.tap(find.byKey(const Key('image_viewer_zoom_in_button')));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<Text>(find.byKey(const Key('image_viewer_zoom_label')))
              .data,
          '125%',
        );
        await tester.tap(find.byKey(const Key('image_viewer_fit_button')));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<Text>(find.byKey(const Key('image_viewer_zoom_label')))
              .data,
          '100%',
        );

        // View-only 90° rotation never modifies original bytes on disk (`INV-01`).
        await tester.tap(find.byKey(const Key('image_viewer_rotate_button')));
        await tester.pumpAndSettle();
        expect(find.text('90°'), findsOneWidget);
        expect(photoAFile.readAsBytesSync(), equals(bytesBefore));

        // Same-folder next / previous switching.
        await tester.tap(find.byKey(const Key('image_viewer_next_button')));
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.activeTabFileId, photoBId);
        expect(find.text('2/2'), findsOneWidget);

        await tester.tap(find.byKey(const Key('image_viewer_prev_button')));
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.activeTabFileId, photoAId);

        // Copy image delegates to injectable OsShellLauncher (no real process) with honest toast wording.
        fixture.shellLauncher.copyImageAsPathFallback = false;
        await tester.tap(find.byKey(const Key('image_viewer_more_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('image_viewer_menu_copy_image')));
        await tester.pumpAndSettle();
        expect(
          fixture.shellLauncher.copiedImageFiles.any(
            (path) => path.endsWith('a.png'),
          ),
          isTrue,
        );
        expect(fixture.workspace.fileWorkspace.activeToast?.message, '已复制图片');

        fixture.shellLauncher.copyImageAsPathFallback = true;
        await tester.tap(find.byKey(const Key('image_viewer_more_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('image_viewer_menu_copy_image')));
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.activeToast?.message, '已复制图片路径');

        // Switch opener from Image Viewer -> File Info -> system default app.
        await tester.tap(find.byKey(const Key('file_opener_switch_menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_opener_choice_file_info')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('blink_file_info_viewer')), findsOneWidget);

        await tester.tap(
          find.byKey(const Key('file_info_open_default_button')),
        );
        await tester.pumpAndSettle();
        expect(
          fixture.shellLauncher.openedFiles.any(
            (path) => path.endsWith('a.png'),
          ),
          isTrue,
        );
      },
    );

    testWidgets(
      'corrupt image and unsupported SVG show honest error fallback (INV-11) with 用系统默认程序打开; File Info fallback handles PDF/MP4',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_OpenerFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        late String corruptId;
        late String svgId;
        late String pdfId;
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          corruptId = (await fv.writer.writeBytes(
            '损坏图.png',
            Uint8List.fromList('not a valid png binary'.codeUnits),
          )).fileId!;
          svgId = (await fv.writer.writeString(
            '矢量图.svg',
            '<svg xmlns="http://www.w3.org/2000/svg"></svg>',
          )).fileId!;
          pdfId = (await fv.writer.writeBytes(
            '白皮书.pdf',
            Uint8List.fromList('%PDF-1.7'.codeUnits),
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

        // 1. Corrupt PNG -> honest decode failure fallback + external open action.
        fixture.workspace.fileWorkspace.openFile(corruptId, activate: true);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('image_viewer_error_fallback')),
          findsOneWidget,
        );
        expect(find.textContaining('无法解码'), findsOneWidget);
        await tester.tap(
          find.byKey(const Key('image_viewer_open_external_button')),
        );
        await tester.pumpAndSettle();
        expect(
          fixture.shellLauncher.openedFiles.any(
            (path) => path.endsWith('损坏图.png'),
          ),
          isTrue,
        );

        // 2. SVG before #74 -> honest unsupported notice + external open fallback.
        fixture.workspace.fileWorkspace.openFile(svgId, activate: true);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('image_viewer_error_fallback')),
          findsOneWidget,
        );
        expect(find.textContaining('SVG'), findsOneWidget);

        // 3. PDF -> File Info fallback opener shows metadata & system shell actions.
        fixture.workspace.fileWorkspace.openFile(pdfId, activate: true);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('blink_file_info_viewer')), findsOneWidget);
        expect(find.byKey(const Key('file_info_name')), findsOneWidget);
        await tester.tap(
          find.byKey(const Key('file_info_reveal_system_button')),
        );
        await tester.pumpAndSettle();
        expect(
          fixture.shellLauncher.revealedPaths.any(
            (path) => path.endsWith('白皮书.pdf'),
          ),
          isTrue,
        );
      },
    );

    testWidgets(
      'format 2 Markdown & plain .txt editing saves atomically to disk and keeps .txt in Source mode',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_OpenerFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        late String txtId;
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          txtId = (await fv.writer.writeString('备忘.txt', '初始纯文本')).fileId!;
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

        fixture.workspace.fileWorkspace.openFile(txtId, activate: true);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('blink_markdown_editor')), findsOneWidget);
        expect(find.byKey(const Key('note_source_input')), findsOneWidget);
        expect(find.text('纯文本'), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '更新后的纯文本内容',
        );
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _drainIo(tester);

        expect(
          fixture.fileVault.layout.fileOf('备忘.txt').readAsStringSync(),
          '更新后的纯文本内容',
        );
      },
    );
  });
}
