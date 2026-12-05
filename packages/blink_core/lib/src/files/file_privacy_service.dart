import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import '../bfm/bfm_engine.dart';
import '../errors/blink_error.dart';
import '../models/blink_models.dart';
import '../utils/uuid_v7.dart';
import 'echo_suppressor.dart';
import 'file_vault_derivation_models.dart';
import 'file_vault_layout.dart';
import 'file_vault_models.dart';
import 'file_vault_search.dart';
import 'path_rules.dart' as rules;
import 'vault_file_index.dart';
import 'vault_file_writer.dart';

/// Sticky privacy state machine & `INV-03` isolation manager for format 2 vaults
/// (`docs/design/file-vault.md` §8, `DEC-034`, `DEC-037`).
///
/// Sources tracked in `file_privacy`:
/// - `tag`: standalone `#private` in Markdown body
/// - `folder`: inside any folder containing `.blink-private` (recursive)
/// - `referenced`: non-textual binary/media referenced by any active private note
/// - `sticky`: previous private source vanished without explicit UI downgrade
abstract interface class FilePrivacyService {
  /// Returns persisted privacy state for [fileId] (`normal` if absent).
  FilePrivacyState getPrivacy(String fileId);

  /// Batch-loads persisted privacy states for [fileIds].
  Map<String, FilePrivacyState> getPrivacyMap(Iterable<String> fileIds);

  /// Canonical folder prefixes currently marked private by `.blink-private`
  /// (`''` means the vault root itself has `.blink-private`).
  Set<String> listPrivateFolderPrefixes();

  /// Whether [osRelPath] is a `.blink-private` marker file itself.
  bool isPrivateMarkerPath(String osRelPath);

  /// Whether [osRelPath] sits inside any folder carrying `.blink-private`.
  bool isPathInPrivateFolder(
    String osRelPath, {
    Set<String>? privateFolderPrefixes,
  });

  /// Whether [fileId] is currently targeted by a resolved link from any active
  /// private note.
  bool isReferencedByPrivateNote(String fileId);

  /// Active non-textual file IDs currently targeted by a resolved link from at
  /// least one active private note.
  Set<String> listPrivateReferencedMediaIds();

  /// Reconciles live privacy sources against persisted sticky state for [file].
  ({FilePrivacyState state, PrivacyReviewEvent? reviewEvent, bool changed})
  reconcileFilePrivacy({
    required VaultFileRecord file,
    required bool hasPrivateTag,
    bool isReferencedByPrivate = false,
    Set<String>? privateFolderPrefixes,
    bool allowPrivacyDowngrade = false,
    bool forcePrivateSticky = false,
    PrivacyReviewReason? externalChangeReason,
  });

  /// Recomputes `referenced` privacy for all active non-textual files from
  /// resolved `file_links` of active private notes; previously referenced media
  /// whose private references vanished transition to `sticky` + pending review.
  List<PrivacyReviewEvent> reconcileReferencedMediaPrivacy({
    Set<String>? privateFolderPrefixes,
  });

  /// Explicitly downgrades [fileId] from `private` to `normal` (`DEC-034`).
  ///
  /// Requires [allowPrivacyDowngrade] == `true`. Refuses with
  /// [BlinkErrorCode.privacyBlocked] if still inside a `.blink-private` folder
  /// or (for non-textual media) still referenced by any active private note.
  Future<FilePrivacyState> downgradeFilePrivacy(
    String fileId, {
    required bool allowPrivacyDowngrade,
    bool stripPrivateTag = true,
  });

  /// Keeps a Markdown file private after external `#private` removal by
  /// appending `#private` back onto disk (confirmed by user in UI, design §8).
  Future<FilePrivacyState> keepPrivateAndRestoreTag(String fileId);

  /// Resolves pending review events for [fileId] while keeping sticky privacy.
  void keepStickyPrivate(String fileId);

  /// Marks or unmarks [folderOsRelPath] as a private folder (`.blink-private`).
  Future<void> setFolderPrivate(
    String folderOsRelPath, {
    required bool isPrivate,
    bool allowPrivacyDowngrade = false,
  });

  /// Lists pending (unresolved) privacy downgrade review events.
  List<PrivacyReviewEvent> listPendingReviewEvents({String? fileId});
}

