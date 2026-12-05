import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'syn_f1_std_fixture.dart';

void main() {
  const migrationService = VaultMigrationService();
  const converter = LegacyOutboxConverter();

  test('LegacyOutboxConverter converts offline create/fast-forward/conflict/delete/task_plan without losing edits', () async {
    final vaultDir = await Directory.systemTemp.createTemp(
      'blink_outbox_conv_',
    );
    final offlineDir = await Directory.systemTemp.createTemp(
      'blink_offline_f1_',
    );
    addTearDown(() async {
      if (await vaultDir.exists()) await vaultDir.delete(recursive: true);
      if (await offlineDir.exists()) await offlineDir.delete(recursive: true);
    });

    // 1. Migrate primary vault to format 2.
    final fixture = await SynF1StdFixture.createStandard(vaultDir);
    await migrationService.migrate(
      MigrationConfig(
        vaultDir: vaultDir,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: fixture.deviceId,
        clock: () => SynF1StdFixture.t0Utc,
        tzOffsetMinutes: 480,
      ),
    );

    final vault = await FileVault.open(
      FileVaultConfig(
        vaultDir: vaultDir,
        expectedChannel: BlinkChannel.blinkDev,
        deviceId: fixture.deviceId,
        clock: () => SynF1StdFixture.t0Utc.add(const Duration(minutes: 10)),
      ),
    );
    addTearDown(vault.close);

    final sync = FileSyncEngine(
      vault: vault,
      config: FileSyncConfig(
        clock: () => SynF1StdFixture.t0Utc.add(const Duration(minutes: 10)),
      ),
    );
    addTearDown(sync.dispose);

    // 2. Simulate post-migration edits on primary vault:
    //    - Edit `diaryCaseA` (so offline update to `diaryCaseA` MUST produce a conflict copy!)
    //    - Edit `memoCrossYear` (so offline soft_delete to `memoCrossYear` MUST be skipped: edit beats delete!)
    //    - Delete `diaryDupB` (so offline update to `diaryDupB` MUST resurrect it: edit beats delete!)
    final caseAFile = sync.findByLegacyEntryId(fixture.ids.diaryCaseA)!.file;
    await sync.writeAndRecordString(
      osRelPath: caseAFile.osRelPath,
      content: '# Project Alpha\nDesktop post-migration edit',
    );

    final crossYearFile = sync
        .findByLegacyEntryId(fixture.ids.memoCrossYear)!
        .file;
    await sync.writeAndRecordString(
      osRelPath: crossYearFile.osRelPath,
      content: '跨年跨日小记（桌面端迁移后已改）',
    );

    final dupBFile = sync.findByLegacyEntryId(fixture.ids.diaryDupB)!.file;
    await sync.deleteAndRecordFile(dupBFile.fileId);

    // 3. Prepare offline device's legacy format 1 blobs + pending `outbox_ops` DB.
    final offlineBlobsDir = Directory(p.join(offlineDir.path, 'blobs'));
    final offlinePhotoBytes = Uint8List.fromList(<int>[
      0x89,
      0x50,
      0x4E,
      0x47,
      ...utf8.encode('OFFLINE_NEW_PNG'),
    ]);
    final offlinePhotoSha = crypto.sha256.convert(offlinePhotoBytes).toString();
    final offlineBlobFile = File(
      p.join(
        offlineBlobsDir.path,
        offlinePhotoSha.substring(0, 2),
        offlinePhotoSha.substring(2, 4),
        offlinePhotoSha,
      ),
    );
    await offlineBlobFile.parent.create(recursive: true);
    await offlineBlobFile.writeAsBytes(offlinePhotoBytes);

    final legacyDb = sqlite3.open(p.join(offlineDir.path, 'offline_f1.db'));
    addTearDown(legacyDb.close);
    legacyDb.execute('''
CREATE TABLE media_blobs (
  sha256 TEXT PRIMARY KEY,
  mime_type TEXT NOT NULL
);
CREATE TABLE outbox_ops (
  client_op_id TEXT PRIMARY KEY,
  device_id TEXT NOT NULL,
  hlc_ts TEXT NOT NULL,
  base_revision INTEGER NOT NULL DEFAULT 0,
  entity_layer TEXT NOT NULL,
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  op_type TEXT NOT NULL,
  op_origin TEXT NOT NULL DEFAULT 'app_ui',
  privacy_level TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  created_at TEXT NOT NULL
);
''');
    legacyDb.execute(
      "INSERT INTO media_blobs (sha256, mime_type) VALUES (?, 'image/png')",
      <Object?>[offlinePhotoSha],
    );

    const phoneDeviceId = '019392a0-0000-7000-8000-000000000099';
    var opSeq = 1;
    void addLegacyOutbox({
      required String entityType,
      required String entityId,
      required String opType,
      required PrivacyLevel privacy,
      required Map<String, Object?> payload,
    }) {
      final opId =
          '019392a0-9000-7000-8000-${(opSeq++).toString().padLeft(12, '0')}';
      legacyDb.execute(
        'INSERT INTO outbox_ops '
        '(client_op_id, device_id, hlc_ts, base_revision, entity_layer, entity_type, '
        'entity_id, op_type, op_origin, privacy_level, payload_json, status, created_at) '
        "VALUES (?, ?, ?, 1, 'raw', ?, ?, ?, 'app_ui', ?, ?, 'pending', '2026-12-04T17:00:00.000Z')",
        <Object?>[
          opId,
          phoneDeviceId,
          '2026-12-04T17:00:00.000Z-${opSeq.toString().padLeft(4, '0')}-$phoneDeviceId',
          entityType,
          entityId,
          opType,
          privacy.wireValue,
          jsonEncode(payload),
        ],
      );
    }

    // Op 1: Offline create new private memo with offline photo attachment
    const offlineNewEntryId = '019392a0-7000-7000-8000-000000000001';
    addLegacyOutbox(
      entityType: 'raw_entry',
      entityId: offlineNewEntryId,
      opType: 'create',
      privacy: PrivacyLevel.private,
      payload: <String, Object?>{
        'id': offlineNewEntryId,
        'entry_kind': 'photo_note',
        'body_md': '手机离线拍的私密照片',
        'image_blob_sha256s': <String>[offlinePhotoSha],
        'privacy_level': 'private',
        'created_at': '2026-12-04T17:00:00.000Z',
      },
    );

    // Op 2: Offline update on unmodified migrated note (`diaryDupA`) -> fast-forward update!
    addLegacyOutbox(
      entityType: 'raw_entry',
      entityId: fixture.ids.diaryDupA,
      opType: 'update',
      privacy: PrivacyLevel.normal,
      payload: <String, Object?>{
        'id': fixture.ids.diaryDupA,
        'entry_kind': 'diary',
        'body_md': '# 同名笔记\n手机端离线快进更新',
        'privacy_level': 'normal',
        'created_at': '2026-12-01T08:00:00.000Z',
      },
    );

    // Op 3: Offline update on post-migration modified note (`diaryCaseA`) -> sibling conflict copy!
    addLegacyOutbox(
      entityType: 'raw_entry',
      entityId: fixture.ids.diaryCaseA,
      opType: 'update',
      privacy: PrivacyLevel.normal,
      payload: <String, Object?>{
        'id': fixture.ids.diaryCaseA,
        'entry_kind': 'diary',
        'body_md': '# Project Alpha\nPhone offline conflicting edit',
        'privacy_level': 'normal',
        'created_at': '2026-12-01T10:00:00.000Z',
      },
    );

    // Op 4: Offline update on deleted note (`diaryDupB`) -> edit beats delete (resurrect)!
    addLegacyOutbox(
      entityType: 'raw_entry',
      entityId: fixture.ids.diaryDupB,
      opType: 'update',
      privacy: PrivacyLevel.normal,
      payload: <String, Object?>{
        'id': fixture.ids.diaryDupB,
        'entry_kind': 'diary',
        'body_md': '# 同名笔记\n离线编辑复活已删除笔记',
        'privacy_level': 'normal',
        'created_at': '2026-12-01T09:00:00.000Z',
      },
    );

    // Op 5: Offline soft_delete on unmodified migrated memo (`memoSameSecA`) -> delete!
    addLegacyOutbox(
      entityType: 'raw_entry',
      entityId: fixture.ids.memoSameSecA,
      opType: 'soft_delete',
      privacy: PrivacyLevel.normal,
      payload: <String, Object?>{'id': fixture.ids.memoSameSecA},
    );

    // Op 6: Offline soft_delete on edited migrated memo (`memoCrossYear`) -> skipped (edit beats delete)!
    addLegacyOutbox(
      entityType: 'raw_entry',
      entityId: fixture.ids.memoCrossYear,
      opType: 'soft_delete',
      privacy: PrivacyLevel.normal,
      payload: <String, Object?>{'id': fixture.ids.memoCrossYear},
    );

    // Op 7: Offline `raw_task` focus_date update on `diaryLinksAndTasks`
    addLegacyOutbox(
      entityType: 'raw_task',
      entityId: '019392a0-1000-7000-8000-000000000001',
      opType: 'update',
      privacy: PrivacyLevel.normal,
      payload: <String, Object?>{
        'origin_entry_id': fixture.ids.diaryLinksAndTasks,
        'origin_line_index': 12,
        'title': '核对数据',
        'focus_date': '2026-12-10',
      },
    );

    // 4. Run conversion!
    final result = await converter.convertFromLegacyDatabase(
      legacyDb: legacyDb,
      legacyBlobsDir: offlineBlobsDir,
      targetVault: vault,
      targetSyncEngine: sync,
      tzOffsetMinutes: 480,
      offlineDeviceName: 'Pixel-Offline',
    );

    expect(result.conflictsCreated, 1);
    expect(result.emittedFileDeleteCount, 1);
    expect(result.emittedTaskPlanCount, 1);
    // 1 new entry + 1 offline blob + 1 fast-forward + 1 conflict copy + 1 resurrect = 5
    expect(result.emittedFilePutCount, 5);

    final byOutcome = <String, ConvertedLegacyOp>{
      for (final item in result.convertedOps) item.outcome: item,
    };

    // Check Op 1 (private create + attachment + #private)
    final created = byOutcome['created']!;
    expect(created.emittedOp!.privacyLevel, PrivacyLevel.private);
    final createdDisk = vault.layout
        .fileOf(created.targetRelPath!)
        .readAsStringSync();
    expect(createdDisk, contains('#private'));
    expect(createdDisk, contains(offlinePhotoSha.substring(0, 8)));

    // Check Op 2 (fast-forward update)
    final ff = byOutcome['fast_forward_updated']!;
    expect(
      vault.layout.fileOf(ff.targetRelPath!).readAsStringSync(),
      contains('手机端离线快进更新'),
    );

    // Check Op 3 (conflict copy created, desktop edit untouched!)
    final conflict = byOutcome['conflict_copy_created']!;
    expect(conflict.conflictCopyRelPath, contains('冲突副本 Pixel-Offline'));
    expect(
      vault.layout.fileOf(caseAFile.osRelPath).readAsStringSync(),
      contains('Desktop post-migration edit'),
    );
    expect(
      vault.layout.fileOf(conflict.conflictCopyRelPath!).readAsStringSync(),
      contains('Phone offline conflicting edit'),
    );

    // Check Op 4 (resurrected!)
    final resurrected = byOutcome['resurrected']!;
    expect(
      vault.layout.fileOf(resurrected.targetRelPath!).readAsStringSync(),
      contains('离线编辑复活已删除笔记'),
    );

    // Check Op 5 & 6 (delete on unmodified succeeded; delete on edited skipped!)
    expect(byOutcome['deleted']!.legacyEntityId, fixture.ids.memoSameSecA);
    expect(
      byOutcome['delete_skipped_edit_won']!.legacyEntityId,
      fixture.ids.memoCrossYear,
    );
    expect(vault.layout.fileOf(crossYearFile.osRelPath).existsSync(), isTrue);

    // Check Op 7 (`file_task_plans` updated)
    final linksFile = sync
        .findByLegacyEntryId(fixture.ids.diaryLinksAndTasks)!
        .file;
    final plans = vault.mainDatabase.select(
      'SELECT focus_date FROM file_task_plans '
      "WHERE file_id = ? AND normalized_text = '核对数据' AND occurrence_index = 0",
      <Object?>[linksFile.fileId],
    );
    expect(plans.single['focus_date'], '2026-12-10');
  });

  group('Independent review regression coverage (P0/P1 findings #2, #3, #5)', () {
    test('Finding #2A & #5A: null migration_base_sha256 creates deterministic conflict copy without overwriting, and retry is idempotent', () async {
      final vaultDir = await Directory.systemTemp.createTemp(
        'blink_outbox_null_base_',
      );
      addTearDown(() async {
        if (await vaultDir.exists()) await vaultDir.delete(recursive: true);
      });

      final fixture = await SynF1StdFixture.createStandard(vaultDir);
      await migrationService.migrate(
        MigrationConfig(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
      );

      final vault = await FileVault.open(
        FileVaultConfig(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc.add(const Duration(minutes: 5)),
        ),
      );
      addTearDown(vault.close);
      final sync = FileSyncEngine(vault: vault);
      addTearDown(sync.dispose);

      final target = sync.findByLegacyEntryId(fixture.ids.diaryCaseA)!.file;
      // Clear `migration_base_sha256` to simulate unknown migration baseline.
      vault.writeTransaction<void>((db) {
        db.execute(
          'UPDATE file_sync_meta SET migration_base_sha256 = NULL WHERE file_id = ?',
          <Object?>[target.fileId],
        );
      });
      final beforeBody = vault.layout
          .fileOf(target.osRelPath)
          .readAsStringSync();

      const clientOpId = '019392a0-aaaa-7000-8000-000000000001';
      final expectedCopyFileId = FileSyncPathMapper.deriveConflictCopyFileId(
        clientOpId,
      );
      final op = SyncOpEnvelope(
        deviceId: '019392a0-0000-7000-8000-000000000088',
        clientOpId: clientOpId,
        hlcTs: '2026-12-04T17:10:00.000Z-0001-019392a0-0000-7000-8000-000000000088',
        baseRevision: 1,
        entityLayer: SyncEntityLayer.raw,
        entityType: 'raw_entry',
        entityId: fixture.ids.diaryCaseA,
        opType: 'update',
        opOrigin: 'app_ui',
        privacyLevel: PrivacyLevel.normal,
        payload: <String, Object?>{
          'id': fixture.ids.diaryCaseA,
          'entry_kind': 'diary',
          'body_md': '# Project Alpha\n离线修改（未知基线绝不可静默覆写）',
          'privacy_level': 'normal',
          'created_at': '2026-12-01T10:00:00.000Z',
        },
        createdAtUtc: DateTime.utc(2026, 12, 4, 17, 10),
      );

      final res1 = await converter.convertOps(
        pendingLegacyOps: <SyncOpEnvelope>[op],
        targetVault: vault,
        targetSyncEngine: sync,
        tzOffsetMinutes: 480,
        offlineDeviceName: 'Pixel-NullBase',
      );
      expect(res1.conflictsCreated, 1);
      expect(res1.convertedOps.single.outcome, 'conflict_copy_created');
      expect(res1.convertedOps.single.conflictCopyFileId, expectedCopyFileId);
      // Main format 2 file MUST NOT be overwritten!
      expect(
        vault.layout.fileOf(target.osRelPath).readAsStringSync(),
        beforeBody,
      );
      // `vault_files` & `sync_conflicts` both use deterministic `expectedCopyFileId`!
      expect(vault.index.byId(expectedCopyFileId), isNotNull);
      final expectedConflictId = FileSyncPathMapper.deriveConflictRecordId(
        target.fileId,
        expectedCopyFileId,
      );
      final conflictRows = vault.mainDatabase.select(
        'SELECT local_copy_id FROM sync_conflicts WHERE id = ?',
        <Object?>[expectedConflictId],
      );
      expect(conflictRows.single['local_copy_id'], expectedCopyFileId);

      // Retry with the exact same `op` MUST be idempotent (zero duplicate copies/rows)!
      final activeBeforeRetry = vault.index.activeCount();
      final conflictsBeforeRetry = vault.mainDatabase.select(
        'SELECT COUNT(*) AS c FROM sync_conflicts WHERE entity_id = ?',
        <Object?>[target.fileId],
      ).single['c'];
      final res2 = await converter.convertOps(
        pendingLegacyOps: <SyncOpEnvelope>[op],
        targetVault: vault,
        targetSyncEngine: sync,
        tzOffsetMinutes: 480,
        offlineDeviceName: 'Pixel-NullBase',
      );
      expect(res2.conflictsCreated, 0);
      expect(res2.emittedFilePutCount, 0);
      expect(res2.convertedOps.single.conflictCopyFileId, expectedCopyFileId);
      expect(vault.index.activeCount(), activeBeforeRetry);
      expect(
        vault.mainDatabase.select(
          'SELECT COUNT(*) AS c FROM sync_conflicts WHERE entity_id = ?',
          <Object?>[target.fileId],
        ).single['c'],
        conflictsBeforeRetry,
      );
    });

    test('Finding #2B: sequential same-device offline ops (update->update, update->soft_delete, create->update->update) never self-conflict or drop deletes', () async {
      final vaultDir = await Directory.systemTemp.createTemp(
        'blink_outbox_seq_',
      );
      addTearDown(() async {
        if (await vaultDir.exists()) await vaultDir.delete(recursive: true);
      });

      final fixture = await SynF1StdFixture.createStandard(vaultDir);
      await migrationService.migrate(
        MigrationConfig(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
      );

      final vault = await FileVault.open(
        FileVaultConfig(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc.add(const Duration(minutes: 5)),
        ),
      );
      addTearDown(vault.close);
      final sync = FileSyncEngine(vault: vault);
      addTearDown(sync.dispose);

      final originalDupAMigBase = sync
          .findByLegacyEntryId(fixture.ids.diaryDupA)!
          .migrationBaseSha256;
      const dev = '019392a0-0000-7000-8000-000000000077';
      const brandNewId = '019392a0-7777-7000-8000-000000000001';

      SyncOpEnvelope mkOp(
        int seq,
        String entityId,
        String opType,
        String bodyMd,
      ) => SyncOpEnvelope(
        deviceId: dev,
        clientOpId:
            '019392a0-bbbb-7000-8000-${seq.toString().padLeft(12, '0')}',
        hlcTs:
            '2026-12-04T17:20:00.000Z-${seq.toString().padLeft(4, '0')}-$dev',
        baseRevision: seq,
        entityLayer: SyncEntityLayer.raw,
        entityType: 'raw_entry',
        entityId: entityId,
        opType: opType,
        opOrigin: 'app_ui',
        privacyLevel: PrivacyLevel.normal,
        payload: <String, Object?>{
          'id': entityId,
          'entry_kind': 'diary',
          'body_md': bodyMd,
          'privacy_level': 'normal',
          'created_at': '2026-12-04T17:20:00.000Z',
        },
        createdAtUtc: DateTime.utc(2026, 12, 4, 17, 20, seq),
      );

      final ops = <SyncOpEnvelope>[
        // Chain 1: update V1 -> update V2 on unmodified `diaryDupA`
        mkOp(1, fixture.ids.diaryDupA, 'update', '# 同名笔记\n离线版本 V1'),
        mkOp(2, fixture.ids.diaryDupA, 'update', '# 同名笔记\n离线版本 V2'),
        // Chain 2: update V1 -> soft_delete on unmodified `memoSameSecA`
        mkOp(3, fixture.ids.memoSameSecA, 'update', '小记先编辑一下'),
        mkOp(4, fixture.ids.memoSameSecA, 'soft_delete', ''),
        // Chain 3: create -> update V2 -> update V3 on new entry
        mkOp(5, brandNewId, 'create', '# 离线新建\nV1'),
        mkOp(6, brandNewId, 'update', '# 离线新建\nV2'),
        mkOp(7, brandNewId, 'update', '# 离线新建\nV3'),
      ];

      final res = await converter.convertOps(
        pendingLegacyOps: ops,
        targetVault: vault,
        targetSyncEngine: sync,
        tzOffsetMinutes: 480,
        offlineDeviceName: 'Pixel-Seq',
      );

      expect(res.conflictsCreated, 0);
      expect(
        res.convertedOps.map((c) => c.outcome).toList(),
        equals(<String>[
          'fast_forward_updated',
          'fast_forward_updated',
          'fast_forward_updated',
          'deleted',
          'created',
          'fast_forward_updated',
          'fast_forward_updated',
        ]),
      );

      final dupAMatch = sync.findByLegacyEntryId(fixture.ids.diaryDupA)!;
      expect(
        vault.layout.fileOf(dupAMatch.file.osRelPath).readAsStringSync(),
        contains('离线版本 V2'),
      );
      // Persisted `migration_base_sha256` kept intact!
      expect(dupAMatch.migrationBaseSha256, originalDupAMigBase);

      // Chain 2 deleted cleanly!
      expect(
        sync.findByLegacyEntryId(fixture.ids.memoSameSecA)!.file.isDeleted,
        isTrue,
      );

      // Chain 3 ended on V3 with zero conflicts!
      final createdMatch = sync.findByLegacyEntryId(brandNewId)!;
      expect(
        vault.layout.fileOf(createdMatch.file.osRelPath).readAsStringSync(),
        contains('V3'),
      );
    });

    test('Finding #3: offline private entry referencing existing normal blob upgrades attachment privacy to private (referenced)', () async {
      final vaultDir = await Directory.systemTemp.createTemp(
        'blink_outbox_priv_blob_',
      );
      final offlineDir = await Directory.systemTemp.createTemp(
        'blink_offline_priv_blob_',
      );
      addTearDown(() async {
        if (await vaultDir.exists()) await vaultDir.delete(recursive: true);
        if (await offlineDir.exists()) {
          await offlineDir.delete(recursive: true);
        }
      });

      final fixture = await SynF1StdFixture.createStandard(vaultDir);
      await migrationService.migrate(
        MigrationConfig(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
      );

      final vault = await FileVault.open(
        FileVaultConfig(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc.add(const Duration(minutes: 5)),
        ),
      );
      addTearDown(vault.close);
      final sync = FileSyncEngine(vault: vault);
      addTearDown(sync.dispose);

      // Locate an already-migrated `normal` attachment in targetVault.
      final sharedBlobRec = vault.index
          .activeUnder('')
          .firstWhere(
            (r) =>
                !r.kind.isTextual &&
                r.contentSha256 != null &&
                sync.getFilePrivacy(r.fileId).level == PrivacyLevel.normal,
          );
      final existingNormalBlobSha = sharedBlobRec.contentSha256!;
      expect(
        sync.getFilePrivacy(sharedBlobRec.fileId).level,
        PrivacyLevel.normal,
      );

      // Also test same-batch ordering: Op 1 (normal) materializes a new offline blob,
      // then Op 2 (private) references BOTH that batch blob and `sharedBlobRec`!
      final offlineBlobsDir = Directory(p.join(offlineDir.path, 'blobs'));
      final batchImgBytes = Uint8List.fromList(<int>[
        0x89,
        0x50,
        0x4E,
        0x47,
        ...utf8.encode('BATCH_UPGRADE_PNG'),
      ]);
      final batchImgSha = crypto.sha256.convert(batchImgBytes).toString();
      final batchBlobFile = File(
        p.join(
          offlineBlobsDir.path,
          batchImgSha.substring(0, 2),
          batchImgSha.substring(2, 4),
          batchImgSha,
        ),
      );
      await batchBlobFile.parent.create(recursive: true);
      await batchBlobFile.writeAsBytes(batchImgBytes);

      const dev = '019392a0-0000-7000-8000-000000000066';
      final ops = <SyncOpEnvelope>[
        SyncOpEnvelope(
          deviceId: dev,
          clientOpId: '019392a0-cccc-7000-8000-000000000001',
          hlcTs: '2026-12-04T17:30:00.000Z-0001-$dev',
          baseRevision: 0,
          entityLayer: SyncEntityLayer.raw,
          entityType: 'raw_entry',
          entityId: '019392a0-6666-7000-8000-000000000001',
          opType: 'create',
          opOrigin: 'app_ui',
          privacyLevel: PrivacyLevel.normal,
          payload: <String, Object?>{
            'entry_kind': 'photo_note',
            'body_md': '普通笔记先引用新图片',
            'image_blob_sha256s': <String>[batchImgSha],
            'privacy_level': 'normal',
            'created_at': '2026-12-04T17:30:00.000Z',
          },
          createdAtUtc: DateTime.utc(2026, 12, 4, 17, 30, 1),
        ),
        SyncOpEnvelope(
          deviceId: dev,
          clientOpId: '019392a0-cccc-7000-8000-000000000002',
          hlcTs: '2026-12-04T17:30:00.000Z-0002-$dev',
          baseRevision: 0,
          entityLayer: SyncEntityLayer.raw,
          entityType: 'raw_entry',
          entityId: '019392a0-6666-7000-8000-000000000002',
          opType: 'create',
          opOrigin: 'app_ui',
          privacyLevel: PrivacyLevel.private,
          payload: <String, Object?>{
            'entry_kind': 'photo_note',
            'body_md': '私密笔记引用已有普通图片与同批图片 #private',
            'image_blob_sha256s': <String>[existingNormalBlobSha, batchImgSha],
            'privacy_level': 'private',
            'created_at': '2026-12-04T17:30:00.000Z',
          },
          createdAtUtc: DateTime.utc(2026, 12, 4, 17, 30, 2),
        ),
      ];

      await converter.convertOps(
        pendingLegacyOps: ops,
        legacyBlobsDir: offlineBlobsDir,
        legacyBlobMimeBySha: <String, String>{batchImgSha: 'image/png'},
        targetVault: vault,
        targetSyncEngine: sync,
        tzOffsetMinutes: 480,
        offlineDeviceName: 'Pixel-Priv',
      );

      // Both the pre-existing migrated blob AND the same-batch blob MUST be private (referenced)!
      final sharedPriv = sync.getFilePrivacy(sharedBlobRec.fileId);
      expect(sharedPriv.level, PrivacyLevel.private);
      expect(sharedPriv.source, FilePrivacySource.referenced);

      final batchBlobRec = vault.index
          .activeUnder('')
          .firstWhere((r) => r.contentSha256 == batchImgSha);
      final batchPriv = sync.getFilePrivacy(batchBlobRec.fileId);
      expect(batchPriv.level, PrivacyLevel.private);
      expect(batchPriv.source, FilePrivacySource.referenced);

      // Zero pending `normal` outbox ops remain for either upgraded attachment (`INV-03`)!
      for (final blobId in <String>[
        sharedBlobRec.fileId,
        batchBlobRec.fileId,
      ]) {
        final normalOutbox = vault.mainDatabase.select(
          "SELECT COUNT(*) AS c FROM outbox_ops "
          "WHERE entity_id = ? AND status = 'pending' AND privacy_level != 'private'",
          <Object?>[blobId],
        );
        expect(normalOutbox.single['c'], 0);
        final privOutbox = vault.mainDatabase.select(
          "SELECT COUNT(*) AS c FROM outbox_ops "
          "WHERE entity_id = ? AND status = 'pending' AND privacy_level = 'private'",
          <Object?>[blobId],
        );
        expect(privOutbox.single['c'], greaterThanOrEqualTo(1));
      }
    });

    test('Finding #5B: Case B resurrect preserves original file_id, updates trash_items.restored_at, and avoids overwriting occupied path', () async {
      final vaultDir = await Directory.systemTemp.createTemp(
        'blink_outbox_resurrect_',
      );
      addTearDown(() async {
        if (await vaultDir.exists()) await vaultDir.delete(recursive: true);
      });

      final fixture = await SynF1StdFixture.createStandard(vaultDir);
      await migrationService.migrate(
        MigrationConfig(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc,
          tzOffsetMinutes: 480,
        ),
      );

      final vault = await FileVault.open(
        FileVaultConfig(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: fixture.deviceId,
          clock: () => SynF1StdFixture.t0Utc.add(const Duration(minutes: 5)),
        ),
      );
      addTearDown(vault.close);
      final sync = FileSyncEngine(vault: vault);
      addTearDown(sync.dispose);

      final origMatch = sync.findByLegacyEntryId(fixture.ids.diaryDupB)!;
      final origFileId = origMatch.file.fileId;
      final origPath = origMatch.file.osRelPath;

      // 1. Delete `diaryDupB` into trash on format 2.
      await sync.deleteAndRecordFile(origFileId);

      // 2. Create a brand-new unrelated active file at the EXACT same `origPath`!
      await sync.writeAndRecordString(
        osRelPath: origPath,
        content: '# 全新无关笔记\n绝不可被复活的旧笔记覆盖',
      );

      // 3. Offline old device sends an `update` for `diaryDupB` -> Case B resurrect!
      const dev = '019392a0-0000-7000-8000-000000000055';
      final op = SyncOpEnvelope(
        deviceId: dev,
        clientOpId: '019392a0-dddd-7000-8000-000000000001',
        hlcTs: '2026-12-04T17:40:00.000Z-0001-$dev',
        baseRevision: 1,
        entityLayer: SyncEntityLayer.raw,
        entityType: 'raw_entry',
        entityId: fixture.ids.diaryDupB,
        opType: 'update',
        opOrigin: 'app_ui',
        privacyLevel: PrivacyLevel.normal,
        payload: <String, Object?>{
          'id': fixture.ids.diaryDupB,
          'entry_kind': 'diary',
          'body_md': '# 同名笔记\n复活回来的离线编辑内容',
          'privacy_level': 'normal',
          'created_at': '2026-12-01T09:00:00.000Z',
        },
        createdAtUtc: DateTime.utc(2026, 12, 4, 17, 40),
      );

      final res = await converter.convertOps(
        pendingLegacyOps: <SyncOpEnvelope>[op],
        targetVault: vault,
        targetSyncEngine: sync,
        tzOffsetMinutes: 480,
        offlineDeviceName: 'Pixel-Resurrect',
      );

      final item = res.convertedOps.single;
      expect(item.outcome, 'resurrected');
      // Original `file_id` preserved!
      expect(item.targetFileId, origFileId);
      // Zero duplicate `legacy_entry_id` rows in `vault_files`!
      final legacyRows = vault.mainDatabase.select(
        'SELECT file_id, deleted_at FROM vault_files WHERE legacy_entry_id = ?',
        <Object?>[fixture.ids.diaryDupB],
      );
      expect(legacyRows.length, 1);
      expect(legacyRows.single['file_id'], origFileId);
      expect(legacyRows.single['deleted_at'], isNull);

      // Unrelated new file at `origPath` untouched; resurrected file deduped to sibling!
      expect(item.targetRelPath, isNot(equals(origPath)));
      expect(
        vault.layout.fileOf(origPath).readAsStringSync(),
        contains('绝不可被复活的旧笔记覆盖'),
      );
      expect(
        vault.layout.fileOf(item.targetRelPath!).readAsStringSync(),
        contains('复活回来的离线编辑内容'),
      );

      // `trash_items.restored_at` populated for the revived `file_id`!
      final liveTrashForFile = vault.mainDatabase.select(
        'SELECT COUNT(*) AS c FROM trash_items '
        'WHERE file_id = ? AND restored_at IS NULL AND purged_at IS NULL',
        <Object?>[origFileId],
      );
      expect(liveTrashForFile.single['c'], 0);
    });
  });
}
