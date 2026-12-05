import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../bfm/bfm_engine.dart';
import '../files/file_hashing.dart';
import '../files/file_vault.dart';
import '../files/file_vault_derivation_models.dart';
import '../files/file_vault_models.dart';
import '../files/path_rules.dart' as rules;
import '../models/blink_models.dart';
import '../storage/blob_store.dart';
import '../sync/file_sync_engine.dart';
import '../sync/file_sync_models.dart';
import '../sync/file_sync_path_mapper.dart';
import '../sync/sync_models.dart';
import '../utils/atomic_io.dart';
import 'migration_mapper.dart';
import 'migration_models.dart';

/// Converts unsynced format 1 `outbox_ops` on a follower device that was
/// offline during another device's format 1 -> format 2 migration into format 2
/// file-level operations (`file.put`, `file.delete`, `task_plan`, or sibling
/// conflict copies) without discarding a single offline edit
/// (`docs/design/file-vault.md` §10, `SPK-FV-05` §6.6).
final class LegacyOutboxConverter {
  const LegacyOutboxConverter();

  static const BfmEngine _bfm = BfmEngine();

  /// Reads pending format 1 `outbox_ops` directly from a format 1 snapshot
  /// SQLite [legacyDb] and converts them against [targetVault] +
  /// [targetSyncEngine].
  Future<LegacyOutboxConversionResult> convertFromLegacyDatabase({
    required Database legacyDb,
    Directory? legacyBlobsDir,
    required FileVault targetVault,
    required FileSyncEngine targetSyncEngine,
    FileVaultFolderSettings folders = const FileVaultFolderSettings(),
    int? tzOffsetMinutes,
    String? offlineDeviceName,
  }) async {
    final ops = readPendingFormat1OutboxOps(legacyDb);
    final blobMimeBySha = <String, String>{};
    final tables = legacyDb
        .select("SELECT name FROM sqlite_master WHERE type = 'table'")
        .map((r) => r['name'] as String)
        .toSet();
    if (tables.contains('media_blobs')) {
      for (final row in legacyDb.select(
        'SELECT sha256, mime_type FROM media_blobs',
      )) {
        blobMimeBySha[(row['sha256'] as String).toLowerCase()] =
            row['mime_type'] as String;
      }
    }
    return convertOps(
      pendingLegacyOps: ops,
      legacyBlobsDir: legacyBlobsDir,
      legacyBlobMimeBySha: blobMimeBySha,
      targetVault: targetVault,
      targetSyncEngine: targetSyncEngine,
      folders: folders,
      tzOffsetMinutes: tzOffsetMinutes,
      offlineDeviceName: offlineDeviceName,
    );
  }

  /// Extracts all pending format 1 `outbox_ops` in causal order (tolerating
  /// Schema v1 where `base_revision`/`op_origin` columns may not exist).
  static List<SyncOpEnvelope> readPendingFormat1OutboxOps(Database legacyDb) {
    final tables = legacyDb
        .select("SELECT name FROM sqlite_master WHERE type = 'table'")
        .map((r) => r['name'] as String)
        .toSet();
    if (!tables.contains('outbox_ops')) {
      return const <SyncOpEnvelope>[];
    }
    final cols = legacyDb
        .select('PRAGMA table_info(outbox_ops);')
        .map((r) => r['name'] as String)
        .toSet();
    final hasBaseRev = cols.contains('base_revision');
    final hasOrigin = cols.contains('op_origin');

    final rows = legacyDb.select(
      'SELECT client_op_id, device_id, hlc_ts, '
      '${hasBaseRev ? 'base_revision' : '0 AS base_revision'}, '
      'entity_layer, entity_type, entity_id, op_type, '
      "${hasOrigin ? 'op_origin' : "'app_ui' AS op_origin"}, "
      'privacy_level, payload_json, created_at '
      "FROM outbox_ops WHERE status = 'pending' "
      'ORDER BY hlc_ts ASC, created_at ASC, client_op_id ASC',
    );
    final result = <SyncOpEnvelope>[];
    for (final row in rows) {
      final rawPayload = jsonDecode(row['payload_json'] as String);
      if (rawPayload is! Map) {
        continue;
      }
      result.add(
        SyncOpEnvelope(
          deviceId: row['device_id'] as String,
          clientOpId: row['client_op_id'] as String,
          hlcTs: row['hlc_ts'] as String,
          baseRevision: (row['base_revision'] as int?) ?? 0,
          entityLayer:
              SyncEntityLayer.tryParse(row['entity_layer'] as String?) ??
              SyncEntityLayer.raw,
          entityType: row['entity_type'] as String,
          entityId: row['entity_id'] as String,
          opType: row['op_type'] as String,
          opOrigin: (row['op_origin'] as String?) ?? 'app_ui',
          privacyLevel:
              PrivacyLevel.tryParse(row['privacy_level'] as String?) ??
              PrivacyLevel.normal,
          payload: rawPayload.cast<String, Object?>(),
          createdAtUtc: DateTime.parse(row['created_at'] as String).toUtc(),
        ),
      );
    }
    return result;
  }

