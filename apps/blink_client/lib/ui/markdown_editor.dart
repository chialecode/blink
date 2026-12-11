import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/editor_controller.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/markdown_document_adapter.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/file_history_panel.dart';
import 'package:blink_client/ui/markdown_editor_core.dart';

/// Typora-style dual-mode Markdown editor (`所见即所得` / `源代码`) for BLINK
/// Format 2 Vault Markdown and plain-text files (`DEC-037`, `DEC-040`).
///
/// Thin Vault workspace wrapper around the shared [BlinkMarkdownEditorCore]
/// engine, supplying Vault file loading/saving, crash-recovery drafts, sticky
/// `#private` controls, attachments, version history, and `#`/`[[` vault
/// autocomplete.
class BlinkMarkdownEditor extends StatefulWidget {
  const BlinkMarkdownEditor({
    required this.workspace,
    required this.fileOpenerContext,
    this.externalReloadVersion = 0,
    this.externalReloadNotice,
    this.onDismissExternalNotice,
    this.targetLineIndex,
    this.jumpRequestVersion = 0,
    this.isMobile = false,
    this.onBack,
    this.onTagTap,
    this.externalFocusNode,
    super.key,
  });

  final BlinkWorkspaceController workspace;

  /// Format 2 file binding (`DEC-037`): reads and atomically writes the
  /// backing disk file through [FileVault].
  final FileOpenerContext fileOpenerContext;
  final int externalReloadVersion;
  final String? externalReloadNotice;
  final VoidCallback? onDismissExternalNotice;

  /// Optional 0-based Markdown line index to jump and scroll to.
  final int? targetLineIndex;

  /// Monotonic counter bumped per explicit jump request so re-jumping on an
  /// already-open file or the same line triggers reliably.
  final int jumpRequestVersion;
  final bool isMobile;
  final VoidCallback? onBack;
  final ValueChanged<String>? onTagTap;
  final FocusNode? externalFocusNode;

  @override
  State<BlinkMarkdownEditor> createState() => _BlinkMarkdownEditorState();
}

class _BlinkMarkdownEditorState extends State<BlinkMarkdownEditor> {
  final BlinkMarkdownEditorCoreController _coreController =
      BlinkMarkdownEditorCoreController();
  final StreamController<bool> _externalSignalController =
      StreamController<bool>.broadcast();
  final ValueNotifier<int> _uiRevision = ValueNotifier<int>(0);

  StreamSubscription<ScanReport>? _vaultReconcileSub;
  StreamSubscription<DerivationReport>? _vaultDerivationSub;
  FileVault? _subscribedFileVault;

  late _VaultMarkdownDocumentAdapter _adapter;

  @override
  void initState() {
    super.initState();
    _adapter = _buildAdapter();
    _bindFileVaultStreams(widget.fileOpenerContext.vault);
  }

