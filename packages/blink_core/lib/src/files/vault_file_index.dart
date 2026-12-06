import 'dart:io' show Platform;

import 'package:sqlite3/sqlite3.dart';

import '../utils/uuid_v7.dart';
import 'file_vault_models.dart';
import 'path_rules.dart' as rules;

/// The single gateway for reading and writing `vault_files` rows.
///
/// OWNER: architect (#69). Writer, trash, and scanner all go through this
/// class so the three path columns, `canonical_key`, `kind` and `ext` are
/// derived in exactly one place. Synchronous; call from the isolate that owns
/// the `blink.db` handle.
///
/// [logicalPath] maps an `os_rel_path` to the NFC `rel_path` (default
/// `toLogicalRelPath`), [pathKey] maps a `rel_path` to `canonical_key`
/// (default `canonicalKey`). Tests may inject simple fakes.
final class VaultFileIndex {
  VaultFileIndex({
    required this._db,
    required this._runWriteTx,
    VaultPathTransform? logicalPath,
    VaultPathTransform? pathKey,
    VaultClock? clock,
  }) : _logicalPath = logicalPath ?? rules.toLogicalRelPath,
       _pathKey = pathKey ?? rules.canonicalKey,
       _clock = clock ?? DateTime.now;

  final MainDbProvider _db;
  final WriteTransactionRunner _runWriteTx;
  final VaultPathTransform _logicalPath;
  final VaultPathTransform _pathKey;
  final VaultClock _clock;

  static const String _columns =
      'file_id, rel_path, canonical_key, local_rel_path, local_canonical_key, '
      'os_rel_path, remap_reason, path_conflict_kind, kind, ext, byte_size, '
      'mtime, content_sha256, title, created_at, first_seen_at, deleted_at, '
      'legacy_entry_id';

