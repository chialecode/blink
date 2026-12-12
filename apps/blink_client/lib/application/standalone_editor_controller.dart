import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart'
    show dedupeName, sha256OfBytes, splitStemAndExt;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:blink_client/application/markdown_document_adapter.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/standalone_runtime.dart';
import 'package:blink_client/platform/atomic_io.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/platform/window_adapter.dart';

/// Current document surface state in the standalone Markdown editor.
enum StandaloneDocumentState { empty, ready, error }

/// User decision from the in-window unsaved-changes confirmation dialog.
enum StandaloneUnsavedAction { save, discard, cancel }

/// Context explaining why the unsaved-changes prompt is being shown.
enum StandaloneUnsavedPromptKind { closeWindow, openAnotherFile, reloadFile }

typedef StandaloneUnsavedPromptCallback =
    Future<StandaloneUnsavedAction> Function(
      StandaloneUnsavedPromptKind kind,
      String fileName,
    );

/// Vault-free controller for BLINK's standalone local-file Markdown editor
/// (`#112`).
///
/// Operates directly on local files via `dart:io` + [writeStringAtomicallySync]
/// and SHA-256 content hashes with zero `FileVault`, SQLite, sync, or tray
/// dependencies.
class StandaloneEditorController extends ChangeNotifier {
  StandaloneEditorController({
    required this.buildInfo,
    required this.paths,
    required this.isQuiet,
    required this.windowAdapter,
    BlinkFilePicker? filePicker,
    OsShellLauncher? shellLauncher,
    StandaloneRuntimeCoordinator? runtimeCoordinator,
    StandaloneEditorSettingsStore? settingsStore,
    StandaloneWindowBoundsStore? windowBoundsStore,
    ProcessExitFn? exitProcess,
    DateTime Function()? nowUtc,
    this.quitPollInterval = const Duration(milliseconds: 300),
    this.enableQuitPolling = true,
  }) : filePicker =
           filePicker ?? createDefaultBlinkFilePicker(quietOverride: isQuiet),
       shellLauncher =
           shellLauncher ??
           createDefaultOsShellLauncher(quietOverride: isQuiet),
       runtime =
           runtimeCoordinator ??
           StandaloneRuntimeCoordinator(
             paths: paths,
             identity: buildInfo.identity.isEmpty
                 ? buildInfo.channel
                 : buildInfo.identity,
             nowUtc: nowUtc,
           ),
       _settingsStore =
           settingsStore ??
           StandaloneEditorSettingsStore(file: paths.standaloneSettingsFile),
       _windowBoundsStore =
           windowBoundsStore ??
           StandaloneWindowBoundsStore(file: paths.standaloneWindowFile),
       _exitProcess = exitProcess ?? _noopExit {
    _adapter = _StandaloneMarkdownDocumentAdapter(controller: this);
  }

  final BlinkBuildInfo buildInfo;
  final BlinkPaths paths;
  final bool isQuiet;
  final DesktopWindowAdapter windowAdapter;
  final BlinkFilePicker filePicker;
  final OsShellLauncher shellLauncher;
  final StandaloneRuntimeCoordinator runtime;

  final StandaloneEditorSettingsStore _settingsStore;
  final StandaloneWindowBoundsStore _windowBoundsStore;
  final ProcessExitFn _exitProcess;
  final Duration quitPollInterval;

  /// Allows widget tests to disable background timers if desired while keeping
  /// deterministic [pollQuitRequestOnce] checks available.
  final bool enableQuitPolling;

  final BlinkMarkdownEditorCoreController editorCoreController =
      BlinkMarkdownEditorCoreController();
  final StreamController<bool> _externalSignalController =
      StreamController<bool>.broadcast();
  late final _StandaloneMarkdownDocumentAdapter _adapter;

  StandaloneUnsavedPromptCallback? onConfirmUnsaved;

  StandaloneDocumentState _documentState = StandaloneDocumentState.empty;
  String? _filePath;
  String _loadedContent = '';
  String _liveContent = '';
  String? _baseSha256;
  int? _mtimeMs;
  String? _errorMessage;
  String? _errorDetailPath;
  bool _isDirty = false;
  int _openGeneration = 0;
  int _documentVersion = 0;

  StandaloneEditorSettings _standaloneSettings =
      const StandaloneEditorSettings();
  DesktopSurfacePreference? _inheritedSurfaceMode;
  NoteEditorMode _inheritedEditorMode = NoteEditorMode.wysiwyg;

  bool _isWindowMaximized = false;
  bool _isExiting = false;
  bool _disposed = false;
  bool _promptInFlight = false;
  bool _fileDialogInFlight = false;
  String? _bannerMessage;
  bool _bannerIsError = false;
  Timer? _bannerTimer;
  StreamSubscription<bool>? _maximizedSub;
  StreamSubscription<void>? _focusSub;

  static void _noopExit(int _) {}

