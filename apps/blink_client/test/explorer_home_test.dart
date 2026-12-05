import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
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

class _FakeFilePicker implements BlinkFilePicker {
  String? nextOpenPath;

  @override
  Future<String?> pickDirectory({String? title}) async => null;

  @override
  Future<String?> pickFileToOpen({String? title}) async => nextOpenPath;

  @override
  Future<String?> pickFileToSave({
    String? title,
    String? suggestedFileName,
  }) async => null;
}

class _ExplorerTestFixture {
  _ExplorerTestFixture({
    required this.tempRoot,
    required this.paths,
    required this.lifecycle,
    required this.shellLauncher,
    required this.filePicker,
    required this.workspace,
  });

  final Directory tempRoot;
  final BlinkPaths paths;
  final DesktopLifecycleController lifecycle;
  final RecordingOsShellLauncher shellLauncher;
  final _FakeFilePicker filePicker;
  final BlinkWorkspaceController workspace;

  FileVault get fileVault => workspace.fileVault!;

  static Future<_ExplorerTestFixture> create({
    BlinkNavDestination? initialDestination,
    SettingsCategory initialSettingsCategory = SettingsCategory.general,
    bool createLegacyFormat1 = false,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_explorer_73_');
    final dataRoot = Directory('${tempRoot.path}${Platform.pathSeparator}data')
      ..createSync(recursive: true);
    final paths = BlinkPaths(dataRoot: dataRoot);
    final vaultDir = paths.defaultVaultDir..createSync(recursive: true);

    if (createLegacyFormat1) {
      final legacyVault = await VaultManager.open(
        VaultConfig(vaultDir: vaultDir, expectedChannel: BlinkChannel.blinkDev),
      );
      await legacyVault.raw.createEntry(bodyMd: '旧版格式小记内容');
      await legacyVault.close();
    }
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
    final filePicker = _FakeFilePicker();
    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: filePicker,
      shellLauncher: shellLauncher,
      initialDestination: initialDestination,
      initialSettingsCategory: initialSettingsCategory,
      enableMirrorExporter: false,
      isMobilePlatformOverride: false,
    );
    await workspace.initialize();

    return _ExplorerTestFixture(
      tempRoot: tempRoot,
      paths: paths,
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

Future<void> _drainIo(
  WidgetTester tester, {
  int maxRounds = 50,
  bool Function()? until,
}) async {
  for (var i = 0; i < maxRounds; i++) {
    await tester.pump();
    if (until != null && until()) {
      break;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  await tester.pumpAndSettle();
}

void main() {
  const forbiddenJargon = <String>[
    '采集流',
    'BFM',
    '内生柔性待办',
    '单文件夹便携库',
    '开放镜像',
    'VACUUM INTO',
    'FTS5',
  ];

  void expectNoForbiddenJargon(WidgetTester tester, String screenLabel) {
    final texts = tester
        .widgetList<Text>(find.byType(Text))
        .map((w) => w.data ?? w.textSpan?.toPlainText() ?? '')
        .join('\n');
    for (final term in forbiddenJargon) {
      expect(
        texts,
        isNot(contains(term)),
        reason: 'Forbidden UI jargon "$term" leaked on $screenLabel',
      );
    }
  }

  group('M5 #73 Desktop Explorer Home, File Ops & Quick Capture', () {
    testWidgets(
      'fresh vault opens format 2 on Explorer home with rail order 文件→小记→笔记→待办→媒体→设置; format 1 stays readable with requiresMigration',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        expect(
          fixture!.workspace.storageFormat,
          VaultStorageFormat.format2FileNative,
        );
        expect(fixture.workspace.isFileNativeMode, isTrue);
        expect(fixture.workspace.requiresMigration, isFalse);
        expect(fixture.workspace.destination, BlinkNavDestination.explorer);

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('file_explorer_sidebar')), findsOneWidget);
        expect(find.byKey(const Key('file_tab_workbench')), findsOneWidget);

        // Verify exact vertical order of desktop left rail items.
        final yExplorer = tester
            .getTopLeft(find.byKey(const Key('nav_explorer')))
            .dy;
        final yMemos = tester.getTopLeft(find.byKey(const Key('nav_memos'))).dy;
        final yNotes = tester.getTopLeft(find.byKey(const Key('nav_notes'))).dy;
        final yTasks = tester.getTopLeft(find.byKey(const Key('nav_tasks'))).dy;
        final yMedia = tester.getTopLeft(find.byKey(const Key('nav_files'))).dy;
        final ySettings = tester
            .getTopLeft(find.byKey(const Key('nav_settings')))
            .dy;
        expect(yExplorer, lessThan(yMemos));
        expect(yMemos, lessThan(yNotes));
        expect(yNotes, lessThan(yTasks));
        expect(yTasks, lessThan(yMedia));
        expect(yMedia, lessThan(ySettings));

        expectNoForbiddenJargon(tester, 'explorer');

        // Format 1 compatibility: existing format 1 vault stays usable & flags requiresMigration.
        final legacyFixture = await tester.runAsync(
          () => _ExplorerTestFixture.create(createLegacyFormat1: true),
        );
        addTearDown(() async {
          await tester.runAsync(legacyFixture!.dispose);
        });
        expect(
          legacyFixture!.workspace.storageFormat,
          VaultStorageFormat.legacyFormat1,
        );
        expect(legacyFixture.workspace.isLegacyFormat1, isTrue);
        expect(legacyFixture.workspace.requiresMigration, isTrue);
        expect(legacyFixture.workspace.totalMemoCount, 1);
      },
    );

    testWidgets(
      'virtualized lazy tree uses SliverFixedExtentList(28.0), sorts folders-first, hides .md/.blink/vault.json/dotfiles, blocks nested vaults, and collapses all',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.writer.writeString('项目/方案.md', '# 项目方案\n\n细节');
          await fv.writer.writeString('项目/子目录/深层笔记.md', '# 深层');
          await fv.writer.writeString('根笔记.md', '# 根笔记');
          await fv.writer.writeString('说明.txt', '纯文本内容');
          await File(fv.layout.absolutePathOf('.hidden.md'))
              .writeAsString('dot');
          // Nested vault with its own valid format 2 vault.json (INV-06).
          final nestedDir = Directory(fv.layout.absolutePathOf('嵌套库'))
            ..createSync(recursive: true);
          File('${nestedDir.path}${Platform.pathSeparator}vault.json')
              .writeAsStringSync(
                '{"format_version":2,"vault_id":"01950000-0000-7000-8000-000000000099",'
                '"channel":"blink-dev","created_at_utc":"2026-12-05T00:00:00Z",'
                '"created_by_device_id":"nested-dev"}',
              );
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

        // SPK-FV-02: SliverFixedExtentList with 28.0 extent.
        final sliverList = tester.widget<SliverFixedExtentList>(
          find.byType(SliverFixedExtentList),
        );
        expect(sliverList.itemExtent, kFileTreeRowExtent);
        expect(sliverList.itemExtent, 28.0);

        final explorer = fixture.workspace.fileWorkspace.explorer;

        // Lazy loading: collapsed subfolder children are not loaded yet.
        expect(explorer.isFolderLoaded('项目'), isFalse);
        expect(find.byKey(const Key('file_tree_row_项目/方案.md')), findsNothing);

        // Reserved internal files & dot-files hidden by default.
        expect(find.byKey(const Key('file_tree_row_.blink')), findsNothing);
        expect(find.byKey(const Key('file_tree_row_vault.json')), findsNothing);
        expect(find.byKey(const Key('file_tree_row_.hidden.md')), findsNothing);

        // Folders appear before files; Markdown hides `.md` suffix, `.txt` keeps suffix.
        final rootNames = explorer.visibleNodes
            .map((n) => n.osRelPath)
            .toList();
        expect(rootNames.indexOf('项目'), lessThan(rootNames.indexOf('根笔记.md')));
        expect(find.text('根笔记'), findsOneWidget);
        expect(find.text('说明.txt'), findsOneWidget);

        // Nested vault is detected and refuses expansion (INV-06).
        final nestedNode = explorer.nodeByPath('嵌套库');
        expect(nestedNode, isNotNull);
        expect(nestedNode!.isNestedVault, isTrue);

        // Single-click folder expands lazily and reveals child.
        await tester.tap(find.byKey(const Key('file_tree_row_项目')));
        await tester.pumpAndSettle();
        expect(explorer.isFolderLoaded('项目'), isTrue);
        expect(find.byKey(const Key('file_tree_row_项目/方案.md')), findsOneWidget);

        // Toggle showHiddenFiles -> reveals `.hidden.md`, STILL hides `.blink` and `vault.json`.
        fixture.lifecycle.updateFileFolderSettings(showHiddenFiles: true);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('file_tree_row_.hidden.md')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('file_tree_row_.blink')), findsNothing);
        expect(find.byKey(const Key('file_tree_row_vault.json')), findsNothing);

        // Sort menu switches cleanly.
        await tester.tap(find.byKey(const Key('explorer_sort_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('explorer_sort_kind')));
        await tester.pumpAndSettle();
        expect(explorer.sortBy, FileSortBy.kind);

        // Collapse all collapses expanded folders.
        await tester.tap(find.byKey(const Key('explorer_collapse_all_button')));
        await tester.pumpAndSettle();
        expect(explorer.expandedFolders, isEmpty);
        expect(find.byKey(const Key('file_tree_row_项目/方案.md')), findsNothing);
      },
    );

    testWidgets(
      'file operations: create note/folder, rename, move, duplicate, trash & restore, external import copy-only, 600ms hover auto-expand, private folder lock',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        // External file outside the vault for copy-only import verification.
        final externalSource = File(
          '${fixture!.tempRoot.path}${Platform.pathSeparator}external_doc.txt',
        )..writeAsStringSync('external payload');

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        final fw = fixture.workspace.fileWorkspace;
        final explorer = fw.explorer;

        // 1. Create folder via top action button.
        await tester.tap(find.byKey(const Key('explorer_new_folder_button')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('new_folder_name_input')),
          '资料库',
        );
        await tester.tap(find.byKey(const Key('new_folder_confirm_button')));
        await _drainIo(tester);
        expect(find.byKey(const Key('file_tree_row_资料库')), findsOneWidget);

        // 2. Select folder & create note inside it.
        explorer.selectPath('资料库');
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('explorer_new_note_button')));
        await _drainIo(tester, until: () => fw.openTabs.isNotEmpty);
        expect(fixture.workspace.bannerMessage, isNull);
        expect(fw.openTabs, hasLength(1));
        final createdRel = fw.activeTab!.osRelPath;
        expect(createdRel.startsWith('资料库/'), isTrue);

        // 3. Duplicate file -> creates `(2)` sibling.
        final dupRel = await tester.runAsync(
          () => fw.duplicatePath(createdRel),
        );
        await tester.pumpAndSettle();
        expect(dupRel, isNotNull);
        expect(
          File(fixture.fileVault.layout.absolutePathOf(dupRel!)).existsSync(),
          isTrue,
        );

        // 4. Import external file (COPIES without moving/deleting source!).
        final imported = await tester.runAsync(
          () => fw.importExternalPaths(<String>[
            externalSource.path,
          ], targetFolderOsRelPath: '资料库'),
        );
        await tester.pumpAndSettle();
        expect(imported, hasLength(1));
        expect(externalSource.existsSync(), isTrue);
        expect(
          File(fixture.fileVault.layout.absolutePathOf('资料库/external_doc.txt'))
              .readAsStringSync(),
          'external payload',
        );

        // 5. Private folder toggle -> creates `.blink-private` and shows lock badge.
        await tester.runAsync(
          () => fw.setFolderPrivate('资料库', isPrivate: true),
        );
        await tester.pumpAndSettle();
        expect(
          File(fixture.fileVault.layout.absolutePathOf('资料库/.blink-private'))
              .existsSync(),
          isTrue,
        );
        expect(find.byKey(const Key('file_tree_lock_资料库')), findsOneWidget);

        await tester.runAsync(
          () => fw.setFolderPrivate('资料库', isPrivate: false),
        );
        await tester.pumpAndSettle();
        expect(
          File(fixture.fileVault.layout.absolutePathOf('资料库/.blink-private'))
              .existsSync(),
          isFalse,
        );
        expect(find.byKey(const Key('file_tree_lock_资料库')), findsNothing);

        // 6. Delete to trash closes open tab and shows toast with `还原`.
        await tester.runAsync(() => fw.moveToTrash(createdRel));
        await tester.pumpAndSettle();
        expect(fw.openTabs, isEmpty);
        expect(find.byKey(const Key('file_action_toast')), findsOneWidget);
        expect(find.text('还原'), findsOneWidget);

        // Click `还原` restores file to disk.
        await tester.tap(find.byKey(const Key('file_action_toast_action')));
        await _drainIo(tester);
        expect(
          File(fixture.fileVault.layout.absolutePathOf(createdRel))
              .existsSync(),
          isTrue,
        );

        // 7. Drag-and-drop onto collapsed folder auto-expands after 600ms and moves file.
        await tester.runAsync(() async {
          await fw.createNewFolder(folderName: '归档');
          await fixture.fileVault.writer.writeString('待归档.md', '# 归档测试');
          await fixture.fileVault.scanAndDerive();
          await fw.refreshAll();
          explorer.collapseAll();
        });
        await tester.pumpAndSettle();
        expect(explorer.expandedFolders.contains('归档'), isFalse);

        final srcFinder = find.byKey(const Key('file_tree_row_待归档.md'));
        final dstFinder = find.byKey(const Key('file_tree_row_归档'));
        final gesture = await tester.startGesture(tester.getCenter(srcFinder));
        await tester.pump(const Duration(milliseconds: 50));
        await gesture.moveTo(tester.getCenter(dstFinder));
        await tester.pump(const Duration(milliseconds: 650));
        expect(explorer.expandedFolders.contains('归档'), isTrue);
        await gesture.up();
        await _drainIo(tester);
        expect(
          File(fixture.fileVault.layout.absolutePathOf('归档/待归档.md'))
              .existsSync(),
          isTrue,
        );
      },
    );

    testWidgets(
      'renaming linked file triggers planMove dialog (更新链接 / 仅改名) and bottom 撤销 calls undoMove cleanly',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.repository.createNote(
            title: '目标',
            folderOsRelPath: '',
            bodyMd: '# 目标文档',
          );
          await fv.repository.createNote(
            title: '索引',
            folderOsRelPath: '',
            bodyMd: '参见 [[目标]] 详情',
          );
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // Trigger right-click context menu -> Rename on `目标.md`.
        final targetFinder = find.byKey(const Key('file_tree_row_目标.md'));
        await tester.tap(targetFinder, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tree_ctx_rename')));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('rename_node_input')),
          '新目标',
        );
        await tester.tap(find.byKey(const Key('rename_node_confirm_button')));
        await _drainIo(tester);

        // Confirmation dialog asks to update 1 note's link.
        expect(
          find.byKey(const Key('move_link_update_dialog')),
          findsOneWidget,
        );
        expect(find.textContaining('同时更新 1 篇笔记里的链接'), findsOneWidget);
        expect(
          find.byKey(const Key('move_link_dialog_update_links')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('move_link_dialog_rename_only')),
          findsOneWidget,
        );

        // Choose `更新链接`.
        await tester.tap(
          find.byKey(const Key('move_link_dialog_update_links')),
        );
        await _drainIo(tester);

        expect(
          File(fixture.fileVault.layout.absolutePathOf('新目标.md')).existsSync(),
          isTrue,
        );
        expect(
          File(fixture.fileVault.layout.absolutePathOf('索引.md'))
              .readAsStringSync(),
          contains('[[新目标]]'),
        );

        // Bottom toast shows `撤销`; clicking it calls undoMove and reverts both file & link.
        expect(find.byKey(const Key('file_action_toast')), findsOneWidget);
        expect(find.text('撤销'), findsOneWidget);
        await tester.tap(find.byKey(const Key('file_action_toast_action')));
        await _drainIo(tester);

        expect(
          File(fixture.fileVault.layout.absolutePathOf('目标.md')).existsSync(),
          isTrue,
        );
        expect(
          File(fixture.fileVault.layout.absolutePathOf('索引.md'))
              .readAsStringSync(),
          contains('[[目标]]'),
        );

        // Rename again choosing `仅改名` leaves `索引.md` unchanged.
        await tester.tap(
          find.byKey(const Key('file_tree_row_目标.md')),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tree_ctx_rename')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('rename_node_input')),
          '仅改名目标',
        );
        await tester.tap(find.byKey(const Key('rename_node_confirm_button')));
        await _drainIo(tester);
        await tester.tap(find.byKey(const Key('move_link_dialog_rename_only')));
        await _drainIo(tester);

        expect(
          File(fixture.fileVault.layout.absolutePathOf('仅改名目标.md'))
              .existsSync(),
          isTrue,
        );
        expect(
          File(fixture.fileVault.layout.absolutePathOf('索引.md'))
              .readAsStringSync(),
          contains('[[目标]]'),
        );
      },
    );

