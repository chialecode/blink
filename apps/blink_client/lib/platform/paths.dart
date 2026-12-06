import 'dart:io';

import 'package:blink_core/blink_core.dart';

import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/windows/win32_bindings.dart';

/// Read-only probe result for Android co-rooted app-local storage layout
/// (`SPK-FV-05` R2 / `docs/design/file-vault.md` §2 & §10).
enum VaultStorageRootLayout {
  /// Format 1 (or desktop separate roots): `settings/` and `run/` sit under `dataRoot`.
  format1Root,

  /// Android co-rooted format 2 vault: `settings/`, `run/`, and `share_inbox/`
  /// sit under `<channelRoot>/.blink/` so they are hidden, unindexed, and unsynced.
  format2Internal,

  /// Android co-rooted vault with `.blink/migration.json` in `committing`:
  /// routes to `.blink/` and signals startup to finish commit roll-forward before writing settings.
  migrationPendingCommitting,

  /// Android co-rooted vault with `.blink/migration.json` in `rolling_back`:
  /// signals startup to finish rollback roll-forward before writing settings.
  migrationPendingRollback,
}

/// Resolves BLINK's 3-root directory architecture (`DEC-031`, `INV-06`):
///
/// 1. **App local state (`dataRoot`)**: `settings/`, `run/`, `webview2/`,
///    `credentials/`, `logs/`, `cache/` — stored in OS app-local storage
///    (`%LOCALAPPDATA%\<identity>` on Windows, never `%APPDATA%` or `~/.blink`).
/// 2. **Default portable vault (`defaultVaultDir`)**: `vault.json`, `db/`,
///    `index/`, `blobs/`, `mirror/` — stored under the user's Documents folder
///    (`<Documents>\<identity>` via `SHGetKnownFolderPath(FOLDERID_Documents)`
///    on Windows) for installed builds, or inside `<dataRoot>/vault` when
///    `BLINK_DATA_DIR` isolates the run.
/// 3. **Source-build sandbox (empty `BLINK_IDENTITY`)**: isolated under the
///    Git-ignored repository `<repoRoot>/.local/blink-dev/{app,vault}` (or
///    `<systemTemp>/blink-source-dev/{app,vault}` if outside a repository),
///    never sharing directories with installed `blink` or `blink-dev`.
class BlinkPaths {
  const BlinkPaths({
    required Directory dataRoot,
    Directory? defaultVaultDir,
    Directory? managedVaultsRootDir,
    Directory? vaultDirOverride,
    Directory? cacheDir,
    Directory? noBackupDir,
    bool isAndroidCoRooted = false,
    VaultStorageRootLayout storageRootLayout =
        VaultStorageRootLayout.format1Root,
  }) : this._(
         dataRoot,
         defaultVaultDir,
         managedVaultsRootDir,
         vaultDirOverride,
         cacheDir,
         noBackupDir,
         const <String>[],
         null,
         null,
         isAndroidCoRooted,
         storageRootLayout,
       );

  const BlinkPaths._(
    this.dataRoot,
    this._defaultVaultDir,
    this._managedVaultsRootDir,
    this.vaultDirOverride,
    this._cacheDir,
    this.noBackupDir,
    this._forbiddenRoots,
    this._isWindowsContext,
    this._canonicalBaseDir,
    this.isAndroidCoRooted,
    this.storageRootLayout,
  );

