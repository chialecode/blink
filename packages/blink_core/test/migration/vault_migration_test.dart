@Tags(<String>['migration', 'slow'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'syn_f1_std_fixture.dart';

void main() {
  const service = VaultMigrationService();

  late Directory templateRoot;
  late SynF1StdFixture stdTemplate;

  setUpAll(() async {
    templateRoot = await Directory.systemTemp.createTemp('blink_mig_std_tpl_');
    stdTemplate = await SynF1StdFixture.createStandard(
      Directory(p.join(templateRoot.path, 'std')),
    );
  });

  tearDownAll(() async {
    if (await templateRoot.exists()) {
      await templateRoot.delete(recursive: true);
    }
  });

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

        final fixture = stdTemplate.cloneTo(dir);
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

      final fixture = stdTemplate.cloneTo(dir);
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

        final fixture = stdTemplate.cloneTo(dir);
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
}
