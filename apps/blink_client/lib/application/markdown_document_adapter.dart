import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/editor_controller.dart';
import 'package:blink_client/platform/desktop_settings.dart';

/// Immutable snapshot loaded by a [MarkdownDocumentAdapter].
class MarkdownDocumentLoadResult {
  const MarkdownDocumentLoadResult({
    required this.content,
    this.persistedContent,
    this.errorMessage,
    this.contentSha256,
    this.mtimeMs,
    this.isDirty = false,
    this.externalReloadNotice,
  });

  final String content;
  final String? persistedContent;
  final String? errorMessage;
  final String? contentSha256;
  final int? mtimeMs;
  final bool isDirty;
  final String? externalReloadNotice;
}

/// Outcome of persisting document content through [MarkdownDocumentAdapter].
class MarkdownDocumentSaveResult {
  const MarkdownDocumentSaveResult({
    required this.saved,
    this.contentSha256,
    this.mtimeMs,
    this.externalConflictDiskText,
    this.externalConflictDiskSha256,
    this.handledWithConflictCopy = false,
    this.feedbackAlreadyShown = false,
  });

  final bool saved;
  final String? contentSha256;
  final int? mtimeMs;
  final String? externalConflictDiskText;
  final String? externalConflictDiskSha256;
  final bool handledWithConflictCopy;
  final bool feedbackAlreadyShown;
}

/// Classification returned by [MarkdownDocumentAdapter.checkExternalModification].
enum MarkdownExternalCheckStatus { unchanged, syncedMetadata, reload, conflict }

/// Result of checking whether the backing file changed externally on disk.
class MarkdownExternalCheckResult {
  const MarkdownExternalCheckResult.unchanged()
    : status = MarkdownExternalCheckStatus.unchanged,
      diskText = null,
      diskSha256 = null,
      mtimeMs = null,
      reloadNotice = null;

  const MarkdownExternalCheckResult.syncedMetadata({
    required this.diskSha256,
    this.mtimeMs,
  }) : status = MarkdownExternalCheckStatus.syncedMetadata,
       diskText = null,
       reloadNotice = null;

  const MarkdownExternalCheckResult.reload({
    required this.diskText,
    required this.diskSha256,
    this.mtimeMs,
    this.reloadNotice,
  }) : status = MarkdownExternalCheckStatus.reload;

  const MarkdownExternalCheckResult.conflict({
    required this.diskText,
    required this.diskSha256,
  }) : status = MarkdownExternalCheckStatus.conflict,
       mtimeMs = null,
       reloadNotice = null;

  final MarkdownExternalCheckStatus status;
  final String? diskText;
  final String? diskSha256;
  final int? mtimeMs;
  final String? reloadNotice;
}

/// Outcome of resolving an external-modification conflict (`keepMine` /
/// `adoptExternal`).
class MarkdownConflictResolutionResult {
  const MarkdownConflictResolutionResult({
    required this.resolved,
    this.nextContent,
    this.contentSha256,
    this.mtimeMs,
  });

  final bool resolved;

  /// When non-null (for example after adopting the external disk version),
  /// the editor replaces its in-memory body with this text.
  final String? nextContent;
  final String? contentSha256;
  final int? mtimeMs;
}

/// Host-facing actions exposed by [BlinkMarkdownEditorCore].
abstract interface class BlinkMarkdownEditorActions {
  String get currentMarkdown;
  bool get isDirty;
  bool get isSaving;
  bool get isComposing;
  bool get isWysiwyg;
  bool get isResolvingExternalConflict;
  bool get hasExternalConflict;
  String? get loadedBaseSha256;
  int? get loadedMtimeMs;

  Future<bool> saveNow({bool showFeedback = false});
  Future<void> copyMarkdown();
  void insertSnippet(String snippet, {bool saveImmediately = false});
  void replaceContentPreservingMode(
    String nextMarkdown, {
    bool markDirty = false,
  });
  void setDirtyState(bool dirty);
  void markExternalSaveCompleted({
    required String savedContent,
    String? contentSha256,
    int? mtimeMs,
  });
  void cancelPendingTimers();
  void reloadFromAdapter({
    bool preserveActiveIndex = true,
    String? externalReloadNotice,
  });
  Future<void> triggerExternalCheck({bool fromExternalSignal = true});
  void toggleEditorMode();
}

/// Controller attached to a mounted [BlinkMarkdownEditorCore] so host shells
/// (Vault workspace or Standalone local-file editor) can invoke editor actions
/// cleanly without duplicating editor state.
class BlinkMarkdownEditorCoreController implements BlinkMarkdownEditorActions {
  BlinkMarkdownEditorActions? _delegate;

  bool get isAttached => _delegate != null;

