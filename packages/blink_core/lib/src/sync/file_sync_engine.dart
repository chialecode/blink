import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../bfm/bfm_engine.dart';
import '../errors/blink_error.dart';
import '../files/echo_suppressor.dart';
import '../files/file_hashing.dart';
import '../files/file_vault.dart';
import '../files/file_vault_layout.dart';
import '../files/file_vault_models.dart';
import '../files/path_rules.dart' as rules;
import '../models/blink_models.dart';
import '../utils/atomic_io.dart';
import '../utils/hlc.dart';
import '../utils/uuid_v7.dart';
import 'file_sync_models.dart';
import 'file_sync_path_mapper.dart';
import 'file_sync_schema.dart';
import 'sync_models.dart';
import 'sync_transport.dart';

/// Format 2 file-level causal sync engine (`docs/design/file-vault.md` §9,
/// `SPK-FV-04`, `SPK-FV-05`, `INV-01`, `INV-03`, `INV-05`, `INV-07`, `INV-08`).
///
/// Operates directly on a [FileVault] using pure Dart (`INV-02`) without
/// mutating format 1 `SyncEngine` or `lib/src/files/` internals.
final class FileSyncEngine implements SyncStateStore {
  FileSyncEngine({
    required this.vault,
    this.config = const FileSyncConfig(),
    Map<String, FileSyncRowEntityHandler>? rowEntityHandlers,
    this.defaultTransport,
  }) : _hlcClock = HlcClock(nodeId: vault.deviceId),
       _rowEntityHandlers = Map<String, FileSyncRowEntityHandler>.of(
         rowEntityHandlers ?? const <String, FileSyncRowEntityHandler>{},
       ),
       capabilities =
           config.targetCapabilities ??
           FileSyncPathMapper.probeCapabilities(vault.layout) {
    initializeFileSyncSchema(vault.mainDatabase);
    _primeHlcFromDb();
  }

  final FileVault vault;
  final FileSyncConfig config;

  /// Effective filesystem / OS capabilities used by the three-path mapper.
  final SyncTargetPlatformCapabilities capabilities;

  /// Default transport used by [downloadFileContent] when none is passed explicitly.
  SyncTransport? defaultTransport;

  final HlcClock _hlcClock;
  final Map<String, FileSyncRowEntityHandler> _rowEntityHandlers;

  final StreamController<int> _seqController =
      StreamController<int>.broadcast();
  int _lastBroadcastSeq = 0;

  static const BfmEngine _bfm = BfmEngine();
  static const String _format2SyncOccurredKey = 'format2_sync_occurred';
  static const String _lastFormat2SyncAtKey = 'last_format2_sync_at';

  DateTime _now() => (config.clock ?? DateTime.now)();

  /// Broadcast stream emitting strictly increasing `sync_oplog.seq_id` values.
  Stream<int> get seqStream => _seqController.stream;

  /// Whether this vault has completed at least one format 2 sync cycle
  /// (`SPK-FV-05` §6.6 rollback gate ③).
  bool get hasFormat2SyncOccurred => read(_format2SyncOccurredKey) == '1';

  /// Permanently marks that a format 2 sync exchange has occurred
  /// (`SPK-FV-05` §6.6 rollback gate ③), locking format 1 rollback.
  void markFormat2SyncOccurred({DateTime? atUtc}) {
    final iso = (atUtc ?? _now()).toUtc().toIso8601String();
    write(_format2SyncOccurredKey, '1');
    write(_lastFormat2SyncAtKey, iso);
  }

  /// Binds a default [SyncTransport] used by [downloadFileContent] when no
  /// explicit transport override is supplied.
  void attachDefaultTransport(SyncTransport? transport) {
    defaultTransport = transport;
  }

  /// Registers a pluggable row-level entity handler for [entityType]
  /// (`raw_annotation`, `raw_marginalia_turn`, `task_plan`, `ai_*`).
  void registerRowEntityHandler(
    String entityType,
    FileSyncRowEntityHandler handler,
  ) {
    _rowEntityHandlers[entityType] = handler;
  }

  Future<void> dispose() async {
    if (!_seqController.isClosed) {
      await _seqController.close();
    }
  }

  // ---------------------------------------------------------------------------
  // SyncStateStore & status queries.
  // ---------------------------------------------------------------------------

