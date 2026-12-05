import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:tray_manager/tray_manager.dart' as tray;

import 'package:blink_client/platform/lifecycle.dart';

/// Native tray image handle abstraction for deterministic unit testing.
@visibleForTesting
abstract interface class TrayImageHandle {
  void dispose();
}

/// Native tray menu item handle abstraction for deterministic unit testing.
@visibleForTesting
abstract interface class TrayMenuItemHandle {
  tray.ListenerId addListener(
    FutureOr<void> Function(tray.MenuEvent event) callback,
  );

  void removeListener(tray.ListenerId listenerId);

  void dispose();
}

/// Native tray menu handle abstraction for deterministic unit testing.
///
/// Mirrors `nativeapi 0.6.2` (`tray_manager 0.9.0`): `Menu` only emits
/// open/close lifecycle events, never item clicks; click listeners must be
/// registered on individual [TrayMenuItemHandle] instances.
@visibleForTesting
abstract interface class TrayMenuHandle {
  void addItem(TrayMenuItemHandle item);

  void addSeparator();

  void dispose();
}

/// Native tray icon handle abstraction for deterministic unit testing.
@visibleForTesting
abstract interface class TrayIconHandle {
  void setIcon(TrayImageHandle? image);

  void setTooltip(String? tooltip);

  void setContextMenu(TrayMenuHandle? menu);

  void setContextMenuTrigger(tray.ContextMenuTrigger trigger);

  bool setVisible(bool visible);

  tray.ListenerId addListener(
    FutureOr<void> Function(tray.TrayIconEvent event) callback,
  );

  void removeListener(tray.ListenerId listenerId);

  void dispose();
}

/// Factory backend for [NativeDesktopTrayAdapter] so unit tests can exercise
/// the real adapter against a faithful `nativeapi` event model without showing
/// an OS tray icon.
@visibleForTesting
abstract interface class TrayBackend {
  bool get isDesktop;

  bool isSupported();

  TrayIconHandle? createTrayIcon();

  TrayImageHandle? loadAssetImage(String assetPath);

  TrayMenuHandle? createMenu();

  TrayMenuItemHandle? createMenuItem(String label, tray.MenuItemType type);
}

class _NativeTrayImageHandle implements TrayImageHandle {
  const _NativeTrayImageHandle(this.raw);

  final tray.Image raw;

  @override
  void dispose() => raw.dispose();
}

class _NativeTrayMenuItemHandle implements TrayMenuItemHandle {
  const _NativeTrayMenuItemHandle(this.raw);

  final tray.MenuItem raw;

  @override
  tray.ListenerId addListener(
    FutureOr<void> Function(tray.MenuEvent event) callback,
  ) => raw.addListener(callback);

  @override
  void removeListener(tray.ListenerId listenerId) {
    raw.removeListener(listenerId);
  }

  @override
  void dispose() => raw.dispose();
}

class _NativeTrayMenuHandle implements TrayMenuHandle {
  const _NativeTrayMenuHandle(this.raw);

  final tray.Menu raw;

  @override
  void addItem(TrayMenuItemHandle item) {
    raw.addItem((item as _NativeTrayMenuItemHandle).raw);
  }

  @override
  void addSeparator() => raw.addSeparator();

  @override
  void dispose() => raw.dispose();
}

class _NativeTrayIconHandle implements TrayIconHandle {
  const _NativeTrayIconHandle(this.raw);

  final tray.TrayIcon raw;

  @override
  void setIcon(TrayImageHandle? image) {
    raw.icon = image == null ? null : (image as _NativeTrayImageHandle).raw;
  }

  @override
  void setTooltip(String? tooltip) => raw.setTooltip(tooltip);

  @override
  void setContextMenu(TrayMenuHandle? menu) {
    raw.setContextMenu(
      menu == null ? null : (menu as _NativeTrayMenuHandle).raw,
    );
  }

  @override
  void setContextMenuTrigger(tray.ContextMenuTrigger trigger) {
    raw.setContextMenuTrigger(trigger);
  }

  @override
  bool setVisible(bool visible) => raw.setVisible(visible);

  @override
  tray.ListenerId addListener(
    FutureOr<void> Function(tray.TrayIconEvent event) callback,
  ) => raw.addListener(callback);

  @override
  void removeListener(tray.ListenerId listenerId) {
    raw.removeListener(listenerId);
  }

  @override
  void dispose() => raw.dispose();
}

class _NativeTrayBackend implements TrayBackend {
  const _NativeTrayBackend();

  @override
  bool get isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  @override
  bool isSupported() => tray.TrayManager.instance.isSupported();

