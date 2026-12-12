import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/editor_controller.dart';
import 'package:blink_client/application/markdown_document_adapter.dart';
import 'package:blink_client/application/wysiwyg_document.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/ui/bfm_preview_view.dart';
import 'package:blink_client/ui/external_modify_banner.dart';

/// Vault-agnostic Typora-style dual-mode Markdown editor core (`所见即所得` /
/// `源代码`) shared by both BLINK's Vault workspace editor and BLINK's standalone
/// local-file Markdown editor (`DEC-035`, `DEC-037`, `DEC-040`).
///
/// Enforces all 5 CJK IME composition safety rules (`SPK-02`) in BOTH modes:
/// 1. Zero `TextEditingValue` mutation while `isValueComposing(value)` is true.
/// 2. Strictly 1:1 UTF-16 length-preserving `BlinkSyntaxTextController`.
/// 3. IME-first `FocusNode.onKeyEvent` returning `KeyEventResult.ignored` for
///    `Enter`/`Space`/`Tab`/`Esc`/arrows while composing.
/// 4. Safe `[[`, `#`, `@`, `/` autocomplete that only fires on collapsed,
///    non-composing selections and replaces atomically with `TextRange.empty`.
/// 5. Pure native Flutter block widgets + native active-block `TextField`.
class BlinkMarkdownEditorCore extends StatefulWidget {
  const BlinkMarkdownEditorCore({
    required this.adapter,
    this.controller,
    this.externalReloadNotice,
    this.onDismissExternalNotice,
    this.targetLineIndex,
    this.jumpRequestVersion = 0,
    this.isMobile = false,
    this.onBack,
    this.externalFocusNode,
    super.key,
  });

  final MarkdownDocumentAdapter adapter;
  final BlinkMarkdownEditorCoreController? controller;
  final String? externalReloadNotice;
  final VoidCallback? onDismissExternalNotice;

  /// Optional 0-based Markdown line index to jump and scroll to.
  final int? targetLineIndex;

  /// Monotonic counter bumped per explicit jump request so re-jumping on an
  /// already-open file or the same line triggers reliably.
  final int jumpRequestVersion;
  final bool isMobile;
  final VoidCallback? onBack;
  final FocusNode? externalFocusNode;

  @override
  State<BlinkMarkdownEditorCore> createState() =>
      _BlinkMarkdownEditorCoreState();
}

