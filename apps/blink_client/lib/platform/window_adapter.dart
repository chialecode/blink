import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:ui' show Offset, PlatformDispatcher, Rect, Size;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:win32/win32.dart' as win32;
import 'package:window_manager/window_manager.dart' as wm;

import 'package:blink_client/application/standalone_runtime.dart';
import 'package:blink_client/platform/lifecycle.dart';

/// Extended desktop window adapter used by the standalone local-file Markdown
/// editor for saved/cascaded window bounds, dynamic title updates, and
/// focus-triggered external disk modification checks.
abstract interface class StandaloneWindowAdapter
    implements DesktopWindowChromeAdapter {
  Future<void> setTitle(String title);

  Future<void> applyBounds(Rect bounds, {bool maximize = false});

  Future<StandaloneWindowBounds?> captureWindowBounds();

  Stream<void> get focusChanges;

  List<Rect> getDisplayWorkAreas();

  Rect? getPrimaryWorkArea();
}

/// Native desktop window adapter backed by `window_manager 0.7.0`.
///
/// Configures an immersive borderless desktop frame (`TitleBarStyle.hidden`)
/// while preserving native Win32/DWM edge resizing, drop shadow, Windows 11
/// rounded corners, Aero Snap, Snap Layouts (`setMaximizeButtonBounds`), and
/// silent `--background` / `BLINK_QUIET=1` startup.
class NativeDesktopWindowAdapter implements StandaloneWindowAdapter {
  wm.Window? _window;
  wm.ListenerId? _listenerId;
  VoidCallback? _onCloseRequested;
  bool _allowClose = false;
  bool? _lastMaximized;
  Rect? _lastNormalBounds;
  final StreamController<bool> _maximizedController =
      StreamController<bool>.broadcast();
  final StreamController<void> _focusController =
      StreamController<void>.broadcast();

  bool get _isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  @override
  bool get supportsCustomWindowChrome => _isDesktop;

  @override
  bool get usesLeadingSystemWindowControls => !kIsWeb && Platform.isMacOS;

  @override
  Stream<bool> get maximizedChanges => _maximizedController.stream;

  @override
  Stream<void> get focusChanges => _focusController.stream;

  wm.Window? _resolveWindow() {
    if (!_isDesktop) {
      return null;
    }
    return _window ??= wm.WindowManager.instance.getCurrent();
  }

  void _emitMaximized(bool maximized) {
    if (_lastMaximized == maximized || _maximizedController.isClosed) {
      return;
    }
    _lastMaximized = maximized;
    _maximizedController.add(maximized);
  }

  void _recordNormalBoundsIfEligible(wm.Window window) {
    if (window.isMaximized || window.isMinimized || window.isFullScreen) {
      return;
    }
    final rect = window.bounds.toRect();
    if (rect.width > 0 && rect.height > 0) {
      _lastNormalBounds = rect;
    }
  }

  @override
  Future<void> configure({
    required String title,
    required double minWidth,
    required double minHeight,
    required VoidCallback onCloseRequested,
  }) async {
    _onCloseRequested = onCloseRequested;
    final window = _resolveWindow();
    if (window == null) {
      return;
    }

    window.title = title;
    window.minimumSize = Size(minWidth, minHeight).toNative();
    window.titleBarStyle = wm.TitleBarStyle.hidden;
    if (Platform.isMacOS) {
      window.isWindowControlButtonsVisible = true;
    }
    _lastMaximized = window.isMaximized;
    _recordNormalBoundsIfEligible(window);

    _listenerId ??= window.addListener((event) {
      switch (event) {
        case wm.WindowCloseRequestedEvent(:final request):
          if (_allowClose) {
            return;
          }
          request.cancel();
          _onCloseRequested?.call();
        case wm.WindowMaximizedEvent():
          _emitMaximized(true);
        case wm.WindowRestoredEvent():
          _emitMaximized(window.isMaximized);
          _recordNormalBoundsIfEligible(window);
        case wm.WindowResizedEvent():
        case wm.WindowMovedEvent():
          _emitMaximized(window.isMaximized);
          _recordNormalBoundsIfEligible(window);
        case wm.WindowFocusedEvent():
          if (!_focusController.isClosed) {
            _focusController.add(null);
          }
        default:
          break;
      }
    });
  }

  @override
  Future<void> setTitle(String title) async {
    final window = _resolveWindow();
    if (window == null) {
      return;
    }
    window.title = title;
  }

  @override
  Future<void> applyBounds(Rect bounds, {bool maximize = false}) async {
    final window = _resolveWindow();
    if (window == null) {
      return;
    }
    if (bounds.width > 0 && bounds.height > 0) {
      window.bounds = bounds.toNative();
      _lastNormalBounds = bounds;
    }
    if (maximize) {
      window.maximize();
      _emitMaximized(true);
    }
  }

  @override
  Future<void> showAndFocus() async {
    final window = _resolveWindow();
    if (window == null) {
      return;
    }
    window.isVisibleInTaskbar = true;
    if (window.isMinimized) {
      window.restore();
    }
    window.show();
    window.focus();
  }

  @override
  Future<void> hideToTray() async {
    final window = _resolveWindow();
    if (window == null) {
      return;
    }
    window.hide();
  }

  @override
  Future<void> minimizeToTaskbar() async {
    final window = _resolveWindow();
    if (window == null) {
      return;
    }
    window.isVisibleInTaskbar = true;
    window.minimize();
  }

  @override
  Future<void> startDragging() async {
    final window = _resolveWindow();
    if (window == null) {
      return;
    }
    window.startDragging();
  }

