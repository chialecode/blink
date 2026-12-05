import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart' as cg;

import '../bfm/bfm_engine.dart';
import '../errors/blink_error.dart';
import '../models/blink_models.dart';
import '../storage/blob_store.dart';
import '../utils/uuid_v7.dart';
import 'sync_crypto.dart';
import 'sync_models.dart';
import 'sync_transport.dart';

/// Minimal object-store backend contract implemented by [WebDavClient] and [S3Client].
abstract interface class RelayObjectStore {
  /// Stable identifier used in `sync_state` cursor keys.
  String get storeId;

  Future<void> checkConnection();

  Future<void> ensurePrefix(String prefix);

  Future<List<String>> listKeys(String prefix);

  Future<bool> exists(String key);

  Future<void> putBytes(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  });

  Future<Uint8List?> getBytes(String key);

  Future<void> deleteKey(String key);

  void close();
}

/// Client-side E2EE async relay implementing [SyncTransport] over WebDAV or S3 (`AC-05`, `INV-03`, `INV-08`).
///
/// Storage layout (NEVER uploads live `blink.db`):
/// - `vault.meta.enc`: encrypted vault metadata (`vault_id`, `channel`, `protocol_version`)
/// - Protocol v2 (format 1):
///   - `oplogs/<device_id>/<batch_uuidv7>.enc`: append-only immutable encrypted OpLog segments
///   - `blobs/<hmac_id>.enc`: blinded content-addressed encrypted attachments
/// - Protocol v3 (format 2 file-level sync, `SPK-FV-05` R3):
///   - `v3/oplogs/<device_id>/<batch_uuidv7>.enc`: isolated append-only encrypted OpLog segments
///   - `v3/blobs/<hmac_id>.enc`: blinded encrypted single-segment object or segmented manifest
///   - `v3/blobs/<hmac_id>.seg.<000000>.enc`: E2EE segments for large files
///
/// Enforces physical [excludePrivateFromRelay] (default `true`): any op with
/// `privacy_level == 'private'` sends **0 bytes** to the relay store.
final class EncryptedRelayTransport implements SyncTransport {
  EncryptedRelayTransport({
    required this.store,
    required this.masterKey,
    required this.localVaultId,
    required this.expectedChannel,
    required this.localDeviceId,
    this.excludePrivateFromRelay = true,
    this.protocolVersion = currentSyncProtocolVersion,
    this.allowUpgradeVaultMeta = false,
    this.maxSegmentBytes = 1024 * 1024,
    SyncCrypto? cryptoEngine,
    SyncStateStore? stateStore,
    String? transportId,
  }) : assert(protocolVersion >= 1, 'protocolVersion must be >= 1'),
       assert(maxSegmentBytes > 0, 'maxSegmentBytes must be > 0'),
       _crypto = cryptoEngine ?? SyncCrypto(),
       _stateStore = stateStore ?? _InMemorySyncStateStore(),
       transportId = transportId ?? 'relay:${store.storeId}';

  /// Creates an E2EE async relay transport configured for M5 format 2 file-level sync (`v3`).
  factory EncryptedRelayTransport.forFileSync({
    required RelayObjectStore store,
    required SyncMasterKey masterKey,
    required String localVaultId,
    required BlinkChannel expectedChannel,
    required String localDeviceId,
    bool excludePrivateFromRelay = true,
    bool allowUpgradeVaultMeta = false,
    int maxSegmentBytes = 1024 * 1024,
    SyncCrypto? cryptoEngine,
    SyncStateStore? stateStore,
    String? transportId,
  }) => EncryptedRelayTransport(
    store: store,
    masterKey: masterKey,
    localVaultId: localVaultId,
    expectedChannel: expectedChannel,
    localDeviceId: localDeviceId,
    excludePrivateFromRelay: excludePrivateFromRelay,
    protocolVersion: currentFileSyncProtocolVersion,
    allowUpgradeVaultMeta: allowUpgradeVaultMeta,
    maxSegmentBytes: maxSegmentBytes,
    cryptoEngine: cryptoEngine,
    stateStore: stateStore,
    transportId: transportId,
  );

  final RelayObjectStore store;
  final SyncMasterKey masterKey;
  final String localVaultId;
  final BlinkChannel expectedChannel;
  final String localDeviceId;

