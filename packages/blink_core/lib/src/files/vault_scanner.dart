import 'package:meta/meta.dart';

import 'echo_suppressor.dart';
import 'file_vault_layout.dart';
import 'file_vault_meta.dart';
import 'file_vault_models.dart';
import 'history_store.dart';
import 'path_rules.dart' as rules;
import 'vault_file_index.dart';

/// Tunables for reconcile passes (design §6, SPK-FV-02).
@immutable
final class VaultScannerConfig {
  const VaultScannerConfig({
    this.bulkDeleteAbsoluteThreshold = 20,
    this.bulkDeleteRatioThreshold = 0.10,
    this.includeHidden = false,
    this.batchRows = 500,
    this.yieldInterval = const Duration(milliseconds: 5),
    this.lockedFileRetryDelays = const <Duration>[
      Duration(milliseconds: 200),
      Duration(seconds: 1),
      Duration(seconds: 3),
    ],
  });

  /// More than this many external deletes in one pass → pending batch.
  final int bulkDeleteAbsoluteThreshold;

  /// More than this fraction of active indexed files → pending batch.
  final double bulkDeleteRatioThreshold;
  final bool includeHidden;

  /// Rows per write transaction during large scans.
  final int batchRows;

  /// Yield to the event loop between batches.
  final Duration yieldInterval;

  /// Retries for Windows sharing violations (`osCode` 5/32/33) before the
  /// path is left for the next pass (never reported as deleted).
  final List<Duration> lockedFileRetryDelays;
}

/// Startup / incremental reconciliation of disk against `vault_files`
/// (design §4 "扫描与监视", §6 "数据文件夹不可用与批量外部删除").
///
/// OWNER: implementer D (#69). The interface, [VaultScannerConfig] and the
/// constructor signature of [DefaultVaultScanner] are frozen; fill in the
/// bodies.
///
/// Must implement:
/// - Liveness gate before anything that could delete: root exists and
///   `vault.json` still matches [expectedMeta] (`vault_id`, `channel`,
///   format 2, see `FileVaultMetaStore.isLiveVaultSync`) — else return
///   `ScanReport(vaultUnavailable: true)` with zero changes (`INV-11`).
/// - Walk with `followLinks: false` (skip symlinks / junctions entirely,
///   `INV-12`), skip `.blink/`, root `vault.json`, `*.blink-tmp`, hidden names
///   (except `.blink-private`) via [FileVaultLayout.shouldIndex]; stop at any
///   subdirectory whose `vault.json` [VaultJsonProbe.marksVaultRoot]
///   (report it in `skippedNestedVaults`, `INV-06`). Use extended-length paths
///   on Windows for deep directories and strip them before relativizing.
/// - Compare size + mtime first; hash (via `sha256OfFileSync`) only when they
///   changed, the row has no hash, or echo has an expectation. Ask
///   [EchoSuppressor.consumeIfEcho] before treating a change as external.
/// - External text changes → `history.recordTextVersion(origin: external)`;
///   binary → `recordBinaryVersion`.
/// - Moves: a vanished path + a new path with equal size and SHA-256 keep the
///   `file_id` ([VaultFileIndex.move]); watcher moves in
///   [VaultChangeBatch.moves] are applied directly (directory moves via
///   [VaultFileIndex.movePrefix]).
/// - Deletes: if vanished files > [VaultScannerConfig.bulkDeleteAbsoluteThreshold]
///   or > ratio × active count, insert them into `pending_external_deletes`
///   under one new `batch_id` (UUIDv7) and leave `vault_files` untouched;
///   otherwise [VaultFileIndex.markDeleted].
abstract interface class VaultScanner {
  /// Full reconcile of the whole vault.
  Future<ScanReport> fullScan();

  /// Incremental reconcile of a watcher batch (falls back to [fullScan] when
  /// `batch.requiresFullScan`).
  Future<ScanReport> reconcileChanges(VaultChangeBatch batch);

  /// Pending bulk deletes, optionally for one batch.
  List<PendingExternalDelete> listPendingDeletes({String? batchId});

  /// User confirmed: tombstone the rows and clear the batch. Returns count.
  Future<int> confirmPendingDeletes(String batchId);

  /// Liveness gate (root + `vault.json` identity) without scanning.
  bool isVaultAlive();
}

final class DefaultVaultScanner implements VaultScanner {
  DefaultVaultScanner({
    required this.layout,
    required this.expectedMeta,
    required this.db,
    required this.runWriteTx,
    required this.index,
    required this.history,
    required this.echo,
    this.config = const VaultScannerConfig(),
    VaultPathTransform? logicalPath,
    VaultClock? clock,
  }) : logicalPath = logicalPath ?? rules.toLogicalRelPath,
       clock = clock ?? DateTime.now;

  final FileVaultLayout layout;

  /// Identity the root `vault.json` must still carry (liveness gate).
  final FileVaultMeta expectedMeta;
  final MainDbProvider db;
  final WriteTransactionRunner runWriteTx;
  final VaultFileIndex index;
  final HistoryStore history;
  final EchoSuppressor echo;
  final VaultScannerConfig config;
  final VaultPathTransform logicalPath;
  final VaultClock clock;

  @override
  Future<ScanReport> fullScan() {
    throw UnimplementedError('VaultScanner.fullScan (owner: D)');
  }

  @override
  Future<ScanReport> reconcileChanges(VaultChangeBatch batch) {
    throw UnimplementedError('VaultScanner.reconcileChanges (owner: D)');
  }

  @override
  List<PendingExternalDelete> listPendingDeletes({String? batchId}) {
    throw UnimplementedError('VaultScanner.listPendingDeletes (owner: D)');
  }

  @override
  Future<int> confirmPendingDeletes(String batchId) {
    throw UnimplementedError('VaultScanner.confirmPendingDeletes (owner: D)');
  }

  @override
  bool isVaultAlive() {
    throw UnimplementedError('VaultScanner.isVaultAlive (owner: D)');
  }
}
