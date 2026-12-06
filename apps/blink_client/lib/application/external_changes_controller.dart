import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';

import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/path_utils.dart';

// =============================================================================
// Line-level Text Diff Engine (pure Dart, bounded memory & latency)
// =============================================================================

/// Classification of one line inside a [TextLineDiffResult].
enum TextDiffLineKind { context, added, removed }

/// Single line entry in a line-level text diff.
@immutable
class TextDiffLine {
  const TextDiffLine({
    required this.kind,
    required this.text,
    this.oldLineNumber,
    this.newLineNumber,
  });

  final TextDiffLineKind kind;
  final String text;
  final int? oldLineNumber;
  final int? newLineNumber;
}

/// Result of computing a line-level diff between two UTF-8 text snapshots.
@immutable
class TextLineDiffResult {
  const TextLineDiffResult({
    required this.lines,
    required this.addedCount,
    required this.removedCount,
    this.truncated = false,
  });

  final List<TextDiffLine> lines;
  final int addedCount;
  final int removedCount;
  final bool truncated;

  bool get hasChanges => addedCount > 0 || removedCount > 0;
}

/// Computes a deterministic line-level diff between [before] and [after].
///
/// Trims common prefix/suffix in O(N) first and runs an exact LCS DP on the
/// changed window up to [maxMatrixCells], gracefully falling back to a bounded
/// preview for massive edits so the UI isolate never stalls.
TextLineDiffResult computeLineDiff(
  String before,
  String after, {
  int maxMatrixCells = 250000,
  int fallbackMaxLinesPerSide = 200,
}) {
  final oldLines = _splitLines(before);
  final newLines = _splitLines(after);

  if (oldLines.isEmpty && newLines.isEmpty) {
    return const TextLineDiffResult(
      lines: <TextDiffLine>[],
      addedCount: 0,
      removedCount: 0,
    );
  }

  var prefix = 0;
  final minLen = oldLines.length < newLines.length
      ? oldLines.length
      : newLines.length;
  while (prefix < minLen && oldLines[prefix] == newLines[prefix]) {
    prefix++;
  }

  var suffix = 0;
  while (suffix < minLen - prefix &&
      oldLines[oldLines.length - 1 - suffix] ==
          newLines[newLines.length - 1 - suffix]) {
    suffix++;
  }

  final out = <TextDiffLine>[];
  for (var i = 0; i < prefix; i++) {
    out.add(
      TextDiffLine(
        kind: TextDiffLineKind.context,
        text: oldLines[i],
        oldLineNumber: i + 1,
        newLineNumber: i + 1,
      ),
    );
  }

  final oldMidStart = prefix;
  final oldMidEnd = oldLines.length - suffix;
  final newMidStart = prefix;
  final newMidEnd = newLines.length - suffix;
  final m = oldMidEnd - oldMidStart;
  final n = newMidEnd - newMidStart;

  var added = 0;
  var removed = 0;
  var truncated = false;

  if (m == 0 && n == 0) {
    // Identical content.
  } else if (m == 0) {
    for (var j = 0; j < n; j++) {
      out.add(
        TextDiffLine(
          kind: TextDiffLineKind.added,
          text: newLines[newMidStart + j],
          newLineNumber: newMidStart + j + 1,
        ),
      );
      added++;
    }
  } else if (n == 0) {
    for (var i = 0; i < m; i++) {
      out.add(
        TextDiffLine(
          kind: TextDiffLineKind.removed,
          text: oldLines[oldMidStart + i],
          oldLineNumber: oldMidStart + i + 1,
        ),
      );
      removed++;
    }
  } else if (m * n <= maxMatrixCells) {
    final cols = n + 1;
    final dp = Int32List((m + 1) * cols);
    for (var i = m - 1; i >= 0; i--) {
      final rowOffset = i * cols;
      final nextRowOffset = (i + 1) * cols;
      final oldLine = oldLines[oldMidStart + i];
      for (var j = n - 1; j >= 0; j--) {
        if (oldLine == newLines[newMidStart + j]) {
          dp[rowOffset + j] = dp[nextRowOffset + j + 1] + 1;
        } else {
          final down = dp[nextRowOffset + j];
          final right = dp[rowOffset + j + 1];
          dp[rowOffset + j] = down >= right ? down : right;
        }
      }
    }

    var i = 0;
    var j = 0;
    while (i < m && j < n) {
      if (oldLines[oldMidStart + i] == newLines[newMidStart + j]) {
        out.add(
          TextDiffLine(
            kind: TextDiffLineKind.context,
            text: oldLines[oldMidStart + i],
            oldLineNumber: oldMidStart + i + 1,
            newLineNumber: newMidStart + j + 1,
          ),
        );
        i++;
        j++;
      } else if (dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)]) {
        out.add(
          TextDiffLine(
            kind: TextDiffLineKind.removed,
            text: oldLines[oldMidStart + i],
            oldLineNumber: oldMidStart + i + 1,
          ),
        );
        removed++;
        i++;
      } else {
        out.add(
          TextDiffLine(
            kind: TextDiffLineKind.added,
            text: newLines[newMidStart + j],
            newLineNumber: newMidStart + j + 1,
          ),
        );
        added++;
        j++;
      }
    }
    while (i < m) {
      out.add(
        TextDiffLine(
          kind: TextDiffLineKind.removed,
          text: oldLines[oldMidStart + i],
          oldLineNumber: oldMidStart + i + 1,
        ),
      );
      removed++;
      i++;
    }
    while (j < n) {
      out.add(
        TextDiffLine(
          kind: TextDiffLineKind.added,
          text: newLines[newMidStart + j],
          newLineNumber: newMidStart + j + 1,
        ),
      );
      added++;
      j++;
    }
  } else {
    truncated = true;
    final shownOld = m < fallbackMaxLinesPerSide ? m : fallbackMaxLinesPerSide;
    final shownNew = n < fallbackMaxLinesPerSide ? n : fallbackMaxLinesPerSide;
    for (var i = 0; i < shownOld; i++) {
      out.add(
        TextDiffLine(
          kind: TextDiffLineKind.removed,
          text: oldLines[oldMidStart + i],
          oldLineNumber: oldMidStart + i + 1,
        ),
      );
    }
    for (var j = 0; j < shownNew; j++) {
      out.add(
        TextDiffLine(
          kind: TextDiffLineKind.added,
          text: newLines[newMidStart + j],
          newLineNumber: newMidStart + j + 1,
        ),
      );
    }
    removed = m;
    added = n;
  }

  for (var s = 0; s < suffix; s++) {
    final oldIdx = oldMidEnd + s;
    final newIdx = newMidEnd + s;
    out.add(
      TextDiffLine(
        kind: TextDiffLineKind.context,
        text: oldLines[oldIdx],
        oldLineNumber: oldIdx + 1,
        newLineNumber: newIdx + 1,
      ),
    );
  }

  return TextLineDiffResult(
    lines: List<TextDiffLine>.unmodifiable(out),
    addedCount: added,
    removedCount: removed,
    truncated: truncated,
  );
}

List<String> _splitLines(String text) {
  if (text.isEmpty) {
    return const <String>[];
  }
  final normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final parts = normalized.split('\n');
  if (parts.isNotEmpty && parts.last.isEmpty) {
    parts.removeLast();
  }
  return parts;
}

// =============================================================================
// History Storage Maintenance Service (.blink/history/ size & safe cleanup)
// =============================================================================

/// Storage footprint summary of `.blink/history/` + `file_revisions`.
@immutable
class HistoryStorageStats {
  const HistoryStorageStats({
    required this.totalBytes,
    required this.blobCount,
    required this.revisionCount,
  });

  static const HistoryStorageStats empty = HistoryStorageStats(
    totalBytes: 0,
    blobCount: 0,
    revisionCount: 0,
  );

  final int totalBytes;
  final int blobCount;
  final int revisionCount;
}

/// Outcome of cleaning up historical revisions older than N days.
@immutable
class HistoryCleanupResult {
  const HistoryCleanupResult({
    required this.deletedRevisions,
    required this.deletedBlobs,
    required this.reclaimedBytes,
    required this.remainingStats,
  });

  final int deletedRevisions;
  final int deletedBlobs;
  final int reclaimedBytes;
  final HistoryStorageStats remainingStats;
}

