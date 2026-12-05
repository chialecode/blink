import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../errors/blink_error.dart';
import '../files/file_vault_layout.dart';
import '../utils/atomic_io.dart';
import 'migration_models.dart';

/// Reads, writes, probes, and archives `.blink/migration.json` atomically
/// (`SPK-FV-05` §6.4).
abstract final class MigrationLogStore {
  static const String migrationLogFileName = 'migration.json';
  static const String migratingDirName = 'migrating';
  static const String rollbackStagingDirName = 'rollback_staging';
  static const String migrationHistoryDirName = 'migration-history';

  static File logFile(Directory vaultDir) => File(
    p.join(
      vaultDir.path,
      FileVaultLayout.internalDirName,
      migrationLogFileName,
    ),
  );

  static Directory migratingDir(Directory vaultDir) => Directory(
    p.join(vaultDir.path, FileVaultLayout.internalDirName, migratingDirName),
  );

  static Directory rollbackStagingDir(Directory vaultDir) => Directory(
    p.join(
      vaultDir.path,
      FileVaultLayout.internalDirName,
      rollbackStagingDirName,
    ),
  );

  static Directory migrationHistoryDir(Directory vaultDir) => Directory(
    p.join(
      vaultDir.path,
      FileVaultLayout.internalDirName,
      migrationHistoryDirName,
    ),
  );

  /// Synchronous read-only probe of `.blink/migration.json`'s `phase`
  /// (never creates directories or writes anything; safe for R2 startup probe).
  static MigrationPhase? probePhaseSync(Directory vaultDir) {
    final file = logFile(vaultDir);
    try {
      if (!file.existsSync()) {
        return null;
      }
      final raw = file.readAsStringSync();
      final text = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
      final decoded = jsonDecode(text);
      if (decoded is! Map) {
        return null;
      }
      return MigrationPhase.tryParse(decoded['phase'] as String?);
    } catch (_) {
      return null;
    }
  }

  /// Reads and parses `.blink/migration.json`, or returns `null` when absent.
  static Future<MigrationLog?> read(Directory vaultDir) async {
    final file = logFile(vaultDir);
    if (!await file.exists()) {
      return null;
    }
    try {
      final raw = await file.readAsString();
      final text = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
      final decoded = jsonDecode(text);
      if (decoded is! Map) {
        throw const FormatException(
          'migration.json root must be a JSON object',
        );
      }
      return MigrationLog.fromJson(decoded.cast<String, Object?>());
    } catch (error) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Failed to read .blink/migration.json: $error',
        cause: error,
      );
    }
  }

  /// Atomically writes [log] to `.blink/migration.json` via sibling `.blink-tmp`
  /// -> `flush()` -> `rename()` (`INV-07`).
  static Future<void> write(Directory vaultDir, MigrationLog log) async {
    final encoded =
        '${const JsonEncoder.withIndent('  ').convert(log.toJson())}\n';
    await writeStringAtomically(logFile(vaultDir), encoded);
  }

  /// Deletes `.blink/migration.json` if present (used after aborting `building`).
  static Future<void> deleteIfExists(Directory vaultDir) async {
    final file = logFile(vaultDir);
    if (await file.exists()) {
      await file.delete();
    }
  }

  /// Archives `.blink/migration.json` into `.blink/migration-history/` after a
  /// rollback completes and removes the active log file. Returns the archived
  /// vault-relative path.
  static Future<String> archiveCompletedRollback(
    Directory vaultDir,
    MigrationLog log, {
    required DateTime nowUtc,
  }) async {
    final historyDir = migrationHistoryDir(vaultDir);
    await historyDir.create(recursive: true);
    final stamp = formatCompactUtcStamp(nowUtc.toUtc());
    final archiveName = 'migration-${log.migrationId}-rolled-back-$stamp.json';
    final archiveFile = File(p.join(historyDir.path, archiveName));
    final encoded =
        '${const JsonEncoder.withIndent('  ').convert(log.toJson())}\n';
    await writeStringAtomically(archiveFile, encoded);
    await deleteIfExists(vaultDir);
    return '${FileVaultLayout.internalDirName}/$migrationHistoryDirName/$archiveName';
  }
}
