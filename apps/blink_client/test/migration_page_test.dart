@Tags(<String>['widget', 'migration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/migration_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/ui/migration_page.dart';
import 'package:blink_core/blink_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'test_helpers.dart';

String _join(List<String> parts) => parts.join(Platform.pathSeparator);

Future<Directory> _createFormat1SampleVault({
  BlinkChannel channel = BlinkChannel.blinkDev,
  String deviceId = '019392a0-0000-7000-8000-000000000777',
}) async {
  final dir = await Directory.systemTemp.createTemp('blink_ui_mig_');
  final vm = await VaultManager.open(
    VaultConfig(
      vaultDir: dir,
      expectedChannel: channel,
      deviceId: deviceId,
      deviceName: 'UI-Test-Host',
      enableMirrorExporter: false,
    ),
  );
  await vm.raw.createEntry(bodyMd: '第一条测试小记 #test', entryKind: EntryKind.blink);
  await vm.raw.createEntry(
    bodyMd: '# 项目计划\n- [ ] 核对迁移界面',
    entryKind: EntryKind.diary,
  );
  await vm.raw.createEntry(
    bodyMd: '# 私密备忘\n仅锁定私密',
    entryKind: EntryKind.diary,
    privacyLocked: true,
  );
  await vm.checkpointAndClose();
  return dir;
}

Future<void> _waitForControllerCondition(
  WidgetTester tester,
  BlinkMigrationController controller,
  bool Function() ready,
) => pumpUntil(
  tester,
  () => !controller.isBusy && ready(),
  timeout: const Duration(seconds: 15),
);

void main() {
  group('SPK-FV-05 R2: BlinkPaths Android co-rooted probe routing', () {
    test('routes settings/ and run/ according to vault.json and .blink/migration.json without writing', () async {
      final androidRoot = await Directory.systemTemp.createTemp('blink_r2_');
      addTearDown(() async {
        if (await androidRoot.exists()) {
          await androidRoot.delete(recursive: true);
        }
      });

      final expectedChannelRoot = '${androidRoot.path}/blink-dev';
      final channelRoot = Directory(
        _join(<String>[androidRoot.path, 'blink-dev']),
      );
      await channelRoot.create(recursive: true);
      final buildInfo = BlinkBuildInfo.normalized(
        channel: 'blink-dev',
        identity: 'blink-dev',
      );

      // 1. Fresh/missing vault.json -> format1Root (and zero files created!)
      final freshPaths = BlinkPaths.resolve(
        buildInfo,
        environment: const <String, String>{},
        isAndroid: true,
        androidFilesDir: androidRoot.path,
      );
      expect(freshPaths.isAndroidCoRooted, isTrue);
      expect(freshPaths.storageRootLayout, VaultStorageRootLayout.format1Root);
      expect(freshPaths.routesAppLocalIntoBlinkInternal, isFalse);
      expect(freshPaths.deferAppLocalWritesUntilMigrationRecovery, isFalse);
      expect(freshPaths.settingsDir.path, '$expectedChannelRoot/settings');
      expect(freshPaths.runDir.path, '$expectedChannelRoot/run');
      expect(channelRoot.listSync(followLinks: false), isEmpty);

      // 2. Format 1 vault.json + `.blink/migration.json` in `building` -> still format1Root
      final f1Vault = File(_join(<String>[channelRoot.path, 'vault.json']));
      await f1Vault.writeAsString(
        '${const JsonEncoder.withIndent('  ').convert(<String, Object?>{'format_version': 1, 'schema_version': 2, 'vault_id': '019392a0-0000-7000-8000-000000000010', 'channel': 'blink-dev', 'created_at_utc': '2026-12-01T00:00:00.000Z'})}\n',
      );
      final migLog = File(
        _join(<String>[channelRoot.path, '.blink', 'migration.json']),
      );
      await migLog.parent.create(recursive: true);
      await migLog.writeAsString('{"phase":"building"}\n');

      final buildingPaths = BlinkPaths.resolve(
        buildInfo,
        environment: const <String, String>{},
        isAndroid: true,
        androidFilesDir: androidRoot.path,
      );
      expect(
        buildingPaths.storageRootLayout,
        VaultStorageRootLayout.format1Root,
      );
      expect(buildingPaths.routesAppLocalIntoBlinkInternal, isFalse);

      // 3. `.blink/migration.json` in `committing` -> routes to `.blink/` & defers writes (C-05)
      await migLog.writeAsString('{"phase":"committing"}\n');
      final committingPaths = BlinkPaths.resolve(
        buildInfo,
        environment: const <String, String>{},
        isAndroid: true,
        androidFilesDir: androidRoot.path,
      );
      expect(
        committingPaths.storageRootLayout,
        VaultStorageRootLayout.migrationPendingCommitting,
      );
      expect(committingPaths.routesAppLocalIntoBlinkInternal, isTrue);
      expect(committingPaths.deferAppLocalWritesUntilMigrationRecovery, isTrue);
      expect(
        committingPaths.settingsDir.path,
        '$expectedChannelRoot/.blink/settings',
      );
      expect(committingPaths.runDir.path, '$expectedChannelRoot/.blink/run');

      // 4. `.blink/migration.json` in `done` -> format2Internal (`settings/`, `run/`, `share_inbox/` under `.blink/`)
      await migLog.writeAsString('{"phase":"done"}\n');
      final donePaths = committingPaths.refreshStorageLayout();
      expect(
        donePaths.storageRootLayout,
        VaultStorageRootLayout.format2Internal,
      );
      expect(donePaths.routesAppLocalIntoBlinkInternal, isTrue);
      expect(donePaths.deferAppLocalWritesUntilMigrationRecovery, isFalse);
      expect(
        donePaths.shareInboxDir.path,
        '$expectedChannelRoot/.blink/share_inbox',
      );

      // 5. `.blink/migration.json` in `rolling_back` -> defers writes until rollback finishes
      await migLog.writeAsString('{"phase":"rolling_back"}\n');
      final rbPaths = donePaths.refreshStorageLayout();
      expect(
        rbPaths.storageRootLayout,
        VaultStorageRootLayout.migrationPendingRollback,
      );
      expect(rbPaths.deferAppLocalWritesUntilMigrationRecovery, isTrue);

      // 6. Format 2 `vault.json` without `migration.json` (e.g. follower Android device) -> format2Internal
      await migLog.delete();
      await FileVaultMetaStore.write(
        f1Vault,
        FileVaultMeta(
          formatVersion: 2,
          schemaVersion: 3,
          vaultId: '019392a0-0000-7000-8000-000000000010',
          channel: BlinkChannel.blinkDev,
          createdAtUtc: DateTime.utc(2026, 12, 1),
        ),
      );
      final f2OnlyPaths = rbPaths.refreshStorageLayout();
      expect(
        f2OnlyPaths.storageRootLayout,
        VaultStorageRootLayout.format2Internal,
      );
      expect(
        f2OnlyPaths.settingsDir.path,
        '$expectedChannelRoot/.blink/settings',
      );
    });
  });

  group('BlinkMigrationPage & BlinkMigrationController widget tests', () {
    testWidgets(
      'full UI flow: dry run -> confirm migrate -> 5-gate rollback -> re-migrate -> cleanup legacy',
      (tester) async {
        final vaultDir = (await tester.runAsync(_createFormat1SampleVault))!;
        addTearDown(() async {
          if (vaultDir.existsSync()) {
            vaultDir.deleteSync(recursive: true);
          }
        });

        var pausedCalls = 0;
        var resumedCalls = 0;
        final formatTransitions = <int>[];
        final fixedNow = DateTime.utc(2026, 12, 5, 10, 0, 0);

        final controller = BlinkMigrationController(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: '019392a0-0000-7000-8000-000000000777',
          localDeviceName: 'UI-Test-Host',
          clock: () => fixedNow,
          tzOffsetMinutes: 480,
          onPauseVaultWork: () async => pausedCalls++,
          onResumeVaultWork: () async => resumedCalls++,
          onVaultFormatChanged: (fmt) async => formatTransitions.add(fmt),
        );
        addTearDown(controller.dispose);
        await tester.runAsync(controller.refreshStatus);

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkMigrationPage(
                controller: controller,
                autoLoadOnInit: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Initially format 1.
        expect(find.text('数据库正本（format 1）'), findsOneWidget);
        expect(
          find.byKey(const Key('migration_run_dry_run_btn')),
          findsOneWidget,
        );

        // Step 1: Run read-only dry-run rehearsal.
        await tester.tap(find.byKey(const Key('migration_run_dry_run_btn')));
        await _waitForControllerCondition(
          tester,
          controller,
          () => find
              .byKey(const Key('migration_start_btn'))
              .evaluate()
              .isNotEmpty,
        );

        expect(find.textContaining('演练完成'), findsOneWidget);
        expect(find.byKey(const Key('migration_start_btn')), findsOneWidget);
        expect(find.text('目标目录清单'), findsOneWidget);

        // Step 2: Execute migration via confirmation dialog.
        await tester.ensureVisible(
          find.byKey(const Key('migration_start_btn')),
        );
        await tester.tap(find.byKey(const Key('migration_start_btn')));
        await tester.pumpAndSettle();

        expect(find.text('确认开始迁移为文件即正本？'), findsOneWidget);
        await tester.tap(
          find.byKey(const Key('migration_confirm_execute_dialog_btn')),
        );
        await _waitForControllerCondition(
          tester,
          controller,
          () =>
              pausedCalls == 1 &&
              resumedCalls == 1 &&
              find.text('文件即正本（format 2）').evaluate().isNotEmpty,
        );

        expect(pausedCalls, 1);
        expect(resumedCalls, 1);
        expect(formatTransitions, <int>[2]);
        expect(find.text('文件即正本（format 2）'), findsOneWidget);
        expect(
          find.byKey(const Key('migration_rollback_card')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('migration_legacy_cleanup_card')),
          findsOneWidget,
        );

        // Step 3: Execute 30-day rollback via confirmation dialog.
        await tester.ensureVisible(
          find.byKey(const Key('migration_rollback_btn')),
        );
        await tester.tap(find.byKey(const Key('migration_rollback_btn')));
        await tester.pumpAndSettle();

        expect(find.text('确认恢复到迁移前（format 1）？'), findsOneWidget);
        await tester.tap(
          find.byKey(const Key('migration_confirm_rollback_dialog_btn')),
        );
        await _waitForControllerCondition(
          tester,
          controller,
          () =>
              pausedCalls == 2 &&
              resumedCalls == 2 &&
              find.text('数据库正本（format 1）').evaluate().isNotEmpty,
        );

        expect(pausedCalls, 2);
        expect(resumedCalls, 2);
        expect(formatTransitions, <int>[2, 1]);
        expect(find.text('数据库正本（format 1）'), findsOneWidget);

        // Step 4: Re-migrate and test confirmed `.blink/legacy/` cleanup.
        await tester.runAsync(() async {
          await controller.runDryRun();
          await controller.startMigration();
        });
        await tester.pumpAndSettle();

        await tester.ensureVisible(
          find.byKey(const Key('migration_cleanup_legacy_btn')),
        );
        await tester.tap(find.byKey(const Key('migration_cleanup_legacy_btn')));
        await tester.pumpAndSettle();

        expect(find.text('确认清理迁移旧档（.blink/legacy/）？'), findsOneWidget);
        await tester.tap(
          find.byKey(const Key('migration_confirm_cleanup_dialog_btn')),
        );
        await _waitForControllerCondition(
          tester,
          controller,
          () =>
              !Directory(_join(<String>[vaultDir.path, '.blink', 'legacy']))
                  .existsSync() &&
              find
                  .textContaining('已清理 .blink/legacy/ 旧档')
                  .evaluate()
                  .isNotEmpty,
        );

        expect(find.textContaining('已清理 .blink/legacy/ 旧档'), findsOneWidget);
        expect(
          Directory(_join(<String>[vaultDir.path, '.blink', 'legacy']))
              .existsSync(),
          isFalse,
        );
      },
    );

    testWidgets(
      'disables rollback button with honest reason when format2_sync_occurred = 1',
      (tester) async {
        final vaultDir = (await tester.runAsync(_createFormat1SampleVault))!;
        addTearDown(() async {
          if (vaultDir.existsSync()) {
            vaultDir.deleteSync(recursive: true);
          }
        });

        const deviceId = '019392a0-0000-7000-8000-000000000777';
        await tester.runAsync(() async {
          await const VaultMigrationService().migrate(
            MigrationConfig(
              vaultDir: vaultDir,
              expectedChannel: BlinkChannel.blinkDev,
              localDeviceId: deviceId,
              tzOffsetMinutes: 480,
            ),
          );
          final vault = await FileVault.open(
            FileVaultConfig(
              vaultDir: vaultDir,
              expectedChannel: BlinkChannel.blinkDev,
              deviceId: deviceId,
            ),
          );
          final sync = FileSyncEngine(vault: vault);
          sync.markFormat2SyncOccurred();
          await sync.dispose();
          await vault.close();
        });

        final controller = BlinkMigrationController(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: deviceId,
        );
        addTearDown(controller.dispose);
        await tester.runAsync(controller.refreshStatus);

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.dark(),
            home: Scaffold(
              body: BlinkMigrationPage(
                controller: controller,
                autoLoadOnInit: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('format 2 同步，回滚已永久锁定'), findsOneWidget);
        final rollbackBtn = tester.widget<OutlinedButton>(
          find.byKey(const Key('migration_rollback_btn')),
        );
        expect(rollbackBtn.onPressed, isNull);
      },
    );

    testWidgets(
      'shows recovery card and rolls forward an interrupted committing migration',
      (tester) async {
        final vaultDir = (await tester.runAsync(_createFormat1SampleVault))!;
        addTearDown(() async {
          if (vaultDir.existsSync()) {
            vaultDir.deleteSync(recursive: true);
          }
        });

        const deviceId = '019392a0-0000-7000-8000-000000000777';
        await tester.runAsync(() async {
          try {
            await const VaultMigrationService().migrate(
              MigrationConfig(
                vaultDir: vaultDir,
                expectedChannel: BlinkChannel.blinkDev,
                localDeviceId: deviceId,
                tzOffsetMinutes: 480,
                faultHook: (cp) {
                  if (cp == 'C-04') {
                    throw StateError('simulated C-04');
                  }
                },
              ),
            );
          } catch (_) {}
        });

        final controller = BlinkMigrationController(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: deviceId,
        );
        addTearDown(controller.dispose);
        await tester.runAsync(controller.refreshStatus);

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.sepia(),
            home: Scaffold(
              body: BlinkMigrationPage(
                controller: controller,
                autoLoadOnInit: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('待前滚恢复'), findsOneWidget);
        expect(
          find.byKey(const Key('migration_recovery_card')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('migration_recover_btn')));
        await _waitForControllerCondition(
          tester,
          controller,
          () => find.textContaining('幂等前滚完成').evaluate().isNotEmpty,
        );

        expect(find.text('文件即正本（format 2）'), findsOneWidget);
        expect(find.textContaining('幂等前滚完成'), findsOneWidget);
      },
    );
  });
}
