import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:blink_client/app/blink_app.dart';
import 'package:blink_client/application/external_changes_controller.dart';
import 'package:blink_client/application/vault_agents_doc_generator.dart';
import 'package:blink_client/application/workspace_controller.dart';
import 'package:blink_client/platform/build_info.dart';
import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/file_picker.dart';
import 'package:blink_client/platform/lifecycle.dart';
import 'package:blink_client/platform/os_shell_launcher.dart';
import 'package:blink_client/platform/paths.dart';

import 'test_helpers.dart';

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
  }) async => true;

  @override
  Future<void> recreate() async {}
}

class _FakeFilePicker implements BlinkFilePicker {
  @override
  Future<String?> pickDirectory({String? title}) async => null;

  @override
  Future<String?> pickFileToOpen({String? title}) async => null;

  @override
  Future<String?> pickFileToSave({
    String? title,
    String? suggestedFileName,
  }) async => null;
}

class _TestFixture {
  _TestFixture({
    required this.tempRoot,
    required this.paths,
    required this.lifecycle,
    required this.workspace,
  });

  final Directory tempRoot;
  final BlinkPaths paths;
  final DesktopLifecycleController lifecycle;
  final BlinkWorkspaceController workspace;

  FileVault get fileVault => workspace.fileVault!;

