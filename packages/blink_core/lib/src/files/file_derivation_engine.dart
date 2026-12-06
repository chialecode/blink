import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import '../bfm/bfm_engine.dart';
import 'file_link_service.dart';
import 'file_privacy_service.dart';
import 'file_vault_derivation_models.dart';
import 'file_vault_layout.dart';
import 'file_vault_models.dart';
import 'file_vault_schema.dart';
import 'file_vault_search.dart';
import 'folder_notes.dart';
import 'path_rules.dart' as rules;
import 'vault_file_index.dart';
import 'vault_rules.dart';

/// Derives headings/title, tags, tasks (joined with `file_task_plans`),
/// link edges (`file_links`), sticky privacy (`file_privacy`), and isolated
/// FTS5 (`fts_normal` / `fts_private` + `fts_doc_map`) from disk files
/// (`docs/design/file-vault.md` §4, §5, §8, `INV-09`, `SPK-FV-02`).
abstract interface class FileDerivationEngine {
  /// Derives a single active file (optionally with already-read [content]).
  ///
  /// When [allowPrivacyDowngrade] is `false` (default), removing a live
  /// privacy source keeps the file `private` (`sticky`) and logs a review event.
  Future<DerivationReport> deriveFile(
    String fileId, {
    String? content,
    bool allowPrivacyDowngrade = false,
    bool forcePrivateSticky = false,
    bool refreshAffectedLinks = true,
  });

  /// Re-derives a batch of changed / moved / deleted files from a [ScanReport],
  /// emitting non-mutating [ExternalMoveLinkNotice] entries for external moves
  /// and sticky privacy review events when external edits strip privacy markers.
  Future<DerivationReport> reconcileScanReport(ScanReport report);

  /// Re-derives [fileIds] after an in-app move or batch rewrite.
  Future<DerivationReport> deriveAfterMove(
    Set<String> affectedFileIds, {
    List<PlannedFileMove> movedFiles = const <PlannedFileMove>[],
  });

  /// Removes derived rows and FTS entries for a tombstoned/deleted [fileId]
  /// (never deletes `vault_files`, `file_privacy`, `file_revisions`, or
  /// `file_task_plans`).
  Future<DerivationReport> removeDerivedForFile(String fileId);

  /// Full index rebuild (`INV-09`): wipes ONLY `.blink/index/` (via
  /// [resetSearchIndex]) and [fileVaultDerivedTables], then re-derives every
  /// active file from disk. NEVER clears `vault_files`, `file_privacy`,
  /// `file_revisions`, `file_task_plans`, `file_drafts`, `trash_items`,
  /// `pending_external_deletes`, or `privacy_review_events`.
  Future<DerivationReport> rebuildAll();

  /// Incrementally reconciles derived tasks and wikilinks after `.blink-rules.json`
  /// changes from [previous] to [next]. Never mutates user files or
  /// `file_task_plans`.
  Future<DerivationReport> reconcileRulesScopeChanges(
    VaultRulesConfig previous,
    VaultRulesConfig next,
  );
}

/// Default single-pass derivation engine backed by `BfmEngine.extractForIndex`.
final class DefaultFileDerivationEngine implements FileDerivationEngine {
  DefaultFileDerivationEngine({
    required this.layout,
    required this.db,
    required this.runWriteTx,
    required this.index,
    required this.bfm,
    required this.privacy,
    required this.links,
    required this.search,
    required this._resetSearchIndex,
    this.rulesProvider,
    this._caseInsensitive,
  });

  final FileVaultLayout layout;
  final MainDbProvider db;
  final WriteTransactionRunner runWriteTx;
  final VaultFileIndex index;
  final BfmEngine bfm;
  final FilePrivacyService privacy;
  final FileLinkService links;
  final FileVaultSearchService search;
  final Future<void> Function() _resetSearchIndex;
  final VaultRulesMatcher Function()? rulesProvider;
  final bool? _caseInsensitive;

  VaultRulesMatcher? get _rulesMatcher => rulesProvider?.call();

