import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/sync_controller.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';

/// Quiet, accessible top-level sync status banner (`INV-11`, `docs/ui.md`).
///
/// Always communicates sync state with icon + text + semantics (never color
/// alone) and derives 100% of colors from [BlinkColorTokens].
class BlinkSyncStatusCapsule extends StatelessWidget {
  const BlinkSyncStatusCapsule({
    required this.sync,
    required this.onOpenConflicts,
    required this.onOpenSyncSettings,
    this.compact = false,
    this.trailingChromeInset = 0.0,
    this.enableWindowDrag = false,
    super.key,
  });

  final BlinkSyncController sync;
  final VoidCallback onOpenConflicts;
  final VoidCallback onOpenSyncSettings;
  final bool compact;

  /// Optional trailing inset reserved for immersive desktop window caption
  /// controls when this banner occupies the top `44px` strip of the main panel.
  final double trailingChromeInset;

  /// Enables dragging/double-clicking blank banner area to move/maximize the
  /// desktop window when this banner sits at the top edge.
  final bool enableWindowDrag;

  /// Returns whether the global top sync banner should occupy vertical space.
  ///
  /// Quiet baseline states (`unconfigured`, `idleSynced`) stay tucked inside
  /// the rail status dot and Settings; active or actionable states surface the
  /// banner so sync issues are never silently hidden (`INV-11`).
  static bool shouldShowGlobalBanner(BlinkSyncUiStatus status) {
    switch (status) {
      case BlinkSyncUiStatus.unconfigured:
      case BlinkSyncUiStatus.idleSynced:
        return false;
      case BlinkSyncUiStatus.syncing:
      case BlinkSyncUiStatus.offlinePending:
      case BlinkSyncUiStatus.peerAsleep:
      case BlinkSyncUiStatus.conflictPending:
      case BlinkSyncUiStatus.deviceRevoked:
      case BlinkSyncUiStatus.channelMismatch:
      case BlinkSyncUiStatus.privacyBlocked:
      case BlinkSyncUiStatus.error:
        return true;
    }
  }

  /// Concise plain-language status label for Settings rows and summaries.
  static String shortStatusLabel(BlinkSyncController sync) {
    final pending = sync.pendingOutboxCount;
    final conflicts = sync.openConflictCount;
    switch (sync.uiStatus) {
      case BlinkSyncUiStatus.unconfigured:
        return sync.isHostRunning ? '局域网服务运行中' : '未配置';
      case BlinkSyncUiStatus.idleSynced:
        return sync.oversizedSkippedCount > 0
            ? '已同步 · ${sync.oversizedSkippedCount} 个超大文件跳过'
            : '已同步';
      case BlinkSyncUiStatus.syncing:
        return '同步中…';
      case BlinkSyncUiStatus.offlinePending:
        return pending > 0 ? '待同步 $pending 项' : '当前离线';
      case BlinkSyncUiStatus.peerAsleep:
        return pending > 0 ? '对端休眠 · 待同步 $pending 项' : '对端休眠';
      case BlinkSyncUiStatus.conflictPending:
        return '有 $conflicts 条冲突待处理';
      case BlinkSyncUiStatus.deviceRevoked:
        return '需重新配对';
      case BlinkSyncUiStatus.channelMismatch:
        return '通道不匹配';
      case BlinkSyncUiStatus.privacyBlocked:
        return '仅局域网同步';
      case BlinkSyncUiStatus.error:
        return '同步异常';
    }
  }

