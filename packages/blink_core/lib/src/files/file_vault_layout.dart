import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../utils/atomic_io.dart';

/// `.blink/` internal layout of a format 2 file-native vault
/// (`docs/design/file-vault.md` §2).
///
/// All `*RelPath` arguments are vault-relative, `/`-separated `os_rel_path`
/// values; this class converts them to platform paths under [root].
@immutable
final class FileVaultLayout {
  FileVaultLayout(Directory root) : root = Directory(p.normalize(root.path));

  /// `<BLINK_VAULT_DIR>`.
  final Directory root;

  /// Root `vault.json` (BLINK-reserved: hidden, not indexed, not synced).
  File get vaultJsonFile => File(p.join(root.path, vaultJsonFileName));

  /// Root `.blink-rules.json` (declarative vault ignore & scope rules:
  /// hidden from default file tree, indexed and synced across devices).
  File get rulesFile => File(p.join(root.path, rulesFileName));

  /// `.blink/`.
  Directory get internalDir => Directory(p.join(root.path, internalDirName));

  /// `.blink/db/`.
  Directory get dbDir => Directory(p.join(internalDir.path, 'db'));

  /// `.blink/db/blink.db`.
  File get mainDbFile => File(p.join(dbDir.path, 'blink.db'));

  /// `.blink/db/backups/` (`VACUUM INTO` snapshots and pre-migration backups).
  Directory get backupsDir => Directory(p.join(dbDir.path, 'backups'));

  /// `.blink/index/` (rebuildable).
  Directory get indexDir => Directory(p.join(internalDir.path, 'index'));

  /// `.blink/index/fts.db`.
  File get ftsDbFile => File(p.join(indexDir.path, 'fts.db'));

  /// `.blink/history/`.
  Directory get historyDir => Directory(p.join(internalDir.path, 'history'));

  /// `.blink/trash/`.
  Directory get trashDir => Directory(p.join(internalDir.path, 'trash'));

  /// `.blink/legacy/` (created only by the #71 migration).
  Directory get legacyDir => Directory(p.join(internalDir.path, 'legacy'));

  /// `.blink/cache/` (thumbnails etc.; may be deleted wholesale).
  Directory get cacheDir => Directory(p.join(internalDir.path, 'cache'));

  /// Directories `FileVault.open` guarantees to exist.
  List<Directory> get requiredDirectories => <Directory>[
    internalDir,
    dbDir,
    backupsDir,
    indexDir,
    historyDir,
    trashDir,
    cacheDir,
  ];

  /// `.blink/history/<sha[0:2]>/<sha>` for a lowercase 64-hex SHA-256.
  File historyFileFor(String sha256) {
    if (!isLowerHexSha256(sha256)) {
      throw ArgumentError.value(sha256, 'sha256', 'must be 64 lowercase hex');
    }
    return File(p.join(historyDir.path, sha256.substring(0, 2), sha256));
  }

  /// `<stamp>` directory name under `.blink/trash/` for a deletion instant:
  /// `YYYYMMDDTHHMMSSmmmZ` in UTC (sortable, Windows-safe).
  static String trashStampFor(DateTime deletedAt) {
    final utc = deletedAt.toUtc();
    final ms = utc.millisecond.toString().padLeft(3, '0');
    final compact = formatCompactUtcStamp(utc); // YYYYMMDDTHHMMSSZ
    return '${compact.substring(0, compact.length - 1)}${ms}Z';
  }

  /// Trash-relative path `<stamp>/<original os_rel_path>`.
  static String trashRelPathFor(DateTime deletedAt, String originalOsRelPath) =>
      '${trashStampFor(deletedAt)}/${_trimSlashes(originalOsRelPath)}';

  /// Absolute location of a trash-relative path.
  FileSystemEntity trashEntityFor(
    String trashRelPath, {
    bool isDirectory = false,
  }) {
    final abs = p.joinAll(<String>[trashDir.path, ..._splitRel(trashRelPath)]);
    return isDirectory ? Directory(abs) : File(abs);
  }

