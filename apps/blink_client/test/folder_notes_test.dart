import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_explorer_controller.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/mobile_files_controller.dart';
import 'package:blink_client/application/vault_agents_doc_generator.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';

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

class _FolderNotesTestFixture {
  _FolderNotesTestFixture({
    required this.tempRoot,
    required this.paths,
    required this.lifecycle,
    required this.workspace,
  });

  final Directory tempRoot;
  final BlinkPaths paths;
  final DesktopLifecycleController lifecycle;
  final BlinkWorkspaceController workspace;

  FileVault get fileVault => workspace.fileVault!;

  static Future<_FolderNotesTestFixture> create({
    bool isMobile = false,
    BlinkNavDestination? initialDestination,
    SettingsCategory initialSettingsCategory = SettingsCategory.general,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_folder_notes_');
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
      filePicker: _FakeFilePicker(),
      shellLauncher: RecordingOsShellLauncher(),
      initialDestination: initialDestination,
      initialSettingsCategory: initialSettingsCategory,
      enableMirrorExporter: false,
      isMobilePlatformOverride: isMobile,
    );
    await workspace.initialize();

    return _FolderNotesTestFixture(
      tempRoot: tempRoot,
      paths: paths,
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

  group('Issue #92 Folder Notes UI & Workflows', () {
    testWidgets(
      'desktop file tree styles folder note name, hides child by default with settings toggle, splits name vs chevron clicks, highlights active folder row, and keeps normal folders unchanged',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_FolderNotesTestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.layout.directoryOf('读书').create(recursive: true);
          await fv.layout.directoryOf('杂记').create(recursive: true);
          await fv.repository.createFolderNote('读书');
          await fv.repository.createNote(
            folderOsRelPath: '读书',
            title: '章节一',
            bodyMd: '# 章节一',
          );
          await fv.repository.createNote(
            folderOsRelPath: '读书',
            title: 'README',
            bodyMd: '# README',
          );
          await fv.repository.createNote(
            folderOsRelPath: '读书',
            title: 'index',
            bodyMd: '# index',
          );
          await fv.repository.createNote(
            folderOsRelPath: '杂记',
            title: '随便',
            bodyMd: '# 随便',
          );
          await fv.repository.createNote(
            folderOsRelPath: '',
            title: '根目录笔记',
            bodyMd: '# 根目录笔记',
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

        // 1. Folder with folder note renders clickable underline name style.
        final folderNameFinder = find.byKey(
          const Key('file_tree_folder_name_读书'),
        );
        expect(folderNameFinder, findsOneWidget);
        final folderNameText = tester.widget<Text>(folderNameFinder);
        expect(folderNameText.style?.decoration, TextDecoration.underline);

        // Folder without folder note keeps unchanged style (no folder_name key).
        expect(find.byKey(const Key('file_tree_folder_name_杂记')), findsNothing);
        expect(find.byKey(const Key('file_tree_row_根目录笔记.md')), findsOneWidget);

        // 2. Clicking chevron ONLY expands/collapses (no tab opened).
        await tester.tap(find.byKey(const Key('file_tree_folder_chevron_读书')));
        await tester.pumpAndSettle();

        expect(fixture.workspace.fileWorkspace.openTabs, isEmpty);
        expect(
          find.byKey(const Key('file_tree_row_读书/章节一.md')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('file_tree_row_读书/README.md')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('file_tree_row_读书/index.md')),
          findsOneWidget,
        );
        // Folder note child is hidden by default!
        expect(find.byKey(const Key('file_tree_row_读书/读书.md')), findsNothing);

        // Collapse via chevron again.
        await tester.tap(find.byKey(const Key('file_tree_folder_chevron_读书')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('file_tree_row_读书/章节一.md')), findsNothing);
        expect(fixture.workspace.fileWorkspace.openTabs, isEmpty);

        // 3. Clicking folder name opens folder note in tab AND expands folder AND highlights folder row.
        await tester.tap(folderNameFinder);
        await _drainIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.openTabs.isNotEmpty,
        );

        expect(
          fixture.workspace.fileWorkspace.activeTab?.osRelPath,
          '读书/读书.md',
        );
        expect(
          find.byKey(const Key('file_tree_row_读书/章节一.md')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('file_tree_row_读书/读书.md')), findsNothing);

        final tokens = BlinkColorTokens.of(
          tester.element(find.byKey(const Key('file_tree_row_读书'))),
        );
        final folderRowBox = tester.widget<Container>(
          find.byKey(const Key('file_tree_row_读书')),
        );
        expect(
          (folderRowBox.decoration as BoxDecoration?)?.color,
          tokens.accentSubtle,
        );

        // 4. Ordinary folder without folder note toggles expand/collapse without opening a tab.
        await tester.tap(find.byKey(const Key('file_tree_row_杂记')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('file_tree_row_杂记/随便.md')), findsOneWidget);
        expect(
          fixture.workspace.fileWorkspace.activeTab?.osRelPath,
          '读书/读书.md',
        );

        expectNoForbiddenJargon(tester, 'explorer_folder_notes');

        // 5. Settings -> 文件与文件夹 toggle controls visibility of folder note in tree children.
        fixture.workspace.openSettingsCategory(
          SettingsCategory.filesAndFolders,
        );
        await tester.pumpAndSettle();

        final toggleFinder = find.byKey(
          const Key('settings_show_folder_notes_switch'),
        );
        await tester.ensureVisible(toggleFinder);
        await tester.pumpAndSettle();
        expect(fixture.lifecycle.settings.showFolderNotesInTree, isFalse);

        await tester.tap(toggleFinder);
        await tester.pumpAndSettle();
        expect(fixture.lifecycle.settings.showFolderNotesInTree, isTrue);

        // Persisted to settings/desktop.json.
        final persisted = DesktopSettingsStore(
          file: fixture.paths.desktopSettingsFile,
        ).loadSync();
        expect(persisted.settings.showFolderNotesInTree, isTrue);

        // Back to Explorer -> `读书/读书.md` is now shown inside expanded `读书`.
        fixture.workspace.setDestination(BlinkNavDestination.explorer);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('file_tree_row_读书/读书.md')), findsOneWidget);
      },
    );

    testWidgets(
      'context menu creates folder note (# X) when absent and opens it when present',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_FolderNotesTestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          await fixture!.fileVault.layout
              .directoryOf('项目')
              .create(recursive: true);
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // Right-click folder without folder note -> shows "创建文件夹笔记".
        final rowFinder = find.byKey(const Key('file_tree_row_项目'));
        await tester.tapAt(
          tester.getCenter(rowFinder),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('tree_ctx_create_folder_note')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('tree_ctx_open_folder_note')),
          findsNothing,
        );

        await tester.tap(find.byKey(const Key('tree_ctx_create_folder_note')));
        await _drainIo(
          tester,
          until: () =>
              fixture.workspace.fileWorkspace.activeTab?.osRelPath ==
              '项目/项目.md',
        );

        expect(
          fixture.fileVault.layout.fileOf('项目/项目.md').readAsStringSync(),
          '# 项目',
        );
        expect(
          fixture.workspace.fileWorkspace.activeTab?.osRelPath,
          '项目/项目.md',
        );

        // Close tab, right-click again -> now shows "打开文件夹笔记".
        final tabId = fixture.workspace.fileWorkspace.activeTab!.fileId;
        fixture.workspace.fileWorkspace.closeTab(tabId);
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.openTabs, isEmpty);

