import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../errors/blink_error.dart';
import '../models/blink_models.dart';
import '../utils/atomic_io.dart';
import '../utils/uuid_v7.dart';
import '../vault/vault_config.dart';
import '../vault/vault_schema.dart';
import 'echo_suppressor.dart';
import 'file_hashing.dart';
import 'file_vault_layout.dart';
import 'file_vault_meta.dart';
import 'file_vault_models.dart';
import 'file_vault_schema.dart';
import 'history_store.dart';
import 'path_rules.dart' as rules;
import 'trash_store.dart';
import 'vault_file_index.dart';
import 'vault_file_writer.dart';
import 'vault_scanner.dart';
import 'vault_watcher.dart';

/// Options for [FileVault.open] / [FileVault.create].
@immutable
final class FileVaultConfig {
  const FileVaultConfig({
    required this.vaultDir,
    required this.expectedChannel,
    this.deviceId,
    this.deviceName,
    this.scannerConfig = const VaultScannerConfig(),
    this.watcherConfig = const VaultWatcherConfig(),
    this.watchFactory,
    this.clock,
  });

  final Directory vaultDir;
  final BlinkChannel expectedChannel;
  final String? deviceId;
  final String? deviceName;
  final VaultScannerConfig scannerConfig;
  final VaultWatcherConfig watcherConfig;

  /// Test hook forwarded to [DefaultVaultWatcher].
  final VaultWatchStreamFactory? watchFactory;

  /// Test hook forwarded to every component.
  final VaultClock? clock;
}

/// Format 2 file-native vault (`docs/design/file-vault.md`): root `vault.json`
/// (format 2, channel lock) + `.blink/` internal directory + user files.
///
/// Coexists with the format 1 `VaultManager`; it never opens, migrates, or
/// writes into a format 1 vault (`protocol_mismatch` +
/// `vault_format_1_requires_migration`, nothing written).
final class FileVault {
  FileVault._({
    required this.config,
    required this.layout,
    required this.meta,
    required this.deviceId,
    required this.deviceName,
    required this._mainDb,
    required this._ftsDb,
  }) {
    final clock = config.clock ?? DateTime.now;
    pathLock = VaultPathLock();
    echo = DefaultEchoSuppressor(pathKey: _composedPathKey, clock: clock);
    index = VaultFileIndex(
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      logicalPath: rules.toLogicalRelPath,
      pathKey: _composedPathKey,
      clock: clock,
    );
    history = DefaultHistoryStore(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      deviceId: deviceId,
      clock: clock,
    );
    writer = DefaultVaultFileWriter(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      history: history,
      echo: echo,
      deviceName: deviceName,
      pathKey: _composedPathKey,
      clock: clock,
      pathLock: pathLock,
    );
    trash = DefaultTrashStore(
      layout: layout,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      echo: echo,
      pathKey: _composedPathKey,
      clock: clock,
      pathLock: pathLock,
    );
    scanner = DefaultVaultScanner(
      layout: layout,
      expectedMeta: meta,
      db: _requireMainDb,
      runWriteTx: _runWriteTx,
      index: index,
      history: history,
      echo: echo,
      config: config.scannerConfig,
      logicalPath: rules.toLogicalRelPath,
      clock: clock,
    );
    watcher = DefaultVaultWatcher(
      layout: layout,
      config: config.watcherConfig,
      watchFactory: config.watchFactory,
      clock: clock,
    );
  }

  static String _composedPathKey(String osRelPath) =>
      rules.canonicalKey(rules.toLogicalRelPath(osRelPath));

  final FileVaultConfig config;
  final FileVaultLayout layout;
  final FileVaultMeta meta;

  /// Per-installation UUIDv7 persisted in `vault_meta.device_id`.
  final String deviceId;
  final String deviceName;
  final Database _mainDb;
  Database _ftsDb;

  /// Shared per-`pathKey` lock serializing writer and trash operations.
  late final VaultPathLock pathLock;
  late final EchoSuppressor echo;
  late final VaultFileIndex index;
  late final HistoryStore history;
  late final VaultFileWriter writer;
  late final TrashStore trash;
  late final VaultScanner scanner;
  late final VaultWatcher watcher;

  bool _isOpen = true;
  StreamSubscription<VaultChangeBatch>? _batchSub;
  Future<void> _reconcileChain = Future<void>.value();
  final StreamController<ScanReport> _reports =
      StreamController<ScanReport>.broadcast();

