import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sq;
import 'package:test/test.dart';

void main() {
  const bfm = BfmEngine();

  group('BfmEngine single-pass extractForIndex & fast-path regression (SPK-FV-02)', () {
    test('extractForIndex matches parse() and toPlainText() across all golden BFM conformance cases', () {
      final fixtureFile = File('test/fixtures/bfm_conformance.json');
      final raw =
          jsonDecode(fixtureFile.readAsStringSync()) as Map<String, Object?>;
      final cases = (raw['cases'] as List<Object?>)
          .cast<Map<String, Object?>>();

      for (final testCase in cases) {
        final name = testCase['name'] as String;
        final input = testCase['input'] as String;
        final parsed = bfm.parse(input);
        final plain = bfm.toPlainText(input);
        final extracted = bfm.extractForIndex(input);

        expect(extracted.document.tags, equals(parsed.tags), reason: name);
        expect(
          extracted.document.hasPrivateToken,
          equals(parsed.hasPrivateToken),
          reason: name,
        );
        expect(extracted.document.links, equals(parsed.links), reason: name);
        expect(extracted.document.tasks, equals(parsed.tasks), reason: name);
        expect(
          extracted.document.timestamps,
          equals(parsed.timestamps),
          reason: name,
        );
        expect(
          extracted.document.aiEmbedIds,
          equals(parsed.aiEmbedIds),
          reason: name,
        );
        expect(
          extracted.document.sourceRefId,
          equals(parsed.sourceRefId),
          reason: name,
        );
        expect(
          extracted.document.isSimpleFastPath,
          equals(parsed.isSimpleFastPath),
          reason: name,
        );
        expect(extracted.plainText, equals(plain), reason: name);
      }
    });

    test('extractForIndex yields exact UTF-16 substring offsets across CRLF and complex inline syntax', () {
      final entryId = generateUuidV7();
      final aiId = generateUuidV7();
      final blobSha = 'a' * 64;
      final md =
          '# 主标题\r\n'
          '普通段落没有任何特殊语法。\r\n'
          '链接 [[笔记/架构|架构]] 与 ![[附件/图 (2).png]] 与 [相对](../a (1).md#h1 "标题")\r\n'
          '旧写法 [[entry:$entryId|旧条]] 与 ![](blink-blob://$blobSha) 与 ![[ai:$aiId|卡片]]\r\n'
          '```md\r\n'
          '[[代码围栏内不提取]]\r\n'
          '```\r\n'
          '## 次标题\r\n';

      final extracted = bfm.extractForIndex(md);
      expect(extracted.title, '主标题');
      expect(
        extracted.headings.map((h) => (h.level, h.title)).toList(),
        <Object>[(1, '主标题'), (2, '次标题')],
      );
      expect(extracted.linkOccurrences, hasLength(6));
      for (final occ in extracted.linkOccurrences) {
        expect(
          md.substring(occ.startOffset, occ.endOffset),
          equals(occ.rawMatch),
          reason: 'exact UTF-16 offset for ${occ.rawMatch}',
        );
      }
      expect(extracted.linkOccurrences[0].kind, BfmRawLinkKind.wikilink);
      expect(extracted.linkOccurrences[1].kind, BfmRawLinkKind.wikiEmbed);
      expect(extracted.linkOccurrences[2].kind, BfmRawLinkKind.markdownLink);
      expect(extracted.linkOccurrences[2].rawTarget, '../a (1).md');
      expect(extracted.linkOccurrences[2].anchor, 'h1');
      expect(extracted.linkOccurrences[2].title, '标题');
      expect(extracted.linkOccurrences[3].kind, BfmRawLinkKind.legacyEntry);
      expect(extracted.linkOccurrences[4].kind, BfmRawLinkKind.legacyBlob);
      expect(extracted.linkOccurrences[5].kind, BfmRawLinkKind.aiEmbed);
    });
  });

  group('fts_doc_map O(1) rowid deletion regression (SPK-FV-02)', () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('blink_fts_map_test_');
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('format 1 VaultManager maintains fts_doc_map on create, update, privacy downgrade, delete, and legacy unmapped backfill', () async {
      final dir = Directory(p.join(tempRoot.path, 'f1_fts_map'));
      final vault = await VaultManager.open(
        VaultConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          enableMirrorExporter: false,
        ),
      );

      final e1 = await vault.raw.createEntry(bodyMd: '第一版架构设计讨论');
      final e2 = await vault.raw.createEntry(bodyMd: '私密记录内容 #private');
      await vault.checkpointAndClose();

      // Inspect fts.db directly to verify `fts_doc_map` tracks both rows.
      final ftsFile = File(p.join(dir.path, 'index', 'fts.db'));
      var rawFts = sq.sqlite3.open(ftsFile.path);
      var mapRows = rawFts.select(
        'SELECT doc_id, is_private, fts_rowid FROM fts_doc_map ORDER BY doc_id',
      );
      expect(mapRows, hasLength(2));
      final mapById = <String, (int, int)>{
        for (final r in mapRows)
          r['doc_id'] as String: (
            r['is_private'] as int,
            r['fts_rowid'] as int,
          ),
      };
      expect(mapById[e1.id]?.$1, 0);
      expect(mapById[e2.id]?.$1, 1);

      // Simulate a legacy unmapped fts.db (empty fts_doc_map & missing doc_map_ready)
      // to prove one-time automatic backfill works without leaving orphans.
      rawFts.execute('DELETE FROM fts_doc_map;');
      rawFts.execute("DELETE FROM fts_meta WHERE key = 'doc_map_ready';");
      rawFts.close();

      final reopened = await VaultManager.open(
        VaultConfig(
          vaultDir: dir,
          expectedChannel: BlinkChannel.blinkDev,
          enableMirrorExporter: false,
        ),
      );
      addTearDown(reopened.checkpointAndClose);

      // Update e1 & explicitly downgrade e2 from private -> normal.
      await reopened.raw.updateEntry(id: e1.id, bodyMd: '第二版全新架构方案');
      await reopened.raw.updateEntry(
        id: e2.id,
        bodyMd: '已公开的记录内容',
        privacyLocked: false,
        allowPrivacyDowngrade: true,
      );

      // Old text from e1 must be gone (no stale duplicate row in fts_normal).
      expect(await reopened.search.search('第一版'), isEmpty);
      expect(
        (await reopened.search.search('第二版')).map((h) => h.docId),
        equals(<String>[e1.id]),
      );
      // e2 moved cleanly from fts_private to fts_normal.
      expect(
        (await reopened.search.search(
          '已公开的记录内容',
          scope: PrivacyScope.normalOnly,
        )).map((h) => h.docId),
        equals(<String>[e2.id]),
      );

      await reopened.raw.softDeleteEntry(e1.id);
      expect(await reopened.search.search('第二版'), isEmpty);
    });

    test('format 2 FileVaultSearchService updates and removes hundreds of docs via fts_doc_map with zero orphan rows', () async {
      final vault = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory(p.join(tempRoot.path, 'f2_fts_map')),
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'BenchHost',
        ),
      );
      addTearDown(vault.close);

      // Insert 300 files (250 normal, 50 private) in a single batch and update/remove 100.
      final records = <VaultFileRecord>[];
      for (var i = 0; i < 300; i++) {
        final isPriv = i >= 250;
        final rec = vault.index.insert(
          NewVaultFile(
            osRelPath: isPriv ? '私密/p_$i.md' : '笔记/n_$i.md',
            byteSize: 32,
            mtimeMs: 1700000000000 + i,
          ),
        );
        vault.writeTransaction<void>((db) {
          db.execute(
            'INSERT INTO file_privacy (file_id, privacy_level, privacy_source, updated_at) '
            'VALUES (?, ?, ?, ?)',
            <Object?>[
              rec.fileId,
              isPriv ? 'private' : 'normal',
              isPriv ? 'tag' : null,
              DateTime.utc(2026, 12, 5).toIso8601String(),
            ],
          );
        });
        records.add(rec);
      }

      vault.search.runBatchSync((batch) {
        for (var i = 0; i < records.length; i++) {
          batch.upsertFile(
            records[i],
            plainText: '初始正文词条 tokenOld$i 中文检索样本',
            isPrivate: i >= 250,
            title: '文档$i',
          );
        }
      });

      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_doc_map')
            .first['c'],
        300,
      );
      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_normal')
            .first['c'],
        250,
      );
      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_private')
            .first['c'],
        50,
      );

      // Update 50 normal docs, migrate 20 private -> normal, remove 30 docs.
      vault.search.runBatchSync((batch) {
        for (var i = 0; i < 50; i++) {
          batch.upsertFile(
            records[i],
            plainText: '更新后正文 tokenNew$i',
            isPrivate: false,
          );
        }
        for (var i = 250; i < 270; i++) {
          batch.upsertFile(
            records[i],
            plainText: '降级后公开内容 tokenPub$i',
            isPrivate: false,
          );
        }
        for (var i = 50; i < 80; i++) {
          batch.removeFile(records[i].fileId);
        }
      });

      // Verify exact row counts with zero stale FTS rows.
      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_doc_map')
            .first['c'],
        270,
      );
      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_normal')
            .first['c'],
        240, // 250 - 30 removed + 20 migrated
      );
      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_private')
            .first['c'],
        30, // 50 - 20 migrated
      );
      expect(await vault.search.search('tokenOld0'), isEmpty);
      expect(
        (await vault.search.search('tokenNew0')).map((h) => h.fileId),
        equals(<String>[records[0].fileId]),
      );
      expect(await vault.search.search('tokenOld55'), isEmpty);
    });

    test('BfmEngine.extractForIndex handles unclosed [[, nested images/wikilinks in standard links, and inline code in labels', () {
      const bfm = BfmEngine();
      final extracted = bfm.extractForIndex(
        '草稿 [[未闭合 后来引用 [[机密目标]]\n'
        '[![badge](secret_badge.png)](https://example.com)\n'
        '[点我 [[机密目标]]](https://example.com)\n'
        '[看 `[[fake]]` 和 [[real]]](https://example.com)\n'
        '[`code`](secret.md)\n',
      );

      final targets = extracted.linkOccurrences
          .map((o) => '${o.kind.wireValue}:${o.rawTarget}')
          .toList();
      expect(
        targets,
        equals(<String>[
          'wikilink:机密目标',
          'markdown_image:secret_badge.png',
          'wikilink:机密目标',
          'wikilink:real',
          'markdown_link:secret.md',
        ]),
      );
    });

    test('SqliteFileVaultSearchService paginates past limit * 4 when filtering by mode', () async {
      final vault = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory(p.join(tempRoot.path, 'v_search_mode_paging')),
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'SearchPagingHost',
          clock: () => DateTime(2026, 12, 5, 12, 0, 0),
        ),
      );
      addTearDown(vault.close);

      // Create 35 high-scoring notes matching `SharedPagingToken`, far more than
      // `limit * 4 = 20`, plus 1 blink matching the same keyword.
      for (var i = 0; i < 35; i++) {
        await vault.repository.createNote(
          title: '高分笔记$i',
          bodyMd:
              '# SharedPagingToken 高分笔记$i\n'
              'SharedPagingToken SharedPagingToken SharedPagingToken 正文 $i\n',
        );
      }
      final blink = await vault.repository.createBlink(
        bodyMd: '这是一条包含 SharedPagingToken 的小记',
      );

      final hits = await vault.search.search(
        'SharedPagingToken',
        mode: FileVaultMode.blinks,
        limit: 5,
      );
      expect(hits.map((h) => h.fileId), equals(<String>[blink.fileId]));
    });
  });
}