        await tester.tapAt(
          tester.getCenter(rowFinder),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('tree_ctx_open_folder_note')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('tree_ctx_create_folder_note')),
          findsNothing,
        );

        await tester.tap(find.byKey(const Key('tree_ctx_open_folder_note')));
        await _drainIo(
          tester,
          until: () =>
              fixture.workspace.fileWorkspace.activeTab?.osRelPath ==
              '项目/项目.md',
        );
        expect(
          fixture.workspace.fileWorkspace.activeTab?.osRelPath,
          '项目/项目.md',
        );
      },
    );

    testWidgets(
      'in-app folder rename updates folder note + links + undo, and standalone folder note rename warns before breaking same-name status',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_FolderNotesTestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.layout.directoryOf('读书').create(recursive: true);
          await fv.repository.createFolderNote('读书');
          await fv.repository.createNote(
            folderOsRelPath: '',
            title: '主页',
            bodyMd: '导航：[[读书]] 与 [导读](读书/读书.md)',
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

        // 1. In-app folder rename `读书` -> `书单`.
        await tester.tapAt(
          tester.getCenter(find.byKey(const Key('file_tree_row_读书'))),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tree_ctx_rename')));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('rename_node_input')),
          '书单',
        );
        await tester.tap(find.byKey(const Key('rename_node_confirm_button')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('move_link_update_dialog'))
              .evaluate()
              .isNotEmpty,
        );

        expect(
          find.byKey(const Key('move_link_update_dialog')),
          findsOneWidget,
        );
        expect(find.text('同时更新 1 篇笔记里的链接？'), findsOneWidget);
        await tester.tap(
          find.byKey(const Key('move_link_dialog_update_links')),
        );
        await _drainIo(
          tester,
          until: () => find.text('撤销').evaluate().isNotEmpty,
        );

        expect(
          fixture.fileVault.layout.fileOf('书单/书单.md').existsSync(),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.directoryOf('读书').existsSync(),
          isFalse,
        );
        expect(
          fixture.fileVault.layout.fileOf('主页.md').readAsStringSync(),
          '导航：[[书单]] 与 [导读](书单/书单.md)',
        );

        // Single-step undo from bottom toast reverts folder, folder note, and links.
        await tester.tap(find.text('撤销'));
        await _drainIo(
          tester,
          until: () => find.text('已撤销上次改名/移动。').evaluate().isNotEmpty,
        );
        expect(
          fixture.fileVault.layout.fileOf('读书/读书.md').existsSync(),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.directoryOf('书单').existsSync(),
          isFalse,
        );
        expect(
          fixture.fileVault.layout.fileOf('主页.md').readAsStringSync(),
          '导航：[[读书]] 与 [导读](读书/读书.md)',
        );

        // 2. Standalone folder note rename shows live warning when breaking same-name status.
        fixture.lifecycle.updateFileFolderSettings(showFolderNotesInTree: true);
        fixture.workspace.fileWorkspace.explorer.expandFolder('读书');
        await tester.pumpAndSettle();

        await tester.tapAt(
          tester.getCenter(find.byKey(const Key('file_tree_row_读书/读书.md'))),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tree_ctx_rename')));
        await tester.pumpAndSettle();

        // Still same name -> no warning yet.
        expect(
          find.byKey(const Key('rename_folder_note_warning')),
          findsNothing,
        );

        // Typing a different name shows exact warning text live.
        await tester.enterText(
          find.byKey(const Key('rename_node_input')),
          '导读',
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('rename_folder_note_warning')),
          findsOneWidget,
        );
        expect(find.text('改名后将不再作为文件夹笔记'), findsOneWidget);

        // Cancel cleanly.
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'external folder rename does not auto-rewrite and exposes one-click 同步改名文件夹笔记 in External Changes panel',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_FolderNotesTestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.layout.directoryOf('读书').create(recursive: true);
          final folderNote = await fv.repository.createFolderNote('读书');
          await fv.repository.updateMarkdownFile(
            fileId: folderNote.fileId,
            bodyMd: '# 读书\n\n- [ ] 回顾书单\n\n关键词：folderNoteVisibleEverywhere',
          );
          await fv.repository.createNote(
            folderOsRelPath: '',
            title: '主页',
            bodyMd: '入口：[[读书]]、[[读书/读书]]、[导读](读书/读书.md)',
          );
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        // Verify folder notes behave as ordinary notes in Notes, Search, Tasks, and AGENTS.md.
        expect(
          fixture!.workspace.fileWorkspace.allNotes.map(
            (n) => n.record.osRelPath,
          ),
          contains('读书/读书.md'),
        );
        expect(
          fixture.workspace.fileWorkspace.allTasks.map((t) => t.title),
          contains('回顾书单'),
        );
        final searchHits = await tester.runAsync(
          () => fixture.workspace.fileWorkspace.searchFiles(
            'folderNoteVisibleEverywhere',
          ),
        );
        expect(searchHits!.map((h) => h.osRelPath), contains('读书/读书.md'));
        final agentsTemplate = VaultAgentsDocGenerator.renderTemplate(
          fixture.lifecycle.settings.fileVaultFolders,
        );
        expect(agentsTemplate, contains('文件夹笔记'));
        expect(agentsTemplate, contains('<文件夹>/<同名>.md'));
        expect(agentsTemplate, isNot(contains('folderNoteVisibleEverywhere')));

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // Externally rename folder `读书/` -> `书单/` on disk and run scanAndDerive().
        await tester.runAsync(() async {
          await fixture.fileVault.layout
              .directoryOf('读书')
              .rename(fixture.fileVault.layout.absolutePathOf('书单'));
          await fixture.fileVault.scanAndDerive();
        });
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('explorer_external_changes_slot'))
              .evaluate()
              .isNotEmpty,
        );

        // Must NOT auto-rewrite `书单/读书.md` or `主页.md`.
        expect(
          fixture.fileVault.layout.fileOf('书单/读书.md').existsSync(),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.fileOf('书单/书单.md').existsSync(),
          isFalse,
        );
        expect(
          fixture.fileVault.layout.fileOf('主页.md').readAsStringSync(),
          '入口：[[读书]]、[[读书/读书]]、[导读](读书/读书.md)',
        );

        // Open External Changes review panel via sidebar badge.
        final slotFinder = find.byKey(
          const Key('explorer_external_changes_slot'),
        );
        expect(slotFinder, findsOneWidget);
        await tester.tap(slotFinder);
        await _drainIo(tester);

        expect(
          find.byKey(const Key('external_changes_dialog')),
          findsOneWidget,
        );
        final syncBtnFinder = find.byKey(
          const Key('external_change_detail_sync_folder_note'),
        );
        expect(syncBtnFinder, findsOneWidget);
        expect(find.text('同步改名文件夹笔记'), findsWidgets);

        await tester.tap(syncBtnFinder);
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('external_change_detail_sync_folder_note'))
              .evaluate()
              .isEmpty,
        );

        expect(
          fixture.fileVault.layout.fileOf('书单/书单.md').existsSync(),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.fileOf('书单/读书.md').existsSync(),
          isFalse,
        );
        expect(
          fixture.fileVault.layout.fileOf('主页.md').readAsStringSync(),
          '入口：[[书单]]、[[书单/书单]]、[导读](书单/书单.md)',
        );
        expect(fixture.workspace.fileWorkspace.activeToast?.actionLabel, '撤销');
      },
    );

    testWidgets(
      'mobile files page shows folder note entry at top when entering a folder with a folder note and opens it on tap',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _FolderNotesTestFixture.create(isMobile: true),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.layout.directoryOf('读书').create(recursive: true);
          await fv.layout.directoryOf('杂记').create(recursive: true);
          final folderNote = await fv.repository.createFolderNote('读书');
          await fv.repository.updateMarkdownFile(
            fileId: folderNote.fileId,
            bodyMd: '# 读书\n\n这是移动端文件夹导航页内容。',
          );
          await fv.repository.createNote(
            folderOsRelPath: '读书',
            title: '章节一',
            bodyMd: '# 章节一',
          );
          await fv.repository.createNote(
            folderOsRelPath: '杂记',
            title: 'README',
            bodyMd: '# README',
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

        // Switch to mobile 文件 tab.
        await tester.tap(find.byKey(const Key('nav_explorer')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_files_page')), findsOneWidget);

        // Root has no folder note entry.
        expect(find.byKey(const Key('mobile_folder_note_entry')), findsNothing);

        // Enter folder `读书` -> folder note entry appears at top above regular items.
        await tester.tap(find.byKey(const Key('mobile_folder_item_读书')));
        await tester.pumpAndSettle();

        final topEntryFinder = find.byKey(
          const Key('mobile_folder_note_entry'),
        );
        final childFileFinder = find.byKey(
          const Key('mobile_file_item_读书/章节一.md'),
        );
        expect(topEntryFinder, findsOneWidget);
        expect(childFileFinder, findsOneWidget);
        expect(
          find.byKey(const Key('mobile_file_item_读书/读书.md')),
          findsNothing,
        );
        expect(
          tester.getTopLeft(topEntryFinder).dy,
          lessThan(tester.getTopLeft(childFileFinder).dy),
        );
        expectNoForbiddenJargon(tester, 'mobile_folder_note_entry');

        // Tapping folder note entry opens fullscreen opener with folder note content.
        await tester.tap(topEntryFinder);
        await _drainIo(tester);
        expect(find.textContaining('这是移动端文件夹导航页内容'), findsOneWidget);

        // Pop back and navigate to root via breadcrumb, then enter `杂记` (only README.md).
        await tester.tap(find.byKey(const Key('mobile_opener_back_button')));
        await _drainIo(
          tester,
          until: () =>
              find.byKey(const Key('mobile_files_page')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(const Key('mobile_breadcrumb_root')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('mobile_folder_item_杂记')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('mobile_folder_note_entry')), findsNothing);
        expect(
          find.byKey(const Key('mobile_file_item_杂记/README.md')),
          findsOneWidget,
        );
      },
    );

    test('resolveFolderNoteOsRelPath respects caseInsensitive: false without duplicating vault_files and preserves real disk casing for unindexed case variants', () async {
      final tempRoot = Directory.systemTemp.createTempSync(
        'blink_folder_note_fallback_',
      );
      addTearDown(() {
        if (tempRoot.existsSync()) {
          tempRoot.deleteSync(recursive: true);
        }
      });

      final dataRoot = Directory(
        '${tempRoot.path}${Platform.pathSeparator}data',
      )..createSync(recursive: true);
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

      // 1. Strict case-sensitive vault (`caseInsensitive: false`) with indexed `Docs/docs.md`.
      final strictDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}strict_vault',
      );
      final strictVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: strictDir,
          expectedChannel: BlinkChannel.blinkDev,
          caseInsensitive: false,
        ),
      );
      addTearDown(strictVault.close);

      await strictVault.layout.directoryOf('Docs').create(recursive: true);
      final lowerNote = await strictVault.repository.createNote(
        folderOsRelPath: 'Docs',
        title: 'docs',
        bodyMd: '# lowercase docs',
      );

      expect(resolveFolderNoteOsRelPath(strictVault, 'Docs'), isNull);

      final strictExplorer = FileExplorerController(vault: strictVault);
      addTearDown(strictExplorer.dispose);
      final docsNode = strictExplorer.nodeByPath('Docs');
      expect(docsNode, isNotNull);
      expect(docsNode!.hasFolderNote, isFalse);
      expect(docsNode.folderNoteOsRelPath, isNull);

      strictExplorer.expandFolder('Docs');
      final childNode = strictExplorer.nodeByPath('Docs/docs.md');
      expect(childNode, isNotNull);
      expect(childNode!.isFolderNote, isFalse);

      // Attempting `createOrOpenFolderNote('Docs')` must NOT fabricate `Docs/Docs.md`
      // or insert a duplicate `vault_files` row pointing to `Docs/docs.md`.
      final strictWorkspace = FileWorkspaceController(
        lifecycle: lifecycle,
        filePicker: _FakeFilePicker(),
        shellLauncher: RecordingOsShellLauncher(),
        openerRegistry: FileOpenerRegistry(),
      );
      addTearDown(strictWorkspace.dispose);
      await strictWorkspace.attachVault(strictVault, startWatcher: false);
      await strictWorkspace.createOrOpenFolderNote('Docs');

      final docsRowsAfter = strictVault.index.activeUnder('Docs');
      expect(
        docsRowsAfter.where((r) => r.osRelPath == 'Docs/docs.md'),
        hasLength(1),
      );
      expect(
        strictVault.index.byId(lowerNote.fileId)?.osRelPath,
        'Docs/docs.md',
      );
      expect(
        strictVault.layout.fileOf('Docs/docs.md').readAsStringSync(),
        '# lowercase docs',
      );
      // On case-insensitive host OSes (Windows/macOS), Docs/Docs.md cannot coexist
      // with Docs/docs.md so strictly 1 row must remain (no duplicate row inserted).
      if (Platform.isWindows || Platform.isMacOS) {
        expect(docsRowsAfter, hasLength(1));
      }

      // 2. Case-insensitive vault (`caseInsensitive: true`) with UNINDEXED `Docs/docs.md`.
      final insensitiveDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}ci_vault',
      );
      final ciVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: insensitiveDir,
          expectedChannel: BlinkChannel.blinkDev,
          caseInsensitive: true,
        ),
      );
      addTearDown(ciVault.close);

      await ciVault.layout.directoryOf('Docs').create(recursive: true);
      // Write directly to disk without scanning/indexing!
      await ciVault.layout
          .fileOf('Docs/docs.md')
          .writeAsString('# unindexed docs');
      expect(ciVault.index.activeUnder('Docs'), isEmpty);

      expect(resolveFolderNoteOsRelPath(ciVault, 'Docs'), 'Docs/docs.md');

      final ciExplorer = FileExplorerController(vault: ciVault);
      addTearDown(ciExplorer.dispose);
      expect(
        ciExplorer.nodeByPath('Docs')?.folderNoteOsRelPath,
        'Docs/docs.md',
      );

      final ciWorkspace = FileWorkspaceController(
        lifecycle: lifecycle,
        filePicker: _FakeFilePicker(),
        shellLauncher: RecordingOsShellLauncher(),
        openerRegistry: FileOpenerRegistry(),
      );
      addTearDown(ciWorkspace.dispose);
      // Bind vault without scanning away the unindexed file first.
      await ciWorkspace.attachVault(ciVault, startWatcher: false);
      // Verify another freshly dropped unindexed case-variant folder note opens with real disk casing.
      await ciVault.layout.directoryOf('Guides').create(recursive: true);
      await ciVault.layout
          .fileOf('Guides/guides.md')
          .writeAsString('# unindexed guides');
      expect(ciVault.index.activeUnder('Guides'), isEmpty);

      final openedRecord = await ciWorkspace.createOrOpenFolderNote(
        'Guides',
        openInTab: false,
      );
      expect(openedRecord, isNotNull);
      expect(openedRecord!.osRelPath, 'Guides/guides.md');
      expect(ciVault.index.activeUnder('Guides'), hasLength(1));

      final scanResult = await ciVault.scanAndDerive();
      expect(scanResult.scan.movedFiles, isEmpty);
      expect(ciVault.index.activeUnder('Guides'), hasLength(1));
    });

    test('Layer 1 ignore rules prevent resolveFolderNoteOsRelPath, createOrOpenFolderNote, explorer, and mobile from classifying or indexing ignored X/X.md', () async {
      final fixture = await _FolderNotesTestFixture.create();
      addTearDown(fixture.dispose);

      final fv = fixture.fileVault;
      await fv.layout.directoryOf('Docs').create(recursive: true);
      await fv.layout.directoryOf('Drafts').create(recursive: true);
      await fv.layout
          .fileOf('Docs/Docs.md')
          .writeAsString('# Docs\n\nignoredClientFolderNoteToken96');
      await fv.repository.createNote(
        folderOsRelPath: 'Docs',
        title: 'keep',
        bodyMd: '# Keep\n\nvisibleKeepToken96',
      );

      await fv.saveRules(
        VaultRulesConfig.defaults().copyWith(
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              id: 'ignore-docs-note',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'Docs/Docs.md',
            ),
            VaultIgnoreRule.create(
              id: 'ignore-drafts-note',
              kind: VaultIgnoreRuleKind.glob,
              pattern: 'Drafts/*.md',
            ),
          ],
        ),
      );
      await fixture.workspace.fileWorkspace.refreshAll();

      // Pure resolver & repository never treat ignored X/X.md as a folder note.
      expect(fv.repository.findFolderNote('Docs'), isNull);
      expect(resolveFolderNoteOsRelPath(fv, 'Docs'), isNull);
      expect(fv.index.activeByOsRelPath('Docs/Docs.md'), isNull);

      // Explorer tree does not classify `Docs` as having a folder note and
      // hides ignored `Docs/Docs.md` even when showFolderNotesInTree is true.
      final explorer = fixture.workspace.fileWorkspace.explorer;
      explorer.setShowFolderNotesInTree(true);
      explorer.expandFolder('Docs');
      final docsNode = explorer.nodeByPath('Docs');
      expect(docsNode, isNotNull);
      expect(docsNode!.hasFolderNote, isFalse);
      expect(docsNode.folderNoteOsRelPath, isNull);
      expect(explorer.nodeByPath('Docs/Docs.md'), isNull);
      expect(explorer.nodeByPath('Docs/keep.md'), isNotNull);
      expect(explorer.revealPath('Docs/Docs.md'), isFalse);

      // Attempting `createOrOpenFolderNote` on `Docs` (ignored existing disk
      // file) or `Drafts` (ignored candidate path) returns null cleanly,
      // leaves disk untouched, and never inserts into `vault_files` or FTS.
      final docsAttempt = await fixture.workspace.fileWorkspace
          .createOrOpenFolderNote('Docs');
      expect(docsAttempt, isNull);
      expect(fixture.workspace.bannerMessage, contains('忽略规则'));
      expect(
        fv.layout.fileOf('Docs/Docs.md').readAsStringSync(),
        '# Docs\n\nignoredClientFolderNoteToken96',
      );
      expect(fv.index.activeByOsRelPath('Docs/Docs.md'), isNull);
      expect(
        await fv.search.search(
          'ignoredClientFolderNoteToken96',
          includeExcluded: true,
        ),
        isEmpty,
      );

      final draftsAttempt = await fixture.workspace.fileWorkspace
          .createOrOpenFolderNote('Drafts');
      expect(draftsAttempt, isNull);
      expect(fv.layout.fileOf('Drafts/Drafts.md').existsSync(), isFalse);
      expect(fv.index.activeByOsRelPath('Drafts/Drafts.md'), isNull);

      // Mobile controller also omits ignored `Docs/Docs.md` from folder note
      // header and directory entries.
      final mobile = MobileFilesController(
        workspace: fixture.workspace,
        shareAdapter: const NoopMobileShareAdapter(),
      );
      addTearDown(mobile.dispose);
      mobile.enterFolder('Docs');
      expect(mobile.currentFolderNote, isNull);
      expect(
        mobile.entries.map((e) => e.osRelPath),
        equals(<String>['Docs/keep.md']),
      );
    });

    testWidgets(
      'Settings -> 文件与文件夹 renders both folder-note toggle and vault rules panel without overflow, and generated AGENTS.md preserves #92 convention and #96 meta-doc scope',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_FolderNotesTestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          await VaultAgentsDocGenerator.writeAtomically(
            vaultDir: fixture!.fileVault.layout.root,
            folders: fixture.lifecycle.settings.fileVaultFolders,
            fileVault: fixture.fileVault,
          );
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        // Verify AGENTS.md preserves #92's folder-note convention AND #96's
        // default Layer 2 workspace meta-doc scope.
        final agentsText = fixture!.fileVault.layout
            .fileOf('AGENTS.md')
            .readAsStringSync();
        expect(agentsText, contains('文件夹笔记'));
        expect(agentsText, contains('<文件夹>/<同名>.md'));
        expect(
          fixture.workspace.fileWorkspace.workspaceMetaDocs.map(
            (r) => r.relPath,
          ),
          contains('AGENTS.md'),
        );
        expect(
          fixture.workspace.fileWorkspace.allNotes.map((n) => n.record.relPath),
          isNot(contains('AGENTS.md')),
        );
        final defaultSearch = await tester.runAsync(
          () => fixture.fileVault.search.search('文件夹笔记'),
        );
        expect(
          defaultSearch!.map((h) => h.relPath),
          isNot(contains('AGENTS.md')),
        );
        final expandedSearch = await tester.runAsync(
          () => fixture.fileVault.search.search('文件夹笔记', includeExcluded: true),
        );
        expect(expandedSearch!.map((h) => h.relPath), contains('AGENTS.md'));

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        fixture.workspace.openSettingsCategory(
          SettingsCategory.filesAndFolders,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Both #92's toggle and #96's rules section coexist cleanly in Settings.
        final folderNoteToggle = find.byKey(
          const Key('settings_show_folder_notes_switch'),
        );
        await tester.ensureVisible(folderNoteToggle);
        await tester.pumpAndSettle();
        expect(folderNoteToggle, findsOneWidget);

        final rulesSection = find.byKey(
          const Key('settings_vault_rules_section'),
        );
        await tester.ensureVisible(rulesSection);
        await tester.pumpAndSettle();
        expect(rulesSection, findsOneWidget);
        expect(
          find.byKey(const Key('settings_ignore_rules_section')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('settings_sync_size_limit_section')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('settings_meta_docs_section')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('settings_directory_scopes_section')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('settings_open_meta_doc_AGENTS.md')),
          findsOneWidget,
        );

        // Also verify narrow desktop viewport (760x600) has zero overflow.
        tester.view.physicalSize = const Size(760, 600);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expectNoForbiddenJargon(tester, 'settings_files_and_folders_92_96');
      },
    );
  });
}