  @override
  Future<DerivationReport> deriveFile(
    String fileId, {
    String? content,
    bool allowPrivacyDowngrade = false,
    bool forcePrivateSticky = false,
    bool refreshAffectedLinks = true,
  }) async {
    final record = index.byId(fileId);
    if (record == null || record.isDeleted) {
      return removeDerivedForFile(fileId);
    }

    final prefixes = privacy.listPrivateFolderPrefixes();
    final snapshot = links.buildLookupSnapshot();
    final reviewEvents = <PrivacyReviewEvent>[];

    // Root `.blink-rules.json` is declarative config, and Layer 1 ignored
    // files are never derived or indexed into FTS (`docs/design/file-vault.md` §13).
    if (FileVaultLayout.isRulesFilePath(record.osRelPath) ||
        (_rulesMatcher?.isIgnored(record.osRelPath, isDirectory: false) ??
            false)) {
      _clearDerivedTablesForFile(fileId);
      search.removeFileSync(fileId);
      return DerivationReport();
    }

    // If a `.blink-private` marker was added/updated, reconcile its folder tree too.
    if (privacy.isPrivateMarkerPath(record.osRelPath)) {
      privacy.reconcileFilePrivacy(
        file: record,
        hasPrivateTag: false,
        privateFolderPrefixes: prefixes,
      );
      search.removeFileSync(fileId);
      final folderDir = _parentDir(record.osRelPath);
      final children = index.activeUnder(folderDir);
      for (final child in children) {
        if (child.fileId == fileId ||
            privacy.isPrivateMarkerPath(child.osRelPath)) {
          continue;
        }
        final childReport = await deriveFile(
          child.fileId,
          refreshAffectedLinks: false,
        );
        reviewEvents.addAll(childReport.privacyReviewEvents);
      }
      reviewEvents.addAll(
        privacy.reconcileReferencedMediaPrivacy(
          privateFolderPrefixes: prefixes,
        ),
      );
      return DerivationReport(
        derivedFiles: children.length,
        privacyReviewEvents: reviewEvents,
      );
    }

    final single = await _deriveOne(
      record,
      contentOverride: content,
      lookup: snapshot,
      privateFolderPrefixes: prefixes,
      allowPrivacyDowngrade: allowPrivacyDowngrade,
      forcePrivateSticky: forcePrivateSticky,
    );
    if (single.reviewEvent != null) {
      reviewEvents.add(single.reviewEvent!);
    }

    // Adding/renaming a file may resolve previously broken links or introduce
    // ambiguity in other Markdown files that reference the same target name.
    if (refreshAffectedLinks) {
      await _reResolveOtherMarkdownLinksForTarget(record, snapshot);
    }

    reviewEvents.addAll(
      privacy.reconcileReferencedMediaPrivacy(privateFolderPrefixes: prefixes),
    );

    return DerivationReport(derivedFiles: 1, privacyReviewEvents: reviewEvents);
  }

