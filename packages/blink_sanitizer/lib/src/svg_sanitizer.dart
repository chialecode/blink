import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:meta/meta.dart';

import 'css_sanitizer.dart';
import 'models.dart';

/// Hard anti-DoS thresholds enforced by [sanitizeStandaloneSvg] (`DEC-038` / `SPK-FV-03`).
@immutable
class StandaloneSvgLimits {
  const StandaloneSvgLimits({
    this.maxInputBytes = 5 * 1024 * 1024,
    this.maxElementCount = 20000,
    this.maxDomDepth = 64,
    this.maxEmbeddedBase64Bytes = 4 * 1024 * 1024,
    this.maxUseDepth = 8,
    this.maxUseExpansions = 500,
    this.maxCanvasDimension = 16384.0,
  });

  /// Maximum raw SVG UTF-8 payload size (default `5 MiB`).
  final int maxInputBytes;

  /// Maximum total SVG element nodes in the document (default `20,000`).
  final int maxElementCount;

  /// Maximum DOM tree nesting depth (default `64`).
  final int maxDomDepth;

  /// Maximum cumulative decoded bytes across all `<image>` base64 URIs (default `4 MiB`).
  final int maxEmbeddedBase64Bytes;

  /// Maximum nested `<use href="#id">` indirection depth (default `8`).
  final int maxUseDepth;

  /// Maximum expanded `<use>` instance count across the tree (default `500`).
  final int maxUseExpansions;

  /// Maximum permitted `viewBox` / `width` / `height` extent in px (default `16,384`).
  final double maxCanvasDimension;
}

/// Output of [sanitizeStandaloneSvg], extending [SanitizeResult] with intrinsic
/// SVG dimensions and anti-DoS gate metadata.
@immutable
class StandaloneSvgSanitizeResult extends SanitizeResult {
  StandaloneSvgSanitizeResult({
    required String svg,
    super.diagnostics = const <SanitizeDiagnostic>[],
    required this.isBlocked,
    this.blockReason,
    this.intrinsicWidth,
    this.intrinsicHeight,
    this.hasDrawableContent = false,
    this.elementCount = 0,
    this.useExpansionCount = 0,
    this.embeddedBase64Bytes = 0,
  }) : super(html: svg);

  /// Clean, deterministically rebuilt standalone SVG XML string (empty when [isBlocked]).
  String get svg => html;

  /// `true` when an anti-DoS, DTD/XXE, dimension, or malformed-root gate rejected the file.
  final bool isBlocked;

  /// Human-readable reason when [isBlocked] is `true`.
  final String? blockReason;

  /// Intrinsic width parsed from root `width` or `viewBox`, when finite and positive.
  final double? intrinsicWidth;

  /// Intrinsic height parsed from root `height` or `viewBox`, when finite and positive.
  final double? intrinsicHeight;

  /// Whether at least one visible drawable element survived sanitization.
  final bool hasDrawableContent;

  /// Total element nodes inspected under `<svg>`.
  final int elementCount;

  /// Total expanded `<use>` instances computed during anti-DoS graph validation.
  final int useExpansionCount;

  /// Cumulative decoded byte size of permitted raster `<image>` base64 URIs.
  final int embeddedBase64Bytes;
}

