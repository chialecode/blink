import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';

import 'package:blink_client/application/path_utils.dart';

/// Resolves the actual on-disk `os_rel_path` of [folderOsRelPath]'s same-name
/// folder note (`X/X.md`), honoring `vault.config.caseInsensitive` and Unicode
/// NFC without fabricating mismatched path casing or duplicating `vault_files`
/// rows.
String? resolveFolderNoteOsRelPath(FileVault vault, String folderOsRelPath) {
  if (!vault.isOpen) {
    return null;
  }
  final expectedRel = folderNotePathForFolder(folderOsRelPath);
  if (expectedRel == null) {
    return null;
  }
  final normDir = folderOsRelPath
      .replaceAll(r'\', '/')
      .split('/')
      .where((s) => s.isNotEmpty)
      .join('/');
  if (vault.rulesMatcher.isIgnored(normDir, isDirectory: true) ||
      vault.rulesMatcher.isIgnored(expectedRel, isDirectory: false)) {
    return null;
  }
  final indexed = vault.repository.findFolderNote(folderOsRelPath);
  if (indexed != null &&
      !vault.rulesMatcher.isIgnored(indexed.osRelPath, isDirectory: false)) {
    return indexed.osRelPath;
  }
  // If `vault_files` already contains an active non-ignored canonical-key match
  // (for example `Docs/docs.md` under `caseInsensitive: false`), `findFolderNote`
  // has already rejected it under the vault's case-sensitivity rule.
  if (vault.index
      .activeByCanonicalKeyOf(expectedRel)
      .any(
        (r) => !vault.rulesMatcher.isIgnored(r.osRelPath, isDirectory: false),
      )) {
    return null;
  }
  final dir = vault.layout.directoryOf(normDir);
  if (!dir.existsSync()) {
    return null;
  }
  List<FileSystemEntity> entities;
  try {
    entities = dir.listSync(followLinks: false);
  } on FileSystemException {
    return null;
  }
  final caseInsensitive = vault.config.caseInsensitive;
  final expectedNameNfc = toNfc('${pathBasename(normDir)}.md');
  final matches = <String>[];
  for (final entity in entities) {
    if (entity is Link || entity is! File) {
      continue;
    }
    final name = pathBasename(entity.path);
    if (FileVaultLayout.isBlinkTempName(name) ||
        name == FileVaultLayout.privateFolderMarker) {
      continue;
    }
    final actualRel = '$normDir/$name';
    if (FileVaultLayout.isReservedRootEntry(actualRel) ||
        FileVaultLayout.isRulesFilePath(actualRel) ||
        vault.rulesMatcher.isIgnored(actualRel, isDirectory: false)) {
      continue;
    }
    if (isFolderNoteOf(normDir, actualRel, caseInsensitive: caseInsensitive)) {
      matches.add(actualRel);
    }
  }
  if (matches.isEmpty) {
    return null;
  }
  if (matches.length == 1) {
    return matches.single;
  }
  matches.sort((a, b) {
    final aExact = toNfc(pathBasename(a)) == expectedNameNfc ? 0 : 1;
    final bExact = toNfc(pathBasename(b)) == expectedNameNfc ? 0 : 1;
    if (aExact != bExact) {
      return aExact.compareTo(bExact);
    }
    return a.compareTo(b);
  });
  return matches.first;
}

/// Node classification inside BLINK's disk-isomorphic File Explorer tree.
enum FileTreeNodeKind { folder, file, nestedVault }

/// Immutable flattened row rendered by `SliverFixedExtentList(itemExtent: 28.0)`.
@immutable
class FileTreeNode {
  const FileTreeNode({
    required this.osRelPath,
    required this.parentOsRelPath,
    required this.name,
    required this.displayName,
    required this.nodeKind,
    required this.depth,
    required this.isExpanded,
    required this.isPrivate,
    required this.isHidden,
    this.hasDirectPrivateMarker = false,
    this.folderNoteOsRelPath,
    this.isFolderNote = false,
    this.fileRecord,
    this.fileKind,
    this.byteSize = 0,
    this.mtimeMs = 0,
    this.createdAt = '',
  });

  /// On-disk relative path (`/`-separated), unique within the vault.
  final String osRelPath;

  /// Parent directory `osRelPath` (`''` for root children).
  final String parentOsRelPath;

  /// Raw basename on disk.
  final String name;

  /// Display title shown in the tree (hides `.md` suffix for Markdown files).
  final String displayName;

  final FileTreeNodeKind nodeKind;
  final int depth;
  final bool isExpanded;
  final bool isPrivate;
  final bool isHidden;

  /// `true` only when this folder directly owns a `.blink-private` marker file
  /// (as opposed to inheriting privacy from an ancestor private folder).
  final bool hasDirectPrivateMarker;

  /// Direct same-name folder note path (`X/X.md`) when this row is a folder
  /// carrying a folder note, or `null` otherwise.
  final String? folderNoteOsRelPath;

  /// `true` when this file row is the same-name folder note of its parent folder.
  final bool isFolderNote;
  final VaultFileRecord? fileRecord;
  final VaultFileKind? fileKind;
  final int byteSize;
  final int mtimeMs;
  final String createdAt;

  bool get isFolder => nodeKind == FileTreeNodeKind.folder;
  bool get isNestedVault => nodeKind == FileTreeNodeKind.nestedVault;
  bool get isFile => nodeKind == FileTreeNodeKind.file;
  bool get hasFolderNote => isFolder && folderNoteOsRelPath != null;

  /// Formats display name per `docs/ui.md` §4.5 (Markdown hides `.md`).
  static String formatDisplayName(String fileName, {required bool isFile}) {
    if (!isFile) {
      return fileName;
    }
    if (fileName.length > 3 && fileName.toLowerCase().endsWith('.md')) {
      return fileName.substring(0, fileName.length - 3);
    }
    return fileName;
  }
}

/// Lazy-loading, virtualized flat directory tree controller backed by a format 2
/// [FileVault] (`SPK-FV-02`, `docs/ui.md` §4.5, `INV-06`, `INV-12`).
///
/// Only reads a folder's immediate children on disk when that folder is
/// expanded, keeping `visibleNodes` strictly proportional to expanded entries so
/// `SliverFixedExtentList.builder(itemExtent: 28.0)` scrolls smoothly at 50k+
/// files.
class FileExplorerController extends ChangeNotifier {
  FileExplorerController({
    FileVault? vault,
    FileSortBy initialSortBy = FileSortBy.name,
    bool showHiddenFiles = false,
    bool showFolderNotesInTree = false,
  }) : _sortBy = initialSortBy {
    _vault = vault;
    _showHiddenFiles = showHiddenFiles;
    _showFolderNotesInTree = showFolderNotesInTree;
    if (_vault != null && _vault!.isOpen) {
      reloadAllLoaded();
    }
  }

  FileVault? _vault;
  FileSortBy _sortBy;
  bool _showHiddenFiles = false;
  bool _showFolderNotesInTree = false;

  final Set<String> _expandedFolders = <String>{};
  final Map<String, List<_RawNodeEntry>> _loadedChildren =
      <String, List<_RawNodeEntry>>{};
  List<FileTreeNode> _visibleNodes = const <FileTreeNode>[];

  String? _selectedPath;
  String? _activeFilePath;
  int _pendingExternalChangeCount = 0;
  int _scrollRequestVersion = 0;
  int? _pendingScrollIndex;
  bool _isDisposed = false;

  FileVault? get vault => _vault;
  FileSortBy get sortBy => _sortBy;
  bool get showHiddenFiles => _showHiddenFiles;
  bool get showFolderNotesInTree => _showFolderNotesInTree;
  List<FileTreeNode> get visibleNodes => _visibleNodes;
  Set<String> get expandedFolders => Set<String>.unmodifiable(_expandedFolders);
  String? get selectedPath => _selectedPath;
  String? get activeFilePath => _activeFilePath;

  /// Reserved slot for `#75` external changes review badge (`外部改动 N`).
  int get pendingExternalChangeCount => _pendingExternalChangeCount;

  /// Monotonic counter incremented when the tree wants to scroll to
  /// [pendingScrollIndex] (e.g. `Ctrl/Cmd+Shift+E` or opening a tab).
  int get scrollRequestVersion => _scrollRequestVersion;
  int? get pendingScrollIndex => _pendingScrollIndex;

  /// Display name of the vault root folder (shown in the `44px` sidebar header).
  String get rootFolderName {
    final active = _vault;
    if (active == null) {
      return '文件';
    }
    final name = pathBasename(active.layout.root.path).trim();
    return name.isEmpty ? active.layout.root.path : name;
  }

  /// Target folder for creating a new note/folder in File Explorer mode:
  /// - selected folder -> that folder
  /// - selected file -> its parent folder
  /// - nothing selected (or nested vault) -> vault root `''`
  String get selectedFolderForNewItem {
    final path = _selectedPath;
    if (path == null || path.isEmpty) {
      return '';
    }
    final node = nodeByPath(path);
    if (node == null) {
      return '';
    }
    if (node.isFolder) {
      return node.osRelPath;
    }
    if (node.isFile) {
      return node.parentOsRelPath;
    }
    return '';
  }

  /// Returns `true` if [folderOsRelPath] has already been lazily loaded.
  bool isFolderLoaded(String folderOsRelPath) =>
      _loadedChildren.containsKey(_normalizeRel(folderOsRelPath));

  /// Looks up a currently visible node by [osRelPath].
  FileTreeNode? nodeByPath(String osRelPath) {
    final norm = _normalizeRel(osRelPath);
    for (final node in _visibleNodes) {
      if (node.osRelPath == norm) {
        return node;
      }
    }
    return null;
  }

  /// Rebinds the controller to a new [FileVault] (or clears when `null`).
  void bindVault(
    FileVault? vault, {
    bool? showHiddenFiles,
    bool? showFolderNotesInTree,
  }) {
    final sameVault = identical(_vault, vault);
    _vault = vault;
    if (showHiddenFiles != null) {
      _showHiddenFiles = showHiddenFiles;
    }
    if (showFolderNotesInTree != null) {
      _showFolderNotesInTree = showFolderNotesInTree;
    }
    if (!sameVault) {
      _expandedFolders.clear();
      _loadedChildren.clear();
      _selectedPath = null;
      _activeFilePath = null;
      _pendingExternalChangeCount = 0;
    }
    if (_vault != null && _vault!.isOpen) {
      reloadAllLoaded();
    } else {
      _visibleNodes = const <FileTreeNode>[];
      _safeNotify();
    }
  }

  void setPendingExternalChangeCount(int count) {
    final normalized = count < 0 ? 0 : count;
    if (_pendingExternalChangeCount == normalized) {
      return;
    }
    _pendingExternalChangeCount = normalized;
    _safeNotify();
  }

  void setSortBy(FileSortBy next) {
    if (_sortBy == next) {
      return;
    }
    _sortBy = next;
    _rebuildVisibleNodes();
    _safeNotify();
  }

  void setShowHiddenFiles(bool show) {
    if (_showHiddenFiles == show) {
      return;
    }
    _showHiddenFiles = show;
    reloadAllLoaded();
  }

  void setShowFolderNotesInTree(bool show) {
    if (_showFolderNotesInTree == show) {
      return;
    }
    _showFolderNotesInTree = show;
    _rebuildVisibleNodes();
    _safeNotify();
  }

  void selectPath(String? osRelPath) {
    final norm = osRelPath == null ? null : _normalizeRel(osRelPath);
    if (_selectedPath == norm) {
      return;
    }
    _selectedPath = norm;
    _safeNotify();
  }

  /// Highlights [osRelPath] as the active tab file and optionally expands
  /// ancestors & requests scroll reveal.
  void setActiveFilePath(String? osRelPath, {bool reveal = true}) {
    final norm = osRelPath == null || osRelPath.isEmpty
        ? null
        : _normalizeRel(osRelPath);
    final changed = _activeFilePath != norm;
    _activeFilePath = norm;
    if (norm != null && reveal) {
      revealPath(norm);
      return;
    }
    if (changed) {
      _safeNotify();
    }
  }

  /// Expands all ancestor folders lazily, highlights [osRelPath], and requests
  /// scrolling it into view (`Ctrl/Cmd + Shift + E` or "在文件树中显示").
  bool revealPath(String osRelPath) {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return false;
    }
    final norm = _normalizeRel(osRelPath);
    if (norm.isEmpty ||
        active.rulesMatcher.isIgnored(norm, isDirectory: false)) {
      return false;
    }
    // When folder notes are folded into their parent folder row, reveal and
    // highlight the owning folder row instead of the hidden child file.
    final targetPath =
        (!_showFolderNotesInTree &&
            isFolderNotePath(
              norm,
              caseInsensitive: active.config.caseInsensitive,
            ))
        ? (folderNoteOwnerFolder(
                norm,
                caseInsensitive: active.config.caseInsensitive,
              ) ??
              norm)
        : norm;
    final segments = targetPath.split('/');
    _loadFolderChildren('');
    var current = '';
    for (var i = 0; i < segments.length - 1; i++) {
      current = current.isEmpty ? segments[i] : '$current/${segments[i]}';
      _expandedFolders.add(current);
      _loadFolderChildren(current);
    }
    _rebuildVisibleNodes();
    final idx = _visibleNodes.indexWhere((n) => n.osRelPath == targetPath);
    _selectedPath = targetPath;
    if (idx >= 0) {
      _pendingScrollIndex = idx;
      _scrollRequestVersion++;
    }
    _safeNotify();
    return idx >= 0;
  }

  void expandFolder(String folderOsRelPath) {
    final norm = _normalizeRel(folderOsRelPath);
    if (norm.isEmpty) {
      return;
    }
    final alreadyExpanded = _expandedFolders.contains(norm);
    _expandedFolders.add(norm);
    if (!_loadedChildren.containsKey(norm)) {
      _loadFolderChildren(norm);
    }
    if (!alreadyExpanded) {
      _rebuildVisibleNodes();
      _safeNotify();
    }
  }

  void collapseFolder(String folderOsRelPath) {
    final norm = _normalizeRel(folderOsRelPath);
    if (!_expandedFolders.remove(norm)) {
      return;
    }
    _rebuildVisibleNodes();
    _safeNotify();
  }

  void toggleFolder(String folderOsRelPath) {
    final norm = _normalizeRel(folderOsRelPath);
    if (_expandedFolders.contains(norm)) {
      collapseFolder(norm);
    } else {
      expandFolder(norm);
    }
  }

  void collapseAll() {
    if (_expandedFolders.isEmpty) {
      return;
    }
    _expandedFolders.clear();
    _rebuildVisibleNodes();
    // If selected path is now hidden inside a collapsed folder, keep selection on root ancestor.
    if (_selectedPath != null &&
        !_visibleNodes.any((n) => n.osRelPath == _selectedPath)) {
      final firstSegment = _selectedPath!.split('/').first;
      if (_visibleNodes.any((n) => n.osRelPath == firstSegment)) {
        _selectedPath = firstSegment;
      } else {
        _selectedPath = null;
      }
    }
    _safeNotify();
  }

  /// Refreshes the root and every currently expanded folder from disk + index
  /// without eagerly traversing collapsed subdirectories.
  void reloadAllLoaded() {
    final active = _vault;
    if (active == null || !active.isOpen) {
      _loadedChildren.clear();
      _visibleNodes = const <FileTreeNode>[];
      _safeNotify();
      return;
    }
    final privatePrefixes = active.privacy.listPrivateFolderPrefixes();
    _loadedChildren.clear();
    _loadFolderChildren('', privatePrefixes: privatePrefixes);
    final staleExpanded = <String>[];
    for (final folder in _expandedFolders) {
      final dir = active.layout.directoryOf(folder);
      if (!dir.existsSync()) {
        staleExpanded.add(folder);
      } else {
        _loadFolderChildren(folder, privatePrefixes: privatePrefixes);
      }
    }
    _expandedFolders.removeAll(staleExpanded);
    _rebuildVisibleNodes();
    _safeNotify();
  }

  /// Refreshes a single folder (and root if `''`) after a localized file op.
  void refreshFolder(String folderOsRelPath) {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final norm = _normalizeRel(folderOsRelPath);
    final privatePrefixes = active.privacy.listPrivateFolderPrefixes();
    _loadFolderChildren(norm, privatePrefixes: privatePrefixes);
    _rebuildVisibleNodes();
    _safeNotify();
  }

  /// Updates expanded/selected state after a folder rename or move.
  void remapMovedPrefix(
    String fromOsRelPath,
    String toOsRelPath, {
    List<PlannedFileMove> movedFiles = const <PlannedFileMove>[],
  }) {
    final from = _normalizeRel(fromOsRelPath);
    final to = _normalizeRel(toOsRelPath);
    final exactRemap = <String, String>{
      for (final m in movedFiles)
        _normalizeRel(m.oldOsRelPath): _normalizeRel(m.newOsRelPath),
    };
    final nextExpanded = <String>{};
    for (final path in _expandedFolders) {
      if (path == from) {
        nextExpanded.add(to);
      } else if (path.startsWith('$from/')) {
        nextExpanded.add('$to${path.substring(from.length)}');
      } else {
        nextExpanded.add(path);
      }
    }
    _expandedFolders
      ..clear()
      ..addAll(nextExpanded);
    if (_selectedPath != null) {
      final exact = exactRemap[_selectedPath!];
      if (exact != null) {
        _selectedPath = exact;
      } else if (_selectedPath == from) {
        _selectedPath = to;
      } else if (_selectedPath!.startsWith('$from/')) {
        _selectedPath = '$to${_selectedPath!.substring(from.length)}';
      }
    }
    if (_activeFilePath != null) {
      final exact = exactRemap[_activeFilePath!];
      if (exact != null) {
        _activeFilePath = exact;
      } else if (_activeFilePath == from) {
        _activeFilePath = to;
      } else if (_activeFilePath!.startsWith('$from/')) {
        _activeFilePath = '$to${_activeFilePath!.substring(from.length)}';
      }
    }
    reloadAllLoaded();
  }

  /// Keyboard navigation: `↑`.
  FileTreeNode? moveSelectionUp() {
    if (_visibleNodes.isEmpty) {
      return null;
    }
    final idx = _selectedPath == null
        ? -1
        : _visibleNodes.indexWhere((n) => n.osRelPath == _selectedPath);
    final nextIdx = idx <= 0 ? 0 : idx - 1;
    final next = _visibleNodes[nextIdx];
    _selectedPath = next.osRelPath;
    _pendingScrollIndex = nextIdx;
    _scrollRequestVersion++;
    _safeNotify();
    return next;
  }

  /// Keyboard navigation: `↓`.
  FileTreeNode? moveSelectionDown() {
    if (_visibleNodes.isEmpty) {
      return null;
    }
    final idx = _selectedPath == null
        ? -1
        : _visibleNodes.indexWhere((n) => n.osRelPath == _selectedPath);
    final nextIdx = idx < 0
        ? 0
        : (idx + 1 >= _visibleNodes.length
              ? _visibleNodes.length - 1
              : idx + 1);
    final next = _visibleNodes[nextIdx];
    _selectedPath = next.osRelPath;
    _pendingScrollIndex = nextIdx;
    _scrollRequestVersion++;
    _safeNotify();
    return next;
  }

  /// Keyboard navigation: `←` (collapse expanded folder, else jump to parent).
  void handleLeftArrow() {
    final path = _selectedPath;
    if (path == null) {
      return;
    }
    final node = nodeByPath(path);
    if (node == null) {
      return;
    }
    if (node.isFolder && node.isExpanded) {
      collapseFolder(node.osRelPath);
      return;
    }
    if (node.parentOsRelPath.isNotEmpty) {
      final parentIdx = _visibleNodes.indexWhere(
        (n) => n.osRelPath == node.parentOsRelPath,
      );
      _selectedPath = node.parentOsRelPath;
      if (parentIdx >= 0) {
        _pendingScrollIndex = parentIdx;
        _scrollRequestVersion++;
      }
      _safeNotify();
    }
  }

  /// Keyboard navigation: `→` (expand collapsed folder, else select first child).
  void handleRightArrow() {
    final path = _selectedPath;
    if (path == null) {
      return;
    }
    final node = nodeByPath(path);
    if (node == null || !node.isFolder) {
      return;
    }
    if (!node.isExpanded) {
      expandFolder(node.osRelPath);
      return;
    }
    final idx = _visibleNodes.indexWhere((n) => n.osRelPath == path);
    if (idx >= 0 &&
        idx + 1 < _visibleNodes.length &&
        _visibleNodes[idx + 1].parentOsRelPath == path) {
      _selectedPath = _visibleNodes[idx + 1].osRelPath;
      _pendingScrollIndex = idx + 1;
      _scrollRequestVersion++;
      _safeNotify();
    }
  }

  /// Enumerates all selectable destination folders in the vault (for "移动到…").
  /// Never follows symlinks, skips `.blink/` and nested vaults.
  List<String> listAllFolders() {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return const <String>[];
    }
    final folders = <String>[];
    void walk(String relDir) {
      final dir = active.layout.directoryOf(relDir);
      if (!dir.existsSync()) {
        return;
      }
      List<FileSystemEntity> children;
      try {
        children = dir.listSync(followLinks: false);
      } on FileSystemException {
        return;
      }
      for (final entity in children) {
        if (entity is Link || entity is! Directory) {
          continue;
        }
        final name = pathBasename(entity.path);
        final childRel = relDir.isEmpty ? name : '$relDir/$name';
        if (FileVaultLayout.isReservedRootEntry(childRel) ||
            FileVaultLayout.isBlinkTempName(name)) {
          continue;
        }
        if (!_showHiddenFiles && FileVaultLayout.isHiddenName(name)) {
          continue;
        }
        if (active.rulesMatcher.isIgnored(childRel, isDirectory: true)) {
          continue;
        }
        final nestedProbe = FileVaultMetaStore.probeSync(
          File(pathJoin(entity.path, FileVaultLayout.vaultJsonFileName)),
        );
        if (nestedProbe.marksVaultRoot) {
          continue;
        }
        folders.add(childRel);
        walk(childRel);
      }
    }

    walk('');
    folders.sort(
      (a, b) =>
          canonicalKey(toLogicalRelPath(a))
              .compareTo(canonicalKey(toLogicalRelPath(b))),
    );
    return List<String>.unmodifiable(folders);
  }

  /// Returns whether [folderOsRelPath] itself carries a `.blink-private` marker
  /// or inherits privacy from an ancestor folder.
  bool isFolderPrivate(String folderOsRelPath) {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return false;
    }
    final norm = _normalizeRel(folderOsRelPath);
    final prefixes = active.privacy.listPrivateFolderPrefixes();
    if (prefixes.contains('')) {
      return true;
    }
    if (norm.isEmpty) {
      return false;
    }
    final key = canonicalKey(toLogicalRelPath(norm));
    if (prefixes.contains(key)) {
      return true;
    }
    for (final prefix in prefixes) {
      if (prefix.isNotEmpty && key.startsWith('$prefix/')) {
        return true;
      }
    }
    return FileSystemEntity.typeSync(
          active.layout.absolutePathOf(
            '$norm/${FileVaultLayout.privateFolderMarker}',
          ),
          followLinks: false,
        ) ==
        FileSystemEntityType.file;
  }

  /// Returns whether [folderOsRelPath] directly owns its own `.blink-private`
  /// marker file (used for "设为/取消私密文件夹" toggle).
  bool hasDirectPrivateMarker(String folderOsRelPath) {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return false;
    }
    final norm = _normalizeRel(folderOsRelPath);
    final markerRel = norm.isEmpty
        ? FileVaultLayout.privateFolderMarker
        : '$norm/${FileVaultLayout.privateFolderMarker}';
    return FileSystemEntity.typeSync(
          active.layout.absolutePathOf(markerRel),
          followLinks: false,
        ) ==
        FileSystemEntityType.file;
  }

  void _loadFolderChildren(
    String folderOsRelPath, {
    Set<String>? privatePrefixes,
  }) {
    final active = _vault;
    if (active == null || !active.isOpen) {
      return;
    }
    final normDir = _normalizeRel(folderOsRelPath);
    final dir = active.layout.directoryOf(normDir);
    if (!dir.existsSync()) {
      _loadedChildren[normDir] = const <_RawNodeEntry>[];
      return;
    }

    List<FileSystemEntity> entities;
    try {
      entities = dir.listSync(followLinks: false);
    } on FileSystemException {
      _loadedChildren[normDir] = const <_RawNodeEntry>[];
      return;
    }

    final prefixes =
        privatePrefixes ?? active.privacy.listPrivateFolderPrefixes();

    // Collect indexed records for direct file children in one batch.
    final directRecordsByRel = <String, VaultFileRecord>{};
    final indexedIds = <String>[];
    final candidates = <_DiskChild>[];

    for (final entity in entities) {
      if (entity is Link) {
        // INV-12: never follow symlinks or directory junctions.
        continue;
      }
      final name = pathBasename(entity.path);
      final childRel = normDir.isEmpty ? name : '$normDir/$name';
      if (FileVaultLayout.isReservedRootEntry(childRel) ||
          FileVaultLayout.isRulesFilePath(childRel) ||
          FileVaultLayout.isBlinkTempName(name) ||
          name == FileVaultLayout.privateFolderMarker) {
        continue;
      }
      final isDir = entity is Directory;
      if (active.rulesMatcher.isIgnored(childRel, isDirectory: isDir)) {
        continue;
      }
      final isHidden = name.startsWith('.');
      if (isHidden && !_showHiddenFiles) {
        continue;
      }
      FileStat stat;
      try {
        stat = entity.statSync();
      } on FileSystemException {
        continue;
      }
      VaultFileRecord? record;
      if (!isDir) {
        record = active.index.activeByOsRelPath(childRel);
        if (record != null) {
          directRecordsByRel[childRel] = record;
          indexedIds.add(record.fileId);
        }
      }
      candidates.add(
        _DiskChild(
          entity: entity,
          name: name,
          osRelPath: childRel,
          isDir: isDir,
          isHidden: isHidden,
          stat: stat,
        ),
      );
    }

    final privacyMap = active.privacy.getPrivacyMap(indexedIds);
    final entries = <_RawNodeEntry>[];

    for (final item in candidates) {
      if (item.isDir) {
        final probe = FileVaultMetaStore.probeSync(
          File(pathJoin(item.entity.path, FileVaultLayout.vaultJsonFileName)),
        );
        final isNested = probe.marksVaultRoot;
        final hasDirectPriv =
            !isNested && hasDirectPrivateMarker(item.osRelPath);
        final isPriv =
            !isNested &&
            (hasDirectPriv ||
                _isDirPrivate(
                  active,
                  item.osRelPath,
                  privatePrefixes: prefixes,
                ));
        final folderNoteRel = isNested
            ? null
            : resolveFolderNoteOsRelPath(active, item.osRelPath);
        entries.add(
          _RawNodeEntry(
            osRelPath: item.osRelPath,
            parentOsRelPath: normDir,
            name: item.name,
            displayName: item.name,
            nodeKind: isNested
                ? FileTreeNodeKind.nestedVault
                : FileTreeNodeKind.folder,
            isPrivate: isPriv,
            hasDirectPrivateMarker: hasDirectPriv,
            folderNoteOsRelPath: folderNoteRel,
            isHidden: item.isHidden,
            mtimeMs: item.stat.modified.millisecondsSinceEpoch,
            createdAt: formatOffsetTimestamp(item.stat.changed),
          ),
        );
      } else {
        final record = directRecordsByRel[item.osRelPath];
        final ext = record?.ext ?? vaultFileExtension(item.osRelPath);
        final kind = record?.kind ?? VaultFileKind.fromExtension(ext);
        final isPriv = record != null
            ? (privacyMap[record.fileId]?.isPrivate ?? false)
            : active.privacy.isPathInPrivateFolder(
                item.osRelPath,
                privateFolderPrefixes: prefixes,
              );
        final isFolderNote = isFolderNotePath(
          item.osRelPath,
          caseInsensitive: active.config.caseInsensitive,
        );
        entries.add(
          _RawNodeEntry(
            osRelPath: item.osRelPath,
            parentOsRelPath: normDir,
            name: item.name,
            displayName: FileTreeNode.formatDisplayName(
              item.name,
              isFile: true,
            ),
            nodeKind: FileTreeNodeKind.file,
            isPrivate: isPriv,
            isHidden: item.isHidden,
            isFolderNote: isFolderNote,
            fileRecord: record,
            fileKind: kind,
            byteSize: record?.byteSize ?? item.stat.size,
            mtimeMs:
                record?.mtimeMs ?? item.stat.modified.millisecondsSinceEpoch,
            createdAt:
                record?.createdAt ?? formatOffsetTimestamp(item.stat.changed),
          ),
        );
      }
    }

    _loadedChildren[normDir] = entries;
  }

  bool _isDirPrivate(
    FileVault vault,
    String folderOsRelPath, {
    required Set<String> privatePrefixes,
  }) {
    if (privatePrefixes.contains('')) {
      return true;
    }
    final key = canonicalKey(toLogicalRelPath(folderOsRelPath));
    if (privatePrefixes.contains(key)) {
      return true;
    }
    for (final prefix in privatePrefixes) {
      if (prefix.isNotEmpty && key.startsWith('$prefix/')) {
        return true;
      }
    }
    return FileSystemEntity.typeSync(
          vault.layout.absolutePathOf(
            '$folderOsRelPath/${FileVaultLayout.privateFolderMarker}',
          ),
          followLinks: false,
        ) ==
        FileSystemEntityType.file;
  }

  void _rebuildVisibleNodes() {
    final out = <FileTreeNode>[];

    void appendChildren(String parentRel, int depth) {
      final raw = _loadedChildren[parentRel];
      if (raw == null || raw.isEmpty) {
        return;
      }
      final sorted = List<_RawNodeEntry>.of(raw)..sort(_compareEntries);
      for (final item in sorted) {
        if (item.nodeKind == FileTreeNodeKind.file &&
            item.isFolderNote &&
            !_showFolderNotesInTree) {
          continue;
        }
        final expanded =
            item.nodeKind == FileTreeNodeKind.folder &&
            _expandedFolders.contains(item.osRelPath);
        out.add(
          FileTreeNode(
            osRelPath: item.osRelPath,
            parentOsRelPath: item.parentOsRelPath,
            name: item.name,
            displayName: item.displayName,
            nodeKind: item.nodeKind,
            depth: depth,
            isExpanded: expanded,
            isPrivate: item.isPrivate,
            isHidden: item.isHidden,
            hasDirectPrivateMarker: item.hasDirectPrivateMarker,
            folderNoteOsRelPath: item.folderNoteOsRelPath,
            isFolderNote: item.isFolderNote,
            fileRecord: item.fileRecord,
            fileKind: item.fileKind,
            byteSize: item.byteSize,
            mtimeMs: item.mtimeMs,
            createdAt: item.createdAt,
          ),
        );
        if (expanded) {
          appendChildren(item.osRelPath, depth + 1);
        }
      }
    }

    appendChildren('', 0);
    _visibleNodes = List<FileTreeNode>.unmodifiable(out);
  }

  int _compareEntries(_RawNodeEntry a, _RawNodeEntry b) {
    // Folders ALWAYS come before files (`docs/ui.md` §4.5).
    final aIsDir = a.nodeKind != FileTreeNodeKind.file;
    final bIsDir = b.nodeKind != FileTreeNodeKind.file;
    if (aIsDir != bIsDir) {
      return aIsDir ? -1 : 1;
    }
    if (aIsDir && bIsDir && a.nodeKind != b.nodeKind) {
      return a.nodeKind == FileTreeNodeKind.folder ? -1 : 1;
    }

    final nameCmp = canonicalKey(toLogicalRelPath(a.displayName))
        .compareTo(canonicalKey(toLogicalRelPath(b.displayName)));
    switch (_sortBy) {
      case FileSortBy.name:
        return nameCmp != 0 ? nameCmp : a.osRelPath.compareTo(b.osRelPath);
      case FileSortBy.mtimeDesc:
        final cmp = b.mtimeMs.compareTo(a.mtimeMs);
        return cmp != 0 ? cmp : nameCmp;
      case FileSortBy.createdAtDesc:
        final cmp = b.createdAt.compareTo(a.createdAt);
        return cmp != 0 ? cmp : nameCmp;
      case FileSortBy.kind:
        if (!aIsDir && !bIsDir) {
          final ak = a.fileKind?.index ?? VaultFileKind.other.index;
          final bk = b.fileKind?.index ?? VaultFileKind.other.index;
          if (ak != bk) {
            return ak.compareTo(bk);
          }
        }
        return nameCmp != 0 ? nameCmp : a.osRelPath.compareTo(b.osRelPath);
    }
  }

  static String _normalizeRel(String raw) =>
      raw.replaceAll(r'\', '/').split('/').where((s) => s.isNotEmpty).join('/');

  void _safeNotify() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }
}

