import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sq;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_vault_val_test_');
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
    deviceName: 'ValidatorHost',
  );

  List<String> snapshotTree(Directory dir) {
    if (!dir.existsSync()) {
      return const <String>[];
    }
    final items =
        dir
            .listSync(recursive: true, followLinks: false)
            .map(
              (e) => p.relative(e.path, from: dir.path).replaceAll(r'\', '/'),
            )
            .toList()
          ..sort();
    return items;
  }

  group('VaultJsonProbe.vaultId & path canonicalization / overlap', () {
    test('exposes typed vaultId on VaultJsonProbe', () {
      final id = generateUuidV7();
      final valid = FileVaultMetaStore.classify(
        jsonEncode(<String, Object?>{
          'format_version': 2,
          'schema_version': fileVaultSchemaVersion,
          'vault_id': id,
          'channel': 'blink-dev',
          'created_at_utc': DateTime.utc(2026, 12, 6).toIso8601String(),
        }),
      );
      expect(valid.vaultId, id);

      final missingId = FileVaultMetaStore.classify(
        jsonEncode(<String, Object?>{'channel': 'blink-dev'}),
      );
      expect(missingId.vaultId, isNull);
    });

    test(
      'detects duplicate, ancestor, descendant, and disjoint paths',
      () async {
        final alpha = Directory(p.join(tempRoot.path, 'Alpha'));
        final alphaSub = Directory(p.join(alpha.path, 'Nested', 'Sub'));
        final alphaSibling = Directory(p.join(tempRoot.path, 'Alpha2'));
        await alpha.create(recursive: true);

        // Trailing slashes & dot segments collapse to samePath.
        expect(
          VaultDirectoryValidator.compareDirectoryPaths(
            '${alpha.path}${Platform.pathSeparator}',
            p.join(alpha.path, '.', 'x', '..'),
          ),
          VaultPathOverlapKind.samePath,
        );

        // Case-insensitive match on Windows/macOS and explicit override
        // (use non-existent sibling paths so Windows NTFS symlink resolution
        // does not collapse two spellings onto the same existing directory).
        expect(
          VaultDirectoryValidator.compareDirectoryPaths(
            alpha.path,
            p.join(tempRoot.path, 'alpha'),
            caseInsensitive: true,
          ),
          VaultPathOverlapKind.samePath,
        );
        expect(
          VaultDirectoryValidator.compareDirectoryPaths(
            p.join(tempRoot.path, 'NotCreatedYet'),
            p.join(tempRoot.path, 'notcreatedyet'),
            caseInsensitive: true,
          ),
          VaultPathOverlapKind.samePath,
        );
        expect(
          VaultDirectoryValidator.compareDirectoryPaths(
            p.join(tempRoot.path, 'NotCreatedYet'),
            p.join(tempRoot.path, 'notcreatedyet'),
            caseInsensitive: false,
          ),
          VaultPathOverlapKind.none,
        );

        // Prefix boundary: `Alpha2` is NOT inside `Alpha`.
        expect(
          VaultDirectoryValidator.compareDirectoryPaths(
            alphaSibling.path,
            alpha.path,
          ),
          VaultPathOverlapKind.none,
        );

        // Strict nesting in both directions (even when nested dir does not exist).
        expect(
          VaultDirectoryValidator.compareDirectoryPaths(
            alphaSub.path,
            alpha.path,
          ),
          VaultPathOverlapKind.insideExisting,
        );
        expect(
          VaultDirectoryValidator.compareDirectoryPaths(
            tempRoot.path,
            alpha.path,
          ),
          VaultPathOverlapKind.containsExisting,
        );

        // Registry overlap check honors ignoreId.
        final existing = <RegisteredVaultRef>[
          RegisteredVaultRef(
            id: 'reg-alpha',
            path: alpha.path,
            displayName: 'Alpha',
          ),
        ];
        expect(
          VaultDirectoryValidator.checkOverlap(alpha.path, existing).kind,
          VaultPathOverlapKind.samePath,
        );
        expect(
          VaultDirectoryValidator.checkOverlap(
            alpha.path,
            existing,
            ignoreId: 'reg-alpha',
          ).kind,
          VaultPathOverlapKind.none,
        );
      },
    );

    test('resolves symbolic links when comparing vault paths', () async {
      final realDir = Directory(p.join(tempRoot.path, 'real_vault'));
      await realDir.create(recursive: true);
      final linkPath = p.join(tempRoot.path, 'linked_vault');
      var linkCreated = false;
      try {
        await Link(linkPath).create(realDir.path);
        linkCreated = true;
      } on FileSystemException {
        // Unprivileged Windows environments without Developer Mode may forbid
        // directory symlinks; skip assertion cleanly when unsupported.
      }
      if (!linkCreated) {
        return;
      }
      expect(
        VaultDirectoryValidator.compareDirectoryPaths(linkPath, realDir.path),
        VaultPathOverlapKind.samePath,
      );
      expect(
        VaultDirectoryValidator.compareDirectoryPaths(
          p.join(linkPath, 'child_not_created_yet'),
          realDir.path,
        ),
        VaultPathOverlapKind.insideExisting,
      );
    });
  });

  group('Bidirectional nested-vault guard (INV-06)', () {
    test(
      'FileVault.create rejects a folder that contains a nested vault',
      () async {
        final parent = Directory(p.join(tempRoot.path, 'wrapper'));
        final innerF2 = Directory(p.join(parent.path, 'sub', 'inner_f2'));
        final inner = await FileVault.create(f2Config(innerF2));
        await inner.close();

        final before = snapshotTree(parent);
        await expectLater(
          () => FileVault.create(f2Config(parent)),
          throwsA(
            isA<BlinkException>()
                .having((e) => e.code, 'code', BlinkErrorCode.invalidArgument)
                .having(
                  (e) => e.diagnostics.single.code,
                  'diagnostic',
                  FileVaultDiagnosticCodes.vaultContainsNestedVault,
                )
                .having(
                  (e) => e.diagnostics.single.path,
                  'path',
                  'sub/inner_f2',
                ),
          ),
        );
        expect(snapshotTree(parent), before);
        expect(await File(p.join(parent.path, 'vault.json')).exists(), isFalse);
        expect(
          await Directory(p.join(parent.path, '.blink')).exists(),
          isFalse,
        );
      },
    );

    test('FileVault.open still opens outer vault when nested vault is added externally later', () async {
      final outer = Directory(p.join(tempRoot.path, 'outer'));
      final v = await FileVault.create(f2Config(outer));
      await v.close();

      // Drop a nested vault.json inside a subfolder after creation.
      final dropped = Directory(p.join(outer.path, 'archive', 'other_vault'));
      await dropped.create(recursive: true);
      await FileVaultMetaStore.write(
        File(p.join(dropped.path, 'vault.json')),
        FileVaultMeta.create(channel: BlinkChannel.blink),
      );

      final reopened = await FileVault.open(f2Config(outer));
      addTearDown(reopened.close);
      final report = await reopened.scanner.fullScan();
      expect(report.skippedNestedVaults, contains('archive/other_vault'));
    });

    test('findAncestorVaultRoot and findDescendantVaultRoot ignore root itself and .blink/.git', () async {
      final outer = Directory(p.join(tempRoot.path, 'outer_root'));
      final v = await FileVault.create(f2Config(outer));
      await v.close();

      // Fake vault.json under .git should be ignored by descendant walk.
      final gitSub = Directory(p.join(outer.path, '.git', 'fake'));
      await gitSub.create(recursive: true);
      await FileVaultMetaStore.write(
        File(p.join(gitSub.path, 'vault.json')),
        FileVaultMeta.create(channel: BlinkChannel.blinkDev),
      );

      expect(
        await VaultDirectoryValidator.findDescendantVaultRoot(outer),
        isNull,
      );
      expect(
        await VaultDirectoryValidator.findAncestorVaultRoot(
          Directory(p.join(outer.path, 'not', 'created', 'yet')),
        ),
        isNotNull,
      );
      expect(
        await VaultDirectoryValidator.findDescendantVaultRoot(tempRoot),
        isNotNull,
      );
    });
  });

  group('VaultDirectoryValidator.inspect (strictly read-only)', () {
    test(
      'classifies every vault state honestly without mutating disk',
      () async {
        // 1. Missing directory.
        final missing = Directory(p.join(tempRoot.path, 'does_not_exist'));
        final missingRes = await VaultDirectoryValidator.inspect(
          missing,
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(missingRes.status, VaultInspectionStatus.directoryMissing);
        expect(missingRes.errorCode, BlinkErrorCode.ioError);
        expect(
          missingRes.diagnosticCode,
          FileVaultDiagnosticCodes.vaultUnavailable,
        );
        expect(await missing.exists(), isFalse);

        // 2. Non-directory file path.
        final notADir = File(p.join(tempRoot.path, 'plain.txt'));
        await notADir.writeAsString('hello');
        final fileRes = await VaultDirectoryValidator.inspect(
          Directory(notADir.path),
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(fileRes.status, VaultInspectionStatus.directoryUnreadable);

        // 3. Plain folder with Markdown files (emptyOrUnregistered).
        final plainDir = Directory(p.join(tempRoot.path, 'plain_notes'));
        await plainDir.create();
        await File(p.join(plainDir.path, 'note.md')).writeAsString('# note');
        final plainRes = await VaultDirectoryValidator.inspect(
          plainDir,
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(plainRes.status, VaultInspectionStatus.emptyOrUnregistered);
        expect(snapshotTree(plainDir), <String>['note.md']);

        // 4. `.blink/` present without `vault.json`.
        final orphanInternal = Directory(p.join(tempRoot.path, 'orphan_blink'));
        await Directory(p.join(orphanInternal.path, '.blink'))
            .create(recursive: true);
        final orphanRes = await VaultDirectoryValidator.inspect(
          orphanInternal,
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(orphanRes.status, VaultInspectionStatus.vaultJsonMissing);

        // 5. Corrupt `vault.json` (must NEVER be renamed).
        final corruptDir = Directory(p.join(tempRoot.path, 'corrupt_vault'));
        await corruptDir.create();
        await File(p.join(corruptDir.path, 'vault.json')).writeAsString('{bad');
        final corruptRes = await VaultDirectoryValidator.inspect(
          corruptDir,
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(corruptRes.status, VaultInspectionStatus.vaultJsonInvalid);
        expect(snapshotTree(corruptDir), <String>['vault.json']);
        expect(
          await File(p.join(corruptDir.path, 'vault.json')).readAsString(),
          '{bad',
        );

        // 6. Newer format_version (3).
        final newerDir = Directory(p.join(tempRoot.path, 'newer_vault'));
        await newerDir.create();
        await File(p.join(newerDir.path, 'vault.json')).writeAsString(
          jsonEncode(<String, Object?>{
            'format_version': 3,
            'schema_version': 9,
            'vault_id': generateUuidV7(),
            'channel': 'blink-dev',
            'created_at_utc': DateTime.utc(2026, 12, 6).toIso8601String(),
          }),
        );
        final newerRes = await VaultDirectoryValidator.inspect(
          newerDir,
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(newerRes.status, VaultInspectionStatus.requiresNewerBlink);
        expect(newerRes.errorCode, BlinkErrorCode.protocolMismatch);

        // 7. Format 2 ready + opposite channel mismatch.
        final f2Dir = Directory(p.join(tempRoot.path, 'valid_f2'));
        final f2 = await FileVault.create(f2Config(f2Dir));
        final f2Id = f2.meta.vaultId;
        await f2.close();

        final f2Ok = await VaultDirectoryValidator.inspect(
          f2Dir,
          expectedChannel: BlinkChannel.blinkDev,
          checkDbIdentity: true,
        );
        expect(f2Ok.status, VaultInspectionStatus.readyFormat2);
        expect(f2Ok.isReady, isTrue);
        expect(f2Ok.vaultId, f2Id);
        expect(f2Ok.hasMainDb, isTrue);

        final f2WrongChan = await VaultDirectoryValidator.inspect(
          f2Dir,
          expectedChannel: BlinkChannel.blink,
        );
        expect(f2WrongChan.status, VaultInspectionStatus.channelMismatch);
        expect(f2WrongChan.errorCode, BlinkErrorCode.channelMismatch);

        // 8. DB identity mismatch when `vault_meta.vault_id` diverges.
        final db = sq.sqlite3.open(
          p.join(f2Dir.path, '.blink', 'db', 'blink.db'),
        );
        db.execute(
          "UPDATE vault_meta SET value = ? WHERE key = 'vault_id'",
          <Object?>[generateUuidV7()],
        );
        db.close();
        final dbMismatch = await VaultDirectoryValidator.inspect(
          f2Dir,
          expectedChannel: BlinkChannel.blinkDev,
          checkDbIdentity: true,
        );
        expect(dbMismatch.status, VaultInspectionStatus.dbIdentityMismatch);
        expect(
          dbMismatch.diagnosticCode,
          FileVaultDiagnosticCodes.dbIdentityMismatch,
        );

        // 9. Unsupported legacy format 1 vault -> rejected with zero disk diff.
        final f1Dir = Directory(p.join(tempRoot.path, 'legacy_f1'));
        await f1Dir.create(recursive: true);
        final f1Id = generateUuidV7();
        final f1VaultJson = jsonEncode(<String, Object?>{
          'format_version': 1,
          'schema_version': 2,
          'vault_id': f1Id,
          'channel': BlinkChannel.blinkDev.wireValue,
          'created_at_utc': DateTime.utc(2026, 11, 20).toIso8601String(),
        });
        await File(p.join(f1Dir.path, 'vault.json')).writeAsString(f1VaultJson);
        final f1Sentinel = File(p.join(f1Dir.path, 'db', 'sentinel.txt'));
        await f1Sentinel.parent.create(recursive: true);
        await f1Sentinel.writeAsString('legacy-untouched');

        final f1Res = await VaultDirectoryValidator.inspect(
          f1Dir,
          expectedChannel: BlinkChannel.blinkDev,
          checkDbIdentity: true,
        );
        expect(f1Res.status, VaultInspectionStatus.unsupportedFormat);
        expect(f1Res.isReady, isFalse);
        expect(f1Res.errorCode, BlinkErrorCode.protocolMismatch);
        expect(
          f1Res.diagnosticCode,
          FileVaultDiagnosticCodes.unsupportedVaultFormat,
        );
        expect(f1Res.vaultId, f1Id);
        // Zero disk writes on legacy vault directory.
        expect(Directory(p.join(f1Dir.path, '.blink')).existsSync(), isFalse);
        expect(
          await File(p.join(f1Dir.path, 'vault.json')).readAsString(),
          f1VaultJson,
        );
        expect(await f1Sentinel.readAsString(), 'legacy-untouched');
      },
    );
  });

  group('VaultDirectoryValidator.validateForRegistration', () {
    test(
      'enforces create vs add-existing, overlap, nesting, and channel rules',
      () async {
        final v1Dir = Directory(p.join(tempRoot.path, 'v1'));
        final v1 = await FileVault.create(f2Config(v1Dir));
        final v1Id = v1.meta.vaultId;
        await v1.close();

        final existing = <RegisteredVaultRef>[
          RegisteredVaultRef(
            id: 'reg-1',
            path: v1Dir.path,
            vaultId: v1Id,
            displayName: '工作库',
          ),
        ];

        // Duplicate path rejected.
        final dup = await VaultDirectoryValidator.validateForRegistration(
          candidateDir: v1Dir,
          expectedChannel: BlinkChannel.blinkDev,
          existingVaults: existing,
          allowCreateNew: false,
        );
        expect(dup.isValid, isFalse);
        expect(dup.overlapKind, VaultPathOverlapKind.samePath);
        expect(dup.diagnosticCode, FileVaultDiagnosticCodes.vaultPathDuplicate);

        // Subfolder inside registered vault rejected for create & add.
        final sub = await VaultDirectoryValidator.validateForRegistration(
          candidateDir: Directory(p.join(v1Dir.path, 'sub_new')),
          expectedChannel: BlinkChannel.blinkDev,
          existingVaults: existing,
          allowCreateNew: true,
        );
        expect(sub.isValid, isFalse);
        expect(sub.overlapKind, VaultPathOverlapKind.insideExisting);
        expect(sub.diagnosticCode, FileVaultDiagnosticCodes.vaultPathOverlap);

        // Parent containing registered vault rejected.
        final parent = await VaultDirectoryValidator.validateForRegistration(
          candidateDir: tempRoot,
          expectedChannel: BlinkChannel.blinkDev,
          existingVaults: existing,
          allowCreateNew: true,
        );
        expect(parent.isValid, isFalse);
        expect(parent.overlapKind, VaultPathOverlapKind.containsExisting);

        // Unregistered ancestor / descendant vault on disk rejected too.
        final diskParent = Directory(p.join(tempRoot.path, 'disk_outer'));
        final diskChild = Directory(p.join(diskParent.path, 'nested_v'));
        final childVault = await FileVault.create(
          f2Config(diskChild, channel: BlinkChannel.blink),
        );
        await childVault.close();

        final wrapRes = await VaultDirectoryValidator.validateForRegistration(
          candidateDir: diskParent,
          expectedChannel: BlinkChannel.blinkDev,
          existingVaults: existing,
          allowCreateNew: true,
        );
        expect(wrapRes.isValid, isFalse);
        expect(
          wrapRes.diagnosticCode,
          FileVaultDiagnosticCodes.vaultContainsNestedVault,
        );

        final insideUnreg =
            await VaultDirectoryValidator.validateForRegistration(
              candidateDir: Directory(p.join(diskChild.path, 'deeper')),
              expectedChannel: BlinkChannel.blinkDev,
              existingVaults: existing,
              allowCreateNew: true,
            );
        expect(insideUnreg.isValid, isFalse);
        expect(
          insideUnreg.diagnosticCode,
          FileVaultDiagnosticCodes.nestedVault,
        );

        // Adding opposite-channel vault rejected.
        final wrongChan = await VaultDirectoryValidator.validateForRegistration(
          candidateDir: diskChild,
          expectedChannel: BlinkChannel.blinkDev,
          existingVaults: existing,
          allowCreateNew: false,
        );
        expect(wrongChan.isValid, isFalse);
        expect(wrongChan.errorCode, BlinkErrorCode.channelMismatch);

        // Brand-new disjoint directory valid for create, rejected for add-existing.
        final freshDir = Directory(p.join(tempRoot.path, 'brand_new_vault'));
        final createOk = await VaultDirectoryValidator.validateForRegistration(
          candidateDir: freshDir,
          expectedChannel: BlinkChannel.blinkDev,
          existingVaults: existing,
          allowCreateNew: true,
        );
        expect(createOk.isValid, isTrue);

        final addMissing =
            await VaultDirectoryValidator.validateForRegistration(
              candidateDir: freshDir,
              expectedChannel: BlinkChannel.blinkDev,
              existingVaults: existing,
              allowCreateNew: false,
            );
        expect(addMissing.isValid, isFalse);

        // Plain existing folder rejected for add-existing unless opt-in.
        final plainDir = Directory(p.join(tempRoot.path, 'plain_folder'));
        await plainDir.create();
        final addPlain = await VaultDirectoryValidator.validateForRegistration(
          candidateDir: plainDir,
          expectedChannel: BlinkChannel.blinkDev,
          existingVaults: existing,
          allowCreateNew: false,
        );
        expect(addPlain.isValid, isFalse);
        expect(
          addPlain.inspection.status,
          VaultInspectionStatus.emptyOrUnregistered,
        );

        final addPlainOptIn =
            await VaultDirectoryValidator.validateForRegistration(
              candidateDir: plainDir,
              expectedChannel: BlinkChannel.blinkDev,
              existingVaults: existing,
              allowCreateNew: false,
              allowInitializePlainFolder: true,
            );
        expect(addPlainOptIn.isValid, isTrue);

        // Legacy format 1 vault rejected for both add-existing and create-new with zero writes.
        final legacyDir = Directory(p.join(tempRoot.path, 'reg_legacy_f1'));
        await legacyDir.create(recursive: true);
        final legacyJson = jsonEncode(<String, Object?>{
          'format_version': 1,
          'schema_version': 2,
          'vault_id': generateUuidV7(),
          'channel': BlinkChannel.blinkDev.wireValue,
          'created_at_utc': DateTime.utc(2026, 11, 20).toIso8601String(),
        });
        await File(p.join(legacyDir.path, 'vault.json'))
            .writeAsString(legacyJson);

        for (final allowCreate in const <bool>[false, true]) {
          final legacyRes =
              await VaultDirectoryValidator.validateForRegistration(
                candidateDir: legacyDir,
                expectedChannel: BlinkChannel.blinkDev,
                existingVaults: existing,
                allowCreateNew: allowCreate,
              );
          expect(legacyRes.isValid, isFalse);
          expect(
            legacyRes.inspection.status,
            VaultInspectionStatus.unsupportedFormat,
          );
          expect(legacyRes.errorCode, BlinkErrorCode.protocolMismatch);
          expect(
            legacyRes.diagnosticCode,
            FileVaultDiagnosticCodes.unsupportedVaultFormat,
          );
        }
        expect(
          Directory(p.join(legacyDir.path, '.blink')).existsSync(),
          isFalse,
        );
        expect(
          await File(p.join(legacyDir.path, 'vault.json')).readAsString(),
          legacyJson,
        );
      },
    );

    test('symlink or junction root pointing to a parent with a nested vault is rejected by findDescendantVaultRoot, validateForRegistration, and FileVault.create (INV-06)', () async {
      final realParent = Directory(p.join(tempRoot.path, 'real_outer'))
        ..createSync(recursive: true);
      final nestedChild = Directory(p.join(realParent.path, 'nested_prod'));
      final childVault = await FileVault.create(
        f2Config(nestedChild, channel: BlinkChannel.blink),
      );
      await childVault.close();

      final linkPath = p.join(tempRoot.path, 'outer_link');
      var linkCreated = false;
      try {
        Link(linkPath).createSync(realParent.path);
        linkCreated = true;
      } on FileSystemException {
        if (Platform.isWindows) {
          final res = Process.runSync('cmd', <String>[
            '/c',
            'mklink',
            '/J',
            linkPath,
            realParent.path,
          ]);
          linkCreated = res.exitCode == 0;
        }
      }
      expect(
        linkCreated,
        isTrue,
        reason: 'Expected directory link/junction creation to succeed',
      );

      final linkedDir = Directory(linkPath);
      final descendant = await VaultDirectoryValidator.findDescendantVaultRoot(
        linkedDir,
      );
      expect(descendant, isNotNull);

      final validation = await VaultDirectoryValidator.validateForRegistration(
        candidateDir: linkedDir,
        expectedChannel: BlinkChannel.blinkDev,
        existingVaults: const <RegisteredVaultRef>[],
        allowCreateNew: true,
      );
      expect(validation.isValid, isFalse);
      expect(
        validation.diagnosticCode,
        FileVaultDiagnosticCodes.vaultContainsNestedVault,
      );

      await expectLater(
        () => FileVault.create(f2Config(linkedDir)),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', BlinkErrorCode.invalidArgument)
              .having(
                (e) => e.diagnostics.single.code,
                'diagnostic',
                FileVaultDiagnosticCodes.vaultContainsNestedVault,
              ),
        ),
      );
      expect(File(p.join(realParent.path, 'vault.json')).existsSync(), isFalse);
    });
  });
}
