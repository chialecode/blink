import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sq;
import 'package:test/test.dart';

/// Opener, schema, layout, hashing and `vault_files` index tests. Path-rule
/// dependent defaults are replaced with simple fakes so these tests do not
/// depend on `path_rules.dart` being implemented.
void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_fv_open_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  FileVaultConfig configFor(
    Directory dir, {
    BlinkChannel channel = BlinkChannel.blinkDev,
  }) => FileVaultConfig(
    vaultDir: dir,
    expectedChannel: channel,
    deviceName: 'Test Device',
  );

  List<String> snapshot(Directory dir) {
    final entries =
        dir
            .listSync(recursive: true, followLinks: false)
            .map(
              (e) => p.relative(e.path, from: dir.path).replaceAll(r'\', '/'),
            )
            .toList()
          ..sort();
    return entries;
  }

  group('FileVault.create / open / close', () {
    test(
      'creates layout, schema, and vault.json; reopens with same identity',
      () async {
        final dir = Directory(p.join(tempRoot.path, 'vault'));
        await dir.create();
        await File(p.join(dir.path, 'existing note.md')).writeAsString('# hi');

        final vault = await FileVault.create(configFor(dir));
        expect(vault.meta.formatVersion, fileVaultFormatVersion);
        expect(vault.meta.channel, BlinkChannel.blinkDev);
        expect(isValidUuidV7(vault.deviceId), isTrue);
        for (final sub in vault.layout.requiredDirectories) {
          expect(await sub.exists(), isTrue, reason: sub.path);
        }
        expect(await vault.layout.mainDbFile.exists(), isTrue);
        expect(await vault.layout.ftsDbFile.exists(), isTrue);

        final tables = vault.mainDatabase
            .select("SELECT name FROM sqlite_master WHERE type = 'table'")
            .map((r) => r['name'] as String)
            .toSet();
        expect(tables, containsAll(fileVaultMainTables));
        final ftsTables = vault.ftsDatabase
            .select("SELECT name FROM sqlite_master WHERE type IN ('table')")
            .map((r) => r['name'] as String)
            .toSet();
        expect(
          ftsTables,
          containsAll(<String>['fts_doc_map', 'fts_normal', 'fts_private']),
        );
        final metaRows = <String, String>{
          for (final r in vault.mainDatabase.select(
            'SELECT key, value FROM vault_meta',
          ))
            r['key'] as String: r['value'] as String,
        };
        expect(metaRows['vault_id'], vault.meta.vaultId);
        expect(metaRows['channel'], 'blink-dev');
        expect(metaRows['schema_version'], '$fileVaultSchemaVersion');
        expect(metaRows['device_id'], vault.deviceId);

        final vaultId = vault.meta.vaultId;
        final deviceId = vault.deviceId;
        await vault.close();
        expect(vault.isOpen, isFalse);
        await vault.close(); // idempotent

        final reopened = await FileVault.open(configFor(dir));
        expect(reopened.meta.vaultId, vaultId);
        expect(reopened.deviceId, deviceId);
        await reopened.close();
        expect(
          await File(p.join(dir.path, 'existing note.md')).readAsString(),
          '# hi',
        );
        // Clean close leaves no WAL side files (checkpoint TRUNCATE).
        final wal = File('${reopened.layout.mainDbFile.path}-wal');
        expect(!await wal.exists() || await wal.length() == 0, isTrue);
      },
    );

    test(
      'create refuses folders that already hold a vault or .blink/',
      () async {
        final dir = Directory(p.join(tempRoot.path, 'v'));
        final vault = await FileVault.create(configFor(dir));
        await vault.close();
        await expectLater(
          () => FileVault.create(configFor(dir)),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.invalidArgument,
            ),
          ),
        );

        final half = Directory(p.join(tempRoot.path, 'half'));
        await Directory(p.join(half.path, '.blink')).create(recursive: true);
        await expectLater(
          () => FileVault.create(configFor(half)),
          throwsA(isA<BlinkException>()),
        );
        expect(await File(p.join(half.path, 'vault.json')).exists(), isFalse);
      },
    );

    test('refuses a folder nested inside another vault (INV-06)', () async {
      final outer = Directory(p.join(tempRoot.path, 'outer'));
      final vault = await FileVault.create(configFor(outer));
      await vault.close();
      final inner = Directory(p.join(outer.path, 'sub', 'inner'));
      await expectLater(
        () => FileVault.create(configFor(inner)),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.diagnostics.single.code,
            'diagnostic',
            FileVaultDiagnosticCodes.nestedVault,
          ),
        ),
      );
      expect(await inner.exists(), isFalse);
    });

    test(
      'rejects an unsupported legacy format 1 vault without writing anything',
      () async {
        final dir = Directory(p.join(tempRoot.path, 'f1'));
        await dir.create(recursive: true);
        final rawLegacyJson = jsonEncode(<String, Object?>{
          'format_version': 1,
          'schema_version': 2,
          'vault_id': generateUuidV7(),
          'channel': BlinkChannel.blinkDev.wireValue,
          'created_at_utc': DateTime.utc(2026, 11, 20).toIso8601String(),
        });
        await File(p.join(dir.path, 'vault.json')).writeAsString(rawLegacyJson);
        final sentinel = File(p.join(dir.path, 'db', 'sentinel.txt'));
        await sentinel.parent.create(recursive: true);
        await sentinel.writeAsString('legacy-bytes-untouched');

        final before = snapshot(dir);

        for (var i = 0; i < 2; i++) {
          await expectLater(
            () => FileVault.open(configFor(dir)),
            throwsA(
              isA<BlinkException>()
                  .having(
                    (e) => e.code,
                    'code',
                    BlinkErrorCode.protocolMismatch,
                  )
                  .having(
                    (e) => e.diagnostics.single.code,
                    'diagnostic',
                    FileVaultDiagnosticCodes.unsupportedVaultFormat,
                  ),
            ),
          );
        }
        expect(snapshot(dir), before);
        expect(await Directory(p.join(dir.path, '.blink')).exists(), isFalse);
        expect(
          await File(p.join(dir.path, 'vault.json')).readAsString(),
          rawLegacyJson,
        );
        expect(await sentinel.readAsString(), 'legacy-bytes-untouched');
      },
    );

    test('open never creates a vault: missing root or vault.json', () async {
      final missing = Directory(p.join(tempRoot.path, 'missing'));
      await expectLater(
        () => FileVault.open(configFor(missing)),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.diagnostics.single.code,
            'diagnostic',
            FileVaultDiagnosticCodes.vaultUnavailable,
          ),
        ),
      );
      expect(await missing.exists(), isFalse);

      final empty = Directory(p.join(tempRoot.path, 'empty'));
      await empty.create();
      await expectLater(
        () => FileVault.open(configFor(empty)),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.diagnostics.single.code,
            'diagnostic',
            FileVaultDiagnosticCodes.vaultJsonMissing,
          ),
        ),
      );
      expect(empty.listSync(), isEmpty);
    });

    test('enforces the channel lock and the db identity', () async {
      final dir = Directory(p.join(tempRoot.path, 'chan'));
      final vault = await FileVault.create(configFor(dir));
      await vault.close();
      await expectLater(
        () => FileVault.open(configFor(dir, channel: BlinkChannel.blink)),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.channelMismatch,
          ),
        ),
      );

      // Swap in a vault.json with another vault_id: db identity mismatch.
      final other = FileVaultMeta.create(channel: BlinkChannel.blinkDev);
      await FileVaultMetaStore.write(
        File(p.join(dir.path, 'vault.json')),
        other,
      );
      await expectLater(
        () => FileVault.open(configFor(dir)),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.diagnostics.single.code,
            'diagnostic',
            FileVaultDiagnosticCodes.dbIdentityMismatch,
          ),
        ),
      );
    });

    test('rejects a blink.db with a newer schema_version', () async {
      final dir = Directory(p.join(tempRoot.path, 'newer'));
      final vault = await FileVault.create(configFor(dir));
      final dbPath = vault.layout.mainDbFile.path;
      await vault.close();
      final raw = sq.sqlite3.open(dbPath);
      raw.execute(
        "UPDATE vault_meta SET value = '99' WHERE key = 'schema_version'",
      );
      raw.close();
      await expectLater(
        () => FileVault.open(configFor(dir)),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.protocolMismatch,
          ),
        ),
      );
    });

    test(
      'rebuilds a lost .blink/db and keeps the persisted device id otherwise',
      () async {
        final dir = Directory(p.join(tempRoot.path, 'lost'));
        final vault = await FileVault.create(
          FileVaultConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            deviceId: generateUuidV7(),
          ),
        );
        final layout = vault.layout;
        await vault.close();
        await layout.dbDir.delete(recursive: true);
        final reopened = await FileVault.open(configFor(dir));
        expect(await layout.mainDbFile.exists(), isTrue);
        expect(await layout.backupsDir.exists(), isTrue);
        await reopened.close();
      },
    );

    test('write transactions are re-entrant and roll back on error', () async {
      final vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'tx'))),
      );
      addTearDown(vault.close);
      final tx = vault.writeTransaction;
      tx<void>((db) {
        db.execute("INSERT INTO vault_meta (key, value) VALUES ('a', '1')");
        tx<void>((inner) {
          inner.execute(
            "INSERT INTO vault_meta (key, value) VALUES ('b', '2')",
          );
        });
      });
      expect(
        () => tx<void>((db) {
          db.execute("INSERT INTO vault_meta (key, value) VALUES ('c', '3')");
          throw StateError('boom');
        }),
        throwsStateError,
      );
      final keys = vault.mainDatabase
          .select('SELECT key FROM vault_meta')
          .map((r) => r['key'] as String)
          .toSet();
      expect(keys, containsAll(<String>['a', 'b']));
      expect(keys, isNot(contains('c')));
    });
  });

  group('schema constraints', () {
    late FileVault vault;

    setUp(() async {
      vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'schema'))),
      );
    });

    tearDown(() => vault.close());

    void insertFile(String id, String osRel, {String? deletedAt}) {
      vault.mainDatabase.execute(
        'INSERT INTO vault_files (file_id, rel_path, canonical_key, '
        'local_rel_path, local_canonical_key, os_rel_path, kind, ext, '
        "byte_size, mtime, created_at, first_seen_at, deleted_at) VALUES "
        "(?, ?, ?, ?, ?, ?, 'markdown', 'md', 1, 0, 'c', 'f', ?)",
        <Object?>[
          id,
          osRel,
          osRel.toLowerCase(),
          osRel,
          osRel.toLowerCase(),
          osRel,
          deletedAt,
        ],
      );
    }

    test('active os_rel_path is unique; tombstones may repeat it', () {
      insertFile(generateUuidV7(), 'a.md', deletedAt: '2026-01-01');
      insertFile(generateUuidV7(), 'a.md');
      expect(
        () => insertFile(generateUuidV7(), 'a.md'),
        throwsA(isA<sq.SqliteException>()),
      );
    });

    test('CHECK constraints guard enums and privacy coupling', () {
      final id = generateUuidV7();
      insertFile(id, 'b.md');
      final db = vault.mainDatabase;
      expect(
        () => db.execute(
          'INSERT INTO file_revisions (file_id, sha256, byte_size, seen_at, '
          "origin, device_id) VALUES (?, ?, 1, 'now', 'robot', 'd')",
          <Object?>[id, 'a' * 64],
        ),
        throwsA(isA<sq.SqliteException>()),
      );
      expect(
        () => db.execute(
          'INSERT INTO file_privacy (file_id, privacy_level, privacy_source, '
          "updated_at) VALUES (?, 'private', NULL, 'now')",
          <Object?>[id],
        ),
        throwsA(isA<sq.SqliteException>()),
      );
      db.execute(
        'INSERT INTO file_privacy (file_id, privacy_level, privacy_source, '
        "updated_at) VALUES (?, 'private', 'sticky', 'now')",
        <Object?>[id],
      );
      expect(
        () => db.execute(
          'INSERT INTO file_revisions (file_id, sha256, byte_size, seen_at, '
          "origin, device_id) VALUES (?, ?, 1, 'now', 'app', 'd')",
          <Object?>[generateUuidV7(), 'a' * 64],
        ),
        throwsA(isA<sq.SqliteException>()),
        reason: 'foreign key to vault_files',
      );
    });
  });

  group('VaultFileIndex', () {
    late FileVault vault;
    late VaultFileIndex index;

    setUp(() async {
      vault = await FileVault.create(
        configFor(Directory(p.join(tempRoot.path, 'index'))),
      );
      index = VaultFileIndex(
        db: () => vault.mainDatabase,
        runWriteTx: vault.writeTransaction,
        logicalPath: (osRel) => osRel,
        pathKey: (rel) => rel.toLowerCase(),
        clock: () => DateTime.utc(2026, 12, 4, 7, 30, 12),
      );
    });

    tearDown(() => vault.close());

    test('insert derives path columns, kind, ext, and offset created_at', () {
      final inputPath = Platform.isWindows ? r'笔记\Reading.MD' : '笔记/Reading.MD';
      final record = index.insert(
        NewVaultFile(osRelPath: inputPath, byteSize: 5, mtimeMs: 10),
      );
      expect(isValidUuidV7(record.fileId), isTrue);
      expect(record.osRelPath, '笔记/Reading.MD');
      expect(record.relPath, '笔记/Reading.MD');
      expect(record.localRelPath, record.relPath);
      expect(record.canonicalKey, '笔记/reading.md');
      expect(record.kind, VaultFileKind.markdown);
      expect(record.ext, 'md');
      expect(record.createdAt, matches(RegExp(r'[+-][0-9]{2}:[0-9]{2}$')));
      expect(index.activeByOsRelPath('笔记/Reading.MD')?.fileId, record.fileId);
      expect(
        index.activeByCanonicalKeyOf('笔记/READING.md').single.fileId,
        record.fileId,
      );
      expect(
        index.activeByCanonicalKeyOf(
          '笔记/READING.md',
          excludeFileId: record.fileId,
        ),
        isEmpty,
      );
    });

    test(
      'move and movePrefix keep file_id; delete and restore toggle tombstone',
      () {
        final a = index.insert(
          const NewVaultFile(osRelPath: 'dir/a.png', byteSize: 1, mtimeMs: 1),
        );
        final b = index.insert(
          const NewVaultFile(
            osRelPath: 'dir/sub/b.txt',
            byteSize: 2,
            mtimeMs: 1,
          ),
        );
        final c = index.insert(
          const NewVaultFile(osRelPath: 'dir2/c.md', byteSize: 3, mtimeMs: 1),
        );

        expect(index.movePrefix('dir', 'renamed'), 2);
        expect(index.byId(a.fileId)!.osRelPath, 'renamed/a.png');
        expect(index.byId(b.fileId)!.osRelPath, 'renamed/sub/b.txt');
        expect(index.byId(c.fileId)!.osRelPath, 'dir2/c.md');
        expect(index.activeUnder('renamed').length, 2);

        index.move(c.fileId, 'notes/c.markdown');
        final moved = index.byId(c.fileId)!;
        expect(moved.osRelPath, 'notes/c.markdown');
        expect(moved.kind, VaultFileKind.markdown);
        expect(moved.ext, 'markdown');

        index.updateContent(
          a.fileId,
          byteSize: 9,
          mtimeMs: 2,
          contentSha256: 'f' * 64,
        );
        expect(index.bySizeAndSha(9, 'f' * 64).single.fileId, a.fileId);

        index.markDeleted(a.fileId);
        expect(index.byId(a.fileId)!.isDeleted, isTrue);
        expect(index.activeByOsRelPath('renamed/a.png'), isNull);
        expect(index.activeCount(), 2);
        expect(index.deletedUnder('renamed').single.fileId, a.fileId);
        expect(
          index
              .deletedUnder(
                'renamed',
                deletedAtUtc: DateTime.utc(2026, 12, 4, 7, 30, 12),
              )
              .single
              .fileId,
          a.fileId,
        );
        expect(
          index.deletedUnder(
            'renamed',
            deletedAtUtc: DateTime.utc(2026, 12, 4, 7, 30, 13),
          ),
          isEmpty,
        );
        index.restore(a.fileId, 'renamed/a (2).png');
        final restored = index.byId(a.fileId)!;
        expect(restored.isDeleted, isFalse);
        expect(restored.osRelPath, 'renamed/a (2).png');
        expect(index.deletedUnder('renamed'), isEmpty);
      },
    );
  });

  group('layout, ignore rules, hashing, models', () {
    test('layout paths and trash naming', () {
      final layout = FileVaultLayout(Directory(p.join(tempRoot.path, 'L')));
      final sha = 'ab${'0' * 62}';
      expect(
        layout.historyFileFor(sha).path,
        p.join(tempRoot.path, 'L', '.blink', 'history', 'ab', sha),
      );
      expect(() => layout.historyFileFor('XYZ'), throwsArgumentError);
      final at = DateTime.utc(2026, 12, 4, 15, 30, 12, 34);
      expect(FileVaultLayout.trashStampFor(at), '20261204T153012034Z');
      expect(
        FileVaultLayout.trashRelPathFor(
          at,
          Platform.isWindows ? r'笔记\a.md' : '笔记/a.md',
        ),
        '20261204T153012034Z/笔记/a.md',
      );
      if (!Platform.isWindows) {
        expect(
          FileVaultLayout.trashRelPathFor(at, r'a\b.md'),
          r'20261204T153012034Z/a\b.md',
        );
      }
      expect(
        layout.relPathOf(p.join(layout.root.path, '笔记', 'a.md')),
        '笔记/a.md',
      );
      expect(layout.relPathOf(tempRoot.path), isNull);
      expect(() => layout.absolutePathOf('../escape'), throwsArgumentError);
    });

    test('ignore rules', () {
      expect(FileVaultLayout.shouldIndex('vault.json'), isFalse);
      expect(FileVaultLayout.shouldIndex('sub/vault.json'), isTrue);
      expect(FileVaultLayout.shouldIndex('.blink/db/blink.db'), isFalse);
      expect(FileVaultLayout.shouldIndex('a/.git/config'), isFalse);
      expect(
        FileVaultLayout.shouldIndex('a/.git/config', includeHidden: true),
        isTrue,
      );
      expect(FileVaultLayout.shouldIndex('私密/.blink-private'), isTrue);
      expect(
        FileVaultLayout.shouldIndex('a/.note.md.123.abcd.blink-tmp'),
        isFalse,
      );
      expect(
        FileVaultLayout.shouldIndex('a/.x.blink-tmp', includeHidden: true),
        isFalse,
      );
      expect(
        FileVaultLayout.shouldIndex('小记/2026/12/2026-12-04 153012.md'),
        isTrue,
      );
    });

    test('streaming sha256 matches in-memory digest', () async {
      final file = File(p.join(tempRoot.path, 'big.bin'));
      final bytes = Uint8List(fileHashBufferSize * 2 + 17);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i % 251;
      }
      await file.writeAsBytes(bytes);
      expect(sha256OfFileSync(file), sha256OfBytes(bytes));
      final empty = File(p.join(tempRoot.path, 'empty.bin'))
        ..writeAsBytesSync(<int>[]);
      expect(sha256OfFileSync(empty), sha256OfBytes(<int>[]));
      expect(sha256OfBytes(utf8.encode('abc')), startsWith('ba7816bf'));
    });

    test('kinds, extensions, and offset timestamps', () {
      expect(vaultFileExtension('a/b/.gitignore'), '');
      expect(vaultFileExtension('a/b/archive.tar.gz'), 'gz');
      expect(vaultFileExtension('noext'), '');
      expect(VaultFileKind.fromExtension('MKV'), VaultFileKind.video);
      expect(VaultFileKind.fromExtension('epub'), VaultFileKind.ebook);
      expect(VaultFileKind.fromExtension('docx'), VaultFileKind.other);
      expect(VaultFileKind.text.isTextual, isTrue);
      expect(VaultFileKind.image.isTextual, isFalse);
      final stamp = formatOffsetTimestamp(
        DateTime.utc(2026, 12, 4, 7, 30, 12, 5),
      );
      final parsed = DateTime.parse(stamp);
      expect(
        parsed.isAtSameMomentAs(DateTime.utc(2026, 12, 4, 7, 30, 12, 5)),
        isTrue,
      );
      expect(
        stamp,
        matches(
          RegExp(
            r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}'
            r'\.[0-9]{3}[+-][0-9]{2}:[0-9]{2}$',
          ),
        ),
      );
    });
  });
}