/// Inspects `.blink/history/` disk usage and safely prunes revisions older than
/// N days while ALWAYS retaining the latest history revision of every file
/// (`docs/design/file-vault.md` §6, `docs/ui.md` §4.5).
abstract final class VaultHistoryMaintenanceService {
  /// Walks `.blink/history/` without following symlinks and counts rows in
  /// `file_revisions`.
  static HistoryStorageStats inspect(FileVault vault) {
    if (!vault.isOpen) {
      return HistoryStorageStats.empty;
    }
    var totalBytes = 0;
    var blobCount = 0;
    final historyDir = vault.layout.historyDir;
    if (historyDir.existsSync()) {
      for (final entity in historyDir.listSync(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is Link || entity is! File) {
          continue;
        }
        final name = pathBasename(entity.path);
        if (FileVaultLayout.isBlinkTempName(name)) {
          continue;
        }
        try {
          totalBytes += entity.lengthSync();
          blobCount++;
        } on FileSystemException {
          // Ignore transient disappearance.
        }
      }
    }
    var revisionCount = 0;
    try {
      final rows = vault.mainDatabase.select(
        'SELECT COUNT(*) AS c FROM file_revisions',
      );
      if (rows.isNotEmpty) {
        revisionCount = rows.first['c'] as int;
      }
    } catch (_) {}
    return HistoryStorageStats(
      totalBytes: totalBytes,
      blobCount: blobCount,
      revisionCount: revisionCount,
    );
  }

  /// Deletes `file_revisions` rows strictly older than [olderThanDays] while
  /// NEVER deleting any file's latest revision, then garbage-collects any
  /// unreferenced content-addressed blobs under `.blink/history/`.
  static Future<HistoryCleanupResult> cleanupOlderThanDays(
    FileVault vault, {
    required int olderThanDays,
    DateTime? nowUtc,
  }) async {
    if (!vault.isOpen) {
      return const HistoryCleanupResult(
        deletedRevisions: 0,
        deletedBlobs: 0,
        reclaimedBytes: 0,
        remainingStats: HistoryStorageStats.empty,
      );
    }
    final safeDays = olderThanDays < 0 ? 0 : olderThanDays;
    final now = (nowUtc ?? DateTime.now()).toUtc();
    final cutoffUtc = now.subtract(Duration(days: safeDays));

    var deletedRevisions = 0;

    vault.writeTransaction<void>((tx) {
      final latestRows = tx.select(
        'SELECT file_id, MAX(revision_id) AS latest_id '
        'FROM file_revisions GROUP BY file_id',
      );
      final latestByFile = <String, int>{
        for (final row in latestRows)
          row['file_id'] as String: row['latest_id'] as int,
      };

      final allRows = tx.select(
        'SELECT revision_id, file_id, seen_at FROM file_revisions',
      );
      final idsToDelete = <int>[];
      for (final row in allRows) {
        final revId = row['revision_id'] as int;
        final fileId = row['file_id'] as String;
        if (latestByFile[fileId] == revId) {
          // Hard invariant: ALWAYS preserve each file's latest revision.
          continue;
        }
        final seenRaw = row['seen_at'] as String;
        final seenAt = DateTime.tryParse(seenRaw)?.toUtc();
        if (seenAt != null && seenAt.isBefore(cutoffUtc)) {
          idsToDelete.add(revId);
        }
      }

      const chunkSize = 200;
      for (var i = 0; i < idsToDelete.length; i += chunkSize) {
        final end = i + chunkSize < idsToDelete.length
            ? i + chunkSize
            : idsToDelete.length;
        final chunk = idsToDelete.sublist(i, end);
        final placeholders = List<String>.filled(chunk.length, '?').join(', ');
        tx.execute(
          'DELETE FROM file_revisions WHERE revision_id IN ($placeholders)',
          chunk,
        );
      }
      deletedRevisions = idsToDelete.length;
    });

    // Sweep unreferenced history blobs synchronously (zero `await` yields
    // between live DB reference check and `deleteSync`) so concurrent writes
    // can never have a freshly recorded history blob deleted mid-sweep.
    var deletedBlobs = 0;
    var reclaimedBytes = 0;
    final historyDir = vault.layout.historyDir;
    if (historyDir.existsSync()) {
      for (final bucket in historyDir.listSync(followLinks: false)) {
        if (bucket is Link) {
          continue;
        }
        if (bucket is File) {
          final name = pathBasename(bucket.path);
          if (isLowerHexSha256(name) && !_isShaReferenced(vault, name)) {
            try {
              final len = bucket.lengthSync();
              bucket.deleteSync();
              deletedBlobs++;
              reclaimedBytes += len;
            } on FileSystemException {
              // Ignore locked/missing blob.
            }
          }
          continue;
        }
        if (bucket is Directory) {
          var remainingInBucket = 0;
          for (final entry in bucket.listSync(followLinks: false)) {
            if (entry is Link || entry is! File) {
              remainingInBucket++;
              continue;
            }
            final name = pathBasename(entry.path);
            if (!isLowerHexSha256(name) || _isShaReferenced(vault, name)) {
              remainingInBucket++;
              continue;
            }
            try {
              final len = entry.lengthSync();
              entry.deleteSync();
              deletedBlobs++;
              reclaimedBytes += len;
            } on FileSystemException {
              remainingInBucket++;
            }
          }
          if (remainingInBucket == 0) {
            try {
              if (bucket.listSync(followLinks: false).isEmpty) {
                bucket.deleteSync();
              }
            } on FileSystemException {
              // Non-fatal if bucket was concurrently reused.
            }
          }
        }
      }
    }

    return HistoryCleanupResult(
      deletedRevisions: deletedRevisions,
      deletedBlobs: deletedBlobs,
      reclaimedBytes: reclaimedBytes,
      remainingStats: inspect(vault),
    );
  }

  static bool _isShaReferenced(FileVault vault, String sha256) {
    final rows = vault.mainDatabase.select(
      'SELECT 1 FROM file_revisions '
      'WHERE sha256 = ? AND has_content = 1 LIMIT 1',
      <Object?>[sha256],
    );
    return rows.isNotEmpty;
  }

  /// Restores [revision] of [file] by atomically writing its historical bytes
  /// back to disk as a brand-new revision (append-only; NEVER deletes any
  /// existing revision or history blob).
  static Future<VaultFileRecord?> restoreRevision({
    required FileVault vault,
    required VaultFileRecord file,
    required FileRevision revision,
    FileWorkspaceController? fileWorkspace,
  }) async {
    if (!vault.isOpen || !revision.hasContent) {
      return null;
    }
    final bytes = await vault.history.readContent(revision.sha256);
    if (bytes == null) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: '该历史版本的正文内容已缺失或校验失败，无法恢复。',
      );
    }
    final latestRecord = vault.index.byId(file.fileId) ?? file;
    final targetPath = latestRecord.osRelPath;
    final wasDeleted = latestRecord.isDeleted;

    if (wasDeleted && vault.index.activeByOsRelPath(targetPath) == null) {
      vault.index.restore(latestRecord.fileId, targetPath);
    }

    try {
      final written = await vault.writer.writeBytes(
        targetPath,
        bytes,
        origin: RevisionOrigin.app,
      );
      final targetFileId = written.fileId ?? latestRecord.fileId;
      vault.writer.discardDraft('file:$targetFileId');
      await vault.derivations.deriveFile(targetFileId);
      await fileWorkspace?.refreshAll();
      return vault.index.byId(targetFileId);
    } catch (_) {
      if (wasDeleted) {
        try {
          vault.index.markDeleted(latestRecord.fileId);
        } catch (_) {}
      }
      rethrow;
    }
  }
}

// =============================================================================
// External Changes Review Controller (`docs/design/file-vault.md` §6, §8)
// =============================================================================

/// Category of an external file system change surfaced in the review panel.
enum ExternalChangeKind { added, modified, moved, deleted }

/// Single unread external file change detected by watcher or scan reconciliation.
@immutable
class ExternalFileChangeItem {
  const ExternalFileChangeItem({
    required this.id,
    required this.fileId,
    required this.kind,
    required this.osRelPath,
    required this.detectedAtUtc,
    required this.isTextual,
    this.previousOsRelPath,
    this.beforeSha256,
    this.afterSha256,
    this.moveLinkNotice,
    this.folderNoteMismatch,
  });

  final String id;
  final String fileId;
  final ExternalChangeKind kind;
  final String osRelPath;
  final DateTime detectedAtUtc;
  final bool isTextual;
  final String? previousOsRelPath;
  final String? beforeSha256;
  final String? afterSha256;
  final ExternalMoveLinkNotice? moveLinkNotice;
  final ExternalFolderNoteMismatch? folderNoteMismatch;