  /// Resolves application local state and default portable vault paths from
  /// [buildInfo] and environment variables while enforcing channel isolation.
  factory BlinkPaths.resolve(
    BlinkBuildInfo buildInfo, {
    Map<String, String>? environment,
    bool? isWindows,
    bool? isMacOS,
    bool? isLinux,
    bool? isAndroid,
    String? androidFilesDir,
    String? androidCacheDir,
    String? androidNoBackupFilesDir,
    String? fallbackTempPath,
    String? Function()? resolveSystemDocumentsDir,
    Directory? repoRootOverride,
    Directory? currentDirectoryOverride,
    String? executablePathOverride,
  }) {
    final env = environment ?? Platform.environment;
    final android = isAndroid ?? Platform.isAndroid;
    final win = android ? false : (isWindows ?? Platform.isWindows);
    final mac = android ? false : (isMacOS ?? Platform.isMacOS);
    final lin = android ? false : (isLinux ?? Platform.isLinux);
    final sep = win ? r'\' : '/';

    final rawDataOverride = _readEnvCaseInsensitive(env, 'BLINK_DATA_DIR');
    final hasExplicitDataDir = rawDataOverride.isNotEmpty;
    final rawVaultOverride = _readEnvCaseInsensitive(env, 'BLINK_VAULT_DIR');
    final vaultOverride = rawVaultOverride.isNotEmpty
        ? Directory(rawVaultOverride)
        : null;
    final rawDocumentsOverride = _readEnvCaseInsensitive(
      env,
      'BLINK_DOCUMENTS_DIR',
    );

    if (android) {
      return _resolveAndroidPaths(
        buildInfo: buildInfo,
        rawDataOverride: rawDataOverride,
        hasExplicitDataDir: hasExplicitDataDir,
        vaultOverride: vaultOverride,
        androidFilesDir: androidFilesDir,
        androidCacheDir: androidCacheDir,
        androidNoBackupFilesDir: androidNoBackupFilesDir,
        currentDirectoryOverride: currentDirectoryOverride,
      );
    }

    // Issue #21: Source builds targeting the formal production channel `blink`
    // are refused unless both explicit opt-in (`BLINK_ALLOW_SOURCE_PROD=1`)
    // and an explicit isolated `BLINK_DATA_DIR` are supplied.
    if (buildInfo.isSourceBuild && buildInfo.isProductionChannel) {
      final allowSourceProd =
          _readEnvCaseInsensitive(env, 'BLINK_ALLOW_SOURCE_PROD') == '1';
      if (!allowSourceProd || !hasExplicitDataDir) {
        throw StateError(
          'Source build cannot run with production channel "blink" unless '
          'BLINK_ALLOW_SOURCE_PROD=1 and an isolated BLINK_DATA_DIR are set.',
        );
      }
    }

    // Only invoke the real Win32 Known Folder API when running against the real
    // process environment (`environment == null`) or when explicitly injected.
    final String? Function()? documentsQuery =
        resolveSystemDocumentsDir ??
        (environment == null && win ? queryKnownFolderDocuments : null);

    final systemDocumentsDir = _resolveSystemDocumentsDir(
      env: env,
      win: win,
      mac: mac,
      lin: lin,
      sep: sep,
      documentsQuery: documentsQuery,
    );

    final canonicalBase = _canonicalBasePath(
      win: win,
      currentDirectoryOverride: currentDirectoryOverride,
    );

    // Collect canonical forbidden roots for channel isolation guard (`INV-06`).
    final forbiddenRoots = _collectForbiddenRoots(
      buildInfo: buildInfo,
      env: env,
      win: win,
      mac: mac,
      lin: lin,
      sep: sep,
      systemDocumentsDir: systemDocumentsDir,
      envDocumentsOverride: rawDocumentsOverride,
      canonicalBase: canonicalBase,
    );

    final segment = buildInfo.pathSegment;

    // 1. Resolve `dataRoot` (App Local State).
    // Precedence: BLINK_DATA_DIR > source build `.local/blink-dev/app` >
    // installed OS app-local > temp fallback.
    late final Directory resolvedDataRoot;
    Directory? sourceSandboxRoot;
    if (hasExplicitDataDir) {
      resolvedDataRoot = Directory(rawDataOverride);
    } else if (buildInfo.isSourceBuild) {
      sourceSandboxRoot = _resolveSourceSandboxBase(
        sep: sep,
        fallbackTempPath: fallbackTempPath,
        repoRootOverride: repoRootOverride,
        currentDirectoryOverride: currentDirectoryOverride,
        executablePathOverride: executablePathOverride,
      );
      resolvedDataRoot = Directory(
        _joinPath(sourceSandboxRoot.path, 'app', sep),
      );
    } else {
      final osAppLocal = _resolveOsAppLocalRoot(
        segment: segment,
        env: env,
        win: win,
        mac: mac,
        lin: lin,
        sep: sep,
      );
      if (osAppLocal != null) {
        resolvedDataRoot = Directory(osAppLocal);
      } else {
        final base = fallbackTempPath ?? Directory.systemTemp.path;
        resolvedDataRoot = Directory(_joinPath(base, segment, sep));
      }
    }

    // 2. Resolve `defaultVaultDir` (User Data / Portable Vault).
    // Precedence (before `BLINK_VAULT_DIR` & `customVaultPath`):
    //   explicit BLINK_DATA_DIR -> `<dataRoot>/vault`
    //   source build -> `<sourceSandboxRoot>/vault`
    //   installed -> `<BLINK_DOCUMENTS_DIR or systemDocumentsDir>/<identity>`
    //   fallback -> `<dataRoot>/vault`
    late final Directory resolvedDefaultVaultDir;
    if (hasExplicitDataDir) {
      resolvedDefaultVaultDir = Directory(
        _joinPath(resolvedDataRoot.path, 'vault', sep),
      );
    } else if (buildInfo.isSourceBuild) {
      final sandbox =
          sourceSandboxRoot ??
          _resolveSourceSandboxBase(
            sep: sep,
            fallbackTempPath: fallbackTempPath,
            repoRootOverride: repoRootOverride,
            currentDirectoryOverride: currentDirectoryOverride,
            executablePathOverride: executablePathOverride,
          );
      resolvedDefaultVaultDir = Directory(
        _joinPath(sandbox.path, 'vault', sep),
      );
    } else {
      final docsBase = rawDocumentsOverride.isNotEmpty
          ? rawDocumentsOverride
          : systemDocumentsDir;
      if (docsBase != null && docsBase.isNotEmpty) {
        resolvedDefaultVaultDir = Directory(_joinPath(docsBase, segment, sep));
      } else {
        resolvedDefaultVaultDir = Directory(
          _joinPath(resolvedDataRoot.path, 'vault', sep),
        );
      }
    }

    final result = BlinkPaths._(
      resolvedDataRoot,
      resolvedDefaultVaultDir,
      Directory(_joinPath(resolvedDataRoot.path, 'vaults', sep)),
      vaultOverride,
      null,
      null,
      forbiddenRoots,
      win,
      canonicalBase,
      false,
      VaultStorageRootLayout.format1Root,
    );

    // Enforce channel isolation guard on all resolved roots.
    result.assertAllowedPath(resolvedDataRoot.path, label: 'dataRoot');
    result.assertAllowedPath(
      resolvedDefaultVaultDir.path,
      label: 'defaultVaultDir',
    );
    result.assertAllowedPath(
      result.managedVaultsRootDir.path,
      label: 'managedVaultsRootDir',
    );
    if (vaultOverride != null) {
      result.assertAllowedPath(vaultOverride.path, label: 'BLINK_VAULT_DIR');
    }

    return result;
  }

