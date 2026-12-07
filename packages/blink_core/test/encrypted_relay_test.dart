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
    tempRoot = await Directory.systemTemp.createTemp('blink_relay_sync_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  Future<({FileVault vault, FileSyncEngine engine})> openTempNode(
    String name,
    String deviceName,
  ) async {
    final vault = await FileVault.create(
      FileVaultConfig(
        vaultDir: Directory(p.join(tempRoot.path, name)),
        expectedChannel: BlinkChannel.blinkDev,
        deviceName: deviceName,
      ),
    );
    final engine = FileSyncEngine(vault: vault);
    addTearDown(() async {
      await engine.dispose();
      await vault.checkpointAndClose();
    });
    return (vault: vault, engine: engine);
  }

  group('AC-05 & INV-03: E2EE WebDAV Async Relay & 0-Byte #private Sentinel', () {
    test('syncs E2EE batches/blobs with zero plaintext, enforces 0-byte #private exclusion, and recovers on new device', () async {
      final fakeDav = _FakeLoopbackWebDavServer(
        username: 'blink-user',
        password: 'synthetic-dav-password',
      );
      await fakeDav.start();
      addTearDown(fakeDav.stop);

      final cryptoEngine = SyncCrypto();
      final masterKey = cryptoEngine.generateMasterKey();
      final recoveryCode = cryptoEngine.encodeRecoveryCode(masterKey);

      final nodeA = await openTempNode('dav-a', 'Phone-A');
      final nodeB = await openTempNode('dav-b', 'New-Laptop-B');

      final relayA = EncryptedRelayTransport.forFileSync(
        store: WebDavClient(
          baseUri: fakeDav.baseUri,
          username: 'blink-user',
          password: 'synthetic-dav-password',
        ),
        masterKey: masterKey,
        localVaultId: nodeA.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: nodeA.vault.deviceId,
        excludePrivateFromRelay: true,
        stateStore: nodeA.engine,
      );
      addTearDown(relayA.close);

      // 1. Create a normal note + binary attachment on Device A and sync to WebDAV relay.
      final normalBlobBytes = Uint8List.fromList(
        utf8.encode('NORMAL_ATTACHMENT_CONTENT_SENTINEL_12345'),
      );
      final normalBin = await nodeA.engine.writeAndRecordFile(
        osRelPath: '附件/normal.bin',
        bytes: normalBlobBytes,
      );
      final normalNote = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/公开中继.md',
        content: '公开中继笔记 PLAINTEXT_SENTINEL_WEBDAV_42 #同步',
      );

      final run1 = await nodeA.engine.syncWithTransport(relayA);
      expect(run1.pushedOps, equals(2));
      expect(run1.blobsUploaded, equals(2));
      expect(run1.skippedPrivateOps, equals(0));
      expect(nodeA.engine.getPendingOutboxCount(), equals(0));

      // 2. Zero-plaintext inspection of EVERY stored WebDAV key and payload (`AC-05`).
      expect(fakeDav.objects.keys, isNotEmpty);
      expect(
        fakeDav.objects.keys.any((k) => k.startsWith('v3/oplogs/')),
        isTrue,
      );
      expect(
        fakeDav.objects.keys.any((k) => k.startsWith('v3/blobs/')),
        isTrue,
      );
      expect(fakeDav.objects.keys.any((k) => k.contains('blink.db')), isFalse);
      expect(
        fakeDav.objects.keys.any(
          (k) => k.contains(normalBin.file.contentSha256!),
        ),
        isFalse,
      );
      for (final entry in fakeDav.objects.entries) {
        final asText = utf8.decode(entry.value, allowMalformed: true);
        expect(asText, isNot(contains('PLAINTEXT_SENTINEL_WEBDAV_42')));
        expect(asText, isNot(contains('公开中继笔记')));
        expect(asText, isNot(contains('NORMAL_ATTACHMENT_CONTENT_SENTINEL')));
        expect(asText, isNot(contains(normalNote.file.fileId)));
      }

      // 3. 0-BYTE #private RELAY EXCLUSION SENTINEL (`INV-03`, `AC-05`)!
      fakeDav.resetWriteCounters();
      final privNote = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/绝密日记.md',
        content: '绝密个人日记 PRIVATE_ZERO_EGRESS_SENTINEL_99 #private',
      );
      await nodeA.engine.createAndRecordFolder('保密夹', isPrivate: true);
      final privBin = await nodeA.engine.writeAndRecordFile(
        osRelPath: '保密夹/secret.bin',
        bytes: Uint8List.fromList(utf8.encode('PRIVATE_BINARY_SECRET_999')),
      );

      // Also create a normal note offline and promote it to `#private` BEFORE syncing!
      final promoted = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/升级私密.md',
        content: '最初公开但随后加密的条目 PROMOTED_PRIVATE_SENTINEL_77',
      );
      await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/升级私密.md',
        content: '升级私密 PROMOTED_PRIVATE_SENTINEL_77 #private',
      );

      final privRun = await nodeA.engine.syncWithTransport(relayA);
      expect(privRun.pushedOps, equals(0));
      expect(privRun.blobsUploaded, equals(0));
      expect(privRun.skippedPrivateOps, equals(5));
      // HARD ASSERTION: 0 PUT requests and 0 bytes uploaded to cloud relay!
      expect(fakeDav.putRequestCount, equals(0));
      expect(fakeDav.putTotalBytes, equals(0));
      // Private ops stay pending in local outbox so Direct LAN sync still delivers them!
      expect(nodeA.engine.getPendingOutboxCount(), equals(5));

      // 4. Brand-new Device B imports ONLY the printable Recovery Code -> full E2EE convergence!
      final recoveredKey = cryptoEngine.decodeRecoveryCode(recoveryCode);
      final relayB = EncryptedRelayTransport.forFileSync(
        store: WebDavClient(
          baseUri: fakeDav.baseUri,
          username: 'blink-user',
          password: 'synthetic-dav-password',
        ),
        masterKey: recoveredKey,
        localVaultId: nodeB.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: nodeB.vault.deviceId,
        excludePrivateFromRelay: true,
        stateStore: nodeB.engine,
      );
      addTearDown(relayB.close);

      final recoverRun = await nodeB.engine.syncWithTransport(relayB);
      expect(recoverRun.appliedOps, equals(2));
      expect(recoverRun.blobsDownloaded, equals(2));
      expect(
        await nodeB.vault.layout.fileOf('笔记/公开中继.md').readAsString(),
        equals('公开中继笔记 PLAINTEXT_SENTINEL_WEBDAV_42 #同步'),
      );
      expect(
        await nodeB.vault.layout.fileOf('附件/normal.bin').readAsBytes(),
        equals(normalBlobBytes),
      );
      // Private files never went to relay -> absent on B until Direct LAN sync!
      expect(nodeB.vault.index.byId(privNote.file.fileId), isNull);
      expect(nodeB.vault.index.byId(privBin.file.fileId), isNull);
      expect(nodeB.vault.index.byId(promoted.file.fileId), isNull);

      // 5. Wrong recovery key & wrong channel are rejected cleanly.
      final wrongKeyRelay = EncryptedRelayTransport.forFileSync(
        store: WebDavClient(
          baseUri: fakeDav.baseUri,
          username: 'blink-user',
          password: 'synthetic-dav-password',
        ),
        masterKey: cryptoEngine.generateMasterKey(),
        localVaultId: nodeB.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: generateUuidV7(),
      );
      addTearDown(wrongKeyRelay.close);
      await expectLater(
        () => wrongKeyRelay.checkHealth(),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.authRequired,
          ),
        ),
      );

      final wrongChannelRelay = EncryptedRelayTransport.forFileSync(
        store: WebDavClient(
          baseUri: fakeDav.baseUri,
          username: 'blink-user',
          password: 'synthetic-dav-password',
        ),
        masterKey: recoveredKey,
        localVaultId: nodeB.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blink,
        localDeviceId: generateUuidV7(),
      );
      addTearDown(wrongChannelRelay.close);
      await expectLater(
        () => wrongChannelRelay.checkHealth(),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.channelMismatch,
          ),
        ),
      );

      // 6. Connect Device A & Device B via Direct LAN -> `#private` files sync cleanly!
      final directServer = FileDirectShelfServer(engine: nodeB.engine);
      await directServer.start(host: '127.0.0.1', port: 0);
      addTearDown(directServer.stop);

      final code = directServer.createPairingCode();
      final unauth = DirectShelfTransport.forFileSync(
        baseUri: directServer.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
      );
      addTearDown(unauth.close);
      final paired = await unauth.pair(
        pairingCode: code.code,
        deviceId: nodeA.vault.deviceId,
        deviceName: nodeA.vault.deviceName,
      );
      final directA = unauth.withDeviceToken(paired.deviceToken);
      addTearDown(directA.close);

      await nodeA.engine.syncWithTransport(directA);
      expect(nodeA.engine.getPendingOutboxCount(), equals(0));
      expect(
        nodeB.engine.getFilePrivacy(privNote.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        nodeB.engine.getFilePrivacy(promoted.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        nodeB.engine.getFilePrivacy(privBin.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        await nodeB.vault.layout.fileOf('保密夹/secret.bin').readAsBytes(),
        equals(utf8.encode('PRIVATE_BINARY_SECRET_999')),
      );
    });

    test('blocks #private leakage across deleted private files, private row entities, and excludePrivate=false override, and backfills when relay switch toggles off (INV-03, INV-05)', () async {
      final fakeDav = _FakeLoopbackWebDavServer(
        username: 'blink-user',
        password: 'synthetic-dav-password',
      );
      await fakeDav.start();
      addTearDown(fakeDav.stop);

      final masterKey = SyncCrypto().generateMasterKey();
      final nodeA = await openTempNode('priv-hard-a', 'Phone-A');
      final nodeB = await openTempNode('priv-hard-b', 'Laptop-B');

      const sharedTransportId = 'relay:dav-toggle-test';
      final strictRelayA = EncryptedRelayTransport.forFileSync(
        store: WebDavClient(
          baseUri: fakeDav.baseUri,
          username: 'blink-user',
          password: 'synthetic-dav-password',
        ),
        masterKey: masterKey,
        localVaultId: nodeA.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: nodeA.vault.deviceId,
        excludePrivateFromRelay: true,
        stateStore: nodeA.engine,
        transportId: sharedTransportId,
      );
      addTearDown(strictRelayA.close);

      // Initialize vault.meta.enc via a baseline normal sync.
      await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/基线.md',
        content: '公开基线笔记 BASELINE_NORMAL',
      );
      await nodeA.engine.syncWithTransport(strictRelayA);
      fakeDav.resetWriteCounters();

      // Path A (P0): normal file promoted to `#private`, then deleted -> neither op leaks!
      final promotedDel = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/待删除私密.md',
        content: '将要删除的普通笔记',
      );
      await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/待删除私密.md',
        content: '升级后删除 PURGED_PRIVATE_BODY_77 #private',
      );
      await nodeA.engine.deleteAndRecordFile(promotedDel.file.fileId);

      // Path B (P0): active `#private` note + binary in private folder.
      final strictPrivNote = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/严格私密.md',
        content: '严格本地私密 STRICT_PRIVATE_BODY_55 #private',
      );
      await nodeA.engine.createAndRecordFolder('严密夹', isPrivate: true);
      final strictPrivBin = await nodeA.engine.writeAndRecordFile(
        osRelPath: '严密夹/strict.bin',
        bytes: Uint8List.fromList(utf8.encode('STRICT_PRIVATE_BLOB_55')),
      );

      // Path C (P0): row entity with `privacy_scope = 'local_with_private'`
      // even when oplog `privacyLevel` defaults to `normal`.
      await nodeA.engine.recordRowEntityChange(
        entityLayer: SyncEntityLayer.ai,
        entityType: 'ai_synthesis',
        entityId: generateUuidV7(),
        privacyLevel: PrivacyLevel.normal,
        payload: <String, Object?>{
          'synth_kind': 'morning_brief',
          'privacy_scope': 'local_with_private',
          'summary_md': 'LOCAL_WITH_PRIVATE_SYNTH_99',
        },
      );

      // Even with explicit `excludePrivate: false`, relay's `excludePrivateFromRelay: true`
      // MUST NOT be bypassed -> 0 PUT requests and 0 bytes uploaded!
      final blockedRun = await nodeA.engine.syncWithTransport(
        strictRelayA,
        excludePrivate: false,
      );
      expect(blockedRun.pushedOps, equals(0));
      expect(blockedRun.blobsUploaded, equals(0));
      expect(blockedRun.skippedPrivateOps, equals(7));
      expect(fakeDav.putRequestCount, equals(0));
      expect(fakeDav.putTotalBytes, equals(0));
      expect(nodeA.engine.getPendingOutboxCount(), equals(7));

      // P1 Toggle Switch: BOTH `FileSyncConfig.blockPrivateRelay` AND
      // `EncryptedRelayTransport.excludePrivateFromRelay` guard private ops.
      // Toggling only transport while `blockPrivateRelay: true` STILL blocks 0 bytes!
      final optInRelayA = EncryptedRelayTransport.forFileSync(
        store: WebDavClient(
          baseUri: fakeDav.baseUri,
          username: 'blink-user',
          password: 'synthetic-dav-password',
        ),
        masterKey: masterKey,
        localVaultId: nodeA.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: nodeA.vault.deviceId,
        excludePrivateFromRelay: false,
        stateStore: nodeA.engine,
        transportId: sharedTransportId,
      );
      addTearDown(optInRelayA.close);

      final stillBlockedByConfig = await nodeA.engine.syncWithTransport(
        optInRelayA,
        excludePrivate: false,
      );
      expect(stillBlockedByConfig.pushedOps, equals(0));
      expect(fakeDav.putRequestCount, equals(0));
      expect(fakeDav.putTotalBytes, equals(0));

      // Once the user explicitly opts in at BOTH engine & transport layers
      // on the SAME transportId -> historical `#private` ops AND blobs backfill!
      final optInEngineA = FileSyncEngine(
        vault: nodeA.vault,
        config: const FileSyncConfig(blockPrivateRelay: false),
      );
      addTearDown(optInEngineA.dispose);
      final backfillRun = await optInEngineA.syncWithTransport(optInRelayA);
      expect(backfillRun.pushedOps, equals(7));
      expect(backfillRun.blobsUploaded, greaterThanOrEqualTo(2));
      expect(optInEngineA.getPendingOutboxCount(), equals(0));

      // Device B pulls from relay and receives baseline + backfilled `#private` note & binary!
      final relayB = EncryptedRelayTransport.forFileSync(
        store: WebDavClient(
          baseUri: fakeDav.baseUri,
          username: 'blink-user',
          password: 'synthetic-dav-password',
        ),
        masterKey: masterKey,
        localVaultId: nodeB.vault.meta.vaultId,
        expectedChannel: BlinkChannel.blinkDev,
        localDeviceId: nodeB.vault.deviceId,
        excludePrivateFromRelay: false,
        stateStore: nodeB.engine,
        transportId: sharedTransportId,
      );
      addTearDown(relayB.close);

      await nodeB.engine.syncWithTransport(relayB);
      expect(
        await nodeB.vault.layout.fileOf('笔记/基线.md').readAsString(),
        equals('公开基线笔记 BASELINE_NORMAL'),
      );
      expect(
        nodeB.engine.getFilePrivacy(strictPrivNote.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        nodeB.engine.getFilePrivacy(strictPrivBin.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        await nodeB.vault.layout.fileOf('严密夹/strict.bin').readAsBytes(),
        equals(utf8.encode('STRICT_PRIVATE_BLOB_55')),
      );
    });
  });

  group(
    'AC-05 & INV-03: E2EE S3 Async Relay (SigV4 + Pagination + Zero Plaintext)',
    () {
      test('converges across two devices via loopback SigV4 S3 relay with zero plaintext and 0-byte #private exclusion', () async {
        final fakeS3 = _FakeLoopbackS3Server(
          bucket: 'blink-relay-test',
          accessKeyId: 'BLINK_SYNTHETIC_ACCESS_KEY',
          maxKeysPerPage: 2,
        );
        await fakeS3.start();
        addTearDown(fakeS3.stop);

        final masterKey = SyncCrypto().generateMasterKey();
        final nodeA = await openTempNode('s3-a', 'Desktop-S3');
        final nodeB = await openTempNode('s3-b', 'Phone-S3');

        final relayA = EncryptedRelayTransport.forFileSync(
          store: S3Client(
            endpoint: fakeS3.baseUri,
            bucket: 'blink-relay-test',
            region: 'us-east-1',
            accessKeyId: 'BLINK_SYNTHETIC_ACCESS_KEY',
            secretAccessKey: 'synthetic-s3-secret-key-for-tests',
            keyPrefix: 'vault-prefix',
          ),
          masterKey: masterKey,
          localVaultId: nodeA.vault.meta.vaultId,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: nodeA.vault.deviceId,
          excludePrivateFromRelay: true,
          stateStore: nodeA.engine,
        );
        final relayB = EncryptedRelayTransport.forFileSync(
          store: S3Client(
            endpoint: fakeS3.baseUri,
            bucket: 'blink-relay-test',
            region: 'us-east-1',
            accessKeyId: 'BLINK_SYNTHETIC_ACCESS_KEY',
            secretAccessKey: 'synthetic-s3-secret-key-for-tests',
            keyPrefix: 'vault-prefix',
          ),
          masterKey: masterKey,
          localVaultId: nodeB.vault.meta.vaultId,
          expectedChannel: BlinkChannel.blinkDev,
          localDeviceId: nodeB.vault.deviceId,
          excludePrivateFromRelay: true,
          stateStore: nodeB.engine,
        );
        addTearDown(relayA.close);
        addTearDown(relayB.close);

        // Create multiple batches on A to exercise S3 ListObjectsV2 pagination!
        await nodeA.engine.writeAndRecordString(
          osRelPath: '笔记/s3-1.md',
          content: 'S3 批次一 S3_SENTINEL_ALPHA',
        );
        await nodeA.engine.syncWithTransport(relayA);
        await nodeA.engine.writeAndRecordString(
          osRelPath: '笔记/s3-2.md',
          content: 'S3 批次二 S3_SENTINEL_BETA',
        );
        await nodeA.engine.syncWithTransport(relayA);
        await nodeA.engine.writeAndRecordString(
          osRelPath: '笔记/s3-3.md',
          content: 'S3 批次三 S3_SENTINEL_GAMMA',
        );
        await nodeA.engine.syncWithTransport(relayA);

        // Verify 0-byte `#private` sentinel on S3 relay.
        fakeS3.resetWriteCounters();
        await nodeA.engine.writeAndRecordString(
          osRelPath: '笔记/s3-private.md',
          content: 'S3 私密条目 S3_PRIVATE_SENTINEL #private',
        );
        final privRes = await nodeA.engine.syncWithTransport(relayA);
        expect(privRes.skippedPrivateOps, equals(1));
        expect(fakeS3.putRequestCount, equals(0));
        expect(fakeS3.putTotalBytes, equals(0));

        // Verify ZERO plaintext across all S3 stored objects.
        for (final bytes in fakeS3.objects.values) {
          final text = utf8.decode(bytes, allowMalformed: true);
          expect(text, isNot(contains('S3_SENTINEL_ALPHA')));
          expect(text, isNot(contains('S3_SENTINEL_BETA')));
          expect(text, isNot(contains('S3_SENTINEL_GAMMA')));
          expect(text, isNot(contains('S3_PRIVATE_SENTINEL')));
        }

        // Device B pulls all 3 paginated batches and converges!
        await nodeB.engine.writeAndRecordString(
          osRelPath: '笔记/b-note.md',
          content: 'B 端并发新笔记',
        );
        final pullRes = await nodeB.engine.syncWithTransport(relayB);
        expect(pullRes.appliedOps, equals(3));
        expect(
          await nodeB.vault.layout.fileOf('笔记/s3-1.md').readAsString(),
          equals('S3 批次一 S3_SENTINEL_ALPHA'),
        );
        expect(
          await nodeB.vault.layout.fileOf('笔记/s3-2.md').readAsString(),
          equals('S3 批次二 S3_SENTINEL_BETA'),
        );
        expect(
          await nodeB.vault.layout.fileOf('笔记/s3-3.md').readAsString(),
          equals('S3 批次三 S3_SENTINEL_GAMMA'),
        );

        // Device A pulls B's new note back.
        final aPull = await nodeA.engine.syncWithTransport(relayA);
        expect(aPull.appliedOps, equals(1));
        expect(
          await nodeA.vault.layout.fileOf('笔记/b-note.md').readAsString(),
          equals('B 端并发新笔记'),
        );
      });
    },
  );
}

