import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_fv_links_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  FileVaultConfig configFor(Directory dir) => FileVaultConfig(
    vaultDir: dir,
    expectedChannel: BlinkChannel.blinkDev,
    deviceName: 'TestHost',
  );

  group('Relative Path & Legacy Link Resolution', () {
    test('resolves vault-root wikilinks (exact path -> unique filename -> explicit ambiguity), folder-relative standard links (with parens/URL encoding), legacy syntax, and ai embeds', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_resolve'))),
      );
      addTearDown(vault.close);

      final uniqueNote = await vault.repository.createNote(
        title: '唯一主题',
        bodyMd: '# 唯一主题\n',
        folderOsRelPath: '笔记/深度',
      );
      final dup1 = await vault.repository.createNote(
        title: '同名',
        bodyMd: '# 同名一\n',
        folderOsRelPath: '笔记/甲',
      );
      final dup2 = await vault.repository.createNote(
        title: '同名',
        bodyMd: '# 同名二\n',
        folderOsRelPath: '笔记/乙',
      );
      final siblingNote = await vault.repository.createNote(
        title: '同级参考',
        bodyMd: '# 同级参考\n',
        folderOsRelPath: '笔记/工作',
      );
      final parenImg = await vault.repository.saveAttachment(
        bytes: Uint8List.fromList(utf8.encode('png-paren-payload')),
        fileName: '截图 (2).png',
        sourceNoteOsRelPath: '笔记/工作/索引.md',
        placementOverride: AttachmentPlacement.noteSubfolder,
      );

      // Prepare a migrated file carrying `legacy_entry_id`.
      final legacyEntryUuid = generateUuidV7();
      final legacyBookUuid = generateUuidV7();
      final missingLegacyUuid = generateUuidV7();
      final aiCardUuid = generateUuidV7();

      final migratedFile = await vault.layout
          .fileOf('笔记/迁移旧条.md')
          .create(recursive: true);
      await migratedFile.writeAsString('# 迁移旧条\n');
      final migratedBytes = await migratedFile.readAsBytes();
      final migratedRec = vault.index.insert(
        NewVaultFile(
          osRelPath: '笔记/迁移旧条.md',
          byteSize: migratedBytes.length,
          mtimeMs: migratedFile.statSync().modified.millisecondsSinceEpoch,
          contentSha256: sha256OfBytes(migratedBytes),
          legacyEntryId: legacyEntryUuid,
        ),
      );
      await vault.derivations.deriveFile(migratedRec.fileId);

      final hub = await vault.repository.createNote(
        title: '索引',
        folderOsRelPath: '笔记/工作',
        bodyMd:
            '# 索引\n'
            '1. 唯一短双链：[[唯一主题|别名]]\n'
            '2. 精确根路径双链：[[笔记/乙/同名]]\n'
            '3. 同名歧义双链：[[同名]]\n'
            '4. 相对标准链：[同级](./同级参考.md)\n'
            '5. 带括号相对图片：![图1](附件/截图 (2).png)\n'
            '6. URL编码图片：![图2](附件/%E6%88%AA%E5%9B%BE%20%282%29.png)\n'
            '7. 旧条目解析：[[entry:$legacyEntryUuid|旧条]]\n'
            '8. 旧条目失效：[[entry:$missingLegacyUuid|不存在]]\n'
            '9. 旧书目失效：[[book:$legacyBookUuid#p12|旧书]]\n'
            '10. 旧 Blob 解析：![](blink-blob://${parenImg.file.contentSha256})\n'
            '11. 旧 Blob 失效：![](blink-blob://${'0' * 64})\n'
            '12. AI 派生槽：![[ai:$aiCardUuid|周报]]\n'
            '13. 外链不算失效：[主页](https://example.com/docs)\n'
            '14. 代码内忽略：`[[不存在]]` 与 `[x](missing.md)`\n',
      );

      final outgoing = vault.links.listOutgoingLinks(hub.fileId);
      FileLinkRecord byLine(int line) =>
          outgoing.firstWhere((l) => l.lineIndex == line);

      // Line 1: unique filename wikilink -> resolved to uniqueNote.
      expect(byLine(1).resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(byLine(1).targetFileId, uniqueNote.fileId);
      expect(byLine(1).displayText, '别名');

      // Line 2: exact vault-root relative path -> resolved to dup2.
      expect(byLine(2).resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(byLine(2).targetFileId, dup2.fileId);

      // Line 3: ambiguous wikilink -> explicit candidate list, never guesses!
      // Sorted deterministically by Unicode rel_path (`笔记/乙/...` < `笔记/甲/...`).
      final ambig = byLine(3);
      expect(ambig.resolutionStatus, FileLinkResolutionStatus.ambiguous);
      expect(ambig.targetFileId, isNull);
      expect(
        ambig.candidateFileIds,
        equals(<String>[dup2.fileId, dup1.fileId]),
      );
      expect(
        ambig.diagnostic?.code,
        FileVaultDiagnosticCodes.linkTargetAmbiguous,
      );

      // Line 4: folder-relative standard Markdown link -> siblingNote.
      expect(byLine(4).resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(byLine(4).targetFileId, siblingNote.fileId);

      // Lines 5 & 6: standard Markdown image with parens and URL encoding -> parenImg.
      expect(byLine(5).resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(byLine(5).targetFileId, parenImg.file.fileId);
      expect(byLine(6).resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(byLine(6).targetFileId, parenImg.file.fileId);

      // Line 7: legacy entry resolved via `legacy_entry_id`.
      expect(byLine(7).syntaxKind, BfmRawLinkKind.legacyEntry);
      expect(byLine(7).resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(byLine(7).targetFileId, migratedRec.fileId);

      // Lines 8 & 9: unresolved legacy links carry legacy diagnostic.
      expect(byLine(8).resolutionStatus, FileLinkResolutionStatus.broken);
      expect(
        byLine(8).diagnostic?.code,
        FileVaultDiagnosticCodes.legacyLinkUnresolved,
      );
      expect(byLine(9).syntaxKind, BfmRawLinkKind.legacyBook);
      expect(byLine(9).resolutionStatus, FileLinkResolutionStatus.broken);
      expect(
        byLine(9).diagnostic?.code,
        FileVaultDiagnosticCodes.legacyLinkUnresolved,
      );

      // Line 10 & 11: legacy blink-blob:// resolved & broken.
      expect(byLine(10).syntaxKind, BfmRawLinkKind.legacyBlob);
      expect(byLine(10).resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(byLine(10).targetFileId, parenImg.file.fileId);
      expect(byLine(11).resolutionStatus, FileLinkResolutionStatus.broken);
      expect(
        byLine(11).diagnostic?.code,
        FileVaultDiagnosticCodes.legacyLinkUnresolved,
      );

      // Line 12: AI embed marked `derived`, never broken.
      expect(byLine(12).syntaxKind, BfmRawLinkKind.aiEmbed);
      expect(byLine(12).resolutionStatus, FileLinkResolutionStatus.derived);

      // Lines 13 & 14: external URL and inline code ignored (not broken).
      expect(outgoing.where((l) => l.lineIndex == 13), isEmpty);
      expect(outgoing.where((l) => l.lineIndex == 14), isEmpty);

      // Backlinks query matches resolved targets.
      final backlinks = vault.links.listBacklinks(uniqueNote.fileId);
      expect(backlinks.single.sourceFileId, hub.fileId);
    });
  });

  group('In-App Move/Rename Batch Rewrite & Atomic Undo', () {
    test('precomputes and atomically updates incoming links + moved note outgoing relative links, records HistoryStore, and cleanly undoes batch', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_move_undo'))),
      );
      addTearDown(vault.close);

      final refNote = await vault.repository.createNote(
        title: '参考资料',
        bodyMd: '# 参考资料\n',
        folderOsRelPath: '笔记',
      );
      final pic = await vault.repository.saveAttachment(
        bytes: Uint8List.fromList(utf8.encode('pic-bytes')),
        fileName: '示意图.png',
        sourceNoteOsRelPath: '笔记/主文档.md',
        placementOverride: AttachmentPlacement.vaultByMonth,
        now: DateTime(2026, 12, 5),
      );
      final mainOriginal =
          '# 主文档\n'
          '标准出链：[看参考](./参考资料.md#s1)\n'
          '标准图片：![图](../附件/2026/12/示意图.png)\n'
          '双链出链：[[参考资料]]\n';
      final mainNote = await vault.repository.createNote(
        title: '主文档',
        bodyMd: mainOriginal,
        folderOsRelPath: '笔记',
      );

      final callerOriginal =
          '# 调用方\n'
          '短双链：[[主文档|主]]\n'
          '路径双链：[[笔记/主文档]]\n'
          '标准入链：[打开主文档](主文档.md)\n';
      final callerNote = await vault.repository.createNote(
        title: '调用方',
        bodyMd: callerOriginal,
        folderOsRelPath: '笔记',
      );

      // Plan moving `笔记/主文档.md` -> `归档/2026/最终文档.md`.
      final plan = await vault.links.planMove(
        fromOsRelPath: mainNote.osRelPath,
        toOsRelPath: '归档/2026/最终文档.md',
      );
      expect(plan.movedFiles, hasLength(1));
      expect(plan.affectedFileCount, 2);
      // Incoming (3 in caller) + outgoing relative (2 in mainNote; wikilink stays unchanged) = 5 rewrites!
      expect(plan.affectedLinkCount, 5);
      expect(
        plan.rewrites
            .where((r) => r.direction == LinkRewriteDirection.incoming)
            .length,
        3,
      );
      expect(
        plan.rewrites
            .where((r) => r.direction == LinkRewriteDirection.outgoingRelative)
            .length,
        2,
      );

      final handle = await vault.links.executeMove(plan, updateLinks: true);
      expect(vault.layout.fileOf('笔记/主文档.md').existsSync(), isFalse);
      expect(vault.layout.fileOf('归档/2026/最终文档.md').existsSync(), isTrue);
      expect(vault.index.byId(mainNote.fileId)!.relPath, '归档/2026/最终文档.md');

      final updatedMain = await vault.layout
          .fileOf('归档/2026/最终文档.md')
          .readAsString();
      expect(updatedMain, contains('[看参考](../../笔记/参考资料.md#s1)'));
      expect(updatedMain, contains('![图](../../附件/2026/12/示意图.png)'));
      expect(updatedMain, contains('[[参考资料]]'));

      final updatedCaller = await vault.layout
          .fileOf('笔记/调用方.md')
          .readAsString();
      expect(updatedCaller, contains('[[最终文档|主]]'));
      expect(updatedCaller, contains('[[归档/2026/最终文档]]'));
      expect(updatedCaller, contains('[打开主文档](../归档/2026/最终文档.md)'));

      // All links remain cleanly resolved after move.
      expect(
        vault.links.listLinksByStatus(FileLinkResolutionStatus.broken),
        isEmpty,
      );
      expect(
        vault.links.listBacklinks(pic.file.fileId).single.sourceFileId,
        mainNote.fileId,
      );
      expect(
        vault.links
            .listBacklinks(refNote.fileId)
            .where((l) => l.sourceFileId == mainNote.fileId),
        hasLength(2),
      );

      // HistoryStore recorded both pre-rewrite and post-rewrite versions.
      expect(
        vault.history.listRevisions(mainNote.fileId).length,
        greaterThanOrEqualTo(2),
      );
      expect(
        vault.history.listRevisions(callerNote.fileId).length,
        greaterThanOrEqualTo(2),
      );

      // Undo restores exact original content + path, appending new revisions (never deleting history).
      final mainRevsBeforeUndo = vault.history
          .listRevisions(mainNote.fileId)
          .length;
      await vault.links.undoMove(handle);

      expect(vault.layout.fileOf('笔记/主文档.md').existsSync(), isTrue);
      expect(vault.layout.fileOf('归档/2026/最终文档.md').existsSync(), isFalse);
      expect(
        await vault.layout.fileOf('笔记/主文档.md').readAsString(),
        mainOriginal,
      );
      expect(
        await vault.layout.fileOf('笔记/调用方.md').readAsString(),
        callerOriginal,
      );
      expect(
        vault.history.listRevisions(mainNote.fileId).length,
        greaterThan(mainRevsBeforeUndo),
      );
      expect(
        vault.links.listLinksByStatus(FileLinkResolutionStatus.broken),
        isEmpty,
      );
    });

    test('supports case-only rename of the same file and refuses undo when a rewritten file was later edited', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_case_conflict'))),
      );
      addTearDown(vault.close);

      final a = await vault.repository.createNote(
        title: 'alpha',
        bodyMd: '# alpha\n',
      );
      final b = await vault.repository.createNote(
        title: 'caller',
        bodyMd: '见 [alpha](alpha.md)\n',
      );

      // Case-only rename is allowed (`excludeFileId`).
      final casePlan = await vault.links.planMove(
        fromOsRelPath: a.osRelPath,
        toOsRelPath: '笔记/ALPHA.md',
      );
      final handle = await vault.links.executeMove(casePlan, updateLinks: true);
      expect(vault.index.byId(a.fileId)!.relPath, '笔记/ALPHA.md');
      expect(
        await vault.layout.fileOf(b.osRelPath).readAsString(),
        '见 [alpha](ALPHA.md)\n',
      );

      // Subsequent edit on `b` blocks undo cleanly with `conflictPreserved`.
      await vault.repository.updateMarkdownFile(
        fileId: b.fileId,
        bodyMd: '见 [alpha](ALPHA.md)\n新增内容\n',
      );
      await expectLater(
        () => vault.links.undoMove(handle),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.conflictPreserved)
              .having(
                (e) => e.diagnostics.map((d) => d.code),
                'diagnostics',
                contains(FileVaultDiagnosticCodes.moveUndoConflict),
              ),
        ),
      );
    });

    test('external rename only outputs ExternalMoveLinkNotice without auto-rewriting files, and applies only after explicit confirmation', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_ext_move'))),
      );
      addTearDown(vault.close);

      final target = await vault.repository.createNote(
        title: '原始目标',
        bodyMd: '# 原始目标\n独特内容用于跨目录移动配对\n',
        folderOsRelPath: '笔记',
      );
      final referrerBody = '# 引用者\n标准链：[目标](原始目标.md)\n路径双链：[[笔记/原始目标]]\n';
      final referrer = await vault.repository.createNote(
        title: '引用者',
        bodyMd: referrerBody,
        folderOsRelPath: '笔记',
      );

      // External move on disk (e.g. file explorer or external AI).
      await vault.layout.directoryOf('归档').create(recursive: true);
      await vault.layout
          .fileOf(target.osRelPath)
          .rename(vault.layout.fileOf('归档/新目标.md').path);

      final (:scan, :derivation) = await vault.scanAndDerive();
      expect(scan.moved, 1);
      expect(derivation.externalMoveNotices, hasLength(1));

      final notice = derivation.externalMoveNotices.single;
      expect(notice.movedFileId, target.fileId);
      expect(notice.oldOsRelPath, '笔记/原始目标.md');
      expect(notice.newOsRelPath, '归档/新目标.md');
      expect(notice.affectedIncomingCount, 2);

      // Critical `INV-01` guarantee: user file was NOT auto-modified!
      expect(
        await vault.layout.fileOf(referrer.osRelPath).readAsString(),
        referrerBody,
      );
      // Derived links honestly reflect broken state until confirmed.
      expect(
        vault.links.listLinksByStatus(FileLinkResolutionStatus.broken),
        hasLength(2),
      );

      // After user clicks "更新", apply notice atomically and verify undo works.
      final undoHandle = await vault.links.applyExternalMoveNotice(notice);
      final updatedReferrer = await vault.layout
          .fileOf(referrer.osRelPath)
          .readAsString();
      expect(updatedReferrer, contains('[目标](../归档/新目标.md)'));
      expect(updatedReferrer, contains('[[归档/新目标]]'));
      expect(
        vault.links.listLinksByStatus(FileLinkResolutionStatus.broken),
        isEmpty,
      );

      await vault.links.undoMove(undoHandle);
      expect(
        await vault.layout.fileOf(referrer.osRelPath).readAsString(),
        referrerBody,
      );
    });

    test('folder move updates incoming links and outgoing relative links across the folder and undoes atomically', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_folder_move'))),
      );
      addTearDown(vault.close);

      await vault.repository.createNote(
        title: '公共规范',
        bodyMd: '# 公共规范\n',
        folderOsRelPath: '笔记',
      );
      const insideOriginal = '# 概览\n内部：[细节](detail.md)\n外部：[规范](../公共规范.md)\n';
      await vault.repository.createNote(
        title: '概览',
        bodyMd: insideOriginal,
        folderOsRelPath: '笔记/项目A',
      );
      await vault.repository.createNote(
        title: 'detail',
        bodyMd: '# 细节\n',
        folderOsRelPath: '笔记/项目A',
      );
      const outsideOriginal = '# 总览\n入口：[项目A](项目A/概览.md)\n双链：[[笔记/项目A/概览]]\n';
      await vault.repository.createNote(
        title: '总览',
        bodyMd: outsideOriginal,
        folderOsRelPath: '笔记',
      );

      final plan = await vault.links.planMove(
        fromOsRelPath: '笔记/项目A',
        toOsRelPath: '归档/2026/项目A',
      );
      expect(plan.isDirectory, isTrue);
      expect(plan.movedFiles, hasLength(2));

      final handle = await vault.links.executeMove(plan, updateLinks: true);
      final movedInside = await vault.layout
          .fileOf('归档/2026/项目A/概览.md')
          .readAsString();
      expect(movedInside, contains('[细节](detail.md)'));
      expect(movedInside, contains('[规范](../../../笔记/公共规范.md)'));

      final updatedOutside = await vault.layout
          .fileOf('笔记/总览.md')
          .readAsString();
      expect(updatedOutside, contains('[项目A](../归档/2026/项目A/概览.md)'));
      expect(updatedOutside, contains('[[归档/2026/项目A/概览]]'));
      expect(
        vault.links.listLinksByStatus(FileLinkResolutionStatus.broken),
        isEmpty,
      );

      await vault.links.undoMove(handle);
      expect(
        await vault.layout.fileOf('笔记/项目A/概览.md').readAsString(),
        insideOriginal,
      );
      expect(
        await vault.layout.fileOf('笔记/总览.md').readAsString(),
        outsideOriginal,
      );
      expect(vault.layout.directoryOf('归档/2026/项目A').existsSync(), isFalse);
    });

    test('moveToTrash re-resolves incoming links, clears backlinks, and disambiguates remaining candidates', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_trash_backlinks'))),
      );
      addTearDown(vault.close);

      final targetA = await vault.repository.createNote(
        title: '目标A',
        bodyMd: '# 目标A\n',
        folderOsRelPath: '笔记',
      );
      final dup1 = await vault.repository.createNote(
        title: '重名',
        bodyMd: '# 重名1\n',
        folderOsRelPath: '笔记/甲',
      );
      final dup2 = await vault.repository.createNote(
        title: '重名',
        bodyMd: '# 重名2\n',
        folderOsRelPath: '笔记/乙',
      );
      final ref = await vault.repository.createNote(
        title: '引用B',
        bodyMd: '# 引用B\n[[目标A]]\n[[重名]]\n',
        folderOsRelPath: '笔记',
      );

      expect(vault.links.listBacklinks(targetA.fileId), hasLength(1));
      expect(
        vault.links
            .listOutgoingLinks(ref.fileId)
            .firstWhere((l) => l.rawTarget == '重名')
            .resolutionStatus,
        FileLinkResolutionStatus.ambiguous,
      );

      // Trash targetA -> incoming link becomes broken and backlink disappears immediately.
      await vault.repository.moveToTrash(targetA.osRelPath);
      final afterTrashA = vault.links.listOutgoingLinks(ref.fileId);
      expect(
        afterTrashA.firstWhere((l) => l.rawTarget == '目标A').resolutionStatus,
        FileLinkResolutionStatus.broken,
      );
      expect(
        vault.links.listLinksByStatus(FileLinkResolutionStatus.broken),
        hasLength(1),
      );
      expect(vault.links.listBacklinks(targetA.fileId), isEmpty);

      // Trash one of two ambiguous files -> [[重名]] automatically resolves to dup2!
      await vault.repository.moveToTrash(dup1.osRelPath);
      final afterTrashDup = vault.links.listOutgoingLinks(ref.fileId);
      final dupLink = afterTrashDup.firstWhere((l) => l.rawTarget == '重名');
      expect(dupLink.resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(dupLink.targetFileId, dup2.fileId);
    });

    test('nested standard Markdown link rewrite coalesces outer + inner cleanly and standalone .blink-private move is rejected', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_nested_rewrite_marker'))),
      );
      addTearDown(vault.close);

      final img = await vault.repository.saveAttachment(
        bytes: Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47, 1, 3, 5]),
        fileName: 'badge.png',
        sourceNoteOsRelPath: '笔记/src.md',
        placementOverride: AttachmentPlacement.sameAsNote,
      );
      await vault.repository.createNote(
        title: 'dest',
        bodyMd: '# 目标\n',
        folderOsRelPath: '笔记',
      );
      const origBody = '# 源\n[![badge](badge.png)](dest.md)\n';
      final src = await vault.repository.createNote(
        title: 'src',
        bodyMd: origBody,
        folderOsRelPath: '笔记',
      );
      expect(img.file.osRelPath, '笔记/badge.png');

      // Moving `src.md` into a deeper folder changes BOTH the inner image path
      // and the outer destination path simultaneously.
      final plan = await vault.links.planMove(
        fromOsRelPath: src.osRelPath,
        toOsRelPath: '笔记/深层/src.md',
      );
      final handle = await vault.links.executeMove(plan, updateLinks: true);
      final movedText = await vault.layout
          .fileOf('笔记/深层/src.md')
          .readAsString();
      expect(movedText, contains('[![badge](../badge.png)](../dest.md)'));

      await vault.links.undoMove(handle);
      expect(await vault.layout.fileOf('笔记/src.md').readAsString(), origBody);

      // Moving a standalone `.blink-private` marker directly is rejected.
      await vault.privacy.setFolderPrivate('保密', isPrivate: true);
      await expectLater(
        vault.links.planMove(
          fromOsRelPath: '保密/.blink-private',
          toOsRelPath: '笔记/.blink-private',
        ),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.invalidArgument,
          ),
        ),
      );
    });
  });
}