  /// Semantic indicator color for rail and sidebar sync status dots.
  static Color statusDotColor(
    BlinkSyncController sync,
    BlinkColorTokens tokens,
  ) => _describeStatus(sync, tokens).dotColor;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);

    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final spec = _describeStatus(sync, tokens);

        final hPad = compact ? 10.0 : 14.0;
        return Semantics(
          container: true,
          label: '同步状态：${spec.semanticsLabel}',
          child: Container(
            key: const Key('sync_status_capsule'),
            constraints: BoxConstraints(
              minHeight: trailingChromeInset > 0
                  ? kBlinkWindowChromeHeaderHeight
                  : 0,
            ),
            decoration: BoxDecoration(
              color: spec.background,
              border: Border(
                bottom: BorderSide(color: tokens.borderHairline, width: 1),
              ),
            ),
            child: BlinkWindowDragArea(
              enabled: enableWindowDrag,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  hPad,
                  6,
                  trailingChromeInset > 0
                      ? (compact ? 6.0 : 8.0) + trailingChromeInset
                      : hPad,
                  6,
                ),
                child: Row(
                  children: <Widget>[
                    IgnorePointer(
                      child: sync.uiStatus == BlinkSyncUiStatus.syncing
                          ? SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: spec.foreground,
                              ),
                            )
                          : Icon(spec.icon, size: 16, color: spec.foreground),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: IgnorePointer(
                        child: Text(
                          spec.label,
                          key: const Key('sync_status_capsule_label'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              BlinkTypography.metaLabel(
                                tokens,
                                color: spec.foreground,
                              ).copyWith(
                                fontFeatures: BlinkTypography.tabularFigures,
                              ),
                        ),
                      ),
                    ),
                    if (sync.openConflictCount > 0) ...<Widget>[
                      const SizedBox(width: 6),
                      TextButton.icon(
                        key: const Key('sync_capsule_conflicts_button'),
                        style: TextButton.styleFrom(
                          foregroundColor: tokens.statusErr,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          minimumSize: const Size(0, 30),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: onOpenConflicts,
                        icon: const Icon(
                          Icons.compare_arrows_rounded,
                          size: 15,
                        ),
                        label: Text(
                          '处理冲突 (${sync.openConflictCount})',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.statusErr,
                          ),
                        ),
                      ),
                    ],
                    if (sync.isConfigured) ...<Widget>[
                      const SizedBox(width: 4),
                      TextButton.icon(
                        key: const Key('sync_capsule_sync_now_button'),
                        style: TextButton.styleFrom(
                          foregroundColor: tokens.accentPrimary,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          minimumSize: const Size(0, 30),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: sync.isSyncing
                            ? null
                            : () => unawaited(sync.syncNow(manual: true)),
                        icon: const Icon(Icons.sync_rounded, size: 15),
                        label: Text(
                          compact ? '同步' : '立即同步',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: sync.isSyncing
                                ? tokens.textMuted
                                : tokens.accentPrimary,
                          ),
                        ),
                      ),
                    ] else ...<Widget>[
                      const SizedBox(width: 4),
                      TextButton(
                        key: const Key('sync_capsule_settings_button'),
                        style: TextButton.styleFrom(
                          foregroundColor: tokens.textSecondary,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          minimumSize: const Size(0, 30),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: onOpenSyncSettings,
                        child: Text(
                          '同步设置',
                          style: BlinkTypography.metaLabel(
                            tokens,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Compact `32×32` sync status dot rendered above Settings on the desktop icon
/// rail (`docs/ui.md`).
class BlinkSyncRailDot extends StatelessWidget {
  const BlinkSyncRailDot({required this.sync, required this.onTap, super.key});

  final BlinkSyncController sync;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final spec = _describeStatus(sync, tokens);
        final isSyncing = sync.uiStatus == BlinkSyncUiStatus.syncing;
        return Tooltip(
          message: spec.label,
          child: Semantics(
            button: true,
            label: '同步状态：${spec.semanticsLabel}',
            child: InkWell(
              key: const Key('rail_sync_status_dot'),
              borderRadius: BorderRadius.circular(8),
              onTap: onTap,
              child: SizedBox(
                width: 32,
                height: 32,
                child: Center(
                  child: isSyncing
                      ? SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            color: spec.dotColor,
                          ),
                        )
                      : Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: spec.dotColor,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: tokens.borderHairline,
                              width: 1,
                            ),
                          ),
                        ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SyncStatusPresentation {
  const _SyncStatusPresentation({
    required this.icon,
    required this.label,
    required this.semanticsLabel,
    required this.foreground,
    required this.background,
    required this.dotColor,
  });

  final IconData icon;
  final String label;
  final String semanticsLabel;
  final Color foreground;
  final Color background;
  final Color dotColor;
}

_SyncStatusPresentation _describeStatus(
  BlinkSyncController sync,
  BlinkColorTokens tokens,
) {
  final pending = sync.pendingOutboxCount;
  final conflicts = sync.openConflictCount;

  switch (sync.uiStatus) {
    case BlinkSyncUiStatus.unconfigured:
      if (sync.isHostRunning) {
        final port = sync.activeServerPort ?? sync.config.desktopServerPort;
        return _SyncStatusPresentation(
          icon: Icons.dns_outlined,
          label: '局域网直连服务运行中（端口 $port）',
          semanticsLabel: '局域网直连服务运行中，端口 $port',
          foreground: tokens.statusOk,
          background: tokens.statusOkSubtle,
          dotColor: tokens.statusOk,
        );
      }
      return _SyncStatusPresentation(
        icon: Icons.cloud_off_outlined,
        label: pending > 0 ? '仅本机保存 · 未配置同步（$pending 项）' : '仅本机离线 · 未配置同步',
        semanticsLabel: '仅本机离线，未配置同步',
        foreground: tokens.textSecondary,
        background: tokens.sidebar,
        dotColor: tokens.textMuted,
      );
    case BlinkSyncUiStatus.idleSynced:
      final oversized = sync.oversizedSkippedCount;
      final parts = <String>[
        '已同步',
        if (sync.lastSkippedPrivateCount > 0)
          '${sync.lastSkippedPrivateCount} 条私密内容仅保留本地',
        if (oversized > 0) '$oversized 个超大文件跳过同步',
      ];
      return _SyncStatusPresentation(
        icon: oversized > 0
            ? Icons.info_outline_rounded
            : Icons.cloud_done_outlined,
        label: parts.join(' · '),
        semanticsLabel: oversized > 0
            ? '已同步，有 $oversized 个超大文件因超过单文件上限已跳过并保留在本地'
            : '已同步，无待同步内容',
        foreground: oversized > 0 ? tokens.statusWarn : tokens.statusOk,
        background: oversized > 0
            ? tokens.statusWarnSubtle
            : tokens.statusOkSubtle,
        dotColor: oversized > 0 ? tokens.statusWarn : tokens.statusOk,
      );
    case BlinkSyncUiStatus.offlinePending:
      return _SyncStatusPresentation(
        icon: Icons.cloud_upload_outlined,
        label: '当前离线 · $pending 项待同步',
        semanticsLabel: '当前离线，本地安全保存 $pending 项待同步',
        foreground: tokens.statusWarn,
        background: tokens.statusWarnSubtle,
        dotColor: tokens.statusWarn,
      );
    case BlinkSyncUiStatus.peerAsleep:
      return _SyncStatusPresentation(
        icon: Icons.bedtime_outlined,
        label: pending > 0 ? '对端休眠（离线）· $pending 项待同步' : '对端休眠（当前离线）',
        semanticsLabel: '同步对端当前休眠或离线，$pending 项本地内容已安全排队',
        foreground: tokens.statusWarn,
        background: tokens.statusWarnSubtle,
        dotColor: tokens.statusWarn,
      );
    case BlinkSyncUiStatus.syncing:
      final via = sync.activeChannelLabel ?? '同步连接';
      return _SyncStatusPresentation(
        icon: Icons.sync_rounded,
        label: pending > 0 ? '同步中（经 $via，待同步 $pending 项）…' : '同步中（经 $via）…',
        semanticsLabel: '正在经 $via 同步',
        foreground: tokens.accentPrimary,
        background: tokens.accentSubtle,
        dotColor: tokens.accentPrimary,
      );
    case BlinkSyncUiStatus.conflictPending:
      return _SyncStatusPresentation(
        icon: Icons.compare_arrows_rounded,
        label: '$conflicts 条同步冲突待处理（已保留双方全文）',
        semanticsLabel: '存在 $conflicts 条同步冲突待处理，双方原文已完整保留',
        foreground: tokens.statusErr,
        background: tokens.statusErrSubtle,
        dotColor: tokens.statusErr,
      );
    case BlinkSyncUiStatus.deviceRevoked:
      return _SyncStatusPresentation(
        icon: Icons.gpp_bad_outlined,
        label: '设备同步权限已被取消 · 请重新配对',
        semanticsLabel: '设备同步权限已被取消，请前往多端同步设置重新配对',
        foreground: tokens.statusErr,
        background: tokens.statusErrSubtle,
        dotColor: tokens.statusErr,
      );
    case BlinkSyncUiStatus.channelMismatch:
      return _SyncStatusPresentation(
        icon: Icons.block_outlined,
        label: '数据通道或版本不匹配 · 已停止同步',
        semanticsLabel: '同步设备的数据通道或版本不匹配，已停止同步',
        foreground: tokens.statusErr,
        background: tokens.statusErrSubtle,
        dotColor: tokens.statusErr,
      );
    case BlinkSyncUiStatus.privacyBlocked:
      return _SyncStatusPresentation(
        icon: Icons.lock_outline_rounded,
        label: '私密内容不上传云端 · 仅等待局域网直连同步',
        semanticsLabel: '私密内容按隐私保护设置不上传云端，仅等待局域网直连同步',
        foreground: tokens.privacyPrivate,
        background: tokens.privacySubtle,
        dotColor: tokens.privacyPrivate,
      );
    case BlinkSyncUiStatus.error:
      return _SyncStatusPresentation(
        icon: Icons.error_outline_rounded,
        label: sync.lastErrorMessage ?? '同步遇到错误 · 本地内容已安全保存',
        semanticsLabel: sync.lastErrorMessage ?? '同步出错，本地内容已安全保存',
        foreground: tokens.statusErr,
        background: tokens.statusErrSubtle,
        dotColor: tokens.statusErr,
      );
  }
}
