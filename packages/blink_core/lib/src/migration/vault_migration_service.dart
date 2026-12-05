import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../bfm/bfm_engine.dart';
import '../errors/blink_error.dart';
import '../files/echo_suppressor.dart';
import '../files/file_derivation_engine.dart';
import '../files/file_hashing.dart';
import '../files/file_link_service.dart';
import '../files/file_privacy_service.dart';
import '../files/file_vault_derivation_models.dart';
import '../files/file_vault_layout.dart';
import '../files/file_vault_meta.dart';
import '../files/file_vault_models.dart';
import '../files/file_vault_schema.dart';
import '../files/file_vault_search.dart';
import '../files/history_store.dart';
import '../files/path_rules.dart' as rules;
import '../files/vault_file_index.dart';
import '../files/vault_file_writer.dart';
import '../models/blink_models.dart';
import '../search/fts_search_service.dart';
import '../storage/blob_store.dart';
import '../sync/file_sync_schema.dart';
import '../utils/atomic_io.dart';
import '../utils/hlc.dart';
import '../utils/uuid_v7.dart';
import '../vault/vault_schema.dart';
import 'migration_log_store.dart';
import 'migration_mapper.dart';
import 'migration_models.dart';

/// Orchestrates M5 format 1 (database-as-source-of-truth) -> format 2
/// (file-native vault) dry-run rehearsal, `VACUUM INTO` hot backup, staged
/// build with 6 verification fences, idempotent commit & crash recovery
/// (`C-01`..`C-10`), 5-gate 30-day rollback (`R-01`..`R-08`), and confirmed
/// `.blink/legacy/` cleanup (`docs/design/file-vault.md` §10, `SPK-FV-05`).
final class VaultMigrationService {
  const VaultMigrationService();

  static const BfmEngine _bfm = BfmEngine();

  static const Set<String> _format1InternalTopDirs = <String>{
    'db',
    'index',
    'blobs',
    'mirror',
  };

  static const Set<String> _androidCoRootTopDirs = <String>{'settings', 'run'};

  // ---------------------------------------------------------------------------
  // Status inspection (read-only)
  // ---------------------------------------------------------------------------

  /// Read-only inspection of current vault format, active migration log,
  /// 30-day rollback eligibility, and `.blink/legacy/` archive size.
  Future<VaultMigrationStatusSnapshot> inspectStatus({
    required Directory vaultDir,
    required BlinkChannel expectedChannel,
    required String localDeviceId,
    DateTime? nowUtc,
    bool exclusiveIdle = true,
  }) async {
    final layout = FileVaultLayout(vaultDir);
    final probe = await FileVaultMetaStore.probe(layout.vaultJsonFile);
    final activeLog = await MigrationLogStore.read(vaultDir);
    final needsRecovery =
        activeLog != null &&
        (activeLog.phase == MigrationPhase.building ||
            activeLog.phase == MigrationPhase.committing ||
            activeLog.phase == MigrationPhase.rollingBack);

    final legacyExists = await layout.legacyDir.exists();
    final legacyBytes = legacyExists
        ? _computeDirectorySizeSync(layout.legacyDir)
        : 0;

    RollbackEligibility? rollbackEligibility;
    if (activeLog != null && activeLog.phase == MigrationPhase.done) {
      rollbackEligibility = await checkRollbackEligibility(
        vaultDir: vaultDir,
        localDeviceId: localDeviceId,
        nowUtc: nowUtc,
        exclusiveIdle: exclusiveIdle,
      );
    }

    return VaultMigrationStatusSnapshot(
      vaultJsonKind: probe.kind,
      formatVersion: probe.formatVersion,
      schemaVersion: probe.schemaVersion,
      activeLog: activeLog,
      rollbackEligibility: rollbackEligibility,
      hasLegacyArchive: legacyExists,
      legacyArchiveBytes: legacyBytes,
      needsRecovery: needsRecovery,
    );
  }

  // ---------------------------------------------------------------------------
  // Dry-run rehearsal (strictly read-only, zero mutations in vaultDir)
  // ---------------------------------------------------------------------------

  /// Read-only rehearsal of migrating a format 1 vault to format 2.
  ///
  /// Copies `db/blink.db` (and any WAL/SHM sidecars) to an isolated system temp
  /// directory before inspecting so [MigrationConfig.vaultDir] receives zero
  /// disk writes or WAL sidecar mutations (`SPK-FV-05` R4 / §6.4).
  Future<MigrationDryRunReport> dryRun(MigrationConfig config) async {
    final now = (config.clock ?? DateTime.now)();
    final tzOffsetMinutes = config.effectiveTzOffsetMinutes(now);
    final layout = FileVaultLayout(config.vaultDir);

    final vaultMeta = await _requireFormat1Vault(
      layout,
      expectedChannel: config.expectedChannel,
    );

    final warnings = <MigrationWarning>[];
    if (await _hasNestedVaultAncestor(layout)) {
      warnings.add(
        const MigrationWarning(
          code: MigrationDiagnosticCodes.nestedVaultConflict,
          message: '当前数据文件夹位于另一个 BLINK 数据文件夹内，无法迁移。',
          blocking: true,
        ),
      );
    }
    _checkTargetFoldersForNestedVaults(layout, config.folders, warnings);

    final tempScratch = await Directory.systemTemp.createTemp(
      'blink_mig_dryrun_',
    );
    Database? scratchDb;
    try {
      final dbCopy = await _copyFormat1DbToScratch(layout.root, tempScratch);
      scratchDb = sqlite3.open(rules.toExtendedLengthPath(dbCopy.path));
      applyBlinkSqlitePragmas(scratchDb);

      final draftResult = _flushEditorDraftsInDb(
        scratchDb,
        nowUtc: now.toUtc(),
        deviceId: _resolveDeviceIdFromDb(scratchDb, config.localDeviceId),
      );
      warnings.addAll(draftResult.warnings);

      final plan = _buildMigrationPlanFromDb(
        sourceDb: scratchDb,
        vaultDir: layout.root,
        folders: config.folders,
        tzOffsetMinutes: tzOffsetMinutes,
        isAndroidCoRooted: config.isAndroidCoRooted,
        verifyBlobHashes: true,
      );
      warnings.addAll(plan.warnings);

      if (plan.pendingOutboxCount > 0) {
        warnings.add(
          MigrationWarning(
            code: MigrationDiagnosticCodes.pendingOutboxOps,
            message: '存在 ${plan.pendingOutboxCount} 条尚未同步的旧格式修改，建议先同步所有设备后再迁移。',
            blocking: false,
          ),
        );
      }

      final dbBytes = await File(p.join(layout.root.path, 'db', 'blink.db'))
          .length();
      final estimatedBytes =
          dbBytes + plan.estimatedOutputBytes + plan.estimatedHistoryBytes;
      final requiredFreeBytes =
          (estimatedBytes * migrationDiskSpaceMultiplier).ceil() +
          migrationDiskSpaceOverheadBytes;

      int? availableBytes;
      if (config.availableDiskBytesProvider != null) {
        availableBytes = await config.availableDiskBytesProvider!(layout.root);
        if (availableBytes != null && availableBytes < requiredFreeBytes) {
          warnings.add(
            MigrationWarning(
              code: MigrationDiagnosticCodes.storageFull,
              message:
                  '可用磁盘空间不足（可用 $availableBytes 字节，需要至少 $requiredFreeBytes 字节）。',
              blocking: true,
            ),
          );
        }
      }

      return MigrationDryRunReport(
        vaultId: vaultMeta.vaultId,
        channel: vaultMeta.channel,
        fromFormat: vaultMeta.formatVersion,
        fromSchemaVersion: vaultMeta.schemaVersion,
        memoCount: plan.memoCount,
        noteCount: plan.noteCount,
        conflictCopyCount: plan.conflictCopyCount,
        trashedEntryCount: plan.trashedEntries.length,
        attachmentCount: plan.activeBlobs.length,
        trashedAttachmentCount: plan.trashedBlobs.length,
        missingBlobCount: plan.missingBlobs.length,
        unreferencedBlobCount: plan.unreferencedBlobPaths.length,
        draftCount: draftResult.flushedCount + draftResult.staleCount,
        pendingOutboxCount: plan.pendingOutboxCount,
        brokenOrTrashedLinkCount: plan.brokenOrTrashedLinkCount,
        privateTagAppendCount: plan.privateTagAppendCount,
        linksRewrittenCount: plan.linksRewrittenCount,
        estimatedBytesRequired: estimatedBytes,
        requiredFreeDiskBytes: requiredFreeBytes,
        availableFreeDiskBytes: availableBytes,
        targetFolders: plan.targetFolders.toList()..sort(),
        renames: plan.renames,
        rewrites: plan.rewrites,
        unreferencedBlobPaths: plan.unreferencedBlobPaths,
        warnings: warnings,
      );
    } finally {
      try {
        scratchDb?.close();
      } catch (_) {}
      await _bestEffortDeleteDir(tempScratch);
    }
  }

  // ---------------------------------------------------------------------------
  // Execute format 1 -> format 2 migration
  // ---------------------------------------------------------------------------

  /// Executes the full format 1 -> format 2 migration with draft flush,
  /// `VACUUM INTO` hot backup, snapshot-only staged build (R4), 6 verification
  /// fences, and idempotent commit ops (`C-01`..`C-10`).
  Future<MigrationResult> migrate(
    MigrationConfig config, {
    void Function(MigrationProgress progress)? onProgress,
  }) async {
    final clock = config.clock ?? DateTime.now;
    final startTime = clock();
    final startUtc = startTime.toUtc();
    final tzOffsetMinutes = config.effectiveTzOffsetMinutes(startTime);
    final layout = FileVaultLayout(config.vaultDir);
    final faultHook = config.faultHook;

    void emit(
      MigrationProgressStage stage,
      double fraction,
      String message, {
      int completed = 0,
      int total = 0,
    }) {
      onProgress?.call(
        MigrationProgress(
          stage: stage,
          fraction: fraction,
          message: message,
          completedItems: completed,
          totalItems: total,
        ),
      );
    }

    // Refuse if another commit/rollback is already in flight.
    final existingLog = await MigrationLogStore.read(layout.root);
    if (existingLog != null) {
      if (existingLog.phase == MigrationPhase.building) {
        await _bestEffortDeleteDir(MigrationLogStore.migratingDir(layout.root));
        await MigrationLogStore.deleteIfExists(layout.root);
      } else if (existingLog.phase == MigrationPhase.committing ||
          existingLog.phase == MigrationPhase.rollingBack) {
        throw BlinkException(
          code: BlinkErrorCode.invalidArgument,
          message:
              'Previous migration is in phase "${existingLog.phase.wireValue}"; '
              'call recoverInterruptedMigration() first.',
          diagnostics: const <BlinkDiagnostic>[
            BlinkDiagnostic(
              code: MigrationDiagnosticCodes.migrationInProgress,
              message: 'interrupted migration requires recovery',
            ),
          ],
        );
      }
    }

    final vaultMeta = await _requireFormat1Vault(
      layout,
      expectedChannel: config.expectedChannel,
    );

    // Unconditional read-only preflight before opening or mutating source DB
    // (`INV-06` nested vault check, Blob SHA-256 verification, and optional
    // disk-space check): any blocking error exits with zero disk writes.
    final preview = await dryRun(config);
    if (!preview.canProceed) {
      final blocking = preview.blockingIssues;
      final firstBlocker = blocking.first;
      final errorCode = switch (firstBlocker.code) {
        MigrationDiagnosticCodes.storageFull => BlinkErrorCode.storageFull,
        MigrationDiagnosticCodes.nestedVaultConflict =>
          BlinkErrorCode.invalidArgument,
        _ => BlinkErrorCode.ioError,
      };
      throw BlinkException(
        code: errorCode,
        message: firstBlocker.message,
        diagnostics: <BlinkDiagnostic>[
          for (final blocker in blocking)
            BlinkDiagnostic(
              code: blocker.code,
              message: blocker.message,
              path: blocker.subjectPath,
            ),
        ],
      );
    }

    // -------------------------------------------------------------------------
    // Step 2: Pause, flush editor_drafts, VACUUM INTO hot backup, close source DB (R4)
    // -------------------------------------------------------------------------
    emit(MigrationProgressStage.flushingDrafts, 0.08, '正在落盘未保存草稿…');

    final sourceDbPath = p.join(layout.root.path, 'db', 'blink.db');
    final stamp = formatCompactUtcStamp(startUtc);
    final backupDbFileName = 'blink-pre-format2-$stamp.db';
    final backupVaultJsonFileName = 'vault-pre-format2-$stamp.json';
    final sourceBackupsDir = Directory(
      p.join(layout.root.path, 'db', 'backups'),
    );
    await sourceBackupsDir.create(recursive: true);

    final backupDbInSource = File(
      p.join(sourceBackupsDir.path, backupDbFileName),
    );
    final backupVaultJsonInSource = File(
      p.join(sourceBackupsDir.path, backupVaultJsonFileName),
    );

    late final String deviceId;
    late final String deviceName;
    late final _DraftFlushSummary draftSummary;
    late final String snapshotDbSha256;
    late final String vaultJsonF1Sha256;
    late final int latestOplogSeq;

    final sourceDb = sqlite3.open(rules.toExtendedLengthPath(sourceDbPath));
    try {
      applyBlinkSqlitePragmas(sourceDb);
      deviceId = _resolveDeviceIdFromDb(sourceDb, config.localDeviceId);
      deviceName = _resolveDeviceName(config.localDeviceName);
      draftSummary = _flushEditorDraftsInDb(
        sourceDb,
        nowUtc: startUtc,
        deviceId: deviceId,
        recordSyncOps: true,
      );
      if (draftSummary.flushedCount > 0) {
        // Keep format 1 `index/fts.db` strictly in sync with flushed drafts
        // (`INV-03`) in case `building` aborts (`C-01`) or a zero-delta 30-day
        // rollback restores format 1 directly.
        await _rebuildFormat1FtsIndex(layout.root, sourceDb);
      }

      latestOplogSeq = _readMaxOplogSeq(sourceDb);

      emit(MigrationProgressStage.backingUp, 0.18, '正在创建迁移前原子热备份…');
      final tmpSnap = siblingTempFile(backupDbInSource);
      try {
        final escapedTmp = rules
            .toExtendedLengthPath(p.absolute(tmpSnap.path))
            .replaceAll("'", "''");
        sourceDb.execute("VACUUM INTO '$escapedTmp';");
        final raf = await tmpSnap.open(mode: FileMode.append);
        try {
          await raf.flush();
        } finally {
          await raf.close();
        }
        snapshotDbSha256 = sha256OfFileSync(tmpSnap);
        await atomicRenameWithRetry(tmpSnap, backupDbInSource);
      } catch (error) {
        await _bestEffortDeleteFile(tmpSnap);
        rethrow;
      }

      final f1VaultBytes = await layout.vaultJsonFile.readAsBytes();
      vaultJsonF1Sha256 = sha256OfBytes(f1VaultBytes);
      await writeBytesAtomically(backupVaultJsonInSource, f1VaultBytes);

      // R4: Checkpoint TRUNCATE and immediately close source DB before building.
      try {
        checkpointSqliteTruncate(sourceDb);
      } catch (_) {}
    } finally {
      sourceDb.close();
    }

    // -------------------------------------------------------------------------
    // Step 3: Build in `.blink/migrating/` reading ONLY the immutable snapshot (R4)
    // -------------------------------------------------------------------------
    emit(MigrationProgressStage.building, 0.25, '正在暂存目录构建文件即正本结构…');

    final migrationId = generateUuidV7(timestamp: startUtc);
    final migratingDir = MigrationLogStore.migratingDir(layout.root);
    await _bestEffortDeleteDir(migratingDir);
    await migratingDir.create(recursive: true);

    final v2Meta = FileVaultMeta(
      formatVersion: fileVaultFormatVersion,
      schemaVersion: fileVaultSchemaVersion,
      vaultId: vaultMeta.vaultId,
      channel: vaultMeta.channel,
      createdAtUtc: vaultMeta.createdAtUtc,
    );
    final v2JsonText = FileVaultMetaStore.encode(v2Meta);
    final v2JsonBytes = Uint8List.fromList(utf8.encode(v2JsonText));
    final v2JsonSha256 = sha256OfBytes(v2JsonBytes);

    final backupInfo = MigrationBackupInfo(
      snapshotDbRelPath: '.blink/db/backups/$backupDbFileName',
      snapshotDbSha256: snapshotDbSha256,
      vaultJsonF1RelPath: '.blink/db/backups/$backupVaultJsonFileName',
      vaultJsonF1Sha256: vaultJsonF1Sha256,
      vaultJsonV2Sha256: v2JsonSha256,
    );

    final buildingLog = MigrationLog(
      migrationId: migrationId,
      vaultId: vaultMeta.vaultId,
      channel: vaultMeta.channel,
      fromSchemaVersion: vaultMeta.schemaVersion,
      phase: MigrationPhase.building,
      startedAtUtc: startUtc,
      migrationTzOffsetMinutes: tzOffsetMinutes,
      isAndroidCoRooted: config.isAndroidCoRooted,
      migratedFromOplogSeq: latestOplogSeq,
      migratedByDeviceId: deviceId,
      backup: backupInfo,
      counts: MigrationCounts.zero,
    );
    await MigrationLogStore.write(layout.root, buildingLog);

    final stagedLayout = FileVaultLayout(migratingDir);
    for (final dir in stagedLayout.requiredDirectories) {
      await dir.create(recursive: true);
    }

    // Copy pre-migration backups into staged `.blink/db/backups/` so they live
    // permanently under `.blink/db/backups/` after commit.
    await writeBytesAtomically(
      File(p.join(stagedLayout.backupsDir.path, backupDbFileName)),
      await backupDbInSource.readAsBytes(),
    );
    await writeBytesAtomically(
      File(p.join(stagedLayout.backupsDir.path, backupVaultJsonFileName)),
      await backupVaultJsonInSource.readAsBytes(),
    );

    // Stage Android co-rooted settings/run backup if applicable (`SPK-FV-05` #11).
    if (config.isAndroidCoRooted) {
      await _copyAndroidSettingsBackupToStage(layout.root, migratingDir);
    }

    // Write staged `vault.json.v2` (NOT named `vault.json` inside staging).
    final stagedVaultJsonV2 = File(p.join(migratingDir.path, 'vault.json.v2'));
    await writeBytesAtomically(stagedVaultJsonV2, v2JsonBytes);

    // Copy snapshot DB to a temp scratch file so reading NEVER touches the
    // real backup file or creates `-wal`/`-shm` inside vaultDir (R4).
    final readScratchDir = await Directory.systemTemp.createTemp(
      'blink_mig_snap_',
    );
    Database? snapDb;
    Database? stagedMainDb;
    Database? stagedFtsDb;

    final allWarnings = <MigrationWarning>[...draftSummary.warnings];
    late final _MigrationPlan plan;
    late final List<MigratedFileManifestEntry> manifest;
    late final MigrationCounts finalCounts;

    try {
      final snapCopyFile = File(p.join(readScratchDir.path, 'snapshot.db'));
      await backupDbInSource.copy(snapCopyFile.path);
      snapDb = sqlite3.open(
        rules.toExtendedLengthPath(snapCopyFile.path),
        mode: OpenMode.readOnly,
      );

      plan = _buildMigrationPlanFromDb(
        sourceDb: snapDb,
        vaultDir: layout.root,
        folders: config.folders,
        tzOffsetMinutes: tzOffsetMinutes,
        isAndroidCoRooted: config.isAndroidCoRooted,
        verifyBlobHashes: true,
      );
      allWarnings.addAll(plan.warnings);

      final blocking = plan.warnings.where((w) => w.blocking).toList();
      if (blocking.isNotEmpty) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message: blocking.first.message,
          diagnostics: <BlinkDiagnostic>[
            for (final w in blocking)
              BlinkDiagnostic(
                code: w.code,
                message: w.message,
                path: w.subjectPath,
              ),
          ],
        );
      }

      // Open staged format 2 main & FTS databases.
      stagedMainDb = sqlite3.open(
        rules.toExtendedLengthPath(p.absolute(stagedLayout.mainDbFile.path)),
      );
      applyBlinkSqlitePragmas(stagedMainDb);
      initializeFileVaultMainSchema(stagedMainDb);
      initializeFileSyncSchema(stagedMainDb);
      _initializeRetainedFormat1SupportTables(stagedMainDb);

      stagedFtsDb = sqlite3.open(
        rules.toExtendedLengthPath(p.absolute(stagedLayout.ftsDbFile.path)),
      );
      applyBlinkSqlitePragmas(stagedFtsDb);
      initializeFileVaultFtsSchema(stagedFtsDb);

      // Write `vault_meta` identity rows.
      stagedMainDb.execute('BEGIN IMMEDIATE;');
      try {
        void putMeta(String k, String v) {
          stagedMainDb!.execute(
            'INSERT INTO vault_meta (key, value) VALUES (?, ?) '
            'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
            <Object?>[k, v],
          );
        }

        putMeta('format_version', fileVaultFormatVersion.toString());
        putMeta('schema_version', fileVaultSchemaVersion.toString());
        putMeta('vault_id', vaultMeta.vaultId);
        putMeta('channel', vaultMeta.channel.wireValue);
        putMeta('device_id', deviceId);
        putMeta('migrated_by_device_id', deviceId);
        putMeta('migration_id', migrationId);
        stagedMainDb.execute('COMMIT;');
      } catch (_) {
        stagedMainDb.execute('ROLLBACK;');
        rethrow;
      }

      T runStagedTx<T>(T Function(Database db) action) {
        if (!stagedMainDb!.autocommit) {
          return action(stagedMainDb);
        }
        stagedMainDb.execute('BEGIN IMMEDIATE;');
        try {
          final res = action(stagedMainDb);
          stagedMainDb.execute('COMMIT;');
          return res;
        } catch (_) {
          try {
            stagedMainDb.execute('ROLLBACK;');
          } catch (_) {}
          rethrow;
        }
      }

      String composedKey(String osRelPath) =>
          rules.canonicalKey(rules.toLogicalRelPath(osRelPath));