/// Pure Dart read-only standalone `.svg` sanitizer and anti-DoS gate
/// (`DEC-038` / `SPK-FV-03`).
///
/// Preserves static colors, gradients, clip/mask/symbol, local `<use href="#id">`,
/// and safe raster `<image href="data:image/{png,jpeg,webp,gif,bmp};base64,...">`,
/// while rejecting DTD/entities, bounding size/nodes/depth/`<use>`/`viewBox`, and
/// stripping scripts, `<foreignObject>`, SMIL, `on*` handlers, and external URLs.
StandaloneSvgSanitizeResult sanitizeStandaloneSvg(
  String rawSvg, {
  StandaloneSvgLimits limits = const StandaloneSvgLimits(),
}) {
  final diagnostics = <SanitizeDiagnostic>[];

  // 1. Raw UTF-8 byte budget (before any regex/DOM work on giant blobs).
  final inputBytes = utf8.encode(rawSvg).length;
  if (inputBytes > limits.maxInputBytes) {
    diagnostics.add(
      SanitizeDiagnostic(
        code: DiagnosticCode.svgSizeExceeded,
        message:
            'SVG payload exceeds ${limits.maxInputBytes} bytes limit ($inputBytes bytes)',
        tagName: 'svg',
      ),
    );
    return StandaloneSvgSanitizeResult(
      svg: '',
      diagnostics: diagnostics,
      isBlocked: true,
      blockReason: 'SVG 文件体积超过 5 MiB 安全上限。',
    );
  }

  // 2. Reject NUL bytes (smuggling / parser confusion).
  if (rawSvg.contains('\x00')) {
    diagnostics.add(
      const SanitizeDiagnostic(
        code: DiagnosticCode.disallowedAttr,
        message: 'SVG input contains forbidden NUL byte',
        tagName: 'svg',
      ),
    );
    return StandaloneSvgSanitizeResult(
      svg: '',
      diagnostics: diagnostics,
      isBlocked: true,
      blockReason: 'SVG 文件包含非法空字节，已拒绝加载。',
    );
  }

  // 3. Reject <!DOCTYPE / <!ENTITY / DTD declarations pre-parse (XXE / Billion Laughs).
  final dtdMatch = _dtdOrEntityPattern.firstMatch(rawSvg);
  if (dtdMatch != null) {
    diagnostics.add(
      SanitizeDiagnostic(
        code: DiagnosticCode.svgDoctypeBlocked,
        message:
            'DTD/entity declaration "${dtdMatch.group(0)}" is forbidden in standalone SVG',
        tagName: 'svg',
        detail: dtdMatch.group(0),
      ),
    );
    return StandaloneSvgSanitizeResult(
      svg: '',
      diagnostics: diagnostics,
      isBlocked: true,
      blockReason: 'SVG 包含被禁止的 DTD / ENTITY 声明（防 XXE 与实体膨胀攻击），已拦截。',
    );
  }

  // 4. Strip XML processing instructions; flag <?xml-stylesheet?> explicitly.
  var preprocessed = rawSvg;
  if (_xmlStylesheetPiPattern.hasMatch(preprocessed)) {
    diagnostics.add(
      const SanitizeDiagnostic(
        code: DiagnosticCode.disallowedTag,
        message:
            'External <?xml-stylesheet?> processing instruction is blocked',
        tagName: 'xml-stylesheet',
      ),
    );
  }
  preprocessed = preprocessed.replaceAll(_xmlProcessingInstructionPattern, '');

  // Strip UTF-8 BOM if present.
  if (preprocessed.startsWith('\uFEFF')) {
    preprocessed = preprocessed.substring(1);
  }

  // 5. Parse via HTML5 foreign-content SVG parser.
  final fragment = html_parser.parseFragment(preprocessed);
  dom.Element? svgRoot;
  for (final node in fragment.nodes) {
    if (node is dom.Element) {
      final tag = _svgLocalName(node);
      if (tag == 'svg' && svgRoot == null) {
        svgRoot = node;
      } else {
        diagnostics.add(
          SanitizeDiagnostic(
            code: DiagnosticCode.disallowedTag,
            message: 'Disallowed top-level tag <$tag> outside <svg>',
            tagName: tag,
          ),
        );
      }
    }
  }

  if (svgRoot == null) {
    diagnostics.add(
      const SanitizeDiagnostic(
        code: DiagnosticCode.disallowedTag,
        message: 'Missing root <svg> element',
        tagName: 'svg',
      ),
    );
    return StandaloneSvgSanitizeResult(
      svg: '',
      diagnostics: diagnostics,
      isBlocked: true,
      blockReason: '未找到有效的 <svg> 根元素，无法预览。',
    );
  }

  // 6. Pass 1: Element count, DOM depth, ID map, and <use> / paint-server graph checks.
  var elementCount = 0;
  final elementsById = <String, dom.Element>{};
  final allUseElements = <dom.Element>[];
  final allRefPaintServers = <dom.Element>[];
  var treeOverflowReason = '';

  void walkForLimits(dom.Element el, int depth) {
    if (treeOverflowReason.isNotEmpty) {
      return;
    }
    elementCount++;
    if (elementCount > limits.maxElementCount) {
      treeOverflowReason =
          'SVG 节点数量超过上限（最多 ${limits.maxElementCount} 个元素），已拦截防 DoS。';
      return;
    }
    if (depth > limits.maxDomDepth) {
      treeOverflowReason = 'SVG 嵌套层级超过上限（最多 ${limits.maxDomDepth} 层），已拦截防 DoS。';
      return;
    }

    final tag = _svgLocalName(el);
    final rawId = _findRawAttr(el, 'id')?.trim();
    if (rawId != null && _safeSvgIdPattern.hasMatch(rawId)) {
      elementsById.putIfAbsent(rawId, () => el);
    }
    if (tag == 'use') {
      allUseElements.add(el);
    } else if (tag == 'lineargradient' ||
        tag == 'radialgradient' ||
        tag == 'pattern') {
      allRefPaintServers.add(el);
    }

    for (final child in el.children) {
      walkForLimits(child, depth + 1);
      if (treeOverflowReason.isNotEmpty) {
        return;
      }
    }
  }

  walkForLimits(svgRoot, 1);
  if (treeOverflowReason.isNotEmpty) {
    diagnostics.add(
      SanitizeDiagnostic(
        code: DiagnosticCode.svgComplexityExceeded,
        message: treeOverflowReason,
        tagName: 'svg',
      ),
    );
    return StandaloneSvgSanitizeResult(
      svg: '',
      diagnostics: diagnostics,
      isBlocked: true,
      blockReason: treeOverflowReason,
      elementCount: elementCount,
    );
  }

  // Validate paint server href cycles (linearGradient / radialGradient / pattern).
  for (final server in allRefPaintServers) {
    final visited = <dom.Element>{server};
    dom.Element? cur = server;
    while (cur != null) {
      final targetId = _extractLocalFragmentTarget(cur);
      if (targetId == null) {
        break;
      }
      final next = elementsById[targetId];
      if (next == null) {
        break;
      }
      if (!visited.add(next)) {
        diagnostics.add(
          SanitizeDiagnostic(
            code: DiagnosticCode.svgComplexityExceeded,
            message:
                'Circular href reference detected in <${_svgLocalName(server)}>',
            tagName: _svgLocalName(server),
            detail: '#$targetId',
          ),
        );
        return StandaloneSvgSanitizeResult(
          svg: '',
          diagnostics: diagnostics,
          isBlocked: true,
          blockReason: 'SVG 渐变或图案存在循环引用，已拦截防 DoS。',
          elementCount: elementCount,
        );
      }
      cur = next;
    }
  }

  // Validate <use> cycles, nesting depth <= maxUseDepth, and expansion budget <= maxUseExpansions.
  final useCheck = _checkUseGraph(
    svgRoot: svgRoot,
    elementsById: elementsById,
    allUseElements: allUseElements,
    limits: limits,
  );
  if (useCheck.error != null) {
    diagnostics.add(
      SanitizeDiagnostic(
        code: DiagnosticCode.svgComplexityExceeded,
        message: useCheck.error!,
        tagName: 'use',
      ),
    );
    return StandaloneSvgSanitizeResult(
      svg: '',
      diagnostics: diagnostics,
      isBlocked: true,
      blockReason: useCheck.error,
      elementCount: elementCount,
      useExpansionCount: useCheck.totalExpansions,
    );
  }

  // 7. Pass 2: Validate root dimensions and deterministically serialize sanitized XML.
  final rootDimResult = _validateRootSvgDimensions(
    svgRoot,
    limits: limits,
    diagnostics: diagnostics,
  );
  if (rootDimResult.blockedReason != null) {
    return StandaloneSvgSanitizeResult(
      svg: '',
      diagnostics: diagnostics,
      isBlocked: true,
      blockReason: rootDimResult.blockedReason,
      elementCount: elementCount,
      useExpansionCount: useCheck.totalExpansions,
    );
  }

  final state = _SvgEmitState(limits: limits, diagnostics: diagnostics);
  final out = StringBuffer();
  _emitStandaloneSvgElement(
    svgRoot,
    out: out,
    state: state,
    isRoot: true,
    insideNonRenderingContainer: false,
  );

  if (state.hardBlockReason != null) {
    return StandaloneSvgSanitizeResult(
      svg: '',
      diagnostics: diagnostics,
      isBlocked: true,
      blockReason: state.hardBlockReason,
      elementCount: elementCount,
      useExpansionCount: useCheck.totalExpansions,
      embeddedBase64Bytes: state.embeddedBase64Bytes,
    );
  }

  return StandaloneSvgSanitizeResult(
    svg: out.toString(),
    diagnostics: diagnostics,
    isBlocked: false,
    intrinsicWidth: rootDimResult.width,
    intrinsicHeight: rootDimResult.height,
    hasDrawableContent: state.hasDrawableContent,
    elementCount: elementCount,
    useExpansionCount: useCheck.totalExpansions,
    embeddedBase64Bytes: state.embeddedBase64Bytes,
  );
}

