import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_vault_rules_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  Future<FileVault> createTestVault(
    String name, {
    VaultWatchStreamFactory? watchFactory,
  }) async {
    final dir = Directory(p.join(tempRoot.path, name));
    return FileVault.create(
      FileVaultConfig(
        vaultDir: dir,
        expectedChannel: BlinkChannel.blinkDev,
        watchFactory: watchFactory,
        watcherConfig: const VaultWatcherConfig(
          debounce: Duration(milliseconds: 20),
          maxBatchWait: Duration(milliseconds: 60),
        ),
      ),
    );
  }

  File writeDiskFile(FileVault vault, String relPath, String content) {
    final file = vault.layout.fileOf(relPath);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    return file;
  }

  File writeDiskBytes(FileVault vault, String relPath, Uint8List bytes) {
    final file = vault.layout.fileOf(relPath);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
    return file;
  }

  group('Declarative .blink-rules.json serialization & validation', () {
    test(
      'defaults, JSON round-trip, atomic write, LF endings, no BOM',
      () async {
        final defaults = VaultRulesConfig.defaults();
        expect(defaults.schemaVersion, vaultRulesSchemaVersion);
        expect(defaults.syncMaxFileSizeBytes, defaultSyncMaxFileSizeBytes);
        expect(defaults.ignoreRules, isEmpty);
        expect(defaults.directoryScopes, isEmpty);

        final agents = defaults.metaDocRules.firstWhere(
          (r) => r.pattern == 'AGENTS.md',
        );
        final claude = defaults.metaDocRules.firstWhere(
          (r) => r.pattern == 'CLAUDE.md',
        );
        final readme = defaults.metaDocRules.firstWhere(
          (r) => r.pattern == 'README.md',
        );
        expect(agents.enabled, isTrue);
        expect(claude.enabled, isTrue);
        expect(readme.enabled, isFalse);

        final custom = VaultRulesConfig(
          syncMaxFileSizeBytes: 50 * 1024 * 1024,
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              id: 'ign-scripts',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'scripts/',
              note: 'Helper scripts',
            ),
            VaultIgnoreRule.create(
              id: 'ign-glob',
              kind: VaultIgnoreRuleKind.glob,
              pattern: 'build/**',
            ),
            VaultIgnoreRule.create(
              id: 'ign-ext',
              kind: VaultIgnoreRuleKind.extension,
              pattern: '.TAR.GZ',
            ),
          ],
          metaDocRules: <WorkspaceMetaDocRule>[
            ...VaultRulesConfig.defaultMetaDocRules,
            WorkspaceMetaDocRule.create(
              id: 'meta-rules-dir',
              kind: WorkspaceMetaDocRuleKind.folderPrefix,
              pattern: 'ai-rules/',
              label: 'AI 规则目录',
            ),
          ],
          directoryScopes: <VaultDirectoryScopeRule>[
            VaultDirectoryScopeRule.create(
              id: 'scope-archive',
              folderPath: 'Archive/',
              excludeFromTasks: true,
              excludeFromDefaultSearchAndLinks: true,
              readOnlyNotice: true,
              readOnlyHint: '归档目录，修改前请确认',
            ),
          ],
          extra: const <String, Object?>{'future_flag': true},
        );

        final rulesFile = File(p.join(tempRoot.path, '.blink-rules.json'));
        await VaultRulesStore.writeAtomically(rulesFile, custom);
        final raw = await rulesFile.readAsString();
        expect(raw.startsWith('\uFEFF'), isFalse);
        expect(raw.contains('\r\n'), isFalse);
        expect(raw.endsWith('\n'), isTrue);

        final loaded = await VaultRulesStore.load(rulesFile);
        expect(loaded.existsOnDisk, isTrue);
        expect(loaded.hasError, isFalse);
        expect(loaded.config.syncMaxFileSizeBytes, 50 * 1024 * 1024);
        expect(loaded.config.ignoreRules.length, 3);
        expect(loaded.config.ignoreRules[0].pattern, 'scripts');
        expect(loaded.config.ignoreRules[2].pattern, 'tar.gz');
        expect(loaded.config.metaDocRules.length, 4);
        expect(loaded.config.directoryScopes.single.folderPath, 'Archive');
        expect(loaded.config.extra['future_flag'], isTrue);
      },
    );

    test(
      'corrupt or newer .blink-rules.json is preserved untouched on disk',
      () async {
        final vault = await createTestVault('corrupt_rules');
        addTearDown(vault.close);

        // Missing rules file loads defaults without creating the file.
        expect(vault.layout.rulesFile.existsSync(), isFalse);
        expect(vault.rulesLoadError, isNull);
        expect(vault.rules, VaultRulesConfig.defaults());

        // Corrupt JSON is preserved untouched and reported honestly (`INV-07`).
        const corruptText = '{ "schema_version": 1, invalid json';
        vault.layout.rulesFile.writeAsStringSync(corruptText);
        await vault.reloadRulesFromDisk();
        expect(vault.rulesLoadError, isNotNull);
        expect(vault.layout.rulesFile.readAsStringSync(), corruptText);
        expect(vault.rules, VaultRulesConfig.defaults());

        // Newer schema_version is preserved untouched and reported honestly.
        const newerText = '{"schema_version": 99}\n';
        vault.layout.rulesFile.writeAsStringSync(newerText);
        await vault.reloadRulesFromDisk();
        expect(vault.rulesLoadError, contains('99'));
        expect(vault.layout.rulesFile.readAsStringSync(), newerText);
        expect(vault.rules, VaultRulesConfig.defaults());
      },
    );

    test('rejects path traversal, absolute paths, control chars, and protected targets', () {
      for (final badPath in const <String>[
        '',
        '   ',
        '../outside',
        'a/../b',
        '/etc/passwd',
        r'\windows\system32',
        'X:'
            r'\synthetic\dir',
        r'\\server\share\dir',
        'bad\x00path',
        '.blink-rules.json',
        '.blink-private',
        'Diary/.blink-private',
        'vault.json',
        '.blink',
        '.blink/db',
      ]) {
        expect(
          () => VaultIgnoreRule.normalizePattern(
            VaultIgnoreRuleKind.pathPrefix,
            badPath,
          ),
          throwsFormatException,
          reason: 'Should reject pathPrefix "$badPath"',
        );
      }

      for (final badGlob in const <String>[
        '',
        '../**/*.log',
        '/abs/*.log',
        r'C:\*.bin',
        'a/../b/*.tmp',
      ]) {
        expect(
          () => VaultIgnoreRule.normalizePattern(
            VaultIgnoreRuleKind.glob,
            badGlob,
          ),
          throwsFormatException,
          reason: 'Should reject glob "$badGlob"',
        );
      }

      for (final badExt in const <String>[
        '',
        '.',
        '..',
        'a/b',
        '*.log',
        'a b',
      ]) {
        expect(
          () => VaultIgnoreRule.normalizePattern(
            VaultIgnoreRuleKind.extension,
            badExt,
          ),
          throwsFormatException,
          reason: 'Should reject extension "$badExt"',
        );
      }

      expect(
        () => WorkspaceMetaDocRule.normalizePattern(
          WorkspaceMetaDocRuleKind.fileName,
          'sub/AGENTS.md',
        ),
        throwsFormatException,
      );
      expect(
        () => VaultDirectoryScopeRule.normalizeFolderPath('../Archive'),
        throwsFormatException,
      );
      expect(VaultRulesConfig(syncMaxFileSizeBytes: -1).validate(), isNotEmpty);
    });
  });

  group('Matcher NFC, case-insensitivity, globs & protected markers', () {
    test('handles NFC/NFD, case folding, glob pruning, and protects .blink-rules.json / .blink-private', () {
      final config = VaultRulesConfig(
        ignoreRules: <VaultIgnoreRule>[
          VaultIgnoreRule.create(
            id: 'r1',
            kind: VaultIgnoreRuleKind.pathPrefix,
            pattern: 'Caf\u00E9/Scripts',
          ),
          VaultIgnoreRule.create(
            id: 'r2',
            kind: VaultIgnoreRuleKind.glob,
            pattern: 'build/**',
          ),
          VaultIgnoreRule.create(
            id: 'r3',
            kind: VaultIgnoreRuleKind.glob,
            pattern: '**/cache/*.tmp',
          ),
          VaultIgnoreRule.create(
            id: 'r4',
            kind: VaultIgnoreRuleKind.glob,
            pattern: '*private*',
          ),
          VaultIgnoreRule.create(
            id: 'r5',
            kind: VaultIgnoreRuleKind.extension,
            pattern: 'tar.gz',
          ),
          VaultIgnoreRule.create(
            id: 'r6',
            kind: VaultIgnoreRuleKind.glob,
            pattern: 'temp_dir/',
          ),
        ],
      );
      final matcher = VaultRulesMatcher(config);

      // NFD vs NFC + case insensitivity
      expect(matcher.isIgnored('cafe\u0301/SCRIPTS/run.py'), isTrue);
      expect(matcher.isIgnored('CAF\u00C9/scripts', isDirectory: true), isTrue);

      // `build/**` prunes `build` dir and ignores descendants, NOT a file literally named `build`
      expect(matcher.isIgnored('build', isDirectory: true), isTrue);
      expect(matcher.isIgnored('build/a/b.js', isDirectory: false), isTrue);
      expect(matcher.isIgnored('build', isDirectory: false), isFalse);

      // `**/cache/*.tmp`
      expect(matcher.isIgnored('cache/a.tmp'), isTrue);
      expect(matcher.isIgnored('deep/nested/cache/b.TMP'), isTrue);
      expect(matcher.isIgnored('deep/nested/cache/keep.md'), isFalse);

      // Compound extension (files only, not dirs)
      expect(matcher.isIgnored('backups/site.TAR.GZ'), isTrue);
      expect(
        matcher.isIgnored('backups/site.tar.gz', isDirectory: true),
        isFalse,
      );

      // Dir-only glob `temp_dir/`
      expect(matcher.isIgnored('sub/temp_dir', isDirectory: true), isTrue);
      expect(
        matcher.isIgnored('sub/temp_dir/file.txt', isDirectory: false),
        isTrue,
      );
      expect(matcher.isIgnored('sub/temp_dir', isDirectory: false), isFalse);

      // Protected system files: NEVER ignore `.blink-rules.json` or `.blink-private`
      // inside a non-ignored folder (`INV-03`).
      expect(matcher.isIgnored('.blink-rules.json'), isFalse);
      expect(matcher.isIgnored('.blink-private'), isFalse);
      expect(matcher.isIgnored('Diary/.blink-private'), isFalse);
      // Subfolder `.blink-private` inside an ignored folder follows the ignored parent.
      expect(matcher.isIgnored('Caf\u00E9/Scripts/.blink-private'), isTrue);
    });
  });

  group('Layer 1 complete ignore in scanner, watcher, FTS & incremental convergence', () {
    test('prunes newly ignored rows without deleting disk files or triggering bulk-delete guard', () async {
      final vault = await createTestVault('ignore_convergence');
      addTearDown(vault.close);

      writeDiskFile(vault, 'notes/keep.md', '# Keep\n\nUNIQUE_KEEP_TOKEN');
      writeDiskFile(vault, 'scripts/tool.md', '# Tool\n\nUNIQUE_SCRIPT_TOKEN');
      writeDiskFile(vault, 'assets/archive.iso', 'ISO_BINARY_DATA');
      writeDiskFile(vault, 'dist/out.log', 'LOG_OUTPUT_TOKEN');
      // Create 25 files (> bulkDeleteAbsoluteThreshold = 20) to prove ignoring
      // a big folder NEVER trips the bulk external delete guard!
      for (var i = 0; i < 25; i++) {
        writeDiskFile(
          vault,
          'bulk_build/gen_$i.md',
          '# Gen $i\n\nBULK_GEN_TOKEN_$i',
        );
      }

      await vault.scanAndDerive();
      expect(vault.index.activeByOsRelPath('scripts/tool.md'), isNotNull);
      expect(vault.index.activeByOsRelPath('assets/archive.iso'), isNotNull);
      expect(vault.index.activeByOsRelPath('dist/out.log'), isNotNull);
      expect(vault.index.activeByOsRelPath('bulk_build/gen_0.md'), isNotNull);
      expect((await vault.search.search('UNIQUE_SCRIPT_TOKEN')).length, 1);

      // Apply Layer 1 ignore rules via atomic saveRules().
      final applyRes = await vault.saveRules(
        vault.rules.copyWith(
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              id: 'ign-scripts',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'scripts',
            ),
            VaultIgnoreRule.create(
              id: 'ign-bulk',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'bulk_build',
            ),
            VaultIgnoreRule.create(
              id: 'ign-log',
              kind: VaultIgnoreRuleKind.glob,
              pattern: 'dist/*.log',
            ),
            VaultIgnoreRule.create(
              id: 'ign-iso',
              kind: VaultIgnoreRuleKind.extension,
              pattern: 'iso',
            ),
          ],
        ),
      );

      expect(vault.layout.rulesFile.existsSync(), isTrue);
      expect(applyRes.scan.pendingDeleteCount, 0);
      expect(vault.scanner.listPendingDeletes(), isEmpty);
      expect(applyRes.scan.prunedIgnored, 28);
      expect(applyRes.scan.deleted, 0);

      // User files MUST remain completely intact on disk (`INV-01`).
      expect(vault.layout.fileOf('scripts/tool.md').existsSync(), isTrue);
      expect(vault.layout.fileOf('assets/archive.iso').existsSync(), isTrue);
      expect(vault.layout.fileOf('dist/out.log').existsSync(), isTrue);
      expect(vault.layout.fileOf('bulk_build/gen_24.md').existsSync(), isTrue);

      // None of the ignored files remain in index, repository, or FTS.
      expect(vault.index.activeByOsRelPath('scripts/tool.md'), isNull);
      expect(vault.index.activeByOsRelPath('assets/archive.iso'), isNull);
      expect(vault.index.activeByOsRelPath('dist/out.log'), isNull);
      expect(vault.index.activeByOsRelPath('bulk_build/gen_0.md'), isNull);
      // `.blink-rules.json` is indexed for sync, but never exposed as a user file.
      expect(vault.index.activeByOsRelPath('.blink-rules.json'), isNotNull);
      expect(
        vault.repository.listFiles().map((r) => r.relPath),
        equals(<String>['notes/keep.md']),
      );
      expect(await vault.search.search('UNIQUE_SCRIPT_TOKEN'), isEmpty);
      expect(await vault.search.search('BULK_GEN_TOKEN_0'), isEmpty);
      expect((await vault.search.search('UNIQUE_KEEP_TOKEN')).length, 1);

      // Removing ignore rules incrementally converges back without data loss.
      await vault.saveRules(vault.rules.copyWith(ignoreRules: const []));
      expect(vault.index.activeByOsRelPath('scripts/tool.md'), isNotNull);
      expect((await vault.search.search('UNIQUE_SCRIPT_TOKEN')).length, 1);
    });

    test('watcher drops events for ignored paths while emitting normal & rules events', () async {
      final controller = StreamController<FileSystemEvent>.broadcast();
      addTearDown(controller.close);
      final vault = await createTestVault(
        'ignore_watcher',
        watchFactory: (_, {required bool recursive}) => controller.stream,
      );
      addTearDown(vault.close);

      await vault.saveRules(
        vault.rules.copyWith(
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              id: 'ign-scripts',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'scripts',
            ),
            VaultIgnoreRule.create(
              id: 'ign-log',
              kind: VaultIgnoreRuleKind.extension,
              pattern: 'log',
            ),
          ],
        ),
      );

      final batches = <VaultChangeBatch>[];
      final sub = vault.watcher.batches.listen(batches.add);
      addTearDown(sub.cancel);
      await vault.watcher.start();

      // Emit ignored events only -> should produce zero batches.
      controller.add(
        FileSystemCreateEvent(
          vault.layout.absolutePathOf('scripts/build.py'),
          false,
        ),
      );
      controller.add(
        FileSystemModifyEvent(
          vault.layout.absolutePathOf('notes/debug.log'),
          false,
          true,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(batches, isEmpty);

      // Emit a normal note event -> should arrive cleanly.
      controller.add(
        FileSystemCreateEvent(
          vault.layout.absolutePathOf('notes/fresh.md'),
          false,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(batches, hasLength(1));
      expect(batches.single.dirtyOsRelPaths, contains('notes/fresh.md'));
      expect(
        batches.single.dirtyOsRelPaths,
        isNot(contains('scripts/build.py')),
      );
    });
  });

  group('FileSyncEngine ignore rules, .blink-rules.json sync & single-file size protection', () {
    test('ignores Layer 1 paths, syncs .blink-rules.json, skips oversized upload/download honestly without blocking', () async {
      final vaultA = await createTestVault('sync_a');
      final vaultB = await createTestVault('sync_b');
      addTearDown(vaultA.close);
      addTearDown(vaultB.close);

      final engineA = FileSyncEngine(vault: vaultA);
      final engineB = FileSyncEngine(vault: vaultB);
      addTearDown(engineA.dispose);
      addTearDown(engineB.dispose);

      final server = FileDirectShelfServer(engine: engineB);
      await server.start(host: '127.0.0.1', port: 0);
      addTearDown(server.stop);

      final unauth = DirectShelfTransport.forFileSync(
        baseUri: server.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
        transportId: 'direct:test_b',
      );
      addTearDown(unauth.close);

      final pairing = server.createPairingCode();
      final paired = await unauth.pair(
        pairingCode: pairing.code,
        deviceId: vaultA.deviceId,
        deviceName: vaultA.deviceName,
      );
      final transport = unauth.withDeviceToken(paired.deviceToken);
      addTearDown(transport.close);

      // 1. Seed files on A: normal note, ignored script, and an oversized binary (2 KiB > 512 B cap).
      writeDiskFile(vaultA, 'notes/hello.md', '# Hello\n\nSynced note.');
      writeDiskFile(vaultA, 'scripts/local_only.py', 'print("ignored")');
      writeDiskFile(vaultA, 'notes/will_ignore_later.md', 'Initially synced.');
      final bigBytes = Uint8List.fromList(List<int>.filled(2048, 0x42));
      writeDiskBytes(vaultA, 'assets/big.bin', bigBytes);

      final rulesApply = await vaultA.saveRules(
        vaultA.rules.copyWith(
          syncMaxFileSizeBytes: 512,
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              id: 'ign-scripts',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'scripts',
            ),
          ],
        ),
      );

      // Scanner skipped hashing `assets/big.bin` so huge binaries never block scan (`INV-11`).
      expect(
        rulesApply.scan.skippedOversizedHashPaths,
        contains('assets/big.bin'),
      );
      final bigRecordBefore = vaultA.index.activeByOsRelPath('assets/big.bin')!;
      expect(bigRecordBefore.contentSha256, isNull);

      // Sync A <-> B.
      final run1 = await engineA.syncWithTransport(transport);

      // Normal files and `.blink-rules.json` synced to B; ignored & oversized did NOT.
      expect(vaultB.layout.fileOf('notes/hello.md').existsSync(), isTrue);
      expect(
        vaultB.layout.fileOf('notes/will_ignore_later.md').existsSync(),
        isTrue,
      );
      expect(vaultB.layout.rulesFile.existsSync(), isTrue);
      expect(vaultB.rules.syncMaxFileSizeBytes, 512);
      expect(
        vaultB.rules.ignoreRules.map((r) => r.pattern),
        contains('scripts'),
      );
      expect(
        vaultB.layout.fileOf('scripts/local_only.py').existsSync(),
        isFalse,
      );
      expect(vaultB.layout.fileOf('assets/big.bin').existsSync(), isFalse);

      // Oversized file stays intact locally and is honestly reported (`INV-01`, `INV-11`).
      expect(
        vaultA.layout.fileOf('assets/big.bin').readAsBytesSync(),
        bigBytes,
      );
      expect(
        run1.skippedOversizedFiles.map((f) => f.relPath),
        contains('assets/big.bin'),
      );
      expect(
        engineA.listOversizedSkippedFiles().map((f) => f.relPath),
        contains('assets/big.bin'),
      );
      expect(
        engineA
            .listNotices(onlyUnacknowledged: true)
            .any(
              (n) =>
                  n.kind == FileSyncEngine.oversizedSkippedNoticeKind &&
                  n.relPath == 'assets/big.bin',
            ),
        isTrue,
      );

      // 2. Ignoring an already-synced file on A must NEVER emit `file.delete` to trash B's copy!
      await vaultA.saveRules(
        vaultA.rules.copyWith(
          ignoreRules: <VaultIgnoreRule>[
            ...vaultA.rules.ignoreRules,
            VaultIgnoreRule.create(
              id: 'ign-later',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'notes/will_ignore_later.md',
            ),
          ],
        ),
      );
      await engineA.syncWithTransport(transport);
      expect(
        vaultA.layout.fileOf('notes/will_ignore_later.md').existsSync(),
        isTrue,
      );
      expect(
        vaultB.layout.fileOf('notes/will_ignore_later.md').existsSync(),
        isTrue,
      );

      // 3. Raising the size limit on both peers hashes & syncs `assets/big.bin` and clears the notice!
      await vaultA.saveRules(
        vaultA.rules.copyWith(syncMaxFileSizeBytes: 10 * 1024),
      );
      expect(
        vaultA.index.activeByOsRelPath('assets/big.bin')!.contentSha256,
        isNotNull,
      );
      // First push updated `.blink-rules.json` so B also lifts its 512 B cap, then sync `assets/big.bin`.
      await engineA.syncWithTransport(transport);
      expect(vaultB.rules.syncMaxFileSizeBytes, 10 * 1024);
      expect(vaultB.layout.fileOf('assets/big.bin').existsSync(), isTrue);
      expect(
        vaultB.layout.fileOf('assets/big.bin').readAsBytesSync(),
        bigBytes,
      );
      expect(engineA.listOversizedSkippedFiles(), isEmpty);

      // 4. Remote download oversized skip: lower B's cap to 256 B while A writes a 1 KiB file.
      await vaultB.saveRules(vaultB.rules.copyWith(syncMaxFileSizeBytes: 256));
      writeDiskFile(vaultA, 'notes/tiny_ok.md', 'ok');
      writeDiskBytes(
        vaultA,
        'assets/remote_big.bin',
        Uint8List.fromList(List<int>.filled(1024, 0x55)),
      );
      await vaultA.scanAndDerive();
      await engineA.captureLocalChanges();
      // Pull from A into B using a separate client transport or direct ingest:
      final serverA = FileDirectShelfServer(engine: engineA);
      await serverA.start(host: '127.0.0.1', port: 0);
      addTearDown(serverA.stop);
      final unauthB = DirectShelfTransport.forFileSync(
        baseUri: serverA.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
        transportId: 'direct:test_a',
      );
      addTearDown(unauthB.close);
      final pairA = serverA.createPairingCode();
      final pairedB = await unauthB.pair(
        pairingCode: pairA.code,
        deviceId: vaultB.deviceId,
        deviceName: vaultB.deviceName,
      );
      final transportB = unauthB.withDeviceToken(pairedB.deviceToken);
      addTearDown(transportB.close);

      // Sync B pulling from A (note: A's `.blink-rules.json` is older than B's newer one).
      final pullRun = await engineB.syncWithTransport(transportB);
      expect(vaultB.layout.fileOf('notes/tiny_ok.md').existsSync(), isTrue);
      expect(
        vaultB.layout.fileOf('assets/remote_big.bin').existsSync(),
        isFalse,
      );
      expect(
        pullRun.skippedOversizedFiles.map((f) => f.relPath),
        contains('assets/remote_big.bin'),
      );
      expect(
        engineB.listOversizedSkippedFiles().any(
          (f) =>
              f.relPath == 'assets/remote_big.bin' && f.direction == 'download',
        ),
        isTrue,
      );

      // 5. Pull-batch segmentation: A raises cap to 16 KiB and adds a 1.5 KiB file,
      //    then B pulls both in a single pull batch and immediately applies the new cap.
      await vaultA.saveRules(
        vaultA.rules.copyWith(syncMaxFileSizeBytes: 16 * 1024),
      );
      final pullUnlockedBytes = Uint8List.fromList(
        List<int>.filled(1536, 0x7A),
      );
      writeDiskBytes(vaultA, 'assets/pull_unlocked.bin', pullUnlockedBytes);
      await vaultA.scanAndDerive();
      await engineA.captureLocalChanges();
      await engineB.syncWithTransport(transportB);
      expect(vaultB.rules.syncMaxFileSizeBytes, 16 * 1024);
      expect(
        vaultB.layout.fileOf('assets/pull_unlocked.bin').readAsBytesSync(),
        pullUnlockedBytes,
      );
    });
  });

  group('Layer 2 workspace meta docs & directory scopes', () {
    test('meta docs stay on disk, excluded from Notes/Tasks/default search/wikilink short-name collision', () async {
      final vault = await createTestVault('meta_docs_layer2');
      addTearDown(vault.close);

      writeDiskFile(
        vault,
        'AGENTS.md',
        '# Workspace Agent Rules\n\n- [ ] Agent checklist item\n\nMETADOC_UNIQUE_ALPHA',
      );
      writeDiskFile(
        vault,
        'CLAUDE.md',
        '# Claude Rules\n\n- [ ] Claude task\n\nCLAUDE_META_TOKEN',
      );
      writeDiskFile(
        vault,
        'README.md',
        '# Vault Readme\n\nREADME_UNIQUE_TOKEN',
      );
      writeDiskFile(
        vault,
        'ai-rules/Style.md',
        '# AI Style Rule\n\n- [ ] Rule dir task\n\nRULEDIR_UNIQUE_BETA',
      );
      writeDiskFile(
        vault,
        'Notes/Style.md',
        '# My Writing Style\n\n- [ ] Real user task\n\nSee [[Style]] and [[ai-rules/Style.md]] and [[AGENTS.md]].',
      );
      writeDiskFile(
        vault,
        'Notes/README.md',
        '# Project Notes Readme\n\nSee [[README]].',
      );

      await vault.saveRules(
        vault.rules.copyWith(
          metaDocRules: <WorkspaceMetaDocRule>[
            ...VaultRulesConfig.defaultMetaDocRules,
            WorkspaceMetaDocRule.create(
              id: 'meta-ai-rules',
              kind: WorkspaceMetaDocRuleKind.folderPrefix,
              pattern: 'ai-rules',
            ),
          ],
        ),
      );

      // Meta docs stay on disk and are listed via dedicated meta-docs query.
      expect(vault.layout.fileOf('AGENTS.md').existsSync(), isTrue);
      expect(
        vault.repository.listWorkspaceMetaDocs().map((r) => r.relPath),
        equals(<String>['AGENTS.md', 'CLAUDE.md', 'ai-rules/Style.md']),
      );

      // Excluded from Notes mode (`README.md` stays in Notes while its preset is disabled).
      final notePaths = vault.repository
          .listNotes()
          .map((r) => r.relPath)
          .toList();
      expect(notePaths, contains('Notes/Style.md'));
      expect(notePaths, contains('Notes/README.md'));
      expect(notePaths, contains('README.md'));
      expect(notePaths, isNot(contains('AGENTS.md')));
      expect(notePaths, isNot(contains('CLAUDE.md')));
      expect(notePaths, isNot(contains('ai-rules/Style.md')));

      // Excluded from Tasks aggregation.
      final tasks = vault.repository.listTasks();
      expect(tasks.map((t) => t.title), equals(<String>['Real user task']));

      // Excluded from regular FTS search, included on-demand via `includeExcluded: true`.
      expect(await vault.search.search('METADOC_UNIQUE_ALPHA'), isEmpty);
      expect(await vault.search.search('RULEDIR_UNIQUE_BETA'), isEmpty);
      final expandedHits = await vault.search.search(
        'METADOC_UNIQUE_ALPHA',
        includeExcluded: true,
      );
      expect(expandedHits, hasLength(1));
      expect(expandedHits.single.relPath, 'AGENTS.md');
      expect(expandedHits.single.isWorkspaceMetaDoc, isTrue);

      // Wikilink short-name non-competition + autocomplete exclusion:
      // `[[Style]]` resolves unambiguously to `Notes/Style.md` (no collision with `ai-rules/Style.md`),
      // while explicit `[[ai-rules/Style.md]]` and `[[AGENTS.md]]` resolve cleanly!
      final styleNote = vault.index.activeByOsRelPath('Notes/Style.md')!;
      final aiStyleDoc = vault.index.activeByOsRelPath('ai-rules/Style.md')!;
      final agentsDoc = vault.index.activeByOsRelPath('AGENTS.md')!;
      final outgoing = vault.links.listOutgoingLinks(styleNote.fileId);
      expect(outgoing, hasLength(3));
      expect(outgoing[0].rawTarget, 'Style');
      expect(outgoing[0].resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(outgoing[0].targetFileId, styleNote.fileId);
      expect(outgoing[1].rawTarget, 'ai-rules/Style.md');
      expect(outgoing[1].resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(outgoing[1].targetFileId, aiStyleDoc.fileId);
      expect(outgoing[2].rawTarget, 'AGENTS.md');
      expect(outgoing[2].resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(outgoing[2].targetFileId, agentsDoc.fileId);

      // Autocomplete omits meta docs by default.
      final candidates = vault.links.listWikiLinkCandidates(query: 'Style');
      expect(
        candidates.map((r) => r.relPath),
        equals(<String>['Notes/Style.md']),
      );
      expect(
        vault.links.formatShortestWikiTarget('ai-rules/Style.md'),
        'ai-rules/Style.md',
      );

      // Enable `README.md` preset: root `README.md` leaves Notes mode, and
      // `[[README]]` in `Notes/README.md` resolves to `Notes/README.md` without collision!
      final enabledReadmeRules = vault.rules.metaDocRules
          .map((r) => r.pattern == 'README.md' ? r.copyWith(enabled: true) : r)
          .toList(growable: false);
      await vault.saveRules(
        vault.rules.copyWith(metaDocRules: enabledReadmeRules),
      );
      expect(
        vault.repository.listNotes().map((r) => r.relPath),
        isNot(contains('README.md')),
      );
      final notesReadme = vault.index.activeByOsRelPath('Notes/README.md')!;
      // Because `fileName: README.md` marks all `README.md`, test `exactPath: README.md`
      // so root `README.md` is a meta doc while `Notes/README.md` is a regular note:
      await vault.saveRules(
        vault.rules.copyWith(
          metaDocRules: <WorkspaceMetaDocRule>[
            ...vault.rules.metaDocRules.where((r) => r.pattern != 'README.md'),
            WorkspaceMetaDocRule.create(
              id: 'root-readme-only',
              kind: WorkspaceMetaDocRuleKind.exactPath,
              pattern: 'README.md',
            ),
          ],
        ),
      );
      final readmeLinks = vault.links.listOutgoingLinks(notesReadme.fileId);
      expect(
        readmeLinks.single.resolutionStatus,
        FileLinkResolutionStatus.resolved,
      );
      expect(readmeLinks.single.targetFileId, notesReadme.fileId);
    });

    test('directory scopes exclude tasks (preserving focus plans), exclude default search/links, keep #private isolated, and flag read-only banner', () async {
      final vault = await createTestVault('dir_scopes_layer2');
      addTearDown(vault.close);

      writeDiskFile(
        vault,
        'Archive/Plan.md',
        '# Old Plan\n\n- [ ] Archived task\n\nARCHIVE_KEYWORD_GAMMA',
      );
      writeDiskFile(
        vault,
        'Archive/Secret.md',
        '# Private Archive\n\n#private\n\nPRIVATE_ARCHIVE_DELTA',
      );
      writeDiskFile(
        vault,
        'Archive/Generated/report.md',
        '# Auto Report\n\nGenerated output.',
      );
      writeDiskFile(
        vault,
        'Notes/Plan.md',
        '# Active Plan\n\n- [ ] Active task\n\nLink [[Plan]] and [[Archive/Plan.md]].',
      );

      await vault.scanAndDerive();

      // Save a focus_date on the archived task BEFORE excluding `Archive` from tasks.
      final initialArchivedTask = vault.repository.listTasks().firstWhere(
        (t) => t.title == 'Archived task',
      );
      vault.repository.setTaskFocusDate(
        initialArchivedTask.fingerprint,
        '2026-12-10',
      );

      // Apply directory scope rules (including nested read-only scope).
      await vault.saveRules(
        vault.rules.copyWith(
          directoryScopes: <VaultDirectoryScopeRule>[
            VaultDirectoryScopeRule.create(
              id: 'scope-archive',
              folderPath: 'Archive',
              excludeFromTasks: true,
              excludeFromDefaultSearchAndLinks: true,
              readOnlyNotice: false,
            ),
            VaultDirectoryScopeRule.create(
              id: 'scope-archive-gen',
              folderPath: 'Archive/Generated',
              readOnlyNotice: true,
              readOnlyHint: '由汇总脚本生成，编辑前请确认。',
            ),
          ],
        ),
      );

      // 1. Tasks excluded from `Archive`, active tasks remain.
      expect(
        vault.repository.listTasks().map((t) => t.title),
        equals(<String>['Active task']),
      );

      // 2. Search excludes `Archive` by default; `includeExcluded: true` includes
      //    normal archived files, while NEVER bypassing `PrivacyScope.normalOnly` (`INV-03`)!
      expect(await vault.search.search('ARCHIVE_KEYWORD_GAMMA'), isEmpty);
      final includedNormal = await vault.search.search(
        'ARCHIVE_KEYWORD_GAMMA',
        scope: PrivacyScope.normalOnly,
        includeExcluded: true,
      );
      expect(includedNormal, hasLength(1));
      expect(includedNormal.single.relPath, 'Archive/Plan.md');
      expect(includedNormal.single.isExcludedScope, isTrue);

      final leakedPrivate = await vault.search.search(
        'PRIVATE_ARCHIVE_DELTA',
        scope: PrivacyScope.normalOnly,
        includeExcluded: true,
      );
      expect(leakedPrivate, isEmpty);

      final localPrivate = await vault.search.search(
        'PRIVATE_ARCHIVE_DELTA',
        scope: PrivacyScope.localWithPrivate,
        includeExcluded: true,
      );
      expect(localPrivate, hasLength(1));
      expect(localPrivate.single.isPrivate, isTrue);

      // 3. Wikilink short-name non-competition + explicit path resolution.
      final activePlan = vault.index.activeByOsRelPath('Notes/Plan.md')!;
      final archivedPlan = vault.index.activeByOsRelPath('Archive/Plan.md')!;
      final links = vault.links.listOutgoingLinks(activePlan.fileId);
      expect(links, hasLength(2));
      expect(links[0].rawTarget, 'Plan');
      expect(links[0].resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(links[0].targetFileId, activePlan.fileId);
      expect(links[1].rawTarget, 'Archive/Plan.md');
      expect(links[1].resolutionStatus, FileLinkResolutionStatus.resolved);
      expect(links[1].targetFileId, archivedPlan.fileId);
      expect(
        vault.links.listWikiLinkCandidates(query: 'Plan').map((r) => r.relPath),
        equals(<String>['Notes/Plan.md']),
      );

      // 4. Nested directory scope inherits parent exclusions + child read-only banner.
      final nestedScope = vault.rulesMatcher.scopeForPath(
        'Archive/Generated/report.md',
      );
      expect(nestedScope.excludeFromTasks, isTrue);
      expect(nestedScope.excludeFromDefaultSearch, isTrue);
      expect(nestedScope.showReadOnlyNotice, isTrue);
      expect(nestedScope.readOnlyHint, '由汇总脚本生成，编辑前请确认。');
      expect(nestedScope.readOnlyRuleFolderPath, 'Archive/Generated');

      // 5. Removing `excludeFromTasks` restores the task WITH its preserved `focus_date`!
      await vault.saveRules(
        vault.rules.copyWith(
          directoryScopes: const <VaultDirectoryScopeRule>[],
        ),
      );
      final restoredTask = vault.repository.listTasks().firstWhere(
        (t) => t.title == 'Archived task',
      );
      expect(restoredTask.focusDate, '2026-12-10');
    });
  });

  group('Round 1 review regressions (P1 #1, P1 #2, P1 #3)', () {
    test('P1 #3: non-string kind in ignore_rules / workspace_meta_docs falls back cleanly without TypeError', () async {
      final vault = await createTestVault('malformed_kind_fallback');
      addTearDown(vault.close);

      for (final rawJson in const <String>[
        '{"schema_version": 1, "ignore_rules": [{"kind": 123, "pattern": "scripts"}]}',
        '{"schema_version": 1, "ignore_rules": [{"kind": true, "pattern": "scripts"}]}',
        '{"schema_version": 1, "workspace_meta_docs": [{"kind": 42, "pattern": "AGENTS.md"}]}',
        '{"schema_version": 1, "workspace_meta_docs": [{"kind": ["file_name"], "pattern": "AGENTS.md"}]}',
      ]) {
        final parsed = VaultRulesStore.parseJsonString(rawJson);
        expect(parsed.hasError, isTrue);
        expect(parsed.diagnosticCode, FileVaultDiagnosticCodes.rulesInvalid);
        expect(parsed.config, VaultRulesConfig.defaults());

        vault.layout.rulesFile.writeAsStringSync(rawJson);
        await vault.reloadRulesFromDisk();
        expect(vault.rulesLoadError, isNotNull);
        expect(vault.layout.rulesFile.readAsStringSync(), rawJson);
        expect(vault.rules, VaultRulesConfig.defaults());
      }
    });

    test('P1 #1a: sticky-private files retain file_id and PrivacyLevel.private across ignore -> un-ignore and rebuildDerivedIndex', () async {
      final vault = await createTestVault('sticky_privacy_ignore_roundtrip');
      addTearDown(vault.close);

      // 1. Markdown file whose `#private` tag is later removed externally -> sticky private.
      writeDiskFile(
        vault,
        'notes/sticky.md',
        '# Sticky Secret\n\n#private\n\nSTICKY_TOKEN_P1',
      );
      // 2. Non-markdown file locked sticky-private without `#private` or `.blink-private`.
      writeDiskFile(vault, 'notes/locked.txt', 'LOCKED_TXT_P1');
      await vault.scanAndDerive();

      final stickyBefore = vault.index.activeByOsRelPath('notes/sticky.md')!;
      final lockedBefore = vault.index.activeByOsRelPath('notes/locked.txt')!;
      expect(
        vault.privacy.getPrivacy(stickyBefore.fileId).privacyLevel,
        PrivacyLevel.private,
      );
      vault.privacy.keepStickyPrivate(lockedBefore.fileId);
      expect(
        vault.privacy.getPrivacy(lockedBefore.fileId).privacyLevel,
        PrivacyLevel.private,
      );

      // External edit removes `#private` from sticky.md -> stays sticky private (`INV-03`).
      writeDiskFile(
        vault,
        'notes/sticky.md',
        '# Sticky Secret\n\nSTICKY_TOKEN_P1',
      );
      await vault.scanAndDerive();
      expect(
        vault.privacy.getPrivacy(stickyBefore.fileId).privacyLevel,
        PrivacyLevel.private,
      );
      expect(
        vault.privacy.getPrivacy(stickyBefore.fileId).source,
        FilePrivacySource.sticky,
      );

      // Temporarily ignore `notes/`.
      await vault.saveRules(
        vault.rules.copyWith(
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              id: 'tmp-ign-notes',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'notes',
            ),
          ],
        ),
      );
      expect(vault.index.activeByOsRelPath('notes/sticky.md'), isNull);
      expect(vault.index.activeByOsRelPath('notes/locked.txt'), isNull);
      expect(vault.layout.fileOf('notes/sticky.md').existsSync(), isTrue);
      expect(vault.layout.fileOf('notes/locked.txt').existsSync(), isTrue);

      // Index rebuild while ignored must NOT wipe retained `ignored_file_identities`.
      await vault.rebuildDerivedIndex();

      // Remove ignore rule -> both files re-enter with original file_ids & sticky privacy intact!
      await vault.saveRules(
        vault.rules.copyWith(ignoreRules: const <VaultIgnoreRule>[]),
      );

      final stickyAfter = vault.index.activeByOsRelPath('notes/sticky.md')!;
      final lockedAfter = vault.index.activeByOsRelPath('notes/locked.txt')!;
      expect(stickyAfter.fileId, stickyBefore.fileId);
      expect(lockedAfter.fileId, lockedBefore.fileId);
      expect(
        vault.privacy.getPrivacy(stickyAfter.fileId).privacyLevel,
        PrivacyLevel.private,
      );
      expect(
        vault.privacy.getPrivacy(lockedAfter.fileId).privacyLevel,
        PrivacyLevel.private,
      );

      // Never leaked via normal_only search or external AI (`INV-03`).
      expect(
        await vault.search.search(
          'STICKY_TOKEN_P1',
          scope: PrivacyScope.normalOnly,
        ),
        isEmpty,
      );
      expect(
        await vault.search.search(
          'LOCKED_TXT_P1',
          scope: PrivacyScope.normalOnly,
        ),
        isEmpty,
      );
      expect(
        await vault.search.search(
          'STICKY_TOKEN_P1',
          scope: PrivacyScope.localWithPrivate,
        ),
        hasLength(1),
      );
    });

    test('P1 #1b: synced file ignored then un-ignored on A preserves file_id and produces zero (2) duplicate on B', () async {
      final vaultA = await createTestVault('sync_reignore_a');
      final vaultB = await createTestVault('sync_reignore_b');
      addTearDown(vaultA.close);
      addTearDown(vaultB.close);

      final engineA = FileSyncEngine(vault: vaultA);
      final engineB = FileSyncEngine(vault: vaultB);
      addTearDown(engineA.dispose);
      addTearDown(engineB.dispose);

      final serverB = FileDirectShelfServer(engine: engineB);
      await serverB.start(host: '127.0.0.1', port: 0);
      addTearDown(serverB.stop);

      final unauthA = DirectShelfTransport.forFileSync(
        baseUri: serverB.baseUri,
        expectedChannel: BlinkChannel.blinkDev,
        transportId: 'direct:reignore_b',
      );
      addTearDown(unauthA.close);
      final pair = serverB.createPairingCode();
      final paired = await unauthA.pair(
        pairingCode: pair.code,
        deviceId: vaultA.deviceId,
        deviceName: vaultA.deviceName,
      );
      final transport = unauthA.withDeviceToken(paired.deviceToken);
      addTearDown(transport.close);

      writeDiskFile(vaultA, 'notes/shared.md', '# Shared v1\n');
      await vaultA.scanAndDerive();
      final originalId = vaultA.index
          .activeByOsRelPath('notes/shared.md')!
          .fileId;
      await engineA.syncWithTransport(transport);
      expect(
        vaultB.index.activeByOsRelPath('notes/shared.md')!.fileId,
        originalId,
      );

      // Ignore `notes/shared.md` on A, sync, then un-ignore and sync again.
      await vaultA.saveRules(
        vaultA.rules.copyWith(
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              id: 'tmp-ign-shared',
              kind: VaultIgnoreRuleKind.pathPrefix,
              pattern: 'notes/shared.md',
            ),
          ],
        ),
      );
      await engineA.syncWithTransport(transport);
      expect(vaultB.layout.fileOf('notes/shared.md').existsSync(), isTrue);

      await vaultA.saveRules(
        vaultA.rules.copyWith(ignoreRules: const <VaultIgnoreRule>[]),
      );
      final restoredId = vaultA.index
          .activeByOsRelPath('notes/shared.md')!
          .fileId;
      expect(restoredId, originalId);

      await engineA.syncWithTransport(transport);
      expect(vaultB.layout.fileOf('notes/shared.md').existsSync(), isTrue);
      expect(vaultB.layout.fileOf('notes/shared (2).md').existsSync(), isFalse);
      expect(
        vaultB.index
            .activeUnder('notes')
            .where((r) => r.relPath.startsWith('notes/shared')),
        hasLength(1),
      );
    });

    test('P1 #2: 3-peer sync (A->B->C) with oversized skip on B and newly-ignored binary on B never fails with missing blob on C', () async {
      final vaultA = await createTestVault('three_peer_a');
      final vaultB = await createTestVault('three_peer_b');
      final vaultC = await createTestVault('three_peer_c');
      addTearDown(vaultA.close);
      addTearDown(vaultB.close);
      addTearDown(vaultC.close);

      final engineA = FileSyncEngine(vault: vaultA);
      final engineB = FileSyncEngine(vault: vaultB);
      final engineC = FileSyncEngine(vault: vaultC);
      addTearDown(engineA.dispose);
      addTearDown(engineB.dispose);
      addTearDown(engineC.dispose);

      // Helper to pair client -> server over loopback.
      Future<DirectShelfTransport> connectTo(
        FileDirectShelfServer server,
        FileVault clientVault,
        String transportId,
      ) async {
        final unauth = DirectShelfTransport.forFileSync(
          baseUri: server.baseUri,
          expectedChannel: BlinkChannel.blinkDev,
          transportId: transportId,
        );
        addTearDown(unauth.close);
        final code = server.createPairingCode();
        final paired = await unauth.pair(
          pairingCode: code.code,
          deviceId: clientVault.deviceId,
          deviceName: clientVault.deviceName,
        );
        final authed = unauth.withDeviceToken(paired.deviceToken);
        addTearDown(authed.close);
        return authed;
      }

      final serverA = FileDirectShelfServer(engine: engineA);
      await serverA.start(host: '127.0.0.1', port: 0);
      addTearDown(serverA.stop);

      final serverB = FileDirectShelfServer(engine: engineB);
      await serverB.start(host: '127.0.0.1', port: 0);
      addTearDown(serverB.stop);

      // Part (a): A (100 KiB cap) has small note + 2 KiB binary + 400 B `.iso` binary.
      await vaultA.saveRules(
        vaultA.rules.copyWith(syncMaxFileSizeBytes: 100 * 1024),
      );
      writeDiskFile(vaultA, 'notes/ok.md', '# Hello C\n');
      writeDiskBytes(
        vaultA,
        'assets/big.bin',
        Uint8List.fromList(List<int>.filled(2048, 0x33)),
      );
      writeDiskBytes(
        vaultA,
        'assets/archive.iso',
        Uint8List.fromList(List<int>.filled(400, 0x44)),
      );
      await vaultA.scanAndDerive();
      await engineA.captureLocalChanges();

      // B lowers its cap to 512 B (newer than A's rules) and pulls from A:
      // B gets `notes/ok.md` & `assets/archive.iso` (400 B), skips `assets/big.bin` (2048 B).
      await vaultB.saveRules(vaultB.rules.copyWith(syncMaxFileSizeBytes: 512));
      final bFromA = await connectTo(serverA, vaultB, 'direct:a_for_b');
      await engineB.syncWithTransport(bFromA);
      expect(vaultB.layout.fileOf('notes/ok.md').existsSync(), isTrue);
      expect(vaultB.layout.fileOf('assets/archive.iso').existsSync(), isTrue);
      expect(vaultB.layout.fileOf('assets/big.bin').existsSync(), isFalse);

      // Part (b): B now adds Layer 1 ignore rule `.iso` (pruning `assets/archive.iso`
      // from B's `vault_files`, so B no longer serves its blob) AND raises cap to 100 KiB.
      await vaultB.saveRules(
        vaultB.rules.copyWith(
          syncMaxFileSizeBytes: 100 * 1024,
          ignoreRules: <VaultIgnoreRule>[
            VaultIgnoreRule.create(
              id: 'ign-iso',
              kind: VaultIgnoreRuleKind.extension,
              pattern: 'iso',
            ),
          ],
        ),
      );
      await engineB.captureLocalChanges();

      // Fresh peer C (100 KiB cap) pulls everything from B from seq 0:
      // MUST succeed with zero `Required file content blob ... is missing` error!
      final cFromB = await connectTo(serverB, vaultC, 'direct:b_for_c');
      await engineC.syncWithTransport(cFromB);

      expect(vaultC.layout.fileOf('notes/ok.md').existsSync(), isTrue);
      expect(vaultC.layout.fileOf('assets/big.bin').existsSync(), isFalse);
      expect(vaultC.layout.fileOf('assets/archive.iso').existsSync(), isFalse);
      expect(vaultC.rules.ignoreRules.any((r) => r.pattern == 'iso'), isTrue);
    });
  });
}
