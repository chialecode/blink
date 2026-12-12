import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:sqlite3/sqlite3.dart';

import '../models/blink_models.dart';
import 'file_vault_derivation_models.dart';
import 'file_vault_layout.dart';
import 'file_vault_models.dart';
import 'path_rules.dart' as rules;
import 'vault_rules.dart';

/// Deterministic `.runes` CJK pre-tokenizer shared by indexing and query building.
///
/// Separates every CJK ideograph / Kana / Hangul scalar value with spaces so
/// SQLite's built-in `unicode61 remove_diacritics 2` tokenizer indexes single
/// characters, bigrams, long Chinese phrases, and mixed CJK/Latin queries
/// without external FTS5 native extensions (`INV-09`).
String cjkFtsPretokenize(String plainText) {
  if (plainText.isEmpty) {
    return '';
  }
  final out = StringBuffer();
  var prevWasSpace = true;

  for (final rune in plainText.runes) {
    if (_isCjkTokenRune(rune)) {
      if (!prevWasSpace) {
        out.write(' ');
      }
      out.writeCharCode(rune);
      out.write(' ');
      prevWasSpace = true;
    } else if (_isWhitespaceRune(rune)) {
      if (!prevWasSpace) {
        out.write(' ');
        prevWasSpace = true;
      }
    } else {
      out.writeCharCode(rune);
      prevWasSpace = false;
    }
  }
  return out.toString().trim();
}

/// Converts raw user input into safe FTS5 `MATCH` syntax:
/// - Contiguous CJK runs (`>= 2` runes) become exact adjacent phrases `"字 词"`.
/// - Alphanumeric / Latin tokens are safely quoted so FTS5 operators (`AND`, `OR`,
///   `NOT`, `NEAR`, `:`, `*`, `"`, `^`, `(`, `)`) can never cause syntax errors or injection.
/// - Returns empty string if no searchable terms remain.
String buildSafeFtsMatchQuery(String rawUserQuery) {
  if (rawUserQuery.trim().isEmpty) {
    return '';
  }
  final terms = <String>[];
  final cjkRun = <String>[];
  final wordRun = StringBuffer();

  void flushCjk() {
    if (cjkRun.isEmpty) {
      return;
    }
    terms.add('"${cjkRun.join(' ')}"');
    cjkRun.clear();
  }

  void flushWord() {
    if (wordRun.isEmpty) {
      return;
    }
    final token = wordRun.toString().replaceAll('"', '');
    if (token.isNotEmpty) {
      terms.add('"$token"');
    }
    wordRun.clear();
  }

  for (final rune in rawUserQuery.runes) {
    if (_isCjkTokenRune(rune)) {
      flushWord();
      cjkRun.add(String.fromCharCode(rune));
    } else if (_isWordRune(rune)) {
      flushCjk();
      wordRun.writeCharCode(rune);
    } else {
      flushCjk();
      flushWord();
    }
  }
  flushCjk();
  flushWord();

  return terms.join(' ');
}

/// Format 2 isolated CJK FTS5 search service backed by `.blink/index/fts.db`
/// (`INV-03`, `INV-09`, `SPK-FV-02` `fts_doc_map` O(1) `rowid` deletion).
abstract interface class FileVaultSearchService {
  /// Indexes or updates a single textual file into `fts_normal` or `fts_private`
  /// and records its `rowid` in `fts_doc_map`.
  void indexFileSync(
    VaultFileRecord file, {
    required String plainText,
    required bool isPrivate,
    String? title,
  });

  /// Deletes [fileId] in O(1) via `fts_doc_map` → `WHERE rowid = ?`.
  void removeFileSync(String fileId);

  /// Executes a bulk FTS update inside one `BEGIN IMMEDIATE` transaction.
  void runBatchSync(void Function(FileVaultFtsBatch batch) action);