  void attach(BlinkMarkdownEditorActions delegate) {
    _delegate = delegate;
  }

  void detach(BlinkMarkdownEditorActions delegate) {
    if (identical(_delegate, delegate)) {
      _delegate = null;
    }
  }

  @override
  String get currentMarkdown => _delegate?.currentMarkdown ?? '';

  @override
  bool get isDirty => _delegate?.isDirty ?? false;

  @override
  bool get isSaving => _delegate?.isSaving ?? false;

  @override
  bool get isComposing => _delegate?.isComposing ?? false;

  @override
  bool get isWysiwyg => _delegate?.isWysiwyg ?? true;

  @override
  bool get isResolvingExternalConflict =>
      _delegate?.isResolvingExternalConflict ?? false;

  @override
  bool get hasExternalConflict => _delegate?.hasExternalConflict ?? false;

  @override
  String? get loadedBaseSha256 => _delegate?.loadedBaseSha256;

  @override
  int? get loadedMtimeMs => _delegate?.loadedMtimeMs;

  @override
  Future<bool> saveNow({bool showFeedback = false}) async =>
      _delegate?.saveNow(showFeedback: showFeedback) ?? false;

  @override
  Future<void> copyMarkdown() async {
    await _delegate?.copyMarkdown();
  }

  @override
  void insertSnippet(String snippet, {bool saveImmediately = false}) {
    _delegate?.insertSnippet(snippet, saveImmediately: saveImmediately);
  }

  @override
  void replaceContentPreservingMode(
    String nextMarkdown, {
    bool markDirty = false,
  }) {
    _delegate?.replaceContentPreservingMode(nextMarkdown, markDirty: markDirty);
  }

  @override
  void setDirtyState(bool dirty) {
    _delegate?.setDirtyState(dirty);
  }

  @override
  void markExternalSaveCompleted({
    required String savedContent,
    String? contentSha256,
    int? mtimeMs,
  }) {
    _delegate?.markExternalSaveCompleted(
      savedContent: savedContent,
      contentSha256: contentSha256,
      mtimeMs: mtimeMs,
    );
  }

  @override
  void cancelPendingTimers() {
    _delegate?.cancelPendingTimers();
  }

  @override
  void reloadFromAdapter({
    bool preserveActiveIndex = true,
    String? externalReloadNotice,
  }) {
    _delegate?.reloadFromAdapter(
      preserveActiveIndex: preserveActiveIndex,
      externalReloadNotice: externalReloadNotice,
    );
  }

  @override
  Future<void> triggerExternalCheck({bool fromExternalSignal = true}) async {
    await _delegate?.triggerExternalCheck(
      fromExternalSignal: fromExternalSignal,
    );
  }

  @override
  void toggleEditorMode() {
    _delegate?.toggleEditorMode();
  }
}

/// Vault-agnostic document adapter powering [BlinkMarkdownEditorCore].
///
/// Implemented by both the full BLINK Vault workspace editor and the standalone
/// local-file Markdown editor so both share 100% of the exact same BFM v1
/// WYSIWYG / Source engine and `SPK-02` CJK IME guards.
abstract class MarkdownDocumentAdapter {
  /// Stable identity of the currently open document (e.g. Vault `fileId` or
  /// standalone document token/path). Changing this causes the editor core to
  /// leave the old document and load the new one.
  String get documentId;

  /// Human-readable title or filename.
  String get displayTitle;

  /// Display path shown in external-modification comparison dialogs.
  String get displayPath;

  /// Whether the file is plain text (locks editor to Source mode).
  bool get isPlainText => false;

  /// Whether editing is disabled (e.g. trashed or read-only file).
  bool get isReadOnly => false;

  /// Preferred editor mode (`wysiwyg` or `source`).
  NoteEditorMode get editorMode;

  /// Toggles between WYSIWYG and Source mode.
  void toggleEditorMode();

  /// Optional listenable notified when host-owned editor state changes
  /// (such as [editorMode], auto-save preference, or host toolbar state).
  Listenable? get stateListenable => null;

  /// Whether edits trigger debounced auto-save to disk.
  bool get autoSaveEnabled => true;

  /// Debounce delay when [autoSaveEnabled] is `true`.
  Duration get autoSaveDelay => const Duration(milliseconds: 600);

  /// Whether debounced crash-recovery drafts are enabled.
  bool get draftsEnabled => false;

  /// Debounce delay when [draftsEnabled] is `true`.
  Duration get draftSaveDelay => const Duration(milliseconds: 400);

  /// Whether host-managed metadata (such as Vault sticky privacy flags) has
  /// pending changes requiring a save even if body text is unchanged.
  bool get hasPendingMetadataChanges => false;

  /// Loads initial or refreshed document content from the backing store.
  MarkdownDocumentLoadResult loadDocument();

