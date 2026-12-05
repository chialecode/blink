import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';

import '../bfm/bfm_engine.dart';
import '../models/blink_models.dart';

/// A single BM25-ranked search result returned by [FtsSearchService.search].
@immutable
final class FtsSearchHit {
  const FtsSearchHit({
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

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FtsSearchHit &&
          docId == other.docId &&
          docKind == other.docKind &&
          snippet == other.snippet &&
          rank == other.rank &&
          privacyLevel == other.privacyLevel &&
          updatedAtUtc.isAtSameMomentAs(other.updatedAtUtc);

  @override
  int get hashCode => Object.hash(
    docId,
    docKind,
    snippet,
    rank,
    privacyLevel,
    updatedAtUtc.toUtc(),
  );
}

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

/// Isolated `index/fts.db` CJK FTS5 search service (`INV-03`, `INV-09`).
abstract interface class FtsSearchService {
  Future<List<FtsSearchHit>> search(
    String query, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    List<String>? docKinds,
    int limit = 50,
  });

  Future<void> indexEntry(RawEntry entry);

  Future<void> removeDocument(String docId);

  /// Wipes and deterministically rebuilds `index/fts.db` from `raw_*` (`INV-09`).
  Future<void> rebuildFromDatabase();
}

/// SQLite FTS5 implementation backed by isolated `index/fts.db`.
final class SqliteFtsSearchService implements FtsSearchService {
  SqliteFtsSearchService({
    required this._mainDbProvider,
    required this._ftsDbProvider,
    required this._bfm,
  });

  final Database Function() _mainDbProvider;
  final Database Function() _ftsDbProvider;
  final BfmEngine _bfm;
  final Expando<bool> _docMapVerified = Expando<bool>('fts_doc_map_verified');

  @override
  Future<List<FtsSearchHit>> search(
    String query, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    List<String>? docKinds,
    int limit = 50,
  }) async {
    if (limit <= 0) {
      return const <FtsSearchHit>[];
    }
    final matchExpr = buildSafeFtsMatchQuery(query);
    if (matchExpr.isEmpty) {
      return const <FtsSearchHit>[];
    }

    final ftsDb = _ftsDbProvider();
    final hits = <FtsSearchHit>[
      ..._queryTable(
        ftsDb,
        table: 'fts_normal',
        privacyLevel: PrivacyLevel.normal,
        matchExpr: matchExpr,
        docKinds: docKinds,
        limit: limit,
      ),
      if (scope == PrivacyScope.localWithPrivate)
        ..._queryTable(
          ftsDb,
          table: 'fts_private',
          privacyLevel: PrivacyLevel.private,
          matchExpr: matchExpr,
          docKinds: docKinds,
          limit: limit,
        ),
    ];

    hits.sort((a, b) {
      final rankCmp = a.rank.compareTo(
        b.rank,
      ); // SQLite BM25: more negative = better match.
      if (rankCmp != 0) {
        return rankCmp;
      }
      return b.updatedAtUtc.compareTo(a.updatedAtUtc);
    });

    if (hits.length > limit) {
      return hits.sublist(0, limit);
    }
    return hits;
  }

  /// Synchronous helper used inside `RawRepository` write paths so `fts_normal`/`fts_private`
  /// stay strictly synchronized with `raw_entries`.
  void indexEntrySync(RawEntry entry) {
    final ftsDb = _ftsDbProvider();
    ftsDb.execute('BEGIN IMMEDIATE;');
    try {
      _removeDocInTx(ftsDb, entry.id);
      if (!entry.isDeleted) {
        final plain = _bfm.toPlainText(entry.bodyMd);
        final tokenized = cjkFtsPretokenize(plain);
        _insertDocInTx(
          ftsDb,
          docId: entry.id,
          docKind: 'entry',
          updatedAtIso: entry.updatedAtUtc.toUtc().toIso8601String(),
          tokenizedContent: tokenized,
          isPrivate: entry.isPrivate,
        );
      }
      ftsDb.execute('COMMIT;');
      _docMapVerified[ftsDb] = true;
    } catch (_) {
      ftsDb.execute('ROLLBACK;');
      rethrow;
    }
  }

