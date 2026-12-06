import 'dart:async';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:blink_client/application/file_explorer_controller.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/sync_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/android/android_platform.dart';

/// Filter pills displayed on the mobile (`< 600px`) Files page
/// (`docs/ui.md` §4.5): `全部` / `笔记` / `媒体` / `书`.
enum MobileFileFilter {
  all('全部'),
  notes('笔记'),
  media('媒体'),
  books('书');

  const MobileFileFilter(this.label);

  final String label;

  /// Returns whether a file of [kind] belongs to this filter capsule.
  bool matchesKind(VaultFileKind kind) {
    switch (this) {
      case MobileFileFilter.all:
        return true;
      case MobileFileFilter.notes:
        return kind == VaultFileKind.markdown || kind == VaultFileKind.text;
      case MobileFileFilter.media:
        return kind == VaultFileKind.image ||
            kind == VaultFileKind.video ||
            kind == VaultFileKind.audio;
      case MobileFileFilter.books:
        return kind == VaultFileKind.ebook;
    }
  }
}

/// Entry classification on the mobile Files page.
enum MobileFileItemKind { folder, file, nestedVault }

/// One clickable breadcrumb segment for mobile folder navigation.
@immutable
class MobileBreadcrumbSegment {
  const MobileBreadcrumbSegment({required this.label, required this.osRelPath});

  final String label;

  /// Normalized vault-relative folder path (`''` for root).
  final String osRelPath;
}

/// Immutable row displayed in the mobile Files page list.
@immutable
class MobileFileItem {
  const MobileFileItem({
    required this.osRelPath,
    required this.parentOsRelPath,
    required this.name,
    required this.displayName,
    required this.itemKind,
    required this.isPrivate,
    this.hasDirectPrivateMarker = false,
    this.isInheritedPrivate = false,
    this.isVirtualFolder = false,
    this.folderNoteOsRelPath,
    this.fileRecord,
    this.fileKind,
    this.byteSize = 0,
    this.mtimeMs = 0,
    this.downloadState = FileDownloadState.downloaded,
    this.canEvictLocalCopy = false,
  });

  final String osRelPath;
  final String parentOsRelPath;
  final String name;
  final String displayName;
  final MobileFileItemKind itemKind;
  final bool isPrivate;

  /// `true` when this folder directly contains `.blink-private`.
  final bool hasDirectPrivateMarker;

  /// `true` when this folder inherits privacy from an ancestor folder.
  final bool isInheritedPrivate;

  /// `true` when this folder is synthesized solely from deferred placeholder
  /// files and does not yet exist as a directory on local disk.
  final bool isVirtualFolder;

  /// Direct same-name folder note path (`X/X.md`) when this row is a folder
  /// carrying a folder note, or `null` otherwise.
  final String? folderNoteOsRelPath;
  final VaultFileRecord? fileRecord;
  final VaultFileKind? fileKind;
  final int byteSize;
  final int mtimeMs;
  final FileDownloadState downloadState;
  final bool canEvictLocalCopy;

  bool get isFolder => itemKind == MobileFileItemKind.folder;
  bool get isFile => itemKind == MobileFileItemKind.file;
  bool get isNestedVault => itemKind == MobileFileItemKind.nestedVault;
  bool get hasFolderNote => isFolder && folderNoteOsRelPath != null;
  bool get isPlaceholder => downloadState == FileDownloadState.placeholder;
  bool get isDownloading => downloadState == FileDownloadState.downloading;
  bool get isDownloaded => downloadState == FileDownloadState.downloaded;

  String get folderDisplayPath =>
      parentOsRelPath.isEmpty ? '根目录' : parentOsRelPath;
}

/// Compact card model for the horizontal `最近编辑` strip on mobile Files page.
@immutable
class MobileRecentFileItem {
  const MobileRecentFileItem({
    required this.record,
    required this.displayName,
    required this.folderDisplayPath,
    required this.isPrivate,
    required this.downloadState,
    required this.canEvictLocalCopy,
  });

  final VaultFileRecord record;
  final String displayName;
  final String folderDisplayPath;
  final bool isPrivate;
  final FileDownloadState downloadState;
  final bool canEvictLocalCopy;

  bool get isPlaceholder => downloadState == FileDownloadState.placeholder;
  bool get isDownloading => downloadState == FileDownloadState.downloading;
}

/// Outcome returned by [MobileShareAdapter.shareFile].
@immutable
class MobileShareResult {
  const MobileShareResult.ok({this.message}) : ok = true, errorMessage = null;

  const MobileShareResult.error(String message)
    : ok = false,
      message = null,
      errorMessage = message;

  final bool ok;
  final String? message;
  final String? errorMessage;
}

/// Platform-neutral share request payload.
///
/// Never exposes local absolute paths in user-visible messages or quiet stubs.
@immutable
class MobileShareRequest {
  const MobileShareRequest({
    required this.displayName,
    required this.relPath,
    required this.mimeType,
    required this.byteSize,
    required this.isPrivate,
    required this.diskFile,
  });

  final String displayName;
  final String relPath;
  final String mimeType;
  final int byteSize;
  final bool isPrivate;
  final File diskFile;
}

/// Safe, injectable platform share adapter (`INV-02`, `INV-11`).
///
/// Automated tests and `BLINK_QUIET=1` runs MUST use [NoopMobileShareAdapter]
/// or [RecordingMobileShareAdapter] so zero real OS share sheets are triggered.
abstract interface class MobileShareAdapter {
  Future<MobileShareResult> shareFile(MobileShareRequest request);
}

/// Quiet no-op share adapter used in automated tests and `BLINK_QUIET=1` runs.
class NoopMobileShareAdapter implements MobileShareAdapter {
  const NoopMobileShareAdapter();

  @override
  Future<MobileShareResult> shareFile(MobileShareRequest request) async {
    return MobileShareResult.ok(message: '已准备分享：${request.displayName}');
  }
}

