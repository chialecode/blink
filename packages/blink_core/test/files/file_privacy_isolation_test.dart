import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_fv_privacy_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  FileVaultConfig configFor(
    Directory dir, {
    VaultWatcherConfig watcherConfig = const VaultWatcherConfig(
      debounce: Duration(milliseconds: 50),
      maxBatchWait: Duration(milliseconds: 200),
    ),
  }) => FileVaultConfig(
    vaultDir: dir,
    expectedChannel: BlinkChannel.blinkDev,
    deviceName: 'PrivacyHost',
    watcherConfig: watcherConfig,
  );

  group('Sticky Privacy Lifecycle (tag / folder / referenced / sticky)', () {
    test('external deletion of #private stays sticky private, logs review event, stays out of fts_normal & normal views, and supports keepPrivateAndRestoreTag or explicit downgrade', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_tag_sticky'))),
      );
      addTearDown(vault.close);

      final secret = await vault.repository.createNote(
        title: '机密日记',
        bodyMd: '# 机密日记\n银行暗语 AlphaSecret99 #private #日记\n- [ ] 私密待办\n',
      );
      expect(
        vault.privacy.getPrivacy(secret.fileId).privacyLevel,
        PrivacyLevel.private,
      );
      expect(
        vault.privacy.getPrivacy(secret.fileId).source,
        FilePrivacySource.tag,
      );

      // External editor deletes `#private` from disk!
      await vault.layout
          .fileOf(secret.osRelPath)
          .writeAsString('# 机密日记\n银行暗语 AlphaSecret99 #日记\n- [ ] 私密待办\n');

      final (:scan, :derivation) = await vault.scanAndDerive();
      expect(scan.modified, 1);
      expect(derivation.privacyReviewEvents, hasLength(1));
      expect(
        derivation.privacyReviewEvents.single.reason,
        PrivacyReviewReason.tagRemoved,
      );

      // Still private (`sticky`)!
      final privState = vault.privacy.getPrivacy(secret.fileId);
      expect(privState.isPrivate, isTrue);
      expect(privState.source, FilePrivacySource.sticky);

      // Zero leakage into fts_normal, v_normal_*, or default externalAi (`normalOnly`).
      expect(
        await vault.search.search(
          'AlphaSecret99',
          scope: PrivacyScope.normalOnly,
        ),
        isEmpty,
      );
      expect(
        (await vault.search.search(
          'AlphaSecret99',
          scope: PrivacyScope.localWithPrivate,
        )).map((h) => h.fileId),
        contains(secret.fileId),
      );
      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_normal')
            .first['c'],
        0,
      );
      expect(vault.externalAi.getFile(secret.fileId), isNull);
      expect(
        () => vault.externalAi.requireFile(secret.fileId),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.notFound,
          ),
        ),
      );
      expect(vault.externalAi.listTasks(), isEmpty);
      expect(vault.externalAi.listTagCounts(), isEmpty);
      expect(
        vault.mainDatabase
            .select('SELECT COUNT(*) AS c FROM v_normal_vault_files')
            .first['c'],
        0,
      );

      // Option 1: user chooses "保持私密并写回标记".
      final restored = await vault.privacy.keepPrivateAndRestoreTag(
        secret.fileId,
      );
      expect(restored.isPrivate, isTrue);
      expect(restored.source, FilePrivacySource.tag);
      expect(
        vault.privacy.listPendingReviewEvents(fileId: secret.fileId),
        isEmpty,
      );
      expect(
        await vault.layout.fileOf(secret.osRelPath).readAsString(),
        contains('#private'),
      );

      // Downgrade WITHOUT `allowPrivacyDowngrade: true` is blocked!
      await expectLater(
        () => vault.privacy.downgradeFilePrivacy(
          secret.fileId,
          allowPrivacyDowngrade: false,
        ),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.privacyBlocked,
          ),
        ),
      );

      // Explicit UI downgrade (`allowPrivacyDowngrade: true`) strips `#private`,
      // transitions to `normal`, and migrates FTS from `fts_private` -> `fts_normal`.
      final downgraded = await vault.privacy.downgradeFilePrivacy(
        secret.fileId,
        allowPrivacyDowngrade: true,
      );
      expect(downgraded.isPrivate, isFalse);
      expect(
        await vault.layout.fileOf(secret.osRelPath).readAsString(),
        isNot(contains('#private')),
      );
      expect(
        (await vault.search.search(
          'AlphaSecret99',
          scope: PrivacyScope.normalOnly,
        )).map((h) => h.fileId),
        contains(secret.fileId),
      );
      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_private')
            .first['c'],
        0,
      );
      expect(vault.externalAi.getFile(secret.fileId)?.fileId, secret.fileId);
    });

    test('recursive .blink-private folders hide marker, latch sticky on external move-out or marker removal, and block downgrade while still inside private folder', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_folder_priv'))),
      );
      addTearDown(vault.close);

      // Mark folder `保密` as private before adding nested files.
      await vault.privacy.setFolderPrivate('保密', isPrivate: true);
      expect(vault.layout.fileOf('保密/.blink-private').existsSync(), isTrue);

      // Marker is indexed in `vault_files` (for sync) but hidden from modes & normal views!
      expect(vault.index.activeByOsRelPath('保密/.blink-private'), isNotNull);
      expect(vault.repository.listFiles(mode: FileVaultMode.files), isEmpty);
      expect(
        vault.mainDatabase
            .select('SELECT COUNT(*) AS c FROM v_normal_vault_files')
            .first['c'],
        0,
      );

      // Nested subfolder inherits `.blink-private` recursively.
      final nestedNote = await vault.repository.createNote(
        title: '财务规划',
        bodyMd: '# 财务规划\n无标签但在私密子目录内 FolderSecret77\n',
        folderOsRelPath: '保密/2026/子目录',
      );
      expect(
        vault.privacy.getPrivacy(nestedNote.fileId).source,
        FilePrivacySource.folder,
      );
      expect(
        await vault.search.search(
          'FolderSecret77',
          scope: PrivacyScope.normalOnly,
        ),
        isEmpty,
      );

      // Cannot downgrade while file still sits inside a `.blink-private` folder.
      await expectLater(
        () => vault.privacy.downgradeFilePrivacy(
          nestedNote.fileId,
          allowPrivacyDowngrade: true,
        ),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.privacyBlocked,
          ),
        ),
      );

      // External move OUT of private folder keeps sticky privacy + logs review event!
      await vault.layout.directoryOf('公开').create(recursive: true);
      await vault.layout
          .fileOf(nestedNote.osRelPath)
          .rename(vault.layout.fileOf('公开/财务规划.md').path);

      final (:scan, :derivation) = await vault.scanAndDerive();
      expect(scan.moved, 1);
      final afterMoveOut = vault.privacy.getPrivacy(nestedNote.fileId);
      expect(afterMoveOut.isPrivate, isTrue);
      expect(afterMoveOut.source, FilePrivacySource.sticky);
      expect(
        derivation.privacyReviewEvents.any(
          (e) =>
              e.fileId == nestedNote.fileId &&
              e.reason == PrivacyReviewReason.movedOutOfPrivateFolder,
        ),
        isTrue,
      );
      expect(
        await vault.search.search(
          'FolderSecret77',
          scope: PrivacyScope.normalOnly,
        ),
        isEmpty,
      );

      // Now that it is outside the private folder, explicit downgrade succeeds.
      final downgraded = await vault.privacy.downgradeFilePrivacy(
        nestedNote.fileId,
        allowPrivacyDowngrade: true,
      );
      expect(downgraded.isPrivate, isFalse);
      expect(
        (await vault.search.search(
          'FolderSecret77',
          scope: PrivacyScope.normalOnly,
        )).map((h) => h.fileId),
        contains(nestedNote.fileId),
      );

      // Also test external deletion of `.blink-private` keeps remaining files sticky!
      final secondInPrivate = await vault.repository.createNote(
        title: '另一私密',
        bodyMd: 'SecondFolderSecret88\n',
        folderOsRelPath: '保密',
      );
      expect(
        vault.privacy.getPrivacy(secondInPrivate.fileId).source,
        FilePrivacySource.folder,
      );
      await vault.layout.fileOf('保密/.blink-private').delete();
      final afterMarkerDel = await vault.scanAndDerive();
      expect(
        vault.privacy.getPrivacy(secondInPrivate.fileId).source,
        FilePrivacySource.sticky,
      );
      expect(
        afterMarkerDel.derivation.privacyReviewEvents.any(
          (e) =>
              e.fileId == secondInPrivate.fileId &&
              e.reason == PrivacyReviewReason.privateMarkerRemoved,
        ),
        isTrue,
      );
      expect(
        await vault.search.search(
          'SecondFolderSecret88',
          scope: PrivacyScope.normalOnly,
        ),
        isEmpty,
      );
    });

    test('media referenced by a private note becomes referenced-private, stays sticky when unreferenced, and requires explicit downgrade', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_ref_media'))),
      );
      addTearDown(vault.close);

      final media = await vault.repository.saveAttachment(
        bytes: Uint8List.fromList(utf8.encode('private-photo-bytes')),
        fileName: '证件照.png',
      );
      expect(vault.privacy.getPrivacy(media.file.fileId).isPrivate, isFalse);

      // Private note embeds the media -> media becomes `private(referenced)`!
      final privNote = await vault.repository.createNote(
        title: '证件记录',
        bodyMd: '# 证件记录 #private\n${media.embedMarkdown}\n',
      );
      expect(
        vault.privacy.getPrivacy(media.file.fileId).privacyLevel,
        PrivacyLevel.private,
      );
      expect(
        vault.privacy.getPrivacy(media.file.fileId).source,
        FilePrivacySource.referenced,
      );
      // Hidden from normal_only views & external AI!
      expect(vault.externalAi.getFile(media.file.fileId), isNull);
      expect(vault.externalAi.listFiles(mode: FileVaultMode.media), isEmpty);

      // Refuses downgrading media while private note still references it.
      await expectLater(
        () => vault.privacy.downgradeFilePrivacy(
          media.file.fileId,
          allowPrivacyDowngrade: true,
        ),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.privacyBlocked,
          ),
        ),
      );

      // Remove the link from the private note -> media stays sticky private + review event!
      await vault.repository.updateMarkdownFile(
        fileId: privNote.fileId,
        bodyMd: '# 证件记录 #private\n已移除图片引用\n',
      );
      final mediaAfterUnref = vault.privacy.getPrivacy(media.file.fileId);
      expect(mediaAfterUnref.isPrivate, isTrue);
      expect(mediaAfterUnref.source, FilePrivacySource.sticky);
      expect(
        vault.privacy
            .listPendingReviewEvents(fileId: media.file.fileId)
            .single
            .reason,
        PrivacyReviewReason.unreferencedByPrivate,
      );
      expect(vault.externalAi.getFile(media.file.fileId), isNull);

      // Explicit UI downgrade on media now succeeds.
      final mediaDowngraded = await vault.privacy.downgradeFilePrivacy(
        media.file.fileId,
        allowPrivacyDowngrade: true,
      );
      expect(mediaDowngraded.isPrivate, isFalse);
      expect(
        vault.externalAi.getFile(media.file.fileId)?.fileId,
        media.file.fileId,
      );
    });

    test('v_normal_* views and FileVaultExternalAiRepository leak zero bytes of private targets, redact cross-privacy refs, and strip private candidates from ambiguous links', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_external_ai'))),
      );
      addTearDown(vault.close);

      final pubDup = await vault.repository.createNote(
        title: '计划',
        bodyMd: '# 公开计划\n',
        folderOsRelPath: '笔记/公开',
      );
      final privDup = await vault.repository.createNote(
        title: '计划',
        bodyMd: '# 私密计划 #private\n顶级机密内容\n',
        folderOsRelPath: '笔记/隐藏',
      );
      final privTarget = await vault.repository.createNote(
        title: '机密目标',
        bodyMd: '# 机密目标 #private\n',
        folderOsRelPath: '笔记/隐藏',
      );
      final normalRef = await vault.repository.createNote(
        title: '公开笔记',
        bodyMd:
            '# 公开笔记\n'
            '指向私密：[[机密目标|私密别名]]\n'
            '同名引用：[[计划]]\n'
            '普通内容可见\n',
        folderOsRelPath: '笔记/公开',
      );

      // Direct SQL check on `v_normal_file_links`: no private target or candidate IDs!
      final normalLinkRows = vault.mainDatabase.select(
        'SELECT target_file_id, candidates_json FROM v_normal_file_links',
      );
      for (final row in normalLinkRows) {
        expect(row['target_file_id'], isNot(privTarget.fileId));
        expect(row['target_file_id'], isNot(privDup.fileId));
        final candJson = row['candidates_json'] as String?;
        if (candJson != null) {
          expect(candJson, isNot(contains(privDup.fileId)));
          expect(candJson, contains(pubDup.fileId));
        }
      }

      // External AI `normalOnly`: redacts cross-privacy links in normal notes!
      final redacted = await vault.externalAi.readFileText(normalRef.fileId);
      expect(redacted, contains('普通内容可见'));
      expect(redacted, isNot(contains('机密目标')));
      expect(redacted, isNot(contains('私密别名')));
      expect(redacted, contains('[private-ref]'));

      // External AI `localWithPrivate`: can read private notes cleanly.
      final privAi = vault.externalAiWithScope(PrivacyScope.localWithPrivate);
      expect(await privAi.readFileText(privDup.fileId), contains('顶级机密内容'));
    });

    test('watcher loopback auto-derives external #private deletion into sticky privacy without losing fts_private isolation', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_watch_priv'))),
      );
      addTearDown(vault.close);

      final secret = await vault.repository.createNote(
        title: '实时监视私密',
        bodyMd: '# 实时监视私密\nWatchSecret55 #private\n',
      );
      final reports = <DerivationReport>[];
      final sub = vault.derivationReports.listen(reports.add);
      addTearDown(sub.cancel);

      await vault.startWatching();
      await vault.layout
          .fileOf(secret.osRelPath)
          .writeAsString('# 实时监视私密\nWatchSecret55 外部删除标签\n');

      final deadline = DateTime.now().add(const Duration(seconds: 8));
      while (vault.privacy.getPrivacy(secret.fileId).source !=
          FilePrivacySource.sticky) {
        if (DateTime.now().isAfter(deadline)) {
          fail('Timed out waiting for watcher derivation');
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }

      expect(vault.privacy.getPrivacy(secret.fileId).isPrivate, isTrue);
      expect(
        await vault.search.search(
          'WatchSecret55',
          scope: PrivacyScope.normalOnly,
        ),
        isEmpty,
      );
      expect(
        (await vault.search.search(
          '外部删除标签',
          scope: PrivacyScope.localWithPrivate,
        )).map((h) => h.fileId),
        contains(secret.fileId),
      );
      await vault.stopWatching();
    });
  });
}
