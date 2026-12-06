import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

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
  Future<bool> isVisible() async => false;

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

class _TasksHarness {
  _TasksHarness({
    required this.tempRoot,
    required this.paths,
    required this.lifecycle,
    required this.sync,
    required this.workspace,
  });

  final Directory tempRoot;
  final BlinkPaths paths;
  final DesktopLifecycleController lifecycle;
  final BlinkSyncController sync;
  final BlinkWorkspaceController workspace;

  static Future<_TasksHarness> create() async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_gtasks_');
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
      enableMirrorExporter: false,
      isMobilePlatformOverride: false,
    );
    await workspace.initialize();
    return _TasksHarness(
      tempRoot: tempRoot,
      paths: paths,
      lifecycle: lifecycle,
      sync: sync,
      workspace: workspace,
    );
  }

  Future<void> dispose() async {
    await workspace.flushAndCloseForShutdown();
    workspace.dispose();
    sync.dispose();
    lifecycle.dispose();
    try {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    } catch (_) {}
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

void main() {
  group('BlinkGlobalTasksController cross-vault aggregation & filtering', () {
    test('aggregates across multiple F2 vaults + mixed F1 vault, computes filter counts, and respects .blink-rules.json exclude-from-tasks', () async {
      final h = await _TasksHarness.create();
      addTearDown(h.dispose);

      // Vault 1 (active F2): open, done, private, and excluded-by-rules tasks.
      final vault1Entry = h.workspace.activeRegisteredVault!;
      await h.workspace.renameRegisteredVault(vault1Entry.id, '个人日常库');
      final fv1 = h.workspace.fileVault!;
      await _writeAndDerive(
        fv1,
        '笔记/日常清单.md',
        '# 日常清单\n'
            '- [ ] 买咖啡豆\n'
            '- [x] 整理书桌\n',
      );
      await _writeAndDerive(fv1, '笔记/健康私密.md', '# 健康记录 #private\n- [ ] 体检复查\n');
      await _writeAndDerive(fv1, '归档/旧计划.md', '# 旧计划\n- [ ] 已归档不应汇总\n');
      await _writeAndDerive(
        fv1,
        'AGENTS.md',
        '# Agent Rules\n- [ ] 元文档内待办不应汇总\n',
      );
      await fv1.saveRules(
        fv1.rules.copyWith(
          directoryScopes: const <VaultDirectoryScopeRule>[
            VaultDirectoryScopeRule(
              id: 'exclude_archive',
              folderPath: '归档',
              excludeFromTasks: true,
            ),
          ],
        ),
      );
      await h.workspace.fileWorkspace.refreshAll();

      // Vault 2 (inactive F2): open, later, private, and rules-excluded task.
      final vault2Dir = Directory(pathJoin(h.tempRoot.path, 'work_f2'));
      final fv2 = await FileVault.create(
        FileVaultConfig(
          vaultDir: vault2Dir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      await _writeAndDerive(
        fv2,
        '项目/研发.md',
        '# 研发\n'
            '- [ ] 评审 PR 95\n'
            '- [>] 下周同步性能基准\n',
      );
      await _writeAndDerive(
        fv2,
        '项目/薪酬私密.md',
        '# 个人薪酬 #private\n- [ ] 个人薪资复核\n',
      );
      await _writeAndDerive(fv2, '模板/周报模板.md', '# 模板\n- [ ] 模板示例待办不应汇总\n');
      await fv2.saveRules(
        fv2.rules.copyWith(
          directoryScopes: const <VaultDirectoryScopeRule>[
            VaultDirectoryScopeRule(
              id: 'exclude_templates',
              folderPath: '模板',
              excludeFromTasks: true,
            ),
          ],
        ),
      );
      await fv2.scanAndDerive();
      await fv2.close();

      final vault2Entry = await h.workspace.registerExistingVault(
        path: vault2Dir.path,
        displayName: '工作研发库',
        switchImmediately: false,
      );
      expect(vault2Entry, isNotNull);

      // Vault 3 (inactive legacy F1): cancelled + open tasks.
      final vault3Dir = Directory(pathJoin(h.tempRoot.path, 'archive_f1'))
        ..createSync(recursive: true);
      final f1 = await VaultManager.open(
        VaultConfig(
          vaultDir: vault3Dir,
          expectedChannel: BlinkChannel.blinkDev,
          enableMirrorExporter: false,
        ),
      );
      await f1.raw.createEntry(
        bodyMd: '# 历史笔记\n- [ ] 核对旧格式待办\n- [-] 取消的旧事项',
        entryKind: EntryKind.diary,
      );
      await f1.checkpointAndClose();

      final vault3Entry = await h.workspace.registerExistingVault(
        path: vault3Dir.path,
        displayName: '历史格式库',
        switchImmediately: false,
      );
      expect(vault3Entry, isNotNull);

      final gt = h.workspace.globalTasks;
      await gt.refresh(force: true);

      expect(gt.hasUnavailableVaults, isFalse);
      expect(gt.vaultReports, hasLength(3));
      // Excluded tasks from `归档`, `AGENTS.md`, and `模板` MUST NOT appear.
      final titles = gt.allTasks.map((t) => t.title).toList();
      expect(titles, isNot(contains('已归档不应汇总')));
      expect(titles, isNot(contains('元文档内待办不应汇总')));
      expect(titles, isNot(contains('模板示例待办不应汇总')));

      // 3 from Vault 1 + 3 from Vault 2 + 2 from Vault 3 = 8 total tasks.
      expect(gt.allTasks, hasLength(8));
      expect(gt.totalTaskCountByVault[vault1Entry.id], 3);
      expect(gt.totalTaskCountByVault[vault2Entry!.id], 3);
      expect(gt.totalTaskCountByVault[vault3Entry!.id], 2);
      expect(gt.totalInSelectedVaultScope, 8);
      expect(gt.privateCountInSelectedVaultScope, 2);
      expect(gt.statusCounts[TaskStatus.open], 5);
      expect(gt.statusCounts[TaskStatus.done], 1);
      expect(gt.statusCounts[TaskStatus.deferred], 1);
      expect(gt.statusCounts[TaskStatus.dropped], 1);

      // Filter by Vault 2.
      gt.setVaultFilter(vault2Entry.id);
      expect(gt.filteredTasks, hasLength(3));
      expect(gt.totalInSelectedVaultScope, 3);
      expect(gt.privateCountInSelectedVaultScope, 1);
      expect(gt.statusCounts[TaskStatus.open], 2);
      expect(gt.statusCounts[TaskStatus.deferred], 1);

      // Combine Vault 2 + statusFilter(deferred).
      gt.setStatusFilter(TaskStatus.deferred);
      expect(gt.filteredTasks.map((t) => t.title), <String>['下周同步性能基准']);

      // Reset status & vault filters, test privateOnly across all vaults.
      gt.setStatusFilter(null);
      gt.setVaultFilter(null);
      gt.setPrivateOnly(true);
      expect(gt.filteredTasks, hasLength(2));
      expect(gt.filteredTasks.every((t) => t.isPrivate), isTrue);
      expect(gt.totalInSelectedVaultScope, 2);
      expect(gt.statusCounts[TaskStatus.open], 2);
      expect(gt.statusCounts[TaskStatus.done], 0);
    });

    test('reports unavailable vaults honestly (INV-11) without blocking healthy vaults and resets removed vault filter', () async {
      final h = await _TasksHarness.create();
      addTearDown(h.dispose);

      await _writeAndDerive(
        h.workspace.fileVault!,
        'today.md',
        '- [ ] 健康库里的待办\n',
      );
      await h.workspace.fileWorkspace.refreshAll();

      final removableDir = Directory(pathJoin(h.tempRoot.path, 'usb_vault'));
      final removableEntry = await h.workspace.createAndRegisterVault(
        path: removableDir.path,
        displayName: '移动硬盘库',
        switchImmediately: false,
      );
      expect(removableEntry, isNotNull);

      // Simulate unmounted/missing external drive.
      removableDir.deleteSync(recursive: true);

      final gt = h.workspace.globalTasks;
      await gt.refresh(force: true);

      expect(gt.hasUnavailableVaults, isTrue);
      expect(gt.unavailableVaults, hasLength(1));
      expect(gt.unavailableVaults.single.targetId, removableEntry!.id);
      expect(gt.unavailableVaults.single.displayName, '移动硬盘库');
      expect(gt.unavailableVaults.single.state, VaultTaskLoadState.unavailable);
      // Healthy vault tasks remain completely accessible.
      expect(gt.allTasks.map((t) => t.title), <String>['健康库里的待办']);

      // Select the unavailable vault, then remove it -> filter resets cleanly to null.
      gt.setVaultFilter(removableEntry.id);
      expect(gt.selectedVaultEntryId, removableEntry.id);
      expect(
        await h.workspace.removeRegisteredVault(removableEntry.id),
        isTrue,
      );
      expect(gt.selectedVaultEntryId, isNull);
      expect(gt.hasUnavailableVaults, isFalse);
      expect(gt.filteredTasks.map((t) => t.title), <String>['健康库里的待办']);
    });
  });

  group('Cross-vault toggling & jumpToTaskSource', () {
    test('toggles task on active vault (reloads clean open tab) and inactive vault (atomic write + history)', () async {
      final h = await _TasksHarness.create();
      addTearDown(h.dispose);

      // Active vault note with task, opened in a clean desktop tab.
      final activeNote = await h.workspace.fileVault!.repository.createNote(
        title: '今日行动',
        bodyMd: '# 今日行动\n- [ ] 写完单元测试\n',
      );
      await h.workspace.fileWorkspace.refreshAll();
      final openedTab = h.workspace.fileWorkspace.openFile(activeNote.fileId);
      expect(openedTab, isNotNull);
      final reloadVersionBefore = openedTab!.externalReloadVersion;

      // Inactive F2 vault with task.
      final inactiveDir = Directory(pathJoin(h.tempRoot.path, 'inactive_f2'));
      final inactiveEntry = await h.workspace.createAndRegisterVault(
        path: inactiveDir.path,
        displayName: '副项目库',
        switchImmediately: false,
      );
      expect(inactiveEntry, isNotNull);
      final inactiveFv = await FileVault.open(
        FileVaultConfig(
          vaultDir: inactiveDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      await _writeAndDerive(inactiveFv, 'plan.md', '# 计划\n\n- [ ] 副库里的任务\n');
      await inactiveFv.close();

      final gt = h.workspace.globalTasks;
      await gt.refresh(force: true);

      final activeTask = gt.allTasks.firstWhere((t) => t.title == '写完单元测试');
      final inactiveTask = gt.allTasks.firstWhere((t) => t.title == '副库里的任务');

      // 1. Toggle active vault task -> updates disk AND increments clean open tab reload version.
      var draftFlushed = false;
      Future<void> hook() async {
        draftFlushed = true;
      }

      h.workspace.addDraftFlushHook(hook);
      addTearDown(() => h.workspace.removeDraftFlushHook(hook));

      final toggledActive = await gt.toggleTaskStatus(
        activeTask,
        TaskStatus.done,
      );
      expect(toggledActive, isTrue);
      expect(draftFlushed, isTrue);
      expect(
        await h.workspace.fileVault!.repository.readFileText(activeNote.fileId),
        contains('- [x] 写完单元测试'),
      );
      final reloadedTab = h.workspace.fileWorkspace.openTabs.firstWhere(
        (t) => t.fileId == activeNote.fileId,
      );
      expect(
        reloadedTab.externalReloadVersion,
        greaterThan(reloadVersionBefore),
      );
      expect(
        gt.allTasks.firstWhere((t) => t.title == '写完单元测试').status,
        TaskStatus.done,
      );

      // 2. Toggle inactive vault task -> atomic disk write + version history preserved!
      final toggledInactive = await gt.toggleTaskStatus(
        inactiveTask,
        TaskStatus.done,
      );
      expect(toggledInactive, isTrue);
      expect(
        File(pathJoin(inactiveDir.path, 'plan.md')).readAsStringSync(),
        contains('- [x] 副库里的任务'),
      );
      expect(
        gt.allTasks.firstWhere((t) => t.title == '副库里的任务').status,
        TaskStatus.done,
      );

      // Verify history revision recorded on inactive vault.
      final inspectInactive = await FileVault.open(
        FileVaultConfig(
          vaultDir: inactiveDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      try {
        final rec = inspectInactive.index.activeByOsRelPath('plan.md')!;
        final revisions = inspectInactive.history.listRevisions(rec.fileId);
        expect(revisions.length, greaterThanOrEqualTo(2));
      } finally {
        await inspectInactive.close();
      }
    });

    test('jumpToTaskSource switches inactive vault, sets targetLineIndex on desktop tab, and supports mobile return without opening desktop tab', () async {
      final h = await _TasksHarness.create();
      addTearDown(h.dispose);

      final primaryEntry = h.workspace.activeRegisteredVault!;

      // Create secondary F2 vault with multi-line note so task sits on line index 3 (0-based).
      final secondaryDir = Directory(
        pathJoin(h.tempRoot.path, 'jump_target_f2'),
      );
      final secondaryEntry = await h.workspace.createAndRegisterVault(
        path: secondaryDir.path,
        displayName: '目标跳转库',
        switchImmediately: false,
      );
      expect(secondaryEntry, isNotNull);
      final secFv = await FileVault.open(
        FileVaultConfig(
          vaultDir: secondaryDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      await _writeAndDerive(
        secFv,
        '指南/发布清单.md',
        '# 发布清单\n'
            '\n'
            '准备说明\n'
            '- [ ] 核对版本号并签名\n'
            '- [ ] 归档发布说明\n',
      );
      await secFv.close();

      await h.workspace.globalTasks.refresh(force: true);
      final targetTask = h.workspace.globalTasks.allTasks.firstWhere(
        (t) => t.title == '核对版本号并签名',
      );
      expect(targetTask.lineIndex, 3);
      expect(h.workspace.activeRegisteredVault?.id, primaryEntry.id);

      // 1. Desktop jump: switches to secondary vault, opens tab at line 3, sets explorer destination.
      h.workspace.setDestination(BlinkNavDestination.tasks);
      final desktopJump = await h.workspace.jumpToTaskSource(
        targetTask,
        openInDesktopWorkspace: true,
      );
      expect(desktopJump.success, isTrue);
      expect(desktopJump.file, isNotNull);
      expect(desktopJump.file!.osRelPath, '指南/发布清单.md');
      expect(desktopJump.lineIndex, 3);
      expect(h.workspace.activeRegisteredVault?.id, secondaryEntry!.id);
      expect(h.workspace.destination, BlinkNavDestination.explorer);

      final activeTab = h.workspace.fileWorkspace.activeTab;
      expect(activeTab, isNotNull);
      expect(activeTab!.fileId, desktopJump.file!.fileId);
      expect(activeTab.pendingJumpLineIndex, 3);
      expect(activeTab.jumpRequestVersion, greaterThanOrEqualTo(1));

      // 2. Switch back to primary, then test mobile jump (`openInDesktopWorkspace: false`).
      expect(
        await h.workspace.switchToRegisteredVault(primaryEntry.id),
        isTrue,
      );
      h.workspace.setDestination(BlinkNavDestination.tasks);
      final mobileJump = await h.workspace.jumpToTaskSource(
        targetTask,
        openInDesktopWorkspace: false,
      );
      expect(mobileJump.success, isTrue);
      expect(mobileJump.file?.osRelPath, '指南/发布清单.md');
      expect(mobileJump.lineIndex, 3);
      expect(h.workspace.activeRegisteredVault?.id, secondaryEntry.id);
      expect(h.workspace.fileWorkspace.openTabs, isEmpty);
      expect(h.workspace.destination, BlinkNavDestination.tasks);
    });

    test('jumpToTaskSource supports legacy format 1 vault and aborts cleanly on missing vault', () async {
      final h = await _TasksHarness.create();
      addTearDown(h.dispose);

      final primaryEntry = h.workspace.activeRegisteredVault!;

      // Create legacy format 1 vault with an entry containing a task.
      final f1Dir = Directory(pathJoin(h.tempRoot.path, 'jump_f1'))
        ..createSync(recursive: true);
      final f1 = await VaultManager.open(
        VaultConfig(
          vaultDir: f1Dir,
          expectedChannel: BlinkChannel.blinkDev,
          enableMirrorExporter: false,
        ),
      );
      final entry = await f1.raw.createEntry(
        bodyMd: '# 旧笔记\n- [ ] 旧库回跳任务',
        entryKind: EntryKind.diary,
      );
      await f1.checkpointAndClose();

      final f1Entry = await h.workspace.registerExistingVault(
        path: f1Dir.path,
        displayName: '旧版库',
        switchImmediately: false,
      );
      expect(f1Entry, isNotNull);

      await h.workspace.globalTasks.refresh(force: true);
      final f1Task = h.workspace.globalTasks.allTasks.firstWhere(
        (t) => t.title == '旧库回跳任务',
      );

      final jumpResult = await h.workspace.jumpToTaskSource(f1Task);
      expect(jumpResult.success, isTrue);
      expect(jumpResult.legacyEntryId, entry.id);
      expect(h.workspace.isLegacyFormat1, isTrue);
      expect(h.workspace.selectedNoteId, entry.id);

      // Switch back to primary, remove f1 directory on disk -> jump fails honestly keeping primary open.
      expect(
        await h.workspace.switchToRegisteredVault(primaryEntry.id),
        isTrue,
      );
      f1Dir.deleteSync(recursive: true);
      final failedJump = await h.workspace.jumpToTaskSource(f1Task);
      expect(failedJump.success, isFalse);
      expect(failedJump.errorMessage, isNotNull);
      expect(h.workspace.activeRegisteredVault?.id, primaryEntry.id);
      expect(h.workspace.fileVault?.isOpen, isTrue);
    });
  });
}
