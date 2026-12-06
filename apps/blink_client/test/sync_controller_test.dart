import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/mobile_files_controller.dart';
import 'package:blink_client/application/sync_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/platform/secret_store.dart';
import 'package:blink_client/ui/sync_settings_section.dart';

class _InMemoryRelayObjectStore implements RelayObjectStore {
  @override
  String get storeId => 'memory-relay';

  final Map<String, Uint8List> objects = <String, Uint8List>{};
  int putCount = 0;
  int putBytesTotal = 0;

  void resetWriteCounters() {
    putCount = 0;
    putBytesTotal = 0;
  }

  @override
  Future<void> checkConnection() async {}

  @override
  Future<void> ensurePrefix(String prefix) async {}

  @override
  Future<List<String>> listKeys(String prefix) async {
    final normalized = prefix.replaceAll(RegExp(r'^/+|/+$'), '');
    final keys =
        objects.keys
            .where(
              (k) =>
                  normalized.isEmpty ||
                  k == normalized ||
                  k.startsWith('$normalized/'),
            )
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
  Future<Uint8List?> getBytes(String key) async => objects[key];

  @override
  Future<void> deleteKey(String key) async {
    objects.remove(key);
  }

  @override
  void close() {}
}

class _BlockingRelayObjectStore extends _InMemoryRelayObjectStore {
  _BlockingRelayObjectStore({
    required this.firstCycleEntered,
    required this.releaseFirstCycle,
  });

  final Completer<void> firstCycleEntered;
  final Completer<void> releaseFirstCycle;
  int checkConnectionCalls = 0;

  @override
  Future<void> checkConnection() async {
    checkConnectionCalls++;
    if (checkConnectionCalls == 1) {
      if (!firstCycleEntered.isCompleted) {
        firstCycleEntered.complete();
      }
      await releaseFirstCycle.future;
    }
  }
}

/// Quiet in-memory LAN discovery adapter that supports inspecting advertised
/// protocol versions and returning mixed protocol announcements to verify v3
/// filtering without touching multicast sockets.
class _RecordingLanDiscoveryAdapter implements LanDiscoveryAdapter {
  _RecordingLanDiscoveryAdapter({List<LanPeerAnnouncement>? sharedRegistry})
    : registry = sharedRegistry ?? <LanPeerAnnouncement>[];

  final List<LanPeerAnnouncement> registry;
  LanPeerAnnouncement? _current;

  @override
  Future<void> startAdvertising(LanPeerAnnouncement announcement) async {
    await stopAdvertising();
    _current = announcement;
    registry.add(announcement);
  }

  @override
  Future<void> stopAdvertising() async {
    if (_current != null) {
      registry.remove(_current);
      _current = null;
    }
  }

  @override
  Future<List<DiscoveredLanPeer>> discover({
    required BlinkChannel expectedChannel,
    Duration timeout = const Duration(milliseconds: 800),
  }) async {
    return registry
        .where((item) => item.channel == expectedChannel)
        .map(
          (item) => DiscoveredLanPeer(
            instanceName: item.instanceName,
            host: item.hostAddress ?? '127.0.0.1',
            port: item.port,
            channel: item.channel,
            vaultId: item.vaultId,
            deviceId: item.deviceId,
            deviceName: item.deviceName,
            protocolVersion: item.protocolVersion,
          ),
        )
        .toList(growable: false);
  }

  @override
  Future<void> dispose() => stopAdvertising();
}

class _GatedSecretStore implements BlinkSecretStore {
  _GatedSecretStore(this.inner);

  final InMemoryBlinkSecretStore inner;
  Completer<void>? readStarted;
  Completer<void>? allowReadCompletion;

  @override
  String get channel => inner.channel;

  @override
  Future<String?> read(String key) async {
    final isDirectTokenKey =
        key == BlinkSecretKeys.directDeviceToken ||
        key.endsWith('.${BlinkSecretKeys.directDeviceToken}');
    if (isDirectTokenKey && allowReadCompletion != null) {
      if (readStarted != null && !readStarted!.isCompleted) {
        readStarted!.complete();
      }
      await allowReadCompletion!.future;
    }
    return inner.read(key);
  }

  @override
  Future<void> write(String key, String value) => inner.write(key, value);

  @override
  Future<void> delete(String key) => inner.delete(key);

  @override
  Future<void> deleteAllForChannel() => inner.deleteAllForChannel();
}

class _FakeWindowAdapter implements DesktopWindowAdapter {
  @override
  Future<WindowGeometrySnapshot?> captureGeometry() async => null;

  @override
  Future<void> configure({
    required String title,
    required double minWidth,
    required double minHeight,
    required VoidCallback onCloseRequested,
  }) async {}

  @override
  Future<void> destroy() async {}

  @override
  Future<void> hideToTray() async {}

  @override
  Future<bool> isVisible() async => false;

  @override
  Future<void> minimizeToTaskbar() async {}

  @override
  Future<void> showAndFocus() async {}
}

class _FakeTrayAdapter implements DesktopTrayAdapter {
  @override
  Future<void> destroy() async {}

  @override
  Future<bool> init({
    required String iconAssetPath,
    required String tooltip,
    required VoidCallback onOpen,
    required VoidCallback onQuit,
  }) async => false;

  @override
  Future<void> recreate() async {}
}

/// Scans every file inside [dir] and verifies none contain [secretText].
void _expectZeroSecretInDirectory(Directory dir, String secretText) {
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    if (entity is! File) {
      continue;
    }
    final raw = entity.readAsBytesSync();
    final asLatin1 = latin1.decode(raw, allowInvalid: true);
    expect(
      asLatin1,
      isNot(contains(secretText)),
      reason: 'Secret leaked into ${entity.path}',
    );
  }
}

