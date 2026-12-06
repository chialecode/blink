import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/ui/file_explorer_sidebar.dart';

import 'test_helpers.dart';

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

class _NoopFilePicker implements BlinkFilePicker {
  @override
  Future<String?> pickDirectory({String? title}) async => null;

  @override
  Future<String?> pickFileToOpen({String? title}) async => null;

  @override
  Future<String?> pickFileToSave({
    String? title,
    String? suggestedFileName,
  }) async => null;
}

class _DragTestFixture {
  _DragTestFixture({
    required this.tempRoot,
    required this.lifecycle,
    required this.workspace,
  });

  final Directory tempRoot;
  final DesktopLifecycleController lifecycle;
  final BlinkWorkspaceController workspace;

  FileVault get fileVault => workspace.fileVault!;

  static Future<_DragTestFixture> create() async {
    final tempRoot = Directory.systemTemp.createTempSync(
      'blink_tree_drag_slop_',
    );
    final dataRoot = Directory('${tempRoot.path}${Platform.pathSeparator}data')
      ..createSync(recursive: true);
    final paths = BlinkPaths(dataRoot: dataRoot);
    paths.defaultVaultDir.createSync(recursive: true);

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

    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: _NoopFilePicker(),
      shellLauncher: RecordingOsShellLauncher(),
      enableMirrorExporter: false,
      isMobilePlatformOverride: false,
    );
    await workspace.initialize();