  DesktopWindowChromeAdapter? get _chromeAdapter =>
      windowAdapter is DesktopWindowChromeAdapter
      ? windowAdapter as DesktopWindowChromeAdapter
      : null;

  StandaloneWindowAdapter? get _standaloneWindowAdapter =>
      windowAdapter is StandaloneWindowAdapter
      ? windowAdapter as StandaloneWindowAdapter
      : null;

  MarkdownDocumentAdapter get adapter => _adapter;

  StandaloneDocumentState get documentState => _documentState;
  String? get filePath => _filePath;
  String? get errorMessage => _errorMessage;
  String? get errorDetailPath => _errorDetailPath;
  bool get isDirty => _isDirty;
  bool get autoSave => _standaloneSettings.autoSave;
  bool get isWindowMaximized => _isWindowMaximized;
  bool get isExiting => _isExiting;
  String? get bannerMessage => _bannerMessage;
  bool get bannerIsError => _bannerIsError;

  String get displayFileName {
    final path = _filePath;
    if (path != null && path.trim().isNotEmpty) {
      return pathBasename(path);
    }
    if (_documentState == StandaloneDocumentState.ready) {
      return '未命名.md';
    }
    return buildInfo.productName;
  }

  String get windowTitle {
    if (_documentState == StandaloneDocumentState.empty) {
      return '${buildInfo.productName} · Markdown 编辑器';
    }
    final prefix = _isDirty ? '● ' : '';
    return '$prefix$displayFileName — ${buildInfo.productName}';
  }

  String get currentDocumentId =>
      'standalone:${identityHashCode(this)}:$_documentVersion';

  String get currentContent => editorCoreController.isAttached
      ? editorCoreController.currentMarkdown
      : _liveContent;

  /// Effective surface theme preference (`null` = follow OS system theme).
  DesktopSurfacePreference? get surfaceMode {
    final override = _standaloneSettings.surfaceOverride;
    if (override != null) {
      return override.toDesktopPreference();
    }
    return _inheritedSurfaceMode;
  }

  /// Effective editor mode (`wysiwyg` or `source`).
  NoteEditorMode get editorMode =>
      _standaloneSettings.editorModeOverride ?? _inheritedEditorMode;

  bool get useImmersiveWindowChrome =>
      !isQuiet && (_chromeAdapter?.supportsCustomWindowChrome ?? false);

  bool get usesLeadingSystemWindowControls =>
      useImmersiveWindowChrome &&
      (_chromeAdapter?.usesLeadingSystemWindowControls ?? false);

  bool get showTrailingWindowCaptionButtons =>
      useImmersiveWindowChrome && !usesLeadingSystemWindowControls;

  /// Initializes standalone settings, window geometry/chrome (when not quiet),
  /// optional initial file, and runtime ready/quit-handshake markers.
  Future<void> initialize({String? initialFilePath}) async {
    final desktopPrefs = readDesktopInitialPreferencesReadOnly(
      paths.desktopSettingsFile,
    );
    _inheritedSurfaceMode = desktopPrefs.surfaceMode;
    _inheritedEditorMode = desktopPrefs.editorMode;
    _standaloneSettings = _settingsStore.loadSync();

    final otherInstances = runtime.countOtherActiveInstances();

    if (!isQuiet) {
      await windowAdapter.configure(
        title: windowTitle,
        minWidth: kStandaloneMinWindowWidth,
        minHeight: kStandaloneMinWindowHeight,
        onCloseRequested: () {
          unawaited(requestCloseWindow());
        },
      );

      final standaloneWin = _standaloneWindowAdapter;
      if (standaloneWin != null) {
        final savedBounds = _windowBoundsStore.loadSync();
        final placement = StandaloneWindowPlacement.resolve(
          saved: savedBounds,
          workAreas: standaloneWin.getDisplayWorkAreas(),
          primaryWorkArea: standaloneWin.getPrimaryWorkArea(),
          activeOtherInstances: otherInstances,
        );
        await standaloneWin.applyBounds(
          placement.bounds,
          maximize: placement.maximized,
        );
        await _focusSub?.cancel();
        _focusSub = standaloneWin.focusChanges.listen((_) {
          if (!_disposed && _documentState == StandaloneDocumentState.ready) {
            _externalSignalController.add(true);
          }
        });
      }

      final chrome = _chromeAdapter;
      if (chrome != null && chrome.supportsCustomWindowChrome) {
        await _maximizedSub?.cancel();
        _maximizedSub = chrome.maximizedChanges.listen(_setWindowMaximized);
        _setWindowMaximized(await chrome.isMaximized());
      }
    }

    if (initialFilePath != null && initialFilePath.trim().isNotEmpty) {
      await openFile(initialFilePath);
    } else {
      _documentState = StandaloneDocumentState.empty;
      _filePath = null;
      _loadedContent = '';
      _liveContent = '';
      _baseSha256 = null;
      _mtimeMs = null;
      _errorMessage = null;
      _errorDetailPath = null;
      _isDirty = false;
      notifyListeners();
    }

    runtime.markReady(dirty: _isDirty);
    if (enableQuitPolling) {
      runtime.startQuitPolling(
        interval: quitPollInterval,
        onQuitRequest: _handleQuitRequest,
        onAfterLeavingAck: _finalizeCleanExit,
      );
    }

    if (!isQuiet) {
      await _syncWindowTitle();
      await windowAdapter.showAndFocus();
    }
  }