/// Recording share adapter for deterministic widget and unit tests.
class RecordingMobileShareAdapter implements MobileShareAdapter {
  RecordingMobileShareAdapter({this.nextErrorMessage});

  String? nextErrorMessage;
  final List<MobileShareRequest> requests = <MobileShareRequest>[];

  @override
  Future<MobileShareResult> shareFile(MobileShareRequest request) async {
    requests.add(request);
    final err = nextErrorMessage;
    if (err != null && err.isNotEmpty) {
      return MobileShareResult.error(err);
    }
    return MobileShareResult.ok(message: '已发起分享：${request.displayName}');
  }
}

/// Default runtime share adapter bridging Android platform channel when active
/// and degrading quietly without leaking host filesystem paths.
class DefaultMobileShareAdapter implements MobileShareAdapter {
  const DefaultMobileShareAdapter({
    this.isQuiet = false,
    this.channel = const MethodChannel(kBlinkAndroidPlatformChannelName),
  });

  final bool isQuiet;
  final MethodChannel channel;

  @override
  Future<MobileShareResult> shareFile(MobileShareRequest request) async {
    if (isQuiet) {
      return const NoopMobileShareAdapter().shareFile(request);
    }
    if (!request.diskFile.existsSync()) {
      return const MobileShareResult.error('本机找不到该文件，无法分享。');
    }
    if (Platform.isAndroid) {
      try {
        final shared = await channel.invokeMethod<bool>(
          'shareFile',
          <String, Object?>{
            'path': request.diskFile.path,
            'mimeType': request.mimeType,
            'displayName': request.displayName,
          },
        );
        if (shared == true) {
          return MobileShareResult.ok(
            message: '已调起系统分享：${request.displayName}',
          );
        }
      } on MissingPluginException {
        // Fall through to honest capability fallback below.
      } on PlatformException catch (error) {
        return MobileShareResult.error(
          error.message?.trim().isNotEmpty == true
              ? '系统分享失败：${error.message!.trim()}'
              : '系统分享失败，请稍后重试。',
        );
      }
    }
    return const MobileShareResult.error('当前运行环境暂不支持系统分享面板，可使用其他应用打开或导出副本。');
  }
}

/// Creates the safe default [MobileShareAdapter], automatically returning
/// [NoopMobileShareAdapter] in `BLINK_QUIET=1` or explicit quiet mode.
MobileShareAdapter createDefaultMobileShareAdapter({bool? quietOverride}) {
  final quiet =
      quietOverride ?? (Platform.environment['BLINK_QUIET']?.trim() == '1');
  if (quiet) {
    return const NoopMobileShareAdapter();
  }
  return DefaultMobileShareAdapter(isQuiet: quiet);
}

/// State controller for the M5 mobile (`< 600px`) Files page
/// (`docs/ui.md` §4.5, `docs/design/file-vault.md` §3 & §9).
///
/// Coordinates:
/// - Breadcrumb folder navigation with `.blink/` & root `vault.json` hidden
/// - `全部` / `笔记` / `媒体` / `书` filter capsules with live scoped counts
/// - Instant filename/path + FTS5 full-text search
/// - `最近编辑` horizontal card list (`mtime` descending)
/// - Merging on-disk directory entries with format 2 deferred placeholder files
///   from `vault_files` / `file_sync_meta` so un-downloaded large media/ebooks
///   and their virtual parent folders remain browsable and downloadable
/// - Safe injectable sharing & local copy eviction without emitting `file.delete`
class MobileFilesController extends ChangeNotifier {
  MobileFilesController({
    required this.workspace,
    MobileShareAdapter? shareAdapter,
    String initialFolder = '',
    MobileFileFilter initialFilter = MobileFileFilter.all,
  }) : shareAdapter =
           shareAdapter ??
           createDefaultMobileShareAdapter(
             quietOverride: workspace.lifecycle.isQuiet,
           ),
       _currentFolder = _normalizeRel(initialFolder),
       _activeFilter = initialFilter,
       _lastBoundVaultId = workspace.fileVault?.isOpen == true
           ? workspace.fileVault!.meta.vaultId
           : null {
    workspace.addListener(_onDependencyChanged);
    workspace.fileWorkspace.addListener(_onDependencyChanged);
    workspace.fileWorkspace.explorer.addListener(_onDependencyChanged);
    workspace.sync.addListener(_onDependencyChanged);
    _ensureSyncAttachedAndReload();
  }

  static const int maxRecentEdited = 10;

  final BlinkWorkspaceController workspace;
  final MobileShareAdapter shareAdapter;

  String _currentFolder;
  MobileFileFilter _activeFilter;
  String _searchQuery = '';

  List<MobileFileItem> _entries = const <MobileFileItem>[];
  MobileFileItem? _currentFolderNote;
  List<MobileRecentFileItem> _recentEdited = const <MobileRecentFileItem>[];
  Map<MobileFileFilter, int> _filterCounts = const <MobileFileFilter, int>{
    MobileFileFilter.all: 0,
    MobileFileFilter.notes: 0,
    MobileFileFilter.media: 0,
    MobileFileFilter.books: 0,
  };
  Set<String> _ftsSearchHitIds = const <String>{};
  int _searchEpoch = 0;
  FileVault? _lastAttachedSyncVault;
  String? _lastBoundVaultId;
  bool _isDisposed = false;

  String get currentFolder => _currentFolder;
  bool get isAtRoot => _currentFolder.isEmpty;
  MobileFileFilter get activeFilter => _activeFilter;
  String get searchQuery => _searchQuery;
  List<MobileFileItem> get entries => _entries;
  MobileFileItem? get currentFolderNote => _currentFolderNote;
  List<MobileRecentFileItem> get recentEdited => _recentEdited;

  int countForFilter(MobileFileFilter filter) => _filterCounts[filter] ?? 0;

