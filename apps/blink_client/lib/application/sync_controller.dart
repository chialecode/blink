import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';

import 'package:blink_client/platform/android/android_platform.dart';
import 'package:blink_client/platform/atomic_io.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/platform/secret_store.dart';

/// Default TCP port for the desktop embedded `FileDirectShelfServer`.
const int kDefaultDirectSyncPort = 48231;

/// Supported Channel B E2EE async relay protocols.
enum RelayProtocol {
  webdav('webdav', 'WebDAV'),
  s3('s3', 'S3 兼容');

  const RelayProtocol(this.wireValue, this.label);

  final String wireValue;
  final String label;

  static RelayProtocol? tryParse(Object? value) {
    if (value is! String) {
      return null;
    }
    for (final item in RelayProtocol.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return null;
  }
}

/// Honest top-level sync state surfaced by [BlinkSyncController] (`INV-11`,
/// `docs/ui.md` §4.5).
enum BlinkSyncUiStatus {
  unconfigured,
  idleSynced,
  offlinePending,
  peerAsleep,
  syncing,
  conflictPending,
  deviceRevoked,
  channelMismatch,
  privacyBlocked,
  error,
}

/// Non-secret sync configuration persisted atomically to
/// `<dataRoot>/settings/sync.json` (`INV-07`, `INV-08`).
///
/// Zero tokens, master keys, passwords, or S3 secrets may ever appear here.
@immutable
class SyncClientConfig {
  const SyncClientConfig({
    this.autoSyncEnabled = true,
    this.desktopServerEnabled = false,
    this.desktopServerBindHost = '0.0.0.0',
    this.desktopServerPort = kDefaultDirectSyncPort,
    this.directEnabled = false,
    this.directPeerUrl,
    this.directPeerDeviceId,
    this.directPeerDeviceName,
    this.directPeerVaultId,
    this.relayEnabled = false,
    this.relayProtocol = RelayProtocol.webdav,
    this.relayEndpoint,
    this.relayUsername,
    this.relayBucket,
    this.relayRegion = 'us-east-1',
    this.relayKeyPrefix = 'blink',
    this.relayUsePathStyle = true,
    this.excludePrivateFromRelay = true,
  });

  final bool autoSyncEnabled;
  final bool desktopServerEnabled;
  final String desktopServerBindHost;
  final int desktopServerPort;
  final bool directEnabled;
  final String? directPeerUrl;
  final String? directPeerDeviceId;
  final String? directPeerDeviceName;
  final String? directPeerVaultId;
  final bool relayEnabled;
  final RelayProtocol relayProtocol;
  final String? relayEndpoint;
  final String? relayUsername;
  final String? relayBucket;
  final String relayRegion;
  final String relayKeyPrefix;
  final bool relayUsePathStyle;

  /// Physical `#private` cloud-relay exclusion toggle (defaults to `true`,
  /// `INV-03`, `AC-05`).
  final bool excludePrivateFromRelay;

