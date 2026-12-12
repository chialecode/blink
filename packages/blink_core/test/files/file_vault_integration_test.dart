import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sq;
import 'package:test/test.dart';

/// End-to-end integration tests for the format 2 file-native vault (`#69`).
///
/// Uses the real `FileVault.create` / `FileVault.open` wiring with no fake
/// path-rule, echo, writer, history, trash, scanner, or watcher stand-ins.
/// All disk activity stays inside an isolated `Directory.systemTemp` directory.
void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_fv_e2e_');
  });

  tearDown(() async {
    await _deleteTempTree(tempRoot);
  });

  FileVaultConfig configFor(
    Directory dir, {
    BlinkChannel channel = BlinkChannel.blinkDev,
    String deviceName = 'Desktop:Main',
    VaultWatcherConfig watcherConfig = const VaultWatcherConfig(
      debounce: Duration(milliseconds: 60),
      maxBatchWait: Duration(milliseconds: 250),
    ),
  }) => FileVaultConfig(
    vaultDir: dir,
    expectedChannel: channel,
    deviceName: deviceName,
    watcherConfig: watcherConfig,
  );

  String shaOf(String text) => sha256OfBytes(utf8.encode(text));

  group('FileVault end-to-end lifecycle', () {
    test('write -> history restore -> draft crash conflict copy -> trash & deduped restore -> reopen', () async {
      final dir = Directory(p.join(tempRoot.path, 'vault'));
      final vault = await FileVault.create(configFor(dir));

      // 1. Atomic write v1 and v2, then restore v1 from history as a new version.
      final v1 = await vault.writer.writeString(
        '笔记/读书方法.md',
        '# 读书方法\n第一版内容\n',
      );
      expect(v1.fileId, isNotNull);
      final fileId = v1.fileId!;

      final v2 = await vault.writer.writeString(
        '笔记/读书方法.md',
        '# 读书方法\n第二版更新\n',
        expectedBaseSha256: v1.sha256,
      );
      expect(v2.fileId, fileId);

      final v1Bytes = await vault.history.readContent(v1.sha256);
      expect(v1Bytes, isNotNull);
      expect(utf8.decode(v1Bytes!), '# 读书方法\n第一版内容\n');

      // Restoring writes a new version and keeps every prior revision intact.
      final restored = await vault.writer.writeBytes(
        '笔记/读书方法.md',
        v1Bytes,
        expectedBaseSha256: v2.sha256,
      );
      expect(restored.fileId, fileId);
      expect(restored.sha256, v1.sha256);
      final revsAfterRestore = vault.history.listRevisions(fileId);
      expect(revsAfterRestore, hasLength(3));
      expect(revsAfterRestore.map((r) => r.sha256).toList(), <String>[
        v1.sha256,
        v2.sha256,
        v1.sha256,
      ]);

      // 2. Draft saved before simulated crash; external edit happens while closed.
      vault.writer.saveDraft(
        FileDraft(
          draftKey: 'note:$fileId',
          fileId: fileId,
          osRelPath: '笔记/读书方法.md',
          body: '# 读书方法\n崩溃前的本地草稿\n',
          baseSha256: restored.sha256,
          updatedAtUtc: DateTime.now().toUtc(),
        ),
      );
      await vault.checkpointAndClose();

      // Simulate external editor modifying the file while BLINK is closed.
      const externalBody = '# 读书方法\n外部编辑器改写版本\n';
      await File(p.join(dir.path, '笔记', '读书方法.md')).writeAsString(externalBody);

      // Reopen and recover pending drafts -> conflict copy, original untouched.
      final reopened = await FileVault.open(configFor(dir));
      addTearDown(reopened.checkpointAndClose);

      final recovered = await reopened.writer.recoverPendingDrafts();
      expect(recovered, hasLength(1));
      final flush = recovered.single;
      expect(flush.outcome, DraftFlushOutcome.conflictCopy);
      expect(flush.writtenOsRelPath, contains('笔记/读书方法 (冲突副本 DesktopMain '));
      expect(flush.writtenOsRelPath, endsWith(').md'));
      expect(
        await reopened.layout.fileOf('笔记/读书方法.md').readAsString(),
        externalBody,
      );
      expect(
        await reopened.layout.fileOf(flush.writtenOsRelPath).readAsString(),
        '# 读书方法\n崩溃前的本地草稿\n',
      );
      // External version was recorded into history before creating conflict copy.
      final latestRev = reopened.history.latestRevision(fileId)!;
      expect(latestRev.sha256, shaOf(externalBody));
      expect(latestRev.origin, RevisionOrigin.external);
      expect(reopened.writer.listDrafts(), isEmpty);

      // 3. Trash move + name collision + deduped restore keeps same file_id.
      final trashed = await reopened.trash.moveToTrash('笔记/读书方法.md');
      expect(trashed.fileId, fileId);
      expect(reopened.layout.fileOf('笔记/读书方法.md').existsSync(), isFalse);
      expect(reopened.index.byId(fileId)!.isDeleted, isTrue);

      // Another file takes the original path before restore.
      await reopened.writer.writeString('笔记/读书方法.md', '# 新同名笔记\n');
      final restoredPath = await reopened.trash.restore(trashed.trashId);
      expect(restoredPath, '笔记/读书方法 (2).md');
      final revived = reopened.index.byId(fileId)!;
      expect(revived.isDeleted, isFalse);
      expect(revived.osRelPath, '笔记/读书方法 (2).md');
      expect(
        await reopened.layout.fileOf('笔记/读书方法 (2).md').readAsString(),
        externalBody,
      );
      expect(
        await reopened.layout.fileOf('笔记/读书方法.md').readAsString(),
        '# 新同名笔记\n',
      );

      // Folder trash + restore with real VaultFileIndex.deletedUnder.
      final f1 = await reopened.writer.writeString('项目/a.md', 'A');
      final f2 = await reopened.writer.writeString('项目/sub/b.md', 'B');
      final folderTrash = await reopened.trash.moveToTrash('项目');
      expect(reopened.index.byId(f1.fileId!)!.isDeleted, isTrue);
      expect(reopened.index.byId(f2.fileId!)!.isDeleted, isTrue);
      final restoredDir = await reopened.trash.restore(folderTrash.trashId);
      expect(restoredDir, '项目');
      expect(reopened.index.byId(f1.fileId!)!.isDeleted, isFalse);
      expect(reopened.index.byId(f2.fileId!)!.isDeleted, isFalse);
      expect(await reopened.layout.fileOf('项目/sub/b.md').readAsString(), 'B');
    });

    test('real scanner and Directory.watch loopback: echo suppression, concurrent external edit, and move preserving file_id', () async {
      final dir = Directory(p.join(tempRoot.path, 'watch_vault'));
      final vault = await FileVault.create(configFor(dir));
      addTearDown(vault.checkpointAndClose);

      // Pre-create folders so Linux per-directory inotify watches them.
      await vault.layout.directoryOf('笔记').create(recursive: true);
      await vault.layout.directoryOf('归档').create(recursive: true);

      final reports = <ScanReport>[];
      final reportsSub = vault.reconcileReports.listen(reports.add);
      addTearDown(reportsSub.cancel);

      await vault.startWatching();
      expect(vault.isWatching, isTrue);

      Future<void> waitUntil(
        bool Function() condition, {
        Duration timeout = const Duration(seconds: 8),
      }) async {
        final deadline = DateTime.now().add(timeout);
        while (!condition()) {
          if (DateTime.now().isAfter(deadline)) {
            fail(
              'Timed out waiting for watcher reconcile; '
              'received ${reports.length} report(s)',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      }

      // 1. App write: echo is suppressed (no spurious external revision).
      final quiet = await vault.writer.writeString(
        '笔记/quiet.md',
        'written by blink',
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final quietRevs = vault.history.listRevisions(quiet.fileId!);
      expect(quietRevs, hasLength(1));
      expect(quietRevs.single.origin, RevisionOrigin.app);

      // 2. App write followed immediately by external overwrite within 5s TTL:
      //    echo suppressor must NOT swallow the concurrent external edit.
      final raced = await vault.writer.writeString('笔记/raced.md', 'blink-v1');
      final externalOverwrite = 'external-v2-concurrent-overwrite';
      await vault.layout.fileOf('笔记/raced.md').writeAsString(externalOverwrite);
      await waitUntil(
        () =>
            vault.index.byId(raced.fileId!)?.contentSha256 ==
            shaOf(externalOverwrite),
      );
      final racedLatest = vault.history.latestRevision(raced.fileId!)!;
      expect(racedLatest.origin, RevisionOrigin.external);
      expect(racedLatest.sha256, shaOf(externalOverwrite));

      // 3. External cross-folder move keeps the exact same file_id.
      final movable = await vault.writer.writeString(
        '笔记/movable.md',
        'unique-movable-content-for-id-tracking',
      );
      final srcFile = vault.layout.fileOf('笔记/movable.md');
      final dstFile = vault.layout.fileOf('归档/movable.md');
      await srcFile.rename(dstFile.path);
      await waitUntil(
        () => vault.index.activeByOsRelPath('归档/movable.md') != null,
      );
      expect(
        vault.index.activeByOsRelPath('归档/movable.md')!.fileId,
        movable.fileId,
      );
      expect(vault.index.activeByOsRelPath('笔记/movable.md'), isNull);

      await vault.stopWatching();
      expect(vault.isWatching, isFalse);
    });

    test('resetSearchIndex wipes only .blink/index/ while preserving vault_files, file_privacy, and file_revisions', () async {
      final dir = Directory(p.join(tempRoot.path, 'rebuild_vault'));
      final vault = await FileVault.create(configFor(dir));
      addTearDown(vault.checkpointAndClose);

      final written = await vault.writer.writeString(
        '私密/秘密.md',
        '敏感内容 #private\n',
      );
      final fileId = written.fileId!;

      // Persist sticky privacy state in blink.db.
      vault.writeTransaction<void>((db) {
        db.execute(
          'INSERT INTO file_privacy (file_id, privacy_level, privacy_source, updated_at) '
          "VALUES (?, 'private', 'sticky', ?)",
          <Object?>[fileId, DateTime.now().toUtc().toIso8601String()],
        );
      });

      // Populate fts.db and a stray marker inside .blink/index/.
      vault.ftsDatabase.execute(
        "INSERT INTO fts_private (doc_id, doc_kind, updated_at, content) VALUES (?, 'markdown', 'now', '敏感 内容')",
        <Object?>[fileId],
      );
      vault.ftsDatabase.execute(
        'INSERT INTO fts_doc_map (doc_id, is_private, fts_rowid) VALUES (?, 1, 1)',
        <Object?>[fileId],
      );
      final stray = File(p.join(vault.layout.indexDir.path, 'stale.tmp'));
      await stray.writeAsString('stale');

      await vault.resetSearchIndex();

      // .blink/index/ was wiped and recreated cleanly.
      expect(stray.existsSync(), isFalse);
      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_private')
            .first['c'],
        0,
      );
      expect(
        vault.ftsDatabase
            .select('SELECT COUNT(*) AS c FROM fts_doc_map')
            .first['c'],
        0,
      );

      // .blink/db/blink.db retained metadata is completely intact.
      expect(vault.index.byId(fileId)?.osRelPath, '私密/秘密.md');
      final privacyRow = vault.mainDatabase.select(
        'SELECT privacy_level, privacy_source FROM file_privacy WHERE file_id = ?',
        <Object?>[fileId],
      ).single;
      expect(privacyRow['privacy_level'], 'private');
      expect(privacyRow['privacy_source'], 'sticky');
      expect(vault.history.listRevisions(fileId), hasLength(1));
    });

    test('VACUUM INTO hot backup snapshots blink.db atomically and verifies cleanly', () async {
      final dir = Directory(p.join(tempRoot.path, 'backup_vault'));
      final vault = await FileVault.create(configFor(dir));
      addTearDown(vault.checkpointAndClose);

      final written = await vault.writer.writeString('笔记/备份验证.md', '重要内容');
      vault.writeTransaction<void>((db) {
        db.execute(
          'INSERT INTO file_privacy (file_id, privacy_level, privacy_source, updated_at) '
          "VALUES (?, 'private', 'tag', ?)",
          <Object?>[written.fileId!, DateTime.now().toUtc().toIso8601String()],
        );
      });

      final backup = await vault.createHotBackup();
      expect(backup.backupFile.existsSync(), isTrue);
      expect(
        p.isWithin(vault.layout.backupsDir.path, backup.backupFile.path),
        isTrue,
      );
      expect(backup.byteSize, greaterThan(0));
      expect(backup.sha256, sha256OfFileSync(backup.backupFile));
      final tempLeftovers = vault.layout.backupsDir.listSync().where(
        (e) => p.basename(e.path).endsWith('.blink-tmp'),
      );
      expect(tempLeftovers, isEmpty);

      // Verify the snapshot contains our rows and passes SQLite integrity_check.
      final snap = sq.sqlite3.open(
        toExtendedLengthPath(p.absolute(backup.backupFile.path)),
        mode: sq.OpenMode.readOnly,
      );
      try {
        expect(snap.select('PRAGMA integrity_check;').first.values.first, 'ok');
        final files = snap.select(
          'SELECT file_id, os_rel_path FROM vault_files WHERE file_id = ?',
          <Object?>[written.fileId!],
        );
        expect(files.single['os_rel_path'], '笔记/备份验证.md');
        final priv = snap.select(
          'SELECT privacy_level FROM file_privacy WHERE file_id = ?',
          <Object?>[written.fileId!],
        );
        expect(priv.single['privacy_level'], 'private');
      } finally {
        snap.close();
      }
    });

    test(
      'rejects unsupported legacy format 1 vault with zero disk diff',
      () async {
        final dir = Directory(p.join(tempRoot.path, 'legacy_f1'));
        await dir.create(recursive: true);
        await File(p.join(dir.path, 'vault.json')).writeAsString(
          jsonEncode(<String, Object?>{
            'format_version': 1,
            'schema_version': 2,
            'vault_id': generateUuidV7(),
            'channel': BlinkChannel.blinkDev.wireValue,
            'created_at_utc': DateTime.utc(2026, 11, 20).toIso8601String(),
          }),
        );
        final sentinel = File(p.join(dir.path, 'db', 'blink.db'));
        await sentinel.parent.create(recursive: true);
        await sentinel.writeAsString('format 1 sentinel bytes');

        final beforeTree = _snapshotFilesWithSha(dir);

        await expectLater(
          () => FileVault.open(configFor(dir)),
          throwsA(
            isA<BlinkException>()
                .having((e) => e.code, 'code', BlinkErrorCode.protocolMismatch)
                .having(
                  (e) => e.diagnostics.map((d) => d.code),
                  'diagnostics',
                  contains(FileVaultDiagnosticCodes.unsupportedVaultFormat),
                ),
          ),
        );

        expect(_snapshotFilesWithSha(dir), equals(beforeTree));
        expect(Directory(p.join(dir.path, '.blink')).existsSync(), isFalse);
      },
    );

    test('isolates nested vaults (legacy format 1 & format 2) and never follows symlinks/junctions', () async {
      final dir = Directory(p.join(tempRoot.path, 'isolated_vault'));
      final vault = await FileVault.create(configFor(dir));
      addTearDown(vault.checkpointAndClose);

      await vault.writer.writeString('笔记/正常.md', 'normal');

      // Nested legacy format 1 vault marker.
      final nestedF1 = Directory(p.join(dir.path, '备份', '旧库'));
      await nestedF1.create(recursive: true);
      await File(p.join(nestedF1.path, 'vault.json')).writeAsString(
        jsonEncode(<String, Object?>{
          'format_version': 1,
          'schema_version': 2,
          'vault_id': generateUuidV7(),
          'channel': BlinkChannel.blink.wireValue,
          'created_at_utc': DateTime.utc(2026, 11, 20).toIso8601String(),
        }),
      );
      await File(p.join(nestedF1.path, 'inside_f1.md')).writeAsString('f1');

      // Nested format 2 vault (created outside then moved in, because create blocks nesting).
      final stageF2 = Directory(p.join(tempRoot.path, 'stage_f2'));
      final f2 = await FileVault.create(
        configFor(stageF2, channel: BlinkChannel.blink),
      );
      await f2.writer.writeString('inside_f2.md', 'f2');
      await f2.checkpointAndClose();
      await stageF2.rename(p.join(dir.path, '备份', '另一个库'));

      // External folder linked into the vault.
      final outside = Directory(p.join(tempRoot.path, 'outside_secret'));
      await outside.create();
      final outsideFile = File(p.join(outside.path, 'secret.md'));
      await outsideFile.writeAsString('do not touch');
      final linkPath = p.join(dir.path, 'ext_link');
      var linkCreated = false;
      try {
        await Link(linkPath).create(outside.path);
        linkCreated = true;
      } on FileSystemException {
        // Symlink creation may require privilege on restricted hosts.
      }

      final report = await vault.scanner.fullScan();
      expect(
        report.skippedNestedVaults,
        containsAll(<String>['备份/旧库', '备份/另一个库']),
      );
      final activePaths = vault.index
          .activeUnder('')
          .map((r) => r.osRelPath)
          .toList();
      expect(activePaths, equals(<String>['笔记/正常.md']));

      if (linkCreated) {
        await expectLater(
          () => vault.writer.writeString('ext_link/secret.md', 'overwrite'),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.invalidArgument,
            ),
          ),
        );
        await expectLater(
          () => vault.trash.moveToTrash('ext_link/secret.md'),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.invalidArgument,
            ),
          ),
        );
        expect(await outsideFile.readAsString(), 'do not touch');
      }
    });

    test(
      'shared VaultPathLock serializes concurrent writer and trash operations',
      () async {
        final dir = Directory(p.join(tempRoot.path, 'lock_vault'));
        final vault = await FileVault.create(configFor(dir));
        addTearDown(vault.checkpointAndClose);

        // Verify prefix-aware FIFO ordering on the vault's shared pathLock:
        // holding lock on `folder/a.md` blocks both `folder/a.md` and `folder`,
        // while an unrelated path `other/b.md` proceeds immediately.
        final events = <String>[];
        final releaseFirst = Completer<void>();
        final firstEntered = Completer<void>();

        final holdChild = vault.pathLock.run('folder/a.md', () async {
          events.add('child:start');
          firstEntered.complete();
          await releaseFirst.future;
          events.add('child:end');
        });
        await firstEntered.future;

        final unrelatedDone = vault.pathLock.run('other/b.md', () async {
          events.add('other:ran');
        });
        await unrelatedDone;

        // Start a real trash move on `folder` and a real write on `folder/a.md`
        // while `holdChild` holds the shared lock.
        await vault.layout.fileOf('folder/a.md').parent.create(recursive: true);
        await vault.layout.fileOf('folder/a.md').writeAsString('initial');
        await vault.scanner.fullScan();

        final writeFut = vault.writer
            .writeString('folder/a.md', 'updated')
            .then((res) {
              events.add('write:done');
              return res;
            });
        final trashFut = vault.trash.moveToTrash('folder').then((item) {
          events.add('trash:done');
          return item;
        });

        await Future<void>.delayed(const Duration(milliseconds: 25));
        expect(events, equals(<String>['child:start', 'other:ran']));

        releaseFirst.complete();
        await holdChild;
        final writeRes = await writeFut;
        final trashItem = await trashFut;

        // Strict FIFO: child lock released -> writer finishes -> trash moves whole folder.
        expect(
          events,
          equals(<String>[
            'child:start',
            'other:ran',
            'child:end',
            'write:done',
            'trash:done',
          ]),
        );
        expect(writeRes.sha256, shaOf('updated'));
        expect(vault.layout.fileOf('folder/a.md').existsSync(), isFalse);
        expect(trashItem.isDirectory, isTrue);

        // Restoring the folder recovers the written content intact.
        await vault.trash.restore(trashItem.trashId);
        expect(
          await vault.layout.fileOf('folder/a.md').readAsString(),
          'updated',
        );
      },
    );

    test(
      'Windows deep vault root (>252 chars SQLite path) opens, writes, backs up, and closes cleanly',
      () async {
        final deepParent = Directory(
          p.joinAll(<String>[
            tempRoot.path,
            'd' * 40,
            'd' * 40,
            'd' * 40,
            'd' * 40,
            'd' * 40,
            'deep_vault',
          ]),
        );
        final dbLen = p
            .join(deepParent.path, '.blink', 'db', 'blink.db')
            .length;
        expect(dbLen, greaterThan(252));

        final vault = await FileVault.create(configFor(deepParent));
        final written = await vault.writer.writeString('note.md', 'deep ok');
        expect(written.fileId, isNotNull);
        final backup = await vault.createHotBackup();
        expect(backup.backupFile.existsSync(), isTrue);
        await vault.checkpointAndClose();

        final reopened = await FileVault.open(configFor(deepParent));
        expect(
          reopened.index.activeByOsRelPath('note.md')?.fileId,
          written.fileId,
        );
        await reopened.checkpointAndClose();
      },
      skip: !Platform.isWindows
          ? 'Windows extended-length SQLite cliff test'
          : false,
    );
  });
}

Map<String, String> _snapshotFilesWithSha(Directory root) {
  final result = <String, String>{};
  for (final entity in root.listSync(recursive: true, followLinks: false)) {
    final rel = p.relative(entity.path, from: root.path).replaceAll(r'\', '/');
    if (entity is File) {
      result[rel] = sha256OfFileSync(entity);
    } else if (entity is Directory) {
      result['$rel/'] = '<dir>';
    }
  }
  return result;
}

Future<void> _deleteTempTree(Directory dir) async {
  final target = Directory(
    Platform.isWindows ? toExtendedLengthPath(p.absolute(dir.path)) : dir.path,
  );
  if (await target.exists()) {
    await target.delete(recursive: true);
  }
}
