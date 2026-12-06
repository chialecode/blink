/// Pure Dart portable vault, SQLite WAL storage, BFM v1 engine, CJK FTS5 search,
/// content-addressed blobs, and open Markdown mirror exporter for BLINK.
library;

export 'package:blink_sanitizer/blink_sanitizer.dart'
    show
        BlinkRefKind,
        BlinkRefTarget,
        BlinkRefValidationStatus,
        BlinkRefValidator,
        DiagnosticCode,
        DiagnosticSeverity,
        HtmlProducer,
        PrivacyScope,
        SanitizeDiagnostic,
        SanitizeProfile,
        SanitizeResult;

export 'src/bfm/bfm_engine.dart'
    show
        BfmDocument,
        BfmEngine,
        BfmHeading,
        BfmIndexExtraction,
        BfmParsedLink,
        BfmRawLinkKind,
        BfmRawLinkOccurrence,
        BfmTaskItem,
        BfmTimestamp,
        MirrorLinkResolver;
export 'src/errors/blink_error.dart'
    show BlinkDiagnostic, BlinkErrorCode, BlinkException;
export 'src/files/cross_vault_task_service.dart'
    show
        CrossVaultTarget,
        CrossVaultTaskQuery,
        CrossVaultTaskService,
        CrossVaultTasksSnapshot,
        GlobalVaultTask,
        VaultTaskLoadState,
        VaultTaskReport,
        VaultTaskSourceFormat;
export 'src/files/echo_suppressor.dart'
    show DefaultEchoSuppressor, EchoSuppressor, SelfWriteTicket;
export 'src/files/file_derivation_engine.dart'
    show DefaultFileDerivationEngine, FileDerivationEngine;
export 'src/files/file_hashing.dart'
    show fileHashBufferSize, sha256OfBytes, sha256OfFileSync;
export 'src/files/file_link_service.dart'
    show
        DefaultFileLinkService,
        FileLinkService,
        PostMoveReconcileCallback,
        VaultFileLookupSnapshot;
export 'src/files/file_privacy_service.dart'
    show DefaultFilePrivacyService, FilePrivacyService;
export 'src/files/file_vault.dart'
    show FileVault, FileVaultConfig, VaultRulesApplyResult;
export 'src/files/file_vault_derivation_models.dart'
    show
        AttachmentPlacement,
        CompanionFileRename,
        DerivationReport,
        DerivedFileTask,
        ExternalMoveLinkNotice,
        FileLinkRecord,
        FileLinkResolutionStatus,
        FilePrivacyState,
        FileRewriteSnapshot,
        FileSearchHit,
        FileSortBy,
        FileVaultFolderSettings,
        FileVaultMode,
        LinkResolutionResult,
        LinkRewriteDirection,
        MarkdownLinkStyle,
        MoveBatchUndoHandle,
        PlannedFileMove,
        PlannedLinkRewrite,
        PrivacyReviewEvent,
        PrivacyReviewReason,
        PrivacyReviewStatus,
        RenameMovePlan,
        SavedAttachmentResult,
        TaskFingerprint,
        normalizeTaskText;
export 'src/files/file_vault_external_ai.dart'
    show DefaultFileVaultExternalAiRepository, FileVaultExternalAiRepository;
export 'src/files/file_vault_layout.dart'
    show FileVaultLayout, isLowerHexSha256;
export 'src/files/file_vault_meta.dart'
    show
        FileVaultMeta,
        FileVaultMetaStore,
        VaultJsonKind,
        VaultJsonProbe,
        fileVaultFormatVersion,
        fileVaultSchemaVersion;
export 'src/files/file_vault_models.dart'
    show
        DraftFlushOutcome,
        DraftFlushResult,
        FileDraft,
        FilePrivacySource,
        FileRevision,
        FileVaultDiagnosticCodes,
        HashedBytes,
        MainDbProvider,
        NewVaultFile,
        PendingExternalDelete,
        RevisionOrigin,
        ScanReport,
        ScannedFileMove,
        TrashItem,
        TrashOrigin,
        VaultChangeBatch,
        VaultClock,
        VaultFileKind,
        VaultFileRecord,
        VaultPathLock,
        VaultPathMove,
        VaultPathTransform,
        VaultWatchState,
        VaultWriteResult,
        WriteTransactionRunner,
        formatOffsetTimestamp,
        vaultFileExtension;