/// Minimal quiet loopback-only RFC 4918 WebDAV test server (`127.0.0.1:0`).
final class _FakeLoopbackWebDavServer {
  _FakeLoopbackWebDavServer({required this.username, required this.password});

  final String username;
  final String password;
  final Map<String, Uint8List> objects = <String, Uint8List>{};
  final Set<String> collections = <String>{''};

  HttpServer? _server;
  int putRequestCount = 0;
  int putTotalBytes = 0;

  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server!.port}/dav/');

  void resetWriteCounters() {
    putRequestCount = 0;
    putTotalBytes = 0;
  }

  Future<void> start() async {
    _server = await HttpServer.bind('127.0.0.1', 0);
    _server!.listen(_handle);
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest req) async {
    final expectedAuth =
        'Basic ${base64Encode(utf8.encode('$username:$password'))}';
    if (req.headers.value(HttpHeaders.authorizationHeader) != expectedAuth) {
      req.response.statusCode = 401;
      await req.response.close();
      return;
    }

    var rel = req.uri.path;
    if (rel.startsWith('/dav/')) {
      rel = rel.substring('/dav/'.length);
    } else if (rel == '/dav') {
      rel = '';
    }
    while (rel.startsWith('/')) {
      rel = rel.substring(1);
    }
    final cleanRel = rel.endsWith('/') ? rel.substring(0, rel.length - 1) : rel;

    switch (req.method) {
      case 'MKCOL':
        collections.add(cleanRel);
        req.response.statusCode = 201;
        await req.response.close();
      case 'PUT':
        final builder = BytesBuilder(copy: false);
        await for (final chunk in req) {
          builder.add(chunk);
        }
        final bytes = builder.takeBytes();
        putRequestCount += 1;
        putTotalBytes += bytes.length;
        objects[cleanRel] = bytes;
        // Record ancestor collections automatically.
        final parts = cleanRel.split('/');
        for (var i = 1; i < parts.length; i++) {
          collections.add(parts.sublist(0, i).join('/'));
        }
        req.response.statusCode = 201;
        await req.response.close();
      case 'HEAD':
        req.response.statusCode = objects.containsKey(cleanRel) ? 200 : 404;
        await req.response.close();
      case 'GET':
        final data = objects[cleanRel];
        if (data == null) {
          req.response.statusCode = 404;
        } else {
          req.response.statusCode = 200;
          req.response.add(data);
        }
        await req.response.close();
      case 'DELETE':
        objects.remove(cleanRel);
        req.response.statusCode = 204;
        await req.response.close();
      case 'PROPFIND':
        await req.drain<void>();
        final depth = req.headers.value('depth') ?? '1';
        if (!collections.contains(cleanRel) && !objects.containsKey(cleanRel)) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final xml = StringBuffer(
          '<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:">',
        );
        void addResp(String pathKey, {required bool isDir}) {
          final href = pathKey.isEmpty
              ? '/dav/'
              : (isDir ? '/dav/$pathKey/' : '/dav/$pathKey');
          final typeXml = isDir ? '<d:collection/>' : '';
          xml.write(
            '<d:response><d:href>$href</d:href>'
            '<d:propstat><d:prop><d:resourcetype>$typeXml</d:resourcetype></d:prop>'
            '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
          );
        }

        addResp(cleanRel, isDir: collections.contains(cleanRel));
        if (depth != '0' && collections.contains(cleanRel)) {
          final prefix = cleanRel.isEmpty ? '' : '$cleanRel/';
          for (final dir in collections) {
            if (dir.isEmpty || !dir.startsWith(prefix)) {
              continue;
            }
            final rest = dir.substring(prefix.length);
            if (rest.isNotEmpty && !rest.contains('/')) {
              addResp(dir, isDir: true);
            }
          }
          for (final key in objects.keys) {
            if (!key.startsWith(prefix)) {
              continue;
            }
            final rest = key.substring(prefix.length);
            if (rest.isNotEmpty && !rest.contains('/')) {
              addResp(key, isDir: false);
            }
          }
        }
        xml.write('</d:multistatus>');
        req.response.statusCode = 207;
        req.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/xml; charset=utf-8',
        );
        req.response.write(xml.toString());
        await req.response.close();
      default:
        req.response.statusCode = 405;
        await req.response.close();
    }
  }
}

