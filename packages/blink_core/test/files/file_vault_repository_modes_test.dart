import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_fv_repo_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  FileVaultConfig configFor(
    Directory dir, {
    FileVaultFolderSettings folders = const FileVaultFolderSettings(),
    DateTime Function()? clock,
  }) => FileVaultConfig(
    vaultDir: dir,
    expectedChannel: BlinkChannel.blinkDev,
    deviceName: 'TestHost',
    folders: folders,
    clock: clock,
  );

  group('Blinks, Notes, and Mode Query Consistency', () {
    test('creates blinks under <blinksDir>/<YYYY>/<MM>/<YYYY-MM-DD HHmmss>.md with same-second dedupe and custom folders', () async {
      final fixedLocal = DateTime(2026, 12, 5, 15, 30, 12);
      final vault = await FileVault.create(
        configFor(
          Directory(p.join(tempRoot.path, 'v_blinks')),
          clock: () => fixedLocal,
        ),
      );
      addTearDown(vault.close);

      final b1 = await vault.repository.createBlink(bodyMd: '第一条闪念 #灵感/产品');
      final b2 = await vault.repository.createBlink(bodyMd: '同秒第二条闪念 #灵感');
      final b3 = await vault.repository.createBlink(bodyMd: '同秒第三条闪念');

      expect(b1.relPath, '小记/2026/12/2026-12-05 153012.md');
      expect(b2.relPath, '小记/2026/12/2026-12-05 153012 (2).md');
      expect(b3.relPath, '小记/2026/12/2026-12-05 153012 (3).md');
      expect(vault.layout.fileOf(b1.osRelPath).existsSync(), isTrue);
      expect(vault.layout.fileOf(b2.osRelPath).existsSync(), isTrue);
      expect(vault.layout.fileOf(b3.osRelPath).existsSync(), isTrue);

      // Custom folder settings work too.
      vault.repository.folders = const FileVaultFolderSettings(
        blinksDir: 'Memos',
        notesDir: 'Docs',
        attachmentsDir: 'Assets',
      );
      final customBlink = await vault.repository.createBlink(bodyMd: '自定义小记目录');
      expect(customBlink.relPath, 'Memos/2026/12/2026-12-05 153012.md');

      final customNote = await vault.repository.createNote(
        title: '系统设计',
        bodyMd: '# 系统设计\n正文内容',
      );
      expect(customNote.relPath, 'Docs/系统设计.md');
    });

    test('mode queries (files / blinks / notes / media / unreferencedMedia) are strictly consistent with file tree', () async {
      var tick = 0;
      final vault = await FileVault.create(
        configFor(
          Directory(p.join(tempRoot.path, 'v_modes')),
          clock: () => DateTime(2026, 12, 5, 10, 0, tick++),
        ),
      );
      addTearDown(vault.close);

      final blink1 = await vault.repository.createBlink(bodyMd: '今天的小记 #日常');
      final note1 = await vault.repository.createNote(
        title: '架构笔记',
        bodyMd: '# 架构笔记\n## 模块划分\n正文 #架构/核心\n',
      );
      final txtNote = await vault.repository.createNote(
        title: '纯文本清单',
        bodyMd: '纯文本内容',
        folderOsRelPath: '小记/2026/12',
        extension: 'txt',
      );
      final customDirNote = await vault.repository.createNote(
        title: '随笔',
        bodyMd: '自定义目录笔记',
        folderOsRelPath: '专栏',
        extension: 'markdown',
      );

      final imgReferenced = await vault.repository.saveAttachment(
        bytes: Uint8List.fromList(utf8.encode('fake-png-1')),
        fileName: '架构图.png',
        sourceNoteOsRelPath: note1.osRelPath,
      );
      final imgOrphan = await vault.repository.saveAttachment(
        bytes: Uint8List.fromList(utf8.encode('fake-jpg-orphan')),
        fileName: '未引用照片.jpg',
      );

      // Embed only imgReferenced inside note1.
      await vault.repository.updateMarkdownFile(
        fileId: note1.fileId,
        bodyMd: '# 架构笔记\n## 模块划分\n${imgReferenced.embedMarkdown}\n#架构/核心\n',
      );

      // Also add an ebook and a `.blink-private` marker in an empty folder.
      await vault.writer.writeBytes(
        '书库/深入理解.epub',
        Uint8List.fromList(<int>[1, 2, 3, 4]),
      );
      await vault.derivations.deriveFile(
        vault.index.activeByOsRelPath('书库/深入理解.epub')!.fileId,
      );

      final allFiles = vault.repository.listFiles(mode: FileVaultMode.files);
      final blinks = vault.repository.listBlinks();
      final notes = vault.repository.listNotes();
      final media = vault.repository.listMedia();
      final unrefMedia = vault.repository.listMedia(onlyUnreferenced: true);
      final ebooks = vault.repository.listFiles(mode: FileVaultMode.ebooks);

      // Every mode is a strict subset of the file tree.
      final allFileIds = allFiles.map((f) => f.fileId).toSet();
      expect(allFileIds, hasLength(7));
      expect(blinks.map((f) => f.fileId).toList(), <String>[blink1.fileId]);
      expect(
        notes.map((f) => f.fileId).toSet(),
        equals(<String>{note1.fileId, txtNote.fileId, customDirNote.fileId}),
      );
      // Blinks and Notes are disjoint and partition all markdown/text files.
      final blinkIds = blinks.map((f) => f.fileId).toSet();
      final noteIds = notes.map((f) => f.fileId).toSet();
      expect(blinkIds.intersection(noteIds), isEmpty);
      final textualTreeIds = allFiles
          .where((f) => f.kind.isTextual)
          .map((f) => f.fileId)
          .toSet();
      expect(blinkIds.union(noteIds), equals(textualTreeIds));

      expect(
        media.map((f) => f.fileId).toSet(),
        equals(<String>{imgReferenced.file.fileId, imgOrphan.file.fileId}),
      );
      expect(
        unrefMedia.map((f) => f.fileId).toList(),
        equals(<String>[imgOrphan.file.fileId]),
      );
      expect(ebooks.map((f) => f.relPath).toList(), <String>['书库/深入理解.epub']);

      // Folder filter & tags & headings.
      expect(
        vault.repository
            .listNotes(folderPrefix: '专栏')
            .map((f) => f.fileId)
            .toList(),
        <String>[customDirNote.fileId],
      );
      final tagCounts = vault.repository.listTagCounts();
      expect(tagCounts['日常'], 1);
      expect(tagCounts['架构/核心'], 1);
      expect(
        vault.repository
            .listFilesByTag('架构', includeSubtags: true)
            .map((f) => f.fileId)
            .toList(),
        <String>[note1.fileId],
      );
      final headings = vault.repository.listHeadings(note1.fileId);
      expect(headings.map((h) => (h.level, h.title)).toList(), <Object>[
        (1, '架构笔记'),
        (2, '模块划分'),
      ]);
    });
  });

  group('Attachment Storage, Same-Dir Dedupe & Embed Formats', () {
    test('reuses identical bytes in the same directory only (no cross-directory dedupe) and formats shortest wikilink or standard Markdown', () async {
      final vault = await FileVault.create(
        configFor(
          Directory(p.join(tempRoot.path, 'v_attach')),
          clock: () => DateTime(2026, 12, 5, 12, 0, 0),
        ),
      );
      addTearDown(vault.close);

      final note = await vault.repository.createNote(
        title: '配图笔记',
        bodyMd: '# 配图笔记\n',
      );
      final bytesA = Uint8List.fromList(utf8.encode('image-bytes-alpha'));
      final bytesB = Uint8List.fromList(utf8.encode('image-bytes-beta'));

      // First save -> 附件/2026/12/截图.png, unique basename -> ![[截图.png]]
      final first = await vault.repository.saveAttachment(
        bytes: bytesA,
        fileName: '截图.png',
        sourceNoteOsRelPath: note.osRelPath,
      );
      expect(first.reusedExisting, isFalse);
      expect(first.file.relPath, '附件/2026/12/截图.png');
      expect(first.embedMarkdown, '![[截图.png]]');

      // Same bytes in SAME month dir -> reused!
      final dupSameDir = await vault.repository.saveAttachment(
        bytes: bytesA,
        fileName: '另一个名字.png',
        sourceNoteOsRelPath: note.osRelPath,
      );
      expect(dupSameDir.reusedExisting, isTrue);
      expect(dupSameDir.file.fileId, first.file.fileId);
      expect(dupSameDir.file.relPath, '附件/2026/12/截图.png');

      // Different bytes with SAME desired name in same dir -> deduped name `截图 (2).png`.
      final diffBytesSameName = await vault.repository.saveAttachment(
        bytes: bytesB,
        fileName: '截图.png',
        sourceNoteOsRelPath: note.osRelPath,
      );
      expect(diffBytesSameName.reusedExisting, isFalse);
      expect(diffBytesSameName.file.relPath, '附件/2026/12/截图 (2).png');
      expect(diffBytesSameName.embedMarkdown, '![[截图 (2).png]]');

      // Same bytesA in a DIFFERENT month directory -> MUST NOT deduplicate across directories!
      final crossDir = await vault.repository.saveAttachment(
        bytes: bytesA,
        fileName: '截图.png',
        sourceNoteOsRelPath: note.osRelPath,
        now: DateTime(2026, 11, 20, 9, 0, 0),
      );
      expect(crossDir.reusedExisting, isFalse);
      expect(crossDir.file.fileId, isNot(first.file.fileId));
      expect(crossDir.file.relPath, '附件/2026/11/截图.png');
      // Now two files share basename `截图.png` -> wikilink automatically expands to root-relative!
      expect(crossDir.embedMarkdown, '![[附件/2026/11/截图.png]]');

      // Standard Markdown link style + noteSubfolder placement.
      final stdResult = await vault.repository.saveAttachment(
        bytes: Uint8List.fromList(utf8.encode('sub-img')),
        fileName: '图表 (2).png',
        sourceNoteOsRelPath: note.osRelPath,
        placementOverride: AttachmentPlacement.noteSubfolder,
        linkStyleOverride: MarkdownLinkStyle.standardMarkdown,
        altText: '架构图',
      );
      expect(stdResult.file.relPath, '笔记/附件/图表 (2).png');
      expect(stdResult.embedMarkdown, '![架构图](附件/图表%20%282%29.png)');

      // SameAsNote placement.
      final sameDirNoteRes = await vault.repository.saveAttachment(
        bytes: Uint8List.fromList(utf8.encode('sibling-img')),
        fileName: '同级图.png',
        sourceNoteOsRelPath: note.osRelPath,
        placementOverride: AttachmentPlacement.sameAsNote,
        linkStyleOverride: MarkdownLinkStyle.standardMarkdown,
      );
      expect(sameDirNoteRes.file.relPath, '笔记/同级图.png');
      expect(sameDirNoteRes.embedMarkdown, '![同级图.png](同级图.png)');
    });
  });

  group('Task Fingerprints, Focus Dates & Rebuild Preservation', () {
    test('tracks focus_date per (file_id, normalized_text, occurrence_index), preserves across toggle & rebuild, and drops on text edit without touching Markdown', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'v_tasks'))),
      );
      addTearDown(vault.close);

      const initialMd =
          '# 每日待办\n'
          '- [ ] 复盘代码\n'
          '- [ ] 写单元测试\n'
          '- [ ] 复盘代码\n'
          '- [>] 延后事项\n'
          '- [-] 取消事项\n';

      final note = await vault.repository.createNote(
        title: '每日待办',
        bodyMd: initialMd,
      );

      final tasks = vault.repository.listTasks(fileId: note.fileId);
      expect(tasks, hasLength(5));
      expect(tasks[0].occurrenceIndex, 0);
      expect(tasks[0].normalizedText, '复盘代码');
      expect(tasks[2].occurrenceIndex, 1);
      expect(tasks[2].normalizedText, '复盘代码');
      expect(tasks[3].status, TaskStatus.deferred);
      expect(tasks[4].status, TaskStatus.dropped);

      // Set focus dates on the second duplicate (`occurrenceIndex == 1`) and `写单元测试`.
      vault.repository.setTaskFocusDate(tasks[2].fingerprint, '2026-12-05');
      vault.repository.setTaskFocusDate(tasks[1].fingerprint, '2026-12-06');

      // Disk Markdown must remain byte-for-byte untouched!
      expect(
        await vault.layout.fileOf(note.osRelPath).readAsString(),
        initialMd,
      );

      final focusedToday = vault.repository.listTasks(focusDate: '2026-12-05');
      expect(focusedToday, hasLength(1));
      expect(focusedToday.single.lineIndex, 3);
      expect(focusedToday.single.occurrenceIndex, 1);

      // Toggling status updates only the checkbox byte and keeps focus_date!
      final toggled = await vault.repository.updateTaskStatus(
        fileId: note.fileId,
        lineIndex: 3,
        status: TaskStatus.done,
      );
      expect(toggled.status, TaskStatus.done);
      expect(toggled.focusDate, '2026-12-05');
      expect(
        await vault.layout.fileOf(note.osRelPath).readAsString(),
        contains('- [x] 复盘代码'),
      );

      // Index rebuild (`INV-09`) clears derived tables + fts.db but preserves
      // `vault_files`, `file_privacy`, `file_revisions`, and `file_task_plans`!
      final revCountBefore = vault.history.listRevisions(note.fileId).length;
      await vault.rebuildDerivedIndex();
      expect(
        vault.history.listRevisions(note.fileId),
        hasLength(revCountBefore),
      );
      final afterRebuild = vault.repository.listTasks(fileId: note.fileId);
      expect(afterRebuild[2].focusDate, '2026-12-05');
      expect(afterRebuild[1].focusDate, '2026-12-06');

      // Editing task text changes its fingerprint -> automatically reverts to unplanned
      // while keeping unrelated task plans intact and without mutating user Markdown.
      await vault.repository.updateMarkdownFile(
        fileId: note.fileId,
        bodyMd:
            '# 每日待办\n'
            '- [ ] 复盘代码\n'
            '- [ ] 编写完整集成测试\n'
            '- [x] 复盘代码\n',
      );
      final afterEdit = vault.repository.listTasks(fileId: note.fileId);
      expect(afterEdit[1].title, '编写完整集成测试');
      expect(afterEdit[1].focusDate, isNull);
      expect(afterEdit[2].focusDate, '2026-12-05');

      // Trash removes derived tasks/FTS; restore revives them along with preserved plan!
      final trashed = await vault.repository.moveToTrash(note.osRelPath);
      expect(vault.repository.listTasks(fileId: note.fileId), isEmpty);
      expect(await vault.search.search('集成测试'), isEmpty);

      await vault.repository.restoreFromTrash(trashed.trashId);
      final afterRestore = vault.repository.listTasks(fileId: note.fileId);
      expect(afterRestore, hasLength(3));
      expect(afterRestore[2].focusDate, '2026-12-05');
      expect(
        (await vault.search.search('集成测试')).map((h) => h.fileId),
        contains(note.fileId),
      );
    });

    test('non-BMP emoji folders and tags match consistently across blinks/notes, folderPrefix, subtags, directory move, and trash', () async {
      final vault = await FileVault.create(
        configFor(
          Directory(p.join(tempRoot.path, 'v_emoji_modes')),
          folders: const FileVaultFolderSettings(
            blinksDir: '📝小记',
            notesDir: '📁项目',
            attachmentsDir: '📎附件',
          ),
          clock: () => DateTime(2026, 12, 5, 11, 22, 33),
        ),
      );
      addTearDown(vault.close);

      // Use CJK Extension B non-BMP letter `\u{20000}` (`length == 2` UTF-16
      // code units, 1 SQLite Unicode code point, matches BFM `\p{L}` tags).
      const nonBmpTag = '\u{20000}';
      final blink = await vault.repository.createBlink(
        bodyMd: 'emoji 小记内容 #$nonBmpTag/子标签',
      );
      final note = await vault.repository.createNote(
        title: '计划书',
        bodyMd: '# 计划书\n正文 #$nonBmpTag/子标签/细节\n',
        folderOsRelPath: '📁项目/子目录',
      );

      // Mode separation matches Dart `isBlinkFile`.
      final blinks = vault.repository.listBlinks();
      final notes = vault.repository.listNotes();
      expect(blinks.map((f) => f.fileId), equals(<String>[blink.fileId]));
      expect(notes.map((f) => f.fileId), equals(<String>[note.fileId]));

      // Folder prefix filter with non-BMP emoji directory.
      final underProject = vault.repository.listNotes(folderPrefix: '📁项目');
      expect(underProject.map((f) => f.fileId), equals(<String>[note.fileId]));

      // Hierarchical tag filter with non-BMP Unicode letter tag.
      final tagged = vault.repository.listFilesByTag(
        nonBmpTag,
        includeSubtags: true,
      );
      expect(
        tagged.map((f) => f.fileId).toSet(),
        equals(<String>{blink.fileId, note.fileId}),
      );

      // Directory move + trash/restore under non-BMP emoji path.
      final plan = await vault.links.planMove(
        fromOsRelPath: '📁项目',
        toOsRelPath: '📦归档',
      );
      expect(plan.isDirectory, isTrue);
      expect(plan.movedFiles.map((m) => m.fileId), contains(note.fileId));
      await vault.links.executeMove(plan, updateLinks: true);
      expect(
        vault.repository.listNotes(folderPrefix: '📦归档').map((f) => f.fileId),
        equals(<String>[note.fileId]),
      );

      final trashed = await vault.repository.moveToTrash('📦归档');
      expect(vault.repository.listNotes(folderPrefix: '📦归档'), isEmpty);
      await vault.repository.restoreFromTrash(trashed.trashId);
      expect(
        vault.repository.listNotes(folderPrefix: '📦归档').map((f) => f.fileId),
        equals(<String>[note.fileId]),
      );
    });
  });
}