  @override
  TrayIconHandle? createTrayIcon() {
    final icon = tray.TrayIcon.create();
    return icon == null ? null : _NativeTrayIconHandle(icon);
  }

  @override
  TrayImageHandle? loadAssetImage(String assetPath) {
    final image = tray.ImageAsset.fromAsset(assetPath);
    return image == null ? null : _NativeTrayImageHandle(image);
  }

  @override
  TrayMenuHandle? createMenu() {
    final menu = tray.Menu.create();
    return menu == null ? null : _NativeTrayMenuHandle(menu);
  }

  @override
  TrayMenuItemHandle? createMenuItem(String label, tray.MenuItemType type) {
    final item = tray.MenuItem.createWithLabelAndType(label, type);
    return item == null ? null : _NativeTrayMenuItemHandle(item);
  }
}

/// Native desktop system tray adapter backed by `tray_manager 0.9.0`.
///
/// Displays the channel-specific icon (`blink.ico` vs `blink-dev.ico`), handles
/// left-click open and right-click context menu ("打开" / "退出"), and supports
/// re-registration after Windows Explorer `TaskbarCreated` broadcasts.
class NativeDesktopTrayAdapter implements DesktopTrayAdapter {
  NativeDesktopTrayAdapter({
    @visibleForTesting TrayBackend? backend,
    @visibleForTesting void Function(VoidCallback callback)? scheduleAction,
  }) : _backend = backend ?? const _NativeTrayBackend(),
       _scheduleAction = scheduleAction ?? Timer.run;

  final TrayBackend _backend;
  final void Function(VoidCallback callback) _scheduleAction;

  TrayIconHandle? _trayIcon;
  TrayImageHandle? _iconImage;
  TrayMenuHandle? _menu;
  TrayMenuItemHandle? _openItem;
  TrayMenuItemHandle? _quitItem;
  tray.ListenerId? _trayListenerId;
  tray.ListenerId? _openItemListenerId;
  tray.ListenerId? _quitItemListenerId;
  int _generation = 0;

  String? _iconAssetPath;
  String? _tooltip;
  VoidCallback? _onOpen;
  VoidCallback? _onQuit;

  @override
  Future<bool> init({
    required String iconAssetPath,
    required String tooltip,
    required VoidCallback onOpen,
    required VoidCallback onQuit,
  }) async {
    _iconAssetPath = iconAssetPath;
    _tooltip = tooltip;
    _onOpen = onOpen;
    _onQuit = onQuit;
    return _createTrayIcon();
  }

  void _dispatchAction(int generation, VoidCallback? action) {
    if (action == null || generation != _generation) {
      return;
    }
    // Defer out of nativeapi's FFI event delivery callback so the native menu
    // finishes closing and `NativeCallbacks.deliverEvent` acknowledges delivery
    // before `onQuit` / `destroy()` disposes the clicked `MenuItem`.
    _scheduleAction(() {
      if (generation != _generation) {
        return;
      }
      action();
    });
  }

