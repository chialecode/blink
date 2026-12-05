import 'dart:io';

import 'package:meta/meta.dart';

import '../files/file_vault_derivation_models.dart';
import '../files/file_vault_meta.dart';
import '../files/file_vault_models.dart';
import '../models/blink_models.dart';
import '../sync/sync_models.dart';

/// Current schema version of `.blink/migration.json` (`SPK-FV-05` §6.4).
const int currentMigrationLogVersion = 1;

/// Default rollback eligibility window (`docs/design/file-vault.md` §10).
const Duration defaultMigrationRollbackWindow = Duration(days: 30);

/// Minimum disk headroom multiplier and fixed buffer for dry-run / preflight
/// space checks (`SPK-FV-05` §6.4: `>= 2.2 × estimated + 64 MiB`).
const double migrationDiskSpaceMultiplier = 2.2;
const int migrationDiskSpaceOverheadBytes = 64 * 1024 * 1024;

/// Fault injection hook for deterministic crash-recovery tests (`C-01`..`C-10`,
/// `R-01`..`R-08`, `SPK-FV-05` §6.5).
///
/// Production callers leave this `null`. Tests throw a custom sentinel error
/// when [checkpointId] matches the desired simulated crash point.
typedef MigrationFaultHook = void Function(String checkpointId);

/// Optional callback returning free bytes on the volume hosting `vaultDir`, or
/// `null` when unavailable.
typedef DiskFreeBytesProvider = Future<int?> Function(Directory vaultDir);

/// Diagnostic codes emitted by M5 format 1 -> format 2 migration (`SPK-FV-05`).
abstract final class MigrationDiagnosticCodes {
  static const String storageFull = 'E_STORAGE_FULL';
  static const String blobHashMismatch = 'E_BLOB_HASH_MISMATCH';
  static const String nestedVaultConflict = 'E_NESTED_VAULT_CONFLICT';
  static const String migrationInProgress = 'E_MIGRATION_IN_PROGRESS';
  static const String fenceVerificationFailed = 'E_FENCE_VERIFY_FAILED';
  static const String rollbackGateFailed = 'E_ROLLBACK_GATE_FAILED';
  static const String invalidVaultFormat = 'E_INVALID_VAULT_FORMAT';

  static const String missingBlobFile = 'W_MISSING_BLOB_FILE';
  static const String pendingOutboxOps = 'W_PENDING_OUTBOX';
  static const String brokenOrTrashedLink = 'W_BROKEN_OR_TRASHED_LINK';
  static const String existingRootFileCollision =
      'W_EXISTING_ROOT_FILE_COLLISION';
  static const String privateTagAppended = 'W_PRIVATE_TAG_APPENDED';
  static const String staleDraftDiscarded = 'W_STALE_DRAFT_DISCARDED';
  static const String orphanDraftRecovered = 'W_ORPHAN_DRAFT_RECOVERED';
  static const String unreferencedBlob = 'W_UNREFERENCED_BLOB';
}

/// Lifecycle phases persisted in `.blink/migration.json` (`SPK-FV-05` §6.4).
enum MigrationPhase {
  building('building'),
  committing('committing'),
  done('done'),
  rollingBack('rolling_back');

  const MigrationPhase(this.wireValue);

  final String wireValue;

