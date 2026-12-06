import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/sync_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/platform/secret_store.dart';
import 'package:blink_client/ui/settings_page.dart';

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
  }) async => false;

  @override
  Future<void> recreate() async {}
}

class _FakeFilePicker implements BlinkFilePicker {
  String? nextDirectory;

  @override
  Future<String?> pickDirectory({String? title}) async => nextDirectory;

  @override
  Future<String?> pickFileToOpen({String? title}) async => null;

  @override
  Future<String?> pickFileToSave({
    String? title,
    String? suggestedFileName,
  }) async => null;
}

class _MultiVaultUiFixture {
  _MultiVaultUiFixture({
    required this.tempRoot,
    required this.paths,
    required this.lifecycle,
    required this.picker,
    required this.workspace,
  });

  final Directory tempRoot;
  final BlinkPaths paths;
  final DesktopLifecycleController lifecycle;
  final _FakeFilePicker picker;
  final BlinkWorkspaceController workspace;

  static Future<_MultiVaultUiFixture> create({
    BlinkNavDestination? initialDestination,
    SettingsCategory initialSettingsCategory = SettingsCategory.general,
    bool isMobilePlatform = false,
    bool lockWithEnvOverride = false,
    bool createLegacyFormat1 = false,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_mv_ui_');
    final dataRoot = Directory('${tempRoot.path}${Platform.pathSeparator}data')
      ..createSync(recursive: true);
    final lockedVaultDir = lockWithEnvOverride
        ? (Directory('${tempRoot.path}${Platform.pathSeparator}locked_vault')
            ..createSync(recursive: true))
        : null;
    final paths = BlinkPaths(
      dataRoot: dataRoot,
      vaultDirOverride: lockedVaultDir,
    );
    paths.defaultVaultDir.createSync(recursive: true);

    if (createLegacyFormat1) {
      final legacy = await VaultManager.open(
        VaultConfig(
          vaultDir: paths.defaultVaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          enableMirrorExporter: false,
        ),
      );
      await legacy.raw.createEntry(bodyMd: '旧版库小记内容');
      await legacy.checkpointAndClose();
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

    final picker = _FakeFilePicker();
    final syncController = BlinkSyncController(
      paths: paths,
      expectedChannel: BlinkChannel.blinkDev,
      secretStore: InMemoryBlinkSecretStore(),
      lanDiscovery: LanDiscovery(enabled: false),
      isQuiet: true,
      isMobilePlatform: isMobilePlatform,
      enableSseWakeup: false,
    );
    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: picker,
      shellLauncher: RecordingOsShellLauncher(),
      syncController: syncController,
      initialDestination: initialDestination,
      initialSettingsCategory: initialSettingsCategory,
      enableMirrorExporter: false,
      isMobilePlatformOverride: isMobilePlatform,
    );
    await workspace.initialize();

    return _MultiVaultUiFixture(
      tempRoot: tempRoot,
      paths: paths,
      lifecycle: lifecycle,
      picker: picker,
      workspace: workspace,
    );
  }

  Directory createSiblingFormat2VaultSync(
    String folderName, {
    Map<String, String> files = const <String, String>{},
  }) {
    final dir = Directory(
      '${tempRoot.path}${Platform.pathSeparator}$folderName',
    )..createSync(recursive: true);
    for (final entry in files.entries) {
      final target = File(
        '${dir.path}${Platform.pathSeparator}${entry.key.replaceAll('/', Platform.pathSeparator)}',
      );
      target.parent.createSync(recursive: true);
      target.writeAsStringSync(entry.value);
    }
    return dir;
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

const List<String> _forbiddenUiJargon = <String>[
  '采集流',
  'BFM',
  '内生柔性待办',
  '单文件夹便携库',
  '开放镜像',
  'VACUUM INTO',
  'FTS5',
];

void _expectNoForbiddenJargon(WidgetTester tester, String label) {
  final allText = tester
      .widgetList<Text>(find.byType(Text))
      .map((w) => w.data ?? w.textSpan?.toPlainText() ?? '')
      .join('\n');
  for (final term in _forbiddenUiJargon) {
    expect(
      allText,
      isNot(contains(term)),
      reason: 'Forbidden jargon "$term" leaked on $label',
    );
  }
}

void main() {
  group('Multi-Vault Switcher, Shortcut & Settings Management UI (#95)', () {
    testWidgets(
      'desktop Explorer sidebar switcher lists vaults, switches cleanly with tree isolation, and navigates to Settings -> Storage',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_MultiVaultUiFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late RegisteredVaultEntry defaultEntry;
        late RegisteredVaultEntry workEntry;
        await tester.runAsync(() async {
          final fvA = fixture!.workspace.fileVault!;
          await fvA.writer.writeString('日常笔记.md', '# 日常笔记\n\n生活记录');
          await fvA.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();

          defaultEntry = fixture.workspace.registeredVaults.first;
          await fixture.workspace.renameRegisteredVault(
            defaultEntry.id,
            '个人日常',
          );

          final workDir = fixture.createSiblingFormat2VaultSync(
            'work_vault',
            files: const <String, String>{'工作方案.md': '# 工作方案\n\n季度计划'},
          );
          workEntry = (await fixture.workspace.registerExistingVault(
            path: workDir.path,
            displayName: '工作库',
            switchImmediately: false,
          ))!;
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('explorer_vault_switcher')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('explorer_root_folder_name')),
          findsOneWidget,
        );
        expect(find.text('个人日常'), findsOneWidget);
        expect(find.byKey(const Key('file_tree_row_日常笔记.md')), findsOneWidget);
        expect(find.byKey(const Key('file_tree_row_工作方案.md')), findsNothing);
        _expectNoForbiddenJargon(tester, 'explorer_initial');

        // Open header dropdown switcher -> lists both vaults + actions.
        await tester.tap(find.byKey(const Key('explorer_vault_switcher')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(Key('explorer_vault_menu_item_${defaultEntry.id}')),
          findsOneWidget,
        );
        expect(
          find.byKey(Key('explorer_vault_menu_item_${workEntry.id}')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('explorer_vault_menu_create')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('explorer_vault_menu_manage')),
          findsOneWidget,
        );

        // Select 工作库 -> switches active vault cleanly & isolates tree.
        final epochBeforeSwitch = fixture.workspace.vaultSwitchEpoch;
        await tester.tap(
          find.byKey(Key('explorer_vault_menu_item_${workEntry.id}')),
        );
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.vaultSwitchEpoch > epochBeforeSwitch &&
              find
                  .byKey(const Key('file_tree_row_工作方案.md'))
                  .evaluate()
                  .isNotEmpty,
        );

        expect(tester.takeException(), isNull);
        expect(fixture.workspace.activeVaultDisplayName, '工作库');
        expect(
          find.descendant(
            of: find.byKey(const Key('explorer_vault_switcher')),
            matching: find.text('工作库'),
          ),
          findsOneWidget,
        );
        expect(find.byKey(const Key('file_tree_row_工作方案.md')), findsOneWidget);
        expect(find.byKey(const Key('file_tree_row_日常笔记.md')), findsNothing);

        // Open dropdown again -> click 管理数据文件夹… -> lands directly on Settings -> 存储与备份.
        await tester.tap(find.byKey(const Key('explorer_vault_switcher')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('explorer_vault_menu_manage')));
        await tester.pumpAndSettle();

        expect(fixture.workspace.destination, BlinkNavDestination.settings);
        expect(
          fixture.workspace.selectedSettingsCategory,
          SettingsCategory.storage,
        );
        expect(find.byKey(const Key('vault_settings_section')), findsOneWidget);
        expect(find.byKey(const Key('desktop_vault_list')), findsOneWidget);
        _expectNoForbiddenJargon(tester, 'settings_storage_from_dropdown');

        // Narrow standard desktop width (960x640) also renders with zero overflow.
        fixture.workspace.setDestination(BlinkNavDestination.explorer);
        tester.view.physicalSize = const Size(960, 640);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Ctrl+Shift+O opens quick switcher from collapsed sidebar / any destination, switches vault cleanly, and clears search results',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_MultiVaultUiFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late RegisteredVaultEntry secondEntry;
        late RegisteredVaultEntry missingEntry;
        await tester.runAsync(() async {
          final fvA = fixture!.workspace.fileVault!;
          await fvA.writer.writeString('探索日记.md', '# 探索日记\n\n星辰大海关键词');
          await fvA.scanAndDerive();
          await fvA.rebuildDerivedIndex();
          await fixture.workspace.fileWorkspace.refreshAll();

          final dirB = fixture.createSiblingFormat2VaultSync(
            'study_vault',
            files: const <String, String>{'读书笔记.md': '# 读书笔记\n\n深度阅读'},
          );
          secondEntry = (await fixture.workspace.registerExistingVault(
            path: dirB.path,
            displayName: '学习读书库',
            switchImmediately: false,
          ))!;

          final missingDir = fixture.createSiblingFormat2VaultSync(
            'gone_vault',
          );
          missingEntry = (await fixture.workspace.registerExistingVault(
            path: missingDir.path,
            displayName: '离线磁盘库',
            switchImmediately: false,
          ))!;
          missingDir.deleteSync(recursive: true);
          await fixture.workspace.globalTasks.refresh(force: true);
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // Populate search modal with Vault A results, then close it.
        await tester.tap(find.byKey(const Key('open_search_button')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('search_modal_input')),
          '星辰大海',
        );
        await drainRealIo(
          tester,
          until: () => find.textContaining('探索日记').evaluate().isNotEmpty,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        // Navigate away to Memos AND collapse sidebar to prove global shortcut works anywhere.
        fixture.workspace.setDestination(BlinkNavDestination.memos);
        fixture.workspace.setSidebarCollapsed(true);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('resource_sidebar_pane')), findsNothing);

        // Trigger Ctrl+Shift+O -> opens quick vault switcher modal.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyO);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('vault_switcher_dialog')), findsOneWidget);
        expect(
          find.byKey(Key('vault_switcher_item_${secondEntry.id}')),
          findsOneWidget,
        );
        expect(
          find.byKey(
            Key('vault_switcher_unavailable_badge_${missingEntry.id}'),
          ),
          findsOneWidget,
        );
        // P2-1: unavailable vault must display anti-jargon Chinese copy, never raw English / internal DB paths.
        expect(find.textContaining('路径不存在或磁盘未挂载'), findsWidgets);
        expect(find.textContaining('Vault folder is missing'), findsNothing);
        expect(find.textContaining('.blink/db/blink.db'), findsNothing);
        expect(find.textContaining('SqliteException'), findsNothing);
        _expectNoForbiddenJargon(tester, 'vault_switcher_dialog');

        // Clicking unavailable vault shows inline error and keeps dialog open + original vault intact.
        await tester.tap(
          find.byKey(Key('vault_switcher_item_${missingEntry.id}')),
        );
        await drainRealIo(
          tester,
          until: () => find
              .byKey(const Key('vault_switcher_inline_error'))
              .evaluate()
              .isNotEmpty,
        );
        expect(
          find.byKey(const Key('vault_switcher_inline_error')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('vault_switcher_dialog')), findsOneWidget);

        // Clicking healthy second vault switches cleanly and closes dialog.
        await tester.tap(
          find.byKey(Key('vault_switcher_item_${secondEntry.id}')),
        );
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.activeRegisteredVault?.id == secondEntry.id &&
              find.byKey(const Key('vault_switcher_dialog')).evaluate().isEmpty,
        );

        expect(find.byKey(const Key('vault_switcher_dialog')), findsNothing);
        expect(fixture.workspace.activeVaultDisplayName, '学习读书库');

        // Re-open search modal: previous Vault A query/results MUST be cleared!
        await tester.tap(find.byKey(const Key('open_search_button')));
        await tester.pumpAndSettle();
        final searchField = tester.widget<TextField>(
          find.byKey(const Key('search_modal_input')),
        );
        expect(searchField.controller?.text ?? '', isEmpty);
        expect(find.textContaining('探索日记'), findsNothing);

        // Close search modal and verify Settings -> Storage card for unavailable vault also uses Chinese copy.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        fixture.workspace.openSettingsCategory(SettingsCategory.storage);
        await tester.pumpAndSettle();
        final missingCard = find.byKey(
          Key('desktop_vault_card_${missingEntry.id}'),
        );
        expect(missingCard, findsOneWidget);
        expect(
          find.descendant(
            of: missingCard,
            matching: find.textContaining('路径不存在或磁盘未挂载'),
          ),
          findsOneWidget,
        );
        expect(find.textContaining('Vault folder is missing'), findsNothing);
        expect(find.textContaining('.blink/db/blink.db'), findsNothing);
        expect(find.textContaining('SqliteException'), findsNothing);
      },
    );

    testWidgets(
      'desktop Settings -> Storage supports add existing, create new, rename, set default, non-destructive remove, last-vault guard, and BLINK_VAULT_DIR lock',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 900);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _MultiVaultUiFixture.create(
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.storage,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        final existingDir = fixture!.createSiblingFormat2VaultSync(
          'existing_folder',
          files: const <String, String>{'档案.md': '# 档案\n\n保留磁盘内容'},
        );
        final createdDirPath =
            '${fixture.tempRoot.path}${Platform.pathSeparator}brand_new_vault';

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('desktop_vault_list')), findsOneWidget);
        expect(fixture.workspace.registeredVaults, hasLength(1));

        // Single remaining vault MUST have remove button disabled.
        final initialEntry = fixture.workspace.registeredVaults.first;
        final initialRemoveBtn = tester.widget<TextButton>(
          find.byKey(Key('vault_action_remove_${initialEntry.id}')),
        );
        expect(initialRemoveBtn.onPressed, isNull);

        // 1. Add existing folder via picker.
        fixture.picker.nextDirectory = existingDir.path;
        await tester.ensureVisible(
          find.byKey(const Key('vault_add_existing_button')),
        );
        await tester.tap(find.byKey(const Key('vault_add_existing_button')));
        await drainRealIo(
          tester,
          until: () => fixture.workspace.registeredVaults.length == 2,
        );
        final addedEntry = fixture.workspace.registeredVaults.last;
        expect(
          find.byKey(Key('desktop_vault_card_${addedEntry.id}')),
          findsOneWidget,
        );

        // 2. Create brand-new vault via dialog.
        await tester.ensureVisible(
          find.byKey(const Key('vault_create_new_button')),
        );
        await tester.tap(find.byKey(const Key('vault_create_new_button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('create_vault_dialog')), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('create_vault_name_input')),
          '研发专题',
        );
        await tester.enterText(
          find.byKey(const Key('create_vault_path_input')),
          createdDirPath,
        );
        final epochBeforeCreate = fixture.workspace.vaultSwitchEpoch;
        await tester.tap(find.byKey(const Key('create_vault_confirm_button')));
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.registeredVaults.length == 3 &&
              fixture.workspace.vaultSwitchEpoch > epochBeforeCreate &&
              find.byKey(const Key('create_vault_dialog')).evaluate().isEmpty,
        );
        final createdEntry = fixture.workspace.registeredVaults.last;
        expect(Directory(createdDirPath).existsSync(), isTrue);

        // 3. Rename display name (does NOT rename disk folder).
        final renameFinder = find.byKey(
          Key('vault_action_rename_${createdEntry.id}'),
        );
        await tester.ensureVisible(renameFinder);
        await tester.tap(renameFinder);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('rename_vault_dialog')), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('rename_vault_name_input')),
          '架构与设计',
        );
        await tester.tap(find.byKey(const Key('rename_vault_confirm_button')));
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.activeVaultDisplayName == '架构与设计' &&
              find.byKey(const Key('rename_vault_dialog')).evaluate().isEmpty,
        );
        expect(Directory(createdDirPath).existsSync(), isTrue);

