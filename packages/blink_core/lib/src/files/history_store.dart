import 'dart:typed_data';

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

  @override
  Future<FileRevision> recordTextVersion({
    required String fileId,
    required Uint8List bytes,
    required RevisionOrigin origin,
    String? sha256,
    DateTime? seenAt,
  }) {
    throw UnimplementedError('HistoryStore.recordTextVersion (owner: C)');
  }

  @override
  FileRevision recordBinaryVersion({
    required String fileId,
    required String sha256,
    required int byteSize,
    required RevisionOrigin origin,
    DateTime? seenAt,
  }) {
    throw UnimplementedError('HistoryStore.recordBinaryVersion (owner: C)');
  }

  @override
  List<FileRevision> listRevisions(String fileId) {
    throw UnimplementedError('HistoryStore.listRevisions (owner: C)');
  }

  @override
  FileRevision? latestRevision(String fileId) {
    throw UnimplementedError('HistoryStore.latestRevision (owner: C)');
  }

  @override
  bool hasContent(String sha256) {
    throw UnimplementedError('HistoryStore.hasContent (owner: C)');
  }

  @override
  Future<Uint8List?> readContent(String sha256) {
    throw UnimplementedError('HistoryStore.readContent (owner: C)');
  }
}
