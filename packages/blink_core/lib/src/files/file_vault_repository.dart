import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../bfm/bfm_engine.dart';
import '../errors/blink_error.dart';
import '../models/blink_models.dart';
import 'file_derivation_engine.dart';
import 'file_hashing.dart';
import 'file_link_service.dart';
import 'file_privacy_service.dart';
import 'file_vault_derivation_models.dart';
import 'file_vault_layout.dart';
import 'file_vault_meta.dart';
import 'file_vault_models.dart';
import 'folder_notes.dart';
import 'path_rules.dart' as rules;
import 'trash_store.dart';
import 'vault_file_index.dart';
import 'vault_file_writer.dart';
import 'vault_rules.dart';

/// High-level format 2 file-native repository for Blinks, Notes, Attachments,
/// Tasks, Tags, Headings, Mode Queries, and Move/Trash coordination
/// (`docs/design/file-vault.md` §3, §4, §5, §8).
abstract interface class FileVaultRepository {
  FileVaultFolderSettings get folders;

  /// Updates folder & attachment conventions at runtime.
  set folders(FileVaultFolderSettings value);

  /// Creates a Blink Markdown file under
  /// `<blinksDir>/<YYYY>/<MM>/<YYYY-MM-DD HHmmss>.md` (local timezone,
  /// same-second collisions deduplicated with ` (2)`).
  Future<VaultFileRecord> createBlink({
    required String bodyMd,
    bool privacyLocked = false,
    bool appendPrivateTag = true,
    DateTime? createdAt,
  });

  /// Creates a new note under [folderOsRelPath] (defaults to `<notesDir>/`).
  Future<VaultFileRecord> createNote({
    required String bodyMd,
    String? title,
    String? folderOsRelPath,
    String extension = 'md',
    bool privacyLocked = false,
    bool appendPrivateTag = true,
    DateTime? createdAt,
  });

