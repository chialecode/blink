@Tags(<String>['sync_loopback'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_file_sync_relay_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  Future<({FileVault vault, FileSyncEngine engine})> openNode(
    String name, {
    required String deviceName,
    FileSyncConfig config = const FileSyncConfig(),
  }) async {
    final dir = Directory(p.join(tempRoot.path, name));
    final vault = await FileVault.create(
      FileVaultConfig(
        vaultDir: dir,
        expectedChannel: BlinkChannel.blinkDev,
        deviceName: deviceName,
        clock: config.clock,
      ),
    );
    final engine = FileSyncEngine(vault: vault, config: config);
    addTearDown(() async {
      await engine.dispose();
      await vault.close();
    });
    return (vault: vault, engine: engine);
  }

  group('M5 E2EE Relay v3 Isolation, 0-Byte Private Sentinel & Mobile On-Demand', () {
    test('uses isolated v3/oplogs/ & v3/blobs/ with E2EE segmentation, zero plaintext, and 0-byte private/.blink-private relay exclusion', () async {
      final relayStore = _InMemoryRelayStore();
      final cryptoEngine = SyncCrypto();
      final masterKey = cryptoEngine.generateMasterKey();

      final desktopA = await openNode('relay-a', deviceName: 'Desktop-A');
      final desktopB = await openNode('relay-b', deviceName: 'Desktop-B');

      final relayA = EncryptedRelayTransport.forFileSync(
        store: relayStore,
        masterKey: masterKey,
        localVaultId: desktopA.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: desktopA.vault.deviceId,
        excludePrivateFromRelay: true,
        maxSegmentBytes:
            4096, // Exercise multi-segment E2EE blob upload/download!
        stateStore: desktopA.engine,
      );
      final relayB = EncryptedRelayTransport.forFileSync(
        store: relayStore,
        masterKey: masterKey,
        localVaultId: desktopB.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: desktopB.vault.deviceId,
        excludePrivateFromRelay: true,
        maxSegmentBytes: 4096,
        stateStore: desktopB.engine,
      );

      // 1. Sync a normal Markdown note + a multi-segment binary (10 KiB > 4 KiB).
      final normalNote = await desktopA.engine.writeAndRecordString(
        osRelPath: '笔记/公开文档.md',
        content: '公开中继内容 NORMAL_RELAY_SENTINEL_V3',
      );
      final multiSegBinary = Uint8List.fromList(
        List<int>.generate(10 * 1024, (i) => (i * 13 + 7) & 0xFF),
      );
      await desktopA.engine.writeAndRecordFile(
        osRelPath: '附件/big.bin',
        bytes: multiSegBinary,
      );

      final run1 = await desktopA.engine.syncWithTransport(relayA);
      expect(run1.pushedOps, equals(2));
      expect(run1.blobsUploaded, equals(2));
      expect(run1.skippedPrivateOps, equals(0));

      // Verify strict `v3/oplogs/` & `v3/blobs/` prefixing and segmented blob keys.
      expect(relayStore.objects.keys, contains('vault.meta.enc'));
      expect(
        relayStore.objects.keys.any((k) => k.startsWith('v3/oplogs/')),
        isTrue,
      );
      expect(
        relayStore.objects.keys.any((k) => k.startsWith('v3/blobs/')),
        isTrue,
      );
      expect(
        relayStore.objects.keys.any((k) => k.contains('.seg.000000.enc')),
        isTrue,
      );
      expect(
        relayStore.objects.keys.any((k) => k.startsWith('oplogs/')),
        isFalse,
      );
      expect(
        relayStore.objects.keys.any((k) => k.startsWith('blobs/')),
        isFalse,
      );

      // Zero plaintext leaked anywhere on the relay store.
      for (final entry in relayStore.objects.entries) {
        final rawText = utf8.decode(entry.value, allowMalformed: true);
        expect(rawText, isNot(contains('NORMAL_RELAY_SENTINEL_V3')));
        expect(rawText, isNot(contains('公开文档')));
        expect(rawText, isNot(contains(normalNote.file.fileId)));
      }

      // 2. 0-BYTE PRIVATE SENTINEL: tagged `#private`, `.blink-private` folder +
      //    child file, normal-then-promoted private file, and private row entity!
      relayStore.resetWriteCounters();

      final taggedPriv = await desktopA.engine.writeAndRecordString(
        osRelPath: '笔记/绝密.md',
        content: '绝密内容 PRIVATE_TAG_ZERO_EGRESS #private',
      );
      await desktopA.engine.createAndRecordFolder('机密夹', isPrivate: true);
      final folderPriv = await desktopA.engine.writeAndRecordString(
        osRelPath: '机密夹/内文.md',
        content: '私密文件夹内容 PRIVATE_FOLDER_ZERO_EGRESS',
      );
      final promoted = await desktopA.engine.writeAndRecordString(
        osRelPath: '笔记/先普通后私密.md',
        content: '最初普通 PROMOTED_PRIVATE_ZERO_EGRESS',
      );
      await desktopA.engine.writeAndRecordString(
        osRelPath: '笔记/先普通后私密.md',
        content: '随后私密 PROMOTED_PRIVATE_ZERO_EGRESS #private',
      );
      await desktopA.engine.recordRowEntityChange(
        entityLayer: SyncEntityLayer.raw,
        entityType: FileSyncEntityTypes.rawAnnotation,
        entityId: generateUuidV7(),
        fileId: taggedPriv.file.fileId,
        privacyLevel:
            PrivacyLevel.normal, // Must inherit private from linked file_id!
        payload: <String, Object?>{'note_md': 'PRIVATE_ANNOTATION_ZERO_EGRESS'},
      );

      // Even passing `excludePrivate: false` MUST NOT bypass relay exclusion!
      final privRun = await desktopA.engine.syncWithTransport(
        relayA,
        excludePrivate: false,
      );
      expect(privRun.pushedOps, equals(0));
      expect(privRun.blobsUploaded, equals(0));
      expect(privRun.skippedPrivateOps, equals(6));
      expect(relayStore.putCount, equals(0));
      expect(relayStore.putBytesTotal, equals(0));

      // 3. Desktop B recovers normal files from E2EE v3 relay (including segmented blob!),
      //    and has ZERO private files from relay.
      final pullB = await desktopB.engine.syncWithTransport(relayB);
      expect(pullB.appliedOps, equals(2));
      expect(pullB.blobsDownloaded, equals(2));
      expect(
        await desktopB.vault.layout.fileOf('笔记/公开文档.md').readAsString(),
        equals('公开中继内容 NORMAL_RELAY_SENTINEL_V3'),
      );
      expect(
        await desktopB.vault.layout.fileOf('附件/big.bin').readAsBytes(),
        equals(multiSegBinary),
      );
      expect(desktopB.vault.index.byId(taggedPriv.file.fileId), isNull);
      expect(desktopB.vault.index.byId(folderPriv.file.fileId), isNull);
      expect(desktopB.vault.index.byId(promoted.file.fileId), isNull);

      // 4. Connecting A <-> B via Direct LAN v3 delivers all pending private files!
      final serverB = FileDirectShelfServer(engine: desktopB.engine);
      await serverB.start(host: '127.0.0.1', port: 0);
      addTearDown(serverB.stop);
      final unauth = DirectShelfTransport.forFileSync(
        baseUri: serverB.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
      );
      addTearDown(unauth.close);
      final paired = await unauth.pair(
        pairingCode: serverB.createPairingCode().code,
        deviceId: desktopA.vault.deviceId,
        deviceName: desktopA.vault.deviceName,
      );
      final directA = unauth.withDeviceToken(paired.deviceToken);
      addTearDown(directA.close);

      await desktopA.engine.syncWithTransport(directA);
      expect(
        desktopB.engine.getFilePrivacy(taggedPriv.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        desktopB.engine.getFilePrivacy(folderPriv.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        desktopB.engine.getFilePrivacy(promoted.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        await desktopB.vault.layout.fileOf('机密夹/内文.md').readAsString(),
        equals('私密文件夹内容 PRIVATE_FOLDER_ZERO_EGRESS'),
      );
    });

    test('SPK-FV-05 R3: relay rejects legacy v2 vault.meta.enc, rejects v2 clients on v3 relay, and validates per-batch protocol_version', () async {
      final legacyRelayStore = _InMemoryRelayStore();
      final cryptoEngine = SyncCrypto();
      final masterKey = cryptoEngine.generateMasterKey();
      final vaultId = generateUuidV7();

      // 1. Pre-existing legacy v2 `vault.meta.enc` on relay is cleanly rejected by v3 clients!
      final legacyV2Relay = EncryptedRelayTransport(
        store: legacyRelayStore,
        masterKey: masterKey,
        localVaultId: vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: generateUuidV7(),
        protocolVersion: 2,
      );
      final v2Health = await legacyV2Relay.checkHealth();
      expect(v2Health.protocolVersion, equals(2));

      final strictV3 = EncryptedRelayTransport.forFileSync(
        store: legacyRelayStore,
        masterKey: masterKey,
        localVaultId: vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: generateUuidV7(),
      );
      await expectLater(
        () => strictV3.checkHealth(),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.protocolMismatch)
              .having((e) => e.message, 'message', contains('升级 BLINK')),
        ),
      );

      // 2. Fresh v3 relay initializes `vault.meta.enc` at v3 and rejects legacy v2 clients!
      final relayStore = _InMemoryRelayStore();
      final v3Relay = EncryptedRelayTransport.forFileSync(
        store: relayStore,
        masterKey: masterKey,
        localVaultId: vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: generateUuidV7(),
      );
      final v3Health = await v3Relay.checkHealth();
      expect(v3Health.protocolVersion, equals(3));
      expect(v3Health.vaultId, equals(vaultId));

      final v2ClientOnV3 = EncryptedRelayTransport(
        store: relayStore,
        masterKey: masterKey,
        localVaultId: vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: generateUuidV7(),
        protocolVersion: 2,
      );
      await expectLater(
        () => v2ClientOnV3.checkHealth(),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.protocolMismatch)
              .having((e) => e.message, 'message', contains('升级 BLINK')),
        ),
      );

      // 3. Inject a tampered v2 batch under `v3/oplogs/` -> `pullOps()` MUST catch per-batch protocol mismatch!
      final readerV3 = EncryptedRelayTransport.forFileSync(
        store: relayStore,
        masterKey: masterKey,
        localVaultId: vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: generateUuidV7(),
      );
      final rogueKey = 'v3/oplogs/${generateUuidV7()}/${generateUuidV7()}.enc';
      final oplogKey = await cryptoEngine.deriveOplogKey(
        masterKey: masterKey,
        vaultId: vaultId,
      );
      final rogueBytes = await cryptoEngine.encryptJsonObject(
        payload: <String, Object?>{
          'batch_id': generateUuidV7(),
          'vault_id': vaultId,
          'channel': BlinkChannel.blinkDev.wireValue,
          'protocol_version': 2, // Wrong batch protocol version!
          'device_id': generateUuidV7(),
          'created_at': DateTime.now().toUtc().toIso8601String(),
          'ops': const <Object?>[],
        },
        key: oplogKey,
        aadContext: '$vaultId:$rogueKey',
      );
      await relayStore.putBytes(rogueKey, rogueBytes);

      await expectLater(
        () => readerV3.pullOps(sinceSeq: 0),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.protocolMismatch,
          ),
        ),
      );
    });

    test('mobile mode syncs full text files, keeps large media/ebooks as placeholders, downloads on demand, and evicts local copy without file.delete', () async {
      final desktop = await openNode(
        'mobile-src-desktop',
        deviceName: 'Desktop',
      );
      final mobile = await openNode(
        'mobile-dst',
        deviceName: 'Phone-Mobile',
        config: const FileSyncConfig(
          deviceProfile: FileSyncDeviceProfile.mobile,
          mobileOnDemandThresholdBytes: 4096, // 4 KiB threshold for test
          blobDownloadChunkSize: 2048,
        ),
      );

      final server = FileDirectShelfServer(engine: desktop.engine);
      await server.start(host: '127.0.0.1', port: 0);
      addTearDown(server.stop);

      final unauth = DirectShelfTransport.forFileSync(
        baseUri: server.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
      );
      addTearDown(unauth.close);
      final paired = await unauth.pair(
        pairingCode: server.createPairingCode().code,
        deviceId: mobile.vault.deviceId,
        deviceName: mobile.vault.deviceName,
      );
      final directMobile = unauth.withDeviceToken(paired.deviceToken);
      addTearDown(directMobile.close);

      // Desktop creates:
      // 1. Large text Markdown (> 4 KiB) -> MUST download eagerly on mobile!
      final largeText = '长文本内容行。\n' * 600; // ~12 KiB UTF-8
      final mdRes = await desktop.engine.writeAndRecordString(
        osRelPath: '笔记/长文.md',
        content: largeText,
      );
      // 2. Small image (<= 4 KiB) -> MUST download eagerly on mobile!
      final smallImgBytes = Uint8List.fromList(
        List<int>.generate(1024, (i) => i & 0xFF),
      );
      final imgRes = await desktop.engine.writeAndRecordFile(
        osRelPath: '附件/thumb.png',
        bytes: smallImgBytes,
      );
      // 3. Large video (> 4 KiB) & large ebook PDF (> 4 KiB) -> MUST stay placeholder!
      final videoBytes = Uint8List.fromList(
        List<int>.generate(12 * 1024, (i) => (i * 29 + 3) & 0xFF),
      );
      final videoRes = await desktop.engine.writeAndRecordFile(
        osRelPath: '媒体/clip.mp4',
        bytes: videoBytes,
      );
      final pdfBytes = Uint8List.fromList(
        List<int>.generate(9 * 1024, (i) => (i * 17 + 11) & 0xFF),
      );
      final pdfRes = await desktop.engine.writeAndRecordFile(
        osRelPath: '书库/book.pdf',
        bytes: pdfBytes,
      );

      final syncRes = await mobile.engine.syncWithTransport(directMobile);
      expect(syncRes.appliedOps, equals(4));
      expect(syncRes.blobsDownloaded, equals(2)); // Only md + small png!
      expect(syncRes.placeholdersCreated, equals(2)); // mp4 + pdf!

      // Text & small image materialized on disk.
      expect(
        mobile.engine.getFileDownloadState(mdRes.file.fileId),
        equals(FileDownloadState.downloaded),
      );
      expect(
        await mobile.vault.layout.fileOf('笔记/长文.md').readAsString(),
        equals(largeText),
      );
      expect(
        mobile.engine.getFileDownloadState(imgRes.file.fileId),
        equals(FileDownloadState.downloaded),
      );
      expect(
        await mobile.vault.layout.fileOf('附件/thumb.png').readAsBytes(),
        equals(smallImgBytes),
      );

      // Large video & ebook are placeholders (metadata indexed, zero disk file).
      expect(
        mobile.engine.getFileDownloadState(videoRes.file.fileId),
        equals(FileDownloadState.placeholder),
      );
      expect(
        mobile.engine.getFileDownloadState(pdfRes.file.fileId),
        equals(FileDownloadState.placeholder),
      );
      expect(mobile.vault.layout.fileOf('媒体/clip.mp4').existsSync(), isFalse);
      expect(mobile.vault.layout.fileOf('书库/book.pdf').existsSync(), isFalse);
      expect(
        mobile.engine.listPlaceholderFiles().map((f) => f.fileId).toSet(),
        equals(<String>{videoRes.file.fileId, pdfRes.file.fileId}),
      );

      // On-demand download via `downloadFileContent(fileId)` (uses attached transport!).
      await mobile.engine.downloadFileContent(videoRes.file.fileId);
      expect(
        mobile.engine.getFileDownloadState(videoRes.file.fileId),
        equals(FileDownloadState.downloaded),
      );
      expect(
        await mobile.vault.layout.fileOf('媒体/clip.mp4').readAsBytes(),
        equals(videoBytes),
      );

      // Evict local copy via `evictLocalCopy(fileId)`:
      // deletes local disk file ONLY, NEVER trashes, NEVER sets deleted_at,
      // and NEVER emits `file.delete`!
      final evicted = await mobile.engine.evictLocalCopy(videoRes.file.fileId);
      expect(evicted, isTrue);
      expect(mobile.vault.layout.fileOf('媒体/clip.mp4').existsSync(), isFalse);
      expect(
        mobile.engine.getFileDownloadState(videoRes.file.fileId),
        equals(FileDownloadState.placeholder),
      );
      expect(mobile.vault.index.byId(videoRes.file.fileId)!.isDeleted, isFalse);
      expect(mobile.vault.trash.listItems(), isEmpty);
      expect(mobile.engine.getPendingOutboxCount(), equals(0));

      // Re-syncing MUST emit 0 delete ops and leave Desktop copy completely intact!
      final postEvictSync = await mobile.engine.syncWithTransport(directMobile);
      expect(postEvictSync.pushedOps, equals(0));
      expect(
        desktop.vault.index.byId(videoRes.file.fileId)!.isDeleted,
        isFalse,
      );
      expect(
        await desktop.vault.layout.fileOf('媒体/clip.mp4').readAsBytes(),
        equals(videoBytes),
      );

      // Can re-download again on demand cleanly!
      await mobile.engine.downloadFileContent(videoRes.file.fileId);
      expect(
        await mobile.vault.layout.fileOf('媒体/clip.mp4').readAsBytes(),
        equals(videoBytes),
      );

      // Refuses evicting text files and unsynced local binaries.
      await expectLater(
        () => mobile.engine.evictLocalCopy(mdRes.file.fileId),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.invalidArgument,
          ),
        ),
      );
      final unsyncedBin = await mobile.engine.writeAndRecordFile(
        osRelPath: '媒体/local_unsynced.mp4',
        bytes: videoBytes,
      );
      await expectLater(
        () => mobile.engine.evictLocalCopy(unsyncedBin.file.fileId),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.conflictPreserved,
          ),
        ),
      );
    });

    test('real 127.0.0.1 WebDAV v3 relay supports nested v3/oplogs & segmented v3/blobs with mobile on-demand download', () async {
      final davServer = _LoopbackWebDavV3Server();
      await davServer.start();
      addTearDown(davServer.stop);

      final masterKey = SyncCrypto().generateMasterKey();
      final desktop = await openNode(
        'dav-v3-desktop',
        deviceName: 'Desktop-DAV',
      );
      final mobile = await openNode(
        'dav-v3-mobile',
        deviceName: 'Mobile-DAV',
        config: const FileSyncConfig(
          deviceProfile: FileSyncDeviceProfile.mobile,
          mobileOnDemandThresholdBytes: 4096,
          blobDownloadChunkSize: 3000,
        ),
      );

      final relayDesktop = EncryptedRelayTransport.forFileSync(
        store: WebDavClient(
          baseUri: davServer.baseUri,
          username: 'u',
          password: 'p',
        ),
        masterKey: masterKey,
        localVaultId: desktop.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: desktop.vault.deviceId,
        maxSegmentBytes: 4096,
        stateStore: desktop.engine,
      );
      addTearDown(relayDesktop.close);

      final relayMobile = EncryptedRelayTransport.forFileSync(
        store: WebDavClient(
          baseUri: davServer.baseUri,
          username: 'u',
          password: 'p',
        ),
        masterKey: masterKey,
        localVaultId: mobile.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: mobile.vault.deviceId,
        maxSegmentBytes: 4096,
        stateStore: mobile.engine,
      );
      addTearDown(relayMobile.close);

      final ebookBytes = Uint8List.fromList(
        List<int>.generate(11 * 1024, (i) => (i * 23 + 9) & 0xFF),
      );
      final epubRes = await desktop.engine.writeAndRecordFile(
        osRelPath: '书库/guide.epub',
        bytes: ebookBytes,
      );
      await desktop.engine.syncWithTransport(relayDesktop);

      // Mobile syncs metadata placeholder only over real WebDAV v3!
      final mSync = await mobile.engine.syncWithTransport(relayMobile);
      expect(mSync.placeholdersCreated, equals(1));
      expect(mSync.blobsDownloaded, equals(0));
      expect(
        mobile.engine.getFileDownloadState(epubRes.file.fileId),
        equals(FileDownloadState.placeholder),
      );

      // On-demand download pulls segmented E2EE chunks from WebDAV v3 and verifies SHA-256!
      await mobile.engine.downloadFileContent(epubRes.file.fileId);
      expect(
        mobile.engine.getFileDownloadState(epubRes.file.fileId),
        equals(FileDownloadState.downloaded),
      );
      expect(
        await mobile.vault.layout.fileOf('书库/guide.epub').readAsBytes(),
        equals(ebookBytes),
      );
    });

    test('regression #4a: updating a downloaded large mobile binary to a new large version removes stale local copy before marking placeholder', () async {
      final desktop = await openNode('mob-upd-desktop', deviceName: 'Desk');
      final mobile = await openNode(
        'mob-upd-phone',
        deviceName: 'Phone',
        config: const FileSyncConfig(
          deviceProfile: FileSyncDeviceProfile.mobile,
          mobileOnDemandThresholdBytes: 4096,
          blobDownloadChunkSize: 2048,
        ),
      );

      final server = FileDirectShelfServer(engine: desktop.engine);
      await server.start(host: '127.0.0.1', port: 0);
      addTearDown(server.stop);
      final unauth = DirectShelfTransport.forFileSync(
        baseUri: server.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
      );
      addTearDown(unauth.close);
      final paired = await unauth.pair(
        pairingCode: server.createPairingCode().code,
        deviceId: mobile.vault.deviceId,
        deviceName: mobile.vault.deviceName,
      );
      final direct = unauth.withDeviceToken(paired.deviceToken);
      addTearDown(direct.close);

      final v1Bytes = Uint8List.fromList(
        List<int>.generate(9 * 1024, (i) => (i + 1) & 0xFF),
      );
      final v2Bytes = Uint8List.fromList(
        List<int>.generate(10 * 1024, (i) => (i * 7 + 3) & 0xFF),
      );
      final clip = await desktop.engine.writeAndRecordFile(
        osRelPath: '媒体/movie.mp4',
        bytes: v1Bytes,
      );
      await mobile.engine.syncWithTransport(direct);
      await mobile.engine.downloadFileContent(clip.file.fileId);
      expect(
        await mobile.vault.layout.fileOf('媒体/movie.mp4').readAsBytes(),
        equals(v1Bytes),
      );

      // Desktop updates `movie.mp4` to a new >4 KiB v2 -> mobile MUST remove stale v1!
      await desktop.engine.writeAndRecordFile(
        osRelPath: '媒体/movie.mp4',
        bytes: v2Bytes,
      );
      final res = await mobile.engine.syncWithTransport(direct);
      expect(res.placeholdersCreated, equals(1));
      expect(
        mobile.engine.getFileDownloadState(clip.file.fileId),
        equals(FileDownloadState.placeholder),
      );
      expect(mobile.vault.layout.fileOf('媒体/movie.mp4').existsSync(), isFalse);
      expect(
        mobile.vault.index.byId(clip.file.fileId)!.contentSha256,
        equals(sha256OfBytes(v2Bytes)),
      );

      // On-demand download now materializes v2!
      await mobile.engine.downloadFileContent(clip.file.fileId);
      expect(
        await mobile.vault.layout.fileOf('媒体/movie.mp4').readAsBytes(),
        equals(v2Bytes),
      );
    });

    test('regression #4b: desktop missing content blob throws retryable ioError without advancing pullCursor or creating fake placeholder', () async {
      final relayStore = _InMemoryRelayStore();
      final masterKey = SyncCrypto().generateMasterKey();
      final deskA = await openNode('miss-blob-a', deviceName: 'Desktop-A');
      final deskB = await openNode('miss-blob-b', deviceName: 'Desktop-B');

      final relayA = EncryptedRelayTransport.forFileSync(
        store: relayStore,
        masterKey: masterKey,
        localVaultId: deskA.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: deskA.vault.deviceId,
        stateStore: deskA.engine,
      );
      final relayB = EncryptedRelayTransport.forFileSync(
        store: relayStore,
        masterKey: masterKey,
        localVaultId: deskB.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: deskB.vault.deviceId,
        stateStore: deskB.engine,
      );

      final created = await deskA.engine.writeAndRecordString(
        osRelPath: '笔记/必须有正文.md',
        content: '完整内容不可丢失',
      );
      await deskA.engine.syncWithTransport(relayA);

      // Remove the blob object from the relay while leaving the oplog intact.
      final blobKeys = relayStore.objects.keys
          .where((k) => k.startsWith('v3/blobs/'))
          .toList(growable: false);
      expect(blobKeys, isNotEmpty);
      final savedBlobs = <String, Uint8List>{
        for (final k in blobKeys) k: relayStore.objects.remove(k)!,
      };

      // Desktop B MUST fail with retryable ioError and leave pullCursor at 0!
      await expectLater(
        () => deskB.engine.syncWithTransport(relayB),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.ioError)
              .having((e) => e.retryable, 'retryable', isTrue),
        ),
      );
      expect(deskB.vault.index.byId(created.file.fileId), isNull);
      expect(deskB.engine.read('pull_seq:${relayB.transportId}'), isNull);

      // Restore blob on relay -> retry succeeds and materializes full content!
      relayStore.objects.addAll(savedBlobs);
      final recovered = await deskB.engine.syncWithTransport(relayB);
      expect(recovered.appliedOps, equals(1));
      expect(
        await deskB.vault.layout.fileOf('笔记/必须有正文.md').readAsString(),
        equals('完整内容不可丢失'),
      );
    });

    test('regression #1+#2 relay sentinel: moved nested private subfolder & concurrent sticky-private race emit 0 bytes to cloud relay', () async {
      final relayStore = _InMemoryRelayStore();
      final masterKey = SyncCrypto().generateMasterKey();
      final nodeA = await openNode('priv-sent-a', deviceName: 'Desktop-A');
      final nodeB = await openNode('priv-sent-b', deviceName: 'Laptop-B');

      final relayA = EncryptedRelayTransport.forFileSync(
        store: relayStore,
        masterKey: masterKey,
        localVaultId: nodeA.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: nodeA.vault.deviceId,
        excludePrivateFromRelay: true,
        stateStore: nodeA.engine,
      );

      await nodeA.engine.createAndRecordFolder('Parent', isPrivate: false);
      await nodeA.engine.createAndRecordFolder(
        'Parent/SecretSub',
        isPrivate: true,
      );
      await nodeA.engine.moveAndRecordFolder(
        oldLogicalRelPath: 'Parent',
        newLogicalRelPath: 'Archive',
      );
      // Sync the normal `Parent` / `Archive` folder ops first.
      await nodeA.engine.syncWithTransport(relayA);
      relayStore.resetWriteCounters();

      // New file inside moved `Archive/SecretSub/` MUST send 0 bytes to relay!
      await nodeA.engine.writeAndRecordString(
        osRelPath: 'Archive/SecretSub/top_secret.md',
        content: 'MOVED_SUBFOLDER_ZERO_RELAY_SENTINEL',
      );
      final runMoved = await nodeA.engine.syncWithTransport(relayA);
      expect(runMoved.pushedOps, equals(0));
      expect(runMoved.blobsUploaded, equals(0));
      expect(relayStore.putCount, equals(0));
      expect(relayStore.putBytesTotal, equals(0));

      // Direct-LAN concurrent sticky-private race -> neither peer leaks to relay!
      final serverB = FileDirectShelfServer(engine: nodeB.engine);
      await serverB.start(host: '127.0.0.1', port: 0);
      addTearDown(serverB.stop);
      final unauth = DirectShelfTransport.forFileSync(
        baseUri: serverB.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
      );
      addTearDown(unauth.close);
      final paired = await unauth.pair(
        pairingCode: serverB.createPairingCode().code,
        deviceId: nodeA.vault.deviceId,
        deviceName: nodeA.vault.deviceName,
      );
      final direct = unauth.withDeviceToken(paired.deviceToken);
      addTearDown(direct.close);

      final sticky = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/竞态粘性.md',
        content: '初始 #private',
      );
      await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/竞态粘性.md',
        content: '去掉标签',
      );
      await nodeA.engine.syncWithTransport(direct);

      await nodeA.engine.downgradeFilePrivacy(
        sticky.file.fileId,
        allowPrivacyDowngrade: true,
      );
      await nodeB.engine.writeAndRecordString(
        osRelPath: '笔记/竞态粘性.md',
        content: 'CONCURRENT_PRIVATE_ZERO_RELAY_SENTINEL',
      );
      await nodeA.engine.syncWithTransport(direct);

      // Both peers converged to `private` -> syncing A to relay writes 0 bytes!
      expect(
        nodeA.engine.getFilePrivacy(sticky.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        nodeB.engine.getFilePrivacy(sticky.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      relayStore.resetWriteCounters();
      final runRace = await nodeA.engine.syncWithTransport(relayA);
      expect(runRace.pushedOps, equals(0));
      expect(runRace.blobsUploaded, equals(0));
      expect(relayStore.putCount, equals(0));
      expect(relayStore.putBytesTotal, equals(0));
    });
  });
}