  /// Breadcrumb path from root (`全部文件`) down to [currentFolder].
  List<MobileBreadcrumbSegment> get breadcrumbs {
    final segments = <MobileBreadcrumbSegment>[
      const MobileBreadcrumbSegment(label: '全部文件', osRelPath: ''),
    ];
    if (_currentFolder.isEmpty) {
      return List<MobileBreadcrumbSegment>.unmodifiable(segments);
    }
    final parts = _currentFolder.split('/');
    var acc = '';
    for (final part in parts) {
      acc = acc.isEmpty ? part : '$acc/$part';
      segments.add(MobileBreadcrumbSegment(label: part, osRelPath: acc));
    }
    return List<MobileBreadcrumbSegment>.unmodifiable(segments);
  }

  void _onDependencyChanged() {
    if (_isDisposed) {
      return;
    }
    _ensureSyncAttachedAndReload();
  }

  void _ensureSyncAttachedAndReload() {
    final fileVault = workspace.fileVault;
    final currentVaultId = (fileVault != null && fileVault.isOpen)
        ? fileVault.meta.vaultId
        : null;
    final switchedAwayFromBoundVault =
        (_lastBoundVaultId != null && currentVaultId != _lastBoundVaultId) ||
        (_lastAttachedSyncVault != null &&
            !identical(_lastAttachedSyncVault, fileVault));
    if (switchedAwayFromBoundVault) {
      _currentFolder = '';
      _searchQuery = '';
      _ftsSearchHitIds = const <String>{};
      _searchEpoch++;
    }
    if (currentVaultId != null) {
      _lastBoundVaultId = currentVaultId;
    }

    if (fileVault != null &&
        fileVault.isOpen &&
        !identical(_lastAttachedSyncVault, fileVault)) {
      _lastAttachedSyncVault = fileVault;
      unawaited(() async {
        await workspace.sync.ensureFileVaultAttached(fileVault);
        if (!_isDisposed) {
          reload();
        }
      }());
    } else if (fileVault == null || !fileVault.isOpen) {
      _lastAttachedSyncVault = null;
    }
    reload();
  }

  /// Navigates into a child/target folder path (rejecting reserved internal
  /// paths and nested vaults).
  void enterFolder(String folderOsRelPath) {
    final norm = _normalizeRel(folderOsRelPath);
    if (norm.isNotEmpty && _isForbiddenPath(norm)) {
      return;
    }
    final vault = workspace.fileVault;
    if (vault != null && vault.isOpen && norm.isNotEmpty) {
      final dir = vault.layout.directoryOf(norm);
      if (dir.existsSync() && _isNestedVaultDir(dir)) {
        workspace.showBanner('该文件夹包含独立的数据文件夹配置，已按隔离规则锁定。', isError: true);
        return;
      }
    }
    if (_currentFolder == norm) {
      return;
    }
    _currentFolder = norm;
    reload();
  }

  /// Jumps directly to a breadcrumb ancestor path (`''` returns to root).
  void navigateToBreadcrumb(String osRelPath) {
    enterFolder(osRelPath);
  }

  /// Moves up one directory level. Returns `false` when already at root.
  bool navigateUp() {
    if (_currentFolder.isEmpty) {
      return false;
    }
    _currentFolder = FileWorkspaceController.parentFolderOf(_currentFolder);
    reload();
    return true;
  }

  void setFilter(MobileFileFilter filter) {
    if (_activeFilter == filter) {
      return;
    }
    _activeFilter = filter;
    reload();
  }

  void setSearchQuery(String query) {
    if (_searchQuery == query) {
      return;
    }
    _searchQuery = query;
    final trimmed = query.trim();
    final epoch = ++_searchEpoch;
    if (trimmed.isEmpty) {
      _ftsSearchHitIds = const <String>{};
      reload();
      return;
    }
    // Recompute filename/path hits synchronously, then merge FTS5 body hits.
    reload();
    final vault = workspace.fileVault;
    if (vault == null || !vault.isOpen) {
      return;
    }
    unawaited(() async {
      try {
        final hits = await workspace.fileWorkspace.searchFiles(
          trimmed,
          scope: PrivacyScope.localWithPrivate,
          limit: 100,
        );
        if (_isDisposed || epoch != _searchEpoch) {
          return;
        }
        _ftsSearchHitIds = Set<String>.unmodifiable(hits.map((h) => h.fileId));
        reload();
      } catch (_) {
        // Filename/path matching already succeeded; ignore transient FTS error.
      }
    }());
  }

  void clearSearch() => setSearchQuery('');

  /// Updates [currentFolder] when an ancestor or current folder is renamed or moved.
  void remapCurrentFolderAfterMove(String fromOsRelPath, String toOsRelPath) {
    final from = _normalizeRel(fromOsRelPath);
    final to = _normalizeRel(toOsRelPath);
    if (_currentFolder == from) {
      _currentFolder = to;
      reload();
    } else if (_currentFolder.startsWith('$from/')) {
      _currentFolder = '$to${_currentFolder.substring(from.length)}';
      reload();
    }
  }