/// SQLite-backed implementation of [FilePrivacyService].
final class DefaultFilePrivacyService implements FilePrivacyService {
  DefaultFilePrivacyService({
    required this.layout,
    required this.db,
    required this.runWriteTx,
    required this.index,
    required this.writer,
    required this.echo,
    required this.search,
    required this.bfm,
    VaultClock? clock,
    this._onContentRewritten,
  }) : clock = clock ?? DateTime.now;

  final FileVaultLayout layout;
  final MainDbProvider db;
  final WriteTransactionRunner runWriteTx;
  final VaultFileIndex index;
  final VaultFileWriter writer;
  final EchoSuppressor echo;
  final FileVaultSearchService search;
  final BfmEngine bfm;
  final VaultClock clock;
  Future<void> Function(String fileId, String content, bool allowDowngrade)?
  _onContentRewritten;

  /// Allows [FileVault] to bind re-derivation after content edits.
  set onContentRewritten(
    Future<void> Function(String fileId, String content, bool allowDowngrade)?
    callback,
  ) {
    _onContentRewritten = callback;
  }

  @override
  FilePrivacyState getPrivacy(String fileId) {
    final rows = db().select(
      'SELECT file_id, privacy_level, privacy_source, updated_at '
      'FROM file_privacy WHERE file_id = ? LIMIT 1',
      <Object?>[fileId],
    );
    if (rows.isEmpty) {
      return FilePrivacyState(
        fileId: fileId,
        privacyLevel: PrivacyLevel.normal,
        updatedAtUtc: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      );
    }
    return _privacyFromRow(rows.first);
  }

  @override
  Map<String, FilePrivacyState> getPrivacyMap(Iterable<String> fileIds) {
    final ids = fileIds.toSet().toList(growable: false);
    if (ids.isEmpty) {
      return const <String, FilePrivacyState>{};
    }
    final result = <String, FilePrivacyState>{};
    const chunkSize = 200;
    for (var start = 0; start < ids.length; start += chunkSize) {
      final end = start + chunkSize < ids.length
          ? start + chunkSize
          : ids.length;
      final chunk = ids.sublist(start, end);
      final placeholders = List<String>.filled(chunk.length, '?').join(', ');
      final rows = db().select(
        'SELECT file_id, privacy_level, privacy_source, updated_at '
        'FROM file_privacy WHERE file_id IN ($placeholders)',
        chunk,
      );
      for (final row in rows) {
        final state = _privacyFromRow(row);
        result[state.fileId] = state;
      }
    }
    return result;
  }

  @override
  bool isPrivateMarkerPath(String osRelPath) {
    final normalized = _normalizeRel(osRelPath);
    return normalized == FileVaultLayout.privateFolderMarker ||
        normalized.endsWith('/${FileVaultLayout.privateFolderMarker}');
  }

  @override
  Set<String> listPrivateFolderPrefixes() {
    final prefixes = <String>{};
    final rows = db().select(
      'SELECT os_rel_path, canonical_key FROM vault_files '
      'WHERE deleted_at IS NULL '
      "AND (os_rel_path = '.blink-private' OR os_rel_path LIKE '%/.blink-private')",
    );
    for (final row in rows) {
      final osRel = row['os_rel_path'] as String;
      // Confirm on disk so an externally deleted marker isn't treated as live.
      if (FileSystemEntity.typeSync(
            layout.absolutePathOf(osRel),
            followLinks: false,
          ) ==
          FileSystemEntityType.notFound) {
        continue;
      }
      final canonical = row['canonical_key'] as String;
      prefixes.add(_folderPrefixFromMarkerCanonical(canonical));
    }
    // Also check root `.blink-private` directly in case it appeared before scan.
    if (FileSystemEntity.typeSync(
          layout.absolutePathOf(FileVaultLayout.privateFolderMarker),
          followLinks: false,
        ) ==
        FileSystemEntityType.file) {
      prefixes.add('');
    }
    return prefixes;
  }