final class _LoopbackWebDavV3Server {
  final Map<String, Uint8List> _objects = <String, Uint8List>{};
  final Set<String> _collections = <String>{''};
  HttpServer? _server;

  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server!.port}/dav/');

  Future<void> start() async {
    _server = await HttpServer.bind('127.0.0.1', 0);
    _server!.listen(_handle);
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final path = req.uri.path;
      final rel = path.startsWith('/dav/')
          ? path.substring('/dav/'.length)
          : path.replaceFirst(RegExp(r'^/+'), '');
      final clean = rel.endsWith('/') ? rel.substring(0, rel.length - 1) : rel;

      switch (req.method) {
        case 'MKCOL':
          _collections.add(clean);
          req.response.statusCode = 201;
        case 'PUT':
          final builder = BytesBuilder(copy: false);
          await for (final chunk in req) {
            builder.add(chunk);
          }
          _objects[clean] = builder.takeBytes();
          final parts = clean.split('/');
          var acc = '';
          for (var i = 0; i < parts.length - 1; i++) {
            acc = acc.isEmpty ? parts[i] : '$acc/${parts[i]}';
            _collections.add(acc);
          }
          req.response.statusCode = 201;
        case 'HEAD':
          req.response.statusCode = _objects.containsKey(clean) ? 200 : 404;
        case 'GET':
          final data = _objects[clean];
          if (data == null) {
            req.response.statusCode = 404;
          } else {
            req.response.statusCode = 200;
            req.response.add(data);
          }
        case 'DELETE':
          _objects.remove(clean);
          req.response.statusCode = 204;
        case 'PROPFIND':
          if (clean.isNotEmpty &&
              !_collections.contains(clean) &&
              !_objects.containsKey(clean)) {
            req.response.statusCode = 404;
            break;
          }
          final depth = req.headers.value('depth') ?? '0';
          final entries = <String>[];
          void addResp(String key, bool isCol) {
            final href = key.isEmpty
                ? '/dav/'
                : (isCol ? '/dav/$key/' : '/dav/$key');
            final resType = isCol ? '<d:collection/>' : '';
            entries.add(
              '<d:response><d:href>$href</d:href><d:propstat><d:prop>'
              '<d:resourcetype>$resType</d:resourcetype></d:prop>'
              '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
            );
          }
          addResp(clean, true);
          if (depth == '1') {
            final prefix = clean.isEmpty ? '' : '$clean/';
            final childDirs = <String>{};
            for (final col in _collections) {
              if (col.isEmpty || !col.startsWith(prefix) || col == clean) {
                continue;
              }
              final rest = col.substring(prefix.length);
              if (!rest.contains('/')) {
                childDirs.add(col);
              }
            }
            for (final dir in childDirs) {
              addResp(dir, true);
            }
            for (final key in _objects.keys) {
              if (!key.startsWith(prefix)) continue;
              final rest = key.substring(prefix.length);
              if (!rest.contains('/')) {
                addResp(key, false);
              }
            }
          }
          final xml =
              '<?xml version="1.0" encoding="utf-8"?>'
              '<d:multistatus xmlns:d="DAV:">${entries.join()}</d:multistatus>';
          req.response.statusCode = 207;
          req.response.headers.set(
            'content-type',
            'application/xml; charset=utf-8',
          );
          req.response.write(xml);
        default:
          req.response.statusCode = 405;
      }
    } finally {
      await req.response.close();
    }
  }
}