class _DiskChild {
  const _DiskChild({
    required this.entity,
    required this.name,
    required this.osRelPath,
    required this.isDir,
    required this.isHidden,
    required this.stat,
  });

  final FileSystemEntity entity;
  final String name;
  final String osRelPath;
  final bool isDir;
  final bool isHidden;
  final FileStat stat;
}

class _RawNodeEntry {
  const _RawNodeEntry({
    required this.osRelPath,
    required this.parentOsRelPath,
    required this.name,
    required this.displayName,
    required this.nodeKind,
    required this.isPrivate,
    required this.isHidden,
    this.hasDirectPrivateMarker = false,
    this.folderNoteOsRelPath,
    this.isFolderNote = false,
    this.fileRecord,
    this.fileKind,
    this.byteSize = 0,
    this.mtimeMs = 0,
    this.createdAt = '',
  });

  final String osRelPath;
  final String parentOsRelPath;
  final String name;
  final String displayName;
  final FileTreeNodeKind nodeKind;
  final bool isPrivate;
  final bool isHidden;
  final bool hasDirectPrivateMarker;
  final String? folderNoteOsRelPath;
  final bool isFolderNote;
  final VaultFileRecord? fileRecord;
  final VaultFileKind? fileKind;
  final int byteSize;
  final int mtimeMs;
  final String createdAt;
}
