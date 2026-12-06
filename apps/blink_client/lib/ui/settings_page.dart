import 'dart:async';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_brand_mark.dart';
import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/external_changes_controller.dart';
import 'package:blink_client/application/migration_controller.dart';
import 'package:blink_client/application/vault_agents_doc_generator.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';
import 'package:blink_client/ui/files_page.dart';
import 'package:blink_client/ui/migration_page.dart';
import 'package:blink_client/ui/sync_conflict_dialog.dart';
import 'package:blink_client/ui/sync_settings_section.dart';
import 'package:blink_client/ui/sync_status_capsule.dart';
import 'package:blink_client/ui/vault_rules_settings_section.dart';
import 'package:blink_client/ui/vault_switcher_dialog.dart';

/// Opens `#71` [BlinkMigrationPage] inside a responsive modal dialog wired to
/// [BlinkWorkspaceController]'s pause/close and format-reload lifecycle hooks
/// (`docs/design/file-vault.md` §10).
Future<void> showBlinkMigrationDialog({
  required BuildContext context,
  required BlinkWorkspaceController workspace,
  VoidCallback? onCompleted,
}) async {
  final vaultDir = workspace.effectiveVaultDir;
  final deviceId =
      workspace.fileVault?.deviceId ??
      workspace.vault?.localDeviceId ??
      generateUuidV7();
  final deviceName =
      workspace.fileVault?.deviceName ?? workspace.vault?.localDeviceName;
  var formatFlipped = false;

  final controller = BlinkMigrationController(
    vaultDir: vaultDir,
    expectedChannel: workspace.expectedChannel,
    localDeviceId: deviceId,
    localDeviceName: deviceName,
    folders: workspace.lifecycle.settings.fileVaultFolders,
    onPauseVaultWork: () async {
      await workspace.flushAndCloseForShutdown();
    },
    onVaultFormatChanged: (_) async {
      formatFlipped = true;
    },
    onResumeVaultWork: () async {
      final reopened = await workspace.reopenEffectiveVault();
      if (reopened && formatFlipped) {
        workspace.showBanner(
          workspace.isFileNativeMode
              ? '已完成格式升级并重新加载为文件即正本数据文件夹。'
              : '已完成格式回滚并重新加载原数据文件夹。',
        );
      }
    },
  );

  try {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        final tokens = BlinkColorTokens.of(dialogContext);
        final viewport = MediaQuery.sizeOf(dialogContext);
        final maxWidth = viewport.width >= 900 ? 840.0 : viewport.width - 24;
        final maxHeight = viewport.height * 0.88;
        return Dialog(
          key: const Key('migration_page_dialog'),
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 20,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          child: SizedBox(
            width: maxWidth,
            height: maxHeight,
            child: BlinkMigrationPage(
              controller: controller,
              onClose: () => Navigator.of(dialogContext).pop(),
            ),
          ),
        );
      },
    );
  } finally {
    controller.dispose();
    onCompleted?.call();
  }
}

/// Feishu-style Pane 2 category sidebar for Settings (`设置`).
class BlinkSettingsSidebar extends StatelessWidget {
  const BlinkSettingsSidebar({
    required this.workspace,
    this.isDrawer = false,
    this.onItemSelected,
    this.onCollapse,
    super.key,
  });

