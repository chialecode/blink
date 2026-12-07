import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/sync_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/platform/secret_store.dart';

class _NoopWindowAdapter implements DesktopWindowAdapter {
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

class _NoopTrayAdapter implements DesktopTrayAdapter {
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

class _Harness {
  _Harness({
    required this.tempRoot,
    required this.paths,
    required this.secretStore,
    required this.lifecycle,
    required this.sync,
    required this.workspace,
  });

  final Directory tempRoot;
  final BlinkPaths paths;
  final InMemoryBlinkSecretStore secretStore;
  final DesktopLifecycleController lifecycle;
  final BlinkSyncController sync;
  final BlinkWorkspaceController workspace;

  static Future<_Harness> create({
    BlinkPaths? pathsOverride,
    DesktopSettings? preExistingSettings,
    bool autoInitialize = true,
    bool isMobilePlatform = false,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_mv_ws_');
    final dataRoot = Directory(pathJoin(tempRoot.path, 'app_data'))
      ..createSync(recursive: true);
    final paths = pathsOverride ?? BlinkPaths(dataRoot: dataRoot);
    final settingsStore = DesktopSettingsStore(file: paths.desktopSettingsFile);
    if (preExistingSettings != null) {
      settingsStore.saveSync(preExistingSettings);
    }

    final lifecycle = DesktopLifecycleController(
      buildInfo: BlinkBuildInfo.normalized(channel: 'blink-dev'),
      paths: paths,
      settingsStore: settingsStore,
      windowAdapter: _NoopWindowAdapter(),
      trayAdapter: _NoopTrayAdapter(),
    );
    await lifecycle.initializeStartup(
      const LaunchOptions(mode: LaunchMode.normal, quiet: true),
    );

    final secretStore = InMemoryBlinkSecretStore(channel: 'blink-dev');
    final sync = BlinkSyncController(
      paths: paths,
      expectedChannel: BlinkChannel.blinkDev,
      secretStore: secretStore,
      lanDiscovery: LanDiscovery(enabled: false),
      isQuiet: true,
      isMobilePlatform: isMobilePlatform,
      enableSseWakeup: false,
    );

    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: const NoopBlinkFilePicker(),
      shellLauncher: RecordingOsShellLauncher(),
      syncController: sync,
      isMobilePlatformOverride: isMobilePlatform,
    );
    if (autoInitialize) {
      await workspace.initialize();
    }

    return _Harness(
      tempRoot: tempRoot,
      paths: paths,
      secretStore: secretStore,
      lifecycle: lifecycle,
      sync: sync,
      workspace: workspace,
    );
  }