  /// Opens a local Markdown/text file with monotonic generation guard and
  /// inline error reporting (never spawns OS modal dialogs).
  Future<bool> openFile(String rawPath) async {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) {
      return false;
    }
    final resolvedPath = _normalizeAbsolutePath(trimmed);
    final gen = ++_openGeneration;

    final entityType = FileSystemEntity.typeSync(
      resolvedPath,
      followLinks: true,
    );
    if (entityType == FileSystemEntityType.notFound) {
      _applyErrorState(
        path: resolvedPath,
        message: '找不到该文件，可能已被移动或删除。',
        generation: gen,
      );
      return false;
    }
    if (entityType == FileSystemEntityType.directory) {
      _applyErrorState(
        path: resolvedPath,
        message: '所选路径是一个文件夹，无法作为 Markdown 文件打开。',
        generation: gen,
      );
      return false;
    }
    if (entityType != FileSystemEntityType.file) {
      _applyErrorState(
        path: resolvedPath,
        message: '所选路径不是普通文本文件，无法作为 Markdown 文件打开。',
        generation: gen,
      );
      return false;
    }

    final file = File(resolvedPath);
    final Uint8List bytes;
    final int mtimeMs;
    try {
      bytes = await file.readAsBytes();
      final stat = await file.stat();
      mtimeMs = stat.modified.millisecondsSinceEpoch;
    } catch (error) {
      _applyErrorState(
        path: resolvedPath,
        message: '无法读取该文件：$error',
        generation: gen,
      );
      return false;
    }

    // Stale async read guard: a newer open superseded this read.
    if (gen != _openGeneration || _disposed) {
      return false;
    }

    if (_looksLikeBinaryBytes(bytes)) {
      _applyErrorState(
        path: resolvedPath,
        message: '该文件包含二进制内容，不支持作为 Markdown 文本打开。',
        generation: gen,
      );
      return false;
    }

    final String decoded;
    try {
      decoded = _stripLeadingBom(utf8.decode(bytes, allowMalformed: false));
    } on FormatException {
      _applyErrorState(
        path: resolvedPath,
        message: '该文件不是有效的 UTF-8 文本，无法在独立编辑器中打开。',
        generation: gen,
      );
      return false;
    }

    if (gen != _openGeneration || _disposed) {
      return false;
    }

