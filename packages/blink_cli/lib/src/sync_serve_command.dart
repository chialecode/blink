import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;

/// Runtime options for [BlinkSyncServeRunner].
final class BlinkSyncServeConfig {
  const BlinkSyncServeConfig({
    required this.vaultDir,
    required this.channel,
    this.host = '127.0.0.1',
    this.port = 8765,
    this.deviceName,
    this.enableMdns = true,
    this.issueInitialPairCode = false,
    this.syncConfig = const FileSyncConfig(),
  });

  final Directory vaultDir;
  final BlinkChannel channel;
  final String host;
  final int port;
  final String? deviceName;
  final bool enableMdns;
  final bool issueInitialPairCode;
  final FileSyncConfig syncConfig;
}

/// Active headless sync server handle exposing bound URI, initial pairing code,
/// and clean shutdown (`INV-07`).
final class BlinkSyncServeHandle {
  BlinkSyncServeHandle._({
    required this.vault,
    required this.syncEngine,
    required this.server,
    required this.discovery,
    this.initialPairingCode,
  });

  final FileVault vault;
  final FileSyncEngine syncEngine;
  final FileDirectShelfServer server;
  final LanDiscovery discovery;
  final PairingCodeInfo? initialPairingCode;

  Uri get baseUri => server.baseUri;

  int get port => server.port;

  Future<void> stop() async {
    try {
      await discovery.dispose();
    } finally {
      try {
        await server.stop();
      } finally {
        try {
          await syncEngine.dispose();
        } finally {
          await vault.close();
        }
      }
    }
  }
}

/// Embeddable runner backing `blink sync serve` (and quiet loopback tests).
final class BlinkSyncServeRunner {
  static Future<BlinkSyncServeHandle> start(
    BlinkSyncServeConfig config, {
    LanDiscoveryAdapter? discoveryAdapter,
    Map<String, String>? environment,
  }) async {
    final vault = await _openFormat2Vault(
      vaultDir: config.vaultDir,
      expectedChannel: config.channel,
      deviceName: config.deviceName,
      allowCreate: true,
    );
    FileSyncEngine? syncEngine;
    FileDirectShelfServer? server;
    LanDiscovery? discovery;
    try {
      syncEngine = FileSyncEngine(vault: vault, config: config.syncConfig);
      await vault.scanAndDerive();
      await syncEngine.captureLocalChanges(opOrigin: 'external');

      server = FileDirectShelfServer(
        engine: syncEngine,
        deviceName: config.deviceName,
      );
      await server.start(host: config.host, port: config.port);

      final initialPair = config.issueInitialPairCode
          ? server.createPairingCode()
          : null;

      discovery = LanDiscovery(
        adapter: discoveryAdapter,
        enabled: config.enableMdns,
        environment: environment,
      );
      if (config.enableMdns) {
        final instanceName =
            'blink-${config.channel.wireValue}-${_shortIdPrefix(vault.deviceId)}';
        await discovery.startAdvertising(
          LanPeerAnnouncement(
            instanceName: instanceName,
            channel: config.channel,
            vaultId: vault.meta.vaultId,
            deviceId: vault.deviceId,
            deviceName: server.deviceName,
            port: server.port,
            protocolVersion: currentFileSyncProtocolVersion,
            hostAddress: server.host,
          ),
        );
      }

      return BlinkSyncServeHandle._(
        vault: vault,
        syncEngine: syncEngine,
        server: server,
        discovery: discovery,
        initialPairingCode: initialPair,
      );
    } catch (_) {
      try {
        await discovery?.dispose();
      } finally {
        try {
          await server?.stop();
        } finally {
          try {
            await syncEngine?.dispose();
          } finally {
            await vault.close();
          }
        }
      }
      rethrow;
    }
  }
}

/// Top-level `blink` CLI command runner.
final class BlinkCliRunner {
  BlinkCliRunner({
    StringSink? stdoutSink,
    StringSink? stderrSink,
    Map<String, String>? environment,
    this._shutdownSignal,
  }) : _stdout = stdoutSink ?? stdout,
       _stderr = stderrSink ?? stderr,
       _environment = environment ?? Platform.environment {
    _runner =
        CommandRunner<int>(
          'blink',
          'BLINK headless pure-Dart CLI and multi-device sync server.',
        )..addCommand(
          SyncCommand(
            stdoutSink: _stdout,
            stderrSink: _stderr,
            environment: _environment,
            shutdownSignal: _shutdownSignal,
          ),
        );
  }

