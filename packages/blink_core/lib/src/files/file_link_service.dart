import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../bfm/bfm_engine.dart';
import '../errors/blink_error.dart';
import '../utils/uuid_v7.dart';
import 'echo_suppressor.dart';
import 'file_hashing.dart';
import 'file_vault_derivation_models.dart';
import 'file_vault_layout.dart';
import 'file_vault_models.dart';
import 'folder_notes.dart';
import 'history_store.dart';
import 'path_rules.dart' as rules;
import 'vault_file_index.dart';
import 'vault_file_writer.dart';
import 'vault_rules.dart';

/// In-memory lookup table of active vault files for fast O(1) link resolution
/// and shortest-unique wikilink formatting (`docs/design/file-vault.md` §5).
final class VaultFileLookupSnapshot {
  VaultFileLookupSnapshot._({
    required this.byFileId,
    required this.byExactRelPath,
    required this.byCanonicalKey,
    required this.byBasenameKey,
    required this.byMdStemKey,
    required this.byLegacyEntryId,
    required this.byContentSha256,
    required this.excludedShortNameFileIds,
  });

  /// Builds a snapshot from [records], optionally applying virtual
  /// [relPathOverridesById] (used to preview post-move uniqueness) and
  /// [rulesMatcher] (excluding Layer 2 meta docs and search/link-excluded
  /// directories from short-name competition while keeping explicit paths
  /// resolvable).
  factory VaultFileLookupSnapshot.fromRecords(
    Iterable<VaultFileRecord> records, {
    Map<String, String> relPathOverridesById = const <String, String>{},
    VaultRulesMatcher? rulesMatcher,
  }) {
    final byFileId = <String, VaultFileRecord>{};
    final byExactRelPath = <String, VaultFileRecord>{};
    final byCanonicalKey = <String, List<VaultFileRecord>>{};
    final byBasenameKey = <String, List<VaultFileRecord>>{};
    final byMdStemKey = <String, List<VaultFileRecord>>{};
    final byLegacyEntryId = <String, List<VaultFileRecord>>{};
    final byContentSha256 = <String, List<VaultFileRecord>>{};
    final excludedShortNameFileIds = <String>{};

    for (final raw in records) {
      if (raw.isDeleted ||
          _isPrivateMarker(raw.osRelPath) ||
          FileVaultLayout.isRulesFilePath(raw.osRelPath)) {
        continue;
      }
      final overrideRel = relPathOverridesById[raw.fileId];
      final record = overrideRel == null ? raw : _withRelPath(raw, overrideRel);
      final scope = rulesMatcher?.scopeForPath(record.relPath);
      if (scope != null && scope.isIgnored) {
        continue;
      }
      byFileId[record.fileId] = record;
      byExactRelPath[record.relPath] = record;
      byCanonicalKey
          .putIfAbsent(record.canonicalKey, () => <VaultFileRecord>[])
          .add(record);

      final excludeShortName = scope?.excludeFromWikiShortName ?? false;
      if (excludeShortName) {
        excludedShortNameFileIds.add(record.fileId);
      } else {
        final slash = record.relPath.lastIndexOf('/');
        final baseName = slash < 0
            ? record.relPath
            : record.relPath.substring(slash + 1);
        final baseKey = rules.canonicalKey(baseName);
        byBasenameKey
            .putIfAbsent(baseKey, () => <VaultFileRecord>[])
            .add(record);

        if (record.kind == VaultFileKind.markdown) {
          final stem = _stripMarkdownExt(baseName);
          if (stem != null && stem.isNotEmpty) {
            final stemKey = rules.canonicalKey(stem);
            byMdStemKey
                .putIfAbsent(stemKey, () => <VaultFileRecord>[])
                .add(record);
          }
        }
      }

      final legacyId = record.legacyEntryId;
      if (legacyId != null && legacyId.isNotEmpty) {
        byLegacyEntryId
            .putIfAbsent(legacyId, () => <VaultFileRecord>[])
            .add(record);
      }

      final sha = record.contentSha256;
      if (sha != null && sha.isNotEmpty) {
        byContentSha256.putIfAbsent(sha, () => <VaultFileRecord>[]).add(record);
      }
    }

    for (final list in byCanonicalKey.values) {
      list.sort((a, b) => a.relPath.compareTo(b.relPath));
    }
    for (final list in byBasenameKey.values) {
      list.sort((a, b) => a.relPath.compareTo(b.relPath));
    }
    for (final list in byMdStemKey.values) {
      list.sort((a, b) => a.relPath.compareTo(b.relPath));
    }
    for (final list in byLegacyEntryId.values) {
      list.sort((a, b) => a.relPath.compareTo(b.relPath));
    }
    for (final list in byContentSha256.values) {
      list.sort((a, b) => a.relPath.compareTo(b.relPath));
    }

    return VaultFileLookupSnapshot._(
      byFileId: byFileId,
      byExactRelPath: byExactRelPath,
      byCanonicalKey: byCanonicalKey,
      byBasenameKey: byBasenameKey,
      byMdStemKey: byMdStemKey,
      byLegacyEntryId: byLegacyEntryId,
      byContentSha256: byContentSha256,
      excludedShortNameFileIds: Set<String>.unmodifiable(
        excludedShortNameFileIds,
      ),
    );
  }

  final Map<String, VaultFileRecord> byFileId;
  final Map<String, VaultFileRecord> byExactRelPath;
  final Map<String, List<VaultFileRecord>> byCanonicalKey;
  final Map<String, List<VaultFileRecord>> byBasenameKey;
  final Map<String, List<VaultFileRecord>> byMdStemKey;
  final Map<String, List<VaultFileRecord>> byLegacyEntryId;
  final Map<String, List<VaultFileRecord>> byContentSha256;

  /// `file_id`s of Layer 2 files excluded from short-name competition & default
  /// wikilink autocomplete (still resolvable by explicit path).
  final Set<String> excludedShortNameFileIds;

  static VaultFileRecord _withRelPath(VaultFileRecord r, String newRel) {
    final logical = rules.toLogicalRelPath(newRel);
    final key = rules.canonicalKey(logical);
    final ext = vaultFileExtension(newRel);
    return VaultFileRecord(
      fileId: r.fileId,
      relPath: logical,
      canonicalKey: key,
      localRelPath: logical,
      localCanonicalKey: key,
      osRelPath: newRel,
      kind: VaultFileKind.fromExtension(ext),
      ext: ext,
      byteSize: r.byteSize,
      mtimeMs: r.mtimeMs,
      contentSha256: r.contentSha256,
      title: r.title,
      createdAt: r.createdAt,
      firstSeenAtUtc: r.firstSeenAtUtc,
      deletedAtUtc: r.deletedAtUtc,
      legacyEntryId: r.legacyEntryId,
      remapReason: r.remapReason,
      pathConflictKind: r.pathConflictKind,
    );
  }

  static bool _isPrivateMarker(String osRelPath) =>
      osRelPath == FileVaultLayout.privateFolderMarker ||
      osRelPath.endsWith('/${FileVaultLayout.privateFolderMarker}');

  static String? _stripMarkdownExt(String baseName) {
    final lower = baseName.toLowerCase();
    if (lower.endsWith('.md')) {
      return baseName.substring(0, baseName.length - 3);
    }
    if (lower.endsWith('.markdown')) {
      return baseName.substring(0, baseName.length - 9);
    }
    return null;
  }
}

/// Relative-path link resolution, shortest-unique wikilink formatting,
/// two-phase in-app rename/move with atomic batch link rewrite & undo, and
/// non-mutating external move impact notices (`docs/design/file-vault.md` §5).
abstract interface class FileLinkService {
  /// Builds a current lookup snapshot of all active vault files.
  VaultFileLookupSnapshot buildLookupSnapshot();

  /// Lists candidate vault files for `[[` wikilink autocomplete.
  ///
  /// Excludes workspace meta docs and directories marked
  /// `excludeFromDefaultSearchAndLinks` unless [includeExcluded] is `true`.
  List<VaultFileRecord> listWikiLinkCandidates({
    String query = '',
    bool includeExcluded = false,
    String? excludeFileId,
    int limit = 20,
    VaultFileLookupSnapshot? snapshot,
  });

  /// Resolves one parsed [occurrence] from [sourceRelPath] against [snapshot].
  LinkResolutionResult resolveOccurrence(
    BfmRawLinkOccurrence occurrence, {
    required String sourceRelPath,
    VaultFileLookupSnapshot? snapshot,
  });

  /// Formats the shortest unambiguous wikilink target for [targetRelPath]
  /// (unique basename or stem when unique across the vault, else root-relative).
  String formatShortestWikiTarget(
    String targetRelPath, {
    bool omitMdExtension = false,
    VaultFileLookupSnapshot? snapshot,
  });

  /// Formats a standard Markdown relative path from [sourceFileRelPath]'s
  /// folder to [targetFileRelPath].
  String formatStandardRelativePath({
    required String sourceFileRelPath,
    required String targetFileRelPath,
    bool angleBracketed = false,
  });

  /// Formats an embed/link snippet for inserting [targetRelPath] into
  /// [sourceNoteRelPath] using [style].
  String formatAttachmentEmbed({
    required String targetRelPath,
    required MarkdownLinkStyle style,
    String? sourceNoteRelPath,
    String? altText,
    bool isEmbed = true,
    VaultFileLookupSnapshot? snapshot,
  });

