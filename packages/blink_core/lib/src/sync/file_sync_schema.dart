import 'package:sqlite3/sqlite3.dart';

/// Initializes format 2 file-level sync tables in `.blink/db/blink.db` (#72).
///
/// Kept in a standalone idempotent initializer under `src/sync/` so parallel
/// work in `src/files/` stays merge-free while reusing M4's canonical
/// `sync_oplog`, `outbox_ops`, `sync_devices`, `sync_conflicts`, and
/// `sync_state` schemas alongside format 2 per-file metadata tables.
void initializeFileSyncSchema(Database db) {
  db.execute('''
CREATE TABLE IF NOT EXISTS sync_oplog (
  seq_id INTEGER PRIMARY KEY AUTOINCREMENT,
  device_id TEXT NOT NULL,
  client_op_id TEXT NOT NULL,
  hlc_ts TEXT NOT NULL,
  base_revision INTEGER NOT NULL DEFAULT 0,
  entity_layer TEXT NOT NULL CHECK(entity_layer IN ('raw', 'ai')),
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  op_type TEXT NOT NULL,
  op_origin TEXT NOT NULL,
  privacy_level TEXT NOT NULL CHECK(privacy_level IN ('normal', 'private')),
  payload_json TEXT NOT NULL CHECK(json_valid(payload_json)),
  created_at TEXT NOT NULL,
  UNIQUE (device_id, client_op_id)
);
CREATE INDEX IF NOT EXISTS idx_sync_oplog_entity
  ON sync_oplog (entity_type, entity_id, seq_id DESC);
CREATE INDEX IF NOT EXISTS idx_sync_oplog_hlc
  ON sync_oplog (hlc_ts, device_id, client_op_id);

CREATE TABLE IF NOT EXISTS outbox_ops (
  client_op_id TEXT PRIMARY KEY,
  device_id TEXT NOT NULL,
  hlc_ts TEXT NOT NULL,
  base_revision INTEGER NOT NULL DEFAULT 0,
  entity_layer TEXT NOT NULL CHECK(entity_layer IN ('raw', 'ai')),
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  op_type TEXT NOT NULL,
  op_origin TEXT NOT NULL DEFAULT 'app_ui',
  privacy_level TEXT NOT NULL CHECK(privacy_level IN ('normal', 'private')),
  payload_json TEXT NOT NULL CHECK(json_valid(payload_json)),
  status TEXT NOT NULL DEFAULT 'pending' CHECK(status IN ('pending', 'sent', 'failed')),
  created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_outbox_ops_status
  ON outbox_ops (status, created_at ASC, client_op_id ASC);

CREATE TABLE IF NOT EXISTS sync_devices (
  device_id TEXT PRIMARY KEY,
  device_name TEXT NOT NULL,
  token_sha256 TEXT NOT NULL,
  revoked_at TEXT NULL,
  last_seen_at TEXT NULL,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_conflicts (
  id TEXT PRIMARY KEY,
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  local_copy_id TEXT NOT NULL,
  remote_device_id TEXT NOT NULL,
  remote_device_name TEXT NOT NULL DEFAULT '',
  remote_hlc_ts TEXT NOT NULL,
  local_body_md TEXT NOT NULL,
  remote_body_md TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'open' CHECK(status IN ('open', 'resolved')),
  resolution TEXT NULL,
  created_at TEXT NOT NULL,
  resolved_at TEXT NULL
);
CREATE INDEX IF NOT EXISTS idx_sync_conflicts_status
  ON sync_conflicts (status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_sync_conflicts_entity
  ON sync_conflicts (entity_type, entity_id, status);

CREATE TABLE IF NOT EXISTS sync_state (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS file_sync_meta (
  file_id TEXT PRIMARY KEY REFERENCES vault_files(file_id) ON DELETE CASCADE,
  last_known_sha256 TEXT NULL CHECK(last_known_sha256 IS NULL OR length(last_known_sha256) = 64),
  last_known_rel_path TEXT NULL,
  last_known_os_rel_path TEXT NULL,
  last_content_hlc_ts TEXT NOT NULL DEFAULT '',
  last_content_device_id TEXT NOT NULL DEFAULT '',
  last_content_device_name TEXT NOT NULL DEFAULT '',
  last_content_client_op_id TEXT NOT NULL DEFAULT '',
  last_content_local_time TEXT NULL,
  last_path_hlc_ts TEXT NOT NULL DEFAULT '',
  last_path_device_id TEXT NOT NULL DEFAULT '',
  last_path_client_op_id TEXT NOT NULL DEFAULT '',
  last_delete_hlc_ts TEXT NOT NULL DEFAULT '',
  last_delete_device_id TEXT NOT NULL DEFAULT '',
  last_delete_client_op_id TEXT NOT NULL DEFAULT '',
  last_delete_base_sha256 TEXT NULL CHECK(last_delete_base_sha256 IS NULL OR length(last_delete_base_sha256) = 64),
  last_known_deleted INTEGER NOT NULL DEFAULT 0 CHECK(last_known_deleted IN (0, 1)),
  last_privacy_hlc_ts TEXT NOT NULL DEFAULT '',
  last_privacy_device_id TEXT NOT NULL DEFAULT '',
  last_privacy_client_op_id TEXT NOT NULL DEFAULT '',
  migration_base_sha256 TEXT NULL CHECK(migration_base_sha256 IS NULL OR length(migration_base_sha256) = 64),
  download_state TEXT NOT NULL DEFAULT 'downloaded'
    CHECK(download_state IN ('downloaded', 'placeholder', 'downloading')),
  remote_mime_type TEXT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_file_sync_meta_download
  ON file_sync_meta (download_state);

CREATE TABLE IF NOT EXISTS file_privacy_clears (
  file_id TEXT NOT NULL,
  cleared_op_id TEXT NOT NULL,
  PRIMARY KEY (file_id, cleared_op_id)
);

CREATE TABLE IF NOT EXISTS sync_transport_sent (
  transport_id TEXT NOT NULL,
  seq_id INTEGER NOT NULL,
  PRIMARY KEY (transport_id, seq_id)
);

CREATE TABLE IF NOT EXISTS sync_folders (
  rel_path TEXT PRIMARY KEY,
  canonical_key TEXT NOT NULL,
  local_rel_path TEXT NOT NULL,
  os_rel_path TEXT NOT NULL,
  remap_reason TEXT NULL,
  is_private INTEGER NOT NULL DEFAULT 0 CHECK(is_private IN (0, 1)),
  last_hlc_ts TEXT NOT NULL DEFAULT '',
  last_device_id TEXT NOT NULL DEFAULT '',
  last_client_op_id TEXT NOT NULL DEFAULT '',
  deleted_at TEXT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_sync_folders_canonical
  ON sync_folders (canonical_key, deleted_at);

CREATE TABLE IF NOT EXISTS sync_notices (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  file_id TEXT NULL,
  rel_path TEXT NULL,
  local_rel_path TEXT NULL,
  message TEXT NOT NULL,
  detail_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(detail_json)),
  acknowledged INTEGER NOT NULL DEFAULT 0 CHECK(acknowledged IN (0, 1)),
  created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_sync_notices_ack
  ON sync_notices (acknowledged, created_at DESC);

CREATE TABLE IF NOT EXISTS sync_row_entities (
  entity_type TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  file_id TEXT NULL,
  entity_layer TEXT NOT NULL CHECK(entity_layer IN ('raw', 'ai')),
  privacy_level TEXT NOT NULL CHECK(privacy_level IN ('normal', 'private')),
  hlc_ts TEXT NOT NULL,
  device_id TEXT NOT NULL,
  client_op_id TEXT NOT NULL,
  payload_json TEXT NOT NULL CHECK(json_valid(payload_json)),
  deleted_at TEXT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (entity_type, entity_id)
);
CREATE INDEX IF NOT EXISTS idx_sync_row_entities_file
  ON sync_row_entities (file_id, entity_type);
''');

  // Idempotent additive column check for existing dev DBs created before
  // `last_known_deleted` was added to `file_sync_meta`.
  final metaCols = db
      .select('PRAGMA table_info(file_sync_meta)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!metaCols.contains('last_known_deleted')) {
    db.execute(
      'ALTER TABLE file_sync_meta '
      'ADD COLUMN last_known_deleted INTEGER NOT NULL DEFAULT 0 '
      'CHECK(last_known_deleted IN (0, 1))',
    );
  }
}

/// Table names managed by [initializeFileSyncSchema].
const List<String> fileSyncTables = <String>[
  'sync_oplog',
  'outbox_ops',
  'sync_devices',
  'sync_conflicts',
  'sync_state',
  'file_sync_meta',
  'file_privacy_clears',
  'sync_transport_sent',
  'sync_folders',
  'sync_notices',
  'sync_row_entities',
];
