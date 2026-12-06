import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

/// Deterministic `SYN-F1-STD` 12-category synthetic format 1 fixture
/// (`SPK-FV-05` §6.3) plus `SYN-F1-ANDROID` and `SYN-F1-SCHEMA-V1` variants.
final class SynF1StdFixture {
  SynF1StdFixture._({
    required this.vaultDir,
    required this.vaultId,
    required this.deviceId,
    required this.ids,
    required this.blobShas,
  });

  static final DateTime t0Utc = DateTime.utc(2026, 12, 4, 16, 30, 12);

  final Directory vaultDir;
  final String vaultId;
  final String deviceId;
  final SynF1Ids ids;
  final SynF1BlobShas blobShas;

  /// Recursively copies all files and subdirectories from [source] to
  /// [destination] so test files can reuse a pristine template built in
  /// `setUpAll` without repeating SQLite schema/FTS5 creation per test.
  static void cloneDirectorySync(Directory source, Directory destination) {
    destination.createSync(recursive: true);
    for (final entity in source.listSync(followLinks: false)) {
      final name = p.basename(entity.path);
      if (entity is Directory) {
        cloneDirectorySync(entity, Directory(p.join(destination.path, name)));
      } else if (entity is File) {
        entity.copySync(p.join(destination.path, name));
      }
    }
  }

  /// Clones this fixture's on-disk directory into [destination] and returns a
  /// new [SynF1StdFixture] handle bound to [destination].
  SynF1StdFixture cloneTo(Directory destination) {
    cloneDirectorySync(vaultDir, destination);
    return SynF1StdFixture._(
      vaultDir: destination,
      vaultId: vaultId,
      deviceId: deviceId,
      ids: ids,
      blobShas: blobShas,
    );
  }

