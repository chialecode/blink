import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/path_utils.dart';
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
import 'package:blink_client/ui/global_tasks_view.dart';
import 'package:blink_client/ui/mobile_fullscreen_opener_page.dart';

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

const List<String> _forbiddenUiJargon = <String>[
  '采集流',
  'BFM',
  '内生柔性待办',
  '单文件夹便携库',
  '开放镜像',
  'VACUUM INTO',
  'FTS5',
];

void _expectNoForbiddenJargon(WidgetTester tester, String screenLabel) {
  final texts = tester
      .widgetList<Text>(find.byType(Text))
      .map((w) => w.data ?? w.textSpan?.toPlainText() ?? '')
      .join('\n');
  for (final term in _forbiddenUiJargon) {
    expect(
      texts,
      isNot(contains(term)),
      reason: 'Forbidden UI jargon "$term" leaked on $screenLabel',
    );
  }
}

Future<VaultFileRecord> _writeAndDerive(
  FileVault fv,
  String osRelPath,
  String body,
) async {
  final written = await fv.writer.writeString(osRelPath, body);
  await fv.derivations.deriveFile(written.fileId!);
  return fv.index.byId(written.fileId!)!;
}

class _GlobalTasksUiFixture {
  _GlobalTasksUiFixture({
    required this.tempRoot,
    required this.paths,
    required this.lifecycle,
    required this.sync,
    required this.workspace,
    required this.vaultA,
    required this.vaultB,
    required this.vaultBDir,
  });

  final Directory tempRoot;
  final BlinkPaths paths;
  final DesktopLifecycleController lifecycle;
  final BlinkSyncController sync;
  final BlinkWorkspaceController workspace;
  final RegisteredVaultEntry vaultA;
  final RegisteredVaultEntry vaultB;
  final Directory vaultBDir;

  static Future<_GlobalTasksUiFixture> create({
    required bool isMobile,
    BlinkNavDestination initialDestination = BlinkNavDestination.tasks,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_gtasks_ui_');
    final dataRoot = Directory(pathJoin(tempRoot.path, 'app_data'))
      ..createSync(recursive: true);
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
    final sync = BlinkSyncController(
      paths: paths,
      expectedChannel: BlinkChannel.blinkDev,
      secretStore: InMemoryBlinkSecretStore(channel: 'blink-dev'),
      lanDiscovery: LanDiscovery(enabled: false),
      isQuiet: true,
      enableSseWakeup: false,
    );
    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: const NoopBlinkFilePicker(),
      shellLauncher: RecordingOsShellLauncher(),
      syncController: sync,
      initialDestination: initialDestination,
      enableMirrorExporter: false,
      isMobilePlatformOverride: isMobile,
    );
    await workspace.initialize();

    // Vault A (active): personal daily tasks + private task.
    final vaultAInitial = workspace.activeRegisteredVault!;
    await workspace.renameRegisteredVault(vaultAInitial.id, '个人生活库');
    final vaultA = workspace.activeRegisteredVault!;
    final fvA = workspace.fileVault!;
    await _writeAndDerive(
      fvA,
      '笔记/生活清单.md',
      '# 生活清单\n'
          '- [ ] 买新鲜咖啡豆\n'
          '- [x] 整理桌面线缆\n',
    );
    await _writeAndDerive(
      fvA,
      '笔记/健康私密.md',
      '# 健康记录 #private\n'
          '- [ ] 预约年度体检\n',
    );
    await workspace.fileWorkspace.refreshAll();

    // Vault B (inactive): work tasks at specific line indices + private task.
    final vaultBDir = Directory(pathJoin(tempRoot.path, 'work_vault'));
    final fvB = await FileVault.create(
      FileVaultConfig(
        vaultDir: vaultBDir,
        expectedChannel: BlinkChannel.blinkDev,
      ),
    );
    await _writeAndDerive(
      fvB,
      '项目/研发计划.md',
      '# 研发计划\n'
          '\n'
          '说明段落\n'
          '- [ ] 评审跨库待办代码\n'
          '- [>] 下周核对同步指标\n'
          '- [-] 废弃旧版草稿方案\n',
    );
    await _writeAndDerive(
      fvB,
      '项目/绩效私密.md',
      '# 个人绩效 #private\n'
          '- [ ] 复核季度目标\n',
    );
    await fvB.scanAndDerive();
    await fvB.close();

    final vaultB = await workspace.registerExistingVault(
      path: vaultBDir.path,
      displayName: '工作研发库',
      switchImmediately: false,
    );
    expect(vaultB, isNotNull);

    await workspace.globalTasks.refresh(force: true);

    return _GlobalTasksUiFixture(
      tempRoot: tempRoot,
      paths: paths,
      lifecycle: lifecycle,
      sync: sync,
      workspace: workspace,
      vaultA: vaultA,
      vaultB: vaultB!,
      vaultBDir: vaultBDir,
    );
  }

