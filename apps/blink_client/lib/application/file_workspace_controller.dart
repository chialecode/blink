import 'dart:async';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:blink_client/application/file_explorer_controller.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';

/// Filter category for the M5 Media (`媒体`) mode sidebar (`docs/ui.md` §4.5).
enum FileMediaFilter { all, image, video, audio, unreferenced }

/// Lightweight action toast displayed at the bottom of the desktop shell
/// (e.g. rename/move `撤销`, trash `还原`, quick capture `"已存入小记" + 查看`).
@immutable
class FileActionToast {
  const FileActionToast({
    required this.id,
    required this.message,
    this.actionLabel,
    this.onAction,
    this.isError = false,
  });

  final int id;
  final String message;
  final String? actionLabel;
  final Future<void> Function()? onAction;
  final bool isError;
}

/// One open file tab inside the generalized `44px` multi-tab workbench
/// (`DEC-035`, `docs/ui.md` §4.5).
@immutable
class OpenFileTab {
  const OpenFileTab({
    required this.fileId,
    required this.record,
    required this.openerId,
    required this.isPrivate,
    this.externalReloadVersion = 0,
    this.externalReloadNotice,
    this.pendingJumpLineIndex,
    this.jumpRequestVersion = 0,
  });

  final String fileId;
  final VaultFileRecord record;
  final String openerId;
  final bool isPrivate;
  final int externalReloadVersion;
  final String? externalReloadNotice;

  /// Optional 0-based Markdown line index requested for jump-to-source
  /// navigation (matches `DerivedFileTask.lineIndex`).
  final int? pendingJumpLineIndex;

  /// Monotonic version counter bumped on each explicit jump request so
  /// re-jumping to an already-open tab or the same line triggers the editor.
  final int jumpRequestVersion;

  String get osRelPath => record.osRelPath;
  String get relPath => record.relPath;
  VaultFileKind get kind => record.kind;

  String get displayName {
    final slash = record.relPath.lastIndexOf('/');
    final base = slash < 0
        ? record.relPath
        : record.relPath.substring(slash + 1);
    return FileTreeNode.formatDisplayName(base, isFile: true);
  }

  OpenFileTab copyWith({
    VaultFileRecord? record,
    String? openerId,
    bool? isPrivate,
    int? externalReloadVersion,
    String? externalReloadNotice,
    bool clearExternalReloadNotice = false,
    int? pendingJumpLineIndex,
    bool clearPendingJumpLineIndex = false,
    int? jumpRequestVersion,
  }) => OpenFileTab(
    fileId: fileId,
    record: record ?? this.record,
    openerId: openerId ?? this.openerId,
    isPrivate: isPrivate ?? this.isPrivate,
    externalReloadVersion: externalReloadVersion ?? this.externalReloadVersion,
    externalReloadNotice: clearExternalReloadNotice
        ? null
        : (externalReloadNotice ?? this.externalReloadNotice),
    pendingJumpLineIndex: clearPendingJumpLineIndex
        ? null
        : (pendingJumpLineIndex ?? this.pendingJumpLineIndex),
    jumpRequestVersion: jumpRequestVersion ?? this.jumpRequestVersion,
  );
}

/// View item for Blinks (`小记`) derived from `<blinksDir>/**/*.md`.
@immutable
class FileBlinkItem {
  const FileBlinkItem({
    required this.record,
    required this.bodyMd,
    required this.isPrivate,
    required this.createdAtLocal,
    required this.tags,
  });

  final VaultFileRecord record;
  final String bodyMd;
  final bool isPrivate;
  final DateTime createdAtLocal;
  final List<String> tags;
}

/// View item for Notes (`笔记`) derived from non-blink Markdown/text files.
@immutable
class FileNoteItem {
  const FileNoteItem({
    required this.record,
    required this.displayTitle,
    required this.folderDisplayPath,
    required this.snippet,
    required this.isPrivate,
    required this.tags,
  });

  final VaultFileRecord record;
  final String displayTitle;
  final String folderDisplayPath;
  final String snippet;
  final bool isPrivate;
  final List<String> tags;
}

/// Coordinates format 2 [FileVault] state across File Explorer, generalized
/// multi-tab workbench, file operations (create/rename/move/copy/trash/import/
/// private-folder/undo), mode queries (Blinks/Notes/Tasks/Media/Search),
/// quick-capture draft persistence, and OS shell integration (`DEC-037`).
class FileWorkspaceController extends ChangeNotifier {
  FileWorkspaceController({
    required this.lifecycle,
    required this.filePicker,
    required this.shellLauncher,
    required this.openerRegistry,
    this.onBanner,
  }) : explorer = FileExplorerController(
         showHiddenFiles: lifecycle.settings.showHiddenFiles,
         showFolderNotesInTree: lifecycle.settings.showFolderNotesInTree,
       ) {
    lifecycle.addListener(_onLifecycleSettingsChanged);
  }

  static const int maxRecentFiles = 8;
  static const BfmEngine _bfm = BfmEngine();

  final DesktopLifecycleController lifecycle;
  final BlinkFilePicker filePicker;
  final OsShellLauncher shellLauncher;
  final FileOpenerRegistry openerRegistry;
  final FileExplorerController explorer;
  final void Function(String message, {bool isError})? onBanner;

  FileVault? _vault;
  bool _isDisposed = false;
  bool _savingVaultRules = false;
  int _vaultRulesRevision = 0;
  StreamSubscription<ScanReport>? _reconcileSub;
  StreamSubscription<DerivationReport>? _derivationSub;
  StreamSubscription<VaultRulesConfig>? _rulesSub;

  // Multi-tab & Recent Files state (preserved across left-rail mode switches).
  final List<OpenFileTab> _openTabs = <OpenFileTab>[];
  String? _activeTabFileId;
  final List<VaultFileRecord> _recentFiles = <VaultFileRecord>[];

  // Mode view caches derived from the single vault_files index.
  List<FileBlinkItem> _allBlinks = const <FileBlinkItem>[];
  List<FileNoteItem> _allNotes = const <FileNoteItem>[];
  List<DerivedFileTask> _allTasks = const <DerivedFileTask>[];
  List<VaultFileRecord> _allMedia = const <VaultFileRecord>[];
  Set<String> _unreferencedMediaIds = const <String>{};
  List<TrashItem> _trashItems = const <TrashItem>[];
  List<VaultFileRecord> _workspaceMetaDocs = const <VaultFileRecord>[];

  // Media mode filters.
  FileMediaFilter _mediaFilter = FileMediaFilter.all;
  String? _mediaFolderFilter;

  // Task mode filters (format 2).
  TaskStatus? _taskStatusFilter;
  PrivacyLevel? _taskPrivacyFilter;

  // Undo & Toast state.
  MoveBatchUndoHandle? _lastMoveUndoHandle;
  FileActionToast? _activeToast;
  int _toastCounter = 0;

  // Quick capture overlay state (preserved across Esc close).
  bool _quickCaptureOpen = false;
  String _quickCaptureDraftText = '';
  bool _quickCapturePrivate = false;

  // Track which tab file IDs currently have unsaved edits in their editor.
  final Set<String> _dirtyTabFileIds = <String>{};

  // Refresh coalescing + per-file parse caches (Fix #10).
  bool _refreshInFlight = false;
  bool _refreshQueued = false;
  Completer<void>? _currentRefreshCompleter;
  Completer<void>? _queuedRefreshCompleter;
  final Map<String, _CachedFileBlink> _blinkCache =
      <String, _CachedFileBlink>{};
  final Map<String, _CachedFileNote> _noteCache = <String, _CachedFileNote>{};

  FileVault? get vault => _vault;
  bool get hasOpenVault => _vault != null && _vault!.isOpen;

  List<OpenFileTab> get openTabs => List<OpenFileTab>.unmodifiable(_openTabs);
  String? get activeTabFileId => _activeTabFileId;
  OpenFileTab? get activeTab {
    final id = _activeTabFileId;
    if (id == null) {
      return null;
    }
    for (final tab in _openTabs) {
      if (tab.fileId == id) {
        return tab;
      }
    }
    return null;
  }

  List<VaultFileRecord> get recentFiles =>
      List<VaultFileRecord>.unmodifiable(_recentFiles);

  List<FileBlinkItem> get allBlinks => _allBlinks;
  List<FileNoteItem> get allNotes => _allNotes;
  List<DerivedFileTask> get allTasks => _allTasks;
  List<VaultFileRecord> get allMedia => _allMedia;
  Set<String> get unreferencedMediaIds => _unreferencedMediaIds;
  List<TrashItem> get trashItems => _trashItems;

  /// Active Layer 2 workspace meta docs / AI-rule files present in the vault.
  List<VaultFileRecord> get workspaceMetaDocs => _workspaceMetaDocs;

  /// Active declarative rules loaded from `<BLINK_VAULT_DIR>/.blink-rules.json`.
  VaultRulesConfig get vaultRules =>
      _vault?.rules ?? VaultRulesConfig.defaults();

  /// Non-null when `.blink-rules.json` on disk was unreadable or invalid.
  String? get vaultRulesLoadError => _vault?.rulesLoadError;

  /// `true` while [saveVaultRules] is saving and incrementally reconciling.
  bool get isSavingVaultRules => _savingVaultRules;