  Future<bool> _createTrayIcon() async {
    if (!_backend.isDesktop) {
      return false;
    }
    TrayIconHandle? icon;
    TrayImageHandle? image;
    TrayMenuHandle? menu;
    TrayMenuItemHandle? openItem;
    TrayMenuItemHandle? quitItem;
    tray.ListenerId? trayListenerId;
    tray.ListenerId? openItemListenerId;
    tray.ListenerId? quitItemListenerId;

    try {
      if (!_backend.isSupported()) {
        return false;
      }

      await destroy();
      final generation = _generation;

      icon = _backend.createTrayIcon();
      if (icon == null) {
        return false;
      }

      final assetPath = _iconAssetPath;
      if (assetPath != null && assetPath.isNotEmpty) {
        image = _backend.loadAssetImage(assetPath);
      }

      menu = _backend.createMenu();
      openItem = _backend.createMenuItem('打开', tray.MenuItemType.normal);
      quitItem = _backend.createMenuItem('退出', tray.MenuItemType.normal);

      if (menu == null || openItem == null || quitItem == null) {
        _cleanupHandles(
          icon: icon,
          openItem: openItem,
          quitItem: quitItem,
          menu: menu,
          image: image,
        );
        return false;
      }

      // In `tray_manager 0.9.0` (`nativeapi 0.6.2`), `Menu` only emits
      // `MenuOpenedEvent`/`MenuClosedEvent`; `MenuItemClickedEvent` is emitted
      // strictly on each `MenuItem` instance across Windows, macOS, and Linux.
      openItemListenerId = openItem.addListener((event) {
        if (event is tray.MenuItemClickedEvent) {
          _dispatchAction(generation, _onOpen);
        }
      });
      quitItemListenerId = quitItem.addListener((event) {
        if (event is tray.MenuItemClickedEvent) {
          _dispatchAction(generation, _onQuit);
        }
      });

      menu.addItem(openItem);
      menu.addSeparator();
      menu.addItem(quitItem);

      trayListenerId = icon.addListener((event) {
        switch (event) {
          case tray.TrayIconClickedEvent():
          case tray.TrayIconDoubleClickedEvent():
            _dispatchAction(generation, _onOpen);
          case tray.TrayIconRightClickedEvent():
            // Right-click menu is opened natively via ContextMenuTrigger.
            break;
        }
      });

      if (image != null) {
        icon.setIcon(image);
      }
      if (_tooltip != null) {
        icon.setTooltip(_tooltip);
      }
      icon.setContextMenu(menu);
      icon.setContextMenuTrigger(tray.ContextMenuTrigger.rightClicked);

      final shown = icon.setVisible(true);
      if (!shown) {
        _cleanupHandles(
          icon: icon,
          trayListenerId: trayListenerId,
          openItem: openItem,
          openItemListenerId: openItemListenerId,
          quitItem: quitItem,
          quitItemListenerId: quitItemListenerId,
          menu: menu,
          image: image,
        );
        return false;
      }

      _trayIcon = icon;
      _iconImage = image;
      _menu = menu;
      _openItem = openItem;
      _quitItem = quitItem;
      _trayListenerId = trayListenerId;
      _openItemListenerId = openItemListenerId;
      _quitItemListenerId = quitItemListenerId;
      return true;
    } catch (_) {
      _generation++;
      _cleanupHandles(
        icon: icon,
        trayListenerId: trayListenerId,
        openItem: openItem,
        openItemListenerId: openItemListenerId,
        quitItem: quitItem,
        quitItemListenerId: quitItemListenerId,
        menu: menu,
        image: image,
      );
      try {
        await destroy();
      } catch (_) {}
      return false;
    }
  }

  @override
  Future<void> recreate() async {
    if (!_backend.isDesktop || _onOpen == null || _onQuit == null) {
      return;
    }
    await _createTrayIcon();
  }

  @override
  Future<void> destroy() async {
    _generation++;

    final icon = _trayIcon;
    final trayListenerId = _trayListenerId;
    _trayIcon = null;
    _trayListenerId = null;

    final openItem = _openItem;
    final openItemListenerId = _openItemListenerId;
    _openItem = null;
    _openItemListenerId = null;

    final quitItem = _quitItem;
    final quitItemListenerId = _quitItemListenerId;
    _quitItem = null;
    _quitItemListenerId = null;

    final menu = _menu;
    _menu = null;

    final image = _iconImage;
    _iconImage = null;

    final error = _cleanupHandles(
      icon: icon,
      trayListenerId: trayListenerId,
      openItem: openItem,
      openItemListenerId: openItemListenerId,
      quitItem: quitItem,
      quitItemListenerId: quitItemListenerId,
      menu: menu,
      image: image,
    );
    if (error != null) {
      throw error;
    }
  }

  Object? _cleanupHandles({
    TrayIconHandle? icon,
    tray.ListenerId? trayListenerId,
    TrayMenuItemHandle? openItem,
    tray.ListenerId? openItemListenerId,
    TrayMenuItemHandle? quitItem,
    tray.ListenerId? quitItemListenerId,
    TrayMenuHandle? menu,
    TrayImageHandle? image,
  }) {
    Object? firstError;
    void run(void Function() step) {
      try {
        step();
      } catch (error) {
        firstError ??= error;
      }
    }

    if (icon != null && trayListenerId != null) {
      run(() => icon.removeListener(trayListenerId));
    }
    if (openItem != null && openItemListenerId != null) {
      run(() => openItem.removeListener(openItemListenerId));
    }
    if (quitItem != null && quitItemListenerId != null) {
      run(() => quitItem.removeListener(quitItemListenerId));
    }
    if (icon != null) {
      run(() => icon.setVisible(false));
      run(() => icon.setContextMenu(null));
      run(icon.dispose);
    }
    if (openItem != null) {
      run(openItem.dispose);
    }
    if (quitItem != null) {
      run(quitItem.dispose);
    }
    if (menu != null) {
      run(menu.dispose);
    }
    if (image != null) {
      run(image.dispose);
    }
    return firstError;
  }
}
