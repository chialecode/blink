import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/standalone_editor_app.dart';
import 'package:blink_client/application/editor_controller.dart';
import 'package:blink_client/application/standalone_editor_controller.dart';
import 'package:blink_client/application/standalone_runtime.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/platform/window_adapter.dart';

import 'test_helpers.dart';

class _FakeStandaloneWindowAdapter implements StandaloneWindowAdapter {
  _FakeStandaloneWindowAdapter({
    this.primaryWorkArea = const Rect.fromLTWH(0, 0, 1440, 900),
    List<Rect>? workAreas,
  }) : _workAreas = workAreas ?? <Rect>[primaryWorkArea];

  final Rect primaryWorkArea;
  final List<Rect> _workAreas;

  @override
  bool get supportsCustomWindowChrome => true;

  @override
  bool get usesLeadingSystemWindowControls => false;

  final StreamController<bool> _maxController =
      StreamController<bool>.broadcast();
  final StreamController<void> _focusController =
      StreamController<void>.broadcast();

  VoidCallback? onCloseRequested;
  String? lastTitle;
  Rect? appliedBounds;
  bool appliedMaximized = false;
  bool showAndFocusCalled = false;
  bool hideToTrayCalled = false;
  bool destroyCalled = false;
  bool minimized = false;
  bool _isMaximized = false;
  StandaloneWindowBounds? captureBoundsReturn = const StandaloneWindowBounds(
    x: 120,
    y: 80,
    width: 1024,
    height: 700,
    maximized: false,
  );

  void emitFocus() {
    if (!_focusController.isClosed) {
      _focusController.add(null);
    }
  }

  void triggerCloseRequest() {
    onCloseRequested?.call();
  }

  @override
  Stream<bool> get maximizedChanges => _maxController.stream;

  @override
  Stream<void> get focusChanges => _focusController.stream;

  @override
  Future<void> configure({
    required String title,
    required double minWidth,
    required double minHeight,
    required VoidCallback onCloseRequested,
  }) async {
    lastTitle = title;
    this.onCloseRequested = onCloseRequested;
  }

  @override
  Future<void> setTitle(String title) async {
    lastTitle = title;
  }

  @override
  Future<void> applyBounds(Rect bounds, {bool maximize = false}) async {
    appliedBounds = bounds;
    appliedMaximized = maximize;
    _isMaximized = maximize;
  }

  @override
  Future<StandaloneWindowBounds?> captureWindowBounds() async =>
      captureBoundsReturn;

  @override
  List<Rect> getDisplayWorkAreas() => _workAreas;

  @override
  Rect? getPrimaryWorkArea() => primaryWorkArea;

  @override
  Future<void> showAndFocus() async {
    showAndFocusCalled = true;
  }

  @override
  Future<void> hideToTray() async {
    hideToTrayCalled = true;
  }

  @override
  Future<void> minimizeToTaskbar() async {
    minimized = true;
  }

  @override
  Future<void> startDragging() async {}

  @override
  Future<void> toggleMaximize() async {
    _isMaximized = !_isMaximized;
    _maxController.add(_isMaximized);
  }

  @override
  Future<bool> isMaximized() async => _isMaximized;

  @override
  Future<void> showSystemMenu(Offset position) async {}

  @override
  void setMaximizeButtonBounds(Rect? bounds) {}

  @override
  Future<bool> isVisible() async => showAndFocusCalled;

  @override
  Future<WindowGeometrySnapshot?> captureGeometry() async => null;

  @override
  Future<void> destroy() async {
    destroyCalled = true;
    await _maxController.close();
    await _focusController.close();
  }
}

class _StubFilePicker implements BlinkFilePicker {
  String? nextOpenPath;
  String? nextSavePath;
  String? lastSuggestedSaveName;
  int openCallCount = 0;
  int saveCallCount = 0;
  Completer<String?>? pendingOpenCompleter;
  Completer<String?>? pendingSaveCompleter;

  @override
  Future<String?> pickDirectory({String? title}) async => null;

  @override
  Future<String?> pickFileToOpen({String? title}) async {
    openCallCount++;
    if (pendingOpenCompleter != null) {
      return pendingOpenCompleter!.future;
    }
    return nextOpenPath;
  }

  @override
  Future<String?> pickFileToSave({
    String? title,
    String? suggestedFileName,
  }) async {
    saveCallCount++;
    lastSuggestedSaveName = suggestedFileName;
    if (pendingSaveCompleter != null) {
      return pendingSaveCompleter!.future;
    }
    return nextSavePath;
  }
}

BlinkBuildInfo _testBuildInfo() => BlinkBuildInfo.normalized(
  channel: 'blink-dev',
  identity: 'blink-dev-test',
  version: '0.1.0-dev.test',
  gitSha: 'abcdef1',
);

({Directory root, Directory appRoot, Directory docsDir, BlinkPaths paths})
_createIsolatedPaths() {
  final root = Directory.systemTemp.createTempSync('blink_standalone_test_');
  final appRoot = Directory('${root.path}${Platform.pathSeparator}app');
  final docsDir = Directory('${root.path}${Platform.pathSeparator}docs');
  final paths = BlinkPaths.resolve(
    _testBuildInfo(),
    environment: <String, String>{
      'BLINK_DATA_DIR': appRoot.path,
      'BLINK_DOCUMENTS_DIR': docsDir.path,
    },
    isWindows: Platform.isWindows,
  );
  return (root: root, appRoot: appRoot, docsDir: docsDir, paths: paths);
}

