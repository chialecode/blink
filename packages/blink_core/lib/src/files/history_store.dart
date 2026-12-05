import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import '../errors/blink_error.dart';
import '../utils/atomic_io.dart';
import 'file_hashing.dart';
import 'file_vault_layout.dart';
import 'file_vault_models.dart';

/// Content-addressed text history in `.blink/history/<sha[0:2]>/<sha>` plus
/// the `file_revisions` manifest (`docs/design/file-vault.md` §4, §6).
///
/// OWNER: implementer C (#69). The interface and the constructor signature of
/// [DefaultHistoryStore] are frozen; fill in the bodies.
///
/// Rules:
/// - Text kinds ([VaultFileKind.isTextual]) store bytes once per SHA-256
///   (dedupe across files); history blobs are written atomically
///   (`.blink-tmp` → flush → rename) and never rewritten or deleted here.
/// - Binary kinds only get a `file_revisions` row (`has_content = 0`).
/// - Recording the same SHA as the file's latest revision is a no-op that
///   returns the existing revision (watcher duplicates, echo leftovers).
/// - Restoring a version is a *new* write by the caller; history is append-only.
abstract interface class HistoryStore {
  /// Stores [bytes] (if not already present) and appends a revision row.
  /// [sha256] may be passed when already computed; it is verified.
  Future<FileRevision> recordTextVersion({
    required String fileId,
    required Uint8List bytes,
    required RevisionOrigin origin,
    String? sha256,
    DateTime? seenAt,
  });

  /// Appends a hash-only revision row for a binary file.
  FileRevision recordBinaryVersion({
    required String fileId,
    required String sha256,
    required int byteSize,
    required RevisionOrigin origin,
    DateTime? seenAt,
  });

  /// Revisions of [fileId], newest first.
  List<FileRevision> listRevisions(String fileId);

  FileRevision? latestRevision(String fileId);

  /// Whether `.blink/history/` holds the bytes for [sha256].
  bool hasContent(String sha256);

  /// Stored bytes for [sha256] (verified against the hash), or `null`.
  Future<Uint8List?> readContent(String sha256);
}

final class DefaultHistoryStore implements HistoryStore {
  DefaultHistoryStore({
    required this.layout,
    required this.db,
    required this.runWriteTx,
    required this.deviceId,
    VaultClock? clock,
  }) : clock = clock ?? DateTime.now;

  final FileVaultLayout layout;
  final MainDbProvider db;
  final WriteTransactionRunner runWriteTx;

  /// Local device id written to `file_revisions.device_id`.
  final String deviceId;
  final VaultClock clock;

  static const String _columns =
      'revision_id, file_id, sha256, byte_size, seen_at, origin, device_id, '
      'has_content';

  @override
  Future<FileRevision> recordTextVersion({
    required String fileId,
    required Uint8List bytes,
    required RevisionOrigin origin,
    String? sha256,
    DateTime? seenAt,
  }) async {
    final actual = sha256OfBytes(bytes);
    if (sha256 != null && sha256 != actual) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'History content does not match the supplied SHA-256',
      );
    }
    final latest = latestRevision(fileId);
    if (latest != null && latest.sha256 == actual && latest.hasContent) {
      return latest;
    }
    await _ensureBlob(actual, bytes);
    return _appendRevision(
      fileId: fileId,
      sha256: actual,
      byteSize: bytes.length,
      origin: origin,
      seenAt: seenAt,
      hasContent: true,
    );
  }

  @override
  FileRevision recordBinaryVersion({
    required String fileId,
    required String sha256,
    required int byteSize,
    required RevisionOrigin origin,
    DateTime? seenAt,
  }) {
    if (!isLowerHexSha256(sha256)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'sha256 must be 64 lowercase hex characters',
      );
    }
    if (byteSize < 0) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'byteSize must not be negative',
      );
    }
    return _appendRevision(
      fileId: fileId,
      sha256: sha256,
      byteSize: byteSize,
      origin: origin,
      seenAt: seenAt,
      hasContent: false,
    );
  }

  @override
  List<FileRevision> listRevisions(String fileId) {
    final rows = db().select(
      'SELECT $_columns FROM file_revisions WHERE file_id = ? '
      'ORDER BY revision_id DESC',
      <Object?>[fileId],
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  @override
  FileRevision? latestRevision(String fileId) => _latestIn(db(), fileId);

  @override
  bool hasContent(String sha256) {
    if (!isLowerHexSha256(sha256)) {
      return false;
    }
    return layout.historyFileFor(sha256).existsSync();
  }

  @override
  Future<Uint8List?> readContent(String sha256) async {
    if (!isLowerHexSha256(sha256)) {
      return null;
    }
    final file = layout.historyFileFor(sha256);
    final Uint8List bytes;
    try {
      bytes = await file.readAsBytes();
    } on FileSystemException {
      return null;
    }
    // A blob whose bytes no longer hash to its name is corrupt; never hand
    // it out as a "version" the user could restore.
    return sha256OfBytes(bytes) == sha256 ? bytes : null;
  }

  /// Writes the content-addressed blob unless an intact copy already exists.
  Future<void> _ensureBlob(String sha256, Uint8List bytes) async {
    final file = layout.historyFileFor(sha256);
    if (await file.exists()) {
      final existing = await file.readAsBytes();
      if (existing.length == bytes.length &&
          sha256OfBytes(existing) == sha256) {
        return;
      }
      // Corrupt blob (truncated / bit rot): replace it atomically with the
      // verified bytes; same name, same content by definition.
    }
    await writeBytesAtomically(file, bytes);
  }

  FileRevision _appendRevision({
    required String fileId,
    required String sha256,
    required int byteSize,
    required RevisionOrigin origin,
    required DateTime? seenAt,
    required bool hasContent,
  }) {
    final seen = (seenAt ?? clock()).toUtc().toIso8601String();
    return runWriteTx<FileRevision>((tx) {
      final latest = _latestIn(tx, fileId);
      if (latest != null &&
          latest.sha256 == sha256 &&
          (latest.hasContent || !hasContent)) {
        return latest;
      }
      tx.execute(
        'INSERT INTO file_revisions '
        '(file_id, sha256, byte_size, seen_at, origin, device_id, has_content) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          fileId,
          sha256,
          byteSize,
          seen,
          origin.wireValue,
          deviceId,
          hasContent ? 1 : 0,
        ],
      );
      final rows = tx.select(
        'SELECT $_columns FROM file_revisions WHERE revision_id = ?',
        <Object?>[tx.lastInsertRowId],
      );
      return _fromRow(rows.first);
    });
  }

  static FileRevision? _latestIn(Database database, String fileId) {
    final rows = database.select(
      'SELECT $_columns FROM file_revisions WHERE file_id = ? '
      'ORDER BY revision_id DESC LIMIT 1',
      <Object?>[fileId],
    );
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static FileRevision _fromRow(Row row) => FileRevision(
    revisionId: row['revision_id'] as int,
    fileId: row['file_id'] as String,
    sha256: row['sha256'] as String,
    byteSize: row['byte_size'] as int,
    seenAtUtc: DateTime.parse(row['seen_at'] as String).toUtc(),
    origin:
        RevisionOrigin.tryParse(row['origin'] as String) ??
        RevisionOrigin.external,
    deviceId: row['device_id'] as String,
    hasContent: (row['has_content'] as int) == 1,
  );
}