  /// Returns the active same-name folder note (`X/X.md`) of non-root folder
  /// [folderOsRelPath], or `null` when absent (pure derived lookup; honors
  /// [scope] so private folder notes stay hidden under [PrivacyScope.normalOnly]).
  VaultFileRecord? findFolderNote(
    String folderOsRelPath, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Creates the same-name folder note (`X/X.md`) inside an existing non-root
  /// folder [folderOsRelPath] with default body `# X` (`docs/design/file-vault.md` §2).
  Future<VaultFileRecord> createFolderNote(
    String folderOsRelPath, {
    DateTime? createdAt,
  });

  /// Atomically updates an existing Markdown or text file and re-derives all
  /// metadata, tasks, links, privacy, and FTS5.
  ///
  /// Sticky privacy is enforced: removing `#private` without
  /// [allowPrivacyDowngrade] == `true` keeps the file private (`sticky`).
  Future<VaultFileRecord> updateMarkdownFile({
    required String fileId,
    required String bodyMd,
    String? expectedBaseSha256,
    bool? privacyLocked,
    bool allowPrivacyDowngrade = false,
    bool appendPrivateTag = true,
  });

  /// Saves (or reuses within the same target directory only!) an attachment
  /// and returns its file record + formatted embed Markdown snippet.
  Future<SavedAttachmentResult> saveAttachment({
    required Uint8List bytes,
    required String fileName,
    String? sourceNoteOsRelPath,
    AttachmentPlacement? placementOverride,
    MarkdownLinkStyle? linkStyleOverride,
    String? altText,
    bool isEmbed = true,
    DateTime? now,
  });

  /// Reads [sourceFile] and delegates to [saveAttachment].
  Future<SavedAttachmentResult> saveAttachmentFromFile({
    required File sourceFile,
    String? fileName,
    String? sourceNoteOsRelPath,
    AttachmentPlacement? placementOverride,
    MarkdownLinkStyle? linkStyleOverride,
    String? altText,
    bool isEmbed = true,
    DateTime? now,
  });

  /// Moves a file or folder into `.blink/trash/` and cleans its derived rows
  /// and FTS entries while preserving retained metadata (`file_privacy`,
  /// `file_task_plans`).
  Future<TrashItem> moveToTrash(
    String osRelPath, {
    TrashOrigin origin = TrashOrigin.app,
  });

  /// Restores a trashed file or folder and re-derives all restored files.
  Future<String> restoreFromTrash(String trashId);

  /// Returns an active file by [fileId], honoring [scope] (`normalOnly`
  /// queries `v_normal_vault_files` and returns `null` for private files).
  VaultFileRecord? getFile(
    String fileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Like [getFile], throwing opaque [BlinkErrorCode.notFound] when missing
  /// or hidden by [scope].
  VaultFileRecord requireFile(
    String fileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Reads a textual file's contents, honoring [scope].
  Future<String> readFileText(
    String fileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Unified logical mode query over `vault_files` (consistent with file tree).
  ///
  /// When [mode] is [FileVaultMode.notes], workspace meta docs (e.g.
  /// `AGENTS.md`, `CLAUDE.md`) are excluded unless [includeMetaDocs] is `true`.
  List<VaultFileRecord> listFiles({
    FileVaultMode mode = FileVaultMode.files,
    String? folderPrefix,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    FileSortBy? sortBy,
    bool includeMetaDocs = false,
    int? limit,
    int offset = 0,
  });

  /// Lists active workspace meta docs / AI-rule files currently present in the
  /// vault (for the dedicated quick-open entry in File Mode sidebar / Settings).
  List<VaultFileRecord> listWorkspaceMetaDocs({
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Blinks mode: all `.md` files under `<blinksDir>/`, newest `created_at` first.
  List<VaultFileRecord> listBlinks({
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    int? limit,
    int offset = 0,
  });

  /// Notes mode: all Markdown & text files outside `<blinksDir>/`, newest `mtime` first.
  List<VaultFileRecord> listNotes({
    String? folderPrefix,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    int? limit,
    int offset = 0,
  });

  /// Media mode: all images, videos, and audio; optionally filtered to
  /// [onlyUnreferenced] (not targeted by any active resolved link).
  List<VaultFileRecord> listMedia({
    String? folderPrefix,
    bool onlyUnreferenced = false,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    int? limit,
    int offset = 0,
  });

  /// Tasks mode: endogenous checklist lines joined with `file_task_plans`.
  ///
  /// Workspace meta docs and directories configured with `excludeFromTasks`
  /// are omitted unless [includeExcluded] is `true`.
  List<DerivedFileTask> listTasks({
    List<TaskStatus>? statuses,
    String? focusDate,
    String? fileId,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    bool includeExcluded = false,
  });

  /// Persists or clears `focus_date` in `file_task_plans` for [fingerprint]
  /// without modifying a single byte of the Markdown file.
  void setTaskFocusDate(TaskFingerprint fingerprint, String? focusDate);

  /// Updates a single task checkbox byte inside the source Markdown file,
  /// preserving its `file_task_plans.focus_date`.
  ///
  /// When [expectedFingerprint] is supplied and the file shifted lines due to
  /// an external edit, attempts a unique `(normalizedText, occurrenceIndex)`
  /// re-match; throws structured [BlinkException] (`conflictPreserved`,
  /// [FileVaultDiagnosticCodes.taskLineChanged]) if the task moved ambiguously,
  /// changed text, or vanished (`INV-01`, `INV-11`).
  Future<DerivedFileTask> updateTaskStatus({
    required String fileId,
    required int lineIndex,
    required TaskStatus status,
    TaskFingerprint? expectedFingerprint,
  });

  /// Tag counts across active files (`v_normal_file_tags` under `normalOnly`).
  Map<String, int> listTagCounts({
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Active files carrying [tag] (hierarchical prefix match supported when
  /// [includeSubtags] is `true`).
  List<VaultFileRecord> listFilesByTag(
    String tag, {
    bool includeSubtags = false,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });

  /// Heading outline derived for [fileId].
  List<BfmHeading> listHeadings(
    String fileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  });
}

/// Default SQLite + file-native implementation of [FileVaultRepository].
final class DefaultFileVaultRepository implements FileVaultRepository {
  DefaultFileVaultRepository({
    required this.layout,
    required this.db,
    required this.runWriteTx,
    required this.index,
    required this.writer,
    required this.trash,
    required this.bfm,
    required this.privacy,
    required this.links,
    required this.derivations,
    this.rulesProvider,
    this._folders = const FileVaultFolderSettings(),
    this._caseInsensitive,
    VaultClock? clock,
  }) : clock = clock ?? DateTime.now;

  final FileVaultLayout layout;
  final MainDbProvider db;
  final WriteTransactionRunner runWriteTx;
  final VaultFileIndex index;
  final VaultFileWriter writer;
  final TrashStore trash;
  final BfmEngine bfm;
  final FilePrivacyService privacy;
  final FileLinkService links;
  final FileDerivationEngine derivations;
  final VaultRulesMatcher Function()? rulesProvider;
  final bool? _caseInsensitive;
  final VaultClock clock;

  VaultRulesMatcher? get _rulesMatcher => rulesProvider?.call();

  FileVaultFolderSettings _folders;

  @override
  FileVaultFolderSettings get folders => _folders;

  @override
  set folders(FileVaultFolderSettings value) {
    _folders = value;
  }

  static const String _fileColumns =
      'file_id, rel_path, canonical_key, local_rel_path, local_canonical_key, '
      'os_rel_path, remap_reason, path_conflict_kind, kind, ext, byte_size, '
      'mtime, content_sha256, title, created_at, first_seen_at, deleted_at, '
      'legacy_entry_id';

  @override
  Future<VaultFileRecord> createBlink({
    required String bodyMd,
    bool privacyLocked = false,
    bool appendPrivateTag = true,
    DateTime? createdAt,
  }) async {
    final instant = createdAt ?? clock();
    final local = instant.isUtc ? instant.toLocal() : instant;
    String two(int v) => v.toString().padLeft(2, '0');
    final year = local.year.toString().padLeft(4, '0');
    final month = two(local.month);
    final day = two(local.day);
    final hh = two(local.hour);
    final mm = two(local.minute);
    final ss = two(local.second);

    final dirRel = '${_folders.normalizedBlinksDir}/$year/$month';
    final desiredName = '$year-$month-$day $hh$mm$ss.md';
    final finalName = _dedupeNameInFolder(dirRel, desiredName);
    final targetOsRel = '$dirRel/$finalName';

    final prepared = _prepareMarkdownForPrivacy(
      bodyMd: bodyMd,
      targetOsRelPath: targetOsRel,
      privacyLocked: privacyLocked,
      appendPrivateTag: appendPrivateTag,
    );

    final written = await writer.writeString(
      targetOsRel,
      prepared.body,
      mustNotExist: true,
      origin: RevisionOrigin.app,
      createdAt: formatOffsetTimestamp(local),
    );
    await derivations.deriveFile(
      written.fileId!,
      content: prepared.body,
      forcePrivateSticky: prepared.forcePrivateSticky,
    );
    return index.byId(written.fileId!)!;
  }

  @override
  Future<VaultFileRecord> createNote({
    required String bodyMd,
    String? title,
    String? folderOsRelPath,
    String extension = 'md',
    bool privacyLocked = false,
    bool appendPrivateTag = true,
    DateTime? createdAt,
  }) async {
    final cleanExt = extension.startsWith('.')
        ? extension.substring(1).toLowerCase()
        : extension.toLowerCase();
    if (cleanExt != 'md' && cleanExt != 'markdown' && cleanExt != 'txt') {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Note extension must be md, markdown, or txt (got $extension)',
      );
    }
    final dirRel = folderOsRelPath == null
        ? _folders.normalizedNotesDir
        : _normalizeOptionalDir(folderOsRelPath);

    final rawTitle = _pickNoteNameSource(title: title, bodyMd: bodyMd);
    final safeStem = rules.sanitizeFileName(rawTitle, fallback: '未命名');
    final desiredName = '$safeStem.$cleanExt';
    final finalName = _dedupeNameInFolder(dirRel, desiredName);
    final targetOsRel = dirRel.isEmpty ? finalName : '$dirRel/$finalName';

    final prepared = cleanExt == 'txt'
        ? (body: bodyMd, forcePrivateSticky: privacyLocked)
        : _prepareMarkdownForPrivacy(
            bodyMd: bodyMd,
            targetOsRelPath: targetOsRel,
            privacyLocked: privacyLocked,
            appendPrivateTag: appendPrivateTag,
          );

    final instant = createdAt ?? clock();
    final written = await writer.writeString(
      targetOsRel,
      prepared.body,
      mustNotExist: true,
      origin: RevisionOrigin.app,
      createdAt: formatOffsetTimestamp(instant),
    );
    await derivations.deriveFile(
      written.fileId!,
      content: prepared.body,
      forcePrivateSticky: prepared.forcePrivateSticky,
    );
    return index.byId(written.fileId!)!;
  }

  @override
  VaultFileRecord? findFolderNote(
    String folderOsRelPath, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final expectedRel = folderNotePathForFolder(folderOsRelPath);
    if (expectedRel == null) {
      return null;
    }
    final matcher = _rulesMatcher;
    final normDir = expectedRel.substring(0, expectedRel.lastIndexOf('/'));
    if (matcher != null &&
        (matcher.isIgnored(normDir, isDirectory: true) ||
            matcher.isIgnored(expectedRel, isDirectory: false))) {
      return null;
    }
    final List<VaultFileRecord> candidates;
    if (scope == PrivacyScope.normalOnly) {
      final key = rules.canonicalKey(rules.toLogicalRelPath(expectedRel));
      final rows = db().select(
        'SELECT $_fileColumns FROM v_normal_vault_files '
        'WHERE canonical_key = ? ORDER BY file_id',
        <Object?>[key],
      );
      candidates = rows.map(_recordFromRow).toList(growable: false);
    } else {
      candidates = index.activeByCanonicalKeyOf(expectedRel);
    }
    final visibleCandidates = matcher == null
        ? candidates
        : candidates
              .where(
                (c) =>
                    !FileVaultLayout.isRulesFilePath(c.osRelPath) &&
                    !matcher.isIgnored(c.osRelPath, isDirectory: false),
              )
              .toList(growable: false);
    if (visibleCandidates.isEmpty) {
      return null;
    }
    return findFolderNoteRecord(
      folderOsRelPath,
      visibleCandidates,
      caseInsensitive: _caseInsensitive,
    );
  }

  @override
  Future<VaultFileRecord> createFolderNote(
    String folderOsRelPath, {
    DateTime? createdAt,
  }) async {
    final normDir = _normalizeOptionalDir(folderOsRelPath);
    final targetOsRel = folderNotePathForFolder(normDir);
    if (normDir.isEmpty || targetOsRel == null) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Folder note cannot be created at vault root or reserved path',
      );
    }
    final matcher = _rulesMatcher;
    if (matcher != null &&
        (matcher.isIgnored(normDir, isDirectory: true) ||
            matcher.isIgnored(targetOsRel, isDirectory: false))) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message:
            'Folder note path is excluded by workspace ignore rules: '
            '$targetOsRel',
      );
    }

    // Reject symlinks and nested vaults along the folder path.
    final segments = normDir.split('/');
    var walk = '';
    for (final segment in segments) {
      walk = walk.isEmpty ? segment : '$walk/$segment';
      final walkAbs = layout.absolutePathOf(walk);
      if (FileSystemEntity.isLinkSync(walkAbs)) {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message: 'Folder path traverses a symbolic link: $walk',
        );
      }
      final probe = await FileVaultMetaStore.probe(
        File(p.join(walkAbs, FileVaultLayout.vaultJsonFileName)),
      );
      if (probe.marksVaultRoot) {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message: 'Refusing to create folder note inside nested vault: $walk',
        );
      }
    }

    final dirType = FileSystemEntity.typeSync(
      layout.absolutePathOf(normDir),
      followLinks: false,
    );
    if (dirType != FileSystemEntityType.directory) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Folder does not exist: $normDir',
      );
    }

