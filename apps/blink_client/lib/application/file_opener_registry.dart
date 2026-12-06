import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/platform/os_shell_launcher.dart';

/// Canonical IDs for built-in [FileOpener] implementations
/// (`docs/design/file-vault.md` §11).
abstract final class FileOpenerIds {
  static const String markdownEditor = 'markdown_editor';
  static const String imageViewer = 'image_viewer';
  static const String fileInfo = 'file_info';
}

/// Callback signature for building a [FileOpener] view widget.
typedef FileOpenerViewBuilder = Widget Function(
  BuildContext context,
  FileOpenerContext openerContext,
);

/// Runtime context handed to [FileOpener.buildView] when rendering a file tab.
///
/// Binary openers MUST treat [diskFile] as strictly read-only (`INV-01`).
@immutable
class FileOpenerContext {
  const FileOpenerContext({
    required this.file,
    required this.diskFile,
    required this.vault,
    required this.isPrivate,
    required this.availableOpeners,
    required this.activeOpenerId,
    required this.shellLauncher,
    required this.siblingFiles,
    required this.onSwitchOpener,
    required this.onOpenFile,
    required this.onRevealInTree,
    required this.onRevealInSystemExplorer,
    required this.onOpenWithDefaultApp,
    required this.onCopyPath,
    required this.onMoveToTrash,
    required this.onNotifyBanner,
    this.onCopyImageFile,
    this.onOpenHistory,
    this.targetLineIndex,
    this.jumpRequestVersion = 0,
  });

  final VaultFileRecord file;
  final File diskFile;
  final FileVault vault;
  final bool isPrivate;

  /// All registered openers capable of opening [file], ordered by priority.
  final List<FileOpener> availableOpeners;

  /// Currently selected opener ID for this tab.
  final String activeOpenerId;

  /// Injectable OS shell launcher (quiet stub in tests).
  final OsShellLauncher shellLauncher;

  /// Sibling files in the same folder (used e.g. by Image Viewer `←`/`→`).
  final List<VaultFileRecord> siblingFiles;

  final ValueChanged<String> onSwitchOpener;
  final ValueChanged<String> onOpenFile;
  final ValueChanged<String> onRevealInTree;
  final Future<void> Function(String osRelPath) onRevealInSystemExplorer;
  final Future<void> Function(String osRelPath) onOpenWithDefaultApp;
  final Future<void> Function(String osRelPath) onCopyPath;
  final Future<void> Function(String osRelPath) onMoveToTrash;
  final void Function(String message, {bool isError}) onNotifyBanner;
  final Future<void> Function(String osRelPath)? onCopyImageFile;

  /// Extension hook reserved for `#75` file version history panel.
  final ValueChanged<VaultFileRecord>? onOpenHistory;

  /// Optional 0-based Markdown line index to jump and scroll to.
  final int? targetLineIndex;

  /// Monotonic counter bumped per explicit jump request so re-jumping on an
  /// already-open editor triggers reliably.
  final int jumpRequestVersion;
}

/// Extensible file-viewer / editor contract (`docs/design/file-vault.md` §11).
///
/// Built-in openers for M5 Wave 2 (`#73`):
/// - Markdown editor (`priority: 100`, editable)
/// - Image viewer (`priority: 90`, read-only `INV-01`)
/// - File info / system default fallback (`priority: 0`, read-only `INV-01`)
///
/// Later waves (`#74` video/audio/SVG, M6 EPUB/PDF) register additional openers
/// without changing the tab workbench.
abstract interface class FileOpener {
  String get id;

  String get displayName;

  IconData get icon;

  /// Higher priority wins as default opener when multiple match [canOpen].
  int get priority;

  /// `true` for all binary and metadata viewers (`INV-01`).
  bool get isReadOnly;

  bool canOpen(VaultFileRecord file);

  Widget buildView(BuildContext context, FileOpenerContext openerContext);
}

/// Concrete [FileOpener] backed by predicate & builder callbacks.
class CallbackFileOpener implements FileOpener {
  const CallbackFileOpener({
    required this.id,
    required this.displayName,
    required this.icon,
    required this.priority,
    required this.isReadOnly,
    required this.canOpenPredicate,
    required this.builder,
  });

  @override
  final String id;

  @override
  final String displayName;