    return _DragTestFixture(
      tempRoot: tempRoot,
      lifecycle: lifecycle,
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
  group('File tree drag-start distance threshold', () {
    testWidgets(
      'small mouse jitter during clicks and rapid double-clicks on root and nested folders never starts a drag or moves folders',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_DragTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.writer.writeString('父文件夹/子文件夹/笔记.md', '# 子笔记');
          await fv.writer.writeString('父文件夹/兄弟文件夹/说明.md', '# 兄弟');
          await fv.writer.writeString('归档/旧笔记.md', '# 旧笔记');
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

        final explorer = fixture.workspace.fileWorkspace.explorer;
        expect(explorer.expandedFolders.contains('父文件夹'), isFalse);

        // 1. Rapid double-click with 4px + 6px mouse jitter on a root folder:
        //    click #1 expands, click #2 collapses, zero drag feedback, no move.
        final rootFolderFinder = find.byKey(const Key('file_tree_row_父文件夹'));
        final rootClick1 = await tester.startGesture(
          tester.getCenter(rootFolderFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await rootClick1.moveBy(const Offset(4, 2)); // ~4.47px < 10px
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹')),
          findsNothing,
        );
        await rootClick1.up();
        await tester.pump(const Duration(milliseconds: 30));
        expect(explorer.expandedFolders.contains('父文件夹'), isTrue);

        final rootClick2 = await tester.startGesture(
          tester.getCenter(rootFolderFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await rootClick2.moveBy(const Offset(-5, 3)); // ~5.83px < 10px
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹')),
          findsNothing,
        );
        await rootClick2.up();
        await tester.pumpAndSettle();
        expect(explorer.expandedFolders.contains('父文件夹'), isFalse);

        // 2. Chevron click with 6px jitter still toggles without dragging.
        final chevronFinder = find.byKey(
          const Key('file_tree_folder_chevron_父文件夹'),
        );
        final chevronClick = await tester.startGesture(
          tester.getCenter(chevronFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await chevronClick.moveBy(const Offset(6, 0));
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹')),
          findsNothing,
        );
        await chevronClick.up();
        await tester.pumpAndSettle();
        expect(explorer.expandedFolders.contains('父文件夹'), isTrue);

        // 3. Rapid double-click with mouse jitter (5px, 7.8px, and 9px) on a
        //    NESTED subfolder must never yank it to root or sibling folder.
        final nestedFinder = find.byKey(const Key('file_tree_row_父文件夹/子文件夹'));
        expect(nestedFinder, findsOneWidget);
        expect(explorer.expandedFolders.contains('父文件夹/子文件夹'), isFalse);

        final nestedClick1 = await tester.startGesture(
          tester.getCenter(nestedFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await nestedClick1.moveBy(const Offset(3, 4)); // 5.0px < 10px
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹/子文件夹')),
          findsNothing,
        );
        await nestedClick1.up();
        await tester.pump(const Duration(milliseconds: 25));
        expect(explorer.expandedFolders.contains('父文件夹/子文件夹'), isTrue);

        final nestedClick2 = await tester.startGesture(
          tester.getCenter(nestedFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await nestedClick2.moveBy(const Offset(-5, 6)); // ~7.81px < 10px
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹/子文件夹')),
          findsNothing,
        );
        await nestedClick2.up();
        await tester.pump(const Duration(milliseconds: 25));
        expect(explorer.expandedFolders.contains('父文件夹/子文件夹'), isFalse);

        // Jitter right below kFileTreeDragStartSlop (9.0px < 10.0px).
        final nearSlopClick = await tester.startGesture(
          tester.getCenter(nestedFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await nearSlopClick.moveBy(const Offset(kFileTreeDragStartSlop - 1, 0));
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹/子文件夹')),
          findsNothing,
        );
        await nearSlopClick.up();
        await drainRealIo(tester);
        expect(explorer.expandedFolders.contains('父文件夹/子文件夹'), isTrue);

        // Verify nothing was accidentally moved on disk.
        expect(
          File(fixture.fileVault.layout.absolutePathOf('父文件夹/子文件夹/笔记.md'))
              .existsSync(),
          isTrue,
        );
        expect(
          Directory(fixture.fileVault.layout.absolutePathOf('子文件夹'))
              .existsSync(),
          isFalse,
        );
        expect(
          Directory(fixture.fileVault.layout.absolutePathOf('归档/父文件夹'))
              .existsSync(),
          isFalse,
        );
        expect(
          Directory(fixture.fileVault.layout.absolutePathOf('父文件夹/兄弟文件夹/子文件夹'))
              .existsSync(),
          isFalse,
        );
      },
    );

    testWidgets(
      'intentional mouse drag (>= 16px) starts immediately without delay and moves files/folders to target folders or vault root',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_DragTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.writer.writeString('父文件夹/子文件夹/笔记.md', '# 子笔记');
          await fv.writer.writeString('父文件夹/待移动.md', '# 待移动');
          await fv.writer.writeString('目标文件夹/保留.md', '# 保留');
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

        final explorer = fixture.workspace.fileWorkspace.explorer;
        explorer.expandFolder('父文件夹');
        await tester.pumpAndSettle();
        expect(explorer.expandedFolders.contains('目标文件夹'), isFalse);

        // 1. Intentional drag of a file starts immediately once distance >= slop
        //    (no long-press wait), triggers 600ms hover auto-expand, and moves file.
        final fileFinder = find.byKey(const Key('file_tree_row_父文件夹/待移动.md'));
        final targetFinder = find.byKey(const Key('file_tree_row_目标文件夹'));

        final fileDrag = await tester.startGesture(
          tester.getCenter(fileFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await fileDrag.moveBy(const Offset(16, 0));
        await tester.pump(); // Zero artificial time delay!
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹/待移动.md')),
          findsOneWidget,
        );

        await fileDrag.moveTo(tester.getCenter(targetFinder));
        await tester.pump(const Duration(milliseconds: 650));
        expect(explorer.expandedFolders.contains('目标文件夹'), isTrue);
        await fileDrag.up();

        await pumpUntil(
          tester,
          () =>
              File(fixture.fileVault.layout.absolutePathOf('目标文件夹/待移动.md'))
                  .existsSync() &&
              !File(fixture.fileVault.layout.absolutePathOf('父文件夹/待移动.md'))
                  .existsSync() &&
              find
                  .byKey(const Key('file_tree_row_目标文件夹/待移动.md'))
                  .evaluate()
                  .isNotEmpty &&
              find
                  .byKey(const Key('file_tree_row_父文件夹/待移动.md'))
                  .evaluate()
                  .isEmpty,
          timeout: const Duration(seconds: 10),
        );
        expect(
          File(fixture.fileVault.layout.absolutePathOf('目标文件夹/待移动.md'))
              .existsSync(),
          isTrue,
          reason:
              'banner=${fixture.workspace.bannerMessage}, '
              'visible=${explorer.visibleNodes.map((n) => n.osRelPath).toList()}',
        );
        expect(
          File(fixture.fileVault.layout.absolutePathOf('父文件夹/待移动.md'))
              .existsSync(),
          isFalse,
        );

        // 2. Intentional drag of a nested folder into another folder succeeds.
        final subfolderFinder = find.byKey(
          const Key('file_tree_row_父文件夹/子文件夹'),
        );
        final folderDrag = await tester.startGesture(
          tester.getCenter(subfolderFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await folderDrag.moveBy(const Offset(16, 0));
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹/子文件夹')),
          findsOneWidget,
        );
        await folderDrag.moveTo(tester.getCenter(targetFinder));
        await tester.pump();
        await folderDrag.up();

        await pumpUntil(
          tester,
          () =>
              File(fixture.fileVault.layout.absolutePathOf('目标文件夹/子文件夹/笔记.md'))
                  .existsSync() &&
              !Directory(fixture.fileVault.layout.absolutePathOf('父文件夹/子文件夹'))
                  .existsSync() &&
              find
                  .byKey(const Key('file_tree_row_目标文件夹/子文件夹'))
                  .evaluate()
                  .isNotEmpty &&
              find
                  .byKey(const Key('file_tree_row_父文件夹/子文件夹'))
                  .evaluate()
                  .isEmpty,
          timeout: const Duration(seconds: 10),
        );
        expect(
          Directory(fixture.fileVault.layout.absolutePathOf('父文件夹/子文件夹'))
              .existsSync(),
          isFalse,
        );

        // 3. Intentional drag of a nested folder to empty root drop area moves
        //    it cleanly to vault root.
        final movedSubfolderFinder = find.byKey(
          const Key('file_tree_row_目标文件夹/子文件夹'),
        );
        expect(movedSubfolderFinder, findsOneWidget);
        final rootDropArea = find.byKey(const Key('explorer_root_drop_target'));
        final rootDropPoint =
            tester.getRect(rootDropArea).bottomCenter - const Offset(0, 24);

        final rootDrag = await tester.startGesture(
          tester.getCenter(movedSubfolderFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await rootDrag.moveBy(const Offset(0, 16));
        await tester.pump();
        await rootDrag.moveTo(rootDropPoint);
        await tester.pump();
        await rootDrag.up();

        await pumpUntil(
          tester,
          () =>
              File(fixture.fileVault.layout.absolutePathOf('子文件夹/笔记.md'))
                  .existsSync() &&
              !Directory(fixture.fileVault.layout.absolutePathOf('目标文件夹/子文件夹'))
                  .existsSync() &&
              find.byKey(const Key('file_tree_row_子文件夹')).evaluate().isNotEmpty,
          timeout: const Duration(seconds: 10),
        );
        expect(
          File(fixture.fileVault.layout.absolutePathOf('子文件夹/笔记.md'))
              .existsSync(),
          isTrue,
        );
        expect(
          Directory(fixture.fileVault.layout.absolutePathOf('目标文件夹/子文件夹'))
              .existsSync(),
          isFalse,
        );
      },
    );

    testWidgets(
      'dropping a nested folder onto itself, its current parent, or its descendant is a no-op and does not fall through to root',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_DragTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.writer.writeString('父文件夹/子文件夹/孙文件夹/叶子.md', '# 叶子');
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

        final explorer = fixture.workspace.fileWorkspace.explorer;
        explorer.expandFolder('父文件夹');
        explorer.expandFolder('父文件夹/子文件夹');
        await tester.pumpAndSettle();

        final parentFinder = find.byKey(const Key('file_tree_row_父文件夹'));
        final subFinder = find.byKey(const Key('file_tree_row_父文件夹/子文件夹'));
        final grandChildFinder = find.byKey(
          const Key('file_tree_row_父文件夹/子文件夹/孙文件夹'),
        );

        // Self-drop (drag 16px horizontally inside own row and release).
        final selfDrag = await tester.startGesture(
          tester.getCenter(subFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await selfDrag.moveBy(const Offset(16, 0));
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹/子文件夹')),
          findsOneWidget,
        );
        await selfDrag.up();
        await drainRealIo(tester);

        // Current-parent drop.
        final parentDrag = await tester.startGesture(
          tester.getCenter(subFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await parentDrag.moveTo(tester.getCenter(parentFinder));
        await tester.pump();
        await parentDrag.up();
        await drainRealIo(tester);

        // Ancestor-into-descendant drop.
        final descendantDrag = await tester.startGesture(
          tester.getCenter(subFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryButton,
        );
        await descendantDrag.moveTo(tester.getCenter(grandChildFinder));
        await tester.pump();
        await descendantDrag.up();
        await drainRealIo(tester);

        expect(
          File(fixture.fileVault.layout.absolutePathOf('父文件夹/子文件夹/孙文件夹/叶子.md'))
              .existsSync(),
          isTrue,
        );
        expect(
          Directory(fixture.fileVault.layout.absolutePathOf('子文件夹'))
              .existsSync(),
          isFalse,
        );
      },
    );

    testWidgets(
      'right-click with jitter or movement never starts a drag or moves tree items',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_DragTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.writer.writeString('父文件夹/子文件夹/笔记.md', '# 笔记');
          await fv.writer.writeString('归档/旧.md', '# 旧');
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

        final explorer = fixture.workspace.fileWorkspace.explorer;
        explorer.expandFolder('父文件夹');
        await tester.pumpAndSettle();

        final subFinder = find.byKey(const Key('file_tree_row_父文件夹/子文件夹'));
        final archiveFinder = find.byKey(const Key('file_tree_row_归档'));

        final rightGesture = await tester.startGesture(
          tester.getCenter(subFinder),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await rightGesture.moveBy(const Offset(6, 4));
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹/子文件夹')),
          findsNothing,
        );

        // Even dragging well past dragStartSlop with secondary button must not drag.
        await rightGesture.moveTo(tester.getCenter(archiveFinder));
        await tester.pump();
        expect(
          find.byKey(const Key('file_tree_drag_feedback_父文件夹/子文件夹')),
          findsNothing,
        );
        await rightGesture.up();
        await drainRealIo(tester);

        // Context menu opened on secondary down, and folder stayed in place.
        expect(find.byKey(const Key('tree_ctx_rename')), findsOneWidget);
        expect(
          File(fixture.fileVault.layout.absolutePathOf('父文件夹/子文件夹/笔记.md'))
              .existsSync(),
          isTrue,
        );
        expect(
          Directory(fixture.fileVault.layout.absolutePathOf('归档/子文件夹'))
              .existsSync(),
          isFalse,
        );
        expect(
          Directory(fixture.fileVault.layout.absolutePathOf('子文件夹'))
              .existsSync(),
          isFalse,
        );
      },
    );
  });
}
