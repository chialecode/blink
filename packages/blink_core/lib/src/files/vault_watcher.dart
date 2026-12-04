import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import 'file_vault_layout.dart';
import 'file_vault_models.dart';

/// Opens an OS watch stream; injectable so tests can feed synthetic events.
typedef VaultWatchStreamFactory = Stream<FileSystemEvent> Function(
  Directory dir, {
  required bool recursive,
});

/// Tunables from SPK-FV-01 §2.4.
@immutable
final class VaultWatcherConfig {
  const VaultWatcherConfig({
    this.debounce = const Duration(milliseconds: 300),
    this.maxBatchWait = const Duration(milliseconds: 1500),
    this.stormDirtyPathThreshold = 500,
    this.stormEventsPerSecond = 1500,
    this.overflowBackoff = const <Duration>[
      Duration(milliseconds: 10),
      Duration(milliseconds: 100),
      Duration(milliseconds: 500),
      Duration(milliseconds: 2000),
    ],
    this.degradeAfterOverflows = 3,
    this.overflowWindow = const Duration(seconds: 60),
    this.unavailableRetry = const Duration(seconds: 3),
    this.unavailableRetryMax = const Duration(seconds: 30),
    this.includeHidden = false,
  });

  final Duration debounce;
  final Duration maxBatchWait;

  /// A batch with more dirty paths than this becomes `requiresFullScan`.
  final int stormDirtyPathThreshold;

  /// Raw event rate above which the watcher switches to a full scan.
  final int stormEventsPerSecond;
  final List<Duration> overflowBackoff;
  final int degradeAfterOverflows;
  final Duration overflowWindow;
  final Duration unavailableRetry;
  final Duration unavailableRetryMax;
  final bool includeHidden;
}

/// Recursive desktop watcher over the vault root (SPK-FV-01, DEC-038 ①).
///
/// OWNER: implementer D (#69). The interface, [VaultWatcherConfig],
/// [VaultWatchStreamFactory] and the constructor signature of
/// [DefaultVaultWatcher] are frozen; fill in the bodies.
///
/// Must implement:
/// - `dart:io` `Directory.watch(recursive: true)` (Windows/macOS; Windows runs
///   the OS stream in a dedicated isolate in production; an injected
///   [VaultWatchStreamFactory] may run in-isolate for tests). Linux:
///   filtered `watch-then-list` per directory, `ENOSPC` (28) →
///   [VaultWatchState.degradedPolling].
/// - 6-step pre-filter: `/` + NFC; drop `.blink/**` and root `vault.json`;
///   for `FileSystemMoveEvent` filter `path` and `destination` separately
///   (drop `.blink-tmp` source, keep the real target as dirty); drop other
///   `*.blink-tmp`; drop nested vault subtrees (`vault.json` with `channel`);
///   hidden names unless [VaultWatcherConfig.includeHidden] (never drop
///   `.blink-private`); never follow links.
/// - 300 ms debounce, 1,500 ms max wait; storms → one batch with
///   `requiresFullScan: true`; a directory `CREATE` marks the directory dirty
///   (scanner walks it); never trust `FileSystemDeleteEvent.isDirectory`.
/// - Overflow (`FileSystemException` "Directory watcher closed unexpectedly"):
///   re-subscribe first, then emit `requiresFullScan` (reason `overflow`);
///   ≥ 3 overflows in 60 s → `degradedPolling`.
/// - Non-recursive parent-directory sentinel + `vault.json` liveness: root
///   renamed/deleted or volume gone → stop the root stream and go
///   [VaultWatchState.vaultUnavailable] (never emit deletes for it); retry with
///   backoff and emit `requiresFullScan` when it comes back.
/// - [stop] cancels every OS subscription (releases parent-dir handles) and is
///   idempotent.
abstract interface class VaultWatcher {
  VaultWatchState get state;

  Stream<VaultWatchState> get stateChanges;

  /// Debounced batches, already filtered (paths are `os_rel_path`).
  Stream<VaultChangeBatch> get batches;

  Future<void> start();

  Future<void> stop();

  /// Window focus regained / periodic timer: emit a `requiresFullScan` batch
  /// (2 s cooldown for focus).
  void requestFullScan(String reason);
}

final class DefaultVaultWatcher implements VaultWatcher {
  DefaultVaultWatcher({
    required this.layout,
    this.config = const VaultWatcherConfig(),
    this.watchFactory,
    VaultClock? clock,
  }) : clock = clock ?? DateTime.now;

  final FileVaultLayout layout;
  final VaultWatcherConfig config;

  /// `null` = real `Directory.watch`.
  final VaultWatchStreamFactory? watchFactory;
  final VaultClock clock;

  @override
  VaultWatchState get state =>
      throw UnimplementedError('VaultWatcher.state (owner: D)');

  @override
  Stream<VaultWatchState> get stateChanges =>
      throw UnimplementedError('VaultWatcher.stateChanges (owner: D)');

  @override
  Stream<VaultChangeBatch> get batches =>
      throw UnimplementedError('VaultWatcher.batches (owner: D)');

  @override
  Future<void> start() {
    throw UnimplementedError('VaultWatcher.start (owner: D)');
  }

  @override
  Future<void> stop() {
    throw UnimplementedError('VaultWatcher.stop (owner: D)');
  }

  @override
  void requestFullScan(String reason) {
    throw UnimplementedError('VaultWatcher.requestFullScan (owner: D)');
  }
}