  /// Recomputes recent edits, scoped filter counts, and visible folder/file rows.
  void reload() {
    final vault = workspace.fileVault;
    if (vault == null || !vault.isOpen) {
      _entries = const <MobileFileItem>[];
      _currentFolderNote = null;
      _recentEdited = const <MobileRecentFileItem>[];
      _filterCounts = const <MobileFileFilter, int>{
        MobileFileFilter.all: 0,
        MobileFileFilter.notes: 0,
        MobileFileFilter.media: 0,
        MobileFileFilter.books: 0,
      };
      _safeNotify();
      return;
    }

    final showHidden = workspace.lifecycle.settings.showHiddenFiles;
    final sync = workspace.sync;
    final privatePrefixes = vault.privacy.listPrivateFolderPrefixes();

    // Single-query deferred placeholder & active download lookup (`SPK-FV-02`,
    // avoids N+1 per-file SQLite queries and full-vault disk `existsSync`).
    final rawPlaceholders = sync.listPlaceholderFiles();
    final placeholderIds = <String>{
      for (final item in rawPlaceholders) item.fileId,
    };
    final downloadingIds = sync.downloadingFileIds;
    FileDownloadState resolveDownloadState(String fileId) {
      if (downloadingIds.contains(fileId)) {
        return FileDownloadState.downloading;
      }
      if (placeholderIds.contains(fileId)) {
        return FileDownloadState.placeholder;
      }
      return FileDownloadState.downloaded;
    }

    // Load all active indexed files once (includes deferred mobile placeholders).
    final allIndexed = vault.index.activeUnder('');
    final visibleIndexed = <VaultFileRecord>[];
    final placeholderFiles = <VaultFileRecord>[];
    for (final rec in allIndexed) {
      if (_shouldExcludeIndexedFile(rec.osRelPath, showHidden: showHidden) ||
          FileVaultLayout.isRulesFilePath(rec.osRelPath) ||
          vault.rulesMatcher.isIgnored(rec.osRelPath, isDirectory: false)) {
        continue;
      }
      final state = resolveDownloadState(rec.fileId);
      visibleIndexed.add(rec);
      if (state != FileDownloadState.downloaded) {
        placeholderFiles.add(rec);
      }
    }

    final privacyMap = vault.privacy.getPrivacyMap(
      visibleIndexed.map((r) => r.fileId),
    );

    // Ensure _currentFolder still points to an existing real or virtual folder.
    while (_currentFolder.isNotEmpty) {
      final existsReal = vault.layout.directoryOf(_currentFolder).existsSync();
      final existsVirtual = placeholderFiles.any(
        (rec) => rec.osRelPath.startsWith('$_currentFolder/'),
      );
      if (existsReal || existsVirtual) {
        break;
      }
      _currentFolder = FileWorkspaceController.parentFolderOf(_currentFolder);
    }

    // 1. Recent Edited horizontal cards (whole vault, mtime DESC).
    final recentCandidates = List<VaultFileRecord>.of(visibleIndexed)
      ..sort((a, b) {
        final cmp = b.mtimeMs.compareTo(a.mtimeMs);
        return cmp != 0 ? cmp : a.canonicalKey.compareTo(b.canonicalKey);
      });
    _recentEdited = List<MobileRecentFileItem>.unmodifiable(
      recentCandidates.take(maxRecentEdited).map((rec) {
        final slash = rec.relPath.lastIndexOf('/');
        final baseName = slash < 0
            ? rec.relPath
            : rec.relPath.substring(slash + 1);
        final folderDisplay = slash < 0
            ? '根目录'
            : rec.relPath.substring(0, slash);
        final state = resolveDownloadState(rec.fileId);
        return MobileRecentFileItem(
          record: rec,
          displayName: FileTreeNode.formatDisplayName(baseName, isFile: true),
          folderDisplayPath: folderDisplay,
          isPrivate: privacyMap[rec.fileId]?.isPrivate ?? false,
          downloadState: state,
          canEvictLocalCopy:
              state == FileDownloadState.downloaded &&
              sync.hasFormat2SyncOccurred &&
              sync.canEvictLocalCopy(rec),
        );
      }),
    );

    // 2. Scoped files & filter capsule counts.
    final scopedFiles = _currentFolder.isEmpty
        ? visibleIndexed
        : visibleIndexed
              .where((rec) => rec.osRelPath.startsWith('$_currentFolder/'))
              .toList(growable: false);

    var notesCount = 0;
    var mediaCount = 0;
    var booksCount = 0;
    for (final rec in scopedFiles) {
      if (MobileFileFilter.notes.matchesKind(rec.kind) &&
          !vault.rulesMatcher.scopeForPath(rec.relPath).excludeFromNotes) {
        notesCount++;
      } else if (MobileFileFilter.media.matchesKind(rec.kind)) {
        mediaCount++;
      } else if (MobileFileFilter.books.matchesKind(rec.kind)) {
        booksCount++;
      }
    }
    _filterCounts = Map<MobileFileFilter, int>.unmodifiable(
      <MobileFileFilter, int>{
        MobileFileFilter.all: scopedFiles.length,
        MobileFileFilter.notes: notesCount,
        MobileFileFilter.media: mediaCount,
        MobileFileFilter.books: booksCount,
      },
    );

    // 3. Build visible rows according to search query & active filter.
    _currentFolderNote = null;
    final trimmedQuery = _searchQuery.trim().toLowerCase();
    if (trimmedQuery.isNotEmpty) {
      _entries = _buildSearchEntries(
        vault: vault,
        scopedFiles: scopedFiles,
        privacyMap: privacyMap,
        privatePrefixes: privatePrefixes,
        queryLower: trimmedQuery,
        showHidden: showHidden,
        resolveDownloadState: resolveDownloadState,
      );
    } else if (_activeFilter != MobileFileFilter.all) {
      final matching =
          scopedFiles
              .where(
                (rec) =>
                    _activeFilter.matchesKind(rec.kind) &&
                    (_activeFilter != MobileFileFilter.notes ||
                        !vault.rulesMatcher
                            .scopeForPath(rec.relPath)
                            .excludeFromNotes),
              )
              .toList(growable: false)
            ..sort((a, b) {
              final cmp = b.mtimeMs.compareTo(a.mtimeMs);
              return cmp != 0 ? cmp : a.canonicalKey.compareTo(b.canonicalKey);
            });
      _entries = List<MobileFileItem>.unmodifiable(
        matching.map(
          (rec) => _recordToMobileFileItem(
            rec,
            privacyMap,
            downloadState: resolveDownloadState(rec.fileId),
          ),
        ),
      );
    } else {
      final rawEntries = _buildDirectoryEntries(
        vault: vault,
        folderOsRelPath: _currentFolder,
        visibleIndexed: visibleIndexed,
        placeholderFiles: placeholderFiles,
        privacyMap: privacyMap,
        privatePrefixes: privatePrefixes,
        showHidden: showHidden,
        resolveDownloadState: resolveDownloadState,
      );
      if (_currentFolder.isNotEmpty) {
        final caseInsensitive = vault.config.caseInsensitive;
        final folderNoteCandidates = rawEntries
            .where(
              (item) =>
                  item.isFile &&
                  isFolderNoteOf(
                    _currentFolder,
                    item.osRelPath,
                    caseInsensitive: caseInsensitive,
                  ),
            )
            .toList(growable: false);
        if (folderNoteCandidates.isNotEmpty) {
          final expectedNameNfc = toNfc('${pathBasename(_currentFolder)}.md');
          MobileFileItem selectedNote = folderNoteCandidates.first;
          for (final candidate in folderNoteCandidates) {
            if (toNfc(candidate.name) == expectedNameNfc) {
              selectedNote = candidate;
              break;
            }
          }
          _currentFolderNote = selectedNote;
          if (!workspace.lifecycle.settings.showFolderNotesInTree) {
            _entries = List<MobileFileItem>.unmodifiable(
              rawEntries.where(
                (item) => item.osRelPath != selectedNote.osRelPath,
              ),
            );
          } else {
            _entries = rawEntries;
          }
        } else {
          _entries = rawEntries;
        }
      } else {
        _entries = rawEntries;
      }
    }

    _safeNotify();
  }