class _UseGraphCheckResult {
  const _UseGraphCheckResult({required this.totalExpansions, this.error});

  final int totalExpansions;
  final String? error;
}

_UseGraphCheckResult _checkUseGraph({
  required dom.Element svgRoot,
  required Map<String, dom.Element> elementsById,
  required List<dom.Element> allUseElements,
  required StandaloneSvgLimits limits,
}) {
  final maxVirtualNodes = limits.maxElementCount * 2;
  var totalUseExpansions = 0;
  var totalVirtualNodes = 0;
  String? error;

  void inspectSubtree(
    dom.Element el, {
    required int useDepth,
    required Set<dom.Element> activeUseTargets,
    required bool countGlobal,
    required bool skipDefContainers,
  }) {
    if (error != null) {
      return;
    }
    final tag = _svgLocalName(el);
    if (skipDefContainers && _nonRenderingDefTags.contains(tag)) {
      return;
    }
    if (countGlobal) {
      totalVirtualNodes++;
      if (totalVirtualNodes > maxVirtualNodes) {
        error = 'SVG <use> 展开后节点数超过安全上限，已拦截防 DoS。';
        return;
      }
    }

    if (tag == 'use') {
      final targetId = _extractLocalFragmentTarget(el);
      if (targetId != null) {
        final target = elementsById[targetId];
        if (target != null) {
          if (identical(target, el) || activeUseTargets.contains(target)) {
            error = 'SVG <use href="#$targetId"> 存在循环引用，已拦截防 DoS。';
            return;
          }
          final nextDepth = useDepth + 1;
          if (nextDepth > limits.maxUseDepth) {
            error = 'SVG <use> 嵌套深度超过上限（最多 ${limits.maxUseDepth} 层），已拦截防 DoS。';
            return;
          }
          if (countGlobal) {
            totalUseExpansions++;
            if (totalUseExpansions > limits.maxUseExpansions) {
              error =
                  'SVG <use> 展开实例数超过上限（最多 ${limits.maxUseExpansions} 次），已拦截防 DoS。';
              return;
            }
          }
          activeUseTargets.add(target);
          inspectSubtree(
            target,
            useDepth: nextDepth,
            activeUseTargets: activeUseTargets,
            countGlobal: countGlobal,
            skipDefContainers: false,
          );
          activeUseTargets.remove(target);
        }
      }
    }

    for (final child in el.children) {
      inspectSubtree(
        child,
        useDepth: useDepth,
        activeUseTargets: activeUseTargets,
        countGlobal: countGlobal,
        skipDefContainers: skipDefContainers,
      );
      if (error != null) {
        return;
      }
    }
  }

  // First traverse the rendered tree to compute exact global expansion count.
  inspectSubtree(
    svgRoot,
    useDepth: 0,
    activeUseTargets: <dom.Element>{},
    countGlobal: true,
    skipDefContainers: true,
  );
  if (error != null) {
    return _UseGraphCheckResult(
      totalExpansions: totalUseExpansions,
      error: error,
    );
  }

  // Also check every <use> node (including inside <defs>/<symbol>) for cycles
  // or nested bombs even if unreferenced at the root.
  for (final useEl in allUseElements) {
    var localExpansions = 0;
    void inspectDefUse(
      dom.Element el,
      int useDepth,
      Set<dom.Element> activeTargets,
    ) {
      if (error != null) {
        return;
      }
      if (_svgLocalName(el) == 'use') {
        final targetId = _extractLocalFragmentTarget(el);
        if (targetId != null) {
          final target = elementsById[targetId];
          if (target != null) {
            if (identical(target, el) || activeTargets.contains(target)) {
              error = 'SVG <use href="#$targetId"> 存在循环引用，已拦截防 DoS。';
              return;
            }
            if (useDepth + 1 > limits.maxUseDepth) {
              error =
                  'SVG <use> 嵌套深度超过上限（最多 ${limits.maxUseDepth} 层），已拦截防 DoS。';
              return;
            }
            localExpansions++;
            if (localExpansions > limits.maxUseExpansions) {
              error =
                  'SVG <use> 展开实例数超过上限（最多 ${limits.maxUseExpansions} 次），已拦截防 DoS。';
              return;
            }
            activeTargets.add(target);
            inspectDefUse(target, useDepth + 1, activeTargets);
            activeTargets.remove(target);
          }
        }
      }
      for (final child in el.children) {
        inspectDefUse(child, useDepth, activeTargets);
        if (error != null) {
          return;
        }
      }
    }

    inspectDefUse(useEl, 0, <dom.Element>{});
    if (error != null) {
      return _UseGraphCheckResult(
        totalExpansions: totalUseExpansions,
        error: error,
      );
    }
  }

  return _UseGraphCheckResult(totalExpansions: totalUseExpansions);
}