  /// Converts a list of pending format 1 [SyncOpEnvelope]s into format 2 file
  /// writes + sync ops on [targetVault] / [targetSyncEngine].
  Future<LegacyOutboxConversionResult> convertOps({
    required List<SyncOpEnvelope> pendingLegacyOps,
    Directory? legacyBlobsDir,
    Map<String, String> legacyBlobMimeBySha = const <String, String>{},
    required FileVault targetVault,
    required FileSyncEngine targetSyncEngine,
    FileVaultFolderSettings folders = const FileVaultFolderSettings(),
    int? tzOffsetMinutes,
    String? offlineDeviceName,
  }) async {
    final ordered = List<SyncOpEnvelope>.of(pendingLegacyOps)
      ..sort(SyncOpEnvelope.compareCausalOrder);
    final effectiveTz =
        tzOffsetMinutes ?? DateTime.now().timeZoneOffset.inMinutes;
    final effectiveDeviceName = (offlineDeviceName?.trim().isNotEmpty ?? false)
        ? offlineDeviceName!.trim()
        : targetVault.deviceName;

    final converted = <ConvertedLegacyOp>[];
    var filePuts = 0;
    var fileDeletes = 0;
    var taskPlans = 0;
    var conflictsCreated = 0;
    var skipped = 0;

    // Track current active paths + legacy entry -> relPath mapping for link rewrites,
    // blob SHA -> (relPath, fileId) for privacy upgrade (`INV-03`), and in-session
    // expected SHA per `legacy_entry_id` so sequential offline ops from the same
    // device advance cleanly without self-conflict or self-swallowed deletes.
    final activeEntryRelByLegacyId = <String, String>{};
    final blobRelBySha = <String, String>{};
    final blobFileIdBySha = <String, String>{};
    final takenKeys = <String>{};
    final sessionExpectedShaByLegacyId = <String, String>{};
    for (final rec in targetVault.index.activeUnder('')) {
      takenKeys.add(rec.canonicalKey);
      if (rec.legacyEntryId != null && rec.legacyEntryId!.isNotEmpty) {
        activeEntryRelByLegacyId[rec.legacyEntryId!] = rec.relPath;
      }
      if (!rec.kind.isTextual && rec.contentSha256 != null) {
        final sha = rec.contentSha256!.toLowerCase();
        blobRelBySha[sha] = rec.relPath;
        blobFileIdBySha[sha] = rec.fileId;
      }
    }

    for (final op in ordered) {
      if (op.entityType == 'raw_entry') {
        final res = await _convertRawEntryOp(
          op: op,
          legacyBlobsDir: legacyBlobsDir,
          legacyBlobMimeBySha: legacyBlobMimeBySha,
          targetVault: targetVault,
          targetSyncEngine: targetSyncEngine,
          folders: folders,
          tzOffsetMinutes: effectiveTz,
          offlineDeviceName: effectiveDeviceName,
          takenKeys: takenKeys,
          activeEntryRelByLegacyId: activeEntryRelByLegacyId,
          blobRelBySha: blobRelBySha,
          blobFileIdBySha: blobFileIdBySha,
          sessionExpectedShaByLegacyId: sessionExpectedShaByLegacyId,
        );
        converted.add(res.item);
        filePuts += res.filePuts;
        fileDeletes += res.fileDeletes;
        conflictsCreated += res.conflictsCreated;
        if (res.skipped) {
          skipped++;
        }
      } else if (op.entityType == 'raw_task') {
        final res = await _convertRawTaskOp(
          op: op,
          targetVault: targetVault,
          targetSyncEngine: targetSyncEngine,
        );
        converted.add(res.item);
        if (res.emittedTaskPlan) {
          taskPlans++;
        } else {
          skipped++;
        }
      } else {
        skipped++;
        converted.add(
          ConvertedLegacyOp(
            legacyClientOpId: op.clientOpId,
            legacyEntityType: op.entityType,
            legacyEntityId: op.entityId,
            legacyOpType: op.opType,
            outcome: 'skipped_unsupported',
          ),
        );
      }
    }

    return LegacyOutboxConversionResult(
      convertedOps: converted,
      emittedFilePutCount: filePuts,
      emittedFileDeleteCount: fileDeletes,
      emittedTaskPlanCount: taskPlans,
      conflictsCreated: conflictsCreated,
      skippedCount: skipped,
    );
  }

