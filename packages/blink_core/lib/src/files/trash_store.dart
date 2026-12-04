import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../errors/blink_error.dart';
import '../utils/uuid_v7.dart';
import 'echo_suppressor.dart';
import 'file_vault_layout.dart';
import 'file_vault_models.dart';
import 'path_rules.dart' as rules;
import 'vault_file_index.dart';

/// In-app recycle bin under `.blink/trash/<stamp>/<original rel path>`
/// (`docs/design/file-vault.md` §6 "删除", DEC-034: kept until restored,
/// purged, or the user confirms emptying).
///
/// OWNER: implementer C (#69). The interface and the constructor signature of
/// [DefaultTrashStore] are frozen; fill in the bodies.
///
/// Rules:
/// - [moveToTrash] renames (never copies+deletes) the file or folder into the
///   trash, registers `echo.expectAbsent` first, tombstones the affected
///   `vault_files` rows via [VaultFileIndex.markDeleted], and inserts a
///   `trash_items` row. Root `vault.json` and `.blink/**` are refused
///   (`invalidArgument`).
/// - [restore] moves back to the original path; if taken, appends ` (2)` via
///   `dedupeName` compared on [pathKey]; revives rows via
///   [VaultFileIndex.restore] (same `file_id`). Missing parent folders are
///   recreated.
/// - [purge] permanently deletes one trashed item; [emptyTrash] purges all
///   (UI must have confirmed twice). Purged rows keep `purged_at`.
///
/// Symbolic links and junctions are never followed: a link is moved / purged
/// as the link itself, and a path whose parent folder is a link is refused so
/// nothing outside the vault folder is ever touched.
abstract interface class TrashStore {
  Future<TrashItem> moveToTrash(
    String osRelPath, {
    TrashOrigin origin = TrashOrigin.app,
  });

  /// Returns the `os_rel_path` the item was restored to.
  Future<String> restore(String trashId);

  Future<void> purge(String trashId);

  /// Returns the number of purged items.
  Future<int> emptyTrash();

  /// Live (not restored, not purged) items, newest first.
  List<TrashItem> listItems();
}

final class DefaultTrashStore implements TrashStore {
  DefaultTrashStore({
    required this.layout,
    required this.db,
    required this.runWriteTx,
    required this.index,
    required this.echo,
    VaultPathTransform? pathKey,
    VaultClock? clock,
    String Function(
      String desiredName,
      bool Function(String candidate) isTaken,
    )?
    dedupe,
  }) : pathKey = pathKey ?? rules.canonicalKey,
       clock = clock ?? DateTime.now,
       dedupe = dedupe ?? rules.dedupeName;

  final FileVaultLayout layout;
  final MainDbProvider db;
  final WriteTransactionRunner runWriteTx;
  final VaultFileIndex index;
  final EchoSuppressor echo;
  final VaultPathTransform pathKey;
  final VaultClock clock;

  /// Picks a free sibling name (` (2)`, ` (3)`, …); defaults to
  /// `path_rules.dedupeName`.
  final String Function(
    String desiredName,
    bool Function(String candidate) isTaken,
  )
  dedupe;

  static const String _columns =
      'trash_id, file_id, original_rel_path, trash_rel_path, is_directory, '
      'byte_size, content_sha256, deleted_at, origin, restored_at, purged_at';