  List<MobileFileItem> _buildDirectoryEntries({
    required FileVault vault,
    required String folderOsRelPath,
    required List<VaultFileRecord> visibleIndexed,
    required List<VaultFileRecord> placeholderFiles,
    required Map<String, FilePrivacyState> privacyMap,
    required Set<String> privatePrefixes,
    required bool showHidden,
    required FileDownloadState Function(String fileId) resolveDownloadState,
  }) {
    final foldersByKey = <String, MobileFileItem>{};
    final filesByKey = <String, MobileFileItem>{};

    final indexedByOsRel = <String, VaultFileRecord>{
      for (final rec in visibleIndexed) rec.osRelPath: rec,
    };

    // 1. Direct disk children in folderOsRelPath.
    final dir = vault.layout.directoryOf(folderOsRelPath);
    if (dir.existsSync()) {
      List<FileSystemEntity> entities;
      try {
        entities = dir.listSync(followLinks: false);
      } on FileSystemException {
        entities = const <FileSystemEntity>[];
      }

      for (final entity in entities) {
        if (entity is Link) {
          continue;
        }
        final name = pathBasename(entity.path);
        final childRel = folderOsRelPath.isEmpty
            ? name
            : '$folderOsRelPath/$name';
        if (FileVaultLayout.isReservedRootEntry(childRel) ||
            FileVaultLayout.isRulesFilePath(childRel) ||
            FileVaultLayout.isBlinkTempName(name) ||
            name == FileVaultLayout.privateFolderMarker) {
          continue;
        }
        if (vault.rulesMatcher.isIgnored(
          childRel,
          isDirectory: entity is Directory,
        )) {
          continue;
        }
        if (!showHidden && FileVaultLayout.isHiddenName(name)) {
          continue;
        }
        FileStat stat;
        try {
          stat = entity.statSync();
        } on FileSystemException {
          continue;
        }
        final key = canonicalKey(toLogicalRelPath(childRel));
        if (entity is Directory) {
          final isNested = _isNestedVaultDir(entity);
          final hasDirect =
              !isNested &&
              workspace.fileWorkspace.explorer.hasDirectPrivateMarker(childRel);
          final isPriv =
              !isNested &&
              (hasDirect ||
                  _isDirPrivate(
                    vault,
                    childRel,
                    privatePrefixes: privatePrefixes,
                  ));
          final folderNoteRel = isNested
              ? null
              : resolveFolderNoteOsRelPath(vault, childRel);
          foldersByKey[key] = MobileFileItem(
            osRelPath: childRel,
            parentOsRelPath: folderOsRelPath,
            name: name,
            displayName: name,
            itemKind: isNested
                ? MobileFileItemKind.nestedVault
                : MobileFileItemKind.folder,
            isPrivate: isPriv,
            hasDirectPrivateMarker: hasDirect,
            isInheritedPrivate: isPriv && !hasDirect,
            folderNoteOsRelPath: folderNoteRel,
            mtimeMs: stat.modified.millisecondsSinceEpoch,
          );
        } else if (entity is File) {
          final rec = indexedByOsRel[childRel];
          if (rec != null) {
            filesByKey[key] = _recordToMobileFileItem(
              rec,
              privacyMap,
              downloadState: resolveDownloadState(rec.fileId),
            );
          } else {
            final ext = vaultFileExtension(childRel);
            final kind = VaultFileKind.fromExtension(ext);
            final isPriv = vault.privacy.isPathInPrivateFolder(
              childRel,
              privateFolderPrefixes: privatePrefixes,
            );
            filesByKey[key] = MobileFileItem(
              osRelPath: childRel,
              parentOsRelPath: folderOsRelPath,
              name: name,
              displayName: FileTreeNode.formatDisplayName(name, isFile: true),
              itemKind: MobileFileItemKind.file,
              isPrivate: isPriv,
              fileKind: kind,
              byteSize: stat.size,
              mtimeMs: stat.modified.millisecondsSinceEpoch,
              downloadState: FileDownloadState.downloaded,
              canEvictLocalCopy: false,
            );
          }
        }
      }
    }

    // 2. Merge deferred placeholder/downloading files and virtual folders.
    final prefix = folderOsRelPath.isEmpty ? '' : '$folderOsRelPath/';
    for (final rec in placeholderFiles) {
      if (prefix.isNotEmpty && !rec.osRelPath.startsWith(prefix)) {
        continue;
      }
      final remainder = prefix.isEmpty
          ? rec.osRelPath
          : rec.osRelPath.substring(prefix.length);
      if (remainder.isEmpty) {
        continue;
      }
      final slash = remainder.indexOf('/');
      if (slash < 0) {
        // Direct placeholder file child.
        final key = canonicalKey(toLogicalRelPath(rec.osRelPath));
        filesByKey.putIfAbsent(
          key,
          () => _recordToMobileFileItem(
            rec,
            privacyMap,
            downloadState: resolveDownloadState(rec.fileId),
          ),
        );
      } else {
        // Virtual parent folder containing deeper placeholder file(s).
        final folderName = remainder.substring(0, slash);
        if (FileVaultLayout.isBlinkTempName(folderName) ||
            (!showHidden && FileVaultLayout.isHiddenName(folderName))) {
          continue;
        }
        final folderRel = folderOsRelPath.isEmpty
            ? folderName
            : '$folderOsRelPath/$folderName';
        if (FileVaultLayout.isReservedRootEntry(folderRel) ||
            vault.rulesMatcher.isIgnored(folderRel, isDirectory: true)) {
          continue;
        }
        final key = canonicalKey(toLogicalRelPath(folderRel));
        if (!foldersByKey.containsKey(key)) {
          final isPriv = _isDirPrivate(
            vault,
            folderRel,
            privatePrefixes: privatePrefixes,
          );
          foldersByKey[key] = MobileFileItem(
            osRelPath: folderRel,
            parentOsRelPath: folderOsRelPath,
            name: folderName,
            displayName: folderName,
            itemKind: MobileFileItemKind.folder,
            isPrivate: isPriv,
            hasDirectPrivateMarker: false,
            isInheritedPrivate: isPriv,
            isVirtualFolder: true,
            mtimeMs: rec.mtimeMs,
          );
        }
      }
    }

    final folders = foldersByKey.values.toList()
      ..sort(
        (a, b) =>
            canonicalKey(toLogicalRelPath(a.osRelPath))
                .compareTo(canonicalKey(toLogicalRelPath(b.osRelPath))),
      );
    final files = filesByKey.values.toList()
      ..sort(
        (a, b) =>
            canonicalKey(toLogicalRelPath(a.osRelPath))
                .compareTo(canonicalKey(toLogicalRelPath(b.osRelPath))),
      );

    return List<MobileFileItem>.unmodifiable(<MobileFileItem>[
      ...folders,
      ...files,
    ]);
  }