  final StringSink _stdout;
  final StringSink _stderr;
  final Map<String, String> _environment;
  final Future<void> Function()? _shutdownSignal;
  late final CommandRunner<int> _runner;

  Future<int> run(List<String> args) async {
    try {
      final result = await _runner.run(args);
      return result ?? 0;
    } on UsageException catch (error) {
      _stderr.writeln(error.message);
      _stderr.writeln(error.usage);
      return 64;
    } on BlinkException catch (error) {
      _stderr.writeln(
        jsonEncode(<String, Object?>{
          'error': error.code.wireCode,
          'message': error.message,
          'retryable': error.retryable,
          if (error.diagnostics.isNotEmpty)
            'diagnostics': error.diagnostics
                .map((d) => d.toJson())
                .toList(growable: false),
        }),
      );
      return _exitCodeForBlinkError(error.code);
    } catch (error) {
      _stderr.writeln('blink cli error: $error');
      return 1;
    }
  }

  static int _exitCodeForBlinkError(BlinkErrorCode code) => switch (code) {
    BlinkErrorCode.channelMismatch || BlinkErrorCode.protocolMismatch => 2,
    BlinkErrorCode.invalidArgument => 64,
    BlinkErrorCode.notFound => 3,
    _ => 1,
  };
}

/// Parent command: `blink sync <serve|devices|revoke>`.
final class SyncCommand extends Command<int> {
  SyncCommand({
    required StringSink stdoutSink,
    required StringSink stderrSink,
    required Map<String, String> environment,
    Future<void> Function()? shutdownSignal,
  }) {
    addSubcommand(
      SyncServeCommand(
        stdoutSink: stdoutSink,
        stderrSink: stderrSink,
        environment: environment,
        shutdownSignal: shutdownSignal,
      ),
    );
    addSubcommand(
      SyncDevicesCommand(stdoutSink: stdoutSink, environment: environment),
    );
    addSubcommand(
      SyncRevokeCommand(stdoutSink: stdoutSink, environment: environment),
    );
  }

  @override
  String get name => 'sync';

  @override
  String get description =>
      'Run the headless BLINK direct sync server or manage paired sync devices.';
}

/// Subcommand: `blink sync serve --vault <dir> --host <ip> --port <port> ...`.
final class SyncServeCommand extends Command<int> {
  SyncServeCommand({
    required StringSink stdoutSink,
    required StringSink stderrSink,
    required this._environment,
    this._shutdownSignal,
  }) : _stdout = stdoutSink,
       _stderr = stderrSink {
    argParser
      ..addOption(
        'vault',
        abbr: 'v',
        help: 'Path to <BLINK_VAULT_DIR> (defaults to \$BLINK_VAULT_DIR or .local/blink-dev/vault).',
      )
      ..addOption(
        'host',
        defaultsTo: '127.0.0.1',
        help: 'Bind host address (e.g. 127.0.0.1, LAN IP, or Tailscale IP).',
      )
      ..addOption(
        'port',
        abbr: 'p',
        defaultsTo: '8765',
        help: 'TCP listen port (use 0 for an ephemeral port).',
      )
      ..addOption(
        'channel',
        allowed: const <String>['blink', 'blink-dev'],
        defaultsTo: 'blink-dev',
        help: 'Expected vault channel lock (blink or blink-dev).',
      )
      ..addOption(
        'device-name',
        help: 'Human-readable node name advertised during pairing.',
      )
      ..addFlag(
        'mdns',
        defaultsTo: true,
        negatable: true,
        help: 'Advertise _blink-sync._tcp over LAN mDNS (pass --no-mdns to disable).',
      )
      ..addFlag(
        'pair-code',
        defaultsTo: false,
        negatable: false,
        help: 'Generate and print a single-use short-lived pairing code on startup (never stored in vault).',
      );
  }

  final StringSink _stdout;
  final StringSink _stderr;
  final Map<String, String> _environment;
  final Future<void> Function()? _shutdownSignal;

  @override
  String get name => 'serve';

  @override
  String get description =>
      'Serve direct BLINK LAN/Tailscale sync endpoints over a Format 2 file-native vault.';