  Future<
    ({
      ConvertedLegacyOp item,
      int filePuts,
      int fileDeletes,
      int conflictsCreated,
      bool skipped,
    })
  >
  _convertRawEntryOp({
    required SyncOpEnvelope op,
    required Directory? legacyBlobsDir,
    required Map<String, String> legacyBlobMimeBySha,
    required FileVault targetVault,
    required FileSyncEngine targetSyncEngine,
    required FileVaultFolderSettings folders,
    required int tzOffsetMinutes,
    required String offlineDeviceName,
    required Set<String> takenKeys,
    required Map<String, String> activeEntryRelByLegacyId,
    required Map<String, String> blobRelBySha,
    required Map<String, String> blobFileIdBySha,
    required Map<String, String> sessionExpectedShaByLegacyId,
  }) async {
    final entryId = op.entityId;
    final match = targetSyncEngine.findByLegacyEntryId(entryId);
    final opType = op.opType;

    // 1. Delete op: edit-beats-delete (`docs/design/file-vault.md` §9, `SPK-FV-05` §6.6).
    if (opType == 'soft_delete' || opType == 'delete') {
      if (match == null || match.file.isDeleted) {
        return (
          item: ConvertedLegacyOp(
            legacyClientOpId: op.clientOpId,
            legacyEntityType: op.entityType,
            legacyEntityId: entryId,
            legacyOpType: opType,
            outcome: 'noop_unchanged',
            targetFileId: match?.file.fileId,
            targetRelPath: match?.file.relPath,
          ),
          filePuts: 0,
          fileDeletes: 0,
          conflictsCreated: 0,
          skipped: true,
        );
      }
      final diskFile = targetVault.layout.fileOf(match.file.osRelPath);
      final currentSha = await diskFile.exists()
          ? sha256OfFileSync(diskFile)
          : match.file.contentSha256;
      final expectedBaseSha =
          sessionExpectedShaByLegacyId[entryId] ?? match.migrationBaseSha256;
      if (expectedBaseSha == null ||
          (currentSha != null && currentSha != expectedBaseSha)) {
        // Unknown baseline or remote/target file was edited after migration ->
        // edit beats delete!
        return (
          item: ConvertedLegacyOp(
            legacyClientOpId: op.clientOpId,
            legacyEntityType: op.entityType,
            legacyEntityId: entryId,
            legacyOpType: opType,
            outcome: 'delete_skipped_edit_won',
            targetFileId: match.file.fileId,
            targetRelPath: match.file.relPath,
          ),
          filePuts: 0,
          fileDeletes: 0,
          conflictsCreated: 0,
          skipped: false,
        );
      }
      final delOp = await targetSyncEngine.deleteAndRecordFile(
        match.file.fileId,
        opOrigin: 'migration',
      );
      sessionExpectedShaByLegacyId.remove(entryId);
      activeEntryRelByLegacyId.remove(entryId);
      takenKeys.remove(match.file.canonicalKey);
      return (
        item: ConvertedLegacyOp(
          legacyClientOpId: op.clientOpId,
          legacyEntityType: op.entityType,
          legacyEntityId: entryId,
          legacyOpType: opType,
          outcome: 'deleted',
          targetFileId: match.file.fileId,
          targetRelPath: match.file.relPath,
          emittedOp: delOp,
        ),
        filePuts: 0,
        fileDeletes: 1,
        conflictsCreated: 0,
        skipped: false,
      );
    }

    // 2. Create / update / restore op.
    final payload = op.payload;
    final rawBodyMd = (payload['body_md'] as String?) ?? '';
    final entryKind =
        EntryKind.tryParse(payload['entry_kind'] as String?) ?? EntryKind.blink;
    final audioSha = (payload['audio_blob_sha256'] as String?)?.toLowerCase();
    final rawImages = payload['image_blob_sha256s'];
    final imageShas = <String>[
      if (rawImages is List)
        for (final item in rawImages)
          if (item is String && isValidBlobSha256(item.toLowerCase()))
            item.toLowerCase(),
    ];
    final createdAtRaw =
        (payload['created_at'] as String?) ??
        op.createdAtUtc.toUtc().toIso8601String();
    final createdAtUtc =
        DateTime.tryParse(createdAtRaw)?.toUtc() ?? op.createdAtUtc;
    final createdAtOffset = MigrationMapper.preserveOrFormatOffsetTimestamp(
      createdAtRaw,
      tzOffsetMinutes,
    );

    // Privacy monotonicity (`INV-03`): private always wins.
    final payloadPrivacy =
        PrivacyLevel.tryParse(payload['privacy_level'] as String?) ??
        op.privacyLevel;
    final existingPrivacy = match != null
        ? targetSyncEngine.getFilePrivacy(match.file.fileId).level
        : PrivacyLevel.normal;
    final effectivePrivacy =
        (payloadPrivacy == PrivacyLevel.private ||
            op.privacyLevel == PrivacyLevel.private ||
            existingPrivacy == PrivacyLevel.private ||
            _bfm.parse(rawBodyMd).hasPrivateToken)
        ? PrivacyLevel.private
        : PrivacyLevel.normal;

    // Ensure every referenced blob is materialized AND upgraded to `private
    // (referenced)` whenever referenced by a private offline entry (`INV-03`).
    var extraBlobPuts = 0;
    final referencedBlobs = <String>{
      if (audioSha != null && isValidBlobSha256(audioSha)) audioSha,
      ...imageShas,
      ...MigrationMapper.extractInlineBlobShas(rawBodyMd),
    };
    for (final sha in referencedBlobs) {
      final existingBlobFileId = blobFileIdBySha[sha];
      if (existingBlobFileId != null) {
        if (effectivePrivacy == PrivacyLevel.private) {
          final currentBlobPrivacy = targetSyncEngine.getFilePrivacy(
            existingBlobFileId,
          );
          if (currentBlobPrivacy.level != PrivacyLevel.private) {
            targetVault.writeTransaction<void>((db) {
              db.execute(
                "UPDATE outbox_ops SET privacy_level = 'private' "
                "WHERE entity_id = ? AND status = 'pending'",
                <Object?>[existingBlobFileId],
              );
              db.execute(
                "UPDATE sync_oplog SET privacy_level = 'private' "
                'WHERE entity_id = ?',
                <Object?>[existingBlobFileId],
              );
            });
            await targetSyncEngine.recordFilePut(
              existingBlobFileId,
              opOrigin: 'migration',
              explicitPrivacy: PrivacyLevel.private,
              explicitPrivacySource: FilePrivacySource.referenced,
            );
            extraBlobPuts++;
          }
        }
        continue;
      }
      if (legacyBlobsDir == null) {
        continue;
      }
      final srcBlobFile = File(
        p.join(
          legacyBlobsDir.path,
          sha.substring(0, 2),
          sha.substring(2, 4),
          sha,
        ),
      );
      if (!await srcBlobFile.exists()) {
        continue;
      }
      final bytes = await srcBlobFile.readAsBytes();
      if (sha256OfBytes(bytes) != sha) {
        continue;
      }
      final mime = legacyBlobMimeBySha[sha] ?? 'application/octet-stream';
      final alloc = MigrationMapper.allocateAttachmentPath(
        sha256: sha,
        mimeType: mime,
        createdAtUtc: createdAtUtc,
        tzOffsetMinutes: tzOffsetMinutes,
        folders: folders,
        takenCanonicalKeys: takenKeys,
      );
      final writtenBlob = await targetSyncEngine.writeAndRecordFile(
        osRelPath: alloc.relPath,
        bytes: bytes,
        createdAt: createdAtOffset,
        privacyLevel: effectivePrivacy,
        privacySource: effectivePrivacy == PrivacyLevel.private
            ? FilePrivacySource.referenced
            : null,
        origin: RevisionOrigin.migration,
      );
      blobRelBySha[sha] = writtenBlob.file.relPath;
      blobFileIdBySha[sha] = writtenBlob.file.fileId;
      takenKeys.add(writtenBlob.file.canonicalKey);
      extraBlobPuts++;
    }

    // Determine target path: existing migrated file (deduping on resurrect if
    // another active file now occupies the original path) or newly allocated path.
    final String targetRelPath;
    if (match != null && match.file.isDeleted) {
      final desiredRel = match.file.relPath;
      final desiredOccupied =
          targetVault.index
              .activeByCanonicalKeyOf(
                desiredRel,
                excludeFileId: match.file.fileId,
              )
              .isNotEmpty ||
          await targetVault.layout.fileOf(desiredRel).exists();
      if (!desiredOccupied) {
        targetRelPath = desiredRel;
      } else {
        final dir = p.posix.dirname(desiredRel);
        final baseName = p.posix.basename(desiredRel);
        final freeName = rules.dedupeName(baseName, (candidate) {
          final candRel = dir == '.' || dir.isEmpty
              ? candidate
              : '$dir/$candidate';
          final candKey = rules.canonicalKey(rules.toLogicalRelPath(candRel));
          return takenKeys.contains(candKey) ||
              targetVault.index
                  .activeByCanonicalKeyOf(
                    candRel,
                    excludeFileId: match.file.fileId,
                  )
                  .isNotEmpty ||
              targetVault.layout.fileOf(candRel).existsSync();
        });
        targetRelPath = dir == '.' || dir.isEmpty ? freeName : '$dir/$freeName';
      }
    } else if (match != null) {
      targetRelPath = match.file.relPath;
    } else if (entryKind == EntryKind.diary) {
      targetRelPath = MigrationMapper.allocateDiaryPath(
        bodyMd: rawBodyMd,
        folders: folders,
        takenCanonicalKeys: takenKeys,
      ).relPath;
    } else {
      targetRelPath = MigrationMapper.allocateMemoPath(
        createdAtUtc: createdAtUtc,
        tzOffsetMinutes: tzOffsetMinutes,
        folders: folders,
        takenCanonicalKeys: takenKeys,
      ).relPath;
    }

    final transformed = MigrationMapper.transformEntryBody(
      entryId: entryId,
      targetRelPath: targetRelPath,
      rawBodyMd: rawBodyMd,
      privacyLevel: effectivePrivacy,
      audioBlobSha256: audioSha,
      imageBlobSha256s: imageShas,
      activeEntryRelPathById: activeEntryRelByLegacyId,
      activeSourceFileRelPathById: const <String, String>{},
      blobRelPathBySha256: blobRelBySha,
      activeBlobShas: blobRelBySha.keys.toSet(),
      isTrashedEntry: false,
    );
    final newBytes = Uint8List.fromList(utf8.encode(transformed.bodyMd));
    final newSha = sha256OfBytes(newBytes);

    // Case A: Entry does not exist in target format 2 vault -> create new file.
    if (match == null) {
      final written = await targetSyncEngine.writeAndRecordFile(
        osRelPath: targetRelPath,
        bytes: newBytes,
        createdAt: createdAtOffset,
        privacyLevel: effectivePrivacy,
        privacySource: effectivePrivacy == PrivacyLevel.private
            ? FilePrivacySource.tag
            : null,
        origin: RevisionOrigin.migration,
        legacyEntryId: entryId,
      );
      activeEntryRelByLegacyId[entryId] = written.file.relPath;
      takenKeys.add(written.file.canonicalKey);
      sessionExpectedShaByLegacyId[entryId] = newSha;
      return (
        item: ConvertedLegacyOp(
          legacyClientOpId: op.clientOpId,
          legacyEntityType: op.entityType,
          legacyEntityId: entryId,
          legacyOpType: opType,
          outcome: 'created',
          targetFileId: written.file.fileId,
          targetRelPath: written.file.relPath,
          emittedOp: written.op,
        ),
        filePuts: 1 + extraBlobPuts,
        fileDeletes: 0,
        conflictsCreated: 0,
        skipped: false,
      );
    }

    // Case B: Target file was deleted on format 2 -> edit beats delete: revive
    // the original `file_id` (preserving history & avoiding duplicate
    // `legacy_entry_id` rows) at a collision-free path.
    if (match.file.isDeleted) {
      final restoreDiskFile = await _writeBytesWithEcho(
        targetVault,
        osRelPath: targetRelPath,
        bytes: newBytes,
        sha256: newSha,
      );
      final mtimeMs = restoreDiskFile
          .statSync()
          .modified
          .toUtc()
          .millisecondsSinceEpoch;
      targetVault.index.restore(match.file.fileId, targetRelPath);
      targetVault.index.updateContent(
        match.file.fileId,
        byteSize: newBytes.length,
        mtimeMs: mtimeMs,
        contentSha256: newSha,
      );
      final nowIso = DateTime.now().toUtc().toIso8601String();
      targetVault.writeTransaction<void>((db) {
        db.execute(
          'UPDATE trash_items SET restored_at = ? '
          'WHERE file_id = ? AND restored_at IS NULL AND purged_at IS NULL',
          <Object?>[nowIso, match.file.fileId],
        );
      });
      await targetVault.history.recordTextVersion(
        fileId: match.file.fileId,
        bytes: newBytes,
        origin: RevisionOrigin.migration,
        sha256: newSha,
      );
      final revivedOp = await targetSyncEngine.recordFilePut(
        match.file.fileId,
        opOrigin: 'migration',
        explicitPrivacy: effectivePrivacy,
        explicitPrivacySource: effectivePrivacy == PrivacyLevel.private
            ? FilePrivacySource.tag
            : null,
        knownBytes: newBytes,
      );
      final revivedRecord = targetVault.index.byId(match.file.fileId)!;
      activeEntryRelByLegacyId[entryId] = revivedRecord.relPath;
      takenKeys.add(revivedRecord.canonicalKey);
      sessionExpectedShaByLegacyId[entryId] = newSha;
      return (
        item: ConvertedLegacyOp(
          legacyClientOpId: op.clientOpId,
          legacyEntityType: op.entityType,
          legacyEntityId: entryId,
          legacyOpType: opType,
          outcome: 'resurrected',
          targetFileId: revivedRecord.fileId,
          targetRelPath: revivedRecord.relPath,
          emittedOp: revivedOp,
        ),
        filePuts: 1 + extraBlobPuts,
        fileDeletes: 0,
        conflictsCreated: 0,
        skipped: false,
      );
    }

    // Read current disk hash of the matched active format 2 file.
    final diskFile = targetVault.layout.fileOf(match.file.osRelPath);
    final currentSha = await diskFile.exists()
        ? sha256OfFileSync(diskFile)
        : match.file.contentSha256;
    final expectedBaseSha =
        sessionExpectedShaByLegacyId[entryId] ?? match.migrationBaseSha256;

    // Case C: Content already identical -> no-op (still latch privacy if upgraded).
    if (currentSha == newSha) {
      SyncOpEnvelope? privacyOp;
      if (effectivePrivacy == PrivacyLevel.private &&
          existingPrivacy != PrivacyLevel.private) {
        privacyOp = await targetSyncEngine.recordFilePut(
          match.file.fileId,
          opOrigin: 'migration',
          explicitPrivacy: PrivacyLevel.private,
          explicitPrivacySource: FilePrivacySource.tag,
          knownBytes: newBytes,
        );
      }
      return (
        item: ConvertedLegacyOp(
          legacyClientOpId: op.clientOpId,
          legacyEntityType: op.entityType,
          legacyEntityId: entryId,
          legacyOpType: opType,
          outcome: 'noop_unchanged',
          targetFileId: match.file.fileId,
          targetRelPath: match.file.relPath,
          emittedOp: privacyOp,
        ),
        filePuts: (privacyOp != null ? 1 : 0) + extraBlobPuts,
        fileDeletes: 0,
        conflictsCreated: 0,
        skipped: false,
      );
    }

    // Case D: Target file has a known baseline matching its current disk hash ->
    // fast-forward update without overwriting remote edits!
    // Never fast-forward when `expectedBaseSha == null` (fall through to Case E).
    if (expectedBaseSha != null && currentSha == expectedBaseSha) {
      final written = await targetSyncEngine.writeAndRecordFile(
        osRelPath: match.file.osRelPath,
        bytes: newBytes,
        createdAt: match.file.createdAt,
        privacyLevel: effectivePrivacy,
        privacySource: effectivePrivacy == PrivacyLevel.private
            ? FilePrivacySource.tag
            : null,
        origin: RevisionOrigin.migration,
        legacyEntryId: entryId,
        migrationBaseSha256: match.migrationBaseSha256,
      );
      sessionExpectedShaByLegacyId[entryId] = newSha;
      return (
        item: ConvertedLegacyOp(
          legacyClientOpId: op.clientOpId,
          legacyEntityType: op.entityType,
          legacyEntityId: entryId,
          legacyOpType: opType,
          outcome: 'fast_forward_updated',
          targetFileId: written.file.fileId,
          targetRelPath: written.file.relPath,
          emittedOp: written.op,
        ),
        filePuts: 1 + extraBlobPuts,
        fileDeletes: 0,
        conflictsCreated: 0,
        skipped: false,
      );
    }

    // Case E: Target file WAS edited after migration (or baseline is unknown) ->
    // preserve offline edit as sibling conflict copy with deterministic
    // `conflictCopyFileId` + open `sync_conflicts` record (`SPK-FV-05` §6.6,
    // `docs/design/file-vault.md` §9).
    final conflictCopyFileId = FileSyncPathMapper.deriveConflictCopyFileId(
      op.clientOpId,
    );
    final conflictId = FileSyncPathMapper.deriveConflictRecordId(
      match.file.fileId,
      conflictCopyFileId,
    );

    final existingCopy = targetVault.index.byId(conflictCopyFileId);
    if (existingCopy != null && existingCopy.isDeleted) {
      // Deterministic conflict copy for this `clientOpId` was already created
      // and subsequently resolved/deleted -> idempotent no-op.
      return (
        item: ConvertedLegacyOp(
          legacyClientOpId: op.clientOpId,
          legacyEntityType: op.entityType,
          legacyEntityId: entryId,
          legacyOpType: opType,
          outcome: 'noop_unchanged',
          targetFileId: match.file.fileId,
          targetRelPath: match.file.relPath,
          conflictCopyFileId: conflictCopyFileId,
          conflictCopyRelPath: existingCopy.relPath,
        ),
        filePuts: extraBlobPuts,
        fileDeletes: 0,
        conflictsCreated: 0,
        skipped: true,
      );
    }

    final String conflictRel;
    SyncOpEnvelope? copyOp;
    if (existingCopy != null) {
      conflictRel = existingCopy.relPath;
      final copyDiskFile = targetVault.layout.fileOf(existingCopy.osRelPath);
      final existingCopySha = await copyDiskFile.exists()
          ? sha256OfFileSync(copyDiskFile)
          : existingCopy.contentSha256;
      final existingCopyPrivacy = targetSyncEngine
          .getFilePrivacy(conflictCopyFileId)
          .level;
      if (existingCopySha != newSha) {
        final writtenCopyDisk = await _writeBytesWithEcho(
          targetVault,
          osRelPath: existingCopy.osRelPath,
          bytes: newBytes,
          sha256: newSha,
        );
        final mtimeMs = writtenCopyDisk
            .statSync()
            .modified
            .toUtc()
            .millisecondsSinceEpoch;
        targetVault.index.updateContent(
          conflictCopyFileId,
          byteSize: newBytes.length,
          mtimeMs: mtimeMs,
          contentSha256: newSha,
        );
        await targetVault.history.recordTextVersion(
          fileId: conflictCopyFileId,
          bytes: newBytes,
          origin: RevisionOrigin.migration,
          sha256: newSha,
        );
        copyOp = await targetSyncEngine.recordFilePut(
          conflictCopyFileId,
          opOrigin: 'migration',
          explicitPrivacy: effectivePrivacy,
          explicitPrivacySource: effectivePrivacy == PrivacyLevel.private
              ? FilePrivacySource.tag
              : null,
          knownBytes: newBytes,
        );
      } else if (effectivePrivacy == PrivacyLevel.private &&
          existingCopyPrivacy != PrivacyLevel.private) {
        copyOp = await targetSyncEngine.recordFilePut(
          conflictCopyFileId,
          opOrigin: 'migration',
          explicitPrivacy: PrivacyLevel.private,
          explicitPrivacySource: FilePrivacySource.tag,
          knownBytes: newBytes,
        );
      }
    } else {
      conflictRel = MigrationMapper.allocateConflictCopyPath(
        mainRelPath: match.file.relPath,
        remoteDeviceName: offlineDeviceName,
        conflictCreatedAtUtc: op.createdAtUtc,
        tzOffsetMinutes: tzOffsetMinutes,
        takenCanonicalKeys: takenKeys,
      ).relPath;
      final copyDiskFile = await _writeBytesWithEcho(
        targetVault,
        osRelPath: conflictRel,
        bytes: newBytes,
        sha256: newSha,
      );
      final mtimeMs = copyDiskFile
          .statSync()
          .modified
          .toUtc()
          .millisecondsSinceEpoch;
      final copyRecord = targetVault.index.insert(
        NewVaultFile(
          fileId: conflictCopyFileId,
          osRelPath: conflictRel,
          byteSize: newBytes.length,
          mtimeMs: mtimeMs,
          contentSha256: newSha,
          createdAt: createdAtOffset,
        ),
      );
      takenKeys.add(copyRecord.canonicalKey);
      await targetVault.history.recordTextVersion(
        fileId: conflictCopyFileId,
        bytes: newBytes,
        origin: RevisionOrigin.migration,
        sha256: newSha,
      );
      copyOp = await targetSyncEngine.recordFilePut(
        conflictCopyFileId,
        opOrigin: 'migration',
        explicitPrivacy: effectivePrivacy,
        explicitPrivacySource: effectivePrivacy == PrivacyLevel.private
            ? FilePrivacySource.tag
            : null,
        knownBytes: newBytes,
      );
    }

    final mainBody = await diskFile.exists()
        ? await diskFile.readAsString()
        : '';
    final insertedConflict = targetVault.writeTransaction<bool>((db) {
      final before = db.select(
        'SELECT 1 FROM sync_conflicts WHERE id = ? LIMIT 1',
        <Object?>[conflictId],
      );
      if (before.isNotEmpty) {
        return false;
      }
      db.execute(
        'INSERT OR IGNORE INTO sync_conflicts '
        '(id, entity_type, entity_id, local_copy_id, remote_device_id, '
        'remote_device_name, remote_hlc_ts, local_body_md, remote_body_md, '
        'status, resolution, created_at, resolved_at) '
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', NULL, ?, NULL)",
        <Object?>[
          conflictId,
          FileSyncEntityTypes.vaultFile,
          match.file.fileId,
          conflictCopyFileId,
          op.deviceId,
          offlineDeviceName,
          op.hlcTs,
          mainBody,
          transformed.bodyMd,
          op.createdAtUtc.toUtc().toIso8601String(),
        ],
      );
      return true;
    });

    return (
      item: ConvertedLegacyOp(
        legacyClientOpId: op.clientOpId,
        legacyEntityType: op.entityType,
        legacyEntityId: entryId,
        legacyOpType: opType,
        outcome: 'conflict_copy_created',
        targetFileId: match.file.fileId,
        targetRelPath: match.file.relPath,
        conflictCopyFileId: conflictCopyFileId,
        conflictCopyRelPath: conflictRel,
        emittedOp: copyOp,
      ),
      filePuts: (copyOp != null ? 1 : 0) + extraBlobPuts,
      fileDeletes: 0,
      conflictsCreated: insertedConflict ? 1 : 0,
      skipped: false,
    );
  }