  /// Monotonically incremented each time [saveVaultRules] completes.
  int get vaultRulesRevision => _vaultRulesRevision;

  /// Evaluates effective Layer 1 / Layer 2 scope flags for [relPath].
  VaultFileScope scopeForPath(String relPath, {bool isDirectory = false}) {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return VaultFileScope.normal;
    }
    return active.rulesMatcher.scopeForPath(relPath, isDirectory: isDirectory);
  }

  /// Atomically saves [next] to `<BLINK_VAULT_DIR>/.blink-rules.json` and
  /// triggers incremental convergence across tree, modes, search, links, and
  /// sync without touching user files on disk (`INV-01`, `INV-07`).
  Future<bool> saveVaultRules(VaultRulesConfig next) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      _emitBanner('请先打开文件即正本数据文件夹后再修改工作区规则。', isError: true);
      return false;
    }
    if (_savingVaultRules) {
      return false;
    }
    _savingVaultRules = true;
    _safeNotify();
    try {
      await active.saveRules(next);
      await refreshAll();
      _vaultRulesRevision += 1;
      showToast('已保存工作区规则（${FileVaultLayout.rulesFileName}）');
      return true;
    } on BlinkException catch (error) {
      _emitBanner(error.message, isError: true);
      return false;
    } catch (error) {
      _emitBanner('保存工作区规则失败：$error', isError: true);
      return false;
    } finally {
      _savingVaultRules = false;
      _safeNotify();
    }
  }

  FileMediaFilter get mediaFilter => _mediaFilter;
  String? get mediaFolderFilter => _mediaFolderFilter;
  TaskStatus? get taskStatusFilter => _taskStatusFilter;
  PrivacyLevel? get taskPrivacyFilter => _taskPrivacyFilter;

  MoveBatchUndoHandle? get lastMoveUndoHandle => _lastMoveUndoHandle;
  FileActionToast? get activeToast => _activeToast;

  bool get quickCaptureOpen => _quickCaptureOpen;
  String get quickCaptureDraftText => _quickCaptureDraftText;
  bool get quickCapturePrivate => _quickCapturePrivate;

  /// Marks whether [fileId] currently has unsaved in-memory edits so external
  /// changes do not silently overwrite dirty buffers (`docs/ui.md` §4.5).
  void setTabDirty(String fileId, bool dirty) {
    if (dirty) {
      _dirtyTabFileIds.add(fileId);
    } else {
      _dirtyTabFileIds.remove(fileId);
    }
  }

  bool isTabDirty(String fileId) => _dirtyTabFileIds.contains(fileId);

  void openQuickCapture() {
    if (_quickCaptureOpen) {
      return;
    }
    _quickCaptureOpen = true;
    _safeNotify();
  }

  void closeQuickCapture() {
    if (!_quickCaptureOpen) {
      return;
    }
    _quickCaptureOpen = false;
    _safeNotify();
  }

  void updateQuickCaptureDraft({String? text, bool? isPrivate}) {
    var changed = false;
    if (text != null && text != _quickCaptureDraftText) {
      _quickCaptureDraftText = text;
      changed = true;
    }
    if (isPrivate != null && isPrivate != _quickCapturePrivate) {
      _quickCapturePrivate = isPrivate;
      changed = true;
    }
    if (changed) {
      _safeNotify();
    }
  }

  void clearQuickCaptureDraft() {
    _quickCaptureDraftText = '';
    _quickCapturePrivate = false;
    _safeNotify();
  }

  void showToast(
    String message, {
    String? actionLabel,
    Future<void> Function()? onAction,
    bool isError = false,
  }) {
    _activeToast = FileActionToast(
      id: ++_toastCounter,
      message: message,
      actionLabel: actionLabel,
      onAction: onAction,
      isError: isError,
    );
    _safeNotify();
  }

  void clearToast() {
    if (_activeToast == null) {
      return;
    }
    _activeToast = null;
    _safeNotify();
  }

  void _emitBanner(String message, {bool isError = false}) {
    onBanner?.call(message, isError: isError);
  }

  /// Attaches a live format 2 [FileVault], scans disk, starts watcher (unless
  /// quiet), and populates explorer + mode caches.
  Future<void> attachVault(FileVault? vault, {bool startWatcher = true}) async {
    await _reconcileSub?.cancel();
    await _derivationSub?.cancel();
    await _rulesSub?.cancel();
    _reconcileSub = null;
    _derivationSub = null;
    _rulesSub = null;

    _vault = vault;
    _openTabs.clear();
    _activeTabFileId = null;
    _recentFiles.clear();
    _dirtyTabFileIds.clear();
    _blinkCache.clear();
    _noteCache.clear();
    _lastMoveUndoHandle = null;
    _activeToast = null;
    _mediaFilter = FileMediaFilter.all;
    _mediaFolderFilter = null;
    _taskStatusFilter = null;
    _taskPrivacyFilter = null;

    if (vault == null || !vault.isOpen) {
      _allBlinks = const <FileBlinkItem>[];
      _allNotes = const <FileNoteItem>[];
      _allTasks = const <DerivedFileTask>[];
      _allMedia = const <VaultFileRecord>[];
      _unreferencedMediaIds = const <String>{};
      _trashItems = const <TrashItem>[];
      _workspaceMetaDocs = const <VaultFileRecord>[];
      explorer.bindVault(null);
      _safeNotify();
      return;
    }

    vault.repository.folders = lifecycle.settings.fileVaultFolders;
    await vault.writer.recoverPendingDrafts();
    await vault.scanAndDerive();

    explorer.bindVault(
      vault,
      showHiddenFiles: lifecycle.settings.showHiddenFiles,
      showFolderNotesInTree: lifecycle.settings.showFolderNotesInTree,
    );

    _reconcileSub = vault.reconcileReports.listen(
      _onExternalReconcileReport,
      onError: (_) {},
    );
    _derivationSub = vault.derivationReports.listen(
      (_) => unawaited(refreshAll()),
      onError: (_) {},
    );
    _rulesSub = vault.rulesChanges.listen(
      (_) => unawaited(refreshAll()),
      onError: (_) {},
    );

    if (startWatcher && !lifecycle.isQuiet) {
      try {
        await vault.startWatching();
      } catch (_) {
        // Non-fatal: watcher failures degrade gracefully to focus/manual scans.
      }
    }

    await refreshAll();
  }

  void _onLifecycleSettingsChanged() {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final nextFolders = lifecycle.settings.fileVaultFolders;
    final foldersChanged =
        active.repository.folders.blinksDir != nextFolders.blinksDir ||
        active.repository.folders.notesDir != nextFolders.notesDir ||
        active.repository.folders.attachmentsDir !=
            nextFolders.attachmentsDir ||
        active.repository.folders.attachmentPlacement !=
            nextFolders.attachmentPlacement ||
        active.repository.folders.attachmentLinkStyle !=
            nextFolders.attachmentLinkStyle;
    if (foldersChanged) {
      active.repository.folders = nextFolders;
      unawaited(refreshAll());
    }
    if (explorer.showHiddenFiles != lifecycle.settings.showHiddenFiles) {
      explorer.setShowHiddenFiles(lifecycle.settings.showHiddenFiles);
    }
    if (explorer.showFolderNotesInTree !=
        lifecycle.settings.showFolderNotesInTree) {
      explorer.setShowFolderNotesInTree(
        lifecycle.settings.showFolderNotesInTree,
      );
    }
  }

  void _onExternalReconcileReport(ScanReport report) {
    if (_isDisposed) {
      return;
    }
    final externalChanges =
        report.added + report.modified + report.moved + report.deleted;
    if (externalChanges > 0) {
      explorer.setPendingExternalChangeCount(
        explorer.pendingExternalChangeCount + externalChanges,
      );
    }

    // Handle externally modified open tabs (`docs/ui.md` §4.5).
    for (final fileId in report.modifiedFileIds) {
      final idx = _openTabs.indexWhere((t) => t.fileId == fileId);
      if (idx < 0) {
        continue;
      }
      final updated = _vault?.repository.getFile(fileId);
      if (updated == null) {
        continue;
      }
      if (!_dirtyTabFileIds.contains(fileId)) {
        _openTabs[idx] = _openTabs[idx].copyWith(
          record: updated,
          externalReloadVersion: _openTabs[idx].externalReloadVersion + 1,
          externalReloadNotice: '已载入外部修改',
        );
      }
    }

    unawaited(refreshAll());
  }

  /// Refreshes explorer tree, open tab metadata, recent files, and all mode
  /// caches from the single `vault_files` index.
  ///
  /// Concurrent calls coalesce cleanly into at most one in-flight pass plus
  /// one queued follow-up pass, reusing parsed Markdown caches for unchanged
  /// files.
  Future<void> refreshAll() async {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return;
    }
    if (_refreshInFlight) {
      _refreshQueued = true;
      _queuedRefreshCompleter ??= Completer<void>();
      return _queuedRefreshCompleter!.future;
    }
    _refreshInFlight = true;
    _currentRefreshCompleter = Completer<void>();
    try {
      while (true) {
        _refreshQueued = false;
        final passCompleter = _currentRefreshCompleter!;
        await _runRefreshPass();
        if (!passCompleter.isCompleted) {
          passCompleter.complete();
        }
        if (!_refreshQueued || _isDisposed) {
          break;
        }
        _currentRefreshCompleter = _queuedRefreshCompleter ?? Completer<void>();
        _queuedRefreshCompleter = null;
      }
    } finally {
      _refreshInFlight = false;
      _refreshQueued = false;
      if (_currentRefreshCompleter != null &&
          !_currentRefreshCompleter!.isCompleted) {
        _currentRefreshCompleter!.complete();
      }
      if (_queuedRefreshCompleter != null &&
          !_queuedRefreshCompleter!.isCompleted) {
        _queuedRefreshCompleter!.complete();
      }
      _currentRefreshCompleter = null;
      _queuedRefreshCompleter = null;
    }
  }

  Future<void> _runRefreshPass() async {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return;
    }

    explorer.reloadAllLoaded();
    _reconcileTabsAndRecent(active);

    // Blinks (reuse parsed cache when sha256/path/mtime/size all match).
    final blinkRecords = active.repository.listBlinks();
    final blinkPrivacy = active.privacy.getPrivacyMap(
      blinkRecords.map((r) => r.fileId),
    );
    final activeBlinkIds = <String>{};
    final blinkItems = <FileBlinkItem>[];
    for (final rec in blinkRecords) {
      if (_isDisposed || !identical(_vault, active) || !active.isOpen) {
        return;
      }
      activeBlinkIds.add(rec.fileId);
      final cached = _blinkCache[rec.fileId];
      final String body;
      final List<String> tags;
      if (cached != null &&
          rec.contentSha256 != null &&
          cached.contentSha256 == rec.contentSha256 &&
          cached.osRelPath == rec.osRelPath &&
          cached.mtimeMs == rec.mtimeMs &&
          cached.byteSize == rec.byteSize) {
        body = cached.bodyMd;
        tags = cached.tags;
      } else {
        var readBody = '';
        try {
          readBody = await active.repository.readFileText(rec.fileId);
        } catch (_) {}
        final extracted = _bfm.extractForIndex(readBody);
        body = readBody;
        tags = List<String>.unmodifiable(extracted.document.tags);
        if (rec.contentSha256 != null) {
          _blinkCache[rec.fileId] = _CachedFileBlink(
            osRelPath: rec.osRelPath,
            mtimeMs: rec.mtimeMs,
            byteSize: rec.byteSize,
            contentSha256: rec.contentSha256,
            bodyMd: body,
            tags: tags,
          );
        } else {
          _blinkCache.remove(rec.fileId);
        }
      }
      final parsedCreated =
          DateTime.tryParse(rec.createdAt)?.toLocal() ??
          DateTime.fromMillisecondsSinceEpoch(rec.mtimeMs).toLocal();
      blinkItems.add(
        FileBlinkItem(
          record: rec,
          bodyMd: body,
          isPrivate: blinkPrivacy[rec.fileId]?.isPrivate ?? false,
          createdAtLocal: parsedCreated,
          tags: tags,
        ),
      );
    }
    _blinkCache.removeWhere((id, _) => !activeBlinkIds.contains(id));

    // Notes (reuse parsed snippet/tags cache when sha256/path/mtime/size match).
    if (_isDisposed || !identical(_vault, active) || !active.isOpen) {
      return;
    }
    final noteRecords = active.repository.listNotes();
    final notePrivacy = active.privacy.getPrivacyMap(
      noteRecords.map((r) => r.fileId),
    );
    final activeNoteIds = <String>{};
    final noteItems = <FileNoteItem>[];
    for (final rec in noteRecords) {
      if (_isDisposed || !identical(_vault, active) || !active.isOpen) {
        return;
      }
      activeNoteIds.add(rec.fileId);
      final cached = _noteCache[rec.fileId];
      final String snippet;
      final List<String> tags;
      if (cached != null &&
          rec.contentSha256 != null &&
          cached.contentSha256 == rec.contentSha256 &&
          cached.osRelPath == rec.osRelPath &&
          cached.mtimeMs == rec.mtimeMs &&
          cached.byteSize == rec.byteSize) {
        snippet = cached.snippet;
        tags = cached.tags;
      } else {
        var body = '';
        try {
          body = await active.repository.readFileText(rec.fileId);
        } catch (_) {}
        final extracted = _bfm.extractForIndex(body);
        final plain = extracted.plainText
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        snippet = plain.length > 120 ? '${plain.substring(0, 120)}…' : plain;
        tags = List<String>.unmodifiable(extracted.document.tags);
        if (rec.contentSha256 != null) {
          _noteCache[rec.fileId] = _CachedFileNote(
            osRelPath: rec.osRelPath,
            mtimeMs: rec.mtimeMs,
            byteSize: rec.byteSize,
            contentSha256: rec.contentSha256,
            snippet: snippet,
            tags: tags,
          );
        } else {
          _noteCache.remove(rec.fileId);
        }
      }
      final slash = rec.relPath.lastIndexOf('/');
      final baseName = slash < 0
          ? rec.relPath
          : rec.relPath.substring(slash + 1);
      final folderDisplay = slash < 0 ? '根目录' : rec.relPath.substring(0, slash);
      final fallbackName = FileTreeNode.formatDisplayName(
        baseName,
        isFile: true,
      );
      final title = (rec.title != null && rec.title!.trim().isNotEmpty)
          ? rec.title!.trim()
          : fallbackName;
      noteItems.add(
        FileNoteItem(
          record: rec,
          displayTitle: title,
          folderDisplayPath: folderDisplay,
          snippet: snippet,
          isPrivate: notePrivacy[rec.fileId]?.isPrivate ?? false,
          tags: tags,
        ),
      );
    }
    _noteCache.removeWhere((id, _) => !activeNoteIds.contains(id));

    if (_isDisposed || !identical(_vault, active) || !active.isOpen) {
      return;
    }

    // Tasks
    final filteredTasks = _queryFilteredTasks(active);

    // Media
    final media = active.repository.listMedia();
    final unrefMedia = active.repository.listMedia(onlyUnreferenced: true);

    // Trash
    final trash = active.trash.listItems();

    // Workspace meta docs / AI rules
    final metaDocs = active.repository.listWorkspaceMetaDocs();

    if (_isDisposed || !identical(_vault, active) || !active.isOpen) {
      return;
    }
    _allBlinks = List<FileBlinkItem>.unmodifiable(blinkItems);
    _allNotes = List<FileNoteItem>.unmodifiable(noteItems);
    _allTasks = List<DerivedFileTask>.unmodifiable(filteredTasks);
    _allMedia = List<VaultFileRecord>.unmodifiable(media);
    _unreferencedMediaIds = Set<String>.unmodifiable(
      unrefMedia.map((r) => r.fileId),
    );
    _trashItems = List<TrashItem>.unmodifiable(trash);
    _workspaceMetaDocs = List<VaultFileRecord>.unmodifiable(metaDocs);
    _safeNotify();
  }

  List<DerivedFileTask> _queryFilteredTasks(FileVault active) {
    final tasks = active.repository.listTasks(
      statuses: _taskStatusFilter == null
          ? null
          : <TaskStatus>[_taskStatusFilter!],
      scope: PrivacyScope.localWithPrivate,
    );
    return _taskPrivacyFilter == PrivacyLevel.private
        ? tasks.where((t) => t.isPrivate).toList(growable: false)
        : tasks;
  }

  void _refreshTasksOnly() {
    final active = _vault;
    if (active == null || !active.isOpen || _isDisposed) {
      return;
    }
    _allTasks = List<DerivedFileTask>.unmodifiable(_queryFilteredTasks(active));
    _safeNotify();
  }

  void _reconcileTabsAndRecent(FileVault active) {
    final tabIds = _openTabs.map((t) => t.fileId).toList(growable: false);
    final privMap = active.privacy.getPrivacyMap(tabIds);
    final nextTabs = <OpenFileTab>[];
    for (final tab in _openTabs) {
      final latest = active.repository.getFile(tab.fileId);
      if (latest == null || latest.isDeleted) {
        continue;
      }
      final opener = openerRegistry.resolveOpener(
        latest,
        preferredId: tab.openerId,
      );
      nextTabs.add(
        tab.copyWith(
          record: latest,
          openerId: opener.id,
          isPrivate: privMap[latest.fileId]?.isPrivate ?? false,
        ),
      );
    }
    _openTabs
      ..clear()
      ..addAll(nextTabs);

    if (_activeTabFileId != null &&
        !_openTabs.any((t) => t.fileId == _activeTabFileId)) {
      _activeTabFileId = _openTabs.isEmpty ? null : _openTabs.first.fileId;
    }
    explorer.setActiveFilePath(activeTab?.osRelPath, reveal: false);

    final nextRecent = <VaultFileRecord>[];
    for (final item in _recentFiles) {
      final latest = active.repository.getFile(item.fileId);
      if (latest != null &&
          !latest.isDeleted &&
          !nextRecent.any((r) => r.fileId == latest.fileId)) {
        nextRecent.add(latest);
      }
    }
    _recentFiles
      ..clear()
      ..addAll(nextRecent.take(maxRecentFiles));
  }

  // ---------------------------------------------------------------------------
  // Multi-tab workbench & Recent Files (`DEC-035`, `docs/ui.md` §4.5)
  // ---------------------------------------------------------------------------

  /// Opens [fileId] in the generalized multi-tab bar without duplicating an
  /// already-open tab. Updates `最近打开` (max 8) and highlights in the tree.
  ///
  /// When [targetLineIndex] (0-based Markdown line index) is provided, records
  /// it on the tab and bumps [OpenFileTab.jumpRequestVersion] even if the tab
  /// is already open so the editor jumps/scrolls to the target line.
  OpenFileTab? openFile(
    String fileId, {
    String? openerId,
    bool activate = true,
    bool revealInTree = true,
    int? targetLineIndex,
  }) {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return null;
    }
    final record = active.repository.getFile(fileId);
    if (record == null || record.isDeleted) {
      _emitBanner('找不到对应文件，可能已被移动或删除。', isError: true);
      return null;
    }
    final clampedLine = targetLineIndex == null
        ? null
        : (targetLineIndex < 0 ? 0 : targetLineIndex);
    final isPriv = active.privacy.getPrivacy(record.fileId).isPrivate;
    final existingIdx = _openTabs.indexWhere((t) => t.fileId == record.fileId);
    final OpenFileTab tab;
    if (existingIdx >= 0) {
      final existing = _openTabs[existingIdx];
      final resolvedOpener = openerRegistry.resolveOpener(
        record,
        preferredId: openerId ?? existing.openerId,
      );
      tab = existing.copyWith(
        record: record,
        openerId: resolvedOpener.id,
        isPrivate: isPriv,
        pendingJumpLineIndex: clampedLine,
        jumpRequestVersion: clampedLine != null
            ? existing.jumpRequestVersion + 1
            : existing.jumpRequestVersion,
      );
      _openTabs[existingIdx] = tab;
    } else {
      final resolvedOpener = openerRegistry.resolveOpener(
        record,
        preferredId: openerId,
      );
      tab = OpenFileTab(
        fileId: record.fileId,
        record: record,
        openerId: resolvedOpener.id,
        isPrivate: isPriv,
        pendingJumpLineIndex: clampedLine,
        jumpRequestVersion: clampedLine != null ? 1 : 0,
      );
      _openTabs.add(tab);
    }

    if (activate) {
      _activeTabFileId = tab.fileId;
      _recordRecentFile(record);
      explorer.setActiveFilePath(record.osRelPath, reveal: revealInTree);
    }
    _safeNotify();
    return tab;
  }

  /// Opens a file by vault-relative [osRelPath]. If the file exists on disk
  /// (e.g. a newly visible hidden file) and is not yet indexed, indexes it
  /// cleanly first.
  Future<OpenFileTab?> openFileByPath(
    String osRelPath, {
    String? openerId,
    bool activate = true,
    bool revealInTree = true,
    int? targetLineIndex,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return null;
    }
    final norm = _normalizeRel(osRelPath);
    if (norm.isEmpty ||
        FileVaultLayout.isReservedRootEntry(norm) ||
        FileVaultLayout.isRulesFilePath(norm) ||
        FileVaultLayout.isPrivateMarkerPath(norm)) {
      _emitBanner('系统控制文件（$norm）请在「设置 → 文件与文件夹」中管理。', isError: false);
      return null;
    }
    if (active.rulesMatcher.isIgnored(norm, isDirectory: false)) {
      _emitBanner(
        '该文件命中工作区完全忽略规则（$norm），无法在 BLINK 内打开；如需访问请在设置中停用对应忽略规则。',
        isError: false,
      );
      return null;
    }
    var record = active.index.activeByOsRelPath(norm);
    if (record == null) {
      final diskFile = active.layout.fileOf(norm);
      if (!diskFile.existsSync()) {
        _emitBanner('磁盘上找不到该文件：$norm', isError: true);
        return null;
      }
      final stat = diskFile.statSync();
      record = active.index.insert(
        NewVaultFile(
          osRelPath: norm,
          byteSize: stat.size,
          mtimeMs: stat.modified.millisecondsSinceEpoch,
        ),
      );
      await active.derivations.deriveFile(record.fileId);
    }
    return openFile(
      record.fileId,
      openerId: openerId,
      activate: activate,
      revealInTree: revealInTree,
      targetLineIndex: targetLineIndex,
    );
  }

  /// Reloads an open tab's backing Markdown/text editor content from disk if
  /// [fileId] is currently open and has no conflicting dirty edits.
  ///
  /// Used when in-app mutations outside the editor (such as toggling a task
  /// checkbox from Tasks or Blinks mode) write to disk while that note is open
  /// in a tab. Dirty tabs are left untouched so unsaved user edits are never
  /// silently overwritten.
  Future<void> reloadOpenTabFromDiskIfOpen(
    String fileId, {
    String? notice,
  }) async {
    final active = _vault;
    if (_isDisposed || active == null || !active.isOpen) {
      return;
    }
    final idx = _openTabs.indexWhere((t) => t.fileId == fileId);
    if (idx < 0) {
      return;
    }
    if (_dirtyTabFileIds.contains(fileId)) {
      return;
    }
    final latest = active.repository.getFile(fileId);
    if (latest == null || latest.isDeleted) {
      return;
    }
    final isPriv = active.privacy.getPrivacy(latest.fileId).isPrivate;
    final current = _openTabs[idx];
    _openTabs[idx] = current.copyWith(
      record: latest,
      isPrivate: isPriv,
      externalReloadVersion: current.externalReloadVersion + 1,
      externalReloadNotice: notice,
      clearExternalReloadNotice: notice == null,
    );
    _safeNotify();
  }

  void switchTabOpener(String fileId, String openerId) {
    final idx = _openTabs.indexWhere((t) => t.fileId == fileId);
    if (idx < 0) {
      return;
    }
    final tab = _openTabs[idx];
    final resolved = openerRegistry.resolveOpener(
      tab.record,
      preferredId: openerId,
    );
    if (tab.openerId == resolved.id) {
      return;
    }
    _openTabs[idx] = tab.copyWith(openerId: resolved.id);
    _safeNotify();
  }

  void dismissTabExternalNotice(String fileId) {
    final idx = _openTabs.indexWhere((t) => t.fileId == fileId);
    if (idx < 0 || _openTabs[idx].externalReloadNotice == null) {
      return;
    }
    _openTabs[idx] = _openTabs[idx].copyWith(clearExternalReloadNotice: true);
    _safeNotify();
  }

  void closeTab(String fileId) {
    final idx = _openTabs.indexWhere((t) => t.fileId == fileId);
    if (idx < 0) {
      return;
    }
    _openTabs.removeAt(idx);
    _dirtyTabFileIds.remove(fileId);
    if (_activeTabFileId == fileId) {
      if (_openTabs.isEmpty) {
        _activeTabFileId = null;
        explorer.setActiveFilePath(null, reveal: false);
      } else {
        final nextIdx = idx < _openTabs.length ? idx : _openTabs.length - 1;
        _activeTabFileId = _openTabs[nextIdx].fileId;
        explorer.setActiveFilePath(_openTabs[nextIdx].osRelPath, reveal: false);
      }
    }
    _safeNotify();
  }

  void closeOtherTabs(String keepFileId) {
    final keepIdx = _openTabs.indexWhere((t) => t.fileId == keepFileId);
    if (keepIdx < 0) {
      return;
    }
    final kept = _openTabs[keepIdx];
    _openTabs
      ..clear()
      ..add(kept);
    _dirtyTabFileIds.removeWhere((id) => id != keepFileId);
    _activeTabFileId = kept.fileId;
    explorer.setActiveFilePath(kept.osRelPath, reveal: false);
    _safeNotify();
  }

  void closeTabsToRight(String fileId) {
    final idx = _openTabs.indexWhere((t) => t.fileId == fileId);
    if (idx < 0 || idx >= _openTabs.length - 1) {
      return;
    }
    final removedIds = _openTabs.sublist(idx + 1).map((t) => t.fileId).toSet();
    _openTabs.removeRange(idx + 1, _openTabs.length);
    _dirtyTabFileIds.removeAll(removedIds);
    if (_activeTabFileId != null && removedIds.contains(_activeTabFileId)) {
      _activeTabFileId = fileId;
      explorer.setActiveFilePath(_openTabs[idx].osRelPath, reveal: false);
    }
    _safeNotify();
  }

  void cycleTab({bool reverse = false}) {
    if (_openTabs.length <= 1) {
      return;
    }
    final currentIdx = _activeTabFileId == null
        ? -1
        : _openTabs.indexWhere((t) => t.fileId == _activeTabFileId);
    final int nextIdx;
    if (currentIdx < 0) {
      nextIdx = reverse ? _openTabs.length - 1 : 0;
    } else if (reverse) {
      nextIdx = (currentIdx - 1 + _openTabs.length) % _openTabs.length;
    } else {
      nextIdx = (currentIdx + 1) % _openTabs.length;
    }
    final next = _openTabs[nextIdx];
    _activeTabFileId = next.fileId;
    _recordRecentFile(next.record);
    explorer.setActiveFilePath(next.osRelPath, reveal: true);
    _safeNotify();
  }

  void _recordRecentFile(VaultFileRecord record) {
    _recentFiles.removeWhere((r) => r.fileId == record.fileId);
    _recentFiles.insert(0, record);
    if (_recentFiles.length > maxRecentFiles) {
      _recentFiles.removeRange(maxRecentFiles, _recentFiles.length);
    }
  }

  /// Returns sibling files residing directly in the same folder as [file],
  /// optionally filtered by [kind], sorted deterministically by name.
  List<VaultFileRecord> siblingFilesFor(
    VaultFileRecord file, {
    VaultFileKind? kind,
  }) {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return const <VaultFileRecord>[];
    }
    final parent = parentFolderOf(file.osRelPath);
    final under = active.index.activeUnder(parent);
    final direct = <VaultFileRecord>[];
    for (final item in under) {
      if (parentFolderOf(item.osRelPath) != parent) {
        continue;
      }
      if (item.osRelPath == FileVaultLayout.privateFolderMarker ||
          item.osRelPath.endsWith('/${FileVaultLayout.privateFolderMarker}')) {
        continue;
      }
      if (kind != null && item.kind != kind) {
        continue;
      }
      direct.add(item);
    }
    direct.sort((a, b) => a.canonicalKey.compareTo(b.canonicalKey));
    return List<VaultFileRecord>.unmodifiable(direct);
  }

  // ---------------------------------------------------------------------------
  // File & Folder Operations (`docs/ui.md` §4.5, `docs/design/file-vault.md`)
  // ---------------------------------------------------------------------------

  Future<VaultFileRecord?> createNewNote({
    String? folderOsRelPath,
    String? title,
    String bodyMd = '',
    bool isPrivate = false,
    bool openInTab = true,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      _emitBanner('数据文件夹未就绪，无法新建笔记。', isError: true);
      return null;
    }
    try {
      final created = await active.repository.createNote(
        bodyMd: bodyMd,
        title: title,
        folderOsRelPath: folderOsRelPath,
        privacyLocked: isPrivate,
      );
      _checkWindowsPathBudget(active, created.osRelPath);
      await refreshAll();
      if (openInTab) {
        openFile(created.fileId, activate: true, revealInTree: true);
      } else {
        explorer.revealPath(created.osRelPath);
      }
      return created;
    } on BlinkException catch (error) {
      _emitBanner('新建笔记失败：${error.message}', isError: true);
      return null;
    } catch (error) {
      _emitBanner('新建笔记失败：$error', isError: true);
      return null;
    }
  }

  /// Opens an existing same-name folder note (`X/X.md`) for [folderOsRelPath],
  /// or creates it with default body `# X` when absent.
  Future<VaultFileRecord?> createOrOpenFolderNote(
    String folderOsRelPath, {
    bool openInTab = true,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      _emitBanner('数据文件夹未就绪，无法创建文件夹笔记。', isError: true);
      return null;
    }
    final norm = _normalizeRel(folderOsRelPath);
    if (norm.isEmpty) {
      _emitBanner('根目录不支持创建文件夹笔记。', isError: true);
      return null;
    }
    final expectedRel = folderNotePathForFolder(norm);
    if (expectedRel == null) {
      _emitBanner('当前目录不支持创建文件夹笔记。', isError: true);
      return null;
    }
    if (active.rulesMatcher.isIgnored(norm, isDirectory: true) ||
        active.rulesMatcher.isIgnored(expectedRel, isDirectory: false)) {
      _emitBanner(
        '该文件夹笔记路径命中工作区完全忽略规则（$expectedRel），无法创建或打开；如需使用请在「设置 → 文件与文件夹」中停用对应忽略规则。',
        isError: false,
      );
      return null;
    }
    try {
      var record = active.repository.findFolderNote(norm);
      if (record == null) {
        final diskFolderNoteRel = resolveFolderNoteOsRelPath(active, norm);
        if (diskFolderNoteRel != null &&
            !active.rulesMatcher.isIgnored(
              diskFolderNoteRel,
              isDirectory: false,
            )) {
          record = active.index.activeByOsRelPath(diskFolderNoteRel);
          if (record == null) {
            final diskFile = active.layout.fileOf(diskFolderNoteRel);
            if (diskFile.existsSync()) {
              final stat = diskFile.statSync();
              record = active.index.insert(
                NewVaultFile(
                  osRelPath: diskFolderNoteRel,
                  byteSize: stat.size,
                  mtimeMs: stat.modified.millisecondsSinceEpoch,
                  contentSha256:
                      active.rules.exceedsSyncFileSizeLimit(stat.size)
                      ? null
                      : sha256OfFileSync(diskFile),
                ),
              );
              await active.derivations.deriveFile(record.fileId);
              record = active.index.byId(record.fileId) ?? record;
            }
          }
        }
        if (record == null) {
          record = await active.repository.createFolderNote(norm);
          _checkWindowsPathBudget(active, record.osRelPath);
        }
      }
      explorer.expandFolder(norm);
      await refreshAll();
      if (openInTab) {
        openFile(record.fileId, activate: true, revealInTree: false);
      }
      return record;
    } on BlinkException catch (error) {
      _emitBanner('创建文件夹笔记失败：${error.message}', isError: true);
      return null;
    } catch (error) {
      _emitBanner('创建文件夹笔记失败：$error', isError: true);
      return null;
    }
  }

  Future<String?> createNewFolder({
    required String folderName,
    String? parentOsRelPath,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      _emitBanner('数据文件夹未就绪，无法新建文件夹。', isError: true);
      return null;
    }
    final sanitized = sanitizeFileName(folderName, fallback: '新建文件夹');
    final parent = _normalizeRel(parentOsRelPath ?? '');
    final existingSiblingKeys = _diskSiblingCanonicalKeys(active, parent);
    final finalName = dedupeName(
      sanitized,
      (candidate) => existingSiblingKeys.contains(
        canonicalKey(toLogicalRelPath(candidate)),
      ),
    );
    final rel = parent.isEmpty ? finalName : '$parent/$finalName';
    if (FileVaultLayout.isReservedRootEntry(rel)) {
      _emitBanner('该名称为系统保留名称，请换一个文件夹名。', isError: true);
      return null;
    }
    final abs = active.layout.absolutePathOf(rel);
    if (Platform.isWindows && exceedsWindowsPathBudget(abs)) {
      _emitBanner('提示：该路径在 Windows 上已超过 240 个字符，建议缩短文件夹名称。', isError: false);
    }
    try {
      await Directory(abs).create(recursive: true);
      if (parent.isNotEmpty) {
        explorer.expandFolder(parent);
      }
      explorer.reloadAllLoaded();
      explorer.revealPath(rel);
      return rel;
    } catch (error) {
      _emitBanner('新建文件夹失败：$error', isError: true);
      return null;
    }
  }

  /// Phase 1 of rename/move: precomputes file moves and affected Markdown links
  /// via `#70` `FileLinkService.planMove`.
  Future<RenameMovePlan?> planMove({
    required String fromOsRelPath,
    required String toOsRelPath,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return null;
    }
    final from = _normalizeRel(fromOsRelPath);
    final to = _normalizeRel(toOsRelPath);
    if (from.isEmpty || to.isEmpty) {
      _emitBanner('无效的目标路径。', isError: true);
      return null;
    }
    if (from == to) {
      return RenameMovePlan(
        fromOsRelPath: from,
        toOsRelPath: to,
        isDirectory: false,
        movedFiles: const <PlannedFileMove>[],
        rewrites: const <PlannedLinkRewrite>[],
      );
    }
    try {
      // Ensure a visible unindexed file is registered before planning move.
      final srcAbs = active.layout.absolutePathOf(from);
      final srcType = FileSystemEntity.typeSync(srcAbs, followLinks: false);
      if (srcType == FileSystemEntityType.file &&
          active.index.activeByOsRelPath(from) == null) {
        final stat = File(srcAbs).statSync();
        final inserted = active.index.insert(
          NewVaultFile(
            osRelPath: from,
            byteSize: stat.size,
            mtimeMs: stat.modified.millisecondsSinceEpoch,
          ),
        );
        await active.derivations.deriveFile(inserted.fileId);
      }
      return await active.links.planMove(fromOsRelPath: from, toOsRelPath: to);
    } on BlinkException catch (error) {
      _emitBanner('无法移动或重命名：${error.message}', isError: true);
      return null;
    } catch (error) {
      _emitBanner('无法移动或重命名：$error', isError: true);
      return null;
    }
  }

  /// Phase 2 of rename/move: executes [plan], optionally updating links,
  /// remaps tree/tabs/recent files, and surfaces a bottom `撤销` toast.
  Future<MoveBatchUndoHandle?> executeMove(
    RenameMovePlan plan, {
    required bool updateLinks,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return null;
    }
    if (plan.fromOsRelPath == plan.toOsRelPath) {
      return null;
    }
    try {
      final handle = await active.links.executeMove(
        plan,
        updateLinks: updateLinks,
      );
      _lastMoveUndoHandle = handle;
      _checkWindowsPathBudget(active, plan.toOsRelPath);
      explorer.remapMovedPrefix(
        plan.fromOsRelPath,
        plan.toOsRelPath,
        movedFiles: handle.movedFiles,
      );
      _bumpReloadVersionForRewrittenTabs(handle.rewrittenFiles);
      await refreshAll();

      final movedName = pathBasename(plan.toOsRelPath);
      final linkMsg = updateLinks && handle.rewrittenFiles.isNotEmpty
          ? '，已更新 ${handle.rewrittenFiles.length} 篇笔记里的链接'
          : '';
      showToast(
        '已移动至 $movedName$linkMsg',
        actionLabel: '撤销',
        onAction: undoLastMove,
      );
      return handle;
    } on BlinkException catch (error) {
      _emitBanner('移动或重命名失败：${error.message}', isError: true);
      return null;
    } catch (error) {
      _emitBanner('移动或重命名失败：$error', isError: true);
      return null;
    }
  }

  /// Phase 3 of rename/move: reverts the last move batch via `#70` `undoMove`.
  Future<bool> undoLastMove() async {
    final active = _vault;
    final handle = _lastMoveUndoHandle;
    if (active == null || !active.isOpen || handle == null) {
      return false;
    }
    try {
      await active.links.undoMove(handle);
      _lastMoveUndoHandle = null;
      explorer.remapMovedPrefix(
        handle.toOsRelPath,
        handle.fromOsRelPath,
        movedFiles: handle.movedFiles
            .map(
              (m) => PlannedFileMove(
                fileId: m.fileId,
                oldOsRelPath: m.newOsRelPath,
                newOsRelPath: m.oldOsRelPath,
                oldRelPath: m.newRelPath,
                newRelPath: m.oldRelPath,
              ),
            )
            .toList(growable: false),
      );
      _bumpReloadVersionForRewrittenTabs(handle.rewrittenFiles);
      clearToast();
      await refreshAll();
      showToast('已撤销上次改名/移动。');
      return true;
    } on BlinkException catch (error) {
      _emitBanner('撤销失败：${error.message}', isError: true);
      return false;
    } catch (error) {
      _emitBanner('撤销失败：$error', isError: true);
      return false;
    }
  }

  /// Syncs explorer state and clean open editor tabs after a move batch
  /// executed by an auxiliary panel (such as External Changes folder-note sync).
  void recordExternalMoveBatchResult(
    MoveBatchUndoHandle handle, {
    String? toastMessage,
  }) {
    _lastMoveUndoHandle = handle;
    explorer.remapMovedPrefix(
      handle.fromOsRelPath,
      handle.toOsRelPath,
      movedFiles: handle.movedFiles,
    );
    _bumpReloadVersionForRewrittenTabs(handle.rewrittenFiles);
    if (toastMessage != null) {
      showToast(toastMessage, actionLabel: '撤销', onAction: undoLastMove);
    }
  }

  /// Duplicates a file or folder as a deduplicated sibling (` (2)`).
  Future<String?> duplicatePath(String osRelPath) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return null;
    }
    final norm = _normalizeRel(osRelPath);
    if (norm.isEmpty || FileVaultLayout.isReservedRootEntry(norm)) {
      return null;
    }
    final srcAbs = active.layout.absolutePathOf(norm);
    final type = FileSystemEntity.typeSync(srcAbs, followLinks: false);
    if (type == FileSystemEntityType.notFound ||
        type == FileSystemEntityType.link) {
      _emitBanner('无法复制目标项目。', isError: true);
      return null;
    }
    if (type == FileSystemEntityType.directory &&
        _isNestedVaultDir(Directory(srcAbs))) {
      _emitBanner('该目录包含独立的 vault.json，已按隔离规则跳过复制。', isError: true);
      return null;
    }

    final parent = parentFolderOf(norm);
    final baseName = pathBasename(norm);
    final existingKeys = _diskSiblingCanonicalKeys(active, parent);
    final newName = dedupeName(
      baseName,
      (candidate) =>
          existingKeys.contains(canonicalKey(toLogicalRelPath(candidate))),
    );
    final destRel = parent.isEmpty ? newName : '$parent/$newName';

    try {
      if (type == FileSystemEntityType.file) {
        final bytes = await File(srcAbs).readAsBytes();
        final srcRecord = active.index.activeByOsRelPath(norm);
        final wasPrivate = srcRecord != null
            ? active.privacy.getPrivacy(srcRecord.fileId).isPrivate
            : false;
        final written = await active.writer.writeBytes(
          destRel,
          bytes,
          mustNotExist: true,
          origin: RevisionOrigin.app,
        );
        await active.derivations.deriveFile(
          written.fileId!,
          forcePrivateSticky: wasPrivate,
        );
      } else {
        await _copyDirectoryRecursive(
          active,
          sourceDir: Directory(srcAbs),
          targetFolderRel: destRel,
          preserveVaultPrivacyFrom: norm,
        );
      }
      await refreshAll();
      explorer.revealPath(destRel);
      showToast('已创建副本：$newName');
      return destRel;
    } catch (error) {
      _emitBanner('复制失败：$error', isError: true);
      return null;
    }
  }

  /// Moves a file or folder into `.blink/trash/` (permanent local trash, `DEC-034`).
  Future<TrashItem?> moveToTrash(String osRelPath) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return null;
    }
    final norm = _normalizeRel(osRelPath);
    if (norm.isEmpty || FileVaultLayout.isReservedRootEntry(norm)) {
      _emitBanner('系统保留路径无法删除。', isError: true);
      return null;
    }
    try {
      final item = await active.repository.moveToTrash(norm);
      // Close any open tabs located at or inside the deleted path.
      final toClose = _openTabs
          .where((t) => t.osRelPath == norm || t.osRelPath.startsWith('$norm/'))
          .map((t) => t.fileId)
          .toList(growable: false);
      for (final id in toClose) {
        closeTab(id);
      }
      await refreshAll();
      showToast(
        '已移入回收站：${pathBasename(norm)}',
        actionLabel: '还原',
        onAction: () => restoreFromTrash(item.trashId),
      );
      return item;
    } on BlinkException catch (error) {
      _emitBanner('移入回收站失败：${error.message}', isError: true);
      return null;
    } catch (error) {
      _emitBanner('移入回收站失败：$error', isError: true);
      return null;
    }
  }

  Future<String?> restoreFromTrash(String trashId) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return null;
    }
    try {
      final restoredRel = await active.repository.restoreFromTrash(trashId);
      await refreshAll();
      explorer.revealPath(restoredRel);
      showToast('已从回收站还原：${pathBasename(restoredRel)}');
      return restoredRel;
    } on BlinkException catch (error) {
      _emitBanner('还原失败：${error.message}', isError: true);
      return null;
    }
  }

  Future<void> purgeTrashItem(String trashId) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    try {
      await active.trash.purge(trashId);
      await refreshAll();
      showToast('已彻底删除。');
    } on BlinkException catch (error) {
      _emitBanner('彻底删除失败：${error.message}', isError: true);
    }
  }

  Future<int> emptyTrash() async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return 0;
    }
    try {
      final count = await active.trash.emptyTrash();
      await refreshAll();
      showToast(count > 0 ? '已清空回收站（共 $count 项）。' : '回收站已是空的。');
      return count;
    } on BlinkException catch (error) {
      _emitBanner('清空回收站失败：${error.message}', isError: true);
      return 0;
    }
  }

  /// Imports external files or folders by COPYING (never moving source) into
  /// [targetFolderOsRelPath] (`docs/design/file-vault.md` §5).
  Future<List<VaultFileRecord>> importExternalPaths(
    List<String> externalPaths, {
    required String targetFolderOsRelPath,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      _emitBanner('数据文件夹未就绪，无法导入文件。', isError: true);
      return const <VaultFileRecord>[];
    }
    final targetDir = _normalizeRel(targetFolderOsRelPath);
    final imported = <VaultFileRecord>[];

    for (final rawPath in externalPaths) {
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty) {
        continue;
      }
      final type = FileSystemEntity.typeSync(trimmed, followLinks: false);
      if (type == FileSystemEntityType.notFound ||
          type == FileSystemEntityType.link) {
        continue;
      }
      try {
        if (type == FileSystemEntityType.file) {
          final srcFile = File(trimmed);
          final rawBase = pathBasename(srcFile.path);
          if (FileVaultLayout.isBlinkTempName(rawBase) ||
              rawBase == FileVaultLayout.vaultJsonFileName ||
              rawBase == FileVaultLayout.privateFolderMarker) {
            _emitBanner('系统保留文件名无法导入：$rawBase', isError: true);
            continue;
          }
          final safeName = sanitizeFileName(rawBase, fallback: 'imported_file');
          final siblingKeys = _diskSiblingCanonicalKeys(active, targetDir);
          final finalName = dedupeName(
            safeName,
            (candidate) =>
                siblingKeys.contains(canonicalKey(toLogicalRelPath(candidate))),
          );
          final destRel = targetDir.isEmpty
              ? finalName
              : '$targetDir/$finalName';
          if (FileVaultLayout.isReservedRootEntry(destRel)) {
            continue;
          }
          final bytes = await srcFile.readAsBytes();
          final written = await active.writer.writeBytes(
            destRel,
            bytes,
            mustNotExist: true,
            origin: RevisionOrigin.app,
          );
          await active.derivations.deriveFile(written.fileId!);
          final rec = active.index.byId(written.fileId!);
          if (rec != null) {
            imported.add(rec);
          }
        } else if (type == FileSystemEntityType.directory) {
          final srcDir = Directory(trimmed);
          final targetAbsPath = active.layout.directoryOf(targetDir).path;
          if (_isSameOrAncestorPath(srcDir.path, active.layout.root.path) ||
              _isSameOrAncestorPath(srcDir.path, targetAbsPath)) {
            _emitBanner(
              '不能将当前数据文件夹或其上级目录导入到自身，已跳过：${pathBasename(srcDir.path)}',
              isError: true,
            );
            continue;
          }
          if (_isNestedVaultDir(srcDir)) {
            _emitBanner(
              '已跳过包含独立 vault.json 的嵌套目录：${pathBasename(srcDir.path)}',
              isError: true,
            );
            continue;
          }
          final safeFolder = sanitizeFileName(
            pathBasename(srcDir.path),
            fallback: '导入文件夹',
          );
          final siblingKeys = _diskSiblingCanonicalKeys(active, targetDir);
          final finalFolder = dedupeName(
            safeFolder,
            (candidate) =>
                siblingKeys.contains(canonicalKey(toLogicalRelPath(candidate))),
          );
          final destDirRel = targetDir.isEmpty
              ? finalFolder
              : '$targetDir/$finalFolder';
          if (FileVaultLayout.isReservedRootEntry(destDirRel)) {
            continue;
          }
          final subImported = await _copyDirectoryRecursive(
            active,
            sourceDir: srcDir,
            targetFolderRel: destDirRel,
          );
          imported.addAll(subImported);
        }
      } catch (error) {
        _emitBanner('导入 ${pathBasename(trimmed)} 失败：$error', isError: true);
      }
    }

    if (imported.isNotEmpty) {
      if (targetDir.isNotEmpty) {
        explorer.expandFolder(targetDir);
      }
      await refreshAll();
      explorer.revealPath(imported.first.osRelPath);
      showToast('已导入 ${imported.length} 个文件（已复制，原文件未移动）。');
    }
    return imported;
  }

  Future<List<VaultFileRecord>> pickAndImportExternalFile({
    String targetFolderOsRelPath = '',
  }) async {
    final picked = await filePicker.pickFileToOpen(title: '选择要导入的文件');
    if (picked == null || picked.trim().isEmpty) {
      return const <VaultFileRecord>[];
    }
    return importExternalPaths(<String>[
      picked,
    ], targetFolderOsRelPath: targetFolderOsRelPath);
  }

  /// Marks or unmarks [folderOsRelPath] as a private folder (`.blink-private`).
  Future<void> setFolderPrivate(
    String folderOsRelPath, {
    required bool isPrivate,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final norm = _normalizeRel(folderOsRelPath);
    if (!isPrivate && !explorer.hasDirectPrivateMarker(norm)) {
      if (explorer.isFolderPrivate(norm)) {
        _emitBanner('该文件夹继承自上级私密文件夹，请在上级目录取消私密标记。', isError: true);
      } else {
        _emitBanner('该文件夹当前未设置私密标记。', isError: true);
      }
      return;
    }
    try {
      await active.privacy.setFolderPrivate(
        norm,
        isPrivate: isPrivate,
        allowPrivacyDowngrade: !isPrivate,
      );
      await refreshAll();
      showToast(isPrivate ? '已设为私密文件夹（仅本机隔离）。' : '已取消私密文件夹标记。');
    } on BlinkException catch (error) {
      _emitBanner('更新文件夹私密状态失败：${error.message}', isError: true);
    }
  }

  // ---------------------------------------------------------------------------
  // Mode Operations: Blinks, Notes, Tasks, Media, Search
  // ---------------------------------------------------------------------------

  Future<VaultFileRecord?> createBlink({
    required String bodyMd,
    bool isPrivate = false,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      _emitBanner('数据文件夹未就绪，无法保存小记。', isError: true);
      return null;
    }
    if (bodyMd.trim().isEmpty) {
      return null;
    }
    try {
      final created = await active.repository.createBlink(
        bodyMd: bodyMd,
        privacyLocked: isPrivate,
      );
      await refreshAll();
      return created;
    } on BlinkException catch (error) {
      _emitBanner('保存小记失败：${error.message}', isError: true);
      return null;
    }
  }

  Future<VaultFileRecord?> updateMarkdownFile({
    required String fileId,
    required String bodyMd,
    bool? isPrivate,
    bool allowPrivacyDowngrade = false,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      _emitBanner('数据文件夹未就绪，无法保存。', isError: true);
      return null;
    }
    try {
      if (isPrivate == false && allowPrivacyDowngrade) {
        final existing = active.repository.getFile(fileId);
        if (existing != null &&
            active.privacy.isPathInPrivateFolder(existing.osRelPath)) {
          _emitBanner(
            '该文件位于私密文件夹内，无法取消私密；请移出私密文件夹或取消上级文件夹的私密标记。',
            isError: true,
          );
          return null;
        }
        final updated = await active.repository.updateMarkdownFile(
          fileId: fileId,
          bodyMd: _bfm.stripPrivateTokens(bodyMd),
          privacyLocked: false,
          allowPrivacyDowngrade: true,
        );
        if (active.privacy.getPrivacy(fileId).isPrivate) {
          await active.privacy.downgradeFilePrivacy(
            fileId,
            allowPrivacyDowngrade: true,
            stripPrivateTag: true,
          );
        }
        await refreshAll();
        return active.repository.getFile(fileId) ?? updated;
      }
      final updated = await active.repository.updateMarkdownFile(
        fileId: fileId,
        bodyMd: bodyMd,
        privacyLocked: isPrivate,
        allowPrivacyDowngrade: allowPrivacyDowngrade,
      );
      await refreshAll();
      return updated;
    } on BlinkException catch (error) {
      _emitBanner('保存失败：${error.message}', isError: true);
      return null;
    }
  }

  Future<VaultFileRecord?> promoteBlinkToNote(FileBlinkItem blink) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return null;
    }
    final trimmed = blink.bodyMd.trimRight();
    final linkTarget = active.links.formatShortestWikiTarget(
      blink.record.relPath,
      omitMdExtension: true,
    );
    final backlink = '> 来源小记：[[$linkTarget|查看原小记]]';
    final noteBody = trimmed.isEmpty ? backlink : '$trimmed\n\n$backlink';
    final created = await createNewNote(
      bodyMd: noteBody,
      isPrivate: blink.isPrivate,
      openInTab: true,
    );
    if (created != null) {
      showToast('已转为笔记，原小记完整保留。');
    }
    return created;
  }

  Future<void> toggleBlinkTaskLine(
    FileBlinkItem blink, {
    required int lineIndex,
    required TaskStatus nextStatus,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    try {
      await active.repository.updateTaskStatus(
        fileId: blink.record.fileId,
        lineIndex: lineIndex,
        status: nextStatus,
      );
      await reloadOpenTabFromDiskIfOpen(blink.record.fileId);
      await refreshAll();
    } catch (error) {
      _emitBanner('更新待办状态失败：$error', isError: true);
    }
  }

  void setTaskStatusFilter(TaskStatus? status) {
    if (_taskStatusFilter == status) {
      return;
    }
    _taskStatusFilter = status;
    _refreshTasksOnly();
  }

  void setTaskPrivacyFilter(PrivacyLevel? privacy) {
    if (_taskPrivacyFilter == privacy) {
      return;
    }
    _taskPrivacyFilter = privacy;
    _refreshTasksOnly();
  }

  Future<void> updateTaskStatus(DerivedFileTask task, TaskStatus status) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    try {
      await active.repository.updateTaskStatus(
        fileId: task.fileId,
        lineIndex: task.lineIndex,
        status: status,
      );
      await reloadOpenTabFromDiskIfOpen(task.fileId);
      await refreshAll();
    } catch (error) {
      _emitBanner('更新待办失败：$error', isError: true);
    }
  }

  void setMediaFilter(FileMediaFilter filter) {
    if (_mediaFilter == filter) {
      return;
    }
    _mediaFilter = filter;
    _safeNotify();
  }

  void setMediaFolderFilter(String? folder) {
    final norm = folder == null || folder.trim().isEmpty
        ? null
        : _normalizeRel(folder);
    if (_mediaFolderFilter == norm) {
      return;
    }
    _mediaFolderFilter = norm;
    _safeNotify();
  }

  List<VaultFileRecord> get filteredMedia {
    return _allMedia
        .where((item) {
          if (_mediaFolderFilter != null) {
            final parent = parentFolderOf(item.osRelPath);
            if (parent != _mediaFolderFilter &&
                !parent.startsWith('$_mediaFolderFilter/')) {
              return false;
            }
          }
          switch (_mediaFilter) {
            case FileMediaFilter.all:
              return true;
            case FileMediaFilter.image:
              return item.kind == VaultFileKind.image;
            case FileMediaFilter.video:
              return item.kind == VaultFileKind.video;
            case FileMediaFilter.audio:
              return item.kind == VaultFileKind.audio;
            case FileMediaFilter.unreferenced:
              return _unreferencedMediaIds.contains(item.fileId);
          }
        })
        .toList(growable: false);
  }

  List<String> get mediaFolders {
    final set = <String>{};
    for (final item in _allMedia) {
      final parent = parentFolderOf(item.osRelPath);
      if (parent.isNotEmpty) {
        set.add(parent);
      }
    }
    final list = set.toList()..sort();
    return List<String>.unmodifiable(list);
  }

  int get totalMediaBytes =>
      _allMedia.fold<int>(0, (sum, item) => sum + item.byteSize);

  Future<List<FileSearchHit>> searchFiles(
    String query, {
    PrivacyScope scope = PrivacyScope.localWithPrivate,
    int limit = 50,
  }) async {
    final active = _vault;
    if (active == null || !active.isOpen || query.trim().isEmpty) {
      return const <FileSearchHit>[];
    }
    return active.search.search(query, scope: scope, limit: limit);
  }

  // ---------------------------------------------------------------------------
  // OS Shell Actions (all routed through injectable OsShellLauncher!)
  // ---------------------------------------------------------------------------

  Future<void> openWithDefaultApp(String osRelPath) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final abs = active.layout.absolutePathOf(osRelPath);
    final result = await shellLauncher.openWithDefaultApp(abs);
    if (!result.ok) {
      _emitBanner(result.errorMessage ?? '无法用系统默认程序打开该文件。', isError: true);
    }
  }

  Future<void> revealInSystemExplorer(String osRelPath) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final abs = active.layout.absolutePathOf(osRelPath);
    final result = await shellLauncher.revealInFileManager(abs);
    if (!result.ok) {
      _emitBanner(result.errorMessage ?? '无法在系统资源管理器中显示该路径。', isError: true);
    }
  }

  Future<void> openVaultRootInSystemExplorer() async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final result = await shellLauncher.openDirectory(active.layout.root.path);
    if (!result.ok) {
      _emitBanner(result.errorMessage ?? '无法打开数据文件夹。', isError: true);
    }
  }

  Future<void> copyPath(String osRelPath) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final abs = active.layout.absolutePathOf(osRelPath);
    await Clipboard.setData(ClipboardData(text: abs));
    showToast('已复制路径');
  }

  Future<void> copyImageFile(String osRelPath) async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final abs = active.layout.absolutePathOf(osRelPath);
    final result = await shellLauncher.copyImageFile(abs);
    if (result.ok) {
      showToast(result.copiedAsPathFallback ? '已复制图片路径' : '已复制图片');
    } else {
      _emitBanner(result.errorMessage ?? '复制图片失败。', isError: true);
    }
  }

  Future<VaultBackupResult?> createHotBackup() async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return null;
    }
    try {
      final result = await active.createHotBackup();
      _emitBanner('已完成数据备份。');
      return result;
    } on BlinkException catch (error) {
      _emitBanner('数据备份失败：${error.message}', isError: true);
      return null;
    }
  }

  Future<bool> rebuildDerivedIndex() async {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return false;
    }
    try {
      await active.rebuildDerivedIndex();
      await refreshAll();
      _emitBanner('已重建搜索索引，原文件未作改动。');
      return true;
    } on BlinkException catch (error) {
      _emitBanner('重建搜索索引失败：${error.message}', isError: true);
      return false;
    }
  }

  /// Resolves parent folder relative path (`''` for root files).
  static String parentFolderOf(String osRelPath) {
    final norm = _normalizeRel(osRelPath);
    final slash = norm.lastIndexOf('/');
    return slash < 0 ? '' : norm.substring(0, slash);
  }

  void _checkWindowsPathBudget(FileVault active, String osRelPath) {
    if (!Platform.isWindows) {
      return;
    }
    final abs = active.layout.absolutePathOf(osRelPath);
    if (exceedsWindowsPathBudget(abs)) {
      _emitBanner('提示：当前文件完整路径已超过 240 个字符，建议缩短文件名或文件夹层级。');
    }
  }

  void _bumpReloadVersionForRewrittenTabs(
    List<FileRewriteSnapshot> rewrittenFiles,
  ) {
    if (rewrittenFiles.isEmpty) {
      return;
    }
    final rewrittenIds = rewrittenFiles.map((r) => r.fileId).toSet();
    for (var i = 0; i < _openTabs.length; i++) {
      final tab = _openTabs[i];
      if (!rewrittenIds.contains(tab.fileId)) {
        continue;
      }
      if (!_dirtyTabFileIds.contains(tab.fileId)) {
        _openTabs[i] = tab.copyWith(
          externalReloadVersion: tab.externalReloadVersion + 1,
        );
      }
    }
  }

  static bool _isNestedVaultDir(Directory dir) {
    final probe = FileVaultMetaStore.probeSync(
      File(pathJoin(dir.path, FileVaultLayout.vaultJsonFileName)),
    );
    return probe.marksVaultRoot;
  }

  static String _canonicalFsPath(String rawPath) {
    String resolved;
    try {
      resolved = Directory(rawPath).existsSync()
          ? Directory(rawPath).resolveSymbolicLinksSync()
          : File(rawPath).existsSync()
          ? File(rawPath).resolveSymbolicLinksSync()
          : File(rawPath).absolute.path;
    } catch (_) {
      resolved = File(rawPath).absolute.path;
    }
    var normalized = resolved.replaceAll(r'\', '/');
    while (normalized.length > 1 && normalized.endsWith('/')) {
      if (Platform.isWindows &&
          normalized.length == 3 &&
          normalized[1] == ':') {
        break;
      }
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  static bool _isSameOrAncestorPath(String candidateDir, String childPath) {
    final base = _canonicalFsPath(candidateDir);
    final target = _canonicalFsPath(childPath);
    if (base == target) {
      return true;
    }
    final prefix = base.endsWith('/') ? base : '$base/';
    return target.startsWith(prefix);
  }

  Future<List<VaultFileRecord>> _copyDirectoryRecursive(
    FileVault active, {
    required Directory sourceDir,
    required String targetFolderRel,
    String? preserveVaultPrivacyFrom,
  }) async {
    final targetDir = active.layout.directoryOf(targetFolderRel);
    await targetDir.create(recursive: true);
    final created = <VaultFileRecord>[];

    List<FileSystemEntity> children;
    try {
      children = sourceDir.listSync(followLinks: false);
    } on FileSystemException {
      return created;
    }

    final usedKeys = <String>{
      ..._diskSiblingCanonicalKeys(active, targetFolderRel),
    };

    for (final entity in children) {
      if (entity is Link) {
        continue;
      }
      final name = pathBasename(entity.path);
      if (FileVaultLayout.isBlinkTempName(name) ||
          name == FileVaultLayout.internalDirName ||
          name == FileVaultLayout.vaultJsonFileName) {
        continue;
      }
      if (entity is File && name == FileVaultLayout.privateFolderMarker) {
        await active.privacy.setFolderPrivate(targetFolderRel, isPrivate: true);
        continue;
      }
      if (entity is Directory) {
        if (_isNestedVaultDir(entity) ||
            _isSameOrAncestorPath(entity.path, targetDir.path)) {
          continue;
        }
      }
      final safeBase = sanitizeFileName(name, fallback: 'item');
      final finalName = dedupeName(
        safeBase,
        (candidate) =>
            usedKeys.contains(canonicalKey(toLogicalRelPath(candidate))),
      );
      usedKeys.add(canonicalKey(toLogicalRelPath(finalName)));
      final childRel = '$targetFolderRel/$finalName';
      if (entity is Directory) {
        final subCreated = await _copyDirectoryRecursive(
          active,
          sourceDir: entity,
          targetFolderRel: childRel,
          preserveVaultPrivacyFrom: preserveVaultPrivacyFrom == null
              ? null
              : '$preserveVaultPrivacyFrom/$name',
        );
        created.addAll(subCreated);
      } else if (entity is File) {
        final bytes = await entity.readAsBytes();
        var wasPrivate = false;
        if (preserveVaultPrivacyFrom != null) {
          final srcRec = active.index.activeByOsRelPath(
            '$preserveVaultPrivacyFrom/$name',
          );
          if (srcRec != null) {
            wasPrivate = active.privacy.getPrivacy(srcRec.fileId).isPrivate;
          }
        }
        final written = await active.writer.writeBytes(
          childRel,
          bytes,
          mustNotExist: true,
          origin: RevisionOrigin.app,
        );
        await active.derivations.deriveFile(
          written.fileId!,
          forcePrivateSticky: wasPrivate,
        );
        final rec = active.index.byId(written.fileId!);
        if (rec != null) {
          created.add(rec);
        }
      }
    }
    return created;
  }

  static Set<String> _diskSiblingCanonicalKeys(
    FileVault active,
    String parentRel,
  ) {
    final dir = active.layout.directoryOf(parentRel);
    if (!dir.existsSync()) {
      return const <String>{};
    }
    final keys = <String>{};
    try {
      for (final entity in dir.listSync(followLinks: false)) {
        final name = pathBasename(entity.path);
        keys.add(canonicalKey(toLogicalRelPath(name)));
      }
    } on FileSystemException {
      return keys;
    }
    return keys;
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
    _blinkCache.clear();
    _noteCache.clear();
    lifecycle.removeListener(_onLifecycleSettingsChanged);
    unawaited(_reconcileSub?.cancel());
    unawaited(_derivationSub?.cancel());
    unawaited(_rulesSub?.cancel());
    explorer.dispose();
    super.dispose();
  }
}

class _CachedFileBlink {
  const _CachedFileBlink({
    required this.osRelPath,
    required this.mtimeMs,
    required this.byteSize,
    required this.contentSha256,
    required this.bodyMd,
    required this.tags,
  });

  final String osRelPath;
  final int mtimeMs;
  final int byteSize;
  final String? contentSha256;
  final String bodyMd;
  final List<String> tags;
}

class _CachedFileNote {
  const _CachedFileNote({
    required this.osRelPath,
    required this.mtimeMs,
    required this.byteSize,
    required this.contentSha256,
    required this.snippet,
    required this.tags,
  });

  final String osRelPath;
  final int mtimeMs;
  final int byteSize;
  final String? contentSha256;
  final String snippet;
  final List<String> tags;
}
