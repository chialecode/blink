import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:win32/win32.dart';

/// Outcome of an OS shell integration action (`openWithDefaultApp`,
/// `revealInFileManager`, `openDirectory`, or `copyImageFile`).
@immutable
class OsShellResult {
  const OsShellResult.ok({this.copiedAsPathFallback = false})
    : ok = true,
      errorMessage = null;

  const OsShellResult.error(String message)
    : ok = false,
      errorMessage = message,
      copiedAsPathFallback = false;

  final bool ok;
  final String? errorMessage;

  /// `true` when [OsShellLauncher.copyImageFile] fell back to copying the
  /// file path text because native file/image clipboard is unavailable on the
  /// current platform (`INV-11` honest feedback).
  final bool copiedAsPathFallback;
}

/// Injectable OS shell launcher for opening files with the system default
/// program, revealing items in the system file manager, opening directories,
/// and copying image files to clipboard (`INV-01`, `INV-02`, `INV-11`).
///
/// Automated tests and `BLINK_QUIET=1` runs MUST use [NoopOsShellLauncher] or
/// [RecordingOsShellLauncher] so no external OS process or dialog is ever
/// spawned.
abstract interface class OsShellLauncher {
  /// Launches [filePath] with the operating system's default application.
  Future<OsShellResult> openWithDefaultApp(String filePath);

  /// Opens the system file manager and highlights/selects [targetPath].
  Future<OsShellResult> revealInFileManager(String targetPath);

  /// Opens [directoryPath] in the system file manager.
  Future<OsShellResult> openDirectory(String directoryPath);

  /// Copies an image file at [filePath] (or falls back cleanly) to the system
  /// clipboard without mutating the source file (`INV-01`).
  Future<OsShellResult> copyImageFile(String filePath);
}

/// Returns the platform-appropriate [OsShellLauncher].
///
/// When `BLINK_QUIET=1` is set (automated tests/rehearsals) or [quietOverride]
/// is `true`, returns [NoopOsShellLauncher].
OsShellLauncher createDefaultOsShellLauncher({
  bool? quietOverride,
  bool? isWindowsOverride,
  bool? isMacOsOverride,
  bool? isLinuxOverride,
}) {
  final isQuiet =
      quietOverride ?? (Platform.environment['BLINK_QUIET']?.trim() == '1');
  if (isQuiet) {
    return const NoopOsShellLauncher();
  }
  final isWindows = isWindowsOverride ?? Platform.isWindows;
  if (isWindows) {
    return const Win32OsShellLauncher();
  }
  final isMacOs = isMacOsOverride ?? Platform.isMacOS;
  if (isMacOs) {
    return const PosixOsShellLauncher(isMacOs: true);
  }
  final isLinux = isLinuxOverride ?? Platform.isLinux;
  if (isLinux) {
    return const PosixOsShellLauncher(isMacOs: false);
  }
  return const NoopOsShellLauncher();
}

/// Quiet no-op launcher used in automated tests, `BLINK_QUIET=1` runs, and
/// platforms without desktop shell integration.
class NoopOsShellLauncher implements OsShellLauncher {
  const NoopOsShellLauncher();

  @override
  Future<OsShellResult> openWithDefaultApp(String filePath) async =>
      const OsShellResult.ok();

  @override
  Future<OsShellResult> revealInFileManager(String targetPath) async =>
      const OsShellResult.ok();

  @override
  Future<OsShellResult> openDirectory(String directoryPath) async =>
      const OsShellResult.ok();

  @override
  Future<OsShellResult> copyImageFile(String filePath) async =>
      const OsShellResult.ok();
}

/// Recording launcher stub for quiet unit and widget tests.
class RecordingOsShellLauncher implements OsShellLauncher {
  RecordingOsShellLauncher({
    this.nextFailureMessage,
    this.copyImageAsPathFallback = false,
  });

  String? nextFailureMessage;
  bool copyImageAsPathFallback;
  final List<String> openedFiles = <String>[];
  final List<String> revealedPaths = <String>[];
  final List<String> openedDirectories = <String>[];
  final List<String> copiedImageFiles = <String>[];

  OsShellResult _result() {
    final err = nextFailureMessage;
    if (err != null) {
      return OsShellResult.error(err);
    }
    return const OsShellResult.ok();
  }