  @override
  Future<void> toggleMaximize() async {
    final window = _resolveWindow();
    if (window == null) {
      return;
    }
    if (window.isMaximized) {
      window.unmaximize();
      _emitMaximized(false);
    } else {
      _recordNormalBoundsIfEligible(window);
      window.maximize();
      _emitMaximized(true);
    }
  }

  @override
  Future<bool> isMaximized() async {
    final window = _resolveWindow();
    if (window == null) {
      return false;
    }
    final maximized = window.isMaximized;
    _lastMaximized = maximized;
    return maximized;
  }

  @override
  Future<void> showSystemMenu(Offset position) async {
    final window = _resolveWindow();
    if (window == null || !wm.Window.isSystemMenuSupported()) {
      return;
    }
    window.showSystemMenu(position.toNative());
  }

  @override
  void setMaximizeButtonBounds(Rect? bounds) {
    final window = _resolveWindow();
    if (window == null || !wm.Window.isMaximizeButtonBoundsSupported()) {
      return;
    }
    window.setMaximizeButtonBounds((bounds ?? Rect.zero).toNative());
  }

  @override
  Future<bool> isVisible() async {
    final window = _resolveWindow();
    if (window == null) {
      return false;
    }
    return window.isVisible && !window.isMinimized;
  }

  @override
  Future<WindowGeometrySnapshot?> captureGeometry() async {
    final window = _resolveWindow();
    if (window == null) {
      return null;
    }
    final sz = window.size;
    if (sz.width <= 0 || sz.height <= 0) {
      return null;
    }
    return WindowGeometrySnapshot(
      width: sz.width,
      height: sz.height,
      maximized: window.isMaximized,
    );
  }

  @override
  Future<StandaloneWindowBounds?> captureWindowBounds() async {
    final window = _resolveWindow();
    if (window == null) {
      return null;
    }
    if (window.isMinimized || window.isFullScreen) {
      final fallback = _lastNormalBounds;
      if (fallback == null) {
        return null;
      }
      return StandaloneWindowBounds(
        x: fallback.left,
        y: fallback.top,
        width: fallback.width,
        height: fallback.height,
        maximized: false,
      );
    }
    final maximized = window.isMaximized;
    final rect = maximized
        ? (_lastNormalBounds ?? window.bounds.toRect())
        : window.bounds.toRect();
    if (rect.width <= 0 || rect.height <= 0) {
      return null;
    }
    return StandaloneWindowBounds(
      x: rect.left,
      y: rect.top,
      width: rect.width,
      height: rect.height,
      maximized: maximized,
    );
  }

  @override
  Rect? getPrimaryWorkArea() {
    if (Platform.isWindows) {
      final dpr = _primaryDevicePixelRatio();
      final rectPtr = calloc<win32.RECT>();
      try {
        final res = win32.SystemParametersInfo(
          win32.SPI_GETWORKAREA,
          0,
          rectPtr,
          const win32.SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
        );
        if (res.value) {
          final left = rectPtr.ref.left / dpr;
          final top = rectPtr.ref.top / dpr;
          final right = rectPtr.ref.right / dpr;
          final bottom = rectPtr.ref.bottom / dpr;
          if (right > left && bottom > top) {
            return Rect.fromLTRB(left, top, right, bottom);
          }
        }
      } catch (_) {
        // Fall back to PlatformDispatcher display size below.
      } finally {
        calloc.free(rectPtr);
      }
    }
    final displays = PlatformDispatcher.instance.displays;
    if (displays.isNotEmpty) {
      final first = displays.first;
      final dpr = first.devicePixelRatio > 0 ? first.devicePixelRatio : 1.0;
      return Rect.fromLTWH(
        0,
        0,
        first.size.width / dpr,
        first.size.height / dpr,
      );
    }
    return null;
  }

  @override
  List<Rect> getDisplayWorkAreas() {
    final areas = <Rect>[];
    final primary = getPrimaryWorkArea();
    if (primary != null) {
      areas.add(primary);
    }
    if (Platform.isWindows) {
      try {
        final dpr = _primaryDevicePixelRatio();
        final vx = win32.GetSystemMetrics(win32.SM_XVIRTUALSCREEN) / dpr;
        final vy = win32.GetSystemMetrics(win32.SM_YVIRTUALSCREEN) / dpr;
        final vw = win32.GetSystemMetrics(win32.SM_CXVIRTUALSCREEN) / dpr;
        final vh = win32.GetSystemMetrics(win32.SM_CYVIRTUALSCREEN) / dpr;
        if (vw > 0 && vh > 0) {
          final virtualRect = Rect.fromLTWH(vx, vy, vw, vh);
          if (primary == null || virtualRect != primary) {
            areas.add(virtualRect);
          }
        }
      } catch (_) {
        // Primary work area already collected.
      }
    }
    return areas;
  }

  double _primaryDevicePixelRatio() {
    final displays = PlatformDispatcher.instance.displays;
    if (displays.isNotEmpty && displays.first.devicePixelRatio > 0) {
      return displays.first.devicePixelRatio;
    }
    return 1.0;
  }

  @override
  Future<void> destroy() async {
    _allowClose = true;
    final window = _window;
    final listenerId = _listenerId;
    if (window != null) {
      if (wm.Window.isMaximizeButtonBoundsSupported()) {
        window.setMaximizeButtonBounds(Rect.zero.toNative());
      }
      if (listenerId != null) {
        window.removeListener(listenerId);
      }
    }
    _listenerId = null;
    window?.close();
    _window = null;
    if (!_maximizedController.isClosed) {
      await _maximizedController.close();
    }
    if (!_focusController.isClosed) {
      await _focusController.close();
    }
  }
}
