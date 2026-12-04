/// Cross-platform file-name and path rules for the file-native vault
/// (`docs/design/file-vault.md` §2 "文件名规则", SPK-FV-04).
///
/// OWNER: implementer A (#69). Signatures and constants are the frozen
/// contract; fill in the bodies. Ask the architect before changing a
/// signature. Pure functions only: no disk I/O, no global state.
library;

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:characters/characters.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:unorm_dart/unorm_dart.dart' as unorm;

/// Windows full-path length above which BLINK asks the user to shorten
/// (design §2; SPK-FV-04 §5.1 budget ②).
const int windowsPathBudget = 240;

/// Safe single-segment budget for names BLINK generates: both limits apply.
const int safeSegmentMaxUtf8Bytes = 180;
const int safeSegmentMaxUtf16Units = 180;

/// The 32 Windows reserved device stems (SPK-FV-04 §5.1), compared after
/// taking the part before the first `.`, trimming trailing ASCII spaces/dots,
/// and ASCII-uppercasing (superscript digits kept as-is).
const Set<String> windowsReservedNames = <String>{
  'CON', 'PRN', 'AUX', 'NUL', 'CONIN\$', 'CONOUT\$', //
  'COM0', 'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8',
  'COM9', 'COM\u00B9', 'COM\u00B2', 'COM\u00B3', //
  'LPT0', 'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8',
  'LPT9', 'LPT\u00B9', 'LPT\u00B2', 'LPT\u00B3',
};

/// Compound archive extensions kept intact by [splitStemAndExt] / [dedupeName].
const List<String> compoundArchiveExtensions = <String>[
  '.tar.gz',
  '.tar.bz2',
  '.tar.xz',
  '.tar.zst',
  '.tar.lz',
  '.tar.lz4',
  '.tar.br',
];

/// Unicode NFC with an ASCII/CJK zero-allocation fast path (returns [input]
/// itself when every UTF-16 unit is in `[0x00..0x7F] ∪ [0x3400..0x4DBF] ∪
/// [0x4E00..0x9FFF]`), otherwise `unorm_dart` NFC. Never NFKC.
String toNfc(String input) {
  if (_isNfcFastPath(input)) return input;
  return unorm.nfc(input);
}

/// Locale-independent comparison key: `toNfc(caseFoldFull(toNfc(relPath)))`
/// using Unicode CaseFolding status C+F (not T); must not rely on Dart
/// `toLowerCase()` for `U+0130`, final sigma, `ß` etc. (PT-09).
String canonicalKey(String relPath) {
  // ASCII/CJK strings are already NFC and only `A`..`Z` fold.
  if (_isNfcFastPath(relPath)) return _asciiLower(relPath);
  final nfc = toNfc(relPath);
  final buffer = StringBuffer();
  for (final rune in nfc.runes) {
    final full = _foldFull[rune];
    if (full != null) {
      buffer.write(full);
    } else {
      buffer.writeCharCode(rune + _simpleFoldDelta(rune));
    }
  }
  return toNfc(buffer.toString());
}

/// Whether one path segment is a Windows reserved device name (PT-01/PT-02).
bool isWindowsReservedName(String segment) {
  final dot = segment.indexOf('.');
  var end = dot < 0 ? segment.length : dot;
  while (end > 0) {
    final unit = segment.codeUnitAt(end - 1);
    if (unit != _space && unit != _dot) break;
    end--;
  }
  // The longest reserved stem (`CONOUT$`) has 7 UTF-16 units.
  if (end < 3 || end > 7) return false;
  return windowsReservedNames.contains(_asciiUpper(segment.substring(0, end)));
}

/// Whether [segment] can be written as-is by BLINK on every desktop OS:
/// no `<>:"/\|?*`, no C0 controls / `U+0000` / DEL, no trailing dot or space,
/// not `.`/`..`/empty, not reserved, within the safe segment budget.
bool isSafeFileName(String segment) {
  if (segment.isEmpty || segment == '.' || segment == '..') return false;
  final length = segment.length;
  for (var i = 0; i < length; i++) {
    final unit = segment.codeUnitAt(i);
    if (unit < 0x20 || unit == 0x7F || _isForbiddenAscii(unit)) return false;
    // Unpaired surrogates cannot be encoded as UTF-8 on POSIX file systems.
    if (_isHighSurrogate(unit)) {
      if (i + 1 >= length || !_isLowSurrogate(segment.codeUnitAt(i + 1))) {
        return false;
      }
      i++;
    } else if (_isLowSurrogate(unit)) {
      return false;
    }
  }
  final last = segment.codeUnitAt(length - 1);
  if (last == _dot || last == _space) return false;
  if (isWindowsReservedName(segment)) return false;
  return _fitsSegmentBudget(segment);
}

/// Produces a safe file (or folder) name for names BLINK generates or
/// renames: strips `<>:"/\|?*`, C0/C1 controls, DEL and bidi overrides;
/// trims trailing dots/spaces; prefixes reserved stems with `_`; applies NFC;
/// truncates by grapheme to the safe segment budget while keeping the
/// extension; returns [fallback] when nothing remains.
String sanitizeFileName(String name, {String fallback = '未命名'}) {
  final sanitized = _sanitizeOrEmpty(name);
  if (sanitized.isNotEmpty) return sanitized;
  final sanitizedFallback = _sanitizeOrEmpty(fallback);
  return sanitizedFallback.isNotEmpty ? sanitizedFallback : '_';
}