    _documentVersion++;
    _documentState = StandaloneDocumentState.ready;
    _filePath = resolvedPath;
    _loadedContent = decoded;
    _liveContent = decoded;
    _baseSha256 = sha256OfBytes(bytes);
    _mtimeMs = mtimeMs;
    _errorMessage = null;
    _errorDetailPath = null;
    _isDirty = false;
    runtime.updateDirty(false);
    notifyListeners();
    unawaited(_syncWindowTitle());
    return true;
  }

  /// Creates a new untitled in-memory Markdown document.
  Future<void> createNewDocument() async {
    if (!await _confirmProceedWhenDirty(
      StandaloneUnsavedPromptKind.openAnotherFile,
    )) {
      return;
    }
    _openGeneration++;
    _documentVersion++;
    _documentState = StandaloneDocumentState.ready;
    _filePath = null;
    _loadedContent = '';
    _liveContent = '';
    _baseSha256 = null;
    _mtimeMs = null;
    _errorMessage = null;
    _errorDetailPath = null;
    _isDirty = false;
    runtime.updateDirty(false);
    notifyListeners();
    unawaited(_syncWindowTitle());
  }

  /// Prompts the user to pick a file via [BlinkFilePicker] and opens it.
  Future<bool> pickAndOpenFile() async {
    if (_isExiting || _promptInFlight || _fileDialogInFlight) {
      return false;
    }
    if (!await _confirmProceedWhenDirty(
      StandaloneUnsavedPromptKind.openAnotherFile,
    )) {
      return false;
    }
    _fileDialogInFlight = true;
    final String? picked;
    try {
      picked = await filePicker.pickFileToOpen(title: '打开 Markdown 文件');
    } finally {
      _fileDialogInFlight = false;
    }
    if (picked == null || picked.trim().isEmpty || _disposed) {
      return false;
    }
    return openFile(picked);
  }

  /// Reloads the active file from disk (prompting first if there are unsaved
  /// edits unless [force] is `true`).
  Future<bool> reloadFromDisk({bool force = false}) async {
    final path = _filePath ?? _errorDetailPath;
    if (path == null || path.trim().isEmpty) {
      return false;
    }
    if (!force &&
        !await _confirmProceedWhenDirty(
          StandaloneUnsavedPromptKind.reloadFile,
        )) {
      return false;
    }
    final ok = await openFile(path);
    if (ok) {
      showBanner('已从磁盘重新加载文件。');
    }
    return ok;
  }

  /// Saves the current document to disk (`Ctrl+S` / Save button).
  Future<bool> save({bool showFeedback = false}) async {
    if (_documentState != StandaloneDocumentState.ready) {
      return false;
    }
    if (_filePath == null) {
      return saveAs();
    }
    if (editorCoreController.isAttached) {
      return editorCoreController.saveNow(showFeedback: showFeedback);
    }
    final res = await _saveLocalFile(
      content: _liveContent,
      baseSha256: _baseSha256,
      lastPersistedContent: _loadedContent,
    );
    if (res.saved) {
      _loadedContent = _liveContent;
      _baseSha256 = res.contentSha256;
      _mtimeMs = res.mtimeMs;
      _setDirtyInternal(false);
      if (showFeedback) {
        showBanner('文件已保存。');
      }
      return true;
    }
    return false;
  }

  /// Prompts for a target path via [BlinkFilePicker] and atomically saves the
  /// current document there (`Ctrl+Shift+S` / `Save As…`).
  Future<bool> saveAs() async {
    if (_documentState != StandaloneDocumentState.ready ||
        _isExiting ||
        _fileDialogInFlight) {
      return false;
    }
    final suggested = _filePath != null
        ? pathBasename(_filePath!)
        : 'untitled.md';
    _fileDialogInFlight = true;
    final String? picked;
    try {
      picked = await filePicker.pickFileToSave(
        title: '另存为',
        suggestedFileName: suggested,
      );
    } finally {
      _fileDialogInFlight = false;
    }
    if (picked == null || picked.trim().isEmpty || _disposed) {
      return false;
    }
    final targetPath = _normalizeAbsolutePath(picked.trim());
    final content = currentContent;
    try {
      final targetFile = File(targetPath);
      final encoded = Uint8List.fromList(utf8.encode(content));
      writeStringAtomicallySync(targetFile, content);
      final stat = targetFile.statSync();
      final sha = sha256OfBytes(encoded);

      _filePath = targetPath;
      _loadedContent = content;
      _liveContent = content;
      _baseSha256 = sha;
      _mtimeMs = stat.modified.millisecondsSinceEpoch;
      _isDirty = false;
      runtime.updateDirty(false);
      editorCoreController.markExternalSaveCompleted(
        savedContent: content,
        contentSha256: sha,
        mtimeMs: _mtimeMs,
      );
      notifyListeners();
      unawaited(_syncWindowTitle());
      showBanner('已另存为 ${pathBasename(targetPath)}。');
      return true;
    } catch (error) {
      showBanner('另存为失败：$error', isError: true);
      return false;
    }
  }

  /// Toggles auto-save (default `false`) and persists to
  /// `<appRoot>/standalone/settings.json`.
  void setAutoSave(bool enabled) {
    if (_standaloneSettings.autoSave == enabled) {
      return;
    }
    _standaloneSettings = _standaloneSettings.copyWith(autoSave: enabled);
    _persistStandaloneSettingsBestEffort();
    notifyListeners();
    showBanner(enabled ? '已开启自动保存。' : '已切换为手动保存 (Ctrl+S)。');
    if (enabled &&
        _isDirty &&
        _filePath != null &&
        !editorCoreController.hasExternalConflict) {
      unawaited(save(showFeedback: false));
    }
  }

  /// Persists standalone-local theme override into
  /// `<appRoot>/standalone/settings.json` (never writes `desktop.json`).
  void setSurfaceMode(DesktopSurfacePreference? mode) {
    final nextOverride = StandaloneSurfaceOverride.fromDesktopPreference(mode);
    if (_standaloneSettings.surfaceOverride == nextOverride) {
      return;
    }
    _standaloneSettings = _standaloneSettings.copyWith(
      surfaceOverride: nextOverride,
    );
    _persistStandaloneSettingsBestEffort();
    notifyListeners();
  }

  /// Toggles WYSIWYG / Source mode and persists standalone-local override into
  /// `<appRoot>/standalone/settings.json` (never writes `desktop.json`).
  void toggleEditorMode() {
    final next = editorMode == NoteEditorMode.wysiwyg
        ? NoteEditorMode.source
        : NoteEditorMode.wysiwyg;
    setEditorMode(next);
  }

  void setEditorMode(NoteEditorMode mode) {
    if (editorMode == mode && _standaloneSettings.editorModeOverride == mode) {
      return;
    }
    _standaloneSettings = _standaloneSettings.copyWith(
      editorModeOverride: mode,
    );
    _persistStandaloneSettingsBestEffort();
    notifyListeners();
  }

  /// Reveals the current file in the OS file manager via [OsShellLauncher].
  Future<void> revealInExplorer() async {
    final path = _filePath ?? _errorDetailPath;
    if (path == null || path.trim().isEmpty) {
      return;
    }
    final result = await shellLauncher.revealInFileManager(path);
    if (!result.ok && result.errorMessage != null) {
      showBanner(result.errorMessage!, isError: true);
    }
  }

  /// Copies the absolute path of the active file to the clipboard.
  Future<void> copyPath() async {
    final path = _filePath ?? _errorDetailPath;
    if (path == null || path.trim().isEmpty) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: path));
    showBanner('已复制文件路径。');
  }

  /// Copies the current Markdown text to the clipboard.
  Future<void> copyMarkdown() async {
    if (_documentState != StandaloneDocumentState.ready) {
      return;
    }
    if (editorCoreController.isAttached) {
      await editorCoreController.copyMarkdown();
      return;
    }
    await Clipboard.setData(ClipboardData(text: _liveContent));
    showBanner('已复制 Markdown 原文。');
  }

  /// Triggers an immediate external disk modification check (also called
  /// automatically whenever the standalone window regains focus).
  Future<void> checkExternalDiskChangeNow() async {
    if (_documentState != StandaloneDocumentState.ready || _filePath == null) {
      return;
    }
    if (editorCoreController.isAttached) {
      await editorCoreController.triggerExternalCheck(fromExternalSignal: true);
    }
  }

  /// Shows a brief non-modal feedback strip inside the standalone window.
  void showBanner(String message, {bool isError = false}) {
    if (_disposed) {
      return;
    }
    _bannerTimer?.cancel();
    _bannerMessage = message;
    _bannerIsError = isError;
    notifyListeners();
    _bannerTimer = Timer(const Duration(milliseconds: 3500), () {
      if (_disposed) {
        return;
      }
      _bannerMessage = null;
      _bannerIsError = false;
      notifyListeners();
    });
  }

  void dismissBanner() {
    _bannerTimer?.cancel();
    if (_bannerMessage != null) {
      _bannerMessage = null;
      _bannerIsError = false;
      notifyListeners();
    }
  }

  // ---- Window chrome & close / quit lifecycle ----

  Future<void> startWindowDrag() async {
    if (isQuiet || _isExiting || !useImmersiveWindowChrome) {
      return;
    }
    await _chromeAdapter?.startDragging();
  }

  Future<void> minimizeWindow() async {
    if (isQuiet || _isExiting) {
      return;
    }
    await windowAdapter.minimizeToTaskbar();
  }

  Future<void> toggleMaximizeWindow() async {
    if (isQuiet || _isExiting || !useImmersiveWindowChrome) {
      return;
    }
    final chrome = _chromeAdapter;
    if (chrome == null) {
      return;
    }
    await chrome.toggleMaximize();
    _setWindowMaximized(await chrome.isMaximized());
  }

  Future<void> showWindowSystemMenu(Offset position) async {
    if (isQuiet || _isExiting || !useImmersiveWindowChrome) {
      return;
    }
    await _chromeAdapter?.showSystemMenu(position);
  }

  void updateMaximizeButtonBounds(Rect? bounds) {
    if (isQuiet || _isExiting || !useImmersiveWindowChrome) {
      return;
    }
    _chromeAdapter?.setMaximizeButtonBounds(bounds);
  }

  /// Handles close button / OS window close. Never hides to tray: prompts on
  /// unsaved changes and exits immediately once clean or confirmed.
  Future<void> requestCloseWindow() async {
    if (_isExiting || _promptInFlight) {
      return;
    }
    if (_isDirty) {
      if (autoSave && _filePath != null) {
        final flushed = await save(showFeedback: false);
        if (flushed && !_isDirty) {
          await _finalizeCleanExit();
          return;
        }
      }
      if (!await _confirmProceedWhenDirty(
        StandaloneUnsavedPromptKind.closeWindow,
      )) {
        return;
      }
    }
    await _finalizeCleanExit();
  }

  /// Drives one poll cycle of `quit-request.json` (used by unit tests).
  Future<void> pollQuitRequestOnce() => runtime.pollQuitRequestOnce(
    onQuitRequest: _handleQuitRequest,
    onAfterLeavingAck: _finalizeCleanExit,
  );

  Future<StandaloneQuitDecision> _handleQuitRequest(
    String requestId,
    String? reason,
  ) async {
    if (_isExiting) {
      return const StandaloneQuitDecision.leaving();
    }
    if (_promptInFlight || _fileDialogInFlight) {
      return const StandaloneQuitDecision.refused(reason: 'unsaved_changes');
    }
    if (_isDirty) {
      if (autoSave && _filePath != null) {
        final flushed = await save(showFeedback: false);
        if (flushed && !_isDirty) {
          return const StandaloneQuitDecision.leaving();
        }
      }
      return const StandaloneQuitDecision.refused(reason: 'unsaved_changes');
    }
    return const StandaloneQuitDecision.leaving();
  }

  Future<void> _finalizeCleanExit() async {
    if (_isExiting) {
      return;
    }
    _isExiting = true;
    editorCoreController.cancelPendingTimers();

    if (!isQuiet) {
      try {
        final bounds = await _standaloneWindowAdapter?.captureWindowBounds();
        if (bounds != null) {
          _windowBoundsStore.saveSync(bounds);
        }
      } catch (_) {
        // Best-effort window geometry save.
      }
    }

    runtime.cleanupOnExit();

    if (!isQuiet) {
      await _maximizedSub?.cancel();
      _maximizedSub = null;
      await _focusSub?.cancel();
      _focusSub = null;
      try {
        await windowAdapter.destroy();
      } catch (_) {}
    }

    _exitProcess(0);
  }

  // ---- Internal helpers & adapter callbacks ----

  Future<bool> _confirmProceedWhenDirty(
    StandaloneUnsavedPromptKind kind,
  ) async {
    if (_isExiting || _promptInFlight || _fileDialogInFlight) {
      return false;
    }
    if (!_isDirty) {
      return true;
    }
    final prompt = onConfirmUnsaved;
    if (prompt == null) {
      return false;
    }
    _promptInFlight = true;
    try {
      final decision = await prompt(kind, displayFileName);
      switch (decision) {
        case StandaloneUnsavedAction.save:
          final saved = await save(showFeedback: false);
          return saved && !_isDirty;
        case StandaloneUnsavedAction.discard:
          return true;
        case StandaloneUnsavedAction.cancel:
          return false;
      }
    } finally {
      _promptInFlight = false;
    }
  }

  void _applyErrorState({
    required String path,
    required String message,
    required int generation,
  }) {
    if (generation != _openGeneration || _disposed) {
      return;
    }
    _documentVersion++;
    _documentState = StandaloneDocumentState.error;
    _filePath = null;
    _errorDetailPath = path;
    _errorMessage = message;
    _loadedContent = '';
    _liveContent = '';
    _baseSha256 = null;
    _mtimeMs = null;
    _isDirty = false;
    runtime.updateDirty(false);
    notifyListeners();
    unawaited(_syncWindowTitle());
  }

  void _setDirtyInternal(bool dirty) {
    if (_isDirty == dirty) {
      return;
    }
    _isDirty = dirty;
    runtime.updateDirty(dirty);
    notifyListeners();
    unawaited(_syncWindowTitle());
  }

  void _onEditorContentEdited(String content) {
    _liveContent = content;
  }

  void _setWindowMaximized(bool maximized) {
    if (_isWindowMaximized == maximized) {
      return;
    }
    _isWindowMaximized = maximized;
    notifyListeners();
  }

  Future<void> _syncWindowTitle() async {
    if (isQuiet || _isExiting) {
      return;
    }
    await _standaloneWindowAdapter?.setTitle(windowTitle);
  }

  void _persistStandaloneSettingsBestEffort() {
    try {
      _settingsStore.saveSync(_standaloneSettings);
    } catch (_) {
      // Best-effort local settings write.
    }
  }

  Future<MarkdownDocumentSaveResult> _saveLocalFile({
    required String content,
    required String? baseSha256,
    required String lastPersistedContent,
  }) async {
    final path = _filePath;
    if (path == null) {
      final saved = await saveAs();
      return MarkdownDocumentSaveResult(
        saved: saved,
        contentSha256: _baseSha256,
        mtimeMs: _mtimeMs,
        feedbackAlreadyShown: saved,
      );
    }

    final file = File(path);
    // Pre-save external disk drift guard: never clobber an external edit!
    if (baseSha256 != null && file.existsSync()) {
      try {
        final diskBytes = file.readAsBytesSync();
        final diskSha = sha256OfBytes(diskBytes);
        if (diskSha != baseSha256) {
          final diskText = _stripLeadingBom(
            utf8.decode(diskBytes, allowMalformed: true),
          );
          if (diskText != lastPersistedContent) {
            return MarkdownDocumentSaveResult(
              saved: false,
              externalConflictDiskText: diskText,
              externalConflictDiskSha256: diskSha,
            );
          }
        }
      } catch (_) {}
    }

    try {
      final encoded = Uint8List.fromList(utf8.encode(content));
      writeStringAtomicallySync(file, content);
      final stat = file.statSync();
      final sha = sha256OfBytes(encoded);
      _loadedContent = content;
      _liveContent = content;
      _baseSha256 = sha;
      _mtimeMs = stat.modified.millisecondsSinceEpoch;
      return MarkdownDocumentSaveResult(
        saved: true,
        contentSha256: sha,
        mtimeMs: _mtimeMs,
      );
    } catch (error) {
      showBanner('保存文件失败：$error', isError: true);
      return const MarkdownDocumentSaveResult(saved: false);
    }
  }

  Future<MarkdownExternalCheckResult> _checkExternalModification({
    required String currentContent,
    required String? baseSha256,
    required bool isDirty,
  }) async {
    final path = _filePath;
    if (path == null) {
      return const MarkdownExternalCheckResult.unchanged();
    }
    final file = File(path);
    if (!file.existsSync()) {
      return const MarkdownExternalCheckResult.unchanged();
    }
    final Uint8List diskBytes;
    final String diskText;
    final int mtimeMs;
    try {
      diskBytes = file.readAsBytesSync();
      if (_looksLikeBinaryBytes(diskBytes)) {
        return const MarkdownExternalCheckResult.unchanged();
      }
      diskText = _stripLeadingBom(utf8.decode(diskBytes, allowMalformed: true));
      mtimeMs = file.statSync().modified.millisecondsSinceEpoch;
    } catch (_) {
      return const MarkdownExternalCheckResult.unchanged();
    }

    final diskSha = sha256OfBytes(diskBytes);
    if (baseSha256 != null && diskSha == baseSha256) {
      return const MarkdownExternalCheckResult.unchanged();
    }

    if (diskText == currentContent) {
      _baseSha256 = diskSha;
      _mtimeMs = mtimeMs;
      _loadedContent = diskText;
      return MarkdownExternalCheckResult.syncedMetadata(
        diskSha256: diskSha,
        mtimeMs: mtimeMs,
      );
    }

    if (!isDirty) {
      _baseSha256 = diskSha;
      _mtimeMs = mtimeMs;
      _loadedContent = diskText;
      _liveContent = diskText;
      return MarkdownExternalCheckResult.reload(
        diskText: diskText,
        diskSha256: diskSha,
        mtimeMs: mtimeMs,
        reloadNotice: '已载入外部修改',
      );
    }

    return MarkdownExternalCheckResult.conflict(
      diskText: diskText,
      diskSha256: diskSha,
    );
  }

  Future<MarkdownConflictResolutionResult> _resolveConflictKeepMine({
    required String localContent,
    required String externalDiskText,
  }) async {
    final path = _filePath;
    if (path == null) {
      return const MarkdownConflictResolutionResult(resolved: false);
    }
    try {
      final file = File(path);
      final rawExternalBytes = file.existsSync()
          ? file.readAsBytesSync()
          : Uint8List.fromList(utf8.encode(externalDiskText));

      // Save exact external bytes to a deduplicated sibling conflict copy first
      // so zero external edits (including non-UTF-8 bytes) are ever lost.
      final conflictFile = _buildSiblingConflictFile(file);
      writeBytesAtomicallySync(conflictFile, rawExternalBytes);

      // Atomically write local edits back to the original file.
      final encoded = Uint8List.fromList(utf8.encode(localContent));
      writeStringAtomicallySync(file, localContent);
      final stat = file.statSync();
      final sha = sha256OfBytes(encoded);
      _loadedContent = localContent;
      _liveContent = localContent;
      _baseSha256 = sha;
      _mtimeMs = stat.modified.millisecondsSinceEpoch;
      showBanner('已保留我的版本，外部版本另存为 ${pathBasename(conflictFile.path)}。');
      return MarkdownConflictResolutionResult(
        resolved: true,
        contentSha256: sha,
        mtimeMs: _mtimeMs,
      );
    } catch (error) {
      showBanner('保留我的版本失败：$error', isError: true);
      return const MarkdownConflictResolutionResult(resolved: false);
    }
  }

  Future<MarkdownConflictResolutionResult> _resolveConflictAdoptExternal({
    required String externalDiskText,
  }) async {
    final path = _filePath;
    if (path == null) {
      return const MarkdownConflictResolutionResult(resolved: false);
    }
    try {
      final file = File(path);
      final externalBytes = file.existsSync()
          ? file.readAsBytesSync()
          : Uint8List.fromList(utf8.encode(externalDiskText));
      final externalSha = sha256OfBytes(externalBytes);
      final externalText = _stripLeadingBom(
        utf8.decode(externalBytes, allowMalformed: true),
      );
      final mtimeMs = file.existsSync()
          ? file.statSync().modified.millisecondsSinceEpoch
          : DateTime.now().millisecondsSinceEpoch;

      _loadedContent = externalText;
      _liveContent = externalText;
      _baseSha256 = externalSha;
      _mtimeMs = mtimeMs;
      showBanner('已加载磁盘上的外部版本。');
      return MarkdownConflictResolutionResult(
        resolved: true,
        nextContent: externalText,
        contentSha256: externalSha,
        mtimeMs: mtimeMs,
      );
    } catch (error) {
      showBanner('加载外部版本失败：$error', isError: true);
      return const MarkdownConflictResolutionResult(resolved: false);
    }
  }

  static File _buildSiblingConflictFile(File originalFile) {
    final parent = originalFile.parent;
    final baseName = pathBasename(originalFile.path);
    final (:stem, :ext) = splitStemAndExt(baseName);
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp =
        '${now.year.toString().padLeft(4, '0')}-${two(now.month)}-'
        '${two(now.day)} ${two(now.hour)}${two(now.minute)}';
    final desired = '$stem (冲突副本 外部版本 $stamp)$ext';
    final uniqueName = dedupeName(desired, (candidate) {
      return File(pathJoin(parent.path, candidate)).existsSync();
    });
    return File(pathJoin(parent.path, uniqueName));
  }

  static bool _looksLikeBinaryBytes(Uint8List bytes) {
    final inspectLimit = bytes.length < 8192 ? bytes.length : 8192;
    for (var i = 0; i < inspectLimit; i++) {
      if (bytes[i] == 0) {
        return true;
      }
    }
    return false;
  }

  static String _normalizeAbsolutePath(String rawPath) {
    final abs = File(rawPath).absolute.path;
    try {
      return Uri.file(
        abs,
        windows: Platform.isWindows,
      ).normalizePath().toFilePath(windows: Platform.isWindows);
    } catch (_) {
      return abs;
    }
  }

  static String _stripLeadingBom(String input) {
    if (input.isNotEmpty && input.codeUnitAt(0) == 0xFEFF) {
      return input.substring(1);
    }
    return input;
  }

  @override
  void dispose() {
    _disposed = true;
    _bannerTimer?.cancel();
    unawaited(_maximizedSub?.cancel());
    unawaited(_focusSub?.cancel());
    unawaited(_externalSignalController.close());
    runtime.cleanupOnExit();
    super.dispose();
  }
}

