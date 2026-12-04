import 'package:sqlite3/sqlite3.dart';

import '../vault/vault_schema.dart';

/// Format 2 `.blink/db/blink.db` tables owned by #69 (file identity, history
/// metadata, privacy state, draft slots, trash, pending external deletes).
///
/// Tables are created idempotently (`IF NOT EXISTS`). Rebuilding the index
/// only wipes `.blink/index/`; none of these tables are derived data.
/// Later issues add their own tables (#70 links/tasks, #71 legacy tables,
/// #72 sync tables) next to these.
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
  deleted_at TEXT NULL,
  legacy_entry_id TEXT NULL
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
CREATE INDEX IF NOT EXISTS idx_vault_files_legacy_entry
  ON vault_files (legacy_entry_id) WHERE legacy_entry_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS file_revisions (
  revision_id INTEGER PRIMARY KEY AUTOINCREMENT,
  file_id TEXT NOT NULL REFERENCES vault_files(file_id) ON DELETE CASCADE,
  sha256 TEXT NOT NULL CHECK(length(sha256) = 64),
  byte_size INTEGER NOT NULL CHECK(byte_size >= 0),
  seen_at TEXT NOT NULL,
  origin TEXT NOT NULL CHECK(origin IN ('app', 'external', 'sync', 'migration')),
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
  origin TEXT NOT NULL CHECK(origin IN ('app', 'sync', 'migration')),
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
''');
}

/// Format 2 `.blink/index/fts.db`: the format 1 `fts_normal` / `fts_private`
/// split (`INV-03`) plus `fts_doc_map` so #70 deletes by `rowid` instead of
/// scanning `UNINDEXED doc_id` (SPK-FV-02: 86.6× faster). Fully rebuildable.
void initializeFileVaultFtsSchema(Database ftsDb) {
  initializeFtsDatabaseSchema(ftsDb);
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

/// Table names created by [initializeFileVaultMainSchema] (for tests and
/// integrity checks).
const List<String> fileVaultMainTables = <String>[
  'vault_meta',
  'vault_files',
  'file_revisions',
  'file_privacy',
  'file_drafts',
  'trash_items',
  'pending_external_deletes',
];