  /// Physical `#private` relay exclusion switch (`INV-03`, `AC-05`, default `true`).
  final bool excludePrivateFromRelay;

  /// Sync wire protocol version (`2` for M4 format 1, `3` for M5 format 2).
  final int protocolVersion;

  /// When `true` and an existing `vault.meta.enc` carries an older protocol
  /// version (`proto < protocolVersion`), [checkHealth] atomically upgrades
  /// `vault.meta.enc` first before any `v3/` objects are written (`SPK-FV-05` R3).
  final bool allowUpgradeVaultMeta;

  /// Maximum plaintext bytes per E2EE blob segment for protocol v3+.
  final int maxSegmentBytes;

  final SyncCrypto _crypto;
  final SyncStateStore _stateStore;

  String? _canonicalRelayVaultId;
  final Map<String, String> _pendingDeviceWatermarks = <String, String>{};

  static const String _vaultMetaKey = 'vault.meta.enc';
  static const int _segmentedManifestSentinel = 0xFFFF;

  String get _oplogPrefix => protocolVersion >= currentFileSyncProtocolVersion
      ? 'v$protocolVersion/oplogs'
      : 'oplogs';

  String get _blobPrefix => protocolVersion >= currentFileSyncProtocolVersion
      ? 'v$protocolVersion/blobs'
      : 'blobs';

  @override
  final String transportId;

  @override
  bool get isRelayTransport => true;

  @override
  bool get excludesPrivateOps => excludePrivateFromRelay;

  /// Canonical `vault_id` negotiated via `vault.meta.enc` (discovered automatically
  /// on new-device recovery from a recovery code).
  String get effectiveVaultId => _canonicalRelayVaultId ?? localVaultId;

  void close() => store.close();