void main() {
  group('SyncSettingsStore atomic persistence & corrupt backup (INV-07)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('blink_sync_settings_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('preserves corrupt sync.json and defaults excludePrivateFromRelay to true', () {
      final file = File('${tempDir.path}/settings/sync.json')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('{corrupt-json');

      final store = SyncSettingsStore(
        file: file,
        nowUtc: () => DateTime.utc(2026, 11, 27, 6, 30, 0),
      );
      final loaded = store.loadSync();
      expect(loaded.recoveredFromCorrupt, isTrue);
      expect(loaded.preservedCorruptFile?.existsSync(), isTrue);
      expect(
        loaded.preservedCorruptFile?.path,
        contains('sync.json.corrupt-20261127T063000Z'),
      );
      expect(loaded.config.excludePrivateFromRelay, isTrue);
      expect(loaded.config.autoSyncEnabled, isTrue);
    });
  });

  group('BlinkSyncController loopback FileDirectShelfServer (v3), E2EE relay & conflicts', () {
    late Directory rootTemp;
    late FileVault desktopVault;
    late FileVault mobileVault;
    late BlinkPaths desktopPaths;
    late BlinkPaths mobilePaths;
    late InMemoryBlinkSecretStore desktopSecrets;
    late InMemoryBlinkSecretStore mobileSecrets;
    late BlinkSyncController desktopSync;
    late BlinkSyncController mobileSync;
    HttpOverrides? previousHttpOverrides;

    setUp(() async {
      // TestWidgetsFlutterBinding (initialized by widget tests in this file)
      // installs a fake HttpOverrides that returns 400 for all HttpClient
      // calls including loopback FileDirectShelfServer. Clear it during this group.
      previousHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      rootTemp = Directory.systemTemp.createTempSync('blink_sync_ctrl_');
      desktopPaths = BlinkPaths(
        dataRoot: Directory('${rootTemp.path}/desktop_app'),
        defaultVaultDir: Directory('${rootTemp.path}/desktop_vault'),
      );
      mobilePaths = BlinkPaths(
        dataRoot: Directory('${rootTemp.path}/mobile_app'),
        defaultVaultDir: Directory('${rootTemp.path}/mobile_vault'),
      );
      desktopVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: desktopPaths.vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'Desktop-Win',
        ),
      );
      mobileVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: mobilePaths.vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'Android-Dev',
        ),
      );
      desktopSecrets = InMemoryBlinkSecretStore(channel: 'blink-dev');
      mobileSecrets = InMemoryBlinkSecretStore(channel: 'blink-dev');

      final sharedLanRegistry = <LanPeerAnnouncement>[];
      desktopSync = BlinkSyncController(
        paths: desktopPaths,
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: desktopSecrets,
        lanDiscovery: LanDiscovery(
          adapter: _RecordingLanDiscoveryAdapter(
            sharedRegistry: sharedLanRegistry,
          ),
        ),
        isQuiet: true,
        isMobilePlatform: false,
        writeDebounce: const Duration(milliseconds: 60),
        sseReconnectBaseDelay: const Duration(milliseconds: 80),
      );
      mobileSync = BlinkSyncController(
        paths: mobilePaths,
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: mobileSecrets,
        lanDiscovery: LanDiscovery(
          adapter: _RecordingLanDiscoveryAdapter(
            sharedRegistry: sharedLanRegistry,
          ),
        ),
        isQuiet: true,
        isMobilePlatform: true,
        writeDebounce: const Duration(milliseconds: 60),
        sseReconnectBaseDelay: const Duration(milliseconds: 80),
      );

      await desktopSync.attachFileVault(desktopVault);
      await mobileSync.attachFileVault(mobileVault);
    });

    tearDown(() async {
      await mobileSync.stopForShutdown();
      await desktopSync.stopForShutdown();
      mobileSync.dispose();
      desktopSync.dispose();
      if (mobileVault.isOpen) {
        await mobileVault.close();
      }
      if (desktopVault.isOpen) {
        await desktopVault.close();
      }
      if (rootTemp.existsSync()) {
        rootTemp.deleteSync(recursive: true);
      }
      HttpOverrides.global = previousHttpOverrides;
    });

    test('pairs over loopback FileDirectShelfServer (v3), enforces INV-08 zero vault secrets, handles peerAsleep, auto+manual sync, SSE wakeup, and deviceRevoked', () async {
      // Start embedded desktop server on quiet loopback ephemeral port.
      final started = await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: 0,
      );
      expect(started, isTrue);
      expect(desktopSync.isHostRunning, isTrue);
      expect(desktopSync.isLanAdvertising, isFalse); // Quiet mode guard.
      final port = desktopSync.activeServerPort!;
      expect(port, greaterThan(0));

      // Verify embedded host enforces format 2 protocol v3 and rejects v2 peers.
      final v2Transport = DirectShelfTransport(
        baseUri: desktopSync.activeServerBaseUri!,
        expectedChannel: BlinkChannel.blinkDev,
        protocolVersion: 2,
      );
      addTearDown(v2Transport.close);
      await expectLater(
        v2Transport.checkHealth(),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.protocolMismatch,
          ),
        ),
      );

      // Seed desktop note prior to pairing.
      final desktopInitial = await desktopSync.fileSyncEngine!
          .writeAndRecordString(
            osRelPath: 'notes/desktop_init.md',
            content: '桌面端初始闪念 #desktop',
          );

      final pairingCode = desktopSync.generatePairingCode();
      expect(pairingCode, isNotNull);

      // Pair mobile with desktop via one-time code.
      final paired = await mobileSync.pairWithDirectPeer(
        baseUrl: 'http://127.0.0.1:$port',
        pairingCode: pairingCode!.code,
      );
      expect(paired, isNotNull);
      expect(paired!.protocolVersion, currentFileSyncProtocolVersion);
      expect(mobileSync.isDirectConfigured, isTrue);
      expect(mobileSync.uiStatus, BlinkSyncUiStatus.idleSynced);
      expect(mobileSync.lastRunResult, isA<FileSyncRunResult>());

      // Verify token lives ONLY in vault-scoped SecretStore key, NEVER in
      // unscoped legacy key, sync.json, or either vault (`INV-08`).
      final scopedTokenKey = BlinkSecretKeys.forVault(
        mobileVault.meta.vaultId,
        BlinkSecretKeys.directDeviceToken,
      );
      final storedToken = await mobileSecrets.read(scopedTokenKey);
      expect(storedToken, paired.deviceToken);
      expect(
        await mobileSecrets.read(BlinkSecretKeys.directDeviceToken),
        isNull,
      );
      final syncJsonRaw = mobilePaths.syncSettingsFile.readAsStringSync();
      expect(syncJsonRaw, isNot(contains(storedToken!)));
      _expectZeroSecretInDirectory(desktopPaths.vaultDir, storedToken);
      _expectZeroSecretInDirectory(mobilePaths.vaultDir, storedToken);

      // Mobile received desktop file via initial sync.
      expect(mobileVault.index.byId(desktopInitial.file.fileId), isNotNull);
      expect(
        mobileVault.layout.fileOf('notes/desktop_init.md').readAsStringSync(),
        '桌面端初始闪念 #desktop',
      );

      // Stop desktop server -> create offline note on mobile -> verify honest peerAsleep!
      await desktopSync.setDesktopServerEnabled(false);
      expect(desktopSync.isHostRunning, isFalse);

      final offlineFile = await mobileSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: 'notes/mobile_offline.md',
        content: '手机断网离线记录 #offline',
      );
      expect(
        mobileSync.fileSyncEngine!.getPendingOutboxCount(),
        greaterThanOrEqualTo(1),
      );
      await Future<void>.delayed(Duration.zero);
      expect(mobileSync.pendingOutboxCount, greaterThanOrEqualTo(1));

      await mobileSync.syncNow(manual: true);
      expect(mobileSync.uiStatus, BlinkSyncUiStatus.peerAsleep);
      expect(mobileSync.pendingOutboxCount, greaterThanOrEqualTo(1));

      // Restart desktop server on same port -> verify bidirectional auto/manual sync!
      final restarted = await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: port,
      );
      expect(restarted, isTrue);

      final desktopSecond = await desktopSync.fileSyncEngine!
          .writeAndRecordString(
            osRelPath: 'notes/desktop_online.md',
            content: '桌面端恢复上线后的新记录 #online',
          );
      await mobileSync.syncNow(manual: true);
      expect(mobileSync.uiStatus, BlinkSyncUiStatus.idleSynced);
      expect(mobileSync.pendingOutboxCount, 0);
      expect(desktopVault.index.byId(offlineFile.file.fileId), isNotNull);
      expect(
        desktopVault.layout
            .fileOf('notes/mobile_offline.md')
            .readAsStringSync(),
        '手机断网离线记录 #offline',
      );
      expect(mobileVault.index.byId(desktopSecond.file.fileId), isNotNull);
      expect(
        mobileVault.layout.fileOf('notes/desktop_online.md').readAsStringSync(),
        '桌面端恢复上线后的新记录 #online',
      );

      // Auto debounced sync on local write (mobile -> desktop).
      final autoMobileFile = await mobileSync.fileSyncEngine!
          .writeAndRecordString(
            osRelPath: 'notes/auto_mobile.md',
            content: '防抖自动同步验证 #autosync',
          );
      for (var i = 0; i < 40; i++) {
        if (desktopVault.index.byId(autoMobileFile.file.fileId) != null) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      expect(desktopVault.index.byId(autoMobileFile.file.fileId), isNotNull);

      // Real-time SSE wakeup on desktop write (desktop -> mobile).
      final sseDesktopFile = await desktopSync.fileSyncEngine!
          .writeAndRecordString(
            osRelPath: 'notes/sse_desktop.md',
            content: 'SSE 实时唤醒验证 #sse',
          );
      for (var i = 0; i < 40; i++) {
        if (mobileVault.index.byId(sseDesktopFile.file.fileId) != null) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      expect(mobileVault.index.byId(sseDesktopFile.file.fileId), isNotNull);

      // Device revocation must surface `deviceRevoked` honestly (`INV-11`).
      await desktopSync.refreshPairedDevices();
      expect(desktopSync.pairedDevices, isNotEmpty);
      final revoked = await desktopSync.revokePairedDevice(
        mobileVault.deviceId,
      );
      expect(revoked, isTrue);

      await mobileSync.syncNow(manual: true);
      expect(mobileSync.uiStatus, BlinkSyncUiStatus.deviceRevoked);
    });

    test(
      'advertises and discovers LAN peers strictly on protocol v3',
      () async {
        final sharedRegistry = <LanPeerAnnouncement>[
          const LanPeerAnnouncement(
            instanceName: 'blink-blink-dev-legacyv2',
            channel: BlinkChannel.blinkDev,
            vaultId: 'legacy-vault',
            deviceId: 'legacy-v2-device',
            deviceName: 'Legacy-V2',
            port: 48231,
            protocolVersion: 2,
            hostAddress: '127.0.0.1',
          ),
        ];
        final lanDesktop = BlinkSyncController(
          paths: desktopPaths,
          expectedChannel: BlinkChannel.blinkDev,
          secretStore: desktopSecrets,
          lanDiscovery: LanDiscovery(
            adapter: _RecordingLanDiscoveryAdapter(
              sharedRegistry: sharedRegistry,
            ),
          ),
          isQuiet: false,
          isMobilePlatform: false,
          enableSseWakeup: false,
        );
        final lanMobile = BlinkSyncController(
          paths: mobilePaths,
          expectedChannel: BlinkChannel.blinkDev,
          secretStore: mobileSecrets,
          lanDiscovery: LanDiscovery(
            adapter: _RecordingLanDiscoveryAdapter(
              sharedRegistry: sharedRegistry,
            ),
          ),
          isQuiet: false,
          isMobilePlatform: true,
          enableSseWakeup: false,
        );
        addTearDown(() async {
          await lanMobile.stopForShutdown();
          await lanDesktop.stopForShutdown();
          lanMobile.dispose();
          lanDesktop.dispose();
        });

        await lanDesktop.attachFileVault(desktopVault);
        await lanMobile.attachFileVault(mobileVault);

        expect(
          await lanDesktop.setDesktopServerEnabled(
            true,
            bindHost: '127.0.0.1',
            port: 0,
          ),
          isTrue,
        );
        expect(lanDesktop.isLanAdvertising, isTrue);

        final v3Announcement = sharedRegistry.firstWhere(
          (a) => a.deviceId == desktopVault.deviceId,
        );
        expect(v3Announcement.protocolVersion, currentFileSyncProtocolVersion);

        final discovered = await lanMobile.discoverLanPeers();
        expect(discovered, hasLength(1));
        expect(discovered.single.deviceId, desktopVault.deviceId);
        expect(
          discovered.single.protocolVersion,
          currentFileSyncProtocolVersion,
        );
      },
    );

    test('preserves dual-copy conflict on concurrent offline edits and resolves keepLocal / keepRemote / customMerge accurately (text & binary)', () async {
      final started = await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: 0,
      );
      expect(started, isTrue);
      final port = desktopSync.activeServerPort!;
      final code = desktopSync.generatePairingCode()!;

      const notePath = 'notes/conflict_doc.md';
      final baseFile = await desktopSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: notePath,
        content: '初始原文基线',
      );
      await mobileSync.pairWithDirectPeer(
        baseUrl: 'http://127.0.0.1:$port',
        pairingCode: code.code,
      );
      await mobileSync.setAutoSyncEnabled(false);

      // Round 1: concurrent offline edits -> customMerge.
      await desktopSync.setDesktopServerEnabled(false);
      await desktopSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: notePath,
        content: '桌面端并发修改正文 Alpha',
      );
      await mobileSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: notePath,
        content: '移动端并发修改正文 Beta',
      );

      await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: port,
      );
      await mobileSync.syncNow(manual: true);

      expect(mobileSync.openConflictCount, 1);
      expect(mobileSync.uiStatus, BlinkSyncUiStatus.conflictPending);
      final conflict = mobileSync.openConflicts.single;
      expect(mobileSync.conflictDisplayPath(conflict), notePath);
      expect(mobileSync.isTextualConflict(conflict), isTrue);
      expect(
        <String>{conflict.localBodyMd, conflict.remoteBodyMd},
        <String>{'桌面端并发修改正文 Alpha', '移动端并发修改正文 Beta'},
      );

      const merged = '合并后的完整正文：Alpha + Beta';
      final resolved = await mobileSync.resolveConflictCustomMerge(
        conflict,
        merged,
      );
      expect(resolved?.status, SyncConflictStatus.resolved);
      expect(mobileSync.openConflictCount, 0);
      expect(mobileVault.layout.fileOf(notePath).readAsStringSync(), merged);
      expect(mobileVault.index.byId(conflict.localCopyId)?.isDeleted, isTrue);

      // Round 2: keepLocal when mobile edits AFTER desktop (keepCurrent path).
      await mobileSync.syncNow(manual: true);
      await desktopSync.setDesktopServerEnabled(false);
      await desktopSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: notePath,
        content: '第二轮远端版本 RemoteV2',
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await mobileSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: notePath,
        content: '第二轮本机版本 LocalV2',
      );
      await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: port,
      );
      await mobileSync.syncNow(manual: true);
      expect(mobileSync.openConflictCount, 1);
      final conflict2 = mobileSync.openConflicts.single;
      await mobileSync.resolveConflictKeepLocal(conflict2);
      expect(mobileSync.openConflictCount, 0);
      expect(
        mobileVault.layout.fileOf(notePath).readAsStringSync(),
        conflict2.localBodyMd,
      );

      // Round 3: keepLocal when desktop edits AFTER mobile (keepConflictCopy path).
      await mobileSync.syncNow(manual: true);
      await desktopSync.setDesktopServerEnabled(false);
      await mobileSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: notePath,
        content: '第三轮本机版本 LocalV3',
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await desktopSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: notePath,
        content: '第三轮远端版本 RemoteV3',
      );
      await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: port,
      );
      await mobileSync.syncNow(manual: true);
      expect(mobileSync.openConflictCount, 1);
      final conflict3 = mobileSync.openConflicts.single;
      await mobileSync.resolveConflictKeepLocal(conflict3);
      expect(mobileSync.openConflictCount, 0);
      expect(
        mobileVault.layout.fileOf(notePath).readAsStringSync(),
        '第三轮本机版本 LocalV3',
      );

      // Round 4: keepRemote explicitly.
      await mobileSync.syncNow(manual: true);
      await desktopSync.setDesktopServerEnabled(false);
      await desktopSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: notePath,
        content: '第四轮远端版本 RemoteV4',
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await mobileSync.fileSyncEngine!.writeAndRecordString(
        osRelPath: notePath,
        content: '第四轮本机版本 LocalV4',
      );
      await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: port,
      );
      await mobileSync.syncNow(manual: true);
      expect(mobileSync.openConflictCount, 1);
      final conflict4 = mobileSync.openConflicts.single;
      await mobileSync.resolveConflictKeepRemote(conflict4);
      expect(mobileSync.openConflictCount, 0);
      expect(
        mobileVault.layout.fileOf(notePath).readAsStringSync(),
        '第四轮远端版本 RemoteV4',
      );
      expect(mobileVault.index.byId(baseFile.file.fileId)?.isDeleted, isFalse);

      // Round 5: binary conflict resolves via exact raw bytes (never preview text!).
      const binPath = 'assets/sample.bin';
      final baseBytes = Uint8List.fromList(<int>[1, 2, 3, 4, 5, 6, 7, 8]);
      final remoteBytes = Uint8List.fromList(<int>[10, 20, 30, 40, 50, 60]);
      final localBytes = Uint8List.fromList(<int>[99, 88, 77, 66, 55, 44, 33]);
      await desktopSync.fileSyncEngine!.writeAndRecordFile(
        osRelPath: binPath,
        bytes: baseBytes,
      );
      await mobileSync.syncNow(manual: true);
      expect(mobileVault.layout.fileOf(binPath).readAsBytesSync(), baseBytes);

      await desktopSync.setDesktopServerEnabled(false);
      await mobileSync.fileSyncEngine!.writeAndRecordFile(
        osRelPath: binPath,
        bytes: localBytes,
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await desktopSync.fileSyncEngine!.writeAndRecordFile(
        osRelPath: binPath,
        bytes: remoteBytes,
      );
      await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: port,
      );
      await mobileSync.syncNow(manual: true);
      expect(mobileSync.openConflictCount, 1);
      final binConflict = mobileSync.openConflicts.single;
      expect(mobileSync.isTextualConflict(binConflict), isFalse);
      await mobileSync.resolveConflictKeepLocal(binConflict);
      expect(mobileSync.openConflictCount, 0);
      expect(mobileVault.layout.fileOf(binPath).readAsBytesSync(), localBytes);
    });

    test('Channel B E2EE relay (v3) encrypts all payloads, blocks #private tag & .blink-private folder with 0 bytes uploaded by default, and recovers via recovery code', () async {
      final fakeRelay = _InMemoryRelayObjectStore();

      final relayDeviceA = BlinkSyncController(
        paths: desktopPaths,
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: desktopSecrets,
        lanDiscovery: LanDiscovery(enabled: false),
        relayStoreFactory: (_, _) => fakeRelay,
        isQuiet: true,
        isMobilePlatform: false,
      );
      final relayDeviceB = BlinkSyncController(
        paths: mobilePaths,
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: mobileSecrets,
        lanDiscovery: LanDiscovery(enabled: false),
        relayStoreFactory: (_, _) => fakeRelay,
        isQuiet: true,
        isMobilePlatform: true,
      );
      addTearDown(() async {
        await relayDeviceA.stopForShutdown();
        await relayDeviceB.stopForShutdown();
        relayDeviceA.dispose();
        relayDeviceB.dispose();
      });

      await relayDeviceA.attachFileVault(desktopVault);
      await relayDeviceB.attachFileVault(mobileVault);

      // Generate E2EE master key on A and import recovery code on B.
      final recoveryCode = await relayDeviceA.generateAndStoreRelayMasterKey();
      expect(recoveryCode, startsWith('BLINK1-'));
      expect(await relayDeviceB.importRelayRecoveryCode(recoveryCode), isTrue);
      expect(relayDeviceA.relayMasterKeyId, relayDeviceB.relayMasterKeyId);

      // Save relay settings (excludePrivateFromRelay defaults to true!).
      expect(
        await relayDeviceA.saveRelayConfiguration(
          enabled: true,
          protocol: RelayProtocol.webdav,
          endpoint: 'https://dav.example.test/blink/',
          username: 'alice',
          password: 'super-secret-webdav-password',
        ),
        isTrue,
      );
      expect(
        await relayDeviceB.saveRelayConfiguration(
          enabled: true,
          protocol: RelayProtocol.webdav,
          endpoint: 'https://dav.example.test/blink/',
          username: 'alice',
          password: 'super-secret-webdav-password',
        ),
        isTrue,
      );
      expect(relayDeviceA.config.excludePrivateFromRelay, isTrue);

      // Verify neither password nor master key ever lands in sync.json or vault.
      final syncJsonA = desktopPaths.syncSettingsFile.readAsStringSync();
      expect(syncJsonA, isNot(contains('super-secret-webdav-password')));
      expect(syncJsonA, isNot(contains(recoveryCode)));
      _expectZeroSecretInDirectory(
        desktopPaths.vaultDir,
        'super-secret-webdav-password',
      );

      // Write one normal file, one `#private` tagged file, and one `.blink-private` folder file on A.
      const normalBody = '常规可中继同步笔记 NORMAL_SENTINEL_2026';
      const privateBody = '绝不上云私密笔记 PRIVATE_ZERO_EGRESS_SENTINEL #private';
      const privateFolderBody = '私密文件夹内容 PRIVATE_FOLDER_ZERO_EGRESS';
      final normalFile = await relayDeviceA.fileSyncEngine!
          .writeAndRecordString(
            osRelPath: 'notes/public.md',
            content: normalBody,
          );
      final privateFile = await relayDeviceA.fileSyncEngine!
          .writeAndRecordString(
            osRelPath: 'notes/secret.md',
            content: privateBody,
          );
      await relayDeviceA.fileSyncEngine!.createAndRecordFolder(
        'vault_private',
        isPrivate: true,
      );
      final folderPrivateFile = await relayDeviceA.fileSyncEngine!
          .writeAndRecordString(
            osRelPath: 'vault_private/diary.md',
            content: privateFolderBody,
          );

      final resA = await relayDeviceA.syncNow(manual: true);
      expect(resA, isA<FileSyncRunResult>());
      expect(resA!.pushedOps, greaterThanOrEqualTo(1));
      expect(resA.skippedPrivateOps, greaterThanOrEqualTo(2));

      // Verify strict protocol v3 key prefixing (`v3/oplogs/` & `v3/blobs/`).
      expect(fakeRelay.objects, isNotEmpty);
      expect(
        fakeRelay.objects.keys.any((k) => k.startsWith('v3/oplogs/')),
        isTrue,
      );
      expect(
        fakeRelay.objects.keys.any((k) => k.startsWith('v3/blobs/')),
        isTrue,
      );
      expect(
        fakeRelay.objects.keys.any((k) => k.startsWith('oplogs/')),
        isFalse,
      );
      expect(
        fakeRelay.objects.keys.any((k) => k.startsWith('blobs/')),
        isFalse,
      );

      // Relay store must contain ONLY ciphertext (0 plaintext bytes of normal OR private!).
      for (final entry in fakeRelay.objects.entries) {
        final text = latin1.decode(entry.value, allowInvalid: true);
        expect(text, isNot(contains('NORMAL_SENTINEL_2026')));
        expect(text, isNot(contains('PRIVATE_ZERO_EGRESS_SENTINEL')));
        expect(text, isNot(contains('PRIVATE_FOLDER_ZERO_EGRESS')));
      }

      // Device B pulls from E2EE relay -> receives normal file, ZERO private files!
      await relayDeviceB.syncNow(manual: true);
      expect(mobileVault.index.byId(normalFile.file.fileId), isNotNull);
      expect(
        mobileVault.layout.fileOf('notes/public.md').readAsStringSync(),
        normalBody,
      );
      expect(mobileVault.index.byId(privateFile.file.fileId), isNull);
      expect(mobileVault.index.byId(folderPrivateFile.file.fileId), isNull);

      // When only `#private` pending ops remain, next relay sync uploads 0 bytes
      // and reports honest `privacyBlocked` (`INV-03`).
      fakeRelay.resetWriteCounters();
      await relayDeviceA.fileSyncEngine!.writeAndRecordString(
        osRelPath: 'notes/secret2.md',
        content: '第二条私密条目 #private',
      );
      await relayDeviceA.syncNow(manual: true);
      expect(fakeRelay.putCount, 0);
      expect(fakeRelay.putBytesTotal, 0);
      expect(relayDeviceA.uiStatus, BlinkSyncUiStatus.privacyBlocked);

      // Verify S3 relay configuration persists credentials strictly in SecretStore.
      expect(
        await relayDeviceA.saveRelayConfiguration(
          enabled: true,
          protocol: RelayProtocol.s3,
          endpoint: 'https://s3.example.test',
          bucket: 'blink-sync-bucket',
          region: 'us-west-2',
          keyPrefix: 'blink-v3',
          accessKeyId: 'AKIA_TEST_KEY_ID',
          secretAccessKey: 'S3_TEST_SECRET_KEY_VALUE',
        ),
        isTrue,
      );
      expect(relayDeviceA.config.relayProtocol, RelayProtocol.s3);
      expect(relayDeviceA.hasS3Credentials, isTrue);
      final s3SyncJson = desktopPaths.syncSettingsFile.readAsStringSync();
      expect(s3SyncJson, isNot(contains('AKIA_TEST_KEY_ID')));
      expect(s3SyncJson, isNot(contains('S3_TEST_SECRET_KEY_VALUE')));
    });

    test('DesktopLifecycleController stops embedded sync server BEFORE flush & WAL checkpoint', () async {
      final callOrder = <String>[];
      final lifecycle = DesktopLifecycleController(
        buildInfo: BlinkBuildInfo.normalized(channel: 'blink-dev'),
        paths: desktopPaths,
        settingsStore: DesktopSettingsStore(
          file: desktopPaths.desktopSettingsFile,
        ),
        windowAdapter: _FakeWindowAdapter(),
        trayAdapter: _FakeTrayAdapter(),
        onStopSyncBeforeShutdown: () async {
          callOrder.add('stop_sync');
          await desktopSync.stopForShutdown();
          expect(desktopSync.isHostRunning, isFalse);
        },
        onFlushBeforeShutdown: () async {
          callOrder.add('flush_and_wal_checkpoint');
        },
      );
      await lifecycle.initializeStartup(
        const LaunchOptions(mode: LaunchMode.normal, quiet: true),
      );

      await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: 0,
      );
      expect(desktopSync.isHostRunning, isTrue);

      final ok = await lifecycle.performShutdown(ExitReason.trayQuit);
      expect(ok, isTrue);
      expect(callOrder, <String>['stop_sync', 'flush_and_wal_checkpoint']);
      expect(desktopSync.isHostRunning, isFalse);
    });

    test('rejects URL-embedded credentials (INV-08) regardless of relay enabled flag and separates WebDAV/S3 credential flags', () async {
      // Build synthetic credential-embedded URIs programmatically so static
      // hygiene checks never flag literal user:pass@ URLs in test source.
      final directCredUrl = Uri(
        scheme: 'http',
        userInfo: 'alice:super-secret',
        host: '127.0.0.1',
        port: 48231,
      ).toString();
      final relayCredUrl = Uri(
        scheme: 'https',
        userInfo: 'alice:plain-pass-leak',
        host: 'dav.example.test',
        path: '/blink/',
      ).toString();

      // Direct peer URL with embedded userInfo must be rejected before any network/file write.
      final pairResult = await mobileSync.pairWithDirectPeer(
        baseUrl: directCredUrl,
        pairingCode: 'ABCD-EFGH',
      );
      expect(pairResult, isNull);
      expect(mobileSync.lastErrorCode, BlinkErrorCode.invalidArgument);
      expect(mobileSync.config.directPeerUrl, isNull);

      // Relay endpoint with embedded userInfo must be rejected when enabled=true AND enabled=false!
      for (final enabled in <bool>[true, false]) {
        final saved = await mobileSync.saveRelayConfiguration(
          enabled: enabled,
          protocol: RelayProtocol.webdav,
          endpoint: relayCredUrl,
        );
        expect(saved, isFalse);
        expect(mobileSync.lastErrorCode, BlinkErrorCode.invalidArgument);
      }

      // Invalid non-empty endpoint when enabled=false must also be rejected (no raw fallback).
      final savedInvalid = await mobileSync.saveRelayConfiguration(
        enabled: false,
        protocol: RelayProtocol.webdav,
        endpoint: 'https://:bad-url-without-host',
      );
      expect(savedInvalid, isFalse);

      // Verify sync.json never persisted any embedded credential or raw invalid string.
      if (mobilePaths.syncSettingsFile.existsSync()) {
        final rawJson = mobilePaths.syncSettingsFile.readAsStringSync();
        expect(rawJson, isNot(contains('plain-pass-leak')));
        expect(rawJson, isNot(contains('super-secret')));
        expect(rawJson, isNot(contains('bad-url-without-host')));
      }

      // Saving valid WebDAV credentials sets hasWebDavCredentials without polluting hasS3Credentials.
      final savedValid = await mobileSync.saveRelayConfiguration(
        enabled: false,
        protocol: RelayProtocol.webdav,
        endpoint: 'https://dav.example.test/blink/',
        username: 'alice',
        password: 'webdav-secret-only',
      );
      expect(savedValid, isTrue);
      expect(mobileSync.hasWebDavCredentials, isTrue);
      expect(mobileSync.hasS3Credentials, isFalse);
      expect(mobileSync.hasRelayCredentials, isTrue);
    });

    test('stopForShutdown cancels queued follow-up sync and stale async SSE connection (INV-07)', () async {
      final firstEntered = Completer<void>();
      final releaseFirst = Completer<void>();
      final blockingStore = _BlockingRelayObjectStore(
        firstCycleEntered: firstEntered,
        releaseFirstCycle: releaseFirst,
      );
      final gatedSecrets = _GatedSecretStore(
        InMemoryBlinkSecretStore(channel: 'blink-dev'),
      );

      final ctrl = BlinkSyncController(
        paths: mobilePaths,
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: gatedSecrets,
        lanDiscovery: LanDiscovery(enabled: false),
        relayStoreFactory: (_, _) => blockingStore,
        isQuiet: true,
        isMobilePlatform: true,
        enableSseWakeup: true,
      );
      addTearDown(ctrl.dispose);

      await ctrl.attachFileVault(mobileVault);
      await ctrl.generateAndStoreRelayMasterKey();
      expect(
        await ctrl.saveRelayConfiguration(
          enabled: true,
          protocol: RelayProtocol.webdav,
          endpoint: 'https://dav.example.test/blink/',
        ),
        isTrue,
      );

      // Start cycle 1 (blocks in checkConnection), then coalesce a follow-up syncNow().
      final firstSync = ctrl.syncNow(manual: true);
      await firstEntered.future;
      final followUpSync = ctrl.syncNow(manual: true);

      // Initiate shutdown while cycle 1 is in flight and follow-up is queued.
      final shutdownFuture = ctrl.stopForShutdown();
      releaseFirst.complete();
      await Future.wait<Object?>([firstSync, followUpSync, shutdownFuture]);

      // Follow-up cycle must NOT have started after stopForShutdown() began.
      expect(blockingStore.checkConnectionCalls, 1);

      // Post-shutdown syncNow() must be a no-op.
      expect(await ctrl.syncNow(manual: true), isNull);
      expect(blockingStore.checkConnectionCalls, 1);

      // Verify async SSE token read completing after stopForShutdown does not reconnect.
      final started = await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: 0,
      );
      expect(started, isTrue);
      final code = desktopSync.generatePairingCode()!;

      await ctrl.attachFileVault(mobileVault);
      await ctrl.pairWithDirectPeer(
        baseUrl: 'http://127.0.0.1:${desktopSync.activeServerPort!}',
        pairingCode: code.code,
      );
      await ctrl.stopForShutdown();

      gatedSecrets.readStarted = Completer<void>();
      gatedSecrets.allowReadCompletion = Completer<void>();
      // Re-attach triggers async secret read / _connectSseOnce() which suspends on secretStore.read().
      final reattachFuture = ctrl.attachFileVault(mobileVault);
      await gatedSecrets.readStarted!.future;
      final stopDuringSse = ctrl.stopForShutdown();
      gatedSecrets.allowReadCompletion!.complete();
      await Future.wait<void>([reattachFuture, stopDuringSse]);
      // Calling onAppResumed after stopForShutdown must not trigger any sync,
      // and a new desktop write must not arrive via any leaked SSE stream.
      ctrl.onAppResumed();
      final afterStopDesktop = await desktopSync.fileSyncEngine!
          .writeAndRecordString(
            osRelPath: 'notes/after_stop.md',
            content: '退出后桌面端写入不得经残留 SSE 拉取',
          );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(ctrl.isSyncing, isFalse);
      expect(mobileVault.index.byId(afterStopDesktop.file.fileId), isNull);
    });

    test('desktop server clears stale error status after port-occupied failure recovers or disables (INV-11)', () async {
      final blocker = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => blocker.close(force: true));

      // Attempt to start on already-occupied port -> honest error status.
      final failedStart = await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: blocker.port,
      );
      expect(failedStart, isFalse);
      expect(desktopSync.isHostRunning, isFalse);
      expect(desktopSync.uiStatus, BlinkSyncUiStatus.error);
      expect(desktopSync.lastErrorMessage, isNotNull);

      // Retry on a free ephemeral port -> succeeds and clears stale error!
      final recoveredStart = await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: 0,
      );
      expect(recoveredStart, isTrue);
      expect(desktopSync.isHostRunning, isTrue);
      expect(desktopSync.uiStatus, isNot(BlinkSyncUiStatus.error));
      expect(desktopSync.lastErrorCode, isNull);
      expect(desktopSync.lastErrorMessage, isNull);

      // Fail again on occupied port, then disable -> error also clears cleanly.
      final failedAgain = await desktopSync.setDesktopServerEnabled(
        true,
        bindHost: '127.0.0.1',
        port: blocker.port,
      );
      expect(failedAgain, isFalse);
      expect(desktopSync.uiStatus, BlinkSyncUiStatus.error);

      final disabled = await desktopSync.setDesktopServerEnabled(false);
      expect(disabled, isTrue);
      expect(desktopSync.uiStatus, isNot(BlinkSyncUiStatus.error));
      expect(desktopSync.lastErrorCode, isNull);
      expect(desktopSync.lastErrorMessage, isNull);
    });
  });

  group('Per-vault sync isolation, v1->v2 migration, UI controller reset & bounded detach (#95)', () {
    late Directory rootTemp;

    setUp(() {
      rootTemp = Directory.systemTemp.createTempSync('blink_mv_sync_');
    });

    tearDown(() {
      if (rootTemp.existsSync()) {
        rootTemp.deleteSync(recursive: true);
      }
    });

    test('migrates legacy v1 sync.json & unscoped secrets to vault A only, isolates vault B, and supports per-vault queries/deletes', () async {
      final appPaths = BlinkPaths(
        dataRoot: Directory('${rootTemp.path}/app'),
        defaultVaultDir: Directory('${rootTemp.path}/vault_a'),
      );
      final vaultA = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory('${rootTemp.path}/vault_a'),
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      final vaultB = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory('${rootTemp.path}/vault_b'),
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      addTearDown(() async {
        if (vaultA.isOpen) {
          await vaultA.close();
        }
        if (vaultB.isOpen) {
          await vaultB.close();
        }
      });

      // Seed a legacy v1 flat sync.json and unscoped OS secrets.
      final store = SyncSettingsStore(file: appPaths.syncSettingsFile);
      store.saveSync(
        const SyncClientConfig(
          autoSyncEnabled: false,
          relayEnabled: true,
          relayProtocol: RelayProtocol.webdav,
          relayEndpoint: 'https://dav.example.test/legacy-v1/',
          relayUsername: 'legacy_alice',
        ),
      );
      final secrets = InMemoryBlinkSecretStore(channel: 'blink-dev');
      final masterKey = SyncCrypto().generateMasterKey();
      await secrets.write(
        BlinkSecretKeys.relayMasterKey,
        masterKey.toBase64Url(),
      );
      await secrets.write(
        BlinkSecretKeys.relayWebDavPassword,
        'legacy-webdav-secret',
      );
      await secrets.write(
        BlinkSecretKeys.directDeviceToken,
        'legacy-direct-token',
      );

      final syncCtrl = BlinkSyncController(
        paths: appPaths,
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: secrets,
        lanDiscovery: LanDiscovery(enabled: false),
        isQuiet: true,
        isMobilePlatform: false,
        enableSseWakeup: false,
      );
      addTearDown(() async {
        await syncCtrl.stopForShutdown();
        syncCtrl.dispose();
      });

      // 1. Vault A attaches first -> claims v1 settings & migrates secrets.
      await syncCtrl.attachFileVault(vaultA, vaultDisplayName: '工作库');
      expect(syncCtrl.activeVaultId, vaultA.meta.vaultId);
      expect(syncCtrl.activeVaultDisplayName, '工作库');
      expect(syncCtrl.config.relayEnabled, isTrue);
      expect(
        syncCtrl.config.relayEndpoint,
        'https://dav.example.test/legacy-v1/',
      );
      expect(syncCtrl.hasRelayMasterKey, isTrue);
      expect(syncCtrl.hasWebDavCredentials, isTrue);
      expect(syncCtrl.hasDirectDeviceToken, isTrue);
      expect(syncCtrl.isSyncEnabledForVault(vaultA.meta.vaultId), isTrue);
      expect(syncCtrl.isSyncEnabledForVault(vaultB.meta.vaultId), isFalse);

      // Legacy unscoped secret keys MUST be deleted after copying to vault A.
      for (final baseKey in BlinkSecretKeys.allSyncKeys) {
        expect(await secrets.read(baseKey), isNull);
      }
      expect(
        await secrets.read(
          BlinkSecretKeys.forVault(
            vaultA.meta.vaultId,
            BlinkSecretKeys.relayWebDavPassword,
          ),
        ),
        'legacy-webdav-secret',
      );
      final upgradedJson = jsonDecode(
        appPaths.syncSettingsFile.readAsStringSync(),
      ) as Map<String, Object?>;
      expect(upgradedJson['version'], 2);
      expect(upgradedJson['legacyOwnerVaultId'], vaultA.meta.vaultId);

      // 2. Switch to Vault B -> starts clean/disabled with zero Vault A secrets!
      await syncCtrl.attachFileVault(vaultB, vaultDisplayName: '个人库');
      expect(syncCtrl.activeVaultId, vaultB.meta.vaultId);
      expect(syncCtrl.activeVaultDisplayName, '个人库');
      expect(syncCtrl.config.relayEnabled, isFalse);
      expect(syncCtrl.config.directEnabled, isFalse);
      expect(syncCtrl.config.relayEndpoint, isNull);
      expect(syncCtrl.hasRelayMasterKey, isFalse);
      expect(syncCtrl.hasWebDavCredentials, isFalse);
      expect(syncCtrl.hasDirectDeviceToken, isFalse);

      // 3. Configure Vault B independently -> Vault A stays untouched!
      expect(
        await syncCtrl.saveRelayConfiguration(
          enabled: true,
          protocol: RelayProtocol.webdav,
          endpoint: 'https://dav.example.test/vault-b/',
          username: 'bob',
          password: 'vault-b-password',
        ),
        isTrue,
      );
      expect(syncCtrl.isSyncEnabledForVault(vaultA.meta.vaultId), isTrue);
      expect(syncCtrl.isSyncEnabledForVault(vaultB.meta.vaultId), isTrue);
      expect(
        await secrets.read(
          BlinkSecretKeys.forVault(
            vaultB.meta.vaultId,
            BlinkSecretKeys.relayWebDavPassword,
          ),
        ),
        'vault-b-password',
      );

      // 4. Switch back to Vault A -> restores Vault A config & secrets cleanly.
      await syncCtrl.attachFileVault(vaultA, vaultDisplayName: '工作库');
      expect(
        syncCtrl.config.relayEndpoint,
        'https://dav.example.test/legacy-v1/',
      );
      expect(syncCtrl.config.relayUsername, 'legacy_alice');
      expect(syncCtrl.hasRelayMasterKey, isTrue);
      expect(syncCtrl.hasDirectDeviceToken, isTrue);

      // 5. deleteForVaultSync removes only Vault B without affecting Vault A.
      store.deleteForVaultSync(vaultB.meta.vaultId);
      expect(store.isSyncEnabledForVaultSync(vaultB.meta.vaultId), isFalse);
      expect(store.isSyncEnabledForVaultSync(vaultA.meta.vaultId), isTrue);
    });

    test('detachVault waits boundedly for in-flight sync and resets active state cleanly', () async {
      final appPaths = BlinkPaths(
        dataRoot: Directory('${rootTemp.path}/detach_app'),
        defaultVaultDir: Directory('${rootTemp.path}/detach_vault'),
      );
      final vault = await FileVault.create(
        FileVaultConfig(
          vaultDir: appPaths.vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      addTearDown(() async {
        if (vault.isOpen) {
          await vault.close();
        }
      });

      final firstEntered = Completer<void>();
      final releaseFirst = Completer<void>();
      final blockingStore = _BlockingRelayObjectStore(
        firstCycleEntered: firstEntered,
        releaseFirstCycle: releaseFirst,
      );
      final syncCtrl = BlinkSyncController(
        paths: appPaths,
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: InMemoryBlinkSecretStore(channel: 'blink-dev'),
        lanDiscovery: LanDiscovery(enabled: false),
        relayStoreFactory: (_, _) => blockingStore,
        isQuiet: true,
        isMobilePlatform: true,
        enableSseWakeup: false,
        detachWaitTimeout: const Duration(milliseconds: 80),
      );
      addTearDown(() async {
        if (!releaseFirst.isCompleted) {
          releaseFirst.complete();
        }
        await syncCtrl.stopForShutdown();
        syncCtrl.dispose();
      });

      await syncCtrl.attachFileVault(vault, vaultDisplayName: '测试库');
      await syncCtrl.generateAndStoreRelayMasterKey();
      expect(
        await syncCtrl.saveRelayConfiguration(
          enabled: true,
          protocol: RelayProtocol.webdav,
          endpoint: 'https://dav.example.test/detach/',
        ),
        isTrue,
      );

      final inFlight = syncCtrl.syncNow(manual: true);
      await firstEntered.future;
      final followUp = syncCtrl.syncNow(manual: true);

      final sw = Stopwatch()..start();
      await syncCtrl.detachVault();
      sw.stop();

      // Bounded wait must finish promptly instead of hanging forever.
      expect(sw.elapsedMilliseconds, lessThan(1500));
      expect(syncCtrl.activeVaultId, isNull);
      expect(syncCtrl.activeVaultDisplayName, isNull);
      expect(syncCtrl.config.relayEnabled, isFalse);
      expect(syncCtrl.hasRelayMasterKey, isFalse);

      releaseFirst.complete();
      await Future.wait<Object?>([inFlight, followUp]);
      expect(blockingStore.checkConnectionCalls, 1);
    });

    testWidgets(
      'BlinkSyncSettingsSection re-syncs form controllers, clears sensitive inputs, and updates active vault badge on vault switch',
      (tester) async {
        final appPaths = BlinkPaths(
          dataRoot: Directory('${rootTemp.path}/ui_app'),
          defaultVaultDir: Directory('${rootTemp.path}/ui_vault_a'),
        );
        final vaultA = (await tester.runAsync(
          () => FileVault.create(
            FileVaultConfig(
              vaultDir: Directory('${rootTemp.path}/ui_vault_a'),
              expectedChannel: BlinkChannel.blinkDev,
            ),
          ),
        ))!;
        final vaultB = (await tester.runAsync(
          () => FileVault.create(
            FileVaultConfig(
              vaultDir: Directory('${rootTemp.path}/ui_vault_b'),
              expectedChannel: BlinkChannel.blinkDev,
            ),
          ),
        ))!;
        final syncCtrl = BlinkSyncController(
          paths: appPaths,
          expectedChannel: BlinkChannel.blinkDev,
          secretStore: InMemoryBlinkSecretStore(channel: 'blink-dev'),
          lanDiscovery: LanDiscovery(enabled: false),
          isQuiet: true,
          isMobilePlatform: false,
          enableSseWakeup: false,
        );
        addTearDown(() async {
          await tester.runAsync(() async {
            await syncCtrl.stopForShutdown();
            syncCtrl.dispose();
            if (vaultA.isOpen) {
              await vaultA.close();
            }
            if (vaultB.isOpen) {
              await vaultB.close();
            }
          });
        });

        await tester.runAsync(() async {
          await syncCtrl.attachFileVault(
            vaultA,
            vaultDisplayName: '工作笔记',
            startServices: false,
          );
          await syncCtrl.saveRelayConfiguration(
            enabled: true,
            protocol: RelayProtocol.webdav,
            endpoint: 'https://dav.example.test/work/',
            username: 'work_user',
          );
          await syncCtrl.attachFileVault(
            vaultB,
            vaultDisplayName: '个人日记',
            startServices: false,
          );
          await syncCtrl.saveRelayConfiguration(
            enabled: false,
            protocol: RelayProtocol.webdav,
            endpoint: 'https://dav.example.test/personal/',
            username: 'personal_user',
          );
          await syncCtrl.attachFileVault(
            vaultA,
            vaultDisplayName: '工作笔记',
            startServices: false,
          );
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: BlinkSyncSettingsSection(
                  sync: syncCtrl,
                  isMobilePlatform: false,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Vault A badge and endpoint are shown.
        expect(
          find.byKey(const Key('sync_active_vault_badge')),
          findsOneWidget,
        );
        expect(find.textContaining('工作笔记'), findsOneWidget);
        final endpointFieldA = tester.widget<TextField>(
          find.byKey(const Key('sync_relay_endpoint_input')),
        );
        expect(
          endpointFieldA.controller?.text,
          'https://dav.example.test/work/',
        );

        // Enter sensitive inputs and reveal a master key recovery code on Vault A.
        await tester.enterText(
          find.byKey(const Key('sync_pairing_code_input')),
          'TEMP-CODE-1234',
        );
        await tester.enterText(
          find.byKey(const Key('sync_relay_password_input')),
          'unsaved-secret-pass',
        );
        await tester.ensureVisible(
          find.byKey(const Key('sync_generate_master_key_button')),
        );
        await tester.tap(
          find.byKey(const Key('sync_generate_master_key_button')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('sync_recovery_code_display')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('sync_action_notice')), findsOneWidget);

        // Switch active vault to Vault B -> UI must re-sync and wipe sensitive inputs!
        await tester.runAsync(
          () => syncCtrl.attachFileVault(
            vaultB,
            vaultDisplayName: '个人日记',
            startServices: false,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('个人日记'), findsOneWidget);
        final endpointFieldB = tester.widget<TextField>(
          find.byKey(const Key('sync_relay_endpoint_input')),
        );
        expect(
          endpointFieldB.controller?.text,
          'https://dav.example.test/personal/',
        );
        final pairingFieldB = tester.widget<TextField>(
          find.byKey(const Key('sync_pairing_code_input')),
        );
        final passwordFieldB = tester.widget<TextField>(
          find.byKey(const Key('sync_relay_password_input')),
        );
        expect(pairingFieldB.controller?.text, isEmpty);
        expect(passwordFieldB.controller?.text, isEmpty);
        expect(
          find.byKey(const Key('sync_recovery_code_display')),
          findsNothing,
        );
        expect(find.byKey(const Key('sync_action_notice')), findsNothing);
      },
    );

    test('MobileFilesController resets currentFolder and searchQuery when switching active FileVault', () async {
      final appPaths = BlinkPaths(
        dataRoot: Directory('${rootTemp.path}/mobile_app'),
        defaultVaultDir: Directory('${rootTemp.path}/mobile_vault_a'),
      );
      final vaultBDir = Directory('${rootTemp.path}/mobile_vault_b');

      // Seed subfolder + note in Vault A and distinct note in Vault B.
      final seedA = await FileVault.create(
        FileVaultConfig(
          vaultDir: appPaths.defaultVaultDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      await seedA.writer.writeString('项目/计划.md', '# Vault A 计划\n');
      await seedA.scanAndDerive();
      await seedA.close();

      final seedB = await FileVault.create(
        FileVaultConfig(
          vaultDir: vaultBDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      await seedB.writer.writeString('B根目录笔记.md', '# Vault B 内容\n');
      await seedB.scanAndDerive();
      await seedB.close();

      final lifecycle = DesktopLifecycleController(
        buildInfo: BlinkBuildInfo.normalized(channel: 'blink-dev'),
        paths: appPaths,
        settingsStore: DesktopSettingsStore(file: appPaths.desktopSettingsFile),
        windowAdapter: _FakeWindowAdapter(),
        trayAdapter: _FakeTrayAdapter(),
      );
      await lifecycle.initializeStartup(
        const LaunchOptions(mode: LaunchMode.normal, quiet: true),
      );
      final syncCtrl = BlinkSyncController(
        paths: appPaths,
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: InMemoryBlinkSecretStore(channel: 'blink-dev'),
        lanDiscovery: LanDiscovery(enabled: false),
        isQuiet: true,
        isMobilePlatform: true,
        enableSseWakeup: false,
      );
      final workspace = BlinkWorkspaceController(
        lifecycle: lifecycle,
        filePicker: const NoopBlinkFilePicker(),
        syncController: syncCtrl,
        enableMirrorExporter: false,
      );
      await workspace.initialize();
      final mobileFiles = MobileFilesController(
        workspace: workspace,
        shareAdapter: const NoopMobileShareAdapter(),
      );
      addTearDown(() async {
        mobileFiles.dispose();
        await syncCtrl.stopForShutdown();
        workspace.dispose();
        syncCtrl.dispose();
        lifecycle.dispose();
      });

      // Navigate into subfolder and enter a search query in Vault A.
      mobileFiles.enterFolder('项目');
      mobileFiles.setSearchQuery('计划');
      expect(mobileFiles.currentFolder, '项目');
      expect(mobileFiles.searchQuery, '计划');

      // Switch active vault to Vault B -> folder & search must reset cleanly.
      final switched = await workspace.switchVaultDirectory(vaultBDir.path);
      expect(switched, isTrue);
      expect(mobileFiles.currentFolder, isEmpty);
      expect(mobileFiles.searchQuery, isEmpty);
      expect(
        mobileFiles.entries.any((e) => e.osRelPath == 'B根目录笔记.md'),
        isTrue,
      );
    });

    test('bounded detach timeout isolates late Vault A sync, queued follow-up, and on-demand download from polluting Vault B (P1-2, INV-03/INV-08)', () async {
      final paths = BlinkPaths(
        dataRoot: Directory('${rootTemp.path}/p1_2_app'),
      );
      final secretStore = InMemoryBlinkSecretStore(channel: 'blink-dev');
      final firstCycleEntered = Completer<void>();
      final releaseFirstCycle = Completer<void>();
      final factoryEndpoints = <String>[];

      var onVaultB = false;
      var vaultBOnChangedCalls = 0;
      final syncCtrl = BlinkSyncController(
        paths: paths,
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: secretStore,
        lanDiscovery: LanDiscovery(enabled: false),
        isQuiet: true,
        enableSseWakeup: false,
        detachWaitTimeout: const Duration(milliseconds: 40),
        onVaultDataChanged: () {
          if (onVaultB) {
            vaultBOnChangedCalls++;
          }
        },
        relayStoreFactory: (config, _) {
          factoryEndpoints.add(config.relayEndpoint ?? '');
          return _BlockingRelayObjectStore(
            firstCycleEntered: firstCycleEntered,
            releaseFirstCycle: releaseFirstCycle,
          );
        },
      );
      final vaultA = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory('${rootTemp.path}/p1_2_f2_sync_a'),
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      final vaultB = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory('${rootTemp.path}/p1_2_f2_sync_b'),
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      addTearDown(() async {
        if (!releaseFirstCycle.isCompleted) {
          releaseFirstCycle.complete();
        }
        await syncCtrl.stopForShutdown();
        syncCtrl.dispose();
        if (vaultA.isOpen) {
          await vaultA.close();
        }
        if (vaultB.isOpen) {
          await vaultB.close();
        }
      });

      await syncCtrl.attachFileVault(vaultA, vaultDisplayName: '库 A');
      await syncCtrl.generateAndStoreRelayMasterKey();
      await syncCtrl.saveRelayConfiguration(
        enabled: true,
        protocol: RelayProtocol.webdav,
        endpoint: 'https://dav.example.test/vault-a/',
        username: 'user_a',
        password: 'secret_a',
      );

      // Start a slow sync on Vault A and queue a follow-up cycle while in flight.
      final syncAFuture = syncCtrl.syncNow(manual: true);
      await firstCycleEntered.future;
      final followUpAFuture = syncCtrl.syncNow(manual: true);

      // Switch to Vault B while Vault A's transport is still hung -> bounded wait lets switch proceed.
      onVaultB = true;
      await syncCtrl.attachFileVault(vaultB, vaultDisplayName: '库 B');
      expect(syncCtrl.activeVaultId, vaultB.meta.vaultId);
      expect(syncCtrl.isSyncing, isFalse);
      expect(syncCtrl.uiStatus, BlinkSyncUiStatus.unconfigured);
      expect(syncCtrl.lastErrorCode, isNull);

      // Vault B's syncNow MUST NOT be blocked behind Vault A's hung Future.
      final syncBResult = await syncCtrl
          .syncNow(manual: true)
          .timeout(const Duration(seconds: 2));
      expect(syncBResult, isNull);

      // Release Vault A's hung cycle with an error after Vault B is attached.
      releaseFirstCycle.completeError(
        BlinkException(
          code: BlinkErrorCode.ioError,
          message: 'late-vault-a-failure',
        ),
      );
      await syncAFuture;
      await followUpAFuture;
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Vault B state MUST remain completely unpolluted and follow-up must not have fired.
      expect(syncCtrl.activeVaultId, vaultB.meta.vaultId);
      expect(syncCtrl.isSyncing, isFalse);
      expect(syncCtrl.uiStatus, BlinkSyncUiStatus.unconfigured);
      expect(syncCtrl.lastErrorCode, isNull);
      expect(syncCtrl.lastErrorMessage, isNull);
      expect(vaultBOnChangedCalls, 0);
      expect(factoryEndpoints, <String>['https://dav.example.test/vault-a/']);

      // Also verify format 2 on-demand download generation isolation across detach timeout.
      final f2VaultA = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory('${rootTemp.path}/p1_2_f2_a'),
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      final f2VaultB = await FileVault.create(
        FileVaultConfig(
          vaultDir: Directory('${rootTemp.path}/p1_2_f2_b'),
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      addTearDown(() async {
        if (f2VaultA.isOpen) {
          await f2VaultA.close();
        }
        if (f2VaultB.isOpen) {
          await f2VaultB.close();
        }
      });

      final dlStarted = Completer<void>();
      final dlRelease = Completer<void>();
      final gatedSecrets = _GatedSecretStore(secretStore);
      final f2SyncCtrl = BlinkSyncController(
        paths: BlinkPaths(dataRoot: Directory('${rootTemp.path}/p1_2_f2_app')),
        expectedChannel: BlinkChannel.blinkDev,
        secretStore: gatedSecrets,
        lanDiscovery: LanDiscovery(enabled: false),
        isQuiet: true,
        isMobilePlatform: true,
        enableSseWakeup: false,
        detachWaitTimeout: const Duration(milliseconds: 40),
      );
      addTearDown(() async {
        if (!dlRelease.isCompleted) {
          dlRelease.complete();
        }
        await f2SyncCtrl.stopForShutdown();
        f2SyncCtrl.dispose();
      });

      f2SyncCtrl.settingsStore.saveForVaultSync(
        f2VaultA.meta.vaultId,
        const SyncClientConfig(
          autoSyncEnabled: false,
          directEnabled: true,
          directPeerUrl: 'http://127.0.0.1:1',
        ),
      );
      await gatedSecrets.write(
        BlinkSecretKeys.forVault(
          f2VaultA.meta.vaultId,
          BlinkSecretKeys.directDeviceToken,
        ),
        'token-a',
      );
      await f2SyncCtrl.attachFileVault(
        f2VaultA,
        vaultDisplayName: 'F2 A',
        startServices: false,
      );

      gatedSecrets
        ..readStarted = dlStarted
        ..allowReadCompletion = dlRelease;
      const targetFileId = '01950000-0000-7000-8000-000000000099';
      final downloadFuture = f2SyncCtrl.downloadFileContent(targetFileId);
      await dlStarted.future;

      gatedSecrets
        ..readStarted = null
        ..allowReadCompletion = null;

      // Switch to F2 Vault B while Vault A download is blocked.
      await f2SyncCtrl.attachFileVault(
        f2VaultB,
        vaultDisplayName: 'F2 B',
        startServices: false,
      );
      expect(f2SyncCtrl.activeVaultId, f2VaultB.meta.vaultId);
      expect(f2SyncCtrl.isFileDownloading(targetFileId), isFalse);

      // Release Vault A download to fail -> must NOT pollute Vault B's transfer state.
      dlRelease.completeError(
        const BlinkSecretStoreException('late_error', 'late'),
      );
      await downloadFuture;
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final stateOnB = f2SyncCtrl.fileTransferState(targetFileId);
      expect(stateOnB.hasError, isFalse);
      expect(f2SyncCtrl.isFileDownloading(targetFileId), isFalse);
    });
  });
}
