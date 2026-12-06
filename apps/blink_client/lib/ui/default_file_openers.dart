import 'package:blink_core/blink_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/application/file_opener_registry.dart';
import 'package:blink_client/application/media_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/ui/audio_player_viewer.dart';
import 'package:blink_client/ui/file_info_viewer.dart';
import 'package:blink_client/ui/image_viewer.dart';
import 'package:blink_client/ui/markdown_editor.dart';
import 'package:blink_client/ui/video_player_viewer.dart';

/// Canonical IDs for the M5 `#74` built-in media player openers.
abstract final class MediaFileOpenerIds {
  static const String videoPlayer = 'video_player';
  static const String audioPlayer = 'audio_player';
}

/// Builds the full built-in [FileOpenerRegistry] wiring the 5 desktop openers
/// (`docs/design/file-vault.md` §11, `DEC-038` Plan D1):
/// 1. Markdown / plain text editor (`FileOpenerIds.markdownEditor`, priority 100)
/// 2. Read-only Image & safe SVG Viewer (`FileOpenerIds.imageViewer`, priority 90)
/// 3. Read-only Video Player (`MediaFileOpenerIds.videoPlayer`, priority 85)
/// 4. Read-only Audio Player (`MediaFileOpenerIds.audioPlayer`, priority 85)
/// 5. Read-only File Info / OS default fallback (`FileOpenerIds.fileInfo`, priority 0)
FileOpenerRegistry createDefaultFileOpenerRegistry({
  required BlinkWorkspaceController Function() workspaceProvider,
  BlinkMediaControllerFactory? mediaControllerFactory,
}) {
  final registry = FileOpenerRegistry.standard(
    markdownBuilder: (BuildContext context, FileOpenerContext openerContext) {
      final workspace = workspaceProvider();
      final tab = workspace.fileWorkspace.openTabs
          .where((t) => t.fileId == openerContext.file.fileId)
          .firstOrNull;
      final targetLineIndex =
          openerContext.targetLineIndex ?? tab?.pendingJumpLineIndex;
      final jumpRequestVersion = openerContext.targetLineIndex != null
          ? openerContext.jumpRequestVersion
          : (tab?.jumpRequestVersion ?? 0);
      return BlinkMarkdownEditor(
        key: ValueKey<String>('file_md_${openerContext.file.fileId}'),
        workspace: workspace,
        fileOpenerContext: openerContext,
        externalReloadVersion: tab?.externalReloadVersion ?? 0,
        externalReloadNotice: tab?.externalReloadNotice,
        onDismissExternalNotice: () => workspace.fileWorkspace
            .dismissTabExternalNotice(openerContext.file.fileId),
        targetLineIndex: targetLineIndex,
        jumpRequestVersion: jumpRequestVersion,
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

  registry
    ..register(
      CallbackFileOpener(
        id: MediaFileOpenerIds.videoPlayer,
        displayName: '视频播放器',
        icon: Icons.movie_outlined,
        priority: 85,
        isReadOnly: true,
        canOpenPredicate: (file) => file.kind == VaultFileKind.video,
        builder: (BuildContext context, FileOpenerContext openerContext) {
          return BlinkVideoPlayerViewer(
            key: ValueKey<String>('file_vid_${openerContext.file.fileId}'),
            openerContext: openerContext,
            mediaControllerFactory: mediaControllerFactory,
          );
        },
      ),
    )
    ..register(
      CallbackFileOpener(
        id: MediaFileOpenerIds.audioPlayer,
        displayName: '音频播放器',
        icon: Icons.audiotrack_rounded,
        priority: 85,
        isReadOnly: true,
        canOpenPredicate: (file) => file.kind == VaultFileKind.audio,
        builder: (BuildContext context, FileOpenerContext openerContext) {
          return BlinkAudioPlayerViewer(
            key: ValueKey<String>('file_aud_${openerContext.file.fileId}'),
            openerContext: openerContext,
            mediaControllerFactory: mediaControllerFactory,
          );
        },
      ),
    );

  return registry;
}

/// Installs the real built-in opener builders onto an existing [registry]
/// when it only holds placeholder builders, while preserving any custom
/// openers registered by tests or subsequent waves.
void ensureBuiltInFileOpenersRegistered({
  required FileOpenerRegistry registry,
  required BlinkWorkspaceController Function() workspaceProvider,
  BlinkMediaControllerFactory? mediaControllerFactory,
}) {
  final defaults = createDefaultFileOpenerRegistry(
    workspaceProvider: workspaceProvider,
    mediaControllerFactory: mediaControllerFactory,
  );
  for (final opener in defaults.allOpeners) {
    registry.register(opener);
  }
}