  ExternalFileChangeItem copyWith({
    ExternalChangeKind? kind,
    String? osRelPath,
    DateTime? detectedAtUtc,
    bool? isTextual,
    String? previousOsRelPath,
    String? beforeSha256,
    String? afterSha256,
    ExternalMoveLinkNotice? moveLinkNotice,
    ExternalFolderNoteMismatch? folderNoteMismatch,
    bool clearFolderNoteMismatch = false,
  }) => ExternalFileChangeItem(
    id: id,
    fileId: fileId,
    kind: kind ?? this.kind,
    osRelPath: osRelPath ?? this.osRelPath,
    detectedAtUtc: detectedAtUtc ?? this.detectedAtUtc,
    isTextual: isTextual ?? this.isTextual,
    previousOsRelPath: previousOsRelPath ?? this.previousOsRelPath,
    beforeSha256: beforeSha256 ?? this.beforeSha256,
    afterSha256: afterSha256 ?? this.afterSha256,
    moveLinkNotice: moveLinkNotice ?? this.moveLinkNotice,
    folderNoteMismatch: clearFolderNoteMismatch
        ? null
        : (folderNoteMismatch ?? this.folderNoteMismatch),
  );
}

/// Preview payload loaded for one [ExternalFileChangeItem].
@immutable
class ExternalChangeDiffPreview {
  const ExternalChangeDiffPreview({
    required this.item,
    required this.isTextual,
    this.beforeText,
    this.afterText,
    this.diff,
    this.summaryMessage,
  });

  final ExternalFileChangeItem item;
  final bool isTextual;
  final String? beforeText;
  final String? afterText;
  final TextLineDiffResult? diff;
  final String? summaryMessage;
}

/// One pending bulk external delete batch (`> 20` files or `> 10%` of vault)
/// awaiting explicit user confirmation or restoration.
@immutable
class PendingBulkDeleteBatch {
  const PendingBulkDeleteBatch({
    required this.batchId,
    required this.items,
    required this.detectedAtUtc,
  });

  final String batchId;
  final List<PendingExternalDelete> items;
  final DateTime detectedAtUtc;
}

/// Enriched view item for a pending sticky-privacy downgrade review event
/// (`privacy_review_events`, `docs/design/file-vault.md` §8).
@immutable
class ExternalPrivacyReviewItem {
  const ExternalPrivacyReviewItem({
    required this.event,
    required this.privacyState,
    required this.isInPrivateFolder,
    required this.isReferencedByPrivateNote,
    this.file,
  });

  final PrivacyReviewEvent event;
  final VaultFileRecord? file;
  final FilePrivacyState privacyState;
  final bool isInPrivateFolder;
  final bool isReferencedByPrivateNote;

  bool get isMarkdown => file?.kind == VaultFileKind.markdown;
  String get displayPath => file?.osRelPath ?? event.fileId;
}

/// Summary returned by batch undo of unread external file changes.
@immutable
class ExternalBatchUndoSummary {
  const ExternalBatchUndoSummary({
    required this.succeededCount,
    required this.failedCount,
    required this.errors,
  });

  final int succeededCount;
  final int failedCount;
  final List<String> errors;
}

/// Summary returned when restoring textual files in a pending bulk delete batch.
@immutable
class BulkDeleteRestoreSummary {
  const BulkDeleteRestoreSummary({
    required this.restoredCount,
    required this.unrecoverableCount,
  });

  final int restoredCount;
  final int unrecoverableCount;
}

/// Coordinates unread external file changes, pending bulk external deletions,
/// and sticky-privacy downgrade review items for a format 2 [FileVault].
class BlinkExternalChangesController extends ChangeNotifier {
  BlinkExternalChangesController({
    this.onUnreadCountChanged,
    this.onRefreshWorkspace,
    this.onBanner,
  });

  final ValueChanged<int>? onUnreadCountChanged;
  final Future<void> Function()? onRefreshWorkspace;
  final void Function(String message, {bool isError})? onBanner;

  FileVault? _vault;
  FileWorkspaceController? _fileWorkspace;
  StreamSubscription<ScanReport>? _reconcileSub;
  StreamSubscription<DerivationReport>? _derivationSub;
  StreamSubscription<ExternalMoveLinkNotice>? _moveNoticeSub;
  StreamSubscription<ExternalFolderNoteMismatch>? _folderNoteMismatchSub;

  final List<ExternalFileChangeItem> _fileChanges = <ExternalFileChangeItem>[];
  List<PendingBulkDeleteBatch> _bulkDeleteBatches =
      const <PendingBulkDeleteBatch>[];
  List<ExternalPrivacyReviewItem> _privacyReviews =
      const <ExternalPrivacyReviewItem>[];

  int _highWaterRevisionId = 0;
  int _changeSeq = 0;
  int _selfActionDepth = 0;
  bool _isBusy = false;
  bool _isDisposed = false;
  final Map<String, _KnownFileSnapshot> _knownActiveFiles =
      <String, _KnownFileSnapshot>{};
  final Map<String, String> _knownInAppMovedTargets = <String, String>{};

  void _onHostFileWorkspaceChanged() {
    final moved = _fileWorkspace?.lastMoveUndoHandle?.movedFiles;
    if (moved == null || moved.isEmpty) {
      return;
    }
    for (final m in moved) {
      _knownInAppMovedTargets[m.fileId] = m.newOsRelPath;
    }
  }

  FileVault? get vault => _vault;
  bool get hasOpenVault => _vault != null && _vault!.isOpen;
  bool get isBusy => _isBusy;

  List<ExternalFileChangeItem> get fileChanges =>
      List<ExternalFileChangeItem>.unmodifiable(_fileChanges);

  List<PendingBulkDeleteBatch> get bulkDeleteBatches => _bulkDeleteBatches;

  List<ExternalPrivacyReviewItem> get privacyReviews => _privacyReviews;

  int get pendingBulkDeleteFileCount {
    var total = 0;
    for (final batch in _bulkDeleteBatches) {
      total += batch.items.length;
    }
    return total;
  }

  /// Total unread count surfaced on the File Explorer top amber badge
  /// (`外部改动 N`).
  int get unreadCount =>
      _fileChanges.length + pendingBulkDeleteFileCount + _privacyReviews.length;

  /// Binds this controller to a live format 2 [FileVault] (or detaches on null).
  Future<void> bindVault(
    FileVault? vault, {
    FileWorkspaceController? fileWorkspace,
  }) async {
    await _reconcileSub?.cancel();
    await _derivationSub?.cancel();
    await _moveNoticeSub?.cancel();
    await _folderNoteMismatchSub?.cancel();
    _reconcileSub = null;
    _derivationSub = null;
    _moveNoticeSub = null;
    _folderNoteMismatchSub = null;
    _fileWorkspace?.removeListener(_onHostFileWorkspaceChanged);

    _vault = vault;
    _fileWorkspace = fileWorkspace;
    _fileWorkspace?.addListener(_onHostFileWorkspaceChanged);
    _fileChanges.clear();
    _bulkDeleteBatches = const <PendingBulkDeleteBatch>[];
    _privacyReviews = const <ExternalPrivacyReviewItem>[];
    _knownActiveFiles.clear();
    _knownInAppMovedTargets.clear();
    _highWaterRevisionId = 0;

    if (vault == null || !vault.isOpen) {
      _emitUnreadAndNotify();
      return;
    }

    _snapshotVaultBaseline(vault);
    _refreshPersistentQueues(vault);

    _reconcileSub = vault.reconcileReports.listen(
      (report) => ingestScanReport(report),
      onError: (_) {},
    );
    _derivationSub = vault.derivationReports.listen(
      (report) => _onDerivationReport(report),
      onError: (_) {},
    );
    _moveNoticeSub = vault.externalMoveNotices.listen(
      _attachMoveLinkNotice,
      onError: (_) {},
    );
    _folderNoteMismatchSub = vault.externalFolderNoteMismatches.listen(
      _attachFolderNoteMismatch,
      onError: (_) {},
    );

    _emitUnreadAndNotify();
  }

