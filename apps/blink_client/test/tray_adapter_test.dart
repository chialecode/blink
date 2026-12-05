import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tray_manager/tray_manager.dart' as tray;
import 'package:win32/win32.dart';

import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/platform/tray.dart';

class _FakeTrayImageHandle implements TrayImageHandle {
  _FakeTrayImageHandle(this.assetPath);

  final String assetPath;
  bool disposed = false;

  @override
  void dispose() {
    disposed = true;
  }
}

class _FakeTrayMenuItemHandle implements TrayMenuItemHandle {
  _FakeTrayMenuItemHandle({
    required this.id,
    required this.label,
    required this.type,
  });

  final int id;
  final String label;
  final tray.MenuItemType type;
  final Map<tray.ListenerId, FutureOr<void> Function(tray.MenuEvent)>
  _listeners = <tray.ListenerId, FutureOr<void> Function(tray.MenuEvent)>{};
  int _nextListenerId = 1;
  bool disposed = false;
  bool emittingEvent = false;
  bool disposedDuringEmit = false;

  int get activeListenerCount => _listeners.length;

  @override
  tray.ListenerId addListener(
    FutureOr<void> Function(tray.MenuEvent event) callback,
  ) {
    final listenerId = _nextListenerId++;
    _listeners[listenerId] = callback;
    return listenerId;
  }

  @override
  void removeListener(tray.ListenerId listenerId) {
    _listeners.remove(listenerId);
  }

  void emit(tray.MenuEvent event) {
    emittingEvent = true;
    try {
      for (final listener in List.of(_listeners.values)) {
        listener(event);
      }
    } finally {
      emittingEvent = false;
    }
  }

  void simulateClick() {
    emit(tray.MenuItemClickedEvent(itemId: id));
  }

  @override
  void dispose() {
    if (emittingEvent) {
      disposedDuringEmit = true;
    }
    disposed = true;
  }
}

class _FakeTrayMenuHandle implements TrayMenuHandle {
  final List<Object> entries = <Object>[];
  bool disposed = false;

  @override
  void addItem(TrayMenuItemHandle item) {
    entries.add(item);
  }

  @override
  void addSeparator() {
    entries.add('separator');
  }

  @override
  void dispose() {
    disposed = true;
  }
}

class _FakeTrayIconHandle implements TrayIconHandle {
  _FakeTrayIconHandle({required this.id, this.showSucceeds = true});

  final int id;
  final bool showSucceeds;
  final Map<tray.ListenerId, FutureOr<void> Function(tray.TrayIconEvent)>
  _listeners = <tray.ListenerId, FutureOr<void> Function(tray.TrayIconEvent)>{};
  int _nextListenerId = 1;

  TrayImageHandle? icon;
  String? tooltip;
  TrayMenuHandle? contextMenu;
  tray.ContextMenuTrigger? contextMenuTrigger;
  bool visible = false;
  bool disposed = false;
  final List<bool> visibilityHistory = <bool>[];
  final List<TrayMenuHandle?> contextMenuHistory = <TrayMenuHandle?>[];

  int get activeListenerCount => _listeners.length;

  @override
  void setIcon(TrayImageHandle? image) {
    icon = image;
  }

  @override
  void setTooltip(String? tooltip) {
    this.tooltip = tooltip;
  }

  @override
  void setContextMenu(TrayMenuHandle? menu) {
    contextMenu = menu;
    contextMenuHistory.add(menu);
  }

  @override
  void setContextMenuTrigger(tray.ContextMenuTrigger trigger) {
    contextMenuTrigger = trigger;
  }

  @override
  bool setVisible(bool visible) {
    visibilityHistory.add(visible);
    if (visible && !showSucceeds) {
      return false;
    }
    this.visible = visible;
    return true;
  }

  @override
  tray.ListenerId addListener(
    FutureOr<void> Function(tray.TrayIconEvent event) callback,
  ) {
    final listenerId = _nextListenerId++;
    _listeners[listenerId] = callback;
    return listenerId;
  }

  @override
  void removeListener(tray.ListenerId listenerId) {
    _listeners.remove(listenerId);
  }

  void emit(tray.TrayIconEvent event) {
    for (final listener in List.of(_listeners.values)) {
      listener(event);
    }
  }

  @override
  void dispose() {
    disposed = true;
  }
}

class _FakeTrayBackend implements TrayBackend {
  @override
  bool isDesktop = true;