/// Splits a name into stem and extension, protecting dot-files
/// (`.gitignore` → stem `.gitignore`, ext `''`), [compoundArchiveExtensions],
/// and only treating a last segment matching `^(?=.*[A-Za-z])[A-Za-z0-9]{1,16}$`
/// as an extension (`release.v2.0` and `2026.12 会议` have ext `''`).
/// `ext` includes the leading dot (`.md`, `.tar.gz`).
({String stem, String ext}) splitStemAndExt(String name) {
  // Leading dots belong to the stem (`.gitignore`, `..foo`).
  var lead = 0;
  while (lead < name.length && name.codeUnitAt(lead) == _dot) {
    lead++;
  }
  final lower = _asciiLower(name);
  for (final compound in compoundArchiveExtensions) {
    final stemLength = name.length - compound.length;
    if (stemLength > lead && lower.endsWith(compound)) {
      return (
        stem: name.substring(0, stemLength),
        ext: name.substring(stemLength),
      );
    }
  }
  final dot = name.lastIndexOf('.');
  if (dot > lead && _isPlainExtension(name, dot + 1)) {
    return (stem: name.substring(0, dot), ext: name.substring(dot));
  }
  return (stem: name, ext: '');
}

/// Returns [desiredName] if `!isTaken(desiredName)`, else the first free
/// `<stem> (n)<ext>` for n = 2, 3, … (PT-11: `foo (2).md` → `foo (3).md`;
/// `foo (0).md` → `foo (0) (2).md`; `archive.tar.gz` → `archive (2).tar.gz`).
/// [isTaken] decides case/normalization sensitivity (callers usually compare
/// `canonicalKey`). After 10,000 collisions falls back to a short hash suffix.
String dedupeName(String desiredName, bool Function(String candidate) isTaken) {
  if (!isTaken(desiredName)) return desiredName;
  final parts = splitStemAndExt(desiredName);
  var base = parts.stem;
  final ext = parts.ext;
  var next = 2;
  // Continue an existing ` (n)` counter only for 2 <= n < 1,000,000 without
  // leading zeros; `foo (0)`, `foo (1)` and `foo (02)` get a fresh ` (2)`.
  final counter = _counterSuffix.firstMatch(base);
  if (counter != null) {
    final value = int.parse(counter.group(2)!);
    if (value >= 2) {
      base = counter.group(1)!;
      next = value + 1;
    }
  }
  // Keep generated names inside the safe budget when the desired name was.
  final keepBudget = _fitsSegmentBudget(desiredName);
  String compose(String suffix) {
    final stem = keepBudget ? _truncateToFit(base, '$suffix$ext') : base;
    return stem.isEmpty ? '${suffix.trimLeft()}$ext' : '$stem$suffix$ext';
  }

  for (var attempt = 0; attempt < _dedupeCounterAttempts; attempt++) {
    final candidate = compose(' (${next + attempt})');
    if (!isTaken(candidate)) return candidate;
  }
  for (var attempt = 0; attempt < _dedupeHashAttempts; attempt++) {
    final digest = sha256.convert(utf8.encode('$desiredName\u0000$attempt'));
    final candidate = compose(' ~${digest.toString().substring(0, 8)}');
    if (!isTaken(candidate)) return candidate;
  }
  throw StateError('dedupeName: no free name for "$desiredName"');
}

/// Whether an absolute Windows path exceeds [budget] UTF-16 units
/// (design §2: prompt to shorten above 240).
bool exceedsWindowsPathBudget(
  String absolutePath, {
  int budget = windowsPathBudget,
}) {
  return stripExtendedLengthPrefix(absolutePath).length > budget;
}