class _RootDimensionResult {
  const _RootDimensionResult({this.width, this.height, this.blockedReason});

  final double? width;
  final double? height;
  final String? blockedReason;
}

_RootDimensionResult _validateRootSvgDimensions(
  dom.Element svgRoot, {
  required StandaloneSvgLimits limits,
  required List<SanitizeDiagnostic> diagnostics,
}) {
  double? viewBoxWidth;
  double? viewBoxHeight;
  double? explicitWidth;
  double? explicitHeight;

  final rawViewBox = _findRawAttr(svgRoot, 'viewbox')?.trim();
  if (rawViewBox != null && rawViewBox.isNotEmpty) {
    final vb = _parseViewBox(rawViewBox, limits.maxCanvasDimension);
    if (vb == null) {
      diagnostics.add(
        SanitizeDiagnostic(
          code: DiagnosticCode.svgInvalidDimension,
          message:
              'Invalid or out-of-bounds viewBox "$rawViewBox" (must be finite and <= ${limits.maxCanvasDimension.round()})',
          tagName: 'svg',
          attributeName: 'viewBox',
          detail: rawViewBox,
        ),
      );
      return _RootDimensionResult(
        blockedReason:
            'SVG 的 viewBox 尺寸非法或超出 ${limits.maxCanvasDimension.round()}×${limits.maxCanvasDimension.round()} 安全边界，已拦截。',
      );
    }
    viewBoxWidth = vb.$3;
    viewBoxHeight = vb.$4;
  }

  final rawWidth = _findRawAttr(svgRoot, 'width')?.trim();
  if (rawWidth != null && rawWidth.isNotEmpty) {
    final parsed = _parseSvgCanvasLength(rawWidth, limits.maxCanvasDimension);
    if (parsed == null) {
      diagnostics.add(
        SanitizeDiagnostic(
          code: DiagnosticCode.svgInvalidDimension,
          message: 'Invalid or out-of-bounds SVG width "$rawWidth"',
          tagName: 'svg',
          attributeName: 'width',
          detail: rawWidth,
        ),
      );
      return _RootDimensionResult(
        blockedReason:
            'SVG 宽度属性非法或超出 ${limits.maxCanvasDimension.round()}px 安全边界，已拦截。',
      );
    }
    if (!parsed.isPercentage) {
      explicitWidth = parsed.px;
    }
  }

  final rawHeight = _findRawAttr(svgRoot, 'height')?.trim();
  if (rawHeight != null && rawHeight.isNotEmpty) {
    final parsed = _parseSvgCanvasLength(rawHeight, limits.maxCanvasDimension);
    if (parsed == null) {
      diagnostics.add(
        SanitizeDiagnostic(
          code: DiagnosticCode.svgInvalidDimension,
          message: 'Invalid or out-of-bounds SVG height "$rawHeight"',
          tagName: 'svg',
          attributeName: 'height',
          detail: rawHeight,
        ),
      );
      return _RootDimensionResult(
        blockedReason:
            'SVG 高度属性非法或超出 ${limits.maxCanvasDimension.round()}px 安全边界，已拦截。',
      );
    }
    if (!parsed.isPercentage) {
      explicitHeight = parsed.px;
    }
  }

  return _RootDimensionResult(
    width: explicitWidth ?? viewBoxWidth,
    height: explicitHeight ?? viewBoxHeight,
  );
}

class _SvgEmitState {
  _SvgEmitState({required this.limits, required this.diagnostics});

  final StandaloneSvgLimits limits;
  final List<SanitizeDiagnostic> diagnostics;
  int embeddedBase64Bytes = 0;
  bool hasDrawableContent = false;
  String? hardBlockReason;
}