  _VaultMarkdownDocumentAdapter _buildAdapter() {
    return _VaultMarkdownDocumentAdapter(
      workspace: widget.workspace,
      fileOpenerContext: widget.fileOpenerContext,
      isMobile: widget.isMobile,
      onBack: widget.onBack,
      onTagTap: widget.onTagTap,
      externalChangeSignals: _externalSignalController.stream,
      uiRevision: _uiRevision,
      isMounted: () => mounted,
      getContext: () => context,
    );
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
      if (!mounted) {
        return;
      }
      final fid = _adapter.documentId;
      if (report.modifiedFileIds.contains(fid)) {
        _externalSignalController.add(true);
      }
    }, onError: (_) {});
    _vaultDerivationSub = vault.derivationReports.listen((_) {
      if (!mounted) {
        return;
      }
      _externalSignalController.add(false);
    }, onError: (_) {});
  }

  @override
  void didUpdateWidget(covariant BlinkMarkdownEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextCtx = widget.fileOpenerContext;
    final prevCtx = oldWidget.fileOpenerContext;
    _bindFileVaultStreams(nextCtx.vault);

    final switchedFile = nextCtx.file.fileId != prevCtx.file.fileId;
    if (switchedFile || oldWidget.workspace != widget.workspace) {
      _adapter = _buildAdapter();
      return;
    }

    // Same open file: refresh adapter references in place while preserving
    // privacy / loaded metadata state, then check if an external reload or
    // conflict check should trigger.
    final loadedOsRelPath = _adapter.loadedFileOsRelPath;
    final loadedBaseSha = _coreController.loadedBaseSha256;
    final loadedMtimeMs = _coreController.loadedMtimeMs;
    final privacyLocked = _adapter.privacyLocked;

    _adapter.updateHostBindings(
      workspace: widget.workspace,
      fileOpenerContext: nextCtx,
      isMobile: widget.isMobile,
      onBack: widget.onBack,
      onTagTap: widget.onTagTap,
    );

    if (!_coreController.isDirty &&
        !_coreController.isSaving &&
        !_coreController.isResolvingExternalConflict &&
        !_coreController.isComposing &&
        (widget.externalReloadVersion != oldWidget.externalReloadVersion ||
            nextCtx.file.osRelPath != loadedOsRelPath ||
            nextCtx.file.contentSha256 != loadedBaseSha ||
            nextCtx.file.mtimeMs != loadedMtimeMs ||
            nextCtx.isPrivate != privacyLocked)) {
      final isExternalRev =
          widget.externalReloadNotice != null ||
          (nextCtx.file.contentSha256 != null &&
              loadedBaseSha != null &&
              nextCtx.file.contentSha256 != loadedBaseSha &&
              nextCtx.vault.isOpen &&
              nextCtx.vault.history
                      .latestRevision(nextCtx.file.fileId)
                      ?.origin ==
                  RevisionOrigin.external);
      _coreController.reloadFromAdapter(
        preserveActiveIndex: true,
        externalReloadNotice: isExternalRev ? '已载入外部修改' : null,
      );
    } else if (_coreController.isDirty &&
        !_coreController.isSaving &&
        !_coreController.isResolvingExternalConflict &&
        nextCtx.file.contentSha256 != null &&
        loadedBaseSha != null &&
        nextCtx.file.contentSha256 != loadedBaseSha) {
      unawaited(_coreController.triggerExternalCheck(fromExternalSignal: true));
    }
  }

  @override
  void dispose() {
    unawaited(_vaultReconcileSub?.cancel());
    unawaited(_vaultDerivationSub?.cancel());
    _vaultReconcileSub = null;
    _vaultDerivationSub = null;
    _subscribedFileVault = null;
    unawaited(_externalSignalController.close());
    _uiRevision.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return BlinkMarkdownEditorCore(
      adapter: _adapter,
      controller: _coreController,
      externalReloadNotice: widget.externalReloadNotice,
      onDismissExternalNotice: widget.onDismissExternalNotice,
      targetLineIndex: widget.targetLineIndex,
      jumpRequestVersion: widget.jumpRequestVersion,
      isMobile: widget.isMobile,
      onBack: widget.onBack,
      externalFocusNode: widget.externalFocusNode,
    );
  }
}

class _VaultMarkdownDocumentAdapter extends MarkdownDocumentAdapter {
  _VaultMarkdownDocumentAdapter({
    required this.workspace,
    required this.fileOpenerContext,
    required this.isMobile,
    required this.onBack,
    required this.onTagTap,
    required this.externalChangeSignals,
    required this.uiRevision,
    required this.isMounted,
    required this.getContext,
  }) : _privacyLocked = fileOpenerContext.isPrivate,
       _loadedFileOsRelPath = fileOpenerContext.file.osRelPath,
       _mergedListenable = Listenable.merge(<Listenable>[
         workspace,
         uiRevision,
       ]);

  static const BfmEngine _bfm = BfmEngine();

  BlinkWorkspaceController workspace;
  FileOpenerContext fileOpenerContext;
  bool isMobile;
  VoidCallback? onBack;
  ValueChanged<String>? onTagTap;

  @override
  final Stream<bool> externalChangeSignals;
  final ValueNotifier<int> uiRevision;
  final bool Function() isMounted;
  final BuildContext Function() getContext;
  final Listenable _mergedListenable;

