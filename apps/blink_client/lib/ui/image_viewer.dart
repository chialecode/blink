import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:blink_core/blink_core.dart';
import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/path_utils.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/file_info_viewer.dart';

/// Built-in strictly read-only (`INV-01`) Image Viewer (`docs/ui.md` §4.5).
///
/// Features:
/// - Centered [InteractiveViewer] with scroll-wheel/pinch zoom & pan
/// - Fit-to-window (`适应`) and 1:1 actual size (`原始大小`) controls + zoom `%`
/// - Same-folder previous/next image switching (`←` / `→` keyboard & buttons)
/// - View-only 90° clockwise rotation (never mutates the original file on disk)
/// - Natural pixel dimensions (`W × H`) and byte size readout
/// - Honest decode/missing/unsupported error fallback (`INV-11`) with
///   `用系统默认程序打开`
/// - `40px` bottom toolbar matching [BlinkMarkdownEditor]
class BlinkImageViewer extends StatefulWidget {
  const BlinkImageViewer({required this.openerContext, super.key});

  final FileOpenerContext openerContext;

  @override
  State<BlinkImageViewer> createState() => _BlinkImageViewerState();
}

class _BlinkImageViewerState extends State<BlinkImageViewer> {
  static const double _minScale = 0.1;
  static const double _maxScale = 8.0;
  static const double _canvasPadding = 20.0;
  static const int _maxInMemoryBytes = 64 * 1024 * 1024;
  static const int _maxSvgBytes = 5 * 1024 * 1024;
  static const int _svgIsolateThresholdBytes = 128 * 1024;
  static const Duration _svgSanitizeTimeout = Duration(seconds: 3);

  final TransformationController _transformController =
      TransformationController();
  final FocusNode _viewerFocusNode = FocusNode();

  ImageProvider? _imageProvider;
  ImageStream? _imageStream;
  ImageStreamListener? _imageStreamListener;
  String? _sanitizedSvg;
  bool _svgSanitizedWithWarnings = false;
  bool _isLoadingSvg = false;
  int _loadGeneration = 0;

  int _quarterTurns = 0;
  double _currentScale = 1.0;
  Size? _naturalSize;
  Size _viewportSize = Size.zero;
  String? _loadError;
  bool _isActualSize = false;

  @override
  void initState() {
    super.initState();
    _transformController.addListener(_onTransformChanged);
    _loadCurrentImage();
  }

  @override
  void didUpdateWidget(covariant BlinkImageViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prev = oldWidget.openerContext.file;
    final next = widget.openerContext.file;
    if (prev.fileId != next.fileId ||
        prev.osRelPath != next.osRelPath ||
        prev.mtimeMs != next.mtimeMs ||
        prev.byteSize != next.byteSize) {
      _quarterTurns = 0;
      _isActualSize = false;
      _transformController.value = Matrix4.identity();
      _currentScale = 1.0;
      _loadCurrentImage();
    }
  }

  @override
  void dispose() {
    _detachImageStream();
    _transformController.removeListener(_onTransformChanged);
    _transformController.dispose();
    _viewerFocusNode.dispose();
    super.dispose();
  }

  void _onTransformChanged() {
    final scale = _transformController.value.getMaxScaleOnAxis();
    if ((scale - _currentScale).abs() > 0.005 && mounted) {
      setState(() {
        _currentScale = scale;
      });
    }
  }

  void _detachImageStream() {
    if (_imageStream != null && _imageStreamListener != null) {
      _imageStream!.removeListener(_imageStreamListener!);
    }
    _imageStream = null;
    _imageStreamListener = null;
  }

