import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/editor_controller.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/application/wysiwyg_document.dart';
import 'package:blink_client/ui/bfm_preview_view.dart';
import 'package:blink_client/ui/external_modify_banner.dart';
import 'package:blink_client/ui/file_history_panel.dart';

/// Typora-style dual-mode Markdown editor (`所见即所得` / `源代码`) for BLINK
/// long-form notes (`EntryKind.diary`).
///
/// Enforces all 5 CJK IME composition safety rules (`SPK-02`) in BOTH modes:
/// 1. Zero `TextEditingValue` mutation while `isValueComposing(value)` is true.
/// 2. Strictly 1:1 UTF-16 length-preserving `BlinkSyntaxTextController`.
/// 3. IME-first `FocusNode.onKeyEvent` returning `KeyEventResult.ignored` for
///    `Enter`/`Space`/`Tab`/`Esc`/arrows while composing.
/// 4. Safe `[[`, `#`, `@`, `/` autocomplete that only fires on collapsed,
///    non-composing selections and replaces atomically with `TextRange.empty`.
/// 5. Pure native Flutter block widgets + native active-block `TextField`.
class BlinkMarkdownEditor extends StatefulWidget {
  const BlinkMarkdownEditor({
    required this.workspace,
    this.entry,
    this.fileOpenerContext,
    this.externalReloadVersion = 0,
    this.externalReloadNotice,
    this.onDismissExternalNotice,
    this.targetLineIndex,
    this.jumpRequestVersion = 0,
    this.isMobile = false,
    this.onOpenEntry,
    this.onBack,
    this.onTagTap,
    this.externalFocusNode,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final RawEntry? entry;

  /// Optional format 2 file binding (`DEC-037`). When supplied, the editor
  /// reads and atomically writes the backing disk file through [FileVault]
  /// instead of legacy format 1 [RawEntry].
  final FileOpenerContext? fileOpenerContext;
  final int externalReloadVersion;
  final String? externalReloadNotice;
  final VoidCallback? onDismissExternalNotice;

  /// Optional 0-based Markdown line index to jump and scroll to.
  final int? targetLineIndex;

  /// Monotonic counter bumped per explicit jump request so re-jumping on an
  /// already-open file or the same line triggers reliably.
  final int jumpRequestVersion;
  final bool isMobile;
  final ValueChanged<String>? onOpenEntry;
  final VoidCallback? onBack;
  final ValueChanged<String>? onTagTap;
  final FocusNode? externalFocusNode;

  @override
  State<BlinkMarkdownEditor> createState() => _BlinkMarkdownEditorState();
}

class _BlinkMarkdownEditorState extends State<BlinkMarkdownEditor> {
  static const BfmEngine _bfm = BfmEngine();
  static const Duration _autoSaveDelay = Duration(milliseconds: 600);
  static const Duration _draftSaveDelay = Duration(milliseconds: 400);
  static const List<String> _codeLanguages = <String>[
    '',
    'dart',
    'python',
    'javascript',
    'typescript',
    'json',
    'bash',
    'sql',
    'markdown',
  ];
  static const List<String> _calloutKinds = <String>[
    'note',
    'insight',
    'tip',
    'warning',
    'danger',
  ];

  final OverlayPortalController _overlayController = OverlayPortalController();
  final LayerLink _autocompleteLink = LayerLink();
  final ScrollController _scrollController = ScrollController();

  late final BlinkSyntaxTextController _sourceController =
      BlinkSyntaxTextController(
        dimInlineMarkers: true,
        enableBlockPrefixes: true,
      );
  FocusNode? _ownedSourceFocusNode;

  final Map<String, BlinkSyntaxTextController> _blockControllers =
      <String, BlinkSyntaxTextController>{};
  final Map<String, FocusNode> _blockFocusNodes = <String, FocusNode>{};
  final Map<String, GlobalKey> _blockKeys = <String, GlobalKey>{};

  int _lastHandledJumpVersion = 0;
  int? _deferredJumpLineIndex;
  int? _deferredJumpVersion;

  String? _loadedEntryId;
  String? _loadedFileOsRelPath;
  String? _loadedFileBaseSha256;
  int? _loadedFileMtimeMs;
  String? _fileReadError;
  String _lastPersistedBodyMd = '';
  bool _privacyLocked = false;
  bool _pendingPrivacyDowngrade = false;
  List<String> _attachedBlobSha256s = const <String>[];

  late NoteEditorMode _syncedMode = _desiredEditorMode;
  List<WysiwygBlock> _blocks = <WysiwygBlock>[];
  int _activeBlockIndex = -1;

  bool _isDirty = false;
  bool _isSaving = false;
  bool _suppressListeners = false;
  Timer? _autoSaveTimer;
  Timer? _draftTimer;

  StreamSubscription<ScanReport>? _vaultReconcileSub;
  StreamSubscription<DerivationReport>? _vaultDerivationSub;
  FileVault? _subscribedFileVault;
  String? _localExternalReloadNotice;
  String? _externalConflictDiskBody;
  String? _externalConflictDiskSha;
  bool _resolvingExternalConflict = false;

  AutocompleteTrigger? _activeTrigger;
  List<AutocompleteCandidate> _candidates = const <AutocompleteCandidate>[];
  int _selectedCandidateIndex = 0;
  int _candidateQueryEpoch = 0;

  bool get _isFileMode => widget.fileOpenerContext != null;

  bool get _isPlainTextFile =>
      _isFileMode && widget.fileOpenerContext!.file.kind == VaultFileKind.text;

  NoteEditorMode get _desiredEditorMode => _isPlainTextFile
      ? NoteEditorMode.source
      : widget.workspace.noteEditorMode;

  FocusNode get _effectiveSourceFocusNode =>
      widget.externalFocusNode ?? (_ownedSourceFocusNode ??= FocusNode());

  bool get _isWysiwyg => _desiredEditorMode == NoteEditorMode.wysiwyg;

  bool get _isTrashed => _isFileMode
      ? widget.fileOpenerContext!.file.isDeleted
      : (widget.entry?.isDeleted ?? false);

  bool get _isCurrentlyPrivate =>
      _privacyLocked ||
      _bfm.parse(_currentSerializedMarkdown()).hasPrivateToken;

  bool get _showAutocomplete =>
      _activeTrigger != null && _candidates.isNotEmpty && !_isTrashed;

  BlinkSyntaxTextController? get _activeTextController {
    if (!_isWysiwyg) {
      return _sourceController;
    }
    if (_activeBlockIndex >= 0 && _activeBlockIndex < _blocks.length) {
      return _blockControllers[_blocks[_activeBlockIndex].id];
    }
    return null;
  }

  FocusNode? get _activeFocusNode {
    if (!_isWysiwyg) {
      return _effectiveSourceFocusNode;
    }
    if (_activeBlockIndex >= 0 && _activeBlockIndex < _blocks.length) {
      return _blockFocusNodes[_blocks[_activeBlockIndex].id];
    }
    return null;
  }

  bool get _isAnyControllerComposing {
    if (_sourceController.isComposing) {
      return true;
    }
    for (final ctrl in _blockControllers.values) {
      if (ctrl.isComposing) {
        return true;
      }
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    _sourceController.addListener(_onSourceTextChanged);
    _effectiveSourceFocusNode.onKeyEvent = _handleSourceKeyEvent;
    widget.workspace.addListener(_onWorkspaceChanged);
    widget.workspace.addDraftFlushHook(_flushForShutdown);
    if (_isFileMode) {
      _bindFileVaultStreams(widget.fileOpenerContext!.vault);
      _loadFile(widget.fileOpenerContext!);
    } else {
      _loadEntry(widget.entry);
    }
    _schedulePendingJumpIfNeeded();
  }

  void _bindFileVaultStreams(FileVault? vault) {
    if (identical(_subscribedFileVault, vault)) {
      return;
    }
    unawaited(_vaultReconcileSub?.cancel());
    unawaited(_vaultDerivationSub?.cancel());
    _vaultReconcileSub = null;
    _vaultDerivationSub = null;
    _subscribedFileVault = vault;
    if (vault == null || !vault.isOpen) {
      return;
    }
    _vaultReconcileSub = vault.reconcileReports.listen((report) {
      if (!mounted || !_isFileMode) {
        return;
      }
      final fid = _loadedEntryId;
      if (fid != null && report.modifiedFileIds.contains(fid)) {
        _checkDiskForExternalModification(fromExternalSignal: true);
      }
    }, onError: (_) {});
    _vaultDerivationSub = vault.derivationReports.listen((_) {
      if (!mounted || !_isFileMode) {
        return;
      }
      _checkDiskForExternalModification(fromExternalSignal: false);
    }, onError: (_) {});
  }

  @override
  void didUpdateWidget(covariant BlinkMarkdownEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workspace != widget.workspace) {
      oldWidget.workspace.removeListener(_onWorkspaceChanged);
      oldWidget.workspace.removeDraftFlushHook(_flushForShutdown);
      widget.workspace.addListener(_onWorkspaceChanged);
      widget.workspace.addDraftFlushHook(_flushForShutdown);
    }
    if (oldWidget.externalFocusNode != widget.externalFocusNode) {
      oldWidget.externalFocusNode?.onKeyEvent = null;
      _effectiveSourceFocusNode.onKeyEvent = _handleSourceKeyEvent;
    }

    if (_isFileMode) {
      final nextCtx = widget.fileOpenerContext!;
      final prevCtx = oldWidget.fileOpenerContext;
      _bindFileVaultStreams(nextCtx.vault);
      if (nextCtx.file.fileId != _loadedEntryId) {
        final prevId = _loadedEntryId;
        final prevWasFile = prevCtx != null;
        final prevOsRelPath = _loadedFileOsRelPath ?? prevCtx?.file.osRelPath;
        final prevBaseSha = _loadedFileBaseSha256;
        final prevOriginalPrivate = prevCtx?.isPrivate ?? false;
        final prevBody = _currentSerializedMarkdown();
        final prevPrivate = _privacyLocked;
        final prevAllowDowngrade = _pendingPrivacyDowngrade;
        final prevBlobs = List<String>.of(_attachedBlobSha256s);
        final prevDirty = _isDirty;
        final prevHadConflict = _externalConflictDiskBody != null;
        _isDirty = false;
        _pendingPrivacyDowngrade = false;
        _localExternalReloadNotice = null;
        _externalConflictDiskBody = null;
        _externalConflictDiskSha = null;
        _cancelTimers();
        if (prevId != null && prevWasFile) {
          oldWidget.workspace.fileWorkspace.setTabDirty(prevId, false);
        }
        if (prevId != null && prevDirty) {
          if (prevWasFile) {
            unawaited(
              _persistFileOnLeaveOrShutdown(
                fileId: prevId,
                osRelPath: prevOsRelPath ?? prevCtx.file.osRelPath,
                bodyMd: prevBody,
                baseSha256: prevBaseSha,
                hadExternalConflict: prevHadConflict,
                isPrivate: prevPrivate,
                originalWasPrivate: prevOriginalPrivate,
                allowPrivacyDowngrade: prevAllowDowngrade,
                workspace: oldWidget.workspace,
              ),
            );
          } else {
            unawaited(
              _persistNoteSnapshot(
                entryId: prevId,
                bodyMd: prevBody,
                isPrivate: prevPrivate,
                imageBlobSha256s: prevBlobs,
                workspace: oldWidget.workspace,
                allowPrivacyDowngrade: prevAllowDowngrade,
              ),
            );
          }
        }
        _lastHandledJumpVersion = 0;
        _deferredJumpLineIndex = null;
        _deferredJumpVersion = null;
        _loadFile(nextCtx);
      } else {
        if (_desiredEditorMode != _syncedMode) {
          _syncModeTransition(from: _syncedMode, to: _desiredEditorMode);
        }
        if (!_isDirty &&
            !_isSaving &&
            !_resolvingExternalConflict &&
            !_isAnyControllerComposing &&
            (widget.externalReloadVersion != oldWidget.externalReloadVersion ||
                nextCtx.file.osRelPath != _loadedFileOsRelPath ||
                nextCtx.file.contentSha256 != _loadedFileBaseSha256 ||
                nextCtx.file.mtimeMs != _loadedFileMtimeMs ||
                nextCtx.isPrivate != _privacyLocked)) {
          final isExternalRev =
              widget.externalReloadNotice != null ||
              (nextCtx.file.contentSha256 != null &&
                  _loadedFileBaseSha256 != null &&
                  nextCtx.file.contentSha256 != _loadedFileBaseSha256 &&
                  nextCtx.vault.isOpen &&
                  nextCtx.vault.history
                          .latestRevision(nextCtx.file.fileId)
                          ?.origin ==
                      RevisionOrigin.external);
          _loadFile(
            nextCtx,
            preserveActiveIndex: true,
            externalReloadNotice: isExternalRev ? '已载入外部修改' : null,
          );
        } else if (_isDirty &&
            !_isSaving &&
            !_resolvingExternalConflict &&
            nextCtx.file.contentSha256 != null &&
            _loadedFileBaseSha256 != null &&
            nextCtx.file.contentSha256 != _loadedFileBaseSha256) {
          _checkDiskForExternalModification(fromExternalSignal: true);
        }
      }
      _schedulePendingJumpIfNeeded();
      return;
    }
    _bindFileVaultStreams(null);

    final nextEntry = widget.entry;
    if (nextEntry?.id != _loadedEntryId ||
        oldWidget.fileOpenerContext != null) {
      final prevId = _loadedEntryId;
      final prevCtx = oldWidget.fileOpenerContext;
      final prevWasFile = prevCtx != null;
      final prevOsRelPath = _loadedFileOsRelPath ?? prevCtx?.file.osRelPath;
      final prevBaseSha = _loadedFileBaseSha256;
      final prevOriginalPrivate = prevCtx?.isPrivate ?? false;
      final prevBody = _currentSerializedMarkdown();
      final prevPrivate = _privacyLocked;
      final prevAllowDowngrade = _pendingPrivacyDowngrade;
      final prevBlobs = List<String>.of(_attachedBlobSha256s);
      final prevDirty = _isDirty;
      final prevHadConflict = _externalConflictDiskBody != null;
      _isDirty = false;
      _pendingPrivacyDowngrade = false;
      _localExternalReloadNotice = null;
      _externalConflictDiskBody = null;
      _externalConflictDiskSha = null;
      _cancelTimers();
      if (prevId != null && prevWasFile) {
        oldWidget.workspace.fileWorkspace.setTabDirty(prevId, false);
      }
      if (prevId != null && prevDirty) {
        if (prevWasFile) {
          unawaited(
            _persistFileOnLeaveOrShutdown(
              fileId: prevId,
              osRelPath: prevOsRelPath ?? prevCtx.file.osRelPath,
              bodyMd: prevBody,
              baseSha256: prevBaseSha,
              hadExternalConflict: prevHadConflict,
              isPrivate: prevPrivate,
              originalWasPrivate: prevOriginalPrivate,
              allowPrivacyDowngrade: prevAllowDowngrade,
              workspace: oldWidget.workspace,
            ),
          );
        } else {
          unawaited(
            _persistNoteSnapshot(
              entryId: prevId,
              bodyMd: prevBody,
              isPrivate: prevPrivate,
              imageBlobSha256s: prevBlobs,
              workspace: oldWidget.workspace,
              allowPrivacyDowngrade: prevAllowDowngrade,
            ),
          );
        }
      }
      _lastHandledJumpVersion = 0;
      _deferredJumpLineIndex = null;
      _deferredJumpVersion = null;
      _loadEntry(nextEntry);
    } else if (nextEntry != null &&
        !_isDirty &&
        !_isSaving &&
        !_isAnyControllerComposing) {
      final current = _currentSerializedMarkdown();
      if (nextEntry.bodyMd != current ||
          nextEntry.isPrivate != _privacyLocked ||
          !_listEquals(nextEntry.imageBlobSha256s, _attachedBlobSha256s)) {
        _loadEntry(nextEntry, preserveActiveIndex: true);
      }
    }
    _schedulePendingJumpIfNeeded();
  }

  @override
  void dispose() {
    final pendingId = _loadedEntryId;
    final pendingCtx = widget.fileOpenerContext;
    final pendingWasFile = _isFileMode;
    final pendingOsRelPath = _loadedFileOsRelPath ?? pendingCtx?.file.osRelPath;
    final pendingBaseSha = _loadedFileBaseSha256;
    final pendingOriginalPrivate = pendingCtx?.isPrivate ?? false;
    final pendingBody = _currentSerializedMarkdown();
    final pendingPrivate = _privacyLocked;
    final pendingAllowDowngrade = _pendingPrivacyDowngrade;
    final pendingBlobs = List<String>.of(_attachedBlobSha256s);
    final pendingDirty = _isDirty;
    final pendingTrashed = _isTrashed;
    final pendingHadExternalConflict = _externalConflictDiskBody != null;

    _isDirty = false;
    _pendingPrivacyDowngrade = false;
    _externalConflictDiskBody = null;
    _externalConflictDiskSha = null;
    _cancelTimers();
    unawaited(_vaultReconcileSub?.cancel());
    unawaited(_vaultDerivationSub?.cancel());
    _vaultReconcileSub = null;
    _vaultDerivationSub = null;
    _subscribedFileVault = null;
    if (pendingId != null && pendingWasFile) {
      widget.workspace.fileWorkspace.setTabDirty(pendingId, false);
    }
    widget.workspace.removeListener(_onWorkspaceChanged);
    widget.workspace.removeDraftFlushHook(_flushForShutdown);
    if (pendingId != null && pendingDirty && !pendingTrashed) {
      if (pendingWasFile && pendingOsRelPath != null) {
        unawaited(
          _persistFileOnLeaveOrShutdown(
            fileId: pendingId,
            osRelPath: pendingOsRelPath,
            bodyMd: pendingBody,
            baseSha256: pendingBaseSha,
            hadExternalConflict: pendingHadExternalConflict,
            isPrivate: pendingPrivate,
            originalWasPrivate: pendingOriginalPrivate,
            allowPrivacyDowngrade: pendingAllowDowngrade,
            workspace: widget.workspace,
          ),
        );
      } else if (!pendingWasFile) {
        unawaited(
          _persistNoteSnapshot(
            entryId: pendingId,
            bodyMd: pendingBody,
            isPrivate: pendingPrivate,
            imageBlobSha256s: pendingBlobs,
            workspace: widget.workspace,
            allowPrivacyDowngrade: pendingAllowDowngrade,
          ),
        );
      }
    }

    _sourceController.removeListener(_onSourceTextChanged);
    _sourceController.dispose();
    _effectiveSourceFocusNode.onKeyEvent = null;
    _ownedSourceFocusNode?.dispose();
    _disposeAllBlockControllers();
    _scrollController.dispose();
    super.dispose();
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  void _cancelTimers() {
    _autoSaveTimer?.cancel();
    _autoSaveTimer = null;
    _draftTimer?.cancel();
    _draftTimer = null;
  }

  void _disposeAllBlockControllers() {
    for (final ctrl in _blockControllers.values) {
      ctrl.dispose();
    }
    _blockControllers.clear();
    for (final node in _blockFocusNodes.values) {
      node.onKeyEvent = null;
      node.dispose();
    }
    _blockFocusNodes.clear();
    _blockKeys.clear();
  }

  GlobalKey _blockKeyFor(WysiwygBlock block) =>
      _blockKeys.putIfAbsent(block.id, GlobalKey.new);

  void _loadFile(
    FileOpenerContext ctx, {
    bool preserveActiveIndex = false,
    String? externalReloadNotice,
  }) {
    _cancelTimers();
    _dismissAutocomplete(notify: false);
    _loadedEntryId = ctx.file.fileId;
    _loadedFileOsRelPath = ctx.file.osRelPath;
    _loadedFileMtimeMs = ctx.file.mtimeMs;
    _fileReadError = null;
    _privacyLocked = ctx.isPrivate;
    _pendingPrivacyDowngrade = false;
    _attachedBlobSha256s = const <String>[];
    _isDirty = false;
    _isSaving = false;
    _externalConflictDiskBody = null;
    _externalConflictDiskSha = null;
    _localExternalReloadNotice = externalReloadNotice;
    _syncedMode = _desiredEditorMode;
    widget.workspace.fileWorkspace.setTabDirty(ctx.file.fileId, false);

    var body = '';
    Uint8List? rawBytes;
    if (!ctx.diskFile.existsSync()) {
      _fileReadError = '磁盘上找不到该文件，可能已被外部移动或删除。';
    } else {
      try {
        rawBytes = ctx.diskFile.readAsBytesSync();
        body = utf8.decode(rawBytes);
      } catch (error) {
        _fileReadError = '无法按 UTF-8 文本读取该文件：$error';
      }
    }
    _loadedFileBaseSha256 = rawBytes != null
        ? sha256OfBytes(rawBytes)
        : ctx.file.contentSha256;
    _lastPersistedBodyMd = body;

    _suppressListeners = true;
    try {
      _sourceController.value = TextEditingValue(
        text: body,
        selection: TextSelection.collapsed(offset: body.length),
        composing: TextRange.empty,
      );
      _disposeAllBlockControllers();
      _blocks = WysiwygDocument.parse(body);
      if (preserveActiveIndex &&
          _activeBlockIndex >= 0 &&
          _activeBlockIndex < _blocks.length) {
        // Keep current focused block index within bounds.
      } else if (!ctx.file.isDeleted && body.isEmpty && _isWysiwyg) {
        _activeBlockIndex = 0;
      } else {
        _activeBlockIndex = -1;
      }
    } finally {
      _suppressListeners = false;
    }

    if (!ctx.file.isDeleted && _fileReadError == null) {
      _maybeRestoreFileDraft(ctx);
    }
  }

  void _maybeRestoreFileDraft(FileOpenerContext ctx) {
    if (!ctx.vault.isOpen) {
      return;
    }
    final draft = ctx.vault.writer.readDraft('file:${ctx.file.fileId}');
    if (draft == null || draft.body == _lastPersistedBodyMd || _isDirty) {
      return;
    }
    final fileMtime = DateTime.fromMillisecondsSinceEpoch(
      ctx.file.mtimeMs,
      isUtc: true,
    );
    if (!draft.updatedAtUtc.isAfter(fileMtime)) {
      return;
    }
    _suppressListeners = true;
    try {
      _sourceController.value = TextEditingValue(
        text: draft.body,
        selection: TextSelection.collapsed(offset: draft.body.length),
        composing: TextRange.empty,
      );
      _disposeAllBlockControllers();
      _blocks = WysiwygDocument.parse(draft.body);
      _isDirty = true;
      widget.workspace.fileWorkspace.setTabDirty(ctx.file.fileId, true);
    } finally {
      _suppressListeners = false;
    }
  }

  void _loadEntry(RawEntry? entry, {bool preserveActiveIndex = false}) {
    _cancelTimers();
    _dismissAutocomplete(notify: false);
    _loadedEntryId = entry?.id;
    _loadedFileOsRelPath = null;
    _loadedFileBaseSha256 = null;
    _fileReadError = null;
    _lastPersistedBodyMd = entry?.bodyMd ?? '';
    _privacyLocked = entry?.isPrivate ?? false;
    _pendingPrivacyDowngrade = false;
    _attachedBlobSha256s = List<String>.unmodifiable(
      entry?.imageBlobSha256s ?? const <String>[],
    );
    _isDirty = false;
    _isSaving = false;
    _syncedMode = _desiredEditorMode;

    final body = entry?.bodyMd ?? '';
    _suppressListeners = true;
    try {
      _sourceController.value = TextEditingValue(
        text: body,
        selection: TextSelection.collapsed(offset: body.length),
        composing: TextRange.empty,
      );
      _disposeAllBlockControllers();
      _blocks = WysiwygDocument.parse(body);
      if (preserveActiveIndex &&
          _activeBlockIndex >= 0 &&
          _activeBlockIndex < _blocks.length) {
        // Keep current focused block index within bounds.
      } else if (entry != null && !entry.isDeleted && body.isEmpty) {
        // Start newly created empty notes ready to type immediately.
        _activeBlockIndex = 0;
      } else {
        _activeBlockIndex = -1;
      }
    } finally {
      _suppressListeners = false;
    }

    // Restore crash-recovery draft if newer than persisted entry body.
    if (entry != null && !entry.isDeleted) {
      unawaited(_maybeRestoreDraft(entry));
    }
  }

  Future<void> _maybeRestoreDraft(RawEntry entry) async {
    final vault = widget.workspace.vault;
    if (vault == null || !vault.isOpen) {
      return;
    }
    final draft = await vault.raw.loadDraft('entry:${entry.id}');
    if (!mounted || _loadedEntryId != entry.id || draft == null) {
      return;
    }
    if (draft.updatedAtUtc.isAfter(entry.updatedAtUtc) &&
        draft.bodyMd != entry.bodyMd &&
        !_isDirty) {
      _suppressListeners = true;
      try {
        _sourceController.value = TextEditingValue(
          text: draft.bodyMd,
          selection: TextSelection.collapsed(offset: draft.bodyMd.length),
          composing: TextRange.empty,
        );
        _disposeAllBlockControllers();
        _blocks = WysiwygDocument.parse(draft.bodyMd);
        _privacyLocked = draft.privacyLocked || entry.isPrivate;
        _attachedBlobSha256s = List<String>.unmodifiable(
          draft.imageBlobSha256s.isNotEmpty
              ? draft.imageBlobSha256s
              : entry.imageBlobSha256s,
        );
        _isDirty = true;
      } finally {
        _suppressListeners = false;
      }
      setState(() {});
    }
  }

  void _onWorkspaceChanged() {
    if (!mounted) {
      return;
    }
    final nextMode = _desiredEditorMode;
    if (nextMode != _syncedMode) {
      _syncModeTransition(from: _syncedMode, to: nextMode);
    }
  }

  void _syncModeTransition({
    required NoteEditorMode from,
    required NoteEditorMode to,
  }) {
    _syncedMode = to;
    _dismissAutocomplete(notify: false);
    _suppressListeners = true;
    try {
      if (to == NoteEditorMode.source) {
        final serialized = WysiwygDocument.serialize(_blocks);
        _sourceController.value = TextEditingValue(
          text: serialized,
          selection: TextSelection.collapsed(offset: serialized.length),
          composing: TextRange.empty,
        );
      } else {
        final parsed = WysiwygDocument.parse(_sourceController.text);
        _disposeAllBlockControllers();
        _blocks = parsed;
        _activeBlockIndex = -1;
      }
    } finally {
      _suppressListeners = false;
    }
    if (mounted) {
      setState(() {});
      if (to == NoteEditorMode.source && !_isTrashed) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_isWysiwyg) {
            _effectiveSourceFocusNode.requestFocus();
          }
        });
      }
    }
  }

  String _currentSerializedMarkdown() {
    if (_syncedMode == NoteEditorMode.source) {
      return _sourceController.text;
    }
    return WysiwygDocument.serialize(_blocks);
  }

  BlinkSyntaxTextController _controllerForBlock(WysiwygBlock block) {
    return _blockControllers.putIfAbsent(block.id, () {
      final isRawSyntaxBlock =
          block.type == WysiwygBlockType.table ||
          block.type == WysiwygBlockType.fold;
      final isCode = block.type == WysiwygBlockType.codeBlock;
      final ctrl = BlinkSyntaxTextController(
        text: block.text,
        dimInlineMarkers: true,
        enableBlockPrefixes: isRawSyntaxBlock,
        enableInlineSyntax: !isCode,
      );
      ctrl.addListener(() => _onBlockTextChanged(block.id));
      return ctrl;
    });
  }

  FocusNode _focusNodeForBlock(WysiwygBlock block) {
    return _blockFocusNodes.putIfAbsent(block.id, () {
      final node = FocusNode();
      node.onKeyEvent = (focusNode, event) =>
          _handleBlockKeyEvent(block.id, focusNode, event);
      node.addListener(() {
        if (!mounted) {
          return;
        }
        if (node.hasFocus) {
          final idx = _blocks.indexWhere((item) => item.id == block.id);
          if (idx >= 0 && _activeBlockIndex != idx) {
            setState(() => _activeBlockIndex = idx);
          }
        }
      });
      return node;
    });
  }

  void _removeBlockResources(String blockId) {
    final ctrl = _blockControllers.remove(blockId);
    final node = _blockFocusNodes.remove(blockId);
    _blockKeys.remove(blockId);
    if (node != null) {
      node.onKeyEvent = null;
      WidgetsBinding.instance.addPostFrameCallback((_) => node.dispose());
    }
    if (ctrl != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => ctrl.dispose());
    }
  }

  void _schedulePendingJumpIfNeeded() {
    final targetLine = widget.targetLineIndex;
    final version = widget.jumpRequestVersion;
    if (targetLine == null ||
        version == 0 ||
        version == _lastHandledJumpVersion ||
        _fileReadError != null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _fileReadError != null) {
        return;
      }
      final latestLine = widget.targetLineIndex;
      final latestVersion = widget.jumpRequestVersion;
      if (latestLine == null ||
          latestVersion == 0 ||
          latestVersion == _lastHandledJumpVersion) {
        return;
      }
      _performLineJump(latestLine, latestVersion);
    });
  }

  void _flushDeferredJumpIfReady() {
    final deferredLine = _deferredJumpLineIndex;
    final deferredVersion = _deferredJumpVersion;
    if (deferredLine == null ||
        deferredVersion == null ||
        deferredVersion == _lastHandledJumpVersion ||
        _isAnyControllerComposing) {
      return;
    }
    _deferredJumpLineIndex = null;
    _deferredJumpVersion = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _fileReadError != null ||
          deferredVersion == _lastHandledJumpVersion) {
        return;
      }
      _performLineJump(deferredLine, deferredVersion);
    });
  }

  void _performLineJump(int targetLineIndex, int requestVersion) {
    if (!mounted || _fileReadError != null) {
      return;
    }
    // SPK-02 Rule 1: never mutate TextEditingValue or hijack focus while any
    // controller has an active CJK IME composition range. Defer cleanly until
    // composition finishes.
    final sourceComposing =
        _sourceController.value.composing.isValid &&
        !_sourceController.value.composing.isCollapsed;
    if (_isAnyControllerComposing || sourceComposing) {
      _deferredJumpLineIndex = targetLineIndex;
      _deferredJumpVersion = requestVersion;
      return;
    }

    _lastHandledJumpVersion = requestVersion;
    _deferredJumpLineIndex = null;
    _deferredJumpVersion = null;
    _dismissAutocomplete(notify: false);

    if (!_isWysiwyg) {
      final text = _sourceController.text;
      final offset = WysiwygDocument.charOffsetForLine(text, targetLineIndex);
      if (!_isTrashed) {
        _suppressListeners = true;
        try {
          _sourceController.value = TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: offset),
            composing: TextRange.empty,
          );
        } finally {
          _suppressListeners = false;
        }
        _effectiveSourceFocusNode.requestFocus();
      }
      _scrollSourceToLine(text, targetLineIndex);
      return;
    }

    if (_blocks.isEmpty) {
      return;
    }
    final lookupMarkdown = _isDirty
        ? _currentSerializedMarkdown()
        : _lastPersistedBodyMd;
    final target = WysiwygDocument.locateBlockTargetForLine(
      lookupMarkdown,
      targetLineIndex,
    );
    final blockIdx = target.blockIndex.clamp(0, _blocks.length - 1);
    final targetBlock = _blocks[blockIdx];
    if (!_isTrashed && targetBlock.type != WysiwygBlockType.aiEmbed) {
      _focusBlock(blockIdx, caretOffset: target.caretOffset);
    }
    final targetBlockId = targetBlock.id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      final blockContext = _blockKeys[targetBlockId]?.currentContext;
      if (blockContext != null && blockContext.mounted) {
        unawaited(
          Scrollable.ensureVisible(
            blockContext,
            alignment: 0.3,
            duration: Duration.zero,
          ),
        );
      }
    });
  }

  void _scrollSourceToLine(String text, int targetLineIndex) {
    if (!_scrollController.hasClients) {
      return;
    }
    final position = _scrollController.position;
    final maxExtent = position.maxScrollExtent;
    if (maxExtent <= 0) {
      return;
    }
    final normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final totalLines = normalized.isEmpty ? 1 : normalized.split('\n').length;
    final clampedLine = targetLineIndex.clamp(0, totalLines - 1);
    final contentHeight = maxExtent + position.viewportDimension;
    final estimatedLineY = totalLines <= 1
        ? 0.0
        : (clampedLine / totalLines) * contentHeight;
    final desiredOffset = (estimatedLineY - position.viewportDimension * 0.3)
        .clamp(0.0, maxExtent);
    _scrollController.jumpTo(desiredOffset);
  }

  void _focusBlock(int index, {int? caretOffset}) {
    if (_isTrashed || index < 0 || index >= _blocks.length) {
      return;
    }
    final block = _blocks[index];
    if (block.type == WysiwygBlockType.aiEmbed) {
      return;
    }

    if (block.type == WysiwygBlockType.divider) {
      final node = _focusNodeForBlock(block);
      setState(() => _activeBlockIndex = index);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          node.requestFocus();
        }
      });
      return;
    }

    final ctrl = _controllerForBlock(block);
    final node = _focusNodeForBlock(block);

    // SPK-02 Rule 1: never overwrite TextEditingValue during IME composition.
    if (BlinkSyntaxTextController.isValueComposing(ctrl.value)) {
      return;
    }

    _suppressListeners = true;
    try {
      if (ctrl.text != block.text) {
        ctrl.text = block.text;
      }
      final targetOffset = (caretOffset ?? ctrl.text.length).clamp(
        0,
        ctrl.text.length,
      );
      ctrl.value = TextEditingValue(
        text: ctrl.text,
        selection: TextSelection.collapsed(offset: targetOffset),
        composing: TextRange.empty,
      );
    } finally {
      _suppressListeners = false;
    }

    setState(() => _activeBlockIndex = index);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        node.requestFocus();
      }
    });
  }

  void _focusEndOrAppendParagraph() {
    if (_isTrashed) {
      return;
    }
    if (_blocks.isEmpty) {
      _blocks = <WysiwygBlock>[
        WysiwygBlock(
          id: WysiwygDocument.nextBlockId(),
          type: WysiwygBlockType.paragraph,
        ),
      ];
      _focusBlock(0, caretOffset: 0);
      return;
    }
    final last = _blocks.last;
    if (last.type == WysiwygBlockType.paragraph || last.isTextMergeable) {
      _focusBlock(_blocks.length - 1, caretOffset: last.text.length);
      return;
    }
    final nextBlock = WysiwygBlock(
      id: WysiwygDocument.nextBlockId(),
      type: WysiwygBlockType.paragraph,
    );
    setState(() {
      _blocks = <WysiwygBlock>[..._blocks, nextBlock];
    });
    _focusBlock(_blocks.length - 1, caretOffset: 0);
  }

  void _markDirtyAndScheduleSave() {
    if (_localExternalReloadNotice != null ||
        widget.externalReloadNotice != null) {
      _localExternalReloadNotice = null;
      widget.onDismissExternalNotice?.call();
    }
    if (!_isDirty) {
      _isDirty = true;
      if (_isFileMode && _loadedEntryId != null) {
        widget.workspace.fileWorkspace.setTabDirty(_loadedEntryId!, true);
      }
      if (mounted) {
        setState(() {});
      }
    }
    _draftTimer?.cancel();
    _draftTimer = Timer(_draftSaveDelay, () {
      unawaited(_saveDraftNow());
    });
    _autoSaveTimer?.cancel();
    if (_externalConflictDiskBody == null) {
      _autoSaveTimer = Timer(_autoSaveDelay, () {
        unawaited(_saveNoteNow());
      });
    }
  }

  Future<void> _saveDraftNow() async {
    final entryId = _loadedEntryId;
    if (entryId == null || _isTrashed) {
      return;
    }
    if (_isFileMode) {
      final ctx = widget.fileOpenerContext;
      if (ctx == null || !ctx.vault.isOpen) {
        return;
      }
      ctx.vault.writer.saveDraft(
        FileDraft(
          draftKey: 'file:$entryId',
          fileId: entryId,
          osRelPath: ctx.file.osRelPath,
          body: _currentSerializedMarkdown(),
          baseSha256: _loadedFileBaseSha256,
          updatedAtUtc: DateTime.now().toUtc(),
        ),
      );
      return;
    }
    final vault = widget.workspace.vault;
    if (vault == null || !vault.isOpen) {
      return;
    }
    await vault.raw.saveDraft(
      EditorDraft(
        draftKey: 'entry:$entryId',
        bodyMd: _currentSerializedMarkdown(),
        entryKind: EntryKind.diary,
        privacyLocked: _privacyLocked,
        imageBlobSha256s: _attachedBlobSha256s,
        updatedAtUtc: DateTime.now().toUtc(),
      ),
    );
  }

  Future<void> _flushForShutdown() async {
    if (!mounted || !_isDirty) {
      return;
    }
    _cancelTimers();
    final entryId = _loadedEntryId;
    if (entryId == null || _isTrashed) {
      return;
    }
    final body = _currentSerializedMarkdown();
    final allowDowngrade = _pendingPrivacyDowngrade;
    final hadConflict = _externalConflictDiskBody != null;
    if (_isFileMode) {
      final ctx = widget.fileOpenerContext;
      final osRelPath = _loadedFileOsRelPath ?? ctx?.file.osRelPath;
      if (osRelPath == null) {
        throw BlinkException(
          code: BlinkErrorCode.ioError,
          message: '无法定位当前编辑的文件路径，已保留未保存内容。',
        );
      }
      final result = await _persistFileOnLeaveOrShutdown(
        fileId: entryId,
        osRelPath: osRelPath,
        bodyMd: body,
        baseSha256: _loadedFileBaseSha256,
        hadExternalConflict: hadConflict,
        isPrivate: _privacyLocked,
        originalWasPrivate: ctx?.isPrivate ?? false,
        allowPrivacyDowngrade: allowDowngrade,
        workspace: widget.workspace,
      );
      if (result.wroteConflictCopy) {
        if (mounted && _loadedEntryId == entryId) {
          _isDirty = false;
          _pendingPrivacyDowngrade = false;
          _externalConflictDiskBody = null;
          _externalConflictDiskSha = null;
          widget.workspace.fileWorkspace.setTabDirty(entryId, false);
        }
        return;
      }
      if (result.record != null) {
        if (mounted && _loadedEntryId == entryId) {
          _isDirty = false;
          _pendingPrivacyDowngrade = false;
          _lastPersistedBodyMd = body;
          _loadedFileBaseSha256 = result.record!.contentSha256;
          _loadedFileMtimeMs = result.record!.mtimeMs;
          widget.workspace.fileWorkspace.setTabDirty(entryId, false);
        }
        return;
      }
      if (mounted && _loadedEntryId == entryId) {
        _isDirty = true;
        _pendingPrivacyDowngrade = allowDowngrade;
        widget.workspace.fileWorkspace.setTabDirty(entryId, true);
      }
      throw BlinkException(
        code: BlinkErrorCode.ioError,
        message: '保存当前编辑的文件失败，已保留未保存内容。',
      );
    }
    final updated = await _persistNoteSnapshot(
      entryId: entryId,
      bodyMd: body,
      isPrivate: _privacyLocked,
      imageBlobSha256s: List<String>.of(_attachedBlobSha256s),
      workspace: widget.workspace,
      allowPrivacyDowngrade: allowDowngrade,
    );
    if (updated != null) {
      if (mounted && _loadedEntryId == entryId) {
        _isDirty = false;
        _pendingPrivacyDowngrade = false;
        _lastPersistedBodyMd = updated.bodyMd;
        _privacyLocked = updated.isPrivate;
        _attachedBlobSha256s = List<String>.unmodifiable(
          updated.imageBlobSha256s,
        );
      }
      return;
    }
    if (mounted && _loadedEntryId == entryId) {
      _isDirty = true;
      _pendingPrivacyDowngrade = allowDowngrade;
    }
    throw BlinkException(
      code: BlinkErrorCode.ioError,
      message: '保存当前编辑的笔记失败，已保留未保存内容。',
    );
  }

  Future<bool> _saveNoteNow({
    bool showFeedback = false,
    bool allowPrivacyDowngrade = false,
  }) async {
    if (_isAnyControllerComposing || _isTrashed) {
      return false;
    }
    final entryId = _loadedEntryId;
    if (entryId == null) {
      return false;
    }
    _cancelTimers();
    final body = _currentSerializedMarkdown();
    final effectiveAllowDowngrade =
        allowPrivacyDowngrade || _pendingPrivacyDowngrade;

    if (_isFileMode) {
      final ctx = widget.fileOpenerContext;
      if (ctx == null) {
        return false;
      }
      if (_externalConflictDiskBody != null) {
        return false;
      }
      final needsUpdate =
          _isDirty ||
          effectiveAllowDowngrade ||
          body != _lastPersistedBodyMd ||
          ctx.isPrivate != _privacyLocked;
      if (!needsUpdate) {
        if (showFeedback) {
          widget.workspace.showBanner('文件已是最新状态。');
        }
        return true;
      }
      // Guard against overwriting an external edit that landed on disk before
      // the watcher/scanner fired (`docs/design/file-vault.md` §6).
      if (ctx.vault.isOpen &&
          ctx.diskFile.existsSync() &&
          _loadedFileBaseSha256 != null) {
        try {
          final diskBytes = ctx.diskFile.readAsBytesSync();
          final diskSha = sha256OfBytes(diskBytes);
          if (diskSha != _loadedFileBaseSha256) {
            final diskText = utf8.decode(diskBytes, allowMalformed: true);
            if (diskText != _lastPersistedBodyMd) {
              if (ctx.vault.history.latestRevision(entryId)?.sha256 !=
                  diskSha) {
                await ctx.vault.history.recordTextVersion(
                  fileId: entryId,
                  bytes: diskBytes,
                  origin: RevisionOrigin.external,
                  sha256: diskSha,
                );
              }
              if (mounted) {
                setState(() {
                  _externalConflictDiskBody = diskText;
                  _externalConflictDiskSha = diskSha;
                });
              }
              return false;
            }
          }
        } catch (_) {}
      }
      if (mounted) {
        setState(() => _isSaving = true);
      }
      try {
        final updated = await _persistFileSnapshot(
          fileId: entryId,
          bodyMd: body,
          isPrivate: _privacyLocked,
          workspace: widget.workspace,
          allowPrivacyDowngrade: effectiveAllowDowngrade,
        );
        if (updated != null && mounted && _loadedEntryId == entryId) {
          _lastPersistedBodyMd = body;
          _loadedFileBaseSha256 =
              updated.contentSha256 ??
              sha256OfBytes(Uint8List.fromList(utf8.encode(body)));
          _loadedFileMtimeMs = updated.mtimeMs;
          _pendingPrivacyDowngrade = false;
          if (_currentSerializedMarkdown() == body) {
            _isDirty = false;
            widget.workspace.fileWorkspace.setTabDirty(entryId, false);
          }
          if (showFeedback) {
            widget.workspace.showBanner('文件已保存。');
          }
        }
        return updated != null;
      } finally {
        if (mounted) {
          setState(() => _isSaving = false);
        }
      }
    }

    final needsUpdate =
        _isDirty ||
        effectiveAllowDowngrade ||
        body != _lastPersistedBodyMd ||
        (widget.entry != null && widget.entry!.isPrivate != _privacyLocked) ||
        (widget.entry != null &&
            !_listEquals(widget.entry!.imageBlobSha256s, _attachedBlobSha256s));
    if (!needsUpdate) {
      if (showFeedback) {
        widget.workspace.showBanner('笔记已是最新状态。');
      }
      return widget.entry != null;
    }

    if (mounted) {
      setState(() => _isSaving = true);
    }
    try {
      final updated = await _persistNoteSnapshot(
        entryId: entryId,
        bodyMd: body,
        isPrivate: _privacyLocked,
        imageBlobSha256s: List<String>.of(_attachedBlobSha256s),
        workspace: widget.workspace,
        allowPrivacyDowngrade: effectiveAllowDowngrade,
      );
      if (updated != null && mounted && _loadedEntryId == entryId) {
        _lastPersistedBodyMd = updated.bodyMd;
        _privacyLocked = updated.isPrivate;
        _pendingPrivacyDowngrade = false;
        _attachedBlobSha256s = List<String>.unmodifiable(
          updated.imageBlobSha256s,
        );
        if (_currentSerializedMarkdown() == body) {
          _isDirty = false;
        }
        if (showFeedback) {
          widget.workspace.showBanner('笔记已保存。');
        }
      }
      return updated != null;
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  /// Safely persists unsaved local edits on file switch, module switch
  /// (`dispose`), or shutdown flush (`INV-01`, `INV-03`).
  ///
  /// When an external modification conflict is active (or disk SHA drifted
  /// from [baseSha256]), writes local unsaved content into a deduplicated
  /// sibling conflict copy and explicitly derives it with sticky privacy
  /// preserved (`forcePrivateSticky: keepPrivate`) without touching the
  /// external file on disk.
  static Future<({VaultFileRecord? record, bool wroteConflictCopy})>
  _persistFileOnLeaveOrShutdown({
    required String fileId,
    required String osRelPath,
    required String bodyMd,
    required String? baseSha256,
    required bool hadExternalConflict,
    required bool isPrivate,
    required bool originalWasPrivate,
    required bool allowPrivacyDowngrade,
    required BlinkWorkspaceController workspace,
  }) async {
    final vault = workspace.fileVault;
    if (vault == null || !vault.isOpen) {
      return (record: null, wroteConflictCopy: false);
    }
    final latestRec = vault.index.byId(fileId);
    final activeRelPath = latestRec?.osRelPath ?? osRelPath;
    final diskFile = vault.layout.fileOf(activeRelPath);
    var conflictDetected = hadExternalConflict;
    if (!conflictDetected && baseSha256 != null && diskFile.existsSync()) {
      try {
        final diskSha = sha256OfBytes(diskFile.readAsBytesSync());
        if (diskSha != baseSha256) {
          conflictDetected = true;
        }
      } catch (_) {}
    }

    if (conflictDetected) {
      final keepPrivate =
          isPrivate ||
          originalWasPrivate ||
          vault.privacy.getPrivacy(fileId).isPrivate;
      final conflictRel = _buildExternalConflictCopyPath(
        vault,
        activeRelPath,
        label: '本地未保存',
      );
      final written = await vault.writer.writeString(
        conflictRel,
        bodyMd,
        mustNotExist: true,
        origin: RevisionOrigin.app,
      );
      if (written.fileId != null) {
        await vault.derivations.deriveFile(
          written.fileId!,
          content: bodyMd,
          forcePrivateSticky: keepPrivate,
        );
      }
      try {
        vault.writer.discardDraft('file:$fileId');
      } catch (_) {}
      await workspace.fileWorkspace.refreshAll();
      workspace.fileWorkspace.showToast(
        '原文件已被外部修改，未保存内容已保留为冲突副本 ${pathBasename(conflictRel)}',
      );
      final conflictRecord = written.fileId != null
          ? vault.index.byId(written.fileId!)
          : null;
      return (record: conflictRecord, wroteConflictCopy: true);
    }

    final updated = await _persistFileSnapshot(
      fileId: fileId,
      bodyMd: bodyMd,
      isPrivate: isPrivate,
      workspace: workspace,
      allowPrivacyDowngrade: allowPrivacyDowngrade,
    );
    return (record: updated, wroteConflictCopy: false);
  }

  static Future<VaultFileRecord?> _persistFileSnapshot({
    required String fileId,
    required String bodyMd,
    required bool isPrivate,
    required BlinkWorkspaceController workspace,
    bool allowPrivacyDowngrade = false,
  }) async {
    final fileVault = workspace.fileVault;
    if (fileVault == null || !fileVault.isOpen) {
      return null;
    }
    final updated = await workspace.fileWorkspace.updateMarkdownFile(
      fileId: fileId,
      bodyMd: bodyMd,
      isPrivate: isPrivate,
      allowPrivacyDowngrade: allowPrivacyDowngrade,
    );
    if (updated != null) {
      try {
        fileVault.writer.discardDraft('file:$fileId');
      } catch (_) {}
    }
    return updated;
  }

  static Future<RawEntry?> _persistNoteSnapshot({
    required String entryId,
    required String bodyMd,
    required bool isPrivate,
    required List<String> imageBlobSha256s,
    required BlinkWorkspaceController workspace,
    bool allowPrivacyDowngrade = false,
  }) async {
    final vault = workspace.vault;
    if (vault == null || !vault.isOpen) {
      return null;
    }
    final updated = await workspace.updateNote(
      entryId,
      bodyMd: bodyMd,
      isPrivate: isPrivate,
      imageBlobSha256s: imageBlobSha256s,
      allowPrivacyDowngrade: allowPrivacyDowngrade,
    );
    if (updated != null) {
      try {
        await vault.raw.clearDraft('entry:$entryId');
      } catch (_) {}
    }
    return updated;
  }

  void _onSourceTextChanged() {
    if (_suppressListeners || !mounted || _isTrashed) {
      return;
    }
    // SPK-02 Rule 1: never mutate value or update autocomplete while composing.
    if (BlinkSyntaxTextController.isValueComposing(_sourceController.value)) {
      _dismissAutocomplete();
      return;
    }
    _markDirtyAndScheduleSave();
    _updateAutocompleteFor(_sourceController);
    _flushDeferredJumpIfReady();
  }

  void _onBlockTextChanged(String blockId) {
    if (_suppressListeners || !mounted || _isTrashed) {
      return;
    }
    final ctrl = _blockControllers[blockId];
    if (ctrl == null) {
      return;
    }
    // SPK-02 Rule 1: strictly guard against mutating text during CJK IME composition!
    if (BlinkSyntaxTextController.isValueComposing(ctrl.value)) {
      _dismissAutocomplete();
      return;
    }

    final idx = _blocks.indexWhere((b) => b.id == blockId);
    if (idx < 0) {
      return;
    }
    final current = _blocks[idx];
    final text = ctrl.text;

    // Live Typora prefix shortcuts on collapsed cursor (never while composing).
    if (ctrl.selection.isValid && ctrl.selection.isCollapsed) {
      if (current.type == WysiwygBlockType.paragraph) {
        final matched = WysiwygDocument.matchPrefixShortcut(text);
        if (matched != null &&
            matched.type != WysiwygBlockType.divider &&
            matched.type != WysiwygBlockType.codeBlock) {
          final transformed = current.copyWith(
            type: matched.type,
            level: matched.level,
            orderNumber: matched.orderNumber,
            taskStatus: matched.taskStatus,
            clearTaskStatus: matched.taskStatus == null,
            text: matched.remainingText,
          );
          _applyAtomicBlockTransform(
            idx,
            transformed,
            ctrl,
            matched.remainingText,
          );
          return;
        }
      } else if (current.type == WysiwygBlockType.bulletList) {
        final checkbox = WysiwygDocument.matchTaskCheckboxPrefix(text);
        if (checkbox != null) {
          final transformed = current.copyWith(
            type: WysiwygBlockType.taskItem,
            taskStatus: checkbox.status,
            text: checkbox.remainingText,
          );
          _applyAtomicBlockTransform(
            idx,
            transformed,
            ctrl,
            checkbox.remainingText,
          );
          return;
        }
      } else if (current.type == WysiwygBlockType.blockquote) {
        final callout = WysiwygDocument.matchCalloutPrefix(text);
        if (callout != null) {
          final transformed = current.copyWith(
            type: WysiwygBlockType.callout,
            calloutKind: callout.kind,
            text: callout.remainingText,
          );
          _applyAtomicBlockTransform(
            idx,
            transformed,
            ctrl,
            callout.remainingText,
          );
          return;
        }
      }
    }

    if (current.text != text) {
      _blocks = List<WysiwygBlock>.of(_blocks)
        ..[idx] = current.copyWith(text: text);
      _markDirtyAndScheduleSave();
    }
    _updateAutocompleteFor(ctrl);
    _flushDeferredJumpIfReady();
  }

  void _applyAtomicBlockTransform(
    int index,
    WysiwygBlock transformed,
    BlinkSyntaxTextController controller,
    String nextText,
  ) {
    _suppressListeners = true;
    try {
      _blocks = List<WysiwygBlock>.of(_blocks)..[index] = transformed;
      controller.value = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: nextText.length),
        composing: TextRange.empty,
      );
    } finally {
      _suppressListeners = false;
    }
    _dismissAutocomplete(notify: false);
    _markDirtyAndScheduleSave();
    if (mounted) {
      setState(() {});
    }
  }

  KeyEventResult _handleSourceKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    // SPK-02 Rule 3: IME-first key handling.
    if (BlinkSyntaxTextController.isValueComposing(_sourceController.value)) {
      if (_isImeNavigationOrCommitKey(event.logicalKey)) {
        return KeyEventResult.ignored;
      }
    }
    if (_handleCommonShortcuts(event)) {
      return KeyEventResult.handled;
    }
    return BlinkSyntaxTextController.handleImeFirstKeyEvent(
      _sourceController.value,
      event,
      hasOverlay: _showAutocomplete,
      onSubmit: () => unawaited(_saveNoteNow(showFeedback: true)),
      onDismissOverlay: _dismissAutocomplete,
      onSelectNextCandidate: _selectNextCandidate,
      onSelectPreviousCandidate: _selectPreviousCandidate,
      onAcceptCandidate: _acceptSelectedCandidate,
    );
  }

  KeyEventResult _handleBlockKeyEvent(
    String blockId,
    FocusNode node,
    KeyEvent event,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final idx = _blocks.indexWhere((b) => b.id == blockId);
    if (idx < 0) {
      return KeyEventResult.ignored;
    }
    final block = _blocks[idx];
    final ctrl = _blockControllers[blockId];
    final key = event.logicalKey;

    // SPK-02 Rule 3: while IME composition is active, NEVER intercept
    // Enter/Space/Tab/Esc/arrows!
    if (ctrl != null &&
        BlinkSyntaxTextController.isValueComposing(ctrl.value)) {
      if (_isImeNavigationOrCommitKey(key)) {
        return KeyEventResult.ignored;
      }
    }

    if (_handleCommonShortcuts(event)) {
      return KeyEventResult.handled;
    }

    // Autocomplete navigation when popup is visible.
    if (_showAutocomplete) {
      if (key == LogicalKeyboardKey.escape) {
        _dismissAutocomplete();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowDown) {
        _selectNextCandidate();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp) {
        _selectPreviousCandidate();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.tab ||
          key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.numpadEnter) {
        _acceptSelectedCandidate();
        return KeyEventResult.handled;
      }
    }

    // Divider block key handling.
    if (block.type == WysiwygBlockType.divider) {
      if (key == LogicalKeyboardKey.backspace ||
          key == LogicalKeyboardKey.delete) {
        _deleteBlockAndFocusNeighbor(idx);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.numpadEnter) {
        _insertParagraphAfter(idx);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp && idx > 0) {
        _focusBlock(idx - 1);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowDown && idx < _blocks.length - 1) {
        _focusBlock(idx + 1, caretOffset: 0);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (ctrl == null) {
      return KeyEventResult.ignored;
    }

    final isShift = HardwareKeyboard.instance.isShiftPressed;
    final isCtrlOrMeta =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;

    // Enter handling.
    if ((key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter) &&
        !isCtrlOrMeta) {
      final isMultilineRaw =
          block.type == WysiwygBlockType.codeBlock ||
          block.type == WysiwygBlockType.table ||
          block.type == WysiwygBlockType.fold ||
          block.type == WysiwygBlockType.callout;
      if (isMultilineRaw) {
        if (isShift) {
          _insertParagraphAfter(idx);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }

      // Shift+Enter inserts a soft newline inside paragraphs/blockquotes.
      if (isShift) {
        return KeyEventResult.ignored;
      }

      _handleBlockEnterSplit(idx, block, ctrl);
      return KeyEventResult.handled;
    }

    // Backspace at offset 0: unwrap structural block or merge with previous.
    if (key == LogicalKeyboardKey.backspace &&
        ctrl.selection.isValid &&
        ctrl.selection.isCollapsed &&
        ctrl.selection.baseOffset == 0) {
      if (block.type == WysiwygBlockType.heading ||
          block.type == WysiwygBlockType.bulletList ||
          block.type == WysiwygBlockType.orderedList ||
          block.type == WysiwygBlockType.taskItem ||
          block.type == WysiwygBlockType.blockquote ||
          block.type == WysiwygBlockType.callout) {
        final reverted = block.copyWith(
          type: WysiwygBlockType.paragraph,
          clearTaskStatus: true,
          clearCalloutKind: true,
        );
        _blocks = List<WysiwygBlock>.of(_blocks)..[idx] = reverted;
        _markDirtyAndScheduleSave();
        setState(() {});
        return KeyEventResult.handled;
      }

      if (block.type == WysiwygBlockType.codeBlock && ctrl.text.isEmpty) {
        final reverted = block.copyWith(
          type: WysiwygBlockType.paragraph,
          clearCodeLanguage: true,
        );
        ctrl.enableBlockPrefixes = false;
        _blocks = List<WysiwygBlock>.of(_blocks)..[idx] = reverted;
        _markDirtyAndScheduleSave();
        setState(() {});
        return KeyEventResult.handled;
      }

      if (block.type == WysiwygBlockType.paragraph && idx > 0) {
        final prev = _blocks[idx - 1];
        if (prev.type == WysiwygBlockType.divider) {
          final removed = _blocks[idx - 1];
          _removeBlockResources(removed.id);
          final nextBlocks = List<WysiwygBlock>.of(_blocks)..removeAt(idx - 1);
          setState(() {
            _blocks = nextBlocks;
            _activeBlockIndex = idx - 1;
          });
          _markDirtyAndScheduleSave();
          return KeyEventResult.handled;
        }
        if (prev.isTextMergeable) {
          final joinOffset = prev.text.length;
          final mergedText = '${prev.text}${block.text}';
          final removed = _blocks[idx];
          _removeBlockResources(removed.id);
          final nextBlocks = List<WysiwygBlock>.of(_blocks)
            ..[idx - 1] = prev.copyWith(text: mergedText)
            ..removeAt(idx);
          setState(() {
            _blocks = nextBlocks;
          });
          _markDirtyAndScheduleSave();
          _focusBlock(idx - 1, caretOffset: joinOffset);
          return KeyEventResult.handled;
        }
      }
    }

    // ArrowUp on first line moves smoothly to previous block.
    if (key == LogicalKeyboardKey.arrowUp &&
        !isShift &&
        !isCtrlOrMeta &&
        ctrl.selection.isValid &&
        ctrl.selection.isCollapsed &&
        idx > 0) {
      final beforeCaret = ctrl.text.substring(0, ctrl.selection.baseOffset);
      if (!beforeCaret.contains('\n')) {
        _focusBlock(idx - 1);
        return KeyEventResult.handled;
      }
    }

    // ArrowDown on last line moves smoothly to next block.
    if (key == LogicalKeyboardKey.arrowDown &&
        !isShift &&
        !isCtrlOrMeta &&
        ctrl.selection.isValid &&
        ctrl.selection.isCollapsed &&
        idx < _blocks.length - 1) {
      final afterCaret = ctrl.text.substring(ctrl.selection.baseOffset);
      if (!afterCaret.contains('\n')) {
        _focusBlock(idx + 1, caretOffset: 0);
        return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  bool _handleCommonShortcuts(KeyEvent event) {
    final isCtrlOrMeta =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (!isCtrlOrMeta) {
      return false;
    }
    if (event.logicalKey == LogicalKeyboardKey.slash) {
      _toggleEditorMode();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyS) {
      unawaited(_saveNoteNow(showFeedback: true));
      return true;
    }
    return false;
  }

  void _handleBlockEnterSplit(
    int idx,
    WysiwygBlock block,
    BlinkSyntaxTextController ctrl,
  ) {
    final text = ctrl.text;

    // On Enter inside paragraph, detect `---`/`***` -> divider and ```lang -> codeBlock.
    if (block.type == WysiwygBlockType.paragraph) {
      final matched = WysiwygDocument.matchPrefixShortcut(text.trim());
      if (matched != null && matched.type == WysiwygBlockType.divider) {
        final dividerBlock = WysiwygBlock(
          id: WysiwygDocument.nextBlockId(),
          type: WysiwygBlockType.divider,
          dividerMarker: text.trim().startsWith('*') ? '***' : '---',
        );
        final nextPara = WysiwygBlock(
          id: WysiwygDocument.nextBlockId(),
          type: WysiwygBlockType.paragraph,
        );
        _removeBlockResources(block.id);
        final nextBlocks = List<WysiwygBlock>.of(_blocks)
          ..[idx] = dividerBlock
          ..insert(idx + 1, nextPara);
        setState(() => _blocks = nextBlocks);
        _markDirtyAndScheduleSave();
        _focusBlock(idx + 1, caretOffset: 0);
        return;
      }
      if (matched != null && matched.type == WysiwygBlockType.codeBlock) {
        final codeBlock = block.copyWith(
          type: WysiwygBlockType.codeBlock,
          codeLanguage: matched.remainingText,
          text: '',
        );
        _applyAtomicBlockTransform(idx, codeBlock, ctrl, '');
        return;
      }
    }

    // Pressing Enter on an empty list/task/quote item exits back to paragraph.
    if ((block.isListLike || block.type == WysiwygBlockType.blockquote) &&
        text.trim().isEmpty) {
      final plain = block.copyWith(
        type: WysiwygBlockType.paragraph,
        clearTaskStatus: true,
        clearBlankLinesBefore: true,
      );
      _applyAtomicBlockTransform(idx, plain, ctrl, '');
      return;
    }

    final sel = ctrl.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(start, text.length) : text.length;
    final before = text.substring(0, start);
    final after = text.substring(end);

    final WysiwygBlock nextBlock;
    if (block.type == WysiwygBlockType.bulletList) {
      nextBlock = WysiwygBlock(
        id: WysiwygDocument.nextBlockId(),
        type: WysiwygBlockType.bulletList,
        listMarker: block.listMarker,
        indentPrefix: block.indentPrefix,
        text: after,
        blankLinesBefore: 0,
      );
    } else if (block.type == WysiwygBlockType.orderedList) {
      nextBlock = WysiwygBlock(
        id: WysiwygDocument.nextBlockId(),
        type: WysiwygBlockType.orderedList,
        orderNumber: block.orderNumber + 1,
        indentPrefix: block.indentPrefix,
        text: after,
        blankLinesBefore: 0,
      );
    } else if (block.type == WysiwygBlockType.taskItem) {
      nextBlock = WysiwygBlock(
        id: WysiwygDocument.nextBlockId(),
        type: WysiwygBlockType.taskItem,
        taskStatus: TaskStatus.open,
        listMarker: block.listMarker,
        indentPrefix: block.indentPrefix,
        text: after,
        blankLinesBefore: 0,
      );
    } else {
      nextBlock = WysiwygBlock(
        id: WysiwygDocument.nextBlockId(),
        type: WysiwygBlockType.paragraph,
        text: after,
      );
    }

    _suppressListeners = true;
    try {
      ctrl.value = TextEditingValue(
        text: before,
        selection: TextSelection.collapsed(offset: before.length),
        composing: TextRange.empty,
      );
      final updated = List<WysiwygBlock>.of(_blocks)
        ..[idx] = block.copyWith(text: before)
        ..insert(idx + 1, nextBlock);
      _blocks = updated;
    } finally {
      _suppressListeners = false;
    }

    _dismissAutocomplete(notify: false);
    _markDirtyAndScheduleSave();
    setState(() {});
    _focusBlock(idx + 1, caretOffset: 0);
  }

  void _insertParagraphAfter(int idx) {
    final nextPara = WysiwygBlock(
      id: WysiwygDocument.nextBlockId(),
      type: WysiwygBlockType.paragraph,
    );
    final nextBlocks = List<WysiwygBlock>.of(_blocks)
      ..insert(idx + 1, nextPara);
    setState(() => _blocks = nextBlocks);
    _markDirtyAndScheduleSave();
    _focusBlock(idx + 1, caretOffset: 0);
  }

  void _deleteBlockAndFocusNeighbor(int idx) {
    final removed = _blocks[idx];
    _removeBlockResources(removed.id);
    final nextBlocks = List<WysiwygBlock>.of(_blocks)..removeAt(idx);
    if (nextBlocks.isEmpty) {
      nextBlocks.add(
        WysiwygBlock(
          id: WysiwygDocument.nextBlockId(),
          type: WysiwygBlockType.paragraph,
        ),
      );
    }
    setState(() => _blocks = nextBlocks);
    _markDirtyAndScheduleSave();
    final targetIdx = (idx - 1).clamp(0, nextBlocks.length - 1);
    _focusBlock(targetIdx);
  }

  static bool _isImeNavigationOrCommitKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter ||
      key == LogicalKeyboardKey.space ||
      key == LogicalKeyboardKey.tab ||
      key == LogicalKeyboardKey.escape ||
      key == LogicalKeyboardKey.arrowUp ||
      key == LogicalKeyboardKey.arrowDown ||
      key == LogicalKeyboardKey.arrowLeft ||
      key == LogicalKeyboardKey.arrowRight;

  void _toggleEditorMode() {
    if (_isAnyControllerComposing || _isPlainTextFile) {
      return;
    }
    widget.workspace.toggleNoteEditorMode();
  }

  // ---- Autocomplete management (SPK-02 Rule 4) ----

  void _updateAutocompleteFor(BlinkSyntaxTextController controller) {
    final trigger = BlinkSyntaxTextController.detectAutocompleteTrigger(
      controller.value,
    );
    _activeTrigger = trigger;
    if (trigger == null) {
      _dismissAutocomplete();
      return;
    }
    final epoch = ++_candidateQueryEpoch;
    unawaited(_loadAutocompleteCandidates(trigger, epoch));
  }

  Future<void> _loadAutocompleteCandidates(
    AutocompleteTrigger trigger,
    int epoch,
  ) async {
    final List<AutocompleteCandidate> results;
    if (_isFileMode) {
      results = await _queryFileVaultAutocomplete(
        widget.fileOpenerContext!,
        trigger,
      );
    } else {
      results = await BlinkEditorController.queryAutocompleteCandidates(
        widget.workspace.vault,
        trigger,
        excludeEntryId: _loadedEntryId,
      );
    }
    if (!mounted || epoch != _candidateQueryEpoch) {
      return;
    }
    setState(() {
      _candidates = results;
      _selectedCandidateIndex = 0;
    });
    _syncOverlayPortal();
  }

  Future<List<AutocompleteCandidate>> _queryFileVaultAutocomplete(
    FileOpenerContext ctx,
    AutocompleteTrigger trigger,
  ) async {
    if (trigger.kind == AutocompleteTriggerKind.slash ||
        trigger.kind == AutocompleteTriggerKind.contextBind) {
      return BlinkEditorController.queryAutocompleteCandidates(null, trigger);
    }
    final query = trigger.query.trim().toLowerCase();
    if (trigger.kind == AutocompleteTriggerKind.tag) {
      final counts = ctx.vault.repository.listTagCounts();
      final tags = <String>{'private', ...counts.keys}.toList()..sort();
      final matches = <AutocompleteCandidate>[];
      for (final tag in tags) {
        if (query.isEmpty || tag.toLowerCase().contains(query)) {
          final count = counts[tag] ?? 0;
          matches.add(
            AutocompleteCandidate(
              label: '#$tag',
              subtitle: tag == 'private'
                  ? '仅存本机，不上传云端'
                  : (count > 0 ? '$count 篇文件使用' : '新建标签'),
              insertText: '#$tag ',
              isPrivate: tag == 'private',
            ),
          );
        }
      }
      return matches.take(12).toList(growable: false);
    }
    if (trigger.kind == AutocompleteTriggerKind.wikiLink) {
      final snapshot = ctx.vault.links.buildLookupSnapshot();
      final matched = ctx.vault.links.listWikiLinkCandidates(
        query: query,
        includeExcluded: false,
        excludeFileId: ctx.file.fileId,
        limit: 12,
        snapshot: snapshot,
      );
      return matched
          .map((rec) {
            final title = rec.title ?? rec.relPath;
            final target = ctx.vault.links.formatShortestWikiTarget(
              rec.relPath,
              omitMdExtension: rec.kind == VaultFileKind.markdown,
              snapshot: snapshot,
            );
            return AutocompleteCandidate(
              label: title,
              subtitle: rec.relPath,
              insertText: '[[$target]]',
            );
          })
          .toList(growable: false);
    }
    return const <AutocompleteCandidate>[];
  }

  void _syncOverlayPortal() {
    if (!mounted) {
      return;
    }
    final shouldShowDesktopOverlay = !widget.isMobile && _showAutocomplete;
    if (shouldShowDesktopOverlay && !_overlayController.isShowing) {
      _overlayController.show();
    } else if (!shouldShowDesktopOverlay && _overlayController.isShowing) {
      _overlayController.hide();
    }
  }

  void _dismissAutocomplete({bool notify = true}) {
    final hadAny = _activeTrigger != null || _candidates.isNotEmpty;
    _activeTrigger = null;
    _candidates = const <AutocompleteCandidate>[];
    _selectedCandidateIndex = 0;
    if (_overlayController.isShowing) {
      _overlayController.hide();
    }
    if (notify && hadAny && mounted) {
      setState(() {});
    }
  }

  void _selectNextCandidate() {
    if (_candidates.isEmpty) {
      return;
    }
    setState(() {
      _selectedCandidateIndex =
          (_selectedCandidateIndex + 1) % _candidates.length;
    });
  }

  void _selectPreviousCandidate() {
    if (_candidates.isEmpty) {
      return;
    }
    setState(() {
      _selectedCandidateIndex =
          (_selectedCandidateIndex - 1 + _candidates.length) %
          _candidates.length;
    });
  }

  void _acceptSelectedCandidate() {
    if (!_showAutocomplete) {
      return;
    }
    final idx = _selectedCandidateIndex.clamp(0, _candidates.length - 1);
    _acceptCandidate(_candidates[idx]);
  }

  void _acceptCandidate(AutocompleteCandidate candidate) {
    final trigger = _activeTrigger;
    final ctrl = _activeTextController;
    if (trigger == null || ctrl == null) {
      return;
    }

    // In WYSIWYG mode, structured `/` templates (`/insight`, `/note`,
    // `/warning`, `/fold`, `/task`) convert in-place into native WysiwygBlocks
    // instead of leaving raw multi-line Markdown syntax inside a paragraph.
    if (_isWysiwyg &&
        trigger.kind == AutocompleteTriggerKind.slash &&
        _activeBlockIndex >= 0 &&
        _activeBlockIndex < _blocks.length &&
        _tryApplyWysiwygSlashTemplate(trigger, candidate, ctrl)) {
      if (candidate.isPrivate) {
        _privacyLocked = true;
      }
      _dismissAutocomplete();
      _markDirtyAndScheduleSave();
      return;
    }

    final applied = ctrl.applyAutocompleteSelection(
      trigger,
      candidate.insertText,
    );
    if (!applied) {
      return;
    }
    if (candidate.isPrivate) {
      _privacyLocked = true;
    }
    _dismissAutocomplete();
    _markDirtyAndScheduleSave();
  }

  bool _tryApplyWysiwygSlashTemplate(
    AutocompleteTrigger trigger,
    AutocompleteCandidate candidate,
    BlinkSyntaxTextController ctrl,
  ) {
    // SPK-02 Rule 1: never mutate TextEditingValue while IME composing.
    if (ctrl.isComposing) {
      return false;
    }
    final text = ctrl.text;
    if (trigger.triggerStart < 0 ||
        trigger.triggerEnd > text.length ||
        trigger.triggerStart > trigger.triggerEnd) {
      return false;
    }
    final parsed = WysiwygDocument.parse(candidate.insertText.trimRight());
    if (parsed.length != 1) {
      return false;
    }
    final template = parsed.first;
    if (template.type == WysiwygBlockType.paragraph) {
      return false;
    }

    final idx = _activeBlockIndex;
    final current = _blocks[idx];
    final before = text.substring(0, trigger.triggerStart);
    final after = text.substring(trigger.triggerEnd);

    if (before.trim().isEmpty && after.trim().isEmpty) {
      final converted = current.copyWith(
        type: template.type,
        text: template.text,
        level: template.level,
        orderNumber: template.orderNumber,
        taskStatus: template.taskStatus,
        clearTaskStatus: template.taskStatus == null,
        calloutKind: template.calloutKind,
        clearCalloutKind: template.calloutKind == null,
        codeLanguage: template.codeLanguage,
        clearCodeLanguage: template.codeLanguage == null,
      );
      _applyAtomicBlockTransform(idx, converted, ctrl, converted.text);
      if (converted.type == WysiwygBlockType.fold) {
        _blockFocusNodes[current.id]?.unfocus();
        if (mounted) {
          setState(() => _activeBlockIndex = -1);
        }
      }
      return true;
    }

    final trimmedBefore = before.trimRight();
    final trimmedAfter = after.trimLeft();
    final insertedBlock = template.copyWith(id: WysiwygDocument.nextBlockId());
    final nextBlocks = List<WysiwygBlock>.of(_blocks)
      ..[idx] = current.copyWith(text: trimmedBefore)
      ..insert(idx + 1, insertedBlock);
    if (trimmedAfter.isNotEmpty) {
      nextBlocks.insert(
        idx + 2,
        WysiwygBlock(
          id: WysiwygDocument.nextBlockId(),
          type: WysiwygBlockType.paragraph,
          text: trimmedAfter,
        ),
      );
    }

    _suppressListeners = true;
    try {
      ctrl.value = TextEditingValue(
        text: trimmedBefore,
        selection: TextSelection.collapsed(offset: trimmedBefore.length),
        composing: TextRange.empty,
      );
      _blocks = nextBlocks;
    } finally {
      _suppressListeners = false;
    }

    if (insertedBlock.type == WysiwygBlockType.fold) {
      _blockFocusNodes[current.id]?.unfocus();
      if (mounted) {
        setState(() => _activeBlockIndex = -1);
      }
    } else {
      if (mounted) {
        setState(() {});
      }
      _focusBlock(idx + 1, caretOffset: insertedBlock.text.length);
    }
    return true;
  }

  // ---- Toolbar Formatting Actions (ALL strictly IME guarded) ----

  void _applyInlineWrap(String prefix, String suffix, String placeholder) {
    if (_isTrashed || _isAnyControllerComposing) {
      return;
    }
    if (_isWysiwyg &&
        (_activeBlockIndex < 0 || _activeBlockIndex >= _blocks.length)) {
      _focusEndOrAppendParagraph();
    }
    final ctrl = _activeTextController;
    if (ctrl == null || ctrl.isComposing) {
      return;
    }
    final sel = ctrl.selection;
    final text = ctrl.text;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(start, text.length) : text.length;
    final selected = text.substring(start, end);
    final inner = selected.isEmpty ? placeholder : selected;
    final inserted = '$prefix$inner$suffix';
    final nextText = text.replaceRange(start, end, inserted);
    final nextSelection = selected.isEmpty
        ? TextSelection(
            baseOffset: start + prefix.length,
            extentOffset: start + prefix.length + inner.length,
          )
        : TextSelection.collapsed(offset: start + inserted.length);

    ctrl.value = TextEditingValue(
      text: nextText,
      selection: nextSelection,
      composing: TextRange.empty,
    );
    _activeFocusNode?.requestFocus();
  }

  void _cycleHeadingFormat() {
    if (_isTrashed || _isAnyControllerComposing) {
      return;
    }
    if (!_isWysiwyg) {
      _sourceController.insertSnippetIfNotComposing('# ');
      _effectiveSourceFocusNode.requestFocus();
      return;
    }
    final idx = _activeBlockIndex.clamp(0, _blocks.length - 1);
    if (_blocks.isEmpty) {
      return;
    }
    final block = _blocks[idx];
    final WysiwygBlock next;
    if (block.type != WysiwygBlockType.heading) {
      next = block.copyWith(
        type: WysiwygBlockType.heading,
        level: 1,
        clearTaskStatus: true,
        clearCalloutKind: true,
      );
    } else if (block.level < 3) {
      next = block.copyWith(level: block.level + 1);
    } else {
      next = block.copyWith(type: WysiwygBlockType.paragraph);
    }
    setState(() {
      _blocks = List<WysiwygBlock>.of(_blocks)..[idx] = next;
    });
    _markDirtyAndScheduleSave();
    _focusBlock(idx);
  }

  void _toggleBlockFormat(WysiwygBlockType targetType, String sourceSnippet) {
    if (_isTrashed || _isAnyControllerComposing) {
      return;
    }
    if (!_isWysiwyg) {
      _sourceController.insertSnippetIfNotComposing(sourceSnippet);
      _effectiveSourceFocusNode.requestFocus();
      return;
    }
    if (_blocks.isEmpty) {
      return;
    }
    final idx = _activeBlockIndex < 0
        ? _blocks.length - 1
        : _activeBlockIndex.clamp(0, _blocks.length - 1);
    final block = _blocks[idx];

    if (targetType == WysiwygBlockType.codeBlock) {
      final next = block.type == WysiwygBlockType.codeBlock
          ? block.copyWith(
              type: WysiwygBlockType.paragraph,
              clearCodeLanguage: true,
            )
          : block.copyWith(
              type: WysiwygBlockType.codeBlock,
              codeLanguage: '',
              clearTaskStatus: true,
              clearCalloutKind: true,
            );
      setState(() {
        _blocks = List<WysiwygBlock>.of(_blocks)..[idx] = next;
      });
      _markDirtyAndScheduleSave();
      _focusBlock(idx);
      return;
    }

    final next = block.type == targetType
        ? block.copyWith(
            type: WysiwygBlockType.paragraph,
            clearTaskStatus: true,
            clearCalloutKind: true,
          )
        : block.copyWith(
            type: targetType,
            taskStatus: targetType == WysiwygBlockType.taskItem
                ? TaskStatus.open
                : null,
            clearTaskStatus: targetType != WysiwygBlockType.taskItem,
            clearCalloutKind: true,
          );
    setState(() {
      _blocks = List<WysiwygBlock>.of(_blocks)..[idx] = next;
    });
    _markDirtyAndScheduleSave();
    _focusBlock(idx);
  }

  void _toggleTaskItemAt(int index) {
    if (_isTrashed || index < 0 || index >= _blocks.length) {
      return;
    }
    final block = _blocks[index];
    if (block.type != WysiwygBlockType.taskItem) {
      return;
    }
    final isDone = block.taskStatus == TaskStatus.done;
    final nextStatus = isDone ? TaskStatus.open : TaskStatus.done;
    setState(() {
      _blocks = List<WysiwygBlock>.of(_blocks)
        ..[index] = block.copyWith(taskStatus: nextStatus);
    });
    _isDirty = true;
    unawaited(_saveNoteNow());
  }

  Future<void> _attachFile() async {
    if (_isTrashed || _loadedEntryId == null) {
      return;
    }
    if (_isFileMode) {
      final ctx = widget.fileOpenerContext;
      if (ctx == null || !ctx.vault.isOpen) {
        return;
      }
      final picked = await widget.workspace.filePicker.pickFileToOpen(
        title: '添加附件',
      );
      if (picked == null || picked.trim().isEmpty || !mounted) {
        return;
      }
      try {
        final saved = await ctx.vault.repository.saveAttachmentFromFile(
          sourceFile: File(picked),
          sourceNoteOsRelPath: ctx.file.osRelPath,
        );
        await widget.workspace.fileWorkspace.refreshAll();
        final snippet = saved.embedMarkdown;
        if (!_isAnyControllerComposing) {
          if (_isWysiwyg) {
            if (_activeBlockIndex < 0 || _activeBlockIndex >= _blocks.length) {
              _focusEndOrAppendParagraph();
            }
            _activeTextController?.insertSnippetIfNotComposing(snippet);
          } else {
            _sourceController.insertSnippetIfNotComposing(snippet);
          }
          _markDirtyAndScheduleSave();
          await _saveNoteNow();
        }
        widget.workspace.showBanner('已添加附件并插入引用。');
      } catch (error) {
        widget.workspace.showBanner('添加附件失败：$error', isError: true);
      }
      return;
    }
    final blob = await widget.workspace.importFileFromPicker();
    if (blob == null || !mounted) {
      return;
    }
    if (!_attachedBlobSha256s.contains(blob.sha256)) {
      setState(() {
        _attachedBlobSha256s = List<String>.unmodifiable(<String>[
          ..._attachedBlobSha256s,
          blob.sha256,
        ]);
        _isDirty = true;
      });
      await _saveNoteNow();
    }
  }

  Future<void> _detachBlob(String sha256) async {
    if (_isTrashed || _loadedEntryId == null) {
      return;
    }
    setState(() {
      _attachedBlobSha256s = List<String>.unmodifiable(
        _attachedBlobSha256s.where((item) => item != sha256),
      );
      _isDirty = true;
    });
    await _saveNoteNow();
  }

  void _replaceBodyPreservingMode(String nextMd) {
    final oldControllers = _blockControllers.values.toList(growable: false);
    final oldFocusNodes = _blockFocusNodes.values.toList(growable: false);
    _blockControllers.clear();
    _blockFocusNodes.clear();
    for (final node in oldFocusNodes) {
      node.onKeyEvent = null;
    }
    if (oldControllers.isNotEmpty || oldFocusNodes.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final node in oldFocusNodes) {
          node.dispose();
        }
        for (final ctrl in oldControllers) {
          ctrl.dispose();
        }
      });
    }

    _suppressListeners = true;
    try {
      final sourceOffset = _sourceController.selection.isValid
          ? _sourceController.selection.baseOffset.clamp(0, nextMd.length)
          : nextMd.length;
      _sourceController.value = TextEditingValue(
        text: nextMd,
        selection: TextSelection.collapsed(offset: sourceOffset),
        composing: TextRange.empty,
      );
      final prevActiveIndex = _activeBlockIndex;
      _blocks = WysiwygDocument.parse(nextMd);
      if (prevActiveIndex >= 0 && prevActiveIndex < _blocks.length) {
        _activeBlockIndex = prevActiveIndex;
      } else {
        _activeBlockIndex = -1;
      }
    } finally {
      _suppressListeners = false;
    }
  }

  Future<void> _togglePrivacy() async {
    if (_isTrashed || _loadedEntryId == null || _isAnyControllerComposing) {
      return;
    }
    final currentlyPrivate = _isCurrentlyPrivate;
    if (currentlyPrivate) {
      if (_isFileMode) {
        final fileCtx = widget.fileOpenerContext;
        if (fileCtx != null &&
            fileCtx.vault.isOpen &&
            fileCtx.vault.privacy.isPathInPrivateFolder(
              fileCtx.file.osRelPath,
            )) {
          widget.workspace.showBanner(
            '该文件位于私密文件夹内，无法取消私密；请移出私密文件夹或取消上级文件夹的私密标记。',
            isError: true,
          );
          return;
        }
      }
      final prevMd = _currentSerializedMarkdown();
      final prevPrivacyLocked = _privacyLocked;
      final prevPendingDowngrade = _pendingPrivacyDowngrade;
      final prevDirty = _isDirty;
      final cleanedMd = _bfm.stripPrivateTokens(prevMd);
      if (cleanedMd != prevMd) {
        _replaceBodyPreservingMode(cleanedMd);
      }
      setState(() {
        _privacyLocked = false;
        _pendingPrivacyDowngrade = true;
        _isDirty = true;
      });
      final saved = await _saveNoteNow(allowPrivacyDowngrade: true);
      if (!mounted) {
        return;
      }
      if (saved) {
        widget.workspace.showBanner('已取消私密，恢复为常规笔记。');
      } else {
        if (_currentSerializedMarkdown() == cleanedMd && cleanedMd != prevMd) {
          _replaceBodyPreservingMode(prevMd);
        }
        setState(() {
          _privacyLocked = prevPrivacyLocked;
          _pendingPrivacyDowngrade = prevPendingDowngrade;
          _isDirty = prevDirty;
        });
        if (_isFileMode && _loadedEntryId != null) {
          widget.workspace.fileWorkspace.setTabDirty(
            _loadedEntryId!,
            prevDirty,
          );
        }
      }
    } else {
      final prevPrivacyLocked = _privacyLocked;
      final prevPendingDowngrade = _pendingPrivacyDowngrade;
      final prevDirty = _isDirty;
      setState(() {
        _privacyLocked = true;
        _pendingPrivacyDowngrade = false;
        _isDirty = true;
      });
      final saved = await _saveNoteNow();
      if (!mounted) {
        return;
      }
      if (saved) {
        widget.workspace.showBanner('已设为私密，仅存本机。');
      } else {
        setState(() {
          _privacyLocked = prevPrivacyLocked;
          _pendingPrivacyDowngrade = prevPendingDowngrade;
          _isDirty = prevDirty;
        });
        if (_isFileMode && _loadedEntryId != null) {
          widget.workspace.fileWorkspace.setTabDirty(
            _loadedEntryId!,
            prevDirty,
          );
        }
      }
    }
  }

  Future<void> _copyMarkdown() async {
    final md = _currentSerializedMarkdown();
    await Clipboard.setData(ClipboardData(text: md));
    widget.workspace.showBanner('已复制 Markdown 原文。');
  }

  Future<void> _softDeleteActiveNote() async {
    if (_isFileMode) {
      final ctx = widget.fileOpenerContext;
      if (ctx == null) {
        return;
      }
      _cancelTimers();
      _isDirty = false;
      widget.workspace.fileWorkspace.setTabDirty(ctx.file.fileId, false);
      await ctx.onMoveToTrash(ctx.file.osRelPath);
      if (widget.isMobile) {
        widget.onBack?.call();
      }
      return;
    }
    final entry = widget.entry;
    if (entry == null) {
      return;
    }
    _cancelTimers();
    _isDirty = false;
    await widget.workspace.softDeleteEntry(entry.id);
    if (widget.isMobile) {
      widget.onBack?.call();
    }
  }

  void _checkDiskForExternalModification({required bool fromExternalSignal}) {
    final ctx = widget.fileOpenerContext;
    if (!mounted ||
        ctx == null ||
        !ctx.vault.isOpen ||
        _isSaving ||
        _resolvingExternalConflict) {
      return;
    }
    final latestRec = ctx.vault.index.byId(ctx.file.fileId) ?? ctx.file;
    final diskFile = ctx.vault.layout.fileOf(latestRec.osRelPath);
    if (!diskFile.existsSync()) {
      return;
    }
    final Uint8List diskBytes;
    final String diskText;
    try {
      diskBytes = diskFile.readAsBytesSync();
      diskText = utf8.decode(diskBytes, allowMalformed: true);
    } catch (_) {
      return;
    }
    final diskSha = sha256OfBytes(diskBytes);
    if (_loadedFileBaseSha256 != null && diskSha == _loadedFileBaseSha256) {
      if (_externalConflictDiskBody != null) {
        setState(() {
          _externalConflictDiskBody = null;
          _externalConflictDiskSha = null;
        });
      }
      return;
    }

    final currentEditorText = _currentSerializedMarkdown();
    if (diskText == currentEditorText) {
      _loadedFileBaseSha256 = diskSha;
      _loadedFileMtimeMs = diskFile.statSync().modified.millisecondsSinceEpoch;
      _lastPersistedBodyMd = diskText;
      final latestPrivacy = ctx.vault.privacy.getPrivacy(latestRec.fileId);
      final privacyChanged = latestPrivacy.isPrivate != _privacyLocked;
      if (privacyChanged) {
        _privacyLocked = latestPrivacy.isPrivate;
      }
      if (_externalConflictDiskBody != null || privacyChanged) {
        setState(() {
          _externalConflictDiskBody = null;
          _externalConflictDiskSha = null;
        });
      }
      return;
    }

    if (!_isDirty) {
      final isExternalRev =
          fromExternalSignal ||
          ctx.vault.history.latestRevision(latestRec.fileId)?.origin ==
              RevisionOrigin.external;
      _replaceBodyPreservingMode(diskText);
      _loadedFileBaseSha256 = diskSha;
      _loadedFileMtimeMs = diskFile.statSync().modified.millisecondsSinceEpoch;
      _lastPersistedBodyMd = diskText;
      _privacyLocked = ctx.vault.privacy.getPrivacy(latestRec.fileId).isPrivate;
      _pendingPrivacyDowngrade = false;
      _externalConflictDiskBody = null;
      _externalConflictDiskSha = null;
      if (isExternalRev) {
        _localExternalReloadNotice = '已载入外部修改';
      }
      setState(() {});
      return;
    }

    // Dirty buffer + external modification on disk -> pause auto-save and
    // surface the top amber 3-way conflict banner (`docs/ui.md` §4.5).
    _autoSaveTimer?.cancel();
    _autoSaveTimer = null;
    if (_externalConflictDiskSha != diskSha ||
        _externalConflictDiskBody != diskText) {
      setState(() {
        _externalConflictDiskBody = diskText;
        _externalConflictDiskSha = diskSha;
      });
    }
  }

  Future<void> _compareExternalConflict() async {
    final ctx = widget.fileOpenerContext;
    final externalText = _externalConflictDiskBody;
    if (ctx == null || externalText == null || !mounted) {
      return;
    }
    final choice = await BlinkExternalModifyCompareDialog.show(
      context: context,
      filePath: ctx.file.osRelPath,
      localUnsavedText: _currentSerializedMarkdown(),
      externalDiskText: externalText,
    );
    if (!mounted || choice == null) {
      return;
    }
    if (choice == 'keep_mine') {
      await _keepMyVersionResolveConflict();
    } else if (choice == 'adopt_external') {
      await _adoptExternalVersionResolveConflict();
    }
  }

  /// Resolves dirty external-modify conflict by saving the external disk
  /// version as a sibling conflict copy and writing our local edits back to
  /// the original file (`docs/design/file-vault.md` §6).
  Future<void> _keepMyVersionResolveConflict() async {
    final ctx = widget.fileOpenerContext;
    if (ctx == null ||
        !ctx.vault.isOpen ||
        _resolvingExternalConflict ||
        !mounted) {
      return;
    }
    setState(() => _resolvingExternalConflict = true);
    _cancelTimers();
    try {
      final latestRec = ctx.vault.index.byId(ctx.file.fileId) ?? ctx.file;
      final diskFile = ctx.vault.layout.fileOf(latestRec.osRelPath);
      final externalText = diskFile.existsSync()
          ? await diskFile.readAsString()
          : (_externalConflictDiskBody ?? '');
      final localBody = _currentSerializedMarkdown();

      // 1. Save external version to a deduplicated sibling conflict copy,
      //    preserving sticky privacy if either the original file or current
      //    editor state is private (`INV-03`).
      final keepCopyPrivate =
          _privacyLocked ||
          ctx.isPrivate ||
          ctx.vault.privacy.getPrivacy(latestRec.fileId).isPrivate;
      final conflictCopyRel = _buildExternalConflictCopyPath(
        ctx.vault,
        latestRec.osRelPath,
        label: '外部版本',
      );
      final copyWritten = await ctx.vault.writer.writeString(
        conflictCopyRel,
        externalText,
        mustNotExist: true,
        origin: RevisionOrigin.external,
      );
      if (copyWritten.fileId != null) {
        await ctx.vault.derivations.deriveFile(
          copyWritten.fileId!,
          content: externalText,
          forcePrivateSticky: keepCopyPrivate,
        );
      }

      // 2. Write our local version to the original file (VaultFileWriter
      //    automatically ensures the prior disk version is in HistoryStore).
      final updated = await _persistFileSnapshot(
        fileId: latestRec.fileId,
        bodyMd: localBody,
        isPrivate: _privacyLocked,
        workspace: widget.workspace,
        allowPrivacyDowngrade: _pendingPrivacyDowngrade,
      );
      if (!mounted) {
        return;
      }
      if (updated == null) {
        await widget.workspace.fileWorkspace.refreshAll();
        widget.workspace.showBanner(
          '写回原文件失败，外部版本已另存为 ${pathBasename(conflictCopyRel)}，本地编辑仍保留在编辑器中。',
          isError: true,
        );
        setState(() {});
        return;
      }
      _lastPersistedBodyMd = localBody;
      _loadedFileBaseSha256 =
          updated.contentSha256 ??
          sha256OfBytes(Uint8List.fromList(utf8.encode(localBody)));
      _loadedFileMtimeMs = updated.mtimeMs;
      _privacyLocked = ctx.vault.privacy.getPrivacy(latestRec.fileId).isPrivate;
      _isDirty = false;
      _pendingPrivacyDowngrade = false;
      _externalConflictDiskBody = null;
      _externalConflictDiskSha = null;
      widget.workspace.fileWorkspace.setTabDirty(latestRec.fileId, false);
      await widget.workspace.fileWorkspace.refreshAll();
      widget.workspace.fileWorkspace.showToast(
        '已保留我的版本，外部版本另存为 ${pathBasename(conflictCopyRel)}',
      );
      setState(() {});
    } catch (error) {
      widget.workspace.showBanner('保留我的版本失败：$error', isError: true);
    } finally {
      if (mounted) {
        setState(() => _resolvingExternalConflict = false);
      }
    }
  }

  /// Resolves dirty external-modify conflict by recording our current unsaved
  /// local edits into `HistoryStore` first, then loading the disk external
  /// version (`docs/design/file-vault.md` §6).
  Future<void> _adoptExternalVersionResolveConflict() async {
    final ctx = widget.fileOpenerContext;
    if (ctx == null ||
        !ctx.vault.isOpen ||
        _resolvingExternalConflict ||
        !mounted) {
      return;
    }
    setState(() => _resolvingExternalConflict = true);
    _cancelTimers();
    try {
      final latestRec = ctx.vault.index.byId(ctx.file.fileId) ?? ctx.file;
      final diskFile = ctx.vault.layout.fileOf(latestRec.osRelPath);
      final localUnsavedBody = _currentSerializedMarkdown();
      final externalBytes = diskFile.existsSync()
          ? await diskFile.readAsBytes()
          : Uint8List.fromList(utf8.encode(_externalConflictDiskBody ?? ''));
      final externalSha = sha256OfBytes(externalBytes);
      final externalText = utf8.decode(externalBytes, allowMalformed: true);

      // 1. Preserve current unsaved local edits into HistoryStore (append-only).
      final localBytes = Uint8List.fromList(utf8.encode(localUnsavedBody));
      await ctx.vault.history.recordTextVersion(
        fileId: latestRec.fileId,
        bytes: localBytes,
        origin: RevisionOrigin.app,
      );

      // 2. Ensure the adopted external disk version is the newest revision.
      await ctx.vault.history.recordTextVersion(
        fileId: latestRec.fileId,
        bytes: externalBytes,
        origin: RevisionOrigin.external,
        sha256: externalSha,
      );

      final mtimeMs = diskFile.existsSync()
          ? diskFile.statSync().modified.millisecondsSinceEpoch
          : DateTime.now().millisecondsSinceEpoch;
      ctx.vault.index.updateContent(
        latestRec.fileId,
        byteSize: externalBytes.length,
        mtimeMs: mtimeMs,
        contentSha256: externalSha,
      );
      ctx.vault.writer.discardDraft('file:${latestRec.fileId}');
      await ctx.vault.derivations.deriveFile(
        latestRec.fileId,
        content: externalText,
      );

      if (!mounted) {
        return;
      }
      _replaceBodyPreservingMode(externalText);
      _lastPersistedBodyMd = externalText;
      _loadedFileBaseSha256 = externalSha;
      _loadedFileMtimeMs = mtimeMs;
      _privacyLocked = ctx.vault.privacy.getPrivacy(latestRec.fileId).isPrivate;
      _isDirty = false;
      _pendingPrivacyDowngrade = false;
      _externalConflictDiskBody = null;
      _externalConflictDiskSha = null;
      _localExternalReloadNotice = null;
      widget.workspace.fileWorkspace.setTabDirty(latestRec.fileId, false);
      await widget.workspace.fileWorkspace.refreshAll();
      widget.workspace.fileWorkspace.showToast('已采用外部版本，当前编辑已保存到历史版本。');
      setState(() {});
    } catch (error) {
      widget.workspace.showBanner('采用外部版本失败：$error', isError: true);
    } finally {
      if (mounted) {
        setState(() => _resolvingExternalConflict = false);
      }
    }
  }

  static String _buildExternalConflictCopyPath(
    FileVault vault,
    String osRelPath, {
    String label = '外部版本',
  }) {
    final slash = osRelPath.lastIndexOf('/');
    final parentRel = slash < 0 ? '' : osRelPath.substring(0, slash);
    final baseName = slash < 0 ? osRelPath : osRelPath.substring(slash + 1);
    final (:stem, :ext) = splitStemAndExt(baseName);
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp =
        '${now.year.toString().padLeft(4, '0')}-${two(now.month)}-'
        '${two(now.day)} ${two(now.hour)}${two(now.minute)}';
    final desired = '$stem (冲突副本 $label $stamp)$ext';

    final siblingKeys = <String>{};
    final dir = vault.layout.directoryOf(parentRel);
    if (dir.existsSync()) {
      for (final entity in dir.listSync(followLinks: false)) {
        siblingKeys.add(
          canonicalKey(toLogicalRelPath(pathBasename(entity.path))),
        );
      }
    }
    final uniqueName = dedupeName(desired, (candidate) {
      final candidateRel = parentRel.isEmpty
          ? candidate
          : '$parentRel/$candidate';
      return siblingKeys.contains(canonicalKey(toLogicalRelPath(candidate))) ||
          vault.index.activeByCanonicalKeyOf(candidateRel).isNotEmpty;
    });
    return parentRel.isEmpty ? uniqueName : '$parentRel/$uniqueName';
  }

  void _openHistoryForActiveFile(FileOpenerContext fileCtx) {
    if (fileCtx.onOpenHistory != null) {
      fileCtx.onOpenHistory!(fileCtx.file);
      return;
    }
    unawaited(
      showBlinkFileHistoryDialog(
        context: context,
        workspace: widget.workspace,
        file: fileCtx.file,
      ),
    );
  }

  void _handleLinkTap(BfmParsedLink link) {
    if (_isFileMode) {
      final ctx = widget.fileOpenerContext;
      if (ctx == null || !ctx.vault.isOpen) {
        return;
      }
      final raw = (link.targetId ?? link.label).trim();
      if (raw.isEmpty) {
        return;
      }
      final resolved = ctx.vault.links.resolveOccurrence(
        BfmRawLinkOccurrence(
          kind: BfmRawLinkKind.wikilink,
          lineIndex: 0,
          startOffset: 0,
          endOffset: raw.length + 4,
          rawMatch: '[[$raw]]',
          rawTarget: raw,
        ),
        sourceRelPath: ctx.file.relPath,
      );
      if (resolved.targetFileId != null) {
        ctx.onOpenFile(resolved.targetFileId!);
      } else {
        widget.workspace.showBanner('未找到链接目标：$raw', isError: true);
      }
      return;
    }
    if (link.targetKind == BfmLinkTargetKind.entry &&
        link.targetId != null &&
        link.targetId!.isNotEmpty) {
      if (widget.onOpenEntry != null) {
        widget.onOpenEntry!(link.targetId!);
      } else {
        unawaited(widget.workspace.openEntryById(link.targetId!));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final entry = widget.entry;
    final fileCtx = widget.fileOpenerContext;

    if (entry == null && fileCtx == null) {
      return ColoredBox(
        color: tokens.canvas,
        child: Center(
          child: Text(
            '选择一篇笔记开始写作',
            style: BlinkTypography.body(tokens, color: tokens.textMuted),
          ),
        ),
      );
    }

    if (fileCtx != null && _fileReadError != null) {
      return ColoredBox(
        key: const Key('blink_markdown_editor_error'),
        color: tokens.canvas,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    Icons.error_outline_rounded,
                    size: 36,
                    color: tokens.statusWarn,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _fileReadError!,
                    textAlign: TextAlign.center,
                    style: BlinkTypography.body(
                      tokens,
                      color: tokens.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: () => unawaited(
                      fileCtx.onOpenWithDefaultApp(fileCtx.file.osRelPath),
                    ),
                    icon: const Icon(Icons.open_in_new_rounded, size: 16),
                    label: const Text('用系统默认程序打开'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.slash, control: true):
            _toggleEditorMode,
        const SingleActivator(LogicalKeyboardKey.slash, meta: true):
            _toggleEditorMode,
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): () =>
            unawaited(_saveNoteNow(showFeedback: true)),
        const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () =>
            unawaited(_saveNoteNow(showFeedback: true)),
      },
      child: ColoredBox(
        key: const Key('blink_markdown_editor'),
        color: tokens.canvas,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (widget.isMobile) _buildMobileHeader(context, tokens),
            if (_externalConflictDiskBody != null)
              BlinkExternalModifyBanner(
                isBusy: _resolvingExternalConflict,
                onCompare: () => unawaited(_compareExternalConflict()),
                onKeepMine: () => unawaited(_keepMyVersionResolveConflict()),
                onAdoptExternal: () =>
                    unawaited(_adoptExternalVersionResolveConflict()),
              ),
            if (_isTrashed && entry != null) _buildTrashBanner(tokens, entry),
            Expanded(
              child: OverlayPortal(
                controller: _overlayController,
                overlayChildBuilder: (_) => CompositedTransformFollower(
                  link: _autocompleteLink,
                  showWhenUnlinked: false,
                  targetAnchor: Alignment.bottomLeft,
                  followerAnchor: Alignment.topLeft,
                  offset: const Offset(0, 6),
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: _NoteAutocompletePopup(
                      candidates: _candidates,
                      selectedIndex: _selectedCandidateIndex,
                      onSelect: _acceptCandidate,
                      onDismiss: _dismissAutocomplete,
                    ),
                  ),
                ),
                child: (_isTrashed && entry != null)
                    ? _buildReadOnlyTrashedView(tokens, entry)
                    : _isWysiwyg
                    ? _buildWysiwygBody(context, tokens)
                    : _buildSourceBody(context, tokens),
              ),
            ),
            if (_externalConflictDiskBody == null &&
                (_localExternalReloadNotice ?? widget.externalReloadNotice) !=
                    null)
              BlinkExternalReloadNoticeBar(
                message:
                    _localExternalReloadNotice ?? widget.externalReloadNotice!,
                onDismiss: () {
                  setState(() => _localExternalReloadNotice = null);
                  widget.onDismissExternalNotice?.call();
                },
              ),
            if (widget.isMobile && !_isTrashed)
              _buildMobileBottomAccessory(context, tokens)
            else if (!widget.isMobile && !_isTrashed)
              _buildDesktopBottomToolbar(context, tokens),
          ],
        ),
      ),
    );
  }

  // ---- Desktop Typora-Style Bottom Toolbar ----

  Widget _buildDesktopBottomToolbar(
    BuildContext context,
    BlinkColorTokens tokens,
  ) {
    final saveLabel = _isSaving
        ? '保存中…'
        : _isDirty
        ? '未保存'
        : '已保存';

    Widget formatBtn({
      required Key buttonKey,
      required String tooltip,
      required Widget child,
      required VoidCallback onPressed,
      bool active = false,
    }) {
      return Tooltip(
        message: tooltip,
        child: InkWell(
          key: buttonKey,
          borderRadius: BorderRadius.circular(6),
          onTap: _isTrashed ? null : onPressed,
          child: Container(
            height: 28,
            constraints: const BoxConstraints(minWidth: 28),
            padding: const EdgeInsets.symmetric(horizontal: 6),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active ? tokens.accentSubtle : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
            ),
            child: child,
          ),
        ),
      );
    }

    final activeType =
        _isWysiwyg &&
            _activeBlockIndex >= 0 &&
            _activeBlockIndex < _blocks.length
        ? _blocks[_activeBlockIndex].type
        : null;

    final isPrivate = _isCurrentlyPrivate;

    final formatItems =
        <
          ({
            Key buttonKey,
            String id,
            String label,
            String tooltip,
            bool active,
            VoidCallback onPressed,
            Widget child,
          })
        >[
          (
            buttonKey: const Key('note_fmt_heading'),
            id: 'heading',
            label: '标题 (H1–H3)',
            tooltip: '标题 (H1–H3)',
            active: activeType == WysiwygBlockType.heading,
            onPressed: _cycleHeadingFormat,
            child: Text(
              'H',
              style: BlinkTypography.controlLabel(tokens).copyWith(
                fontWeight: FontWeight.w600,
                color: activeType == WysiwygBlockType.heading
                    ? tokens.accentPrimary
                    : tokens.textSecondary,
              ),
            ),
          ),
          (
            buttonKey: const Key('note_fmt_bold'),
            id: 'bold',
            label: '加粗',
            tooltip: '加粗',
            active: false,
            onPressed: () => _applyInlineWrap('**', '**', '加粗文本'),
            child: Text(
              'B',
              style: BlinkTypography.controlLabel(tokens).copyWith(
                fontWeight: FontWeight.w600,
                color: tokens.textSecondary,
              ),
            ),
          ),
          (
            buttonKey: const Key('note_fmt_italic'),
            id: 'italic',
            label: '斜体',
            tooltip: '斜体',
            active: false,
            onPressed: () => _applyInlineWrap('*', '*', '斜体文本'),
            child: Text(
              'I',
              style: BlinkTypography.controlLabel(tokens).copyWith(
                fontStyle: FontStyle.italic,
                color: tokens.textSecondary,
              ),
            ),
          ),
          (
            buttonKey: const Key('note_fmt_highlight'),
            id: 'highlight',
            label: '高亮',
            tooltip: '高亮',
            active: false,
            onPressed: () => _applyInlineWrap('==', '==', '高亮内容'),
            child: Text(
              '==',
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.textSecondary,
              ),
            ),
          ),
          (
            buttonKey: const Key('note_fmt_task'),
            id: 'task',
            label: '待办清单',
            tooltip: '待办清单',
            active: activeType == WysiwygBlockType.taskItem,
            onPressed: () =>
                _toggleBlockFormat(WysiwygBlockType.taskItem, '- [ ] '),
            child: Icon(
              Icons.check_box_outlined,
              size: 16,
              color: activeType == WysiwygBlockType.taskItem
                  ? tokens.accentPrimary
                  : tokens.textSecondary,
            ),
          ),
          (
            buttonKey: const Key('note_fmt_bullet'),
            id: 'bullet',
            label: '无序列表',
            tooltip: '无序列表',
            active: activeType == WysiwygBlockType.bulletList,
            onPressed: () =>
                _toggleBlockFormat(WysiwygBlockType.bulletList, '- '),
            child: Icon(
              Icons.format_list_bulleted_rounded,
              size: 16,
              color: activeType == WysiwygBlockType.bulletList
                  ? tokens.accentPrimary
                  : tokens.textSecondary,
            ),
          ),
          (
            buttonKey: const Key('note_fmt_quote'),
            id: 'quote',
            label: '引用',
            tooltip: '引用',
            active: activeType == WysiwygBlockType.blockquote,
            onPressed: () =>
                _toggleBlockFormat(WysiwygBlockType.blockquote, '> '),
            child: Icon(
              Icons.format_quote_rounded,
              size: 16,
              color: activeType == WysiwygBlockType.blockquote
                  ? tokens.accentPrimary
                  : tokens.textSecondary,
            ),
          ),
          (
            buttonKey: const Key('note_fmt_code'),
            id: 'code',
            label: '代码块',
            tooltip: '代码块',
            active: activeType == WysiwygBlockType.codeBlock,
            onPressed: () =>
                _toggleBlockFormat(WysiwygBlockType.codeBlock, '```\n\n```'),
            child: Icon(
              Icons.code_rounded,
              size: 16,
              color: activeType == WysiwygBlockType.codeBlock
                  ? tokens.accentPrimary
                  : tokens.textSecondary,
            ),
          ),
        ];

    return Container(
      key: const Key('note_editor_toolbar'),
      height: 40,
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final availableWidth = constraints.maxWidth;
          final compactModeToggle = availableWidth < 600;
          final compactPrivateToggle = availableWidth < 520;
          final showSaveStatus = availableWidth >= 420;

          final statusWidth = showSaveStatus ? 70.0 : 0.0;
          final privateWidth = compactPrivateToggle ? 34.0 : 64.0;
          final modeToggleWidth = compactModeToggle ? 116.0 : 144.0;
          final rightControlsWidth =
              statusWidth +
              12.0 +
              privateWidth +
              6.0 +
              30.0 +
              4.0 +
              modeToggleWidth +
              4.0 +
              30.0;
          const double allFormatsWidth = 256.0;
          const double btnWidth = 34.0;
          const double overflowBtnWidth = 34.0;

          final formatBudget = availableWidth - rightControlsWidth;
          final int visibleFormatCount;
          if (formatBudget >= allFormatsWidth) {
            visibleFormatCount = formatItems.length;
          } else {
            visibleFormatCount = ((formatBudget - overflowBtnWidth) / btnWidth)
                .floor()
                .clamp(0, formatItems.length - 1);
          }
          final visibleFormats = formatItems.sublist(0, visibleFormatCount);
          final overflowFormats = formatItems.sublist(visibleFormatCount);

          return Row(
            children: <Widget>[
              for (final item in visibleFormats)
                Padding(
                  padding: const EdgeInsets.only(right: 2),
                  child: formatBtn(
                    buttonKey: item.buttonKey,
                    tooltip: item.tooltip,
                    active: item.active,
                    onPressed: item.onPressed,
                    child: item.child,
                  ),
                ),
              if (overflowFormats.isNotEmpty)
                PopupMenuButton<String>(
                  key: const Key('note_fmt_overflow'),
                  tooltip: '更多格式',
                  padding: EdgeInsets.zero,
                  style: IconButton.styleFrom(
                    minimumSize: const Size(28, 28),
                    fixedSize: const Size(28, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  color: tokens.canvas,
                  surfaceTintColor: Colors.transparent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                    side: BorderSide(color: tokens.borderHairline, width: 1),
                  ),
                  icon: Icon(
                    Icons.text_format_rounded,
                    size: 17,
                    color: tokens.textSecondary,
                  ),
                  onSelected: (selectedId) {
                    for (final item in overflowFormats) {
                      if (item.id == selectedId) {
                        item.onPressed();
                        break;
                      }
                    }
                  },
                  itemBuilder: (_) => <PopupMenuEntry<String>>[
                    for (final item in overflowFormats)
                      PopupMenuItem<String>(
                        key: Key('note_fmt_overflow_${item.id}'),
                        value: item.id,
                        child: Row(
                          children: <Widget>[
                            SizedBox(
                              width: 22,
                              child: Center(child: item.child),
                            ),
                            const SizedBox(width: 8),
                            Text(item.label),
                          ],
                        ),
                      ),
                  ],
                ),
              const Spacer(),
              if (showSaveStatus) ...<Widget>[
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _isSaving
                            ? tokens.accentPrimary
                            : _isDirty
                            ? tokens.statusWarn
                            : tokens.statusOk,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      saveLabel,
                      key: const Key('note_save_status'),
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ),
                    ),
                  ],
                ),
                const SizedBox(width: 10),
              ],
              Tooltip(
                message: isPrivate ? '点击取消私密（当前仅存本机）' : '设为私密',
                child: InkWell(
                  key: const Key('note_editor_private_toggle'),
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => unawaited(_togglePrivacy()),
                  child: Container(
                    constraints: compactPrivateToggle
                        ? const BoxConstraints(minWidth: 28, minHeight: 28)
                        : null,
                    padding: compactPrivateToggle
                        ? const EdgeInsets.all(5)
                        : const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                    decoration: BoxDecoration(
                      color: isPrivate
                          ? tokens.privacySubtle
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: isPrivate
                            ? tokens.privacyPrivate
                            : tokens.borderHairline,
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          isPrivate
                              ? Icons.lock_rounded
                              : Icons.lock_open_rounded,
                          size: 14,
                          color: isPrivate
                              ? tokens.privacyPrivate
                              : tokens.textSecondary,
                        ),
                        if (!compactPrivateToggle) ...<Widget>[
                          const SizedBox(width: 4),
                          Text(
                            '私密',
                            style: BlinkTypography.metaLabel(
                              tokens,
                              color: isPrivate
                                  ? tokens.privacyPrivate
                                  : tokens.textSecondary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              IconButton(
                key: const Key('note_editor_attach_button'),
                tooltip: '添加附件',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                onPressed: widget.workspace.hasOpenVault
                    ? () => unawaited(_attachFile())
                    : null,
                icon: Icon(
                  Icons.attach_file_rounded,
                  size: 17,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(width: 4),
              if (_isPlainTextFile)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.sidebar,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: tokens.borderHairline, width: 1),
                  ),
                  child: Text(
                    '纯文本',
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textSecondary,
                    ),
                  ),
                )
              else
                _buildModeTogglePill(tokens, compact: compactModeToggle),
              const SizedBox(width: 4),
              PopupMenuButton<String>(
                key: const Key('note_editor_more_button'),
                tooltip: '更多操作',
                padding: EdgeInsets.zero,
                color: tokens.canvas,
                surfaceTintColor: Colors.transparent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: tokens.borderHairline, width: 1),
                ),
                style: IconButton.styleFrom(
                  minimumSize: const Size(30, 30),
                  fixedSize: const Size(30, 30),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: Icon(
                  Icons.more_horiz_rounded,
                  size: 17,
                  color: tokens.textSecondary,
                ),
                onSelected: (action) {
                  final fileCtx = widget.fileOpenerContext;
                  if (action.startsWith('opener:') && fileCtx != null) {
                    fileCtx.onSwitchOpener(action.substring('opener:'.length));
                    return;
                  }
                  if (action == 'open_os' && fileCtx != null) {
                    unawaited(
                      fileCtx.onOpenWithDefaultApp(fileCtx.file.osRelPath),
                    );
                  } else if (action == 'reveal_tree' && fileCtx != null) {
                    fileCtx.onRevealInTree(fileCtx.file.osRelPath);
                  } else if (action == 'reveal_os' && fileCtx != null) {
                    unawaited(
                      fileCtx.onRevealInSystemExplorer(fileCtx.file.osRelPath),
                    );
                  } else if (action == 'copy_path' && fileCtx != null) {
                    unawaited(fileCtx.onCopyPath(fileCtx.file.osRelPath));
                  } else if (action == 'history' && fileCtx != null) {
                    _openHistoryForActiveFile(fileCtx);
                  } else if (action == 'copy') {
                    unawaited(_copyMarkdown());
                  } else if (action == 'delete') {
                    unawaited(_softDeleteActiveNote());
                  }
                },
                itemBuilder: (context) {
                  final fileCtx = widget.fileOpenerContext;
                  if (fileCtx == null) {
                    return const <PopupMenuEntry<String>>[
                      PopupMenuItem<String>(
                        value: 'copy',
                        child: Text('复制 Markdown'),
                      ),
                      PopupMenuItem<String>(
                        value: 'delete',
                        child: Text('移入回收站'),
                      ),
                    ];
                  }
                  return <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(
                      enabled: false,
                      height: 28,
                      child: Text(
                        '打开方式',
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: tokens.textMuted,
                        ),
                      ),
                    ),
                    for (final opener in fileCtx.availableOpeners)
                      PopupMenuItem<String>(
                        key: Key('file_opener_choice_${opener.id}'),
                        value: 'opener:${opener.id}',
                        child: Row(
                          children: <Widget>[
                            Icon(
                              opener.icon,
                              size: 15,
                              color: opener.id == fileCtx.activeOpenerId
                                  ? tokens.accentPrimary
                                  : tokens.textSecondary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(child: Text(opener.displayName)),
                            if (opener.id == fileCtx.activeOpenerId)
                              Icon(
                                Icons.check_rounded,
                                size: 15,
                                color: tokens.accentPrimary,
                              ),
                          ],
                        ),
                      ),
                    const PopupMenuItem<String>(
                      key: Key('file_opener_choice_system_default'),
                      value: 'open_os',
                      child: Text('用系统默认程序打开'),
                    ),
                    const PopupMenuDivider(),
                    const PopupMenuItem<String>(
                      value: 'reveal_tree',
                      child: Text('在文件树中显示'),
                    ),
                    const PopupMenuItem<String>(
                      value: 'reveal_os',
                      child: Text('在系统资源管理器中显示'),
                    ),
                    const PopupMenuItem<String>(
                      value: 'copy_path',
                      child: Text('复制路径'),
                    ),
                    const PopupMenuItem<String>(
                      value: 'copy',
                      child: Text('复制 Markdown'),
                    ),
                    const PopupMenuItem<String>(
                      key: Key('note_editor_history_item'),
                      value: 'history',
                      child: Text('历史版本'),
                    ),
                    const PopupMenuDivider(),
                    PopupMenuItem<String>(
                      value: 'delete',
                      child: Text(
                        '移入回收站',
                        style: BlinkTypography.body(
                          tokens,
                          color: tokens.statusErr,
                        ),
                      ),
                    ),
                  ];
                },
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildModeTogglePill(
    BlinkColorTokens tokens, {
    required bool compact,
  }) {
    final isWysiwyg = _isWysiwyg;
    if (compact) {
      return Tooltip(
        message: '切换编辑模式 (Ctrl+/)',
        child: InkWell(
          key: const Key('editor_mode_toggle'),
          borderRadius: BorderRadius.circular(8),
          onTap: _toggleEditorMode,
          child: Container(
            constraints: BoxConstraints(
              minHeight: widget.isMobile ? 34 : 28,
              minWidth: 44,
            ),
            padding: EdgeInsets.symmetric(
              horizontal: 10,
              vertical: widget.isMobile ? 6 : 4,
            ),
            decoration: BoxDecoration(
              color: tokens.accentSubtle,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  isWysiwyg ? Icons.article_outlined : Icons.code_rounded,
                  size: 15,
                  color: tokens.accentPrimary,
                ),
                const SizedBox(width: 4),
                Text(
                  isWysiwyg ? '所见即所得' : '源代码',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.accentPrimary,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Tooltip(
      message: '切换编辑模式 (Ctrl+/)',
      child: InkWell(
        key: const Key('editor_mode_toggle'),
        borderRadius: BorderRadius.circular(8),
        onTap: _toggleEditorMode,
        child: Container(
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: tokens.sidebar,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: tokens.borderHairline, width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: isWysiwyg ? tokens.accentSubtle : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '所见即所得',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: isWysiwyg
                        ? tokens.accentPrimary
                        : tokens.textSecondary,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: !isWysiwyg ? tokens.accentSubtle : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '源代码',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: !isWysiwyg
                        ? tokens.accentPrimary
                        : tokens.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---- Mobile Minimal 44px Header & Bottom Sheet ----

  Widget _buildMobileHeader(BuildContext context, BlinkColorTokens tokens) {
    final saveLabel = _isSaving
        ? '保存中…'
        : _isDirty
        ? '编辑中'
        : '已保存';

    return Container(
      key: const Key('mobile_note_editor_header'),
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: Row(
        children: <Widget>[
          TextButton.icon(
            key: const Key('mobile_note_back_button'),
            style: TextButton.styleFrom(
              minimumSize: const Size(44, 44),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              foregroundColor: tokens.textPrimary,
            ),
            onPressed: () {
              unawaited(_saveNoteNow());
              widget.onBack?.call();
            },
            icon: const Icon(Icons.chevron_left_rounded, size: 22),
            label: const Text('返回'),
          ),
          const SizedBox(width: 4),
          if (!_isTrashed)
            Expanded(
              child: Text(
                saveLabel,
                key: const Key('note_save_status'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.textMuted,
                ),
              ),
            )
          else
            const Spacer(),
          if (!_isTrashed) ...<Widget>[
            _buildModeTogglePill(tokens, compact: true),
            IconButton(
              key: const Key('note_editor_more_button'),
              tooltip: '更多操作',
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              onPressed: () => _openMobileMoreSheet(context, tokens),
              icon: Icon(
                Icons.more_horiz_rounded,
                size: 20,
                color: tokens.textSecondary,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _openMobileMoreSheet(
    BuildContext context,
    BlinkColorTokens tokens,
  ) async {
    final isPrivate = _isCurrentlyPrivate;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: tokens.canvas,
      builder: (sheetContext) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ListTile(
                key: const Key('note_editor_private_toggle'),
                leading: Icon(
                  isPrivate ? Icons.lock_rounded : Icons.lock_open_rounded,
                  color: isPrivate
                      ? tokens.privacyPrivate
                      : tokens.textSecondary,
                ),
                title: Text(isPrivate ? '取消私密' : '设为私密笔记'),
                subtitle: Text(
                  isPrivate ? '当前仅存本机，点击恢复常规笔记' : '仅存本机，不上传云端',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textMuted,
                  ),
                ),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  unawaited(_togglePrivacy());
                },
              ),
              ListTile(
                key: const Key('note_editor_attach_button'),
                leading: Icon(
                  Icons.attach_file_rounded,
                  color: tokens.textSecondary,
                ),
                title: const Text('添加附件'),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  unawaited(_attachFile());
                },
              ),
              ListTile(
                leading: Icon(Icons.copy_outlined, color: tokens.textSecondary),
                title: const Text('复制 Markdown'),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  unawaited(_copyMarkdown());
                },
              ),
              ListTile(
                leading: Icon(
                  Icons.delete_outline_rounded,
                  color: tokens.statusErr,
                ),
                title: Text(
                  '移入回收站',
                  style: BlinkTypography.body(tokens, color: tokens.statusErr),
                ),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  unawaited(_softDeleteActiveNote());
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMobileBottomAccessory(
    BuildContext context,
    BlinkColorTokens tokens,
  ) {
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final isEditingFocused =
        keyboardInset > 0 ||
        (_isWysiwyg
            ? _activeBlockIndex >= 0
            : _effectiveSourceFocusNode.hasFocus);

    if (!_showAutocomplete && !isEditingFocused) {
      return const SizedBox.shrink();
    }

    Widget quickBtn(String label, VoidCallback onTap, {IconData? icon}) {
      return InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minWidth: 40, minHeight: 36),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.center,
          child: icon != null
              ? Icon(icon, size: 18, color: tokens.textSecondary)
              : Text(
                  label,
                  style: BlinkTypography.controlLabel(tokens)
                      .copyWith(color: tokens.textSecondary),
                ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (_showAutocomplete)
            _NoteMobileAutocompleteBar(
              candidates: _candidates,
              selectedIndex: _selectedCandidateIndex,
              onSelect: _acceptCandidate,
              onDismiss: _dismissAutocomplete,
            ),
          if (isEditingFocused)
            Container(
              height: 44,
              decoration: BoxDecoration(
                color: tokens.sidebar,
                border: Border(
                  top: BorderSide(color: tokens.borderHairline, width: 1),
                ),
              ),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(
                  children: <Widget>[
                    quickBtn('H', _cycleHeadingFormat),
                    quickBtn('B', () => _applyInlineWrap('**', '**', '加粗文本')),
                    quickBtn('I', () => _applyInlineWrap('*', '*', '斜体文本')),
                    quickBtn('==', () => _applyInlineWrap('==', '==', '高亮')),
                    quickBtn(
                      '',
                      () => _toggleBlockFormat(
                        WysiwygBlockType.taskItem,
                        '- [ ] ',
                      ),
                      icon: Icons.check_box_outlined,
                    ),
                    quickBtn(
                      '',
                      () =>
                          _toggleBlockFormat(WysiwygBlockType.bulletList, '- '),
                      icon: Icons.format_list_bulleted_rounded,
                    ),
                    quickBtn(
                      '',
                      () =>
                          _toggleBlockFormat(WysiwygBlockType.blockquote, '> '),
                      icon: Icons.format_quote_rounded,
                    ),
                    quickBtn(
                      '',
                      () => _toggleBlockFormat(
                        WysiwygBlockType.codeBlock,
                        '```\n\n```',
                      ),
                      icon: Icons.code_rounded,
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ---- Trash Banner & Read-Only View ----

  /// Permanent delete is irreversible (`DEC-034`): always confirm first,
  /// matching the memo trash flow.
  Future<void> _confirmAndPurgeNote(RawEntry entry) async {
    if (!mounted) {
      return;
    }
    final tokens = BlinkColorTokens.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          title: Text(
            '彻底删除这篇笔记？',
            style: BlinkTypography.sectionHeading(tokens),
          ),
          content: Text(
            '彻底删除后将无法恢复，未被引用的附件也会一并清理。',
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          ),
          actions: <Widget>[
            TextButton(
              key: const Key('trash_purge_cancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('trash_purge_confirm'),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.statusErr,
                foregroundColor: Theme.of(dialogContext).colorScheme.onError,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('彻底删除'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) {
      return;
    }
    await widget.workspace.purgeEntryPermanently(entry.id);
    if (widget.isMobile) {
      widget.onBack?.call();
    }
  }

  Widget _buildTrashBanner(BlinkColorTokens tokens, RawEntry entry) {
    return Container(
      key: const Key('note_trash_banner'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: tokens.statusWarnSubtle,
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: Wrap(
        spacing: 12,
        runSpacing: 8,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.delete_outline_rounded,
                size: 16,
                color: tokens.statusWarn,
              ),
              const SizedBox(width: 6),
              Text(
                '此笔记在回收站中，不清理将一直保留',
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.statusWarn,
                ),
              ),
            ],
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              OutlinedButton(
                key: const Key('note_trash_restore_button'),
                onPressed: () =>
                    unawaited(widget.workspace.restoreEntry(entry.id)),
                child: const Text('还原'),
              ),
              const SizedBox(width: 8),
              TextButton(
                key: const Key('note_trash_purge_button'),
                onPressed: () => unawaited(_confirmAndPurgeNote(entry)),
                child: Text(
                  '彻底删除',
                  style: BlinkTypography.controlLabel(tokens)
                      .copyWith(color: tokens.statusErr),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildReadOnlyTrashedView(BlinkColorTokens tokens, RawEntry entry) {
    return SingleChildScrollView(
      padding: EdgeInsets.symmetric(
        horizontal: widget.isMobile ? 16 : 32,
        vertical: widget.isMobile ? 16 : 28,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: BfmPreviewView(
            bodyMd: entry.bodyMd,
            onTapLink: _handleLinkTap,
            onTapTag: widget.onTagTap,
          ),
        ),
      ),
    );
  }

  // ---- WYSIWYG Document Body ----

  Widget _buildWysiwygBody(BuildContext context, BlinkColorTokens tokens) {
    final horizontalPad = widget.isMobile ? 16.0 : 36.0;
    final topPad = widget.isMobile ? 16.0 : 28.0;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _focusEndOrAppendParagraph,
      child: SingleChildScrollView(
        controller: _scrollController,
        padding: EdgeInsets.fromLTRB(horizontalPad, topPad, horizontalPad, 96),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (_attachedBlobSha256s.isNotEmpty) ...<Widget>[
                  _buildAttachmentChips(tokens),
                  const SizedBox(height: 12),
                ],
                for (var i = 0; i < _blocks.length; i++) ...<Widget>[
                  _buildWysiwygBlock(context, tokens, i, _blocks[i]),
                  SizedBox(height: _blockBottomSpacing(_blocks, i)),
                ],
                GestureDetector(
                  key: const Key('wysiwyg_tail_tap_area'),
                  behavior: HitTestBehavior.opaque,
                  onTap: _focusEndOrAppendParagraph,
                  child: const SizedBox(height: 120),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  double _blockBottomSpacing(List<WysiwygBlock> blocks, int index) {
    if (index >= blocks.length - 1) {
      return 0;
    }
    final current = blocks[index];
    final next = blocks[index + 1];
    if (current.isListLike && next.isListLike && current.type == next.type) {
      return 4;
    }
    if (current.type == WysiwygBlockType.heading) {
      return 10;
    }
    return 10;
  }

  Widget _buildWysiwygBlock(
    BuildContext context,
    BlinkColorTokens tokens,
    int index,
    WysiwygBlock block,
  ) {
    final isActive = index == _activeBlockIndex;
    final body = isActive
        ? _buildActiveBlock(context, tokens, index, block)
        : _buildInactiveBlock(context, tokens, index, block);

    final wrapped = isActive
        ? CompositedTransformTarget(link: _autocompleteLink, child: body)
        : body;

    return KeyedSubtree(
      key: Key('wysiwyg_block_$index'),
      child: KeyedSubtree(key: _blockKeyFor(block), child: wrapped),
    );
  }

  Widget _buildActiveBlock(
    BuildContext context,
    BlinkColorTokens tokens,
    int index,
    WysiwygBlock block,
  ) {
    if (block.type == WysiwygBlockType.aiEmbed) {
      return _buildInactiveBlock(context, tokens, index, block);
    }

    if (block.type == WysiwygBlockType.divider) {
      final node = _focusNodeForBlock(block);
      return Focus(
        focusNode: node,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: tokens.accentSubtle,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Divider(height: 1, thickness: 1, color: tokens.accentPrimary),
        ),
      );
    }

    final ctrl = _controllerForBlock(block);
    final node = _focusNodeForBlock(block);
    ctrl.enableInlineSyntax = block.type != WysiwygBlockType.codeBlock;
    final baseBodyStyle = BlinkTypography.editorBody(tokens)
        .copyWith(fontSize: widget.isMobile ? 16 : 15);

    switch (block.type) {
      case WysiwygBlockType.heading:
        final headingStyle = BlinkTypography.headingForLevel(
          tokens,
          block.level,
        );
        ctrl.overrideBaseStyle = headingStyle;
        ctrl.enableBlockPrefixes = false;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Text(
                'H${block.level.clamp(1, 6)}',
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.textMuted,
                ),
              ),
            ),
            Expanded(
              child: _buildInlineTextField(
                block: block,
                controller: ctrl,
                focusNode: node,
                style: headingStyle,
                hintText: '标题 ${block.level}',
                tokens: tokens,
              ),
            ),
          ],
        );

      case WysiwygBlockType.paragraph:
        ctrl.overrideBaseStyle = baseBodyStyle;
        ctrl.enableBlockPrefixes = false;
        return _buildInlineTextField(
          block: block,
          controller: ctrl,
          focusNode: node,
          style: baseBodyStyle,
          hintText: _blocks.length == 1
              ? '开始写作… 输入 # 标题、- 列表、- [ ] 待办、> 引用'
              : null,
          tokens: tokens,
        );

      case WysiwygBlockType.bulletList:
        ctrl.overrideBaseStyle = baseBodyStyle;
        ctrl.enableBlockPrefixes = false;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              width: 22,
              child: Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Text(
                  '•',
                  style: baseBodyStyle.copyWith(
                    color: tokens.accentPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            Expanded(
              child: _buildInlineTextField(
                block: block,
                controller: ctrl,
                focusNode: node,
                style: baseBodyStyle,
                hintText: '列表项',
                tokens: tokens,
              ),
            ),
          ],
        );

      case WysiwygBlockType.orderedList:
        ctrl.overrideBaseStyle = baseBodyStyle;
        ctrl.enableBlockPrefixes = false;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 24),
              child: Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Text(
                  '${block.orderNumber}.',
                  style: baseBodyStyle.copyWith(
                    color: tokens.accentPrimary,
                    fontFeatures: BlinkTypography.tabularFigures,
                  ),
                ),
              ),
            ),
            Expanded(
              child: _buildInlineTextField(
                block: block,
                controller: ctrl,
                focusNode: node,
                style: baseBodyStyle,
                hintText: '有序列表项',
                tokens: tokens,
              ),
            ),
          ],
        );

      case WysiwygBlockType.taskItem:
        final status = block.taskStatus ?? TaskStatus.open;
        final isDone = status == TaskStatus.done;
        final isDropped = status == TaskStatus.dropped;
        final taskStyle = baseBodyStyle.copyWith(
          color: (isDone || isDropped) ? tokens.textMuted : tokens.textPrimary,
          decoration: (isDone || isDropped) ? TextDecoration.lineThrough : null,
        );
        ctrl.overrideBaseStyle = taskStyle;
        ctrl.enableBlockPrefixes = false;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            _buildTaskCheckboxIcon(
              tokens: tokens,
              status: status,
              onTap: () => _toggleTaskItemAt(index),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _buildInlineTextField(
                block: block,
                controller: ctrl,
                focusNode: node,
                style: taskStyle,
                hintText: '待办事项',
                tokens: tokens,
              ),
            ),
          ],
        );

      case WysiwygBlockType.blockquote:
        final quoteStyle = BlinkTypography.blockquote(tokens)
            .copyWith(fontSize: widget.isMobile ? 16 : 15);
        ctrl.overrideBaseStyle = quoteStyle;
        ctrl.enableBlockPrefixes = false;
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Container(
                width: 3,
                decoration: BoxDecoration(
                  color: tokens.accentPrimary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _buildInlineTextField(
                  block: block,
                  controller: ctrl,
                  focusNode: node,
                  style: quoteStyle,
                  hintText: '引用内容',
                  tokens: tokens,
                ),
              ),
            ],
          ),
        );

      case WysiwygBlockType.callout:
        final kind = block.calloutKind ?? 'note';
        final accent = _calloutAccent(tokens, kind);
        ctrl.overrideBaseStyle = baseBodyStyle;
        ctrl.enableBlockPrefixes = false;
        return ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Container(
            decoration: BoxDecoration(
              color: tokens.aiDerived,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: accent, width: 1),
            ),
            child: IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Container(width: 3, color: accent),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          InkWell(
                            borderRadius: BorderRadius.circular(4),
                            onTap: () {
                              final nextIdx =
                                  (_calloutKinds.indexOf(kind) + 1) %
                                  _calloutKinds.length;
                              setState(() {
                                _blocks = List<WysiwygBlock>.of(_blocks)
                                  ..[index] = block.copyWith(
                                    calloutKind: _calloutKinds[nextIdx],
                                  );
                              });
                              _markDirtyAndScheduleSave();
                            },
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Text(
                                kind.toUpperCase(),
                                style: BlinkTypography.badge(color: accent),
                              ),
                            ),
                          ),
                          _buildInlineTextField(
                            block: block,
                            controller: ctrl,
                            focusNode: node,
                            style: baseBodyStyle,
                            hintText: '第一行为标题，换行输入正文',
                            tokens: tokens,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

      case WysiwygBlockType.codeBlock:
        final codeStyle = BlinkTypography.codeBlock(tokens);
        ctrl.overrideBaseStyle = codeStyle;
        ctrl.enableBlockPrefixes = false;
        final lang = (block.codeLanguage ?? '').trim();
        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: tokens.sidebar,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: tokens.accentPrimary, width: 1),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  PopupMenuButton<String>(
                    tooltip: '切换代码语言',
                    onSelected: (selected) {
                      setState(() {
                        _blocks = List<WysiwygBlock>.of(_blocks)
                          ..[index] = block.copyWith(codeLanguage: selected);
                      });
                      _markDirtyAndScheduleSave();
                    },
                    itemBuilder: (_) => <PopupMenuEntry<String>>[
                      for (final item in _codeLanguages)
                        PopupMenuItem<String>(
                          value: item,
                          child: Text(item.isEmpty ? '纯文本' : item),
                        ),
                    ],
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: tokens.canvas,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: tokens.borderHairline),
                      ),
                      child: Text(
                        lang.isEmpty ? '代码' : lang,
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: tokens.textSecondary,
                        ),
                      ),
                    ),
                  ),
                  const Spacer(),
                  Text(
                    'Shift+Enter 跳出',
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textMuted,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _buildInlineTextField(
                block: block,
                controller: ctrl,
                focusNode: node,
                style: codeStyle,
                hintText: '输入代码…',
                tokens: tokens,
              ),
            ],
          ),
        );

      case WysiwygBlockType.table:
      case WysiwygBlockType.fold:
        final monoStyle = BlinkTypography.codeBlock(tokens);
        ctrl.overrideBaseStyle = monoStyle;
        ctrl.enableBlockPrefixes = true;
        return Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: tokens.sidebar,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: tokens.accentPrimary, width: 1),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Text(
                    block.type == WysiwygBlockType.table ? '编辑表格' : '编辑折叠块',
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.accentPrimary,
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () {
                      node.unfocus();
                      setState(() => _activeBlockIndex = -1);
                    },
                    child: const Text('完成'),
                  ),
                ],
              ),
              _buildInlineTextField(
                block: block,
                controller: ctrl,
                focusNode: node,
                style: monoStyle,
                tokens: tokens,
              ),
            ],
          ),
        );

      case WysiwygBlockType.divider:
      case WysiwygBlockType.aiEmbed:
        return const SizedBox.shrink();
    }
  }

  Widget _buildInlineTextField({
    required WysiwygBlock block,
    required BlinkSyntaxTextController controller,
    required FocusNode focusNode,
    required TextStyle style,
    required BlinkColorTokens tokens,
    String? hintText,
  }) {
    return TextField(
      key: ValueKey<String>('wysiwyg_block_input_${block.id}'),
      controller: controller,
      focusNode: focusNode,
      maxLines: null,
      minLines: 1,
      keyboardType: TextInputType.multiline,
      style: style,
      decoration: InputDecoration(
        isDense: true,
        border: InputBorder.none,
        contentPadding: EdgeInsets.zero,
        hintText: hintText,
        hintStyle: style.copyWith(color: tokens.textMuted),
      ),
    );
  }

  Widget _buildInactiveBlock(
    BuildContext context,
    BlinkColorTokens tokens,
    int index,
    WysiwygBlock block,
  ) {
    final baseBodyStyle = BlinkTypography.editorBody(tokens)
        .copyWith(fontSize: widget.isMobile ? 16 : 15);

    Widget content;
    switch (block.type) {
      case WysiwygBlockType.heading:
        final headingStyle = BlinkTypography.headingForLevel(
          tokens,
          block.level,
        );
        content = block.text.isEmpty
            ? Text(
                '标题 ${block.level}',
                style: headingStyle.copyWith(color: tokens.textMuted),
              )
            : BlinkMarkdownInlineText(
                text: block.text,
                baseStyle: headingStyle,
                onTapLink: _handleLinkTap,
                onTapTag: widget.onTagTap,
              );

      case WysiwygBlockType.paragraph:
        if (block.text.isEmpty) {
          content = _blocks.length == 1
              ? Text(
                  '点击此处开始写作，支持 # 标题、- 列表、- [ ] 待办、> 引用…',
                  style: baseBodyStyle.copyWith(color: tokens.textMuted),
                )
              : const SizedBox(height: 24);
        } else {
          content = BlinkMarkdownInlineText(
            text: block.text,
            baseStyle: baseBodyStyle,
            onTapLink: _handleLinkTap,
            onTapTag: widget.onTagTap,
          );
        }

      case WysiwygBlockType.bulletList:
        content = Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              width: 22,
              child: Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Text(
                  '•',
                  style: baseBodyStyle.copyWith(
                    color: tokens.textSecondary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            Expanded(
              child: block.text.isEmpty
                  ? Text(
                      '列表项',
                      style: baseBodyStyle.copyWith(color: tokens.textMuted),
                    )
                  : BlinkMarkdownInlineText(
                      text: block.text,
                      baseStyle: baseBodyStyle,
                      onTapLink: _handleLinkTap,
                      onTapTag: widget.onTagTap,
                    ),
            ),
          ],
        );

      case WysiwygBlockType.orderedList:
        content = Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 24),
              child: Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Text(
                  '${block.orderNumber}.',
                  style: baseBodyStyle.copyWith(
                    color: tokens.textSecondary,
                    fontFeatures: BlinkTypography.tabularFigures,
                  ),
                ),
              ),
            ),
            Expanded(
              child: block.text.isEmpty
                  ? Text(
                      '有序列表项',
                      style: baseBodyStyle.copyWith(color: tokens.textMuted),
                    )
                  : BlinkMarkdownInlineText(
                      text: block.text,
                      baseStyle: baseBodyStyle,
                      onTapLink: _handleLinkTap,
                      onTapTag: widget.onTagTap,
                    ),
            ),
          ],
        );

      case WysiwygBlockType.taskItem:
        final status = block.taskStatus ?? TaskStatus.open;
        final isDone = status == TaskStatus.done;
        final isDropped = status == TaskStatus.dropped;
        final taskStyle = baseBodyStyle.copyWith(
          color: (isDone || isDropped) ? tokens.textMuted : tokens.textPrimary,
          decoration: (isDone || isDropped) ? TextDecoration.lineThrough : null,
        );
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            _buildTaskCheckboxIcon(
              tokens: tokens,
              status: status,
              onTap: () => _toggleTaskItemAt(index),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _focusBlock(index),
                child: block.text.isEmpty
                    ? Text(
                        '待办事项',
                        style: baseBodyStyle.copyWith(color: tokens.textMuted),
                      )
                    : BlinkMarkdownInlineText(
                        text: block.text,
                        baseStyle: taskStyle,
                        onTapLink: _handleLinkTap,
                        onTapTag: widget.onTagTap,
                      ),
              ),
            ),
          ],
        );

      case WysiwygBlockType.blockquote:
        final quoteStyle = BlinkTypography.blockquote(tokens)
            .copyWith(fontSize: widget.isMobile ? 16 : 15);
        content = IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Container(
                width: 3,
                decoration: BoxDecoration(
                  color: tokens.borderHairline,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: block.text.isEmpty
                    ? Text(
                        '引用内容',
                        style: quoteStyle.copyWith(color: tokens.textMuted),
                      )
                    : BlinkMarkdownInlineText(
                        text: block.text,
                        baseStyle: quoteStyle,
                        onTapLink: _handleLinkTap,
                        onTapTag: widget.onTagTap,
                      ),
              ),
            ],
          ),
        );

      case WysiwygBlockType.callout:
        final kind = block.calloutKind ?? 'note';
        final accent = _calloutAccent(tokens, kind);
        final title = block.calloutTitle;
        final body = block.calloutBody;
        content = ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Container(
            decoration: BoxDecoration(
              color: tokens.aiDerived,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: tokens.borderHairline, width: 1),
            ),
            child: IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Container(width: 3, color: accent),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            title.isEmpty ? kind.toUpperCase() : title,
                            style: BlinkTypography.controlLabel(tokens)
                                .copyWith(
                                  color: accent,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          if (body.isNotEmpty) ...<Widget>[
                            const SizedBox(height: 6),
                            BlinkMarkdownInlineText(
                              text: body,
                              baseStyle: BlinkTypography.body(tokens),
                              onTapLink: _handleLinkTap,
                              onTapTag: widget.onTagTap,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

      case WysiwygBlockType.codeBlock:
        final lang = (block.codeLanguage ?? '').trim();
        content = Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: tokens.sidebar,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: tokens.borderHairline, width: 1),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (lang.isNotEmpty) ...<Widget>[
                Align(
                  alignment: Alignment.centerRight,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: tokens.canvas,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: tokens.borderHairline),
                    ),
                    child: Text(
                      lang,
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 4),
              ],
              Text(
                block.text.isEmpty ? '点击输入代码…' : block.text,
                style: BlinkTypography.codeBlock(
                  tokens,
                  color: block.text.isEmpty
                      ? tokens.textMuted
                      : tokens.textPrimary,
                ),
              ),
            ],
          ),
        );

      case WysiwygBlockType.divider:
        content = Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Divider(height: 1, thickness: 1, color: tokens.borderHairline),
        );

      case WysiwygBlockType.table:
        content = BfmPreviewView(
          bodyMd: block.text,
          onTapLink: _handleLinkTap,
          onTapTag: widget.onTagTap,
        );

      case WysiwygBlockType.fold:
        return Stack(
          children: <Widget>[
            BfmPreviewView(
              bodyMd: block.text,
              onTapLink: _handleLinkTap,
              onTapTag: widget.onTagTap,
            ),
            Positioned(
              top: 4,
              right: 4,
              child: IconButton(
                tooltip: '编辑折叠块',
                visualDensity: VisualDensity.compact,
                onPressed: () => _focusBlock(index),
                icon: Icon(
                  Icons.edit_outlined,
                  size: 16,
                  color: tokens.textMuted,
                ),
              ),
            ),
          ],
        );

      case WysiwygBlockType.aiEmbed:
        return BfmPreviewView(
          bodyMd: block.text,
          onTapLink: _handleLinkTap,
          onTapTag: widget.onTagTap,
        );
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _focusBlock(index),
      child: content,
    );
  }

  Widget _buildTaskCheckboxIcon({
    required BlinkColorTokens tokens,
    required TaskStatus status,
    required VoidCallback onTap,
  }) {
    final isDone = status == TaskStatus.done;
    final isDeferred = status == TaskStatus.deferred;
    final isDropped = status == TaskStatus.dropped;
    return InkWell(
      borderRadius: BorderRadius.circular(4),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.only(top: 3),
        child: Icon(
          isDone
              ? Icons.check_box_rounded
              : isDeferred
              ? Icons.schedule_rounded
              : isDropped
              ? Icons.indeterminate_check_box_outlined
              : Icons.check_box_outline_blank_rounded,
          size: 18,
          color: isDone
              ? tokens.statusOk
              : isDeferred
              ? tokens.statusWarn
              : isDropped
              ? tokens.textMuted
              : tokens.accentPrimary,
        ),
      ),
    );
  }

  Color _calloutAccent(BlinkColorTokens tokens, String kind) => switch (kind) {
    'warning' || 'caution' => tokens.statusWarn,
    'danger' || 'error' => tokens.statusErr,
    'tip' || 'success' => tokens.statusOk,
    _ => tokens.accentPrimary,
  };

  // ---- Source Mode Body ----

  Widget _buildSourceBody(BuildContext context, BlinkColorTokens tokens) {
    final horizontalPad = widget.isMobile ? 16.0 : 36.0;
    final topPad = widget.isMobile ? 16.0 : 28.0;
    final sourceStyle = BlinkTypography.editorBody(tokens)
        .copyWith(fontSize: widget.isMobile ? 16 : 15);

    return SingleChildScrollView(
      controller: _scrollController,
      padding: EdgeInsets.fromLTRB(horizontalPad, topPad, horizontalPad, 96),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (_attachedBlobSha256s.isNotEmpty) ...<Widget>[
                _buildAttachmentChips(tokens),
                const SizedBox(height: 12),
              ],
              CompositedTransformTarget(
                link: _autocompleteLink,
                child: TextField(
                  key: const Key('note_source_input'),
                  controller: _sourceController,
                  focusNode: _effectiveSourceFocusNode,
                  maxLines: null,
                  minLines: 16,
                  keyboardType: TextInputType.multiline,
                  style: sourceStyle,
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    contentPadding: EdgeInsets.zero,
                    hintText: '以 Markdown 源代码编辑笔记…',
                    hintStyle: sourceStyle.copyWith(color: tokens.textMuted),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAttachmentChips(BlinkColorTokens tokens) {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: <Widget>[
        for (final sha in _attachedBlobSha256s)
          InputChip(
            label: Text('附件 ${sha.length > 10 ? sha.substring(0, 10) : sha}…'),
            backgroundColor: tokens.sidebar,
            side: BorderSide(color: tokens.borderHairline),
            labelStyle: BlinkTypography.metaLabel(tokens),
            onDeleted: _isTrashed ? null : () => unawaited(_detachBlob(sha)),
          ),
      ],
    );
  }
}

class _NoteAutocompletePopup extends StatelessWidget {
  const _NoteAutocompletePopup({
    required this.candidates,
    required this.selectedIndex,
    required this.onSelect,
    required this.onDismiss,
  });

  final List<AutocompleteCandidate> candidates;
  final int selectedIndex;
  final ValueChanged<AutocompleteCandidate> onSelect;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Material(
      key: const Key('note_autocomplete_overlay'),
      color: tokens.canvas,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360, maxHeight: 240),
        child: ListView.separated(
          shrinkWrap: true,
          padding: const EdgeInsets.symmetric(vertical: 4),
          itemCount: candidates.length,
          separatorBuilder: (_, _) =>
              Divider(height: 1, color: tokens.borderHairline),
          itemBuilder: (context, index) {
            final item = candidates[index];
            final isSelected = index == selectedIndex;
            return InkWell(
              key: Key('note_autocomplete_candidate_$index'),
              onTap: () => onSelect(item),
              child: Container(
                color: isSelected ? tokens.accentSubtle : Colors.transparent,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      item.label,
                      style: BlinkTypography.controlLabel(tokens).copyWith(
                        color: item.isPrivate
                            ? tokens.privacyPrivate
                            : isSelected
                            ? tokens.accentPrimary
                            : tokens.textPrimary,
                      ),
                    ),
                    if (item.subtitle.isNotEmpty)
                      Text(
                        item.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: tokens.textMuted,
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _NoteMobileAutocompleteBar extends StatelessWidget {
  const _NoteMobileAutocompleteBar({
    required this.candidates,
    required this.selectedIndex,
    required this.onSelect,
    required this.onDismiss,
  });

  final List<AutocompleteCandidate> candidates;
  final int selectedIndex;
  final ValueChanged<AutocompleteCandidate> onSelect;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Container(
      key: const Key('mobile_note_autocomplete_bar'),
      height: 52,
      decoration: BoxDecoration(
        color: tokens.sidebar,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              itemCount: candidates.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final item = candidates[index];
                final isSelected = index == selectedIndex;
                final fg = item.isPrivate
                    ? tokens.privacyPrivate
                    : isSelected
                    ? tokens.accentPrimary
                    : tokens.textPrimary;
                return Material(
                  color: isSelected ? tokens.accentSubtle : tokens.canvas,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                    side: BorderSide(
                      color: item.isPrivate
                          ? tokens.privacyPrivate
                          : isSelected
                          ? tokens.accentPrimary
                          : tokens.borderHairline,
                      width: 1,
                    ),
                  ),
                  child: InkWell(
                    key: Key('mobile_note_autocomplete_candidate_$index'),
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => onSelect(item),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: 40,
                        minWidth: 44,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        child: Center(
                          child: Text(
                            item.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: BlinkTypography.controlLabel(tokens)
                                .copyWith(color: fg),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          IconButton(
            tooltip: '关闭补全条',
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            onPressed: onDismiss,
            icon: Icon(
              Icons.close_rounded,
              size: 18,
              color: tokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