  @override
  Future<OsShellResult> openWithDefaultApp(String filePath) async {
    openedFiles.add(filePath);
    return _result();
  }

  @override
  Future<OsShellResult> revealInFileManager(String targetPath) async {
    revealedPaths.add(targetPath);
    return _result();
  }

  @override
  Future<OsShellResult> openDirectory(String directoryPath) async {
    openedDirectories.add(directoryPath);
    return _result();
  }

  @override
  Future<OsShellResult> copyImageFile(String filePath) async {
    copiedImageFiles.add(filePath);
    final err = nextFailureMessage;
    if (err != null) {
      return OsShellResult.error(err);
    }
    return OsShellResult.ok(copiedAsPathFallback: copyImageAsPathFallback);
  }
}

/// Native Windows shell launcher backed directly by `win32 6.4.0`
/// `ShellExecuteW` (zero extra native plugins).
class Win32OsShellLauncher implements OsShellLauncher {
  const Win32OsShellLauncher();

  @override
  Future<OsShellResult> openWithDefaultApp(String filePath) async {
    final target = File(filePath);
    if (!target.existsSync()) {
      return OsShellResult.error('文件不存在：$filePath');
    }
    return _shellExecute(operation: 'open', file: target.absolute.path);
  }

  @override
  Future<OsShellResult> revealInFileManager(String targetPath) async {
    final normalized = _normalizeWindowsPath(targetPath);
    final type = FileSystemEntity.typeSync(normalized, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return OsShellResult.error('路径不存在：$targetPath');
    }
    return _shellExecute(
      operation: 'open',
      file: 'explorer.exe',
      parameters: '/select,"$normalized"',
    );
  }

  @override
  Future<OsShellResult> openDirectory(String directoryPath) async {
    final dir = Directory(directoryPath);
    if (!dir.existsSync()) {
      return OsShellResult.error('目录不存在：$directoryPath');
    }
    return _shellExecute(
      operation: 'open',
      file: _normalizeWindowsPath(dir.absolute.path),
    );
  }

  @override
  Future<OsShellResult> copyImageFile(String filePath) async {
    final target = File(filePath);
    if (!target.existsSync()) {
      return OsShellResult.error('图片文件不存在：$filePath');
    }
    final normalizedPath = _normalizeWindowsPath(target.absolute.path);
    if (Platform.isWindows &&
        _tryCopyFileDropToWindowsClipboard(normalizedPath)) {
      return const OsShellResult.ok();
    }
    try {
      await Clipboard.setData(ClipboardData(text: normalizedPath));
      return const OsShellResult.ok(copiedAsPathFallback: true);
    } catch (error) {
      return OsShellResult.error('复制失败：$error');
    }
  }

  /// Places [absoluteWindowsPath] onto the Windows clipboard as `CF_HDROP`
  /// (`DROPFILES` + double-null-terminated UTF-16 path) so Explorer and image
  /// editors receive the actual file rather than plain path text (`INV-01`).
  static bool _tryCopyFileDropToWindowsClipboard(String absoluteWindowsPath) {
    final utf16Units = absoluteWindowsPath.codeUnits;
    final headerBytes = sizeOf<DROPFILES>();
    final payloadBytes = (utf16Units.length + 2) * sizeOf<Uint16>();
    final totalBytes = headerBytes + payloadBytes;

    final alloc = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, totalBytes);
    final hGlobal = alloc.value;
    if (hGlobal == nullptr) {
      return false;
    }

    final locked = GlobalLock(hGlobal);
    final ptr = locked.value;
    if (ptr == nullptr) {
      GlobalFree(hGlobal);
      return false;
    }
    try {
      final dropFiles = ptr.cast<DROPFILES>();
      dropFiles.ref.pFiles = headerBytes;
      dropFiles.ref.fWide = true;
      final pathPtr = (ptr.cast<Uint8>() + headerBytes).cast<Uint16>();
      for (var i = 0; i < utf16Units.length; i++) {
        pathPtr[i] = utf16Units[i];
      }
      pathPtr[utf16Units.length] = 0;
      pathPtr[utf16Units.length + 1] = 0;
    } finally {
      GlobalUnlock(hGlobal);
    }