  @override
  Future<int> run() async {
    final results = argResults!;
    final channelRaw = results['channel'] as String;
    final channel = BlinkChannel.tryParse(channelRaw);
    if (channel == null) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Unknown channel "$channelRaw"',
      );
    }

    final vaultDir = _resolveVaultDir(
      cliOption: results['vault'] as String?,
      channel: channel,
      environment: _environment,
    );
    final host = (results['host'] as String).trim();
    final port = int.tryParse((results['port'] as String).trim());
    if (host.isEmpty || port == null || port < 0 || port > 65535) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Invalid --host or --port option',
      );
    }

    final enableMdns =
        (results['mdns'] as bool) && _environment['BLINK_QUIET'] != '1';
    final issuePairCode = results['pair-code'] as bool;
    final deviceName = results['device-name'] as String?;

    final handle = await BlinkSyncServeRunner.start(
      BlinkSyncServeConfig(
        vaultDir: vaultDir,
        channel: channel,
        host: host,
        port: port,
        deviceName: deviceName,
        enableMdns: enableMdns,
        issueInitialPairCode: issuePairCode,
      ),
      environment: _environment,
    );

    try {
      final banner = <String, Object?>{
        'status': 'listening',
        'url': handle.baseUri.toString(),
        'host': handle.server.host,
        'port': handle.port,
        'channel': handle.vault.meta.channel.wireValue,
        'vault_id': handle.vault.meta.vaultId,
        'device_id': handle.vault.deviceId,
        'device_name': handle.server.deviceName,
        'format_version': handle.vault.meta.formatVersion,
        'protocol_version': currentFileSyncProtocolVersion,
        'mdns_enabled': enableMdns,
        if (handle.initialPairingCode != null) ...<String, Object?>{
          'pairing_code': handle.initialPairingCode!.code,
          'pairing_code_expires_utc': handle.initialPairingCode!.expiresAtUtc
              .toIso8601String(),
        },
      };
      _stdout.writeln(jsonEncode(banner));
      if (identical(_stdout, stdout)) {
        await stdout.flush();
      }

      if (_shutdownSignal != null) {
        await _shutdownSignal();
      } else {
        await _waitForProcessTerminationSignal();
      }
      return 0;
    } catch (error) {
      _stderr.writeln('sync serve interrupted: $error');
      rethrow;
    } finally {
      await handle.stop();
    }
  }
}

/// Subcommand: `blink sync devices --vault <dir> [--channel blink|blink-dev]`.
final class SyncDevicesCommand extends Command<int> {
  SyncDevicesCommand({
    required StringSink stdoutSink,
    required this._environment,
  }) : _stdout = stdoutSink {
    argParser
      ..addOption('vault', abbr: 'v', help: 'Path to <BLINK_VAULT_DIR>.')
      ..addOption(
        'channel',
        allowed: const <String>['blink', 'blink-dev'],
        defaultsTo: 'blink-dev',
        help: 'Expected vault channel lock.',
      );
  }

  final StringSink _stdout;
  final Map<String, String> _environment;

  @override
  String get name => 'devices';

  @override
  String get description =>
      'List paired sync devices registered in a Format 2 vault.';

  @override
  Future<int> run() async {
    final results = argResults!;
    final channel = BlinkChannel.tryParse(results['channel'] as String)!;
    final vaultDir = _resolveVaultDir(
      cliOption: results['vault'] as String?,
      channel: channel,
      environment: _environment,
    );
    final vault = await _openFormat2Vault(
      vaultDir: vaultDir,
      expectedChannel: channel,
      allowCreate: false,
    );
    FileSyncEngine? syncEngine;
    try {
      syncEngine = FileSyncEngine(vault: vault);
      final devices = await syncEngine.listDevices();
      _stdout.writeln(
        jsonEncode(<String, Object?>{
          'devices': devices
              .map((d) => d.toPublicJson())
              .toList(growable: false),
        }),
      );
      return 0;
    } finally {
      try {
        await syncEngine?.dispose();
      } finally {
        await vault.close();
      }
    }
  }
}

/// Subcommand: `blink sync revoke --vault <dir> --device-id <id> [--channel blink|blink-dev]`.
final class SyncRevokeCommand extends Command<int> {
  SyncRevokeCommand({
    required StringSink stdoutSink,
    required this._environment,
  }) : _stdout = stdoutSink {
    argParser
      ..addOption('vault', abbr: 'v', help: 'Path to <BLINK_VAULT_DIR>.')
      ..addOption(
        'device-id',
        mandatory: true,
        help: 'Device ID to revoke immediately.',
      )
      ..addOption(
        'channel',
        allowed: const <String>['blink', 'blink-dev'],
        defaultsTo: 'blink-dev',
        help: 'Expected vault channel lock.',
      );
  }

  final StringSink _stdout;
  final Map<String, String> _environment;

  @override
  String get name => 'revoke';

  @override
  String get description =>
      'Revoke a paired sync device token hash in a Format 2 vault.';

