import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/application/wysiwyg_document.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/ui/default_file_openers.dart';
import 'package:blink_client/ui/file_mode_views.dart';
import 'package:blink_client/ui/mobile_fullscreen_opener_page.dart';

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
  }) async => false;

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

class _LineJumpFixture {
  _LineJumpFixture({
    required this.tempRoot,
    required this.lifecycle,
    required this.workspace,
  });

  final Directory tempRoot;
  final DesktopLifecycleController lifecycle;
  final BlinkWorkspaceController workspace;

  FileVault get fileVault => workspace.fileVault!;

  static Future<_LineJumpFixture> create({
    NoteEditorMode initialMode = NoteEditorMode.wysiwyg,
    bool isMobile = false,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_line_jump_');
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
    lifecycle.updateDefaultNoteEditorMode(initialMode);

    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: _FakeFilePicker(),
      shellLauncher: RecordingOsShellLauncher(),
      enableMirrorExporter: false,
      isMobilePlatformOverride: isMobile,
    );
    await workspace.initialize();
    ensureBuiltInFileOpenersRegistered(
      registry: workspace.openerRegistry,
      workspaceProvider: () => workspace,
    );

    return _LineJumpFixture(
      tempRoot: tempRoot,
      lifecycle: lifecycle,
      workspace: workspace,
    );
  }

