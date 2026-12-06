import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' show Database;

import '../utils/uuid_v7.dart';
import 'echo_suppressor.dart';
import 'file_hashing.dart';
import 'file_vault_layout.dart';
import 'file_vault_meta.dart';
import 'file_vault_models.dart';
import 'history_store.dart';
import 'path_rules.dart' as rules;
import 'vault_file_index.dart';
import 'vault_rules.dart';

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
    this.rulesProvider,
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
  final VaultRulesConfig Function()? rulesProvider;
  final VaultPathTransform logicalPath;
  final VaultClock clock;

  VaultRulesConfig get _rulesConfig =>
      rulesProvider?.call() ?? VaultRulesConfig.defaults();

  /// Text files up to this size keep the bytes read for hashing so history
  /// does not read them a second time (SPK-FV-02: one read per Markdown).
  static const int _retainTextBytesLimit = 256 * 1024;

  /// Serializes passes: a full scan never interleaves with a watcher batch.
  Future<void> _tail = Future<void>.value();
  Uint8List? _hashBuffer;

  String get _rootAbs => p.normalize(p.absolute(layout.root.path));

  @override
  Future<ScanReport> fullScan() => _serialized(_fullScan);

  @override
  Future<ScanReport> reconcileChanges(VaultChangeBatch batch) => _serialized(
    () => batch.requiresFullScan ? _fullScan() : _reconcileBatch(batch),
  );

  @override
  List<PendingExternalDelete> listPendingDeletes({String? batchId}) {
    const columns = 'file_id, batch_id, os_rel_path, detected_at';
    final rows = batchId == null
        ? db().select(
            'SELECT $columns FROM pending_external_deletes '
            'ORDER BY batch_id, os_rel_path',
          )
        : db().select(
            'SELECT $columns FROM pending_external_deletes '
            'WHERE batch_id = ? ORDER BY os_rel_path',
            <Object?>[batchId],
          );
    return rows
        .map(
          (row) => PendingExternalDelete(
            fileId: row['file_id'] as String,
            batchId: row['batch_id'] as String,
            osRelPath: row['os_rel_path'] as String,
            detectedAtUtc: DateTime.parse(row['detected_at'] as String).toUtc(),
          ),
        )
        .toList(growable: false);
  }

  @override
  Future<int> confirmPendingDeletes(String batchId) => _serialized(() async {
    final pending = listPendingDeletes(batchId: batchId);
    if (pending.isEmpty) {
      return 0;
    }
    // INV-11: never tombstone while the vault itself is unreachable.
    if (!isVaultAlive()) {
      return 0;
    }
    final at = clock();
    var tombstoned = 0;
    for (final chunk in _chunks(pending)) {
      if (!isVaultAlive()) {
        break;
      }
      runWriteTx<void>((txDb) {
        for (final item in chunk) {
          final row = index.byId(item.fileId);
          // A file that came back (or was moved and re-found) is not deleted.
          if (row != null && _stillGone(row)) {
            index.markDeleted(item.fileId, at: at);
            tombstoned++;
          }
          txDb.execute(
            'DELETE FROM pending_external_deletes WHERE file_id = ?',
            <Object?>[item.fileId],
          );
        }
      });
      await _yield();
    }
    return tombstoned;
  });

  @override
  bool isVaultAlive() {
    try {
      if (!layout.root.existsSync()) {
        return false;
      }
      return FileVaultMetaStore.isLiveVaultSync(
        layout.vaultJsonFile,
        expectedMeta,
      );
    } catch (_) {
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Passes
  // ---------------------------------------------------------------------------

  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<ScanReport> _fullScan() async {
    final stopwatch = Stopwatch()..start();
    if (!isVaultAlive()) {
      return ScanReport(vaultUnavailable: true, elapsed: stopwatch.elapsed);
    }
    final rulesConfig = _rulesConfig;
    final walk = await _walkInIsolate(
      _rootAbs,
      '',
      config.includeHidden,
      rulesConfig,
    );
    if (!walk.startReadable) {
      return ScanReport(vaultUnavailable: true, elapsed: stopwatch.elapsed);
    }
    final disk = <String, _DiskEntry>{
      for (final entry in walk.files) entry.osRelPath: entry,
    };
    final rows = <String, VaultFileRecord>{
      for (final row in index.activeUnder('')) row.osRelPath: row,
    };
    final pass = _PassCounters();
    await _reconcile(
      pass,
      disk: disk,
      rows: rows,
      protectedDirs: walk.unreadableDirs,
      fullPass: true,
      rulesConfig: rulesConfig,
    );
    return pass.toReport(walk.nestedVaults, stopwatch.elapsed);
  }

  Future<ScanReport> _reconcileBatch(VaultChangeBatch batch) async {
    final stopwatch = Stopwatch()..start();
    if (!isVaultAlive()) {
      return ScanReport(vaultUnavailable: true, elapsed: stopwatch.elapsed);
    }
    final rulesConfig = _rulesConfig;
    final matcher = VaultRulesMatcher(rulesConfig);
    final pass = _PassCounters();
    final nestedCache = <String, bool>{};
    final dirty = <String>{
      for (final path in batch.dirtyOsRelPaths)
        if (_trim(path).isNotEmpty) _trim(path),
    };

    if (batch.moves.isNotEmpty) {
      runWriteTx<void>((txDb) {
        for (final move in batch.moves) {
          _applyWatcherMove(move, dirty, pass, nestedCache, matcher);
        }
        _deletePending(txDb, pass.movedIds);
      });
    }

    final disk = <String, _DiskEntry>{};
    final rows = <String, VaultFileRecord>{};
    final forceHash = <String>{};
    final protectedDirs = <String>[];
    final nested = <String>[];
    final walkedDirs = <String>[];

    void addRows(String rel) {
      for (final row in index.activeUnder(rel)) {
        rows[row.osRelPath] = row;
      }
    }

    final ordered = dirty.toList()
      ..sort((a, b) {
        final depth = _depth(a).compareTo(_depth(b));
        return depth != 0 ? depth : a.compareTo(b);
      });
    for (var rel in ordered) {
      if (FileVaultLayout.isReservedRootEntry(rel)) {
        continue;
      }
      if (p.posix.basename(rel) == FileVaultLayout.vaultJsonFileName &&
          rel.contains('/')) {
        // A sub-folder vault.json may have turned the folder into (or out of)
        // a nested vault: re-walk the folder itself.
        nestedCache.clear();
        rel = p.posix.dirname(rel);
      }
      if (_isUnderAny(rel, walkedDirs)) {
        if (disk.containsKey(rel)) {
          forceHash.add(rel);
        }
        continue;
      }
      if (_hasNestedAncestor(rel, nestedCache)) {
        addRows(rel);
        continue;
      }
      if (!FileVaultLayout.shouldIndex(
        rel,
        includeHidden: config.includeHidden,
      )) {
        continue;
      }
      final type = _typeOf(rel);
      if (type == FileSystemEntityType.file) {
        if (matcher.isIgnored(rel, isDirectory: false)) {
          addRows(rel);
          continue;
        }
        final exact = _exactOnDiskRel(rel, type);
        if (exact == rel) {
          final entry = _statEntry(rel);
          if (entry != null) {
            disk[rel] = entry;
            forceHash.add(rel);
          }
          addRows(rel);
        } else {
          // Case-only rename on Windows/macOS, or behind a symlink ancestor:
          // [rel] itself is gone; if [exact] is a real indexable sibling,
          // check it too so move-pairing can follow the file_id.
          addRows(rel);
          if (exact != null &&
              !_isUnderAny(exact, walkedDirs) &&
              !_hasNestedAncestor(exact, nestedCache) &&
              FileVaultLayout.shouldIndex(
                exact,
                includeHidden: config.includeHidden,
              ) &&
              !matcher.isIgnored(exact, isDirectory: false)) {
            final entry = _statEntry(exact);
            if (entry != null) {
              disk[exact] = entry;
              forceHash.add(exact);
            }
            addRows(exact);
          }
        }
      } else if (type == FileSystemEntityType.directory) {
        if (matcher.isIgnored(rel, isDirectory: true)) {
          addRows(rel);
          continue;
        }
        final exact = _exactOnDiskRel(rel, type);
        if (exact == rel) {
          final walk = await _walkInIsolate(
            _rootAbs,
            rel,
            config.includeHidden,
            rulesConfig,
          );
          for (final entry in walk.files) {
            disk[entry.osRelPath] = entry;
          }
          nested.addAll(walk.nestedVaults);
          protectedDirs.addAll(walk.unreadableDirs);
          if (!walk.startReadable) {
            protectedDirs.add(rel);
          }
          walkedDirs.add(rel);
          addRows(rel);
        } else {
          // Directory case-only rename on Windows/macOS, or behind a symlink:
          // [rel] is gone; walk [exact] too if it is a real indexable folder.
          addRows(rel);
          if (exact != null &&
              !_isUnderAny(exact, walkedDirs) &&
              !_hasNestedAncestor(exact, nestedCache) &&
              FileVaultLayout.shouldIndex(
                exact,
                includeHidden: config.includeHidden,
              ) &&
              !matcher.isIgnored(exact, isDirectory: true)) {
            final walk = await _walkInIsolate(
              _rootAbs,
              exact,
              config.includeHidden,
              rulesConfig,
            );
            for (final entry in walk.files) {
              disk[entry.osRelPath] = entry;
            }
            nested.addAll(walk.nestedVaults);
            protectedDirs.addAll(walk.unreadableDirs);
            if (!walk.startReadable) {
              protectedDirs.add(exact);
            }
            walkedDirs.add(exact);
            addRows(exact);
          }
        }
      } else {
        // Missing, or replaced by a link (never followed): whatever was
        // indexed at or below it has vanished.
        addRows(rel);
      }
    }

    await _reconcile(
      pass,
      disk: disk,
      rows: rows,
      protectedDirs: protectedDirs,
      fullPass: false,
      forceHash: forceHash,
      rulesConfig: rulesConfig,
    );
    return pass.toReport(nested, stopwatch.elapsed);
  }

  /// Applies one watcher rename inside the caller's transaction. Anything it
  /// cannot apply with certainty is left to the diff via the dirty set.
  void _applyWatcherMove(
    VaultPathMove move,
    Set<String> dirty,
    _PassCounters pass,
    Map<String, bool> nestedCache,
    VaultRulesMatcher matcher,
  ) {
    final from = _trim(move.fromOsRelPath);
    final to = _trim(move.toOsRelPath);
    if (from.isNotEmpty) {
      dirty.add(from);
    }
    if (to.isNotEmpty) {
      dirty.add(to);
    }
    if (from.isEmpty || to.isEmpty || from == to) {
      return;
    }
    final targetType = _typeOf(to);
    final targetIsDir = targetType == FileSystemEntityType.directory;
    final targetIndexable =
        FileVaultLayout.shouldIndex(to, includeHidden: config.includeHidden) &&
        !_hasNestedAncestor(to, nestedCache) &&
        !matcher.isIgnored(to, isDirectory: targetIsDir);
    if (!targetIndexable) {
      return;
    }
    final exactTo =
        targetType == FileSystemEntityType.file ||
            targetType == FileSystemEntityType.directory
        ? _exactOnDiskRel(to, targetType)
        : null;
    final fromRow = index.activeByOsRelPath(from);
    if (fromRow != null) {
      if (targetType != FileSystemEntityType.file ||
          exactTo != to ||
          index.activeByOsRelPath(to) != null) {
        // Rename over an existing indexed file: the diff tombstones the
        // source and re-hashes the target (keeps the target's identity).
        return;
      }
      index.move(fromRow.fileId, to);
      pass.moved++;
      pass.movedIds.add(fromRow.fileId);
      pass.movedFiles.add(
        ScannedFileMove(
          fileId: fromRow.fileId,
          fromOsRelPath: fromRow.osRelPath,
          toOsRelPath: to,
        ),
      );
      return;
    }
    final under = index.activeUnder(from);
    if (under.isEmpty ||
        targetType != FileSystemEntityType.directory ||
        exactTo != to ||
        index.activeUnder(to).isNotEmpty) {
      return;
    }
    pass.moved += index.movePrefix(from, to);
    pass.movedIds.addAll(under.map((row) => row.fileId));
    for (final row in under) {
      final suffix = row.osRelPath.substring(from.length);
      pass.movedFiles.add(
        ScannedFileMove(
          fileId: row.fileId,
          fromOsRelPath: row.osRelPath,
          toOsRelPath: '$to$suffix',
        ),
      );
    }
  }

  /// Shared diff core for full and incremental passes. [rows] are the active
  /// index rows in scope; [disk] the files found in the same scope.
  Future<void> _reconcile(
    _PassCounters pass, {
    required Map<String, _DiskEntry> disk,
    required Map<String, VaultFileRecord> rows,
    required List<String> protectedDirs,
    required bool fullPass,
    required VaultRulesConfig rulesConfig,
    Set<String> forceHash = const <String>{},
  }) async {
    final matcher = VaultRulesMatcher(rulesConfig);
    final activeBefore = fullPass ? rows.length : index.activeCount();
    final changed = <(_DiskEntry, VaultFileRecord)>[];
    final oversizedChanged = <(_DiskEntry, VaultFileRecord)>[];
    final fresh = <_DiskEntry>[];
    final oversizedFresh = <_DiskEntry>[];
    final vanished = <String, VaultFileRecord>{};
    final prunedIgnored = <VaultFileRecord>[];
    final presentIds = <String>{};

    bool isOversized(_DiskEntry entry) =>
        !FileVaultLayout.isRulesFilePath(entry.osRelPath) &&
        rulesConfig.exceedsSyncFileSizeLimit(entry.size);

    for (final entry in disk.values) {
      final row = rows[entry.osRelPath];
      final oversized = isOversized(entry);
      if (oversized) {
        pass.skippedOversizedHashPaths.add(entry.osRelPath);
      }
      if (row == null) {
        if (oversized) {
          oversizedFresh.add(entry);
        } else {
          fresh.add(entry);
        }
        continue;
      }
      presentIds.add(row.fileId);
      if (oversized) {
        if (row.byteSize == entry.size && row.mtimeMs == entry.mtimeMs) {
          pass.unchanged++;
          continue;
        }
        oversizedChanged.add((entry, row));
        continue;
      }
      if (row.byteSize == entry.size &&
          row.mtimeMs == entry.mtimeMs &&
          row.contentSha256 != null &&
          !forceHash.contains(entry.osRelPath) &&
          !echo.hasExpectation(entry.osRelPath)) {
        pass.unchanged++;
        continue;
      }
      changed.add((entry, row));
    }
    for (final row in rows.values) {
      if (!disk.containsKey(row.osRelPath) &&
          !_isUnderAny(row.osRelPath, protectedDirs)) {
        if (matcher.isIgnored(row.osRelPath, isDirectory: false)) {
          prunedIgnored.add(row);
        } else {
          vanished[row.osRelPath] = row;
        }
      }
    }

    // 0a. Oversized existing files: record metadata without hashing (`INV-11`).
    for (final chunk in _chunks(oversizedChanged)) {
      runWriteTx<void>((_) {
        for (final (entry, row) in chunk) {
          final metadataChanged =
              row.byteSize != entry.size || row.mtimeMs != entry.mtimeMs;
          index.updateContent(
            row.fileId,
            byteSize: entry.size,
            mtimeMs: entry.mtimeMs,
            contentSha256: null,
          );
          if (metadataChanged) {
            pass.modified++;
            pass.modifiedFileIds.add(row.fileId);
          } else {
            pass.unchanged++;
          }
        }
      });
      await _yield();
    }

    // 0b. Oversized new files: index metadata without hashing (`INV-11`).
    for (final chunk in _chunks(oversizedFresh)) {
      runWriteTx<void>((_) {
        for (final entry in chunk) {
          if (index.activeByOsRelPath(entry.osRelPath) != null) {
            pass.unchanged++;
            continue;
          }
          final record = index.insert(
            NewVaultFile(
              osRelPath: entry.osRelPath,
              byteSize: entry.size,
              mtimeMs: entry.mtimeMs,
              contentSha256: null,
            ),
          );
          pass.added++;
          pass.addedFileIds.add(record.fileId);
        }
      });
      await _yield();
    }

    // 0c. Layer 1 newly ignored rows: prune from index WITHOUT tombstoning
    //     or touching disk (`INV-01`). Never triggers bulk-delete guard or
    //     emits `file.delete` to synced peers.
    for (final chunk in _chunks(prunedIgnored)) {
      runWriteTx<void>((_) {
        for (final row in chunk) {
          index.deleteForIgnored(row.fileId);
          // Clear any completed self-write echo for the pruned path so
          // un-ignoring the file within the 5 s echo TTL still re-derives
          // its FTS/links/tasks rather than suppressing it as an echo.
          echo.consumeIfEcho(row.osRelPath, diskSha256: null);
          pass.prunedIgnored++;
          pass.prunedIgnoredFileIds.add(row.fileId);
        }
      });
      await _yield();
    }

    // 1. Content changes of files that stayed in place.
    for (final chunk in _chunks(changed)) {
      final hashed = <(_DiskEntry, VaultFileRecord, _Hashed)>[];
      for (final (entry, row) in chunk) {
        final outcome = await _hash(entry);
        switch (outcome) {
          case _Hashed():
            hashed.add((entry, row, outcome));
          case _HashMissing():
            presentIds.remove(row.fileId);
            vanished[row.osRelPath] = row;
          case _HashLocked():
            // Left for the next pass; never reported as deleted.
            break;
        }
      }
      final updates = <(String, _DiskEntry, _Hashed)>[];
      for (final (entry, row, h) in hashed) {
        final previous = row.contentSha256;
        if (previous == h.sha256 ||
            (previous == null &&
                row.byteSize == h.size &&
                row.mtimeMs == entry.mtimeMs)) {
          // Metadata-only change (touch) or a lazily filled hash. If an echo
          // slot is armed (writer already updated the row), consume it so
          // older slots are cleared cleanly.
          if (echo.hasExpectation(entry.osRelPath)) {
            echo.consumeIfEcho(entry.osRelPath, diskSha256: h.sha256);
          }
          pass.unchanged++;
        } else if (echo.consumeIfEcho(entry.osRelPath, diskSha256: h.sha256)) {
          pass.unchanged++;
        } else {
          // History first: if we crash before the index update, the next
          // pass re-detects the change and the history write is a no-op.
          await _recordExternalVersion(row.fileId, entry.osRelPath, h);
          pass.modified++;
          pass.modifiedFileIds.add(row.fileId);
        }
        updates.add((row.fileId, entry, h));
      }
      if (updates.isNotEmpty) {
        runWriteTx<void>((_) {
          for (final (fileId, entry, h) in updates) {
            index.updateContent(
              fileId,
              byteSize: h.size,
              mtimeMs: entry.mtimeMs,
              contentSha256: h.sha256,
            );
          }
        });
      }
      await _yield();
    }

    // 2. New paths: pair with vanished rows (moves) or insert.
    final vanishedBySignature = <String, List<VaultFileRecord>>{};
    for (final row in vanished.values) {
      final sha = row.contentSha256;
      if (sha != null) {
        vanishedBySignature
            .putIfAbsent(_signature(row.byteSize, sha), () => [])
            .add(row);
      }
    }
    final claimed = <String>{};
    for (final chunk in _chunks(fresh)) {
      final hashed = <(_DiskEntry, _Hashed)>[];
      for (final entry in chunk) {
        final outcome = await _hash(entry);
        if (outcome is _Hashed) {
          hashed.add((entry, outcome));
        }
      }
      final moves = <(VaultFileRecord, _DiskEntry, _Hashed)>[];
      final inserts = <(_DiskEntry, _Hashed)>[];
      for (final (entry, h) in hashed) {
        final partner = _pickMovePartner(
          entry,
          h,
          vanishedBySignature,
          claimed,
          disk,
          protectedDirs,
          fullPass: fullPass,
        );
        if (partner != null) {
          claimed.add(partner.fileId);
          vanished.remove(partner.osRelPath);
          moves.add((partner, entry, h));
        } else {
          inserts.add((entry, h));
        }
      }
      final inserted = <(VaultFileRecord, _DiskEntry, _Hashed)>[];
      runWriteTx<void>((txDb) {
        for (final (partner, entry, h) in moves) {
          final current = index.byId(partner.fileId);
          if (current == null ||
              current.isDeleted ||
              index.activeByOsRelPath(entry.osRelPath) != null) {
            continue;
          }
          index.move(partner.fileId, entry.osRelPath);
          index.updateContent(
            partner.fileId,
            byteSize: h.size,
            mtimeMs: entry.mtimeMs,
            contentSha256: h.sha256,
          );
          pass.moved++;
          pass.movedIds.add(partner.fileId);
          pass.movedFiles.add(
            ScannedFileMove(
              fileId: partner.fileId,
              fromOsRelPath: partner.osRelPath,
              toOsRelPath: entry.osRelPath,
            ),
          );
        }
        for (final (entry, h) in inserts) {
          // A BLINK write may have indexed the path while we were hashing.
          if (index.activeByOsRelPath(entry.osRelPath) != null) {
            pass.unchanged++;
            continue;
          }
          final record = index.insert(
            NewVaultFile(
              osRelPath: entry.osRelPath,
              byteSize: h.size,
              mtimeMs: entry.mtimeMs,
              contentSha256: h.sha256,
            ),
          );
          inserted.add((record, entry, h));
        }
        _deletePending(txDb, pass.movedIds);
      });
      for (final (record, entry, h) in inserted) {
        if (echo.consumeIfEcho(entry.osRelPath, diskSha256: h.sha256)) {
          pass.unchanged++;
        } else {
          await _recordExternalVersion(record.fileId, entry.osRelPath, h);
          pass.added++;
          pass.addedFileIds.add(record.fileId);
        }
      }
      await _yield();
    }

    // 3. Vanished rows: liveness gate, echo, bulk-delete guard.
    final stillPending = <String>{};
    if (vanished.isNotEmpty) {
      if (!isVaultAlive()) {
        pass.unavailable = true;
      } else {
        final alreadyPending = _pendingIds();
        final echoGone = <VaultFileRecord>[];
        final externalGone = <VaultFileRecord>[];
        for (final row in vanished.values) {
          if (echo.consumeIfEcho(row.osRelPath, diskSha256: null)) {
            echoGone.add(row);
          } else if (alreadyPending.contains(row.fileId)) {
            stillPending.add(row.fileId);
          } else {
            externalGone.add(row);
          }
        }
        final bulk =
            externalGone.length > config.bulkDeleteAbsoluteThreshold ||
            externalGone.length >
                config.bulkDeleteRatioThreshold * activeBefore;
        final at = clock();
        for (final chunk in _chunks(echoGone)) {
          if (!isVaultAlive()) {
            pass.unavailable = true;
            break;
          }
          runWriteTx<void>((_) {
            for (final row in chunk) {
              if (_stillGone(row)) {
                index.markDeleted(row.fileId, at: at);
                pass.deletedFileIds.add(row.fileId);
              }
            }
          });
          await _yield();
        }
        if (!pass.unavailable && externalGone.isNotEmpty) {
          if (bulk) {
            final batchId = generateUuidV7();
            final detectedAt = at.toUtc().toIso8601String();
            var count = 0;
            for (final chunk in _chunks(externalGone)) {
              if (!isVaultAlive()) {
                pass.unavailable = true;
                break;
              }
              runWriteTx<void>((txDb) {
                for (final row in chunk) {
                  if (!_stillGone(row)) {
                    continue;
                  }
                  txDb.execute(
                    'INSERT INTO pending_external_deletes '
                    '(file_id, batch_id, os_rel_path, detected_at) '
                    'VALUES (?, ?, ?, ?) ON CONFLICT(file_id) DO NOTHING',
                    <Object?>[row.fileId, batchId, row.osRelPath, detectedAt],
                  );
                  stillPending.add(row.fileId);
                  count++;
                }
              });
              await _yield();
            }
            if (count > 0) {
              pass.pendingDeleteBatchId = batchId;
              pass.pendingDeleteCount = count;
            }
          } else {
            for (final chunk in _chunks(externalGone)) {
              if (!isVaultAlive()) {
                pass.unavailable = true;
                break;
              }
              runWriteTx<void>((_) {
                for (final row in chunk) {
                  if (_stillGone(row)) {
                    index.markDeleted(row.fileId, at: at);
                    pass.deleted++;
                    pass.deletedFileIds.add(row.fileId);
                  }
                }
              });
              await _yield();
            }
          }
        }
      }
    }

    // 4. Pending rows whose file is present again are no longer pending.
    if (!pass.unavailable) {
      final pending = _pendingIds();
      if (pending.isNotEmpty) {
        final resolved = fullPass
            ? pending.where((id) => !stillPending.contains(id))
            : pending.where(presentIds.contains);
        final ids = resolved.toList(growable: false);
        if (ids.isNotEmpty) {
          runWriteTx<void>((txDb) => _deletePending(txDb, ids));
        }
      }
    }
  }

  VaultFileRecord? _pickMovePartner(
    _DiskEntry entry,
    _Hashed hashed,
    Map<String, List<VaultFileRecord>> vanishedBySignature,
    Set<String> claimed,
    Map<String, _DiskEntry> disk,
    List<String> protectedDirs, {
    required bool fullPass,
  }) {
    final name = p.posix.basename(entry.osRelPath);
    VaultFileRecord? choose(Iterable<VaultFileRecord> candidates) {
      VaultFileRecord? first;
      for (final row in candidates) {
        if (claimed.contains(row.fileId)) {
          continue;
        }
        if (p.posix.basename(row.osRelPath) == name) {
          return row;
        }
        first ??= row;
      }
      return first;
    }

    final local = choose(
      vanishedBySignature[_signature(hashed.size, hashed.sha256)] ??
          const <VaultFileRecord>[],
    );
    if (local != null || fullPass) {
      return local;
    }
    // Incremental pass: the DELETE half of a cross-directory move may sit in
    // another batch (or was lost); any active row with this content whose
    // file no longer exists is the same file.
    return choose(
      index
          .bySizeAndSha(hashed.size, hashed.sha256)
          .where(
            (row) =>
                !row.isDeleted &&
                row.osRelPath != entry.osRelPath &&
                !disk.containsKey(row.osRelPath) &&
                !_isUnderAny(row.osRelPath, protectedDirs) &&
                _stillGone(row),
          ),
    );
  }

  Future<void> _recordExternalVersion(
    String fileId,
    String osRelPath,
    _Hashed hashed,
  ) async {
    final kind = VaultFileKind.fromExtension(vaultFileExtension(osRelPath));
    if (!kind.isTextual) {
      history.recordBinaryVersion(
        fileId: fileId,
        sha256: hashed.sha256,
        byteSize: hashed.size,
        origin: RevisionOrigin.external,
        seenAt: clock(),
      );
      return;
    }
    var bytes = hashed.bytes;
    if (bytes == null) {
      bytes = await _readBytes(osRelPath);
      // Changed again since hashing: the next pass records that version.
      if (bytes == null || sha256OfBytes(bytes) != hashed.sha256) {
        return;
      }
    }
    await history.recordTextVersion(
      fileId: fileId,
      bytes: bytes,
      origin: RevisionOrigin.external,
      sha256: hashed.sha256,
      seenAt: clock(),
    );
  }

  // ---------------------------------------------------------------------------
  // Disk helpers
  // ---------------------------------------------------------------------------

  Future<_HashOutcome> _hash(_DiskEntry entry) async {
    final path = _ioPath(_absOf(entry.osRelPath));
    final file = File(path);
    final textual = VaultFileKind.fromExtension(
      vaultFileExtension(entry.osRelPath),
    ).isTextual;
    final delays = config.lockedFileRetryDelays;
    for (var attempt = 0; ; attempt++) {
      try {
        if (textual && entry.size <= _retainTextBytesLimit) {
          final bytes = file.readAsBytesSync();
          return _Hashed(sha256OfBytes(bytes), bytes.length, bytes);
        }
        final buffer = _hashBuffer ??= Uint8List(fileHashBufferSize);
        return _Hashed(
          sha256OfFileSync(file, buffer: buffer),
          entry.size,
          null,
        );
      } on FileSystemException catch (error) {
        if (_entityType(path) == FileSystemEntityType.notFound) {
          return const _HashMissing();
        }
        if (!_isRetryableLock(error) || attempt >= delays.length) {
          return const _HashLocked();
        }
        await Future<void>.delayed(delays[attempt]);
      }
    }
  }

  Future<Uint8List?> _readBytes(String osRelPath) async {
    final file = File(_ioPath(_absOf(osRelPath)));
    final delays = config.lockedFileRetryDelays;
    for (var attempt = 0; ; attempt++) {
      try {
        return file.readAsBytesSync();
      } on FileSystemException catch (error) {
        if (!_isRetryableLock(error) || attempt >= delays.length) {
          return null;
        }
        await Future<void>.delayed(delays[attempt]);
      }
    }
  }

  _DiskEntry? _statEntry(String osRelPath) {
    try {
      final stat = File(_ioPath(_absOf(osRelPath))).statSync();
      if (stat.type != FileSystemEntityType.file) {
        return null;
      }
      return _DiskEntry(
        osRelPath,
        stat.size,
        stat.modified.millisecondsSinceEpoch,
      );
    } on FileSystemException {
      return null;
    }
  }

  /// Re-check right before tombstoning (a BLINK write may have recreated the
  /// file while this pass awaited): the row is still active at the same path
  /// and the path holds no indexable file. Files that still exist but are no
  /// longer indexable (now hidden, inside a nested vault, behind a link) are
  /// gone from the index's point of view.
  bool _stillGone(VaultFileRecord row) {
    final current = index.byId(row.fileId);
    if (current == null ||
        current.isDeleted ||
        current.osRelPath != row.osRelPath) {
      return false;
    }
    if (_typeOf(row.osRelPath) != FileSystemEntityType.file) {
      return true;
    }
    if (_exactOnDiskRel(row.osRelPath, FileSystemEntityType.file) !=
        row.osRelPath) {
      return true;
    }
    return !_indexableNow(row.osRelPath);
  }

  /// Returns the real on-disk relative path when [rel] exists with no symlink
  /// or junction in any segment, or `null` when missing / linked.
  ///
  /// On case-insensitive filesystems (Windows NTFS, default macOS APFS),
  /// `stat('note.md')` succeeds even after a case-only rename to `Note.md`;
  /// comparing the resolved trailing segments distinguishes the two.
  String? _exactOnDiskRel(String rel, FileSystemEntityType type) {
    final segments = rel.split('/');
    for (var i = 1; i < segments.length; i++) {
      final ancestor = segments.sublist(0, i).join('/');
      if (_typeOf(ancestor) != FileSystemEntityType.directory) {
        return null;
      }
    }
    if (!Platform.isWindows && !Platform.isMacOS) {
      return rel;
    }
    try {
      final abs = _ioPath(_absOf(rel));
      final resolved = type == FileSystemEntityType.directory
          ? Directory(abs).resolveSymbolicLinksSync()
          : File(abs).resolveSymbolicLinksSync();
      final parts = resolved
          .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      if (parts.length < segments.length) {
        return rel;
      }
      return parts.sublist(parts.length - segments.length).join('/');
    } on FileSystemException {
      return null;
    }
  }

  bool _indexableNow(String rel) {
    if (!FileVaultLayout.shouldIndex(
      rel,
      includeHidden: config.includeHidden,
    )) {
      return false;
    }
    if (_rulesConfig.isIgnored(rel, isDirectory: false)) {
      return false;
    }
    final segments = rel.split('/');
    for (var i = 1; i < segments.length; i++) {
      final dir = segments.sublist(0, i).join('/');
      final dirAbs = _ioPath(_absOf(dir));
      if (_entityType(dirAbs) != FileSystemEntityType.directory ||
          _isNestedVaultDir(dirAbs)) {
        return false;
      }
    }
    return true;
  }

  FileSystemEntityType _typeOf(String osRelPath) =>
      _entityType(_ioPath(_absOf(osRelPath)));

  String _absOf(String osRelPath) => _joinRel(_rootAbs, osRelPath);

  bool _hasNestedAncestor(String rel, Map<String, bool> cache) {
    final segments = rel.split('/');
    for (var i = 1; i < segments.length; i++) {
      final dir = segments.sublist(0, i).join('/');
      final nested = cache.putIfAbsent(
        dir,
        () => _isNestedVaultDir(_ioPath(_absOf(dir))),
      );
      if (nested) {
        return true;
      }
    }
    return false;
  }

  Set<String> _pendingIds() => db()
      .select('SELECT file_id FROM pending_external_deletes')
      .map((row) => row['file_id'] as String)
      .toSet();

  void _deletePending(Database txDb, Iterable<String> fileIds) {
    for (final id in fileIds) {
      txDb.execute(
        'DELETE FROM pending_external_deletes WHERE file_id = ?',
        <Object?>[id],
      );
    }
  }

  Iterable<List<T>> _chunks<T>(List<T> items) sync* {
    final size = config.batchRows < 1 ? 1 : config.batchRows;
    for (var start = 0; start < items.length; start += size) {
      final end = start + size < items.length ? start + size : items.length;
      yield items.sublist(start, end);
    }
  }

  Future<void> _yield() => Future<void>.delayed(config.yieldInterval);

  static String _signature(int size, String sha256) => '$size:$sha256';

  static String _trim(String relPath) => relPath
      .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
      .where((s) => s.isNotEmpty)
      .join('/');

  static int _depth(String rel) => '/'.allMatches(rel).length;

  static bool _isUnderAny(String rel, List<String> dirs) {
    for (final dir in dirs) {
      if (rel == dir || rel.startsWith('$dir/')) {
        return true;
      }
    }
    return false;
  }

  static bool _isRetryableLock(FileSystemException error) {
    final code = error.osError?.errorCode;
    if (Platform.isWindows) {
      // ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION.
      return code == 5 || code == 32 || code == 33;
    }
    // EACCES, EBUSY.
    return code == 13 || code == 16;
  }
}

// -----------------------------------------------------------------------------
// Pass bookkeeping and disk walk (isolate-friendly: plain data only).
// -----------------------------------------------------------------------------

final class _PassCounters {
  int added = 0;
  int modified = 0;
  int moved = 0;
  int deleted = 0;
  int unchanged = 0;
  int prunedIgnored = 0;
  String? pendingDeleteBatchId;
  int pendingDeleteCount = 0;
  bool unavailable = false;
  final Set<String> movedIds = <String>{};
  final List<String> addedFileIds = <String>[];
  final List<String> modifiedFileIds = <String>[];
  final List<ScannedFileMove> movedFiles = <ScannedFileMove>[];
  final List<String> deletedFileIds = <String>[];
  final List<String> prunedIgnoredFileIds = <String>[];
  final List<String> skippedOversizedHashPaths = <String>[];

  ScanReport toReport(List<String> nested, Duration elapsed) => ScanReport(
    added: added,
    modified: modified,
    moved: moved,
    deleted: deleted,
    unchanged: unchanged,
    prunedIgnored: prunedIgnored,
    pendingDeleteBatchId: pendingDeleteBatchId,
    pendingDeleteCount: pendingDeleteCount,
    skippedNestedVaults: (nested.toSet().toList()..sort()),
    skippedOversizedHashPaths: (skippedOversizedHashPaths.toSet().toList()
      ..sort()),
    vaultUnavailable: unavailable,
    elapsed: elapsed,
    addedFileIds: addedFileIds,
    modifiedFileIds: modifiedFileIds,
    movedFiles: movedFiles,
    deletedFileIds: deletedFileIds,
    prunedIgnoredFileIds: prunedIgnoredFileIds,
  );
}

sealed class _HashOutcome {
  const _HashOutcome();
}

final class _Hashed extends _HashOutcome {
  const _Hashed(this.sha256, this.size, this.bytes);

  final String sha256;
  final int size;

  /// Retained bytes of small text files (history reuses them).
  final Uint8List? bytes;
}

final class _HashMissing extends _HashOutcome {
  const _HashMissing();
}

final class _HashLocked extends _HashOutcome {
  const _HashLocked();
}

final class _DiskEntry {
  const _DiskEntry(this.osRelPath, this.size, this.mtimeMs);

  final String osRelPath;
  final int size;
  final int mtimeMs;
}

final class _WalkResult {
  const _WalkResult({
    required this.files,
    required this.nestedVaults,
    required this.unreadableDirs,
    required this.startReadable,
  });

  final List<_DiskEntry> files;
  final List<String> nestedVaults;
  final List<String> unreadableDirs;

  /// `false` when the start directory itself could not be listed.
  final bool startReadable;
}

/// Runs [_walkTree] off the calling isolate (SPK-FV-02: pruned sync walk in a
/// background isolate). Top-level so the closure captures only plain values.
Future<_WalkResult> _walkInIsolate(
  String rootAbs,
  String startRel,
  bool includeHidden,
  VaultRulesConfig rulesConfig,
) =>
    Isolate.run(() => _walkTree(rootAbs, startRel, includeHidden, rulesConfig));

/// Pruned, link-free walk below `rootAbs/startRel` (`INV-06`, `INV-12`).
_WalkResult _walkTree(
  String rootAbs,
  String startRel,
  bool includeHidden,
  VaultRulesConfig rulesConfig,
) {
  final matcher = VaultRulesMatcher(rulesConfig);
  final files = <_DiskEntry>[];
  final nested = <String>[];
  final unreadable = <String>[];
  var startReadable = true;
  if (startRel.isNotEmpty &&
      (_isNestedVaultDir(_ioPath(_joinRel(rootAbs, startRel))) ||
          matcher.isIgnored(startRel, isDirectory: true))) {
    return _WalkResult(
      files: files,
      nestedVaults: matcher.isIgnored(startRel, isDirectory: true)
          ? const <String>[]
          : <String>[startRel],
      unreadableDirs: unreadable,
      startReadable: true,
    );
  }
  final stack = <String>[startRel];
  while (stack.isNotEmpty) {
    final rel = stack.removeLast();
    List<FileSystemEntity> children;
    try {
      children = Directory(_ioPath(_joinRel(rootAbs, rel)))
          .listSync(followLinks: false);
    } on FileSystemException {
      if (rel == startRel) {
        startReadable = false;
      } else {
        unreadable.add(rel);
      }
      continue;
    }
    for (final child in children) {
      if (child is Link) {
        continue;
      }
      final name = _lastSegment(child.path);
      final childRel = rel.isEmpty ? name : '$rel/$name';
      if (child is Directory) {
        if (rel.isEmpty && name == FileVaultLayout.internalDirName) {
          continue;
        }
        if (!includeHidden && FileVaultLayout.isHiddenName(name)) {
          continue;
        }
        if (matcher.isIgnored(childRel, isDirectory: true)) {
          continue;
        }
        if (_isNestedVaultDir(child.path)) {
          nested.add(childRel);
          continue;
        }
        stack.add(childRel);
      } else if (child is File) {
        if (!FileVaultLayout.shouldIndex(
          childRel,
          includeHidden: includeHidden,
        )) {
          continue;
        }
        if (matcher.isIgnored(childRel, isDirectory: false)) {
          continue;
        }
        try {
          final stat = child.statSync();
          if (stat.type == FileSystemEntityType.file) {
            files.add(
              _DiskEntry(
                childRel,
                stat.size,
                stat.modified.millisecondsSinceEpoch,
              ),
            );
          }
        } on FileSystemException {
          // Vanished between list and stat: not indexed in this pass.
        }
      }
    }
  }
  return _WalkResult(
    files: files,
    nestedVaults: nested,
    unreadableDirs: unreadable,
    startReadable: startReadable,
  );
}

bool _isNestedVaultDir(String dirPath) => FileVaultMetaStore.probeSync(
  File(p.join(dirPath, FileVaultLayout.vaultJsonFileName)),
).marksVaultRoot;

FileSystemEntityType _entityType(String path) {
  try {
    return FileSystemEntity.typeSync(path, followLinks: false);
  } on FileSystemException {
    return FileSystemEntityType.notFound;
  }
}

String _joinRel(String rootAbs, String rel) {
  if (rel.isEmpty) {
    return rootAbs;
  }
  return p.joinAll(<String>[rootAbs, ...rel.split('/')]);
}

String _lastSegment(String path) {
  final slash = Platform.isWindows
      ? path.lastIndexOf(RegExp(r'[\\/]'))
      : path.lastIndexOf('/');
  return slash < 0 ? path : path.substring(slash + 1);
}

/// Windows deep paths (SPK-FV-04: `Directory.list` breaks near 258 chars)
/// go through `toExtendedLengthPath`; walked names are taken from the last
/// segment, so the prefix never reaches a relative path.
String _ioPath(String absolutePath) => rules.toExtendedLengthPath(absolutePath);