  List<MobileFileItem> _buildSearchEntries({
    required FileVault vault,
    required List<VaultFileRecord> scopedFiles,
    required Map<String, FilePrivacyState> privacyMap,
    required Set<String> privatePrefixes,
    required String queryLower,
    required bool showHidden,
    required FileDownloadState Function(String fileId) resolveDownloadState,
  }) {
    final matchingFolders = <MobileFileItem>[];
    if (_activeFilter == MobileFileFilter.all) {
      final allFolders = _collectAllFolders(vault, showHidden: showHidden);
      for (final folderRel in allFolders) {
        if (_currentFolder.isNotEmpty &&
            !folderRel.startsWith('$_currentFolder/')) {
          continue;
        }
        final name = pathBasename(folderRel);
        if (!name.toLowerCase().contains(queryLower) &&
            !folderRel.toLowerCase().contains(queryLower)) {
          continue;
        }
        final isVirtual = !vault.layout.directoryOf(folderRel).existsSync();
        final hasDirect =
            !isVirtual &&
            workspace.fileWorkspace.explorer.hasDirectPrivateMarker(folderRel);
        final isPriv =
            hasDirect ||
            _isDirPrivate(vault, folderRel, privatePrefixes: privatePrefixes);
        matchingFolders.add(
          MobileFileItem(
            osRelPath: folderRel,
            parentOsRelPath: FileWorkspaceController.parentFolderOf(folderRel),
            name: name,
            displayName: name,
            itemKind: MobileFileItemKind.folder,
            isPrivate: isPriv,
            hasDirectPrivateMarker: hasDirect,
            isInheritedPrivate: isPriv && !hasDirect,
            isVirtualFolder: isVirtual,
          ),
        );
      }
      matchingFolders.sort(
        (a, b) =>
            canonicalKey(toLogicalRelPath(a.osRelPath))
                .compareTo(canonicalKey(toLogicalRelPath(b.osRelPath))),
      );
    }

    final matchingFiles = <MobileFileItem>[];
    for (final rec in scopedFiles) {
      if (!_activeFilter.matchesKind(rec.kind)) {
        continue;
      }
      final baseName = pathBasename(rec.relPath);
      final display = FileTreeNode.formatDisplayName(baseName, isFile: true);
      final matchesName =
          display.toLowerCase().contains(queryLower) ||
          baseName.toLowerCase().contains(queryLower) ||
          rec.relPath.toLowerCase().contains(queryLower) ||
          (rec.title?.toLowerCase().contains(queryLower) ?? false);
      final matchesBody = _ftsSearchHitIds.contains(rec.fileId);
      if (matchesName || matchesBody) {
        matchingFiles.add(
          _recordToMobileFileItem(
            rec,
            privacyMap,
            downloadState: resolveDownloadState(rec.fileId),
          ),
        );
      }
    }
    matchingFiles.sort((a, b) {
      final cmp = b.mtimeMs.compareTo(a.mtimeMs);
      return cmp != 0
          ? cmp
          : canonicalKey(toLogicalRelPath(a.osRelPath))
                .compareTo(canonicalKey(toLogicalRelPath(b.osRelPath)));
    });

    return List<MobileFileItem>.unmodifiable(<MobileFileItem>[
      ...matchingFolders,
      ...matchingFiles,
    ]);
  }