  /// Searches `fts_normal` (and `fts_private` only when [scope] is
  /// [PrivacyScope.localWithPrivate]), validating hits against active files
  /// (`v_normal_vault_files` under [PrivacyScope.normalOnly]).
  ///
  /// Workspace meta docs and directories configured with
  /// `excludeFromDefaultSearchAndLinks` are omitted unless [includeExcluded]
  /// is `true`. [includeExcluded] NEVER bypasses [PrivacyScope.normalOnly]
  /// (`INV-03`).
  Future<List<FileSearchHit>> search(
    String query, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    List<String>? docKinds,
    FileVaultMode? mode,
    bool includeExcluded = false,
    int limit = 50,
  });
}

/// Prepared-statement batch handle for fast Stage 2 / rebuild FTS writes.
final class FileVaultFtsBatch {
  FileVaultFtsBatch._(this._db)
    : _insertNormal = _db.prepare(
        'INSERT INTO fts_normal (doc_id, doc_kind, updated_at, content) '
        'VALUES (?, ?, ?, ?)',
      ),
      _insertPrivate = _db.prepare(
        'INSERT INTO fts_private (doc_id, doc_kind, updated_at, content) '
        'VALUES (?, ?, ?, ?)',
      ),
      _selectMap = _db.prepare(
        'SELECT is_private, fts_rowid FROM fts_doc_map WHERE doc_id = ? LIMIT 1',
      ),
      _upsertMap = _db.prepare(
        'INSERT OR REPLACE INTO fts_doc_map (doc_id, is_private, fts_rowid) '
        'VALUES (?, ?, ?)',
      ),
      _deleteMap = _db.prepare('DELETE FROM fts_doc_map WHERE doc_id = ?'),
      _deleteNormalRow = _db.prepare('DELETE FROM fts_normal WHERE rowid = ?'),
      _deletePrivateRow = _db.prepare(
        'DELETE FROM fts_private WHERE rowid = ?',
      );

  final Database _db;
  final PreparedStatement _insertNormal;
  final PreparedStatement _insertPrivate;
  final PreparedStatement _selectMap;
  final PreparedStatement _upsertMap;
  final PreparedStatement _deleteMap;
  final PreparedStatement _deleteNormalRow;
  final PreparedStatement _deletePrivateRow;

  void clearAll() {
    _db.execute('DELETE FROM fts_doc_map;');
    _db.execute('DELETE FROM fts_normal;');
    _db.execute('DELETE FROM fts_private;');
  }

  void removeFile(String fileId) {
    final rows = _selectMap.select(<Object?>[fileId]);
    if (rows.isEmpty) {
      return;
    }
    final isPrivate = (rows.first['is_private'] as int) == 1;
    final rowid = rows.first['fts_rowid'] as int;
    if (isPrivate) {
      _deletePrivateRow.execute(<Object?>[rowid]);
    } else {
      _deleteNormalRow.execute(<Object?>[rowid]);
    }
    _deleteMap.execute(<Object?>[fileId]);
  }

  void upsertFile(
    VaultFileRecord file, {
    required String plainText,
    required bool isPrivate,
    String? title,
  }) {
    removeFile(file.fileId);
    if (file.isDeleted) {
      return;
    }
    final combined = _buildIndexedText(
      file: file,
      plainText: plainText,
      title: title,
    );
    final tokenized = cjkFtsPretokenize(combined);
    final updatedIso = DateTime.fromMillisecondsSinceEpoch(
      file.mtimeMs,
      isUtc: true,
    ).toIso8601String();
    final stmt = isPrivate ? _insertPrivate : _insertNormal;
    stmt.execute(<Object?>[
      file.fileId,
      file.kind.wireValue,
      updatedIso,
      tokenized,
    ]);
    final rowid = _db.lastInsertRowId;
    _upsertMap.execute(<Object?>[file.fileId, isPrivate ? 1 : 0, rowid]);
  }

  void _dispose() {
    _insertNormal.close();
    _insertPrivate.close();
    _selectMap.close();
    _upsertMap.close();
    _deleteMap.close();
    _deleteNormalRow.close();
    _deletePrivateRow.close();
  }