  void _loadCurrentImage() {
    _loadGeneration++;
    final generation = _loadGeneration;
    _detachImageStream();
    _imageProvider = null;
    _sanitizedSvg = null;
    _svgSanitizedWithWarnings = false;
    _isLoadingSvg = false;
    _naturalSize = null;
    _loadError = null;

    final file = widget.openerContext.file;
    final diskFile = widget.openerContext.diskFile;
    final ext = pathExtension(file.osRelPath).toLowerCase();

    if (!diskFile.existsSync()) {
      _loadError = '磁盘上找不到该图片文件，可能已被移动或删除。';
      return;
    }

    if (ext == '.svg') {
      _loadSvgImage(diskFile, generation: generation);
      return;
    }

    try {
      final length = diskFile.lengthSync();
      if (length == 0) {
        _loadError = '图片文件为空（0 字节），无法解码预览。';
        return;
      }
      if (length <= _maxInMemoryBytes) {
        // Read bytes cleanly so Windows does not hold an open file handle on
        // the image file during rename/move/trash operations (`INV-01` read-only).
        final bytes = diskFile.readAsBytesSync();
        _imageProvider = MemoryImage(bytes);
      } else {
        _imageProvider = FileImage(diskFile);
      }
    } on FileSystemException catch (error) {
      _loadError = '读取图片失败：${error.message}';
      return;
    }

    final provider = _imageProvider!;
    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (ImageInfo info, bool _) {
        final w = info.image.width.toDouble();
        final h = info.image.height.toDouble();
        if (mounted && generation == _loadGeneration) {
          setState(() {
            _naturalSize = Size(w, h);
            _loadError = null;
          });
        }
      },
      onError: (Object error, StackTrace? _) {
        if (mounted && generation == _loadGeneration) {
          final isHeifOrAvif =
              ext == '.heic' || ext == '.heif' || ext == '.avif';
          setState(() {
            _loadError = isHeifOrAvif
                ? '无法解码该 ${ext.substring(1).toUpperCase()} 图片（当前系统可能缺少对应图像扩展或文件已损坏），可使用系统默认程序打开查看。'
                : '无法解码该图片，文件可能已损坏或格式不受支持。';
          });
        }
      },
    );
    stream.addListener(listener);
    _imageStream = stream;
    _imageStreamListener = listener;
  }

  void _loadSvgImage(File diskFile, {required int generation}) {
    try {
      final length = diskFile.lengthSync();
      if (length <= 0) {
        _loadError = 'SVG 矢量图文件为空（0 字节），无法内嵌预览，可使用系统默认程序打开查看。';
        return;
      }
      if (length > _maxSvgBytes) {
        _loadError = 'SVG 矢量图体积超过 5 MiB 安全上限，已拦截内嵌预览，可使用系统默认程序打开查看。';
        return;
      }
      final rawSvg = diskFile.readAsStringSync();
      if (length < _svgIsolateThresholdBytes) {
        _applySvgSanitizeResult(sanitizeStandaloneSvg(rawSvg));
        return;
      }
      _isLoadingSvg = true;
      unawaited(
        Isolate.run<StandaloneSvgSanitizeResult>(
              () => sanitizeStandaloneSvg(rawSvg),
            )
            .timeout(_svgSanitizeTimeout)
            .then((result) {
              if (!mounted || generation != _loadGeneration) {
                return;
              }
              setState(() {
                _isLoadingSvg = false;
                _applySvgSanitizeResult(result);
              });
            })
            .catchError((Object error) {
              if (!mounted || generation != _loadGeneration) {
                return;
              }
              setState(() {
                _isLoadingSvg = false;
                _loadError = error is TimeoutException
                    ? 'SVG 矢量图过于复杂（净化超时 3 秒），已拦截内嵌预览，可使用系统默认程序打开查看。'
                    : 'SVG 矢量图净化失败，无法内嵌预览，可使用系统默认程序打开查看。';
              });
            }),
      );
    } on FileSystemException catch (error) {
      _loadError = '读取 SVG 文件失败：${error.message}';
    } catch (_) {
      _loadError = 'SVG 文件编码无效或已损坏，无法内嵌预览，可使用系统默认程序打开查看。';
    }
  }

  void _applySvgSanitizeResult(StandaloneSvgSanitizeResult result) {
    if (result.isBlocked) {
      _loadError =
          '${result.blockReason ?? "SVG 未通过安全检查，已拦截内嵌预览。"} 可使用系统默认程序打开查看。';
      return;
    }
    if (!result.hasDrawableContent || result.svg.isEmpty) {
      _loadError = '该 SVG 矢量图为空或无可绘制内容，无法内嵌预览，可使用系统默认程序打开查看。';
      return;
    }
    _sanitizedSvg = result.svg;
    _svgSanitizedWithWarnings = result.hasErrors;
    if (result.intrinsicWidth != null && result.intrinsicHeight != null) {
      _naturalSize = Size(result.intrinsicWidth!, result.intrinsicHeight!);
    } else {
      _naturalSize = const Size(480, 480);
    }
    _loadError = null;
  }

  List<VaultFileRecord> get _siblingImages => widget.openerContext.siblingFiles
      .where((f) => f.kind == VaultFileKind.image && !f.isDeleted)
      .toList(growable: false);

  int _currentSiblingIndex(List<VaultFileRecord> siblings) {
    final activeId = widget.openerContext.file.fileId;
    return siblings.indexWhere((f) => f.fileId == activeId);
  }

  void _navigateSibling(int delta) {
    final siblings = _siblingImages;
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

  void _fitToWindow() {
    _isActualSize = false;
    _transformController.value = Matrix4.identity();
    setState(() {
      _currentScale = 1.0;
    });
  }

  double _computeFitScale() {
    final natural = _naturalSize;
    if (natural == null ||
        natural.width <= 0 ||
        natural.height <= 0 ||
        _viewportSize.width <= 0 ||
        _viewportSize.height <= 0) {
      return 1.0;
    }
    final availW = math.max(1.0, _viewportSize.width - _canvasPadding * 2);
    final availH = math.max(1.0, _viewportSize.height - _canvasPadding * 2);
    final rotated = _quarterTurns.isOdd;
    final imgW = rotated ? natural.height : natural.width;
    final imgH = rotated ? natural.width : natural.height;
    return math.min(1.0, math.min(availW / imgW, availH / imgH));
  }

  void _setActualSize() {
    final fitScale = _computeFitScale();
    final targetScale = fitScale <= 0 ? 1.0 : (1.0 / fitScale);
    _setScale(targetScale.clamp(_minScale, _maxScale));
    setState(() => _isActualSize = true);
  }

  void _zoomByFactor(double factor) {
    _isActualSize = false;
    final next = (_currentScale * factor).clamp(_minScale, _maxScale);
    _setScale(next);
  }

  void _setScale(double targetScale) {
    final clamped = targetScale.clamp(_minScale, _maxScale);
    final cx = _viewportSize.width / 2;
    final cy = _viewportSize.height / 2;
    final matrix = Matrix4.identity()
      ..translateByDouble(cx, cy, 0, 1)
      ..scaleByDouble(clamped, clamped, 1, 1)
      ..translateByDouble(-cx, -cy, 0, 1);
    _transformController.value = matrix;
    setState(() {
      _currentScale = clamped;
    });
  }

  void _rotateClockwise() {
    setState(() {
      _quarterTurns = (_quarterTurns + 1) % 4;
    });
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _navigateSibling(-1);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      _navigateSibling(1);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.equal ||
        event.logicalKey == LogicalKeyboardKey.add) {
      _zoomByFactor(1.25);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.minus) {
      _zoomByFactor(0.8);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.digit0) {
      _fitToWindow();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  int get _displayZoomPercent {
    final fitScale = _computeFitScale();
    return (_currentScale * fitScale * 100).round().clamp(1, 9999);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BlinkColorTokens.of(context);
    final file = widget.openerContext.file;
    final siblings = _siblingImages;
    final siblingIdx = _currentSiblingIndex(siblings);

    return Focus(
      focusNode: _viewerFocusNode,
      autofocus: false,
      onKeyEvent: _handleKeyEvent,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => _viewerFocusNode.requestFocus(),
        child: ColoredBox(
          key: const Key('blink_image_viewer'),
          color: tokens.canvas,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                child: _loadError != null
                    ? _buildErrorFallback(context, tokens, file, _loadError!)
                    : _buildImageCanvas(tokens, file),
              ),
              _buildBottomToolbar(
                context,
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

  Widget _buildImageCanvas(BlinkColorTokens tokens, VaultFileRecord file) {
    if (_isLoadingSvg) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: tokens.accentPrimary,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              '正在安全净化 SVG 矢量图…',
              style: BlinkTypography.metaLabel(tokens, color: tokens.textMuted),
            ),
          ],
        ),
      );
    }

    final provider = _imageProvider;
    final sanitizedSvg = _sanitizedSvg;
    if (provider == null && sanitizedSvg == null) {
      return _buildErrorFallback(context, tokens, file, '无法载入该图片。');
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        _viewportSize = Size(constraints.maxWidth, constraints.maxHeight);
        final Widget mediaWidget;
        if (sanitizedSvg != null) {
          mediaWidget = SvgPicture.string(
            sanitizedSvg,
            key: const Key('image_viewer_svg_picture'),
            width: _naturalSize?.width,
            height: _naturalSize?.height,
            fit: BoxFit.contain,
            errorBuilder: (context, error, _) {
              return _buildInlineDecodeError(
                tokens,
                file,
                '无法渲染该 SVG 矢量图，可能包含不受支持的高级特性或已损坏，可使用系统默认程序打开查看。',
              );
            },
          );
        } else {
          mediaWidget = Image(
            key: ValueKey<String>(
              '${file.fileId}_${file.mtimeMs}_${file.byteSize}',
            ),
            image: provider!,
            fit: BoxFit.contain,
            gaplessPlayback: false,
            errorBuilder: (context, error, _) {
              return _buildInlineDecodeError(
                tokens,
                file,
                '无法解码该图片，文件可能已损坏或格式不受支持。',
              );
            },
          );
        }

        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            InteractiveViewer(
              key: const Key('image_viewer_interactive'),
              transformationController: _transformController,
              minScale: _minScale,
              maxScale: _maxScale,
              boundaryMargin: const EdgeInsets.all(240),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(_canvasPadding),
                  child: RotatedBox(
                    key: ValueKey<int>(_quarterTurns),
                    quarterTurns: _quarterTurns,
                    child: mediaWidget,
                  ),
                ),
              ),
            ),
            if (widget.openerContext.isPrivate || _svgSanitizedWithWarnings)
              Positioned(
                top: 12,
                right: 14,
                child: Wrap(
                  spacing: 8,
                  children: <Widget>[
                    if (_svgSanitizedWithWarnings)
                      Container(
                        key: const Key('image_viewer_svg_sanitized_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.statusWarnSubtle,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: tokens.statusWarn,
                            width: 1,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(
                              Icons.shield_outlined,
                              size: 12,
                              color: tokens.statusWarn,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '已净化不安全内容',
                              style: BlinkTypography.badge(
                                color: tokens.statusWarn,
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (widget.openerContext.isPrivate)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.privacySubtle,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: tokens.privacyPrivate,
                            width: 1,
                          ),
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
                              '私密图片',
                              style: BlinkTypography.badge(
                                color: tokens.privacyPrivate,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildInlineDecodeError(
    BlinkColorTokens tokens,
    VaultFileRecord file,
    String reason,
  ) {
    return _buildErrorFallbackCard(tokens, file, reason);
  }

  Widget _buildErrorFallback(
    BuildContext context,
    BlinkColorTokens tokens,
    VaultFileRecord file,
    String reason,
  ) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: _buildErrorFallbackCard(tokens, file, reason),
      ),
    );
  }

  Widget _buildErrorFallbackCard(
    BlinkColorTokens tokens,
    VaultFileRecord file,
    String reason,
  ) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 440),
      child: Container(
        key: const Key('image_viewer_error_fallback'),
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
              Icons.broken_image_outlined,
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
              key: const Key('image_viewer_error_reason'),
              textAlign: TextAlign.center,
              style: BlinkTypography.body(tokens, color: tokens.textSecondary),
            ),
            const SizedBox(height: 18),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: <Widget>[
                FilledButton.icon(
                  key: const Key('image_viewer_open_external_button'),
                  onPressed: () => unawaited(
                    widget.openerContext.onOpenWithDefaultApp(file.osRelPath),
                  ),
                  icon: const Icon(Icons.open_in_new_rounded, size: 16),
                  label: const Text('用系统默认程序打开'),
                ),
                OutlinedButton.icon(
                  key: const Key('image_viewer_reveal_external_button'),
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
    );
  }

  Widget _buildBottomToolbar(
    BuildContext context,
    BlinkColorTokens tokens,
    VaultFileRecord file, {
    required List<VaultFileRecord> siblings,
    required int siblingIdx,
  }) {
    final canCycle = siblings.length > 1 && siblingIdx >= 0;
    final sizeInfo = _naturalSize == null
        ? formatByteSize(file.byteSize)
        : '${_naturalSize!.width.round()} × ${_naturalSize!.height.round()} · '
              '${formatByteSize(file.byteSize)}';

    Widget toolIconBtn({
      required Key buttonKey,
      required String tooltip,
      required IconData icon,
      required VoidCallback? onPressed,
    }) {
      return IconButton(
        key: buttonKey,
        tooltip: tooltip,
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
        onPressed: onPressed,
        icon: Icon(
          icon,
          size: 16,
          color: onPressed == null ? tokens.textMuted : tokens.textSecondary,
        ),
      );
    }

    Widget toolTextBtn({
      required Key buttonKey,
      required String label,
      required VoidCallback? onPressed,
      bool active = false,
    }) {
      return InkWell(
        key: buttonKey,
        borderRadius: BorderRadius.circular(6),
        onTap: onPressed,
        child: Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 7),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? tokens.accentSubtle : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            label,
            style: BlinkTypography.metaLabel(
              tokens,
              color: active ? tokens.accentPrimary : tokens.textSecondary,
            ),
          ),
        ),
      );
    }

    return Container(
      key: const Key('image_viewer_toolbar'),
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: tokens.canvas,
        border: Border(top: BorderSide(color: tokens.borderHairline, width: 1)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final showMeta = constraints.maxWidth >= 620;
          final showFitButtons = constraints.maxWidth >= 460;

          return Row(
            children: <Widget>[
              toolIconBtn(
                buttonKey: const Key('image_viewer_zoom_out_button'),
                tooltip: '缩小 (-)',
                icon: Icons.remove_rounded,
                onPressed: _loadError == null ? () => _zoomByFactor(0.8) : null,
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  '$_displayZoomPercent%',
                  key: const Key('image_viewer_zoom_label'),
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textSecondary,
                  ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                ),
              ),
              toolIconBtn(
                buttonKey: const Key('image_viewer_zoom_in_button'),
                tooltip: '放大 (+)',
                icon: Icons.add_rounded,
                onPressed: _loadError == null
                    ? () => _zoomByFactor(1.25)
                    : null,
              ),
              if (showFitButtons) ...<Widget>[
                const SizedBox(width: 4),
                toolTextBtn(
                  buttonKey: const Key('image_viewer_fit_button'),
                  label: '适应',
                  active: !_isActualSize && (_currentScale - 1.0).abs() < 0.02,
                  onPressed: _loadError == null ? _fitToWindow : null,
                ),
                toolTextBtn(
                  buttonKey: const Key('image_viewer_actual_button'),
                  label: '原始大小',
                  active: _isActualSize,
                  onPressed: _loadError == null ? _setActualSize : null,
                ),
              ],
              const SizedBox(width: 6),
              Container(width: 1, height: 16, color: tokens.borderHairline),
              const SizedBox(width: 6),
              toolIconBtn(
                buttonKey: const Key('image_viewer_prev_button'),
                tooltip: '上一张 (←)',
                icon: Icons.chevron_left_rounded,
                onPressed: canCycle ? () => _navigateSibling(-1) : null,
              ),
              if (siblings.isNotEmpty && siblingIdx >= 0)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Text(
                    '${siblingIdx + 1}/${siblings.length}',
                    key: const Key('image_viewer_sibling_counter'),
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.textMuted,
                    ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                  ),
                ),
              toolIconBtn(
                buttonKey: const Key('image_viewer_next_button'),
                tooltip: '下一张 (→)',
                icon: Icons.chevron_right_rounded,
                onPressed: canCycle ? () => _navigateSibling(1) : null,
              ),
              toolIconBtn(
                buttonKey: const Key('image_viewer_rotate_button'),
                tooltip: '旋转 90°（仅视图，不修改原文件）',
                icon: Icons.rotate_right_rounded,
                onPressed: _loadError == null ? _rotateClockwise : null,
              ),
              if (_quarterTurns > 0)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Text(
                    '${_quarterTurns * 90}°',
                    key: const Key('image_viewer_rotation_label'),
                    style: BlinkTypography.metaLabel(
                      tokens,
                      color: tokens.accentPrimary,
                    ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                  ),
                ),
              const Spacer(),
              if (showMeta) ...<Widget>[
                Text(
                  sizeInfo,
                  key: const Key('image_viewer_dimensions'),
                  style: BlinkTypography.metaLabel(
                    tokens,
                    color: tokens.textMuted,
                  ).copyWith(fontFeatures: BlinkTypography.tabularFigures),
                ),
                const SizedBox(width: 10),
              ],
              BlinkOpenerSwitchButton(openerContext: widget.openerContext),
              const SizedBox(width: 4),
              PopupMenuButton<String>(
                key: const Key('image_viewer_more_button'),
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
                    case 'copy_image':
                      unawaited(
                        widget.openerContext.onCopyImageFile?.call(
                              file.osRelPath,
                            ) ??
                            widget.openerContext.onCopyPath(file.osRelPath),
                      );
                    case 'copy_path':
                      unawaited(
                        widget.openerContext.onCopyPath(file.osRelPath),
                      );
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
                        widget.openerContext.onOpenWithDefaultApp(
                          file.osRelPath,
                        ),
                      );
                    case 'history':
                      widget.openerContext.onOpenHistory?.call(file);
                    case 'trash':
                      unawaited(
                        widget.openerContext.onMoveToTrash(file.osRelPath),
                      );
                  }
                },
                itemBuilder: (_) => <PopupMenuEntry<String>>[
                  const PopupMenuItem<String>(
                    key: Key('image_viewer_menu_copy_image'),
                    value: 'copy_image',
                    child: Text('复制图片'),
                  ),
                  const PopupMenuItem<String>(
                    key: Key('image_viewer_menu_copy_path'),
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
                      style: BlinkTypography.body(
                        tokens,
                        color: tokens.statusErr,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}