  /// Runs a full disk scan + derivation pass and ingests any detected external
  /// changes immediately.
  Future<ScanReport?> scanNow() async {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return null;
    }
    _isBusy = true;
    _safeNotify();
    try {
      final result = await active.scanAndDerive();
      ingestScanReport(result.scan);
      for (final notice in result.derivation.externalMoveNotices) {
        _attachMoveLinkNotice(notice);
      }
      for (final mismatch in result.derivation.externalFolderNoteMismatches) {
        _attachFolderNoteMismatch(mismatch);
      }
      await _refreshHostWorkspace();
      return result.scan;
    } finally {
      _isBusy = false;
      _emitUnreadAndNotify();
    }
  }

  /// Refreshes persistent queues (`pending_external_deletes`,
  /// `privacy_review_events`) and syncs unseen external revisions from DB.
  void refreshFromVault() {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return;
    }
    _syncUnseenExternalChangesFromDb(active);
    _refreshPersistentQueues(active);
    _emitUnreadAndNotify();
  }

  /// Records external changes reported by a scanner pass ([ScanReport]).
  void ingestScanReport(ScanReport report) {
    final active = _vault;
    if (active == null ||
        !active.isOpen ||
        _isDisposed ||
        report.vaultUnavailable ||
        _selfActionDepth > 0) {
      return;
    }
    final nowUtc = DateTime.now().toUtc();

    for (final fileId in report.addedFileIds) {
      final record = active.index.byId(fileId);
      if (record == null ||
          active.privacy.isPrivateMarkerPath(record.osRelPath)) {
        continue;
      }
      final latest = active.history.latestRevision(fileId);
      _upsertFileChange(
        fileId: fileId,
        kind: ExternalChangeKind.added,
        osRelPath: record.osRelPath,
        afterSha256: latest?.sha256 ?? record.contentSha256,
        isTextual: record.kind.isTextual,
        detectedAtUtc: nowUtc,
      );
    }

    for (final fileId in report.modifiedFileIds) {
      final record = active.index.byId(fileId);
      if (record == null ||
          active.privacy.isPrivateMarkerPath(record.osRelPath)) {
        continue;
      }
      final revs = active.history.listRevisions(fileId);
      final afterSha = revs.isNotEmpty
          ? revs.first.sha256
          : record.contentSha256;
      final beforeSha = revs.length >= 2
          ? revs[1].sha256
          : _knownActiveFiles[fileId]?.contentSha256;
      _upsertFileChange(
        fileId: fileId,
        kind: ExternalChangeKind.modified,
        osRelPath: record.osRelPath,
        beforeSha256: beforeSha,
        afterSha256: afterSha,
        isTextual: record.kind.isTextual,
        detectedAtUtc: nowUtc,
      );
    }

    for (final move in report.movedFiles) {
      if (active.privacy.isPrivateMarkerPath(move.fromOsRelPath) ||
          active.privacy.isPrivateMarkerPath(move.toOsRelPath)) {
        continue;
      }
      final record = active.index.byId(move.fileId);
      _upsertFileChange(
        fileId: move.fileId,
        kind: ExternalChangeKind.moved,
        osRelPath: move.toOsRelPath,
        previousOsRelPath: move.fromOsRelPath,
        afterSha256: record?.contentSha256,
        isTextual:
            record?.kind.isTextual ??
            VaultFileKind.fromExtension(vaultFileExtension(move.toOsRelPath))
                .isTextual,
        detectedAtUtc: nowUtc,
      );
    }

    for (final fileId in report.deletedFileIds) {
      final record = active.index.byId(fileId);
      if (record == null ||
          active.privacy.isPrivateMarkerPath(record.osRelPath)) {
        continue;
      }
      if (_isLiveTrashFile(active, fileId)) {
        continue;
      }
      final revs = active.history.listRevisions(fileId);
      final textualRev = revs.where((r) => r.hasContent).firstOrNull;
      final beforeSha =
          textualRev?.sha256 ??
          revs.firstOrNull?.sha256 ??
          record.contentSha256 ??
          _knownActiveFiles[fileId]?.contentSha256;
      _upsertFileChange(
        fileId: fileId,
        kind: ExternalChangeKind.deleted,
        osRelPath: record.osRelPath,
        beforeSha256: beforeSha,
        isTextual: record.kind.isTextual,
        detectedAtUtc: nowUtc,
      );
    }

    _snapshotVaultBaseline(active);
    _refreshPersistentQueues(active);
    _emitUnreadAndNotify();
  }

  /// Loads line-level text diff (or non-text metadata summary) for [item].
  Future<ExternalChangeDiffPreview> loadDiffPreview(
    ExternalFileChangeItem item,
  ) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return ExternalChangeDiffPreview(
        item: item,
        isTextual: item.isTextual,
        summaryMessage: '数据文件夹未打开，无法加载差异。',
      );
    }

    if (item.kind == ExternalChangeKind.moved) {
      final notice = item.moveLinkNotice;
      final linkHint = notice != null && notice.totalAffectedCount > 0
          ? '（检测到 ${notice.totalAffectedCount} 处笔记链接可能受影响）'
          : '';
      final mismatch = item.folderNoteMismatch;
      final mismatchHint = mismatch != null
          ? '\n检测到原文件夹笔记与新文件夹不同名，可点击“同步改名文件夹笔记”同步改名为：${mismatch.suggestedOsRelPath}'
          : '';
      return ExternalChangeDiffPreview(
        item: item,
        isTextual: false,
        summaryMessage:
            '路径已由外部更改：${item.previousOsRelPath ?? ''} → ${item.osRelPath}$linkHint$mismatchHint',
      );
    }

    if (!item.isTextual) {
      final actionLabel = switch (item.kind) {
        ExternalChangeKind.added => '外部新建的非文本文件（撤销将移入回收站）。',
        ExternalChangeKind.modified => '非文本文件仅记录指纹与大小，不提供行级文本差异。',
        ExternalChangeKind.deleted =>
          '非文本文件被外部删除，本机不保留二进制历史副本；若已在其他设备同步，可从对方回收站找回。',
        ExternalChangeKind.moved => '',
      };
      return ExternalChangeDiffPreview(
        item: item,
        isTextual: false,
        summaryMessage: actionLabel,
      );
    }

    final beforeText = await _readHistoryText(active, item.beforeSha256);
    String? afterText;
    if (item.kind != ExternalChangeKind.deleted) {
      afterText = await _readHistoryText(active, item.afterSha256);
      if (afterText == null) {
        final currentRecord = active.index.byId(item.fileId);
        final diskFile = active.layout.fileOf(
          currentRecord?.osRelPath ?? item.osRelPath,
        );
        if (diskFile.existsSync()) {
          try {
            afterText = await diskFile.readAsString();
          } catch (_) {}
        }
      }
    }

    final effectiveBefore = item.kind == ExternalChangeKind.added
        ? ''
        : (beforeText ?? '');
    final effectiveAfter = item.kind == ExternalChangeKind.deleted
        ? ''
        : (afterText ?? '');

    if (item.kind == ExternalChangeKind.deleted && beforeText == null) {
      return ExternalChangeDiffPreview(
        item: item,
        isTextual: true,
        summaryMessage: '未在版本历史中找到该文件的文本快照。',
      );
    }

    return ExternalChangeDiffPreview(
      item: item,
      isTextual: true,
      beforeText: effectiveBefore,
      afterText: effectiveAfter,
      diff: computeLineDiff(effectiveBefore, effectiveAfter),
    );
  }

  /// Undoes one external file change:
  /// - `modified`: restores previous history version atomically (writes new rev)
  /// - `deleted`: restores textual file from `HistoryStore` (revives `file_id`)
  /// - `added`: moves externally created file into `.blink/trash/`
  /// - `moved`: moves file back to its previous path
  Future<bool> undoChange(ExternalFileChangeItem item) async {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return false;
    }
    _selfActionDepth++;
    try {
      switch (item.kind) {
        case ExternalChangeKind.modified:
          final ok = await _undoModified(active, item);
          if (!ok) {
            return false;
          }
        case ExternalChangeKind.deleted:
          final ok = await _undoDeleted(active, item);
          if (!ok) {
            return false;
          }
        case ExternalChangeKind.added:
          final ok = await _undoAdded(active, item);
          if (!ok) {
            return false;
          }
        case ExternalChangeKind.moved:
          final ok = await _undoMoved(active, item);
          if (!ok) {
            return false;
          }
      }

      _fileChanges.removeWhere((c) => c.id == item.id);
      _snapshotVaultBaseline(active);
      _refreshPersistentQueues(active);
      await _refreshHostWorkspace();
      _emitUnreadAndNotify();
      return true;
    } on BlinkException catch (error) {
      onBanner?.call('撤销失败：${error.message}', isError: true);
      return false;
    } catch (error) {
      onBanner?.call('撤销失败：$error', isError: true);
      return false;
    } finally {
      _selfActionDepth--;
    }
  }

  /// Batch-undoes all currently unread external file changes (or a subset
  /// specified by [itemIds]).
  Future<ExternalBatchUndoSummary> undoBatch({Set<String>? itemIds}) async {
    final targets = itemIds == null
        ? List<ExternalFileChangeItem>.of(_fileChanges)
        : _fileChanges
              .where((item) => itemIds.contains(item.id))
              .toList(growable: false);
    var succeeded = 0;
    var failed = 0;
    final errors = <String>[];

    _isBusy = true;
    _safeNotify();
    try {
      for (final item in targets) {
        final ok = await undoChange(item);
        if (ok) {
          succeeded++;
        } else {
          failed++;
          errors.add(item.osRelPath);
        }
      }
      if (succeeded > 0 && failed == 0) {
        onBanner?.call('已批量撤销 $succeeded 项外部改动。');
      } else if (succeeded > 0 && failed > 0) {
        onBanner?.call(
          '已撤销 $succeeded 项外部改动，另有 $failed 项无法自动撤销。',
          isError: true,
        );
      }
      return ExternalBatchUndoSummary(
        succeededCount: succeeded,
        failedCount: failed,
        errors: List<String>.unmodifiable(errors),
      );
    } finally {
      _isBusy = false;
      _emitUnreadAndNotify();
    }
  }

  /// Marks a single unread file change as read without altering disk files.
  void markRead(String changeId) {
    final before = _fileChanges.length;
    _fileChanges.removeWhere((item) => item.id == changeId);
    if (_fileChanges.length != before) {
      _emitUnreadAndNotify();
    }
  }

  /// User-confirmed one-click action in External Changes: renames a mismatched
  /// folder note to match its externally renamed enclosing folder (e.g.
  /// `书单/读书.md` -> `书单/书单.md`) and updates affected Markdown links.
  Future<bool> syncFolderNoteRename(ExternalFileChangeItem item) async {
    final active = _vault;
    final mismatch = item.folderNoteMismatch;
    if (active == null || !active.isOpen || _isDisposed || mismatch == null) {
      return false;
    }
    _selfActionDepth++;
    _isBusy = true;
    _safeNotify();
    try {
      final handle = await active.links.syncExternalFolderNoteRename(
        mismatch,
        updateLinks: true,
        priorExternalMoveNotice: item.moveLinkNotice,
      );
      _fileChanges.removeWhere((c) => c.id == item.id);
      for (final m in handle.movedFiles) {
        _knownInAppMovedTargets[m.fileId] = m.newOsRelPath;
      }
      final linkMsg = handle.rewrittenFiles.isNotEmpty
          ? '，已同步更新 ${handle.rewrittenFiles.length} 篇笔记里的链接'
          : '';
      final bannerMessage = '已同步改名文件夹笔记：${mismatch.suggestedOsRelPath}$linkMsg';
      _fileWorkspace?.recordExternalMoveBatchResult(
        handle,
        toastMessage: bannerMessage,
      );
      _snapshotVaultBaseline(active);
      _refreshPersistentQueues(active);
      await _refreshHostWorkspace();
      onBanner?.call(bannerMessage);
      return true;
    } on BlinkException catch (error) {
      onBanner?.call('同步改名文件夹笔记失败：${error.message}', isError: true);
      return false;
    } catch (error) {
      onBanner?.call('同步改名文件夹笔记失败：$error', isError: true);
      return false;
    } finally {
      _selfActionDepth--;
      _isBusy = false;
      _emitUnreadAndNotify();
    }
  }

  /// Marks all unread file changes as read. Pending bulk delete batches and
  /// sticky-privacy review events remain until explicitly decided by the user.
  void markAllFileChangesRead() {
    if (_fileChanges.isEmpty) {
      return;
    }
    _fileChanges.clear();
    _emitUnreadAndNotify();
  }

  /// Confirms a pending bulk external delete batch: tombstones missing rows in
  /// `vault_files`, clears their derived tables/FTS, and clears the batch.
  Future<int> confirmBulkDeleteBatch(String batchId) async {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return 0;
    }
    _selfActionDepth++;
    _isBusy = true;
    _safeNotify();
    try {
      final pendingItems = active.scanner.listPendingDeletes(batchId: batchId);
      final tombstoned = await active.scanner.confirmPendingDeletes(batchId);
      for (final item in pendingItems) {
        final row = active.index.byId(item.fileId);
        if (row != null && row.isDeleted) {
          await active.derivations.removeDerivedForFile(item.fileId);
          _fileWorkspace?.closeTab(item.fileId);
        }
      }
      _snapshotVaultBaseline(active);
      _refreshPersistentQueues(active);
      await _refreshHostWorkspace();
      onBanner?.call('已确认批量外部删除（共 $tombstoned 个文件）。');
      return tombstoned;
    } catch (error) {
      onBanner?.call('确认批量删除失败：$error', isError: true);
      return 0;
    } finally {
      _selfActionDepth--;
      _isBusy = false;
      _emitUnreadAndNotify();
    }
  }

  /// Cancels a pending bulk delete batch by restoring all recoverable textual
  /// files from `HistoryStore` back to disk and clearing the pending batch
  /// without tombstoning any file.
  Future<BulkDeleteRestoreSummary> restoreBulkDeleteBatchFromHistory(
    String batchId,
  ) async {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return const BulkDeleteRestoreSummary(
        restoredCount: 0,
        unrecoverableCount: 0,
      );
    }
    _selfActionDepth++;
    _isBusy = true;
    _safeNotify();
    var restored = 0;
    var unrecoverable = 0;
    final restoredFileIds = <String>[];
    try {
      final pending = active.scanner.listPendingDeletes(batchId: batchId);
      for (final item in pending) {
        final revs = active.history.listRevisions(item.fileId);
        final textualRev = revs.where((r) => r.hasContent).firstOrNull;
        if (textualRev == null) {
          unrecoverable++;
          continue;
        }
        final bytes = await active.history.readContent(textualRev.sha256);
        if (bytes == null) {
          unrecoverable++;
          continue;
        }
        final wasPrivate = active.privacy.getPrivacy(item.fileId).isPrivate;
        final occupied = active.layout.fileOf(item.osRelPath).existsSync();
        final targetRelPath = occupied
            ? _dedupeVaultPath(active, item.osRelPath)
            : item.osRelPath;
        final written = await active.writer.writeBytes(
          targetRelPath,
          bytes,
          mustNotExist: occupied,
          origin: RevisionOrigin.app,
        );
        final derivedId = written.fileId ?? item.fileId;
        await active.derivations.deriveFile(
          derivedId,
          forcePrivateSticky: wasPrivate,
        );
        restoredFileIds.add(item.fileId);
        restored++;
      }
      // Remove ONLY recovered files from pending_external_deletes; keep any
      // unrecoverable (e.g. binary) entries pending so a subsequent scan will
      // never silently mark them deleted before explicit user confirmation.
      if (restoredFileIds.isNotEmpty) {
        active.writeTransaction<void>((tx) {
          const chunkSize = 200;
          for (var i = 0; i < restoredFileIds.length; i += chunkSize) {
            final end = i + chunkSize < restoredFileIds.length
                ? i + chunkSize
                : restoredFileIds.length;
            final chunk = restoredFileIds.sublist(i, end);
            final placeholders = List<String>.filled(
              chunk.length,
              '?',
            ).join(', ');
            tx.execute(
              'DELETE FROM pending_external_deletes '
              'WHERE batch_id = ? AND file_id IN ($placeholders)',
              <Object?>[batchId, ...chunk],
            );
          }
        });
      }
      _snapshotVaultBaseline(active);
      _refreshPersistentQueues(active);
      await _refreshHostWorkspace();
      if (unrecoverable == 0) {
        onBanner?.call('已从历史版本恢复全部 $restored 个被外部删除的文件。');
      } else {
        onBanner?.call(
          '已从历史恢复 $restored 个文本文件；另有 $unrecoverable 个非文本或无历史文件仍保留在待确认列表中等待决定。',
        );
      }
      return BulkDeleteRestoreSummary(
        restoredCount: restored,
        unrecoverableCount: unrecoverable,
      );
    } catch (error) {
      onBanner?.call('批量恢复失败：$error', isError: true);
      return BulkDeleteRestoreSummary(
        restoredCount: restored,
        unrecoverableCount: unrecoverable,
      );
    } finally {
      _selfActionDepth--;
      _isBusy = false;
      _emitUnreadAndNotify();
    }
  }

  /// Cancels a pending bulk external delete confirmation without tombstoning
  /// any index rows or emitting sync deletes.
  Future<void> cancelBulkDeleteBatch(String batchId) async {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return;
    }
    _selfActionDepth++;
    try {
      active.writeTransaction<void>((tx) {
        tx.execute(
          'DELETE FROM pending_external_deletes WHERE batch_id = ?',
          <Object?>[batchId],
        );
      });
      _refreshPersistentQueues(active);
      await _refreshHostWorkspace();
      onBanner?.call('已取消批量外部删除确认，索引记录保持不变。');
    } finally {
      _selfActionDepth--;
      _emitUnreadAndNotify();
    }
  }

  /// Explicitly downgrades a sticky-private file (`allowPrivacyDowngrade: true`).
  Future<bool> downgradePrivacyReview(ExternalPrivacyReviewItem item) async {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return false;
    }
    _selfActionDepth++;
    _isBusy = true;
    _safeNotify();
    try {
      await active.privacy.downgradeFilePrivacy(
        item.event.fileId,
        allowPrivacyDowngrade: true,
        stripPrivateTag: true,
      );
      _snapshotVaultBaseline(active);
      _refreshPersistentQueues(active);
      await _refreshHostWorkspace();
      onBanner?.call('已确认取消私密：${item.displayPath}');
      return true;
    } on BlinkException catch (error) {
      onBanner?.call('无法取消私密：${error.message}', isError: true);
      return false;
    } catch (error) {
      onBanner?.call('无法取消私密：$error', isError: true);
      return false;
    } finally {
      _selfActionDepth--;
      _isBusy = false;
      _emitUnreadAndNotify();
    }
  }

  /// Keeps a sticky-private file private:
  /// - Markdown: appends `#private` back onto disk via `keepPrivateAndRestoreTag`
  /// - Binary / non-Markdown: keeps sticky privacy via `keepStickyPrivate` and
  ///   informs the user they may move it into a private folder for on-disk marking.
  Future<bool> keepPrivateAndRestoreMarker(
    ExternalPrivacyReviewItem item,
  ) async {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return false;
    }
    _selfActionDepth++;
    _isBusy = true;
    _safeNotify();
    try {
      final isMd = item.isMarkdown;
      if (isMd) {
        await active.privacy.keepPrivateAndRestoreTag(item.event.fileId);
        onBanner?.call('已保持私密并写回 #private 标记：${item.displayPath}');
      } else {
        active.privacy.keepStickyPrivate(item.event.fileId);
        onBanner?.call(
          '已保持私密（粘滞保护）：${item.displayPath}；如需在磁盘标记非 Markdown 文件，可将其移入私密文件夹。',
        );
      }
      _snapshotVaultBaseline(active);
      _refreshPersistentQueues(active);
      await _refreshHostWorkspace();
      return true;
    } on BlinkException catch (error) {
      onBanner?.call('保持私密失败：${error.message}', isError: true);
      return false;
    } catch (error) {
      onBanner?.call('保持私密失败：$error', isError: true);
      return false;
    } finally {
      _selfActionDepth--;
      _isBusy = false;
      _emitUnreadAndNotify();
    }
  }

  // ---------------------------------------------------------------------------
  // Internal undo implementations
  // ---------------------------------------------------------------------------

  Future<bool> _undoModified(
    FileVault active,
    ExternalFileChangeItem item,
  ) async {
    if (!item.isTextual) {
      onBanner?.call('非文本文件不保留历史正文，无法自动撤销内容修改。', isError: true);
      return false;
    }
    final beforeSha = item.beforeSha256;
    if (beforeSha == null) {
      onBanner?.call('未找到修改前的历史版本，无法撤销。', isError: true);
      return false;
    }
    final bytes = await active.history.readContent(beforeSha);
    if (bytes == null) {
      onBanner?.call('修改前的历史正文缺失或已损坏，无法撤销。', isError: true);
      return false;
    }
    final currentRecord = active.index.byId(item.fileId);
    final targetPath = (currentRecord != null && !currentRecord.isDeleted)
        ? currentRecord.osRelPath
        : item.osRelPath;
    if (currentRecord != null &&
        currentRecord.isDeleted &&
        active.index.activeByOsRelPath(targetPath) == null) {
      active.index.restore(currentRecord.fileId, targetPath);
    }
    final written = await active.writer.writeBytes(
      targetPath,
      bytes,
      origin: RevisionOrigin.app,
    );
    final targetId = written.fileId ?? item.fileId;
    active.writer.discardDraft('file:$targetId');
    await active.derivations.deriveFile(targetId);
    return true;
  }

  Future<bool> _undoDeleted(
    FileVault active,
    ExternalFileChangeItem item,
  ) async {
    if (!item.isTextual) {
      onBanner?.call('非文本文件被外部删除后本机无历史正文；如已在其他设备同步，可从对方回收站找回。', isError: true);
      return false;
    }
    var restoreSha = item.beforeSha256;
    if (restoreSha == null || !active.history.hasContent(restoreSha)) {
      restoreSha = active.history
          .listRevisions(item.fileId)
          .where((r) => r.hasContent)
          .firstOrNull
          ?.sha256;
    }
    if (restoreSha == null) {
      onBanner?.call('未在版本历史中找到可恢复的文本内容。', isError: true);
      return false;
    }
    final bytes = await active.history.readContent(restoreSha);
    if (bytes == null) {
      onBanner?.call('版本历史内容读取或校验失败，无法恢复。', isError: true);
      return false;
    }

    var targetPath = item.osRelPath;
    final targetDiskFile = active.layout.fileOf(targetPath);
    if (targetDiskFile.existsSync() ||
        active.index.activeByOsRelPath(targetPath) != null) {
      targetPath = _dedupeVaultPath(active, targetPath);
    }

    final existingRow = active.index.byId(item.fileId);
    final canRevive =
        existingRow != null &&
        existingRow.isDeleted &&
        active.index.activeByOsRelPath(targetPath) == null;
    if (canRevive) {
      active.index.restore(item.fileId, targetPath);
    }
    try {
      final written = await active.writer.writeBytes(
        targetPath,
        bytes,
        origin: RevisionOrigin.app,
      );
      final targetId = written.fileId ?? item.fileId;
      await active.derivations.deriveFile(targetId);
      return true;
    } catch (_) {
      if (canRevive) {
        try {
          active.index.markDeleted(item.fileId);
        } catch (_) {}
      }
      rethrow;
    }
  }

  Future<bool> _undoAdded(FileVault active, ExternalFileChangeItem item) async {
    final currentRecord = active.index.byId(item.fileId);
    final currentPath = (currentRecord != null && !currentRecord.isDeleted)
        ? currentRecord.osRelPath
        : item.osRelPath;
    final diskFile = active.layout.fileOf(currentPath);
    if (!diskFile.existsSync()) {
      return true;
    }
    await active.repository.moveToTrash(currentPath);
    _fileWorkspace?.closeTab(item.fileId);
    return true;
  }

  Future<bool> _undoMoved(FileVault active, ExternalFileChangeItem item) async {
    final prevPath = item.previousOsRelPath;
    if (prevPath == null || prevPath.isEmpty) {
      onBanner?.call('缺少原始路径信息，无法撤销改名/移动。', isError: true);
      return false;
    }
    final currentRecord = active.index.byId(item.fileId);
    final currentPath = (currentRecord != null && !currentRecord.isDeleted)
        ? currentRecord.osRelPath
        : item.osRelPath;
    if (currentPath == prevPath) {
      return true;
    }
    if (active.layout.fileOf(prevPath).existsSync()) {
      onBanner?.call('原路径 $prevPath 已被其他文件占用，无法自动移回。', isError: true);
      return false;
    }
    final plan = await active.links.planMove(
      fromOsRelPath: currentPath,
      toOsRelPath: prevPath,
    );
    await active.links.executeMove(plan, updateLinks: false);
    return true;
  }

  // ---------------------------------------------------------------------------
  // Internal synchronization & DB queue helpers
  // ---------------------------------------------------------------------------

  void _onDerivationReport(DerivationReport report) {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return;
    }
    if (_selfActionDepth > 0) {
      _snapshotVaultBaseline(active);
      _refreshPersistentQueues(active);
      _emitUnreadAndNotify();
      return;
    }
    _syncUnseenExternalChangesFromDb(active);
    for (final notice in report.externalMoveNotices) {
      _attachMoveLinkNotice(notice);
    }
    for (final mismatch in report.externalFolderNoteMismatches) {
      _attachFolderNoteMismatch(mismatch);
    }
    _refreshPersistentQueues(active);
    _emitUnreadAndNotify();
  }

  void _attachFolderNoteMismatch(ExternalFolderNoteMismatch mismatch) {
    if (_isDisposed) {
      return;
    }
    final idx = _fileChanges.indexWhere(
      (c) => c.fileId == mismatch.fileId && c.kind == ExternalChangeKind.moved,
    );
    if (idx >= 0) {
      if (_fileChanges[idx].folderNoteMismatch != mismatch) {
        _fileChanges[idx] = _fileChanges[idx].copyWith(
          folderNoteMismatch: mismatch,
        );
        _safeNotify();
      }
      return;
    }
    final active = _vault;
    if (active == null || !active.isOpen || _selfActionDepth > 0) {
      return;
    }
    final record = active.index.byId(mismatch.fileId);
    _upsertFileChange(
      fileId: mismatch.fileId,
      kind: ExternalChangeKind.moved,
      osRelPath: mismatch.currentOsRelPath,
      previousOsRelPath: mismatch.previousOsRelPath,
      afterSha256: record?.contentSha256,
      isTextual: true,
      detectedAtUtc: DateTime.now().toUtc(),
      folderNoteMismatch: mismatch,
    );
    _emitUnreadAndNotify();
  }

  void _attachMoveLinkNotice(ExternalMoveLinkNotice notice) {
    if (_isDisposed) {
      return;
    }
    final idx = _fileChanges.indexWhere(
      (c) =>
          c.fileId == notice.movedFileId && c.kind == ExternalChangeKind.moved,
    );
    if (idx >= 0) {
      _fileChanges[idx] = _fileChanges[idx].copyWith(moveLinkNotice: notice);
      _safeNotify();
      return;
    }
    final active = _vault;
    if (active == null || !active.isOpen || _selfActionDepth > 0) {
      return;
    }
    final record = active.index.byId(notice.movedFileId);
    _upsertFileChange(
      fileId: notice.movedFileId,
      kind: ExternalChangeKind.moved,
      osRelPath: notice.newOsRelPath,
      previousOsRelPath: notice.oldOsRelPath,
      afterSha256: record?.contentSha256,
      isTextual:
          record?.kind.isTextual ??
          VaultFileKind.fromExtension(vaultFileExtension(notice.newOsRelPath))
              .isTextual,
      detectedAtUtc: DateTime.now().toUtc(),
      moveLinkNotice: notice,
    );
    _emitUnreadAndNotify();
  }

  void _syncUnseenExternalChangesFromDb(FileVault active) {
    final nowUtc = DateTime.now().toUtc();
    final db = active.mainDatabase;

    // 1. Detect new external revisions since last watermark.
    final revRows = db.select(
      'SELECT revision_id, file_id, sha256, origin, seen_at '
      'FROM file_revisions WHERE revision_id > ? ORDER BY revision_id ASC',
      <Object?>[_highWaterRevisionId],
    );
    for (final row in revRows) {
      final revId = row['revision_id'] as int;
      if (revId > _highWaterRevisionId) {
        _highWaterRevisionId = revId;
      }
      final origin = row['origin'] as String;
      if (origin != RevisionOrigin.external.wireValue) {
        continue;
      }
      final fileId = row['file_id'] as String;
      final sha = row['sha256'] as String;
      final seenAt =
          DateTime.tryParse(row['seen_at'] as String)?.toUtc() ?? nowUtc;
      final record = active.index.byId(fileId);
      if (record == null ||
          active.privacy.isPrivateMarkerPath(record.osRelPath)) {
        continue;
      }
      final prevRows = db.select(
        'SELECT sha256 FROM file_revisions '
        'WHERE file_id = ? AND revision_id < ? '
        'ORDER BY revision_id DESC LIMIT 1',
        <Object?>[fileId, revId],
      );
      final prevSha = prevRows.isEmpty
          ? null
          : prevRows.first['sha256'] as String;
      final wasKnown = _knownActiveFiles.containsKey(fileId);
      final kind = (!wasKnown && prevSha == null)
          ? ExternalChangeKind.added
          : ExternalChangeKind.modified;
      _upsertFileChange(
        fileId: fileId,
        kind: kind,
        osRelPath: record.osRelPath,
        beforeSha256: prevSha ?? _knownActiveFiles[fileId]?.contentSha256,
        afterSha256: sha,
        isTextual: record.kind.isTextual,
        detectedAtUtc: seenAt,
      );
    }

    // 2. Detect external deletes and external moves against our baseline snapshot.
    final pendingDeleteIds = active.scanner
        .listPendingDeletes()
        .map((p) => p.fileId)
        .toSet();
    final inAppMovedTargets = <String, String>{
      ..._knownInAppMovedTargets,
      for (final m
          in _fileWorkspace?.lastMoveUndoHandle?.movedFiles ??
              const <PlannedFileMove>[])
        m.fileId: m.newOsRelPath,
    };

    for (final entry in _knownActiveFiles.entries) {
      final fileId = entry.key;
      final snap = entry.value;
      if (active.privacy.isPrivateMarkerPath(snap.osRelPath)) {
        continue;
      }
      final current = active.index.byId(fileId);
      if (current == null) {
        continue;
      }
      if (current.isDeleted) {
        if (!pendingDeleteIds.contains(fileId) &&
            !_isLiveTrashFile(active, fileId)) {
          final revs = active.history.listRevisions(fileId);
          final textualRev = revs.where((r) => r.hasContent).firstOrNull;
          _upsertFileChange(
            fileId: fileId,
            kind: ExternalChangeKind.deleted,
            osRelPath: current.osRelPath,
            beforeSha256:
                textualRev?.sha256 ??
                revs.firstOrNull?.sha256 ??
                snap.contentSha256,
            isTextual: current.kind.isTextual,
            detectedAtUtc: current.deletedAtUtc ?? nowUtc,
          );
        }
      } else if (current.osRelPath != snap.osRelPath &&
          inAppMovedTargets[fileId] != current.osRelPath) {
        _upsertFileChange(
          fileId: fileId,
          kind: ExternalChangeKind.moved,
          osRelPath: current.osRelPath,
          previousOsRelPath: snap.osRelPath,
          afterSha256: current.contentSha256,
          isTextual: current.kind.isTextual,
          detectedAtUtc: nowUtc,
        );
      }
    }

    _snapshotVaultBaseline(active);
  }

  void _snapshotVaultBaseline(FileVault active) {
    final maxRows = active.mainDatabase.select(
      'SELECT COALESCE(MAX(revision_id), 0) AS m FROM file_revisions',
    );
    if (maxRows.isNotEmpty) {
      _highWaterRevisionId = maxRows.first['m'] as int;
    }
    _knownActiveFiles.clear();
    for (final rec in active.index.activeUnder('')) {
      _knownActiveFiles[rec.fileId] = _KnownFileSnapshot(
        osRelPath: rec.osRelPath,
        contentSha256: rec.contentSha256,
      );
    }
  }

  void _refreshPersistentQueues(FileVault active) {
    // 1. Bulk pending deletes grouped by batchId.
    final pendingDeletes = active.scanner.listPendingDeletes();
    final grouped = <String, List<PendingExternalDelete>>{};
    for (final item in pendingDeletes) {
      grouped
          .putIfAbsent(item.batchId, () => <PendingExternalDelete>[])
          .add(item);
    }
    final batches = <PendingBulkDeleteBatch>[];
    for (final entry in grouped.entries) {
      final items = List<PendingExternalDelete>.unmodifiable(entry.value);
      final latestTime = items
          .map((e) => e.detectedAtUtc)
          .reduce((a, b) => a.isAfter(b) ? a : b);
      batches.add(
        PendingBulkDeleteBatch(
          batchId: entry.key,
          items: items,
          detectedAtUtc: latestTime,
        ),
      );
    }
    batches.sort((a, b) => b.detectedAtUtc.compareTo(a.detectedAtUtc));
    _bulkDeleteBatches = List<PendingBulkDeleteBatch>.unmodifiable(batches);

    // 2. Sticky privacy review events.
    final pendingEvents = active.privacy.listPendingReviewEvents();
    final prefixes = active.privacy.listPrivateFolderPrefixes();
    final refMediaIds = active.privacy.listPrivateReferencedMediaIds();
    final reviews = <ExternalPrivacyReviewItem>[];
    for (final event in pendingEvents) {
      final file = active.index.byId(event.fileId);
      final state = active.privacy.getPrivacy(event.fileId);
      final inPrivateFolder =
          file != null &&
          active.privacy.isPathInPrivateFolder(
            file.osRelPath,
            privateFolderPrefixes: prefixes,
          );
      reviews.add(
        ExternalPrivacyReviewItem(
          event: event,
          file: file,
          privacyState: state,
          isInPrivateFolder: inPrivateFolder,
          isReferencedByPrivateNote: refMediaIds.contains(event.fileId),
        ),
      );
    }
    _privacyReviews = List<ExternalPrivacyReviewItem>.unmodifiable(reviews);
  }

  ExternalFolderNoteMismatch? _filterIgnoredMismatch(
    ExternalFolderNoteMismatch? mismatch,
  ) {
    if (mismatch == null) {
      return null;
    }
    final active = _vault;
    if (active == null || !active.isOpen) {
      return mismatch;
    }
    final matcher = active.rulesMatcher;
    if (matcher.isIgnored(mismatch.currentOsRelPath, isDirectory: false) ||
        matcher.isIgnored(mismatch.currentFolderOsRelPath, isDirectory: true) ||
        matcher.isIgnored(mismatch.suggestedOsRelPath, isDirectory: false)) {
      return null;
    }
    return mismatch;
  }

  void _upsertFileChange({
    required String fileId,
    required ExternalChangeKind kind,
    required String osRelPath,
    required bool isTextual,
    required DateTime detectedAtUtc,
    String? previousOsRelPath,
    String? beforeSha256,
    String? afterSha256,
    ExternalMoveLinkNotice? moveLinkNotice,
    ExternalFolderNoteMismatch? folderNoteMismatch,
  }) {
    final derivedMismatch = _filterIgnoredMismatch(
      folderNoteMismatch ??
          (kind == ExternalChangeKind.moved && previousOsRelPath != null
              ? detectExternalFolderNoteMismatch(
                  ScannedFileMove(
                    fileId: fileId,
                    fromOsRelPath: previousOsRelPath,
                    toOsRelPath: osRelPath,
                  ),
                  caseInsensitive: _vault?.config.caseInsensitive,
                )
              : null),
    );

    final existingIdx = _fileChanges.indexWhere((c) => c.fileId == fileId);
    if (existingIdx >= 0) {
      final existing = _fileChanges[existingIdx];
      // Exact duplicate (e.g. derivationReports + reconcileReports for same scan).
      if (existing.kind == kind &&
          existing.osRelPath == osRelPath &&
          existing.afterSha256 == afterSha256 &&
          existing.previousOsRelPath ==
              (previousOsRelPath ?? existing.previousOsRelPath)) {
        if ((moveLinkNotice != null && existing.moveLinkNotice == null) ||
            (derivedMismatch != null && existing.folderNoteMismatch == null)) {
          _fileChanges[existingIdx] = existing.copyWith(
            moveLinkNotice: moveLinkNotice ?? existing.moveLinkNotice,
            folderNoteMismatch: derivedMismatch ?? existing.folderNoteMismatch,
          );
        }
        return;
      }

      if (existing.kind == ExternalChangeKind.added &&
          kind == ExternalChangeKind.modified) {
        _fileChanges[existingIdx] = existing.copyWith(
          osRelPath: osRelPath,
          afterSha256: afterSha256 ?? existing.afterSha256,
          detectedAtUtc: detectedAtUtc,
        );
        return;
      }

      if (existing.kind == ExternalChangeKind.modified &&
          kind == ExternalChangeKind.modified) {
        // Preserve the earliest pre-external-edit SHA so undo reverts fully.
        _fileChanges[existingIdx] = existing.copyWith(
          osRelPath: osRelPath,
          beforeSha256: existing.beforeSha256 ?? beforeSha256,
          afterSha256: afterSha256 ?? existing.afterSha256,
          detectedAtUtc: detectedAtUtc,
        );
        return;
      }

      if (existing.kind == ExternalChangeKind.moved &&
          kind == ExternalChangeKind.moved) {
        final effectivePrev = existing.previousOsRelPath ?? previousOsRelPath;
        final updatedMismatch = _filterIgnoredMismatch(
          derivedMismatch ??
              (effectivePrev != null
                  ? detectExternalFolderNoteMismatch(
                      ScannedFileMove(
                        fileId: fileId,
                        fromOsRelPath: effectivePrev,
                        toOsRelPath: osRelPath,
                      ),
                      caseInsensitive: _vault?.config.caseInsensitive,
                    )
                  : null),
        );
        _fileChanges[existingIdx] = existing.copyWith(
          osRelPath: osRelPath,
          previousOsRelPath: effectivePrev,
          afterSha256: afterSha256 ?? existing.afterSha256,
          detectedAtUtc: detectedAtUtc,
          moveLinkNotice: moveLinkNotice ?? existing.moveLinkNotice,
          folderNoteMismatch: updatedMismatch,
          clearFolderNoteMismatch: updatedMismatch == null,
        );
        return;
      }

      // Transition (e.g. modified -> deleted): replace keeping earliest beforeSha.
      _fileChanges[existingIdx] = existing.copyWith(
        kind: kind,
        osRelPath: osRelPath,
        previousOsRelPath: previousOsRelPath ?? existing.previousOsRelPath,
        beforeSha256: existing.beforeSha256 ?? beforeSha256,
        afterSha256: afterSha256 ?? existing.afterSha256,
        isTextual: isTextual,
        detectedAtUtc: detectedAtUtc,
        moveLinkNotice: moveLinkNotice ?? existing.moveLinkNotice,
        folderNoteMismatch: derivedMismatch,
        clearFolderNoteMismatch: derivedMismatch == null,
      );
      return;
    }

    _fileChanges.insert(
      0,
      ExternalFileChangeItem(
        id: 'ext_${++_changeSeq}_$fileId',
        fileId: fileId,
        kind: kind,
        osRelPath: osRelPath,
        previousOsRelPath: previousOsRelPath,
        beforeSha256: beforeSha256,
        afterSha256: afterSha256,
        detectedAtUtc: detectedAtUtc,
        isTextual: isTextual,
        moveLinkNotice: moveLinkNotice,
        folderNoteMismatch: derivedMismatch,
      ),
    );
  }

  bool _isLiveTrashFile(FileVault active, String fileId) {
    final rows = active.mainDatabase.select(
      'SELECT 1 FROM trash_items '
      'WHERE file_id = ? AND restored_at IS NULL LIMIT 1',
      <Object?>[fileId],
    );
    return rows.isNotEmpty;
  }

  Future<String?> _readHistoryText(FileVault active, String? sha256) async {
    if (sha256 == null || !isLowerHexSha256(sha256)) {
      return null;
    }
    final bytes = await active.history.readContent(sha256);
    if (bytes == null) {
      return null;
    }
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return utf8.decode(bytes, allowMalformed: true);
    }
  }

  String _dedupeVaultPath(FileVault active, String osRelPath) {
    final slash = osRelPath.lastIndexOf('/');
    final parent = slash < 0 ? '' : osRelPath.substring(0, slash);
    final baseName = slash < 0 ? osRelPath : osRelPath.substring(slash + 1);
    final siblingKeys = <String>{};
    final dir = active.layout.directoryOf(parent);
    if (dir.existsSync()) {
      for (final entity in dir.listSync(followLinks: false)) {
        siblingKeys.add(
          canonicalKey(toLogicalRelPath(pathBasename(entity.path))),
        );
      }
    }
    final uniqueName = dedupeName(baseName, (candidate) {
      final rel = parent.isEmpty ? candidate : '$parent/$candidate';
      return siblingKeys.contains(canonicalKey(toLogicalRelPath(candidate))) ||
          active.index.activeByCanonicalKeyOf(rel).isNotEmpty;
    });
    return parent.isEmpty ? uniqueName : '$parent/$uniqueName';
  }

  Future<void> _refreshHostWorkspace() async {
    await _fileWorkspace?.refreshAll();
    await onRefreshWorkspace?.call();
  }

  void _emitUnreadAndNotify() {
    onUnreadCountChanged?.call(unreadCount);
    _safeNotify();
  }

  void _safeNotify() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _fileWorkspace?.removeListener(_onHostFileWorkspaceChanged);
    unawaited(_reconcileSub?.cancel());
    unawaited(_derivationSub?.cancel());
    unawaited(_moveNoticeSub?.cancel());
    unawaited(_folderNoteMismatchSub?.cancel());
    _reconcileSub = null;
    _derivationSub = null;
    _moveNoticeSub = null;
    _folderNoteMismatchSub = null;
    super.dispose();
  }
}

@immutable
class _KnownFileSnapshot {
  const _KnownFileSnapshot({required this.osRelPath, this.contentSha256});

  final String osRelPath;
  final String? contentSha256;
}