  /// Read-only startup probe for an Android co-rooted channel directory
  /// (`SPK-FV-05` R2). Inspects `.blink/migration.json` and root `vault.json`
  /// without creating any directory or writing any file so startup never
  /// dirties the root directory before migration recovery / vault open.
  static VaultStorageRootLayout probeVaultStorageRootLayout(
    Directory channelRoot,
  ) {
    final phase = MigrationLogStore.probePhaseSync(channelRoot);
    if (phase != null) {
      switch (phase) {
        case MigrationPhase.committing:
          return VaultStorageRootLayout.migrationPendingCommitting;
        case MigrationPhase.rollingBack:
          return VaultStorageRootLayout.migrationPendingRollback;
        case MigrationPhase.done:
          return VaultStorageRootLayout.format2Internal;
        case MigrationPhase.building:
          return VaultStorageRootLayout.format1Root;
      }
    }

    final vaultJsonFile = File(_joinPath(channelRoot.path, 'vault.json', '/'));
    final probe = FileVaultMetaStore.probeSync(vaultJsonFile);
    if (probe.kind == VaultJsonKind.format2 ||
        probe.kind == VaultJsonKind.newer) {
      return VaultStorageRootLayout.format2Internal;
    }
    return VaultStorageRootLayout.format1Root;
  }

  /// Resolves Android private sandbox roots (`docs/design/architecture.md` §4.1):
  /// - `blink` channel -> `<AppFilesDir>/blink`
  /// - `blink-dev` channel -> `<AppFilesDir>/blink-dev`
  /// - LRU media cache -> `<AppCacheDir>/media`
  ///
  /// For co-rooted format 2 vaults (`SPK-FV-05` R2), routes `settings/` and
  /// `run/` into `<channelRoot>/.blink/`. Never falls back to ephemeral
  /// `Directory.systemTemp`.
  static BlinkPaths _resolveAndroidPaths({
    required BlinkBuildInfo buildInfo,
    required String rawDataOverride,
    required bool hasExplicitDataDir,
    required Directory? vaultOverride,
    required String? androidFilesDir,
    required String? androidCacheDir,
    required String? androidNoBackupFilesDir,
    required Directory? currentDirectoryOverride,
  }) {
    final trimmedFilesDir = androidFilesDir?.trim() ?? '';
    if (!hasExplicitDataDir && trimmedFilesDir.isEmpty) {
      throw StateError(
        'Android private storage directory (androidFilesDir) is required on '
        'Android; refusing to fall back to ephemeral systemTemp.',
      );
    }

    final channelSegment = buildInfo.isProductionChannel
        ? 'blink'
        : 'blink-dev';
    final oppositeSegment = buildInfo.isProductionChannel
        ? 'blink-dev'
        : 'blink';

    final canonicalBase = _canonicalBasePath(
      win: false,
      currentDirectoryOverride: currentDirectoryOverride,
    );

    final forbiddenRoots = <String>[];
    if (trimmedFilesDir.isNotEmpty) {
      forbiddenRoots.add(
        _canonicalizePath(
          _joinPath(trimmedFilesDir, oppositeSegment, '/'),
          isWindows: false,
          canonicalBase: canonicalBase,
        ),
      );
      forbiddenRoots.add(
        _canonicalizePath(
          _joinPath(trimmedFilesDir, '$oppositeSegment-vaults', '/'),
          isWindows: false,
          canonicalBase: canonicalBase,
        ),
      );
    }

    final Directory resolvedDataRoot;
    final Directory resolvedDefaultVaultDir;
    final Directory resolvedManagedVaultsRoot;
    final bool isCoRooted;
    final VaultStorageRootLayout storageLayout;
    if (hasExplicitDataDir) {
      resolvedDataRoot = Directory(rawDataOverride);
      resolvedDefaultVaultDir = Directory(
        _joinPath(resolvedDataRoot.path, 'vault', '/'),
      );
      resolvedManagedVaultsRoot = Directory(
        _joinPath(resolvedDataRoot.path, 'vaults', '/'),
      );
      isCoRooted = false;
      storageLayout = VaultStorageRootLayout.format1Root;
    } else {
      final channelRoot = Directory(
        _joinPath(trimmedFilesDir, channelSegment, '/'),
      );
      resolvedDataRoot = channelRoot;
      resolvedDefaultVaultDir = channelRoot;
      // Sibling to the co-rooted default vault so secondary Android vaults
      // remain in app-private storage without nesting inside `<channelRoot>`.
      resolvedManagedVaultsRoot = Directory(
        _joinPath(trimmedFilesDir, '$channelSegment-vaults', '/'),
      );
      isCoRooted = true;
      storageLayout = probeVaultStorageRootLayout(channelRoot);
    }

    final trimmedCacheDir = androidCacheDir?.trim() ?? '';
    final resolvedCacheDir = trimmedCacheDir.isNotEmpty
        ? Directory(trimmedCacheDir)
        : null;

    final trimmedNoBackupDir = androidNoBackupFilesDir?.trim() ?? '';
    final resolvedNoBackupDir = trimmedNoBackupDir.isNotEmpty
        ? Directory(_joinPath(trimmedNoBackupDir, channelSegment, '/'))
        : null;

    final result = BlinkPaths._(
      resolvedDataRoot,
      resolvedDefaultVaultDir,
      resolvedManagedVaultsRoot,
      vaultOverride,
      resolvedCacheDir,
      resolvedNoBackupDir,
      forbiddenRoots,
      false,
      canonicalBase,
      isCoRooted,
      storageLayout,
    );

    result.assertAllowedPath(resolvedDataRoot.path, label: 'dataRoot');
    result.assertAllowedPath(
      resolvedDefaultVaultDir.path,
      label: 'defaultVaultDir',
    );
    result.assertAllowedPath(
      result.managedVaultsRootDir.path,
      label: 'managedVaultsRootDir',
    );
    if (vaultOverride != null) {
      result.assertAllowedPath(vaultOverride.path, label: 'BLINK_VAULT_DIR');
    }
    return result;
  }