class _BlinkMarkdownEditorCoreState extends State<BlinkMarkdownEditorCore>
    implements BlinkMarkdownEditorActions {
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

  String? _loadedDocumentId;
  String? _loadedFileBaseSha256;
  int? _loadedFileMtimeMs;
  String? _fileReadError;
  String _lastPersistedBodyMd = '';

  late NoteEditorMode _syncedMode = _desiredEditorMode;
  List<WysiwygBlock> _blocks = <WysiwygBlock>[];
  int _activeBlockIndex = -1;

  bool _isDirty = false;
  bool _isSaving = false;
  bool _suppressListeners = false;
  Timer? _autoSaveTimer;
  Timer? _draftTimer;

  Listenable? _subscribedStateListenable;
  StreamSubscription<bool>? _externalSignalSub;
  Stream<bool>? _subscribedExternalSignalStream;
  String? _localExternalReloadNotice;
  String? _externalConflictDiskBody;
  String? _externalConflictDiskSha;
  bool _resolvingExternalConflict = false;

  AutocompleteTrigger? _activeTrigger;
  List<AutocompleteCandidate> _candidates = const <AutocompleteCandidate>[];
  int _selectedCandidateIndex = 0;
  int _candidateQueryEpoch = 0;

  bool get _isPlainTextFile => widget.adapter.isPlainText;

  NoteEditorMode get _desiredEditorMode =>
      _isPlainTextFile ? NoteEditorMode.source : widget.adapter.editorMode;

  FocusNode get _effectiveSourceFocusNode =>
      widget.externalFocusNode ?? (_ownedSourceFocusNode ??= FocusNode());

  @override
  bool get isWysiwyg => _desiredEditorMode == NoteEditorMode.wysiwyg;

  bool get _isReadOnly => widget.adapter.isReadOnly;

  bool get _showAutocomplete =>
      _activeTrigger != null && _candidates.isNotEmpty && !_isReadOnly;

  @override
  String get currentMarkdown => _currentSerializedMarkdown();

  @override
  bool get isDirty => _isDirty;

  @override
  bool get isSaving => _isSaving;

  @override
  bool get isComposing => _isAnyControllerComposing;

  @override
  bool get isResolvingExternalConflict => _resolvingExternalConflict;

  @override
  bool get hasExternalConflict => _externalConflictDiskBody != null;

  @override
  String? get loadedBaseSha256 => _loadedFileBaseSha256;

  @override
  int? get loadedMtimeMs => _loadedFileMtimeMs;

  BlinkSyntaxTextController? get _activeTextController {
    if (!isWysiwyg) {
      return _sourceController;
    }
    if (_activeBlockIndex >= 0 && _activeBlockIndex < _blocks.length) {
      return _blockControllers[_blocks[_activeBlockIndex].id];
    }
    return null;
  }

  FocusNode? get _activeFocusNode {
    if (!isWysiwyg) {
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
    widget.controller?.attach(this);
    _sourceController.addListener(_onSourceTextChanged);
    _effectiveSourceFocusNode.onKeyEvent = _handleSourceKeyEvent;
    _bindAdapterListeners(widget.adapter);
    widget.adapter.registerShutdownFlushHook(_flushForShutdown);
    _loadDocument();
    _schedulePendingJumpIfNeeded();
  }

  void _bindAdapterListeners(MarkdownDocumentAdapter adapter) {
    final nextListenable = adapter.stateListenable;
    if (!identical(_subscribedStateListenable, nextListenable)) {
      _subscribedStateListenable?.removeListener(_onAdapterStateChanged);
      _subscribedStateListenable = nextListenable;
      _subscribedStateListenable?.addListener(_onAdapterStateChanged);
    }

    final nextStream = adapter.externalChangeSignals;
    if (!identical(_subscribedExternalSignalStream, nextStream)) {
      unawaited(_externalSignalSub?.cancel());
      _externalSignalSub = null;
      _subscribedExternalSignalStream = nextStream;
      if (nextStream != null) {
        _externalSignalSub = nextStream.listen((fromExternalSignal) {
          if (!mounted) {
            return;
          }
          unawaited(
            triggerExternalCheck(fromExternalSignal: fromExternalSignal),
          );
        }, onError: (_) {});
      }
    }
  }

  @override
  void didUpdateWidget(covariant BlinkMarkdownEditorCore oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?.detach(this);
      widget.controller?.attach(this);
    }
    if (!identical(oldWidget.adapter, widget.adapter)) {
      oldWidget.adapter.unregisterShutdownFlushHook(_flushForShutdown);
      widget.adapter.registerShutdownFlushHook(_flushForShutdown);
    }
    _bindAdapterListeners(widget.adapter);

    if (oldWidget.externalFocusNode != widget.externalFocusNode) {
      oldWidget.externalFocusNode?.onKeyEvent = null;
      _effectiveSourceFocusNode.onKeyEvent = _handleSourceKeyEvent;
    }

    final nextDocId = widget.adapter.documentId;
    if (nextDocId != _loadedDocumentId) {
      final prevId = _loadedDocumentId;
      final prevBaseSha = _loadedFileBaseSha256;
      final prevBody = _currentSerializedMarkdown();
      final prevDirty = _isDirty;
      final prevReadOnly = oldWidget.adapter.isReadOnly;
      final prevHadConflict = _externalConflictDiskBody != null;

      _isDirty = false;
      _localExternalReloadNotice = null;
      _externalConflictDiskBody = null;
      _externalConflictDiskSha = null;
      _cancelTimers();
      if (prevId != null) {
        oldWidget.adapter.onDirtyStateChanged(prevId, false);
      }
      if (prevId != null && prevDirty && !prevReadOnly) {
        unawaited(
          oldWidget.adapter.onLeaveOrDisposeDirty(
            documentId: prevId,
            content: prevBody,
            baseSha256: prevBaseSha,
            hadExternalConflict: prevHadConflict,
          ),
        );
      }
      _lastHandledJumpVersion = 0;
      _deferredJumpLineIndex = null;
      _deferredJumpVersion = null;
      _loadDocument();
    } else if (_desiredEditorMode != _syncedMode) {
      _syncModeTransition(from: _syncedMode, to: _desiredEditorMode);
    }

    _schedulePendingJumpIfNeeded();
  }

  @override
  void dispose() {
    widget.controller?.detach(this);
    final pendingId = _loadedDocumentId;
    final pendingBaseSha = _loadedFileBaseSha256;
    final pendingBody = _currentSerializedMarkdown();
    final pendingDirty = _isDirty;
    final pendingReadOnly = _isReadOnly;
    final pendingHadExternalConflict = _externalConflictDiskBody != null;

    _isDirty = false;
    _externalConflictDiskBody = null;
    _externalConflictDiskSha = null;
    _cancelTimers();
    _subscribedStateListenable?.removeListener(_onAdapterStateChanged);
    _subscribedStateListenable = null;
    unawaited(_externalSignalSub?.cancel());
    _externalSignalSub = null;
    _subscribedExternalSignalStream = null;
    if (pendingId != null) {
      widget.adapter.onDirtyStateChanged(pendingId, false);
    }
    widget.adapter.unregisterShutdownFlushHook(_flushForShutdown);
    if (pendingId != null && pendingDirty && !pendingReadOnly) {
      unawaited(
        widget.adapter.onLeaveOrDisposeDirty(
          documentId: pendingId,
          content: pendingBody,
          baseSha256: pendingBaseSha,
          hadExternalConflict: pendingHadExternalConflict,
        ),
      );
    }

    _sourceController.removeListener(_onSourceTextChanged);
    _sourceController.dispose();
    _effectiveSourceFocusNode.onKeyEvent = null;
    _ownedSourceFocusNode?.dispose();
    _disposeAllBlockControllers();
    _scrollController.dispose();
    super.dispose();
  }

  void _cancelTimers() {
    _autoSaveTimer?.cancel();
    _autoSaveTimer = null;
    _draftTimer?.cancel();
    _draftTimer = null;
  }

  @override
  void cancelPendingTimers() => _cancelTimers();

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

  void _loadDocument({
    bool preserveActiveIndex = false,
    String? externalReloadNotice,
  }) {
    _cancelTimers();
    _dismissAutocomplete(notify: false);
    final docId = widget.adapter.documentId;
    _loadedDocumentId = docId;
    _fileReadError = null;
    _isDirty = false;
    _isSaving = false;
    _externalConflictDiskBody = null;
    _externalConflictDiskSha = null;
    _syncedMode = _desiredEditorMode;

    final loaded = widget.adapter.loadDocument();
    _fileReadError = loaded.errorMessage;
    _loadedFileBaseSha256 = loaded.contentSha256;
    _loadedFileMtimeMs = loaded.mtimeMs;
    _localExternalReloadNotice =
        externalReloadNotice ?? loaded.externalReloadNotice;
    _lastPersistedBodyMd = loaded.persistedContent ?? loaded.content;
    _isDirty = loaded.isDirty;
    widget.adapter.onDirtyStateChanged(docId, _isDirty);

    final body = loaded.content;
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
      } else if (!_isReadOnly && body.isEmpty && isWysiwyg) {
        _activeBlockIndex = 0;
      } else {
        _activeBlockIndex = -1;
      }
    } finally {
      _suppressListeners = false;
    }
  }

  @override
  void reloadFromAdapter({
    bool preserveActiveIndex = true,
    String? externalReloadNotice,
  }) {
    if (!mounted) {
      return;
    }
    _loadDocument(
      preserveActiveIndex: preserveActiveIndex,
      externalReloadNotice: externalReloadNotice,
    );
    setState(() {});
  }

  void _onAdapterStateChanged() {
    if (!mounted) {
      return;
    }
    final nextMode = _desiredEditorMode;
    if (nextMode != _syncedMode) {
      _syncModeTransition(from: _syncedMode, to: nextMode);
    } else {
      setState(() {});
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
      if (to == NoteEditorMode.source && !_isReadOnly) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !isWysiwyg) {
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

    if (!isWysiwyg) {
      final text = _sourceController.text;
      final offset = WysiwygDocument.charOffsetForLine(text, targetLineIndex);
      if (!_isReadOnly) {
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
    if (!_isReadOnly && targetBlock.type != WysiwygBlockType.aiEmbed) {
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
    if (_isReadOnly || index < 0 || index >= _blocks.length) {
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
    if (_isReadOnly) {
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

  @override
  void setDirtyState(bool dirty) {
    final changed = _isDirty != dirty;
    _isDirty = dirty;
    final docId = _loadedDocumentId;
    if (docId != null) {
      widget.adapter.onDirtyStateChanged(docId, dirty);
    }
    if (changed && mounted) {
      setState(() {});
    }
  }

  @override
  void markExternalSaveCompleted({
    required String savedContent,
    String? contentSha256,
    int? mtimeMs,
  }) {
    _cancelTimers();
    _lastPersistedBodyMd = savedContent;
    if (contentSha256 != null) {
      _loadedFileBaseSha256 = contentSha256;
    }
    if (mtimeMs != null) {
      _loadedFileMtimeMs = mtimeMs;
    }
    _externalConflictDiskBody = null;
    _externalConflictDiskSha = null;
    if (_currentSerializedMarkdown() == savedContent) {
      setDirtyState(false);
    } else if (mounted) {
      setState(() {});
    }
  }

  void _markDirtyAndScheduleSave() {
    if (_localExternalReloadNotice != null ||
        widget.externalReloadNotice != null) {
      _localExternalReloadNotice = null;
      widget.onDismissExternalNotice?.call();
    }
    final docId = _loadedDocumentId;
    if (!_isDirty) {
      _isDirty = true;
      if (docId != null) {
        widget.adapter.onDirtyStateChanged(docId, true);
      }
      if (mounted) {
        setState(() {});
      }
    }
    if (docId != null) {
      widget.adapter.onContentEdited(docId, _currentSerializedMarkdown());
    }
    _draftTimer?.cancel();
    if (widget.adapter.draftsEnabled) {
      _draftTimer = Timer(widget.adapter.draftSaveDelay, () {
        unawaited(_saveDraftNow());
      });
    }
    _autoSaveTimer?.cancel();
    if (widget.adapter.autoSaveEnabled && _externalConflictDiskBody == null) {
      _autoSaveTimer = Timer(widget.adapter.autoSaveDelay, () {
        unawaited(_saveNoteNow());
      });
    }
  }

  Future<void> _saveDraftNow() async {
    final docId = _loadedDocumentId;
    if (docId == null || _isReadOnly || !widget.adapter.draftsEnabled) {
      return;
    }
    await widget.adapter.saveDraft(
      documentId: docId,
      content: _currentSerializedMarkdown(),
      baseSha256: _loadedFileBaseSha256,
    );
  }

  Future<void> _flushForShutdown() async {
    if (!mounted || !_isDirty) {
      return;
    }
    _cancelTimers();
    final docId = _loadedDocumentId;
    if (docId == null || _isReadOnly) {
      return;
    }
    final body = _currentSerializedMarkdown();
    final hadConflict = _externalConflictDiskBody != null;
    final result = await widget.adapter.onFlushForShutdown(
      documentId: docId,
      content: body,
      baseSha256: _loadedFileBaseSha256,
      hadExternalConflict: hadConflict,
    );
    if (result == null) {
      return;
    }
    if (result.handledWithConflictCopy) {
      if (mounted && _loadedDocumentId == docId) {
        _isDirty = false;
        _externalConflictDiskBody = null;
        _externalConflictDiskSha = null;
        widget.adapter.onDirtyStateChanged(docId, false);
      }
      return;
    }
    if (result.saved) {
      if (mounted && _loadedDocumentId == docId) {
        _isDirty = false;
        _lastPersistedBodyMd = body;
        if (result.contentSha256 != null) {
          _loadedFileBaseSha256 = result.contentSha256;
        }
        if (result.mtimeMs != null) {
          _loadedFileMtimeMs = result.mtimeMs;
        }
        widget.adapter.onDirtyStateChanged(docId, false);
      }
      return;
    }
    if (mounted && _loadedDocumentId == docId) {
      _isDirty = true;
      widget.adapter.onDirtyStateChanged(docId, true);
    }
  }

  @override
  Future<bool> saveNow({bool showFeedback = false}) =>
      _saveNoteNow(showFeedback: showFeedback);

  Future<bool> _saveNoteNow({bool showFeedback = false}) async {
    if (_isAnyControllerComposing || _isReadOnly) {
      return false;
    }
    final docId = _loadedDocumentId;
    if (docId == null) {
      return false;
    }
    _cancelTimers();
    final body = _currentSerializedMarkdown();
    if (_externalConflictDiskBody != null) {
      return false;
    }
    final needsUpdate =
        _isDirty ||
        body != _lastPersistedBodyMd ||
        widget.adapter.hasPendingMetadataChanges;
    if (!needsUpdate) {
      if (showFeedback) {
        widget.adapter.showBanner('文件已是最新状态。');
      }
      return true;
    }

    if (mounted) {
      setState(() => _isSaving = true);
    }
    try {
      final result = await widget.adapter.saveDocument(
        documentId: docId,
        content: body,
        baseSha256: _loadedFileBaseSha256,
        showFeedback: showFeedback,
        isDirty: _isDirty,
        lastPersistedContent: _lastPersistedBodyMd,
      );
      if (!mounted || _loadedDocumentId != docId) {
        return result.saved;
      }
      if (result.externalConflictDiskText != null) {
        setState(() {
          _externalConflictDiskBody = result.externalConflictDiskText;
          _externalConflictDiskSha = result.externalConflictDiskSha256;
        });
        return false;
      }
      if (result.saved) {
        _lastPersistedBodyMd = body;
        if (result.contentSha256 != null) {
          _loadedFileBaseSha256 = result.contentSha256;
        }
        if (result.mtimeMs != null) {
          _loadedFileMtimeMs = result.mtimeMs;
        }
        if (_currentSerializedMarkdown() == body) {
          _isDirty = false;
          widget.adapter.onDirtyStateChanged(docId, false);
        }
        if (showFeedback && !result.feedbackAlreadyShown) {
          widget.adapter.showBanner('文件已保存。');
        }
      }
      return result.saved;
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  void _onSourceTextChanged() {
    if (_suppressListeners || !mounted || _isReadOnly) {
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
    if (_suppressListeners || !mounted || _isReadOnly) {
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
    final isShift = HardwareKeyboard.instance.isShiftPressed;
    if (event.logicalKey == LogicalKeyboardKey.slash && !isShift) {
      toggleEditorMode();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyS && !isShift) {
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

  @override
  void toggleEditorMode() {
    if (_isAnyControllerComposing || _isPlainTextFile) {
      return;
    }
    widget.adapter.toggleEditorMode();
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
    if (trigger.kind == AutocompleteTriggerKind.slash ||
        trigger.kind == AutocompleteTriggerKind.contextBind) {
      results = BlinkSyntaxTextController.queryStaticAutocompleteCandidates(
        trigger,
      );
    } else {
      results = await widget.adapter.queryAutocomplete(trigger);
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
    if (isWysiwyg &&
        trigger.kind == AutocompleteTriggerKind.slash &&
        _activeBlockIndex >= 0 &&
        _activeBlockIndex < _blocks.length &&
        _tryApplyWysiwygSlashTemplate(trigger, candidate, ctrl)) {
      widget.adapter.onAutocompleteCandidateAccepted(candidate);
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
    widget.adapter.onAutocompleteCandidateAccepted(candidate);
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
    if (_isReadOnly || _isAnyControllerComposing) {
      return;
    }
    if (isWysiwyg &&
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
    if (_isReadOnly || _isAnyControllerComposing) {
      return;
    }
    if (!isWysiwyg) {
      _sourceController.insertSnippetIfNotComposing('# ');
      _effectiveSourceFocusNode.requestFocus();
      return;
    }
    if (_blocks.isEmpty) {
      return;
    }
    final idx = _activeBlockIndex.clamp(0, _blocks.length - 1);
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
    if (_isReadOnly || _isAnyControllerComposing) {
      return;
    }
    if (!isWysiwyg) {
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
    if (_isReadOnly || index < 0 || index >= _blocks.length) {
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
    if (widget.adapter.autoSaveEnabled) {
      setDirtyState(true);
      unawaited(_saveNoteNow());
    } else {
      _markDirtyAndScheduleSave();
    }
  }

  @override
  void insertSnippet(String snippet, {bool saveImmediately = false}) {
    if (_isReadOnly || _isAnyControllerComposing) {
      return;
    }
    if (isWysiwyg) {
      if (_activeBlockIndex < 0 || _activeBlockIndex >= _blocks.length) {
        _focusEndOrAppendParagraph();
      }
      _activeTextController?.insertSnippetIfNotComposing(snippet);
    } else {
      _sourceController.insertSnippetIfNotComposing(snippet);
    }
    _markDirtyAndScheduleSave();
    if (saveImmediately) {
      unawaited(_saveNoteNow());
    }
  }

  @override
  void replaceContentPreservingMode(String nextMd, {bool markDirty = false}) {
    _replaceBodyPreservingMode(nextMd);
    if (markDirty) {
      setDirtyState(true);
    } else if (mounted) {
      setState(() {});
    }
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

  @override
  Future<void> copyMarkdown() async {
    final md = _currentSerializedMarkdown();
    await Clipboard.setData(ClipboardData(text: md));
    widget.adapter.showBanner('已复制 Markdown 原文。');
  }

  // ---- External modification detection & conflict resolution ----

  @override
  Future<void> triggerExternalCheck({bool fromExternalSignal = true}) async {
    final docId = _loadedDocumentId;
    if (!mounted || docId == null || _isSaving || _resolvingExternalConflict) {
      return;
    }
    final currentEditorText = _currentSerializedMarkdown();
    final check = await widget.adapter.checkExternalModification(
      documentId: docId,
      currentContent: currentEditorText,
      baseSha256: _loadedFileBaseSha256,
      isDirty: _isDirty,
      fromExternalSignal: fromExternalSignal,
    );
    if (!mounted || _loadedDocumentId != docId) {
      return;
    }
    switch (check.status) {
      case MarkdownExternalCheckStatus.unchanged:
        if (_externalConflictDiskBody != null) {
          setState(() {
            _externalConflictDiskBody = null;
            _externalConflictDiskSha = null;
          });
        }
      case MarkdownExternalCheckStatus.syncedMetadata:
        _loadedFileBaseSha256 = check.diskSha256;
        if (check.mtimeMs != null) {
          _loadedFileMtimeMs = check.mtimeMs;
        }
        _lastPersistedBodyMd = currentEditorText;
        if (_externalConflictDiskBody != null) {
          setState(() {
            _externalConflictDiskBody = null;
            _externalConflictDiskSha = null;
          });
        }
      case MarkdownExternalCheckStatus.reload:
        final diskText = check.diskText ?? '';
        _replaceBodyPreservingMode(diskText);
        _loadedFileBaseSha256 = check.diskSha256;
        if (check.mtimeMs != null) {
          _loadedFileMtimeMs = check.mtimeMs;
        }
        _lastPersistedBodyMd = diskText;
        _externalConflictDiskBody = null;
        _externalConflictDiskSha = null;
        if (check.reloadNotice != null) {
          _localExternalReloadNotice = check.reloadNotice;
        }
        setState(() {});
      case MarkdownExternalCheckStatus.conflict:
        _autoSaveTimer?.cancel();
        _autoSaveTimer = null;
        if (_externalConflictDiskSha != check.diskSha256 ||
            _externalConflictDiskBody != check.diskText) {
          setState(() {
            _externalConflictDiskBody = check.diskText;
            _externalConflictDiskSha = check.diskSha256;
          });
        }
    }
  }

  Future<void> _compareExternalConflict() async {
    final externalText = _externalConflictDiskBody;
    if (externalText == null || !mounted) {
      return;
    }
    final choice = await BlinkExternalModifyCompareDialog.show(
      context: context,
      filePath: widget.adapter.displayPath,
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

  Future<void> _keepMyVersionResolveConflict() async {
    final docId = _loadedDocumentId;
    if (docId == null || _resolvingExternalConflict || !mounted) {
      return;
    }
    setState(() => _resolvingExternalConflict = true);
    _cancelTimers();
    try {
      final localBody = _currentSerializedMarkdown();
      final result = await widget.adapter.resolveConflictKeepMine(
        documentId: docId,
        localContent: localBody,
        externalDiskText: _externalConflictDiskBody ?? '',
      );
      if (!mounted || _loadedDocumentId != docId) {
        return;
      }
      if (result.resolved) {
        _lastPersistedBodyMd = localBody;
        if (result.contentSha256 != null) {
          _loadedFileBaseSha256 = result.contentSha256;
        }
        if (result.mtimeMs != null) {
          _loadedFileMtimeMs = result.mtimeMs;
        }
        _isDirty = false;
        _externalConflictDiskBody = null;
        _externalConflictDiskSha = null;
        widget.adapter.onDirtyStateChanged(docId, false);
      }
      setState(() {});
    } finally {
      if (mounted) {
        setState(() => _resolvingExternalConflict = false);
      }
    }
  }

  Future<void> _adoptExternalVersionResolveConflict() async {
    final docId = _loadedDocumentId;
    if (docId == null || _resolvingExternalConflict || !mounted) {
      return;
    }
    setState(() => _resolvingExternalConflict = true);
    _cancelTimers();
    try {
      final localUnsavedBody = _currentSerializedMarkdown();
      final result = await widget.adapter.resolveConflictAdoptExternal(
        documentId: docId,
        localContent: localUnsavedBody,
        externalDiskText: _externalConflictDiskBody ?? '',
      );
      if (!mounted || _loadedDocumentId != docId) {
        return;
      }
      if (result.resolved) {
        final adoptedText = result.nextContent ?? '';
        _replaceBodyPreservingMode(adoptedText);
        _lastPersistedBodyMd = adoptedText;
        if (result.contentSha256 != null) {
          _loadedFileBaseSha256 = result.contentSha256;
        }
        if (result.mtimeMs != null) {
          _loadedFileMtimeMs = result.mtimeMs;
        }
        _isDirty = false;
        _externalConflictDiskBody = null;
        _externalConflictDiskSha = null;
        _localExternalReloadNotice = null;
        widget.adapter.onDirtyStateChanged(docId, false);
      }
      setState(() {});
    } finally {
      if (mounted) {
        setState(() => _resolvingExternalConflict = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    if (_fileReadError != null) {
      final errorActions = widget.adapter.buildErrorActions(context, this);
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
                  if (errorActions != null) ...<Widget>[
                    const SizedBox(height: 16),
                    errorActions,
                  ],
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
            toggleEditorMode,
        const SingleActivator(LogicalKeyboardKey.slash, meta: true):
            toggleEditorMode,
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
                child: isWysiwyg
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
            if (widget.isMobile && !_isReadOnly)
              _buildMobileBottomAccessory(context, tokens)
            else if (!widget.isMobile && !_isReadOnly)
              _buildDesktopBottomToolbar(context, tokens),
          ],
        ),
      ),
    );
  }

  // ---- Desktop Typora-Style Bottom Toolbar (`DEC-035`) ----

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
          onTap: _isReadOnly ? null : onPressed,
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
        isWysiwyg &&
            _activeBlockIndex >= 0 &&
            _activeBlockIndex < _blocks.length
        ? _blocks[_activeBlockIndex].type
        : null;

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
          final compactExtraControls = availableWidth < 520;
          final showSaveStatus = availableWidth >= 420;

          final extraControls = widget.adapter.buildDesktopToolbarExtraControls(
            context,
            tokens,
            compact: compactExtraControls,
            actions: this,
          );
          final moreMenuButton = widget.adapter.buildDesktopMoreMenuButton(
            context,
            tokens,
            actions: this,
          );

          final statusWidth = showSaveStatus ? 70.0 : 0.0;
          final extraWidth = widget.adapter.desktopToolbarExtraControlsWidth(
            compact: compactExtraControls,
          );
          final modeToggleWidth = compactModeToggle ? 116.0 : 144.0;
          final moreWidth = moreMenuButton != null ? 34.0 : 0.0;
          final rightControlsWidth =
              statusWidth + 12.0 + extraWidth + modeToggleWidth + moreWidth;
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
              ...extraControls,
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
              if (moreMenuButton != null) ...<Widget>[
                const SizedBox(width: 4),
                moreMenuButton,
              ],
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
    final wysiwyg = isWysiwyg;
    if (compact) {
      return Tooltip(
        message: '切换编辑模式 (Ctrl+/)',
        child: InkWell(
          key: const Key('editor_mode_toggle'),
          borderRadius: BorderRadius.circular(8),
          onTap: toggleEditorMode,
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
                  wysiwyg ? Icons.article_outlined : Icons.code_rounded,
                  size: 15,
                  color: tokens.accentPrimary,
                ),
                const SizedBox(width: 4),
                Text(
                  wysiwyg ? '所见即所得' : '源代码',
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
        onTap: toggleEditorMode,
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
                  color: wysiwyg ? tokens.accentSubtle : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '所见即所得',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: wysiwyg
                        ? tokens.accentPrimary
                        : tokens.textSecondary,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: !wysiwyg ? tokens.accentSubtle : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '源代码',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: !wysiwyg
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
          if (!_isReadOnly)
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
          if (!_isReadOnly) ...<Widget>[
            _buildModeTogglePill(tokens, compact: true),
            IconButton(
              key: const Key('note_editor_more_button'),
              tooltip: '更多操作',
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              onPressed: () => unawaited(
                widget.adapter.openMobileMoreSheet(
                  context,
                  tokens,
                  actions: this,
                ),
              ),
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

  Widget _buildMobileBottomAccessory(
    BuildContext context,
    BlinkColorTokens tokens,
  ) {
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final isEditingFocused =
        keyboardInset > 0 ||
        (isWysiwyg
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
    final onTapLink = widget.adapter.onTapWikiLink;
    final onTapTag = widget.adapter.onTapTag;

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
                onTapLink: onTapLink,
                onTapTag: onTapTag,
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
            onTapLink: onTapLink,
            onTapTag: onTapTag,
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
                      onTapLink: onTapLink,
                      onTapTag: onTapTag,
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
                      onTapLink: onTapLink,
                      onTapTag: onTapTag,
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
                        onTapLink: onTapLink,
                        onTapTag: onTapTag,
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
                        onTapLink: onTapLink,
                        onTapTag: onTapTag,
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
                              onTapLink: onTapLink,
                              onTapTag: onTapTag,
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
          onTapLink: onTapLink,
          onTapTag: onTapTag,
        );

      case WysiwygBlockType.fold:
        return Stack(
          children: <Widget>[
            BfmPreviewView(
              bodyMd: block.text,
              onTapLink: onTapLink,
              onTapTag: onTapTag,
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
          onTapLink: onTapLink,
          onTapTag: onTapTag,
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
      height: 54,
      decoration: BoxDecoration(
        color: tokens.sidebar,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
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
                        minHeight: 44,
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
