import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `DefaultVaultFileWriter` tests (atomic writes, guards, failure cleanup,
/// draft slots) on an isolated format 2 vault in the system temp folder.
/// Path rules, echo suppression and `dedupeName` are simple fakes.
void main() {
  late Directory tempRoot;
  late FileVault vault;
  late VaultFileIndex index;
  late DefaultHistoryStore history;
  late _RecordingEcho echo;
  late DefaultVaultFileWriter writer;
  final now = DateTime(2026, 12, 4, 15, 30, 12);

  String shaOf(String text) => sha256OfBytes(utf8.encode(text));
  File fileAt(String rel) => vault.layout.fileOf(rel);

  List<String> tempLeftovers() => vault.layout.root
      .listSync(recursive: true, followLinks: false)
      .map((e) => p.basename(e.path))
      .where((name) => name.endsWith('.blink-tmp'))
      .toList();

  Matcher throwsBlink(BlinkErrorCode code, {String? diagnostic}) => throwsA(
    isA<BlinkException>()
        .having((e) => e.code, 'code', code)
        .having(
          (e) => e.diagnostics.map((d) => d.code),
          'diagnostics',
          diagnostic == null ? anything : contains(diagnostic),
        ),
  );

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_fv_writer_test_');
    vault = await FileVault.create(
      FileVaultConfig(
        vaultDir: Directory(p.join(tempRoot.path, 'vault')),
        expectedChannel: BlinkChannel.blinkDev,
        deviceId: 'device-test',
        deviceName: 'Test Device',
      ),
    );
    index = VaultFileIndex(
      db: () => vault.mainDatabase,
      runWriteTx: vault.writeTransaction,
      logicalPath: (path) => path,
      pathKey: (path) => path.toLowerCase(),
      clock: () => now,
    );
    history = DefaultHistoryStore(
      layout: vault.layout,
      db: () => vault.mainDatabase,
      runWriteTx: vault.writeTransaction,
      deviceId: 'device-test',
      clock: () => now,
    );
    echo = _RecordingEcho();
    writer = DefaultVaultFileWriter(
      layout: vault.layout,
      db: () => vault.mainDatabase,
      runWriteTx: vault.writeTransaction,
      index: index,
      history: history,
      echo: echo,
      deviceName: 'Test:Device',
      pathKey: (path) => path.toLowerCase(),
      clock: () => now,
      dedupe: _fakeDedupe,
    );
  });

  tearDown(() async {
    await vault.close();
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  group('atomic writes', () {
    test('creates a file, indexes it, records history and the echo', () async {
      final result = await writer.writeString(
        '笔记/读书方法.md',
        '# 读书方法\n',
        createdAt: '2026-12-04T15:30:12.000+08:00',
      );

      expect(result.osRelPath, '笔记/读书方法.md');
      expect(result.sha256, shaOf('# 读书方法\n'));
      expect(result.byteSize, utf8.encode('# 读书方法\n').length);
      final file = fileAt('笔记/读书方法.md');
      // UTF-8 without BOM.
      expect(await file.readAsBytes(), utf8.encode('# 读书方法\n'));
      expect(
        result.mtimeMs,
        file.statSync().modified.toUtc().millisecondsSinceEpoch,
      );
      expect(tempLeftovers(), isEmpty);

      final record = index.activeByOsRelPath('笔记/读书方法.md')!;
      expect(record.fileId, result.fileId);
      expect(record.contentSha256, result.sha256);
      expect(record.kind, VaultFileKind.markdown);
      expect(record.createdAt, '2026-12-04T15:30:12.000+08:00');

      final revisions = history.listRevisions(result.fileId!);
      expect(revisions, hasLength(1));
      expect(revisions.single.origin, RevisionOrigin.app);
      expect(revisions.single.hasContent, isTrue);
      expect(await history.readContent(result.sha256), utf8.encode('# 读书方法\n'));

      expect(echo.begun.single.pathKey, '笔记/读书方法.md');
      expect(echo.begun.single.expectedSha256, result.sha256);
      expect(echo.begun.single.expectedByteSize, result.byteSize);
      expect(echo.committed, hasLength(1));
      expect(echo.aborted, isEmpty);
    });

    test('overwrites keep the file id and append revisions', () async {
      final first = await writer.writeString('a.md', 'v1');
      final second = await writer.writeString(
        'a.md',
        'v2',
        expectedBaseSha256: first.sha256,
      );
      expect(second.fileId, first.fileId);
      expect(await fileAt('a.md').readAsString(), 'v2');
      expect(index.activeByOsRelPath('a.md')!.contentSha256, shaOf('v2'));
      expect(
        history.listRevisions(first.fileId!).map((r) => r.sha256).toList(),
        <String>[shaOf('v2'), shaOf('v1')],
      );
      expect(tempLeftovers(), isEmpty);
    });

    test(
      'base mismatch and mustNotExist refuse without touching disk',
      () async {
        final first = await writer.writeString('a.md', 'v1');
        echo.begun.clear();

        await expectLater(
          writer.writeString('a.md', 'v2', expectedBaseSha256: shaOf('other')),
          throwsBlink(
            BlinkErrorCode.conflictPreserved,
            diagnostic: FileVaultDiagnosticCodes.draftBaseMismatch,
          ),
        );
        await expectLater(
          writer.writeString('a.md', 'v2', mustNotExist: true),
          throwsBlink(
            BlinkErrorCode.conflictPreserved,
            diagnostic: FileVaultDiagnosticCodes.draftBaseMismatch,
          ),
        );
        // Case twin already indexed (pathKey folds case).
        await expectLater(
          writer.writeString('A.md', 'v2', mustNotExist: true),
          throwsBlink(BlinkErrorCode.conflictPreserved),
        );
        // A base was given but the file does not exist.
        await expectLater(
          writer.writeString(
            'missing.md',
            'v2',
            expectedBaseSha256: first.sha256,
          ),
          throwsBlink(BlinkErrorCode.conflictPreserved),
        );

        expect(await fileAt('a.md').readAsString(), 'v1');
        expect(fileAt('missing.md').existsSync(), isFalse);
        expect(echo.begun, isEmpty);
        expect(history.listRevisions(first.fileId!), hasLength(1));
      },
    );

    test('refuses reserved, temp and escaping paths', () async {
      for (final bad in <String>[
        'vault.json',
        '.blink/db/blink.db',
        '.blink',
        '../outside.md',
        'a/../../outside.md',
        'notes/.a.md.1.abcd.blink-tmp',
        '',
        '/',
      ]) {
        await expectLater(
          writer.writeString(bad, 'x'),
          throwsBlink(BlinkErrorCode.invalidArgument),
          reason: bad,
        );
      }
      expect(File(p.join(tempRoot.path, 'outside.md')).existsSync(), isFalse);
    });

    test('a failed write leaves no temp file and no partial target', () async {
      // The target name is taken by a non-empty folder: the final rename
      // fails after the temp file was fully written.
      final blocker = Directory(p.join(vault.layout.root.path, 'busy.md'));
      await blocker.create();
      await File(p.join(blocker.path, 'keep.txt')).writeAsString('keep');

      await expectLater(
        writer.writeString('busy.md', 'new content'),
        throwsBlink(BlinkErrorCode.ioError),
      );
      expect(tempLeftovers(), isEmpty);
      expect(blocker.existsSync(), isTrue);
      expect(
        await File(p.join(blocker.path, 'keep.txt')).readAsString(),
        'keep',
      );
      expect(index.activeByOsRelPath('busy.md'), isNull);
      expect(echo.begun, hasLength(1));
      expect(echo.aborted, hasLength(1));
      expect(echo.committed, isEmpty);

      // Parent path is a file: fails before any temp file exists.
      await File(p.join(vault.layout.root.path, 'plain.txt'))
          .writeAsString('x');
      await expectLater(
        writer.writeString('plain.txt/child.md', 'y'),
        throwsBlink(BlinkErrorCode.ioError),
      );
      expect(tempLeftovers(), isEmpty);
    });

    test('an unrecorded external version is kept in history first', () async {
      final v1 = await writer.writeString('a.md', 'v1');
      await fileAt('a.md').writeAsString('external v2');
      await writer.writeString('a.md', 'v3');

      final revisions = history.listRevisions(v1.fileId!);
      expect(revisions.map((r) => r.sha256).toList(), <String>[
        shaOf('v3'),
        shaOf('external v2'),
        shaOf('v1'),
      ]);
      expect(revisions[1].origin, RevisionOrigin.external);
      expect(
        await history.readContent(shaOf('external v2')),
        utf8.encode('external v2'),
      );

      // An untracked file that already sits on disk is indexed and its
      // content recorded before the first app write replaces it.
      await fileAt('old.txt').writeAsString('found on disk');
      final replaced = await writer.writeString('old.txt', 'new');
      expect(
        history.listRevisions(replaced.fileId!).map((r) => r.sha256).toList(),
        <String>[shaOf('new'), shaOf('found on disk')],
      );
    });

    test('restoring an old version is a new write', () async {
      final v1 = await writer.writeString('a.md', 'v1');
      final v2 = await writer.writeString('a.md', 'v2');
      final old = await history.readContent(v1.sha256);
      await writer.writeBytes('a.md', old!, expectedBaseSha256: v2.sha256);
      expect(await fileAt('a.md').readAsString(), 'v1');
      expect(
        history.listRevisions(v1.fileId!).map((r) => r.sha256).toList(),
        <String>[shaOf('v1'), shaOf('v2'), shaOf('v1')],
      );
    });

    test('binary files record hash-only revisions', () async {
      final bytes = Uint8List.fromList(List<int>.generate(512, (i) => i % 256));
      final result = await writer.writeBytes('附件/2026/12/图.png', bytes);
      final revision = history.latestRevision(result.fileId!)!;
      expect(revision.hasContent, isFalse);
      expect(revision.sha256, sha256OfBytes(bytes));
      expect(history.hasContent(result.sha256), isFalse);
      expect(index.byId(result.fileId!)!.kind, VaultFileKind.image);
      expect(await fileAt('附件/2026/12/图.png').readAsBytes(), bytes);
    });

    test('long names use a short temp name and still write', () async {
      final longName = '${'长' * 70}.md'; // 212 UTF-8 bytes, 73 UTF-16 units.
      final result = await writer.writeString(longName, 'body');
      expect(await fileAt(longName).readAsString(), 'body');
      expect(result.osRelPath, longName);
      expect(tempLeftovers(), isEmpty);
    });

    test('concurrent writes to one path are serialized', () async {
      final writes = <Future<VaultWriteResult>>[
        for (var i = 0; i < 5; i++) writer.writeString('race.md', 'v$i'),
      ];
      final results = await Future.wait(writes);
      expect(results.map((r) => r.fileId).toSet(), hasLength(1));
      expect(await fileAt('race.md').readAsString(), 'v4');
      expect(history.listRevisions(results.first.fileId!), hasLength(5));
      expect(tempLeftovers(), isEmpty);
    });

    test(
      'target changing between check and rename aborts without overwriting',
      () async {
        final v1 = await writer.writeString('a.md', 'v1');
        echo.begun.clear();
        echo.committed.clear();
        echo.aborted.clear();

        // Simulate an external save right after beginSelfWrite, before rename.
        echo.onBegin = () {
          echo.onBegin = null;
          fileAt('a.md').writeAsStringSync('external concurrent edit');
        };
        await expectLater(
          writer.writeString('a.md', 'v2', expectedBaseSha256: v1.sha256),
          throwsBlink(
            BlinkErrorCode.conflictPreserved,
            diagnostic: FileVaultDiagnosticCodes.draftBaseMismatch,
          ),
        );
        expect(await fileAt('a.md').readAsString(), 'external concurrent edit');
        expect(tempLeftovers(), isEmpty);
        expect(echo.begun, hasLength(1));
        expect(echo.aborted, hasLength(1));
        expect(echo.committed, isEmpty);
      },
    );

    test('refuses writing through a symlink or junction', () async {
      final outside = Directory(p.join(tempRoot.path, 'outside'));
      await outside.create();
      final victim = File(p.join(outside.path, 'victim.md'));
      await victim.writeAsString('must survive');
      final link = Link(vault.layout.absolutePathOf('linked'));
      try {
        await link.create(outside.path);
      } on FileSystemException {
        markTestSkipped('cannot create links in this environment');
        return;
      }

      echo.begun.clear();
      await expectLater(
        writer.writeString('linked/victim.md', 'overwritten'),
        throwsBlink(BlinkErrorCode.invalidArgument),
      );
      await expectLater(
        writer.writeString('linked/new.md', 'escaped'),
        throwsBlink(BlinkErrorCode.invalidArgument),
      );
      await expectLater(
        writer.writeString('linked', 'replace link'),
        throwsBlink(BlinkErrorCode.invalidArgument),
      );

      expect(await victim.readAsString(), 'must survive');
      expect(File(p.join(outside.path, 'new.md')).existsSync(), isFalse);
      expect(echo.begun, isEmpty);
      expect(tempLeftovers(), isEmpty);
    });

    test('rejects invalid path segments up front', () async {
      echo.begun.clear();
      await expectLater(
        writer.writeString('bad\u0000name.md', 'x'),
        throwsBlink(BlinkErrorCode.invalidArgument),
      );
      if (Platform.isWindows) {
        final driveLike = '${String.fromCharCode(0x43)}:/x.md';
        for (final bad in <String>[
          driveLike,
          'a.md:evil',
          'CON.md',
          'sub/LPT1',
          'trailing.',
          'trailing ',
          'a<b>.md',
        ]) {
          await expectLater(
            writer.writeString(bad, 'x'),
            throwsBlink(BlinkErrorCode.invalidArgument),
            reason: bad,
          );
        }
      }
      expect(echo.begun, isEmpty);
      expect(tempLeftovers(), isEmpty);
    });
  });

  group('draft slots', () {
    FileDraft draft(
      String key,
      String rel,
      String body, {
      String? base,
      String? fileId,
      DateTime? updatedAt,
      String? createdAt,
    }) => FileDraft(
      draftKey: key,
      osRelPath: rel,
      body: body,
      baseSha256: base,
      fileId: fileId,
      updatedAtUtc: updatedAt ?? now.toUtc(),
      createdAt: createdAt,
    );

    test('save, read, list oldest first, upsert and discard', () {
      writer.saveDraft(
        draft('b', 'b.md', 'B', updatedAt: DateTime.utc(2026, 12, 4, 8)),
      );
      writer.saveDraft(
        draft('a', 'a.md', 'A', updatedAt: DateTime.utc(2026, 12, 4, 7)),
      );
      expect(writer.listDrafts().map((d) => d.draftKey).toList(), <String>[
        'a',
        'b',
      ]);

      writer.saveDraft(
        draft(
          'a',
          'a.md',
          'A2',
          updatedAt: DateTime.utc(2026, 12, 4, 9),
          createdAt: '2026-12-04T17:00:00.000+08:00',
        ),
      );
      final a = writer.readDraft('a')!;
      expect(a.body, 'A2');
      expect(a.createdAt, '2026-12-04T17:00:00.000+08:00');
      expect(a.updatedAtUtc, DateTime.utc(2026, 12, 4, 9));
      expect(writer.listDrafts().map((d) => d.draftKey).toList(), <String>[
        'b',
        'a',
      ]);

      writer.discardDraft('a');
      expect(writer.readDraft('a'), isNull);
      expect(
        () => writer.saveDraft(draft('x', '.blink/x.md', 'x')),
        throwsBlink(BlinkErrorCode.invalidArgument),
      );
      expect(
        () => writer.saveDraft(draft('x', 'x.md', 'x', base: 'nope')),
        throwsBlink(BlinkErrorCode.invalidArgument),
      );
    });

    test('flush writes a new file when the base still matches', () async {
      writer.saveDraft(
        draft(
          'memo',
          '小记/2026/12/2026-12-04 153012.md',
          '第一条小记',
          createdAt: '2026-12-04T15:30:12.000+08:00',
        ),
      );
      final result = await writer.flushDraft('memo');
      expect(result.outcome, DraftFlushOutcome.written);
      expect(result.writtenOsRelPath, '小记/2026/12/2026-12-04 153012.md');
      expect(
        await fileAt('小记/2026/12/2026-12-04 153012.md').readAsString(),
        '第一条小记',
      );
      expect(writer.readDraft('memo'), isNull);
      expect(
        index.byId(result.fileId!)!.createdAt,
        '2026-12-04T15:30:12.000+08:00',
      );

      // Editing the existing file: base = current disk hash.
      writer.saveDraft(
        draft(
          'memo',
          '小记/2026/12/2026-12-04 153012.md',
          '第一条小记（改）',
          base: result.sha256,
          fileId: result.fileId,
        ),
      );
      final second = await writer.flushDraft('memo');
      expect(second.outcome, DraftFlushOutcome.written);
      expect(second.fileId, result.fileId);
      expect(
        await fileAt('小记/2026/12/2026-12-04 153012.md').readAsString(),
        '第一条小记（改）',
      );
    });

    test('flush with identical content only clears the slot', () async {
      final written = await writer.writeString('a.md', 'same');
      writer.saveDraft(
        draft('k', 'a.md', 'same', base: shaOf('stale base'), fileId: null),
      );
      final result = await writer.flushDraft('k');
      expect(result.outcome, DraftFlushOutcome.unchanged);
      expect(result.fileId, written.fileId);
      expect(writer.readDraft('k'), isNull);
      expect(history.listRevisions(written.fileId!), hasLength(1));
      await expectLater(
        writer.flushDraft('k'),
        throwsBlink(BlinkErrorCode.notFound),
      );
    });

    test(
      'recovery saves a conflict copy when the disk changed meanwhile',
      () async {
        final v1 = await writer.writeString('笔记/计划.md', 'v1');
        writer.saveDraft(
          draft('k1', '笔记/计划.md', 'mine', base: v1.sha256, fileId: v1.fileId),
        );
        // BLINK was closed; another program edited the file.
        await fileAt('笔记/计划.md').writeAsString('theirs');

        final results = await writer.recoverPendingDrafts();
        expect(results, hasLength(1));
        final result = results.single;
        expect(result.outcome, DraftFlushOutcome.conflictCopy);
        expect(
          result.writtenOsRelPath,
          '笔记/计划 (冲突副本 TestDevice 2026-12-04 1530).md',
        );
        expect(await fileAt('笔记/计划.md').readAsString(), 'theirs');
        expect(await fileAt(result.writtenOsRelPath).readAsString(), 'mine');
        expect(writer.readDraft('k1'), isNull);

        final revisions = history.listRevisions(v1.fileId!);
        expect(revisions.first.sha256, shaOf('theirs'));
        expect(revisions.first.origin, RevisionOrigin.external);
        expect(
          await history.readContent(shaOf('theirs')),
          utf8.encode('theirs'),
        );
        expect(
          index.activeByOsRelPath(result.writtenOsRelPath)!.fileId,
          result.fileId,
        );

        // A second conflict in the same minute gets a deduped name.
        writer.saveDraft(
          draft('k2', '笔记/计划.md', 'mine again', base: v1.sha256),
        );
        final again = await writer.flushDraft('k2');
        expect(again.outcome, DraftFlushOutcome.conflictCopy);
        expect(
          again.writtenOsRelPath,
          '笔记/计划 (冲突副本 TestDevice 2026-12-04 1530) (2).md',
        );
        expect(await fileAt('笔记/计划.md').readAsString(), 'theirs');
      },
    );

    test(
      'conflict copy preserves compound .tar.gz and fits 180 B/units budget',
      () async {
        // Compound archive extension stays intact.
        final arch = await writer.writeString('archive.tar.gz', 'v1');
        writer.saveDraft(
          draft('arc', 'archive.tar.gz', 'mine', base: arch.sha256),
        );
        await fileAt('archive.tar.gz').writeAsString('theirs');
        final arcRes = await writer.flushDraft('arc');
        expect(arcRes.outcome, DraftFlushOutcome.conflictCopy);
        expect(
          arcRes.writtenOsRelPath,
          'archive (冲突副本 TestDevice 2026-12-04 1530).tar.gz',
        );

        // Long CJK + ZWJ stem truncates cleanly inside 180 UTF-8 B / UTF-16 units.
        final longName = '${'笔' * 55}👨‍👩‍👧‍👦.md';
        final longV1 = await writer.writeString(longName, 'v1');
        writer.saveDraft(draft('long', longName, 'mine', base: longV1.sha256));
        await fileAt(longName).writeAsString('theirs');
        final longRes = await writer.flushDraft('long');
        expect(longRes.outcome, DraftFlushOutcome.conflictCopy);
        final copyBase = p.basename(longRes.writtenOsRelPath);
        expect(copyBase, endsWith('.md'));
        expect(
          utf8.encode(copyBase).length,
          lessThanOrEqualTo(safeSegmentMaxUtf8Bytes),
        );
        expect(copyBase.length, lessThanOrEqualTo(safeSegmentMaxUtf16Units));
        expect(isSafeFileName(copyBase), isTrue);
      },
    );

    test('recovery handles both branches and keeps failed slots', () async {
      final kept = await writer.writeString('keep.md', 'base');
      writer.saveDraft(
        draft(
          'ok',
          'keep.md',
          'edited',
          base: kept.sha256,
          updatedAt: DateTime.utc(2026, 12, 4, 7),
        ),
      );
      // A new file whose name was taken by someone else meanwhile.
      await fileAt('new.md').writeAsString('someone else');
      writer.saveDraft(
        draft(
          'taken',
          'new.md',
          'my new',
          updatedAt: DateTime.utc(2026, 12, 4, 8),
        ),
      );
      // Unwritable target (parent is a file): must fail and stay queued.
      await fileAt('blocker').writeAsString('x');
      writer.saveDraft(
        draft(
          'bad',
          'blocker/child.md',
          'lost?',
          updatedAt: DateTime.utc(2026, 12, 4, 6),
        ),
      );

      final results = await writer.recoverPendingDrafts();
      expect(
        {for (final r in results) r.draftKey: r.outcome},
        <String, DraftFlushOutcome>{
          'ok': DraftFlushOutcome.written,
          'taken': DraftFlushOutcome.conflictCopy,
        },
      );
      expect(await fileAt('keep.md').readAsString(), 'edited');
      expect(await fileAt('new.md').readAsString(), 'someone else');
      expect(writer.readDraft('bad')!.body, 'lost?');
      expect(tempLeftovers(), isEmpty);
    });

    test('a body typed during the flush survives, rebased', () async {
      final base = await writer.writeString('a.md', 'v1');
      writer.saveDraft(draft('k', 'a.md', 'v2', base: base.sha256));
      echo.onBegin = () {
        echo.onBegin = null;
        writer.saveDraft(
          draft(
            'k',
            'a.md',
            'v3',
            base: base.sha256,
            updatedAt: now.toUtc().add(const Duration(seconds: 1)),
          ),
        );
      };
      final result = await writer.flushDraft('k');
      expect(result.outcome, DraftFlushOutcome.written);
      expect(await fileAt('a.md').readAsString(), 'v2');

      final pending = writer.readDraft('k')!;
      expect(pending.body, 'v3');
      expect(pending.baseSha256, shaOf('v2'));
      final next = await writer.flushDraft('k');
      expect(next.outcome, DraftFlushOutcome.written);
      expect(await fileAt('a.md').readAsString(), 'v3');
      expect(writer.readDraft('k'), isNull);
    });

    test('a body typed during a conflict-copy flush follows the conflict copy', () async {
      final v1 = await writer.writeString('笔记/计划.md', 'v1');
      writer.saveDraft(
        draft('k', '笔记/计划.md', 'mine 1', base: v1.sha256, fileId: v1.fileId),
      );
      await fileAt('笔记/计划.md').writeAsString('theirs');

      echo.onBegin = () {
        echo.onBegin = null;
        writer.saveDraft(
          draft(
            'k',
            '笔记/计划.md',
            'mine 2',
            base: v1.sha256,
            fileId: v1.fileId,
            updatedAt: now.toUtc().add(const Duration(seconds: 1)),
          ),
        );
      };

      final first = await writer.flushDraft('k');
      expect(first.outcome, DraftFlushOutcome.conflictCopy);
      final copyPath = first.writtenOsRelPath;
      expect(await fileAt(copyPath).readAsString(), 'mine 1');
      expect(await fileAt('笔记/计划.md').readAsString(), 'theirs');

      final pending = writer.readDraft('k')!;
      expect(pending.osRelPath, copyPath);
      expect(pending.baseSha256, first.sha256);
      expect(pending.body, 'mine 2');

      // Next flush updates the conflict copy instead of creating a second one.
      final second = await writer.flushDraft('k');
      expect(second.outcome, DraftFlushOutcome.written);
      expect(second.writtenOsRelPath, copyPath);
      expect(await fileAt(copyPath).readAsString(), 'mine 2');
      expect(await fileAt('笔记/计划.md').readAsString(), 'theirs');
      expect(writer.readDraft('k'), isNull);
    });

    test(
      'new-file draft whose path appears mid-write falls back to conflict copy',
      () async {
        writer.saveDraft(draft('k', 'fresh.md', 'my draft'));
        echo.onBegin = () {
          echo.onBegin = null;
          fileAt('fresh.md').writeAsStringSync('external creation');
        };

        final result = await writer.flushDraft('k');
        expect(result.outcome, DraftFlushOutcome.conflictCopy);
        expect(await fileAt('fresh.md').readAsString(), 'external creation');
        expect(
          await fileAt(result.writtenOsRelPath).readAsString(),
          'my draft',
        );
        // External file must also have been recorded in history.
        final externalRec = index.activeByOsRelPath('fresh.md')!;
        expect(
          history.latestRevision(externalRec.fileId)!.sha256,
          shaOf('external creation'),
        );
      },
    );
  });
}

/// `dedupeName` stand-in: ` (n)` before the last extension.
String _fakeDedupe(String name, bool Function(String candidate) isTaken) {
  if (!isTaken(name)) {
    return name;
  }
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var n = 2; ; n++) {
    final candidate = '$stem ($n)$ext';
    if (!isTaken(candidate)) {
      return candidate;
    }
  }
}