class _StandaloneMarkdownDocumentAdapter extends MarkdownDocumentAdapter {
  _StandaloneMarkdownDocumentAdapter({required this.controller});

  final StandaloneEditorController controller;

  @override
  String get documentId => controller.currentDocumentId;

  @override
  String get displayTitle => controller.displayFileName;

  @override
  String get displayPath => controller.filePath ?? controller.displayFileName;

  @override
  bool get isPlainText => false;

  @override
  bool get isReadOnly => false;

  @override
  NoteEditorMode get editorMode => controller.editorMode;

  @override
  void toggleEditorMode() => controller.toggleEditorMode();

  @override
  Listenable get stateListenable => controller;

  @override
  bool get autoSaveEnabled =>
      controller.autoSave && controller.filePath != null;

  @override
  bool get draftsEnabled => false;

  @override
  bool get hasPendingMetadataChanges => controller.filePath == null;

  @override
  Stream<bool> get externalChangeSignals =>
      controller._externalSignalController.stream;

  @override
  void onDirtyStateChanged(String documentId, bool isDirty) {
    if (documentId == controller.currentDocumentId) {
      controller._setDirtyInternal(isDirty);
    }
  }

  @override
  void onContentEdited(String documentId, String content) {
    if (documentId == controller.currentDocumentId) {
      controller._onEditorContentEdited(content);
    }
  }