  @override
  Future<DerivationReport> reconcileScanReport(ScanReport report) async {
    if (report.vaultUnavailable) {
      return DerivationReport();
    }

    final prefixes = privacy.listPrivateFolderPrefixes();
    final postSnapshot = links.buildLookupSnapshot();
    final reviewEvents = <PrivacyReviewEvent>[];
    final moveNotices = <ExternalMoveLinkNotice>[];
    final folderNoteMismatches = <ExternalFolderNoteMismatch>[];
    var derivedCount = 0;
    var removedCount = 0;

    // 1. Capture pre-re-derivation incoming links for externally moved files
    //    and emit non-mutating ExternalMoveLinkNotice advisories.
    final rederiveIds = <String>{
      ...report.addedFileIds,
      ...report.modifiedFileIds,
    };
    var markerTouched = false;
    final markerAffectedDirs = <String>{};

    for (final move in report.movedFiles) {
      rederiveIds.add(move.fileId);
      if (privacy.isPrivateMarkerPath(move.fromOsRelPath)) {
        markerTouched = true;
        markerAffectedDirs.add(_parentDir(move.fromOsRelPath));
      }
      if (privacy.isPrivateMarkerPath(move.toOsRelPath)) {
        markerTouched = true;
        markerAffectedDirs.add(_parentDir(move.toOsRelPath));
      }

      final prevIncoming = links.listBacklinks(move.fileId);
      for (final edge in prevIncoming) {
        rederiveIds.add(edge.sourceFileId);
      }
      final notice = await links.buildExternalMoveNotice(
        move,
        previousIncomingLinks: prevIncoming,
        postMoveSnapshot: postSnapshot,
      );
      if (notice != null) {
        moveNotices.add(notice);
      }
      if (postSnapshot.byFileId.containsKey(move.fileId)) {
        final mismatch = detectExternalFolderNoteMismatch(
          move,
          caseInsensitive: _caseInsensitive,
        );
        final matcher = _rulesMatcher;
        if (mismatch != null &&
            !(matcher?.isIgnored(
                  mismatch.currentFolderOsRelPath,
                  isDirectory: true,
                ) ??
                false) &&
            !(matcher?.isIgnored(
                  mismatch.suggestedOsRelPath,
                  isDirectory: false,
                ) ??
                false)) {
          folderNoteMismatches.add(mismatch);
        }
      }
    }

    // 2. Check if any added, modified, or deleted file is `.blink-private`.
    for (final id in <String>[
      ...report.addedFileIds,
      ...report.modifiedFileIds,
      ...report.deletedFileIds,
    ]) {
      final row = index.byId(id);
      if (row != null && privacy.isPrivateMarkerPath(row.osRelPath)) {
        markerTouched = true;
        markerAffectedDirs.add(_parentDir(row.osRelPath));
      }
    }

    if (markerTouched) {
      for (final dir in markerAffectedDirs) {
        for (final child in index.activeUnder(dir)) {
          rederiveIds.add(child.fileId);
        }
      }
    }

    // 3. Clean derived rows & FTS for deleted files (preserving vault_files,
    //    file_privacy, file_revisions, file_task_plans).
    for (final deletedId in report.deletedFileIds) {
      final affectedIncoming = _findIncomingLinkSourcesForTarget(deletedId);
      _clearDerivedTablesForFile(deletedId);
      search.removeFileSync(deletedId);
      removedCount++;
      // Also re-resolve any files that used to link to the deleted file (or
      // listed it as an ambiguous candidate).
      rederiveIds.addAll(affectedIncoming);
    }

    // 3b. Clean FTS for Layer 1 pruned-ignored rows (`vault_files` rows were
    //     already removed by `deleteForIgnored`, setting incoming
    //     `file_links.target_file_id` to NULL via ON DELETE SET NULL).
    if (report.prunedIgnoredFileIds.isNotEmpty) {
      for (final prunedId in report.prunedIgnoredFileIds) {
        search.removeFileSync(prunedId);
        removedCount++;
        rederiveIds.addAll(_findIncomingLinkSourcesForTarget(prunedId));
      }
      final orphanedResolvedSources = db()
          .select(
            'SELECT DISTINCT source_file_id FROM file_links '
            "WHERE (resolution_status = 'resolved' AND target_file_id IS NULL) "
            "   OR resolution_status IN ('broken', 'ambiguous')",
          )
          .map((r) => r['source_file_id'] as String);
      rederiveIds.addAll(orphanedResolvedSources);
    }

    // Also include files with currently broken/ambiguous links whenever new
    // files were added or files were moved (so links resolve automatically).
    if (report.addedFileIds.isNotEmpty || report.movedFiles.isNotEmpty) {
      final unresolvedSources = db()
          .select(
            'SELECT DISTINCT source_file_id FROM file_links '
            "WHERE resolution_status IN ('broken', 'ambiguous')",
          )
          .map((r) => r['source_file_id'] as String);
      rederiveIds.addAll(unresolvedSources);
    }

    // Also re-derive any markdown file whose resolved short wikilink now
    // collides with a newly added/moved basename.
    for (final changedId in <String>[
      ...report.addedFileIds,
      for (final m in report.movedFiles) m.fileId,
    ]) {
      final rec = postSnapshot.byFileId[changedId];
      if (rec != null) {
        rederiveIds.addAll(_findSourcesWithMatchingBasenameLinks(rec));
      }
    }

    final movedOutReasonByFileId = <String, PrivacyReviewReason>{};
    for (final move in report.movedFiles) {
      final wasInPrivate = _wasPrivateFolder(move.fromOsRelPath, prefixes);
      final nowInPrivate = privacy.isPathInPrivateFolder(
        move.toOsRelPath,
        privateFolderPrefixes: prefixes,
      );
      if (wasInPrivate && !nowInPrivate) {
        movedOutReasonByFileId[move.fileId] =
            PrivacyReviewReason.movedOutOfPrivateFolder;
      }
    }

    // Reconcile any `folder`-private file whose `.blink-private` marker has
    // vanished on disk (even if the marker delete itself was held in
    // `pending_external_deletes` by the bulk-delete ratio guard).
    final folderPrivateRows = db().select(
      'SELECT fp.file_id, vf.os_rel_path '
      'FROM file_privacy fp '
      'INNER JOIN vault_files vf ON vf.file_id = fp.file_id '
      'WHERE vf.deleted_at IS NULL '
      "  AND fp.privacy_level = 'private' "
      "  AND fp.privacy_source = 'folder' "
      "  AND vf.os_rel_path != '.blink-private' "
      "  AND vf.os_rel_path NOT LIKE '%/.blink-private'",
    );
    for (final row in folderPrivateRows) {
      final fid = row['file_id'] as String;
      final osRel = row['os_rel_path'] as String;
      if (!privacy.isPathInPrivateFolder(
        osRel,
        privateFolderPrefixes: prefixes,
      )) {
        rederiveIds.add(fid);
        movedOutReasonByFileId.putIfAbsent(
          fid,
          () => PrivacyReviewReason.privateMarkerRemoved,
        );
      }
    }

    // 4. Derive every affected active file (textual files before binary/media
    //    so `file_links` and note privacy are up-to-date before referenced
    //    media checks).
    final orderedRederive = _orderRecordsTextualFirst(rederiveIds);
    for (final rec in orderedRederive) {
      final fileId = rec.fileId;
      final reason =
          movedOutReasonByFileId[fileId] ??
          (markerTouched &&
                  !privacy.isPathInPrivateFolder(
                    rec.osRelPath,
                    privateFolderPrefixes: prefixes,
                  ) &&
                  privacy.getPrivacy(fileId).source == FilePrivacySource.folder
              ? PrivacyReviewReason.privateMarkerRemoved
              : null);
      final res = await _deriveOne(
        rec,
        lookup: postSnapshot,
        privateFolderPrefixes: prefixes,
        externalChangeReason: reason,
      );
      if (res.reviewEvent != null) {
        reviewEvents.add(res.reviewEvent!);
      }
      derivedCount++;
    }

    // 5. Propagate referenced privacy for media referenced by private notes.
    reviewEvents.addAll(
      privacy.reconcileReferencedMediaPrivacy(privateFolderPrefixes: prefixes),
    );

    return DerivationReport(
      derivedFiles: derivedCount,
      removedFiles: removedCount,
      privacyReviewEvents: reviewEvents,
      externalMoveNotices: moveNotices,
      externalFolderNoteMismatches: folderNoteMismatches,
    );
  }

