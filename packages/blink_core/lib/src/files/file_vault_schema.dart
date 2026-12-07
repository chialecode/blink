import 'package:sqlite3/sqlite3.dart';

/// Applies BLINK's mandatory SQLite WAL & safety pragmas on [db].
void applyBlinkSqlitePragmas(Database db) {
  db.execute('PRAGMA journal_mode=WAL;');
  db.execute('PRAGMA synchronous=NORMAL;');
  db.execute('PRAGMA busy_timeout=15000;');
  db.execute('PRAGMA foreign_keys=ON;');
  db.execute('PRAGMA temp_store=MEMORY;');
  db.execute('PRAGMA cache_size=-32000;');
}

/// Runs `PRAGMA wal_checkpoint(TRUNCATE)` on [db] before closing (`INV-07`).
void checkpointSqliteTruncate(Database db) {
  db.execute('PRAGMA wal_checkpoint(TRUNCATE);');
}

/// Initializes isolated FTS5 schema (`fts_normal` and `fts_private`) plus
/// `fts_doc_map` in `.blink/index/fts.db` (`INV-03`, `INV-09`).
void initializeFtsDatabaseSchema(Database ftsDb) {
  ftsDb.execute('''
CREATE TABLE IF NOT EXISTS fts_meta (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);

CREATE VIRTUAL TABLE IF NOT EXISTS fts_normal USING fts5(
  doc_id UNINDEXED,
  doc_kind UNINDEXED,
  updated_at UNINDEXED,
  content,
  tokenize='unicode61 remove_diacritics 2'
);

CREATE VIRTUAL TABLE IF NOT EXISTS fts_private USING fts5(
  doc_id UNINDEXED,
  doc_kind UNINDEXED,
  updated_at UNINDEXED,
  content,
  tokenize='unicode61 remove_diacritics 2'
);

CREATE TABLE IF NOT EXISTS fts_doc_map (
  doc_id TEXT PRIMARY KEY,
  is_private INTEGER NOT NULL CHECK(is_private IN (0, 1)),
  fts_rowid INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_fts_doc_map_rowid
  ON fts_doc_map (is_private, fts_rowid);
''');
}

