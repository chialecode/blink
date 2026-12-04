import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `DefaultHistoryStore` tests on an isolated format 2 vault in the system
/// temp folder. Path rules are replaced by simple fakes.
void main() {
  late Directory tempRoot;
  late FileVault vault;
  late VaultFileIndex index;
  late DefaultHistoryStore history;
  var now = DateTime.utc(2026, 12, 4, 7, 30, 12);

  Uint8List bytesOf(String text) => Uint8List.fromList(utf8.encode(text));

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_fv_history_test_');
    vault = await FileVault.create(
      FileVaultConfig(
        vaultDir: Directory(p.join(tempRoot.path, 'vault')),
        expectedChannel: BlinkChannel.blinkDev,
        deviceId: 'device-test',
        deviceName: 'Test Device',
      ),
    );
    now = DateTime.utc(2026, 12, 4, 7, 30, 12);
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
  });

  tearDown(() async {
    await vault.close();
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  String newFile(String rel) => index
      .insert(NewVaultFile(osRelPath: rel, byteSize: 0, mtimeMs: 0))
      .fileId;

  test('stores text content once per hash and appends revisions', () async {
    final a = newFile('a.md');
    final b = newFile('b.md');
    final bytes = bytesOf('# 同一内容\n');
    final sha = sha256OfBytes(bytes);

    final revA = await history.recordTextVersion(
      fileId: a,
      bytes: bytes,
      origin: RevisionOrigin.app,
    );
    final revB = await history.recordTextVersion(
      fileId: b,
      bytes: bytes,
      origin: RevisionOrigin.external,
      sha256: sha,
    );

    expect(revA.sha256, sha);
    expect(revA.hasContent, isTrue);
    expect(revA.byteSize, bytes.length);
    expect(revA.deviceId, 'device-test');
    expect(revA.origin, RevisionOrigin.app);
    expect(revA.seenAtUtc, now);
    expect(revB.origin, RevisionOrigin.external);
    expect(revB.revisionId, isNot(revA.revisionId));

    final blob = vault.layout.historyFileFor(sha);
    expect(blob.path, contains(p.join('history', sha.substring(0, 2), sha)));
    expect(await blob.readAsBytes(), bytes);
    final blobs = vault.layout.historyDir
        .listSync(recursive: true)
        .whereType<File>()
        .toList();
    expect(blobs, hasLength(1));
    expect(
      blobs.where((f) => p.basename(f.path).endsWith('.blink-tmp')),
      isEmpty,
    );
    expect(history.hasContent(sha), isTrue);
  });

  test('recording the latest hash again is a no-op', () async {
    final id = newFile('a.md');
    final first = await history.recordTextVersion(
      fileId: id,
      bytes: bytesOf('v1'),
      origin: RevisionOrigin.app,
    );
    final again = await history.recordTextVersion(
      fileId: id,
      bytes: bytesOf('v1'),
      origin: RevisionOrigin.external,
    );
    expect(again.revisionId, first.revisionId);
    expect(history.listRevisions(id), hasLength(1));

    await history.recordTextVersion(
      fileId: id,
      bytes: bytesOf('v2'),
      origin: RevisionOrigin.app,
    );
    // Going back to v1 is a new version (history is append-only).
    await history.recordTextVersion(
      fileId: id,
      bytes: bytesOf('v1'),
      origin: RevisionOrigin.app,
    );
    final revisions = history.listRevisions(id);
    expect(revisions.map((r) => r.sha256).toList(), <String>[
      sha256OfBytes(bytesOf('v1')),
      sha256OfBytes(bytesOf('v2')),
      sha256OfBytes(bytesOf('v1')),
    ]);
    expect(history.latestRevision(id)!.revisionId, revisions.first.revisionId);
  });

  test('rejects a supplied hash that does not match the bytes', () async {
    final id = newFile('a.md');
    await expectLater(
      history.recordTextVersion(
        fileId: id,
        bytes: bytesOf('v1'),
        origin: RevisionOrigin.app,
        sha256: sha256OfBytes(bytesOf('other')),
      ),
      throwsA(
        isA<BlinkException>().having(
          (e) => e.code,
          'code',
          BlinkErrorCode.invalidArgument,
        ),
      ),
    );
    expect(history.listRevisions(id), isEmpty);
  });

  test('binary versions record hash and size only', () async {
    final id = newFile('photo.png');
    final sha = sha256OfBytes(<int>[1, 2, 3]);
    final rev = history.recordBinaryVersion(
      fileId: id,
      sha256: sha,
      byteSize: 3,
      origin: RevisionOrigin.sync,
    );
    expect(rev.hasContent, isFalse);
    expect(rev.origin, RevisionOrigin.sync);
    expect(history.hasContent(sha), isFalse);
    expect(await history.readContent(sha), isNull);
    expect(
      history
          .recordBinaryVersion(
            fileId: id,
            sha256: sha,
            byteSize: 3,
            origin: RevisionOrigin.sync,
          )
          .revisionId,
      rev.revisionId,
    );
    expect(
      () => history.recordBinaryVersion(
        fileId: id,
        sha256: 'ABC',
        byteSize: 3,
        origin: RevisionOrigin.app,
      ),
      throwsA(isA<BlinkException>()),
    );
  });

  test('readContent verifies the hash and repairs corrupt blobs', () async {
    final id = newFile('a.md');
    final bytes = bytesOf('原始版本');
    final sha = sha256OfBytes(bytes);
    await history.recordTextVersion(
      fileId: id,
      bytes: bytes,
      origin: RevisionOrigin.app,
    );
    expect(await history.readContent(sha), bytes);
    expect(await history.readContent('not-a-sha'), isNull);
    expect(history.hasContent('not-a-sha'), isFalse);
    expect(await history.readContent(sha256OfBytes(bytesOf('x'))), isNull);

    await vault.layout.historyFileFor(sha).writeAsString('tampered');
    expect(await history.readContent(sha), isNull);

    // Recording the same content for another file restores the blob.
    final other = newFile('b.md');
    await history.recordTextVersion(
      fileId: other,
      bytes: bytes,
      origin: RevisionOrigin.app,
    );
    expect(await history.readContent(sha), bytes);
  });
}