  /// Root app-local state directory (`settings/`, `run/`, `webview2/`,
  /// `credentials/`, `logs/`, `cache/`).
  final Directory dataRoot;

  final Directory? _defaultVaultDir;
  final Directory? _managedVaultsRootDir;

  /// Optional explicit vault directory override from `BLINK_VAULT_DIR`.
  final Directory? vaultDirOverride;

  final Directory? _cacheDir;

  /// Optional OS backup-excluded channel directory (e.g. Android
  /// `<noBackupFilesDir>/blink[-dev]`).
  final Directory? noBackupDir;

  final List<String> _forbiddenRoots;
  final bool? _isWindowsContext;
  final String? _canonicalBaseDir;

  /// Whether Android default app-local state and portable vault share the same
  /// channel root (`<AppFilesDir>/blink[-dev]`).
  final bool isAndroidCoRooted;

  /// Active app-local storage routing detected for [dataRoot] (`SPK-FV-05` R2).
  final VaultStorageRootLayout storageRootLayout;

  /// `true` when Android co-rooted `settings/` and `run/` must live under
  /// `<dataRoot>/.blink/` instead of `<dataRoot>/`.
  bool get routesAppLocalIntoBlinkInternal =>
      isAndroidCoRooted &&
      (storageRootLayout == VaultStorageRootLayout.format2Internal ||
          storageRootLayout ==
              VaultStorageRootLayout.migrationPendingCommitting);

  /// `true` when startup must finish an interrupted `committing` or
  /// `rolling_back` migration before writing `settings/` or `run/` files
  /// (`SPK-FV-05` C-05 / R2).
  bool get deferAppLocalWritesUntilMigrationRecovery =>
      isAndroidCoRooted &&
      (storageRootLayout == VaultStorageRootLayout.migrationPendingCommitting ||
          storageRootLayout == VaultStorageRootLayout.migrationPendingRollback);

  /// Re-probes the disk layout after a migration commit or rollback on Android
  /// so config/lifecycle handles hot-refresh without a restart (`SPK-FV-05` R2).
  BlinkPaths refreshStorageLayout() {
    if (!isAndroidCoRooted) {
      return this;
    }
    final nextLayout = probeVaultStorageRootLayout(dataRoot);
    if (nextLayout == storageRootLayout) {
      return this;
    }
    return BlinkPaths._(
      dataRoot,
      _defaultVaultDir,
      _managedVaultsRootDir,
      vaultDirOverride,
      _cacheDir,
      noBackupDir,
      _forbiddenRoots,
      _isWindowsContext,
      _canonicalBaseDir,
      isAndroidCoRooted,
      nextLayout,
    );
  }

  String get _effectiveSep =>
      (_isWindowsContext ?? Platform.isWindows) ? r'\' : '/';

  Directory get _appLocalStateBaseDir => routesAppLocalIntoBlinkInternal
      ? Directory(_joinPath(dataRoot.path, '.blink', _effectiveSep))
      : dataRoot;

  /// Platform cache root (`<AppCacheDir>` on Android, `<dataRoot>/cache`
  /// elsewhere).
  Directory get cacheDir =>
      _cacheDir ??
      Directory(_joinPath(dataRoot.path, 'cache', Platform.pathSeparator));

  /// On-demand LRU media cache directory (`<AppCacheDir>/media` on Android,
  /// `<cacheDir>/media` elsewhere).
  Directory get mediaCacheDir => Directory(
    _joinPath(
      cacheDir.path,
      'media',
      (_isWindowsContext ?? Platform.isWindows) ? r'\' : '/',
    ),
  );