  bool get isOpen => _isOpen;

  bool get isWatching => _batchSub != null;

  /// Reports of watcher-driven reconcile passes.
  Stream<ScanReport> get reconcileReports => _reports.stream;

  /// Creates a new format 2 vault in [FileVaultConfig.vaultDir] (the folder
  /// may already contain user files) and opens it.
  ///
  /// Refuses (`invalidArgument`, nothing written) when the folder already has
  /// a `vault.json` or a `.blink/` directory, or lies inside another vault.
  static Future<FileVault> create(FileVaultConfig config) async {
    final layout = FileVaultLayout(config.vaultDir);
    await _assertNotNested(layout);
    final probe = await FileVaultMetaStore.probe(layout.vaultJsonFile);
    if (probe.kind != VaultJsonKind.missing ||
        await layout.internalDir.exists()) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Folder already contains a vault (vault.json or .blink/)',
        diagnostics: const <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.vaultAlreadyExists,
            message: 'vault.json or .blink/ already present',
          ),
        ],
      );
    }
    await layout.root.create(recursive: true);
    await FileVaultMetaStore.write(
      layout.vaultJsonFile,
      FileVaultMeta.create(channel: config.expectedChannel),
    );
    return open(config);
  }

  /// Opens an existing format 2 vault. Never creates `vault.json`.
  ///
  /// Errors (all thrown as [BlinkException] before anything is written):
  /// root missing → `ioError`/`vault_unavailable`; `vault.json` missing,
  /// invalid, format 1, newer, or other channel → see
  /// [FileVaultMetaStore.load]; inside another vault → `invalidArgument`/
  /// `vault_nested`. After `.blink/` exists: db identity differs from
  /// `vault.json` → `ioError`/`vault_db_identity_mismatch`; db schema newer →
  /// `protocolMismatch`.
  static Future<FileVault> open(FileVaultConfig config) async {
    final layout = FileVaultLayout(config.vaultDir);
    if (!await layout.root.exists()) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Vault folder is missing or unavailable',
        retryable: true,
        diagnostics: const <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.vaultUnavailable,
            message: 'root directory not found',
          ),
        ],
      );
    }
    final meta = await FileVaultMetaStore.load(
      layout.vaultJsonFile,
      expectedChannel: config.expectedChannel,
    );
    await _assertNotNested(layout);

    for (final dir in layout.requiredDirectories) {
      await dir.create(recursive: true);
    }

    Database? mainDb;
    Database? ftsDb;
    try {
      mainDb = sqlite3.open(
        rules.toExtendedLengthPath(p.absolute(layout.mainDbFile.path)),
      );
      applyBlinkSqlitePragmas(mainDb);
      _validateOrInitMainDb(mainDb, meta);
      final deviceId = _resolveOrPersistDeviceId(mainDb, config.deviceId);

      ftsDb = sqlite3.open(
        rules.toExtendedLengthPath(p.absolute(layout.ftsDbFile.path)),
      );
      applyBlinkSqlitePragmas(ftsDb);
      initializeFileVaultFtsSchema(ftsDb);

      return FileVault._(
        config: config,
        layout: layout,
        meta: meta,
        deviceId: deviceId,
        deviceName: _resolveDeviceName(config.deviceName),
        mainDb: mainDb,
        ftsDb: ftsDb,
      );
    } catch (error) {
      ftsDb?.close();
      mainDb?.close();
      if (error is BlinkException) {
        rethrow;
      }
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Failed to open file vault: $error',
        cause: error,
      );
    }
  }

  /// Starts the watcher and serially feeds its batches to the scanner.
  Future<void> startWatching() async {
    _requireMainDb();
    if (_batchSub != null) {
      return;
    }
    _batchSub = watcher.batches.listen((batch) {
      _reconcileChain = _reconcileChain.then((_) async {
        if (!_isOpen) {
          return;
        }
        try {
          final report = await scanner.reconcileChanges(batch);
          if (!_reports.isClosed) {
            _reports.add(report);
          }
        } catch (error, stackTrace) {
          if (!_reports.isClosed) {
            _reports.addError(error, stackTrace);
          }
        }
      });
    });
    await watcher.start();
  }

  Future<void> stopWatching() async {
    final sub = _batchSub;
    if (sub == null) {
      return;
    }
    _batchSub = null;
    await watcher.stop();
    await sub.cancel();
    await _reconcileChain;
  }

  /// Creates an atomic `VACUUM INTO` hot snapshot (`INV-07`) into [destFile]
  /// (defaults to `.blink/db/backups/blink-<utc>.db`).
  Future<VaultBackupResult> createHotBackup({File? destFile}) async {
    final db = _requireMainDb();
    final nowUtc = (config.clock ?? DateTime.now)().toUtc();
    final target =
        destFile ??
        File(
          p.join(
            layout.backupsDir.path,
            'blink-${formatCompactUtcStamp(nowUtc)}.db',
          ),
        );
    await target.parent.create(recursive: true);
    final tempFile = siblingTempFile(target);
    try {
      final tempSqlPath = rules
          .toExtendedLengthPath(p.absolute(tempFile.path))
          .replaceAll("'", "''");
      db.execute("VACUUM INTO '$tempSqlPath';");

      final raf = await tempFile.open(mode: FileMode.append);
      try {
        await raf.flush();
      } finally {
        await raf.close();
      }

      final byteSize = await tempFile.length();
      final sha256Hex = sha256OfFileSync(tempFile);
      await atomicRenameWithRetry(tempFile, target);

      return VaultBackupResult(
        backupFile: target,
        byteSize: byteSize,
        sha256: sha256Hex,
        createdAtUtc: nowUtc,
      );
    } catch (error) {
      try {
        if (await tempFile.exists()) {
          await tempFile.delete();
        }
      } catch (_) {}
      if (error is BlinkException) {
        rethrow;
      }
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'VACUUM INTO hot backup failed: $error',
        retryable: true,
        cause: error,
      );
    }
  }

  /// Wipes only `.blink/index/` and re-initializes an empty `fts.db` schema
  /// (`INV-09`), leaving `.blink/db/blink.db` (`vault_files`, `file_privacy`,
  /// `file_revisions`, etc.) untouched.
  Future<void> resetSearchIndex() async {
    _requireMainDb();
    try {
      checkpointSqliteTruncate(_ftsDb);
    } catch (_) {}
    _ftsDb.close();
    try {
      if (await layout.indexDir.exists()) {
        for (final entity in layout.indexDir.listSync(followLinks: false)) {
          if (entity is Link) {
            await entity.delete();
          } else {
            await entity.delete(recursive: true);
          }
        }
      } else {
        await layout.indexDir.create(recursive: true);
      }
    } finally {
      final reopened = sqlite3.open(
        rules.toExtendedLengthPath(p.absolute(layout.ftsDbFile.path)),
      );
      applyBlinkSqlitePragmas(reopened);
      initializeFileVaultFtsSchema(reopened);
      _ftsDb = reopened;
    }
  }

  /// Stops watching, checkpoints both databases (`TRUNCATE`), and closes them.
  Future<void> close() async {
    if (!_isOpen) {
      return;
    }
    try {
      await stopWatching();
    } finally {
      _isOpen = false;
      try {
        checkpointSqliteTruncate(_ftsDb);
      } catch (_) {}
      try {
        checkpointSqliteTruncate(_mainDb);
      } catch (_) {}
      _ftsDb.close();
      _mainDb.close();
      await _reports.close();
    }
  }

  /// Parity alias for [close] (mirrors `VaultManager.checkpointAndClose`).
  Future<void> checkpointAndClose() => close();

  /// Read-only handle for `.blink/index/fts.db` (#70 owns its content).
  Database get ftsDatabase {
    _requireMainDb();
    return _ftsDb;
  }

  /// Main database provider handed to components.
  Database get mainDatabase => _requireMainDb();

  /// Write-transaction runner handed to components (re-entrant: nested calls
  /// join the outer transaction).
  WriteTransactionRunner get writeTransaction => _runWriteTx;

  Database _requireMainDb() {
    if (!_isOpen) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'FileVault is closed',
      );
    }
    return _mainDb;
  }

  T _runWriteTx<T>(T Function(Database db) action) {
    final db = _requireMainDb();
    if (!db.autocommit) {
      return action(db);
    }
    db.execute('BEGIN IMMEDIATE;');
    try {
      final result = action(db);
      db.execute('COMMIT;');
      return result;
    } catch (_) {
      try {
        db.execute('ROLLBACK;');
      } catch (_) {}
      rethrow;
    }
  }

  static void _validateOrInitMainDb(Database db, FileVaultMeta meta) {
    final hasMeta = db
        .select(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'vault_meta'",
        )
        .isNotEmpty;
    if (hasMeta) {
      String? value(String key) {
        final rows = db.select(
          'SELECT value FROM vault_meta WHERE key = ? LIMIT 1',
          <Object?>[key],
        );
        return rows.isEmpty ? null : rows.first['value'] as String;
      }

      final schema = int.tryParse(value('schema_version') ?? '');
      if (schema != null && schema > fileVaultSchemaVersion) {
        throw BlinkException(
          code: BlinkErrorCode.protocolMismatch,
          message:
              'Database schema_version $schema exceeds supported version '
              '$fileVaultSchemaVersion',
          diagnostics: const <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.requiresNewerBlink,
              message: 'blink.db schema is newer',
              path: '.blink/db/blink.db',
            ),
          ],
        );
      }
      final dbVaultId = value('vault_id');
      final dbChannel = value('channel');
      if ((dbVaultId != null && dbVaultId != meta.vaultId) ||
          (dbChannel != null && dbChannel != meta.channel.wireValue)) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message: '.blink/db/blink.db belongs to a different vault or channel',
          diagnostics: const <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.dbIdentityMismatch,
              message: 'vault_meta identity differs from vault.json',
              path: '.blink/db/blink.db',
            ),
          ],
        );
      }
    }

    initializeFileVaultMainSchema(db);
    db.execute('BEGIN IMMEDIATE;');
    try {
      db.execute(
        "INSERT INTO vault_meta (key, value) VALUES ('schema_version', ?) "
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
        <Object?>[fileVaultSchemaVersion.toString()],
      );
      db.execute(
        "INSERT OR IGNORE INTO vault_meta (key, value) VALUES ('format_version', ?)",
        <Object?>[fileVaultFormatVersion.toString()],
      );
      db.execute(
        "INSERT OR IGNORE INTO vault_meta (key, value) VALUES ('vault_id', ?)",
        <Object?>[meta.vaultId],
      );
      db.execute(
        "INSERT OR IGNORE INTO vault_meta (key, value) VALUES ('channel', ?)",
        <Object?>[meta.channel.wireValue],
      );
      db.execute('COMMIT;');
    } catch (_) {
      try {
        db.execute('ROLLBACK;');
      } catch (_) {}
      rethrow;
    }
  }

  static String _resolveOrPersistDeviceId(Database db, String? configured) {
    final trimmed = configured?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      db.execute(
        "INSERT INTO vault_meta (key, value) VALUES ('device_id', ?) "
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
        <Object?>[trimmed],
      );
      return trimmed;
    }
    final rows = db.select(
      "SELECT value FROM vault_meta WHERE key = 'device_id' LIMIT 1",
    );
    if (rows.isNotEmpty) {
      return rows.first['value'] as String;
    }
    final generated = generateUuidV7();
    db.execute(
      "INSERT INTO vault_meta (key, value) VALUES ('device_id', ?)",
      <Object?>[generated],
    );
    return generated;
  }

  static String _resolveDeviceName(String? configured) {
    final trimmed = configured?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      return trimmed;
    }
    try {
      final host = Platform.localHostname.trim();
      if (host.isNotEmpty) {
        return host;
      }
    } catch (_) {}
    return 'BLINK Device';
  }

  /// `INV-06`: refuse a vault folder located inside another vault (any
  /// ancestor whose `vault.json` carries a `channel`).
  static Future<void> _assertNotNested(FileVaultLayout layout) async {
    var current = p.dirname(p.absolute(layout.root.path));
    var previous = p.absolute(layout.root.path);
    while (current != previous) {
      final probe = await FileVaultMetaStore.probe(
        File(p.join(current, FileVaultLayout.vaultJsonFileName)),
      );
      if (probe.marksVaultRoot) {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message: 'Vault folder lies inside another BLINK vault',
          diagnostics: const <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: FileVaultDiagnosticCodes.nestedVault,
              message: 'an ancestor folder contains vault.json',
            ),
          ],
        );
      }
      previous = current;
      current = p.dirname(current);
    }
  }
}
