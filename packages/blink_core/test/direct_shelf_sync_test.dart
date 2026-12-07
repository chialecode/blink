@Tags(<String>['sync_loopback'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sq;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_direct_sync_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  group('AC-04: Direct LAN/Tailscale shelf Sync, Pairing, Revocation, SSE & Range Blobs', () {
    test('pairs with single-use code, hashes token in DB (INV-08), syncs ops/blobs with Range & SSE, and revokes cleanly', () async {
      final serverVaultDir = Directory(p.join(tempRoot.path, 'server-vault'));
      final clientVaultDir = Directory(p.join(tempRoot.path, 'client-vault'));

      final serverVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: serverVaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'Desktop-Host',
        ),
      );
      final clientVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: clientVaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'Mobile-Peer',
        ),
      );
      final serverEngine = FileSyncEngine(vault: serverVault);
      final clientEngine = FileSyncEngine(vault: clientVault);
      final server = FileDirectShelfServer(engine: serverEngine);
      await server.start(host: '127.0.0.1', port: 0);

      addTearDown(() async {
        await server.stop();
        await clientEngine.dispose();
        await serverEngine.dispose();
        await clientVault.checkpointAndClose();
        await serverVault.checkpointAndClose();
      });

      final unauthTransport = DirectShelfTransport(
        baseUri: server.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
      );
      addTearDown(unauthTransport.close);

      // 1. Health check works without authentication and reports protocol v3.
      final health = await unauthTransport.checkHealth();
      expect(health.channel, equals(BlinkChannel.blinkDev));
      expect(health.protocolVersion, equals(currentFileSyncProtocolVersion));
      expect(health.vaultId, equals(serverVault.meta.vaultId));

      // 2. Unauthenticated pull is rejected with authRequired.
      await expectLater(
        () => unauthTransport.pullOps(sinceSeq: 0),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.authRequired,
          ),
        ),
      );

      // 3. Channel mismatch & protocol mismatch guards (`INV-06`).
      final wrongChannelTransport = DirectShelfTransport(
        baseUri: server.baseUri,
        expectedChannel: BlinkChannel.blink,
      );
      addTearDown(wrongChannelTransport.close);
      await expectLater(
        () => wrongChannelTransport.checkHealth(),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.channelMismatch,
          ),
        ),
      );

      final wrongProtoTransport = DirectShelfTransport(
        baseUri: server.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
        protocolVersion: 2,
      );
      addTearDown(wrongProtoTransport.close);
      await expectLater(
        () => wrongProtoTransport.pair(
          pairingCode: '0000-0000',
          deviceId: clientVault.deviceId,
          deviceName: 'Mobile-Peer',
        ),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.protocolMismatch,
          ),
        ),
      );

      // 4. Single-use pairing code exchange (and expired code rejection).
      final expiredCode = server.createPairingCode(ttl: Duration.zero);
      await expectLater(
        () => unauthTransport.pair(
          pairingCode: expiredCode.code,
          deviceId: clientVault.deviceId,
          deviceName: clientVault.deviceName,
        ),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.authRequired,
          ),
        ),
      );

      final pairCode = server.createPairingCode();
      final paired = await unauthTransport.pair(
        pairingCode: pairCode.code,
        deviceId: clientVault.deviceId,
        deviceName: clientVault.deviceName,
      );
      expect(paired.deviceToken, isNotEmpty);
      expect(paired.vaultId, equals(serverVault.meta.vaultId));

      // Reusing the same pairing code MUST fail (single-use!).
      await expectLater(
        () => unauthTransport.pair(
          pairingCode: pairCode.code,
          deviceId: generateUuidV7(),
          deviceName: 'Replay-Attacker',
        ),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.authRequired,
          ),
        ),
      );

      // INV-08: Verify `sync_devices` stores ONLY SHA-256 hash, NEVER raw token!
      final dbProbe = sq.sqlite3.open(
        p.join(serverVaultDir.path, '.blink', 'db', 'blink.db'),
        mode: sq.OpenMode.readOnly,
      );
      try {
        final row = dbProbe.select(
          'SELECT token_sha256 FROM sync_devices WHERE device_id = ?',
          <Object?>[clientVault.deviceId],
        ).single;
        final storedHash = row['token_sha256'] as String;
        expect(storedHash, isNot(equals(paired.deviceToken)));
        expect(isLowerHexSha256(storedHash), isTrue);
      } finally {
        dbProbe.close();
      }

      final authedTransport = unauthTransport.withDeviceToken(
        paired.deviceToken,
        transportId: 'direct:${serverVault.meta.vaultId}',
      );
      addTearDown(authedTransport.close);

      // 5. Capabilities & device listing.
      final caps = await authedTransport.getCapabilities();
      expect(caps.supportsSse, isTrue);
      expect(caps.supportsBlobRange, isTrue);
      final devices = await authedTransport.listDevices();
      expect(devices.map((d) => d.deviceId), contains(clientVault.deviceId));

      // 6. SSE real-time wakeup when server OpLog advances.
      final sseSeqs = <int>[];
      final sseCompleter = Completer<void>();
      final sseSub = authedTransport.watchSeqEvents().listen((seq) {
        sseSeqs.add(seq);
        if (seq > 0 && !sseCompleter.isCompleted) {
          sseCompleter.complete();
        }
      });
      addTearDown(sseSub.cancel);

      // 7. Create 20 KiB binary file + note on server and note on client.
      final blobBytes = Uint8List.fromList(
        List<int>.generate(20 * 1024, (i) => (i * 31 + 7) & 0xFF),
      );
      final serverBlob = await serverEngine.writeAndRecordFile(
        osRelPath: '附件/payload.bin',
        bytes: blobBytes,
      );
      final serverNote = await serverEngine.writeAndRecordString(
        osRelPath: '笔记/服务端笔记.md',
        content: '服务端大附件笔记 #直连同步',
      );
      await clientEngine.writeAndRecordString(
        osRelPath: '笔记/移动端闪念.md',
        content: '移动端离线闪念 #直连同步',
      );

      await sseCompleter.future.timeout(const Duration(seconds: 5));
      expect(sseSeqs, contains(greaterThan(0)));

      // Sync client <-> server using small 4 KiB chunks to exercise HTTP 206 Range resume!
      final run = await clientEngine.syncWithTransport(
        authedTransport,
        blobDownloadChunkSize: 4096,
      );
      expect(run.pushedOps, equals(1));
      expect(run.appliedOps, equals(2));
      expect(run.blobsDownloaded, equals(2));
      expect(clientEngine.getPendingOutboxCount(), equals(0));

      // Verify exact Range slice response directly too.
      final slice = await authedTransport.downloadBlobRange(
        sha256: serverBlob.file.contentSha256!,
        startOffset: 100,
        endOffsetInclusive: 299,
      );
      expect(slice.isPartial, isTrue);
      expect(slice.startOffset, equals(100));
      expect(slice.totalLength, equals(blobBytes.length));
      expect(slice.bytes, equals(blobBytes.sublist(100, 300)));

      // Verify both vaults converged with byte-exact files.
      expect(
        await clientVault.layout.fileOf('笔记/服务端笔记.md').readAsString(),
        equals('服务端大附件笔记 #直连同步'),
      );
      expect(
        await serverVault.layout.fileOf('笔记/移动端闪念.md').readAsString(),
        equals('移动端离线闪念 #直连同步'),
      );
      expect(
        await clientVault.layout.fileOf('附件/payload.bin').readAsBytes(),
        equals(blobBytes),
      );

      // 8. Corrupted blob upload MUST be rejected by server SHA-256 verification (`INV-07`).
      final bogusSha = crypto.sha256.convert(<int>[1, 2, 3, 4]).toString();
      await expectLater(
        () => authedTransport.uploadBlob(
          sha256: bogusSha,
          bytes: Uint8List.fromList(<int>[9, 9, 9, 9]),
          mimeType: 'application/octet-stream',
        ),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.invalidArgument,
          ),
        ),
      );
      expect(await serverEngine.resolveContentFile(bogusSha), isNull);

      // 8b. Re-pushing the exact same client_op_id batch is idempotent (INV-05).
      final replayBatch = (await clientEngine.readOplogSince(sinceSeq: 0)).ops
          .where((op) => op.deviceId == clientVault.deviceId)
          .toList(growable: false);
      final replayPush = await authedTransport.pushOps(replayBatch);
      expect(replayPush.acceptedCount, equals(0));
      expect(replayPush.duplicateCount, equals(replayBatch.length));

      // 8c. End-to-end concurrent edit conflict + #private latch over HTTP (AC-04).
      await serverVault.derivations.deriveFile(serverNote.file.fileId);
      await serverEngine.writeAndRecordString(
        osRelPath: '笔记/服务端笔记.md',
        content: '桌面并发修改 琥珀关键词',
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await clientEngine.writeAndRecordString(
        osRelPath: '笔记/服务端笔记.md',
        content: '手机并发升级私密 琥珀关键词 #private',
      );
      await clientEngine.syncWithTransport(authedTransport);
      await serverVault.derivations.deriveFile(serverNote.file.fileId);

      expect(
        serverEngine.getFilePrivacy(serverNote.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        clientEngine.getFilePrivacy(serverNote.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(serverEngine.getOpenConflictCount(), equals(1));
      expect(
        await serverVault.search.search(
          '琥珀关键词',
          scope: PrivacyScope.normalOnly,
        ),
        isEmpty,
      );

      // 9. Revoking the device immediately rejects subsequent requests with `deviceRevoked`.
      expect(await server.revokeDevice(clientVault.deviceId), isTrue);
      await expectLater(
        () => authedTransport.pullOps(sinceSeq: 0),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.deviceRevoked,
          ),
        ),
      );

      // 9b. Revoked device calling HEAD /media/blobs/{sha} must ALSO surface `deviceRevoked` (`INV-11`).
      await expectLater(
        () => authedTransport.hasBlob(serverBlob.file.contentSha256!),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.deviceRevoked,
          ),
        ),
      );
    });

    test('batches > 500 ops cleanly, syncs 0-byte blobs without HTTP 416, accepts hyphenless pairing codes, and closes SSE on revoke', () async {
      final serverVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory(p.join(tempRoot.path, 'batch-server')),
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'Batch-Server',
        ),
      );
      final clientVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory(p.join(tempRoot.path, 'batch-client')),
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'Batch-Client',
        ),
      );
      final serverEngine = FileSyncEngine(vault: serverVault);
      final clientEngine = FileSyncEngine(vault: clientVault);
      final server = FileDirectShelfServer(
        engine: serverEngine,
        maxBatchSize: 500,
      );
      await server.start(host: '127.0.0.1', port: 0);
      addTearDown(() async {
        await server.stop();
        await clientEngine.dispose();
        await serverEngine.dispose();
        await clientVault.checkpointAndClose();
        await serverVault.checkpointAndClose();
      });

      // Pair using hyphenless lowercase code (normalization polish).
      final code = server.createPairingCode();
      final unauth = DirectShelfTransport(
        baseUri: server.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
      );
      addTearDown(unauth.close);
      final paired = await unauth.pair(
        pairingCode: code.code.replaceAll('-', '').toLowerCase(),
        deviceId: clientVault.deviceId,
        deviceName: clientVault.deviceName,
      );
      final authed = unauth.withDeviceToken(
        paired.deviceToken,
        transportId: 'direct:batch-server',
      );
      addTearDown(authed.close);

      // 1. 0-byte binary file on server synced via Range requests must succeed (no HTTP 416!).
      await serverEngine.writeAndRecordFile(
        osRelPath: '附件/empty.bin',
        bytes: Uint8List(0),
      );

      // 2. Generate 520 local ops on client (> FileDirectShelfServer.maxBatchSize = 500).
      //    Using recordRowEntityChange keeps >500-op HTTP batching fast and deterministic.
      for (var i = 0; i < 520; i++) {
        await clientEngine.recordRowEntityChange(
          entityLayer: SyncEntityLayer.raw,
          entityType: FileSyncEntityTypes.taskPlan,
          entityId: generateUuidV7(),
          payload: <String, Object?>{
            'fingerprint': 'batch-fp-$i',
            'focus_date': '2026-12-07',
          },
        );
      }
      expect(clientEngine.getPendingOutboxCount(), equals(520));

      final run = await clientEngine.syncWithTransport(
        authed,
        pushBatchSize: 200,
      );
      expect(run.pushedOps, equals(520));
      expect(run.blobsDownloaded, equals(1));
      expect(clientEngine.getPendingOutboxCount(), equals(0));
      expect(
        await clientVault.layout.fileOf('附件/empty.bin').readAsBytes(),
        isEmpty,
      );
      expect(
        serverEngine.listRowEntities(entityType: FileSyncEntityTypes.taskPlan),
        hasLength(520),
      );

      // 3. Active SSE stream is terminated immediately when device is revoked.
      final sseReady = Completer<void>();
      final sseClosed = Completer<void>();
      final sub = authed.watchSeqEvents().listen(
        (_) {
          if (!sseReady.isCompleted) {
            sseReady.complete();
          }
        },
        onDone: () {
          if (!sseClosed.isCompleted) {
            sseClosed.complete();
          }
        },
      );
      addTearDown(sub.cancel);
      await sseReady.future.timeout(const Duration(seconds: 5));

      expect(await server.revokeDevice(clientVault.deviceId), isTrue);
      await sseClosed.future.timeout(const Duration(seconds: 5));
    });

    test('maps unreachable peer to honest peerAsleep error (INV-11) and isolates LAN discovery channels', () async {
      // Reserve and immediately close a loopback port to guarantee connection refused.
      final probe = await ServerSocket.bind('127.0.0.1', 0);
      final unusedPort = probe.port;
      await probe.close();

      final asleepTransport = DirectShelfTransport(
        baseUri: Uri.parse('http://127.0.0.1:$unusedPort'),
        expectedChannel: BlinkChannel.blinkDev,
        requestTimeout: const Duration(milliseconds: 300),
      );
      addTearDown(asleepTransport.close);

      await expectLater(
        () => asleepTransport.checkHealth(),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.peerAsleep)
              .having((e) => e.retryable, 'retryable', isTrue),
        ),
      );

      // LAN Discovery channel isolation via deterministic in-memory adapter (zero multicast!).
      final registry = <LanPeerAnnouncement>[];
      final prodDiscovery = LanDiscovery(
        adapter: InMemoryLanDiscoveryAdapter(sharedRegistry: registry),
      );
      final devDiscovery = LanDiscovery(
        adapter: InMemoryLanDiscoveryAdapter(sharedRegistry: registry),
      );
      addTearDown(prodDiscovery.dispose);
      addTearDown(devDiscovery.dispose);

      await prodDiscovery.startAdvertising(
        LanPeerAnnouncement(
          instanceName: 'blink-prod-node',
          channel: BlinkChannel.blink,
          vaultId: generateUuidV7(),
          deviceId: generateUuidV7(),
          deviceName: 'Prod-PC',
          port: 8765,
          hostAddress: '127.0.0.1',
        ),
      );
      await devDiscovery.startAdvertising(
        LanPeerAnnouncement(
          instanceName: 'blink-dev-node',
          channel: BlinkChannel.blinkDev,
          vaultId: generateUuidV7(),
          deviceId: generateUuidV7(),
          deviceName: 'Dev-PC',
          port: 8766,
          hostAddress: '127.0.0.1',
        ),
      );

      final devPeers = await devDiscovery.discover(
        expectedChannel: BlinkChannel.blinkDev,
      );
      expect(devPeers, hasLength(1));
      expect(devPeers.single.deviceName, equals('Dev-PC'));
      expect(devPeers.single.channel, equals(BlinkChannel.blinkDev));
      expect(
        devPeers.single.protocolVersion,
        equals(currentFileSyncProtocolVersion),
      );
      expect(devPeers.single.port, equals(8766));

      // BLINK_QUIET=1 must select NoopLanDiscoveryAdapter without opening sockets.
      final quietDiscovery = LanDiscovery(
        environment: const <String, String>{'BLINK_QUIET': '1'},
      );
      await quietDiscovery.startAdvertising(
        LanPeerAnnouncement(
          instanceName: 'quiet-node',
          channel: BlinkChannel.blinkDev,
          vaultId: generateUuidV7(),
          deviceId: generateUuidV7(),
          deviceName: 'Quiet',
          port: 8767,
        ),
      );
      expect(
        await quietDiscovery.discover(expectedChannel: BlinkChannel.blinkDev),
        isEmpty,
      );
      await quietDiscovery.dispose();
    });
  });
}