  /// Whether `BLINK_VAULT_DIR` explicitly overrides the default vault location.
  bool get hasVaultDirOverride => vaultDirOverride != null;

  /// Default single-folder portable vault directory when neither
  /// `BLINK_VAULT_DIR` nor `DesktopSettings.customVaultPath` is set.
  Directory get defaultVaultDir =>
      _defaultVaultDir ??
      Directory(_joinPath(dataRoot.path, 'vault', Platform.pathSeparator));

  /// Parent directory for app-managed secondary vaults (for example, newly
  /// created vaults on mobile).
  ///
  /// When [isAndroidCoRooted] is `true`, this is placed as a sibling directory
  /// `<AppFilesDir>/<channelSegment>-vaults` so secondary vaults never nest
  /// inside the co-rooted default vault (`INV-06`). Otherwise `<dataRoot>/vaults`.
  Directory get managedVaultsRootDir {
    final explicit = _managedVaultsRootDir;
    if (explicit != null) {
      return explicit;
    }
    if (isAndroidCoRooted) {
      final segment = _basename(dataRoot.path);
      return Directory(
        _joinPath(dataRoot.parent.path, '$segment-vaults', _effectiveSep),
      );
    }
    return Directory(_joinPath(dataRoot.path, 'vaults', _effectiveSep));
  }

  /// Active single-folder portable vault directory (`BLINK_VAULT_DIR` override
  /// or [defaultVaultDir]).
  Directory get vaultDir => vaultDirOverride ?? defaultVaultDir;

  /// Resolves the effective vault directory honoring `BLINK_VAULT_DIR` first,
  /// then an optional user-configured [customVaultPath], else [defaultVaultDir].
  Directory resolveEffectiveVaultDir({String? customVaultPath}) {
    if (vaultDirOverride != null) {
      return vaultDirOverride!;
    }
    final custom = customVaultPath?.trim() ?? '';
    if (custom.isNotEmpty) {
      return Directory(custom);
    }
    return defaultVaultDir;
  }

  /// Returns `true` when [a] and [b] resolve to the same canonical path under
  /// this path resolver's platform rules (including Windows case-insensitivity
  /// and host symlink/junction resolution).
  bool isSameCanonicalPath(String a, String b) {
    final win = _isWindowsContext ?? Platform.isWindows;
    return _canonicalizePath(
          a,
          isWindows: win,
          canonicalBase: _canonicalBaseDir,
        ) ==
        _canonicalizePath(b, isWindows: win, canonicalBase: _canonicalBaseDir);
  }

  /// Returns `true` when [a] and [b] are identical or one is an ancestor of
  /// the other after canonicalization.
  bool pathsOverlap(String a, String b) {
    final win = _isWindowsContext ?? Platform.isWindows;
    final left = _canonicalizePath(
      a,
      isWindows: win,
      canonicalBase: _canonicalBaseDir,
    );
    final right = _canonicalizePath(
      b,
      isWindows: win,
      canonicalBase: _canonicalBaseDir,
    );
    return _pathsOverlap(left, right);
  }

  /// Returns `true` if [candidatePath] overlaps any protected channel root
  /// forbidden for the current build/identity (`INV-06`).
  bool isForbiddenTargetPath(String candidatePath) {
    if (_forbiddenRoots.isEmpty) {
      return false;
    }
    final win = _isWindowsContext ?? Platform.isWindows;
    final canonical = _canonicalizePath(
      candidatePath,
      isWindows: win,
      canonicalBase: _canonicalBaseDir,
    );
    for (final forbidden in _forbiddenRoots) {
      if (_pathsOverlap(canonical, forbidden)) {
        return true;
      }
    }
    return false;
  }

  /// Throws a [StateError] if [candidatePath] overlaps any protected channel
  /// root forbidden for the current build/identity (`INV-06`).
  void assertAllowedPath(String candidatePath, {String label = 'path'}) {
    if (_forbiddenRoots.isEmpty) {
      return;
    }
    final win = _isWindowsContext ?? Platform.isWindows;
    final canonical = _canonicalizePath(
      candidatePath,
      isWindows: win,
      canonicalBase: _canonicalBaseDir,
    );
    for (final forbidden in _forbiddenRoots) {
      if (_pathsOverlap(canonical, forbidden)) {
        throw StateError(
          'Channel isolation violation: $label ("$candidatePath") overlaps '
          'protected root "$forbidden".',
        );
      }
    }
  }

  /// Returns `true` when [path] appears to sit inside a OneDrive sync folder.
  static bool isOneDrivePath(String path) {
    final normalized = path.trim();
    if (normalized.isEmpty) {
      return false;
    }
    return _oneDriveSegmentRe.hasMatch(normalized);
  }

  static final RegExp _oneDriveSegmentRe = RegExp(
    r'(?:^|[\\/])onedrive(?:\s*-|[\\/]|$)',
    caseSensitive: false,
  );

  /// Channel-isolated WebView2 data directory (`<dataRoot>/webview2`).
  Directory get webview2Dir =>
      Directory(_joinPath(dataRoot.path, 'webview2', Platform.pathSeparator));