  /// Persists [content] to the backing store.
  Future<MarkdownDocumentSaveResult> saveDocument({
    required String documentId,
    required String content,
    required String? baseSha256,
    required bool showFeedback,
    required bool isDirty,
    required String lastPersistedContent,
  });

  /// Persists a crash-recovery draft when [draftsEnabled] is `true`.
  Future<void> saveDraft({
    required String documentId,
    required String content,
    required String? baseSha256,
  }) async {}

  /// Called when switching away from [documentId] or disposing while dirty.
  Future<void> onLeaveOrDisposeDirty({
    required String documentId,
    required String content,
    required String? baseSha256,
    required bool hadExternalConflict,
  }) async {}

  /// Called during host application shutdown to flush unsaved edits.
  Future<MarkdownDocumentSaveResult?> onFlushForShutdown({
    required String documentId,
    required String content,
    required String? baseSha256,
    required bool hadExternalConflict,
  }) async => null;

  /// Registers a shutdown flush hook with the host lifecycle if supported.
  void registerShutdownFlushHook(Future<void> Function() hook) {}

  /// Unregisters a shutdown flush hook from the host lifecycle.
  void unregisterShutdownFlushHook(Future<void> Function() hook) {}

  /// Reports dirty state transitions back to the host.
  void onDirtyStateChanged(String documentId, bool isDirty) {}

  /// Optional live notification whenever the editor buffer changes.
  void onContentEdited(String documentId, String content) {}

  /// Shows brief non-modal feedback in the host UI.
  void showBanner(String message, {bool isError = false}) {}

  /// Optional host-supplied autocomplete candidates (e.g. `#` tags and `[[`
  /// wikilinks in Vault mode). Built-in `/` and `@` static snippets always work
  /// directly inside [BlinkMarkdownEditorCore].
  Future<List<AutocompleteCandidate>> queryAutocomplete(
    AutocompleteTrigger trigger,
  ) async => const <AutocompleteCandidate>[];

  /// Optional notification when an autocomplete candidate is accepted.
  void onAutocompleteCandidateAccepted(AutocompleteCandidate candidate) {}

  /// Optional handler when the user taps a `[[wikilink]]` in WYSIWYG mode.
  ValueChanged<BfmParsedLink>? get onTapWikiLink => null;

  /// Optional handler when the user taps a `#tag` in WYSIWYG mode.
  ValueChanged<String>? get onTapTag => null;

  /// Optional broadcast stream emitting `true` (known external signal) or
  /// `false` (general disk re-check) when the host observes external updates.
  Stream<bool>? get externalChangeSignals => null;

  /// Checks whether the backing file changed externally relative to [baseSha256].
  Future<MarkdownExternalCheckResult> checkExternalModification({
    required String documentId,
    required String currentContent,
    required String? baseSha256,
    required bool isDirty,
    required bool fromExternalSignal,
  }) async => const MarkdownExternalCheckResult.unchanged();

  /// Resolves an external-modification conflict by keeping local edits.
  Future<MarkdownConflictResolutionResult> resolveConflictKeepMine({
    required String documentId,
    required String localContent,
    required String externalDiskText,
  }) async => const MarkdownConflictResolutionResult(resolved: false);

  /// Resolves an external-modification conflict by adopting the disk version.
  Future<MarkdownConflictResolutionResult> resolveConflictAdoptExternal({
    required String documentId,
    required String localContent,
    required String externalDiskText,
  }) async => const MarkdownConflictResolutionResult(resolved: false);

  /// Optional action widget rendered below an inline read-error message.
  Widget? buildErrorActions(
    BuildContext context,
    BlinkMarkdownEditorActions actions,
  ) => null;

  /// Optional desktop bottom-toolbar trailing widgets placed between the save
  /// status indicator and the mode toggle pill.
  List<Widget> buildDesktopToolbarExtraControls(
    BuildContext context,
    BlinkColorTokens tokens, {
    required bool compact,
    required BlinkMarkdownEditorActions actions,
  }) => const <Widget>[];

  /// Estimated logical width reserved for [buildDesktopToolbarExtraControls]
  /// when computing responsive format-button overflow.
  double desktopToolbarExtraControlsWidth({required bool compact}) => 0.0;

  /// Optional desktop bottom-toolbar `⋯` menu button.
  Widget? buildDesktopMoreMenuButton(
    BuildContext context,
    BlinkColorTokens tokens, {
    required BlinkMarkdownEditorActions actions,
  }) => null;

  /// Optional mobile `⋯` bottom sheet trigger.
  Future<void> openMobileMoreSheet(
    BuildContext context,
    BlinkColorTokens tokens, {
    required BlinkMarkdownEditorActions actions,
  }) async {}
}
