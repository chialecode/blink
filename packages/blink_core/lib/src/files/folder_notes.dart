import 'dart:io' show Platform;

import 'package:meta/meta.dart';

import 'file_vault_layout.dart';
import 'file_vault_models.dart';
import 'path_rules.dart' as rules;

/// Pure derived folder-note recognition and external-rename mismatch detection
/// (`docs/design/file-vault.md` §2 & §5).
///
/// Convention: a direct child `X.md` inside non-root folder `X/` is that
/// folder's folder note. Comparison uses Unicode NFC, and Unicode full case
/// folding on case-insensitive operating systems (`Windows` / `macOS`).
///
/// Vault root files, `README.md`, and `index.md` (unless matching their own
/// parent folder name) remain ordinary notes. No database column, marker file,
/// or file-content mutation is ever introduced.

/// Default platform case-insensitivity matching `docs/design/file-vault.md` §2.
bool get defaultFolderNoteCaseInsensitive =>
    Platform.isWindows || Platform.isMacOS;

/// Advisory emitted when an external rename/move breaks a folder note's
/// same-name relationship with its enclosing folder (BLINK never auto-rewrites
/// files on external renames; UI offers one-click sync in External Changes).
@immutable
final class ExternalFolderNoteMismatch {
  const ExternalFolderNoteMismatch({
    required this.fileId,
    required this.previousOsRelPath,
    required this.currentOsRelPath,
    required this.suggestedOsRelPath,
    required this.previousFolderOsRelPath,
    required this.currentFolderOsRelPath,
  });

  final String fileId;

  /// Vault-relative path before the external rename (e.g. `读书/读书.md`).
  final String previousOsRelPath;

  /// Vault-relative path after the external rename (e.g. `书单/读书.md`).
  final String currentOsRelPath;

  /// Suggested synced folder-note path in the current folder (e.g. `书单/书单.md`).
  final String suggestedOsRelPath;

  /// Previous owning folder path (e.g. `读书`).
  final String previousFolderOsRelPath;

  /// Current enclosing folder path (e.g. `书单`).
  final String currentFolderOsRelPath;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ExternalFolderNoteMismatch &&
          fileId == other.fileId &&
          previousOsRelPath == other.previousOsRelPath &&
          currentOsRelPath == other.currentOsRelPath &&
          suggestedOsRelPath == other.suggestedOsRelPath &&
          previousFolderOsRelPath == other.previousFolderOsRelPath &&
          currentFolderOsRelPath == other.currentFolderOsRelPath;

  @override
  int get hashCode => Object.hash(
    fileId,
    previousOsRelPath,
    currentOsRelPath,
    suggestedOsRelPath,
    previousFolderOsRelPath,
    currentFolderOsRelPath,
  );
}

/// Returns whether [osRelPath] is the same-name folder note (`X/X.md`) of its
/// immediate parent folder.
///
/// - Vault root files (`segments.length < 2`) always return `false`.
/// - Reserved internal paths (`.blink/**`, `vault.json`, `*.blink-tmp`,
///   `.blink-private`) always return `false`.
/// - Only `.md` (not `.markdown` or `.txt`) qualifies; comparison uses Unicode
///   NFC and is case-insensitive when [caseInsensitive] is `true` (defaults to
///   [defaultFolderNoteCaseInsensitive]).
bool isFolderNotePath(String osRelPath, {bool? caseInsensitive}) {
  final segments = _cleanPathSegments(osRelPath);
  if (segments == null || segments.length < 2) {
    return false;
  }
  final folderName = segments[segments.length - 2];
  final fileName = segments.last;
  return _segmentMatchesFolderNoteName(
    folderName: folderName,
    fileName: fileName,
    caseInsensitive: caseInsensitive ?? defaultFolderNoteCaseInsensitive,
  );
}

