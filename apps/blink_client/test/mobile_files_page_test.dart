import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/app/blink_theme.dart';
import 'package:blink_client/application/mobile_files_controller.dart';
import 'package:blink_client/application/sync_controller.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';
import 'package:blink_client/platform/secret_store.dart';
import 'package:blink_client/ui/default_file_openers.dart';
import 'package:blink_client/ui/mobile_files_page.dart';

// ---------------------------------------------------------------------------
// Quiet Test Doubles (zero OS side effects, zero host paths in UI)
// ---------------------------------------------------------------------------

class _NoopWindowAdapter implements DesktopWindowAdapter {
  @override
  Future<WindowGeometrySnapshot?> captureGeometry() async => null;

  @override
  Future<void> configure({
    required String title,
    required double minWidth,
    required double minHeight,
    required VoidCallback onCloseRequested,
  }) async {}

  @override
  Future<void> destroy() async {}

  @override
  Future<void> hideToTray() async {}

  @override
  Future<bool> isVisible() async => true;

  @override
  Future<void> minimizeToTaskbar() async {}

  @override
  Future<void> showAndFocus() async {}
}

class _NoopTrayAdapter implements DesktopTrayAdapter {
  @override
  Future<void> destroy() async {}

  @override
  Future<bool> init({
    required String iconAssetPath,
    required String tooltip,
    required VoidCallback onOpen,
    required VoidCallback onQuit,
  }) async => false;

  @override
  Future<void> recreate() async {}
}

/// Minimal valid 1×1 PNG with optional valid PNG `tEXt` padding chunk so
/// Flutter's PNG decoder decodes it cleanly while exceeding a custom byte
/// threshold for mobile on-demand download tests.
Uint8List _buildValidPngBytes({int extraTextBytes = 0}) {
  // Base 1×1 transparent PNG (67 bytes).
  const base64Png =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
  final base = base64Decode(base64Png);
  if (extraTextBytes <= 0) {
    return Uint8List.fromList(base);
  }
  // Insert a spec-compliant PNG `tEXt` chunk right before the 12-byte IEND chunk.
  final iendStart = base.length - 12;
  final prefix = base.sublist(0, iendStart);
  final iend = base.sublist(iendStart);

  final payload = Uint8List.fromList(<int>[
    ...utf8.encode('Comment'),
    0,
    ...List<int>.filled(extraTextBytes, 0x41),
  ]);
  final type = utf8.encode('tEXt');
  final crcInput = Uint8List.fromList(<int>[...type, ...payload]);
  final crc = _crc32(crcInput);

  final out = BytesBuilder(copy: false)
    ..add(prefix)
    ..add(_uint32Be(payload.length))
    ..add(type)
    ..add(payload)
    ..add(_uint32Be(crc))
    ..add(iend);
  return out.toBytes();
}

Uint8List _uint32Be(int value) => Uint8List.fromList(<int>[
  (value >> 24) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 8) & 0xFF,
  value & 0xFF,
]);