/// `<drive>:\a\b` → `\\?\<drive>:\a\b`; `\\server\share\x` → `\\?\UNC\server\share\x`;
/// already-prefixed input is returned unchanged. Normalizes `/` and `..`
/// first. Used for Windows directory listing ≥ 258 and deep SQLite paths.
String toExtendedLengthPath(String absoluteWindowsPath) {
  final path = absoluteWindowsPath;
  // `\\?\…` (already extended) and `\\.\…` (device namespace) stay as-is.
  if (path.startsWith(r'\\?\') || path.startsWith(r'\\.\')) return path;
  if (_isDriveAbsolute(path, 0)) {
    return '$_extendedPrefix${_normalizeWindows(path)}';
  }
  // UNC needs a leading `\\`; a POSIX `//x` path is left alone.
  if (path.length > 2 &&
      path.startsWith(r'\\') &&
      !_isWindowsSeparator(path.codeUnitAt(2))) {
    final normalized = _normalizeWindows(path);
    if (normalized.startsWith(r'\\')) {
      return '$_extendedUncPrefix${normalized.substring(2)}';
    }
  }
  // Relative, drive-relative, root-relative and POSIX paths: unchanged.
  return path;
}

/// Inverse of [toExtendedLengthPath]; must be applied before `p.relative`.
String stripExtendedLengthPrefix(String path) {
  if (!path.startsWith(_extendedPrefix)) return path;
  if (path.length >= _extendedUncPrefix.length &&
      _asciiUpper(path.substring(4, 7)) == 'UNC' &&
      path.codeUnitAt(7) == _backslash) {
    return '\\\\${path.substring(_extendedUncPrefix.length)}';
  }
  // Only strip when the rest is a drive path; `\\?\Volume{…}\` stays intact.
  if (_isDriveAbsolute(path, _extendedPrefix.length)) {
    return path.substring(_extendedPrefix.length);
  }
  return path;
}

/// Converts an on-disk relative path (any normalization) to the logical
/// `rel_path`: `/`-separated, NFC, no leading/trailing slash.
///
/// `/` is always a separator; `\` is one only on Windows ([windows], default
/// `Platform.isWindows`), where it cannot appear in a name. On POSIX it is a
/// literal file-name character (cross-OS mapping is #72's job).
String toLogicalRelPath(String osRelPath, {bool? windows}) {
  final separator = (windows ?? Platform.isWindows) ? _anySeparator : '/';
  final segments = <String>[];
  for (final segment in osRelPath.split(separator)) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      throw ArgumentError.value(
        osRelPath,
        'osRelPath',
        'must not contain ".." segments',
      );
    }
    segments.add(segment);
  }
  return toNfc(segments.join('/'));
}

// ---------------------------------------------------------------------------
// Private helpers.

const int _space = 0x20;
const int _dot = 0x2E;
const int _backslash = 0x5C;
const String _extendedPrefix = r'\\?\';
const String _extendedUncPrefix = r'\\?\UNC\';
const int _dedupeCounterAttempts = 10000;
const int _dedupeHashAttempts = 10000;

final RegExp _anySeparator = RegExp(r'[/\\]');
final RegExp _counterSuffix = RegExp(r'^(.+) \(([1-9][0-9]{0,5})\)$');

bool _isNfcFastPath(String input) {
  for (var i = 0; i < input.length; i++) {
    final unit = input.codeUnitAt(i);
    if (unit < 0x80 ||
        (unit >= 0x3400 && unit <= 0x4DBF) ||
        (unit >= 0x4E00 && unit <= 0x9FFF)) {
      continue;
    }
    return false;
  }
  return true;
}

/// ASCII-only lowercase; returns [input] itself when nothing changes.
String _asciiLower(String input) {
  for (var i = 0; i < input.length; i++) {
    final unit = input.codeUnitAt(i);
    if (unit >= 0x41 && unit <= 0x5A) {
      final units = List<int>.of(input.codeUnits);
      for (var j = i; j < units.length; j++) {
        final u = units[j];
        if (u >= 0x41 && u <= 0x5A) units[j] = u + 0x20;
      }
      return String.fromCharCodes(units);
    }
  }
  return input;
}

/// ASCII-only uppercase (`¹²³` and all non-ASCII kept as-is).
String _asciiUpper(String input) {
  for (var i = 0; i < input.length; i++) {
    final unit = input.codeUnitAt(i);
    if (unit >= 0x61 && unit <= 0x7A) {
      final units = List<int>.of(input.codeUnits);
      for (var j = i; j < units.length; j++) {
        final u = units[j];
        if (u >= 0x61 && u <= 0x7A) units[j] = u - 0x20;
      }
      return String.fromCharCodes(units);
    }
  }
  return input;
}

