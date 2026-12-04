import 'dart:typed_data';

import 'echo_suppressor.dart';
import 'file_vault_layout.dart';
import 'file_vault_models.dart';
import 'history_store.dart';
import 'path_rules.dart' as rules;
import 'vault_file_index.dart';

/// Atomic user-file writes and draft slots (`docs/design/file-vault.md` §6
/// "原子写入" and "零等待记录", `INV-04`, `INV-07`).
///
/// OWNER: implementer C (#69). The interface and the constructor signature of
/// [DefaultVaultFileWriter] are frozen; fill in the bodies.
///
/// Write protocol ([writeBytes] / [writeString]):
/// 1. Refuse root `vault.json`, `.blink/**`, temp names, `..` (`invalidArgument`).
/// 2. Optional guard: [expectedBaseSha256] must equal the current disk hash
///    (`mustNotExist` = file must be absent); otherwise throw
///    `conflictPreserved` with diagnostic `draft_base_mismatch`, write nothing.
/// 3. `echo.beginSelfWrite(path, sha)` → same-directory temp file
///    `.<name>.<micros>.<nonce>.blink-tmp` (short hashed temp name when the
///    base exceeds 180 UTF-8 bytes / 180 UTF-16 units, SPK-FV-04) → write →
///    `flush()` → rename with bounded Windows sharing-violation backoff →
///    `echo.commitSelfWrite` (or `abortSelfWrite` + temp cleanup on failure;
///    never leaves a partial target).
/// 4. Upsert `vault_files` through [index] (insert with `createdAt`, or
///    `updateContent`), then `history.recordTextVersion` for text kinds /
///    `recordBinaryVersion` otherwise, with [origin].
///
/// Draft protocol: [saveDraft] is a synchronous single-row upsert into
/// `file_drafts` (< 16 ms, no disk I/O on the target). [flushDraft]:
/// - disk hash == `base_sha256` (or file absent and base `null`) → atomic
///   write, slot deleted → [DraftFlushOutcome.written];
/// - body equals disk content → slot deleted → [DraftFlushOutcome.unchanged];
/// - otherwise record the disk version in history (origin `external`), write
///   the draft to a sibling conflict copy named
///   `<stem> (冲突副本 <device> <YYYY-MM-DD HHmm>)<ext>` deduped with
///   `dedupeName`, slot deleted → [DraftFlushOutcome.conflictCopy]. The
///   original file is never overwritten.
/// [recoverPendingDrafts] flushes every slot at startup (oldest first) and
/// keeps going when one fails.
abstract interface class VaultFileWriter {
  Future<VaultWriteResult> writeBytes(
    String osRelPath,
    Uint8List bytes, {
    String? expectedBaseSha256,
    bool mustNotExist = false,
    RevisionOrigin origin = RevisionOrigin.app,
    String? createdAt,
  });

  /// UTF-8 without BOM.
  Future<VaultWriteResult> writeString(
    String osRelPath,
    String content, {
    String? expectedBaseSha256,
    bool mustNotExist = false,
    RevisionOrigin origin = RevisionOrigin.app,
    String? createdAt,
  });

  void saveDraft(FileDraft draft);

  FileDraft? readDraft(String draftKey);

  /// All slots, oldest `updated_at` first.
  List<FileDraft> listDrafts();

  void discardDraft(String draftKey);

  Future<DraftFlushResult> flushDraft(String draftKey);

  Future<List<DraftFlushResult>> recoverPendingDrafts();
}

final class DefaultVaultFileWriter implements VaultFileWriter {
  DefaultVaultFileWriter({
    required this.layout,
    required this.db,
    required this.runWriteTx,
    required this.index,
    required this.history,
    required this.echo,
    required this.deviceName,
    VaultPathTransform? pathKey,
    VaultClock? clock,
  }) : pathKey = pathKey ?? rules.canonicalKey,
       clock = clock ?? DateTime.now;

  final FileVaultLayout layout;
  final MainDbProvider db;
  final WriteTransactionRunner runWriteTx;
  final VaultFileIndex index;
  final HistoryStore history;
  final EchoSuppressor echo;

  /// Human-readable device label used in conflict-copy names.
  final String deviceName;
  final VaultPathTransform pathKey;
  final VaultClock clock;

  @override
  Future<VaultWriteResult> writeBytes(
    String osRelPath,
    Uint8List bytes, {
    String? expectedBaseSha256,
    bool mustNotExist = false,
    RevisionOrigin origin = RevisionOrigin.app,
    String? createdAt,
  }) {
    throw UnimplementedError('VaultFileWriter.writeBytes (owner: C)');
  }

  @override
  Future<VaultWriteResult> writeString(
    String osRelPath,
    String content, {
    String? expectedBaseSha256,
    bool mustNotExist = false,
    RevisionOrigin origin = RevisionOrigin.app,
    String? createdAt,
  }) {
    throw UnimplementedError('VaultFileWriter.writeString (owner: C)');
  }

  @override
  void saveDraft(FileDraft draft) {
    throw UnimplementedError('VaultFileWriter.saveDraft (owner: C)');
  }

  @override
  FileDraft? readDraft(String draftKey) {
    throw UnimplementedError('VaultFileWriter.readDraft (owner: C)');
  }

  @override
  List<FileDraft> listDrafts() {
    throw UnimplementedError('VaultFileWriter.listDrafts (owner: C)');
  }

  @override
  void discardDraft(String draftKey) {
    throw UnimplementedError('VaultFileWriter.discardDraft (owner: C)');
  }

  @override
  Future<DraftFlushResult> flushDraft(String draftKey) {
    throw UnimplementedError('VaultFileWriter.flushDraft (owner: C)');
  }

  @override
  Future<List<DraftFlushResult>> recoverPendingDrafts() {
    throw UnimplementedError('VaultFileWriter.recoverPendingDrafts (owner: C)');
  }
}
