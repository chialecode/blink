import 'dart:async';
import 'dart:math' as math;

import 'package:blink_core/blink_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/file_workspace_controller.dart';
import 'package:blink_client/application/media_controller.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/file_info_viewer.dart';

/// Built-in strictly read-only (`INV-01`) Audio Player opener
/// (`docs/ui.md` §4.5, `docs/design/file-vault.md` §11, `DEC-038` Plan D1).
///
/// Features:
/// - Centered editorial playback card (filename, progress, speed `0.5x`–`2.0x`)
/// - `@t[mm:ss]` timestamp jump input + one-click copy of current `@t[mm:ss]`
/// - Same-folder previous/next audio switching
/// - Space toggles play/pause (when not typing in timestamp input)
/// - Honest fallback (`INV-11`) with `用系统默认程序打开` on Linux or decode error
class BlinkAudioPlayerViewer extends StatefulWidget {
  const BlinkAudioPlayerViewer({
    required this.openerContext,
    this.mediaControllerFactory,
    this.initialPosition,
    this.initialTimestamp,
    super.key,
  });

  final FileOpenerContext openerContext;
  final BlinkMediaControllerFactory? mediaControllerFactory;
  final Duration? initialPosition;

  /// Optional BFM `@t[mm:ss]` string parsed into an initial seek target.
  final String? initialTimestamp;

  @override
  State<BlinkAudioPlayerViewer> createState() => _BlinkAudioPlayerViewerState();
}

class _BlinkAudioPlayerViewerState extends State<BlinkAudioPlayerViewer> {
  final FocusNode _viewerFocusNode = FocusNode();
  final FocusNode _timestampFocusNode = FocusNode();
  final TextEditingController _timestampController = TextEditingController();