  Future<void> dispose() async {
    await workspace.flushAndCloseForShutdown();
    workspace.dispose();
    sync.dispose();
    lifecycle.dispose();
    if (tempRoot.existsSync()) {
      try {
        tempRoot.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

void main() {
  group('Cross-Vault Global Tasks UI (#95)', () {
    testWidgets(
      'Desktop: aggregates Vault A + Vault B with vault & source badges, filters by vault/status/private cleanly with zero overflow or jargon',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _GlobalTasksUiFixture.create(isMobile: false),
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

        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('global_tasks_sidebar')), findsOneWidget);
        expect(find.byKey(const Key('global_tasks_page')), findsOneWidget);
        expect(find.byKey(const Key('global_tasks_vault_all')), findsOneWidget);
        expect(
          find.byKey(Key('global_tasks_vault_${fixture.vaultA.id}')),
          findsOneWidget,
        );
        expect(
          find.byKey(Key('global_tasks_vault_${fixture.vaultB.id}')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('tasks_unavailable_vaults_banner')),
          findsNothing,
        );

        // Tasks from both Vault A and inactive Vault B are displayed.
        expect(find.text('买新鲜咖啡豆'), findsOneWidget);
        expect(find.text('预约年度体检'), findsOneWidget);
        expect(find.text('评审跨库待办代码'), findsOneWidget);
        expect(find.text('下周核对同步指标'), findsOneWidget);
        expect(find.text('复核季度目标'), findsOneWidget);

        // Vault and source badges are rendered on tasks.
        final workTask = fixture.workspace.globalTasks.allTasks.firstWhere(
          (t) => t.title == '评审跨库待办代码',
        );
        final vaultBadge = find.byKey(
          Key('global_task_vault_badge_${workTask.globalKey}'),
        );
        expect(vaultBadge, findsOneWidget);
        expect(
          find.descendant(of: vaultBadge, matching: find.text('工作研发库')),
          findsOneWidget,
        );
        final sourceMeta = find.byKey(
          Key('global_task_source_${workTask.globalKey}'),
        );
        expect(sourceMeta, findsOneWidget);
        expect(
          find.descendant(of: sourceMeta, matching: find.text('研发计划')),
          findsOneWidget,
        );

        _expectNoForbiddenJargon(tester, 'desktop_global_tasks_all');

        // Filter by inactive Vault B.
        await tester.tap(
          find.byKey(Key('global_tasks_vault_${fixture.vaultB.id}')),
        );
        await tester.pumpAndSettle();
        expect(find.text('买新鲜咖啡豆'), findsNothing);
        expect(find.text('评审跨库待办代码'), findsOneWidget);
        expect(find.text('下周核对同步指标'), findsOneWidget);
        expect(find.text('复核季度目标'), findsOneWidget);

        // Filter Vault B by status = deferred (`稍后处理`).
        await tester.tap(find.byKey(const Key('global_tasks_status_deferred')));
        await tester.pumpAndSettle();
        expect(find.text('下周核对同步指标'), findsOneWidget);
        expect(find.text('评审跨库待办代码'), findsNothing);

        // Reset status to all, enable `仅看私密`.
        await tester.tap(find.byKey(const Key('global_tasks_status_all')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('global_tasks_private_only')));
        await tester.pumpAndSettle();
        expect(find.text('复核季度目标'), findsOneWidget);
        expect(find.text('评审跨库待办代码'), findsNothing);
        expect(find.text('预约年度体检'), findsNothing);

        // Switch back to `全部数据文件夹` while `仅看私密` stays active -> shows both private tasks.
        await tester.tap(find.byKey(const Key('global_tasks_vault_all')));
        await tester.pumpAndSettle();
        expect(find.text('复核季度目标'), findsOneWidget);
        expect(find.text('预约年度体检'), findsOneWidget);

        // Narrow standard desktop viewport (960px) renders with zero horizontal overflow.
        tester.view.physicalSize = const Size(960, 720);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Desktop: cross-vault checkbox toggle writes - [x] directly to inactive Vault B Markdown file on disk while keeping Vault A active',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _GlobalTasksUiFixture.create(isMobile: false),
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

        final workTask = fixture.workspace.globalTasks.allTasks.firstWhere(
          (t) => t.title == '评审跨库待办代码',
        );
        expect(workTask.status, TaskStatus.open);
        expect(fixture.workspace.activeRegisteredVault?.id, fixture.vaultA.id);

        final toggleFinder = find.byKey(
          Key('global_task_toggle_${workTask.globalKey}'),
        );
        await tester.ensureVisible(toggleFinder);
        await tester.tap(toggleFinder);

        await pumpUntil(
          tester,
          () => fixture.workspace.globalTasks.allTasks.any(
            (t) => t.title == '评审跨库待办代码' && t.status == TaskStatus.done,
          ),
        );

        // Vault A remains active — no unintended vault switch on checkbox toggle.
        expect(fixture.workspace.activeRegisteredVault?.id, fixture.vaultA.id);

        // Inactive Vault B Markdown file on disk has `- [x] 评审跨库待办代码`.
        final targetFile = File(
          pathJoin(pathJoin(fixture.vaultBDir.path, '项目'), '研发计划.md'),
        );
        final diskContent = targetFile.readAsStringSync();
        expect(diskContent, contains('- [x] 评审跨库待办代码'));
        expect(diskContent, isNot(contains('- [ ] 评审跨库待办代码')));

        // Also verify trailing `⋯` menu status change (`稍后处理`) writes `- [>]` back to disk.
        final updatedTask = fixture.workspace.globalTasks.allTasks.firstWhere(
          (t) => t.title == '评审跨库待办代码',
        );
        final moreFinder = find.byKey(
          Key('global_task_more_${updatedTask.globalKey}'),
        );
        await tester.ensureVisible(moreFinder);
        await tester.tap(moreFinder);
        await tester.pumpAndSettle();
        await tester.tap(find.text('稍后处理').last);

        await pumpUntil(
          tester,
          () => fixture.workspace.globalTasks.allTasks.any(
            (t) => t.title == '评审跨库待办代码' && t.status == TaskStatus.deferred,
          ),
        );
        expect(targetFile.readAsStringSync(), contains('- [>] 评审跨库待办代码'));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Desktop: unavailable Vault C (missing path) and Vault D (channel mismatch) render honest INV-11 banner and sidebar warning dots without blocking Vault A + B tasks',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _GlobalTasksUiFixture.create(isMobile: false),
        );
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        // Create Vault C, register it, then remove it from disk to simulate unmounted drive.
        late RegisteredVaultEntry vaultC;
        late RegisteredVaultEntry vaultD;
        await tester.runAsync(() async {
          final vaultCDir = Directory(
            pathJoin(fixture!.tempRoot.path, 'removable_vault_c'),
          );
          final fvC = await FileVault.create(
            FileVaultConfig(
              vaultDir: vaultCDir,
              expectedChannel: BlinkChannel.blinkDev,
            ),
          );
          await fvC.close();
          vaultC = (await fixture.workspace.registerExistingVault(
            path: vaultCDir.path,
            displayName: '移动硬盘库',
            switchImmediately: false,
          ))!;
          vaultCDir.deleteSync(recursive: true);

          // Create Vault D belonging to opposite channel (`blink`), inject into registry
          // directly to verify honest channel-mismatch reporting in global tasks.
          final vaultDDir = Directory(
            pathJoin(fixture.tempRoot.path, 'prod_channel_vault_d'),
          );
          final fvD = await FileVault.create(
            FileVaultConfig(
              vaultDir: vaultDDir,
              expectedChannel: BlinkChannel.blink,
            ),
          );
          final prodVaultId = fvD.meta.vaultId;
          await fvD.close();

          vaultD = RegisteredVaultEntry(
            id: 'vault_d_prod_mismatch',
            path: vaultDDir.path,
            displayName: '正式通道旧库',
            vaultId: prodVaultId,
            createdAtUtc: DateTime.now().toUtc(),
          );
          fixture.lifecycle.updateVaultRegistry(
            registeredVaults: <RegisteredVaultEntry>[
              ...fixture.workspace.registeredVaults,
              vaultD,
            ],
            activeVaultId: fixture.lifecycle.settings.activeVaultId,
            defaultVaultId: fixture.lifecycle.settings.defaultVaultId,
            customVaultPath: fixture.lifecycle.settings.customVaultPath,
          );
          await fixture.workspace.globalTasks.refresh(force: true);
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final banner = find.byKey(const Key('tasks_unavailable_vaults_banner'));
        expect(banner, findsOneWidget);
        expect(
          find.descendant(of: banner, matching: find.textContaining('移动硬盘库')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: banner,
            matching: find.textContaining('路径不存在或磁盘未挂载'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: banner, matching: find.textContaining('正式通道旧库')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: banner, matching: find.textContaining('通道不匹配')),
          findsOneWidget,
        );

        // Sidebar shows warning dots for both unavailable vaults.
        expect(
          find.byKey(Key('global_tasks_vault_unavailable_${vaultC.id}')),
          findsOneWidget,
        );
        expect(
          find.byKey(Key('global_tasks_vault_unavailable_${vaultD.id}')),
          findsOneWidget,
        );

        // Healthy Vault A + Vault B tasks remain visible and usable.
        expect(find.text('买新鲜咖啡豆'), findsOneWidget);
        expect(find.text('评审跨库待办代码'), findsOneWidget);
        _expectNoForbiddenJargon(tester, 'desktop_tasks_unavailable_banner');

        // Selecting unavailable Vault C renders honest unavailable empty state.
        await tester.tap(find.byKey(Key('global_tasks_vault_${vaultC.id}')));
        await tester.pumpAndSettle();
        expect(find.text('数据文件夹「移动硬盘库」当前不可用'), findsOneWidget);

        // Clicking `前往设置` navigates to Settings -> 存储与备份.
        await tester.tap(
          find.byKey(const Key('tasks_unavailable_settings_button')),
        );
        await tester.pumpAndSettle();
        expect(fixture.workspace.destination, BlinkNavDestination.settings);
        expect(
          fixture.workspace.selectedSettingsCategory,
          SettingsCategory.storage,
        );
      },
    );

    testWidgets(
      'Desktop: tapping an inactive Vault B task switches active vault to Vault B, opens target file tab with pendingJumpLineIndex, and navigates to Explorer',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _GlobalTasksUiFixture.create(isMobile: false),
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

        final workTask = fixture.workspace.globalTasks.allTasks.firstWhere(
          (t) => t.title == '评审跨库待办代码',
        );
        expect(workTask.lineIndex, 3);
        expect(fixture.workspace.activeRegisteredVault?.id, fixture.vaultA.id);

        final openFinder = find.byKey(
          Key('global_task_open_${workTask.globalKey}'),
        );
        await tester.ensureVisible(openFinder);
        await tester.tap(openFinder);

        await pumpUntil(
          tester,
          () =>
              fixture.workspace.destination == BlinkNavDestination.explorer &&
              fixture.workspace.activeRegisteredVault?.id ==
                  fixture.vaultB.id &&
              fixture.workspace.fileWorkspace.activeTab != null,
        );

        expect(fixture.workspace.activeRegisteredVault?.id, fixture.vaultB.id);
        expect(fixture.workspace.destination, BlinkNavDestination.explorer);
        final activeTab = fixture.workspace.fileWorkspace.activeTab!;
        expect(activeTab.osRelPath, '项目/研发计划.md');
        expect(activeTab.pendingJumpLineIndex, workTask.lineIndex);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Mobile (< 600px): renders horizontal vault & status chips with zero overflow, shows unavailable banner, and cross-vault tap pushes BlinkMobileFullscreenOpenerPage at initialLineIndex',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _GlobalTasksUiFixture.create(isMobile: true),
        );
        addTearDown(() async {
          await tester.runAsync(fixture!.dispose);
        });

        // Also add an unavailable vault to verify mobile banner layout has zero overflow.
        await tester.runAsync(() async {
          final missingDir = Directory(
            pathJoin(fixture!.tempRoot.path, 'mobile_missing_vault'),
          );
          final fvMissing = await FileVault.create(
            FileVaultConfig(
              vaultDir: missingDir,
              expectedChannel: BlinkChannel.blinkDev,
            ),
          );
          await fvMissing.close();
          await fixture.workspace.registerExistingVault(
            path: missingDir.path,
            displayName: '已卸载目录',
            switchImmediately: false,
          );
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

        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('global_tasks_page')), findsOneWidget);
        expect(
          find.byKey(const Key('global_tasks_mobile_vault_bar')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('global_tasks_mobile_status_bar')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('tasks_unavailable_vaults_banner')),
          findsOneWidget,
        );
        expect(find.textContaining('已卸载目录'), findsWidgets);
        // Verify mobile filter chips and banner actions meet >= 44dp touch targets.
        final allChipSize = tester.getSize(
          find.byKey(const Key('global_tasks_mobile_vault_all')),
        );
        expect(allChipSize.height, greaterThanOrEqualTo(44.0));
        final bannerRefreshSize = tester.getSize(
          find.byKey(const Key('tasks_unavailable_refresh_button')),
        );
        expect(bannerRefreshSize.height, greaterThanOrEqualTo(44.0));
        _expectNoForbiddenJargon(tester, 'mobile_global_tasks');

        // Filter to Vault B via mobile horizontal chip.
        final vaultBChip = find.byKey(
          Key('global_tasks_mobile_vault_${fixture.vaultB.id}'),
        );
        await tester.ensureVisible(vaultBChip);
        await tester.tap(vaultBChip);
        await tester.pumpAndSettle();

        expect(find.text('买新鲜咖啡豆'), findsNothing);
        expect(find.text('评审跨库待办代码'), findsOneWidget);

        // Tap inactive Vault B task -> switches vault and pushes fullscreen opener at lineIndex.
        final workTask = fixture.workspace.globalTasks.allTasks.firstWhere(
          (t) => t.title == '评审跨库待办代码',
        );
        expect(workTask.lineIndex, 3);
        expect(fixture.workspace.activeRegisteredVault?.id, fixture.vaultA.id);

        final openFinder = find.byKey(
          Key('global_task_open_${workTask.globalKey}'),
        );
        await tester.ensureVisible(openFinder);
        await tester.tap(openFinder);

        await pumpUntilFound(
          tester,
          find.byType(BlinkMobileFullscreenOpenerPage),
        );

        expect(fixture.workspace.activeRegisteredVault?.id, fixture.vaultB.id);
        final opener = tester.widget<BlinkMobileFullscreenOpenerPage>(
          find.byType(BlinkMobileFullscreenOpenerPage),
        );
        expect(opener.initialLineIndex, workTask.lineIndex);
        expect(opener.initialFileId, workTask.fileId);
        expect(tester.takeException(), isNull);

        // Pressing Back returns directly to Global Tasks.
        await tester.tap(find.byKey(const Key('mobile_opener_back_button')));
        await pumpUntilGone(
          tester,
          find.byType(BlinkMobileFullscreenOpenerPage),
        );
        expect(find.byKey(const Key('global_tasks_page')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Ultra-narrow mobile viewport (360px) renders with zero overflow.
        tester.view.physicalSize = const Size(360, 780);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Tapping `前往设置` on mobile deep-links directly into Settings -> 存储与备份.
        final mobileSettingsBtn = find.byKey(
          const Key('tasks_unavailable_settings_button'),
        );
        await tester.ensureVisible(mobileSettingsBtn);
        await tester.tap(mobileSettingsBtn);
        await tester.pumpAndSettle();
        expect(fixture.workspace.destination, BlinkNavDestination.settings);
        expect(
          fixture.workspace.selectedSettingsCategory,
          SettingsCategory.storage,
        );
        expect(find.byKey(const Key('vault_settings_section')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Desktop: distinguishes filtered empty state ("当前筛选下暂无待办" + reset) from all-vaults-unavailable empty state',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _GlobalTasksUiFixture.create(isMobile: false),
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

        // Filter to Vault A + dropped (`已取消`) -> zero matching tasks -> shows filtered empty state.
        await tester.tap(
          find.byKey(Key('global_tasks_vault_${fixture.vaultA.id}')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('global_tasks_status_dropped')));
        await tester.pumpAndSettle();

        expect(find.text('当前筛选下暂无待办'), findsOneWidget);
        expect(
          find.byKey(const Key('global_tasks_reset_filters_button')),
          findsOneWidget,
        );

        // Clicking `重置筛选` restores full list.
        await tester.tap(
          find.byKey(const Key('global_tasks_reset_filters_button')),
        );
        await tester.pumpAndSettle();
        expect(find.text('买新鲜咖啡豆'), findsOneWidget);
        expect(find.text('评审跨库待办代码'), findsOneWidget);

        // Also test cross-vault `在文件树中显示` from trailing `⋯` menu on inactive Vault B task.
        final workTask = fixture.workspace.globalTasks.allTasks.firstWhere(
          (t) => t.title == '评审跨库待办代码',
        );
        final moreFinder = find.byKey(
          Key('global_task_more_${workTask.globalKey}'),
        );
        await tester.ensureVisible(moreFinder);
        await tester.tap(moreFinder);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('mode_menu_reveal_in_tree')));

        await pumpUntil(
          tester,
          () =>
              fixture.workspace.destination == BlinkNavDestination.explorer &&
              fixture.workspace.activeRegisteredVault?.id ==
                  fixture.vaultB.id &&
              fixture.workspace.fileWorkspace.explorer.selectedPath ==
                  '项目/研发计划.md',
        );
        expect(fixture.workspace.activeRegisteredVault?.id, fixture.vaultB.id);
        expect(
          fixture.workspace.fileWorkspace.explorer.selectedPath,
          '项目/研发计划.md',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Desktop: shows honest "所有数据文件夹当前均不可用" empty state when every registered vault is unavailable (INV-11)',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        late Directory tempRoot;
        late DesktopLifecycleController lifecycle;
        late BlinkSyncController sync;
        late BlinkWorkspaceController workspace;

        await tester.runAsync(() async {
          tempRoot = Directory.systemTemp.createTempSync(
            'blink_gtasks_all_unavail_',
          );
          final dataRoot = Directory(pathJoin(tempRoot.path, 'app_data'))
            ..createSync(recursive: true);
          final paths = BlinkPaths(dataRoot: dataRoot);
          // Seed default vault dir with opposite channel (`blink`) so `blink-dev`
          // cannot open it and every registered vault reports unavailable.
          final prodFv = await FileVault.create(
            FileVaultConfig(
              vaultDir: paths.defaultVaultDir,
              expectedChannel: BlinkChannel.blink,
            ),
          );
          await prodFv.close();

          lifecycle = DesktopLifecycleController(
            buildInfo: BlinkBuildInfo.normalized(channel: 'blink-dev'),
            paths: paths,
            settingsStore: DesktopSettingsStore(
              file: paths.desktopSettingsFile,
            ),
            windowAdapter: _NoopWindowAdapter(),
            trayAdapter: _NoopTrayAdapter(),
          );
          await lifecycle.initializeStartup(
            const LaunchOptions(mode: LaunchMode.normal, quiet: true),
          );
          sync = BlinkSyncController(
            paths: paths,
            expectedChannel: BlinkChannel.blinkDev,
            secretStore: InMemoryBlinkSecretStore(channel: 'blink-dev'),
            lanDiscovery: LanDiscovery(enabled: false),
            isQuiet: true,
            enableSseWakeup: false,
          );
          workspace = BlinkWorkspaceController(
            lifecycle: lifecycle,
            filePicker: const NoopBlinkFilePicker(),
            shellLauncher: RecordingOsShellLauncher(),
            syncController: sync,
            initialDestination: BlinkNavDestination.tasks,
            enableMirrorExporter: false,
            isMobilePlatformOverride: false,
          );
          await workspace.initialize();
          await workspace.globalTasks.refresh(force: true);
        });

        addTearDown(() async {
          await tester.runAsync(() async {
            await workspace.flushAndCloseForShutdown();
            workspace.dispose();
            sync.dispose();
            lifecycle.dispose();
            if (tempRoot.existsSync()) {
              try {
                tempRoot.deleteSync(recursive: true);
              } catch (_) {}
            }
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkGlobalTasksPage(workspace: workspace, isMobile: false),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const Key('tasks_unavailable_vaults_banner')),
          findsOneWidget,
        );
        expect(find.text('所有数据文件夹当前均不可用'), findsOneWidget);
        _expectNoForbiddenJargon(tester, 'desktop_all_vaults_unavailable');
      },
    );
  });
}