export 'src/files/file_vault_repository.dart'
    show DefaultFileVaultRepository, FileVaultRepository;
export 'src/files/file_vault_schema.dart'
    show
        fileVaultDerivedTables,
        fileVaultMainTables,
        fileVaultNormalViews,
        fileVaultRetainedTables,
        initializeFileVaultFtsSchema,
        initializeFileVaultMainSchema;
export 'src/files/file_vault_search.dart'
    show
        FileVaultFtsBatch,
        FileVaultSearchService,
        SqliteFileVaultSearchService;
export 'src/files/folder_notes.dart'
    show
        ExternalFolderNoteMismatch,
        defaultFolderNoteCaseInsensitive,
        detectExternalFolderNoteMismatch,
        doesRenameBreakFolderNote,
        findFolderNoteRecord,
        folderNoteInitialBody,
        folderNoteOwnerFolder,
        folderNotePathForFolder,
        isFolderNoteOf,
        isFolderNotePath;
export 'src/files/history_store.dart' show DefaultHistoryStore, HistoryStore;
export 'src/files/path_rules.dart'
    show
        canonicalKey,
        compoundArchiveExtensions,
        dedupeName,
        exceedsWindowsPathBudget,
        isSafeFileName,
        isWindowsReservedName,
        safeSegmentMaxUtf16Units,
        safeSegmentMaxUtf8Bytes,
        sanitizeFileName,
        splitStemAndExt,
        stripExtendedLengthPrefix,
        toExtendedLengthPath,
        toLogicalRelPath,
        toNfc,
        windowsPathBudget,
        windowsReservedNames;
export 'src/files/trash_store.dart' show DefaultTrashStore, TrashStore;
export 'src/files/vault_directory_validator.dart'
    show
        RegisteredVaultRef,
        VaultDirectoryValidator,
        VaultInspectionResult,
        VaultInspectionStatus,
        VaultPathOverlapKind,
        VaultRegistrationValidation;
export 'src/files/vault_file_index.dart' show VaultFileIndex;
export 'src/files/vault_file_writer.dart'
    show DefaultVaultFileWriter, VaultFileWriter;
export 'src/files/vault_rules.dart'
    show
        VaultDirectoryScopeRule,
        VaultFileScope,
        VaultIgnoreRule,
        VaultIgnoreRuleKind,
        VaultRulesConfig,
        VaultRulesLoadResult,
        VaultRulesMatcher,
        VaultRulesStore,
        WorkspaceMetaDocRule,
        WorkspaceMetaDocRuleKind,
        defaultSyncMaxFileSizeBytes,
        vaultRulesSchemaVersion;
export 'src/files/vault_scanner.dart'
    show DefaultVaultScanner, VaultScanner, VaultScannerConfig;
export 'src/files/vault_watcher.dart'
    show
        DefaultVaultWatcher,
        VaultWatchStreamFactory,
        VaultWatcher,
        VaultWatcherConfig;
export 'src/migration/legacy_outbox_converter.dart' show LegacyOutboxConverter;
export 'src/migration/migration_log_store.dart' show MigrationLogStore;
export 'src/migration/migration_mapper.dart'
    show
        MigrationMapper,
        TransformedEntryBody,
        migratedDiaryStemMaxUtf16Units,
        migratedDiaryStemMaxUtf8Bytes;
export 'src/migration/migration_models.dart'
    show
        ConvertedLegacyOp,
        DiskFreeBytesProvider,
        LegacyCleanupResult,
        LegacyOutboxConversionResult,
        MigratedFileKind,
        MigratedFileManifestEntry,
        MigrationBackupInfo,
        MigrationConfig,
        MigrationCounts,
        MigrationDiagnosticCodes,
        MigrationDryRunReport,
        MigrationFaultHook,
        MigrationLog,
        MigrationOp,
        MigrationOpKind,
        MigrationPhase,
        MigrationProgress,
        MigrationProgressStage,
        MigrationRecoveryOutcome,
        MigrationRecoveryResult,
        MigrationRenameItem,
        MigrationResult,
        MigrationRewriteItem,
        MigrationWarning,
        RollbackEligibility,
        RollbackGate,
        RollbackGateCheck,
        RollbackOp,
        RollbackOpKind,
        RollbackPlan,
        RollbackResult,
        VaultMigrationStatusSnapshot,
        currentMigrationLogVersion,
        defaultMigrationRollbackWindow,
        migrationDiskSpaceMultiplier,
        migrationDiskSpaceOverheadBytes;
