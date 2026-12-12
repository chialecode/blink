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
    bool seedRawLegacyFormat1VaultJson = false,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_explorer_73_');
    final dataRoot = Directory('${tempRoot.path}${Platform.pathSeparator}data')
      ..createSync(recursive: true);
    final paths = BlinkPaths(dataRoot: dataRoot);
    final vaultDir = paths.defaultVaultDir..createSync(recursive: true);

    if (seedRawLegacyFormat1VaultJson) {
      File(
        '${vaultDir.path}${Platform.pathSeparator}${FileVaultLayout.vaultJsonFileName}',
      ).writeAsStringSync(
        '{"format_version":1,"schema_version":2,'
        '"vault_id":"01950000-0000-7000-8000-000000000011",'
        '"channel":"blink-dev","created_at_utc":"2026-11-22T00:00:00Z"}\n',
      );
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
  Duration timeout = const Duration(seconds: 5),
  bool Function()? until,
}) => drainRealIo(tester, until: until, timeout: timeout);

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
      'fresh vault opens format 2 on Explorer home with rail order 文件→小记→笔记→待办→媒体→设置; format 1 vault.json is refused with zero writes',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        expect(fixture!.workspace.hasOpenVault, isTrue);
        expect(fixture.workspace.fileVault, isNotNull);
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

        // DEC-040: raw format_version 1 vault.json is refused honestly with ZERO disk writes.
        final legacyFixture = await tester.runAsync(
          () =>
              _ExplorerTestFixture.create(seedRawLegacyFormat1VaultJson: true),
        );
        addTearDown(() async {
          await tester.runAsync(legacyFixture!.dispose);
        });
        expect(legacyFixture!.workspace.hasOpenVault, isFalse);
        expect(
          legacyFixture.workspace.vaultErrorCode,
          BlinkErrorCode.protocolMismatch,
        );
        expect(
          legacyFixture.workspace.vaultErrorMessage,
          contains('当前数据文件夹为不再支持的旧版格式，未做任何改动'),
        );
        final legacyEntries = legacyFixture.paths.defaultVaultDir
            .listSync(recursive: true, followLinks: false)
            .map((e) => e.path)
            .toList();
        expect(legacyEntries, hasLength(1));
        expect(
          legacyEntries.single,
          endsWith(FileVaultLayout.vaultJsonFileName),
        );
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
        await pumpUntilFound(
          tester,
          find.byKey(const Key('file_tree_row_资料库')),
        );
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
        await pumpUntil(
          tester,
          () =>
              fw.trashItems.isEmpty &&
              File(fixture.fileVault.layout.absolutePathOf(createdRel))
                  .existsSync(),
        );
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
        await pumpUntil(
          tester,
          () =>
              File(fixture.fileVault.layout.absolutePathOf('归档/待归档.md'))
                  .existsSync(),
        );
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
        await pumpUntilFound(
          tester,
          find.byKey(const Key('move_link_update_dialog')),
        );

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
        await pumpUntil(
          tester,
          () =>
              File(fixture.fileVault.layout.absolutePathOf('新目标.md'))
                  .existsSync() &&
              File(fixture.fileVault.layout.absolutePathOf('索引.md'))
                  .readAsStringSync()
                  .contains('[[新目标]]') &&
              find.byKey(const Key('file_action_toast')).evaluate().isNotEmpty,
        );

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
        await pumpUntil(
          tester,
          () =>
              File(fixture.fileVault.layout.absolutePathOf('目标.md'))
                  .existsSync() &&
              File(fixture.fileVault.layout.absolutePathOf('索引.md'))
                  .readAsStringSync()
                  .contains('[[目标]]') &&
              find
                  .byKey(const Key('file_tree_row_目标.md'))
                  .evaluate()
                  .isNotEmpty,
        );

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
        await pumpUntilFound(
          tester,
          find.byKey(const Key('move_link_dialog_rename_only')),
        );
        await tester.tap(find.byKey(const Key('move_link_dialog_rename_only')));
        await pumpUntil(
          tester,
          () =>
              File(fixture.fileVault.layout.absolutePathOf('仅改名目标.md'))
                  .existsSync() &&
              find
                  .byKey(const Key('file_tree_row_仅改名目标.md'))
                  .evaluate()
                  .isNotEmpty,
        );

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
        await pumpUntil(
          tester,
          () =>
              fw.openTabs.length == 1 && fw.activeTab?.osRelPath == '工作/周报.md',
        );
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

    testWidgets(
      'PR #88 Fix #1: private-folder note refuses privacy downgrade without mutating #private on disk or drifting UI, and memo edit preserves composer on failure',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        late VaultFileRecord secretNote;
        await tester.runAsync(() async {
          final fw = fixture!.workspace.fileWorkspace;
          await fw.createNewFolder(folderName: '秘密');
          await fw.setFolderPrivate('秘密', isPrivate: true);
          secretNote = (await fixture.fileVault.repository.createNote(
            title: '机密日记',
            folderOsRelPath: '秘密',
            bodyMd: '# 机密\n\n内部数据 #private',
          ));
          await fw.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        final fw = fixture.workspace.fileWorkspace;
        fw.openFile(secretNote.fileId, activate: true);
        await tester.pumpAndSettle();
        fixture.workspace.setNoteEditorMode(NoteEditorMode.source);
        await tester.pumpAndSettle();

        final diskFile = fixture.fileVault.layout.fileOf(secretNote.osRelPath);
        final diskBefore = diskFile.readAsStringSync();
        expect(diskBefore, contains('#private'));

        // Tap private toggle in bottom toolbar -> MUST refuse cleanly!
        await tester.tap(find.byKey(const Key('note_editor_private_toggle')));
        await pumpUntil(
          tester,
          () =>
              fixture.workspace.bannerIsError &&
              (fixture.workspace.bannerMessage?.contains('私密文件夹') ?? false),
        );

        expect(fixture.workspace.bannerIsError, isTrue);
        expect(fixture.workspace.bannerMessage, contains('私密文件夹'));
        expect(diskFile.readAsStringSync(), equals(diskBefore));

        // Subsequent normal text edit & Ctrl+S still saves cleanly!
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '# 机密\n\n追加记录 #private',
        );
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pumpUntil(
          tester,
          () => diskFile.readAsStringSync().contains('追加记录 #private'),
        );
        expect(diskFile.readAsStringSync(), contains('追加记录 #private'));

        // Format 2 memo edit inside a private blinks folder preserves composer text on refusal!
        await tester.runAsync(() async {
          await fw.createBlink(bodyMd: '私密闪念 #private', isPrivate: true);
          await fw.setFolderPrivate('小记', isPrivate: true);
          await fw.refreshAll();
        });
        fw.clearToast();
        fixture.workspace.clearBanner();
        await tester.tap(find.byKey(const Key('nav_memos')));
        await tester.pumpAndSettle();

        final blink = fw.allBlinks.first;
        await tester.tap(
          find.byKey(Key('file_blink_more_${blink.record.fileId}')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('编辑'));
        await tester.pumpAndSettle();

        // Attempt to turn off privacy lock and save -> refused, composer kept intact!
        await tester.tap(find.byKey(const Key('file_memo_private_toggle')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_memo_submit_button')));
        await pumpUntil(
          tester,
          () =>
              fixture.workspace.bannerIsError &&
              (fixture.workspace.bannerMessage?.contains('私密文件夹') ?? false),
        );

        expect(fixture.workspace.bannerIsError, isTrue);
        expect(fixture.workspace.bannerMessage, contains('私密文件夹'));
        expect(find.text('正在编辑小记'), findsOneWidget);
        final composerField = tester.widget<TextField>(
          find.byKey(const Key('file_memo_composer_input')),
        );
        expect(composerField.controller?.text, contains('私密闪念'));
      },
    );

    testWidgets(
      'PR #88 Fix #2: inherited private subfolder shows disabled 继承自上级私密文件夹 menu item and controller refuses false unmark toast',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        await tester.runAsync(() async {
          final fw = fixture!.workspace.fileWorkspace;
          await fw.createNewFolder(folderName: '保密根');
          await fw.createNewFolder(folderName: '子目录', parentOsRelPath: '保密根');
          await fw.setFolderPrivate('保密根', isPrivate: true);
          fw.explorer.expandFolder('保密根');
          await fw.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        final fw = fixture.workspace.fileWorkspace;
        final subNode = fw.explorer.nodeByPath('保密根/子目录');
        expect(subNode, isNotNull);
        expect(subNode!.isPrivate, isTrue);
        expect(subNode.hasDirectPrivateMarker, isFalse);

        // Right-click inherited subfolder -> disabled inherited item, no toggle action.
        await tester.tap(
          find.byKey(const Key('file_tree_row_保密根/子目录')),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('tree_ctx_inherited_private')),
          findsOneWidget,
        );
        expect(find.text('继承自上级私密文件夹'), findsOneWidget);
        expect(find.byKey(const Key('tree_ctx_toggle_private')), findsNothing);

        // Dismiss popup menu.
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // Direct controller call to unmark inherited folder shows honest error, no false toast.
        fw.clearToast();
        await tester.runAsync(
          () => fw.setFolderPrivate('保密根/子目录', isPrivate: false),
        );
        await tester.pumpAndSettle();
        expect(fixture.workspace.bannerIsError, isTrue);
        expect(fixture.workspace.bannerMessage, contains('继承自上级私密文件夹'));
        expect(fw.activeToast, isNull);
        expect(
          File(fixture.fileVault.layout.absolutePathOf('保密根/.blink-private'))
              .existsSync(),
          isTrue,
        );
      },
    );

    testWidgets(
      'PR #88 Fix #3: invalid folder settings (../, .blink, vault.json, CON) are rejected in UI and DesktopSettings.tryFromJson falls back safely',
      (WidgetTester tester) async {
        // Unit verification of DesktopSettings validation & tryFromJson fallback.
        for (final bad in <String>[
          '',
          '../escape',
          'a/../b',
          '.blink',
          '.blink/sub',
          'vault.json',
          '.blink-private',
          'CON',
          '/root',
          '${'Z'}:/abs',
        ]) {
          expect(
            DesktopSettings.validateVaultFolderPath(
              bad,
              fieldLabel: '测试目录',
            ).error,
            isNotNull,
            reason: 'Expected "$bad" to be rejected',
          );
        }
        final sanitized = DesktopSettings.tryFromJson(<String, Object?>{
          'blinksFolder': '../evil',
          'defaultNotesFolder': '.blink',
          'attachmentsFolder': 'vault.json',
        });
        expect(sanitized, isNotNull);
        expect(sanitized!.blinksFolder, '小记');
        expect(sanitized.defaultNotesFolder, '笔记');
        expect(sanitized.attachmentsFolder, '附件');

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

        await tester.enterText(
          find.byKey(const Key('settings_blinks_folder_input')),
          '../escape',
        );
        await tester.tap(find.byKey(const Key('settings_save_folders_button')));
        await tester.pumpAndSettle();

        expect(fixture.workspace.bannerIsError, isTrue);
        expect(fixture.lifecycle.settings.blinksFolder, '小记');
        final reloaded = DesktopSettingsStore(
          file: fixture.paths.desktopSettingsFile,
        ).loadSync();
        expect(reloaded.settings.blinksFolder, '小记');
      },
    );

    testWidgets(
      'PR #88 Fix #4: format 2 Trash 清空 and 彻底删除 require confirmation dialogs before irreversible deletion (DEC-034)',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        late TrashItem trashedOne;
        await tester.runAsync(() async {
          final fw = fixture!.workspace.fileWorkspace;
          final a = await fixture.fileVault.repository.createNote(
            title: '废纸A',
            folderOsRelPath: '',
            bodyMd: '内容 A',
          );
          final b = await fixture.fileVault.repository.createNote(
            title: '废纸B',
            folderOsRelPath: '',
            bodyMd: '内容 B',
          );
          trashedOne = (await fw.moveToTrash(a.osRelPath))!;
          await fw.moveToTrash(b.osRelPath);
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        final fw = fixture.workspace.fileWorkspace;
        expect(fw.trashItems, hasLength(2));

        // 1. Notes Trash -> `清空` -> Cancel keeps both items intact.
        await tester.tap(find.byKey(const Key('nav_notes')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('notes_filter_trash')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_trash_empty_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('file_trash_empty_dialog')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('file_trash_empty_cancel')));
        await tester.pumpAndSettle();
        expect(fw.trashItems, hasLength(2));

        // 2. Memos Trash -> `彻底删除` -> Cancel keeps item, Confirm purges only that item.
        await tester.tap(find.byKey(const Key('nav_memos')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('memos_filter_trash')));
        await tester.pumpAndSettle();

        final purgeBtn = find.byKey(
          Key('file_trash_purge_${trashedOne.trashId}'),
        );
        await tester.tap(purgeBtn);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('file_trash_purge_dialog')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('file_trash_purge_cancel')));
        await tester.pumpAndSettle();
        expect(fw.trashItems, hasLength(2));

        await tester.tap(purgeBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_trash_purge_confirm')));
        await _drainIo(tester, until: () => fw.trashItems.length == 1);
        expect(fw.trashItems, hasLength(1));

        // 3. Notes Trash -> `清空` -> Confirm empties remaining item.
        await tester.tap(find.byKey(const Key('nav_notes')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_trash_empty_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_trash_empty_confirm')));
        await _drainIo(tester, until: () => fw.trashItems.isEmpty);
        expect(fw.trashItems, isEmpty);
      },
    );

    testWidgets(
      'PR #88 Fix #5: external import & duplicate skip nested vaults (INV-06) and reject vault root / ancestor self-recursion',
      (WidgetTester tester) async {
        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        final fw = fixture!.workspace.fileWorkspace;

        // 1. Importing current vault root or its ancestor is rejected safely without recursion.
        final rootImported = await tester.runAsync(
          () => fw.importExternalPaths(<String>[
            fixture.fileVault.layout.root.path,
            fixture.tempRoot.path,
          ], targetFolderOsRelPath: ''),
        );
        expect(rootImported, isEmpty);
        expect(fixture.workspace.bannerIsError, isTrue);

        // 2. External directory containing a normal file + nested vault (`vault.json`) skips nested vault.
        final extParent = Directory(
          '${fixture.tempRoot.path}${Platform.pathSeparator}ext_bundle',
        )..createSync(recursive: true);
        File('${extParent.path}${Platform.pathSeparator}keep.md')
            .writeAsStringSync('# 保留文档');
        final extNestedVault = Directory(
          '${extParent.path}${Platform.pathSeparator}inner_vault',
        )..createSync(recursive: true);
        File('${extNestedVault.path}${Platform.pathSeparator}vault.json')
            .writeAsStringSync(
              '{"format_version":2,"vault_id":"01950000-0000-7000-8000-000000000077",'
              '"channel":"blink-dev","created_at_utc":"2026-12-05T00:00:00Z",'
              '"created_by_device_id":"nested-dev"}',
            );
        File('${extNestedVault.path}${Platform.pathSeparator}ignored.md')
            .writeAsStringSync('# 不应被导入');

        final imported = await tester.runAsync(
          () => fw.importExternalPaths(<String>[
            extParent.path,
          ], targetFolderOsRelPath: ''),
        );
        expect(imported, hasLength(1));
        expect(
          File(fixture.fileVault.layout.absolutePathOf('ext_bundle/keep.md'))
              .existsSync(),
          isTrue,
        );
        expect(
          Directory(
            fixture.fileVault.layout.absolutePathOf('ext_bundle/inner_vault'),
          ).existsSync(),
          isFalse,
        );

        // 3. Direct import of a nested vault folder itself is skipped.
        final directNested = await tester.runAsync(
          () => fw.importExternalPaths(<String>[
            extNestedVault.path,
          ], targetFolderOsRelPath: ''),
        );
        expect(directNested, isEmpty);

        // 4. Duplicating a vault folder skips any nested vault inside it.
        final vaultNested = Directory(
          fixture.fileVault.layout.absolutePathOf('ext_bundle/nested_in_vault'),
        )..createSync(recursive: true);
        File('${vaultNested.path}${Platform.pathSeparator}vault.json')
            .writeAsStringSync(
              '{"format_version":2,"vault_id":"01950000-0000-7000-8000-000000000088",'
              '"channel":"blink-dev","created_at_utc":"2026-12-05T00:00:00Z",'
              '"created_by_device_id":"nested-dev"}',
            );
        File('${vaultNested.path}${Platform.pathSeparator}secret.md')
            .writeAsStringSync('# skip');

        final dupFolder = await tester.runAsync(
          () => fw.duplicatePath('ext_bundle'),
        );
        expect(dupFolder, isNotNull);
        expect(
          File(fixture.fileVault.layout.absolutePathOf('$dupFolder/keep.md'))
              .existsSync(),
          isTrue,
        );
        expect(
          Directory(
            fixture.fileVault.layout.absolutePathOf(
              '$dupFolder/nested_in_vault',
            ),
          ).existsSync(),
          isFalse,
        );
      },
    );

    testWidgets(
      'PR #88 Fixes #6, #8, #10: move dialog offers 根目录, open tab live-reloads rewritten links on rename & undo, and concurrent refreshAll coalesces cleanly',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_ExplorerTestFixture.create);
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        late VaultFileRecord indexRec;
        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.repository.createNote(
            title: '目标',
            folderOsRelPath: '工作',
            bodyMd: '# 目标\n\n- [ ] 待办任务',
          );
          indexRec = await fv.repository.createNote(
            title: '索引',
            folderOsRelPath: '',
            bodyMd: '参见 [[目标]]',
          );
          fixture.workspace.fileWorkspace.explorer.expandFolder('工作');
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

        // Open `索引.md` in Source mode so we can inspect live reloaded text directly.
        fw.openFile(indexRec.fileId, activate: true);
        fixture.workspace.setNoteEditorMode(NoteEditorMode.source);
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('note_source_input')))
              .controller
              ?.text,
          contains('[[目标]]'),
        );

        // Fix #8: Right-click `工作/目标.md` -> `移动到…` offers `move_target_root` (`根目录`).
        await tester.tap(
          find.byKey(const Key('file_tree_row_工作/目标.md')),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tree_ctx_move')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('move_node_dialog')), findsOneWidget);
        expect(find.byKey(const Key('move_target_root')), findsOneWidget);

        await tester.tap(find.byKey(const Key('move_target_root')));
        await pumpUntil(
          tester,
          () =>
              (File(fixture.fileVault.layout.absolutePathOf('目标.md'))
                      .existsSync() &&
                  find
                      .byKey(const Key('file_tree_row_目标.md'))
                      .evaluate()
                      .isNotEmpty) ||
              find
                  .byKey(const Key('move_link_dialog_update_links'))
                  .evaluate()
                  .isNotEmpty,
        );
        // Dismiss link dialog if shown for path-level link update.
        if (find
            .byKey(const Key('move_link_dialog_update_links'))
            .evaluate()
            .isNotEmpty) {
          await tester.tap(
            find.byKey(const Key('move_link_dialog_update_links')),
          );
          await pumpUntil(
            tester,
            () =>
                File(fixture.fileVault.layout.absolutePathOf('目标.md'))
                    .existsSync() &&
                find
                    .byKey(const Key('file_tree_row_目标.md'))
                    .evaluate()
                    .isNotEmpty,
          );
        }
        expect(
          File(fixture.fileVault.layout.absolutePathOf('目标.md')).existsSync(),
          isTrue,
        );

        // Fix #6: Rename root `目标.md` -> `新目标` choosing `更新链接` while `索引.md` is OPEN!
        await tester.tap(
          find.byKey(const Key('file_tree_row_目标.md')),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tree_ctx_rename')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('rename_node_input')),
          '新目标',
        );
        await tester.tap(find.byKey(const Key('rename_node_confirm_button')));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('move_link_dialog_update_links')),
        );
        await tester.tap(
          find.byKey(const Key('move_link_dialog_update_links')),
        );
        await pumpUntil(
          tester,
          () =>
              tester
                  .widget<TextField>(find.byKey(const Key('note_source_input')))
                  .controller
                  ?.text
                  .contains('[[新目标]]') ??
              false,
        );

        // Open `索引.md` editor MUST immediately reflect `[[新目标]]`!
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('note_source_input')))
              .controller
              ?.text,
          contains('[[新目标]]'),
        );

        // Click `撤销` -> open `索引.md` editor MUST immediately revert to `[[目标]]`!
        await tester.tap(find.byKey(const Key('file_action_toast_action')));
        await pumpUntil(
          tester,
          () =>
              tester
                  .widget<TextField>(find.byKey(const Key('note_source_input')))
                  .controller
                  ?.text
                  .contains('[[目标]]') ??
              false,
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('note_source_input')))
              .controller
              ?.text,
          contains('[[目标]]'),
        );

        // Fix #10: Concurrent refreshAll calls coalesce cleanly, and task filters update without full reload.
        await tester.runAsync(
          () => Future.wait<void>(<Future<void>>[
            fw.refreshAll(),
            fw.refreshAll(),
            fw.refreshAll(),
          ]),
        );
        await tester.pumpAndSettle();
        expect(fw.allNotes, hasLength(2));
        expect(fw.allTasks, hasLength(1));

        fw.setTaskStatusFilter(TaskStatus.done);
        expect(fw.allTasks, isEmpty);
        fw.setTaskStatusFilter(TaskStatus.open);
        expect(fw.allTasks, hasLength(1));
      },
    );
  });
}