  Future<void> dispose() async {
    await workspace.flushAndCloseForShutdown();
    workspace.dispose();
    sync.dispose();
    lifecycle.dispose();
    try {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    } catch (_) {}
  }
}

void main() {
  group(
    'Multi-vault registry seeding, startup priority & Android recovery',
    () {
      test('seeds default vault on first run keeping customVaultPath null and syncing vaultId', () async {
        final h = await _Harness.create();
        addTearDown(h.dispose);

        expect(h.workspace.hasOpenVault, isTrue);
        expect(h.workspace.registeredVaults, hasLength(1));

        final entry = h.workspace.registeredVaults.single;
        expect(
          h.paths.isSameCanonicalPath(entry.path, h.paths.defaultVaultDir.path),
          isTrue,
        );
        expect(entry.displayName, pathBasename(h.paths.defaultVaultDir.path));
        expect(entry.vaultId, h.workspace.fileVault!.meta.vaultId);
        expect(h.workspace.activeRegisteredVault?.id, entry.id);
        expect(h.workspace.defaultRegisteredVault?.id, entry.id);
        expect(h.workspace.activeVaultDisplayName, entry.displayName);
        expect(h.sync.activeVaultId, h.workspace.fileVault!.meta.vaultId);
        expect(h.sync.activeVaultDisplayName, entry.displayName);
        expect(h.lifecycle.settings.customVaultPath, isNull);
      });

      test('migrates legacy customVaultPath by seeding default + custom (active & default)', () async {
        final tempRoot = Directory.systemTemp.createTempSync(
          'blink_mv_legacy_',
        );
        addTearDown(() {
          try {
            tempRoot.deleteSync(recursive: true);
          } catch (_) {}
        });
        final dataRoot = Directory(pathJoin(tempRoot.path, 'app'))
          ..createSync(recursive: true);
        final legacyCustomDir = Directory(pathJoin(tempRoot.path, '工作库'))
          ..createSync(recursive: true);
        final paths = BlinkPaths(dataRoot: dataRoot);

        final h = await _Harness.create(
          pathsOverride: paths,
          preExistingSettings: DesktopSettings(
            customVaultPath: legacyCustomDir.path,
          ),
        );
        addTearDown(h.dispose);

        expect(h.workspace.registeredVaults, hasLength(2));
        expect(
          h.paths.isSameCanonicalPath(
            h.workspace.fileVault!.layout.root.path,
            legacyCustomDir.path,
          ),
          isTrue,
        );
        expect(h.workspace.activeRegisteredVault?.displayName, '工作库');
        expect(
          h.workspace.defaultRegisteredVault?.id,
          h.workspace.activeRegisteredVault?.id,
        );
        expect(h.lifecycle.settings.customVaultPath, legacyCustomDir.path);
      });

      test('respects startup priority: BLINK_VAULT_DIR > activeVaultId > defaultVaultId > customVaultPath > defaultVaultDir', () async {
        final tempRoot = Directory.systemTemp.createTempSync('blink_mv_prio_');
        addTearDown(() {
          try {
            tempRoot.deleteSync(recursive: true);
          } catch (_) {}
        });
        final dataRoot = Directory(pathJoin(tempRoot.path, 'app'))
          ..createSync(recursive: true);
        final dirA = Directory(pathJoin(tempRoot.path, 'vaultA'))
          ..createSync(recursive: true);
        final dirB = Directory(pathJoin(tempRoot.path, 'vaultB'))
          ..createSync(recursive: true);
        final overrideDir = Directory(pathJoin(tempRoot.path, 'overrideVault'))
          ..createSync(recursive: true);
        final now = DateTime.now().toUtc();

        // 1. activeVaultId beats defaultVaultId.
        final paths1 = BlinkPaths(dataRoot: dataRoot);
        final h1 = await _Harness.create(
          pathsOverride: paths1,
          preExistingSettings: DesktopSettings(
            registeredVaults: <RegisteredVaultEntry>[
              RegisteredVaultEntry(
                id: 'v-a',
                path: dirA.path,
                displayName: 'Vault A',
                createdAtUtc: now,
              ),
              RegisteredVaultEntry(
                id: 'v-b',
                path: dirB.path,
                displayName: 'Vault B',
                createdAtUtc: now,
              ),
            ],
            activeVaultId: 'v-b',
            defaultVaultId: 'v-a',
          ),
        );
        expect(
          paths1.isSameCanonicalPath(
            h1.workspace.fileVault!.layout.root.path,
            dirB.path,
          ),
          isTrue,
        );
        await h1.dispose();

        // 2. BLINK_VAULT_DIR override beats activeVaultId & locks switching.
        final dataRoot2 = Directory(pathJoin(tempRoot.path, 'app2'))
          ..createSync(recursive: true);
        final paths2 = BlinkPaths(
          dataRoot: dataRoot2,
          vaultDirOverride: overrideDir,
        );
        final h2 = await _Harness.create(
          pathsOverride: paths2,
          preExistingSettings: DesktopSettings(
            registeredVaults: <RegisteredVaultEntry>[
              RegisteredVaultEntry(
                id: 'v-a',
                path: dirA.path,
                displayName: 'Vault A',
                createdAtUtc: now,
              ),
              RegisteredVaultEntry(
                id: 'v-b',
                path: dirB.path,
                displayName: 'Vault B',
                createdAtUtc: now,
              ),
            ],
            activeVaultId: 'v-b',
            defaultVaultId: 'v-a',
          ),
        );
        addTearDown(h2.dispose);

        expect(h2.workspace.isVaultSwitchingLocked, isTrue);
        expect(h2.workspace.vaultSwitchLockReason, isNotNull);
        expect(
          paths2.isSameCanonicalPath(
            h2.workspace.fileVault!.layout.root.path,
            overrideDir.path,
          ),
          isTrue,
        );
        expect(await h2.workspace.switchToRegisteredVault('v-a'), isFalse);
        expect(await h2.workspace.setDefaultRegisteredVault('v-b'), isFalse);
        expect(await h2.workspace.resetToDefaultVault(), isFalse);
      });

      test('refuses raw format_version 1 vault.json on initialize with zero disk writes (DEC-040)', () async {
        final tempRoot = Directory.systemTemp.createTempSync('blink_mv_f1ref_');
        addTearDown(() {
          try {
            tempRoot.deleteSync(recursive: true);
          } catch (_) {}
        });
        final dataRoot = Directory(pathJoin(tempRoot.path, 'data'))
          ..createSync(recursive: true);
        final paths = BlinkPaths(dataRoot: dataRoot);
        paths.defaultVaultDir.createSync(recursive: true);
        const rawLegacyJson =
            '{"format_version":1,"schema_version":2,'
            '"vault_id":"01950000-0000-7000-8000-000000000041",'
            '"channel":"blink-dev","created_at_utc":"2026-11-22T00:00:00Z"}\n';
        final vaultJsonFile = File(
          pathJoin(
            paths.defaultVaultDir.path,
            FileVaultLayout.vaultJsonFileName,
          ),
        )..writeAsStringSync(rawLegacyJson);

        final h = await _Harness.create(pathsOverride: paths);
        addTearDown(h.dispose);

        expect(h.workspace.hasOpenVault, isFalse);
        expect(h.workspace.vaultErrorCode, BlinkErrorCode.protocolMismatch);
        expect(
          h.workspace.vaultErrorMessage,
          contains('当前数据文件夹为不再支持的旧版格式，未做任何改动'),
        );
        // Strictly zero writes or modifications inside the legacy directory.
        final entries = paths.defaultVaultDir
            .listSync(recursive: true, followLinks: false)
            .map((e) => e.path)
            .toList();
        expect(entries, <String>[vaultJsonFile.path]);
        expect(vaultJsonFile.readAsStringSync(), rawLegacyJson);
      });
    },
  );

  group('Registry CRUD, Android co-rooted managed vaults & guardrails', () {
    test('registerExistingVault indexes unbuilt F2 vault, refuses legacy format 1 with zero writes, and initializes plain folder', () async {
      final h = await _Harness.create();
      addTearDown(h.dispose);

      // 1. Existing format 2 folder with vault.json + note, NO `.blink/db/blink.db`.
      final portableDir = Directory(pathJoin(h.tempRoot.path, 'portable_f2'))
        ..createSync(recursive: true);
      final seedVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: portableDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      await seedVault.writer.writeString(
        'inbox.md',
        '# 收件箱\n- [ ] 来自未建库目录的待办\n',
      );
      final portableVaultId = seedVault.meta.vaultId;
      await seedVault.close();
      // Delete `.blink` internal directory to simulate a copied portable folder without DB.
      Directory(pathJoin(portableDir.path, '.blink'))
          .deleteSync(recursive: true);
      expect(
        File(pathJoin(portableDir.path, '.blink/db/blink.db')).existsSync(),
        isFalse,
      );

      final addedPortable = await h.workspace.registerExistingVault(
        path: portableDir.path,
        displayName: '便携学习库',
        switchImmediately: false,
      );
      expect(addedPortable, isNotNull);
      expect(addedPortable!.vaultId, portableVaultId);
      // One-shot scanAndDerive must have built `.blink/db/blink.db` & populated global tasks.
      expect(
        File(pathJoin(portableDir.path, '.blink/db/blink.db')).existsSync(),
        isTrue,
      );
      expect(
        h.workspace.globalTasks.allTasks.any(
          (t) => t.title == '来自未建库目录的待办' && t.vaultDisplayName == '便携学习库',
        ),
        isTrue,
      );

      // 2. Raw format_version 1 vault.json is refused on both registration and direct switch with ZERO writes.
      final f1Dir = Directory(pathJoin(h.tempRoot.path, 'legacy_f1'))
        ..createSync(recursive: true);
      const rawF1Json =
          '{"format_version":1,"schema_version":2,'
          '"vault_id":"01950000-0000-7000-8000-000000000042",'
          '"channel":"blink-dev","created_at_utc":"2026-11-22T00:00:00Z"}\n';
      final f1VaultJson = File(
        pathJoin(f1Dir.path, FileVaultLayout.vaultJsonFileName),
      )..writeAsStringSync(rawF1Json);
      final activeBeforeRefusal = h.workspace.activeRegisteredVault?.id;

      final addedF1 = await h.workspace.registerExistingVault(
        path: f1Dir.path,
        displayName: '旧格式归档库',
        switchImmediately: false,
      );
      expect(addedF1, isNull);
      expect(h.workspace.vaultErrorCode, BlinkErrorCode.protocolMismatch);
      expect(
        h.workspace.vaultErrorMessage,
        contains('当前数据文件夹为不再支持的旧版格式，未做任何改动'),
      );

      final switchedF1 = await h.workspace.switchVaultDirectory(f1Dir.path);
      expect(switchedF1, isFalse);
      expect(h.workspace.vaultErrorCode, BlinkErrorCode.protocolMismatch);
      expect(
        h.workspace.vaultErrorMessage,
        contains('当前数据文件夹为不再支持的旧版格式，未做任何改动'),
      );
      expect(h.workspace.activeRegisteredVault?.id, activeBeforeRefusal);
      expect(h.workspace.hasOpenVault, isTrue);
      // Zero disk mutation on the refused legacy directory.
      final f1Entries = f1Dir
          .listSync(recursive: true, followLinks: false)
          .map((e) => e.path)
          .toList();
      expect(f1Entries, <String>[f1VaultJson.path]);
      expect(f1VaultJson.readAsStringSync(), rawF1Json);

      // 3. Plain folder initialized automatically (`allowInitializePlainFolder`).
      final plainDir = Directory(pathJoin(h.tempRoot.path, 'plain_notes'))
        ..createSync(recursive: true);
      File(pathJoin(plainDir.path, 'todo.md'))
          .writeAsStringSync('# 普通文件夹\n- [ ] 普通目录里的待办\n');
      final addedPlain = await h.workspace.registerExistingVault(
        path: plainDir.path,
        displayName: '普通笔记目录',
        switchImmediately: false,
      );
      expect(addedPlain, isNotNull);
      expect(addedPlain!.vaultId, isNotNull);
      expect(
        h.workspace.globalTasks.allTasks.any((t) => t.title == '普通目录里的待办'),
        isTrue,
      );
    });

    test('createManagedVault places Android co-rooted secondary vaults in sibling blink-dev-vaults without nesting', () async {
      final tempRoot = Directory.systemTemp.createTempSync('blink_mv_android_');
      addTearDown(() {
        try {
          tempRoot.deleteSync(recursive: true);
        } catch (_) {}
      });
      final androidFiles = Directory(pathJoin(tempRoot.path, 'files'))
        ..createSync(recursive: true);
      final androidNoBackup = Directory(pathJoin(tempRoot.path, 'no_backup'))
        ..createSync(recursive: true);

      final paths = BlinkPaths.resolve(
        BlinkBuildInfo.normalized(channel: 'blink-dev'),
        isAndroid: true,
        androidFilesDir: androidFiles.path,
        androidNoBackupFilesDir: androidNoBackup.path,
        environment: const <String, String>{},
      );
      expect(paths.isAndroidCoRooted, isTrue);

      final h = await _Harness.create(
        pathsOverride: paths,
        isMobilePlatform: true,
      );
      addTearDown(h.dispose);

      final settingsPathBefore = paths.settingsDir.path;
      final created1 = await h.workspace.createManagedVault(
        displayName: '工作与项目',
        switchImmediately: true,
      );
      expect(created1, isNotNull);
      expect(created1!.displayName, '工作与项目');
      // Must sit inside `<files>/blink-dev-vaults/`, NOT inside `<files>/blink-dev/`.
      expect(
        VaultDirectoryValidator.compareDirectoryPaths(
          created1.path,
          paths.defaultVaultDir.path,
        ),
        VaultPathOverlapKind.none,
      );
      expect(
        VaultDirectoryValidator.compareDirectoryPaths(
          created1.path,
          paths.managedVaultsRootDir.path,
        ),
        VaultPathOverlapKind.insideExisting,
      );
      expect(paths.settingsDir.path, settingsPathBefore);

      // Creating another managed vault with the exact same name deduplicates cleanly.
      final created2 = await h.workspace.createManagedVault(
        displayName: '工作与项目',
        switchImmediately: false,
      );
      expect(created2, isNotNull);
      expect(created2!.path, isNot(created1.path));

      // Opposite-channel sibling dir (`<files>/blink-vaults`) is forbidden (`INV-06`).
      final oppositeSibling = pathJoin(androidFiles.path, 'blink-vaults/sub');
      final rejected = await h.workspace.createAndRegisterVault(
        path: oppositeSibling,
        displayName: '越界库',
        switchImmediately: false,
      );
      expect(rejected, isNull);
      expect(h.workspace.vaultErrorCode, BlinkErrorCode.channelMismatch);
    });

    test('rename, setDefault, and removeRegisteredVault (never deletes disk/secrets, blocks last, switches away from active or aborts on switch failure)', () async {
      final h = await _Harness.create();
      addTearDown(h.dispose);

      final defaultEntry = h.workspace.registeredVaults.single;
      // Cannot remove last remaining vault.
      expect(await h.workspace.removeRegisteredVault(defaultEntry.id), isFalse);
      expect(h.workspace.registeredVaults, hasLength(1));

      // Create second vault & add a file + secret on it.
      final secondDir = Directory(pathJoin(h.tempRoot.path, 'second_vault'));
      final secondEntry = await h.workspace.createAndRegisterVault(
        path: secondDir.path,
        displayName: '副库',
        switchImmediately: true,
      );
      expect(secondEntry, isNotNull);
      final written = await h.workspace.fileVault!.writer.writeString(
        'important.md',
        '# 重要原文\n- [ ] 副库任务\n',
      );
      await h.workspace.fileVault!.derivations.deriveFile(written.fileId!);
      await h.workspace.fileWorkspace.refreshAll();
      final secretKey = BlinkSecretKeys.forVault(
        secondEntry!.vaultId!,
        BlinkSecretKeys.directDeviceToken,
      );
      await h.secretStore.write(secretKey, 'keep-my-secret-token');

      // Rename updates registry, sync display name, and globalTasks without moving folder.
      expect(
        await h.workspace.renameRegisteredVault(secondEntry.id, '   '),
        isFalse,
      );
      expect(
        await h.workspace.renameRegisteredVault(secondEntry.id, '研究笔记库'),
        isTrue,
      );
      expect(h.workspace.activeVaultDisplayName, '研究笔记库');
      expect(h.sync.activeVaultDisplayName, '研究笔记库');
      expect(
        h.workspace.globalTasks.allTasks.any(
          (t) => t.vaultDisplayName == '研究笔记库',
        ),
        isTrue,
      );
      expect(secondDir.existsSync(), isTrue);

      // Set default vault.
      expect(
        await h.workspace.setDefaultRegisteredVault(secondEntry.id),
        isTrue,
      );
      expect(h.workspace.defaultRegisteredVault?.id, secondEntry.id);

      // Remove active vault when fallback vault is missing -> MUST ABORT removal!
      // First set default back to defaultEntry, then simulate defaultEntry missing on disk.
      expect(
        await h.workspace.setDefaultRegisteredVault(defaultEntry.id),
        isTrue,
      );
      final brokenBackupDir = Directory(
        pathJoin(h.tempRoot.path, 'default_moved_away'),
      );
      Directory(defaultEntry.path).renameSync(brokenBackupDir.path);
      expect(await h.workspace.removeRegisteredVault(secondEntry.id), isFalse);
      expect(h.workspace.registeredVaults, hasLength(2));
      expect(h.workspace.activeRegisteredVault?.id, secondEntry.id);
      expect(h.workspace.hasOpenVault, isTrue);

      // Restore default vault directory -> removing active vault now switches to default FIRST and succeeds.
      brokenBackupDir.renameSync(defaultEntry.path);
      expect(await h.workspace.removeRegisteredVault(secondEntry.id), isTrue);
      expect(h.workspace.registeredVaults, hasLength(1));
      expect(h.workspace.activeRegisteredVault?.id, defaultEntry.id);
      expect(h.lifecycle.settings.customVaultPath, isNull);

      // Disk files AND OS SecretStore keys for removed vault MUST remain untouched!
      expect(
        File(pathJoin(secondDir.path, 'important.md')).existsSync(),
        isTrue,
      );
      expect(await h.secretStore.read(secretKey), 'keep-my-secret-token');
    });

    test('rejects duplicate, nested ancestor/descendant, and channel-mismatch vaults', () async {
      final h = await _Harness.create();
      addTearDown(h.dispose);

      final defaultPath = h.paths.defaultVaultDir.path;

      // 1. Duplicate path rejected.
      expect(
        await h.workspace.registerExistingVault(path: defaultPath),
        isNull,
      );

      // 2. Inside registered vault rejected.
      final insideDefault = Directory(pathJoin(defaultPath, 'sub_vault'))
        ..createSync(recursive: true);
      expect(
        await h.workspace.createAndRegisterVault(path: insideDefault.path),
        isNull,
      );

      // 3. Parent containing registered vault rejected.
      expect(
        await h.workspace.createAndRegisterVault(
          path: h.paths.defaultVaultDir.parent.path,
        ),
        isNull,
      );

      // 4. Unregistered directory containing a descendant vault rejected.
      final wrapperDir = Directory(pathJoin(h.tempRoot.path, 'wrapper'))
        ..createSync(recursive: true);
      final nestedChild = Directory(pathJoin(wrapperDir.path, 'nested_child'));
      final childVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: nestedChild,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      await childVault.close();
      expect(
        await h.workspace.createAndRegisterVault(path: wrapperDir.path),
        isNull,
      );

      // 5. Production-channel vault rejected in blink-dev client (`INV-06`).
      final prodDir = Directory(pathJoin(h.tempRoot.path, 'prod_vault'));
      final prodVault = await FileVault.create(
        FileVaultConfig(vaultDir: prodDir, expectedChannel: BlinkChannel.blink),
      );
      await prodVault.close();
      expect(
        await h.workspace.registerExistingVault(path: prodDir.path),
        isNull,
      );
      expect(h.workspace.vaultErrorCode, BlinkErrorCode.channelMismatch);
      expect(h.workspace.vaultErrorMessage, contains('channel_mismatch'));
    });
  });

  group('Safe vault switch lifecycle & real per-vault sync/secret isolation', () {
    test('flushes drafts BEFORE switch, preserves old vault on failed switch, and isolates sync & secrets per vault', () async {
      final h = await _Harness.create();
      addTearDown(h.dispose);

      final vaultAEntry = h.workspace.activeRegisteredVault!;
      final vaultAId = h.workspace.fileVault!.meta.vaultId;
      final vaultBDir = Directory(pathJoin(h.tempRoot.path, 'vault_b'));
      final vaultBEntry = await h.workspace.createAndRegisterVault(
        path: vaultBDir.path,
        displayName: 'Vault B',
        switchImmediately: false,
      );
      expect(vaultBEntry, isNotNull);

      // Configure relay sync + master key on Vault A.
      await h.sync.generateAndStoreRelayMasterKey();
      await h.sync.saveRelayConfiguration(
        enabled: true,
        protocol: RelayProtocol.webdav,
        endpoint: 'https://dav.example.test/vault-a',
        username: 'alice',
        password: 'secret-password-a',
      );
      expect(h.sync.config.relayEnabled, isTrue);
      expect(h.sync.hasRelayMasterKey, isTrue);
      expect(h.sync.isSyncEnabledForVault(vaultAId), isTrue);
      expect(h.sync.isSyncEnabledForVault(vaultBEntry!.vaultId), isFalse);

      // Register draft flush hook verifying Vault A is STILL open when hook fires.
      String? flushedIntoVaultId;
      Future<void> flushHook() async {
        final current = h.workspace.fileVault;
        flushedIntoVaultId = current?.meta.vaultId;
        if (current != null && current.isOpen) {
          await current.writer.writeString('draft_saved.md', '# 切库前自动刷盘的草稿\n');
        }
      }

      h.workspace.addDraftFlushHook(flushHook);
      addTearDown(() => h.workspace.removeDraftFlushHook(flushHook));

      // Attempt failed switch to a production-channel vault -> MUST keep Vault A open!
      final prodDir = Directory(pathJoin(h.tempRoot.path, 'wrong_channel'));
      final prodVault = await FileVault.create(
        FileVaultConfig(vaultDir: prodDir, expectedChannel: BlinkChannel.blink),
      );
      await prodVault.close();

      final failedSwitch = await h.workspace.switchVaultDirectory(prodDir.path);
      expect(failedSwitch, isFalse);
      expect(h.workspace.vaultErrorCode, BlinkErrorCode.channelMismatch);
      expect(h.workspace.fileVault?.isOpen, isTrue);
      expect(h.workspace.fileVault?.meta.vaultId, vaultAId);
      // Draft was still safely flushed to Vault A!
      expect(flushedIntoVaultId, vaultAId);
      expect(
        File(pathJoin(vaultAEntry.path, 'draft_saved.md')).existsSync(),
        isTrue,
      );

      // Now perform real switch to Vault B.
      flushedIntoVaultId = null;
      final switchedToB = await h.workspace.switchToRegisteredVault(
        vaultBEntry.id,
      );
      expect(switchedToB, isTrue);
      expect(flushedIntoVaultId, vaultAId);
      expect(h.workspace.fileVault?.meta.vaultId, vaultBEntry.vaultId);
      expect(h.workspace.activeVaultDisplayName, 'Vault B');
      expect(h.lifecycle.settings.customVaultPath, vaultBEntry.path);

      // Vault B MUST have completely isolated sync config & secrets (zero Vault A leak!).
      expect(h.sync.activeVaultId, vaultBEntry.vaultId);
      expect(h.sync.activeVaultDisplayName, 'Vault B');
      expect(h.sync.config.relayEnabled, isFalse);
      expect(h.sync.config.relayEndpoint, isNull);
      expect(h.sync.hasRelayMasterKey, isFalse);
      expect(h.sync.hasWebDavCredentials, isFalse);
      expect(
        File(pathJoin(vaultBEntry.path, 'draft_saved.md')).existsSync(),
        isFalse,
      );

      // Switch back to Vault A via legacy resetVaultToDefault -> customVaultPath == null & Vault A sync restored!
      final resetOk = await h.workspace.resetVaultToDefault();
      expect(resetOk, isTrue);
      expect(h.workspace.fileVault?.meta.vaultId, vaultAId);
      expect(h.lifecycle.settings.customVaultPath, isNull);
      expect(h.sync.activeVaultId, vaultAId);
      expect(h.sync.config.relayEnabled, isTrue);
      expect(h.sync.config.relayEndpoint, 'https://dav.example.test/vault-a');
      expect(h.sync.hasRelayMasterKey, isTrue);
      expect(h.sync.hasWebDavCredentials, isTrue);
    });

    test('draft flush failure aborts vault switch and cross-vault jump without detaching active vault (P1-3, INV-01/INV-07)', () async {
      final h = await _Harness.create();
      addTearDown(h.dispose);

      final vaultAEntry = h.workspace.activeRegisteredVault!;
      final vaultAId = h.workspace.fileVault!.meta.vaultId;

      final vaultBDir = Directory(pathJoin(h.tempRoot.path, 'flush_guard_b'));
      final seedB = await FileVault.create(
        FileVaultConfig(
          vaultDir: vaultBDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      final writtenB = await seedB.writer.writeString(
        'todo_b.md',
        '# 库 B\n- [ ] 待跳转的库B任务\n',
      );
      await seedB.derivations.deriveFile(writtenB.fileId!);
      await seedB.close();

      final vaultBEntry = await h.workspace.registerExistingVault(
        path: vaultBDir.path,
        displayName: 'Vault B',
        switchImmediately: false,
      );
      expect(vaultBEntry, isNotNull);
      final taskInB = h.workspace.globalTasks.allTasks.firstWhere(
        (t) => t.title == '待跳转的库B任务',
      );

      Future<void> failingFlush() async {
        throw BlinkException(code: BlinkErrorCode.ioError, message: '磁盘空间不足');
      }

      h.workspace.addDraftFlushHook(failingFlush);
      final epochBefore = h.workspace.vaultSwitchEpoch;

      // 1. switchToRegisteredVault MUST abort and keep Vault A intact.
      final switched = await h.workspace.switchToRegisteredVault(
        vaultBEntry!.id,
      );
      expect(switched, isFalse);
      expect(h.workspace.fileVault?.isOpen, isTrue);
      expect(h.workspace.fileVault?.meta.vaultId, vaultAId);
      expect(h.workspace.activeRegisteredVault?.id, vaultAEntry.id);
      expect(h.workspace.vaultSwitchEpoch, epochBefore);
      expect(h.workspace.vaultErrorMessage, contains('磁盘空间不足'));

      // 2. jumpToTaskSource MUST abort without switching vault or destination.
      h.workspace.setDestination(BlinkNavDestination.tasks);
      final jumpRes = await h.workspace.jumpToTaskSource(taskInB);
      expect(jumpRes.success, isFalse);
      expect(jumpRes.errorMessage, contains('磁盘空间不足'));
      expect(h.workspace.fileVault?.meta.vaultId, vaultAId);
      expect(h.workspace.destination, BlinkNavDestination.tasks);

      // 3. Once flush succeeds, switch proceeds normally.
      h.workspace.removeDraftFlushHook(failingFlush);
      final switchedAfterFix = await h.workspace.switchToRegisteredVault(
        vaultBEntry.id,
      );
      expect(switchedAfterFix, isTrue);
      expect(h.workspace.fileVault?.meta.vaultId, vaultBEntry.vaultId);
    });
  });
}