  static String _buildIndexedText({
    required VaultFileRecord file,
    required String plainText,
    String? title,
  }) {
    final slash = file.relPath.lastIndexOf('/');
    final baseName = slash < 0
        ? file.relPath
        : file.relPath.substring(slash + 1);
    final stem = rules.splitStemAndExt(baseName).stem;
    final parts = <String>[];
    if (stem.isNotEmpty) {
      parts.add(stem);
    }
    final cleanTitle = title?.trim();
    if (cleanTitle != null && cleanTitle.isNotEmpty && cleanTitle != stem) {
      parts.add(cleanTitle);
    }
    final cleanBody = plainText.trim();
    if (cleanBody.isNotEmpty) {
      parts.add(cleanBody);
    }
    return parts.join('\n');
  }
}

/// SQLite FTS5 implementation of [FileVaultSearchService].
final class SqliteFileVaultSearchService implements FileVaultSearchService {
  SqliteFileVaultSearchService({
    required this._mainDb,
    required this._ftsDb,
    required this._foldersProvider,
    this._rulesProvider,
  });

  final MainDbProvider _mainDb;
  final MainDbProvider _ftsDb;
  final FileVaultFolderSettings Function() _foldersProvider;
  final VaultRulesMatcher Function()? _rulesProvider;
  final Expando<bool> _docMapVerified = Expando<bool>(
    'fv_fts_doc_map_verified',
  );

  @override
  void indexFileSync(
    VaultFileRecord file, {
    required String plainText,
    required bool isPrivate,
    String? title,
  }) {
    runBatchSync(
      (batch) => batch.upsertFile(
        file,
        plainText: plainText,
        isPrivate: isPrivate,
        title: title,
      ),
    );
  }

  @override
  void removeFileSync(String fileId) {
    runBatchSync((batch) => batch.removeFile(fileId));
  }

  @override
  void runBatchSync(void Function(FileVaultFtsBatch batch) action) {
    final ftsDb = _ftsDb();
    ftsDb.execute('BEGIN IMMEDIATE;');
    try {
      _ensureDocMapReadyInTx(ftsDb);
      final batch = FileVaultFtsBatch._(ftsDb);
      try {
        action(batch);
      } finally {
        batch._dispose();
      }
      ftsDb.execute('COMMIT;');
      _docMapVerified[ftsDb] = true;
    } catch (_) {
      try {
        ftsDb.execute('ROLLBACK;');
      } catch (_) {}
      rethrow;
    }
  }

