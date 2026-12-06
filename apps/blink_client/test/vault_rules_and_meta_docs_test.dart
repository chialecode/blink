import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/mobile_files_controller.dart';
import 'package:blink_client/application/search_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/ui/mobile_fullscreen_opener_page.dart';
import 'package:blink_client/ui/search_modal.dart';
import 'package:blink_client/ui/settings_page.dart';
import 'package:blink_client/ui/sync_status_capsule.dart';
import 'package:blink_client/ui/workspace_meta_docs_panel.dart';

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

class _RulesUiFixture {
  _RulesUiFixture({
    required this.tempRoot,
    required this.paths,
    required this.lifecycle,
    required this.workspace,
  });

  final Directory tempRoot;
  final BlinkPaths paths;
  final DesktopLifecycleController lifecycle;
  final BlinkWorkspaceController workspace;

  FileVault get vault => workspace.fileVault!;

  static Future<_RulesUiFixture> create({
    BlinkNavDestination? initialDestination,
    SettingsCategory initialSettingsCategory = SettingsCategory.filesAndFolders,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_rules_ui_96_');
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
      isMobilePlatformOverride: false,
    );
    await workspace.initialize();

    return _RulesUiFixture(
      tempRoot: tempRoot,
      paths: paths,
      lifecycle: lifecycle,
      workspace: workspace,
    );
  }

  Future<void> writeVaultText(String relPath, String content) async {
    final file = vault.layout.fileOf(relPath);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  }

  Future<void> writeVaultBytes(String relPath, List<int> bytes) async {
    final file = vault.layout.fileOf(relPath);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
  }

