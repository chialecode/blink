import 'dart:convert';

import 'package:blink_sanitizer/blink_sanitizer.dart';
import 'package:test/test.dart';

const String _validPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

void main() {
  group('standaloneSvg clean rendering & static color preservation', () {
    test('preserves static colors, gradients, clipPath, symbol, local <use>, safe raster <image>, and parses intrinsic dimensions', () {
      const cleanSvg =
          '''
<?xml version="1.0" encoding="UTF-8"?>
<!-- Generator comment -->
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 320 240" width="320" height="240">
  <metadata><rdf:RDF>ignored</rdf:RDF></metadata>
  <title>Logo</title>
  <desc>Local SVG vector graphic</desc>
  <style>
    <![CDATA[
      .accent { fill: #1E60D5; stroke: rgba(31, 35, 40, 0.8); }
      .grad-fill { fill: url(#grad1); color: rebeccapurple; }
    ]]>
  </style>
  <defs>
    <linearGradient id="grad1" x1="0%" y1="0%" x2="100%" y2="100%">
      <stop offset="0%" stop-color="#1E60D5"/>
      <stop offset="100%" stop-color="hsl(174, 72%, 56%)"/>
    </linearGradient>
    <clipPath id="clip1">
      <rect x="0" y="0" width="320" height="240" rx="12"/>
    </clipPath>
    <symbol id="badge" viewBox="0 0 24 24">
      <circle cx="12" cy="12" r="10" fill="crimson"/>
    </symbol>
  </defs>
  <g clip-path="url(#clip1)">
    <rect x="8" y="8" width="120" height="80" fill="url(#grad1)" stroke="#2B3038" style="fill-opacity: 0.9; stroke-width: 2px"/>
    <use xlink:href="#badge" x="150" y="20" width="48" height="48"/>
    <image href="data:image/png;base64,$_validPngBase64" x="10" y="100" width="32" height="32"/>
    <text x="16" y="200" fill="rgb(31, 35, 40)">你好 BLINK</text>
  </g>
</svg>
''';

      final res = sanitizeStandaloneSvg(cleanSvg);
      expect(res.isBlocked, isFalse);
      expect(res.isValid, isTrue, reason: 'diagnostics: ${res.diagnostics}');
      expect(res.hasDrawableContent, isTrue);
      expect(res.intrinsicWidth, 320.0);
      expect(res.intrinsicHeight, 240.0);
      expect(res.useExpansionCount, 1);
      expect(res.embeddedBase64Bytes, greaterThan(0));
      expect(res.svg, contains('xmlns="http://www.w3.org/2000/svg"'));
      expect(res.svg, contains('viewBox="0 0 320 240"'));
      expect(res.svg, contains('<linearGradient'));
      expect(res.svg, contains('<clipPath'));
      expect(res.svg, contains('stop-color="#1E60D5"'));
      expect(res.svg, contains('stroke="#2B3038"'));
      expect(res.svg, contains('fill: #1E60D5'));
      expect(res.svg, contains('fill: url(#grad1)'));
      expect(res.svg, contains('stop-color="hsl(174, 72%, 56%)"'));
      expect(res.svg, contains('fill="crimson"'));
      expect(res.svg, contains('href="#badge"'));
      expect(res.svg, contains('data:image/png;base64,$_validPngBase64'));
      expect(res.svg, contains('你好 BLINK'));
      expect(res.svg, isNot(contains('<metadata')));

      // Determinism and SanitizeProfile.standaloneSvg delegation.
      final viaProfile = sanitizeBlinkHtml(
        cleanSvg,
        options: const SanitizeOptions(profile: SanitizeProfile.standaloneSvg),
      );
      expect(viaProfile.html, res.svg);
      expect(viaProfile.isValid, isTrue);
    });

    test('marks empty <svg></svg> as having no drawable content', () {
      final res = sanitizeStandaloneSvg(
        '<svg xmlns="http://www.w3.org/2000/svg"></svg>',
      );
      expect(res.isBlocked, isFalse);
      expect(res.hasDrawableContent, isFalse);
    });
  });

  group('standaloneSvg anti-DoS hard blocks', () {
    test(
      'rejects <!DOCTYPE and <!ENTITY (XXE & XML Billion Laughs) pre-parse',
      () {
        const xxeSvg = '''
<?xml version="1.0"?>
<!DOCTYPE svg [
  <!ENTITY xxe SYSTEM "file:///etc/passwd">
]>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <text>&xxe;</text>
</svg>
''';
        final r1 = sanitizeStandaloneSvg(xxeSvg);
        expect(r1.isBlocked, isTrue);
        expect(r1.svg, isEmpty);
        expect(r1.isValid, isFalse);
        expect(
          r1.diagnostics.map((d) => d.code),
          contains(DiagnosticCode.svgDoctypeBlocked),
        );

        const billionLaughs = '''
<!DOCTYPE lolz [
  <!ENTITY lol "lol">
  <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
]>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><text>&lol2;</text></svg>
''';
        final r2 = sanitizeStandaloneSvg(billionLaughs);
        expect(r2.isBlocked, isTrue);
        expect(r2.svg, isEmpty);
        expect(
          r2.diagnostics.map((d) => d.code),
          contains(DiagnosticCode.svgDoctypeBlocked),
        );
      },
    );

    test('rejects payloads exceeding 5 MiB size limit', () {
      final huge =
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">'
          '${' ' * (5 * 1024 * 1024 + 64)}'
          '<rect width="1" height="1"/></svg>';
      final res = sanitizeStandaloneSvg(huge);
      expect(res.isBlocked, isTrue);
      expect(res.svg, isEmpty);
      expect(
        res.diagnostics.map((d) => d.code),
        contains(DiagnosticCode.svgSizeExceeded),
      );
    });

    test('rejects SVGs exceeding element count (20,000) or DOM depth (64)', () {
      // Exact default 20,000 limit tested with 20,005 rects (fast pure Dart).
      final buf = StringBuffer(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">',
      );
      for (var i = 0; i < 20005; i++) {
        buf.write('<rect width="1" height="1"/>');
      }
      buf.write('</svg>');
      final nodeRes = sanitizeStandaloneSvg(buf.toString());
      expect(nodeRes.isBlocked, isTrue);
      expect(nodeRes.svg, isEmpty);
      expect(
        nodeRes.diagnostics.map((d) => d.code),
        contains(DiagnosticCode.svgComplexityExceeded),
      );

      // Deep nesting (> 64).
      final deepBuf = StringBuffer(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">',
      );
      for (var i = 0; i < 70; i++) {
        deepBuf.write('<g>');
      }
      deepBuf.write('<rect width="1" height="1"/>');
      for (var i = 0; i < 70; i++) {
        deepBuf.write('</g>');
      }
      deepBuf.write('</svg>');
      final depthRes = sanitizeStandaloneSvg(deepBuf.toString());
      expect(depthRes.isBlocked, isTrue);
      expect(depthRes.svg, isEmpty);
      expect(
        depthRes.diagnostics.map((d) => d.code),
        contains(DiagnosticCode.svgComplexityExceeded),
      );
    });

    test('blocks <use> circular references, deep nesting (>8), and SVG Billion Laughs (>500)', () {
      // 1. Direct & mutual <use> cycle.
      const cycleSvg = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <defs>
    <g id="a"><use href="#b"/></g>
    <g id="b"><use href="#a"/></g>
  </defs>
  <use href="#a"/>
</svg>
''';
      final rCycle = sanitizeStandaloneSvg(cycleSvg);
      expect(rCycle.isBlocked, isTrue);
      expect(rCycle.svg, isEmpty);
      expect(
        rCycle.diagnostics.map((d) => d.code),
        contains(DiagnosticCode.svgComplexityExceeded),
      );

      // 2. Exponential <use> Billion Laughs (10 * 10 * 10 = 1,000 > 500).
      String repeatUse(String id, int count) =>
          List<String>.filled(count, '<use href="#$id"/>').join();
      final bombSvg =
          '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <defs>
    <g id="g0"><circle cx="5" cy="5" r="4" fill="#000"/></g>
    <g id="g1">${repeatUse('g0', 10)}</g>
    <g id="g2">${repeatUse('g1', 10)}</g>
    <g id="g3">${repeatUse('g2', 10)}</g>
  </defs>
  <use href="#g3"/>
</svg>
''';
      final rBomb = sanitizeStandaloneSvg(bombSvg);
      expect(rBomb.isBlocked, isTrue);
      expect(rBomb.svg, isEmpty);
      expect(
        rBomb.diagnostics.map((d) => d.code),
        contains(DiagnosticCode.svgComplexityExceeded),
      );

      // 3. Nested <use> depth > 8.
      final chainBuf = StringBuffer(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><defs>'
        '<g id="u0"><rect width="1" height="1"/></g>',
      );
      for (var i = 1; i <= 10; i++) {
        chainBuf.write('<g id="u$i"><use href="#u${i - 1}"/></g>');
      }
      chainBuf.write('</defs><use href="#u10"/></svg>');
      final rDepth = sanitizeStandaloneSvg(chainBuf.toString());
      expect(rDepth.isBlocked, isTrue);
      expect(rDepth.svg, isEmpty);
      expect(
        rDepth.diagnostics.map((d) => d.code),
        contains(DiagnosticCode.svgComplexityExceeded),
      );
    });

    test('blocks gradient href cycle', () {
      const gradCycle = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <defs>
    <linearGradient id="g1" href="#g2"/>
    <linearGradient id="g2" href="#g1"/>
  </defs>
  <rect width="100" height="100" fill="url(#g1)"/>
</svg>
''';
      final res = sanitizeStandaloneSvg(gradCycle);
      expect(res.isBlocked, isTrue);
      expect(
        res.diagnostics.map((d) => d.code),
        contains(DiagnosticCode.svgComplexityExceeded),
      );
    });

    test(
      'rejects invalid or oversized viewBox / width / height (> 16,384)',
      () {
        const badCases = <String>[
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 99999 100"><rect width="10" height="10"/></svg>',
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 -10 100"><rect width="10" height="10"/></svg>',
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 0 100"><rect width="10" height="10"/></svg>',
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 NaN 100"><rect width="10" height="10"/></svg>',
          '<svg xmlns="http://www.w3.org/2000/svg" width="20000px" height="100"><rect width="10" height="10"/></svg>',
          '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="500in"><rect width="10" height="10"/></svg>',
        ];
        for (final payload in badCases) {
          final res = sanitizeStandaloneSvg(payload);
          expect(res.isBlocked, isTrue, reason: 'should block: $payload');
          expect(res.svg, isEmpty);
          expect(
            res.diagnostics.map((d) => d.code),
            contains(DiagnosticCode.svgInvalidDimension),
          );
        }
      },
    );

    test(
      'blocks embedded base64 images exceeding 4 MiB cumulative decoded budget',
      () {
        final b64 = base64Encode(List<int>.filled(256, 0x41));
        final svg =
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">'
            '<image href="data:image/png;base64,$b64" width="10" height="10"/>'
            '<image href="data:image/png;base64,$b64" width="10" height="10"/>'
            '</svg>';
        final res = sanitizeStandaloneSvg(
          svg,
          limits: const StandaloneSvgLimits(maxEmbeddedBase64Bytes: 300),
        );
        expect(res.isBlocked, isTrue);
        expect(res.svg, isEmpty);
        expect(
          res.diagnostics.map((d) => d.code),
          contains(DiagnosticCode.svgSizeExceeded),
        );
      },
    );
  });

  group('standaloneSvg XSS, active tags & external URL stripping', () {
    test('strips <script>, <foreignObject>, <iframe>, <a>, SMIL, <?xml-stylesheet?>, on*, external href/xlink:href, and SVG/HTML data URIs', () {
      const maliciousSvg = '''
<?xml-stylesheet type="text/css" href="https://evil.example/a.css"?>
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 100 100" onload="alert(1)">
  <script>alert('xss')</script>
  <foreignObject width="100" height="100"><div xmlns="http://www.w3.org/1999/xhtml"><script>alert(2)</script></div></foreignObject>
  <iframe src="https://evil.example"></iframe>
  <a href="https://evil.example/phish"><rect width="20" height="20" fill="#ff0000"/></a>
  <animate attributeName="x" from="0" to="10"/>
  <animateTransform attributeName="transform" type="rotate"/>
  <set attributeName="fill" to="red"/>
  <use href="https://evil.example/sprite.svg#icon"/>
  <use xlink:href="javascript:alert(3)"/>
  <image href="https://evil.example/track.png" width="10" height="10"/>
  <image href="file:///synthetic/local-secret.txt" width="10" height="10"/>
  <image href="data:image/svg+xml;base64,PHN2Zz48c2NyaXB0PmFsZXJ0KDEpPC9zY3JpcHQ+PC9zdmc+" width="10" height="10"/>
  <image href="data:text/html;base64,PHNjcmlwdD4=" width="10" height="10"/>
  <rect x="10" y="10" width="80" height="80" fill="url(https://evil.example/g.svg#x)" stroke="#00aa00" onclick="alert(4)" ONMOUSEOVER="alert(5)"/>
  <circle cx="50" cy="50" r="20" fill="#1E60D5"/>
</svg>
''';

      final res = sanitizeStandaloneSvg(maliciousSvg);
      expect(res.isBlocked, isFalse);
      expect(res.isValid, isFalse);
      expect(res.hasDrawableContent, isTrue);

      final lower = res.svg.toLowerCase();
      expect(lower, isNot(contains('<script')));
      expect(lower, isNot(contains('foreignobject')));
      expect(lower, isNot(contains('<iframe')));
      expect(lower, isNot(contains('<a ')));
      expect(lower, isNot(contains('<animate')));
      expect(lower, isNot(contains('<set')));
      expect(lower, isNot(contains('onload')));
      expect(lower, isNot(contains('onclick')));
      expect(lower, isNot(contains('onmouseover')));
      expect(lower, isNot(contains('evil.example')));
      expect(lower, isNot(contains('javascript:')));
      expect(lower, isNot(contains('file:///')));
      expect(lower, isNot(contains('image/svg+xml')));
      expect(lower, isNot(contains('text/html')));
      expect(lower, isNot(contains('xml-stylesheet')));
      // Legitimate static vector shapes & colors survive.
      expect(res.svg, contains('fill="#1E60D5"'));
      expect(res.svg, contains('stroke="#00aa00"'));
    });

    test('blocks CSS @import, obfuscated \\75 rl(), and external url() inside SVG style & <style>', () {
      const cssAttackSvg = r'''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <style>
    @import url("https://evil.example/exfil.css");
    @\69 mport "https://evil.example/escaped.css";
    .bad { fill: \75 rl(https://evil.example/a.svg#g); behavior: url(x.htc); }
    .good { fill: #2457B2; stroke: url(#localGrad); }
  </style>
  <defs><linearGradient id="localGrad"><stop offset="0%" stop-color="#fff"/></linearGradient></defs>
  <rect width="50" height="50" class="good" style="fill: url(https://evil.example/b.png); stroke: #123456"/>
</svg>
''';
      final res = sanitizeStandaloneSvg(cssAttackSvg);
      expect(res.isBlocked, isFalse);
      expect(res.isValid, isFalse);
      expect(res.svg, isNot(contains('evil.example')));
      expect(res.svg, isNot(contains('@import')));
      expect(res.svg, isNot(contains('behavior')));
      expect(res.svg, contains('fill: #2457B2'));
      expect(res.svg, contains('stroke: url(#localGrad)'));
      expect(res.svg, contains('stroke: #123456'));
      expect(
        res.diagnostics.map((d) => d.code),
        contains(DiagnosticCode.cssUrlBlocked),
      );
    });

    test('escapes XML special characters inside <style> (e.g. & in font-family) for well-formed XML', () {
      const svgWithAmpCss = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <style>
    .label { font-family: "A & B", sans-serif; fill: #2457B2; }
  </style>
  <text x="10" y="20" class="label">Hi &amp; Bye</text>
</svg>
''';
      final res = sanitizeStandaloneSvg(svgWithAmpCss);
      expect(res.isBlocked, isFalse);
      expect(res.svg, contains('fill: #2457B2'));
      expect(res.svg, contains('&amp;'));
      // No unescaped raw `&` outside XML entities inside `<style>...</style>`.
      final styleMatch = RegExp(r'<style>([\s\S]*?)</style>')
          .firstMatch(res.svg);
      expect(styleMatch, isNotNull);
      expect(
        RegExp(r'&(?!amp;|lt;|gt;|quot;|apos;|#\d+;|#x[0-9a-fA-F]+;)')
            .hasMatch(styleMatch!.group(1)!),
        isFalse,
      );
    });
  });

  group('standaloneSvg single-source anti-DoS bypass regressions', () {
    test('blocks empty/invalid href shadowing valid xlink:href on <use> and gradients', () {
      const useCycleBypass = '''
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 100 100">
  <defs>
    <g id="a"><use href="" xlink:href="#b"/></g>
    <g id="b"><use href="https://evil.example/x" xlink:href="#a"/></g>
  </defs>
  <use href="" xlink:href="#a"/>
</svg>
''';
      final useRes = sanitizeStandaloneSvg(useCycleBypass);
      expect(useRes.isBlocked, isTrue);
      expect(useRes.svg, isEmpty);

      const gradCycleBypass = '''
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 100 100">
  <defs>
    <linearGradient id="g1" href="https://evil.example/x" xlink:href="#g2"/>
    <linearGradient id="g2" href="" xlink:href="#g1"/>
  </defs>
  <rect width="50" height="50" fill="url(#g1)"/>
</svg>
''';
      final gradRes = sanitizeStandaloneSvg(gradCycleBypass);
      expect(gradRes.isBlocked, isTrue);
      expect(gradRes.svg, isEmpty);
    });

    test('blocks control-character smuggled href (e.g. &#x01;#b) cycle and expansion bypass', () {
      const ctrlCycleSvg = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <defs>
    <g id="a"><use href="&#x01;#b"/></g>
    <g id="b"><use href="&#x02;#a"/></g>
  </defs>
  <use href="&#x01;#a"/>
</svg>
''';
      final ctrlCycleRes = sanitizeStandaloneSvg(ctrlCycleSvg);
      expect(ctrlCycleRes.isBlocked, isTrue);
      expect(ctrlCycleRes.svg, isEmpty);

      final bombBuf = StringBuffer(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><defs>',
      );
      bombBuf.write('<rect id="g0" width="1" height="1"/>');
      for (var level = 1; level <= 3; level++) {
        bombBuf.write('<g id="g$level">');
        for (var i = 0; i < 10; i++) {
          bombBuf.write('<use href="&#x01;#g${level - 1}"/>');
        }
        bombBuf.write('</g>');
      }
      bombBuf.write('</defs><use href="&#x01;#g3"/></svg>');
      final bombRes = sanitizeStandaloneSvg(bombBuf.toString());
      expect(bombRes.isBlocked, isTrue);
      expect(bombRes.svg, isEmpty);
    });

    test('blocks dropped-element ID shadowing (<metadata>/<script>/href-less <use>) and strips duplicate surviving IDs', () {
      const metadataShadowCycle = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <defs>
    <metadata id="a"/>
    <script id="b">alert(1)</script>
    <g id="a"><use href="#b"/></g>
    <g id="b"><use href="#a"/></g>
  </defs>
  <use href="#a"/>
</svg>
''';
      final metaRes = sanitizeStandaloneSvg(metadataShadowCycle);
      expect(metaRes.isBlocked, isTrue);
      expect(metaRes.svg, isEmpty);

      const brokenUseShadowCycle = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <defs>
    <use id="a"/>
    <g id="a"><use href="#b"/></g>
    <g id="b"><use href="#a"/></g>
  </defs>
  <use href="#a"/>
</svg>
''';
      final brokenUseRes = sanitizeStandaloneSvg(brokenUseShadowCycle);
      expect(brokenUseRes.isBlocked, isTrue);
      expect(brokenUseRes.svg, isEmpty);

      const dupSurvivingId = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
  <defs>
    <rect id="dup" width="10" height="10" fill="#111111"/>
    <g id="dup"><circle r="5" fill="#222222"/></g>
  </defs>
  <use href="#dup"/>
</svg>
''';
      final dupRes = sanitizeStandaloneSvg(dupSurvivingId);
      expect(dupRes.isBlocked, isFalse);
      expect(RegExp(r'id="dup"').allMatches(dupRes.svg).length, 1);
    });

    test('bounds unreferenced <defs> <use> virtual-node explosion under Pass 3 traversal budget', () {
      final buf = StringBuffer(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><defs>',
      );
      buf.write('<g id="big">');
      for (var i = 0; i < 200; i++) {
        buf.write('<rect width="1" height="1"/>');
      }
      buf.write('</g>');
      // 5 * 5 = 25 expansions (< 500 expansion limit) but 25 * 200 = 5,000 virtual nodes (> 600 cap).
      buf.write('<g id="u1">');
      for (var i = 0; i < 5; i++) {
        buf.write('<use href="#big"/>');
      }
      buf.write('</g><g id="u2">');
      for (var i = 0; i < 5; i++) {
        buf.write('<use href="#u1"/>');
      }
      buf.write(
        '</g></defs><rect width="10" height="10" fill="#1E60D5"/></svg>',
      );

      final res = sanitizeStandaloneSvg(
        buf.toString(),
        limits: const StandaloneSvgLimits(
          maxElementCount: 300,
          maxUseExpansions: 500,
        ),
      );
      expect(res.isBlocked, isTrue);
      expect(res.svg, isEmpty);
      expect(
        res.diagnostics.map((d) => d.code),
        contains(DiagnosticCode.svgComplexityExceeded),
      );
    });
  });
}