  BlinkMediaController? _controller;
  bool _controllerInitialized = false;
  String? _timestampError;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_controllerInitialized) {
      _controllerInitialized = true;
      _createAndOpenController();
    }
  }

  @override
  void didUpdateWidget(covariant BlinkAudioPlayerViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prev = oldWidget.openerContext.file;
    final next = widget.openerContext.file;
    if (prev.fileId != next.fileId ||
        prev.osRelPath != next.osRelPath ||
        prev.mtimeMs != next.mtimeMs ||
        prev.byteSize != next.byteSize) {
      _timestampError = null;
      _openCurrentFile();
    } else if (oldWidget.initialPosition != widget.initialPosition ||
        oldWidget.initialTimestamp != widget.initialTimestamp) {
      final target = _resolveInitialPosition();
      if (target != null) {
        unawaited(_controller?.seekTo(target));
      }
    }
  }

  Duration? _resolveInitialPosition() {
    if (widget.initialPosition != null) {
      return widget.initialPosition;
    }
    if (widget.initialTimestamp != null) {
      return parseBlinkTimestamp(widget.initialTimestamp!);
    }
    return null;
  }

  void _createAndOpenController() {
    final factory =
        widget.mediaControllerFactory ??
        BlinkMediaControllerProvider.maybeOf(context) ??
        createPlatformBlinkMediaController;
    final ctrl = factory(isVideo: false);
    ctrl.addListener(_onMediaChanged);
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
        initialPosition: _resolveInitialPosition(),
      ),
    );
  }

  void _onMediaChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _controller?.removeListener(_onMediaChanged);
    _controller?.dispose();
    _timestampController.dispose();
    _timestampFocusNode.dispose();
    _viewerFocusNode.dispose();
    super.dispose();
  }

  List<VaultFileRecord> get _siblingAudios => widget.openerContext.siblingFiles
      .where((f) => f.kind == VaultFileKind.audio && !f.isDeleted)
      .toList(growable: false);

  int _currentSiblingIndex(List<VaultFileRecord> siblings) =>
      siblings.indexWhere((f) => f.fileId == widget.openerContext.file.fileId);

  void _navigateSibling(int delta) {
    final siblings = _siblingAudios;
    if (siblings.length <= 1) {
      return;
    }
    final idx = _currentSiblingIndex(siblings);
    if (idx < 0) {
      return;
    }
    final nextIdx = (idx + delta + siblings.length) % siblings.length;
    widget.openerContext.onOpenFile(siblings[nextIdx].fileId);
  }

  void _jumpToTimestampInput() {
    final ctrl = _controller;
    if (ctrl == null || !ctrl.state.isPlayable) {
      return;
    }
    final parsed = parseBlinkTimestamp(_timestampController.text);
    if (parsed == null) {
      setState(() {
        _timestampError = '时间点格式无效，请输入如 @t[01:30] 或 01:30';
      });
      return;
    }
    setState(() {
      _timestampError = null;
    });
    unawaited(ctrl.seekTo(parsed));
  }

  Future<void> _copyCurrentTimestamp() async {
    final ctrl = _controller;
    if (ctrl == null) {
      return;
    }
    final tag = formatBlinkTimestampTag(ctrl.state.position);
    await Clipboard.setData(ClipboardData(text: tag));
    widget.openerContext.onNotifyBanner('已复制时间戳 $tag');
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || _timestampFocusNode.hasFocus) {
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
      unawaited(ctrl.seekTo(ctrl.state.position - const Duration(seconds: 10)));
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      unawaited(ctrl.seekTo(ctrl.state.position + const Duration(seconds: 10)));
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
    final siblings = _siblingAudios;
    final siblingIdx = _currentSiblingIndex(siblings);

    return Focus(
      focusNode: _viewerFocusNode,
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => _viewerFocusNode.requestFocus(),
        child: ColoredBox(
          key: const Key('blink_audio_player_viewer'),
          color: tokens.canvas,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                child: state.hasFailure
                    ? _buildErrorFallback(
                        tokens,
                        file,
                        state.errorMessage ?? '无法播放该音频文件。',
                      )
                    : state.status == BlinkMediaStatus.loading ||
                          state.status == BlinkMediaStatus.idle
                    ? _buildLoadingState(tokens)
                    : _buildAudioCard(
                        context,
                        tokens,
                        file: file,
                        ctrl: ctrl!,
                        state: state,
                        siblings: siblings,
                        siblingIdx: siblingIdx,
                      ),
              ),
              _buildBottomToolbar(
                tokens,
                file,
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
            '正在加载音频…',
            style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
          ),
        ],
      ),
    );
  }

  Widget _buildAudioCard(
    BuildContext context,
    BlinkColorTokens tokens, {
    required VaultFileRecord file,
    required BlinkMediaController ctrl,
    required BlinkMediaState state,
    required List<VaultFileRecord> siblings,
    required int siblingIdx,
  }) {
    final baseName = pathBasename(file.relPath);
    final folder = FileWorkspaceController.parentFolderOf(file.relPath);
    final canCycle = siblings.length > 1 && siblingIdx >= 0;
    final totalMs = math.max(1, state.duration.inMilliseconds);
    final posMs = state.position.inMilliseconds.clamp(0, totalMs);

    return SingleChildScrollView(
      padding: const EdgeInsets.all(28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Container(
            key: const Key('audio_player_card'),
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: tokens.sidebar,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: tokens.borderHairline, width: 1),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Container(
                      width: 52,
                      height: 52,
                      decoration: BoxDecoration(
                        color: tokens.accentSubtle,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: tokens.borderHairline,
                          width: 1,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.audiotrack_rounded,
                        size: 28,
                        color: tokens.accentPrimary,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            baseName,
                            key: const Key('audio_player_title'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: BlinkTypography.heroHeading(tokens),
                          ),
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: <Widget>[
                              Text(
                                '${folder.isEmpty ? "根目录" : folder} · ${formatByteSize(file.byteSize)}',
                                style:
                                    BlinkTypography.metaLabel(
                                      tokens,
                                      color: tokens.textSecondary,
                                    ).copyWith(
                                      fontFeatures:
                                          BlinkTypography.tabularFigures,
                                    ),
                              ),
                              if (widget.openerContext.isPrivate)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: tokens.privacySubtle,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    '私密音频',
                                    style: BlinkTypography.badge(
                                      color: tokens.privacyPrivate,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                Slider(
                  key: const Key('audio_player_seek_slider'),
                  value: posMs.toDouble(),
                  min: 0,
                  max: totalMs.toDouble(),
                  onChanged: (val) => unawaited(
                    ctrl.seekTo(Duration(milliseconds: val.round())),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: <Widget>[
                      Text(
                        formatMediaDuration(state.position),
                        key: const Key('audio_player_position_label'),
                        style:
                            BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.textSecondary,
                            ).copyWith(
                              fontFeatures: BlinkTypography.tabularFigures,
                            ),
                      ),
                      Text(
                        formatMediaDuration(state.duration),
                        key: const Key('audio_player_duration_label'),
                        style:
                            BlinkTypography.metaLabel(
                              tokens,
                              color: tokens.textMuted,
                            ).copyWith(
                              fontFeatures: BlinkTypography.tabularFigures,
                            ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    if (canCycle)
                      IconButton(
                        key: const Key('audio_player_prev_button'),
                        tooltip: '上一首',
                        onPressed: () => _navigateSibling(-1),
                        icon: Icon(
                          Icons.skip_previous_rounded,
                          color: tokens.textSecondary,
                        ),
                      ),
                    IconButton(
                      key: const Key('audio_player_rewind_button'),
                      tooltip: '快退 10 秒',
                      onPressed: () => unawaited(
                        ctrl.seekTo(
                          state.position - const Duration(seconds: 10),
                        ),
                      ),
                      icon: Icon(
                        Icons.replay_10_rounded,
                        color: tokens.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const Key('audio_player_play_pause_button'),
                      style: FilledButton.styleFrom(
                        shape: const CircleBorder(),
                        padding: const EdgeInsets.all(14),
                        minimumSize: const Size(52, 52),
                      ),
                      onPressed: () => unawaited(ctrl.togglePlayPause()),
                      child: Icon(
                        state.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        size: 26,
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      key: const Key('audio_player_forward_button'),
                      tooltip: '快进 10 秒',
                      onPressed: () => unawaited(
                        ctrl.seekTo(
                          state.position + const Duration(seconds: 10),
                        ),
                      ),
                      icon: Icon(
                        Icons.forward_10_rounded,
                        color: tokens.textSecondary,
                      ),
                    ),
                    if (canCycle)
                      IconButton(
                        key: const Key('audio_player_next_button'),
                        tooltip: '下一首',
                        onPressed: () => _navigateSibling(1),
                        icon: Icon(
                          Icons.skip_next_rounded,
                          color: tokens.textSecondary,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  children: <Widget>[
                    PopupMenuButton<double>(
                      key: const Key('audio_player_speed_button'),
                      tooltip: '播放倍速',
                      color: tokens.canvas,
                      surfaceTintColor: Colors.transparent,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                        side: BorderSide(color: tokens.borderHairline),
                      ),
                      onSelected: (speed) =>
                          unawaited(ctrl.setPlaybackSpeed(speed)),
                      itemBuilder: (_) => <PopupMenuEntry<double>>[
                        for (final speed in kBlinkPlaybackSpeeds)
                          PopupMenuItem<double>(
                            key: Key('audio_speed_$speed'),
                            value: speed,
                            child: Text(
                              '${speed}x',
                              style:
                                  BlinkTypography.metaLabel(
                                    tokens,
                                    color:
                                        (state.playbackSpeed - speed).abs() <
                                            0.01
                                        ? tokens.accentPrimary
                                        : tokens.textPrimary,
                                  ).copyWith(
                                    fontFeatures:
                                        BlinkTypography.tabularFigures,
                                  ),
                            ),
                          ),
                      ],
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.canvas,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: tokens.borderHairline),
                        ),
                        child: Text(
                          '倍速 ${state.playbackSpeed}x',
                          key: const Key('audio_player_speed_label'),
                          style:
                              BlinkTypography.metaLabel(
                                tokens,
                                color: tokens.textPrimary,
                              ).copyWith(
                                fontFeatures: BlinkTypography.tabularFigures,
                              ),
                        ),
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      key: const Key('audio_player_mute_button'),
                      tooltip: state.isMuted ? '取消静音' : '静音',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => unawaited(ctrl.toggleMute()),
                      icon: Icon(
                        state.isMuted || state.volume <= 0.001
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        size: 18,
                        color: tokens.textSecondary,
                      ),
                    ),
                    SizedBox(
                      width: 100,
                      child: Slider(
                        key: const Key('audio_player_volume_slider'),
                        value: state.isMuted
                            ? 0.0
                            : state.volume.clamp(0.0, 1.0),
                        min: 0.0,
                        max: 1.0,
                        onChanged: (v) => unawaited(ctrl.setVolume(v)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Divider(height: 1, color: tokens.borderHairline),
                const SizedBox(height: 14),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        key: const Key('audio_timestamp_jump_input'),
                        focusNode: _timestampFocusNode,
                        controller: _timestampController,
                        style: BlinkTypography.monoValue(tokens),
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: '跳转时间点，如 @t[01:30]',
                          errorText: _timestampError,
                          filled: true,
                          fillColor: tokens.canvas,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                            borderSide: BorderSide(
                              color: tokens.borderHairline,
                            ),
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                        ),
                        onSubmitted: (_) => _jumpToTimestampInput(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      key: const Key('audio_timestamp_jump_button'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 34),
                      ),
                      onPressed: _jumpToTimestampInput,
                      child: const Text('跳转'),
                    ),
                    const SizedBox(width: 6),
                    OutlinedButton.icon(
                      key: const Key('audio_copy_timestamp_button'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 34),
                      ),
                      onPressed: () => unawaited(_copyCurrentTimestamp()),
                      icon: const Icon(Icons.schedule_rounded, size: 15),
                      label: const Text('复制时间'),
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
            key: const Key('audio_player_error_fallback'),
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(
              color: tokens.sidebar,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: tokens.borderHairline, width: 1),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.audiotrack_rounded,
                  size: 40,
                  color: tokens.statusWarn,
                ),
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
                  key: const Key('audio_player_error_reason'),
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
                      key: const Key('audio_player_open_external_button'),
                      onPressed: () => unawaited(
                        widget.openerContext.onOpenWithDefaultApp(
                          file.osRelPath,
                        ),
                      ),
                      icon: const Icon(Icons.open_in_new_rounded, size: 16),
                      label: const Text('用系统默认程序打开'),
                    ),
                    OutlinedButton.icon(
                      key: const Key('audio_player_reveal_external_button'),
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
    required List<VaultFileRecord> siblings,
    required int siblingIdx,
  }) {
    return Container(
      key: const Key('audio_player_toolbar'),
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.audiotrack_rounded, size: 15, color: tokens.textMuted),
          const SizedBox(width: 6),
          Text(
            '只读播放 · ${formatByteSize(file.byteSize)}',
            style: BlinkTypography.metaLabel(
              tokens,
              color: tokens.textMuted,
            ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
          ),
          if (siblings.length > 1 && siblingIdx >= 0) ...<Widget>[
            const SizedBox(width: 10),
            Text(
              '${siblingIdx + 1}/${siblings.length}',
              key: const Key('audio_player_sibling_counter'),
              style: BlinkTypography.metaLabel(
                tokens,
                color: tokens.textSecondary,
              ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
            ),
          ],
          const Spacer(),
          BlinkOpenerSwitchButton(openerContext: widget.openerContext),
          const SizedBox(width: 4),
          PopupMenuButton<String>(
            key: const Key('audio_player_more_button'),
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