        // 4. Set default vault.
        final setDefaultFinder = find.byKey(
          Key('vault_action_set_default_${addedEntry.id}'),
        );
        await tester.ensureVisible(setDefaultFinder);
        await tester.tap(setDefaultFinder);
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.defaultRegisteredVault?.id == addedEntry.id,
        );
        expect(
          find.byKey(Key('vault_badge_default_${addedEntry.id}')),
          findsOneWidget,
        );

        // 5. Remove addedEntry from list -> confirms non-destructive dialog, disk files untouched!
        final removeAddedFinder = find.byKey(
          Key('vault_action_remove_${addedEntry.id}'),
        );
        await tester.ensureVisible(removeAddedFinder);
        await tester.tap(removeAddedFinder);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('remove_vault_confirm_dialog')),
          findsOneWidget,
        );
        expect(find.textContaining('不删除磁盘上的任何文件'), findsWidgets);

        await tester.tap(find.byKey(const Key('remove_vault_confirm_button')));
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.registeredVaults.length == 2 &&
              find
                  .byKey(const Key('remove_vault_confirm_dialog'))
                  .evaluate()
                  .isEmpty,
        );
        expect(existingDir.existsSync(), isTrue);
        expect(
          File('${existingDir.path}${Platform.pathSeparator}档案.md')
              .existsSync(),
          isTrue,
        );

        // 6. Verify BLINK_VAULT_DIR locked state disables switching & default changes honestly.
        final lockedFixture = await tester.runAsync(
          () => _MultiVaultUiFixture.create(
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.storage,
            lockWithEnvOverride: true,
          ),
        );
        addTearDown(() async => tester.runAsync(lockedFixture!.dispose));

        late RegisteredVaultEntry lockedOther;
        await tester.runAsync(() async {
          final sibling = lockedFixture!.createSiblingFormat2VaultSync(
            'other_locked_sibling',
          );
          lockedOther = (await lockedFixture.workspace.registerExistingVault(
            path: sibling.path,
            displayName: '备用库',
            switchImmediately: false,
          ))!;
        });

        await tester.pumpWidget(
          BlinkApp(
            key: const ValueKey<String>('locked_blink_app'),
            controller: lockedFixture!.lifecycle,
            workspaceController: lockedFixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('vault_switching_locked_notice')),
          findsOneWidget,
        );
        final lockedSwitchBtn = tester.widget<FilledButton>(
          find.byKey(Key('vault_action_switch_${lockedOther.id}')),
        );
        expect(lockedSwitchBtn.onPressed, isNull);
        final lockedDefaultBtn = tester.widget<OutlinedButton>(
          find.byKey(Key('vault_action_set_default_${lockedOther.id}')),
        );
        expect(lockedDefaultBtn.onPressed, isNull);
        final legacySwitchBtn = tester.widget<FilledButton>(
          find.byKey(const Key('vault_switch_button')),
        );
        expect(legacySwitchBtn.onPressed, isNull);

        // Quick switcher dialog also surfaces honest lock notice under BLINK_VAULT_DIR.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyO);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('vault_switcher_locked_notice')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('vault_switcher_close_button')));
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'mobile Files header switcher (>=44dp) creates & switches managed vaults, navigates to Settings -> Storage, and Mobile Settings hides all desktop keys',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _MultiVaultUiFixture.create(
            initialDestination: BlinkNavDestination.explorer,
            isMobilePlatform: true,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          final fv = fixture!.workspace.fileVault!;
          await fv.writer.writeString('主库笔记.md', '# 主库笔记\n\n默认库正文');
          await fv.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
          final defaultEntry = fixture.workspace.registeredVaults.first;
          await fixture.workspace.renameRegisteredVault(
            defaultEntry.id,
            '日常主库',
          );
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('mobile_files_header')), findsOneWidget);
        expect(find.byKey(const Key('mobile_vault_switcher')), findsOneWidget);
        expect(find.text('日常主库'), findsOneWidget);
        expect(
          find.byKey(const Key('mobile_file_item_主库笔记.md')),
          findsOneWidget,
        );

        // Verify >= 44dp touch target on mobile vault switcher.
        final switcherSize = tester.getSize(
          find.byKey(const Key('mobile_vault_switcher')),
        );
        expect(switcherSize.height, greaterThanOrEqualTo(44.0));
        expect(switcherSize.width, greaterThanOrEqualTo(44.0));

        // Tap switcher -> opens bottom sheet -> create managed vault.
        await tester.tap(find.byKey(const Key('mobile_vault_switcher')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_vault_switcher_sheet')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_vault_switcher_create')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_vault_switcher_manage')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('mobile_vault_switcher_create')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('create_vault_dialog')), findsOneWidget);
        // Mobile dialog MUST NOT render desktop path picker controls.
        expect(find.byKey(const Key('create_vault_path_input')), findsNothing);

        await tester.enterText(
          find.byKey(const Key('create_vault_name_input')),
          '旅行手账',
        );
        final epochBeforeMobileCreate = fixture.workspace.vaultSwitchEpoch;
        await tester.tap(find.byKey(const Key('create_vault_confirm_button')));
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.registeredVaults.length == 2 &&
              fixture.workspace.vaultSwitchEpoch > epochBeforeMobileCreate &&
              find.byKey(const Key('create_vault_dialog')).evaluate().isEmpty,
        );

        expect(tester.takeException(), isNull);
        expect(find.text('旅行手账'), findsOneWidget);
        // Vault isolation: primary vault note is gone in new vault.
        expect(find.byKey(const Key('mobile_file_item_主库笔记.md')), findsNothing);

        // Switch back to 日常主库 from bottom sheet.
        final primaryEntry = fixture.workspace.registeredVaults.first;
        await tester.tap(find.byKey(const Key('mobile_vault_switcher')));
        await tester.pumpAndSettle();
        final epochBeforeMobileSwitchBack = fixture.workspace.vaultSwitchEpoch;
        await tester.tap(
          find.byKey(Key('mobile_vault_switcher_item_${primaryEntry.id}')),
        );
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.vaultSwitchEpoch >
                  epochBeforeMobileSwitchBack &&
              find
                  .byKey(const Key('mobile_file_item_主库笔记.md'))
                  .evaluate()
                  .isNotEmpty,
        );
        expect(find.text('日常主库'), findsOneWidget);
        expect(
          find.byKey(const Key('mobile_file_item_主库笔记.md')),
          findsOneWidget,
        );

        // Tap 管理数据文件夹 -> navigates directly to Settings -> 存储与备份.
        await tester.tap(find.byKey(const Key('mobile_vault_switcher')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('mobile_vault_switcher_manage')));
        await tester.pumpAndSettle();

        expect(fixture.workspace.destination, BlinkNavDestination.settings);
        expect(
          fixture.workspace.selectedSettingsCategory,
          SettingsCategory.storage,
        );
        expect(find.byKey(const Key('vault_settings_section')), findsOneWidget);

        // Now pump Mobile Settings explicitly with isMobilePlatform: true (matching Android/iOS runtime)
        // and verify mobile_vault_list + mobile_create_vault_button with ZERO desktop keys!
        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkSettingsPage(
                workspace: fixture.workspace,
                isMobile: true,
                isMobilePlatform: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('mobile_settings_storage')));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('mobile_vault_list')), findsOneWidget);
        expect(
          find.byKey(const Key('mobile_create_vault_button')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('mobile_sandbox_notice')), findsOneWidget);

        // CRITICAL Android/iOS guard: desktop keys MUST NOT exist on mobile.
        expect(find.byKey(const Key('vault_path_input')), findsNothing);
        expect(find.byKey(const Key('vault_pick_button')), findsNothing);
        expect(find.byKey(const Key('vault_switch_button')), findsNothing);
        expect(find.byKey(const Key('vault_reset_button')), findsNothing);
        expect(find.byKey(const Key('desktop_vault_list')), findsNothing);
        // Verify mobile vault card action buttons meet >= 44dp touch targets.
        final mobileRenameBtn = find.byKey(
          Key('mobile_vault_action_rename_${primaryEntry.id}'),
        );
        final mobileRenameSize = tester.getSize(mobileRenameBtn);
        expect(mobileRenameSize.height, greaterThanOrEqualTo(44.0));
        expect(mobileRenameSize.width, greaterThanOrEqualTo(44.0));
        _expectNoForbiddenJargon(tester, 'mobile_settings_storage');

        // Verify narrow 360px viewport also has zero horizontal overflow.
        tester.view.physicalSize = const Size(360, 800);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'legacy Format 1 explorer sidebar also surfaces vault switcher header and switches cleanly to Format 2 vault',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _MultiVaultUiFixture.create(
            initialDestination: BlinkNavDestination.explorer,
            createLegacyFormat1: true,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late RegisteredVaultEntry format2Entry;
        await tester.runAsync(() async {
          final f2Dir = fixture!.createSiblingFormat2VaultSync(
            'modern_f2_vault',
            files: const <String, String>{'新版笔记.md': '# 新版笔记'},
          );
          format2Entry = (await fixture.workspace.registerExistingVault(
            path: f2Dir.path,
            displayName: '新版文件库',
            switchImmediately: false,
          ))!;
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(fixture.workspace.isLegacyFormat1, isTrue);
        expect(
          find.byKey(const Key('legacy_explorer_sidebar')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('explorer_vault_switcher')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('explorer_vault_switcher')));
        await tester.pumpAndSettle();
        final epochBeforeF2Switch = fixture.workspace.vaultSwitchEpoch;
        await tester.tap(
          find.byKey(Key('explorer_vault_menu_item_${format2Entry.id}')),
        );
        await drainRealIo(
          tester,
          until: () =>
              fixture.workspace.vaultSwitchEpoch > epochBeforeF2Switch &&
              find
                  .byKey(const Key('file_tree_row_新版笔记.md'))
                  .evaluate()
                  .isNotEmpty,
        );

        expect(fixture.workspace.isFileNativeMode, isTrue);
        expect(find.byKey(const Key('file_explorer_sidebar')), findsOneWidget);
        expect(find.byKey(const Key('file_tree_row_新版笔记.md')), findsOneWidget);
      },
    );
  });
}