  MobileFileItem _recordToMobileFileItem(
    VaultFileRecord rec,
    Map<String, FilePrivacyState> privacyMap, {
    FileDownloadState? downloadState,
  }) {
    final baseName = pathBasename(rec.osRelPath);
    final parent = FileWorkspaceController.parentFolderOf(rec.osRelPath);
    final effectiveState =
        downloadState ?? workspace.sync.fileDownloadState(rec.fileId);
    final canEvict =
        effectiveState == FileDownloadState.downloaded &&
        workspace.sync.hasFormat2SyncOccurred &&
        workspace.sync.canEvictLocalCopy(rec);
    return MobileFileItem(
      osRelPath: rec.osRelPath,
      parentOsRelPath: parent,
      name: baseName,
      displayName: FileTreeNode.formatDisplayName(baseName, isFile: true),
      itemKind: MobileFileItemKind.file,
      isPrivate: privacyMap[rec.fileId]?.isPrivate ?? false,
      fileRecord: rec,
      fileKind: rec.kind,
      byteSize: rec.byteSize,
      mtimeMs: rec.mtimeMs,
      downloadState: effectiveState,
      canEvictLocalCopy: canEvict,
    );
  }

  /// Lists valid move target folders for [item] (root `''` plus vault folders,
  /// excluding current parent and [item] itself/descendants when moving a folder).
  List<String> listMovableDestinationFolders(MobileFileItem item) {
    final vault = workspace.fileVault;
    if (vault == null || !vault.isOpen) {
      return const <String>[];
    }
    final showHidden = workspace.lifecycle.settings.showHiddenFiles;
    final allFolders = _collectAllFolders(vault, showHidden: showHidden);
    final result = <String>[
      if (item.parentOsRelPath.isNotEmpty) '',
      ...allFolders.where((folder) {
        if (folder == item.parentOsRelPath) {
          return false;
        }
        if (item.isFolder &&
            (folder == item.osRelPath ||
                folder.startsWith('${item.osRelPath}/'))) {
          return false;
        }
        return true;
      }),
    ];
    return List<String>.unmodifiable(result);
  }

  List<String> _collectAllFolders(FileVault vault, {required bool showHidden}) {
    final folderSet = <String>{
      ...workspace.fileWorkspace.explorer.listAllFolders(),
    };
    // Also include virtual ancestor folders of deferred placeholder files.
    for (final rec in workspace.sync.listPlaceholderFiles()) {
      if (_shouldExcludeIndexedFile(rec.osRelPath, showHidden: showHidden)) {
        continue;
      }
      var parent = FileWorkspaceController.parentFolderOf(rec.osRelPath);
      while (parent.isNotEmpty) {
        if (!_isForbiddenPath(parent)) {
          folderSet.add(parent);
        }
        parent = FileWorkspaceController.parentFolderOf(parent);
      }
    }
    final list = folderSet.toList()
      ..sort(
        (a, b) =>
            canonicalKey(toLogicalRelPath(a))
                .compareTo(canonicalKey(toLogicalRelPath(b))),
      );
    return list;
  }

  // ---------------------------------------------------------------------------
  // Mobile File & Folder Operations
  // ---------------------------------------------------------------------------

  Future<VaultFileRecord?> createNewNoteInCurrentFolder() async {
    final created = await workspace.fileWorkspace.createNewNote(
      folderOsRelPath: _currentFolder.isEmpty ? null : _currentFolder,
      openInTab: false,
    );
    reload();
    return created;
  }

  Future<String?> createNewFolderInCurrentFolder(String folderName) async {
    final created = await workspace.fileWorkspace.createNewFolder(
      folderName: folderName,
      parentOsRelPath: _currentFolder,
    );
    reload();
    return created;
  }

  /// Creates (with `# <folderName>`) or opens the same-name folder note of
  /// [folderOsRelPath] and returns its [VaultFileRecord].
  Future<VaultFileRecord?> createOrOpenFolderNote(
    String folderOsRelPath,
  ) async {
    final record = await workspace.fileWorkspace.createOrOpenFolderNote(
      folderOsRelPath,
      openInTab: false,
    );
    reload();
    return record;
  }

  Future<bool> deleteItem(MobileFileItem item) async {
    if (item.isNestedVault) {
      workspace.showBanner('嵌套数据文件夹受保护，无法在当前视图中删除。', isError: true);
      return false;
    }
    if (item.isFile && item.isDownloading) {
      workspace.showBanner('该文件正在下载中，请等待下载完成后再删除。', isError: true);
      return false;
    }
    if (item.isFolder && item.isVirtualFolder) {
      workspace.showBanner('该目录仅包含尚未下载的文件，请进入目录操作具体文件。', isError: true);
      return false;
    }
    if (item.isFile && item.isPlaceholder && item.fileRecord != null) {
      try {
        final deleted = await workspace.sync.deletePlaceholderFile(
          item.fileRecord!.fileId,
        );
        if (deleted) {
          workspace.fileWorkspace.showToast('已删除：${item.displayName}');
          await workspace.fileWorkspace.refreshAll();
          reload();
        }
        return deleted;
      } on BlinkException catch (error) {
        workspace.showBanner('删除失败：${error.message}', isError: true);
        return false;
      }
    }
    final trashed = await workspace.fileWorkspace.moveToTrash(item.osRelPath);
    reload();
    return trashed != null;
  }

  Future<bool> movePlaceholderItem(
    MobileFileItem item,
    String toOsRelPath,
  ) async {
    if (!item.isFile || item.fileRecord == null || item.isDownloading) {
      return false;
    }
    try {
      final moved = await workspace.sync.movePlaceholderFile(
        fileId: item.fileRecord!.fileId,
        newLogicalRelPath: toLogicalRelPath(toOsRelPath),
      );
      if (moved != null) {
        workspace.fileWorkspace.showToast(
          '已移动至 ${pathBasename(moved.relPath)}',
        );
        await workspace.fileWorkspace.refreshAll();
        reload();
        return true;
      }
      return false;
    } on BlinkException catch (error) {
      workspace.showBanner('移动或重命名失败：${error.message}', isError: true);
      return false;
    }
  }

  Future<void> toggleFolderPrivate(MobileFileItem item) async {
    if (!item.isFolder) {
      return;
    }
    if (item.isVirtualFolder) {
      workspace.showBanner('该目录尚无本机实体文件夹，请先下载目录内文件后再设置私密。', isError: true);
      return;
    }
    if (item.isInheritedPrivate) {
      workspace.showBanner('该文件夹继承自上级私密文件夹，请在上级目录取消私密标记。', isError: true);
      return;
    }
    await workspace.fileWorkspace.setFolderPrivate(
      item.osRelPath,
      isPrivate: !item.hasDirectPrivateMarker,
    );
    reload();
  }