  @override
  final IconData icon;

  @override
  final int priority;

  @override
  final bool isReadOnly;

  final bool Function(VaultFileRecord file) canOpenPredicate;
  final FileOpenerViewBuilder builder;

  @override
  bool canOpen(VaultFileRecord file) => canOpenPredicate(file);

  @override
  Widget buildView(BuildContext context, FileOpenerContext openerContext) =>
      builder(context, openerContext);
}

/// Central registry resolving available and default [FileOpener]s for any
/// [VaultFileRecord].
class FileOpenerRegistry {
  FileOpenerRegistry({
    Iterable<FileOpener> initialOpeners = const <FileOpener>[],
  }) {
    for (final opener in initialOpeners) {
      register(opener);
    }
  }

  final Map<String, FileOpener> _openers = <String, FileOpener>{};

  /// Registers or replaces an opener by its stable [FileOpener.id].
  void register(FileOpener opener) {
    _openers[opener.id] = opener;
  }

  /// Removes a registered opener by [id].
  bool unregister(String id) => _openers.remove(id) != null;

  /// All registered openers sorted by descending priority, then [id].
  List<FileOpener> get allOpeners {
    final list = _openers.values.toList(growable: false)
      ..sort((a, b) {
        final cmp = b.priority.compareTo(a.priority);
        return cmp != 0 ? cmp : a.id.compareTo(b.id);
      });
    return List<FileOpener>.unmodifiable(list);
  }

  /// Looks up a registered opener by [id], or `null` if absent.
  FileOpener? byId(String id) => _openers[id];

  /// Lists every registered opener capable of opening [file], sorted by
  /// descending priority.
  List<FileOpener> openersFor(VaultFileRecord file) {
    final matching =
        _openers.values
            .where((opener) => opener.canOpen(file))
            .toList(growable: false)
          ..sort((a, b) {
            final cmp = b.priority.compareTo(a.priority);
            return cmp != 0 ? cmp : a.id.compareTo(b.id);
          });
    return List<FileOpener>.unmodifiable(matching);
  }

  /// Resolves the preferred opener for [file] (honoring [preferredId] when
  /// still valid and capable of opening [file], else highest-priority match).
  FileOpener resolveOpener(VaultFileRecord file, {String? preferredId}) {
    if (preferredId != null) {
      final chosen = _openers[preferredId];
      if (chosen != null && chosen.canOpen(file)) {
        return chosen;
      }
    }
    final candidates = openersFor(file);
    if (candidates.isEmpty) {
      throw StateError(
        'No FileOpener registered for ${file.relPath} (${file.kind.wireValue})',
      );
    }
    return candidates.first;
  }

  /// Builds a registry containing the 3 standard M5 Wave 2 openers:
  /// 1. Markdown editor (`.md`, `.markdown`, `.txt`)
  /// 2. Image viewer (`VaultFileKind.image`, strictly read-only)
  /// 3. File info / OS default program fallback (all files, strictly read-only)
  static FileOpenerRegistry standard({
    required FileOpenerViewBuilder markdownBuilder,
    required FileOpenerViewBuilder imageBuilder,
    required FileOpenerViewBuilder fileInfoBuilder,
  }) {
    return FileOpenerRegistry(
      initialOpeners: <FileOpener>[
        CallbackFileOpener(
          id: FileOpenerIds.markdownEditor,
          displayName: 'Markdown 编辑器',
          icon: Icons.edit_note_rounded,
          priority: 100,
          isReadOnly: false,
          canOpenPredicate: (file) =>
              file.kind == VaultFileKind.markdown ||
              file.kind == VaultFileKind.text,
          builder: markdownBuilder,
        ),
        CallbackFileOpener(
          id: FileOpenerIds.imageViewer,
          displayName: '图片查看器',
          icon: Icons.image_outlined,
          priority: 90,
          isReadOnly: true,
          canOpenPredicate: (file) => file.kind == VaultFileKind.image,
          builder: imageBuilder,
        ),
        CallbackFileOpener(
          id: FileOpenerIds.fileInfo,
          displayName: '文件信息',
          icon: Icons.info_outline_rounded,
          priority: 0,
          isReadOnly: true,
          canOpenPredicate: (_) => true,
          builder: fileInfoBuilder,
        ),
      ],
    );
  }
}