  /// Directory containing desktop/app settings files (`<dataRoot>/settings`,
  /// or `<dataRoot>/.blink/settings` on Android co-rooted format 2 vaults).
  Directory get settingsDir => Directory(
    _joinPath(_appLocalStateBaseDir.path, 'settings', _effectiveSep),
  );

  /// Desktop settings file (`<settingsDir>/desktop.json`).
  File get desktopSettingsFile =>
      File(_joinPath(settingsDir.path, 'desktop.json', _effectiveSep));

  /// Non-secret sync configuration file (`<settingsDir>/sync.json`).
  File get syncSettingsFile =>
      File(_joinPath(settingsDir.path, 'sync.json', _effectiveSep));

  /// Channel-isolated encrypted credentials directory (`INV-08`, `INV-06`).
  ///
  /// On Android, placed under `<noBackupFilesDir>/blink[-dev]/credentials` so
  /// encrypted credentials live strictly outside the vault directory and are
  /// excluded from Android backup. On desktop, placed under
  /// `<dataRoot>/credentials` (separate from `<BLINK_VAULT_DIR>`).
  Directory get credentialsDir {
    final base = noBackupDir ?? dataRoot;
    return Directory(_joinPath(base.path, 'credentials', _effectiveSep));
  }

  /// Runtime state directory (`<dataRoot>/run`, or `<dataRoot>/.blink/run` on
  /// Android co-rooted format 2 vaults).
  Directory get runDir =>
      Directory(_joinPath(_appLocalStateBaseDir.path, 'run', _effectiveSep));

  /// Application log directory (`<dataRoot>/logs`, or `<dataRoot>/.blink/logs`
  /// on Android co-rooted format 2 vaults).
  Directory get logsDir =>
      Directory(_joinPath(_appLocalStateBaseDir.path, 'logs', _effectiveSep));

  /// Clean-exit lifecycle receipt (`<runDir>/lifecycle.json`).
  File get lifecycleFile =>
      File(_joinPath(runDir.path, 'lifecycle.json', _effectiveSep));

  /// Mobile share inbox directory (`<dataRoot>/.blink/share_inbox` on Android
  /// co-rooted format 2 vaults, `<dataRoot>/share_inbox` otherwise).
  Directory get shareInboxDir => Directory(
    _joinPath(_appLocalStateBaseDir.path, 'share_inbox', _effectiveSep),
  );

  static Directory _resolveSourceSandboxBase({
    required String sep,
    required String? fallbackTempPath,
    required Directory? repoRootOverride,
    required Directory? currentDirectoryOverride,
    required String? executablePathOverride,
  }) {
    final repoRoot =
        repoRootOverride ??
        _discoverRepoRoot(
          currentDirectoryOverride: currentDirectoryOverride,
          executablePathOverride: executablePathOverride,
        );
    if (repoRoot != null) {
      return Directory(
        _joinPath(_joinPath(repoRoot.path, '.local', sep), 'blink-dev', sep),
      );
    }
    final tempBase = fallbackTempPath ?? Directory.systemTemp.path;
    return Directory(_joinPath(tempBase, 'blink-source-dev', sep));
  }

  static Directory? _discoverRepoRoot({
    required Directory? currentDirectoryOverride,
    required String? executablePathOverride,
  }) {
    final candidates = <Directory>[
      currentDirectoryOverride ?? Directory.current,
    ];
    if (executablePathOverride != null &&
        executablePathOverride.trim().isNotEmpty) {
      candidates.add(File(executablePathOverride.trim()).parent);
    } else if (currentDirectoryOverride == null) {
      final resolvedExe = Platform.resolvedExecutable.trim();
      if (resolvedExe.isNotEmpty) {
        candidates.add(File(resolvedExe).parent);
      }
    }

    for (final start in candidates) {
      final found = _walkUpForRepoRoot(start);
      if (found != null) {
        return found;
      }
    }
    return null;
  }

  static Directory? _walkUpForRepoRoot(Directory start) {
    var current = start.absolute;
    for (var depth = 0; depth < 32; depth++) {
      if (_isRepoRoot(current)) {
        return current;
      }
      final parent = current.parent;
      if (parent.path == current.path) {
        break;
      }
      current = parent;
    }
    return null;
  }

