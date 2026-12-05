import 'package:material_ui/material_ui.dart';

import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/file_info_viewer.dart';
import 'package:blink_client/ui/image_viewer.dart';
import 'package:blink_client/ui/markdown_editor.dart';

/// Builds the standard M5 Wave 2 [FileOpenerRegistry] wiring the 3 built-in
/// desktop viewers/editors (`docs/design/file-vault.md` §11):
/// 1. Markdown / plain text editor (`FileOpenerIds.markdownEditor`, priority 100)
/// 2. Read-only Image Viewer (`FileOpenerIds.imageViewer`, priority 90)
/// 3. Read-only File Info / OS default fallback (`FileOpenerIds.fileInfo`, priority 0)
FileOpenerRegistry createDefaultFileOpenerRegistry({
  required BlinkWorkspaceController Function() workspaceProvider,
}) {
  return FileOpenerRegistry.standard(
    markdownBuilder: (BuildContext context, FileOpenerContext openerContext) {
      final workspace = workspaceProvider();
      final tab = workspace.fileWorkspace.openTabs
          .where((t) => t.fileId == openerContext.file.fileId)
          .firstOrNull;
      return BlinkMarkdownEditor(
        key: ValueKey<String>('file_md_${openerContext.file.fileId}'),
        workspace: workspace,
        fileOpenerContext: openerContext,
        externalReloadVersion: tab?.externalReloadVersion ?? 0,
        externalReloadNotice: tab?.externalReloadNotice,
        onDismissExternalNotice: () => workspace.fileWorkspace
            .dismissTabExternalNotice(openerContext.file.fileId),
      );
    },
    imageBuilder: (BuildContext context, FileOpenerContext openerContext) {
      return BlinkImageViewer(
        key: ValueKey<String>('file_img_${openerContext.file.fileId}'),
        openerContext: openerContext,
      );
    },
    fileInfoBuilder: (BuildContext context, FileOpenerContext openerContext) {
      return BlinkFileInfoViewer(
        key: ValueKey<String>('file_info_${openerContext.file.fileId}'),
        openerContext: openerContext,
      );
    },
  );
}

/// Installs the real built-in opener builders onto an existing [registry]
/// when it only holds placeholder builders, while preserving any custom
/// openers registered by tests or subsequent waves (`#74` video/audio/SVG).
void ensureBuiltInFileOpenersRegistered({
  required FileOpenerRegistry registry,
  required BlinkWorkspaceController Function() workspaceProvider,
}) {
  final defaults = createDefaultFileOpenerRegistry(
    workspaceProvider: workspaceProvider,
  );
  for (final opener in defaults.allOpeners) {
    registry.register(opener);
  }
}