  /// Captures a deterministic snapshot of all files under [dir]
  /// (`relPath -> byteSize:sha256`) for `zeroDiff` and byte-equality checks.
  static Map<String, String> snapshotDirectory(
    Directory dir, {
    Set<String> ignoreRelPaths = const <String>{},
  }) {
    final result = <String, String>{};
    if (!dir.existsSync()) {
      return result;
    }
    final entities = dir.listSync(recursive: true, followLinks: false)
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final entity in entities) {
      if (entity is! File) {
        continue;
      }
      final rel = p.split(p.relative(entity.path, from: dir.path)).join('/');
      if (ignoreRelPaths.contains(rel)) {
        continue;
      }
      final bytes = entity.readAsBytesSync();
      final sha = crypto.sha256.convert(bytes).toString();
      result[rel] = '${bytes.length}:$sha';
    }
    return result;
  }

  /// Creates the full 12-category `SYN-F1-STD` format 1 vault in [vaultDir].
  static Future<SynF1StdFixture> createStandard(
    Directory vaultDir, {
    BlinkChannel channel = BlinkChannel.blinkDev,
    bool androidCoRooted = false,
    bool corruptOneBlob = false,
  }) async {
    const ids = SynF1Ids();
    const vaultId = '019392a0-0000-7000-8000-000000000001';
    const deviceId = '019392a0-0000-7000-8000-000000000002';

    await vaultDir.create(recursive: true);
    final dbDir = Directory(p.join(vaultDir.path, 'db'));
    final indexDir = Directory(p.join(vaultDir.path, 'index'));
    final blobsDir = Directory(p.join(vaultDir.path, 'blobs'));
    final mirrorDir = Directory(p.join(vaultDir.path, 'mirror'));
    await Future.wait(<Future<Directory>>[
      dbDir.create(recursive: true),
      indexDir.create(recursive: true),
      blobsDir.create(recursive: true),
      mirrorDir.create(recursive: true),
    ]);

    // Write format 1 `vault.json`.
    final vaultJson = <String, Object?>{
      'format_version': 1,
      'schema_version': 2,
      'vault_id': vaultId,
      'channel': channel.wireValue,
      'created_at_utc': '2026-01-01T00:00:00.000Z',
    };
    await File(p.join(vaultDir.path, 'vault.json')).writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(vaultJson)}\n',
    );

    // Pre-existing mirror file + pre-existing root user files (`SYN-F1-STD` #10).
    await File(p.join(mirrorDir.path, 'README.md')).writeAsString('old mirror');
    final preexistingNotesDir = Directory(p.join(vaultDir.path, '笔记'));
    await preexistingNotesDir.create(recursive: true);
    await File(p.join(preexistingNotesDir.path, '同名笔记.md'))
        .writeAsString('# 预存的根目录同名笔记\n绝不能被覆盖');
    final customDir = Directory(p.join(vaultDir.path, '自定义'));
    await customDir.create(recursive: true);
    await File(p.join(customDir.path, '原有外部文件.txt'))
        .writeAsString('preexisting external user file');

    // Optional Android co-rooted `settings/` & `run/` (`SYN-F1-ANDROID` #11).
    if (androidCoRooted) {
      final settingsDir = Directory(p.join(vaultDir.path, 'settings'));
      final runDir = Directory(p.join(vaultDir.path, 'run'));
      await settingsDir.create(recursive: true);
      await runDir.create(recursive: true);
      await File(p.join(settingsDir.path, 'desktop.json'))
          .writeAsString('{"surfaceMode":"day"}\n');
      await File(p.join(settingsDir.path, 'sync.json'))
          .writeAsString('{"autoSyncEnabled":true}\n');
      await File(p.join(runDir.path, 'lifecycle.json'))
          .writeAsString('{"cleanExit":true}\n');
    }

    // 1. Write 6 real synthetic blobs + 1 missing blob row (`SYN-F1-STD` #1).
    Uint8List makeBytes(List<int> header, String tag) =>
        Uint8List.fromList(<int>[...header, ...utf8.encode(tag)]);

    final sharedPngBytes = makeBytes(const <int>[
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
    ], 'B_SHARED_PNG');
    final audioM4aBytes = makeBytes(const <int>[
      0x00,
      0x00,
      0x00,
      0x18,
      0x66,
      0x74,
      0x79,
      0x70,
    ], 'B_AUDIO_M4A');
    final photoWebpBytes = makeBytes(const <int>[
      0x52,
      0x49,
      0x46,
      0x46,
      0x00,
      0x00,
      0x00,
      0x00,
    ], 'B_PHOTO_WEBP');
    final trashOnlyJpgBytes = makeBytes(const <int>[
      0xFF,
      0xD8,
      0xFF,
      0xE0,
    ], 'B_TRASH_ONLY_JPG');
    final orphanPdfBytes = makeBytes(const <int>[
      0x25,
      0x50,
      0x44,
      0x46,
      0x2D,
    ], 'B_ORPHAN_PDF');
    final customBinBytes = makeBytes(const <int>[
      0x42,
      0x4C,
      0x4B,
      0x01,
    ], 'B_CUSTOM_BIN');
    final missingSha = crypto.sha256
        .convert(utf8.encode('B_MISSING_FILE'))
        .toString();

    String writeBlob(Uint8List bytes, {bool corruptDisk = false}) {
      final sha = crypto.sha256.convert(bytes).toString();
      final f = File(
        p.join(blobsDir.path, sha.substring(0, 2), sha.substring(2, 4), sha),
      );
      f.parent.createSync(recursive: true);
      if (corruptDisk) {
        f.writeAsBytesSync(Uint8List.fromList(<int>[...bytes, 0xFF]));
      } else {
        f.writeAsBytesSync(bytes);
      }
      return sha;
    }

    final sharedPngSha = writeBlob(sharedPngBytes, corruptDisk: corruptOneBlob);
    final audioM4aSha = writeBlob(audioM4aBytes);
    final photoWebpSha = writeBlob(photoWebpBytes);
    final trashOnlyJpgSha = writeBlob(trashOnlyJpgBytes);
    final orphanPdfSha = writeBlob(orphanPdfBytes);
    final customBinSha = writeBlob(customBinBytes);

    final blobShas = SynF1BlobShas(
      sharedPng: sharedPngSha,
      audioM4a: audioM4aSha,
      photoWebp: photoWebpSha,
      trashOnlyJpg: trashOnlyJpgSha,
      orphanPdf: orphanPdfSha,
      customBin: customBinSha,
      missingFile: missingSha,
    );

    // Build format 1 SQLite database using VaultManager.open first so schema v2
    // is exact, then close and populate deterministically.
    final vm = await VaultManager.open(
      VaultConfig(
        vaultDir: vaultDir,
        expectedChannel: channel,
        deviceId: deviceId,
        deviceName: 'Desktop-Primary',
        enableMirrorExporter: false,
      ),
    );
    await vm.checkpointAndClose();

    final db = sqlite3.open(p.join(dbDir.path, 'blink.db'));
    try {
      db.execute('PRAGMA foreign_keys=ON;');

      void insertBlob(String sha, String mime, int size, String createdAt) {
        final rel = 'blobs/${sha.substring(0, 2)}/${sha.substring(2, 4)}/$sha';
        db.execute(
          'INSERT INTO media_blobs '
          '(sha256, mime_type, byte_size, storage_rel_path, created_at) '
          'VALUES (?, ?, ?, ?, ?)',
          <Object?>[sha, mime, size, rel, createdAt],
        );
      }

      insertBlob(
        sharedPngSha,
        'image/png',
        sharedPngBytes.length,
        '2026-12-04T16:30:12.000Z',
      );
      insertBlob(
        audioM4aSha,
        'audio/mp4',
        audioM4aBytes.length,
        '2026-12-04T16:31:00.000Z',
      );
      insertBlob(
        photoWebpSha,
        'image/webp',
        photoWebpBytes.length,
        '2026-12-04T16:32:00.000Z',
      );
      insertBlob(
        trashOnlyJpgSha,
        'image/jpeg',
        trashOnlyJpgBytes.length,
        '2026-12-04T16:33:00.000Z',
      );
      insertBlob(
        orphanPdfSha,
        'application/pdf',
        orphanPdfBytes.length,
        '2026-12-04T16:34:00.000Z',
      );
      insertBlob(
        customBinSha,
        'application/x-custom; charset=binary',
        customBinBytes.length,
        '2026-12-04T16:35:00.000Z',
      );
      insertBlob(missingSha, 'image/png', 128, '2026-12-04T16:36:00.000Z');

      // Source record linked via `[[book:...]]` (references B_CUSTOM_BIN, keeping
      // B_ORPHAN_PDF strictly unreferenced so `unreferencedBlobPaths` is tested!).
      db.execute(
        'INSERT INTO raw_sources '
        '(id, source_kind, title, file_blob_sha256, privacy_level, revision, hlc_ts, created_at, updated_at) '
        "VALUES (?, 'pdf', '设计系统手记', ?, 'normal', 1, '0001', '2026-12-04T10:00:00.000Z', '2026-12-04T10:00:00.000Z')",
        <Object?>[ids.bookSource, customBinSha],
      );

      var hlcCounter = 1;
      void insertEntry({
        required String id,
        required EntryKind kind,
        required String bodyMd,
        String? audioSha,
        List<String> imageShas = const <String>[],
        PrivacyLevel privacy = PrivacyLevel.normal,
        required String createdAt,
        String? updatedAt,
        String? deletedAt,
      }) {
        final hlc =
            '2026-12-04T16:30:12.000Z-${(hlcCounter++).toString().padLeft(4, '0')}-$deviceId';
        db.execute(
          'INSERT INTO raw_entries '
          '(id, entry_kind, body_md, audio_blob_sha256, image_blob_sha256s, '
          'source_ref_id, capture_origin, privacy_level, revision, hlc_ts, '
          'created_at, updated_at, deleted_at) '
          "VALUES (?, ?, ?, ?, ?, NULL, 'app_ui', ?, 1, ?, ?, ?, ?)",
          <Object?>[
            id,
            kind.wireValue,
            bodyMd,
            audioSha,
            jsonEncode(imageShas),
            privacy.wireValue,
            hlc,
            createdAt,
            updatedAt ?? createdAt,
            deletedAt,
          ],
        );
      }

      // 2. 7 Memos (`SYN-F1-STD` #2)
      // Same second (2 entries)
      insertEntry(
        id: ids.memoSameSecA,
        kind: EntryKind.blink,
        bodyMd: '同秒小记 A #inbox',
        createdAt: '2026-12-04T16:30:12.000Z',
      );
      insertEntry(
        id: ids.memoSameSecB,
        kind: EntryKind.blink,
        bodyMd: '同秒小记 B 附共享图 ![共享](blink-blob://$sharedPngSha)',
        imageShas: <String>[
          sharedPngSha,
        ], // Dual ref -> MUST NOT duplicate append!
        createdAt: '2026-12-04T16:30:12.000Z',
      );
      // Cross-year UTC vs UTC+08 / UTC-05 boundary (`2025-12-31T20:30:00Z` -> 2026/01 in +08, 2025/12 in -05)
      insertEntry(
        id: ids.memoCrossYear,
        kind: EntryKind.blink,
        bodyMd: '跨年跨日小记',
        createdAt: '2025-12-31T20:30:00.000Z',
      );
      // Explicit non-Z offset string
      insertEntry(
        id: ids.memoExplicitOffset,
        kind: EntryKind.blink,
        bodyMd: '带显式偏移时间的小记',
        createdAt: '2026-12-04T10:15:00.000+09:00',
      );
      // Voice note with @t[00:03] + audio blob
      insertEntry(
        id: ids.memoVoice,
        kind: EntryKind.voiceNote,
        bodyMd: '语音灵感 @t[00:03] 重点回顾',
        audioSha: audioM4aSha,
        createdAt: '2026-12-04T16:31:00.000Z',
      );
      // Photo note with multiple images
      insertEntry(
        id: ids.memoPhoto,
        kind: EntryKind.photoNote,
        bodyMd: '多图现场记录',
        imageShas: <String>[photoWebpSha, customBinSha],
        createdAt: '2026-12-04T16:32:00.000Z',
      );
      // Missing blob memo
      insertEntry(
        id: ids.memoMissingBlob,
        kind: EntryKind.photoNote,
        bodyMd: '指向缺失附件的小记',
        imageShas: <String>[missingSha],
        createdAt: '2026-12-04T16:36:00.000Z',
      );

      // 3. 9 Diary Notes (`SYN-F1-STD` #3)
      // Duplicate title colliding with pre-existing root `笔记/同名笔记.md` (2 entries -> (2) and (3))
      insertEntry(
        id: ids.diaryDupA,
        kind: EntryKind.diary,
        bodyMd: '# 同名笔记\n第一篇正文',
        createdAt: '2026-12-01T08:00:00.000Z',
      );
      insertEntry(
        id: ids.diaryDupB,
        kind: EntryKind.diary,
        bodyMd: '# 同名笔记\n第二篇正文',
        createdAt: '2026-12-01T09:00:00.000Z',
      );
      // Case-only difference (2 entries -> deduped case-insensitively)
      insertEntry(
        id: ids.diaryCaseA,
        kind: EntryKind.diary,
        bodyMd: '# Project Alpha\nUpper case title',
        createdAt: '2026-12-01T10:00:00.000Z',
      );
      insertEntry(
        id: ids.diaryCaseB,
        kind: EntryKind.diary,
        bodyMd: '# project alpha\nLower case title',
        createdAt: '2026-12-01T11:00:00.000Z',
      );
      // Illegal chars & trailing dots/spaces
      insertEntry(
        id: ids.diaryIllegalChars,
        kind: EntryKind.diary,
        bodyMd: '# Q&A: 2026?<test>|*...   \n包含非法字符的标题',
        createdAt: '2026-12-01T12:00:00.000Z',
      );
      // Windows reserved names (`CON` & `aux.txt`)
      insertEntry(
        id: ids.diaryReservedCon,
        kind: EntryKind.diary,
        bodyMd: '# CON\n保留名测试',
        createdAt: '2026-12-01T13:00:00.000Z',
      );
      insertEntry(
        id: ids.diaryReservedAux,
        kind: EntryKind.diary,
        bodyMd: '# aux.txt\n保留名带后缀测试',
        createdAt: '2026-12-01T14:00:00.000Z',
      );
      // Blank/whitespace-only body -> fallback `笔记/未命名笔记.md`
      insertEntry(
        id: ids.diaryBlank,
        kind: EntryKind.diary,
        bodyMd: '   \n\t  \n',
        createdAt: '2026-12-01T15:00:00.000Z',
      );
      // Super-long 260-hanzi + ZWJ emoji title
      final longTitle = '${'汉' * 40}👨‍👩‍👧‍👦${'字' * 220}';
      insertEntry(
        id: ids.diaryLongTitle,
        kind: EntryKind.diary,
        bodyMd: '# $longTitle\n超长标题正文',
        createdAt: '2026-12-01T16:00:00.000Z',
      );

      // 4. 4 `#private` boundary entries (`SYN-F1-STD` #4)
      insertEntry(
        id: ids.privAlreadyTagged,
        kind: EntryKind.diary,
        bodyMd: '# 私密已有标记\n秘密内容 #private',
        privacy: PrivacyLevel.private,
        imageShas: <String>[
          sharedPngSha,
        ], // Makes B_SHARED_PNG private (referenced)!
        createdAt: '2026-12-02T08:00:00.000Z',
      );
      insertEntry(
        id: ids.privNoTag,
        kind: EntryKind.diary,
        bodyMd: '# 私密缺标记\n仅字段标私密',
        privacy: PrivacyLevel.private,
        createdAt: '2026-12-02T09:00:00.000Z',
      );
      insertEntry(
        id: ids.privOnlyInFence,
        kind: EntryKind.diary,
        bodyMd: '# 私密仅在围栏内\n```md\n#private\n```\n正文无外部标记',
        privacy: PrivacyLevel.private,
        createdAt: '2026-12-02T10:00:00.000Z',
      );
      insertEntry(
        id: ids.privUnclosedFence,
        kind: EntryKind.diary,
        bodyMd: '# 私密未闭合围栏\n```dart\nfinal secret = 42;',
        privacy: PrivacyLevel.private,
        createdAt: '2026-12-02T11:00:00.000Z',
      );

      // 5. 2 Trashed entries (`SYN-F1-STD` #5)
      insertEntry(
        id: ids.trashedMemo,
        kind: EntryKind.blink,
        bodyMd: '已删除的普通小记 #trashed',
        createdAt: '2026-12-03T08:00:00.000Z',
        deletedAt: '2026-12-04T08:00:00.000Z',
      );
      insertEntry(
        id: ids.trashedPrivateDiary,
        kind: EntryKind.diary,
        bodyMd: '# 回收站私密笔记\n机密草稿',
        privacy: PrivacyLevel.private,
        imageShas: <String>[sharedPngSha, trashOnlyJpgSha],
        createdAt: '2026-12-03T09:00:00.000Z',
        deletedAt: '2026-12-04T09:00:00.000Z',
      );

      // 6 & 7. Full Links + Tasks Showcase (`SYN-F1-STD` #6 & #7)
      final showcaseBody = [
        '# 链接与待办总览',
        '引用有效条目：[[entry:${ids.diaryCaseA}|Alpha笔记]]',
        '引用私密条目：[[entry:${ids.privAlreadyTagged}|私密引用]]',
        '引用回收站条目：[[entry:${ids.trashedMemo}|已删小记]]',
        '引用不存在条目：[[entry:019392a0-9999-7000-8000-999999999999|丢失条目]]',
        '引用书源：[[book:${ids.bookSource}|设计系统手记]]',
        'AI 派生槽保留：![[ai:019392a0-7777-7000-8000-777777777777|今日综述]]',
        '行内代码不改写：`[[entry:${ids.diaryCaseA}]]` 和 `blink-blob://$photoWebpSha`',
        '```md',
        '[[entry:${ids.diaryCaseA}]]',
        'blink-blob://$photoWebpSha',
        '```',
        '- [ ] 核对数据',
        '- [ ] 核对数据',
        '- [ ] 检查 [[entry:${ids.diaryCaseA}|Alpha]] 详情',
        '- [x] 已完成任务',
        '- [>] 延后任务',
        '- [-] 放弃任务',
      ].join('\n');

      insertEntry(
        id: ids.diaryLinksAndTasks,
        kind: EntryKind.diary,
        bodyMd: showcaseBody,
        createdAt: '2026-12-03T12:00:00.000Z',
      );

      // `raw_tasks` with focus_date on the 2nd identical line (lineIndex = 13)
      // AND on the task line whose `[[entry:...]]` link will be rewritten (lineIndex = 14)!
      void insertTask(
        String id,
        String title,
        String status,
        int lineIndex,
        String? focusDate,
      ) {
        db.execute(
          'INSERT INTO raw_tasks '
          '(id, title, status, origin_entry_id, origin_annotation_id, origin_line_index, '
          'focus_date, completed_at, privacy_level, revision, hlc_ts, created_at, updated_at, deleted_at) '
          "VALUES (?, ?, ?, ?, NULL, ?, ?, NULL, 'normal', 1, '0002', '2026-12-03T12:00:00.000Z', '2026-12-03T12:00:00.000Z', NULL)",
          <Object?>[
            id,
            title,
            status,
            ids.diaryLinksAndTasks,
            lineIndex,
            focusDate,
          ],
        );
      }

      insertTask(
        '019392a0-1000-7000-8000-000000000001',
        '核对数据',
        'open',
        12,
        null,
      );
      insertTask(
        '019392a0-1000-7000-8000-000000000002',
        '核对数据',
        'open',
        13,
        '2026-12-05',
      );
      insertTask(
        '019392a0-1000-7000-8000-000000000003',
        '检查 [[entry:${ids.diaryCaseA}|Alpha]] 详情',
        'open',
        14,
        '2026-12-06',
      );
      insertTask(
        '019392a0-1000-7000-8000-000000000004',
        '已完成任务',
        'done',
        15,
        null,
      );

      // 8. `sync_conflicts` (1 open + 1 resolved, `SYN-F1-STD` #8)
      insertEntry(
        id: ids.conflictCopyEntry,
        kind: EntryKind.diary,
        bodyMd:
            '[离线冲突副本 · Pixel-Phone 2026-12-04 15:00]\n'
            '来源条目：[[entry:${ids.diaryCaseA}|原文条目]]\n\n'
            '手机端离线编辑的内容',
        createdAt: '2026-12-04T15:00:00.000Z',
      );
      db.execute(
        'INSERT INTO sync_conflicts '
        '(id, entity_type, entity_id, local_copy_id, remote_device_id, '
        'remote_device_name, remote_hlc_ts, local_body_md, remote_body_md, '
        'status, resolution, created_at, resolved_at) '
        "VALUES (?, 'raw_entry', ?, ?, '019392a0-0000-7000-8000-000000000099', "
        "'Pixel-Phone', '2026-12-04T15:00:00.000Z-0001', 'Upper case title', '手机端离线编辑的内容', "
        "'open', NULL, '2026-12-04T15:00:00.000Z', NULL)",
        <Object?>[ids.openConflict, ids.diaryCaseA, ids.conflictCopyEntry],
      );
      db.execute(
        'INSERT INTO sync_conflicts '
        '(id, entity_type, entity_id, local_copy_id, remote_device_id, '
        'remote_device_name, remote_hlc_ts, local_body_md, remote_body_md, '
        'status, resolution, created_at, resolved_at) '
        "VALUES (?, 'raw_entry', ?, ?, '019392a0-0000-7000-8000-000000000099', "
        "'Pixel-Phone', '2026-12-03T15:00:00.000Z-0001', 'a', 'b', "
        "'resolved', 'keep_current', '2026-12-03T15:00:00.000Z', '2026-12-03T16:00:00.000Z')",
        <Object?>[ids.resolvedConflict, ids.diaryDupA, ids.diaryDupB],
      );

      // Paired `sync_devices` record (must be preserved verbatim).
      db.execute(
        'INSERT INTO sync_devices '
        '(device_id, device_name, token_sha256, revoked_at, last_seen_at, created_at) '
        "VALUES ('019392a0-0000-7000-8000-000000000099', 'Pixel-Phone', ?, NULL, "
        "'2026-12-04T15:00:00.000Z', '2026-12-01T00:00:00.000Z')",
        <Object?>['a' * 64],
      );

      // Pending format 1 `outbox_ops` row (triggers non-blocking warning in dryRun).
      db.execute(
        'INSERT INTO outbox_ops '
        '(client_op_id, device_id, hlc_ts, base_revision, entity_layer, entity_type, '
        'entity_id, op_type, op_origin, privacy_level, payload_json, status, created_at) '
        "VALUES ('019392a0-8000-7000-8000-000000000001', ?, '2026-12-04T16:30:12.000Z-0001', 0, "
        "'raw', 'raw_entry', ?, 'create', 'app_ui', 'normal', '{}', 'pending', '2026-12-04T16:30:12.000Z')",
        <Object?>[deviceId, ids.memoSameSecA],
      );

      // 9. 4 tri-state `editor_drafts` (`SYN-F1-STD` #9)
      // 9a. `inbox` draft -> flushed as new memo
      db.execute(
        'INSERT INTO editor_drafts '
        '(draft_key, body_md, entry_kind, privacy_locked, image_blob_sha256s, updated_at) '
        "VALUES ('inbox', '未发送的收件箱草稿', 'blink', 0, '[]', '2026-12-04T16:25:00.000Z')",
      );
      // 9b. `entry:<normal>` active draft -> updates `diaryCaseB`
      db.execute(
        'INSERT INTO editor_drafts '
        '(draft_key, body_md, entry_kind, privacy_locked, image_blob_sha256s, updated_at) '
        "VALUES (?, '# project alpha\n草稿更新后的正文', 'diary', 0, '[]', '2026-12-04T16:26:00.000Z')",
        <Object?>['entry:${ids.diaryCaseB}'],
      );
      // 9c. `entry:<private>` with `privacy_locked = 2` (downgrade intent) ->
      // MUST enforce `allowPrivacyDowngrade = false` so entry STAYS private!
      db.execute(
        'INSERT INTO editor_drafts '
        '(draft_key, body_md, entry_kind, privacy_locked, image_blob_sha256s, updated_at) '
        "VALUES (?, '# 私密缺标记\n尝试移除私密但必须被守住', 'diary', 2, '[]', '2026-12-04T16:27:00.000Z')",
        <Object?>['entry:${ids.privNoTag}'],
      );
      // 9d. Stale draft (`updated_at < entry.updated_at`) -> discarded without overwriting `privAlreadyTagged`
      db.execute(
        'INSERT INTO editor_drafts '
        '(draft_key, body_md, entry_kind, privacy_locked, image_blob_sha256s, updated_at) '
        "VALUES (?, '# 过期草稿不应覆盖', 'diary', 0, '[]', '2026-12-01T00:00:00.000Z')",
        <Object?>['entry:${ids.privAlreadyTagged}'],
      );
      // 9e. Orphan draft (`entry:<missing_id>`) -> recovered as new entry
      db.execute(
        'INSERT INTO editor_drafts '
        '(draft_key, body_md, entry_kind, privacy_locked, image_blob_sha256s, updated_at) '
        "VALUES ('entry:019392a0-dead-7000-8000-000000000000', '孤儿草稿恢复内容', 'blink', 1, '[]', '2026-12-04T16:28:00.000Z')",
      );

      db.execute('PRAGMA wal_checkpoint(TRUNCATE);');
    } finally {
      db.close();
    }

    return SynF1StdFixture._(
      vaultDir: vaultDir,
      vaultId: vaultId,
      deviceId: deviceId,
      ids: ids,
      blobShas: blobShas,
    );
  }

  /// Creates the `SYN-F1-SCHEMA-V1` variant (`format_version = 1, schema_version = 1`,
  /// without `sync_conflicts`, `outbox_ops.base_revision`/`op_origin`, or
  /// `sync_devices.last_seen_at`, `SPK-FV-05` §6.3 #12).
  static Future<SynF1StdFixture> createSchemaV1Variant(
    Directory vaultDir, {
    BlinkChannel channel = BlinkChannel.blinkDev,
  }) async {
    const ids = SynF1Ids();
    const vaultId = '019392a0-0000-7000-8000-000000000101';
    const deviceId = '019392a0-0000-7000-8000-000000000102';

    await vaultDir.create(recursive: true);
    final dbDir = Directory(p.join(vaultDir.path, 'db'));
    await dbDir.create(recursive: true);
    await Directory(p.join(vaultDir.path, 'blobs')).create(recursive: true);
    await Directory(p.join(vaultDir.path, 'index')).create(recursive: true);

    await File(p.join(vaultDir.path, 'vault.json')).writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(<String, Object?>{'format_version': 1, 'schema_version': 1, 'vault_id': vaultId, 'channel': channel.wireValue, 'created_at_utc': '2026-01-01T00:00:00.000Z'})}\n',
    );

    final db = sqlite3.open(p.join(dbDir.path, 'blink.db'));
    try {
      db.execute('''
CREATE TABLE vault_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE raw_entries (
  id TEXT PRIMARY KEY,
  entry_kind TEXT NOT NULL,
  body_md TEXT NOT NULL,
  audio_blob_sha256 TEXT NULL,
  image_blob_sha256s TEXT NOT NULL DEFAULT '[]',
  source_ref_id TEXT NULL,
  capture_origin TEXT NOT NULL,
  privacy_level TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 1,
  hlc_ts TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT NULL
);
CREATE TABLE raw_tasks (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  status TEXT NOT NULL,
  origin_entry_id TEXT NULL,
  origin_annotation_id TEXT NULL,
  origin_line_index INTEGER NULL,
  focus_date TEXT NULL,
  completed_at TEXT NULL,
  privacy_level TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 1,
  hlc_ts TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT NULL
);
CREATE TABLE media_blobs (
  sha256 TEXT PRIMARY KEY,
  mime_type TEXT NOT NULL,
  byte_size INTEGER NOT NULL,
  width INTEGER NULL,
  height INTEGER NULL,
  duration_ms INTEGER NULL,
  storage_rel_path TEXT NOT NULL,
  created_at TEXT NOT NULL
);
CREATE TABLE sync_oplog (
  seq_id INTEGER PRIMARY KEY AUTOINCREMENT,
  device_id TEXT NOT NULL,
  client_op_id TEXT NOT NULL,
  hlc_ts TEXT NOT NULL,
  base_revision INTEGER NOT NULL DEFAULT 0,
  entity_layer TEXT NOT NULL,
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  op_type TEXT NOT NULL,
  op_origin TEXT NOT NULL,
  privacy_level TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  created_at TEXT NOT NULL
);
CREATE TABLE outbox_ops (
  client_op_id TEXT PRIMARY KEY,
  device_id TEXT NOT NULL,
  hlc_ts TEXT NOT NULL,
  entity_layer TEXT NOT NULL,
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  op_type TEXT NOT NULL,
  privacy_level TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  created_at TEXT NOT NULL
);
CREATE TABLE sync_devices (
  device_id TEXT PRIMARY KEY,
  device_name TEXT NOT NULL,
  token_sha256 TEXT NOT NULL,
  revoked_at TEXT NULL,
  created_at TEXT NOT NULL
);
CREATE TABLE editor_drafts (
  draft_key TEXT PRIMARY KEY,
  body_md TEXT NOT NULL,
  entry_kind TEXT NOT NULL,
  privacy_locked INTEGER NOT NULL DEFAULT 0,
  image_blob_sha256s TEXT NOT NULL DEFAULT '[]',
  updated_at TEXT NOT NULL
);
''');
      db.execute(
        "INSERT INTO vault_meta (key, value) VALUES ('schema_version', '1'), ('vault_id', ?), ('channel', ?), ('device_id', ?)",
        <Object?>[vaultId, channel.wireValue, deviceId],
      );
      db.execute(
        'INSERT INTO raw_entries '
        '(id, entry_kind, body_md, capture_origin, privacy_level, hlc_ts, created_at, updated_at) '
        "VALUES (?, 'diary', '# Schema V1 笔记\n旧结构数据完好', 'app_ui', 'normal', '0001', '2026-12-04T12:00:00.000Z', '2026-12-04T12:00:00.000Z')",
        <Object?>[ids.diaryCaseA],
      );
      db.execute(
        'INSERT INTO sync_devices (device_id, device_name, token_sha256, created_at) '
        "VALUES ('019392a0-0000-7000-8000-000000000199', 'Old-Phone', ?, '2026-12-01T00:00:00.000Z')",
        <Object?>['b' * 64],
      );
      db.execute('PRAGMA wal_checkpoint(TRUNCATE);');
    } finally {
      db.close();
    }

    return SynF1StdFixture._(
      vaultDir: vaultDir,
      vaultId: vaultId,
      deviceId: deviceId,
      ids: ids,
      blobShas: const SynF1BlobShas(
        sharedPng: '',
        audioM4a: '',
        photoWebp: '',
        trashOnlyJpg: '',
        orphanPdf: '',
        customBin: '',
        missingFile: '',
      ),
    );
  }
}