  bool supported = true;
  bool failCreateIcon = false;
  bool failCreateMenu = false;
  String? failCreateMenuItemLabel;
  bool showSucceeds = true;
  bool throwOnSetTooltip = false;

  int _nextIconId = 1;
  int _nextMenuItemId = 0x03000001;

  final List<_FakeTrayIconHandle> icons = <_FakeTrayIconHandle>[];
  final List<_FakeTrayImageHandle> images = <_FakeTrayImageHandle>[];
  final List<_FakeTrayMenuHandle> menus = <_FakeTrayMenuHandle>[];
  final List<_FakeTrayMenuItemHandle> menuItems = <_FakeTrayMenuItemHandle>[];

  _FakeTrayIconHandle get latestIcon => icons.last;
  _FakeTrayMenuHandle get latestMenu => menus.last;

  _FakeTrayMenuItemHandle latestItemByLabel(String label) =>
      menuItems.lastWhere((item) => item.label == label);

  @override
  bool isSupported() => supported;

  @override
  TrayIconHandle? createTrayIcon() {
    if (failCreateIcon) {
      return null;
    }
    final icon = _FakeTrayIconHandle(
      id: _nextIconId++,
      showSucceeds: showSucceeds,
    );
    icons.add(icon);
    return icon;
  }

  @override
  TrayImageHandle? loadAssetImage(String assetPath) {
    final image = _FakeTrayImageHandle(assetPath);
    images.add(image);
    return image;
  }

  @override
  TrayMenuHandle? createMenu() {
    if (failCreateMenu) {
      return null;
    }
    final menu = _FakeTrayMenuHandle();
    menus.add(menu);
    return menu;
  }

  @override
  TrayMenuItemHandle? createMenuItem(String label, tray.MenuItemType type) {
    if (failCreateMenuItemLabel == label) {
      return null;
    }
    final item = _FakeTrayMenuItemHandle(
      id: _nextMenuItemId++,
      label: label,
      type: type,
    );
    menuItems.add(item);
    return item;
  }
}

class _ThrowingTooltipIconHandle extends _FakeTrayIconHandle {
  _ThrowingTooltipIconHandle({required super.id});

  @override
  void setTooltip(String? tooltip) {
    throw StateError('simulated native tooltip failure');
  }
}

class _ThrowingTooltipBackend extends _FakeTrayBackend {
  @override
  TrayIconHandle? createTrayIcon() {
    final icon = _ThrowingTooltipIconHandle(id: _nextIconId++);
    icons.add(icon);
    return icon;
  }
}

class _StubWindowAdapter implements DesktopWindowAdapter {
  int showAndFocusCalls = 0;
  int hideToTrayCalls = 0;
  int destroyCalls = 0;
  bool visible = false;

  @override
  Future<void> configure({
    required String title,
    required double minWidth,
    required double minHeight,
    required VoidCallback onCloseRequested,
  }) async {}

  @override
  Future<void> showAndFocus() async {
    showAndFocusCalls++;
    visible = true;
  }

  @override
  Future<void> hideToTray() async {
    hideToTrayCalls++;
    visible = false;
  }

  @override
  Future<void> minimizeToTaskbar() async {
    visible = false;
  }

  @override
  Future<bool> isVisible() async => visible;

  @override
  Future<WindowGeometrySnapshot?> captureGeometry() async =>
      const WindowGeometrySnapshot(width: 960, height: 640, maximized: false);

  @override
  Future<void> destroy() async {
    destroyCalls++;
    visible = false;
  }
}

