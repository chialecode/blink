import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Records history calls instead of writing `.blink/history/` (the real store
/// is implementer C's; the scanner only needs the interface).
final class _FakeHistory implements HistoryStore {
  final List<_HistoryCall> calls = <_HistoryCall>[];

  @override
  Future<FileRevision> recordTextVersion({
    required String fileId,
    required Uint8List bytes,
    required RevisionOrigin origin,
    String? sha256,
    DateTime? seenAt,
  }) async {
    expect(sha256, sha256OfBytes(bytes), reason: 'scanner passes a true hash');
    calls.add(_HistoryCall(fileId, sha256!, origin, bytes));
    return _revision(fileId, sha256, bytes.length, origin, hasContent: true);
  }

  @override
  FileRevision recordBinaryVersion({
    required String fileId,
    required String sha256,
    required int byteSize,
    required RevisionOrigin origin,
    DateTime? seenAt,
  }) {
    calls.add(_HistoryCall(fileId, sha256, origin, null));
    return _revision(fileId, sha256, byteSize, origin, hasContent: false);
  }

  FileRevision _revision(
    String fileId,
    String sha256,
    int size,
    RevisionOrigin origin, {
    required bool hasContent,
  }) => FileRevision(
    revisionId: calls.length,
    fileId: fileId,
    sha256: sha256,
    byteSize: size,
    seenAtUtc: DateTime.now().toUtc(),
    origin: origin,
    deviceId: 'test-device',
    hasContent: hasContent,
  );

  @override
  List<FileRevision> listRevisions(String fileId) => const <FileRevision>[];

  @override
  FileRevision? latestRevision(String fileId) => null;

  @override
  bool hasContent(String sha256) => false;

  @override
  Future<Uint8List?> readContent(String sha256) async => null;
}

final class _HistoryCall {
  _HistoryCall(this.fileId, this.sha256, this.origin, this.bytes);

  final String fileId;
  final String sha256;
  final RevisionOrigin origin;

  /// `null` for binary (hash-only) revisions.
  final Uint8List? bytes;
}

void main() {
  late Directory tempRoot;
  late Directory vaultDir;
  late FileVault vault;
  late VaultFileIndex index;
  late _FakeHistory history;
  late DefaultEchoSuppressor echo;
  late DefaultVaultScanner scanner;

  DefaultVaultScanner scannerFor(
    FileVaultLayout layout, {
    VaultScannerConfig? config,
  }) => DefaultVaultScanner(
    layout: layout,
    expectedMeta: vault.meta,
    db: () => vault.mainDatabase,
    runWriteTx: vault.writeTransaction,
    index: index,
    history: history,
    echo: echo,
    config:
        config ??
        const VaultScannerConfig(
          batchRows: 7, // small batches exercise the chunking
          yieldInterval: Duration.zero,
          lockedFileRetryDelays: <Duration>[Duration(milliseconds: 10)],
        ),
    logicalPath: (path) => path,
  );

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_scanner_test_');
    vaultDir = Directory(p.join(tempRoot.path, 'vault'));
    await vaultDir.create();
    vault = await FileVault.create(
      FileVaultConfig(
        vaultDir: vaultDir,
        expectedChannel: BlinkChannel.blinkDev,
        deviceName: 'Test Device',
      ),
    );
    index = VaultFileIndex(
      db: () => vault.mainDatabase,
      runWriteTx: vault.writeTransaction,
      logicalPath: (path) => path,
      pathKey: (path) => path.toLowerCase(),
    );
    history = _FakeHistory();
    echo = DefaultEchoSuppressor(pathKey: (path) => path.toLowerCase());
    scanner = scannerFor(vault.layout);
  });

  tearDown(() async {
    await vault.close();
    if (await tempRoot.exists()) {
      final target = Platform.isWindows && !tempRoot.path.startsWith(r'\\?\')
          ? Directory('\\\\?\\${p.normalize(tempRoot.absolute.path)}')
          : tempRoot;
      await target.delete(recursive: true);
    }
  });

  String absOf(String rel) =>
      p.joinAll(<String>[vaultDir.path, ...rel.split('/')]);

  File write(String rel, String content) {
    final file = File(absOf(rel));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    return file;
  }

  File writeBytes(String rel, List<int> bytes) {
    final file = File(absOf(rel));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
    return file;
  }

  Set<String> activePaths() =>
      index.activeUnder('').map((r) => r.osRelPath).toSet();

  String idOf(String rel) => index.activeByOsRelPath(rel)!.fileId;

  /// [n] files named `bulk/f<i>.md` with distinct content.
  Future<void> seedBulk(int n) async {
    for (var i = 0; i < n; i++) {
      write('bulk/f$i.md', 'file number $i');
    }
    final report = await scanner.fullScan();
    expect(report.added, n);
  }

  group('fullScan', () {
    test('indexes user files and skips reserved, hidden, temp, nested and '
        'linked entries', () async {
      write('a.md', '# a');
      write('sub/b.txt', 'plain');
      writeBytes('sub/deep/c.png', <int>[0x89, 0x50, 0x4e, 0x47, 1, 2, 3]);
      write('.hidden.md', 'hidden');
      write('.git/config', '[core]');
      write('sub/.b.txt.1700000000.abcd.blink-tmp', 'temp');
      write('secret/.blink-private', '');
      write('secret/s.md', 'private note');
      write(
        'nested/vault.json',
        FileVaultMetaStore.encode(
          FileVaultMeta.create(channel: BlinkChannel.blink),
        ),
      );
      write('nested/inner.md', 'other vault');
      write('notavault/vault.json', jsonEncode(<String, Object?>{'foo': 1}));
      write('notavault/x.md', 'regular');

      final outside = Directory(p.join(tempRoot.path, 'outside'));
      File(p.join(outside.path, 'leak.md'))
        ..createSync(recursive: true)
        ..writeAsStringSync('outside the vault');
      var linked = false;
      try {
        // Windows: a directory junction; POSIX: a symlink.
        Link(absOf('linked')).createSync(outside.path);
        linked = true;
      } on FileSystemException {
        linked = false;
      }

      final report = await scanner.fullScan();
      final expected = <String>{
        'a.md',
        'sub/b.txt',
        'sub/deep/c.png',
        'secret/.blink-private',
        'secret/s.md',
        'notavault/vault.json',
        'notavault/x.md',
      };
      expect(activePaths(), expected);
      expect(report.added, expected.length);
      expect(report.vaultUnavailable, isFalse);
      expect(report.skippedNestedVaults, <String>['nested']);
      if (linked) {
        expect(activePaths().any((path) => path.startsWith('linked')), isFalse);
      }
      // Every newly found file gets an external revision: text with bytes,
      // binary hash-only.
      expect(history.calls, hasLength(expected.length));
      expect(
        history.calls.every((c) => c.origin == RevisionOrigin.external),
        isTrue,
      );
      final png = history.calls.singleWhere(
        (c) => c.fileId == idOf('sub/deep/c.png'),
      );
      expect(png.bytes, isNull);
      final md = history.calls.singleWhere((c) => c.fileId == idOf('a.md'));
      expect(utf8.decode(md.bytes!), '# a');
      final row = index.activeByOsRelPath('a.md')!;
      expect(row.contentSha256, sha256OfBytes(utf8.encode('# a')));
      expect(row.byteSize, 3);
    });

    test('an unchanged vault produces no writes', () async {
      write('a.md', 'one');
      write('b/c.md', 'two');
      await scanner.fullScan();
      final calls = history.calls.length;
      final report = await scanner.fullScan();
      expect(report.added, 0);
      expect(report.modified, 0);
      expect(report.moved, 0);
      expect(report.deleted, 0);
      expect(report.unchanged, 2);
      expect(history.calls.length, calls);
    });

    test('external modification records history and keeps file_id', () async {
      write('note.md', 'v1');
      await scanner.fullScan();
      final id = idOf('note.md');
      write('note.md', 'version two');
      final report = await scanner.fullScan();
      expect(report.modified, 1);
      expect(idOf('note.md'), id);
      final last = history.calls.last;
      expect(last.fileId, id);
      expect(last.origin, RevisionOrigin.external);
      expect(utf8.decode(last.bytes!), 'version two');
      expect(
        index.byId(id)!.contentSha256,
        sha256OfBytes(utf8.encode('version two')),
      );
    });

    test('touch without content change updates metadata only', () async {
      final file = write('note.md', 'same');
      await scanner.fullScan();
      final calls = history.calls.length;
      file.setLastModifiedSync(DateTime.now().add(const Duration(minutes: 5)));
      final report = await scanner.fullScan();
      expect(report.modified, 0);
      expect(history.calls.length, calls);
      expect(
        index.activeByOsRelPath('note.md')!.mtimeMs,
        file.statSync().modified.millisecondsSinceEpoch,
      );
    });

    test('rename and cross-directory move keep file_id', () async {
      write('a.md', 'alpha');
      write('sub/b.txt', 'bravo');
      write('keep.md', 'keep');
      await scanner.fullScan();
      final a = idOf('a.md');
      final b = idOf('sub/b.txt');
      File(absOf('a.md')).renameSync(absOf('renamed.md'));
      Directory(absOf('other')).createSync();
      File(absOf('sub/b.txt')).renameSync(absOf('other/b.txt'));
      final report = await scanner.fullScan();
      expect(report.moved, 2);
      expect(report.added, 0);
      expect(report.deleted, 0);
      expect(idOf('renamed.md'), a);
      expect(idOf('other/b.txt'), b);
      expect(activePaths(), <String>{'renamed.md', 'other/b.txt', 'keep.md'});
    });

    test('a copy gets a new file_id; the original keeps its own', () async {
      write('a.md', 'alpha');
      await scanner.fullScan();
      final a = idOf('a.md');
      write('copy/a.md', 'alpha');
      final report = await scanner.fullScan();
      expect(report.added, 1);
      expect(report.moved, 0);
      expect(idOf('a.md'), a);
      expect(idOf('copy/a.md'), isNot(a));
    });

    test('a small external delete tombstones the row', () async {
      await seedBulk(30);
      final id = idOf('bulk/f0.md');
      File(absOf('bulk/f0.md')).deleteSync();
      final report = await scanner.fullScan();
      expect(report.deleted, 1);
      expect(report.pendingDeleteBatchId, isNull);
      expect(index.byId(id)!.isDeleted, isTrue);
      expect(index.activeCount(), 29);
    });

    test('more than 20 deletes are held for confirmation', () async {
      await seedBulk(30);
      for (var i = 0; i < 25; i++) {
        File(absOf('bulk/f$i.md')).deleteSync();
      }
      final report = await scanner.fullScan();
      expect(report.deleted, 0);
      expect(report.pendingDeleteCount, 25);
      final batchId = report.pendingDeleteBatchId!;
      expect(isValidUuidV7(batchId), isTrue);
      expect(
        index.activeCount(),
        30,
        reason: 'index untouched until confirmed',
      );
      final pending = scanner.listPendingDeletes(batchId: batchId);
      expect(pending, hasLength(25));
      expect(pending.first.batchId, batchId);
      expect(scanner.listPendingDeletes(), hasLength(25));

      // A second pass does not open another batch or delete anything.
      final again = await scanner.fullScan();
      expect(again.pendingDeleteBatchId, isNull);
      expect(again.deleted, 0);
      expect(scanner.listPendingDeletes(), hasLength(25));

      // One file comes back before the user confirms.
      write('bulk/f3.md', 'file number 3');
      await scanner.fullScan();
      expect(scanner.listPendingDeletes(batchId: batchId), hasLength(24));

      final confirmed = await scanner.confirmPendingDeletes(batchId);
      expect(confirmed, 24);
      expect(scanner.listPendingDeletes(), isEmpty);
      expect(index.activeCount(), 6);
      expect(index.activeByOsRelPath('bulk/f3.md'), isNotNull);
    });

    test('more than 10 % of the vault is held even below 20 files', () async {
      await seedBulk(12);
      File(absOf('bulk/f0.md')).deleteSync();
      File(absOf('bulk/f1.md')).deleteSync();
      final report = await scanner.fullScan();
      expect(report.pendingDeleteCount, 2);
      expect(report.deleted, 0);
      expect(index.activeCount(), 12);
    });

    test('a mass move across folders is paired, never deleted', () async {
      await seedBulk(30);
      final ids = <String, String>{
        for (var i = 0; i < 30; i++) 'f$i.md': idOf('bulk/f$i.md'),
      };
      Directory(absOf('moved')).createSync();
      for (var i = 0; i < 25; i++) {
        File(absOf('bulk/f$i.md')).renameSync(absOf('moved/f$i.md'));
      }
      final report = await scanner.fullScan();
      expect(report.moved, 25);
      expect(report.pendingDeleteCount, 0);
      expect(report.deleted, 0);
      for (var i = 0; i < 25; i++) {
        expect(idOf('moved/f$i.md'), ids['f$i.md']);
      }
    });

    test(
      'a pending file found elsewhere later is moved and unpended',
      () async {
        await seedBulk(30);
        final id = idOf('bulk/f7.md');
        final saved = File(absOf('bulk/f7.md')).readAsBytesSync();
        for (var i = 0; i < 25; i++) {
          File(absOf('bulk/f$i.md')).deleteSync();
        }
        final first = await scanner.fullScan();
        expect(first.pendingDeleteCount, 25);
        writeBytes('restored/f7.md', saved);
        final second = await scanner.fullScan();
        expect(second.moved, 1);
        expect(idOf('restored/f7.md'), id);
        expect(scanner.listPendingDeletes(), hasLength(24));
      },
    );

    test('vault.json removed: unavailable and nothing is deleted', () async {
      write('a.md', 'a');
      write('b.md', 'b');
      await scanner.fullScan();
      expect(scanner.isVaultAlive(), isTrue);
      File(absOf('a.md')).deleteSync();
      File(absOf('b.md')).deleteSync();
      vault.layout.vaultJsonFile.deleteSync();
      expect(scanner.isVaultAlive(), isFalse);
      final report = await scanner.fullScan();
      expect(report.vaultUnavailable, isTrue);
      expect(report.deleted, 0);
      expect(index.activeCount(), 2);
      final incremental = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'a.md', 'b.md'}),
      );
      expect(incremental.vaultUnavailable, isTrue);
      expect(index.activeCount(), 2);
    });

    test('another vault at the same path is unavailable', () async {
      write('a.md', 'a');
      await scanner.fullScan();
      await FileVaultMetaStore.write(
        vault.layout.vaultJsonFile,
        FileVaultMeta.create(channel: BlinkChannel.blinkDev),
      );
      File(absOf('a.md')).deleteSync();
      final report = await scanner.fullScan();
      expect(report.vaultUnavailable, isTrue);
      expect(index.activeCount(), 1);
    });

    test('missing root: unavailable, confirm deletes nothing', () async {
      await seedBulk(30);
      for (var i = 0; i < 25; i++) {
        File(absOf('bulk/f$i.md')).deleteSync();
      }
      final batchId = (await scanner.fullScan()).pendingDeleteBatchId!;
      final gone = scannerFor(
        FileVaultLayout(Directory(p.join(tempRoot.path, 'unplugged'))),
      );
      expect(gone.isVaultAlive(), isFalse);
      final report = await gone.fullScan();
      expect(report.vaultUnavailable, isTrue);
      expect(await gone.confirmPendingDeletes(batchId), 0);
      expect(index.activeCount(), 30);
      expect(gone.listPendingDeletes(batchId: batchId), hasLength(25));
    });

    test('a folder that becomes a nested vault leaves the index', () async {
      await seedBulk(30);
      write('inner/one.md', 'one');
      await scanner.fullScan();
      write(
        'inner/vault.json',
        FileVaultMetaStore.encode(
          FileVaultMeta.create(channel: BlinkChannel.blink),
        ),
      );
      final report = await scanner.fullScan();
      expect(report.skippedNestedVaults, <String>['inner']);
      expect(report.deleted, 1);
      expect(index.activeByOsRelPath('inner/one.md'), isNull);
    });

    test(
      'includeHidden indexes dot files but never .blink or vault.json',
      () async {
        write('.config/tool.md', 'dot');
        write('.root.md', 'dot');
        final hidden = scannerFor(
          vault.layout,
          config: const VaultScannerConfig(
            includeHidden: true,
            yieldInterval: Duration.zero,
          ),
        );
        await hidden.fullScan();
        final paths = activePaths();
        expect(paths, containsAll(<String>['.config/tool.md', '.root.md']));
        expect(paths.any((path) => path.startsWith('.blink/')), isFalse);
        expect(paths.contains('vault.json'), isFalse);
      },
    );

    test(
      'a locked file is left for the next pass',
      () async {
        write('locked.md', 'v1');
        await scanner.fullScan();
        final id = idOf('locked.md');
        final raf = File(absOf('locked.md')).openSync(mode: FileMode.append);
        try {
          raf.writeStringSync(' and more');
          raf.flushSync();
          raf.lockSync(FileLock.exclusive);
          final report = await scanner.fullScan();
          expect(report.modified, 0);
          expect(report.deleted, 0);
          expect(index.byId(id)!.isDeleted, isFalse);
        } finally {
          raf.unlockSync();
          raf.closeSync();
        }
        final report = await scanner.fullScan();
        expect(report.modified, 1);
        expect(idOf('locked.md'), id);
      },
      skip: Platform.isWindows ? false : 'mandatory byte-range locks: Windows',
    );

    test('paths beyond MAX_PATH are scanned', () async {
      final segments = List<String>.generate(12, (i) => 'segment_$i' * 3);
      final relDir = segments.join('/');
      final abs = '\\\\?\\${p.normalize(absOf(relDir))}';
      Directory(abs).createSync(recursive: true);
      File('$abs\\deep.md').writeAsStringSync('deep');
      expect(absOf('$relDir/deep.md').length, greaterThan(260));
      final report = await scanner.fullScan();
      expect(report.added, 1);
      expect(activePaths(), <String>{'$relDir/deep.md'});
      File('$abs\\deep.md').writeAsStringSync('deeper content');
      expect((await scanner.fullScan()).modified, 1);
    }, skip: Platform.isWindows ? false : 'extended-length paths: Windows');
  });

  group('reconcileChanges', () {
    test('dirty paths pick up create, modify and delete', () async {
      await seedBulk(30);
      write('new.md', 'new');
      write('bulk/f1.md', 'changed content');
      File(absOf('bulk/f2.md')).deleteSync();
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(
          dirtyOsRelPaths: <String>{'new.md', 'bulk/f1.md', 'bulk/f2.md'},
        ),
      );
      expect(report.added, 1);
      expect(report.modified, 1);
      expect(report.deleted, 1);
      expect(index.activeByOsRelPath('bulk/f2.md'), isNull);
    });

    test('watcher file and directory moves keep file_id', () async {
      write('a.md', 'alpha');
      write('dir/x.md', 'x');
      write('dir/sub/y.md', 'y');
      await scanner.fullScan();
      final a = idOf('a.md');
      final x = idOf('dir/x.md');
      final y = idOf('dir/sub/y.md');
      File(absOf('a.md')).renameSync(absOf('b.md'));
      Directory(absOf('dir')).renameSync(absOf('renamed'));
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(
          moves: <VaultPathMove>[
            const VaultPathMove(fromOsRelPath: 'a.md', toOsRelPath: 'b.md'),
            const VaultPathMove(
              fromOsRelPath: 'dir',
              toOsRelPath: 'renamed',
              isDirectory: true,
            ),
          ],
        ),
      );
      expect(report.moved, 3);
      expect(report.added, 0);
      expect(report.deleted, 0);
      expect(idOf('b.md'), a);
      expect(idOf('renamed/x.md'), x);
      expect(idOf('renamed/sub/y.md'), y);
    });

    test('cross-directory DELETE + CREATE pairs keep file_id', () async {
      write('subA/cross.md', 'cross');
      await scanner.fullScan();
      final id = idOf('subA/cross.md');
      Directory(absOf('subB')).createSync();
      File(absOf('subA/cross.md')).renameSync(absOf('subB/cross.md'));
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(
          dirtyOsRelPaths: <String>{'subA/cross.md', 'subB/cross.md', 'subB'},
        ),
      );
      expect(report.moved, 1);
      expect(report.added, 0);
      expect(report.deleted, 0);
      expect(idOf('subB/cross.md'), id);
    });

    test('a move whose DELETE half was missed still pairs', () async {
      write('subA/cross.md', 'cross');
      await scanner.fullScan();
      final id = idOf('subA/cross.md');
      Directory(absOf('subB')).createSync();
      File(absOf('subA/cross.md')).renameSync(absOf('subB/cross.md'));
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'subB/cross.md'}),
      );
      expect(report.moved, 1);
      expect(idOf('subB/cross.md'), id);
      expect(activePaths(), <String>{'subB/cross.md'});
    });

    test('a folder moved in from outside is walked', () async {
      final outside = Directory(p.join(tempRoot.path, 'imported_dir'));
      for (var i = 0; i < 5; i++) {
        File(p.join(outside.path, 'n$i.md'))
          ..createSync(recursive: true)
          ..writeAsStringSync('imported $i');
      }
      File(p.join(outside.path, '.hidden', 'h.md'))
        ..createSync(recursive: true)
        ..writeAsStringSync('hidden');
      outside.renameSync(absOf('imported_dir'));
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'imported_dir'}),
      );
      expect(report.added, 5);
      expect(activePaths(), <String>{
        for (var i = 0; i < 5; i++) 'imported_dir/n$i.md',
      });
    });

    test('a deleted folder tombstones its rows (DELETE.isDirectory is '
        'never trusted)', () async {
      await seedBulk(30);
      write('gone/a.md', 'a');
      write('gone/deeper/b.md', 'b');
      await scanner.fullScan();
      Directory(absOf('gone')).deleteSync(recursive: true);
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'gone'}),
      );
      expect(report.deleted, 2);
      expect(activePaths().any((path) => path.startsWith('gone/')), isFalse);
    });

    test('a bulk folder delete through the watcher is held', () async {
      await seedBulk(30);
      Directory(absOf('bulk')).deleteSync(recursive: true);
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'bulk'}),
      );
      expect(report.pendingDeleteCount, 30);
      expect(index.activeCount(), 30);
    });

    test('hidden, temp, reserved and nested paths are ignored', () async {
      write('.hidden.md', 'h');
      write('x/.a.md.1.abcd.blink-tmp', 't');
      write(
        'nested/vault.json',
        FileVaultMetaStore.encode(
          FileVaultMeta.create(channel: BlinkChannel.blink),
        ),
      );
      write('nested/inner.md', 'n');
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(
          dirtyOsRelPaths: <String>{
            '.hidden.md',
            'x/.a.md.1.abcd.blink-tmp',
            'vault.json',
            '.blink/db/blink.db',
            'nested/inner.md',
            'nested',
          },
        ),
      );
      expect(report.added, 0);
      expect(report.skippedNestedVaults, <String>['nested']);
      expect(activePaths(), isEmpty);
    });

    test('requiresFullScan runs a full pass', () async {
      write('a.md', 'a');
      write('b/c.md', 'c');
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(requiresFullScan: true, reason: 'overflow'),
      );
      expect(report.added, 2);
    });

    test('a rename over an existing file keeps the target identity', () async {
      await seedBulk(30);
      write('doc.md', 'old body');
      write('doc.md.tmp', 'new body');
      await scanner.fullScan();
      final doc = idOf('doc.md');
      final tmp = idOf('doc.md.tmp');
      File(absOf('doc.md.tmp')).renameSync(absOf('doc.md'));
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(
          moves: <VaultPathMove>[
            const VaultPathMove(
              fromOsRelPath: 'doc.md.tmp',
              toOsRelPath: 'doc.md',
            ),
          ],
        ),
      );
      expect(report.modified, 1);
      expect(idOf('doc.md'), doc);
      expect(index.byId(tmp)!.isDeleted, isTrue);
    });

    test(
      'case-only rename on Windows keeps file_id without a duplicate row',
      () async {
        write('note.md', 'same body');
        await scanner.fullScan();
        final id = idOf('note.md');
        File(absOf('note.md')).renameSync(absOf('Note.md'));
        final report = await scanner.reconcileChanges(
          VaultChangeBatch(
            moves: <VaultPathMove>[
              const VaultPathMove(
                fromOsRelPath: 'note.md',
                toOsRelPath: 'Note.md',
              ),
            ],
          ),
        );
        expect(report.moved, 1);
        expect(report.added, 0);
        expect(report.deleted, 0);
        expect(activePaths(), <String>{'Note.md'});
        expect(idOf('Note.md'), id);

        // And when only dirty paths arrive (no MOVE event), pairing still keeps
        // the file_id without duplicating.
        File(absOf('Note.md')).renameSync(absOf('NOTE.md'));
        final split = await scanner.reconcileChanges(
          VaultChangeBatch(dirtyOsRelPaths: <String>{'Note.md', 'NOTE.md'}),
        );
        expect(split.moved, 1);
        expect(split.added, 0);
        expect(split.deleted, 0);
        expect(activePaths(), <String>{'NOTE.md'});
        expect(idOf('NOTE.md'), id);

        // Directory case-only rename with only the old directory name dirty.
        write('folder/child.md', 'inside folder');
        await scanner.fullScan();
        final childId = idOf('folder/child.md');
        Directory(absOf('folder')).renameSync(absOf('Folder'));
        final dirSplit = await scanner.reconcileChanges(
          VaultChangeBatch(dirtyOsRelPaths: <String>{'folder'}),
        );
        expect(dirSplit.moved, 1);
        expect(dirSplit.added, 0);
        expect(dirSplit.deleted, 0);
        expect(idOf('Folder/child.md'), childId);
        expect(index.activeByOsRelPath('folder/child.md'), isNull);
      },
      skip: Platform.isWindows ? false : 'case-only NTFS rename: Windows',
    );

    test('dirty path through a symlink or junction is never indexed', () async {
      final outside = Directory(p.join(tempRoot.path, 'outside_inc'));
      File(p.join(outside.path, 'leak.md'))
        ..createSync(recursive: true)
        ..writeAsStringSync('outside');
      var linked = false;
      try {
        Link(absOf('linked_inc')).createSync(outside.path);
        linked = true;
      } on FileSystemException {
        linked = false;
      }
      if (!linked) {
        return;
      }
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(
          dirtyOsRelPaths: <String>{'linked_inc', 'linked_inc/leak.md'},
        ),
      );
      expect(report.added, 0);
      expect(activePaths(), isEmpty);
    });
  });

  group('echo suppression', () {
    /// What the writer does: begin → atomic write → index → commit.
    Future<void> selfWrite(
      String rel,
      String content, {
      bool index_ = true,
    }) async {
      final bytes = utf8.encode(content);
      final sha = sha256OfBytes(bytes);
      final ticket = echo.beginSelfWrite(
        rel,
        sha,
        expectedByteSize: bytes.length,
      );
      final file = File(absOf(rel));
      file.parent.createSync(recursive: true);
      final tmp = File(
        p.join(file.parent.path, '.${p.basename(rel)}.1.abcd.blink-tmp'),
      );
      tmp.writeAsBytesSync(bytes, flush: true);
      tmp.renameSync(file.path);
      if (index_) {
        final stat = file.statSync();
        final existing = index.activeByOsRelPath(rel);
        if (existing == null) {
          index.insert(
            NewVaultFile(
              osRelPath: rel,
              byteSize: stat.size,
              mtimeMs: stat.modified.millisecondsSinceEpoch,
              contentSha256: sha,
            ),
          );
        } else {
          index.updateContent(
            existing.fileId,
            byteSize: stat.size,
            mtimeMs: stat.modified.millisecondsSinceEpoch,
            contentSha256: sha,
          );
        }
      }
      echo.commitSelfWrite(ticket);
    }

    test('own writes are never reported as external', () async {
      final dirty = <String>{};
      for (var i = 0; i < 20; i++) {
        await selfWrite('n/$i.md', 'note $i');
        await selfWrite('n/$i.md', 'note $i, edited');
        dirty.add('n/$i.md');
      }
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: dirty),
      );
      expect(report.modified, 0);
      expect(report.added, 0);
      expect(history.calls, isEmpty);
    });

    test('an own write not yet indexed is still an echo', () async {
      await selfWrite('fresh_echo.md', 'brand new', index_: false);
      final freshReport = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'fresh_echo.md'}),
      );
      expect(freshReport.added, 0);
      expect(freshReport.modified, 0);
      expect(history.calls, isEmpty);

      await selfWrite('a.md', 'v1');
      await selfWrite('a.md', 'version two', index_: false);
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'a.md'}),
      );
      expect(report.modified, 0);
      expect(history.calls, isEmpty);
      expect(
        index.activeByOsRelPath('a.md')!.contentSha256,
        sha256OfBytes(utf8.encode('version two')),
      );
    });

    test('an external rewrite inside the TTL is caught', () async {
      await selfWrite('a.md', 'v1 from blink');
      write('a.md', 'v2 from another editor');
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'a.md'}),
      );
      expect(report.modified, 1);
      expect(
        utf8.decode(history.calls.single.bytes!),
        'v2 from another editor',
      );
      expect(history.calls.single.origin, RevisionOrigin.external);
    });

    test('an own delete is applied without counting as external', () async {
      await seedBulk(3);
      final id = idOf('bulk/f0.md');
      echo.expectAbsent('bulk/f0.md');
      File(absOf('bulk/f0.md')).deleteSync();
      final report = await scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'bulk/f0.md'}),
      );
      expect(report.deleted, 0);
      expect(report.pendingDeleteCount, 0);
      expect(index.byId(id)!.isDeleted, isTrue);
    });
  });

  test('concurrent passes are serialized', () async {
    for (var i = 0; i < 40; i++) {
      write('c/$i.md', 'concurrent $i');
    }
    final reports = await Future.wait(<Future<ScanReport>>[
      scanner.fullScan(),
      scanner.fullScan(),
      scanner.reconcileChanges(
        VaultChangeBatch(dirtyOsRelPaths: <String>{'c'}),
      ),
    ]);
    expect(reports.map((r) => r.added).toList(), <int>[40, 0, 0]);
    expect(index.activeCount(), 40);
  });
}
