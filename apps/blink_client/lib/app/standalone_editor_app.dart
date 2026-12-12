import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/standalone_editor_controller.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/ui/desktop_window_chrome.dart';
import 'package:blink_client/ui/standalone_editor_shell.dart';

/// Root Flutter application for BLINK's standalone local-file Markdown editor
/// (`#112`).
///
/// Shares [BlinkTheme] (`day` / `sepia` / `dark`) and [BlinkWindowChromeScope]
/// (`DEC-034`) with the main BLINK client while keeping process lifecycle,
/// settings, and file I/O strictly isolated from Vault/SQLite/sync/tray.
class StandaloneEditorApp extends StatelessWidget {
  const StandaloneEditorApp({
    required this.controller,
    this.themeMode = ThemeMode.system,
    super.key,
  });

  final StandaloneEditorController controller;
  final ThemeMode themeMode;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final pref = controller.surfaceMode;
        final lightTheme = pref == DesktopSurfacePreference.sepia
            ? BlinkTheme.sepia()
            : BlinkTheme.day();
        final resolvedThemeMode = switch (pref) {
          null => themeMode,
          DesktopSurfacePreference.day => ThemeMode.light,
          DesktopSurfacePreference.sepia => ThemeMode.light,
          DesktopSurfacePreference.dark => ThemeMode.dark,
        };

        final useChrome = controller.useImmersiveWindowChrome;
        final trailingInset = controller.showTrailingWindowCaptionButtons
            ? kBlinkWindowCaptionWidth
            : 0.0;
        final leadingInset = controller.usesLeadingSystemWindowControls
            ? kBlinkMacTrafficLightTopInset
            : 0.0;

        return MaterialApp(
          title: controller.windowTitle,
          debugShowCheckedModeBanner: false,
          theme: lightTheme,
          darkTheme: BlinkTheme.dark(),
          themeMode: resolvedThemeMode,
          home: BlinkWindowChromeScope(
            enabled: useChrome,
            trailingCaptionInset: trailingInset,
            leadingTrafficLightInset: leadingInset,
            onStartDrag: useChrome
                ? () => unawaited(controller.startWindowDrag())
                : null,
            onToggleMaximize: useChrome
                ? () => unawaited(controller.toggleMaximizeWindow())
                : null,
            onShowSystemMenu: useChrome
                ? (pos) => unawaited(controller.showWindowSystemMenu(pos))
                : null,
            onMaximizeButtonBoundsChanged: useChrome
                ? controller.updateMaximizeButtonBounds
                : null,
            child: StandaloneEditorShell(controller: controller),
          ),
        );
      },
    );
  }
}
