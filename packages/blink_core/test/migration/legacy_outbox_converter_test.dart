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
}