/// Minimal quiet loopback-only S3-compatible test server (`127.0.0.1:0`) with SigV4 header validation.
final class _FakeLoopbackS3Server {
  _FakeLoopbackS3Server({
    required this.bucket,
    required this.accessKeyId,
    this.maxKeysPerPage = 1000,
  });

  final String bucket;
  final String accessKeyId;
  final int maxKeysPerPage;
  final Map<String, Uint8List> objects = <String, Uint8List>{};

  HttpServer? _server;
  int putRequestCount = 0;
  int putTotalBytes = 0;

  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server!.port}');

  void resetWriteCounters() {
    putRequestCount = 0;
    putTotalBytes = 0;
  }

  Future<void> start() async {
    _server = await HttpServer.bind('127.0.0.1', 0);
    _server!.listen(_handle);
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest req) async {
    final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    final amzDate = req.headers.value('x-amz-date') ?? '';
    final contentSha = req.headers.value('x-amz-content-sha256') ?? '';
    if (!auth.startsWith('AWS4-HMAC-SHA256 Credential=$accessKeyId/') ||
        amzDate.isEmpty ||
        contentSha.isEmpty) {
      req.response.statusCode = 403;
      await req.response.close();
      return;
    }

    final bucketPrefix = '/$bucket';
    if (!req.uri.path.startsWith(bucketPrefix)) {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }

    var key = req.uri.path.substring(bucketPrefix.length);
    if (key.startsWith('/')) {
      key = key.substring(1);
    }

    if (req.method == 'GET' && req.uri.queryParameters['list-type'] == '2') {
      final prefix = req.uri.queryParameters['prefix'] ?? '';
      final token =
          int.tryParse(req.uri.queryParameters['continuation-token'] ?? '') ??
          0;
      final maxKeys =
          int.tryParse(req.uri.queryParameters['max-keys'] ?? '') ??
          maxKeysPerPage;
      final effectivePageSize = maxKeys < maxKeysPerPage
          ? maxKeys
          : maxKeysPerPage;
      final matching = objects.keys.where((k) => k.startsWith(prefix)).toList()
        ..sort();
      final page = matching.skip(token).take(effectivePageSize).toList();
      final nextOffset = token + page.length;
      final isTruncated = nextOffset < matching.length;

      final xml = StringBuffer(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
        '<Name>$bucket</Name>'
        '<IsTruncated>$isTruncated</IsTruncated>',
      );
      if (isTruncated) {
        xml.write('<NextContinuationToken>$nextOffset</NextContinuationToken>');
      }
      for (final k in page) {
        xml.write(
          '<Contents><Key>$k</Key><Size>${objects[k]!.length}</Size></Contents>',
        );
      }
      xml.write('</ListBucketResult>');

      req.response.statusCode = 200;
      req.response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/xml; charset=utf-8',
      );
      req.response.write(xml.toString());
      await req.response.close();
      return;
    }

    switch (req.method) {
      case 'PUT':
        final builder = BytesBuilder(copy: false);
        await for (final chunk in req) {
          builder.add(chunk);
        }
        final bytes = builder.takeBytes();
        putRequestCount += 1;
        putTotalBytes += bytes.length;
        objects[key] = bytes;
        req.response.statusCode = 200;
        await req.response.close();
      case 'HEAD':
        req.response.statusCode = objects.containsKey(key) ? 200 : 404;
        await req.response.close();
      case 'GET':
        final data = objects[key];
        if (data == null) {
          req.response.statusCode = 404;
        } else {
          req.response.statusCode = 200;
          req.response.add(data);
        }
        await req.response.close();
      case 'DELETE':
        objects.remove(key);
        req.response.statusCode = 204;
        await req.response.close();
      default:
        req.response.statusCode = 405;
        await req.response.close();
    }
  }
}
