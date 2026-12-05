import 'dart:async';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Synthetic watch hub for deterministic tests. Works on both Windows/macOS
/// (recursive root stream) and Linux (per-directory streams) plus the parent
/// directory sentinel.
final class _FakeWatchHub {
  _FakeWatchHub(Directory vaultDir)
    : rootPath = p.normalize(p.absolute(vaultDir.path)),
      parentPath = p.dirname(p.normalize(p.absolute(vaultDir.path)));

  final String rootPath;
  final String parentPath;

  final List<StreamController<FileSystemEvent>> rootControllers =
      <StreamController<FileSystemEvent>>[];
  final List<StreamController<FileSystemEvent>> sentinelControllers =
      <StreamController<FileSystemEvent>>[];
  final List<StreamController<FileSystemEvent>> allControllers =
      <StreamController<FileSystemEvent>>[];
  int activeSubscriptions = 0;
  Object? failRootWith;
  int failRootStreamErrors = 0;
  bool syncStreamError = false;

  StreamController<FileSystemEvent> get root => rootControllers.last;
  StreamController<FileSystemEvent> get sentinel => sentinelControllers.last;

  Stream<FileSystemEvent> factory(Directory dir, {required bool recursive}) {
    final norm = p.normalize(p.absolute(dir.path));
    if (p.equals(norm, rootPath) && failRootWith != null) {
      throw failRootWith!;
    }
    final isRoot = p.equals(norm, rootPath);
    final shouldFailNow = isRoot && failRootStreamErrors > 0;
    if (shouldFailNow) {
      failRootStreamErrors--;
    }
    late final StreamController<FileSystemEvent> controller;
    controller = StreamController<FileSystemEvent>(
      sync: shouldFailNow && syncStreamError,
      onListen: () {
        activeSubscriptions++;
        if (shouldFailNow) {
          controller.addError(
            const FileSystemException('Directory watcher closed unexpectedly'),
          );
        }
      },
      onCancel: () => activeSubscriptions--,
    );
    allControllers.add(controller);
    if (isRoot) {
      rootControllers.add(controller);
    } else if (p.equals(norm, parentPath)) {
      sentinelControllers.add(controller);
    }
    return controller.stream;
  }

  Future<void> dispose() async {
    for (final c in allControllers) {
      if (!c.isClosed) {
        await c.close();
      }
    }
  }
}