  @override
  bool isPathInPrivateFolder(
    String osRelPath, {
    Set<String>? privateFolderPrefixes,
  }) {
    final normalized = _normalizeRel(osRelPath);
    if (normalized.isEmpty) {
      return false;
    }
    final canonical = rules.canonicalKey(rules.toLogicalRelPath(normalized));
    final prefixes = privateFolderPrefixes ?? listPrivateFolderPrefixes();
    if (prefixes.contains('')) {
      return true;
    }
    for (final prefix in prefixes) {
      if (prefix.isNotEmpty && canonical.startsWith('$prefix/')) {
        return true;
      }
    }
    // Disk fallback for ancestor folders whose `.blink-private` wasn't scanned yet.
    final segments = normalized.split('/');
    for (var i = 1; i < segments.length; i++) {
      final dir = segments.sublist(0, i).join('/');
      final markerPath = layout.absolutePathOf(
        '$dir/${FileVaultLayout.privateFolderMarker}',
      );
      if (FileSystemEntity.typeSync(markerPath, followLinks: false) ==
          FileSystemEntityType.file) {
        return true;
      }
    }
    return false;
  }

  @override
  ({FilePrivacyState state, PrivacyReviewEvent? reviewEvent, bool changed})
  reconcileFilePrivacy({
    required VaultFileRecord file,
    required bool hasPrivateTag,
    bool isReferencedByPrivate = false,
    Set<String>? privateFolderPrefixes,
    bool allowPrivacyDowngrade = false,
    bool forcePrivateSticky = false,
    PrivacyReviewReason? externalChangeReason,
  }) {
    final nowUtc = clock().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final isMarker = isPrivateMarkerPath(file.osRelPath);

    FilePrivacySource? liveSource;
    if (isMarker) {
      liveSource = FilePrivacySource.folder;
    } else if (hasPrivateTag) {
      liveSource = FilePrivacySource.tag;
    } else if (isPathInPrivateFolder(
      file.osRelPath,
      privateFolderPrefixes: privateFolderPrefixes,
    )) {
      liveSource = FilePrivacySource.folder;
    } else if (!file.kind.isTextual && isReferencedByPrivate) {
      liveSource = FilePrivacySource.referenced;
    }

    late FilePrivacyState nextState;
    PrivacyReviewEvent? createdEvent;
    var changed = false;

    runWriteTx<void>((tx) {
      final existingRow = _selectPrivacyRow(tx, file.fileId);
      final existing = existingRow == null
          ? null
          : _privacyFromRow(existingRow);

      if (liveSource != null) {
        final target = FilePrivacyState(
          fileId: file.fileId,
          privacyLevel: PrivacyLevel.private,
          source: liveSource,
          updatedAtUtc: nowUtc,
        );
        changed =
            existing == null ||
            existing.privacyLevel != target.privacyLevel ||
            existing.source != target.source;
        _upsertPrivacyInTx(tx, target, nowIso);
        // Live privacy restored: resolve any pending downgrade reviews.
        final resolvedStatus = liveSource == FilePrivacySource.tag
            ? PrivacyReviewStatus.retagged
            : PrivacyReviewStatus.keptPrivate;
        _resolvePendingEventsInTx(tx, file.fileId, resolvedStatus, nowIso);
        nextState = target;
        return;
      }

      if (forcePrivateSticky) {
        final target = FilePrivacyState(
          fileId: file.fileId,
          privacyLevel: PrivacyLevel.private,
          source: FilePrivacySource.sticky,
          updatedAtUtc: nowUtc,
        );
        changed =
            existing == null ||
            existing.privacyLevel != target.privacyLevel ||
            existing.source != target.source;
        _upsertPrivacyInTx(tx, target, nowIso);
        nextState = target;
        return;
      }

      if (existing != null && existing.isPrivate) {
        if (allowPrivacyDowngrade) {
          final target = FilePrivacyState(
            fileId: file.fileId,
            privacyLevel: PrivacyLevel.normal,
            updatedAtUtc: nowUtc,
          );
          _upsertPrivacyInTx(tx, target, nowIso);
          _resolvePendingEventsInTx(
            tx,
            file.fileId,
            PrivacyReviewStatus.downgraded,
            nowIso,
          );
          nextState = target;
          changed = true;
          return;
        }

        // Sticky latch (INV-03, design §8): stay private even when live source vanished.
        final target = FilePrivacyState(
          fileId: file.fileId,
          privacyLevel: PrivacyLevel.private,
          source: FilePrivacySource.sticky,
          updatedAtUtc: nowUtc,
        );
        final prevSource = existing.source ?? FilePrivacySource.sticky;
        changed = existing.source != FilePrivacySource.sticky;
        _upsertPrivacyInTx(tx, target, nowIso);

        if (prevSource != FilePrivacySource.sticky ||
            externalChangeReason != null) {
          final reason = externalChangeReason ?? _inferReviewReason(prevSource);
          createdEvent = _insertPendingReviewEventInTx(
            tx,
            fileId: file.fileId,
            previousSource: prevSource,
            reason: reason,
            detectedAtUtc: nowUtc,
          );
        }
        nextState = target;
        return;
      }

      final target = FilePrivacyState(
        fileId: file.fileId,
        privacyLevel: PrivacyLevel.normal,
        updatedAtUtc: nowUtc,
      );
      changed =
          existing == null || existing.privacyLevel != PrivacyLevel.normal;
      _upsertPrivacyInTx(tx, target, nowIso);
      nextState = target;
    });

    return (state: nextState, reviewEvent: createdEvent, changed: changed);
  }

