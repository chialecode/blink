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
  late SynF1StdFixture stdTemplate;
  late SynF1StdFixture androidTemplate;

  setUpAll(() async {
    templateRoot = await Directory.systemTemp.createTemp(
      'blink_mig_crash_tpl_',
    );
    stdTemplate = await SynF1StdFixture.createStandard(
      Directory(p.join(templateRoot.path, 'std')),
    );
    androidTemplate = await SynF1StdFixture.createStandard(
      Directory(p.join(templateRoot.path, 'android')),
      androidCoRooted: true,
    );
  });

  tearDownAll(() async {
    if (await templateRoot.exists()) {
      await templateRoot.delete(recursive: true);
    }
  });

  Future<Directory> createTempDir(String prefix) =>
      Directory.systemTemp.createTemp(prefix);

  group('C-01..C-10 commit crash injection & idempotent roll-forward matrix', () {
    test(
      'C-01 crash during building cleans staging and keeps format 1 untouched',
      () async {
        final dir = await createTempDir('blink_mig_c01_');
        addTearDown(() async {
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        });

        final fixture = stdTemplate.cloneTo(dir);
        await expectLater(
          () => service.migrate(
            MigrationConfig(
              vaultDir: dir,
              expectedChannel: BlinkChannel.blinkDev,
              localDeviceId: fixture.deviceId,
              clock: () => SynF1StdFixture.t0Utc,
              tzOffsetMinutes: 480,
              faultHook: (cp) {
                if (cp == 'C-01') {
                  throw const _SimulatedCrash('C-01');
                }
              },
            ),
          ),
          throwsA(isA<_SimulatedCrash>()),
        );

        expect(MigrationLogStore.probePhaseSync(dir), MigrationPhase.building);

        final recovery = await service.recoverInterruptedMigration(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          clock: () => SynF1StdFixture.t0Utc,
        );
        expect(
          recovery.outcome,
          MigrationRecoveryOutcome.abortedBuildingRestoredFormat1,
        );
        expect(MigrationLogStore.migratingDir(dir).existsSync(), isFalse);
        expect(MigrationLogStore.logFile(dir).existsSync(), isFalse);

        // Original format 1 vault still opens cleanly!
        final vm = await VaultManager.open(
          VaultConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            enableMirrorExporter: false,
          ),
        );
        await vm.checkpointAndClose();
      },
    );

    for (final checkpoint in const <String>[
      'C-02',
      'C-03',
      'C-04',
      'C-05',
      'C-06',
      'C-07',
      'C-08',
      'C-09',
    ]) {
      test(
        '$checkpoint crash rolls forward idempotently to complete format 2',
        () async {
          final dir = await createTempDir(
            'blink_mig_${checkpoint.toLowerCase()}_',
          );
          addTearDown(() async {
            if (await dir.exists()) {
              await dir.delete(recursive: true);
            }
          });

          final isAndroid = checkpoint == 'C-05';
          final fixture = (isAndroid ? androidTemplate : stdTemplate).cloneTo(
            dir,
          );

          await expectLater(
            () => service.migrate(
              MigrationConfig(
                vaultDir: dir,
                expectedChannel: BlinkChannel.blinkDev,
                localDeviceId: fixture.deviceId,
                clock: () => SynF1StdFixture.t0Utc,
                tzOffsetMinutes: 480,
                isAndroidCoRooted: isAndroid,
                faultHook: (cp) {
                  if (cp == checkpoint) {
                    throw _SimulatedCrash(checkpoint);
                  }
                },
              ),
            ),
            throwsA(isA<_SimulatedCrash>()),
          );

          expect(
            MigrationLogStore.probePhaseSync(dir),
            MigrationPhase.committing,
          );

          // At C-03..C-09, `vault.json` is already format 2: old VaultManager MUST refuse with zeroDiff!
          if (checkpoint != 'C-02') {
            final beforeOld = SynF1StdFixture.snapshotDirectory(dir);
            await expectLater(
              () => VaultManager.open(
                VaultConfig(
                  vaultDir: dir,
                  expectedChannel: BlinkChannel.blinkDev,
                  enableMirrorExporter: false,
                ),
              ),
              throwsA(
                isA<BlinkException>().having(
                  (e) => e.code,
                  'code',
                  BlinkErrorCode.protocolMismatch,
                ),
              ),
            );
            expect(SynF1StdFixture.snapshotDirectory(dir), equals(beforeOld));
          }

          // At C-08, both src & dst exist; corrupt dst to simulate half-written
          // copy and verify idempotent replay repairs dst from verified src!
          if (checkpoint == 'C-08') {
            final log = (await MigrationLogStore.read(dir))!;
            final firstMove = log.ops.firstWhere(
              (o) => o.kind == MigrationOpKind.moveFile,
            );
            final srcFile = File(
              p.joinAll(<String>[dir.path, ...firstMove.src.split('/')]),
            );
            final dstFile = File(
              p.joinAll(<String>[dir.path, ...firstMove.dst.split('/')]),
            );
            expect(srcFile.existsSync(), isTrue);
            expect(dstFile.existsSync(), isTrue);
            await dstFile.writeAsString('truncated-corrupt-half-write');
          }

          final recovery = await service.recoverInterruptedMigration(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            clock: () => SynF1StdFixture.t0Utc,
          );
          expect(
            recovery.outcome,
            MigrationRecoveryOutcome.rolledForwardToFormat2,
          );
          expect(MigrationLogStore.probePhaseSync(dir), MigrationPhase.done);
          expect(MigrationLogStore.migratingDir(dir).existsSync(), isFalse);

          // Verify recovered format 2 vault opens cleanly with exact expected count.
          final vault = await FileVault.open(
            FileVaultConfig(
              vaultDir: dir,
              expectedChannel: BlinkChannel.blinkDev,
              deviceId: fixture.deviceId,
            ),
          );
          expect(
            vault.index.activeCount(),
            29,
          ); // 24 active md + 5 active blobs
          await vault.close();
        },
      );
    }

    test('C-10 multi-crash (crash at C-04, recovery crashes at C-07, second recovery converges)', () async {
      final dir = await createTempDir('blink_mig_c10_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final fixture = stdTemplate.cloneTo(dir);
      await expectLater(
        () => service.migrate(
          MigrationConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            localDeviceId: fixture.deviceId,
            clock: () => SynF1StdFixture.t0Utc,
            tzOffsetMinutes: 480,
            faultHook: (cp) {
              if (cp == 'C-04') throw const _SimulatedCrash('C-04');
            },
          ),
        ),
        throwsA(isA<_SimulatedCrash>()),
      );

      await expectLater(
        () => service.recoverInterruptedMigration(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          clock: () => SynF1StdFixture.t0Utc,
          faultHook: (cp) {
            if (cp == 'C-07') throw const _SimulatedCrash('C-07');
          },
        ),
        throwsA(isA<_SimulatedCrash>()),
      );

      final finalRecovery = await service.recoverInterruptedMigration(
        vaultDir: dir,
        expectedChannel: BlinkChannel.blinkDev,
        clock: () => SynF1StdFixture.t0Utc,
      );
      expect(
        finalRecovery.outcome,
        MigrationRecoveryOutcome.rolledForwardToFormat2,
      );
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
  });
}