/// Format 2 `.blink/db/blink.db` tables (file identity, history metadata,
/// privacy state, draft slots, trash, pending external deletes, derived
/// headings/tags/tasks/links).
///
/// Tables are created idempotently (`IF NOT EXISTS`). Rebuilding the index
/// only wipes `.blink/index/` and derived tables; retained tables are never
/// wiped. Sync tables are initialized separately by `initializeFileSyncSchema`.
void initializeFileVaultMainSchema(Database db) {
  db.execute('''
CREATE TABLE IF NOT EXISTS vault_meta (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS vault_files (
  file_id TEXT PRIMARY KEY CHECK(length(file_id) = 36),
  rel_path TEXT NOT NULL,
  canonical_key TEXT NOT NULL,
  local_rel_path TEXT NOT NULL,
  local_canonical_key TEXT NOT NULL,
  os_rel_path TEXT NOT NULL,
  remap_reason TEXT NULL CHECK(remap_reason IS NULL OR remap_reason IN (
    'win_reserved', 'invalid_chars', 'trailing_dot_space', 'case_collision',
    'norm_collision', 'segment_too_long', 'path_too_long', 'parent_remapped')),
  path_conflict_kind TEXT NULL CHECK(path_conflict_kind IS NULL OR
    path_conflict_kind IN ('normalization_collision', 'case_collision')),
  kind TEXT NOT NULL CHECK(kind IN (
    'markdown', 'text', 'image', 'video', 'audio', 'ebook', 'other')),
  ext TEXT NOT NULL,
  byte_size INTEGER NOT NULL CHECK(byte_size >= 0),
  mtime INTEGER NOT NULL,
  content_sha256 TEXT NULL CHECK(content_sha256 IS NULL OR length(content_sha256) = 64),
  title TEXT NULL,
  created_at TEXT NOT NULL,
  first_seen_at TEXT NOT NULL,
  deleted_at TEXT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_vault_files_active_os_path
  ON vault_files (os_rel_path) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_vault_files_active_rel_path
  ON vault_files (rel_path) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_vault_files_canonical_key
  ON vault_files (canonical_key, deleted_at);
CREATE INDEX IF NOT EXISTS idx_vault_files_local_canonical_key
  ON vault_files (local_canonical_key, deleted_at);
CREATE INDEX IF NOT EXISTS idx_vault_files_kind_created
  ON vault_files (deleted_at, kind, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_vault_files_size_sha
  ON vault_files (byte_size, content_sha256);

CREATE TABLE IF NOT EXISTS file_revisions (
  revision_id INTEGER PRIMARY KEY AUTOINCREMENT,
  file_id TEXT NOT NULL REFERENCES vault_files(file_id) ON DELETE CASCADE,
  sha256 TEXT NOT NULL CHECK(length(sha256) = 64),
  byte_size INTEGER NOT NULL CHECK(byte_size >= 0),
  seen_at TEXT NOT NULL,
  origin TEXT NOT NULL CHECK(origin IN ('app', 'external', 'sync')),
  device_id TEXT NOT NULL,
  has_content INTEGER NOT NULL DEFAULT 0 CHECK(has_content IN (0, 1))
);
CREATE INDEX IF NOT EXISTS idx_file_revisions_file
  ON file_revisions (file_id, revision_id DESC);
CREATE INDEX IF NOT EXISTS idx_file_revisions_sha
  ON file_revisions (sha256);

CREATE TABLE IF NOT EXISTS file_privacy (
  file_id TEXT PRIMARY KEY REFERENCES vault_files(file_id) ON DELETE CASCADE,
  privacy_level TEXT NOT NULL CHECK(privacy_level IN ('normal', 'private')),
  privacy_source TEXT NULL CHECK(privacy_source IS NULL OR
    privacy_source IN ('tag', 'folder', 'referenced', 'sticky')),
  updated_at TEXT NOT NULL,
  CHECK((privacy_level = 'private') = (privacy_source IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS idx_file_privacy_level
  ON file_privacy (privacy_level);

CREATE TABLE IF NOT EXISTS file_drafts (
  draft_key TEXT PRIMARY KEY,
  file_id TEXT NULL REFERENCES vault_files(file_id) ON DELETE SET NULL,
  rel_path TEXT NOT NULL,
  body TEXT NOT NULL,
  base_sha256 TEXT NULL CHECK(base_sha256 IS NULL OR length(base_sha256) = 64),
  created_at TEXT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_file_drafts_updated
  ON file_drafts (updated_at ASC);

CREATE TABLE IF NOT EXISTS trash_items (
  trash_id TEXT PRIMARY KEY CHECK(length(trash_id) = 36),
  file_id TEXT NULL REFERENCES vault_files(file_id) ON DELETE SET NULL,
  original_rel_path TEXT NOT NULL,
  trash_rel_path TEXT NOT NULL UNIQUE,
  is_directory INTEGER NOT NULL DEFAULT 0 CHECK(is_directory IN (0, 1)),
  byte_size INTEGER NULL,
  content_sha256 TEXT NULL CHECK(content_sha256 IS NULL OR length(content_sha256) = 64),
  deleted_at TEXT NOT NULL,
  origin TEXT NOT NULL CHECK(origin IN ('app', 'sync')),
  restored_at TEXT NULL,
  purged_at TEXT NULL
);
CREATE INDEX IF NOT EXISTS idx_trash_items_live
  ON trash_items (restored_at, purged_at, deleted_at DESC);
CREATE INDEX IF NOT EXISTS idx_trash_items_file
  ON trash_items (file_id);

CREATE TABLE IF NOT EXISTS pending_external_deletes (
  file_id TEXT PRIMARY KEY REFERENCES vault_files(file_id) ON DELETE CASCADE,
  batch_id TEXT NOT NULL,
  os_rel_path TEXT NOT NULL,
  detected_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_pending_external_deletes_batch
  ON pending_external_deletes (batch_id);

-- Retained metadata (#96, INV-03): preserves file identity and sticky privacy
-- when a previously indexed path is temporarily covered by a Layer 1 ignore
-- rule so un-ignoring later restores the exact `file_id` and privacy latch
-- atomically without silent downgrade or sync dual-create duplication.
CREATE TABLE IF NOT EXISTS ignored_file_identities (
  canonical_key TEXT PRIMARY KEY,
  file_id TEXT NOT NULL CHECK(length(file_id) = 36),
  privacy_level TEXT NOT NULL CHECK(privacy_level IN ('normal', 'private')),
  privacy_source TEXT NULL CHECK(privacy_source IS NULL OR
    privacy_source IN ('tag', 'folder', 'referenced', 'sticky')),
  created_at TEXT NULL,
  ignored_at TEXT NOT NULL,
  CHECK((privacy_level = 'private') = (privacy_source IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS idx_ignored_file_identities_file_id
  ON ignored_file_identities (file_id);

-- Retained metadata (#70): task focus plans keyed by task fingerprint
-- (never wiped by index rebuild; text changes naturally orphan old plans).
CREATE TABLE IF NOT EXISTS file_task_plans (
  file_id TEXT NOT NULL REFERENCES vault_files(file_id) ON DELETE CASCADE,
  normalized_text TEXT NOT NULL,
  occurrence_index INTEGER NOT NULL CHECK(occurrence_index >= 0),
  focus_date TEXT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (file_id, normalized_text, occurrence_index)
);
CREATE INDEX IF NOT EXISTS idx_file_task_plans_focus_date
  ON file_task_plans (focus_date) WHERE focus_date IS NOT NULL;

-- Retained metadata (#70): audit queue when external edits remove a live
-- privacy source while sticky privacy stays latched (design §8).
CREATE TABLE IF NOT EXISTS privacy_review_events (
  event_id TEXT PRIMARY KEY CHECK(length(event_id) = 36),
  file_id TEXT NOT NULL REFERENCES vault_files(file_id) ON DELETE CASCADE,
  previous_source TEXT NOT NULL CHECK(previous_source IN (
    'tag', 'folder', 'referenced', 'sticky')),
  reason TEXT NOT NULL CHECK(reason IN (
    'tag_removed', 'moved_out_of_private_folder',
    'unreferenced_by_private', 'private_marker_removed')),
  detected_at TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending' CHECK(status IN (
    'pending', 'downgraded', 'kept_private', 'retagged')),
  resolved_at TEXT NULL
);
CREATE INDEX IF NOT EXISTS idx_privacy_review_events_status
  ON privacy_review_events (status, detected_at DESC);
CREATE INDEX IF NOT EXISTS idx_privacy_review_events_file
  ON privacy_review_events (file_id, status);

-- Derived / rebuildable tables (#70, INV-09): cleared and recomputed from files.
CREATE TABLE IF NOT EXISTS file_headings (
  file_id TEXT NOT NULL REFERENCES vault_files(file_id) ON DELETE CASCADE,
  order_index INTEGER NOT NULL CHECK(order_index >= 0),
  level INTEGER NOT NULL CHECK(level BETWEEN 1 AND 6),
  title TEXT NOT NULL,
  line_index INTEGER NOT NULL CHECK(line_index >= 0),
  PRIMARY KEY (file_id, order_index)
);

CREATE TABLE IF NOT EXISTS file_tags (
  file_id TEXT NOT NULL REFERENCES vault_files(file_id) ON DELETE CASCADE,
  tag TEXT NOT NULL,
  PRIMARY KEY (file_id, tag)
);
CREATE INDEX IF NOT EXISTS idx_file_tags_tag
  ON file_tags (tag, file_id);

CREATE TABLE IF NOT EXISTS file_tasks (
  file_id TEXT NOT NULL REFERENCES vault_files(file_id) ON DELETE CASCADE,
  line_index INTEGER NOT NULL CHECK(line_index >= 0),
  status TEXT NOT NULL CHECK(status IN ('open', 'done', 'deferred', 'dropped')),
  title TEXT NOT NULL,
  normalized_text TEXT NOT NULL,
  occurrence_index INTEGER NOT NULL CHECK(occurrence_index >= 0),
  PRIMARY KEY (file_id, line_index)
);
CREATE INDEX IF NOT EXISTS idx_file_tasks_status
  ON file_tasks (status, file_id);
CREATE INDEX IF NOT EXISTS idx_file_tasks_fingerprint
  ON file_tasks (file_id, normalized_text, occurrence_index);

CREATE TABLE IF NOT EXISTS file_links (
  link_id INTEGER PRIMARY KEY AUTOINCREMENT,
  source_file_id TEXT NOT NULL REFERENCES vault_files(file_id) ON DELETE CASCADE,
  line_index INTEGER NOT NULL CHECK(line_index >= 0),
  syntax_kind TEXT NOT NULL CHECK(syntax_kind IN (
    'wikilink', 'wiki_embed', 'markdown_link', 'markdown_image',
    'legacy_entry', 'legacy_book', 'legacy_blob', 'ai_embed')),
  raw_target TEXT NOT NULL,
  display_text TEXT NULL,
  anchor TEXT NULL,
  resolution_status TEXT NOT NULL CHECK(resolution_status IN (
    'resolved', 'ambiguous', 'broken', 'external', 'derived')),
  target_file_id TEXT NULL REFERENCES vault_files(file_id) ON DELETE SET NULL,
  target_legacy_id TEXT NULL,
  candidates_json TEXT NULL CHECK(candidates_json IS NULL OR json_valid(candidates_json))
);
CREATE INDEX IF NOT EXISTS idx_file_links_source
  ON file_links (source_file_id);
CREATE INDEX IF NOT EXISTS idx_file_links_target
  ON file_links (target_file_id) WHERE target_file_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_file_links_status
  ON file_links (resolution_status);

-- INV-03 normal-scope isolation views (default MCP / external AI normal_only).
CREATE VIEW IF NOT EXISTS v_normal_vault_files AS
  SELECT vf.*
  FROM vault_files vf
  LEFT JOIN file_privacy fp ON fp.file_id = vf.file_id
  WHERE vf.deleted_at IS NULL
    AND COALESCE(fp.privacy_level, 'normal') = 'normal'
    AND vf.os_rel_path != '.blink-private'
    AND vf.os_rel_path NOT LIKE '%/.blink-private';

CREATE VIEW IF NOT EXISTS v_normal_file_tags AS
  SELECT ft.file_id, ft.tag
  FROM file_tags ft
  INNER JOIN v_normal_vault_files vf ON vf.file_id = ft.file_id;

CREATE VIEW IF NOT EXISTS v_normal_file_tasks AS
  SELECT
    t.file_id,
    t.line_index,
    t.status,
    t.title,
    t.normalized_text,
    t.occurrence_index,
    p.focus_date,
    vf.rel_path,
    vf.os_rel_path,
    vf.title AS file_title
  FROM file_tasks t
  INNER JOIN v_normal_vault_files vf ON vf.file_id = t.file_id
  LEFT JOIN file_task_plans p
    ON p.file_id = t.file_id
    AND p.normalized_text = t.normalized_text
    AND p.occurrence_index = t.occurrence_index;

CREATE VIEW IF NOT EXISTS v_normal_file_links AS
  SELECT
    fl.link_id,
    fl.source_file_id,
    fl.line_index,
    fl.syntax_kind,
    fl.raw_target,
    fl.display_text,
    fl.anchor,
    fl.resolution_status,
    fl.target_file_id,
    fl.target_legacy_id,
    CASE
      WHEN fl.candidates_json IS NULL THEN NULL
      ELSE (
        SELECT json_group_array(je.value)
        FROM json_each(fl.candidates_json) je
        INNER JOIN v_normal_vault_files cand ON cand.file_id = je.value
      )
    END AS candidates_json
  FROM file_links fl
  INNER JOIN v_normal_vault_files src ON src.file_id = fl.source_file_id
  WHERE (
      fl.target_file_id IS NULL
      OR EXISTS (
        SELECT 1 FROM v_normal_vault_files dst
        WHERE dst.file_id = fl.target_file_id
      )
    )
    AND (
      fl.candidates_json IS NULL
      OR EXISTS (
        SELECT 1
        FROM json_each(fl.candidates_json) je
        INNER JOIN v_normal_vault_files cand ON cand.file_id = je.value
      )
    );

CREATE VIEW IF NOT EXISTS v_normal_file_headings AS
  SELECT fh.file_id, fh.order_index, fh.level, fh.title, fh.line_index
  FROM file_headings fh
  INNER JOIN v_normal_vault_files vf ON vf.file_id = fh.file_id;
''');
}

