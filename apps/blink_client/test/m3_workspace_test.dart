import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/editor_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/paths.dart';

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
  String? openFileResult;
  String? saveFileResult;
  String? directoryResult;

  @override
  Future<String?> pickFileToOpen({String? title}) async => openFileResult;

  @override
  Future<String?> pickFileToSave({
    String? title,
    String? suggestedFileName,
  }) async => saveFileResult;

  @override
  Future<String?> pickDirectory({String? title}) async => directoryResult;
}

Future<void> _drainRealIo(
  WidgetTester tester, {
  bool Function()? until,
  Duration timeout = const Duration(seconds: 5),
}) => drainRealIo(tester, until: until, timeout: timeout);

void main() {
  group('SPK-02 CJK IME 5 rules unit tests', () {
    test('Rule 1 & 4: blocks mutation & trigger detection while composing', () {
      final controller = BlinkSyntaxTextController();
      addTearDown(controller.dispose);

      const composingValue = TextEditingValue(
        text: '测试 [[量子',
        selection: TextSelection.collapsed(offset: 7),
        composing: TextRange(start: 5, end: 7),
      );
      controller.value = composingValue;

      expect(controller.isComposing, isTrue);
      expect(
        BlinkSyntaxTextController.detectAutocompleteTrigger(composingValue),
        isNull,
      );

      // Must refuse atomic replacement and snippet insertion while composing.
      final applied = controller.applyAutocompleteSelection(
        const AutocompleteTrigger(
          kind: AutocompleteTriggerKind.wikiLink,
          triggerStart: 3,
          triggerEnd: 7,
          query: '量子',
        ),
        '[[entry:abc|量子]]',
      );
      expect(applied, isFalse);
      expect(controller.value, composingValue);
      expect(controller.insertSnippetIfNotComposing('#tag'), isFalse);
      expect(controller.value, composingValue);
    });

    test(
      'Rule 3: Enter/Space/Tab/Esc/arrows return ignored while composing',
      () {
        var submitted = false;
        var dismissed = false;
        const composingValue = TextEditingValue(
          text: 'zhongwen',
          selection: TextSelection.collapsed(offset: 8),
          composing: TextRange(start: 0, end: 8),
        );

        for (final logicalKey in const <LogicalKeyboardKey>[
          LogicalKeyboardKey.enter,
          LogicalKeyboardKey.numpadEnter,
          LogicalKeyboardKey.space,
          LogicalKeyboardKey.tab,
          LogicalKeyboardKey.escape,
          LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.arrowUp,
          LogicalKeyboardKey.arrowLeft,
          LogicalKeyboardKey.arrowRight,
        ]) {
          final result = BlinkSyntaxTextController.handleImeFirstKeyEvent(
            composingValue,
            KeyDownEvent(
              physicalKey: PhysicalKeyboardKey.enter,
              logicalKey: logicalKey,
              timeStamp: Duration.zero,
            ),
            hasOverlay: true,
            onSubmit: () => submitted = true,
            onDismissOverlay: () => dismissed = true,
          );
          expect(result, KeyEventResult.ignored);
        }
        expect(submitted, isFalse);
        expect(dismissed, isFalse);
      },
    );

    test('Rule 4: detects [[, #, / when collapsed and replaces atomically', () {
      final controller = BlinkSyntaxTextController();
      addTearDown(controller.dispose);

      // Non-collapsed selection must not trigger autocomplete.
      expect(
        BlinkSyntaxTextController.detectAutocompleteTrigger(
          const TextEditingValue(
            text: '笔记 #学习',
            selection: TextSelection(baseOffset: 3, extentOffset: 6),
          ),
        ),
        isNull,
      );

      controller.value = const TextEditingValue(
        text: '查看 [[知识',
        selection: TextSelection.collapsed(offset: 7),
      );
      final wikiTrigger = BlinkSyntaxTextController.detectAutocompleteTrigger(
        controller.value,
      );
      expect(wikiTrigger, isNotNull);
      expect(wikiTrigger!.kind, AutocompleteTriggerKind.wikiLink);
      expect(wikiTrigger.query, '知识');

      final replaced = controller.applyAutocompleteSelection(
        wikiTrigger,
        '[[entry:id-1|知识图谱]]',
      );
      expect(replaced, isTrue);
      expect(controller.text, '查看 [[entry:id-1|知识图谱]]');
      expect(controller.value.composing, TextRange.empty);
      expect(controller.selection.isCollapsed, isTrue);

      final tagTrigger = BlinkSyntaxTextController.detectAutocompleteTrigger(
        const TextEditingValue(
          text: '今日记录 #pri',
          selection: TextSelection.collapsed(offset: 9),
        ),
      );
      expect(tagTrigger?.kind, AutocompleteTriggerKind.tag);
      expect(tagTrigger?.query, 'pri');

      final slashTrigger = BlinkSyntaxTextController.detectAutocompleteTrigger(
        const TextEditingValue(
          text: '/ins',
          selection: TextSelection.collapsed(offset: 4),
        ),
      );
      expect(slashTrigger?.kind, AutocompleteTriggerKind.slash);
      expect(slashTrigger?.query, 'ins');
    });

    testWidgets(
      'Rule 2: buildTextSpan is strictly 1:1 UTF-16 length-preserving with underline on composing range',
      (tester) async {
        final controller = BlinkSyntaxTextController();
        addTearDown(controller.dispose);

        const sample =
            '==高亮== #tag #private [[entry:123|标题]] 正在输入拼音\n> [!insight] 洞察\n- [ ] 待办';
        controller.value = const TextEditingValue(
          text: sample,
          selection: TextSelection.collapsed(offset: 44),
          composing: TextRange(start: 38, end: 44),
        );

        late TextSpan built;
        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Builder(
              builder: (context) {
                built = controller.buildTextSpan(
                  context: context,
                  withComposing: true,
                );
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        // Strictly 1:1 UTF-16 length and zero WidgetSpan.
        expect(built.toPlainText(), sample);
        expect(built.toPlainText().length, sample.length);
        final children = built.children ?? const <InlineSpan>[];
        expect(children.whereType<WidgetSpan>(), isEmpty);

        // Composing range substring must keep native underline decoration.
        final underlined = children.whereType<TextSpan>().where(
          (span) => span.style?.decoration == TextDecoration.underline,
        );
        expect(
          underlined.map((span) => span.text ?? '').join(),
          sample.substring(38, 44),
        );
      },
    );
  });

  group('M3 Desktop Workspace end-to-end widget tests', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('blink_m3_workspace_test_');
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
        _FakeFilePicker picker,
      })
    >
    createFixture(
      WidgetTester tester, {
      String channel = 'blink-dev',
      BlinkNavDestination initialDestination = BlinkNavDestination.memos,
      SettingsCategory initialSettingsCategory = SettingsCategory.general,
    }) async {
      final paths = BlinkPaths(dataRoot: tempDir);
      final buildInfo = BlinkBuildInfo.normalized(
        channel: channel,
        identity: channel,
        version: '0.1.0-dev.202611251200',
        gitSha: '1234567',
      );
      final lifecycle = DesktopLifecycleController(
        buildInfo: buildInfo,
        paths: paths,
        settingsStore: DesktopSettingsStore(file: paths.desktopSettingsFile),
        windowAdapter: _NoopWindowAdapter(),
        trayAdapter: _NoopTrayAdapter(),
      );
      await lifecycle.initializeStartup(
        const LaunchOptions(mode: LaunchMode.normal, quiet: true),
      );
      final fileVault = (await tester.runAsync(
        () => FileVault.create(
          FileVaultConfig(
            vaultDir: paths.vaultDir,
            expectedChannel: channel == 'blink'
                ? BlinkChannel.blink
                : BlinkChannel.blinkDev,
          ),
        ),
      ))!;
      final picker = _FakeFilePicker();
      final workspace = BlinkWorkspaceController(
        lifecycle: lifecycle,
        filePicker: picker,
        initialFileVault: fileVault,
        initialDestination: initialDestination,
        initialSettingsCategory: initialSettingsCategory,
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
      return (
        lifecycle: lifecycle,
        fileVault: fileVault,
        workspace: workspace,
        picker: picker,
      );
    }

    testWidgets(
      'adaptive 4 breakpoints render cleanly without AppBar, DEV topbar banner, or horizontal overflow',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(tester);
        for (final size in const <Size>[
          Size(1360, 800),
          Size(1024, 700),
          Size(760, 560),
          Size(420, 800),
        ]) {
          tester.view.physicalSize = size;
          await tester.pumpWidget(
            BlinkApp(
              controller: fixture.lifecycle,
              workspaceController: fixture.workspace,
            ),
          );
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          expect(find.byType(AppBar), findsNothing);
          expect(find.text('DEV 开发通道'), findsNothing);
          expect(find.byKey(const Key('nav_explorer')), findsOneWidget);
          expect(find.byKey(const Key('nav_memos')), findsOneWidget);
          expect(find.byKey(const Key('nav_tasks')), findsOneWidget);
          expect(find.byKey(const Key('nav_settings')), findsOneWidget);

          if (size.width < 600) {
            expect(find.byKey(const Key('mobile_bottom_nav')), findsOneWidget);
            expect(find.byKey(const Key('nav_notes')), findsNothing);
            expect(find.byKey(const Key('nav_files')), findsNothing);
            expect(find.byKey(const Key('desktop_nav_rail')), findsNothing);
            expect(find.byKey(const Key('pane_divider_rail')), findsNothing);
            expect(find.byTooltip('菜单'), findsOneWidget);
          } else {
            expect(find.byKey(const Key('desktop_nav_rail')), findsOneWidget);
            expect(find.byKey(const Key('nav_notes')), findsOneWidget);
            expect(find.byKey(const Key('nav_files')), findsOneWidget);
            expect(find.byKey(const Key('open_search_button')), findsOneWidget);
            expect(find.byKey(const Key('mobile_bottom_nav')), findsNothing);

            final railDivider = find.byKey(const Key('pane_divider_rail'));
            expect(railDivider, findsOneWidget);
            final railDividerRect = tester.getRect(railDivider);
            expect(railDividerRect.top, 0.0);
            expect(railDividerRect.height, size.height);
            expect(railDividerRect.width, 1.0);

            if (size.width >= 960) {
              final sidebarDivider = find.byKey(
                const Key('pane_divider_sidebar'),
              );
              expect(sidebarDivider, findsOneWidget);
              final sidebarDividerRect = tester.getRect(sidebarDivider);
              expect(sidebarDividerRect.top, 0.0);
              expect(sidebarDividerRect.height, size.height);
              expect(sidebarDividerRect.width, 1.0);
              expect(
                find.byKey(const Key('open_sidebar_drawer_button')),
                findsNothing,
              );
            } else {
              expect(
                find.byKey(const Key('pane_divider_sidebar')),
                findsNothing,
              );
              expect(
                find.byKey(const Key('open_sidebar_drawer_button')),
                findsOneWidget,
              );
            }
          }
        }

        // Compact tablet drawer toggle in the left rail opens the filter drawer cleanly.
        tester.view.physicalSize = const Size(760, 560);
        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('open_sidebar_drawer_button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('memos_filter_all')), findsOneWidget);

        // Close drawer, switch to Settings -> About, and verify brand mark + DEV badge live in About.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('nav_settings')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('settings_compact_cat_about')));
        await tester.pumpAndSettle();
        expect(find.byType(AppBar), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const Key('about_section')),
            matching: find.byKey(const Key('brand_mark')),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('about_section')),
            matching: find.text('DEV 开发通道'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'creates blink with #private, CJK FTS5 search, task writeback, jump back, and permanent local trash restore/purge',
      (tester) async {
        tester.view.physicalSize = const Size(1360, 800);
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

        const body =
            '# 量子计算笔记\n==核心洞察== #研究 #private\n- [ ] 完成量子算法复盘\n> [!insight] 重点\n> 保持本地隔离\n:::fold 详细推导\n隐蔽细节\n:::';
        await tester.enterText(
          find.byKey(const Key('file_memo_composer_input')),
          body,
        );
        await tester.pump();

        // Submit blink.
        await tester.tap(find.byKey(const Key('file_memo_submit_button')));
        await _drainRealIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.allBlinks.length == 1,
        );

        final blink = fixture.workspace.fileWorkspace.allBlinks.first;
        expect(blink.isPrivate, isTrue);
        expect(
          find.byKey(Key('file_blink_card_${blink.record.fileId}')),
          findsOneWidget,
        );
        expect(find.textContaining('量子计算笔记'), findsWidgets);

        // Live CJK FTS5 search via search button (`Ctrl+K` modal).
        await tester.tap(find.byKey(const Key('open_search_button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('search_modal')), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('search_modal_input')),
          '量子算法',
        );
        await pumpUntilFound(
          tester,
          find.byKey(Key('search_file_hit_${blink.record.fileId}')),
        );

        expect(
          find.byKey(Key('search_file_hit_${blink.record.fileId}')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(Key('search_file_hit_${blink.record.fileId}')),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('search_modal')), findsNothing);
        expect(
          fixture.workspace.fileWorkspace.activeTabFileId,
          blink.record.fileId,
        );

        // Tasks view: toggle `- [ ]` -> `- [x]` writes back directly to disk Markdown file.
        await tester.tap(find.byKey(const Key('nav_tasks')));
        await tester.pumpAndSettle();
        await _drainRealIo(
          tester,
          until: () => fixture.workspace.globalTasks.allTasks.length == 1,
        );

        final task = fixture.workspace.globalTasks.allTasks.first;
        expect(task.status, TaskStatus.open);

        await tester.tap(
          find.byKey(Key('global_task_toggle_${task.globalKey}')),
        );
        await _drainRealIo(
          tester,
          until: () =>
              fixture.workspace.globalTasks.allTasks.any(
                (t) => t.status == TaskStatus.done,
              ) &&
              fixture.fileVault.layout
                  .fileOf(blink.record.osRelPath)
                  .readAsStringSync()
                  .contains('- [x] 完成量子算法复盘'),
        );

        expect(
          fixture.fileVault.layout
              .fileOf(blink.record.osRelPath)
              .readAsStringSync(),
          contains('- [x] 完成量子算法复盘'),
        );

        // Jump back to source file from Tasks view.
        await tester.tap(find.byKey(Key('global_task_open_${task.globalKey}')));
        await tester.pumpAndSettle();
        expect(
          fixture.workspace.fileWorkspace.activeTabFileId,
          blink.record.fileId,
        );

        // Move to local Trash -> restore -> move to Trash -> purge permanently.
        await tester.tap(find.byKey(const Key('nav_memos')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(Key('file_blink_more_${blink.record.fileId}')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('移入回收站'));
        await _drainRealIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.trashItems.length == 1,
        );

        await tester.tap(find.byKey(const Key('memos_filter_trash')));
        await tester.pumpAndSettle();
        expect(find.textContaining('30 天'), findsNothing);
        expect(find.text('清理已过期'), findsNothing);

        await tester.tap(find.text('还原').first);
        await _drainRealIo(
          tester,
          until: () =>
              fixture.workspace.fileWorkspace.trashItems.isEmpty &&
              fixture.workspace.fileWorkspace.allBlinks.length == 1,
        );
        expect(
          fixture.fileVault.layout.fileOf(blink.record.osRelPath).existsSync(),
          isTrue,
        );

        // Trash again and permanently purge via confirmation dialog.
        await tester.runAsync(
          () => fixture.workspace.fileWorkspace.moveToTrash(
            blink.record.osRelPath,
          ),
        );
        await tester.pumpAndSettle();
        final trashItem = fixture.workspace.fileWorkspace.trashItems.first;
        await tester.tap(
          find.byKey(Key('file_trash_purge_${trashItem.trashId}')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_trash_purge_confirm')));
        await _drainRealIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.trashItems.isEmpty,
        );

        expect(
          fixture.fileVault.layout.fileOf(blink.record.osRelPath).existsSync(),
          isFalse,
        );
        expect(fixture.fileVault.trash.listItems(), isEmpty);
      },
    );

    testWidgets(
      'imports external media file into vault via fake BlinkFilePicker without modifying source file',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(
          tester,
          initialDestination: BlinkNavDestination.files,
        );

        final pngBytes = Uint8List.fromList(<int>[
          0x89,
          0x50,
          0x4E,
          0x47,
          0x0D,
          0x0A,
          0x1A,
          0x0A,
          0x00,
          0x00,
          0x00,
          0x0D,
          0x49,
          0x48,
          0x44,
          0x52,
          0x00,
          0x00,
          0x00,
          0x01,
          0x00,
          0x00,
          0x00,
          0x01,
          0x08,
          0x06,
          0x00,
          0x00,
          0x00,
          0x1F,
          0x15,
          0xC4,
          0x89,
          0x00,
          0x00,
          0x00,
          0x0D,
          0x49,
          0x44,
          0x41,
          0x54,
          0x78,
          0x9C,
          0x63,
          0x00,
          0x01,
          0x00,
          0x00,
          0x05,
          0x00,
          0x01,
          0x0D,
          0x0A,
          0x2D,
          0xB4,
          0x00,
          0x00,
          0x00,
          0x00,
          0x49,
          0x45,
          0x4E,
          0x44,
          0xAE,
          0x42,
          0x60,
          0x82,
        ]);
        final sampleSource = File(
          '${tempDir.path}${Platform.pathSeparator}sample_photo.png',
        )..writeAsBytesSync(pngBytes);
        fixture.picker.openFileResult = sampleSource.path;

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('files_import_button')));
        await _drainRealIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.allMedia.length == 1,
        );

        final media = fixture.workspace.fileWorkspace.allMedia.first;
        expect(media.kind, VaultFileKind.image);
        expect(
          fixture.fileVault.layout.fileOf(media.osRelPath).readAsBytesSync(),
          pngBytes,
        );
        // Source file outside vault remains untouched (`INV-01`).
        expect(sampleSource.existsSync(), isTrue);
        expect(sampleSource.readAsBytesSync(), pngBytes);

        // Unreferenced filter highlights it without auto-deleting.
        expect(
          fixture.workspace.fileWorkspace.unreferencedMediaIds,
          contains(media.fileId),
        );

        // Unmount media page so thumbnail cache settles before tempDir teardown on Windows.
        await tester.pumpWidget(const SizedBox.shrink());
        await _drainRealIo(tester);
      },
    );

    testWidgets(
      'switches Day/Sepia/Dark theme, surfaces honest channel_mismatch on wrong-channel vault, and runs hot backup/index rebuild',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(
          tester,
          channel: 'blink-dev',
          initialDestination: BlinkNavDestination.settings,
        );

        // Create a production (`blink`) Format 2 vault in a sibling temp folder.
        final prodVaultDir = Directory(
          '${tempDir.path}${Platform.pathSeparator}prod_vault',
        );
        await tester.runAsync(() async {
          final prodVault = await FileVault.create(
            FileVaultConfig(
              vaultDir: prodVaultDir,
              expectedChannel: BlinkChannel.blink,
            ),
          );
          await prodVault.close();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // Switch theme to Sepia and verify BlinkColorTokens.sepia canvas.
        await tester.tap(find.text('暖纸'));
        await tester.pumpAndSettle();
        final sepiaScaffold = tester.widget<Scaffold>(find.byType(Scaffold));
        expect(sepiaScaffold.backgroundColor, BlinkColorTokens.sepia.canvas);
        expect(
          fixture.lifecycle.settings.surfaceMode,
          DesktopSurfacePreference.sepia,
        );

        // Switch theme to Dark and verify BlinkColorTokens.dark canvas.
        await tester.tap(find.text('夜间'));
        await tester.pumpAndSettle();
        final darkScaffold = tester.widget<Scaffold>(find.byType(Scaffold));
        expect(darkScaffold.backgroundColor, BlinkColorTokens.dark.canvas);

        // Switch to Storage & Backup category, then attempt to switch blink-dev client to blink prod vault -> channel_mismatch banner!
        await tester.tap(find.byKey(const Key('settings_cat_storage')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(const Key('vault_path_input')));
        await tester.enterText(
          find.byKey(const Key('vault_path_input')),
          prodVaultDir.path,
        );
        await tester.ensureVisible(
          find.byKey(const Key('vault_switch_button')),
        );
        await tester.tap(find.byKey(const Key('vault_switch_button')));
        await _drainRealIo(
          tester,
          until: () => fixture.workspace.vaultErrorCode != null,
        );

        expect(
          fixture.workspace.vaultErrorCode,
          BlinkErrorCode.channelMismatch,
        );
        expect(find.byKey(const Key('vault_error_banner')), findsOneWidget);
        expect(find.textContaining('channel_mismatch'), findsWidgets);
        // Original blink-dev vault stays open & unharmed.
        expect(fixture.workspace.fileVault?.isOpen, isTrue);

        // Hot backup & derived-index rebuild succeed cleanly.
        final backup = await tester.runAsync(
          () => fixture.workspace.createHotBackup(),
        );
        expect(backup, isNotNull);
        expect(backup!.backupFile.existsSync(), isTrue);

        final rebuildOk = await tester.runAsync(
          () => fixture.workspace.rebuildDerivedStores(),
        );
        expect(rebuildOk, isTrue);
      },
    );

    testWidgets(
      'settings shows non-blocking OneDrive hint when vault sits inside a OneDrive folder',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final oneDriveVaultDir = Directory(
          '${tempDir.path}${Platform.pathSeparator}OneDrive${Platform.pathSeparator}Documents${Platform.pathSeparator}blink-dev',
        );
        final appLocalDir = Directory(
          '${tempDir.path}${Platform.pathSeparator}app_local',
        );
        final paths = BlinkPaths(
          dataRoot: appLocalDir,
          defaultVaultDir: oneDriveVaultDir,
        );
        final buildInfo = BlinkBuildInfo.normalized(
          channel: 'blink-dev',
          identity: 'blink-dev',
          version: '0.1.0-dev.202611251200',
          gitSha: '1234567',
        );
        final lifecycle = DesktopLifecycleController(
          buildInfo: buildInfo,
          paths: paths,
          settingsStore: DesktopSettingsStore(file: paths.desktopSettingsFile),
          windowAdapter: _NoopWindowAdapter(),
          trayAdapter: _NoopTrayAdapter(),
        );
        await lifecycle.initializeStartup(
          const LaunchOptions(mode: LaunchMode.normal, quiet: true),
        );
        final fileVault = (await tester.runAsync(
          () => FileVault.create(
            FileVaultConfig(
              vaultDir: oneDriveVaultDir,
              expectedChannel: BlinkChannel.blinkDev,
            ),
          ),
        ))!;
        final workspace = BlinkWorkspaceController(
          lifecycle: lifecycle,
          filePicker: _FakeFilePicker(),
          initialFileVault: fileVault,
          initialDestination: BlinkNavDestination.settings,
          initialSettingsCategory: SettingsCategory.storage,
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

        await tester.pumpWidget(
          BlinkApp(controller: lifecycle, workspaceController: workspace),
        );
        await tester.pumpAndSettle();

        expect(find.text('数据文件夹'), findsWidgets);
        expect(find.byKey(const Key('vault_path_value')), findsOneWidget);
        expect(find.byKey(const Key('vault_onedrive_hint')), findsOneWidget);
        expect(find.textContaining('OneDrive'), findsWidgets);
        // Vault remains open and unblocked.
        expect(workspace.hasOpenVault, isTrue);
      },
    );

    test('shutdown flush hook saves pending FileDraft and closes FileVault WAL before lifecycle.json', () async {
      final paths = BlinkPaths(dataRoot: tempDir);
      final buildInfo = BlinkBuildInfo.normalized(
        channel: 'blink-dev',
        identity: 'blink-dev',
      );
      final exitCodes = <int>[];
      final lifecycle = DesktopLifecycleController(
        buildInfo: buildInfo,
        paths: paths,
        settingsStore: DesktopSettingsStore(file: paths.desktopSettingsFile),
        windowAdapter: _NoopWindowAdapter(),
        trayAdapter: _NoopTrayAdapter(),
        exitProcess: exitCodes.add,
      );
      await lifecycle.initializeStartup(
        const LaunchOptions(mode: LaunchMode.normal, quiet: true),
      );

      final workspace = BlinkWorkspaceController(
        lifecycle: lifecycle,
        filePicker: const NoopBlinkFilePicker(),
      );
      await workspace.initialize();

      final note = (await workspace.fileWorkspace.createNewNote(
        title: '关机草稿测试',
        bodyMd: '# 关机草稿测试\n初始内容',
      ))!;
      final draftKey = 'file:${note.fileId}';
      workspace.addDraftFlushHook(() async {
        workspace.fileVault!.writer.saveDraft(
          FileDraft(
            draftKey: draftKey,
            fileId: note.fileId,
            osRelPath: note.osRelPath,
            body: '关机前尚未落盘的草稿内容 #shutdown',
            baseSha256: note.contentSha256,
            updatedAtUtc: DateTime.now().toUtc(),
          ),
        );
      });

      final accepted = await lifecycle.performShutdown(
        ExitReason.quitForUpdate,
      );
      expect(accepted, isTrue);
      expect(exitCodes, const <int>[0]);
      expect(lifecycle.lastShutdownPersistenceError, isNull);
      expect(paths.lifecycleFile.existsSync(), isTrue);
      expect(workspace.fileVault!.isOpen, isFalse);

      // Re-open vault to verify draft survived shutdown & WAL checkpointed cleanly.
      final reopened = await FileVault.open(
        FileVaultConfig(
          vaultDir: paths.vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      try {
        final recoveredDraft = reopened.writer.readDraft(draftKey);
        expect(recoveredDraft, isNotNull);
        expect(recoveredDraft!.body, '关机前尚未落盘的草稿内容 #shutdown');
      } finally {
        await reopened.close();
        workspace.dispose();
      }
    });

    testWidgets(
      'vault switch guards same-path reopen, flushes Vault A draft, and isolates Vault B editor & search (P1)',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(
          tester,
          channel: 'blink-dev',
          initialDestination: BlinkNavDestination.notes,
        );
        final noteA = (await tester.runAsync(
          () => fixture.workspace.fileWorkspace.createNewNote(
            title: '绝密草稿',
            bodyMd: '# 绝密草稿\n初始内容',
          ),
        ))!;
        final vaultADir = fixture.fileVault.config.vaultDir;
        final vaultBDir = Directory(
          '${tempDir.path}${Platform.pathSeparator}clean_vault_b',
        );

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // Open search modal and set a query before editing & switching vaults.
        await tester.tap(find.byKey(const Key('open_search_button')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('search_modal_input')),
          '绝密',
        );
        await tester.pump();
        Navigator.of(tester.element(find.byKey(const Key('search_modal'))))
            .pop();
        await tester.pumpAndSettle();

        // Switch to Source mode and enter an unsaved dirty edit (<600ms debounce).
        await tester.tap(find.byKey(const Key('editor_mode_toggle')));
        await tester.pumpAndSettle();
        const secretDraft = '# 绝密草稿 #private 不能泄漏到新库';
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          secretDraft,
        );
        await tester.pump();

        // Same-path re-open must be a safe no-op keeping Vault A open.
        final samePathOk = await tester.runAsync(
          () => fixture.workspace.switchVaultDirectory(vaultADir.path),
        );
        expect(samePathOk, isTrue);
        expect(fixture.fileVault.isOpen, isTrue);

        // Switch from Vault A -> clean Vault B.
        final switched = await tester.runAsync(
          () => fixture.workspace.switchVaultDirectory(vaultBDir.path),
        );
        expect(switched, isTrue);
        await tester.pumpAndSettle();

        // Vault B opens isolated with zero Vault A tabs or notes leaked.
        expect(fixture.workspace.fileWorkspace.openTabs, isEmpty);
        expect(fixture.workspace.fileWorkspace.allNotes, isEmpty);
        expect(find.byKey(const Key('file_empty_tab_canvas')), findsOneWidget);

        // Vault A's pending edit was flushed cleanly to disk before closing Vault A!
        expect(
          File(
            '${vaultADir.path}${Platform.pathSeparator}${noteA.osRelPath.replaceAll('/', Platform.pathSeparator)}',
          ).readAsStringSync(),
          secretDraft,
        );

        // Search modal opens cleared after vault switch.
        await tester.tap(find.byKey(const Key('open_search_button')));
        await tester.pumpAndSettle();
        final searchField = tester.widget<TextField>(
          find.byKey(const Key('search_modal_input')),
        );
        expect(searchField.controller!.text, isEmpty);
      },
    );

    testWidgets(
      'blink composer & edit cancel private cleanly (with and without #private), sticky INV-03 holds, and permanent trash supports confirmed emptyTrash',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final fixture = await createFixture(
          tester,
          initialDestination: BlinkNavDestination.memos,
        );
        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // 1. New blink composer: typing `#private` activates lock; tapping toggle OFF strips `#private` & unlocks.
        await tester.enterText(
          find.byKey(const Key('file_memo_composer_input')),
          '临时草稿 #private 准备取消',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_memo_private_toggle')));
        await tester.pumpAndSettle();

        final composerField = tester.widget<TextField>(
          find.byKey(const Key('file_memo_composer_input')),
        );
        expect(composerField.controller!.text, '临时草稿 准备取消');

        // Submit -> must save as normal (non-private) blink!
        await tester.tap(find.byKey(const Key('file_memo_submit_button')));
        await _drainRealIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.allBlinks.length == 1,
        );
        expect(
          fixture.workspace.fileWorkspace.allBlinks.first.isPrivate,
          isFalse,
        );

        // 2. Create a private blink with `#private` + task, then verify INV-03 sticky privacy
        //    (updating without `allowPrivacyDowngrade: true` keeps it private).
        final privRecord = (await tester.runAsync(
          () => fixture.workspace.fileWorkspace.createBlink(
            bodyMd: '待解密小记 #private\n- [ ] 待解密待办',
            isPrivate: true,
          ),
        ))!;
        await tester.pumpAndSettle();
        expect(
          fixture.fileVault.privacy.getPrivacy(privRecord.fileId).isPrivate,
          isTrue,
        );

        await tester.runAsync(
          () => fixture.workspace.fileWorkspace.updateMarkdownFile(
            fileId: privRecord.fileId,
            bodyMd: '尝试无意降级但未显式授权\n- [ ] 待解密待办',
            isPrivate: false,
            allowPrivacyDowngrade: false,
          ),
        );
        expect(
          fixture.fileVault.privacy.getPrivacy(privRecord.fileId).isPrivate,
          isTrue,
          reason: 'INV-03: sticky privacy must hold without explicit downgrade intent',
        );

        // 3. Edit the private blink in UI -> toggle 私密 OFF -> save -> downgrades cleanly!
        await tester.tap(
          find.byKey(Key('file_blink_more_${privRecord.fileId}')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('编辑'));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('file_memo_private_toggle')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_memo_submit_button')));
        await _drainRealIo(
          tester,
          until: () =>
              !fixture.fileVault.privacy
                  .getPrivacy(privRecord.fileId)
                  .isPrivate &&
              fixture.workspace.fileWorkspace.allBlinks.every(
                (b) => !b.isPrivate,
              ),
        );

        final downgradedBody = fixture.fileVault.layout
            .fileOf(privRecord.osRelPath)
            .readAsStringSync();
        expect(downgradedBody, isNot(contains('#private')));
        final normalHits = (await tester.runAsync(
          () => fixture.fileVault.search.search(
            '尝试无意降级',
            scope: PrivacyScope.normalOnly,
          ),
        ))!;
        expect(normalHits.map((h) => h.fileId), contains(privRecord.fileId));

        // 4. Permanent local trash: move a note to Trash -> verify zero "30 天"/"清理已过期",
        //    cancel empty confirmation keeps it, confirm empties Trash cleanly!
        final noteToTrash = (await tester.runAsync(
          () => fixture.workspace.fileWorkspace.createNewNote(
            title: '回收站永久保留测试笔记',
            bodyMd: '# 回收站永久保留测试笔记',
          ),
        ))!;
        await tester.runAsync(
          () => fixture.workspace.fileWorkspace.moveToTrash(
            noteToTrash.osRelPath,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('nav_notes')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('notes_filter_trash')));
        await tester.pumpAndSettle();

        expect(find.textContaining('30 天'), findsNothing);
        expect(find.textContaining('30天'), findsNothing);
        expect(find.text('清理已过期'), findsNothing);
        expect(
          find.byKey(const Key('file_trash_empty_button')),
          findsOneWidget,
        );

        // Cancel first -> item stays in trash.
        await tester.tap(find.byKey(const Key('file_trash_empty_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_trash_empty_cancel')));
        await tester.pumpAndSettle();
        expect(fixture.workspace.fileWorkspace.trashItems, hasLength(1));

        // Confirm -> trash emptied permanently!
        await tester.tap(find.byKey(const Key('file_trash_empty_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('file_trash_empty_confirm')));
        await _drainRealIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.trashItems.isEmpty,
        );
        expect(fixture.fileVault.trash.listItems(), isEmpty);
      },
    );
  });
}