      final stagedIndex = VaultFileIndex(
        db: () => stagedMainDb!,
        runWriteTx: runStagedTx,
        logicalPath: rules.toLogicalRelPath,
        pathKey: composedKey,
        clock: clock,
      );
      final stagedHistory = DefaultHistoryStore(
        layout: stagedLayout,
        db: () => stagedMainDb!,
        runWriteTx: runStagedTx,
        deviceId: deviceId,
        clock: clock,
      );
      final stagedSearch = SqliteFileVaultSearchService(
        mainDb: () => stagedMainDb!,
        ftsDb: () => stagedFtsDb!,
        foldersProvider: () => config.folders,
      );
      final stagedEcho = DefaultEchoSuppressor(
        pathKey: composedKey,
        clock: clock,
      );
      final stagedPathLock = VaultPathLock();
      final stagedWriter = DefaultVaultFileWriter(
        layout: stagedLayout,
        db: () => stagedMainDb!,
        runWriteTx: runStagedTx,
        index: stagedIndex,
        history: stagedHistory,
        echo: stagedEcho,
        deviceName: deviceName,
        pathKey: composedKey,
        clock: clock,
        pathLock: stagedPathLock,
      );
      final stagedPrivacy = DefaultFilePrivacyService(
        layout: stagedLayout,
        db: () => stagedMainDb!,
        runWriteTx: runStagedTx,
        index: stagedIndex,
        writer: stagedWriter,
        echo: stagedEcho,
        search: stagedSearch,
        bfm: _bfm,
        clock: clock,
      );
      final stagedLinks = DefaultFileLinkService(
        layout: stagedLayout,
        db: () => stagedMainDb!,
        runWriteTx: runStagedTx,
        index: stagedIndex,
        writer: stagedWriter,
        history: stagedHistory,
        echo: stagedEcho,
        pathLock: stagedPathLock,
        bfm: _bfm,
        clock: clock,
      );
      final stagedDerivations = DefaultFileDerivationEngine(
        layout: stagedLayout,
        db: () => stagedMainDb!,
        runWriteTx: runStagedTx,
        index: stagedIndex,
        bfm: _bfm,
        privacy: stagedPrivacy,
        links: stagedLinks,
        search: stagedSearch,
        resetSearchIndex: () async {
          stagedSearch.runBatchSync((batch) => batch.clearAll());
        },
      );

      final manifestList = <MigratedFileManifestEntry>[];
      final entryFileIdByLegacyId = <String, String>{};
      final blobFileIdBySha = <String, String>{};
      final totalBuildItems =
          plan.activeBlobs.length +
          plan.trashedBlobs.length +
          plan.activeEntries.length +
          plan.trashedEntries.length;
      var builtItems = 0;

      // 3a. Materialize active blobs into staged root.
      for (final blob in plan.activeBlobs) {
        final srcFile = File(
          p.joinAll(<String>[
            layout.root.path,
            ...blob.storageRelPath.split('/'),
          ]),
        );
        final dstFile = stagedLayout.fileOf(blob.targetRelPath);
        await _copyFileVerified(
          srcFile,
          dstFile,
          expectedSha256: blob.sha256,
          expectedByteSize: blob.byteSize,
        );
        final stat = dstFile.statSync();
        final fileId = blob.fileId;
        blobFileIdBySha[blob.sha256] = fileId;

        stagedIndex.insert(
          NewVaultFile(
            fileId: fileId,
            osRelPath: blob.targetRelPath,
            byteSize: blob.byteSize,
            mtimeMs: stat.modified.toUtc().millisecondsSinceEpoch,
            contentSha256: blob.sha256,
            createdAt: blob.createdAtOffset,
          ),
        );
        stagedHistory.recordBinaryVersion(
          fileId: fileId,
          sha256: blob.sha256,
          byteSize: blob.byteSize,
          origin: RevisionOrigin.migration,
          seenAt: startUtc,
        );
        if (blob.isPrivateReferenced) {
          _upsertFilePrivacyDirect(
            stagedMainDb,
            fileId: fileId,
            level: PrivacyLevel.private,
            source: FilePrivacySource.referenced,
            updatedAtIso: startUtc.toIso8601String(),
          );
        }
        _seedFileSyncMeta(
          stagedMainDb,
          fileId: fileId,
          relPath: blob.targetRelPath,
          sha256: blob.sha256,
          mimeType: blob.mimeType,
          nowIso: startUtc.toIso8601String(),
        );
        manifestList.add(
          MigratedFileManifestEntry(
            relPath: blob.targetRelPath,
            fileId: fileId,
            legacyBlobSha256: blob.sha256,
            initialSha256: blob.sha256,
            kind: blob.isSourceFile
                ? MigratedFileKind.source
                : MigratedFileKind.attachment,
            isPrivate: blob.isPrivateReferenced,
          ),
        );
        builtItems++;
      }

      // 3b. Materialize trash-only blobs into staged `.blink/trash/`.
      for (final blob in plan.trashedBlobs) {
        final srcFile = File(
          p.joinAll(<String>[
            layout.root.path,
            ...blob.storageRelPath.split('/'),
          ]),
        );
        final trashFile = File(
          stagedLayout
              .trashEntityFor(blob.trashRelPath!, isDirectory: false)
              .path,
        );
        await _copyFileVerified(
          srcFile,
          trashFile,
          expectedSha256: blob.sha256,
          expectedByteSize: blob.byteSize,
        );
        final stat = trashFile.statSync();
        final fileId = blob.fileId;
        blobFileIdBySha[blob.sha256] = fileId;

        stagedIndex.insert(
          NewVaultFile(
            fileId: fileId,
            osRelPath: blob.targetRelPath,
            byteSize: blob.byteSize,
            mtimeMs: stat.modified.toUtc().millisecondsSinceEpoch,
            contentSha256: blob.sha256,
            createdAt: blob.createdAtOffset,
          ),
        );
        stagedIndex.markDeleted(fileId, at: blob.deletedAtUtc);
        stagedHistory.recordBinaryVersion(
          fileId: fileId,
          sha256: blob.sha256,
          byteSize: blob.byteSize,
          origin: RevisionOrigin.migration,
          seenAt: startUtc,
        );
        if (blob.isPrivateReferenced) {
          _upsertFilePrivacyDirect(
            stagedMainDb,
            fileId: fileId,
            level: PrivacyLevel.private,
            source: FilePrivacySource.referenced,
            updatedAtIso: startUtc.toIso8601String(),
          );
        }
        _insertTrashItemRow(
          stagedMainDb,
          fileId: fileId,
          originalRelPath: blob.targetRelPath,
          trashRelPath: blob.trashRelPath!,
          byteSize: blob.byteSize,
          contentSha256: blob.sha256,
          deletedAtUtc: blob.deletedAtUtc!,
        );
        builtItems++;
      }

      // C-01 fault injection hook: mid-building after writing staging artifacts.
      faultHook?.call('C-01');

      // 3c. Materialize active entries (memos, notes, open conflict copies).
      for (final entry in plan.activeEntries) {
        final bytes = Uint8List.fromList(utf8.encode(entry.transformedBodyMd));
        final sha = sha256OfBytes(bytes);
        final dstFile = stagedLayout.fileOf(entry.targetRelPath);
        await writeBytesAtomically(dstFile, bytes);
        final stat = dstFile.statSync();

        entryFileIdByLegacyId[entry.legacyId] = entry.fileId;
        stagedIndex.insert(
          NewVaultFile(
            fileId: entry.fileId,
            osRelPath: entry.targetRelPath,
            byteSize: bytes.length,
            mtimeMs: stat.modified.toUtc().millisecondsSinceEpoch,
            contentSha256: sha,
            createdAt: entry.createdAtOffset,
            legacyEntryId: entry.legacyId,
          ),
        );
        await stagedHistory.recordTextVersion(
          fileId: entry.fileId,
          bytes: bytes,
          origin: RevisionOrigin.migration,
          sha256: sha,
          seenAt: startUtc,
        );
        if (entry.privacyLevel == PrivacyLevel.private) {
          _upsertFilePrivacyDirect(
            stagedMainDb,
            fileId: entry.fileId,
            level: PrivacyLevel.private,
            source: FilePrivacySource.tag,
            updatedAtIso: startUtc.toIso8601String(),
          );
        }
        _seedFileSyncMeta(
          stagedMainDb,
          fileId: entry.fileId,
          relPath: entry.targetRelPath,
          sha256: sha,
          mimeType: 'text/markdown',
          migrationBaseSha256: sha,
          nowIso: startUtc.toIso8601String(),
        );
        _preserveTaskFocusDates(
          stagedMainDb,
          fileId: entry.fileId,
          transformedBodyMd: entry.transformedBodyMd,
          prependedLineOffset: entry.prependedLineOffset,
          legacyTasks: entry.legacyTasks,
          nowIso: startUtc.toIso8601String(),
        );
        manifestList.add(
          MigratedFileManifestEntry(
            relPath: entry.targetRelPath,
            fileId: entry.fileId,
            legacyEntryId: entry.legacyId,
            initialSha256: sha,
            kind: entry.manifestKind,
            isPrivate: entry.privacyLevel == PrivacyLevel.private,
          ),
        );
        builtItems++;
        if (totalBuildItems > 0 && builtItems % 25 == 0) {
          emit(
            MigrationProgressStage.building,
            0.25 + 0.35 * (builtItems / totalBuildItems),
            '正在写入文件 ($builtItems / $totalBuildItems)…',
            completed: builtItems,
            total: totalBuildItems,
          );
        }
      }

      // 3d. Materialize trashed entries into staged `.blink/trash/`.
      for (final entry in plan.trashedEntries) {
        final bytes = Uint8List.fromList(utf8.encode(entry.transformedBodyMd));
        final sha = sha256OfBytes(bytes);
        final trashFile = File(
          stagedLayout
              .trashEntityFor(entry.trashRelPath!, isDirectory: false)
              .path,
        );
        await writeBytesAtomically(trashFile, bytes);
        final stat = trashFile.statSync();

        entryFileIdByLegacyId[entry.legacyId] = entry.fileId;
        stagedIndex.insert(
          NewVaultFile(
            fileId: entry.fileId,
            osRelPath: entry.targetRelPath,
            byteSize: bytes.length,
            mtimeMs: stat.modified.toUtc().millisecondsSinceEpoch,
            contentSha256: sha,
            createdAt: entry.createdAtOffset,
            legacyEntryId: entry.legacyId,
          ),
        );
        stagedIndex.markDeleted(entry.fileId, at: entry.deletedAtUtc);
        await stagedHistory.recordTextVersion(
          fileId: entry.fileId,
          bytes: bytes,
          origin: RevisionOrigin.migration,
          sha256: sha,
          seenAt: startUtc,
        );
        if (entry.privacyLevel == PrivacyLevel.private) {
          _upsertFilePrivacyDirect(
            stagedMainDb,
            fileId: entry.fileId,
            level: PrivacyLevel.private,
            source: FilePrivacySource.tag,
            updatedAtIso: startUtc.toIso8601String(),
          );
        }
        _insertTrashItemRow(
          stagedMainDb,
          fileId: entry.fileId,
          originalRelPath: entry.targetRelPath,
          trashRelPath: entry.trashRelPath!,
          byteSize: bytes.length,
          contentSha256: sha,
          deletedAtUtc: entry.deletedAtUtc!,
        );
        builtItems++;
      }

      // 3e. Copy preserved metadata: `sync_devices`, `sync_conflicts`,
      //     `sync_state`, `raw_sources`, `raw_annotations`, `ai_*`.
      _copyPreservedSyncAndStructuredTables(
        sourceDb: snapDb,
        targetDb: stagedMainDb,
        entryFileIdByLegacyId: entryFileIdByLegacyId,
        migratedFromOplogSeq: latestOplogSeq,
        nowIso: startUtc.toIso8601String(),
      );

      // 3f. Run #70 FileDerivationEngine to populate `file_headings`,
      //     `file_tags`, `file_tasks`, `file_links`, referenced `file_privacy`,
      //     and `fts_normal` / `fts_private` + `fts_doc_map`.
      emit(MigrationProgressStage.building, 0.65, '正在重建派生索引与全文检索…');
      await stagedDerivations.rebuildAll();

      // Ensure private-referenced blobs explicitly retain `referenced` privacy
      // even when referenced via a trashed entry or legacy link.
      for (final blob in plan.activeBlobs) {
        if (blob.isPrivateReferenced) {
          _upsertFilePrivacyDirect(
            stagedMainDb,
            fileId: blob.fileId,
            level: PrivacyLevel.private,
            source: FilePrivacySource.referenced,
            updatedAtIso: startUtc.toIso8601String(),
          );
        }
      }

      // -----------------------------------------------------------------------
      // Step 3g: Execute all 6 Verification Fences (`SPK-FV-05` §6.4)
      // -----------------------------------------------------------------------
      emit(MigrationProgressStage.verifying, 0.78, '正在执行 6 项完整性与隐私校验栅栏…');
      await _verifySixFences(
        stagedLayout: stagedLayout,
        stagedMainDb: stagedMainDb,
        stagedFtsDb: stagedFtsDb,
        stagedVaultJsonV2: stagedVaultJsonV2,
        expectedV2Sha256: v2JsonSha256,
        plan: plan,
      );

      // Fence 6b: checkpoint TRUNCATE and close both staged databases before commit.
      checkpointSqliteTruncate(stagedFtsDb);
      checkpointSqliteTruncate(stagedMainDb);
      stagedFtsDb.close();
      stagedFtsDb = null;
      stagedMainDb.close();
      stagedMainDb = null;
      snapDb.close();
      snapDb = null;