  @override
  Future<DerivationReport> deriveAfterMove(
    Set<String> affectedFileIds, {
    List<PlannedFileMove> movedFiles = const <PlannedFileMove>[],
  }) async {
    final prefixes = privacy.listPrivateFolderPrefixes();
    final snapshot = links.buildLookupSnapshot();
    final reviewEvents = <PrivacyReviewEvent>[];

    final allToDerive = <String>{...affectedFileIds};
    final movedOutReasonByFileId = <String, PrivacyReviewReason>{};
    for (final m in movedFiles) {
      allToDerive.add(m.fileId);
      if (privacy.isPrivateMarkerPath(m.oldOsRelPath)) {
        for (final child in index.activeUnder(_parentDir(m.oldOsRelPath))) {
          allToDerive.add(child.fileId);
        }
      }
      if (privacy.isPrivateMarkerPath(m.newOsRelPath)) {
        for (final child in index.activeUnder(_parentDir(m.newOsRelPath))) {
          allToDerive.add(child.fileId);
        }
      }
      for (final edge in links.listBacklinks(m.fileId)) {
        allToDerive.add(edge.sourceFileId);
      }
      final rec = snapshot.byFileId[m.fileId];
      if (rec != null) {
        allToDerive.addAll(_findSourcesWithMatchingBasenameLinks(rec));
      }
    }
    // Re-check any previously broken/ambiguous links too.
    for (final row in db().select(
      'SELECT DISTINCT source_file_id FROM file_links '
      "WHERE resolution_status IN ('broken', 'ambiguous')",
    )) {
      allToDerive.add(row['source_file_id'] as String);
    }

    // Align folder-marker reconciliation with `reconcileScanReport`: any
    // active `folder`-private file no longer under a `.blink-private` prefix
    // must be re-derived into sticky privacy with a review event.
    final folderPrivateRows = db().select(
      'SELECT fp.file_id, vf.os_rel_path '
      'FROM file_privacy fp '
      'INNER JOIN vault_files vf ON vf.file_id = fp.file_id '
      'WHERE vf.deleted_at IS NULL '
      "  AND fp.privacy_level = 'private' "
      "  AND fp.privacy_source = 'folder' "
      "  AND vf.os_rel_path != '.blink-private' "
      "  AND vf.os_rel_path NOT LIKE '%/.blink-private'",
    );
    for (final row in folderPrivateRows) {
      final fid = row['file_id'] as String;
      final osRel = row['os_rel_path'] as String;
      if (!privacy.isPathInPrivateFolder(
        osRel,
        privateFolderPrefixes: prefixes,
      )) {
        allToDerive.add(fid);
        movedOutReasonByFileId.putIfAbsent(
          fid,
          () => PrivacyReviewReason.movedOutOfPrivateFolder,
        );
      }
    }

    var derived = 0;
    final ordered = _orderRecordsTextualFirst(allToDerive);
    for (final rec in ordered) {
      final res = await _deriveOne(
        rec,
        lookup: snapshot,
        privateFolderPrefixes: prefixes,
        externalChangeReason: movedOutReasonByFileId[rec.fileId],
      );
      if (res.reviewEvent != null) {
        reviewEvents.add(res.reviewEvent!);
      }
      derived++;
    }

    reviewEvents.addAll(
      privacy.reconcileReferencedMediaPrivacy(privateFolderPrefixes: prefixes),
    );

    return DerivationReport(
      derivedFiles: derived,
      privacyReviewEvents: reviewEvents,
    );
  }

  @override
  Future<DerivationReport> removeDerivedForFile(String fileId) async {
    final affectedSources = _findIncomingLinkSourcesForTarget(fileId);
    _clearDerivedTablesForFile(fileId);
    search.removeFileSync(fileId);

    if (affectedSources.isNotEmpty) {
      final snapshot = links.buildLookupSnapshot();
      await _reResolveLinksForSources(affectedSources, snapshot);
    }

    final reviewEvents = privacy.reconcileReferencedMediaPrivacy();
    return DerivationReport(removedFiles: 1, privacyReviewEvents: reviewEvents);
  }