  final BlinkWorkspaceController workspace;
  final bool isDrawer;
  final VoidCallback? onItemSelected;
  final VoidCallback? onCollapse;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[workspace, workspace.sync]),
      builder: (context, _) {
        final active = workspace.selectedSettingsCategory;
        final sync = workspace.sync;
        final showSyncDot =
            sync.isConfigured ||
            sync.isHostRunning ||
            BlinkSyncStatusCapsule.shouldShowGlobalBanner(sync.uiStatus);

        Widget categoryRow({
          required Key itemKey,
          required SettingsCategory category,
          required IconData icon,
          required String label,
          Widget? trailing,
        }) {
          final selected = active == category;
          final fg = selected ? tokens.accentPrimary : tokens.textPrimary;
          return Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: InkWell(
              key: itemKey,
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                workspace.selectSettingsCategory(category);
                onItemSelected?.call();
              },
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: selected ? tokens.accentSubtle : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      icon,
                      size: 17,
                      color: selected
                          ? tokens.accentPrimary
                          : tokens.textSecondary,
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BlinkTypography.controlLabel(tokens)
                            .copyWith(color: fg),
                      ),
                    ),
                    ?trailing,
                  ],
                ),
              ),
            ),
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            BlinkWindowDragArea(
              enabled: !isDrawer,
              child: Container(
                height: kBlinkWindowChromeHeaderHeight,
                padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: IgnorePointer(
                        child: Text(
                          '设置',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: BlinkTypography.sectionHeading(tokens),
                        ),
                      ),
                    ),
                    if (!isDrawer && onCollapse != null)
                      IconButton(
                        key: const Key('settings_sidebar_collapse_button'),
                        tooltip: '收起侧边栏',
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 32,
                        ),
                        onPressed: onCollapse,
                        icon: Icon(
                          Icons.keyboard_double_arrow_left_rounded,
                          size: 18,
                          color: tokens.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Divider(height: 1, color: tokens.borderHairline),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 14),
                children: <Widget>[
                  categoryRow(
                    itemKey: const Key('settings_cat_general'),
                    category: SettingsCategory.general,
                    icon: Icons.tune_rounded,
                    label: '常规与外观',
                  ),
                  categoryRow(
                    itemKey: const Key('settings_cat_files_and_folders'),
                    category: SettingsCategory.filesAndFolders,
                    icon: Icons.folder_copy_outlined,
                    label: '文件与文件夹',
                  ),
                  categoryRow(
                    itemKey: const Key('settings_cat_storage'),
                    category: SettingsCategory.storage,
                    icon: Icons.folder_outlined,
                    label: '存储与备份',
                  ),
                  categoryRow(
                    itemKey: const Key('settings_cat_sync'),
                    category: SettingsCategory.sync,
                    icon: Icons.sync_rounded,
                    label: '多端同步',
                    trailing: showSyncDot
                        ? Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: BlinkSyncStatusCapsule.statusDotColor(
                                sync,
                                tokens,
                              ),
                              shape: BoxShape.circle,
                            ),
                          )
                        : null,
                  ),
                  categoryRow(
                    itemKey: const Key('settings_cat_about'),
                    category: SettingsCategory.about,
                    icon: Icons.info_outline_rounded,
                    label: '关于 BLINK',
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Feishu-style categorized Settings view (`docs/ui.md`):
/// - Desktop / Tablet (`!isMobile`): renders ONLY the currently selected
///   [BlinkWorkspaceController.selectedSettingsCategory] inside a focused
///   max-width `720px` panel.
/// - Mobile (`isMobile`): renders a crisp 2-level list (`常规与外观`, `存储与备份`,
///   `多端同步`, `附件管理`, `关于 BLINK`) that pushes clean single-category sub-pages.
class BlinkSettingsPage extends StatefulWidget {
  const BlinkSettingsPage({
    required this.workspace,
    this.isMobile = false,
    this.isMobilePlatform,
    this.showCompactCategorySwitcher = false,
    this.onOpenDrawer,
    this.onExpandSidebar,
    this.showExpandSidebarButton = false,
    this.initialMobileCategoryToOpen,
    this.initialMobileCategoryNonce = 0,
    this.onMobileCategoryOpened,
    super.key,
  });

  final BlinkWorkspaceController workspace;

  /// Enables 2-level mobile drill-down navigation (`<600px`).
  final bool isMobile;

  /// Optional override for platform-specific desktop vs mobile guards
  /// (defaults to `Platform.isAndroid || Platform.isIOS`).
  final bool? isMobilePlatform;

  /// Renders compact 1-click category switcher pills in the header for
  /// `600–959px` narrow desktop/tablet viewports when the sidebar is collapsed.
  final bool showCompactCategorySwitcher;

  final VoidCallback? onOpenDrawer;
  final VoidCallback? onExpandSidebar;
  final bool showExpandSidebarButton;

  /// Optional one-shot category to automatically push when [isMobile] is true
  /// (used for direct deep-links such as "管理数据文件夹" -> `存储与备份`).
  final SettingsCategory? initialMobileCategoryToOpen;

  /// Monotonic counter differentiating repeated deep-links to the same
  /// [initialMobileCategoryToOpen].
  final int initialMobileCategoryNonce;

  /// Callback fired when [initialMobileCategoryToOpen] has been consumed.
  final VoidCallback? onMobileCategoryOpened;

  @override
  State<BlinkSettingsPage> createState() => _BlinkSettingsPageState();
}

enum _SurfaceChoice { system, day, sepia, dark }

class _BlinkSettingsPageState extends State<BlinkSettingsPage> {
  final TextEditingController _vaultPathController = TextEditingController();
  int _lastVaultSwitchEpoch = 0;

  @override
  void initState() {
    super.initState();
    _lastVaultSwitchEpoch = widget.workspace.vaultSwitchEpoch;
    _vaultPathController.text = widget.workspace.effectiveVaultDir.path;
    widget.workspace.addListener(_onWorkspaceChanged);
    _maybeHandleInitialMobileCategory();
  }

  void _onWorkspaceChanged() {
    final currentEpoch = widget.workspace.vaultSwitchEpoch;
    if (currentEpoch != _lastVaultSwitchEpoch) {
      _lastVaultSwitchEpoch = currentEpoch;
      _vaultPathController.text = widget.workspace.effectiveVaultDir.path;
    }
  }

  void _maybeHandleInitialMobileCategory() {
    if (!widget.isMobile) {
      return;
    }
    final target = widget.initialMobileCategoryToOpen;
    if (target == null) {
      return;
    }
    widget.onMobileCategoryOpened?.call();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.isMobile) {
        _openMobileCategory(context, target);
      }
    });
  }

  @override
  void didUpdateWidget(covariant BlinkSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.workspace, widget.workspace)) {
      oldWidget.workspace.removeListener(_onWorkspaceChanged);
      _lastVaultSwitchEpoch = widget.workspace.vaultSwitchEpoch;
      _vaultPathController.text = widget.workspace.effectiveVaultDir.path;
      widget.workspace.addListener(_onWorkspaceChanged);
    }
    if (widget.initialMobileCategoryToOpen != null &&
        (widget.initialMobileCategoryToOpen !=
                oldWidget.initialMobileCategoryToOpen ||
            widget.initialMobileCategoryNonce !=
                oldWidget.initialMobileCategoryNonce)) {
      _maybeHandleInitialMobileCategory();
    }
  }

  @override
  void dispose() {
    widget.workspace.removeListener(_onWorkspaceChanged);
    _vaultPathController.dispose();
    super.dispose();
  }

  bool get _isMobilePlatform =>
      widget.isMobilePlatform ?? (Platform.isAndroid || Platform.isIOS);

  MaterialPageRoute<void> _buildMobileCategoryRoute(SettingsCategory category) {
    return MaterialPageRoute<void>(
      builder: (routeContext) => _MobileSettingsDetailScaffold(
        title: _categoryTitle(category),
        child: _SettingsCategoryDetailBody(
          workspace: widget.workspace,
          category: category,
          isMobilePlatform: _isMobilePlatform,
          isCompactWidth: true,
          vaultPathController: _vaultPathController,
          onOpenFilesAndFoldersSettings: () {
            widget.workspace.selectSettingsCategory(
              SettingsCategory.filesAndFolders,
            );
            Navigator.of(routeContext).pushReplacement<void, void>(
              _buildMobileCategoryRoute(SettingsCategory.filesAndFolders),
            );
          },
        ),
      ),
    );
  }

  void _openMobileCategory(BuildContext context, SettingsCategory category) {
    widget.workspace.selectSettingsCategory(category);
    Navigator.of(context).push<void>(_buildMobileCategoryRoute(category));
  }

  void _openMobileFiles(BuildContext context) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (pageContext) {
          final tokens = BlinkColorTokens.of(pageContext);
          return Scaffold(
            backgroundColor: tokens.canvas,
            body: SafeArea(
              child: BlinkFilesPage(
                workspace: widget.workspace,
                isMobile: true,
                onBack: () => Navigator.of(pageContext).pop(),
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final isCompactWidth = MediaQuery.sizeOf(context).width < 600;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        widget.workspace,
        widget.workspace.lifecycle,
        widget.workspace.sync,
      ]),
      builder: (context, _) {
        if (widget.isMobile) {
          return _buildMobileRoot(context, tokens);
        }

        final category = widget.workspace.selectedSettingsCategory;
        final trailingInset = BlinkWindowChromeScope.trailingInsetOf(context);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Container(
              decoration: BoxDecoration(
                color: tokens.canvas,
                border: Border(
                  bottom: BorderSide(color: tokens.borderHairline, width: 1),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  BlinkWindowDragArea(
                    child: Container(
                      height: kBlinkWindowChromeHeaderHeight,
                      padding: EdgeInsets.only(
                        left: 20,
                        right: trailingInset > 0 ? 0 : 20,
                      ),
                      child: Row(
                        children: <Widget>[
                          if (widget.showExpandSidebarButton &&
                              widget.onExpandSidebar != null) ...<Widget>[
                            IconButton(
                              key: const Key('settings_sidebar_expand_button'),
                              tooltip: '展开侧边栏',
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 32,
                                minHeight: 32,
                              ),
                              onPressed: widget.onExpandSidebar,
                              icon: Icon(
                                Icons.view_sidebar_outlined,
                                size: 18,
                                color: tokens.textSecondary,
                              ),
                            ),
                            const SizedBox(width: 6),
                          ] else if (widget.onOpenDrawer != null) ...<Widget>[
                            IconButton(
                              tooltip: '设置菜单',
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 32,
                                minHeight: 32,
                              ),
                              onPressed: widget.onOpenDrawer,
                              icon: Icon(
                                Icons.menu_rounded,
                                size: 19,
                                color: tokens.textSecondary,
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Expanded(
                            child: IgnorePointer(
                              child: Text(
                                _categoryTitle(category),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: BlinkTypography.heroHeading(tokens),
                              ),
                            ),
                          ),
                          if (trailingInset > 0) SizedBox(width: trailingInset),
                        ],
                      ),
                    ),
                  ),
                  if (widget.showCompactCategorySwitcher)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: <Widget>[
                            _compactCategoryPill(
                              tokens,
                              const Key('settings_compact_cat_general'),
                              SettingsCategory.general,
                              '常规与外观',
                            ),
                            const SizedBox(width: 6),
                            _compactCategoryPill(
                              tokens,
                              const Key(
                                'settings_compact_cat_files_and_folders',
                              ),
                              SettingsCategory.filesAndFolders,
                              '文件与文件夹',
                            ),
                            const SizedBox(width: 6),
                            _compactCategoryPill(
                              tokens,
                              const Key('settings_compact_cat_storage'),
                              SettingsCategory.storage,
                              '存储与备份',
                            ),
                            const SizedBox(width: 6),
                            _compactCategoryPill(
                              tokens,
                              const Key('settings_compact_cat_sync'),
                              SettingsCategory.sync,
                              '多端同步',
                            ),
                            const SizedBox(width: 6),
                            _compactCategoryPill(
                              tokens,
                              const Key('settings_compact_cat_about'),
                              SettingsCategory.about,
                              '关于 BLINK',
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: _SettingsCategoryDetailBody(
                workspace: widget.workspace,
                category: category,
                isMobilePlatform: _isMobilePlatform,
                isCompactWidth: isCompactWidth,
                vaultPathController: _vaultPathController,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _compactCategoryPill(
    BlinkColorTokens tokens,
    Key pillKey,
    SettingsCategory category,
    String label,
  ) {
    final selected = widget.workspace.selectedSettingsCategory == category;
    return ChoiceChip(
      key: pillKey,
      label: Text(label),
      selected: selected,
      showCheckmark: false,
      backgroundColor: tokens.canvas,
      selectedColor: tokens.accentSubtle,
      side: BorderSide(
        color: selected ? tokens.accentPrimary : tokens.borderHairline,
      ),
      labelStyle: BlinkTypography.metaLabel(
        tokens,
        color: selected ? tokens.accentPrimary : tokens.textSecondary,
      ),
      onSelected: (_) => widget.workspace.selectSettingsCategory(category),
    );
  }

  Widget _buildMobileRoot(BuildContext context, BlinkColorTokens tokens) {
    final lifecycle = widget.workspace.lifecycle;
    final settings = lifecycle.settings;
    final sync = widget.workspace.sync;
    final themeLabel = switch (settings.surfaceMode) {
      null => '跟随系统',
      DesktopSurfacePreference.day => '日间',
      DesktopSurfacePreference.sepia => '暖纸',
      DesktopSurfacePreference.dark => '夜间',
    };
    final editorLabel = widget.workspace.defaultNoteEditorMode.label;
    final syncLabel = BlinkSyncStatusCapsule.shortStatusLabel(sync);
    final showSyncDot =
        sync.isConfigured ||
        sync.isHostRunning ||
        BlinkSyncStatusCapsule.shouldShowGlobalBanner(sync.uiStatus);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          decoration: BoxDecoration(
            color: tokens.canvas,
            border: Border(
              bottom: BorderSide(color: tokens.borderHairline, width: 1),
            ),
          ),
          alignment: Alignment.centerLeft,
          child: Text('设置', style: BlinkTypography.heroHeading(tokens)),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(14),
            children: <Widget>[
              Material(
                color: tokens.canvas,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: tokens.borderHairline, width: 1),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: <Widget>[
                    _MobileSettingsRow(
                      itemKey: const Key('mobile_settings_general'),
                      icon: Icons.tune_rounded,
                      title: '常规与外观',
                      subtitle: '$themeLabel · $editorLabel',
                      onTap: () => _openMobileCategory(
                        context,
                        SettingsCategory.general,
                      ),
                    ),
                    Divider(height: 1, color: tokens.borderHairline),
                    _MobileSettingsRow(
                      itemKey: const Key('mobile_settings_files_and_folders'),
                      icon: Icons.folder_copy_outlined,
                      title: '文件与文件夹',
                      subtitle:
                          '小记：${settings.blinksFolder} · 笔记：${settings.defaultNotesFolder}',
                      onTap: () => _openMobileCategory(
                        context,
                        SettingsCategory.filesAndFolders,
                      ),
                    ),
                    Divider(height: 1, color: tokens.borderHairline),
                    _MobileSettingsRow(
                      itemKey: const Key('mobile_settings_storage'),
                      icon: Icons.folder_outlined,
                      title: '存储与备份',
                      subtitle: widget.workspace.registeredVaults.length > 1
                          ? '${widget.workspace.activeVaultDisplayName} · 共 ${widget.workspace.registeredVaults.length} 个数据文件夹'
                          : '${widget.workspace.totalMemoCount} 条小记 · ${widget.workspace.totalNoteCount} 篇笔记',
                      onTap: () => _openMobileCategory(
                        context,
                        SettingsCategory.storage,
                      ),
                    ),
                    Divider(height: 1, color: tokens.borderHairline),
                    _MobileSettingsRow(
                      itemKey: const Key('mobile_settings_sync'),
                      icon: Icons.sync_rounded,
                      title: '多端同步',
                      subtitle: syncLabel,
                      statusDotColor: showSyncDot
                          ? BlinkSyncStatusCapsule.statusDotColor(sync, tokens)
                          : null,
                      onTap: () =>
                          _openMobileCategory(context, SettingsCategory.sync),
                    ),
                    Divider(height: 1, color: tokens.borderHairline),
                    _MobileSettingsRow(
                      itemKey: const Key('mobile_settings_files'),
                      icon: Icons.perm_media_outlined,
                      title: '附件管理',
                      subtitle: '共 ${widget.workspace.blobs.length} 个附件',
                      onTap: () => _openMobileFiles(context),
                    ),
                    Divider(height: 1, color: tokens.borderHairline),
                    _MobileSettingsRow(
                      itemKey: const Key('mobile_settings_about'),
                      icon: Icons.info_outline_rounded,
                      title: '关于 BLINK',
                      subtitle: 'v${lifecycle.buildInfo.version}',
                      onTap: () =>
                          _openMobileCategory(context, SettingsCategory.about),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  static String _categoryTitle(SettingsCategory category) {
    switch (category) {
      case SettingsCategory.general:
        return '常规与外观';
      case SettingsCategory.filesAndFolders:
        return '文件与文件夹';
      case SettingsCategory.storage:
        return '存储与备份';
      case SettingsCategory.sync:
        return '多端同步';
      case SettingsCategory.about:
        return '关于 BLINK';
    }
  }
}

class _MobileSettingsRow extends StatelessWidget {
  const _MobileSettingsRow({
    required this.itemKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.statusDotColor,
  });

  final Key itemKey;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final Color? statusDotColor;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return InkWell(
      key: itemKey,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        child: Row(
          children: <Widget>[
            Icon(icon, size: 20, color: tokens.textSecondary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(title, style: BlinkTypography.controlLabel(tokens)),
                  const SizedBox(height: 2),
                  Row(
                    children: <Widget>[
                      if (statusDotColor != null) ...<Widget>[
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: statusDotColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      Flexible(
                        child: Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: BlinkTypography.metaLabel(tokens),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: tokens.textMuted,
            ),
          ],
        ),
      ),
    );
  }
}

class _MobileSettingsDetailScaffold extends StatelessWidget {
  const _MobileSettingsDetailScaffold({
    required this.title,
    required this.child,
  });

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Scaffold(
      backgroundColor: tokens.canvas,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Container(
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
                    key: const Key('mobile_settings_back_button'),
                    style: TextButton.styleFrom(
                      foregroundColor: tokens.textPrimary,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 36),
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(
                      Icons.arrow_back_ios_new_rounded,
                      size: 15,
                    ),
                    label: const Text('返回'),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.sectionHeading(tokens),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(child: child),
          ],
        ),
      ),
    );
  }
}

class _SettingsCategoryDetailBody extends StatelessWidget {
  const _SettingsCategoryDetailBody({
    required this.workspace,
    required this.category,
    required this.isMobilePlatform,
    required this.isCompactWidth,
    required this.vaultPathController,
    this.onOpenFilesAndFoldersSettings,
  });

  final BlinkWorkspaceController workspace;
  final SettingsCategory category;
  final bool isMobilePlatform;
  final bool isCompactWidth;
  final TextEditingController vaultPathController;
  final VoidCallback? onOpenFilesAndFoldersSettings;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final labelWidth = isCompactWidth ? 104.0 : 128.0;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        workspace,
        workspace.lifecycle,
        workspace.sync,
        workspace.globalTasks,
      ]),
      builder: (context, _) {
        return SingleChildScrollView(
          padding: EdgeInsets.all(isCompactWidth ? 14 : 20),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: switch (category) {
                SettingsCategory.general => _buildGeneralSection(tokens),
                SettingsCategory.filesAndFolders =>
                  _FilesAndFoldersSettingsSection(
                    workspace: workspace,
                    compactPadding: isCompactWidth,
                  ),
                SettingsCategory.storage => _buildStorageSection(
                  context,
                  tokens,
                  labelWidth,
                ),
                SettingsCategory.sync => BlinkSyncSettingsSection(
                  workspace: workspace,
                  isMobilePlatform: isMobilePlatform,
                  compactPadding: isCompactWidth,
                  labelWidth: labelWidth,
                  onOpenFilesAndFoldersSettings:
                      onOpenFilesAndFoldersSettings ??
                      () => workspace.selectSettingsCategory(
                        SettingsCategory.filesAndFolders,
                      ),
                  onOpenConflicts: () {
                    showDialog<void>(
                      context: context,
                      barrierDismissible: true,
                      builder: (_) =>
                          BlinkSyncConflictDialog(sync: workspace.sync),
                    );
                  },
                ),
                SettingsCategory.about => _AboutSection(
                  buildInfo: workspace.lifecycle.buildInfo,
                  dataRootPath: workspace.lifecycle.paths.dataRoot.path,
                  labelWidth: labelWidth,
                  compactPadding: isCompactWidth,
                ),
              },
            ),
          ),
        );
      },
    );
  }

  Widget _buildGeneralSection(BlinkColorTokens tokens) {
    final lifecycle = workspace.lifecycle;
    final settings = lifecycle.settings;
    final currentSurface = switch (settings.surfaceMode) {
      null => _SurfaceChoice.system,
      DesktopSurfacePreference.day => _SurfaceChoice.day,
      DesktopSurfacePreference.sepia => _SurfaceChoice.sepia,
      DesktopSurfacePreference.dark => _SurfaceChoice.dark,
    };

    return _FlatSettingsPanel(
      key: const Key('settings_section'),
      compactPadding: isCompactWidth,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('主题外观', style: BlinkTypography.controlLabel(tokens)),
          const SizedBox(height: 4),
          Text('选择适合当前阅读与写作光线的界面风格', style: BlinkTypography.metaLabel(tokens)),
          const SizedBox(height: 10),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SegmentedButton<_SurfaceChoice>(
              key: const Key('surface_mode_toggle'),
              showSelectedIcon: false,
              segments: const <ButtonSegment<_SurfaceChoice>>[
                ButtonSegment<_SurfaceChoice>(
                  value: _SurfaceChoice.system,
                  label: Text('跟随系统'),
                ),
                ButtonSegment<_SurfaceChoice>(
                  value: _SurfaceChoice.day,
                  label: Text('日间'),
                ),
                ButtonSegment<_SurfaceChoice>(
                  value: _SurfaceChoice.sepia,
                  label: Text('暖纸'),
                ),
                ButtonSegment<_SurfaceChoice>(
                  value: _SurfaceChoice.dark,
                  label: Text('夜间'),
                ),
              ],
              selected: <_SurfaceChoice>{currentSurface},
              onSelectionChanged: (selection) {
                if (selection.isEmpty) {
                  return;
                }
                final next = switch (selection.first) {
                  _SurfaceChoice.system => null,
                  _SurfaceChoice.day => DesktopSurfacePreference.day,
                  _SurfaceChoice.sepia => DesktopSurfacePreference.sepia,
                  _SurfaceChoice.dark => DesktopSurfacePreference.dark,
                };
                workspace.setSurfaceMode(next);
              },
            ),
          ),
          const SizedBox(height: 18),
          Divider(height: 1, color: tokens.borderHairline),
          const SizedBox(height: 16),
          Text('笔记默认编辑模式', style: BlinkTypography.controlLabel(tokens)),
          const SizedBox(height: 4),
          Text(
            '打开笔记时默认使用的编辑方式，编辑过程中也可按 Ctrl+/ 随时切换',
            style: BlinkTypography.metaLabel(tokens),
          ),
          const SizedBox(height: 10),
          SegmentedButton<NoteEditorMode>(
            key: const Key('editor_default_mode_toggle'),
            showSelectedIcon: false,
            segments: const <ButtonSegment<NoteEditorMode>>[
              ButtonSegment<NoteEditorMode>(
                value: NoteEditorMode.wysiwyg,
                label: Text('所见即所得'),
              ),
              ButtonSegment<NoteEditorMode>(
                value: NoteEditorMode.source,
                label: Text('源代码'),
              ),
            ],
            selected: <NoteEditorMode>{workspace.defaultNoteEditorMode},
            onSelectionChanged: (selection) {
              if (selection.isNotEmpty) {
                workspace.setDefaultNoteEditorMode(selection.first);
              }
            },
          ),
          if (!isMobilePlatform) ...<Widget>[
            const SizedBox(height: 18),
            Divider(height: 1, color: tokens.borderHairline),
            const SizedBox(height: 16),
            Text('点击窗口关闭按钮时', style: BlinkTypography.controlLabel(tokens)),
            const SizedBox(height: 10),
            SegmentedButton<CloseButtonBehavior>(
              key: const Key('close_behavior_toggle'),
              showSelectedIcon: false,
              segments: const <ButtonSegment<CloseButtonBehavior>>[
                ButtonSegment<CloseButtonBehavior>(
                  value: CloseButtonBehavior.hideToTray,
                  label: Text('隐藏到托盘'),
                ),
                ButtonSegment<CloseButtonBehavior>(
                  value: CloseButtonBehavior.exitApp,
                  label: Text('直接退出'),
                ),
              ],
              selected: <CloseButtonBehavior>{settings.closeButtonBehavior},
              onSelectionChanged: (selection) {
                if (selection.isNotEmpty) {
                  lifecycle.updateCloseButtonBehavior(selection.first);
                }
              },
            ),
          ],
          if (lifecycle.recoveredCorruptSettings) ...<Widget>[
            const SizedBox(height: 14),
            Text(
              '检测到损坏的配置文件，已保留原文件并恢复默认设置。',
              key: const Key('corrupt_settings_notice'),
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.statusWarn,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStorageSection(
    BuildContext context,
    BlinkColorTokens tokens,
    double labelWidth,
  ) {
    final settings = workspace.lifecycle.settings;
    final stats = workspace.stats;
    final mirrorStatus = workspace.mirrorStatus;
    final isLocked = workspace.isVaultSwitchingLocked;
    final vaults = workspace.registeredVaults;
    final activeId = workspace.activeRegisteredVault?.id;
    final defaultId = workspace.defaultRegisteredVault?.id;
    final vaultChannel =
        workspace.fileVault?.meta.channel ??
        workspace.vault?.metadata.channel ??
        workspace.expectedChannel;
    final channelLabel = vaultChannel == BlinkChannel.blink
        ? '数据通道：正式版'
        : '数据通道：开发版';

    return _FlatSettingsPanel(
      key: const Key('vault_settings_section'),
      compactPadding: isCompactWidth,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  isMobilePlatform ? '本机存储' : '数据文件夹',
                  style: BlinkTypography.sectionHeading(tokens),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                decoration: BoxDecoration(
                  color: tokens.sidebar,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: tokens.borderHairline),
                ),
                child: Text(
                  channelLabel,
                  key: const Key('vault_channel_lock'),
                  style: BlinkTypography.metaLabel(tokens),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (isLocked) ...<Widget>[
            Container(
              key: const Key('vault_switching_locked_notice'),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: tokens.statusWarnSubtle,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: tokens.statusWarn.withValues(alpha: 0.45),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    Icons.lock_outline_rounded,
                    size: 16,
                    color: tokens.statusWarn,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      workspace.vaultSwitchLockReason ??
                          '当前进程已锁定数据文件夹，暂不支持切换或修改默认数据文件夹。',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.statusWarn,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (workspace.vaultErrorMessage != null) ...<Widget>[
            Container(
              key: const Key('vault_error_banner'),
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: tokens.statusErrSubtle,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: tokens.statusErr),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    Icons.error_outline_rounded,
                    size: 18,
                    color: tokens.statusErr,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      workspace.vaultErrorMessage!,
                      style: BlinkTypography.body(
                        tokens,
                        color: tokens.statusErr,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          _InfoRow(
            label: '数据文件夹',
            value: workspace.effectiveVaultDir.path,
            valueKey: const Key('vault_path_value'),
            valueStyle: BlinkTypography.monoValue(tokens),
            labelWidth: labelWidth,
          ),
          if (workspace.isFileNativeMode)
            _InfoRow(
              label: '数据概况',
              value:
                  '${workspace.fileWorkspace.allBlinks.length} 条小记 · '
                  '${workspace.fileWorkspace.allNotes.length} 篇笔记 · '
                  '${workspace.fileWorkspace.allTasks.length} 项待办 · '
                  '${workspace.fileWorkspace.allMedia.length} 个媒体'
                  '（${formatByteSize(workspace.fileWorkspace.totalMediaBytes)}）',
              valueKey: const Key('vault_stats_summary'),
              valueStyle: BlinkTypography.metaValue(tokens, tabular: true),
              labelWidth: labelWidth,
            )
          else if (stats != null)
            _InfoRow(
              label: '数据概况',
              value:
                  '${workspace.totalMemoCount} 条小记 · '
                  '${workspace.totalNoteCount} 篇笔记 · '
                  '${stats.openTasks} 项待办 · '
                  '${stats.totalBlobs} 个附件（${formatByteSize(stats.totalBlobBytes)}）',
              valueKey: const Key('vault_stats_summary'),
              valueStyle: BlinkTypography.metaValue(tokens, tabular: true),
              labelWidth: labelWidth,
            ),
          if (!isMobilePlatform) ...<Widget>[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: const Key('vault_open_folder_button'),
                onPressed: () =>
                    unawaited(workspace.openVaultDirectoryInSystemExplorer()),
                icon: const Icon(Icons.folder_open_outlined, size: 16),
                label: const Text('在资源管理器中打开数据文件夹'),
              ),
            ),
            const SizedBox(height: 10),
            if (!workspace.isFileNativeMode)
              _InfoRow(
                label: 'Markdown 自动导出',
                value: mirrorStatus == null
                    ? '尚未导出'
                    : mirrorStatus.lastExportedAtUtc == null
                    ? '已开启，等待导出'
                    : '上次导出：${_formatLocalDateTime(mirrorStatus.lastExportedAtUtc!)}',
                valueKey: const Key('vault_mirror_status'),
                valueStyle: BlinkTypography.metaValue(tokens, tabular: true),
                labelWidth: labelWidth,
              ),
            const SizedBox(height: 16),
            Divider(height: 1, color: tokens.borderHairline),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '多数据文件夹管理（${vaults.length}）',
                    style: BlinkTypography.controlLabel(tokens),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '每个数据文件夹的笔记、双链、检索与多端同步配置相互独立；跨库待办将自动汇总全部可访问的数据文件夹。',
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                OutlinedButton.icon(
                  key: const Key('vault_add_existing_button'),
                  onPressed: () async {
                    final picked = await workspace.filePicker.pickDirectory(
                      title: '添加已有数据文件夹',
                    );
                    if (picked != null && picked.trim().isNotEmpty) {
                      await workspace.registerExistingVault(
                        path: picked,
                        switchImmediately: false,
                      );
                    }
                  },
                  icon: const Icon(Icons.folder_outlined, size: 16),
                  label: const Text('添加已有文件夹'),
                ),
                FilledButton.icon(
                  key: const Key('vault_create_new_button'),
                  onPressed: () => unawaited(
                    showCreateVaultDialog(
                      context,
                      workspace: workspace,
                      isMobilePlatform: false,
                      switchImmediately: !isLocked,
                    ),
                  ),
                  icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                  label: const Text('新建数据文件夹'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Column(
              key: const Key('desktop_vault_list'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (var i = 0; i < vaults.length; i++) ...<Widget>[
                  if (i > 0) const SizedBox(height: 8),
                  _VaultManagementCard(
                    cardKey: Key('desktop_vault_card_${vaults[i].id}'),
                    entry: vaults[i],
                    isActive: vaults[i].id == activeId,
                    isDefault: vaults[i].id == defaultId,
                    report: workspace.globalTasks.reportForVault(vaults[i].id),
                    isLocked: isLocked,
                    canRemove:
                        vaults.length > 1 &&
                        !(vaults[i].id == activeId && isLocked),
                    isMobile: false,
                    onSwitch: () => unawaited(
                      workspace.switchToRegisteredVault(vaults[i].id),
                    ),
                    onRename: () => unawaited(
                      showRenameVaultDialog(
                        context,
                        workspace: workspace,
                        entry: vaults[i],
                      ),
                    ),
                    onSetDefault: () => unawaited(
                      workspace.setDefaultRegisteredVault(vaults[i].id),
                    ),
                    onRemove: () => unawaited(
                      showConfirmRemoveVaultDialog(
                        context,
                        workspace: workspace,
                        entry: vaults[i],
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    key: const Key('vault_path_input'),
                    controller: vaultPathController,
                    style: BlinkTypography.monoValue(tokens),
                    decoration: InputDecoration(
                      labelText: '更改数据文件夹路径',
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  key: const Key('vault_pick_button'),
                  onPressed: isLocked
                      ? null
                      : () async {
                          final ok = await workspace
                              .pickAndSwitchVaultDirectory();
                          if (ok) {
                            vaultPathController.text =
                                workspace.effectiveVaultDir.path;
                          }
                        },
                  child: const Text('选择目录'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  key: const Key('vault_switch_button'),
                  onPressed: isLocked
                      ? null
                      : () async {
                          final ok = await workspace.switchVaultDirectory(
                            vaultPathController.text,
                          );
                          if (ok) {
                            vaultPathController.text =
                                workspace.effectiveVaultDir.path;
                          }
                        },
                  child: const Text('切换'),
                ),
              ],
            ),
          ] else ...<Widget>[
            const SizedBox(height: 16),
            Divider(height: 1, color: tokens.borderHairline),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '多数据文件夹（${vaults.length}）',
                    style: BlinkTypography.controlLabel(tokens),
                  ),
                ),
                FilledButton.icon(
                  key: const Key('mobile_create_vault_button'),
                  onPressed: () => unawaited(
                    showCreateVaultDialog(
                      context,
                      workspace: workspace,
                      isMobilePlatform: true,
                      switchImmediately: !isLocked,
                    ),
                  ),
                  icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                  label: const Text('新建数据文件夹'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '可按工作与个人生活分建多个数据文件夹，各自独立管理笔记与同步；移出列表不会删除本机文件。',
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
            const SizedBox(height: 10),
            Column(
              key: const Key('mobile_vault_list'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (var i = 0; i < vaults.length; i++) ...<Widget>[
                  if (i > 0) const SizedBox(height: 8),
                  _VaultManagementCard(
                    cardKey: Key('mobile_vault_card_${vaults[i].id}'),
                    entry: vaults[i],
                    isActive: vaults[i].id == activeId,
                    isDefault: vaults[i].id == defaultId,
                    report: workspace.globalTasks.reportForVault(vaults[i].id),
                    isLocked: isLocked,
                    canRemove:
                        vaults.length > 1 &&
                        !(vaults[i].id == activeId && isLocked),
                    isMobile: true,
                    onSwitch: () => unawaited(
                      workspace.switchToRegisteredVault(vaults[i].id),
                    ),
                    onRename: () => unawaited(
                      showRenameVaultDialog(
                        context,
                        workspace: workspace,
                        entry: vaults[i],
                      ),
                    ),
                    onSetDefault: () => unawaited(
                      workspace.setDefaultRegisteredVault(vaults[i].id),
                    ),
                    onRemove: () => unawaited(
                      showConfirmRemoveVaultDialog(
                        context,
                        workspace: workspace,
                        entry: vaults[i],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
          const SizedBox(height: 16),
          Divider(height: 1, color: tokens.borderHairline),
          const SizedBox(height: 14),
          Text('备份与维护', style: BlinkTypography.controlLabel(tokens)),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                key: const Key('vault_backup_button'),
                onPressed: workspace.hasOpenVault
                    ? () => unawaited(workspace.createHotBackup())
                    : null,
                icon: const Icon(Icons.backup_outlined, size: 16),
                label: const Text('立即备份数据'),
              ),
              OutlinedButton.icon(
                key: const Key('vault_rebuild_button'),
                onPressed: workspace.hasOpenVault
                    ? () => unawaited(workspace.rebuildDerivedStores())
                    : null,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('重建搜索索引'),
              ),
              if (!isMobilePlatform && !workspace.isFileNativeMode)
                OutlinedButton.icon(
                  key: const Key('vault_mirror_button'),
                  onPressed: workspace.hasOpenVault
                      ? () => unawaited(workspace.flushMirrorNow())
                      : null,
                  icon: const Icon(Icons.drive_file_move_outlined, size: 16),
                  label: const Text('立即导出 Markdown'),
                ),
              if (!isMobilePlatform && settings.customVaultPath != null)
                TextButton(
                  key: const Key('vault_reset_button'),
                  onPressed: isLocked
                      ? null
                      : () async {
                          final ok = await workspace.resetToDefaultVault();
                          if (ok) {
                            vaultPathController.text =
                                workspace.effectiveVaultDir.path;
                          }
                        },
                  child: const Text('恢复默认目录'),
                ),
            ],
          ),
          if (!isMobilePlatform) ...<Widget>[
            const SizedBox(height: 14),
            _VaultMigrationEntryCard(workspace: workspace),
          ],
          const SizedBox(height: 12),
          if (isMobilePlatform)
            Text(
              '数据仅保存在本机私密存储空间，不参与系统自动云备份',
              key: const Key('mobile_sandbox_notice'),
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            )
          else ...<Widget>[
            Text(
              '提示：请勿将正在使用的数据文件夹直接放入第三方网盘同步；如需网盘存档，请使用上方的“立即备份数据”或“立即导出 Markdown”。',
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
            const SizedBox(height: 10),
            Container(
              key: const Key('vault_private_disk_notice'),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: tokens.privacySubtle,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: tokens.privacyPrivate.withValues(alpha: 0.45),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    Icons.lock_outline_rounded,
                    size: 16,
                    color: tokens.privacyPrivate,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '隐私边界提示：标记为私密的笔记与私密文件夹不会通过 BLINK 同步或 BLINK 内置/授权 AI 出境；但文件本身以明文存放在本机数据文件夹内，若直接让外部 AI 工具扫描整个数据文件夹，外部工具仍可读取磁盘上的私密文件。',
                      style: BlinkTypography.metaLabel(
                        tokens,
                        color: tokens.privacyPrivate,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (BlinkPaths.isOneDrivePath(
              workspace.effectiveVaultDir.path,
            )) ...<Widget>[
              const SizedBox(height: 10),
              Container(
                key: const Key('vault_onedrive_hint'),
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: tokens.statusWarnSubtle,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: tokens.statusWarn),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      Icons.info_outline_rounded,
                      size: 16,
                      color: tokens.statusWarn,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '检测到当前数据文件夹位于 OneDrive 目录内：多设备同时开启网盘同步可能导致本地数据冲突，跨设备同步建议使用内置“多端同步”，或在上方切换至非网盘目录。',
                        style: BlinkTypography.metaLabel(
                          tokens,
                          color: tokens.statusWarn,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  static String _formatLocalDateTime(DateTime utc) {
    final local = utc.toLocal();
    final y = local.year.toString().padLeft(4, '0');
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }
}

class _VaultManagementCard extends StatelessWidget {
  const _VaultManagementCard({
    required this.cardKey,
    required this.entry,
    required this.isActive,
    required this.isDefault,
    required this.report,
    required this.isLocked,
    required this.canRemove,
    required this.isMobile,
    required this.onSwitch,
    required this.onRename,
    required this.onSetDefault,
    required this.onRemove,
  });

  final Key cardKey;
  final RegisteredVaultEntry entry;
  final bool isActive;
  final bool isDefault;
  final VaultTaskReport? report;
  final bool isLocked;
  final bool canRemove;
  final bool isMobile;
  final VoidCallback onSwitch;
  final VoidCallback onRename;
  final VoidCallback onSetDefault;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final currentReport = report;
    final isUnavailable = currentReport != null && !currentReport.isAvailable;
    final prefix = isMobile ? 'mobile_vault_action' : 'vault_action';

    Widget badge({
      required Key badgeKey,
      required String label,
      required Color bg,
      required Color fg,
      required Color border,
    }) {
      return Container(
        key: badgeKey,
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: border, width: 1),
        ),
        child: Text(
          label,
          style: BlinkTypography.badge(color: fg).copyWith(fontSize: 11),
        ),
      );
    }

    return Container(
      key: cardKey,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.sidebar,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isActive ? tokens.accentPrimary : tokens.borderHairline,
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                isUnavailable
                    ? Icons.warning_amber_rounded
                    : isActive
                    ? Icons.folder_open_rounded
                    : Icons.folder_outlined,
                size: 18,
                color: isUnavailable
                    ? tokens.statusWarn
                    : isActive
                    ? tokens.accentPrimary
                    : tokens.textSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      entry.displayName,
                      style: BlinkTypography.controlLabel(tokens).copyWith(
                        color: isActive
                            ? tokens.accentPrimary
                            : tokens.textPrimary,
                      ),
                    ),
                    if (isActive)
                      badge(
                        badgeKey: Key('vault_badge_active_${entry.id}'),
                        label: '当前',
                        bg: tokens.accentSubtle,
                        fg: tokens.accentPrimary,
                        border: tokens.accentPrimary.withValues(alpha: 0.45),
                      ),
                    if (isDefault)
                      badge(
                        badgeKey: Key('vault_badge_default_${entry.id}'),
                        label: '默认',
                        bg: tokens.canvas,
                        fg: tokens.textSecondary,
                        border: tokens.borderHairline,
                      ),
                    if (isUnavailable)
                      badge(
                        badgeKey: Key('vault_badge_unavailable_${entry.id}'),
                        label: '不可用',
                        bg: tokens.statusWarnSubtle,
                        fg: tokens.statusWarn,
                        border: tokens.statusWarn.withValues(alpha: 0.45),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (!isMobile) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              entry.path,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: BlinkTypography.monoValue(tokens)
                  .copyWith(fontSize: 12, color: tokens.textMuted),
            ),
          ],
          if (isUnavailable) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              describeVaultUnavailableReason(report),
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.statusWarn,
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              if (!isActive)
                FilledButton.tonal(
                  key: Key('${prefix}_switch_${entry.id}'),
                  style: FilledButton.styleFrom(
                    visualDensity: isMobile
                        ? VisualDensity.standard
                        : VisualDensity.compact,
                    minimumSize: isMobile ? const Size(44, 44) : null,
                    tapTargetSize: isMobile
                        ? MaterialTapTargetSize.padded
                        : MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: isLocked ? null : onSwitch,
                  child: const Text('切换'),
                ),
              OutlinedButton(
                key: Key('${prefix}_rename_${entry.id}'),
                style: OutlinedButton.styleFrom(
                  visualDensity: isMobile
                      ? VisualDensity.standard
                      : VisualDensity.compact,
                  minimumSize: isMobile ? const Size(44, 44) : null,
                  tapTargetSize: isMobile
                      ? MaterialTapTargetSize.padded
                      : MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: onRename,
                child: const Text('重命名'),
              ),
              if (!isDefault)
                OutlinedButton(
                  key: Key('${prefix}_set_default_${entry.id}'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: isMobile
                        ? VisualDensity.standard
                        : VisualDensity.compact,
                    minimumSize: isMobile ? const Size(44, 44) : null,
                    tapTargetSize: isMobile
                        ? MaterialTapTargetSize.padded
                        : MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: isLocked ? null : onSetDefault,
                  child: const Text('设为默认'),
                ),
              Tooltip(
                message: canRemove
                    ? '仅从 BLINK 列表移除，不删除磁盘上的任何文件'
                    : isLocked && isActive
                    ? '当前进程已锁定该数据文件夹，暂无法移出'
                    : '至少需要保留一个数据文件夹',
                child: TextButton(
                  key: Key('${prefix}_remove_${entry.id}'),
                  style: TextButton.styleFrom(
                    visualDensity: isMobile
                        ? VisualDensity.standard
                        : VisualDensity.compact,
                    minimumSize: isMobile ? const Size(44, 44) : null,
                    tapTargetSize: isMobile
                        ? MaterialTapTargetSize.padded
                        : MaterialTapTargetSize.shrinkWrap,
                    foregroundColor: canRemove
                        ? tokens.statusErr
                        : tokens.textMuted,
                  ),
                  onPressed: canRemove ? onRemove : null,
                  child: Text(isMobile ? '移出列表（不删文件）' : '移出列表'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Settings category: "文件与文件夹" (`docs/ui.md` §4.5).
class _FilesAndFoldersSettingsSection extends StatefulWidget {
  const _FilesAndFoldersSettingsSection({
    required this.workspace,
    required this.compactPadding,
  });

  final BlinkWorkspaceController workspace;
  final bool compactPadding;

  @override
  State<_FilesAndFoldersSettingsSection> createState() =>
      _FilesAndFoldersSettingsSectionState();
}

class _FilesAndFoldersSettingsSectionState
    extends State<_FilesAndFoldersSettingsSection> {
  static const List<int> _cleanupDayOptions = <int>[7, 30, 90, 180, 365];

  late final TextEditingController _blinksController;
  late final TextEditingController _notesController;
  late final TextEditingController _attachmentsController;

  HistoryStorageStats _historyStats = HistoryStorageStats.empty;
  FileVault? _lastHistoryStatsVault;
  String? _lastHistoryStatsPath;
  int _selectedCleanupDays = 30;
  bool _cleaningHistory = false;
  bool _generatingAgentsDoc = false;

  @override
  void initState() {
    super.initState();
    final settings = widget.workspace.lifecycle.settings;
    _blinksController = TextEditingController(text: settings.blinksFolder);
    _notesController = TextEditingController(text: settings.defaultNotesFolder);
    _attachmentsController = TextEditingController(
      text: settings.attachmentsFolder,
    );
    _refreshHistoryStats(notify: false);
  }

  @override
  void didUpdateWidget(covariant _FilesAndFoldersSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    final currentVault = widget.workspace.fileVault;
    final currentPath = widget.workspace.effectiveVaultDir.path;
    if (!identical(currentVault, _lastHistoryStatsVault) ||
        currentPath != _lastHistoryStatsPath) {
      _refreshHistoryStats(notify: false);
    }
  }

  @override
  void dispose() {
    _blinksController.dispose();
    _notesController.dispose();
    _attachmentsController.dispose();
    super.dispose();
  }

  void _refreshHistoryStats({bool notify = true}) {
    final fv = widget.workspace.fileVault;
    _lastHistoryStatsVault = fv;
    _lastHistoryStatsPath = widget.workspace.effectiveVaultDir.path;
    final next = (fv != null && fv.isOpen)
        ? VaultHistoryMaintenanceService.inspect(fv)
        : HistoryStorageStats.empty;
    if (notify && mounted) {
      setState(() => _historyStats = next);
    } else {
      _historyStats = next;
    }
  }

  Future<void> _confirmAndCleanupHistory() async {
    final fv = widget.workspace.fileVault;
    if (fv == null || !fv.isOpen || _cleaningHistory) {
      return;
    }
    final tokens = BlinkColorTokens.of(context);
    final days = _selectedCleanupDays;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          key: const Key('history_cleanup_confirm_dialog'),
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          title: Text(
            '确认清理早于 $days 天的历史版本？',
            style: BlinkTypography.sectionHeading(tokens),
          ),
          content: Text(
            '将删除早于 $days 天的历史版本记录并回收不再被引用的历史内容，同时始终保留每个文件的最新一条历史版本。当前磁盘上的所有笔记和文件不受影响。',
            style: BlinkTypography.body(tokens, color: tokens.textSecondary),
          ),
          actions: <Widget>[
            TextButton(
              key: const Key('history_cleanup_cancel_button'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('history_cleanup_confirm_button'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认清理'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() => _cleaningHistory = true);
    try {
      final result = await VaultHistoryMaintenanceService.cleanupOlderThanDays(
        fv,
        olderThanDays: days,
      );
      if (!mounted) {
        return;
      }
      setState(() => _historyStats = result.remainingStats);
      if (result.deletedRevisions == 0) {
        widget.workspace.showBanner('没有早于 $days 天的可清理历史版本（每个文件的最新版本已保留）。');
      } else {
        widget.workspace.showBanner(
          '已清理 ${result.deletedRevisions} 条历史版本，释放 ${formatByteSize(result.reclaimedBytes)}。',
        );
      }
    } catch (error) {
      widget.workspace.showBanner('清理历史版本失败：$error', isError: true);
    } finally {
      if (mounted) {
        setState(() => _cleaningHistory = false);
      }
    }
  }

  Future<void> _confirmAndGenerateAgentsMd() async {
    if (_generatingAgentsDoc) {
      return;
    }
    final tokens = BlinkColorTokens.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          key: const Key('generate_agents_md_dialog'),
          backgroundColor: tokens.canvas,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: tokens.borderHairline, width: 1),
          ),
          title: Text(
            '确认生成给 AI 的说明文件（AGENTS.md）？',
            style: BlinkTypography.sectionHeading(tokens),
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '将在数据文件夹根目录原子写入 AGENTS.md，仅包含当前配置的小记/笔记/附件路径约定、链接写法、#private 含义、勿改动 .blink/ 规则与整理提案建议，不包含任何用户笔记内容、标签统计或私密文件名。',
                  style: BlinkTypography.body(
                    tokens,
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  key: const Key('generate_agents_md_privacy_warning'),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: tokens.statusWarnSubtle,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: tokens.statusWarn.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: tokens.statusWarn,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          VaultAgentsDocGenerator.privacyWarningMessage,
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.statusWarn,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const Key('generate_agents_md_cancel_button'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('generate_agents_md_confirm_button'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认生成'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) {
      return;
    }

    setState(() => _generatingAgentsDoc = true);
    try {
      await VaultAgentsDocGenerator.writeAtomically(
        vaultDir: widget.workspace.effectiveVaultDir,
        folders: widget.workspace.lifecycle.settings.fileVaultFolders,
        fileVault: widget.workspace.fileVault,
      );
      if (widget.workspace.isFileNativeMode) {
        await widget.workspace.fileWorkspace.refreshAll();
      }
      widget.workspace.showBanner('已在数据文件夹根目录生成 AGENTS.md。');
      _refreshHistoryStats();
    } catch (error) {
      widget.workspace.showBanner('生成 AGENTS.md 失败：$error', isError: true);
    } finally {
      if (mounted) {
        setState(() => _generatingAgentsDoc = false);
      }
    }
  }

  void _saveFolders() {
    final error = widget.workspace.lifecycle.updateFileFolderSettings(
      blinksFolder: _blinksController.text,
      defaultNotesFolder: _notesController.text,
      attachmentsFolder: _attachmentsController.text,
    );
    if (error != null) {
      widget.workspace.showBanner(error, isError: true);
      return;
    }
    final updated = widget.workspace.lifecycle.settings;
    _blinksController.text = updated.blinksFolder;
    _notesController.text = updated.defaultNotesFolder;
    _attachmentsController.text = updated.attachmentsFolder;
    widget.workspace.showBanner('已保存文件与文件夹设置。');
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final lifecycle = widget.workspace.lifecycle;
    final settings = lifecycle.settings;
    final isFileNative = widget.workspace.isFileNativeMode;

    return _FlatSettingsPanel(
      key: const Key('files_and_folders_settings_section'),
      compactPadding: widget.compactPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('文件夹约定', style: BlinkTypography.sectionHeading(tokens)),
          const SizedBox(height: 4),
          Text(
            '配置小记、新建笔记与附件的默认存放路径，所有设置立即生效并写入本机配置。',
            style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('settings_blinks_folder_input'),
            controller: _blinksController,
            style: BlinkTypography.body(tokens),
            decoration: InputDecoration(
              labelText: '小记文件夹',
              helperText: '小记文件按年/月存放在该文件夹内（默认：小记）',
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('settings_notes_folder_input'),
            controller: _notesController,
            style: BlinkTypography.body(tokens),
            decoration: InputDecoration(
              labelText: '新笔记默认位置',
              helperText: '在非文件模式下新建笔记时默认存入的文件夹（默认：笔记）',
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('settings_attachments_folder_input'),
            controller: _attachmentsController,
            style: BlinkTypography.body(tokens),
            decoration: InputDecoration(
              labelText: '附件根文件夹',
              helperText: '按月集中存放附件时使用的文件夹名（默认：附件）',
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              key: const Key('settings_save_folders_button'),
              onPressed: _saveFolders,
              child: const Text('保存文件夹设置'),
            ),
          ),
          const SizedBox(height: 18),
          Divider(height: 1, color: tokens.borderHairline),
          const SizedBox(height: 16),
          Text('附件存放位置', style: BlinkTypography.controlLabel(tokens)),
          const SizedBox(height: 4),
          Text(
            '在笔记中插入或粘贴图片与文件时的默认落盘位置',
            style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
          ),
          const SizedBox(height: 10),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SegmentedButton<AttachmentPlacement>(
              key: const Key('settings_attachment_placement_toggle'),
              showSelectedIcon: false,
              segments: const <ButtonSegment<AttachmentPlacement>>[
                ButtonSegment<AttachmentPlacement>(
                  value: AttachmentPlacement.vaultByMonth,
                  label: Text('附件/年/月'),
                ),
                ButtonSegment<AttachmentPlacement>(
                  value: AttachmentPlacement.sameAsNote,
                  label: Text('与笔记同目录'),
                ),
                ButtonSegment<AttachmentPlacement>(
                  value: AttachmentPlacement.noteSubfolder,
                  label: Text('笔记同目录下 附件/'),
                ),
              ],
              selected: <AttachmentPlacement>{settings.attachmentPlacement},
              onSelectionChanged: (selection) {
                if (selection.isNotEmpty) {
                  lifecycle.updateFileFolderSettings(
                    attachmentPlacement: selection.first,
                  );
                }
              },
            ),
          ),
          const SizedBox(height: 18),
          Divider(height: 1, color: tokens.borderHairline),
          const SizedBox(height: 8),
          SwitchListTile(
            key: const Key('settings_show_hidden_files_switch'),
            contentPadding: EdgeInsets.zero,
            title: Text('显示隐藏文件', style: BlinkTypography.controlLabel(tokens)),
            subtitle: Text(
              '在文件树中显示以点开头的文件和文件夹（始终隐藏内部索引目录与根目录 vault.json）',
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
            value: settings.showHiddenFiles,
            onChanged: (value) {
              lifecycle.updateFileFolderSettings(showHiddenFiles: value);
            },
          ),
          SwitchListTile(
            key: const Key('settings_show_folder_notes_switch'),
            contentPadding: EdgeInsets.zero,
            title: Text(
              '在文件树子项中显示文件夹笔记',
              style: BlinkTypography.controlLabel(tokens),
            ),
            subtitle: Text(
              '关闭时与文件夹同名的 Markdown 文件默认作为文件夹名称入口折叠隐藏，开启后同时在文件夹子项中显示',
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
            value: settings.showFolderNotesInTree,
            onChanged: (value) {
              lifecycle.updateFileFolderSettings(showFolderNotesInTree: value);
            },
          ),
          const SizedBox(height: 14),
          Divider(height: 1, color: tokens.borderHairline),
          const SizedBox(height: 16),
          Column(
            key: const Key('settings_history_section'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('历史版本占用与清理', style: BlinkTypography.controlLabel(tokens)),
              const SizedBox(height: 4),
              Text(
                isFileNative
                    ? '当前 .blink/history/ 占用 ${formatByteSize(_historyStats.totalBytes)}（共 ${_historyStats.revisionCount} 条历史记录，${_historyStats.blobCount} 个去重快照）。默认永久保留，可按需手动清理旧历史，清理时始终保留每个文件的最新历史版本。'
                    : '升级为文件即正本数据文件夹后，此处将显示文本文件版本历史占用并提供手动清理。',
                key: const Key('settings_history_usage_text'),
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.textSecondary,
                ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
              ),
              if (isFileNative) ...<Widget>[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    for (final days in _cleanupDayOptions)
                      ChoiceChip(
                        key: Key('settings_history_days_$days'),
                        label: Text('$days 天'),
                        selected: _selectedCleanupDays == days,
                        showCheckmark: false,
                        backgroundColor: tokens.canvas,
                        selectedColor: tokens.accentSubtle,
                        side: BorderSide(
                          color: _selectedCleanupDays == days
                              ? tokens.accentPrimary
                              : tokens.borderHairline,
                        ),
                        labelStyle: BlinkTypography.metaLabel(
                          tokens,
                          color: _selectedCleanupDays == days
                              ? tokens.accentPrimary
                              : tokens.textSecondary,
                        ),
                        onSelected: (_) {
                          setState(() => _selectedCleanupDays = days);
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    OutlinedButton.icon(
                      key: const Key('settings_history_cleanup_button'),
                      onPressed: _cleaningHistory
                          ? null
                          : () => unawaited(_confirmAndCleanupHistory()),
                      icon: const Icon(
                        Icons.cleaning_services_outlined,
                        size: 16,
                      ),
                      label: Text('清理早于 $_selectedCleanupDays 天的历史'),
                    ),
                    TextButton.icon(
                      onPressed: _cleaningHistory ? null : _refreshHistoryStats,
                      icon: const Icon(Icons.refresh_rounded, size: 15),
                      label: const Text('刷新占用'),
                    ),
                  ],
                ),
              ],
            ],
          ),
          const SizedBox(height: 18),
          Divider(height: 1, color: tokens.borderHairline),
          const SizedBox(height: 16),
          Column(
            key: const Key('settings_agents_md_section'),
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '给外部 AI 的目录说明（AGENTS.md）',
                style: BlinkTypography.controlLabel(tokens),
              ),
              const SizedBox(height: 4),
              Text(
                '在数据文件夹根目录生成 AGENTS.md，写明小记/笔记/附件路径约定、链接写法、#private 含义、勿改 .blink/ 与整理提案规范。生成前会再次确认隐私边界，文件本身绝不包含任何笔记内容、标签统计或私密文件名。',
                style: BlinkTypography.metaLabel(
                  tokens,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                key: const Key('settings_generate_agents_md_button'),
                onPressed: _generatingAgentsDoc
                    ? null
                    : () => unawaited(_confirmAndGenerateAgentsMd()),
                icon: const Icon(Icons.description_outlined, size: 16),
                label: Text(
                  _generatingAgentsDoc ? '正在生成…' : '生成给 AI 的说明文件（AGENTS.md）',
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Divider(height: 1, color: tokens.borderHairline),
          const SizedBox(height: 16),
          BlinkVaultRulesSettingsSection(workspace: widget.workspace),
        ],
      ),
    );
  }
}

/// Inspects current vault migration / 30-day rollback status and exposes a clean
/// entry to `#71` [BlinkMigrationPage] inside Settings → 存储与备份.
class _VaultMigrationEntryCard extends StatefulWidget {
  const _VaultMigrationEntryCard({required this.workspace});

  final BlinkWorkspaceController workspace;

  @override
  State<_VaultMigrationEntryCard> createState() =>
      _VaultMigrationEntryCardState();
}

class _VaultMigrationEntryCardState extends State<_VaultMigrationEntryCard> {
  VaultMigrationStatusSnapshot? _snapshot;
  String? _inspectedPath;
  VaultStorageFormat? _inspectedFormat;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshStatus());
  }

  @override
  void didUpdateWidget(covariant _VaultMigrationEntryCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final currentPath = widget.workspace.effectiveVaultDir.path;
    final currentFormat = widget.workspace.storageFormat;
    if (currentPath != _inspectedPath || currentFormat != _inspectedFormat) {
      unawaited(_refreshStatus());
    }
  }

  Future<void> _refreshStatus() async {
    final vaultDir = widget.workspace.effectiveVaultDir;
    final format = widget.workspace.storageFormat;
    _inspectedPath = vaultDir.path;
    _inspectedFormat = format;

    final phase = MigrationLogStore.probePhaseSync(vaultDir);
    final hasLegacyDir = FileVaultLayout(vaultDir).legacyDir.existsSync();
    if (phase == null && !hasLegacyDir) {
      if (mounted && _snapshot != null) {
        setState(() => _snapshot = null);
      }
      return;
    }

    final deviceId =
        widget.workspace.fileVault?.deviceId ??
        widget.workspace.vault?.localDeviceId ??
        'unknown-device';
    try {
      final snap = await const VaultMigrationService().inspectStatus(
        vaultDir: vaultDir,
        expectedChannel: widget.workspace.expectedChannel,
        localDeviceId: deviceId,
      );
      if (!mounted) {
        return;
      }
      setState(() => _snapshot = snap);
    } catch (_) {
      if (mounted) {
        setState(() => _snapshot = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final snap = _snapshot;
    final requiresMigration = widget.workspace.requiresMigration;
    final needsRecovery = snap?.needsRecovery == true;
    final rollbackEligible = snap?.rollbackEligibility?.eligible == true;
    final hasLegacyArchive = snap?.hasLegacyArchive == true;

    if (!requiresMigration &&
        !needsRecovery &&
        !rollbackEligible &&
        !hasLegacyArchive) {
      return const SizedBox.shrink();
    }

    final String title;
    final String description;
    final String buttonLabel;
    final Color accentColor;
    final Color bgColor;

    if (needsRecovery) {
      title = '检测到未完成的格式迁移';
      description = '上次数据文件夹格式迁移或回滚尚未完成，可立即按迁移日志安全恢复到一致状态。';
      buttonLabel = '立即恢复迁移';
      accentColor = tokens.statusWarn;
      bgColor = tokens.statusWarnSubtle;
    } else if (requiresMigration) {
      title = '数据文件夹格式升级（format 1 → format 2）';
      description =
          '将旧版数据库目录一次性升级为可见的 Markdown 与文件夹目录。默认先只读演练并完整备份，30 天内支持恢复到迁移前。';
      buttonLabel = '打开格式迁移';
      accentColor = tokens.accentPrimary;
      bgColor = tokens.accentSubtle;
    } else if (rollbackEligible) {
      final remainingDays =
          snap?.rollbackEligibility?.remainingWindow?.inDays ?? 0;
      title = '迁移 30 天回滚窗口与旧档管理';
      description =
          '当前仍处于迁移后 30 天回滚窗口内（约剩余 $remainingDays 天），可无损恢复到迁移前或手动清理迁移旧档。';
      buttonLabel = '回滚与旧档管理';
      accentColor = tokens.accentPrimary;
      bgColor = tokens.sidebar;
    } else {
      final archiveBytes = snap?.legacyArchiveBytes ?? 0;
      title = '迁移旧档清理（.blink/legacy/）';
      description =
          '检测到迁移旧档占用约 ${formatByteSize(archiveBytes)}，确认不再需要后可在迁移页手动清理。';
      buttonLabel = '管理迁移旧档';
      accentColor = tokens.textSecondary;
      bgColor = tokens.sidebar;
    }

    return Container(
      key: const Key('settings_migration_entry_card'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: (requiresMigration || needsRecovery)
              ? accentColor.withValues(alpha: 0.45)
              : tokens.borderHairline,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Icon(
            needsRecovery
                ? Icons.restore_rounded
                : Icons.drive_file_move_outlined,
            size: 18,
            color: accentColor,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title, style: BlinkTypography.controlLabel(tokens)),
                const SizedBox(height: 2),
                Text(
                  description,
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          FilledButton(
            key: const Key('settings_open_migration_button'),
            onPressed: () => unawaited(
              showBlinkMigrationDialog(
                context: context,
                workspace: widget.workspace,
                onCompleted: () => unawaited(_refreshStatus()),
              ),
            ),
            child: Text(buttonLabel),
          ),
        ],
      ),
    );
  }
}

class _AboutSection extends StatelessWidget {
  const _AboutSection({
    required this.buildInfo,
    required this.dataRootPath,
    required this.labelWidth,
    required this.compactPadding,
  });

  final BlinkBuildInfo buildInfo;
  final String dataRootPath;
  final double labelWidth;
  final bool compactPadding;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return _FlatSettingsPanel(
      key: const Key('about_section'),
      compactPadding: compactPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const BlinkBrandMark(key: Key('brand_mark'), size: 28),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  buildInfo.productName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: BlinkTypography.brandWordmark(tokens),
                ),
              ),
              const SizedBox(width: 10),
              _ChannelBadge(buildInfo: buildInfo),
            ],
          ),
          const SizedBox(height: 16),
          Divider(height: 1, color: tokens.borderHairline),
          const SizedBox(height: 12),
          _InfoRow(
            label: '版本',
            value: buildInfo.version,
            valueKey: const Key('about_version'),
            valueStyle: BlinkTypography.metaValue(tokens, tabular: true),
            labelWidth: labelWidth,
          ),
          _InfoRow(
            label: '通道',
            value: buildInfo.channel,
            valueKey: const Key('about_channel'),
            valueStyle: BlinkTypography.metaValue(tokens),
            labelWidth: labelWidth,
          ),
          _InfoRow(
            label: '安装标识',
            value: buildInfo.displayIdentity,
            valueKey: const Key('about_identity'),
            valueStyle: BlinkTypography.metaValue(tokens),
            labelWidth: labelWidth,
          ),
          _InfoRow(
            label: '提交版本',
            value: buildInfo.shortGitSha,
            valueKey: const Key('about_git_sha'),
            valueStyle: BlinkTypography.monoValue(tokens, tabular: true),
            labelWidth: labelWidth,
          ),
          _InfoRow(
            label: '应用配置目录',
            value: dataRootPath,
            valueKey: const Key('about_data_root'),
            valueStyle: BlinkTypography.monoValue(tokens),
            labelWidth: labelWidth,
          ),
          _InfoRow(
            label: '开源许可',
            value: 'MIT License · Copyright (c) 2026 ChialeCode',
            valueKey: const Key('about_license'),
            valueStyle: BlinkTypography.metaValue(tokens),
            labelWidth: labelWidth,
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            key: const Key('about_open_licenses_button'),
            onPressed: () {
              showLicensePage(
                context: context,
                applicationName: buildInfo.productName,
                applicationVersion: buildInfo.version,
                applicationLegalese:
                    'Copyright (c) 2026 ChialeCode · MIT License',
              );
            },
            icon: const Icon(Icons.description_outlined, size: 16),
            label: const Text('查看第三方开源许可'),
          ),
        ],
      ),
    );
  }
}

class _FlatSettingsPanel extends StatelessWidget {
  const _FlatSettingsPanel({
    required this.compactPadding,
    required this.child,
    super.key,
  });

  final bool compactPadding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return Material(
      color: tokens.canvas,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: tokens.borderHairline, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: EdgeInsets.all(compactPadding ? 16 : 20),
        child: child,
      ),
    );
  }
}

class _ChannelBadge extends StatelessWidget {
  const _ChannelBadge({required this.buildInfo});

  final BlinkBuildInfo buildInfo;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final isProd = buildInfo.isProductionChannel;
    final bgColor = isProd ? tokens.accentSubtle : BlinkBrandColors.devPill;
    final fgColor = isProd
        ? tokens.accentPrimary
        : BlinkBrandColors.devPillText;
    final label = isProd ? '正式通道' : 'DEV 开发通道';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(label, style: BlinkTypography.badge(color: fgColor)),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.label,
    required this.value,
    required this.valueKey,
    required this.valueStyle,
    this.labelWidth = 128,
  });

  final String label;
  final String value;
  final Key valueKey;
  final TextStyle valueStyle;
  final double labelWidth;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: labelWidth,
            child: Text(label, style: BlinkTypography.metaLabel(tokens)),
          ),
          Expanded(
            child: SelectableText(value, key: valueKey, style: valueStyle),
          ),
        ],
      ),
    );
  }
}