  @override
  Future<List<FileSearchHit>> search(
    String query, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    List<String>? docKinds,
    FileVaultMode? mode,
    bool includeExcluded = false,
    int limit = 50,
  }) async {
    if (limit <= 0) {
      return const <FileSearchHit>[];
    }
    final matchExpr = buildSafeFtsMatchQuery(query);
    if (matchExpr.isEmpty) {
      return const <FileSearchHit>[];
    }

    final ftsDb = _ftsDb();
    final mainDb = _mainDb();
    final folders = _foldersProvider();
    final rulesMatcher = _rulesProvider?.call();
    final pageSize = (mode == null && includeExcluded)
        ? limit.clamp(16, 256)
        : (limit * 4).clamp(64, 256);

    final normalCursor = _FtsTableCursor(
      table: 'fts_normal',
      privacyLevel: PrivacyLevel.normal,
      pageSize: pageSize,
      enabled: true,
    );
    final privateCursor = _FtsTableCursor(
      table: 'fts_private',
      privacyLevel: PrivacyLevel.private,
      pageSize: pageSize,
      enabled: scope == PrivacyScope.localWithPrivate,
    );

    void ensureLoaded(_FtsTableCursor cursor) {
      if (!cursor.enabled || cursor.hasCurrent || cursor.exhausted) {
        return;
      }
      final page = _queryTable(
        ftsDb,
        table: cursor.table,
        privacyLevel: cursor.privacyLevel,
        matchExpr: matchExpr,
        docKinds: docKinds,
        limit: cursor.pageSize,
        offset: cursor.offset,
      );
      cursor.offset += page.length;
      cursor.buffer = page;
      cursor.index = 0;
      if (page.length < cursor.pageSize) {
        cursor.exhausted = true;
      }
      if (page.isNotEmpty) {
        final ids = page.map((h) => h.docId).toSet().toList(growable: false);
        cursor.pageMeta = _loadFileMeta(mainDb, fileIds: ids, scope: scope);
      } else {
        cursor.pageMeta = const <String, _FileSearchMeta>{};
      }
    }

    final results = <FileSearchHit>[];
    final seenDocIds = <String>{};

    while (results.length < limit) {
      ensureLoaded(normalCursor);
      ensureLoaded(privateCursor);

      final _FtsTableCursor? chosen;
      if (normalCursor.hasCurrent && privateCursor.hasCurrent) {
        final cmp = _compareHits(normalCursor.current, privateCursor.current);
        chosen = cmp <= 0 ? normalCursor : privateCursor;
      } else if (normalCursor.hasCurrent) {
        chosen = normalCursor;
      } else if (privateCursor.hasCurrent) {
        chosen = privateCursor;
      } else {
        break;
      }

      final hit = chosen.current;
      final meta = chosen.pageMeta[hit.docId];
      chosen.advance();

      if (meta == null || !seenDocIds.add(hit.docId)) {
        continue;
      }
      // Double-guard INV-03: normalOnly must never return a private file even
      // if fts.db temporarily held a stale row before re-derivation.
      if (scope == PrivacyScope.normalOnly && meta.isPrivate) {
        continue;
      }
      if (FileVaultLayout.isRulesFilePath(meta.osRelPath)) {
        continue;
      }
      final fileScope =
          rulesMatcher?.scopeForPath(meta.relPath) ?? VaultFileScope.normal;
      if (fileScope.isIgnored) {
        continue;
      }
      if (!includeExcluded && fileScope.excludeFromDefaultSearch) {
        continue;
      }
      if (mode != null && !_matchesMode(meta, mode, folders)) {
        continue;
      }
      if (mode == FileVaultMode.notes &&
          !includeExcluded &&
          fileScope.excludeFromNotes) {
        continue;
      }
      results.add(
        FileSearchHit(
          fileId: hit.docId,
          relPath: meta.relPath,
          osRelPath: meta.osRelPath,
          fileTitle: meta.title,
          docKind: hit.docKind,
          snippet: hit.snippet,
          rank: hit.rank,
          privacyLevel: meta.isPrivate
              ? PrivacyLevel.private
              : PrivacyLevel.normal,
          updatedAtUtc: hit.updatedAtUtc,
          isWorkspaceMetaDoc: fileScope.isWorkspaceMetaDoc,
          isExcludedScope: fileScope.isExcludedByDirectoryScope,
        ),
      );
    }

    return results;
  }

  static int _compareHits(_RawFtsHit a, _RawFtsHit b) {
    final rankCmp = a.rank.compareTo(b.rank);
    if (rankCmp != 0) {
      return rankCmp;
    }
    return b.updatedAtUtc.compareTo(a.updatedAtUtc);
  }

  void _ensureDocMapReadyInTx(Database ftsDb) {
    if (_docMapVerified[ftsDb] == true) {
      return;
    }
    final rows = ftsDb.select(
      "SELECT value FROM fts_meta WHERE key = 'doc_map_ready' LIMIT 1",
    );
    if (rows.isEmpty || rows.first['value'] != '1') {
      ftsDb.execute(
        'INSERT OR REPLACE INTO fts_doc_map (doc_id, is_private, fts_rowid) '
        'SELECT doc_id, 0, rowid FROM fts_normal',
      );
      ftsDb.execute(
        'INSERT OR REPLACE INTO fts_doc_map (doc_id, is_private, fts_rowid) '
        'SELECT doc_id, 1, rowid FROM fts_private',
      );
      ftsDb.execute(
        "INSERT INTO fts_meta (key, value) VALUES ('doc_map_ready', '1') "
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
      );
    }
  }

  List<_RawFtsHit> _queryTable(
    Database ftsDb, {
    required String table,
    required PrivacyLevel privacyLevel,
    required String matchExpr,
    required List<String>? docKinds,
    required int limit,
    int offset = 0,
  }) {
    final params = <Object?>[matchExpr];
    final kindClause = StringBuffer();
    if (docKinds != null && docKinds.isNotEmpty) {
      final placeholders = List<String>.filled(docKinds.length, '?').join(', ');
      kindClause.write(' AND doc_kind IN ($placeholders)');
      params.addAll(docKinds);
    }
    params.add(limit);
    params.add(offset);

    final rows = ftsDb.select(
      'SELECT doc_id, doc_kind, updated_at, '
      "snippet($table, 3, '[', ']', '...', 16) AS hit_snippet, "
      'bm25($table) AS score '
      'FROM $table '
      'WHERE $table MATCH ?$kindClause '
      'ORDER BY score ASC, updated_at DESC, rowid ASC '
      'LIMIT ? OFFSET ?',
      params,
    );

    return rows
        .map(
          (row) => _RawFtsHit(
            docId: row['doc_id'] as String,
            docKind: row['doc_kind'] as String,
            snippet: (row['hit_snippet'] as String? ?? '').trim(),
            rank: (row['score'] as num?)?.toDouble() ?? 0.0,
            privacyLevel: privacyLevel,
            updatedAtUtc: DateTime.parse(row['updated_at'] as String).toUtc(),
          ),
        )
        .toList(growable: false);
  }

  Map<String, _FileSearchMeta> _loadFileMeta(
    Database mainDb, {
    required List<String> fileIds,
    required PrivacyScope scope,
  }) {
    if (fileIds.isEmpty) {
      return const <String, _FileSearchMeta>{};
    }
    final result = <String, _FileSearchMeta>{};
    const chunkSize = 200;
    for (var start = 0; start < fileIds.length; start += chunkSize) {
      final end = start + chunkSize < fileIds.length
          ? start + chunkSize
          : fileIds.length;
      final chunk = fileIds.sublist(start, end);
      final placeholders = List<String>.filled(chunk.length, '?').join(', ');
      final rows = scope == PrivacyScope.normalOnly
          ? mainDb.select(
              'SELECT file_id, rel_path, canonical_key, os_rel_path, kind, ext, '
              "title, 'normal' AS privacy_level "
              'FROM v_normal_vault_files '
              'WHERE file_id IN ($placeholders)',
              chunk,
            )
          : mainDb.select(
              'SELECT vf.file_id, vf.rel_path, vf.canonical_key, vf.os_rel_path, '
              "vf.kind, vf.ext, vf.title, COALESCE(fp.privacy_level, 'normal') AS privacy_level "
              'FROM vault_files vf '
              'LEFT JOIN file_privacy fp ON fp.file_id = vf.file_id '
              'WHERE vf.deleted_at IS NULL AND vf.file_id IN ($placeholders)',
              chunk,
            );
      for (final row in rows) {
        final id = row['file_id'] as String;
        result[id] = _FileSearchMeta(
          fileId: id,
          relPath: row['rel_path'] as String,
          canonicalKey: row['canonical_key'] as String,
          osRelPath: row['os_rel_path'] as String,
          kind:
              VaultFileKind.tryParse(row['kind'] as String) ??
              VaultFileKind.other,
          ext: row['ext'] as String,
          title: row['title'] as String?,
          isPrivate:
              (row['privacy_level'] as String) ==
              PrivacyLevel.private.wireValue,
        );
      }
    }
    return result;
  }

  bool _matchesMode(
    _FileSearchMeta meta,
    FileVaultMode mode,
    FileVaultFolderSettings folders,
  ) {
    final isBlink =
        meta.kind == VaultFileKind.markdown &&
        meta.ext == 'md' &&
        meta.canonicalKey.startsWith(folders.blinksCanonicalPrefix);
    switch (mode) {
      case FileVaultMode.files:
      case FileVaultMode.tasks:
        return true;
      case FileVaultMode.blinks:
        return isBlink;
      case FileVaultMode.notes:
        return (meta.kind == VaultFileKind.markdown ||
                meta.kind == VaultFileKind.text) &&
            !isBlink;
      case FileVaultMode.media:
      case FileVaultMode.unreferencedMedia:
        return meta.kind == VaultFileKind.image ||
            meta.kind == VaultFileKind.video ||
            meta.kind == VaultFileKind.audio;
      case FileVaultMode.ebooks:
        return meta.kind == VaultFileKind.ebook;
    }
  }
}