final class SynF1Ids {
  const SynF1Ids();

  final String memoSameSecA = '019392a0-0100-7000-8000-000000000001';
  final String memoSameSecB = '019392a0-0100-7000-8000-000000000002';
  final String memoCrossYear = '019392a0-0100-7000-8000-000000000003';
  final String memoExplicitOffset = '019392a0-0100-7000-8000-000000000004';
  final String memoVoice = '019392a0-0100-7000-8000-000000000005';
  final String memoPhoto = '019392a0-0100-7000-8000-000000000006';
  final String memoMissingBlob = '019392a0-0100-7000-8000-000000000007';

  final String diaryDupA = '019392a0-0200-7000-8000-000000000001';
  final String diaryDupB = '019392a0-0200-7000-8000-000000000002';
  final String diaryCaseA = '019392a0-0200-7000-8000-000000000003';
  final String diaryCaseB = '019392a0-0200-7000-8000-000000000004';
  final String diaryIllegalChars = '019392a0-0200-7000-8000-000000000005';
  final String diaryReservedCon = '019392a0-0200-7000-8000-000000000006';
  final String diaryReservedAux = '019392a0-0200-7000-8000-000000000007';
  final String diaryBlank = '019392a0-0200-7000-8000-000000000008';
  final String diaryLongTitle = '019392a0-0200-7000-8000-000000000009';
  final String diaryLinksAndTasks = '019392a0-0200-7000-8000-000000000010';

  final String privAlreadyTagged = '019392a0-0300-7000-8000-000000000001';
  final String privNoTag = '019392a0-0300-7000-8000-000000000002';
  final String privOnlyInFence = '019392a0-0300-7000-8000-000000000003';
  final String privUnclosedFence = '019392a0-0300-7000-8000-000000000004';

  final String trashedMemo = '019392a0-0400-7000-8000-000000000001';
  final String trashedPrivateDiary = '019392a0-0400-7000-8000-000000000002';

  final String conflictCopyEntry = '019392a0-0500-7000-8000-000000000001';
  final String openConflict = '019392a0-0500-7000-8000-000000000010';
  final String resolvedConflict = '019392a0-0500-7000-8000-000000000011';
  final String bookSource = '019392a0-0600-7000-8000-000000000001';
}

final class SynF1BlobShas {
  const SynF1BlobShas({
    required this.sharedPng,
    required this.audioM4a,
    required this.photoWebp,
    required this.trashOnlyJpg,
    required this.orphanPdf,
    required this.customBin,
    required this.missingFile,
  });

  final String sharedPng;
  final String audioM4a;
  final String photoWebp;
  final String trashOnlyJpg;
  final String orphanPdf;
  final String customBin;
  final String missingFile;
}
