/// Cross-platform file-name and path rules for the file-native vault
/// (`docs/design/file-vault.md` §2 "文件名规则", SPK-FV-04).
///
/// OWNER: implementer A (#69). Signatures and constants are the frozen
/// contract; fill in the bodies. Ask the architect before changing a
/// signature. Pure functions only: no disk I/O, no global state.
library;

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
  throw UnimplementedError('path_rules.toNfc (owner: A)');
}

/// Locale-independent comparison key: `toNfc(caseFoldFull(toNfc(relPath)))`
/// using Unicode CaseFolding status C+F (not T); must not rely on Dart
/// `toLowerCase()` for `U+0130`, final sigma, `ß` etc. (PT-09).
String canonicalKey(String relPath) {
  throw UnimplementedError('path_rules.canonicalKey (owner: A)');
}

/// Whether one path segment is a Windows reserved device name (PT-01/PT-02).
bool isWindowsReservedName(String segment) {
  throw UnimplementedError('path_rules.isWindowsReservedName (owner: A)');
}

/// Whether [segment] can be written as-is by BLINK on every desktop OS:
/// no `<>:"/\|?*`, no C0 controls / `U+0000` / DEL, no trailing dot or space,
/// not `.`/`..`/empty, not reserved, within the safe segment budget.
bool isSafeFileName(String segment) {
  throw UnimplementedError('path_rules.isSafeFileName (owner: A)');
}

/// Produces a safe file (or folder) name for names BLINK generates or
/// renames: strips `<>:"/\|?*`, C0/C1 controls, DEL and bidi overrides;
/// trims trailing dots/spaces; prefixes reserved stems with `_`; applies NFC;
/// truncates by grapheme to the safe segment budget while keeping the
/// extension; returns [fallback] when nothing remains.
String sanitizeFileName(String name, {String fallback = '未命名'}) {
  throw UnimplementedError('path_rules.sanitizeFileName (owner: A)');
}

/// Splits a name into stem and extension, protecting dot-files
/// (`.gitignore` → stem `.gitignore`, ext `''`), [compoundArchiveExtensions],
/// and only treating a last segment matching `^(?=.*[A-Za-z])[A-Za-z0-9]{1,16}$`
/// as an extension (`release.v2.0` and `2026.12 会议` have ext `''`).
/// `ext` includes the leading dot (`.md`, `.tar.gz`).
({String stem, String ext}) splitStemAndExt(String name) {
  throw UnimplementedError('path_rules.splitStemAndExt (owner: A)');
}

/// Returns [desiredName] if `!isTaken(desiredName)`, else the first free
/// `<stem> (n)<ext>` for n = 2, 3, … (PT-11: `foo (2).md` → `foo (3).md`;
/// `foo (0).md` → `foo (0) (2).md`; `archive.tar.gz` → `archive (2).tar.gz`).
/// [isTaken] decides case/normalization sensitivity (callers usually compare
/// `canonicalKey`). After 10,000 collisions falls back to a short hash suffix.
String dedupeName(String desiredName, bool Function(String candidate) isTaken) {
  throw UnimplementedError('path_rules.dedupeName (owner: A)');
}

/// Whether an absolute Windows path exceeds [budget] UTF-16 units
/// (design §2: prompt to shorten above 240).
bool exceedsWindowsPathBudget(
  String absolutePath, {
  int budget = windowsPathBudget,
}) {
  throw UnimplementedError('path_rules.exceedsWindowsPathBudget (owner: A)');
}

/// `<drive>:\a\b` → `\\?\<drive>:\a\b`; `\\server\share\x` → `\\?\UNC\server\share\x`;
/// already-prefixed input is returned unchanged. Normalizes `/` and `..`
/// first. Used for Windows directory listing ≥ 258 and deep SQLite paths.
String toExtendedLengthPath(String absoluteWindowsPath) {
  throw UnimplementedError('path_rules.toExtendedLengthPath (owner: A)');
}

/// Inverse of [toExtendedLengthPath]; must be applied before `p.relative`.
String stripExtendedLengthPrefix(String path) {
  throw UnimplementedError('path_rules.stripExtendedLengthPrefix (owner: A)');
}

/// Converts an on-disk relative path (any separators, any normalization) to
/// the logical `rel_path`: `/`-separated, NFC, no leading/trailing slash.
String toLogicalRelPath(String osRelPath) {
  throw UnimplementedError('path_rules.toLogicalRelPath (owner: A)');
}
