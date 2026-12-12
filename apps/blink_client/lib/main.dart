import 'dart:async';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/app/standalone_editor_app.dart';
import 'package:blink_client/application/standalone_editor_controller.dart';
import 'package:blink_client/application/sync_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/android/android_platform.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/control_protocol.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/platform/secret_store.dart';
import 'package:blink_client/platform/tray.dart';
import 'package:blink_client/platform/window_adapter.dart';
import 'package:blink_client/platform/windows/control_pipe.dart';
import 'package:blink_client/platform/windows/single_instance.dart';

const MethodChannel _kDesktopShellChannel = MethodChannel(
  'io.github.chialecode.blink/desktop_shell',
);

Future<void> main(List<String> args) async {
  final options = parseLaunchOptions(args);
  final buildInfo = BlinkBuildInfo.fromEnvironment();

  // Standalone local-file Markdown editor (`#112`): branch BEFORE single-
  // instance mutex, control pipe, tray, FileVault, SQLite, sync, or mDNS.
  if (options.standaloneMarkdownMode) {
    await _runStandaloneMarkdownEditor(options: options, buildInfo: buildInfo);
    return;
  }

  SingleInstanceLock? singleInstanceLock;

  // Source builds (empty BLINK_IDENTITY) never claim a mutex or control pipe.
  // Keep Windows single-instance / `--quit-for-update` fast path ahead of
  // Flutter engine binding so secondary helper invocations exit immediately.
  if (Platform.isWindows && !buildInfo.isSourceBuild) {
    final mutexName = buildInfo.mutexName!;
    final pipeName = buildInfo.controlPipeName!;

    if (options.isQuitForUpdate) {
      if (!SingleInstanceLock.isRunning(mutexName)) {
        exit(0);
      }
      final result = await ControlPipeClient.sendCommand(
        pipeName,
        ControlCommand.quitForUpdate,
        retryOnNotFound: true,
      );
      _writeStdoutBestEffort(result.response?.encodeLine());
      exit(result.exitCodeForQuitForUpdate);
    }

    final lock = SingleInstanceLock.acquire(mutexName);
    if (!lock.isPrimary) {
      if (options.isBackground) {
        exit(0);
      }
      final result = await ControlPipeClient.sendCommand(
        pipeName,
        ControlCommand.focus,
        retryOnNotFound: true,
        // Quiet smoke runs never touch foreground APIs (§3.1).
        grantForegroundToServer: !options.quiet,
      );
      _writeStdoutBestEffort(result.response?.encodeLine());
      exit(result.exitCodeForFocus);
    }
    singleInstanceLock = lock;
  } else if (options.isQuitForUpdate) {
    // Source builds or non-Windows runs have no installed single instance.
    exit(0);
  }

  WidgetsFlutterBinding.ensureInitialized();

  final BlinkPaths paths;
  if (Platform.isAndroid) {
    final androidDirs = await const AndroidPlatformBridge().getStorageDirs();
    paths = BlinkPaths.resolve(
      buildInfo,
      isAndroid: true,
      androidFilesDir: androidDirs.filesDir,
      androidCacheDir: androidDirs.cacheDir,
      androidNoBackupFilesDir: androidDirs.noBackupFilesDir,
    );
  } else {
    paths = BlinkPaths.resolve(buildInfo);
  }

  ControlPipeServer? pipeServer;
  BlinkWorkspaceController? workspaceController;
  final settingsStore = DesktopSettingsStore(file: paths.desktopSettingsFile);
  final windowAdapter = NativeDesktopWindowAdapter();
  final trayAdapter = NativeDesktopTrayAdapter();

  final controller = DesktopLifecycleController(
    buildInfo: buildInfo,
    paths: paths,
    settingsStore: settingsStore,
    windowAdapter: windowAdapter,
    trayAdapter: trayAdapter,
    isBusy: () async =>
        workspaceController?.isCriticalOperationRunning ?? false,
    onStopSyncBeforeShutdown: () async {
      await workspaceController?.sync.stopForShutdown();
    },
    onFlushBeforeShutdown: () async {
      await workspaceController?.flushAndCloseForShutdown();
    },
    deferredExitDelay: const Duration(milliseconds: 80),
    onBeforeExit: () async {
      try {
        await pipeServer?.stop();
      } finally {
        pipeServer = null;
        singleInstanceLock?.release();
        singleInstanceLock = null;
      }
    },
    exitProcess: exit,
  );

  if (Platform.isWindows) {
    _kDesktopShellChannel.setMethodCallHandler((call) async {
      if (call.method == 'onTaskbarCreated') {
        await controller.handleTaskbarCreated();
      }
    });
  }

  await controller.initializeStartup(options);

  final expectedChannel = buildInfo.isProductionChannel
      ? BlinkChannel.blink
      : BlinkChannel.blinkDev;
  final secretStore = createDefaultBlinkSecretStore(
    paths: paths,
    channel: expectedChannel,
    quietOverride: options.quiet,
  );
  final syncController = BlinkSyncController(
    paths: paths,
    expectedChannel: expectedChannel,
    secretStore: secretStore,
    lanDiscovery: LanDiscovery(enabled: !options.quiet),
    isQuiet: options.quiet,
    onVaultDataChanged: () => unawaited(workspaceController?.refreshAll()),
  );

  workspaceController = BlinkWorkspaceController(
    lifecycle: controller,
    filePicker: createDefaultBlinkFilePicker(quietOverride: options.quiet),
    shellLauncher: createDefaultOsShellLauncher(quietOverride: options.quiet),
    syncController: syncController,
  );
  await workspaceController.initialize();

  if (Platform.isWindows && !buildInfo.isSourceBuild) {
    final pipeName = buildInfo.controlPipeName!;
    try {
      pipeServer = await ControlPipeServer.start(
        pipeName: pipeName,
        onCommand: controller.handleControlCommand,
      );
    } catch (_) {
      await workspaceController.flushAndCloseForShutdown();
      await trayAdapter.destroy();
      if (!options.quiet) {
        await windowAdapter.destroy();
      }
      singleInstanceLock?.release();
      exit(1);
    }
  }

  runApp(
    BlinkApp(controller: controller, workspaceController: workspaceController),
  );
}

Future<void> _runStandaloneMarkdownEditor({
  required LaunchOptions options,
  required BlinkBuildInfo buildInfo,
}) async {
  WidgetsFlutterBinding.ensureInitialized();

  // Resolves pure directory paths without creating <vaultDir> or touching
  // <Documents>; standalone mode only writes inside <appRoot>/standalone/.
  final paths = BlinkPaths.resolve(buildInfo);
  final windowAdapter = NativeDesktopWindowAdapter();
  final controller = StandaloneEditorController(
    buildInfo: buildInfo,
    paths: paths,
    isQuiet: options.quiet,
    windowAdapter: windowAdapter,
    filePicker: createDefaultBlinkFilePicker(quietOverride: options.quiet),
    shellLauncher: createDefaultOsShellLauncher(quietOverride: options.quiet),
    exitProcess: exit,
  );
  await controller.initialize(initialFilePath: options.standaloneMarkdownPath);

  runApp(StandaloneEditorApp(controller: controller));
}

void _writeStdoutBestEffort(String? line) {
  if (line == null || line.isEmpty) {
    return;
  }
  try {
    stdout.write(line);
  } catch (_) {
    // GUI-subsystem Windows executables may have no attached stdout handle.
  }
}