export 'src/migration/vault_migration_service.dart' show VaultMigrationService;
export 'src/mirror/mirror_exporter.dart' show MirrorExporter, MirrorStatus;
export 'src/models/blink_models.dart'
    show
        BfmLinkRecord,
        BfmLinkTargetKind,
        BlinkChannel,
        CaptureOrigin,
        EditorDraft,
        EntryKind,
        MediaBlob,
        PrivacyLevel,
        RawEntry,
        RawTask,
        TaskStatus,
        VaultMetadata,
        VaultStats;
export 'src/repositories/external_ai_repository.dart' show ExternalAiRepository;
export 'src/repositories/raw_repository.dart'
    show EntryQuery, RawRepository, TaskQuery;
export 'src/search/fts_search_service.dart'
    show
        FtsSearchHit,
        FtsSearchService,
        buildSafeFtsMatchQuery,
        cjkFtsPretokenize;
export 'src/storage/blob_store.dart' show BlobStore, isValidBlobSha256;
export 'src/sync/direct_shelf_server.dart' show DirectShelfServer;
export 'src/sync/direct_shelf_transport.dart' show DirectShelfTransport;
export 'src/sync/encrypted_relay_transport.dart'
    show EncryptedRelayTransport, RelayObjectStore;
export 'src/sync/file_direct_shelf_server.dart' show FileDirectShelfServer;
export 'src/sync/file_sync_engine.dart' show FileSyncEngine;
export 'src/sync/file_sync_models.dart'
    show
        FileDownloadState,
        FileIngestOpsResult,
        FileSyncConfig,
        FileSyncDeviceProfile,
        FileSyncDiagnosticCodes,
        FileSyncEntityTypes,
        FileSyncNotice,
        FileSyncOpTypes,
        FileSyncRowEntity,
        FileSyncRowEntityHandler,
        FileSyncRunResult,
        LegacyEntryFileMatch,
        OversizedSyncSkippedFile,
        SyncTargetPlatformCapabilities;
export 'src/sync/file_sync_path_mapper.dart'
    show
        FileSyncPathMapper,
        MappedLocalPath,
        conflictCopyMaxUtf16Units,
        conflictCopyMaxUtf8Bytes;
export 'src/sync/file_sync_schema.dart'
    show fileSyncTables, initializeFileSyncSchema;
export 'src/sync/lan_discovery.dart'
    show
        DiscoveredLanPeer,
        InMemoryLanDiscoveryAdapter,
        LanDiscovery,
        LanDiscoveryAdapter,
        LanPeerAnnouncement,
        MdnsDartDiscoveryAdapter,
        NoopLanDiscoveryAdapter,
        blinkSyncMdnsServiceType;
export 'src/sync/s3_client.dart' show S3Client;
export 'src/sync/s3_sigv4.dart' show S3SigV4Signer, S3SignedRequest;
export 'src/sync/sync_crypto.dart'
    show SyncCrypto, SyncKeyBundle, SyncMasterKey;
export 'src/sync/sync_engine.dart' show SyncEngine;
export 'src/sync/sync_models.dart'
    show
        BlobRangeResponse,
        ConflictResolutionChoice,
        IngestOpsResult,
        PairingCodeInfo,
        PairingResult,
        PullOpsResult,
        PushOpsResult,
        SyncCapabilities,
        SyncConflict,
        SyncConflictStatus,
        SyncConnectionState,
        SyncDeviceRecord,
        SyncEntityLayer,
        SyncOpEnvelope,
        SyncPeerHealth,
        SyncRunResult,
        SyncStatusSnapshot,
        currentFileSyncProtocolVersion,
        currentSyncProtocolVersion;
export 'src/sync/sync_transport.dart' show SyncStateStore, SyncTransport;
export 'src/sync/webdav_client.dart' show WebDavClient;
export 'src/utils/unicode_offsets.dart'
    show
        codePointToUtf16Index,
        graphemeLength,
        sliceByCodePoints,
        utf16ToCodePointIndex;
export 'src/utils/uuid_v7.dart' show generateUuidV7, isValidUuidV7;
export 'src/vault/vault_config.dart' show VaultBackupResult, VaultConfig;
export 'src/vault/vault_manager.dart' show VaultManager;
export 'src/vault/vault_schema.dart'
    show currentVaultFormatVersion, currentVaultSchemaVersion;