void main() {
  late Directory tempRoot;
  late Directory vaultDir;
  late FileVault vault;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_watcher_test_');
    vaultDir = Directory(p.join(tempRoot.path, 'vault'));
    await vaultDir.create();
    vault = await FileVault.create(
      FileVaultConfig(
        vaultDir: vaultDir,
        expectedChannel: BlinkChannel.blinkDev,
        deviceName: 'Test Device',
      ),
    );
  });

  tearDown(() async {
    await vault.close();
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  String absOf(String rel) =>
      p.joinAll(<String>[vaultDir.path, ...rel.split('/')]);

  File write(String rel, String content) {
    final file = File(absOf(rel));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    return file;
  }

  for (final perDirectory in <bool>[false, true]) {
    final modeLabel = perDirectory ? 'per-directory' : 'recursive';
    group('deterministic watcher ($modeLabel, injected event streams)', () {
      late _FakeWatchHub hub;
      late DateTime now;
      late DefaultVaultWatcher watcher;
      late List<VaultChangeBatch> batches;
      late List<VaultWatchState> states;
      late StreamSubscription<VaultChangeBatch> batchSub;
      late StreamSubscription<VaultWatchState> stateSub;

      void initWatcher({
        VaultWatcherConfig config = const VaultWatcherConfig(
          debounce: Duration(milliseconds: 30),
          maxBatchWait: Duration(milliseconds: 120),
          overflowBackoff: <Duration>[
            Duration(milliseconds: 10),
            Duration(milliseconds: 10),
          ],
          unavailableRetry: Duration(milliseconds: 30),
          unavailableRetryMax: Duration(milliseconds: 60),
        ),
        FileVaultLayout? layout,
      }) {
        watcher = DefaultVaultWatcher(
          layout: layout ?? vault.layout,
          config: config,
          watchFactory: hub.factory,
          clock: () => now,
          perDirectoryOverride: perDirectory,
        );
        batches = <VaultChangeBatch>[];
        states = <VaultWatchState>[];
        batchSub = watcher.batches.listen(batches.add);
        stateSub = watcher.stateChanges.listen(states.add);
      }

      setUp(() {
        hub = _FakeWatchHub(vaultDir);
        now = DateTime.utc(2026, 12, 5, 9);
        initWatcher();
      });

      tearDown(() async {
        await watcher.stop();
        await batchSub.cancel();
        await stateSub.cancel();
        await hub.dispose();
      });

      Future<VaultChangeBatch> nextBatch({
        Duration timeout = const Duration(seconds: 2),
      }) => watcher.batches.first.timeout(timeout);

      test(
        'start/stop lifecycle is idempotent and cancels all streams',
        () async {
          expect(watcher.state, VaultWatchState.idle);
          await watcher.start();
          await watcher.start(); // idempotent
          expect(watcher.state, VaultWatchState.active);
          expect(hub.rootControllers, hasLength(1));
          expect(hub.sentinelControllers, hasLength(1));
          expect(hub.activeSubscriptions, greaterThanOrEqualTo(2));

          await watcher.stop();
          await watcher.stop(); // idempotent
          expect(watcher.state, VaultWatchState.idle);
          expect(hub.activeSubscriptions, 0);
          expect(states, <VaultWatchState>[
            VaultWatchState.active,
            VaultWatchState.idle,
          ]);
        },
      );

      test('filters reserved, hidden, temp and nested paths while keeping '
          '.blink-private and MOVE.destination', () async {
        write(
          'nested/vault.json',
          FileVaultMetaStore.encode(
            FileVaultMeta.create(channel: BlinkChannel.blink),
          ),
        );
        await watcher.start();

        // All of these must be dropped.
        hub.root.add(
          FileSystemModifyEvent(absOf('.blink/db/blink.db-wal'), false, true),
        );
        hub.root.add(FileSystemModifyEvent(absOf('vault.json'), false, true));
        hub.root.add(FileSystemCreateEvent(absOf('.hidden.md'), false));
        hub.root.add(FileSystemCreateEvent(absOf('.git/HEAD'), false));
        hub.root.add(FileSystemCreateEvent(absOf('nested/inner.md'), false));
        hub.root.add(
          FileSystemCreateEvent(absOf('.note.md.12345.abcd.blink-tmp'), false),
        );
        hub.root.add(
          FileSystemModifyEvent(
            absOf('.note.md.12345.abcd.blink-tmp'),
            false,
            true,
          ),
        );

        // Atomic overwrite: DELETE(note.md) + MOVE(.tmp -> note.md) must keep
        // note.md as dirty (not drop MOVE!).
        hub.root.add(FileSystemDeleteEvent(absOf('note.md'), false));
        hub.root.add(
          FileSystemMoveEvent(
            absOf('.note.md.12345.abcd.blink-tmp'),
            false,
            absOf('note.md'),
          ),
        );
        // .blink-private is always allowed.
        hub.root.add(
          FileSystemCreateEvent(absOf('secret/.blink-private'), false),
        );

        final batch = await nextBatch();
        expect(batch.requiresFullScan, isFalse);
        expect(batch.moves, isEmpty);
        expect(batch.dirtyOsRelPaths, <String>{
          'note.md',
          'secret/.blink-private',
        });
      });

      test('in-vault moves preserve VaultPathMove; cross-boundary moves dirty '
          'only the in-vault side', () async {
        await watcher.start();

        hub.root.add(FileSystemMoveEvent(absOf('a.md'), false, absOf('b.md')));
        hub.root.add(
          FileSystemMoveEvent(absOf('folder'), true, absOf('folder2')),
        );
        // Moved in from outside the vault.
        hub.root.add(
          FileSystemMoveEvent(
            p.join(tempRoot.path, 'outside.md'),
            false,
            absOf('imported.md'),
          ),
        );
        // Moved out of the vault.
        hub.root.add(
          FileSystemMoveEvent(
            absOf('exported.md'),
            false,
            p.join(tempRoot.path, 'exported.md'),
          ),
        );
        // Directory create (e.g. moved-in folder on Windows).
        hub.root.add(FileSystemCreateEvent(absOf('new_dir'), true));

        final batch = await nextBatch();
        expect(batch.requiresFullScan, isFalse);
        expect(batch.moves, hasLength(2));
        expect(batch.moves[0].fromOsRelPath, 'a.md');
        expect(batch.moves[0].toOsRelPath, 'b.md');
        expect(batch.moves[0].isDirectory, isFalse);
        expect(batch.moves[1].fromOsRelPath, 'folder');
        expect(batch.moves[1].toOsRelPath, 'folder2');
        expect(batch.moves[1].isDirectory, isTrue);
        expect(batch.dirtyOsRelPaths, <String>{
          'imported.md',
          'exported.md',
          'new_dir',
        });
      });

      test(
        'debounces bursts and respects maxBatchWait under sustained load',
        () async {
          await watcher.stop();
          await batchSub.cancel();
          await stateSub.cancel();
          initWatcher(
            config: const VaultWatcherConfig(
              debounce: Duration(milliseconds: 60),
              maxBatchWait: Duration(milliseconds: 140),
            ),
          );
          await watcher.start();

          // Emit one event every 25 ms (faster than the 60 ms debounce) for 200 ms:
          // maxBatchWait must still flush at least one batch before the trickle ends.
          final first = Completer<VaultChangeBatch>();
          final sub = watcher.batches.listen((b) {
            if (!first.isCompleted) {
              first.complete(b);
            }
          });
          final sw = Stopwatch()..start();
          for (var i = 0; i < 8; i++) {
            hub.root.add(FileSystemModifyEvent(absOf('f$i.md'), false, true));
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          final batch = await first.future.timeout(const Duration(seconds: 2));
          expect(batch.dirtyOsRelPaths, isNotEmpty);
          expect(sw.elapsedMilliseconds, lessThan(1500));
          await sub.cancel();
        },
      );

      test('dirty path storm upgrades to requiresFullScan', () async {
        await watcher.stop();
        await batchSub.cancel();
        await stateSub.cancel();
        initWatcher(
          config: const VaultWatcherConfig(
            debounce: Duration(milliseconds: 25),
            maxBatchWait: Duration(milliseconds: 100),
            stormDirtyPathThreshold: 5,
          ),
        );
        await watcher.start();

        for (var i = 0; i < 6; i++) {
          hub.root.add(FileSystemCreateEvent(absOf('s$i.md'), false));
        }
        final batch = await nextBatch();
        expect(batch.requiresFullScan, isTrue);
        expect(batch.reason, 'storm');
        expect(batch.dirtyOsRelPaths, isEmpty);
      });

      test('event-rate storm (> stormEventsPerSecond) upgrades to '
          'requiresFullScan', () async {
        await watcher.stop();
        await batchSub.cancel();
        await stateSub.cancel();
        initWatcher(
          config: const VaultWatcherConfig(
            debounce: Duration(milliseconds: 25),
            maxBatchWait: Duration(milliseconds: 100),
            stormDirtyPathThreshold: 500,
            stormEventsPerSecond: 10,
          ),
        );
        await watcher.start();

        // Same path 12 times inside the same second (dirty count is 1, rate > 10).
        for (var i = 0; i < 12; i++) {
          hub.root.add(FileSystemModifyEvent(absOf('hot.md'), false, true));
        }
        final batch = await nextBatch();
        expect(batch.requiresFullScan, isTrue);
        expect(batch.reason, 'storm');
      });

      test('overflow re-subscribes first, emits full scan, and stays live', () async {
        await watcher.start();
        expect(hub.rootControllers, hasLength(1));

        // Pending event before overflow is folded into the overflow full scan.
        hub.root.add(FileSystemCreateEvent(absOf('before.md'), false));
        hub.root.addError(
          const FileSystemException('Directory watcher closed unexpectedly'),
        );

        final scanBatch = await nextBatch();
        expect(scanBatch.requiresFullScan, isTrue);
        expect(scanBatch.reason, 'overflow');
        expect(watcher.state, VaultWatchState.active);
        // Re-subscribed before emitting the full scan batch.
        expect(hub.rootControllers, hasLength(2));

        // Post-recovery live events work on the new subscription.
        hub.root.add(FileSystemCreateEvent(absOf('after.md'), false));
        final liveBatch = await nextBatch();
        expect(liveBatch.requiresFullScan, isFalse);
        expect(liveBatch.dirtyOsRelPaths, <String>{'after.md'});
      });

      test(
        'three overflows inside overflowWindow degrade to degradedPolling',
        () async {
          await watcher.start();

          for (var i = 0; i < 2; i++) {
            hub.root.addError(
              const FileSystemException(
                'Directory watcher closed unexpectedly',
              ),
            );
            final b = await nextBatch();
            expect(b.requiresFullScan, isTrue);
            expect(watcher.state, VaultWatchState.active);
            now = now.add(const Duration(seconds: 5));
          }

          // Third overflow inside the 60 s window triggers degradation.
          hub.root.addError(
            const FileSystemException('Directory watcher closed unexpectedly'),
          );
          final degradedBatch = await nextBatch();
          expect(degradedBatch.requiresFullScan, isTrue);
          expect(watcher.state, VaultWatchState.degradedPolling);
        },
      );

      test('parent sentinel detects root rename, drops phantom events, and '
          'recovers when the same vault returns', () async {
        await watcher.start();

        // Queue a phantom delete right as the root is renamed away.
        hub.root.add(FileSystemDeleteEvent(absOf('note.md'), false));
        final renamed = Directory(p.join(tempRoot.path, 'vault_moved'));
        await vault.close();
        vaultDir.renameSync(renamed.path);
        hub.sentinel.add(
          FileSystemMoveEvent(vaultDir.path, true, renamed.path),
        );

        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(watcher.state, VaultWatchState.vaultUnavailable);
        // INV-11: zero delete batches emitted.
        expect(batches, isEmpty);

        // Put a DIFFERENT vault at the original path: must stay unavailable!
        final imposter = await FileVault.create(
          FileVaultConfig(
            vaultDir: vaultDir,
            expectedChannel: BlinkChannel.blinkDev,
          ),
        );
        await imposter.close();
        await Future<void>.delayed(const Duration(milliseconds: 90));
        expect(watcher.state, VaultWatchState.vaultUnavailable);

        // Restore the ORIGINAL vault: watcher recovers and requests full scan.
        vaultDir.deleteSync(recursive: true);
        renamed.renameSync(vaultDir.path);
        final recovered = await nextBatch();
        expect(watcher.state, VaultWatchState.active);
        expect(recovered.requiresFullScan, isTrue);
        expect(recovered.reason, 'vault_available');
      });

      test(
        'starting on a missing root enters vaultUnavailable without throwing',
        () async {
          await watcher.stop();
          await batchSub.cancel();
          await stateSub.cancel();
          final missing = Directory(p.join(tempRoot.path, 'not_mounted'));
          initWatcher(layout: FileVaultLayout(missing));
          await watcher.start();
          expect(watcher.state, VaultWatchState.vaultUnavailable);
          expect(batches, isEmpty);
        },
      );

      test(
        'deleting vault.json triggers vaultUnavailable with no delete batch',
        () async {
          await watcher.start();
          hub.root.add(FileSystemDeleteEvent(absOf('a.md'), false));
          vault.layout.vaultJsonFile.deleteSync();
          hub.root.add(FileSystemDeleteEvent(absOf('vault.json'), false));
          await Future<void>.delayed(const Duration(milliseconds: 60));
          expect(watcher.state, VaultWatchState.vaultUnavailable);
          expect(batches, isEmpty);
        },
      );

      test(
        'requestFullScan emits immediately and applies 2 s focus cooldown',
        () async {
          await watcher.start();

          watcher.requestFullScan('focus');
          watcher.requestFullScan('focus'); // inside 2 s cooldown -> dropped
          now = now.add(const Duration(seconds: 2));
          watcher.requestFullScan('focus'); // cooldown expired -> emitted
          watcher.requestFullScan('manual'); // non-focus not throttled

          await Future<void>.delayed(const Duration(milliseconds: 10));
          expect(batches, hasLength(3));
          expect(batches.map((b) => b.reason).toList(), <String?>[
            'focus',
            'focus',
            'manual',
          ]);
          expect(batches.every((b) => b.requiresFullScan), isTrue);
        },
      );

      test(
        'start recovers cleanly when the first root watch errors immediately',
        () async {
          hub.failRootStreamErrors = 1;
          hub.syncStreamError = true;
          await watcher.start();

          final scan = await nextBatch();
          expect(scan.requiresFullScan, isTrue);
          expect(watcher.state, VaultWatchState.active);
          expect(hub.rootControllers, hasLength(2));
          expect(hub.sentinelControllers, hasLength(1));

          hub.root.add(FileSystemCreateEvent(absOf('recovered.md'), false));
          final live = await nextBatch();
          expect(live.dirtyOsRelPaths, <String>{'recovered.md'});
        },
      );

      test(
        'recovery from vaultUnavailable retries if the first root watch errors '
        'immediately',
        () async {
          // Start with vault.json removed so the watcher begins unavailable.
          final savedMeta = vault.layout.vaultJsonFile.readAsStringSync();
          vault.layout.vaultJsonFile.deleteSync();
          await watcher.start();
          expect(watcher.state, VaultWatchState.vaultUnavailable);

          // Restore vault.json, but make the first attach fail immediately.
          hub.failRootStreamErrors = 1;
          hub.syncStreamError = false;
          vault.layout.vaultJsonFile.writeAsStringSync(savedMeta);

          final scan = await nextBatch();
          expect(scan.requiresFullScan, isTrue);
          expect(watcher.state, VaultWatchState.active);
          expect(hub.rootControllers, hasLength(2));
          expect(hub.sentinelControllers, hasLength(1));

          hub.root.add(FileSystemCreateEvent(absOf('back.md'), false));
          final live = await nextBatch();
          expect(live.dirtyOsRelPaths, <String>{'back.md'});
        },
      );

      test('repeated immediate root watch errors on start degrade instead of '
          'deadlocking', () async {
        hub.failRootStreamErrors = 3;
        hub.syncStreamError = true;
        await watcher.start();

        final degraded = await nextBatch();
        expect(degraded.requiresFullScan, isTrue);
        expect(watcher.state, VaultWatchState.degradedPolling);
        expect(hub.rootControllers, hasLength(3));
        // Allow async cancel callbacks to complete and confirm zero leaked subs.
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(hub.activeSubscriptions, 0);
      });
    });
  }

  group('per-directory (Linux inotify) edge cases', () {
    test('synchronous listen error does not leak subscription or descend into subdirs', () async {
      write('sub/a.md', 'a');
      var watchedDirs = 0;
      var cancelled = 0;
      final watcher = DefaultVaultWatcher(
        layout: vault.layout,
        config: const VaultWatcherConfig(
          debounce: Duration(milliseconds: 20),
          maxBatchWait: Duration(milliseconds: 80),
          overflowBackoff: <Duration>[Duration(milliseconds: 10)],
          degradeAfterOverflows: 1,
        ),
        perDirectoryOverride: true,
        watchFactory: (dir, {required bool recursive}) {
          watchedDirs++;
          return _SyncErrorWatchStream(
            const FileSystemException(
              'inotify watch limit reached',
              '',
              OSError('No space left on device', 28),
            ),
            onCancel: () => cancelled++,
          );
        },
      );
      final batches = <VaultChangeBatch>[];
      final sub = watcher.batches.listen(batches.add);
      try {
        await watcher.start();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(watcher.state, VaultWatchState.degradedPolling);
        // Stopped immediately at root; never descended into `sub/`.
        expect(watchedDirs, 1);
        expect(cancelled, 1);
        expect(batches, hasLength(1));
        expect(batches.single.requiresFullScan, isTrue);
        expect(batches.single.reason, 'enospc');
      } finally {
        await watcher.stop();
        await sub.cancel();
      }
    });
  });

  group('real Directory.watch loopback', () {
    test('detects external create, modify, rename, delete and suppresses own '
        'atomic writes', () async {
      final index = VaultFileIndex(
        db: () => vault.mainDatabase,
        runWriteTx: vault.writeTransaction,
        logicalPath: (path) => path,
        pathKey: (path) => path.toLowerCase(),
      );
      final echo = DefaultEchoSuppressor(pathKey: (path) => path.toLowerCase());
      final history = _RecordingHistory();
      final scanner = DefaultVaultScanner(
        layout: vault.layout,
        expectedMeta: vault.meta,
        db: () => vault.mainDatabase,
        runWriteTx: vault.writeTransaction,
        index: index,
        history: history,
        echo: echo,
        config: const VaultScannerConfig(
          bulkDeleteAbsoluteThreshold: 20,
          bulkDeleteRatioThreshold:
              1.0, // allow single-file delete in tiny test vault
          yieldInterval: Duration.zero,
        ),
        logicalPath: (path) => path,
      );
      final watcher = DefaultVaultWatcher(
        layout: vault.layout,
        config: const VaultWatcherConfig(
          debounce: Duration(milliseconds: 100),
          maxBatchWait: Duration(milliseconds: 400),
        ),
      );
      final reports = <ScanReport>[];
      var chain = Future<void>.value();
      final sub = watcher.batches.listen((batch) {
        chain = chain.then((_) async {
          reports.add(await scanner.reconcileChanges(batch));
        });
      });

      Future<void> waitUntil(
        bool Function() predicate, {
        Duration timeout = const Duration(seconds: 8),
      }) async {
        final deadline = DateTime.now().add(timeout);
        while (!predicate()) {
          await chain;
          if (predicate()) {
            return;
          }
          if (DateTime.now().isAfter(deadline)) {
            fail('Condition not met within $timeout');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      try {
        await watcher.start();
        expect(watcher.state, VaultWatchState.active);

        // 1. External create.
        write('hello.md', 'version 1');
        await waitUntil(() => index.activeByOsRelPath('hello.md') != null);
        final id = index.activeByOsRelPath('hello.md')!.fileId;
        expect(history.origins, <RevisionOrigin>[RevisionOrigin.external]);

        // 2. BLINK self atomic write: must be swallowed (0 new external history).
        final selfBytes = 'version 2 from blink'.codeUnits;
        final selfSha = sha256OfBytes(selfBytes);
        final ticket = echo.beginSelfWrite('hello.md', selfSha);
        final tmp = File(absOf('.hello.md.99.cafe.blink-tmp'));
        tmp.writeAsBytesSync(selfBytes, flush: true);
        tmp.renameSync(absOf('hello.md'));
        final stat = File(absOf('hello.md')).statSync();
        index.updateContent(
          id,
          byteSize: stat.size,
          mtimeMs: stat.modified.millisecondsSinceEpoch,
          contentSha256: selfSha,
        );
        echo.commitSelfWrite(ticket);
        await Future<void>.delayed(const Duration(milliseconds: 400));
        await chain;
        expect(history.origins, hasLength(1), reason: 'self write is an echo');

        // 3. External modification inside the echo TTL: must be caught.
        write('hello.md', 'version 3 external');
        await waitUntil(
          () =>
              index.activeByOsRelPath('hello.md')?.contentSha256 ==
              sha256OfBytes('version 3 external'.codeUnits),
        );
        expect(history.origins, hasLength(2));

        // 4. External rename: keeps file_id.
        File(absOf('hello.md')).renameSync(absOf('moved.md'));
        await waitUntil(() => index.activeByOsRelPath('moved.md') != null);
        expect(index.activeByOsRelPath('moved.md')!.fileId, id);
        expect(index.activeByOsRelPath('hello.md'), isNull);

        // 5. External delete.
        File(absOf('moved.md')).deleteSync();
        await waitUntil(() => index.activeByOsRelPath('moved.md') == null);
        expect(index.byId(id)!.isDeleted, isTrue);
      } finally {
        await watcher.stop();
        await sub.cancel();
        await chain;
      }
    });

    test(
      'stop releases OS handles so the parent directory can be renamed',
      () async {
        final parent = Directory(p.join(tempRoot.path, 'parent_box'));
        final nestedVaultDir = Directory(p.join(parent.path, 'v'));
        await nestedVaultDir.create(recursive: true);
        final nestedVault = await FileVault.create(
          FileVaultConfig(
            vaultDir: nestedVaultDir,
            expectedChannel: BlinkChannel.blinkDev,
          ),
        );
        final watcher = DefaultVaultWatcher(layout: nestedVault.layout);
        await watcher.start();
        expect(watcher.state, VaultWatchState.active);
        await watcher.stop();
        await nestedVault.close();

        // On Windows, any lingering ReadDirectoryChangesW handle makes this
        // fail with osCode = 5 (ERROR_ACCESS_DENIED).
        final renamed = Directory(p.join(tempRoot.path, 'parent_box_renamed'));
        parent.renameSync(renamed.path);
        expect(renamed.existsSync(), isTrue);
      },
    );

    test('parent sentinel detects a real root rename and emits zero delete batches', () async {
      final rootDir = Directory(p.join(tempRoot.path, 'live_vault'));
      await rootDir.create();
      final liveVault = await FileVault.create(
        FileVaultConfig(
          vaultDir: rootDir,
          expectedChannel: BlinkChannel.blinkDev,
        ),
      );
      // Close DB handles first so Windows allows renaming rootDir externally.
      final layout = liveVault.layout;
      await liveVault.close();

      final watcher = DefaultVaultWatcher(
        layout: layout,
        config: const VaultWatcherConfig(
          debounce: Duration(milliseconds: 100),
          maxBatchWait: Duration(milliseconds: 300),
          unavailableRetry: Duration(seconds: 10),
        ),
      );
      final batches = <VaultChangeBatch>[];
      final unavailable = Completer<void>();
      final batchSub = watcher.batches.listen(batches.add);
      final stateSub = watcher.stateChanges.listen((s) {
        if (s == VaultWatchState.vaultUnavailable && !unavailable.isCompleted) {
          unavailable.complete();
        }
      });
      try {
        await watcher.start();
        expect(watcher.state, VaultWatchState.active);

        final moved = Directory(p.join(tempRoot.path, 'live_vault_renamed'));
        rootDir.renameSync(moved.path);
        // Write inside the renamed folder: on Windows a zombie root watch
        // would emit phantom events at the old path if not detached.
        File(p.join(moved.path, 'after.md')).writeAsStringSync('phantom?');

        await unavailable.future.timeout(const Duration(seconds: 8));
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(watcher.state, VaultWatchState.vaultUnavailable);
        expect(batches, isEmpty);
      } finally {
        await watcher.stop();
        await batchSub.cancel();
        await stateSub.cancel();
      }
    });
  });
}

final class _RecordingHistory implements HistoryStore {
  final List<RevisionOrigin> origins = <RevisionOrigin>[];

  @override
  Future<FileRevision> recordTextVersion({
    required String fileId,
    required List<int> bytes,
    required RevisionOrigin origin,
    String? sha256,
    DateTime? seenAt,
  }) async {
    origins.add(origin);
    return FileRevision(
      revisionId: origins.length,
      fileId: fileId,
      sha256: sha256 ?? sha256OfBytes(bytes),
      byteSize: bytes.length,
      seenAtUtc: DateTime.now().toUtc(),
      origin: origin,
      deviceId: 'test',
      hasContent: true,
    );
  }

  @override
  FileRevision recordBinaryVersion({
    required String fileId,
    required String sha256,
    required int byteSize,
    required RevisionOrigin origin,
    DateTime? seenAt,
  }) {
    origins.add(origin);
    return FileRevision(
      revisionId: origins.length,
      fileId: fileId,
      sha256: sha256,
      byteSize: byteSize,
      seenAtUtc: DateTime.now().toUtc(),
      origin: origin,
      deviceId: 'test',
      hasContent: false,
    );
  }

  @override
  List<FileRevision> listRevisions(String fileId) => const <FileRevision>[];

  @override
  FileRevision? latestRevision(String fileId) => null;

  @override
  bool hasContent(String sha256) => false;

  @override
  Future<Never?> readContent(String sha256) async => null;
}

/// Custom stream whose `listen()` synchronously invokes `onError` before
/// returning the subscription, exercising `_watchTree`'s post-listen guard.
final class _SyncErrorWatchStream extends Stream<FileSystemEvent> {
  _SyncErrorWatchStream(this.error, {required this.onCancel});

  final Object error;
  final void Function() onCancel;

  @override
  StreamSubscription<FileSystemEvent> listen(
    void Function(FileSystemEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final sub = _NoopSubscription(onCancel);
    if (onError is void Function(Object, StackTrace)) {
      onError(error, StackTrace.current);
    } else if (onError is void Function(Object)) {
      onError(error);
    }
    return sub;
  }
}

final class _NoopSubscription implements StreamSubscription<FileSystemEvent> {
  _NoopSubscription(this._onCancel);

  final void Function() _onCancel;
  var _cancelled = false;

  @override
  Future<void> cancel() async {
    if (!_cancelled) {
      _cancelled = true;
      _onCancel();
    }
  }

  @override
  void onData(void Function(FileSystemEvent data)? handleData) {}

  @override
  void onError(Function? handleError) {}

  @override
  void onDone(void Function()? handleDone) {}

  @override
  void pause([Future<void>? resumeSignal]) {}

  @override
  void resume() {}

  @override
  bool get isPaused => false;

  @override
  Future<E> asFuture<E>([E? futureValue]) => Future<E>.value(futureValue as E);
}