  @override
  Future<int> run() async {
    final results = argResults!;
    final channel = BlinkChannel.tryParse(results['channel'] as String)!;
    final deviceId = (results['device-id'] as String).trim();
    if (deviceId.isEmpty) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: '--device-id must not be empty',
      );
    }
    final vaultDir = _resolveVaultDir(
      cliOption: results['vault'] as String?,
      channel: channel,
      environment: _environment,
    );
    final vault = await _openFormat2Vault(
      vaultDir: vaultDir,
      expectedChannel: channel,
      allowCreate: false,
    );
    FileSyncEngine? syncEngine;
    try {
      syncEngine = FileSyncEngine(vault: vault);
      final revoked = await syncEngine.revokeDevice(deviceId);
      if (!revoked) {
        throw BlinkException(
          code: BlinkErrorCode.notFound,
          message: 'Device $deviceId not found',
        );
      }
      _stdout.writeln(
        jsonEncode(<String, Object?>{'revoked': true, 'device_id': deviceId}),
      );
      return 0;
    } finally {
      try {
        await syncEngine?.dispose();
      } finally {
        await vault.close();
      }
    }
  }
}

/// Opens an existing Format 2 vault (or creates a new Format 2 vault when
/// [allowCreate] is `true` and the target folder has neither `vault.json` nor
/// `.blink/`).
///
/// Always refuses legacy `format_version < 2` vaults with `protocol_mismatch`
/// and zero disk mutation, and enforces `expectedChannel` (`INV-06`).
Future<FileVault> _openFormat2Vault({
  required Directory vaultDir,
  required BlinkChannel expectedChannel,
  required bool allowCreate,
  String? deviceName,
}) async {
  if (await File(vaultDir.path).exists()) {
    throw BlinkException(
      code: BlinkErrorCode.invalidArgument,
      message: 'Vault path is not a directory',
    );
  }

  final layout = FileVaultLayout(vaultDir);
  final probe = await FileVaultMetaStore.probe(layout.vaultJsonFile);

  if (probe.kind != VaultJsonKind.missing &&
      probe.formatVersion != null &&
      probe.formatVersion! >= 1 &&
      probe.formatVersion! < fileVaultFormatVersion) {
    final message =
        'Unsupported legacy vault format_version=${probe.formatVersion}; '
        'BLINK only supports Format $fileVaultFormatVersion vaults '
        '(vault left untouched)';
    throw BlinkException(
      code: BlinkErrorCode.protocolMismatch,
      message: message,
      diagnostics: <BlinkDiagnostic>[
        BlinkDiagnostic(
          code: FileVaultDiagnosticCodes.unsupportedVaultFormat,
          message: message,
          path: FileVaultLayout.vaultJsonFileName,
        ),
      ],
    );
  }

  final fileVaultConfig = FileVaultConfig(
    vaultDir: vaultDir,
    expectedChannel: expectedChannel,
    deviceName: deviceName,
  );

  if (allowCreate &&
      probe.kind == VaultJsonKind.missing &&
      !await layout.internalDir.exists()) {
    return FileVault.create(fileVaultConfig);
  }

  return FileVault.open(fileVaultConfig);
}

String _shortIdPrefix(String id) => id.length <= 8 ? id : id.substring(0, 8);

Directory _resolveVaultDir({
  required String? cliOption,
  required BlinkChannel channel,
  required Map<String, String> environment,
}) {
  final raw = cliOption?.trim();
  if (raw != null && raw.isNotEmpty) {
    return Directory(raw);
  }
  final envDir = environment['BLINK_VAULT_DIR']?.trim();
  if (envDir != null && envDir.isNotEmpty) {
    return Directory(envDir);
  }
  if (channel == BlinkChannel.blinkDev) {
    return Directory(
      p.join(Directory.current.path, '.local', 'blink-dev', 'vault'),
    );
  }
  throw BlinkException(
    code: BlinkErrorCode.invalidArgument,
    message: 'Production channel "blink" requires explicit --vault <dir> or \$BLINK_VAULT_DIR',
  );
}

Future<void> _waitForProcessTerminationSignal() async {
  final completer = Completer<void>();
  StreamSubscription<ProcessSignal>? sigIntSub;
  StreamSubscription<ProcessSignal>? sigTermSub;

  void finish() {
    if (!completer.isCompleted) {
      completer.complete();
    }
  }

  sigIntSub = ProcessSignal.sigint.watch().listen((_) => finish());
  if (!Platform.isWindows) {
    sigTermSub = ProcessSignal.sigterm.watch().listen((_) => finish());
  }

  try {
    await completer.future;
  } finally {
    await sigIntSub.cancel();
    await sigTermSub?.cancel();
  }
}
