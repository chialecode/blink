import 'dart:convert';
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

  Future<Directory> createTempDir(String prefix) =>
      Directory.systemTemp.createTemp(prefix);

  group('SYN-F1-STD dryRun rehearsal & zero disk mutations', () {
    test(
      'dryRun inspects all 12 categories with strictly zero disk diff',
      () async {
        final dir = await createTempDir('blink_mig_dry_');
        addTearDown(() async {
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        });

        final fixture = await SynF1StdFixture.createStandard(dir);
        final beforeSnapshot = SynF1StdFixture.snapshotDirectory(dir);

        final report = await service.dryRun(
          MigrationConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            localDeviceId: fixture.deviceId,
            clock: () => SynF1StdFixture.t0Utc,
            tzOffsetMinutes: 480,
          ),
        );

        final afterSnapshot = SynF1StdFixture.snapshotDirectory(dir);
        expect(afterSnapshot, equals(beforeSnapshot));

        expect(report.canProceed, isTrue);
        expect(report.vaultId, fixture.vaultId);
        expect(report.fromFormat, 1);
        expect(report.fromSchemaVersion, 2);
        // 7 memos + inbox draft + orphan draft = 9 memos
        expect(report.memoCount, 9);
        // 10 active diaries + 4 private diaries = 14 notes
        expect(report.noteCount, 14);
        // 1 open sync_conflicts local copy
        expect(report.conflictCopyCount, 1);
        // 2 trashed entries + 1 trash-only blob
        expect(report.trashedEntryCount, 2);
        expect(report.trashedAttachmentCount, 1);
        // 5 active blobs (shared, audio, photo, orphan, custom)
        expect(report.attachmentCount, 5);
        // 1 missing blob on disk
        expect(report.missingBlobCount, 1);
        // 1 unreferenced orphan PDF materialized and surfaced in `unreferencedBlobPaths`
        expect(report.unreferencedBlobCount, 1);
        expect(report.unreferencedBlobPaths.single, endsWith('.pdf'));
        expect(report.pendingOutboxCount, 1);
        // privNoTag, privOnlyInFence, privUnclosedFence, orphan private draft, trashedPrivateDiary
        expect(report.privateTagAppendCount, 5);
        expect(report.linksRewrittenCount, greaterThanOrEqualTo(4));
        expect(report.brokenOrTrashedLinkCount, greaterThanOrEqualTo(2));
        expect(report.renames, isNotEmpty);
        expect(report.rewrites, isNotEmpty);
        expect(
          report.warnings.map((w) => w.code),
          containsAll(<String>[
            MigrationDiagnosticCodes.missingBlobFile,
            MigrationDiagnosticCodes.unreferencedBlob,
            MigrationDiagnosticCodes.pendingOutboxOps,
            MigrationDiagnosticCodes.brokenOrTrashedLink,
            MigrationDiagnosticCodes.privateTagAppended,
            MigrationDiagnosticCodes.staleDraftDiscarded,
            MigrationDiagnosticCodes.orphanDraftRecovered,
          ]),
        );
      },
    );

    test('dryRun blocks on E_STORAGE_FULL and E_BLOB_HASH_MISMATCH', () async {
      final dir = await createTempDir('blink_mig_block_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final fixture = await SynF1StdFixture.createStandard(
        dir,
        corruptOneBlob: true,
      );

      final report = await service.dryRun(
        MigrationConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
          availableDiskBytesProvider: (_) async => 1024, // far below 64 MiB
        ),
      );

      expect(report.canProceed, isFalse);
      final blockingCodes = report.blockingIssues.map((w) => w.code).toSet();
      expect(
        blockingCodes,
        containsAll(<String>[
          MigrationDiagnosticCodes.storageFull,
          MigrationDiagnosticCodes.blobHashMismatch,
        ]),
      );
    });
  });

  group('SYN-F1-STD full migration, 6 fences, privacy & old-version guard', () {
    test('migrates all 12 categories, preserves tasks/privacy/history, and old VaultManager.open refuses with zeroDiff', () async {
      final dir = await createTempDir('blink_mig_full_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final fixture = await SynF1StdFixture.createStandard(dir);
      final stages = <MigrationProgressStage>[];

      final result = await service.migrate(
        MigrationConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          localDeviceName: 'Desktop-Primary',
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
        onProgress: (p) => stages.add(p.stage),
      );

      expect(
        stages,
        containsAll(<MigrationProgressStage>[
          MigrationProgressStage.flushingDrafts,
          MigrationProgressStage.backingUp,
          MigrationProgressStage.building,
          MigrationProgressStage.verifying,
          MigrationProgressStage.committing,
          MigrationProgressStage.done,
        ]),
      );

      expect(result.log.phase, MigrationPhase.done);
      expect(
        result.log.counts.activeEntries,
        24,
      ); // 9 memos + 14 notes + 1 conflict copy
      expect(result.log.counts.trashedEntries, 2);
      expect(result.log.counts.conflictCopies, 1);
      expect(result.log.counts.materializedBlobs, 6); // 5 active + 1 trash-only
      expect(result.log.counts.missingBlobs, 1);
      expect(
        result.log.counts.draftsFlushed,
        4,
      ); // inbox, diaryCaseB, privNoTag, orphan

      // Legacy dirs archived to `.blink/legacy/`, root clean of old format 1 dirs.
      expect(Directory(p.join(dir.path, 'db')).existsSync(), isFalse);
      expect(Directory(p.join(dir.path, 'blobs')).existsSync(), isFalse);
      expect(Directory(p.join(dir.path, 'mirror')).existsSync(), isFalse);
      expect(
        Directory(p.join(dir.path, '.blink', 'legacy', 'db')).existsSync(),
        isTrue,
      );
      expect(
        Directory(p.join(dir.path, '.blink', 'legacy', 'mirror')).existsSync(),
        isTrue,
      );

      // Pre-existing root user files untouched!
      expect(
        File(p.join(dir.path, '笔记', '同名笔记.md')).readAsStringSync(),
        contains('绝不能被覆盖'),
      );
      expect(
        File(p.join(dir.path, '自定义', '原有外部文件.txt')).readAsStringSync(),
        'preexisting external user file',
      );

      // R1 old-version refusal check: format 1 `VaultManager.open()` MUST throw
      // `protocolMismatch` with `zeroDiff == true`!
      final beforeOldOpen = SynF1StdFixture.snapshotDirectory(dir);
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
      final afterOldOpen = SynF1StdFixture.snapshotDirectory(dir);
      expect(afterOldOpen, equals(beforeOldOpen));

      // Open migrated vault with format 2 `FileVault` and inspect all invariants.
      final vault = await FileVault.open(
        FileVaultConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
        ),
      );
      addTearDown(vault.close);

      final sync = FileSyncEngine(vault: vault);
      addTearDown(sync.dispose);

      // 1. Same-second memos & timezone bucketing (+08:00 puts 2025-12-31T20:30Z into 2026/01)
      final crossYearMatch = sync.findByLegacyEntryId(
        fixture.ids.memoCrossYear,
      );
      expect(crossYearMatch, isNotNull);
      expect(
        crossYearMatch!.file.relPath,
        startsWith('小记/2026/01/2026-01-01 043000'),
      );
      expect(crossYearMatch.migrationBaseSha256, isNotNull);
      expect(
        crossYearMatch.migrationBaseSha256,
        crossYearMatch.file.contentSha256,
      );

      // Explicit +09:00 created_at preserved verbatim
      final explicitOffsetMatch = sync.findByLegacyEntryId(
        fixture.ids.memoExplicitOffset,
      );
      expect(
        explicitOffsetMatch!.file.createdAt,
        '2026-12-04T10:15:00.000+09:00',
      );

      // Dual-referenced shared PNG in memoSameSecB MUST NOT duplicate-append embed!
      final memoB = sync.findByLegacyEntryId(fixture.ids.memoSameSecB)!.file;
      final memoBContent = vault.layout
          .fileOf(memoB.osRelPath)
          .readAsStringSync();
      final sha8 = fixture.blobShas.sharedPng.substring(0, 8);
      expect(RegExp(sha8).allMatches(memoBContent).length, 1);

      // 2. Windows reserved names sanitized (`_CON.md`, `_aux.txt.md`) & blank fallback (`未命名笔记.md`)
      expect(
        sync.findByLegacyEntryId(fixture.ids.diaryReservedCon)!.file.relPath,
        '笔记/_CON.md',
      );
      expect(
        sync.findByLegacyEntryId(fixture.ids.diaryReservedAux)!.file.relPath,
        '笔记/_aux.txt.md',
      );
      expect(
        sync.findByLegacyEntryId(fixture.ids.diaryBlank)!.file.relPath,
        '笔记/未命名笔记.md',
      );

      // Long title truncated safely within <= 120 UTF-8 bytes
      final longNote = sync
          .findByLegacyEntryId(fixture.ids.diaryLongTitle)!
          .file;
      final longStem = p.posix.basenameWithoutExtension(longNote.relPath);
      expect(utf8.encode(longStem).length, lessThanOrEqualTo(120));

      // Case-only difference notes deduped (`Project Alpha.md` & `project alpha (2).md`)
      final caseA = sync.findByLegacyEntryId(fixture.ids.diaryCaseA)!.file;
      final caseB = sync.findByLegacyEntryId(fixture.ids.diaryCaseB)!.file;
      expect(caseA.relPath, '笔记/Project Alpha.md');
      expect(caseB.relPath, '笔记/project alpha (2).md');
      // Draft updated `diaryCaseB`
      expect(
        vault.layout.fileOf(caseB.osRelPath).readAsStringSync(),
        contains('草稿更新后的正文'),
      );

      // 3. `#private` 4 boundary cases & `privacy_locked = 2` draft latch
      for (final privId in <String>[
        fixture.ids.privAlreadyTagged,
        fixture.ids.privNoTag,
        fixture.ids.privOnlyInFence,
        fixture.ids.privUnclosedFence,
      ]) {
        final f = sync.findByLegacyEntryId(privId)!.file;
        expect(vault.privacy.getPrivacy(f.fileId).isPrivate, isTrue);
        final text = vault.layout.fileOf(f.osRelPath).readAsStringSync();
        expect(const BfmEngine().parse(text).hasPrivateToken, isTrue);
      }
      // Unclosed fence entry specifically prepended `#private` at top
      final unclosedFile = sync
          .findByLegacyEntryId(fixture.ids.privUnclosedFence)!
          .file;
      expect(
        vault.layout.fileOf(unclosedFile.osRelPath).readAsStringSync(),
        startsWith('#private\n\n'),
      );
      // Stale draft did NOT overwrite `privAlreadyTagged`
      final privTaggedFile = sync
          .findByLegacyEntryId(fixture.ids.privAlreadyTagged)!
          .file;
      expect(
        vault.layout.fileOf(privTaggedFile.osRelPath).readAsStringSync(),
        contains('秘密内容'),
      );
      // Shared PNG referenced by private note is marked `private`
      final sharedPngRow = vault.mainDatabase.select(
        'SELECT f.file_id, p.privacy_level FROM vault_files f '
        'LEFT JOIN file_privacy p ON p.file_id = f.file_id '
        'WHERE f.content_sha256 = ? AND f.deleted_at IS NULL',
        <Object?>[fixture.blobShas.sharedPng],
      );
      expect(sharedPngRow.length, 1);
      expect(sharedPngRow.first['privacy_level'], 'private');

      // 4. FTS5 normal-scope zero leakage (`INV-03`)
      final normalHits = await vault.search.search(
        '秘密内容',
        scope: PrivacyScope.normalOnly,
      );
      expect(normalHits, isEmpty);
      final localPrivHits = await vault.search.search(
        '秘密内容',
        scope: PrivacyScope.localWithPrivate,
      );
      expect(localPrivHits, isNotEmpty);

      // 5. Links rewritten outside code blocks, untouched inside code blocks,
      //    AI embed preserved, broken/trashed links left intact.
      final showcaseFile = sync
          .findByLegacyEntryId(fixture.ids.diaryLinksAndTasks)!
          .file;
      final showcaseText = vault.layout
          .fileOf(showcaseFile.osRelPath)
          .readAsStringSync();
      expect(showcaseText, contains('[[笔记/Project Alpha|Alpha笔记]]'));
      expect(
        showcaseText,
        contains('[[entry:${fixture.ids.trashedMemo}|已删小记]]'),
      );
      expect(
        showcaseText,
        contains('![[ai:019392a0-7777-7000-8000-777777777777|今日综述]]'),
      );
      expect(showcaseText, contains('`[[entry:${fixture.ids.diaryCaseA}]]`'));

      // 6. Task focus dates preserved in `file_task_plans`:
      //    - Duplicate line `- [ ] 核对数据` kept focus_date on occurrence_index = 1
      //    - Task containing rewritten link kept focus_date with post-rewrite text!
      final planRows = vault.mainDatabase.select(
        'SELECT normalized_text, occurrence_index, focus_date '
        'FROM file_task_plans WHERE file_id = ? ORDER BY focus_date ASC',
        <Object?>[showcaseFile.fileId],
      );
      expect(planRows.length, 2);
      expect(planRows[0]['normalized_text'], '核对数据');
      expect(planRows[0]['occurrence_index'], 1);
      expect(planRows[0]['focus_date'], '2026-12-05');
      expect(
        planRows[1]['normalized_text'],
        '检查 [[笔记/Project Alpha|Alpha]] 详情',
      );
      expect(planRows[1]['occurrence_index'], 0);
      expect(planRows[1]['focus_date'], '2026-12-06');

      // 7. Open conflict copy placed alongside `笔记/Project Alpha.md` & `sync_conflicts` remapped
      final copyMatch = sync
          .findByLegacyEntryId(fixture.ids.conflictCopyEntry)!
          .file;
      expect(
        copyMatch.relPath,
        startsWith('笔记/Project Alpha (冲突副本 Pixel-Phone '),
      );
      final openConflicts = await sync.listOpenConflicts();
      expect(openConflicts.length, 1);
      expect(openConflicts.first.entityType, FileSyncEntityTypes.vaultFile);
      expect(openConflicts.first.entityId, caseA.fileId);
      expect(openConflicts.first.localCopyId, copyMatch.fileId);

      // 8. `sync_devices` preserved verbatim
      final devices = vault.mainDatabase.select(
        'SELECT device_id, device_name FROM sync_devices',
      );
      expect(devices.length, 1);
      expect(devices.first['device_name'], 'Pixel-Phone');

      // 9. HistoryStore initial revision (`origin = migration`)
      final revs = vault.history.listRevisions(caseA.fileId);
      expect(revs.length, 1);
      expect(revs.first.origin, RevisionOrigin.migration);
      expect(revs.first.hasContent, isTrue);

      // 10. Trash items preserved with `origin = migration` (2 entries + 1 trash-only blob)
      final trashItems = vault.trash.listItems();
      expect(trashItems.length, 3);
      expect(
        trashItems.every((t) => t.origin == TrashOrigin.migration),
        isTrue,
      );
    });

    test(
      'negative timezone offset (-05:00) places cross-year memo into 2025/12',
      () async {
        final dir = await createTempDir('blink_mig_tz_');
        addTearDown(() async {
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        });

        final fixture = await SynF1StdFixture.createStandard(dir);
        await service.migrate(
          MigrationConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            localDeviceId: fixture.deviceId,
            clock: () => SynF1StdFixture.t0Utc,
            tzOffsetMinutes: -300, // UTC-05:00
          ),
        );

        final vault = await FileVault.open(
          FileVaultConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            deviceId: fixture.deviceId,
          ),
        );
        addTearDown(vault.close);

        final sync = FileSyncEngine(vault: vault);
        addTearDown(sync.dispose);
        final crossYear = sync
            .findByLegacyEntryId(fixture.ids.memoCrossYear)!
            .file;
        expect(crossYear.relPath, '小记/2025/12/2025-12-31 153000.md');
      },
    );

    test('SYN-F1-ANDROID co-rooted migration & rollback moves settings/ and run/ cleanly', () async {
      final dir = await createTempDir('blink_mig_android_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final fixture = await SynF1StdFixture.createStandard(
        dir,
        androidCoRooted: true,
      );

      await service.migrate(
        MigrationConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
          isAndroidCoRooted: true,
        ),
      );

      expect(Directory(p.join(dir.path, 'settings')).existsSync(), isFalse);
      expect(Directory(p.join(dir.path, 'run')).existsSync(), isFalse);
      expect(
        File(p.join(dir.path, '.blink', 'settings', 'desktop.json'))
            .existsSync(),
        isTrue,
      );
      expect(
        File(p.join(dir.path, '.blink', 'run', 'lifecycle.json')).existsSync(),
        isTrue,
      );
      expect(
        File(
          p.join(
            dir.path,
            '.blink',
            'legacy',
            'android_settings_backup',
            'settings',
            'desktop.json',
          ),
        ).existsSync(),
        isTrue,
      );

      // Rollback restores `settings/` and `run/` back to root!
      await service.rollbackMigration(
        vaultDir: dir,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: fixture.deviceId,
        confirmed: true,
        clock: () => SynF1StdFixture.t0Utc.add(const Duration(days: 2)),
      );

      expect(
        File(p.join(dir.path, 'settings', 'desktop.json')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(dir.path, 'run', 'lifecycle.json')).existsSync(),
        isTrue,
      );
      expect(
        Directory(p.join(dir.path, '.blink', 'settings')).existsSync(),
        isFalse,
      );
    });

    test('SYN-F1-SCHEMA-V1 variant migrates cleanly without sync_conflicts or v2 columns', () async {
      final dir = await createTempDir('blink_mig_v1_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final fixture = await SynF1StdFixture.createSchemaV1Variant(dir);
      final report = await service.dryRun(
        MigrationConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
      );
      expect(report.canProceed, isTrue);
      expect(report.fromSchemaVersion, 1);
      expect(report.noteCount, 1);

      final result = await service.migrate(
        MigrationConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
      );
      expect(result.log.fromSchemaVersion, 1);
      expect(
        File(p.join(dir.path, '笔记', 'Schema V1 笔记.md')).existsSync(),
        isTrue,
      );
    });
  });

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

        final fixture = await SynF1StdFixture.createStandard(dir);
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
          final fixture = await SynF1StdFixture.createStandard(
            dir,
            androidCoRooted: isAndroid,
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

      final fixture = await SynF1StdFixture.createStandard(dir);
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

  group('30-day rollback 5 hard gates, lossless delta preservation, R-01..R-08 & legacy cleanup', () {
    test('enforces all 5 rollback hard gates (device, 30d, format2_sync_occurred, archive, idle/drafts)', () async {
      final dir = await createTempDir('blink_mig_gates_');
      addTearDown(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });

      final fixture = await SynF1StdFixture.createStandard(dir);
      await service.migrate(
        MigrationConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
      );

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

      final fixture = await SynF1StdFixture.createStandard(dir);
      await service.migrate(
        MigrationConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
      );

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

      final fixture = await SynF1StdFixture.createStandard(dir);
      await service.migrate(
        MigrationConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
      );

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

          final fixture = await SynF1StdFixture.createStandard(
            dir,
            androidCoRooted: checkpoint == 'R-05',
          );
          await service.migrate(
            MigrationConfig(
              vaultDir: dir,
              expectedChannel: BlinkChannel.blinkDev,
              localDeviceId: fixture.deviceId,
              clock: () => SynF1StdFixture.t0Utc,
              tzOffsetMinutes: 480,
              isAndroidCoRooted: checkpoint == 'R-05',
            ),
          );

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

        final fixture = await SynF1StdFixture.createStandard(dir);
        await service.migrate(
          MigrationConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            localDeviceId: fixture.deviceId,
            clock: () => SynF1StdFixture.t0Utc,
            tzOffsetMinutes: 480,
          ),
        );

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

        final fixture = await SynF1StdFixture.createStandard(dir);
        final migResult = await service.migrate(
          MigrationConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            localDeviceId: fixture.deviceId,
            clock: () => SynF1StdFixture.t0Utc,
            tzOffsetMinutes: 480,
          ),
        );

        // Corrupt `.blink/legacy/db/blink.db` AND delete the verified snapshot.
        final legacyDbFile = File(
          p.join(dir.path, '.blink', 'legacy', 'db', 'blink.db'),
        );
        await legacyDbFile.writeAsString('NOT_A_VALID_SQLITE_FILE');
        final snapFile = File(
          p.joinAll(<String>[
            dir.path,
            ...migResult.log.backup.snapshotDbRelPath.split('/'),
          ]),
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

        final fixture = await SynF1StdFixture.createStandard(dir);
        await service.migrate(
          MigrationConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            localDeviceId: fixture.deviceId,
            clock: () => SynF1StdFixture.t0Utc,
            tzOffsetMinutes: 480,
          ),
        );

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

        final nestedFixture = await SynF1StdFixture.createStandard(nestedDir);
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