void _emitStandaloneSvgElement(
  dom.Element element, {
  required StringBuffer out,
  required _SvgEmitState state,
  required bool isRoot,
  required bool insideNonRenderingContainer,
}) {
  if (state.hardBlockReason != null) {
    return;
  }

  final tag = _svgLocalName(element);
  if (tag.isEmpty) {
    return;
  }

  // Silently drop benign XML metadata containers (e.g. Inkscape/Illustrator metadata).
  if (tag == 'metadata') {
    return;
  }

  if (!_allowedStandaloneSvgTags.contains(tag)) {
    state.diagnostics.add(
      SanitizeDiagnostic(
        code: DiagnosticCode.disallowedTag,
        message: 'Disallowed standalone SVG tag <$tag>',
        tagName: tag,
      ),
    );
    return;
  }

  // Handle `<style>` inside standalone SVG via CSS L3 compiler.
  if (tag == 'style') {
    var rawCss = element.text;
    final trimmedCss = rawCss.trim();
    if (trimmedCss.startsWith('<![CDATA[') && trimmedCss.endsWith(']]>')) {
      rawCss = trimmedCss.substring(9, trimmedCss.length - 3);
    }
    final cssRes = sanitizeStandaloneSvgStylesheet(rawCss);
    state.diagnostics.addAll(cssRes.diagnostics);
    if (cssRes.css.isNotEmpty && !cssRes.css.contains('<')) {
      out.write('<style>');
      out.write(cssRes.css);
      out.write('</style>');
    }
    return;
  }

  // Handle `<title>` and `<desc>` as escaped plain text only.
  if (tag == 'title' || tag == 'desc') {
    final text = element.text;
    out.write('<$tag>');
    out.write(_escapeXmlText(text));
    out.write('</$tag>');
    return;
  }

  final cleanAttrs = <String, String>{};
  final rawEntries = element.attributes.entries.toList()
    ..sort((a, b) => _svgAttrKeyName(a.key).compareTo(_svgAttrKeyName(b.key)));

  for (final entry in rawEntries) {
    final name = _svgAttrKeyName(entry.key);
    final value = entry.value.trim();

    if (_isEventAttr(name)) {
      state.diagnostics.add(
        SanitizeDiagnostic(
          code: DiagnosticCode.disallowedAttr,
          message:
              'Inline event handler "$name" is forbidden in standalone SVG',
          tagName: tag,
          attributeName: name,
        ),
      );
      continue;
    }

    if (name == 'xmlns') {
      if (isRoot && value == 'http://www.w3.org/2000/svg') {
        cleanAttrs['xmlns'] = value;
      } else if (!isRoot) {
        state.diagnostics.add(
          SanitizeDiagnostic(
            code: DiagnosticCode.disallowedAttr,
            message: 'Disallowed xmlns attribute on <$tag>',
            tagName: tag,
            attributeName: name,
          ),
        );
      }
      continue;
    }

    if (name == 'xmlns:xlink') {
      // Allowed silently on root; normalized href attributes do not require xlink prefix.
      if (!isRoot || value != 'http://www.w3.org/1999/xlink') {
        state.diagnostics.add(
          SanitizeDiagnostic(
            code: DiagnosticCode.disallowedAttr,
            message: 'Disallowed xmlns:xlink value on <$tag>',
            tagName: tag,
            attributeName: name,
          ),
        );
      }
      continue;
    }

    if (name == 'href' || name == 'xlink:href') {
      final sanitizedHref = _validateStandaloneHref(
        tag: tag,
        attrName: name,
        value: value,
        state: state,
      );
      if (state.hardBlockReason != null) {
        return;
      }
      if (sanitizedHref != null) {
        cleanAttrs['href'] = sanitizedHref;
      }
      continue;
    }

    if (!_allowedStandaloneSvgAttrs.contains(name)) {
      state.diagnostics.add(
        SanitizeDiagnostic(
          code: DiagnosticCode.disallowedAttr,
          message: 'Disallowed SVG attribute "$name" on <$tag>',
          tagName: tag,
          attributeName: name,
        ),
      );
      continue;
    }

    if (name == 'style') {
      final cssRes = sanitizeCssInlineStyle(
        value,
        context: CssSanitizeContext.standaloneSvgInlineStyle,
        ownerTag: tag,
      );
      state.diagnostics.addAll(cssRes.diagnostics);
      if (cssRes.css.isNotEmpty) {
        cleanAttrs['style'] = cssRes.css;
      }
      continue;
    }

    if (name == 'id') {
      if (_safeSvgIdPattern.hasMatch(value)) {
        cleanAttrs['id'] = value;
      } else {
        state.diagnostics.add(
          SanitizeDiagnostic(
            code: DiagnosticCode.disallowedAttr,
            message: 'Invalid id attribute on <$tag>',
            tagName: tag,
            attributeName: 'id',
          ),
        );
      }
      continue;
    }

    if (name == 'class') {
      final cleanClass = _sanitizeSvgClassList(value);
      if (cleanClass.isNotEmpty) {
        cleanAttrs['class'] = cleanClass;
      }
      continue;
    }

    if (name == 'viewbox') {
      final vb = _parseViewBox(value, state.limits.maxCanvasDimension);
      if (vb == null) {
        state.diagnostics.add(
          SanitizeDiagnostic(
            code: DiagnosticCode.svgInvalidDimension,
            message: 'Invalid or out-of-bounds viewBox "$value" on <$tag>',
            tagName: tag,
            attributeName: 'viewBox',
            detail: value,
          ),
        );
        continue;
      }
      cleanAttrs['viewBox'] = value;
      continue;
    }

    if ((tag == 'symbol' || tag == 'svg') &&
        (name == 'width' || name == 'height')) {
      final parsed = _parseSvgCanvasLength(
        value,
        state.limits.maxCanvasDimension,
      );
      if (parsed == null) {
        state.diagnostics.add(
          SanitizeDiagnostic(
            code: DiagnosticCode.svgInvalidDimension,
            message: 'Invalid or out-of-bounds $name "$value" on <$tag>',
            tagName: tag,
            attributeName: name,
            detail: value,
          ),
        );
        continue;
      }
      cleanAttrs[name] = value;
      continue;
    }

    if (_standaloneSvgPaintOrColorAttrs.contains(name)) {
      final validated = _validateStandalonePaintOrColor(
        tag: tag,
        attrName: name,
        value: value,
        allowLocalUrlRef: _standaloneSvgUrlRefAttrs.contains(name),
        diagnostics: state.diagnostics,
      );
      if (validated != null) {
        cleanAttrs[_canonicalStandaloneSvgAttrNames[name] ?? name] = validated;
      }
      continue;
    }

    // Catch stray external url(...) or dangerous URI schemes in any other attribute.
    if (_anyUrlOrSchemePattern.hasMatch(_stripControlChars(value))) {
      state.diagnostics.add(
        SanitizeDiagnostic(
          code: DiagnosticCode.cssUrlBlocked,
          message: 'Blocked external URL or scheme in SVG attribute "$name"',
          tagName: tag,
          attributeName: name,
          detail: value,
        ),
      );
      continue;
    }

    cleanAttrs[_canonicalStandaloneSvgAttrNames[name] ?? name] = value;
  }

  // Ensure root <svg> always carries the canonical SVG XML namespace.
  if (isRoot) {
    cleanAttrs['xmlns'] = 'http://www.w3.org/2000/svg';
  }

  // Drop <image> or <use> if its href was missing or stripped.
  if ((tag == 'image' || tag == 'use') && !cleanAttrs.containsKey('href')) {
    return;
  }

  final childNonRendering =
      insideNonRenderingContainer || _nonRenderingDefTags.contains(tag);
  if (!insideNonRenderingContainer && _drawableSvgTags.contains(tag)) {
    state.hasDrawableContent = true;
  }

  final canonicalTag = _canonicalStandaloneSvgTagNames[tag] ?? tag;
  _writeXmlOpeningTag(out, canonicalTag, cleanAttrs);

  for (final child in element.nodes) {
    if (state.hardBlockReason != null) {
      return;
    }
    if (child is dom.Text) {
      if (tag == 'text' || tag == 'tspan' || tag == 'textpath') {
        out.write(_escapeXmlText(child.data));
      }
    } else if (child is dom.Element) {
      _emitStandaloneSvgElement(
        child,
        out: out,
        state: state,
        isRoot: false,
        insideNonRenderingContainer: childNonRendering,
      );
    }
  }

  out.write('</$canonicalTag>');
}