  @override
  Future<DerivationReport> rebuildAll() async {
    // 1. Wipe ONLY `.blink/index/` (`INV-09`).
    await _resetSearchIndex();

    // 2. Wipe ONLY derived tables (`file_headings`, `file_tags`, `file_tasks`,
    //    `file_links`). Retained metadata (`vault_files`, `file_privacy`,
    //    `file_revisions`, `file_task_plans`, `privacy_review_events`, etc.)
    //    is strictly preserved.
    runWriteTx<void>((tx) {
      for (final table in fileVaultDerivedTables) {
        tx.execute('DELETE FROM $table;');
      }
    });

    final active = index.activeUnder('');
    final snapshot = VaultFileLookupSnapshot.fromRecords(
      active,
      rulesMatcher: _rulesMatcher,
    );
    final prefixes = privacy.listPrivateFolderPrefixes();
    final reviewEvents = <PrivacyReviewEvent>[];
    final ftsBatchItems = <_FtsBatchEntry>[];
    final nonTextualRecords = <VaultFileRecord>[];
    var derived = 0;

    // Pass 1: derive markers and all textual files (tags, tasks, headings,
    // links, direct privacy). Defer non-textual media privacy reconciliation
    // to Pass 2 so `file_links` is complete before checking `referenced` state
    // (avoiding spurious `sticky` transitions & `privacy_review_events`).
    for (final record in active) {
      if (FileVaultLayout.isRulesFilePath(record.osRelPath) ||
          (_rulesMatcher?.isIgnored(record.osRelPath, isDirectory: false) ??
              false)) {
        continue;
      }
      if (privacy.isPrivateMarkerPath(record.osRelPath)) {
        privacy.reconcileFilePrivacy(
          file: record,
          hasPrivateTag: false,
          privateFolderPrefixes: prefixes,
        );
        continue;
      }

      if (record.kind == VaultFileKind.markdown) {
        final diskFile = layout.fileOf(record.osRelPath);
        final body = diskFile.existsSync() ? _readStringSafe(diskFile) : '';
        final extracted = bfm.extractForIndex(body);
        final derivedTitle = _deriveTitle(extracted, record.relPath);

        final privRes = privacy.reconcileFilePrivacy(
          file: record,
          hasPrivateTag: extracted.document.hasPrivateToken,
          privateFolderPrefixes: prefixes,
        );
        if (privRes.reviewEvent != null) {
          reviewEvents.add(privRes.reviewEvent!);
        }

        _persistMarkdownDerivations(
          record: record,
          extracted: extracted,
          derivedTitle: derivedTitle,
          lookup: snapshot,
        );
        ftsBatchItems.add(
          _FtsBatchEntry(
            record: record,
            plainText: extracted.plainText,
            isPrivate: privRes.state.isPrivate,
            title: derivedTitle,
          ),
        );
        derived++;
      } else if (record.kind == VaultFileKind.text) {
        final diskFile = layout.fileOf(record.osRelPath);
        final body = diskFile.existsSync() ? _readStringSafe(diskFile) : '';
        final privRes = privacy.reconcileFilePrivacy(
          file: record,
          hasPrivateTag: false,
          privateFolderPrefixes: prefixes,
        );
        if (privRes.reviewEvent != null) {
          reviewEvents.add(privRes.reviewEvent!);
        }
        final title = _stemOf(record.relPath);
        runWriteTx<void>((tx) {
          tx.execute(
            'UPDATE vault_files SET title = ? WHERE file_id = ?',
            <Object?>[title, record.fileId],
          );
        });
        ftsBatchItems.add(
          _FtsBatchEntry(
            record: record,
            plainText: body,
            isPrivate: privRes.state.isPrivate,
            title: title,
          ),
        );
        derived++;
      } else {
        nonTextualRecords.add(record);
      }
    }

    // Pass 2: reconcile all non-textual files using the complete rebuilt
    // `file_links` table (accurate `folder` + `referenced` privacy with zero
    // false `unreferenced_by_private` review events).
    final referencedIds = privacy.listPrivateReferencedMediaIds();
    for (final record in nonTextualRecords) {
      final privRes = privacy.reconcileFilePrivacy(
        file: record,
        hasPrivateTag: false,
        isReferencedByPrivate: referencedIds.contains(record.fileId),
        privateFolderPrefixes: prefixes,
      );
      if (privRes.reviewEvent != null) {
        reviewEvents.add(privRes.reviewEvent!);
      }
      derived++;
    }

    // Pass 3: write all FTS entries in a single prepared-statement transaction.
    search.runBatchSync((batch) {
      batch.clearAll();
      for (final item in ftsBatchItems) {
        batch.upsertFile(
          item.record,
          plainText: item.plainText,
          isPrivate: item.isPrivate,
          title: item.title,
        );
      }
    });

    return DerivationReport(
      derivedFiles: derived,
      privacyReviewEvents: reviewEvents,
    );
  }