  Future<void> rescanAndRefresh() async {
    await vault.scanAndDerive();
    await workspace.fileWorkspace.refreshAll();
    workspace.sync.refreshOversizedSkippedFiles();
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
  int maxRounds = 400,
  bool Function()? until,
  bool settle = false,
}) async {
  for (var i = 0; i < maxRounds; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    if (until != null && until()) {
      break;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _waitForRulesSave(
  WidgetTester tester,
  _RulesUiFixture fixture,
  int expectedRevision,
) async {
  await _drainIo(
    tester,
    until: () =>
        fixture.workspace.fileWorkspace.vaultRulesRevision >=
            expectedRevision &&
        !fixture.workspace.fileWorkspace.isSavingVaultRules,
  );
  // Allow post-save UI rebuild & sync oversized refresh to settle.
  await tester.pump(const Duration(milliseconds: 50));
}

Future<void> _scrollAndTap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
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

  void expectNoForbiddenJargon(WidgetTester tester, String label) {
    final texts = tester
        .widgetList<Text>(find.byType(Text))
        .map((w) => w.data ?? w.textSpan?.toPlainText() ?? '')
        .join('\n');
    for (final term in forbiddenJargon) {
      expect(
        texts,
        isNot(contains(term)),
        reason: 'Forbidden UI jargon "$term" appeared on $label',
      );
    }
  }

  group('Issue #96 Configurable Ignore Rules & Workspace Meta Docs UI', () {
    testWidgets(
      'Settings -> Files & Folders: Layer 1 ignore rule CRUD converges tree without touching disk files',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 900);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _RulesUiFixture.create(
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.filesAndFolders,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          await fixture!.writeVaultText('scripts/build.py', 'print("ok")\n');
          await fixture.writeVaultText('notes/keep.md', '# Keep\n\nBody text');
          await fixture.rescanAndRefresh();
        });

        expect(
          fixture!.vault.index.activeByOsRelPath('scripts/build.py'),
          isNotNull,
        );

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('settings_vault_rules_section')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('settings_ignore_rules_empty')),
          findsOneWidget,
        );
        expectNoForbiddenJargon(tester, 'Settings -> Files & Folders');

        // 1. Add Layer 1 path_prefix ignore rule for `scripts`.
        await _scrollAndTap(
          tester,
          find.byKey(const Key('settings_add_ignore_rule_button')),
        );
        expect(
          find.byKey(const Key('ignore_rule_editor_dialog')),
          findsOneWidget,
        );
        await tester.enterText(
          find.byKey(const Key('ignore_rule_pattern_input')),
          'scripts',
        );
        await tester.enterText(
          find.byKey(const Key('ignore_rule_note_input')),
          '脚本工具目录',
        );
        await tester.tap(find.byKey(const Key('ignore_rule_save_button')));
        await _waitForRulesSave(tester, fixture, 1);

        // Disk file MUST remain intact (`INV-01`), `.blink-rules.json` written with LF,
        // and index/explorer pruned incrementally!
        expect(
          fixture.vault.layout.fileOf('scripts/build.py').existsSync(),
          isTrue,
        );
        expect(
          fixture.vault.index.activeByOsRelPath('scripts/build.py'),
          isNull,
        );
        expect(
          fixture.vault.index.activeByOsRelPath('notes/keep.md'),
          isNotNull,
        );
        final rawRules = fixture.vault.layout.rulesFile.readAsStringSync();
        expect(rawRules.contains('\r\n'), isFalse);
        final decoded = jsonDecode(rawRules) as Map<String, Object?>;
        expect((decoded['ignore_rules'] as List<Object?>).length, 1);

        final ruleId =
            fixture.workspace.fileWorkspace.vaultRules.ignoreRules.first.id;
        expect(
          find.byKey(Key('settings_ignore_rule_row_$ruleId')),
          findsOneWidget,
        );

        // 2. Toggle ignore rule OFF -> file re-enters index cleanly.
        await _scrollAndTap(
          tester,
          find.byKey(Key('settings_ignore_rule_toggle_$ruleId')),
        );
        await _waitForRulesSave(tester, fixture, 2);
        expect(
          fixture.vault.index.activeByOsRelPath('scripts/build.py'),
          isNotNull,
        );

        // 3. Edit rule pattern & delete rule.
        await _scrollAndTap(
          tester,
          find.byKey(Key('settings_ignore_rule_edit_$ruleId')),
        );
        expect(
          find.byKey(const Key('ignore_rule_editor_dialog')),
          findsOneWidget,
        );
        await tester.enterText(
          find.byKey(const Key('ignore_rule_note_input')),
          '更新备注',
        );
        await tester.tap(find.byKey(const Key('ignore_rule_save_button')));
        await _waitForRulesSave(tester, fixture, 3);
        expect(
          fixture.workspace.fileWorkspace.vaultRules.ignoreRules.first.note,
          '更新备注',
        );

        await _scrollAndTap(
          tester,
          find.byKey(Key('settings_ignore_rule_delete_$ruleId')),
        );
        await _waitForRulesSave(tester, fixture, 4);
        expect(
          find.byKey(const Key('settings_ignore_rules_empty')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'Settings sync single-file size threshold updates .blink-rules.json and honestly reports oversized files in Sync UI',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 900);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _RulesUiFixture.create(
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.filesAndFolders,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          await fixture!.writeVaultBytes(
            'assets/large_sample.bin',
            List<int>.filled(4096, 0x41),
          );
          await fixture.writeVaultText('notes/small.md', '# Small note');
          await fixture.rescanAndRefresh();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // 1. Tap 50 MB preset chip.
        await _scrollAndTap(
          tester,
          find.byKey(const Key('settings_sync_limit_preset_50')),
        );
        await _waitForRulesSave(tester, fixture, 1);
        expect(fixture.vault.rules.syncMaxFileSizeBytes, 50 * 1024 * 1024);

        // 2. Apply a tiny custom MB cap (0.002 MB = 2097 B) so `assets/large_sample.bin` (4096 B)
        //    becomes honestly reported as oversized without deleting the local file (`INV-11`).
        final customInput = find.byKey(
          const Key('settings_sync_limit_mb_input'),
        );
        await tester.ensureVisible(customInput);
        await tester.pumpAndSettle();
        await tester.enterText(customInput, '0.002');
        await _scrollAndTap(
          tester,
          find.byKey(const Key('settings_sync_limit_apply_button')),
        );
        await _waitForRulesSave(tester, fixture, 2);
        await _drainIo(
          tester,
          until: () => fixture.workspace.sync.oversizedSkippedCount == 1,
        );

        expect(
          fixture.vault.layout.fileOf('assets/large_sample.bin').existsSync(),
          isTrue,
        );
        expect(
          find.byKey(const Key('settings_sync_limit_oversized_hint')),
          findsOneWidget,
        );
        expect(
          fixture.workspace.sync.oversizedSkippedFiles.map((f) => f.relPath),
          contains('assets/large_sample.bin'),
        );

        // 3. Navigate to Sync settings -> verify honest oversized skipped files card
        //    and its one-click jump back to `文件与文件夹`.
        fixture.workspace.selectSettingsCategory(SettingsCategory.sync);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('sync_oversized_files_notice')),
          findsOneWidget,
        );
        expect(find.textContaining('assets/large_sample.bin'), findsOneWidget);
        expect(find.textContaining('仅本地保留'), findsOneWidget);
        expect(
          BlinkSyncStatusCapsule.shortStatusLabel(fixture.workspace.sync),
          isNotEmpty,
        );

        await _scrollAndTap(
          tester,
          find.byKey(const Key('sync_oversized_adjust_limit_button')),
        );
        expect(
          fixture.workspace.selectedSettingsCategory,
          SettingsCategory.filesAndFolders,
        );
      },
    );

    testWidgets(
      'Layer 2 workspace meta docs: excluded from Notes & Tasks, quick-opened from File Mode sidebar bottom and Settings',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 860);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _RulesUiFixture.create(
            initialDestination: BlinkNavDestination.explorer,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          await fixture!.writeVaultText(
            'AGENTS.md',
            '# Workspace Rules\n\n- [ ] Agent internal checklist\n',
          );
          await fixture.writeVaultText(
            'notes/project.md',
            '# Project Note\n\n- [ ] Real user task\n',
          );
          await fixture.rescanAndRefresh();
        });

        // Core boundary check: AGENTS.md stays on disk, hidden from Notes mode & Tasks.
        final notesList = fixture!.vault.repository.listNotes();
        expect(notesList.map((f) => f.relPath), contains('notes/project.md'));
        expect(notesList.map((f) => f.relPath), isNot(contains('AGENTS.md')));
        final tasks = fixture.vault.repository.listTasks();
        expect(tasks.map((t) => t.title), contains('Real user task'));
        expect(
          tasks.map((t) => t.title),
          isNot(contains('Agent internal checklist')),
        );

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // Sidebar bottom quick entry shows count `1`.
        expect(
          find.byKey(const Key('explorer_meta_docs_entry')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('explorer_meta_docs_count')))
              .data,
          '1',
        );

        // Open dialog and click AGENTS.md -> opens directly in desktop editor tab.
        await tester.tap(find.byKey(const Key('explorer_meta_docs_entry')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('workspace_meta_docs_dialog')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('meta_doc_item_AGENTS.md')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('meta_doc_item_AGENTS.md')));
        await _drainIo(
          tester,
          until: () =>
              fixture.workspace.fileWorkspace.activeTab?.relPath == 'AGENTS.md',
        );
        expect(fixture.workspace.fileWorkspace.activeTab?.relPath, 'AGENTS.md');
        expect(fixture.workspace.destination, BlinkNavDestination.explorer);

        // Settings quick-open chip also surfaces AGENTS.md.
        fixture.workspace.selectSettingsCategory(
          SettingsCategory.filesAndFolders,
        );
        fixture.workspace.setDestination(BlinkNavDestination.settings);
        await tester.pumpAndSettle();

        final chipFinder = find.byKey(
          const Key('settings_open_meta_doc_AGENTS.md'),
        );
        await tester.ensureVisible(chipFinder);
        await tester.pumpAndSettle();
        expect(chipFinder, findsOneWidget);
      },
    );

    testWidgets(
      'Layer 2 directory scope CRUD, non-blocking read-only banner, Search include-excluded toggle, and #private isolation',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 900);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _RulesUiFixture.create(
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.filesAndFolders,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          await fixture!.writeVaultText(
            'AGENTS.md',
            '# Workspace Rules\n\nSHARED_SCOPE_PROBE_96\n',
          );
          await fixture.writeVaultText(
            'Generated/report.md',
            '# Auto Report\n\n- [ ] Generated script task\n\nSHARED_SCOPE_PROBE_96\n',
          );
          await fixture.writeVaultText(
            'notes/secret.md',
            '# Private Secret\n\n#private\n\nSHARED_SCOPE_PROBE_96\n',
          );
          await fixture.writeVaultText(
            'notes/normal.md',
            '# Normal Note\n\n- [ ] Active user task\n',
          );
          await fixture.rescanAndRefresh();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // 1. Add directory scope for `Generated` with read-only hint enabled.
        await _scrollAndTap(
          tester,
          find.byKey(const Key('settings_add_dir_scope_button')),
        );
        expect(
          find.byKey(const Key('dir_scope_editor_dialog')),
          findsOneWidget,
        );
        await tester.enterText(
          find.byKey(const Key('dir_scope_folder_input')),
          'Generated',
        );
        await _scrollAndTap(
          tester,
          find.byKey(const Key('dir_scope_readonly_notice_switch')),
        );
        await tester.enterText(
          find.byKey(const Key('dir_scope_readonly_hint_input')),
          '此文件由脚本自动生成，建议修改源脚本（仍可直接编辑）',
        );
        await tester.tap(find.byKey(const Key('dir_scope_save_button')));
        await _waitForRulesSave(tester, fixture, 1);

        // Generated task is excluded from Tasks while normal task remains.
        final tasks = fixture.vault.repository.listTasks();
        expect(tasks.map((t) => t.title), contains('Active user task'));
        expect(
          tasks.map((t) => t.title),
          isNot(contains('Generated script task')),
        );

        // 2. Open `Generated/report.md` in desktop workbench -> non-blocking read-only banner shown.
        final reportRecord = fixture.vault.index.activeByOsRelPath(
          'Generated/report.md',
        )!;
        fixture.workspace.fileWorkspace.openFile(
          reportRecord.fileId,
          activate: true,
          revealInTree: true,
        );
        fixture.workspace.setDestination(BlinkNavDestination.explorer);
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('read_only_scope_banner'))
              .evaluate()
              .isNotEmpty,
        );

        expect(find.byKey(const Key('read_only_scope_banner')), findsOneWidget);
        expect(
          tester
              .widget<Text>(
                find.byKey(const Key('read_only_scope_banner_text')),
              )
              .data,
          '此文件由脚本自动生成，建议修改源脚本（仍可直接编辑）',
        );

        // Editing MUST remain unblocked (banner is advisory only).
        await tester.runAsync(() async {
          await fixture.vault.repository.updateMarkdownFile(
            fileId: reportRecord.fileId,
            bodyMd: '# Auto Report\n\nManual override ok\n\nSHARED_SCOPE_PROBE_96\n',
          );
        });
        expect(
          fixture.vault.layout.fileOf('Generated/report.md').readAsStringSync(),
          contains('Manual override ok'),
        );

        // Dismiss banner for current session.
        await tester.tap(
          find.byKey(const Key('read_only_scope_banner_dismiss')),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byKey(const Key('read_only_scope_banner')), findsNothing);

        // 3. Open Search modal: default search excludes AGENTS.md & Generated/report.md;
        //    one-click toggle includes both while STILL isolating `#private` (`INV-03`).
        final searchController = BlinkSearchController(
          vaultProvider: () => null,
          fileVaultProvider: () => fixture.vault,
          debounce: Duration.zero,
        );
        addTearDown(searchController.dispose);
        searchController.setScope(PrivacyScope.normalOnly);

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkSearchModal(
                controller: searchController,
                workspace: fixture.workspace,
                onClose: () {},
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        await tester.enterText(
          find.byKey(const Key('search_modal_input')),
          'SHARED_SCOPE_PROBE_96',
        );
        await _drainIo(tester, until: () => !searchController.isSearching);

        // Default search excludes meta docs & excluded directory scopes and offers CTA.
        expect(searchController.fileHits, isEmpty);
        expect(
          find.byKey(const Key('search_include_excluded_toggle')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('search_empty_include_excluded_button')),
          findsOneWidget,
        );

        // One-click include excluded scopes -> finds AGENTS.md & Generated/report.md,
        // NEVER leaks `notes/secret.md` (#private) while `scope == normalOnly`!
        await tester.tap(
          find.byKey(const Key('search_include_excluded_toggle')),
        );
        await _drainIo(
          tester,
          until: () => searchController.fileHits.length == 2,
        );

        final hitPaths = searchController.fileHits
            .map((h) => h.relPath)
            .toList(growable: false);
        expect(hitPaths, contains('AGENTS.md'));
        expect(hitPaths, contains('Generated/report.md'));
        expect(hitPaths, isNot(contains('notes/secret.md')));
        expect(find.text('元文档'), findsOneWidget);
        expect(find.text('排除目录'), findsOneWidget);

        // Toggling off hides them again cleanly.
        await tester.tap(
          find.byKey(const Key('search_include_excluded_toggle')),
        );
        await _drainIo(tester, until: () => searchController.fileHits.isEmpty);
        expect(searchController.fileHits, isEmpty);
      },
    );

    testWidgets(
      'BlinkReadOnlyScopeBanner renders compact default warning safely in dark mode',
      (WidgetTester tester) async {
        final scope = VaultFileScope(
          isIgnored: false,
          isWorkspaceMetaDoc: false,
          excludeFromNotes: false,
          excludeFromTasks: true,
          excludeFromDefaultSearch: true,
          excludeFromWikiShortName: true,
          showReadOnlyNotice: true,
          readOnlyRuleFolderPath: 'Archive/2025',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.dark(),
            home: Scaffold(
              body: BlinkReadOnlyScopeBanner(
                fileId: 'file-dark-1',
                scope: scope,
                compact: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('read_only_scope_banner')), findsOneWidget);
        expect(find.textContaining('Archive/2025'), findsOneWidget);
      },
    );

    testWidgets(
      'P2 #4: .blink-rules.json stays hidden with showHiddenFiles=true and openFileByPath blocks rules/ignored files without polluting index or FTS',
      (WidgetTester tester) async {
        final fixture = await tester.runAsync(_RulesUiFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          await fixture!.writeVaultText(
            'scripts/build.py',
            'IGNORED_BUILD_PROBE_96\n',
          );
          await fixture.writeVaultText('.hidden_note.md', '# Hidden Note\n');
          await fixture.writeVaultText('notes/visible.md', '# Visible\n');
          await fixture.vault.saveRules(
            fixture.vault.rules.copyWith(
              ignoreRules: <VaultIgnoreRule>[
                VaultIgnoreRule.create(
                  id: 'ign-scripts',
                  kind: VaultIgnoreRuleKind.pathPrefix,
                  pattern: 'scripts',
                ),
              ],
            ),
          );
          fixture.lifecycle.updateFileFolderSettings(showHiddenFiles: true);
          await fixture.rescanAndRefresh();
        });

        expect(fixture!.vault.layout.rulesFile.existsSync(), isTrue);

        // Desktop explorer root children must include `.hidden_note.md` when
        // showHiddenFiles=true, while NEVER exposing `.blink-rules.json` or `scripts`.
        final desktopRootNames = fixture
            .workspace
            .fileWorkspace
            .explorer
            .visibleNodes
            .map((n) => n.osRelPath)
            .toList(growable: false);
        expect(desktopRootNames, contains('.hidden_note.md'));
        expect(
          desktopRootNames,
          isNot(contains(FileVaultLayout.rulesFileName)),
        );
        expect(desktopRootNames, isNot(contains('scripts')));

        // Mobile files controller root items must likewise hide `.blink-rules.json` and `scripts`.
        final mobileFiles = MobileFilesController(workspace: fixture.workspace);
        addTearDown(mobileFiles.dispose);
        final mobileRootPaths = mobileFiles.entries
            .map((i) => i.osRelPath)
            .toList(growable: false);
        expect(mobileRootPaths, contains('.hidden_note.md'));
        expect(mobileRootPaths, isNot(contains(FileVaultLayout.rulesFileName)));
        expect(mobileRootPaths, isNot(contains('scripts')));

        // openFileByPath must refuse `.blink-rules.json` and ignored paths BEFORE touching index/FTS!
        final rulesTab = await tester.runAsync(
          () => fixture.workspace.fileWorkspace.openFileByPath(
            FileVaultLayout.rulesFileName,
          ),
        );
        expect(rulesTab, isNull);

        final ignoredTab = await tester.runAsync(
          () => fixture.workspace.fileWorkspace.openFileByPath(
            'scripts/build.py',
          ),
        );
        expect(ignoredTab, isNull);
        expect(
          fixture.vault.index.activeByOsRelPath('scripts/build.py'),
          isNull,
        );
        final searchHits = await tester.runAsync(
          () => fixture.vault.search.search(
            'IGNORED_BUILD_PROBE_96',
            scope: PrivacyScope.localWithPrivate,
            includeExcluded: true,
          ),
        );
        expect(searchHits, isEmpty);
      },
    );

    testWidgets(
      'P2 #5: Mobile (<600px) Sync "调整上限" switches detail route and meta-doc chip opens BlinkMobileFullscreenOpenerPage',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(360, 780);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_RulesUiFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          await fixture!.writeVaultText('AGENTS.md', '# Agent Rules\n');
          await fixture.writeVaultBytes(
            'assets/huge.bin',
            List<int>.filled(4096, 0x42),
          );
          await fixture.vault.saveRules(
            fixture.vault.rules.copyWith(syncMaxFileSizeBytes: 1024),
          );
          await fixture.rescanAndRefresh();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkSettingsPage(
                workspace: fixture!.workspace,
                isMobile: true,
                isMobilePlatform: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Drill into Sync mobile detail page and tap "调整上限".
        await _scrollAndTap(
          tester,
          find.byKey(const Key('mobile_settings_sync')),
        );
        expect(
          find.byKey(const Key('sync_oversized_files_notice')),
          findsOneWidget,
        );

        await _scrollAndTap(
          tester,
          find.byKey(const Key('sync_oversized_adjust_limit_button')),
        );
        // Route must have switched cleanly to Files & Folders detail view!
        expect(
          find.byKey(const Key('settings_vault_rules_section')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('sync_settings_section')), findsNothing);

        // 2. Tap AGENTS.md quick-open chip -> pushes BlinkMobileFullscreenOpenerPage.
        final chipFinder = find.byKey(
          const Key('settings_open_meta_doc_AGENTS.md'),
        );
        await tester.ensureVisible(chipFinder);
        await tester.pumpAndSettle();
        await tester.tap(chipFinder);
        await _drainIo(
          tester,
          until: () => find
              .byType(BlinkMobileFullscreenOpenerPage)
              .evaluate()
              .isNotEmpty,
        );
        expect(find.byType(BlinkMobileFullscreenOpenerPage), findsOneWidget);
      },
    );

    testWidgets(
      'P2 #6: Corrupt .blink-rules.json requires explicit confirmation before overwriting (INV-07)',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 900);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _RulesUiFixture.create(
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.filesAndFolders,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        const corruptContent = '{ invalid json rules file';
        await tester.runAsync(() async {
          fixture!.vault.layout.rulesFile.writeAsStringSync(corruptContent);
          await fixture.vault.reloadRulesFromDisk();
          await fixture.workspace.fileWorkspace.refreshAll();
        });
        expect(fixture!.vault.rulesLoadError, isNotNull);

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('vault_rules_load_error_banner')),
          findsOneWidget,
        );

        // Tapping a preset chip MUST prompt before overwriting corrupt file.
        await _scrollAndTap(
          tester,
          find.byKey(const Key('settings_sync_limit_preset_50')),
        );
        expect(
          find.byKey(const Key('vault_rules_overwrite_confirm_dialog')),
          findsOneWidget,
        );

        // Cancelling keeps the corrupt disk file 100% untouched!
        await tester.tap(
          find.byKey(const Key('vault_rules_overwrite_cancel_button')),
        );
        await tester.pumpAndSettle();
        expect(
          fixture.vault.layout.rulesFile.readAsStringSync(),
          corruptContent,
        );
        expect(fixture.vault.rulesLoadError, isNotNull);

        // Confirming overwrites atomically with valid 50 MiB config and clears load error.
        await _scrollAndTap(
          tester,
          find.byKey(const Key('settings_sync_limit_preset_50')),
        );
        expect(
          find.byKey(const Key('vault_rules_overwrite_confirm_dialog')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('vault_rules_overwrite_confirm_button')),
        );
        await _waitForRulesSave(tester, fixture, 1);

        expect(fixture.vault.rulesLoadError, isNull);
        expect(fixture.vault.rules.syncMaxFileSizeBytes, 50 * 1024 * 1024);
        final decoded = jsonDecode(
          fixture.vault.layout.rulesFile.readAsStringSync(),
        ) as Map<String, Object?>;
        expect(
          (decoded['sync'] as Map<String, Object?>)['max_file_size_bytes'],
          50 * 1024 * 1024,
        );
      },
    );

    testWidgets(
      'Narrow viewports (760x560 desktop & 360x780 mobile) render rules section and all 3 editor dialogs with zero overflow',
      (WidgetTester tester) async {
        final fixture = await tester.runAsync(
          () => _RulesUiFixture.create(
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.filesAndFolders,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        for (final size in const <Size>[Size(760, 560), Size(360, 780)]) {
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = size;

          await tester.pumpWidget(
            MaterialApp(
              theme: BlinkTheme.day(),
              home: Scaffold(
                body: BlinkSettingsPage(
                  workspace: fixture!.workspace,
                  isMobile: false,
                  isMobilePlatform: size.width < 600,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          for (final entry in const <(String, String)>[
            ('settings_add_ignore_rule_button', 'ignore_rule_editor_dialog'),
            (
              'settings_add_meta_doc_rule_button',
              'meta_doc_rule_editor_dialog',
            ),
            ('settings_add_dir_scope_button', 'dir_scope_editor_dialog'),
          ]) {
            await _scrollAndTap(tester, find.byKey(Key(entry.$1)));
            expect(find.byKey(Key(entry.$2)), findsOneWidget);
            expect(tester.takeException(), isNull);
            await tester.tap(find.text('取消'));
            await tester.pumpAndSettle();
          }
        }
        tester.view.reset();
      },
    );
  });
}
