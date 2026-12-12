import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_cli/blink_cli.dart';
import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_cli_sync_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  List<String> snapshotDir(Directory dir) {
    if (!dir.existsSync()) {
      return const <String>[];
    }
    final entries =
        dir
            .listSync(recursive: true, followLinks: false)
            .map(
              (e) => p.relative(e.path, from: dir.path).replaceAll(r'\', '/'),
            )
            .toList()
          ..sort();
    return entries;
  }

  Future<Map<String, Object?>> waitForBanner(StringBuffer stdoutBuf) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (stdoutBuf.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(stdoutBuf.toString().trim(), isNotEmpty);
    return jsonDecode(stdoutBuf.toString().trim()) as Map<String, Object?>;
  }

  bool bytesContainAscii(Uint8List haystack, String needle) {
    final needleBytes = utf8.encode(needle);
    if (needleBytes.isEmpty || needleBytes.length > haystack.length) {
      return false;
    }
    outer:
    for (var i = 0; i <= haystack.length - needleBytes.length; i++) {
      for (var j = 0; j < needleBytes.length; j++) {
        if (haystack[i + j] != needleBytes[j]) {
          continue outer;
        }
      }
      return true;
    }
    return false;
  }

  group('AC-04: Headless Format 2 `blink sync serve`, pairing/revocation, channel & format guards', () {
    test('serves loopback Format 2 direct sync (v3), pairs, pushes/pulls files, manages devices/revoke, and enforces zero vault secrets (INV-08)', () async {
      final serverVaultDir = Directory(p.join(tempRoot.path, 'headless-vault'));
      final clientAVaultDir = Directory(
        p.join(tempRoot.path, 'client-a-vault'),
      );
      final clientBVaultDir = Directory(
        p.join(tempRoot.path, 'client-b-vault'),
      );

      // 1. Start headless server on a fresh directory (auto-creates Format 2 vault).
      final shutdown1 = Completer<void>();
      final stdout1 = StringBuffer();
      final stderr1 = StringBuffer();
      final cli1 = BlinkCliRunner(
        stdoutSink: stdout1,
        stderrSink: stderr1,
        environment: const <String, String>{'BLINK_QUIET': '1'},
        shutdownSignal: () => shutdown1.future,
      );

      final serveFuture1 = cli1.run(<String>[
        'sync',
        'serve',
        '--vault',
        serverVaultDir.path,
        '--host',
        '127.0.0.1',
        '--port',
        '0',
        '--channel',
        'blink-dev',
        '--device-name',
        'NAS-Headless',
        '--no-mdns',
        '--pair-code',
      ]);

      final banner1 = await waitForBanner(stdout1);
      expect(banner1['status'], equals('listening'));
      expect(banner1['channel'], equals('blink-dev'));
      expect(banner1['format_version'], equals(fileVaultFormatVersion));
      expect(
        banner1['protocol_version'],
        equals(currentFileSyncProtocolVersion),
      );
      expect(banner1['device_name'], equals('NAS-Headless'));
      expect(isValidUuidV7(banner1['vault_id'] as String), isTrue);
      expect(isValidUuidV7(banner1['device_id'] as String), isTrue);
      expect(banner1['mdns_enabled'], isFalse);

      final baseUri1 = Uri.parse(banner1['url'] as String);
      final pairingCode1 = banner1['pairing_code'] as String;
      expect(pairingCode1, isNotEmpty);

      // Verify legacy protocol v2 client is rejected cleanly with protocolMismatch.
      final legacyV2Client = DirectShelfTransport(
        baseUri: baseUri1,
        expectedChannel: BlinkChannel.blinkDev,
        protocolVersion: 2,
      );
      try {
        await expectLater(
          () => legacyV2Client.checkHealth(),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.protocolMismatch,
            ),
          ),
        );
      } finally {
        legacyV2Client.close();
      }

      // 2. Pair Client A (Format 2 FileVault + FileSyncEngine + v3 transport) and push text + binary files.
      final clientAVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: clientAVaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'CLI-Client-A',
        ),
      );
      final clientAEngine = FileSyncEngine(vault: clientAVault);
      final sampleBinary = Uint8List.fromList(
        List<int>.generate(4096, (i) => (i * 13 + 7) & 0xFF),
      );
      late final String clientADeviceId;
      late final String clientADeviceToken;
      try {
        clientADeviceId = clientAVault.deviceId;
        final unauthA = DirectShelfTransport.forFileSync(
          baseUri: baseUri1,
          expectedChannel: BlinkChannel.blinkDev,
        );
        final health = await unauthA.checkHealth();
        expect(health.protocolVersion, equals(currentFileSyncProtocolVersion));
        expect(health.vaultId, equals(banner1['vault_id']));

        final pairedA = await unauthA.pair(
          pairingCode: pairingCode1,
          deviceId: clientAVault.deviceId,
          deviceName: clientAVault.deviceName,
        );
        expect(pairedA.protocolVersion, equals(currentFileSyncProtocolVersion));
        expect(pairedA.channel, equals(BlinkChannel.blinkDev));
        expect(pairedA.vaultId, equals(banner1['vault_id']));
        clientADeviceToken = pairedA.deviceToken;

        final authedA = unauthA.withDeviceToken(pairedA.deviceToken);
        try {
          await clientAEngine.writeAndRecordString(
            osRelPath: 'notes/headless.md',
            content: '# 无头同步\n同步到无头节点的 Format 2 笔记 #headless',
          );
          await clientAEngine.writeAndRecordFile(
            osRelPath: 'attachments/sample.bin',
            bytes: sampleBinary,
          );
          final syncRes = await clientAEngine.syncWithTransport(authedA);
          expect(syncRes.pushedOps, equals(2));
          expect(syncRes.blobsUploaded, equals(2));
          expect(clientAEngine.getPendingOutboxCount(), equals(0));
        } finally {
          authedA.close();
          unauthA.close();
        }
      } finally {
        await clientAEngine.dispose();
        await clientAVault.close();
      }

      // Trigger clean shutdown and verify exit code 0 + clean WAL checkpoint.
      shutdown1.complete();
      expect(await serveFuture1, equals(0));
      expect(stderr1.toString(), isEmpty);

      // Verify pushed files materialized directly on disk in the Format 2 headless vault.
      final serverNoteFile = File(
        p.join(serverVaultDir.path, 'notes', 'headless.md'),
      );
      final serverBinFile = File(
        p.join(serverVaultDir.path, 'attachments', 'sample.bin'),
      );
      expect(await serverNoteFile.exists(), isTrue);
      expect(
        await serverNoteFile.readAsString(),
        equals('# 无头同步\n同步到无头节点的 Format 2 笔记 #headless'),
      );
      expect(await serverBinFile.readAsBytes(), equals(sampleBinary));

      // Verify root vault.json is Format 2 and clean close truncated WAL.
      final vaultJson = jsonDecode(
        await File(p.join(serverVaultDir.path, 'vault.json')).readAsString(),
      ) as Map<String, Object?>;
      expect(vaultJson['format_version'], equals(fileVaultFormatVersion));
      expect(vaultJson['schema_version'], equals(fileVaultSchemaVersion));
      final walFile = File(
        p.join(serverVaultDir.path, '.blink', 'db', 'blink.db-wal'),
      );
      expect(!await walFile.exists() || await walFile.length() == 0, isTrue);

      // INV-08: Verify neither pairing code nor raw device token nor ipc.json exist in vault files.
      for (final file
          in serverVaultDir.listSync(recursive: true).whereType<File>()) {
        final name = p.basename(file.path);
        expect(name, isNot(equals('ipc.json')));
        final rawBytes = await file.readAsBytes();
        expect(
          bytesContainAscii(rawBytes, pairingCode1),
          isFalse,
          reason: 'pairing code leaked in ${file.path}',
        );
        expect(
          bytesContainAscii(rawBytes, clientADeviceToken),
          isFalse,
          reason: 'raw device token leaked in ${file.path}',
        );
      }

      // 3. Drop an external file onto the headless Format 2 vault, restart `blink sync serve`,
      //    and verify Client B pulls BOTH Client A's pushed files AND the server's local file.
      final serverLocalFile = File(
        p.join(serverVaultDir.path, 'notes', 'from-server.md'),
      );
      await serverLocalFile.writeAsString('# 服务端本地笔记\n来自无头节点');

      final shutdown2 = Completer<void>();
      final stdout2 = StringBuffer();
      final stderr2 = StringBuffer();
      final cli2 = BlinkCliRunner(
        stdoutSink: stdout2,
        stderrSink: stderr2,
        environment: const <String, String>{'BLINK_QUIET': '1'},
        shutdownSignal: () => shutdown2.future,
      );
      final serveFuture2 = cli2.run(<String>[
        'sync',
        'serve',
        '--vault',
        serverVaultDir.path,
        '--host',
        '127.0.0.1',
        '--port',
        '0',
        '--channel',
        'blink-dev',
        '--device-name',
        'NAS-Headless',
        '--no-mdns',
        '--pair-code',
      ]);

      final banner2 = await waitForBanner(stdout2);
      expect(banner2['vault_id'], equals(banner1['vault_id']));
      expect(banner2['device_id'], equals(banner1['device_id']));
      final baseUri2 = Uri.parse(banner2['url'] as String);
      final pairingCode2 = banner2['pairing_code'] as String;

      final clientBVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: clientBVaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'CLI-Client-B',
        ),
      );
      final clientBEngine = FileSyncEngine(vault: clientBVault);
      try {
        final unauthB = DirectShelfTransport.forFileSync(
          baseUri: baseUri2,
          expectedChannel: BlinkChannel.blinkDev,
        );
        final pairedB = await unauthB.pair(
          pairingCode: pairingCode2,
          deviceId: clientBVault.deviceId,
          deviceName: clientBVault.deviceName,
        );
        final authedB = unauthB.withDeviceToken(pairedB.deviceToken);
        try {
          final pullRes = await clientBEngine.syncWithTransport(authedB);
          expect(pullRes.pulledOps, equals(3));
          expect(pullRes.appliedOps, equals(3));
          expect(pullRes.blobsDownloaded, equals(3));
        } finally {
          authedB.close();
          unauthB.close();
        }

        expect(
          await clientBVault.layout.fileOf('notes/headless.md').readAsString(),
          equals('# 无头同步\n同步到无头节点的 Format 2 笔记 #headless'),
        );
        expect(
          await clientBVault.layout
              .fileOf('attachments/sample.bin')
              .readAsBytes(),
          equals(sampleBinary),
        );
        expect(
          await clientBVault.layout
              .fileOf('notes/from-server.md')
              .readAsString(),
          equals('# 服务端本地笔记\n来自无头节点'),
        );
      } finally {
        await clientBEngine.dispose();
        await clientBVault.close();
      }

      shutdown2.complete();
      expect(await serveFuture2, equals(0));
      expect(stderr2.toString(), isEmpty);

      // 4. Verify `blink sync devices` and `blink sync revoke` on the Format 2 vault.
      final listOut = StringBuffer();
      final listErr = StringBuffer();
      final listCli = BlinkCliRunner(stdoutSink: listOut, stderrSink: listErr);
      expect(
        await listCli.run(<String>[
          'sync',
          'devices',
          '--vault',
          serverVaultDir.path,
          '--channel',
          'blink-dev',
        ]),
        equals(0),
      );
      expect(listErr.toString(), isEmpty);
      final listJson =
          jsonDecode(listOut.toString().trim()) as Map<String, Object?>;
      final devices = (listJson['devices'] as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(devices, hasLength(2));
      for (final dev in devices) {
        expect(dev.containsKey('token_sha256'), isFalse);
        expect(dev['revoked_at'], isNull);
      }
      expect(devices.map((d) => d['device_id']), contains(clientADeviceId));

      // Revoke Client A and verify persisted revocation.
      final revokeOut = StringBuffer();
      final revokeCli = BlinkCliRunner(
        stdoutSink: revokeOut,
        stderrSink: StringBuffer(),
      );
      expect(
        await revokeCli.run(<String>[
          'sync',
          'revoke',
          '--vault',
          serverVaultDir.path,
          '--channel',
          'blink-dev',
          '--device-id',
          clientADeviceId,
        ]),
        equals(0),
      );
      final revokeJson =
          jsonDecode(revokeOut.toString().trim()) as Map<String, Object?>;
      expect(revokeJson['revoked'], isTrue);
      expect(revokeJson['device_id'], equals(clientADeviceId));

      // Revoking an unknown device returns exit code 3 (`not_found`).
      final missingErr = StringBuffer();
      final missingRevokeCli = BlinkCliRunner(
        stdoutSink: StringBuffer(),
        stderrSink: missingErr,
      );
      expect(
        await missingRevokeCli.run(<String>[
          'sync',
          'revoke',
          '--vault',
          serverVaultDir.path,
          '--channel',
          'blink-dev',
          '--device-id',
          'non-existent-device-id',
        ]),
        equals(3),
      );
      expect(missingErr.toString(), contains('not_found'));

      // Verify Client A's token is immediately rejected after revocation when server restarts.
      final handle3 = await BlinkSyncServeRunner.start(
        BlinkSyncServeConfig(
          vaultDir: serverVaultDir,
          channel: BlinkChannel.blinkDev,
          host: '127.0.0.1',
          port: 0,
          enableMdns: false,
        ),
        environment: const <String, String>{'BLINK_QUIET': '1'},
      );
      final revokedTransport = DirectShelfTransport.forFileSync(
        baseUri: handle3.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
        deviceToken: clientADeviceToken,
      );
      try {
        await expectLater(
          () => revokedTransport.getCapabilities(),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.deviceRevoked,
            ),
          ),
        );
      } finally {
        revokedTransport.close();
        await handle3.stop();
      }
    });

    test('rejects opening a Format 2 blink-dev vault with --channel blink across serve/devices/revoke with zero disk mutation (INV-06)', () async {
      final devVaultDir = Directory(p.join(tempRoot.path, 'dev-only-vault'));
      final v = await FileVault.create(
        FileVaultConfig(
          vaultDir: devVaultDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      await v.close();

      final beforeSnapshot = snapshotDir(devVaultDir);
      final beforeVaultJson = await File(p.join(devVaultDir.path, 'vault.json'))
          .readAsString();

      for (final args in <List<String>>[
        <String>[
          'sync',
          'serve',
          '--vault',
          devVaultDir.path,
          '--host',
          '127.0.0.1',
          '--port',
          '0',
          '--channel',
          'blink',
          '--no-mdns',
        ],
        <String>[
          'sync',
          'devices',
          '--vault',
          devVaultDir.path,
          '--channel',
          'blink',
        ],
        <String>[
          'sync',
          'revoke',
          '--vault',
          devVaultDir.path,
          '--channel',
          'blink',
          '--device-id',
          'any-device',
        ],
      ]) {
        final errBuf = StringBuffer();
        final cli = BlinkCliRunner(
          stdoutSink: StringBuffer(),
          stderrSink: errBuf,
          environment: const <String, String>{'BLINK_QUIET': '1'},
        );
        final code = await cli.run(args);
        expect(code, equals(2), reason: 'args=$args');
        expect(errBuf.toString(), contains('channel_mismatch'));
      }

      expect(snapshotDir(devVaultDir), equals(beforeSnapshot));
      expect(
        await File(p.join(devVaultDir.path, 'vault.json')).readAsString(),
        equals(beforeVaultJson),
      );
    });

    test('rejects legacy format_version == 1 vault.json honestly across serve/devices/revoke with zero disk mutation', () async {
      final legacyDir = Directory(p.join(tempRoot.path, 'legacy-f1-vault'));
      await Directory(p.join(legacyDir.path, 'db')).create(recursive: true);
      final legacyVaultJsonFile = File(p.join(legacyDir.path, 'vault.json'));
      final legacyPayload =
          '${const JsonEncoder.withIndent('  ').convert(<String, Object?>{'format_version': 1, 'schema_version': 2, 'vault_id': generateUuidV7(), 'channel': 'blink-dev', 'created_at_utc': DateTime.utc(2026, 12, 1, 0, 0).toIso8601String()})}\n';
      await legacyVaultJsonFile.writeAsString(legacyPayload);
      await File(p.join(legacyDir.path, 'db', 'sentinel.txt'))
          .writeAsString('untouched');

      final beforeSnapshot = snapshotDir(legacyDir);

      for (final args in <List<String>>[
        <String>[
          'sync',
          'serve',
          '--vault',
          legacyDir.path,
          '--host',
          '127.0.0.1',
          '--port',
          '0',
          '--channel',
          'blink-dev',
          '--no-mdns',
        ],
        <String>[
          'sync',
          'devices',
          '--vault',
          legacyDir.path,
          '--channel',
          'blink-dev',
        ],
        <String>[
          'sync',
          'revoke',
          '--vault',
          legacyDir.path,
          '--channel',
          'blink-dev',
          '--device-id',
          'any-device',
        ],
      ]) {
        final errBuf = StringBuffer();
        final cli = BlinkCliRunner(
          stdoutSink: StringBuffer(),
          stderrSink: errBuf,
          environment: const <String, String>{'BLINK_QUIET': '1'},
        );
        final code = await cli.run(args);
        expect(code, equals(2), reason: 'args=$args');
        final errJson =
            jsonDecode(errBuf.toString().trim()) as Map<String, Object?>;
        expect(errJson['error'], equals('protocol_mismatch'));
        expect(errJson['message'] as String, contains('format_version=1'));
        expect(errJson['message'] as String, contains('Format 2'));
        final diagnostics = (errJson['diagnostics'] as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(diagnostics, isNotEmpty);
        expect(diagnostics.first['code'], equals('unsupported_vault_format'));
      }

      // Zero disk mutation: no .blink/ created and vault.json byte-identical.
      expect(snapshotDir(legacyDir), equals(beforeSnapshot));
      expect(
        await Directory(p.join(legacyDir.path, '.blink')).exists(),
        isFalse,
      );
      expect(await legacyVaultJsonFile.readAsString(), equals(legacyPayload));
    });

    test('advertises protocol v3 via LanDiscovery adapter and disposes cleanly on stop (INV-07)', () async {
      final serverVaultDir = Directory(p.join(tempRoot.path, 'mdns-vault'));
      final sharedRegistry = <LanPeerAnnouncement>[];
      final adapter = InMemoryLanDiscoveryAdapter(
        sharedRegistry: sharedRegistry,
      );

      final handle = await BlinkSyncServeRunner.start(
        BlinkSyncServeConfig(
          vaultDir: serverVaultDir,
          channel: BlinkChannel.blinkDev,
          host: '127.0.0.1',
          port: 0,
          deviceName: 'LAN-V3-Node',
          enableMdns: true,
        ),
        discoveryAdapter: adapter,
        environment: const <String, String>{},
      );

      try {
        expect(handle.server.isRunning, isTrue);
        expect(handle.vault.isOpen, isTrue);
        expect(handle.discovery.isAdvertising, isTrue);
        expect(sharedRegistry, hasLength(1));

        final announced = sharedRegistry.single;
        expect(announced.channel, equals(BlinkChannel.blinkDev));
        expect(
          announced.protocolVersion,
          equals(currentFileSyncProtocolVersion),
        );
        expect(
          announced.toTxtMap()['proto'],
          equals(currentFileSyncProtocolVersion.toString()),
        );
        expect(announced.vaultId, equals(handle.vault.meta.vaultId));
        expect(announced.deviceId, equals(handle.vault.deviceId));
        expect(announced.deviceName, equals('LAN-V3-Node'));
        expect(announced.port, equals(handle.port));
      } finally {
        await handle.stop();
      }

      expect(sharedRegistry, isEmpty);
      expect(handle.discovery.isAdvertising, isFalse);
      expect(handle.server.isRunning, isFalse);
      expect(handle.vault.isOpen, isFalse);
    });

    test('devices and revoke fail honestly on missing or uninitialized directories without creating files', () async {
      final missingDir = Directory(p.join(tempRoot.path, 'does-not-exist'));
      final plainDir = Directory(p.join(tempRoot.path, 'plain-folder'));
      await plainDir.create();

      for (final dir in <Directory>[missingDir, plainDir]) {
        final before = snapshotDir(dir);
        for (final args in <List<String>>[
          <String>[
            'sync',
            'devices',
            '--vault',
            dir.path,
            '--channel',
            'blink-dev',
          ],
          <String>[
            'sync',
            'revoke',
            '--vault',
            dir.path,
            '--channel',
            'blink-dev',
            '--device-id',
            'dev-1',
          ],
        ]) {
          final errBuf = StringBuffer();
          final cli = BlinkCliRunner(
            stdoutSink: StringBuffer(),
            stderrSink: errBuf,
          );
          final code = await cli.run(args);
          expect(code, isNonZero);
          final errJson =
              jsonDecode(errBuf.toString().trim()) as Map<String, Object?>;
          expect(errJson['error'], equals('io_error'));
        }
        expect(await dir.exists(), equals(dir == plainDir));
        expect(snapshotDir(dir), equals(before));
      }
    });
  });
}
