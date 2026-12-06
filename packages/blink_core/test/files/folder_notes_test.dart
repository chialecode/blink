import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('folder note pure recognition', () {
    test('recognizes direct same-name .md inside non-root folders', () {
      expect(isFolderNotePath('读书/读书.md', caseInsensitive: true), isTrue);
      expect(isFolderNotePath('读书/读书.md', caseInsensitive: false), isTrue);
      expect(isFolderNotePath('工作/项目A/项目A.md', caseInsensitive: true), isTrue);
      expect(isFolderNotePath('工作/项目A/项目A.md', caseInsensitive: false), isTrue);
      expect(
        isFolderNoteOf('工作/项目A', '工作/项目A/项目A.md', caseInsensitive: true),
        isTrue,
      );
      expect(
        folderNoteOwnerFolder('工作/项目A/项目A.md', caseInsensitive: true),
        '工作/项目A',
      );
      expect(folderNotePathForFolder('工作/项目A'), '工作/项目A/项目A.md');
      expect(folderNoteInitialBody('工作/项目A'), '# 项目A');
    });

    test('excludes vault root, non-direct descendants, and non-.md files', () {
      // Vault root never has a folder note.
      expect(isFolderNotePath('读书.md', caseInsensitive: true), isFalse);
      expect(isFolderNotePath('README.md', caseInsensitive: true), isFalse);
      expect(isFolderNotePath('index.md', caseInsensitive: true), isFalse);
      expect(isFolderNoteOf('', '读书.md', caseInsensitive: true), isFalse);
      expect(folderNoteOwnerFolder('读书.md', caseInsensitive: true), isNull);
      expect(folderNotePathForFolder(''), isNull);

      // Non-direct descendant does not qualify as ancestor's folder note.
      expect(isFolderNotePath('读书/子目录/读书.md', caseInsensitive: true), isFalse);
      expect(
        isFolderNoteOf('读书', '读书/子目录/读书.md', caseInsensitive: true),
        isFalse,
      );

      // README.md / index.md remain ordinary notes (unless parent folder is literally README/index).
      expect(isFolderNotePath('读书/README.md', caseInsensitive: true), isFalse);
      expect(isFolderNotePath('读书/index.md', caseInsensitive: true), isFalse);

      // Only `.md` qualifies, not `.markdown` or `.txt`.
      expect(
        isFolderNotePath('读书/读书.markdown', caseInsensitive: true),
        isFalse,
      );
      expect(isFolderNotePath('读书/读书.txt', caseInsensitive: true), isFalse);

      // Reserved internal paths are always excluded.
      expect(
        isFolderNotePath('.blink/.blink.md', caseInsensitive: true),
        isFalse,
      );
      expect(
        isFolderNotePath('私密/.blink-private', caseInsensitive: true),
        isFalse,
      );
    });

    test('handles OS case sensitivity rules accurately', () {
      expect(isFolderNotePath('Docs/docs.md', caseInsensitive: true), isTrue);
      expect(isFolderNotePath('Docs/DOCS.MD', caseInsensitive: true), isTrue);
      expect(isFolderNotePath('Docs/docs.md', caseInsensitive: false), isFalse);
      expect(isFolderNotePath('Docs/Docs.MD', caseInsensitive: false), isFalse);
      expect(isFolderNotePath('Docs/Docs.md', caseInsensitive: false), isTrue);

      expect(
        isFolderNoteOf('Docs', 'Docs/docs.md', caseInsensitive: true),
        isTrue,
      );
      expect(
        isFolderNoteOf('Docs', 'Docs/docs.md', caseInsensitive: false),
        isFalse,
      );
      expect(
        doesRenameBreakFolderNote(
          fromOsRelPath: 'Docs/Docs.md',
          toOsRelPath: 'Docs/docs.md',
          caseInsensitive: true,
        ),
        isFalse,
      );
      expect(
        doesRenameBreakFolderNote(
          fromOsRelPath: 'Docs/Docs.md',
          toOsRelPath: 'Docs/docs.md',
          caseInsensitive: false,
        ),
        isTrue,
      );
      expect(
        doesRenameBreakFolderNote(
          fromOsRelPath: '读书/读书.md',
          toOsRelPath: '读书/导读.md',
          caseInsensitive: true,
        ),
        isTrue,
      );
      expect(
        doesRenameBreakFolderNote(
          fromOsRelPath: '读书/普通笔记.md',
          toOsRelPath: '读书/导读.md',
          caseInsensitive: true,
        ),
        isFalse,
      );
    });

    test('normalizes Unicode NFC vs NFD regardless of case sensitivity', () {
      const nfd = 'Cafe\u0301';
      const nfc = 'Caf\u00e9';

      expect(isFolderNotePath('$nfd/$nfc.md', caseInsensitive: false), isTrue);
      expect(isFolderNotePath('$nfc/$nfd.md', caseInsensitive: false), isTrue);
      expect(
        isFolderNotePath('$nfd/caf\u00e9.md', caseInsensitive: true),
        isTrue,
      );
      expect(
        isFolderNotePath('$nfd/caf\u00e9.md', caseInsensitive: false),
        isFalse,
      );
      expect(
        isFolderNoteOf(nfd, '$nfc/$nfd.md', caseInsensitive: false),
        isTrue,
      );
    });

    test('detectExternalFolderNoteMismatch covers rename, move, and root', () {
      final renamed = detectExternalFolderNoteMismatch(
        const ScannedFileMove(
          fileId: 'f1',
          fromOsRelPath: '读书/读书.md',
          toOsRelPath: '书单/读书.md',
        ),
        caseInsensitive: true,
      );
      expect(renamed, isNotNull);
      expect(renamed!.previousOsRelPath, '读书/读书.md');
      expect(renamed.currentOsRelPath, '书单/读书.md');
      expect(renamed.suggestedOsRelPath, '书单/书单.md');
      expect(renamed.previousFolderOsRelPath, '读书');
      expect(renamed.currentFolderOsRelPath, '书单');

      // Moving folder without changing its basename keeps same-name status.
      final movedSameName = detectExternalFolderNoteMismatch(
        const ScannedFileMove(
          fileId: 'f1',
          fromOsRelPath: '工作/读书/读书.md',
          toOsRelPath: '归档/读书/读书.md',
        ),
        caseInsensitive: true,
      );
      expect(movedSameName, isNull);

      // Moving folder note to vault root has no folder note target.
      final movedToRoot = detectExternalFolderNoteMismatch(
        const ScannedFileMove(
          fileId: 'f1',
          fromOsRelPath: '读书/读书.md',
          toOsRelPath: '读书.md',
        ),
        caseInsensitive: true,
      );
      expect(movedToRoot, isNull);

      // Ordinary note moved between folders produces no mismatch.
      final ordinaryMove = detectExternalFolderNoteMismatch(
        const ScannedFileMove(
          fileId: 'f2',
          fromOsRelPath: '读书/README.md',
          toOsRelPath: '书单/README.md',
        ),
        caseInsensitive: true,
      );
      expect(ordinaryMove, isNull);
    });
  });

  group('FileVault folder note operations', () {
    late Directory tempRoot;
    late FileVault vault;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('blink_folder_notes_');
      vault = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory(p.join(tempRoot.path, 'vault')),
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: 'dev-folder-notes',
          deviceName: 'TestHost',
        ),
      );
    });

    tearDown(() async {
      await vault.close();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('createFolderNote writes # X, rejects root/duplicates, keeps zero extra schema or marker files, and preserves private folder isolation', () async {
      await vault.layout.directoryOf('读书').create(recursive: true);

      final created = await vault.repository.createFolderNote('读书');
      expect(created.osRelPath, '读书/读书.md');
      expect(await vault.layout.fileOf('读书/读书.md').readAsString(), '# 读书');
      expect(vault.repository.findFolderNote('读书')?.fileId, created.fileId);

      // Pure derived check: no extra marker files created inside folder.
      final diskEntries = vault.layout
          .directoryOf('读书')
          .listSync(followLinks: false)
          .map((e) => p.basename(e.path))
          .toList();
      expect(diskEntries, <String>['读书.md']);

      // Reject duplicate creation.
      await expectLater(
        vault.repository.createFolderNote('读书'),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.conflictPreserved,
          ),
        ),
      );

      // Reject vault root creation.
      await expectLater(
        vault.repository.createFolderNote(''),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.invalidArgument,
          ),
        ),
      );

      // Private folder (.blink-private) folder note stays invisible to normalOnly scope.
      await vault.layout.directoryOf('私密日记').create(recursive: true);
      await vault.writer.writeString(
        '私密日记/.blink-private',
        '',
        mustNotExist: true,
      );
      await vault.derivations.deriveFile(
        vault.index.activeByOsRelPath('私密日记/.blink-private')!.fileId,
      );
      final privNote = await vault.repository.createFolderNote('私密日记');
      expect(
        vault.repository
            .findFolderNote('私密日记', scope: PrivacyScope.localWithPrivate)
            ?.fileId,
        privNote.fileId,
      );
      expect(
        vault.repository.findFolderNote('私密日记', scope: PrivacyScope.normalOnly),
        isNull,
      );
    });

    test('in-app folder rename atomically renames folder note, rewrites inbound/outgoing links, leaves nested folder notes intact, and supports single-step undo', () async {
      await vault.layout.directoryOf('读书/子目录').create(recursive: true);
      await vault.layout.directoryOf('参考').create(recursive: true);

      final folderNote = await vault.repository.createFolderNote('读书');
      await vault.repository.updateMarkdownFile(
        fileId: folderNote.fileId,
        bodyMd:
            '# 读书\n\n- [ ] 整理书单\n\n参见 [子目录](子目录/子目录.md) 和 [书目](../参考/书目.md)',
      );
      final nestedFolderNote = await vault.repository.createFolderNote(
        '读书/子目录',
      );
      final childNote = await vault.repository.createNote(
        folderOsRelPath: '读书',
        title: '第一章',
        bodyMd: '返回 [[读书]] 或 [目录](读书.md)',
      );
      await vault.repository.createNote(
        folderOsRelPath: '参考',
        title: '书目',
        bodyMd: '# 书目\n\n原始参考',
      );
      final rootLinker = await vault.repository.createNote(
        folderOsRelPath: '',
        title: '主页',
        bodyMd: '入口：[[读书]]、[[读书/读书]]、[导读](读书/读书.md)',
      );

      // Plan move: `读书` -> `书单`.
      final plan = await vault.links.planMove(
        fromOsRelPath: '读书',
        toOsRelPath: '书单',
      );
      expect(plan.isDirectory, isTrue);
      expect(plan.companionRenames, hasLength(1));
      expect(plan.companionRenames.single.fileId, folderNote.fileId);
      expect(plan.companionRenames.single.oldOsRelPath, '读书/读书.md');
      expect(plan.companionRenames.single.intermediateOsRelPath, '书单/读书.md');
      expect(plan.companionRenames.single.finalOsRelPath, '书单/书单.md');

      // Nested subfolder's folder note stays `书单/子目录/子目录.md` (not companion-renamed).
      final nestedPlanned = plan.movedFiles.singleWhere(
        (m) => m.fileId == nestedFolderNote.fileId,
      );
      expect(nestedPlanned.newOsRelPath, '书单/子目录/子目录.md');

      // Inbound link rewrites cover both `主页.md` and `读书/第一章.md`.
      expect(
        plan.rewrites.map((r) => r.sourceFileId).toSet(),
        containsAll(<String>[rootLinker.fileId, childNote.fileId]),
      );

      final handle = await vault.links.executeMove(plan, updateLinks: true);
      expect(handle.companionRenames, hasLength(1));

      // Verify disk paths and preserved file_id.
      expect(vault.layout.directoryOf('读书').existsSync(), isFalse);
      expect(vault.layout.directoryOf('书单').existsSync(), isTrue);
      expect(vault.layout.fileOf('书单/书单.md').existsSync(), isTrue);
      expect(vault.layout.fileOf('书单/读书.md').existsSync(), isFalse);
      expect(vault.layout.fileOf('书单/子目录/子目录.md').existsSync(), isTrue);
      expect(vault.index.byId(folderNote.fileId)?.osRelPath, '书单/书单.md');
      expect(vault.repository.findFolderNote('书单')?.fileId, folderNote.fileId);

      // Verify rewritten inbound links.
      final updatedRoot = await vault.layout.fileOf('主页.md').readAsString();
      expect(updatedRoot, '入口：[[书单]]、[[书单/书单]]、[导读](书单/书单.md)');
      final updatedChild = await vault.layout
          .fileOf('书单/第一章.md')
          .readAsString();
      expect(updatedChild, '返回 [[书单]] 或 [目录](书单.md)');
      // Verify backlinks point to folderNote after derivation.
      expect(
        vault.links
            .listBacklinks(folderNote.fileId)
            .map((l) => l.sourceFileId)
            .toSet(),
        containsAll(<String>[rootLinker.fileId, childNote.fileId]),
      );

      // Single-step undo reverts folder, companion folder note, AND rewritten links!
      await vault.links.undoMove(handle);
      expect(vault.layout.directoryOf('读书').existsSync(), isTrue);
      expect(vault.layout.directoryOf('书单').existsSync(), isFalse);
      expect(vault.layout.fileOf('读书/读书.md').existsSync(), isTrue);
      expect(vault.layout.fileOf('读书/子目录/子目录.md').existsSync(), isTrue);
      expect(vault.index.byId(folderNote.fileId)?.osRelPath, '读书/读书.md');
      expect(
        await vault.layout.fileOf('主页.md').readAsString(),
        '入口：[[读书]]、[[读书/读书]]、[导读](读书/读书.md)',
      );
      expect(
        await vault.layout.fileOf('读书/第一章.md').readAsString(),
        '返回 [[读书]] 或 [目录](读书.md)',
      );
    });

    test('in-app folder rename refuses to overwrite existing sibling matching new folder name', () async {
      await vault.layout.directoryOf('读书').create(recursive: true);
      await vault.repository.createFolderNote('读书');
      await vault.repository.createNote(
        folderOsRelPath: '读书',
        title: '书单',
        bodyMd: '# 已有的书单笔记',
      );

      await expectLater(
        vault.links.planMove(fromOsRelPath: '读书', toOsRelPath: '书单'),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.conflictPreserved,
          ),
        ),
      );
      // Nothing touched on disk (`INV-01`).
      expect(vault.layout.fileOf('读书/读书.md').existsSync(), isTrue);
      expect(await vault.layout.fileOf('读书/书单.md').readAsString(), '# 已有的书单笔记');
    });

    test(
      'moving a folder without changing its name needs no companion rename',
      () async {
        await vault.layout.directoryOf('工作/读书').create(recursive: true);
        await vault.layout.directoryOf('归档').create(recursive: true);
        final folderNote = await vault.repository.createFolderNote('工作/读书');

        final plan = await vault.links.planMove(
          fromOsRelPath: '工作/读书',
          toOsRelPath: '归档/读书',
        );
        expect(plan.companionRenames, isEmpty);

        await vault.links.executeMove(plan, updateLinks: true);
        expect(vault.layout.fileOf('归档/读书/读书.md').existsSync(), isTrue);
        expect(
          vault.repository.findFolderNote('归档/读书')?.fileId,
          folderNote.fileId,
        );
      },
    );

    test('case-only folder rename atomically updates folder note casing and undoes cleanly', () async {
      await vault.layout.directoryOf('Docs').create(recursive: true);
      final folderNote = await vault.repository.createFolderNote('Docs');

      final plan = await vault.links.planMove(
        fromOsRelPath: 'Docs',
        toOsRelPath: 'docs',
      );
      expect(plan.companionRenames, hasLength(1));
      expect(plan.companionRenames.single.finalOsRelPath, 'docs/docs.md');

      final handle = await vault.links.executeMove(plan, updateLinks: true);
      expect(vault.index.byId(folderNote.fileId)?.osRelPath, 'docs/docs.md');

      await vault.links.undoMove(handle);
      expect(vault.index.byId(folderNote.fileId)?.osRelPath, 'Docs/Docs.md');
    });

    test('external folder rename never auto-rewrites files and supports one-click syncExternalFolderNoteRename + undo', () async {
      await vault.layout.directoryOf('读书').create(recursive: true);
      final folderNote = await vault.repository.createFolderNote('读书');
      await vault.repository.updateMarkdownFile(
        fileId: folderNote.fileId,
        bodyMd: '# 读书\n\n这是文件夹导航页。',
      );
      final childNote = await vault.repository.createNote(
        folderOsRelPath: '读书',
        title: '第一章',
        bodyMd: '返回 [[读书]] 或 [目录](读书.md)',
      );
      final rootLinker = await vault.repository.createNote(
        folderOsRelPath: '',
        title: '主页',
        bodyMd: '入口：[[读书]]、[[读书/读书]]、[导读](读书/读书.md)',
      );

      final emittedMismatches = <ExternalFolderNoteMismatch>[];
      final sub = vault.externalFolderNoteMismatches.listen(
        emittedMismatches.add,
      );
      addTearDown(sub.cancel);

      // Simulate external folder rename outside BLINK: `读书/` -> `书单/`.
      await vault.layout
          .directoryOf('读书')
          .rename(vault.layout.absolutePathOf('书单'));

      final result = await vault.scanAndDerive();

      // Must NOT auto-rename `书单/读书.md` or auto-rewrite any note on disk!
      expect(vault.layout.fileOf('书单/读书.md').existsSync(), isTrue);
      expect(vault.layout.fileOf('书单/书单.md').existsSync(), isFalse);
      expect(
        await vault.layout.fileOf('主页.md').readAsString(),
        '入口：[[读书]]、[[读书/读书]]、[导读](读书/读书.md)',
      );

      // Mismatch advisory emitted in DerivationReport and on stream.
      expect(result.derivation.externalFolderNoteMismatches, hasLength(1));
      final mismatch = result.derivation.externalFolderNoteMismatches.single;
      expect(mismatch.fileId, folderNote.fileId);
      expect(mismatch.previousOsRelPath, '读书/读书.md');
      expect(mismatch.currentOsRelPath, '书单/读书.md');
      expect(mismatch.suggestedOsRelPath, '书单/书单.md');
      await Future<void>.delayed(Duration.zero);
      expect(emittedMismatches, <ExternalFolderNoteMismatch>[mismatch]);

      // User triggers one-click "同步改名文件夹笔记".
      final priorNotice = result.derivation.externalMoveNotices
          .where((n) => n.movedFileId == folderNote.fileId)
          .firstOrNull;
      final handle = await vault.links.syncExternalFolderNoteRename(
        mismatch,
        updateLinks: true,
        priorExternalMoveNotice: priorNotice,
      );

      expect(vault.layout.fileOf('书单/书单.md').existsSync(), isTrue);
      expect(vault.layout.fileOf('书单/读书.md').existsSync(), isFalse);
      expect(vault.index.byId(folderNote.fileId)?.osRelPath, '书单/书单.md');
      // Both still-resolved (`[[读书]]`) and broken (`[[读书/读书]]`, `[导读](读书/读书.md)`)
      // links were updated to `书单`!
      expect(
        await vault.layout.fileOf('主页.md').readAsString(),
        '入口：[[书单]]、[[书单/书单]]、[导读](书单/书单.md)',
      );
      expect(
        await vault.layout.fileOf('书单/第一章.md').readAsString(),
        '返回 [[书单]] 或 [目录](书单.md)',
      );
      expect(
        vault.links
            .listBacklinks(folderNote.fileId)
            .map((l) => l.sourceFileId)
            .toSet(),
        containsAll(<String>[rootLinker.fileId, childNote.fileId]),
      );

      // Undo reverts `书单/书单.md` -> `书单/读书.md` and restores links.
      await vault.links.undoMove(handle);
      expect(vault.layout.fileOf('书单/读书.md').existsSync(), isTrue);
      expect(vault.layout.fileOf('书单/书单.md').existsSync(), isFalse);
      expect(
        await vault.layout.fileOf('主页.md').readAsString(),
        '入口：[[读书]]、[[读书/读书]]、[导读](读书/读书.md)',
      );
    });

    test(
      'folder notes appear normally in notes, search, tasks, and backlinks',
      () async {
        await vault.layout.directoryOf('读书').create(recursive: true);
        final folderNote = await vault.repository.createFolderNote('读书');
        await vault.repository.updateMarkdownFile(
          fileId: folderNote.fileId,
          bodyMd: '# 读书\n\n深度阅读书单索引\n\n- [ ] 完成今年书单回顾',
        );
        final linker = await vault.repository.createNote(
          folderOsRelPath: '',
          title: '索引',
          bodyMd: '去看看 [[读书]]',
        );

        // Notes mode
        final notes = vault.repository.listNotes();
        expect(notes.map((r) => r.fileId), contains(folderNote.fileId));

        // Search
        final hits = await vault.search.search('深度阅读书单索引');
        expect(hits.map((h) => h.fileId), contains(folderNote.fileId));

        // Tasks
        final tasks = vault.repository.listTasks();
        expect(
          tasks.where((t) => t.fileId == folderNote.fileId).map((t) => t.title),
          contains('完成今年书单回顾'),
        );

        // Backlinks
        final backlinks = vault.links.listBacklinks(folderNote.fileId);
        expect(backlinks.map((b) => b.sourceFileId), contains(linker.fileId));
      },
    );

    test('FileVault respects explicit caseInsensitive config for findFolderNote and folder rename', () async {
      final strictDir = Directory(p.join(tempRoot.path, 'strict_vault'));
      final strictVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: strictDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: 'dev-strict',
          deviceName: 'StrictHost',
          caseInsensitive: false,
        ),
      );
      addTearDown(strictVault.close);

      await strictVault.layout.directoryOf('Docs').create(recursive: true);
      await strictVault.repository.createNote(
        folderOsRelPath: 'Docs',
        title: 'docs',
        bodyMd: '# lowercase docs',
      );

      // On case-sensitive OS, `Docs/docs.md` is NOT a folder note of `Docs/`.
      expect(strictVault.repository.findFolderNote('Docs'), isNull);
      final plan = await strictVault.links.planMove(
        fromOsRelPath: 'Docs',
        toOsRelPath: 'Guides',
      );
      expect(plan.companionRenames, isEmpty);
    });

    test('Layer 1 ignore rules exclude ignored X/X.md and ignored folders from findFolderNote, createFolderNote, FTS, and external mismatch advisories', () async {
      await vault.layout.directoryOf('Docs').create(recursive: true);
      await vault.layout.directoryOf('IgnoredDir').create(recursive: true);
      await vault.layout.directoryOf('BlockedTarget').create(recursive: true);

      final docsNote = await vault.repository.createFolderNote('Docs');
      await vault.repository.updateMarkdownFile(
        fileId: docsNote.fileId,
        bodyMd: '# Docs\n\nignoredFolderNoteCoreToken96\n\n- [ ] hidden task',
      );
      final keepNote = await vault.repository.createNote(
        folderOsRelPath: 'Docs',
        title: 'keep',
        bodyMd: '# Keep\n\nkeepCoreToken96',
      );
      final ignoredDirNote = await vault.repository.createFolderNote(
        'IgnoredDir',
      );
      await vault.repository.updateMarkdownFile(
        fileId: ignoredDirNote.fileId,
        bodyMd: '# IgnoredDir\n\nignoredDirFolderNoteToken96',
      );

      expect(vault.repository.findFolderNote('Docs')?.fileId, docsNote.fileId);
      expect(
        vault.repository.findFolderNote('IgnoredDir')?.fileId,
        ignoredDirNote.fileId,
      );

      // Enable Layer 1 ignore rules for `Docs/Docs.md`, `IgnoredDir/`, and
      // `BlockedTarget/BlockedTarget.md`.
      await vault.saveRules(
        VaultRulesConfig.defaults().copyWith(
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              id: 'ignore-docs-folder-note',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'Docs/Docs.md',
            ),
            VaultIgnoreRule.create(
              id: 'ignore-dir',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'IgnoredDir',
            ),
            VaultIgnoreRule.create(
              id: 'ignore-blocked-target-note',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'BlockedTarget/BlockedTarget.md',
            ),
          ],
        ),
      );

      // Disk files remain intact (`INV-01`), but `vault_files`, FTS, and
      // `findFolderNote` exclude ignored paths completely.
      expect(vault.layout.fileOf('Docs/Docs.md').existsSync(), isTrue);
      expect(
        vault.layout.fileOf('IgnoredDir/IgnoredDir.md').existsSync(),
        isTrue,
      );
      expect(vault.repository.findFolderNote('Docs'), isNull);
      expect(vault.repository.findFolderNote('IgnoredDir'), isNull);
      expect(vault.index.activeByOsRelPath('Docs/Docs.md'), isNull);
      expect(vault.index.activeByOsRelPath('IgnoredDir/IgnoredDir.md'), isNull);
      expect(
        vault.index.activeByOsRelPath('Docs/keep.md')?.fileId,
        keepNote.fileId,
      );
      expect(
        await vault.search.search('ignoredFolderNoteCoreToken96'),
        isEmpty,
      );
      expect(await vault.search.search('ignoredDirFolderNoteToken96'), isEmpty);
      expect(
        (await vault.search.search('keepCoreToken96')).map((h) => h.fileId),
        contains(keepNote.fileId),
      );

      // Attempting `createFolderNote` when X/X.md or X/ is Layer 1 ignored
      // fails cleanly without overwriting disk or inserting into vault_files/FTS.
      await expectLater(
        vault.repository.createFolderNote('Docs'),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.invalidArgument,
          ),
        ),
      );
      await expectLater(
        vault.repository.createFolderNote('IgnoredDir'),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.invalidArgument,
          ),
        ),
      );
      expect(
        await vault.layout.fileOf('Docs/Docs.md').readAsString(),
        contains('ignoredFolderNoteCoreToken96'),
      );
      expect(vault.index.activeByOsRelPath('Docs/Docs.md'), isNull);
      expect(
        await vault.search.search('ignoredFolderNoteCoreToken96'),
        isEmpty,
      );

      // External folder rename whose suggested path (`BlockedTarget/BlockedTarget.md`)
      // is Layer 1 ignored does not emit a mismatch advisory, and manual sync
      // targeting an ignored path is rejected cleanly.
      await vault.layout.directoryOf('Source').create(recursive: true);
      final sourceNote = await vault.repository.createFolderNote('Source');
      await vault.layout.directoryOf('BlockedTarget').delete(recursive: true);
      await vault.layout
          .directoryOf('Source')
          .rename(vault.layout.absolutePathOf('BlockedTarget'));
      final scanRes = await vault.scanAndDerive();
      expect(scanRes.derivation.externalFolderNoteMismatches, isEmpty);
      await expectLater(
        vault.links.syncExternalFolderNoteRename(
          ExternalFolderNoteMismatch(
            fileId: sourceNote.fileId,
            previousOsRelPath: 'Source/Source.md',
            currentOsRelPath: 'BlockedTarget/Source.md',
            suggestedOsRelPath: 'BlockedTarget/BlockedTarget.md',
            previousFolderOsRelPath: 'Source',
            currentFolderOsRelPath: 'BlockedTarget',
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
        vault.layout.fileOf('BlockedTarget/Source.md').existsSync(),
        isTrue,
      );
      expect(
        vault.layout.fileOf('BlockedTarget/BlockedTarget.md').existsSync(),
        isFalse,
      );

      // Removing Layer 1 ignore rules restores `Docs/Docs.md` into index, FTS,
      // and `findFolderNote`, while Layer 2 directory scope options still allow
      // folder-note recognition and honor task/search exclusion.
      await vault.saveRules(
        VaultRulesConfig.defaults().copyWith(
          directoryScopes: <VaultDirectoryScopeRule>[
            VaultDirectoryScopeRule.create(
              id: 'scope-docs',
              folderPath: 'Docs',
              excludeFromTasks: true,
              excludeFromDefaultSearchAndLinks: true,
              readOnlyNotice: true,
            ),
          ],
        ),
      );

      final restored = vault.repository.findFolderNote('Docs');
      expect(restored, isNotNull);
      expect(restored!.osRelPath, 'Docs/Docs.md');
      expect(
        vault.repository.listTasks().where((t) => t.fileId == restored.fileId),
        isEmpty,
      );
      expect(
        await vault.search.search('ignoredFolderNoteCoreToken96'),
        isEmpty,
      );
      expect(
        (await vault.search.search(
          'ignoredFolderNoteCoreToken96',
          includeExcluded: true,
        )).map((h) => h.fileId),
        contains(restored.fileId),
      );
    });
  });
}