  @override
  Future<TrashItem> moveToTrash(
    String osRelPath, {
    TrashOrigin origin = TrashOrigin.app,
  }) async {
    final rel = _validateUserPath(osRelPath);
    _assertNoLinkedAncestors(rel);
    final sourcePath = layout.absolutePathOf(rel);
    final type = FileSystemEntity.typeSync(sourcePath, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Nothing to delete at the requested path',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(code: 'trash_source_missing', message: rel),
        ],
      );
    }
    final isDirectory = type == FileSystemEntityType.directory;

    var deletedAt = clock().toUtc();
    var trashRel = FileVaultLayout.trashRelPathFor(deletedAt, rel);
    while (_trashSlotTaken(trashRel)) {
      deletedAt = deletedAt.add(const Duration(milliseconds: 1));
      trashRel = FileVaultLayout.trashRelPathFor(deletedAt, rel);
    }
    final destPath = layout
        .trashEntityFor(trashRel, isDirectory: isDirectory)
        .path;

    final List<VaultFileRecord> affected;
    if (isDirectory) {
      affected = index.activeUnder(rel);
    } else {
      final record = index.activeByOsRelPath(rel);
      affected = record == null
          ? const <VaultFileRecord>[]
          : <VaultFileRecord>[record];
    }
    final fileRecord = isDirectory || affected.isEmpty ? null : affected.first;

    echo.expectAbsent(rel);
    for (final record in affected) {
      if (record.osRelPath != rel) {
        echo.expectAbsent(record.osRelPath);
      }
    }

    int? byteSize = fileRecord?.byteSize;
    if (!isDirectory && byteSize == null) {
      try {
        byteSize = File(sourcePath).statSync().size;
      } on FileSystemException {
        byteSize = null;
      }
    }

    await Directory(p.dirname(destPath)).create(recursive: true);
    await _renameWithRetry(sourcePath, destPath, type);

    final item = TrashItem(
      trashId: generateUuidV7(),
      fileId: fileRecord?.fileId,
      originalOsRelPath: rel,
      trashRelPath: trashRel,
      isDirectory: isDirectory,
      byteSize: byteSize,
      contentSha256: fileRecord?.contentSha256,
      deletedAtUtc: deletedAt,
      origin: origin,
    );
    try {
      runWriteTx<void>((tx) {
        for (final record in affected) {
          index.markDeleted(record.fileId, at: deletedAt);
        }
        tx.execute(
          'INSERT INTO trash_items ($_columns) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL)',
          <Object?>[
            item.trashId,
            item.fileId,
            item.originalOsRelPath,
            item.trashRelPath,
            isDirectory ? 1 : 0,
            item.byteSize,
            item.contentSha256,
            _iso(deletedAt),
            origin.wireValue,
          ],
        );
      });
    } catch (_) {
      // Keep disk and index consistent: put the entry back where it was.
      try {
        await _renameWithRetry(destPath, sourcePath, type);
      } catch (_) {}
      rethrow;
    }
    return item;
  }

  @override
  Future<String> restore(String trashId) async {
    final item = _requireLive(trashId);
    final source = layout.trashEntityFor(
      item.trashRelPath,
      isDirectory: item.isDirectory,
    );
    final type = FileSystemEntity.typeSync(source.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Trashed content is missing from .blink/trash',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: 'trash_content_missing',
            message: item.trashRelPath,
          ),
        ],
      );
    }

    final original = item.originalOsRelPath;
    final slash = original.lastIndexOf('/');
    final parentRel = slash < 0 ? '' : original.substring(0, slash);
    final desiredName = slash < 0 ? original : original.substring(slash + 1);
    if (parentRel.isNotEmpty) {
      _assertNoLinkedAncestors('$parentRel/x');
      final parentType = FileSystemEntity.typeSync(
        layout.absolutePathOf(parentRel),
        followLinks: false,
      );
      if (parentType != FileSystemEntityType.notFound &&
          parentType != FileSystemEntityType.directory) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message: 'Original parent folder is now a file; restore elsewhere',
        );
      }
    }

    String relOf(String name) => parentRel.isEmpty ? name : '$parentRel/$name';
    final revived = _tombstonedRowsOf(item);
    await Directory(layout.absolutePathOf(parentRel)).create(recursive: true);

    late String finalRel;
    late String destPath;
    const maxDedupeAttempts = 5;
    for (var attempt = 0; ; attempt++) {
      final siblingKeys = _siblingKeys(parentRel);
      final finalName = dedupe(desiredName, (candidate) {
        final candidateRel = relOf(candidate);
        return siblingKeys.contains(pathKey(candidateRel)) ||
            index.activeByCanonicalKeyOf(candidateRel).isNotEmpty;
      });
      finalRel = relOf(finalName);
      destPath = layout.absolutePathOf(finalRel);

      final tickets = <SelfWriteTicket>[];
      for (final row in revived) {
        final sha = row.sha256;
        if (sha != null) {
          final target = _reroot(row.osRelPath, original, finalRel);
          tickets.add(
            echo.beginSelfWrite(target, sha, expectedByteSize: row.byteSize),
          );
        }
      }

      // Re-check right before rename so a file appearing after dedupe is
      // never overwritten by Windows REPLACE_EXISTING rename.
      if (FileSystemEntity.typeSync(destPath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        for (final ticket in tickets) {
          echo.abortSelfWrite(ticket);
        }
        if (attempt + 1 >= maxDedupeAttempts) {
          throw BlinkException(
            code: BlinkErrorCode.conflictPreserved,
            message: 'Restore destination became occupied repeatedly',
            retryable: true,
          );
        }
        continue;
      }

      try {
        await _renameWithRetry(source.path, destPath, type);
      } catch (_) {
        for (final ticket in tickets) {
          echo.abortSelfWrite(ticket);
        }
        rethrow;
      }
      for (final ticket in tickets) {
        echo.commitSelfWrite(ticket);
      }
      break;
    }

    try {
      runWriteTx<void>((tx) {
        for (final row in revived) {
          index.restore(row.fileId, _reroot(row.osRelPath, original, finalRel));
        }
        tx.execute(
          'UPDATE trash_items SET restored_at = ? WHERE trash_id = ?',
          <Object?>[_iso(clock()), trashId],
        );
      });
    } catch (_) {
      try {
        await _renameWithRetry(destPath, source.path, type);
      } catch (_) {}
      rethrow;
    }
    await _pruneEmptyTrashParents(source.path);
    return finalRel;
  }

  @override
  Future<void> purge(String trashId) async {
    final item = _requireLive(trashId);
    final entity = layout.trashEntityFor(
      item.trashRelPath,
      isDirectory: item.isDirectory,
    );
    await _deleteNoFollow(entity.path);
    runWriteTx<void>((tx) {
      tx.execute(
        'UPDATE trash_items SET purged_at = ? WHERE trash_id = ?',
        <Object?>[_iso(clock()), trashId],
      );
    });
    await _pruneEmptyTrashParents(entity.path);
  }

  @override
  Future<int> emptyTrash() async {
    var purged = 0;
    for (final item in listItems()) {
      await purge(item.trashId);
      purged += 1;
    }
    return purged;
  }

  @override
  List<TrashItem> listItems() {
    final rows = db().select(
      'SELECT $_columns FROM trash_items '
      'WHERE restored_at IS NULL AND purged_at IS NULL '
      'ORDER BY deleted_at DESC, trash_id DESC',
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  // ---------------------------------------------------------------------------
  // Private helpers.
  // ---------------------------------------------------------------------------

  TrashItem _requireLive(String trashId) {
    final rows = db().select(
      'SELECT $_columns FROM trash_items WHERE trash_id = ? '
      'AND restored_at IS NULL AND purged_at IS NULL',
      <Object?>[trashId],
    );
    if (rows.isEmpty) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Trash item not found (already restored or purged?)',
      );
    }
    return _fromRow(rows.first);
  }

  bool _trashSlotTaken(String trashRel) {
    final exists =
        FileSystemEntity.typeSync(
          layout.trashEntityFor(trashRel).path,
          followLinks: false,
        ) !=
        FileSystemEntityType.notFound;
    if (exists) {
      return true;
    }
    return db().select(
      'SELECT 1 FROM trash_items WHERE trash_rel_path = ? LIMIT 1',
      <Object?>[trashRel],
    ).isNotEmpty;
  }

  /// Rows tombstoned by this trash operation (read-only; revived through
  /// [VaultFileIndex.restore]).
  List<_TombstonedRow> _tombstonedRowsOf(TrashItem item) {
    final at = _iso(item.deletedAtUtc);
    final ResultSet rows;
    if (item.isDirectory) {
      final dir = item.originalOsRelPath;
      rows = db().select(
        'SELECT file_id, os_rel_path, byte_size, content_sha256 '
        'FROM vault_files WHERE deleted_at = ? '
        'AND substr(os_rel_path, 1, ?) = ? '
        'AND file_id NOT IN ('
        '  SELECT file_id FROM trash_items '
        '  WHERE file_id IS NOT NULL AND trash_id != ? '
        '  AND restored_at IS NULL AND purged_at IS NULL'
        ') ORDER BY os_rel_path',
        <Object?>[at, dir.length + 1, '$dir/', item.trashId],
      );
    } else {
      final fileId = item.fileId;
      if (fileId == null) {
        return const <_TombstonedRow>[];
      }
      rows = db().select(
        'SELECT file_id, os_rel_path, byte_size, content_sha256 '
        'FROM vault_files WHERE file_id = ? AND deleted_at IS NOT NULL',
        <Object?>[fileId],
      );
    }
    final result = rows
        .map(
          (row) => _TombstonedRow(
            fileId: row['file_id'] as String,
            osRelPath: row['os_rel_path'] as String,
            byteSize: row['byte_size'] as int,
            sha256: row['content_sha256'] as String?,
          ),
        )
        .toList(growable: false);
    if (!item.isDirectory) {
      return result;
    }
    // Only revive rows whose files actually live inside the trashed folder;
    // a sibling tombstoned externally in the same millisecond is absent here.
    return result
        .where((row) {
          final trashedPath = _reroot(
            row.osRelPath,
            item.originalOsRelPath,
            item.trashRelPath,
          );
          return FileSystemEntity.typeSync(
                layout.trashEntityFor(trashedPath).path,
                followLinks: false,
              ) !=
              FileSystemEntityType.notFound;
        })
        .toList(growable: false);
  }

  static String _reroot(String osRelPath, String fromRoot, String toRoot) {
    if (osRelPath == fromRoot) {
      return toRoot;
    }
    return '$toRoot${osRelPath.substring(fromRoot.length)}';
  }

  /// `pathKey` of every entry currently in [parentRel] on disk.
  Set<String> _siblingKeys(String parentRel) {
    final dir = Directory(layout.absolutePathOf(parentRel));
    final keys = <String>{};
    if (!dir.existsSync()) {
      return keys;
    }
    for (final entity in dir.listSync(followLinks: false)) {
      final name = p.basename(entity.path);
      keys.add(pathKey(parentRel.isEmpty ? name : '$parentRel/$name'));
    }
    return keys;
  }

  String _validateUserPath(String osRelPath) {
    final segments = osRelPath
        .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final rel = segments.join('/');
    if (segments.isEmpty ||
        segments.any(
          (s) =>
              s == '.' ||
              s == '..' ||
              s.contains('\u0000') ||
              (Platform.isWindows && s.contains(':')),
        ) ||
        FileVaultLayout.isReservedRootEntry(rel)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Path cannot be moved to the trash',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(code: 'trash_path_refused', message: osRelPath),
        ],
      );
    }
    return rel;
  }

  /// Refuses paths whose parent folders (inside the vault) are links or
  /// junctions, so a rename can never reach outside the vault folder.
  void _assertNoLinkedAncestors(String rel) {
    final segments = rel.split('/');
    var current = '';
    for (var i = 0; i < segments.length - 1; i++) {
      current = current.isEmpty ? segments[i] : '$current/${segments[i]}';
      if (FileSystemEntity.isLinkSync(layout.absolutePathOf(current))) {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message: 'Path goes through a symbolic link or junction',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(code: 'trash_path_through_link', message: current),
          ],
        );
      }
    }
  }

  /// Recursive delete that removes links themselves and never descends into
  /// their targets.
  Future<void> _deleteNoFollow(String path) async {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    switch (type) {
      case FileSystemEntityType.notFound:
        return;
      case FileSystemEntityType.link:
        await Link(path).delete();
      case FileSystemEntityType.directory:
        final dir = Directory(path);
        for (final child in dir.listSync(followLinks: false)) {
          await _deleteNoFollow(child.path);
        }
        await dir.delete();
      default:
        await File(path).delete();
    }
  }

  /// Removes now-empty `<stamp>/…` folders between [removedPath] and
  /// `.blink/trash/` (never the trash root itself).
  Future<void> _pruneEmptyTrashParents(String removedPath) async {
    final trashRoot = p.normalize(layout.trashDir.path);
    var current = p.dirname(p.normalize(removedPath));
    while (p.isWithin(trashRoot, current)) {
      final dir = Directory(current);
      try {
        if (!dir.existsSync() || dir.listSync(followLinks: false).isNotEmpty) {
          return;
        }
        await dir.delete();
      } on FileSystemException {
        return;
      }
      current = p.dirname(current);
    }
  }

  /// Rename with bounded backoff for transient Windows sharing / AV locks.
  static Future<void> _renameWithRetry(
    String from,
    String to,
    FileSystemEntityType type,
  ) async {
    const maxAttempts = 6;
    FileSystemException? lastError;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        switch (type) {
          case FileSystemEntityType.directory:
            await Directory(from).rename(to);
          case FileSystemEntityType.link:
            await Link(from).rename(to);
          default:
            await File(from).rename(to);
        }
        return;
      } on FileSystemException catch (error) {
        lastError = error;
        if (attempt + 1 >= maxAttempts) {
          break;
        }
        await Future<void>.delayed(Duration(milliseconds: 15 * (1 << attempt)));
      }
    }
    throw BlinkException(
      code: BlinkErrorCode.ioError,
      message: 'Rename failed for ${p.basename(from)}: $lastError',
      retryable: true,
      cause: lastError,
    );
  }

  static String _iso(DateTime time) => time.toUtc().toIso8601String();

  static TrashItem _fromRow(Row row) {
    DateTime? parse(Object? value) =>
        value == null ? null : DateTime.parse(value as String).toUtc();
    return TrashItem(
      trashId: row['trash_id'] as String,
      fileId: row['file_id'] as String?,
      originalOsRelPath: row['original_rel_path'] as String,
      trashRelPath: row['trash_rel_path'] as String,
      isDirectory: (row['is_directory'] as int) == 1,
      byteSize: row['byte_size'] as int?,
      contentSha256: row['content_sha256'] as String?,
      deletedAtUtc: parse(row['deleted_at'])!,
      origin: TrashOrigin.tryParse(row['origin'] as String) ?? TrashOrigin.app,
      restoredAtUtc: parse(row['restored_at']),
      purgedAtUtc: parse(row['purged_at']),
    );
  }
}

final class _TombstonedRow {
  const _TombstonedRow({
    required this.fileId,
    required this.osRelPath,
    required this.byteSize,
    required this.sha256,
  });

  final String fileId;
  final String osRelPath;
  final int byteSize;
  final String? sha256;
}