/// Returns whether [fileOsRelPath] is the direct same-name folder note of
/// [folderOsRelPath].
///
/// Returns `false` when [folderOsRelPath] is the vault root (`''`) or reserved.
bool isFolderNoteOf(
  String folderOsRelPath,
  String fileOsRelPath, {
  bool? caseInsensitive,
}) {
  final folderSegments = _cleanPathSegments(folderOsRelPath);
  if (folderSegments == null || folderSegments.isEmpty) {
    return false;
  }
  final fileSegments = _cleanPathSegments(fileOsRelPath);
  if (fileSegments == null ||
      fileSegments.length != folderSegments.length + 1) {
    return false;
  }
  final insensitive = caseInsensitive ?? defaultFolderNoteCaseInsensitive;
  for (var i = 0; i < folderSegments.length; i++) {
    if (!_segmentsEqual(
      folderSegments[i],
      fileSegments[i],
      caseInsensitive: insensitive,
    )) {
      return false;
    }
  }
  return _segmentMatchesFolderNoteName(
    folderName: folderSegments.last,
    fileName: fileSegments.last,
    caseInsensitive: insensitive,
  );
}

/// Returns the owning folder `os_rel_path` if [fileOsRelPath] is a folder note,
/// or `null` otherwise.
String? folderNoteOwnerFolder(String fileOsRelPath, {bool? caseInsensitive}) {
  final segments = _cleanPathSegments(fileOsRelPath);
  if (segments == null || segments.length < 2) {
    return null;
  }
  final folderName = segments[segments.length - 2];
  final fileName = segments.last;
  if (!_segmentMatchesFolderNoteName(
    folderName: folderName,
    fileName: fileName,
    caseInsensitive: caseInsensitive ?? defaultFolderNoteCaseInsensitive,
  )) {
    return null;
  }
  return segments.sublist(0, segments.length - 1).join('/');
}

/// Returns the canonical folder-note path (`<folder>/<folderName>.md`) for a
/// non-root folder [folderOsRelPath], or `null` for vault root / invalid paths.
String? folderNotePathForFolder(String folderOsRelPath) {
  final segments = _cleanPathSegments(folderOsRelPath);
  if (segments == null || segments.isEmpty) {
    return null;
  }
  final folderName = segments.last;
  return '${segments.join('/')}/$folderName.md';
}

/// Returns the default initial Markdown body (`# X`) for a newly created folder
/// note inside [folderOsRelPath].
String folderNoteInitialBody(String folderOsRelPath) {
  final segments = _cleanPathSegments(folderOsRelPath);
  if (segments == null || segments.isEmpty) {
    return '';
  }
  return '# ${segments.last}';
}

/// Finds the active [VaultFileRecord] representing the folder note of
/// [folderOsRelPath] among [candidates], or `null` if absent.
///
/// If multiple case-variant records somehow coexist in [candidates], an exact
/// NFC match (`X.md`) is preferred deterministically before lexicographical
/// `osRelPath` ordering.
VaultFileRecord? findFolderNoteRecord(
  String folderOsRelPath,
  Iterable<VaultFileRecord> candidates, {
  bool? caseInsensitive,
}) {
  final folderSegments = _cleanPathSegments(folderOsRelPath);
  if (folderSegments == null || folderSegments.isEmpty) {
    return null;
  }
  final expectedNameNfc = rules.toNfc('${folderSegments.last}.md');
  final matches = <VaultFileRecord>[];
  for (final rec in candidates) {
    if (rec.isDeleted) {
      continue;
    }
    if (isFolderNoteOf(
      folderOsRelPath,
      rec.osRelPath,
      caseInsensitive: caseInsensitive,
    )) {
      matches.add(rec);
    }
  }
  if (matches.isEmpty) {
    return null;
  }
  if (matches.length == 1) {
    return matches.single;
  }
  matches.sort((a, b) {
    final aSlash = a.osRelPath.lastIndexOf('/');
    final bSlash = b.osRelPath.lastIndexOf('/');
    final aBase = aSlash < 0 ? a.osRelPath : a.osRelPath.substring(aSlash + 1);
    final bBase = bSlash < 0 ? b.osRelPath : b.osRelPath.substring(bSlash + 1);
    final aExact = rules.toNfc(aBase) == expectedNameNfc ? 0 : 1;
    final bExact = rules.toNfc(bBase) == expectedNameNfc ? 0 : 1;
    if (aExact != bExact) {
      return aExact.compareTo(bExact);
    }
    return a.osRelPath.compareTo(b.osRelPath);
  });
  return matches.first;
}

