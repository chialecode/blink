import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:characters/characters.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../errors/blink_error.dart';
import '../utils/atomic_io.dart';
import 'echo_suppressor.dart';
import 'file_hashing.dart';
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
/// Before a text file is overwritten, a disk version that history has not
/// seen yet (an external edit the scanner has not reconciled) is recorded
/// first with origin `external`, so an app write never makes it unrecoverable.
/// Writes and draft flushes to the same `pathKey` are serialized.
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
/// A slot edited again while its flush was running is kept (only the flushed
/// body is cleared); after a successful write its `base_sha256` advances to
/// the hash just written.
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
    String Function(
      String desiredName,
      bool Function(String candidate) isTaken,
    )?
    dedupe,
    VaultPathLock? pathLock,
  }) : pathKey = pathKey ?? rules.canonicalKey,
       clock = clock ?? DateTime.now,
       dedupe = dedupe ?? rules.dedupeName,
       _pathLock = pathLock ?? VaultPathLock();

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

  /// Picks a free sibling name for conflict copies (` (2)`, ` (3)`, …);
  /// defaults to `path_rules.dedupeName`.
  final String Function(
    String desiredName,
    bool Function(String candidate) isTaken,
  )
  dedupe;

  final VaultPathLock _pathLock;

  static final Random _nonceRng = Random.secure();

  static const String _draftColumns =
      'draft_key, file_id, rel_path, body, base_sha256, created_at, updated_at';

  @override
  Future<VaultWriteResult> writeBytes(
    String osRelPath,
    Uint8List bytes, {
    String? expectedBaseSha256,
    bool mustNotExist = false,
    RevisionOrigin origin = RevisionOrigin.app,
    String? createdAt,
  }) async {
    final rel = _validateUserPath(osRelPath);
    return _withPathLock(
      rel,
      () => _writeLocked(
        rel,
        bytes,
        expectedBaseSha256: expectedBaseSha256,
        mustNotExist: mustNotExist,
        origin: origin,
        createdAt: createdAt,
      ),
    );
  }

  @override
  Future<VaultWriteResult> writeString(
    String osRelPath,
    String content, {
    String? expectedBaseSha256,
    bool mustNotExist = false,
    RevisionOrigin origin = RevisionOrigin.app,
    String? createdAt,
  }) => writeBytes(
    osRelPath,
    Uint8List.fromList(utf8.encode(content)),
    expectedBaseSha256: expectedBaseSha256,
    mustNotExist: mustNotExist,
    origin: origin,
    createdAt: createdAt,
  );

  @override
  void saveDraft(FileDraft draft) {
    final rel = _validateUserPath(draft.osRelPath);
    final base = draft.baseSha256;
    if (base != null && !isLowerHexSha256(base)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'baseSha256 must be 64 lowercase hex characters',
      );
    }
    runWriteTx<void>((tx) {
      tx.execute(
        'INSERT INTO file_drafts ($_draftColumns) VALUES (?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(draft_key) DO UPDATE SET file_id = excluded.file_id, '
        'rel_path = excluded.rel_path, body = excluded.body, '
        'base_sha256 = excluded.base_sha256, '
        'created_at = COALESCE(excluded.created_at, file_drafts.created_at), '
        'updated_at = excluded.updated_at',
        <Object?>[
          draft.draftKey,
          draft.fileId,
          rel,
          draft.body,
          base,
          draft.createdAt,
          _iso(draft.updatedAtUtc),
        ],
      );
    });
  }

  @override
  FileDraft? readDraft(String draftKey) {
    final rows = db().select(
      'SELECT $_draftColumns FROM file_drafts WHERE draft_key = ?',
      <Object?>[draftKey],
    );
    return rows.isEmpty ? null : _draftFromRow(rows.first);
  }

  @override
  List<FileDraft> listDrafts() {
    final rows = db().select(
      'SELECT $_draftColumns FROM file_drafts '
      'ORDER BY updated_at ASC, draft_key ASC',
    );
    return rows.map(_draftFromRow).toList(growable: false);
  }

  @override
  void discardDraft(String draftKey) {
    runWriteTx<void>((tx) {
      tx.execute('DELETE FROM file_drafts WHERE draft_key = ?', <Object?>[
        draftKey,
      ]);
    });
  }

  @override
  Future<DraftFlushResult> flushDraft(String draftKey) async {
    while (true) {
      final initial = _requireDraft(draftKey);
      final rel = _validateUserPath(initial.osRelPath);
      final result = await _withPathLock<DraftFlushResult?>(rel, () async {
        // Re-read inside the lock: a concurrent flush may have cleared it,
        // or the user may have typed more while we waited.
        final draft = _requireDraft(draftKey);
        if (_validateUserPath(draft.osRelPath) != rel) {
          return null; // Retargeted meanwhile: retry under the new lock.
        }
        return _flushLocked(draft, rel);
      });
      if (result != null) {
        return result;
      }
    }
  }

  @override
  Future<List<DraftFlushResult>> recoverPendingDrafts() async {
    final results = <DraftFlushResult>[];
    for (final draft in listDrafts()) {
      try {
        results.add(await flushDraft(draft.draftKey));
      } on Exception {
        // Keep the slot for the next start; one bad draft must not block the
        // others (INV-04: nothing is dropped).
      }
    }
    return results;
  }

  // ---------------------------------------------------------------------------
  // Write path.
  // ---------------------------------------------------------------------------

  Future<VaultWriteResult> _writeLocked(
    String rel,
    Uint8List bytes, {
    required String? expectedBaseSha256,
    required bool mustNotExist,
    required RevisionOrigin origin,
    required String? createdAt,
  }) async {
    _assertNoLinks(rel);
    final target = layout.fileOf(rel);
    final kind = VaultFileKind.fromExtension(vaultFileExtension(rel));
    // Snapshot before reading: re-checked right before the rename so an
    // external save in between is never silently replaced.
    final before = FileStat.statSync(target.path);
    final targetType = FileSystemEntity.typeSync(
      target.path,
      followLinks: false,
    );
    final exists = targetType == FileSystemEntityType.file;

    Uint8List? diskBytes;
    String? diskSha;
    if (exists && kind.isTextual) {
      diskBytes = await _readWithRetry(target);
      diskSha = sha256OfBytes(diskBytes);
    } else if (exists && expectedBaseSha256 != null) {
      diskSha = sha256OfFileSync(target);
    }

    if (mustNotExist &&
        (targetType != FileSystemEntityType.notFound ||
            index.activeByCanonicalKeyOf(rel).any((r) => r.osRelPath != rel))) {
      throw _baseMismatch(rel, 'target already exists');
    }
    if (expectedBaseSha256 != null && diskSha != expectedBaseSha256) {
      throw _baseMismatch(rel, 'disk content changed since base');
    }

    final newSha = sha256OfBytes(bytes);
    var record = index.activeByOsRelPath(rel);

    // Never let an app write bury an unrecorded disk version.
    if (diskBytes != null && diskSha != null && diskSha != newSha) {
      record ??= index.insert(
        NewVaultFile(
          osRelPath: rel,
          byteSize: diskBytes.length,
          mtimeMs: _mtimeMsOf(target),
          contentSha256: diskSha,
        ),
      );
      if (history.latestRevision(record.fileId)?.sha256 != diskSha) {
        await history.recordTextVersion(
          fileId: record.fileId,
          bytes: diskBytes,
          origin: RevisionOrigin.external,
          sha256: diskSha,
        );
      }
    }

    try {
      await target.parent.create(recursive: true);
    } on FileSystemException catch (error) {
      throw _ioError(rel, error);
    }

    final ticket = echo.beginSelfWrite(
      rel,
      newSha,
      expectedByteSize: bytes.length,
    );
    final temp = _tempFileFor(target);
    RandomAccessFile? raf;
    try {
      raf = await temp.open(mode: FileMode.writeOnly);
      await raf.writeFrom(bytes);
      await raf.flush();
      await raf.close();
      raf = null;
      final currentType = FileSystemEntity.typeSync(
        target.path,
        followLinks: false,
      );
      final now = FileStat.statSync(target.path);
      if (currentType != targetType ||
          now.type != before.type ||
          now.size != before.size ||
          now.modified != before.modified) {
        throw _baseMismatch(rel, 'target changed during the write');
      }
      await atomicRenameWithRetry(temp, target);
    } catch (error) {
      if (raf != null) {
        try {
          await raf.close();
        } catch (_) {}
      }
      await _bestEffortDelete(temp);
      echo.abortSelfWrite(ticket);
      if (error is BlinkException) {
        rethrow;
      }
      throw _ioError(rel, error);
    }
    echo.commitSelfWrite(ticket);

    final mtimeMs = _mtimeMsOf(target);
    record ??= index.activeByOsRelPath(rel);
    final String fileId;
    if (record == null) {
      fileId = index
          .insert(
            NewVaultFile(
              osRelPath: rel,
              byteSize: bytes.length,
              mtimeMs: mtimeMs,
              contentSha256: newSha,
              createdAt: createdAt,
            ),
          )
          .fileId;
    } else {
      fileId = record.fileId;
      index.updateContent(
        fileId,
        byteSize: bytes.length,
        mtimeMs: mtimeMs,
        contentSha256: newSha,
      );
    }
    if (kind.isTextual) {
      await history.recordTextVersion(
        fileId: fileId,
        bytes: bytes,
        origin: origin,
        sha256: newSha,
      );
    } else {
      history.recordBinaryVersion(
        fileId: fileId,
        sha256: newSha,
        byteSize: bytes.length,
        origin: origin,
      );
    }
    return VaultWriteResult(
      osRelPath: rel,
      sha256: newSha,
      byteSize: bytes.length,
      mtimeMs: mtimeMs,
      fileId: fileId,
    );
  }

  // ---------------------------------------------------------------------------
  // Draft flush.
  // ---------------------------------------------------------------------------

  Future<DraftFlushResult> _flushLocked(FileDraft draft, String rel) async {
    final target = layout.fileOf(rel);
    final type = FileSystemEntity.typeSync(target.path, followLinks: false);
    final exists = type == FileSystemEntityType.file;
    final bodyBytes = Uint8List.fromList(utf8.encode(draft.body));
    final bodySha = sha256OfBytes(bodyBytes);

    final diskSha = exists ? sha256OfBytes(await _readWithRetry(target)) : null;

    if (diskSha == bodySha) {
      final fileId = index.activeByOsRelPath(rel)?.fileId;
      _clearSlot(draft, writtenSha: diskSha, fileId: fileId);
      return DraftFlushResult(
        draftKey: draft.draftKey,
        outcome: DraftFlushOutcome.unchanged,
        writtenOsRelPath: rel,
        fileId: fileId,
        sha256: diskSha,
      );
    }

    final base = draft.baseSha256;
    final baseMatches = base == null
        ? type == FileSystemEntityType.notFound
        : diskSha == base;
    if (baseMatches) {
      try {
        final result = await _writeLocked(
          rel,
          bodyBytes,
          expectedBaseSha256: base,
          mustNotExist: base == null,
          origin: RevisionOrigin.app,
          createdAt: draft.createdAt,
        );
        _clearSlot(draft, writtenSha: result.sha256, fileId: result.fileId);
        return DraftFlushResult(
          draftKey: draft.draftKey,
          outcome: DraftFlushOutcome.written,
          writtenOsRelPath: rel,
          fileId: result.fileId,
          sha256: result.sha256,
        );
      } on BlinkException catch (error) {
        if (error.code != BlinkErrorCode.conflictPreserved) {
          rethrow;
        }
        // Lost a race (or a case twin is indexed): fall through to the
        // conflict copy below; still never overwrite.
      }
    }

    // Disk changed while BLINK was not looking: keep it, save ours beside it.
    final currentBytes = await _readIfFile(target);
    if (currentBytes != null) {
      final currentSha = sha256OfBytes(currentBytes);
      final record =
          index.activeByOsRelPath(rel) ??
          index.insert(
            NewVaultFile(
              osRelPath: rel,
              byteSize: currentBytes.length,
              mtimeMs: _mtimeMsOf(target),
              contentSha256: currentSha,
            ),
          );
      final kind = VaultFileKind.fromExtension(vaultFileExtension(rel));
      if (kind.isTextual) {
        await history.recordTextVersion(
          fileId: record.fileId,
          bytes: currentBytes,
          origin: RevisionOrigin.external,
          sha256: currentSha,
        );
      } else {
        history.recordBinaryVersion(
          fileId: record.fileId,
          sha256: currentSha,
          byteSize: currentBytes.length,
          origin: RevisionOrigin.external,
        );
      }
    }

    final copyRel = _conflictCopyPathFor(rel);
    final result = await _writeLocked(
      copyRel,
      bodyBytes,
      expectedBaseSha256: null,
      mustNotExist: true,
      origin: RevisionOrigin.app,
      createdAt: null,
    );
    _clearSlot(
      draft,
      writtenSha: result.sha256,
      fileId: result.fileId,
      retargetRel: copyRel,
    );
    return DraftFlushResult(
      draftKey: draft.draftKey,
      outcome: DraftFlushOutcome.conflictCopy,
      writtenOsRelPath: copyRel,
      fileId: result.fileId,
      sha256: result.sha256,
    );
  }

  /// Deletes the slot only if it still holds the flushed body; a newer body
  /// typed meanwhile survives, rebased onto [writtenSha]. When the flushed
  /// body went to a conflict copy, the surviving slot follows it
  /// ([retargetRel]) so the next flush updates that copy instead of
  /// producing another one.
  void _clearSlot(
    FileDraft flushed, {
    required String? writtenSha,
    required String? fileId,
    String? retargetRel,
  }) {
    final updatedAt = _iso(flushed.updatedAtUtc);
    final flushedRel = _validateUserPath(flushed.osRelPath);
    runWriteTx<void>((tx) {
      if (writtenSha != null) {
        tx.execute(
          'UPDATE file_drafts SET base_sha256 = ?, rel_path = ?, '
          'file_id = COALESCE(?, file_id) '
          'WHERE draft_key = ? AND rel_path = ? '
          'AND NOT (updated_at = ? AND body = ?)',
          <Object?>[
            writtenSha,
            retargetRel ?? flushedRel,
            fileId,
            flushed.draftKey,
            flushedRel,
            updatedAt,
            flushed.body,
          ],
        );
      }
      tx.execute(
        'DELETE FROM file_drafts WHERE draft_key = ? '
        'AND updated_at = ? AND body = ?',
        <Object?>[flushed.draftKey, updatedAt, flushed.body],
      );
    });
  }

  /// `<stem> (冲突副本 <device> <YYYY-MM-DD HHmm>)<ext>` next to [rel],
  /// deduped against disk siblings and active index rows on [pathKey].
  String _conflictCopyPathFor(String rel) {
    final slash = rel.lastIndexOf('/');
    final parentRel = slash < 0 ? '' : rel.substring(0, slash);
    final name = slash < 0 ? rel : rel.substring(slash + 1);
    final (:stem, :ext) = rules.splitStemAndExt(name);

    final now = clock();
    final local = now.isUtc ? now.toLocal() : now;
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp =
        '${local.year.toString().padLeft(4, '0')}-${two(local.month)}-'
        '${two(local.day)} ${two(local.hour)}${two(local.minute)}';
    final suffix = ' (冲突副本 ${_deviceLabel()} $stamp)$ext';
    var desired = _fitConflictName(stem, suffix);
    if (rules.isWindowsReservedName(desired)) {
      desired = '_$desired';
    }

    String relOf(String n) => parentRel.isEmpty ? n : '$parentRel/$n';
    final siblingKeys = <String>{};
    final dir = Directory(layout.absolutePathOf(parentRel));
    if (dir.existsSync()) {
      for (final entity in dir.listSync(followLinks: false)) {
        siblingKeys.add(pathKey(relOf(p.basename(entity.path))));
      }
    }
    final finalName = dedupe(desired, (candidate) {
      final candidateRel = relOf(candidate);
      return siblingKeys.contains(pathKey(candidateRel)) ||
          index.activeByCanonicalKeyOf(candidateRel).isNotEmpty;
    });
    return _validateUserPath(relOf(finalName));
  }

  /// Truncates [stem] by grapheme clusters with a `~<sha4>` collision guard
  /// so `$stem$suffix` stays within the 180 UTF-8 byte / 180 UTF-16 unit
  /// safe-segment budget (SPK-FV-04 §5.3).
  static String _fitConflictName(String stem, String suffix) {
    final full = '$stem$suffix';
    if (utf8.encode(full).length <= rules.safeSegmentMaxUtf8Bytes &&
        full.length <= rules.safeSegmentMaxUtf16Units) {
      return full;
    }
    final hash4 = sha256OfBytes(utf8.encode(stem)).substring(0, 4);
    final tail = '~$hash4$suffix';
    final maxUtf8 = rules.safeSegmentMaxUtf8Bytes - utf8.encode(tail).length;
    final maxUtf16 = rules.safeSegmentMaxUtf16Units - tail.length;
    if (maxUtf8 <= 0 || maxUtf16 <= 0) {
      return rules.sanitizeFileName(full);
    }
    final buf = StringBuffer();
    var bytes = 0;
    var units = 0;
    for (final cluster in stem.characters) {
      final clusterBytes = utf8.encode(cluster).length;
      if (bytes + clusterBytes > maxUtf8 || units + cluster.length > maxUtf16) {
        break;
      }
      buf.write(cluster);
      bytes += clusterBytes;
      units += cluster.length;
    }
    final prefix = buf.toString().replaceAll(RegExp(r' +$'), '');
    return '$prefix$tail';
  }

  /// Device name cleaned via `sanitizeFileName` and capped to <= 32 UTF-8
  /// bytes / <= 24 grapheme clusters (SPK-FV-04 §5.3).
  String _deviceLabel() {
    final cleaned = rules.sanitizeFileName(deviceName, fallback: 'BLINK');
    final buf = StringBuffer();
    var bytes = 0;
    var clusters = 0;
    for (final cluster in cleaned.characters) {
      if (clusters >= 24) {
        break;
      }
      final clusterBytes = utf8.encode(cluster).length;
      if (bytes + clusterBytes > 32) {
        break;
      }
      buf.write(cluster);
      bytes += clusterBytes;
      clusters += 1;
    }
    final label = buf.toString().trim().replaceAll(RegExp(r'[. ]+$'), '');
    return label.isEmpty ? 'BLINK' : label;
  }

  // ---------------------------------------------------------------------------
  // Helpers.
  // ---------------------------------------------------------------------------

  Future<T> _withPathLock<T>(String rel, Future<T> Function() action) =>
      _pathLock.run(pathKey(rel), action);

  FileDraft _requireDraft(String draftKey) {
    final draft = readDraft(draftKey);
    if (draft == null) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Draft slot not found',
      );
    }
    return draft;
  }

  String _validateUserPath(String osRelPath) {
    final segments = osRelPath
        .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final rel = segments.join('/');
    if (segments.isEmpty ||
        segments.any((s) => s == '.' || s == '..') ||
        FileVaultLayout.isReservedRootEntry(rel) ||
        FileVaultLayout.isBlinkTempName(segments.last) ||
        segments.any(_isUnwritableSegment)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Path is reserved or invalid for user files',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(code: 'write_path_refused', message: osRelPath),
        ],
      );
    }
    return rel;
  }

  /// Segments the OS would reject or misinterpret (NTFS streams via `:`,
  /// device names, trailing dot/space), refused up front instead of failing
  /// later as a retryable I/O error. POSIX only forbids NUL.
  static bool _isUnwritableSegment(String segment) {
    if (segment.contains('\u0000')) {
      return true;
    }
    if (!Platform.isWindows) {
      return false;
    }
    for (final unit in segment.codeUnits) {
      if (unit < 0x20 || '<>:"|?*'.codeUnits.contains(unit)) {
        return true;
      }
    }
    if (segment.endsWith('.') || segment.endsWith(' ')) {
      return true;
    }
    return rules.isWindowsReservedName(segment);
  }

  /// Refuses a target that is a link, or whose parent folders inside the
  /// vault are links / junctions (writes never leave the vault folder).
  void _assertNoLinks(String rel) {
    final segments = rel.split('/');
    var current = '';
    for (final segment in segments) {
      current = current.isEmpty ? segment : '$current/$segment';
      if (FileSystemEntity.isLinkSync(layout.absolutePathOf(current))) {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message: 'Path goes through a symbolic link or junction',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(code: 'write_path_through_link', message: current),
          ],
        );
      }
    }
  }

  /// Same-directory temp file; short hashed name for long bases (SPK-FV-04).
  static File _tempFileFor(File target) {
    final base = p.basename(target.path);
    final dir = target.parent.path;
    final tooLong =
        utf8.encode(base).length > rules.safeSegmentMaxUtf8Bytes ||
        base.length > rules.safeSegmentMaxUtf16Units;
    if (tooLong) {
      final hash = sha256OfBytes(utf8.encode(base)).substring(0, 12);
      final nonce = _nonceRng
          .nextInt(0x7FFFFFFF)
          .toRadixString(16)
          .padLeft(8, '0');
      return File(
        p.join(dir, '.$hash.$nonce${FileVaultLayout.tempFileSuffix}'),
      );
    }
    final micros = DateTime.now().toUtc().microsecondsSinceEpoch;
    final nonce = _nonceRng.nextInt(0xFFFF).toRadixString(16).padLeft(4, '0');
    return File(
      p.join(dir, '.$base.$micros.$nonce${FileVaultLayout.tempFileSuffix}'),
    );
  }

  /// Reads with the Windows sharing-violation backoff from SPK-FV-01.
  static Future<Uint8List> _readWithRetry(File file) async {
    const delays = <int>[200, 1000, 3000];
    for (var attempt = 0; ; attempt++) {
      try {
        return await file.readAsBytes();
      } on FileSystemException catch (error) {
        final code = error.osError?.errorCode;
        final transient = code == 5 || code == 32 || code == 33;
        if (!transient || attempt >= delays.length) {
          throw BlinkException(
            code: BlinkErrorCode.ioError,
            message: 'Could not read ${p.basename(file.path)}: $error',
            retryable: true,
            cause: error,
          );
        }
        await Future<void>.delayed(Duration(milliseconds: delays[attempt]));
      }
    }
  }

  static Future<Uint8List?> _readIfFile(File file) async {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    return _readWithRetry(file);
  }

  static int _mtimeMsOf(File file) =>
      file.statSync().modified.toUtc().millisecondsSinceEpoch;

  static Future<void> _bestEffortDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  static BlinkException _baseMismatch(String rel, String detail) =>
      BlinkException(
        code: BlinkErrorCode.conflictPreserved,
        message: 'Write refused: $detail',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.draftBaseMismatch,
            message: detail,
            path: rel,
          ),
        ],
      );

  static BlinkException _ioError(String rel, Object error) => BlinkException(
    code: BlinkErrorCode.ioError,
    message: 'Atomic write failed for ${p.basename(rel)}: $error',
    retryable: true,
    cause: error,
  );

  static String _iso(DateTime time) => time.toUtc().toIso8601String();

  static FileDraft _draftFromRow(Row row) => FileDraft(
    draftKey: row['draft_key'] as String,
    fileId: row['file_id'] as String?,
    osRelPath: row['rel_path'] as String,
    body: row['body'] as String,
    baseSha256: row['base_sha256'] as String?,
    createdAt: row['created_at'] as String?,
    updatedAtUtc: DateTime.parse(row['updated_at'] as String).toUtc(),
  );
}