  static MigrationPhase? tryParse(String? raw) {
    for (final value in MigrationPhase.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Atomic idempotent operation kinds executed during `phase = committing`.
enum MigrationOpKind {
  writeVaultJsonV2('write_vault_json_v2'),
  moveDir('move_dir'),
  moveFile('move_file'),
  cleanupDir('cleanup_dir');

  const MigrationOpKind(this.wireValue);

  final String wireValue;

  static MigrationOpKind? tryParse(String? raw) {
    for (final value in MigrationOpKind.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Atomic idempotent operation kinds executed during `phase = rolling_back`.
enum RollbackOpKind {
  moveDeltaBinary('move_delta_binary'),
  deleteMigratedFile('delete_migrated_file'),
  pruneEmptyDir('prune_empty_dir'),
  restoreDir('restore_dir'),
  importDeltaMd('import_delta_md'),
  restoreVaultJsonV1('restore_vault_json_v1'),
  cleanupDir('cleanup_dir');

  const RollbackOpKind(this.wireValue);

  final String wireValue;

  static RollbackOpKind? tryParse(String? raw) {
    for (final value in RollbackOpKind.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Category of a migrated file recorded in `migrated_files_manifest`.
enum MigratedFileKind {
  memo('memo'),
  note('note'),
  conflictCopy('conflict_copy'),
  attachment('attachment'),
  source('source');

  const MigratedFileKind(this.wireValue);

  final String wireValue;

  static MigratedFileKind? tryParse(String? raw) {
    for (final value in MigratedFileKind.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Configuration for running dry-run, migration, or rollback.
@immutable
final class MigrationConfig {
  const MigrationConfig({
    required this.vaultDir,
    required this.expectedChannel,
    this.localDeviceId,
    this.localDeviceName,
    this.folders = const FileVaultFolderSettings(),
    this.clock,
    this.tzOffsetMinutes,
    this.isAndroidCoRooted = false,
    this.availableDiskBytesProvider,
    this.faultHook,
  });

  final Directory vaultDir;
  final BlinkChannel expectedChannel;

  /// Executing device UUIDv7 (persisted as rollback gate ① owner). If `null`,
  /// read from format 1 `vault_meta.device_id` or newly generated.
  final String? localDeviceId;
  final String? localDeviceName;
  final FileVaultFolderSettings folders;

  /// Injectable wall clock (defaults to `DateTime.now`).
  final VaultClock? clock;

  /// Explicit local timezone offset in minutes (`-720..840`) used for memo and
  /// attachment path bucketing; defaults to host local offset at `clock()`.
  final int? tzOffsetMinutes;

  /// Whether `vaultDir` is co-rooted with Android app-local `settings/` & `run/`.
  final bool isAndroidCoRooted;

  /// Optional disk free space provider for `E_STORAGE_FULL` preflight checks.
  final DiskFreeBytesProvider? availableDiskBytesProvider;

  /// Deterministic test-only crash injection hook (`C-01`..`C-10`, `R-01`..`R-08`).
  final MigrationFaultHook? faultHook;

  int effectiveTzOffsetMinutes(DateTime referenceTime) {
    final value =
        tzOffsetMinutes ?? referenceTime.toLocal().timeZoneOffset.inMinutes;
    if (value < -720 || value > 840) {
      throw ArgumentError.value(
        value,
        'tzOffsetMinutes',
        'must be in [-720, 840]',
      );
    }
    return value;
  }
}

/// Backup artifacts referenced by `.blink/migration.json`.
@immutable
final class MigrationBackupInfo {
  const MigrationBackupInfo({
    required this.snapshotDbRelPath,
    required this.snapshotDbSha256,
    required this.vaultJsonF1RelPath,
    required this.vaultJsonF1Sha256,
    required this.vaultJsonV2Sha256,
  });

  final String snapshotDbRelPath;
  final String snapshotDbSha256;
  final String vaultJsonF1RelPath;
  final String vaultJsonF1Sha256;
  final String vaultJsonV2Sha256;

  Map<String, Object?> toJson() => <String, Object?>{
    'snapshot_db_rel_path': snapshotDbRelPath,
    'snapshot_db_sha256': snapshotDbSha256,
    'vault_json_f1_rel_path': vaultJsonF1RelPath,
    'vault_json_f1_sha256': vaultJsonF1Sha256,
    'vault_json_v2_sha256': vaultJsonV2Sha256,
  };

  factory MigrationBackupInfo.fromJson(Map<String, Object?> json) =>
      MigrationBackupInfo(
        snapshotDbRelPath: json['snapshot_db_rel_path'] as String? ?? '',
        snapshotDbSha256: json['snapshot_db_sha256'] as String? ?? '',
        vaultJsonF1RelPath: json['vault_json_f1_rel_path'] as String? ?? '',
        vaultJsonF1Sha256: json['vault_json_f1_sha256'] as String? ?? '',
        vaultJsonV2Sha256: json['vault_json_v2_sha256'] as String? ?? '',
      );
}

/// Summary counters stored in `.blink/migration.json`.
@immutable
final class MigrationCounts {
  const MigrationCounts({
    required this.activeEntries,
    required this.trashedEntries,
    required this.conflictCopies,
    required this.materializedBlobs,
    required this.missingBlobs,
    required this.draftsFlushed,
    required this.linksRewritten,
    required this.privateTagsAppended,
  });

  static const MigrationCounts zero = MigrationCounts(
    activeEntries: 0,
    trashedEntries: 0,
    conflictCopies: 0,
    materializedBlobs: 0,
    missingBlobs: 0,
    draftsFlushed: 0,
    linksRewritten: 0,
    privateTagsAppended: 0,
  );

  final int activeEntries;
  final int trashedEntries;
  final int conflictCopies;
  final int materializedBlobs;
  final int missingBlobs;
  final int draftsFlushed;
  final int linksRewritten;
  final int privateTagsAppended;

  Map<String, Object?> toJson() => <String, Object?>{
    'active_entries': activeEntries,
    'trashed_entries': trashedEntries,
    'conflict_copies': conflictCopies,
    'materialized_blobs': materializedBlobs,
    'missing_blobs': missingBlobs,
    'drafts_flushed': draftsFlushed,
    'links_rewritten': linksRewritten,
    'private_tags_appended': privateTagsAppended,
  };

  factory MigrationCounts.fromJson(Map<String, Object?> json) =>
      MigrationCounts(
        activeEntries: (json['active_entries'] as int?) ?? 0,
        trashedEntries: (json['trashed_entries'] as int?) ?? 0,
        conflictCopies: (json['conflict_copies'] as int?) ?? 0,
        materializedBlobs: (json['materialized_blobs'] as int?) ?? 0,
        missingBlobs: (json['missing_blobs'] as int?) ?? 0,
        draftsFlushed: (json['drafts_flushed'] as int?) ?? 0,
        linksRewritten: (json['links_rewritten'] as int?) ?? 0,
        privateTagsAppended: (json['private_tags_appended'] as int?) ?? 0,
      );
}

/// One idempotent commit step recorded in `.blink/migration.json.ops[]`.
@immutable
final class MigrationOp {
  const MigrationOp({
    required this.seq,
    required this.opId,
    required this.kind,
    required this.src,
    required this.dst,
    this.expectedSha256,
    this.optional = false,
  });

  final int seq;
  final String opId;
  final MigrationOpKind kind;
  final String src;
  final String dst;
  final String? expectedSha256;
  final bool optional;

  Map<String, Object?> toJson() => <String, Object?>{
    'seq': seq,
    'op_id': opId,
    'kind': kind.wireValue,
    'src': src,
    'dst': dst,
    'expected_sha256': expectedSha256,
    'optional': optional,
  };

  factory MigrationOp.fromJson(Map<String, Object?> json) {
    final kind = MigrationOpKind.tryParse(json['kind'] as String?);
    if (kind == null) {
      throw FormatException('Unknown migration op kind: ${json['kind']}');
    }
    return MigrationOp(
      seq: json['seq'] as int,
      opId: json['op_id'] as String,
      kind: kind,
      src: (json['src'] as String?) ?? '',
      dst: (json['dst'] as String?) ?? '',
      expectedSha256: json['expected_sha256'] as String?,
      optional: (json['optional'] as bool?) ?? false,
    );
  }
}

/// Record of one file created by migration, used during rollback delta detection.
@immutable
final class MigratedFileManifestEntry {
  const MigratedFileManifestEntry({
    required this.relPath,
    required this.fileId,
    this.legacyEntryId,
    this.legacyBlobSha256,
    required this.initialSha256,
    required this.kind,
    required this.isPrivate,
  });

  final String relPath;
  final String fileId;
  final String? legacyEntryId;
  final String? legacyBlobSha256;
  final String initialSha256;
  final MigratedFileKind kind;
  final bool isPrivate;

  Map<String, Object?> toJson() => <String, Object?>{
    'rel_path': relPath,
    'file_id': fileId,
    'legacy_entry_id': legacyEntryId,
    'legacy_blob_sha256': legacyBlobSha256,
    'initial_sha256': initialSha256,
    'kind': kind.wireValue,
    'is_private': isPrivate,
  };

  factory MigratedFileManifestEntry.fromJson(Map<String, Object?> json) {
    final kind = MigratedFileKind.tryParse(json['kind'] as String?);
    if (kind == null) {
      throw FormatException('Unknown migrated file kind: ${json['kind']}');
    }
    return MigratedFileManifestEntry(
      relPath: json['rel_path'] as String,
      fileId: json['file_id'] as String,
      legacyEntryId: json['legacy_entry_id'] as String?,
      legacyBlobSha256: json['legacy_blob_sha256'] as String?,
      initialSha256: json['initial_sha256'] as String,
      kind: kind,
      isPrivate: (json['is_private'] as bool?) ?? false,
    );
  }
}

/// One idempotent rollback operation recorded in `rollback_plan.rollback_ops[]`.
@immutable
final class RollbackOp {
  const RollbackOp({
    required this.seq,
    required this.opId,
    required this.kind,
    this.src,
    this.dst,
    this.expectedSha256,
    this.optional = false,
  });

  final int seq;
  final String opId;
  final RollbackOpKind kind;
  final String? src;
  final String? dst;
  final String? expectedSha256;
  final bool optional;

  Map<String, Object?> toJson() => <String, Object?>{
    'seq': seq,
    'op_id': opId,
    'kind': kind.wireValue,
    'src': src,
    'dst': dst,
    'expected_sha256': expectedSha256,
    'optional': optional,
  };

  factory RollbackOp.fromJson(Map<String, Object?> json) {
    final kind = RollbackOpKind.tryParse(json['kind'] as String?);
    if (kind == null) {
      throw FormatException('Unknown rollback op kind: ${json['kind']}');
    }
    return RollbackOp(
      seq: json['seq'] as int,
      opId: json['op_id'] as String,
      kind: kind,
      src: json['src'] as String?,
      dst: json['dst'] as String?,
      expectedSha256: json['expected_sha256'] as String?,
      optional: (json['optional'] as bool?) ?? false,
    );
  }
}

/// Precomputed deterministic rollback plan persisted inside `.blink/migration.json`.
@immutable
final class RollbackPlan {
  RollbackPlan({
    required this.deltaDirRelPath,
    required this.deltaMdStageRelPath,
    required this.deltaMdStageSha256,
    required List<RollbackOp> rollbackOps,
  }) : rollbackOps = List<RollbackOp>.unmodifiable(rollbackOps);

  final String deltaDirRelPath;
  final String deltaMdStageRelPath;
  final String deltaMdStageSha256;
  final List<RollbackOp> rollbackOps;

  Map<String, Object?> toJson() => <String, Object?>{
    'delta_dir_rel_path': deltaDirRelPath,
    'delta_md_stage_rel_path': deltaMdStageRelPath,
    'delta_md_stage_sha256': deltaMdStageSha256,
    'rollback_ops': <Object?>[for (final op in rollbackOps) op.toJson()],
  };

  factory RollbackPlan.fromJson(Map<String, Object?> json) {
    final rawOps =
        (json['rollback_ops'] as List<Object?>?) ?? const <Object?>[];
    return RollbackPlan(
      deltaDirRelPath: json['delta_dir_rel_path'] as String,
      deltaMdStageRelPath: json['delta_md_stage_rel_path'] as String,
      deltaMdStageSha256: json['delta_md_stage_sha256'] as String,
      rollbackOps: <RollbackOp>[
        for (final item in rawOps)
          RollbackOp.fromJson((item! as Map).cast<String, Object?>()),
      ],
    );
  }
}

/// Full `.blink/migration.json` document (`SPK-FV-05` §6.4).
@immutable
final class MigrationLog {
  MigrationLog({
    this.logVersion = currentMigrationLogVersion,
    required this.migrationId,
    required this.vaultId,
    required this.channel,
    this.fromFormat = 1,
    this.toFormat = fileVaultFormatVersion,
    required this.fromSchemaVersion,
    this.toSchemaVersion = fileVaultSchemaVersion,
    required this.phase,
    required this.startedAtUtc,
    this.committingStartedAtUtc,
    this.completedAtUtc,
    this.rollbackEligibleUntilUtc,
    this.rollbackStartedAtUtc,
    required this.migrationTzOffsetMinutes,
    required this.isAndroidCoRooted,
    required this.migratedFromOplogSeq,
    required this.migratedByDeviceId,
    required this.backup,
    required this.counts,
    List<MigrationOp> ops = const <MigrationOp>[],
    List<MigratedFileManifestEntry> migratedFilesManifest =
        const <MigratedFileManifestEntry>[],
    List<String> preexistingRootFiles = const <String>[],
    this.rollbackPlan,
  }) : ops = List<MigrationOp>.unmodifiable(ops),
       migratedFilesManifest = List<MigratedFileManifestEntry>.unmodifiable(
         migratedFilesManifest,
       ),
       preexistingRootFiles = List<String>.unmodifiable(preexistingRootFiles);

  final int logVersion;
  final String migrationId;
  final String vaultId;
  final BlinkChannel channel;
  final int fromFormat;
  final int toFormat;
  final int fromSchemaVersion;
  final int toSchemaVersion;
  final MigrationPhase phase;
  final DateTime startedAtUtc;
  final DateTime? committingStartedAtUtc;
  final DateTime? completedAtUtc;
  final DateTime? rollbackEligibleUntilUtc;
  final DateTime? rollbackStartedAtUtc;
  final int migrationTzOffsetMinutes;
  final bool isAndroidCoRooted;
  final int migratedFromOplogSeq;
  final String migratedByDeviceId;
  final MigrationBackupInfo backup;
  final MigrationCounts counts;
  final List<MigrationOp> ops;
  final List<MigratedFileManifestEntry> migratedFilesManifest;
  final List<String> preexistingRootFiles;
  final RollbackPlan? rollbackPlan;

  MigrationLog copyWith({
    MigrationPhase? phase,
    DateTime? committingStartedAtUtc,
    DateTime? completedAtUtc,
    DateTime? rollbackEligibleUntilUtc,
    DateTime? rollbackStartedAtUtc,
    MigrationBackupInfo? backup,
    MigrationCounts? counts,
    List<MigrationOp>? ops,
    List<MigratedFileManifestEntry>? migratedFilesManifest,
    List<String>? preexistingRootFiles,
    RollbackPlan? rollbackPlan,
    bool clearRollbackPlan = false,
  }) => MigrationLog(
    logVersion: logVersion,
    migrationId: migrationId,
    vaultId: vaultId,
    channel: channel,
    fromFormat: fromFormat,
    toFormat: toFormat,
    fromSchemaVersion: fromSchemaVersion,
    toSchemaVersion: toSchemaVersion,
    phase: phase ?? this.phase,
    startedAtUtc: startedAtUtc,
    committingStartedAtUtc:
        committingStartedAtUtc ?? this.committingStartedAtUtc,
    completedAtUtc: completedAtUtc ?? this.completedAtUtc,
    rollbackEligibleUntilUtc:
        rollbackEligibleUntilUtc ?? this.rollbackEligibleUntilUtc,
    rollbackStartedAtUtc: rollbackStartedAtUtc ?? this.rollbackStartedAtUtc,
    migrationTzOffsetMinutes: migrationTzOffsetMinutes,
    isAndroidCoRooted: isAndroidCoRooted,
    migratedFromOplogSeq: migratedFromOplogSeq,
    migratedByDeviceId: migratedByDeviceId,
    backup: backup ?? this.backup,
    counts: counts ?? this.counts,
    ops: ops ?? this.ops,
    migratedFilesManifest: migratedFilesManifest ?? this.migratedFilesManifest,
    preexistingRootFiles: preexistingRootFiles ?? this.preexistingRootFiles,
    rollbackPlan: clearRollbackPlan
        ? null
        : (rollbackPlan ?? this.rollbackPlan),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'log_version': logVersion,
    'migration_id': migrationId,
    'vault_id': vaultId,
    'channel': channel.wireValue,
    'from_format': fromFormat,
    'to_format': toFormat,
    'from_schema_version': fromSchemaVersion,
    'to_schema_version': toSchemaVersion,
    'phase': phase.wireValue,
    'started_at_utc': startedAtUtc.toUtc().toIso8601String(),
    'committing_started_at_utc': committingStartedAtUtc
        ?.toUtc()
        .toIso8601String(),
    'completed_at_utc': completedAtUtc?.toUtc().toIso8601String(),
    'rollback_eligible_until_utc': rollbackEligibleUntilUtc
        ?.toUtc()
        .toIso8601String(),
    'rollback_started_at_utc': rollbackStartedAtUtc?.toUtc().toIso8601String(),
    'migration_tz_offset_minutes': migrationTzOffsetMinutes,
    'is_android_co_rooted': isAndroidCoRooted,
    'migrated_from_oplog_seq': migratedFromOplogSeq,
    'migrated_by_device_id': migratedByDeviceId,
    'backup': backup.toJson(),
    'counts': counts.toJson(),
    'ops': <Object?>[for (final op in ops) op.toJson()],
    'migrated_files_manifest': <Object?>[
      for (final item in migratedFilesManifest) item.toJson(),
    ],
    if (preexistingRootFiles.isNotEmpty)
      'preexisting_root_files': preexistingRootFiles,
    'rollback_plan': rollbackPlan?.toJson(),
  };

  factory MigrationLog.fromJson(Map<String, Object?> json) {
    final channel = BlinkChannel.tryParse(json['channel'] as String?);
    final phase = MigrationPhase.tryParse(json['phase'] as String?);
    if (channel == null || phase == null) {
      throw const FormatException('Invalid channel or phase in migration.json');
    }
    final rawOps = (json['ops'] as List<Object?>?) ?? const <Object?>[];
    final rawManifest =
        (json['migrated_files_manifest'] as List<Object?>?) ??
        const <Object?>[];
    final rawRollback = json['rollback_plan'];

    DateTime? parseOpt(String key) {
      final raw = json[key] as String?;
      return raw == null || raw.isEmpty ? null : DateTime.parse(raw).toUtc();
    }

    return MigrationLog(
      logVersion: (json['log_version'] as int?) ?? currentMigrationLogVersion,
      migrationId: json['migration_id'] as String,
      vaultId: json['vault_id'] as String,
      channel: channel,
      fromFormat: (json['from_format'] as int?) ?? 1,
      toFormat: (json['to_format'] as int?) ?? fileVaultFormatVersion,
      fromSchemaVersion: (json['from_schema_version'] as int?) ?? 2,
      toSchemaVersion:
          (json['to_schema_version'] as int?) ?? fileVaultSchemaVersion,
      phase: phase,
      startedAtUtc: DateTime.parse(json['started_at_utc'] as String).toUtc(),
      committingStartedAtUtc: parseOpt('committing_started_at_utc'),
      completedAtUtc: parseOpt('completed_at_utc'),
      rollbackEligibleUntilUtc: parseOpt('rollback_eligible_until_utc'),
      rollbackStartedAtUtc: parseOpt('rollback_started_at_utc'),
      migrationTzOffsetMinutes:
          (json['migration_tz_offset_minutes'] as int?) ?? 0,
      isAndroidCoRooted: (json['is_android_co_rooted'] as bool?) ?? false,
      migratedFromOplogSeq: (json['migrated_from_oplog_seq'] as int?) ?? 0,
      migratedByDeviceId: (json['migrated_by_device_id'] as String?) ?? '',
      backup: MigrationBackupInfo.fromJson(
        (json['backup']! as Map).cast<String, Object?>(),
      ),
      counts: MigrationCounts.fromJson(
        (json['counts']! as Map).cast<String, Object?>(),
      ),
      ops: <MigrationOp>[
        for (final item in rawOps)
          MigrationOp.fromJson((item! as Map).cast<String, Object?>()),
      ],
      migratedFilesManifest: <MigratedFileManifestEntry>[
        for (final item in rawManifest)
          MigratedFileManifestEntry.fromJson(
            (item! as Map).cast<String, Object?>(),
          ),
      ],
      preexistingRootFiles:
          ((json['preexisting_root_files'] as List<Object?>?) ??
                  const <Object?>[])
              .whereType<String>()
              .toList(growable: false),
      rollbackPlan: rawRollback is Map
          ? RollbackPlan.fromJson(rawRollback.cast<String, Object?>())
          : null,
    );
  }
}

/// Blocking error or confirmable warning surfaced in [MigrationDryRunReport].
@immutable
final class MigrationWarning {
  const MigrationWarning({
    required this.code,
    required this.message,
    this.blocking = false,
    this.subjectPath,
  });

  final String code;
  final String message;
  final bool blocking;
  final String? subjectPath;
}

/// Detail of a title/filename sanitization or deduplication during migration.
@immutable
final class MigrationRenameItem {
  const MigrationRenameItem({
    required this.sourceId,
    required this.originalLabel,
    required this.targetRelPath,
    required this.reason,
  });

  final String sourceId;
  final String originalLabel;
  final String targetRelPath;
  final String reason;
}

/// Detail of a link, attachment embed, or `#private` rewrite in a migrated file.
@immutable
final class MigrationRewriteItem {
  const MigrationRewriteItem({
    required this.entryId,
    required this.targetRelPath,
    required this.kind,
    required this.before,
    required this.after,
  });

  final String entryId;
  final String targetRelPath;

  /// One of `'legacy_entry_link'`, `'legacy_book_link'`, `'legacy_blob_link'`,
  /// `'attachment_embed_appended'`, `'private_tag_appended'`,
  /// `'private_tag_prepended'`.
  final String kind;
  final String before;
  final String after;
}

/// Read-only rehearsal report generated by `VaultMigrationService.dryRun()`.
@immutable
final class MigrationDryRunReport {
  MigrationDryRunReport({
    required this.vaultId,
    required this.channel,
    required this.fromFormat,
    required this.fromSchemaVersion,
    required this.memoCount,
    required this.noteCount,
    required this.conflictCopyCount,
    required this.trashedEntryCount,
    required this.attachmentCount,
    required this.trashedAttachmentCount,
    required this.missingBlobCount,
    required this.unreferencedBlobCount,
    required this.draftCount,
    required this.pendingOutboxCount,
    required this.brokenOrTrashedLinkCount,
    required this.privateTagAppendCount,
    required this.linksRewrittenCount,
    required this.estimatedBytesRequired,
    required this.requiredFreeDiskBytes,
    this.availableFreeDiskBytes,
    required List<String> targetFolders,
    required List<MigrationRenameItem> renames,
    required List<MigrationRewriteItem> rewrites,
    required List<String> unreferencedBlobPaths,
    required List<MigrationWarning> warnings,
  }) : targetFolders = List<String>.unmodifiable(targetFolders),
       renames = List<MigrationRenameItem>.unmodifiable(renames),
       rewrites = List<MigrationRewriteItem>.unmodifiable(rewrites),
       unreferencedBlobPaths = List<String>.unmodifiable(unreferencedBlobPaths),
       warnings = List<MigrationWarning>.unmodifiable(warnings);

  final String vaultId;
  final BlinkChannel channel;
  final int fromFormat;
  final int fromSchemaVersion;
  final int memoCount;
  final int noteCount;
  final int conflictCopyCount;
  final int trashedEntryCount;
  final int attachmentCount;
  final int trashedAttachmentCount;
  final int missingBlobCount;
  final int unreferencedBlobCount;
  final int draftCount;
  final int pendingOutboxCount;
  final int brokenOrTrashedLinkCount;
  final int privateTagAppendCount;
  final int linksRewrittenCount;
  final int estimatedBytesRequired;
  final int requiredFreeDiskBytes;
  final int? availableFreeDiskBytes;
  final List<String> targetFolders;
  final List<MigrationRenameItem> renames;
  final List<MigrationRewriteItem> rewrites;
  final List<String> unreferencedBlobPaths;
  final List<MigrationWarning> warnings;

  int get totalGeneratedActiveFiles =>
      memoCount + noteCount + conflictCopyCount + attachmentCount;

  int get totalGeneratedTrashedFiles =>
      trashedEntryCount + trashedAttachmentCount;

  List<MigrationWarning> get blockingIssues =>
      warnings.where((w) => w.blocking).toList(growable: false);

  List<MigrationWarning> get nonBlockingWarnings =>
      warnings.where((w) => !w.blocking).toList(growable: false);

  bool get canProceed => blockingIssues.isEmpty;
}

/// Progress stages emitted during migration, recovery, or rollback.
enum MigrationProgressStage {
  idle,
  dryRunning,
  flushingDrafts,
  backingUp,
  building,
  verifying,
  committing,
  done,
  recovering,
  rollingBack,
  cleaningLegacy,
  failed,
}

/// Live progress update for UI progress pages.
@immutable
final class MigrationProgress {
  const MigrationProgress({
    required this.stage,
    required this.fraction,
    required this.message,
    this.completedItems = 0,
    this.totalItems = 0,
  });

  final MigrationProgressStage stage;
  final double fraction;
  final String message;
  final int completedItems;
  final int totalItems;
}

/// Result returned by `VaultMigrationService.migrate()`.
@immutable
final class MigrationResult {
  MigrationResult({required this.log, required List<MigrationWarning> warnings})
    : warnings = List<MigrationWarning>.unmodifiable(warnings);

  final MigrationLog log;
  final List<MigrationWarning> warnings;
}

/// Outcome of startup crash-recovery check (`recoverInterruptedMigration`).
enum MigrationRecoveryOutcome {
  none,
  abortedBuildingRestoredFormat1,
  rolledForwardToFormat2,
  rolledForwardRollbackToFormat1,
  cleanedStaleRollbackStaging,
}

/// Result of `VaultMigrationService.recoverInterruptedMigration()`.
@immutable
final class MigrationRecoveryResult {
  const MigrationRecoveryResult({
    required this.outcome,
    required this.message,
    this.log,
  });

  final MigrationRecoveryOutcome outcome;
  final String message;
  final MigrationLog? log;
}

/// Individual hard gate evaluated for 30-day rollback (`SPK-FV-05` §6.6).
enum RollbackGate {
  stateAndDevice('state_and_device'),
  within30Days('within_30_days'),
  noFormat2Sync('no_format2_sync'),
  archiveIntact('archive_intact'),
  exclusiveIdle('exclusive_idle');

  const RollbackGate(this.wireValue);

  final String wireValue;
}

/// Result of evaluating one rollback hard gate.
@immutable
final class RollbackGateCheck {
  const RollbackGateCheck({
    required this.gate,
    required this.passed,
    required this.reason,
  });

  final RollbackGate gate;
  final bool passed;
  final String reason;
}

/// Aggregate eligibility evaluation for 30-day rollback.
@immutable
final class RollbackEligibility {
  RollbackEligibility({
    required this.eligible,
    required List<RollbackGateCheck> gates,
    this.completedAtUtc,
    this.eligibleUntilUtc,
    this.remainingWindow,
  }) : gates = List<RollbackGateCheck>.unmodifiable(gates);

  final bool eligible;
  final List<RollbackGateCheck> gates;
  final DateTime? completedAtUtc;
  final DateTime? eligibleUntilUtc;
  final Duration? remainingWindow;

  List<RollbackGateCheck> get failedGates =>
      gates.where((g) => !g.passed).toList(growable: false);
}

/// Result returned by `VaultMigrationService.rollbackMigration()`.
@immutable
final class RollbackResult {
  RollbackResult({
    required this.importedDeltaMarkdownCount,
    required this.movedDeltaBinaryCount,
    this.deltaDirRelPath,
    required this.archivedLogRelPath,
    required List<String> importedEntryIds,
  }) : importedEntryIds = List<String>.unmodifiable(importedEntryIds);

  final int importedDeltaMarkdownCount;
  final int movedDeltaBinaryCount;
  final String? deltaDirRelPath;
  final String archivedLogRelPath;
  final List<String> importedEntryIds;
}

/// Result returned by `VaultMigrationService.cleanupLegacyArchive()`.
@immutable
final class LegacyCleanupResult {
  const LegacyCleanupResult({
    required this.removed,
    required this.reclaimedBytes,
  });

  final bool removed;
  final int reclaimedBytes;
}

/// High-level migration status snapshot inspected by UI or startup code.
@immutable
final class VaultMigrationStatusSnapshot {
  const VaultMigrationStatusSnapshot({
    required this.vaultJsonKind,
    this.formatVersion,
    this.schemaVersion,
    this.activeLog,
    this.rollbackEligibility,
    required this.hasLegacyArchive,
    required this.legacyArchiveBytes,
    required this.needsRecovery,
  });

  final VaultJsonKind vaultJsonKind;
  final int? formatVersion;
  final int? schemaVersion;
  final MigrationLog? activeLog;
  final RollbackEligibility? rollbackEligibility;
  final bool hasLegacyArchive;
  final int legacyArchiveBytes;
  final bool needsRecovery;

  bool get isFormat1ReadyToMigrate =>
      vaultJsonKind == VaultJsonKind.format1 && !needsRecovery;

  bool get isFormat2 =>
      vaultJsonKind == VaultJsonKind.format2 && !needsRecovery;
}

/// Summary of one offline legacy outbox op converted into format 2 sync op(s).
@immutable
final class ConvertedLegacyOp {
  const ConvertedLegacyOp({
    required this.legacyClientOpId,
    required this.legacyEntityType,
    required this.legacyEntityId,
    required this.legacyOpType,
    required this.outcome,
    this.targetFileId,
    this.targetRelPath,
    this.conflictCopyFileId,
    this.conflictCopyRelPath,
    this.emittedOp,
  });

  final String legacyClientOpId;
  final String legacyEntityType;
  final String legacyEntityId;
  final String legacyOpType;

  /// One of `'created'`, `'fast_forward_updated'`, `'conflict_copy_created'`,
  /// `'resurrected'`, `'deleted'`, `'delete_skipped_edit_won'`,
  /// `'task_plan_updated'`, `'skipped_unsupported'`, `'noop_unchanged'`.
  final String outcome;
  final String? targetFileId;
  final String? targetRelPath;
  final String? conflictCopyFileId;
  final String? conflictCopyRelPath;
  final SyncOpEnvelope? emittedOp;
}

/// Result of converting pending format 1 `outbox_ops` on a follower device.
@immutable
final class LegacyOutboxConversionResult {
  LegacyOutboxConversionResult({
    required List<ConvertedLegacyOp> convertedOps,
    required this.emittedFilePutCount,
    required this.emittedFileDeleteCount,
    required this.emittedTaskPlanCount,
    required this.conflictsCreated,
    required this.skippedCount,
  }) : convertedOps = List<ConvertedLegacyOp>.unmodifiable(convertedOps);

  final List<ConvertedLegacyOp> convertedOps;
  final int emittedFilePutCount;
  final int emittedFileDeleteCount;
  final int emittedTaskPlanCount;
  final int conflictsCreated;
  final int skippedCount;
}
