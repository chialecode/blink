import 'package:meta/meta.dart';
import 'package:sqlite3/sqlite3.dart';

import '../files/file_vault_models.dart';
import '../models/blink_models.dart';
import 'sync_models.dart';

/// Wire operation types for M5 format 2 file-level sync (`docs/design/file-vault.md` §9).
abstract final class FileSyncOpTypes {
  static const String filePut = 'file.put';
  static const String fileMove = 'file.move';
  static const String fileDelete = 'file.delete';
  static const String folderCreate = 'folder.create';
  static const String folderMove = 'folder.move';
  static const String folderDelete = 'folder.delete';
  static const String privacyDowngrade = 'privacy.downgrade';
  static const String rowUpsert = 'row.upsert';
  static const String rowDelete = 'row.delete';
}

/// Canonical entity types carried in format 2 [SyncOpEnvelope.entityType].
abstract final class FileSyncEntityTypes {
  static const String vaultFile = 'vault_file';
  static const String vaultFolder = 'vault_folder';
  static const String filePrivacy = 'file_privacy';
  static const String rawAnnotation = 'raw_annotation';
  static const String rawMarginaliaTurn = 'raw_marginalia_turn';
  static const String taskPlan = 'task_plan';
}

/// Diagnostic codes surfaced by M5 file-level sync (`INV-11`).
abstract final class FileSyncDiagnosticCodes {
  static const String protocolUpgradeRequired =
      'sync_protocol_mismatch_upgrade_required';
  static const String bulkDeletePendingBlocked =
      'sync_bulk_delete_pending_blocked';
  static const String vaultUnavailableBlocked =
      'sync_vault_unavailable_blocked';
  static const String mobilePlaceholderPending =
      'sync_mobile_placeholder_pending';
  static const String unsyncedLocalCopyEvictBlocked =
      'sync_unsynced_local_copy_evict_blocked';
  static const String fileSizeLimitExceeded = 'sync_file_size_limit_exceeded';
}

/// Device sync profile controlling eager vs on-demand large binary downloads (`FR-SYNC-003`).
enum FileSyncDeviceProfile {
  desktop('desktop'),
  mobile('mobile');

  const FileSyncDeviceProfile(this.wireValue);

  final String wireValue;