String? _validateStandaloneHref({
  required String tag,
  required String attrName,
  required String value,
  required _SvgEmitState state,
}) {
  final compact = _stripControlChars(value).trim();
  if (compact.isEmpty) {
    return null;
  }

  if (tag == 'use' ||
      tag == 'lineargradient' ||
      tag == 'radialgradient' ||
      tag == 'pattern' ||
      tag == 'textpath') {
    if (_safeSvgFragmentRefPattern.hasMatch(compact)) {
      return compact;
    }
    state.diagnostics.add(
      SanitizeDiagnostic(
        code: DiagnosticCode.cssUrlBlocked,
        message:
            'External or unsafe $attrName on <$tag> is blocked (only local #id allowed)',
        tagName: tag,
        attributeName: attrName,
        detail: value,
      ),
    );
    return null;
  }

  if (tag == 'image') {
    final match = _safeRasterDataUriPattern.firstMatch(compact);
    if (match == null) {
      state.diagnostics.add(
        SanitizeDiagnostic(
          code: DiagnosticCode.cssUrlBlocked,
          message:
              'Blocked unsafe <image> $attrName; only raster data:image/{png,jpeg,webp,gif,bmp};base64 is permitted',
          tagName: tag,
          attributeName: attrName,
          detail: value.length > 96 ? '${value.substring(0, 96)}...' : value,
        ),
      );
      return null;
    }
    final subtype = match.group(1)!.toLowerCase();
    final rawBase64 = match.group(2)!.replaceAll(RegExp(r'\s+'), '');
    try {
      final decoded = base64Decode(rawBase64);
      state.embeddedBase64Bytes += decoded.length;
      if (state.embeddedBase64Bytes > state.limits.maxEmbeddedBase64Bytes) {
        state.diagnostics.add(
          SanitizeDiagnostic(
            code: DiagnosticCode.svgSizeExceeded,
            message:
                'Embedded raster image base64 bytes exceed ${state.limits.maxEmbeddedBase64Bytes} limit',
            tagName: 'image',
            attributeName: attrName,
          ),
        );
        state.hardBlockReason = 'SVG 内嵌位图解码后体积超过 4 MiB 安全上限，已拦截。';
        return null;
      }
      return 'data:image/$subtype;base64,$rawBase64';
    } on FormatException {
      state.diagnostics.add(
        SanitizeDiagnostic(
          code: DiagnosticCode.disallowedAttr,
          message: 'Malformed base64 payload in <image> $attrName',
          tagName: 'image',
          attributeName: attrName,
        ),
      );
      return null;
    }
  }

  state.diagnostics.add(
    SanitizeDiagnostic(
      code: DiagnosticCode.disallowedAttr,
      message: 'Attribute "$attrName" is not allowed on <$tag>',
      tagName: tag,
      attributeName: attrName,
    ),
  );
  return null;
}

String? _validateStandalonePaintOrColor({
  required String tag,
  required String attrName,
  required String value,
  required bool allowLocalUrlRef,
  required List<SanitizeDiagnostic> diagnostics,
}) {
  if (value.isEmpty) {
    return null;
  }
  final lower = value.toLowerCase();
  if (lower == 'none' ||
      lower == 'currentcolor' ||
      lower == 'transparent' ||
      lower == 'inherit') {
    return value;
  }

  if (allowLocalUrlRef) {
    final localMatch = _standaloneLocalUrlWithOptionalFallback.firstMatch(
      value,
    );
    if (localMatch != null) {
      final id = localMatch.group(1)!;
      final fallback = localMatch.group(2)?.trim();
      if (fallback == null || fallback.isEmpty) {
        return 'url(#$id)';
      }
      final validFallback = _validateStandalonePaintOrColor(
        tag: tag,
        attrName: attrName,
        value: fallback,
        allowLocalUrlRef: false,
        diagnostics: diagnostics,
      );
      return validFallback == null ? 'url(#$id)' : 'url(#$id) $validFallback';
    }
  }

  // Catch any external or obfuscated url(...) / src(...) / scheme.
  if (_anyUrlOrSchemePattern.hasMatch(_stripControlChars(value))) {
    diagnostics.add(
      SanitizeDiagnostic(
        code: DiagnosticCode.cssUrlBlocked,
        message: 'External or unsafe url(...) in SVG "$attrName" is blocked',
        tagName: tag,
        attributeName: attrName,
        detail: value,
      ),
    );
    return null;
  }

  if (_standaloneHexColorPattern.hasMatch(value)) {
    return value;
  }
  if (cssNamedColors.contains(lower)) {
    return value;
  }
  if (_standaloneColorFuncPattern.hasMatch(value)) {
    return value;
  }

  diagnostics.add(
    SanitizeDiagnostic(
      code: DiagnosticCode.disallowedAttr,
      message: 'Disallowed SVG "$attrName" value "$value"',
      tagName: tag,
      attributeName: attrName,
      detail: value,
    ),
  );
  return null;
}