final class _InMemoryRelayStore implements RelayObjectStore {
  final Map<String, Uint8List> objects = <String, Uint8List>{};
  int putCount = 0;
  int putBytesTotal = 0;

  void resetWriteCounters() {
    putCount = 0;
    putBytesTotal = 0;
  }

  @override
  String get storeId => 'mem:test-relay';

  @override
  Future<void> checkConnection() async {}

  @override
  Future<void> ensurePrefix(String prefix) async {}

  @override
  Future<List<String>> listKeys(String prefix) async {
    final norm = prefix.endsWith('/')
        ? prefix.substring(0, prefix.length - 1)
        : prefix;
    final keys =
        objects.keys
            .where((k) => norm.isEmpty || k == norm || k.startsWith('$norm/'))
            .toList()
          ..sort();
    return keys;
  }

  @override
  Future<bool> exists(String key) async => objects.containsKey(key);

  @override
  Future<void> putBytes(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) async {
    putCount += 1;
    putBytesTotal += bytes.length;
    objects[key] = Uint8List.fromList(bytes);
  }

  @override
  Future<Uint8List?> getBytes(String key) async {
    final value = objects[key];
    return value == null ? null : Uint8List.fromList(value);
  }

  @override
  Future<void> deleteKey(String key) async {
    objects.remove(key);
  }

  @override
  void close() {}
}