  @override
  List<PrivacyReviewEvent> reconcileReferencedMediaPrivacy({
    Set<String>? privateFolderPrefixes,
  }) {
    final prefixes = privateFolderPrefixes ?? listPrivateFolderPrefixes();
    final createdEvents = <PrivacyReviewEvent>[];

    // Active non-textual files referenced by at least one active private note.
    final referencedIds = listPrivateReferencedMediaIds();

    // Currently `referenced`-sourced files (to detect unreferenced transitions).
    final previouslyReferencedIds = db()
        .select(
          'SELECT fp.file_id '
          'FROM file_privacy fp '
          'INNER JOIN vault_files vf ON vf.file_id = fp.file_id '
          'WHERE vf.deleted_at IS NULL '
          "  AND fp.privacy_level = 'private' "
          "  AND fp.privacy_source = 'referenced'",
        )
        .map((r) => r['file_id'] as String)
        .toSet();

    final affectedIds = <String>{...referencedIds, ...previouslyReferencedIds};
    for (final fileId in affectedIds) {
      final record = index.byId(fileId);
      if (record == null || record.isDeleted || record.kind.isTextual) {
        continue;
      }
      final isRef = referencedIds.contains(fileId);
      final res = reconcileFilePrivacy(
        file: record,
        hasPrivateTag: false,
        isReferencedByPrivate: isRef,
        privateFolderPrefixes: prefixes,
        externalChangeReason: isRef
            ? null
            : PrivacyReviewReason.unreferencedByPrivate,
      );
      if (res.reviewEvent != null) {
        createdEvents.add(res.reviewEvent!);
      }
    }

    return createdEvents;
  }