(double, double, double, double)? _parseViewBox(
  String raw,
  double maxDimension,
) {
  final parts = raw
      .trim()
      .split(RegExp(r'[\s,]+'))
      .where((p) => p.isNotEmpty)
      .toList(growable: false);
  if (parts.length != 4) {
    return null;
  }
  final nums = <double>[];
  for (final part in parts) {
    final parsed = double.tryParse(part);
    if (parsed == null || !parsed.isFinite) {
      return null;
    }
    nums.add(parsed);
  }
  final minX = nums[0];
  final minY = nums[1];
  final width = nums[2];
  final height = nums[3];
  if (minX.abs() > 1e7 || minY.abs() > 1e7) {
    return null;
  }
  if (width <= 0 || height <= 0) {
    return null;
  }
  if (width > maxDimension || height > maxDimension) {
    return null;
  }
  return (minX, minY, width, height);
}

class _ParsedSvgLength {
  const _ParsedSvgLength({required this.px, required this.isPercentage});

  final double px;
  final bool isPercentage;
}

_ParsedSvgLength? _parseSvgCanvasLength(String raw, double maxDimension) {
  final match = _svgLengthPattern.firstMatch(raw.trim());
  if (match == null) {
    return null;
  }
  final numVal = double.tryParse(match.group(1)!);
  if (numVal == null || !numVal.isFinite || numVal <= 0) {
    return null;
  }
  final unit = (match.group(2) ?? '').toLowerCase();
  if (unit == '%') {
    if (numVal > 100.0) {
      return null;
    }
    return _ParsedSvgLength(px: numVal, isPercentage: true);
  }
  final factor = switch (unit) {
    '' || 'px' => 1.0,
    'pt' => 96.0 / 72.0,
    'pc' => 16.0,
    'in' => 96.0,
    'cm' => 96.0 / 2.54,
    'mm' => 96.0 / 25.4,
    'em' || 'rem' => 16.0,
    _ => -1.0,
  };
  if (factor <= 0) {
    return null;
  }
  final px = numVal * factor;
  if (!px.isFinite || px <= 0 || px > maxDimension) {
    return null;
  }
  return _ParsedSvgLength(px: px, isPercentage: false);
}

String? _extractLocalFragmentTarget(dom.Element el) {
  final raw = (_findRawAttr(el, 'href') ?? _findRawAttr(el, 'xlink:href'))
      ?.trim();
  if (raw == null || raw.isEmpty) {
    return null;
  }
  if (_safeSvgFragmentRefPattern.hasMatch(raw)) {
    return raw.substring(1);
  }
  return null;
}

String? _findRawAttr(dom.Element el, String lowerName) {
  for (final entry in el.attributes.entries) {
    if (_svgAttrKeyName(entry.key) == lowerName) {
      return entry.value;
    }
  }
  return null;
}

String _svgLocalName(dom.Element el) => (el.localName ?? '').toLowerCase();

String _svgAttrKeyName(Object key) {
  if (key is dom.AttributeName) {
    final prefix = key.prefix;
    if (prefix != null && prefix.isNotEmpty) {
      return '${prefix.toLowerCase()}:${key.name.toLowerCase()}';
    }
    return key.name.toLowerCase();
  }
  return key.toString().toLowerCase();
}

bool _isEventAttr(String lowerName) =>
    lowerName.length >= 3 && lowerName.startsWith('on');

String _stripControlChars(String raw) {
  final buf = StringBuffer();
  for (final cu in raw.codeUnits) {
    if (cu >= 0x20 && cu != 0x7F) {
      buf.writeCharCode(cu);
    }
  }
  return buf.toString();
}

String _sanitizeSvgClassList(String raw) {
  final kept = <String>[];
  for (final token in raw.split(RegExp(r'\s+'))) {
    if (token.isNotEmpty && _safeSvgClassTokenPattern.hasMatch(token)) {
      kept.add(token);
    }
  }
  return kept.join(' ');
}

void _writeXmlOpeningTag(
  StringBuffer out,
  String tag,
  Map<String, String> attrs,
) {
  out.write('<$tag');
  final keys = attrs.keys.toList()..sort();
  for (final k in keys) {
    out.write(' $k="${_escapeXmlAttr(attrs[k]!)}"');
  }
  out.write('>');
}

String _escapeXmlText(String input) => input
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

String _escapeXmlAttr(String input) => input
    .replaceAll('&', '&amp;')
    .replaceAll('"', '&quot;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

final RegExp _dtdOrEntityPattern = RegExp(
  r'<!\s*(?:doctype|entity|element|attlist|notation)\b',
  caseSensitive: false,
);

final RegExp _xmlStylesheetPiPattern = RegExp(
  r'<\?\s*xml-stylesheet\b',
  caseSensitive: false,
);

final RegExp _xmlProcessingInstructionPattern = RegExp(r'<\?[\s\S]*?\?>');

final RegExp _safeSvgIdPattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_:-]{0,127}$');

final RegExp _safeSvgFragmentRefPattern = RegExp(
  r'^#[A-Za-z_][A-Za-z0-9_:-]{0,127}$',
);

final RegExp _safeSvgClassTokenPattern = RegExp(
  r'^[A-Za-z_-][A-Za-z0-9_-]{0,63}$',
);

