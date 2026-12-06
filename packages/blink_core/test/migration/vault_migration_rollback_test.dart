@Tags(<String>['migration', 'slow'])
library;

import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'syn_f1_std_fixture.dart';

final class _SimulatedCrash implements Exception {
  const _SimulatedCrash(this.checkpointId);
  final String checkpointId;
  @override
  String toString() => 'SimulatedCrash($checkpointId)';
}

void main() {
  const service = VaultMigrationService();

  late Directory templateRoot;
  late SynF1StdFixture migratedStdTemplate;
  late SynF1StdFixture migratedAndroidTemplate;

  setUpAll(() async {
    templateRoot = await Directory.systemTemp.createTemp(
      'blink_mig_rollback_tpl_',
    );

    final stdDir = Directory(p.join(templateRoot.path, 'migrated_std'));
    migratedStdTemplate = await SynF1StdFixture.createStandard(stdDir);
    await service.migrate(
      MigrationConfig(
        vaultDir: stdDir,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: migratedStdTemplate.deviceId,
        clock: () => SynF1StdFixture.t0Utc,
        tzOffsetMinutes: 480,
      ),
    );

    final androidDir = Directory(p.join(templateRoot.path, 'migrated_android'));
    migratedAndroidTemplate = await SynF1StdFixture.createStandard(
      androidDir,
      androidCoRooted: true,
    );
    await service.migrate(
      MigrationConfig(
        vaultDir: androidDir,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: migratedAndroidTemplate.deviceId,
        clock: () => SynF1StdFixture.t0Utc,
        tzOffsetMinutes: 480,
        isAndroidCoRooted: true,
      ),
    );
  });

  tearDownAll(() async {
    if (await templateRoot.exists()) {
      await templateRoot.delete(recursive: true);
    }
  });

  Future<Directory> createTempDir(String prefix) =>
      Directory.systemTemp.createTemp(prefix);

  group('30-day rollback 5 hard gates, lossless delta preservation, R-01..R-08 & legacy cleanup', () {
    test('enforces all 5 rollback hard gates (device, 30d, format2_sync_occurred, archive, idle/drafts)', () async {
      final dir = await createTempDir('blink_mig_gates_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final fixture = migratedStdTemplate.cloneTo(dir);

      // All 5 gates pass right after migration.
      final ok = await service.checkRollbackEligibility(
        vaultDir: dir,
        localDeviceId: fixture.deviceId,
        nowUtc: SynF1StdFixture.t0Utc.add(const Duration(days: 5)),
      );
      expect(ok.eligible, isTrue);

      // Gate 1: different device rejected.
      final wrongDev = await service.checkRollbackEligibility(
        vaultDir: dir,
        localDeviceId: '019392a0-0000-7000-8000-999999999999',
        nowUtc: SynF1StdFixture.t0Utc.add(const Duration(days: 1)),
      );
      expect(wrongDev.eligible, isFalse);
      expect(
        wrongDev.failedGates.map((g) => g.gate),
        contains(RollbackGate.stateAndDevice),
      );

      // Gate 2: day 31 rejected.
      final expired = await service.checkRollbackEligibility(
        vaultDir: dir,
        localDeviceId: fixture.deviceId,
        nowUtc: SynF1StdFixture.t0Utc.add(const Duration(days: 31)),
      );
      expect(expired.eligible, isFalse);
      expect(
        expired.failedGates.map((g) => g.gate),
        contains(RollbackGate.within30Days),
      );

      // Gate 5: exclusiveIdle == false rejected.
      final notIdle = await service.checkRollbackEligibility(
        vaultDir: dir,
        localDeviceId: fixture.deviceId,
        nowUtc: SynF1StdFixture.t0Utc.add(const Duration(days: 1)),
        exclusiveIdle: false,
      );
      expect(notIdle.eligible, isFalse);
      expect(
        notIdle.failedGates.map((g) => g.gate),
        contains(RollbackGate.exclusiveIdle),
      );

      // Gate 3: marking `format2_sync_occurred = '1'` permanently locks rollback!
      final vault = await FileVault.open(
        FileVaultConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: fixture.deviceId,
        ),
      );
      final sync = FileSyncEngine(vault: vault);
      sync.markFormat2SyncOccurred(atUtc: SynF1StdFixture.t0Utc);
      await sync.dispose();
      await vault.close();

      final syncedCheck = await service.checkRollbackEligibility(
        vaultDir: dir,
        localDeviceId: fixture.deviceId,
        nowUtc: SynF1StdFixture.t0Utc.add(const Duration(days: 1)),
      );
      expect(syncedCheck.eligible, isFalse);
      expect(
        syncedCheck.failedGates.map((g) => g.gate),
        contains(RollbackGate.noFormat2Sync),
      );

      await expectLater(
        () => service.rollbackMigration(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          confirmed: true,
          clock: () => SynF1StdFixture.t0Utc.add(const Duration(days: 1)),
        ),
        throwsA(isA<BlinkException>()),
      );

      // Gate 4 + cleanupLegacyArchive(confirmed: true)
      await expectLater(
        () => service.cleanupLegacyArchive(vaultDir: dir, confirmed: false),
        throwsA(isA<BlinkException>()),
      );
      final cleanup = await service.cleanupLegacyArchive(
        vaultDir: dir,
        confirmed: true,
      );
      expect(cleanup.removed, isTrue);
      expect(cleanup.reclaimedBytes, greaterThan(0));
      expect(
        Directory(p.join(dir.path, '.blink', 'legacy')).existsSync(),
        isFalse,
      );

      final afterCleanupCheck = await service.checkRollbackEligibility(
        vaultDir: dir,
        localDeviceId: fixture.deviceId,
        nowUtc: SynF1StdFixture.t0Utc.add(const Duration(days: 1)),
      );
      expect(
        afterCleanupCheck.failedGates.map((g) => g.gate),
        contains(RollbackGate.archiveIntact),
      );
    });

    test('rollback preserves modified MD, new private MD, new binary, and preexisting root files losslessly', () async {
      final dir = await createTempDir('blink_mig_rb_ok_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final fixture = migratedStdTemplate.cloneTo(dir);

      // Post-migration user mutations:
      // 1) Modify migrated normal note
      final alphaFile = File(p.join(dir.path, '笔记', 'Project Alpha.md'));
      await alphaFile.writeAsString('${alphaFile.readAsStringSync()}\n迁移后补充段落');
      // 2) Create a new post-migration private note inside a `.blink-private` folder
      final secretDir = Directory(p.join(dir.path, '私密草稿夹'));
      await secretDir.create(recursive: true);
      await File(p.join(secretDir.path, '.blink-private')).writeAsString('');
      await File(p.join(secretDir.path, '绝密新想法.md'))
          .writeAsString('# 绝密新想法\n绝密正文绝不能泄露到正常搜索');
      // 3) Create a new post-migration binary file
      final newBin = File(p.join(dir.path, '资料', '新图.png'));
      await newBin.parent.create(recursive: true);
      await newBin.writeAsBytes(const <int>[0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);

      final rollbackTime = SynF1StdFixture.t0Utc.add(const Duration(days: 3));
      final rb = await service.rollbackMigration(
        vaultDir: dir,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: fixture.deviceId,
        confirmed: true,
        clock: () => rollbackTime,
      );

      expect(rb.importedDeltaMarkdownCount, 2);
      expect(rb.movedDeltaBinaryCount, 1);
      expect(rb.deltaDirRelPath, '迁移后新增文件 2026-12-08');
      expect(
        File(p.join(dir.path, rb.deltaDirRelPath!, '资料', '新图.png'))
            .existsSync(),
        isTrue,
      );
      // Pre-existing root user files STILL intact!
      expect(
        File(p.join(dir.path, '笔记', '同名笔记.md')).readAsStringSync(),
        contains('绝不能被覆盖'),
      );
      expect(
        File(p.join(dir.path, '自定义', '原有外部文件.txt')).readAsStringSync(),
        'preexisting external user file',
      );
      // Migrated log archived to `.blink/migration-history/`
      expect(MigrationLogStore.logFile(dir).existsSync(), isFalse);
      expect(
        File(p.joinAll(<String>[dir.path, ...rb.archivedLogRelPath.split('/')]))
            .existsSync(),
        isTrue,
      );

      // Re-open restored format 1 vault via `VaultManager` and verify!
      final vm = await VaultManager.open(
        VaultConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          enableMirrorExporter: false,
        ),
      );
      addTearDown(vm.checkpointAndClose);

      expect(vm.metadata.formatVersion, 1);
      // Original `diaryCaseA` untouched
      final origAlpha = await vm.raw.getEntryById(fixture.ids.diaryCaseA);
      expect(origAlpha!.bodyMd, '# Project Alpha\nUpper case title');
      // Imported post-migration notes exist with `[迁移后版本 · ...]`
      final allEntries = await vm.raw.listEntries(const EntryQuery(limit: 100));
      final importedAlpha = allEntries.firstWhere(
        (e) => e.bodyMd.contains('[迁移后版本 · 笔记/Project Alpha.md]'),
      );
      expect(importedAlpha.bodyMd, contains('迁移后补充段落'));
      final importedSecret = allEntries.firstWhere(
        (e) => e.bodyMd.contains('[迁移后版本 · 私密草稿夹/绝密新想法.md]'),
      );
      expect(importedSecret.privacyLevel, PrivacyLevel.private);
      // Private imported note MUST NOT leak into normal FTS search!
      final normalSearch = await vm.search.search(
        '绝密正文绝不能泄露',
        scope: PrivacyScope.normalOnly,
      );
      expect(normalSearch, isEmpty);
    });

    test('R-01 crash before rolling_back cleans staging and keeps format 2 running', () async {
      final dir = await createTempDir('blink_mig_r01_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final fixture = migratedStdTemplate.cloneTo(dir);

      await expectLater(
        () => service.rollbackMigration(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          confirmed: true,
          clock: () => SynF1StdFixture.t0Utc.add(const Duration(days: 1)),
          faultHook: (cp) {
            if (cp == 'R-01') throw const _SimulatedCrash('R-01');
          },
        ),
        throwsA(isA<_SimulatedCrash>()),
      );

      expect(MigrationLogStore.probePhaseSync(dir), MigrationPhase.done);
      final recovery = await service.recoverInterruptedMigration(
        vaultDir: dir,
        expectedChannel: BlinkChannel.blinkDev,
        clock: () => SynF1StdFixture.t0Utc.add(const Duration(days: 1)),
      );
      expect(
        recovery.outcome,
        MigrationRecoveryOutcome.cleanedStaleRollbackStaging,
      );
      expect(MigrationLogStore.rollbackStagingDir(dir).existsSync(), isFalse);
      final vault = await FileVault.open(
        FileVaultConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: fixture.deviceId,
        ),
      );
      expect(vault.index.activeCount(), 29);
      await vault.close();
    });

    for (final checkpoint in const <String>[
      'R-02',
      'R-03',
      'R-04',
      'R-05',
      'R-06',
      'R-07',
      'R-08',
    ]) {
      test(
        '$checkpoint rollback crash rolls forward idempotently to format 1',
        () async {
          final dir = await createTempDir(
            'blink_mig_${checkpoint.toLowerCase()}_',
          );
          addTearDown(() async {
            if (await dir.exists()) {
              await dir.delete(recursive: true);
            }
          });

          final fixture =
              (checkpoint == 'R-05'
                      ? migratedAndroidTemplate
                      : migratedStdTemplate)
                  .cloneTo(dir);

          // Add 3 post-migration MD files and 2 post-migration binaries so R-03/R-04/R-06 hit mid-batch!
          for (var i = 1; i <= 3; i++) {
            await File(p.join(dir.path, '笔记', '回滚新增_$i.md'))
                .writeAsString('# 回滚新增 $i\n正文 $i');
          }
          for (var i = 1; i <= 2; i++) {
            await File(p.join(dir.path, '附件', '新二进制_$i.bin'))
                .writeAsBytes(<int>[10, 20, i]);
          }

          final targetHook = checkpoint == 'R-08' ? 'R-05' : checkpoint;
          await expectLater(
            () => service.rollbackMigration(
              vaultDir: dir,
              expectedChannel: BlinkChannel.blinkDev,
              localDeviceId: fixture.deviceId,
              confirmed: true,
              clock: () => SynF1StdFixture.t0Utc.add(const Duration(days: 29)),
              faultHook: (cp) {
                if (cp == targetHook) throw _SimulatedCrash(cp);
              },
            ),
            throwsA(isA<_SimulatedCrash>()),
          );

          expect(
            MigrationLogStore.probePhaseSync(dir),
            MigrationPhase.rollingBack,
          );

          // R-08: Advance clock PAST 30-day deadline (day 45) — recovery MUST still finish!
          final recoveryClock = checkpoint == 'R-08'
              ? () => SynF1StdFixture.t0Utc.add(const Duration(days: 45))
              : () => SynF1StdFixture.t0Utc.add(const Duration(days: 29));

          final recovery = await service.recoverInterruptedMigration(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            clock: recoveryClock,
          );
          expect(
            recovery.outcome,
            MigrationRecoveryOutcome.rolledForwardRollbackToFormat1,
          );
          expect(MigrationLogStore.logFile(dir).existsSync(), isFalse);

          // Open restored format 1 vault and verify exact zero-duplicate import of all 3 delta notes!
          final vm = await VaultManager.open(
            VaultConfig(
              vaultDir: dir,
              expectedChannel: BlinkChannel.blinkDev,
              enableMirrorExporter: false,
            ),
          );
          addTearDown(vm.checkpointAndClose);

          final entries = await vm.raw.listEntries(
            const EntryQuery(limit: 200),
          );
          final imported = entries
              .where((e) => e.bodyMd.contains('[迁移后版本 · 笔记/回滚新增_'))
              .toList();
          expect(
            imported.length,
            3,
          ); // Zero duplicates even after R-06 mid-import crash!
          // Both new binaries preserved
          final deltaDir = Directory(p.join(dir.path, '迁移后新增文件 2027-01-03'));
          expect(
            File(p.join(deltaDir.path, '附件', '新二进制_1.bin')).existsSync(),
            isTrue,
          );
          expect(
            File(p.join(deltaDir.path, '附件', '新二进制_2.bin')).existsSync(),
            isTrue,
          );
          // Pre-existing root file untouched!
          expect(
            File(p.join(dir.path, '自定义', '原有外部文件.txt')).existsSync(),
            isTrue,
          );
        },
      );
    }
  });
}