  String? _loadedFileOsRelPath;
  bool _privacyLocked;
  bool _pendingPrivacyDowngrade = false;

  String? get loadedFileOsRelPath => _loadedFileOsRelPath;
  bool get privacyLocked => _privacyLocked;

  void updateHostBindings({
    required BlinkWorkspaceController workspace,
    required FileOpenerContext fileOpenerContext,
    required bool isMobile,
    required VoidCallback? onBack,
    required ValueChanged<String>? onTagTap,
  }) {
    this.workspace = workspace;
    this.fileOpenerContext = fileOpenerContext;
    this.isMobile = isMobile;
    this.onBack = onBack;
    this.onTagTap = onTagTap;
  }

  void _bumpUi() {
    if (isMounted()) {
      uiRevision.value++;
    }
  }

  bool _isCurrentlyPrivate(String markdown) =>
      _privacyLocked || _bfm.parse(markdown).hasPrivateToken;

  @override
  String get documentId => fileOpenerContext.file.fileId;

  @override
  String get displayTitle => pathBasename(fileOpenerContext.file.osRelPath);

  @override
  String get displayPath => fileOpenerContext.file.osRelPath;

  @override
  bool get isPlainText => fileOpenerContext.file.kind == VaultFileKind.text;

  @override
  bool get isReadOnly => fileOpenerContext.file.isDeleted;

  @override
  NoteEditorMode get editorMode => workspace.noteEditorMode;

  @override
  void toggleEditorMode() => workspace.toggleNoteEditorMode();

  @override
  Listenable get stateListenable => _mergedListenable;

  @override
  bool get autoSaveEnabled => true;

  @override
  bool get draftsEnabled => true;

  @override
  bool get hasPendingMetadataChanges =>
      _pendingPrivacyDowngrade || fileOpenerContext.isPrivate != _privacyLocked;

  @override
  ValueChanged<BfmParsedLink> get onTapWikiLink => _handleLinkTap;

  @override
  ValueChanged<String>? get onTapTag => onTagTap;

  @override
  void registerShutdownFlushHook(Future<void> Function() hook) {
    workspace.addDraftFlushHook(hook);
  }

  @override
  void unregisterShutdownFlushHook(Future<void> Function() hook) {
    workspace.removeDraftFlushHook(hook);
  }

  @override
  void onDirtyStateChanged(String documentId, bool isDirty) {
    workspace.fileWorkspace.setTabDirty(documentId, isDirty);
  }

  @override
  void showBanner(String message, {bool isError = false}) {
    workspace.showBanner(message, isError: isError);
  }

  @override
  void onAutocompleteCandidateAccepted(AutocompleteCandidate candidate) {
    if (candidate.isPrivate) {
      _privacyLocked = true;
      _bumpUi();
    }
  }

  @override
  MarkdownDocumentLoadResult loadDocument() {
    final ctx = fileOpenerContext;
    _loadedFileOsRelPath = ctx.file.osRelPath;
    _privacyLocked = ctx.isPrivate;
    _pendingPrivacyDowngrade = false;

    String? readError;
    var body = '';
    Uint8List? rawBytes;
    if (!ctx.diskFile.existsSync()) {
      readError = '磁盘上找不到该文件，可能已被外部移动或删除。';
    } else {
      try {
        rawBytes = ctx.diskFile.readAsBytesSync();
        body = utf8.decode(rawBytes);
      } catch (error) {
        readError = '无法按 UTF-8 文本读取该文件：$error';
      }
    }
    final baseSha = rawBytes != null
        ? sha256OfBytes(rawBytes)
        : ctx.file.contentSha256;

    if (!ctx.file.isDeleted && readError == null && ctx.vault.isOpen) {
      final draft = ctx.vault.writer.readDraft('file:${ctx.file.fileId}');
      if (draft != null && draft.body != body) {
        final fileMtime = DateTime.fromMillisecondsSinceEpoch(
          ctx.file.mtimeMs,
          isUtc: true,
        );
        if (draft.updatedAtUtc.isAfter(fileMtime)) {
          return MarkdownDocumentLoadResult(
            content: draft.body,
            persistedContent: body,
            contentSha256: baseSha,
            mtimeMs: ctx.file.mtimeMs,
            isDirty: true,
          );
        }
      }
    }

    return MarkdownDocumentLoadResult(
      content: body,
      persistedContent: body,
      errorMessage: readError,
      contentSha256: baseSha,
      mtimeMs: ctx.file.mtimeMs,
      isDirty: false,
    );
  }

