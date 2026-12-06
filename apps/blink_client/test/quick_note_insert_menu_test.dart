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
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/ui/quick_note_insert_menu.dart';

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

class _QuickNoteTestFixture {
  _QuickNoteTestFixture({
    required this.tempRoot,
    required this.lifecycle,
    required this.workspace,
  });

  final Directory tempRoot;
  final DesktopLifecycleController lifecycle;
  final BlinkWorkspaceController workspace;

  static Future<_QuickNoteTestFixture> create({
    BlinkNavDestination? initialDestination = BlinkNavDestination.memos,
    bool createLegacyFormat1 = false,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_qn_plus_');
    final dataRoot = Directory('${tempRoot.path}${Platform.pathSeparator}data')
      ..createSync(recursive: true);
    final paths = BlinkPaths(dataRoot: dataRoot);
    final vaultDir = paths.defaultVaultDir..createSync(recursive: true);

    if (createLegacyFormat1) {
      final legacyVault = await VaultManager.open(
        VaultConfig(vaultDir: vaultDir, expectedChannel: BlinkChannel.blinkDev),
      );
      await legacyVault.raw.createEntry(bodyMd: '已有旧版小记');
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
    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: _FakeFilePicker(),
      shellLauncher: RecordingOsShellLauncher(),
      initialDestination: initialDestination,
      enableMirrorExporter: false,
      isMobilePlatformOverride: false,
    );
    await workspace.initialize();

    return _QuickNoteTestFixture(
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

Future<void> _drainIo(
  WidgetTester tester, {
  int maxRounds = 40,
  bool Function()? until,
}) async {
  for (var i = 0; i < maxRounds; i++) {
    await tester.pump();
    if (until != null && until()) {
      break;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
  }
  await tester.pumpAndSettle();
}

Widget _buildStandaloneHarness({
  required BlinkSyntaxTextController controller,
  required FocusNode focusNode,
  bool isMobile = false,
  BlinkSurfaceMode surfaceMode = BlinkSurfaceMode.day,
  ValueChanged<QuickNoteInsertAction>? onInserted,
  List<QuickNoteSheetExtraAction> mobileExtraActions =
      const <QuickNoteSheetExtraAction>[],
}) {
  final theme = switch (surfaceMode) {
    BlinkSurfaceMode.day => BlinkTheme.day(),
    BlinkSurfaceMode.sepia => BlinkTheme.sepia(),
    BlinkSurfaceMode.dark => BlinkTheme.dark(),
  };
  return MaterialApp(
    theme: theme,
    home: Scaffold(
      body: Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                key: const Key('harness_input'),
                controller: controller,
                focusNode: focusNode,
                minLines: 1,
                maxLines: 6,
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  BlinkQuickNoteInsertButton(
                    controller: controller,
                    focusNode: focusNode,
                    isMobile: isMobile,
                    onInserted: onInserted,
                    mobileExtraActions: mobileExtraActions,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('QuickNoteInsertHelper unit tests', () {
    test('empty input inserts every quick-input option with exact caret', () {
      const empty = TextEditingValue(
        text: '',
        selection: TextSelection.collapsed(offset: 0),
      );

      final todo = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.todo,
      )!;
      expect(todo.text, '- [ ] ');
      expect(todo.selection, const TextSelection.collapsed(offset: 6));

      final bullet = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.bulletList,
      )!;
      expect(bullet.text, '- ');
      expect(bullet.selection, const TextSelection.collapsed(offset: 2));

      final ordered = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.orderedList,
      )!;
      expect(ordered.text, '1. ');
      expect(ordered.selection, const TextSelection.collapsed(offset: 3));

      final heading = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.heading,
      )!;
      expect(heading.text, '# ');
      expect(heading.selection, const TextSelection.collapsed(offset: 2));

      final quote = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.quote,
      )!;
      expect(quote.text, '> ');
      expect(quote.selection, const TextSelection.collapsed(offset: 2));

      final codeBlock = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.codeBlock,
      )!;
      expect(codeBlock.text, '```\n\n```');
      expect(codeBlock.selection, const TextSelection.collapsed(offset: 4));

      final tag = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.tag,
      )!;
      expect(tag.text, '#');
      expect(tag.selection, const TextSelection.collapsed(offset: 1));

      final wikiLink = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.wikiLink,
      )!;
      expect(wikiLink.text, '[[]]');
      expect(wikiLink.selection, const TextSelection.collapsed(offset: 2));

      final highlight = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.highlight,
      )!;
      expect(highlight.text, '====');
      expect(highlight.selection, const TextSelection.collapsed(offset: 2));

      final privateTag = QuickNoteInsertHelper.transform(
        empty,
        QuickNoteInsertAction.privateTag,
      )!;
      expect(privateTag.text, '#private ');
      expect(privateTag.selection, const TextSelection.collapsed(offset: 9));
      expect(const BfmEngine().parse(privateTag.text).hasPrivateToken, isTrue);
    });

    test('line-prefix actions insert at line start without extra newline and split cleanly mid-line', () {
      // Line start on existing text: prepends directly.
      const atStart = TextEditingValue(
        text: '买牛奶',
        selection: TextSelection.collapsed(offset: 0),
      );
      final startTodo = QuickNoteInsertHelper.transform(
        atStart,
        QuickNoteInsertAction.todo,
      )!;
      expect(startTodo.text, '- [ ] 买牛奶');
      expect(startTodo.selection, const TextSelection.collapsed(offset: 6));

      // Idempotent when already prefixed at cursor.
      const alreadyTodo = TextEditingValue(
        text: '- [ ] 买牛奶',
        selection: TextSelection.collapsed(offset: 0),
      );
      final idem = QuickNoteInsertHelper.transform(
        alreadyTodo,
        QuickNoteInsertAction.todo,
      )!;
      expect(idem.text, '- [ ] 买牛奶');
      expect(idem.selection, const TextSelection.collapsed(offset: 6));

      // Indented line-start preserves indent and remains idempotent / converts cleanly.
      const indentedTodoAtZero = TextEditingValue(
        text: '  - [ ] 买牛奶',
        selection: TextSelection.collapsed(offset: 0),
      );
      final indentedIdem = QuickNoteInsertHelper.transform(
        indentedTodoAtZero,
        QuickNoteInsertAction.todo,
      )!;
      expect(indentedIdem.text, '  - [ ] 买牛奶');
      expect(indentedIdem.selection, const TextSelection.collapsed(offset: 8));

      // Collapsed line-start converts between list/todo/ordered without stacking prefixes.
      const bulletAtZero = TextEditingValue(
        text: '- 买牛奶',
        selection: TextSelection.collapsed(offset: 0),
      );
      final bulletToTodo = QuickNoteInsertHelper.transform(
        bulletAtZero,
        QuickNoteInsertAction.todo,
      )!;
      expect(bulletToTodo.text, '- [ ] 买牛奶');
      expect(bulletToTodo.selection, const TextSelection.collapsed(offset: 6));

      final todoToBullet = QuickNoteInsertHelper.transform(
        alreadyTodo,
        QuickNoteInsertAction.bulletList,
      )!;
      expect(todoToBullet.text, '- 买牛奶');
      expect(todoToBullet.selection, const TextSelection.collapsed(offset: 2));

      const orderedAtZero = TextEditingValue(
        text: '1. 买牛奶',
        selection: TextSelection.collapsed(offset: 0),
      );
      final orderedToTodo = QuickNoteInsertHelper.transform(
        orderedAtZero,
        QuickNoteInsertAction.todo,
      )!;
      expect(orderedToTodo.text, '- [ ] 买牛奶');
      expect(orderedToTodo.selection, const TextSelection.collapsed(offset: 6));

      const indentedBulletAtZero = TextEditingValue(
        text: '  - 买牛奶',
        selection: TextSelection.collapsed(offset: 0),
      );
      final indentedBulletToTodo = QuickNoteInsertHelper.transform(
        indentedBulletAtZero,
        QuickNoteInsertAction.todo,
      )!;
      expect(indentedBulletToTodo.text, '  - [ ] 买牛奶');
      expect(
        indentedBulletToTodo.selection,
        const TextSelection.collapsed(offset: 8),
      );

      const indentedBulletAfterSpaces = TextEditingValue(
        text: '  - 买牛奶',
        selection: TextSelection.collapsed(offset: 2),
      );
      final indentedBulletToOrdered = QuickNoteInsertHelper.transform(
        indentedBulletAfterSpaces,
        QuickNoteInsertAction.orderedList,
      )!;
      expect(indentedBulletToOrdered.text, '  1. 买牛奶');
      expect(
        indentedBulletToOrdered.selection,
        const TextSelection.collapsed(offset: 5),
      );

      // End of non-empty line: starts a new line with prefix.
      const atEnd = TextEditingValue(
        text: '今天安排',
        selection: TextSelection.collapsed(offset: 4),
      );
      final endTodo = QuickNoteInsertHelper.transform(
        atEnd,
        QuickNoteInsertAction.todo,
      )!;
      expect(endTodo.text, '今天安排\n- [ ] ');
      expect(endTodo.selection, const TextSelection.collapsed(offset: 11));

      // Mid-line cursor: cleanly moves remainder onto the new prefixed line.
      const midLine = TextEditingValue(
        text: '今天买牛奶',
        selection: TextSelection.collapsed(offset: 2),
      );
      final midBullet = QuickNoteInsertHelper.transform(
        midLine,
        QuickNoteInsertAction.bulletList,
      )!;
      expect(midBullet.text, '今天\n- 买牛奶');
      expect(midBullet.selection, const TextSelection.collapsed(offset: 5));

      // Ordered list auto-increments from previous numbered item.
      const afterOne = TextEditingValue(
        text: '1. 第一项',
        selection: TextSelection.collapsed(offset: 6),
      );
      final nextOrdered = QuickNoteInsertHelper.transform(
        afterOne,
        QuickNoteInsertAction.orderedList,
      )!;
      expect(nextOrdered.text, '1. 第一项\n2. ');
      expect(nextOrdered.selection, const TextSelection.collapsed(offset: 10));

      const blankAfterTwo = TextEditingValue(
        text: '1. 第一项\n2. 第二项\n',
        selection: TextSelection.collapsed(offset: 14),
      );
      final thirdOrdered = QuickNoteInsertHelper.transform(
        blankAfterTwo,
        QuickNoteInsertAction.orderedList,
      )!;
      expect(thirdOrdered.text, '1. 第一项\n2. 第二项\n3. ');
      expect(thirdOrdered.selection, const TextSelection.collapsed(offset: 17));
    });

    test('multi-line selection prefixes each line, increments ordered lists, and converts cleanly', () {
      const multiLine = TextEditingValue(
        text: '买牛奶\n取快递\n回复邮件',
        selection: TextSelection(baseOffset: 0, extentOffset: 12),
      );

      final todos = QuickNoteInsertHelper.transform(
        multiLine,
        QuickNoteInsertAction.todo,
      )!;
      expect(todos.text, '- [ ] 买牛奶\n- [ ] 取快递\n- [ ] 回复邮件');
      expect(
        todos.selection,
        TextSelection.collapsed(offset: todos.text.length),
      );

      final bullets = QuickNoteInsertHelper.transform(
        multiLine,
        QuickNoteInsertAction.bulletList,
      )!;
      expect(bullets.text, '- 买牛奶\n- 取快递\n- 回复邮件');

      final ordered = QuickNoteInsertHelper.transform(
        multiLine,
        QuickNoteInsertAction.orderedList,
      )!;
      expect(ordered.text, '1. 买牛奶\n2. 取快递\n3. 回复邮件');

      final quoted = QuickNoteInsertHelper.transform(
        multiLine,
        QuickNoteInsertAction.quote,
      )!;
      expect(quoted.text, '> 买牛奶\n> 取快递\n> 回复邮件');

      // Blank lines between items stay blank while numbering continues cleanly.
      const withBlank = TextEditingValue(
        text: '买牛奶\n\n取快递',
        selection: TextSelection(baseOffset: 0, extentOffset: 8),
      );
      final orderedWithBlank = QuickNoteInsertHelper.transform(
        withBlank,
        QuickNoteInsertAction.orderedList,
      )!;
      expect(orderedWithBlank.text, '1. 买牛奶\n\n2. 取快递');

      // Switching bullet list selection to todo replaces `- ` instead of `- [ ] - `.
      const existingBullets = TextEditingValue(
        text: '- 买牛奶\n- 取快递',
        selection: TextSelection(baseOffset: 0, extentOffset: 11),
      );
      final convertedTodos = QuickNoteInsertHelper.transform(
        existingBullets,
        QuickNoteInsertAction.todo,
      )!;
      expect(convertedTodos.text, '- [ ] 买牛奶\n- [ ] 取快递');

      // Selection ending immediately after `\n` does not touch the following line.
      const firstLineWithNewline = TextEditingValue(
        text: '第一行\n第二行',
        selection: TextSelection(baseOffset: 0, extentOffset: 4),
      );
      final onlyFirst = QuickNoteInsertHelper.transform(
        firstLineWithNewline,
        QuickNoteInsertAction.heading,
      )!;
      expect(onlyFirst.text, '# 第一行\n第二行');
    });

    test('inline and code-block actions wrap selections and respect word boundaries', () {
      // Code block mid-line splits cleanly without corrupting trailing text.
      const midCode = TextEditingValue(
        text: '前文后文',
        selection: TextSelection.collapsed(offset: 2),
      );
      final codeMid = QuickNoteInsertHelper.transform(
        midCode,
        QuickNoteInsertAction.codeBlock,
      )!;
      expect(codeMid.text, '前文\n```\n\n```\n后文');
      expect(codeMid.selection, const TextSelection.collapsed(offset: 7));

      // Code block wrapping selected multi-line code.
      const selectedCode = TextEditingValue(
        text: 'final a = 1;\nfinal b = 2;',
        selection: TextSelection(baseOffset: 0, extentOffset: 25),
      );
      final wrappedCode = QuickNoteInsertHelper.transform(
        selectedCode,
        QuickNoteInsertAction.codeBlock,
      )!;
      expect(wrappedCode.text, '```\nfinal a = 1;\nfinal b = 2;\n```');
      expect(
        wrappedCode.selection,
        TextSelection.collapsed(offset: wrappedCode.text.length),
      );

      // Tag mid-line adds leading space boundary; avoids duplicate space.
      const tagMid = TextEditingValue(
        text: '读书思考',
        selection: TextSelection.collapsed(offset: 4),
      );
      final taggedMid = QuickNoteInsertHelper.transform(
        tagMid,
        QuickNoteInsertAction.tag,
      )!;
      expect(taggedMid.text, '读书思考 #');
      expect(taggedMid.selection, const TextSelection.collapsed(offset: 6));

      const tagWrap = TextEditingValue(
        text: '计划阅读笔记',
        selection: TextSelection(baseOffset: 2, extentOffset: 4),
      );
      final wrappedTag = QuickNoteInsertHelper.transform(
        tagWrap,
        QuickNoteInsertAction.tag,
      )!;
      expect(wrappedTag.text, '计划 #阅读 笔记');
      expect(wrappedTag.selection, const TextSelection.collapsed(offset: 7));

      // Double-`#` prevention: tapping tag right after `#`, before `#`, or selecting word after `#`.
      const afterHash = TextEditingValue(
        text: '#',
        selection: TextSelection.collapsed(offset: 1),
      );
      final secondTag = QuickNoteInsertHelper.transform(
        afterHash,
        QuickNoteInsertAction.tag,
      )!;
      expect(secondTag.text, '#');
      expect(secondTag.selection, const TextSelection.collapsed(offset: 1));

      const midAfterHash = TextEditingValue(
        text: '笔记 #',
        selection: TextSelection.collapsed(offset: 4),
      );
      final midSecondTag = QuickNoteInsertHelper.transform(
        midAfterHash,
        QuickNoteInsertAction.tag,
      )!;
      expect(midSecondTag.text, '笔记 #');
      expect(midSecondTag.selection, const TextSelection.collapsed(offset: 4));

      const beforeExistingHash = TextEditingValue(
        text: '#阅读',
        selection: TextSelection.collapsed(offset: 0),
      );
      final beforeHashTag = QuickNoteInsertHelper.transform(
        beforeExistingHash,
        QuickNoteInsertAction.tag,
      )!;
      expect(beforeHashTag.text, '#阅读');
      expect(beforeHashTag.selection, const TextSelection.collapsed(offset: 1));

      const wordAfterHashSelected = TextEditingValue(
        text: '#阅读',
        selection: TextSelection(baseOffset: 1, extentOffset: 3),
      );
      final noDoubleHashWrap = QuickNoteInsertHelper.transform(
        wordAfterHashSelected,
        QuickNoteInsertAction.tag,
      )!;
      expect(noDoubleHashWrap.text, '#阅读 ');
      expect(
        noDoubleHashWrap.selection,
        const TextSelection.collapsed(offset: 4),
      );

      // Wiki link & highlight wrap selection cleanly.
      const linkWrap = TextEditingValue(
        text: '参考读书笔记',
        selection: TextSelection(baseOffset: 2, extentOffset: 6),
      );
      final wrappedLink = QuickNoteInsertHelper.transform(
        linkWrap,
        QuickNoteInsertAction.wikiLink,
      )!;
      expect(wrappedLink.text, '参考[[读书笔记]]');
      expect(wrappedLink.selection, const TextSelection.collapsed(offset: 10));

      const hlWrap = TextEditingValue(
        text: '记住核心观点',
        selection: TextSelection(baseOffset: 2, extentOffset: 6),
      );
      final wrappedHl = QuickNoteInsertHelper.transform(
        hlWrap,
        QuickNoteInsertAction.highlight,
      )!;
      expect(wrappedHl.text, '记住==核心观点==');
      expect(wrappedHl.selection, const TextSelection.collapsed(offset: 10));

      // `#private` preserves selected text, ensures spacing, and stays idempotent.
      const privateOnSelection = TextEditingValue(
        text: '重要秘密',
        selection: TextSelection(baseOffset: 0, extentOffset: 4),
      );
      final withPrivate = QuickNoteInsertHelper.transform(
        privateOnSelection,
        QuickNoteInsertAction.privateTag,
      )!;
      expect(withPrivate.text, '重要秘密 #private ');
      expect(withPrivate.selection, const TextSelection.collapsed(offset: 14));
      expect(const BfmEngine().parse(withPrivate.text).hasPrivateToken, isTrue);

      final secondPrivate = QuickNoteInsertHelper.transform(
        withPrivate,
        QuickNoteInsertAction.privateTag,
      )!;
      expect(secondPrivate.text, '重要秘密 #private ');

      // Inserting `#private` right before an existing space advances caret past it.
      const beforeSpace = TextEditingValue(
        text: '前文 后文',
        selection: TextSelection.collapsed(offset: 2),
      );
      final privateBeforeSpace = QuickNoteInsertHelper.transform(
        beforeSpace,
        QuickNoteInsertAction.privateTag,
      )!;
      expect(privateBeforeSpace.text, '前文 #private 后文');
      expect(
        privateBeforeSpace.selection,
        const TextSelection.collapsed(offset: 12),
      );
    });

    test('SPK-02 Rule 1: active IME composition blocks every quick-input action without mutation', () {
      const composingValue = TextEditingValue(
        text: 'ni hao',
        selection: TextSelection.collapsed(offset: 6),
        composing: TextRange(start: 0, end: 6),
      );
      final controller = BlinkSyntaxTextController()..value = composingValue;
      addTearDown(controller.dispose);

      for (final action in QuickNoteInsertAction.values) {
        expect(QuickNoteInsertHelper.transform(composingValue, action), null);
        expect(QuickNoteInsertHelper.apply(controller, action), isFalse);
        expect(controller.value, composingValue);
      }
    });

    test('BlinkSyntaxTextController wikiLink autocomplete consumes closing ]] after [[]] quick-insert', () {
      final controller = BlinkSyntaxTextController();
      addTearDown(controller.dispose);

      expect(
        QuickNoteInsertHelper.apply(controller, QuickNoteInsertAction.wikiLink),
        isTrue,
      );
      expect(controller.text, '[[]]');
      expect(controller.selection, const TextSelection.collapsed(offset: 2));

      // Simulate user typing query inside `[[|]]`.
      controller.value = const TextEditingValue(
        text: '[[读书]]',
        selection: TextSelection.collapsed(offset: 4),
      );
      final trigger = BlinkSyntaxTextController.detectAutocompleteTrigger(
        controller.value,
      );
      expect(trigger, isNotNull);
      expect(trigger!.kind, AutocompleteTriggerKind.wikiLink);
      expect(trigger.query, '读书');

      final applied = controller.applyAutocompleteSelection(
        trigger,
        '[[entry:019349c8-7c10-7b22-9a11-4058c2e90101|读书笔记]]',
      );
      expect(applied, isTrue);
      expect(
        controller.text,
        '[[entry:019349c8-7c10-7b22-9a11-4058c2e90101|读书笔记]]',
      );
    });
  });

  group('BlinkQuickNoteInsertButton widget tests', () {
    testWidgets(
      'desktop menu opens, inserts options on empty/mid-line/selection, restores focus, and guards IME',
      (tester) async {
        final controller = BlinkSyntaxTextController();
        final focusNode = FocusNode();
        addTearDown(controller.dispose);
        addTearDown(focusNode.dispose);

        await tester.pumpWidget(
          _buildStandaloneHarness(controller: controller, focusNode: focusNode),
        );
        await tester.pumpAndSettle();

        // 1. Open `+` menu on empty input -> insert todo -> focus & caret restored.
        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('quick_note_insert_todo')), findsOneWidget);
        expect(
          find.byKey(const Key('quick_note_insert_bullet_list')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_note_insert_ordered_list')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_note_insert_heading')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_note_insert_quote')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_note_insert_code_block')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('quick_note_insert_tag')), findsOneWidget);
        expect(
          find.byKey(const Key('quick_note_insert_wiki_link')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_note_insert_highlight')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('quick_note_insert_private_tag')),
          findsOneWidget,
        );
        expect(find.textContaining('BFM'), findsNothing);

        await tester.tap(find.byKey(const Key('quick_note_insert_todo')));
        await tester.pumpAndSettle();
        expect(controller.text, '- [ ] ');
        expect(controller.selection, const TextSelection.collapsed(offset: 6));
        expect(focusNode.hasFocus, isTrue);

        // 2. Mid-line cursor -> insert bullet list starts a new line.
        controller.value = const TextEditingValue(
          text: '先写第一行',
          selection: TextSelection.collapsed(offset: 5),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('quick_note_insert_bullet_list')),
        );
        await tester.pumpAndSettle();
        expect(controller.text, '先写第一行\n- ');
        expect(controller.selection, const TextSelection.collapsed(offset: 8));
        expect(focusNode.hasFocus, isTrue);

        // 3. Multi-line selection -> ordered list numbers every line.
        controller.value = const TextEditingValue(
          text: '整理资料\n核对进度',
          selection: TextSelection(baseOffset: 0, extentOffset: 9),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('quick_note_insert_ordered_list')),
        );
        await tester.pumpAndSettle();
        expect(controller.text, '1. 整理资料\n2. 核对进度');
        expect(focusNode.hasFocus, isTrue);

        // 4. Inline wrap on selection -> wiki link wraps selection.
        controller.value = const TextEditingValue(
          text: '读书笔记',
          selection: TextSelection(baseOffset: 0, extentOffset: 4),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('quick_note_insert_wiki_link')));
        await tester.pumpAndSettle();
        expect(controller.text, '[[读书笔记]]');
        expect(controller.selection, const TextSelection.collapsed(offset: 8));
        expect(focusNode.hasFocus, isTrue);

        // 5. Active IME composition -> menu action must NOT corrupt composing value.
        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        const composing = TextEditingValue(
          text: 'pinyin',
          selection: TextSelection.collapsed(offset: 6),
          composing: TextRange(start: 0, end: 6),
        );
        controller.value = composing;
        await tester.tap(find.byKey(const Key('quick_note_insert_quote')));
        await tester.pumpAndSettle();
        expect(controller.value, composing);
      },
    );

    testWidgets(
      'desktop + button supports keyboard open, arrow navigation, Enter select, and Esc dismiss',
      (tester) async {
        final controller = BlinkSyntaxTextController();
        final focusNode = FocusNode();
        addTearDown(controller.dispose);
        addTearDown(focusNode.dispose);

        await tester.pumpWidget(
          _buildStandaloneHarness(controller: controller, focusNode: focusNode),
        );
        await tester.pumpAndSettle();

        // Focus `+` button via Tab from input and open with Enter.
        focusNode.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('quick_note_insert_todo')), findsOneWidget);

        // Dismiss with Esc leaves text untouched.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('quick_note_insert_todo')), findsNothing);
        expect(controller.text, isEmpty);

        // Re-open with Space, move to first/second item via ArrowDown, select with Enter.
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('quick_note_insert_todo')), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        expect(controller.text, anyOf('- [ ] ', '- '));
        expect(focusNode.hasFocus, isTrue);
      },
    );

    testWidgets(
      'renders cleanly across Day, Sepia, and Dark themes without exceptions',
      (tester) async {
        for (final mode in BlinkSurfaceMode.values) {
          final controller = BlinkSyntaxTextController();
          final focusNode = FocusNode();

          await tester.pumpWidget(
            _buildStandaloneHarness(
              controller: controller,
              focusNode: focusNode,
              surfaceMode: mode,
            ),
          );
          await tester.pumpAndSettle();

          await tester.tap(find.byKey(const Key('quick_note_insert_button')));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(
            find.byKey(const Key('quick_note_insert_private_tag')),
            findsOneWidget,
          );
          await tester.tap(find.byKey(const Key('quick_note_insert_heading')));
          await tester.pumpAndSettle();
          expect(controller.text, '# ');
          expect(tester.takeException(), isNull);

          controller.dispose();
          focusNode.dispose();
        }
      },
    );

    testWidgets(
      'mobile bottom sheet meets >=44dp touch targets, inserts options, and restores focus',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final controller = BlinkSyntaxTextController();
        final focusNode = FocusNode();
        addTearDown(controller.dispose);
        addTearDown(focusNode.dispose);

        await tester.pumpWidget(
          _buildStandaloneHarness(
            controller: controller,
            focusNode: focusNode,
            isMobile: true,
          ),
        );
        await tester.pumpAndSettle();

        final buttonFinder = find.byKey(const Key('quick_note_insert_button'));
        final buttonSize = tester.getSize(buttonFinder);
        expect(buttonSize.width, greaterThanOrEqualTo(44));
        expect(buttonSize.height, greaterThanOrEqualTo(44));

        await tester.tap(buttonFinder);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('quick_note_insert_sheet')),
          findsOneWidget,
        );

        final todoTileFinder = find.byKey(const Key('quick_note_insert_todo'));
        expect(todoTileFinder, findsOneWidget);
        expect(tester.getSize(todoTileFinder).height, greaterThanOrEqualTo(44));

        await tester.tap(todoTileFinder);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('quick_note_insert_sheet')), findsNothing);
        expect(controller.text, '- [ ] ');
        expect(controller.selection, const TextSelection.collapsed(offset: 6));
        expect(focusNode.hasFocus, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Quick Notes integrated composer coverage (format 2, format 1, quick capture)', () {
    testWidgets(
      'Format 2 BlinkFileMemosPage desktop (1280x800 & narrow 760x560): + inserts todo/list/#private and saves blink',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _QuickNoteTestFixture.create(
            initialDestination: BlinkNavDestination.memos,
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
        expect(find.byKey(const Key('file_memos_page')), findsOneWidget);

        // Open `+`, insert todo, type text, insert ordered list, insert `#private`.
        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('quick_note_insert_todo')));
        await tester.pumpAndSettle();

        final field = tester.widget<TextField>(
          find.byKey(const Key('file_memo_composer_input')),
        );
        expect(field.controller?.text, '- [ ] ');
        expect(field.focusNode?.hasFocus, isTrue);

        // Add task prose and use `+` to insert a `#private` marker.
        field.controller!.value = const TextEditingValue(
          text: '- [ ] 采购清单',
          selection: TextSelection.collapsed(offset: 10),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('quick_note_insert_private_tag')),
        );
        await tester.pumpAndSettle();
        expect(field.controller?.text, '- [ ] 采购清单 #private ');

        // Resize to narrow desktop minimum (760x560) and verify zero overflow.
        tester.view.physicalSize = const Size(760, 560);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('quick_note_insert_bullet_list')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('quick_note_insert_bullet_list')),
        );
        await tester.pumpAndSettle();
        expect(field.controller?.text, '- [ ] 采购清单 #private \n- ');
        expect(tester.takeException(), isNull);

        // Submit blink and verify file-vault created a private blink with task.
        await tester.tap(find.byKey(const Key('file_memo_submit_button')));
        await _drainIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.allBlinks.isNotEmpty,
        );
        final blinks = fixture.workspace.fileWorkspace.allBlinks;
        expect(blinks, hasLength(1));
        expect(blinks.first.isPrivate, isTrue);
        expect(blinks.first.bodyMd, contains('- [ ] 采购清单'));
        expect(blinks.first.bodyMd, contains('#private'));
      },
    );

    testWidgets(
      'Format 2 BlinkFileMemosPage mobile (390x844): + opens bottom sheet, inserts ordered list, and preserves focus',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _QuickNoteTestFixture.create(
            initialDestination: BlinkNavDestination.memos,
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
        expect(find.byKey(const Key('file_memos_page')), findsOneWidget);

        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('quick_note_insert_sheet')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const Key('quick_note_insert_ordered_list')),
        );
        await tester.pumpAndSettle();

        final field = tester.widget<TextField>(
          find.byKey(const Key('file_memo_composer_input')),
        );
        expect(field.controller?.text, '1. ');
        expect(field.focusNode?.hasFocus, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Format 1 BlinkMemosPage desktop & mobile: + menu inserts lists/quotes while preserving existing toolbar and mobile actions',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _QuickNoteTestFixture.create(
            initialDestination: BlinkNavDestination.memos,
            createLegacyFormat1: true,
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
        expect(find.byKey(const Key('desktop_memo_composer')), findsOneWidget);
        expect(find.byKey(const Key('composer_tag_button')), findsOneWidget);
        expect(find.byKey(const Key('composer_task_button')), findsOneWidget);
        expect(
          find.byKey(const Key('composer_private_toggle')),
          findsOneWidget,
        );

        // Desktop `+` inserts quote and restores focus.
        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('quick_note_insert_quote')));
        await tester.pumpAndSettle();
        final desktopField = tester.widget<TextField>(
          find.byKey(const Key('editor_text_field')),
        );
        expect(desktopField.controller?.text, '> ');
        expect(desktopField.focusNode?.hasFocus, isTrue);

        // Switch viewport to mobile (390x844): `mobile_composer_more` opens sheet with
        // quick-input grid plus legacy attach/private actions.
        tester.view.physicalSize = const Size(390, 844);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_composer_more')), findsOneWidget);

        await tester.tap(find.byKey(const Key('mobile_composer_more')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('quick_note_insert_sheet')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('mobile_more_attach')), findsOneWidget);
        expect(find.byKey(const Key('mobile_more_private')), findsOneWidget);

        await tester.tap(
          find.byKey(const Key('quick_note_insert_bullet_list')),
        );
        await tester.pumpAndSettle();
        final mobileField = tester.widget<TextField>(
          find.byKey(const Key('editor_text_field')),
        );
        expect(mobileField.controller?.text, '> \n- ');
        expect(mobileField.focusNode?.hasFocus, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Global BlinkQuickCaptureOverlay (Ctrl+N): + button works cleanly including narrow width (760x560)',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(760, 560);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _QuickNoteTestFixture.create(
            initialDestination: BlinkNavDestination.explorer,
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

        fixture.workspace.fileWorkspace.openQuickCapture();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('quick_capture_overlay')), findsOneWidget);

        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('quick_note_insert_ordered_list')),
        );
        await tester.pumpAndSettle();

        final captureField = tester.widget<TextField>(
          find.byKey(const Key('quick_capture_input')),
        );
        expect(captureField.controller?.text, '1. ');
        expect(captureField.focusNode?.hasFocus, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Format 2 BlinkFileMemosPage & QuickCaptureOverlay: toggling privacy OFF strips #private and saves as normal blink',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _QuickNoteTestFixture.create(
            initialDestination: BlinkNavDestination.memos,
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

        // 1. Format 2 BlinkFileMemosPage: insert `#private` -> toggle privacy pill OFF -> saves normal blink.
        final memoField = tester.widget<TextField>(
          find.byKey(const Key('file_memo_composer_input')),
        );
        memoField.controller!.value = const TextEditingValue(
          text: '普通小记想法',
          selection: TextSelection.collapsed(offset: 6),
        );
        await tester.pump();

        await tester.tap(find.byKey(const Key('quick_note_insert_button')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('quick_note_insert_private_tag')),
        );
        await tester.pumpAndSettle();
        expect(memoField.controller?.text, '普通小记想法 #private ');

        // Active IME composition must prevent toggle from mutating text.
        const composingPrivate = TextEditingValue(
          text: '普通小记想法 #private ',
          selection: TextSelection.collapsed(offset: 16),
          composing: TextRange(start: 0, end: 2),
        );
        memoField.controller!.value = composingPrivate;
        await tester.tap(find.byKey(const Key('file_memo_private_toggle')));
        await tester.pump();
        expect(memoField.controller?.value, composingPrivate);

        // Clear composing, toggle privacy pill OFF -> `#private` stripped cleanly.
        memoField.controller!.value = const TextEditingValue(
          text: '普通小记想法 #private ',
          selection: TextSelection.collapsed(offset: 16),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('file_memo_private_toggle')));
        await tester.pumpAndSettle();
        expect(memoField.controller?.text, '普通小记想法');

        await tester.tap(find.byKey(const Key('file_memo_submit_button')));
        await _drainIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.allBlinks.length == 1,
        );
        expect(
          fixture.workspace.fileWorkspace.allBlinks.first.isPrivate,
          false,
        );
        expect(
          fixture.workspace.fileWorkspace.allBlinks.first.bodyMd,
          '普通小记想法',
        );

        // 2. Global BlinkQuickCaptureOverlay: insert `#private` -> toggle privacy pill OFF -> saves normal blink.
        fixture.workspace.fileWorkspace.openQuickCapture();
        await tester.pumpAndSettle();
        final captureField = tester.widget<TextField>(
          find.byKey(const Key('quick_capture_input')),
        );
        captureField.controller!.value = const TextEditingValue(
          text: '速记常规内容',
          selection: TextSelection.collapsed(offset: 6),
        );
        await tester.pump();

        await tester.tap(
          find.byKey(const Key('quick_note_insert_button')).last,
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('quick_note_insert_private_tag')),
        );
        await tester.pumpAndSettle();
        expect(captureField.controller?.text, '速记常规内容 #private ');
        expect(fixture.workspace.fileWorkspace.quickCapturePrivate, isTrue);

        await tester.tap(find.byKey(const Key('quick_capture_private_toggle')));
        await tester.pumpAndSettle();
        expect(captureField.controller?.text, '速记常规内容');
        expect(fixture.workspace.fileWorkspace.quickCapturePrivate, isFalse);

        await tester.tap(find.byKey(const Key('quick_capture_submit_button')));
        await _drainIo(
          tester,
          until: () => fixture.workspace.fileWorkspace.allBlinks.length == 2,
        );
        final savedQuickCapture = fixture.workspace.fileWorkspace.allBlinks
            .firstWhere((item) => item.bodyMd == '速记常规内容');
        expect(savedQuickCapture.isPrivate, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