  @override
  Future<FilePrivacyState> downgradeFilePrivacy(
    String fileId, {
    required bool allowPrivacyDowngrade,
    bool stripPrivateTag = true,
  }) async {
    if (!allowPrivacyDowngrade) {
      throw BlinkException(
        code: BlinkErrorCode.privacyBlocked,
        message: 'Explicit allowPrivacyDowngrade: true is required to downgrade privacy',
        diagnostics: const <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.privacyDowngradeBlocked,
            message: 'allowPrivacyDowngrade was false',
          ),
        ],
      );
    }

    final file = index.byId(fileId);
    if (file == null || file.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'File $fileId not found',
      );
    }

    final prefixes = listPrivateFolderPrefixes();
    if (isPrivateMarkerPath(file.osRelPath) ||
        isPathInPrivateFolder(
          file.osRelPath,
          privateFolderPrefixes: prefixes,
        )) {
      throw BlinkException(
        code: BlinkErrorCode.privacyBlocked,
        message: 'File is inside a private folder (.blink-private); move it out or unmark the folder first',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.privacyDowngradeBlocked,
            message: 'file sits inside a private folder',
            path: file.osRelPath,
          ),
        ],
      );
    }

    if (!file.kind.isTextual && _isReferencedByAnyPrivateNote(fileId)) {
      throw BlinkException(
        code: BlinkErrorCode.privacyBlocked,
        message: 'Media file is still referenced by a private note and cannot be downgraded',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.privacyDowngradeBlocked,
            message: 'still referenced by active private note',
            path: file.osRelPath,
          ),
        ],
      );
    }

    String? plainTextForReindex;
    String? titleForReindex;
    String? rewrittenMarkdown;
    var latestRecord = file;

    if (file.kind == VaultFileKind.markdown) {
      final diskFile = layout.fileOf(file.osRelPath);
      if (diskFile.existsSync()) {
        final rawBody = await diskFile.readAsString();
        final extracted = bfm.extractForIndex(rawBody);
        if (extracted.document.hasPrivateToken) {
          if (!stripPrivateTag) {
            throw BlinkException(
              code: BlinkErrorCode.privacyBlocked,
              message: 'File still contains standalone #private token and stripPrivateTag is false',
              diagnostics: <BlinkDiagnostic>[
                BlinkDiagnostic(
                  code: FileVaultDiagnosticCodes.privacyDowngradeBlocked,
                  message: '#private token still present',
                  path: file.osRelPath,
                ),
              ],
            );
          }
          final stripped = bfm.stripPrivateTokens(rawBody);
          await writer.writeString(
            file.osRelPath,
            stripped,
            origin: RevisionOrigin.app,
          );
          latestRecord = index.byId(fileId) ?? file;
          rewrittenMarkdown = stripped;
          final reextracted = bfm.extractForIndex(stripped);
          plainTextForReindex = reextracted.plainText;
          titleForReindex = reextracted.title;
        } else {
          plainTextForReindex = extracted.plainText;
          titleForReindex = extracted.title;
        }
      }
    } else if (file.kind == VaultFileKind.text) {
      final diskFile = layout.fileOf(file.osRelPath);
      if (diskFile.existsSync()) {
        plainTextForReindex = await diskFile.readAsString();
      }
    }

    final reconciled = reconcileFilePrivacy(
      file: latestRecord,
      hasPrivateTag: false,
      isReferencedByPrivate: false,
      privateFolderPrefixes: prefixes,
      allowPrivacyDowngrade: true,
    );

    if (rewrittenMarkdown != null && _onContentRewritten != null) {
      await _onContentRewritten!(fileId, rewrittenMarkdown, true);
    } else if (latestRecord.kind.isTextual && plainTextForReindex != null) {
      search.indexFileSync(
        latestRecord,
        plainText: plainTextForReindex,
        isPrivate: reconciled.state.isPrivate,
        title: titleForReindex ?? latestRecord.title,
      );
    }

    // Re-evaluate media that were only referenced by this note (they stay sticky).
    reconcileReferencedMediaPrivacy(privateFolderPrefixes: prefixes);

    return reconciled.state;
  }

  @override
  Future<FilePrivacyState> keepPrivateAndRestoreTag(String fileId) async {
    final file = index.byId(fileId);
    if (file == null || file.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'File $fileId not found',
      );
    }
    if (file.kind != VaultFileKind.markdown) {
      keepStickyPrivate(fileId);
      return getPrivacy(fileId);
    }
    final diskFile = layout.fileOf(file.osRelPath);
    final rawBody = diskFile.existsSync() ? await diskFile.readAsString() : '';
    final parsed = bfm.parse(rawBody);
    String updatedBody = rawBody;
    if (!parsed.hasPrivateToken) {
      if (rawBody.trim().isEmpty) {
        updatedBody = '#private\n';
      } else if (rawBody.endsWith('\n')) {
        updatedBody = '$rawBody\n#private\n';
      } else {
        updatedBody = '$rawBody\n\n#private\n';
      }
      await writer.writeString(
        file.osRelPath,
        updatedBody,
        origin: RevisionOrigin.app,
      );
    }
    final refreshed = index.byId(fileId) ?? file;
    final res = reconcileFilePrivacy(file: refreshed, hasPrivateTag: true);
    if (_onContentRewritten != null) {
      await _onContentRewritten!(fileId, updatedBody, false);
    } else {
      final extracted = bfm.extractForIndex(updatedBody);
      search.indexFileSync(
        refreshed,
        plainText: extracted.plainText,
        isPrivate: true,
        title: extracted.title ?? refreshed.title,
      );
    }
    return res.state;
  }

  @override
  void keepStickyPrivate(String fileId) {
    final nowIso = clock().toUtc().toIso8601String();
    runWriteTx<void>((tx) {
      _upsertPrivacyInTx(
        tx,
        FilePrivacyState(
          fileId: fileId,
          privacyLevel: PrivacyLevel.private,
          source: FilePrivacySource.sticky,
          updatedAtUtc: clock().toUtc(),
        ),
        nowIso,
      );
      _resolvePendingEventsInTx(
        tx,
        fileId,
        PrivacyReviewStatus.keptPrivate,
        nowIso,
      );
    });
  }

  @override
  Future<void> setFolderPrivate(
    String folderOsRelPath, {
    required bool isPrivate,
    bool allowPrivacyDowngrade = false,
  }) async {
    final folder = _normalizeRel(folderOsRelPath);
    final markerRel = folder.isEmpty
        ? FileVaultLayout.privateFolderMarker
        : '$folder/${FileVaultLayout.privateFolderMarker}';

    if (isPrivate) {
      final written = await writer.writeString(
        markerRel,
        '',
        origin: RevisionOrigin.app,
      );
      final markerRecord = index.byId(written.fileId!);
      final prefixes = listPrivateFolderPrefixes();
      if (markerRecord != null) {
        reconcileFilePrivacy(
          file: markerRecord,
          hasPrivateTag: false,
          privateFolderPrefixes: prefixes,
        );
      }
      final descendants = index.activeUnder(folder);
      for (final child in descendants) {
        if (isPrivateMarkerPath(child.osRelPath)) {
          continue;
        }
        final wasPrivate = getPrivacy(child.fileId).isPrivate;
        var hasTag = false;
        String? plainText;
        String? title;
        if (child.kind == VaultFileKind.markdown) {
          final f = layout.fileOf(child.osRelPath);
          if (f.existsSync()) {
            final body = await f.readAsString();
            final extracted = bfm.extractForIndex(body);
            hasTag = extracted.document.hasPrivateToken;
            plainText = extracted.plainText;
            title = extracted.title;
          }
        } else if (child.kind == VaultFileKind.text) {
          final f = layout.fileOf(child.osRelPath);
          if (f.existsSync()) {
            plainText = await f.readAsString();
          }
        }
        final res = reconcileFilePrivacy(
          file: child,
          hasPrivateTag: hasTag,
          privateFolderPrefixes: prefixes,
        );
        if (child.kind.isTextual && !wasPrivate && res.state.isPrivate) {
          search.indexFileSync(
            child,
            plainText: plainText ?? '',
            isPrivate: true,
            title: title ?? child.title,
          );
        }
      }
      reconcileReferencedMediaPrivacy(privateFolderPrefixes: prefixes);
      return;
    }

    // Removing private folder marker.
    final markerFile = layout.fileOf(markerRel);
    final markerRow = index.activeByOsRelPath(markerRel);
    echo.expectAbsent(markerRel);
    if (markerFile.existsSync()) {
      await markerFile.delete();
    }
    if (markerRow != null) {
      index.markDeleted(markerRow.fileId, at: clock());
    }

    final prefixes = listPrivateFolderPrefixes();
    // Process textual files BEFORE non-textual media so media referenced only
    // by notes inside the same un-privatized folder downgrade cleanly instead
    // of depending on filename lexicographic order.
    final descendants = List<VaultFileRecord>.of(index.activeUnder(folder))
      ..sort((a, b) {
        final aOrder = a.kind.isTextual ? 0 : 1;
        final bOrder = b.kind.isTextual ? 0 : 1;
        if (aOrder != bOrder) {
          return aOrder.compareTo(bOrder);
        }
        return a.osRelPath.compareTo(b.osRelPath);
      });
    for (final child in descendants) {
      if (isPrivateMarkerPath(child.osRelPath)) {
        continue;
      }
      final wasPrivate = getPrivacy(child.fileId).isPrivate;
      var hasTag = false;
      String? plainText;
      String? title;
      if (child.kind == VaultFileKind.markdown) {
        final f = layout.fileOf(child.osRelPath);
        if (f.existsSync()) {
          final body = await f.readAsString();
          final extracted = bfm.extractForIndex(body);
          hasTag = extracted.document.hasPrivateToken;
          plainText = extracted.plainText;
          title = extracted.title;
        }
      } else if (child.kind == VaultFileKind.text) {
        final f = layout.fileOf(child.osRelPath);
        if (f.existsSync()) {
          plainText = await f.readAsString();
        }
      }
      final isRef =
          !child.kind.isTextual && _isReferencedByAnyPrivateNote(child.fileId);
      final res = reconcileFilePrivacy(
        file: child,
        hasPrivateTag: hasTag,
        isReferencedByPrivate: isRef,
        privateFolderPrefixes: prefixes,
        allowPrivacyDowngrade: allowPrivacyDowngrade,
        externalChangeReason: allowPrivacyDowngrade
            ? null
            : PrivacyReviewReason.privateMarkerRemoved,
      );
      if (child.kind.isTextual && wasPrivate != res.state.isPrivate) {
        search.indexFileSync(
          child,
          plainText: plainText ?? '',
          isPrivate: res.state.isPrivate,
          title: title ?? child.title,
        );
      }
    }
    reconcileReferencedMediaPrivacy(privateFolderPrefixes: prefixes);
  }

  @override
  List<PrivacyReviewEvent> listPendingReviewEvents({String? fileId}) {
    final rows = fileId == null
        ? db().select(
            'SELECT event_id, file_id, previous_source, reason, detected_at, '
            'status, resolved_at '
            "FROM privacy_review_events WHERE status = 'pending' "
            'ORDER BY detected_at DESC, event_id DESC',
          )
        : db().select(
            'SELECT event_id, file_id, previous_source, reason, detected_at, '
            'status, resolved_at '
            "FROM privacy_review_events WHERE status = 'pending' AND file_id = ? "
            'ORDER BY detected_at DESC, event_id DESC',
            <Object?>[fileId],
          );
    return rows.map(_eventFromRow).toList(growable: false);
  }

  @override
  bool isReferencedByPrivateNote(String fileId) =>
      _isReferencedByAnyPrivateNote(fileId);

  @override
  Set<String> listPrivateReferencedMediaIds() => db()
      .select(
        'SELECT DISTINCT fl.target_file_id '
        'FROM file_links fl '
        'INNER JOIN vault_files src ON src.file_id = fl.source_file_id '
        'INNER JOIN file_privacy src_p ON src_p.file_id = src.file_id '
        'INNER JOIN vault_files dst ON dst.file_id = fl.target_file_id '
        "WHERE fl.resolution_status = 'resolved' "
        '  AND fl.target_file_id IS NOT NULL '
        '  AND src.deleted_at IS NULL '
        "  AND src_p.privacy_level = 'private' "
        '  AND dst.deleted_at IS NULL '
        "  AND dst.kind NOT IN ('markdown', 'text')",
      )
      .map((r) => r['target_file_id'] as String)
      .toSet();

  bool _isReferencedByAnyPrivateNote(String targetFileId) {
    final rows = db().select(
      'SELECT 1 FROM file_links fl '
      'INNER JOIN vault_files src ON src.file_id = fl.source_file_id '
      'INNER JOIN file_privacy fp ON fp.file_id = src.file_id '
      'WHERE fl.target_file_id = ? '
      "  AND fl.resolution_status = 'resolved' "
      '  AND src.deleted_at IS NULL '
      "  AND fp.privacy_level = 'private' "
      'LIMIT 1',
      <Object?>[targetFileId],
    );
    return rows.isNotEmpty;
  }

  static Row? _selectPrivacyRow(Database tx, String fileId) {
    final rows = tx.select(
      'SELECT file_id, privacy_level, privacy_source, updated_at '
      'FROM file_privacy WHERE file_id = ? LIMIT 1',
      <Object?>[fileId],
    );
    return rows.isEmpty ? null : rows.first;
  }

  static void _upsertPrivacyInTx(
    Database tx,
    FilePrivacyState state,
    String nowIso,
  ) {
    tx.execute(
      'INSERT INTO file_privacy (file_id, privacy_level, privacy_source, updated_at) '
      'VALUES (?, ?, ?, ?) '
      'ON CONFLICT(file_id) DO UPDATE SET '
      'privacy_level = excluded.privacy_level, '
      'privacy_source = excluded.privacy_source, '
      'updated_at = excluded.updated_at',
      <Object?>[
        state.fileId,
        state.privacyLevel.wireValue,
        state.source?.wireValue,
        nowIso,
      ],
    );
  }

  static void _resolvePendingEventsInTx(
    Database tx,
    String fileId,
    PrivacyReviewStatus status,
    String nowIso,
  ) {
    tx.execute(
      'UPDATE privacy_review_events SET status = ?, resolved_at = ? '
      "WHERE file_id = ? AND status = 'pending'",
      <Object?>[status.wireValue, nowIso, fileId],
    );
  }

  static PrivacyReviewEvent _insertPendingReviewEventInTx(
    Database tx, {
    required String fileId,
    required FilePrivacySource previousSource,
    required PrivacyReviewReason reason,
    required DateTime detectedAtUtc,
  }) {
    final existing = tx.select(
      'SELECT event_id, file_id, previous_source, reason, detected_at, '
      'status, resolved_at '
      "FROM privacy_review_events WHERE file_id = ? AND reason = ? AND status = 'pending' "
      'LIMIT 1',
      <Object?>[fileId, reason.wireValue],
    );
    if (existing.isNotEmpty) {
      return _eventFromRow(existing.first);
    }
    final eventId = generateUuidV7(timestamp: detectedAtUtc);
    final detectedIso = detectedAtUtc.toUtc().toIso8601String();
    tx.execute(
      'INSERT INTO privacy_review_events '
      '(event_id, file_id, previous_source, reason, detected_at, status, resolved_at) '
      "VALUES (?, ?, ?, ?, ?, 'pending', NULL)",
      <Object?>[
        eventId,
        fileId,
        previousSource.wireValue,
        reason.wireValue,
        detectedIso,
      ],
    );
    return PrivacyReviewEvent(
      eventId: eventId,
      fileId: fileId,
      previousSource: previousSource,
      reason: reason,
      detectedAtUtc: detectedAtUtc,
      status: PrivacyReviewStatus.pending,
    );
  }

  static PrivacyReviewReason _inferReviewReason(FilePrivacySource prev) =>
      switch (prev) {
        FilePrivacySource.tag => PrivacyReviewReason.tagRemoved,
        FilePrivacySource.folder => PrivacyReviewReason.movedOutOfPrivateFolder,
        FilePrivacySource.referenced =>
          PrivacyReviewReason.unreferencedByPrivate,
        FilePrivacySource.sticky => PrivacyReviewReason.tagRemoved,
      };

  static String _folderPrefixFromMarkerCanonical(String canonicalMarkerPath) {
    const suffix = '/.blink-private';
    if (canonicalMarkerPath == FileVaultLayout.privateFolderMarker) {
      return '';
    }
    if (canonicalMarkerPath.endsWith(suffix)) {
      return canonicalMarkerPath.substring(
        0,
        canonicalMarkerPath.length - suffix.length,
      );
    }
    return '';
  }

  static String _normalizeRel(String raw) => raw
      .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
      .where((s) => s.isNotEmpty)
      .join('/');

  static FilePrivacyState _privacyFromRow(Row row) => FilePrivacyState(
    fileId: row['file_id'] as String,
    privacyLevel:
        PrivacyLevel.tryParse(row['privacy_level'] as String) ??
        PrivacyLevel.normal,
    source: FilePrivacySource.tryParse(row['privacy_source'] as String?),
    updatedAtUtc: DateTime.parse(row['updated_at'] as String).toUtc(),
  );

  static PrivacyReviewEvent _eventFromRow(Row row) {
    final resolved = row['resolved_at'] as String?;
    return PrivacyReviewEvent(
      eventId: row['event_id'] as String,
      fileId: row['file_id'] as String,
      previousSource:
          FilePrivacySource.tryParse(row['previous_source'] as String) ??
          FilePrivacySource.sticky,
      reason:
          PrivacyReviewReason.tryParse(row['reason'] as String) ??
          PrivacyReviewReason.tagRemoved,
      detectedAtUtc: DateTime.parse(row['detected_at'] as String).toUtc(),
      status:
          PrivacyReviewStatus.tryParse(row['status'] as String) ??
          PrivacyReviewStatus.pending,
      resolvedAtUtc: resolved == null ? null : DateTime.parse(resolved).toUtc(),
    );
  }

  /// Utility to read UTF-8 cleanly even when disk has stray bytes.
  static String decodeUtf8Lenient(List<int> bytes) =>
      utf8.decode(bytes, allowMalformed: true);
}
