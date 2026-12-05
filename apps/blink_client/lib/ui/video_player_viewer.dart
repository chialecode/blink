import 'dart:async';
import 'dart:math' as math;

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/media_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/file_info_viewer.dart';

/// Built-in strictly read-only (`INV-01`) Video Player opener
/// (`docs/ui.md` §4.5, `docs/design/file-vault.md` §11, `DEC-038` Plan D1).
///
/// Features:
/// - Centered video stage with hover/bottom control overlay
/// - Play/pause, progress scrubber + `mm:ss`, volume/mute, speed (`0.5x`–`2.0x`)
/// - Fullscreen overlay mode (`F` / button, `Esc` to exit)
/// - Same-folder previous/next switching & continuous playback (`连播`)
/// - `Space` toggles play/pause, `←`/`→` seek ±5s, `M` mutes
/// - Honest fallback (`INV-11`) with `用系统默认程序打开` on Linux or decode error
class BlinkVideoPlayerViewer extends StatefulWidget {
  const BlinkVideoPlayerViewer({
    required this.openerContext,
    this.mediaControllerFactory,
    this.initialPosition,
    super.key,
  });

  final FileOpenerContext openerContext;
  final BlinkMediaControllerFactory? mediaControllerFactory;
  final Duration? initialPosition;

  @override
  State<BlinkVideoPlayerViewer> createState() => _BlinkVideoPlayerViewerState();
}