  @override
  Future<void> saveDraft({
    required String documentId,
    required String content,
    required String? baseSha256,
  }) async {
    final ctx = fileOpenerContext;
    if (!ctx.vault.isOpen || ctx.file.isDeleted) {
      return;
    }
    ctx.vault.writer.saveDraft(
      FileDraft(
        draftKey: 'file:$documentId',
        fileId: documentId,
        osRelPath: ctx.file.osRelPath,
        body: content,
        baseSha256: baseSha256,
        updatedAtUtc: DateTime.now().toUtc(),
      ),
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
  }) async {
    final ctx = fileOpenerContext;
    // Guard against overwriting an external edit that landed on disk before
    // the watcher/scanner fired (`docs/design/file-vault.md` §6).
    if (ctx.vault.isOpen && ctx.diskFile.existsSync() && baseSha256 != null) {
      try {
        final diskBytes = ctx.diskFile.readAsBytesSync();
        final diskSha = sha256OfBytes(diskBytes);
        if (diskSha != baseSha256) {
          final diskText = utf8.decode(diskBytes, allowMalformed: true);
          if (diskText != lastPersistedContent) {
            if (ctx.vault.history.latestRevision(documentId)?.sha256 !=
                diskSha) {
              await ctx.vault.history.recordTextVersion(
                fileId: documentId,
                bytes: diskBytes,
                origin: RevisionOrigin.external,
                sha256: diskSha,
              );
            }
            return MarkdownDocumentSaveResult(
              saved: false,
              externalConflictDiskText: diskText,
              externalConflictDiskSha256: diskSha,
            );
          }
        }
      } catch (_) {}
    }

    final updated = await _persistFileSnapshot(
      fileId: documentId,
      bodyMd: content,
      isPrivate: _privacyLocked,
      workspace: workspace,
      allowPrivacyDowngrade: _pendingPrivacyDowngrade,
    );
    if (updated == null) {
      return const MarkdownDocumentSaveResult(saved: false);
    }
    _pendingPrivacyDowngrade = false;
    final nextSha =
        updated.contentSha256 ??
        sha256OfBytes(Uint8List.fromList(utf8.encode(content)));
    _bumpUi();
    return MarkdownDocumentSaveResult(
      saved: true,
      contentSha256: nextSha,
      mtimeMs: updated.mtimeMs,
    );
  }

  @override
  Future<void> onLeaveOrDisposeDirty({
    required String documentId,
    required String content,
    required String? baseSha256,
    required bool hadExternalConflict,
  }) async {
    final osRelPath = _loadedFileOsRelPath ?? fileOpenerContext.file.osRelPath;
    final originalWasPrivate = fileOpenerContext.isPrivate;
    final isPrivate = _privacyLocked;
    final allowDowngrade = _pendingPrivacyDowngrade;
    _pendingPrivacyDowngrade = false;
    await _persistFileOnLeaveOrShutdown(
      fileId: documentId,
      osRelPath: osRelPath,
      bodyMd: content,
      baseSha256: baseSha256,
      hadExternalConflict: hadExternalConflict,
      isPrivate: isPrivate,
      originalWasPrivate: originalWasPrivate,
      allowPrivacyDowngrade: allowDowngrade,
      workspace: workspace,
    );
  }