  @override
  String? read(String key) {
    final rows = vault.mainDatabase.select(
      'SELECT value FROM sync_state WHERE key = ? LIMIT 1',
      <Object?>[key],
    );
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  @override
  void write(String key, String value) {
    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      db.execute(
        'INSERT INTO sync_state (key, value, updated_at) VALUES (?, ?, ?) '
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at',
        <Object?>[key, value, nowIso],
      );
    });
  }

  int getLatestSeqId() =>
      (vault.mainDatabase
              .select(
                'SELECT COALESCE(MAX(seq_id), 0) AS max_seq FROM sync_oplog',
              )
              .first['max_seq']
          as int?) ??
      0;

  int getPendingOutboxCount() =>
      (vault.mainDatabase
              .select(
                "SELECT COUNT(*) AS c FROM outbox_ops WHERE status = 'pending'",
              )
              .first['c']
          as int?) ??
      0;

  int getOpenConflictCount() =>
      (vault.mainDatabase
              .select(
                "SELECT COUNT(*) AS c FROM sync_conflicts WHERE status = 'open'",
              )
              .first['c']
          as int?) ??
      0;

  DateTime? getLastSyncedAtUtc() {
    final raw = read('last_synced_at_utc');
    return raw == null || raw.isEmpty ? null : DateTime.tryParse(raw)?.toUtc();
  }

  SyncStatusSnapshot getSyncStatus() => SyncStatusSnapshot(
    pendingOutboxCount: getPendingOutboxCount(),
    openConflictCount: getOpenConflictCount(),
    latestSeqId: getLatestSeqId(),
    lastSyncedAtUtc: getLastSyncedAtUtc(),
  );

  /// Whether unconfirmed bulk external deletes are currently pending in
  /// `pending_external_deletes` (blocks emitting any `file.delete` / `folder.delete`).
  bool hasPendingBulkExternalDeletes() =>
      vault.scanner.listPendingDeletes().isNotEmpty;

  /// Looks up a migrated file by its format 1 `legacy_entry_id` (`SPK-FV-05` §6.6).
  LegacyEntryFileMatch? findByLegacyEntryId(String legacyEntryId) {
    final rows = vault.mainDatabase.select(
      'SELECT f.file_id, m.migration_base_sha256 '
      'FROM vault_files f '
      'LEFT JOIN file_sync_meta m ON m.file_id = f.file_id '
      'WHERE f.legacy_entry_id = ? LIMIT 1',
      <Object?>[legacyEntryId],
    );
    if (rows.isEmpty) {
      return null;
    }
    final fileId = rows.first['file_id'] as String;
    final record = vault.index.byId(fileId);
    if (record == null) {
      return null;
    }
    return LegacyEntryFileMatch(
      file: record,
      migrationBaseSha256: rows.first['migration_base_sha256'] as String?,
    );
  }

  // ---------------------------------------------------------------------------
  // Privacy, download state, notices, row entities, conflicts, devices.
  // ---------------------------------------------------------------------------

  ({PrivacyLevel level, FilePrivacySource? source}) getFilePrivacy(
    String fileId,
  ) {
    final rows = vault.mainDatabase.select(
      'SELECT privacy_level, privacy_source FROM file_privacy WHERE file_id = ? LIMIT 1',
      <Object?>[fileId],
    );
    if (rows.isEmpty) {
      return (level: PrivacyLevel.normal, source: null);
    }
    final level =
        PrivacyLevel.tryParse(rows.first['privacy_level'] as String?) ??
        PrivacyLevel.normal;
    final source = FilePrivacySource.tryParse(
      rows.first['privacy_source'] as String?,
    );
    return (level: level, source: source);
  }

  FileDownloadState getFileDownloadState(String fileId) {
    final meta = _readFileSyncMeta(fileId);
    return meta?.downloadState ?? FileDownloadState.downloaded;
  }

  /// Lists active files whose content is currently deferred as a mobile placeholder.
  List<VaultFileRecord> listPlaceholderFiles() {
    final rows = vault.mainDatabase.select(
      "SELECT f.file_id FROM vault_files f "
      "JOIN file_sync_meta m ON m.file_id = f.file_id "
      "WHERE f.deleted_at IS NULL AND m.download_state = 'placeholder' "
      'ORDER BY f.rel_path ASC',
    );
    final result = <VaultFileRecord>[];
    for (final row in rows) {
      final record = vault.index.byId(row['file_id'] as String);
      if (record != null) {
        result.add(record);
      }
    }
    return result;
  }

  /// Notice kind persisted in `sync_notices` when a file is skipped for sync
  /// because its size exceeds [effectiveMaxFileSizeBytes] (`INV-11`).
  static const String oversizedSkippedNoticeKind = 'oversized_file_skipped';

  /// Effective single-file sync size protection limit in bytes (`0` = unlimited).
  int get effectiveMaxFileSizeBytes =>
      config.maxFileSizeBytesOverride ?? vault.rules.syncMaxFileSizeBytes;

  bool _exceedsMaxFileSize(int byteSize, {String? relPath}) {
    if (relPath != null && FileVaultLayout.isRulesFilePath(relPath)) {
      return false;
    }
    final limit = effectiveMaxFileSizeBytes;
    return limit > 0 && byteSize > limit;
  }

  /// Lists all currently active local files exceeding [effectiveMaxFileSizeBytes]
  /// plus any unacknowledged `oversized_file_skipped` sync notices (`INV-11`).
  List<OversizedSyncSkippedFile> listOversizedSkippedFiles({
    bool includeAcknowledgedNotices = false,
  }) {
    final limit = effectiveMaxFileSizeBytes;
    final byCanonicalPath = <String, OversizedSyncSkippedFile>{};

    // 1. Persisted sync notices (covers both skipped uploads and skipped remote downloads).
    for (final notice in listNotices(
      onlyUnacknowledged: !includeAcknowledgedNotices,
    )) {
      if (notice.kind != oversizedSkippedNoticeKind) {
        continue;
      }
      final relPath = notice.relPath;
      if (relPath == null || relPath.isEmpty) {
        continue;
      }
      if (vault.rulesMatcher.isIgnored(relPath)) {
        continue;
      }
      final byteSize = (notice.detail['byte_size'] as num?)?.toInt() ?? 0;
      final recordedLimit =
          (notice.detail['limit_bytes'] as num?)?.toInt() ?? limit;
      // If the user raised or disabled the limit and this file now fits, omit stale notices.
      if (limit == 0 || (byteSize > 0 && byteSize <= limit)) {
        continue;
      }
      final direction = (notice.detail['direction'] as String?) ?? 'upload';
      final key = rules.canonicalKey(relPath);
      byCanonicalPath[key] = OversizedSyncSkippedFile(
        fileId: notice.fileId,
        relPath: relPath,
        byteSize: byteSize,
        limitBytes: limit > 0 ? limit : recordedLimit,
        direction: direction,
        detectedAtUtc: notice.createdAtUtc,
      );
    }

    // 2. Active indexed local files currently exceeding the configured threshold.
    if (limit > 0) {
      final rows = vault.mainDatabase.select(
        'SELECT file_id, rel_path, os_rel_path, byte_size, mtime '
        'FROM vault_files '
        'WHERE deleted_at IS NULL AND byte_size > ? '
        'ORDER BY byte_size DESC, rel_path ASC',
        <Object?>[limit],
      );
      for (final row in rows) {
        final relPath = row['rel_path'] as String;
        final osRelPath = row['os_rel_path'] as String;
        if (FileVaultLayout.isRulesFilePath(osRelPath) ||
            FileVaultLayout.isPrivateMarkerPath(osRelPath) ||
            vault.rulesMatcher.isIgnored(osRelPath)) {
          continue;
        }
        final key = rules.canonicalKey(relPath);
        byCanonicalPath.putIfAbsent(
          key,
          () => OversizedSyncSkippedFile(
            fileId: row['file_id'] as String,
            relPath: relPath,
            byteSize: row['byte_size'] as int,
            limitBytes: limit,
            direction: 'local',
            detectedAtUtc: DateTime.fromMillisecondsSinceEpoch(
              row['mtime'] as int,
              isUtc: true,
            ),
          ),
        );
      }
    }

    final result = byCanonicalPath.values.toList(growable: false)
      ..sort((a, b) {
        final sizeCmp = b.byteSize.compareTo(a.byteSize);
        return sizeCmp != 0 ? sizeCmp : a.relPath.compareTo(b.relPath);
      });
    return List<OversizedSyncSkippedFile>.unmodifiable(result);
  }

  List<FileSyncNotice> listNotices({bool onlyUnacknowledged = false}) {
    final rows = onlyUnacknowledged
        ? vault.mainDatabase.select(
            'SELECT * FROM sync_notices WHERE acknowledged = 0 ORDER BY created_at DESC, id DESC',
          )
        : vault.mainDatabase.select(
            'SELECT * FROM sync_notices ORDER BY created_at DESC, id DESC',
          );
    return rows.map(_rowToNotice).toList(growable: false);
  }

  void acknowledgeNotice(String noticeId) {
    vault.writeTransaction<void>((db) {
      db.execute(
        'UPDATE sync_notices SET acknowledged = 1 WHERE id = ?',
        <Object?>[noticeId],
      );
    });
  }

  List<FileSyncRowEntity> listRowEntities({
    String? entityType,
    String? fileId,
    bool includeDeleted = false,
  }) {
    final where = <String>[];
    final args = <Object?>[];
    if (entityType != null) {
      where.add('entity_type = ?');
      args.add(entityType);
    }
    if (fileId != null) {
      where.add('file_id = ?');
      args.add(fileId);
    }
    if (!includeDeleted) {
      where.add('deleted_at IS NULL');
    }
    final clause = where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}';
    final rows = vault.mainDatabase.select(
      'SELECT * FROM sync_row_entities $clause ORDER BY updated_at DESC, entity_id ASC',
      args,
    );
    return rows.map(_rowToRowEntity).toList(growable: false);
  }

  Future<List<SyncConflict>> listOpenConflicts() =>
      listConflicts(status: SyncConflictStatus.open);

  Future<List<SyncConflict>> listConflicts({SyncConflictStatus? status}) async {
    final rows = status != null
        ? vault.mainDatabase.select(
            'SELECT * FROM sync_conflicts WHERE status = ? ORDER BY created_at DESC, id DESC',
            <Object?>[status.wireValue],
          )
        : vault.mainDatabase.select(
            'SELECT * FROM sync_conflicts ORDER BY created_at DESC, id DESC',
          );
    return rows.map(_rowToConflict).toList(growable: false);
  }

  /// Resolves a preserved file-level dual-copy conflict (`sync_conflicts`).
  Future<SyncConflict> resolveConflict({
    required String conflictId,
    required ConflictResolutionChoice resolution,
    String? mergedBodyMd,
  }) async {
    final rows = vault.mainDatabase.select(
      'SELECT * FROM sync_conflicts WHERE id = ? LIMIT 1',
      <Object?>[conflictId],
    );
    if (rows.isEmpty) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Conflict $conflictId not found',
      );
    }
    final conflict = _rowToConflict(rows.first);

    if (conflict.entityType == FileSyncEntityTypes.vaultFile) {
      final mainFile = vault.index.byId(conflict.entityId);
      final copyFile = vault.index.byId(conflict.localCopyId);
      switch (resolution) {
        case ConflictResolutionChoice.keepCurrent:
          if (copyFile != null && !copyFile.isDeleted) {
            await deleteAndRecordFile(copyFile.fileId);
          }
        case ConflictResolutionChoice.keepConflictCopy:
          if (mainFile == null || mainFile.isDeleted) {
            throw BlinkException(
              code: BlinkErrorCode.notFound,
              message: 'Conflict main file ${conflict.entityId} not found',
            );
          }
          Uint8List? replacementBytes;
          if (mergedBodyMd != null) {
            replacementBytes = Uint8List.fromList(utf8.encode(mergedBodyMd));
          } else if (copyFile != null && !copyFile.isDeleted) {
            final copyDisk = vault.layout.fileOf(copyFile.osRelPath);
            if (await copyDisk.exists()) {
              replacementBytes = await copyDisk.readAsBytes();
            } else if (copyFile.contentSha256 != null) {
              replacementBytes = await resolveContentBytes(
                copyFile.contentSha256!,
              );
            }
          }
          if (replacementBytes == null) {
            throw BlinkException(
              code: BlinkErrorCode.notFound,
              message: 'Conflict copy content unavailable',
            );
          }
          await _writeExistingFileContentAndEmitPut(
            mainFile,
            replacementBytes,
            opOrigin: 'app',
          );
          if (copyFile != null && !copyFile.isDeleted) {
            await deleteAndRecordFile(copyFile.fileId);
          }
        case ConflictResolutionChoice.keepBoth:
          // Preserve both files on disk; only mark conflict resolved.
          break;
        case ConflictResolutionChoice.customMerge:
          if (mergedBodyMd == null) {
            throw BlinkException(
              code: BlinkErrorCode.invalidArgument,
              message: 'mergedBodyMd is required for customMerge resolution',
            );
          }
          if (mainFile == null || mainFile.isDeleted) {
            throw BlinkException(
              code: BlinkErrorCode.notFound,
              message: 'Conflict main file ${conflict.entityId} not found',
            );
          }
          await _writeExistingFileContentAndEmitPut(
            mainFile,
            Uint8List.fromList(utf8.encode(mergedBodyMd)),
            opOrigin: 'app',
          );
          if (copyFile != null && !copyFile.isDeleted) {
            await deleteAndRecordFile(copyFile.fileId);
          }
      }
    }

    final resolvedAtUtc = _now().toUtc();
    vault.writeTransaction<void>((db) {
      db.execute(
        "UPDATE sync_conflicts SET status = 'resolved', resolution = ?, resolved_at = ? "
        'WHERE id = ?',
        <Object?>[
          resolution.wireValue,
          resolvedAtUtc.toIso8601String(),
          conflictId,
        ],
      );
    });

    return SyncConflict(
      id: conflict.id,
      entityType: conflict.entityType,
      entityId: conflict.entityId,
      localCopyId: conflict.localCopyId,
      remoteDeviceId: conflict.remoteDeviceId,
      remoteDeviceName: conflict.remoteDeviceName,
      remoteHlcTs: conflict.remoteHlcTs,
      localBodyMd: conflict.localBodyMd,
      remoteBodyMd: conflict.remoteBodyMd,
      status: SyncConflictStatus.resolved,
      resolution: resolution.wireValue,
      createdAtUtc: conflict.createdAtUtc,
      resolvedAtUtc: resolvedAtUtc,
    );
  }

  // ---------------------------------------------------------------------------
  // Device registry (`INV-08`: stores ONLY SHA-256 of device tokens).
  // ---------------------------------------------------------------------------

  Future<SyncDeviceRecord> registerOrUpdateDevice({
    required String deviceId,
    required String deviceName,
    required String tokenSha256,
  }) async {
    if (deviceId.trim().isEmpty || !isLowerHexSha256(tokenSha256)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Invalid deviceId or tokenSha256',
      );
    }
    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final trimmedId = deviceId.trim();
    final trimmedName = deviceName.trim().isEmpty
        ? _shortDeviceLabel(trimmedId)
        : deviceName.trim();

    vault.writeTransaction<void>((db) {
      db.execute(
        'INSERT INTO sync_devices '
        '(device_id, device_name, token_sha256, revoked_at, last_seen_at, created_at) '
        'VALUES (?, ?, ?, NULL, ?, ?) '
        'ON CONFLICT(device_id) DO UPDATE SET '
        'device_name = excluded.device_name, '
        'token_sha256 = excluded.token_sha256, '
        'revoked_at = NULL, '
        'last_seen_at = excluded.last_seen_at',
        <Object?>[trimmedId, trimmedName, tokenSha256, nowIso, nowIso],
      );
    });
    return SyncDeviceRecord(
      deviceId: trimmedId,
      deviceName: trimmedName,
      tokenSha256: tokenSha256,
      lastSeenAtUtc: nowUtc,
      createdAtUtc: nowUtc,
    );
  }

  Future<SyncDeviceRecord?> findDeviceByTokenSha256(String tokenSha256) async {
    if (!isLowerHexSha256(tokenSha256)) {
      return null;
    }
    final rows = vault.mainDatabase.select('SELECT * FROM sync_devices');
    SyncDeviceRecord? matched;
    for (final row in rows) {
      final candidate = row['token_sha256'] as String;
      if (_constantTimeEqualsAscii(candidate, tokenSha256)) {
        matched = _rowToDevice(row);
      }
    }
    return matched;
  }

  Future<List<SyncDeviceRecord>> listDevices() async {
    final rows = vault.mainDatabase.select(
      'SELECT * FROM sync_devices ORDER BY created_at DESC, device_id ASC',
    );
    return rows.map(_rowToDevice).toList(growable: false);
  }

  Future<bool> revokeDevice(String deviceId) async {
    final nowIso = _now().toUtc().toIso8601String();
    return vault.writeTransaction<bool>((db) {
      final existing = db.select(
        'SELECT device_id FROM sync_devices WHERE device_id = ? LIMIT 1',
        <Object?>[deviceId],
      );
      if (existing.isEmpty) {
        return false;
      }
      db.execute(
        'UPDATE sync_devices SET revoked_at = ? WHERE device_id = ?',
        <Object?>[nowIso, deviceId],
      );
      return true;
    });
  }

  Future<void> touchDeviceLastSeen(String deviceId) async {
    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      db.execute(
        'UPDATE sync_devices SET last_seen_at = ? WHERE device_id = ?',
        <Object?>[nowIso, deviceId],
      );
    });
  }

  // ---------------------------------------------------------------------------
  // Local file / folder / privacy / row-entity recording APIs.
  // ---------------------------------------------------------------------------

  /// Atomically writes [bytes] to [osRelPath] via [FileVault.writer], updates
  /// privacy state, and appends a `file.put` op to the causal OpLog + outbox.
  Future<({VaultFileRecord file, SyncOpEnvelope op})> writeAndRecordFile({
    required String osRelPath,
    required Uint8List bytes,
    String? createdAt,
    PrivacyLevel? privacyLevel,
    FilePrivacySource? privacySource,
    RevisionOrigin origin = RevisionOrigin.app,
    String? legacyEntryId,
    String? migrationBaseSha256,
  }) async {
    final existingBefore = vault.index.activeByOsRelPath(osRelPath);
    final baseSha = existingBefore?.contentSha256;
    final written = await vault.writer.writeBytes(
      osRelPath,
      bytes,
      origin: origin,
      createdAt: createdAt,
    );
    final fileId = written.fileId!;
    if (legacyEntryId != null && legacyEntryId.isNotEmpty) {
      vault.writeTransaction<void>((db) {
        db.execute(
          'UPDATE vault_files SET legacy_entry_id = COALESCE(legacy_entry_id, ?) '
          'WHERE file_id = ?',
          <Object?>[legacyEntryId, fileId],
        );
      });
    }
    final op = await recordFilePut(
      fileId,
      baseSha256: baseSha,
      opOrigin: origin.wireValue,
      explicitPrivacy: privacyLevel,
      explicitPrivacySource: privacySource,
      migrationBaseSha256: migrationBaseSha256,
      knownBytes: bytes,
    );
    return (file: vault.index.byId(fileId)!, op: op);
  }

  /// Convenience UTF-8 wrapper around [writeAndRecordFile].
  Future<({VaultFileRecord file, SyncOpEnvelope op})> writeAndRecordString({
    required String osRelPath,
    required String content,
    String? createdAt,
    PrivacyLevel? privacyLevel,
    FilePrivacySource? privacySource,
    RevisionOrigin origin = RevisionOrigin.app,
    String? legacyEntryId,
    String? migrationBaseSha256,
  }) => writeAndRecordFile(
    osRelPath: osRelPath,
    bytes: Uint8List.fromList(utf8.encode(content)),
    createdAt: createdAt,
    privacyLevel: privacyLevel,
    privacySource: privacySource,
    origin: origin,
    legacyEntryId: legacyEntryId,
    migrationBaseSha256: migrationBaseSha256,
  );

  /// Records a `file.put` op for an existing active [fileId] in `vault_files`.
  ///
  /// Ensures `content_sha256` is populated before enqueueing (SPK-FV-02 Stage 3
  /// lazy media hash backfill) and transmits ONLY logical NFC `rel_path`
  /// (`M-INV-1`).
  Future<SyncOpEnvelope> recordFilePut(
    String fileId, {
    String? baseSha256,
    String opOrigin = 'app',
    PrivacyLevel? explicitPrivacy,
    FilePrivacySource? explicitPrivacySource,
    String? migrationBaseSha256,
    Uint8List? knownBytes,
  }) async {
    var record = vault.index.byId(fileId);
    if (record == null || record.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Active file $fileId not found',
      );
    }

    final diskFile = vault.layout.fileOf(record.osRelPath);
    if (!await diskFile.exists()) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'File content missing on disk at ${record.osRelPath}',
      );
    }

    if (vault.rulesMatcher.isIgnored(record.osRelPath)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message:
            'File "${record.relPath}" matches a vault ignore rule and cannot be synced',
      );
    }

    final actualSize = knownBytes?.length ?? await diskFile.length();
    if (_exceedsMaxFileSize(actualSize, relPath: record.relPath)) {
      _upsertOversizedNotice(
        fileId: record.fileId,
        relPath: record.relPath,
        localRelPath: record.localRelPath,
        byteSize: actualSize,
        direction: 'upload',
      );
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message:
            'File "${record.relPath}" ($actualSize bytes) exceeds single-file sync limit ($effectiveMaxFileSizeBytes bytes)',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileSyncDiagnosticCodes.fileSizeLimitExceeded,
            message: 'File exceeds configured single-file sync size limit',
            path: record.relPath,
          ),
        ],
      );
    }
    _acknowledgeOversizedNoticesFor(
      fileId: record.fileId,
      relPath: record.relPath,
    );

    // Backfill lazy Stage 3 media hash before pushing (`SPK-FV-02` / `SPK-FV-05`).
    var sha = record.contentSha256;
    var byteSize = record.byteSize;
    if (sha == null || !isLowerHexSha256(sha)) {
      if (knownBytes != null) {
        sha = sha256OfBytes(knownBytes);
        byteSize = knownBytes.length;
      } else {
        sha = sha256OfFileSync(diskFile);
        byteSize = await diskFile.length();
      }
      final mtimeMs = diskFile
          .statSync()
          .modified
          .toUtc()
          .millisecondsSinceEpoch;
      vault.index.updateContent(
        fileId,
        byteSize: byteSize,
        mtimeMs: mtimeMs,
        contentSha256: sha,
      );
      record = vault.index.byId(fileId)!;
    }

    final prevMeta = _readFileSyncMeta(fileId);
    final effectiveBaseSha = baseSha256 ?? prevMeta?.lastKnownSha256;

    // Infer and latch privacy (`INV-03`, design §8).
    final existingPrivacy = getFilePrivacy(fileId);
    final inferred = await _inferPrivacyForLocalFile(
      record,
      diskFile: diskFile,
      knownBytes: knownBytes,
    );
    final mergedPrivacy = _mergePrivacyLatch(
      localLevel: existingPrivacy.level,
      localSource: existingPrivacy.source,
      incomingLevel: explicitPrivacy ?? inferred.level,
      incomingSource: explicitPrivacySource ?? inferred.source,
    );

    final now = _now();
    final nowUtc = now.toUtc();
    final opLocalTime = formatOffsetTimestamp(now);
    final hlcTs = _hlcClock.next(nowUtc: nowUtc);
    final clientOpId = generateUuidV7(timestamp: nowUtc);
    final mimeType = _inferMimeType(record.relPath);
    final effectiveMigrationBase =
        migrationBaseSha256 ??
        prevMeta?.migrationBaseSha256 ??
        (record.legacyEntryId != null && prevMeta == null ? sha : null);

    final payload = <String, Object?>{
      'file_id': record.fileId,
      // M-INV-1: ONLY canonical NFC logical `rel_path` enters the sync wire.
      'rel_path': record.relPath,
      'sha256': sha,
      'byte_size': byteSize,
      'base_sha256': effectiveBaseSha,
      'created_at': record.createdAt,
      'op_local_time': opLocalTime,
      'kind': record.kind.wireValue,
      'mime_type': mimeType,
      'privacy_level': mergedPrivacy.level.wireValue,
      if (mergedPrivacy.source != null)
        'privacy_source': mergedPrivacy.source!.wireValue,
      if (record.legacyEntryId != null && record.legacyEntryId!.isNotEmpty)
        'legacy_entry_id': record.legacyEntryId,
      'migration_base_sha256': ?effectiveMigrationBase,
    };

    final op = SyncOpEnvelope(
      deviceId: vault.deviceId,
      deviceName: vault.deviceName,
      clientOpId: clientOpId,
      hlcTs: hlcTs,
      baseRevision: 0,
      entityLayer: SyncEntityLayer.raw,
      entityType: FileSyncEntityTypes.vaultFile,
      entityId: record.fileId,
      opType: FileSyncOpTypes.filePut,
      opOrigin: opOrigin,
      privacyLevel: mergedPrivacy.level,
      payload: payload,
      createdAtUtc: nowUtc,
    );

    final seqId = vault.writeTransaction<int>((db) {
      _upsertFilePrivacyInTx(
        db,
        fileId: record!.fileId,
        level: mergedPrivacy.level,
        source: mergedPrivacy.source,
        nowIso: nowUtc.toIso8601String(),
      );
      if (record.relPath == FileVaultLayout.privateFolderMarker ||
          record.relPath.endsWith('/${FileVaultLayout.privateFolderMarker}')) {
        _registerPrivateMarkerFolderInTx(
          db,
          markerRelPath: record.relPath,
          markerOsRelPath: record.osRelPath,
          hlcTs: hlcTs,
          deviceId: vault.deviceId,
          clientOpId: clientOpId,
          nowIso: nowUtc.toIso8601String(),
        );
      }
      final isFirstPathClaim =
          prevMeta == null || prevMeta.lastPathHlcTs.isEmpty;
      final nextPrivacyTriple = mergedPrivacy.level == PrivacyLevel.private
          ? _maxTriple(
              _privacyTripleOf(prevMeta),
              _CausalTriple(hlcTs, vault.deviceId, clientOpId),
            )
          : _privacyTripleOf(prevMeta);
      _upsertFileSyncMetaInTx(
        db,
        fileId: record.fileId,
        lastKnownSha256: sha,
        lastKnownRelPath: record.relPath,
        lastKnownOsRelPath: record.osRelPath,
        lastContentHlcTs: hlcTs,
        lastContentDeviceId: vault.deviceId,
        lastContentDeviceName: vault.deviceName,
        lastContentClientOpId: clientOpId,
        lastContentLocalTime: opLocalTime,
        lastPathHlcTs: isFirstPathClaim ? hlcTs : prevMeta.lastPathHlcTs,
        lastPathDeviceId: isFirstPathClaim
            ? vault.deviceId
            : prevMeta.lastPathDeviceId,
        lastPathClientOpId: isFirstPathClaim
            ? clientOpId
            : prevMeta.lastPathClientOpId,
        lastDeleteHlcTs: prevMeta?.lastDeleteHlcTs ?? '',
        lastDeleteDeviceId: prevMeta?.lastDeleteDeviceId ?? '',
        lastDeleteClientOpId: prevMeta?.lastDeleteClientOpId ?? '',
        lastDeleteBaseSha256: prevMeta?.lastDeleteBaseSha256,
        lastKnownDeleted: false,
        lastPrivacyHlcTs: nextPrivacyTriple.hlcTs,
        lastPrivacyDeviceId: nextPrivacyTriple.deviceId,
        lastPrivacyClientOpId: nextPrivacyTriple.clientOpId,
        migrationBaseSha256: effectiveMigrationBase,
        downloadState: FileDownloadState.downloaded,
        remoteMimeType: mimeType,
        nowIso: nowUtc.toIso8601String(),
      );
      return _appendLocalOpInTx(db, op);
    });

    _broadcastSeq(seqId);
    return _withSeqId(op, seqId);
  }

  /// Moves/renames [fileId] to [newLogicalRelPath] on disk and in `vault_files`,
  /// emitting a `file.move` op.
  Future<({VaultFileRecord file, SyncOpEnvelope op})> moveAndRecordFile({
    required String fileId,
    required String newLogicalRelPath,
    String opOrigin = 'app',
    PrivacyLevel? privacyLevel,
    FilePrivacySource? privacySource,
  }) async {
    final record = vault.index.byId(fileId);
    if (record == null || record.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Active file $fileId not found',
      );
    }
    final cleanNewLogical = FileSyncPathMapper.validateLogicalRelPath(
      newLogicalRelPath,
    );
    final oldLogical = record.relPath;
    final mapped = _mapPathForLocalVault(
      cleanNewLogical,
      excludeFileId: fileId,
    );

    final prevMeta = _readFileSyncMeta(fileId);
    if ((prevMeta?.downloadState ?? FileDownloadState.downloaded) ==
            FileDownloadState.downloaded &&
        record.osRelPath != mapped.osRelPath) {
      await _moveDiskFileWithEcho(
        fromOsRelPath: record.osRelPath,
        toOsRelPath: mapped.osRelPath,
        expectedSha256: record.contentSha256,
        expectedByteSize: record.byteSize,
      );
    }

    final existingPrivacy = getFilePrivacy(fileId);
    final inPrivateFolder = _isPathInPrivateFolder(cleanNewLogical);
    final mergedPrivacy = _mergePrivacyLatch(
      localLevel: existingPrivacy.level,
      localSource: existingPrivacy.source,
      incomingLevel:
          privacyLevel ??
          (inPrivateFolder ? PrivacyLevel.private : PrivacyLevel.normal),
      incomingSource:
          privacySource ?? (inPrivateFolder ? FilePrivacySource.folder : null),
    );

    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final hlcTs = _hlcClock.next(nowUtc: nowUtc);
    final clientOpId = generateUuidV7(timestamp: nowUtc);

    final payload = <String, Object?>{
      'file_id': fileId,
      'old_rel_path': oldLogical,
      'new_rel_path': mapped.relPath,
      'privacy_level': mergedPrivacy.level.wireValue,
      if (mergedPrivacy.source != null)
        'privacy_source': mergedPrivacy.source!.wireValue,
    };
    final op = SyncOpEnvelope(
      deviceId: vault.deviceId,
      deviceName: vault.deviceName,
      clientOpId: clientOpId,
      hlcTs: hlcTs,
      baseRevision: 0,
      entityLayer: SyncEntityLayer.raw,
      entityType: FileSyncEntityTypes.vaultFile,
      entityId: fileId,
      opType: FileSyncOpTypes.fileMove,
      opOrigin: opOrigin,
      privacyLevel: mergedPrivacy.level,
      payload: payload,
      createdAtUtc: nowUtc,
    );

    final seqId = vault.writeTransaction<int>((db) {
      _updateVaultFilePathsInTx(
        db,
        fileId: fileId,
        mapped: mapped,
        pathConflictKind: null,
      );
      _upsertFilePrivacyInTx(
        db,
        fileId: fileId,
        level: mergedPrivacy.level,
        source: mergedPrivacy.source,
        nowIso: nowIso,
      );
      final nextPrivacyTriple = mergedPrivacy.level == PrivacyLevel.private
          ? _maxTriple(
              _privacyTripleOf(prevMeta),
              _CausalTriple(hlcTs, vault.deviceId, clientOpId),
            )
          : _privacyTripleOf(prevMeta);
      _upsertFileSyncMetaInTx(
        db,
        fileId: fileId,
        lastKnownSha256: record.contentSha256,
        lastKnownRelPath: mapped.relPath,
        lastKnownOsRelPath: mapped.osRelPath,
        lastContentHlcTs: prevMeta?.lastContentHlcTs ?? '',
        lastContentDeviceId: prevMeta?.lastContentDeviceId ?? '',
        lastContentDeviceName: prevMeta?.lastContentDeviceName ?? '',
        lastContentClientOpId: prevMeta?.lastContentClientOpId ?? '',
        lastContentLocalTime: prevMeta?.lastContentLocalTime,
        lastPathHlcTs: hlcTs,
        lastPathDeviceId: vault.deviceId,
        lastPathClientOpId: clientOpId,
        lastDeleteHlcTs: prevMeta?.lastDeleteHlcTs ?? '',
        lastDeleteDeviceId: prevMeta?.lastDeleteDeviceId ?? '',
        lastDeleteClientOpId: prevMeta?.lastDeleteClientOpId ?? '',
        lastDeleteBaseSha256: prevMeta?.lastDeleteBaseSha256,
        lastKnownDeleted: prevMeta?.lastKnownDeleted ?? false,
        lastPrivacyHlcTs: nextPrivacyTriple.hlcTs,
        lastPrivacyDeviceId: nextPrivacyTriple.deviceId,
        lastPrivacyClientOpId: nextPrivacyTriple.clientOpId,
        migrationBaseSha256: prevMeta?.migrationBaseSha256,
        downloadState: prevMeta?.downloadState ?? FileDownloadState.downloaded,
        remoteMimeType:
            prevMeta?.remoteMimeType ?? _inferMimeType(mapped.relPath),
        nowIso: nowIso,
      );
      return _appendLocalOpInTx(db, op);
    });

    _broadcastSeq(seqId);
    return (file: vault.index.byId(fileId)!, op: _withSeqId(op, seqId));
  }

  /// Moves [fileId] to local `.blink/trash/` (if materialized on disk) and
  /// emits a `file.delete` tombstone op.
  ///
  /// Refuses with [BlinkException] (`INV-11` / design §6 & §9) when the vault
  /// root is unavailable OR when unconfirmed bulk external deletes exist in
  /// `pending_external_deletes`.
  Future<SyncOpEnvelope> deleteAndRecordFile(
    String fileId, {
    String opOrigin = 'app',
  }) async {
    _assertDeletesAllowed();

    final record = vault.index.byId(fileId);
    if (record == null || record.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Active file $fileId not found',
      );
    }

    final prevMeta = _readFileSyncMeta(fileId);
    final diskFile = vault.layout.fileOf(record.osRelPath);
    if ((prevMeta?.downloadState ?? FileDownloadState.downloaded) ==
            FileDownloadState.downloaded &&
        await diskFile.exists()) {
      await vault.trash.moveToTrash(record.osRelPath, origin: TrashOrigin.app);
    } else {
      vault.index.markDeleted(fileId, at: _now());
    }

    return _emitFileDeleteOp(record, prevMeta: prevMeta, opOrigin: opOrigin);
  }

  /// Creates a folder (optionally private via `.blink-private`) and emits
  /// `folder.create`.
  Future<SyncOpEnvelope> createAndRecordFolder(
    String logicalRelPath, {
    bool isPrivate = false,
    String opOrigin = 'app',
  }) async {
    final cleanRel = FileSyncPathMapper.validateLogicalRelPath(logicalRelPath);
    final mapped = _mapPathForLocalVault(cleanRel, isDirectory: true);
    final dir = vault.layout.directoryOf(mapped.osRelPath);
    await dir.create(recursive: true);

    if (isPrivate) {
      final markerOsRel =
          '${mapped.osRelPath}/${FileVaultLayout.privateFolderMarker}';
      final markerBytes = Uint8List(0);
      final markerSha = sha256OfBytes(markerBytes);
      final ticket = vault.echo.beginSelfWrite(
        markerOsRel,
        markerSha,
        expectedByteSize: 0,
      );
      try {
        await writeBytesAtomically(
          vault.layout.fileOf(markerOsRel),
          markerBytes,
        );
        vault.echo.commitSelfWrite(ticket);
      } catch (_) {
        vault.echo.abortSelfWrite(ticket);
        rethrow;
      }
    }

    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final hlcTs = _hlcClock.next(nowUtc: nowUtc);
    final clientOpId = generateUuidV7(timestamp: nowUtc);
    final effectivePrivate = isPrivate || _isPathInPrivateFolder(cleanRel);

    final op = SyncOpEnvelope(
      deviceId: vault.deviceId,
      deviceName: vault.deviceName,
      clientOpId: clientOpId,
      hlcTs: hlcTs,
      baseRevision: 0,
      entityLayer: SyncEntityLayer.raw,
      entityType: FileSyncEntityTypes.vaultFolder,
      entityId: mapped.relPath,
      opType: FileSyncOpTypes.folderCreate,
      opOrigin: opOrigin,
      privacyLevel: effectivePrivate
          ? PrivacyLevel.private
          : PrivacyLevel.normal,
      payload: <String, Object?>{
        'rel_path': mapped.relPath,
        'is_private': effectivePrivate,
      },
      createdAtUtc: nowUtc,
    );

    final seqId = vault.writeTransaction<int>((db) {
      _upsertSyncFolderInTx(
        db,
        mapped: mapped,
        isPrivate: effectivePrivate,
        hlcTs: hlcTs,
        deviceId: vault.deviceId,
        clientOpId: clientOpId,
        deletedAtIso: null,
        nowIso: nowIso,
      );
      if (effectivePrivate) {
        _markSubtreePrivateInTx(db, mapped.relPath, nowIso: nowIso);
      }
      return _appendLocalOpInTx(db, op);
    });

    _broadcastSeq(seqId);
    return _withSeqId(op, seqId);
  }

  /// Moves/renames a folder and its indexed subtree, emitting `folder.move`.
  Future<SyncOpEnvelope> moveAndRecordFolder({
    required String oldLogicalRelPath,
    required String newLogicalRelPath,
    String opOrigin = 'app',
  }) async {
    final oldClean = FileSyncPathMapper.validateLogicalRelPath(
      oldLogicalRelPath,
    );
    final newClean = FileSyncPathMapper.validateLogicalRelPath(
      newLogicalRelPath,
    );
    final oldFolderRow = _readSyncFolder(oldClean);
    final oldMapped = oldFolderRow != null
        ? MappedLocalPath(
            relPath: oldFolderRow.relPath,
            canonicalKey: oldFolderRow.canonicalKey,
            localRelPath: oldFolderRow.localRelPath,
            localCanonicalKey: rules.canonicalKey(oldFolderRow.localRelPath),
            osRelPath: oldFolderRow.osRelPath,
            remapReason: oldFolderRow.remapReason,
          )
        : _mapPathForLocalVault(oldClean, isDirectory: true);
    final newMapped = _mapPathForLocalVault(newClean, isDirectory: true);

    final wasPrivate =
        (oldFolderRow?.isPrivate ?? false) ||
        _isPathInPrivateFolder(oldClean) ||
        _isPathInPrivateFolder(newClean);

    final migratedSubfolders = await _relocateFolderSubtreeOnDiskAndDb(
      oldLogicalDir: oldClean,
      oldOsDir: oldMapped.osRelPath,
      newMappedDir: newMapped,
      isPrivate: wasPrivate,
    );

    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final hlcTs = _hlcClock.next(nowUtc: nowUtc);
    final clientOpId = generateUuidV7(timestamp: nowUtc);

    final op = SyncOpEnvelope(
      deviceId: vault.deviceId,
      deviceName: vault.deviceName,
      clientOpId: clientOpId,
      hlcTs: hlcTs,
      baseRevision: 0,
      entityLayer: SyncEntityLayer.raw,
      entityType: FileSyncEntityTypes.vaultFolder,
      entityId: oldClean,
      opType: FileSyncOpTypes.folderMove,
      opOrigin: opOrigin,
      privacyLevel: wasPrivate ? PrivacyLevel.private : PrivacyLevel.normal,
      payload: <String, Object?>{
        'old_rel_path': oldClean,
        'new_rel_path': newMapped.relPath,
        'is_private': wasPrivate,
      },
      createdAtUtc: nowUtc,
    );

    final seqId = vault.writeTransaction<int>((db) {
      if (oldClean != newMapped.relPath) {
        final oldPrefix = '$oldClean/';
        db.execute(
          'UPDATE sync_folders SET deleted_at = ?, updated_at = ? '
          'WHERE rel_path = ? OR substr(rel_path, 1, length(?)) = ?',
          <Object?>[nowIso, nowIso, oldClean, oldPrefix, oldPrefix],
        );
      }
      _upsertSyncFolderInTx(
        db,
        mapped: newMapped,
        isPrivate: wasPrivate,
        hlcTs: hlcTs,
        deviceId: vault.deviceId,
        clientOpId: clientOpId,
        deletedAtIso: null,
        nowIso: nowIso,
      );
      if (wasPrivate) {
        _markSubtreePrivateInTx(db, newMapped.relPath, nowIso: nowIso);
      }
      for (final sub in migratedSubfolders) {
        _upsertSyncFolderInTx(
          db,
          mapped: sub.mapped,
          isPrivate: sub.isPrivate,
          hlcTs: hlcTs,
          deviceId: vault.deviceId,
          clientOpId: clientOpId,
          deletedAtIso: null,
          nowIso: nowIso,
        );
        if (sub.isPrivate) {
          _markSubtreePrivateInTx(db, sub.mapped.relPath, nowIso: nowIso);
        }
      }
      return _appendLocalOpInTx(db, op);
    });

    _broadcastSeq(seqId);
    return _withSeqId(op, seqId);
  }

  /// Deletes a synced empty folder (after verifying no pending bulk deletes)
  /// and emits `folder.delete`.
  Future<SyncOpEnvelope> deleteAndRecordFolder(
    String logicalRelPath, {
    String opOrigin = 'app',
  }) async {
    _assertDeletesAllowed();
    final cleanRel = FileSyncPathMapper.validateLogicalRelPath(logicalRelPath);
    final folderRow = _readSyncFolder(cleanRel);
    final osDir =
        folderRow?.osRelPath ??
        _mapPathForLocalVault(cleanRel, isDirectory: true).osRelPath;
    final dir = vault.layout.directoryOf(osDir);
    if (await dir.exists()) {
      final children = dir.listSync(followLinks: false);
      if (children.isNotEmpty) {
        throw BlinkException(
          code: BlinkErrorCode.conflictPreserved,
          message:
              'Folder "$cleanRel" is not empty; delete files first or move them out',
        );
      }
      vault.echo.expectAbsent(osDir);
      await dir.delete();
    }

    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final hlcTs = _hlcClock.next(nowUtc: nowUtc);
    final clientOpId = generateUuidV7(timestamp: nowUtc);
    final wasPrivate =
        (folderRow?.isPrivate ?? false) || _isPathInPrivateFolder(cleanRel);

    final op = SyncOpEnvelope(
      deviceId: vault.deviceId,
      deviceName: vault.deviceName,
      clientOpId: clientOpId,
      hlcTs: hlcTs,
      baseRevision: 0,
      entityLayer: SyncEntityLayer.raw,
      entityType: FileSyncEntityTypes.vaultFolder,
      entityId: cleanRel,
      opType: FileSyncOpTypes.folderDelete,
      opOrigin: opOrigin,
      privacyLevel: wasPrivate ? PrivacyLevel.private : PrivacyLevel.normal,
      payload: <String, Object?>{
        'rel_path': cleanRel,
        'deleted_at': nowIso,
        'is_private': wasPrivate,
      },
      createdAtUtc: nowUtc,
    );

    final seqId = vault.writeTransaction<int>((db) {
      db.execute(
        'UPDATE sync_folders SET deleted_at = ?, last_hlc_ts = ?, '
        'last_device_id = ?, last_client_op_id = ?, updated_at = ? '
        'WHERE rel_path = ?',
        <Object?>[nowIso, hlcTs, vault.deviceId, clientOpId, nowIso, cleanRel],
      );
      return _appendLocalOpInTx(db, op);
    });

    _broadcastSeq(seqId);
    return _withSeqId(op, seqId);
  }

  /// Explicitly downgrades a private file back to `normal` (`DEC-034`, design §8 & §9).
  ///
  /// Requires [allowPrivacyDowngrade] to be explicitly `true`; refuses if the
  /// file still carries a `#private` tag or sits inside a `.blink-private` folder.
  Future<SyncOpEnvelope> downgradeFilePrivacy(
    String fileId, {
    bool allowPrivacyDowngrade = false,
    String opOrigin = 'app',
  }) async {
    if (!allowPrivacyDowngrade) {
      throw BlinkException(
        code: BlinkErrorCode.privacyBlocked,
        message: 'Privacy downgrade requires explicit user confirmation (allowPrivacyDowngrade: true)',
      );
    }
    final record = vault.index.byId(fileId);
    if (record == null || record.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Active file $fileId not found',
      );
    }
    if (_isPathInPrivateFolder(record.relPath)) {
      throw BlinkException(
        code: BlinkErrorCode.privacyBlocked,
        message: 'File sits inside a .blink-private folder; move it out before downgrading privacy',
      );
    }
    final diskFile = vault.layout.fileOf(record.osRelPath);
    if (record.kind == VaultFileKind.markdown && await diskFile.exists()) {
      final body = utf8.decode(
        await diskFile.readAsBytes(),
        allowMalformed: true,
      );
      if (_bfm.parse(body).hasPrivateToken) {
        throw BlinkException(
          code: BlinkErrorCode.privacyBlocked,
          message: 'File body still contains #private; remove #private before downgrading privacy',
        );
      }
    }

    final prevMeta = _readFileSyncMeta(fileId);
    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final hlcTs = _hlcClock.next(nowUtc: nowUtc);
    final clientOpId = generateUuidV7(timestamp: nowUtc);

    // Snapshot every private op observed for this file so concurrent unobserved
    // private edits/moves on offline peers deterministically beat this downgrade
    // regardless of clock skew (`INV-03`, `INV-05`, OR-Set privacy).
    final observedPrivateOpIds = _readObservedPrivateOpIds(
      vault.mainDatabase,
      fileId,
    );

    final op = SyncOpEnvelope(
      deviceId: vault.deviceId,
      deviceName: vault.deviceName,
      clientOpId: clientOpId,
      hlcTs: hlcTs,
      baseRevision: 0,
      entityLayer: SyncEntityLayer.raw,
      entityType: FileSyncEntityTypes.filePrivacy,
      entityId: fileId,
      opType: FileSyncOpTypes.privacyDowngrade,
      opOrigin: opOrigin,
      // Keep downgrade ops on the private lane so cloud relays with
      // `blockPrivateRelay == true` receive zero private-file metadata.
      privacyLevel: PrivacyLevel.private,
      payload: <String, Object?>{
        'file_id': fileId,
        'from_privacy_level': PrivacyLevel.private.wireValue,
        'to_privacy_level': PrivacyLevel.normal.wireValue,
        'explicit_user_action': true,
        'cleared_private_op_ids': observedPrivateOpIds,
        'updated_at': nowIso,
      },
      createdAtUtc: nowUtc,
    );

    final seqId = vault.writeTransaction<int>((db) {
      _recordClearedPrivateOpIdsInTx(db, fileId, observedPrivateOpIds);
      _upsertFilePrivacyInTx(
        db,
        fileId: fileId,
        level: PrivacyLevel.normal,
        source: null,
        nowIso: nowIso,
      );
      final nextPrivacyTriple = _maxTriple(
        _privacyTripleOf(prevMeta),
        _CausalTriple(hlcTs, vault.deviceId, clientOpId),
      );
      _upsertFileSyncMetaInTx(
        db,
        fileId: fileId,
        lastKnownSha256: prevMeta?.lastKnownSha256 ?? record.contentSha256,
        lastKnownRelPath: prevMeta?.lastKnownRelPath ?? record.relPath,
        lastKnownOsRelPath: prevMeta?.lastKnownOsRelPath ?? record.osRelPath,
        lastContentHlcTs: prevMeta?.lastContentHlcTs ?? '',
        lastContentDeviceId: prevMeta?.lastContentDeviceId ?? '',
        lastContentDeviceName: prevMeta?.lastContentDeviceName ?? '',
        lastContentClientOpId: prevMeta?.lastContentClientOpId ?? '',
        lastContentLocalTime: prevMeta?.lastContentLocalTime,
        lastPathHlcTs: prevMeta?.lastPathHlcTs ?? '',
        lastPathDeviceId: prevMeta?.lastPathDeviceId ?? '',
        lastPathClientOpId: prevMeta?.lastPathClientOpId ?? '',
        lastDeleteHlcTs: prevMeta?.lastDeleteHlcTs ?? '',
        lastDeleteDeviceId: prevMeta?.lastDeleteDeviceId ?? '',
        lastDeleteClientOpId: prevMeta?.lastDeleteClientOpId ?? '',
        lastDeleteBaseSha256: prevMeta?.lastDeleteBaseSha256,
        lastKnownDeleted: prevMeta?.lastKnownDeleted ?? false,
        lastPrivacyHlcTs: nextPrivacyTriple.hlcTs,
        lastPrivacyDeviceId: nextPrivacyTriple.deviceId,
        lastPrivacyClientOpId: nextPrivacyTriple.clientOpId,
        migrationBaseSha256: prevMeta?.migrationBaseSha256,
        downloadState: prevMeta?.downloadState ?? FileDownloadState.downloaded,
        remoteMimeType: prevMeta?.remoteMimeType,
        nowIso: nowIso,
      );
      return _appendLocalOpInTx(db, op);
    });

    _broadcastSeq(seqId);
    return _withSeqId(op, seqId);
  }

  /// Records a row-level entity op (`raw_annotation`, `raw_marginalia_turn`,
  /// `task_plan`, `file_privacy`, `ai_*`) linked to a file via [fileId].
  Future<SyncOpEnvelope> recordRowEntityChange({
    required SyncEntityLayer entityLayer,
    required String entityType,
    required String entityId,
    String? fileId,
    String opType = FileSyncOpTypes.rowUpsert,
    PrivacyLevel privacyLevel = PrivacyLevel.normal,
    required Map<String, Object?> payload,
    String opOrigin = 'app',
  }) async {
    if (entityType.trim().isEmpty || entityId.trim().isEmpty) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'entityType and entityId must not be empty',
      );
    }

    var effectivePrivacy = privacyLevel;
    if (fileId != null && fileId.isNotEmpty) {
      if (getFilePrivacy(fileId).level == PrivacyLevel.private) {
        effectivePrivacy = PrivacyLevel.private;
      }
    }
    if (payload['privacy_level'] == PrivacyLevel.private.wireValue ||
        payload['privacy_scope'] == 'local_with_private') {
      effectivePrivacy = PrivacyLevel.private;
    }

    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final hlcTs = _hlcClock.next(nowUtc: nowUtc);
    final clientOpId = generateUuidV7(timestamp: nowUtc);
    final enrichedPayload = <String, Object?>{
      ...payload,
      if (fileId != null && fileId.isNotEmpty) 'file_id': fileId,
      'privacy_level': effectivePrivacy.wireValue,
      if (entityLayer == SyncEntityLayer.ai &&
          !payload.containsKey('computed_at'))
        'computed_at': nowIso,
      'updated_at': (payload['updated_at'] as String?) ?? nowIso,
    };

    final op = SyncOpEnvelope(
      deviceId: vault.deviceId,
      deviceName: vault.deviceName,
      clientOpId: clientOpId,
      hlcTs: hlcTs,
      baseRevision: 0,
      entityLayer: entityLayer,
      entityType: entityType,
      entityId: entityId,
      opType: opType,
      opOrigin: opOrigin,
      privacyLevel: effectivePrivacy,
      payload: enrichedPayload,
      createdAtUtc: nowUtc,
    );

    final seqId = vault.writeTransaction<int>((db) {
      final deletedAtIso =
          opType == FileSyncOpTypes.rowDelete || opType == 'soft_delete'
          ? ((enrichedPayload['deleted_at'] as String?) ?? nowIso)
          : null;
      _upsertRowEntityInTx(
        db,
        entityType: entityType,
        entityId: entityId,
        fileId: fileId,
        entityLayer: entityLayer,
        privacyLevel: effectivePrivacy,
        hlcTs: hlcTs,
        deviceId: vault.deviceId,
        clientOpId: clientOpId,
        payload: enrichedPayload,
        deletedAtIso: deletedAtIso,
        nowIso: nowIso,
      );
      return _appendLocalOpInTx(db, op);
    });

    _broadcastSeq(seqId);
    return _withSeqId(op, seqId);
  }

  /// Reconciles indexed `vault_files` changes (such as external edits or
  /// scanner-reconciled changes) into causal `file.put` / `file.move` /
  /// `file.delete` ops (`origin = external`).
  ///
  /// - Respects `M-INV-2`: editing a locally remapped file in place emits ONLY
  ///   `file.put(rel_path: record.relPath)` and ZERO `file.move`.
  /// - Respects mobile placeholders: evicted/placeholder files NEVER emit `file.delete`.
  /// - Respects bulk-delete protection & `INV-11`: when the vault is unavailable
  ///   or `pending_external_deletes` is non-empty, ZERO `file.delete` ops are emitted.
  Future<List<SyncOpEnvelope>> captureLocalChanges({
    String opOrigin = 'external',
  }) async {
    final emitted = <SyncOpEnvelope>[];
    final vaultAlive = vault.scanner.isVaultAlive();
    final allowDeletes = vaultAlive && !hasPendingBulkExternalDeletes();

    final rows = vault.mainDatabase.select(
      'SELECT file_id FROM vault_files '
      'ORDER BY CASE WHEN os_rel_path = ? THEN 0 ELSE 1 END, '
      'first_seen_at ASC, file_id ASC',
      <Object?>[FileVaultLayout.rulesFileName],
    );
    for (final row in rows) {
      final fileId = row['file_id'] as String;
      final record = vault.index.byId(fileId);
      if (record == null) {
        continue;
      }
      // Layer 1 complete ignore: never emit `file.put`, `file.move`, or
      // `file.delete` for ignored paths (`INV-01`).
      if (vault.rulesMatcher.isIgnored(record.osRelPath)) {
        continue;
      }
      final meta = _readFileSyncMeta(fileId);

      // Deleted rows -> emit `file.delete` ONLY when vault is alive, no
      // unconfirmed bulk external deletes exist, and file is not a placeholder.
      if (record.isDeleted) {
        if (!allowDeletes) {
          continue;
        }
        if (meta == null ||
            meta.downloadState == FileDownloadState.placeholder ||
            meta.lastKnownDeleted) {
          continue;
        }
        final op = await _emitFileDeleteOp(
          record,
          prevMeta: meta,
          opOrigin: opOrigin,
        );
        emitted.add(op);
        continue;
      }

      // Skip mobile placeholder files (no disk file by design).
      if (meta != null && meta.downloadState == FileDownloadState.placeholder) {
        continue;
      }

      final diskFile = vault.layout.fileOf(record.osRelPath);
      if (!await diskFile.exists()) {
        // File vanished externally without yet being confirmed deleted; do not emit.
        continue;
      }

      // Single-file size protection (`INV-11`): check size BEFORE hashing so
      // oversized local files stay intact on disk, never block sync, and are
      // honestly surfaced via `sync_notices`.
      final diskStat = diskFile.statSync();
      if (_exceedsMaxFileSize(diskStat.size, relPath: record.relPath)) {
        _upsertOversizedNotice(
          fileId: record.fileId,
          relPath: record.relPath,
          localRelPath: record.localRelPath,
          byteSize: diskStat.size,
          direction: 'upload',
        );
        continue;
      }
      _acknowledgeOversizedNoticesFor(
        fileId: record.fileId,
        relPath: record.relPath,
      );

      // Brand-new file not yet recorded in sync metadata.
      if (meta == null) {
        final op = await recordFilePut(fileId, opOrigin: opOrigin);
        emitted.add(op);
        continue;
      }

      // Path change check (M-INV-2: compare both logical `rel_path` and `os_rel_path`
      // so in-place edits of a remapped file never emit `file.move`).
      final pathChanged =
          meta.lastKnownRelPath != null &&
          meta.lastKnownRelPath != record.relPath &&
          meta.lastKnownOsRelPath != record.osRelPath;
      if (pathChanged) {
        final moveOp = await _emitObservedFileMove(
          record,
          oldLogicalRelPath: meta.lastKnownRelPath!,
          prevMeta: meta,
          opOrigin: opOrigin,
        );
        emitted.add(moveOp);
      }

      // Content change check (or local restore from `.blink/trash/` of a
      // previously deleted file whose content SHA matches `lastKnownSha256`).
      final currentSha = record.contentSha256 ?? sha256OfFileSync(diskFile);
      if (meta.lastKnownDeleted || currentSha != meta.lastKnownSha256) {
        final putOp = await recordFilePut(
          fileId,
          baseSha256: meta.lastKnownSha256,
          opOrigin: opOrigin,
        );
        emitted.add(putOp);
      }
    }

    return emitted;
  }

  // ---------------------------------------------------------------------------
  // Mobile on-demand download & local copy eviction (`FR-SYNC-003`).
  // ---------------------------------------------------------------------------

  /// Downloads verified content for a placeholder (or missing) [fileId] on
  /// demand using [transport] (or the attached default transport), writing it
  /// atomically to disk without emitting a new `file.put` op.
  Future<VaultFileRecord> downloadFileContent(
    String fileId, {
    SyncTransport? transport,
    int? chunkSize,
  }) async {
    final activeTransport = transport ?? defaultTransport;
    if (activeTransport == null) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message:
            'No SyncTransport provided or attached for downloadFileContent',
      );
    }
    final record = vault.index.byId(fileId);
    if (record == null || record.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Active file $fileId not found',
      );
    }
    final expectedSha = record.contentSha256;
    if (expectedSha == null || !isLowerHexSha256(expectedSha)) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'File $fileId has no content_sha256 to download',
      );
    }

    final diskFile = vault.layout.fileOf(record.osRelPath);
    final meta = _readFileSyncMeta(fileId);
    if (meta?.downloadState == FileDownloadState.downloaded &&
        await diskFile.exists() &&
        sha256OfFileSync(diskFile) == expectedSha) {
      return record;
    }

    _setDownloadState(fileId, FileDownloadState.downloading);
    try {
      Uint8List bytes;
      final cached = await resolveContentBytes(expectedSha);
      if (cached != null) {
        bytes = cached;
      } else {
        final downloaded = await _downloadVerifiedBlob(
          activeTransport,
          sha256: expectedSha,
          chunkSize: chunkSize ?? config.blobDownloadChunkSize,
        );
        bytes = downloaded.bytes;
      }

      await _writeMaterializedSyncBytes(
        osRelPath: record.osRelPath,
        bytes: bytes,
        expectedSha256: expectedSha,
      );
      final mtimeMs = diskFile
          .statSync()
          .modified
          .toUtc()
          .millisecondsSinceEpoch;
      vault.index.updateContent(
        fileId,
        byteSize: bytes.length,
        mtimeMs: mtimeMs,
        contentSha256: expectedSha,
      );
      if (record.kind.isTextual) {
        await vault.history.recordTextVersion(
          fileId: fileId,
          bytes: bytes,
          origin: RevisionOrigin.sync,
          sha256: expectedSha,
        );
      } else {
        vault.history.recordBinaryVersion(
          fileId: fileId,
          sha256: expectedSha,
          byteSize: bytes.length,
          origin: RevisionOrigin.sync,
        );
      }
      _setDownloadState(fileId, FileDownloadState.downloaded);
      return vault.index.byId(fileId)!;
    } catch (_) {
      _setDownloadState(fileId, FileDownloadState.placeholder);
      rethrow;
    }
  }

  /// Releases the local disk copy of a synced non-textual file [fileId] back to
  /// `placeholder` state (`FR-SYNC-003`).
  ///
  /// - NEVER emits `file.delete`, NEVER touches `.blink/trash/`, and NEVER sets
  ///   `vault_files.deleted_at`.
  /// - Refuses if the file is textual (mobile always keeps text locally) or has
  ///   unsent local `file.put` ops in `outbox_ops` (prevents data loss).
  Future<bool> evictLocalCopy(String fileId) async {
    final record = vault.index.byId(fileId);
    if (record == null || record.isDeleted) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Active file $fileId not found',
      );
    }
    if (record.kind.isTextual) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Text files are always kept locally and cannot be evicted',
      );
    }
    final hasUnsentPut = vault.mainDatabase.select(
      "SELECT 1 FROM outbox_ops WHERE entity_type = ? AND entity_id = ? "
      "AND op_type = ? AND status = 'pending' LIMIT 1",
      <Object?>[FileSyncEntityTypes.vaultFile, fileId, FileSyncOpTypes.filePut],
    ).isNotEmpty;
    if (hasUnsentPut) {
      throw BlinkException(
        code: BlinkErrorCode.conflictPreserved,
        message:
            'Cannot evict local copy while file changes are still unsynced',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileSyncDiagnosticCodes.unsyncedLocalCopyEvictBlocked,
            message: 'Pending outbox file.put exists for $fileId',
            path: record.relPath,
          ),
        ],
      );
    }

    final meta = _readFileSyncMeta(fileId);
    final diskFile = vault.layout.fileOf(record.osRelPath);
    final diskExists = await diskFile.exists();
    if (meta?.downloadState == FileDownloadState.placeholder && !diskExists) {
      return false;
    }

    if (diskExists) {
      vault.echo.expectAbsent(record.osRelPath);
      await diskFile.delete();
    }
    _setDownloadState(fileId, FileDownloadState.placeholder);
    return true;
  }

  // ---------------------------------------------------------------------------
  // Content staging & resolution (shared with FileDirectShelfServer).
  // ---------------------------------------------------------------------------

  Directory get _stagingRootDir =>
      Directory(p.join(vault.layout.cacheDir.path, 'sync_staging'));

  File _stagingFileFor(String sha256) =>
      File(p.join(_stagingRootDir.path, sha256.substring(0, 2), sha256));

  /// Verifies [bytes] against [sha256] and atomically stages them under
  /// `.blink/cache/sync_staging/<sha[0:2]>/<sha>`.
  Future<void> stageIncomingContent(String sha256, Uint8List bytes) async {
    if (!isLowerHexSha256(sha256)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Invalid content SHA-256 digest',
      );
    }
    final actual = sha256OfBytes(bytes);
    if (actual != sha256) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Content SHA-256 integrity mismatch (rejected)',
      );
    }
    final target = _stagingFileFor(sha256);
    if (await target.exists() && await target.length() == bytes.length) {
      if (sha256OfFileSync(target) == sha256) {
        return;
      }
    }
    await writeBytesAtomically(target, bytes);
  }

  /// Resolves a readable on-disk [File] + inferred MIME type for [sha256] from
  /// active vault files, `.blink/history/`, `.blink/cache/sync_staging/`, or
  /// `.blink/trash/` (for streaming `Range` downloads without buffering).
  Future<({File file, String mimeType})?> resolveContentFile(
    String sha256,
  ) async {
    if (!isLowerHexSha256(sha256)) {
      return null;
    }

    // 1. Active indexed file on disk (trust unchanged size+mtime fast-path to
    //    avoid O(N^2) full-file hashing across HTTP Range chunks).
    final activeRows = vault.mainDatabase.select(
      'SELECT os_rel_path, rel_path, byte_size, mtime FROM vault_files '
      'WHERE content_sha256 = ? AND deleted_at IS NULL',
      <Object?>[sha256],
    );
    for (final row in activeRows) {
      final osRel = row['os_rel_path'] as String;
      final relPath = row['rel_path'] as String;
      final expectedSize = row['byte_size'] as int;
      final expectedMtimeMs = row['mtime'] as int;
      final file = vault.layout.fileOf(osRel);
      if (await file.exists()) {
        final stat = file.statSync();
        final statMatches =
            stat.size == expectedSize &&
            stat.modified.toUtc().millisecondsSinceEpoch == expectedMtimeMs;
        if (statMatches || sha256OfFileSync(file) == sha256) {
          return (file: file, mimeType: _inferMimeType(relPath));
        }
      }
    }

    // 2. Content-addressed text history `.blink/history/<sha[0:2]>/<sha>`.
    final historyFile = vault.layout.historyFileFor(sha256);
    if (await historyFile.exists() && sha256OfFileSync(historyFile) == sha256) {
      return (file: historyFile, mimeType: 'text/markdown');
    }

    // 3. Staged incoming content `.blink/cache/sync_staging/<sha[0:2]>/<sha>`.
    final stagedFile = _stagingFileFor(sha256);
    if (await stagedFile.exists() && sha256OfFileSync(stagedFile) == sha256) {
      return (file: stagedFile, mimeType: 'application/octet-stream');
    }

    // 4. Trashed copy `.blink/trash/<trash_rel_path>`.
    final trashRows = vault.mainDatabase.select(
      'SELECT trash_rel_path, original_rel_path FROM trash_items '
      'WHERE content_sha256 = ? AND is_directory = 0 '
      'AND restored_at IS NULL AND purged_at IS NULL',
      <Object?>[sha256],
    );
    for (final row in trashRows) {
      final trashRel = row['trash_rel_path'] as String;
      final origRel = row['original_rel_path'] as String;
      final entity = vault.layout.trashEntityFor(trashRel, isDirectory: false);
      if (entity is File &&
          await entity.exists() &&
          sha256OfFileSync(entity) == sha256) {
        return (file: entity, mimeType: _inferMimeType(origRel));
      }
    }

    return null;
  }

  /// Reads verified bytes for [sha256] from any local source, or `null`.
  Future<Uint8List?> resolveContentBytes(String sha256) async {
    final resolved = await resolveContentFile(sha256);
    if (resolved == null) {
      return null;
    }
    return resolved.file.readAsBytes();
  }

  // ---------------------------------------------------------------------------
  // OpLog pull & remote ingestion (`INV-01`, `INV-03`, `INV-05`, `SPK-FV-04`).
  // ---------------------------------------------------------------------------

  Future<PullOpsResult> readOplogSince({
    required int sinceSeq,
    int limit = 200,
  }) async {
    if (sinceSeq < 0 || limit <= 0) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'sinceSeq must be >= 0 and limit must be > 0',
      );
    }
    final clampedLimit = limit.clamp(1, 1000);
    final rows = vault.mainDatabase.select(
      'SELECT o.*, d.device_name AS known_device_name '
      'FROM sync_oplog o '
      'LEFT JOIN sync_devices d ON d.device_id = o.device_id '
      'WHERE o.seq_id > ? '
      'ORDER BY o.seq_id ASC '
      'LIMIT ?',
      <Object?>[sinceSeq, clampedLimit + 1],
    );
    final hasMore = rows.length > clampedLimit;
    final slice = hasMore ? rows.take(clampedLimit) : rows;
    final ops = <SyncOpEnvelope>[];
    var nextCursor = sinceSeq;
    for (final row in slice) {
      final op = _oplogRowToEnvelope(row);
      if (op.seqId != null && op.seqId! > nextCursor) {
        nextCursor = op.seqId!;
      }
      // Never serve ops for currently ignored paths, or oversized `file.put`
      // ops whose content blob this peer does not hold locally (`INV-11`).
      // `nextCursor` still advances so peer pull pagination always converges.
      if (_isOpIgnoredForSync(op)) {
        continue;
      }
      if (_oversizedRemotePutInfo(op) != null) {
        final sha = op.payload['sha256'] as String?;
        if (sha == null ||
            !isLowerHexSha256(sha) ||
            (await resolveContentFile(sha)) == null) {
          continue;
        }
      }
      ops.add(op);
    }
    return PullOpsResult(ops: ops, nextCursorSeq: nextCursor, hasMore: hasMore);
  }

  /// Idempotently ingests remote causal OpLog envelopes in deterministic
  /// `(hlc_ts, device_id, client_op_id)` order (`INV-05`).
  ///
  /// Remote ops never echo back into `outbox_ops`.
  Future<FileIngestOpsResult> ingestRemoteOps(
    List<SyncOpEnvelope> rawOps,
  ) async {
    if (rawOps.isEmpty) {
      return FileIngestOpsResult(
        acceptedCount: 0,
        duplicateCount: 0,
        conflictsCreated: 0,
        placeholdersCreated: 0,
        noticesCreated: 0,
        latestSeqId: getLatestSeqId(),
      );
    }

    final sortedOps = List<SyncOpEnvelope>.of(rawOps)
      ..sort(SyncOpEnvelope.compareCausalOrder);

    // Filter out already-seen `(device_id, client_op_id)` first.
    final unseenOps = <SyncOpEnvelope>[];
    final duplicateClientOpIds = <String>[];
    final seenInBatch = <String>{};
    for (final op in sortedOps) {
      final key = '${op.deviceId}\u0000${op.clientOpId}';
      if (!seenInBatch.add(key)) {
        duplicateClientOpIds.add(op.clientOpId);
        continue;
      }
      final existing = vault.mainDatabase.select(
        'SELECT seq_id FROM sync_oplog WHERE device_id = ? AND client_op_id = ? LIMIT 1',
        <Object?>[op.deviceId, op.clientOpId],
      );
      if (existing.isNotEmpty) {
        duplicateClientOpIds.add(op.clientOpId);
        continue;
      }
      unseenOps.add(op);
    }

    if (unseenOps.isEmpty) {
      return FileIngestOpsResult(
        acceptedCount: 0,
        duplicateCount: duplicateClientOpIds.length,
        conflictsCreated: 0,
        placeholdersCreated: 0,
        noticesCreated: 0,
        latestSeqId: getLatestSeqId(),
        duplicateClientOpIds: duplicateClientOpIds,
      );
    }

    final (:supersededIndices, :effectiveBaseByIndex) =
        _analyzeSupersededPutChains(unseenOps);

    // Validate all unseen ops before mutating disk or `sync_oplog` so malformed
    // envelopes (e.g. `../escape.md`) fail cleanly with zero oplog pollution.
    for (final op in unseenOps) {
      _validateRemoteOpEnvelope(op);
    }

    var acceptedCount = 0;
    var recordedInOplogCount = 0;
    var conflictsCreated = 0;
    var placeholdersCreated = 0;
    var noticesCreated = 0;
    final acceptedClientOpIds = <String>[];
    final missingContentSha256s = <String>{};

    try {
      for (var i = 0; i < unseenOps.length; i++) {
        final op = unseenOps[i];

        if (_hasOpBeenSeen(op.deviceId, op.clientOpId)) {
          duplicateClientOpIds.add(op.clientOpId);
          continue;
        }

        // Apply to disk / vault state FIRST; only commit to `sync_oplog` once
        // validation and application succeed so transient failures remain
        // cleanly retryable and never silently drop updates.
        _ApplyOpOutcome outcome = const _ApplyOpOutcome();
        var reloadRulesNow = false;
        if (_isOpIgnoredForSync(op)) {
          outcome = const _ApplyOpOutcome(skippedIgnored: true);
        } else if (supersededIndices.contains(i)) {
          if (_oversizedRemotePutInfo(op) != null) {
            outcome = const _ApplyOpOutcome(skippedOversized: true);
          } else {
            await _recordIntermediateHistoryIfAvailable(op);
          }
        } else {
          final oversizedInfo = _oversizedRemotePutInfo(op);
          if (oversizedInfo != null) {
            final created = _upsertOversizedNotice(
              fileId: oversizedInfo.fileId,
              relPath: oversizedInfo.relPath,
              byteSize: oversizedInfo.byteSize,
              direction: 'download',
            );
            outcome = _ApplyOpOutcome(
              noticesCreated: created ? 1 : 0,
              skippedOversized: true,
            );
          } else {
            final touchesRules = _opTouchesRulesFile(op);
            outcome = await _applySingleRemoteOp(
              op,
              overrideBaseSha256: effectiveBaseByIndex.containsKey(i)
                  ? effectiveBaseByIndex[i]
                  : null,
              hasOverrideBase: effectiveBaseByIndex.containsKey(i),
            );
            if (touchesRules) {
              reloadRulesNow = true;
            }
          }
        }

        // Do NOT pollute `sync_oplog` with blobless skipped-oversized or
        // skipped-ignored remote ops so downstream peers pulling from this
        // device never receive unresolvable blob references (`INV-11`).
        // Still acknowledge `clientOpId` so pushing peers can advance cursors.
        if (!outcome.skippedIgnored && !outcome.skippedOversized) {
          final inserted = _recordRemoteOpInOplog(op);
          if (!inserted) {
            duplicateClientOpIds.add(op.clientOpId);
            continue;
          }
          recordedInOplogCount += 1;
        }

        _hlcClock.observe(op.hlcTs);
        acceptedCount += 1;
        acceptedClientOpIds.add(op.clientOpId);
        if (outcome.conflictCreated) {
          conflictsCreated += 1;
        }
        if (outcome.placeholderCreated) {
          placeholdersCreated += 1;
        }
        noticesCreated += outcome.noticesCreated;
        if (outcome.missingSha256 != null) {
          missingContentSha256s.add(outcome.missingSha256!);
        }
        // Reload `.blink-rules.json` immediately so later ops in the same sync
        // batch evaluate against the newly synced ignore rules & size limit.
        if (reloadRulesNow) {
          await vault.reloadRulesFromDisk();
        }
      }
    } finally {
      if (acceptedCount > 0) {
        markFormat2SyncOccurred();
      }
      if (recordedInOplogCount > 0) {
        _broadcastSeq(getLatestSeqId());
      }
    }

    final latestSeqId = getLatestSeqId();

    return FileIngestOpsResult(
      acceptedCount: acceptedCount,
      duplicateCount: duplicateClientOpIds.length,
      conflictsCreated: conflictsCreated,
      placeholdersCreated: placeholdersCreated,
      noticesCreated: noticesCreated,
      latestSeqId: latestSeqId,
      acceptedClientOpIds: acceptedClientOpIds,
      duplicateClientOpIds: duplicateClientOpIds,
      missingContentSha256s: missingContentSha256s.toList(growable: false),
    );
  }

  // ---------------------------------------------------------------------------
  // Full bidirectional sync cycle (`SyncTransport` Channel A & Channel B).
  // ---------------------------------------------------------------------------

  /// Executes one full push + pull + content-reconciliation cycle against
  /// [transport] (Direct v3 or E2EE Relay v3).
  Future<FileSyncRunResult> syncWithTransport(
    SyncTransport transport, {
    bool? excludePrivate,
    bool autoCaptureLocalChanges = true,
    int pushBatchSize = 200,
    int pullBatchSize = 200,
    int? blobDownloadChunkSize,
  }) async {
    if (pushBatchSize <= 0 || pullBatchSize <= 0) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Batch sizes must be positive integers',
      );
    }
    final chunkSize = blobDownloadChunkSize ?? config.blobDownloadChunkSize;
    if (chunkSize <= 0) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'blobDownloadChunkSize must be positive',
      );
    }

    defaultTransport ??= transport;

    // Enforce physical `#private` relay exclusion (`INV-03`): if either the
    // transport OR `config.blockPrivateRelay` (on a relay) blocks private ops,
    // callers cannot override it to `false`.
    final configBlocksRelay =
        config.blockPrivateRelay && transport.isRelayTransport;
    final effectiveExcludePrivate =
        (excludePrivate ??
            (transport.excludesPrivateOps || configBlocksRelay)) ||
        transport.excludesPrivateOps ||
        configBlocksRelay;

    // 1. Validate peer/relay protocol v3 & channel compatibility FIRST.
    final health = await transport.checkHealth();
    if (health.protocolVersion != currentFileSyncProtocolVersion) {
      throw BlinkException(
        code: BlinkErrorCode.protocolMismatch,
        message:
            '同步协议版本不兼容（对端 v${health.protocolVersion}，本机 v$currentFileSyncProtocolVersion）：请先升级 BLINK 后再同步。',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileSyncDiagnosticCodes.protocolUpgradeRequired,
            message:
                'Peer protocol v${health.protocolVersion} != expected v$currentFileSyncProtocolVersion',
          ),
        ],
      );
    }

    // 2. Optionally capture any new external/disk changes into OpLog before push.
    if (autoCaptureLocalChanges) {
      await captureLocalChanges(opOrigin: 'external');
    }

    final pushNormalCursorKey = 'push_seq_normal:${transport.transportId}';
    final pushPrivateCursorKey = 'push_seq_private:${transport.transportId}';
    final pullCursorKey = 'pull_seq:${transport.transportId}';

    final lastNormalSeq = int.tryParse(read(pushNormalCursorKey) ?? '') ?? 0;
    final lastPrivateSeq =
        int.tryParse(read(pushPrivateCursorKey) ?? '') ??
        (transport.isRelayTransport ? 0 : lastNormalSeq);

    final minScanSeq = effectiveExcludePrivate
        ? lastNormalSeq
        : (lastNormalSeq < lastPrivateSeq ? lastNormalSeq : lastPrivateSeq);
    final candidateOps = _readLocalOpsAfterSeq(minScanSeq);

    final deletesBlocked =
        !vault.scanner.isVaultAlive() || hasPendingBulkExternalDeletes();
    final alreadySentSeqs = _readTransportSentSeqs(
      transport.transportId,
      afterSeq: minScanSeq,
    );

    final candidateEntries = <({SyncOpEnvelope op, int seq, bool isPriv})>[];
    final opsToPush = <SyncOpEnvelope>[];
    final opIsPrivateByClientId = <String, bool>{};
    final doneSeqs = Set<int>.of(alreadySentSeqs);
    var skippedPrivateOps = 0;
    var skippedBlockedDeleteOps = 0;
    var skippedIgnoredOps = 0;
    var skippedOversizedOps = 0;
    final skippedOversizedByPath = <String, OversizedSyncSkippedFile>{};

    // Surface local oversized files skipped before oplog capture as well.
    for (final localOversized in listOversizedSkippedFiles()) {
      skippedOversizedByPath[rules.canonicalKey(localOversized.relPath)] =
          localOversized;
    }

    for (final op in candidateOps) {
      final seq = op.seqId ?? 0;
      final isPriv = _isOpOrEntityPrivate(op);
      opIsPrivateByClientId[op.clientOpId] = isPriv;
      candidateEntries.add((op: op, seq: seq, isPriv: isPriv));

      if (_isOpIgnoredForSync(op)) {
        doneSeqs.add(seq);
        skippedIgnoredOps += 1;
        continue;
      }

      final oversizedPush = _oversizedRemotePutInfo(op);
      if (oversizedPush != null) {
        final alreadySent = isPriv
            ? (seq <= lastPrivateSeq || alreadySentSeqs.contains(seq))
            : (seq <= lastNormalSeq || alreadySentSeqs.contains(seq));
        if (!alreadySent) {
          skippedOversizedOps += 1;
          _upsertOversizedNotice(
            fileId: oversizedPush.fileId,
            relPath: oversizedPush.relPath,
            byteSize: oversizedPush.byteSize,
            direction: 'upload',
          );
          skippedOversizedByPath[rules.canonicalKey(
            oversizedPush.relPath,
          )] = OversizedSyncSkippedFile(
            fileId: oversizedPush.fileId,
            relPath: oversizedPush.relPath,
            byteSize: oversizedPush.byteSize,
            limitBytes: effectiveMaxFileSizeBytes,
            direction: 'upload',
            detectedAtUtc: _now().toUtc(),
          );
        }
        continue;
      }

      if (isPriv) {
        if (effectiveExcludePrivate) {
          if (seq > lastNormalSeq) {
            skippedPrivateOps += 1;
          }
          // Leave `push_seq_private` untouched so Direct LAN or later opt-in
          // backfills all private ops cleanly.
          continue;
        }
        if (seq <= lastPrivateSeq || alreadySentSeqs.contains(seq)) {
          doneSeqs.add(seq);
          continue;
        }
        if (deletesBlocked && _isDeleteOp(op)) {
          skippedBlockedDeleteOps += 1;
          continue;
        }
        opsToPush.add(op);
      } else {
        if (seq <= lastNormalSeq || alreadySentSeqs.contains(seq)) {
          doneSeqs.add(seq);
          continue;
        }
        if (deletesBlocked && _isDeleteOp(op)) {
          skippedBlockedDeleteOps += 1;
          continue;
        }
        opsToPush.add(op);
      }
    }

    var blobsUploaded = 0;
    var pushedOps = 0;
    var currentNormalSeq = lastNormalSeq;
    var currentPrivateSeq = lastPrivateSeq;
    var duplicateOps = 0;
    final uploadedBlobsThisRun = <String>{};

    void advancePushCursorsAndPersistSent() {
      var nextNormal = currentNormalSeq;
      for (final entry in candidateEntries) {
        if (entry.seq <= nextNormal) {
          continue;
        }
        if (entry.isPriv) {
          nextNormal = entry.seq;
          continue;
        }
        if (doneSeqs.contains(entry.seq)) {
          nextNormal = entry.seq;
        } else {
          // Never advance `push_seq_normal` past a blocked/unacked normal op.
          break;
        }
      }

      var nextPrivate = currentPrivateSeq;
      if (!effectiveExcludePrivate) {
        for (final entry in candidateEntries) {
          if (entry.seq <= nextPrivate) {
            continue;
          }
          if (!entry.isPriv) {
            nextPrivate = entry.seq;
            continue;
          }
          if (doneSeqs.contains(entry.seq)) {
            nextPrivate = entry.seq;
          } else {
            // Never advance `push_seq_private` past a blocked/unacked private op.
            break;
          }
        }
      }

      if (nextNormal > currentNormalSeq) {
        currentNormalSeq = nextNormal;
        write(pushNormalCursorKey, currentNormalSeq.toString());
      }
      if (!effectiveExcludePrivate && nextPrivate > currentPrivateSeq) {
        currentPrivateSeq = nextPrivate;
        write(pushPrivateCursorKey, currentPrivateSeq.toString());
      }

      final outOfOrderToKeep = <int>[];
      final coveredToPrune = <int>[];
      for (final entry in candidateEntries) {
        if (!doneSeqs.contains(entry.seq)) {
          continue;
        }
        final covered = entry.isPriv
            ? (!effectiveExcludePrivate && entry.seq <= currentPrivateSeq)
            : (entry.seq <= currentNormalSeq);
        if (covered) {
          coveredToPrune.add(entry.seq);
        } else if (!(entry.isPriv && effectiveExcludePrivate)) {
          outOfOrderToKeep.add(entry.seq);
        }
      }
      _syncTransportSentSeqs(
        transport.transportId,
        addSeqs: outOfOrderToKeep,
        pruneSeqs: coveredToPrune,
      );
    }

    for (var offset = 0; offset < opsToPush.length; offset += pushBatchSize) {
      final end = (offset + pushBatchSize).clamp(0, opsToPush.length);
      final chunk = opsToPush.sublist(offset, end);

      // Upload content objects referenced by `file.put` ops BEFORE pushing ops.
      for (final op in chunk) {
        if (op.entityType != FileSyncEntityTypes.vaultFile ||
            op.opType != FileSyncOpTypes.filePut) {
          continue;
        }
        if (effectiveExcludePrivate &&
            (opIsPrivateByClientId[op.clientOpId] == true ||
                _isOpOrEntityPrivate(op))) {
          continue;
        }
        final sha = op.payload['sha256'] as String?;
        if (sha == null || !isLowerHexSha256(sha)) {
          continue;
        }
        if (!uploadedBlobsThisRun.add(sha)) {
          continue;
        }
        if (effectiveExcludePrivate && _isShaOnlyPrivate(sha)) {
          continue;
        }
        if (await transport.hasBlob(sha)) {
          continue;
        }
        final bytes = await resolveContentBytes(sha);
        if (bytes == null) {
          continue;
        }
        final verifiedSha = sha256OfBytes(bytes);
        if (verifiedSha != sha) {
          throw BlinkException(
            code: BlinkErrorCode.ioError,
            message: 'Local file content integrity check failed for $sha',
          );
        }
        final mimeType =
            (op.payload['mime_type'] as String?) ??
            _inferMimeType((op.payload['rel_path'] as String?) ?? '');
        await transport.uploadBlob(
          sha256: sha,
          bytes: bytes,
          mimeType: mimeType,
        );
        blobsUploaded += 1;
      }

      final pushRes = await transport.pushOps(chunk);
      pushedOps += pushRes.acceptedCount;
      duplicateOps += pushRes.duplicateCount;
      skippedPrivateOps += pushRes.skippedPrivateCount;

      var ackIds = pushRes.acknowledgedClientOpIds;
      if (ackIds.isEmpty &&
          pushRes.skippedPrivateCount == 0 &&
          (pushRes.acceptedCount + pushRes.duplicateCount) == chunk.length) {
        ackIds = chunk.map((op) => op.clientOpId).toList(growable: false);
      }
      final ackSet = ackIds.toSet();
      _markOutboxOpsSent(ackIds);

      for (final op in chunk) {
        if (ackSet.contains(op.clientOpId) && op.seqId != null) {
          doneSeqs.add(op.seqId!);
        }
      }
      advancePushCursorsAndPersistSent();
    }

    advancePushCursorsAndPersistSent();

    // 3. Pull remote ops, pre-fetch required content blobs (respecting mobile
    //    on-demand threshold), then ingest deterministically.
    var pulledOps = 0;
    var appliedOps = 0;
    var conflictsCreated = 0;
    var placeholdersCreated = 0;
    var noticesCreated = 0;
    var blobsDownloaded = 0;
    var pullCursor = int.tryParse(read(pullCursorKey) ?? '') ?? 0;
    final downloadedThisRun = <String>{};

    while (true) {
      final pullRes = await transport.pullOps(
        sinceSeq: pullCursor,
        limit: pullBatchSize,
      );
      pulledOps += pullRes.ops.length;

      if (pullRes.ops.isNotEmpty) {
        final sortedPull = List<SyncOpEnvelope>.of(pullRes.ops)
          ..sort(SyncOpEnvelope.compareCausalOrder);
        final (:supersededIndices, effectiveBaseByIndex: _) =
            _analyzeSupersededPutChains(sortedPull);

        // Segment around unseen `.blink-rules.json` updates so newly synced
        // ignore rules / size limits take effect before pre-fetching blobs for
        // subsequent ops in the same pull batch while preserving causal order.
        final segments = <List<int>>[];
        var currentSegment = <int>[];
        for (var i = 0; i < sortedPull.length; i++) {
          final op = sortedPull[i];
          final isUnseenRulesUpdate =
              _opTouchesRulesFile(op) &&
              !_hasOpBeenSeen(op.deviceId, op.clientOpId);
          if (isUnseenRulesUpdate) {
            if (currentSegment.isNotEmpty) {
              segments.add(currentSegment);
              currentSegment = <int>[];
            }
            segments.add(<int>[i]);
          } else {
            currentSegment.add(i);
          }
        }
        if (currentSegment.isNotEmpty) {
          segments.add(currentSegment);
        }

        for (final segment in segments) {
          for (final i in segment) {
            final op = sortedPull[i];
            if (op.entityType != FileSyncEntityTypes.vaultFile ||
                op.opType != FileSyncOpTypes.filePut) {
              continue;
            }
            if (_hasOpBeenSeen(op.deviceId, op.clientOpId)) {
              continue;
            }
            final sha = op.payload['sha256'] as String?;
            if (sha == null || !isLowerHexSha256(sha)) {
              continue;
            }
            final relPath = op.payload['rel_path'] as String? ?? '';
            final byteSize = (op.payload['byte_size'] as int?) ?? 0;
            if (relPath.isNotEmpty && vault.rulesMatcher.isIgnored(relPath)) {
              skippedIgnoredOps += 1;
              continue;
            }
            if (_exceedsMaxFileSize(byteSize, relPath: relPath)) {
              skippedOversizedOps += 1;
              if (relPath.isNotEmpty) {
                skippedOversizedByPath[rules.canonicalKey(
                  relPath,
                )] = OversizedSyncSkippedFile(
                  fileId: op.entityId,
                  relPath: relPath,
                  byteSize: byteSize,
                  limitBytes: effectiveMaxFileSizeBytes,
                  direction: 'download',
                  detectedAtUtc: _now().toUtc(),
                );
              }
              continue;
            }
            final kind =
                VaultFileKind.tryParse(op.payload['kind'] as String?) ??
                VaultFileKind.fromExtension(vaultFileExtension(relPath));
            if (_shouldDeferAsMobilePlaceholder(
              relPath: relPath,
              kind: kind,
              byteSize: byteSize,
            )) {
              // Mobile mode: skip downloading large binary/ebook content!
              continue;
            }
            if (downloadedThisRun.contains(sha) ||
                (await resolveContentFile(sha)) != null) {
              continue;
            }
            final isOptionalInBatch =
                supersededIndices.contains(i) ||
                _isSupersededByDeleteInBatch(sortedPull, i, sha);
            if (!await transport.hasBlob(sha)) {
              if (isOptionalInBatch) {
                continue;
              }
              // INV-11: Never advance `pullCursor` or silently degrade a required
              // non-placeholder file to placeholder when its content blob is missing!
              throw BlinkException(
                code: BlinkErrorCode.ioError,
                retryable: true,
                message:
                    'Required file content blob $sha for "$relPath" is missing on peer/relay; retry sync later',
              );
            }
            final downloaded = await _downloadVerifiedBlob(
              transport,
              sha256: sha,
              chunkSize: chunkSize,
            );
            await stageIncomingContent(sha, downloaded.bytes);
            downloadedThisRun.add(sha);
            blobsDownloaded += 1;
          }

          final segmentOps = <SyncOpEnvelope>[
            for (final idx in segment) sortedPull[idx],
          ];
          final ingestRes = await ingestRemoteOps(segmentOps);
          appliedOps += ingestRes.acceptedCount;
          conflictsCreated += ingestRes.conflictsCreated;
          placeholdersCreated += ingestRes.placeholdersCreated;
          noticesCreated += ingestRes.noticesCreated;
        }
      }

      if (pullRes.nextCursorSeq > pullCursor) {
        pullCursor = pullRes.nextCursorSeq;
        write(pullCursorKey, pullCursor.toString());
      }
      await transport.commitPullCursor(pullCursor);

      if (!pullRes.hasMore) {
        break;
      }
    }

    final completedAtUtc = _now().toUtc();
    final completedIso = completedAtUtc.toIso8601String();
    write('last_synced_at_utc', completedIso);
    // SPK-FV-05 §6.6 gate ③: permanently lock 30-day format 1 rollback once
    // any format 2 sync completes.
    markFormat2SyncOccurred(atUtc: completedAtUtc);

    final skippedOversizedList = skippedOversizedByPath.values.toList(
      growable: false,
    )..sort((a, b) => a.relPath.compareTo(b.relPath));

    return FileSyncRunResult(
      pushedOps: pushedOps,
      duplicateOps: duplicateOps,
      pulledOps: pulledOps,
      appliedOps: appliedOps,
      skippedPrivateOps: skippedPrivateOps,
      skippedBlockedDeleteOps: skippedBlockedDeleteOps,
      skippedIgnoredOps: skippedIgnoredOps,
      skippedOversizedOps: skippedOversizedOps,
      skippedOversizedFiles: List<OversizedSyncSkippedFile>.unmodifiable(
        skippedOversizedList,
      ),
      conflictsCreated: conflictsCreated,
      placeholdersCreated: placeholdersCreated,
      noticesCreated: noticesCreated,
      blobsUploaded: blobsUploaded,
      blobsDownloaded: blobsDownloaded,
      completedAtUtc: completedAtUtc,
    );
  }

  // ---------------------------------------------------------------------------
  // Remote op dispatch & deterministic merge handlers.
  // ---------------------------------------------------------------------------

  Future<_ApplyOpOutcome> _applySingleRemoteOp(
    SyncOpEnvelope op, {
    String? overrideBaseSha256,
    bool hasOverrideBase = false,
  }) async {
    if (op.entityLayer == SyncEntityLayer.ai) {
      _applyRowEntityOp(op);
      return const _ApplyOpOutcome();
    }

    switch (op.opType) {
      case FileSyncOpTypes.filePut:
        return _applyFilePut(
          op,
          overrideBaseSha256: overrideBaseSha256,
          hasOverrideBase: hasOverrideBase,
        );
      case FileSyncOpTypes.fileMove:
        return _applyFileMove(op);
      case FileSyncOpTypes.fileDelete:
        return _applyFileDelete(op);
      case FileSyncOpTypes.folderCreate:
        return _applyFolderCreate(op);
      case FileSyncOpTypes.folderMove:
        return _applyFolderMove(op);
      case FileSyncOpTypes.folderDelete:
        return _applyFolderDelete(op);
      case FileSyncOpTypes.privacyDowngrade:
        _applyPrivacyDowngrade(op);
        return const _ApplyOpOutcome();
      default:
        if (op.entityType == FileSyncEntityTypes.filePrivacy) {
          _applyFilePrivacyRowOp(op);
        } else {
          _applyRowEntityOp(op);
        }
        return const _ApplyOpOutcome();
    }
  }

  Future<_ApplyOpOutcome> _applyFilePut(
    SyncOpEnvelope op, {
    String? overrideBaseSha256,
    bool hasOverrideBase = false,
  }) async {
    final fileId = op.entityId;
    if (fileId.length != 36) {
      return const _ApplyOpOutcome();
    }
    final rawRelPath = op.payload['rel_path'] as String?;
    final sha256 = op.payload['sha256'] as String?;
    if (rawRelPath == null ||
        rawRelPath.isEmpty ||
        sha256 == null ||
        !isLowerHexSha256(sha256)) {
      return const _ApplyOpOutcome();
    }

    final logicalRelPath = FileSyncPathMapper.validateLogicalRelPath(
      rawRelPath,
    );
    final byteSize = (op.payload['byte_size'] as int?) ?? 0;
    final baseSha256 = hasOverrideBase
        ? overrideBaseSha256
        : _nonEmptyString(op.payload['base_sha256']);
    final createdAt =
        _nonEmptyString(op.payload['created_at']) ??
        op.createdAtUtc.toUtc().toIso8601String();
    final opLocalTime = _nonEmptyString(op.payload['op_local_time']);
    final legacyEntryId = _nonEmptyString(op.payload['legacy_entry_id']);
    final migrationBaseSha = _nonEmptyString(
      op.payload['migration_base_sha256'],
    );
    final mimeType =
        _nonEmptyString(op.payload['mime_type']) ??
        _inferMimeType(logicalRelPath);
    final ext = vaultFileExtension(logicalRelPath);
    final kind =
        VaultFileKind.tryParse(op.payload['kind'] as String?) ??
        VaultFileKind.fromExtension(ext);
    final remoteDeviceName = _resolveOpDeviceName(op);
    final opTriple = _CausalTriple(op.hlcTs, op.deviceId, op.clientOpId);

    final incomingBytes = await resolveContentBytes(sha256);
    final deferAsPlaceholder =
        incomingBytes == null &&
        _shouldDeferAsMobilePlaceholder(
          relPath: logicalRelPath,
          kind: kind,
          byteSize: byteSize,
        );
    final missingSha = (incomingBytes == null && !deferAsPlaceholder)
        ? sha256
        : null;

    var incomingPrivacyLevel =
        PrivacyLevel.tryParse(op.payload['privacy_level'] as String?) ??
        op.privacyLevel;
    var incomingPrivacySource = FilePrivacySource.tryParse(
      op.payload['privacy_source'] as String?,
    );
    if (_isPathInPrivateFolder(logicalRelPath)) {
      incomingPrivacyLevel = PrivacyLevel.private;
      incomingPrivacySource ??= FilePrivacySource.folder;
    }
    if (incomingBytes != null &&
        kind == VaultFileKind.markdown &&
        _bfm
            .parse(utf8.decode(incomingBytes, allowMalformed: true))
            .hasPrivateToken) {
      incomingPrivacyLevel = PrivacyLevel.private;
      incomingPrivacySource ??= FilePrivacySource.tag;
    }
    if (incomingPrivacyLevel == PrivacyLevel.private) {
      incomingPrivacySource ??= FilePrivacySource.sticky;
    } else {
      incomingPrivacySource = null;
    }

    final existing = vault.index.byId(fileId);
    final existingMeta = _readFileSyncMeta(fileId);
    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    var noticesCreated = 0;

    // -------------------------------------------------------------------------
    // Case 1: Brand-new file_id on this device.
    // -------------------------------------------------------------------------
    if (existing == null) {
      var targetLogicalRelPath = logicalRelPath;
      var forceCaseCollision = false;
      String? pathConflictKind;

      final sameCanonical = vault.index.activeByCanonicalKeyOf(
        logicalRelPath,
        excludeFileId: fileId,
      );
      if (sameCanonical.isNotEmpty) {
        final exactMatch = sameCanonical
            .where((r) => r.relPath == logicalRelPath)
            .toList(growable: false);
        if (exactMatch.isNotEmpty) {
          // Two devices created DIFFERENT files at the exact same logical path!
          final other = exactMatch.first;
          final otherMeta = _readFileSyncMeta(other.fileId);
          final otherTriple = _pathTripleOf(otherMeta, other.fileId);
          if (_compareTriples(opTriple, otherTriple) > 0) {
            // Incoming wins original path -> relocate existing `other` to ` (2)`.
            // Keep `excludeFileId: null` so `other.relPath` counts as occupied
            // (claimed by incoming `fileId`) and `dedupeName` advances to ` (2)`.
            final relocatedLogical = _dedupeLogicalPath(other.relPath);
            await _relocateExistingFileLogicalPath(
              other,
              newLogicalRelPath: relocatedLogical,
            );
            _recordNotice(
              kind: 'dual_create_deduped',
              fileId: other.fileId,
              relPath: relocatedLogical,
              message:
                  '两端在同路径 "${other.relPath}" 新建不同文件，已将落败文件另存为 "$relocatedLogical"。',
              detail: <String, Object?>{
                'winning_file_id': fileId,
                'relocated_file_id': other.fileId,
                'original_rel_path': other.relPath,
                'relocated_rel_path': relocatedLogical,
              },
            );
            noticesCreated += 1;
          } else {
            // Existing wins original path -> incoming takes ` (2)`.
            targetLogicalRelPath = _dedupeLogicalPath(logicalRelPath);
            _recordNotice(
              kind: 'dual_create_deduped',
              fileId: fileId,
              relPath: targetLogicalRelPath,
              message:
                  '两端在同路径 "$logicalRelPath" 新建不同文件，已将落败文件另存为 "$targetLogicalRelPath"。',
              detail: <String, Object?>{
                'winning_file_id': other.fileId,
                'relocated_file_id': fileId,
                'original_rel_path': logicalRelPath,
                'relocated_rel_path': targetLogicalRelPath,
              },
            );
            noticesCreated += 1;
          }
        } else if (capabilities.isCaseInsensitive) {
          // PT-14: Case-only twin (`Note.md` vs `note.md`) on case-insensitive FS.
          // Primary owner = smallest `file_id` (UUIDv7 ascending, order-independent!).
          final unremappedOther = sameCanonical
              .where((r) => r.remapReason != 'case_collision')
              .toList(growable: false);
          final primaryOther = unremappedOther.isNotEmpty
              ? unremappedOther.first
              : sameCanonical.first;
          if (fileId.compareTo(primaryOther.fileId) < 0) {
            // Incoming has smaller file_id -> takes unremapped name, remap `primaryOther`!
            await _remapExistingFileForCaseCollision(primaryOther);
            _recordNotice(
              kind: 'case_collision_remapped',
              fileId: primaryOther.fileId,
              relPath: primaryOther.relPath,
              message:
                  '大小写碰撞：文件 "${primaryOther.relPath}" 已在本地映射以避免与 "$logicalRelPath" 冲突。',
            );
            noticesCreated += 1;
          } else {
            // Existing has smaller file_id -> incoming gets local `[<sha6>]` remap.
            forceCaseCollision = true;
            pathConflictKind = 'case_collision';
          }
        }
      }

      final mapped = _mapPathForLocalVault(
        targetLogicalRelPath,
        excludeFileId: fileId,
        forceLeafCaseCollision: forceCaseCollision,
      );
      if (mapped.isRemapped) {
        _recordNotice(
          kind: mapped.remapReason == 'case_collision'
              ? 'case_collision_remapped'
              : 'path_remapped',
          fileId: fileId,
          relPath: mapped.relPath,
          localRelPath: mapped.localRelPath,
          message:
              '路径 "${mapped.relPath}" 在本机映射为 "${mapped.localRelPath}"（原因：${mapped.remapReason}）。',
          detail: <String, Object?>{'remap_reason': mapped.remapReason},
        );
        noticesCreated += 1;
      }

      final isPlaceholder = incomingBytes == null;
      var mtimeMs = op.createdAtUtc.millisecondsSinceEpoch;
      if (!isPlaceholder) {
        await _writeMaterializedSyncBytes(
          osRelPath: mapped.osRelPath,
          bytes: incomingBytes,
          expectedSha256: sha256,
        );
        mtimeMs = vault.layout
            .fileOf(mapped.osRelPath)
            .statSync()
            .modified
            .toUtc()
            .millisecondsSinceEpoch;
      }

      vault.writeTransaction<void>((db) {
        _insertVaultFileWithThreePathsInTx(
          db,
          fileId: fileId,
          mapped: mapped,
          pathConflictKind: pathConflictKind,
          kind: kind,
          ext: ext,
          byteSize: isPlaceholder ? byteSize : incomingBytes.length,
          mtimeMs: mtimeMs,
          contentSha256: sha256,
          createdAt: createdAt,
          firstSeenAtIso: nowIso,
          legacyEntryId: legacyEntryId,
        );
        final effectivePrivacy = _computeEffectivePrivacyInTx(
          db,
          fileId: fileId,
          relPath: mapped.relPath,
          diskHasPrivateTag: _bytesHavePrivateTag(kind, incomingBytes),
          existingLevel: PrivacyLevel.normal,
          existingSource: null,
          incomingLevel: incomingPrivacyLevel,
          incomingSource: incomingPrivacySource,
          pendingOp: op,
        );
        _upsertFilePrivacyInTx(
          db,
          fileId: fileId,
          level: effectivePrivacy.level,
          source: effectivePrivacy.source,
          nowIso: nowIso,
        );
        if (mapped.relPath == FileVaultLayout.privateFolderMarker ||
            mapped.relPath.endsWith(
              '/${FileVaultLayout.privateFolderMarker}',
            )) {
          _registerPrivateMarkerFolderInTx(
            db,
            markerRelPath: mapped.relPath,
            markerOsRelPath: mapped.osRelPath,
            hlcTs: op.hlcTs,
            deviceId: op.deviceId,
            clientOpId: op.clientOpId,
            nowIso: nowIso,
          );
        }
        final isPrivateOp =
            incomingPrivacyLevel == PrivacyLevel.private ||
            effectivePrivacy.level == PrivacyLevel.private;
        _upsertFileSyncMetaInTx(
          db,
          fileId: fileId,
          lastKnownSha256: sha256,
          lastKnownRelPath: mapped.relPath,
          lastKnownOsRelPath: mapped.osRelPath,
          lastContentHlcTs: op.hlcTs,
          lastContentDeviceId: op.deviceId,
          lastContentDeviceName: remoteDeviceName,
          lastContentClientOpId: op.clientOpId,
          lastContentLocalTime: opLocalTime,
          lastPathHlcTs: op.hlcTs,
          lastPathDeviceId: op.deviceId,
          lastPathClientOpId: op.clientOpId,
          lastDeleteHlcTs: '',
          lastDeleteDeviceId: '',
          lastDeleteClientOpId: '',
          lastDeleteBaseSha256: null,
          lastKnownDeleted: false,
          lastPrivacyHlcTs: isPrivateOp ? op.hlcTs : '',
          lastPrivacyDeviceId: isPrivateOp ? op.deviceId : '',
          lastPrivacyClientOpId: isPrivateOp ? op.clientOpId : '',
          migrationBaseSha256: migrationBaseSha,
          downloadState: isPlaceholder
              ? FileDownloadState.placeholder
              : FileDownloadState.downloaded,
          remoteMimeType: mimeType,
          nowIso: nowIso,
        );
      });

      if (!isPlaceholder) {
        if (kind.isTextual) {
          await vault.history.recordTextVersion(
            fileId: fileId,
            bytes: incomingBytes,
            origin: RevisionOrigin.sync,
            sha256: sha256,
          );
        } else {
          vault.history.recordBinaryVersion(
            fileId: fileId,
            sha256: sha256,
            byteSize: incomingBytes.length,
            origin: RevisionOrigin.sync,
          );
        }
      }

      return _ApplyOpOutcome(
        placeholderCreated: isPlaceholder,
        noticesCreated: noticesCreated,
        missingSha256: missingSha,
      );
    }

    // -------------------------------------------------------------------------
    // Case 2: Existing row is tombstoned (deleted / trashed) -> Edit beats Delete!
    // -------------------------------------------------------------------------
    final existingPrivacy = getFilePrivacy(fileId);
    final opPrivacyTriple = incomingPrivacyLevel == PrivacyLevel.private
        ? _maxTriple(_privacyTripleOf(existingMeta), opTriple)
        : _privacyTripleOf(existingMeta);

    if (existing.isDeleted) {
      final deleteTriple = _deleteTripleOf(existingMeta);
      final sameAsDeleted =
          existingMeta?.lastDeleteBaseSha256 != null &&
          existingMeta!.lastDeleteBaseSha256 == sha256;
      final isDeletedOrKnownAncestor =
          sameAsDeleted || _isKnownAncestorSha(fileId, sha256);
      final olderThanDelete =
          deleteTriple.hlcTs.isNotEmpty &&
          _compareTriples(opTriple, deleteTriple) <= 0;

      if (isDeletedOrKnownAncestor && olderThanDelete) {
        // Stale op (or older ancestor revision) from before delete: keep
        // deleted, update privacy and record text history if available.
        if (incomingBytes != null && kind.isTextual) {
          await vault.history.recordTextVersion(
            fileId: fileId,
            bytes: incomingBytes,
            origin: RevisionOrigin.sync,
            sha256: sha256,
          );
        }
        vault.writeTransaction<void>((db) {
          final effectivePrivacy = _computeEffectivePrivacyInTx(
            db,
            fileId: fileId,
            relPath: existing.relPath,
            diskHasPrivateTag: _bytesHavePrivateTag(kind, incomingBytes),
            existingLevel: existingPrivacy.level,
            existingSource: existingPrivacy.source,
            incomingLevel: incomingPrivacyLevel,
            incomingSource: incomingPrivacySource,
            pendingOp: op,
          );
          _upsertFilePrivacyInTx(
            db,
            fileId: fileId,
            level: effectivePrivacy.level,
            source: effectivePrivacy.source,
            nowIso: nowIso,
          );
          if (existingMeta != null &&
              incomingPrivacyLevel == PrivacyLevel.private) {
            db.execute(
              'UPDATE file_sync_meta SET last_privacy_hlc_ts = ?, '
              'last_privacy_device_id = ?, last_privacy_client_op_id = ?, '
              'updated_at = ? WHERE file_id = ?',
              <Object?>[
                opPrivacyTriple.hlcTs,
                opPrivacyTriple.deviceId,
                opPrivacyTriple.clientOpId,
                nowIso,
                fileId,
              ],
            );
          }
        });
        return const _ApplyOpOutcome();
      }

      // Resurrect from trash!
      Uint8List? contentToWrite = incomingBytes;
      final trashedBytes = await _consumeLiveTrashForResurrection(fileId);
      if (contentToWrite == null &&
          trashedBytes != null &&
          sha256OfBytes(trashedBytes) == sha256) {
        contentToWrite = trashedBytes;
      }

      final mapped = _mapPathForLocalVault(
        existing.relPath,
        excludeFileId: fileId,
      );
      final isPlaceholder = contentToWrite == null;
      final resolvedByteSize = contentToWrite?.length ?? byteSize;
      var mtimeMs = op.createdAtUtc.millisecondsSinceEpoch;
      if (contentToWrite != null) {
        await _writeMaterializedSyncBytes(
          osRelPath: mapped.osRelPath,
          bytes: contentToWrite,
          expectedSha256: sha256,
        );
        mtimeMs = vault.layout
            .fileOf(mapped.osRelPath)
            .statSync()
            .modified
            .toUtc()
            .millisecondsSinceEpoch;
      } else {
        await _removeStaleDiskCopyForPlaceholder(mapped.osRelPath);
      }

      vault.writeTransaction<void>((db) {
        db.execute(
          'UPDATE vault_files SET rel_path = ?, canonical_key = ?, '
          'local_rel_path = ?, local_canonical_key = ?, os_rel_path = ?, '
          'remap_reason = ?, byte_size = ?, mtime = ?, content_sha256 = ?, '
          'deleted_at = NULL, legacy_entry_id = COALESCE(legacy_entry_id, ?) '
          'WHERE file_id = ?',
          <Object?>[
            mapped.relPath,
            mapped.canonicalKey,
            mapped.localRelPath,
            mapped.localCanonicalKey,
            mapped.osRelPath,
            mapped.remapReason,
            resolvedByteSize,
            mtimeMs,
            sha256,
            legacyEntryId,
            fileId,
          ],
        );
        final effectivePrivacy = _computeEffectivePrivacyInTx(
          db,
          fileId: fileId,
          relPath: mapped.relPath,
          diskHasPrivateTag: _bytesHavePrivateTag(kind, contentToWrite),
          existingLevel: existingPrivacy.level,
          existingSource: existingPrivacy.source,
          incomingLevel: incomingPrivacyLevel,
          incomingSource: incomingPrivacySource,
          pendingOp: op,
        );
        _upsertFilePrivacyInTx(
          db,
          fileId: fileId,
          level: effectivePrivacy.level,
          source: effectivePrivacy.source,
          nowIso: nowIso,
        );
        final nextPrivTriple =
            (incomingPrivacyLevel == PrivacyLevel.private ||
                effectivePrivacy.level == PrivacyLevel.private)
            ? _maxTriple(_privacyTripleOf(existingMeta), opTriple)
            : _privacyTripleOf(existingMeta);
        _upsertFileSyncMetaInTx(
          db,
          fileId: fileId,
          lastKnownSha256: sha256,
          lastKnownRelPath: mapped.relPath,
          lastKnownOsRelPath: mapped.osRelPath,
          lastContentHlcTs: op.hlcTs,
          lastContentDeviceId: op.deviceId,
          lastContentDeviceName: remoteDeviceName,
          lastContentClientOpId: op.clientOpId,
          lastContentLocalTime: opLocalTime,
          lastPathHlcTs: existingMeta?.lastPathHlcTs ?? op.hlcTs,
          lastPathDeviceId: existingMeta?.lastPathDeviceId ?? op.deviceId,
          lastPathClientOpId: existingMeta?.lastPathClientOpId ?? op.clientOpId,
          lastDeleteHlcTs: existingMeta?.lastDeleteHlcTs ?? '',
          lastDeleteDeviceId: existingMeta?.lastDeleteDeviceId ?? '',
          lastDeleteClientOpId: existingMeta?.lastDeleteClientOpId ?? '',
          lastDeleteBaseSha256: existingMeta?.lastDeleteBaseSha256,
          lastKnownDeleted: false,
          lastPrivacyHlcTs: nextPrivTriple.hlcTs,
          lastPrivacyDeviceId: nextPrivTriple.deviceId,
          lastPrivacyClientOpId: nextPrivTriple.clientOpId,
          migrationBaseSha256:
              existingMeta?.migrationBaseSha256 ?? migrationBaseSha,
          downloadState: isPlaceholder
              ? FileDownloadState.placeholder
              : FileDownloadState.downloaded,
          remoteMimeType: mimeType,
          nowIso: nowIso,
        );
      });

      if (contentToWrite != null) {
        if (kind.isTextual) {
          await vault.history.recordTextVersion(
            fileId: fileId,
            bytes: contentToWrite,
            origin: RevisionOrigin.sync,
            sha256: sha256,
          );
        } else {
          vault.history.recordBinaryVersion(
            fileId: fileId,
            sha256: sha256,
            byteSize: contentToWrite.length,
            origin: RevisionOrigin.sync,
          );
        }
      }

      return _ApplyOpOutcome(
        placeholderCreated: isPlaceholder,
        missingSha256: missingSha,
      );
    }

    // -------------------------------------------------------------------------
    // Case 3: Existing row is active -> Fast-forward OR Conflict copy!
    // -------------------------------------------------------------------------
    final localSha = existing.contentSha256;
    final localContentTriple = _contentTripleOf(existingMeta, fileId);

    // 3a. Identical content -> metadata / privacy update only.
    if (localSha == sha256) {
      final newerContent = _compareTriples(opTriple, localContentTriple) > 0;
      final diskHasTag =
          _bytesHavePrivateTag(kind, incomingBytes) ||
          _diskFileHasPrivateTag(existing);
      vault.writeTransaction<void>((db) {
        if (legacyEntryId != null && existing.legacyEntryId == null) {
          db.execute(
            'UPDATE vault_files SET legacy_entry_id = ? WHERE file_id = ?',
            <Object?>[legacyEntryId, fileId],
          );
        }
        final effectivePrivacy = _computeEffectivePrivacyInTx(
          db,
          fileId: fileId,
          relPath: existing.relPath,
          diskHasPrivateTag: diskHasTag,
          existingLevel: existingPrivacy.level,
          existingSource: existingPrivacy.source,
          incomingLevel: incomingPrivacyLevel,
          incomingSource: incomingPrivacySource,
          pendingOp: op,
        );
        _upsertFilePrivacyInTx(
          db,
          fileId: fileId,
          level: effectivePrivacy.level,
          source: effectivePrivacy.source,
          nowIso: nowIso,
        );
        _upsertFileSyncMetaInTx(
          db,
          fileId: fileId,
          lastKnownSha256: localSha,
          lastKnownRelPath: existing.relPath,
          lastKnownOsRelPath: existing.osRelPath,
          lastContentHlcTs: newerContent ? op.hlcTs : localContentTriple.hlcTs,
          lastContentDeviceId: newerContent
              ? op.deviceId
              : localContentTriple.deviceId,
          lastContentDeviceName: newerContent
              ? remoteDeviceName
              : (existingMeta?.lastContentDeviceName ?? vault.deviceName),
          lastContentClientOpId: newerContent
              ? op.clientOpId
              : localContentTriple.clientOpId,
          lastContentLocalTime: newerContent
              ? opLocalTime
              : existingMeta?.lastContentLocalTime,
          lastPathHlcTs: existingMeta?.lastPathHlcTs ?? '',
          lastPathDeviceId: existingMeta?.lastPathDeviceId ?? '',
          lastPathClientOpId: existingMeta?.lastPathClientOpId ?? '',
          lastDeleteHlcTs: existingMeta?.lastDeleteHlcTs ?? '',
          lastDeleteDeviceId: existingMeta?.lastDeleteDeviceId ?? '',
          lastDeleteClientOpId: existingMeta?.lastDeleteClientOpId ?? '',
          lastDeleteBaseSha256: existingMeta?.lastDeleteBaseSha256,
          lastKnownDeleted: false,
          lastPrivacyHlcTs: opPrivacyTriple.hlcTs,
          lastPrivacyDeviceId: opPrivacyTriple.deviceId,
          lastPrivacyClientOpId: opPrivacyTriple.clientOpId,
          migrationBaseSha256:
              existingMeta?.migrationBaseSha256 ?? migrationBaseSha,
          downloadState:
              existingMeta?.downloadState ?? FileDownloadState.downloaded,
          remoteMimeType: mimeType,
          nowIso: nowIso,
        );
      });
      return const _ApplyOpOutcome();
    }

    // 3b. Stale ancestor revision arriving out of order -> record history only.
    if (_compareTriples(opTriple, localContentTriple) < 0 &&
        _isKnownAncestorSha(fileId, sha256)) {
      if (incomingBytes != null && kind.isTextual) {
        await vault.history.recordTextVersion(
          fileId: fileId,
          bytes: incomingBytes,
          origin: RevisionOrigin.sync,
          sha256: sha256,
        );
      }
      final diskHasTag = _diskFileHasPrivateTag(existing);
      vault.writeTransaction<void>((db) {
        final effectivePrivacy = _computeEffectivePrivacyInTx(
          db,
          fileId: fileId,
          relPath: existing.relPath,
          diskHasPrivateTag: diskHasTag,
          existingLevel: existingPrivacy.level,
          existingSource: existingPrivacy.source,
          incomingLevel: incomingPrivacyLevel,
          incomingSource: incomingPrivacySource,
          pendingOp: op,
        );
        _upsertFilePrivacyInTx(
          db,
          fileId: fileId,
          level: effectivePrivacy.level,
          source: effectivePrivacy.source,
          nowIso: nowIso,
        );
        if (existingMeta != null &&
            incomingPrivacyLevel == PrivacyLevel.private) {
          db.execute(
            'UPDATE file_sync_meta SET last_privacy_hlc_ts = ?, '
            'last_privacy_device_id = ?, last_privacy_client_op_id = ?, '
            'updated_at = ? WHERE file_id = ?',
            <Object?>[
              opPrivacyTriple.hlcTs,
              opPrivacyTriple.deviceId,
              opPrivacyTriple.clientOpId,
              nowIso,
              fileId,
            ],
          );
        }
      });
      return const _ApplyOpOutcome();
    }

    // 3c. Fast-forward: incoming `base_sha256 == localSha` (or local unhashed).
    //     Preserves current `existing.relPath` / `existing.osRelPath` so a
    //     concurrent `file.move` is NEVER reverted!
    final isFastForward = localSha == null || baseSha256 == localSha;
    if (isFastForward) {
      final isPlaceholder = incomingBytes == null;
      var mtimeMs = op.createdAtUtc.millisecondsSinceEpoch;
      if (!isPlaceholder) {
        await _writeMaterializedSyncBytes(
          osRelPath: existing.osRelPath,
          bytes: incomingBytes,
          expectedSha256: sha256,
        );
        mtimeMs = vault.layout
            .fileOf(existing.osRelPath)
            .statSync()
            .modified
            .toUtc()
            .millisecondsSinceEpoch;
      } else {
        // Mobile large file transitioned to a new placeholder revision: remove
        // any stale previous local copy so disk never serves outdated content.
        await _removeStaleDiskCopyForPlaceholder(existing.osRelPath);
      }

      vault.writeTransaction<void>((db) {
        db.execute(
          'UPDATE vault_files SET byte_size = ?, mtime = ?, content_sha256 = ?, '
          'legacy_entry_id = COALESCE(legacy_entry_id, ?) WHERE file_id = ?',
          <Object?>[
            isPlaceholder ? byteSize : incomingBytes.length,
            mtimeMs,
            sha256,
            legacyEntryId,
            fileId,
          ],
        );
        final effectivePrivacy = _computeEffectivePrivacyInTx(
          db,
          fileId: fileId,
          relPath: existing.relPath,
          diskHasPrivateTag: _bytesHavePrivateTag(kind, incomingBytes),
          existingLevel: existingPrivacy.level,
          existingSource: existingPrivacy.source,
          incomingLevel: incomingPrivacyLevel,
          incomingSource: incomingPrivacySource,
          pendingOp: op,
        );
        _upsertFilePrivacyInTx(
          db,
          fileId: fileId,
          level: effectivePrivacy.level,
          source: effectivePrivacy.source,
          nowIso: nowIso,
        );
        _upsertFileSyncMetaInTx(
          db,
          fileId: fileId,
          lastKnownSha256: sha256,
          lastKnownRelPath: existing.relPath,
          lastKnownOsRelPath: existing.osRelPath,
          lastContentHlcTs: op.hlcTs,
          lastContentDeviceId: op.deviceId,
          lastContentDeviceName: remoteDeviceName,
          lastContentClientOpId: op.clientOpId,
          lastContentLocalTime: opLocalTime,
          lastPathHlcTs: existingMeta?.lastPathHlcTs ?? '',
          lastPathDeviceId: existingMeta?.lastPathDeviceId ?? '',
          lastPathClientOpId: existingMeta?.lastPathClientOpId ?? '',
          lastDeleteHlcTs: existingMeta?.lastDeleteHlcTs ?? '',
          lastDeleteDeviceId: existingMeta?.lastDeleteDeviceId ?? '',
          lastDeleteClientOpId: existingMeta?.lastDeleteClientOpId ?? '',
          lastDeleteBaseSha256: existingMeta?.lastDeleteBaseSha256,
          lastKnownDeleted: false,
          lastPrivacyHlcTs: opPrivacyTriple.hlcTs,
          lastPrivacyDeviceId: opPrivacyTriple.deviceId,
          lastPrivacyClientOpId: opPrivacyTriple.clientOpId,
          migrationBaseSha256:
              existingMeta?.migrationBaseSha256 ?? migrationBaseSha,
          downloadState: isPlaceholder
              ? FileDownloadState.placeholder
              : FileDownloadState.downloaded,
          remoteMimeType: mimeType,
          nowIso: nowIso,
        );
      });

      if (!isPlaceholder) {
        if (kind.isTextual) {
          await vault.history.recordTextVersion(
            fileId: fileId,
            bytes: incomingBytes,
            origin: RevisionOrigin.sync,
            sha256: sha256,
          );
        } else {
          vault.history.recordBinaryVersion(
            fileId: fileId,
            sha256: sha256,
            byteSize: incomingBytes.length,
            origin: RevisionOrigin.sync,
          );
        }
      }

      return _ApplyOpOutcome(
        placeholderCreated: isPlaceholder,
        missingSha256: missingSha,
      );
    }

    // -------------------------------------------------------------------------
    // 3d. CONCURRENT DIVERGENT EDIT CONFLICT!
    //     `incoming.base_sha256 != local.sha256 && incoming.sha256 != local.sha256`
    //     Winner stays at original path; loser saved to sibling conflict copy
    //     with deterministic `file_id` derived from losing `client_op_id`!
    // -------------------------------------------------------------------------
    final remoteWins = _compareTriples(opTriple, localContentTriple) > 0;
    final localBytes = await _readExistingFileBytes(existing);
    final localDeviceName =
        _nonEmptyString(existingMeta?.lastContentDeviceName) ??
        _lookupDeviceName(localContentTriple.deviceId);
    final localOpLocalTime = existingMeta?.lastContentLocalTime;
    final localFallbackUtc = DateTime.fromMillisecondsSinceEpoch(
      existing.mtimeMs,
      isUtc: true,
    );

    final String loserClientOpId;
    final String loserDeviceId;
    final String loserDeviceName;
    final String? loserOpLocalTime;
    final DateTime loserFallbackUtc;
    final String loserSha;
    final int loserByteSize;
    final Uint8List? loserBytes;
    final _CausalTriple loserTriple;

    if (remoteWins) {
      loserClientOpId = localContentTriple.clientOpId.isNotEmpty
          ? localContentTriple.clientOpId
          : 'local:$fileId:$localSha';
      loserDeviceId = localContentTriple.deviceId.isNotEmpty
          ? localContentTriple.deviceId
          : vault.deviceId;
      loserDeviceName = localDeviceName;
      loserOpLocalTime = localOpLocalTime;
      loserFallbackUtc = localFallbackUtc;
      loserSha = localSha;
      loserByteSize = localBytes?.length ?? existing.byteSize;
      loserBytes = localBytes;
      loserTriple = localContentTriple;
    } else {
      loserClientOpId = op.clientOpId;
      loserDeviceId = op.deviceId;
      loserDeviceName = remoteDeviceName;
      loserOpLocalTime = opLocalTime;
      loserFallbackUtc = op.createdAtUtc;
      loserSha = sha256;
      loserByteSize = incomingBytes?.length ?? byteSize;
      loserBytes = incomingBytes;
      loserTriple = opTriple;
    }

    final copyFileId = FileSyncPathMapper.deriveConflictCopyFileId(
      loserClientOpId,
    );
    final copyLogicalRelPath = FileSyncPathMapper.buildConflictCopyLogicalPath(
      mainLogicalRelPath: existing.relPath,
      losingDeviceName: loserDeviceName,
      losingOpLocalTime: loserOpLocalTime,
      losingFallbackUtc: loserFallbackUtc,
    );

    final copyMapped = _mapPathForLocalVault(
      copyLogicalRelPath,
      excludeFileId: copyFileId,
    );

    // 1. Write winner onto main path if remote won.
    final conflictHasTag =
        _bytesHavePrivateTag(kind, incomingBytes) ||
        _bytesHavePrivateTag(existing.kind, localBytes);
    late ({PrivacyLevel level, FilePrivacySource? source})
    effectiveConflictPrivacy;

    if (remoteWins) {
      final isMainPlaceholder = incomingBytes == null;
      var mainMtimeMs = op.createdAtUtc.millisecondsSinceEpoch;
      if (!isMainPlaceholder) {
        await _writeMaterializedSyncBytes(
          osRelPath: existing.osRelPath,
          bytes: incomingBytes,
          expectedSha256: sha256,
        );
        mainMtimeMs = vault.layout
            .fileOf(existing.osRelPath)
            .statSync()
            .modified
            .toUtc()
            .millisecondsSinceEpoch;
      } else {
        // Stale losing content was already captured in `localBytes` above; remove
        // it from the main path so placeholder state never serves stale bytes.
        await _removeStaleDiskCopyForPlaceholder(existing.osRelPath);
      }
      effectiveConflictPrivacy = vault
          .writeTransaction<({PrivacyLevel level, FilePrivacySource? source})>((
            db,
          ) {
            db.execute(
              'UPDATE vault_files SET byte_size = ?, mtime = ?, content_sha256 = ?, '
              'legacy_entry_id = COALESCE(legacy_entry_id, ?) WHERE file_id = ?',
              <Object?>[
                isMainPlaceholder ? byteSize : incomingBytes.length,
                mainMtimeMs,
                sha256,
                legacyEntryId,
                fileId,
              ],
            );
            final effectivePrivacy = _computeEffectivePrivacyInTx(
              db,
              fileId: fileId,
              relPath: existing.relPath,
              diskHasPrivateTag: conflictHasTag,
              existingLevel: existingPrivacy.level,
              existingSource: existingPrivacy.source,
              incomingLevel: incomingPrivacyLevel,
              incomingSource: incomingPrivacySource,
              pendingOp: op,
            );
            _upsertFilePrivacyInTx(
              db,
              fileId: fileId,
              level: effectivePrivacy.level,
              source: effectivePrivacy.source,
              nowIso: nowIso,
            );
            _upsertFileSyncMetaInTx(
              db,
              fileId: fileId,
              lastKnownSha256: sha256,
              lastKnownRelPath: existing.relPath,
              lastKnownOsRelPath: existing.osRelPath,
              lastContentHlcTs: op.hlcTs,
              lastContentDeviceId: op.deviceId,
              lastContentDeviceName: remoteDeviceName,
              lastContentClientOpId: op.clientOpId,
              lastContentLocalTime: opLocalTime,
              lastPathHlcTs: existingMeta?.lastPathHlcTs ?? '',
              lastPathDeviceId: existingMeta?.lastPathDeviceId ?? '',
              lastPathClientOpId: existingMeta?.lastPathClientOpId ?? '',
              lastDeleteHlcTs: existingMeta?.lastDeleteHlcTs ?? '',
              lastDeleteDeviceId: existingMeta?.lastDeleteDeviceId ?? '',
              lastDeleteClientOpId: existingMeta?.lastDeleteClientOpId ?? '',
              lastDeleteBaseSha256: existingMeta?.lastDeleteBaseSha256,
              lastKnownDeleted: false,
              lastPrivacyHlcTs: opPrivacyTriple.hlcTs,
              lastPrivacyDeviceId: opPrivacyTriple.deviceId,
              lastPrivacyClientOpId: opPrivacyTriple.clientOpId,
              migrationBaseSha256:
                  existingMeta?.migrationBaseSha256 ?? migrationBaseSha,
              downloadState: isMainPlaceholder
                  ? FileDownloadState.placeholder
                  : FileDownloadState.downloaded,
              remoteMimeType: mimeType,
              nowIso: nowIso,
            );
            return effectivePrivacy;
          });
      if (!isMainPlaceholder) {
        if (kind.isTextual) {
          await vault.history.recordTextVersion(
            fileId: fileId,
            bytes: incomingBytes,
            origin: RevisionOrigin.sync,
            sha256: sha256,
          );
        } else {
          vault.history.recordBinaryVersion(
            fileId: fileId,
            sha256: sha256,
            byteSize: incomingBytes.length,
            origin: RevisionOrigin.sync,
          );
        }
      }
    } else {
      effectiveConflictPrivacy = vault
          .writeTransaction<({PrivacyLevel level, FilePrivacySource? source})>((
            db,
          ) {
            final effectivePrivacy = _computeEffectivePrivacyInTx(
              db,
              fileId: fileId,
              relPath: existing.relPath,
              diskHasPrivateTag: conflictHasTag,
              existingLevel: existingPrivacy.level,
              existingSource: existingPrivacy.source,
              incomingLevel: incomingPrivacyLevel,
              incomingSource: incomingPrivacySource,
              pendingOp: op,
            );
            _upsertFilePrivacyInTx(
              db,
              fileId: fileId,
              level: effectivePrivacy.level,
              source: effectivePrivacy.source,
              nowIso: nowIso,
            );
            if (existingMeta != null &&
                incomingPrivacyLevel == PrivacyLevel.private) {
              db.execute(
                'UPDATE file_sync_meta SET last_privacy_hlc_ts = ?, '
                'last_privacy_device_id = ?, last_privacy_client_op_id = ?, '
                'updated_at = ? WHERE file_id = ?',
                <Object?>[
                  opPrivacyTriple.hlcTs,
                  opPrivacyTriple.deviceId,
                  opPrivacyTriple.clientOpId,
                  nowIso,
                  fileId,
                ],
              );
            }
            return effectivePrivacy;
          });
    }

    // 2. Materialize sibling conflict copy deterministically (no duplicate if
    //    `copyFileId` already exists).
    final existingCopy = vault.index.byId(copyFileId);
    final copyIsPlaceholder = loserBytes == null;
    var copyMtimeMs = loserFallbackUtc.millisecondsSinceEpoch;
    if (existingCopy == null) {
      if (!copyIsPlaceholder) {
        await _writeMaterializedSyncBytes(
          osRelPath: copyMapped.osRelPath,
          bytes: loserBytes,
          expectedSha256: loserSha,
        );
        copyMtimeMs = vault.layout
            .fileOf(copyMapped.osRelPath)
            .statSync()
            .modified
            .toUtc()
            .millisecondsSinceEpoch;
      }

      final copyExt = vaultFileExtension(copyMapped.relPath);
      final copyKind = VaultFileKind.fromExtension(copyExt);
      vault.writeTransaction<void>((db) {
        _insertVaultFileWithThreePathsInTx(
          db,
          fileId: copyFileId,
          mapped: copyMapped,
          pathConflictKind: null,
          kind: copyKind,
          ext: copyExt,
          byteSize: loserByteSize,
          mtimeMs: copyMtimeMs,
          contentSha256: loserSha,
          createdAt: loserOpLocalTime ?? loserFallbackUtc.toIso8601String(),
          firstSeenAtIso: nowIso,
          legacyEntryId: null,
        );
        // INV-03: conflict copy inherits merged privacy level (private stays private!).
        _upsertFilePrivacyInTx(
          db,
          fileId: copyFileId,
          level: effectiveConflictPrivacy.level,
          source: effectiveConflictPrivacy.source,
          nowIso: nowIso,
        );
        _upsertFileSyncMetaInTx(
          db,
          fileId: copyFileId,
          lastKnownSha256: loserSha,
          lastKnownRelPath: copyMapped.relPath,
          lastKnownOsRelPath: copyMapped.osRelPath,
          lastContentHlcTs: loserTriple.hlcTs,
          lastContentDeviceId: loserDeviceId,
          lastContentDeviceName: loserDeviceName,
          lastContentClientOpId: loserClientOpId,
          lastContentLocalTime: loserOpLocalTime,
          lastPathHlcTs: loserTriple.hlcTs,
          lastPathDeviceId: loserDeviceId,
          lastPathClientOpId: loserClientOpId,
          lastDeleteHlcTs: '',
          lastDeleteDeviceId: '',
          lastDeleteClientOpId: '',
          lastDeleteBaseSha256: null,
          lastKnownDeleted: false,
          lastPrivacyHlcTs:
              effectiveConflictPrivacy.level == PrivacyLevel.private
              ? op.hlcTs
              : '',
          lastPrivacyDeviceId:
              effectiveConflictPrivacy.level == PrivacyLevel.private
              ? op.deviceId
              : '',
          lastPrivacyClientOpId:
              effectiveConflictPrivacy.level == PrivacyLevel.private
              ? op.clientOpId
              : '',
          migrationBaseSha256: null,
          downloadState: copyIsPlaceholder
              ? FileDownloadState.placeholder
              : FileDownloadState.downloaded,
          remoteMimeType: _inferMimeType(copyMapped.relPath),
          nowIso: nowIso,
        );
      });

      if (!copyIsPlaceholder) {
        if (copyKind.isTextual) {
          await vault.history.recordTextVersion(
            fileId: copyFileId,
            bytes: loserBytes,
            origin: RevisionOrigin.sync,
            sha256: loserSha,
          );
        } else {
          vault.history.recordBinaryVersion(
            fileId: copyFileId,
            sha256: loserSha,
            byteSize: loserBytes.length,
            origin: RevisionOrigin.sync,
          );
        }
      }
    }

    // 3. Register deterministic `sync_conflicts` record for side-by-side resolution.
    final conflictId = FileSyncPathMapper.deriveConflictRecordId(
      fileId,
      copyFileId,
    );
    final localPreview = _conflictPreviewText(
      localBytes,
      kind: existing.kind,
      sha256: localSha,
      byteSize: existing.byteSize,
    );
    final remotePreview = _conflictPreviewText(
      incomingBytes,
      kind: kind,
      sha256: sha256,
      byteSize: byteSize,
    );

    final insertedConflict = vault.writeTransaction<bool>((db) {
      final already = db.select(
        'SELECT 1 FROM sync_conflicts WHERE id = ? LIMIT 1',
        <Object?>[conflictId],
      );
      if (already.isNotEmpty) {
        return false;
      }
      db.execute(
        'INSERT INTO sync_conflicts '
        '(id, entity_type, entity_id, local_copy_id, remote_device_id, remote_device_name, '
        'remote_hlc_ts, local_body_md, remote_body_md, status, resolution, created_at, resolved_at) '
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', NULL, ?, NULL)",
        <Object?>[
          conflictId,
          FileSyncEntityTypes.vaultFile,
          fileId,
          copyFileId,
          op.deviceId,
          remoteDeviceName,
          op.hlcTs,
          localPreview,
          remotePreview,
          nowIso,
        ],
      );
      return true;
    });

    return _ApplyOpOutcome(
      conflictCreated: insertedConflict,
      placeholderCreated: copyIsPlaceholder,
      noticesCreated: noticesCreated,
      missingSha256: missingSha,
    );
  }

  Future<_ApplyOpOutcome> _applyFileMove(SyncOpEnvelope op) async {
    final fileId = op.entityId;
    final rawOld = op.payload['old_rel_path'] as String?;
    final rawNew = op.payload['new_rel_path'] as String?;
    if (rawNew == null || rawNew.isEmpty) {
      return const _ApplyOpOutcome();
    }
    final newLogical = FileSyncPathMapper.validateLogicalRelPath(rawNew);
    final oldLogical = rawOld != null && rawOld.isNotEmpty
        ? FileSyncPathMapper.validateLogicalRelPath(rawOld)
        : null;

    final existing = vault.index.byId(fileId);
    if (existing == null) {
      return const _ApplyOpOutcome();
    }
    final meta = _readFileSyncMeta(fileId);
    final moveTriple = _CausalTriple(op.hlcTs, op.deviceId, op.clientOpId);
    final localPathTriple = _pathTripleOf(meta, fileId);
    final nowIso = _now().toUtc().toIso8601String();

    // Always merge privacy via unified OR-Set privacy rules (`INV-03`).
    final existingPrivacy = getFilePrivacy(fileId);
    var incomingLevel =
        PrivacyLevel.tryParse(op.payload['privacy_level'] as String?) ??
        op.privacyLevel;
    var incomingSource = FilePrivacySource.tryParse(
      op.payload['privacy_source'] as String?,
    );
    if (_isPathInPrivateFolder(newLogical)) {
      incomingLevel = PrivacyLevel.private;
      incomingSource ??= FilePrivacySource.folder;
    }
    final movePrivacyTriple = incomingLevel == PrivacyLevel.private
        ? _maxTriple(_privacyTripleOf(meta), moveTriple)
        : _privacyTripleOf(meta);
    final diskHasTag = _diskFileHasPrivateTag(existing);

    final isConcurrentMove =
        oldLogical != null &&
        oldLogical != existing.relPath &&
        newLogical != existing.relPath &&
        localPathTriple.hlcTs.isNotEmpty;

    var noticesCreated = 0;

    if (_compareTriples(moveTriple, localPathTriple) <= 0) {
      // Local/existing path wins!
      vault.writeTransaction<void>((db) {
        final effectivePrivacy = _computeEffectivePrivacyInTx(
          db,
          fileId: fileId,
          relPath: existing.relPath,
          diskHasPrivateTag: diskHasTag,
          existingLevel: existingPrivacy.level,
          existingSource: existingPrivacy.source,
          incomingLevel: incomingLevel,
          incomingSource: incomingSource,
          pendingOp: op,
        );
        _upsertFilePrivacyInTx(
          db,
          fileId: fileId,
          level: effectivePrivacy.level,
          source: effectivePrivacy.source,
          nowIso: nowIso,
        );
        if (meta != null && incomingLevel == PrivacyLevel.private) {
          db.execute(
            'UPDATE file_sync_meta SET last_privacy_hlc_ts = ?, '
            'last_privacy_device_id = ?, last_privacy_client_op_id = ?, '
            'updated_at = ? WHERE file_id = ?',
            <Object?>[
              movePrivacyTriple.hlcTs,
              movePrivacyTriple.deviceId,
              movePrivacyTriple.clientOpId,
              nowIso,
              fileId,
            ],
          );
        }
      });
      if (isConcurrentMove) {
        _recordNotice(
          kind: 'move_conflict',
          fileId: fileId,
          relPath: existing.relPath,
          message: '两端将同一文件移至不同位置：保留 "${existing.relPath}"（忽略 "$newLogical"）。',
          detail: <String, Object?>{
            'winning_rel_path': existing.relPath,
            'losing_rel_path': newLogical,
          },
        );
        noticesCreated += 1;
      }
      return _ApplyOpOutcome(noticesCreated: noticesCreated);
    }

    // Incoming move wins!
    if (isConcurrentMove) {
      _recordNotice(
        kind: 'move_conflict',
        fileId: fileId,
        relPath: newLogical,
        message:
            '两端将同一文件移至不同位置：已采用 "$newLogical"（原本地位置 "${existing.relPath}"）。',
        detail: <String, Object?>{
          'winning_rel_path': newLogical,
          'losing_rel_path': existing.relPath,
        },
      );
      noticesCreated += 1;
    }

    // Check case collision on new destination (`PT-14`) or healing (`M-INV-3`).
    var forceCaseCollision = false;
    String? pathConflictKind;
    final sameCanonical = vault.index.activeByCanonicalKeyOf(
      newLogical,
      excludeFileId: fileId,
    );
    if (sameCanonical.isNotEmpty && capabilities.isCaseInsensitive) {
      final other = sameCanonical.first;
      if (other.relPath != newLogical) {
        if (fileId.compareTo(other.fileId) < 0) {
          await _remapExistingFileForCaseCollision(other);
        } else {
          forceCaseCollision = true;
          pathConflictKind = 'case_collision';
        }
      }
    }

    final mapped = _mapPathForLocalVault(
      newLogical,
      excludeFileId: fileId,
      forceLeafCaseCollision: forceCaseCollision,
    );
    if (mapped.isRemapped) {
      _recordNotice(
        kind: 'path_remapped',
        fileId: fileId,
        relPath: mapped.relPath,
        localRelPath: mapped.localRelPath,
        message:
            '路径 "${mapped.relPath}" 在本机映射为 "${mapped.localRelPath}"（原因：${mapped.remapReason}）。',
        detail: <String, Object?>{'remap_reason': mapped.remapReason},
      );
      noticesCreated += 1;
    }

    final isMaterialized =
        !existing.isDeleted &&
        (meta?.downloadState ?? FileDownloadState.downloaded) ==
            FileDownloadState.downloaded;
    if (isMaterialized && existing.osRelPath != mapped.osRelPath) {
      await _moveDiskFileWithEcho(
        fromOsRelPath: existing.osRelPath,
        toOsRelPath: mapped.osRelPath,
        expectedSha256: existing.contentSha256,
        expectedByteSize: existing.byteSize,
      );
    }

    vault.writeTransaction<void>((db) {
      _updateVaultFilePathsInTx(
        db,
        fileId: fileId,
        mapped: mapped,
        pathConflictKind: pathConflictKind,
      );
      final effectivePrivacy = _computeEffectivePrivacyInTx(
        db,
        fileId: fileId,
        relPath: mapped.relPath,
        diskHasPrivateTag: diskHasTag,
        existingLevel: existingPrivacy.level,
        existingSource: existingPrivacy.source,
        incomingLevel: incomingLevel,
        incomingSource: incomingSource,
        pendingOp: op,
      );
      _upsertFilePrivacyInTx(
        db,
        fileId: fileId,
        level: effectivePrivacy.level,
        source: effectivePrivacy.source,
        nowIso: nowIso,
      );
      final nextPrivTriple =
          (incomingLevel == PrivacyLevel.private ||
              effectivePrivacy.level == PrivacyLevel.private)
          ? _maxTriple(_privacyTripleOf(meta), moveTriple)
          : _privacyTripleOf(meta);
      _upsertFileSyncMetaInTx(
        db,
        fileId: fileId,
        lastKnownSha256: meta?.lastKnownSha256 ?? existing.contentSha256,
        lastKnownRelPath: mapped.relPath,
        lastKnownOsRelPath: mapped.osRelPath,
        lastContentHlcTs: meta?.lastContentHlcTs ?? '',
        lastContentDeviceId: meta?.lastContentDeviceId ?? '',
        lastContentDeviceName: meta?.lastContentDeviceName ?? '',
        lastContentClientOpId: meta?.lastContentClientOpId ?? '',
        lastContentLocalTime: meta?.lastContentLocalTime,
        lastPathHlcTs: op.hlcTs,
        lastPathDeviceId: op.deviceId,
        lastPathClientOpId: op.clientOpId,
        lastDeleteHlcTs: meta?.lastDeleteHlcTs ?? '',
        lastDeleteDeviceId: meta?.lastDeleteDeviceId ?? '',
        lastDeleteClientOpId: meta?.lastDeleteClientOpId ?? '',
        lastDeleteBaseSha256: meta?.lastDeleteBaseSha256,
        lastKnownDeleted: meta?.lastKnownDeleted ?? existing.isDeleted,
        lastPrivacyHlcTs: nextPrivTriple.hlcTs,
        lastPrivacyDeviceId: nextPrivTriple.deviceId,
        lastPrivacyClientOpId: nextPrivTriple.clientOpId,
        migrationBaseSha256: meta?.migrationBaseSha256,
        downloadState: meta?.downloadState ?? FileDownloadState.downloaded,
        remoteMimeType: meta?.remoteMimeType ?? _inferMimeType(mapped.relPath),
        nowIso: nowIso,
      );
    });

    return _ApplyOpOutcome(noticesCreated: noticesCreated);
  }

  Future<_ApplyOpOutcome> _applyFileDelete(SyncOpEnvelope op) async {
    final fileId = op.entityId;
    final existing = vault.index.byId(fileId);
    if (existing == null || existing.isDeleted) {
      return const _ApplyOpOutcome();
    }
    final meta = _readFileSyncMeta(fileId);
    final deleteTriple = _CausalTriple(op.hlcTs, op.deviceId, op.clientOpId);
    final localContentTriple = _contentTripleOf(meta, fileId);
    final baseSha = _nonEmptyString(op.payload['base_sha256']);

    // Edit beats Delete (`file-vault.md` §9):
    // If local content differs from the deleted `base_sha256`, OR local has a
    // causally newer edit than the delete op, keep the file alive!
    final unseenLocalEdit =
        baseSha != null &&
        existing.contentSha256 != null &&
        baseSha != existing.contentSha256;
    final newerLocalEdit =
        localContentTriple.hlcTs.isNotEmpty &&
        _compareTriples(localContentTriple, deleteTriple) > 0;
    if (unseenLocalEdit || newerLocalEdit) {
      return const _ApplyOpOutcome();
    }

    final deletedAt =
        DateTime.tryParse((op.payload['deleted_at'] as String?) ?? '')
            ?.toUtc() ??
        op.createdAtUtc;
    final isMaterialized =
        (meta?.downloadState ?? FileDownloadState.downloaded) ==
        FileDownloadState.downloaded;
    final diskFile = vault.layout.fileOf(existing.osRelPath);
    if (isMaterialized && await diskFile.exists()) {
      // Receiver moves into local `.blink/trash/`, NEVER hard-deletes!
      await vault.trash.moveToTrash(
        existing.osRelPath,
        origin: TrashOrigin.sync,
      );
    } else {
      vault.index.markDeleted(fileId, at: deletedAt);
    }

    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      _upsertFileSyncMetaInTx(
        db,
        fileId: fileId,
        lastKnownSha256: meta?.lastKnownSha256 ?? existing.contentSha256,
        lastKnownRelPath: existing.relPath,
        lastKnownOsRelPath: existing.osRelPath,
        lastContentHlcTs: meta?.lastContentHlcTs ?? '',
        lastContentDeviceId: meta?.lastContentDeviceId ?? '',
        lastContentDeviceName: meta?.lastContentDeviceName ?? '',
        lastContentClientOpId: meta?.lastContentClientOpId ?? '',
        lastContentLocalTime: meta?.lastContentLocalTime,
        lastPathHlcTs: meta?.lastPathHlcTs ?? '',
        lastPathDeviceId: meta?.lastPathDeviceId ?? '',
        lastPathClientOpId: meta?.lastPathClientOpId ?? '',
        lastDeleteHlcTs: op.hlcTs,
        lastDeleteDeviceId: op.deviceId,
        lastDeleteClientOpId: op.clientOpId,
        lastDeleteBaseSha256: baseSha ?? existing.contentSha256,
        lastKnownDeleted: true,
        lastPrivacyHlcTs: meta?.lastPrivacyHlcTs ?? '',
        lastPrivacyDeviceId: meta?.lastPrivacyDeviceId ?? '',
        lastPrivacyClientOpId: meta?.lastPrivacyClientOpId ?? '',
        migrationBaseSha256: meta?.migrationBaseSha256,
        downloadState: meta?.downloadState ?? FileDownloadState.downloaded,
        remoteMimeType: meta?.remoteMimeType,
        nowIso: nowIso,
      );
    });

    return const _ApplyOpOutcome();
  }

  Future<_ApplyOpOutcome> _applyFolderCreate(SyncOpEnvelope op) async {
    final rawRel = op.payload['rel_path'] as String? ?? op.entityId;
    if (rawRel.isEmpty) {
      return const _ApplyOpOutcome();
    }
    final cleanRel = FileSyncPathMapper.validateLogicalRelPath(rawRel);
    final isPrivate =
        op.payload['is_private'] == true ||
        op.privacyLevel == PrivacyLevel.private ||
        _isPathInPrivateFolder(cleanRel);
    final mapped = _mapPathForLocalVault(cleanRel, isDirectory: true);

    await vault.layout.directoryOf(mapped.osRelPath).create(recursive: true);
    if (isPrivate) {
      final markerOsRel =
          '${mapped.osRelPath}/${FileVaultLayout.privateFolderMarker}';
      final markerFile = vault.layout.fileOf(markerOsRel);
      if (!await markerFile.exists()) {
        final empty = Uint8List(0);
        final sha = sha256OfBytes(empty);
        final ticket = vault.echo.beginSelfWrite(
          markerOsRel,
          sha,
          expectedByteSize: 0,
        );
        try {
          await writeBytesAtomically(markerFile, empty);
          vault.echo.commitSelfWrite(ticket);
        } catch (_) {
          vault.echo.abortSelfWrite(ticket);
          rethrow;
        }
      }
    }

    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      final existing = _readSyncFolderInTx(db, cleanRel);
      final effectivePrivate = (existing?.isPrivate ?? false) || isPrivate;
      _upsertSyncFolderInTx(
        db,
        mapped: mapped,
        isPrivate: effectivePrivate,
        hlcTs: op.hlcTs,
        deviceId: op.deviceId,
        clientOpId: op.clientOpId,
        deletedAtIso: null,
        nowIso: nowIso,
      );
      if (effectivePrivate) {
        _markSubtreePrivateInTx(db, mapped.relPath, nowIso: nowIso);
      }
    });
    return const _ApplyOpOutcome();
  }

  Future<_ApplyOpOutcome> _applyFolderMove(SyncOpEnvelope op) async {
    final rawOld = op.payload['old_rel_path'] as String?;
    final rawNew = op.payload['new_rel_path'] as String?;
    if (rawOld == null || rawOld.isEmpty || rawNew == null || rawNew.isEmpty) {
      return const _ApplyOpOutcome();
    }
    final oldClean = FileSyncPathMapper.validateLogicalRelPath(rawOld);
    final newClean = FileSyncPathMapper.validateLogicalRelPath(rawNew);
    final oldRow = _readSyncFolder(oldClean);
    final oldOsDir =
        oldRow?.osRelPath ??
        _mapPathForLocalVault(oldClean, isDirectory: true).osRelPath;
    final newMapped = _mapPathForLocalVault(newClean, isDirectory: true);
    final effectivePrivate =
        (oldRow?.isPrivate ?? false) ||
        op.payload['is_private'] == true ||
        op.privacyLevel == PrivacyLevel.private ||
        _isPathInPrivateFolder(oldClean) ||
        _isPathInPrivateFolder(newClean);

    final migratedSubfolders = await _relocateFolderSubtreeOnDiskAndDb(
      oldLogicalDir: oldClean,
      oldOsDir: oldOsDir,
      newMappedDir: newMapped,
      isPrivate: effectivePrivate,
    );

    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      if (oldClean != newMapped.relPath) {
        final oldPrefix = '$oldClean/';
        db.execute(
          'UPDATE sync_folders SET deleted_at = ?, updated_at = ? '
          'WHERE rel_path = ? OR substr(rel_path, 1, length(?)) = ?',
          <Object?>[nowIso, nowIso, oldClean, oldPrefix, oldPrefix],
        );
      }
      _upsertSyncFolderInTx(
        db,
        mapped: newMapped,
        isPrivate: effectivePrivate,
        hlcTs: op.hlcTs,
        deviceId: op.deviceId,
        clientOpId: op.clientOpId,
        deletedAtIso: null,
        nowIso: nowIso,
      );
      if (effectivePrivate) {
        _markSubtreePrivateInTx(db, newMapped.relPath, nowIso: nowIso);
      }
      for (final sub in migratedSubfolders) {
        _upsertSyncFolderInTx(
          db,
          mapped: sub.mapped,
          isPrivate: sub.isPrivate,
          hlcTs: op.hlcTs,
          deviceId: op.deviceId,
          clientOpId: op.clientOpId,
          deletedAtIso: null,
          nowIso: nowIso,
        );
        if (sub.isPrivate) {
          _markSubtreePrivateInTx(db, sub.mapped.relPath, nowIso: nowIso);
        }
      }
    });
    return const _ApplyOpOutcome();
  }

  Future<_ApplyOpOutcome> _applyFolderDelete(SyncOpEnvelope op) async {
    final rawRel = op.payload['rel_path'] as String? ?? op.entityId;
    if (rawRel.isEmpty) {
      return const _ApplyOpOutcome();
    }
    final cleanRel = FileSyncPathMapper.validateLogicalRelPath(rawRel);
    final folderRow = _readSyncFolder(cleanRel);
    final osDir =
        folderRow?.osRelPath ??
        _mapPathForLocalVault(cleanRel, isDirectory: true).osRelPath;
    final dir = vault.layout.directoryOf(osDir);
    if (await dir.exists()) {
      final children = dir.listSync(followLinks: false);
      // Only remove empty synced folders (never force-delete unsynced files).
      if (children.isEmpty) {
        vault.echo.expectAbsent(osDir);
        await dir.delete();
      }
    }

    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      db.execute(
        'UPDATE sync_folders SET deleted_at = ?, last_hlc_ts = ?, '
        'last_device_id = ?, last_client_op_id = ?, updated_at = ? '
        'WHERE rel_path = ?',
        <Object?>[
          nowIso,
          op.hlcTs,
          op.deviceId,
          op.clientOpId,
          nowIso,
          cleanRel,
        ],
      );
    });
    return const _ApplyOpOutcome();
  }

  void _applyPrivacyDowngrade(SyncOpEnvelope op) {
    if (op.payload['explicit_user_action'] != true) {
      return;
    }
    final fileId = (op.payload['file_id'] as String?) ?? op.entityId;
    final record = vault.index.byId(fileId);
    final meta = _readFileSyncMeta(fileId);
    final downgradeTriple = _CausalTriple(op.hlcTs, op.deviceId, op.clientOpId);
    final nowIso = _now().toUtc().toIso8601String();

    final rawCleared = op.payload['cleared_private_op_ids'];
    final explicitClearedIds = rawCleared is List
        ? rawCleared
              .whereType<String>()
              .where((id) => id.isNotEmpty)
              .toList(growable: false)
        : null;

    final diskHasTag = record != null && _diskFileHasPrivateTag(record);
    final existingPrivacy = record != null
        ? getFilePrivacy(fileId)
        : (level: PrivacyLevel.normal, source: null);

    vault.writeTransaction<void>((db) {
      if (explicitClearedIds != null) {
        _recordClearedPrivateOpIdsInTx(db, fileId, explicitClearedIds);
      } else {
        // Fallback for synthetic `privacy.downgrade` ops that omit
        // `cleared_private_op_ids`: clear only observed private ops causally
        // `<= downgradeTriple`.
        final legacyRows = db.select(
          'SELECT client_op_id, hlc_ts, device_id FROM sync_oplog '
          'WHERE entity_id = ? '
          "AND entity_type IN ('vault_file', 'file_privacy') "
          "AND op_type != 'privacy.downgrade' "
          "AND privacy_level = 'private'",
          <Object?>[fileId],
        );
        final fallbackCleared = <String>[];
        for (final row in legacyRows) {
          final opId = row['client_op_id'] as String;
          final triple = _CausalTriple(
            row['hlc_ts'] as String,
            row['device_id'] as String,
            opId,
          );
          if (_compareTriples(triple, downgradeTriple) <= 0) {
            fallbackCleared.add(opId);
          }
        }
        _recordClearedPrivateOpIdsInTx(db, fileId, fallbackCleared);
      }

      if (record == null) {
        return;
      }

      final effectivePrivacy = _computeEffectivePrivacyInTx(
        db,
        fileId: fileId,
        relPath: record.relPath,
        diskHasPrivateTag: diskHasTag,
        existingLevel: existingPrivacy.level,
        existingSource: existingPrivacy.source,
        incomingLevel: PrivacyLevel.normal,
        incomingSource: null,
        pendingOp: op,
      );
      _upsertFilePrivacyInTx(
        db,
        fileId: fileId,
        level: effectivePrivacy.level,
        source: effectivePrivacy.source,
        nowIso: nowIso,
      );
      if (meta != null) {
        final nextPrivTriple = _maxTriple(
          _privacyTripleOf(meta),
          downgradeTriple,
        );
        db.execute(
          'UPDATE file_sync_meta SET last_privacy_hlc_ts = ?, '
          'last_privacy_device_id = ?, last_privacy_client_op_id = ?, '
          'updated_at = ? WHERE file_id = ?',
          <Object?>[
            nextPrivTriple.hlcTs,
            nextPrivTriple.deviceId,
            nextPrivTriple.clientOpId,
            nowIso,
            fileId,
          ],
        );
      }
    });
  }

  void _applyFilePrivacyRowOp(SyncOpEnvelope op) {
    final fileId = (op.payload['file_id'] as String?) ?? op.entityId;
    final record = vault.index.byId(fileId);
    if (record == null) {
      return;
    }
    final existing = getFilePrivacy(fileId);
    final meta = _readFileSyncMeta(fileId);
    final incomingLevel =
        PrivacyLevel.tryParse(op.payload['privacy_level'] as String?) ??
        op.privacyLevel;
    final incomingSource = FilePrivacySource.tryParse(
      op.payload['privacy_source'] as String?,
    );
    final diskHasTag = _diskFileHasPrivateTag(record);
    final nowIso = _now().toUtc().toIso8601String();
    final opTriple = _CausalTriple(op.hlcTs, op.deviceId, op.clientOpId);
    vault.writeTransaction<void>((db) {
      final effective = _computeEffectivePrivacyInTx(
        db,
        fileId: fileId,
        relPath: record.relPath,
        diskHasPrivateTag: diskHasTag,
        existingLevel: existing.level,
        existingSource: existing.source,
        incomingLevel: incomingLevel,
        incomingSource: incomingSource,
        pendingOp: op,
      );
      _upsertFilePrivacyInTx(
        db,
        fileId: fileId,
        level: effective.level,
        source: effective.source,
        nowIso: nowIso,
      );
      if (meta != null && incomingLevel == PrivacyLevel.private) {
        final nextPrivTriple = _maxTriple(_privacyTripleOf(meta), opTriple);
        db.execute(
          'UPDATE file_sync_meta SET last_privacy_hlc_ts = ?, '
          'last_privacy_device_id = ?, last_privacy_client_op_id = ?, '
          'updated_at = ? WHERE file_id = ?',
          <Object?>[
            nextPrivTriple.hlcTs,
            nextPrivTriple.deviceId,
            nextPrivTriple.clientOpId,
            nowIso,
            fileId,
          ],
        );
      }
    });
  }

  void _applyRowEntityOp(SyncOpEnvelope op) {
    final fileId = _nonEmptyString(op.payload['file_id']);
    var effectivePrivacy =
        PrivacyLevel.tryParse(op.payload['privacy_level'] as String?) ??
        op.privacyLevel;
    if (op.payload['privacy_scope'] == 'local_with_private') {
      effectivePrivacy = PrivacyLevel.private;
    }
    if (fileId != null &&
        getFilePrivacy(fileId).level == PrivacyLevel.private) {
      effectivePrivacy = PrivacyLevel.private;
    }

    final nowIso = _now().toUtc().toIso8601String();
    final incomingTriple = _CausalTriple(op.hlcTs, op.deviceId, op.clientOpId);

    vault.writeTransaction<void>((db) {
      final rows = db.select(
        'SELECT * FROM sync_row_entities WHERE entity_type = ? AND entity_id = ? LIMIT 1',
        <Object?>[op.entityType, op.entityId],
      );
      if (rows.isNotEmpty) {
        final existing = _rowToRowEntity(rows.first);
        if (existing.privacyLevel == PrivacyLevel.private) {
          effectivePrivacy = PrivacyLevel.private;
        }
        final existingTriple = _CausalTriple(
          existing.hlcTs,
          existing.deviceId,
          existing.clientOpId,
        );
        if (_compareTriples(incomingTriple, existingTriple) < 0) {
          // Older row op loses on scalar fields, but still latches privacy.
          if (effectivePrivacy != existing.privacyLevel) {
            db.execute(
              'UPDATE sync_row_entities SET privacy_level = ?, updated_at = ? '
              'WHERE entity_type = ? AND entity_id = ?',
              <Object?>[
                effectivePrivacy.wireValue,
                nowIso,
                op.entityType,
                op.entityId,
              ],
            );
          }
          return;
        }
      }

      final deletedAtIso =
          op.opType == FileSyncOpTypes.rowDelete || op.opType == 'soft_delete'
          ? (_nonEmptyString(op.payload['deleted_at']) ?? nowIso)
          : _nonEmptyString(op.payload['deleted_at']);
      final persisted = _upsertRowEntityInTx(
        db,
        entityType: op.entityType,
        entityId: op.entityId,
        fileId: fileId,
        entityLayer: op.entityLayer,
        privacyLevel: effectivePrivacy,
        hlcTs: op.hlcTs,
        deviceId: op.deviceId,
        clientOpId: op.clientOpId,
        payload: op.payload,
        deletedAtIso: deletedAtIso,
        nowIso: nowIso,
      );

      final handler = _rowEntityHandlers[op.entityType];
      if (handler != null) {
        handler(db, op, persisted);
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Internal helpers.
  // ---------------------------------------------------------------------------

  void _primeHlcFromDb() {
    final rows = vault.mainDatabase.select(
      'SELECT hlc_ts FROM sync_oplog ORDER BY hlc_ts DESC LIMIT 1',
    );
    if (rows.isNotEmpty) {
      _hlcClock.observe(rows.first['hlc_ts'] as String);
    }
    _lastBroadcastSeq = getLatestSeqId();
  }

  void _broadcastSeq(int seqId) {
    if (!_seqController.isClosed && seqId > _lastBroadcastSeq) {
      _lastBroadcastSeq = seqId;
      _seqController.add(seqId);
    }
  }

  void _assertDeletesAllowed() {
    if (!vault.scanner.isVaultAlive()) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Vault is unavailable; refusing to emit file deletion',
        diagnostics: const <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileSyncDiagnosticCodes.vaultUnavailableBlocked,
            message: 'Root vault folder or vault.json unavailable',
          ),
        ],
      );
    }
    if (hasPendingBulkExternalDeletes()) {
      throw BlinkException(
        code: BlinkErrorCode.conflictPreserved,
        message: 'Unconfirmed bulk external deletions are pending; confirm or restore them before syncing deletions',
        diagnostics: const <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileSyncDiagnosticCodes.bulkDeletePendingBlocked,
            message: 'pending_external_deletes is non-empty',
          ),
        ],
      );
    }
  }

  Future<SyncOpEnvelope> _emitFileDeleteOp(
    VaultFileRecord record, {
    required _FileSyncMetaRow? prevMeta,
    required String opOrigin,
  }) async {
    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final hlcTs = _hlcClock.next(nowUtc: nowUtc);
    final clientOpId = generateUuidV7(timestamp: nowUtc);
    final privacy = getFilePrivacy(record.fileId);
    final baseSha = record.contentSha256 ?? prevMeta?.lastKnownSha256;

    final op = SyncOpEnvelope(
      deviceId: vault.deviceId,
      deviceName: vault.deviceName,
      clientOpId: clientOpId,
      hlcTs: hlcTs,
      baseRevision: 0,
      entityLayer: SyncEntityLayer.raw,
      entityType: FileSyncEntityTypes.vaultFile,
      entityId: record.fileId,
      opType: FileSyncOpTypes.fileDelete,
      opOrigin: opOrigin,
      privacyLevel: privacy.level,
      payload: <String, Object?>{
        'file_id': record.fileId,
        'rel_path': record.relPath,
        'deleted_at': (record.deletedAtUtc ?? nowUtc).toIso8601String(),
        'base_sha256': ?baseSha,
      },
      createdAtUtc: nowUtc,
    );

    final seqId = vault.writeTransaction<int>((db) {
      _upsertFileSyncMetaInTx(
        db,
        fileId: record.fileId,
        lastKnownSha256: baseSha,
        lastKnownRelPath: record.relPath,
        lastKnownOsRelPath: record.osRelPath,
        lastContentHlcTs: prevMeta?.lastContentHlcTs ?? '',
        lastContentDeviceId: prevMeta?.lastContentDeviceId ?? '',
        lastContentDeviceName: prevMeta?.lastContentDeviceName ?? '',
        lastContentClientOpId: prevMeta?.lastContentClientOpId ?? '',
        lastContentLocalTime: prevMeta?.lastContentLocalTime,
        lastPathHlcTs: prevMeta?.lastPathHlcTs ?? '',
        lastPathDeviceId: prevMeta?.lastPathDeviceId ?? '',
        lastPathClientOpId: prevMeta?.lastPathClientOpId ?? '',
        lastDeleteHlcTs: hlcTs,
        lastDeleteDeviceId: vault.deviceId,
        lastDeleteClientOpId: clientOpId,
        lastDeleteBaseSha256: baseSha,
        lastKnownDeleted: true,
        lastPrivacyHlcTs: prevMeta?.lastPrivacyHlcTs ?? '',
        lastPrivacyDeviceId: prevMeta?.lastPrivacyDeviceId ?? '',
        lastPrivacyClientOpId: prevMeta?.lastPrivacyClientOpId ?? '',
        migrationBaseSha256: prevMeta?.migrationBaseSha256,
        downloadState: prevMeta?.downloadState ?? FileDownloadState.downloaded,
        remoteMimeType: prevMeta?.remoteMimeType,
        nowIso: nowIso,
      );
      return _appendLocalOpInTx(db, op);
    });

    _broadcastSeq(seqId);
    return _withSeqId(op, seqId);
  }

  Future<SyncOpEnvelope> _emitObservedFileMove(
    VaultFileRecord record, {
    required String oldLogicalRelPath,
    required _FileSyncMetaRow prevMeta,
    required String opOrigin,
  }) async {
    final existingPrivacy = getFilePrivacy(record.fileId);
    final inPrivateFolder = _isPathInPrivateFolder(record.relPath);
    final mergedPrivacy = _mergePrivacyLatch(
      localLevel: existingPrivacy.level,
      localSource: existingPrivacy.source,
      incomingLevel: inPrivateFolder
          ? PrivacyLevel.private
          : PrivacyLevel.normal,
      incomingSource: inPrivateFolder ? FilePrivacySource.folder : null,
    );

    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final hlcTs = _hlcClock.next(nowUtc: nowUtc);
    final clientOpId = generateUuidV7(timestamp: nowUtc);

    final op = SyncOpEnvelope(
      deviceId: vault.deviceId,
      deviceName: vault.deviceName,
      clientOpId: clientOpId,
      hlcTs: hlcTs,
      baseRevision: 0,
      entityLayer: SyncEntityLayer.raw,
      entityType: FileSyncEntityTypes.vaultFile,
      entityId: record.fileId,
      opType: FileSyncOpTypes.fileMove,
      opOrigin: opOrigin,
      privacyLevel: mergedPrivacy.level,
      payload: <String, Object?>{
        'file_id': record.fileId,
        'old_rel_path': oldLogicalRelPath,
        'new_rel_path': record.relPath,
        'privacy_level': mergedPrivacy.level.wireValue,
        if (mergedPrivacy.source != null)
          'privacy_source': mergedPrivacy.source!.wireValue,
      },
      createdAtUtc: nowUtc,
    );

    final seqId = vault.writeTransaction<int>((db) {
      _upsertFilePrivacyInTx(
        db,
        fileId: record.fileId,
        level: mergedPrivacy.level,
        source: mergedPrivacy.source,
        nowIso: nowIso,
      );
      _upsertFileSyncMetaInTx(
        db,
        fileId: record.fileId,
        lastKnownSha256: prevMeta.lastKnownSha256,
        lastKnownRelPath: record.relPath,
        lastKnownOsRelPath: record.osRelPath,
        lastContentHlcTs: prevMeta.lastContentHlcTs,
        lastContentDeviceId: prevMeta.lastContentDeviceId,
        lastContentDeviceName: prevMeta.lastContentDeviceName,
        lastContentClientOpId: prevMeta.lastContentClientOpId,
        lastContentLocalTime: prevMeta.lastContentLocalTime,
        lastPathHlcTs: hlcTs,
        lastPathDeviceId: vault.deviceId,
        lastPathClientOpId: clientOpId,
        lastDeleteHlcTs: prevMeta.lastDeleteHlcTs,
        lastDeleteDeviceId: prevMeta.lastDeleteDeviceId,
        lastDeleteClientOpId: prevMeta.lastDeleteClientOpId,
        lastDeleteBaseSha256: prevMeta.lastDeleteBaseSha256,
        lastKnownDeleted: prevMeta.lastKnownDeleted,
        lastPrivacyHlcTs: mergedPrivacy.level == PrivacyLevel.private
            ? _maxTriple(
                _privacyTripleOf(prevMeta),
                _CausalTriple(hlcTs, vault.deviceId, clientOpId),
              ).hlcTs
            : prevMeta.lastPrivacyHlcTs,
        lastPrivacyDeviceId: mergedPrivacy.level == PrivacyLevel.private
            ? _maxTriple(
                _privacyTripleOf(prevMeta),
                _CausalTriple(hlcTs, vault.deviceId, clientOpId),
              ).deviceId
            : prevMeta.lastPrivacyDeviceId,
        lastPrivacyClientOpId: mergedPrivacy.level == PrivacyLevel.private
            ? _maxTriple(
                _privacyTripleOf(prevMeta),
                _CausalTriple(hlcTs, vault.deviceId, clientOpId),
              ).clientOpId
            : prevMeta.lastPrivacyClientOpId,
        migrationBaseSha256: prevMeta.migrationBaseSha256,
        downloadState: prevMeta.downloadState,
        remoteMimeType: prevMeta.remoteMimeType,
        nowIso: nowIso,
      );
      return _appendLocalOpInTx(db, op);
    });

    _broadcastSeq(seqId);
    return _withSeqId(op, seqId);
  }

  Future<void> _writeExistingFileContentAndEmitPut(
    VaultFileRecord record,
    Uint8List bytes, {
    required String opOrigin,
  }) async {
    final prevSha = record.contentSha256;
    final newSha = sha256OfBytes(bytes);
    await _writeMaterializedSyncBytes(
      osRelPath: record.osRelPath,
      bytes: bytes,
      expectedSha256: newSha,
    );
    final diskFile = vault.layout.fileOf(record.osRelPath);
    final mtimeMs = diskFile.statSync().modified.toUtc().millisecondsSinceEpoch;
    vault.index.updateContent(
      record.fileId,
      byteSize: bytes.length,
      mtimeMs: mtimeMs,
      contentSha256: newSha,
    );
    if (record.kind.isTextual) {
      await vault.history.recordTextVersion(
        fileId: record.fileId,
        bytes: bytes,
        origin: RevisionOrigin.app,
        sha256: newSha,
      );
    } else {
      vault.history.recordBinaryVersion(
        fileId: record.fileId,
        sha256: newSha,
        byteSize: bytes.length,
        origin: RevisionOrigin.app,
      );
    }
    await recordFilePut(
      record.fileId,
      baseSha256: prevSha,
      opOrigin: opOrigin,
      knownBytes: bytes,
    );
  }

  Future<void> _writeMaterializedSyncBytes({
    required String osRelPath,
    required Uint8List bytes,
    required String expectedSha256,
  }) async {
    await vault.pathLock.run(rules.canonicalKey(osRelPath), () async {
      final target = vault.layout.fileOf(osRelPath);
      final ticket = vault.echo.beginSelfWrite(
        osRelPath,
        expectedSha256,
        expectedByteSize: bytes.length,
      );
      try {
        await writeBytesAtomically(target, bytes);
        vault.echo.commitSelfWrite(ticket);
      } catch (_) {
        vault.echo.abortSelfWrite(ticket);
        rethrow;
      }
    });
  }

  Future<void> _moveDiskFileWithEcho({
    required String fromOsRelPath,
    required String toOsRelPath,
    String? expectedSha256,
    int? expectedByteSize,
  }) async {
    if (fromOsRelPath == toOsRelPath) {
      return;
    }
    final src = vault.layout.fileOf(fromOsRelPath);
    if (!await src.exists()) {
      return;
    }
    final dst = vault.layout.fileOf(toOsRelPath);
    await dst.parent.create(recursive: true);

    vault.echo.expectAbsent(fromOsRelPath);
    SelfWriteTicket? ticket;
    if (expectedSha256 != null) {
      ticket = vault.echo.beginSelfWrite(
        toOsRelPath,
        expectedSha256,
        expectedByteSize: expectedByteSize,
      );
    }
    try {
      await atomicRenameWithRetry(src, dst);
      if (ticket != null) {
        vault.echo.commitSelfWrite(ticket);
      }
    } catch (_) {
      if (ticket != null) {
        vault.echo.abortSelfWrite(ticket);
      }
      rethrow;
    }
  }

  Future<void> _relocateExistingFileLogicalPath(
    VaultFileRecord record, {
    required String newLogicalRelPath,
  }) async {
    final mapped = _mapPathForLocalVault(
      newLogicalRelPath,
      excludeFileId: record.fileId,
    );
    final meta = _readFileSyncMeta(record.fileId);
    if ((meta?.downloadState ?? FileDownloadState.downloaded) ==
            FileDownloadState.downloaded &&
        record.osRelPath != mapped.osRelPath) {
      await _moveDiskFileWithEcho(
        fromOsRelPath: record.osRelPath,
        toOsRelPath: mapped.osRelPath,
        expectedSha256: record.contentSha256,
        expectedByteSize: record.byteSize,
      );
    }
    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      _updateVaultFilePathsInTx(
        db,
        fileId: record.fileId,
        mapped: mapped,
        pathConflictKind: null,
      );
      if (meta != null) {
        db.execute(
          'UPDATE file_sync_meta SET last_known_rel_path = ?, '
          'last_known_os_rel_path = ?, updated_at = ? WHERE file_id = ?',
          <Object?>[mapped.relPath, mapped.osRelPath, nowIso, record.fileId],
        );
      }
    });
  }

  Future<void> _remapExistingFileForCaseCollision(
    VaultFileRecord record,
  ) async {
    final mapped = _mapPathForLocalVault(
      record.relPath,
      excludeFileId: record.fileId,
      forceLeafCaseCollision: true,
    );
    final meta = _readFileSyncMeta(record.fileId);
    if ((meta?.downloadState ?? FileDownloadState.downloaded) ==
            FileDownloadState.downloaded &&
        record.osRelPath != mapped.osRelPath) {
      await _moveDiskFileWithEcho(
        fromOsRelPath: record.osRelPath,
        toOsRelPath: mapped.osRelPath,
        expectedSha256: record.contentSha256,
        expectedByteSize: record.byteSize,
      );
    }
    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      _updateVaultFilePathsInTx(
        db,
        fileId: record.fileId,
        mapped: mapped,
        pathConflictKind: 'case_collision',
      );
      if (meta != null) {
        db.execute(
          'UPDATE file_sync_meta SET last_known_os_rel_path = ?, updated_at = ? '
          'WHERE file_id = ?',
          <Object?>[mapped.osRelPath, nowIso, record.fileId],
        );
      }
    });
  }

  Future<List<({MappedLocalPath mapped, bool isPrivate})>>
  _relocateFolderSubtreeOnDiskAndDb({
    required String oldLogicalDir,
    required String oldOsDir,
    required MappedLocalPath newMappedDir,
    required bool isPrivate,
  }) async {
    // 1. Discover all descendant `sync_folders` rows BEFORE moving so private
    //    subfolders inside a non-private parent preserve both `sync_folders`
    //    entries and `.blink-private` disk markers (`INV-03`).
    final oldPrefix = '$oldLogicalDir/';
    final descendantFolderRows = vault.mainDatabase.select(
      'SELECT * FROM sync_folders WHERE deleted_at IS NULL '
      'AND substr(rel_path, 1, length(?)) = ? '
      'ORDER BY length(rel_path) ASC, rel_path ASC',
      <Object?>[oldPrefix, oldPrefix],
    );
    final migratedSubfolders = <({MappedLocalPath mapped, bool isPrivate})>[];
    final migratedByRelPath =
        <String, ({MappedLocalPath mapped, bool isPrivate})>{};
    final privateSubfolderPrefixes = <String>[];

    await vault.layout
        .directoryOf(newMappedDir.osRelPath)
        .create(recursive: true);

    for (final row in descendantFolderRows) {
      final oldSubLogical = row['rel_path'] as String;
      final oldSubOs = row['os_rel_path'] as String;
      final subWasPrivate = (row['is_private'] as int) == 1;
      final effectiveSubPrivate = isPrivate || subWasPrivate;
      final suffix = oldSubLogical.substring(oldLogicalDir.length);
      final newSubLogical = '${newMappedDir.relPath}$suffix';
      final newSubMapped = _mapPathForLocalVault(
        newSubLogical,
        isDirectory: true,
      );
      await vault.layout
          .directoryOf(newSubMapped.osRelPath)
          .create(recursive: true);
      final entry = (mapped: newSubMapped, isPrivate: effectiveSubPrivate);
      migratedSubfolders.add(entry);
      migratedByRelPath[newSubMapped.relPath] = entry;
      if (effectiveSubPrivate) {
        privateSubfolderPrefixes.add('${newSubMapped.relPath}/');
        final oldSubMarkerRel =
            '$oldSubOs/${FileVaultLayout.privateFolderMarker}';
        final newSubMarkerRel =
            '${newSubMapped.osRelPath}/${FileVaultLayout.privateFolderMarker}';
        if (await vault.layout.fileOf(oldSubMarkerRel).exists()) {
          if (oldSubMarkerRel != newSubMarkerRel) {
            await _moveDiskFileWithEcho(
              fromOsRelPath: oldSubMarkerRel,
              toOsRelPath: newSubMarkerRel,
            );
          }
        } else {
          await _writeEmptyPrivateMarkerWithEcho(newSubMarkerRel);
        }
      }
    }

    // 2. Also scan disk under `oldOsDir` for any `.blink-private` markers that
    //    lived on disk without a corresponding `sync_folders` row.
    final oldDirOnDisk = vault.layout.directoryOf(oldOsDir);
    if (await oldDirOnDisk.exists()) {
      final oldOsNorm = p.normalize(oldDirOnDisk.path);
      final entities = oldDirOnDisk.listSync(
        recursive: true,
        followLinks: false,
      );
      for (final entity in entities) {
        if (entity is! File) {
          continue;
        }
        if (p.basename(entity.path) != FileVaultLayout.privateFolderMarker) {
          continue;
        }
        final relFromOld = p
            .relative(entity.path, from: oldOsNorm)
            .replaceAll('\\', '/');
        final slash = relFromOld.lastIndexOf('/');
        if (slash <= 0) {
          // Marker directly inside `oldOsDir` — handled below.
          continue;
        }
        final subOsRelFromOld = relFromOld.substring(0, slash);
        final oldSubMarkerOs = '$oldOsDir/$relFromOld';
        final candidateLogical = '${newMappedDir.relPath}/$subOsRelFromOld';
        final newSubMapped = _mapPathForLocalVault(
          candidateLogical,
          isDirectory: true,
        );
        final newSubMarkerOs =
            '${newSubMapped.osRelPath}/${FileVaultLayout.privateFolderMarker}';
        await vault.layout
            .directoryOf(newSubMapped.osRelPath)
            .create(recursive: true);
        if (oldSubMarkerOs != newSubMarkerOs &&
            await vault.layout.fileOf(oldSubMarkerOs).exists()) {
          await _moveDiskFileWithEcho(
            fromOsRelPath: oldSubMarkerOs,
            toOsRelPath: newSubMarkerOs,
          );
        }
        if (!migratedByRelPath.containsKey(newSubMapped.relPath)) {
          final entry = (mapped: newSubMapped, isPrivate: true);
          migratedSubfolders.add(entry);
          migratedByRelPath[newSubMapped.relPath] = entry;
          privateSubfolderPrefixes.add('${newSubMapped.relPath}/');
        }
      }
    }

    // 3. Relocate all active indexed files in `vault_files`.
    final activeFiles = vault.mainDatabase.select(
      'SELECT file_id, rel_path, os_rel_path, content_sha256, byte_size '
      'FROM vault_files WHERE deleted_at IS NULL '
      'AND (rel_path = ? OR substr(rel_path, 1, length(?)) = ?) '
      'ORDER BY rel_path ASC',
      <Object?>[oldLogicalDir, oldPrefix, oldPrefix],
    );
    final nowIso = _now().toUtc().toIso8601String();

    for (final row in activeFiles) {
      final fileId = row['file_id'] as String;
      final oldRel = row['rel_path'] as String;
      final oldOs = row['os_rel_path'] as String;
      final sha = row['content_sha256'] as String?;
      final size = row['byte_size'] as int;
      final suffix = oldRel.substring(oldLogicalDir.length);
      final newRel = '${newMappedDir.relPath}$suffix';
      final newMapped = _mapPathForLocalVault(newRel, excludeFileId: fileId);
      final meta = _readFileSyncMeta(fileId);
      if ((meta?.downloadState ?? FileDownloadState.downloaded) ==
              FileDownloadState.downloaded &&
          oldOs != newMapped.osRelPath) {
        await _moveDiskFileWithEcho(
          fromOsRelPath: oldOs,
          toOsRelPath: newMapped.osRelPath,
          expectedSha256: sha,
          expectedByteSize: size,
        );
      }
      final fileInPrivateSubtree =
          isPrivate ||
          privateSubfolderPrefixes.any(
            (prefix) => newMapped.relPath.startsWith(prefix),
          );
      vault.writeTransaction<void>((db) {
        _updateVaultFilePathsInTx(
          db,
          fileId: fileId,
          mapped: newMapped,
          pathConflictKind: null,
        );
        if (meta != null) {
          db.execute(
            'UPDATE file_sync_meta SET last_known_rel_path = ?, '
            'last_known_os_rel_path = ?, updated_at = ? WHERE file_id = ?',
            <Object?>[newMapped.relPath, newMapped.osRelPath, nowIso, fileId],
          );
        }
        if (fileInPrivateSubtree) {
          final existingPriv = getFilePrivacy(fileId);
          if (existingPriv.level != PrivacyLevel.private) {
            _upsertFilePrivacyInTx(
              db,
              fileId: fileId,
              level: PrivacyLevel.private,
              source: FilePrivacySource.folder,
              nowIso: nowIso,
            );
          }
        }
      });
    }

    // 4. Move root `.blink-private` marker if the moved folder itself is private.
    if (isPrivate) {
      final oldMarkerRel = '$oldOsDir/${FileVaultLayout.privateFolderMarker}';
      final newMarkerRel =
          '${newMappedDir.osRelPath}/${FileVaultLayout.privateFolderMarker}';
      if (await vault.layout.fileOf(oldMarkerRel).exists()) {
        if (oldMarkerRel != newMarkerRel) {
          await _moveDiskFileWithEcho(
            fromOsRelPath: oldMarkerRel,
            toOsRelPath: newMarkerRel,
          );
        }
      } else {
        await _writeEmptyPrivateMarkerWithEcho(newMarkerRel);
      }
    }

    // 5. Clean up now-empty old subdirectories bottom-up (then `oldOsDir`).
    if (oldOsDir != newMappedDir.osRelPath) {
      await _pruneEmptySubdirsBottomUp(
        oldOsDir: oldOsDir,
        preserveOsDir: newMappedDir.osRelPath,
      );
    }

    return migratedSubfolders;
  }

  Future<void> _writeEmptyPrivateMarkerWithEcho(String markerOsRel) async {
    final markerFile = vault.layout.fileOf(markerOsRel);
    if (await markerFile.exists()) {
      return;
    }
    final empty = Uint8List(0);
    final sha = sha256OfBytes(empty);
    final ticket = vault.echo.beginSelfWrite(
      markerOsRel,
      sha,
      expectedByteSize: 0,
    );
    try {
      await writeBytesAtomically(markerFile, empty);
      vault.echo.commitSelfWrite(ticket);
    } catch (_) {
      vault.echo.abortSelfWrite(ticket);
      rethrow;
    }
  }

  Future<void> _pruneEmptySubdirsBottomUp({
    required String oldOsDir,
    required String preserveOsDir,
  }) async {
    final oldDir = vault.layout.directoryOf(oldOsDir);
    if (!await oldDir.exists()) {
      return;
    }
    final preserveNorm = p.normalize(
      vault.layout.directoryOf(preserveOsDir).path,
    );
    final rootNorm = p.normalize(vault.layout.root.path);
    final subdirs = <Directory>[];
    for (final entity in oldDir.listSync(recursive: true, followLinks: false)) {
      if (entity is Directory) {
        subdirs.add(entity);
      }
    }
    // Deepest subdirectories first so empty parents collapse cleanly.
    subdirs.sort((a, b) => b.path.length.compareTo(a.path.length));
    subdirs.add(oldDir);

    for (final dir in subdirs) {
      final norm = p.normalize(dir.path);
      if (norm == preserveNorm || p.isWithin(norm, preserveNorm)) {
        continue;
      }
      if (!dir.existsSync()) {
        continue;
      }
      if (dir.listSync(followLinks: false).isNotEmpty) {
        continue;
      }
      final rel = p.relative(norm, from: rootNorm).replaceAll('\\', '/');
      vault.echo.expectAbsent(rel);
      try {
        await dir.delete();
      } on FileSystemException {
        // Leave non-empty or concurrently locked directories untouched.
      }
    }
  }

  MappedLocalPath _mapPathForLocalVault(
    String logicalRelPath, {
    bool isDirectory = false,
    String? excludeFileId,
    bool forceLeafCaseCollision = false,
  }) => FileSyncPathMapper.mapLogicalPathForTarget(
    logicalRelPath,
    capabilities: capabilities,
    isDirectory: isDirectory,
    forceLeafCaseCollision: forceLeafCaseCollision,
    isDirectoryCaseLoser: capabilities.isCaseInsensitive
        ? (parentLocalRel, seg) =>
              _isDirectorySegmentCaseLoser(parentLocalRel, seg)
        : null,
    isLocalPathTaken: isDirectory
        ? null
        : (candidateLocalRel) => _isLocalFilePathTaken(
            candidateLocalRel,
            excludeFileId: excludeFileId,
          ),
  );

  bool _isDirectorySegmentCaseLoser(
    String parentLocalRel,
    String logicalSegment,
  ) {
    final targetKey = rules.canonicalKey(
      parentLocalRel.isEmpty
          ? logicalSegment
          : '$parentLocalRel/$logicalSegment',
    );
    final rows = vault.mainDatabase.select(
      'SELECT rel_path FROM sync_folders WHERE deleted_at IS NULL',
    );
    for (final row in rows) {
      final existingRel = row['rel_path'] as String;
      final slash = existingRel.lastIndexOf('/');
      final existingParent = slash < 0 ? '' : existingRel.substring(0, slash);
      final existingSeg = slash < 0
          ? existingRel
          : existingRel.substring(slash + 1);
      if (rules.canonicalKey(existingParent) ==
              rules.canonicalKey(parentLocalRel) &&
          rules.canonicalKey(existingRel) == targetKey &&
          existingSeg != logicalSegment) {
        if (FileSyncPathMapper.compareUtf8Bytes(existingSeg, logicalSegment) <
            0) {
          return true;
        }
      }
    }
    return false;
  }

  bool _isLocalFilePathTaken(
    String candidateLocalRel, {
    String? excludeFileId,
  }) {
    if (capabilities.isCaseInsensitive) {
      final key = rules.canonicalKey(candidateLocalRel);
      return vault.mainDatabase.select(
        'SELECT 1 FROM vault_files WHERE local_canonical_key = ? '
        'AND deleted_at IS NULL AND (? IS NULL OR file_id != ?) LIMIT 1',
        <Object?>[key, excludeFileId, excludeFileId],
      ).isNotEmpty;
    }
    return vault.mainDatabase.select(
      'SELECT 1 FROM vault_files WHERE os_rel_path = ? '
      'AND deleted_at IS NULL AND (? IS NULL OR file_id != ?) LIMIT 1',
      <Object?>[candidateLocalRel, excludeFileId, excludeFileId],
    ).isNotEmpty;
  }

  String _dedupeLogicalPath(String logicalRelPath, {String? excludeFileId}) {
    final slash = logicalRelPath.lastIndexOf('/');
    final parent = slash < 0 ? '' : logicalRelPath.substring(0, slash);
    final leaf = slash < 0
        ? logicalRelPath
        : logicalRelPath.substring(slash + 1);
    final dedupedLeaf = rules.dedupeName(leaf, (candidate) {
      final full = parent.isEmpty ? candidate : '$parent/$candidate';
      final key = rules.canonicalKey(full);
      return vault.mainDatabase.select(
        'SELECT 1 FROM vault_files WHERE canonical_key = ? '
        'AND deleted_at IS NULL AND (? IS NULL OR file_id != ?) LIMIT 1',
        <Object?>[key, excludeFileId, excludeFileId],
      ).isNotEmpty;
    });
    return parent.isEmpty ? dedupedLeaf : '$parent/$dedupedLeaf';
  }

  Future<Uint8List?> _consumeLiveTrashForResurrection(String fileId) async {
    final rows = vault.mainDatabase.select(
      'SELECT trash_id, trash_rel_path FROM trash_items '
      'WHERE file_id = ? AND is_directory = 0 '
      'AND restored_at IS NULL AND purged_at IS NULL '
      'ORDER BY deleted_at DESC LIMIT 1',
      <Object?>[fileId],
    );
    if (rows.isEmpty) {
      return null;
    }
    final trashId = rows.first['trash_id'] as String;
    final trashRel = rows.first['trash_rel_path'] as String;
    final trashedEntity = vault.layout.trashEntityFor(
      trashRel,
      isDirectory: false,
    );
    Uint8List? bytes;
    if (trashedEntity is File && await trashedEntity.exists()) {
      bytes = await trashedEntity.readAsBytes();
      await trashedEntity.delete();
      await _pruneEmptyTrashParents(trashedEntity.path);
    }
    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      db.execute(
        'UPDATE trash_items SET restored_at = ? WHERE trash_id = ?',
        <Object?>[nowIso, trashId],
      );
    });
    return bytes;
  }

  Future<void> _pruneEmptyTrashParents(String removedPath) async {
    final trashRoot = p.normalize(vault.layout.trashDir.path);
    var current = p.dirname(p.normalize(removedPath));
    while (p.isWithin(trashRoot, current)) {
      final dir = Directory(current);
      try {
        if (!dir.existsSync() || dir.listSync(followLinks: false).isNotEmpty) {
          return;
        }
        await dir.delete();
      } on FileSystemException {
        return;
      }
      current = p.dirname(current);
    }
  }

  Future<void> _recordIntermediateHistoryIfAvailable(SyncOpEnvelope op) async {
    final sha = op.payload['sha256'] as String?;
    if (sha == null || !isLowerHexSha256(sha)) {
      return;
    }
    final existing = vault.index.byId(op.entityId);
    if (existing == null) {
      return;
    }
    final bytes = await resolveContentBytes(sha);
    if (bytes == null) {
      return;
    }
    if (existing.kind.isTextual) {
      await vault.history.recordTextVersion(
        fileId: existing.fileId,
        bytes: bytes,
        origin: RevisionOrigin.sync,
        sha256: sha,
      );
    } else {
      vault.history.recordBinaryVersion(
        fileId: existing.fileId,
        sha256: sha,
        byteSize: bytes.length,
        origin: RevisionOrigin.sync,
      );
    }
  }

  Future<Uint8List?> _readExistingFileBytes(VaultFileRecord record) async {
    final diskFile = vault.layout.fileOf(record.osRelPath);
    if (await diskFile.exists()) {
      return diskFile.readAsBytes();
    }
    if (record.contentSha256 != null) {
      return resolveContentBytes(record.contentSha256!);
    }
    return null;
  }

  Future<({PrivacyLevel level, FilePrivacySource? source})>
  _inferPrivacyForLocalFile(
    VaultFileRecord record, {
    required File diskFile,
    Uint8List? knownBytes,
  }) async {
    if (_isPathInPrivateFolder(record.relPath)) {
      return (level: PrivacyLevel.private, source: FilePrivacySource.folder);
    }
    if (record.kind == VaultFileKind.markdown) {
      final bytes = knownBytes ?? await diskFile.readAsBytes();
      final body = utf8.decode(bytes, allowMalformed: true);
      if (_bfm.parse(body).hasPrivateToken) {
        return (level: PrivacyLevel.private, source: FilePrivacySource.tag);
      }
    }
    return (level: PrivacyLevel.normal, source: null);
  }

  bool _isPathInPrivateFolder(String logicalRelPath) {
    final clean = logicalRelPath;
    if (clean == FileVaultLayout.privateFolderMarker ||
        clean.endsWith('/${FileVaultLayout.privateFolderMarker}')) {
      return true;
    }
    final segments = clean.split('/').where((s) => s.isNotEmpty).toList();
    // Check root `.blink-private` and every ancestor directory.
    if (vault.layout.fileOf(FileVaultLayout.privateFolderMarker).existsSync()) {
      return true;
    }
    final prefixes = <String>[];
    var acc = '';
    for (var i = 0; i < segments.length; i++) {
      acc = acc.isEmpty ? segments[i] : '$acc/${segments[i]}';
      prefixes.add(acc);
    }
    for (final dir in prefixes) {
      final row = vault.mainDatabase.select(
        'SELECT is_private FROM sync_folders WHERE rel_path = ? AND deleted_at IS NULL LIMIT 1',
        <Object?>[dir],
      );
      if (row.isNotEmpty && (row.first['is_private'] as int) == 1) {
        return true;
      }
      final markerRow = vault.mainDatabase.select(
        'SELECT 1 FROM vault_files WHERE rel_path = ? AND deleted_at IS NULL LIMIT 1',
        <Object?>['$dir/${FileVaultLayout.privateFolderMarker}'],
      );
      if (markerRow.isNotEmpty) {
        return true;
      }
      final mappedDir = _readSyncFolder(dir)?.osRelPath ?? dir;
      if (vault.layout
          .fileOf('$mappedDir/${FileVaultLayout.privateFolderMarker}')
          .existsSync()) {
        return true;
      }
    }
    return false;
  }

  bool _shouldDeferAsMobilePlaceholder({
    required String relPath,
    required VaultFileKind kind,
    required int byteSize,
  }) {
    if (config.deviceProfile != FileSyncDeviceProfile.mobile) {
      return false;
    }
    if (kind.isTextual) {
      return false;
    }
    if (relPath == FileVaultLayout.privateFolderMarker ||
        relPath.endsWith('/${FileVaultLayout.privateFolderMarker}') ||
        FileVaultLayout.isRulesFilePath(relPath)) {
      return false;
    }
    return byteSize > config.mobileOnDemandThresholdBytes;
  }

  bool _isOpOrEntityPrivate(SyncOpEnvelope op) {
    if (op.privacyLevel == PrivacyLevel.private) {
      return true;
    }
    if (op.payload['privacy_level'] == PrivacyLevel.private.wireValue ||
        op.payload['privacy_scope'] == 'local_with_private' ||
        op.payload['is_private'] == true ||
        op.payload['is_private_folder'] == true) {
      return true;
    }
    for (final pathKey in const <String>[
      'rel_path',
      'old_rel_path',
      'new_rel_path',
    ]) {
      final val = op.payload[pathKey];
      if (val is String && _isPathInPrivateFolder(val)) {
        return true;
      }
    }

    if (op.entityType == FileSyncEntityTypes.vaultFile ||
        op.entityType == FileSyncEntityTypes.filePrivacy) {
      final fileId = _nonEmptyString(op.payload['file_id']) ?? op.entityId;
      if (getFilePrivacy(fileId).level == PrivacyLevel.private) {
        return true;
      }
      final record = vault.index.byId(fileId);
      if (record != null && _isPathInPrivateFolder(record.relPath)) {
        return true;
      }
    } else if (op.entityType == FileSyncEntityTypes.vaultFolder) {
      final folderRel =
          _nonEmptyString(op.payload['rel_path']) ??
          _nonEmptyString(op.payload['new_rel_path']) ??
          op.entityId;
      if (_isPathInPrivateFolder(folderRel)) {
        return true;
      }
    } else {
      final linkedFileId = _nonEmptyString(op.payload['file_id']);
      if (linkedFileId != null &&
          getFilePrivacy(linkedFileId).level == PrivacyLevel.private) {
        return true;
      }
    }

    return false;
  }

  bool _isShaOnlyPrivate(String sha256) {
    final normalCount =
        (vault.mainDatabase.select(
              'SELECT COUNT(*) AS c FROM vault_files f '
              'LEFT JOIN file_privacy p ON p.file_id = f.file_id '
              'WHERE f.content_sha256 = ? '
              "AND COALESCE(p.privacy_level, 'normal') = 'normal'",
              <Object?>[sha256],
            ).first['c']
            as int?) ??
        0;
    if (normalCount > 0) {
      return false;
    }
    final privateCount =
        (vault.mainDatabase.select(
              'SELECT COUNT(*) AS c FROM vault_files f '
              'JOIN file_privacy p ON p.file_id = f.file_id '
              'WHERE f.content_sha256 = ? '
              "AND p.privacy_level = 'private'",
              <Object?>[sha256],
            ).first['c']
            as int?) ??
        0;
    return privateCount > 0;
  }

  bool _isKnownAncestorSha(String fileId, String candidateSha) {
    final rows = vault.mainDatabase.select(
      'SELECT payload_json FROM sync_oplog '
      'WHERE entity_type = ? AND entity_id = ? AND op_type = ?',
      <Object?>[FileSyncEntityTypes.vaultFile, fileId, FileSyncOpTypes.filePut],
    );
    for (final row in rows) {
      try {
        final decoded = jsonDecode(row['payload_json'] as String);
        if (decoded is Map && decoded['base_sha256'] == candidateSha) {
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  bool _hasOpBeenSeen(
    String deviceId,
    String clientOpId,
  ) => vault.mainDatabase.select(
    'SELECT 1 FROM sync_oplog WHERE device_id = ? AND client_op_id = ? LIMIT 1',
    <Object?>[deviceId, clientOpId],
  ).isNotEmpty;

  List<SyncOpEnvelope> _readLocalOpsAfterSeq(int afterSeq) {
    final rows = vault.mainDatabase.select(
      'SELECT * FROM sync_oplog WHERE device_id = ? AND seq_id > ? ORDER BY seq_id ASC',
      <Object?>[vault.deviceId, afterSeq],
    );
    return rows.map(_oplogRowToEnvelope).toList(growable: false);
  }

  void _markOutboxOpsSent(List<String> clientOpIds) {
    if (clientOpIds.isEmpty) {
      return;
    }
    vault.writeTransaction<void>((db) {
      final stmt = db.prepare(
        "UPDATE outbox_ops SET status = 'sent' WHERE client_op_id = ?",
      );
      try {
        for (final opId in clientOpIds) {
          stmt.execute(<Object?>[opId]);
        }
      } finally {
        stmt.close();
      }
    });
  }

  Future<({Uint8List bytes, String mimeType})> _downloadVerifiedBlob(
    SyncTransport transport, {
    required String sha256,
    required int chunkSize,
  }) async {
    final buffer = BytesBuilder(copy: false);
    var offset = 0;
    int? totalLength;
    var mimeType = 'application/octet-stream';

    while (true) {
      final res = await transport.downloadBlobRange(
        sha256: sha256,
        startOffset: offset,
        endOffsetInclusive: offset + chunkSize - 1,
      );
      mimeType = res.mimeType;
      totalLength ??= res.totalLength;
      buffer.add(res.bytes);
      offset += res.bytes.length;
      if (!res.isPartial || res.bytes.isEmpty || offset >= totalLength) {
        break;
      }
    }

    final bytes = buffer.takeBytes();
    final actualSha = sha256OfBytes(bytes);
    if (actualSha != sha256) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message:
            'Downloaded file content SHA-256 verification failed: expected $sha256, got $actualSha',
      );
    }
    return (bytes: bytes, mimeType: mimeType);
  }

  void _setDownloadState(String fileId, FileDownloadState state) {
    final nowIso = _now().toUtc().toIso8601String();
    vault.writeTransaction<void>((db) {
      final existing = db.select(
        'SELECT 1 FROM file_sync_meta WHERE file_id = ? LIMIT 1',
        <Object?>[fileId],
      );
      if (existing.isNotEmpty) {
        db.execute(
          'UPDATE file_sync_meta SET download_state = ?, updated_at = ? '
          'WHERE file_id = ?',
          <Object?>[state.wireValue, nowIso, fileId],
        );
      } else {
        final record = vault.index.byId(fileId);
        if (record != null) {
          db.execute(
            'INSERT INTO file_sync_meta '
            '(file_id, last_known_sha256, last_known_rel_path, last_known_os_rel_path, '
            'download_state, updated_at) VALUES (?, ?, ?, ?, ?, ?)',
            <Object?>[
              fileId,
              record.contentSha256,
              record.relPath,
              record.osRelPath,
              state.wireValue,
              nowIso,
            ],
          );
        }
      }
    });
  }

  bool _isOpIgnoredForSync(SyncOpEnvelope op) {
    final matcher = vault.rulesMatcher;
    if (matcher.config.ignoreRules.every((r) => !r.enabled)) {
      return false;
    }
    if (op.entityType == FileSyncEntityTypes.vaultFile &&
        vault.index.isFileIdIgnoredIdentity(op.entityId)) {
      return true;
    }
    switch (op.opType) {
      case FileSyncOpTypes.filePut:
      case FileSyncOpTypes.fileDelete:
        final rel = op.payload['rel_path'] as String?;
        if (rel != null && rel.isNotEmpty) {
          return matcher.isIgnored(rel, isDirectory: false);
        }
        final existing = vault.index.byId(op.entityId);
        if (existing != null) {
          return matcher.isIgnored(existing.relPath, isDirectory: false);
        }
        return false;
      case FileSyncOpTypes.fileMove:
        final newRel = op.payload['new_rel_path'] as String?;
        if (newRel != null && newRel.isNotEmpty) {
          return matcher.isIgnored(newRel, isDirectory: false);
        }
        final oldRel = op.payload['old_rel_path'] as String?;
        return oldRel != null &&
            oldRel.isNotEmpty &&
            matcher.isIgnored(oldRel, isDirectory: false);
      case FileSyncOpTypes.folderCreate:
      case FileSyncOpTypes.folderDelete:
        final rel = (op.payload['rel_path'] as String?) ?? op.entityId;
        return rel.isNotEmpty && matcher.isIgnored(rel, isDirectory: true);
      case FileSyncOpTypes.folderMove:
        final newRel = op.payload['new_rel_path'] as String?;
        if (newRel != null && newRel.isNotEmpty) {
          return matcher.isIgnored(newRel, isDirectory: true);
        }
        return false;
      default:
        final fileId = (op.payload['file_id'] as String?) ?? '';
        if (fileId.isNotEmpty) {
          if (vault.index.isFileIdIgnoredIdentity(fileId)) {
            return true;
          }
          final rec = vault.index.byId(fileId);
          if (rec != null &&
              matcher.isIgnored(rec.relPath, isDirectory: false)) {
            return true;
          }
        }
        return false;
    }
  }

  ({String fileId, String relPath, int byteSize})? _oversizedRemotePutInfo(
    SyncOpEnvelope op,
  ) {
    if (op.entityType != FileSyncEntityTypes.vaultFile ||
        op.opType != FileSyncOpTypes.filePut) {
      return null;
    }
    final relPath = op.payload['rel_path'] as String? ?? '';
    final byteSize = (op.payload['byte_size'] as num?)?.toInt() ?? 0;
    if (relPath.isEmpty || !_exceedsMaxFileSize(byteSize, relPath: relPath)) {
      return null;
    }
    return (fileId: op.entityId, relPath: relPath, byteSize: byteSize);
  }

  bool _opTouchesRulesFile(SyncOpEnvelope op) {
    if (op.entityType != FileSyncEntityTypes.vaultFile) {
      return false;
    }
    for (final key in const <String>[
      'rel_path',
      'new_rel_path',
      'old_rel_path',
    ]) {
      final value = op.payload[key] as String?;
      if (value != null && FileVaultLayout.isRulesFilePath(value)) {
        return true;
      }
    }
    final existing = vault.index.byId(op.entityId);
    return existing != null &&
        FileVaultLayout.isRulesFilePath(existing.osRelPath);
  }

  /// Inserts or refreshes a deduplicated `oversized_file_skipped` notice for
  /// [relPath]. Returns `true` when a new notice row was created.
  bool _upsertOversizedNotice({
    String? fileId,
    required String relPath,
    String? localRelPath,
    required int byteSize,
    required String direction,
  }) {
    final limit = effectiveMaxFileSizeBytes;
    final nowUtc = _now().toUtc();
    final nowIso = nowUtc.toIso8601String();
    final sizeLabel = _formatBytesCompact(byteSize);
    final limitLabel = _formatBytesCompact(limit);
    final message = direction == 'download'
        ? '已跳过拉取超大文件 "$relPath"（$sizeLabel，超过单文件同步上限 $limitLabel）；本地原有文件未受影响。'
        : '已跳过同步超大文件 "$relPath"（$sizeLabel，超过单文件同步上限 $limitLabel）；文件完整保留在本地。';
    final detailJson = jsonEncode(<String, Object?>{
      'byte_size': byteSize,
      'limit_bytes': limit,
      'direction': direction,
    });
    return vault.writeTransaction<bool>((db) {
      final existing = db.select(
        'SELECT id FROM sync_notices '
        'WHERE kind = ? AND rel_path = ? AND acknowledged = 0 LIMIT 1',
        <Object?>[oversizedSkippedNoticeKind, relPath],
      );
      if (existing.isNotEmpty) {
        db.execute(
          'UPDATE sync_notices SET file_id = COALESCE(?, file_id), '
          'local_rel_path = COALESCE(?, local_rel_path), '
          'message = ?, detail_json = ?, created_at = ? '
          'WHERE id = ?',
          <Object?>[
            fileId,
            localRelPath,
            message,
            detailJson,
            nowIso,
            existing.first['id'] as String,
          ],
        );
        return false;
      }
      db.execute(
        'INSERT INTO sync_notices '
        '(id, kind, file_id, rel_path, local_rel_path, message, detail_json, acknowledged, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)',
        <Object?>[
          generateUuidV7(timestamp: nowUtc),
          oversizedSkippedNoticeKind,
          fileId,
          relPath,
          localRelPath,
          message,
          detailJson,
          nowIso,
        ],
      );
      return true;
    });
  }

  void _acknowledgeOversizedNoticesFor({
    String? fileId,
    required String relPath,
  }) {
    vault.writeTransaction<void>((db) {
      if (fileId != null && fileId.isNotEmpty) {
        db.execute(
          'UPDATE sync_notices SET acknowledged = 1 '
          'WHERE kind = ? AND acknowledged = 0 AND (file_id = ? OR rel_path = ?)',
          <Object?>[oversizedSkippedNoticeKind, fileId, relPath],
        );
      } else {
        db.execute(
          'UPDATE sync_notices SET acknowledged = 1 '
          'WHERE kind = ? AND acknowledged = 0 AND rel_path = ?',
          <Object?>[oversizedSkippedNoticeKind, relPath],
        );
      }
    });
  }

  static String _formatBytesCompact(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '$bytes B';
  }

  void _recordNotice({
    required String kind,
    String? fileId,
    String? relPath,
    String? localRelPath,
    required String message,
    Map<String, Object?> detail = const <String, Object?>{},
  }) {
    final nowUtc = _now().toUtc();
    vault.writeTransaction<void>((db) {
      db.execute(
        'INSERT INTO sync_notices '
        '(id, kind, file_id, rel_path, local_rel_path, message, detail_json, acknowledged, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)',
        <Object?>[
          generateUuidV7(timestamp: nowUtc),
          kind,
          fileId,
          relPath,
          localRelPath,
          message,
          jsonEncode(detail),
          nowUtc.toIso8601String(),
        ],
      );
    });
  }

  int _appendLocalOpInTx(Database db, SyncOpEnvelope op) {
    final createdIso = op.createdAtUtc.toUtc().toIso8601String();
    final payloadJson = op.payloadJson;
    db.execute(
      'INSERT INTO sync_oplog '
      '(device_id, client_op_id, hlc_ts, base_revision, entity_layer, entity_type, '
      'entity_id, op_type, op_origin, privacy_level, payload_json, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        op.deviceId,
        op.clientOpId,
        op.hlcTs,
        op.baseRevision,
        op.entityLayer.wireValue,
        op.entityType,
        op.entityId,
        op.opType,
        op.opOrigin,
        op.privacyLevel.wireValue,
        payloadJson,
        createdIso,
      ],
    );
    final seqId = db.lastInsertRowId;
    db.execute(
      'INSERT INTO outbox_ops '
      '(client_op_id, device_id, hlc_ts, base_revision, entity_layer, entity_type, '
      'entity_id, op_type, op_origin, privacy_level, payload_json, status, created_at) '
      "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?)",
      <Object?>[
        op.clientOpId,
        op.deviceId,
        op.hlcTs,
        op.baseRevision,
        op.entityLayer.wireValue,
        op.entityType,
        op.entityId,
        op.opType,
        op.opOrigin,
        op.privacyLevel.wireValue,
        payloadJson,
        createdIso,
      ],
    );
    return seqId;
  }

  void _insertVaultFileWithThreePathsInTx(
    Database db, {
    required String fileId,
    required MappedLocalPath mapped,
    required String? pathConflictKind,
    required VaultFileKind kind,
    required String ext,
    required int byteSize,
    required int mtimeMs,
    required String? contentSha256,
    required String createdAt,
    required String firstSeenAtIso,
    required String? legacyEntryId,
  }) {
    db.execute(
      'INSERT INTO vault_files '
      '(file_id, rel_path, canonical_key, local_rel_path, local_canonical_key, '
      'os_rel_path, remap_reason, path_conflict_kind, kind, ext, byte_size, '
      'mtime, content_sha256, title, created_at, first_seen_at, deleted_at, legacy_entry_id) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, NULL, ?)',
      <Object?>[
        fileId,
        mapped.relPath,
        mapped.canonicalKey,
        mapped.localRelPath,
        mapped.localCanonicalKey,
        mapped.osRelPath,
        mapped.remapReason,
        pathConflictKind,
        kind.wireValue,
        ext,
        byteSize,
        mtimeMs,
        contentSha256,
        createdAt,
        firstSeenAtIso,
        legacyEntryId,
      ],
    );
  }

  void _updateVaultFilePathsInTx(
    Database db, {
    required String fileId,
    required MappedLocalPath mapped,
    required String? pathConflictKind,
  }) {
    final ext = vaultFileExtension(mapped.relPath);
    final kind = VaultFileKind.fromExtension(ext);
    db.execute(
      'UPDATE vault_files SET rel_path = ?, canonical_key = ?, '
      'local_rel_path = ?, local_canonical_key = ?, os_rel_path = ?, '
      'remap_reason = ?, path_conflict_kind = ?, kind = ?, ext = ? '
      'WHERE file_id = ?',
      <Object?>[
        mapped.relPath,
        mapped.canonicalKey,
        mapped.localRelPath,
        mapped.localCanonicalKey,
        mapped.osRelPath,
        mapped.remapReason,
        pathConflictKind,
        kind.wireValue,
        ext,
        fileId,
      ],
    );
  }

  void _upsertFilePrivacyInTx(
    Database db, {
    required String fileId,
    required PrivacyLevel level,
    required FilePrivacySource? source,
    required String nowIso,
  }) {
    final effectiveSource = level == PrivacyLevel.private
        ? (source ?? FilePrivacySource.sticky).wireValue
        : null;
    db.execute(
      'INSERT INTO file_privacy (file_id, privacy_level, privacy_source, updated_at) '
      'VALUES (?, ?, ?, ?) '
      'ON CONFLICT(file_id) DO UPDATE SET '
      'privacy_level = excluded.privacy_level, '
      'privacy_source = excluded.privacy_source, '
      'updated_at = excluded.updated_at',
      <Object?>[fileId, level.wireValue, effectiveSource, nowIso],
    );
  }

  void _registerPrivateMarkerFolderInTx(
    Database db, {
    required String markerRelPath,
    required String markerOsRelPath,
    required String hlcTs,
    required String deviceId,
    required String clientOpId,
    required String nowIso,
  }) {
    final slash = markerRelPath.lastIndexOf('/');
    if (slash <= 0) {
      return;
    }
    final folderLogical = markerRelPath.substring(0, slash);
    final osSlash = markerOsRelPath.lastIndexOf('/');
    final folderOs = osSlash <= 0
        ? folderLogical
        : markerOsRelPath.substring(0, osSlash);
    _upsertSyncFolderInTx(
      db,
      mapped: MappedLocalPath(
        relPath: folderLogical,
        canonicalKey: rules.canonicalKey(folderLogical),
        localRelPath: folderOs,
        localCanonicalKey: rules.canonicalKey(folderOs),
        osRelPath: folderOs,
        remapReason: folderOs == folderLogical ? null : 'parent_remapped',
      ),
      isPrivate: true,
      hlcTs: hlcTs,
      deviceId: deviceId,
      clientOpId: clientOpId,
      deletedAtIso: null,
      nowIso: nowIso,
    );
    _markSubtreePrivateInTx(db, folderLogical, nowIso: nowIso);
  }

  void _markSubtreePrivateInTx(
    Database db,
    String folderLogicalRelPath, {
    required String nowIso,
  }) {
    final prefix = '$folderLogicalRelPath/';
    final rows = db.select(
      'SELECT file_id FROM vault_files WHERE deleted_at IS NULL '
      'AND substr(rel_path, 1, length(?)) = ?',
      <Object?>[prefix, prefix],
    );
    for (final row in rows) {
      final fid = row['file_id'] as String;
      final cur = db.select(
        'SELECT privacy_level FROM file_privacy WHERE file_id = ? LIMIT 1',
        <Object?>[fid],
      );
      if (cur.isEmpty ||
          cur.first['privacy_level'] != PrivacyLevel.private.wireValue) {
        _upsertFilePrivacyInTx(
          db,
          fileId: fid,
          level: PrivacyLevel.private,
          source: FilePrivacySource.folder,
          nowIso: nowIso,
        );
      }
    }
  }

  void _upsertSyncFolderInTx(
    Database db, {
    required MappedLocalPath mapped,
    required bool isPrivate,
    required String hlcTs,
    required String deviceId,
    required String clientOpId,
    required String? deletedAtIso,
    required String nowIso,
  }) {
    db.execute(
      'INSERT INTO sync_folders '
      '(rel_path, canonical_key, local_rel_path, os_rel_path, remap_reason, '
      'is_private, last_hlc_ts, last_device_id, last_client_op_id, deleted_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(rel_path) DO UPDATE SET '
      'canonical_key = excluded.canonical_key, '
      'local_rel_path = excluded.local_rel_path, '
      'os_rel_path = excluded.os_rel_path, '
      'remap_reason = excluded.remap_reason, '
      'is_private = CASE WHEN sync_folders.is_private = 1 OR excluded.is_private = 1 THEN 1 ELSE 0 END, '
      'last_hlc_ts = excluded.last_hlc_ts, '
      'last_device_id = excluded.last_device_id, '
      'last_client_op_id = excluded.last_client_op_id, '
      'deleted_at = excluded.deleted_at, '
      'updated_at = excluded.updated_at',
      <Object?>[
        mapped.relPath,
        mapped.canonicalKey,
        mapped.localRelPath,
        mapped.osRelPath,
        mapped.remapReason,
        isPrivate ? 1 : 0,
        hlcTs,
        deviceId,
        clientOpId,
        deletedAtIso,
        nowIso,
      ],
    );
  }

  void _upsertFileSyncMetaInTx(
    Database db, {
    required String fileId,
    required String? lastKnownSha256,
    required String? lastKnownRelPath,
    required String? lastKnownOsRelPath,
    required String lastContentHlcTs,
    required String lastContentDeviceId,
    required String lastContentDeviceName,
    required String lastContentClientOpId,
    required String? lastContentLocalTime,
    required String lastPathHlcTs,
    required String lastPathDeviceId,
    required String lastPathClientOpId,
    required String lastDeleteHlcTs,
    required String lastDeleteDeviceId,
    required String lastDeleteClientOpId,
    required String? lastDeleteBaseSha256,
    required bool lastKnownDeleted,
    required String lastPrivacyHlcTs,
    required String lastPrivacyDeviceId,
    required String lastPrivacyClientOpId,
    required String? migrationBaseSha256,
    required FileDownloadState downloadState,
    required String? remoteMimeType,
    required String nowIso,
  }) {
    db.execute(
      'INSERT INTO file_sync_meta '
      '(file_id, last_known_sha256, last_known_rel_path, last_known_os_rel_path, '
      'last_content_hlc_ts, last_content_device_id, last_content_device_name, '
      'last_content_client_op_id, last_content_local_time, '
      'last_path_hlc_ts, last_path_device_id, last_path_client_op_id, '
      'last_delete_hlc_ts, last_delete_device_id, last_delete_client_op_id, '
      'last_delete_base_sha256, last_known_deleted, '
      'last_privacy_hlc_ts, last_privacy_device_id, last_privacy_client_op_id, '
      'migration_base_sha256, download_state, remote_mime_type, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(file_id) DO UPDATE SET '
      'last_known_sha256 = excluded.last_known_sha256, '
      'last_known_rel_path = excluded.last_known_rel_path, '
      'last_known_os_rel_path = excluded.last_known_os_rel_path, '
      'last_content_hlc_ts = excluded.last_content_hlc_ts, '
      'last_content_device_id = excluded.last_content_device_id, '
      'last_content_device_name = excluded.last_content_device_name, '
      'last_content_client_op_id = excluded.last_content_client_op_id, '
      'last_content_local_time = excluded.last_content_local_time, '
      'last_path_hlc_ts = excluded.last_path_hlc_ts, '
      'last_path_device_id = excluded.last_path_device_id, '
      'last_path_client_op_id = excluded.last_path_client_op_id, '
      'last_delete_hlc_ts = excluded.last_delete_hlc_ts, '
      'last_delete_device_id = excluded.last_delete_device_id, '
      'last_delete_client_op_id = excluded.last_delete_client_op_id, '
      'last_delete_base_sha256 = excluded.last_delete_base_sha256, '
      'last_known_deleted = excluded.last_known_deleted, '
      'last_privacy_hlc_ts = excluded.last_privacy_hlc_ts, '
      'last_privacy_device_id = excluded.last_privacy_device_id, '
      'last_privacy_client_op_id = excluded.last_privacy_client_op_id, '
      'migration_base_sha256 = COALESCE(file_sync_meta.migration_base_sha256, excluded.migration_base_sha256), '
      'download_state = excluded.download_state, '
      'remote_mime_type = COALESCE(excluded.remote_mime_type, file_sync_meta.remote_mime_type), '
      'updated_at = excluded.updated_at',
      <Object?>[
        fileId,
        lastKnownSha256,
        lastKnownRelPath,
        lastKnownOsRelPath,
        lastContentHlcTs,
        lastContentDeviceId,
        lastContentDeviceName,
        lastContentClientOpId,
        lastContentLocalTime,
        lastPathHlcTs,
        lastPathDeviceId,
        lastPathClientOpId,
        lastDeleteHlcTs,
        lastDeleteDeviceId,
        lastDeleteClientOpId,
        lastDeleteBaseSha256,
        lastKnownDeleted ? 1 : 0,
        lastPrivacyHlcTs,
        lastPrivacyDeviceId,
        lastPrivacyClientOpId,
        migrationBaseSha256,
        downloadState.wireValue,
        remoteMimeType,
        nowIso,
      ],
    );
  }

  FileSyncRowEntity _upsertRowEntityInTx(
    Database db, {
    required String entityType,
    required String entityId,
    required String? fileId,
    required SyncEntityLayer entityLayer,
    required PrivacyLevel privacyLevel,
    required String hlcTs,
    required String deviceId,
    required String clientOpId,
    required Map<String, Object?> payload,
    required String? deletedAtIso,
    required String nowIso,
  }) {
    db.execute(
      'INSERT INTO sync_row_entities '
      '(entity_type, entity_id, file_id, entity_layer, privacy_level, '
      'hlc_ts, device_id, client_op_id, payload_json, deleted_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(entity_type, entity_id) DO UPDATE SET '
      'file_id = COALESCE(excluded.file_id, sync_row_entities.file_id), '
      'entity_layer = excluded.entity_layer, '
      'privacy_level = excluded.privacy_level, '
      'hlc_ts = excluded.hlc_ts, '
      'device_id = excluded.device_id, '
      'client_op_id = excluded.client_op_id, '
      'payload_json = excluded.payload_json, '
      'deleted_at = excluded.deleted_at, '
      'updated_at = excluded.updated_at',
      <Object?>[
        entityType,
        entityId,
        fileId,
        entityLayer.wireValue,
        privacyLevel.wireValue,
        hlcTs,
        deviceId,
        clientOpId,
        jsonEncode(payload),
        deletedAtIso,
        nowIso,
      ],
    );
    return FileSyncRowEntity(
      entityType: entityType,
      entityId: entityId,
      fileId: fileId,
      entityLayer: entityLayer,
      privacyLevel: privacyLevel,
      hlcTs: hlcTs,
      deviceId: deviceId,
      clientOpId: clientOpId,
      payload: payload,
      deletedAtUtc: deletedAtIso == null
          ? null
          : DateTime.parse(deletedAtIso).toUtc(),
      updatedAtUtc: DateTime.parse(nowIso).toUtc(),
    );
  }

  _FileSyncMetaRow? _readFileSyncMeta(String fileId) {
    final rows = vault.mainDatabase.select(
      'SELECT * FROM file_sync_meta WHERE file_id = ? LIMIT 1',
      <Object?>[fileId],
    );
    if (rows.isEmpty) {
      return null;
    }
    return _FileSyncMetaRow.fromRow(rows.first);
  }

  _SyncFolderRow? _readSyncFolder(String relPath) =>
      _readSyncFolderInTx(vault.mainDatabase, relPath);

  static _SyncFolderRow? _readSyncFolderInTx(Database db, String relPath) {
    final rows = db.select(
      'SELECT * FROM sync_folders WHERE rel_path = ? LIMIT 1',
      <Object?>[relPath],
    );
    if (rows.isEmpty) {
      return null;
    }
    final r = rows.first;
    return _SyncFolderRow(
      relPath: r['rel_path'] as String,
      canonicalKey: r['canonical_key'] as String,
      localRelPath: r['local_rel_path'] as String,
      osRelPath: r['os_rel_path'] as String,
      remapReason: r['remap_reason'] as String?,
      isPrivate: (r['is_private'] as int) == 1,
    );
  }

  _CausalTriple _contentTripleOf(_FileSyncMetaRow? meta, String fileId) {
    if (meta != null && meta.lastContentHlcTs.isNotEmpty) {
      return _CausalTriple(
        meta.lastContentHlcTs,
        meta.lastContentDeviceId,
        meta.lastContentClientOpId,
      );
    }
    final rows = vault.mainDatabase.select(
      'SELECT hlc_ts, device_id, client_op_id FROM sync_oplog '
      'WHERE entity_type = ? AND entity_id = ? AND op_type = ? '
      'ORDER BY hlc_ts DESC, device_id DESC, client_op_id DESC LIMIT 1',
      <Object?>[FileSyncEntityTypes.vaultFile, fileId, FileSyncOpTypes.filePut],
    );
    if (rows.isNotEmpty) {
      return _CausalTriple(
        rows.first['hlc_ts'] as String,
        rows.first['device_id'] as String,
        rows.first['client_op_id'] as String,
      );
    }
    return _CausalTriple('', vault.deviceId, '');
  }

  _CausalTriple _pathTripleOf(_FileSyncMetaRow? meta, String fileId) {
    if (meta != null && meta.lastPathHlcTs.isNotEmpty) {
      return _CausalTriple(
        meta.lastPathHlcTs,
        meta.lastPathDeviceId,
        meta.lastPathClientOpId,
      );
    }
    return _contentTripleOf(meta, fileId);
  }

  static _CausalTriple _deleteTripleOf(_FileSyncMetaRow? meta) {
    if (meta == null) {
      return const _CausalTriple('', '', '');
    }
    return _CausalTriple(
      meta.lastDeleteHlcTs,
      meta.lastDeleteDeviceId,
      meta.lastDeleteClientOpId,
    );
  }

  static _CausalTriple _privacyTripleOf(_FileSyncMetaRow? meta) {
    if (meta == null) {
      return const _CausalTriple('', '', '');
    }
    return _CausalTriple(
      meta.lastPrivacyHlcTs,
      meta.lastPrivacyDeviceId,
      meta.lastPrivacyClientOpId,
    );
  }

  String _resolveOpDeviceName(SyncOpEnvelope op) {
    final explicit = op.deviceName?.trim();
    if (explicit != null && explicit.isNotEmpty) {
      return explicit;
    }
    return _lookupDeviceName(op.deviceId);
  }

  String _lookupDeviceName(String deviceId) {
    if (deviceId == vault.deviceId) {
      return vault.deviceName;
    }
    final rows = vault.mainDatabase.select(
      'SELECT device_name FROM sync_devices WHERE device_id = ? LIMIT 1',
      <Object?>[deviceId],
    );
    if (rows.isNotEmpty) {
      final name = (rows.first['device_name'] as String).trim();
      if (name.isNotEmpty) {
        return name;
      }
    }
    return _shortDeviceLabel(deviceId);
  }

  SyncOpEnvelope _oplogRowToEnvelope(Row row) {
    final deviceId = row['device_id'] as String;
    final knownName = row.keys.contains('known_device_name')
        ? row['known_device_name'] as String?
        : null;
    final deviceName = deviceId == vault.deviceId
        ? vault.deviceName
        : (knownName != null && knownName.trim().isNotEmpty
              ? knownName.trim()
              : null);
    final decoded = jsonDecode(row['payload_json'] as String);
    final payload = decoded is Map
        ? decoded.map((k, v) => MapEntry<String, Object?>(k.toString(), v))
        : const <String, Object?>{};
    return SyncOpEnvelope(
      seqId: row['seq_id'] as int,
      deviceId: deviceId,
      deviceName: deviceName,
      clientOpId: row['client_op_id'] as String,
      hlcTs: row['hlc_ts'] as String,
      baseRevision: row['base_revision'] as int,
      entityLayer:
          SyncEntityLayer.tryParse(row['entity_layer'] as String?) ??
          SyncEntityLayer.raw,
      entityType: row['entity_type'] as String,
      entityId: row['entity_id'] as String,
      opType: row['op_type'] as String,
      opOrigin: row['op_origin'] as String,
      privacyLevel:
          PrivacyLevel.tryParse(row['privacy_level'] as String?) ??
          PrivacyLevel.normal,
      payload: payload,
      createdAtUtc: DateTime.parse(row['created_at'] as String).toUtc(),
    );
  }

  static ({PrivacyLevel level, FilePrivacySource? source}) _mergePrivacyLatch({
    required PrivacyLevel localLevel,
    required FilePrivacySource? localSource,
    required PrivacyLevel incomingLevel,
    required FilePrivacySource? incomingSource,
  }) {
    if (localLevel == PrivacyLevel.private ||
        incomingLevel == PrivacyLevel.private) {
      final preferredSource =
          (incomingLevel == PrivacyLevel.private ? incomingSource : null) ??
          (localLevel == PrivacyLevel.private ? localSource : null) ??
          FilePrivacySource.sticky;
      return (level: PrivacyLevel.private, source: preferredSource);
    }
    return (level: PrivacyLevel.normal, source: null);
  }

  static bool _isDeleteOp(SyncOpEnvelope op) =>
      op.opType == FileSyncOpTypes.fileDelete ||
      op.opType == FileSyncOpTypes.folderDelete;

  static int _compareTriples(_CausalTriple a, _CausalTriple b) {
    final hlc = a.hlcTs.compareTo(b.hlcTs);
    if (hlc != 0) return hlc;
    final dev = a.deviceId.compareTo(b.deviceId);
    if (dev != 0) return dev;
    return a.clientOpId.compareTo(b.clientOpId);
  }

  static _CausalTriple _maxTriple(_CausalTriple a, _CausalTriple b) =>
      _compareTriples(a, b) >= 0 ? a : b;

  void _validateRemoteOpEnvelope(SyncOpEnvelope op) {
    if (op.entityLayer == SyncEntityLayer.ai) {
      return;
    }
    switch (op.opType) {
      case FileSyncOpTypes.filePut:
        final rawRel = op.payload['rel_path'] as String?;
        if (rawRel != null && rawRel.isNotEmpty) {
          FileSyncPathMapper.validateLogicalRelPath(rawRel);
        }
      case FileSyncOpTypes.fileMove:
        final rawNew = op.payload['new_rel_path'] as String?;
        final rawOld = op.payload['old_rel_path'] as String?;
        if (rawNew != null && rawNew.isNotEmpty) {
          FileSyncPathMapper.validateLogicalRelPath(rawNew);
        }
        if (rawOld != null && rawOld.isNotEmpty) {
          FileSyncPathMapper.validateLogicalRelPath(rawOld);
        }
      case FileSyncOpTypes.folderCreate:
      case FileSyncOpTypes.folderDelete:
        final rawRel = op.payload['rel_path'] as String? ?? op.entityId;
        if (rawRel.isNotEmpty) {
          FileSyncPathMapper.validateLogicalRelPath(rawRel);
        }
      case FileSyncOpTypes.folderMove:
        final rawOld = op.payload['old_rel_path'] as String?;
        final rawNew = op.payload['new_rel_path'] as String?;
        if (rawOld != null && rawOld.isNotEmpty) {
          FileSyncPathMapper.validateLogicalRelPath(rawOld);
        }
        if (rawNew != null && rawNew.isNotEmpty) {
          FileSyncPathMapper.validateLogicalRelPath(rawNew);
        }
    }
  }

  bool _recordRemoteOpInOplog(
    SyncOpEnvelope op,
  ) => vault.writeTransaction<bool>((db) {
    final dup = db.select(
      'SELECT seq_id FROM sync_oplog WHERE device_id = ? AND client_op_id = ? LIMIT 1',
      <Object?>[op.deviceId, op.clientOpId],
    );
    if (dup.isNotEmpty) {
      return false;
    }
    db.execute(
      'INSERT INTO sync_oplog '
      '(device_id, client_op_id, hlc_ts, base_revision, entity_layer, entity_type, '
      'entity_id, op_type, op_origin, privacy_level, payload_json, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        op.deviceId,
        op.clientOpId,
        op.hlcTs,
        op.baseRevision,
        op.entityLayer.wireValue,
        op.entityType,
        op.entityId,
        op.opType,
        op.opOrigin,
        op.privacyLevel.wireValue,
        op.payloadJson,
        op.createdAtUtc.toUtc().toIso8601String(),
      ],
    );
    return true;
  });

  static ({Set<int> supersededIndices, Map<int, String?> effectiveBaseByIndex})
  _analyzeSupersededPutChains(List<SyncOpEnvelope> ops) {
    final supersededIndices = <int>{};
    final effectiveBaseByIndex = <int, String?>{};
    for (var i = 0; i < ops.length; i++) {
      final op = ops[i];
      if (op.entityType != FileSyncEntityTypes.vaultFile ||
          op.opType != FileSyncOpTypes.filePut) {
        continue;
      }
      final sha = op.payload['sha256'] as String?;
      if (sha == null || sha.isEmpty) {
        continue;
      }
      final origBase = effectiveBaseByIndex.containsKey(i)
          ? effectiveBaseByIndex[i]
          : _nonEmptyString(op.payload['base_sha256']);
      for (var j = i + 1; j < ops.length; j++) {
        final next = ops[j];
        if (next.deviceId == op.deviceId &&
            next.entityType == FileSyncEntityTypes.vaultFile &&
            next.entityId == op.entityId &&
            next.opType == FileSyncOpTypes.filePut &&
            _nonEmptyString(next.payload['base_sha256']) == sha) {
          supersededIndices.add(i);
          effectiveBaseByIndex[j] = origBase;
          break;
        }
      }
    }
    return (
      supersededIndices: supersededIndices,
      effectiveBaseByIndex: effectiveBaseByIndex,
    );
  }

  static bool _isSupersededByDeleteInBatch(
    List<SyncOpEnvelope> sortedOps,
    int putIndex,
    String putSha,
  ) {
    final putOp = sortedOps[putIndex];
    final putTriple = _CausalTriple(
      putOp.hlcTs,
      putOp.deviceId,
      putOp.clientOpId,
    );
    for (var j = putIndex + 1; j < sortedOps.length; j++) {
      final later = sortedOps[j];
      if (later.entityType == FileSyncEntityTypes.vaultFile &&
          later.entityId == putOp.entityId &&
          later.opType == FileSyncOpTypes.fileDelete) {
        final laterBase = _nonEmptyString(later.payload['base_sha256']);
        final laterTriple = _CausalTriple(
          later.hlcTs,
          later.deviceId,
          later.clientOpId,
        );
        if (_compareTriples(laterTriple, putTriple) > 0 &&
            (laterBase == null || laterBase == putSha)) {
          return true;
        }
      }
    }
    return false;
  }

  Set<int> _readTransportSentSeqs(String transportId, {required int afterSeq}) {
    final rows = vault.mainDatabase.select(
      'SELECT seq_id FROM sync_transport_sent '
      'WHERE transport_id = ? AND seq_id > ?',
      <Object?>[transportId, afterSeq],
    );
    return rows.map((r) => r['seq_id'] as int).toSet();
  }

  void _syncTransportSentSeqs(
    String transportId, {
    required List<int> addSeqs,
    required List<int> pruneSeqs,
  }) {
    if (addSeqs.isEmpty && pruneSeqs.isEmpty) {
      return;
    }
    vault.writeTransaction<void>((db) {
      if (addSeqs.isNotEmpty) {
        final insertStmt = db.prepare(
          'INSERT INTO sync_transport_sent (transport_id, seq_id) '
          'VALUES (?, ?) ON CONFLICT(transport_id, seq_id) DO NOTHING',
        );
        try {
          for (final seq in addSeqs) {
            insertStmt.execute(<Object?>[transportId, seq]);
          }
        } finally {
          insertStmt.close();
        }
      }
      if (pruneSeqs.isNotEmpty) {
        final deleteStmt = db.prepare(
          'DELETE FROM sync_transport_sent WHERE transport_id = ? AND seq_id = ?',
        );
        try {
          for (final seq in pruneSeqs) {
            deleteStmt.execute(<Object?>[transportId, seq]);
          }
        } finally {
          deleteStmt.close();
        }
      }
    });
  }

  List<String> _readObservedPrivateOpIds(Database db, String fileId) {
    final rows = db.select(
      'SELECT client_op_id FROM sync_oplog '
      'WHERE entity_id = ? '
      "AND entity_type IN ('vault_file', 'file_privacy') "
      "AND op_type != 'privacy.downgrade' "
      "AND privacy_level = 'private' "
      'ORDER BY seq_id ASC',
      <Object?>[fileId],
    );
    return rows.map((r) => r['client_op_id'] as String).toList(growable: false);
  }

  void _recordClearedPrivateOpIdsInTx(
    Database db,
    String fileId,
    List<String> opIds,
  ) {
    if (opIds.isEmpty) {
      return;
    }
    final stmt = db.prepare(
      'INSERT INTO file_privacy_clears (file_id, cleared_op_id) '
      'VALUES (?, ?) ON CONFLICT(file_id, cleared_op_id) DO NOTHING',
    );
    try {
      for (final opId in opIds) {
        if (opId.isNotEmpty) {
          stmt.execute(<Object?>[fileId, opId]);
        }
      }
    } finally {
      stmt.close();
    }
  }

  /// Unified deterministic OR-Set privacy merge (`INV-03`, `INV-05`).
  ///
  /// - Intrinsic folder (`.blink-private`) or `#private` tag always wins.
  /// - If no explicit `privacy.downgrade` has ever been recorded for [fileId],
  ///   privacy monotonically latches to `private`.
  /// - Once one or more `privacy.downgrade` ops exist for [fileId], the file
  ///   remains `private` iff ANY private op (already in `sync_oplog` OR
  ///   [pendingOp]) is NOT present in `file_privacy_clears`, guaranteeing
  ///   order-independent, clock-skew-proof convergence across peers where
  ///   concurrent private edits ALWAYS beat an unobserved downgrade.
  ({PrivacyLevel level, FilePrivacySource? source})
  _computeEffectivePrivacyInTx(
    Database db, {
    required String fileId,
    required String relPath,
    required bool diskHasPrivateTag,
    required PrivacyLevel existingLevel,
    required FilePrivacySource? existingSource,
    required PrivacyLevel incomingLevel,
    required FilePrivacySource? incomingSource,
    SyncOpEnvelope? pendingOp,
  }) {
    if (_isPathInPrivateFolder(relPath)) {
      return (level: PrivacyLevel.private, source: FilePrivacySource.folder);
    }
    if (diskHasPrivateTag) {
      return (level: PrivacyLevel.private, source: FilePrivacySource.tag);
    }

    final isPendingDowngrade =
        pendingOp != null &&
        pendingOp.opType == FileSyncOpTypes.privacyDowngrade &&
        pendingOp.payload['explicit_user_action'] == true;
    final hasAnyDowngrade =
        isPendingDowngrade ||
        db.select(
          'SELECT 1 FROM sync_oplog WHERE entity_id = ? AND op_type = ? LIMIT 1',
          <Object?>[fileId, FileSyncOpTypes.privacyDowngrade],
        ).isNotEmpty;

    if (!hasAnyDowngrade) {
      return _mergePrivacyLatch(
        localLevel: existingLevel,
        localSource: existingSource,
        incomingLevel: incomingLevel,
        incomingSource: incomingSource,
      );
    }

    var hasUnclearedPrivateOp = db.select(
      'SELECT 1 FROM sync_oplog o '
      'WHERE o.entity_id = ? '
      "AND o.entity_type IN ('vault_file', 'file_privacy') "
      "AND o.op_type != 'privacy.downgrade' "
      "AND o.privacy_level = 'private' "
      'AND NOT EXISTS ('
      '  SELECT 1 FROM file_privacy_clears c '
      '  WHERE c.file_id = o.entity_id AND c.cleared_op_id = o.client_op_id'
      ') LIMIT 1',
      <Object?>[fileId],
    ).isNotEmpty;

    if (!hasUnclearedPrivateOp &&
        pendingOp != null &&
        pendingOp.opType != FileSyncOpTypes.privacyDowngrade &&
        (pendingOp.privacyLevel == PrivacyLevel.private ||
            incomingLevel == PrivacyLevel.private)) {
      final isCleared = db.select(
        'SELECT 1 FROM file_privacy_clears '
        'WHERE file_id = ? AND cleared_op_id = ? LIMIT 1',
        <Object?>[fileId, pendingOp.clientOpId],
      ).isNotEmpty;
      if (!isCleared) {
        hasUnclearedPrivateOp = true;
      }
    }

    if (hasUnclearedPrivateOp) {
      final preferredSource =
          (incomingLevel == PrivacyLevel.private ? incomingSource : null) ??
          (existingLevel == PrivacyLevel.private ? existingSource : null) ??
          FilePrivacySource.sticky;
      return (level: PrivacyLevel.private, source: preferredSource);
    }
    return (level: PrivacyLevel.normal, source: null);
  }

  bool _bytesHavePrivateTag(VaultFileKind kind, Uint8List? bytes) {
    if (kind != VaultFileKind.markdown || bytes == null) {
      return false;
    }
    return _bfm.parse(utf8.decode(bytes, allowMalformed: true)).hasPrivateToken;
  }

  bool _diskFileHasPrivateTag(VaultFileRecord record) {
    if (record.kind != VaultFileKind.markdown) {
      return false;
    }
    final diskFile = vault.layout.fileOf(record.osRelPath);
    if (!diskFile.existsSync()) {
      return false;
    }
    return _bfm
        .parse(utf8.decode(diskFile.readAsBytesSync(), allowMalformed: true))
        .hasPrivateToken;
  }

  Future<void> _removeStaleDiskCopyForPlaceholder(String osRelPath) async {
    final diskFile = vault.layout.fileOf(osRelPath);
    if (await diskFile.exists()) {
      vault.echo.expectAbsent(osRelPath);
      await diskFile.delete();
    }
  }

  static String? _nonEmptyString(Object? value) {
    if (value is String && value.isNotEmpty) {
      return value;
    }
    return null;
  }

  static String _conflictPreviewText(
    Uint8List? bytes, {
    required VaultFileKind kind,
    required String sha256,
    required int byteSize,
  }) {
    if (bytes != null && kind.isTextual) {
      return utf8.decode(bytes, allowMalformed: true);
    }
    return '[${kind.wireValue} · $byteSize bytes · sha256:${sha256.substring(0, 12)}]';
  }

  static String _inferMimeType(String relPath) {
    switch (vaultFileExtension(relPath)) {
      case 'md':
      case 'markdown':
        return 'text/markdown';
      case 'txt':
        return 'text/plain';
      case 'png':
        return 'image/png';
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'gif':
        return 'image/gif';
      case 'webp':
        return 'image/webp';
      case 'svg':
        return 'image/svg+xml';
      case 'pdf':
        return 'application/pdf';
      case 'epub':
        return 'application/epub+zip';
      case 'mp4':
      case 'm4v':
        return 'video/mp4';
      case 'mov':
        return 'video/quicktime';
      case 'webm':
        return 'video/webm';
      case 'mp3':
        return 'audio/mpeg';
      case 'm4a':
        return 'audio/mp4';
      case 'wav':
        return 'audio/wav';
      default:
        return 'application/octet-stream';
    }
  }

  static SyncOpEnvelope _withSeqId(SyncOpEnvelope op, int seqId) =>
      SyncOpEnvelope(
        seqId: seqId,
        deviceId: op.deviceId,
        deviceName: op.deviceName,
        clientOpId: op.clientOpId,
        hlcTs: op.hlcTs,
        baseRevision: op.baseRevision,
        entityLayer: op.entityLayer,
        entityType: op.entityType,
        entityId: op.entityId,
        opType: op.opType,
        opOrigin: op.opOrigin,
        privacyLevel: op.privacyLevel,
        payload: op.payload,
        createdAtUtc: op.createdAtUtc,
      );

  static String _shortDeviceLabel(String deviceId) =>
      deviceId.length <= 8 ? deviceId : deviceId.substring(0, 8);

  static bool _constantTimeEqualsAscii(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  static SyncDeviceRecord _rowToDevice(Row row) => SyncDeviceRecord(
    deviceId: row['device_id'] as String,
    deviceName: row['device_name'] as String,
    tokenSha256: row['token_sha256'] as String,
    revokedAtUtc: row['revoked_at'] is String
        ? DateTime.parse(row['revoked_at'] as String).toUtc()
        : null,
    lastSeenAtUtc: row['last_seen_at'] is String
        ? DateTime.parse(row['last_seen_at'] as String).toUtc()
        : null,
    createdAtUtc: DateTime.parse(row['created_at'] as String).toUtc(),
  );

  static SyncConflict _rowToConflict(Row row) => SyncConflict(
    id: row['id'] as String,
    entityType: row['entity_type'] as String,
    entityId: row['entity_id'] as String,
    localCopyId: row['local_copy_id'] as String,
    remoteDeviceId: row['remote_device_id'] as String,
    remoteDeviceName: (row['remote_device_name'] as String?) ?? '',
    remoteHlcTs: row['remote_hlc_ts'] as String,
    localBodyMd: row['local_body_md'] as String,
    remoteBodyMd: row['remote_body_md'] as String,
    status:
        SyncConflictStatus.tryParse(row['status'] as String?) ??
        SyncConflictStatus.open,
    resolution: row['resolution'] as String?,
    createdAtUtc: DateTime.parse(row['created_at'] as String).toUtc(),
    resolvedAtUtc: row['resolved_at'] is String
        ? DateTime.parse(row['resolved_at'] as String).toUtc()
        : null,
  );

  static FileSyncNotice _rowToNotice(Row row) {
    final decoded = jsonDecode(row['detail_json'] as String);
    final detail = decoded is Map
        ? decoded.map((k, v) => MapEntry<String, Object?>(k.toString(), v))
        : const <String, Object?>{};
    return FileSyncNotice(
      id: row['id'] as String,
      kind: row['kind'] as String,
      fileId: row['file_id'] as String?,
      relPath: row['rel_path'] as String?,
      localRelPath: row['local_rel_path'] as String?,
      message: row['message'] as String,
      detail: detail,
      acknowledged: (row['acknowledged'] as int) == 1,
      createdAtUtc: DateTime.parse(row['created_at'] as String).toUtc(),
    );
  }

  static FileSyncRowEntity _rowToRowEntity(Row row) {
    final decoded = jsonDecode(row['payload_json'] as String);
    final payload = decoded is Map
        ? decoded.map((k, v) => MapEntry<String, Object?>(k.toString(), v))
        : const <String, Object?>{};
    return FileSyncRowEntity(
      entityType: row['entity_type'] as String,
      entityId: row['entity_id'] as String,
      fileId: row['file_id'] as String?,
      entityLayer:
          SyncEntityLayer.tryParse(row['entity_layer'] as String?) ??
          SyncEntityLayer.raw,
      privacyLevel:
          PrivacyLevel.tryParse(row['privacy_level'] as String?) ??
          PrivacyLevel.normal,
      hlcTs: row['hlc_ts'] as String,
      deviceId: row['device_id'] as String,
      clientOpId: row['client_op_id'] as String,
      payload: payload,
      deletedAtUtc: row['deleted_at'] is String
          ? DateTime.parse(row['deleted_at'] as String).toUtc()
          : null,
      updatedAtUtc: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }
}

final class _CausalTriple {
  const _CausalTriple(this.hlcTs, this.deviceId, this.clientOpId);

  final String hlcTs;
  final String deviceId;
  final String clientOpId;
}

final class _ApplyOpOutcome {
  const _ApplyOpOutcome({
    this.conflictCreated = false,
    this.placeholderCreated = false,
    this.noticesCreated = 0,
    this.missingSha256,
    this.skippedIgnored = false,
    this.skippedOversized = false,
  });

  final bool conflictCreated;
  final bool placeholderCreated;
  final int noticesCreated;
  final String? missingSha256;
  final bool skippedIgnored;
  final bool skippedOversized;
}

final class _FileSyncMetaRow {
  const _FileSyncMetaRow({
    required this.fileId,
    required this.lastKnownSha256,
    required this.lastKnownRelPath,
    required this.lastKnownOsRelPath,
    required this.lastContentHlcTs,
    required this.lastContentDeviceId,
    required this.lastContentDeviceName,
    required this.lastContentClientOpId,
    required this.lastContentLocalTime,
    required this.lastPathHlcTs,
    required this.lastPathDeviceId,
    required this.lastPathClientOpId,
    required this.lastDeleteHlcTs,
    required this.lastDeleteDeviceId,
    required this.lastDeleteClientOpId,
    required this.lastDeleteBaseSha256,
    required this.lastKnownDeleted,
    required this.lastPrivacyHlcTs,
    required this.lastPrivacyDeviceId,
    required this.lastPrivacyClientOpId,
    required this.migrationBaseSha256,
    required this.downloadState,
    required this.remoteMimeType,
  });

  factory _FileSyncMetaRow.fromRow(Row row) => _FileSyncMetaRow(
    fileId: row['file_id'] as String,
    lastKnownSha256: row['last_known_sha256'] as String?,
    lastKnownRelPath: row['last_known_rel_path'] as String?,
    lastKnownOsRelPath: row['last_known_os_rel_path'] as String?,
    lastContentHlcTs: row['last_content_hlc_ts'] as String,
    lastContentDeviceId: row['last_content_device_id'] as String,
    lastContentDeviceName: row['last_content_device_name'] as String,
    lastContentClientOpId: row['last_content_client_op_id'] as String,
    lastContentLocalTime: row['last_content_local_time'] as String?,
    lastPathHlcTs: row['last_path_hlc_ts'] as String,
    lastPathDeviceId: row['last_path_device_id'] as String,
    lastPathClientOpId: row['last_path_client_op_id'] as String,
    lastDeleteHlcTs: row['last_delete_hlc_ts'] as String,
    lastDeleteDeviceId: row['last_delete_device_id'] as String,
    lastDeleteClientOpId: row['last_delete_client_op_id'] as String,
    lastDeleteBaseSha256: row['last_delete_base_sha256'] as String?,
    lastKnownDeleted: (row['last_known_deleted'] as int? ?? 0) == 1,
    lastPrivacyHlcTs: row['last_privacy_hlc_ts'] as String,
    lastPrivacyDeviceId: row['last_privacy_device_id'] as String,
    lastPrivacyClientOpId: row['last_privacy_client_op_id'] as String,
    migrationBaseSha256: row['migration_base_sha256'] as String?,
    downloadState:
        FileDownloadState.tryParse(row['download_state'] as String?) ??
        FileDownloadState.downloaded,
    remoteMimeType: row['remote_mime_type'] as String?,
  );

  final String fileId;
  final String? lastKnownSha256;
  final String? lastKnownRelPath;
  final String? lastKnownOsRelPath;
  final String lastContentHlcTs;
  final String lastContentDeviceId;
  final String lastContentDeviceName;
  final String lastContentClientOpId;
  final String? lastContentLocalTime;
  final String lastPathHlcTs;
  final String lastPathDeviceId;
  final String lastPathClientOpId;
  final String lastDeleteHlcTs;
  final String lastDeleteDeviceId;
  final String lastDeleteClientOpId;
  final String? lastDeleteBaseSha256;
  final bool lastKnownDeleted;
  final String lastPrivacyHlcTs;
  final String lastPrivacyDeviceId;
  final String lastPrivacyClientOpId;
  final String? migrationBaseSha256;
  final FileDownloadState downloadState;
  final String? remoteMimeType;
}

final class _SyncFolderRow {
  const _SyncFolderRow({
    required this.relPath,
    required this.canonicalKey,
    required this.localRelPath,
    required this.osRelPath,
    required this.remapReason,
    required this.isPrivate,
  });

  final String relPath;
  final String canonicalKey;
  final String localRelPath;
  final String osRelPath;
  final String? remapReason;
  final bool isPrivate;
}
