import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_brand_mark.dart';
import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/standalone_editor_controller.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';
import 'package:blink_client/ui/markdown_editor_core.dart';

/// Frameless standalone local-file Markdown editor shell (`DEC-034`, `DEC-035`,
/// `#112`).
///
/// Renders a clean `44px` custom title bar and directly embeds the shared
/// [BlinkMarkdownEditorCore] without any Vault sidebar, explorer, tabs, sync
/// status, or tray chrome.
class StandaloneEditorShell extends StatefulWidget {
  const StandaloneEditorShell({required this.controller, super.key});

  final StandaloneEditorController controller;

  @override
  State<StandaloneEditorShell> createState() => _StandaloneEditorShellState();
}

class _StandaloneEditorShellState extends State<StandaloneEditorShell> {
  @override
  void initState() {
    super.initState();
    widget.controller.onConfirmUnsaved = _showUnsavedChangesDialog;
  }

  @override
  void didUpdateWidget(covariant StandaloneEditorShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller.onConfirmUnsaved == _showUnsavedChangesDialog) {
        oldWidget.controller.onConfirmUnsaved = null;
      }
      widget.controller.onConfirmUnsaved = _showUnsavedChangesDialog;
    }
  }

  @override
  void dispose() {
    if (widget.controller.onConfirmUnsaved == _showUnsavedChangesDialog) {
      widget.controller.onConfirmUnsaved = null;
    }
    super.dispose();
  }

  Future<StandaloneUnsavedAction> _showUnsavedChangesDialog(
    StandaloneUnsavedPromptKind kind,
    String fileName,
  ) async {
    if (!mounted) {
      return StandaloneUnsavedAction.cancel;
    }
    final tokens = BlinkColorTokens.of(context);
    final String message;
    final String saveLabel;
    switch (kind) {
      case StandaloneUnsavedPromptKind.closeWindow:
        message = '“$fileName”有尚未保存的修改。是否在关闭窗口前保存？';
        saveLabel = '保存并关闭';
      case StandaloneUnsavedPromptKind.openAnotherFile:
        message = '“$fileName”有尚未保存的修改。是否先保存再打开其他文件？';
        saveLabel = '保存并继续';
      case StandaloneUnsavedPromptKind.reloadFile:
        message = '“$fileName”有尚未保存的修改。是否先保存再重新加载？';
        saveLabel = '保存并重新加载';
    }

    final result = await showDialog<StandaloneUnsavedAction>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) {
        return AlertDialog(
          key: const Key('standalone_unsaved_dialog'),
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          title: Text('有未保存的更改', style: BlinkTypography.sectionHeading(tokens)),
          content: Text(
            message,
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          ),
          actions: <Widget>[
            TextButton(
              key: const Key('standalone_unsaved_cancel'),
              onPressed: () =>
                  Navigator.of(dialogContext)
                      .pop(StandaloneUnsavedAction.cancel),
              child: const Text('取消'),
            ),
            OutlinedButton(
              key: const Key('standalone_unsaved_discard'),
              onPressed: () =>
                  Navigator.of(dialogContext)
                      .pop(StandaloneUnsavedAction.discard),
              child: const Text('不保存'),
            ),
            FilledButton(
              key: const Key('standalone_unsaved_save'),
              onPressed: () =>
                  Navigator.of(dialogContext).pop(StandaloneUnsavedAction.save),
              child: Text(saveLabel),
            ),
          ],
        );
      },
    );
    return result ?? StandaloneUnsavedAction.cancel;
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final tokens = BlinkColorTokens.of(context);
        return CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            const SingleActivator(LogicalKeyboardKey.keyS, control: true): () =>
                unawaited(controller.save(showFeedback: true)),
            const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () =>
                unawaited(controller.save(showFeedback: true)),
            const SingleActivator(
              LogicalKeyboardKey.keyS,
              control: true,
              shift: true,
            ): () =>
                unawaited(controller.saveAs()),
            const SingleActivator(
              LogicalKeyboardKey.keyS,
              meta: true,
              shift: true,
            ): () =>
                unawaited(controller.saveAs()),
            const SingleActivator(LogicalKeyboardKey.keyO, control: true): () =>
                unawaited(controller.pickAndOpenFile()),
            const SingleActivator(LogicalKeyboardKey.keyO, meta: true): () =>
                unawaited(controller.pickAndOpenFile()),
            const SingleActivator(LogicalKeyboardKey.slash, control: true): () {
              if (controller.documentState == StandaloneDocumentState.ready) {
                controller.toggleEditorMode();
              }
            },
            const SingleActivator(LogicalKeyboardKey.slash, meta: true): () {
              if (controller.documentState == StandaloneDocumentState.ready) {
                controller.toggleEditorMode();
              }
            },
          },
          child: Focus(
            autofocus: true,
            child: Scaffold(
              key: const Key('standalone_editor_shell'),
              backgroundColor: tokens.canvas,
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _buildTitleBar(context, tokens),
                  if (controller.bannerMessage != null)
                    _buildBannerBar(tokens, controller),
                  Expanded(child: _buildBody(context, tokens)),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildTitleBar(BuildContext context, BlinkColorTokens tokens) {
    final controller = widget.controller;
    final leadingMacInset = controller.usesLeadingSystemWindowControls
        ? 76.0
        : 12.0;
    final hasDocument =
        controller.documentState == StandaloneDocumentState.ready;
    final hasFilePath =
        controller.filePath != null && controller.filePath!.isNotEmpty;
    final tooltipPath =
        controller.filePath ??
        controller.errorDetailPath ??
        controller.displayFileName;

    return Container(
      key: const Key('standalone_title_bar'),
      height: kBlinkWindowChromeHeaderHeight,
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: BlinkWindowDragArea(
              child: Padding(
                padding: EdgeInsets.only(left: leadingMacInset, right: 8),
                child: Row(
                  children: <Widget>[
                    const IgnorePointer(child: BlinkBrandMark(size: 20)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Tooltip(
                          message: tooltipPath,
                          waitDuration: const Duration(milliseconds: 400),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Flexible(
                                child: IgnorePointer(
                                  child: Text(
                                    controller.displayFileName,
                                    key: const Key('standalone_title_filename'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: BlinkTypography.controlLabel(tokens)
                                        .copyWith(fontWeight: FontWeight.w600),
                                  ),
                                ),
                              ),
                              if (controller.isDirty) ...<Widget>[
                                const SizedBox(width: 6),
                                IgnorePointer(
                                  child: Text(
                                    '●',
                                    key: const Key('standalone_dirty_dot'),
                                    style: BlinkTypography.metaLabel(
                                      tokens,
                                      color: tokens.statusWarn,
                                    ).copyWith(fontSize: 10),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (hasDocument)
                      Tooltip(
                        message: '保存 (Ctrl+S)',
                        child: TextButton.icon(
                          key: const Key('standalone_save_button'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: const Size(0, 28),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            foregroundColor: controller.isDirty
                                ? tokens.accentPrimary
                                : tokens.textSecondary,
                            backgroundColor: controller.isDirty
                                ? tokens.accentSubtle
                                : Colors.transparent,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                          onPressed: () =>
                              unawaited(controller.save(showFeedback: true)),
                          icon: Icon(
                            Icons.save_outlined,
                            size: 15,
                            color: controller.isDirty
                                ? tokens.accentPrimary
                                : tokens.textSecondary,
                          ),
                          label: const Text('保存'),
                        ),
                      ),
                    const SizedBox(width: 4),
                    _buildMoreMenu(
                      tokens,
                      hasDocument: hasDocument,
                      hasFilePath: hasFilePath,
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (controller.showTrailingWindowCaptionButtons)
            BlinkWindowCaptionButtons(
              isMaximized: controller.isWindowMaximized,
              onMinimize: () => unawaited(controller.minimizeWindow()),
              onToggleMaximize: () =>
                  unawaited(controller.toggleMaximizeWindow()),
              onClose: () => unawaited(controller.requestCloseWindow()),
            ),
        ],
      ),
    );
  }

  Widget _buildMoreMenu(
    BlinkColorTokens tokens, {
    required bool hasDocument,
    required bool hasFilePath,
  }) {
    final controller = widget.controller;
    final currentSurface = controller.surfaceMode;

    PopupMenuItem<String> themeChoiceItem(
      String value,
      String label,
      DesktopSurfacePreference? pref,
    ) {
      final selected = currentSurface == pref;
      return PopupMenuItem<String>(
        key: Key('standalone_menu_$value'),
        value: value,
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 18,
              child: selected
                  ? Icon(
                      Icons.check_rounded,
                      size: 15,
                      color: tokens.accentPrimary,
                    )
                  : null,
            ),
            const SizedBox(width: 6),
            Text(label),
          ],
        ),
      );
    }

    return PopupMenuButton<String>(
      key: const Key('standalone_more_menu_button'),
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
        size: 18,
        color: tokens.textSecondary,
      ),
      onSelected: (action) {
        switch (action) {
          case 'open':
            unawaited(controller.pickAndOpenFile());
          case 'new':
            unawaited(controller.createNewDocument());
          case 'save':
            unawaited(controller.save(showFeedback: true));
          case 'save_as':
            unawaited(controller.saveAs());
          case 'reload':
            unawaited(controller.reloadFromDisk());
          case 'auto_save':
            controller.setAutoSave(!controller.autoSave);
          case 'theme_system':
            controller.setSurfaceMode(null);
          case 'theme_day':
            controller.setSurfaceMode(DesktopSurfacePreference.day);
          case 'theme_sepia':
            controller.setSurfaceMode(DesktopSurfacePreference.sepia);
          case 'theme_dark':
            controller.setSurfaceMode(DesktopSurfacePreference.dark);
          case 'reveal':
            unawaited(controller.revealInExplorer());
          case 'copy_path':
            unawaited(controller.copyPath());
          case 'copy_markdown':
            unawaited(controller.copyMarkdown());
        }
      },
      itemBuilder: (context) => <PopupMenuEntry<String>>[
        const PopupMenuItem<String>(
          key: Key('standalone_menu_open'),
          value: 'open',
          child: Text('打开文件…  (Ctrl+O)'),
        ),
        const PopupMenuItem<String>(
          key: Key('standalone_menu_new'),
          value: 'new',
          child: Text('新建文档'),
        ),
        PopupMenuItem<String>(
          key: const Key('standalone_menu_save'),
          value: 'save',
          enabled: hasDocument,
          child: const Text('保存  (Ctrl+S)'),
        ),
        PopupMenuItem<String>(
          key: const Key('standalone_menu_save_as'),
          value: 'save_as',
          enabled: hasDocument,
          child: const Text('另存为…  (Ctrl+Shift+S)'),
        ),
        PopupMenuItem<String>(
          key: const Key('standalone_menu_reload'),
          value: 'reload',
          enabled: hasFilePath || controller.errorDetailPath != null,
          child: const Text('重新加载'),
        ),
        const PopupMenuDivider(),
        PopupMenuItem<String>(
          key: const Key('standalone_menu_auto_save'),
          value: 'auto_save',
          child: Row(
            children: <Widget>[
              SizedBox(
                width: 18,
                child: controller.autoSave
                    ? Icon(
                        Icons.check_rounded,
                        size: 15,
                        color: tokens.accentPrimary,
                      )
                    : null,
              ),
              const SizedBox(width: 6),
              const Text('自动保存'),
            ],
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem<String>(
          enabled: false,
          height: 26,
          child: Text(
            '界面外观',
            style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
          ),
        ),
        themeChoiceItem('theme_system', '跟随系统', null),
        themeChoiceItem(
          'theme_day',
          DesktopSurfacePreference.day.label,
          DesktopSurfacePreference.day,
        ),
        themeChoiceItem(
          'theme_sepia',
          DesktopSurfacePreference.sepia.label,
          DesktopSurfacePreference.sepia,
        ),
        themeChoiceItem(
          'theme_dark',
          DesktopSurfacePreference.dark.label,
          DesktopSurfacePreference.dark,
        ),
        const PopupMenuDivider(),
        PopupMenuItem<String>(
          key: const Key('standalone_menu_reveal'),
          value: 'reveal',
          enabled: hasFilePath,
          child: const Text('在系统资源管理器中显示'),
        ),
        PopupMenuItem<String>(
          key: const Key('standalone_menu_copy_path'),
          value: 'copy_path',
          enabled: hasFilePath,
          child: const Text('复制路径'),
        ),
        PopupMenuItem<String>(
          key: const Key('standalone_menu_copy_markdown'),
          value: 'copy_markdown',
          enabled: hasDocument,
          child: const Text('复制 Markdown'),
        ),
      ],
    );
  }

  Widget _buildBannerBar(
    BlinkColorTokens tokens,
    StandaloneEditorController controller,
  ) {
    final isErr = controller.bannerIsError;
    return Container(
      key: const Key('standalone_banner'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      decoration: BoxDecoration(
        color: isErr ? tokens.statusErrSubtle : tokens.sidebar,
        border: Border(
          bottom: BorderSide(color: tokens.borderHairline, width: 1),
        ),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            isErr ? Icons.error_outline_rounded : Icons.info_outline_rounded,
            size: 15,
            color: isErr ? tokens.statusErr : tokens.accentPrimary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              controller.bannerMessage!,
              style: BlinkTypography.metaLabel(
                tokens,
                color: isErr ? tokens.statusErr : tokens.textSecondary,
              ),
            ),
          ),
          IconButton(
            tooltip: '关闭提示',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            onPressed: controller.dismissBanner,
            icon: Icon(
              Icons.close_rounded,
              size: 14,
              color: tokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context, BlinkColorTokens tokens) {
    final controller = widget.controller;
    switch (controller.documentState) {
      case StandaloneDocumentState.empty:
        return Center(
          key: const Key('standalone_empty_state'),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const BlinkBrandMark(size: 40),
                  const SizedBox(height: 16),
                  Text(
                    '独立 Markdown 编辑器',
                    style: BlinkTypography.sectionHeading(tokens),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '支持直接打开和编辑本地 .md / .markdown 文件，无需打开或修改笔记库。',
                    textAlign: TextAlign.center,
                    style: BlinkTypography.body(
                      tokens,
                      color: tokens.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: <Widget>[
                      FilledButton.icon(
                        key: const Key('standalone_empty_open_button'),
                        onPressed: () =>
                            unawaited(controller.pickAndOpenFile()),
                        icon: const Icon(Icons.folder_open_rounded, size: 16),
                        label: const Text('打开文件…'),
                      ),
                      OutlinedButton.icon(
                        key: const Key('standalone_empty_new_button'),
                        onPressed: () =>
                            unawaited(controller.createNewDocument()),
                        icon: const Icon(Icons.note_add_outlined, size: 16),
                        label: const Text('新建文档'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Text(
                    '快捷键：Ctrl+O 打开 · Ctrl+S 保存 · Ctrl+/ 切换所见即所得与源代码',
                    textAlign: TextAlign.center,
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textMuted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

      case StandaloneDocumentState.error:
        return Center(
          key: const Key('standalone_error_state'),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    Icons.error_outline_rounded,
                    size: 38,
                    color: tokens.statusWarn,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    controller.errorMessage ?? '无法打开该文件。',
                    textAlign: TextAlign.center,
                    style: BlinkTypography.body(
                      tokens,
                      color: tokens.textPrimary,
                    ),
                  ),
                  if (controller.errorDetailPath != null) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      controller.errorDetailPath!,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.textMuted,
                      ),
                    ),
                  ],
                  const SizedBox(height: 18),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: <Widget>[
                      FilledButton.icon(
                        key: const Key('standalone_error_open_button'),
                        onPressed: () =>
                            unawaited(controller.pickAndOpenFile()),
                        icon: const Icon(Icons.folder_open_rounded, size: 16),
                        label: const Text('打开其他文件…'),
                      ),
                      if (controller.errorDetailPath != null)
                        OutlinedButton.icon(
                          key: const Key('standalone_error_reload_button'),
                          onPressed: () =>
                              unawaited(controller.reloadFromDisk(force: true)),
                          icon: const Icon(Icons.refresh_rounded, size: 16),
                          label: const Text('重试'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );

      case StandaloneDocumentState.ready:
        return BlinkMarkdownEditorCore(
          adapter: controller.adapter,
          controller: controller.editorCoreController,
        );
    }
  }
}