    final opened = OpenClipboard(null);
    if (!opened.value) {
      GlobalFree(hGlobal);
      return false;
    }
    try {
      EmptyClipboard();
      final setRes = SetClipboardData(CF_HDROP, HANDLE(hGlobal));
      if (setRes.value == nullptr) {
        GlobalFree(hGlobal);
        return false;
      }
      // Ownership of hGlobal now belongs to the Windows clipboard.
      return true;
    } finally {
      CloseClipboard();
    }
  }

  static OsShellResult _shellExecute({
    required String operation,
    required String file,
    String? parameters,
  }) {
    if (!Platform.isWindows) {
      return const OsShellResult.error('当前运行环境不是 Windows');
    }
    return using((arena) {
      final opPtr = PCWSTR(operation.toNativeUtf16(allocator: arena));
      final filePtr = PCWSTR(file.toNativeUtf16(allocator: arena));
      final paramsPtr = parameters == null
          ? null
          : PCWSTR(parameters.toNativeUtf16(allocator: arena));
      final hinst = ShellExecute(
        null,
        opPtr,
        filePtr,
        paramsPtr,
        null,
        SW_SHOWNORMAL,
      );
      final code = hinst.address;
      if (code > 32) {
        return const OsShellResult.ok();
      }
      return OsShellResult.error(_describeShellExecuteError(code));
    });
  }

  static String _normalizeWindowsPath(String rawPath) {
    final abs = Directory(rawPath).absolute.path;
    return abs.replaceAll('/', r'\');
  }

  static String _describeShellExecuteError(int code) {
    switch (code) {
      case 2:
        return '找不到目标文件（错误码 2）';
      case 3:
        return '找不到目标路径（错误码 3）';
      case 5:
        return '系统拒绝访问该路径（错误码 5）';
      case 31:
        return '系统尚未为该文件类型配置默认打开程序（错误码 31）';
      default:
        return '无法调用系统默认程序打开（错误码 $code）';
    }
  }
}

/// POSIX (`macOS` `open` / `Linux` `xdg-open`) shell launcher.
class PosixOsShellLauncher implements OsShellLauncher {
  const PosixOsShellLauncher({required this.isMacOs});

  final bool isMacOs;

  @override
  Future<OsShellResult> openWithDefaultApp(String filePath) async {
    if (!File(filePath).existsSync()) {
      return OsShellResult.error('文件不存在：$filePath');
    }
    return _spawn(isMacOs ? 'open' : 'xdg-open', <String>[filePath]);
  }

  @override
  Future<OsShellResult> revealInFileManager(String targetPath) async {
    final type = FileSystemEntity.typeSync(targetPath, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return OsShellResult.error('路径不存在：$targetPath');
    }
    if (isMacOs) {
      return _spawn('open', <String>['-R', targetPath]);
    }
    final dirPath = type == FileSystemEntityType.directory
        ? targetPath
        : File(targetPath).parent.path;
    return _spawn('xdg-open', <String>[dirPath]);
  }

  @override
  Future<OsShellResult> openDirectory(String directoryPath) async {
    if (!Directory(directoryPath).existsSync()) {
      return OsShellResult.error('目录不存在：$directoryPath');
    }
    return _spawn(isMacOs ? 'open' : 'xdg-open', <String>[directoryPath]);
  }

  @override
  Future<OsShellResult> copyImageFile(String filePath) async {
    if (!File(filePath).existsSync()) {
      return OsShellResult.error('图片文件不存在：$filePath');
    }
    try {
      await Clipboard.setData(
        ClipboardData(text: File(filePath).absolute.path),
      );
      return const OsShellResult.ok(copiedAsPathFallback: true);
    } catch (error) {
      return OsShellResult.error('复制失败：$error');
    }
  }

  static Future<OsShellResult> _spawn(
    String executable,
    List<String> args,
  ) async {
    try {
      final result = await Process.run(executable, args);
      if (result.exitCode == 0) {
        return const OsShellResult.ok();
      }
      final err = (result.stderr as String? ?? '').trim();
      return OsShellResult.error(
        err.isEmpty ? '系统程序返回非零退出码 ${result.exitCode}' : err,
      );
    } catch (error) {
      return OsShellResult.error('无法调用 $executable：$error');
    }
  }
}