  VaultFileRecord? byId(String fileId) {
    final rows = _db().select(
      'SELECT $_columns FROM vault_files WHERE file_id = ?',
      <Object?>[fileId],
    );
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// Active (not deleted) row at [osRelPath].
  VaultFileRecord? activeByOsRelPath(String osRelPath) {
    final rows = _db().select(
      'SELECT $_columns FROM vault_files '
      'WHERE os_rel_path = ? AND deleted_at IS NULL',
      <Object?>[osRelPath],
    );
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// Active rows whose `canonical_key` equals that of [osRelPath] (case /
  /// normalization-insensitive duplicate check), optionally excluding the
  /// file being renamed (PT-10).
  List<VaultFileRecord> activeByCanonicalKeyOf(
    String osRelPath, {
    String? excludeFileId,
  }) {
    final key = _pathKey(_logicalPath(osRelPath));
    final rows = _db().select(
      'SELECT $_columns FROM vault_files '
      'WHERE canonical_key = ? AND deleted_at IS NULL '
      'AND (? IS NULL OR file_id != ?) ORDER BY file_id',
      <Object?>[key, excludeFileId, excludeFileId],
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  /// Active rows at or below [osRelDir] (`''` = whole vault), ordered by path.
  List<VaultFileRecord> activeUnder(String osRelDir) {
    final dir = _trim(osRelDir);
    final rows = dir.isEmpty
        ? _db().select(
            'SELECT $_columns FROM vault_files WHERE deleted_at IS NULL '
            'ORDER BY os_rel_path',
          )
        : _db().select(
            'SELECT $_columns FROM vault_files WHERE deleted_at IS NULL '
            'AND (os_rel_path = ? OR substr(os_rel_path, 1, length(?)) = ?) '
            'ORDER BY os_rel_path',
            <Object?>[dir, '$dir/', '$dir/'],
          );
    return rows.map(_fromRow).toList(growable: false);
  }

  /// Tombstoned rows at or below [osRelDir] (`''` = whole vault), ordered by
  /// path. Optionally filters to [deletedAtUtc] and excludes rows owned by
  /// another live `trash_items` row ([excludeOtherLiveTrashId]).
  List<VaultFileRecord> deletedUnder(
    String osRelDir, {
    DateTime? deletedAtUtc,
    String? excludeOtherLiveTrashId,
  }) {
    final dir = _trim(osRelDir);
    final where = <String>[
      deletedAtUtc == null ? 'deleted_at IS NOT NULL' : 'deleted_at = ?',
    ];
    final args = <Object?>[
      if (deletedAtUtc != null) deletedAtUtc.toUtc().toIso8601String(),
    ];
    if (dir.isNotEmpty) {
      where.add('(os_rel_path = ? OR substr(os_rel_path, 1, length(?)) = ?)');
      args.addAll(<Object?>[dir, '$dir/', '$dir/']);
    }
    if (excludeOtherLiveTrashId != null) {
      where.add(
        'file_id NOT IN ('
        'SELECT file_id FROM trash_items '
        'WHERE file_id IS NOT NULL AND trash_id != ? '
        'AND restored_at IS NULL AND purged_at IS NULL)',
      );
      args.add(excludeOtherLiveTrashId);
    }
    final rows = _db().select(
      'SELECT $_columns FROM vault_files WHERE ${where.join(' AND ')} '
      'ORDER BY os_rel_path',
      args,
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  /// Rows (active or tombstoned) with this size and hash, for move pairing.
  List<VaultFileRecord> bySizeAndSha(int byteSize, String sha256) {
    final rows = _db().select(
      'SELECT $_columns FROM vault_files '
      'WHERE byte_size = ? AND content_sha256 = ? ORDER BY file_id',
      <Object?>[byteSize, sha256],
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  int activeCount() {
    final row = _db()
        .select(
          'SELECT COUNT(*) AS c FROM vault_files WHERE deleted_at IS NULL',
        )
        .first;
    return row['c'] as int;
  }

  /// Inserts a new active row and returns it.
  VaultFileRecord insert(NewVaultFile file) {
    final now = _clock();
    final osRel = _trim(file.osRelPath);
    final rel = _logicalPath(osRel);
    final key = _pathKey(rel);
    final ext = vaultFileExtension(osRel);
    final fileId = file.fileId ?? generateUuidV7();
    _runWriteTx<void>((db) {
      db.execute(
        'INSERT INTO vault_files ($_columns) '
        'VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)',
        <Object?>[
          fileId,
          rel,
          key,
          rel,
          key,
          osRel,
          VaultFileKind.fromExtension(ext).wireValue,
          ext,
          file.byteSize,
          file.mtimeMs,
          file.contentSha256,
          file.title,
          file.createdAt ?? formatOffsetTimestamp(now),
          now.toUtc().toIso8601String(),
          file.legacyEntryId,
        ],
      );
    });
    return byId(fileId)!;
  }

  /// Updates size / mtime / hash (and optionally title) after a content change.
  void updateContent(
    String fileId, {
    required int byteSize,
    required int mtimeMs,
    String? contentSha256,
    String? title,
  }) {
    _runWriteTx<void>((db) {
      db.execute(
        'UPDATE vault_files SET byte_size = ?, mtime = ?, content_sha256 = ?, '
        'title = COALESCE(?, title) WHERE file_id = ?',
        <Object?>[byteSize, mtimeMs, contentSha256, title, fileId],
      );
    });
  }

  /// Moves one file to [newOsRelPath], keeping its `file_id`; recomputes all
  /// path columns, `kind` and `ext`. Clears any `remap_reason`.
  void move(String fileId, String newOsRelPath) {
    _runWriteTx<void>((db) => _moveInTx(db, fileId, _trim(newOsRelPath)));
  }

  /// Directory rename: re-roots every active row under [fromOsRelDir] to
  /// [toOsRelDir] in one transaction. Returns the number of rows moved.
  int movePrefix(String fromOsRelDir, String toOsRelDir) {
    final from = _trim(fromOsRelDir);
    final to = _trim(toOsRelDir);
    final affected = activeUnder(from);
    if (affected.isEmpty) {
      return 0;
    }
    _runWriteTx<void>((db) {
      for (final record in affected) {
        final suffix = record.osRelPath.substring(from.length);
        _moveInTx(db, record.fileId, '$to$suffix');
      }
    });
    return affected.length;
  }

  /// Tombstones a row (`deleted_at`); history and privacy rows are kept.
  void markDeleted(String fileId, {DateTime? at}) {
    final when = (at ?? _clock()).toUtc().toIso8601String();
    _runWriteTx<void>((db) {
      db.execute(
        'UPDATE vault_files SET deleted_at = ? WHERE file_id = ? '
        'AND deleted_at IS NULL',
        <Object?>[when, fileId],
      );
    });
  }

  /// Removes an indexed row because its path is now covered by a Layer 1
  /// complete-ignore rule.
  ///
  /// Unlike [markDeleted], this does NOT tombstone `deleted_at` (so file-level
  /// sync never emits a `file.delete` that would trash the file on peers) and
  /// NEVER touches user files on disk (`INV-01`). Cascading foreign keys clean
  /// derived rows and `file_sync_meta`; callers must also remove any FTS rows.
  void deleteForIgnored(String fileId) {
    _runWriteTx<void>((db) {
      db.execute('DELETE FROM vault_files WHERE file_id = ?', <Object?>[
        fileId,
      ]);
    });
  }

  /// Revives a tombstoned row at [osRelPath] (trash restore, sync resurrect).
  void restore(String fileId, String osRelPath) {
    _runWriteTx<void>((db) {
      _moveInTx(db, fileId, _trim(osRelPath));
      db.execute(
        'UPDATE vault_files SET deleted_at = NULL WHERE file_id = ?',
        <Object?>[fileId],
      );
    });
  }

  void _moveInTx(Database db, String fileId, String osRel) {
    final rel = _logicalPath(osRel);
    final key = _pathKey(rel);
    final ext = vaultFileExtension(osRel);
    db.execute(
      'UPDATE vault_files SET rel_path = ?, canonical_key = ?, '
      'local_rel_path = ?, local_canonical_key = ?, os_rel_path = ?, '
      'remap_reason = NULL, kind = ?, ext = ? WHERE file_id = ?',
      <Object?>[
        rel,
        key,
        rel,
        key,
        osRel,
        VaultFileKind.fromExtension(ext).wireValue,
        ext,
        fileId,
      ],
    );
  }

  static String _trim(String relPath) => relPath
      .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
      .where((s) => s.isNotEmpty)
      .join('/');

  static VaultFileRecord _fromRow(Row row) {
    final deletedAt = row['deleted_at'] as String?;
    return VaultFileRecord(
      fileId: row['file_id'] as String,
      relPath: row['rel_path'] as String,
      canonicalKey: row['canonical_key'] as String,
      localRelPath: row['local_rel_path'] as String,
      localCanonicalKey: row['local_canonical_key'] as String,
      osRelPath: row['os_rel_path'] as String,
      remapReason: row['remap_reason'] as String?,
      pathConflictKind: row['path_conflict_kind'] as String?,
      kind:
          VaultFileKind.tryParse(row['kind'] as String) ?? VaultFileKind.other,
      ext: row['ext'] as String,
      byteSize: row['byte_size'] as int,
      mtimeMs: row['mtime'] as int,
      contentSha256: row['content_sha256'] as String?,
      title: row['title'] as String?,
      createdAt: row['created_at'] as String,
      firstSeenAtUtc: DateTime.parse(row['first_seen_at'] as String).toUtc(),
      deletedAtUtc: deletedAt == null
          ? null
          : DateTime.parse(deletedAt).toUtc(),
      legacyEntryId: row['legacy_entry_id'] as String?,
    );
  }
}