  static Future<_TestFixture> create({
    BlinkNavDestination? initialDestination,
    SettingsCategory initialSettingsCategory = SettingsCategory.general,
    bool createLegacyFormat1 = false,
    bool migrateToFormat2InRollbackWindow = false,
    bool useVaultDirOverride = false,
    NoteEditorMode initialNoteEditorMode = NoteEditorMode.source,
  }) async {
    final tempRoot = Directory.systemTemp.createTempSync('blink_75_test_');
    final dataRoot = Directory('${tempRoot.path}${Platform.pathSeparator}data')
      ..createSync(recursive: true);
    final overrideVaultDir = useVaultDirOverride
        ? (Directory('${tempRoot.path}${Platform.pathSeparator}override_vault')
            ..createSync(recursive: true))
        : null;
    final paths = BlinkPaths(
      dataRoot: dataRoot,
      vaultDirOverride: overrideVaultDir,
    );
    final vaultDir = (overrideVaultDir ?? paths.defaultVaultDir)
      ..createSync(recursive: true);

    if (createLegacyFormat1 || migrateToFormat2InRollbackWindow) {
      const deviceId = '019392a0-0000-7000-8000-000000000750';
      final legacyVault = await VaultManager.open(
        VaultConfig(
          vaultDir: vaultDir,
          expectedChannel: BlinkChannel.blinkDev,
          deviceId: deviceId,
          deviceName: 'Test-Host-75',
          enableMirrorExporter: false,
        ),
      );
      await legacyVault.raw.createEntry(bodyMd: '旧版格式小记内容');
      await legacyVault.raw.createEntry(
        bodyMd: '# 旧版长笔记\n\n迁移前正文',
        entryKind: EntryKind.diary,
      );
      await legacyVault.checkpointAndClose();

      if (migrateToFormat2InRollbackWindow) {
        await const VaultMigrationService().migrate(
          MigrationConfig(
            vaultDir: vaultDir,
            expectedChannel: BlinkChannel.blinkDev,
            localDeviceId: deviceId,
            localDeviceName: 'Test-Host-75',
          ),
        );
      }
    }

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
    final workspace = BlinkWorkspaceController(
      lifecycle: lifecycle,
      filePicker: _FakeFilePicker(),
      shellLauncher: RecordingOsShellLauncher(),
      initialDestination: initialDestination,
      initialSettingsCategory: initialSettingsCategory,
      initialNoteEditorMode: initialNoteEditorMode,
      enableMirrorExporter: false,
      isMobilePlatformOverride: false,
    );
    await workspace.initialize();

    return _TestFixture(
      tempRoot: tempRoot,
      paths: paths,
      lifecycle: lifecycle,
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
  Duration timeout = const Duration(seconds: 15),
  bool Function()? until,
}) => drainRealIo(tester, until: until, timeout: timeout);

void main() {
  const forbiddenJargon = <String>[
    '采集流',
    'BFM',
    '内生柔性待办',
    '单文件夹便携库',
    '开放镜像',
    'VACUUM INTO',
    'FTS5',
  ];

  void expectNoForbiddenJargon(WidgetTester tester, String screenLabel) {
    final texts = tester
        .widgetList<Text>(find.byType(Text))
        .map((w) => w.data ?? w.textSpan?.toPlainText() ?? '')
        .join('\n');
    for (final term in forbiddenJargon) {
      expect(
        texts,
        isNot(contains(term)),
        reason: 'Forbidden UI jargon "$term" leaked on $screenLabel',
      );
    }
  }

  group('M5 #75 External Changes Review, Batch Undo & Bulk Delete Guard', () {
    testWidgets(
      'detects external batch edits, additions, renames, and deletions; previews diffs and supports per-item & batch undo',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_TestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late VaultFileRecord mod1;
        late VaultFileRecord mod2;
        late VaultFileRecord del1;
        late VaultFileRecord mov1;

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          // Seed 12 notes so deleting 1 file stays below the 10% bulk threshold.
          mod1 = await fv.repository.createNote(
            title: '文档A',
            bodyMd: '# 文档A\n原始第一行\n原始第二行\n',
          );
          mod2 = await fv.repository.createNote(
            title: '文档B',
            bodyMd: '# 文档B\n旧正文内容\n',
          );
          del1 = await fv.repository.createNote(
            title: '文档C',
            bodyMd: '# 文档C\n将被外部误删的珍贵正文\n',
          );
          mov1 = await fv.repository.createNote(
            title: '文档D',
            bodyMd: '# 文档D\n改名测试正文\n',
          );
          for (var i = 1; i <= 8; i++) {
            await fv.repository.createNote(
              title: '基线$i',
              bodyMd: '# 基线$i\n内容 $i\n',
            );
          }
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await tester.pumpAndSettle();

        // Initially no unread external changes badge.
        expect(
          find.byKey(const Key('explorer_external_changes_slot')),
          findsNothing,
        );

        // Simulate external AI tool modifying 2 notes, deleting 1 note,
        // creating 1 new note, and renaming 1 note on disk.
        await tester.runAsync(() async {
          final fv = fixture.fileVault;
          await fv.layout
              .fileOf(mod1.osRelPath)
              .writeAsString('# 文档A\n外部改写第一行\n原始第二行\n外部新增行\n');
          await fv.layout
              .fileOf(mod2.osRelPath)
              .writeAsString('# 文档B\n外部改写B\n');
          await fv.layout.fileOf(del1.osRelPath).delete();
          await fv.layout
              .fileOf('笔记/外部新建.md')
              .writeAsString('# 外部新建\n外部程序写入的内容\n');
          await fv.layout
              .fileOf(mov1.osRelPath)
              .rename(fv.layout.absolutePathOf('笔记/文档D-外改名.md'));
          await fv.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('explorer_external_changes_slot'))
              .evaluate()
              .isNotEmpty,
        );

        // Explorer top amber badge shows `外部改动 5`.
        expect(
          find.byKey(const Key('explorer_external_changes_slot')),
          findsOneWidget,
        );
        expect(find.text('外部改动 5'), findsOneWidget);

        // Open External Changes Review dialog.
        await tester.tap(
          find.byKey(const Key('explorer_external_changes_slot')),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('external_changes_dialog')),
        );

        expect(
          find.byKey(const Key('external_changes_dialog')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('external_changes_list')), findsOneWidget);
        expectNoForbiddenJargon(tester, 'external_changes_panel');

        // Select modified doc A and verify line-level diff preview loads.
        await tester.tap(find.byKey(Key('external_change_row_${mod1.fileId}')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('blink_line_diff_list'))
              .evaluate()
              .isNotEmpty,
        );
        expect(find.byKey(const Key('blink_line_diff_list')), findsOneWidget);
        expect(find.textContaining('外部改写第一行'), findsOneWidget);
        expect(find.textContaining('原始第一行'), findsOneWidget);

        // Undo single item (doc A) -> disk restores original content.
        await tester.tap(find.byKey(const Key('external_change_detail_undo')));
        await pumpUntil(
          tester,
          () =>
              fixture.fileVault.layout
                      .fileOf(mod1.osRelPath)
                      .readAsStringSync() ==
                  '# 文档A\n原始第一行\n原始第二行\n' &&
              find
                  .byKey(Key('external_change_row_${mod1.fileId}'))
                  .evaluate()
                  .isEmpty,
        );

        expect(
          fixture.fileVault.layout.fileOf(mod1.osRelPath).readAsStringSync(),
          '# 文档A\n原始第一行\n原始第二行\n',
        );
        expect(
          find.byKey(Key('external_change_row_${mod1.fileId}')),
          findsNothing,
        );

        // Undo deleted item (doc C) -> restored from HistoryStore keeping file_id.
        await tester.tap(
          find.byKey(Key('external_change_undo_${del1.fileId}')),
        );
        await pumpUntil(
          tester,
          () =>
              fixture.fileVault.layout.fileOf(del1.osRelPath).existsSync() &&
              fixture.fileVault.index.byId(del1.fileId)?.isDeleted == false &&
              find
                  .byKey(Key('external_change_undo_${del1.fileId}'))
                  .evaluate()
                  .isEmpty,
        );

        expect(
          fixture.fileVault.layout.fileOf(del1.osRelPath).existsSync(),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.fileOf(del1.osRelPath).readAsStringSync(),
          '# 文档C\n将被外部误删的珍贵正文\n',
        );
        expect(fixture.fileVault.index.byId(del1.fileId)?.isDeleted, isFalse);

        // Batch undo remaining items (mod2, external added, external rename).
        await tester.tap(
          find.byKey(const Key('external_changes_undo_all_button')),
        );
        await pumpUntil(
          tester,
          () =>
              fixture.fileVault.layout
                      .fileOf(mod2.osRelPath)
                      .readAsStringSync() ==
                  '# 文档B\n旧正文内容\n' &&
              !fixture.fileVault.layout.fileOf('笔记/外部新建.md').existsSync() &&
              fixture.fileVault.layout.fileOf(mov1.osRelPath).existsSync(),
        );

        // mod2 restored, external added moved to .blink/trash/ (not lost!), mov1 moved back.
        expect(
          fixture.fileVault.layout.fileOf(mod2.osRelPath).readAsStringSync(),
          '# 文档B\n旧正文内容\n',
        );
        expect(
          fixture.fileVault.layout.fileOf('笔记/外部新建.md').existsSync(),
          isFalse,
        );
        expect(
          fixture.fileVault.trash.listItems().any(
            (t) => t.originalOsRelPath == '笔记/外部新建.md',
          ),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.fileOf(mov1.osRelPath).existsSync(),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.fileOf('笔记/文档D-外改名.md').existsSync(),
          isFalse,
        );

        // Close dialog -> sidebar external changes badge disappears completely.
        await tester.tap(
          find.byKey(const Key('external_changes_close_button')),
        );
        await pumpUntilGone(
          tester,
          find.byKey(const Key('explorer_external_changes_slot')),
        );
        expect(
          find.byKey(const Key('explorer_external_changes_slot')),
          findsNothing,
        );
      },
    );

    test('bulk external delete batch supports restoring all textual files from HistoryStore OR explicit confirmation', () async {
      final fixture = await _TestFixture.create();
      addTearDown(fixture.dispose);

      final fv = fixture.fileVault;
      final ctrl = BlinkExternalChangesController();
      addTearDown(ctrl.dispose);

      final created = <VaultFileRecord>[];
      for (var i = 1; i <= 4; i++) {
        created.add(
          await fv.repository.createNote(
            title: '批量$i',
            bodyMd: '# 批量$i\n重要文本 $i\n',
          ),
        );
      }
      await ctrl.bindVault(fv, fileWorkspace: fixture.workspace.fileWorkspace);

      // Externally delete 2 of 4 files (50% > 10% bulk threshold).
      await fv.layout.fileOf(created[0].osRelPath).delete();
      await fv.layout.fileOf(created[1].osRelPath).delete();
      await ctrl.scanNow();

      expect(ctrl.bulkDeleteBatches, hasLength(1));
      final batchId = ctrl.bulkDeleteBatches.first.batchId;
      expect(ctrl.pendingBulkDeleteFileCount, 2);
      // Not tombstoned before explicit confirmation!
      expect(fv.index.byId(created[0].fileId)!.isDeleted, isFalse);

      // Restore textual files from HistoryStore.
      final restored = await ctrl.restoreBulkDeleteBatchFromHistory(batchId);
      expect(restored.restoredCount, 2);
      expect(restored.unrecoverableCount, 0);
      expect(ctrl.bulkDeleteBatches, isEmpty);
      expect(
        fv.layout.fileOf(created[0].osRelPath).readAsStringSync(),
        '# 批量1\n重要文本 1\n',
      );
      expect(
        fv.layout.fileOf(created[1].osRelPath).readAsStringSync(),
        '# 批量2\n重要文本 2\n',
      );

      // Delete 2 files again and explicitly confirm bulk delete.
      await fv.layout.fileOf(created[2].osRelPath).delete();
      await fv.layout.fileOf(created[3].osRelPath).delete();
      await ctrl.scanNow();
      expect(ctrl.bulkDeleteBatches, hasLength(1));
      final confirmBatchId = ctrl.bulkDeleteBatches.first.batchId;
      final tombstoned = await ctrl.confirmBulkDeleteBatch(confirmBatchId);
      expect(tombstoned, 2);
      expect(ctrl.bulkDeleteBatches, isEmpty);
      expect(fv.index.byId(created[2].fileId)!.isDeleted, isTrue);
      expect(fv.index.byId(created[3].fileId)!.isDeleted, isTrue);
    });
  });

  group('M5 #75 Sticky Privacy Downgrade Review (取消私密 vs 保持私密并写回标记)', () {
    testWidgets(
      'surfaces privacy_review_events and handles both 取消私密 and 保持私密并写回标记',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_TestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late VaultFileRecord privDowngradeNote;
        late VaultFileRecord privKeepNote;
        late VaultFileRecord privBinary;

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          privDowngradeNote = await fv.repository.createNote(
            title: '私密降级测试',
            bodyMd: '# 私密降级测试\n敏感正文\n\n#private\n',
            privacyLocked: true,
          );
          privKeepNote = await fv.repository.createNote(
            title: '私密保留测试',
            bodyMd: '# 私密保留测试\n核心隐私内容\n\n#private\n',
            privacyLocked: true,
          );
          await fv.privacy.setFolderPrivate('私密箱', isPrivate: true);
          final binWrite = await fv.writer.writeBytes(
            '私密箱/证据.bin',
            Uint8List.fromList(<int>[1, 2, 3, 4]),
            origin: RevisionOrigin.app,
          );
          await fv.derivations.deriveFile(binWrite.fileId!);
          privBinary = fv.index.byId(binWrite.fileId!)!;

          // External program strips `#private` from both Markdown notes and
          // moves binary out of `.blink-private` folder.
          await fv.layout
              .fileOf(privDowngradeNote.osRelPath)
              .writeAsString('# 私密降级测试\n敏感正文\n');
          await fv.layout
              .fileOf(privKeepNote.osRelPath)
              .writeAsString('# 私密保留测试\n核心隐私内容\n');
          await fv.layout
              .fileOf(privBinary.osRelPath)
              .rename(fv.layout.absolutePathOf('笔记/证据.bin'));

          await fv.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        // Sticky latch must hold ALL three as private before user decision (`INV-03`).
        expect(
          fixture!.fileVault.privacy
              .getPrivacy(privDowngradeNote.fileId)
              .isPrivate,
          isTrue,
        );
        expect(
          fixture.fileVault.privacy.getPrivacy(privKeepNote.fileId).isPrivate,
          isTrue,
        );
        expect(
          fixture.fileVault.privacy.getPrivacy(privBinary.fileId).isPrivate,
          isTrue,
        );
        expect(fixture.fileVault.privacy.listPendingReviewEvents().length, 3);

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('explorer_external_changes_slot'))
              .evaluate()
              .isNotEmpty,
        );

        // Open External Changes Review dialog via top amber slot.
        await tester.tap(
          find.byKey(const Key('explorer_external_changes_slot')),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('external_privacy_reviews_section')),
        );

        expect(
          find.byKey(const Key('external_privacy_reviews_section')),
          findsOneWidget,
        );

        // 1. Choose `取消私密` for privDowngradeNote (explicit allowPrivacyDowngrade: true).
        await tester.tap(
          find.byKey(
            Key('privacy_review_downgrade_${privDowngradeNote.fileId}'),
          ),
        );
        await pumpUntil(
          tester,
          () => !fixture.fileVault.privacy
              .getPrivacy(privDowngradeNote.fileId)
              .isPrivate,
        );

        expect(
          fixture.fileVault.privacy
              .getPrivacy(privDowngradeNote.fileId)
              .isPrivate,
          isFalse,
        );

        // 2. Choose `保持私密并写回标记` for privKeepNote -> confirms dialog -> appends #private.
        await tester.tap(
          find.byKey(Key('privacy_review_keep_${privKeepNote.fileId}')),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('privacy_writeback_confirm_dialog')),
        );
        expect(
          find.byKey(const Key('privacy_writeback_confirm_dialog')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('privacy_writeback_confirm_button')),
        );
        await pumpUntil(
          tester,
          () =>
              fixture.fileVault.layout
                  .fileOf(privKeepNote.osRelPath)
                  .readAsStringSync()
                  .contains('#private') &&
              find
                  .byKey(Key('privacy_review_keep_${privKeepNote.fileId}'))
                  .evaluate()
                  .isEmpty,
        );

        expect(
          fixture.fileVault.privacy.getPrivacy(privKeepNote.fileId).isPrivate,
          isTrue,
        );
        expect(
          fixture.fileVault.layout
              .fileOf(privKeepNote.osRelPath)
              .readAsStringSync(),
          contains('#private'),
        );

        // 3. Choose `保持私密` for binary moved out of private folder -> remains sticky private.
        await tester.tap(
          find.byKey(Key('privacy_review_keep_${privBinary.fileId}')),
        );
        await pumpUntil(
          tester,
          () => fixture.fileVault.privacy.listPendingReviewEvents().isEmpty,
        );

        final binPriv = fixture.fileVault.privacy.getPrivacy(privBinary.fileId);
        expect(binPriv.isPrivate, isTrue);
        expect(binPriv.source, FilePrivacySource.sticky);
        expect(fixture.fileVault.privacy.listPendingReviewEvents(), isEmpty);
      },
    );
  });

  group('M5 #75 Per-File Version History Panel & Settings Cleanup', () {
    testWidgets(
      'opens history from sidebar right-click and editor more menu, shows diffs, restores without deleting history, and cleans up older-than-N-days retaining latest',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(_TestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late VaultFileRecord note;
        late FileRevision oldestRev;

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          note = await fv.repository.createNote(
            title: '历史演进',
            bodyMd: '# 历史演进\n第一版正文\n',
          );
          await fv.repository.updateMarkdownFile(
            fileId: note.fileId,
            bodyMd: '# 历史演进\n第二版正文\n',
          );
          // External edit creates third revision with origin=external.
          await fv.layout
              .fileOf(note.osRelPath)
              .writeAsString('# 历史演进\n第三版外部正文\n');
          await fv.scanAndDerive();

          final revs = fv.history.listRevisions(note.fileId);
          expect(revs.length, 3);
          oldestRev = revs.last;
          await fixture.workspace.fileWorkspace.refreshAll();
          fixture.workspace.fileWorkspace.openFile(note.fileId);
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('note_editor_more_button')),
        );

        // 1. Open Version History from editor bottom toolbar `⋯ → 历史版本`.
        await tester.tap(find.byKey(const Key('note_editor_more_button')));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('note_editor_history_item')),
        );
        await tester.tap(find.byKey(const Key('note_editor_history_item')));
        await pumpUntil(
          tester,
          () =>
              find
                  .byKey(const Key('file_history_dialog'))
                  .evaluate()
                  .isNotEmpty &&
              find.text('应用').evaluate().isNotEmpty,
        );

        expect(find.byKey(const Key('file_history_dialog')), findsOneWidget);
        expect(find.text('应用'), findsWidgets);
        expect(find.text('外部'), findsWidgets);
        expectNoForbiddenJargon(tester, 'file_history_panel');

        // Select oldest revision and verify line diff vs current disk version.
        await tester.tap(
          find.byKey(Key('file_history_rev_${oldestRev.revisionId}')),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('blink_line_diff_list')),
        );
        expect(find.byKey(const Key('blink_line_diff_list')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('blink_line_diff_list')),
            matching: find.textContaining('第一版正文'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('blink_line_diff_list')),
            matching: find.textContaining('第三版外部正文'),
          ),
          findsOneWidget,
        );

        // Restore oldest revision -> writes NEW revision (count 3 -> 4), NEVER deletes old history!
        await tester.tap(find.byKey(const Key('file_history_restore_button')));
        await pumpUntil(
          tester,
          () =>
              fixture.fileVault.history.listRevisions(note.fileId).length == 4,
        );

        final revsAfterRestore = fixture.fileVault.history.listRevisions(
          note.fileId,
        );
        expect(revsAfterRestore.length, 4);
        expect(
          revsAfterRestore.any((r) => r.revisionId == oldestRev.revisionId),
          isTrue,
        );
        expect(
          fixture.fileVault.layout.fileOf(note.osRelPath).readAsStringSync(),
          '# 历史演进\n第一版正文\n',
        );

        await tester.tap(find.byKey(const Key('file_history_close_button')));
        await pumpUntilGone(
          tester,
          find.byKey(const Key('file_history_dialog')),
        );

        // 2. Also verify sidebar right-click `历史版本` opens the history dialog.
        fixture.workspace.fileWorkspace.explorer.expandFolder('笔记');
        final rowFinder = find.byKey(Key('file_tree_row_${note.osRelPath}'));
        await pumpUntilFound(tester, rowFinder);
        expect(rowFinder, findsOneWidget);
        await tester.tap(rowFinder, buttons: kSecondaryMouseButton);
        await pumpUntilFound(tester, find.byKey(const Key('tree_ctx_history')));
        expect(find.byKey(const Key('tree_ctx_history')), findsOneWidget);
        await tester.tap(find.byKey(const Key('tree_ctx_history')));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('file_history_dialog')),
        );
        expect(find.byKey(const Key('file_history_dialog')), findsOneWidget);
        await tester.tap(find.byKey(const Key('file_history_close_button')));
        await pumpUntilGone(
          tester,
          find.byKey(const Key('file_history_dialog')),
        );

        // 3. Backdate old revisions in DB (plus an old single-revision file) and
        //    verify Settings → 文件与文件夹 cleanup prunes old revisions while
        //    ALWAYS retaining every file's latest revision!
        late VaultFileRecord singleOldRevNote;
        await tester.runAsync(() async {
          final fv = fixture.fileVault;
          singleOldRevNote = await fv.repository.createNote(
            title: '单版本旧文档',
            bodyMd: '# 单版本旧文档\n唯一历史版本必须保留\n',
          );
          final oldIso = DateTime.now()
              .toUtc()
              .subtract(const Duration(days: 60))
              .toIso8601String();
          final noteRevs = fv.history.listRevisions(note.fileId);
          // Backdate the 3 older revisions of `note` AND the only revision of `singleOldRevNote`.
          fv.writeTransaction<void>((tx) {
            for (var i = 1; i < noteRevs.length; i++) {
              tx.execute(
                'UPDATE file_revisions SET seen_at = ? WHERE revision_id = ?',
                <Object?>[oldIso, noteRevs[i].revisionId],
              );
            }
            tx.execute(
              'UPDATE file_revisions SET seen_at = ? WHERE file_id = ?',
              <Object?>[oldIso, singleOldRevNote.fileId],
            );
          });
        });

        fixture.workspace.openSettingsCategory(
          SettingsCategory.filesAndFolders,
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('settings_history_section')),
        );

        expect(
          find.byKey(const Key('settings_history_section')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('settings_history_usage_text')),
          findsOneWidget,
        );

        await tester.ensureVisible(
          find.byKey(const Key('settings_history_cleanup_button')),
        );
        await tester.tap(
          find.byKey(const Key('settings_history_cleanup_button')),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('history_cleanup_confirm_dialog')),
        );
        expect(
          find.byKey(const Key('history_cleanup_confirm_dialog')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('history_cleanup_confirm_button')),
        );
        await pumpUntil(
          tester,
          () =>
              fixture.fileVault.history.listRevisions(note.fileId).length == 1,
        );

        // `note` keeps its latest revision (old 3 pruned); `singleOldRevNote` keeps its ONLY revision!
        expect(fixture.fileVault.history.listRevisions(note.fileId).length, 1);
        expect(
          fixture.fileVault.history
              .listRevisions(singleOldRevNote.fileId)
              .length,
          1,
        );
      },
    );
  });

  group('M5 #75 Open File External Modification (Clean Silent Reload & Dirty 3-Way Banner)', () {
    testWidgets(
      'clean editor silently reloads external edit and shows bottom notice 已载入外部修改',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () =>
              _TestFixture.create(initialNoteEditorMode: NoteEditorMode.source),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late VaultFileRecord note;
        await tester.runAsync(() async {
          note = await fixture!.fileVault.repository.createNote(
            title: '静默重载测试',
            bodyMd: '# 初始内容\n原始正文\n',
          );
          await fixture.workspace.fileWorkspace.refreshAll();
          fixture.workspace.fileWorkspace.openFile(note.fileId);
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('note_source_input')),
        );

        expect(
          find.byKey(const Key('editor_external_reload_notice')),
          findsNothing,
        );

        // External edit while editor has NO unsaved changes.
        await tester.runAsync(() async {
          await fixture.fileVault.layout
              .fileOf(note.osRelPath)
              .writeAsString('# 外部新标题\n外部程序写入的新正文\n');
          await fixture.fileVault.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('editor_external_reload_notice'))
              .evaluate()
              .isNotEmpty,
        );

        expect(
          find.byKey(const Key('editor_external_reload_notice')),
          findsOneWidget,
        );
        expect(find.text('已载入外部修改'), findsOneWidget);
        expect(
          find.byKey(const Key('external_modify_conflict_banner')),
          findsNothing,
        );
        final tf = tester.widget<TextField>(
          find.byKey(const Key('note_source_input')),
        );
        expect(tf.controller!.text, '# 外部新标题\n外部程序写入的新正文\n');
      },
    );

    testWidgets(
      'dirty editor shows amber conflict banner with 对比, 保留我的版本 (sibling conflict copy), and 采用外部版本 (saves local edits to history)',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () =>
              _TestFixture.create(initialNoteEditorMode: NoteEditorMode.source),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late VaultFileRecord noteKeep;
        late VaultFileRecord noteAdopt;
        await tester.runAsync(() async {
          noteKeep = await fixture!.fileVault.repository.createNote(
            title: '冲突保留我的',
            bodyMd: '# 冲突保留我的\n基线正文\n',
          );
          noteAdopt = await fixture.fileVault.repository.createNote(
            title: '冲突采用外部',
            bodyMd: '# 冲突采用外部\n基线正文\n',
          );
          await fixture.workspace.fileWorkspace.refreshAll();
          fixture.workspace.fileWorkspace.openFile(noteKeep.fileId);
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('note_source_input')),
        );

        // --- Branch A: Keep Mine (`保留我的版本`) + Compare (`对比`) ---
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '# 冲突保留我的\n本地未保存的编辑\n',
        );
        await tester.pump(const Duration(milliseconds: 50));

        // External write happens before 600ms auto-save fires.
        await tester.runAsync(() async {
          await fixture.fileVault.layout
              .fileOf(noteKeep.osRelPath)
              .writeAsString('# 冲突保留我的\n外部工具写盘的版本\n');
          await fixture.fileVault.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('external_modify_conflict_banner'))
              .evaluate()
              .isNotEmpty,
        );

        expect(
          find.byKey(const Key('external_modify_conflict_banner')),
          findsOneWidget,
        );

        // Open `对比` diff dialog and verify both local & external lines appear.
        await tester.tap(
          find.byKey(const Key('external_modify_compare_button')),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('external_modify_compare_dialog')),
        );
        expect(
          find.byKey(const Key('external_modify_compare_dialog')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('external_modify_compare_dialog')),
            matching: find.textContaining('本地未保存的编辑'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('external_modify_compare_dialog')),
            matching: find.textContaining('外部工具写盘的版本'),
          ),
          findsOneWidget,
        );

        // Choose `保留我的版本` from compare dialog -> original keeps local text,
        // sibling conflict copy holds external text.
        await tester.tap(
          find.byKey(const Key('external_modify_dialog_keep_mine')),
        );
        await pumpUntil(
          tester,
          () =>
              find
                  .byKey(const Key('external_modify_conflict_banner'))
                  .evaluate()
                  .isEmpty &&
              fixture.fileVault.index
                  .activeUnder('笔记')
                  .any((r) => r.osRelPath.contains('冲突副本')),
        );

        expect(
          find.byKey(const Key('external_modify_conflict_banner')),
          findsNothing,
        );
        expect(
          fixture.fileVault.layout
              .fileOf(noteKeep.osRelPath)
              .readAsStringSync(),
          '# 冲突保留我的\n本地未保存的编辑\n',
        );
        final siblingConflicts = fixture.fileVault.index
            .activeUnder('笔记')
            .where((r) => r.osRelPath.contains('冲突副本'))
            .toList();
        expect(siblingConflicts, hasLength(1));
        expect(
          fixture.fileVault.layout
              .fileOf(siblingConflicts.first.osRelPath)
              .readAsStringSync(),
          '# 冲突保留我的\n外部工具写盘的版本\n',
        );

        // --- Branch B: Adopt External (`采用外部版本`) ---
        fixture.workspace.fileWorkspace.openFile(noteAdopt.fileId);
        await pumpUntil(
          tester,
          () => tester
              .widget<TextField>(find.byKey(const Key('note_source_input')))
              .controller!
              .text
              .contains('冲突采用外部'),
        );

        const unsavedLocalText = '# 冲突采用外部\n将被记入历史的本地编辑\n';
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          unsavedLocalText,
        );
        await tester.pump(const Duration(milliseconds: 50));

        await tester.runAsync(() async {
          await fixture.fileVault.layout
              .fileOf(noteAdopt.osRelPath)
              .writeAsString('# 冲突采用外部\n磁盘最新外部版本\n');
          await fixture.fileVault.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('external_modify_conflict_banner'))
              .evaluate()
              .isNotEmpty,
        );

        await tester.tap(
          find.byKey(const Key('external_modify_adopt_external_button')),
        );
        await pumpUntil(
          tester,
          () =>
              find
                  .byKey(const Key('external_modify_conflict_banner'))
                  .evaluate()
                  .isEmpty &&
              tester
                      .widget<TextField>(
                        find.byKey(const Key('note_source_input')),
                      )
                      .controller!
                      .text ==
                  '# 冲突采用外部\n磁盘最新外部版本\n',
        );

        expect(
          find.byKey(const Key('external_modify_conflict_banner')),
          findsNothing,
        );
        final adoptedField = tester.widget<TextField>(
          find.byKey(const Key('note_source_input')),
        );
        expect(adoptedField.controller!.text, '# 冲突采用外部\n磁盘最新外部版本\n');

        // Verify the discarded unsaved local edit was recorded in HistoryStore!
        final expectedLocalSha = sha256OfBytes(
          Uint8List.fromList(utf8.encode(unsavedLocalText)),
        );
        final adoptRevs = fixture.fileVault.history.listRevisions(
          noteAdopt.fileId,
        );
        expect(adoptRevs.any((r) => r.sha256 == expectedLocalSha), isTrue);
        final restoredLocalBytes = await tester.runAsync(
          () => fixture.fileVault.history.readContent(expectedLocalSha),
        );
        expect(utf8.decode(restoredLocalBytes!), unsavedLocalText);
      },
    );
  });

  group('M5 #75 Vault AGENTS.md Generator (Confirmation Dialog & Zero Privacy Leak)', () {
    testWidgets(
      'requires privacy confirmation dialog before writing AGENTS.md and guarantees zero user content, tags, or private filenames',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _TestFixture.create(
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.filesAndFolders,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        const secretNoteBody = '绝密财务密码_UNIQUE_BODY_9911';
        const secretTag = '#secret_tag_8822';
        const secretFileName = '绝密私人日记_7733';

        await tester.runAsync(() async {
          final fv = fixture!.fileVault;
          await fv.repository.createNote(
            title: secretFileName,
            bodyMd:
                '# $secretFileName\n$secretNoteBody\n$secretTag\n#private\n',
            privacyLocked: true,
          );
          await fv.privacy.setFolderPrivate('绝密文件夹_6644', isPrivate: true);
          await fv.repository.createNote(
            title: '普通公开笔记_5555',
            bodyMd: '# 普通公开笔记_5555\n普通内容_XYZ #public_tag_4444\n',
          );
          fixture.lifecycle.updateFileFolderSettings(
            blinksFolder: '闪念日志',
            defaultNotesFolder: '长文笔记',
            attachmentsFolder: '资料附件',
            attachmentPlacement: AttachmentPlacement.noteSubfolder,
          );
          await fixture.workspace.fileWorkspace.refreshAll();
        });

        final agentsFile = File(
          fixture!.fileVault.layout.absolutePathOf('AGENTS.md'),
        );
        expect(agentsFile.existsSync(), isFalse);

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('settings_generate_agents_md_button')),
        );

        await tester.ensureVisible(
          find.byKey(const Key('settings_generate_agents_md_button')),
        );
        await tester.tap(
          find.byKey(const Key('settings_generate_agents_md_button')),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('generate_agents_md_dialog')),
        );

        // Confirmation dialog must appear with explicit external-AI privacy warning.
        expect(
          find.byKey(const Key('generate_agents_md_dialog')),
          findsOneWidget,
        );
        expect(find.textContaining('私密文件均会被直接读取此目录的外部 AI 看到'), findsOneWidget);
        expectNoForbiddenJargon(tester, 'generate_agents_md_dialog');

        // Canceling must NOT create AGENTS.md.
        await tester.tap(
          find.byKey(const Key('generate_agents_md_cancel_button')),
        );
        await pumpUntilGone(
          tester,
          find.byKey(const Key('generate_agents_md_dialog')),
        );
        expect(agentsFile.existsSync(), isFalse);

        // Confirming writes AGENTS.md atomically.
        await tester.tap(
          find.byKey(const Key('settings_generate_agents_md_button')),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('generate_agents_md_confirm_button')),
        );
        await tester.tap(
          find.byKey(const Key('generate_agents_md_confirm_button')),
        );
        await pumpUntil(tester, () => agentsFile.existsSync());

        expect(agentsFile.existsSync(), isTrue);
        final generated = agentsFile.readAsStringSync();

        // Must reflect active folder/link settings and core rules.
        expect(generated, contains('闪念日志'));
        expect(generated, contains('长文笔记'));
        expect(generated, contains('笔记所在目录下的'));
        expect(generated, contains('[['));
        expect(generated, contains('#private'));
        expect(generated, contains('.blink/'));
        expect(generated, contains('提案'));

        // Hard privacy invariant: ZERO user note content, tag stats, or private filenames!
        expect(generated, isNot(contains(secretNoteBody)));
        expect(generated, isNot(contains(secretTag)));
        expect(generated, isNot(contains(secretFileName)));
        expect(generated, isNot(contains('绝密文件夹_6644')));
        expect(generated, isNot(contains('普通公开笔记_5555')));
        expect(generated, isNot(contains('public_tag_4444')));
        expect(
          generated,
          VaultAgentsDocGenerator.renderTemplate(
            fixture.lifecycle.settings.fileVaultFolders,
          ),
        );
      },
    );
  });

  group('M5 #75 Desktop Shell & Settings Entry for #71 Migration / 30-Day Rollback', () {
    testWidgets(
      'format 1 vault exposes desktop migration entry in rail, explorer, and settings and opens BlinkMigrationPage',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _TestFixture.create(
            createLegacyFormat1: true,
            initialDestination: BlinkNavDestination.explorer,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        expect(fixture!.workspace.requiresMigration, isTrue);

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('desktop_rail_migration_entry')),
        );

        expect(
          find.byKey(const Key('desktop_rail_migration_entry')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('legacy_sidebar_open_migration_button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('desktop_legacy_explorer_migration_bar')),
          findsOneWidget,
        );

        // Open BlinkMigrationPage from desktop rail entry.
        await tester.tap(find.byKey(const Key('desktop_rail_migration_entry')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('migration_run_dry_run_btn'))
              .evaluate()
              .isNotEmpty,
        );
        expect(find.byKey(const Key('migration_page_dialog')), findsOneWidget);
        expect(
          find.byKey(const Key('migration_run_dry_run_btn')),
          findsOneWidget,
        );

        // Close migration dialog and verify Settings → 存储与备份 also mounts entry.
        await tester.tap(find.byTooltip('关闭'));
        await pumpUntilGone(
          tester,
          find.byKey(const Key('migration_run_dry_run_btn')),
        );

        fixture.workspace.openSettingsCategory(SettingsCategory.storage);
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('settings_migration_entry_card'))
              .evaluate()
              .isNotEmpty,
        );
        expect(
          find.byKey(const Key('settings_migration_entry_card')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('settings_open_migration_button')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'format 2 vault inside 30-day rollback window exposes rollback entry in desktop rail and Settings -> 存储与备份',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _TestFixture.create(
            migrateToFormat2InRollbackWindow: true,
            initialDestination: BlinkNavDestination.settings,
            initialSettingsCategory: SettingsCategory.storage,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        expect(fixture!.workspace.isFileNativeMode, isTrue);
        expect(fixture.workspace.requiresMigration, isFalse);

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('settings_migration_entry_card'))
              .evaluate()
              .isNotEmpty,
        );

        expect(
          find.byKey(const Key('desktop_rail_migration_entry')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('settings_migration_entry_card')),
          findsOneWidget,
        );
        expect(find.text('迁移 30 天回滚窗口与旧档管理'), findsOneWidget);
        expect(find.textContaining('约剩余'), findsOneWidget);

        await tester.ensureVisible(
          find.byKey(const Key('settings_open_migration_button')),
        );
        await tester.tap(
          find.byKey(const Key('settings_open_migration_button')),
        );
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('migration_rollback_card'))
              .evaluate()
              .isNotEmpty,
        );
        expect(
          find.byKey(const Key('migration_rollback_card')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('migration_rollback_btn')), findsOneWidget);
      },
    );

    testWidgets(
      'P0 regression (#89): switching module (dispose) or switching file (didUpdateWidget) during active external conflict preserves unsaved edits in sticky-private conflict copy',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _TestFixture.create(
            initialDestination: BlinkNavDestination.explorer,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        late VaultFileRecord privateA;
        late VaultFileRecord privateB;
        late VaultFileRecord otherNote;
        await tester.runAsync(() async {
          privateA = await fixture!.fileVault.repository.createNote(
            title: '私密冲突切换模块',
            bodyMd: '# 私密冲突切换模块\n初始私密内容\n',
          );
          privateB = await fixture.fileVault.repository.createNote(
            title: '私密冲突切换文件',
            bodyMd: '# 私密冲突切换文件\n初始私密正文\n',
          );
          otherNote = await fixture.fileVault.repository.createNote(
            title: '普通目标笔记',
            bodyMd: '# 普通目标笔记\n正常正文\n',
          );
          // Make privateA and privateB sticky-private WITHOUT `#private` in
          // body text so only explicit `forcePrivateSticky: true` preserves
          // privacy on their conflict copies.
          await fixture.fileVault.writer.writeString(
            privateA.osRelPath,
            '# 私密冲突切换模块\n初始私密内容\n',
            origin: RevisionOrigin.app,
          );
          await fixture.fileVault.derivations.deriveFile(
            privateA.fileId,
            content: '# 私密冲突切换模块\n初始私密内容\n',
            forcePrivateSticky: true,
          );
          await fixture.fileVault.writer.writeString(
            privateB.osRelPath,
            '# 私密冲突切换文件\n初始私密正文\n',
            origin: RevisionOrigin.app,
          );
          await fixture.fileVault.derivations.deriveFile(
            privateB.fileId,
            content: '# 私密冲突切换文件\n初始私密正文\n',
            forcePrivateSticky: true,
          );
          await fixture.workspace.fileWorkspace.refreshAll();
          fixture.workspace.fileWorkspace.openFile(
            privateA.fileId,
            activate: true,
          );
        });

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture!.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await pumpUntil(
          tester,
          () =>
              find
                  .byKey(const Key('note_source_input'))
                  .evaluate()
                  .isNotEmpty &&
              (tester
                      .widget<TextField>(
                        find.byKey(const Key('note_source_input')),
                      )
                      .controller
                      ?.text
                      .contains('私密冲突切换模块') ??
                  false),
        );

        // 1. Dirty local edit on privateA, then external write -> conflict banner.
        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '# 私密冲突切换模块\n本地未保存模块切换编辑\n',
        );
        await tester.pump();

        await tester.runAsync(() async {
          fixture.fileVault.layout
              .fileOf(privateA.osRelPath)
              .writeAsStringSync('# 私密冲突切换模块\n外部磁盘改写A\n');
          await fixture.fileVault.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('external_modify_conflict_banner'))
              .evaluate()
              .isNotEmpty,
        );

        // Switch left-rail module to Settings WITHOUT resolving banner -> dispose().
        await tester.tap(find.byKey(const Key('nav_settings')));
        await pumpUntil(
          tester,
          () =>
              fixture.workspace.fileWorkspace.allNotes.any(
                (n) =>
                    n.record.osRelPath.contains('私密冲突切换模块') &&
                    n.record.osRelPath.contains('冲突副本') &&
                    n.isPrivate,
              ) &&
              (fixture.workspace.fileWorkspace.activeToast?.message.contains(
                    '私密冲突切换模块',
                  ) ??
                  false),
        );

        // Original external file stays untouched; conflict copy holds local edit
        // AND inherits sticky privacy (`INV-01` + `INV-03`).
        expect(
          fixture.fileVault.layout
              .fileOf(privateA.osRelPath)
              .readAsStringSync(),
          '# 私密冲突切换模块\n外部磁盘改写A\n',
        );
        final copiesA = fixture.fileVault.index
            .activeUnder('笔记')
            .where(
              (r) =>
                  r.osRelPath.contains('私密冲突切换模块') &&
                  r.osRelPath.contains('冲突副本'),
            )
            .toList();
        expect(copiesA, hasLength(1));
        expect(
          fixture.fileVault.layout
              .fileOf(copiesA.first.osRelPath)
              .readAsStringSync(),
          '# 私密冲突切换模块\n本地未保存模块切换编辑\n',
        );
        expect(
          fixture.fileVault.privacy.getPrivacy(copiesA.first.fileId).isPrivate,
          isTrue,
        );

        // 2. Return to explorer, open privateB, trigger conflict, then switch
        //    to otherNote (`didUpdateWidget`) without resolving banner.
        await tester.tap(find.byKey(const Key('nav_explorer')));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('note_source_input')),
        );
        fixture.workspace.fileWorkspace.openFile(
          privateB.fileId,
          activate: true,
        );
        await pumpUntil(
          tester,
          () =>
              find
                  .byKey(const Key('note_source_input'))
                  .evaluate()
                  .isNotEmpty &&
              (tester
                      .widget<TextField>(
                        find.byKey(const Key('note_source_input')),
                      )
                      .controller
                      ?.text
                      .contains('私密冲突切换文件') ??
                  false),
        );

        await tester.enterText(
          find.byKey(const Key('note_source_input')),
          '# 私密冲突切换文件\n本地未保存切文件编辑\n',
        );
        await tester.pump();

        await tester.runAsync(() async {
          fixture.fileVault.layout
              .fileOf(privateB.osRelPath)
              .writeAsStringSync('# 私密冲突切换文件\n外部磁盘改写B\n');
          await fixture.fileVault.scanAndDerive();
          await fixture.workspace.fileWorkspace.refreshAll();
        });
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('external_modify_conflict_banner'))
              .evaluate()
              .isNotEmpty,
        );

        fixture.workspace.fileWorkspace.openFile(
          otherNote.fileId,
          activate: true,
        );
        await pumpUntil(
          tester,
          () =>
              fixture.workspace.fileWorkspace.allNotes.any(
                (n) =>
                    n.record.osRelPath.contains('私密冲突切换文件') &&
                    n.record.osRelPath.contains('冲突副本') &&
                    n.isPrivate,
              ) &&
              (fixture.workspace.fileWorkspace.activeToast?.message.contains(
                    '私密冲突切换文件',
                  ) ??
                  false),
        );

        expect(
          fixture.fileVault.layout
              .fileOf(privateB.osRelPath)
              .readAsStringSync(),
          '# 私密冲突切换文件\n外部磁盘改写B\n',
        );
        final copiesB = fixture.fileVault.index
            .activeUnder('笔记')
            .where(
              (r) =>
                  r.osRelPath.contains('私密冲突切换文件') &&
                  r.osRelPath.contains('冲突副本'),
            )
            .toList();
        expect(copiesB, hasLength(1));
        expect(
          fixture.fileVault.layout
              .fileOf(copiesB.first.osRelPath)
              .readAsStringSync(),
          '# 私密冲突切换文件\n本地未保存切文件编辑\n',
        );
        expect(
          fixture.fileVault.privacy.getPrivacy(copiesB.first.fileId).isPrivate,
          isTrue,
        );
      },
    );

    testWidgets(
      'P1 regression (#89): mixed bulk external delete restore keeps unrecoverable binaries pending and deduplicates occupied paths without overwriting new files',
      (WidgetTester tester) async {
        final fixture = await tester.runAsync(_TestFixture.create);
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        final controller = BlinkExternalChangesController();
        addTearDown(controller.dispose);

        final binFileIds = <String>[];
        await tester.runAsync(() async {
          await controller.bindVault(
            fixture!.fileVault,
            fileWorkspace: fixture.workspace.fileWorkspace,
          );
          for (var i = 0; i < 18; i++) {
            final res = await fixture.fileVault.writer.writeString(
              '笔记/混合批量_$i.md',
              '# 混合批量 $i\n原始文本内容 $i\n',
              origin: RevisionOrigin.app,
            );
            if (res.fileId != null) {
              await fixture.fileVault.derivations.deriveFile(res.fileId!);
            }
          }
          for (var i = 0; i < 4; i++) {
            final binFile = fixture.fileVault.layout.fileOf('附件/媒体_$i.bin');
            binFile.parent.createSync(recursive: true);
            binFile.writeAsBytesSync(<int>[0x89, 0x50, 0x4E, i]);
          }
          await fixture.fileVault.scanAndDerive();
          for (final rec in fixture.fileVault.index.activeUnder('附件')) {
            if (rec.osRelPath.endsWith('.bin')) {
              binFileIds.add(rec.fileId);
            }
          }
          controller.refreshFromVault();

          // Externally delete all 22 files -> triggers bulk delete batch (>20).
          for (var i = 0; i < 18; i++) {
            fixture.fileVault.layout.fileOf('笔记/混合批量_$i.md').deleteSync();
          }
          for (var i = 0; i < 4; i++) {
            fixture.fileVault.layout.fileOf('附件/媒体_$i.bin').deleteSync();
          }
          await fixture.fileVault.scanAndDerive();
          controller.refreshFromVault();
        });

        expect(binFileIds, hasLength(4));
        expect(controller.bulkDeleteBatches, hasLength(1));
        final batchId = controller.bulkDeleteBatches.first.batchId;
        expect(controller.bulkDeleteBatches.first.items.length, 22);

        // User creates a brand-new file at `笔记/混合批量_0.md` before restoring.
        await tester.runAsync(() async {
          fixture!.fileVault.layout
              .fileOf('笔记/混合批量_0.md')
              .writeAsStringSync('# 全新文件\n绝不能被恢复覆盖\n');
        });

        final summary = (await tester.runAsync(
          () => controller.restoreBulkDeleteBatchFromHistory(batchId),
        ))!;
        expect(summary.restoredCount, 18);
        expect(summary.unrecoverableCount, 4);

        // 1. Newly created file at occupied path MUST remain untouched, and
        //    recovered history written to a deduplicated sibling path.
        expect(
          fixture!.fileVault.layout.fileOf('笔记/混合批量_0.md').readAsStringSync(),
          '# 全新文件\n绝不能被恢复覆盖\n',
        );
        final dedupedMatches = fixture.fileVault.layout
            .directoryOf('笔记')
            .listSync()
            .whereType<File>()
            .where((f) {
              final name = f.uri.pathSegments.last;
              return name.startsWith('混合批量_0') && name != '混合批量_0.md';
            })
            .toList();
        expect(dedupedMatches, hasLength(1));
        expect(dedupedMatches.first.readAsStringSync(), '# 混合批量 0\n原始文本内容 0\n');

        // 2. Unrecoverable 4 binary files MUST stay in pending_external_deletes
        //    and NOT be silently tombstoned by a subsequent scan.
        expect(controller.bulkDeleteBatches, hasLength(1));
        expect(controller.bulkDeleteBatches.first.items.length, 4);

        await tester.runAsync(() async {
          await fixture.fileVault.scanAndDerive();
        });
        for (final binId in binFileIds) {
          final rec = fixture.fileVault.index.byId(binId);
          expect(rec, isNotNull);
          expect(rec!.isDeleted, isFalse);
        }
      },
    );

    testWidgets(
      'P1 regression (#89): showBlinkMigrationDialog hot-switches format 1 -> format 2 -> rollback format 1 cleanly even under BLINK_VAULT_DIR override',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 820);
        addTearDown(tester.view.reset);

        final fixture = await tester.runAsync(
          () => _TestFixture.create(
            createLegacyFormat1: true,
            useVaultDirOverride: true,
            initialDestination: BlinkNavDestination.notes,
          ),
        );
        addTearDown(() async => tester.runAsync(fixture!.dispose));

        expect(fixture!.paths.hasVaultDirOverride, isTrue);
        expect(fixture.workspace.hasOpenVault, isTrue);
        expect(fixture.workspace.isLegacyFormat1, isTrue);
        expect(fixture.workspace.requiresMigration, isTrue);

        await tester.pumpWidget(
          BlinkApp(
            controller: fixture.lifecycle,
            workspaceController: fixture.workspace,
          ),
        );
        await pumpUntilFound(
          tester,
          find.byKey(const Key('desktop_rail_migration_entry')),
        );

        // Open migration dialog from desktop left rail.
        await tester.tap(find.byKey(const Key('desktop_rail_migration_entry')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('migration_run_dry_run_btn'))
              .evaluate()
              .isNotEmpty,
        );

        // Step 1: Dry-run rehearsal.
        await tester.tap(find.byKey(const Key('migration_run_dry_run_btn')));
        await _drainIo(
          tester,
          until: () => find
              .byKey(const Key('migration_start_btn'))
              .evaluate()
              .isNotEmpty,
        );

        // Step 2: Confirm and execute format 1 -> format 2 migration.
        await tester.ensureVisible(
          find.byKey(const Key('migration_start_btn')),
        );
        await tester.tap(find.byKey(const Key('migration_start_btn')));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('migration_confirm_execute_dialog_btn')),
        );
        await tester.tap(
          find.byKey(const Key('migration_confirm_execute_dialog_btn')),
        );
        await _drainIo(
          tester,
          until: () =>
              fixture.workspace.isFileNativeMode &&
              find
                  .byKey(const Key('migration_rollback_btn'))
                  .evaluate()
                  .isNotEmpty,
        );

        // Workspace MUST have hot-reopened in format 2 under BLINK_VAULT_DIR
        // without touching customVaultPath!
        expect(
          fixture.workspace.hasOpenVault,
          isTrue,
          reason:
              'vaultError=${fixture.workspace.vaultErrorMessage} banner=${fixture.workspace.bannerMessage}',
        );
        expect(fixture.workspace.isFileNativeMode, isTrue);
        expect(fixture.workspace.requiresMigration, isFalse);
        expect(fixture.lifecycle.settings.customVaultPath, isNull);
        expect(
          fixture.workspace.fileVault!.index
              .activeUnder('')
              .where((r) => r.kind == VaultFileKind.markdown)
              .isNotEmpty,
          isTrue,
        );

        // Step 3: Execute 30-day rollback inside the same dialog -> format 1.
        await tester.ensureVisible(
          find.byKey(const Key('migration_rollback_btn')),
        );
        await tester.tap(find.byKey(const Key('migration_rollback_btn')));
        await pumpUntilFound(
          tester,
          find.byKey(const Key('migration_confirm_rollback_dialog_btn')),
        );
        await tester.tap(
          find.byKey(const Key('migration_confirm_rollback_dialog_btn')),
        );
        await _drainIo(
          tester,
          until: () =>
              fixture.workspace.isLegacyFormat1 &&
              find
                  .byKey(const Key('migration_run_dry_run_btn'))
                  .evaluate()
                  .isNotEmpty,
        );

        // Workspace MUST have hot-reopened back into format 1 cleanly!
        expect(
          fixture.workspace.hasOpenVault,
          isTrue,
          reason:
              'vaultError=${fixture.workspace.vaultErrorMessage} banner=${fixture.workspace.bannerMessage}',
        );
        expect(fixture.workspace.isLegacyFormat1, isTrue);
        expect(fixture.workspace.requiresMigration, isTrue);
        expect(fixture.lifecycle.settings.customVaultPath, isNull);
        expect(fixture.workspace.vault, isNotNull);
        expect(fixture.workspace.vault!.isOpen, isTrue);
      },
    );
  });
}
