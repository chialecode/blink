import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Builds Windows sample paths without literal drive prefixes in source:
/// `%` stands for drive C and `^` for drive d.
String w(String template) =>
    template.replaceAll('%', 'C${":"}').replaceAll('^', 'd${":"}');

void main() {
  group('toNfc', () {
    test('ASCII and CJK take the zero-allocation fast path (PT-07)', () {
      for (final input in <String>[
        '',
        'notes/2026-12-05 plan.md',
        '笔记.md',
        '小记/2026/12/会议纪要.md',
        '\u3400\u4DBF\u4E00\u9FFF',
      ]) {
        expect(identical(toNfc(input), input), isTrue, reason: input);
      }
    });

    test(
      'composes CJK compatibility, kana, hangul and Latin marks (PT-07)',
      () {
        expect(toNfc('\uFA1B.md'), '\u798F.md'); // 福 compatibility ideograph
        expect(toNfc('\u304B\u3099.md'), '\u304C.md'); // か + ゙ → が
        expect(toNfc('\u1112\u1161\u11AB.md'), '\uD55C.md'); // jamo → 한
        expect(toNfc('e\u0302\u0323.md'), '\u1EC7.md'); // ệ, marks reordered
        expect(toNfc('e\u0301'), '\u00E9');
        expect(toNfc('\u212B'), '\u00C5'); // Angstrom sign
      },
    );

    test('never applies compatibility (NFKC) mappings', () {
      expect(toNfc('COM\u00B9'), 'COM\u00B9');
      expect(
        toNfc('\uFF21\u2F00'),
        '\uFF21\u2F00',
      ); // fullwidth A, Kangxi radical
      expect(toNfc('\uFB01'), '\uFB01'); // ﬁ ligature
    });

    test('tolerates unpaired surrogates', () {
      expect(toNfc('a\uD800b'), 'a\uD800b');
      expect(canonicalKey('A\uDC00\u00C9'), 'a\uDC00\u00E9');
    });

    test('keeps emoji ZWJ sequences intact', () {
      const family = '\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}';
      expect(toNfc('$family.md'), '$family.md');
    });
  });

  group('canonicalKey', () {
    test('ASCII folds A-Z only', () {
      expect(canonicalKey('Notes/README.MD'), 'notes/readme.md');
      expect(canonicalKey('a-b_c 1.md'), 'a-b_c 1.md');
      expect(canonicalKey('会议/Plan.MD'), '会议/plan.md');
    });

    test('case-only renames share a key (PT-10)', () {
      expect(canonicalKey('Note.md'), canonicalKey('note.md'));
      expect(canonicalKey('SubDir/a.md'), canonicalKey('subdir/a.md'));
    });

    test('normalization variants share a key (PT-08)', () {
      expect(canonicalKey('\u00E9.md'), canonicalKey('e\u0301.md'));
      expect(canonicalKey('\uFA1B.md'), canonicalKey('\u798F.md'));
      expect(canonicalKey('\u00C9.md'), canonicalKey('e\u0301.md'));
    });

    test('Turkish dotted/dotless I follow C+F, not T (PT-09)', () {
      expect(canonicalKey('I.md'), isNot(canonicalKey('\u0131.md')));
      expect(canonicalKey('\u0130.md'), canonicalKey('i\u0307.md'));
      expect(canonicalKey('\u0130.md'), isNot(canonicalKey('i.md')));
      expect(canonicalKey('\u0130'), 'i\u0307');
      // Dart's own toLowerCase drops the dot; the key must not.
      expect('\u0130'.toLowerCase(), isNot(canonicalKey('\u0130')));
    });

    test('Greek sigma forms are equal (PT-09)', () {
      final upper = canonicalKey('\u03A3');
      expect(canonicalKey('\u03C3'), upper);
      expect(canonicalKey('\u03C2'), upper);
      expect(
        canonicalKey('\u039F\u0394\u039F\u03A3'),
        canonicalKey('\u03BF\u03B4\u03BF\u03C2'),
      );
    });

    test('sharp s full folding (PT-09)', () {
      final expected = canonicalKey('strasse');
      expect(canonicalKey('Stra\u00DFe'), expected);
      expect(canonicalKey('STRASSE'), expected);
      expect(canonicalKey('STRA\u1E9EE'), expected);
    });

    test('Cherokee folds to uppercase', () {
      expect(canonicalKey('\uAB70'), '\u13A0');
      expect(canonicalKey('\u13A0'), '\u13A0');
      expect(canonicalKey('\u13F8'), '\u13F0');
      expect(canonicalKey('\uABBF'), '\u13EF');
    });

    test('other simple and full folds', () {
      expect(canonicalKey('\u212A'), 'k'); // Kelvin sign
      expect(canonicalKey('\u017F'), 's'); // long s
      expect(canonicalKey('\u00B5'), '\u03BC'); // micro sign
      expect(canonicalKey('\uFB03'), 'ffi'); // ﬃ
      expect(canonicalKey('\u0149'), '\u02BCn');
      expect(canonicalKey('\u0390'), '\u0390'); // ΐ recomposed by NFC
      expect(canonicalKey('\u1FB3'), '\u03B1\u03B9'); // ᾳ
      expect(canonicalKey('\u{10400}'), '\u{10428}'); // Deseret
      expect(canonicalKey('\u{1E900}'), '\u{1E922}'); // Adlam
      expect(canonicalKey('\u0100\u0101'), '\u0101\u0101');
      expect(canonicalKey('\u0410\u042F'), '\u0430\u044F'); // Cyrillic
    });

    test('characters without a fold are kept', () {
      expect(canonicalKey('\u0131'), '\u0131');
      expect(canonicalKey('\u{1F600}.md'), '\u{1F600}.md');
      expect(canonicalKey('\u00DF'.toUpperCase()), 'ss');
    });

    test('is idempotent for every code point', () {
      final failures = <String>[];
      for (var cp = 0x80; cp <= 0x1FFFF; cp++) {
        if (cp >= 0xD800 && cp <= 0xDFFF) continue;
        final once = canonicalKey(String.fromCharCode(cp));
        if (canonicalKey(once) != once) failures.add(cp.toRadixString(16));
      }
      expect(failures, isEmpty);
    });
  });

  group('isWindowsReservedName', () {
    test('matches the 32 reserved stems with any extension (PT-01)', () {
      for (final name in <String>[
        'CON',
        'nul.txt',
        'PRN.tar.gz',
        'NUL   .md',
        'COM\u00B9.md',
        'LPT\u00B3 .txt',
        'CONIN\$',
        'conout\$.log',
        'AUX',
        'aux',
        'Com1',
        'COM0',
        'LPT0.md',
        'com\u00B2',
        'CON.',
        'CON  ',
        'NUL..md',
      ]) {
        expect(isWindowsReservedName(name), isTrue, reason: name);
      }
      for (final stem in windowsReservedNames) {
        expect(isWindowsReservedName(stem), isTrue, reason: stem);
        expect(isWindowsReservedName('$stem.md'), isTrue, reason: stem);
      }
      expect(windowsReservedNames, hasLength(32));
    });

    test('does not flag look-alikes (PT-02)', () {
      for (final name in <String>[
        'CON1.md',
        'COM10.md',
        'NULL.md',
        '_CON.md',
        'my.CON',
        '.CON',
        '.blink-private',
        ' CON',
        'CONIN',
        'COM\u2074', // superscript four is not a device
        'LPT',
        'CO N',
        '',
        '.',
        '..',
        '\uFF23ON', // fullwidth C
      ]) {
        expect(isWindowsReservedName(name), isFalse, reason: name);
      }
    });
  });

  group('isSafeFileName', () {
    test('accepts ordinary names', () {
      for (final name in <String>[
        'note.md',
        '笔记 2026-12-05.md',
        '.gitignore',
        '.blink-private',
        ' leading space.md',
        'e\u0301.md', // non-NFC is still writable as-is
        '\u{1F468}\u200D\u{1F469}\u200D\u{1F467}.md',
        'a' * safeSegmentMaxUtf16Units,
        '笔' * 60, // 180 UTF-8 bytes
      ]) {
        expect(isSafeFileName(name), isTrue, reason: name);
      }
    });

    test('rejects unsafe names (PT-03/PT-04)', () {
      for (final name in <String>[
        '',
        '.',
        '..',
        '2026: 复盘.md',
        'a\u0000b.md',
        'a<b.md',
        'a>b.md',
        'a"b.md',
        'a/b.md',
        'a\\b.md',
        'a|b.md',
        'a?b.md',
        'a*b.md',
        'a\tb.md',
        'a\nb.md',
        'a\u007Fb.md',
        'draft.',
        'draft...',
        'todo ',
        'a. . ',
        '...',
        'CON.md',
        'lpt\u00B9',
        'a\uD800b.md',
        'a\uDC00b.md',
        'a' * (safeSegmentMaxUtf16Units + 1),
        '笔' * 61, // 183 UTF-8 bytes
      ]) {
        expect(isSafeFileName(name), isFalse, reason: name);
      }
    });
  });

  group('sanitizeFileName', () {
    test('strips reserved characters and controls (PT-03)', () {
      expect(sanitizeFileName('2026: 复盘.md'), '2026 复盘.md');
      expect(sanitizeFileName('a\u0000b.md'), 'ab.md');
      expect(sanitizeFileName('a<b|c?d*e.md'), 'abcde.md');
      expect(sanitizeFileName('a\tb.md'), 'ab.md');
      expect(sanitizeFileName('a\nb.md'), 'ab.md');
      expect(sanitizeFileName('a"b/c\\d>e.md'), 'abcde.md');
      expect(sanitizeFileName('a\u007F\u0085\u009Fb.md'), 'ab.md');
    });

    test('trims trailing dots/spaces and strips bidi controls (PT-04)', () {
      expect(sanitizeFileName('draft.'), 'draft');
      expect(sanitizeFileName('draft...'), 'draft');
      expect(sanitizeFileName('todo '), 'todo');
      expect(sanitizeFileName('a. . '), 'a');
      expect(sanitizeFileName('...'), '未命名');
      expect(sanitizeFileName('.'), '未命名');
      expect(sanitizeFileName('..'), '未命名');
      expect(sanitizeFileName('report\u202Edm.exe'), 'reportdm.exe');
      expect(sanitizeFileName('a\u200E\u200F\u061C\u202A\u2066\u2069b'), 'ab');
    });

    test('prefixes reserved names', () {
      expect(sanitizeFileName('CON'), '_CON');
      expect(sanitizeFileName('CON.md'), '_CON.md');
      expect(sanitizeFileName('nul.txt'), '_nul.txt');
      expect(sanitizeFileName('COM\u00B9.md'), '_COM\u00B9.md');
      expect(sanitizeFileName('NUL   .md'), '_NUL   .md');
      expect(sanitizeFileName('CON.'), '_CON');
      expect(sanitizeFileName('CON1.md'), 'CON1.md');
    });

    test('applies NFC after stripping', () {
      expect(sanitizeFileName('e\u0301.md'), '\u00E9.md');
      expect(sanitizeFileName('e\u0000\u0301.md'), '\u00E9.md');
      expect(sanitizeFileName('\uFA1B.md'), '\u798F.md');
    });

    test('removes unpaired surrogates but keeps pairs', () {
      expect(sanitizeFileName('a\uD800b\uDC00c.md'), 'abc.md');
      expect(sanitizeFileName('\u{1F600}.md'), '\u{1F600}.md');
    });

    test('uses the fallback when nothing remains', () {
      expect(sanitizeFileName(''), '未命名');
      expect(sanitizeFileName('???'), '未命名');
      expect(sanitizeFileName('   '), '未命名');
      expect(sanitizeFileName('<>', fallback: 'Untitled'), 'Untitled');
      expect(sanitizeFileName('<>', fallback: 'CON'), '_CON');
      expect(sanitizeFileName('<>', fallback: '?'), '_');
    });

    test('truncates by grapheme to the segment budget, keeping ext', () {
      final longCjk = '${'笔' * 100}.md'; // 303 UTF-8 bytes
      final cjk = sanitizeFileName(longCjk);
      expect(cjk.endsWith('.md'), isTrue);
      expect(cjk, '${'笔' * 59}.md'); // 177 + 3 bytes
      expect(isSafeFileName(cjk), isTrue);

      final longAscii = '${'a' * 300}.tar.gz';
      final ascii = sanitizeFileName(longAscii);
      expect(ascii, '${'a' * (180 - 7)}.tar.gz');

      const family = '\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}';
      final emoji = sanitizeFileName('${family * 20}.md');
      expect(emoji.endsWith('.md'), isTrue);
      final stem = emoji.substring(0, emoji.length - 3);
      expect(stem.length % family.length, 0, reason: 'no split cluster');
      expect(stem.replaceAll(family, ''), isEmpty);
      expect(isSafeFileName(emoji), isTrue);
    });

    test('trims a truncated stem that ends in dots or spaces', () {
      final name = sanitizeFileName('${'a' * 179} bbbb');
      expect(name, 'a' * 179);
    });

    test('cuts an oversized single grapheme at code point boundaries', () {
      final zalgo = 'a${'\u0301' * 400}';
      final result = sanitizeFileName(zalgo);
      expect(isSafeFileName(result), isTrue);
      expect(result.startsWith('\u00E1'), isTrue);
    });

    test('truncation exposing a reserved stem is re-prefixed', () {
      // Clusters: C, O, N, ' ', then one oversized cluster that is dropped;
      // the kept `CON ` trims to `CON`, which must be prefixed again.
      final result = sanitizeFileName('CON x${'\u20DD' * 300}');
      expect(result, '_CON');
    });

    test('output is always safe', () {
      for (final input in <String>[
        'Q&A: 2026?.md',
        'CON.md',
        'a. . ',
        ' \u0000 ',
        '<<<>>>.md',
        '${'测' * 200}.markdown',
        'x' * 1000,
        '..\\..\\etc/passwd',
        'LPT\u00B3 .txt',
        '\u202E\u202E',
        '.gitignore',
      ]) {
        expect(isSafeFileName(sanitizeFileName(input)), isTrue, reason: input);
      }
    });
  });

  group('splitStemAndExt', () {
    ({String stem, String ext}) split(String name) => splitStemAndExt(name);

    test('handles ordinary, dot-file and compound names (PT-11)', () {
      expect(split('note.md'), (stem: 'note', ext: '.md'));
      expect(split('.gitignore'), (stem: '.gitignore', ext: ''));
      expect(split('.config.json'), (stem: '.config', ext: '.json'));
      expect(split('archive.tar.gz'), (stem: 'archive', ext: '.tar.gz'));
      expect(split('Backup.TAR.ZST'), (stem: 'Backup', ext: '.TAR.ZST'));
      expect(split('a.tar.lz4'), (stem: 'a', ext: '.tar.lz4'));
      expect(split('v1.2.3.md'), (stem: 'v1.2.3', ext: '.md'));
      expect(split('2026.12 会议'), (stem: '2026.12 会议', ext: ''));
      expect(split('release.v2.0'), (stem: 'release.v2.0', ext: ''));
      expect(split('foo (2).md'), (stem: 'foo (2)', ext: '.md'));
      expect(split('photo.JPEG'), (stem: 'photo', ext: '.JPEG'));
      expect(split('track.mp3'), (stem: 'track', ext: '.mp3'));
    });

    test('edge cases', () {
      expect(split(''), (stem: '', ext: ''));
      expect(split('README'), (stem: 'README', ext: ''));
      expect(split('a.'), (stem: 'a.', ext: ''));
      expect(split('.md'), (stem: '.md', ext: ''));
      expect(split('..foo.md'), (stem: '..foo', ext: '.md'));
      expect(split('a.12345'), (stem: 'a.12345', ext: ''));
      expect(split('a.${'b' * 16}'), (stem: 'a', ext: '.${'b' * 16}'));
      expect(split('a.${'b' * 17}'), (stem: 'a.${'b' * 17}', ext: ''));
      expect(split('a.m d'), (stem: 'a.m d', ext: ''));
      expect(split('a.笔记'), (stem: 'a.笔记', ext: ''));
      expect(split('.tar.gz'), (stem: '.tar', ext: '.gz'));
    });
  });

  group('dedupeName', () {
    String dedupe(String name, Set<String> taken) => dedupeName(
      name,
      (candidate) => taken.contains(canonicalKey(candidate)),
    );

    Set<String> keys(Iterable<String> names) => names.map(canonicalKey).toSet();

    test('returns the desired name when free', () {
      expect(dedupe('foo.md', <String>{}), 'foo.md');
    });

    test('PT-11 expectations', () {
      expect(dedupe('.gitignore', keys(['.gitignore'])), '.gitignore (2)');
      expect(
        dedupe('archive.tar.gz', keys(['archive.tar.gz'])),
        'archive (2).tar.gz',
      );
      expect(dedupe('v1.2.3.md', keys(['v1.2.3.md'])), 'v1.2.3 (2).md');
      expect(dedupe('2026.12 会议', keys(['2026.12 会议'])), '2026.12 会议 (2)');
      expect(dedupe('foo (2).md', keys(['foo (2).md'])), 'foo (3).md');
      expect(dedupe('foo (0).md', keys(['foo (0).md'])), 'foo (0) (2).md');
      expect(dedupe('foo (1).md', keys(['foo (1).md'])), 'foo (1) (2).md');
      expect(dedupe('foo (02).md', keys(['foo (02).md'])), 'foo (02) (2).md');
      expect(
        dedupe('foo (1000000).md', keys(['foo (1000000).md'])),
        'foo (1000000) (2).md',
      );
      expect(
        dedupe(
          'foo (99999999999999999999).md',
          keys(['foo (99999999999999999999).md']),
        ),
        'foo (99999999999999999999) (2).md',
      );
      expect(
        dedupe('foo (999999).md', keys(['foo (999999).md'])),
        'foo (1000000).md',
      );
    });

    test('increments past taken counters and is idempotent', () {
      final taken = keys(['foo.md', 'foo (2).md', 'foo (3).md']);
      expect(dedupe('foo.md', taken), 'foo (4).md');
      expect(dedupe('foo (2).md', taken), 'foo (4).md');
      expect(dedupe('foo (4).md', taken), 'foo (4).md');
    });

    test('uses the caller-supplied comparison (case-insensitive here)', () {
      final taken = keys(['Note.md', 'NOTE (2).md']);
      expect(dedupe('note.md', taken), 'note (3).md');
      expect(dedupeName('note.md', (c) => c == 'Note.md'), 'note.md');
    });

    test('works for folders and names without extensions', () {
      expect(dedupe('Projects', keys(['projects'])), 'Projects (2)');
      expect(dedupe('README', keys(['README'])), 'README (2)');
    });

    test('keeps generated names inside the safe segment budget', () {
      final desired = '${'笔' * 59}.md'; // exactly 180 bytes
      expect(isSafeFileName(desired), isTrue);
      final result = dedupe(desired, keys([desired]));
      expect(isSafeFileName(result), isTrue);
      expect(result.endsWith(' (2).md'), isTrue);
    });

    test('falls back to a hash suffix after 10,000 collisions', () {
      var calls = 0;
      final result = dedupeName('foo.md', (candidate) {
        calls++;
        return candidate == 'foo.md' ||
            RegExp(r'^foo \(\d+\)\.md$').hasMatch(candidate);
      });
      expect(result, matches(RegExp(r'^foo ~[0-9a-f]{8}\.md$')));
      expect(calls, 10002);
      // Deterministic.
      expect(
        dedupeName('foo.md', (c) => c == 'foo.md' || c.contains('(')),
        result,
      );
    });

    test('throws when every candidate is taken', () {
      expect(() => dedupeName('foo.md', (_) => true), throwsStateError);
    });
  });

  group('exceedsWindowsPathBudget', () {
    String pathOfLength(int length) {
      final root = w(r'%\vault\');
      return root + 'a' * (length - root.length);
    }

    test('prompts strictly above 240 UTF-16 units (PT-06)', () {
      expect(exceedsWindowsPathBudget(pathOfLength(240)), isFalse);
      expect(exceedsWindowsPathBudget(pathOfLength(241)), isTrue);
      expect(exceedsWindowsPathBudget(pathOfLength(242)), isTrue);
      expect(exceedsWindowsPathBudget(pathOfLength(100), budget: 99), isTrue);
    });

    test('ignores the extended-length prefix', () {
      expect(exceedsWindowsPathBudget('\\\\?\\${pathOfLength(240)}'), isFalse);
    });

    test('counts UTF-16 code units', () {
      final path = '${pathOfLength(238)}\u{1F600}';
      expect(path.length, 240);
      expect(exceedsWindowsPathBudget(path), isFalse);
      expect(exceedsWindowsPathBudget('$path\u{1F600}'), isTrue);
    });
  });

  group('extended-length paths', () {
    test('drive paths get \\\\?\\ and are normalized', () {
      expect(toExtendedLengthPath(w(r'%\a\b')), w(r'\\?\%\a\b'));
      expect(toExtendedLengthPath(w('%/a/b/')), w(r'\\?\%\a\b'));
      expect(toExtendedLengthPath(w(r'^\a\.\x\..\b')), w(r'\\?\^\a\b'));
      expect(toExtendedLengthPath(w(r'%\')), w(r'\\?\%\'));
      expect(toExtendedLengthPath(w(r'%\笔记\é.md')), w(r'\\?\%\笔记\é.md'));
    });

    test('UNC paths get \\\\?\\UNC\\', () {
      expect(
        toExtendedLengthPath(r'\\server\share\x'),
        r'\\?\UNC\server\share\x',
      );
      expect(
        toExtendedLengthPath(r'\\server/share/a/../x'),
        r'\\?\UNC\server\share\x',
      );
    });

    test('prefixed, device, relative and POSIX paths are unchanged', () {
      for (final path in <String>[
        w(r'\\?\%\a'),
        r'\\?\UNC\server\share',
        r'\\.\COM1',
        r'a\b',
        r'C:a\b',
        r'\a\b',
        '/srv/vault/a.md',
        '//server/share',
        '',
      ]) {
        expect(toExtendedLengthPath(path), path, reason: path);
      }
    });

    test('strip is the inverse', () {
      for (final path in <String>[w(r'%\a\b'), w(r'%\'), r'\\server\share\x']) {
        expect(stripExtendedLengthPrefix(toExtendedLengthPath(path)), path);
      }
      expect(stripExtendedLengthPrefix(r'\\?\unc\server\x'), r'\\server\x');
      expect(stripExtendedLengthPrefix(w(r'%\a')), w(r'%\a'));
      expect(stripExtendedLengthPrefix('/srv/a'), '/srv/a');
      expect(
        stripExtendedLengthPrefix(r'\\?\Volume{0000}\a'),
        r'\\?\Volume{0000}\a',
      );
      expect(stripExtendedLengthPrefix(r'\\?\'), r'\\?\');
    });

    test('stripping makes p.windows.relative work', () {
      final extended = toExtendedLengthPath(w(r'%\vault\a\b.md'));
      expect(
        p.windows.relative(
          stripExtendedLengthPrefix(extended),
          from: w(r'%\vault'),
        ),
        r'a\b.md',
      );
    });
  });

  group('toLogicalRelPath', () {
    test('uses / separators without leading or trailing slashes', () {
      expect(toLogicalRelPath('notes/2026/a.md'), 'notes/2026/a.md');
      expect(toLogicalRelPath('/notes//a.md/'), 'notes/a.md');
      expect(toLogicalRelPath('./notes/./a.md'), 'notes/a.md');
      expect(toLogicalRelPath('a.md'), 'a.md');
      expect(toLogicalRelPath(''), '');
    });

    test('backslash is a separator only on Windows', () {
      expect(
        toLogicalRelPath(r'notes\2026\a.md', windows: true),
        'notes/2026/a.md',
      );
      expect(toLogicalRelPath(r'.\notes\.\a.md\', windows: true), 'notes/a.md');
      expect(
        toLogicalRelPath(r'notes\2026\a.md', windows: false),
        r'notes\2026\a.md',
      );
      expect(toLogicalRelPath(r'a\b/c.md', windows: false), r'a\b/c.md');
      expect(
        toLogicalRelPath(r'a\b.md'),
        Platform.isWindows ? 'a/b.md' : r'a\b.md',
      );
    });

    test('normalizes to NFC', () {
      expect(toLogicalRelPath('cafe\u0301/\uFA1B.md'), 'caf\u00E9/\u798F.md');
      final cjk = '笔记/a.md';
      expect(toLogicalRelPath(cjk), cjk);
    });

    test('keeps case and dot-files', () {
      expect(toLogicalRelPath('Notes/.blink-private'), 'Notes/.blink-private');
    });

    test('rejects .. segments', () {
      expect(() => toLogicalRelPath('a/../b.md'), throwsArgumentError);
      expect(
        () => toLogicalRelPath(r'..\b.md', windows: true),
        throwsArgumentError,
      );
      expect(toLogicalRelPath(r'..\b.md', windows: false), r'..\b.md');
      expect(toLogicalRelPath('.../b.md'), '.../b.md');
    });
  });

  group('on disk', () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('blink_path_rules_');
    });

    tearDown(() async {
      final root = Directory(
        Platform.isWindows
            ? toExtendedLengthPath(tempRoot.absolute.path)
            : tempRoot.path,
      );
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    test('sanitized names round-trip exactly through the file system', () {
      final inputs = <String>[
        'note:2026.md',
        'a\u0000b.md',
        'CON.md',
        'COM\u00B9.md',
        'draft...',
        'todo ',
        'report\u202Edm.exe',
        'e\u0301.md',
        '${'笔' * 100}.md',
      ];
      final expected = <String>{};
      for (final input in inputs) {
        final name = sanitizeFileName(input);
        expect(isSafeFileName(name), isTrue, reason: input);
        File(p.join(tempRoot.path, name)).writeAsStringSync('x');
        expected.add(name);
      }
      final listed = tempRoot
          .listSync()
          .map((entity) => p.basename(entity.path))
          .toSet();
      expect(listed, expected);
    });

    test('deep directories list through extended-length paths (PT-05)', () {
      final rootPath = tempRoot.absolute.path;
      String deepPath(int length) {
        var current = rootPath;
        while (current.length < length) {
          // Each step adds `\` + segment; never leave a 1-unit gap.
          final remaining = length - current.length - 1;
          final size = remaining > 120
              ? 60
              : (remaining > 60 ? remaining ~/ 2 : remaining);
          current = '$current\\${'d' * size}';
        }
        return current;
      }

      final cliff = deepPath(258);
      final deepest = deepPath(360);
      expect(cliff.length, 258);
      expect(deepest.length, 360);
      for (final dir in <String>[cliff, deepest]) {
        Directory(toExtendedLengthPath(dir)).createSync(recursive: true);
        File(toExtendedLengthPath('$dir\\leaf.md')).writeAsStringSync('x');
      }

      final listed = Directory(toExtendedLengthPath(rootPath))
          .listSync(recursive: true)
          .whereType<File>()
          .map(
            (file) => toLogicalRelPath(
              p.windows.relative(
                stripExtendedLengthPrefix(file.path),
                from: rootPath,
              ),
            ),
          )
          .toSet();
      expect(listed, <String>{
        '${toLogicalRelPath(p.windows.relative(cliff, from: rootPath))}/leaf.md',
        '${toLogicalRelPath(p.windows.relative(deepest, from: rootPath))}/leaf.md',
      });
    }, skip: Platform.isWindows ? false : 'Windows-only path length cliff');
  });
}