void main() {
  group('StandaloneWindowPlacement (geometry, cascade, off-screen guard)', () {
    test('defaults to 960x680 centered on primary work area', () {
      final resolved = StandaloneWindowPlacement.resolve(
        primaryWorkArea: const Rect.fromLTWH(0, 0, 1920, 1040),
      );
      expect(resolved.maximized, isFalse);
      expect(resolved.bounds.width, kStandaloneDefaultWindowWidth);
      expect(resolved.bounds.height, kStandaloneDefaultWindowHeight);
      expect(resolved.bounds.left, (1920 - 960) / 2);
      expect(resolved.bounds.top, (1040 - 680) / 2);
    });

    test('applies +28px cascade per active other standalone instance', () {
      const saved = StandaloneWindowBounds(
        x: 200,
        y: 120,
        width: 900,
        height: 640,
        maximized: false,
      );
      final single = StandaloneWindowPlacement.resolve(
        saved: saved,
        primaryWorkArea: const Rect.fromLTWH(0, 0, 1920, 1040),
        activeOtherInstances: 0,
      );
      expect(single.bounds, const Rect.fromLTWH(200, 120, 900, 640));

      final cascaded = StandaloneWindowPlacement.resolve(
        saved: saved,
        primaryWorkArea: const Rect.fromLTWH(0, 0, 1920, 1040),
        activeOtherInstances: 2,
      );
      expect(
        cascaded.bounds,
        const Rect.fromLTWH(200 + 56, 120 + 56, 900, 640),
      );
    });

    test('recenters off-screen saved bounds onto primary monitor', () {
      const offscreen = StandaloneWindowBounds(
        x: 3400,
        y: 2200,
        width: 1000,
        height: 700,
        maximized: false,
      );
      final resolved = StandaloneWindowPlacement.resolve(
        saved: offscreen,
        workAreas: const <Rect>[Rect.fromLTWH(0, 0, 1440, 900)],
        primaryWorkArea: const Rect.fromLTWH(0, 0, 1440, 900),
      );
      expect(resolved.bounds.left, greaterThanOrEqualTo(0));
      expect(resolved.bounds.top, greaterThanOrEqualTo(0));
      expect(resolved.bounds.right, lessThanOrEqualTo(1440));
      expect(resolved.bounds.bottom, lessThanOrEqualTo(900));
      expect(resolved.bounds.width, 1000);
      expect(resolved.bounds.height, 700);
    });

    test('clamps oversized saved bounds to small work area', () {
      const huge = StandaloneWindowBounds(
        x: 100,
        y: 100,
        width: 2400,
        height: 1600,
        maximized: false,
      );
      final resolved = StandaloneWindowPlacement.resolve(
        saved: huge,
        primaryWorkArea: const Rect.fromLTWH(0, 0, 1280, 720),
      );
      expect(resolved.bounds.width, 1280);
      expect(resolved.bounds.height, 720);
      expect(resolved.bounds.left, 0);
      expect(resolved.bounds.top, 0);
    });
  });

  group('Standalone runtime markers & quit-request handshake', () {
    test('writes zero-path-leak instance marker, tracks dirty, refuses dirty quit, and leaves when clean', () async {
      final env = _createIsolatedPaths();
      addTearDown(() {
        if (env.root.existsSync()) {
          env.root.deleteSync(recursive: true);
        }
      });

      final secretPath = File(
        '${env.root.path}${Platform.pathSeparator}ultra_secret_diary.md',
      )..writeAsStringSync('# Private Note\n\nBody');

      final window = _FakeStandaloneWindowAdapter();
      int? exitCode;
      final runtime = StandaloneRuntimeCoordinator(
        paths: env.paths,
        identity: 'blink-dev-test',
        processId: 42424,
        isPidAlive: (p) => p == 11111,
      );

      // Seed one alive sibling and one dead sibling instance marker.
      env.paths.standaloneInstancesDir.createSync(recursive: true);
      env.paths
          .standaloneInstanceFile(11111)
          .writeAsStringSync(
            jsonEncode(<String, Object?>{
              'pid': 11111,
              'identity': 'blink-dev-test',
              'startedAt': DateTime.now().toUtc().toIso8601String(),
              'dirty': false,
              'ready': true,
            }),
          );
      env.paths
          .standaloneInstanceFile(22222)
          .writeAsStringSync(
            jsonEncode(<String, Object?>{
              'pid': 22222,
              'identity': 'blink-dev-test',
              'startedAt': DateTime.now().toUtc().toIso8601String(),
              'dirty': false,
              'ready': true,
            }),
          );

      String? ackStatusAtExit;
      bool? markerExistsAtExit;
      final controller = StandaloneEditorController(
        buildInfo: _testBuildInfo(),
        paths: env.paths,
        isQuiet: false,
        windowAdapter: window,
        runtimeCoordinator: runtime,
        enableQuitPolling: false,
        exitProcess: (code) {
          exitCode = code;
          final ackAtExit = env.paths.standaloneQuitAckFile(42424);
          expect(ackAtExit.existsSync(), isTrue);
          final parsed =
              jsonDecode(ackAtExit.readAsStringSync()) as Map<String, Object?>;
          ackStatusAtExit = parsed['status'] as String?;
          markerExistsAtExit = env.paths
              .standaloneInstanceFile(42424)
              .existsSync();
        },
      );
      addTearDown(controller.dispose);

      await controller.initialize(initialFilePath: secretPath.path);

      // Cascaded by 1 live sibling (+28px from centered default).
      expect(window.appliedBounds, isNotNull);
      expect(window.appliedBounds!.left, (1440 - 960) / 2 + 28);
      expect(window.appliedBounds!.top, (900 - 680) / 2 + 28);

      // Vault and Documents directories MUST NOT be created.
      expect(env.paths.vaultDir.existsSync(), isFalse);
      expect(env.docsDir.existsSync(), isFalse);

      // Instance marker exists, is ready, and leaks ZERO user file path/name.
      final markerFile = env.paths.standaloneInstanceFile(42424);
      expect(markerFile.existsSync(), isTrue);
      final rawMarker = markerFile.readAsStringSync();
      expect(rawMarker.contains('ultra_secret_diary'), isFalse);
      expect(rawMarker.contains(secretPath.path), isFalse);
      final markerJson = jsonDecode(rawMarker) as Map<String, Object?>;
      expect(markerJson['pid'], 42424);
      expect(markerJson['identity'], 'blink-dev-test');
      expect(markerJson['dirty'], isFalse);
      expect(markerJson['ready'], isTrue);

      // Simulate dirty edit -> instance marker flips to dirty: true.
      controller.adapter.onDirtyStateChanged(
        controller.currentDocumentId,
        true,
      );
      final dirtyMarker =
          jsonDecode(markerFile.readAsStringSync()) as Map<String, Object?>;
      expect(dirtyMarker['dirty'], isTrue);

      // Write quit-request while dirty (manual save) -> refused!
      env.paths.standaloneQuitRequestFile.writeAsStringSync(
        jsonEncode(<String, Object?>{
          'id': 'req-1',
          'reason': 'update',
          'requestedAt': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      await controller.pollQuitRequestOnce();

      final ackFile = env.paths.standaloneQuitAckFile(42424);
      expect(ackFile.existsSync(), isTrue);
      final refusedAck =
          jsonDecode(ackFile.readAsStringSync()) as Map<String, Object?>;
      expect(refusedAck['id'], 'req-1');
      expect(refusedAck['pid'], 42424);
      expect(refusedAck['status'], 'refused');
      expect(refusedAck['reason'], 'unsaved_changes');
      expect(exitCode, isNull);
      expect(markerFile.existsSync(), isTrue);

      // Mark clean and send a new quit-request -> leaving + cleanup + exit(0)!
      controller.adapter.onDirtyStateChanged(
        controller.currentDocumentId,
        false,
      );
      env.paths.standaloneQuitRequestFile.writeAsStringSync(
        jsonEncode(<String, Object?>{
          'id': 'req-2',
          'reason': 'update',
          'requestedAt': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      await controller.pollQuitRequestOnce();

      final leavingAck =
          jsonDecode(ackFile.readAsStringSync()) as Map<String, Object?>;
      expect(leavingAck['id'], 'req-2');
      expect(leavingAck['status'], 'leaving');
      expect(ackStatusAtExit, 'leaving');
      expect(markerExistsAtExit, isFalse);
      expect(markerFile.existsSync(), isFalse);
      expect(exitCode, 0);
      expect(window.hideToTrayCalled, isFalse);
    });

    test('BLINK_QUIET=1 keeps window hidden, writes ready marker, and honors quit-request', () async {
      final env = _createIsolatedPaths();
      addTearDown(() {
        if (env.root.existsSync()) {
          env.root.deleteSync(recursive: true);
        }
      });

      final mdFile = File('${env.root.path}${Platform.pathSeparator}smoke.md')
        ..writeAsStringSync('# Smoke\n');

      final window = _FakeStandaloneWindowAdapter();
      int? exitCode;
      final runtime = StandaloneRuntimeCoordinator(
        paths: env.paths,
        identity: 'blink-dev-test',
        processId: 51515,
      );
      String? quietAckStatusAtExit;
      bool? quietMarkerExistsAtExit;
      final controller = StandaloneEditorController(
        buildInfo: _testBuildInfo(),
        paths: env.paths,
        isQuiet: true,
        windowAdapter: window,
        runtimeCoordinator: runtime,
        enableQuitPolling: false,
        exitProcess: (code) {
          exitCode = code;
          final ackAtExit = env.paths.standaloneQuitAckFile(51515);
          expect(ackAtExit.existsSync(), isTrue);
          final parsed =
              jsonDecode(ackAtExit.readAsStringSync()) as Map<String, Object?>;
          quietAckStatusAtExit = parsed['status'] as String?;
          quietMarkerExistsAtExit = env.paths
              .standaloneInstanceFile(51515)
              .existsSync();
        },
      );
      addTearDown(controller.dispose);

      await controller.initialize(initialFilePath: mdFile.path);

      expect(window.showAndFocusCalled, isFalse);
      expect(controller.documentState, StandaloneDocumentState.ready);
      expect(env.paths.standaloneInstanceFile(51515).existsSync(), isTrue);
      expect(env.paths.vaultDir.existsSync(), isFalse);
      expect(env.docsDir.existsSync(), isFalse);

      env.paths.standaloneQuitRequestFile.writeAsStringSync(
        jsonEncode(<String, Object?>{'id': 'quiet-quit-1'}),
      );
      await controller.pollQuitRequestOnce();

      expect(exitCode, 0);
      expect(quietAckStatusAtExit, 'leaving');
      expect(quietMarkerExistsAtExit, isFalse);
      expect(env.paths.standaloneInstanceFile(51515).existsSync(), isFalse);
      final ack = jsonDecode(
        env.paths.standaloneQuitAckFile(51515).readAsStringSync(),
      ) as Map<String, Object?>;
      expect(ack['status'], 'leaving');
    });

    test('reads desktop.json read-only for initial theme/mode and persists overrides strictly in standalone/settings.json', () async {
      final env = _createIsolatedPaths();
      addTearDown(() {
        if (env.root.existsSync()) {
          env.root.deleteSync(recursive: true);
        }
      });

      env.paths.desktopSettingsFile.parent.createSync(recursive: true);
      const originalDesktopJson =
          '{\n  "surfaceMode": "sepia",\n  "defaultNoteEditorMode": "source"\n}\n';
      env.paths.desktopSettingsFile.writeAsStringSync(originalDesktopJson);

      final controller = StandaloneEditorController(
        buildInfo: _testBuildInfo(),
        paths: env.paths,
        isQuiet: true,
        windowAdapter: _FakeStandaloneWindowAdapter(),
        enableQuitPolling: false,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(controller.surfaceMode, DesktopSurfacePreference.sepia);
      expect(controller.editorMode, NoteEditorMode.source);
      expect(controller.autoSave, isFalse);

      controller.setSurfaceMode(DesktopSurfacePreference.dark);
      controller.setEditorMode(NoteEditorMode.wysiwyg);
      controller.setAutoSave(true);

      // desktop.json must remain byte-for-byte untouched!
      expect(
        env.paths.desktopSettingsFile.readAsStringSync(),
        originalDesktopJson,
      );
      expect(env.paths.standaloneSettingsFile.existsSync(), isTrue);
      final standaloneJson = jsonDecode(
        env.paths.standaloneSettingsFile.readAsStringSync(),
      ) as Map<String, Object?>;
      expect(standaloneJson['surfaceMode'], 'dark');
      expect(standaloneJson['editorMode'], 'wysiwyg');
      expect(standaloneJson['autoSave'], isTrue);
    });
  });

  group('StandaloneEditorApp widget & shared editor core integration', () {
    testWidgets(
      'supports WYSIWYG + Source (Ctrl+/) + CJK IME guard + / autocomplete + bottom toolbar + Ctrl+S save',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final env = _createIsolatedPaths();
        addTearDown(() {
          if (env.root.existsSync()) {
            env.root.deleteSync(recursive: true);
          }
        });

        final mdFile = File('${env.root.path}${Platform.pathSeparator}demo.md')
          ..writeAsStringSync('# 独立标题\n\n第一段正文');

        final window = _FakeStandaloneWindowAdapter();
        final controller = StandaloneEditorController(
          buildInfo: _testBuildInfo(),
          paths: env.paths,
          isQuiet: false,
          windowAdapter: window,
          enableQuitPolling: false,
        );
        addTearDown(controller.dispose);

        await tester.runAsync(
          () => controller.initialize(initialFilePath: mdFile.path),
        );

        await tester.pumpWidget(StandaloneEditorApp(controller: controller));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('standalone_title_bar')), findsOneWidget);
        expect(find.text('demo.md'), findsOneWidget);
        expect(find.byKey(const Key('standalone_dirty_dot')), findsNothing);
        expect(find.byKey(const Key('blink_markdown_editor')), findsOneWidget);
        expect(find.byKey(const Key('note_editor_toolbar')), findsOneWidget);
        expect(
          tester.getSize(find.byKey(const Key('note_editor_toolbar'))).height,
          40.0,
        );
        expect(find.text('独立标题'), findsOneWidget);
        expect(find.text('第一段正文'), findsOneWidget);

        // Switch to Source mode via Ctrl+/ shortcut.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.slash);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.slash);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(controller.editorMode, NoteEditorMode.source);
        expect(find.byKey(const Key('note_source_input')), findsOneWidget);

        // SPK-02 CJK IME guard: active composing range must not trigger autocomplete or mutate text.
        final sourceField = tester.widget<TextField>(
          find.byKey(const Key('note_source_input')),
        );
        final syntaxCtrl = sourceField.controller! as BlinkSyntaxTextController;
        syntaxCtrl.value = const TextEditingValue(
          text: '# 独立标题\n\n第一段正文 /ins',
          selection: TextSelection.collapsed(offset: 18),
          composing: TextRange(start: 14, end: 18),
        );
        await tester.pump();
        expect(
          find.byKey(const Key('note_autocomplete_overlay')),
          findsNothing,
        );
        expect(controller.isDirty, isFalse);

        // Commit text without composing -> triggers `/` static autocomplete and dirty state.
        syntaxCtrl.value = const TextEditingValue(
          text: '# 独立标题\n\n第一段正文\n/ins',
          selection: TextSelection.collapsed(offset: 18),
          composing: TextRange.empty,
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('note_autocomplete_overlay')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('standalone_dirty_dot')), findsOneWidget);
        expect(find.text('未保存'), findsOneWidget);

        // Edit clean text and save via Ctrl+S (manual save default).
        syntaxCtrl.value = const TextEditingValue(
          text: '# 独立标题\n\n已更新的正文内容',
          selection: TextSelection.collapsed(offset: 16),
          composing: TextRange.empty,
        );
        await tester.pumpAndSettle();
        expect(mdFile.readAsStringSync(), '# 独立标题\n\n第一段正文');

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await drainRealIo(tester, until: () => !controller.isDirty);

        expect(controller.isDirty, isFalse);
        expect(find.byKey(const Key('standalone_dirty_dot')), findsNothing);
        expect(mdFile.readAsStringSync(), '# 独立标题\n\n已更新的正文内容');
        controller.dismissBanner();
        await tester.pump();
      },
    );

    testWidgets(
      'handles empty state, new doc + Save As, Open File, Reveal, and inline error states',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final env = _createIsolatedPaths();
        addTearDown(() {
          if (env.root.existsSync()) {
            env.root.deleteSync(recursive: true);
          }
        });

        final picker = _StubFilePicker();
        final shell = RecordingOsShellLauncher();
        final controller = StandaloneEditorController(
          buildInfo: _testBuildInfo(),
          paths: env.paths,
          isQuiet: false,
          windowAdapter: _FakeStandaloneWindowAdapter(),
          filePicker: picker,
          shellLauncher: shell,
          enableQuitPolling: false,
        );
        addTearDown(controller.dispose);

        await tester.runAsync(() => controller.initialize());
        await tester.pumpWidget(StandaloneEditorApp(controller: controller));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('standalone_empty_state')), findsOneWidget);

        // New untitled document -> edit -> Save As.
        await tester.tap(find.byKey(const Key('standalone_empty_new_button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('blink_markdown_editor')), findsOneWidget);
        expect(find.text('未命名.md'), findsOneWidget);

        controller.setEditorMode(NoteEditorMode.source);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '# 另存为测试\n\n内容',
        );
        await tester.pumpAndSettle();
        expect(controller.isDirty, isTrue);

        final savedAsPath =
            '${env.root.path}${Platform.pathSeparator}saved_as.md';
        picker.nextSavePath = savedAsPath;
        await tester.tap(find.byKey(const Key('standalone_save_button')));
        await drainRealIo(tester, until: () => File(savedAsPath).existsSync());

        expect(File(savedAsPath).readAsStringSync(), '# 另存为测试\n\n内容');
        expect(controller.isDirty, isFalse);
        expect(find.text('saved_as.md'), findsOneWidget);

        // Reveal in Explorer.
        await controller.revealInExplorer();
        expect(shell.revealedPaths, <String>[File(savedAsPath).absolute.path]);

        // Missing file -> inline error state (zero dialogs).
        final missingPath =
            '${env.root.path}${Platform.pathSeparator}does_not_exist.md';
        expect(
          await tester.runAsync(() => controller.openFile(missingPath)),
          isFalse,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('standalone_error_state')), findsOneWidget);
        expect(find.textContaining('找不到该文件'), findsOneWidget);

        // Directory path -> inline error state.
        expect(
          await tester.runAsync(() => controller.openFile(env.root.path)),
          isFalse,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('文件夹'), findsOneWidget);

        // Binary (NUL bytes) -> inline error state.
        final binFile = File('${env.root.path}${Platform.pathSeparator}bin.md')
          ..writeAsBytesSync(<int>[0x23, 0x20, 0x00, 0x01, 0x02]);
        expect(
          await tester.runAsync(() => controller.openFile(binFile.path)),
          isFalse,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('二进制'), findsOneWidget);

        // Invalid UTF-8 -> inline error state.
        final badUtf8 = File(
          '${env.root.path}${Platform.pathSeparator}bad_utf8.md',
        )..writeAsBytesSync(<int>[0xFF, 0xFE, 0x80, 0x81]);
        expect(
          await tester.runAsync(() => controller.openFile(badUtf8.path)),
          isFalse,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('UTF-8'), findsOneWidget);

        // Pick & open a valid file recovers smoothly to ready state.
        final goodFile = File(
          '${env.root.path}${Platform.pathSeparator}good.markdown',
        )..writeAsStringSync('# 恢复正常');
        picker.nextOpenPath = goodFile.path;
        await tester.tap(find.byKey(const Key('standalone_error_open_button')));
        await drainRealIo(
          tester,
          until: () =>
              controller.documentState == StandaloneDocumentState.ready,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('blink_markdown_editor')), findsOneWidget);
        expect(controller.currentContent, '# 恢复正常');
        controller.dismissBanner();
        await tester.pump();
      },
    );

    testWidgets(
      'detects external modification on focus (clean silent reload + dirty 3-way conflict banner)',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final env = _createIsolatedPaths();
        addTearDown(() {
          if (env.root.existsSync()) {
            env.root.deleteSync(recursive: true);
          }
        });

        final mdFile = File('${env.root.path}${Platform.pathSeparator}sync.md')
          ..writeAsStringSync('初始内容');
        final window = _FakeStandaloneWindowAdapter();
        final controller = StandaloneEditorController(
          buildInfo: _testBuildInfo(),
          paths: env.paths,
          isQuiet: false,
          windowAdapter: window,
          enableQuitPolling: false,
        );
        addTearDown(controller.dispose);

        controller.setEditorMode(NoteEditorMode.source);
        await tester.runAsync(
          () => controller.initialize(initialFilePath: mdFile.path),
        );
        await tester.pumpWidget(StandaloneEditorApp(controller: controller));
        await tester.pumpAndSettle();

        // 1. Clean buffer + external write + focus -> silent reload + notice bar.
        mdFile.writeAsStringSync('外部更新版本 1');
        window.emitFocus();
        await drainRealIo(
          tester,
          until: () => controller.currentContent == '外部更新版本 1',
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('editor_external_reload_notice')),
          findsOneWidget,
        );

        // 2. Dirty buffer + external write + focus -> conflict banner with Diff / Keep Mine / Load Disk.
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '本地未保存修改',
        );
        await tester.pumpAndSettle();
        expect(controller.isDirty, isTrue);

        mdFile.writeAsStringSync('外部冲突版本 2');
        window.emitFocus();
        await drainRealIo(
          tester,
          until: () => controller.editorCoreController.hasExternalConflict,
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('external_modify_conflict_banner')),
          findsOneWidget,
        );

        // Open Diff compare dialog and verify it renders cleanly, then dismiss.
        await tester.tap(
          find.byKey(const Key('external_modify_compare_button')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('external_modify_compare_dialog')),
          findsOneWidget,
        );
        await tester.tap(find.text('暂不处理'));
        await tester.pumpAndSettle();

        // Choose "保留我的版本" -> writes external version to sibling conflict copy & local to target.
        await tester.tap(
          find.byKey(const Key('external_modify_keep_mine_button')),
        );
        await drainRealIo(
          tester,
          until: () =>
              !controller.isDirty &&
              !controller.editorCoreController.hasExternalConflict,
        );
        await tester.pumpAndSettle();

        expect(mdFile.readAsStringSync(), '本地未保存修改');
        final conflictCopies = env.root
            .listSync()
            .whereType<File>()
            .where((f) => f.path.contains('冲突副本'))
            .toList();
        expect(conflictCopies, hasLength(1));
        expect(conflictCopies.first.readAsStringSync(), '外部冲突版本 2');

        // 3. Another dirty conflict -> choose "采用外部版本" -> reloads disk version.
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '待放弃的本地修改',
        );
        await tester.pumpAndSettle();
        mdFile.writeAsStringSync('最终磁盘版本 3');
        window.emitFocus();
        await drainRealIo(
          tester,
          until: () => controller.editorCoreController.hasExternalConflict,
        );
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const Key('external_modify_adopt_external_button')),
        );
        await drainRealIo(
          tester,
          until: () =>
              !controller.isDirty && controller.currentContent == '最终磁盘版本 3',
        );
        await tester.pumpAndSettle();
        expect(controller.currentContent, '最终磁盘版本 3');
        controller.dismissBanner();
        await tester.pump();
      },
    );

    testWidgets(
      'unsaved-changes close guard supports Cancel, Discard, and Save & Close without hiding to tray',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final env = _createIsolatedPaths();
        addTearDown(() {
          if (env.root.existsSync()) {
            env.root.deleteSync(recursive: true);
          }
        });

        final mdFile = File('${env.root.path}${Platform.pathSeparator}close.md')
          ..writeAsStringSync('原始内容');

        // Case A: Cancel then Discard.
        final windowA = _FakeStandaloneWindowAdapter();
        int? exitCodeA;
        final controllerA = StandaloneEditorController(
          buildInfo: _testBuildInfo(),
          paths: env.paths,
          isQuiet: false,
          windowAdapter: windowA,
          enableQuitPolling: false,
          exitProcess: (code) => exitCodeA = code,
        );
        addTearDown(controllerA.dispose);
        controllerA.setEditorMode(NoteEditorMode.source);
        await tester.runAsync(
          () => controllerA.initialize(initialFilePath: mdFile.path),
        );

        await tester.pumpWidget(StandaloneEditorApp(controller: controllerA));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '未保存草稿 A',
        );
        await tester.pumpAndSettle();

        // Click custom close button -> unsaved dialog appears.
        await tester.tap(find.byKey(const Key('window_close_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('standalone_unsaved_dialog')),
          findsOneWidget,
        );

        // Cancel -> stays open, no exit.
        await tester.tap(find.byKey(const Key('standalone_unsaved_cancel')));
        await tester.pumpAndSettle();
        expect(exitCodeA, isNull);
        expect(mdFile.readAsStringSync(), '原始内容');

        // Close again -> Discard -> exits with 0 without writing edits, saves window.json.
        windowA.triggerCloseRequest();
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('standalone_unsaved_discard')));
        await drainRealIo(tester, until: () => exitCodeA != null);
        expect(exitCodeA, 0);
        expect(windowA.hideToTrayCalled, isFalse);
        expect(mdFile.readAsStringSync(), '原始内容');
        expect(env.paths.standaloneWindowFile.existsSync(), isTrue);

        // Case B: Save & Close -> writes edits and exits with 0.
        final windowB = _FakeStandaloneWindowAdapter();
        int? exitCodeB;
        final controllerB = StandaloneEditorController(
          buildInfo: _testBuildInfo(),
          paths: env.paths,
          isQuiet: false,
          windowAdapter: windowB,
          enableQuitPolling: false,
          exitProcess: (code) => exitCodeB = code,
        );
        addTearDown(controllerB.dispose);
        controllerB.setEditorMode(NoteEditorMode.source);
        await tester.runAsync(
          () => controllerB.initialize(initialFilePath: mdFile.path),
        );

        await tester.pumpWidget(StandaloneEditorApp(controller: controllerB));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '保存并关闭的内容 B',
        );
        await tester.pumpAndSettle();

        windowB.triggerCloseRequest();
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('standalone_unsaved_save')));
        await drainRealIo(tester, until: () => exitCodeB != null);
        expect(exitCodeB, 0);
        expect(windowB.hideToTrayCalled, isFalse);
        expect(mdFile.readAsStringSync(), '保存并关闭的内容 B');
        controllerA.dismissBanner();
        controllerB.dismissBanner();
        await tester.pump();
      },
    );

    testWidgets(
      'autoSave on untitled document stays dirty without spawning Save As; Ctrl+S on clean untitled opens Save As and preserves editor state',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final env = _createIsolatedPaths();
        addTearDown(() {
          if (env.root.existsSync()) {
            env.root.deleteSync(recursive: true);
          }
        });

        final picker = _StubFilePicker();
        final controller = StandaloneEditorController(
          buildInfo: _testBuildInfo(),
          paths: env.paths,
          isQuiet: false,
          windowAdapter: _FakeStandaloneWindowAdapter(),
          filePicker: picker,
          enableQuitPolling: false,
        );
        addTearDown(controller.dispose);

        await tester.runAsync(() => controller.initialize());
        controller.setAutoSave(true);
        controller.setEditorMode(NoteEditorMode.source);
        await controller.createNewDocument();
        controller.dismissBanner();

        await tester.pumpWidget(StandaloneEditorApp(controller: controller));
        await tester.pumpAndSettle();

        // 1. Clean untitled doc + focus inside editor -> Ctrl+S opens Save As
        //    and preserves Save As banner (not overwritten by generic saved banner).
        await tester.tap(find.byKey(const Key('note_source_input')));
        await tester.pump();
        final cleanSaveTarget =
            '${env.root.path}${Platform.pathSeparator}clean_untitled.md';
        picker.nextSavePath = cleanSaveTarget;

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await drainRealIo(
          tester,
          until: () => File(cleanSaveTarget).existsSync(),
        );

        expect(picker.saveCallCount, 1);
        expect(controller.filePath, File(cleanSaveTarget).absolute.path);
        expect(controller.bannerMessage, '已另存为 clean_untitled.md。');

        // 2. New untitled doc with autoSave = true: typing must NOT trigger OS
        //    Save As dialog after debounce; document stays dirty until explicit Save.
        await controller.createNewDocument();
        await tester.pumpAndSettle();
        final saveCallsBeforeEdit = picker.saveCallCount;
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          'hello world',
        );
        await tester.pump(const Duration(seconds: 2));
        expect(picker.saveCallCount, saveCallsBeforeEdit);
        expect(controller.isDirty, isTrue);

        // Place caret at interior offset 5 and invoke Save As -> documentId stays
        // stable and caret offset is preserved (not reset to EOF).
        final sourceField = tester.widget<TextField>(
          find.byKey(const Key('note_source_input')),
        );
        sourceField.controller!.selection = const TextSelection.collapsed(
          offset: 5,
        );
        await tester.pump();

        final docIdBeforeSaveAs = controller.currentDocumentId;
        final interiorTarget =
            '${env.root.path}${Platform.pathSeparator}preserved_caret.md';
        picker.nextSavePath = interiorTarget;
        final saved = await tester.runAsync(() => controller.saveAs());
        await tester.pumpAndSettle();

        expect(saved, isTrue);
        expect(controller.currentDocumentId, docIdBeforeSaveAs);
        expect(controller.isDirty, isFalse);
        expect(File(interiorTarget).readAsStringSync(), 'hello world');
        final sourceAfter = tester.widget<TextField>(
          find.byKey(const Key('note_source_input')),
        );
        expect(sourceAfter.controller!.selection.baseOffset, 5);
        controller.dismissBanner();
        await tester.pump();
      },
    );

    testWidgets('title bar long filename expands beyond 50% at 560px min width', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(560, 420);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final env = _createIsolatedPaths();
      addTearDown(() {
        if (env.root.existsSync()) {
          env.root.deleteSync(recursive: true);
        }
      });

      final longFile = File(
        '${env.root.path}${Platform.pathSeparator}very_long_standalone_markdown_document_name_for_title_bar_test.md',
      )..writeAsStringSync('# Long Title');

      final controller = StandaloneEditorController(
        buildInfo: _testBuildInfo(),
        paths: env.paths,
        isQuiet: false,
        windowAdapter: _FakeStandaloneWindowAdapter(),
        enableQuitPolling: false,
      );
      addTearDown(controller.dispose);
      await tester.runAsync(
        () => controller.initialize(initialFilePath: longFile.path),
      );

      await tester.pumpWidget(StandaloneEditorApp(controller: controller));
      await tester.pumpAndSettle();

      final nameWidth = tester
          .getSize(find.byKey(const Key('standalone_title_filename')))
          .width;
      expect(nameWidth, greaterThan(200.0));
    });
  });

  group('Standalone review regression guards (stale quit, re-entrancy, paths & raw bytes)', () {
    test('ignores stale quit-request.json left from before startup', () async {
      final env = _createIsolatedPaths();
      addTearDown(() {
        if (env.root.existsSync()) {
          env.root.deleteSync(recursive: true);
        }
      });

      final now = DateTime.utc(2026, 12, 11, 12, 0, 0);
      final staleTime = now.subtract(const Duration(minutes: 2));

      env.paths.standaloneRuntimeDir.createSync(recursive: true);
      env.paths.standaloneQuitRequestFile.writeAsStringSync(
        jsonEncode(<String, Object?>{
          'id': 'stale-req-1',
          'reason': 'aborted_update',
          'requestedAt': staleTime.toIso8601String(),
        }),
      );

      int? exitCode;
      final runtime = StandaloneRuntimeCoordinator(
        paths: env.paths,
        identity: 'blink-dev-test',
        processId: 61616,
        nowUtc: () => now,
      );
      final controller = StandaloneEditorController(
        buildInfo: _testBuildInfo(),
        paths: env.paths,
        isQuiet: true,
        windowAdapter: _FakeStandaloneWindowAdapter(),
        runtimeCoordinator: runtime,
        enableQuitPolling: false,
        nowUtc: () => now,
        exitProcess: (code) => exitCode = code,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      await controller.pollQuitRequestOnce();

      // Stale request is ignored: no ack, no exit, marker stays ready.
      expect(exitCode, isNull);
      expect(env.paths.standaloneQuitAckFile(61616).existsSync(), isFalse);
      expect(env.paths.standaloneInstanceFile(61616).existsSync(), isTrue);

      // Fresh request after startup is honored cleanly.
      env.paths.standaloneQuitRequestFile.writeAsStringSync(
        jsonEncode(<String, Object?>{
          'id': 'fresh-req-2',
          'reason': 'update',
          'requestedAt': now.toIso8601String(),
        }),
      );
      await controller.pollQuitRequestOnce();
      expect(exitCode, 0);
      expect(env.paths.standaloneInstanceFile(61616).existsSync(), isFalse);
      final ack = jsonDecode(
        env.paths.standaloneQuitAckFile(61616).readAsStringSync(),
      ) as Map<String, Object?>;
      expect(ack['id'], 'fresh-req-2');
      expect(ack['status'], 'leaving');
    });

    test('blocks overlapping file dialogs/prompts and refuses quit while in flight', () async {
      final env = _createIsolatedPaths();
      addTearDown(() {
        if (env.root.existsSync()) {
          env.root.deleteSync(recursive: true);
        }
      });

      final picker = _StubFilePicker();
      final pendingSave = Completer<String?>();
      picker.pendingSaveCompleter = pendingSave;

      int? exitCode;
      final runtime = StandaloneRuntimeCoordinator(
        paths: env.paths,
        identity: 'blink-dev-test',
        processId: 71717,
      );
      final controller = StandaloneEditorController(
        buildInfo: _testBuildInfo(),
        paths: env.paths,
        isQuiet: true,
        windowAdapter: _FakeStandaloneWindowAdapter(),
        filePicker: picker,
        runtimeCoordinator: runtime,
        enableQuitPolling: false,
        exitProcess: (code) => exitCode = code,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      await controller.createNewDocument();

      // Start Save As -> in-flight dialog blocks duplicate Save As and refuses quit.
      final firstSave = controller.saveAs();
      final secondSave = await controller.saveAs();
      expect(secondSave, isFalse);
      expect(picker.saveCallCount, 1);

      env.paths.standaloneQuitRequestFile.writeAsStringSync(
        jsonEncode(<String, Object?>{
          'id': 'quit-during-dialog',
          'requestedAt': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      await controller.pollQuitRequestOnce();
      expect(exitCode, isNull);
      final ack = jsonDecode(
        env.paths.standaloneQuitAckFile(71717).readAsStringSync(),
      ) as Map<String, Object?>;
      expect(ack['status'], 'refused');
      expect(ack['reason'], 'unsaved_changes');

      pendingSave.complete(null);
      expect(await firstSave, isFalse);
    });

    test('normalizes .. path segments and preserves raw non-UTF-8 bytes in conflict copy', () async {
      final env = _createIsolatedPaths();
      addTearDown(() {
        if (env.root.existsSync()) {
          env.root.deleteSync(recursive: true);
        }
      });

      final subDir = Directory('${env.root.path}${Platform.pathSeparator}sub')
        ..createSync(recursive: true);
      final mdFile = File('${env.root.path}${Platform.pathSeparator}note.md')
        ..writeAsStringSync('initial text');
      final dotDotPath =
          '${subDir.path}${Platform.pathSeparator}..${Platform.pathSeparator}note.md';

      final controller = StandaloneEditorController(
        buildInfo: _testBuildInfo(),
        paths: env.paths,
        isQuiet: true,
        windowAdapter: _FakeStandaloneWindowAdapter(),
        enableQuitPolling: false,
      );
      addTearDown(controller.dispose);

      await controller.initialize(initialFilePath: dotDotPath);
      expect(controller.documentState, StandaloneDocumentState.ready);
      expect(controller.filePath, isNotNull);
      expect(controller.filePath!.contains('..'), isFalse);

      // Externally replace file with raw non-UTF-8 bytes and resolve Keep Mine.
      final rawExternalBytes = <int>[0x80, 0xFF, 0xFE, 0x41, 0x42];
      mdFile.writeAsBytesSync(rawExternalBytes);

      final resolved = await controller.adapter.resolveConflictKeepMine(
        documentId: controller.currentDocumentId,
        localContent: 'my local edits',
        externalDiskText: '',
      );
      expect(resolved.resolved, isTrue);
      expect(mdFile.readAsStringSync(), 'my local edits');

      final conflictCopies = env.root
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('冲突副本'))
          .toList();
      expect(conflictCopies, hasLength(1));
      expect(conflictCopies.first.readAsBytesSync(), rawExternalBytes);
    });
  });
}