  Future<File> _writeBytesWithEcho(
    FileVault targetVault, {
    required String osRelPath,
    required Uint8List bytes,
    required String sha256,
  }) async {
    final targetFile = targetVault.layout.fileOf(osRelPath);
    final ticket = targetVault.echo.beginSelfWrite(
      osRelPath,
      sha256,
      expectedByteSize: bytes.length,
    );
    try {
      await targetFile.parent.create(recursive: true);
      await writeBytesAtomically(targetFile, bytes);
      targetVault.echo.commitSelfWrite(ticket);
      return targetFile;
    } catch (_) {
      targetVault.echo.abortSelfWrite(ticket);
      rethrow;
    }
  }

  Future<({ConvertedLegacyOp item, bool emittedTaskPlan})> _convertRawTaskOp({
    required SyncOpEnvelope op,
    required FileVault targetVault,
    required FileSyncEngine targetSyncEngine,
  }) async {
    final payload = op.payload;
    final originEntryId = payload['origin_entry_id'] as String?;
    final title = payload['title'] as String?;
    final focusDate = payload['focus_date'] as String?;
    final originLineIndex = payload['origin_line_index'] as int?;
    if (originEntryId == null ||
        originEntryId.isEmpty ||
        title == null ||
        focusDate == null ||
        focusDate.trim().isEmpty) {
      return (
        item: ConvertedLegacyOp(
          legacyClientOpId: op.clientOpId,
          legacyEntityType: op.entityType,
          legacyEntityId: op.entityId,
          legacyOpType: op.opType,
          outcome: 'noop_unchanged',
        ),
        emittedTaskPlan: false,
      );
    }

    final match = targetSyncEngine.findByLegacyEntryId(originEntryId);
    if (match == null || match.file.isDeleted) {
      return (
        item: ConvertedLegacyOp(
          legacyClientOpId: op.clientOpId,
          legacyEntityType: op.entityType,
          legacyEntityId: op.entityId,
          legacyOpType: op.opType,
          outcome: 'skipped_unsupported',
        ),
        emittedTaskPlan: false,
      );
    }

    final diskFile = targetVault.layout.fileOf(match.file.osRelPath);
    if (!await diskFile.exists()) {
      return (
        item: ConvertedLegacyOp(
          legacyClientOpId: op.clientOpId,
          legacyEntityType: op.entityType,
          legacyEntityId: op.entityId,
          legacyOpType: op.opType,
          outcome: 'skipped_unsupported',
        ),
        emittedTaskPlan: false,
      );
    }

    final body = await diskFile.readAsString();
    final tasks = _bfm.extractForIndex(body).document.tasks;
    final seen = <String, int>{};
    String? matchedNorm;
    int? matchedOcc;
    final rawNorm = normalizeTaskText(title);

    for (final task in tasks) {
      final norm = normalizeTaskText(task.title);
      final occ = seen[norm] ?? 0;
      seen[norm] = occ + 1;
      if (originLineIndex != null && task.lineIndex == originLineIndex) {
        matchedNorm = norm;
        matchedOcc = occ;
        break;
      }
      if (matchedNorm == null && norm == rawNorm) {
        matchedNorm = norm;
        matchedOcc = occ;
      }
    }

    if (matchedNorm == null || matchedOcc == null) {
      matchedNorm = rawNorm;
      matchedOcc = 0;
    }

    final nowIso = DateTime.now().toUtc().toIso8601String();
    targetVault.writeTransaction<void>((db) {
      db.execute(
        'INSERT INTO file_task_plans '
        '(file_id, normalized_text, occurrence_index, focus_date, updated_at) '
        'VALUES (?, ?, ?, ?, ?) '
        'ON CONFLICT(file_id, normalized_text, occurrence_index) '
        'DO UPDATE SET focus_date = excluded.focus_date, updated_at = excluded.updated_at',
        <Object?>[
          match.file.fileId,
          matchedNorm,
          matchedOcc,
          focusDate,
          nowIso,
        ],
      );
    });

    final filePrivacy = targetSyncEngine
        .getFilePrivacy(match.file.fileId)
        .level;
    final effectivePrivacy =
        (op.privacyLevel == PrivacyLevel.private ||
            filePrivacy == PrivacyLevel.private)
        ? PrivacyLevel.private
        : PrivacyLevel.normal;

    final rowOp = await targetSyncEngine.recordRowEntityChange(
      entityType: FileSyncEntityTypes.taskPlan,
      entityId: '${match.file.fileId}:$matchedNorm:$matchedOcc',
      fileId: match.file.fileId,
      entityLayer: SyncEntityLayer.raw,
      privacyLevel: effectivePrivacy,
      payload: <String, Object?>{
        'file_id': match.file.fileId,
        'normalized_text': matchedNorm,
        'occurrence_index': matchedOcc,
        'focus_date': focusDate,
      },
      opOrigin: 'migration',
    );

    return (
      item: ConvertedLegacyOp(
        legacyClientOpId: op.clientOpId,
        legacyEntityType: op.entityType,
        legacyEntityId: op.entityId,
        legacyOpType: op.opType,
        outcome: 'task_plan_updated',
        targetFileId: match.file.fileId,
        targetRelPath: match.file.relPath,
        emittedOp: rowOp,
      ),
      emittedTaskPlan: true,
    );
  }
}