  @override
  void showBanner(String message, {bool isError = false}) {
    controller.showBanner(message, isError: isError);
  }

  @override
  MarkdownDocumentLoadResult loadDocument() {
    return MarkdownDocumentLoadResult(
      content: controller._loadedContent,
      persistedContent: controller._loadedContent,
      contentSha256: controller._baseSha256,
      mtimeMs: controller._mtimeMs,
      isDirty: false,
    );
  }

  @override
  Future<MarkdownDocumentSaveResult> saveDocument({
    required String documentId,
    required String content,
    required String? baseSha256,
    required bool showFeedback,
    required bool isDirty,
    required String lastPersistedContent,
  }) {
    return controller._saveLocalFile(
      content: content,
      baseSha256: baseSha256,
      lastPersistedContent: lastPersistedContent,
    );
  }

  @override
  Future<MarkdownExternalCheckResult> checkExternalModification({
    required String documentId,
    required String currentContent,
    required String? baseSha256,
    required bool isDirty,
    required bool fromExternalSignal,
  }) {
    return controller._checkExternalModification(
      currentContent: currentContent,
      baseSha256: baseSha256,
      isDirty: isDirty,
    );
  }

  @override
  Future<MarkdownConflictResolutionResult> resolveConflictKeepMine({
    required String documentId,
    required String localContent,
    required String externalDiskText,
  }) {
    return controller._resolveConflictKeepMine(
      localContent: localContent,
      externalDiskText: externalDiskText,
    );
  }

  @override
  Future<MarkdownConflictResolutionResult> resolveConflictAdoptExternal({
    required String documentId,
    required String localContent,
    required String externalDiskText,
  }) {
    return controller._resolveConflictAdoptExternal(
      externalDiskText: externalDiskText,
    );
  }
}