/// `/` → `\` first: `package:path` mis-parses a UNC root written with `/`.
String _normalizeWindows(String path) =>
    p.windows.normalize(path.replaceAll('/', r'\'));

bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;
bool _isWindowsSeparator(int unit) => unit == _backslash || unit == 0x2F;

bool _isAsciiLetter(int unit) =>
    (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A);

bool _isAsciiDigit(int unit) => unit >= 0x30 && unit <= 0x39;

/// `<>:"/\|?*`.
bool _isForbiddenAscii(int unit) =>
    unit == 0x3C ||
    unit == 0x3E ||
    unit == 0x3A ||
    unit == 0x22 ||
    unit == 0x2F ||
    unit == _backslash ||
    unit == 0x7C ||
    unit == 0x3F ||
    unit == 0x2A;

/// Characters removed by [sanitizeFileName] (surrogates handled separately):
/// forbidden ASCII, C0, DEL, C1 and bidi controls that can disguise names.
bool _isStrippedUnit(int unit) =>
    unit < 0x20 ||
    (unit >= 0x7F && unit <= 0x9F) ||
    _isForbiddenAscii(unit) ||
    unit == 0x061C ||
    unit == 0x200E ||
    unit == 0x200F ||
    (unit >= 0x202A && unit <= 0x202E) ||
    (unit >= 0x2066 && unit <= 0x2069);

/// `[A-Za-z0-9]{1,16}` with at least one letter, from [start] to the end.
bool _isPlainExtension(String name, int start) {
  final length = name.length - start;
  if (length < 1 || length > 16) return false;
  var hasLetter = false;
  for (var i = start; i < name.length; i++) {
    final unit = name.codeUnitAt(i);
    if (_isAsciiLetter(unit)) {
      hasLetter = true;
    } else if (!_isAsciiDigit(unit)) {
      return false;
    }
  }
  return hasLetter;
}

/// `X:\` or `X:/` starting at [offset].
bool _isDriveAbsolute(String path, int offset) =>
    path.length >= offset + 3 &&
    _isAsciiLetter(path.codeUnitAt(offset)) &&
    path.codeUnitAt(offset + 1) == 0x3A &&
    _isWindowsSeparator(path.codeUnitAt(offset + 2));

/// UTF-8 byte length without allocating; an unpaired surrogate counts as the
/// 3-byte replacement character `utf8.encode` would emit.
int _utf8Length(String input) {
  var bytes = 0;
  final length = input.length;
  for (var i = 0; i < length; i++) {
    final unit = input.codeUnitAt(i);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (_isHighSurrogate(unit) &&
        i + 1 < length &&
        _isLowSurrogate(input.codeUnitAt(i + 1))) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

bool _fitsSegmentBudget(String segment) =>
    segment.length <= safeSegmentMaxUtf16Units &&
    _utf8Length(segment) <= safeSegmentMaxUtf8Bytes;

/// Longest prefix of [stem] (by grapheme cluster, falling back to whole code
/// points when even the first cluster is too long) such that
/// `prefix + suffix` fits the safe segment budget.
String _truncateToFit(String stem, String suffix) {
  if (_fitsSegmentBudget('$stem$suffix')) return stem;
  final unitBudget = safeSegmentMaxUtf16Units - suffix.length;
  final byteBudget = safeSegmentMaxUtf8Bytes - _utf8Length(suffix);
  if (unitBudget <= 0 || byteBudget <= 0) return '';
  var units = 0;
  var bytes = 0;
  final kept = StringBuffer();
  for (final cluster in stem.characters) {
    final clusterBytes = _utf8Length(cluster);
    if (units + cluster.length > unitBudget ||
        bytes + clusterBytes > byteBudget) {
      break;
    }
    units += cluster.length;
    bytes += clusterBytes;
    kept.write(cluster);
  }
  if (kept.isNotEmpty) return kept.toString();
  // A single oversized cluster (e.g. hundreds of combining marks): cut it at
  // code point boundaries so the name never splits a surrogate pair.
  for (final rune in stem.runes) {
    final runeUnits = rune > 0xFFFF ? 2 : 1;
    final runeBytes = _utf8Length(String.fromCharCode(rune));
    if (units + runeUnits > unitBudget || bytes + runeBytes > byteBudget) {
      break;
    }
    units += runeUnits;
    bytes += runeBytes;
    kept.writeCharCode(rune);
  }
  return kept.toString();
}

String _trimTrailingDotsAndSpaces(String input) {
  var end = input.length;
  while (end > 0) {
    final unit = input.codeUnitAt(end - 1);
    if (unit != _space && unit != _dot) break;
    end--;
  }
  return end == input.length ? input : input.substring(0, end);
}

String _stripUnsafeUnits(String input) {
  final length = input.length;
  StringBuffer? out;
  for (var i = 0; i < length; i++) {
    final unit = input.codeUnitAt(i);
    var drop = _isStrippedUnit(unit);
    var pairLength = 1;
    if (_isHighSurrogate(unit)) {
      if (i + 1 < length && _isLowSurrogate(input.codeUnitAt(i + 1))) {
        pairLength = 2;
      } else {
        drop = true;
      }
    } else if (_isLowSurrogate(unit)) {
      drop = true;
    }
    if (drop) {
      out ??= StringBuffer(input.substring(0, i));
    } else if (out != null) {
      out.write(input.substring(i, i + pairLength));
    }
    i += pairLength - 1;
  }
  return out == null ? input : out.toString();
}

/// [sanitizeFileName] without the fallback: returns `''` when nothing safe
/// remains.
String _sanitizeOrEmpty(String name) {
  // Strip first, then NFC: removing a control between a base letter and a
  // combining mark can create a new composition.
  var result = _trimTrailingDotsAndSpaces(toNfc(_stripUnsafeUnits(name)));
  // Reserved-name prefixing and budget truncation can each re-trigger the
  // other once (e.g. truncation exposing `CON`); a few rounds settle it.
  for (var round = 0; round < 3 && result.isNotEmpty; round++) {
    var changed = false;
    if (isWindowsReservedName(result)) {
      result = '_$result';
      changed = true;
    }
    if (!_fitsSegmentBudget(result)) {
      final parts = splitStemAndExt(result);
      final stem = _truncateToFit(parts.stem, parts.ext);
      result = parts.ext.isEmpty
          ? _trimTrailingDotsAndSpaces(stem)
          : (_trimTrailingDotsAndSpaces(stem).isEmpty
                ? ''
                : '$stem${parts.ext}');
      changed = true;
    }
    if (!changed) break;
  }
  return result;
}

/// Simple (status C) fold delta for [rune], or 0.
int _simpleFoldDelta(int rune) {
  // Binary search for the last run whose start <= rune.
  var low = 0;
  var high = _foldRuns.length ~/ 4 - 1;
  var found = -1;
  while (low <= high) {
    final mid = (low + high) >> 1;
    if (_foldRuns[mid * 4] <= rune) {
      found = mid;
      low = mid + 1;
    } else {
      high = mid - 1;
    }
  }
  if (found < 0) return 0;
  final base = found * 4;
  final start = _foldRuns[base];
  if (rune > _foldRuns[base + 1]) return 0;
  if ((rune - start) % _foldRuns[base + 2] != 0) return 0;
  return _foldRuns[base + 3];
}

// ---------------------------------------------------------------------------
// Unicode 18.0.0 CaseFolding.txt, statuses C and F (T and S excluded),
// generated from the UCD file and pinned so `canonical_key` never drifts
// with the Dart SDK's own case tables.
//
// `_foldRuns`: status C as runs of (start, end, stride, delta): every code
// point `start + k * stride <= end` folds to itself + delta.
// `_foldFull`: status F (one code point folds to several).

// 1,501 status C entries packed into 208 runs; 105 status F entries.
const List<int> _foldRuns = <int>[
  0x0041, 0x005A, 1, 0x20, //
  0x00B5, 0x00B5, 1, 0x307, //
  0x00C0, 0x00D6, 1, 0x20, //
  0x00D8, 0x00DE, 1, 0x20, //
  0x0100, 0x012E, 2, 0x1, //
  0x0132, 0x0136, 2, 0x1, //
  0x0139, 0x0147, 2, 0x1, //
  0x014A, 0x0176, 2, 0x1, //
  0x0178, 0x0178, 1, -0x79, //
  0x0179, 0x017D, 2, 0x1, //
  0x017F, 0x017F, 1, -0x10C, //
  0x0181, 0x0181, 1, 0xD2, //
  0x0182, 0x0184, 2, 0x1, //
  0x0186, 0x0186, 1, 0xCE, //
  0x0187, 0x0187, 1, 0x1, //
  0x0189, 0x018A, 1, 0xCD, //
  0x018B, 0x018B, 1, 0x1, //
  0x018E, 0x018E, 1, 0x4F, //
  0x018F, 0x018F, 1, 0xCA, //
  0x0190, 0x0190, 1, 0xCB, //
  0x0191, 0x0191, 1, 0x1, //
  0x0193, 0x0193, 1, 0xCD, //
  0x0194, 0x0194, 1, 0xCF, //
  0x0196, 0x0196, 1, 0xD3, //
  0x0197, 0x0197, 1, 0xD1, //
  0x0198, 0x0198, 1, 0x1, //
  0x019C, 0x019C, 1, 0xD3, //
  0x019D, 0x019D, 1, 0xD5, //
  0x019F, 0x019F, 1, 0xD6, //
  0x01A0, 0x01A4, 2, 0x1, //
  0x01A6, 0x01A6, 1, 0xDA, //
  0x01A7, 0x01A7, 1, 0x1, //
  0x01A9, 0x01A9, 1, 0xDA, //
  0x01AC, 0x01AC, 1, 0x1, //
  0x01AE, 0x01AE, 1, 0xDA, //
  0x01AF, 0x01AF, 1, 0x1, //
  0x01B1, 0x01B2, 1, 0xD9, //
  0x01B3, 0x01B5, 2, 0x1, //
  0x01B7, 0x01B7, 1, 0xDB, //
  0x01B8, 0x01B8, 1, 0x1, //
  0x01BC, 0x01BC, 1, 0x1, //
  0x01C4, 0x01C4, 1, 0x2, //
  0x01C5, 0x01C5, 1, 0x1, //
  0x01C7, 0x01C7, 1, 0x2, //
  0x01C8, 0x01C8, 1, 0x1, //
  0x01CA, 0x01CA, 1, 0x2, //
  0x01CB, 0x01DB, 2, 0x1, //
  0x01DE, 0x01EE, 2, 0x1, //
  0x01F1, 0x01F1, 1, 0x2, //
  0x01F2, 0x01F4, 2, 0x1, //
  0x01F6, 0x01F6, 1, -0x61, //
  0x01F7, 0x01F7, 1, -0x38, //
  0x01F8, 0x021E, 2, 0x1, //
  0x0220, 0x0220, 1, -0x82, //
  0x0222, 0x0232, 2, 0x1, //
  0x023A, 0x023A, 1, 0x2A2B, //
  0x023B, 0x023B, 1, 0x1, //
  0x023D, 0x023D, 1, -0xA3, //
  0x023E, 0x023E, 1, 0x2A28, //
  0x0241, 0x0241, 1, 0x1, //
  0x0243, 0x0243, 1, -0xC3, //
  0x0244, 0x0244, 1, 0x45, //
  0x0245, 0x0245, 1, 0x47, //
  0x0246, 0x024E, 2, 0x1, //
  0x0345, 0x0345, 1, 0x74, //
  0x0370, 0x0372, 2, 0x1, //
  0x0376, 0x0376, 1, 0x1, //
  0x037F, 0x037F, 1, 0x74, //
  0x0386, 0x0386, 1, 0x26, //
  0x0388, 0x038A, 1, 0x25, //
  0x038C, 0x038C, 1, 0x40, //
  0x038E, 0x038F, 1, 0x3F, //
  0x0391, 0x03A1, 1, 0x20, //
  0x03A3, 0x03AB, 1, 0x20, //
  0x03C2, 0x03C2, 1, 0x1, //
  0x03CF, 0x03CF, 1, 0x8, //
  0x03D0, 0x03D0, 1, -0x1E, //
  0x03D1, 0x03D1, 1, -0x19, //
  0x03D5, 0x03D5, 1, -0xF, //
  0x03D6, 0x03D6, 1, -0x16, //
  0x03D8, 0x03EE, 2, 0x1, //
  0x03F0, 0x03F0, 1, -0x36, //
  0x03F1, 0x03F1, 1, -0x30, //
  0x03F4, 0x03F4, 1, -0x3C, //
  0x03F5, 0x03F5, 1, -0x40, //
  0x03F7, 0x03F7, 1, 0x1, //
  0x03F9, 0x03F9, 1, -0x7, //
  0x03FA, 0x03FA, 1, 0x1, //
  0x03FD, 0x03FF, 1, -0x82, //
  0x0400, 0x040F, 1, 0x50, //
  0x0410, 0x042F, 1, 0x20, //
  0x0460, 0x0480, 2, 0x1, //
  0x048A, 0x04BE, 2, 0x1, //
  0x04C0, 0x04C0, 1, 0xF, //
  0x04C1, 0x04CD, 2, 0x1, //
  0x04D0, 0x052E, 2, 0x1, //
  0x0531, 0x0556, 1, 0x30, //
  0x10A0, 0x10C5, 1, 0x1C60, //
  0x10C7, 0x10C7, 1, 0x1C60, //
  0x10CD, 0x10CD, 1, 0x1C60, //
  0x13F8, 0x13FD, 1, -0x8, //
  0x1C80, 0x1C80, 1, -0x184E, //
  0x1C81, 0x1C81, 1, -0x184D, //
  0x1C82, 0x1C82, 1, -0x1844, //
  0x1C83, 0x1C84, 1, -0x1842, //
  0x1C85, 0x1C85, 1, -0x1843, //
  0x1C86, 0x1C86, 1, -0x183C, //
  0x1C87, 0x1C87, 1, -0x1824, //
  0x1C88, 0x1C88, 1, 0x89C3, //
  0x1C89, 0x1C89, 1, 0x1, //
  0x1C90, 0x1CBA, 1, -0xBC0, //
  0x1CBD, 0x1CBF, 1, -0xBC0, //
  0x1E00, 0x1E94, 2, 0x1, //
  0x1E9B, 0x1E9B, 1, -0x3A, //
  0x1EA0, 0x1EFE, 2, 0x1, //
  0x1F08, 0x1F0F, 1, -0x8, //
  0x1F18, 0x1F1D, 1, -0x8, //
  0x1F28, 0x1F2F, 1, -0x8, //
  0x1F38, 0x1F3F, 1, -0x8, //
  0x1F48, 0x1F4D, 1, -0x8, //
  0x1F59, 0x1F5F, 2, -0x8, //
  0x1F68, 0x1F6F, 1, -0x8, //
  0x1FB8, 0x1FB9, 1, -0x8, //
  0x1FBA, 0x1FBB, 1, -0x4A, //
  0x1FBE, 0x1FBE, 1, -0x1C05, //
  0x1FC8, 0x1FCB, 1, -0x56, //
  0x1FD8, 0x1FD9, 1, -0x8, //
  0x1FDA, 0x1FDB, 1, -0x64, //
  0x1FE8, 0x1FE9, 1, -0x8, //
  0x1FEA, 0x1FEB, 1, -0x70, //
  0x1FEC, 0x1FEC, 1, -0x7, //
  0x1FF8, 0x1FF9, 1, -0x80, //
  0x1FFA, 0x1FFB, 1, -0x7E, //
  0x2126, 0x2126, 1, -0x1D5D, //
  0x212A, 0x212A, 1, -0x20BF, //
  0x212B, 0x212B, 1, -0x2046, //
  0x2132, 0x2132, 1, 0x1C, //
  0x2160, 0x216F, 1, 0x10, //
  0x2183, 0x2183, 1, 0x1, //
  0x24B6, 0x24CF, 1, 0x1A, //
  0x2C00, 0x2C2F, 1, 0x30, //
  0x2C60, 0x2C60, 1, 0x1, //
  0x2C62, 0x2C62, 1, -0x29F7, //
  0x2C63, 0x2C63, 1, -0xEE6, //
  0x2C64, 0x2C64, 1, -0x29E7, //
  0x2C67, 0x2C6B, 2, 0x1, //
  0x2C6D, 0x2C6D, 1, -0x2A1C, //
  0x2C6E, 0x2C6E, 1, -0x29FD, //
  0x2C6F, 0x2C6F, 1, -0x2A1F, //
  0x2C70, 0x2C70, 1, -0x2A1E, //
  0x2C72, 0x2C72, 1, 0x1, //
  0x2C75, 0x2C75, 1, 0x1, //
  0x2C7E, 0x2C7F, 1, -0x2A3F, //
  0x2C80, 0x2CE2, 2, 0x1, //
  0x2CEB, 0x2CED, 2, 0x1, //
  0x2CF2, 0x2CF2, 1, 0x1, //
  0xA640, 0xA66C, 2, 0x1, //
  0xA680, 0xA69A, 2, 0x1, //
  0xA722, 0xA72E, 2, 0x1, //
  0xA732, 0xA76E, 2, 0x1, //
  0xA779, 0xA77B, 2, 0x1, //
  0xA77D, 0xA77D, 1, -0x8A04, //
  0xA77E, 0xA786, 2, 0x1, //
  0xA78B, 0xA78B, 1, 0x1, //
  0xA78D, 0xA78D, 1, -0xA528, //
  0xA790, 0xA792, 2, 0x1, //
  0xA796, 0xA7A8, 2, 0x1, //
  0xA7AA, 0xA7AA, 1, -0xA544, //
  0xA7AB, 0xA7AB, 1, -0xA54F, //
  0xA7AC, 0xA7AC, 1, -0xA54B, //
  0xA7AD, 0xA7AD, 1, -0xA541, //
  0xA7AE, 0xA7AE, 1, -0xA544, //
  0xA7B0, 0xA7B0, 1, -0xA512, //
  0xA7B1, 0xA7B1, 1, -0xA52A, //
  0xA7B2, 0xA7B2, 1, -0xA515, //
  0xA7B3, 0xA7B3, 1, 0x3A0, //
  0xA7B4, 0xA7C2, 2, 0x1, //
  0xA7C4, 0xA7C4, 1, -0x30, //
  0xA7C5, 0xA7C5, 1, -0xA543, //
  0xA7C6, 0xA7C6, 1, -0x8A38, //
  0xA7C7, 0xA7C9, 2, 0x1, //
  0xA7CB, 0xA7CB, 1, -0xA567, //
  0xA7CC, 0xA7DA, 2, 0x1, //
  0xA7DC, 0xA7DC, 1, -0xA641, //
  0xA7DD, 0xA7DD, 1, -0xA566, //
  0xA7E2, 0xA7E2, 1, -0xA566, //
  0xA7F5, 0xA7F5, 1, 0x1, //
  0xAB6C, 0xAB6D, 1, -0x21, //
  0xAB70, 0xABBF, 1, -0x97D0, //
  0xFF21, 0xFF3A, 1, 0x20, //
  0x10400, 0x10427, 1, 0x28, //
  0x104B0, 0x104D3, 1, 0x28, //
  0x10570, 0x1057A, 1, 0x27, //
  0x1057C, 0x1058A, 1, 0x27, //
  0x1058C, 0x10592, 1, 0x27, //
  0x10594, 0x10595, 1, 0x27, //
  0x10C80, 0x10CB2, 1, 0x40, //
  0x10D50, 0x10D65, 1, 0x20, //
  0x118A0, 0x118BF, 1, 0x20, //
  0x16E40, 0x16E5F, 1, 0x20, //
  0x16EA0, 0x16EB8, 1, 0x1B, //
  0x1DF40, 0x1DF40, 1, 0x1, //
  0x1DF48, 0x1DF4A, 2, 0x1, //
  0x1DF4D, 0x1DF4D, 1, 0x1, //
  0x1DF51, 0x1DF51, 1, 0x1, //
  0x1DF68, 0x1DF6E, 2, 0x1, //
  0x1DF72, 0x1DF7E, 2, 0x1, //
  0x1E900, 0x1E921, 1, 0x22, //
];

const Map<int, String> _foldFull = <int, String>{
  0x00DF: '\u{73}\u{73}',
  0x0130: '\u{69}\u{307}',
  0x0149: '\u{2BC}\u{6E}',
  0x01F0: '\u{6A}\u{30C}',
  0x0390: '\u{3B9}\u{308}\u{301}',
  0x03B0: '\u{3C5}\u{308}\u{301}',
  0x0587: '\u{565}\u{582}',
  0x1E96: '\u{68}\u{331}',
  0x1E97: '\u{74}\u{308}',
  0x1E98: '\u{77}\u{30A}',
  0x1E99: '\u{79}\u{30A}',
  0x1E9A: '\u{61}\u{2BE}',
  0x1E9E: '\u{73}\u{73}',
  0x1F50: '\u{3C5}\u{313}',
  0x1F52: '\u{3C5}\u{313}\u{300}',
  0x1F54: '\u{3C5}\u{313}\u{301}',
  0x1F56: '\u{3C5}\u{313}\u{342}',
  0x1F80: '\u{1F00}\u{3B9}',
  0x1F81: '\u{1F01}\u{3B9}',
  0x1F82: '\u{1F02}\u{3B9}',
  0x1F83: '\u{1F03}\u{3B9}',
  0x1F84: '\u{1F04}\u{3B9}',
  0x1F85: '\u{1F05}\u{3B9}',
  0x1F86: '\u{1F06}\u{3B9}',
  0x1F87: '\u{1F07}\u{3B9}',
  0x1F88: '\u{1F00}\u{3B9}',
  0x1F89: '\u{1F01}\u{3B9}',
  0x1F8A: '\u{1F02}\u{3B9}',
  0x1F8B: '\u{1F03}\u{3B9}',
  0x1F8C: '\u{1F04}\u{3B9}',
  0x1F8D: '\u{1F05}\u{3B9}',
  0x1F8E: '\u{1F06}\u{3B9}',
  0x1F8F: '\u{1F07}\u{3B9}',
  0x1F90: '\u{1F20}\u{3B9}',
  0x1F91: '\u{1F21}\u{3B9}',
  0x1F92: '\u{1F22}\u{3B9}',
  0x1F93: '\u{1F23}\u{3B9}',
  0x1F94: '\u{1F24}\u{3B9}',
  0x1F95: '\u{1F25}\u{3B9}',
  0x1F96: '\u{1F26}\u{3B9}',
  0x1F97: '\u{1F27}\u{3B9}',
  0x1F98: '\u{1F20}\u{3B9}',
  0x1F99: '\u{1F21}\u{3B9}',
  0x1F9A: '\u{1F22}\u{3B9}',
  0x1F9B: '\u{1F23}\u{3B9}',
  0x1F9C: '\u{1F24}\u{3B9}',
  0x1F9D: '\u{1F25}\u{3B9}',
  0x1F9E: '\u{1F26}\u{3B9}',
  0x1F9F: '\u{1F27}\u{3B9}',
  0x1FA0: '\u{1F60}\u{3B9}',
  0x1FA1: '\u{1F61}\u{3B9}',
  0x1FA2: '\u{1F62}\u{3B9}',
  0x1FA3: '\u{1F63}\u{3B9}',
  0x1FA4: '\u{1F64}\u{3B9}',
  0x1FA5: '\u{1F65}\u{3B9}',
  0x1FA6: '\u{1F66}\u{3B9}',
  0x1FA7: '\u{1F67}\u{3B9}',
  0x1FA8: '\u{1F60}\u{3B9}',
  0x1FA9: '\u{1F61}\u{3B9}',
  0x1FAA: '\u{1F62}\u{3B9}',
  0x1FAB: '\u{1F63}\u{3B9}',
  0x1FAC: '\u{1F64}\u{3B9}',
  0x1FAD: '\u{1F65}\u{3B9}',
  0x1FAE: '\u{1F66}\u{3B9}',
  0x1FAF: '\u{1F67}\u{3B9}',
  0x1FB2: '\u{1F70}\u{3B9}',
  0x1FB3: '\u{3B1}\u{3B9}',
  0x1FB4: '\u{3AC}\u{3B9}',
  0x1FB6: '\u{3B1}\u{342}',
  0x1FB7: '\u{3B1}\u{342}\u{3B9}',
  0x1FBC: '\u{3B1}\u{3B9}',
  0x1FC2: '\u{1F74}\u{3B9}',
  0x1FC3: '\u{3B7}\u{3B9}',
  0x1FC4: '\u{3AE}\u{3B9}',
  0x1FC6: '\u{3B7}\u{342}',
  0x1FC7: '\u{3B7}\u{342}\u{3B9}',
  0x1FCC: '\u{3B7}\u{3B9}',
  0x1FD2: '\u{3B9}\u{308}\u{300}',
  0x1FD3: '\u{3B9}\u{308}\u{301}',
  0x1FD6: '\u{3B9}\u{342}',
  0x1FD7: '\u{3B9}\u{308}\u{342}',
  0x1FE2: '\u{3C5}\u{308}\u{300}',
  0x1FE3: '\u{3C5}\u{308}\u{301}',
  0x1FE4: '\u{3C1}\u{313}',
  0x1FE6: '\u{3C5}\u{342}',
  0x1FE7: '\u{3C5}\u{308}\u{342}',
  0x1FF2: '\u{1F7C}\u{3B9}',
  0x1FF3: '\u{3C9}\u{3B9}',
  0x1FF4: '\u{3CE}\u{3B9}',
  0x1FF6: '\u{3C9}\u{342}',
  0x1FF7: '\u{3C9}\u{342}\u{3B9}',
  0x1FFC: '\u{3C9}\u{3B9}',
  0xFB00: '\u{66}\u{66}',
  0xFB01: '\u{66}\u{69}',
  0xFB02: '\u{66}\u{6C}',
  0xFB03: '\u{66}\u{66}\u{69}',
  0xFB04: '\u{66}\u{66}\u{6C}',
  0xFB05: '\u{73}\u{74}',
  0xFB06: '\u{73}\u{74}',
  0xFB13: '\u{574}\u{576}',
  0xFB14: '\u{574}\u{565}',
  0xFB15: '\u{574}\u{56B}',
  0xFB16: '\u{57E}\u{576}',
  0xFB17: '\u{574}\u{56D}',
  0x1DF95: '\u{73}\u{73}',
};