  static bool _isRepoRoot(Directory dir) {
    final sep = Platform.pathSeparator;
    // `.git` may be a directory (clone) or a file (git worktree).
    final gitPath = _joinPath(dir.path, '.git', sep);
    if (FileSystemEntity.typeSync(gitPath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return true;
    }
    // Fall back to workspace root `pubspec.yaml` (must declare `workspace:`).
    final pubspec = File(_joinPath(dir.path, 'pubspec.yaml', sep));
    if (pubspec.existsSync()) {
      try {
        final content = pubspec.readAsStringSync();
        if (_workspacePubspecRe.hasMatch(content)) {
          return true;
        }
      } catch (_) {
        // Unreadable pubspec cannot confirm workspace root.
      }
    }
    return false;
  }

  static final RegExp _workspacePubspecRe = RegExp(
    r'^workspace\s*:',
    multiLine: true,
  );

  static String? _resolveOsAppLocalRoot({
    required String segment,
    required Map<String, String> env,
    required bool win,
    required bool mac,
    required bool lin,
    required String sep,
  }) {
    if (win) {
      final localAppData = _readEnvCaseInsensitive(env, 'LOCALAPPDATA');
      if (localAppData.isNotEmpty) {
        return _joinPath(localAppData, segment, sep);
      }
      final userProfile = _readEnvCaseInsensitive(env, 'USERPROFILE');
      if (userProfile.isNotEmpty) {
        return _joinPath(
          _joinPath(_joinPath(userProfile, 'AppData', sep), 'Local', sep),
          segment,
          sep,
        );
      }
    } else if (mac) {
      final home = env['HOME']?.trim() ?? '';
      if (home.isNotEmpty) {
        return _joinPath(
          _joinPath(
            _joinPath(home, 'Library', sep),
            'Application Support',
            sep,
          ),
          segment,
          sep,
        );
      }
    } else if (lin) {
      final xdgData = env['XDG_DATA_HOME']?.trim() ?? '';
      if (xdgData.isNotEmpty) {
        return _joinPath(xdgData, segment, sep);
      }
      final home = env['HOME']?.trim() ?? '';
      if (home.isNotEmpty) {
        return _joinPath(
          _joinPath(_joinPath(home, '.local', sep), 'share', sep),
          segment,
          sep,
        );
      }
    }
    return null;
  }

  static String? _resolveSystemDocumentsDir({
    required Map<String, String> env,
    required bool win,
    required bool mac,
    required bool lin,
    required String sep,
    required String? Function()? documentsQuery,
  }) {
    final queried = documentsQuery?.call()?.trim() ?? '';
    if (queried.isNotEmpty) {
      return queried;
    }
    if (win) {
      final userProfile = _readEnvCaseInsensitive(env, 'USERPROFILE');
      if (userProfile.isNotEmpty) {
        return _joinPath(userProfile, 'Documents', sep);
      }
      return null;
    }
    if (mac) {
      final home = env['HOME']?.trim() ?? '';
      if (home.isNotEmpty) {
        return _joinPath(home, 'Documents', sep);
      }
      return null;
    }
    if (lin) {
      final xdgDocs = env['XDG_DOCUMENTS_DIR']?.trim() ?? '';
      if (xdgDocs.isNotEmpty) {
        return xdgDocs;
      }
      final home = env['HOME']?.trim() ?? '';
      if (home.isNotEmpty) {
        return _joinPath(home, 'Documents', sep);
      }
      return null;
    }
    return null;
  }

  static List<String> _collectForbiddenRoots({
    required BlinkBuildInfo buildInfo,
    required Map<String, String> env,
    required bool win,
    required bool mac,
    required bool lin,
    required String sep,
    required String? systemDocumentsDir,
    required String envDocumentsOverride,
    required String canonicalBase,
  }) {
    final isTestIdentity = buildInfo.identity.endsWith('-test');
    final isNonProd =
        buildInfo.isSourceBuild ||
        !buildInfo.isProductionChannel ||
        isTestIdentity;
    if (!isNonProd) {
      return const <String>[];
    }

    final guardedSegments = <String>[
      'blink',
      if (isTestIdentity || buildInfo.isSourceBuild) 'blink-dev',
    ];
    final collected = <String>{};

    void addCandidate(String? rawPath) {
      if (rawPath == null || rawPath.trim().isEmpty) {
        return;
      }
      collected.add(
        _canonicalizePath(
          rawPath,
          isWindows: win,
          canonicalBase: canonicalBase,
        ),
      );
    }

    for (final seg in guardedSegments) {
      addCandidate(
        _resolveOsAppLocalRoot(
          segment: seg,
          env: env,
          win: win,
          mac: mac,
          lin: lin,
          sep: sep,
        ),
      );
      if (systemDocumentsDir != null && systemDocumentsDir.isNotEmpty) {
        addCandidate(_joinPath(systemDocumentsDir, seg, sep));
      }
      if (envDocumentsOverride.isNotEmpty) {
        addCandidate(_joinPath(envDocumentsOverride, seg, sep));
      }
      if (win) {
        final userProfile = _readEnvCaseInsensitive(env, 'USERPROFILE');
        if (userProfile.isNotEmpty) {
          addCandidate(
            _joinPath(_joinPath(userProfile, 'Documents', sep), seg, sep),
          );
        }
      }
    }

    return collected.toList(growable: false);
  }

  static String _canonicalBasePath({
    required bool win,
    required Directory? currentDirectoryOverride,
  }) {
    if (win == Platform.isWindows) {
      return (currentDirectoryOverride ?? Directory.current).absolute.path;
    }
    return '/__blink_virtual_cwd__';
  }

  static String _canonicalizePath(
    String rawPath, {
    required bool isWindows,
    String? canonicalBase,
  }) {
    var path = rawPath.trim();
    if (isWindows && path.startsWith(r'\\?\')) {
      path = path.substring(4);
    }

    // Resolve relative paths against canonicalBase BEFORE symlink resolution so
    // relative paths traversing a symlink/junction + non-existent child still
    // resolve their existing symlink prefix cleanly.
    if (path.isNotEmpty &&
        !_isAbsolutePath(path.replaceAll(r'\', '/'), isWindows: isWindows) &&
        canonicalBase != null &&
        canonicalBase.isNotEmpty) {
      final sep = isWindows ? r'\' : '/';
      path = _joinPath(canonicalBase, path, sep);
    }

    // Resolve symlinks / NTFS junctions on the deepest existing prefix when
    // targeting the live host OS.
    if (isWindows == Platform.isWindows && path.isNotEmpty) {
      path = _resolveDeepestExistingSymlink(path, isWindows: isWindows);
      if (isWindows && path.startsWith(r'\\?\')) {
        path = path.substring(4);
      }
    }

    final slashed = path.replaceAll(r'\', '/');

    String prefix = '';
    var rest = slashed;
    if (isWindows && _windowsDriveRe.hasMatch(rest)) {
      prefix = '${rest.substring(0, 2).toLowerCase()}/';
      rest = rest.substring(2);
    } else if (rest.startsWith('//')) {
      prefix = '//';
      rest = rest.substring(2);
    } else if (rest.startsWith('/')) {
      prefix = '/';
      rest = rest.substring(1);
    }

    final segments = <String>[];
    for (final rawSeg in rest.split('/')) {
      if (rawSeg.isEmpty || rawSeg == '.') {
        continue;
      }
      if (rawSeg == '..') {
        if (segments.isNotEmpty && segments.last != '..') {
          segments.removeLast();
        } else if (prefix.isEmpty) {
          segments.add('..');
        }
      } else {
        segments.add(rawSeg);
      }
    }

    var normalized = '$prefix${segments.join('/')}';
    if (normalized.length > 1 &&
        normalized.endsWith('/') &&
        !(isWindows && normalized.length == 3 && normalized[1] == ':')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return isWindows ? normalized.toLowerCase() : normalized;
  }

  static String _resolveDeepestExistingSymlink(
    String rawPath, {
    required bool isWindows,
  }) {
    final sep = isWindows ? r'\' : '/';
    // Only traverse disk symlinks for paths that exist or have an existing
    // absolute/explicit prefix on disk.
    final initialType = FileSystemEntity.typeSync(rawPath, followLinks: false);
    if (initialType != FileSystemEntityType.notFound) {
      try {
        return Directory(rawPath).resolveSymbolicLinksSync();
      } catch (_) {
        return rawPath;
      }
    }

    final isAbs = _isAbsolutePath(
      rawPath.replaceAll(r'\', '/'),
      isWindows: isWindows,
    );
    if (!isAbs) {
      return rawPath;
    }

    final pending = <String>[];
    var probe = Directory(rawPath);
    for (var i = 0; i < 64; i++) {
      final parent = probe.parent;
      if (parent.path == probe.path) {
        return rawPath;
      }
      final name = _basename(probe.path);
      if (name.isNotEmpty) {
        pending.add(name);
      }
      probe = parent;
      if (FileSystemEntity.typeSync(probe.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        try {
          var resolved = probe.resolveSymbolicLinksSync();
          for (final seg in pending.reversed) {
            resolved = _joinPath(resolved, seg, sep);
          }
          return resolved;
        } catch (_) {
          return rawPath;
        }
      }
    }
    return rawPath;
  }

  static String _basename(String path) {
    var trimmed = path;
    while (trimmed.length > 1 &&
        (trimmed.endsWith('/') || trimmed.endsWith(r'\'))) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    final idxSlash = trimmed.lastIndexOf('/');
    final idxBackslash = trimmed.lastIndexOf(r'\');
    final idx = idxSlash > idxBackslash ? idxSlash : idxBackslash;
    if (idx < 0) {
      return trimmed;
    }
    return trimmed.substring(idx + 1);
  }

  static bool _isAbsolutePath(String slashedPath, {required bool isWindows}) {
    if (slashedPath.startsWith('/')) {
      return true;
    }
    return isWindows && _windowsDriveRe.hasMatch(slashedPath);
  }

  static final RegExp _windowsDriveRe = RegExp(r'^[A-Za-z]:[/\\]?');

  static bool _pathsOverlap(String candidate, String forbidden) {
    if (candidate == forbidden) {
      return true;
    }
    final candidatePrefix = candidate.endsWith('/') ? candidate : '$candidate/';
    final forbiddenPrefix = forbidden.endsWith('/') ? forbidden : '$forbidden/';
    return candidate.startsWith(forbiddenPrefix) ||
        forbidden.startsWith(candidatePrefix);
  }

  static String _readEnvCaseInsensitive(Map<String, String> env, String key) {
    final exact = env[key]?.trim() ?? '';
    if (exact.isNotEmpty) {
      return exact;
    }
    final upper = key.toUpperCase();
    for (final entry in env.entries) {
      if (entry.key.toUpperCase() == upper) {
        final trimmed = entry.value.trim();
        if (trimmed.isNotEmpty) {
          return trimmed;
        }
      }
    }
    return '';
  }

  static String _joinPath(String base, String child, String sep) {
    if (base.isEmpty) {
      return child;
    }
    final normalizedBase = base.endsWith('/') || base.endsWith(r'\')
        ? base.substring(0, base.length - 1)
        : base;
    return '$normalizedBase$sep$child';
  }
}