class _BlinkVideoPlayerViewerState extends State<BlinkVideoPlayerViewer> {
  final FocusNode _focusNode = FocusNode();
  BlinkMediaController? _controller;
  bool _controllerInitialized = false;
  bool _hovered = false;
  bool _controlsPinnedVisible = true;
  bool _autoAdvanceNext = true;
  bool _isFullscreen = false;
  DialogRoute<void>? _fullscreenRoute;
  NavigatorState? _fullscreenNavigator;
  _FullscreenDetachToken? _fullscreenDetachToken;
  String? _handledCompletionFileId;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_controllerInitialized) {
      _controllerInitialized = true;
      _createAndOpenController();
    }
  }

  @override
  void didUpdateWidget(covariant BlinkVideoPlayerViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prev = oldWidget.openerContext.file;
    final next = widget.openerContext.file;
    if (prev.fileId != next.fileId ||
        prev.osRelPath != next.osRelPath ||
        prev.mtimeMs != next.mtimeMs ||
        prev.byteSize != next.byteSize) {
      _handledCompletionFileId = null;
      _openCurrentFile();
    }
  }

  void _createAndOpenController() {
    final factory =
        widget.mediaControllerFactory ??
        BlinkMediaControllerProvider.maybeOf(context) ??
        createPlatformBlinkMediaController;
    final ctrl = factory(isVideo: true);
    ctrl.addListener(_onMediaStateChanged);
    _controller = ctrl;
    _openCurrentFile();
  }

  void _openCurrentFile() {
    final ctrl = _controller;
    if (ctrl == null) {
      return;
    }
    unawaited(
      ctrl.openFile(
        widget.openerContext.diskFile,
        initialPosition: widget.initialPosition,
      ),
    );
  }

  void _onMediaStateChanged() {
    if (!mounted) {
      return;
    }
    final ctrl = _controller;
    if (ctrl == null) {
      return;
    }
    final state = ctrl.state;
    if (state.status == BlinkMediaStatus.completed &&
        _autoAdvanceNext &&
        _handledCompletionFileId != widget.openerContext.file.fileId) {
      final siblings = _siblingVideos;
      final idx = _currentSiblingIndex(siblings);
      if (idx >= 0 && idx + 1 < siblings.length) {
        _handledCompletionFileId = widget.openerContext.file.fileId;
        _closeFullscreenSynchronously();
        widget.openerContext.onOpenFile(siblings[idx + 1].fileId);
        return;
      }
    }
    setState(() {});
  }

  void _closeFullscreenSynchronously() {
    final token = _fullscreenDetachToken;
    final route = _fullscreenRoute;
    final nav = _fullscreenNavigator;
    _fullscreenDetachToken = null;
    _fullscreenRoute = null;
    _fullscreenNavigator = null;
    token?.detach();
    if (route != null && nav != null && route.isActive) {
      nav.removeRoute(route);
    }
    if (mounted && _isFullscreen) {
      setState(() => _isFullscreen = false);
    } else {
      _isFullscreen = false;
    }
  }

  @override
  void dispose() {
    final token = _fullscreenDetachToken;
    final route = _fullscreenRoute;
    final nav = _fullscreenNavigator;
    _fullscreenDetachToken = null;
    _fullscreenRoute = null;
    _fullscreenNavigator = null;
    _isFullscreen = false;
    token?.detach();
    if (route != null && nav != null && route.isActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) {
          nav.removeRoute(route);
        }
      });
    }
    _controller?.removeListener(_onMediaStateChanged);
    _controller?.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  List<VaultFileRecord> get _siblingVideos => widget.openerContext.siblingFiles
      .where((f) => f.kind == VaultFileKind.video && !f.isDeleted)
      .toList(growable: false);

  int _currentSiblingIndex(List<VaultFileRecord> siblings) =>
      siblings.indexWhere((f) => f.fileId == widget.openerContext.file.fileId);

  void _navigateSibling(int delta) {
    final siblings = _siblingVideos;
    if (siblings.length <= 1) {
      return;
    }
    final idx = _currentSiblingIndex(siblings);
    if (idx < 0) {
      return;
    }
    final nextIdx = (idx + delta + siblings.length) % siblings.length;
    _closeFullscreenSynchronously();
    widget.openerContext.onOpenFile(siblings[nextIdx].fileId);
  }

  void _seekRelative(Duration delta) {
    final ctrl = _controller;
    if (ctrl == null || !ctrl.state.isPlayable) {
      return;
    }
    unawaited(ctrl.seekTo(ctrl.state.position + delta));
  }

  Future<void> _enterFullscreen() async {
    final ctrl = _controller;
    if (_isFullscreen || ctrl == null || !ctrl.state.isPlayable) {
      return;
    }
    final nav = Navigator.of(context);
    final token = _FullscreenDetachToken();
    late final DialogRoute<void> route;
    route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      barrierColor: BlinkBrandColors.ground,
      useSafeArea: false,
      builder: (dialogContext) {
        return _FullscreenVideoOverlay(
          controller: ctrl,
          detachToken: token,
          title: pathBasename(widget.openerContext.file.relPath),
          siblings: _siblingVideos,
          siblingIndex: _currentSiblingIndex(_siblingVideos),
          onPrev: () => _navigateSibling(-1),
          onNext: () => _navigateSibling(1),
          onExit: _closeFullscreenSynchronously,
        );
      },
    );
    _fullscreenNavigator = nav;
    _fullscreenRoute = route;
    _fullscreenDetachToken = token;
    setState(() => _isFullscreen = true);
    try {
      await nav.push<void>(route);
    } finally {
      if (identical(_fullscreenRoute, route)) {
        _fullscreenRoute = null;
        _fullscreenNavigator = null;
        _fullscreenDetachToken = null;
      }
      token.detach();
      if (mounted && _isFullscreen) {
        setState(() => _isFullscreen = false);
      } else {
        _isFullscreen = false;
      }
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final ctrl = _controller;
    if (ctrl == null || !ctrl.state.isPlayable) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.space) {
      unawaited(ctrl.togglePlayPause());
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _seekRelative(const Duration(seconds: -5));
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      _seekRelative(const Duration(seconds: 5));
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyM) {
      unawaited(ctrl.toggleMute());
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyF && !_isFullscreen) {
      unawaited(_enterFullscreen());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final file = widget.openerContext.file;
    final ctrl = _controller;
    final state = ctrl?.state ?? const BlinkMediaState();
    final siblings = _siblingVideos;
    final siblingIdx = _currentSiblingIndex(siblings);

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) {
        if (!_focusNode.hasFocus) {
          _focusNode.requestFocus();
        }
      },
      child: Focus(
        focusNode: _focusNode,
        autofocus: true,
        onKeyEvent: _handleKeyEvent,
        child: ColoredBox(
          key: const Key('blink_video_player_viewer'),
          color: tokens.canvas,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                child: state.hasFailure
                    ? _buildErrorFallback(
                        tokens,
                        file,
                        state.errorMessage ?? '无法播放该视频文件。',
                      )
                    : state.status == BlinkMediaStatus.loading ||
                          state.status == BlinkMediaStatus.idle
                    ? _buildLoadingState(tokens)
                    : _buildVideoStage(
                        context,
                        tokens,
                        ctrl: ctrl!,
                        state: state,
                        siblings: siblings,
                        siblingIdx: siblingIdx,
                      ),
              ),
              _buildBottomToolbar(
                tokens,
                file,
                state: state,
                siblings: siblings,
                siblingIdx: siblingIdx,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLoadingState(BlinkColorTokens tokens) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(
            width: 26,
            height: 26,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: tokens.accentPrimary,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '正在加载视频…',
            style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
          ),
        ],
      ),
    );
  }

  Widget _buildVideoStage(
    BuildContext context,
    BlinkColorTokens tokens, {
    required BlinkMediaController ctrl,
    required BlinkMediaState state,
    required List<VaultFileRecord> siblings,
    required int siblingIdx,
  }) {
    final showControls = _hovered || _controlsPinnedVisible || !state.isPlaying;
    final canCycle = siblings.length > 1 && siblingIdx >= 0;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: ColoredBox(
        color: BlinkColorTokens.dark.canvas,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            Center(
              child: GestureDetector(
                onTap: () {
                  _focusNode.requestFocus();
                  setState(
                    () => _controlsPinnedVisible = !_controlsPinnedVisible,
                  );
                },
                child: ctrl.buildVideoSurface(context),
              ),
            ),
            if (widget.openerContext.isPrivate)
              Positioned(
                top: 12,
                right: 14,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: tokens.privacySubtle,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: tokens.privacyPrivate, width: 1),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(
                        Icons.lock_rounded,
                        size: 12,
                        color: tokens.privacyPrivate,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '私密视频',
                        style: BlinkTypography.badge(
                          color: tokens.privacyPrivate,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (showControls)
              Positioned(
                left: 16,
                right: 16,
                bottom: 14,
                child: _VideoControlBar(
                  controller: ctrl,
                  state: state,
                  canCycleSiblings: canCycle,
                  onPrevSibling: canCycle ? () => _navigateSibling(-1) : null,
                  onNextSibling: canCycle ? () => _navigateSibling(1) : null,
                  isFullscreen: false,
                  onToggleFullscreen: () => unawaited(_enterFullscreen()),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorFallback(
    BlinkColorTokens tokens,
    VaultFileRecord file,
    String reason,
  ) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Container(
            key: const Key('video_player_error_fallback'),
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(
              color: tokens.sidebar,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: tokens.borderHairline, width: 1),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(Icons.movie_outlined, size: 40, color: tokens.statusWarn),
                const SizedBox(height: 12),
                Text(
                  pathBasename(file.relPath),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: BlinkTypography.sectionHeading(tokens),
                ),
                const SizedBox(height: 8),
                Text(
                  reason,
                  key: const Key('video_player_error_reason'),
                  textAlign: TextAlign.center,
                  style: BlinkTypography.body(
                    tokens,
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: 18),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: <Widget>[
                    FilledButton.icon(
                      key: const Key('video_player_open_external_button'),
                      onPressed: () => unawaited(
                        widget.openerContext.onOpenWithDefaultApp(
                          file.osRelPath,
                        ),
                      ),
                      icon: const Icon(Icons.open_in_new_rounded, size: 16),
                      label: const Text('用系统默认程序打开'),
                    ),
                    OutlinedButton.icon(
                      key: const Key('video_player_reveal_external_button'),
                      onPressed: () => unawaited(
                        widget.openerContext.onRevealInSystemExplorer(
                          file.osRelPath,
                        ),
                      ),
                      icon: const Icon(Icons.folder_open_outlined, size: 16),
                      label: const Text('在系统资源管理器中显示'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomToolbar(
    BlinkColorTokens tokens,
    VaultFileRecord file, {
    required BlinkMediaState state,
    required List<VaultFileRecord> siblings,
    required int siblingIdx,
  }) {
    final dimText = state.videoSize != null
        ? '${state.videoSize!.width.round()} × ${state.videoSize!.height.round()} · '
        : '';
    final infoText = '$dimText${formatByteSize(file.byteSize)}';

    return Container(
      key: const Key('video_player_toolbar'),
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.movie_outlined, size: 15, color: tokens.textMuted),
          const SizedBox(width: 6),
          Text(
            infoText,
            style: BlinkTypography.metaLabel(
              tokens,
              color: tokens.textMuted,
            ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
          ),
          if (siblings.length > 1 && siblingIdx >= 0) ...<Widget>[
            const SizedBox(width: 10),
            Text(
              '${siblingIdx + 1}/${siblings.length}',
              key: const Key('video_player_sibling_counter'),
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.textSecondary,
              ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
            ),
            const SizedBox(width: 8),
            InkWell(
              key: const Key('video_player_auto_advance_toggle'),
              borderRadius: BorderRadius.circular(6),
              onTap: () => setState(() => _autoAdvanceNext = !_autoAdvanceNext),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: _autoAdvanceNext
                      ? tokens.accentSubtle
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: _autoAdvanceNext
                        ? tokens.accentPrimary
                        : tokens.borderHairline,
                  ),
                ),
                child: Text(
                  '连播',
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: _autoAdvanceNext
                        ? tokens.accentPrimary
                        : tokens.textMuted,
                  ),
                ),
              ),
            ),
          ],
          const Spacer(),
          BlinkOpenerSwitchButton(openerContext: widget.openerContext),
          const SizedBox(width: 4),
          PopupMenuButton<String>(
            key: const Key('video_player_more_button'),
            tooltip: '更多操作',
            padding: EdgeInsets.zero,
            style: IconButton.styleFrom(
              minimumSize: const Size(30, 30),
              fixedSize: const Size(30, 30),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            color: tokens.canvas,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(color: tokens.borderHairline, width: 1),
            ),
            icon: Icon(
              Icons.more_horiz_rounded,
              size: 17,
              color: tokens.textSecondary,
            ),
            onSelected: (action) {
              switch (action) {
                case 'copy_path':
                  unawaited(widget.openerContext.onCopyPath(file.osRelPath));
                case 'reveal_tree':
                  widget.openerContext.onRevealInTree(file.osRelPath);
                case 'reveal_os':
                  unawaited(
                    widget.openerContext.onRevealInSystemExplorer(
                      file.osRelPath,
                    ),
                  );
                case 'open_os':
                  unawaited(
                    widget.openerContext.onOpenWithDefaultApp(file.osRelPath),
                  );
                case 'history':
                  widget.openerContext.onOpenHistory?.call(file);
                case 'trash':
                  unawaited(widget.openerContext.onMoveToTrash(file.osRelPath));
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              const PopupMenuItem<String>(
                value: 'copy_path',
                child: Text('复制路径'),
              ),
              const PopupMenuItem<String>(
                value: 'reveal_tree',
                child: Text('在文件树中显示'),
              ),
              const PopupMenuItem<String>(
                value: 'reveal_os',
                child: Text('在系统资源管理器中显示'),
              ),
              const PopupMenuItem<String>(
                value: 'open_os',
                child: Text('用系统默认程序打开'),
              ),
              if (widget.openerContext.onOpenHistory != null)
                const PopupMenuItem<String>(
                  value: 'history',
                  child: Text('历史版本'),
                ),
              const PopupMenuDivider(),
              PopupMenuItem<String>(
                value: 'trash',
                child: Text(
                  '移入回收站',
                  style: BlinkTypography.body(tokens, color: tokens.statusErr),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _VideoControlBar extends StatelessWidget {
  const _VideoControlBar({
    required this.controller,
    required this.state,
    required this.canCycleSiblings,
    required this.onPrevSibling,
    required this.onNextSibling,
    required this.isFullscreen,
    required this.onToggleFullscreen,
  });

  final BlinkMediaController controller;
  final BlinkMediaState state;
  final bool canCycleSiblings;
  final VoidCallback? onPrevSibling;
  final VoidCallback? onNextSibling;
  final bool isFullscreen;
  final VoidCallback onToggleFullscreen;

  @override
  Widget build(BuildContext context) {
    final dark = BlinkColorTokens.dark;
    final totalMs = math.max(1, state.duration.inMilliseconds);
    final posMs = state.position.inMilliseconds.clamp(0, totalMs);

    return Container(
      key: const Key('video_player_controls'),
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
      decoration: BoxDecoration(
        color: dark.sidebar.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: dark.borderHairline, width: 1),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
              activeTrackColor: dark.accentPrimary,
              inactiveTrackColor: dark.borderHairline,
              thumbColor: dark.accentPrimary,
            ),
            child: Slider(
              key: const Key('video_player_seek_slider'),
              value: posMs.toDouble(),
              min: 0,
              max: totalMs.toDouble(),
              onChanged: (val) => unawaited(
                controller.seekTo(Duration(milliseconds: val.round())),
              ),
            ),
          ),
          Row(
            children: <Widget>[
              if (canCycleSiblings)
                IconButton(
                  key: const Key('video_player_prev_button'),
                  tooltip: '上一个视频',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 30,
                    minHeight: 30,
                  ),
                  onPressed: onPrevSibling,
                  icon: Icon(
                    Icons.skip_previous_rounded,
                    size: 19,
                    color: dark.textPrimary,
                  ),
                ),
              IconButton(
                key: const Key('video_player_play_pause_button'),
                tooltip: state.isPlaying ? '暂停 (Space)' : '播放 (Space)',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                onPressed: () => unawaited(controller.togglePlayPause()),
                icon: Icon(
                  state.isPlaying
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                  size: 22,
                  color: dark.textPrimary,
                ),
              ),
              if (canCycleSiblings)
                IconButton(
                  key: const Key('video_player_next_button'),
                  tooltip: '下一个视频',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 30,
                    minHeight: 30,
                  ),
                  onPressed: onNextSibling,
                  icon: Icon(
                    Icons.skip_next_rounded,
                    size: 19,
                    color: dark.textPrimary,
                  ),
                ),
              const SizedBox(width: 6),
              Text(
                '${formatMediaDuration(state.position)} / ${formatMediaDuration(state.duration)}',
                key: const Key('video_player_time_label'),
                style: BlinkTypography.metaLabel(
                  dark,
                  color: dark.textSecondary,
                ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
              ),
              const Spacer(),
              IconButton(
                key: const Key('video_player_mute_button'),
                tooltip: state.isMuted ? '取消静音 (M)' : '静音 (M)',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                onPressed: () => unawaited(controller.toggleMute()),
                icon: Icon(
                  state.isMuted || state.volume <= 0.001
                      ? Icons.volume_off_rounded
                      : Icons.volume_up_rounded,
                  size: 18,
                  color: dark.textSecondary,
                ),
              ),
              SizedBox(
                width: 82,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.5,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 5,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 10,
                    ),
                    activeTrackColor: dark.textPrimary,
                    inactiveTrackColor: dark.borderHairline,
                    thumbColor: dark.textPrimary,
                  ),
                  child: Slider(
                    key: const Key('video_player_volume_slider'),
                    value: state.isMuted ? 0.0 : state.volume.clamp(0.0, 1.0),
                    min: 0.0,
                    max: 1.0,
                    onChanged: (v) => unawaited(controller.setVolume(v)),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              PopupMenuButton<double>(
                key: const Key('video_player_speed_button'),
                tooltip: '播放倍速',
                color: dark.sidebar,
                surfaceTintColor: Colors.transparent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                  side: BorderSide(color: dark.borderHairline),
                ),
                onSelected: (speed) =>
                    unawaited(controller.setPlaybackSpeed(speed)),
                itemBuilder: (_) => <PopupMenuEntry<double>>[
                  for (final speed in kBlinkPlaybackSpeeds)
                    PopupMenuItem<double>(
                      key: Key('video_speed_$speed'),
                      value: speed,
                      child: Text(
                        '${speed}x',
                        style:
                            BlinkTypography.metaLabel(
                              dark,
                              color: (state.playbackSpeed - speed).abs() < 0.01
                                  ? dark.accentPrimary
                                  : dark.textPrimary,
                            ).copyWith(
                              fontFeatures: BlinkTypography.tabularFigures,
                            ),
                      ),
                    ),
                ],
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: dark.canvas,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: dark.borderHairline),
                  ),
                  child: Text(
                    '${state.playbackSpeed}x',
                    key: const Key('video_player_speed_label'),
                    style: BlinkTypography.metaLabel(
                      dark,
                      color: dark.textPrimary,
                    ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                key: const Key('video_player_fullscreen_button'),
                tooltip: isFullscreen ? '退出全屏 (Esc)' : '全屏 (F)',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                onPressed: onToggleFullscreen,
                icon: Icon(
                  isFullscreen
                      ? Icons.fullscreen_exit_rounded
                      : Icons.fullscreen_rounded,
                  size: 19,
                  color: dark.textPrimary,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _FullscreenDetachToken {
  bool isDetached = false;
  VoidCallback? _onDetach;

  void attach(VoidCallback onDetach) {
    if (isDetached) {
      onDetach();
      return;
    }
    _onDetach = onDetach;
  }

  void clearAttachment() {
    _onDetach = null;
  }

  void detach() {
    if (isDetached) {
      return;
    }
    isDetached = true;
    final cb = _onDetach;
    _onDetach = null;
    cb?.call();
  }
}

class _FullscreenVideoOverlay extends StatefulWidget {
  const _FullscreenVideoOverlay({
    required this.controller,
    required this.detachToken,
    required this.title,
    required this.siblings,
    required this.siblingIndex,
    required this.onPrev,
    required this.onNext,
    required this.onExit,
  });

  final BlinkMediaController controller;
  final _FullscreenDetachToken detachToken;
  final String title;
  final List<VaultFileRecord> siblings;
  final int siblingIndex;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final VoidCallback onExit;

  @override
  State<_FullscreenVideoOverlay> createState() =>
      _FullscreenVideoOverlayState();
}

class _FullscreenVideoOverlayState extends State<_FullscreenVideoOverlay> {
  final FocusNode _focusNode = FocusNode();
  bool _detached = false;

  @override
  void initState() {
    super.initState();
    _detached = widget.detachToken.isDetached;
    if (!_detached) {
      widget.controller.addListener(_onChanged);
      widget.detachToken.attach(_onDetached);
    }
  }

  void _onDetached() {
    if (_detached) {
      return;
    }
    _detached = true;
    widget.controller.removeListener(_onChanged);
  }

  void _onChanged() {
    if (mounted && !_detached) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    widget.detachToken.clearAttachment();
    if (!_detached) {
      widget.controller.removeListener(_onChanged);
    }
    _focusNode.dispose();
    super.dispose();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (_detached || event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape ||
        event.logicalKey == LogicalKeyboardKey.keyF) {
      widget.onExit();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.space) {
      unawaited(widget.controller.togglePlayPause());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    if (_detached || widget.detachToken.isDetached) {
      return const SizedBox.shrink();
    }
    final dark = BlinkColorTokens.dark;
    final canCycle = widget.siblings.length > 1 && widget.siblingIndex >= 0;

    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: _handleKey,
      child: Material(
        key: const Key('video_player_fullscreen_overlay'),
        color: dark.canvas,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            Center(child: widget.controller.buildVideoSurface(context)),
            Positioned(
              top: 14,
              left: 16,
              right: 16,
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BlinkTypography.sectionHeading(dark),
                    ),
                  ),
                  IconButton(
                    key: const Key('video_player_exit_fullscreen_button'),
                    tooltip: '退出全屏 (Esc)',
                    onPressed: widget.onExit,
                    icon: Icon(Icons.close_rounded, color: dark.textPrimary),
                  ),
                ],
              ),
            ),
            Positioned(
              left: 20,
              right: 20,
              bottom: 20,
              child: _VideoControlBar(
                controller: widget.controller,
                state: widget.controller.state,
                canCycleSiblings: canCycle,
                onPrevSibling: canCycle ? widget.onPrev : null,
                onNextSibling: canCycle ? widget.onNext : null,
                isFullscreen: true,
                onToggleFullscreen: widget.onExit,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