  @override
  Future<SyncPeerHealth> checkHealth() async {
    await store.checkConnection();
    final metaKey = await _crypto.deriveVaultMetaKey(masterKey);
    final existing = await store.getBytes(_vaultMetaKey);
    if (existing != null) {
      final decoded = await _crypto.decryptJsonObject(
        envelope: existing,
        key: metaKey,
        aadContext: _vaultMetaKey,
      );
      final channel = BlinkChannel.tryParse(decoded['channel'] as String?);
      final proto = decoded['protocol_version'];
      final relayVaultId = decoded['vault_id'] as String?;
      if (channel == null ||
          proto is! int ||
          relayVaultId == null ||
          relayVaultId.isEmpty) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message: 'Corrupt encrypted vault.meta.enc on relay',
        );
      }
      if (channel != expectedChannel) {
        throw BlinkException(
          code: BlinkErrorCode.channelMismatch,
          message:
              'Relay channel "${channel.wireValue}" != expected "${expectedChannel.wireValue}"',
        );
      }
      if (proto != protocolVersion) {
        if (allowUpgradeVaultMeta && proto < protocolVersion) {
          final upgradedMeta = <String, Object?>{
            ...decoded,
            'vault_id': relayVaultId,
            'channel': channel.wireValue,
            'protocol_version': protocolVersion,
            'upgraded_at': DateTime.now().toUtc().toIso8601String(),
          };
          final upgradedBytes = await _crypto.encryptJsonObject(
            payload: upgradedMeta,
            key: metaKey,
            aadContext: _vaultMetaKey,
          );
          await store.putBytes(_vaultMetaKey, upgradedBytes);
          _canonicalRelayVaultId = relayVaultId;
          return SyncPeerHealth(
            channel: channel,
            protocolVersion: protocolVersion,
            vaultId: relayVaultId,
            deviceId: transportId,
            deviceName: 'Encrypted Relay (${store.storeId})',
            latestSeqId: 0,
          );
        }
        throw BlinkException(
          code: BlinkErrorCode.protocolMismatch,
          message:
              '同步协议版本不兼容（云中继 v$proto，本机 v$protocolVersion）：请先升级 BLINK 后再同步。',
          diagnostics: <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: 'sync_protocol_mismatch_upgrade_required',
              message: 'Relay protocol v$proto != expected v$protocolVersion',
            ),
          ],
        );
      }
      _canonicalRelayVaultId = relayVaultId;
      return SyncPeerHealth(
        channel: channel,
        protocolVersion: proto,
        vaultId: relayVaultId,
        deviceId: transportId,
        deviceName: 'Encrypted Relay (${store.storeId})',
        latestSeqId: 0,
      );
    }

    _canonicalRelayVaultId = localVaultId;
    final createdMeta = <String, Object?>{
      'vault_id': localVaultId,
      'channel': expectedChannel.wireValue,
      'protocol_version': protocolVersion,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    final encrypted = await _crypto.encryptJsonObject(
      payload: createdMeta,
      key: metaKey,
      aadContext: _vaultMetaKey,
    );
    await store.putBytes(_vaultMetaKey, encrypted);
    return SyncPeerHealth(
      channel: expectedChannel,
      protocolVersion: protocolVersion,
      vaultId: localVaultId,
      deviceId: transportId,
      deviceName: 'Encrypted Relay (${store.storeId})',
      latestSeqId: 0,
    );
  }

  @override
  Future<PushOpsResult> pushOps(List<SyncOpEnvelope> ops) async {
    if (_canonicalRelayVaultId == null) {
      await checkHealth();
    }
    final allowedOps = <SyncOpEnvelope>[];
    var skippedPrivate = 0;

    for (final op in ops) {
      if (excludePrivateFromRelay && _isPrivateEnvelope(op)) {
        // Hard physical exclusion before serialization/encryption (`INV-03`, `AC-05`).
        skippedPrivate += 1;
        continue;
      }
      allowedOps.add(op);
    }

    if (allowedOps.isEmpty) {
      // Zero bytes sent to relay!
      return PushOpsResult(
        acceptedCount: 0,
        duplicateCount: 0,
        latestSeqId: 0,
        skippedPrivateCount: skippedPrivate,
      );
    }

    final vaultId = effectiveVaultId;
    final batchId = generateUuidV7();
    final objectKey = '$_oplogPrefix/$localDeviceId/$batchId.enc';
    final oplogKey = await _crypto.deriveOplogKey(
      masterKey: masterKey,
      vaultId: vaultId,
    );

    final batchPayload = <String, Object?>{
      'batch_id': batchId,
      'vault_id': vaultId,
      'channel': expectedChannel.wireValue,
      'protocol_version': protocolVersion,
      'device_id': localDeviceId,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'ops': allowedOps.map((op) => op.toJson()).toList(growable: false),
    };

    final encryptedBytes = await _crypto.encryptJsonObject(
      payload: batchPayload,
      key: oplogKey,
      aadContext: '$vaultId:$objectKey',
    );
    await store.putBytes(objectKey, encryptedBytes);

    return PushOpsResult(
      acceptedCount: allowedOps.length,
      duplicateCount: 0,
      latestSeqId: 0,
      acceptedClientOpIds: allowedOps
          .map((op) => op.clientOpId)
          .toList(growable: false),
      skippedPrivateCount: skippedPrivate,
    );
  }

  @override
  Future<PullOpsResult> pullOps({
    required int sinceSeq,
    int limit = 200,
  }) async {
    if (_canonicalRelayVaultId == null) {
      await checkHealth();
    }
    _pendingDeviceWatermarks.clear();

    final vaultId = effectiveVaultId;
    final oplogKey = await _crypto.deriveOplogKey(
      masterKey: masterKey,
      vaultId: vaultId,
    );

    final allKeys = await store.listKeys(_oplogPrefix);
    final prefixParts = _oplogPrefix.split('/');
    final expectedParts = prefixParts.length + 2;
    final perDeviceBatches = <String, List<({String fileName, String key})>>{};
    for (final key in allKeys) {
      if (!key.endsWith('.enc')) {
        continue;
      }
      final parts = key.split('/');
      if (parts.length != expectedParts) {
        continue;
      }
      var prefixMatches = true;
      for (var i = 0; i < prefixParts.length; i++) {
        if (parts[i] != prefixParts[i]) {
          prefixMatches = false;
          break;
        }
      }
      if (!prefixMatches) {
        continue;
      }
      final remoteDeviceId = parts[prefixParts.length];
      final fileName = parts[prefixParts.length + 1];
      if (remoteDeviceId == localDeviceId) {
        continue;
      }
      perDeviceBatches
          .putIfAbsent(
            remoteDeviceId,
            () => <({String fileName, String key})>[],
          )
          .add((fileName: fileName, key: key));
    }

    final collectedOps = <SyncOpEnvelope>[];
    final sortedDeviceIds = perDeviceBatches.keys.toList()..sort();

    for (final remoteDeviceId in sortedDeviceIds) {
      final batches = perDeviceBatches[remoteDeviceId]!
        ..sort((a, b) => a.fileName.compareTo(b.fileName));
      final wmKey = _deviceWatermarkKey(remoteDeviceId);
      final lastConsumed = _stateStore.read(wmKey) ?? '';

      String? highestConsumed;
      for (final batch in batches) {
        if (lastConsumed.isNotEmpty &&
            batch.fileName.compareTo(lastConsumed) <= 0) {
          continue;
        }
        final ciphertext = await store.getBytes(batch.key);
        if (ciphertext == null) {
          continue;
        }
        final decoded = await _crypto.decryptJsonObject(
          envelope: ciphertext,
          key: oplogKey,
          aadContext: '$vaultId:${batch.key}',
        );
        if (decoded['vault_id'] != vaultId) {
          throw BlinkException(
            code: BlinkErrorCode.protocolMismatch,
            message: 'Decrypted relay batch vault_id mismatch',
          );
        }
        if (decoded['channel'] != expectedChannel.wireValue) {
          throw BlinkException(
            code: BlinkErrorCode.channelMismatch,
            message: 'Decrypted relay batch channel mismatch',
          );
        }
        final batchProto = decoded['protocol_version'];
        if (batchProto is! int || batchProto != protocolVersion) {
          throw BlinkException(
            code: BlinkErrorCode.protocolMismatch,
            message:
                '同步协议版本不兼容（批次协议 v$batchProto，本机 v$protocolVersion）：请先升级 BLINK 后再同步。',
            diagnostics: <BlinkDiagnostic>[
              BlinkDiagnostic(
                code: 'sync_protocol_mismatch_upgrade_required',
                message:
                    'Decrypted relay batch protocol_version $batchProto != $protocolVersion',
              ),
            ],
          );
        }
        final rawOps = decoded['ops'];
        if (rawOps is List) {
          for (final item in rawOps) {
            if (item is Map) {
              collectedOps.add(
                SyncOpEnvelope.fromJson(
                  item.map(
                    (k, v) => MapEntry<String, Object?>(k.toString(), v),
                  ),
                ),
              );
            }
          }
        }
        highestConsumed = batch.fileName;
      }

      if (highestConsumed != null) {
        _pendingDeviceWatermarks[wmKey] = highestConsumed;
      }
    }

    collectedOps.sort(SyncOpEnvelope.compareCausalOrder);
    return PullOpsResult(
      ops: collectedOps,
      nextCursorSeq: sinceSeq,
      hasMore: false,
    );
  }

  @override
  Future<void> commitPullCursor(int nextCursorSeq) async {
    for (final entry in _pendingDeviceWatermarks.entries) {
      _stateStore.write(entry.key, entry.value);
    }
    _pendingDeviceWatermarks.clear();
  }

  @override
  Future<bool> hasBlob(String sha256) async {
    if (!isValidBlobSha256(sha256)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Invalid blob SHA-256 digest',
      );
    }
    if (_canonicalRelayVaultId == null) {
      await checkHealth();
    }
    final key = await _blobObjectKey(sha256);
    return store.exists(key);
  }

  @override
  Future<void> uploadBlob({
    required String sha256,
    required Uint8List bytes,
    required String mimeType,
  }) async {
    if (!isValidBlobSha256(sha256)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Invalid blob SHA-256 digest',
      );
    }
    final actualSha = crypto.sha256.convert(bytes).toString();
    if (actualSha != sha256) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Blob bytes do not match SHA-256 before E2EE upload',
      );
    }
    if (_canonicalRelayVaultId == null) {
      await checkHealth();
    }
    final vaultId = effectiveVaultId;
    final blinded = await _crypto.blindBlobId(
      masterKey: masterKey,
      vaultId: vaultId,
      sha256: sha256,
    );
    final key = '$_blobPrefix/$blinded.enc';
    final blobKey = await _crypto.deriveBlobKey(
      masterKey: masterKey,
      vaultId: vaultId,
    );

    if (protocolVersion >= currentFileSyncProtocolVersion &&
        bytes.length > maxSegmentBytes) {
      final segmentHashes = <String>[];
      var segIndex = 0;
      for (var offset = 0; offset < bytes.length; offset += maxSegmentBytes) {
        final end = (offset + maxSegmentBytes).clamp(0, bytes.length);
        final segBytes = Uint8List.sublistView(bytes, offset, end);
        segmentHashes.add(crypto.sha256.convert(segBytes).toString());
        final segKey = _blobSegmentKey(blinded, segIndex);
        final segCiphertext = await _crypto.encryptBytes(
          plaintext: segBytes,
          key: blobKey,
          aadContext: '$vaultId:$segKey',
        );
        await store.putBytes(segKey, segCiphertext);
        segIndex += 1;
      }
      final manifest = _packSegmentedBlobManifest(
        sha256: sha256,
        mimeType: mimeType,
        totalLength: bytes.length,
        segmentSize: maxSegmentBytes,
        segmentSha256s: segmentHashes,
      );
      final manifestCiphertext = await _crypto.encryptBytes(
        plaintext: manifest,
        key: blobKey,
        aadContext: '$vaultId:$key',
      );
      await store.putBytes(key, manifestCiphertext);
      return;
    }

    // Prefix plaintext with a minimal JSON header so MIME type is encrypted too (`AC-05`).
    final wrapped = _packBlobPlaintext(mimeType: mimeType, bytes: bytes);
    final ciphertext = await _crypto.encryptBytes(
      plaintext: wrapped,
      key: blobKey,
      aadContext: '$vaultId:$key',
    );
    await store.putBytes(key, ciphertext);
  }

  @override
  Future<BlobRangeResponse> downloadBlobRange({
    required String sha256,
    int startOffset = 0,
    int? endOffsetInclusive,
  }) async {
    if (!isValidBlobSha256(sha256)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Invalid blob SHA-256 digest',
      );
    }
    if (_canonicalRelayVaultId == null) {
      await checkHealth();
    }
    final vaultId = effectiveVaultId;
    final blinded = await _crypto.blindBlobId(
      masterKey: masterKey,
      vaultId: vaultId,
      sha256: sha256,
    );
    final key = '$_blobPrefix/$blinded.enc';
    final ciphertext = await store.getBytes(key);
    if (ciphertext == null) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Encrypted blob not found on relay',
      );
    }
    final blobKey = await _crypto.deriveBlobKey(
      masterKey: masterKey,
      vaultId: vaultId,
    );
    final wrapped = await _crypto.decryptBytes(
      envelope: ciphertext,
      key: blobKey,
      aadContext: '$vaultId:$key',
    );

    if (_isSegmentedManifest(wrapped)) {
      return _downloadSegmentedBlobRange(
        wrappedManifest: wrapped,
        expectedSha256: sha256,
        vaultId: vaultId,
        blinded: blinded,
        blobKey: blobKey,
        startOffset: startOffset,
        endOffsetInclusive: endOffsetInclusive,
      );
    }

    final unpacked = _unpackBlobPlaintext(wrapped);
    final actualSha = crypto.sha256.convert(unpacked.bytes).toString();
    if (actualSha != sha256) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Decrypted relay blob failed SHA-256 integrity verification',
      );
    }

    final total = unpacked.bytes.length;
    if (startOffset == 0 &&
        (endOffsetInclusive == null || endOffsetInclusive >= total - 1)) {
      return BlobRangeResponse(
        bytes: unpacked.bytes,
        startOffset: 0,
        totalLength: total,
        isPartial: false,
        mimeType: unpacked.mimeType,
      );
    }

    final clampedStart = startOffset.clamp(0, total);
    final clampedEnd = endOffsetInclusive == null
        ? total
        : (endOffsetInclusive + 1).clamp(clampedStart, total);
    return BlobRangeResponse(
      bytes: Uint8List.sublistView(unpacked.bytes, clampedStart, clampedEnd),
      startOffset: clampedStart,
      totalLength: total,
      isPartial: clampedStart > 0 || clampedEnd < total,
      mimeType: unpacked.mimeType,
    );
  }

  Future<BlobRangeResponse> _downloadSegmentedBlobRange({
    required Uint8List wrappedManifest,
    required String expectedSha256,
    required String vaultId,
    required String blinded,
    required cg.SecretKey blobKey,
    required int startOffset,
    required int? endOffsetInclusive,
  }) async {
    final manifestJson = jsonDecode(
      utf8.decode(Uint8List.sublistView(wrappedManifest, 2)),
    );
    if (manifestJson is! Map) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Decrypted segmented blob manifest is malformed',
      );
    }
    final manifestSha = manifestJson['sha256'] as String?;
    final totalLength = manifestJson['total_length'];
    final segmentSize = manifestJson['segment_size'];
    final rawHashes = manifestJson['segment_sha256s'];
    final mimeType =
        (manifestJson['mime_type'] as String?) ?? 'application/octet-stream';
    if (manifestSha != expectedSha256 ||
        totalLength is! int ||
        totalLength < 0 ||
        segmentSize is! int ||
        segmentSize <= 0 ||
        rawHashes is! List) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Decrypted segmented blob manifest failed validation',
      );
    }
    final segmentHashes = rawHashes.whereType<String>().toList(growable: false);
    if (segmentHashes.length != rawHashes.length || segmentHashes.isEmpty) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Decrypted segmented blob manifest has invalid segment hashes',
      );
    }

    final clampedStart = startOffset.clamp(0, totalLength);
    final clampedEnd = endOffsetInclusive == null
        ? totalLength
        : (endOffsetInclusive + 1).clamp(clampedStart, totalLength);
    if (clampedStart >= clampedEnd) {
      return BlobRangeResponse(
        bytes: Uint8List(0),
        startOffset: clampedStart,
        totalLength: totalLength,
        isPartial: clampedStart > 0 || clampedEnd < totalLength,
        mimeType: mimeType,
      );
    }

    final firstSeg = clampedStart ~/ segmentSize;
    final lastSeg = (clampedEnd - 1) ~/ segmentSize;
    if (lastSeg >= segmentHashes.length) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Segmented blob manifest missing segment index $lastSeg',
      );
    }

    final out = BytesBuilder(copy: false);
    for (var segIndex = firstSeg; segIndex <= lastSeg; segIndex++) {
      final segKey = _blobSegmentKey(blinded, segIndex);
      final segCipher = await store.getBytes(segKey);
      if (segCipher == null) {
        throw BlinkException(
          code: BlinkErrorCode.notFound,
          message: 'Encrypted blob segment $segIndex not found on relay',
        );
      }
      final segPlain = await _crypto.decryptBytes(
        envelope: segCipher,
        key: blobKey,
        aadContext: '$vaultId:$segKey',
      );
      final actualSegSha = crypto.sha256.convert(segPlain).toString();
      if (actualSegSha != segmentHashes[segIndex]) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message:
              'Decrypted relay blob segment $segIndex failed SHA-256 verification',
        );
      }
      final segStartOffset = segIndex * segmentSize;
      final localFrom = (clampedStart - segStartOffset).clamp(
        0,
        segPlain.length,
      );
      final localTo = (clampedEnd - segStartOffset).clamp(
        localFrom,
        segPlain.length,
      );
      out.add(Uint8List.sublistView(segPlain, localFrom, localTo));
    }

    final bytes = out.takeBytes();
    final isPartial = clampedStart > 0 || clampedEnd < totalLength;
    if (!isPartial) {
      final fullSha = crypto.sha256.convert(bytes).toString();
      if (fullSha != expectedSha256) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message: 'Assembled segmented relay blob failed SHA-256 verification',
        );
      }
    }

    return BlobRangeResponse(
      bytes: bytes,
      startOffset: clampedStart,
      totalLength: totalLength,
      isPartial: isPartial,
      mimeType: mimeType,
    );
  }

  Future<String> _blobObjectKey(String sha256) async {
    final blinded = await _crypto.blindBlobId(
      masterKey: masterKey,
      vaultId: effectiveVaultId,
      sha256: sha256,
    );
    return '$_blobPrefix/$blinded.enc';
  }

  String _blobSegmentKey(String blinded, int index) =>
      '$_blobPrefix/$blinded.seg.${index.toString().padLeft(6, '0')}.enc';

  String _deviceWatermarkKey(String remoteDeviceId) =>
      protocolVersion >= currentFileSyncProtocolVersion
      ? 'relay_wm_v$protocolVersion:$transportId:$remoteDeviceId'
      : 'relay_wm:$transportId:$remoteDeviceId';

  static const BfmEngine _bfm = BfmEngine();

  static bool _isPrivateEnvelope(SyncOpEnvelope op) {
    if (op.privacyLevel == PrivacyLevel.private) {
      return true;
    }
    if (op.payload['privacy_level'] == PrivacyLevel.private.wireValue) {
      return true;
    }
    if (op.payload['privacy_scope'] == 'local_with_private') {
      return true;
    }
    if (op.payload['is_private'] == true ||
        op.payload['is_private_folder'] == true) {
      return true;
    }
    for (final pathKey in const <String>[
      'rel_path',
      'old_rel_path',
      'new_rel_path',
    ]) {
      final value = op.payload[pathKey];
      if (value is String && _hasPrivateMarkerSegment(value)) {
        return true;
      }
    }
    final bodyMd = op.payload['body_md'];
    if (bodyMd is String && _bfm.parse(bodyMd).hasPrivateToken) {
      return true;
    }
    final noteMd = op.payload['note_md'];
    if (noteMd is String && _bfm.parse(noteMd).hasPrivateToken) {
      return true;
    }
    final contentMd = op.payload['content_md'];
    if (contentMd is String && _bfm.parse(contentMd).hasPrivateToken) {
      return true;
    }
    return false;
  }

  static bool _hasPrivateMarkerSegment(String relPath) =>
      relPath.split('/').any((segment) => segment == '.blink-private');

  static bool _isSegmentedManifest(Uint8List wrapped) =>
      wrapped.length >= 2 &&
      ((wrapped[0] << 8) | wrapped[1]) == _segmentedManifestSentinel;

  static Uint8List _packSegmentedBlobManifest({
    required String sha256,
    required String mimeType,
    required int totalLength,
    required int segmentSize,
    required List<String> segmentSha256s,
  }) {
    final body = utf8.encode(
      jsonEncode(<String, Object?>{
        'blink_blob_manifest': 1,
        'sha256': sha256,
        'mime_type': mimeType,
        'total_length': totalLength,
        'segment_size': segmentSize,
        'segment_sha256s': segmentSha256s,
      }),
    );
    final out = Uint8List(2 + body.length);
    out[0] = (_segmentedManifestSentinel >> 8) & 0xFF;
    out[1] = _segmentedManifestSentinel & 0xFF;
    out.setAll(2, body);
    return out;
  }

  static Uint8List _packBlobPlaintext({
    required String mimeType,
    required Uint8List bytes,
  }) {
    final mimeBytes = Uint8List.fromList(mimeType.codeUnits);
    if (mimeBytes.length >= _segmentedManifestSentinel) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'MIME type too long for encrypted blob envelope',
      );
    }
    final out = Uint8List(2 + mimeBytes.length + bytes.length);
    out[0] = (mimeBytes.length >> 8) & 0xFF;
    out[1] = mimeBytes.length & 0xFF;
    out.setAll(2, mimeBytes);
    out.setAll(2 + mimeBytes.length, bytes);
    return out;
  }

  static ({String mimeType, Uint8List bytes}) _unpackBlobPlaintext(
    Uint8List wrapped,
  ) {
    if (wrapped.length < 2) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Decrypted blob payload is malformed',
      );
    }
    final mimeLen = (wrapped[0] << 8) | wrapped[1];
    if (wrapped.length < 2 + mimeLen) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Decrypted blob MIME header truncated',
      );
    }
    final mimeType = String.fromCharCodes(
      Uint8List.sublistView(wrapped, 2, 2 + mimeLen),
    );
    final payload = Uint8List.fromList(
      Uint8List.sublistView(wrapped, 2 + mimeLen),
    );
    return (
      mimeType: mimeType.isEmpty ? 'application/octet-stream' : mimeType,
      bytes: payload,
    );
  }
}

final class _InMemorySyncStateStore implements SyncStateStore {
  final Map<String, String> _values = <String, String>{};

  @override
  String? read(String key) => _values[key];

  @override
  void write(String key, String value) => _values[key] = value;
}