    testWidgets(
      'keyboard nav, mode switch tab preservation, Notes folder path + reveal in tree, Ctrl+Shift+E, Ctrl+Shift+N, and Ctrl+N Quick Capture overlay draft preservation',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.repository.createNote(
            title: '周报',
            folderOsRelPath: '工作',
            bodyMd: '# 本周周报\n\n- [ ] 梳理计划',
          );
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
        final explorer = fw.explorer;

        // Keyboard navigation in tree: select `工作`, ArrowRight expands, ArrowDown selects child, Enter opens tab.
        await tester.tap(find.byKey(const Key('file_tree_row_工作')));
        await tester.pumpAndSettle();
        // Tap already expanded `工作`; collapse via ArrowLeft, then re-expand via ArrowRight.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(explorer.expandedFolders.contains('工作'), isFalse);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(explorer.expandedFolders.contains('工作'), isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(explorer.selectedPath, '工作/周报.md');

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await _drainIo(tester);
        expect(fw.openTabs, hasLength(1));
        expect(fw.activeTab?.osRelPath, '工作/周报.md');

        // Switching modes preserves open tabs!
        await tester.tap(find.byKey(const Key('nav_notes')));
        await tester.pumpAndSettle();
        expect(fw.openTabs, hasLength(1));
        expect(
          find.text('工作'),
          findsWidgets,
        ); // Folder path displayed in Notes list!

        // Reveal in explorer tree via `Ctrl+Shift+E`.
        explorer.collapseAll();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(fixture.workspace.destination, BlinkNavDestination.explorer);
        expect(explorer.expandedFolders.contains('工作'), isTrue);
        expect(explorer.selectedPath, '工作/周报.md');

        // Global Quick Capture (`Ctrl+N`) outside `小记` opens overlay; `Esc` preserves draft.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('quick_capture_overlay')), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('quick_capture_input')),
          '临时闪念草稿 #灵感',
        );
        await tester.pumpAndSettle();

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('quick_capture_overlay')), findsNothing);
        expect(fw.quickCaptureDraftText, '临时闪念草稿 #灵感');

        // Reopen with `Ctrl+N` -> draft preserved -> submit -> toast `"已存入小记"` + `查看`.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(find.text('临时闪念草稿 #灵感'), findsOneWidget);

        await tester.tap(find.byKey(const Key('quick_capture_submit_button')));
        await _drainIo(tester, until: () => !fw.quickCaptureOpen);
        expect(fixture.workspace.bannerMessage, isNull);
        expect(find.byKey(const Key('quick_capture_overlay')), findsNothing);
        expect(fw.quickCaptureDraftText, isEmpty);
        expect(fw.allBlinks, hasLength(1));
        expect(find.text('已存入小记'), findsOneWidget);

        // Tap `查看` jumps to `小记` mode.
        await tester.tap(find.byKey(const Key('file_action_toast_action')));
        await tester.pumpAndSettle();
        expect(fixture.workspace.destination, BlinkNavDestination.memos);
        expectNoForbiddenJargon(tester, 'memos');

        // Verify `待办` and `媒体` modes also render cleanly with zero jargon.
        await tester.tap(find.byKey(const Key('nav_tasks')));
        await tester.pumpAndSettle();
        expect(find.text('梳理计划'), findsOneWidget);
        expectNoForbiddenJargon(tester, 'tasks');

        // `Ctrl+Shift+N` outside `文件` mode creates a note in default notes folder (`笔记/`).
        final beforeTabs = fw.openTabs.length;
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _drainIo(tester, until: () => fw.openTabs.length > beforeTabs);
        expect(fw.activeTab!.osRelPath.startsWith('笔记/'), isTrue);

        await tester.tap(find.byKey(const Key('nav_files')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('file_media_sidebar')), findsOneWidget);
        expectNoForbiddenJargon(tester, 'media');
      },
    );

    testWidgets(
      'Settings 文件与文件夹 persists to desktop.json and 存储与备份 opens data folder via OsShellLauncher & shows external AI private-file notice',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _ExplorerTestFixture.create(
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.filesAndFolders,
          ),
        );
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('files_and_folders_settings_section')),
          findsOneWidget,
        );
        expectNoForbiddenJargon(tester, 'settings_files_and_folders');

        // Update folder names, attachment placement, and showHiddenFiles toggle.
        await tester.enterText(
          find.byKey(const Key('settings_blinks_folder_input')),
          '闪念',
        );
        await tester.enterText(
          find.byKey(const Key('settings_notes_folder_input')),
          '文档',
        );
        await tester.enterText(
          find.byKey(const Key('settings_attachments_folder_input')),
          '资源',
        );
        await tester.tap(find.byKey(const Key('settings_save_folders_button')));
        await tester.pumpAndSettle();

        await tester.tap(find.text('与笔记同目录'));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const Key('settings_show_hidden_files_switch')),
        );
        await tester.pumpAndSettle();

        // Reload from disk `desktop.json` to confirm atomic persistence.
        final reloaded = DesktopSettingsStore(
          file: fixture.paths.desktopSettingsFile,
        ).loadSync();
        expect(reloaded.settings.blinksFolder, '闪念');
        expect(reloaded.settings.defaultNotesFolder, '文档');
        expect(reloaded.settings.attachmentsFolder, '资源');
        expect(
          reloaded.settings.attachmentPlacement,
          AttachmentPlacement.sameAsNote,
        );
        expect(reloaded.settings.showHiddenFiles, isTrue);

        // Switch to `存储与备份`: check open-folder button & private disk notice.
        await tester.tap(find.byKey(const Key('settings_cat_storage')));
        await tester.pumpAndSettle();
        expectNoForbiddenJargon(tester, 'settings_storage');

        expect(
          find.byKey(const Key('vault_open_folder_button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('vault_private_disk_notice')),
          findsOneWidget,
        );
        expect(find.textContaining('外部 AI'), findsOneWidget);

        await tester.tap(find.byKey(const Key('vault_open_folder_button')));
        await tester.pumpAndSettle();
        expect(fixture.shellLauncher.openedDirectories, hasLength(1));
        expect(
          fixture.shellLauncher.openedDirectories.first,
          fixture.workspace.effectiveVaultDir.path,
        );
      },
    );
  });
}