  /// Synchronous helper to index or remove a single `RawTask`.
  void indexTaskSync(RawTask task) {
    final ftsDb = _ftsDbProvider();
    ftsDb.execute('BEGIN IMMEDIATE;');
    try {
      _removeDocInTx(ftsDb, task.id);
      if (!task.isDeleted) {
        final tokenized = cjkFtsPretokenize(task.title);
        _insertDocInTx(
          ftsDb,
          docId: task.id,
          docKind: 'task',
          updatedAtIso: task.updatedAtUtc.toUtc().toIso8601String(),
          tokenizedContent: tokenized,
          isPrivate: task.isPrivate,
        );
      }
      ftsDb.execute('COMMIT;');
      _docMapVerified[ftsDb] = true;
    } catch (_) {
      ftsDb.execute('ROLLBACK;');
      rethrow;
    }
  }

  void removeDocumentSync(String docId) {
    final ftsDb = _ftsDbProvider();
    ftsDb.execute('BEGIN IMMEDIATE;');
    try {
      _removeDocInTx(ftsDb, docId);
      ftsDb.execute('COMMIT;');
      _docMapVerified[ftsDb] = true;
    } catch (_) {
      ftsDb.execute('ROLLBACK;');
      rethrow;
    }
  }

  @override
  Future<void> indexEntry(RawEntry entry) async {
    indexEntrySync(entry);
  }

  @override
  Future<void> removeDocument(String docId) async {
    removeDocumentSync(docId);
  }

  @override
  Future<void> rebuildFromDatabase() async {
    final mainDb = _mainDbProvider();
    final ftsDb = _ftsDbProvider();

    final entryRows = mainDb.select(
      'SELECT id, body_md, privacy_level, updated_at '
      'FROM raw_entries WHERE deleted_at IS NULL',
    );
    final taskRows = mainDb.select(
      'SELECT id, title, privacy_level, updated_at '
      'FROM raw_tasks WHERE deleted_at IS NULL',
    );

    ftsDb.execute('BEGIN IMMEDIATE;');
    try {
      _ensureDocMapSchemaInTx(ftsDb);
      ftsDb.execute('DELETE FROM fts_doc_map;');
      ftsDb.execute('DELETE FROM fts_normal;');
      ftsDb.execute('DELETE FROM fts_private;');

      final insertNormal = ftsDb.prepare(
        'INSERT INTO fts_normal (doc_id, doc_kind, updated_at, content) VALUES (?, ?, ?, ?)',
      );
      final insertPrivate = ftsDb.prepare(
        'INSERT INTO fts_private (doc_id, doc_kind, updated_at, content) VALUES (?, ?, ?, ?)',
      );
      final insertMap = ftsDb.prepare(
        'INSERT OR REPLACE INTO fts_doc_map (doc_id, is_private, fts_rowid) '
        'VALUES (?, ?, ?)',
      );
      try {
        for (final row in entryRows) {
          final id = row['id'] as String;
          final bodyMd = row['body_md'] as String;
          final isPrivate =
              (row['privacy_level'] as String) ==
              PrivacyLevel.private.wireValue;
          final updatedAt = row['updated_at'] as String;
          final tokenized = cjkFtsPretokenize(_bfm.toPlainText(bodyMd));
          final stmt = isPrivate ? insertPrivate : insertNormal;
          stmt.execute(<Object?>[id, 'entry', updatedAt, tokenized]);
          insertMap.execute(<Object?>[
            id,
            isPrivate ? 1 : 0,
            ftsDb.lastInsertRowId,
          ]);
        }

        for (final row in taskRows) {
          final id = row['id'] as String;
          final title = row['title'] as String;
          final isPrivate =
              (row['privacy_level'] as String) ==
              PrivacyLevel.private.wireValue;
          final updatedAt = row['updated_at'] as String;
          final tokenized = cjkFtsPretokenize(title);
          final stmt = isPrivate ? insertPrivate : insertNormal;
          stmt.execute(<Object?>[id, 'task', updatedAt, tokenized]);
          insertMap.execute(<Object?>[
            id,
            isPrivate ? 1 : 0,
            ftsDb.lastInsertRowId,
          ]);
        }
      } finally {
        insertNormal.close();
        insertPrivate.close();
        insertMap.close();
      }
      ftsDb.execute(
        "INSERT INTO fts_meta (key, value) VALUES ('doc_map_ready', '1') "
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
      );
      ftsDb.execute('COMMIT;');
      _docMapVerified[ftsDb] = true;
    } catch (_) {
      ftsDb.execute('ROLLBACK;');
      rethrow;
    }
  }