  @override
  Future<MarkdownDocumentSaveResult?> onFlushForShutdown({
    required String documentId,
    required String content,
    required String? baseSha256,
    required bool hadExternalConflict,
  }) async {
    final osRelPath = _loadedFileOsRelPath ?? fileOpenerContext.file.osRelPath;
    final allowDowngrade = _pendingPrivacyDowngrade;
    final result = await _persistFileOnLeaveOrShutdown(
      fileId: documentId,
      osRelPath: osRelPath,
      bodyMd: content,
      baseSha256: baseSha256,
      hadExternalConflict: hadExternalConflict,
      isPrivate: _privacyLocked,
      originalWasPrivate: fileOpenerContext.isPrivate,
      allowPrivacyDowngrade: allowDowngrade,
      workspace: workspace,
    );
    if (result.wroteConflictCopy) {
      _pendingPrivacyDowngrade = false;
      return const MarkdownDocumentSaveResult(
        saved: true,
        handledWithConflictCopy: true,
      );
    }
    if (result.record != null) {
      _pendingPrivacyDowngrade = false;
      return MarkdownDocumentSaveResult(
        saved: true,
        contentSha256: result.record!.contentSha256,
        mtimeMs: result.record!.mtimeMs,
      );
    }
    _pendingPrivacyDowngrade = allowDowngrade;
    workspace.fileWorkspace.setTabDirty(documentId, true);
    throw BlinkException(
      code: BlinkErrorCode.ioError,
      message: '保存当前编辑的文件失败，已保留未保存内容。',
    );
  }

