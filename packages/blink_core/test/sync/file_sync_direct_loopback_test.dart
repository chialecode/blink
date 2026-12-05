import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:blink_core/src/utils/hlc.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_file_sync_direct_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  Future<({FileVault vault, FileSyncEngine engine})> openNode(
    String name, {
    required String deviceName,
    FileSyncConfig config = const FileSyncConfig(),
    Map<String, FileSyncRowEntityHandler>? rowHandlers,
  }) async {
    final dir = Directory(p.join(tempRoot.path, name));
    final vault = await FileVault.create(
      FileVaultConfig(
        vaultDir: dir,
        expectedChannel: BlinkChannel.blinkDev,
        deviceName: deviceName,
        clock: config.clock,
      ),
    );
    final engine = FileSyncEngine(
      vault: vault,
      config: config,
      rowEntityHandlers: rowHandlers,
    );
    addTearDown(() async {
      await engine.dispose();
      await vault.close();
    });
    return (vault: vault, engine: engine);
  }

  Future<({FileDirectShelfServer server, DirectShelfTransport transport})>
  pairDirect(
    FileSyncEngine serverEngine,
    FileSyncEngine clientEngine, {
    String? transportId,
  }) async {
    final server = FileDirectShelfServer(engine: serverEngine);
    await server.start(host: '127.0.0.1', port: 0);
    addTearDown(server.stop);

    final unauth = DirectShelfTransport.forFileSync(
      baseUri: server.baseUri,
      expectedChannel: BlinkChannel.blinkDev,
      transportId: transportId ?? 'direct:${serverEngine.vault.meta.vaultId}',
    );
    addTearDown(unauth.close);

    final code = server.createPairingCode();
    final paired = await unauth.pair(
      pairingCode: code.code,
      deviceId: clientEngine.vault.deviceId,
      deviceName: clientEngine.vault.deviceName,
    );
    final authed = unauth.withDeviceToken(paired.deviceToken);
    addTearDown(authed.close);
    return (server: server, transport: authed);
  }

  group('M5 File-Level Direct Sync (Protocol v3, Conflicts, Path Remap, Trash, Row Entities)', () {
    test('rejects legacy v2 clients on both sides with protocolMismatch + upgrade prompt, and locks format2 rollback on sync', () async {
      final host = await openNode('v3-host', deviceName: 'Desktop-V3');
      final peer = await openNode('v3-peer', deviceName: 'Laptop-V3');

      final v3Server = FileDirectShelfServer(engine: host.engine);
      await v3Server.start(host: '127.0.0.1', port: 0);
      addTearDown(v3Server.stop);

      // Legacy v2 client connecting to v3 server -> rejected on both checkHealth() and pair().
      final legacyV2Client = DirectShelfTransport(
        baseUri: v3Server.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
        protocolVersion: currentSyncProtocolVersion, // 2
      );
      addTearDown(legacyV2Client.close);

      await expectLater(
        () => legacyV2Client.checkHealth(),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.protocolMismatch)
              .having((e) => e.message, 'message', contains('升级 BLINK')),
        ),
      );
      await expectLater(
        () => legacyV2Client.pair(
          pairingCode: 'ABCD-1234',
          deviceId: peer.vault.deviceId,
          deviceName: peer.vault.deviceName,
        ),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.protocolMismatch)
              .having((e) => e.message, 'message', contains('升级 BLINK')),
        ),
      );

      // New v3 client connecting to legacy format 1 (v2) server -> rejected cleanly!
      final legacyF1Vault = await VaultManager.open(
        VaultConfig(
          vaultDir: Directory(p.join(tempRoot.path, 'legacy-f1')),
          expectedChannel: BlinkChannel.blinkDev,
          deviceName: 'Legacy-V2-Host',
          enableMirrorExporter: false,
        ),
      );
      addTearDown(legacyF1Vault.checkpointAndClose);
      final legacyV2Server = DirectShelfServer(vault: legacyF1Vault);
      await legacyV2Server.start(host: '127.0.0.1', port: 0);
      addTearDown(legacyV2Server.stop);

      final v3ClientToLegacy = DirectShelfTransport.forFileSync(
        baseUri: legacyV2Server.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
      );
      addTearDown(v3ClientToLegacy.close);

      await expectLater(
        () => peer.engine.syncWithTransport(v3ClientToLegacy),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.protocolMismatch)
              .having((e) => e.message, 'message', contains('升级 BLINK')),
        ),
      );

      // Valid v3 <-> v3 sync succeeds, supports chunked Range download & SSE, and sets format2_sync_occurred.
      expect(peer.engine.hasFormat2SyncOccurred, isFalse);
      final link = await pairDirect(host.engine, peer.engine);
      final sseCompleter = Completer<int>();
      final sseSub = link.transport.watchSeqEvents().listen((seq) {
        if (seq > 0 && !sseCompleter.isCompleted) {
          sseCompleter.complete(seq);
        }
      });
      addTearDown(sseSub.cancel);

      final bigBytes = Uint8List.fromList(
        List<int>.generate(18 * 1024, (i) => (i * 19 + 5) & 0xFF),
      );
      await host.engine.writeAndRecordFile(
        osRelPath: '附件/sample.bin',
        bytes: bigBytes,
      );
      expect(
        await sseCompleter.future.timeout(const Duration(seconds: 5)),
        greaterThan(0),
      );

      final run = await peer.engine.syncWithTransport(
        link.transport,
        blobDownloadChunkSize: 4096,
      );
      expect(run.appliedOps, equals(1));
      expect(run.blobsDownloaded, equals(1));
      expect(peer.engine.hasFormat2SyncOccurred, isTrue);
      expect(
        await peer.vault.layout.fileOf('附件/sample.bin').readAsBytes(),
        equals(bigBytes),
      );
    });

    test('offline concurrent edits converge to identical winner, deterministic sibling conflict copy, sync_conflicts, and resolution', () async {
      var clockA = DateTime.utc(2026, 12, 5, 10, 0, 0);
      var clockB = DateTime.utc(2026, 12, 5, 10, 0, 0);
      final nodeA = await openNode(
        'conflict-a',
        deviceName: 'Desktop-A',
        config: FileSyncConfig(clock: () => clockA),
      );
      final nodeB = await openNode(
        'conflict-b',
        deviceName: 'Laptop-B',
        config: FileSyncConfig(clock: () => clockB),
      );
      final link = await pairDirect(nodeB.engine, nodeA.engine);

      // Baseline file synced to both devices.
      final created = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/计划.md',
        content: '# 初始版本\n基线内容',
      );
      await nodeA.engine.syncWithTransport(link.transport);
      expect(
        await nodeB.vault.layout.fileOf('笔记/计划.md').readAsString(),
        equals('# 初始版本\n基线内容'),
      );

      // Both edit offline: A edits earlier (loses), B edits later (wins).
      clockA = DateTime.utc(2026, 12, 5, 10, 5, 0);
      final editA = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/计划.md',
        content: '# A 端离线版本\n来自 Desktop-A',
      );
      clockB = DateTime.utc(2026, 12, 5, 10, 10, 0);
      await nodeB.engine.writeAndRecordString(
        osRelPath: '笔记/计划.md',
        content: '# B 端离线版本\n来自 Laptop-B（胜出）',
      );

      // Sync once -> BOTH converge identically!
      final run1 = await nodeA.engine.syncWithTransport(link.transport);
      expect(run1.conflictsCreated, equals(1));

      final expectedCopyId = FileSyncPathMapper.deriveConflictCopyFileId(
        editA.op.clientOpId,
      );
      final mainA = nodeA.vault.index.byId(created.file.fileId)!;
      final mainB = nodeB.vault.index.byId(created.file.fileId)!;
      final copyA = nodeA.vault.index.byId(expectedCopyId);
      final copyB = nodeB.vault.index.byId(expectedCopyId);

      expect(copyA, isNotNull);
      expect(copyB, isNotNull);
      expect(copyA!.relPath, equals(copyB!.relPath));
      expect(copyA.relPath, contains('冲突副本 Desktop-A'));
      expect(copyA.relPath, startsWith('笔记/计划 (冲突副本 Desktop-A '));
      expect(copyA.relPath, endsWith(').md'));
      expect(mainA.contentSha256, equals(mainB.contentSha256));
      expect(copyA.contentSha256, equals(copyB.contentSha256));
      expect(
        await nodeA.vault.layout.fileOf(mainA.osRelPath).readAsString(),
        equals('# B 端离线版本\n来自 Laptop-B（胜出）'),
      );
      expect(
        await nodeB.vault.layout.fileOf(mainB.osRelPath).readAsString(),
        equals('# B 端离线版本\n来自 Laptop-B（胜出）'),
      );
      expect(
        await nodeA.vault.layout.fileOf(copyA.osRelPath).readAsString(),
        equals('# A 端离线版本\n来自 Desktop-A'),
      );
      expect(
        await nodeB.vault.layout.fileOf(copyB.osRelPath).readAsString(),
        equals('# A 端离线版本\n来自 Desktop-A'),
      );

      // Both have 1 open `sync_conflicts` record with matching IDs.
      final conflictsA = await nodeA.engine.listOpenConflicts();
      final conflictsB = await nodeB.engine.listOpenConflicts();
      expect(conflictsA, hasLength(1));
      expect(conflictsB, hasLength(1));
      expect(conflictsA.single.id, equals(conflictsB.single.id));
      expect(conflictsA.single.entityType, equals('vault_file'));
      expect(conflictsA.single.entityId, equals(created.file.fileId));
      expect(conflictsA.single.localCopyId, equals(expectedCopyId));

      // Second sync creates ZERO duplicate copies or ops!
      final run2 = await nodeA.engine.syncWithTransport(link.transport);
      expect(run2.pushedOps, equals(0));
      expect(run2.conflictsCreated, equals(0));
      expect(nodeA.vault.index.activeCount(), equals(2));
      expect(nodeB.vault.index.activeCount(), equals(2));
      expect(
        nodeA.vault.index.byId(created.file.fileId)!.contentSha256,
        equals(nodeB.vault.index.byId(created.file.fileId)!.contentSha256),
      );

      // Side-by-side resolution (`customMerge`) updates main file and trashes conflict copy across both peers!
      clockA = DateTime.utc(2026, 12, 5, 10, 20, 0);
      await nodeA.engine.resolveConflict(
        conflictId: conflictsA.single.id,
        resolution: ConflictResolutionChoice.customMerge,
        mergedBodyMd: '# 人工合并版本\n保留 A 与 B 的要点',
      );
      await nodeA.engine.syncWithTransport(link.transport);

      expect(await nodeA.engine.listOpenConflicts(), isEmpty);
      expect(
        await nodeB.vault.layout.fileOf('笔记/计划.md').readAsString(),
        equals('# 人工合并版本\n保留 A 与 B 的要点'),
      );
      expect(nodeB.vault.index.byId(expectedCopyId)!.isDeleted, isTrue);
      expect(
        nodeB.vault.trash.listItems().any((t) => t.fileId == expectedCopyId),
        isTrue,
      );
    });

    test('multi-step offline edits (V0->V1->V2 vs V0->VB) and reverse winner order (opA > opB) converge with exactly 1 conflict copy', () async {
      var clockA = DateTime.utc(2026, 12, 5, 13, 0, 0);
      var clockB = DateTime.utc(2026, 12, 5, 13, 0, 0);
      final nodeA = await openNode(
        'multi-step-a',
        deviceName: 'Desktop-A',
        config: FileSyncConfig(clock: () => clockA),
      );
      final nodeB = await openNode(
        'multi-step-b',
        deviceName: 'Laptop-B',
        config: FileSyncConfig(clock: () => clockB),
      );
      final link = await pairDirect(nodeB.engine, nodeA.engine);

      final created = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/多步编辑.md',
        content: 'V0 基线',
      );
      await nodeA.engine.syncWithTransport(link.transport);

      // A edits V0 -> V1 (13:02), B edits V0 -> VB (13:05), A edits V1 -> V2 (13:10 -> wins!).
      clockA = DateTime.utc(2026, 12, 5, 13, 2, 0);
      await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/多步编辑.md',
        content: 'A 中间稿 V1',
      );
      clockB = DateTime.utc(2026, 12, 5, 13, 5, 0);
      final editB = await nodeB.engine.writeAndRecordString(
        osRelPath: '笔记/多步编辑.md',
        content: 'B 离线稿 VB（落败）',
      );
      clockA = DateTime.utc(2026, 12, 5, 13, 10, 0);
      await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/多步编辑.md',
        content: 'A 最终稿 V2（胜出）',
      );

      // Sync A -> B (push A1+A2 chain, pull B1) -> BOTH converge to V2 main + SINGLE conflict copy VB!
      await nodeA.engine.syncWithTransport(link.transport);

      final expectedCopyId = FileSyncPathMapper.deriveConflictCopyFileId(
        editB.op.clientOpId,
      );
      expect(nodeA.vault.index.activeCount(), equals(2));
      expect(nodeB.vault.index.activeCount(), equals(2));
      expect(
        nodeA.vault.index.byId(created.file.fileId)!.contentSha256,
        equals(nodeB.vault.index.byId(created.file.fileId)!.contentSha256),
      );
      expect(
        await nodeA.vault.layout.fileOf('笔记/多步编辑.md').readAsString(),
        equals('A 最终稿 V2（胜出）'),
      );
      expect(
        await nodeB.vault.layout.fileOf('笔记/多步编辑.md').readAsString(),
        equals('A 最终稿 V2（胜出）'),
      );
      final copyA = nodeA.vault.index.byId(expectedCopyId)!;
      final copyB = nodeB.vault.index.byId(expectedCopyId)!;
      expect(copyA.relPath, equals(copyB.relPath));
      expect(copyA.relPath, contains('冲突副本 Laptop-B'));
      expect(
        await nodeA.vault.layout.fileOf(copyA.osRelPath).readAsString(),
        equals('B 离线稿 VB（落败）'),
      );
      expect(
        await nodeB.vault.layout.fileOf(copyB.osRelPath).readAsString(),
        equals('B 离线稿 VB（落败）'),
      );
      expect(await nodeA.engine.listOpenConflicts(), hasLength(1));
      expect(await nodeB.engine.listOpenConflicts(), hasLength(1));
    });

    test('edit beats delete and resurrects file from trash even when delete timestamp is later; sequential delete moves receiver file to trash', () async {
      var clockA = DateTime.utc(2026, 12, 5, 11, 0, 0);
      var clockB = DateTime.utc(2026, 12, 5, 11, 0, 0);
      final nodeA = await openNode(
        'edit-del-a',
        deviceName: 'Device-A',
        config: FileSyncConfig(clock: () => clockA),
      );
      final nodeB = await openNode(
        'edit-del-b',
        deviceName: 'Device-B',
        config: FileSyncConfig(clock: () => clockB),
      );
      final link = await pairDirect(nodeB.engine, nodeA.engine);

      final f1 = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/复活.md',
        content: '原文 V0',
      );
      final f2 = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/顺序删.md',
        content: '将被顺序删除',
      );
      await nodeA.engine.syncWithTransport(link.transport);

      // Concurrent edit (earlier t=11:05) vs delete (later t=11:10) on f1.
      clockA = DateTime.utc(2026, 12, 5, 11, 5, 0);
      await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/复活.md',
        content: '离线编辑 V1（应复活）',
      );
      clockB = DateTime.utc(2026, 12, 5, 11, 10, 0);
      await nodeB.engine.deleteAndRecordFile(f1.file.fileId);
      // Sequential delete on f2 (no edit on A).
      await nodeB.engine.deleteAndRecordFile(f2.file.fileId);

      expect(nodeB.vault.index.byId(f1.file.fileId)!.isDeleted, isTrue);
      expect(
        nodeB.vault.trash.listItems().any((t) => t.fileId == f1.file.fileId),
        isTrue,
      );

      await nodeA.engine.syncWithTransport(link.transport);

      // f1 MUST be alive on BOTH A and B with edited V1, and trash item restored on B!
      expect(nodeA.vault.index.byId(f1.file.fileId)!.isDeleted, isFalse);
      expect(nodeB.vault.index.byId(f1.file.fileId)!.isDeleted, isFalse);
      expect(
        await nodeA.vault.layout.fileOf('笔记/复活.md').readAsString(),
        equals('离线编辑 V1（应复活）'),
      );
      expect(
        await nodeB.vault.layout.fileOf('笔记/复活.md').readAsString(),
        equals('离线编辑 V1（应复活）'),
      );
      expect(
        nodeB.vault.trash.listItems().any((t) => t.fileId == f1.file.fileId),
        isFalse,
      );

      // f2 MUST be moved into A's `.blink/trash/` with `TrashOrigin.sync`!
      expect(nodeA.vault.index.byId(f2.file.fileId)!.isDeleted, isTrue);
      expect(nodeA.vault.layout.fileOf('笔记/顺序删.md').existsSync(), isFalse);
      final trashedOnA = nodeA.vault.trash
          .listItems()
          .where((t) => t.fileId == f2.file.fileId)
          .toList();
      expect(trashedOnA, hasLength(1));
      expect(trashedOnA.single.origin, equals(TrashOrigin.sync));
    });

    test('move + edit coexist by file_id, concurrent moves pick total-order winner with notice, and dual create at same path appends " (2)"', () async {
      var clockA = DateTime.utc(2026, 12, 5, 12, 0, 0);
      var clockB = DateTime.utc(2026, 12, 5, 12, 0, 0);
      final nodeA = await openNode(
        'move-create-a',
        deviceName: 'Device-A',
        config: FileSyncConfig(clock: () => clockA),
      );
      final nodeB = await openNode(
        'move-create-b',
        deviceName: 'Device-B',
        config: FileSyncConfig(clock: () => clockB),
      );
      final link = await pairDirect(nodeB.engine, nodeA.engine);

      // 1. Move + Edit coexist.
      final fMoveEdit = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/草稿.md',
        content: '草稿 V0',
      );
      // 2. Concurrent Move baseline.
      final fMoveBoth = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/待分类.md',
        content: '待分类内容',
      );
      await nodeA.engine.syncWithTransport(link.transport);

      // A moves fMoveEdit; B edits fMoveEdit.
      clockA = DateTime.utc(2026, 12, 5, 12, 5, 0);
      await nodeA.engine.moveAndRecordFile(
        fileId: fMoveEdit.file.fileId,
        newLogicalRelPath: '归档/正式稿.md',
      );
      clockB = DateTime.utc(2026, 12, 5, 12, 6, 0);
      await nodeB.engine.writeAndRecordString(
        osRelPath: '笔记/草稿.md',
        content: '草稿 V1（移动与编辑并存）',
      );

      // A moves fMoveBoth to DirA (earlier); B moves fMoveBoth to DirB (later -> wins!).
      clockA = DateTime.utc(2026, 12, 5, 12, 7, 0);
      await nodeA.engine.moveAndRecordFile(
        fileId: fMoveBoth.file.fileId,
        newLogicalRelPath: 'DirA/已分类.md',
      );
      clockB = DateTime.utc(2026, 12, 5, 12, 9, 0);
      await nodeB.engine.moveAndRecordFile(
        fileId: fMoveBoth.file.fileId,
        newLogicalRelPath: 'DirB/已分类.md',
      );

      // 3. Same-path dual create: A earlier (loses -> " (2)"), B later (wins original).
      clockA = DateTime.utc(2026, 12, 5, 12, 10, 0);
      final createA = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/同名.md',
        content: '来自 A 的新建文件',
      );
      clockB = DateTime.utc(2026, 12, 5, 12, 12, 0);
      final createB = await nodeB.engine.writeAndRecordString(
        osRelPath: '笔记/同名.md',
        content: '来自 B 的新建文件',
      );

      await nodeA.engine.syncWithTransport(link.transport);

      // Assert 1: Move + Edit both took effect on both A and B!
      expect(
        nodeA.vault.index.byId(fMoveEdit.file.fileId)!.relPath,
        equals('归档/正式稿.md'),
      );
      expect(
        nodeB.vault.index.byId(fMoveEdit.file.fileId)!.relPath,
        equals('归档/正式稿.md'),
      );
      expect(
        await nodeA.vault.layout.fileOf('归档/正式稿.md').readAsString(),
        equals('草稿 V1（移动与编辑并存）'),
      );
      expect(
        await nodeB.vault.layout.fileOf('归档/正式稿.md').readAsString(),
        equals('草稿 V1（移动与编辑并存）'),
      );

      // Assert 2: Concurrent move winner (`DirB/已分类.md`) on both + notice recorded!
      expect(
        nodeA.vault.index.byId(fMoveBoth.file.fileId)!.relPath,
        equals('DirB/已分类.md'),
      );
      expect(
        nodeB.vault.index.byId(fMoveBoth.file.fileId)!.relPath,
        equals('DirB/已分类.md'),
      );
      expect(
        nodeA.engine.listNotices().any((n) => n.kind == 'move_conflict'),
        isTrue,
      );
      expect(
        nodeB.engine.listNotices().any((n) => n.kind == 'move_conflict'),
        isTrue,
      );

      // Assert 3: Same-path dual create converged identically on both A and B!
      expect(
        nodeA.vault.index.byId(createB.file.fileId)!.relPath,
        equals('笔记/同名.md'),
      );
      expect(
        nodeB.vault.index.byId(createB.file.fileId)!.relPath,
        equals('笔记/同名.md'),
      );
      expect(
        nodeA.vault.index.byId(createA.file.fileId)!.relPath,
        equals('笔记/同名 (2).md'),
      );
      expect(
        nodeB.vault.index.byId(createA.file.fileId)!.relPath,
        equals('笔记/同名 (2).md'),
      );
      expect(
        await nodeA.vault.layout.fileOf('笔记/同名 (2).md').readAsString(),
        equals('来自 A 的新建文件'),
      );
      expect(
        await nodeB.vault.layout.fileOf('笔记/同名 (2).md').readAsString(),
        equals('来自 A 的新建文件'),
      );
    });

    test('PT-13, PT-14 & PT-15: three-path zero-ping-pong remapping, order-independent case-twin resolution, and directory rename healing', () async {
      final winNode = await openNode(
        'win-remap',
        deviceName: 'Windows-Peer',
        config: const FileSyncConfig(
          targetCapabilities: SyncTargetPlatformCapabilities.windowsNtfs(),
        ),
      );
      final linuxDeviceId = generateUuidV7();
      final clock = HlcClock(nodeId: linuxDeviceId);

      // PT-13: Receive Linux illegal names `Notes/Q&A: 2026?.md` and `Notes/CON.md`.
      final qaId = generateUuidV7();
      final qaBytes = Uint8List.fromList(utf8.encode('Linux Q&A v1'));
      final qaSha = sha256OfBytes(qaBytes);
      await winNode.engine.stageIncomingContent(qaSha, qaBytes);

      final conId = generateUuidV7();
      final conBytes = Uint8List.fromList(utf8.encode('Linux CON v1'));
      final conSha = sha256OfBytes(conBytes);
      await winNode.engine.stageIncomingContent(conSha, conBytes);

      // PT-15: Receive file inside illegal directory `2026: Q4/report.md`.
      final dirFileId = generateUuidV7();
      final dirFileBytes = Uint8List.fromList(utf8.encode('Q4 Report'));
      final dirFileSha = sha256OfBytes(dirFileBytes);
      await winNode.engine.stageIncomingContent(dirFileSha, dirFileBytes);

      final ingest1 = await winNode.engine.ingestRemoteOps(<SyncOpEnvelope>[
        SyncOpEnvelope(
          deviceId: linuxDeviceId,
          deviceName: 'Linux-Host',
          clientOpId: generateUuidV7(),
          hlcTs: clock.next(),
          baseRevision: 0,
          entityLayer: SyncEntityLayer.raw,
          entityType: FileSyncEntityTypes.vaultFile,
          entityId: qaId,
          opType: FileSyncOpTypes.filePut,
          opOrigin: 'app',
          privacyLevel: PrivacyLevel.normal,
          payload: <String, Object?>{
            'file_id': qaId,
            'rel_path': 'Notes/Q&A: 2026?.md',
            'sha256': qaSha,
            'byte_size': qaBytes.length,
            'base_sha256': null,
            'created_at': '2026-12-05T08:00:00.000+00:00',
            'privacy_level': 'normal',
          },
          createdAtUtc: DateTime.utc(2026, 12, 5, 8, 0),
        ),
        SyncOpEnvelope(
          deviceId: linuxDeviceId,
          deviceName: 'Linux-Host',
          clientOpId: generateUuidV7(),
          hlcTs: clock.next(),
          baseRevision: 0,
          entityLayer: SyncEntityLayer.raw,
          entityType: FileSyncEntityTypes.vaultFile,
          entityId: conId,
          opType: FileSyncOpTypes.filePut,
          opOrigin: 'app',
          privacyLevel: PrivacyLevel.normal,
          payload: <String, Object?>{
            'file_id': conId,
            'rel_path': 'Notes/CON.md',
            'sha256': conSha,
            'byte_size': conBytes.length,
            'base_sha256': null,
            'created_at': '2026-12-05T08:00:01.000+00:00',
            'privacy_level': 'normal',
          },
          createdAtUtc: DateTime.utc(2026, 12, 5, 8, 0, 1),
        ),
        SyncOpEnvelope(
          deviceId: linuxDeviceId,
          deviceName: 'Linux-Host',
          clientOpId: generateUuidV7(),
          hlcTs: clock.next(),
          baseRevision: 0,
          entityLayer: SyncEntityLayer.raw,
          entityType: FileSyncEntityTypes.vaultFile,
          entityId: dirFileId,
          opType: FileSyncOpTypes.filePut,
          opOrigin: 'app',
          privacyLevel: PrivacyLevel.normal,
          payload: <String, Object?>{
            'file_id': dirFileId,
            'rel_path': '2026: Q4/report.md',
            'sha256': dirFileSha,
            'byte_size': dirFileBytes.length,
            'base_sha256': null,
            'created_at': '2026-12-05T08:00:02.000+00:00',
            'privacy_level': 'normal',
          },
          createdAtUtc: DateTime.utc(2026, 12, 5, 8, 0, 2),
        ),
      ]);
      expect(ingest1.acceptedCount, equals(3));

      final qaRec = winNode.vault.index.byId(qaId)!;
      final conRec = winNode.vault.index.byId(conId)!;
      final dirFileRec = winNode.vault.index.byId(dirFileId)!;

      // Logical `rel_path` stays original; local paths are Windows-safe and materialized!
      expect(qaRec.relPath, equals('Notes/Q&A: 2026?.md'));
      expect(qaRec.remapReason, equals('invalid_chars'));
      expect(qaRec.localRelPath, isNot(contains(':')));
      expect(winNode.vault.layout.fileOf(qaRec.osRelPath).existsSync(), isTrue);

      expect(conRec.relPath, equals('Notes/CON.md'));
      expect(conRec.remapReason, equals('win_reserved'));
      expect(conRec.localRelPath, startsWith('Notes/_CON ['));
      expect(
        winNode.vault.layout.fileOf(conRec.osRelPath).existsSync(),
        isTrue,
      );

      expect(dirFileRec.relPath, equals('2026: Q4/report.md'));
      expect(dirFileRec.remapReason, equals('parent_remapped'));
      expect(dirFileRec.localRelPath, startsWith('2026_ Q4 ['));
      expect(
        winNode.vault.layout.fileOf(dirFileRec.osRelPath).existsSync(),
        isTrue,
      );

      // M-INV-1 & M-INV-2: Editing mapped file on Windows (even externally!) emits
      // ONLY `file.put` with original logical `rel_path` and ZERO `file.move`!
      final qaDisk = winNode.vault.layout.fileOf(qaRec.osRelPath);
      await qaDisk.writeAsString('Windows edited Q&A v2');
      await winNode.vault.scanner.fullScan();
      final emitted = await winNode.engine.captureLocalChanges(
        opOrigin: 'external',
      );
      expect(emitted, hasLength(1));
      expect(emitted.single.opType, equals(FileSyncOpTypes.filePut));
      expect(emitted.single.entityId, equals(qaId));
      expect(emitted.single.payload['rel_path'], equals('Notes/Q&A: 2026?.md'));
      expect(emitted.single.payload['base_sha256'], equals(qaSha));

      // M-INV-3 & PT-15: Linux renames `2026: Q4` -> `2026-Q4` -> heals remap on Windows!
      await winNode.engine.ingestRemoteOps(<SyncOpEnvelope>[
        SyncOpEnvelope(
          deviceId: linuxDeviceId,
          deviceName: 'Linux-Host',
          clientOpId: generateUuidV7(),
          hlcTs: clock.next(),
          baseRevision: 0,
          entityLayer: SyncEntityLayer.raw,
          entityType: FileSyncEntityTypes.vaultFolder,
          entityId: '2026: Q4',
          opType: FileSyncOpTypes.folderMove,
          opOrigin: 'app',
          privacyLevel: PrivacyLevel.normal,
          payload: <String, Object?>{
            'old_rel_path': '2026: Q4',
            'new_rel_path': '2026-Q4',
            'is_private': false,
          },
          createdAtUtc: DateTime.utc(2026, 12, 5, 8, 5),
        ),
      ]);
      final healed = winNode.vault.index.byId(dirFileId)!;
      expect(healed.relPath, equals('2026-Q4/report.md'));
      expect(healed.localRelPath, equals('2026-Q4/report.md'));
      expect(healed.remapReason, isNull);
      expect(
        winNode.vault.layout.fileOf('2026-Q4/report.md').existsSync(),
        isTrue,
      );

      // PT-14: Case-only twins (`Note.md` early F1 vs `note.md` late F2) converge
      // identically under BOTH arrival orders (`F1 -> F2` and `F2 -> F1`)!
      final f1Id = generateUuidV7(timestamp: DateTime.utc(2026, 12, 5, 9, 0));
      final f2Id = generateUuidV7(timestamp: DateTime.utc(2026, 12, 5, 9, 1));
      final b1 = Uint8List.fromList(utf8.encode('Upper Note'));
      final b2 = Uint8List.fromList(utf8.encode('Lower note'));
      final s1 = sha256OfBytes(b1);
      final s2 = sha256OfBytes(b2);

      SyncOpEnvelope makeTwinOp(
        String id,
        String rel,
        String sha,
        int len,
        String hlc,
      ) => SyncOpEnvelope(
        deviceId: linuxDeviceId,
        deviceName: 'Linux-Host',
        clientOpId: generateUuidV7(),
        hlcTs: hlc,
        baseRevision: 0,
        entityLayer: SyncEntityLayer.raw,
        entityType: FileSyncEntityTypes.vaultFile,
        entityId: id,
        opType: FileSyncOpTypes.filePut,
        opOrigin: 'app',
        privacyLevel: PrivacyLevel.normal,
        payload: <String, Object?>{
          'file_id': id,
          'rel_path': rel,
          'sha256': sha,
          'byte_size': len,
          'base_sha256': null,
          'created_at': '2026-12-05T09:00:00.000+00:00',
          'privacy_level': 'normal',
        },
        createdAtUtc: DateTime.utc(2026, 12, 5, 9, 0),
      );

      final order1Node = await openNode(
        'case-order-1',
        deviceName: 'Win-Order1',
        config: const FileSyncConfig(
          targetCapabilities: SyncTargetPlatformCapabilities.windowsNtfs(),
        ),
      );
      final order2Node = await openNode(
        'case-order-2',
        deviceName: 'Win-Order2',
        config: const FileSyncConfig(
          targetCapabilities: SyncTargetPlatformCapabilities.windowsNtfs(),
        ),
      );
      await order1Node.engine.stageIncomingContent(s1, b1);
      await order1Node.engine.stageIncomingContent(s2, b2);
      await order2Node.engine.stageIncomingContent(s1, b1);
      await order2Node.engine.stageIncomingContent(s2, b2);

      // Order 1: F1 arrives first, then F2.
      await order1Node.engine.ingestRemoteOps(<SyncOpEnvelope>[
        makeTwinOp(f1Id, 'CaseDir/Note.md', s1, b1.length, clock.next()),
      ]);
      await order1Node.engine.ingestRemoteOps(<SyncOpEnvelope>[
        makeTwinOp(f2Id, 'CaseDir/note.md', s2, b2.length, clock.next()),
      ]);

      // Order 2: F2 arrives first, then F1.
      await order2Node.engine.ingestRemoteOps(<SyncOpEnvelope>[
        makeTwinOp(f2Id, 'CaseDir/note.md', s2, b2.length, clock.next()),
      ]);
      await order2Node.engine.ingestRemoteOps(<SyncOpEnvelope>[
        makeTwinOp(f1Id, 'CaseDir/Note.md', s1, b1.length, clock.next()),
      ]);

      expect(
        order1Node.vault.index.byId(f1Id)!.localRelPath,
        equals('CaseDir/Note.md'),
      );
      expect(
        order2Node.vault.index.byId(f1Id)!.localRelPath,
        equals('CaseDir/Note.md'),
      );
      expect(order1Node.vault.index.byId(f1Id)!.remapReason, isNull);
      expect(order2Node.vault.index.byId(f1Id)!.remapReason, isNull);

      expect(
        order1Node.vault.index.byId(f2Id)!.relPath,
        equals('CaseDir/note.md'),
      );
      expect(
        order2Node.vault.index.byId(f2Id)!.relPath,
        equals('CaseDir/note.md'),
      );
      expect(
        order1Node.vault.index.byId(f2Id)!.remapReason,
        equals('case_collision'),
      );
      expect(
        order2Node.vault.index.byId(f2Id)!.remapReason,
        equals('case_collision'),
      );
      expect(
        order1Node.vault.index.byId(f2Id)!.localRelPath,
        equals(order2Node.vault.index.byId(f2Id)!.localRelPath),
      );
    });

    test('blocks file.delete emission while unconfirmed bulk external deletes exist, and emits after user confirms', () async {
      final nodeA = await openNode('bulk-a', deviceName: 'Desktop-A');
      final nodeB = await openNode('bulk-b', deviceName: 'Laptop-B');
      final link = await pairDirect(nodeB.engine, nodeA.engine);

      // Create 25 files on A and sync to B.
      final fileIds = <String>[];
      for (var i = 0; i < 25; i++) {
        final res = await nodeA.engine.writeAndRecordString(
          osRelPath: '批量/note_${i.toString().padLeft(2, '0')}.md',
          content: '内容 $i',
        );
        fileIds.add(res.file.fileId);
      }
      await nodeA.engine.syncWithTransport(link.transport);
      expect(nodeB.vault.index.activeCount(), equals(25));

      // Externally delete 22 files (> 20 and > 10% threshold) -> triggers pending batch!
      for (var i = 0; i < 22; i++) {
        await nodeA.vault.layout
            .fileOf('批量/note_${i.toString().padLeft(2, '0')}.md')
            .delete();
      }
      final scanReport = await nodeA.vault.scanner.fullScan();
      expect(scanReport.pendingDeleteBatchId, isNotNull);
      expect(scanReport.pendingDeleteCount, equals(22));
      expect(nodeA.engine.hasPendingBulkExternalDeletes(), isTrue);

      // Explicit deleteAndRecordFile is blocked while bulk delete is unconfirmed.
      await expectLater(
        () => nodeA.engine.deleteAndRecordFile(fileIds.last),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.conflictPreserved,
          ),
        ),
      );

      // captureLocalChanges & syncWithTransport emit ZERO file.delete ops!
      final syncWhilePending = await nodeA.engine.syncWithTransport(
        link.transport,
      );
      expect(syncWhilePending.pushedOps, equals(0));
      expect(nodeB.vault.index.activeCount(), equals(25));

      // After user confirms the pending bulk delete batch, deletions sync and
      // move into B's `.blink/trash/`!
      final confirmed = await nodeA.vault.scanner.confirmPendingDeletes(
        scanReport.pendingDeleteBatchId!,
      );
      expect(confirmed, equals(22));
      expect(nodeA.engine.hasPendingBulkExternalDeletes(), isFalse);

      final syncAfterConfirm = await nodeA.engine.syncWithTransport(
        link.transport,
      );
      expect(syncAfterConfirm.pushedOps, equals(22));
      expect(nodeB.vault.index.activeCount(), equals(3));
      expect(nodeB.vault.trash.listItems().length, equals(22));
    });

    test('privacy latch (private wins; only explicit privacy.downgrade downgrades), private folders, row entities by file_id, and legacy_entry_id', () async {
      final receivedOnB = <FileSyncRowEntity>[];
      final nodeA = await openNode('priv-row-a', deviceName: 'Desktop-A');
      final nodeB = await openNode(
        'priv-row-b',
        deviceName: 'Laptop-B',
        rowHandlers: <String, FileSyncRowEntityHandler>{
          FileSyncEntityTypes.rawAnnotation: (tx, op, row) =>
              receivedOnB.add(row),
          FileSyncEntityTypes.taskPlan: (tx, op, row) => receivedOnB.add(row),
          'ai_entry_enrichment': (tx, op, row) => receivedOnB.add(row),
        },
      );
      final link = await pairDirect(nodeB.engine, nodeA.engine);

      // 1. Private folder `.blink-private` syncs and marks child file private.
      await nodeA.engine.createAndRecordFolder('私密夹', isPrivate: true);
      final folderNote = await nodeA.engine.writeAndRecordString(
        osRelPath: '私密夹/日志.md',
        content: '文件夹内私密内容',
      );
      expect(
        nodeA.engine.getFilePrivacy(folderNote.file.fileId).level,
        equals(PrivacyLevel.private),
      );

      // 2. Normal file with legacy_entry_id + row-level entities (`raw_annotation`, `task_plan`, `ai_*`).
      final legacyUuid = generateUuidV7();
      final normalNote = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/伴读.md',
        content: '# 读书笔记\n- [ ] 复盘重点',
        legacyEntryId: legacyUuid,
      );
      final annId = generateUuidV7();
      final planId = generateUuidV7();
      final aiId = generateUuidV7();
      await nodeA.engine.recordRowEntityChange(
        entityLayer: SyncEntityLayer.raw,
        entityType: FileSyncEntityTypes.rawAnnotation,
        entityId: annId,
        fileId: normalNote.file.fileId,
        payload: <String, Object?>{'quoted_excerpt': '原文摘录', 'note_md': '我的批注'},
      );
      await nodeA.engine.recordRowEntityChange(
        entityLayer: SyncEntityLayer.raw,
        entityType: FileSyncEntityTypes.taskPlan,
        entityId: planId,
        fileId: normalNote.file.fileId,
        payload: <String, Object?>{
          'fingerprint': 'fp-1',
          'focus_date': '2026-12-06',
        },
      );
      await nodeA.engine.recordRowEntityChange(
        entityLayer: SyncEntityLayer.ai,
        entityType: 'ai_entry_enrichment',
        entityId: aiId,
        fileId: normalNote.file.fileId,
        payload: <String, Object?>{
          'intent_tags': <String>['读书'],
        },
      );

      // 3. Tagged `#private` note that will later be explicitly downgraded.
      final taggedNote = await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/临时私密.md',
        content: '暂时私密 #private',
      );
      await nodeA.engine.syncWithTransport(link.transport);

      // Verify private folder + marker + privacy + legacy_entry_id + row entities converged on B.
      expect(
        nodeB.vault.layout.fileOf('私密夹/.blink-private').existsSync(),
        isTrue,
      );
      expect(
        nodeB.engine.getFilePrivacy(folderNote.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      final legacyMatch = nodeB.engine.findByLegacyEntryId(legacyUuid);
      expect(legacyMatch, isNotNull);
      expect(legacyMatch!.file.fileId, equals(normalNote.file.fileId));
      expect(
        legacyMatch.migrationBaseSha256,
        equals(normalNote.file.contentSha256),
      );

      expect(
        receivedOnB.map((r) => r.entityType).toSet(),
        equals(<String>{
          FileSyncEntityTypes.rawAnnotation,
          FileSyncEntityTypes.taskPlan,
          'ai_entry_enrichment',
        }),
      );
      expect(
        nodeB.engine.listRowEntities(fileId: normalNote.file.fileId),
        hasLength(3),
      );
      // INV-01: AI enrichment did NOT alter disk file bytes.
      expect(
        await nodeB.vault.layout.fileOf('笔记/伴读.md').readAsString(),
        equals('# 读书笔记\n- [ ] 复盘重点'),
      );

      // 4. Removing `#private` tag alone MUST keep file sticky-private across sync!
      await nodeA.engine.writeAndRecordString(
        osRelPath: '笔记/临时私密.md',
        content: '已移除标签但未显式降级',
      );
      await nodeA.engine.syncWithTransport(link.transport);
      expect(
        nodeA.engine.getFilePrivacy(taggedNote.file.fileId).level,
        equals(PrivacyLevel.private),
      );
      expect(
        nodeB.engine.getFilePrivacy(taggedNote.file.fileId).level,
        equals(PrivacyLevel.private),
      );

      // Downgrade without `allowPrivacyDowngrade: true` is refused.
      await expectLater(
        () => nodeA.engine.downgradeFilePrivacy(taggedNote.file.fileId),
        throwsA(
          isA<BlinkException>().having(
            (e) => e.code,
            'code',
            BlinkErrorCode.privacyBlocked,
          ),
        ),
      );

      // Explicit `privacy.downgrade` downgrades both A and B!
      await nodeA.engine.downgradeFilePrivacy(
        taggedNote.file.fileId,
        allowPrivacyDowngrade: true,
      );
      await nodeA.engine.syncWithTransport(link.transport);
      expect(
        nodeA.engine.getFilePrivacy(taggedNote.file.fileId).level,
        equals(PrivacyLevel.normal),
      );
      expect(
        nodeB.engine.getFilePrivacy(taggedNote.file.fileId).level,
        equals(PrivacyLevel.normal),
      );

      // 5. Folder create & empty folder delete (non-empty unsynced folder on receiver stays intact).
      await nodeA.engine.createAndRecordFolder('空目录');
      await nodeA.engine.createAndRecordFolder('非空保护目录');
      await nodeA.engine.syncWithTransport(link.transport);
      expect(nodeB.vault.layout.directoryOf('空目录').existsSync(), isTrue);
      expect(nodeB.vault.layout.directoryOf('非空保护目录').existsSync(), isTrue);

      // Add an unsynced local file in B's `非空保护目录`.
      await nodeB.vault.layout
          .fileOf('非空保护目录/local_only.txt')
          .writeAsString('keep me');
      await nodeA.engine.deleteAndRecordFolder('空目录');
      await nodeA.engine.deleteAndRecordFolder('非空保护目录');
      await nodeA.engine.syncWithTransport(link.transport);

      expect(nodeB.vault.layout.directoryOf('空目录').existsSync(), isFalse);
      expect(
        nodeB.vault.layout.fileOf('非空保护目录/local_only.txt').existsSync(),
        isTrue,
      );
    });
  });
}