  @override
  Future<DerivationReport> reconcileRulesScopeChanges(
    VaultRulesConfig previous,
    VaultRulesConfig next,
  ) async {
    final prevMatcher = VaultRulesMatcher(previous);
    final nextMatcher = VaultRulesMatcher(next);
    final active = index.activeUnder('');
    final snapshot = VaultFileLookupSnapshot.fromRecords(
      active,
      rulesMatcher: nextMatcher,
    );
    final prefixes = privacy.listPrivateFolderPrefixes();

    final taskRederiveIds = <String>{};
    final linkAffectedSources = <String>{};
    var anyWikiShortNameChanged = false;

    for (final rec in active) {
      if (FileVaultLayout.isRulesFilePath(rec.osRelPath) ||
          privacy.isPrivateMarkerPath(rec.osRelPath)) {
        continue;
      }
      final prevScope = prevMatcher.scopeForPath(rec.relPath);
      final nextScope = nextMatcher.scopeForPath(rec.relPath);
      if (prevScope.excludeFromTasks != nextScope.excludeFromTasks &&
          rec.kind == VaultFileKind.markdown) {
        taskRederiveIds.add(rec.fileId);
      }
      if (prevScope.excludeFromWikiShortName !=
          nextScope.excludeFromWikiShortName) {
        anyWikiShortNameChanged = true;
        linkAffectedSources.addAll(
          _findIncomingLinkSourcesForTarget(rec.fileId),
        );
        linkAffectedSources.addAll(_findSourcesWithMatchingBasenameLinks(rec));
      }
    }

    if (anyWikiShortNameChanged) {
      for (final row in db().select(
        'SELECT DISTINCT source_file_id FROM file_links '
        "WHERE resolution_status IN ('broken', 'ambiguous')",
      )) {
        linkAffectedSources.add(row['source_file_id'] as String);
      }
    }

    var derived = 0;
    final reviewEvents = <PrivacyReviewEvent>[];
    for (final rec in _orderRecordsTextualFirst(taskRederiveIds)) {
      final res = await _deriveOne(
        rec,
        lookup: snapshot,
        privateFolderPrefixes: prefixes,
      );
      if (res.reviewEvent != null) {
        reviewEvents.add(res.reviewEvent!);
      }
      linkAffectedSources.remove(rec.fileId);
      derived++;
    }

    if (linkAffectedSources.isNotEmpty) {
      await _reResolveLinksForSources(linkAffectedSources, snapshot);
      derived += linkAffectedSources.length;
    }

    if (derived > 0) {
      reviewEvents.addAll(
        privacy.reconcileReferencedMediaPrivacy(
          privateFolderPrefixes: prefixes,
        ),
      );
    }

    return DerivationReport(
      derivedFiles: derived,
      privacyReviewEvents: reviewEvents,
    );
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  Future<({PrivacyReviewEvent? reviewEvent})> _deriveOne(
    VaultFileRecord record, {
    String? contentOverride,
    required VaultFileLookupSnapshot lookup,
    required Set<String> privateFolderPrefixes,
    bool allowPrivacyDowngrade = false,
    bool forcePrivateSticky = false,
    PrivacyReviewReason? externalChangeReason,
  }) async {
    if (FileVaultLayout.isRulesFilePath(record.osRelPath) ||
        (_rulesMatcher?.isIgnored(record.osRelPath, isDirectory: false) ??
            false)) {
      _clearDerivedTablesForFile(record.fileId);
      search.removeFileSync(record.fileId);
      return (reviewEvent: null);
    }

    if (privacy.isPrivateMarkerPath(record.osRelPath)) {
      privacy.reconcileFilePrivacy(
        file: record,
        hasPrivateTag: false,
        privateFolderPrefixes: privateFolderPrefixes,
      );
      search.removeFileSync(record.fileId);
      return (reviewEvent: null);
    }

    if (record.kind == VaultFileKind.markdown) {
      final body = contentOverride ?? _readDiskOrEmpty(record.osRelPath);
      final extracted = bfm.extractForIndex(body);
      final derivedTitle = _deriveTitle(extracted, record.relPath);

      final privRes = privacy.reconcileFilePrivacy(
        file: record,
        hasPrivateTag: extracted.document.hasPrivateToken,
        privateFolderPrefixes: privateFolderPrefixes,
        allowPrivacyDowngrade: allowPrivacyDowngrade,
        forcePrivateSticky: forcePrivateSticky,
        externalChangeReason: externalChangeReason,
      );

      _persistMarkdownDerivations(
        record: record,
        extracted: extracted,
        derivedTitle: derivedTitle,
        lookup: lookup,
      );

      search.indexFileSync(
        record,
        plainText: extracted.plainText,
        isPrivate: privRes.state.isPrivate,
        title: derivedTitle,
      );

      return (reviewEvent: privRes.reviewEvent);
    }

    if (record.kind == VaultFileKind.text) {
      final body = contentOverride ?? _readDiskOrEmpty(record.osRelPath);
      final title = _stemOf(record.relPath);
      final privRes = privacy.reconcileFilePrivacy(
        file: record,
        hasPrivateTag: false,
        privateFolderPrefixes: privateFolderPrefixes,
        allowPrivacyDowngrade: allowPrivacyDowngrade,
        forcePrivateSticky: forcePrivateSticky,
        externalChangeReason: externalChangeReason,
      );
      runWriteTx<void>((tx) {
        _clearDerivedTablesInTx(tx, record.fileId);
        tx.execute(
          'UPDATE vault_files SET title = ? WHERE file_id = ?',
          <Object?>[title, record.fileId],
        );
      });
      search.indexFileSync(
        record,
        plainText: body,
        isPrivate: privRes.state.isPrivate,
        title: title,
      );
      return (reviewEvent: privRes.reviewEvent);
    }

    // Binary / media / ebook / other.
    final isReferenced = privacy.isReferencedByPrivateNote(record.fileId);
    final privRes = privacy.reconcileFilePrivacy(
      file: record,
      hasPrivateTag: false,
      isReferencedByPrivate: isReferenced,
      privateFolderPrefixes: privateFolderPrefixes,
      allowPrivacyDowngrade: allowPrivacyDowngrade,
      forcePrivateSticky: forcePrivateSticky,
      externalChangeReason: externalChangeReason,
    );
    _clearDerivedTablesForFile(record.fileId);
    search.removeFileSync(record.fileId);
    return (reviewEvent: privRes.reviewEvent);
  }

  void _persistMarkdownDerivations({
    required VaultFileRecord record,
    required BfmIndexExtraction extracted,
    required String derivedTitle,
    required VaultFileLookupSnapshot lookup,
  }) {
    final doc = extracted.document;

    // Precompute link resolutions outside the write transaction.
    final resolvedLinks = <(BfmRawLinkOccurrence, LinkResolutionResult)>[
      for (final occ in extracted.linkOccurrences)
        (
          occ,
          links.resolveOccurrence(
            occ,
            sourceRelPath: record.relPath,
            snapshot: lookup,
          ),
        ),
    ];

    // Precompute deterministic task fingerprints (`normalized_text`, `occurrence_index`).
    // Layer 2 meta docs and directories configured with `excludeFromTasks` skip
    // `file_tasks` insertion while keeping `file_task_plans` intact.
    final excludeTasks =
        _rulesMatcher?.scopeForPath(record.relPath).excludeFromTasks ?? false;
    final seenTaskTextCounts = <String, int>{};
    final taskRows = <(BfmTaskItem, String, int)>[];
    if (!excludeTasks) {
      for (final task in doc.tasks) {
        final norm = normalizeTaskText(task.title);
        final occIdx = seenTaskTextCounts[norm] ?? 0;
        seenTaskTextCounts[norm] = occIdx + 1;
        taskRows.add((task, norm, occIdx));
      }
    }

    runWriteTx<void>((tx) {
      _clearDerivedTablesInTx(tx, record.fileId);

      tx.execute(
        'UPDATE vault_files SET title = ? WHERE file_id = ?',
        <Object?>[derivedTitle, record.fileId],
      );

      for (var i = 0; i < extracted.headings.length; i++) {
        final h = extracted.headings[i];
        tx.execute(
          'INSERT INTO file_headings (file_id, order_index, level, title, line_index) '
          'VALUES (?, ?, ?, ?, ?)',
          <Object?>[record.fileId, i, h.level, h.title, h.lineIndex],
        );
      }

      for (final tag in doc.tags) {
        tx.execute(
          'INSERT OR IGNORE INTO file_tags (file_id, tag) VALUES (?, ?)',
          <Object?>[record.fileId, tag],
        );
      }

      for (final (task, norm, occIdx) in taskRows) {
        tx.execute(
          'INSERT INTO file_tasks '
          '(file_id, line_index, status, title, normalized_text, occurrence_index) '
          'VALUES (?, ?, ?, ?, ?, ?)',
          <Object?>[
            record.fileId,
            task.lineIndex,
            task.status.wireValue,
            task.title,
            norm,
            occIdx,
          ],
        );
      }

      for (final (occ, res) in resolvedLinks) {
        final candidatesJson = res.candidateFileIds.isEmpty
            ? null
            : jsonEncode(res.candidateFileIds);
        tx.execute(
          'INSERT INTO file_links '
          '(source_file_id, line_index, syntax_kind, raw_target, display_text, '
          'anchor, resolution_status, target_file_id, target_legacy_id, candidates_json) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            record.fileId,
            occ.lineIndex,
            occ.kind.wireValue,
            occ.rawTarget,
            occ.displayText,
            occ.anchor,
            res.status.wireValue,
            res.targetFileId,
            occ.legacyId,
            candidatesJson,
          ],
        );
      }
    });
  }