  SyncClientConfig copyWith({
    bool? autoSyncEnabled,
    bool? desktopServerEnabled,
    String? desktopServerBindHost,
    int? desktopServerPort,
    bool? directEnabled,
    String? directPeerUrl,
    bool clearDirectPeer = false,
    String? directPeerDeviceId,
    String? directPeerDeviceName,
    String? directPeerVaultId,
    bool? relayEnabled,
    RelayProtocol? relayProtocol,
    String? relayEndpoint,
    bool clearRelayEndpoint = false,
    String? relayUsername,
    bool clearRelayUsername = false,
    String? relayBucket,
    bool clearRelayBucket = false,
    String? relayRegion,
    String? relayKeyPrefix,
    bool? relayUsePathStyle,
    bool? excludePrivateFromRelay,
  }) {
    return SyncClientConfig(
      autoSyncEnabled: autoSyncEnabled ?? this.autoSyncEnabled,
      desktopServerEnabled: desktopServerEnabled ?? this.desktopServerEnabled,
      desktopServerBindHost:
          desktopServerBindHost ?? this.desktopServerBindHost,
      desktopServerPort: desktopServerPort ?? this.desktopServerPort,
      directEnabled: directEnabled ?? this.directEnabled,
      directPeerUrl: clearDirectPeer
          ? null
          : (directPeerUrl ?? this.directPeerUrl),
      directPeerDeviceId: clearDirectPeer
          ? null
          : (directPeerDeviceId ?? this.directPeerDeviceId),
      directPeerDeviceName: clearDirectPeer
          ? null
          : (directPeerDeviceName ?? this.directPeerDeviceName),
      directPeerVaultId: clearDirectPeer
          ? null
          : (directPeerVaultId ?? this.directPeerVaultId),
      relayEnabled: relayEnabled ?? this.relayEnabled,
      relayProtocol: relayProtocol ?? this.relayProtocol,
      relayEndpoint: clearRelayEndpoint
          ? null
          : (relayEndpoint ?? this.relayEndpoint),
      relayUsername: clearRelayUsername
          ? null
          : (relayUsername ?? this.relayUsername),
      relayBucket: clearRelayBucket ? null : (relayBucket ?? this.relayBucket),
      relayRegion: relayRegion ?? this.relayRegion,
      relayKeyPrefix: relayKeyPrefix ?? this.relayKeyPrefix,
      relayUsePathStyle: relayUsePathStyle ?? this.relayUsePathStyle,
      excludePrivateFromRelay:
          excludePrivateFromRelay ?? this.excludePrivateFromRelay,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'autoSyncEnabled': autoSyncEnabled,
    'desktopServerEnabled': desktopServerEnabled,
    'desktopServerBindHost': desktopServerBindHost,
    'desktopServerPort': desktopServerPort,
    'directEnabled': directEnabled,
    if (directPeerUrl != null && directPeerUrl!.trim().isNotEmpty)
      'directPeerUrl': directPeerUrl!.trim(),
    if (directPeerDeviceId != null && directPeerDeviceId!.trim().isNotEmpty)
      'directPeerDeviceId': directPeerDeviceId!.trim(),
    if (directPeerDeviceName != null && directPeerDeviceName!.trim().isNotEmpty)
      'directPeerDeviceName': directPeerDeviceName!.trim(),
    if (directPeerVaultId != null && directPeerVaultId!.trim().isNotEmpty)
      'directPeerVaultId': directPeerVaultId!.trim(),
    'relayEnabled': relayEnabled,
    'relayProtocol': relayProtocol.wireValue,
    if (relayEndpoint != null && relayEndpoint!.trim().isNotEmpty)
      'relayEndpoint': relayEndpoint!.trim(),
    if (relayUsername != null && relayUsername!.trim().isNotEmpty)
      'relayUsername': relayUsername!.trim(),
    if (relayBucket != null && relayBucket!.trim().isNotEmpty)
      'relayBucket': relayBucket!.trim(),
    'relayRegion': relayRegion,
    'relayKeyPrefix': relayKeyPrefix,
    'relayUsePathStyle': relayUsePathStyle,
    'excludePrivateFromRelay': excludePrivateFromRelay,
  };

  /// Strictly parses [json]; returns `null` if any known field has an invalid
  /// type or out-of-range value so corrupt files are preserved (`INV-07`).
  static SyncClientConfig? tryFromJson(Map<String, Object?> json) {
    bool readBool(String key, bool fallback) {
      if (!json.containsKey(key) || json[key] == null) {
        return fallback;
      }
      final raw = json[key];
      if (raw is! bool) {
        throw const FormatException('Expected bool');
      }
      return raw;
    }

    String? readOptionalString(String key) {
      if (!json.containsKey(key) || json[key] == null) {
        return null;
      }
      final raw = json[key];
      if (raw is! String) {
        throw const FormatException('Expected String');
      }
      final trimmed = raw.trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    try {
      final autoSync = readBool('autoSyncEnabled', true);
      final serverEnabled = readBool('desktopServerEnabled', false);
      final bindHost = readOptionalString('desktopServerBindHost') ?? '0.0.0.0';

      var serverPort = kDefaultDirectSyncPort;
      if (json.containsKey('desktopServerPort') &&
          json['desktopServerPort'] != null) {
        final rawPort = json['desktopServerPort'];
        if (rawPort is! int || rawPort < 0 || rawPort > 65535) {
          return null;
        }
        serverPort = rawPort;
      }

      final directEnabled = readBool('directEnabled', false);
      final relayEnabled = readBool('relayEnabled', false);

      var protocol = RelayProtocol.webdav;
      if (json.containsKey('relayProtocol') && json['relayProtocol'] != null) {
        final parsed = RelayProtocol.tryParse(json['relayProtocol']);
        if (parsed == null) {
          return null;
        }
        protocol = parsed;
      }

      return SyncClientConfig(
        autoSyncEnabled: autoSync,
        desktopServerEnabled: serverEnabled,
        desktopServerBindHost: bindHost,
        desktopServerPort: serverPort,
        directEnabled: directEnabled,
        directPeerUrl: readOptionalString('directPeerUrl'),
        directPeerDeviceId: readOptionalString('directPeerDeviceId'),
        directPeerDeviceName: readOptionalString('directPeerDeviceName'),
        directPeerVaultId: readOptionalString('directPeerVaultId'),
        relayEnabled: relayEnabled,
        relayProtocol: protocol,
        relayEndpoint: readOptionalString('relayEndpoint'),
        relayUsername: readOptionalString('relayUsername'),
        relayBucket: readOptionalString('relayBucket'),
        relayRegion: readOptionalString('relayRegion') ?? 'us-east-1',
        relayKeyPrefix: readOptionalString('relayKeyPrefix') ?? 'blink',
        relayUsePathStyle: readBool('relayUsePathStyle', true),
        excludePrivateFromRelay: readBool('excludePrivateFromRelay', true),
      );
    } on FormatException {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SyncClientConfig &&
          autoSyncEnabled == other.autoSyncEnabled &&
          desktopServerEnabled == other.desktopServerEnabled &&
          desktopServerBindHost == other.desktopServerBindHost &&
          desktopServerPort == other.desktopServerPort &&
          directEnabled == other.directEnabled &&
          directPeerUrl == other.directPeerUrl &&
          directPeerDeviceId == other.directPeerDeviceId &&
          directPeerDeviceName == other.directPeerDeviceName &&
          directPeerVaultId == other.directPeerVaultId &&
          relayEnabled == other.relayEnabled &&
          relayProtocol == other.relayProtocol &&
          relayEndpoint == other.relayEndpoint &&
          relayUsername == other.relayUsername &&
          relayBucket == other.relayBucket &&
          relayRegion == other.relayRegion &&
          relayKeyPrefix == other.relayKeyPrefix &&
          relayUsePathStyle == other.relayUsePathStyle &&
          excludePrivateFromRelay == other.excludePrivateFromRelay;

  @override
  int get hashCode => Object.hash(
    autoSyncEnabled,
    desktopServerEnabled,
    desktopServerBindHost,
    desktopServerPort,
    directEnabled,
    directPeerUrl,
    directPeerDeviceId,
    directPeerDeviceName,
    directPeerVaultId,
    relayEnabled,
    relayProtocol,
    relayEndpoint,
    relayUsername,
    relayBucket,
    relayRegion,
    relayKeyPrefix,
    relayUsePathStyle,
    excludePrivateFromRelay,
  );
}

/// Outcome of loading `<dataRoot>/settings/sync.json`.
class SyncSettingsLoadResult {
  const SyncSettingsLoadResult({
    required this.config,
    required this.recoveredFromCorrupt,
    this.preservedCorruptFile,
  });

  final SyncClientConfig config;
  final bool recoveredFromCorrupt;
  final File? preservedCorruptFile;
}

/// Outcome of loading a single vault's sync configuration from
/// `<dataRoot>/settings/sync.json` (supporting transparent v1 -> v2 upgrade).
class VaultSyncSettingsLoadResult {
  const VaultSyncSettingsLoadResult({
    required this.config,
    required this.recoveredFromCorrupt,
    this.preservedCorruptFile,
    this.isLegacyOwner = false,
    this.migratedFromV1 = false,
  });

  final SyncClientConfig config;
  final bool recoveredFromCorrupt;
  final File? preservedCorruptFile;

  /// `true` when this vault claimed legacy v1 sync settings and should run
  /// idempotent one-time unscoped -> vault-scoped secret key migration.
  final bool isLegacyOwner;

  /// `true` when this call upgraded an on-disk v1 `sync.json` file to v2.
  final bool migratedFromV1;
}

class _ParsedSyncSettingsDocument {
  const _ParsedSyncSettingsDocument.v1(this.legacyConfig)
    : version = 1,
      legacyOwnerVaultId = null,
      vaults = const <String, SyncClientConfig>{};

  const _ParsedSyncSettingsDocument.v2({
    required this.legacyOwnerVaultId,
    required this.vaults,
  }) : version = 2,
       legacyConfig = null;

  final int version;
  final SyncClientConfig? legacyConfig;
  final String? legacyOwnerVaultId;
  final Map<String, SyncClientConfig> vaults;
}

/// Atomic persistence store for non-secret `<dataRoot>/settings/sync.json`
/// with per-vault v2 isolation, transparent v1 -> v2 migration, and
/// corrupt-file preservation (`INV-07`, `INV-08`).
class SyncSettingsStore {
  SyncSettingsStore({required this.file, DateTime Function()? nowUtc})
    : _nowUtc = nowUtc ?? (() => DateTime.now().toUtc());

  static const int currentVersion = 2;

  final File file;
  final DateTime Function() _nowUtc;

  static _ParsedSyncSettingsDocument? _tryParseDocument(
    Map<String, Object?> data,
  ) {
    if (data.containsKey('version') && data['version'] != null) {
      final rawVersion = data['version'];
      if (rawVersion != currentVersion) {
        return null;
      }
      String? legacyOwner;
      if (data.containsKey('legacyOwnerVaultId') &&
          data['legacyOwnerVaultId'] != null) {
        final rawOwner = data['legacyOwnerVaultId'];
        if (rawOwner is! String) {
          return null;
        }
        final trimmed = rawOwner.trim();
        legacyOwner = trimmed.isEmpty ? null : trimmed;
      }
      final rawVaults = data['vaults'];
      if (rawVaults is! Map) {
        return null;
      }
      final parsedVaults = <String, SyncClientConfig>{};
      for (final entry in rawVaults.entries) {
        final rawKey = entry.key;
        final rawValue = entry.value;
        if (rawKey is! String || rawKey.trim().isEmpty || rawValue is! Map) {
          return null;
        }
        final typedMap = <String, Object?>{};
        for (final kv in rawValue.entries) {
          if (kv.key is! String) {
            return null;
          }
          typedMap[kv.key as String] = kv.value;
        }
        final cfg = SyncClientConfig.tryFromJson(typedMap);
        if (cfg == null) {
          return null;
        }
        parsedVaults[rawKey.trim()] = cfg;
      }
      return _ParsedSyncSettingsDocument.v2(
        legacyOwnerVaultId: legacyOwner,
        vaults: parsedVaults,
      );
    }

    final legacy = SyncClientConfig.tryFromJson(data);
    if (legacy == null) {
      return null;
    }
    return _ParsedSyncSettingsDocument.v1(legacy);
  }

  void _writeV2Sync({
    required Map<String, SyncClientConfig> vaults,
    String? legacyOwnerVaultId,
  }) {
    final trimmedOwner = legacyOwnerVaultId?.trim();
    final payloadMap = <String, Object?>{
      'version': currentVersion,
      if (trimmedOwner != null && trimmedOwner.isNotEmpty)
        'legacyOwnerVaultId': trimmedOwner,
      'vaults': <String, Object?>{
        for (final entry in vaults.entries) entry.key: entry.value.toJson(),
      },
    };
    const encoder = JsonEncoder.withIndent('  ');
    writeStringAtomicallySync(file, '${encoder.convert(payloadMap)}\n');
  }

  /// Loads legacy or unattached baseline sync configuration.
  ///
  /// For v2 multi-vault files, returns the legacy owner's config if present,
  /// else the single stored vault's config, else defaults.
  SyncSettingsLoadResult loadSync() {
    final jsonResult = readJsonObjectOrDefaultSync(file, nowUtc: _nowUtc);
    if (jsonResult.wasCorrupt) {
      return SyncSettingsLoadResult(
        config: const SyncClientConfig(),
        recoveredFromCorrupt: true,
        preservedCorruptFile: jsonResult.preservedCorruptFile,
      );
    }
    if (!jsonResult.exists) {
      return const SyncSettingsLoadResult(
        config: SyncClientConfig(),
        recoveredFromCorrupt: false,
      );
    }
    final doc = _tryParseDocument(jsonResult.data);
    if (doc == null) {
      final preserved = file.existsSync()
          ? preserveCorruptFileSync(file, nowUtc: _nowUtc)
          : null;
      return SyncSettingsLoadResult(
        config: const SyncClientConfig(),
        recoveredFromCorrupt: true,
        preservedCorruptFile: preserved,
      );
    }
    if (doc.version == 1) {
      return SyncSettingsLoadResult(
        config: doc.legacyConfig!,
        recoveredFromCorrupt: false,
      );
    }
    final owner = doc.legacyOwnerVaultId;
    if (owner != null && doc.vaults.containsKey(owner)) {
      return SyncSettingsLoadResult(
        config: doc.vaults[owner]!,
        recoveredFromCorrupt: false,
      );
    }
    if (doc.vaults.length == 1) {
      return SyncSettingsLoadResult(
        config: doc.vaults.values.first,
        recoveredFromCorrupt: false,
      );
    }
    return const SyncSettingsLoadResult(
      config: SyncClientConfig(),
      recoveredFromCorrupt: false,
    );
  }

  /// Writes a legacy flat v1 configuration file (kept for backward
  /// compatibility with single-vault/unattached callers and tests).
  void saveSync(SyncClientConfig config) {
    const encoder = JsonEncoder.withIndent('  ');
    final payload = '${encoder.convert(config.toJson())}\n';
    writeStringAtomicallySync(file, payload);
  }

  /// Loads sync configuration scoped to [vaultId].
  ///
  /// When an on-disk v1 flat `sync.json` is encountered for the first time,
  /// [vaultId] claims ownership as `legacyOwnerVaultId`, receives the v1
  /// settings, and (when [migrateV1] is `true`) atomically upgrades `sync.json`
  /// to v2 so subsequent vaults never inherit vault #1's config.
  VaultSyncSettingsLoadResult loadForVaultSync(
    String vaultId, {
    bool migrateV1 = true,
  }) {
    final trimmedVaultId = vaultId.trim();
    if (trimmedVaultId.isEmpty) {
      return const VaultSyncSettingsLoadResult(
        config: SyncClientConfig(),
        recoveredFromCorrupt: false,
      );
    }
    final jsonResult = readJsonObjectOrDefaultSync(file, nowUtc: _nowUtc);
    if (jsonResult.wasCorrupt) {
      return VaultSyncSettingsLoadResult(
        config: const SyncClientConfig(),
        recoveredFromCorrupt: true,
        preservedCorruptFile: jsonResult.preservedCorruptFile,
      );
    }
    if (!jsonResult.exists) {
      return const VaultSyncSettingsLoadResult(
        config: SyncClientConfig(),
        recoveredFromCorrupt: false,
      );
    }
    final doc = _tryParseDocument(jsonResult.data);
    if (doc == null) {
      final preserved = file.existsSync()
          ? preserveCorruptFileSync(file, nowUtc: _nowUtc)
          : null;
      return VaultSyncSettingsLoadResult(
        config: const SyncClientConfig(),
        recoveredFromCorrupt: true,
        preservedCorruptFile: preserved,
      );
    }
    if (doc.version == 1) {
      final inherited = doc.legacyConfig!;
      if (migrateV1) {
        _writeV2Sync(
          vaults: <String, SyncClientConfig>{trimmedVaultId: inherited},
          legacyOwnerVaultId: trimmedVaultId,
        );
      }
      return VaultSyncSettingsLoadResult(
        config: inherited,
        recoveredFromCorrupt: false,
        isLegacyOwner: true,
        migratedFromV1: migrateV1,
      );
    }
    return VaultSyncSettingsLoadResult(
      config: doc.vaults[trimmedVaultId] ?? const SyncClientConfig(),
      recoveredFromCorrupt: false,
      isLegacyOwner: doc.legacyOwnerVaultId == trimmedVaultId,
    );
  }

  /// Atomically persists [config] for [vaultId] inside v2 `sync.json`,
  /// preserving all other vaults' independent configurations.
  void saveForVaultSync(String vaultId, SyncClientConfig config) {
    final trimmedVaultId = vaultId.trim();
    if (trimmedVaultId.isEmpty) {
      return;
    }
    final vaults = <String, SyncClientConfig>{};
    String? legacyOwner;
    if (file.existsSync()) {
      final jsonResult = readJsonObjectOrDefaultSync(file, nowUtc: _nowUtc);
      if (!jsonResult.wasCorrupt && jsonResult.exists) {
        final doc = _tryParseDocument(jsonResult.data);
        if (doc != null) {
          if (doc.version == 2) {
            vaults.addAll(doc.vaults);
            legacyOwner = doc.legacyOwnerVaultId;
          } else {
            legacyOwner = trimmedVaultId;
          }
        }
      }
    }
    vaults[trimmedVaultId] = config;
    _writeV2Sync(vaults: vaults, legacyOwnerVaultId: legacyOwner);
  }

  /// Removes [vaultId]'s entry from v2 `sync.json` without affecting other
  /// vaults' configurations.
  void deleteForVaultSync(String vaultId) {
    final trimmedVaultId = vaultId.trim();
    if (trimmedVaultId.isEmpty || !file.existsSync()) {
      return;
    }
    final jsonResult = readJsonObjectOrDefaultSync(file, nowUtc: _nowUtc);
    if (jsonResult.wasCorrupt || !jsonResult.exists) {
      return;
    }
    final doc = _tryParseDocument(jsonResult.data);
    if (doc == null || doc.version != 2) {
      return;
    }
    if (!doc.vaults.containsKey(trimmedVaultId)) {
      return;
    }
    final nextVaults = Map<String, SyncClientConfig>.from(doc.vaults)
      ..remove(trimmedVaultId);
    _writeV2Sync(
      vaults: nextVaults,
      legacyOwnerVaultId: doc.legacyOwnerVaultId,
    );
  }

  /// Pure read-only check for whether sync (direct, relay, or desktop host) is
  /// enabled for [vaultId] in `sync.json`. Never writes or renames files.
  bool isSyncEnabledForVaultSync(String? vaultId) {
    final trimmedVaultId = vaultId?.trim() ?? '';
    if (trimmedVaultId.isEmpty || !file.existsSync()) {
      return false;
    }
    try {
      final raw = file.readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return false;
      }
      final typed = <String, Object?>{};
      for (final entry in decoded.entries) {
        if (entry.key is! String) {
          return false;
        }
        typed[entry.key as String] = entry.value;
      }
      final doc = _tryParseDocument(typed);
      if (doc == null) {
        return false;
      }
      final SyncClientConfig? cfg;
      if (doc.version == 1) {
        cfg = doc.legacyConfig;
      } else {
        cfg = doc.vaults[trimmedVaultId];
      }
      if (cfg == null) {
        return false;
      }
      return cfg.directEnabled || cfg.relayEnabled || cfg.desktopServerEnabled;
    } catch (_) {
      return false;
    }
  }
}

/// In-memory bundle of relay credentials loaded on demand from [BlinkSecretStore].
@immutable
class RelaySecrets {
  const RelaySecrets({
    this.masterKey,
    this.webdavPassword,
    this.webdavBearerToken,
    this.s3AccessKeyId,
    this.s3SecretAccessKey,
    this.s3SessionToken,
  });

  final SyncMasterKey? masterKey;
  final String? webdavPassword;
  final String? webdavBearerToken;
  final String? s3AccessKeyId;
  final String? s3SecretAccessKey;
  final String? s3SessionToken;
}

typedef RelayStoreFactory = RelayObjectStore Function(
  SyncClientConfig config,
  RelaySecrets secrets,
);

/// Per-file on-demand download status for format 2 mobile placeholder media
/// and ebooks (`FR-SYNC-003`, `INV-11`).
@immutable
class FileContentTransferState {
  const FileContentTransferState({
    required this.fileId,
    required this.downloadState,
    this.progress,
    this.errorCode,
    this.errorMessage,
  });

  final String fileId;
  final FileDownloadState downloadState;

  /// Optional `[0.0, 1.0]` download fraction (`null` = indeterminate).
  final double? progress;
  final BlinkErrorCode? errorCode;
  final String? errorMessage;

  bool get isPlaceholder => downloadState == FileDownloadState.placeholder;
  bool get isDownloading => downloadState == FileDownloadState.downloading;
  bool get isDownloaded => downloadState == FileDownloadState.downloaded;
  bool get hasError => errorMessage != null && errorMessage!.isNotEmpty;
}

/// Outcome of releasing a synced non-textual file's local disk copy
/// (`FileSyncEngine.evictLocalCopy`, `FR-SYNC-003`).
@immutable
class FileEvictResult {
  const FileEvictResult({
    required this.evicted,
    this.errorCode,
    this.errorMessage,
  });

  final bool evicted;
  final BlinkErrorCode? errorCode;
  final String? errorMessage;
}

/// Client-side M5 format 2 sync orchestrator (`INV-01`..`INV-11`, `DEC-032`).
///
/// Manages:
/// - OS-native secret storage via [BlinkSecretStore] (zero secrets in vault)
/// - Desktop embedded [FileDirectShelfServer] + [LanDiscovery] (`mdns_dart`, protocol v3)
/// - Auto & manual bidirectional file-level sync over Channel A (Direct LAN/Tailscale v3)
///   and Channel B (E2EE WebDAV/S3 async relay v3 with `#private` exclusion ON)
/// - Real-time SSE wakeup, debounced post-write sync, and app-resume sync
/// - Mobile on-demand placeholder downloads, local copy eviction, and oversized-file notices
/// - Honest [BlinkSyncUiStatus] reporting and dual-copy conflict resolution
class BlinkSyncController extends ChangeNotifier {
  BlinkSyncController({
    required this.paths,
    required this.expectedChannel,
    BlinkSecretStore? secretStore,
    SyncSettingsStore? settingsStore,
    LanDiscovery? lanDiscovery,
    AndroidPlatformBridge androidBridge = const AndroidPlatformBridge(),
    RelayStoreFactory? relayStoreFactory,
    this.isQuiet = false,
    bool? isMobilePlatform,
    this.enableSseWakeup = true,
    this.writeDebounce = const Duration(milliseconds: 1200),
    this.sseReconnectBaseDelay = const Duration(seconds: 2),
    this.directRequestTimeout = const Duration(seconds: 10),
    this.detachWaitTimeout = const Duration(seconds: 2),
    this.onVaultDataChanged,
  }) : secretStore =
           secretStore ??
           createDefaultBlinkSecretStore(
             paths: paths,
             channel: expectedChannel,
             quietOverride: isQuiet,
             androidBridge: androidBridge,
           ),
       settingsStore =
           settingsStore ?? SyncSettingsStore(file: paths.syncSettingsFile),
       _lanDiscovery = lanDiscovery ?? LanDiscovery(enabled: !isQuiet),
       _androidBridge = androidBridge,
       _relayStoreFactory = relayStoreFactory ?? _defaultRelayStoreFactory,
       isMobile = isMobilePlatform ?? (Platform.isAndroid || Platform.isIOS);

  final BlinkPaths paths;
  final BlinkChannel expectedChannel;
  final BlinkSecretStore secretStore;
  final SyncSettingsStore settingsStore;
  final LanDiscovery _lanDiscovery;
  final AndroidPlatformBridge _androidBridge;
  final RelayStoreFactory _relayStoreFactory;
  final bool isQuiet;
  final bool isMobile;
  final bool enableSseWakeup;
  final Duration writeDebounce;
  final Duration sseReconnectBaseDelay;
  final Duration directRequestTimeout;
  final Duration detachWaitTimeout;
  final VoidCallback? onVaultDataChanged;

  final SyncCrypto _crypto = SyncCrypto();

  FileVault? _fileVault;
  String? _activeVaultId;
  String? _activeVaultDisplayName;
  FileSyncEngine? _fileSyncEngine;
  bool _ownsFileSyncEngine = false;
  SyncTransport? _overrideFileSyncTransport;
  int _attachGeneration = 0;
  Future<void>? _pendingFileVaultAttach;
  FileVault? _pendingTargetFileVault;
  StreamSubscription<int>? _fileSeqSub;
  StreamSubscription<VaultRulesConfig>? _fileRulesSub;
  StreamSubscription<ScanReport>? _fileReconcileSub;
  bool _captureInFlight = false;
  List<OversizedSyncSkippedFile> _oversizedSkippedFiles =
      const <OversizedSyncSkippedFile>[];
  final Map<String, FileContentTransferState> _fileTransferStates =
      <String, FileContentTransferState>{};
  final Map<String, Future<VaultFileRecord?>> _inFlightFileDownloads =
      <String, Future<VaultFileRecord?>>{};
  final Set<String> _activeDownloadFileIds = <String>{};
  final Set<String> _onDemandDownloadedFileIds = <String>{};
  FileDirectShelfServer? _server;
  bool _initialized = false;
  bool _isStopping = false;
  bool _isDisposed = false;

  SyncClientConfig _config = const SyncClientConfig();
  bool _recoveredCorruptSyncSettings = false;

  BlinkSyncUiStatus _uiStatus = BlinkSyncUiStatus.unconfigured;
  int _pendingOutboxCount = 0;
  int _openConflictCount = 0;
  int _lastObservedSeqId = 0;
  int _lastObservedRemoteSeq = 0;
  DateTime? _lastSyncedAtUtc;
  List<SyncConflict> _openConflicts = const <SyncConflict>[];
  List<SyncDeviceRecord> _pairedDevices = const <SyncDeviceRecord>[];
  List<DiscoveredLanPeer> _discoveredPeers = const <DiscoveredLanPeer>[];
  List<String> _localHostAddresses = const <String>[];
  PairingCodeInfo? _activePairingCode;

  bool _isSyncing = false;
  bool _isDiscoveringPeers = false;
  bool _hasDirectDeviceToken = false;
  bool _hasRelayMasterKey = false;
  String? _relayMasterKeyId;
  bool _hasWebDavCredentials = false;
  bool _hasS3Credentials = false;
  String? _activeChannelLabel;
  BlinkErrorCode? _lastErrorCode;
  String? _lastErrorMessage;
  int _lastSkippedPrivateCount = 0;
  FileSyncRunResult? _lastRunResult;

  Future<FileSyncRunResult?>? _syncInFlight;
  Future<FileSyncRunResult?>? _followUpSyncFuture;
  bool _followUpManual = false;
  Timer? _writeDebounceTimer;
  Timer? _sseReconnectTimer;
  int _sseReconnectAttempt = 0;
  int _sseGeneration = 0;
  StreamSubscription<int>? _sseSub;
  DirectShelfTransport? _sseTransport;

  SyncClientConfig get config => _config;
  FileVault? get fileVault => _fileVault;
  FileSyncEngine? get fileSyncEngine => _fileSyncEngine;

  /// Stable `vault_id` of the currently attached format 2 vault.
  String? get activeVaultId => _activeVaultId;

  /// Optional user-facing display name of the currently attached vault.
  String? get activeVaultDisplayName => _activeVaultDisplayName;

  /// Updates the display name shown for the currently attached vault (for
  /// example after renaming a vault in Settings) without re-attaching.
  void setActiveVaultDisplayName(String? displayName) {
    final trimmed = displayName?.trim();
    final normalized = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    if (_activeVaultDisplayName == normalized) {
      return;
    }
    _activeVaultDisplayName = normalized;
    _safeNotify();
  }

  /// Returns whether sync is enabled for [vaultId] (either the live active
  /// vault or an inactive vault persisted in `sync.json`), without writing to
  /// disk. Used by cross-vault task toggling to decide whether to record sync
  /// outbox ops.
  bool isSyncEnabledForVault(String? vaultId) {
    final trimmed = vaultId?.trim() ?? '';
    if (trimmed.isEmpty) {
      return false;
    }
    if (trimmed == _activeVaultId) {
      return _config.directEnabled ||
          _config.relayEnabled ||
          _config.desktopServerEnabled;
    }
    return settingsStore.isSyncEnabledForVaultSync(trimmed);
  }

  bool get hasOpenFileVault => _fileVault != null && _fileVault!.isOpen;
  bool get hasFormat2SyncOccurred =>
      _fileSyncEngine?.hasFormat2SyncOccurred ?? false;
  Set<String> get downloadingFileIds =>
      Set<String>.unmodifiable(_activeDownloadFileIds);
  int get mobileOnDemandThresholdBytes =>
      _fileSyncEngine?.config.mobileOnDemandThresholdBytes ??
      const FileSyncConfig().mobileOnDemandThresholdBytes;

  /// Effective single-file sync size protection limit in bytes (`0` = unlimited).
  int get syncMaxFileSizeBytes =>
      _fileSyncEngine?.effectiveMaxFileSizeBytes ??
      _fileVault?.rules.syncMaxFileSizeBytes ??
      defaultSyncMaxFileSizeBytes;

  /// Honest list of local/remote files skipped for sync due to the single-file
  /// size limit (`INV-11`).
  List<OversizedSyncSkippedFile> get oversizedSkippedFiles =>
      _oversizedSkippedFiles;

  int get oversizedSkippedCount => _oversizedSkippedFiles.length;

  /// Refreshes [oversizedSkippedFiles] from the attached [FileSyncEngine].
  void refreshOversizedSkippedFiles() {
    final engine = _fileSyncEngine;
    final vault = _fileVault;
    if (engine == null || vault == null || !vault.isOpen) {
      if (_oversizedSkippedFiles.isNotEmpty) {
        _oversizedSkippedFiles = const <OversizedSyncSkippedFile>[];
        _safeNotify();
      }
      return;
    }
    _oversizedSkippedFiles = engine.listOversizedSkippedFiles();
    _safeNotify();
  }

  bool get recoveredCorruptSyncSettings => _recoveredCorruptSyncSettings;
  BlinkSyncUiStatus get uiStatus => _uiStatus;
  int get pendingOutboxCount => _pendingOutboxCount;
  int get openConflictCount => _openConflictCount;
  List<SyncConflict> get openConflicts => _openConflicts;
  DateTime? get lastSyncedAtUtc => _lastSyncedAtUtc;
  bool get isSyncing => _isSyncing;
  bool get isHostRunning => _server?.isRunning ?? false;
  bool get isLanAdvertising => _lanDiscovery.isAdvertising;
  bool get isDiscoveringPeers => _isDiscoveringPeers;
  String? get activeChannelLabel => _activeChannelLabel;
  BlinkErrorCode? get lastErrorCode => _lastErrorCode;
  String? get lastErrorMessage => _lastErrorMessage;
  int get lastSkippedPrivateCount => _lastSkippedPrivateCount;
  FileSyncRunResult? get lastRunResult => _lastRunResult;
  List<SyncDeviceRecord> get pairedDevices => _pairedDevices;
  List<DiscoveredLanPeer> get discoveredPeers => _discoveredPeers;
  List<String> get localHostAddresses => _localHostAddresses;
  int? get activeServerPort =>
      _server?.isRunning == true ? _server!.port : null;
  Uri? get activeServerBaseUri =>
      _server?.isRunning == true ? _server!.baseUri : null;
  bool get hasDirectDeviceToken => _hasDirectDeviceToken;
  bool get hasRelayMasterKey => _hasRelayMasterKey;
  String? get relayMasterKeyId => _relayMasterKeyId;
  bool get hasWebDavCredentials => _hasWebDavCredentials;
  bool get hasS3Credentials => _hasS3Credentials;
  bool get hasRelayCredentials => _hasWebDavCredentials || _hasS3Credentials;

  PairingCodeInfo? get activePairingCode {
    final code = _activePairingCode;
    if (code == null || code.isExpiredAt(DateTime.now().toUtc())) {
      return null;
    }
    return code;
  }

  bool get isDirectConfigured =>
      _config.directEnabled &&
      (_config.directPeerUrl?.trim().isNotEmpty ?? false) &&
      _hasDirectDeviceToken;

  bool get isRelayConfigured =>
      _config.relayEnabled &&
      (_config.relayEndpoint?.trim().isNotEmpty ?? false) &&
      _hasRelayMasterKey;

  bool get isConfigured => isDirectConfigured || isRelayConfigured;

  /// Loads persisted non-secret config (`sync.json`) and checks secret-store
  /// key presence without touching `<BLINK_VAULT_DIR>` (`INV-08`).
  Future<void> initialize() async {
    if (_initialized) {
      return;
    }
    _initialized = true;
    final loaded = settingsStore.loadSync();
    _config = loaded.config;
    _recoveredCorruptSyncSettings = loaded.recoveredFromCorrupt;
    await _refreshSecretMetadata();
    _recomputeBaselineStatus();
    _safeNotify();
  }

  /// Binds an open format 2 [FileVault] and its [FileSyncEngine], loads its
  /// vault-scoped sync config and OS secrets (performing one-time v1 -> v2
  /// settings/secret migration if applicable), starts desktop host if enabled,
  /// connects SSE wakeup if paired, and runs non-blocking startup auto-sync
  /// (`FR-SYNC-003`, `INV-03`, `INV-04`, `INV-11`).
  ///
  /// Protected by monotonic [_attachGeneration] so concurrent or superseded
  /// calls never leak an owned [FileSyncEngine], HTTP server, or subscription.
  Future<void> attachFileVault(
    FileVault? vault, {
    FileSyncEngine? engine,
    SyncTransport? transport,
    FileSyncConfig? config,
    String? vaultDisplayName,
    bool startServices = true,
  }) {
    final gen = ++_attachGeneration;
    _pendingTargetFileVault = vault;
    final future = _attachFileVaultInternal(
      vault,
      generation: gen,
      engine: engine,
      transport: transport,
      config: config,
      vaultDisplayName: vaultDisplayName,
      startServices: startServices,
    );
    _pendingFileVaultAttach = future;
    future.whenComplete(() {
      if (identical(_pendingFileVaultAttach, future)) {
        _pendingFileVaultAttach = null;
        _pendingTargetFileVault = null;
      }
    });
    return future;
  }

  Future<void> _attachFileVaultInternal(
    FileVault? vault, {
    required int generation,
    FileSyncEngine? engine,
    SyncTransport? transport,
    FileSyncConfig? config,
    String? vaultDisplayName,
    bool startServices = true,
  }) async {
    if (!_initialized) {
      await initialize();
    }
    if (_isDisposed || generation != _attachGeneration) {
      return;
    }
    await _detachCurrentVault();
    if (_isDisposed || generation != _attachGeneration) {
      return;
    }
    _isStopping = false;

    if (vault == null || !vault.isOpen) {
      _resetDetachedState();
      _recomputeBaselineStatus();
      _safeNotify();
      return;
    }

    final bound = await _bindVaultConfigAndSecrets(
      vault.meta.vaultId,
      displayName: vaultDisplayName,
      generation: generation,
    );
    if (!bound ||
        _isDisposed ||
        _isStopping ||
        generation != _attachGeneration ||
        !vault.isOpen) {
      return;
    }

    final FileSyncEngine nextEngine;
    final bool ownsEngine;
    if (engine != null) {
      nextEngine = engine;
      ownsEngine = false;
      if (transport != null) {
        engine.attachDefaultTransport(transport);
      }
    } else {
      nextEngine = FileSyncEngine(
        vault: vault,
        config:
            config ??
            FileSyncConfig(
              deviceProfile: isMobile
                  ? FileSyncDeviceProfile.mobile
                  : FileSyncDeviceProfile.desktop,
              blockPrivateRelay: _config.excludePrivateFromRelay,
            ),
        defaultTransport: transport,
      );
      ownsEngine = true;
    }

    final snapshot = nextEngine.getSyncStatus();
    final conflicts = await nextEngine.listOpenConflicts();
    if (_isDisposed ||
        _isStopping ||
        generation != _attachGeneration ||
        !vault.isOpen) {
      if (ownsEngine) {
        await nextEngine.dispose();
      }
      return;
    }
    final devices = await nextEngine.listDevices();
    if (_isDisposed ||
        _isStopping ||
        generation != _attachGeneration ||
        !vault.isOpen) {
      if (ownsEngine) {
        await nextEngine.dispose();
      }
      return;
    }

    // Defensive cleanup in case an older engine/sub somehow remained bound.
    await _detachFileSyncEngine();
    if (_isDisposed ||
        _isStopping ||
        generation != _attachGeneration ||
        !vault.isOpen) {
      if (ownsEngine) {
        await nextEngine.dispose();
      }
      return;
    }

    _fileVault = vault;
    _fileSyncEngine = nextEngine;
    _ownsFileSyncEngine = ownsEngine;
    _overrideFileSyncTransport = transport;
    _pendingOutboxCount = snapshot.pendingOutboxCount;
    _openConflictCount = snapshot.openConflictCount;
    _lastObservedSeqId = snapshot.latestSeqId;
    _lastSyncedAtUtc = snapshot.lastSyncedAtUtc;
    _openConflicts = conflicts;
    _pairedDevices = devices;
    _oversizedSkippedFiles = nextEngine.listOversizedSkippedFiles();

    _subscribeFileSeqStream(nextEngine, generation: generation);

    _fileRulesSub = vault.rulesChanges.listen((_) {
      if (_isDisposed ||
          _isStopping ||
          generation != _attachGeneration ||
          !identical(_fileSyncEngine, nextEngine) ||
          _fileVault == null ||
          !_fileVault!.isOpen) {
        return;
      }
      _oversizedSkippedFiles = nextEngine.listOversizedSkippedFiles();
      _safeNotify();
    }, onError: (_) {});

    _fileReconcileSub = vault.reconcileReports.listen((report) {
      if (_isDisposed ||
          _isStopping ||
          generation != _attachGeneration ||
          !identical(_fileSyncEngine, nextEngine) ||
          _fileVault == null ||
          !_fileVault!.isOpen) {
        return;
      }
      _oversizedSkippedFiles = nextEngine.listOversizedSkippedFiles();
      _safeNotify();
      final hasDiskChanges =
          report.added > 0 ||
          report.modified > 0 ||
          report.moved > 0 ||
          report.deleted > 0;
      if (hasDiskChanges && !_isSyncing && (isHostRunning || isConfigured)) {
        unawaited(
          _captureLocalChangesSafely(nextEngine, generation: generation),
        );
      }
    }, onError: (_) {});

    if (startServices && !isMobile && _config.desktopServerEnabled) {
      await _startDesktopHostInternal(generation: generation);
      if (_isDisposed || _isStopping || generation != _attachGeneration) {
        return;
      }
    }

    _recomputeBaselineStatus();
    _safeNotify();

    if (startServices && isDirectConfigured) {
      _startSseWakeupLoop();
    }
    if (startServices && _config.autoSyncEnabled && isConfigured) {
      unawaited(syncNow(manual: false));
    }
  }

  void _subscribeFileSeqStream(
    FileSyncEngine engine, {
    required int generation,
  }) {
    _fileSeqSub = engine.seqStream.listen((_) {
      if (_isDisposed ||
          _isStopping ||
          generation != _attachGeneration ||
          !identical(_fileSyncEngine, engine) ||
          _fileVault == null ||
          !_fileVault!.isOpen) {
        return;
      }
      final prevSeq = _lastObservedSeqId;
      final prevPending = _pendingOutboxCount;
      final prevConflictCount = _openConflictCount;
      final next = engine.getSyncStatus();
      final localAdvanced =
          !_isSyncing &&
          next.latestSeqId > prevSeq &&
          next.pendingOutboxCount > 0;
      final serverIngested =
          !_isSyncing &&
          (_server?.isRunning ?? false) &&
          next.latestSeqId > prevSeq &&
          next.pendingOutboxCount <= prevPending;

      _pendingOutboxCount = next.pendingOutboxCount;
      _openConflictCount = next.openConflictCount;
      _lastSyncedAtUtc = next.lastSyncedAtUtc;
      if (!_isSyncing) {
        _lastObservedSeqId = next.latestSeqId;
      }
      _oversizedSkippedFiles = engine.listOversizedSkippedFiles();

      if (!_isSyncing &&
          _openConflictCount > 0 &&
          _uiStatus != BlinkSyncUiStatus.deviceRevoked &&
          _uiStatus != BlinkSyncUiStatus.channelMismatch) {
        _uiStatus = BlinkSyncUiStatus.conflictPending;
      } else if (!_isSyncing &&
          _uiStatus != BlinkSyncUiStatus.deviceRevoked &&
          _uiStatus != BlinkSyncUiStatus.channelMismatch &&
          _uiStatus != BlinkSyncUiStatus.peerAsleep &&
          _uiStatus != BlinkSyncUiStatus.privacyBlocked) {
        _recomputeBaselineStatus();
      }

      if (next.openConflictCount != prevConflictCount || serverIngested) {
        unawaited(
          _refreshAfterSeqEvent(
            engine,
            generation: generation,
            notifyVaultChanged: serverIngested,
          ),
        );
      }

      if (localAdvanced &&
          _config.autoSyncEnabled &&
          isConfigured &&
          _uiStatus != BlinkSyncUiStatus.deviceRevoked) {
        _scheduleWriteDebouncedSync();
      }
      _safeNotify();
    }, onError: (_) {});
  }

  Future<void> _refreshAfterSeqEvent(
    FileSyncEngine engine, {
    required int generation,
    required bool notifyVaultChanged,
  }) async {
    try {
      final conflicts = await engine.listOpenConflicts();
      if (_isDisposed ||
          _isStopping ||
          generation != _attachGeneration ||
          !identical(_fileSyncEngine, engine) ||
          _fileVault == null ||
          !_fileVault!.isOpen) {
        return;
      }
      _openConflicts = conflicts;
      _openConflictCount = conflicts.length;
      if (!_isSyncing &&
          _openConflictCount > 0 &&
          _uiStatus != BlinkSyncUiStatus.deviceRevoked &&
          _uiStatus != BlinkSyncUiStatus.channelMismatch) {
        _uiStatus = BlinkSyncUiStatus.conflictPending;
      } else if (!_isSyncing &&
          _openConflictCount == 0 &&
          _uiStatus == BlinkSyncUiStatus.conflictPending) {
        _recomputeBaselineStatus();
      }
      _safeNotify();
      if (notifyVaultChanged) {
        onVaultDataChanged?.call();
      }
    } catch (_) {}
  }

  Future<void> _captureLocalChangesSafely(
    FileSyncEngine engine, {
    required int generation,
  }) async {
    if (_captureInFlight ||
        _isDisposed ||
        _isStopping ||
        generation != _attachGeneration ||
        !identical(_fileSyncEngine, engine) ||
        _fileVault == null ||
        !_fileVault!.isOpen) {
      return;
    }
    _captureInFlight = true;
    try {
      await engine.captureLocalChanges(opOrigin: 'external');
    } catch (_) {
    } finally {
      _captureInFlight = false;
    }
  }

  /// Ensures [vault] is attached to format 2 [FileSyncEngine] without replacing
  /// an already-attached custom engine, injected transport, or in-flight attach
  /// targeting the same [vault].
  Future<void> ensureFileVaultAttached(
    FileVault? vault, {
    String? vaultDisplayName,
    bool startServices = true,
  }) async {
    if (vault == null || !vault.isOpen) {
      if (_fileVault != null || _pendingTargetFileVault != null) {
        await attachFileVault(null);
      }
      return;
    }
    if (identical(_fileVault, vault) && _fileSyncEngine != null) {
      if (vaultDisplayName != null) {
        setActiveVaultDisplayName(vaultDisplayName);
      }
      return;
    }
    final inFlight = _pendingFileVaultAttach;
    if (inFlight != null && identical(_pendingTargetFileVault, vault)) {
      await inFlight;
      if (vaultDisplayName != null && identical(_fileVault, vault)) {
        setActiveVaultDisplayName(vaultDisplayName);
      }
      return;
    }
    await attachFileVault(
      vault,
      vaultDisplayName: vaultDisplayName,
      startServices: startServices,
    );
  }

  /// Attaches or clears an explicit [SyncTransport] override for format 2
  /// on-demand downloads (used by tests and direct transport injection).
  void attachFileSyncTransportOverride(SyncTransport? transport) {
    _overrideFileSyncTransport = transport;
    _fileSyncEngine?.attachDefaultTransport(transport);
  }

  /// Returns the current local materialization state for format 2 [fileId].
  FileDownloadState fileDownloadState(String fileId) {
    if (_activeDownloadFileIds.contains(fileId)) {
      return FileDownloadState.downloading;
    }
    final engine = _fileSyncEngine;
    final vault = _fileVault;
    if (engine == null || vault == null || !vault.isOpen) {
      return FileDownloadState.downloaded;
    }
    return engine.getFileDownloadState(fileId);
  }

  /// Returns full transfer status (including honest failure diagnostics) for
  /// format 2 [fileId] (`INV-11`).
  FileContentTransferState fileTransferState(String fileId) {
    final liveState = fileDownloadState(fileId);
    final cached = _fileTransferStates[fileId];
    if (liveState == FileDownloadState.downloading) {
      return FileContentTransferState(
        fileId: fileId,
        downloadState: FileDownloadState.downloading,
        progress: cached?.downloadState == FileDownloadState.downloading
            ? cached?.progress
            : null,
      );
    }
    if (liveState == FileDownloadState.downloaded) {
      return FileContentTransferState(
        fileId: fileId,
        downloadState: FileDownloadState.downloaded,
        progress: 1.0,
      );
    }
    return FileContentTransferState(
      fileId: fileId,
      downloadState: FileDownloadState.placeholder,
      errorCode: cached?.errorCode,
      errorMessage: cached?.errorMessage,
    );
  }

  bool isFilePlaceholder(String fileId) =>
      fileDownloadState(fileId) == FileDownloadState.placeholder;

  bool isFileDownloading(String fileId) =>
      fileDownloadState(fileId) == FileDownloadState.downloading;

  /// Lists active format 2 files currently deferred as mobile placeholders.
  List<VaultFileRecord> listPlaceholderFiles() {
    final engine = _fileSyncEngine;
    final vault = _fileVault;
    if (engine == null || vault == null || !vault.isOpen) {
      return const <VaultFileRecord>[];
    }
    return engine.listPlaceholderFiles();
  }

  /// Whether [file] is eligible for `释放本机副本` (`FR-SYNC-003`, `INV-01`).
  ///
  /// Strictly requires:
  /// 1. At least one format 2 sync cycle has occurred (`hasFormat2SyncOccurred`).
  /// 2. [file] is non-textual, active, downloaded, and present on disk.
  /// 3. The latest recorded history revision for [file] is confirmed from
  ///    remote sync (`RevisionOrigin.sync`) with matching SHA-256 and disk byte
  ///    size, ensuring local-only or locally modified files are NEVER evicted.
  bool canEvictLocalCopy(VaultFileRecord file) {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (vault == null || !vault.isOpen || engine == null) {
      return false;
    }
    if (!engine.hasFormat2SyncOccurred) {
      return false;
    }
    if (file.isDeleted || file.kind.isTextual) {
      return false;
    }
    if (fileDownloadState(file.fileId) != FileDownloadState.downloaded) {
      return false;
    }
    final diskFile = vault.layout.fileOf(file.osRelPath);
    if (!diskFile.existsSync()) {
      return false;
    }
    if (!_hasConfirmedRemoteSyncedCopy(vault, file, diskFile: diskFile)) {
      return false;
    }
    return file.byteSize >= mobileOnDemandThresholdBytes ||
        _onDemandDownloadedFileIds.contains(file.fileId);
  }

  static bool _hasConfirmedRemoteSyncedCopy(
    FileVault vault,
    VaultFileRecord file, {
    required File diskFile,
    String? verifiedDiskSha256,
  }) {
    final expectedSha = file.contentSha256;
    if (expectedSha == null || !isLowerHexSha256(expectedSha)) {
      return false;
    }
    int diskSize;
    try {
      diskSize = diskFile.lengthSync();
    } on FileSystemException {
      return false;
    }
    if (diskSize != file.byteSize) {
      return false;
    }
    if (verifiedDiskSha256 != null && verifiedDiskSha256 != expectedSha) {
      return false;
    }

    // 1. Must have a sync metadata record matching this exact content SHA-256
    //    and zero pending local `file.put` ops in `outbox_ops`.
    final metaRows = vault.mainDatabase.select(
      'SELECT last_known_sha256, last_known_deleted, last_content_device_id, '
      'last_content_client_op_id '
      'FROM file_sync_meta WHERE file_id = ? LIMIT 1',
      <Object?>[file.fileId],
    );
    if (metaRows.isEmpty) {
      return false;
    }
    final meta = metaRows.first;
    final lastKnownSha = meta['last_known_sha256'] as String?;
    final lastKnownDeleted = (meta['last_known_deleted'] as int? ?? 0) != 0;
    final lastContentDeviceId = meta['last_content_device_id'] as String? ?? '';
    final lastContentClientOpId =
        meta['last_content_client_op_id'] as String? ?? '';
    if (lastKnownDeleted || lastKnownSha != expectedSha) {
      return false;
    }
    final hasPendingPut = vault.mainDatabase.select(
      "SELECT 1 FROM outbox_ops WHERE entity_type = ? AND entity_id = ? "
      "AND op_type = ? AND status = 'pending' LIMIT 1",
      <Object?>[
        FileSyncEntityTypes.vaultFile,
        file.fileId,
        FileSyncOpTypes.filePut,
      ],
    ).isNotEmpty;
    if (hasPendingPut) {
      return false;
    }

    // 2a. Received from another synced device (pulled directly or on demand).
    if (lastContentDeviceId.isNotEmpty &&
        lastContentDeviceId != vault.deviceId) {
      final latestRev = vault.history.latestRevision(file.fileId);
      if (latestRev == null ||
          latestRev.origin != RevisionOrigin.sync ||
          latestRev.sha256 != expectedSha ||
          latestRev.byteSize != diskSize) {
        return false;
      }
      return true;
    }

    // 2b. Created/edited on this device and confirmed pushed (`status = 'sent'`).
    if (lastContentClientOpId.isNotEmpty) {
      final sentRows = vault.mainDatabase.select(
        "SELECT 1 FROM outbox_ops WHERE entity_type = ? AND entity_id = ? "
        "AND op_type = ? AND client_op_id = ? AND status = 'sent' LIMIT 1",
        <Object?>[
          FileSyncEntityTypes.vaultFile,
          file.fileId,
          FileSyncOpTypes.filePut,
          lastContentClientOpId,
        ],
      );
      if (sentRows.isNotEmpty) {
        return true;
      }
    }

    return false;
  }

  bool _isFilePrivateForSync(
    FileVault vault,
    FileSyncEngine engine,
    String fileId,
  ) {
    if (engine.getFilePrivacy(fileId).level == PrivacyLevel.private) {
      return true;
    }
    final record = vault.index.byId(fileId);
    if (record != null &&
        (vault.privacy.getPrivacy(fileId).isPrivate ||
            vault.privacy.isPathInPrivateFolder(record.osRelPath))) {
      return true;
    }
    return false;
  }

  bool _shouldBlockPrivateRelayDownload(
    FileVault vault,
    FileSyncEngine engine,
    String fileId, {
    SyncTransport? transport,
    SyncClientConfig? configOverride,
  }) {
    if (!_isFilePrivateForSync(vault, engine, fileId)) {
      return false;
    }
    final activeConfig = configOverride ?? _config;
    return activeConfig.excludePrivateFromRelay ||
        engine.config.blockPrivateRelay ||
        (transport?.excludesPrivateOps ?? false);
  }

  void clearFileTransferError(String fileId) {
    final existing = _fileTransferStates[fileId];
    if (existing == null || !existing.hasError) {
      return;
    }
    _fileTransferStates.remove(fileId);
    _safeNotify();
  }

  /// Downloads verified file content on demand for placeholder [fileId] via
  /// [FileSyncEngine.downloadFileContent] (`FR-SYNC-003`, `INV-03`, `INV-11`).
  ///
  /// Coalesces concurrent requests for the same [fileId] and records honest
  /// per-file errors for `重试` UI without masking failures.
  Future<VaultFileRecord?> downloadFileContent(
    String fileId, {
    SyncTransport? transport,
  }) {
    final existing = _inFlightFileDownloads[fileId];
    if (existing != null) {
      return existing;
    }
    final future = _runDownloadFileContent(fileId, transport: transport);
    _inFlightFileDownloads[fileId] = future;
    future.whenComplete(() {
      if (identical(_inFlightFileDownloads[fileId], future)) {
        _inFlightFileDownloads.remove(fileId);
      }
    });
    return future;
  }

  Future<VaultFileRecord?> _runDownloadFileContent(
    String fileId, {
    SyncTransport? transport,
  }) async {
    final generation = _attachGeneration;
    final configSnapshot = _config;
    final directConfiguredSnapshot = isDirectConfigured;
    final relayConfiguredSnapshot = isRelayConfigured;
    bool isStale() =>
        _isDisposed || _isStopping || generation != _attachGeneration;

    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (isStale() || vault == null || !vault.isOpen || engine == null) {
      if (!isStale()) {
        _fileTransferStates[fileId] = FileContentTransferState(
          fileId: fileId,
          downloadState: FileDownloadState.placeholder,
          errorCode: BlinkErrorCode.ioError,
          errorMessage: '数据文件夹或同步引擎尚未就绪，请稍后重试。',
        );
        _safeNotify();
      }
      return null;
    }

    _activeDownloadFileIds.add(fileId);
    _fileTransferStates[fileId] = FileContentTransferState(
      fileId: fileId,
      downloadState: FileDownloadState.downloading,
    );
    _safeNotify();

    try {
      final injected =
          transport ?? _overrideFileSyncTransport ?? engine.defaultTransport;
      VaultFileRecord? downloaded;
      BlinkException? directError;
      BlinkException? relayError;

      if (injected != null) {
        if (injected.isRelayTransport &&
            _shouldBlockPrivateRelayDownload(
              vault,
              engine,
              fileId,
              transport: injected,
              configOverride: configSnapshot,
            )) {
          throw BlinkException(
            code: BlinkErrorCode.privacyBlocked,
            message: '该文件为私密内容，已按隐私策略拦截经云端中继下载，请连接局域网直连节点后重试。',
          );
        }
        downloaded = await engine.downloadFileContent(
          fileId,
          transport: injected,
        );
        if (isStale()) {
          return null;
        }
      } else {
        if (directConfiguredSnapshot) {
          final token = await secretStore.read(
            _scopedSecretKeyFor(
              vault.meta.vaultId,
              BlinkSecretKeys.directDeviceToken,
            ),
          );
          if (isStale()) {
            return null;
          }
          final uri = _parseSyncUri(configSnapshot.directPeerUrl ?? '');
          if (token == null || token.isEmpty || uri == null) {
            directError = BlinkException(
              code: BlinkErrorCode.authRequired,
              message: '设备同步令牌缺失，请重新与桌面端配对。',
            );
          } else {
            final directTransport = DirectShelfTransport.forFileSync(
              baseUri: uri,
              expectedChannel: expectedChannel,
              deviceToken: token,
              requestTimeout: directRequestTimeout,
            );
            try {
              downloaded = await engine.downloadFileContent(
                fileId,
                transport: directTransport,
              );
            } on BlinkException catch (error) {
              directError = error;
            } finally {
              directTransport.close();
            }
            if (isStale()) {
              return null;
            }
          }
        }

        final shouldTryRelay =
            downloaded == null &&
            relayConfiguredSnapshot &&
            (directError == null ||
                directError.code == BlinkErrorCode.peerAsleep);
        if (shouldTryRelay) {
          if (isStale()) {
            return null;
          }
          if (_shouldBlockPrivateRelayDownload(
            vault,
            engine,
            fileId,
            configOverride: configSnapshot,
          )) {
            relayError = BlinkException(
              code: BlinkErrorCode.privacyBlocked,
              message: '该文件为私密内容，已按隐私策略拦截经云端中继下载，请连接局域网直连节点后重试。',
            );
          } else {
            final secrets = await _loadRelaySecrets(
              vaultId: vault.meta.vaultId,
            );
            if (isStale()) {
              return null;
            }
            if (secrets.masterKey == null) {
              relayError = BlinkException(
                code: BlinkErrorCode.authRequired,
                message: '缺少云端加密同步主密钥，请前往“设置 → 多端同步”恢复密钥。',
              );
            } else {
              RelayObjectStore? store;
              try {
                store = _relayStoreFactory(configSnapshot, secrets);
                final relayTransport = EncryptedRelayTransport.forFileSync(
                  store: store,
                  masterKey: secrets.masterKey!,
                  localVaultId: vault.meta.vaultId,
                  expectedChannel: expectedChannel,
                  localDeviceId: vault.deviceId,
                  excludePrivateFromRelay:
                      configSnapshot.excludePrivateFromRelay,
                  stateStore: engine,
                );
                downloaded = await engine.downloadFileContent(
                  fileId,
                  transport: relayTransport,
                );
              } on BlinkException catch (error) {
                relayError = error;
              } finally {
                store?.close();
              }
              if (isStale()) {
                return null;
              }
            }
          }
        }

        if (downloaded == null) {
          final failure =
              relayError ??
              directError ??
              BlinkException(
                code: BlinkErrorCode.invalidArgument,
                message: '尚未配置多端同步通道，无法按需下载该文件。请前往“设置 → 多端同步”配对设备或配置云端加密同步。',
              );
          throw failure;
        }
      }

      if (isStale()) {
        return null;
      }
      _activeDownloadFileIds.remove(fileId);
      _onDemandDownloadedFileIds.add(fileId);
      _fileTransferStates[fileId] = FileContentTransferState(
        fileId: fileId,
        downloadState: FileDownloadState.downloaded,
        progress: 1.0,
      );
      onVaultDataChanged?.call();
      _safeNotify();
      return downloaded;
    } on BlinkException catch (error) {
      if (isStale()) {
        return null;
      }
      _activeDownloadFileIds.remove(fileId);
      _fileTransferStates[fileId] = FileContentTransferState(
        fileId: fileId,
        downloadState: FileDownloadState.placeholder,
        errorCode: error.code,
        errorMessage: _formatOnDemandDownloadError(error),
      );
      _safeNotify();
      return null;
    } on BlinkSecretStoreException catch (error) {
      if (isStale()) {
        return null;
      }
      _activeDownloadFileIds.remove(fileId);
      _fileTransferStates[fileId] = FileContentTransferState(
        fileId: fileId,
        downloadState: FileDownloadState.placeholder,
        errorCode: BlinkErrorCode.authRequired,
        errorMessage: '无法从系统安全密钥库读取同步凭据（${error.code}）。',
      );
      _safeNotify();
      return null;
    } catch (error) {
      if (isStale()) {
        return null;
      }
      _activeDownloadFileIds.remove(fileId);
      _fileTransferStates[fileId] = FileContentTransferState(
        fileId: fileId,
        downloadState: FileDownloadState.placeholder,
        errorCode: BlinkErrorCode.ioError,
        errorMessage: '下载失败：$error',
      );
      _safeNotify();
      return null;
    }
  }

  /// Releases the local disk copy of a synced non-textual file [fileId] back to
  /// `placeholder` state via [FileSyncEngine.evictLocalCopy] (`FR-SYNC-003`,
  /// `INV-01`).
  ///
  /// Dual safety guard against data loss:
  /// - Refuses when `!engine.hasFormat2SyncOccurred`.
  /// - Captures any unrecorded local file edits via `captureLocalChanges` and
  ///   verifies the live disk SHA-256 matches a confirmed remote-synced
  ///   revision (`RevisionOrigin.sync`) before allowing disk eviction.
  /// - NEVER emits `file.delete`, NEVER touches `.blink/trash/`, and NEVER sets
  ///   `vault_files.deleted_at`.
  Future<FileEvictResult> evictLocalCopy(String fileId) async {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (_isDisposed || vault == null || !vault.isOpen || engine == null) {
      return const FileEvictResult(
        evicted: false,
        errorCode: BlinkErrorCode.ioError,
        errorMessage: '数据文件夹或同步引擎尚未就绪，无法释放本机副本。',
      );
    }
    if (!engine.hasFormat2SyncOccurred) {
      return const FileEvictResult(
        evicted: false,
        errorCode: BlinkErrorCode.conflictPreserved,
        errorMessage: '当前尚未完成多端同步，为保护本机原文，不支持释放本机副本。',
      );
    }
    if (_activeDownloadFileIds.contains(fileId) ||
        _inFlightFileDownloads.containsKey(fileId)) {
      return const FileEvictResult(
        evicted: false,
        errorCode: BlinkErrorCode.conflictPreserved,
        errorMessage: '文件正在下载中，请等待下载完成后再操作。',
      );
    }
    final initialRecord = vault.index.byId(fileId);
    if (initialRecord == null || initialRecord.isDeleted) {
      return const FileEvictResult(
        evicted: false,
        errorCode: BlinkErrorCode.notFound,
        errorMessage: '找不到对应文件，无法释放本机副本。',
      );
    }
    if (initialRecord.kind.isTextual) {
      return const FileEvictResult(
        evicted: false,
        errorCode: BlinkErrorCode.invalidArgument,
        errorMessage: '文本与笔记文件始终保存在本机，不支持释放本机副本。',
      );
    }
    final diskFile = vault.layout.fileOf(initialRecord.osRelPath);
    if (!diskFile.existsSync()) {
      return const FileEvictResult(evicted: false);
    }
    try {
      // Capture any unrecorded local additions/overwrites into `outbox_ops`
      // so unsynced local originals are always blocked before eviction (`INV-01`).
      await engine.captureLocalChanges(opOrigin: 'app');
      final refreshed = vault.index.byId(fileId);
      if (refreshed == null || refreshed.isDeleted) {
        return const FileEvictResult(
          evicted: false,
          errorCode: BlinkErrorCode.notFound,
          errorMessage: '找不到对应文件，无法释放本机副本。',
        );
      }
      final verifiedSha = sha256OfFileSync(diskFile);
      if (!_hasConfirmedRemoteSyncedCopy(
        vault,
        refreshed,
        diskFile: diskFile,
        verifiedDiskSha256: verifiedSha,
      )) {
        return const FileEvictResult(
          evicted: false,
          errorCode: BlinkErrorCode.conflictPreserved,
          errorMessage: '该文件尚未确认同步到其他设备或云端，为避免原文丢失，暂不支持释放本机副本。',
        );
      }

      final evicted = await engine.evictLocalCopy(fileId);
      if (evicted) {
        _fileTransferStates[fileId] = FileContentTransferState(
          fileId: fileId,
          downloadState: FileDownloadState.placeholder,
        );
        onVaultDataChanged?.call();
        _safeNotify();
      }
      return FileEvictResult(evicted: evicted);
    } on BlinkException catch (error) {
      final blockedUnsynced = error.diagnostics.any(
        (d) => d.code == FileSyncDiagnosticCodes.unsyncedLocalCopyEvictBlocked,
      );
      final message = blockedUnsynced
          ? '该文件尚有未同步的本地改动，请先完成同步后再释放本机副本。'
          : (error.code == BlinkErrorCode.invalidArgument &&
                error.message.contains('Text files'))
          ? '文本与笔记文件始终保存在本机，不支持释放本机副本。'
          : '释放本机副本失败：${error.message}';
      return FileEvictResult(
        evicted: false,
        errorCode: error.code,
        errorMessage: message,
      );
    } catch (error) {
      return FileEvictResult(
        evicted: false,
        errorCode: BlinkErrorCode.ioError,
        errorMessage: '释放本机副本失败：$error',
      );
    }
  }

  /// Renames/moves a deferred placeholder file in index + sync metadata without
  /// requiring local disk bytes (`FileSyncEngine.moveAndRecordFile`).
  Future<VaultFileRecord?> movePlaceholderFile({
    required String fileId,
    required String newLogicalRelPath,
  }) async {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (_isDisposed || vault == null || !vault.isOpen || engine == null) {
      return null;
    }
    if (_activeDownloadFileIds.contains(fileId) ||
        _inFlightFileDownloads.containsKey(fileId)) {
      throw BlinkException(
        code: BlinkErrorCode.conflictPreserved,
        message: '文件正在下载中，请等待下载完成后再重命名或移动。',
      );
    }
    final result = await engine.moveAndRecordFile(
      fileId: fileId,
      newLogicalRelPath: newLogicalRelPath,
    );
    onVaultDataChanged?.call();
    _safeNotify();
    return result.file;
  }

  /// Marks a deferred placeholder file deleted and records `file.delete`
  /// (`FileSyncEngine.deleteAndRecordFile`).
  Future<bool> deletePlaceholderFile(String fileId) async {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (_isDisposed || vault == null || !vault.isOpen || engine == null) {
      return false;
    }
    if (_activeDownloadFileIds.contains(fileId) ||
        _inFlightFileDownloads.containsKey(fileId)) {
      throw BlinkException(
        code: BlinkErrorCode.conflictPreserved,
        message: '文件正在下载中，请等待下载完成后再删除。',
      );
    }
    await engine.deleteAndRecordFile(fileId);
    _fileTransferStates.remove(fileId);
    onVaultDataChanged?.call();
    _safeNotify();
    return true;
  }

  static String _formatOnDemandDownloadError(BlinkException error) {
    switch (error.code) {
      case BlinkErrorCode.peerAsleep:
        return '同步节点当前离线或休眠，请唤醒桌面端或检查网络连接后重试。';
      case BlinkErrorCode.privacyBlocked:
        return error.message;
      case BlinkErrorCode.authRequired:
      case BlinkErrorCode.deviceRevoked:
        return '同步凭据已失效，请前往“设置 → 多端同步”重新配对或检查密钥后重试。';
      case BlinkErrorCode.channelMismatch:
      case BlinkErrorCode.protocolMismatch:
        return '同步节点通道或版本不匹配，请确认两端版本一致后重试。';
      case BlinkErrorCode.notFound:
        return '远端同步节点暂未找到该文件内容，请先同步后再重试。';
      default:
        return error.message.isNotEmpty
            ? '下载失败：${error.message}'
            : '下载失败（${error.code.wireCode}），请检查网络后重试。';
    }
  }

  /// Cleanly detaches the currently bound vault, waiting boundedly for any
  /// in-flight sync or file download before stopping SSE, the embedded desktop
  /// server, and the file sync engine.
  Future<void> detachVault({Duration? inFlightWaitTimeout}) async {
    final generation = ++_attachGeneration;
    await _detachCurrentVault(
      inFlightWaitTimeout: inFlightWaitTimeout ?? detachWaitTimeout,
    );
    if (_isDisposed || generation != _attachGeneration) {
      return;
    }
    _resetDetachedState();
    _recomputeBaselineStatus();
    _safeNotify();
  }

  /// Triggered on `AppLifecycleState.resumed` (mobile & desktop foregrounding).
  void onAppResumed() {
    if (_isDisposed ||
        _isStopping ||
        _fileVault == null ||
        !_fileVault!.isOpen ||
        _fileSyncEngine == null) {
      return;
    }
    if (isDirectConfigured && _sseSub == null) {
      _sseReconnectAttempt = 0;
      _startSseWakeupLoop();
    }
    if (_config.autoSyncEnabled &&
        isConfigured &&
        _uiStatus != BlinkSyncUiStatus.deviceRevoked) {
      unawaited(syncNow(manual: false));
    }
  }

  /// Stops timers, subscriptions, SSE, in-flight syncs, LAN advertising, and
  /// embedded desktop HTTP server cleanly BEFORE SQLite WAL checkpoint (`INV-07`).
  Future<void> stopForShutdown() async {
    _attachGeneration++;
    _isStopping = true;
    _writeDebounceTimer?.cancel();
    _writeDebounceTimer = null;
    await _fileSeqSub?.cancel();
    _fileSeqSub = null;
    await _fileRulesSub?.cancel();
    _fileRulesSub = null;
    await _fileReconcileSub?.cancel();
    _fileReconcileSub = null;
    await _stopSseWakeupLoop();
    final inFlight = _syncInFlight;
    if (inFlight != null) {
      try {
        await inFlight.timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    final followUp = _followUpSyncFuture;
    if (followUp != null) {
      try {
        await followUp.timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    _syncInFlight = null;
    _followUpSyncFuture = null;
    _followUpManual = false;
    _isSyncing = false;
    if (_inFlightFileDownloads.isNotEmpty) {
      try {
        await Future.wait<void>(
          _inFlightFileDownloads.values.map((f) => f.then((_) {})),
        ).timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    await _stopDesktopHostInternal();
    await _detachFileSyncEngine();
    if (Platform.isAndroid && !isQuiet) {
      await _androidBridge.releaseMulticastLock();
    }
  }

  /// Enables or disables the desktop embedded [FileDirectShelfServer] + mDNS
  /// advertising (`mdns_dart`, protocol v3, suppressed in `BLINK_QUIET=1`).
  Future<bool> setDesktopServerEnabled(
    bool enabled, {
    String? bindHost,
    int? port,
  }) async {
    if (isMobile && enabled) {
      _setError(
        BlinkErrorCode.invalidArgument,
        '移动端不支持开启桌面直连服务端，请作为同步客户端配对桌面端或启用 E2EE 中继。',
      );
      return false;
    }

    final nextHost = (bindHost != null && bindHost.trim().isNotEmpty)
        ? bindHost.trim()
        : _config.desktopServerBindHost;
    final nextPort = port ?? _config.desktopServerPort;
    if (nextPort < 0 || nextPort > 65535) {
      _setError(BlinkErrorCode.invalidArgument, '端口号必须在 0～65535 之间。');
      return false;
    }

    final configChanged =
        _config.desktopServerEnabled != enabled ||
        _config.desktopServerBindHost != nextHost ||
        _config.desktopServerPort != nextPort;
    _config = _config.copyWith(
      desktopServerEnabled: enabled,
      desktopServerBindHost: nextHost,
      desktopServerPort: nextPort,
    );
    if (configChanged) {
      _persistConfig();
    }

    if (!enabled) {
      await _stopDesktopHostInternal();
      if (_uiStatus == BlinkSyncUiStatus.error) {
        _lastErrorCode = null;
        _lastErrorMessage = null;
        _recomputeBaselineStatus();
      }
      _safeNotify();
      return true;
    }

    await _stopDesktopHostInternal();
    final started = await _startDesktopHostInternal();
    if (!started) {
      _config = _config.copyWith(desktopServerEnabled: false);
      _persistConfig();
    }
    _safeNotify();
    return started;
  }

  /// Generates a short-lived single-use pairing code in memory ONLY (`INV-08`).
  PairingCodeInfo? generatePairingCode({
    Duration ttl = const Duration(minutes: 5),
  }) {
    final server = _server;
    if (server == null || !server.isRunning) {
      return null;
    }
    _activePairingCode = server.createPairingCode(ttl: ttl);
    _safeNotify();
    return _activePairingCode;
  }

  /// Reloads paired device metadata from `sync_devices` (zero secret tokens).
  Future<void> refreshPairedDevices() async {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (_isDisposed || vault == null || !vault.isOpen || engine == null) {
      return;
    }
    final generation = _attachGeneration;
    final devices = await engine.listDevices();
    if (_isDisposed || generation != _attachGeneration) {
      return;
    }
    _pairedDevices = devices;
    _safeNotify();
  }

  /// Revokes a paired peer device immediately and closes its active SSE stream.
  Future<bool> revokePairedDevice(String deviceId) async {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (_isDisposed || vault == null || !vault.isOpen || engine == null) {
      return false;
    }
    final bool revoked;
    if (_server != null && _server!.isRunning) {
      revoked = await _server!.revokeDevice(deviceId);
    } else {
      revoked = await engine.revokeDevice(deviceId);
    }
    await refreshPairedDevices();
    return revoked;
  }

  /// Refreshes local LAN & Tailscale (`100.64.0.0/10`) IPv4 addresses for
  /// display in Desktop Sync Host settings.
  Future<void> refreshLocalHostAddresses() async {
    final collected = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address.trim();
          if (ip.isNotEmpty && !collected.contains(ip)) {
            collected.add(ip);
          }
        }
      }
    } catch (_) {
      // Sandboxed/offline environments may forbid listing network interfaces.
    }
    if (!collected.contains('127.0.0.1')) {
      collected.add('127.0.0.1');
    }
    _localHostAddresses = List<String>.unmodifiable(collected);
    _safeNotify();
  }

  /// Toggles automatic background sync triggers.
  Future<void> setAutoSyncEnabled(bool enabled) async {
    if (_config.autoSyncEnabled == enabled) {
      return;
    }
    _config = _config.copyWith(autoSyncEnabled: enabled);
    _persistConfig();
    if (!enabled) {
      _writeDebounceTimer?.cancel();
      _writeDebounceTimer = null;
      await _stopSseWakeupLoop();
    } else if (isConfigured &&
        _fileVault != null &&
        _fileVault!.isOpen &&
        _fileSyncEngine != null) {
      if (isDirectConfigured && _sseSub == null) {
        _startSseWakeupLoop();
      }
      unawaited(syncNow(manual: false));
    }
    _safeNotify();
  }

  /// Browses LAN peers over `_blink-sync._tcp` (`mdns_dart`, protocol v3).
  ///
  /// On Android, acquires `WifiManager.MulticastLock` strictly for the
  /// duration of the scan and releases it in `finally`.
  Future<List<DiscoveredLanPeer>> discoverLanPeers({
    Duration timeout = const Duration(milliseconds: 800),
  }) async {
    if (_isDiscoveringPeers) {
      return _discoveredPeers;
    }
    final generation = _attachGeneration;
    _isDiscoveringPeers = true;
    _safeNotify();

    var acquiredMulticast = false;
    try {
      if (Platform.isAndroid && !isQuiet) {
        acquiredMulticast = await _androidBridge.acquireMulticastLock();
      }
      final peers = await _lanDiscovery.discover(
        expectedChannel: expectedChannel,
        timeout: timeout,
      );
      if (_isDisposed || _isStopping || generation != _attachGeneration) {
        return const <DiscoveredLanPeer>[];
      }
      final localId = _fileVault?.deviceId;
      final filtered = peers
          .where(
            (peer) =>
                peer.protocolVersion == currentFileSyncProtocolVersion &&
                (localId == null || peer.deviceId != localId),
          )
          .toList(growable: false);
      _discoveredPeers = filtered;

      // Auto-sync trigger on LAN peer discovery if a paired peer is found.
      if (isDirectConfigured) {
        for (final peer in filtered) {
          final matchesDevice =
              _config.directPeerDeviceId != null &&
              peer.deviceId == _config.directPeerDeviceId;
          final matchesVault =
              _config.directPeerVaultId != null &&
              peer.vaultId == _config.directPeerVaultId;
          if (matchesDevice || matchesVault) {
            final discoveredUrl = peer.baseUri.toString();
            if (_config.directPeerUrl != discoveredUrl) {
              _config = _config.copyWith(
                directPeerUrl: discoveredUrl,
                directPeerDeviceName: peer.deviceName,
              );
              _persistConfig();
              _startSseWakeupLoop();
            }
            if (_config.autoSyncEnabled &&
                _uiStatus != BlinkSyncUiStatus.deviceRevoked) {
              unawaited(syncNow(manual: false));
            }
            break;
          }
        }
      }
      return filtered;
    } catch (_) {
      return _discoveredPeers;
    } finally {
      if (acquiredMulticast) {
        await _androidBridge.releaseMulticastLock();
      }
      _isDiscoveringPeers = false;
      _safeNotify();
    }
  }

  /// Pairs with a desktop [FileDirectShelfServer] or headless `blink sync serve`
  /// (protocol v3) using a one-time pairing code, stores the issued bearer token
  /// ONLY in [BlinkSecretStore] (`INV-08`), and runs an initial bidirectional sync.
  Future<PairingResult?> pairWithDirectPeer({
    required String baseUrl,
    required String pairingCode,
    String? deviceName,
  }) async {
    final generation = _attachGeneration;
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (vault == null || !vault.isOpen || engine == null) {
      _setError(BlinkErrorCode.ioError, '数据文件夹尚未就绪，无法配对同步节点。');
      return null;
    }
    if (_hasUriUserInfo(baseUrl)) {
      _setError(
        BlinkErrorCode.invalidArgument,
        '同步节点地址禁止在 URL 中内嵌用户名或密码，请仅填写主机地址与端口（INV-08）。',
      );
      return null;
    }
    final normalizedUri = _parseSyncUri(baseUrl);
    if (normalizedUri == null) {
      _setError(
        BlinkErrorCode.invalidArgument,
        '同步节点地址格式无效，请输入如 http://192.168.1.10:48231 或 Tailscale 地址。',
      );
      return null;
    }
    final cleanCode = pairingCode.trim();
    if (cleanCode.isEmpty) {
      _setError(BlinkErrorCode.invalidArgument, '请输入桌面端生成的一次性配对码。');
      return null;
    }

    final transport = DirectShelfTransport.forFileSync(
      baseUri: normalizedUri,
      expectedChannel: expectedChannel,
      requestTimeout: directRequestTimeout,
    );
    try {
      final health = await transport.checkHealth();
      if (_isDisposed || _isStopping || generation != _attachGeneration) {
        return null;
      }
      final result = await transport.pair(
        pairingCode: cleanCode,
        deviceId: vault.deviceId,
        deviceName: (deviceName != null && deviceName.trim().isNotEmpty)
            ? deviceName.trim()
            : vault.deviceName,
      );
      if (_isDisposed || _isStopping || generation != _attachGeneration) {
        return null;
      }
      if (result.channel != expectedChannel) {
        _applyBlinkException(
          BlinkException(
            code: BlinkErrorCode.channelMismatch,
            message:
                '对端通道为 ${result.channel.wireValue}，与当前通道 ${expectedChannel.wireValue} 不匹配。',
          ),
        );
        return null;
      }
      if (result.protocolVersion != currentFileSyncProtocolVersion) {
        _applyBlinkException(
          BlinkException(
            code: BlinkErrorCode.protocolMismatch,
            message:
                '同步协议版本不兼容（对端 v${result.protocolVersion}，本机 v$currentFileSyncProtocolVersion）：请先升级 BLINK 后再同步。',
          ),
        );
        return null;
      }

      // Persist bearer token strictly in OS SecretStore (`INV-08`).
      await secretStore.write(
        _scopedSecretKeyFor(
          vault.meta.vaultId,
          BlinkSecretKeys.directDeviceToken,
        ),
        result.deviceToken,
      );
      if (_isDisposed || _isStopping || generation != _attachGeneration) {
        return null;
      }
      _hasDirectDeviceToken = true;

      _config = _config.copyWith(
        directEnabled: true,
        directPeerUrl: normalizedUri.toString(),
        directPeerDeviceId: health.deviceId,
        directPeerDeviceName: health.deviceName.isNotEmpty
            ? health.deviceName
            : normalizedUri.host,
        directPeerVaultId: result.vaultId,
      );
      _persistConfig();
      _lastErrorCode = null;
      _lastErrorMessage = null;
      _lastObservedRemoteSeq = health.latestSeqId;
      _safeNotify();

      await syncNow(manual: true);
      if (!_isDisposed &&
          !_isStopping &&
          generation == _attachGeneration &&
          _uiStatus != BlinkSyncUiStatus.deviceRevoked) {
        _startSseWakeupLoop();
      }
      return result;
    } on BlinkException catch (error) {
      if (!_isDisposed && generation == _attachGeneration) {
        _applyBlinkException(error);
      }
      return null;
    } on BlinkSecretStoreException catch (error) {
      if (!_isDisposed && generation == _attachGeneration) {
        _setError(BlinkErrorCode.ioError, '无法将设备令牌安全写入系统密钥库（${error.code}）。');
      }
      return null;
    } catch (_) {
      if (!_isDisposed && generation == _attachGeneration) {
        _setError(BlinkErrorCode.ioError, '与同步节点配对失败，请检查地址、配对码与网络连接。');
      }
      return null;
    } finally {
      transport.close();
    }
  }

  /// Removes paired direct peer config and deletes its bearer token from
  /// [BlinkSecretStore].
  Future<void> disconnectDirectPeer() async {
    await _stopSseWakeupLoop();
    try {
      await secretStore.delete(
        _scopedSecretKey(BlinkSecretKeys.directDeviceToken),
      );
    } catch (_) {}
    _hasDirectDeviceToken = false;
    _config = _config.copyWith(directEnabled: false, clearDirectPeer: true);
    _persistConfig();
    _lastErrorCode = null;
    _lastErrorMessage = null;
    _recomputeBaselineStatus();
    _safeNotify();
  }

  /// Toggles E2EE async relay on/off.
  Future<void> setRelayEnabled(bool enabled) async {
    if (_config.relayEnabled == enabled) {
      return;
    }
    _config = _config.copyWith(relayEnabled: enabled);
    _persistConfig();
    _recomputeBaselineStatus();
    _safeNotify();
  }

  /// Toggles the `#private` cloud-relay exclusion guard (`INV-03`, defaults ON).
  Future<void> setExcludePrivateFromRelay(bool exclude) async {
    if (_config.excludePrivateFromRelay == exclude) {
      return;
    }
    _config = _config.copyWith(excludePrivateFromRelay: exclude);
    _persistConfig();
    await _syncOwnedEnginePrivacyConfig();
    _safeNotify();
  }

  /// Generates a fresh 256-bit E2EE Vault Sync Master Key, stores it ONLY in
  /// [BlinkSecretStore] (`INV-08`), and returns the printable recovery code.
  Future<String> generateAndStoreRelayMasterKey() async {
    final masterKey = _crypto.generateMasterKey();
    await secretStore.write(
      _scopedSecretKey(BlinkSecretKeys.relayMasterKey),
      masterKey.toBase64Url(),
    );
    _hasRelayMasterKey = true;
    _relayMasterKeyId = masterKey.keyId;
    _recomputeBaselineStatus();
    _safeNotify();
    return _crypto.encodeRecoveryCode(masterKey);
  }

  /// Reads the E2EE master key from [BlinkSecretStore] on demand and encodes it
  /// as a printable `BLINK1-...` recovery code.
  Future<String?> exportRelayRecoveryCode() async {
    final raw = await secretStore.read(
      _scopedSecretKey(BlinkSecretKeys.relayMasterKey),
    );
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }
    final key = SyncMasterKey.fromBase64Url(raw);
    return _crypto.encodeRecoveryCode(key);
  }

  /// Encodes a local QR transfer JSON payload (`blink_e2ee_v1`) on demand.
  Future<String?> exportRelayQrPayload() async {
    final vaultId = _activeVaultId ?? _fileVault?.meta.vaultId;
    final raw = await secretStore.read(
      _scopedSecretKey(BlinkSecretKeys.relayMasterKey),
    );
    if (vaultId == null || raw == null || raw.trim().isEmpty) {
      return null;
    }
    final key = SyncMasterKey.fromBase64Url(raw);
    return _crypto.encodeQrPayload(
      SyncKeyBundle(
        masterKey: key,
        vaultId: vaultId,
        channel: expectedChannel,
        relayHint: _config.relayEndpoint == null
            ? null
            : <String, Object?>{
                'protocol': _config.relayProtocol.wireValue,
                'endpoint': _config.relayEndpoint,
                if (_config.relayBucket != null) 'bucket': _config.relayBucket,
              },
      ),
    );
  }

  /// Validates and imports a `BLINK1-...` recovery code (or `blink_e2ee_v1` QR
  /// JSON) strictly into [BlinkSecretStore] (`INV-08`).
  Future<bool> importRelayRecoveryCode(String rawInput) async {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      _setError(BlinkErrorCode.invalidArgument, '请输入有效的 BLINK1 恢复码。');
      return false;
    }
    try {
      SyncMasterKey key;
      if (trimmed.startsWith('{')) {
        final bundle = _crypto.decodeQrPayload(trimmed);
        if (bundle.channel != expectedChannel) {
          _applyBlinkException(
            BlinkException(
              code: BlinkErrorCode.channelMismatch,
              message:
                  '恢复码通道为 ${bundle.channel.wireValue}，与当前通道 ${expectedChannel.wireValue} 不匹配。',
            ),
          );
          return false;
        }
        key = bundle.masterKey;
      } else {
        key = _crypto.decodeRecoveryCode(trimmed);
      }
      await secretStore.write(
        _scopedSecretKey(BlinkSecretKeys.relayMasterKey),
        key.toBase64Url(),
      );
      _hasRelayMasterKey = true;
      _relayMasterKeyId = key.keyId;
      _lastErrorCode = null;
      _lastErrorMessage = null;
      _recomputeBaselineStatus();
      _safeNotify();
      return true;
    } on BlinkException catch (error) {
      _applyBlinkException(error);
      return false;
    } on BlinkSecretStoreException catch (error) {
      _setError(BlinkErrorCode.ioError, '无法将主同步密钥写入系统安全密钥库（${error.code}）。');
      return false;
    }
  }

  /// Persists non-secret E2EE relay settings to `sync.json` and sensitive
  /// WebDAV/S3 credentials exclusively to [BlinkSecretStore] (`INV-08`).
  Future<bool> saveRelayConfiguration({
    required bool enabled,
    required RelayProtocol protocol,
    required String endpoint,
    String? username,
    String? password,
    String? bearerToken,
    String? bucket,
    String region = 'us-east-1',
    String keyPrefix = 'blink',
    bool usePathStyle = true,
    String? accessKeyId,
    String? secretAccessKey,
    String? sessionToken,
    bool? excludePrivateFromRelay,
  }) async {
    final trimmedEndpoint = endpoint.trim();
    if (trimmedEndpoint.isNotEmpty && _hasUriUserInfo(trimmedEndpoint)) {
      _setError(
        BlinkErrorCode.invalidArgument,
        '中继地址禁止在 URL 中内嵌用户名或密码，请将凭据填写到下方独立密钥输入框（仅存系统密钥库，INV-08）。',
      );
      return false;
    }
    final parsedEndpoint = trimmedEndpoint.isEmpty
        ? null
        : _parseSyncUri(trimmedEndpoint);
    if ((enabled && parsedEndpoint == null) ||
        (trimmedEndpoint.isNotEmpty && parsedEndpoint == null)) {
      _setError(
        BlinkErrorCode.invalidArgument,
        '中继地址格式无效，请输入完整的 http:// 或 https:// 地址。',
      );
      return false;
    }
    final normalizedEndpoint = parsedEndpoint?.toString();

    try {
      if (password != null && password.isNotEmpty) {
        await secretStore.write(
          _scopedSecretKey(BlinkSecretKeys.relayWebDavPassword),
          password,
        );
      }
      if (bearerToken != null && bearerToken.isNotEmpty) {
        await secretStore.write(
          _scopedSecretKey(BlinkSecretKeys.relayWebDavBearerToken),
          bearerToken,
        );
      }
      if (accessKeyId != null && accessKeyId.isNotEmpty) {
        await secretStore.write(
          _scopedSecretKey(BlinkSecretKeys.relayS3AccessKeyId),
          accessKeyId,
        );
      }
      if (secretAccessKey != null && secretAccessKey.isNotEmpty) {
        await secretStore.write(
          _scopedSecretKey(BlinkSecretKeys.relayS3SecretAccessKey),
          secretAccessKey,
        );
      }
      if (sessionToken != null && sessionToken.isNotEmpty) {
        await secretStore.write(
          _scopedSecretKey(BlinkSecretKeys.relayS3SessionToken),
          sessionToken,
        );
      }
    } on BlinkSecretStoreException catch (error) {
      _setError(BlinkErrorCode.ioError, '无法将中继凭据安全写入系统密钥库（${error.code}）。');
      return false;
    }

    final cleanUsername = username?.trim();
    final cleanBucket = bucket?.trim();
    _config = _config.copyWith(
      relayEnabled: enabled,
      relayProtocol: protocol,
      relayEndpoint: normalizedEndpoint,
      clearRelayEndpoint: normalizedEndpoint == null,
      relayUsername: (cleanUsername == null || cleanUsername.isEmpty)
          ? null
          : cleanUsername,
      clearRelayUsername: cleanUsername == null || cleanUsername.isEmpty,
      relayBucket: (cleanBucket == null || cleanBucket.isEmpty)
          ? null
          : cleanBucket,
      clearRelayBucket: cleanBucket == null || cleanBucket.isEmpty,
      relayRegion: region.trim().isEmpty ? 'us-east-1' : region.trim(),
      relayKeyPrefix: keyPrefix.trim().isEmpty ? 'blink' : keyPrefix.trim(),
      relayUsePathStyle: usePathStyle,
      excludePrivateFromRelay:
          excludePrivateFromRelay ?? _config.excludePrivateFromRelay,
    );
    _persistConfig();
    await _syncOwnedEnginePrivacyConfig();
    await _refreshSecretMetadata();
    _lastErrorCode = null;
    _lastErrorMessage = null;
    _recomputeBaselineStatus();
    _safeNotify();
    return true;
  }

  /// Executes a debounced, non-reentrant bidirectional format 2 file-level sync
  /// cycle across configured Channel A (Direct v3) and/or Channel B (E2EE Relay v3).
  ///
  /// When called while another cycle is already in flight, coalesces concurrent
  /// callers into at most one follow-up cycle and awaits its completion so
  /// callers observe the converged post-sync state rather than an in-progress
  /// follow-up cycle.
  Future<FileSyncRunResult?> syncNow({bool manual = true}) {
    if (_isDisposed || _isStopping) {
      return Future<FileSyncRunResult?>.value(null);
    }
    final generation = _attachGeneration;
    if (_syncInFlight != null) {
      if (manual) {
        _followUpManual = true;
      }
      final existingFollowUp = _followUpSyncFuture;
      if (existingFollowUp != null) {
        return existingFollowUp;
      }
      final inFlight = _syncInFlight!;
      final completer = Completer<FileSyncRunResult?>();
      final followUpFuture = completer.future;
      _followUpSyncFuture = followUpFuture;
      unawaited(
        inFlight.whenComplete(() async {
          if (identical(_followUpSyncFuture, followUpFuture)) {
            _followUpSyncFuture = null;
          }
          if (_isDisposed || _isStopping || generation != _attachGeneration) {
            if (!completer.isCompleted) {
              completer.complete(null);
            }
            return;
          }
          final runManual = _followUpManual;
          _followUpManual = false;
          try {
            if (_isDisposed ||
                _isStopping ||
                generation != _attachGeneration ||
                !isConfigured ||
                (!runManual && _uiStatus == BlinkSyncUiStatus.deviceRevoked)) {
              completer.complete(null);
              return;
            }
            final result = await _startSyncFuture(
              manual: runManual,
              generation: generation,
            );
            completer.complete(result);
          } catch (error, stack) {
            if (!completer.isCompleted) {
              completer.completeError(error, stack);
            }
          }
        }),
      );
      return followUpFuture;
    }
    return _startSyncFuture(manual: manual, generation: generation);
  }

  Future<FileSyncRunResult?> _startSyncFuture({
    required bool manual,
    int? generation,
  }) {
    final expectedGeneration = generation ?? _attachGeneration;
    final completer = Completer<FileSyncRunResult?>();
    final future = completer.future;
    _syncInFlight = future;
    unawaited(() async {
      try {
        final result = await _runSyncCycle(
          manual: manual,
          generation: expectedGeneration,
        );
        if (identical(_syncInFlight, future)) {
          _syncInFlight = null;
        }
        if (!completer.isCompleted) {
          completer.complete(result);
        }
      } catch (error, stack) {
        if (identical(_syncInFlight, future)) {
          _syncInFlight = null;
        }
        if (!completer.isCompleted) {
          completer.completeError(error, stack);
        }
      }
    }());
    return future;
  }

  /// Resolves the active [VaultFileRecord] targeted by [conflict], if open.
  VaultFileRecord? conflictMainFile(SyncConflict conflict) {
    final vault = _fileVault;
    if (vault == null || !vault.isOpen) {
      return null;
    }
    return vault.index.byId(conflict.entityId);
  }

  /// Whether [conflict] targets a textual file that supports inline Markdown
  /// merge editing (binary files use `保留本机` / `采用远端` byte preservation).
  bool isTextualConflict(SyncConflict conflict) {
    final mainFile = conflictMainFile(conflict);
    if (mainFile == null) {
      return true;
    }
    return mainFile.kind.isTextual;
  }

  /// User-facing logical path of the conflicting file, if known.
  String? conflictDisplayPath(SyncConflict conflict) =>
      conflictMainFile(conflict)?.relPath;

  /// Resolves a preserved dual-copy conflict by explicitly keeping the local
  /// device's content, regardless of causal winner order.
  Future<SyncConflict?> resolveConflictKeepLocal(SyncConflict conflict) =>
      _resolveConflictSide(conflict, targetBodyPreview: conflict.localBodyMd);

  /// Resolves a preserved dual-copy conflict by explicitly adopting the remote
  /// peer's content, regardless of causal winner order.
  Future<SyncConflict?> resolveConflictKeepRemote(SyncConflict conflict) =>
      _resolveConflictSide(conflict, targetBodyPreview: conflict.remoteBodyMd);

  Future<SyncConflict?> _resolveConflictSide(
    SyncConflict conflict, {
    required String targetBodyPreview,
  }) async {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (_isDisposed || vault == null || !vault.isOpen || engine == null) {
      return null;
    }
    final mainFile = vault.index.byId(conflict.entityId);
    final isTextual = mainFile?.kind.isTextual ?? true;
    final mainMatchesTarget = await _doesMainFileMatchConflictSide(
      vault,
      engine,
      mainFile,
      targetBodyPreview: targetBodyPreview,
    );
    final choice = mainMatchesTarget
        ? ConflictResolutionChoice.keepCurrent
        : ConflictResolutionChoice.keepConflictCopy;
    final resolved = await engine.resolveConflict(
      conflictId: conflict.id,
      resolution: choice,
      mergedBodyMd:
          choice == ConflictResolutionChoice.keepConflictCopy && isTextual
          ? targetBodyPreview
          : null,
    );
    await _afterConflictResolved(conflict);
    return resolved;
  }

  Future<bool> _doesMainFileMatchConflictSide(
    FileVault vault,
    FileSyncEngine engine,
    VaultFileRecord? mainFile, {
    required String targetBodyPreview,
  }) async {
    if (mainFile == null || mainFile.isDeleted) {
      return false;
    }
    if (mainFile.kind.isTextual) {
      Uint8List? bytes;
      final diskFile = vault.layout.fileOf(mainFile.osRelPath);
      if (await diskFile.exists()) {
        bytes = await diskFile.readAsBytes();
      } else if (mainFile.contentSha256 != null) {
        bytes = await engine.resolveContentBytes(mainFile.contentSha256!);
      }
      if (bytes == null) {
        return false;
      }
      return utf8.decode(bytes, allowMalformed: true) == targetBodyPreview;
    }
    final sha = mainFile.contentSha256;
    if (sha == null || sha.length < 12) {
      return false;
    }
    final expectedPreview =
        '[${mainFile.kind.wireValue} · ${mainFile.byteSize} bytes · sha256:${sha.substring(0, 12)}]';
    return expectedPreview == targetBodyPreview;
  }

  /// Resolves a preserved dual-copy conflict with user-merged BFM content.
  Future<SyncConflict?> resolveConflictCustomMerge(
    SyncConflict conflict,
    String mergedBodyMd,
  ) async {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (_isDisposed || vault == null || !vault.isOpen || engine == null) {
      return null;
    }
    final resolved = await engine.resolveConflict(
      conflictId: conflict.id,
      resolution: ConflictResolutionChoice.customMerge,
      mergedBodyMd: mergedBodyMd,
    );
    await _afterConflictResolved(conflict);
    return resolved;
  }

  Future<void> _afterConflictResolved(SyncConflict resolvedConflict) async {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (_isDisposed || vault == null || !vault.isOpen || engine == null) {
      return;
    }
    final generation = _attachGeneration;
    try {
      final mainFile = vault.index.byId(resolvedConflict.entityId);
      if (mainFile != null &&
          !mainFile.isDeleted &&
          fileDownloadState(mainFile.fileId) == FileDownloadState.downloaded) {
        await vault.derivations.deriveFile(mainFile.fileId);
      }
      final copyFile = vault.index.byId(resolvedConflict.localCopyId);
      if (copyFile != null && copyFile.isDeleted) {
        await vault.derivations.removeDerivedForFile(copyFile.fileId);
      }
    } catch (_) {}
    if (_isDisposed ||
        generation != _attachGeneration ||
        !identical(_fileSyncEngine, engine) ||
        !vault.isOpen) {
      return;
    }
    _openConflicts = await engine.listOpenConflicts();
    if (_isDisposed ||
        generation != _attachGeneration ||
        !identical(_fileSyncEngine, engine) ||
        !vault.isOpen) {
      return;
    }
    final snap = engine.getSyncStatus();
    _openConflictCount = _openConflicts.length;
    _pendingOutboxCount = snap.pendingOutboxCount;
    _lastObservedSeqId = snap.latestSeqId;
    _lastSyncedAtUtc = snap.lastSyncedAtUtc;
    _oversizedSkippedFiles = engine.listOversizedSkippedFiles();
    _recomputeBaselineStatus();
    _safeNotify();
    onVaultDataChanged?.call();
    if (_config.autoSyncEnabled && isConfigured) {
      _scheduleWriteDebouncedSync();
    }
  }

  Future<FileSyncRunResult?> _runSyncCycle({
    required bool manual,
    int? generation,
  }) async {
    final expectedGeneration = generation ?? _attachGeneration;
    final configSnapshot = _config;
    final directConfiguredSnapshot = isDirectConfigured;
    final relayConfiguredSnapshot = isRelayConfigured;
    bool isStale() =>
        _isDisposed || _isStopping || expectedGeneration != _attachGeneration;

    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (isStale() || vault == null || !vault.isOpen || engine == null) {
      return null;
    }
    if (!directConfiguredSnapshot && !relayConfiguredSnapshot) {
      _recomputeBaselineStatus();
      _safeNotify();
      return null;
    }

    _isSyncing = true;
    _uiStatus = BlinkSyncUiStatus.syncing;
    _lastErrorCode = null;
    _lastErrorMessage = null;
    _lastSkippedPrivateCount = 0;
    _safeNotify();

    FileSyncRunResult? combinedResult;
    var anySucceeded = false;
    BlinkException? directError;
    BlinkException? relayError;

    try {
      // 1. Channel A: Direct LAN/Tailscale v3 sync first (full `#private` support).
      final syncVaultId = vault.meta.vaultId;
      if (directConfiguredSnapshot) {
        if (isStale()) {
          return null;
        }
        _activeChannelLabel = '局域网/Tailscale 直连';
        _safeNotify();
        final token = await secretStore.read(
          _scopedSecretKeyFor(syncVaultId, BlinkSecretKeys.directDeviceToken),
        );
        if (isStale()) {
          return null;
        }
        final uri = _parseSyncUri(configSnapshot.directPeerUrl ?? '');
        if (token == null || token.isEmpty || uri == null) {
          directError = BlinkException(
            code: BlinkErrorCode.authRequired,
            message: '设备同步令牌缺失，请重新与桌面端配对。',
          );
        } else {
          final transport = DirectShelfTransport.forFileSync(
            baseUri: uri,
            expectedChannel: expectedChannel,
            deviceToken: token,
            requestTimeout: directRequestTimeout,
          );
          try {
            final res = await engine.syncWithTransport(transport);
            combinedResult = res;
            anySucceeded = true;
          } on BlinkException catch (error) {
            directError = error;
          } finally {
            transport.close();
          }
          if (isStale()) {
            return null;
          }
        }
      }

      // 2. Channel B: E2EE WebDAV/S3 async relay v3 (runs when enabled, including
      //    graceful async fallback while desktop peer is asleep).
      final shouldTryRelay =
          relayConfiguredSnapshot &&
          (directError == null ||
              directError.code == BlinkErrorCode.peerAsleep);
      if (shouldTryRelay) {
        if (isStale()) {
          return null;
        }
        _activeChannelLabel = 'E2EE ${configSnapshot.relayProtocol.label} 异步中继';
        _safeNotify();
        final secrets = await _loadRelaySecrets(vaultId: syncVaultId);
        if (isStale()) {
          return null;
        }
        if (secrets.masterKey == null) {
          relayError = BlinkException(
            code: BlinkErrorCode.authRequired,
            message: '缺少 E2EE 主同步密钥，请先生成或导入恢复码。',
          );
        } else {
          RelayObjectStore? store;
          try {
            store = _relayStoreFactory(configSnapshot, secrets);
            final relayTransport = EncryptedRelayTransport.forFileSync(
              store: store,
              masterKey: secrets.masterKey!,
              localVaultId: vault.meta.vaultId,
              expectedChannel: expectedChannel,
              localDeviceId: vault.deviceId,
              excludePrivateFromRelay: configSnapshot.excludePrivateFromRelay,
              stateStore: engine,
            );
            final res = await engine.syncWithTransport(
              relayTransport,
              excludePrivate: configSnapshot.excludePrivateFromRelay,
            );
            combinedResult = combinedResult == null
                ? res
                : _mergeRunResults(combinedResult, res);
            anySucceeded = true;
          } on BlinkException catch (error) {
            relayError = error;
          } finally {
            store?.close();
          }
          if (isStale()) {
            return null;
          }
        }
      }

      if (isStale()) {
        return null;
      }

      // Refresh live vault sync counters, conflicts, and oversized notices before
      // finalizing status.
      if (vault.isOpen) {
        final snap = engine.getSyncStatus();
        final nextConflicts = await engine.listOpenConflicts();
        if (isStale()) {
          return null;
        }
        _pendingOutboxCount = snap.pendingOutboxCount;
        _openConflictCount = snap.openConflictCount;
        _lastObservedSeqId = snap.latestSeqId;
        _lastSyncedAtUtc = snap.lastSyncedAtUtc;
        _openConflicts = nextConflicts;
        _oversizedSkippedFiles = engine.listOversizedSkippedFiles();
      }

      if (isStale()) {
        return null;
      }

      _isSyncing = false;
      _lastRunResult = combinedResult;
      _lastSkippedPrivateCount = combinedResult?.skippedPrivateOps ?? 0;

      if (directError != null &&
          (directError.code == BlinkErrorCode.deviceRevoked ||
              directError.code == BlinkErrorCode.channelMismatch ||
              directError.code == BlinkErrorCode.protocolMismatch)) {
        _applyBlinkException(directError);
        if (directError.code == BlinkErrorCode.deviceRevoked) {
          await _stopSseWakeupLoop();
          if (isStale()) {
            return null;
          }
        }
      } else if (relayError != null && !anySucceeded) {
        _applyBlinkException(relayError);
      } else if (directError != null && !anySucceeded) {
        _applyBlinkException(directError);
      } else {
        if (_openConflictCount > 0) {
          _uiStatus = BlinkSyncUiStatus.conflictPending;
        } else if (_lastSkippedPrivateCount > 0 &&
            !directConfiguredSnapshot &&
            _pendingOutboxCount > 0) {
          _uiStatus = BlinkSyncUiStatus.privacyBlocked;
          _lastErrorCode = BlinkErrorCode.privacyBlocked;
          _lastErrorMessage =
              '已按隐私策略拦截 $_lastSkippedPrivateCount 条 #private 变更经云中继同步，仅保留在本机等待局域网/Tailscale 直连同步。';
        } else if (directError != null &&
            directError.code == BlinkErrorCode.peerAsleep &&
            _pendingOutboxCount > 0) {
          _uiStatus = BlinkSyncUiStatus.peerAsleep;
          _lastErrorCode = BlinkErrorCode.peerAsleep;
          _lastErrorMessage = '桌面直连节点当前离线，已通过 E2EE 中继同步非私密条目。';
        } else if (_pendingOutboxCount > 0) {
          _uiStatus = BlinkSyncUiStatus.offlinePending;
        } else {
          _uiStatus = BlinkSyncUiStatus.idleSynced;
        }
      }

      if (isStale()) {
        return null;
      }
      if (combinedResult != null &&
          (combinedResult.appliedOps > 0 ||
              combinedResult.conflictsCreated > 0 ||
              combinedResult.placeholdersCreated > 0)) {
        onVaultDataChanged?.call();
      }
      _safeNotify();
      return combinedResult;
    } on BlinkSecretStoreException catch (error) {
      if (isStale()) {
        return null;
      }
      _isSyncing = false;
      _setError(
        BlinkErrorCode.authRequired,
        '无法从系统安全密钥库读取同步凭据（${error.code}）。',
      );
      return null;
    } catch (_) {
      if (isStale()) {
        return null;
      }
      _isSyncing = false;
      _setError(BlinkErrorCode.ioError, '同步过程中发生异常，本地变更已安全保留。');
      return null;
    }
  }

  Future<void> _syncOwnedEnginePrivacyConfig() async {
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (_isDisposed ||
        _isStopping ||
        !_ownsFileSyncEngine ||
        vault == null ||
        !vault.isOpen ||
        engine == null) {
      return;
    }
    if (engine.config.blockPrivateRelay == _config.excludePrivateFromRelay) {
      return;
    }
    final generation = _attachGeneration;
    final wasHostRunning = _server?.isRunning ?? false;
    final previousPort = _server?.port;
    final oldConfig = engine.config;
    final replacementConfig = FileSyncConfig(
      deviceProfile: oldConfig.deviceProfile,
      mobileOnDemandThresholdBytes: oldConfig.mobileOnDemandThresholdBytes,
      maxFileSizeBytesOverride: oldConfig.maxFileSizeBytesOverride,
      blockPrivateRelay: _config.excludePrivateFromRelay,
      targetCapabilities: oldConfig.targetCapabilities,
      blobDownloadChunkSize: oldConfig.blobDownloadChunkSize,
      clock: oldConfig.clock,
    );
    final replacement = FileSyncEngine(
      vault: vault,
      config: replacementConfig,
      defaultTransport: _overrideFileSyncTransport ?? engine.defaultTransport,
    );
    if (wasHostRunning) {
      await _stopDesktopHostInternal();
      if (_isDisposed ||
          _isStopping ||
          generation != _attachGeneration ||
          !identical(_fileSyncEngine, engine) ||
          !vault.isOpen) {
        await replacement.dispose();
        return;
      }
    }
    await _fileSeqSub?.cancel();
    _fileSeqSub = null;
    _fileSyncEngine = replacement;
    await engine.dispose();
    if (_isDisposed ||
        _isStopping ||
        generation != _attachGeneration ||
        !identical(_fileSyncEngine, replacement) ||
        !vault.isOpen) {
      return;
    }
    _subscribeFileSeqStream(replacement, generation: generation);
    if (wasHostRunning) {
      await _startDesktopHostInternal(
        generation: generation,
        portOverride: previousPort,
      );
    }
  }

  Future<bool> _startDesktopHostInternal({
    int? generation,
    int? portOverride,
  }) async {
    final expectedGeneration = generation ?? _attachGeneration;
    final vault = _fileVault;
    final engine = _fileSyncEngine;
    if (vault == null || !vault.isOpen || engine == null || isMobile) {
      return false;
    }
    final targetPort = portOverride ?? _config.desktopServerPort;
    final server = FileDirectShelfServer(
      engine: engine,
      protocolVersion: currentFileSyncProtocolVersion,
    );
    try {
      await server.start(host: _config.desktopServerBindHost, port: targetPort);
      if (_isDisposed ||
          _isStopping ||
          expectedGeneration != _attachGeneration ||
          !identical(_fileSyncEngine, engine)) {
        await server.stop();
        return false;
      }
      _server = server;
      await refreshLocalHostAddresses();
      await refreshPairedDevices();
      if (_isDisposed ||
          _isStopping ||
          expectedGeneration != _attachGeneration ||
          !identical(_server, server)) {
        await _stopDesktopHostInternal();
        return false;
      }

      if (!isQuiet) {
        final advertiseIp = _localHostAddresses.firstWhere(
          (ip) => ip != '127.0.0.1',
          orElse: () => '127.0.0.1',
        );
        final shortDeviceId = vault.deviceId.length >= 8
            ? vault.deviceId.substring(0, 8)
            : vault.deviceId;
        try {
          await _lanDiscovery.startAdvertising(
            LanPeerAnnouncement(
              instanceName: 'blink-${expectedChannel.wireValue}-$shortDeviceId',
              channel: expectedChannel,
              vaultId: vault.meta.vaultId,
              deviceId: vault.deviceId,
              deviceName: vault.deviceName,
              port: server.port,
              protocolVersion: currentFileSyncProtocolVersion,
              hostAddress: advertiseIp,
            ),
          );
        } catch (_) {
          // mDNS failure must not bring down the HTTP direct sync host.
        }
        if (_isDisposed ||
            _isStopping ||
            expectedGeneration != _attachGeneration ||
            !identical(_server, server)) {
          try {
            await _lanDiscovery.stopAdvertising();
          } catch (_) {}
          if (identical(_server, server)) {
            await _stopDesktopHostInternal();
          }
          return false;
        }
      }
      if (_uiStatus == BlinkSyncUiStatus.error) {
        _lastErrorCode = null;
        _lastErrorMessage = null;
        _recomputeBaselineStatus();
      }
      return true;
    } catch (error) {
      await server.stop();
      if (identical(_server, server)) {
        _server = null;
      }
      if (!_isDisposed && expectedGeneration == _attachGeneration) {
        _setError(
          BlinkErrorCode.ioError,
          '无法在 ${_config.desktopServerBindHost}:$targetPort 启动桌面直连同步服务。',
        );
      }
      return false;
    }
  }

  Future<void> _stopDesktopHostInternal() async {
    _activePairingCode = null;
    try {
      await _lanDiscovery.stopAdvertising();
    } catch (_) {}
    final server = _server;
    _server = null;
    if (server != null) {
      await server.stop();
    }
  }

  void _scheduleWriteDebouncedSync() {
    if (_isDisposed || _isStopping) {
      return;
    }
    _writeDebounceTimer?.cancel();
    _writeDebounceTimer = Timer(writeDebounce, () {
      if (!_isDisposed &&
          !_isStopping &&
          _config.autoSyncEnabled &&
          isConfigured) {
        unawaited(syncNow(manual: false));
      }
    });
  }

  void _startSseWakeupLoop() {
    if (_isDisposed ||
        _isStopping ||
        !enableSseWakeup ||
        !_config.autoSyncEnabled) {
      return;
    }
    unawaited(_connectSseOnce());
  }

  Future<void> _connectSseOnce() async {
    final generation = ++_sseGeneration;
    final attachGeneration = _attachGeneration;
    await _tearDownSseResources();
    if (generation != _sseGeneration ||
        attachGeneration != _attachGeneration ||
        _isDisposed ||
        _isStopping ||
        !enableSseWakeup ||
        !_config.autoSyncEnabled ||
        !isDirectConfigured ||
        _fileVault == null ||
        !_fileVault!.isOpen ||
        _fileSyncEngine == null) {
      return;
    }
    final uri = _parseSyncUri(_config.directPeerUrl ?? '');
    if (uri == null) {
      return;
    }
    final boundVaultId = _activeVaultId;
    String? token;
    try {
      token = await secretStore.read(
        _scopedSecretKeyFor(boundVaultId, BlinkSecretKeys.directDeviceToken),
      );
    } catch (_) {
      return;
    }
    if (generation != _sseGeneration ||
        attachGeneration != _attachGeneration ||
        boundVaultId != _activeVaultId ||
        token == null ||
        token.isEmpty ||
        _isDisposed ||
        _isStopping) {
      return;
    }

    final transport = DirectShelfTransport.forFileSync(
      baseUri: uri,
      expectedChannel: expectedChannel,
      deviceToken: token,
      requestTimeout: directRequestTimeout,
    );
    _sseTransport = transport;
    var receivedReady = false;

    _sseSub = transport.watchSeqEvents().listen(
      (remoteSeq) {
        if (generation != _sseGeneration ||
            attachGeneration != _attachGeneration ||
            _isDisposed ||
            _isStopping) {
          return;
        }
        _sseReconnectAttempt = 0;
        final wasAsleep = _uiStatus == BlinkSyncUiStatus.peerAsleep;
        final remoteAdvanced = remoteSeq > _lastObservedRemoteSeq;
        if (remoteSeq > _lastObservedRemoteSeq) {
          _lastObservedRemoteSeq = remoteSeq;
        }
        if (!receivedReady) {
          receivedReady = true;
          if (_config.autoSyncEnabled &&
              (wasAsleep || _pendingOutboxCount > 0 || remoteAdvanced)) {
            unawaited(syncNow(manual: false));
          }
          return;
        }
        if (_config.autoSyncEnabled) {
          unawaited(syncNow(manual: false));
        }
      },
      onError: (Object error) {
        if (generation != _sseGeneration ||
            attachGeneration != _attachGeneration ||
            _isDisposed ||
            _isStopping) {
          return;
        }
        if (error is BlinkException &&
            (error.code == BlinkErrorCode.deviceRevoked ||
                error.code == BlinkErrorCode.channelMismatch ||
                error.code == BlinkErrorCode.protocolMismatch)) {
          _applyBlinkException(error);
          unawaited(_stopSseWakeupLoop());
          return;
        }
        _scheduleSseReconnect();
      },
      onDone: () {
        if (generation == _sseGeneration &&
            attachGeneration == _attachGeneration &&
            !_isDisposed &&
            !_isStopping &&
            isDirectConfigured &&
            _uiStatus != BlinkSyncUiStatus.deviceRevoked &&
            _uiStatus != BlinkSyncUiStatus.channelMismatch) {
          _scheduleSseReconnect();
        }
      },
      cancelOnError: true,
    );
  }

  void _scheduleSseReconnect() {
    if (_isDisposed ||
        _isStopping ||
        !isDirectConfigured ||
        _uiStatus == BlinkSyncUiStatus.deviceRevoked) {
      return;
    }
    _sseReconnectTimer?.cancel();
    final multiplier = 1 << _sseReconnectAttempt.clamp(0, 3);
    _sseReconnectAttempt = (_sseReconnectAttempt + 1).clamp(0, 4);
    final delay = Duration(
      milliseconds: sseReconnectBaseDelay.inMilliseconds * multiplier,
    );
    _sseReconnectTimer = Timer(delay, () {
      if (!_isDisposed && !_isStopping && isDirectConfigured) {
        unawaited(_connectSseOnce());
      }
    });
  }

  Future<void> _stopSseWakeupLoop() async {
    _sseGeneration++;
    await _tearDownSseResources();
  }

  Future<void> _tearDownSseResources() async {
    _sseReconnectTimer?.cancel();
    _sseReconnectTimer = null;
    final sub = _sseSub;
    _sseSub = null;
    await sub?.cancel();
    final transport = _sseTransport;
    _sseTransport = null;
    transport?.close(force: true);
  }

  String _scopedSecretKey(String baseKey) =>
      _scopedSecretKeyFor(_activeVaultId, baseKey);

  String _scopedSecretKeyFor(String? vaultId, String baseKey) {
    final trimmed = vaultId?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      return BlinkSecretKeys.forVault(trimmed, baseKey);
    }
    return baseKey;
  }

  void _persistConfig() {
    final vaultId = _activeVaultId?.trim();
    if (vaultId != null && vaultId.isNotEmpty) {
      settingsStore.saveForVaultSync(vaultId, _config);
    } else {
      settingsStore.saveSync(_config);
    }
  }

  void _resetDetachedState() {
    _fileVault = null;
    _overrideFileSyncTransport = null;
    _activeVaultId = null;
    _activeVaultDisplayName = null;
    _config = const SyncClientConfig();
    _hasDirectDeviceToken = false;
    _hasRelayMasterKey = false;
    _relayMasterKeyId = null;
    _hasWebDavCredentials = false;
    _hasS3Credentials = false;
    _pendingOutboxCount = 0;
    _openConflictCount = 0;
    _openConflicts = const <SyncConflict>[];
    _pairedDevices = const <SyncDeviceRecord>[];
    _activePairingCode = null;
    _lastErrorCode = null;
    _lastErrorMessage = null;
    _lastSkippedPrivateCount = 0;
    _lastRunResult = null;
    _activeChannelLabel = null;
    _lastObservedRemoteSeq = 0;
    _discoveredPeers = const <DiscoveredLanPeer>[];
  }

  Future<bool> _bindVaultConfigAndSecrets(
    String vaultId, {
    String? displayName,
    required int generation,
  }) async {
    final trimmedVaultId = vaultId.trim();
    _activeVaultId = trimmedVaultId;
    final trimmedDisplay = displayName?.trim();
    _activeVaultDisplayName = (trimmedDisplay == null || trimmedDisplay.isEmpty)
        ? null
        : trimmedDisplay;

    // Reset transient state from any previously attached vault.
    _activePairingCode = null;
    _lastErrorCode = null;
    _lastErrorMessage = null;
    _lastSkippedPrivateCount = 0;
    _lastRunResult = null;
    _activeChannelLabel = null;
    _lastObservedRemoteSeq = 0;
    _discoveredPeers = const <DiscoveredLanPeer>[];

    final loaded = settingsStore.loadForVaultSync(trimmedVaultId);
    _config = loaded.config;
    if (loaded.recoveredFromCorrupt) {
      _recoveredCorruptSyncSettings = true;
    }

    if (loaded.isLegacyOwner) {
      await _migrateLegacyUnscopedSecretsToVault(trimmedVaultId);
      if (_isDisposed || _isStopping || generation != _attachGeneration) {
        return false;
      }
    }

    await _refreshSecretMetadata(vaultId: trimmedVaultId);
    if (_isDisposed || _isStopping || generation != _attachGeneration) {
      return false;
    }
    return true;
  }

  /// Idempotently copies legacy unscoped v1 sync secrets into vault-scoped keys
  /// for [vaultId] and deletes each unscoped key once safely persisted so no
  /// secondary vault can ever inherit vault #1's credentials (`INV-08`).
  Future<void> _migrateLegacyUnscopedSecretsToVault(String vaultId) async {
    for (final baseKey in BlinkSecretKeys.allSyncKeys) {
      try {
        final legacyValue = await secretStore.read(baseKey);
        if (legacyValue == null || legacyValue.isEmpty) {
          continue;
        }
        final scopedKey = BlinkSecretKeys.forVault(vaultId, baseKey);
        final existingScoped = await secretStore.read(scopedKey);
        if (existingScoped == null || existingScoped.isEmpty) {
          await secretStore.write(scopedKey, legacyValue);
        }
        await secretStore.delete(baseKey);
      } catch (_) {
        // Keep unscoped secret intact on transient store failure so migration
        // can cleanly retry on next attach without data loss.
      }
    }
  }

  Future<void> _refreshSecretMetadata({String? vaultId}) async {
    final targetVaultId = vaultId ?? _activeVaultId;
    try {
      final token = await secretStore.read(
        _scopedSecretKeyFor(targetVaultId, BlinkSecretKeys.directDeviceToken),
      );
      _hasDirectDeviceToken = token != null && token.isNotEmpty;
    } catch (_) {
      _hasDirectDeviceToken = false;
    }

    try {
      final masterRaw = await secretStore.read(
        _scopedSecretKeyFor(targetVaultId, BlinkSecretKeys.relayMasterKey),
      );
      if (masterRaw != null && masterRaw.trim().isNotEmpty) {
        final key = SyncMasterKey.fromBase64Url(masterRaw);
        _hasRelayMasterKey = true;
        _relayMasterKeyId = key.keyId;
      } else {
        _hasRelayMasterKey = false;
        _relayMasterKeyId = null;
      }
    } catch (_) {
      _hasRelayMasterKey = false;
      _relayMasterKeyId = null;
    }

    try {
      final webdavPass = await secretStore.read(
        _scopedSecretKeyFor(targetVaultId, BlinkSecretKeys.relayWebDavPassword),
      );
      final webdavBearer = await secretStore.read(
        _scopedSecretKeyFor(
          targetVaultId,
          BlinkSecretKeys.relayWebDavBearerToken,
        ),
      );
      final s3Key = await secretStore.read(
        _scopedSecretKeyFor(targetVaultId, BlinkSecretKeys.relayS3AccessKeyId),
      );
      final s3Secret = await secretStore.read(
        _scopedSecretKeyFor(
          targetVaultId,
          BlinkSecretKeys.relayS3SecretAccessKey,
        ),
      );
      _hasWebDavCredentials =
          (webdavPass != null && webdavPass.isNotEmpty) ||
          (webdavBearer != null && webdavBearer.isNotEmpty);
      _hasS3Credentials =
          (s3Key != null &&
          s3Key.isNotEmpty &&
          s3Secret != null &&
          s3Secret.isNotEmpty);
    } catch (_) {
      _hasWebDavCredentials = false;
      _hasS3Credentials = false;
    }
  }

  Future<RelaySecrets> _loadRelaySecrets({String? vaultId}) async {
    final targetVaultId = vaultId ?? _activeVaultId;
    final masterRaw = await secretStore.read(
      _scopedSecretKeyFor(targetVaultId, BlinkSecretKeys.relayMasterKey),
    );
    final masterKey = (masterRaw != null && masterRaw.trim().isNotEmpty)
        ? SyncMasterKey.fromBase64Url(masterRaw)
        : null;
    return RelaySecrets(
      masterKey: masterKey,
      webdavPassword: await secretStore.read(
        _scopedSecretKeyFor(targetVaultId, BlinkSecretKeys.relayWebDavPassword),
      ),
      webdavBearerToken: await secretStore.read(
        _scopedSecretKeyFor(
          targetVaultId,
          BlinkSecretKeys.relayWebDavBearerToken,
        ),
      ),
      s3AccessKeyId: await secretStore.read(
        _scopedSecretKeyFor(targetVaultId, BlinkSecretKeys.relayS3AccessKeyId),
      ),
      s3SecretAccessKey: await secretStore.read(
        _scopedSecretKeyFor(
          targetVaultId,
          BlinkSecretKeys.relayS3SecretAccessKey,
        ),
      ),
      s3SessionToken: await secretStore.read(
        _scopedSecretKeyFor(targetVaultId, BlinkSecretKeys.relayS3SessionToken),
      ),
    );
  }

  void _recomputeBaselineStatus() {
    if (_isSyncing) {
      _uiStatus = BlinkSyncUiStatus.syncing;
      return;
    }
    if (_openConflictCount > 0) {
      _uiStatus = BlinkSyncUiStatus.conflictPending;
      return;
    }
    if (!isConfigured) {
      _uiStatus = BlinkSyncUiStatus.unconfigured;
      return;
    }
    if (_pendingOutboxCount > 0) {
      _uiStatus = BlinkSyncUiStatus.offlinePending;
      return;
    }
    _uiStatus = BlinkSyncUiStatus.idleSynced;
  }

  void _applyBlinkException(BlinkException error) {
    _lastErrorCode = error.code;
    switch (error.code) {
      case BlinkErrorCode.peerAsleep:
        _uiStatus = BlinkSyncUiStatus.peerAsleep;
        _lastErrorMessage =
            '同步对端当前离线或休眠，$_pendingOutboxCount 项本地变更已安全排队，恢复在线后自动同步。';
      case BlinkErrorCode.deviceRevoked:
        _uiStatus = BlinkSyncUiStatus.deviceRevoked;
        _lastErrorMessage = '当前设备同步访问权限已被吊销，请重新获取配对码完成配对。';
      case BlinkErrorCode.channelMismatch:
      case BlinkErrorCode.protocolMismatch:
        _uiStatus = BlinkSyncUiStatus.channelMismatch;
        _lastErrorMessage =
            '同步节点通道或协议版本不匹配（当前通道：${expectedChannel.wireValue}）。';
      case BlinkErrorCode.privacyBlocked:
        _uiStatus = BlinkSyncUiStatus.privacyBlocked;
        _lastErrorMessage = '隐私策略拦截：#private 条目禁止经当前云中继传输。';
      case BlinkErrorCode.authRequired:
        _uiStatus = BlinkSyncUiStatus.error;
        _lastErrorMessage = '同步鉴权失败（auth_required），请核对配对码、主密钥或中继凭据。';
      default:
        _uiStatus = BlinkSyncUiStatus.error;
        _lastErrorMessage = '同步出错（${error.code.wireCode}）：${error.message}';
    }
    _safeNotify();
  }

  void _setError(BlinkErrorCode code, String message) {
    _lastErrorCode = code;
    _lastErrorMessage = message;
    _uiStatus = switch (code) {
      BlinkErrorCode.peerAsleep => BlinkSyncUiStatus.peerAsleep,
      BlinkErrorCode.deviceRevoked => BlinkSyncUiStatus.deviceRevoked,
      BlinkErrorCode.channelMismatch ||
      BlinkErrorCode.protocolMismatch => BlinkSyncUiStatus.channelMismatch,
      BlinkErrorCode.privacyBlocked => BlinkSyncUiStatus.privacyBlocked,
      _ => BlinkSyncUiStatus.error,
    };
    _safeNotify();
  }

  Future<void> _detachCurrentVault({Duration? inFlightWaitTimeout}) async {
    final waitBudget = inFlightWaitTimeout ?? detachWaitTimeout;
    _isStopping = true;
    _writeDebounceTimer?.cancel();
    _writeDebounceTimer = null;
    await _stopSseWakeupLoop();
    final inFlight = _syncInFlight;
    if (inFlight != null) {
      try {
        await inFlight.timeout(waitBudget);
      } catch (_) {}
    }
    final followUp = _followUpSyncFuture;
    if (followUp != null) {
      try {
        await followUp.timeout(waitBudget);
      } catch (_) {}
    }
    if (_inFlightFileDownloads.isNotEmpty) {
      final pendingDownloads = _inFlightFileDownloads.values
          .map((future) => future.then((_) {}))
          .toList(growable: false);
      try {
        await Future.wait<void>(pendingDownloads).timeout(waitBudget);
      } catch (_) {}
    }
    _syncInFlight = null;
    _followUpSyncFuture = null;
    _followUpManual = false;
    _isSyncing = false;
    await _stopDesktopHostInternal();
    await _detachFileSyncEngine();
    _activeVaultId = null;
    _activeVaultDisplayName = null;
  }

  Future<void> _detachFileSyncEngine() async {
    await _fileSeqSub?.cancel();
    _fileSeqSub = null;
    await _fileRulesSub?.cancel();
    _fileRulesSub = null;
    await _fileReconcileSub?.cancel();
    _fileReconcileSub = null;
    _captureInFlight = false;
    _oversizedSkippedFiles = const <OversizedSyncSkippedFile>[];
    final engine = _fileSyncEngine;
    final owned = _ownsFileSyncEngine;
    _fileSyncEngine = null;
    _ownsFileSyncEngine = false;
    _fileVault = null;
    _overrideFileSyncTransport = null;
    _fileTransferStates.clear();
    _inFlightFileDownloads.clear();
    _activeDownloadFileIds.clear();
    _onDemandDownloadedFileIds.clear();
    if (engine != null && owned) {
      await engine.dispose();
    }
  }

  static bool _hasUriUserInfo(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return false;
    }
    final withScheme =
        (trimmed.startsWith('http://') || trimmed.startsWith('https://'))
        ? trimmed
        : 'http://$trimmed';
    final parsed = Uri.tryParse(withScheme);
    return parsed != null && parsed.userInfo.isNotEmpty;
  }

  static Uri? _parseSyncUri(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    final withScheme =
        (trimmed.startsWith('http://') || trimmed.startsWith('https://'))
        ? trimmed
        : 'http://$trimmed';
    final parsed = Uri.tryParse(withScheme);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.trim().isEmpty ||
        parsed.userInfo.isNotEmpty) {
      return null;
    }
    return parsed;
  }

  static RelayObjectStore _defaultRelayStoreFactory(
    SyncClientConfig config,
    RelaySecrets secrets,
  ) {
    final endpoint = _parseSyncUri(config.relayEndpoint ?? '');
    if (endpoint == null) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Invalid relay endpoint URL',
      );
    }
    switch (config.relayProtocol) {
      case RelayProtocol.webdav:
        return WebDavClient(
          baseUri: endpoint,
          username: config.relayUsername,
          password: secrets.webdavPassword,
          bearerToken: secrets.webdavBearerToken,
        );
      case RelayProtocol.s3:
        final bucket = config.relayBucket?.trim() ?? '';
        final accessKey = secrets.s3AccessKeyId?.trim() ?? '';
        final secretKey = secrets.s3SecretAccessKey?.trim() ?? '';
        if (bucket.isEmpty || accessKey.isEmpty || secretKey.isEmpty) {
          throw BlinkException(
            code: BlinkErrorCode.authRequired,
            message:
                'S3 bucket, Access Key ID, and Secret Access Key are required',
          );
        }
        return S3Client(
          endpoint: endpoint,
          bucket: bucket,
          region: config.relayRegion,
          accessKeyId: accessKey,
          secretAccessKey: secretKey,
          sessionToken: secrets.s3SessionToken,
          keyPrefix: config.relayKeyPrefix,
          usePathStyle: config.relayUsePathStyle,
        );
    }
  }

