import 'dart:io';

/// Supported local Markdown file extensions for standalone opener mode and
/// Windows per-user Open With registration (single source of truth).
const List<String> kStandaloneMarkdownExtensions = <String>['.md', '.markdown'];

/// Explicit CLI flag that launches BLINK in standalone local-file Markdown
/// editor mode without touching the full workspace or single-instance lock.
const String kOpenMarkdownFlag = '--open-markdown';

/// Returns `true` when [rawPath] looks like a positional Markdown file path
/// ending with one of [kStandaloneMarkdownExtensions] (case-insensitive).
bool isStandaloneMarkdownFilePath(String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || trimmed.startsWith('-')) {
    return false;
  }
  final lower = trimmed.toLowerCase();
  for (final ext in kStandaloneMarkdownExtensions) {
    if (lower.endsWith(ext) && lower.length > ext.length) {
      final beforeExt = lower.codeUnitAt(lower.length - ext.length - 1);
      if (beforeExt != 0x2F /* '/' */ && beforeExt != 0x5C /* '\' */ ) {
        return true;
      }
    }
  }
  return false;
}

/// Desktop client startup mode determined by CLI flags.
enum LaunchMode { normal, background, quitForUpdate, standaloneMarkdown }

/// Parsed CLI flags and environment options for startup.
class LaunchOptions {
  const LaunchOptions({
    required this.mode,
    required this.quiet,
    this.unknownArgs = const <String>[],
    this.standaloneMarkdownMode = false,
    this.standaloneMarkdownPath,
  });

  final LaunchMode mode;
  final bool quiet;
  final List<String> unknownArgs;
  final bool standaloneMarkdownMode;
  final String? standaloneMarkdownPath;

  bool get isBackground => mode == LaunchMode.background;
  bool get isQuitForUpdate => mode == LaunchMode.quitForUpdate;
}

/// Parses command-line arguments and `BLINK_QUIET` without throwing on
/// unrecognized flags.
LaunchOptions parseLaunchOptions(
  List<String> args, {
  Map<String, String>? environment,
}) {
  var hasBackground = false;
  var hasQuitForUpdate = false;
  var hasOpenMarkdownFlag = false;
  String? explicitOpenMarkdownPath;
  String? positionalMarkdownPath;
  final unknown = <String>[];

  for (var i = 0; i < args.length; i++) {
    final arg = args[i].trim();
    if (arg.isEmpty) {
      continue;
    }
    if (arg == '--background') {
      hasBackground = true;
      continue;
    }
    if (arg == '--quit-for-update') {
      hasQuitForUpdate = true;
      continue;
    }
    if (arg == kOpenMarkdownFlag) {
      hasOpenMarkdownFlag = true;
      if (i + 1 < args.length) {
        final next = args[i + 1].trim();
        if (next.isNotEmpty && !next.startsWith('-')) {
          explicitOpenMarkdownPath ??= next;
          i++;
        }
      }
      continue;
    }
    if (arg.startsWith('$kOpenMarkdownFlag=')) {
      hasOpenMarkdownFlag = true;
      final value = arg.substring(kOpenMarkdownFlag.length + 1).trim();
      if (value.isNotEmpty) {
        explicitOpenMarkdownPath ??= value;
      }
      continue;
    }
    if (hasOpenMarkdownFlag &&
        explicitOpenMarkdownPath == null &&
        !arg.startsWith('-')) {
      explicitOpenMarkdownPath = arg;
      continue;
    }
    if (!arg.startsWith('-') &&
        positionalMarkdownPath == null &&
        isStandaloneMarkdownFilePath(arg)) {
      positionalMarkdownPath = arg;
      continue;
    }
    unknown.add(arg);
  }

  final env = environment ?? Platform.environment;
  final rawQuiet = _readQuietFlag(env);
  final quiet = rawQuiet == '1' || rawQuiet == 'true';

  if (hasQuitForUpdate) {
    if (positionalMarkdownPath != null) {
      unknown.add(positionalMarkdownPath);
    }
    return LaunchOptions(
      mode: LaunchMode.quitForUpdate,
      quiet: quiet,
      unknownArgs: List<String>.unmodifiable(unknown),
      standaloneMarkdownMode: false,
      standaloneMarkdownPath: null,
    );
  }

  if (hasOpenMarkdownFlag) {
    return LaunchOptions(
      mode: LaunchMode.standaloneMarkdown,
      quiet: quiet,
      unknownArgs: List<String>.unmodifiable(unknown),
      standaloneMarkdownMode: true,
      standaloneMarkdownPath:
          explicitOpenMarkdownPath ?? positionalMarkdownPath,
    );
  }

  if (hasBackground) {
    if (positionalMarkdownPath != null) {
      unknown.add(positionalMarkdownPath);
    }
    return LaunchOptions(
      mode: LaunchMode.background,
      quiet: quiet,
      unknownArgs: List<String>.unmodifiable(unknown),
      standaloneMarkdownMode: false,
      standaloneMarkdownPath: null,
    );
  }

  if (positionalMarkdownPath != null) {
    return LaunchOptions(
      mode: LaunchMode.standaloneMarkdown,
      quiet: quiet,
      unknownArgs: List<String>.unmodifiable(unknown),
      standaloneMarkdownMode: true,
      standaloneMarkdownPath: positionalMarkdownPath,
    );
  }

  return LaunchOptions(
    mode: LaunchMode.normal,
    quiet: quiet,
    unknownArgs: List<String>.unmodifiable(unknown),
    standaloneMarkdownMode: false,
    standaloneMarkdownPath: null,
  );
}

String _readQuietFlag(Map<String, String> env) {
  final exact = env['BLINK_QUIET'];
  if (exact != null) {
    return exact.trim().toLowerCase();
  }
  for (final entry in env.entries) {
    if (entry.key.toUpperCase() == 'BLINK_QUIET') {
      return entry.value.trim().toLowerCase();
    }
  }
  return '';
}