  void _ensureDocMapSchemaInTx(Database ftsDb) {
    ftsDb.execute('''
CREATE TABLE IF NOT EXISTS fts_doc_map (
  doc_id TEXT PRIMARY KEY,
  is_private INTEGER NOT NULL CHECK(is_private IN (0, 1)),
  fts_rowid INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_fts_doc_map_rowid
  ON fts_doc_map (is_private, fts_rowid);
''');
  }

  void _ensureDocMapReadyInTx(Database ftsDb) {
    if (_docMapVerified[ftsDb] == true) {
      return;
    }
    _ensureDocMapSchemaInTx(ftsDb);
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

  void _insertDocInTx(
    Database ftsDb, {
    required String docId,
    required String docKind,
    required String updatedAtIso,
    required String tokenizedContent,
    required bool isPrivate,
  }) {
    final targetTable = isPrivate ? 'fts_private' : 'fts_normal';
    ftsDb.execute(
      'INSERT INTO $targetTable (doc_id, doc_kind, updated_at, content) '
      'VALUES (?, ?, ?, ?)',
      <Object?>[docId, docKind, updatedAtIso, tokenizedContent],
    );
    final rowid = ftsDb.lastInsertRowId;
    ftsDb.execute(
      'INSERT OR REPLACE INTO fts_doc_map (doc_id, is_private, fts_rowid) '
      'VALUES (?, ?, ?)',
      <Object?>[docId, isPrivate ? 1 : 0, rowid],
    );
  }

  void _removeDocInTx(Database ftsDb, String docId) {
    _ensureDocMapReadyInTx(ftsDb);
    final mapped = ftsDb.select(
      'SELECT is_private, fts_rowid FROM fts_doc_map WHERE doc_id = ? LIMIT 1',
      <Object?>[docId],
    );
    if (mapped.isEmpty) {
      return;
    }
    final isPrivate = (mapped.first['is_private'] as int) == 1;
    final ftsRowid = mapped.first['fts_rowid'] as int;
    final table = isPrivate ? 'fts_private' : 'fts_normal';
    ftsDb.execute('DELETE FROM $table WHERE rowid = ?', <Object?>[ftsRowid]);
    ftsDb.execute('DELETE FROM fts_doc_map WHERE doc_id = ?', <Object?>[docId]);
  }

  List<FtsSearchHit> _queryTable(
    Database ftsDb, {
    required String table,
    required PrivacyLevel privacyLevel,
    required String matchExpr,
    required List<String>? docKinds,
    required int limit,
  }) {
    final params = <Object?>[matchExpr];
    final kindClause = StringBuffer();
    if (docKinds != null && docKinds.isNotEmpty) {
      final placeholders = List<String>.filled(docKinds.length, '?').join(', ');
      kindClause.write(' AND doc_kind IN ($placeholders)');
      params.addAll(docKinds);
    }
    params.add(limit);

    final rows = ftsDb.select(
      'SELECT doc_id, doc_kind, updated_at, '
      "snippet($table, 3, '[', ']', '...', 16) AS hit_snippet, "
      'bm25($table) AS score '
      'FROM $table '
      'WHERE $table MATCH ?$kindClause '
      'ORDER BY score ASC, updated_at DESC '
      'LIMIT ?',
      params,
    );

    return rows
        .map(
          (row) => FtsSearchHit(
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