  @override
  Future<List<AutocompleteCandidate>> queryAutocomplete(
    AutocompleteTrigger trigger,
  ) async {
    final ctx = fileOpenerContext;
    if (!ctx.vault.isOpen) {
      return const <AutocompleteCandidate>[];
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

  @override
  Future<MarkdownExternalCheckResult> checkExternalModification({
    required String documentId,
    required String currentContent,
    required String? baseSha256,
    required bool isDirty,
    required bool fromExternalSignal,
  }) async {
    final ctx = fileOpenerContext;
    if (!ctx.vault.isOpen) {
      return const MarkdownExternalCheckResult.unchanged();
    }
    final latestRec = ctx.vault.index.byId(documentId) ?? ctx.file;
    final diskFile = ctx.vault.layout.fileOf(latestRec.osRelPath);
    if (!diskFile.existsSync()) {
      return const MarkdownExternalCheckResult.unchanged();
    }
    final Uint8List diskBytes;
    final String diskText;
    try {
      diskBytes = diskFile.readAsBytesSync();
      diskText = utf8.decode(diskBytes, allowMalformed: true);
    } catch (_) {
      return const MarkdownExternalCheckResult.unchanged();
    }
    final diskSha = sha256OfBytes(diskBytes);
    if (baseSha256 != null && diskSha == baseSha256) {
      return const MarkdownExternalCheckResult.unchanged();
    }

    final mtimeMs = diskFile.statSync().modified.millisecondsSinceEpoch;
    if (diskText == currentContent) {
      final latestPrivacy = ctx.vault.privacy.getPrivacy(latestRec.fileId);
      if (latestPrivacy.isPrivate != _privacyLocked) {
        _privacyLocked = latestPrivacy.isPrivate;
        _bumpUi();
      }
      return MarkdownExternalCheckResult.syncedMetadata(
        diskSha256: diskSha,
        mtimeMs: mtimeMs,
      );
    }

    if (!isDirty) {
      final isExternalRev =
          fromExternalSignal ||
          ctx.vault.history.latestRevision(latestRec.fileId)?.origin ==
              RevisionOrigin.external;
      _privacyLocked = ctx.vault.privacy.getPrivacy(latestRec.fileId).isPrivate;
      _pendingPrivacyDowngrade = false;
      _bumpUi();
      return MarkdownExternalCheckResult.reload(
        diskText: diskText,
        diskSha256: diskSha,
        mtimeMs: mtimeMs,
        reloadNotice: isExternalRev ? '已载入外部修改' : null,
      );
    }

    return MarkdownExternalCheckResult.conflict(
      diskText: diskText,
      diskSha256: diskSha,
    );
  }

  @override
  Future<MarkdownConflictResolutionResult> resolveConflictKeepMine({
    required String documentId,
    required String localContent,
    required String externalDiskText,
  }) async {
    final ctx = fileOpenerContext;
    if (!ctx.vault.isOpen) {
      return const MarkdownConflictResolutionResult(resolved: false);
    }
    try {
      final latestRec = ctx.vault.index.byId(documentId) ?? ctx.file;
      final diskFile = ctx.vault.layout.fileOf(latestRec.osRelPath);
      final externalText = diskFile.existsSync()
          ? await diskFile.readAsString()
          : externalDiskText;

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

      // 2. Write our local version to the original file.
      final updated = await _persistFileSnapshot(
        fileId: latestRec.fileId,
        bodyMd: localContent,
        isPrivate: _privacyLocked,
        workspace: workspace,
        allowPrivacyDowngrade: _pendingPrivacyDowngrade,
      );
      if (updated == null) {
        await workspace.fileWorkspace.refreshAll();
        workspace.showBanner(
          '写回原文件失败，外部版本已另存为 ${pathBasename(conflictCopyRel)}，本地编辑仍保留在编辑器中。',
          isError: true,
        );
        return const MarkdownConflictResolutionResult(resolved: false);
      }
      _privacyLocked = ctx.vault.privacy.getPrivacy(latestRec.fileId).isPrivate;
      _pendingPrivacyDowngrade = false;
      await workspace.fileWorkspace.refreshAll();
      workspace.fileWorkspace.showToast(
        '已保留我的版本，外部版本另存为 ${pathBasename(conflictCopyRel)}',
      );
      _bumpUi();
      return MarkdownConflictResolutionResult(
        resolved: true,
        contentSha256:
            updated.contentSha256 ??
            sha256OfBytes(Uint8List.fromList(utf8.encode(localContent))),
        mtimeMs: updated.mtimeMs,
      );
    } catch (error) {
      workspace.showBanner('保留我的版本失败：$error', isError: true);
      return const MarkdownConflictResolutionResult(resolved: false);
    }
  }

  @override
  Future<MarkdownConflictResolutionResult> resolveConflictAdoptExternal({
    required String documentId,
    required String localContent,
    required String externalDiskText,
  }) async {
    final ctx = fileOpenerContext;
    if (!ctx.vault.isOpen) {
      return const MarkdownConflictResolutionResult(resolved: false);
    }
    try {
      final latestRec = ctx.vault.index.byId(documentId) ?? ctx.file;
      final diskFile = ctx.vault.layout.fileOf(latestRec.osRelPath);
      final externalBytes = diskFile.existsSync()
          ? await diskFile.readAsBytes()
          : Uint8List.fromList(utf8.encode(externalDiskText));
      final externalSha = sha256OfBytes(externalBytes);
      final externalText = utf8.decode(externalBytes, allowMalformed: true);

      // 1. Preserve current unsaved local edits into HistoryStore (append-only).
      final localBytes = Uint8List.fromList(utf8.encode(localContent));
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

      _privacyLocked = ctx.vault.privacy.getPrivacy(latestRec.fileId).isPrivate;
      _pendingPrivacyDowngrade = false;
      await workspace.fileWorkspace.refreshAll();
      workspace.fileWorkspace.showToast('已采用外部版本，当前编辑已保存到历史版本。');
      _bumpUi();
      return MarkdownConflictResolutionResult(
        resolved: true,
        nextContent: externalText,
        contentSha256: externalSha,
        mtimeMs: mtimeMs,
      );
    } catch (error) {
      workspace.showBanner('采用外部版本失败：$error', isError: true);
      return const MarkdownConflictResolutionResult(resolved: false);
    }
  }

  void _handleLinkTap(BfmParsedLink link) {
    final ctx = fileOpenerContext;
    if (!ctx.vault.isOpen) {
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
      workspace.showBanner('未找到链接目标：$raw', isError: true);
    }
  }

  Future<void> _attachFile(BlinkMarkdownEditorActions actions) async {
    if (isReadOnly) {
      return;
    }
    final ctx = fileOpenerContext;
    if (!ctx.vault.isOpen) {
      return;
    }
    final picked = await workspace.filePicker.pickFileToOpen(title: '添加附件');
    if (picked == null || picked.trim().isEmpty || !isMounted()) {
      return;
    }
    try {
      final saved = await ctx.vault.repository.saveAttachmentFromFile(
        sourceFile: File(picked),
        sourceNoteOsRelPath: ctx.file.osRelPath,
      );
      await workspace.fileWorkspace.refreshAll();
      if (!actions.isComposing) {
        actions.insertSnippet(saved.embedMarkdown);
        await actions.saveNow();
      }
      workspace.showBanner('已添加附件并插入引用。');
    } catch (error) {
      workspace.showBanner('添加附件失败：$error', isError: true);
    }
  }

  Future<void> _togglePrivacy(BlinkMarkdownEditorActions actions) async {
    if (isReadOnly || actions.isComposing) {
      return;
    }
    final prevMd = actions.currentMarkdown;
    final currentlyPrivate = _isCurrentlyPrivate(prevMd);
    if (currentlyPrivate) {
      final fileCtx = fileOpenerContext;
      if (fileCtx.vault.isOpen &&
          fileCtx.vault.privacy.isPathInPrivateFolder(fileCtx.file.osRelPath)) {
        workspace.showBanner(
          '该文件位于私密文件夹内，无法取消私密；请移出私密文件夹或取消上级文件夹的私密标记。',
          isError: true,
        );
        return;
      }
      final prevPrivacyLocked = _privacyLocked;
      final prevPendingDowngrade = _pendingPrivacyDowngrade;
      final prevDirty = actions.isDirty;
      final cleanedMd = _bfm.stripPrivateTokens(prevMd);
      if (cleanedMd != prevMd) {
        actions.replaceContentPreservingMode(cleanedMd, markDirty: true);
      } else {
        actions.setDirtyState(true);
      }
      _privacyLocked = false;
      _pendingPrivacyDowngrade = true;
      _bumpUi();

      final saved = await actions.saveNow();
      if (!isMounted()) {
        return;
      }
      if (saved) {
        workspace.showBanner('已取消私密，恢复为常规笔记。');
      } else {
        if (actions.currentMarkdown == cleanedMd && cleanedMd != prevMd) {
          actions.replaceContentPreservingMode(prevMd, markDirty: prevDirty);
        } else {
          actions.setDirtyState(prevDirty);
        }
        _privacyLocked = prevPrivacyLocked;
        _pendingPrivacyDowngrade = prevPendingDowngrade;
        _bumpUi();
      }
    } else {
      final prevPrivacyLocked = _privacyLocked;
      final prevPendingDowngrade = _pendingPrivacyDowngrade;
      final prevDirty = actions.isDirty;
      _privacyLocked = true;
      _pendingPrivacyDowngrade = false;
      actions.setDirtyState(true);
      _bumpUi();

      final saved = await actions.saveNow();
      if (!isMounted()) {
        return;
      }
      if (saved) {
        workspace.showBanner('已设为私密，仅存本机。');
      } else {
        _privacyLocked = prevPrivacyLocked;
        _pendingPrivacyDowngrade = prevPendingDowngrade;
        actions.setDirtyState(prevDirty);
        _bumpUi();
      }
    }
  }

  Future<void> _softDeleteActiveNote(BlinkMarkdownEditorActions actions) async {
    final ctx = fileOpenerContext;
    actions.cancelPendingTimers();
    actions.setDirtyState(false);
    await ctx.onMoveToTrash(ctx.file.osRelPath);
    if (isMobile) {
      onBack?.call();
    }
  }

  void _openHistoryForActiveFile(FileOpenerContext fileCtx) {
    if (fileCtx.onOpenHistory != null) {
      fileCtx.onOpenHistory!(fileCtx.file);
      return;
    }
    unawaited(
      showBlinkFileHistoryDialog(
        context: getContext(),
        workspace: workspace,
        file: fileCtx.file,
      ),
    );
  }

  @override
  Widget buildErrorActions(
    BuildContext context,
    BlinkMarkdownEditorActions actions,
  ) {
    final fileCtx = fileOpenerContext;
    return FilledButton.icon(
      onPressed: () =>
          unawaited(fileCtx.onOpenWithDefaultApp(fileCtx.file.osRelPath)),
      icon: const Icon(Icons.open_in_new_rounded, size: 16),
      label: const Text('用系统默认程序打开'),
    );
  }

  @override
  double desktopToolbarExtraControlsWidth({required bool compact}) =>
      (compact ? 34.0 : 64.0) + 40.0;

  @override
  List<Widget> buildDesktopToolbarExtraControls(
    BuildContext context,
    BlinkColorTokens tokens, {
    required bool compact,
    required BlinkMarkdownEditorActions actions,
  }) {
    final isPrivate = _isCurrentlyPrivate(actions.currentMarkdown);
    return <Widget>[
      Tooltip(
        message: isPrivate ? '点击取消私密（当前仅存本机）' : '设为私密',
        child: InkWell(
          key: const Key('note_editor_private_toggle'),
          borderRadius: BorderRadius.circular(999),
          onTap: () => unawaited(_togglePrivacy(actions)),
          child: Container(
            constraints: compact
                ? const BoxConstraints(minWidth: 28, minHeight: 28)
                : null,
            padding: compact
                ? const EdgeInsets.all(5)
                : const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: isPrivate ? tokens.privacySubtle : Colors.transparent,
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
                  isPrivate ? Icons.lock_rounded : Icons.lock_open_rounded,
                  size: 14,
                  color: isPrivate
                      ? tokens.privacyPrivate
                      : tokens.textSecondary,
                ),
                if (!compact) ...<Widget>[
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
        onPressed: workspace.hasOpenVault
            ? () => unawaited(_attachFile(actions))
            : null,
        icon: Icon(
          Icons.attach_file_rounded,
          size: 17,
          color: tokens.textSecondary,
        ),
      ),
      const SizedBox(width: 4),
    ];
  }

  @override
  Widget buildDesktopMoreMenuButton(
    BuildContext context,
    BlinkColorTokens tokens, {
    required BlinkMarkdownEditorActions actions,
  }) {
    return PopupMenuButton<String>(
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
        final fileCtx = fileOpenerContext;
        if (action.startsWith('opener:')) {
          fileCtx.onSwitchOpener(action.substring('opener:'.length));
          return;
        }
        if (action == 'open_os') {
          unawaited(fileCtx.onOpenWithDefaultApp(fileCtx.file.osRelPath));
        } else if (action == 'reveal_tree') {
          fileCtx.onRevealInTree(fileCtx.file.osRelPath);
        } else if (action == 'reveal_os') {
          unawaited(fileCtx.onRevealInSystemExplorer(fileCtx.file.osRelPath));
        } else if (action == 'copy_path') {
          unawaited(fileCtx.onCopyPath(fileCtx.file.osRelPath));
        } else if (action == 'history') {
          _openHistoryForActiveFile(fileCtx);
        } else if (action == 'copy') {
          unawaited(actions.copyMarkdown());
        } else if (action == 'delete') {
          unawaited(_softDeleteActiveNote(actions));
        }
      },
      itemBuilder: (context) {
        final fileCtx = fileOpenerContext;
        return <PopupMenuEntry<String>>[
          PopupMenuItem<String>(
            enabled: false,
            height: 28,
            child: Text(
              '打开方式',
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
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
          const PopupMenuItem<String>(value: 'copy_path', child: Text('复制路径')),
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
              style: BlinkTypography.body(tokens, color: tokens.statusErr),
            ),
          ),
        ];
      },
    );
  }

  @override
  Future<void> openMobileMoreSheet(
    BuildContext context,
    BlinkColorTokens tokens, {
    required BlinkMarkdownEditorActions actions,
  }) async {
    final isPrivate = _isCurrentlyPrivate(actions.currentMarkdown);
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
                  unawaited(_togglePrivacy(actions));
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
                  unawaited(_attachFile(actions));
                },
              ),
              ListTile(
                leading: Icon(Icons.copy_outlined, color: tokens.textSecondary),
                title: const Text('复制 Markdown'),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  unawaited(actions.copyMarkdown());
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
                  unawaited(_softDeleteActiveNote(actions));
                },
              ),
            ],
          ),
        );
      },
    );
  }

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
}