  static FileSyncRunResult _mergeRunResults(
    FileSyncRunResult a,
    FileSyncRunResult b,
  ) {
    final oversizedByPath = <String, OversizedSyncSkippedFile>{
      for (final item in a.skippedOversizedFiles) item.relPath: item,
      for (final item in b.skippedOversizedFiles) item.relPath: item,
    };
    final mergedOversized = oversizedByPath.values.toList(growable: false)
      ..sort((x, y) => x.relPath.compareTo(y.relPath));
    return FileSyncRunResult(
      pushedOps: a.pushedOps + b.pushedOps,
      duplicateOps: a.duplicateOps + b.duplicateOps,
      pulledOps: a.pulledOps + b.pulledOps,
      appliedOps: a.appliedOps + b.appliedOps,
      skippedPrivateOps: a.skippedPrivateOps + b.skippedPrivateOps,
      skippedBlockedDeleteOps:
          a.skippedBlockedDeleteOps + b.skippedBlockedDeleteOps,
      skippedIgnoredOps: a.skippedIgnoredOps + b.skippedIgnoredOps,
      skippedOversizedOps: a.skippedOversizedOps + b.skippedOversizedOps,
      skippedOversizedFiles: List<OversizedSyncSkippedFile>.unmodifiable(
        mergedOversized,
      ),
      conflictsCreated: a.conflictsCreated + b.conflictsCreated,
      placeholdersCreated: a.placeholdersCreated + b.placeholdersCreated,
      noticesCreated: a.noticesCreated + b.noticesCreated,
      blobsUploaded: a.blobsUploaded + b.blobsUploaded,
      blobsDownloaded: a.blobsDownloaded + b.blobsDownloaded,
      completedAtUtc: b.completedAtUtc,
    );
  }

  void _safeNotify() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _attachGeneration++;
    _isStopping = true;
    _isDisposed = true;
    _sseGeneration++;
    _writeDebounceTimer?.cancel();
    _sseReconnectTimer?.cancel();
    unawaited(stopForShutdown());
    unawaited(_lanDiscovery.dispose());
    super.dispose();
  }
}