/// Format 2 `.blink/index/fts.db`: `fts_normal` / `fts_private` split
/// (`INV-03`) plus `fts_doc_map` so deletes hit `rowid` in O(1) instead of
/// scanning `UNINDEXED doc_id` (`SPK-FV-02`). Fully rebuildable.
void initializeFileVaultFtsSchema(Database ftsDb) {
  initializeFtsDatabaseSchema(ftsDb);
}

/// Retained metadata tables that index rebuild must NEVER clear.
const List<String> fileVaultRetainedTables = <String>[
  'vault_meta',
  'vault_files',
  'file_revisions',
  'file_privacy',
  'file_drafts',
  'trash_items',
  'pending_external_deletes',
  'ignored_file_identities',
  'file_task_plans',
  'privacy_review_events',
];

/// Derived tables that index rebuild safely wipes and recomputes from files.
const List<String> fileVaultDerivedTables = <String>[
  'file_headings',
  'file_tags',
  'file_tasks',
  'file_links',
];

/// Normal-scope SQL views (`INV-03`) hiding `#private`, `.blink-private`, and
/// private-referenced media from `normal_only` readers.
const List<String> fileVaultNormalViews = <String>[
  'v_normal_vault_files',
  'v_normal_file_tags',
  'v_normal_file_tasks',
  'v_normal_file_links',
  'v_normal_file_headings',
];

/// Table names created by [initializeFileVaultMainSchema] (for tests and
/// integrity checks).
const List<String> fileVaultMainTables = <String>[
  ...fileVaultRetainedTables,
  ...fileVaultDerivedTables,
];