    if (findFolderNote(normDir) != null ||
        FileSystemEntity.typeSync(
              layout.absolutePathOf(targetOsRel),
              followLinks: false,
            ) !=
            FileSystemEntityType.notFound) {
      throw BlinkException(
        code: BlinkErrorCode.conflictPreserved,
        message: 'Folder note already exists: $targetOsRel',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.moveTargetOccupied,
            message: 'folder note already exists',
            path: targetOsRel,
          ),
        ],
      );
    }

    final body = folderNoteInitialBody(normDir);
    final instant = createdAt ?? clock();
    final written = await writer.writeString(
      targetOsRel,
      body,
      mustNotExist: true,
      origin: RevisionOrigin.app,
      createdAt: formatOffsetTimestamp(instant),
    );
    await derivations.deriveFile(written.fileId!, content: body);
    return index.byId(written.fileId!)!;
  }

  @override
  Future<VaultFileRecord> updateMarkdownFile({
    required String fileId,
    required String bodyMd,
    String? expectedBaseSha256,
    bool? privacyLocked,
    bool allowPrivacyDowngrade = false,
    bool appendPrivateTag = true,
  }) async {
    final existing = index.byId(fileId);
    if (existing == null || existing.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'File $fileId not found',
      );
    }

    var effectiveBody = bodyMd;
    var forcePrivateSticky = false;
    if (privacyLocked == true && existing.kind == VaultFileKind.markdown) {
      final prep = _prepareMarkdownForPrivacy(
        bodyMd: bodyMd,
        targetOsRelPath: existing.osRelPath,
        privacyLocked: true,
        appendPrivateTag: appendPrivateTag,
      );
      effectiveBody = prep.body;
      forcePrivateSticky = prep.forcePrivateSticky;
    } else if (privacyLocked == true) {
      forcePrivateSticky = true;
    }

    await writer.writeString(
      existing.osRelPath,
      effectiveBody,
      expectedBaseSha256: expectedBaseSha256,
      origin: RevisionOrigin.app,
    );
    await derivations.deriveFile(
      fileId,
      content: effectiveBody,
      allowPrivacyDowngrade: allowPrivacyDowngrade,
      forcePrivateSticky: forcePrivateSticky,
    );
    return index.byId(fileId)!;
  }

  @override
  Future<SavedAttachmentResult> saveAttachment({
    required Uint8List bytes,
    required String fileName,
    String? sourceNoteOsRelPath,
    AttachmentPlacement? placementOverride,
    MarkdownLinkStyle? linkStyleOverride,
    String? altText,
    bool isEmbed = true,
    DateTime? now,
  }) async {
    final instant = now ?? clock();
    final targetDir = _resolveAttachmentDir(
      placement: placementOverride ?? _folders.attachmentPlacement,
      sourceNoteOsRelPath: sourceNoteOsRelPath,
      instant: instant,
    );
    final sha = sha256OfBytes(bytes);

    // Design §5: reuse identical content ONLY within the SAME target directory
    // (never deduplicate across directories).
    final reused = _findSameDirDuplicate(
      targetDir: targetDir,
      byteSize: bytes.length,
      sha256: sha,
    );

    final VaultFileRecord record;
    final bool reusedExisting;
    if (reused != null) {
      // Always reconcile privacy (and links if freshly discovered from disk) so
      // an unindexed file inside a `.blink-private` folder never leaks as
      // `normal` (`INV-03`).
      await derivations.deriveFile(
        reused.file.fileId,
        refreshAffectedLinks: reused.newlyInserted,
      );
      record = index.byId(reused.file.fileId) ?? reused.file;
      reusedExisting = true;
    } else {
      final safeName = rules.sanitizeFileName(fileName, fallback: 'attachment');
      final finalName = _dedupeNameInFolder(targetDir, safeName);
      final targetOsRel = targetDir.isEmpty
          ? finalName
          : '$targetDir/$finalName';
      final written = await writer.writeBytes(
        targetOsRel,
        bytes,
        mustNotExist: true,
        origin: RevisionOrigin.app,
        createdAt: formatOffsetTimestamp(instant),
      );
      await derivations.deriveFile(written.fileId!);
      record = index.byId(written.fileId!)!;
      reusedExisting = false;
    }

    final style = linkStyleOverride ?? _folders.attachmentLinkStyle;
    final embedMarkdown = links.formatAttachmentEmbed(
      targetRelPath: record.relPath,
      style: style,
      sourceNoteRelPath: sourceNoteOsRelPath == null
          ? null
          : rules.toLogicalRelPath(sourceNoteOsRelPath),
      altText: altText,
      isEmbed: isEmbed,
    );

    return SavedAttachmentResult(
      file: record,
      embedMarkdown: embedMarkdown,
      reusedExisting: reusedExisting,
    );
  }

  @override
  Future<SavedAttachmentResult> saveAttachmentFromFile({
    required File sourceFile,
    String? fileName,
    String? sourceNoteOsRelPath,
    AttachmentPlacement? placementOverride,
    MarkdownLinkStyle? linkStyleOverride,
    String? altText,
    bool isEmbed = true,
    DateTime? now,
  }) async {
    if (!await sourceFile.exists()) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Attachment source file does not exist',
      );
    }
    final bytes = await sourceFile.readAsBytes();
    return saveAttachment(
      bytes: bytes,
      fileName: fileName ?? p.basename(sourceFile.path),
      sourceNoteOsRelPath: sourceNoteOsRelPath,
      placementOverride: placementOverride,
      linkStyleOverride: linkStyleOverride,
      altText: altText,
      isEmbed: isEmbed,
      now: now,
    );
  }

  @override
  Future<TrashItem> moveToTrash(
    String osRelPath, {
    TrashOrigin origin = TrashOrigin.app,
  }) async {
    final normalized = _normalizeOptionalDir(osRelPath);
    final affectedIds = <String>[
      for (final r in index.activeUnder(normalized)) r.fileId,
    ];
    final item = await trash.moveToTrash(osRelPath, origin: origin);
    for (final fileId in affectedIds) {
      await derivations.removeDerivedForFile(fileId);
    }
    return item;
  }

  @override
  Future<String> restoreFromTrash(String trashId) async {
    final restoredRel = await trash.restore(trashId);
    final restoredRecords = index.activeUnder(restoredRel);
    for (final rec in restoredRecords) {
      await derivations.deriveFile(rec.fileId);
    }
    return restoredRel;
  }

  @override
  VaultFileRecord? getFile(
    String fileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final rows = scope == PrivacyScope.normalOnly
        ? db().select(
            'SELECT $_fileColumns FROM v_normal_vault_files '
            'WHERE file_id = ? AND os_rel_path != ? LIMIT 1',
            <Object?>[fileId, FileVaultLayout.rulesFileName],
          )
        : db().select(
            'SELECT $_fileColumns FROM vault_files '
            'WHERE file_id = ? AND deleted_at IS NULL '
            "AND os_rel_path != '.blink-private' "
            "AND os_rel_path NOT LIKE '%/.blink-private' "
            'AND os_rel_path != ? '
            'LIMIT 1',
            <Object?>[fileId, FileVaultLayout.rulesFileName],
          );
    if (rows.isEmpty) {
      return null;
    }
    final record = _recordFromRow(rows.first);
    if (_rulesMatcher?.isIgnored(record.osRelPath) ?? false) {
      return null;
    }
    return record;
  }

  @override
  VaultFileRecord requireFile(
    String fileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final record = getFile(fileId, scope: scope);
    if (record == null) {
      // Identical opaque error whether missing or private under normalOnly (`INV-03`).
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'File $fileId not found',
      );
    }
    return record;
  }

  @override
  Future<String> readFileText(
    String fileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) async {
    final record = requireFile(fileId, scope: scope);
    final file = layout.fileOf(record.osRelPath);
    if (!file.existsSync()) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'File content missing on disk',
      );
    }
    final bytes = await file.readAsBytes();
    return utf8.decode(bytes, allowMalformed: true);
  }

  @override
  List<VaultFileRecord> listFiles({
    FileVaultMode mode = FileVaultMode.files,
    String? folderPrefix,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    FileSortBy? sortBy,
    bool includeMetaDocs = false,
    int? limit,
    int offset = 0,
  }) {
    if (offset < 0 || (limit != null && limit < 0)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'limit and offset must be non-negative',
      );
    }
    final sourceView = scope == PrivacyScope.normalOnly
        ? 'v_normal_vault_files'
        : 'vault_files';
    final where = <String>[
      if (scope != PrivacyScope.normalOnly) ...<String>[
        'vf.deleted_at IS NULL',
        "vf.os_rel_path != '.blink-private'",
        "vf.os_rel_path NOT LIKE '%/.blink-private'",
      ],
      'vf.os_rel_path != ?',
    ];
    final args = <Object?>[FileVaultLayout.rulesFileName];

    if (folderPrefix != null && folderPrefix.trim().isNotEmpty) {
      final normDir = _normalizeOptionalDir(folderPrefix);
      if (normDir.isNotEmpty) {
        final dirKey = rules.canonicalKey(rules.toLogicalRelPath(normDir));
        where.add(
          '(vf.canonical_key = ? OR substr(vf.canonical_key, 1, length(?)) = ?)',
        );
        args.addAll(<Object?>[dirKey, '$dirKey/', '$dirKey/']);
      }
    }

    final blinksPrefix = _folders.blinksCanonicalPrefix;
    switch (mode) {
      case FileVaultMode.files:
      case FileVaultMode.tasks:
        break;
      case FileVaultMode.blinks:
        where.add("vf.kind = 'markdown' AND vf.ext = 'md'");
        where.add('substr(vf.canonical_key, 1, length(?)) = ?');
        args.addAll(<Object?>[blinksPrefix, blinksPrefix]);
      case FileVaultMode.notes:
        where.add("vf.kind IN ('markdown', 'text')");
        where.add(
          "NOT (vf.kind = 'markdown' AND vf.ext = 'md' AND substr(vf.canonical_key, 1, length(?)) = ?)",
        );
        args.addAll(<Object?>[blinksPrefix, blinksPrefix]);
      case FileVaultMode.media:
        where.add("vf.kind IN ('image', 'video', 'audio')");
      case FileVaultMode.unreferencedMedia:
        where.add("vf.kind IN ('image', 'video', 'audio')");
        where.add(
          'NOT EXISTS ('
          'SELECT 1 FROM file_links fl '
          'INNER JOIN vault_files src ON src.file_id = fl.source_file_id '
          'WHERE fl.target_file_id = vf.file_id '
          "  AND fl.resolution_status = 'resolved' "
          '  AND src.deleted_at IS NULL'
          ')',
        );
      case FileVaultMode.ebooks:
        where.add("vf.kind = 'ebook'");
    }

    final effectiveSort =
        sortBy ??
        switch (mode) {
          FileVaultMode.blinks ||
          FileVaultMode.media ||
          FileVaultMode.unreferencedMedia => FileSortBy.createdAtDesc,
          FileVaultMode.notes => FileSortBy.mtimeDesc,
          FileVaultMode.files ||
          FileVaultMode.tasks ||
          FileVaultMode.ebooks => FileSortBy.name,
        };

    final orderSql = switch (effectiveSort) {
      FileSortBy.name => 'vf.canonical_key ASC, vf.file_id ASC',
      FileSortBy.mtimeDesc => 'vf.mtime DESC, vf.file_id DESC',
      FileSortBy.createdAtDesc => 'vf.created_at DESC, vf.file_id DESC',
      FileSortBy.kind => 'vf.kind ASC, vf.canonical_key ASC, vf.file_id ASC',
    };

    final matcher = _rulesMatcher;
    final needsRuleFilter =
        matcher != null &&
        (matcher.config.ignoreRules.any((r) => r.enabled) ||
            (mode == FileVaultMode.notes && !includeMetaDocs));

    final whereSql = where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}';
    final limitSql = StringBuffer();
    if (!needsRuleFilter) {
      if (limit != null) {
        limitSql.write(' LIMIT ? OFFSET ?');
        args.addAll(<Object?>[limit, offset]);
      } else if (offset > 0) {
        limitSql.write(' LIMIT -1 OFFSET ?');
        args.add(offset);
      }
    }

    final rows = db().select(
      'SELECT vf.file_id, vf.rel_path, vf.canonical_key, vf.local_rel_path, '
      'vf.local_canonical_key, vf.os_rel_path, vf.remap_reason, '
      'vf.path_conflict_kind, vf.kind, vf.ext, vf.byte_size, vf.mtime, '
      'vf.content_sha256, vf.title, vf.created_at, vf.first_seen_at, '
      'vf.deleted_at, vf.legacy_entry_id '
      'FROM $sourceView vf $whereSql ORDER BY $orderSql$limitSql',
      args,
    );
    var records = rows.map(_recordFromRow).toList(growable: false);
    if (needsRuleFilter) {
      final filtered = <VaultFileRecord>[];
      for (final rec in records) {
        final fileScope = matcher.scopeForPath(rec.relPath);
        if (fileScope.isIgnored) {
          continue;
        }
        if (mode == FileVaultMode.notes &&
            !includeMetaDocs &&
            fileScope.excludeFromNotes) {
          continue;
        }
        filtered.add(rec);
      }
      if (offset >= filtered.length) {
        return const <VaultFileRecord>[];
      }
      final sliced = offset > 0 ? filtered.sublist(offset) : filtered;
      if (limit != null && sliced.length > limit) {
        records = sliced.sublist(0, limit);
      } else {
        records = sliced;
      }
    }
    return records;
  }

  @override
  List<VaultFileRecord> listWorkspaceMetaDocs({
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final matcher = _rulesMatcher;
    if (matcher == null) {
      return const <VaultFileRecord>[];
    }
    final all = listFiles(
      mode: FileVaultMode.files,
      scope: scope,
      sortBy: FileSortBy.name,
    );
    final metaDocs = <VaultFileRecord>[
      for (final rec in all)
        if (matcher.scopeForPath(rec.relPath).isWorkspaceMetaDoc) rec,
    ];
    int priority(VaultFileRecord r) {
      return switch (r.canonicalKey) {
        'agents.md' => 0,
        'claude.md' => 1,
        'readme.md' => 2,
        _ => r.relPath.contains('/') ? 4 : 3,
      };
    }

    metaDocs.sort((a, b) {
      final pCmp = priority(a).compareTo(priority(b));
      if (pCmp != 0) return pCmp;
      return a.canonicalKey.compareTo(b.canonicalKey);
    });
    return List<VaultFileRecord>.unmodifiable(metaDocs);
  }

  @override
  List<VaultFileRecord> listBlinks({
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    int? limit,
    int offset = 0,
  }) => listFiles(
    mode: FileVaultMode.blinks,
    scope: scope,
    sortBy: FileSortBy.createdAtDesc,
    limit: limit,
    offset: offset,
  );

  @override
  List<VaultFileRecord> listNotes({
    String? folderPrefix,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    int? limit,
    int offset = 0,
  }) => listFiles(
    mode: FileVaultMode.notes,
    folderPrefix: folderPrefix,
    scope: scope,
    sortBy: FileSortBy.mtimeDesc,
    limit: limit,
    offset: offset,
  );

  @override
  List<VaultFileRecord> listMedia({
    String? folderPrefix,
    bool onlyUnreferenced = false,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    int? limit,
    int offset = 0,
  }) => listFiles(
    mode: onlyUnreferenced
        ? FileVaultMode.unreferencedMedia
        : FileVaultMode.media,
    folderPrefix: folderPrefix,
    scope: scope,
    sortBy: FileSortBy.createdAtDesc,
    limit: limit,
    offset: offset,
  );

  @override
  List<DerivedFileTask> listTasks({
    List<TaskStatus>? statuses,
    String? focusDate,
    String? fileId,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    bool includeExcluded = false,
  }) {
    final where = <String>[];
    final args = <Object?>[];

    if (statuses != null && statuses.isNotEmpty) {
      final placeholders = List<String>.filled(statuses.length, '?').join(', ');
      where.add('status IN ($placeholders)');
      args.addAll(statuses.map((s) => s.wireValue));
    }
    if (focusDate != null) {
      where.add('focus_date = ?');
      args.add(focusDate);
    }
    if (fileId != null) {
      where.add('file_id = ?');
      args.add(fileId);
    }

    final whereSql = where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}';

    final ResultSet rows;
    if (scope == PrivacyScope.normalOnly) {
      rows = db().select(
        'SELECT file_id, line_index, status, title, normalized_text, '
        "occurrence_index, focus_date, rel_path, os_rel_path, file_title, 'normal' AS privacy_level "
        'FROM v_normal_file_tasks $whereSql '
        'ORDER BY rel_path ASC, line_index ASC',
        args,
      );
    } else {
      final prefixedWhere = <String>[
        'vf.deleted_at IS NULL',
        if (statuses != null && statuses.isNotEmpty)
          't.status IN (${List<String>.filled(statuses.length, '?').join(', ')})',
        if (focusDate != null) 'p.focus_date = ?',
        if (fileId != null) 't.file_id = ?',
      ];
      rows = db().select(
        'SELECT t.file_id, t.line_index, t.status, t.title, t.normalized_text, '
        't.occurrence_index, p.focus_date, vf.rel_path, vf.os_rel_path, '
        "vf.title AS file_title, COALESCE(fp.privacy_level, 'normal') AS privacy_level "
        'FROM file_tasks t '
        'INNER JOIN vault_files vf ON vf.file_id = t.file_id '
        'LEFT JOIN file_privacy fp ON fp.file_id = vf.file_id '
        'LEFT JOIN file_task_plans p '
        '  ON p.file_id = t.file_id '
        '  AND p.normalized_text = t.normalized_text '
        '  AND p.occurrence_index = t.occurrence_index '
        'WHERE ${prefixedWhere.join(' AND ')} '
        'ORDER BY vf.rel_path ASC, t.line_index ASC',
        args,
      );
    }

    final matcher = _rulesMatcher;
    final out = <DerivedFileTask>[];
    for (final row in rows) {
      final relPath = row['rel_path'] as String;
      final osRelPath = row['os_rel_path'] as String;
      if (FileVaultLayout.isRulesFilePath(osRelPath)) {
        continue;
      }
      if (matcher != null) {
        final fileScope = matcher.scopeForPath(relPath);
        if (fileScope.isIgnored) {
          continue;
        }
        if (!includeExcluded && fileScope.excludeFromTasks) {
          continue;
        }
      }
      out.add(
        DerivedFileTask(
          fileId: row['file_id'] as String,
          relPath: relPath,
          osRelPath: osRelPath,
          fileTitle: row['file_title'] as String?,
          lineIndex: row['line_index'] as int,
          status:
              TaskStatus.tryParse(row['status'] as String) ?? TaskStatus.open,
          title: row['title'] as String,
          normalizedText: row['normalized_text'] as String,
          occurrenceIndex: row['occurrence_index'] as int,
          focusDate: row['focus_date'] as String?,
          privacyLevel:
              PrivacyLevel.tryParse(row['privacy_level'] as String) ??
              PrivacyLevel.normal,
        ),
      );
    }
    return List<DerivedFileTask>.unmodifiable(out);
  }

  @override
  void setTaskFocusDate(TaskFingerprint fingerprint, String? focusDate) {
    final file = index.byId(fingerprint.fileId);
    if (file == null || file.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'File ${fingerprint.fileId} not found',
      );
    }
    final nowIso = clock().toUtc().toIso8601String();
    runWriteTx<void>((tx) {
      tx.execute(
        'INSERT INTO file_task_plans '
        '(file_id, normalized_text, occurrence_index, focus_date, updated_at) '
        'VALUES (?, ?, ?, ?, ?) '
        'ON CONFLICT(file_id, normalized_text, occurrence_index) DO UPDATE SET '
        'focus_date = excluded.focus_date, updated_at = excluded.updated_at',
        <Object?>[
          fingerprint.fileId,
          fingerprint.normalizedText,
          fingerprint.occurrenceIndex,
          focusDate,
          nowIso,
        ],
      );
    });
  }

  @override
  Future<DerivedFileTask> updateTaskStatus({
    required String fileId,
    required int lineIndex,
    required TaskStatus status,
    TaskFingerprint? expectedFingerprint,
  }) async {
    if (expectedFingerprint != null && expectedFingerprint.fileId != fileId) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'expectedFingerprint.fileId does not match fileId',
      );
    }
    final file = index.byId(fileId);
    if (file == null || file.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'File $fileId not found',
      );
    }
    final diskFile = layout.fileOf(file.osRelPath);
    if (!diskFile.existsSync()) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'File missing on disk: ${file.osRelPath}',
      );
    }

    final rawBytes = await _readTaskFileBytesWithRetry(diskFile);
    final baseSha = sha256OfBytes(rawBytes);
    final currentBody = utf8.decode(rawBytes, allowMalformed: true);
    final targetLineIndex = _resolveLiveTaskLineIndex(
      bodyMd: currentBody,
      requestedLineIndex: lineIndex,
      expectedFingerprint: expectedFingerprint,
      osRelPath: file.osRelPath,
    );

    final String updatedBody;
    try {
      updatedBody = bfm.toggleTaskLine(
        currentBody,
        lineIndex: targetLineIndex,
        newStatus: status,
      );
    } on Object catch (error) {
      throw BlinkException(
        code: BlinkErrorCode.conflictPreserved,
        message:
            'Task at line $targetLineIndex in ${file.osRelPath} is no longer '
            'a valid checklist item',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.taskLineChanged,
            message: '$error',
            path: file.osRelPath,
          ),
        ],
        cause: error,
      );
    }

    if (updatedBody != currentBody) {
      await writer.writeString(
        file.osRelPath,
        updatedBody,
        expectedBaseSha256: baseSha,
        origin: RevisionOrigin.app,
      );
    }
    await derivations.deriveFile(fileId, content: updatedBody);
    final matches = listTasks(
      fileId: fileId,
      includeExcluded: true,
    ).where((t) => t.lineIndex == targetLineIndex).toList(growable: false);
    if (matches.isEmpty) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Task at line $targetLineIndex not found after toggle',
      );
    }
    return matches.single;
  }

  int _resolveLiveTaskLineIndex({
    required String bodyMd,
    required int requestedLineIndex,
    required TaskFingerprint? expectedFingerprint,
    required String osRelPath,
  }) {
    final extracted = bfm.extractForIndex(bodyMd);
    final seenCounts = <String, int>{};
    final liveTasks = <({BfmTaskItem item, String norm, int occ})>[];
    for (final item in extracted.document.tasks) {
      final norm = normalizeTaskText(item.title);
      final occ = seenCounts[norm] ?? 0;
      seenCounts[norm] = occ + 1;
      liveTasks.add((item: item, norm: norm, occ: occ));
    }

    ({BfmTaskItem item, String norm, int occ})? atRequested;
    for (final entry in liveTasks) {
      if (entry.item.lineIndex == requestedLineIndex) {
        atRequested = entry;
        break;
      }
    }

    if (expectedFingerprint == null) {
      if (atRequested != null) {
        return requestedLineIndex;
      }
      throw BlinkException(
        code: BlinkErrorCode.conflictPreserved,
        message:
            'Task at line $requestedLineIndex in $osRelPath changed or was removed',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.taskLineChanged,
            message: 'line $requestedLineIndex is not a checklist item',
            path: osRelPath,
          ),
        ],
      );
    }

    // 1. Exact line + exact fingerprint match.
    if (atRequested != null &&
        atRequested.norm == expectedFingerprint.normalizedText &&
        atRequested.occ == expectedFingerprint.occurrenceIndex) {
      return requestedLineIndex;
    }

    // 2. Shifted line recovery: unique exact `(normalizedText, occurrenceIndex)`.
    final exactFingerprintMatches = liveTasks
        .where(
          (e) =>
              e.norm == expectedFingerprint.normalizedText &&
              e.occ == expectedFingerprint.occurrenceIndex,
        )
        .toList(growable: false);
    if (exactFingerprintMatches.length == 1) {
      return exactFingerprintMatches.single.item.lineIndex;
    }

    // 3. Same line still holds the same normalized task text (e.g., an earlier
    //    duplicate was removed, shifting occurrenceIndex by 1).
    if (atRequested != null &&
        atRequested.norm == expectedFingerprint.normalizedText) {
      return requestedLineIndex;
    }

    // 4. Unique normalized text match elsewhere in the file when only one
    //    instance of that task exists.
    final uniqueTextMatches = liveTasks
        .where((e) => e.norm == expectedFingerprint.normalizedText)
        .toList(growable: false);
    if (uniqueTextMatches.length == 1) {
      return uniqueTextMatches.single.item.lineIndex;
    }

    throw BlinkException(
      code: BlinkErrorCode.conflictPreserved,
      message:
          'Task in $osRelPath moved or changed externally; refresh tasks and try again',
      diagnostics: <BlinkDiagnostic>[
        BlinkDiagnostic(
          code: FileVaultDiagnosticCodes.taskLineChanged,
          message:
              'task fingerprint no longer matches line $requestedLineIndex',
          path: osRelPath,
        ),
      ],
    );
  }

  static Future<Uint8List> _readTaskFileBytesWithRetry(File file) async {
    const delays = <int>[100, 300, 800];
    for (var attempt = 0; ; attempt++) {
      try {
        return await file.readAsBytes();
      } on FileSystemException catch (error) {
        final code = error.osError?.errorCode;
        final transient = Platform.isWindows
            ? (code == 5 || code == 32 || code == 33)
            : (code == 13 || code == 16);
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

  @override
  Map<String, int> listTagCounts({
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final rows = scope == PrivacyScope.normalOnly
        ? db().select(
            'SELECT tag, COUNT(*) AS c FROM v_normal_file_tags '
            'GROUP BY tag ORDER BY c DESC, tag ASC',
          )
        : db().select(
            'SELECT ft.tag, COUNT(*) AS c '
            'FROM file_tags ft '
            'INNER JOIN vault_files vf ON vf.file_id = ft.file_id '
            'WHERE vf.deleted_at IS NULL '
            'GROUP BY ft.tag ORDER BY c DESC, ft.tag ASC',
          );
    return <String, int>{
      for (final row in rows) row['tag'] as String: row['c'] as int,
    };
  }

  @override
  List<VaultFileRecord> listFilesByTag(
    String tag, {
    bool includeSubtags = false,
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final norm = tag.trim().toLowerCase();
    if (norm.isEmpty) {
      return const <VaultFileRecord>[];
    }
    final tagTable = scope == PrivacyScope.normalOnly
        ? 'v_normal_file_tags'
        : 'file_tags';
    final fileTable = scope == PrivacyScope.normalOnly
        ? 'v_normal_vault_files'
        : 'vault_files';
    final where = <String>[
      if (scope != PrivacyScope.normalOnly) 'vf.deleted_at IS NULL',
      includeSubtags
          ? '(ft.tag = ? OR substr(ft.tag, 1, length(?)) = ?)'
          : 'ft.tag = ?',
    ];
    final args = <Object?>[
      norm,
      if (includeSubtags) ...<Object?>['$norm/', '$norm/'],
    ];
    final rows = db().select(
      'SELECT DISTINCT vf.file_id, vf.rel_path, vf.canonical_key, '
      'vf.local_rel_path, vf.local_canonical_key, vf.os_rel_path, '
      'vf.remap_reason, vf.path_conflict_kind, vf.kind, vf.ext, vf.byte_size, '
      'vf.mtime, vf.content_sha256, vf.title, vf.created_at, vf.first_seen_at, '
      'vf.deleted_at, vf.legacy_entry_id '
      'FROM $tagTable ft '
      'INNER JOIN $fileTable vf ON vf.file_id = ft.file_id '
      'WHERE ${where.join(' AND ')} '
      'ORDER BY vf.mtime DESC, vf.file_id DESC',
      args,
    );
    final matcher = _rulesMatcher;
    return rows
        .map(_recordFromRow)
        .where(
          (rec) =>
              !FileVaultLayout.isRulesFilePath(rec.osRelPath) &&
              !(matcher?.isIgnored(rec.osRelPath) ?? false),
        )
        .toList(growable: false);
  }

  @override
  List<BfmHeading> listHeadings(
    String fileId, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
  }) {
    final table = scope == PrivacyScope.normalOnly
        ? 'v_normal_file_headings'
        : 'file_headings';
    final rows = db().select(
      'SELECT level, title, line_index FROM $table '
      'WHERE file_id = ? ORDER BY order_index ASC',
      <Object?>[fileId],
    );
    return rows
        .map(
          (r) => BfmHeading(
            level: r['level'] as int,
            title: r['title'] as String,
            lineIndex: r['line_index'] as int,
          ),
        )
        .toList(growable: false);
  }

  // ---------------------------------------------------------------------------
  // Private helpers
  // ---------------------------------------------------------------------------

  ({String body, bool forcePrivateSticky}) _prepareMarkdownForPrivacy({
    required String bodyMd,
    required String targetOsRelPath,
    required bool privacyLocked,
    required bool appendPrivateTag,
  }) {
    if (!privacyLocked) {
      return (body: bodyMd, forcePrivateSticky: false);
    }
    final parsed = bfm.parse(bodyMd);
    if (parsed.hasPrivateToken ||
        privacy.isPathInPrivateFolder(targetOsRelPath)) {
      return (body: bodyMd, forcePrivateSticky: false);
    }
    if (!appendPrivateTag) {
      return (body: bodyMd, forcePrivateSticky: true);
    }
    final String withTag;
    if (bodyMd.trim().isEmpty) {
      withTag = '#private\n';
    } else if (bodyMd.endsWith('\n')) {
      withTag = '$bodyMd\n#private\n';
    } else {
      withTag = '$bodyMd\n\n#private\n';
    }
    return (body: withTag, forcePrivateSticky: false);
  }

  String _resolveAttachmentDir({
    required AttachmentPlacement placement,
    required String? sourceNoteOsRelPath,
    required DateTime instant,
  }) {
    String monthlyDir() {
      final local = instant.isUtc ? instant.toLocal() : instant;
      final year = local.year.toString().padLeft(4, '0');
      final month = local.month.toString().padLeft(2, '0');
      return '${_folders.normalizedAttachmentsDir}/$year/$month';
    }

    switch (placement) {
      case AttachmentPlacement.vaultByMonth:
        return monthlyDir();
      case AttachmentPlacement.sameAsNote:
        if (sourceNoteOsRelPath == null || sourceNoteOsRelPath.trim().isEmpty) {
          return monthlyDir();
        }
        return _parentDir(_normalizeOptionalDir(sourceNoteOsRelPath));
      case AttachmentPlacement.noteSubfolder:
        if (sourceNoteOsRelPath == null || sourceNoteOsRelPath.trim().isEmpty) {
          return monthlyDir();
        }
        final parent = _parentDir(_normalizeOptionalDir(sourceNoteOsRelPath));
        final sub = _folders.normalizedNoteAttachmentsSubdir;
        return parent.isEmpty ? sub : '$parent/$sub';
    }
  }

  ({VaultFileRecord file, bool newlyInserted})? _findSameDirDuplicate({
    required String targetDir,
    required int byteSize,
    required String sha256,
  }) {
    final targetDirKey = targetDir.isEmpty
        ? ''
        : rules.canonicalKey(rules.toLogicalRelPath(targetDir));

    // 1. Check indexed active files in the exact same directory.
    final candidates = index.bySizeAndSha(byteSize, sha256);
    for (final rec in candidates) {
      if (rec.isDeleted) {
        continue;
      }
      final recParent = _parentDir(rec.relPath);
      final recParentKey = recParent.isEmpty
          ? ''
          : rules.canonicalKey(recParent);
      if (recParentKey != targetDirKey) {
        continue;
      }
      final diskFile = layout.fileOf(rec.osRelPath);
      if (diskFile.existsSync() && sha256OfFileSync(diskFile) == sha256) {
        return (file: rec, newlyInserted: false);
      }
    }

    // 2. Fallback: check direct files on disk in `targetDir` (if unindexed).
    final dir = layout.directoryOf(targetDir);
    if (!dir.existsSync()) {
      return null;
    }
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! File) {
        continue;
      }
      final name = p.basename(entity.path);
      if (FileVaultLayout.isBlinkTempName(name) ||
          FileVaultLayout.isHiddenName(name) ||
          name == FileVaultLayout.privateFolderMarker) {
        continue;
      }
      final stat = entity.statSync();
      if (stat.size != byteSize) {
        continue;
      }
      if (sha256OfFileSync(entity) == sha256) {
        final osRel = targetDir.isEmpty ? name : '$targetDir/$name';
        final existing = index.activeByOsRelPath(osRel);
        if (existing != null) {
          return (file: existing, newlyInserted: false);
        }
        final inserted = index.insert(
          NewVaultFile(
            osRelPath: osRel,
            byteSize: byteSize,
            mtimeMs: stat.modified.toUtc().millisecondsSinceEpoch,
            contentSha256: sha256,
          ),
        );
        return (file: inserted, newlyInserted: true);
      }
    }
    return null;
  }

  String _dedupeNameInFolder(String dirRel, String desiredName) {
    final siblingKeys = <String>{};
    final dir = layout.directoryOf(dirRel);
    if (dir.existsSync()) {
      for (final entity in dir.listSync(followLinks: false)) {
        final name = p.basename(entity.path);
        final rel = dirRel.isEmpty ? name : '$dirRel/$name';
        siblingKeys.add(rules.canonicalKey(rules.toLogicalRelPath(rel)));
      }
    }
    return rules.dedupeName(desiredName, (candidate) {
      final candidateRel = dirRel.isEmpty ? candidate : '$dirRel/$candidate';
      final key = rules.canonicalKey(rules.toLogicalRelPath(candidateRel));
      return siblingKeys.contains(key) ||
          index.activeByCanonicalKeyOf(candidateRel).isNotEmpty;
    });
  }

  String _pickNoteNameSource({String? title, required String bodyMd}) {
    final explicit = title?.trim();
    if (explicit != null && explicit.isNotEmpty) {
      return explicit;
    }
    final extracted = bfm.extractForIndex(bodyMd);
    if (extracted.title != null && extracted.title!.trim().isNotEmpty) {
      return extracted.title!.trim();
    }
    for (final line in bodyMd.split('\n')) {
      final clean = bfm.toPlainText(line).trim();
      if (clean.isNotEmpty) {
        return clean;
      }
    }
    return '未命名';
  }

  static String _normalizeOptionalDir(String raw) {
    final segments = raw
        .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    if (segments.any((s) => s == '.' || s == '..')) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Folder path must not contain . or ..: $raw',
      );
    }
    return segments.join('/');
  }

  static String _parentDir(String relPath) {
    final slash = relPath.lastIndexOf('/');
    return slash < 0 ? '' : relPath.substring(0, slash);
  }

  static VaultFileRecord _recordFromRow(Row row) {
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