  Future<void> _reResolveOtherMarkdownLinksForTarget(
    VaultFileRecord targetRecord,
    VaultFileLookupSnapshot snapshot,
  ) async {
    final affectedSources = <String>{
      ..._findSourcesWithMatchingBasenameLinks(targetRecord),
      for (final row in db().select(
        'SELECT DISTINCT source_file_id FROM file_links '
        "WHERE resolution_status IN ('broken', 'ambiguous')",
      ))
        row['source_file_id'] as String,
    };
    affectedSources.remove(targetRecord.fileId);
    if (affectedSources.isEmpty) {
      return;
    }
    await _reResolveLinksForSources(affectedSources, snapshot);
  }

  Set<String> _findIncomingLinkSourcesForTarget(String targetFileId) {
    final rows = db().select(
      'SELECT DISTINCT source_file_id FROM file_links '
      'WHERE source_file_id != ? '
      '  AND ('
      '    target_file_id = ? '
      '    OR ('
      '      candidates_json IS NOT NULL '
      '      AND EXISTS ('
      '        SELECT 1 FROM json_each(candidates_json) je '
      '        WHERE je.value = ?'
      '      )'
      '    )'
      '  )',
      <Object?>[targetFileId, targetFileId, targetFileId],
    );
    return rows.map((r) => r['source_file_id'] as String).toSet();
  }

  List<VaultFileRecord> _orderRecordsTextualFirst(Iterable<String> fileIds) {
    final records = <VaultFileRecord>[];
    for (final fileId in fileIds) {
      final rec = index.byId(fileId);
      if (rec != null && !rec.isDeleted) {
        records.add(rec);
      }
    }
    records.sort((a, b) {
      final aOrder = a.kind.isTextual ? 0 : 1;
      final bOrder = b.kind.isTextual ? 0 : 1;
      if (aOrder != bOrder) {
        return aOrder.compareTo(bOrder);
      }
      return a.osRelPath.compareTo(b.osRelPath);
    });
    return records;
  }

