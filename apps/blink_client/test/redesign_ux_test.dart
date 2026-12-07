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
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';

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

class _FakeImmersiveWindowAdapter extends _NoopWindowAdapter
    implements DesktopWindowChromeAdapter {
  int startDragCalls = 0;
  int toggleMaximizeCalls = 0;

  @override
  bool get supportsCustomWindowChrome => true;

  @override
  bool get usesLeadingSystemWindowControls => false;

  @override
  Future<void> startDragging() async {
    startDragCalls++;
  }

  @override
  Future<void> toggleMaximize() async {
    toggleMaximizeCalls++;
  }

  @override
  Future<bool> isMaximized() async => false;

  @override
  Stream<bool> get maximizedChanges => const Stream<bool>.empty();

  @override
  Future<void> showSystemMenu(Offset position) async {}

  @override
  void setMaximizeButtonBounds(Rect? bounds) {}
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

const List<String> _forbiddenUiJargon = <String>[
  '采集流',
  'BFM',
  '内生柔性待办',
  '单文件夹便携库',
  '开放镜像',
  'VACUUM INTO',
  'FTS5',
];

void _expectNoRenderedJargon(WidgetTester tester, {required String screen}) {
  final textWidgets = tester.widgetList<Text>(find.byType(Text));
  for (final widget in textWidgets) {
    final text = widget.data ?? widget.textSpan?.toPlainText() ?? '';
    for (final term in _forbiddenUiJargon) {
      expect(
        text.contains(term),
        isFalse,
        reason: 'Forbidden jargon "$term" found in Text "$text" on $screen',
      );
    }
  }
  final richWidgets = tester.widgetList<RichText>(find.byType(RichText));
  for (final widget in richWidgets) {
    final text = widget.text.toPlainText();
    for (final term in _forbiddenUiJargon) {
      expect(
        text.contains(term),
        isFalse,
        reason: 'Forbidden jargon "$term" found in RichText "$text" on $screen',
      );
    }
  }
}

void main() {
  group('Note-First Redesign UX & Feishu 3-Pane regression tests (#57)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('blink_redesign_ux_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    Future<
      ({
        DesktopLifecycleController lifecycle,
        FileVault fileVault,
        BlinkWorkspaceController workspace,
      })
    >
    createFixture(
      WidgetTester tester, {
      BlinkNavDestination initialDestination = BlinkNavDestination.memos,
      DesktopWindowAdapter? windowAdapter,
      bool quiet = true,
    }) async {
      final paths = BlinkPaths(dataRoot: tempDir);
      final buildInfo = BlinkBuildInfo.normalized(
        channel: 'blink-dev',
        identity: 'blink-dev',
        version: '0.1.0-dev.202611280100',
        gitSha: 'abcdef123456',
      );
      final lifecycle = DesktopLifecycleController(
        buildInfo: buildInfo,
        paths: paths,
        settingsStore: DesktopSettingsStore(file: paths.desktopSettingsFile),
        windowAdapter: windowAdapter ?? _NoopWindowAdapter(),
        trayAdapter: _NoopTrayAdapter(),
      );
      await lifecycle.initializeStartup(
        LaunchOptions(mode: LaunchMode.normal, quiet: quiet),
      );
      final fileVault = (await tester.runAsync(
        () => FileVault.create(
          FileVaultConfig(
            vaultDir: paths.vaultDir,
            expectedChannel: BlinkChannel.blinkDev,
          ),
        ),
      ))!;
      final workspace = BlinkWorkspaceController(
        lifecycle: lifecycle,
        filePicker: const NoopBlinkFilePicker(),
        initialFileVault: fileVault,
        initialDestination: initialDestination,
      );
      await tester.runAsync(() => workspace.initialize());
      addTearDown(() async {
        await tester.runAsync(() async {
          await workspace.flushAndCloseForShutdown();
          if (fileVault.isOpen) {
            await fileVault.close();
          }
        });
        workspace.dispose();
      });
      return (lifecycle: lifecycle, fileVault: fileVault, workspace: workspace);
    }

    testWidgets(
      'Feishu 3-pane layout renders persistent contextual Resource Sidebar across ALL 6 modules and collapses/expands cleanly at 1280x800 and 960x640',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(tester);
        await tester.runAsync(() async {
          await fixture.workspace.fileWorkspace.createBlink(
            bodyMd: '晨间想法 #灵感\n- [ ] 整理设计稿',
          );
          await fixture.workspace.fileWorkspace.createNewNote(
            title: '项目周报',
            bodyMd: '# 项目周报\n本周完成三栏布局重构。',
          );
        });

        for (final size in const <Size>[Size(1280, 800), Size(960, 640)]) {
          tester.view.physicalSize = size;
          fixture.workspace.setSidebarCollapsed(false);
          fixture.workspace.setDestination(BlinkNavDestination.memos);

          await tester.pumpWidget(
            BlinkApp(
              controller: fixture.lifecycle,
              workspaceController: fixture.workspace,
            ),
          );
          await tester.pumpAndSettle();

          // Unconfigured sync must NOT render the global top sync banner.
          expect(find.byKey(const Key('sync_status_capsule')), findsNothing);
          expect(find.byKey(const Key('rail_sync_status_dot')), findsOneWidget);

          final moduleChecks =
              <({Key navKey, Key sidebarItemKey, String label})>[
                (
                  navKey: const Key('nav_explorer'),
                  sidebarItemKey: const Key('file_explorer_sidebar'),
                  label: 'explorer',
                ),
                (
                  navKey: const Key('nav_memos'),
                  sidebarItemKey: const Key('memos_filter_today'),
                  label: 'memos',
                ),
                (
                  navKey: const Key('nav_notes'),
                  sidebarItemKey: const Key('new_note_button'),
                  label: 'notes',
                ),
                (
                  navKey: const Key('nav_tasks'),
                  sidebarItemKey: const Key('global_tasks_status_open'),
                  label: 'tasks',
                ),
                (
                  navKey: const Key('nav_files'),
                  sidebarItemKey: const Key('files_filter_image'),
                  label: 'media',
                ),
                (
                  navKey: const Key('nav_settings'),
                  sidebarItemKey: const Key('settings_cat_general'),
                  label: 'settings',
                ),
              ];

          for (final check in moduleChecks) {
            await tester.tap(find.byKey(check.navKey));
            await tester.pumpAndSettle();

            expect(
              tester.takeException(),
              isNull,
              reason: 'Overflow or exception on ${check.label} at $size',
            );
            expect(find.byKey(const Key('desktop_nav_rail')), findsOneWidget);
            expect(
              find.byKey(const Key('resource_sidebar_pane')),
              findsOneWidget,
              reason: 'Missing Pane 2 sidebar on ${check.label} at $size',
            );
            expect(
              find.byKey(const Key('pane_divider_sidebar')),
              findsOneWidget,
            );
            expect(find.byKey(check.sidebarItemKey), findsOneWidget);
          }

          // Collapse sidebar via button on Settings, verify expand button restores it.
          await tester.tap(
            find.byKey(const Key('settings_sidebar_collapse_button')),
          );
          await tester.pumpAndSettle();
          expect(fixture.workspace.sidebarCollapsed, isTrue);
          expect(find.byKey(const Key('resource_sidebar_pane')), findsNothing);
          expect(
            find.byKey(const Key('settings_sidebar_expand_button')),
            findsOneWidget,
          );

          await tester.tap(
            find.byKey(const Key('settings_sidebar_expand_button')),
          );
          await tester.pumpAndSettle();
          expect(fixture.workspace.sidebarCollapsed, isFalse);
          expect(
            find.byKey(const Key('resource_sidebar_pane')),
            findsOneWidget,
          );

          // Collapse & expand via Ctrl+\ keyboard shortcut.
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.backslash);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pumpAndSettle();
          expect(fixture.workspace.sidebarCollapsed, isTrue);
          expect(find.byKey(const Key('resource_sidebar_pane')), findsNothing);

          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.backslash);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pumpAndSettle();
          expect(fixture.workspace.sidebarCollapsed, isFalse);
          expect(
            find.byKey(const Key('resource_sidebar_pane')),
            findsOneWidget,
          );
        }
      },
    );

    testWidgets(
      'Categorized Settings renders ONLY active category on desktop and supports 2-level drill-down on mobile 390x844',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(
          tester,
          initialDestination: BlinkNavDestination.settings,
        );

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // 1. General only.
        expect(find.byKey(const Key('settings_section')), findsOneWidget);
        expect(find.byKey(const Key('vault_settings_section')), findsNothing);
        expect(find.byKey(const Key('sync_settings_section')), findsNothing);
        expect(find.byKey(const Key('about_section')), findsNothing);

        // Persist default note editor mode in General Settings.
        expect(
          find.byKey(const Key('editor_default_mode_toggle')),
          findsOneWidget,
        );
        await tester.tap(find.text('源代码'));
        await tester.pumpAndSettle();
        expect(fixture.workspace.noteEditorMode, NoteEditorMode.source);
        expect(
          fixture.lifecycle.settings.defaultNoteEditorMode,
          NoteEditorMode.source,
        );

        // 2. Storage & Backup only.
        await tester.tap(find.byKey(const Key('settings_cat_storage')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('vault_settings_section')), findsOneWidget);
        expect(find.byKey(const Key('settings_section')), findsNothing);
        expect(find.byKey(const Key('sync_settings_section')), findsNothing);
        expect(find.byKey(const Key('about_section')), findsNothing);

        // 3. Multi-device Sync only.
        await tester.tap(find.byKey(const Key('settings_cat_sync')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('sync_settings_section')), findsOneWidget);
        expect(find.byKey(const Key('settings_section')), findsNothing);
        expect(find.byKey(const Key('vault_settings_section')), findsNothing);
        expect(find.byKey(const Key('about_section')), findsNothing);

        // 4. About BLINK only.
        await tester.tap(find.byKey(const Key('settings_cat_about')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('about_section')), findsOneWidget);
        expect(find.byKey(const Key('settings_section')), findsNothing);
        expect(find.byKey(const Key('vault_settings_section')), findsNothing);
        expect(find.byKey(const Key('sync_settings_section')), findsNothing);

        // Switch viewport to mobile 390x844 -> 2-level drill-down Settings.
        tester.view.physicalSize = const Size(390, 844);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('mobile_settings_general')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_settings_storage')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('mobile_settings_sync')), findsOneWidget);
        expect(find.byKey(const Key('mobile_settings_files')), findsNothing);
        expect(find.byKey(const Key('mobile_settings_about')), findsOneWidget);

        // Drill into Storage from Mobile Settings and return cleanly.
        await tester.tap(find.byKey(const Key('mobile_settings_storage')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('vault_settings_section')), findsOneWidget);
        expect(
          find.byKey(const Key('mobile_settings_back_button')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await tester.tap(find.byKey(const Key('mobile_settings_back_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_settings_storage')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'Quick Blink flow creates card and non-destructively promotes blink to Note with backlink (INV-01)',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(tester);
        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        const memoBody = '闪念胶囊：把零散灵感沉淀为长期结构化笔记 #思考';
        await tester.enterText(
          find.byKey(const Key('file_memo_composer_input')),
          memoBody,
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('file_memo_submit_button')));
        await drainRealIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.allBlinks.length == 1,
        );

        expect(fixture.workspace.fileWorkspace.allBlinks, hasLength(1));
        final blink = fixture.workspace.fileWorkspace.allBlinks.first;
        expect(
          find.byKey(Key('file_blink_card_${blink.record.fileId}')),
          findsOneWidget,
        );

        // Non-destructively promote blink to a long-form note.
        await tester.tap(
          find.byKey(Key('file_blink_more_${blink.record.fileId}')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('转为笔记'));
        await drainRealIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.allNotes.length == 1,
        );

        expect(fixture.workspace.destination, BlinkNavDestination.notes);
        expect(fixture.workspace.fileWorkspace.allNotes, hasLength(1));
        final promotedTab = fixture.workspace.fileWorkspace.activeTab;
        expect(promotedTab, isNotNull);
        final promotedBody = fixture.fileVault.layout
            .fileOf(promotedTab!.osRelPath)
            .readAsStringSync();
        expect(promotedBody, contains(memoBody));
        expect(promotedBody, contains('> 来源小记：[['));
        expect(promotedBody, contains('|查看原小记]]'));
        expect(find.byKey(const Key('blink_markdown_editor')), findsOneWidget);

        // INV-01: original blink file MUST remain completely intact and untouched!
        final originalFile = fixture.fileVault.layout.fileOf(
          blink.record.osRelPath,
        );
        expect(originalFile.existsSync(), isTrue);
        expect(originalFile.readAsStringSync(), memoBody);
      },
    );

    testWidgets(
      'Simplified Mobile UX (390x844): 4-tab bottom nav, hidden sync banner, blink composer, and full-screen pushed file editor',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(tester);
        await tester.runAsync(
          () => fixture.workspace.fileWorkspace.createNewNote(
            folderOsRelPath: '',
            title: '移动端长文笔记',
            bodyMd: '# 移动端长文笔记\n支持所见即所得全屏专注编辑。',
          ),
        );

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        // Quiet sync hides top banner when unconfigured.
        expect(find.byKey(const Key('sync_status_capsule')), findsNothing);
        // 4-tab mobile bottom nav (`小记`, `文件`, `待办`, `设置`).
        expect(find.byKey(const Key('mobile_bottom_nav')), findsOneWidget);
        expect(find.byKey(const Key('nav_memos')), findsOneWidget);
        expect(find.byKey(const Key('nav_explorer')), findsOneWidget);
        expect(find.byKey(const Key('nav_tasks')), findsOneWidget);
        expect(find.byKey(const Key('nav_settings')), findsOneWidget);
        expect(find.byKey(const Key('nav_notes')), findsNothing);
        expect(find.byKey(const Key('nav_files')), findsNothing);

        // Format 2 blink composer renders cleanly with zero BFM jargon.
        expect(
          find.byKey(const Key('file_memo_composer_input')),
          findsOneWidget,
        );
        expect(find.textContaining('BFM'), findsNothing);

        // Switch to Files -> tap note pushes full-screen editor.
        await tester.tap(find.byKey(const Key('nav_explorer')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_files_page')), findsOneWidget);
        expect(find.byKey(const Key('file_tab_bar')), findsNothing);
        expect(find.text('移动端长文笔记'), findsWidgets);

        await tester.tap(find.text('移动端长文笔记').first);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('mobile_fullscreen_opener_page')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('file_tab_bar')), findsNothing);
        expect(find.byKey(const Key('blink_markdown_editor')), findsOneWidget);
        expect(find.byKey(const Key('editor_mode_toggle')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Zero-jargon regression: all 6 modules and all 4 Settings categories render zero internal engineering terms',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(tester);
        await tester.runAsync(() async {
          await fixture.workspace.fileWorkspace.createBlink(
            bodyMd: '今天散步想到一个好点子\n- [ ] 写下来',
          );
          await fixture.workspace.fileWorkspace.createNewNote(
            title: '阅读笔记',
            bodyMd: '# 阅读笔记\n保持简洁直觉的交互体验。',
          );
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        _expectNoRenderedJargon(tester, screen: 'memos');

        await tester.tap(find.byKey(const Key('nav_explorer')));
        await tester.pumpAndSettle();
        _expectNoRenderedJargon(tester, screen: 'explorer');

        await tester.tap(find.byKey(const Key('nav_notes')));
        await tester.pumpAndSettle();
        _expectNoRenderedJargon(tester, screen: 'notes');

        await tester.tap(find.byKey(const Key('nav_tasks')));
        await tester.pumpAndSettle();
        _expectNoRenderedJargon(tester, screen: 'tasks');

        await tester.tap(find.byKey(const Key('nav_files')));
        await tester.pumpAndSettle();
        _expectNoRenderedJargon(tester, screen: 'media');

        await tester.tap(find.byKey(const Key('nav_settings')));
        await tester.pumpAndSettle();
        _expectNoRenderedJargon(tester, screen: 'settings/general');

        await tester.tap(find.byKey(const Key('settings_cat_storage')));
        await tester.pumpAndSettle();
        _expectNoRenderedJargon(tester, screen: 'settings/storage');

        await tester.tap(find.byKey(const Key('settings_cat_sync')));
        await tester.pumpAndSettle();
        _expectNoRenderedJargon(tester, screen: 'settings/sync');

        await tester.tap(find.byKey(const Key('settings_cat_about')));
        await tester.pumpAndSettle();
        _expectNoRenderedJargon(tester, screen: 'settings/about');

        // Also check Search Modal for zero jargon.
        await tester.tap(find.byKey(const Key('open_search_button')));
        await tester.pumpAndSettle();
        _expectNoRenderedJargon(tester, screen: 'search_modal');
      },
    );

    testWidgets(
      'P0 #1 (INV-01): disposed BlinkMarkdownEditor never overwrites newer file edit on shutdown',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(
          tester,
          initialDestination: BlinkNavDestination.notes,
        );
        final note = (await tester.runAsync(
          () => fixture.workspace.fileWorkspace.createNewNote(
            title: '初始笔记',
            bodyMd: '# 初始笔记\n- [ ] 完成核对',
          ),
        ))!;

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // Switch to Source mode, enter dirty text (<600ms debounce), then immediately navigate away so editor disposes.
        await tester.tap(find.byKey(const Key('editor_mode_toggle')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '# 过期脏文本\n- [ ] 完成核对',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('nav_tasks')));
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.fileWorkspace.allNotes.any(
                (n) => n.displayTitle.contains('过期脏文本'),
              ) &&
              fixture.fileVault.layout
                  .fileOf(note.osRelPath)
                  .readAsStringSync()
                  .contains('过期脏文本'),
        );

        // A newer edit lands on disk (e.g. toggling a task or sync update).
        await tester.runAsync(
          () => fixture.fileVault.repository.updateMarkdownFile(
            fileId: note.fileId,
            bodyMd: '# 待办更新后的最新正文\n- [x] 完成核对',
          ),
        );

        // Shutdown flush MUST NOT let the disposed editor overwrite the newer file state.
        await tester.runAsync(
          () => fixture.workspace.flushAndCloseForShutdown(),
        );

        final persisted = fixture.fileVault.layout
            .fileOf(note.osRelPath)
            .readAsStringSync();
        expect(persisted, '# 待办更新后的最新正文\n- [x] 完成核对');
      },
    );

    testWidgets(
      'P1 #2 (AC-02): unsaved note edit flushes cleanly when switching tabs <500ms before shutdown',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(
          tester,
          initialDestination: BlinkNavDestination.notes,
        );
        final note = (await tester.runAsync(
          () => fixture.workspace.fileWorkspace.createNewNote(
            title: '切页保存验证',
            bodyMd: '# 切页保存验证\n初始内容',
          ),
        ))!;

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('editor_mode_toggle')));
        await tester.pumpAndSettle();
        const draftText = '# 切页保存验证\n切页后立刻退出也不能丢失的笔记草稿 #inbox';
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          draftText,
        );
        await tester.pump();

        // Immediately switch to Settings (<500ms debounce) and shut down.
        await tester.tap(find.byKey(const Key('nav_settings')));
        await drainRealIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.allNotes.any(
            (n) =>
                n.record.fileId == note.fileId &&
                n.displayTitle == '切页保存验证' &&
                n.snippet.contains('切页后立刻退出也不能丢失的笔记草稿'),
          ),
        );
        await tester.runAsync(
          () => fixture.workspace.flushAndCloseForShutdown(),
        );

        final diskContent = fixture.fileVault.layout
            .fileOf(note.osRelPath)
            .readAsStringSync();
        expect(diskContent, draftText);
      },
    );

    testWidgets(
      'P2 #4: Ctrl+/ toggles and persists NoteEditorMode ONLY in Notes/Explorer with an active Markdown tab',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(
          tester,
          initialDestination: BlinkNavDestination.memos,
        );
        await tester.runAsync(
          () => fixture.workspace.fileWorkspace.createNewNote(
            title: '快捷键范围测试',
            bodyMd: '# 快捷键范围测试\n正文',
          ),
        );

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        for (final navKey in const <Key>[
          Key('nav_memos'),
          Key('nav_tasks'),
          Key('nav_files'),
          Key('nav_settings'),
        ]) {
          await tester.tap(find.byKey(navKey));
          await tester.pumpAndSettle();
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.slash);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pumpAndSettle();
          expect(fixture.workspace.noteEditorMode, NoteEditorMode.wysiwyg);
          expect(
            fixture.lifecycle.settings.defaultNoteEditorMode,
            NoteEditorMode.wysiwyg,
          );
        }

        // On Notes, Ctrl+/ toggles and persists NoteEditorMode.source cleanly.
        await tester.tap(find.byKey(const Key('nav_notes')));
        await tester.pumpAndSettle();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.slash);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(fixture.workspace.noteEditorMode, NoteEditorMode.source);
        expect(
          fixture.lifecycle.settings.defaultNoteEditorMode,
          NoteEditorMode.source,
        );
      },
    );

    testWidgets(
      'immersive desktop window chrome (138px trailing inset) renders memos & file-tab headers with zero overflow at 1280, 960, and 760',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final chromeAdapter = _FakeImmersiveWindowAdapter();
        final fixture = await createFixture(
          tester,
          windowAdapter: chromeAdapter,
          quiet: false,
        );
        late VaultFileRecord note;
        await tester.runAsync(() async {
          final blink = await fixture.workspace.fileWorkspace.createBlink(
            bodyMd: '沉浸式标题栏测试小记',
          );
          if (blink != null) {
            await fixture.workspace.fileWorkspace.moveToTrash(blink.osRelPath);
          }
          note = (await fixture.workspace.fileWorkspace.createNewNote(
            title: '沉浸式标题栏测试笔记',
            bodyMd: '# 沉浸式标题栏测试笔记\n正文内容',
          ))!;
        });
        fixture.workspace.clearBanner();
        fixture.workspace.fileWorkspace.clearToast();

        for (final size in const <Size>[
          Size(1280, 800),
          Size(960, 640),
          Size(760, 560),
        ]) {
          tester.view.physicalSize = size;
          fixture.workspace.setDestination(BlinkNavDestination.memos);
          fixture.workspace.selectMemoFilter(MemoFilterKind.all);
          await tester.pumpWidget(
            BlinkApp(
              controller: fixture.lifecycle,
              workspaceController: fixture.workspace,
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: 'Memos all at $size');
          expect(
            find.byKey(const Key('window_caption_buttons')),
            findsOneWidget,
          );

          // Memos Trash view with 138px trailing inset.
          fixture.workspace.selectMemoFilter(MemoFilterKind.trash);
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: 'Memos trash at $size',
          );
          expect(find.textContaining('30 天'), findsNothing);
          expect(find.text('清理已过期'), findsNothing);

          // File Multi-Tab Bar (top 44px) + Bottom Typora Toolbar (40px) with 138px trailing inset.
          fixture.workspace.setDestination(BlinkNavDestination.notes);
          fixture.workspace.selectNoteFilter(NoteFilterKind.all);
          fixture.workspace.fileWorkspace.openFile(note.fileId, activate: true);
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: 'Notes editor at $size',
          );

          final tabBarRect = tester.getRect(
            find.byKey(const Key('file_tab_bar')),
          );
          final captionRect = tester.getRect(
            find.byKey(const Key('window_caption_buttons')),
          );
          final newTabBtnRect = tester.getRect(
            find.byKey(const Key('file_tab_new_button')),
          );
          final dragSpaceWidth = captionRect.left - newTabBtnRect.right;
          expect(tabBarRect.top, 0.0, reason: 'Tab bar must start at y=0');
          expect(
            tabBarRect.height,
            kBlinkWindowChromeHeaderHeight,
            reason: 'Tab bar must match 44px chrome height at $size',
          );
          expect(
            newTabBtnRect.right,
            lessThanOrEqualTo(captionRect.left),
            reason:
                'New tab button must stay clear of caption buttons at $size',
          );
          expect(
            dragSpaceWidth,
            greaterThanOrEqualTo(32.0),
            reason: 'Usable blank drag space required in file tab bar at $size',
          );

          // Bottom editor toolbar sits at the bottom of the window (NOT top),
          // with zero clipping between format controls and right-side actions.
          final bottomToolbarRect = tester.getRect(
            find.byKey(const Key('note_editor_toolbar')),
          );
          expect(
            bottomToolbarRect.top,
            greaterThan(tabBarRect.bottom),
            reason: 'Editor toolbar must sit below top tab bar at $size',
          );
          expect(
            bottomToolbarRect.bottom,
            closeTo(size.height, 0.5),
            reason: 'Editor toolbar must be pinned at window bottom at $size',
          );
          expect(
            bottomToolbarRect.height,
            40.0,
            reason: 'Bottom editor toolbar must be 40px tall at $size',
          );

          final privRect = tester.getRect(
            find.byKey(const Key('note_editor_private_toggle')),
          );
          final moreRect = tester.getRect(
            find.byKey(const Key('note_editor_more_button')),
          );
          expect(
            moreRect.right,
            lessThanOrEqualTo(size.width),
            reason:
                'Bottom toolbar right edge must stay within viewport at $size',
          );

          for (final fmtKey in const <Key>[
            Key('note_fmt_heading'),
            Key('note_fmt_bold'),
            Key('note_fmt_italic'),
            Key('note_fmt_highlight'),
            Key('note_fmt_task'),
            Key('note_fmt_bullet'),
            Key('note_fmt_quote'),
            Key('note_fmt_code'),
          ]) {
            expect(
              find.byKey(fmtKey),
              findsOneWidget,
              reason: '$fmtKey should stay directly visible at $size',
            );
            final r = tester.getRect(find.byKey(fmtKey));
            expect(
              r.right,
              lessThanOrEqualTo(privRect.left),
              reason: '$fmtKey clipped into right controls at $size',
            );
          }

          // Rapid double-click on a tab or bottom format button must NOT trigger window maximize,
          // while dragging the blank space in the top tab bar DOES trigger window drag!
          final maxBefore = chromeAdapter.toggleMaximizeCalls;
          await tester.tap(find.byKey(Key('file_tab_${note.fileId}')));
          await tester.pump(const Duration(milliseconds: 40));
          await tester.tap(find.byKey(Key('file_tab_${note.fileId}')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const Key('note_fmt_heading')));
          await tester.pump(const Duration(milliseconds: 40));
          await tester.tap(find.byKey(const Key('note_fmt_heading')));
          await tester.pumpAndSettle();
          expect(
            chromeAdapter.toggleMaximizeCalls,
            maxBefore,
            reason:
                'Rapid double-click on tab or bottom toolbar button must not maximize at $size',
          );

          final dragBefore = chromeAdapter.startDragCalls;
          final blankCenter = Offset(
            (newTabBtnRect.right + captionRect.left) / 2,
            tabBarRect.center.dy,
          );
          await tester.dragFrom(blankCenter, const Offset(24, 0));
          await tester.pumpAndSettle();
          expect(
            chromeAdapter.startDragCalls,
            greaterThan(dragBefore),
            reason: 'Blank tab bar drag space must start window drag at $size',
          );

          // Notes Trash view with 138px trailing inset.
          fixture.workspace.selectNoteFilter(NoteFilterKind.trash);
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: 'Notes trash at $size',
          );
          expect(find.byKey(const Key('file_tab_bar')), findsOneWidget);
          expect(find.textContaining('30 天'), findsNothing);
          expect(find.text('清理已过期'), findsNothing);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await drainRealIo(tester);
      },
    );

    testWidgets(
      'Multi-Tab File Workbench: deduplicated tabs, +/x/Ctrl+W/middle-click/context-menu, Ctrl+Tab cycling, empty canvas, and draft flush on switch & close',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(
          tester,
          initialDestination: BlinkNavDestination.notes,
        );
        late VaultFileRecord noteA;
        late VaultFileRecord noteB;
        late VaultFileRecord noteC;
        await tester.runAsync(() async {
          noteA = (await fixture.workspace.fileWorkspace.createNewNote(
            title: '笔记甲',
            bodyMd: '# 笔记甲\n\n初始正文甲',
          ))!;
          noteB = (await fixture.workspace.fileWorkspace.createNewNote(
            title: '笔记乙',
            bodyMd: '# 笔记乙\n\n初始正文乙',
          ))!;
          noteC = (await fixture.workspace.fileWorkspace.createNewNote(
            title: '笔记丙',
            bodyMd: '# 笔记丙\n\n初始正文丙',
          ))!;
        });
        fixture.workspace.clearBanner();
        fixture.workspace.fileWorkspace.clearToast();

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        List<String> openTabIds() => fixture.workspace.fileWorkspace.openTabs
            .map((t) => t.fileId)
            .toList(growable: false);

        // 1. Three distinct active tabs open in order; re-clicking Note A focuses without duplicating.
        expect(openTabIds(), <String>[
          noteA.fileId,
          noteB.fileId,
          noteC.fileId,
        ]);
        expect(find.byKey(Key('file_tab_${noteA.fileId}')), findsOneWidget);
        expect(find.byKey(Key('file_tab_${noteB.fileId}')), findsOneWidget);
        expect(find.byKey(Key('file_tab_${noteC.fileId}')), findsOneWidget);

        await tester.tap(find.byKey(Key('file_note_tile_${noteA.fileId}')));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteA.fileId);
        expect(openTabIds(), <String>[
          noteA.fileId,
          noteB.fileId,
          noteC.fileId,
        ]);

        // 2. Unsaved edit in Tab A (<600ms debounce) flushes cleanly before switching to Tab B.
        await tester.tap(find.byKey(const Key('editor_mode_toggle')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '# 笔记甲已更新\n\n切换标签前自动落盘',
        );
        await tester.pump();
        await tester.tap(find.byKey(Key('file_tab_${noteB.fileId}')));
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.fileWorkspace.activeTabFileId == noteB.fileId &&
              fixture.workspace.fileWorkspace.allNotes.any(
                (n) =>
                    n.record.fileId == noteA.fileId &&
                    n.displayTitle == '笔记甲已更新',
              ),
        );

        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteB.fileId);
        expect(
          fixture.fileVault.layout.fileOf(noteA.osRelPath).readAsStringSync(),
          '# 笔记甲已更新\n\n切换标签前自动落盘',
        );

        // 3. Ctrl+Tab cycles forward (B -> C -> A) and Ctrl+Shift+Tab cycles backward (A -> C).
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteC.fileId);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteA.fileId);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteC.fileId);

        // 4. Clicking `+` opens a new tab; middle-clicking closes it cleanly.
        await tester.tap(find.byKey(const Key('file_tab_new_button')));
        await drainRealIo(tester, until: () => openTabIds().length == 4);
        expect(openTabIds(), hasLength(4));
        final createdTabId = openTabIds().last;
        expect(fixture.workspace.fileWorkspace.activeTabFileId, createdTabId);

        final createdTabCenter = tester.getCenter(
          find.byKey(Key('file_tab_$createdTabId')),
        );
        final middleClick = await tester.startGesture(
          createdTabCenter,
          kind: PointerDeviceKind.mouse,
          buttons: kMiddleMouseButton,
        );
        await middleClick.up();
        await drainRealIo(tester, until: () => openTabIds().length == 3);
        expect(openTabIds(), <String>[
          noteA.fileId,
          noteB.fileId,
          noteC.fileId,
        ]);
        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteC.fileId);

        // 5. Right-click context menu: `关闭右侧标签页` on Tab A closes B & C, activates A.
        await tester.tap(
          find.byKey(Key('file_tab_${noteA.fileId}')),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_tab_menu_close_right')));
        await drainRealIo(tester, until: () => openTabIds().length == 1);
        expect(openTabIds(), <String>[noteA.fileId]);
        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteA.fileId);

        // Re-open B & C, then test right-click `关闭其他标签页` on B.
        fixture.workspace.fileWorkspace.openFile(noteB.fileId);
        fixture.workspace.fileWorkspace.openFile(noteC.fileId);
        await tester.pumpAndSettle();
        expect(openTabIds(), <String>[
          noteA.fileId,
          noteB.fileId,
          noteC.fileId,
        ]);
        await tester.tap(
          find.byKey(Key('file_tab_${noteB.fileId}')),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_tab_menu_close_others')));
        await drainRealIo(tester, until: () => openTabIds().length == 1);
        expect(openTabIds(), <String>[noteB.fileId]);
        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteB.fileId);

        // 6. Unsaved edit in Tab B flushes before closing via Ctrl+W; closing last tab shows empty canvas.
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '# 笔记乙关闭前保存\n\nCtrl+W 自动落盘验证',
        );
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.fileWorkspace.openTabs.isEmpty &&
              fixture.workspace.fileWorkspace.allNotes.any(
                (n) =>
                    n.record.fileId == noteB.fileId &&
                    n.displayTitle == '笔记乙关闭前保存',
              ),
        );

        expect(openTabIds(), isEmpty);
        expect(fixture.workspace.fileWorkspace.activeTabFileId, isNull);
        expect(find.text('暂无打开的标签页'), findsOneWidget);
        expect(
          find.byKey(const Key('empty_canvas_new_note_button')),
          findsOneWidget,
        );
        expect(
          fixture.fileVault.layout.fileOf(noteB.osRelPath).readAsStringSync(),
          '# 笔记乙关闭前保存\n\nCtrl+W 自动落盘验证',
        );

        // Refreshing vault does NOT force-reopen a tab after user explicitly closed all tabs.
        await tester.runAsync(() => fixture.workspace.refreshAll());
        await tester.pumpAndSettle();
        expect(openTabIds(), isEmpty);
        expect(fixture.workspace.fileWorkspace.activeTabFileId, isNull);

        // 7. Re-open A & B, click active tab close `×` on Tab B -> activates Tab A cleanly.
        fixture.workspace.fileWorkspace.openFile(noteA.fileId);
        fixture.workspace.fileWorkspace.openFile(noteB.fileId);
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteB.fileId);
        await tester.tap(find.byKey(Key('file_tab_close_${noteB.fileId}')));
        await drainRealIo(tester, until: () => openTabIds().length == 1);
        expect(openTabIds(), <String>[noteA.fileId]);
        expect(fixture.workspace.fileWorkspace.activeTabFileId, noteA.fileId);
      },
    );

    testWidgets(
      'Overflowing tab strip (8 tabs) auto-scrolls active tab into view at 1280x800 & 760x560, supports Ctrl+Tab wrap-back & vertical mouse-wheel scrolling, and only shows close on hover/active',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final chromeAdapter = _FakeImmersiveWindowAdapter();
        final fixture = await createFixture(
          tester,
          initialDestination: BlinkNavDestination.notes,
          windowAdapter: chromeAdapter,
          quiet: false,
        );

        final createdNotes = <VaultFileRecord>[];
        await tester.runAsync(() async {
          for (var i = 1; i <= 8; i++) {
            final note = (await fixture.workspace.fileWorkspace.createNewNote(
              title: '多标签滚动测试笔记 $i',
              bodyMd: '# 多标签滚动测试笔记 $i\n\n第 $i 篇正文内容',
            ))!;
            createdNotes.add(note);
          }
        });
        fixture.workspace.clearBanner();
        fixture.workspace.fileWorkspace.clearToast();

        // Part 1: Verify auto-scroll active tab into view & Ctrl+Tab wrap-back at 1280x800 and 760x560.
        for (final size in const <Size>[Size(1280, 800), Size(760, 560)]) {
          tester.view.physicalSize = size;
          fixture.workspace.fileWorkspace.openFile(
            createdNotes.last.fileId,
            activate: true,
          );
          await tester.pumpWidget(
            BlinkApp(
              controller: fixture.lifecycle,
              workspaceController: fixture.workspace,
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: '8 tabs at $size');

          final tabBarRect = tester.getRect(
            find.byKey(const Key('file_tab_bar')),
          );
          final newBtnRect = tester.getRect(
            find.byKey(const Key('file_tab_new_button')),
          );
          final tab8Rect = tester.getRect(
            find.byKey(Key('file_tab_${createdNotes.last.fileId}')),
          );
          expect(
            tab8Rect.left,
            greaterThanOrEqualTo(tabBarRect.left - 0.5),
            reason: 'Active Tab 8 left edge must be visible at $size',
          );
          expect(
            tab8Rect.right,
            lessThanOrEqualTo(newBtnRect.left + 0.5),
            reason: 'Active Tab 8 right edge must not clip past + at $size',
          );

          // Ctrl+Tab wraps from Tab 8 -> Tab 1 and auto-scrolls Tab 1 back into view.
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pumpAndSettle();

          expect(
            fixture.workspace.fileWorkspace.activeTabFileId,
            createdNotes.first.fileId,
          );
          final tab1Rect = tester.getRect(
            find.byKey(Key('file_tab_${createdNotes.first.fileId}')),
          );
          expect(
            tab1Rect.left,
            greaterThanOrEqualTo(tabBarRect.left - 0.5),
            reason: 'Wrapped Tab 1 left edge must be visible at $size',
          );
          expect(
            tab1Rect.right,
            lessThanOrEqualTo(newBtnRect.left + 0.5),
            reason: 'Wrapped Tab 1 right edge must be visible at $size',
          );

          // Vertical mouse-wheel scroll over the tab strip scrolls horizontally.
          final stripScroll = tester.widget<SingleChildScrollView>(
            find.descendant(
              of: find.byKey(const Key('file_tab_strip_scroll_listener')),
              matching: find.byType(SingleChildScrollView),
            ),
          );
          final scrollCtrl = stripScroll.controller!;
          expect(scrollCtrl.offset, 0.0);
          expect(scrollCtrl.position.maxScrollExtent, greaterThan(0.0));

          final stripCenter = tester.getCenter(
            find.byKey(const Key('file_tab_strip_scroll_listener')),
          );
          final wheelPointer = TestPointer(99, PointerDeviceKind.mouse);
          tester.binding.handlePointerEvent(
            wheelPointer.addPointer(location: stripCenter),
          );
          tester.binding.handlePointerEvent(
            wheelPointer.scroll(const Offset(0, 140)),
          );
          await tester.pumpAndSettle();
          expect(
            scrollCtrl.offset,
            greaterThan(0.0),
            reason: 'Vertical mouse wheel must scroll tab strip right at $size',
          );

          tester.binding.handlePointerEvent(
            wheelPointer.scroll(const Offset(0, -140)),
          );
          await tester.pumpAndSettle();
          expect(
            scrollCtrl.offset,
            0.0,
            reason:
                'Upward vertical mouse wheel must scroll back left at $size',
          );
          tester.binding.handlePointerEvent(wheelPointer.removePointer());
        }

        // Part 2 (P2): Unhovered inactive tab hides close button so tapping its right edge
        // activates it instead of closing; hovering reveals `x` so clicking closes it.
        tester.view.physicalSize = const Size(1280, 800);
        fixture.workspace.fileWorkspace.closeOtherTabs(createdNotes[0].fileId);
        fixture.workspace.fileWorkspace.openFile(
          createdNotes[1].fileId,
          activate: false,
        );
        await tester.pumpAndSettle();

        final tabA = createdNotes[0];
        final tabB = createdNotes[1];
        expect(
          fixture.workspace.fileWorkspace.openTabs
              .map((t) => t.fileId)
              .toList(),
          <String>[tabA.fileId, tabB.fileId],
        );
        expect(fixture.workspace.fileWorkspace.activeTabFileId, tabA.fileId);
        expect(find.byKey(Key('file_tab_close_${tabB.fileId}')), findsNothing);

        // Tap right edge of unhovered inactive Tab B -> activates without closing.
        final tabBRect = tester.getRect(
          find.byKey(Key('file_tab_${tabB.fileId}')),
        );
        await tester.tapAt(Offset(tabBRect.right - 14, tabBRect.center.dy));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();
        expect(
          fixture.workspace.fileWorkspace.openTabs
              .map((t) => t.fileId)
              .toList(),
          <String>[tabA.fileId, tabB.fileId],
          reason:
              'Tapping right edge of unhovered inactive tab must NOT close it',
        );
        expect(
          fixture.workspace.fileWorkspace.activeTabFileId,
          tabB.fileId,
          reason:
              'Tapping unhovered inactive tab right edge should activate it',
        );

        // Switch back to Tab A, hover Tab B with mouse to reveal `x`, then click `x` -> closes Tab B!
        fixture.workspace.fileWorkspace.openFile(tabA.fileId, activate: true);
        await tester.pumpAndSettle();
        final hoverGesture = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        addTearDown(hoverGesture.removePointer);
        await hoverGesture.addPointer(location: Offset.zero);
        await tester.pump();
        await hoverGesture.moveTo(
          tester.getCenter(find.byKey(Key('file_tab_${tabB.fileId}'))),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(Key('file_tab_close_${tabB.fileId}')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(Key('file_tab_close_${tabB.fileId}')));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();
        expect(
          fixture.workspace.fileWorkspace.openTabs
              .map((t) => t.fileId)
              .toList(),
          <String>[tabA.fileId],
        );
        expect(fixture.workspace.fileWorkspace.activeTabFileId, tabA.fileId);
      },
    );
  });
}