  /// Lists outgoing derived link edges of [sourceFileId].
  List<FileLinkRecord> listOutgoingLinks(
    String sourceFileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Lists incoming backlinks pointing to [targetFileId].
  List<FileLinkRecord> listBacklinks(
    String targetFileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Lists links with [status] (`broken`, `ambiguous`, etc.).
  List<FileLinkRecord> listLinksByStatus(
    FileLinkResolutionStatus status, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Phase 1: precomputes file moves and all affected incoming + outgoing
  /// relative Markdown links without touching disk.
  Future<RenameMovePlan> planMove({
    required String fromOsRelPath,
    required String toOsRelPath,
  });

  /// Phase 2: executes [plan] atomically, optionally rewriting affected links
  /// (recorded in `HistoryStore`), and returns a batch undo handle.
  Future<MoveBatchUndoHandle> executeMove(
    RenameMovePlan plan, {
    bool updateLinks = true,
  });

  /// Phase 3: atomically reverts a previous [executeMove] batch from
  /// `HistoryStore` (appending new versions, never deleting history).
  Future<void> undoMove(MoveBatchUndoHandle handle);

  /// Computes a non-mutating advisory for an external file move detected by
  /// the scanner/watcher (never modifies files automatically).
  Future<ExternalMoveLinkNotice?> buildExternalMoveNotice(
    ScannedFileMove move, {
    required List<FileLinkRecord> previousIncomingLinks,
    required VaultFileLookupSnapshot postMoveSnapshot,
  });

  /// Applies the suggested link updates from an [ExternalMoveLinkNotice] after
  /// explicit user confirmation, returning an undo handle for the rewrites.
  Future<MoveBatchUndoHandle> applyExternalMoveNotice(
    ExternalMoveLinkNotice notice,
  );

  /// Executes a user-confirmed one-click folder-note rename after an external
  /// folder rename broke same-name status (e.g. `书单/读书.md` -> `书单/书单.md`).
  ///
  /// When [updateLinks] is `true`, updates both links currently pointing to
  /// [ExternalFolderNoteMismatch.currentOsRelPath] and any links broken when
  /// the folder was renamed from
  /// [ExternalFolderNoteMismatch.previousOsRelPath], returning a single-step
  /// undo handle.
  Future<MoveBatchUndoHandle> syncExternalFolderNoteRename(
    ExternalFolderNoteMismatch mismatch, {
    bool updateLinks = true,
    ExternalMoveLinkNotice? priorExternalMoveNotice,
  });
}

/// Callback invoked after [DefaultFileLinkService] completes a move/undo/rewrite.
typedef PostMoveReconcileCallback = Future<void> Function(
  Set<String> affectedFileIds, {
  List<PlannedFileMove> movedFiles,
});

/// Default implementation of [FileLinkService].
final class DefaultFileLinkService implements FileLinkService {
  DefaultFileLinkService({
    required this.layout,
    required this.db,
    required this.runWriteTx,
    required this.index,
    required this.writer,
    required this.history,
    required this.echo,
    required this.pathLock,
    required this.bfm,
    this.rulesProvider,
    VaultClock? clock,
    this._caseInsensitive,
    this._onAfterMove,
  }) : clock = clock ?? DateTime.now;

  final FileVaultLayout layout;
  final MainDbProvider db;
  final WriteTransactionRunner runWriteTx;
  final VaultFileIndex index;
  final VaultFileWriter writer;
  final HistoryStore history;
  final EchoSuppressor echo;
  final VaultPathLock pathLock;
  final BfmEngine bfm;
  final VaultRulesMatcher Function()? rulesProvider;
  final VaultClock clock;
  final bool? _caseInsensitive;
  final VaultPathLock _batchLock = VaultPathLock();
  int _renameTempSeq = 0;
  PostMoveReconcileCallback? _onAfterMove;

  VaultRulesMatcher? get _rulesMatcher => rulesProvider?.call();

  /// Allows [FileVault] to bind derivation after both services are constructed.
  set onAfterMove(PostMoveReconcileCallback? callback) {
    _onAfterMove = callback;
  }

  @override
  VaultFileLookupSnapshot buildLookupSnapshot() =>
      VaultFileLookupSnapshot.fromRecords(
        index.activeUnder(''),
        rulesMatcher: _rulesMatcher,
      );

  @override
  List<VaultFileRecord> listWikiLinkCandidates({
    String query = '',
    bool includeExcluded = false,
    String? excludeFileId,
    int limit = 20,
    VaultFileLookupSnapshot? snapshot,
  }) {
    if (limit <= 0) {
      return const <VaultFileRecord>[];
    }
    final lookup = snapshot ?? buildLookupSnapshot();
    final q = rules.canonicalKey(query.trim());
    final matches = <VaultFileRecord>[];
    for (final rec in lookup.byFileId.values) {
      if (excludeFileId != null && rec.fileId == excludeFileId) {
        continue;
      }
      if (!includeExcluded &&
          lookup.excludedShortNameFileIds.contains(rec.fileId)) {
        continue;
      }
      if (q.isEmpty) {
        matches.add(rec);
        continue;
      }
      final relKey = rec.canonicalKey;
      final titleKey = rec.title == null ? '' : rules.canonicalKey(rec.title!);
      if (relKey.contains(q) || titleKey.contains(q)) {
        matches.add(rec);
      }
    }
    matches.sort((a, b) {
      if (q.isNotEmpty) {
        final aBase = rules.canonicalKey(p.posix.basename(a.relPath));
        final bBase = rules.canonicalKey(p.posix.basename(b.relPath));
        final aStarts = aBase.startsWith(q) ? 0 : 1;
        final bStarts = bBase.startsWith(q) ? 0 : 1;
        if (aStarts != bStarts) return aStarts.compareTo(bStarts);
      }
      final aText = a.kind.isTextual ? 0 : 1;
      final bText = b.kind.isTextual ? 0 : 1;
      if (aText != bText) return aText.compareTo(bText);
      return a.canonicalKey.compareTo(b.canonicalKey);
    });
    if (matches.length <= limit) {
      return List<VaultFileRecord>.unmodifiable(matches);
    }
    return List<VaultFileRecord>.unmodifiable(matches.sublist(0, limit));
  }

  @override
  LinkResolutionResult resolveOccurrence(
    BfmRawLinkOccurrence occurrence, {
    required String sourceRelPath,
    VaultFileLookupSnapshot? snapshot,
  }) {
    final lookup = snapshot ?? buildLookupSnapshot();
    switch (occurrence.kind) {
      case BfmRawLinkKind.aiEmbed:
        return LinkResolutionResult(status: FileLinkResolutionStatus.derived);
      case BfmRawLinkKind.wikilink:
      case BfmRawLinkKind.wikiEmbed:
        return _resolveWikiTarget(occurrence.rawTarget, lookup);
      case BfmRawLinkKind.markdownLink:
      case BfmRawLinkKind.markdownImage:
        return _resolveStandardTarget(
          occurrence.rawTarget,
          sourceRelPath: sourceRelPath,
          lookup: lookup,
        );
      case BfmRawLinkKind.legacyEntry:
        return _resolveLegacyEntry(
          occurrence.legacyId,
          occurrence.rawTarget,
          lookup,
        );
      case BfmRawLinkKind.legacyBook:
        return _resolveLegacyBook(
          occurrence.legacyId,
          occurrence.rawTarget,
          lookup,
        );
      case BfmRawLinkKind.legacyBlob:
        return _resolveLegacyBlob(
          occurrence.legacyId,
          occurrence.rawTarget,
          lookup,
        );
    }
  }

  @override
  String formatShortestWikiTarget(
    String targetRelPath, {
    bool omitMdExtension = false,
    VaultFileLookupSnapshot? snapshot,
  }) {
    final lookup = snapshot ?? buildLookupSnapshot();
    final logical = rules.toLogicalRelPath(targetRelPath);
    final slash = logical.lastIndexOf('/');
    final baseName = slash < 0 ? logical : logical.substring(slash + 1);
    final targetRecord = lookup.byExactRelPath[logical];
    final excludedShortName =
        (targetRecord != null &&
            lookup.excludedShortNameFileIds.contains(targetRecord.fileId)) ||
        (_rulesMatcher?.scopeForPath(logical).excludeFromWikiShortName ??
            false);

    if (excludedShortName) {
      if (omitMdExtension) {
        final stem = VaultFileLookupSnapshot._stripMarkdownExt(baseName);
        if (stem != null && stem.isNotEmpty) {
          final extLen = baseName.length - stem.length;
          return logical.substring(0, logical.length - extLen);
        }
      }
      return logical;
    }

    if (omitMdExtension) {
      final stem = VaultFileLookupSnapshot._stripMarkdownExt(baseName);
      if (stem != null && stem.isNotEmpty) {
        final stemKey = rules.canonicalKey(stem);
        final stemMatches = lookup.byMdStemKey[stemKey] ?? const [];
        final baseMatches = lookup.byBasenameKey[stemKey] ?? const [];
        final distinctIds = <String>{
          for (final r in stemMatches) r.fileId,
          for (final r in baseMatches) r.fileId,
        };
        if (distinctIds.length <= 1) {
          return stem;
        }
        final extLen = baseName.length - stem.length;
        return logical.substring(0, logical.length - extLen);
      }
    }

    final baseKey = rules.canonicalKey(baseName);
    final baseMatches = lookup.byBasenameKey[baseKey] ?? const [];
    if (baseMatches.length <= 1) {
      return baseName;
    }
    return logical;
  }

  @override
  String formatStandardRelativePath({
    required String sourceFileRelPath,
    required String targetFileRelPath,
    bool angleBracketed = false,
  }) {
    final srcLogical = rules.toLogicalRelPath(sourceFileRelPath);
    final dstLogical = rules.toLogicalRelPath(targetFileRelPath);
    final srcSlash = srcLogical.lastIndexOf('/');
    final srcDir = srcSlash < 0 ? '' : srcLogical.substring(0, srcSlash);
    final rel = srcDir.isEmpty
        ? dstLogical
        : p.posix.relative(dstLogical, from: srcDir);
    if (angleBracketed) {
      return '<$rel>';
    }
    return _encodeMarkdownPath(rel);
  }

  @override
  String formatAttachmentEmbed({
    required String targetRelPath,
    required MarkdownLinkStyle style,
    String? sourceNoteRelPath,
    String? altText,
    bool isEmbed = true,
    VaultFileLookupSnapshot? snapshot,
  }) {
    final logical = rules.toLogicalRelPath(targetRelPath);
    if (style == MarkdownLinkStyle.wikilink) {
      final wikiTarget = formatShortestWikiTarget(
        logical,
        omitMdExtension: false,
        snapshot: snapshot,
      );
      final alias = (altText != null && altText.trim().isNotEmpty)
          ? '|${altText.trim()}'
          : '';
      return isEmbed ? '![[$wikiTarget$alias]]' : '[[$wikiTarget$alias]]';
    }
    final label = altText?.trim().isNotEmpty == true
        ? altText!.trim()
        : p.posix.basename(logical);
    final pathStr = sourceNoteRelPath != null && sourceNoteRelPath.isNotEmpty
        ? formatStandardRelativePath(
            sourceFileRelPath: sourceNoteRelPath,
            targetFileRelPath: logical,
          )
        : _encodeMarkdownPath(logical);
    return isEmbed ? '![$label]($pathStr)' : '[$label]($pathStr)';
  }

  @override
  List<FileLinkRecord> listOutgoingLinks(
    String sourceFileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final table = scope == PrivacyScope.normalOnly
        ? 'v_normal_file_links'
        : 'file_links';
    final rows = db().select(
      'SELECT link_id, source_file_id, line_index, syntax_kind, raw_target, '
      'display_text, anchor, resolution_status, target_file_id, '
      'target_legacy_id, candidates_json '
      'FROM $table WHERE source_file_id = ? '
      'ORDER BY line_index ASC, link_id ASC',
      <Object?>[sourceFileId],
    );
    return rows.map(_linkFromRow).toList(growable: false);
  }

  @override
  List<FileLinkRecord> listBacklinks(
    String targetFileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final table = scope == PrivacyScope.normalOnly
        ? 'v_normal_file_links'
        : 'file_links';
    final rows = db().select(
      'SELECT link_id, source_file_id, line_index, syntax_kind, raw_target, '
      'display_text, anchor, resolution_status, target_file_id, '
      'target_legacy_id, candidates_json '
      "FROM $table WHERE target_file_id = ? AND resolution_status = 'resolved' "
      'ORDER BY source_file_id ASC, line_index ASC, link_id ASC',
      <Object?>[targetFileId],
    );
    return rows.map(_linkFromRow).toList(growable: false);
  }

  @override
  List<FileLinkRecord> listLinksByStatus(
    FileLinkResolutionStatus status, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final table = scope == PrivacyScope.normalOnly
        ? 'v_normal_file_links'
        : 'file_links';
    final rows = db().select(
      'SELECT link_id, source_file_id, line_index, syntax_kind, raw_target, '
      'display_text, anchor, resolution_status, target_file_id, '
      'target_legacy_id, candidates_json '
      'FROM $table WHERE resolution_status = ? '
      'ORDER BY source_file_id ASC, line_index ASC, link_id ASC',
      <Object?>[status.wireValue],
    );
    return rows.map(_linkFromRow).toList(growable: false);
  }

  @override
  Future<RenameMovePlan> planMove({
    required String fromOsRelPath,
    required String toOsRelPath,
  }) async {
    final from = _validateMovePath(fromOsRelPath);
    final to = _validateMovePath(toOsRelPath);
    if (from == to) {
      return RenameMovePlan(
        fromOsRelPath: from,
        toOsRelPath: to,
        isDirectory: false,
        movedFiles: const <PlannedFileMove>[],
        rewrites: const <PlannedLinkRewrite>[],
      );
    }

    _assertNoLinks(from);
    _assertNoLinks(to);

    final srcAbs = layout.absolutePathOf(from);
    final srcType = FileSystemEntity.typeSync(srcAbs, followLinks: false);
    if (srcType == FileSystemEntityType.notFound) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Move source not found: $from',
      );
    }
    if (srcType == FileSystemEntityType.link) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Refusing to move symbolic link: $from',
      );
    }
    final isDirectory = srcType == FileSystemEntityType.directory;
    if (isDirectory && (to == from || to.startsWith('$from/'))) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Cannot move a folder into itself: $from -> $to',
      );
    }

    final movedFiles = <PlannedFileMove>[];
    final movedIds = <String>{};
    final companionRenames = <CompanionFileRename>[];
    if (isDirectory) {
      final activeChildren = index.activeUnder(from);
      final oldFolderName = _baseName(from);
      final newFolderName = _baseName(to);
      CompanionFileRename? folderNoteCompanion;
      if (oldFolderName != newFolderName) {
        final matcher = _rulesMatcher;
        final visibleChildren = matcher == null
            ? activeChildren
            : activeChildren
                  .where(
                    (c) => !matcher.isIgnored(c.osRelPath, isDirectory: false),
                  )
                  .toList(growable: false);
        final folderNote = findFolderNoteRecord(
          from,
          visibleChildren,
          caseInsensitive: _caseInsensitive,
        );
        if (folderNote != null) {
          final intermediateOs =
              '$to${folderNote.osRelPath.substring(from.length)}';
          final finalOs = '$to/$newFolderName.md';
          if (intermediateOs != finalOs &&
              !(matcher?.isIgnored(to, isDirectory: true) ?? false) &&
              !(matcher?.isIgnored(finalOs, isDirectory: false) ?? false)) {
            _assertCompanionTargetFree(
              fromDir: from,
              toDir: to,
              folderNote: folderNote,
              activeChildren: activeChildren,
              intermediateOs: intermediateOs,
              finalOs: finalOs,
              newFolderName: newFolderName,
            );
            folderNoteCompanion = CompanionFileRename(
              fileId: folderNote.fileId,
              oldOsRelPath: folderNote.osRelPath,
              intermediateOsRelPath: intermediateOs,
              finalOsRelPath: finalOs,
            );
            companionRenames.add(folderNoteCompanion);
          }
        }
      }

      for (final record in activeChildren) {
        final suffix = record.osRelPath.substring(from.length);
        final newOs =
            folderNoteCompanion != null &&
                record.fileId == folderNoteCompanion.fileId
            ? folderNoteCompanion.finalOsRelPath
            : '$to$suffix';
        movedIds.add(record.fileId);
        movedFiles.add(
          PlannedFileMove(
            fileId: record.fileId,
            oldOsRelPath: record.osRelPath,
            newOsRelPath: newOs,
            oldRelPath: record.relPath,
            newRelPath: rules.toLogicalRelPath(newOs),
          ),
        );
      }
    } else {
      final record = index.activeByOsRelPath(from);
      if (record == null) {
        throw BlinkException(
          code: BlinkErrorCode.notFound,
          message: 'Indexed file not found at $from',
        );
      }
      movedIds.add(record.fileId);
      movedFiles.add(
        PlannedFileMove(
          fileId: record.fileId,
          oldOsRelPath: record.osRelPath,
          newOsRelPath: to,
          oldRelPath: record.relPath,
          newRelPath: rules.toLogicalRelPath(to),
        ),
      );
    }

    // Destination occupancy check (allowing case-only rename of the exact same entity).
    final isCaseOnlySameEntity =
        rules.canonicalKey(rules.toLogicalRelPath(from)) ==
        rules.canonicalKey(rules.toLogicalRelPath(to));
    if (!isCaseOnlySameEntity) {
      final dstType = FileSystemEntity.typeSync(
        layout.absolutePathOf(to),
        followLinks: false,
      );
      if (dstType != FileSystemEntityType.notFound) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message: 'Move destination already exists: $to',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.moveTargetOccupied,
              message: 'destination occupied',
              path: to,
            ),
          ],
        );
      }
      for (final m in movedFiles) {
        final collisions = index.activeByCanonicalKeyOf(
          m.newOsRelPath,
          excludeFileId: m.fileId,
        );
        if (collisions.any((c) => !movedIds.contains(c.fileId))) {
          throw BlinkException(
            code: BlinkErrorCode.conflictPreserved,
            message:
                'Move destination collides with existing file: ${m.newOsRelPath}',
            diagnostics: <BlinkDiagnostic>[
              BlinkDiagnostic(
                code: FileVaultDiagnosticCodes.moveTargetOccupied,
                message: 'canonical key collision',
                path: m.newOsRelPath,
              ),
            ],
          );
        }
      }
    }

    final allActive = index.activeUnder('');
    final preSnapshot = VaultFileLookupSnapshot.fromRecords(
      allActive,
      rulesMatcher: _rulesMatcher,
    );
    final movedById = <String, PlannedFileMove>{
      for (final m in movedFiles) m.fileId: m,
    };
    final postSnapshot = VaultFileLookupSnapshot.fromRecords(
      allActive,
      relPathOverridesById: <String, String>{
        for (final m in movedFiles) m.fileId: m.newOsRelPath,
      },
      rulesMatcher: _rulesMatcher,
    );

    // Collect candidate Markdown files that may need rewrites:
    // 1. All Markdown files with incoming links to any moved file (from `file_links`
    //    or full markdown scan if links haven't been derived yet).
    // 2. All moved Markdown files themselves (for outgoing standard-Markdown relative links).
    final candidateSourceIds = <String>{};
    for (final m in movedFiles) {
      final record = preSnapshot.byFileId[m.fileId];
      if (record != null && record.kind == VaultFileKind.markdown) {
        candidateSourceIds.add(m.fileId);
      }
    }
    if (movedIds.isNotEmpty) {
      final idList = movedIds.toList(growable: false);
      const chunkSize = 200;
      for (var i = 0; i < idList.length; i += chunkSize) {
        final chunk = idList.sublist(
          i,
          i + chunkSize > idList.length ? idList.length : i + chunkSize,
        );
        final placeholders = List<String>.filled(chunk.length, '?').join(', ');
        final rows = db().select(
          'SELECT DISTINCT source_file_id FROM file_links '
          "WHERE resolution_status = 'resolved' AND target_file_id IN ($placeholders)",
          chunk,
        );
        for (final r in rows) {
          candidateSourceIds.add(r['source_file_id'] as String);
        }
      }
    }

    final rewrites = <PlannedLinkRewrite>[];
    final sortedSourceIds = candidateSourceIds.toList()..sort();
    for (final srcId in sortedSourceIds) {
      final srcRecord = preSnapshot.byFileId[srcId];
      if (srcRecord == null || srcRecord.kind != VaultFileKind.markdown) {
        continue;
      }
      final srcFile = layout.fileOf(srcRecord.osRelPath);
      if (!srcFile.existsSync()) {
        continue;
      }
      final body = await srcFile.readAsString();
      final extracted = bfm.extractForIndex(body);
      final movedSrc = movedById[srcId];
      final postSourceRel = movedSrc?.newRelPath ?? srcRecord.relPath;
      final postSourceOsRel = movedSrc?.newOsRelPath ?? srcRecord.osRelPath;
      final sourceParentChanged =
          movedSrc != null &&
          _parentDir(movedSrc.oldRelPath) != _parentDir(movedSrc.newRelPath);

      final fileRewrites = <PlannedLinkRewrite>[];
      for (final occ in extracted.linkOccurrences) {
        final resolved = resolveOccurrence(
          occ,
          sourceRelPath: srcRecord.relPath,
          snapshot: preSnapshot,
        );
        if (resolved.status != FileLinkResolutionStatus.resolved ||
            resolved.targetFileId == null) {
          continue;
        }
        final targetId = resolved.targetFileId!;
        final movedTarget = movedById[targetId];
        final isIncoming = movedTarget != null;
        final isOutgoingRelative =
            !isIncoming &&
            sourceParentChanged &&
            (occ.kind == BfmRawLinkKind.markdownLink ||
                occ.kind == BfmRawLinkKind.markdownImage);
        if (!isIncoming && !isOutgoingRelative) {
          continue;
        }
        final postTargetRel =
            movedTarget?.newRelPath ?? postSnapshot.byFileId[targetId]?.relPath;
        if (postTargetRel == null) {
          continue;
        }

        final newRawLink = _computeRewrittenRawLink(
          occ,
          postSourceRelPath: postSourceRel,
          postTargetRelPath: postTargetRel,
          postSnapshot: postSnapshot,
        );
        if (newRawLink == null || newRawLink == occ.rawMatch) {
          continue;
        }
        fileRewrites.add(
          PlannedLinkRewrite(
            sourceFileId: srcId,
            sourceOsRelPath: srcRecord.osRelPath,
            postMoveSourceOsRelPath: postSourceOsRel,
            lineIndex: occ.lineIndex,
            startOffset: occ.startOffset,
            endOffset: occ.endOffset,
            syntaxKind: occ.kind,
            direction: isIncoming
                ? LinkRewriteDirection.incoming
                : LinkRewriteDirection.outgoingRelative,
            oldRawLink: occ.rawMatch,
            newRawLink: newRawLink,
          ),
        );
      }
      rewrites.addAll(_coalesceNestedRewrites(fileRewrites));
    }

    return RenameMovePlan(
      fromOsRelPath: from,
      toOsRelPath: to,
      isDirectory: isDirectory,
      movedFiles: movedFiles,
      rewrites: rewrites,
      companionRenames: companionRenames,
    );
  }

  @override
  Future<MoveBatchUndoHandle> executeMove(
    RenameMovePlan plan, {
    bool updateLinks = true,
  }) async {
    return _batchLock.run('', () => _executeMoveLocked(plan, updateLinks));
  }

  Future<MoveBatchUndoHandle> _executeMoveLocked(
    RenameMovePlan plan,
    bool updateLinks,
  ) async {
    final from = _validateMovePath(plan.fromOsRelPath);
    final to = _validateMovePath(plan.toOsRelPath);
    if (from == to) {
      return MoveBatchUndoHandle(
        batchId: generateUuidV7(timestamp: clock()),
        fromOsRelPath: from,
        toOsRelPath: to,
        isDirectory: plan.isDirectory,
        movedFiles: plan.movedFiles,
        rewrittenFiles: const <FileRewriteSnapshot>[],
        executedAtUtc: clock().toUtc(),
      );
    }

    final srcAbs = layout.absolutePathOf(from);
    final srcType = FileSystemEntity.typeSync(srcAbs, followLinks: false);
    if (srcType == FileSystemEntityType.notFound) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Move source vanished before execution: $from',
      );
    }

    // Group rewrites by source file and verify current disk content BEFORE
    // mutating anything on disk.
    final rewritesByFile = <String, List<PlannedLinkRewrite>>{};
    if (updateLinks) {
      for (final rw in plan.rewrites) {
        rewritesByFile
            .putIfAbsent(rw.sourceFileId, () => <PlannedLinkRewrite>[])
            .add(rw);
      }
    }

    final preparedRewrites = <_PreparedFileRewrite>[];
    for (final entry in rewritesByFile.entries) {
      final fileId = entry.key;
      final list = List<PlannedLinkRewrite>.of(entry.value)
        ..sort((a, b) => b.startOffset.compareTo(a.startOffset));
      final preOsRel = list.first.sourceOsRelPath;
      final postOsRel = list.first.postMoveSourceOsRelPath;
      final file = layout.fileOf(preOsRel);
      if (!file.existsSync()) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message: 'Affected file missing before rewrite: $preOsRel',
        );
      }
      final beforeBytes = await file.readAsBytes();
      final beforeSha = sha256OfBytes(beforeBytes);
      final beforeText = utf8.decode(beforeBytes);
      final updatedText = _applyRewritesToText(beforeText, list, preOsRel);
      final afterBytes = Uint8List.fromList(utf8.encode(updatedText));
      final afterSha = sha256OfBytes(afterBytes);
      if (afterSha == beforeSha) {
        continue;
      }
      preparedRewrites.add(
        _PreparedFileRewrite(
          fileId: fileId,
          postOsRelPath: postOsRel,
          beforeBytes: beforeBytes,
          beforeSha256: beforeSha,
          afterBytes: afterBytes,
          afterSha256: afterSha,
        ),
      );
    }

    // Ensure every pre-rewrite version is archived in HistoryStore before we rewrite.
    for (final prep in preparedRewrites) {
      await history.recordTextVersion(
        fileId: prep.fileId,
        bytes: prep.beforeBytes,
        origin: RevisionOrigin.app,
        sha256: prep.beforeSha256,
      );
    }

    // Perform the disk move + VaultFileIndex update under the shared path lock
    // (released before writer.writeBytes acquires per-file path locks).
    await pathLock.run('', () async {
      await _moveEntityOnDisk(
        fromOsRelPath: from,
        toOsRelPath: to,
        isDirectory: plan.isDirectory,
        movedFiles: plan.movedFiles,
        companionRenames: plan.companionRenames,
      );

      runWriteTx<void>((_) {
        if (plan.isDirectory) {
          index.movePrefix(from, to);
          for (final companion in plan.companionRenames) {
            index.move(companion.fileId, companion.finalOsRelPath);
          }
        } else if (plan.movedFiles.isNotEmpty) {
          index.move(plan.movedFiles.single.fileId, to);
        }
      });
    });

    // Apply all Markdown link rewrites atomically; roll back on error.
    final writtenSnapshots = <FileRewriteSnapshot>[];
    final appliedPreps = <_PreparedFileRewrite>[];
    try {
      for (final prep in preparedRewrites) {
        final writeRes = await writer.writeBytes(
          prep.postOsRelPath,
          prep.afterBytes,
          expectedBaseSha256: prep.beforeSha256,
          origin: RevisionOrigin.app,
        );
        appliedPreps.add(prep);
        writtenSnapshots.add(
          FileRewriteSnapshot(
            fileId: prep.fileId,
            osRelPath: prep.postOsRelPath,
            beforeSha256: prep.beforeSha256,
            afterSha256: writeRes.sha256,
          ),
        );
      }
    } catch (_) {
      // Best-effort rollback of already rewritten files and the disk move.
      for (final applied in appliedPreps.reversed) {
        try {
          await writer.writeBytes(
            applied.postOsRelPath,
            applied.beforeBytes,
            origin: RevisionOrigin.app,
          );
        } catch (_) {}
      }
      try {
        await pathLock.run('', () async {
          await _moveEntityOnDisk(
            fromOsRelPath: to,
            toOsRelPath: from,
            isDirectory: plan.isDirectory,
            movedFiles: plan.movedFiles
                .map(
                  (m) => PlannedFileMove(
                    fileId: m.fileId,
                    oldOsRelPath: m.newOsRelPath,
                    newOsRelPath: m.oldOsRelPath,
                    oldRelPath: m.newRelPath,
                    newRelPath: m.oldRelPath,
                  ),
                )
                .toList(growable: false),
            companionRenames: plan.companionRenames,
            reverseCompanions: true,
          );
          runWriteTx<void>((_) {
            if (plan.isDirectory) {
              for (final companion in plan.companionRenames.reversed) {
                index.move(companion.fileId, companion.intermediateOsRelPath);
              }
              index.movePrefix(to, from);
            } else if (plan.movedFiles.isNotEmpty) {
              index.move(plan.movedFiles.single.fileId, from);
            }
          });
        });
      } catch (_) {}
      rethrow;
    }

    final affectedIds = <String>{
      for (final m in plan.movedFiles) m.fileId,
      for (final s in writtenSnapshots) s.fileId,
    };
    await _onAfterMove?.call(affectedIds, movedFiles: plan.movedFiles);

    return MoveBatchUndoHandle(
      batchId: generateUuidV7(timestamp: clock()),
      fromOsRelPath: from,
      toOsRelPath: to,
      isDirectory: plan.isDirectory,
      movedFiles: plan.movedFiles,
      rewrittenFiles: writtenSnapshots,
      executedAtUtc: clock().toUtc(),
      companionRenames: plan.companionRenames,
    );
  }

  @override
  Future<void> undoMove(MoveBatchUndoHandle handle) async {
    return _batchLock.run('', () => _undoMoveLocked(handle));
  }

  Future<void> _undoMoveLocked(MoveBatchUndoHandle handle) async {
    final hasDiskMove = handle.fromOsRelPath != handle.toOsRelPath;
    if (hasDiskMove) {
      final currentAbs = layout.absolutePathOf(handle.toOsRelPath);
      if (FileSystemEntity.typeSync(currentAbs, followLinks: false) ==
          FileSystemEntityType.notFound) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message:
              'Cannot undo move: current target missing at ${handle.toOsRelPath}',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.moveUndoConflict,
              message: 'moved entity missing',
              path: handle.toOsRelPath,
            ),
          ],
        );
      }
      final isCaseOnly =
          rules.canonicalKey(rules.toLogicalRelPath(handle.fromOsRelPath)) ==
          rules.canonicalKey(rules.toLogicalRelPath(handle.toOsRelPath));
      if (!isCaseOnly &&
          FileSystemEntity.typeSync(
                layout.absolutePathOf(handle.fromOsRelPath),
                followLinks: false,
              ) !=
              FileSystemEntityType.notFound) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message:
              'Cannot undo move: original path is now occupied (${handle.fromOsRelPath})',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.moveUndoConflict,
              message: 'original path occupied',
              path: handle.fromOsRelPath,
            ),
          ],
        );
      }
      for (final companion in handle.companionRenames) {
        final finalAbs = layout.absolutePathOf(companion.finalOsRelPath);
        if (FileSystemEntity.typeSync(finalAbs, followLinks: false) ==
            FileSystemEntityType.notFound) {
          throw BlinkException(
            code: BlinkErrorCode.conflictPreserved,
            message:
                'Cannot undo move: companion folder note missing at '
                '${companion.finalOsRelPath}',
            diagnostics: <BlinkDiagnostic>[
              BlinkDiagnostic(
                code: FileVaultDiagnosticCodes.moveUndoConflict,
                message: 'companion folder note missing',
                path: companion.finalOsRelPath,
              ),
            ],
          );
        }
        final isCompanionCaseOnly =
            rules.canonicalKey(
              rules.toLogicalRelPath(companion.finalOsRelPath),
            ) ==
            rules.canonicalKey(
              rules.toLogicalRelPath(companion.intermediateOsRelPath),
            );
        if (!isCompanionCaseOnly &&
            FileSystemEntity.typeSync(
                  layout.absolutePathOf(companion.intermediateOsRelPath),
                  followLinks: false,
                ) !=
                FileSystemEntityType.notFound) {
          throw BlinkException(
            code: BlinkErrorCode.conflictPreserved,
            message:
                'Cannot undo move: original folder note slot occupied at '
                '${companion.intermediateOsRelPath}',
            diagnostics: <BlinkDiagnostic>[
              BlinkDiagnostic(
                code: FileVaultDiagnosticCodes.moveUndoConflict,
                message: 'companion folder note path occupied',
                path: companion.intermediateOsRelPath,
              ),
            ],
          );
        }
      }
    }

    // Verify all rewritten files still match `afterSha256` and `beforeSha256`
    // is available in HistoryStore BEFORE modifying anything.
    final toRestore = <(FileRewriteSnapshot, Uint8List)>[];
    for (final snap in handle.rewrittenFiles) {
      final diskFile = layout.fileOf(snap.osRelPath);
      if (!diskFile.existsSync()) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message: 'Cannot undo: rewritten file missing at ${snap.osRelPath}',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.moveUndoConflict,
              message: 'rewritten file missing',
              path: snap.osRelPath,
            ),
          ],
        );
      }
      final currentSha = sha256OfFileSync(diskFile);
      if (currentSha != snap.afterSha256) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message:
              'Cannot undo: ${snap.osRelPath} was modified after the batch move',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.moveUndoConflict,
              message: 'file changed since batch execution',
              path: snap.osRelPath,
            ),
          ],
        );
      }
      final beforeBytes = await history.readContent(snap.beforeSha256);
      if (beforeBytes == null) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message:
              'Cannot undo: previous version ${snap.beforeSha256} missing from history',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.moveUndoConflict,
              message: 'history content missing',
              path: snap.osRelPath,
            ),
          ],
        );
      }
      toRestore.add((snap, beforeBytes));
    }

    // 1. Restore all rewritten files to their exact pre-batch bytes (writing a
    //    new revision in HistoryStore without deleting history).
    for (final (snap, beforeBytes) in toRestore) {
      await writer.writeBytes(
        snap.osRelPath,
        beforeBytes,
        expectedBaseSha256: snap.afterSha256,
        origin: RevisionOrigin.app,
      );
    }

    // 2. Move the file or folder back to its original path.
    final reversedMoves = handle.movedFiles
        .map(
          (m) => PlannedFileMove(
            fileId: m.fileId,
            oldOsRelPath: m.newOsRelPath,
            newOsRelPath: m.oldOsRelPath,
            oldRelPath: m.newRelPath,
            newRelPath: m.oldRelPath,
          ),
        )
        .toList(growable: false);

    if (hasDiskMove) {
      await pathLock.run('', () async {
        await _moveEntityOnDisk(
          fromOsRelPath: handle.toOsRelPath,
          toOsRelPath: handle.fromOsRelPath,
          isDirectory: handle.isDirectory,
          movedFiles: reversedMoves,
          companionRenames: handle.companionRenames,
          reverseCompanions: true,
        );
        runWriteTx<void>((_) {
          if (handle.isDirectory) {
            for (final companion in handle.companionRenames.reversed) {
              index.move(companion.fileId, companion.intermediateOsRelPath);
            }
            index.movePrefix(handle.toOsRelPath, handle.fromOsRelPath);
          } else if (handle.movedFiles.isNotEmpty) {
            index.move(handle.movedFiles.single.fileId, handle.fromOsRelPath);
          }
        });
      });
    }

    final affectedIds = <String>{
      for (final m in handle.movedFiles) m.fileId,
      for (final s in handle.rewrittenFiles) s.fileId,
    };
    await _onAfterMove?.call(affectedIds, movedFiles: reversedMoves);
  }

  @override
  Future<ExternalMoveLinkNotice?> buildExternalMoveNotice(
    ScannedFileMove move, {
    required List<FileLinkRecord> previousIncomingLinks,
    required VaultFileLookupSnapshot postMoveSnapshot,
  }) async {
    final movedRecord = postMoveSnapshot.byFileId[move.fileId];
    if (movedRecord == null) {
      return null;
    }
    final oldRel = rules.toLogicalRelPath(move.fromOsRelPath);
    final newRel = movedRecord.relPath;
    if (oldRel == newRel) {
      return null;
    }

    // Reconstruct pre-move snapshot for this file so we know what each link
    // previously resolved to before the external rename.
    final preSnapshot = VaultFileLookupSnapshot.fromRecords(
      postMoveSnapshot.byFileId.values,
      relPathOverridesById: <String, String>{move.fileId: move.fromOsRelPath},
      rulesMatcher: _rulesMatcher,
    );

    final suggested = <PlannedLinkRewrite>[];
    final seenSources = <String>{};

    // 1. Incoming references from other notes that previously resolved to move.fileId.
    for (final link in previousIncomingLinks) {
      if (!seenSources.add(link.sourceFileId)) {
        continue;
      }
      final srcRecord = postMoveSnapshot.byFileId[link.sourceFileId];
      if (srcRecord == null || srcRecord.kind != VaultFileKind.markdown) {
        continue;
      }
      final file = layout.fileOf(srcRecord.osRelPath);
      if (!file.existsSync()) {
        continue;
      }
      final body = await file.readAsString();
      final extracted = bfm.extractForIndex(body);
      final srcPreRel = srcRecord.fileId == move.fileId
          ? oldRel
          : srcRecord.relPath;
      for (final occ in extracted.linkOccurrences) {
        final preRes = resolveOccurrence(
          occ,
          sourceRelPath: srcPreRel,
          snapshot: preSnapshot,
        );
        if (preRes.status != FileLinkResolutionStatus.resolved ||
            preRes.targetFileId != move.fileId) {
          continue;
        }
        final postRes = resolveOccurrence(
          occ,
          sourceRelPath: srcRecord.relPath,
          snapshot: postMoveSnapshot,
        );
        if (postRes.status == FileLinkResolutionStatus.resolved &&
            postRes.targetFileId == move.fileId) {
          continue; // Still resolves cleanly (e.g. unique short wikilink).
        }
        final newRawLink = _computeRewrittenRawLink(
          occ,
          postSourceRelPath: srcRecord.relPath,
          postTargetRelPath: newRel,
          postSnapshot: postMoveSnapshot,
        );
        if (newRawLink != null && newRawLink != occ.rawMatch) {
          suggested.add(
            PlannedLinkRewrite(
              sourceFileId: srcRecord.fileId,
              sourceOsRelPath: srcRecord.osRelPath,
              postMoveSourceOsRelPath: srcRecord.osRelPath,
              lineIndex: occ.lineIndex,
              startOffset: occ.startOffset,
              endOffset: occ.endOffset,
              syntaxKind: occ.kind,
              direction: LinkRewriteDirection.incoming,
              oldRawLink: occ.rawMatch,
              newRawLink: newRawLink,
            ),
          );
        }
      }
    }

    // 2. Outgoing standard-Markdown relative links in the externally moved note.
    if (movedRecord.kind == VaultFileKind.markdown &&
        _parentDir(oldRel) != _parentDir(newRel)) {
      final movedFile = layout.fileOf(movedRecord.osRelPath);
      if (movedFile.existsSync()) {
        final body = await movedFile.readAsString();
        final extracted = bfm.extractForIndex(body);
        for (final occ in extracted.linkOccurrences) {
          if (occ.kind != BfmRawLinkKind.markdownLink &&
              occ.kind != BfmRawLinkKind.markdownImage) {
            continue;
          }
          final preRes = resolveOccurrence(
            occ,
            sourceRelPath: oldRel,
            snapshot: preSnapshot,
          );
          if (preRes.status != FileLinkResolutionStatus.resolved ||
              preRes.targetFileId == null ||
              preRes.targetFileId == move.fileId) {
            continue;
          }
          final targetRecord = postMoveSnapshot.byFileId[preRes.targetFileId!];
          if (targetRecord == null) {
            continue;
          }
          final newRawLink = _computeRewrittenRawLink(
            occ,
            postSourceRelPath: newRel,
            postTargetRelPath: targetRecord.relPath,
            postSnapshot: postMoveSnapshot,
          );
          if (newRawLink != null && newRawLink != occ.rawMatch) {
            suggested.add(
              PlannedLinkRewrite(
                sourceFileId: movedRecord.fileId,
                sourceOsRelPath: movedRecord.osRelPath,
                postMoveSourceOsRelPath: movedRecord.osRelPath,
                lineIndex: occ.lineIndex,
                startOffset: occ.startOffset,
                endOffset: occ.endOffset,
                syntaxKind: occ.kind,
                direction: LinkRewriteDirection.outgoingRelative,
                oldRawLink: occ.rawMatch,
                newRawLink: newRawLink,
              ),
            );
          }
        }
      }
    }

    if (suggested.isEmpty) {
      return null;
    }
    final coalescedByFile = <PlannedLinkRewrite>[];
    final bySource = <String, List<PlannedLinkRewrite>>{};
    for (final rw in suggested) {
      bySource
          .putIfAbsent(rw.sourceFileId, () => <PlannedLinkRewrite>[])
          .add(rw);
    }
    for (final list in bySource.values) {
      coalescedByFile.addAll(_coalesceNestedRewrites(list));
    }
    return ExternalMoveLinkNotice(
      movedFileId: move.fileId,
      oldOsRelPath: move.fromOsRelPath,
      newOsRelPath: move.toOsRelPath,
      suggestedRewrites: coalescedByFile,
    );
  }

  @override
  Future<MoveBatchUndoHandle> applyExternalMoveNotice(
    ExternalMoveLinkNotice notice,
  ) async {
    return _batchLock.run('', () async {
      final rewritesByFile = <String, List<PlannedLinkRewrite>>{};
      for (final rw in notice.suggestedRewrites) {
        rewritesByFile
            .putIfAbsent(rw.sourceFileId, () => <PlannedLinkRewrite>[])
            .add(rw);
      }

      final prepared = <_PreparedFileRewrite>[];
      for (final entry in rewritesByFile.entries) {
        final list = List<PlannedLinkRewrite>.of(entry.value)
          ..sort((a, b) => b.startOffset.compareTo(a.startOffset));
        final osRel = list.first.postMoveSourceOsRelPath;
        final file = layout.fileOf(osRel);
        if (!file.existsSync()) {
          continue;
        }
        final beforeBytes = await file.readAsBytes();
        final beforeSha = sha256OfBytes(beforeBytes);
        final beforeText = utf8.decode(beforeBytes);
        final updatedText = _applyRewritesToText(beforeText, list, osRel);
        final afterBytes = Uint8List.fromList(utf8.encode(updatedText));
        final afterSha = sha256OfBytes(afterBytes);
        if (afterSha == beforeSha) {
          continue;
        }
        prepared.add(
          _PreparedFileRewrite(
            fileId: entry.key,
            postOsRelPath: osRel,
            beforeBytes: beforeBytes,
            beforeSha256: beforeSha,
            afterBytes: afterBytes,
            afterSha256: afterSha,
          ),
        );
      }

      final snapshots = <FileRewriteSnapshot>[];
      for (final prep in prepared) {
        await history.recordTextVersion(
          fileId: prep.fileId,
          bytes: prep.beforeBytes,
          origin: RevisionOrigin.app,
          sha256: prep.beforeSha256,
        );
        final res = await writer.writeBytes(
          prep.postOsRelPath,
          prep.afterBytes,
          expectedBaseSha256: prep.beforeSha256,
          origin: RevisionOrigin.app,
        );
        snapshots.add(
          FileRewriteSnapshot(
            fileId: prep.fileId,
            osRelPath: prep.postOsRelPath,
            beforeSha256: prep.beforeSha256,
            afterSha256: res.sha256,
          ),
        );
      }

      final affectedIds = snapshots.map((s) => s.fileId).toSet();
      if (affectedIds.isNotEmpty) {
        await _onAfterMove?.call(affectedIds);
      }

      return MoveBatchUndoHandle(
        batchId: generateUuidV7(timestamp: clock()),
        fromOsRelPath: notice.newOsRelPath,
        toOsRelPath: notice.newOsRelPath,
        isDirectory: false,
        movedFiles: const <PlannedFileMove>[],
        rewrittenFiles: snapshots,
        executedAtUtc: clock().toUtc(),
      );
    });
  }

  @override
  Future<MoveBatchUndoHandle> syncExternalFolderNoteRename(
    ExternalFolderNoteMismatch mismatch, {
    bool updateLinks = true,
    ExternalMoveLinkNotice? priorExternalMoveNotice,
  }) async {
    final currentRecord = index.byId(mismatch.fileId);
    if (currentRecord == null ||
        currentRecord.isDeleted ||
        rules.toLogicalRelPath(currentRecord.osRelPath) !=
            rules.toLogicalRelPath(mismatch.currentOsRelPath)) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message:
            'Folder note is no longer at ${mismatch.currentOsRelPath}; '
            'cannot sync rename',
      );
    }

    final matcher = _rulesMatcher;
    if (matcher != null &&
        (matcher.isIgnored(mismatch.currentOsRelPath, isDirectory: false) ||
            matcher.isIgnored(
              mismatch.currentFolderOsRelPath,
              isDirectory: true,
            ) ||
            matcher.isIgnored(
              mismatch.suggestedOsRelPath,
              isDirectory: false,
            ))) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message:
            'Folder note sync path is excluded by workspace ignore rules: '
            '${mismatch.suggestedOsRelPath}',
      );
    }

    final basePlan = await planMove(
      fromOsRelPath: mismatch.currentOsRelPath,
      toOsRelPath: mismatch.suggestedOsRelPath,
    );
    if (!updateLinks) {
      return executeMove(basePlan, updateLinks: false);
    }

    // Also rescue links that already broke during the external folder rename
    // (e.g. `[[旧目录/旧目录]]` or `[导读](旧目录/旧目录.md)`) so one click
    // brings both still-resolved and broken references up to the synced path.
    final allActive = index.activeUnder('');
    final currentSnapshot = VaultFileLookupSnapshot.fromRecords(
      allActive,
      rulesMatcher: matcher,
    );
    final preExternalSnapshot = VaultFileLookupSnapshot.fromRecords(
      allActive,
      relPathOverridesById: <String, String>{
        mismatch.fileId: mismatch.previousOsRelPath,
      },
      rulesMatcher: matcher,
    );
    final postSyncSnapshot = VaultFileLookupSnapshot.fromRecords(
      allActive,
      relPathOverridesById: <String, String>{
        mismatch.fileId: mismatch.suggestedOsRelPath,
      },
      rulesMatcher: matcher,
    );
    final postTargetRel = rules.toLogicalRelPath(mismatch.suggestedOsRelPath);

    final candidateSourceIds = <String>{
      for (final row in db().select(
        'SELECT DISTINCT source_file_id FROM file_links '
        "WHERE resolution_status IN ('broken', 'ambiguous')",
      ))
        row['source_file_id'] as String,
      if (priorExternalMoveNotice != null)
        for (final rw in priorExternalMoveNotice.suggestedRewrites)
          rw.sourceFileId,
    };

    final existingSpansByFile = <String, Set<(int, int)>>{};
    for (final rw in basePlan.rewrites) {
      existingSpansByFile
          .putIfAbsent(rw.sourceFileId, () => <(int, int)>{})
          .add((rw.startOffset, rw.endOffset));
    }

    final rescuedByFile = <String, List<PlannedLinkRewrite>>{};
    final sortedCandidates = candidateSourceIds.toList()..sort();
    for (final srcId in sortedCandidates) {
      final srcRecord = currentSnapshot.byFileId[srcId];
      if (srcRecord == null || srcRecord.kind != VaultFileKind.markdown) {
        continue;
      }
      final srcFile = layout.fileOf(srcRecord.osRelPath);
      if (!srcFile.existsSync()) {
        continue;
      }
      final body = await srcFile.readAsString();
      final extracted = bfm.extractForIndex(body);
      final isSelf = srcId == mismatch.fileId;
      final postSourceRel = isSelf ? postTargetRel : srcRecord.relPath;
      final postSourceOsRel = isSelf
          ? mismatch.suggestedOsRelPath
          : srcRecord.osRelPath;
      final existingSpans = existingSpansByFile[srcId] ?? const <(int, int)>{};

      // If `srcRecord` lives inside the renamed folder, also test pre-external
      // relative path resolution from its previous folder location.
      String? srcPreExternalRel;
      if (isSelf) {
        srcPreExternalRel = rules.toLogicalRelPath(mismatch.previousOsRelPath);
      } else if (srcRecord.osRelPath.startsWith(
        '${mismatch.currentFolderOsRelPath}/',
      )) {
        final suffix = srcRecord.osRelPath.substring(
          mismatch.currentFolderOsRelPath.length,
        );
        srcPreExternalRel = rules.toLogicalRelPath(
          '${mismatch.previousFolderOsRelPath}$suffix',
        );
      }

      for (final occ in extracted.linkOccurrences) {
        if (existingSpans.contains((occ.startOffset, occ.endOffset))) {
          continue;
        }
        final currentRes = resolveOccurrence(
          occ,
          sourceRelPath: srcRecord.relPath,
          snapshot: currentSnapshot,
        );
        if (currentRes.status == FileLinkResolutionStatus.resolved) {
          // Already resolves to an active file (either handled by basePlan or
          // intentionally targeting another note).
          continue;
        }
        var preRes = resolveOccurrence(
          occ,
          sourceRelPath: srcRecord.relPath,
          snapshot: preExternalSnapshot,
        );
        if ((preRes.status != FileLinkResolutionStatus.resolved ||
                preRes.targetFileId != mismatch.fileId) &&
            srcPreExternalRel != null) {
          preRes = resolveOccurrence(
            occ,
            sourceRelPath: srcPreExternalRel,
            snapshot: preExternalSnapshot,
          );
        }
        if (preRes.status != FileLinkResolutionStatus.resolved ||
            preRes.targetFileId != mismatch.fileId) {
          continue;
        }
        final newRawLink = _computeRewrittenRawLink(
          occ,
          postSourceRelPath: postSourceRel,
          postTargetRelPath: postTargetRel,
          postSnapshot: postSyncSnapshot,
        );
        if (newRawLink == null || newRawLink == occ.rawMatch) {
          continue;
        }
        rescuedByFile
            .putIfAbsent(srcId, () => <PlannedLinkRewrite>[])
            .add(
              PlannedLinkRewrite(
                sourceFileId: srcId,
                sourceOsRelPath: srcRecord.osRelPath,
                postMoveSourceOsRelPath: postSourceOsRel,
                lineIndex: occ.lineIndex,
                startOffset: occ.startOffset,
                endOffset: occ.endOffset,
                syntaxKind: occ.kind,
                direction: LinkRewriteDirection.incoming,
                oldRawLink: occ.rawMatch,
                newRawLink: newRawLink,
              ),
            );
      }
    }

    if (rescuedByFile.isEmpty) {
      return executeMove(basePlan, updateLinks: true);
    }

    final mergedByFile = <String, List<PlannedLinkRewrite>>{};
    for (final rw in basePlan.rewrites) {
      mergedByFile
          .putIfAbsent(rw.sourceFileId, () => <PlannedLinkRewrite>[])
          .add(rw);
    }
    for (final entry in rescuedByFile.entries) {
      mergedByFile
          .putIfAbsent(entry.key, () => <PlannedLinkRewrite>[])
          .addAll(entry.value);
    }
    final mergedRewrites = <PlannedLinkRewrite>[];
    final sortedKeys = mergedByFile.keys.toList()..sort();
    for (final key in sortedKeys) {
      mergedRewrites.addAll(_coalesceNestedRewrites(mergedByFile[key]!));
    }

    final effectivePlan = RenameMovePlan(
      fromOsRelPath: basePlan.fromOsRelPath,
      toOsRelPath: basePlan.toOsRelPath,
      isDirectory: basePlan.isDirectory,
      movedFiles: basePlan.movedFiles,
      rewrites: mergedRewrites,
      companionRenames: basePlan.companionRenames,
    );
    return executeMove(effectivePlan, updateLinks: true);
  }

  // ---------------------------------------------------------------------------
  // Resolution helpers
  // ---------------------------------------------------------------------------

  LinkResolutionResult _resolveWikiTarget(
    String rawTarget,
    VaultFileLookupSnapshot lookup,
  ) {
    final cleaned = rawTarget.replaceAll(r'\', '/').trim();
    if (cleaned.isEmpty) {
      return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
    }
    var trimmed = cleaned;
    while (trimmed.startsWith('/')) {
      trimmed = trimmed.substring(1);
    }
    while (trimmed.startsWith('./')) {
      trimmed = trimmed.substring(2);
    }
    if (trimmed.isEmpty) {
      return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
    }
    final String logical;
    try {
      logical = rules.toLogicalRelPath(trimmed, windows: false);
    } on ArgumentError {
      return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
    }
    if (logical.isEmpty) {
      return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
    }

    // Step 1: exact vault-root relative path (exact NFC, then canonicalKey;
    // if no markdown extension given, also try `.md` / `.markdown`).
    // When target is a bare short name (no `/`) and a root-level match is
    // excluded from short-name competition (e.g. root `AGENTS.md` / `README.md`
    // meta doc), defer it behind non-excluded Step 2 short-name matches so
    // meta docs never steal or collide with ordinary note short names.
    LinkResolutionResult? deferredExcludedRootHit;
    LinkResolutionResult? acceptDirect(LinkResolutionResult candidate) {
      if (logical.contains('/')) {
        return candidate;
      }
      final targetId = candidate.targetFileId;
      final isExcludedRoot =
          candidate.status == FileLinkResolutionStatus.resolved &&
          targetId != null &&
          lookup.excludedShortNameFileIds.contains(targetId);
      if (isExcludedRoot) {
        deferredExcludedRootHit ??= candidate;
        return null;
      }
      return candidate;
    }

    final exactHit = lookup.byExactRelPath[logical];
    if (exactHit != null) {
      final res = acceptDirect(
        LinkResolutionResult(
          status: FileLinkResolutionStatus.resolved,
          targetFileId: exactHit.fileId,
        ),
      );
      if (res != null) return res;
    }
    final key = rules.canonicalKey(logical);
    final keyMatches = lookup.byCanonicalKey[key];
    if (keyMatches != null && keyMatches.isNotEmpty) {
      final res = acceptDirect(_singleOrAmbiguous(keyMatches, rawTarget));
      if (res != null) return res;
    }

    final lower = logical.toLowerCase();
    if (!lower.endsWith('.md') && !lower.endsWith('.markdown')) {
      final mdExact = lookup.byExactRelPath['$logical.md'];
      final markdownExact = lookup.byExactRelPath['$logical.markdown'];
      if (mdExact != null && markdownExact == null) {
        final res = acceptDirect(
          LinkResolutionResult(
            status: FileLinkResolutionStatus.resolved,
            targetFileId: mdExact.fileId,
          ),
        );
        if (res != null) return res;
      }
      if (markdownExact != null && mdExact == null) {
        final res = acceptDirect(
          LinkResolutionResult(
            status: FileLinkResolutionStatus.resolved,
            targetFileId: markdownExact.fileId,
          ),
        );
        if (res != null) return res;
      }
      final combined = <VaultFileRecord>[
        ...?lookup.byCanonicalKey[rules.canonicalKey('$logical.md')],
        ...?lookup.byCanonicalKey[rules.canonicalKey('$logical.markdown')],
      ];
      if (combined.isNotEmpty) {
        final res = acceptDirect(_singleOrAmbiguous(combined, rawTarget));
        if (res != null) return res;
      }
    }

    // Step 2: vault-wide unique filename (only when target has no `/`).
    if (!logical.contains('/')) {
      final candidatesById = <String, VaultFileRecord>{};
      for (final r in lookup.byBasenameKey[key] ?? const <VaultFileRecord>[]) {
        candidatesById[r.fileId] = r;
      }
      if (!lower.endsWith('.md') && !lower.endsWith('.markdown')) {
        for (final r in lookup.byMdStemKey[key] ?? const <VaultFileRecord>[]) {
          candidatesById[r.fileId] = r;
        }
      }
      if (candidatesById.isNotEmpty) {
        final candidates = candidatesById.values.toList()
          ..sort((a, b) => a.relPath.compareTo(b.relPath));
        return _singleOrAmbiguous(candidates, rawTarget);
      }
    }

    if (deferredExcludedRootHit != null) {
      return deferredExcludedRootHit!;
    }

    return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
  }

  LinkResolutionResult _resolveStandardTarget(
    String rawTarget, {
    required String sourceRelPath,
    required VaultFileLookupSnapshot lookup,
  }) {
    final decoded = _safeDecodeUriComponent(rawTarget)
        .replaceAll(r'\', '/')
        .trim();
    if (decoded.isEmpty) {
      return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
    }
    // Reject absolute OS paths / drive paths.
    if (decoded.startsWith('/') ||
        (decoded.length >= 2 && decoded.codeUnitAt(1) == 0x3A /* : */ )) {
      return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
    }

    final srcParent = _parentDir(rules.toLogicalRelPath(sourceRelPath));
    final joined = srcParent.isEmpty ? decoded : '$srcParent/$decoded';
    final normalized = p.posix.normalize(joined);
    if (normalized == '.' ||
        normalized == '..' ||
        normalized.startsWith('../')) {
      return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
    }

    final String logical;
    try {
      logical = rules.toLogicalRelPath(normalized, windows: false);
    } on ArgumentError {
      return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
    }

    final exactHit = lookup.byExactRelPath[logical];
    if (exactHit != null) {
      return LinkResolutionResult(
        status: FileLinkResolutionStatus.resolved,
        targetFileId: exactHit.fileId,
      );
    }
    final keyMatches = lookup.byCanonicalKey[rules.canonicalKey(logical)];
    if (keyMatches != null && keyMatches.isNotEmpty) {
      return _singleOrAmbiguous(keyMatches, rawTarget);
    }
    return _broken(rawTarget, FileVaultDiagnosticCodes.linkTargetBroken);
  }

  LinkResolutionResult _resolveLegacyEntry(
    String? legacyId,
    String rawTarget,
    VaultFileLookupSnapshot lookup,
  ) {
    if (legacyId == null || legacyId.isEmpty) {
      return _broken(rawTarget, FileVaultDiagnosticCodes.legacyLinkUnresolved);
    }
    final byLegacy = lookup.byLegacyEntryId[legacyId];
    if (byLegacy != null && byLegacy.isNotEmpty) {
      return _singleOrAmbiguous(byLegacy, rawTarget);
    }
    final direct = lookup.byFileId[legacyId];
    if (direct != null) {
      return LinkResolutionResult(
        status: FileLinkResolutionStatus.resolved,
        targetFileId: direct.fileId,
      );
    }
    return _broken(rawTarget, FileVaultDiagnosticCodes.legacyLinkUnresolved);
  }

  LinkResolutionResult _resolveLegacyBook(
    String? legacyId,
    String rawTarget,
    VaultFileLookupSnapshot lookup,
  ) {
    if (legacyId == null || legacyId.isEmpty) {
      return _broken(rawTarget, FileVaultDiagnosticCodes.legacyLinkUnresolved);
    }
    final byLegacy = lookup.byLegacyEntryId[legacyId];
    if (byLegacy != null && byLegacy.isNotEmpty) {
      return _singleOrAmbiguous(byLegacy, rawTarget);
    }
    final direct = lookup.byFileId[legacyId];
    if (direct != null) {
      return LinkResolutionResult(
        status: FileLinkResolutionStatus.resolved,
        targetFileId: direct.fileId,
      );
    }
    return _broken(rawTarget, FileVaultDiagnosticCodes.legacyLinkUnresolved);
  }

  LinkResolutionResult _resolveLegacyBlob(
    String? sha256,
    String rawTarget,
    VaultFileLookupSnapshot lookup,
  ) {
    if (sha256 == null || sha256.isEmpty) {
      return _broken(rawTarget, FileVaultDiagnosticCodes.legacyLinkUnresolved);
    }
    final matches = lookup.byContentSha256[sha256.toLowerCase()];
    if (matches != null && matches.isNotEmpty) {
      return _singleOrAmbiguous(matches, rawTarget);
    }
    return _broken(rawTarget, FileVaultDiagnosticCodes.legacyLinkUnresolved);
  }

  static LinkResolutionResult _singleOrAmbiguous(
    List<VaultFileRecord> matches,
    String rawTarget,
  ) {
    final deduped = <String, VaultFileRecord>{
      for (final m in matches) m.fileId: m,
    };
    final ordered = deduped.values.toList()
      ..sort((a, b) => a.relPath.compareTo(b.relPath));
    if (ordered.length == 1) {
      return LinkResolutionResult(
        status: FileLinkResolutionStatus.resolved,
        targetFileId: ordered.single.fileId,
      );
    }
    return LinkResolutionResult(
      status: FileLinkResolutionStatus.ambiguous,
      candidateFileIds: ordered.map((r) => r.fileId).toList(growable: false),
      diagnostic: BlinkDiagnostic(
        code: FileVaultDiagnosticCodes.linkTargetAmbiguous,
        message: 'Link "$rawTarget" matched ${ordered.length} files',
        path: rawTarget,
      ),
    );
  }

  static LinkResolutionResult _broken(String rawTarget, String code) =>
      LinkResolutionResult(
        status: FileLinkResolutionStatus.broken,
        diagnostic: BlinkDiagnostic(
          code: code,
          message: 'Unresolved link target: $rawTarget',
          path: rawTarget,
        ),
      );

  // ---------------------------------------------------------------------------
  // Rewrite & disk-move helpers
  // ---------------------------------------------------------------------------

  String? _computeRewrittenRawLink(
    BfmRawLinkOccurrence occ, {
    required String postSourceRelPath,
    required String postTargetRelPath,
    required VaultFileLookupSnapshot postSnapshot,
  }) {
    switch (occ.kind) {
      case BfmRawLinkKind.wikilink:
      case BfmRawLinkKind.wikiEmbed:
        final isEmbed = occ.kind == BfmRawLinkKind.wikiEmbed;
        final origLower = occ.rawTarget.toLowerCase();
        final targetLower = postTargetRelPath.toLowerCase();
        final targetIsMd =
            targetLower.endsWith('.md') || targetLower.endsWith('.markdown');
        final omitMd =
            targetIsMd &&
            !origLower.endsWith('.md') &&
            !origLower.endsWith('.markdown');
        final wasPathQualified = occ.rawTarget.contains('/');
        final String newTarget;
        if (wasPathQualified) {
          if (omitMd) {
            final extLen = targetLower.endsWith('.md') ? 3 : 9;
            newTarget = postTargetRelPath.substring(
              0,
              postTargetRelPath.length - extLen,
            );
          } else {
            newTarget = postTargetRelPath;
          }
        } else {
          newTarget = formatShortestWikiTarget(
            postTargetRelPath,
            omitMdExtension: omitMd,
            snapshot: postSnapshot,
          );
        }
        final anchorPart = occ.anchor != null ? '#${occ.anchor}' : '';
        final labelPart = occ.displayText != null ? '|${occ.displayText}' : '';
        return '${isEmbed ? '!' : ''}[[$newTarget$anchorPart$labelPart]]';

      case BfmRawLinkKind.markdownLink:
      case BfmRawLinkKind.markdownImage:
        final isImage = occ.kind == BfmRawLinkKind.markdownImage;
        final formattedPath = formatStandardRelativePath(
          sourceFileRelPath: postSourceRelPath,
          targetFileRelPath: postTargetRelPath,
          angleBracketed: occ.isAngleBracketed,
        );
        final anchorPart = occ.anchor != null ? '#${occ.anchor}' : '';
        final String destWithAnchor;
        if (occ.isAngleBracketed && anchorPart.isNotEmpty) {
          // Put `#anchor` inside `<...>`.
          destWithAnchor =
              '<${formattedPath.substring(1, formattedPath.length - 1)}$anchorPart>';
        } else {
          destWithAnchor = '$formattedPath$anchorPart';
        }
        final titlePart = occ.title != null ? ' "${occ.title}"' : '';
        return '${isImage ? '!' : ''}[${occ.displayText ?? ''}]($destWithAnchor$titlePart)';

      case BfmRawLinkKind.legacyEntry:
      case BfmRawLinkKind.legacyBook:
      case BfmRawLinkKind.legacyBlob:
      case BfmRawLinkKind.aiEmbed:
        return null;
    }
  }

  /// Merges any inner link rewrites (such as `![badge](a.png)` inside
  /// `[![badge](a.png)](b.md)`) into their enclosing outer rewrite so each file
  /// gets strictly non-overlapping rewrite spans.
  static List<PlannedLinkRewrite> _coalesceNestedRewrites(
    List<PlannedLinkRewrite> fileRewrites,
  ) {
    if (fileRewrites.length <= 1) {
      return fileRewrites;
    }
    // Sort by startOffset ascending, then longer span first so enclosing outer
    // links always precede their nested children.
    final sorted = List<PlannedLinkRewrite>.of(fileRewrites)
      ..sort((a, b) {
        final startCmp = a.startOffset.compareTo(b.startOffset);
        if (startCmp != 0) {
          return startCmp;
        }
        return b.endOffset.compareTo(a.endOffset);
      });

    final out = <PlannedLinkRewrite>[];
    var i = 0;
    while (i < sorted.length) {
      final outer = sorted[i];
      final nested = <PlannedLinkRewrite>[];
      var j = i + 1;
      while (j < sorted.length && sorted[j].endOffset <= outer.endOffset) {
        if (sorted[j].startOffset >= outer.startOffset) {
          nested.add(sorted[j]);
        }
        j++;
      }
      if (nested.isEmpty) {
        out.add(outer);
        i = j;
        continue;
      }
      // Recursively coalesce any deeply nested spans, then splice them into
      // `outer.newRawLink` (outer's label prefix stays at the exact same
      // relative offsets as in `outer.oldRawLink`).
      final resolvedNested = _coalesceNestedRewrites(nested)
        ..sort((a, b) => b.startOffset.compareTo(a.startOffset));
      var combinedNew = outer.newRawLink;
      for (final inner in resolvedNested) {
        final relStart = inner.startOffset - outer.startOffset;
        final relEnd = inner.endOffset - outer.startOffset;
        if (relStart >= 0 &&
            relEnd <= combinedNew.length &&
            combinedNew.substring(relStart, relEnd) == inner.oldRawLink) {
          combinedNew = combinedNew.replaceRange(
            relStart,
            relEnd,
            inner.newRawLink,
          );
        }
      }
      out.add(
        PlannedLinkRewrite(
          sourceFileId: outer.sourceFileId,
          sourceOsRelPath: outer.sourceOsRelPath,
          postMoveSourceOsRelPath: outer.postMoveSourceOsRelPath,
          lineIndex: outer.lineIndex,
          startOffset: outer.startOffset,
          endOffset: outer.endOffset,
          syntaxKind: outer.syntaxKind,
          direction: outer.direction,
          oldRawLink: outer.oldRawLink,
          newRawLink: combinedNew,
        ),
      );
      i = j;
    }
    return out;
  }

  static String _applyRewritesToText(
    String text,
    List<PlannedLinkRewrite> descendingRewrites,
    String pathForError,
  ) {
    var out = text;
    var lastStart = out.length + 1;
    for (final rw in descendingRewrites) {
      if (rw.startOffset < 0 ||
          rw.endOffset > out.length ||
          rw.endOffset > lastStart) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message: 'Rewrite offset out of bounds for $pathForError',
        );
      }
      final currentSlice = out.substring(rw.startOffset, rw.endOffset);
      if (currentSlice != rw.oldRawLink) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message:
              'File $pathForError changed between move planning and execution',
        );
      }
      out = out.replaceRange(rw.startOffset, rw.endOffset, rw.newRawLink);
      lastStart = rw.startOffset;
    }
    return out;
  }

  Future<void> _moveEntityOnDisk({
    required String fromOsRelPath,
    required String toOsRelPath,
    required bool isDirectory,
    required List<PlannedFileMove> movedFiles,
    List<CompanionFileRename> companionRenames = const <CompanionFileRename>[],
    bool reverseCompanions = false,
  }) async {
    final toAbs = layout.absolutePathOf(toOsRelPath);
    await Directory(p.dirname(toAbs)).create(recursive: true);

    echo.expectAbsent(fromOsRelPath);
    for (final companion in companionRenames) {
      echo.expectAbsent(companion.intermediateOsRelPath);
    }
    final tickets = <SelfWriteTicket>[];
    for (final m in movedFiles) {
      if (m.oldOsRelPath != fromOsRelPath) {
        echo.expectAbsent(m.oldOsRelPath);
      }
      final row = index.byId(m.fileId);
      final sha = row?.contentSha256;
      if (sha != null) {
        tickets.add(
          echo.beginSelfWrite(
            m.newOsRelPath,
            sha,
            expectedByteSize: row?.byteSize,
          ),
        );
      }
    }

    try {
      if (reverseCompanions && companionRenames.isNotEmpty) {
        final reversedCompanions = <CompanionFileRename>[];
        try {
          for (final companion in companionRenames.reversed) {
            await _renamePathCaseSafe(
              fromOsRelPath: companion.finalOsRelPath,
              toOsRelPath: companion.intermediateOsRelPath,
              isDirectory: false,
            );
            reversedCompanions.add(companion);
          }
          await _renamePathCaseSafe(
            fromOsRelPath: fromOsRelPath,
            toOsRelPath: toOsRelPath,
            isDirectory: isDirectory,
          );
        } catch (_) {
          for (final companion in reversedCompanions.reversed) {
            try {
              await _renamePathCaseSafe(
                fromOsRelPath: companion.intermediateOsRelPath,
                toOsRelPath: companion.finalOsRelPath,
                isDirectory: false,
              );
            } catch (_) {}
          }
          rethrow;
        }
      } else {
        await _renamePathCaseSafe(
          fromOsRelPath: fromOsRelPath,
          toOsRelPath: toOsRelPath,
          isDirectory: isDirectory,
        );
        if (companionRenames.isNotEmpty) {
          final completedCompanions = <CompanionFileRename>[];
          try {
            for (final companion in companionRenames) {
              await _renamePathCaseSafe(
                fromOsRelPath: companion.intermediateOsRelPath,
                toOsRelPath: companion.finalOsRelPath,
                isDirectory: false,
              );
              completedCompanions.add(companion);
            }
          } catch (_) {
            for (final companion in completedCompanions.reversed) {
              try {
                await _renamePathCaseSafe(
                  fromOsRelPath: companion.finalOsRelPath,
                  toOsRelPath: companion.intermediateOsRelPath,
                  isDirectory: false,
                );
              } catch (_) {}
            }
            try {
              await _renamePathCaseSafe(
                fromOsRelPath: toOsRelPath,
                toOsRelPath: fromOsRelPath,
                isDirectory: isDirectory,
              );
            } catch (_) {}
            rethrow;
          }
        }
      }
    } catch (_) {
      for (final t in tickets) {
        echo.abortSelfWrite(t);
      }
      rethrow;
    }
    for (final t in tickets) {
      echo.commitSelfWrite(t);
    }
  }

  Future<void> _renamePathCaseSafe({
    required String fromOsRelPath,
    required String toOsRelPath,
    required bool isDirectory,
  }) async {
    if (fromOsRelPath == toOsRelPath) {
      return;
    }
    final fromAbs = layout.absolutePathOf(fromOsRelPath);
    final toAbs = layout.absolutePathOf(toOsRelPath);
    final isCaseOnly =
        rules.canonicalKey(rules.toLogicalRelPath(fromOsRelPath)) ==
        rules.canonicalKey(rules.toLogicalRelPath(toOsRelPath));
    if (isCaseOnly) {
      // Two-step rename through a `.blink-tmp` sibling so case-only renames
      // succeed reliably on case-insensitive Windows NTFS and macOS APFS.
      final tempName =
          '.rename.${DateTime.now().toUtc().microsecondsSinceEpoch}'
          '.${++_renameTempSeq}${FileVaultLayout.tempFileSuffix}';
      final tempAbs = p.join(p.dirname(fromAbs), tempName);
      await _renameWithRetry(fromAbs, tempAbs, isDirectory: isDirectory);
      try {
        await _renameWithRetry(tempAbs, toAbs, isDirectory: isDirectory);
      } catch (_) {
        try {
          await _renameWithRetry(tempAbs, fromAbs, isDirectory: isDirectory);
        } catch (_) {}
        rethrow;
      }
    } else {
      await _renameWithRetry(fromAbs, toAbs, isDirectory: isDirectory);
    }
  }

  void _assertCompanionTargetFree({
    required String fromDir,
    required String toDir,
    required VaultFileRecord folderNote,
    required List<VaultFileRecord> activeChildren,
    required String intermediateOs,
    required String finalOs,
    required String newFolderName,
  }) {
    final finalKey = rules.canonicalKey(rules.toLogicalRelPath(finalOs));
    for (final sibling in activeChildren) {
      if (sibling.fileId == folderNote.fileId) {
        continue;
      }
      final siblingAfterDirMove =
          '$toDir${sibling.osRelPath.substring(fromDir.length)}';
      if (rules.canonicalKey(rules.toLogicalRelPath(siblingAfterDirMove)) ==
          finalKey) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message:
              'Cannot auto-rename folder note: destination already exists '
              '($finalOs)',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.moveTargetOccupied,
              message: 'companion folder note destination occupied',
              path: finalOs,
            ),
          ],
        );
      }
    }

    final isCompanionCaseOnly =
        rules.canonicalKey(rules.toLogicalRelPath(intermediateOs)) == finalKey;
    final currentNoteBase = _baseName(folderNote.osRelPath);
    final desiredNoteBase = '$newFolderName.md';
    if (!isCompanionCaseOnly) {
      final siblingDiskAbs = layout.absolutePathOf('$fromDir/$desiredNoteBase');
      if (FileSystemEntity.typeSync(siblingDiskAbs, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message:
              'Cannot auto-rename folder note: destination already exists '
              '($finalOs)',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.moveTargetOccupied,
              message: 'companion folder note destination occupied on disk',
              path: finalOs,
            ),
          ],
        );
      }
    } else {
      // On case-sensitive filesystems, ensure no distinct sibling file already
      // occupies `desiredNoteBase`.
      final dir = layout.directoryOf(fromDir);
      if (dir.existsSync()) {
        for (final entity in dir.listSync(followLinks: false)) {
          final entryName = p.basename(entity.path);
          if (entryName == desiredNoteBase && entryName != currentNoteBase) {
            throw BlinkException(
              code: BlinkErrorCode.conflictPreserved,
              message:
                  'Cannot auto-rename folder note: destination already exists '
                  '($finalOs)',
              diagnostics: <BlinkDiagnostic>[
                BlinkDiagnostic(
                  code: FileVaultDiagnosticCodes.moveTargetOccupied,
                  message: 'companion folder note destination occupied on disk',
                  path: finalOs,
                ),
              ],
            );
          }
        }
      }
    }
  }

  static String _baseName(String osRelPath) {
    final slash = osRelPath.lastIndexOf('/');
    return slash < 0 ? osRelPath : osRelPath.substring(slash + 1);
  }

  static Future<void> _renameWithRetry(
    String from,
    String to, {
    required bool isDirectory,
  }) async {
    const maxAttempts = 6;
    FileSystemException? lastError;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        if (isDirectory) {
          await Directory(from).rename(to);
        } else {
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
      message: 'Rename failed ($from -> $to): $lastError',
      retryable: true,
      cause: lastError,
    );
  }

  String _validateMovePath(String osRelPath) {
    final segments = osRelPath
        .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final rel = segments.join('/');
    if (segments.isEmpty ||
        segments.any((s) => s == '.' || s == '..') ||
        FileVaultLayout.isReservedRootEntry(rel) ||
        FileVaultLayout.isBlinkTempName(segments.last) ||
        segments.last == FileVaultLayout.privateFolderMarker) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Invalid or reserved vault path: $osRelPath',
      );
    }
    return rel;
  }

  void _assertNoLinks(String rel) {
    final segments = rel.split('/');
    var current = '';
    for (final segment in segments) {
      current = current.isEmpty ? segment : '$current/$segment';
      if (FileSystemEntity.isLinkSync(layout.absolutePathOf(current))) {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message: 'Path traverses a symbolic link or junction: $current',
        );
      }
    }
  }

  static String _parentDir(String relPath) {
    final slash = relPath.lastIndexOf('/');
    return slash < 0 ? '' : relPath.substring(0, slash);
  }

  static String _encodeMarkdownPath(String posixPath) {
    final buf = StringBuffer();
    for (var i = 0; i < posixPath.length; i++) {
      final ch = posixPath[i];
      switch (ch) {
        case '%':
          buf.write('%25');
        case ' ':
          buf.write('%20');
        case '#':
          buf.write('%23');
        case '(':
          buf.write('%28');
        case ')':
          buf.write('%29');
        default:
          buf.write(ch);
      }
    }
    return buf.toString();
  }

  /// Decodes `%XX` UTF-8 byte runs while leaving literal Unicode characters
  /// (such as CJK folder names in `附件/图表%20%282%29.png`) intact.
  static String _safeDecodeUriComponent(String raw) {
    if (!raw.contains('%')) {
      return raw;
    }
    final out = StringBuffer();
    final byteBuf = <int>[];

    void flushBytes() {
      if (byteBuf.isEmpty) {
        return;
      }
      try {
        out.write(utf8.decode(byteBuf));
      } on FormatException {
        for (final b in byteBuf) {
          out.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
        }
      }
      byteBuf.clear();
    }

    var i = 0;
    while (i < raw.length) {
      if (raw.codeUnitAt(i) == 0x25 /* % */ && i + 2 < raw.length) {
        final hi = _hexVal(raw.codeUnitAt(i + 1));
        final lo = _hexVal(raw.codeUnitAt(i + 2));
        if (hi >= 0 && lo >= 0) {
          byteBuf.add((hi << 4) | lo);
          i += 3;
          continue;
        }
      }
      flushBytes();
      out.writeCharCode(raw.codeUnitAt(i));
      i++;
    }
    flushBytes();
    return out.toString();
  }

  static int _hexVal(int unit) {
    if (unit >= 0x30 && unit <= 0x39) return unit - 0x30;
    if (unit >= 0x41 && unit <= 0x46) return unit - 0x41 + 10;
    if (unit >= 0x61 && unit <= 0x66) return unit - 0x61 + 10;
    return -1;
  }

  static FileLinkRecord _linkFromRow(Row row) {
    final status =
        FileLinkResolutionStatus.tryParse(row['resolution_status'] as String) ??
        FileLinkResolutionStatus.broken;
    final syntaxKind =
        BfmRawLinkKind.tryParse(row['syntax_kind'] as String) ??
        BfmRawLinkKind.wikilink;
    final rawTarget = row['raw_target'] as String;
    final rawCandidates = row['candidates_json'] as String?;
    final candidates = rawCandidates == null
        ? const <String>[]
        : (jsonDecode(rawCandidates) as List<Object?>).cast<String>();
    BlinkDiagnostic? diagnostic;
    if (status == FileLinkResolutionStatus.ambiguous) {
      diagnostic = BlinkDiagnostic(
        code: FileVaultDiagnosticCodes.linkTargetAmbiguous,
        message: 'Link "$rawTarget" matched ${candidates.length} files',
        path: rawTarget,
      );
    } else if (status == FileLinkResolutionStatus.broken) {
      final isLegacy =
          syntaxKind == BfmRawLinkKind.legacyEntry ||
          syntaxKind == BfmRawLinkKind.legacyBook ||
          syntaxKind == BfmRawLinkKind.legacyBlob;
      diagnostic = BlinkDiagnostic(
        code: isLegacy
            ? FileVaultDiagnosticCodes.legacyLinkUnresolved
            : FileVaultDiagnosticCodes.linkTargetBroken,
        message: 'Unresolved link target: $rawTarget',
        path: rawTarget,
      );
    }
    return FileLinkRecord(
      linkId: row['link_id'] as int,
      sourceFileId: row['source_file_id'] as String,
      lineIndex: row['line_index'] as int,
      syntaxKind: syntaxKind,
      rawTarget: rawTarget,
      displayText: row['display_text'] as String?,
      anchor: row['anchor'] as String?,
      resolutionStatus: status,
      targetFileId: row['target_file_id'] as String?,
      targetLegacyId: row['target_legacy_id'] as String?,
      candidateFileIds: candidates,
      diagnostic: diagnostic,
    );
  }
}

final class _PreparedFileRewrite {
  const _PreparedFileRewrite({
    required this.fileId,
    required this.postOsRelPath,
    required this.beforeBytes,
    required this.beforeSha256,
    required this.afterBytes,
    required this.afterSha256,
  });

  final String fileId;
  final String postOsRelPath;
  final Uint8List beforeBytes;
  final String beforeSha256;
  final Uint8List afterBytes;
  final String afterSha256;
}