  Future<void> _reResolveLinksForSources(
    Iterable<String> sourceFileIds,
    VaultFileLookupSnapshot snapshot,
  ) async {
    for (final srcId in sourceFileIds) {
      final src = snapshot.byFileId[srcId];
      if (src == null || src.kind != VaultFileKind.markdown) {
        continue;
      }
      final body = _readDiskOrEmpty(src.osRelPath);
      final extracted = bfm.extractForIndex(body);
      final resolved = <(BfmRawLinkOccurrence, LinkResolutionResult)>[
        for (final occ in extracted.linkOccurrences)
          (
            occ,
            links.resolveOccurrence(
              occ,
              sourceRelPath: src.relPath,
              snapshot: snapshot,
            ),
          ),
      ];
      runWriteTx<void>((tx) {
        tx.execute('DELETE FROM file_links WHERE source_file_id = ?', <Object?>[
          srcId,
        ]);
        for (final (occ, res) in resolved) {
          tx.execute(
            'INSERT INTO file_links '
            '(source_file_id, line_index, syntax_kind, raw_target, display_text, '
            'anchor, resolution_status, target_file_id, target_legacy_id, candidates_json) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
            <Object?>[
              srcId,
              occ.lineIndex,
              occ.kind.wireValue,
              occ.rawTarget,
              occ.displayText,
              occ.anchor,
              res.status.wireValue,
              res.targetFileId,
              occ.legacyId,
              res.candidateFileIds.isEmpty
                  ? null
                  : jsonEncode(res.candidateFileIds),
            ],
          );
        }
      });
    }
  }

  Set<String> _findSourcesWithMatchingBasenameLinks(VaultFileRecord target) {
    final slash = target.relPath.lastIndexOf('/');
    final baseName = slash < 0
        ? target.relPath
        : target.relPath.substring(slash + 1);
    final stem = _stemOf(target.relPath);
    final keysToMatch = <String>{
      rules.canonicalKey(baseName),
      if (stem.isNotEmpty) rules.canonicalKey(stem),
      target.canonicalKey,
    };
    final rows = db().select(
      'SELECT DISTINCT source_file_id, raw_target FROM file_links '
      "WHERE syntax_kind IN ('wikilink', 'wiki_embed')",
    );
    final matched = <String>{};
    for (final row in rows) {
      final raw = row['raw_target'] as String;
      final normalizedKey = rules.canonicalKey(
        raw.replaceAll(r'\', '/').trim(),
      );
      if (keysToMatch.contains(normalizedKey)) {
        matched.add(row['source_file_id'] as String);
      }
    }
    return matched;
  }

  void _clearDerivedTablesForFile(String fileId) {
    runWriteTx<void>((tx) => _clearDerivedTablesInTx(tx, fileId));
  }

  static void _clearDerivedTablesInTx(Database tx, String fileId) {
    tx.execute('DELETE FROM file_headings WHERE file_id = ?', <Object?>[
      fileId,
    ]);
    tx.execute('DELETE FROM file_tags WHERE file_id = ?', <Object?>[fileId]);
    tx.execute('DELETE FROM file_tasks WHERE file_id = ?', <Object?>[fileId]);
    tx.execute('DELETE FROM file_links WHERE source_file_id = ?', <Object?>[
      fileId,
    ]);
  }

  String _readDiskOrEmpty(String osRelPath) {
    final file = layout.fileOf(osRelPath);
    if (!file.existsSync()) {
      return '';
    }
    return _readStringSafe(file);
  }

  static String _readStringSafe(File file) {
    final bytes = file.readAsBytesSync();
    return utf8.decode(bytes, allowMalformed: true);
  }

  static String _deriveTitle(BfmIndexExtraction extracted, String relPath) {
    final headingTitle = extracted.title?.trim();
    if (headingTitle != null && headingTitle.isNotEmpty) {
      return headingTitle;
    }
    return _stemOf(relPath);
  }

  static String _stemOf(String relPath) {
    final slash = relPath.lastIndexOf('/');
    final baseName = slash < 0 ? relPath : relPath.substring(slash + 1);
    return rules.splitStemAndExt(baseName).stem;
  }

  static String _parentDir(String osRelPath) {
    final slash = osRelPath.lastIndexOf('/');
    return slash < 0 ? '' : osRelPath.substring(0, slash);
  }

  static bool _wasPrivateFolder(String oldOsRelPath, Set<String> prefixes) {
    final key = rules.canonicalKey(rules.toLogicalRelPath(oldOsRelPath));
    if (prefixes.contains('')) {
      return true;
    }
    for (final prefix in prefixes) {
      if (prefix.isNotEmpty && key.startsWith('$prefix/')) {
        return true;
      }
    }
    return false;
  }
}

final class _FtsBatchEntry {
  const _FtsBatchEntry({
    required this.record,
    required this.plainText,
    required this.isPrivate,
    this.title,
  });

  final VaultFileRecord record;
  final String plainText;
  final bool isPrivate;
  final String? title;
}
