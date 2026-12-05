import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `DefaultTrashStore` tests on an isolated format 2 vault in the system
/// temp folder. Path rules, echo suppression and `dedupeName` are fakes.
void main() {
  late Directory tempRoot;
  late FileVault vault;
  late VaultFileIndex index;
  late _RecordingEcho echo;
  late DefaultTrashStore trash;
  final now = DateTime.utc(2026, 12, 4, 7, 30, 12, 345);

  File fileAt(String rel) => vault.layout.fileOf(rel);

  Matcher throwsBlink(BlinkErrorCode code) =>
      throwsA(isA<BlinkException>().having((e) => e.code, 'code', code));

  Future<String> addFile(String rel, String content) async {
    final file = fileAt(rel);
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
    return index
        .insert(
          NewVaultFile(
            osRelPath: rel,
            byteSize: file.lengthSync(),
            mtimeMs: file.statSync().modified.millisecondsSinceEpoch,
            contentSha256: sha256OfFileSync(file),
          ),
        )
        .fileId;
  }

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_fv_trash_test_');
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
    echo = _RecordingEcho();
    trash = DefaultTrashStore(
      layout: vault.layout,
      db: () => vault.mainDatabase,
      runWriteTx: vault.writeTransaction,
      index: index,
      echo: echo,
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

  test(
    'moves a file into .blink/trash/<stamp>/<rel path> and restores it',
    () async {
      final id = await addFile('笔记/计划.md', 'plan');

      final item = await trash.moveToTrash('笔记/计划.md');
      expect(item.trashRelPath, '20261204T073012345Z/笔记/计划.md');
      expect(item.originalOsRelPath, '笔记/计划.md');
      expect(item.fileId, id);
      expect(item.isDirectory, isFalse);
      expect(item.byteSize, 4);
      expect(item.contentSha256, isNotNull);
      expect(item.deletedAtUtc, now);
      expect(item.origin, TrashOrigin.app);
      expect(fileAt('笔记/计划.md').existsSync(), isFalse);
      final trashed = vault.layout.trashEntityFor(item.trashRelPath) as File;
      expect(await trashed.readAsString(), 'plan');
      expect(index.byId(id)!.isDeleted, isTrue);
      expect(echo.absent, contains('笔记/计划.md'));
      expect(trash.listItems().map((i) => i.trashId), <String>[item.trashId]);

      final restoredTo = await trash.restore(item.trashId);
      expect(restoredTo, '笔记/计划.md');
      expect(await fileAt('笔记/计划.md').readAsString(), 'plan');
      final record = index.byId(id)!;
      expect(record.isDeleted, isFalse);
      expect(record.osRelPath, '笔记/计划.md');
      expect(trash.listItems(), isEmpty);
      expect(echo.committed.single.pathKey, '笔记/计划.md');
      // Empty stamp folders are pruned; the trash root stays.
      expect(vault.layout.trashDir.existsSync(), isTrue);
      expect(vault.layout.trashDir.listSync(), isEmpty);
      await expectLater(
        trash.restore(item.trashId),
        throwsBlink(BlinkErrorCode.notFound),
      );
    },
  );

  test('restore appends (2) when the original name is taken', () async {
    final id = await addFile('a/Note.md', 'old');
    final item = await trash.moveToTrash('a/Note.md');
    // A different file now uses the name (differs only by case).
    await addFile('a/note.md', 'new');

    final restoredTo = await trash.restore(item.trashId);
    expect(restoredTo, 'a/Note (2).md');
    expect(await fileAt('a/Note (2).md').readAsString(), 'old');
    expect(await fileAt('a/note.md').readAsString(), 'new');
    expect(index.byId(id)!.osRelPath, 'a/Note (2).md');
    expect(index.byId(id)!.isDeleted, isFalse);
  });

  test('restore recreates missing parent folders', () async {
    final id = await addFile('deep/er/x.txt', 'x');
    final item = await trash.moveToTrash('deep/er/x.txt');
    await Directory(vault.layout.absolutePathOf('deep'))
        .delete(recursive: true);
    expect(await trash.restore(item.trashId), 'deep/er/x.txt');
    expect(await fileAt('deep/er/x.txt').readAsString(), 'x');
    expect(index.byId(id)!.isDeleted, isFalse);
  });

  test('folders move as a whole and keep every file id', () async {
    final a = await addFile('项目/a.md', 'a');
    final b = await addFile('项目/子/b.png', 'b');
    final outside = await addFile('项目外.md', 'c');

    final item = await trash.moveToTrash('项目');
    expect(item.isDirectory, isTrue);
    expect(item.fileId, isNull);
    expect(Directory(vault.layout.absolutePathOf('项目')).existsSync(), isFalse);
    expect(index.byId(a)!.isDeleted, isTrue);
    expect(index.byId(b)!.isDeleted, isTrue);
    expect(index.byId(outside)!.isDeleted, isFalse);
    expect(echo.absent, containsAll(<String>['项目', '项目/a.md', '项目/子/b.png']));

    await trash.restore(item.trashId);
    expect(await fileAt('项目/子/b.png').readAsString(), 'b');
    expect(index.byId(a)!.osRelPath, '项目/a.md');
    expect(index.byId(b)!.osRelPath, '项目/子/b.png');
    expect(index.byId(b)!.isDeleted, isFalse);
  });

  test('trashing the same path twice keeps both entries', () async {
    await addFile('dup.md', 'one');
    final first = await trash.moveToTrash('dup.md');
    await addFile('dup.md', 'two');
    final second = await trash.moveToTrash('dup.md');
    expect(second.trashRelPath, isNot(first.trashRelPath));
    expect(trash.listItems(), hasLength(2));
    expect(
      await (vault.layout.trashEntityFor(first.trashRelPath) as File)
          .readAsString(),
      'one',
    );
  });

  test('purge and emptyTrash delete permanently and keep records', () async {
    final id = await addFile('x.md', 'x');
    final one = await trash.moveToTrash('x.md');
    await addFile('dir/y.md', 'y');
    await trash.moveToTrash('dir');

    await trash.purge(one.trashId);
    expect(vault.layout.trashEntityFor(one.trashRelPath).existsSync(), isFalse);
    expect(trash.listItems(), hasLength(1));
    final purgedAt = vault.mainDatabase.select(
      'SELECT purged_at FROM trash_items WHERE trash_id = ?',
      <Object?>[one.trashId],
    ).single['purged_at'];
    expect(purgedAt, isNotNull);
    // The identity row stays tombstoned (history keeps pointing at it).
    expect(index.byId(id)!.isDeleted, isTrue);
    await expectLater(
      trash.purge(one.trashId),
      throwsBlink(BlinkErrorCode.notFound),
    );

    expect(await trash.emptyTrash(), 1);
    expect(trash.listItems(), isEmpty);
    expect(vault.layout.trashDir.listSync(), isEmpty);
    expect(await trash.emptyTrash(), 0);
  });

  test('refuses reserved paths and reports missing ones', () async {
    for (final bad in <String>[
      'vault.json',
      '.blink',
      '.blink/db',
      '../x',
      '',
      'bad\u0000name.md',
      if (Platform.isWindows) ...<String>[
        '${String.fromCharCode(0x43)}:/x.md',
        'a.md:evil',
      ],
    ]) {
      await expectLater(
        trash.moveToTrash(bad),
        throwsBlink(BlinkErrorCode.invalidArgument),
        reason: bad,
      );
    }
    expect(vault.layout.vaultJsonFile.existsSync(), isTrue);
    await expectLater(
      trash.moveToTrash('nope.md'),
      throwsBlink(BlinkErrorCode.notFound),
    );
  });

  test('never follows links out of the vault', () async {
    final outside = Directory(p.join(tempRoot.path, 'outside'));
    await outside.create();
    final victim = File(p.join(outside.path, 'victim.txt'));
    await victim.writeAsString('must survive');
    final link = Link(vault.layout.absolutePathOf('linked'));
    try {
      await link.create(outside.path);
    } on FileSystemException {
      markTestSkipped('cannot create links in this environment');
      return;
    }

    await expectLater(
      trash.moveToTrash('linked/victim.txt'),
      throwsBlink(BlinkErrorCode.invalidArgument),
    );
    expect(victim.existsSync(), isTrue);

    // Trashing the link moves the link itself; purging removes only it.
    final item = await trash.moveToTrash('linked');
    expect(FileSystemEntity.isLinkSync(link.path), isFalse);
    expect(victim.existsSync(), isTrue);
    await trash.purge(item.trashId);
    expect(await victim.readAsString(), 'must survive');
  });

  test(
    'restore re-dedupes if target appears before rename and commits echo after',
    () async {
      final id = await addFile('a/Note.md', 'old');
      final item = await trash.moveToTrash('a/Note.md');
      echo.begun.clear();
      echo.committed.clear();
      echo.aborted.clear();

      var sawPreRenameAbsent = false;
      var sawPostRenamePresent = false;
      echo.onBegin = (ticket) {
        if (ticket.pathKey == 'a/Note.md') {
          // Another process creates the target right after dedupe / begin.
          fileAt('a/Note.md').writeAsStringSync('concurrent arrival');
        } else if (ticket.pathKey == 'a/Note (2).md') {
          sawPreRenameAbsent = !fileAt('a/Note (2).md').existsSync();
        }
      };
      echo.onCommit = (ticket) {
        if (ticket.pathKey == 'a/Note (2).md') {
          sawPostRenamePresent = fileAt('a/Note (2).md').existsSync();
        }
      };

      final restoredTo = await trash.restore(item.trashId);
      expect(restoredTo, 'a/Note (2).md');
      expect(await fileAt('a/Note.md').readAsString(), 'concurrent arrival');
      expect(await fileAt('a/Note (2).md').readAsString(), 'old');
      expect(index.byId(id)!.osRelPath, 'a/Note (2).md');
      expect(echo.aborted.map((t) => t.pathKey), <String>['a/Note.md']);
      expect(echo.committed.map((t) => t.pathKey), <String>['a/Note (2).md']);
      expect(sawPreRenameAbsent, isTrue);
      expect(sawPostRenamePresent, isTrue);
    },
  );

  test('folder restore does not revive a file tombstoned separately at the same ms', () async {
    final externalGhost = await addFile('dir/ghost.md', 'gone');
    final inFolder = await addFile('dir/inside.md', 'in');

    // Simulate an external delete of dir/ghost.md in the exact same
    // millisecond that dir/ is moved to trash.
    await fileAt('dir/ghost.md').delete();
    index.markDeleted(externalGhost, at: now);

    final dirItem = await trash.moveToTrash('dir');
    expect(dirItem.deletedAtUtc, now);

    await trash.restore(dirItem.trashId);
    expect(index.byId(inFolder)!.isDeleted, isFalse);
    expect(index.byId(externalGhost)!.isDeleted, isTrue);
    expect(fileAt('dir/inside.md').existsSync(), isTrue);
    expect(fileAt('dir/ghost.md').existsSync(), isFalse);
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
  void Function(SelfWriteTicket ticket)? onBegin;
  void Function(SelfWriteTicket ticket)? onCommit;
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
    onBegin?.call(ticket);
    return ticket;
  }

  @override
  void commitSelfWrite(SelfWriteTicket ticket) {
    committed.add(ticket);
    onCommit?.call(ticket);
  }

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