  /// Absolute platform path for a vault-relative `/`-separated path.
  String absolutePathOf(String osRelPath) {
    final segments = _splitRel(osRelPath);
    if (segments.isEmpty) {
      return root.path;
    }
    return p.joinAll(<String>[root.path, ...segments]);
  }

  File fileOf(String osRelPath) => File(absolutePathOf(osRelPath));

  Directory directoryOf(String osRelPath) =>
      Directory(absolutePathOf(osRelPath));

  /// Vault-relative `/`-separated path of [absolutePath], or `null` when it is
  /// the root itself or lies outside [root] (never escapes the vault).
  ///
  /// Callers on Windows must strip a `\\?\` prefix first (see
  /// `stripExtendedLengthPrefix` in `path_rules.dart`).
  String? relPathOf(String absolutePath) {
    final normalized = p.normalize(absolutePath);
    if (!p.isWithin(root.path, normalized)) {
      return null;
    }
    final rel = p.relative(normalized, from: root.path);
    return p.split(rel).join('/');
  }

  static List<String> _splitRel(String relPath) {
    final segments = relPath
        .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    for (final s in segments) {
      if (s == '.' || s == '..') {
        throw ArgumentError.value(
          relPath,
          'relPath',
          'must not contain . or ..',
        );
      }
    }
    return segments;
  }

  static String _trimSlashes(String relPath) => _splitRel(relPath).join('/');

  // ---------------------------------------------------------------------------
  // Reserved names and hidden / ignore rules (design §2 "隐藏与忽略").
  // ---------------------------------------------------------------------------

  static const String vaultJsonFileName = 'vault.json';
  static const String internalDirName = '.blink';

  /// Private-folder marker: hidden from the tree, but indexed and synced.
  static const String privateFolderMarker = '.blink-private';

  /// Vault-root declarative rules file: hidden from the default tree, indexed
  /// and synced across devices, never treated as a user note or derived doc.
  static const String rulesFileName = '.blink-rules.json';

  /// Suffix of BLINK atomic-write temp files `.<name>.<micros>.<nonce>.blink-tmp`.
  static const String tempFileSuffix = '.blink-tmp';

  /// `true` for the vault-root declarative rules file `.blink-rules.json`.
  static bool isRulesFilePath(String osRelPath) {
    final segments = osRelPath
        .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    return segments.length == 1 && segments.first == rulesFileName;
  }

  /// `true` for a `.blink-private` folder privacy marker at root or any folder.
  static bool isPrivateMarkerPath(String osRelPath) {
    final segments = osRelPath
        .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    return segments.isNotEmpty && segments.last == privateFolderMarker;
  }

  /// Root-level entries that are BLINK-reserved (never indexed / synced /
  /// deletable in-app).
  static bool isReservedRootEntry(String osRelPath) {
    final segments = osRelPath.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) {
      return true;
    }
    if (segments.first == internalDirName) {
      return true;
    }
    return segments.length == 1 && segments.first == vaultJsonFileName;
  }

  /// `true` for BLINK atomic-write temp files (always ignored).
  static bool isBlinkTempName(String name) => name.endsWith(tempFileSuffix);

  /// Dot-prefixed names are hidden, except the `.blink-private` marker.
  static bool isHiddenName(String name) =>
      name.startsWith('.') && name != privateFolderMarker;

  /// Whether a vault-relative path should be indexed: excludes reserved root
  /// entries, temp files, and (unless [includeHidden]) any hidden segment.
  /// Nested vault detection is separate (needs disk access).
  static bool shouldIndex(String osRelPath, {bool includeHidden = false}) {
    if (isReservedRootEntry(osRelPath)) {
      return false;
    }
    final segments = osRelPath
        .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
        .where((s) => s.isNotEmpty)
        .toList();
    if (segments.isEmpty) {
      return false;
    }
    if (isBlinkTempName(segments.last)) {
      return false;
    }
    if (segments.length == 1 && segments.first == rulesFileName) {
      return true;
    }
    if (!includeHidden) {
      for (final segment in segments) {
        if (isHiddenName(segment)) {
          return false;
        }
      }
    }
    return true;
  }
}

final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

/// Whether [value] is a lowercase 64-character hex SHA-256 digest.
bool isLowerHexSha256(String value) => _sha256Pattern.hasMatch(value);