final class _RecordingEcho implements EchoSuppressor {
  final List<SelfWriteTicket> begun = <SelfWriteTicket>[];
  final List<SelfWriteTicket> committed = <SelfWriteTicket>[];
  final List<SelfWriteTicket> aborted = <SelfWriteTicket>[];
  final List<String> absent = <String>[];
  void Function()? onBegin;
  var _nextId = 0;

  @override
  SelfWriteTicket beginSelfWrite(
    String osRelPath,
    String expectedSha256, {
    int? expectedByteSize,
  }) {
    final ticket = SelfWriteTicket(
      id: _nextId++,
      pathKey: osRelPath,
      expectedSha256: expectedSha256,
      expectedByteSize: expectedByteSize,
    );
    begun.add(ticket);
    onBegin?.call();
    return ticket;
  }

  @override
  void commitSelfWrite(SelfWriteTicket ticket) => committed.add(ticket);

  @override
  void abortSelfWrite(SelfWriteTicket ticket) => aborted.add(ticket);

  @override
  void expectAbsent(String osRelPath) => absent.add(osRelPath);

  @override
  bool hasExpectation(String osRelPath) => false;

  @override
  bool consumeIfEcho(String osRelPath, {required String? diskSha256}) => false;

  @override
  void clear() {}
}
