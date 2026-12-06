@Tags(<String>['migration', 'slow'])
library;

import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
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
  late SynF1StdFixture migratedStdTemplate;
  late String migratedSnapshotRelPath;

  setUpAll(() async {
    templateRoot = await Directory.systemTemp.createTemp(
      'blink_mig_regressions_tpl_',
    );

    final stdDir = Directory(p.join(templateRoot.path, 'std'));
    stdTemplate = await SynF1StdFixture.createStandard(stdDir);

    final migratedDir = Directory(p.join(templateRoot.path, 'migrated_std'));
    migratedStdTemplate = stdTemplate.cloneTo(migratedDir);
    final migResult = await service.migrate(
      MigrationConfig(
        vaultDir: migratedDir,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: migratedStdTemplate.deviceId,
        clock: () => SynF1StdFixture.t0Utc,
        tzOffsetMinutes: 480,
      ),
    );
    migratedSnapshotRelPath = migResult.log.backup.snapshotDbRelPath;
  });

  tearDownAll(() async {
    if (await templateRoot.exists()) {
      await templateRoot.delete(recursive: true);
    }
  });

  Future<Directory> createTempDir(String prefix) =>
      Directory.systemTemp.createTemp(prefix);

  group(
    'Independent review regression coverage (P0/P1 findings #1, #4, #6)',
    () {
      test('Finding #1A: rollback succeeds via verified VACUUM INTO snapshot when .blink/legacy/db is missing', () async {
        final dir = await createTempDir('blink_mig_rb_snap_fallback_');
        addTearDown(() async {
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        });

        final fixture = migratedStdTemplate.cloneTo(dir);

        // Remove `.blink/legacy/db` while keeping the verified hot snapshot under `.blink/db/backups/`.
        final legacyDbDir = Directory(
          p.join(dir.path, '.blink', 'legacy', 'db'),
        );
        await legacyDbDir.delete(recursive: true);
        expect(legacyDbDir.existsSync(), isFalse);

        final eligibility = await service.checkRollbackEligibility(
          vaultDir: dir,
          localDeviceId: fixture.deviceId,
          nowUtc: SynF1StdFixture.t0Utc.add(const Duration(days: 2)),
        );
        expect(eligibility.eligible, isTrue);
        expect(
          eligibility.gates
              .firstWhere((g) => g.gate == RollbackGate.archiveIntact)
              .passed,
          isTrue,
        );

        final rbResult = await service.rollbackMigration(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          confirmed: true,
          clock: () => SynF1StdFixture.t0Utc.add(const Duration(days: 2)),
        );
        expect(
          rbResult.archivedLogRelPath,
          contains('.blink/migration-history/'),
        );
        expect(MigrationLogStore.logFile(dir).existsSync(), isFalse);

        // Restored format 1 vault opens cleanly with intact entries & FTS5.
        final vm = await VaultManager.open(
          VaultConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            enableMirrorExporter: false,
          ),
        );
        addTearDown(vm.checkpointAndClose);
        final entries = await vm.raw.listEntries(const EntryQuery(limit: 200));
        expect(entries.length, greaterThanOrEqualTo(20));
      });

      test('Finding #1B: Gate 4 rejects corrupt legacy/db when snapshot is missing and deletes zero files', () async {
        final dir = await createTempDir('blink_mig_rb_corrupt_gate4_');
        addTearDown(() async {
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        });

        final fixture = migratedStdTemplate.cloneTo(dir);

        // Corrupt `.blink/legacy/db/blink.db` AND delete the verified snapshot.
        final legacyDbFile = File(
          p.join(dir.path, '.blink', 'legacy', 'db', 'blink.db'),
        );
        await legacyDbFile.writeAsString('NOT_A_VALID_SQLITE_FILE');
        final snapFile = File(
          p.joinAll(<String>[dir.path, ...migratedSnapshotRelPath.split('/')]),
        );
        await snapFile.delete();

        final beforeSnapshot = SynF1StdFixture.snapshotDirectory(dir);
        final eligibility = await service.checkRollbackEligibility(
          vaultDir: dir,
          localDeviceId: fixture.deviceId,
          nowUtc: SynF1StdFixture.t0Utc.add(const Duration(days: 2)),
        );
        expect(eligibility.eligible, isFalse);
        expect(
          eligibility.gates
              .firstWhere((g) => g.gate == RollbackGate.archiveIntact)
              .passed,
          isFalse,
        );

        await expectLater(
          () => service.rollbackMigration(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            localDeviceId: fixture.deviceId,
            confirmed: true,
            clock: () => SynF1StdFixture.t0Utc.add(const Duration(days: 2)),
          ),
          throwsA(isA<BlinkException>()),
        );

        // Zero format 2 files deleted or altered!
        final afterSnapshot = SynF1StdFixture.snapshotDirectory(dir);
        expect(afterSnapshot, equals(beforeSnapshot));
        expect(MigrationLogStore.probePhaseSync(dir), MigrationPhase.done);
      });

      test('Finding #6: Gate 3 and Gate 5 fail-closed when .blink/db/blink.db is missing', () async {
        final dir = await createTempDir('blink_mig_rb_missing_maindb_');
        addTearDown(() async {
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        });

        final fixture = migratedStdTemplate.cloneTo(dir);

        final mainDb = File(p.join(dir.path, '.blink', 'db', 'blink.db'));
        await mainDb.delete();

        final eligibility = await service.checkRollbackEligibility(
          vaultDir: dir,
          localDeviceId: fixture.deviceId,
          nowUtc: SynF1StdFixture.t0Utc.add(const Duration(days: 1)),
        );
        expect(eligibility.eligible, isFalse);
        expect(
          eligibility.gates
              .firstWhere((g) => g.gate == RollbackGate.noFormat2Sync)
              .passed,
          isFalse,
        );
        expect(
          eligibility.gates
              .firstWhere((g) => g.gate == RollbackGate.exclusiveIdle)
              .passed,
          isFalse,
        );
      });

      test('Finding #4A: migrate() with default config blocks nested target vault & corrupt blob with zero disk mutations', () async {
        // Sub-case 1: Nested vault inside target folder (`笔记/vault.json`)
        final nestedDir = await createTempDir('blink_mig_nested_target_');
        addTearDown(() async {
          if (await nestedDir.exists()) {
            await nestedDir.delete(recursive: true);
          }
        });

        final nestedFixture = stdTemplate.cloneTo(nestedDir);
        final nestedMarker = File(p.join(nestedDir.path, '笔记', 'vault.json'));
        await nestedMarker.parent.create(recursive: true);
        await nestedMarker.writeAsString(
          FileVaultMetaStore.encode(
            FileVaultMeta(
              formatVersion: 2,
              schemaVersion: fileVaultSchemaVersion,
              vaultId: '019392a0-ffff-7000-8000-000000000001',
              channel: BlinkChannel.blinkDev,
              createdAtUtc: SynF1StdFixture.t0Utc,
            ),
          ),
        );
        final nestedBefore = SynF1StdFixture.snapshotDirectory(nestedDir);

        await expectLater(
          () => service.migrate(
            MigrationConfig(
              vaultDir: nestedDir,
              expectedChannel: BlinkChannel.blinkDev,
              localDeviceId: nestedFixture.deviceId,
              clock: () => SynF1StdFixture.t0Utc,
              tzOffsetMinutes: 480,
              // Intentionally omit `availableDiskBytesProvider` (default null).
            ),
          ),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.invalidArgument,
            ),
          ),
        );
        expect(
          SynF1StdFixture.snapshotDirectory(nestedDir),
          equals(nestedBefore),
        );

        // Sub-case 2: Corrupted blob on disk -> rejected BEFORE mutating source DB or drafts
        final corruptDir = await createTempDir('blink_mig_corrupt_preflight_');
        addTearDown(() async {
          if (await corruptDir.exists()) {
            await corruptDir.delete(recursive: true);
          }
        });

        final corruptFixture = await SynF1StdFixture.createStandard(
          corruptDir,
          corruptOneBlob: true,
        );
        final corruptBefore = SynF1StdFixture.snapshotDirectory(corruptDir);

        await expectLater(
          () => service.migrate(
            MigrationConfig(
              vaultDir: corruptDir,
              expectedChannel: BlinkChannel.blinkDev,
              localDeviceId: corruptFixture.deviceId,
              clock: () => SynF1StdFixture.t0Utc,
              tzOffsetMinutes: 480,
            ),
          ),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.diagnostics.any(
                (d) => d.code == MigrationDiagnosticCodes.blobHashMismatch,
              ),
              'has E_BLOB_HASH_MISMATCH',
              isTrue,
            ),
          ),
        );
        expect(
          SynF1StdFixture.snapshotDirectory(corruptDir),
          equals(corruptBefore),
        );
      });

      test('Finding #4B: Step 2 draft flush syncs format 1 raw_tasks, ai_bfm_links, privacy cascade and fts.db (C-01 & 0-delta rollback)', () async {
        for (final mode in const <String>['c01_abort', 'zero_delta_rollback']) {
          final dir = await createTempDir('blink_mig_draft_sync_${mode}_');
          addTearDown(() async {
            if (await dir.exists()) {
              await dir.delete(recursive: true);
            }
          });

          // Create a real format 1 vault via VaultManager so `index/fts.db`,
          // `raw_tasks`, `sync_oplog`, and `outbox_ops` are populated.
          final vm0 = await VaultManager.open(
            VaultConfig(
              vaultDir: dir,
              expectedChannel: BlinkChannel.blinkDev,
              enableMirrorExporter: false,
            ),
          );
          final normalEntry = await vm0.raw.createEntry(
            bodyMd: '# 普通初稿\n旧正文令牌NORMAL_ALPHA\n- [ ] 旧任务',
            entryKind: EntryKind.diary,
          );
          final deviceId = vm0.localDeviceId;
          await vm0.checkpointAndClose();

          // Insert an unsaved `editor_drafts` row newer than `normalEntry` that
          // promotes `normalEntry` to `#private` with a new task.
          final draftDb = sqlite3.open(p.join(dir.path, 'db', 'blink.db'));
          try {
            draftDb.execute(
              'INSERT INTO editor_drafts '
              '(draft_key, body_md, entry_kind, privacy_locked, image_blob_sha256s, updated_at) '
              "VALUES (?, ?, 'diary', 1, '[]', ?)",
              <Object?>[
                'entry:${normalEntry.id}',
                '# 普通初稿\n#private\n新私密正文令牌SECRET_BETA\n- [ ] 草稿私密新待办',
                normalEntry.updatedAtUtc
                    .add(const Duration(seconds: 5))
                    .toIso8601String(),
              ],
            );
          } finally {
            draftDb.close();
          }

          if (mode == 'c01_abort') {
            await expectLater(
              () => service.migrate(
                MigrationConfig(
                  vaultDir: dir,
                  expectedChannel: BlinkChannel.blinkDev,
                  localDeviceId: deviceId,
                  clock: () => SynF1StdFixture.t0Utc,
                  tzOffsetMinutes: 480,
                  faultHook: (cp) {
                    if (cp == 'C-01') throw const _SimulatedCrash('C-01');
                  },
                ),
              ),
              throwsA(isA<_SimulatedCrash>()),
            );
            final recovery = await service.recoverInterruptedMigration(
              vaultDir: dir,
              expectedChannel: BlinkChannel.blinkDev,
              clock: () => SynF1StdFixture.t0Utc,
            );
            expect(
              recovery.outcome,
              MigrationRecoveryOutcome.abortedBuildingRestoredFormat1,
            );
          } else {
            await service.migrate(
              MigrationConfig(
                vaultDir: dir,
                expectedChannel: BlinkChannel.blinkDev,
                localDeviceId: deviceId,
                clock: () => SynF1StdFixture.t0Utc,
                tzOffsetMinutes: 480,
              ),
            );
            // Zero-delta rollback (no post-migration edits).
            await service.rollbackMigration(
              vaultDir: dir,
              expectedChannel: BlinkChannel.blinkDev,
              localDeviceId: deviceId,
              confirmed: true,
              clock: () => SynF1StdFixture.t0Utc.add(const Duration(hours: 2)),
            );
          }

          // Re-open format 1 vault and verify `fts_normal` zero-leakage (`INV-03`),
          // `raw_tasks`, `sync_oplog`/`outbox_ops` privacy cascade, and `fts_private` hits!
          final vm1 = await VaultManager.open(
            VaultConfig(
              vaultDir: dir,
              expectedChannel: BlinkChannel.blinkDev,
              enableMirrorExporter: false,
            ),
          );
          addTearDown(vm1.checkpointAndClose);

          final normalHitsOld = await vm1.search.search(
            'NORMAL_ALPHA',
            scope: PrivacyScope.normalOnly,
          );
          final normalHitsNew = await vm1.search.search(
            'SECRET_BETA',
            scope: PrivacyScope.normalOnly,
          );
          final normalTaskHits = await vm1.search.search(
            '草稿私密新待办',
            scope: PrivacyScope.normalOnly,
          );
          expect(normalHitsOld, isEmpty);
          expect(normalHitsNew, isEmpty);
          expect(normalTaskHits, isEmpty);

          final privateHits = await vm1.search.search(
            'SECRET_BETA',
            scope: PrivacyScope.localWithPrivate,
          );
          expect(privateHits.any((h) => h.docId == normalEntry.id), isTrue);

          final privateTaskHits = await vm1.search.search(
            '草稿私密新待办',
            scope: PrivacyScope.localWithPrivate,
          );
          expect(privateTaskHits, isNotEmpty);

          await vm1.checkpointAndClose();

          final checkDb = sqlite3.open(
            p.join(dir.path, 'db', 'blink.db'),
            mode: OpenMode.readOnly,
          );
          try {
            final leakedOplog = checkDb.select(
              'SELECT COUNT(*) AS c FROM sync_oplog '
              "WHERE entity_id = ? AND privacy_level != 'private'",
              <Object?>[normalEntry.id],
            );
            expect(leakedOplog.single['c'], 0);
            final leakedOutbox = checkDb.select(
              'SELECT COUNT(*) AS c FROM outbox_ops '
              "WHERE entity_id = ? AND privacy_level != 'private'",
              <Object?>[normalEntry.id],
            );
            expect(leakedOutbox.single['c'], 0);
          } finally {
            checkDb.close();
          }
        }
      });
    },
  );
}