final class _FtsTableCursor {
  _FtsTableCursor({
    required this.table,
    required this.privacyLevel,
    required this.pageSize,
    required this.enabled,
  });

  final String table;
  final PrivacyLevel privacyLevel;
  final int pageSize;
  final bool enabled;

  int offset = 0;
  bool exhausted = false;
  List<_RawFtsHit> buffer = const <_RawFtsHit>[];
  int index = 0;
  Map<String, _FileSearchMeta> pageMeta = const <String, _FileSearchMeta>{};

  bool get hasCurrent => index < buffer.length;
  _RawFtsHit get current => buffer[index];

  void advance() {
    index++;
  }
}

final class _RawFtsHit {
  const _RawFtsHit({
    required this.docId,
    required this.docKind,
    required this.snippet,
    required this.rank,
    required this.privacyLevel,
    required this.updatedAtUtc,
  });

  final String docId;
  final String docKind;
  final String snippet;
  final double rank;
  final PrivacyLevel privacyLevel;
  final DateTime updatedAtUtc;
}

final class _FileSearchMeta {
  const _FileSearchMeta({
    required this.fileId,
    required this.relPath,
    required this.canonicalKey,
    required this.osRelPath,
    required this.kind,
    required this.ext,
    this.title,
    required this.isPrivate,
  });