void main() {
  group('NativeDesktopTrayAdapter', () {
    test('registers click listeners on individual MenuItems and defers open/quit actions', () async {
      final backend = _FakeTrayBackend();
      final adapter = NativeDesktopTrayAdapter(backend: backend);

      var openCalls = 0;
      var quitCalls = 0;
      final quitDone = Completer<void>();

      final ok = await adapter.init(
        iconAssetPath: 'assets/icons/blink-dev.ico',
        tooltip: 'BLINK Dev (0.1.0-dev)',
        onOpen: () => openCalls++,
        onQuit: () {
          quitCalls++;
          // Simulate shutdown tearing down the tray icon immediately when
          // the quit callback runs.
          unawaited(
            adapter.destroy().then((_) {
              if (!quitDone.isCompleted) {
                quitDone.complete();
              }
            }),
          );
        },
      );

      expect(ok, isTrue);
      expect(backend.latestIcon.visible, isTrue);
      expect(backend.latestIcon.tooltip, 'BLINK Dev (0.1.0-dev)');
      expect(
        backend.latestIcon.contextMenuTrigger,
        tray.ContextMenuTrigger.rightClicked,
      );
      expect(backend.latestIcon.contextMenu, same(backend.latestMenu));
      expect(backend.latestMenu.entries, hasLength(3));
      expect(backend.latestMenu.entries[1], 'separator');

      final openItem = backend.latestItemByLabel('打开');
      final quitItem = backend.latestItemByLabel('退出');
      expect(openItem.activeListenerCount, 1);
      expect(quitItem.activeListenerCount, 1);

      // Right-clicking the tray icon delegates menu opening to native
      // ContextMenuTrigger without firing open or quit directly.
      backend.latestIcon.emit(
        tray.TrayIconRightClickedEvent(trayIconId: backend.latestIcon.id),
      );
      await Future<void>.delayed(Duration.zero);
      expect(openCalls, 0);
      expect(quitCalls, 0);

      // Non-click MenuEvents on a MenuItem must be ignored.
      openItem.emit(tray.MenuItemSubmenuOpenedEvent(itemId: openItem.id));
      quitItem.emit(tray.MenuItemSubmenuClosedEvent(itemId: quitItem.id));
      await Future<void>.delayed(Duration.zero);
      expect(openCalls, 0);
      expect(quitCalls, 0);

      // Clicking the "打开" MenuItem invokes onOpen asynchronously.
      openItem.simulateClick();
      expect(openCalls, 0);
      await Future<void>.delayed(Duration.zero);
      expect(openCalls, 1);
      expect(quitCalls, 0);

      // Left-click and double-click on the tray icon also invoke onOpen.
      backend.latestIcon.emit(
        tray.TrayIconClickedEvent(trayIconId: backend.latestIcon.id),
      );
      backend.latestIcon.emit(
        tray.TrayIconDoubleClickedEvent(trayIconId: backend.latestIcon.id),
      );
      await Future<void>.delayed(Duration.zero);
      expect(openCalls, 3);

      // Clicking the "退出" MenuItem invokes onQuit asynchronously so the
      // MenuItem is never disposed synchronously inside its own click emit.
      quitItem.simulateClick();
      expect(quitCalls, 0);
      expect(quitItem.disposed, isFalse);

      await quitDone.future;
      expect(quitCalls, 1);
      expect(quitItem.disposedDuringEmit, isFalse);
      expect(quitItem.disposed, isTrue);
      expect(openItem.disposed, isTrue);
      expect(openItem.activeListenerCount, 0);
      expect(quitItem.activeListenerCount, 0);
      expect(backend.latestIcon.activeListenerCount, 0);
      expect(backend.latestIcon.disposed, isTrue);
      expect(backend.latestMenu.disposed, isTrue);
      expect(backend.images.single.disposed, isTrue);
    });

    test('recreate() cleans up prior handles/listeners and re-wires open/quit items', () async {
      final backend = _FakeTrayBackend();
      final adapter = NativeDesktopTrayAdapter(backend: backend);

      var openCalls = 0;
      var quitCalls = 0;
      await adapter.init(
        iconAssetPath: 'assets/icons/blink-dev.ico',
        tooltip: 'BLINK Dev',
        onOpen: () => openCalls++,
        onQuit: () => quitCalls++,
      );

      final firstIcon = backend.latestIcon;
      final firstOpen = backend.latestItemByLabel('打开');
      final firstQuit = backend.latestItemByLabel('退出');
      final firstMenu = backend.latestMenu;
      final firstImage = backend.images.last;

      await adapter.recreate();

      expect(firstIcon.disposed, isTrue);
      expect(firstIcon.activeListenerCount, 0);
      expect(firstOpen.disposed, isTrue);
      expect(firstOpen.activeListenerCount, 0);
      expect(firstQuit.disposed, isTrue);
      expect(firstQuit.activeListenerCount, 0);
      expect(firstMenu.disposed, isTrue);
      expect(firstImage.disposed, isTrue);

      final secondOpen = backend.latestItemByLabel('打开');
      final secondQuit = backend.latestItemByLabel('退出');
      expect(secondOpen, isNot(same(firstOpen)));
      expect(secondQuit, isNot(same(firstQuit)));

      secondOpen.simulateClick();
      secondQuit.simulateClick();
      await Future<void>.delayed(Duration.zero);
      expect(openCalls, 1);
      expect(quitCalls, 1);

      await adapter.destroy();
      // Repeated destroy is a safe no-op.
      await adapter.destroy();
    });

    test('destroy() suppresses already-scheduled menu clicks from a stale generation', () async {
      final backend = _FakeTrayBackend();
      final pending = <VoidCallback>[];
      final adapter = NativeDesktopTrayAdapter(
        backend: backend,
        scheduleAction: pending.add,
      );

      var openCalls = 0;
      var quitCalls = 0;
      await adapter.init(
        iconAssetPath: 'assets/icons/blink-dev.ico',
        tooltip: 'BLINK Dev',
        onOpen: () => openCalls++,
        onQuit: () => quitCalls++,
      );

      backend.latestItemByLabel('打开').simulateClick();
      backend.latestItemByLabel('退出').simulateClick();
      expect(pending, hasLength(2));

      await adapter.destroy();
      for (final cb in pending) {
        cb();
      }
      expect(openCalls, 0);
      expect(quitCalls, 0);
    });

    test('init failure paths clean up all created handles and listeners without leaks', () async {
      // 1. setVisible(true) returns false.
      final hideBackend = _FakeTrayBackend()..showSucceeds = false;
      final hideAdapter = NativeDesktopTrayAdapter(backend: hideBackend);
      final shown = await hideAdapter.init(
        iconAssetPath: 'assets/icons/blink-dev.ico',
        tooltip: 'BLINK Dev',
        onOpen: () {},
        onQuit: () {},
      );
      expect(shown, isFalse);
      expect(hideBackend.latestIcon.disposed, isTrue);
      expect(hideBackend.latestIcon.activeListenerCount, 0);
      expect(hideBackend.latestMenu.disposed, isTrue);
      expect(hideBackend.images.single.disposed, isTrue);
      for (final item in hideBackend.menuItems) {
        expect(item.disposed, isTrue);
        expect(item.activeListenerCount, 0);
      }

      // 2. Partial menu item creation failure ("退出" fails after "打开").
      final partialBackend = _FakeTrayBackend()..failCreateMenuItemLabel = '退出';
      final partialAdapter = NativeDesktopTrayAdapter(backend: partialBackend);
      final partialOk = await partialAdapter.init(
        iconAssetPath: 'assets/icons/blink-dev.ico',
        tooltip: 'BLINK Dev',
        onOpen: () {},
        onQuit: () {},
      );
      expect(partialOk, isFalse);
      expect(partialBackend.latestIcon.disposed, isTrue);
      expect(partialBackend.latestMenu.disposed, isTrue);
      expect(partialBackend.images.single.disposed, isTrue);
      expect(partialBackend.menuItems.single.disposed, isTrue);

      // 3. Exception thrown mid-initialization.
      final throwingBackend = _ThrowingTooltipBackend();
      final throwingAdapter = NativeDesktopTrayAdapter(
        backend: throwingBackend,
      );
      final throwingOk = await throwingAdapter.init(
        iconAssetPath: 'assets/icons/blink-dev.ico',
        tooltip: 'BLINK Dev',
        onOpen: () {},
        onQuit: () {},
      );
      expect(throwingOk, isFalse);
      expect(throwingBackend.latestIcon.disposed, isTrue);
      expect(throwingBackend.latestIcon.activeListenerCount, 0);
      expect(throwingBackend.latestMenu.disposed, isTrue);
      expect(throwingBackend.images.single.disposed, isTrue);
      for (final item in throwingBackend.menuItems) {
        expect(item.disposed, isTrue);
        expect(item.activeListenerCount, 0);
      }
    });

    test('end-to-end: tray right-click "打开" and "退出" drive DesktopLifecycleController full shutdown', () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'blink_tray_e2e_test_',
      );
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final paths = BlinkPaths(dataRoot: tempDir);
      final buildInfo = BlinkBuildInfo.normalized(
        channel: 'blink-dev',
        identity: 'blink-dev-test',
        version: '0.1.0-dev.202612050000',
        gitSha: 'abcdef1234567890',
      );
      final window = _StubWindowAdapter();
      final backend = _FakeTrayBackend();
      final trayAdapter = NativeDesktopTrayAdapter(backend: backend);
      final events = <String>[];
      final exited = Completer<int>();

      final controller = DesktopLifecycleController(
        buildInfo: buildInfo,
        paths: paths,
        settingsStore: DesktopSettingsStore(file: paths.desktopSettingsFile),
        windowAdapter: window,
        trayAdapter: trayAdapter,
        onStopSyncBeforeShutdown: () async => events.add('stop_sync'),
        onFlushBeforeShutdown: () async => events.add('flush_vault'),
        onBeforeExit: () async => events.add('before_exit'),
        exitProcess: (code) {
          events.add('exit:$code');
          if (!exited.isCompleted) {
            exited.complete(code);
          }
        },
        nowUtc: () => DateTime.utc(2026, 12, 5, 7, 30, 0),
      );
      addTearDown(controller.dispose);

      await controller.initializeStartup(
        const LaunchOptions(mode: LaunchMode.background, quiet: false),
      );
      expect(controller.isTrayAvailable, isTrue);
      expect(controller.isWindowVisible, isFalse);

      // Right-click menu "打开" restores and focuses the hidden window.
      backend.latestItemByLabel('打开').simulateClick();
      await Future<void>.delayed(Duration.zero);
      expect(window.showAndFocusCalls, 1);
      expect(controller.isWindowVisible, isTrue);

      // Closing the window hides back to tray by default.
      await controller.handleCloseButton();
      expect(window.hideToTrayCalls, 1);
      expect(controller.isWindowVisible, isFalse);
      expect(exited.isCompleted, isFalse);

      // Right-click menu "退出" runs the complete save-and-exit sequence.
      final quitItem = backend.latestItemByLabel('退出');
      quitItem.simulateClick();
      final code = await exited.future.timeout(const Duration(seconds: 5));

      expect(code, 0);
      expect(events, const <String>[
        'stop_sync',
        'flush_vault',
        'before_exit',
        'exit:0',
      ]);
      expect(window.destroyCalls, 1);
      expect(quitItem.disposed, isTrue);
      expect(quitItem.disposedDuringEmit, isFalse);
      expect(backend.latestIcon.disposed, isTrue);
      expect(controller.lastShutdownPersistenceError, isNull);

      final lifecycle = jsonDecode(
        paths.lifecycleFile.readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(lifecycle['exitReason'], 'tray_quit');
      expect(lifecycle['windowWasVisible'], isFalse);
      expect(lifecycle['identity'], 'blink-dev-test');
    });

    test(
      'Windows native MenuItem (cnativeapi) delivers MenuItemClickedEvent on MenuItem, not Menu',
      skip: !Platform.isWindows,
      () async {
        final menu = tray.Menu.create();
        final quitItem = tray.MenuItem.createWithLabelAndType(
          '退出',
          tray.MenuItemType.normal,
        );
        expect(menu, isNotNull);
        expect(quitItem, isNotNull);

        final menuClicks = <int>[];
        final itemClicked = Completer<int>();
        final menuListenerId = menu!.addListener((event) {
          if (event case tray.MenuItemClickedEvent(:final itemId)) {
            menuClicks.add(itemId);
          }
        });
        final itemListenerId = quitItem!.addListener((event) {
          if (event case tray.MenuItemClickedEvent(:final itemId)) {
            if (!itemClicked.isCompleted) {
              itemClicked.complete(itemId);
            }
          }
        });
        addTearDown(() {
          quitItem.removeListener(itemListenerId);
          menu.removeListener(menuListenerId);
          quitItem.dispose();
          menu.dispose();
        });

        menu.addItem(quitItem);

        // Locate strictly THIS test process's hidden HWND_MESSAGE host window
        // (zero visible window, zero tray icon, zero focus steal).
        final hostHwnd = _findCurrentProcessNativeApiHostWindow();
        expect(hostHwnd, isNotNull);

        SendMessage(
          hostHwnd!,
          WM_COMMAND,
          WPARAM(quitItem.id),
          const LPARAM(0),
        );

        final receivedId = await itemClicked.future.timeout(
          const Duration(seconds: 5),
        );
        expect(receivedId, quitItem.id);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(menuClicks, isEmpty);
      },
    );
  });
}

HWND? _findCurrentProcessNativeApiHostWindow() {
  final currentPid = GetCurrentProcessId();
  final className = 'NativeApiHostWindow'.toNativeUtf16();
  final ownerPid = calloc<Uint32>();
  try {
    HWND? cursor;
    while (true) {
      final found = FindWindowEx(HWND_MESSAGE, cursor, PCWSTR(className), null);
      if (found.value.address == 0) {
        return null;
      }
      ownerPid.value = 0;
      GetWindowThreadProcessId(found.value, ownerPid);
      if (ownerPid.value == currentPid) {
        return found.value;
      }
      cursor = found.value;
    }
  } finally {
    calloc.free(className);
    calloc.free(ownerPid);
  }
}