int _crc32(Uint8List bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      if ((crc & 1) != 0) {
        crc = (crc >>> 1) ^ 0xEDB88320;
      } else {
        crc = crc >>> 1;
      }
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// Controllable in-memory [SyncTransport] backed by a desktop [FileSyncEngine]
/// for deterministic mobile placeholder sync, failure/retry, and on-demand
/// blob download tests.
class _ControllableFileSyncTransport implements SyncTransport {
  _ControllableFileSyncTransport({
    required this.remoteEngine,
    required this.remoteVault,
    this.isRelayTransport = false,
    this.excludesPrivateOps = false,
    this.transportId = 'test:file-sync-direct',
  });

  final FileSyncEngine remoteEngine;
  final FileVault remoteVault;

  BlinkException? nextBlobDownloadError;
  Completer<void>? blobDownloadGate;
  int checkHealthCalls = 0;
  int blobDownloadCalls = 0;

  @override
  final String transportId;

  @override
  final bool isRelayTransport;

  @override
  final bool excludesPrivateOps;

  @override
  Future<SyncPeerHealth> checkHealth() async {
    checkHealthCalls++;
    return SyncPeerHealth(
      protocolVersion: currentFileSyncProtocolVersion,
      channel: remoteVault.meta.channel,
      vaultId: remoteVault.meta.vaultId,
      deviceId: remoteVault.deviceId,
      deviceName: remoteVault.deviceName,
      latestSeqId: remoteEngine.getLatestSeqId(),
    );
  }

  @override
  Future<PushOpsResult> pushOps(List<SyncOpEnvelope> ops) async {
    final res = await remoteEngine.ingestRemoteOps(ops);
    return PushOpsResult(
      acceptedCount: res.acceptedCount,
      duplicateCount: res.duplicateCount,
      latestSeqId: res.latestSeqId,
      acceptedClientOpIds: res.acceptedClientOpIds,
      duplicateClientOpIds: res.duplicateClientOpIds,
    );
  }

  @override
  Future<PullOpsResult> pullOps({required int sinceSeq, int limit = 200}) =>
      remoteEngine.readOplogSince(sinceSeq: sinceSeq, limit: limit);

  @override
  Future<void> commitPullCursor(int nextCursorSeq) async {}

  @override
  Future<bool> hasBlob(String sha256) async {
    final bytes = await remoteEngine.resolveContentBytes(sha256);
    return bytes != null;
  }

  @override
  Future<void> uploadBlob({
    required String sha256,
    required Uint8List bytes,
    required String mimeType,
  }) async {
    await remoteEngine.stageIncomingContent(sha256, bytes);
  }

  @override
  Future<BlobRangeResponse> downloadBlobRange({
    required String sha256,
    int startOffset = 0,
    int? endOffsetInclusive,
  }) async {
    blobDownloadCalls++;
    final gate = blobDownloadGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    final err = nextBlobDownloadError;
    if (err != null) {
      nextBlobDownloadError = null;
      throw err;
    }
    final bytes = await remoteEngine.resolveContentBytes(sha256);
    if (bytes == null) {
      throw BlinkException(
        code: BlinkErrorCode.notFound,
        message: 'Remote blob $sha256 not found',
      );
    }
    final end = endOffsetInclusive == null || endOffsetInclusive >= bytes.length
        ? bytes.length - 1
        : endOffsetInclusive;
    final slice = bytes.sublist(startOffset, end + 1);
    return BlobRangeResponse(
      bytes: slice,
      startOffset: startOffset,
      totalLength: bytes.length,
      isPartial: startOffset > 0 || end < bytes.length - 1,
      mimeType: 'image/png',
    );
  }
}

class _MobileTestFixture {
  _MobileTestFixture({
    required this.tempRoot,
    required this.paths,
    required this.lifecycle,
    required this.shellLauncher,
    required this.shareAdapter,
    required this.secretStore,
    required this.workspace,
  });

  final Directory tempRoot;
  final BlinkPaths paths;
  final DesktopLifecycleController lifecycle;
  final RecordingOsShellLauncher shellLauncher;
  final RecordingMobileShareAdapter shareAdapter;
  final InMemoryBlinkSecretStore secretStore;
  final BlinkWorkspaceController workspace;

  FileVault get fileVault => workspace.fileVault!;

  static Future<_MobileTestFixture> create({
    BlinkNavDestination? initialDestination,
    FileSyncConfig? fileSyncConfig,
    SyncTransport? fileSyncTransport,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_mobile_76_');
    final dataRoot = Directory('${tempRoot.path}${Platform.pathSeparator}data')
      ..createSync(recursive: true);
    final paths = BlinkPaths(dataRoot: dataRoot);
    paths.defaultVaultDir.createSync(recursive: true);

    final lifecycle = DesktopLifecycleController(
      buildInfo: BlinkBuildInfo.normalized(channel: 'blink-dev'),
      paths: paths,
      settingsStore: DesktopSettingsStore(file: paths.desktopSettingsFile),
      windowAdapter: _NoopWindowAdapter(),
      trayAdapter: _NoopTrayAdapter(),
    );
    await lifecycle.initializeStartup(
      const LaunchOptions(mode: LaunchMode.normal, quiet: true),
    );

    final shellLauncher = RecordingOsShellLauncher();
    final shareAdapter = RecordingMobileShareAdapter();
    final secretStore = InMemoryBlinkSecretStore();
    final syncController = BlinkSyncController(
      paths: paths,
      expectedChannel: BlinkChannel.blinkDev,
      secretStore: secretStore,
      lanDiscovery: LanDiscovery(enabled: false),
      isQuiet: true,
      isMobilePlatform: true,
      enableSseWakeup: false,
    );

    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: const NoopBlinkFilePicker(),
      shellLauncher: shellLauncher,
      syncController: syncController,
      initialDestination: initialDestination,
      enableMirrorExporter: false,
      isMobilePlatformOverride: true,
    );
    await workspace.initialize();

    // Register real built-in openers (Markdown, Image, File Info) so tests that
    // pump BlinkMobileFilesPage directly also have full opener resolution.
    ensureBuiltInFileOpenersRegistered(
      registry: workspace.openerRegistry,
      workspaceProvider: () => workspace,
    );
    workspace.markBuiltInOpenersInstalled();

    await workspace.sync.attachFileVault(
      workspace.fileVault,
      config:
          fileSyncConfig ??
          const FileSyncConfig(
            deviceProfile: FileSyncDeviceProfile.mobile,
            mobileOnDemandThresholdBytes: 1024,
          ),
      transport: fileSyncTransport,
    );

    return _MobileTestFixture(
      tempRoot: tempRoot,
      paths: paths,
      lifecycle: lifecycle,
      shellLauncher: shellLauncher,
      shareAdapter: shareAdapter,
      secretStore: secretStore,
      workspace: workspace,
    );
  }

  Future<void> dispose() async {
    await workspace.flushAndCloseForShutdown();
    workspace.dispose();
    if (tempRoot.existsSync()) {
      try {
        tempRoot.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

Future<void> _drainIo(
  WidgetTester tester, {
  int maxRounds = 50,
  bool Function()? until,
}) async {
  for (var i = 0; i < maxRounds; i++) {
    await tester.pump();
    if (until != null && until()) {
      break;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  await tester.pumpAndSettle();
}

const List<String> _forbiddenUiJargon = <String>[
  '采集流',
  'BFM',
  '内生柔性待办',
  '单文件夹便携库',
  '开放镜像',
  'VACUUM INTO',
  'FTS5',
];

void _expectNoForbiddenJargon(WidgetTester tester, String label) {
  final allText = tester
      .widgetList<Text>(find.byType(Text))
      .map((w) => w.data ?? w.textSpan?.toPlainText() ?? '')
      .join('\n');
  for (final term in _forbiddenUiJargon) {
    expect(
      allText,
      isNot(contains(term)),
      reason: 'Forbidden jargon "$term" leaked on $label',
    );
  }
}

void main() {
  group('M5 #76 Mobile Files Page, Fullscreen Openers & On-Demand Download', () {
    testWidgets(
      'mobile < 600px bottom nav replaces 笔记 with 文件, keeps 小记 home, honors SafeArea and hides on keyboard inset',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_MobileTestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        expect(fixture!.workspace.isFileNativeMode, isTrue);
        // Mobile home stays 小记 (`DEC-037`).
        expect(fixture.workspace.destination, BlinkNavDestination.memos);

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('desktop_nav_rail')), findsNothing);
        expect(find.byKey(const Key('mobile_bottom_nav')), findsOneWidget);

        // Exact 4 mobile tabs: 小记 / 文件 / 待办 / 设置 (no 笔记 tab).
        expect(find.byKey(const Key('nav_memos')), findsOneWidget);
        expect(find.byKey(const Key('nav_explorer')), findsOneWidget);
        expect(find.byKey(const Key('nav_tasks')), findsOneWidget);
        expect(find.byKey(const Key('nav_settings')), findsOneWidget);
        expect(find.byKey(const Key('nav_notes')), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile_bottom_nav')),
            matching: find.text('文件'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile_bottom_nav')),
            matching: find.text('笔记'),
          ),
          findsNothing,
        );

        // Bottom nav sits cleanly inside bottom SafeArea (above 34px gesture bar).
        final bottomNavRect = tester.getRect(
          find.byKey(const Key('mobile_bottom_nav')),
        );
        expect(bottomNavRect.bottom, lessThanOrEqualTo(844 - 34 + 0.5));

        // Switch to 文件 tab -> renders BlinkMobileFilesPage respecting top SafeArea.
        await tester.tap(find.byKey(const Key('nav_explorer')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('mobile_files_page')), findsOneWidget);
        expect(find.byKey(const Key('file_tab_workbench')), findsNothing);
        final headerRect = tester.getRect(
          find.byKey(const Key('mobile_files_header')),
        );
        expect(headerRect.top, greaterThanOrEqualTo(44.0 - 0.5));
        _expectNoForbiddenJargon(tester, 'mobile_files_page');

        // Soft keyboard opens -> bottom bar hides cleanly with zero overflow.
        tester.view.viewInsets = const FakeViewPadding(bottom: 300);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('mobile_bottom_nav')), findsNothing);

        // Soft keyboard closes -> bottom bar reappears cleanly.
        tester.view.viewInsets = FakeViewPadding.zero;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('mobile_bottom_nav')), findsOneWidget);
      },
    );

    testWidgets(
      'breadcrumbs step in/out, hides .blink and vault.json, filters 全部/笔记/媒体/书 with counts, search and 最近编辑 work',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(360, 800);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_MobileTestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          final vault = fixture!.fileVault;
          await vault.writer.writeString('工作/周报.md', '# 本周工作周报\n完成了量子检索里程碑。');
          await vault.writer.writeString('工作/子目录/计划.md', '# 下周计划\n整理读书卡片。');
          await vault.writer.writeBytes('媒体/封面.png', _buildValidPngBytes());
          await vault.writer.writeBytes(
            '书架/阅读方法.pdf',
            Uint8List.fromList(utf8.encode('%PDF-1.4\n%fake-pdf\n')),
          );
          await vault.writer.writeBytes(
            '资料/归档.zip',
            Uint8List.fromList(<int>[0x50, 0x4B, 0x05, 0x06]),
          );
          await vault.writer.writeString('.hidden.md', 'hidden file');
          await vault.scanAndDerive();
          await vault.rebuildDerivedIndex();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkMobileFilesPage(
                workspace: fixture!.workspace,
                shareAdapter: fixture.shareAdapter,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // .blink/, vault.json, and dotfiles are always hidden.
        expect(find.text('.blink'), findsNothing);
        expect(find.text('vault.json'), findsNothing);
        expect(find.text('.hidden'), findsNothing);

        // 最近编辑 horizontal card strip is visible at root.
        expect(
          find.byKey(const Key('mobile_files_recent_section')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_files_recent_list')),
          findsOneWidget,
        );

        // 4 filter capsules show exact scoped counts: 全部=5, 笔记=2, 媒体=1, 书=1.
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile_files_filter_all')),
            matching: find.text('5'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile_files_filter_notes')),
            matching: find.text('2'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile_files_filter_media')),
            matching: find.text('1'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile_files_filter_books')),
            matching: find.text('1'),
          ),
          findsOneWidget,
        );

        // Filter: 笔记 -> shows both markdown notes.
        await tester.tap(find.byKey(const Key('mobile_files_filter_notes')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_file_item_工作/周报.md')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_file_item_工作/子目录/计划.md')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_file_item_媒体/封面.png')),
          findsNothing,
        );

        // Filter: 媒体 -> shows only 封面.png.
        await tester.tap(find.byKey(const Key('mobile_files_filter_media')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_file_item_媒体/封面.png')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_file_item_书架/阅读方法.pdf')),
          findsNothing,
        );

        // Filter: 书 -> shows only 阅读方法.pdf.
        await tester.tap(find.byKey(const Key('mobile_files_filter_books')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_file_item_书架/阅读方法.pdf')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_file_item_工作/周报.md')),
          findsNothing,
        );

        // Back to 全部 -> folders shown in root, step into 工作 -> 子目录.
        await tester.tap(find.byKey(const Key('mobile_files_filter_all')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_folder_item_工作')), findsOneWidget);

        await tester.tap(find.byKey(const Key('mobile_folder_item_工作')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_breadcrumb_工作')), findsOneWidget);
        expect(
          find.byKey(const Key('mobile_folder_item_工作/子目录')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_file_item_工作/周报.md')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('mobile_folder_item_工作/子目录')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_breadcrumb_工作/子目录')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_file_item_工作/子目录/计划.md')),
          findsOneWidget,
        );

        // Tap breadcrumb 工作 -> step back one level; tap root -> return to root.
        await tester.tap(find.byKey(const Key('mobile_breadcrumb_工作')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_file_item_工作/周报.md')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('mobile_breadcrumb_root')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_folder_item_媒体')), findsOneWidget);

        // Search by body text (FTS5) finds 工作/周报.md.
        await tester.enterText(
          find.byKey(const Key('mobile_files_search_input')),
          '量子检索',
        );
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('mobile_file_item_工作/周报.md'))
              .evaluate()
              .isNotEmpty,
        );
        expect(
          find.byKey(const Key('mobile_file_item_工作/周报.md')),
          findsOneWidget,
        );

        // Clear search restores normal root folder list.
        await tester.tap(find.byKey(const Key('mobile_files_search_clear')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_folder_item_媒体')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'long-press bottom sheet executes rename (with link update), move, delete to trash, private folder + inherited child disabled hint, and safe share adapter',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_MobileTestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          final vault = fixture!.fileVault;
          await vault.writer.writeString('项目/方案.md', '# 原方案\n内容');
          await vault.writer.writeString('项目/索引.md', '参考 [[项目/方案]]');
          await vault.writer.writeString('项目/子目录/细则.md', '# 细则');
          await Directory(vault.layout.absolutePathOf('归档')).create();
          await vault.scanAndDerive();
          await vault.rebuildDerivedIndex();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkMobileFilesPage(
                workspace: fixture!.workspace,
                shareAdapter: fixture.shareAdapter,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Long-press folder 项目 -> 设为私密文件夹.
        await tester.longPress(find.byKey(const Key('mobile_folder_item_项目')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_file_action_sheet')),
          findsOneWidget,
        );
        expect(find.text('设为私密文件夹'), findsOneWidget);
        await tester.tap(find.byKey(const Key('mobile_action_toggle_private')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('mobile_item_private_项目'))
              .evaluate()
              .isNotEmpty,
        );
        expect(
          fixture.fileVault.layout
              .fileOf('项目/${FileVaultLayout.privateFolderMarker}')
              .existsSync(),
          isTrue,
        );
        expect(find.byKey(const Key('mobile_item_private_项目')), findsOneWidget);

        // 2. Enter 项目 -> long-press inherited child folder 子目录 -> disabled hint!
        await tester.tap(find.byKey(const Key('mobile_folder_item_项目')));
        await tester.pumpAndSettle();
        await tester.longPress(
          find.byKey(const Key('mobile_folder_item_项目/子目录')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_action_inherited_private')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_action_toggle_private')),
          findsNothing,
        );
        final inheritedTile = tester.widget<ListTile>(
          find.byKey(const Key('mobile_action_inherited_private')),
        );
        expect(inheritedTile.enabled, isFalse);

        // Dismiss sheet by tapping outside (barrier).
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // 3. Long-press 项目/方案.md -> Share via injectable adapter (zero host path leak).
        await tester.longPress(
          find.byKey(const Key('mobile_file_item_项目/方案.md')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('mobile_action_share')));
        await _drainIo(
          tester,
          until: () => fixture.shareAdapter.requests.length == 1,
        );
        expect(fixture.shareAdapter.requests, hasLength(1));
        expect(fixture.shareAdapter.requests.first.relPath, '项目/方案.md');
        expect(fixture.shareAdapter.requests.first.isPrivate, isTrue);

        // 4. Long-press 项目/方案.md -> Rename with link update confirmation.
        await tester.longPress(
          find.byKey(const Key('mobile_file_item_项目/方案.md')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('mobile_action_rename')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_rename_dialog')), findsOneWidget);
        await tester.enterText(
          find.byKey(const Key('mobile_rename_input')),
          '最终方案',
        );
        await tester.tap(find.byKey(const Key('mobile_rename_confirm')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('move_link_update_dialog'))
              .evaluate()
              .isNotEmpty,
        );
        expect(
          find.byKey(const Key('move_link_update_dialog')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('move_link_dialog_update_links')),
        );
        await _drainIo(
          tester,
          until: () =>
              find
                  .byKey(const Key('mobile_file_item_项目/最终方案.md'))
                  .evaluate()
                  .isNotEmpty &&
              fixture.fileVault.layout
                  .fileOf('项目/索引.md')
                  .readAsStringSync()
                  .contains('最终方案'),
        );
        final updatedIndexBody = fixture.fileVault.layout
            .fileOf('项目/索引.md')
            .readAsStringSync();
        expect(updatedIndexBody, contains('最终方案'));

        // 5. Move 项目/最终方案.md -> 归档/.
        await tester.longPress(
          find.byKey(const Key('mobile_file_item_项目/最终方案.md')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('mobile_action_move')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_move_sheet')), findsOneWidget);
        await tester.tap(find.byKey(const Key('mobile_move_target_归档')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('move_link_update_dialog'))
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(
          find.byKey(const Key('move_link_dialog_update_links')),
        );
        await _drainIo(
          tester,
          until: () =>
              fixture.fileVault.layout.fileOf('归档/最终方案.md').existsSync() &&
              find
                  .byKey(const Key('mobile_file_item_项目/最终方案.md'))
                  .evaluate()
                  .isEmpty,
        );

        // 6. Delete 项目/索引.md -> moved to .blink/trash/ (permanent trash).
        await tester.longPress(
          find.byKey(const Key('mobile_file_item_项目/索引.md')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('mobile_action_delete')));
        await _drainIo(
          tester,
          until: () =>
              !fixture.fileVault.layout.fileOf('项目/索引.md').existsSync() &&
              find
                  .byKey(const Key('mobile_file_item_项目/索引.md'))
                  .evaluate()
                  .isEmpty,
        );
        expect(fixture.fileVault.trash.listItems(), isNotEmpty);

        // 7. Return to root and cancel direct private marker on 项目.
        await tester.tap(find.byKey(const Key('mobile_breadcrumb_root')));
        await tester.pumpAndSettle();
        await tester.longPress(find.byKey(const Key('mobile_folder_item_项目')));
        await tester.pumpAndSettle();
        expect(find.text('取消私密文件夹'), findsOneWidget);
        await tester.tap(find.byKey(const Key('mobile_action_toggle_private')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('mobile_item_private_项目'))
              .evaluate()
              .isEmpty,
        );
        expect(
          fixture.fileVault.layout
              .fileOf('项目/${FileVaultLayout.privateFolderMarker}')
              .existsSync(),
          isFalse,
        );
        expect(find.byKey(const Key('mobile_item_private_项目')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'tapping ready files pushes fullscreen openers (Markdown, Image, FileInfo), hides mobile bottom nav, and supports opener switching',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _MobileTestFixture.create(
            initialDestination: BlinkNavDestination.explorer,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        await tester.runAsync(() async {
          final vault = fixture!.fileVault;
          await vault.writer.writeString('笔记正文.md', '# 移动端笔记\n正文段落');
          await vault.writer.writeBytes('风景.png', _buildValidPngBytes());
          await vault.writer.writeBytes(
            '手册.pdf',
            Uint8List.fromList(utf8.encode('%PDF-1.4\n')),
          );
          await vault.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_bottom_nav')), findsOneWidget);

        // 1. Open Markdown file fullscreen -> hides bottom nav, opens BlinkMarkdownEditor.
        await tester.tap(find.byKey(const Key('mobile_file_item_笔记正文.md')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('mobile_fullscreen_opener_page')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('blink_markdown_editor')), findsOneWidget);
        expect(find.byKey(const Key('mobile_bottom_nav')), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile_fullscreen_opener_header')),
            matching: find.text('笔记正文'),
          ),
          findsOneWidget,
        );

        // Switch opener via top-right `⋯` sheet -> File Info.
        await tester.tap(find.byKey(const Key('mobile_opener_more_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_opener_more_sheet')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('mobile_opener_choice_file_info')),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('blink_file_info_viewer')), findsOneWidget);

        // Navigate back -> bottom nav returns cleanly.
        await tester.tap(find.byKey(const Key('mobile_opener_back_button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobile_bottom_nav')), findsOneWidget);

        // 2. Open PNG image fullscreen -> BlinkImageViewer.
        await tester.tap(find.byKey(const Key('mobile_file_item_风景.png')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('blink_image_viewer')), findsOneWidget);
        expect(find.byKey(const Key('mobile_bottom_nav')), findsNothing);

        await tester.tap(find.byKey(const Key('mobile_opener_back_button')));
        await tester.pumpAndSettle();

        // 3. Open PDF -> BlinkFileInfoViewer with system default app launcher.
        await tester.tap(find.byKey(const Key('mobile_file_item_手册.pdf')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('blink_file_info_viewer')), findsOneWidget);
        await tester.tap(
          find.byKey(const Key('file_info_open_default_button')),
        );
        await _drainIo(
          tester,
          until: () => fixture.shellLauncher.openedFiles.isNotEmpty,
        );
        expect(fixture.shellLauncher.openedFiles, hasLength(1));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'large file lifecycle: placeholder badge -> fullscreen placeholder card -> error & retry -> on-demand download -> auto-open image -> evict local copy without file.delete',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        // Desktop peer vault holds a large valid PNG (> 1024 byte threshold).
        final desktopTemp = Directory.systemTemp.createTempSync(
          'blink_desktop_peer_76_',
        );
        addTearDown(() async {
          if (desktopTemp.existsSync()) {
            try {
              desktopTemp.deleteSync(recursive: true);
            } catch (_) {}
          }
        });

        late FileVault desktopVault;
        late FileSyncEngine desktopEngine;
        late _ControllableFileSyncTransport transport;
        late _MobileTestFixture mobile;
        late String largeFileId;

        await tester.runAsync(() async {
          desktopVault = await FileVault.create(
            FileVaultConfig(
              vaultDir: desktopTemp,
              expectedChannel: BlinkChannel.blinkDev,
              deviceName: 'Desktop-Main',
            ),
          );
          desktopEngine = FileSyncEngine(
            vault: desktopVault,
            config: const FileSyncConfig(
              deviceProfile: FileSyncDeviceProfile.desktop,
            ),
          );
          final pngBytes = _buildValidPngBytes(extraTextBytes: 1800);
          expect(pngBytes.length, greaterThan(1024));
          final written = await desktopEngine.writeAndRecordFile(
            osRelPath: '相册/大图.png',
            bytes: pngBytes,
          );
          largeFileId = written.file.fileId;

          transport = _ControllableFileSyncTransport(
            remoteEngine: desktopEngine,
            remoteVault: desktopVault,
          );

          mobile = await _MobileTestFixture.create(
            fileSyncConfig: const FileSyncConfig(
              deviceProfile: FileSyncDeviceProfile.mobile,
              mobileOnDemandThresholdBytes: 1024,
            ),
            fileSyncTransport: transport,
          );

          // Sync desktop -> mobile: mobile receives metadata as deferred placeholder.
          final syncRes = await mobile.workspace.sync.fileSyncEngine!
              .syncWithTransport(transport);
          expect(syncRes.placeholdersCreated, 1);
          expect(
            mobile.workspace.sync.fileDownloadState(largeFileId),
            FileDownloadState.placeholder,
          );
          expect(
            mobile.fileVault.layout.fileOf('相册/大图.png').existsSync(),
            isFalse,
          );
          await mobile.workspace.fileWorkspace.refreshAll();
        });

        addTearDown(() async {
          await tester.runAsync(() async {
            await mobile.dispose();
            await desktopEngine.dispose();
            await desktopVault.close();
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkMobileFilesPage(
                workspace: mobile.workspace,
                shareAdapter: mobile.shareAdapter,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Virtual folder 相册 appears even though mobile disk has 0 bytes for it!
        expect(find.byKey(const Key('mobile_folder_item_相册')), findsOneWidget);
        await tester.tap(find.byKey(const Key('mobile_folder_item_相册')));
        await tester.pumpAndSettle();

        // Placeholder file is listed with `未下载` badge.
        expect(
          find.byKey(const Key('mobile_file_item_相册/大图.png')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_item_placeholder_badge_相册/大图.png')),
          findsOneWidget,
        );

        // Tap placeholder file -> pushes fullscreen placeholder card.
        await tester.tap(find.byKey(const Key('mobile_file_item_相册/大图.png')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_placeholder_card')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_placeholder_download_button')),
          findsOneWidget,
        );
        expect(find.text('下载'), findsOneWidget);

        // 1. Simulate transient peer offline failure -> honest error + 重试 (`INV-11`).
        transport.nextBlobDownloadError = BlinkException(
          code: BlinkErrorCode.peerAsleep,
          message: 'Desktop sleeping',
        );
        await tester.tap(
          find.byKey(const Key('mobile_placeholder_download_button')),
        );
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('mobile_placeholder_error'))
              .evaluate()
              .isNotEmpty,
        );
        expect(
          find.byKey(const Key('mobile_placeholder_error')),
          findsOneWidget,
        );
        expect(find.text('重试'), findsOneWidget);
        expect(
          mobile.workspace.sync.fileDownloadState(largeFileId),
          FileDownloadState.placeholder,
        );

        // 2. Tap 重试 -> downloads verified bytes & auto-opens BlinkImageViewer!
        await tester.tap(
          find.byKey(const Key('mobile_placeholder_download_button')),
        );
        await _drainIo(
          tester,
          until: () =>
              find.byKey(const Key('blink_image_viewer')).evaluate().isNotEmpty,
        );
        expect(find.byKey(const Key('mobile_placeholder_card')), findsNothing);
        expect(find.byKey(const Key('blink_image_viewer')), findsOneWidget);
        expect(
          mobile.workspace.sync.fileDownloadState(largeFileId),
          FileDownloadState.downloaded,
        );
        expect(
          mobile.fileVault.layout.fileOf('相册/大图.png').existsSync(),
          isTrue,
        );

        // 3. Evict local copy from top-right `⋯` sheet -> returns to placeholder
        //    WITHOUT emitting `file.delete` or moving to `.blink/trash/`!
        int countFileDeleteOps() {
          final rows = mobile.fileVault.mainDatabase.select(
            "SELECT COUNT(*) AS c FROM sync_oplog WHERE op_type = 'file.delete'",
          );
          return rows.first['c'] as int;
        }

        final deleteOpsBefore = countFileDeleteOps();
        await tester.tap(find.byKey(const Key('mobile_opener_more_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_opener_action_evict')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('mobile_opener_action_evict')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('mobile_placeholder_card'))
              .evaluate()
              .isNotEmpty,
        );

        expect(
          find.byKey(const Key('mobile_placeholder_card')),
          findsOneWidget,
        );
        expect(
          mobile.workspace.sync.fileDownloadState(largeFileId),
          FileDownloadState.placeholder,
        );
        expect(
          mobile.fileVault.layout.fileOf('相册/大图.png').existsSync(),
          isFalse,
        );
        expect(countFileDeleteOps(), deleteOpsBefore);
        expect(mobile.fileVault.trash.listItems(), isEmpty);
        expect(mobile.fileVault.index.byId(largeFileId)?.isDeleted, isFalse);

        // 4. Re-download, return to files list, and verify long-press drawer
        //    also exposes `释放本机副本` and evicts without `file.delete`!
        await tester.tap(
          find.byKey(const Key('mobile_placeholder_download_button')),
        );
        await _drainIo(
          tester,
          until: () =>
              find.byKey(const Key('blink_image_viewer')).evaluate().isNotEmpty,
        );
        await tester.tap(find.byKey(const Key('mobile_opener_back_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_item_placeholder_badge_相册/大图.png')),
          findsNothing,
        );

        await tester.longPress(
          find.byKey(const Key('mobile_file_item_相册/大图.png')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_action_evict_local')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('mobile_action_evict_local')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('mobile_item_placeholder_badge_相册/大图.png'))
              .evaluate()
              .isNotEmpty,
        );
        expect(
          find.byKey(const Key('mobile_item_placeholder_badge_相册/大图.png')),
          findsOneWidget,
        );
        expect(countFileDeleteOps(), deleteOpsBefore);
        expect(tester.takeException(), isNull);
      },
    );

    test('SyncController enforces #private zero-relay policy on on-demand download (INV-03)', () async {
      final fixture = await _MobileTestFixture.create(
        fileSyncConfig: const FileSyncConfig(
          deviceProfile: FileSyncDeviceProfile.mobile,
          mobileOnDemandThresholdBytes: 1024,
        ),
      );
      addTearDown(fixture.dispose);

      // Seed a private placeholder file in mobile vault (no direct peer, only relay).
      final vault = fixture.fileVault;
      final engine = fixture.workspace.sync.fileSyncEngine!;
      final desktopTemp = Directory.systemTemp.createTempSync(
        'blink_priv_peer_76_',
      );
      addTearDown(() {
        if (desktopTemp.existsSync()) {
          try {
            desktopTemp.deleteSync(recursive: true);
          } catch (_) {}
        }
      });
      final desktopVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: desktopTemp,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      final desktopEngine = FileSyncEngine(vault: desktopVault);
      addTearDown(() async {
        await desktopEngine.dispose();
        await desktopVault.close();
      });

      final privFile = await desktopEngine.writeAndRecordFile(
        osRelPath: '私密照片.png',
        bytes: _buildValidPngBytes(extraTextBytes: 1800),
        privacyLevel: PrivacyLevel.private,
        privacySource: FilePrivacySource.folder,
      );
      final transport = _ControllableFileSyncTransport(
        remoteEngine: desktopEngine,
        remoteVault: desktopVault,
      );
      await engine.syncWithTransport(transport);
      // Remove injected transport and configure only E2EE relay with excludePrivate=true.
      fixture.workspace.sync.attachFileSyncTransportOverride(null);
      await fixture.workspace.sync.generateAndStoreRelayMasterKey();
      await fixture.workspace.sync.saveRelayConfiguration(
        enabled: true,
        protocol: RelayProtocol.webdav,
        endpoint: 'https://relay.example.invalid/dav',
        excludePrivateFromRelay: true,
      );

      expect(
        fixture.workspace.sync.fileDownloadState(privFile.file.fileId),
        FileDownloadState.placeholder,
      );
      final downloaded = await fixture.workspace.sync.downloadFileContent(
        privFile.file.fileId,
      );
      expect(downloaded, isNull);
      final state = fixture.workspace.sync.fileTransferState(
        privFile.file.fileId,
      );
      expect(state.errorCode, BlinkErrorCode.privacyBlocked);
      expect(state.errorMessage, contains('私密'));
      expect(vault.layout.fileOf('私密照片.png').existsSync(), isFalse);
    });

    testWidgets(
      'unsynced local large files cannot be evicted (INV-01): hidden in UI and refused by SyncController even after prior sync cycles',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        // Phase A: Brand-new unsynced vault with a local large PNG (> 1024B).
        final fixture = await tester.runAsync(
          () => _MobileTestFixture.create(
            fileSyncConfig: const FileSyncConfig(
              deviceProfile: FileSyncDeviceProfile.mobile,
              mobileOnDemandThresholdBytes: 1024,
            ),
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late VaultFileRecord localLargeRecord;
        await tester.runAsync(() async {
          final vault = fixture!.fileVault;
          await vault.writer.writeBytes(
            '本地相片.png',
            _buildValidPngBytes(extraTextBytes: 1800),
          );
          await vault.scanAndDerive();
          localLargeRecord = vault.index.activeByOsRelPath('本地相片.png')!;
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        expect(fixture!.workspace.sync.hasFormat2SyncOccurred, isFalse);
        expect(
          fixture.workspace.sync.canEvictLocalCopy(localLargeRecord),
          isFalse,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkMobileFilesPage(
                workspace: fixture.workspace,
                shareAdapter: fixture.shareAdapter,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Long-press sheet must NOT offer `释放本机副本` on unsynced local file.
        await tester.longPress(
          find.byKey(const Key('mobile_file_item_本地相片.png')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_file_action_sheet')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('mobile_action_evict_local')),
          findsNothing,
        );
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // Fullscreen `⋯` sheet must also NOT offer `释放本机副本`.
        await tester.tap(find.byKey(const Key('mobile_file_item_本地相片.png')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('blink_image_viewer')), findsOneWidget);
        await tester.tap(find.byKey(const Key('mobile_opener_more_button')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('mobile_opener_action_evict')),
          findsNothing,
        );
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // Direct API call must refuse and preserve the original file on disk.
        final directUnsyncedRes = await tester.runAsync(
          () => fixture.workspace.sync.evictLocalCopy(localLargeRecord.fileId),
        );
        expect(directUnsyncedRes!.evicted, isFalse);
        expect(directUnsyncedRes.errorCode, BlinkErrorCode.conflictPreserved);
        expect(
          fixture.fileVault.layout.fileOf('本地相片.png').existsSync(),
          isTrue,
        );

        // Phase B: Even AFTER a format 2 sync cycle succeeds, a brand-new local
        // large file that was written locally and NOT pushed must STILL be blocked!
        final desktopTemp = Directory.systemTemp.createTempSync(
          'blink_evict_guard_76_',
        );
        addTearDown(() {
          if (desktopTemp.existsSync()) {
            try {
              desktopTemp.deleteSync(recursive: true);
            } catch (_) {}
          }
        });

        late FileVault desktopVault;
        late FileSyncEngine desktopEngine;
        late VaultFileRecord newLocalOnly;
        late FileEvictResult postSyncLocalEvict;

        await tester.runAsync(() async {
          desktopVault = await FileVault.create(
            FileVaultConfig(
              vaultDir: desktopTemp,
              expectedChannel: BlinkChannel.blinkDev,
              deviceName: 'Desktop-Guard',
            ),
          );
          desktopEngine = FileSyncEngine(vault: desktopVault);
          await desktopEngine.writeAndRecordFile(
            osRelPath: '远端笔记.md',
            bytes: Uint8List.fromList(utf8.encode('# 已同步')),
          );
          final transport = _ControllableFileSyncTransport(
            remoteEngine: desktopEngine,
            remoteVault: desktopVault,
          );
          await fixture.workspace.sync.fileSyncEngine!.syncWithTransport(
            transport,
          );
          expect(fixture.workspace.sync.hasFormat2SyncOccurred, isTrue);

          // Write a brand-new local-only large PNG (never pushed via sync).
          await fixture.fileVault.writer.writeBytes(
            '刚拍照片.png',
            _buildValidPngBytes(extraTextBytes: 1800),
          );
          await fixture.fileVault.scanAndDerive();
          newLocalOnly = fixture.fileVault.index.activeByOsRelPath('刚拍照片.png')!;

          expect(
            fixture.workspace.sync.canEvictLocalCopy(newLocalOnly),
            isFalse,
          );
          postSyncLocalEvict = await fixture.workspace.sync.evictLocalCopy(
            newLocalOnly.fileId,
          );
        });
        addTearDown(() async {
          await tester.runAsync(() async {
            await desktopEngine.dispose();
            await desktopVault.close();
          });
        });

        expect(postSyncLocalEvict.evicted, isFalse);
        expect(postSyncLocalEvict.errorCode, BlinkErrorCode.conflictPreserved);
        expect(
          fixture.fileVault.layout.fileOf('刚拍照片.png').existsSync(),
          isTrue,
        );
        expect(tester.takeException(), isNull);
      },
    );

    test('SyncController blocks #private on-demand download on injected/default relay transports and .blink-private folder fallback with 0 transport calls (INV-03)', () async {
      final fixture = await _MobileTestFixture.create(
        fileSyncConfig: const FileSyncConfig(
          deviceProfile: FileSyncDeviceProfile.mobile,
          mobileOnDemandThresholdBytes: 1024,
        ),
      );
      addTearDown(fixture.dispose);

      final desktopTemp = Directory.systemTemp.createTempSync(
        'blink_priv_relay_76_',
      );
      addTearDown(() {
        if (desktopTemp.existsSync()) {
          try {
            desktopTemp.deleteSync(recursive: true);
          } catch (_) {}
        }
      });
      final desktopVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: desktopTemp,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      final desktopEngine = FileSyncEngine(vault: desktopVault);
      addTearDown(() async {
        await desktopEngine.dispose();
        await desktopVault.close();
      });

      final privMarked = await desktopEngine.writeAndRecordFile(
        osRelPath: '私密/机密图.png',
        bytes: _buildValidPngBytes(extraTextBytes: 1800),
        privacyLevel: PrivacyLevel.private,
        privacySource: FilePrivacySource.folder,
      );
      // Also seed a placeholder whose sync privacy starts normal, then local
      // folder receives `.blink-private` marker to test vault.privacy fallback.
      final folderFallback = await desktopEngine.writeAndRecordFile(
        osRelPath: '加密夹/附件.png',
        bytes: _buildValidPngBytes(extraTextBytes: 1800),
        privacyLevel: PrivacyLevel.normal,
      );

      final directTransport = _ControllableFileSyncTransport(
        remoteEngine: desktopEngine,
        remoteVault: desktopVault,
      );
      await fixture.workspace.sync.fileSyncEngine!.syncWithTransport(
        directTransport,
      );

      // Place local `.blink-private` marker in `加密夹/` and refresh privacy index.
      await fixture.fileVault.privacy.setFolderPrivate('加密夹', isPrivate: true);

      // Relay transport with excludesPrivateOps: false to prove controller
      // enforces `excludePrivateFromRelay` / `blockPrivateRelay` regardless.
      final relayTransport = _ControllableFileSyncTransport(
        remoteEngine: desktopEngine,
        remoteVault: desktopVault,
        isRelayTransport: true,
        excludesPrivateOps: false,
        transportId: 'test:injected-relay',
      );

      // 1. Explicit transport parameter on downloadFileContent.
      final resExplicit = await fixture.workspace.sync.downloadFileContent(
        privMarked.file.fileId,
        transport: relayTransport,
      );
      expect(resExplicit, isNull);
      expect(
        fixture.workspace.sync
            .fileTransferState(privMarked.file.fileId)
            .errorCode,
        BlinkErrorCode.privacyBlocked,
      );
      expect(relayTransport.blobDownloadCalls, 0);
      expect(relayTransport.checkHealthCalls, 0);

      // 2. Attached override / defaultTransport relay.
      fixture.workspace.sync.attachFileSyncTransportOverride(relayTransport);
      final resDefault = await fixture.workspace.sync.downloadFileContent(
        privMarked.file.fileId,
      );
      expect(resDefault, isNull);
      expect(
        fixture.workspace.sync
            .fileTransferState(privMarked.file.fileId)
            .errorCode,
        BlinkErrorCode.privacyBlocked,
      );
      expect(relayTransport.blobDownloadCalls, 0);
      expect(relayTransport.checkHealthCalls, 0);

      // 3. Local `.blink-private` folder privacy fallback blocks relay too.
      final resFolderFallback = await fixture.workspace.sync
          .downloadFileContent(folderFallback.file.fileId);
      expect(resFolderFallback, isNull);
      expect(
        fixture.workspace.sync
            .fileTransferState(folderFallback.file.fileId)
            .errorCode,
        BlinkErrorCode.privacyBlocked,
      );
      expect(relayTransport.blobDownloadCalls, 0);
      expect(relayTransport.checkHealthCalls, 0);
      expect(
        fixture.fileVault.layout.fileOf('私密/机密图.png').existsSync(),
        isFalse,
      );
      expect(
        fixture.fileVault.layout.fileOf('加密夹/附件.png').existsSync(),
        isFalse,
      );
    });

    testWidgets(
      'virtual placeholder folders and actively downloading files disable destructive/path actions in both list drawer and fullscreen opener',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        final desktopTemp = Directory.systemTemp.createTempSync(
          'blink_virtual_dl_76_',
        );
        addTearDown(() {
          if (desktopTemp.existsSync()) {
            try {
              desktopTemp.deleteSync(recursive: true);
            } catch (_) {}
          }
        });

        late FileVault desktopVault;
        late FileSyncEngine desktopEngine;
        late _ControllableFileSyncTransport transport;
        late _MobileTestFixture mobile;
        late String fileId;

        await tester.runAsync(() async {
          desktopVault = await FileVault.create(
            FileVaultConfig(
              vaultDir: desktopTemp,
              expectedChannel: BlinkChannel.blinkDev,
            ),
          );
          desktopEngine = FileSyncEngine(vault: desktopVault);
          final created = await desktopEngine.writeAndRecordFile(
            osRelPath: '虚拟目录/大片.png',
            bytes: _buildValidPngBytes(extraTextBytes: 1800),
          );
          fileId = created.file.fileId;
          transport = _ControllableFileSyncTransport(
            remoteEngine: desktopEngine,
            remoteVault: desktopVault,
          );
          mobile = await _MobileTestFixture.create(
            fileSyncConfig: const FileSyncConfig(
              deviceProfile: FileSyncDeviceProfile.mobile,
              mobileOnDemandThresholdBytes: 1024,
            ),
            fileSyncTransport: transport,
          );
          await mobile.workspace.sync.fileSyncEngine!.syncWithTransport(
            transport,
          );
          await mobile.workspace.fileWorkspace.refreshAll();
        });

        addTearDown(() async {
          final gate = transport.blobDownloadGate;
          if (gate != null && !gate.isCompleted) {
            gate.complete();
          }
          await tester.runAsync(() async {
            await mobile.dispose();
            await desktopEngine.dispose();
            await desktopVault.close();
          });
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: BlinkTheme.day(),
            home: Scaffold(
              body: BlinkMobileFilesPage(
                workspace: mobile.workspace,
                shareAdapter: mobile.shareAdapter,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Long-press virtual folder `虚拟目录` (not present on disk) ->
        //    rename, move, toggle-private, delete must all be disabled.
        expect(
          mobile.fileVault.layout.directoryOf('虚拟目录').existsSync(),
          isFalse,
        );
        await tester.longPress(
          find.byKey(const Key('mobile_folder_item_虚拟目录')),
        );
        await tester.pumpAndSettle();

        expect(
          tester
              .widget<ListTile>(find.byKey(const Key('mobile_action_rename')))
              .enabled,
          isFalse,
        );
        expect(
          tester
              .widget<ListTile>(find.byKey(const Key('mobile_action_move')))
              .enabled,
          isFalse,
        );
        expect(
          tester
              .widget<ListTile>(
                find.byKey(const Key('mobile_action_toggle_private')),
              )
              .enabled,
          isFalse,
        );
        expect(
          tester
              .widget<ListTile>(find.byKey(const Key('mobile_action_delete')))
              .enabled,
          isFalse,
        );
        // Dismiss action sheet.
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // 2. Enter `虚拟目录`, arm download gate, tap placeholder file, start download.
        await tester.tap(find.byKey(const Key('mobile_folder_item_虚拟目录')));
        await tester.pumpAndSettle();

        transport.blobDownloadGate = Completer<void>();
        await tester.tap(find.byKey(const Key('mobile_file_item_虚拟目录/大片.png')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('mobile_placeholder_download_button')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        expect(mobile.workspace.sync.isFileDownloading(fileId), isTrue);

        // 2a. Fullscreen `⋯` sheet disables `移入回收站` while downloading.
        await tester.tap(find.byKey(const Key('mobile_opener_more_button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          tester
              .widget<ListTile>(
                find.byKey(const Key('mobile_opener_action_trash')),
              )
              .enabled,
          isFalse,
        );
        // Dismiss sheet and navigate back to list while download is still in flight.
        await tester.tapAt(const Offset(10, 10));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.tap(find.byKey(const Key('mobile_opener_back_button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // 2b. List long-press sheet disables rename, move, delete while downloading.
        await tester.longPress(
          find.byKey(const Key('mobile_file_item_虚拟目录/大片.png')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          tester
              .widget<ListTile>(find.byKey(const Key('mobile_action_rename')))
              .enabled,
          isFalse,
        );
        expect(
          tester
              .widget<ListTile>(find.byKey(const Key('mobile_action_move')))
              .enabled,
          isFalse,
        );
        expect(
          tester
              .widget<ListTile>(find.byKey(const Key('mobile_action_delete')))
              .enabled,
          isFalse,
        );
        await tester.tapAt(const Offset(10, 10));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        // 2c. Direct SyncController mutation guards also throw conflictPreserved.
        await expectLater(
          mobile.workspace.sync.movePlaceholderFile(
            fileId: fileId,
            newLogicalRelPath: '虚拟目录/改名.png',
          ),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.conflictPreserved,
            ),
          ),
        );
        await expectLater(
          mobile.workspace.sync.deletePlaceholderFile(fileId),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.conflictPreserved,
            ),
          ),
        );

        // Release gate and wait for download completion cleanly.
        transport.blobDownloadGate!.complete();
        await _drainIo(
          tester,
          until: () =>
              mobile.workspace.sync.fileDownloadState(fileId) ==
              FileDownloadState.downloaded,
        );
        expect(
          mobile.fileVault.layout.fileOf('虚拟目录/大片.png').existsSync(),
          isTrue,
        );
        expect(tester.takeException(), isNull);
      },
    );

    test('concurrent attachFileVault and ensureFileVaultAttached preserve latest transport without leaking engines', () async {
      final fixture = await _MobileTestFixture.create();
      addTearDown(fixture.dispose);

      final peerTemp = Directory.systemTemp.createTempSync(
        'blink_concurrent_attach_76_',
      );
      addTearDown(() {
        if (peerTemp.existsSync()) {
          try {
            peerTemp.deleteSync(recursive: true);
          } catch (_) {}
        }
      });
      final peerVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: peerTemp,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      final peerEngine = FileSyncEngine(vault: peerVault);
      addTearDown(() async {
        await peerEngine.dispose();
        await peerVault.close();
      });

      final transportA = _ControllableFileSyncTransport(
        remoteEngine: peerEngine,
        remoteVault: peerVault,
        transportId: 'test:transport-a',
      );
      final transportB = _ControllableFileSyncTransport(
        remoteEngine: peerEngine,
        remoteVault: peerVault,
        transportId: 'test:transport-b',
      );

      final sync = fixture.workspace.sync;
      final vault = fixture.fileVault;

      // Fire overlapping attaches without awaiting between them.
      final f1 = sync.attachFileVault(vault, transport: transportA);
      final f2 = sync.ensureFileVaultAttached(vault);
      final f3 = sync.attachFileVault(vault, transport: transportB);
      final f4 = sync.ensureFileVaultAttached(vault);
      await Future.wait<void>(<Future<void>>[f1, f2, f3, f4]);

      expect(sync.hasOpenFileVault, isTrue);
      expect(sync.fileSyncEngine, isNotNull);
      expect(
        sync.fileSyncEngine!.defaultTransport?.transportId,
        'test:transport-b',
      );

      // Detach cleanly via null attach.
      await sync.attachFileVault(null);
      expect(sync.hasOpenFileVault, isFalse);
      expect(sync.fileSyncEngine, isNull);
    });

    testWidgets(
      'legacy format 1 vault on < 600px preserves legacy 笔记 (nav_notes) mobile bottom nav tab',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
        addTearDown(tester.view.reset);

        final tempRoot = Directory.systemTemp.createTempSync(
          'blink_legacy_m5_76_',
        );
        addTearDown(() {
          if (tempRoot.existsSync()) {
            try {
              tempRoot.deleteSync(recursive: true);
            } catch (_) {}
          }
        });

        late DesktopLifecycleController lifecycle;
        late BlinkWorkspaceController workspace;
        await tester.runAsync(() async {
          final dataRoot = Directory(
            '${tempRoot.path}${Platform.pathSeparator}data',
          )..createSync(recursive: true);
          final paths = BlinkPaths(dataRoot: dataRoot);
          paths.defaultVaultDir.createSync(recursive: true);

          lifecycle = DesktopLifecycleController(
            buildInfo: BlinkBuildInfo.normalized(channel: 'blink-dev'),
            paths: paths,
            settingsStore: DesktopSettingsStore(
              file: paths.desktopSettingsFile,
            ),
            windowAdapter: _NoopWindowAdapter(),
            trayAdapter: _NoopTrayAdapter(),
          );
          await lifecycle.initializeStartup(
            const LaunchOptions(mode: LaunchMode.normal, quiet: true),
          );
          workspace = BlinkWorkspaceController(
            lifecycle: lifecycle,
            filePicker: const NoopBlinkFilePicker(),
            enableMirrorExporter: false,
            preferLegacyFormat1ForNewVault: true,
            isMobilePlatformOverride: true,
          );
          await workspace.initialize();
        });

        addTearDown(() async {
          await tester.runAsync(() async {
            await workspace.flushAndCloseForShutdown();
            workspace.dispose();
            lifecycle.dispose();
          });
        });

        expect(workspace.isLegacyFormat1, isTrue);

        await tester.pumpWidget(
          BlinkApp(controller: lifecycle, workspaceController: workspace),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('mobile_bottom_nav')), findsOneWidget);
        expect(find.byKey(const Key('nav_notes')), findsOneWidget);
        expect(find.byKey(const Key('nav_explorer')), findsNothing);
        expect(find.text('笔记'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