  Future<void> dispose() async {
    await workspace.flushAndCloseForShutdown();
    workspace.dispose();
    lifecycle.dispose();
    if (tempRoot.existsSync()) {
      try {
        tempRoot.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

Widget _wrapWidget(Widget child) {
  return MaterialApp(
    theme: BlinkTheme.day(),
    home: Scaffold(body: child),
  );
}

void main() {
  group('WysiwygDocument line mapping helpers', () {
    test('charOffsetForLine handles empty, LF, CRLF, CR, and CJK text', () {
      expect(WysiwygDocument.charOffsetForLine('', 0), 0);
      expect(WysiwygDocument.charOffsetForLine('', 5), 0);
      expect(WysiwygDocument.charOffsetForLine('', -3), 0);

      const lf = '# 标题\n第一行正文\n- [ ] 待办任务\n结尾';
      expect(WysiwygDocument.charOffsetForLine(lf, -1), 0);
      expect(WysiwygDocument.charOffsetForLine(lf, 0), 0);
      expect(
        lf.substring(WysiwygDocument.charOffsetForLine(lf, 1)),
        startsWith('第一行正文'),
      );
      expect(
        lf.substring(WysiwygDocument.charOffsetForLine(lf, 2)),
        startsWith('- [ ] 待办任务'),
      );
      expect(
        lf.substring(WysiwygDocument.charOffsetForLine(lf, 3)),
        equals('结尾'),
      );
      // Out-of-bounds clamps safely to start of final line.
      expect(
        WysiwygDocument.charOffsetForLine(lf, 99),
        WysiwygDocument.charOffsetForLine(lf, 3),
      );

      // CRLF preserves exact UTF-16 offsets without stripping \r.
      const crlf = 'alpha\r\n中文行\r\n- [ ] 核对清单\r\n';
      expect(WysiwygDocument.charOffsetForLine(crlf, 0), 0);
      expect(WysiwygDocument.charOffsetForLine(crlf, 1), 7);
      expect(
        crlf.substring(WysiwygDocument.charOffsetForLine(crlf, 1)),
        startsWith('中文行'),
      );
      expect(
        crlf.substring(WysiwygDocument.charOffsetForLine(crlf, 2)),
        startsWith('- [ ] 核对清单'),
      );
      // Trailing newline creates empty line 3 at crlf.length.
      expect(WysiwygDocument.charOffsetForLine(crlf, 3), crlf.length);
      expect(WysiwygDocument.charOffsetForLine(crlf, 40), crlf.length);

      // Standalone CR line endings.
      const cr = 'one\rtwo\rthree';
      expect(
        cr.substring(WysiwygDocument.charOffsetForLine(cr, 1)),
        startsWith('two'),
      );
      expect(
        cr.substring(WysiwygDocument.charOffsetForLine(cr, 2)),
        equals('three'),
      );
    });

    test('findBlockIndexForLine maps headings, fenced code, blanks, lists, and BFM tasks', () {
      const markdown =
          '# 项目计划\n'
          '\n'
          '第一段第一行\n'
          '第一段第二行\n'
          '\n'
          '```dart\n'
          'void main() {\n'
          '  print("hi");\n'
          '}\n'
          '```\n'
          '\n'
          '- 列表项 A\n'
          '- [ ] 准备发布文档\n'
          '- [x] 完成回归测试\n'
          '\n'
          '> 引用第一行\n'
          '> 引用第二行';

      final blocks = WysiwygDocument.parse(markdown);
      expect(blocks.map((b) => b.type).toList(), <WysiwygBlockType>[
        WysiwygBlockType.heading, // 0: line 0
        WysiwygBlockType.paragraph, // 1: lines 2..3
        WysiwygBlockType.codeBlock, // 2: lines 5..9
        WysiwygBlockType.bulletList, // 3: line 11
        WysiwygBlockType.taskItem, // 4: line 12
        WysiwygBlockType.taskItem, // 5: line 13
        WysiwygBlockType.blockquote, // 6: lines 15..16
      ]);

      // Cross-check directly against BfmEngine 0-based task line indices.
      final parsed = const BfmEngine().parse(markdown);
      expect(parsed.tasks, hasLength(2));
      expect(parsed.tasks[0].lineIndex, 12);
      expect(parsed.tasks[1].lineIndex, 13);

      expect(WysiwygDocument.findBlockIndexForLine(markdown, -5), 0);
      expect(WysiwygDocument.findBlockIndexForLine(markdown, 0), 0);
      // Blank line 1 before paragraph maps forward to block 1.
      expect(WysiwygDocument.findBlockIndexForLine(markdown, 1), 1);
      expect(WysiwygDocument.findBlockIndexForLine(markdown, 2), 1);
      expect(WysiwygDocument.findBlockIndexForLine(markdown, 3), 1);
      // All lines inside fenced code block map to block 2.
      for (var line = 5; line <= 9; line++) {
        expect(WysiwygDocument.findBlockIndexForLine(markdown, line), 2);
      }
      expect(WysiwygDocument.findBlockIndexForLine(markdown, 11), 3);
      expect(
        WysiwygDocument.findBlockIndexForLine(
          markdown,
          parsed.tasks[0].lineIndex,
        ),
        4,
      );
      expect(
        WysiwygDocument.findBlockIndexForLine(
          markdown,
          parsed.tasks[1].lineIndex,
        ),
        5,
      );
      expect(WysiwygDocument.findBlockIndexForLine(markdown, 15), 6);
      expect(WysiwygDocument.findBlockIndexForLine(markdown, 16), 6);
      // Out-of-bounds clamps to final block.
      expect(WysiwygDocument.findBlockIndexForLine(markdown, 500), 6);

      // CRLF variant produces identical block indices.
      final crlf = markdown.replaceAll('\n', '\r\n');
      expect(WysiwygDocument.findBlockIndexForLine(crlf, 12), 4);
      expect(WysiwygDocument.findBlockIndexForLine(crlf, 13), 5);

      // Leading blank lines map accurately to actual block indices.
      const withLeadingBlanks = '\n\n# 标题\n\n- [ ] 任务项';
      final leadingTasks = const BfmEngine().parse(withLeadingBlanks).tasks;
      expect(leadingTasks.single.lineIndex, 4);
      expect(WysiwygDocument.findBlockIndexForLine(withLeadingBlanks, 0), 0);
      expect(WysiwygDocument.findBlockIndexForLine(withLeadingBlanks, 2), 0);
      expect(WysiwygDocument.findBlockIndexForLine(withLeadingBlanks, 4), 1);

      // Empty / whitespace-only documents clamp safely to block 0.
      expect(WysiwygDocument.findBlockIndexForLine('', 0), 0);
      expect(WysiwygDocument.findBlockIndexForLine('', 10), 0);
      expect(WysiwygDocument.findBlockIndexForLine('   \n\n  ', 1), 0);
    });
  });

  group('FileWorkspaceController jump state & reloadOpenTabFromDiskIfOpen', () {
    test('openFile & openFileByPath bump jumpRequestVersion even on already-open tab', () async {
      final fixture = await _LineJumpFixture.create();
      addTearDown(fixture.dispose);

      final created = await fixture.workspace.fileWorkspace.createNewNote(
        title: 'JumpTarget',
        bodyMd: '# JumpTarget\n\n- [ ] Task A\n- [ ] Task B',
        openInTab: false,
      );
      expect(created, isNotNull);

      final tab1 = fixture.workspace.fileWorkspace.openFile(
        created!.fileId,
        targetLineIndex: 2,
      );
      expect(tab1, isNotNull);
      expect(tab1!.pendingJumpLineIndex, 2);
      expect(tab1.jumpRequestVersion, 1);

      // Re-opening same tab with same line still bumps jumpRequestVersion.
      final tab2 = fixture.workspace.fileWorkspace.openFile(
        created.fileId,
        targetLineIndex: 2,
      );
      expect(fixture.workspace.fileWorkspace.openTabs, hasLength(1));
      expect(tab2!.pendingJumpLineIndex, 2);
      expect(tab2.jumpRequestVersion, 2);

      // Opening via osRelPath forwards targetLineIndex and bumps again.
      final tab3 = await fixture.workspace.fileWorkspace.openFileByPath(
        created.osRelPath,
        targetLineIndex: 3,
      );
      expect(tab3!.pendingJumpLineIndex, 3);
      expect(tab3.jumpRequestVersion, 3);

      // Opening without targetLineIndex does not spuriously bump version.
      final tab4 = fixture.workspace.fileWorkspace.openFile(created.fileId);
      expect(tab4!.pendingJumpLineIndex, 3);
      expect(tab4.jumpRequestVersion, 3);
    });

    testWidgets(
      'reloadOpenTabFromDiskIfOpen refreshes clean open tab and skips dirty tab',
      (tester) async {
        late _LineJumpFixture fixture;
        await tester.runAsync(() async {
          fixture = await _LineJumpFixture.create(
            initialMode: NoteEditorMode.source,
          );
          final created = await fixture.workspace.fileWorkspace.createNewNote(
            title: 'TaskSyncNote',
            bodyMd: '# TaskSyncNote\n\n- [ ] 待同步任务',
            openInTab: true,
          );
          expect(created, isNotNull);
        });
        addTearDown(() async {
          await tester.runAsync(() => fixture.dispose());
        });

        await tester.pumpWidget(
          _wrapWidget(BlinkFileTabWorkbench(workspace: fixture.workspace)),
        );
        await tester.pumpAndSettle();

        final fileId = fixture.workspace.fileWorkspace.activeTab!.fileId;
        final sourceField = tester.widget<TextField>(
          find.byKey(const Key('note_source_input')),
        );
        expect(sourceField.controller!.text, contains('- [ ] 待同步任务'));

        // Simulate toggling the task on disk (as Tasks mode would).
        await tester.runAsync(() async {
          await fixture.fileVault.repository.updateTaskStatus(
            fileId: fileId,
            lineIndex: 2,
            status: TaskStatus.done,
          );
          await fixture.workspace.fileWorkspace.reloadOpenTabFromDiskIfOpen(
            fileId,
          );
        });
        await tester.pumpAndSettle();

        final reloadedField = tester.widget<TextField>(
          find.byKey(const Key('note_source_input')),
        );
        expect(reloadedField.controller!.text, contains('- [x] 待同步任务'));
        expect(
          fixture.workspace.fileWorkspace.activeTab!.externalReloadVersion,
          greaterThan(0),
        );

        // Case 1: Flushing pending drafts before toggling clears dirty state so
        // task toggle + reloadOpenTabFromDiskIfOpen preserves both the flushed
        // edit and the updated task marker.
        reloadedField.controller!.value = const TextEditingValue(
          text: '# TaskSyncNote\n\n- [x] 待同步任务\n已落盘草稿内容',
          selection: TextSelection.collapsed(offset: 30),
        );
        await tester.pump();
        expect(fixture.workspace.fileWorkspace.isTabDirty(fileId), isTrue);

        await tester.runAsync(() async {
          await fixture.workspace.flushPendingDrafts();
        });
        await tester.pump();
        expect(fixture.workspace.fileWorkspace.isTabDirty(fileId), isFalse);

        await tester.runAsync(() async {
          await fixture.fileVault.repository.updateTaskStatus(
            fileId: fileId,
            lineIndex: 2,
            status: TaskStatus.open,
          );
          await fixture.workspace.fileWorkspace.reloadOpenTabFromDiskIfOpen(
            fileId,
          );
        });
        await tester.pumpAndSettle();

        final flushedAndReloaded = tester
            .widget<TextField>(find.byKey(const Key('note_source_input')))
            .controller!
            .text;
        expect(flushedAndReloaded, contains('- [ ] 待同步任务'));
        expect(flushedAndReloaded, contains('已落盘草稿内容'));

        // Case 2: If a tab has unsaved dirty edits when disk changes,
        // reloadOpenTabFromDiskIfOpen MUST NOT overwrite the dirty buffer.
        final versionBeforeDirty =
            fixture.workspace.fileWorkspace.activeTab!.externalReloadVersion;
        final dirtyCtrl = tester
            .widget<TextField>(find.byKey(const Key('note_source_input')))
            .controller!;
        dirtyCtrl.value = const TextEditingValue(
          text: '# TaskSyncNote\n\n- [ ] 待同步任务\n未保存冲突草稿',
          selection: TextSelection.collapsed(offset: 30),
        );
        await tester.pump();
        expect(fixture.workspace.fileWorkspace.isTabDirty(fileId), isTrue);

        await tester.runAsync(() async {
          await fixture.fileVault.repository.updateTaskStatus(
            fileId: fileId,
            lineIndex: 2,
            status: TaskStatus.done,
          );
          await fixture.workspace.fileWorkspace.reloadOpenTabFromDiskIfOpen(
            fileId,
          );
        });
        await tester.pump();

        expect(
          fixture.workspace.fileWorkspace.activeTab!.externalReloadVersion,
          versionBeforeDirty,
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('note_source_input')))
              .controller!
              .text,
          contains('未保存冲突草稿'),
        );

        // Non-open fileId is a safe no-op.
        await tester.runAsync(() async {
          await fixture.workspace.fileWorkspace.reloadOpenTabFromDiskIfOpen(
            'non-existent-file-id',
          );
        });
      },
    );
  });

  group('BlinkMarkdownEditor line jump & SPK-02 IME safety', () {
    testWidgets(
      'source mode jumps to target line, scrolls into view, re-jumps on version bump, and respects SPK-02 composing guard',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 600);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final lines = <String>[
          '# 长文档源码跳转测试',
          '',
          for (var i = 0; i < 45; i++) '第 $i 段正文内容用于拉长视口高度以便验证滚动定位。',
          '- [ ] 目标任务位于第 47 行',
          for (var i = 0; i < 15; i++) '尾部补充段落 $i。',
        ];
        final body = lines.join('\n');
        final targetLine = lines.indexWhere((l) => l.contains('目标任务位于第 47 行'));
        expect(targetLine, 47);

        late _LineJumpFixture fixture;
        late String fileId;
        await tester.runAsync(() async {
          fixture = await _LineJumpFixture.create(
            initialMode: NoteEditorMode.source,
          );
          final created = await fixture.workspace.fileWorkspace.createNewNote(
            title: 'LongSourceNote',
            bodyMd: body,
            openInTab: false,
          );
          fileId = created!.fileId;
          fixture.workspace.fileWorkspace.openFile(
            fileId,
            targetLineIndex: targetLine,
          );
        });
        addTearDown(() async {
          await tester.runAsync(() => fixture.dispose());
        });

        await tester.pumpWidget(
          _wrapWidget(BlinkFileTabWorkbench(workspace: fixture.workspace)),
        );
        await tester.pumpAndSettle();

        final sourceField = tester.widget<TextField>(
          find.byKey(const Key('note_source_input')),
        );
        final ctrl = sourceField.controller!;
        final expectedOffset = WysiwygDocument.charOffsetForLine(
          ctrl.text,
          targetLine,
        );
        expect(ctrl.selection, TextSelection.collapsed(offset: expectedOffset));
        expect(sourceField.focusNode!.hasFocus, isTrue);
        expect(fixture.workspace.fileWorkspace.isTabDirty(fileId), isFalse);

        final scrollView = tester.widget<SingleChildScrollView>(
          find.ancestor(
            of: find.byKey(const Key('note_source_input')),
            matching: find.byType(SingleChildScrollView),
          ),
        );
        expect(scrollView.controller!.offset, greaterThan(0));

        // Move caret & scroll back to top, then re-jump on the already-open tab.
        ctrl.selection = const TextSelection.collapsed(offset: 0);
        scrollView.controller!.jumpTo(0);
        await tester.pump();
        expect(scrollView.controller!.offset, 0);

        fixture.workspace.fileWorkspace.openFile(
          fileId,
          targetLineIndex: targetLine,
        );
        await tester.pumpAndSettle();
        expect(ctrl.selection, TextSelection.collapsed(offset: expectedOffset));
        expect(scrollView.controller!.offset, greaterThan(0));

        // SPK-02 CJK IME guard: simulate active composition, then request jump
        // to line 0. TextEditingValue MUST NOT be clobbered while composing.
        final composingText = '${ctrl.text}\nni';
        final composingRange = TextRange(
          start: composingText.length - 2,
          end: composingText.length,
        );
        ctrl.value = TextEditingValue(
          text: composingText,
          selection: TextSelection.collapsed(offset: composingText.length),
          composing: composingRange,
        );
        await tester.pump();

        fixture.workspace.fileWorkspace.openFile(fileId, targetLineIndex: 0);
        await tester.pump();
        await tester.pump();

        expect(ctrl.value.composing, composingRange);
        expect(
          ctrl.value.selection,
          TextSelection.collapsed(offset: composingText.length),
        );

        // Once composition commits, the deferred jump executes cleanly.
        final committedText = '$body\n你';
        ctrl.value = TextEditingValue(
          text: committedText,
          selection: TextSelection.collapsed(offset: committedText.length),
          composing: TextRange.empty,
        );
        await tester.pumpAndSettle();

        expect(ctrl.value.selection, const TextSelection.collapsed(offset: 0));
      },
    );

    testWidgets(
      'WYSIWYG mode focuses target task block, scrolls into view, and respects SPK-02 composing guard',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 600);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final sections = <String>[
          '# 所见即所得跳转测试',
          '',
          for (var i = 0; i < 24; i++) ...<String>['段落内容 $i，用于撑开足够滚动高度。', ''],
          '- [ ] 目标所见即所得待办',
          '- [ ] 第二个所见即所得待办',
          '',
          '结尾段落。',
        ];
        final body = sections.join('\n');
        final parsed = const BfmEngine().parse(body);
        expect(parsed.tasks, hasLength(2));
        final firstTaskLine = parsed.tasks[0].lineIndex;
        final secondTaskLine = parsed.tasks[1].lineIndex;
        final firstBlockIndex = WysiwygDocument.findBlockIndexForLine(
          body,
          firstTaskLine,
        );
        final secondBlockIndex = WysiwygDocument.findBlockIndexForLine(
          body,
          secondTaskLine,
        );

        late _LineJumpFixture fixture;
        late String fileId;
        await tester.runAsync(() async {
          fixture = await _LineJumpFixture.create(
            initialMode: NoteEditorMode.wysiwyg,
          );
          final created = await fixture.workspace.fileWorkspace.createNewNote(
            title: 'LongWysiwygNote',
            bodyMd: body,
            openInTab: false,
          );
          fileId = created!.fileId;
          fixture.workspace.fileWorkspace.openFile(
            fileId,
            targetLineIndex: firstTaskLine,
          );
        });
        addTearDown(() async {
          await tester.runAsync(() => fixture.dispose());
        });

        await tester.pumpWidget(
          _wrapWidget(BlinkFileTabWorkbench(workspace: fixture.workspace)),
        );
        await tester.pumpAndSettle();

        final firstBlockFinder = find.byKey(
          Key('wysiwyg_block_$firstBlockIndex'),
        );
        final firstBlockFieldFinder = find.descendant(
          of: firstBlockFinder,
          matching: find.byType(TextField),
        );
        expect(firstBlockFieldFinder, findsOneWidget);
        final firstField = tester.widget<TextField>(firstBlockFieldFinder);
        expect(firstField.controller!.text, '目标所见即所得待办');
        expect(firstField.focusNode!.hasFocus, isTrue);

        final scrollView = tester.widget<SingleChildScrollView>(
          find.ancestor(
            of: firstBlockFinder,
            matching: find.byType(SingleChildScrollView),
          ),
        );
        expect(scrollView.controller!.offset, greaterThan(0));

        // SPK-02 guard in WYSIWYG mode: while active block is composing,
        // jumping to secondTaskLine must NOT clobber its TextEditingValue.
        const composingText = '目标所见即所得待办ha';
        const composingRange = TextRange(start: 9, end: 11);
        firstField.controller!.value = const TextEditingValue(
          text: composingText,
          selection: TextSelection.collapsed(offset: 11),
          composing: composingRange,
        );
        await tester.pump();

        fixture.workspace.fileWorkspace.openFile(
          fileId,
          targetLineIndex: secondTaskLine,
        );
        await tester.pump();
        await tester.pump();

        expect(firstBlockFieldFinder, findsOneWidget);
        expect(firstField.controller!.value.composing, composingRange);

        // Commit composition -> deferred jump moves focus to second task block.
        firstField.controller!.value = const TextEditingValue(
          text: '目标所见即所得待办哈',
          selection: TextSelection.collapsed(offset: 10),
          composing: TextRange.empty,
        );
        await tester.pumpAndSettle();

        final secondBlockFinder = find.byKey(
          Key('wysiwyg_block_$secondBlockIndex'),
        );
        final secondFieldFinder = find.descendant(
          of: secondBlockFinder,
          matching: find.byType(TextField),
        );
        expect(secondFieldFinder, findsOneWidget);
        final secondField = tester.widget<TextField>(secondFieldFinder);
        expect(secondField.controller!.text, '第二个所见即所得待办');
        expect(secondField.focusNode!.hasFocus, isTrue);
      },
    );
  });

  group('BlinkMobileFullscreenOpenerPage initialLineIndex', () {
    testWidgets(
      'forwards initialLineIndex to Markdown editor on mobile fullscreen open',
      (tester) async {
        tester.view.physicalSize = const Size(412, 840);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        const body = '# 移动端笔记\n\n第一段\n\n- [ ] 移动端跳转目标待办\n- [ ] 后续事项';
        final targetLine = const BfmEngine().parse(body).tasks.first.lineIndex;
        expect(targetLine, 4);

        late _LineJumpFixture fixture;
        late String fileId;
        await tester.runAsync(() async {
          fixture = await _LineJumpFixture.create(
            initialMode: NoteEditorMode.source,
            isMobile: true,
          );
          final created = await fixture.workspace.fileWorkspace.createNewNote(
            title: 'MobileJumpNote',
            bodyMd: body,
            openInTab: false,
          );
          fileId = created!.fileId;
        });
        addTearDown(() async {
          await tester.runAsync(() => fixture.dispose());
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: BlinkMobileFullscreenOpenerPage(
              workspace: fixture.workspace,
              initialFileId: fileId,
              initialLineIndex: targetLine,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final sourceField = tester.widget<TextField>(
          find.byKey(const Key('note_source_input')),
        );
        final expectedOffset = WysiwygDocument.charOffsetForLine(
          sourceField.controller!.text,
          targetLine,
        );
        expect(
          sourceField.controller!.selection,
          TextSelection.collapsed(offset: expectedOffset),
        );
        expect(sourceField.focusNode!.hasFocus, isTrue);
      },
    );

    testWidgets(
      'forwards initialLineIndex in mobile WYSIWYG mode and focuses target block',
      (tester) async {
        tester.view.physicalSize = const Size(412, 840);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        const body = '# 移动端所见即所得\n\n导语内容\n\n- [ ] 移动端目标块\n- [ ] 后续事项';
        final targetLine = const BfmEngine().parse(body).tasks.first.lineIndex;
        final targetBlockIndex = WysiwygDocument.findBlockIndexForLine(
          body,
          targetLine,
        );

        late _LineJumpFixture fixture;
        late String fileId;
        await tester.runAsync(() async {
          fixture = await _LineJumpFixture.create(
            initialMode: NoteEditorMode.wysiwyg,
            isMobile: true,
          );
          final created = await fixture.workspace.fileWorkspace.createNewNote(
            title: 'MobileWysiwygJumpNote',
            bodyMd: body,
            openInTab: false,
          );
          fileId = created!.fileId;
        });
        addTearDown(() async {
          await tester.runAsync(() => fixture.dispose());
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: BlinkMobileFullscreenOpenerPage(
              workspace: fixture.workspace,
              initialFileId: fileId,
              initialLineIndex: targetLine,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final blockFinder = find.byKey(Key('wysiwyg_block_$targetBlockIndex'));
        final fieldFinder = find.descendant(
          of: blockFinder,
          matching: find.byType(TextField),
        );
        expect(fieldFinder, findsOneWidget);
        final field = tester.widget<TextField>(fieldFinder);
        expect(field.controller!.text, '移动端目标块');
        expect(field.focusNode!.hasFocus, isTrue);
      },
    );
  });
}