final RegExp _safeRasterDataUriPattern = RegExp(
  r'^data:image/(png|jpeg|jpg|webp|gif|bmp);base64,([A-Za-z0-9+/=\s]+)$',
  caseSensitive: false,
);

final RegExp _standaloneLocalUrlWithOptionalFallback = RegExp(
  r'''^url\(\s*['"]?#([A-Za-z_][A-Za-z0-9_:-]{0,127})['"]?\s*\)(?:\s+(.+))?$''',
  caseSensitive: false,
);

final RegExp _anyUrlOrSchemePattern = RegExp(
  r'(?:url|src|expression)\s*\(|\\(?:0{0,4}75|0{0,4}55)|(?:https?|ftp|file|javascript|vbscript|data)\s*:',
  caseSensitive: false,
);

final RegExp _standaloneHexColorPattern = RegExp(
  r'^#(?:[0-9a-f]{3}|[0-9a-f]{4}|[0-9a-f]{6}|[0-9a-f]{8})$',
  caseSensitive: false,
);

final RegExp _standaloneColorFuncPattern = RegExp(
  r'^(?:rgba?|hsla?)\(\s*[0-9.%\s,/+degturnrad-]+\)$',
  caseSensitive: false,
);

final RegExp _svgLengthPattern = RegExp(
  r'^([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)\s*(px|pt|pc|in|cm|mm|em|rem|%)?$',
  caseSensitive: false,
);

const Set<String> _nonRenderingDefTags = <String>{
  'defs',
  'symbol',
  'clippath',
  'mask',
  'pattern',
  'marker',
  'lineargradient',
  'radialgradient',
  'style',
  'title',
  'desc',
};

const Set<String> _drawableSvgTags = <String>{
  'path',
  'rect',
  'circle',
  'ellipse',
  'line',
  'polyline',
  'polygon',
  'text',
  'tspan',
  'textpath',
  'image',
  'use',
};

const Set<String> _allowedStandaloneSvgTags = <String>{
  'svg',
  'g',
  'defs',
  'symbol',
  'switch',
  'use',
  'path',
  'rect',
  'circle',
  'ellipse',
  'line',
  'polyline',
  'polygon',
  'lineargradient',
  'radialgradient',
  'stop',
  'clippath',
  'mask',
  'pattern',
  'marker',
  'text',
  'tspan',
  'textpath',
  'image',
  'style',
  'desc',
  'title',
};

const Map<String, String> _canonicalStandaloneSvgTagNames = <String, String>{
  'lineargradient': 'linearGradient',
  'radialgradient': 'radialGradient',
  'clippath': 'clipPath',
  'textpath': 'textPath',
};

const Map<String, String> _canonicalStandaloneSvgAttrNames = <String, String>{
  'viewbox': 'viewBox',
  'preserveaspectratio': 'preserveAspectRatio',
  'gradientunits': 'gradientUnits',
  'gradienttransform': 'gradientTransform',
  'spreadmethod': 'spreadMethod',
  'clippathunits': 'clipPathUnits',
  'maskunits': 'maskUnits',
  'maskcontentunits': 'maskContentUnits',
  'patternunits': 'patternUnits',
  'patterncontentunits': 'patternContentUnits',
  'patterntransform': 'patternTransform',
  'markerwidth': 'markerWidth',
  'markerheight': 'markerHeight',
  'markerunits': 'markerUnits',
  'refx': 'refX',
  'refy': 'refY',
  'pathlength': 'pathLength',
  'textlength': 'textLength',
  'lengthadjust': 'lengthAdjust',
  'startoffset': 'startOffset',
  'baseprofile': 'baseProfile',
};

const Set<String> _standaloneSvgPaintOrColorAttrs = <String>{
  'fill',
  'stroke',
  'stop-color',
  'color',
  'clip-path',
  'mask',
  'marker-start',
  'marker-mid',
  'marker-end',
};

const Set<String> _standaloneSvgUrlRefAttrs = <String>{
  'fill',
  'stroke',
  'clip-path',
  'mask',
  'marker-start',
  'marker-mid',
  'marker-end',
};

const Set<String> _allowedStandaloneSvgAttrs = <String>{
  'id',
  'class',
  'role',
  'aria-label',
  'aria-hidden',
  'style',
  'version',
  'baseprofile',
  'viewbox',
  'width',
  'height',
  'preserveaspectratio',
  'x',
  'y',
  'x1',
  'y1',
  'x2',
  'y2',
  'cx',
  'cy',
  'fx',
  'fy',
  'fr',
  'r',
  'rx',
  'ry',
  'd',
  'points',
  'pathlength',
  'transform',
  'fill',
  'fill-opacity',
  'fill-rule',
  'stroke',
  'stroke-width',
  'stroke-opacity',
  'stroke-linecap',
  'stroke-linejoin',
  'stroke-dasharray',
  'stroke-dashoffset',
  'stroke-miterlimit',
  'color',
  'opacity',
  'display',
  'visibility',
  'overflow',
  'offset',
  'stop-color',
  'stop-opacity',
  'gradientunits',
  'gradienttransform',
  'spreadmethod',
  'clip-path',
  'clip-rule',
  'clippathunits',
  'mask',
  'maskunits',
  'maskcontentunits',
  'patternunits',
  'patterncontentunits',
  'patterntransform',
  'marker-start',
  'marker-mid',
  'marker-end',
  'markerwidth',
  'markerheight',
  'markerunits',
  'refx',
  'refy',
  'orient',
  'dx',
  'dy',
  'rotate',
  'text-anchor',
  'dominant-baseline',
  'font-family',
  'font-size',
  'font-weight',
  'font-style',
  'letter-spacing',
  'textlength',
  'lengthadjust',
  'startoffset',
  'paint-order',
  'vector-effect',
  'shape-rendering',
  'mix-blend-mode',
};