  /// Shares [item] via the injectable [shareAdapter] without leaking host paths.
  Future<MobileShareResult> shareItem(MobileFileItem item) async {
    if (item.isFolder || item.isNestedVault) {
      const result = MobileShareResult.error('暂不支持直接分享整个文件夹，请进入文件夹选择具体文件分享。');
      workspace.showBanner(result.errorMessage!, isError: true);
      return result;
    }
    if (item.isPlaceholder || item.isDownloading) {
      const result = MobileShareResult.error('该文件尚未下载到本机，请先下载后再分享。');
      workspace.showBanner(result.errorMessage!, isError: true);
      return result;
    }
    final vault = workspace.fileVault;
    if (vault == null || !vault.isOpen) {
      const result = MobileShareResult.error('数据文件夹尚未就绪，无法分享。');
      workspace.showBanner(result.errorMessage!, isError: true);
      return result;
    }
    final diskFile = vault.layout.fileOf(item.osRelPath);
    if (!diskFile.existsSync()) {
      const result = MobileShareResult.error('本机找不到该文件，无法分享。');
      workspace.showBanner(result.errorMessage!, isError: true);
      return result;
    }
    final request = MobileShareRequest(
      displayName: item.displayName,
      relPath: item.fileRecord?.relPath ?? toLogicalRelPath(item.osRelPath),
      mimeType: inferMimeTypeFromPath(item.osRelPath),
      byteSize: item.byteSize,
      isPrivate: item.isPrivate,
      diskFile: diskFile,
    );
    final result = await shareAdapter.shareFile(request);
    if (result.ok) {
      workspace.fileWorkspace.showToast(
        result.message ?? '已准备分享：${item.displayName}',
      );
    } else {
      workspace.showBanner(result.errorMessage ?? '分享失败，请稍后重试。', isError: true);
    }
    return result;
  }

  /// Shares an open [VaultFileRecord] from the fullscreen opener page.
  Future<MobileShareResult> shareFileRecord(
    VaultFileRecord record, {
    required bool isPrivate,
  }) {
    final downloadState = workspace.sync.fileDownloadState(record.fileId);
    final baseName = pathBasename(record.osRelPath);
    final item = MobileFileItem(
      osRelPath: record.osRelPath,
      parentOsRelPath: FileWorkspaceController.parentFolderOf(record.osRelPath),
      name: baseName,
      displayName: FileTreeNode.formatDisplayName(baseName, isFile: true),
      itemKind: MobileFileItemKind.file,
      isPrivate: isPrivate,
      fileRecord: record,
      fileKind: record.kind,
      byteSize: record.byteSize,
      mtimeMs: record.mtimeMs,
      downloadState: downloadState,
      canEvictLocalCopy: workspace.sync.canEvictLocalCopy(record),
    );
    return shareItem(item);
  }

  /// Releases the local disk copy of [record] without emitting `file.delete`.
  Future<FileEvictResult> evictLocalCopy(VaultFileRecord record) async {
    final result = await workspace.sync.evictLocalCopy(record.fileId);
    if (result.evicted) {
      workspace.fileWorkspace.showToast('已释放本机副本，需要时可随时重新下载。');
      reload();
    } else if (result.errorMessage != null) {
      workspace.showBanner(result.errorMessage!, isError: true);
    }
    return result;
  }

  static bool _shouldExcludeIndexedFile(
    String osRelPath, {
    required bool showHidden,
  }) {
    final norm = _normalizeRel(osRelPath);
    if (norm.isEmpty || _isForbiddenPath(norm)) {
      return true;
    }
    final parts = norm.split('/');
    for (final segment in parts) {
      if (FileVaultLayout.isBlinkTempName(segment) ||
          segment == FileVaultLayout.privateFolderMarker) {
        return true;
      }
      if (!showHidden && FileVaultLayout.isHiddenName(segment)) {
        return true;
      }
    }
    return false;
  }

  static bool _isForbiddenPath(String normOsRelPath) {
    final first = normOsRelPath.split('/').first;
    return first == FileVaultLayout.internalDirName ||
        normOsRelPath == FileVaultLayout.vaultJsonFileName ||
        FileVaultLayout.isReservedRootEntry(normOsRelPath);
  }

  static bool _isNestedVaultDir(Directory dir) {
    final probe = FileVaultMetaStore.probeSync(
      File(pathJoin(dir.path, FileVaultLayout.vaultJsonFileName)),
    );
    return probe.marksVaultRoot;
  }

  static bool _isDirPrivate(
    FileVault vault,
    String folderOsRelPath, {
    required Set<String> privatePrefixes,
  }) {
    if (privatePrefixes.contains('')) {
      return true;
    }
    final key = canonicalKey(toLogicalRelPath(folderOsRelPath));
    if (privatePrefixes.contains(key)) {
      return true;
    }
    for (final prefix in privatePrefixes) {
      if (prefix.isNotEmpty && key.startsWith('$prefix/')) {
        return true;
      }
    }
    return FileSystemEntity.typeSync(
          vault.layout.absolutePathOf(
            '$folderOsRelPath/${FileVaultLayout.privateFolderMarker}',
          ),
          followLinks: false,
        ) ==
        FileSystemEntityType.file;
  }

  static String _normalizeRel(String raw) =>
      raw.replaceAll(r'\', '/').split('/').where((s) => s.isNotEmpty).join('/');

  void _safeNotify() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    workspace.removeListener(_onDependencyChanged);
    workspace.fileWorkspace.removeListener(_onDependencyChanged);
    workspace.fileWorkspace.explorer.removeListener(_onDependencyChanged);
    workspace.sync.removeListener(_onDependencyChanged);
    super.dispose();
  }
}