      manifest = manifestList;
      finalCounts = MigrationCounts(
        activeEntries: plan.activeEntries.length,
        trashedEntries: plan.trashedEntries.length,
        conflictCopies: plan.conflictCopyCount,
        materializedBlobs: plan.activeBlobs.length + plan.trashedBlobs.length,
        missingBlobs: plan.missingBlobs.length,
        draftsFlushed: draftSummary.flushedCount,
        linksRewritten: plan.linksRewrittenCount,
        privateTagsAppended: plan.privateTagAppendCount,
      );
    } catch (error) {
      try {
        stagedFtsDb?.close();
      } catch (_) {}
      try {
        stagedMainDb?.close();
      } catch (_) {}
      try {
        snapDb?.close();
      } catch (_) {}
      await _bestEffortDeleteDir(readScratchDir);
      // Do NOT clean staging if a C-01 simulated crash was injected so recovery
      // tests can inspect the crashed state before calling recoverInterruptedMigration.
      if (faultHook == null) {
        await _bestEffortDeleteDir(migratingDir);
        await MigrationLogStore.deleteIfExists(layout.root);
      }
      rethrow;
    } finally {
      await _bestEffortDeleteDir(readScratchDir);
    }

    // -------------------------------------------------------------------------
    // Step 4: Commit phase (`phase = committing` -> idempotent ops[] -> `done`)
    // -------------------------------------------------------------------------
    emit(MigrationProgressStage.committing, 0.85, '正在提交并切换为文件即正本布局…');

    final commitOps = _buildCommitOps(
      vaultDir: layout.root,
      v2JsonSha256: v2JsonSha256,
      isAndroidCoRooted: config.isAndroidCoRooted,
      manifest: manifest,
    );
    final commitStartedUtc = clock().toUtc();
    final committingLog = buildingLog.copyWith(
      phase: MigrationPhase.committing,
      committingStartedAtUtc: commitStartedUtc,
      counts: finalCounts,
      ops: commitOps,
      migratedFilesManifest: manifest,
      preexistingRootFiles: plan.preexistingRootFiles,
    );
    await MigrationLogStore.write(layout.root, committingLog);

    final doneLog = await _executeCommitOps(
      vaultDir: layout.root,
      log: committingLog,
      clock: clock,
      faultHook: faultHook,
    );

    emit(MigrationProgressStage.done, 1.0, '迁移已完成。');
    return MigrationResult(log: doneLog, warnings: allWarnings);
  }

  // ---------------------------------------------------------------------------
  // Startup crash recovery (`C-01`..`C-10`, `R-01`..`R-08`)
  // ---------------------------------------------------------------------------

  /// Checks `.blink/migration.json` on startup and deterministically recovers
  /// any interrupted migration or rollback (`SPK-FV-05` §6.5).
  Future<MigrationRecoveryResult> recoverInterruptedMigration({
    required Directory vaultDir,
    required BlinkChannel expectedChannel,
    VaultClock? clock,
    MigrationFaultHook? faultHook,
  }) async {
    final effectiveClock = clock ?? DateTime.now;
    final log = await MigrationLogStore.read(vaultDir);

    if (log == null) {
      // Clean any stray rollback staging directory if no log exists.
      final strayRollback = MigrationLogStore.rollbackStagingDir(vaultDir);
      if (await strayRollback.exists()) {
        await _bestEffortDeleteDir(strayRollback);
        return const MigrationRecoveryResult(
          outcome: MigrationRecoveryOutcome.cleanedStaleRollbackStaging,
          message: '已清理未提交的回滚暂存目录。',
        );
      }
      return const MigrationRecoveryResult(
        outcome: MigrationRecoveryOutcome.none,
        message: '无待恢复的迁移任务。',
      );
    }

    if (log.channel != expectedChannel) {
      throw BlinkException(
        code: BlinkErrorCode.channelMismatch,
        message:
            'migration.json channel "${log.channel.wireValue}" does not match '
            'expected channel "${expectedChannel.wireValue}"',
      );
    }

    switch (log.phase) {
      case MigrationPhase.building:
        await _bestEffortDeleteDir(MigrationLogStore.migratingDir(vaultDir));
        await MigrationLogStore.deleteIfExists(vaultDir);
        return const MigrationRecoveryResult(
          outcome: MigrationRecoveryOutcome.abortedBuildingRestoredFormat1,
          message: '检测到构建阶段中断，已清理暂存目录并保持原格式 1 数据完好。',
        );

      case MigrationPhase.committing:
        final doneLog = await _executeCommitOps(
          vaultDir: vaultDir,
          log: log,
          clock: effectiveClock,
          faultHook: faultHook,
        );
        return MigrationRecoveryResult(
          outcome: MigrationRecoveryOutcome.rolledForwardToFormat2,
          message: '已按提交清单幂等前滚完成 format 2 迁移。',
          log: doneLog,
        );

      case MigrationPhase.rollingBack:
        // R-08: Recovery of an already-started rollback ignores the 30-day gate.
        await _executeRollbackOps(
          vaultDir: vaultDir,
          log: log,
          clock: effectiveClock,
          faultHook: faultHook,
        );
        return MigrationRecoveryResult(
          outcome: MigrationRecoveryOutcome.rolledForwardRollbackToFormat1,
          message: '已按回滚清单幂等前滚恢复至 format 1。',
          log: log,
        );

      case MigrationPhase.done:
        final strayRollback = MigrationLogStore.rollbackStagingDir(vaultDir);
        if (await strayRollback.exists()) {
          await _bestEffortDeleteDir(strayRollback);
          return MigrationRecoveryResult(
            outcome: MigrationRecoveryOutcome.cleanedStaleRollbackStaging,
            message: '已清理未提交的回滚暂存目录，继续按 format 2 运行。',
            log: log,
          );
        }
        return MigrationRecoveryResult(
          outcome: MigrationRecoveryOutcome.none,
          message: '迁移已完成，无需恢复。',
          log: log,
        );
    }
  }

  // ---------------------------------------------------------------------------
  // 30-day rollback 5 hard gates + execution (`SPK-FV-05` §6.6, `R-01`..`R-08`)
  // ---------------------------------------------------------------------------

  /// Evaluates all 5 hard gates for 30-day rollback (`SPK-FV-05` §6.6).
  Future<RollbackEligibility> checkRollbackEligibility({
    required Directory vaultDir,
    required String localDeviceId,
    DateTime? nowUtc,
    bool exclusiveIdle = true,
  }) async {
    final now = (nowUtc ?? DateTime.now()).toUtc();
    final layout = FileVaultLayout(vaultDir);
    final log = await MigrationLogStore.read(vaultDir);
    final gates = <RollbackGateCheck>[];

    // Gate 1: State & executing device.
    final gate1Ok =
        log != null &&
        log.phase == MigrationPhase.done &&
        log.migratedByDeviceId.isNotEmpty &&
        log.migratedByDeviceId == localDeviceId;
    gates.add(
      RollbackGateCheck(
        gate: RollbackGate.stateAndDevice,
        passed: gate1Ok,
        reason: gate1Ok
            ? '本机为执行迁移的设备，且迁移处于已完成状态。'
            : (log == null
                  ? '未找到迁移日志，无法执行回滚。'
                  : (log.phase != MigrationPhase.done
                        ? '迁移当前处于 ${log.phase.wireValue} 状态。'
                        : '仅执行迁移的原设备支持恢复到迁移前。')),
      ),
    );

    // Gate 2: Within 30-day window.
    final completedAt = log?.completedAtUtc;
    final eligibleUntil =
        log?.rollbackEligibleUntilUtc ??
        completedAt?.add(defaultMigrationRollbackWindow);
    final gate2Ok =
        completedAt != null &&
        eligibleUntil != null &&
        !now.isAfter(eligibleUntil);
    final remaining = eligibleUntil != null && gate2Ok
        ? eligibleUntil.difference(now)
        : null;
    gates.add(
      RollbackGateCheck(
        gate: RollbackGate.within30Days,
        passed: gate2Ok,
        reason: gate2Ok
            ? '仍在 30 天回滚有效期内（剩余 ${remaining!.inDays} 天）。'
            : '已超过迁移后 30 天回滚有效期。',
      ),
    );

    // Gate 3: Zero format 2 sync occurred.
    final syncCheck = await _checkZeroFormat2Sync(layout);
    gates.add(
      RollbackGateCheck(
        gate: RollbackGate.noFormat2Sync,
        passed: syncCheck.passed,
        reason: syncCheck.reason,
      ),
    );

    // Gate 4: Legacy archive & backups intact with SHA-256 verification.
    final archiveCheck = await _checkArchiveIntegrity(layout, log);
    gates.add(
      RollbackGateCheck(
        gate: RollbackGate.archiveIntact,
        passed: archiveCheck.passed,
        reason: archiveCheck.reason,
      ),
    );

    // Gate 5: Exclusive idle (no active watcher/sync & zero pending file_drafts).
    final draftsCheck = await _checkNoPendingFormat2Drafts(layout);
    final gate5Ok = exclusiveIdle && draftsCheck.passed;
    gates.add(
      RollbackGateCheck(
        gate: RollbackGate.exclusiveIdle,
        passed: gate5Ok,
        reason: !exclusiveIdle ? '请先暂停监视器、同步与后台任务后再回滚。' : draftsCheck.reason,
      ),
    );

    return RollbackEligibility(
      eligible: gates.every((g) => g.passed),
      gates: gates,
      completedAtUtc: completedAt,
      eligibleUntilUtc: eligibleUntil,
      remainingWindow: remaining,
    );
  }

  /// Rolls a format 2 vault back to format 1 within 30 days, preserving all
  /// post-migration edits/additions without data loss (`SPK-FV-05` §6.6).
  Future<RollbackResult> rollbackMigration({
    required Directory vaultDir,
    required BlinkChannel expectedChannel,
    required String localDeviceId,
    required bool confirmed,
    bool exclusiveIdle = true,
    VaultClock? clock,
    MigrationFaultHook? faultHook,
    void Function(MigrationProgress progress)? onProgress,
  }) async {
    if (!confirmed) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message:
            'Rollback requires explicit user confirmation (confirmed=true)',
      );
    }

    final effectiveClock = clock ?? DateTime.now;
    final now = effectiveClock();
    final nowUtc = now.toUtc();
    final layout = FileVaultLayout(vaultDir);

    final log = await MigrationLogStore.read(vaultDir);
    if (log == null) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'No migration log found for rollback',
      );
    }
    if (log.channel != expectedChannel) {
      throw BlinkException(
        code: BlinkErrorCode.channelMismatch,
        message:
            'migration.json channel "${log.channel.wireValue}" does not match '
            'expected channel "${expectedChannel.wireValue}"',
      );
    }

    final eligibility = await checkRollbackEligibility(
      vaultDir: vaultDir,
      localDeviceId: localDeviceId,
      nowUtc: nowUtc,
      exclusiveIdle: exclusiveIdle,
    );
    if (!eligibility.eligible) {
      final reasons = eligibility.failedGates.map((g) => g.reason).join('；');
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: '不满足回滚条件：$reasons',
        diagnostics: <BlinkDiagnostic>[
          for (final g in eligibility.failedGates)
            BlinkDiagnostic(
              code: MigrationDiagnosticCodes.rollbackGateFailed,
              message: '${g.gate.wireValue}: ${g.reason}',
            ),
        ],
      );
    }

    onProgress?.call(
      const MigrationProgress(
        stage: MigrationProgressStage.rollingBack,
        fraction: 0.15,
        message: '正在盘点迁移后新增与改动的文件…',
      ),
    );

    // Stage 1: Scan post-migration deltas and persist `.blink/rollback_staging/delta_md.json`
    // BEFORE mutating `phase = rolling_back` (`R-01`).
    final rollbackStagingDir = MigrationLogStore.rollbackStagingDir(vaultDir);
    await _bestEffortDeleteDir(rollbackStagingDir);
    await rollbackStagingDir.create(recursive: true);

    final deltaPlan = await _buildRollbackPlan(
      layout: layout,
      log: log,
      nowUtc: nowUtc,
      rollbackStagingDir: rollbackStagingDir,
    );

    // R-01 fault hook: crash after staging delta_md.json, BEFORE flipping phase.
    faultHook?.call('R-01');

    final rollingBackLog = log.copyWith(
      phase: MigrationPhase.rollingBack,
      rollbackStartedAtUtc: nowUtc,
      rollbackPlan: deltaPlan.rollbackPlan,
    );
    await MigrationLogStore.write(vaultDir, rollingBackLog);

    onProgress?.call(
      const MigrationProgress(
        stage: MigrationProgressStage.rollingBack,
        fraction: 0.40,
        message: '正在按清单还原数据库正本并保留迁移后新增内容…',
      ),
    );

    final result = await _executeRollbackOps(
      vaultDir: vaultDir,
      log: rollingBackLog,
      clock: effectiveClock,
      faultHook: faultHook,
    );

    onProgress?.call(
      const MigrationProgress(
        stage: MigrationProgressStage.done,
        fraction: 1.0,
        message: '已恢复到迁移前状态。',
      ),
    );
    return result;
  }

  // ---------------------------------------------------------------------------
  // Confirmed `.blink/legacy/` cleanup
  // ---------------------------------------------------------------------------

  /// Deletes `.blink/legacy/` only after explicit user confirmation (`confirmed: true`).
  Future<LegacyCleanupResult> cleanupLegacyArchive({
    required Directory vaultDir,
    required bool confirmed,
  }) async {
    if (!confirmed) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Cleaning .blink/legacy/ requires explicit confirmation (confirmed=true)',
      );
    }
    final log = await MigrationLogStore.read(vaultDir);
    if (log != null &&
        (log.phase == MigrationPhase.committing ||
            log.phase == MigrationPhase.rollingBack)) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message:
            'Cannot clean legacy archive while migration/rollback is active',
      );
    }
    final layout = FileVaultLayout(vaultDir);
    if (!await layout.legacyDir.exists()) {
      return const LegacyCleanupResult(removed: false, reclaimedBytes: 0);
    }
    final bytes = _computeDirectorySizeSync(layout.legacyDir);
    await _bestEffortDeleteDir(layout.legacyDir);
    return LegacyCleanupResult(removed: true, reclaimedBytes: bytes);
  }

  // ---------------------------------------------------------------------------
  // Commit replay engine (`C-02`..`C-10`)
  // ---------------------------------------------------------------------------

  List<MigrationOp> _buildCommitOps({
    required Directory vaultDir,
    required String v2JsonSha256,
    required bool isAndroidCoRooted,
    required List<MigratedFileManifestEntry> manifest,
  }) {
    final ops = <MigrationOp>[];
    var seq = 1;
    void addOp(
      String opId,
      MigrationOpKind kind,
      String src,
      String dst, {
      String? expectedSha256,
      bool optional = false,
    }) {
      ops.add(
        MigrationOp(
          seq: seq++,
          opId: opId,
          kind: kind,
          src: src,
          dst: dst,
          expectedSha256: expectedSha256,
          optional: optional,
        ),
      );
    }

    // 1. Commit point: atomically flip root `vault.json` to format 2 FIRST.
    addOp(
      'commit_vault_json_v2',
      MigrationOpKind.writeVaultJsonV2,
      '.blink/migrating/vault.json.v2',
      'vault.json',
      expectedSha256: v2JsonSha256,
    );

    // 2. Archive old format 1 directories into `.blink/legacy/`.
    addOp('archive_db', MigrationOpKind.moveDir, 'db', '.blink/legacy/db');
    addOp(
      'archive_index',
      MigrationOpKind.moveDir,
      'index',
      '.blink/legacy/index',
      optional: true,
    );
    addOp(
      'archive_blobs',
      MigrationOpKind.moveDir,
      'blobs',
      '.blink/legacy/blobs',
      optional: true,
    );
    addOp(
      'archive_mirror',
      MigrationOpKind.moveDir,
      'mirror',
      '.blink/legacy/mirror',
      optional: true,
    );

    if (isAndroidCoRooted) {
      addOp(
        'archive_android_backup',
        MigrationOpKind.moveDir,
        '.blink/migrating/android_settings_backup',
        '.blink/legacy/android_settings_backup',
        optional: true,
      );
      addOp(
        'move_android_settings',
        MigrationOpKind.moveDir,
        'settings',
        '.blink/settings',
        optional: true,
      );
      addOp(
        'move_android_run',
        MigrationOpKind.moveDir,
        'run',
        '.blink/run',
        optional: true,
      );
    }

    // 3. Install staged format 2 `.blink/*` internal directories.
    addOp(
      'install_blink_db',
      MigrationOpKind.moveDir,
      '.blink/migrating/.blink/db',
      '.blink/db',
    );
    addOp(
      'install_blink_index',
      MigrationOpKind.moveDir,
      '.blink/migrating/.blink/index',
      '.blink/index',
    );
    addOp(
      'install_blink_history',
      MigrationOpKind.moveDir,
      '.blink/migrating/.blink/history',
      '.blink/history',
    );
    addOp(
      'install_blink_trash',
      MigrationOpKind.moveDir,
      '.blink/migrating/.blink/trash',
      '.blink/trash',
    );
    addOp(
      'install_blink_cache',
      MigrationOpKind.moveDir,
      '.blink/migrating/.blink/cache',
      '.blink/cache',
      optional: true,
    );

    // 4. Move every leaf user file from `.blink/migrating/<rel>` -> `<rel>`.
    final sortedManifest = List<MigratedFileManifestEntry>.of(manifest)
      ..sort((a, b) => a.relPath.compareTo(b.relPath));
    for (var i = 0; i < sortedManifest.length; i++) {
      final item = sortedManifest[i];
      addOp(
        'move_user_file_${i + 1}',
        MigrationOpKind.moveFile,
        '.blink/migrating/${item.relPath}',
        item.relPath,
        expectedSha256: item.initialSha256,
      );
    }

    // 5. Remove empty staging directory.
    addOp(
      'cleanup_migrating',
      MigrationOpKind.cleanupDir,
      '.blink/migrating',
      '',
      optional: true,
    );

    return ops;
  }

  Future<MigrationLog> _executeCommitOps({
    required Directory vaultDir,
    required MigrationLog log,
    required VaultClock clock,
    MigrationFaultHook? faultHook,
  }) async {
    // C-02: crash right after writing `phase = committing`, before `vault.json`.
    faultHook?.call('C-02');

    final userFileOps = log.ops
        .where((o) => o.kind == MigrationOpKind.moveFile)
        .toList(growable: false);
    final midUserFileIndex = userFileOps.length <= 1
        ? 0
        : userFileOps.length ~/ 2;
    var userFilesMoved = 0;
    var c08Fired = false;

    for (final op in log.ops) {
      switch (op.kind) {
        case MigrationOpKind.writeVaultJsonV2:
          final srcFile = _resolveVaultFile(vaultDir, op.src);
          final dstFile = _resolveVaultFile(vaultDir, op.dst);
          final expectedSha = op.expectedSha256!;
          final dstMatches =
              await dstFile.exists() &&
              sha256OfFileSync(dstFile) == expectedSha;
          if (!dstMatches) {
            if (!await srcFile.exists()) {
              throw BlinkException(
                code: BlinkErrorCode.ioError,
                message: 'Missing staged vault.json.v2 during commit replay',
              );
            }
            final bytes = await srcFile.readAsBytes();
            if (sha256OfBytes(bytes) != expectedSha) {
              throw BlinkException(
                code: BlinkErrorCode.ioError,
                message: 'Staged vault.json.v2 SHA-256 mismatch during commit',
              );
            }
            await writeBytesAtomically(dstFile, bytes);
          }
          // C-03: crash after root `vault.json` is flipped, before deleting staged copy.
          faultHook?.call('C-03');
          await _bestEffortDeleteFile(srcFile);

        case MigrationOpKind.moveDir:
          final srcDir = _resolveVaultDir(vaultDir, op.src);
          final dstDir = _resolveVaultDir(vaultDir, op.dst);
          await _moveDirectoryIdempotent(srcDir, dstDir, optional: op.optional);
          if (op.opId == 'archive_db') {
            // C-04: after `db/` moved to `.blink/legacy/db`, before `index`/`blobs`/`mirror`.
            faultHook?.call('C-04');
          } else if (op.opId == 'move_android_settings') {
            // C-05: Android co-root after `settings/` moved, before `run/`.
            faultHook?.call('C-05');
          } else if (op.opId == 'install_blink_db') {
            // C-06: after `.blink/db` installed, before `index`/`history`/`trash`.
            faultHook?.call('C-06');
          }

        case MigrationOpKind.moveFile:
          final srcFile = _resolveVaultFile(vaultDir, op.src);
          final dstFile = _resolveVaultFile(vaultDir, op.dst);
          final shouldTriggerC08 = !c08Fired && faultHook != null;
          if (shouldTriggerC08) {
            c08Fired = true;
          }
          await _moveFileIdempotent(
            srcFile,
            dstFile,
            expectedSha256: op.expectedSha256,
            faultHook: shouldTriggerC08 ? faultHook : null,
            faultCheckpoint: 'C-08',
          );
          userFilesMoved += 1;
          if (userFilesMoved == midUserFileIndex + 1) {
            // C-07: mid-way through moving user files to root.
            faultHook?.call('C-07');
          }

        case MigrationOpKind.cleanupDir:
          final srcDir = _resolveVaultDir(vaultDir, op.src);
          await _bestEffortDeleteDir(srcDir);
      }
    }

    // C-09: after all ops + staging cleanup completed, right before `phase = done`.
    faultHook?.call('C-09');

    final completedUtc = clock().toUtc();
    final doneLog = log.copyWith(
      phase: MigrationPhase.done,
      completedAtUtc: completedUtc,
      rollbackEligibleUntilUtc: completedUtc.add(
        defaultMigrationRollbackWindow,
      ),
    );
    await MigrationLogStore.write(vaultDir, doneLog);
    return doneLog;
  }

  // ---------------------------------------------------------------------------
  // Rollback planning & idempotent replay (`R-01`..`R-08`)
  // ---------------------------------------------------------------------------

  Future<({RollbackPlan rollbackPlan, List<_DeltaMarkdownItem> deltaMds})>
  _buildRollbackPlan({
    required FileVaultLayout layout,
    required MigrationLog log,
    required DateTime nowUtc,
    required Directory rollbackStagingDir,
  }) async {
    final manifestByKey = <String, MigratedFileManifestEntry>{
      for (final item in log.migratedFilesManifest)
        rules.canonicalKey(item.relPath): item,
    };
    final preexistingKeys = <String>{
      for (final rel in log.preexistingRootFiles) rules.canonicalKey(rel),
    };

    // Inspect current format 2 `file_privacy` & `.blink-private` prefixes via
    // scratch copy so we leave zero WAL locks on `.blink/db/blink.db`.
    final privateRelPathKeys = <String>{};
    final privateFolderPrefixes = <String>{};
    final f2DbFile = layout.mainDbFile;
    if (await f2DbFile.exists()) {
      final scratch = await Directory.systemTemp.createTemp('blink_rb_priv_');
      Database? db;
      try {
        final copy = await _copyDbFiles(f2DbFile, scratch);
        db = sqlite3.open(
          rules.toExtendedLengthPath(copy.path),
          mode: OpenMode.readOnly,
        );
        final privRows = db.select(
          'SELECT vf.rel_path FROM vault_files vf '
          'INNER JOIN file_privacy fp ON fp.file_id = vf.file_id '
          "WHERE fp.privacy_level = 'private'",
        );
        for (final row in privRows) {
          final rel = row['rel_path'] as String?;
          if (rel != null && rel.isNotEmpty) {
            privateRelPathKeys.add(rules.canonicalKey(rel));
          }
        }
      } catch (_) {
        // Fallback to manifest + `#private` tag + `.blink-private` markers on disk.
      } finally {
        try {
          db?.close();
        } catch (_) {}
        await _bestEffortDeleteDir(scratch);
      }
    }

    // Walk all current user files in root (excluding `.blink/`, `vault.json`,
    // nested vaults).
    final currentFiles = <String>[];
    final privateMarkerPaths = <String>[];
    _collectUserFilesRecursive(
      layout.root,
      layout.root,
      currentFiles: currentFiles,
      privateMarkerPaths: privateMarkerPaths,
    );
    for (final marker in privateMarkerPaths) {
      final slash = marker.lastIndexOf('/');
      privateFolderPrefixes.add(
        slash < 0 ? '' : rules.canonicalKey(marker.substring(0, slash)),
      );
    }

    bool isInPrivateFolder(String relPath) {
      if (privateFolderPrefixes.contains('')) {
        return true;
      }
      final key = rules.canonicalKey(relPath);
      for (final prefix in privateFolderPrefixes) {
        if (prefix.isNotEmpty && key.startsWith('$prefix/')) {
          return true;
        }
      }
      return false;
    }

    // Collect directories created by migrated files so we can prune empty ones.
    final candidatePruneDirs = <String>{};
    for (final item in log.migratedFilesManifest) {
      _collectAncestorRelDirs(item.relPath, candidatePruneDirs);
    }

    final dateLabel = MigrationMapper.formatWallDate(
      nowUtc,
      log.migrationTzOffsetMinutes,
    );
    final deltaDirRel = '迁移后新增文件 $dateLabel';

    final deltaMds = <_DeltaMarkdownItem>[];
    final moveBinaryOps = <RollbackOp>[];
    final deleteFileOps = <RollbackOp>[];
    final takenDeltaBinaryKeys = <String>{};
    final hlcClock = HlcClock(nodeId: log.migratedByDeviceId);
    var seq = 1;

    currentFiles.sort();
    for (final relPath in currentFiles) {
      final key = rules.canonicalKey(relPath);
      final manifestEntry = manifestByKey[key];
      final diskFile = layout.fileOf(relPath);
      if (!diskFile.existsSync()) {
        continue;
      }
      final sha = sha256OfFileSync(diskFile);
      final ext = vaultFileExtension(relPath);
      final isMarkdown = ext == 'md' || ext == 'markdown';

      if (manifestEntry != null) {
        if (sha == manifestEntry.initialSha256) {
          // Unchanged migrated file -> safely delete during rollback.
          deleteFileOps.add(
            RollbackOp(
              seq: 0,
              opId: 'del_migrated_${deleteFileOps.length + 1}',
              kind: RollbackOpKind.deleteMigratedFile,
              src: relPath,
              expectedSha256: sha,
            ),
          );
          continue;
        }

        // Modified migrated file after migration -> preserve!
        if (isMarkdown) {
          final rawContent = await diskFile.readAsString();
          final isPrivate =
              manifestEntry.isPrivate ||
              privateRelPathKeys.contains(key) ||
              isInPrivateFolder(relPath) ||
              _bfm.parse(rawContent).hasPrivateToken;
          deltaMds.add(
            _DeltaMarkdownItem(
              entryId: generateUuidV7(timestamp: nowUtc),
              originalRelPath: relPath,
              bodyMd: _formatDeltaRollbackBody(relPath, rawContent, isPrivate),
              privacyLevel: isPrivate
                  ? PrivacyLevel.private
                  : PrivacyLevel.normal,
              hlcTs: hlcClock.next(nowUtc: nowUtc),
              createdAtIso: nowUtc.toIso8601String(),
            ),
          );
          deleteFileOps.add(
            RollbackOp(
              seq: 0,
              opId: 'del_modified_md_${deleteFileOps.length + 1}',
              kind: RollbackOpKind.deleteMigratedFile,
              src: relPath,
              expectedSha256: sha,
            ),
          );
        } else {
          final dstRel = _allocateDeltaBinaryPath(
            deltaDirRel,
            relPath,
            takenDeltaBinaryKeys,
          );
          moveBinaryOps.add(
            RollbackOp(
              seq: 0,
              opId: 'move_delta_bin_${moveBinaryOps.length + 1}',
              kind: RollbackOpKind.moveDeltaBinary,
              src: relPath,
              dst: dstRel,
              expectedSha256: sha,
            ),
          );
          _collectAncestorRelDirs(relPath, candidatePruneDirs);
        }
        continue;
      }

      // Pre-existing user file that lived in root before migration -> preserve
      // untouched (`SPK-FV-05` R-04: never delete or move pre-existing files).
      if (preexistingKeys.contains(key)) {
        continue;
      }

      // New post-migration file (not in migrated_files_manifest and not pre-existing):
      // preserve Markdown as `[迁移后版本 · ...]` and binaries in `迁移后新增文件 <date>/`.
      if (isMarkdown) {
        final rawContent = await diskFile.readAsString();
        final isPrivate =
            privateRelPathKeys.contains(key) ||
            isInPrivateFolder(relPath) ||
            _bfm.parse(rawContent).hasPrivateToken;
        deltaMds.add(
          _DeltaMarkdownItem(
            entryId: generateUuidV7(timestamp: nowUtc),
            originalRelPath: relPath,
            bodyMd: _formatDeltaRollbackBody(relPath, rawContent, isPrivate),
            privacyLevel: isPrivate
                ? PrivacyLevel.private
                : PrivacyLevel.normal,
            hlcTs: hlcClock.next(nowUtc: nowUtc),
            createdAtIso: nowUtc.toIso8601String(),
          ),
        );
        deleteFileOps.add(
          RollbackOp(
            seq: 0,
            opId: 'del_new_md_${deleteFileOps.length + 1}',
            kind: RollbackOpKind.deleteMigratedFile,
            src: relPath,
            expectedSha256: sha,
          ),
        );
        _collectAncestorRelDirs(relPath, candidatePruneDirs);
      } else {
        final dstRel = _allocateDeltaBinaryPath(
          deltaDirRel,
          relPath,
          takenDeltaBinaryKeys,
        );
        moveBinaryOps.add(
          RollbackOp(
            seq: 0,
            opId: 'move_delta_bin_${moveBinaryOps.length + 1}',
            kind: RollbackOpKind.moveDeltaBinary,
            src: relPath,
            dst: dstRel,
            expectedSha256: sha,
          ),
        );
        _collectAncestorRelDirs(relPath, candidatePruneDirs);
      }
    }

    // Also delete `.blink-private` markers so format 1 root stays clean.
    for (final marker in privateMarkerPaths) {
      deleteFileOps.add(
        RollbackOp(
          seq: 0,
          opId: 'del_priv_marker_${deleteFileOps.length + 1}',
          kind: RollbackOpKind.deleteMigratedFile,
          src: marker,
        ),
      );
      _collectAncestorRelDirs(marker, candidatePruneDirs);
    }

    // Write staged `delta_md.json` atomically.
    const deltaStageRel = '.blink/rollback_staging/delta_md.json';
    final deltaStageFile = File(
      p.join(rollbackStagingDir.path, 'delta_md.json'),
    );
    final deltaJsonBytes = Uint8List.fromList(
      utf8.encode(
        '${const JsonEncoder.withIndent('  ').convert(<Object?>[for (final d in deltaMds) d.toJson()])}\n',
      ),
    );
    final deltaStageSha = sha256OfBytes(deltaJsonBytes);
    await writeBytesAtomically(deltaStageFile, deltaJsonBytes);

    // Assemble ordered idempotent `rollback_ops[]`.
    final ops = <RollbackOp>[];
    void push(
      String opId,
      RollbackOpKind kind, {
      String? src,
      String? dst,
      String? expectedSha256,
      bool optional = false,
    }) {
      ops.add(
        RollbackOp(
          seq: seq++,
          opId: opId,
          kind: kind,
          src: src,
          dst: dst,
          expectedSha256: expectedSha256,
          optional: optional,
        ),
      );
    }

    // 1. Move post-migration new/modified binary files to `迁移后新增文件 <YYYY-MM-DD>/`.
    for (final op in moveBinaryOps) {
      push(
        op.opId,
        op.kind,
        src: op.src,
        dst: op.dst,
        expectedSha256: op.expectedSha256,
      );
    }

    // 2. Delete migrated files & staged delta Markdown files.
    for (final op in deleteFileOps) {
      push(op.opId, op.kind, src: op.src, expectedSha256: op.expectedSha256);
    }

    // 3. Prune empty directories deepest-first (never removes non-empty dirs).
    final sortedPruneDirs = candidatePruneDirs.toList()
      ..sort((a, b) {
        final depthCmp = b.split('/').length.compareTo(a.split('/').length);
        return depthCmp != 0 ? depthCmp : b.compareTo(a);
      });
    for (var i = 0; i < sortedPruneDirs.length; i++) {
      push(
        'prune_dir_${i + 1}',
        RollbackOpKind.pruneEmptyDir,
        src: sortedPruneDirs[i],
        optional: true,
      );
    }

    // 4. Restore format 1 directories from `.blink/legacy/` (and Android settings/run).
    //    `restore_db` is marked `optional: true` so a vault missing `.blink/legacy/db`
    //    but holding a SHA-256-verified `VACUUM INTO` snapshot falls through cleanly
    //    to `_ensureRestoredFormat1DbHealthy()` instead of stalling `rolling_back`.
    push(
      'restore_db',
      RollbackOpKind.restoreDir,
      src: '.blink/legacy/db',
      dst: 'db',
      optional: true,
    );
    push(
      'restore_index',
      RollbackOpKind.restoreDir,
      src: '.blink/legacy/index',
      dst: 'index',
      optional: true,
    );
    push(
      'restore_blobs',
      RollbackOpKind.restoreDir,
      src: '.blink/legacy/blobs',
      dst: 'blobs',
      optional: true,
    );
    push(
      'restore_mirror',
      RollbackOpKind.restoreDir,
      src: '.blink/legacy/mirror',
      dst: 'mirror',
      optional: true,
    );
    if (log.isAndroidCoRooted) {
      push(
        'restore_android_settings',
        RollbackOpKind.restoreDir,
        src: '.blink/settings',
        dst: 'settings',
        optional: true,
      );
      push(
        'restore_android_run',
        RollbackOpKind.restoreDir,
        src: '.blink/run',
        dst: 'run',
        optional: true,
      );
    }

    // 5. Idempotently import staged post-migration Markdown into restored format 1 DB.
    if (deltaMds.isNotEmpty) {
      push(
        'import_delta_md',
        RollbackOpKind.importDeltaMd,
        src: deltaStageRel,
        expectedSha256: deltaStageSha,
      );
    }

    // 6. LAST visible flip: restore root `vault.json` back to format 1.
    push(
      'restore_vault_json_v1',
      RollbackOpKind.restoreVaultJsonV1,
      src: log.backup.vaultJsonF1RelPath,
      dst: 'vault.json',
      expectedSha256: log.backup.vaultJsonF1Sha256,
    );

    // 7. Clean format 2 internal directories (keeping `.blink/migration-history/`).
    for (final rel in const <String>[
      '.blink/rollback_staging',
      '.blink/db',
      '.blink/index',
      '.blink/history',
      '.blink/trash',
      '.blink/cache',
      '.blink/legacy',
    ]) {
      push(
        'cleanup_${rel.replaceAll('/', '_')}',
        RollbackOpKind.cleanupDir,
        src: rel,
        optional: true,
      );
    }

    return (
      rollbackPlan: RollbackPlan(
        deltaDirRelPath: deltaDirRel,
        deltaMdStageRelPath: deltaStageRel,
        deltaMdStageSha256: deltaStageSha,
        rollbackOps: ops,
      ),
      deltaMds: deltaMds,
    );
  }

  Future<RollbackResult> _executeRollbackOps({
    required Directory vaultDir,
    required MigrationLog log,
    required VaultClock clock,
    MigrationFaultHook? faultHook,
  }) async {
    final plan = log.rollbackPlan;
    if (plan == null) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message:
            'migration.json in rolling_back phase is missing rollback_plan',
      );
    }

    // R-02: crash right after writing `phase = rolling_back`, before first op.
    faultHook?.call('R-02');

    // R-07 short-circuit: if `vault.json` ALREADY matches `vault_json_f1_sha256`,
    // rollback already reached step 6 before crashing; skip straight to cleanup
    // & log archive so we never loop or re-delete anything!
    final rootVaultJson = File(p.join(vaultDir.path, 'vault.json'));
    final alreadyFlippedToV1 =
        await rootVaultJson.exists() &&
        sha256OfFileSync(rootVaultJson) == log.backup.vaultJsonF1Sha256;

    final movedBinaryOps = plan.rollbackOps
        .where((o) => o.kind == RollbackOpKind.moveDeltaBinary)
        .toList(growable: false);
    final deleteOps = plan.rollbackOps
        .where((o) => o.kind == RollbackOpKind.deleteMigratedFile)
        .toList(growable: false);

    final midMoveBinary = movedBinaryOps.length <= 1
        ? 0
        : movedBinaryOps.length ~/ 2;
    final midDelete = deleteOps.length <= 1 ? 0 : deleteOps.length ~/ 2;

    var movedBinariesCount = 0;
    var deletedFilesCount = 0;
    final importedEntryIds = <String>[];

    for (final op in plan.rollbackOps) {
      if (alreadyFlippedToV1 && op.kind != RollbackOpKind.cleanupDir) {
        continue;
      }

      switch (op.kind) {
        case RollbackOpKind.moveDeltaBinary:
          final srcFile = _resolveVaultFile(vaultDir, op.src!);
          final dstFile = _resolveVaultFile(vaultDir, op.dst!);
          await _moveFileIdempotent(
            srcFile,
            dstFile,
            expectedSha256: op.expectedSha256,
          );
          movedBinariesCount += 1;
          if (movedBinariesCount == midMoveBinary + 1) {
            // R-03: halfway through moving post-migration binaries.
            faultHook?.call('R-03');
          }

        case RollbackOpKind.deleteMigratedFile:
          final targetFile = _resolveVaultFile(vaultDir, op.src!);
          if (await targetFile.exists()) {
            await targetFile.delete();
          }
          deletedFilesCount += 1;
          if (deletedFilesCount == midDelete + 1) {
            // R-04: halfway through deleting migrated files.
            faultHook?.call('R-04');
          }

        case RollbackOpKind.pruneEmptyDir:
          final dir = _resolveVaultDir(vaultDir, op.src!);
          if (await dir.exists()) {
            final entries = _listDirSyncSafe(dir);
            if (entries.isEmpty) {
              await dir.delete();
            }
          }

        case RollbackOpKind.restoreDir:
          final srcDir = _resolveVaultDir(vaultDir, op.src!);
          final dstDir = _resolveVaultDir(vaultDir, op.dst!);
          await _moveDirectoryIdempotent(srcDir, dstDir, optional: op.optional);
          if (op.opId == 'restore_db') {
            // Fallback to verified `VACUUM INTO` snapshot if restored `db/blink.db`
            // is missing or fails integrity check.
            await _ensureRestoredFormat1DbHealthy(vaultDir, log);
            // R-05: after `db/` restored, before `blobs/` & Android `settings/`.
            faultHook?.call('R-05');
          }

        case RollbackOpKind.importDeltaMd:
          final imported = await _importDeltaMarkdownIdempotent(
            vaultDir: vaultDir,
            stageRelPath: op.src!,
            expectedStageSha256: op.expectedSha256!,
            faultHook: faultHook,
          );
          importedEntryIds.addAll(imported);

        case RollbackOpKind.restoreVaultJsonV1:
          final dstFile = _resolveVaultFile(vaultDir, op.dst!);
          final expectedSha = op.expectedSha256!;
          final alreadyRestored =
              await dstFile.exists() &&
              sha256OfFileSync(dstFile) == expectedSha;
          if (!alreadyRestored) {
            final backupCandidates = <File>[
              _resolveVaultFile(vaultDir, op.src!),
              // Fallback: same filename inside restored `db/backups/`.
              File(
                p.join(
                  vaultDir.path,
                  'db',
                  'backups',
                  p.posix.basename(op.src!),
                ),
              ),
            ];
            File? validSource;
            for (final candidate in backupCandidates) {
              if (await candidate.exists() &&
                  sha256OfFileSync(candidate) == expectedSha) {
                validSource = candidate;
                break;
              }
            }
            if (validSource == null) {
              throw BlinkException(
                code: BlinkErrorCode.ioError,
                message: 'Verified format 1 vault.json backup not found',
              );
            }
            await writeBytesAtomically(
              dstFile,
              await validSource.readAsBytes(),
            );
          }
          // R-07: right after flipping root `vault.json` back to format 1,
          // before archiving `.blink/migration.json`.
          faultHook?.call('R-07');

        case RollbackOpKind.cleanupDir:
          final dir = _resolveVaultDir(vaultDir, op.src!);
          await _bestEffortDeleteDir(dir);
      }
    }

    final archivedRel = await MigrationLogStore.archiveCompletedRollback(
      vaultDir,
      log,
      nowUtc: clock().toUtc(),
    );

    final totalBinariesMoved = movedBinaryOps.length;
    return RollbackResult(
      importedDeltaMarkdownCount: importedEntryIds.length,
      movedDeltaBinaryCount: totalBinariesMoved,
      deltaDirRelPath: totalBinariesMoved > 0 ? plan.deltaDirRelPath : null,
      archivedLogRelPath: archivedRel,
      importedEntryIds: importedEntryIds,
    );
  }

  Future<List<String>> _importDeltaMarkdownIdempotent({
    required Directory vaultDir,
    required String stageRelPath,
    required String expectedStageSha256,
    MigrationFaultHook? faultHook,
  }) async {
    final stageFile = _resolveVaultFile(vaultDir, stageRelPath);
    if (!await stageFile.exists()) {
      return const <String>[];
    }
    final bytes = await stageFile.readAsBytes();
    if (sha256OfBytes(bytes) != expectedStageSha256) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'delta_md.json SHA-256 verification failed during rollback',
      );
    }
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! List) {
      return const <String>[];
    }
    final items = <_DeltaMarkdownItem>[
      for (final item in decoded)
        _DeltaMarkdownItem.fromJson((item! as Map).cast<String, Object?>()),
    ];
    if (items.isEmpty) {
      return const <String>[];
    }

    final dbFile = File(p.join(vaultDir.path, 'db', 'blink.db'));
    final ftsDir = Directory(p.join(vaultDir.path, 'index'));
    await ftsDir.create(recursive: true);
    final ftsFile = File(p.join(ftsDir.path, 'fts.db'));

    final db = sqlite3.open(rules.toExtendedLengthPath(dbFile.path));
    Database? ftsDb;
    final importedIds = <String>[];
    try {
      applyBlinkSqlitePragmas(db);
      final midFaultIdx = items.length >= 2 ? (items.length ~/ 2) : -1;

      for (var i = 0; i < items.length; i++) {
        final item = items[i];
        db.execute('BEGIN IMMEDIATE;');
        try {
          final existing = db.select(
            'SELECT 1 FROM raw_entries WHERE id = ? LIMIT 1',
            <Object?>[item.entryId],
          );
          if (existing.isEmpty) {
            db.execute(
              'INSERT OR IGNORE INTO raw_entries '
              '(id, entry_kind, body_md, audio_blob_sha256, image_blob_sha256s, '
              'source_ref_id, capture_origin, privacy_level, revision, hlc_ts, '
              'created_at, updated_at, deleted_at) '
              "VALUES (?, 'diary', ?, NULL, '[]', NULL, 'app_ui', ?, 1, ?, ?, ?, NULL)",
              <Object?>[
                item.entryId,
                item.bodyMd,
                item.privacyLevel.wireValue,
                item.hlcTs,
                item.createdAtIso,
                item.createdAtIso,
              ],
            );
            final parsed = _bfm.parse(item.bodyMd);
            for (final task in parsed.tasks) {
              db.execute(
                'INSERT OR IGNORE INTO raw_tasks '
                '(id, title, status, origin_entry_id, origin_annotation_id, '
                'origin_line_index, focus_date, completed_at, privacy_level, '
                'revision, hlc_ts, created_at, updated_at, deleted_at) '
                'VALUES (?, ?, ?, ?, NULL, ?, NULL, ?, ?, 1, ?, ?, ?, NULL)',
                <Object?>[
                  generateUuidV7(),
                  task.title,
                  task.status.wireValue,
                  item.entryId,
                  task.lineIndex,
                  task.status == TaskStatus.done ? item.createdAtIso : null,
                  item.privacyLevel.wireValue,
                  item.hlcTs,
                  item.createdAtIso,
                  item.createdAtIso,
                ],
              );
            }
          }
          db.execute('COMMIT;');
        } catch (_) {
          try {
            db.execute('ROLLBACK;');
          } catch (_) {}
          rethrow;
        }
        importedIds.add(item.entryId);

        // R-06: crash after importing part of the delta notes.
        if (i + 1 == midFaultIdx) {
          faultHook?.call('R-06');
        }
      }

      // Rebuild format 1 FTS5 index so newly imported notes are searchable
      // with strict `fts_normal` / `fts_private` isolation (`INV-03`).
      ftsDb = sqlite3.open(rules.toExtendedLengthPath(ftsFile.path));
      applyBlinkSqlitePragmas(ftsDb);
      initializeFtsDatabaseSchema(ftsDb);
      final ftsService = SqliteFtsSearchService(
        mainDbProvider: () => db,
        ftsDbProvider: () => ftsDb!,
        bfm: _bfm,
      );
      await ftsService.rebuildFromDatabase();
      checkpointSqliteTruncate(ftsDb);
      checkpointSqliteTruncate(db);
    } finally {
      try {
        ftsDb?.close();
      } catch (_) {}
      try {
        db.close();
      } catch (_) {}
    }
    return importedIds;
  }

  Future<void> _ensureRestoredFormat1DbHealthy(
    Directory vaultDir,
    MigrationLog log,
  ) async {
    final dbFile = File(p.join(vaultDir.path, 'db', 'blink.db'));
    var restoredFromSnapshot = false;
    if (!(await dbFile.exists() && _isSqliteIntegrityOk(dbFile))) {
      // Fallback to verified `VACUUM INTO` snapshot.
      final candidates = <File>[
        _resolveVaultFile(vaultDir, log.backup.snapshotDbRelPath),
        File(
          p.join(
            vaultDir.path,
            'db',
            'backups',
            p.posix.basename(log.backup.snapshotDbRelPath),
          ),
        ),
      ];
      for (final candidate in candidates) {
        if (await candidate.exists() &&
            sha256OfFileSync(candidate) == log.backup.snapshotDbSha256 &&
            await _isSqliteIntegrityOkReadOnlyCopy(candidate)) {
          await dbFile.parent.create(recursive: true);
          await writeBytesAtomically(dbFile, await candidate.readAsBytes());
          // Remove stale WAL/SHM sidecars if any.
          await _bestEffortDeleteFile(File('${dbFile.path}-wal'));
          await _bestEffortDeleteFile(File('${dbFile.path}-shm'));
          restoredFromSnapshot = true;
          break;
        }
      }
      if (!restoredFromSnapshot || !_isSqliteIntegrityOk(dbFile)) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message: 'Restored format 1 database is corrupt and snapshot backup missing',
        );
      }
    }

    // If we recovered `db/blink.db` from the hot snapshot or `index/fts.db` is
    // absent, rebuild format 1 FTS5 so search and `fts_normal`/`fts_private`
    // isolation remain consistent even when there are zero delta Markdown notes.
    final ftsFile = File(p.join(vaultDir.path, 'index', 'fts.db'));
    if (restoredFromSnapshot || !await ftsFile.exists()) {
      final db = sqlite3.open(
        rules.toExtendedLengthPath(dbFile.path),
        mode: OpenMode.readOnly,
      );
      try {
        await _rebuildFormat1FtsIndex(vaultDir, db);
      } finally {
        db.close();
      }
    }
  }

  Future<void> _rebuildFormat1FtsIndex(
    Directory vaultDir,
    Database mainDb,
  ) async {
    final ftsDir = Directory(p.join(vaultDir.path, 'index'));
    await ftsDir.create(recursive: true);
    final ftsFile = File(p.join(ftsDir.path, 'fts.db'));
    final ftsDb = sqlite3.open(rules.toExtendedLengthPath(ftsFile.path));
    try {
      applyBlinkSqlitePragmas(ftsDb);
      initializeFtsDatabaseSchema(ftsDb);
      final ftsService = SqliteFtsSearchService(
        mainDbProvider: () => mainDb,
        ftsDbProvider: () => ftsDb,
        bfm: _bfm,
      );
      await ftsService.rebuildFromDatabase();
      checkpointSqliteTruncate(ftsDb);
    } finally {
      ftsDb.close();
    }
  }

  // ---------------------------------------------------------------------------
  // 6 Verification Fences (`SPK-FV-05` §6.4)
  // ---------------------------------------------------------------------------

  Future<void> _verifySixFences({
    required FileVaultLayout stagedLayout,
    required Database stagedMainDb,
    required Database stagedFtsDb,
    required File stagedVaultJsonV2,
    required String expectedV2Sha256,
    required _MigrationPlan plan,
  }) async {
    void failFence(int fenceNo, String message) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Migration verification fence #$fenceNo failed: $message',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: MigrationDiagnosticCodes.fenceVerificationFailed,
            message: 'Fence #$fenceNo: $message',
          ),
        ],
      );
    }

    // Fence 1: Entry conservation + unique legacy_entry_id + active & trashed file hash match.
    final migratedEntryRows = stagedMainDb.select(
      'SELECT file_id, rel_path, byte_size, content_sha256, deleted_at, legacy_entry_id '
      'FROM vault_files WHERE legacy_entry_id IS NOT NULL',
    );
    final expectedTotalEntries =
        plan.activeEntries.length + plan.trashedEntries.length;
    if (migratedEntryRows.length != expectedTotalEntries) {
      failFence(
        1,
        'Expected $expectedTotalEntries migrated entries, found ${migratedEntryRows.length}',
      );
    }
    final seenLegacyIds = <String>{};
    final activeByLegacy = <String, _PlannedEntry>{
      for (final e in plan.activeEntries) e.legacyId: e,
    };
    final trashedByLegacy = <String, _PlannedEntry>{
      for (final e in plan.trashedEntries) e.legacyId: e,
    };
    for (final row in migratedEntryRows) {
      final legacyId = row['legacy_entry_id'] as String;
      if (!seenLegacyIds.add(legacyId)) {
        failFence(1, 'Duplicate legacy_entry_id $legacyId');
      }
      final expectedSha = row['content_sha256'] as String?;
      final expectedSize = row['byte_size'] as int;
      final isDeleted = row['deleted_at'] != null;
      final File diskFile;
      if (!isDeleted) {
        final planned = activeByLegacy[legacyId];
        if (planned == null) {
          failFence(1, 'Unexpected active legacy_entry_id $legacyId');
        }
        diskFile = stagedLayout.fileOf(row['rel_path'] as String);
      } else {
        final planned = trashedByLegacy[legacyId];
        if (planned == null) {
          failFence(1, 'Unexpected trashed legacy_entry_id $legacyId');
        }
        diskFile = File(
          stagedLayout
              .trashEntityFor(planned!.trashRelPath!, isDirectory: false)
              .path,
        );
      }
      if (!diskFile.existsSync()) {
        failFence(1, 'Missing materialized markdown file for $legacyId');
      }
      if (diskFile.lengthSync() != expectedSize ||
          sha256OfFileSync(diskFile) != expectedSha) {
        failFence(1, 'Size/SHA-256 mismatch on disk for $legacyId');
      }
    }

    // Fence 2: Blob conservation + byte_size & streaming SHA-256 verification.
    final accountedBlobs =
        plan.activeBlobs.length +
        plan.trashedBlobs.length +
        plan.missingBlobs.length;
    if (accountedBlobs != plan.totalMediaBlobs) {
      failFence(
        2,
        'Blob count mismatch: accounted=$accountedBlobs vs total=${plan.totalMediaBlobs}',
      );
    }
    for (final blob in plan.activeBlobs) {
      final file = stagedLayout.fileOf(blob.targetRelPath);
      if (!file.existsSync() ||
          file.lengthSync() != blob.byteSize ||
          sha256OfFileSync(file) != blob.sha256) {
        failFence(
          2,
          'Active blob hash/size verification failed: ${blob.sha256}',
        );
      }
    }
    for (final blob in plan.trashedBlobs) {
      final file = File(
        stagedLayout
            .trashEntityFor(blob.trashRelPath!, isDirectory: false)
            .path,
      );
      if (!file.existsSync() ||
          file.lengthSync() != blob.byteSize ||
          sha256OfFileSync(file) != blob.sha256) {
        failFence(
          2,
          'Trashed blob hash/size verification failed: ${blob.sha256}',
        );
      }
    }

    // Fence 3: Initial text history blob + `file_revisions(origin='migration')`.
    for (final row in migratedEntryRows) {
      final fileId = row['file_id'] as String;
      final sha = row['content_sha256'] as String;
      final histFile = stagedLayout.historyFileFor(sha);
      if (!histFile.existsSync() || sha256OfFileSync(histFile) != sha) {
        failFence(3, 'History blob missing/corrupt for $fileId ($sha)');
      }
      final revRows = stagedMainDb.select(
        'SELECT 1 FROM file_revisions '
        "WHERE file_id = ? AND sha256 = ? AND origin = 'migration' AND has_content = 1 "
        'LIMIT 1',
        <Object?>[fileId, sha],
      );
      if (revRows.isEmpty) {
        failFence(3, 'Missing migration revision row for $fileId');
      }
    }

    // Fence 4: Zero privacy downgrade (`INV-03`).
    final privateFileIds = <String>{};
    for (final entry in <_PlannedEntry>[
      ...plan.activeEntries,
      ...plan.trashedEntries,
    ]) {
      if (entry.privacyLevel != PrivacyLevel.private) {
        continue;
      }
      privateFileIds.add(entry.fileId);
      final privRows = stagedMainDb.select(
        "SELECT privacy_level FROM file_privacy WHERE file_id = ? LIMIT 1",
        <Object?>[entry.fileId],
      );
      if (privRows.isEmpty || privRows.first['privacy_level'] != 'private') {
        failFence(4, 'Private entry ${entry.legacyId} missing private row');
      }
      final diskFile = entry.isTrashed
          ? File(
              stagedLayout
                  .trashEntityFor(entry.trashRelPath!, isDirectory: false)
                  .path,
            )
          : stagedLayout.fileOf(entry.targetRelPath);
      final text = await diskFile.readAsString();
      if (!_bfm.parse(text).hasPrivateToken) {
        failFence(
          4,
          'Private entry ${entry.legacyId} lacks live #private token on disk',
        );
      }
    }
    for (final blob in <_PlannedBlob>[
      ...plan.activeBlobs,
      ...plan.trashedBlobs,
    ]) {
      if (!blob.isPrivateReferenced) {
        continue;
      }
      privateFileIds.add(blob.fileId);
      final privRows = stagedMainDb.select(
        'SELECT privacy_level FROM file_privacy WHERE file_id = ? LIMIT 1',
        <Object?>[blob.fileId],
      );
      if (privRows.isEmpty || privRows.first['privacy_level'] != 'private') {
        failFence(
          4,
          'Private-referenced blob ${blob.sha256} not marked private',
        );
      }
    }
    if (privateFileIds.isNotEmpty) {
      final normalFtsRows = stagedFtsDb.select('SELECT doc_id FROM fts_normal');
      for (final row in normalFtsRows) {
        final docId = row['doc_id'] as String;
        if (privateFileIds.contains(docId)) {
          failFence(4, 'Private file $docId leaked into fts_normal');
        }
      }
    }

    // Fence 5: Legacy format 1 `vault.json` guard compatibility (R1).
    if (!await stagedVaultJsonV2.exists()) {
      failFence(5, 'Staged vault.json.v2 is missing');
    }
    final rawV2Text = await stagedVaultJsonV2.readAsString();
    final rawV2Sha = sha256OfFileSync(stagedVaultJsonV2);
    if (rawV2Sha != expectedV2Sha256) {
      failFence(5, 'Staged vault.json.v2 SHA-256 mismatch');
    }
    try {
      FileVaultMetaStore.assertLegacyVaultJsonGuardCompatible(rawV2Text);
    } catch (error) {
      failFence(5, 'Legacy vault.json guard check failed: $error');
    }
    final probe = FileVaultMetaStore.classify(rawV2Text);
    if (probe.kind != VaultJsonKind.format2) {
      failFence(5, 'Staged vault.json.v2 did not classify as format2');
    }

    // Fence 6: SQLite integrity_check == 'ok' & foreign_key_check empty.
    final mainIntegrity = stagedMainDb.select('PRAGMA integrity_check;');
    if (mainIntegrity.length != 1 || mainIntegrity.first.values.first != 'ok') {
      failFence(6, 'Staged blink.db integrity_check failed');
    }
    final fkViolations = stagedMainDb.select('PRAGMA foreign_key_check;');
    if (fkViolations.isNotEmpty) {
      failFence(
        6,
        'Staged blink.db has ${fkViolations.length} foreign_key_check violation(s)',
      );
    }
    final ftsIntegrity = stagedFtsDb.select('PRAGMA integrity_check;');
    if (ftsIntegrity.length != 1 || ftsIntegrity.first.values.first != 'ok') {
      failFence(6, 'Staged fts.db integrity_check failed');
    }
  }

  // ---------------------------------------------------------------------------
  // Plan construction (shared identically by `dryRun` and `migrate`)
  // ---------------------------------------------------------------------------

  _MigrationPlan _buildMigrationPlanFromDb({
    required Database sourceDb,
    required Directory vaultDir,
    required FileVaultFolderSettings folders,
    required int tzOffsetMinutes,
    required bool isAndroidCoRooted,
    required bool verifyBlobHashes,
  }) {
    final warnings = <MigrationWarning>[];
    final renames = <MigrationRenameItem>[];
    final rewrites = <MigrationRewriteItem>[];
    final targetFolders = <String>{};
    final takenCanonicalKeys = <String>{};

    // Reserve any pre-existing user files in root so we NEVER overwrite them (`SPK-FV-05` #10).
    final preexistingRootFiles = _collectPreexistingRootUserRelPaths(
      vaultDir,
      isAndroidCoRooted: isAndroidCoRooted,
    );
    final preexistingUserKeys = <String>{
      for (final rel in preexistingRootFiles)
        rules.canonicalKey(rules.toLogicalRelPath(rel)),
    };
    takenCanonicalKeys.addAll(preexistingUserKeys);

    final tables = _listTableNames(sourceDb);

    // Load open `sync_conflicts` for `raw_entry` (Schema v1 may lack this table).
    final openConflictByLocalCopyId = <String, _RawConflictInfo>{};
    if (tables.contains('sync_conflicts')) {
      final rows = sourceDb.select(
        "SELECT id, entity_type, entity_id, local_copy_id, remote_device_id, "
        "remote_device_name, remote_hlc_ts, created_at "
        "FROM sync_conflicts WHERE status = 'open' AND entity_type = 'raw_entry'",
      );
      for (final row in rows) {
        final copyId = row['local_copy_id'] as String;
        openConflictByLocalCopyId[copyId] = _RawConflictInfo(
          id: row['id'] as String,
          mainEntryId: row['entity_id'] as String,
          localCopyId: copyId,
          remoteDeviceName: (row['remote_device_name'] as String?) ?? '',
          createdAtUtc: DateTime.parse(row['created_at'] as String).toUtc(),
        );
      }
    }

    // Load pending outbox count.
    var pendingOutboxCount = 0;
    if (tables.contains('outbox_ops')) {
      pendingOutboxCount =
          (sourceDb
                  .select(
                    "SELECT COUNT(*) AS c FROM outbox_ops WHERE status = 'pending'",
                  )
                  .first['c']
              as int?) ??
          0;
    }

    // Load `raw_tasks` indexed by `origin_entry_id`.
    final tasksByEntryId = <String, List<_RawTaskRow>>{};
    if (tables.contains('raw_tasks')) {
      final taskRows = sourceDb.select(
        'SELECT id, title, status, origin_entry_id, origin_line_index, focus_date '
        'FROM raw_tasks WHERE deleted_at IS NULL AND origin_entry_id IS NOT NULL '
        'ORDER BY origin_line_index ASC, created_at ASC, id ASC',
      );
      for (final row in taskRows) {
        final originId = row['origin_entry_id'] as String;
        tasksByEntryId
            .putIfAbsent(originId, () => <_RawTaskRow>[])
            .add(
              _RawTaskRow(
                id: row['id'] as String,
                title: row['title'] as String,
                originLineIndex: row['origin_line_index'] as int?,
                focusDate: row['focus_date'] as String?,
              ),
            );
      }
    }

    // Load `raw_sources` to detect blob references from sources (`file_blob_sha256`, `cover_blob_sha256`).
    final sourceFileBlobBySourceId = <String, String>{};
    final activeBlobRefShas = <String>{};
    final privateBlobRefShas = <String>{};
    final sourceFileBlobShas = <String>{};
    if (tables.contains('raw_sources')) {
      final srcRows = sourceDb.select(
        'SELECT id, file_blob_sha256, cover_blob_sha256, privacy_level, deleted_at '
        'FROM raw_sources',
      );
      for (final row in srcRows) {
        final isActive = row['deleted_at'] == null;
        final isPriv = (row['privacy_level'] as String?) == 'private';
        final fileSha = (row['file_blob_sha256'] as String?)?.toLowerCase();
        final coverSha = (row['cover_blob_sha256'] as String?)?.toLowerCase();
        if (fileSha != null && isValidBlobSha256(fileSha)) {
          sourceFileBlobShas.add(fileSha);
          if (isActive) {
            activeBlobRefShas.add(fileSha);
            sourceFileBlobBySourceId[row['id'] as String] = fileSha;
          }
          if (isPriv) {
            privateBlobRefShas.add(fileSha);
          }
        }
        if (coverSha != null && isValidBlobSha256(coverSha)) {
          if (isActive) {
            activeBlobRefShas.add(coverSha);
          }
          if (isPriv) {
            privateBlobRefShas.add(coverSha);
          }
        }
      }
    }

    // Load all `raw_entries` deterministically: `(created_at ASC, id ASC)`.
    final rawEntryRows = sourceDb.select(
      'SELECT id, entry_kind, body_md, audio_blob_sha256, image_blob_sha256s, '
      'source_ref_id, capture_origin, privacy_level, revision, hlc_ts, '
      'created_at, updated_at, deleted_at '
      'FROM raw_entries ORDER BY created_at ASC, id ASC',
    );
    final rawEntries = <_RawEntryInput>[];
    final trashedBlobEarliestDelete = <String, DateTime>{};
    final allReferencedBlobShas = <String>{...activeBlobRefShas};

    for (final row in rawEntryRows) {
      final id = row['id'] as String;
      final kind =
          EntryKind.tryParse(row['entry_kind'] as String?) ?? EntryKind.blink;
      final bodyMd = row['body_md'] as String;
      final audioSha = (row['audio_blob_sha256'] as String?)?.toLowerCase();
      final imageShas = _decodeStringList(row['image_blob_sha256s'] as String?)
          .map((s) => s.toLowerCase())
          .where(isValidBlobSha256)
          .toList(growable: false);
      final privacy =
          PrivacyLevel.tryParse(row['privacy_level'] as String?) ??
          PrivacyLevel.normal;
      final rawCreatedAt = row['created_at'] as String;
      final createdAtUtc = DateTime.parse(rawCreatedAt).toUtc();
      final deletedAtRaw = row['deleted_at'] as String?;
      final deletedAtUtc = deletedAtRaw == null
          ? null
          : DateTime.parse(deletedAtRaw).toUtc();

      final inlineShas = MigrationMapper.extractInlineBlobShas(bodyMd);
      final entryBlobShas = <String>{
        if (audioSha != null && isValidBlobSha256(audioSha)) audioSha,
        ...imageShas,
        ...inlineShas,
      };
      allReferencedBlobShas.addAll(entryBlobShas);

      if (deletedAtUtc == null) {
        activeBlobRefShas.addAll(entryBlobShas);
      } else {
        for (final sha in entryBlobShas) {
          final prev = trashedBlobEarliestDelete[sha];
          if (prev == null || deletedAtUtc.isBefore(prev)) {
            trashedBlobEarliestDelete[sha] = deletedAtUtc;
          }
        }
      }
      if (privacy == PrivacyLevel.private) {
        privateBlobRefShas.addAll(entryBlobShas);
      }

      rawEntries.add(
        _RawEntryInput(
          id: id,
          entryKind: kind,
          bodyMd: bodyMd,
          audioBlobSha256: audioSha,
          imageBlobSha256s: imageShas,
          privacyLevel: privacy,
          rawCreatedAt: rawCreatedAt,
          createdAtUtc: createdAtUtc,
          deletedAtUtc: deletedAtUtc,
        ),
      );
    }

    // -------------------------------------------------------------------------
    // Phase A: Plan `media_blobs` materialization paths & verify source hashes
    // -------------------------------------------------------------------------
    final activeBlobs = <_PlannedBlob>[];
    final trashedBlobs = <_PlannedBlob>[];
    final missingBlobs = <String>[];
    final unreferencedBlobPaths = <String>[];
    final blobRelPathBySha = <String, String>{};
    final activeBlobShas = <String>{};
    final usedTrashRelPaths = <String>{};
    var totalMediaBlobs = 0;
    var estimatedOutputBytes = 0;

    if (tables.contains('media_blobs')) {
      final blobRows = sourceDb.select(
        'SELECT sha256, mime_type, byte_size, storage_rel_path, created_at '
        'FROM media_blobs ORDER BY created_at ASC, sha256 ASC',
      );
      totalMediaBlobs = blobRows.length;
      for (final row in blobRows) {
        final sha = (row['sha256'] as String).toLowerCase();
        final mimeType = row['mime_type'] as String;
        final byteSize = row['byte_size'] as int;
        final storageRel = row['storage_rel_path'] as String;
        final rawCreated = row['created_at'] as String;
        final createdAtUtc = DateTime.parse(rawCreated).toUtc();

        final diskFile = File(
          p.joinAll(<String>[vaultDir.path, ...storageRel.split('/')]),
        );
        if (!diskFile.existsSync()) {
          missingBlobs.add(sha);
          warnings.add(
            MigrationWarning(
              code: MigrationDiagnosticCodes.missingBlobFile,
              message: '附件源文件缺失（$sha），迁移将跳过该文件且不造假文件。',
              blocking: false,
              subjectPath: storageRel,
            ),
          );
          continue;
        }
        if (verifyBlobHashes) {
          final actualLen = diskFile.lengthSync();
          final actualSha = sha256OfFileSync(diskFile);
          if (actualLen != byteSize || actualSha != sha) {
            warnings.add(
              MigrationWarning(
                code: MigrationDiagnosticCodes.blobHashMismatch,
                message: '附件 $sha 字节大小或 SHA-256 校验失败，请检查原库文件完整性。',
                blocking: true,
                subjectPath: storageRel,
              ),
            );
            continue;
          }
        }

        final isReferencedByActive = activeBlobRefShas.contains(sha);
        final trashDeleteTime = trashedBlobEarliestDelete[sha];
        final isTrashOnly = !isReferencedByActive && trashDeleteTime != null;
        final isUnreferencedOrphan = !allReferencedBlobShas.contains(sha);
        final isPrivateRef = privateBlobRefShas.contains(sha);
        final createdAtOffset = MigrationMapper.preserveOrFormatOffsetTimestamp(
          rawCreated,
          tzOffsetMinutes,
        );

        final alloc = MigrationMapper.allocateAttachmentPath(
          sha256: sha,
          mimeType: mimeType,
          createdAtUtc: createdAtUtc,
          tzOffsetMinutes: tzOffsetMinutes,
          folders: folders,
          takenCanonicalKeys: isTrashOnly ? <String>{} : takenCanonicalKeys,
        );
        blobRelPathBySha[sha] = alloc.relPath;
        estimatedOutputBytes += byteSize;

        if (isTrashOnly) {
          final trashRel = _uniqueTrashRelPath(
            trashDeleteTime,
            alloc.relPath,
            usedTrashRelPaths,
          );
          trashedBlobs.add(
            _PlannedBlob(
              fileId: generateUuidV7(timestamp: createdAtUtc),
              sha256: sha,
              mimeType: mimeType,
              byteSize: byteSize,
              storageRelPath: storageRel,
              targetRelPath: alloc.relPath,
              createdAtOffset: createdAtOffset,
              isPrivateReferenced: isPrivateRef,
              isSourceFile: sourceFileBlobShas.contains(sha),
              deletedAtUtc: trashDeleteTime,
              trashRelPath: trashRel,
            ),
          );
        } else {
          activeBlobShas.add(sha);
          _recordTargetFolder(alloc.relPath, targetFolders);
          if (isUnreferencedOrphan) {
            unreferencedBlobPaths.add(alloc.relPath);
            warnings.add(
              MigrationWarning(
                code: MigrationDiagnosticCodes.unreferencedBlob,
                message: '未被引用的孤儿附件已保留到 ${alloc.relPath}。',
                blocking: false,
                subjectPath: alloc.relPath,
              ),
            );
          }
          activeBlobs.add(
            _PlannedBlob(
              fileId: generateUuidV7(timestamp: createdAtUtc),
              sha256: sha,
              mimeType: mimeType,
              byteSize: byteSize,
              storageRelPath: storageRel,
              targetRelPath: alloc.relPath,
              createdAtOffset: createdAtOffset,
              isPrivateReferenced: isPrivateRef,
              isSourceFile: sourceFileBlobShas.contains(sha),
            ),
          );
        }
      }
    }

    // Build sourceId -> materialized active file relPath map for `[[book:...]]`.
    final activeSourceFileRelPathById = <String, String>{};
    for (final entry in sourceFileBlobBySourceId.entries) {
      final rel = blobRelPathBySha[entry.value];
      if (rel != null && activeBlobShas.contains(entry.value)) {
        activeSourceFileRelPathById[entry.key] = rel;
      }
    }

    // -------------------------------------------------------------------------
    // Phase B: Allocate entry paths (main entries first, then open conflict copies)
    // -------------------------------------------------------------------------
    final activeMainEntries = <_RawEntryInput>[];
    final activeConflictEntries = <_RawEntryInput>[];
    final trashedRawEntries = <_RawEntryInput>[];

    for (final entry in rawEntries) {
      if (entry.isTrashed) {
        trashedRawEntries.add(entry);
      } else if (openConflictByLocalCopyId.containsKey(entry.id)) {
        activeConflictEntries.add(entry);
      } else {
        activeMainEntries.add(entry);
      }
    }

    final activeEntryRelPathById = <String, String>{};
    final allocatedEntries =
        <
          ({
            _RawEntryInput raw,
            String targetRelPath,
            MigratedFileKind manifestKind,
            String? trashRelPath,
          })
        >[];

    var memoCount = 0;
    var noteCount = 0;
    var conflictCopyCount = 0;

    // B1: Active non-conflict entries.
    for (final entry in activeMainEntries) {
      if (entry.entryKind == EntryKind.diary) {
        final alloc = MigrationMapper.allocateDiaryPath(
          bodyMd: entry.bodyMd,
          folders: folders,
          takenCanonicalKeys: takenCanonicalKeys,
        );
        activeEntryRelPathById[entry.id] = alloc.relPath;
        _recordTargetFolder(alloc.relPath, targetFolders);
        if (alloc.renamed) {
          renames.add(
            MigrationRenameItem(
              sourceId: entry.id,
              originalLabel: alloc.rawFirstLine.isEmpty
                  ? '(空标题)'
                  : alloc.rawFirstLine,
              targetRelPath: alloc.relPath,
              reason: alloc.renameReason!,
            ),
          );
        }
        if (alloc.deduped &&
            preexistingUserKeys.contains(
              rules.canonicalKey(
                '${folders.normalizedNotesDir}/${alloc.sanitizedStem}.md',
              ),
            )) {
          warnings.add(
            MigrationWarning(
              code: MigrationDiagnosticCodes.existingRootFileCollision,
              message: '根目录已有同名文件，笔记已自动避让为 ${alloc.relPath}。',
              blocking: false,
              subjectPath: alloc.relPath,
            ),
          );
        }
        noteCount++;
        allocatedEntries.add((
          raw: entry,
          targetRelPath: alloc.relPath,
          manifestKind: MigratedFileKind.note,
          trashRelPath: null,
        ));
      } else {
        final alloc = MigrationMapper.allocateMemoPath(
          createdAtUtc: entry.createdAtUtc,
          tzOffsetMinutes: tzOffsetMinutes,
          folders: folders,
          takenCanonicalKeys: takenCanonicalKeys,
        );
        activeEntryRelPathById[entry.id] = alloc.relPath;
        _recordTargetFolder(alloc.relPath, targetFolders);
        if (alloc.deduped) {
          renames.add(
            MigrationRenameItem(
              sourceId: entry.id,
              originalLabel: entry.rawCreatedAt,
              targetRelPath: alloc.relPath,
              reason: 'same_second_dedupe',
            ),
          );
        }
        memoCount++;
        allocatedEntries.add((
          raw: entry,
          targetRelPath: alloc.relPath,
          manifestKind: MigratedFileKind.memo,
          trashRelPath: null,
        ));
      }
    }

    // B2: Active open conflict copies (`sync_conflicts.local_copy_id`), placed
    // alongside their migrated main entry (`SPK-FV-05` §6.3 #8).
    for (final entry in activeConflictEntries) {
      final conflict = openConflictByLocalCopyId[entry.id]!;
      final mainRelPath = activeEntryRelPathById[conflict.mainEntryId];
      if (mainRelPath != null) {
        final alloc = MigrationMapper.allocateConflictCopyPath(
          mainRelPath: mainRelPath,
          remoteDeviceName: conflict.remoteDeviceName,
          conflictCreatedAtUtc: conflict.createdAtUtc,
          tzOffsetMinutes: tzOffsetMinutes,
          takenCanonicalKeys: takenCanonicalKeys,
        );
        activeEntryRelPathById[entry.id] = alloc.relPath;
        _recordTargetFolder(alloc.relPath, targetFolders);
        conflictCopyCount++;
        allocatedEntries.add((
          raw: entry,
          targetRelPath: alloc.relPath,
          manifestKind: MigratedFileKind.conflictCopy,
          trashRelPath: null,
        ));
      } else {
        // Fallback if main entry was deleted: migrate as normal diary/memo.
        final alloc = MigrationMapper.allocateDiaryPath(
          bodyMd: entry.bodyMd,
          folders: folders,
          takenCanonicalKeys: takenCanonicalKeys,
        );
        activeEntryRelPathById[entry.id] = alloc.relPath;
        _recordTargetFolder(alloc.relPath, targetFolders);
        conflictCopyCount++;
        allocatedEntries.add((
          raw: entry,
          targetRelPath: alloc.relPath,
          manifestKind: MigratedFileKind.conflictCopy,
          trashRelPath: null,
        ));
      }
    }

    // B3: Trashed entries -> `.blink/trash/<stamp>/<would-be-relPath>`.
    final trashLogicalKeys = <String>{};
    for (final entry in trashedRawEntries) {
      final String relPath;
      final MigratedFileKind kind;
      if (entry.entryKind == EntryKind.diary) {
        final alloc = MigrationMapper.allocateDiaryPath(
          bodyMd: entry.bodyMd,
          folders: folders,
          takenCanonicalKeys: trashLogicalKeys,
        );
        relPath = alloc.relPath;
        kind = MigratedFileKind.note;
      } else {
        final alloc = MigrationMapper.allocateMemoPath(
          createdAtUtc: entry.createdAtUtc,
          tzOffsetMinutes: tzOffsetMinutes,
          folders: folders,
          takenCanonicalKeys: trashLogicalKeys,
        );
        relPath = alloc.relPath;
        kind = MigratedFileKind.memo;
      }
      final trashRel = _uniqueTrashRelPath(
        entry.deletedAtUtc!,
        relPath,
        usedTrashRelPaths,
      );
      allocatedEntries.add((
        raw: entry,
        targetRelPath: relPath,
        manifestKind: kind,
        trashRelPath: trashRel,
      ));
    }

    // -------------------------------------------------------------------------
    // Phase C: Transform entry bodies (links, attachments, `#private`)
    // -------------------------------------------------------------------------
    final plannedActiveEntries = <_PlannedEntry>[];
    final plannedTrashedEntries = <_PlannedEntry>[];
    var brokenOrTrashedLinkCount = 0;
    var privateTagAppendCount = 0;
    var linksRewrittenCount = 0;
    var estimatedHistoryBytes = 0;

    for (final alloc in allocatedEntries) {
      final raw = alloc.raw;
      final transformed = MigrationMapper.transformEntryBody(
        entryId: raw.id,
        targetRelPath: alloc.targetRelPath,
        rawBodyMd: raw.bodyMd,
        privacyLevel: raw.privacyLevel,
        audioBlobSha256: raw.audioBlobSha256,
        imageBlobSha256s: raw.imageBlobSha256s,
        activeEntryRelPathById: activeEntryRelPathById,
        activeSourceFileRelPathById: activeSourceFileRelPathById,
        blobRelPathBySha256: blobRelPathBySha,
        activeBlobShas: activeBlobShas,
        isTrashedEntry: raw.isTrashed,
      );

      rewrites.addAll(transformed.rewrites);
      brokenOrTrashedLinkCount += transformed.brokenOrTrashedLinks;
      if (transformed.privateTagAppended) {
        privateTagAppendCount += 1;
      }
      for (final rw in transformed.rewrites) {
        if (rw.kind == 'legacy_entry_link' ||
            rw.kind == 'legacy_book_link' ||
            rw.kind == 'legacy_blob_link') {
          linksRewrittenCount += 1;
        }
      }

      final utf8Len = utf8.encode(transformed.bodyMd).length;
      estimatedOutputBytes += utf8Len;
      estimatedHistoryBytes += utf8Len;

      final planned = _PlannedEntry(
        fileId: generateUuidV7(timestamp: raw.createdAtUtc),
        legacyId: raw.id,
        targetRelPath: alloc.targetRelPath,
        manifestKind: alloc.manifestKind,
        transformedBodyMd: transformed.bodyMd,
        privacyLevel: raw.privacyLevel,
        createdAtOffset: MigrationMapper.preserveOrFormatOffsetTimestamp(
          raw.rawCreatedAt,
          tzOffsetMinutes,
        ),
        prependedLineOffset: transformed.prependedLineOffset,
        legacyTasks: tasksByEntryId[raw.id] ?? const <_RawTaskRow>[],
        deletedAtUtc: raw.deletedAtUtc,
        trashRelPath: alloc.trashRelPath,
      );

      if (raw.isTrashed) {
        plannedTrashedEntries.add(planned);
      } else {
        plannedActiveEntries.add(planned);
      }
    }

    if (brokenOrTrashedLinkCount > 0) {
      warnings.add(
        MigrationWarning(
          code: MigrationDiagnosticCodes.brokenOrTrashedLink,
          message:
              '有 $brokenOrTrashedLinkCount 处旧链接指向回收站或已删除目标，已保留原写法并按失效链接展示。',
          blocking: false,
        ),
      );
    }
    if (privateTagAppendCount > 0) {
      warnings.add(
        MigrationWarning(
          code: MigrationDiagnosticCodes.privateTagAppended,
          message:
              '已为 $privateTagAppendCount 条缺独立 #private 标记的私密条目补写 #private。',
          blocking: false,
        ),
      );
    }

    return _MigrationPlan(
      activeEntries: plannedActiveEntries,
      trashedEntries: plannedTrashedEntries,
      activeBlobs: activeBlobs,
      trashedBlobs: trashedBlobs,
      missingBlobs: missingBlobs,
      totalMediaBlobs: totalMediaBlobs,
      memoCount: memoCount,
      noteCount: noteCount,
      conflictCopyCount: conflictCopyCount,
      pendingOutboxCount: pendingOutboxCount,
      brokenOrTrashedLinkCount: brokenOrTrashedLinkCount,
      privateTagAppendCount: privateTagAppendCount,
      linksRewrittenCount: linksRewrittenCount,
      estimatedOutputBytes: estimatedOutputBytes,
      estimatedHistoryBytes: estimatedHistoryBytes,
      targetFolders: targetFolders,
      renames: renames,
      rewrites: rewrites,
      unreferencedBlobPaths: unreferencedBlobPaths,
      preexistingRootFiles: preexistingRootFiles,
      warnings: warnings,
    );
  }

  // ---------------------------------------------------------------------------
  // Draft flushing (tri-state `privacy_locked`, `allowPrivacyDowngrade = false`)
  // ---------------------------------------------------------------------------

  _DraftFlushSummary _flushEditorDraftsInDb(
    Database db, {
    required DateTime nowUtc,
    required String deviceId,
    bool recordSyncOps = false,
  }) {
    final tables = _listTableNames(db);
    if (!tables.contains('editor_drafts')) {
      return const _DraftFlushSummary(
        flushedCount: 0,
        staleCount: 0,
        warnings: <MigrationWarning>[],
      );
    }

    final draftRows = db.select(
      'SELECT draft_key, body_md, entry_kind, privacy_locked, '
      'image_blob_sha256s, updated_at '
      'FROM editor_drafts ORDER BY updated_at ASC, draft_key ASC',
    );
    if (draftRows.isEmpty) {
      return const _DraftFlushSummary(
        flushedCount: 0,
        staleCount: 0,
        warnings: <MigrationWarning>[],
      );
    }

    final hasRawTasks = tables.contains('raw_tasks');
    final hasBfmLinks = tables.contains('ai_bfm_links');
    final hasSyncOplog = tables.contains('sync_oplog');
    final hasOutboxOps = tables.contains('outbox_ops');
    final oplogCols = hasSyncOplog
        ? _listColumnNames(db, 'sync_oplog')
        : const <String>{};
    final outboxCols = hasOutboxOps
        ? _listColumnNames(db, 'outbox_ops')
        : const <String>{};

    final hlc = HlcClock(nodeId: deviceId);
    final warnings = <MigrationWarning>[];
    var flushedCount = 0;
    var staleCount = 0;

    void syncLinksForEntry(
      String entryId,
      List<BfmParsedLink> links,
      PrivacyLevel privacyLevel,
    ) {
      if (!hasBfmLinks) {
        return;
      }
      db.execute(
        "DELETE FROM ai_bfm_links WHERE src_type = 'entry' AND src_id = ?",
        <Object?>[entryId],
      );
      for (final link in links) {
        db.execute(
          'INSERT INTO ai_bfm_links '
          '(id, src_type, src_id, target_kind, target_id, anchor, privacy_level) '
          "VALUES (?, 'entry', ?, ?, ?, ?, ?)",
          <Object?>[
            generateUuidV7(),
            entryId,
            link.targetKind.wireValue,
            link.targetId,
            link.anchor,
            privacyLevel.wireValue,
          ],
        );
      }
    }

    void insertTasksForNewEntry(
      String entryId,
      List<BfmTaskItem> parsedTasks,
      PrivacyLevel privacyLevel,
      DateTime atUtc,
    ) {
      if (!hasRawTasks || parsedTasks.isEmpty) {
        return;
      }
      final iso = atUtc.toIso8601String();
      for (final item in parsedTasks) {
        final taskId = generateUuidV7(timestamp: atUtc);
        final taskHlc = hlc.next(nowUtc: atUtc);
        final completedAt = item.status == TaskStatus.done ? iso : null;
        db.execute(
          'INSERT INTO raw_tasks '
          '(id, title, status, origin_entry_id, origin_annotation_id, origin_line_index, '
          'focus_date, completed_at, privacy_level, revision, hlc_ts, created_at, updated_at, deleted_at) '
          'VALUES (?, ?, ?, ?, NULL, ?, NULL, ?, ?, 1, ?, ?, ?, NULL)',
          <Object?>[
            taskId,
            item.title,
            item.status.wireValue,
            entryId,
            item.lineIndex,
            completedAt,
            privacyLevel.wireValue,
            taskHlc,
            iso,
            iso,
          ],
        );
      }
    }

    void reconcileTasksForUpdatedEntry(
      String entryId,
      List<BfmTaskItem> parsedTasks,
      PrivacyLevel privacyLevel,
      DateTime atUtc,
    ) {
      if (!hasRawTasks) {
        return;
      }
      final iso = atUtc.toIso8601String();
      final existingRows = db.select(
        'SELECT id, title, status, origin_line_index, completed_at, revision '
        'FROM raw_tasks WHERE origin_entry_id = ? AND deleted_at IS NULL '
        'ORDER BY origin_line_index ASC, created_at ASC, id ASC',
        <Object?>[entryId],
      );
      final remaining = List<Row>.of(existingRows);

      for (final item in parsedTasks) {
        int matchIdx = remaining.indexWhere(
          (r) => (r['origin_line_index'] as int?) == item.lineIndex,
        );
        if (matchIdx < 0) {
          matchIdx = remaining.indexWhere(
            (r) => (r['title'] as String) == item.title,
          );
        }
        if (matchIdx >= 0) {
          final prev = remaining.removeAt(matchIdx);
          final prevId = prev['id'] as String;
          final prevRev = (prev['revision'] as int?) ?? 1;
          final prevCompleted = prev['completed_at'] as String?;
          final completedAt = item.status == TaskStatus.done
              ? (prevCompleted ?? iso)
              : null;
          final taskHlc = hlc.next(nowUtc: atUtc);
          db.execute(
            'UPDATE raw_tasks SET title = ?, status = ?, origin_line_index = ?, '
            'completed_at = ?, privacy_level = ?, revision = ?, hlc_ts = ?, '
            'updated_at = ? WHERE id = ?',
            <Object?>[
              item.title,
              item.status.wireValue,
              item.lineIndex,
              completedAt,
              privacyLevel.wireValue,
              prevRev + 1,
              taskHlc,
              iso,
              prevId,
            ],
          );
        } else {
          final taskId = generateUuidV7(timestamp: atUtc);
          final taskHlc = hlc.next(nowUtc: atUtc);
          final completedAt = item.status == TaskStatus.done ? iso : null;
          db.execute(
            'INSERT INTO raw_tasks '
            '(id, title, status, origin_entry_id, origin_annotation_id, origin_line_index, '
            'focus_date, completed_at, privacy_level, revision, hlc_ts, created_at, updated_at, deleted_at) '
            'VALUES (?, ?, ?, ?, NULL, ?, NULL, ?, ?, 1, ?, ?, ?, NULL)',
            <Object?>[
              taskId,
              item.title,
              item.status.wireValue,
              entryId,
              item.lineIndex,
              completedAt,
              privacyLevel.wireValue,
              taskHlc,
              iso,
              iso,
            ],
          );
        }
      }

      for (final orphan in remaining) {
        db.execute(
          'UPDATE raw_tasks SET deleted_at = ?, updated_at = ?, privacy_level = ? '
          'WHERE id = ?',
          <Object?>[iso, iso, privacyLevel.wireValue, orphan['id']],
        );
      }

      if (privacyLevel == PrivacyLevel.private) {
        db.execute(
          "UPDATE raw_tasks SET privacy_level = 'private' "
          'WHERE origin_entry_id = ?',
          <Object?>[entryId],
        );
      }
    }

    void cascadePrivacyToLegacySyncLogs(String entryId) {
      if (hasSyncOplog) {
        if (hasRawTasks) {
          db.execute(
            "UPDATE sync_oplog SET privacy_level = 'private' "
            'WHERE entity_id = ? '
            "   OR (entity_type = 'raw_task' AND entity_id IN ("
            '        SELECT id FROM raw_tasks WHERE origin_entry_id = ?'
            '      ))',
            <Object?>[entryId, entryId],
          );
        } else {
          db.execute(
            "UPDATE sync_oplog SET privacy_level = 'private' WHERE entity_id = ?",
            <Object?>[entryId],
          );
        }
      }
      if (hasOutboxOps) {
        if (hasRawTasks) {
          db.execute(
            "UPDATE outbox_ops SET privacy_level = 'private' "
            'WHERE entity_id = ? '
            "   OR (entity_type = 'raw_task' AND entity_id IN ("
            '        SELECT id FROM raw_tasks WHERE origin_entry_id = ?'
            '      ))',
            <Object?>[entryId, entryId],
          );
        } else {
          db.execute(
            "UPDATE outbox_ops SET privacy_level = 'private' WHERE entity_id = ?",
            <Object?>[entryId],
          );
        }
      }
    }

    void appendLegacySyncOp({
      required String entryId,
      required String opType,
      required int baseRevision,
      required String hlcTs,
      required PrivacyLevel privacyLevel,
      required Map<String, Object?> payload,
      required String createdAtIso,
    }) {
      if (!recordSyncOps) {
        return;
      }
      final clientOpId = generateUuidV7();
      final payloadJson = jsonEncode(payload);
      if (hasSyncOplog) {
        final hasBase = oplogCols.contains('base_revision');
        final hasOrigin = oplogCols.contains('op_origin');
        if (hasBase && hasOrigin) {
          db.execute(
            'INSERT INTO sync_oplog '
            '(device_id, client_op_id, hlc_ts, base_revision, entity_layer, entity_type, '
            'entity_id, op_type, op_origin, privacy_level, payload_json, created_at) '
            "VALUES (?, ?, ?, ?, 'raw', 'raw_entry', ?, ?, 'app_ui', ?, ?, ?)",
            <Object?>[
              deviceId,
              clientOpId,
              hlcTs,
              baseRevision,
              entryId,
              opType,
              privacyLevel.wireValue,
              payloadJson,
              createdAtIso,
            ],
          );
        } else {
          db.execute(
            'INSERT INTO sync_oplog '
            '(device_id, client_op_id, hlc_ts, entity_layer, entity_type, '
            'entity_id, op_type, privacy_level, payload_json, created_at) '
            "VALUES (?, ?, ?, 'raw', 'raw_entry', ?, ?, ?, ?, ?)",
            <Object?>[
              deviceId,
              clientOpId,
              hlcTs,
              entryId,
              opType,
              privacyLevel.wireValue,
              payloadJson,
              createdAtIso,
            ],
          );
        }
      }
      if (hasOutboxOps) {
        final hasBase = outboxCols.contains('base_revision');
        final hasOrigin = outboxCols.contains('op_origin');
        if (hasBase && hasOrigin) {
          db.execute(
            'INSERT INTO outbox_ops '
            '(client_op_id, device_id, hlc_ts, base_revision, entity_layer, entity_type, '
            'entity_id, op_type, op_origin, privacy_level, payload_json, status, created_at) '
            "VALUES (?, ?, ?, ?, 'raw', 'raw_entry', ?, ?, 'app_ui', ?, ?, 'pending', ?)",
            <Object?>[
              clientOpId,
              deviceId,
              hlcTs,
              baseRevision,
              entryId,
              opType,
              privacyLevel.wireValue,
              payloadJson,
              createdAtIso,
            ],
          );
        } else {
          db.execute(
            'INSERT INTO outbox_ops '
            '(client_op_id, device_id, hlc_ts, entity_layer, entity_type, '
            'entity_id, op_type, privacy_level, payload_json, status, created_at) '
            "VALUES (?, ?, ?, 'raw', 'raw_entry', ?, ?, ?, ?, 'pending', ?)",
            <Object?>[
              clientOpId,
              deviceId,
              hlcTs,
              entryId,
              opType,
              privacyLevel.wireValue,
              payloadJson,
              createdAtIso,
            ],
          );
        }
      }
    }

    db.execute('BEGIN IMMEDIATE;');
    try {
      for (final row in draftRows) {
        final draftKey = row['draft_key'] as String;
        final bodyMd = row['body_md'] as String;
        final entryKind =
            EntryKind.tryParse(row['entry_kind'] as String?) ?? EntryKind.blink;
        // Tri-state: 0=unlocked, 1=locked private, 2=downgrade intent.
        // Automatic pre-migration flush enforces `allowPrivacyDowngrade = false`.
        final privacyState = (row['privacy_locked'] as int?) ?? 0;
        final imagesJson = (row['image_blob_sha256s'] as String?) ?? '[]';
        final images = _decodeStringList(imagesJson);
        final updatedAtRaw = row['updated_at'] as String;
        final draftUpdatedUtc = DateTime.parse(updatedAtRaw).toUtc();

        final parsed = _bfm.parse(bodyMd);
        final draftWantsPrivate = privacyState == 1 || parsed.hasPrivateToken;

        if (draftKey.startsWith('entry:')) {
          final targetId = draftKey.substring('entry:'.length);
          final existingRows = db.select(
            'SELECT id, privacy_level, revision, created_at, updated_at, '
            'audio_blob_sha256, image_blob_sha256s, source_ref_id, '
            'capture_origin, deleted_at '
            'FROM raw_entries WHERE id = ? LIMIT 1',
            <Object?>[targetId],
          );
          if (existingRows.isNotEmpty) {
            final existing = existingRows.first;
            final existingUpdatedUtc = DateTime.parse(
              existing['updated_at'] as String,
            ).toUtc();
            if (draftUpdatedUtc.isBefore(existingUpdatedUtc)) {
              // Stale draft: preserve newer entry and discard stale slot.
              db.execute(
                'DELETE FROM editor_drafts WHERE draft_key = ?',
                <Object?>[draftKey],
              );
              staleCount++;
              warnings.add(
                MigrationWarning(
                  code: MigrationDiagnosticCodes.staleDraftDiscarded,
                  message: '草稿 $draftKey 早于条目最新更新时间，已保留较新正文。',
                  blocking: false,
                ),
              );
              continue;
            }

            final existingPrivacy =
                PrivacyLevel.tryParse(existing['privacy_level'] as String?) ??
                PrivacyLevel.normal;
            // Enforce `allowPrivacyDowngrade = false`: once private, stays private
            // even when `privacy_locked == 2`!
            final nextPrivacy =
                (existingPrivacy == PrivacyLevel.private || draftWantsPrivate)
                ? PrivacyLevel.private
                : PrivacyLevel.normal;
            final prevRevision = (existing['revision'] as int?) ?? 1;
            final nextRevision = prevRevision + 1;
            final nextHlc = hlc.next(nowUtc: draftUpdatedUtc);
            final effectiveImages = images.isNotEmpty
                ? images
                : _decodeStringList(
                    existing['image_blob_sha256s'] as String? ?? '[]',
                  );
            final effectiveImagesJson = jsonEncode(effectiveImages);
            final effectiveSourceRef =
                parsed.sourceRefId ?? existing['source_ref_id'] as String?;
            final updatedIso = draftUpdatedUtc.toIso8601String();

            db.execute(
              'UPDATE raw_entries SET entry_kind = ?, body_md = ?, '
              'image_blob_sha256s = ?, source_ref_id = ?, privacy_level = ?, '
              'revision = ?, hlc_ts = ?, updated_at = ? WHERE id = ?',
              <Object?>[
                entryKind.wireValue,
                bodyMd,
                effectiveImagesJson,
                effectiveSourceRef,
                nextPrivacy.wireValue,
                nextRevision,
                nextHlc,
                updatedIso,
                targetId,
              ],
            );
            reconcileTasksForUpdatedEntry(
              targetId,
              parsed.tasks,
              nextPrivacy,
              draftUpdatedUtc,
            );
            syncLinksForEntry(targetId, parsed.links, nextPrivacy);
            if (nextPrivacy == PrivacyLevel.private) {
              cascadePrivacyToLegacySyncLogs(targetId);
            }
            appendLegacySyncOp(
              entryId: targetId,
              opType: 'update',
              baseRevision: prevRevision,
              hlcTs: nextHlc,
              privacyLevel: nextPrivacy,
              createdAtIso: updatedIso,
              payload: <String, Object?>{
                'id': targetId,
                'entry_kind': entryKind.wireValue,
                'body_md': bodyMd,
                'audio_blob_sha256': existing['audio_blob_sha256'] as String?,
                'image_blob_sha256s': effectiveImages,
                'source_ref_id': effectiveSourceRef,
                'capture_origin':
                    (existing['capture_origin'] as String?) ?? 'app_ui',
                'privacy_level': nextPrivacy.wireValue,
                'revision': nextRevision,
                'hlc_ts': nextHlc,
                'created_at': existing['created_at'] as String,
                'updated_at': updatedIso,
                'deleted_at': existing['deleted_at'] as String?,
              },
            );
            db.execute(
              'DELETE FROM editor_drafts WHERE draft_key = ?',
              <Object?>[draftKey],
            );
            flushedCount++;
            continue;
          }

          // Orphan draft whose target entry was deleted/purged: recover as new entry.
          if (bodyMd.trim().isNotEmpty || images.isNotEmpty) {
            final newId = generateUuidV7(timestamp: draftUpdatedUtc);
            final nextHlc = hlc.next(nowUtc: draftUpdatedUtc);
            final iso = draftUpdatedUtc.toIso8601String();
            final newPrivacy = draftWantsPrivate
                ? PrivacyLevel.private
                : PrivacyLevel.normal;
            db.execute(
              'INSERT INTO raw_entries '
              '(id, entry_kind, body_md, audio_blob_sha256, image_blob_sha256s, '
              'source_ref_id, capture_origin, privacy_level, revision, hlc_ts, '
              'created_at, updated_at, deleted_at) '
              "VALUES (?, ?, ?, NULL, ?, ?, 'app_ui', ?, 1, ?, ?, ?, NULL)",
              <Object?>[
                newId,
                entryKind.wireValue,
                bodyMd,
                jsonEncode(images),
                parsed.sourceRefId,
                newPrivacy.wireValue,
                nextHlc,
                iso,
                iso,
              ],
            );
            insertTasksForNewEntry(
              newId,
              parsed.tasks,
              newPrivacy,
              draftUpdatedUtc,
            );
            syncLinksForEntry(newId, parsed.links, newPrivacy);
            appendLegacySyncOp(
              entryId: newId,
              opType: 'create',
              baseRevision: 0,
              hlcTs: nextHlc,
              privacyLevel: newPrivacy,
              createdAtIso: iso,
              payload: <String, Object?>{
                'id': newId,
                'entry_kind': entryKind.wireValue,
                'body_md': bodyMd,
                'audio_blob_sha256': null,
                'image_blob_sha256s': images,
                'source_ref_id': parsed.sourceRefId,
                'capture_origin': 'app_ui',
                'privacy_level': newPrivacy.wireValue,
                'revision': 1,
                'hlc_ts': nextHlc,
                'created_at': iso,
                'updated_at': iso,
                'deleted_at': null,
              },
            );
            flushedCount++;
            warnings.add(
              MigrationWarning(
                code: MigrationDiagnosticCodes.orphanDraftRecovered,
                message: '孤儿草稿 $draftKey 已恢复为新条目。',
                blocking: false,
              ),
            );
          }
          db.execute('DELETE FROM editor_drafts WHERE draft_key = ?', <Object?>[
            draftKey,
          ]);
        } else {
          // `inbox` or other draft key -> create new entry if non-empty.
          if (bodyMd.trim().isNotEmpty || images.isNotEmpty) {
            final newId = generateUuidV7(timestamp: draftUpdatedUtc);
            final nextHlc = hlc.next(nowUtc: draftUpdatedUtc);
            final iso = draftUpdatedUtc.toIso8601String();
            final newPrivacy = draftWantsPrivate
                ? PrivacyLevel.private
                : PrivacyLevel.normal;
            db.execute(
              'INSERT INTO raw_entries '
              '(id, entry_kind, body_md, audio_blob_sha256, image_blob_sha256s, '
              'source_ref_id, capture_origin, privacy_level, revision, hlc_ts, '
              'created_at, updated_at, deleted_at) '
              "VALUES (?, ?, ?, NULL, ?, ?, 'app_ui', ?, 1, ?, ?, ?, NULL)",
              <Object?>[
                newId,
                entryKind.wireValue,
                bodyMd,
                jsonEncode(images),
                parsed.sourceRefId,
                newPrivacy.wireValue,
                nextHlc,
                iso,
                iso,
              ],
            );
            insertTasksForNewEntry(
              newId,
              parsed.tasks,
              newPrivacy,
              draftUpdatedUtc,
            );
            syncLinksForEntry(newId, parsed.links, newPrivacy);
            appendLegacySyncOp(
              entryId: newId,
              opType: 'create',
              baseRevision: 0,
              hlcTs: nextHlc,
              privacyLevel: newPrivacy,
              createdAtIso: iso,
              payload: <String, Object?>{
                'id': newId,
                'entry_kind': entryKind.wireValue,
                'body_md': bodyMd,
                'audio_blob_sha256': null,
                'image_blob_sha256s': images,
                'source_ref_id': parsed.sourceRefId,
                'capture_origin': 'app_ui',
                'privacy_level': newPrivacy.wireValue,
                'revision': 1,
                'hlc_ts': nextHlc,
                'created_at': iso,
                'updated_at': iso,
                'deleted_at': null,
              },
            );
            flushedCount++;
          }
          db.execute('DELETE FROM editor_drafts WHERE draft_key = ?', <Object?>[
            draftKey,
          ]);
        }
      }
      db.execute('COMMIT;');
    } catch (_) {
      try {
        db.execute('ROLLBACK;');
      } catch (_) {}
      rethrow;
    }

    return _DraftFlushSummary(
      flushedCount: flushedCount,
      staleCount: staleCount,
      warnings: warnings,
    );
  }

  // ---------------------------------------------------------------------------
  // Task focus plans, preserved sync & structured tables
  // ---------------------------------------------------------------------------

  void _preserveTaskFocusDates(
    Database stagedMainDb, {
    required String fileId,
    required String transformedBodyMd,
    required int prependedLineOffset,
    required List<_RawTaskRow> legacyTasks,
    required String nowIso,
  }) {
    final withFocus = legacyTasks
        .where((t) => t.focusDate != null && t.focusDate!.trim().isNotEmpty)
        .toList(growable: false);
    if (withFocus.isEmpty) {
      return;
    }

    final extracted = _bfm.extractForIndex(transformedBodyMd);
    final postTasks = extracted.document.tasks;
    if (postTasks.isEmpty) {
      return;
    }

    // Compute post-rewrite fingerprints `(normalizedText, occurrenceIndex)`.
    final seenCounts = <String, int>{};
    final fingerprinted =
        <({BfmTaskItem task, String normalizedText, int occurrenceIndex})>[];
    for (final task in postTasks) {
      final norm = normalizeTaskText(task.title);
      final occ = seenCounts[norm] ?? 0;
      seenCounts[norm] = occ + 1;
      fingerprinted.add((
        task: task,
        normalizedText: norm,
        occurrenceIndex: occ,
      ));
    }

    final usedPostIndices = <int>{};
    stagedMainDb.execute('BEGIN IMMEDIATE;');
    try {
      for (final rawTask in withFocus) {
        int? matchIdx;
        if (rawTask.originLineIndex != null) {
          final shiftedLine = rawTask.originLineIndex! + prependedLineOffset;
          for (var i = 0; i < fingerprinted.length; i++) {
            if (!usedPostIndices.contains(i) &&
                fingerprinted[i].task.lineIndex == shiftedLine) {
              matchIdx = i;
              break;
            }
          }
        }
        if (matchIdx == null) {
          final rawNorm = normalizeTaskText(rawTask.title);
          for (var i = 0; i < fingerprinted.length; i++) {
            if (!usedPostIndices.contains(i) &&
                fingerprinted[i].normalizedText == rawNorm) {
              matchIdx = i;
              break;
            }
          }
        }
        if (matchIdx == null) {
          continue;
        }
        usedPostIndices.add(matchIdx);
        final fp = fingerprinted[matchIdx];
        stagedMainDb.execute(
          'INSERT INTO file_task_plans '
          '(file_id, normalized_text, occurrence_index, focus_date, updated_at) '
          'VALUES (?, ?, ?, ?, ?) '
          'ON CONFLICT(file_id, normalized_text, occurrence_index) '
          'DO UPDATE SET focus_date = excluded.focus_date, updated_at = excluded.updated_at',
          <Object?>[
            fileId,
            fp.normalizedText,
            fp.occurrenceIndex,
            rawTask.focusDate,
            nowIso,
          ],
        );
      }
      stagedMainDb.execute('COMMIT;');
    } catch (_) {
      try {
        stagedMainDb.execute('ROLLBACK;');
      } catch (_) {}
      rethrow;
    }
  }

  void _initializeRetainedFormat1SupportTables(Database db) {
    db.execute('''
CREATE TABLE IF NOT EXISTS raw_sources (
  id TEXT PRIMARY KEY,
  source_kind TEXT NOT NULL,
  title TEXT NOT NULL,
  authors_json TEXT NOT NULL DEFAULT '[]',
  origin_url TEXT NULL,
  file_blob_sha256 TEXT NULL,
  cover_blob_sha256 TEXT NULL,
  ast_version INTEGER NOT NULL DEFAULT 1,
  ingest_state TEXT NOT NULL DEFAULT 'queued',
  ingest_error TEXT NULL,
  text_layer TEXT NOT NULL DEFAULT 'not_applicable',
  reading_progress_json TEXT NOT NULL DEFAULT '{}',
  privacy_level TEXT NOT NULL DEFAULT 'normal',
  revision INTEGER NOT NULL DEFAULT 1,
  hlc_ts TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT NULL
);

CREATE TABLE IF NOT EXISTS raw_source_chapters (
  source_id TEXT NOT NULL REFERENCES raw_sources(id) ON DELETE CASCADE,
  chapter_id TEXT NOT NULL,
  order_index INTEGER NOT NULL,
  chapter_title TEXT NOT NULL,
  ast_json TEXT NOT NULL,
  plain_text_len INTEGER NOT NULL DEFAULT 0,
  ast_sha256 TEXT NOT NULL,
  PRIMARY KEY (source_id, chapter_id)
);

CREATE TABLE IF NOT EXISTS raw_annotations (
  id TEXT PRIMARY KEY,
  source_id TEXT NOT NULL REFERENCES raw_sources(id) ON DELETE CASCADE,
  anchor_kind TEXT NOT NULL,
  anchor_json TEXT NOT NULL,
  quoted_excerpt TEXT NOT NULL,
  note_md TEXT NOT NULL,
  style_token TEXT NOT NULL DEFAULT 'highlight_yellow',
  anchor_status TEXT NOT NULL DEFAULT 'exact',
  privacy_level TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 1,
  hlc_ts TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT NULL
);

CREATE TABLE IF NOT EXISTS raw_marginalia_turns (
  id TEXT PRIMARY KEY,
  annotation_id TEXT NOT NULL REFERENCES raw_annotations(id) ON DELETE CASCADE,
  turn_index INTEGER NOT NULL,
  role TEXT NOT NULL,
  content_md TEXT NOT NULL,
  model_id TEXT NULL,
  privacy_level TEXT NOT NULL,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ai_entry_enrichments (
  entry_id TEXT PRIMARY KEY,
  intent_tags_json TEXT NOT NULL DEFAULT '[]',
  matched_source_ids_json TEXT NOT NULL DEFAULT '[]',
  verbatim_transcript_text TEXT NULL,
  clean_transcript_md TEXT NULL,
  ocr_extracted_quote TEXT NULL,
  model_id TEXT NOT NULL DEFAULT '',
  source_agent TEXT NOT NULL DEFAULT '',
  privacy_level TEXT NOT NULL,
  computed_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ai_task_candidates (
  id TEXT PRIMARY KEY,
  origin_type TEXT NOT NULL,
  origin_id TEXT NOT NULL,
  title TEXT NOT NULL,
  rationale_md TEXT NOT NULL DEFAULT '',
  suggested_focus_date TEXT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  privacy_level TEXT NOT NULL,
  model_id TEXT NOT NULL DEFAULT '',
  computed_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ai_echo_links (
  id TEXT PRIMARY KEY,
  subject_type TEXT NOT NULL,
  subject_id TEXT NOT NULL,
  echo_owner_type TEXT NOT NULL,
  echo_owner_id TEXT NOT NULL,
  similarity REAL NOT NULL,
  relation_kind TEXT NOT NULL,
  reason_md TEXT NOT NULL DEFAULT '',
  privacy_scope TEXT NOT NULL,
  model_id TEXT NOT NULL DEFAULT '',
  computed_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ai_syntheses (
  id TEXT PRIMARY KEY,
  synth_kind TEXT NOT NULL,
  period_key TEXT NOT NULL,
  target_source_id TEXT NULL,
  title TEXT NOT NULL,
  privacy_scope TEXT NOT NULL,
  render_surface TEXT NOT NULL,
  summary_md TEXT NOT NULL,
  view_html TEXT NOT NULL,
  artifact_html TEXT NULL,
  citations_json TEXT NOT NULL DEFAULT '[]',
  model_id TEXT NOT NULL DEFAULT '',
  source_agent TEXT NOT NULL DEFAULT '',
  computed_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ai_user_principles (
  id TEXT PRIMARY KEY,
  topic_slug TEXT NOT NULL,
  statement_md TEXT NOT NULL,
  view_html TEXT NULL,
  status TEXT NOT NULL DEFAULT 'candidate',
  evidence_ids_json TEXT NOT NULL DEFAULT '[]',
  supersedes_id TEXT NULL,
  privacy_level TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
''');
  }

  void _copyPreservedSyncAndStructuredTables({
    required Database sourceDb,
    required Database targetDb,
    required Map<String, String> entryFileIdByLegacyId,
    required int migratedFromOplogSeq,
    required String nowIso,
  }) {
    final srcTables = _listTableNames(sourceDb);

    targetDb.execute('BEGIN IMMEDIATE;');
    try {
      // 1. Preserve `sync_devices` verbatim (tolerating Schema v1 without `last_seen_at`).
      if (srcTables.contains('sync_devices')) {
        final devCols = _listColumnNames(sourceDb, 'sync_devices');
        final hasLastSeen = devCols.contains('last_seen_at');
        final rows = sourceDb.select(
          hasLastSeen
              ? 'SELECT device_id, device_name, token_sha256, revoked_at, last_seen_at, created_at FROM sync_devices'
              : 'SELECT device_id, device_name, token_sha256, revoked_at, NULL AS last_seen_at, created_at FROM sync_devices',
        );
        for (final row in rows) {
          targetDb.execute(
            'INSERT OR REPLACE INTO sync_devices '
            '(device_id, device_name, token_sha256, revoked_at, last_seen_at, created_at) '
            'VALUES (?, ?, ?, ?, ?, ?)',
            <Object?>[
              row['device_id'],
              row['device_name'],
              row['token_sha256'],
              row['revoked_at'],
              row['last_seen_at'],
              row['created_at'],
            ],
          );
        }
      }

      // 2. Preserve `sync_conflicts` with `raw_entry` IDs remapped to `vault_file`.
      if (srcTables.contains('sync_conflicts')) {
        final rows = sourceDb.select('SELECT * FROM sync_conflicts');
        for (final row in rows) {
          final rawType = row['entity_type'] as String;
          final rawEntityId = row['entity_id'] as String;
          final rawCopyId = row['local_copy_id'] as String;
          final mappedType = rawType == 'raw_entry' ? 'vault_file' : rawType;
          final mappedEntityId = rawType == 'raw_entry'
              ? (entryFileIdByLegacyId[rawEntityId] ?? rawEntityId)
              : rawEntityId;
          final mappedCopyId = rawType == 'raw_entry'
              ? (entryFileIdByLegacyId[rawCopyId] ?? rawCopyId)
              : rawCopyId;

          targetDb.execute(
            'INSERT OR REPLACE INTO sync_conflicts '
            '(id, entity_type, entity_id, local_copy_id, remote_device_id, '
            'remote_device_name, remote_hlc_ts, local_body_md, remote_body_md, '
            'status, resolution, created_at, resolved_at) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
            <Object?>[
              row['id'],
              mappedType,
              mappedEntityId,
              mappedCopyId,
              row['remote_device_id'],
              row['remote_device_name'],
              row['remote_hlc_ts'],
              row['local_body_md'],
              row['remote_body_md'],
              row['status'],
              row['resolution'],
              row['created_at'],
              row['resolved_at'],
            ],
          );
        }
      }

      // 3. Seed `sync_state`: format2_sync_occurred = '0' (unlocks 30-day rollback
      //    until first format 2 sync occurs).
      targetDb.execute(
        "INSERT OR REPLACE INTO sync_state (key, value, updated_at) "
        "VALUES ('format2_sync_occurred', '0', ?)",
        <Object?>[nowIso],
      );
      targetDb.execute(
        "INSERT OR REPLACE INTO sync_state (key, value, updated_at) "
        "VALUES ('migrated_from_oplog_seq', ?, ?)",
        <Object?>[migratedFromOplogSeq.toString(), nowIso],
      );

      // 4. Copy structured reader & AI derived tables in FK order.
      for (final table in const <String>[
        'raw_sources',
        'raw_source_chapters',
        'raw_annotations',
        'raw_marginalia_turns',
        'ai_entry_enrichments',
        'ai_task_candidates',
        'ai_echo_links',
        'ai_syntheses',
        'ai_user_principles',
      ]) {
        if (!srcTables.contains(table)) {
          continue;
        }
        _copyTableVerbatim(sourceDb, targetDb, table);
      }

      targetDb.execute('COMMIT;');
    } catch (_) {
      try {
        targetDb.execute('ROLLBACK;');
      } catch (_) {}
      rethrow;
    }
  }

  void _copyTableVerbatim(Database src, Database dst, String table) {
    final srcCols = _listColumnNames(src, table);
    final dstCols = _listColumnNames(dst, table);
    final common = srcCols.where(dstCols.contains).toList(growable: false);
    if (common.isEmpty) {
      return;
    }
    final colList = common.join(', ');
    final placeholders = List<String>.filled(common.length, '?').join(', ');
    final rows = src.select('SELECT $colList FROM $table');
    if (rows.isEmpty) {
      return;
    }
    final stmt = dst.prepare(
      'INSERT OR REPLACE INTO $table ($colList) VALUES ($placeholders)',
    );
    try {
      for (final row in rows) {
        stmt.execute(<Object?>[for (final col in common) row[col]]);
      }
    } finally {
      stmt.close();
    }
  }

  // ---------------------------------------------------------------------------
  // Rollback gate helpers
  // ---------------------------------------------------------------------------

  Future<({bool passed, String reason})> _checkZeroFormat2Sync(
    FileVaultLayout layout,
  ) async {
    if (!await layout.mainDbFile.exists()) {
      return (
        passed: false,
        reason: '缺少 format 2 主库（.blink/db/blink.db），无法核验同步状态，拒绝回滚。',
      );
    }
    final scratch = await Directory.systemTemp.createTemp('blink_rb_sync_');
    Database? db;
    try {
      final copy = await _copyDbFiles(layout.mainDbFile, scratch);
      db = sqlite3.open(
        rules.toExtendedLengthPath(copy.path),
        mode: OpenMode.readOnly,
      );
      final tables = _listTableNames(db);
      if (tables.contains('sync_state')) {
        final occurred = db.select(
          "SELECT value FROM sync_state WHERE key = 'format2_sync_occurred' LIMIT 1",
        );
        if (occurred.isNotEmpty && occurred.first['value'] == '1') {
          return (
            passed: false,
            reason: '该库已与其他设备或云中继完成过 format 2 同步，回滚已永久锁定。',
          );
        }
        final lastAt = db.select(
          "SELECT value FROM sync_state WHERE key = 'last_format2_sync_at' LIMIT 1",
        );
        if (lastAt.isNotEmpty &&
            ((lastAt.first['value'] as String?)?.trim().isNotEmpty ?? false)) {
          return (passed: false, reason: '检测到 format 2 同步时间记录，回滚已永久锁定。');
        }
      }
      if (tables.contains('sync_transport_sent')) {
        final sent =
            (db
                    .select('SELECT COUNT(*) AS c FROM sync_transport_sent')
                    .first['c']
                as int?) ??
            0;
        if (sent > 0) {
          return (passed: false, reason: '已有 format 2 同步操作推送至远端，不可回滚。');
        }
      }
      if (tables.contains('outbox_ops')) {
        final sent =
            (db
                    .select(
                      "SELECT COUNT(*) AS c FROM outbox_ops WHERE status = 'sent'",
                    )
                    .first['c']
                as int?) ??
            0;
        if (sent > 0) {
          return (passed: false, reason: '已有 format 2 outbox 同步送出，不可回滚。');
        }
      }
      if (tables.contains('sync_oplog')) {
        final localDevRows = db.select(
          "SELECT value FROM vault_meta WHERE key = 'device_id' LIMIT 1",
        );
        final localDev = localDevRows.isEmpty
            ? ''
            : (localDevRows.first['value'] as String);
        final remoteF2 =
            (db.select(
                  'SELECT COUNT(*) AS c FROM sync_oplog '
                  "WHERE device_id != ? AND op_type IN ('file.put','file.move','file.delete','folder.create','folder.move','folder.delete','privacy.downgrade')",
                  <Object?>[localDev],
                ).first['c']
                as int?) ??
            0;
        if (remoteF2 > 0) {
          return (passed: false, reason: '已收到来自其他设备的 format 2 同步操作，不可回滚。');
        }
      }
      return (passed: true, reason: '尚未与其他设备或云中继发生 format 2 同步。');
    } catch (error) {
      return (passed: false, reason: '无法校验 format 2 同步状态：$error');
    } finally {
      try {
        db?.close();
      } catch (_) {}
      await _bestEffortDeleteDir(scratch);
    }
  }

  Future<({bool passed, String reason})> _checkArchiveIntegrity(
    FileVaultLayout layout,
    MigrationLog? log,
  ) async {
    if (log == null) {
      return (passed: false, reason: '缺少迁移日志。');
    }
    final legacyDb = File(p.join(layout.legacyDir.path, 'db', 'blink.db'));
    final snapshotBackup = _resolveVaultFile(
      layout.root,
      log.backup.snapshotDbRelPath,
    );
    final hasValidSnapshot =
        await snapshotBackup.exists() &&
        sha256OfFileSync(snapshotBackup) == log.backup.snapshotDbSha256 &&
        await _isSqliteIntegrityOkReadOnlyCopy(snapshotBackup);
    final hasValidLegacyDb =
        !hasValidSnapshot &&
        await legacyDb.exists() &&
        await _isSqliteIntegrityOkReadOnlyCopy(legacyDb);
    if (!hasValidLegacyDb && !hasValidSnapshot) {
      return (passed: false, reason: '迁移旧库与热备份快照均缺失、损坏或校验失败。');
    }

    final f1VaultBackup = _resolveVaultFile(
      layout.root,
      log.backup.vaultJsonF1RelPath,
    );
    if (!await f1VaultBackup.exists() ||
        sha256OfFileSync(f1VaultBackup) != log.backup.vaultJsonF1Sha256) {
      return (passed: false, reason: '原 format 1 vault.json 备份缺失或哈希不匹配。');
    }

    if (log.counts.materializedBlobs > 0) {
      final legacyBlobs = Directory(p.join(layout.legacyDir.path, 'blobs'));
      if (!await legacyBlobs.exists()) {
        return (passed: false, reason: '.blink/legacy/blobs/ 归档已缺失或已被清理。');
      }
    }

    return (passed: true, reason: '旧库归档、附件归档与原 vault.json 备份校验完好。');
  }

  Future<({bool passed, String reason})> _checkNoPendingFormat2Drafts(
    FileVaultLayout layout,
  ) async {
    if (!await layout.mainDbFile.exists()) {
      return (
        passed: false,
        reason: '缺少 format 2 主库（.blink/db/blink.db），无法核验未落盘草稿，拒绝回滚。',
      );
    }
    final scratch = await Directory.systemTemp.createTemp('blink_rb_drafts_');
    Database? db;
    try {
      final copy = await _copyDbFiles(layout.mainDbFile, scratch);
      db = sqlite3.open(
        rules.toExtendedLengthPath(copy.path),
        mode: OpenMode.readOnly,
      );
      final tables = _listTableNames(db);
      if (tables.contains('file_drafts')) {
        final count =
            (db.select('SELECT COUNT(*) AS c FROM file_drafts').first['c']
                as int?) ??
            0;
        if (count > 0) {
          return (passed: false, reason: '存在 $count 条尚未落盘的草稿，请先保存后再回滚。');
        }
      }
      return (passed: true, reason: '本机处于静默独占状态且无未落盘草稿。');
    } catch (error) {
      return (passed: false, reason: '无法检查未落盘草稿：$error');
    } finally {
      try {
        db?.close();
      } catch (_) {}
      await _bestEffortDeleteDir(scratch);
    }
  }

  // ---------------------------------------------------------------------------
  // Low-level filesystem & SQLite utilities
  // ---------------------------------------------------------------------------

  Future<VaultMetadata> _requireFormat1Vault(
    FileVaultLayout layout, {
    required BlinkChannel expectedChannel,
  }) async {
    if (!await layout.root.exists()) {
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Vault directory does not exist',
      );
    }
    final probe = await FileVaultMetaStore.probe(layout.vaultJsonFile);
    if (probe.kind != VaultJsonKind.format1) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: 'Expected format 1 vault.json, found ${probe.kind.name}',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: MigrationDiagnosticCodes.invalidVaultFormat,
            message: 'vault.json is ${probe.kind.name}',
            path: 'vault.json',
          ),
        ],
      );
    }
    if (probe.channel != expectedChannel) {
      throw BlinkException(
        code: BlinkErrorCode.channelMismatch,
        message:
            'Vault channel "${probe.channel?.wireValue}" does not match '
            'expected channel "${expectedChannel.wireValue}"',
      );
    }
    final dbFile = File(p.join(layout.root.path, 'db', 'blink.db'));
    if (!await dbFile.exists()) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Format 1 database db/blink.db not found',
      );
    }
    final json = probe.json!;
    return VaultMetadata(
      formatVersion: probe.formatVersion!,
      schemaVersion: probe.schemaVersion!,
      vaultId: json['vault_id']! as String,
      channel: probe.channel!,
      createdAtUtc: DateTime.parse(json['created_at_utc']! as String).toUtc(),
    );
  }

  Future<bool> _hasNestedVaultAncestor(FileVaultLayout layout) async {
    var current = p.dirname(p.absolute(layout.root.path));
    var previous = p.absolute(layout.root.path);
    while (current != previous) {
      final probe = await FileVaultMetaStore.probe(
        File(p.join(current, FileVaultLayout.vaultJsonFileName)),
      );
      if (probe.marksVaultRoot) {
        return true;
      }
      previous = current;
      current = p.dirname(current);
    }
    return false;
  }

  void _checkTargetFoldersForNestedVaults(
    FileVaultLayout layout,
    FileVaultFolderSettings folders,
    List<MigrationWarning> warnings,
  ) {
    final rootsToCheck = <String>{
      folders.normalizedBlinksDir.split('/').first,
      folders.normalizedNotesDir.split('/').first,
      folders.normalizedAttachmentsDir.split('/').first,
    };
    final cleanRoot = rules.stripExtendedLengthPrefix(
      p.absolute(layout.root.path),
    );
    void scanDir(Directory dir) {
      if (!dir.existsSync()) {
        return;
      }
      final cleanDir = rules.stripExtendedLengthPrefix(p.absolute(dir.path));
      final rel = p.split(p.relative(cleanDir, from: cleanRoot)).join('/');
      final probe = FileVaultMetaStore.probeSync(
        File(p.join(cleanDir, FileVaultLayout.vaultJsonFileName)),
      );
      if (probe.marksVaultRoot) {
        warnings.add(
          MigrationWarning(
            code: MigrationDiagnosticCodes.nestedVaultConflict,
            message: '目标目录 "$rel" 包含另一个 BLINK 数据文件夹的 vault.json。',
            blocking: true,
            subjectPath: rel,
          ),
        );
        return;
      }
      for (final entity in _listDirSyncSafe(dir)) {
        if (entity is Directory && entity is! Link) {
          final childClean = rules.stripExtendedLengthPrefix(entity.path);
          final name = p.basename(childClean);
          if (!FileVaultLayout.isHiddenName(name)) {
            scanDir(Directory(childClean));
          }
        }
      }
    }

    for (final folder in rootsToCheck) {
      scanDir(Directory(p.join(layout.root.path, folder)));
    }
  }

  Future<File> _copyFormat1DbToScratch(
    Directory vaultDir,
    Directory scratchDir,
  ) async {
    final srcDb = File(p.join(vaultDir.path, 'db', 'blink.db'));
    return _copyDbFiles(srcDb, scratchDir);
  }

  Future<File> _copyDbFiles(File srcDb, Directory scratchDir) async {
    final dstDb = File(p.join(scratchDir.path, p.basename(srcDb.path)));
    await srcDb.copy(dstDb.path);
    for (final suffix in const <String>['-wal', '-shm']) {
      final sidecar = File('${srcDb.path}$suffix');
      if (await sidecar.exists()) {
        await sidecar.copy('${dstDb.path}$suffix');
      }
    }
    return dstDb;
  }

  Future<void> _copyAndroidSettingsBackupToStage(
    Directory vaultDir,
    Directory migratingDir,
  ) async {
    final backupBase = Directory(
      p.join(migratingDir.path, 'android_settings_backup'),
    );
    for (final name in _androidCoRootTopDirs) {
      final src = Directory(p.join(vaultDir.path, name));
      if (await src.exists()) {
        await _copyDirectoryRecursive(
          src,
          Directory(p.join(backupBase.path, name)),
        );
      }
    }
  }

  Future<void> _copyDirectoryRecursive(Directory src, Directory dst) async {
    await dst.create(recursive: true);
    for (final entity in _listDirSyncSafe(src)) {
      final cleanPath = rules.stripExtendedLengthPrefix(entity.path);
      final base = p.basename(cleanPath);
      if (entity is Directory) {
        await _copyDirectoryRecursive(
          Directory(cleanPath),
          Directory(p.join(dst.path, base)),
        );
      } else if (entity is File) {
        await File(cleanPath).copy(p.join(dst.path, base));
      }
    }
  }

  Future<void> _copyFileVerified(
    File src,
    File dst, {
    required String expectedSha256,
    required int expectedByteSize,
  }) async {
    await dst.parent.create(recursive: true);
    final tmp = siblingTempFile(dst);
    try {
      await src.copy(tmp.path);
      final actualLen = await tmp.length();
      final actualSha = sha256OfFileSync(tmp);
      if (actualLen != expectedByteSize || actualSha != expectedSha256) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message:
              'Blob verification failed while staging ${p.basename(dst.path)}',
        );
      }
      await atomicRenameWithRetry(tmp, dst);
    } catch (_) {
      await _bestEffortDeleteFile(tmp);
      rethrow;
    }
  }

  Future<void> _moveFileIdempotent(
    File src,
    File dst, {
    String? expectedSha256,
    MigrationFaultHook? faultHook,
    String? faultCheckpoint,
  }) async {
    final srcExists = await src.exists();
    final dstExists = await dst.exists();

    if (!srcExists) {
      if (dstExists) {
        if (expectedSha256 != null && sha256OfFileSync(dst) != expectedSha256) {
          throw BlinkException(
            code: BlinkErrorCode.ioError,
            message:
                'Destination ${p.basename(dst.path)} exists without source and SHA-256 does not match',
          );
        }
        return;
      }
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Missing source file during idempotent move: ${src.path}',
      );
    }

    if (dstExists) {
      final dstSha = sha256OfFileSync(dst);
      final targetSha = expectedSha256 ?? sha256OfFileSync(src);
      if (dstSha == targetSha) {
        await src.delete();
        return;
      }
      // Partial or mismatched destination -> overwrite atomically from verified source.
      final bytes = await src.readAsBytes();
      await writeBytesAtomically(dst, bytes);
      await src.delete();
      return;
    }

    await dst.parent.create(recursive: true);
    if (faultHook != null && faultCheckpoint != null) {
      // Simulate copy-then-delete interruption (`C-08`): copy to dst, fire hook
      // before deleting src so both files exist on disk at crash time.
      await src.copy(dst.path);
      faultHook(faultCheckpoint);
      await src.delete();
      return;
    }
    await atomicRenameWithRetry(src, dst);
  }

  Future<void> _moveDirectoryIdempotent(
    Directory src,
    Directory dst, {
    bool optional = false,
  }) async {
    final srcExists = await src.exists();
    if (!srcExists) {
      if (await dst.exists() || optional) {
        return;
      }
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: 'Required source directory missing during move: ${src.path}',
      );
    }

    await dst.parent.create(recursive: true);
    if (!await dst.exists()) {
      for (var attempt = 0; attempt < 6; attempt++) {
        try {
          await src.rename(dst.path);
          return;
        } on FileSystemException {
          if (attempt + 1 >= 6) {
            break;
          }
          await Future<void>.delayed(
            Duration(milliseconds: 20 * (1 << attempt)),
          );
        }
      }
    }

    // Both `src` and `dst` exist (partial crash recovery) or rename fell back:
    // recursively merge-move contents and delete `src`.
    await dst.create(recursive: true);
    for (final entity in _listDirSyncSafe(src)) {
      final cleanPath = rules.stripExtendedLengthPrefix(entity.path);
      final name = p.basename(cleanPath);
      if (entity is Directory) {
        await _moveDirectoryIdempotent(
          Directory(cleanPath),
          Directory(p.join(dst.path, name)),
        );
      } else if (entity is File) {
        await _moveFileIdempotent(
          File(cleanPath),
          File(p.join(dst.path, name)),
        );
      }
    }
    await _bestEffortDeleteDir(src);
  }

  List<String> _collectPreexistingRootUserRelPaths(
    Directory vaultDir, {
    required bool isAndroidCoRooted,
  }) {
    final paths = <String>[];
    if (!vaultDir.existsSync()) {
      return paths;
    }
    for (final entity in _listDirSyncSafe(vaultDir)) {
      final cleanPath = rules.stripExtendedLengthPrefix(entity.path);
      final name = p.basename(cleanPath);
      if (name == FileVaultLayout.vaultJsonFileName ||
          name == FileVaultLayout.internalDirName ||
          _format1InternalTopDirs.contains(name) ||
          (isAndroidCoRooted && _androidCoRootTopDirs.contains(name))) {
        continue;
      }
      if (entity is File) {
        paths.add(name);
      } else if (entity is Directory) {
        final probe = FileVaultMetaStore.probeSync(
          File(p.join(cleanPath, FileVaultLayout.vaultJsonFileName)),
        );
        if (probe.marksVaultRoot) {
          continue;
        }
        final nestedFiles = <String>[];
        _collectUserFilesRecursive(
          vaultDir,
          Directory(cleanPath),
          currentFiles: nestedFiles,
          privateMarkerPaths: <String>[],
        );
        paths.addAll(nestedFiles);
      }
    }
    paths.sort();
    return paths;
  }

  void _collectUserFilesRecursive(
    Directory vaultRoot,
    Directory currentDir, {
    required List<String> currentFiles,
    required List<String> privateMarkerPaths,
  }) {
    if (!currentDir.existsSync()) {
      return;
    }
    final cleanRoot = rules.stripExtendedLengthPrefix(
      p.absolute(vaultRoot.path),
    );
    final cleanCurrent = rules.stripExtendedLengthPrefix(
      p.absolute(currentDir.path),
    );
    final isRoot = p.equals(cleanRoot, cleanCurrent);
    for (final entity in _listDirSyncSafe(currentDir)) {
      final cleanPath = rules.stripExtendedLengthPrefix(entity.path);
      final name = p.basename(cleanPath);
      if (isRoot &&
          (name == FileVaultLayout.vaultJsonFileName ||
              name == FileVaultLayout.internalDirName)) {
        continue;
      }
      if (FileVaultLayout.isBlinkTempName(name)) {
        continue;
      }
      if (entity is Link) {
        continue;
      }
      final rel = p.split(p.relative(cleanPath, from: cleanRoot)).join('/');
      if (entity is Directory) {
        if (FileVaultLayout.isHiddenName(name)) {
          continue;
        }
        final probe = FileVaultMetaStore.probeSync(
          File(p.join(cleanPath, FileVaultLayout.vaultJsonFileName)),
        );
        if (probe.marksVaultRoot) {
          continue;
        }
        _collectUserFilesRecursive(
          vaultRoot,
          Directory(cleanPath),
          currentFiles: currentFiles,
          privateMarkerPaths: privateMarkerPaths,
        );
      } else if (entity is File) {
        if (name == FileVaultLayout.privateFolderMarker) {
          privateMarkerPaths.add(rel);
        } else if (!FileVaultLayout.isHiddenName(name)) {
          currentFiles.add(rel);
        }
      }
    }
  }

  static void _upsertFilePrivacyDirect(
    Database db, {
    required String fileId,
    required PrivacyLevel level,
    required FilePrivacySource? source,
    required String updatedAtIso,
  }) {
    db.execute(
      'INSERT INTO file_privacy (file_id, privacy_level, privacy_source, updated_at) '
      'VALUES (?, ?, ?, ?) '
      'ON CONFLICT(file_id) DO UPDATE SET '
      'privacy_level = excluded.privacy_level, '
      'privacy_source = excluded.privacy_source, '
      'updated_at = excluded.updated_at',
      <Object?>[fileId, level.wireValue, source?.wireValue, updatedAtIso],
    );
  }

  static void _seedFileSyncMeta(
    Database db, {
    required String fileId,
    required String relPath,
    required String sha256,
    required String mimeType,
    String? migrationBaseSha256,
    required String nowIso,
  }) {
    db.execute(
      'INSERT OR REPLACE INTO file_sync_meta '
      '(file_id, last_known_sha256, last_known_rel_path, last_known_os_rel_path, '
      'migration_base_sha256, download_state, remote_mime_type, updated_at) '
      "VALUES (?, ?, ?, ?, ?, 'downloaded', ?, ?)",
      <Object?>[
        fileId,
        sha256,
        relPath,
        relPath,
        migrationBaseSha256,
        mimeType,
        nowIso,
      ],
    );
  }

  static void _insertTrashItemRow(
    Database db, {
    required String fileId,
    required String originalRelPath,
    required String trashRelPath,
    required int byteSize,
    required String contentSha256,
    required DateTime deletedAtUtc,
  }) {
    db.execute(
      'INSERT INTO trash_items '
      '(trash_id, file_id, original_rel_path, trash_rel_path, is_directory, '
      'byte_size, content_sha256, deleted_at, origin, restored_at, purged_at) '
      "VALUES (?, ?, ?, ?, 0, ?, ?, ?, 'migration', NULL, NULL)",
      <Object?>[
        generateUuidV7(timestamp: deletedAtUtc),
        fileId,
        originalRelPath,
        trashRelPath,
        byteSize,
        contentSha256,
        deletedAtUtc.toUtc().toIso8601String(),
      ],
    );
  }

  static String _uniqueTrashRelPath(
    DateTime deletedAtUtc,
    String originalRelPath,
    Set<String> usedTrashRelPaths,
  ) {
    var ts = deletedAtUtc.toUtc();
    var candidate = FileVaultLayout.trashRelPathFor(ts, originalRelPath);
    while (!usedTrashRelPaths.add(candidate)) {
      ts = ts.add(const Duration(milliseconds: 1));
      candidate = FileVaultLayout.trashRelPathFor(ts, originalRelPath);
    }
    return candidate;
  }

  static String _formatDeltaRollbackBody(
    String relPath,
    String rawContent,
    bool isPrivate,
  ) {
    var body = '# [迁移后版本 · $relPath]\n\n$rawContent';
    if (isPrivate && !_bfm.parse(body).hasPrivateToken) {
      final candidate = '${body.trimRight()}\n\n#private';
      body = _bfm.parse(candidate).hasPrivateToken
          ? candidate
          : '# [迁移后版本 · $relPath]\n#private\n\n$rawContent';
    }
    return body;
  }

  static String _allocateDeltaBinaryPath(
    String deltaDirRel,
    String origRelPath,
    Set<String> takenKeys,
  ) {
    final desired = '$deltaDirRel/$origRelPath';
    final slash = desired.lastIndexOf('/');
    final parent = desired.substring(0, slash);
    final name = desired.substring(slash + 1);
    final chosen = rules.dedupeName(name, (cand) {
      return takenKeys.contains(rules.canonicalKey('$parent/$cand'));
    });
    final full = '$parent/$chosen';
    takenKeys.add(rules.canonicalKey(full));
    return full;
  }

  static void _recordTargetFolder(String relPath, Set<String> outFolders) {
    final slash = relPath.lastIndexOf('/');
    if (slash > 0) {
      outFolders.add(relPath.substring(0, slash));
    }
  }

  static void _collectAncestorRelDirs(String relPath, Set<String> outDirs) {
    final segments = relPath.split('/').where((s) => s.isNotEmpty).toList();
    for (var i = 1; i < segments.length; i++) {
      outDirs.add(segments.sublist(0, i).join('/'));
    }
  }

  static File _resolveVaultFile(Directory vaultDir, String relPath) => File(
    p.joinAll(<String>[
      vaultDir.path,
      ...relPath.split('/').where((s) => s.isNotEmpty),
    ]),
  );

  static Directory _resolveVaultDir(Directory vaultDir, String relPath) =>
      Directory(
        p.joinAll(<String>[
          vaultDir.path,
          ...relPath.split('/').where((s) => s.isNotEmpty),
        ]),
      );

  static Set<String> _listTableNames(Database db) => db
      .select("SELECT name FROM sqlite_master WHERE type = 'table'")
      .map((r) => r['name'] as String)
      .toSet();

  static Set<String> _listColumnNames(Database db, String table) => db
      .select('PRAGMA table_info($table);')
      .map((r) => r['name'] as String)
      .toSet();

  static String _resolveDeviceIdFromDb(Database db, String? override) {
    final trimmed = override?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      return trimmed;
    }
    final tables = _listTableNames(db);
    if (tables.contains('vault_meta')) {
      final rows = db.select(
        "SELECT value FROM vault_meta WHERE key = 'device_id' LIMIT 1",
      );
      if (rows.isNotEmpty) {
        final v = (rows.first['value'] as String).trim();
        if (v.isNotEmpty) {
          return v;
        }
      }
    }
    return generateUuidV7();
  }

  static String _resolveDeviceName(String? override) {
    final trimmed = override?.trim();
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

  static int _readMaxOplogSeq(Database db) {
    final tables = _listTableNames(db);
    if (!tables.contains('sync_oplog')) {
      return 0;
    }
    return (db
                .select(
                  'SELECT COALESCE(MAX(seq_id), 0) AS max_seq FROM sync_oplog',
                )
                .first['max_seq']
            as int?) ??
        0;
  }

  static List<String> _decodeStringList(String? rawJson) {
    if (rawJson == null || rawJson.isEmpty) {
      return const <String>[];
    }
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is List) {
        return decoded.whereType<String>().toList(growable: false);
      }
    } catch (_) {}
    return const <String>[];
  }

  static bool _isSqliteIntegrityOk(File dbFile) {
    Database? db;
    try {
      db = sqlite3.open(
        rules.toExtendedLengthPath(dbFile.path),
        mode: OpenMode.readOnly,
      );
      final res = db.select('PRAGMA integrity_check;');
      return res.length == 1 && res.first.values.first == 'ok';
    } catch (_) {
      return false;
    } finally {
      try {
        db?.close();
      } catch (_) {}
    }
  }

  Future<bool> _isSqliteIntegrityOkReadOnlyCopy(File dbFile) async {
    if (!await dbFile.exists()) {
      return false;
    }
    final scratch = await Directory.systemTemp.createTemp('blink_sqlite_chk_');
    try {
      final copy = await _copyDbFiles(dbFile, scratch);
      return _isSqliteIntegrityOk(copy);
    } catch (_) {
      return false;
    } finally {
      await _bestEffortDeleteDir(scratch);
    }
  }

  static List<FileSystemEntity> _listDirSyncSafe(
    Directory dir, {
    bool recursive = false,
  }) {
    final extended = Directory(
      rules.toExtendedLengthPath(p.absolute(dir.path)),
    );
    return extended.listSync(recursive: recursive, followLinks: false);
  }

  static int _computeDirectorySizeSync(Directory dir) {
    if (!dir.existsSync()) {
      return 0;
    }
    var total = 0;
    for (final entity in _listDirSyncSafe(dir, recursive: true)) {
      if (entity is File) {
        try {
          total += entity.lengthSync();
        } catch (_) {}
      }
    }
    return total;
  }

  static Future<void> _bestEffortDeleteFile(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  static Future<void> _bestEffortDeleteDir(Directory dir) async {
    try {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }
}

// -----------------------------------------------------------------------------
// Private planning models
// -----------------------------------------------------------------------------

final class _DraftFlushSummary {
  const _DraftFlushSummary({
    required this.flushedCount,
    required this.staleCount,
    required this.warnings,
  });

  final int flushedCount;
  final int staleCount;
  final List<MigrationWarning> warnings;
}

final class _RawConflictInfo {
  const _RawConflictInfo({
    required this.id,
    required this.mainEntryId,
    required this.localCopyId,
    required this.remoteDeviceName,
    required this.createdAtUtc,
  });

  final String id;
  final String mainEntryId;
  final String localCopyId;
  final String remoteDeviceName;
  final DateTime createdAtUtc;
}

final class _RawTaskRow {
  const _RawTaskRow({
    required this.id,
    required this.title,
    required this.originLineIndex,
    required this.focusDate,
  });

  final String id;
  final String title;
  final int? originLineIndex;
  final String? focusDate;
}

final class _RawEntryInput {
  const _RawEntryInput({
    required this.id,
    required this.entryKind,
    required this.bodyMd,
    required this.audioBlobSha256,
    required this.imageBlobSha256s,
    required this.privacyLevel,
    required this.rawCreatedAt,
    required this.createdAtUtc,
    required this.deletedAtUtc,
  });

  final String id;
  final EntryKind entryKind;
  final String bodyMd;
  final String? audioBlobSha256;
  final List<String> imageBlobSha256s;
  final PrivacyLevel privacyLevel;
  final String rawCreatedAt;
  final DateTime createdAtUtc;
  final DateTime? deletedAtUtc;

  bool get isTrashed => deletedAtUtc != null;
}

final class _PlannedBlob {
  const _PlannedBlob({
    required this.fileId,
    required this.sha256,
    required this.mimeType,
    required this.byteSize,
    required this.storageRelPath,
    required this.targetRelPath,
    required this.createdAtOffset,
    required this.isPrivateReferenced,
    required this.isSourceFile,
    this.deletedAtUtc,
    this.trashRelPath,
  });

  final String fileId;
  final String sha256;
  final String mimeType;
  final int byteSize;
  final String storageRelPath;
  final String targetRelPath;
  final String createdAtOffset;
  final bool isPrivateReferenced;
  final bool isSourceFile;
  final DateTime? deletedAtUtc;
  final String? trashRelPath;
}

final class _PlannedEntry {
  const _PlannedEntry({
    required this.fileId,
    required this.legacyId,
    required this.targetRelPath,
    required this.manifestKind,
    required this.transformedBodyMd,
    required this.privacyLevel,
    required this.createdAtOffset,
    required this.prependedLineOffset,
    required this.legacyTasks,
    this.deletedAtUtc,
    this.trashRelPath,
  });

  final String fileId;
  final String legacyId;
  final String targetRelPath;
  final MigratedFileKind manifestKind;
  final String transformedBodyMd;
  final PrivacyLevel privacyLevel;
  final String createdAtOffset;
  final int prependedLineOffset;
  final List<_RawTaskRow> legacyTasks;
  final DateTime? deletedAtUtc;
  final String? trashRelPath;

  bool get isTrashed => deletedAtUtc != null;
}

final class _MigrationPlan {
  const _MigrationPlan({
    required this.activeEntries,
    required this.trashedEntries,
    required this.activeBlobs,
    required this.trashedBlobs,
    required this.missingBlobs,
    required this.totalMediaBlobs,
    required this.memoCount,
    required this.noteCount,
    required this.conflictCopyCount,
    required this.pendingOutboxCount,
    required this.brokenOrTrashedLinkCount,
    required this.privateTagAppendCount,
    required this.linksRewrittenCount,
    required this.estimatedOutputBytes,
    required this.estimatedHistoryBytes,
    required this.targetFolders,
    required this.renames,
    required this.rewrites,
    required this.unreferencedBlobPaths,
    required this.preexistingRootFiles,
    required this.warnings,
  });

  final List<_PlannedEntry> activeEntries;
  final List<_PlannedEntry> trashedEntries;
  final List<_PlannedBlob> activeBlobs;
  final List<_PlannedBlob> trashedBlobs;
  final List<String> missingBlobs;
  final int totalMediaBlobs;
  final int memoCount;
  final int noteCount;
  final int conflictCopyCount;
  final int pendingOutboxCount;
  final int brokenOrTrashedLinkCount;
  final int privateTagAppendCount;
  final int linksRewrittenCount;
  final int estimatedOutputBytes;
  final int estimatedHistoryBytes;
  final Set<String> targetFolders;
  final List<MigrationRenameItem> renames;
  final List<MigrationRewriteItem> rewrites;
  final List<String> unreferencedBlobPaths;
  final List<String> preexistingRootFiles;
  final List<MigrationWarning> warnings;
}

final class _DeltaMarkdownItem {
  const _DeltaMarkdownItem({
    required this.entryId,
    required this.originalRelPath,
    required this.bodyMd,
    required this.privacyLevel,
    required this.hlcTs,
    required this.createdAtIso,
  });

  final String entryId;
  final String originalRelPath;
  final String bodyMd;
  final PrivacyLevel privacyLevel;
  final String hlcTs;
  final String createdAtIso;

  Map<String, Object?> toJson() => <String, Object?>{
    'entry_id': entryId,
    'original_rel_path': originalRelPath,
    'body_md': bodyMd,
    'privacy_level': privacyLevel.wireValue,
    'hlc_ts': hlcTs,
    'created_at': createdAtIso,
  };

  factory _DeltaMarkdownItem.fromJson(Map<String, Object?> json) =>
      _DeltaMarkdownItem(
        entryId: json['entry_id'] as String,
        originalRelPath: json['original_rel_path'] as String,
        bodyMd: json['body_md'] as String,
        privacyLevel:
            PrivacyLevel.tryParse(json['privacy_level'] as String?) ??
            PrivacyLevel.normal,
        hlcTs: json['hlc_ts'] as String,
        createdAtIso: json['created_at'] as String,
      );
}