  final String fileId;
  final String relPath;
  final String canonicalKey;
  final String osRelPath;
  final VaultFileKind kind;
  final String ext;
  final String? title;
  final bool isPrivate;
}

bool _isCjkTokenRune(int rune) =>
    // CJK Unified Ideographs & Extension A
    (rune >= 0x3400 && rune <= 0x4DBF) ||
    (rune >= 0x4E00 && rune <= 0x9FFF) ||
    // CJK Compatibility Ideographs
    (rune >= 0xF900 && rune <= 0xFAFF) ||
    // Hiragana & Katakana
    (rune >= 0x3040 && rune <= 0x30FF) ||
    (rune >= 0x31F0 && rune <= 0x31FF) ||
    // Hangul Syllables & Jamo
    (rune >= 0x1100 && rune <= 0x11FF) ||
    (rune >= 0x3130 && rune <= 0x318F) ||
    (rune >= 0xAC00 && rune <= 0xD7AF) ||
    // CJK Extensions B..G
    (rune >= 0x20000 && rune <= 0x323AF);

bool _isWhitespaceRune(int rune) =>
    rune == 0x20 ||
    rune == 0x09 ||
    rune == 0x0A ||
    rune == 0x0D ||
    rune == 0x3000;

bool _isWordRune(int rune) =>
    (rune >= 0x30 && rune <= 0x39) || // 0-9
    (rune >= 0x41 && rune <= 0x5A) || // A-Z
    (rune >= 0x61 && rune <= 0x7A) || // a-z
    rune == 0x5F || // _
    (rune >= 0x00C0 && rune <= 0x024F); // Latin accented letters
