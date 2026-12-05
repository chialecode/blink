/// Zero-dependency pure-Dart path helpers for `apps/blink_client`
/// (avoids adding a direct `package:path` dependency to `pubspec.yaml`).
library;

import 'dart:io';

/// Returns the final non-empty segment of a POSIX (`/`-separated) or OS path.
String pathBasename(String rawPath) {
  final normalized = rawPath.replaceAll(r'\', '/');
  var end = normalized.length;
  while (end > 1 && normalized.codeUnitAt(end - 1) == 0x2F /* '/' */ ) {
    end--;
  }
  final trimmed = normalized.substring(0, end);
  final slash = trimmed.lastIndexOf('/');
  return slash < 0 ? trimmed : trimmed.substring(slash + 1);
}

/// Returns the extension including the leading dot (e.g. `.png`), or `''`.
String pathExtension(String rawPath) {
  final base = pathBasename(rawPath);
  final dot = base.lastIndexOf('.');
  if (dot <= 0 || dot == base.length - 1) {
    return '';
  }
  return base.substring(dot);
}

/// Joins [parent] and [child] using [Platform.pathSeparator].
String pathJoin(String parent, String child) {
  if (parent.isEmpty) {
    return child;
  }
  final sep = Platform.pathSeparator;
  final cleanParent = parent.endsWith('/') || parent.endsWith(r'\')
      ? parent.substring(0, parent.length - 1)
      : parent;
  return '$cleanParent$sep$child';
}
