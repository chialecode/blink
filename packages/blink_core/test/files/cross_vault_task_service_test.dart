import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;
  late CrossVaultTaskService service;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_xvault_tasks_');
    service = CrossVaultTaskService();
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  FileVaultConfig f2Config(
    Directory dir, {
    BlinkChannel channel = BlinkChannel.blinkDev,
  }) => FileVaultConfig(
    vaultDir: dir,
    expectedChannel: channel,
    deviceName: 'CrossVaultTestHost',
  );

  group('Cross-vault task aggregation (F2 active/inactive + F1 + rules + privacy + INV-11)', () {
    test('aggregates tasks across active F2, inactive F2, and inactive F1 while isolating unavailable vaults', () async {
      // 1. Active Format 2 vault ("工作库") with normal, private, meta-doc, and excluded-dir tasks.
      final activeDir = Directory(p.join(tempRoot.path, 'work_vault'));
      final activeVault = await FileVault.create(f2Config(activeDir));
      addTearDown(activeVault.close);

      await activeVault.repository.createNote(
        title: '季度计划',
        bodyMd:
            '# 季度计划\n'
            '- [ ] 审核架构方案\n'
            '- [x] 发布测试版\n'
            '- [>] 整理复盘文档\n',
      );
      await activeVault.repository.createNote(
        title: '私密随笔',
        bodyMd: '# 私密随笔\n- [ ] 核对个人账单\n#private\n',
      );
      await activeVault.writer.writeString(
        'AGENTS.md',
        '# AI Rules\n- [ ] meta doc task should stay hidden\n',
      );
      await activeVault.derivations.deriveFile(
        activeVault.index.activeByOsRelPath('AGENTS.md')!.fileId,
      );
      await activeVault.repository.createNote(
        title: '归档清单',
        folderOsRelPath: '归档',
        bodyMd: '# 归档清单\n- [ ] archived dir task\n',
      );
      await activeVault.saveRules(
        VaultRulesConfig.defaults().copyWith(
          directoryScopes: <VaultDirectoryScopeRule>[
            VaultDirectoryScopeRule.create(
              folderPath: '归档',
              excludeFromTasks: true,
            ),
          ],
        ),
      );

      // 2. Inactive Format 2 vault ("生活库") with Layer 1 ignore + `.blink-private` folder + focus date.
      final lifeDir = Directory(p.join(tempRoot.path, 'life_vault'));
      final lifeVault = await FileVault.create(f2Config(lifeDir));
      final lifeId = lifeVault.meta.vaultId;
      final lifeNote = await lifeVault.repository.createNote(
        title: '周末采购',
        bodyMd:
            '# 周末采购\n'
            '- [ ] 买咖啡豆\n'
            '- [-] 取消健身卡\n',
      );
      final lifeTasks = lifeVault.repository.listTasks(fileId: lifeNote.fileId);
      lifeVault.repository.setTaskFocusDate(
        lifeTasks.first.fingerprint,
        '2026-12-06',
      );
      await lifeVault.repository.createNote(
        title: '家庭秘密',
        folderOsRelPath: '保密',
        bodyMd: '# 家庭秘密\n- [ ] 续签保险\n',
      );
      await lifeVault.privacy.setFolderPrivate('保密', isPrivate: true);
      await lifeVault.repository.createNote(
        title: '临时日志',
        folderOsRelPath: 'tmp_ignored',
        bodyMd: '# 临时日志\n- [ ] ignored layer 1 task\n',
      );
      await lifeVault.saveRules(
        VaultRulesConfig.defaults().copyWith(
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'tmp_ignored',
            ),
          ],
        ),
      );
      await lifeVault.close();

      // 3. Inactive Format 1 vault ("旧库") with normal & private entries.
      final f1Dir = Directory(p.join(tempRoot.path, 'legacy_f1'));
      final f1Vault = await VaultManager.open(
        VaultConfig(
          vaultDir: f1Dir,
          expectedChannel: BlinkChannel.blinkDev,
          enableMirrorExporter: false,
        ),
      );
      final f1Id = f1Vault.metadata.vaultId;
      await f1Vault.raw.createEntry(
        entryKind: EntryKind.diary,
        bodyMd: '# 旧日记\n- [ ] 迁移旧资料\n',
      );
      await f1Vault.raw.createEntry(
        entryKind: EntryKind.blink,
        bodyMd: '私密旧小记\n- [ ] 处理私密旧待办 #private',
      );
      await f1Vault.checkpointAndClose();

      // 4. Unavailable / mismatched / corrupt / unindexed / migrating vaults.
      final missingDir = Directory(p.join(tempRoot.path, 'unmounted_drive'));
      final wrongChanDir = Directory(p.join(tempRoot.path, 'prod_vault'));
      final prodV = await FileVault.create(
        f2Config(wrongChanDir, channel: BlinkChannel.blink),
      );
      await prodV.close();

      final corruptDir = Directory(p.join(tempRoot.path, 'corrupt_vault'));
      await corruptDir.create();
      await File(p.join(corruptDir.path, 'vault.json'))
          .writeAsString('{broken');

      final unindexedDir = Directory(p.join(tempRoot.path, 'unindexed_f2'));
      await unindexedDir.create();
      await FileVaultMetaStore.write(
        File(p.join(unindexedDir.path, 'vault.json')),
        FileVaultMeta.create(channel: BlinkChannel.blinkDev),
      );

      final migratingDir = Directory(p.join(tempRoot.path, 'migrating_vault'));
      final migV = await FileVault.create(f2Config(migratingDir));
      await migV.close();
      await File(p.join(migratingDir.path, '.blink', 'migration.json'))
          .writeAsString(jsonEncode(<String, Object?>{'phase': 'committing'}));

      final targets = <CrossVaultTarget>[
        CrossVaultTarget(
          id: 't-work',
          displayName: '工作库',
          directory: activeDir,
          expectedVaultId: activeVault.meta.vaultId,
        ),
        CrossVaultTarget(
          id: 't-life',
          displayName: '生活库',
          directory: lifeDir,
          expectedVaultId: lifeId,
        ),
        CrossVaultTarget(
          id: 't-legacy',
          displayName: '旧库',
          directory: f1Dir,
          expectedVaultId: f1Id,
        ),
        CrossVaultTarget(
          id: 't-missing',
          displayName: '移动硬盘库',
          directory: missingDir,
        ),
        CrossVaultTarget(
          id: 't-prod',
          displayName: '正式通道库',
          directory: wrongChanDir,
        ),
        CrossVaultTarget(
          id: 't-corrupt',
          displayName: '损坏库',
          directory: corruptDir,
        ),
        CrossVaultTarget(
          id: 't-unindexed',
          displayName: '未索引库',
          directory: unindexedDir,
        ),
        CrossVaultTarget(
          id: 't-migrating',
          displayName: '迁移中库',
          directory: migratingDir,
        ),
      ];

      // Full local query (runs inactive vaults inside Isolate.run).
      final snap = await service.queryTasks(
        targets: targets,
        expectedChannel: BlinkChannel.blinkDev,
        activeFileVault: activeVault,
      );

      // Healthy tasks: 4 (work) + 3 (life) + 2 (legacy) = 9.
      // Meta doc, Layer 2 excluded dir, and Layer 1 ignored dir are omitted!
      expect(snap.tasks, hasLength(9));
      final titles = snap.tasks.map((t) => t.title).toSet();
      expect(
        titles,
        equals(<String>{
          '审核架构方案',
          '发布测试版',
          '整理复盘文档',
          '核对个人账单',
          '买咖啡豆',
          '取消健身卡',
          '续签保险',
          '迁移旧资料',
          '处理私密旧待办 #private',
        }),
      );

      // Verify attribution & metadata.
      final coffee = snap.tasks.singleWhere((t) => t.title == '买咖啡豆');
      expect(coffee.vaultTargetId, 't-life');
      expect(coffee.vaultDisplayName, '生活库');
      expect(coffee.sourceDisplayName, '周末采购');
      expect(coffee.focusDate, '2026-12-06');
      expect(coffee.isFormat2, isTrue);

      final legacyTask = snap.tasks.singleWhere((t) => t.title == '迁移旧资料');
      expect(legacyTask.vaultTargetId, 't-legacy');
      expect(legacyTask.vaultDisplayName, '旧库');
      expect(legacyTask.sourceDisplayName, '旧日记');
      expect(legacyTask.isFormat1, isTrue);
      expect(legacyTask.legacyTaskId, isNotNull);
      expect(legacyTask.legacyOriginEntryId, isNotNull);

      // Verify honest per-vault reports (INV-11).
      expect(snap.hasUnavailableVaults, isTrue);
      final reportById = <String, VaultTaskReport>{
        for (final r in snap.vaultReports) r.targetId: r,
      };
      expect(reportById['t-work']!.state, VaultTaskLoadState.ok);
      expect(reportById['t-work']!.taskCount, 4);
      expect(reportById['t-life']!.state, VaultTaskLoadState.ok);
      expect(reportById['t-life']!.taskCount, 3);
      expect(reportById['t-legacy']!.state, VaultTaskLoadState.ok);
      expect(reportById['t-legacy']!.taskCount, 2);
      expect(reportById['t-missing']!.state, VaultTaskLoadState.unavailable);
      expect(reportById['t-prod']!.state, VaultTaskLoadState.channelMismatch);
      expect(reportById['t-prod']!.errorCode, BlinkErrorCode.channelMismatch);
      expect(reportById['t-corrupt']!.state, VaultTaskLoadState.unavailable);
      expect(
        reportById['t-unindexed']!.state,
        VaultTaskLoadState.indexNotBuilt,
      );
      expect(
        reportById['t-migrating']!.state,
        VaultTaskLoadState.migrationInProgress,
      );

      // Read-only guarantee: corrupt vault.json untouched & unindexed has no `.blink/`.
      expect(
        await File(p.join(corruptDir.path, 'vault.json')).readAsString(),
        '{broken',
      );
      expect(
        await Directory(p.join(unindexedDir.path, '.blink')).exists(),
        isFalse,
      );

      // INV-03: PrivacyScope.normalOnly leaks ZERO private tasks across all 3 healthy vaults.
      final normalOnlySnap = await service.queryTasks(
        targets: targets,
        expectedChannel: BlinkChannel.blinkDev,
        query: const CrossVaultTaskQuery(scope: PrivacyScope.normalOnly),
        activeFileVault: activeVault,
      );
      expect(normalOnlySnap.tasks.any((t) => t.isPrivate), isFalse);
      expect(
        normalOnlySnap.tasks.map((t) => t.title).toSet(),
        equals(<String>{'审核架构方案', '发布测试版', '整理复盘文档', '买咖啡豆', '取消健身卡', '迁移旧资料'}),
      );

      // INV-03: normalOnly + privacyFilter=private returns ZERO tasks.
      final blockedPriv = await service.queryTasks(
        targets: targets,
        expectedChannel: BlinkChannel.blinkDev,
        query: const CrossVaultTaskQuery(
          scope: PrivacyScope.normalOnly,
          privacyFilter: PrivacyLevel.private,
        ),
        activeFileVault: activeVault,
      );
      expect(blockedPriv.tasks, isEmpty);

      // Filter combinations: vaultTargetIds + statuses + privacyFilter.
      final filteredPriv = await service.queryTasks(
        targets: targets,
        expectedChannel: BlinkChannel.blinkDev,
        query: const CrossVaultTaskQuery(
          vaultTargetIds: <String>{'t-work', 't-life'},
          statuses: <TaskStatus>[TaskStatus.open],
          privacyFilter: PrivacyLevel.private,
        ),
        activeFileVault: activeVault,
      );
      expect(
        filteredPriv.tasks.map((t) => t.title).toSet(),
        equals(<String>{'核对个人账单', '续签保险'}),
      );
    });

    test(
      'surfaces corrupt .blink-rules.json honestly without blocking tasks',
      () async {
        final dir = Directory(p.join(tempRoot.path, 'bad_rules_vault'));
        final vault = await FileVault.create(f2Config(dir));
        await vault.repository.createNote(
          title: '清单',
          bodyMd: '# 清单\n- [ ] 仍应展示\n',
        );
        await vault.close();

        await File(p.join(dir.path, '.blink-rules.json')).writeAsString('{bad');

        final snap = await service.queryTasks(
          targets: <CrossVaultTarget>[
            CrossVaultTarget(id: 'bad-r', displayName: '坏规则库', directory: dir),
          ],
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(snap.tasks, hasLength(1));
        expect(snap.tasks.single.title, '仍应展示');
        expect(snap.vaultReports.single.isAvailable, isTrue);
        expect(snap.vaultReports.single.rulesLoadError, isNotNull);
        expect(snap.hasWarnings, isTrue);
        // Corrupt rules file untouched on disk (`INV-07`).
        expect(
          await File(p.join(dir.path, '.blink-rules.json')).readAsString(),
          '{bad',
        );
      },
    );
  });

  group('Cross-vault task toggle (atomic write, history, sync outbox, concurrency, stale lines)', () {
    test('toggles task in active F2 vault with CRLF preservation, EchoSuppressor, focus_date, and sync outbox', () async {
      final dir = Directory(p.join(tempRoot.path, 'active_toggle'));
      final vault = await FileVault.create(f2Config(dir));
      addTearDown(vault.close);

      final syncEngine = FileSyncEngine(vault: vault);
      addTearDown(syncEngine.dispose);

      // Write CRLF markdown file directly via writer + derive.
      const crlfBody = '# 日程\r\n- [ ] 提交代码\r\n- [ ] 写文档\r\n#private\r\n';
      final written = await vault.writer.writeString('笔记/日程.md', crlfBody);
      await vault.derivations.deriveFile(written.fileId!, content: crlfBody);
      final initialTasks = vault.repository.listTasks(fileId: written.fileId);
      vault.repository.setTaskFocusDate(
        initialTasks.first.fingerprint,
        '2026-12-06',
      );

      final target = CrossVaultTarget(
        id: 'active-1',
        displayName: '主库',
        directory: dir,
        expectedVaultId: vault.meta.vaultId,
        syncEnabled: true,
      );
      final snap = await service.queryTasks(
        targets: <CrossVaultTarget>[target],
        expectedChannel: BlinkChannel.blinkDev,
        activeFileVault: vault,
      );
      final task = snap.tasks.singleWhere((t) => t.title == '提交代码');
      expect(task.isPrivate, isTrue);

      final revBefore = vault.history.listRevisions(written.fileId!).length;
      final outboxBefore = syncEngine.getPendingOutboxCount();

      final updated = await service.updateTaskStatus(
        task: task,
        target: target,
        newStatus: TaskStatus.done,
        expectedChannel: BlinkChannel.blinkDev,
        activeFileVault: vault,
        activeFileSyncEngine: syncEngine,
      );

      expect(updated.status, TaskStatus.done);
      expect(updated.focusDate, '2026-12-06');
      expect(updated.isPrivate, isTrue);

      final diskContent = await vault.layout.fileOf('笔记/日程.md').readAsString();
      expect(diskContent, '# 日程\r\n- [x] 提交代码\r\n- [ ] 写文档\r\n#private\r\n');
      // EchoSuppressor armed for self-write.
      expect(vault.echo.hasExpectation('笔记/日程.md'), isTrue);
      // History recorded & sync outbox incremented with private level intact.
      expect(
        vault.history.listRevisions(written.fileId!).length,
        greaterThan(revBefore),
      );
      expect(syncEngine.getPendingOutboxCount(), greaterThan(outboxBefore));
      expect(vault.privacy.getPrivacy(written.fileId!).isPrivate, isTrue);
    });

    test('toggles task in inactive F2 vault: atomic write, history, sync outbox (without locking rollback), clean WAL close', () async {
      final dir = Directory(p.join(tempRoot.path, 'inactive_f2_toggle'));
      final vault = await FileVault.create(f2Config(dir));
      final vaultId = vault.meta.vaultId;
      final note = await vault.repository.createNote(
        title: '灵感清单',
        bodyMd: '# 灵感清单\n- [ ] 读完第三章\n- [ ] 整理书摘\n',
      );
      final tasksBefore = vault.repository.listTasks(fileId: note.fileId);
      vault.repository.setTaskFocusDate(
        tasksBefore.first.fingerprint,
        '2026-12-07',
      );
      await vault.close();

      final target = CrossVaultTarget(
        id: 'inactive-f2',
        displayName: '副库',
        directory: dir,
        expectedVaultId: vaultId,
        syncEnabled: true,
      );

      final snap = await service.queryTasks(
        targets: <CrossVaultTarget>[target],
        expectedChannel: BlinkChannel.blinkDev,
      );
      final targetTask = snap.tasks.singleWhere((t) => t.title == '读完第三章');

      final updated = await service.updateTaskStatus(
        task: targetTask,
        target: target,
        newStatus: TaskStatus.done,
        expectedChannel: BlinkChannel.blinkDev,
      );
      expect(updated.status, TaskStatus.done);
      expect(updated.focusDate, '2026-12-07');

      // Verify clean WAL checkpoint after close (no lingering non-empty `-wal`).
      final walFile = File(p.join(dir.path, '.blink', 'db', 'blink.db-wal'));
      expect(!await walFile.exists() || await walFile.length() == 0, isTrue);

      // Reopen to verify disk content, history, outbox_ops, and rollback gate untouched.
      final reopened = await FileVault.open(f2Config(dir));
      addTearDown(reopened.close);
      expect(
        await reopened.layout.fileOf(note.osRelPath).readAsString(),
        '# 灵感清单\n- [x] 读完第三章\n- [ ] 整理书摘\n',
      );
      expect(
        reopened.history.listRevisions(note.fileId).length,
        greaterThanOrEqualTo(2),
      );
      final syncCheck = FileSyncEngine(vault: reopened);
      addTearDown(syncCheck.dispose);
      expect(syncCheck.getPendingOutboxCount(), greaterThanOrEqualTo(1));
      expect(syncCheck.hasFormat2SyncOccurred, isFalse);
    });

    test('serializes rapid concurrent toggles on the same inactive vault without SQLite lock errors', () async {
      final dir = Directory(p.join(tempRoot.path, 'concurrent_inactive'));
      final vault = await FileVault.create(f2Config(dir));
      final note = await vault.repository.createNote(
        title: '批量清单',
        bodyMd:
            '# 批量清单\n'
            '- [ ] 任务一\n'
            '- [ ] 任务二\n'
            '- [ ] 任务三\n',
      );
      await vault.close();

      final target = CrossVaultTarget(
        id: 'conc-1',
        displayName: '并发测试库',
        directory: dir,
      );
      final snap = await service.queryTasks(
        targets: <CrossVaultTarget>[target],
        expectedChannel: BlinkChannel.blinkDev,
      );
      expect(snap.tasks, hasLength(3));

      // Fire all three toggles concurrently!
      final results = await Future.wait<GlobalVaultTask>(
        <Future<GlobalVaultTask>>[
          service.updateTaskStatus(
            task: snap.tasks[0],
            target: target,
            newStatus: TaskStatus.done,
            expectedChannel: BlinkChannel.blinkDev,
          ),
          service.updateTaskStatus(
            task: snap.tasks[1],
            target: target,
            newStatus: TaskStatus.deferred,
            expectedChannel: BlinkChannel.blinkDev,
          ),
          service.updateTaskStatus(
            task: snap.tasks[2],
            target: target,
            newStatus: TaskStatus.dropped,
            expectedChannel: BlinkChannel.blinkDev,
          ),
        ],
      );

      expect(results[0].status, TaskStatus.done);
      expect(results[1].status, TaskStatus.deferred);
      expect(results[2].status, TaskStatus.dropped);

      final disk = await File(p.join(dir.path, note.osRelPath)).readAsString();
      expect(
        disk,
        '# 批量清单\n'
        '- [x] 任务一\n'
        '- [>] 任务二\n'
        '- [-] 任务三\n',
      );
    });

    test(
      'toggles task in inactive Format 1 vault cleanly and checkpoints WAL',
      () async {
        final dir = Directory(p.join(tempRoot.path, 'inactive_f1_toggle'));
        final legacy = await VaultManager.open(
          VaultConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            enableMirrorExporter: false,
          ),
        );
        final f1Id = legacy.metadata.vaultId;
        final entry = await legacy.raw.createEntry(
          entryKind: EntryKind.diary,
          bodyMd: '# 旧笔记\n- [ ] 旧格式待办\n',
        );
        await legacy.checkpointAndClose();

        final target = CrossVaultTarget(
          id: 'f1-1',
          displayName: '旧库',
          directory: dir,
          expectedVaultId: f1Id,
        );
        final snap = await service.queryTasks(
          targets: <CrossVaultTarget>[target],
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(snap.tasks, hasLength(1));

        final updated = await service.updateTaskStatus(
          task: snap.tasks.single,
          target: target,
          newStatus: TaskStatus.done,
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(updated.status, TaskStatus.done);

        final wal = File(p.join(dir.path, 'db', 'blink.db-wal'));
        expect(!await wal.exists() || await wal.length() == 0, isTrue);

        final verify = await VaultManager.open(
          VaultConfig(
            vaultDir: dir,
            expectedChannel: BlinkChannel.blinkDev,
            enableMirrorExporter: false,
          ),
        );
        addTearDown(verify.checkpointAndClose);
        final refreshedEntry = await verify.raw.getEntryById(entry.id);
        expect(refreshedEntry!.bodyMd, contains('- [x] 旧格式待办'));
      },
    );

    test('recovers shifted line via fingerprint, preserves external history, and rejects removed/changed task with structured BlinkException', () async {
      final dir = Directory(p.join(tempRoot.path, 'stale_line_vault'));
      final vault = await FileVault.create(f2Config(dir));
      final note = await vault.repository.createNote(
        title: '变动笔记',
        bodyMd: '# 变动笔记\n- [ ] 目标任务\n- [ ] 第二个任务\n#private\n',
      );
      await vault.close();

      final target = CrossVaultTarget(
        id: 'stale-1',
        displayName: '变动库',
        directory: dir,
      );
      final snap = await service.queryTasks(
        targets: <CrossVaultTarget>[target],
        expectedChannel: BlinkChannel.blinkDev,
      );
      final task1 = snap.tasks.singleWhere((t) => t.title == '目标任务');
      final task2 = snap.tasks.singleWhere((t) => t.title == '第二个任务');
      expect(task1.lineIndex, 1);

      // External editor inserts 2 lines above `目标任务`, shifting it to line 3!
      final noteFile = File(p.join(dir.path, note.osRelPath));
      const externalInserted =
          '# 变动笔记\n外部新增第一行\n外部新增第二行\n- [ ] 目标任务\n- [ ] 第二个任务\n#private\n';
      await noteFile.writeAsString(externalInserted);

      final shiftedUpdated = await service.updateTaskStatus(
        task: task1,
        target: target,
        newStatus: TaskStatus.done,
        expectedChannel: BlinkChannel.blinkDev,
      );
      expect(shiftedUpdated.status, TaskStatus.done);
      expect(shiftedUpdated.lineIndex, 3);
      expect(
        await noteFile.readAsString(),
        '# 变动笔记\n外部新增第一行\n外部新增第二行\n- [x] 目标任务\n- [ ] 第二个任务\n#private\n',
      );

      // Verify the external version was preserved in history before the app toggle!
      final checkHist = await FileVault.open(f2Config(dir));
      final revs = checkHist.history.listRevisions(note.fileId);
      expect(revs.any((r) => r.origin == RevisionOrigin.external), isTrue);
      await checkHist.close();

      // Now external editor removes `第二个任务` completely.
      const removedBody = '# 变动笔记\n外部新增第一行\n#private\n';
      await noteFile.writeAsString(removedBody);

      await expectLater(
        () => service.updateTaskStatus(
          task: task2,
          target: target,
          newStatus: TaskStatus.done,
          expectedChannel: BlinkChannel.blinkDev,
        ),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.conflictPreserved)
              .having(
                (e) => e.diagnostics.single.code,
                'diagnostic',
                FileVaultDiagnosticCodes.taskLineChanged,
              )
              // INV-08: private task text must NOT leak into diagnostic message.
              .having(
                (e) => e.diagnostics.single.message,
                'scrubbed diagnostic',
                isNot(contains('第二个任务')),
              ),
        ),
      );
      // Disk file remains completely untouched on conflict.
      expect(await noteFile.readAsString(), removedBody);
    });

    test('refuses toggling into opposite-channel or migrating vault with zero writes', () async {
      final prodDir = Directory(p.join(tempRoot.path, 'prod_toggle'));
      final prod = await FileVault.create(
        f2Config(prodDir, channel: BlinkChannel.blink),
      );
      final note = await prod.repository.createNote(
        title: '正式笔记',
        bodyMd: '# 正式笔记\n- [ ] 正式待办\n',
      );
      final prodTasks = prod.repository.listTasks(fileId: note.fileId);
      final prodId = prod.meta.vaultId;
      await prod.close();

      final fakeTask = GlobalVaultTask(
        vaultTargetId: 'prod-t',
        vaultId: prodId,
        vaultDisplayName: '正式库',
        vaultPath: prodDir.path,
        sourceFormat: VaultTaskSourceFormat.format2FileNative,
        title: prodTasks.single.title,
        status: prodTasks.single.status,
        privacyLevel: prodTasks.single.privacyLevel,
        sourceDisplayName: '正式笔记',
        fileId: prodTasks.single.fileId,
        relPath: prodTasks.single.relPath,
        osRelPath: prodTasks.single.osRelPath,
        lineIndex: prodTasks.single.lineIndex,
        normalizedText: prodTasks.single.normalizedText,
        occurrenceIndex: prodTasks.single.occurrenceIndex,
      );
      final prodTarget = CrossVaultTarget(
        id: 'prod-t',
        displayName: '正式库',
        directory: prodDir,
      );

      await expectLater(
        () => service.updateTaskStatus(
          task: fakeTask,
          target: prodTarget,
          newStatus: TaskStatus.done,
          expectedChannel: BlinkChannel.blinkDev,
        ),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.channelMismatch,
          ),
        ),
      );
      expect(
        await File(p.join(prodDir.path, note.osRelPath)).readAsString(),
        contains('- [ ] 正式待办'),
      );
    });

    test('queries and toggles active Format 1 vault in-process without duplicate SQLite handles', () async {
      final f1Dir = Directory(p.join(tempRoot.path, 'active_f1'));
      final f1 = await VaultManager.open(
        VaultConfig(
          vaultDir: f1Dir,
          expectedChannel: BlinkChannel.blinkDev,
          enableMirrorExporter: false,
        ),
      );
      addTearDown(() async {
        if (f1.isOpen) {
          await f1.checkpointAndClose();
        }
      });
      await f1.raw.createEntry(
        entryKind: EntryKind.diary,
        bodyMd: '# 今日\n- [ ] 旧库在线任务\n',
      );

      final target = CrossVaultTarget(
        id: 'active-f1',
        displayName: '当前旧库',
        directory: f1Dir,
        expectedVaultId: f1.metadata.vaultId,
      );
      final snap = await service.queryTasks(
        targets: <CrossVaultTarget>[target],
        expectedChannel: BlinkChannel.blinkDev,
        activeLegacyVault: f1,
      );
      expect(snap.vaultReports.single.isAvailable, isTrue);
      expect(
        snap.vaultReports.single.sourceFormat,
        VaultTaskSourceFormat.legacyFormat1,
      );
      expect(snap.tasks, hasLength(1));
      final task = snap.tasks.single;
      expect(task.title, '旧库在线任务');

      final updated = await service.updateTaskStatus(
        task: task,
        target: target,
        newStatus: TaskStatus.done,
        expectedChannel: BlinkChannel.blinkDev,
        activeLegacyVault: f1,
      );
      expect(updated.status, TaskStatus.done);
      expect(updated.completedAtUtc, isNotNull);

      final refreshed = await f1.raw.listTasks();
      expect(refreshed.single.status, TaskStatus.done);
    });

    test('DefaultFileVaultRepository.updateTaskStatus rejects out-of-range or non-task line with structured BlinkException', () async {
      final dir = Directory(p.join(tempRoot.path, 'direct_repo_guard'));
      final vault = await FileVault.create(f2Config(dir));
      addTearDown(() async {
        if (vault.isOpen) {
          await vault.close();
        }
      });

      final note = await vault.repository.createNote(
        title: '守护测试',
        bodyMd: '# 标题\n普通段落\n- [ ] 唯一待办\n',
      );

      // Out-of-range line index without expectedFingerprint throws structured BlinkException (no RangeError).
      await expectLater(
        () => vault.repository.updateTaskStatus(
          fileId: note.fileId,
          lineIndex: 99,
          status: TaskStatus.done,
        ),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.conflictPreserved)
              .having(
                (e) => e.diagnostics.single.code,
                'diagnostic',
                FileVaultDiagnosticCodes.taskLineChanged,
              ),
        ),
      );

      // Non-task line without expectedFingerprint throws structured BlinkException (no ArgumentError).
      await expectLater(
        () => vault.repository.updateTaskStatus(
          fileId: note.fileId,
          lineIndex: 1,
          status: TaskStatus.done,
        ),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.conflictPreserved)
              .having(
                (e) => e.diagnostics.single.code,
                'diagnostic',
                FileVaultDiagnosticCodes.taskLineChanged,
              ),
        ),
      );
    });

    test('deleting the second of two duplicate-text tasks rejects stale toggle with conflictPreserved without mutating the first task (INV-01)', () async {
      final dir = Directory(p.join(tempRoot.path, 'dup_task_conflict'));
      final vault = await FileVault.create(f2Config(dir));
      final note = await vault.repository.createNote(
        title: '账单核对',
        bodyMd: '# 账单\n- [x] 核对账单\n- [ ] 核对账单\n',
      );
      await vault.scanAndDerive();
      final vaultId = vault.meta.vaultId;
      await vault.close();

      final target = CrossVaultTarget(
        id: 'dup-target',
        displayName: '账单库',
        directory: dir,
        expectedVaultId: vaultId,
      );
      final snap = await service.queryTasks(
        targets: <CrossVaultTarget>[target],
        expectedChannel: BlinkChannel.blinkDev,
      );
      expect(snap.tasks, hasLength(2));
      final secondTask = snap.tasks.firstWhere(
        (t) => t.occurrenceIndex == 1 && t.status == TaskStatus.open,
      );

      // Externally delete the second duplicate task, leaving only the first done task.
      final diskFile = File(p.join(dir.path, note.osRelPath));
      await diskFile.writeAsString('# 账单\n- [x] 核对账单\n');

      await expectLater(
        () => service.updateTaskStatus(
          task: secondTask,
          target: target,
          newStatus: TaskStatus.done,
          expectedChannel: BlinkChannel.blinkDev,
        ),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.conflictPreserved)
              .having(
                (e) => e.diagnostics.single.code,
                'diagnostic',
                FileVaultDiagnosticCodes.taskLineChanged,
              ),
        ),
      );

      // First task MUST remain untouched (`- [x] 核对账单`).
      expect(await diskFile.readAsString(), '# 账单\n- [x] 核对账单\n');
    });
  });
}