  static FileSyncDeviceProfile? tryParse(String? raw) {
    for (final value in FileSyncDeviceProfile.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Local materialization state for a synced file (`file_sync_meta.download_state`).
enum FileDownloadState {
  downloaded('downloaded'),
  placeholder('placeholder'),
  downloading('downloading');

  const FileDownloadState(this.wireValue);

  final String wireValue;

  static FileDownloadState? tryParse(String? raw) {
    for (final value in FileDownloadState.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Target operating-system / filesystem rules used by the three-path local mapper (`SPK-FV-04`).
///
/// Defaults to runtime probing via `FileSyncPathMapper.probeCapabilities`,
/// and may be injected explicitly in tests to verify cross-OS remapping
/// deterministically on any host platform.
@immutable
final class SyncTargetPlatformCapabilities {
  const SyncTargetPlatformCapabilities({
    required this.isWindows,
    required this.isCaseInsensitive,
    required this.isNormalizationInsensitive,
    this.vaultRootLength = 32,
    this.maxSegmentUtf8Bytes = 255,
    this.maxSegmentUtf16Units = 255,
    this.maxWindowsFullPathLength = 255,
    this.targetWindowsFullPathBudget = 240,
  });

  /// Preset mimicking a standard Windows NTFS vault volume.
  const SyncTargetPlatformCapabilities.windowsNtfs({
    this.vaultRootLength = 32,
    this.maxWindowsFullPathLength = 255,
    this.targetWindowsFullPathBudget = 240,
  }) : isWindows = true,
       isCaseInsensitive = true,
       isNormalizationInsensitive = false,
       maxSegmentUtf8Bytes = 255,
       maxSegmentUtf16Units = 255;

  /// Preset mimicking a standard Linux ext4/btrfs case-sensitive volume.
  const SyncTargetPlatformCapabilities.linuxPosix({
    this.vaultRootLength = 32,
    this.maxSegmentUtf8Bytes = 255,
  }) : isWindows = false,
       isCaseInsensitive = false,
       isNormalizationInsensitive = false,
       maxSegmentUtf16Units = 255,
       maxWindowsFullPathLength = 4096,
       targetWindowsFullPathBudget = 4096;

  /// Preset mimicking a standard macOS case-insensitive APFS volume.
  const SyncTargetPlatformCapabilities.macOsApfs({
    this.vaultRootLength = 32,
    this.maxSegmentUtf8Bytes = 255,
  }) : isWindows = false,
       isCaseInsensitive = true,
       isNormalizationInsensitive = true,
       maxSegmentUtf16Units = 255,
       maxWindowsFullPathLength = 1024,
       targetWindowsFullPathBudget = 1024;

  final bool isWindows;
  final bool isCaseInsensitive;
  final bool isNormalizationInsensitive;
  final int vaultRootLength;
  final int maxSegmentUtf8Bytes;
  final int maxSegmentUtf16Units;
  final int maxWindowsFullPathLength;
  final int targetWindowsFullPathBudget;
}

/// Configuration for `FileSyncEngine`.
@immutable
final class FileSyncConfig {
  const FileSyncConfig({
    this.deviceProfile = FileSyncDeviceProfile.desktop,
    this.mobileOnDemandThresholdBytes = 2 * 1024 * 1024,
    this.maxFileSizeBytesOverride,
    this.blockPrivateRelay = true,
    this.targetCapabilities,
    this.blobDownloadChunkSize = 262144,
    this.clock,
  });

  /// Desktop downloads all files; mobile downloads all text files and defers
  /// non-textual media/ebooks larger than [mobileOnDemandThresholdBytes].
  final FileSyncDeviceProfile deviceProfile;

  /// Byte threshold above which non-textual files stay as metadata placeholders
  /// in [FileSyncDeviceProfile.mobile] mode until `downloadFileContent` is called.
  final int mobileOnDemandThresholdBytes;

  /// Optional override for the single-file sync size protection limit in bytes
  /// (`0` = unlimited). When `null` (default), reads
  /// `vault.rules.syncMaxFileSizeBytes`.
  final int? maxFileSizeBytesOverride;

  /// Default `true`: private files, `.blink-private` markers/subtrees, private
  /// folder ops, private row entities, and their content chunks send 0 bytes
  /// to any relay transport (`INV-03`).
  final bool blockPrivateRelay;

  /// Optional platform capability override (defaults to runtime probe).
  final SyncTargetPlatformCapabilities? targetCapabilities;

  /// Chunk size for resumable `Range` blob downloads.
  final int blobDownloadChunkSize;

  /// Optional wall-clock override for deterministic tests.
  final VaultClock? clock;
}

/// Non-blocking notice persisted in `sync_notices` (move conflict, local remap, etc.).
@immutable
final class FileSyncNotice {
  FileSyncNotice({
    required this.id,
    required this.kind,
    required this.message,
    required this.createdAtUtc,
    this.fileId,
    this.relPath,
    this.localRelPath,
    Map<String, Object?> detail = const <String, Object?>{},
    this.acknowledged = false,
  }) : detail = Map<String, Object?>.unmodifiable(detail);

  final String id;
  final String kind;
  final String? fileId;
  final String? relPath;
  final String? localRelPath;
  final String message;
  final Map<String, Object?> detail;
  final bool acknowledged;
  final DateTime createdAtUtc;
}

/// Generic row-level synced entity linked to a file by [fileId]
/// (`raw_annotation`, `raw_marginalia_turn`, `task_plan`, `ai_*`).
@immutable
final class FileSyncRowEntity {
  FileSyncRowEntity({
    required this.entityType,
    required this.entityId,
    required this.entityLayer,
    required this.privacyLevel,
    required this.hlcTs,
    required this.deviceId,
    required this.clientOpId,
    required Map<String, Object?> payload,
    required this.updatedAtUtc,
    this.fileId,
    this.deletedAtUtc,
  }) : payload = Map<String, Object?>.unmodifiable(payload);

  final String entityType;
  final String entityId;
  final String? fileId;
  final SyncEntityLayer entityLayer;
  final PrivacyLevel privacyLevel;
  final String hlcTs;
  final String deviceId;
  final String clientOpId;
  final Map<String, Object?> payload;
  final DateTime? deletedAtUtc;
  final DateTime updatedAtUtc;

  bool get isDeleted => deletedAtUtc != null;
}

/// Pluggable callback hook allowing `#70` / M6 / M8 repositories to receive
/// row-level sync updates (`raw_annotation`, `raw_marginalia_turn`,
/// `task_plan`, `ai_*`) without tight schema coupling.
typedef FileSyncRowEntityHandler = void Function(
  Database txDb,
  SyncOpEnvelope op,
  FileSyncRowEntity persisted,
);

/// Summary of one file-level ingestion call (`FileSyncEngine.ingestRemoteOps`).
@immutable
final class FileIngestOpsResult {
  FileIngestOpsResult({
    required this.acceptedCount,
    required this.duplicateCount,
    required this.conflictsCreated,
    required this.placeholdersCreated,
    required this.noticesCreated,
    required this.latestSeqId,
    List<String> acceptedClientOpIds = const <String>[],
    List<String> duplicateClientOpIds = const <String>[],
    List<String> missingContentSha256s = const <String>[],
  }) : acceptedClientOpIds = List<String>.unmodifiable(acceptedClientOpIds),
       duplicateClientOpIds = List<String>.unmodifiable(duplicateClientOpIds),
       missingContentSha256s = List<String>.unmodifiable(missingContentSha256s);

  final int acceptedCount;
  final int duplicateCount;
  final int conflictsCreated;
  final int placeholdersCreated;
  final int noticesCreated;
  final int latestSeqId;
  final List<String> acceptedClientOpIds;
  final List<String> duplicateClientOpIds;
  final List<String> missingContentSha256s;
}

/// One file skipped by file-level sync because its size exceeds the configured
/// single-file sync size protection threshold (`INV-11`).
@immutable
final class OversizedSyncSkippedFile {
  const OversizedSyncSkippedFile({
    this.fileId,
    required this.relPath,
    required this.byteSize,
    required this.limitBytes,
    required this.direction,
    this.detectedAtUtc,
  });

  final String? fileId;
  final String relPath;
  final int byteSize;
  final int limitBytes;

  /// `'upload'`, `'download'`, or `'local'`.
  final String direction;
  final DateTime? detectedAtUtc;
}

/// Summary of one bidirectional file-level sync cycle (`FileSyncEngine.syncWithTransport`).
@immutable
final class FileSyncRunResult {
  const FileSyncRunResult({
    required this.pushedOps,
    required this.duplicateOps,
    required this.pulledOps,
    required this.appliedOps,
    required this.skippedPrivateOps,
    required this.skippedBlockedDeleteOps,
    this.skippedIgnoredOps = 0,
    this.skippedOversizedOps = 0,
    this.skippedOversizedFiles = const <OversizedSyncSkippedFile>[],
    required this.conflictsCreated,
    required this.placeholdersCreated,
    required this.noticesCreated,
    required this.blobsUploaded,
    required this.blobsDownloaded,
    required this.completedAtUtc,
  });

  final int pushedOps;
  final int duplicateOps;
  final int pulledOps;
  final int appliedOps;
  final int skippedPrivateOps;
  final int skippedBlockedDeleteOps;

  /// Local or remote ops skipped because their path matches a Layer 1 ignore rule.
  final int skippedIgnoredOps;

  /// Local or remote ops skipped because their file size exceeded the single-file sync limit.
  final int skippedOversizedOps;

  /// Detailed list of files skipped during this sync run due to the single-file size limit (`INV-11`).
  final List<OversizedSyncSkippedFile> skippedOversizedFiles;
  final int conflictsCreated;
  final int placeholdersCreated;
  final int noticesCreated;
  final int blobsUploaded;
  final int blobsDownloaded;
  final DateTime completedAtUtc;
}

/// Result of looking up a migrated file by its format 1 `legacy_entry_id` (`SPK-FV-05` §6.6).
@immutable
final class LegacyEntryFileMatch {
  const LegacyEntryFileMatch({required this.file, this.migrationBaseSha256});

  final VaultFileRecord file;
  final String? migrationBaseSha256;
}