/// Returns `true` when renaming/moving [fromOsRelPath] to [toOsRelPath] causes
/// a folder note to lose its same-name folder-note status.
bool doesRenameBreakFolderNote({
  required String fromOsRelPath,
  required String toOsRelPath,
  bool? caseInsensitive,
}) {
  return isFolderNotePath(fromOsRelPath, caseInsensitive: caseInsensitive) &&
      !isFolderNotePath(toOsRelPath, caseInsensitive: caseInsensitive);
}

/// Inspects an externally detected file move and returns an
/// [ExternalFolderNoteMismatch] when the file used to be a folder note, no
/// longer matches its enclosing folder name, and still resides in a non-root
/// folder where a synced `<folder>/<folderName>.md` path can be proposed.
ExternalFolderNoteMismatch? detectExternalFolderNoteMismatch(
  ScannedFileMove move, {
  bool? caseInsensitive,
}) {
  final prevFolder = folderNoteOwnerFolder(
    move.fromOsRelPath,
    caseInsensitive: caseInsensitive,
  );
  if (prevFolder == null) {
    return null;
  }
  if (isFolderNotePath(move.toOsRelPath, caseInsensitive: caseInsensitive)) {
    return null;
  }
  final newSegments = _cleanPathSegments(move.toOsRelPath);
  if (newSegments == null || newSegments.length < 2) {
    // Vault root does not have folder notes.
    return null;
  }
  final currentFolder = newSegments
      .sublist(0, newSegments.length - 1)
      .join('/');
  final suggested = folderNotePathForFolder(currentFolder);
  if (suggested == null) {
    return null;
  }
  return ExternalFolderNoteMismatch(
    fileId: move.fileId,
    previousOsRelPath: _cleanPathSegments(move.fromOsRelPath)!.join('/'),
    currentOsRelPath: newSegments.join('/'),
    suggestedOsRelPath: suggested,
    previousFolderOsRelPath: prevFolder,
    currentFolderOsRelPath: currentFolder,
  );
}

// ---------------------------------------------------------------------------
// Internal pure helpers.
// ---------------------------------------------------------------------------

List<String>? _cleanPathSegments(String rawPath) {
  if (rawPath.isEmpty) {
    return null;
  }
  final segments = rawPath
      .split(Platform.isWindows ? RegExp(r'[\\/]') : '/')
      .where((s) => s.isNotEmpty)
      .toList(growable: false);
  if (segments.isEmpty) {
    return null;
  }
  for (final s in segments) {
    if (s == '.' || s == '..') {
      return null;
    }
  }
  final joined = segments.join('/');
  if (FileVaultLayout.isReservedRootEntry(joined)) {
    return null;
  }
  final last = segments.last;
  if (FileVaultLayout.isBlinkTempName(last) ||
      last == FileVaultLayout.privateFolderMarker) {
    return null;
  }
  return segments;
}

bool _segmentsEqual(String a, String b, {required bool caseInsensitive}) {
  if (caseInsensitive) {
    return rules.canonicalKey(a) == rules.canonicalKey(b);
  }
  return rules.toNfc(a) == rules.toNfc(b);
}

bool _segmentMatchesFolderNoteName({
  required String folderName,
  required String fileName,
  required bool caseInsensitive,
}) {
  return _segmentsEqual(
    fileName,
    '$folderName.md',
    caseInsensitive: caseInsensitive,
  );
}
