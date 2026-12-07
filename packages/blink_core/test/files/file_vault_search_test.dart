import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp(
      'blink_core_fts_search_test_',
    );
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  group(
    'Isolated CJK FTS5 (`.blink/index/fts.db`) & INV-09 derived rebuild',
    () {
      test(
        'pretokenizes CJK + Latin and safely escapes FTS5 operator queries',
        () {
          expect(
            cjkFtsPretokenize('系统思考与Flutter设计'),
            equals('系 统 思 考 与 Flutter 设 计'),
          );
          expect(
            buildSafeFtsMatchQuery('系统思考 Flutter'),
            equals('"系 统 思 考" "Flutter"'),
          );
          expect(
            buildSafeFtsMatchQuery('NOT OR "a*":^()'),
            equals('"NOT" "OR" "a"'),
          );
          expect(buildSafeFtsMatchQuery('   *** :::   '), isEmpty);
        },
      );

      test('searches single char, bigram, long CJK phrase, mixed queries, isolates #private, and rebuilds cleanly (INV-09)', () async {
        final vaultDir = Directory(p.join(tempRoot.path, 'vault-fts'));
        final vault = await FileVault.create(
          FileVaultConfig(
            vaultDir: vaultDir,
            expectedChannel: BlinkChannel.blinkDev,
            deviceName: 'SearchTestHost',
          ),
        );
        addTearDown(vault.checkpointAndClose);

        const body1 = '深入学习系统思考与本地优先 Flutter 架构 #架构/设计';
        const body2 = '今日私密随笔：心流状态复盘 #private';

        final f1 = await vault.repository.createNote(
          title: '架构笔记',
          bodyMd: body1,
        );
        final f2 = await vault.repository.createBlink(bodyMd: body2);

        // Long Chinese phrase match.
        final hitsPhrase = await vault.search.search('系统思考');
        expect(hitsPhrase.map((h) => h.fileId), contains(f1.fileId));

        // Bigram match.
        final hitsBigram = await vault.search.search('架构');
        expect(hitsBigram.map((h) => h.fileId), contains(f1.fileId));

        // Mixed CJK + English match.
        final hitsMixed = await vault.search.search('本地优先 Flutter');
        expect(hitsMixed.map((h) => h.fileId), contains(f1.fileId));

        // Single Chinese character match.
        final hitsSingle = await vault.search.search('构');
        expect(hitsSingle.map((h) => h.fileId), contains(f1.fileId));

        // FTS5 operator injection safety (must NOT throw SQLite syntax error).
        final injectionHits = await vault.search.search(
          '系统* OR "NOT" (foo:bar)',
        );
        expect(injectionHits, isA<List<FileSearchHit>>());

        // Privacy isolation between fts_normal and fts_private (`INV-03`).
        expect(
          await vault.search.search('心流状态', scope: PrivacyScope.normalOnly),
          isEmpty,
        );
        expect(
          (await vault.search.search(
            '心流状态',
            scope: PrivacyScope.localWithPrivate,
          )).map((h) => h.fileId),
          contains(f2.fileId),
        );

        // INV-09: Full rebuild wipes `.blink/index/` & derived tables and
        // reconstructs FTS cleanly without modifying raw files on disk.
        await vault.derivations.rebuildAll();
        expect(
          await vault.layout.fileOf(f1.osRelPath).readAsString(),
          equals(body1),
        );
        expect(
          await vault.layout.fileOf(f2.osRelPath).readAsString(),
          equals(body2),
        );
        expect(
          (await vault.search.search('系统思考')).map((h) => h.fileId),
          contains(f1.fileId),
        );
        expect(
          await vault.search.search('心流状态', scope: PrivacyScope.normalOnly),
          isEmpty,
        );
        expect(
          (await vault.search.search(
            '心流状态',
            scope: PrivacyScope.localWithPrivate,
          )).map((h) => h.fileId),
          contains(f2.fileId),
        );
      });
    },
  );
}
