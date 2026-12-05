import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_fv_meta_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  Map<String, Object?> validJson({Object? format = 2, Object? schema = 3}) =>
      <String, Object?>{
        'format_version': format,
        'schema_version': schema,
        'vault_id': generateUuidV7(),
        'channel': 'blink-dev',
        'created_at_utc': DateTime.utc(2026, 12, 4, 7, 30).toIso8601String(),
      };

  group('FileVaultMetaStore.classify', () {
    test('classifies format 1, format 2, newer, and invalid', () {
      expect(
        FileVaultMetaStore.classify(jsonEncode(validJson(format: 1, schema: 2)))
            .kind,
        VaultJsonKind.format1,
      );
      expect(
        FileVaultMetaStore.classify(jsonEncode(validJson())).kind,
        VaultJsonKind.format2,
      );
      expect(
        FileVaultMetaStore.classify(jsonEncode(validJson(format: 3))).kind,
        VaultJsonKind.newer,
      );
      for (final bad in <Map<String, Object?>>[
        validJson(format: 2.0),
        validJson(format: 0),
        validJson(schema: 0),
        validJson()..remove('created_at_utc'),
        validJson()..['vault_id'] = 'not-a-uuid',
        validJson()..['channel'] = 'other',
      ]) {
        expect(
          FileVaultMetaStore.classify(jsonEncode(bad)).kind,
          VaultJsonKind.invalid,
          reason: '$bad',
        );
      }
      expect(
        FileVaultMetaStore.classify('not json').kind,
        VaultJsonKind.invalid,
      );
      expect(FileVaultMetaStore.classify('[1]').kind, VaultJsonKind.invalid);
    });

    test('tolerates a UTF-8 BOM on read and flags vault roots by channel', () {
      final probe = FileVaultMetaStore.classify(
        '\uFEFF${jsonEncode(validJson())}',
      );
      expect(probe.kind, VaultJsonKind.format2);
      expect(probe.marksVaultRoot, isTrue);
      final partial = FileVaultMetaStore.classify(
        jsonEncode(<String, Object?>{'channel': 'blink'}),
      );
      expect(partial.kind, VaultJsonKind.invalid);
      expect(partial.marksVaultRoot, isTrue);
    });
  });

  group('FileVaultMetaStore write / load', () {
    test(
      'writes all five format 1 fields with format 1 types, no BOM',
      () async {
        final file = File(p.join(tempRoot.path, 'vault.json'));
        final meta = FileVaultMeta.create(channel: BlinkChannel.blinkDev);
        await FileVaultMetaStore.write(file, meta);

        final bytes = await file.readAsBytes();
        expect(bytes.take(3), isNot(equals(<int>[0xEF, 0xBB, 0xBF])));
        final json = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
        expect(json['format_version'], isA<int>());
        expect(json['format_version'], 2);
        expect(json['schema_version'], isA<int>());
        expect(json['schema_version'], fileVaultSchemaVersion);
        expect(isValidUuidV7(json['vault_id']! as String), isTrue);
        expect(json['channel'], 'blink-dev');
        expect(DateTime.tryParse(json['created_at_utc']! as String), isNotNull);

        final loaded = await FileVaultMetaStore.load(
          file,
          expectedChannel: BlinkChannel.blinkDev,
        );
        expect(loaded.vaultId, meta.vaultId);
        expect(loaded.toVaultMetadata().formatVersion, 2);
        final leftovers = tempRoot.listSync().where(
          (e) => p.basename(e.path).endsWith('.blink-tmp'),
        );
        expect(leftovers, isEmpty);
      },
    );

    test('round-trips extension keys without touching required keys', () async {
      final file = File(p.join(tempRoot.path, 'vault.json'));
      final json = validJson()..['future_key'] = <String, Object?>{'a': 1};
      await file.writeAsString(jsonEncode(json));
      final loaded = await FileVaultMetaStore.load(
        file,
        expectedChannel: BlinkChannel.blinkDev,
      );
      expect(loaded.extra['future_key'], <String, Object?>{'a': 1});
      final reencoded =
          jsonDecode(FileVaultMetaStore.encode(loaded)) as Map<String, Object?>;
      expect(reencoded['future_key'], <String, Object?>{'a': 1});
      expect(reencoded['vault_id'], json['vault_id']);
    });

    Future<void> expectLoadError(
      Object? content, {
      required BlinkErrorCode code,
      String? diagnostic,
      BlinkChannel channel = BlinkChannel.blinkDev,
    }) async {
      final file = File(p.join(tempRoot.path, 'vault.json'));
      if (await file.exists()) {
        await file.delete();
      }
      if (content != null) {
        await file.writeAsString(
          content is String ? content : jsonEncode(content),
        );
      }
      final before = content == null ? null : await file.readAsString();
      await expectLater(
        () => FileVaultMetaStore.load(file, expectedChannel: channel),
        throwsA(
          isA<BlinkException>()
              .having((e) => e.code, 'code', code)
              .having(
                (e) => e.diagnostics.map((d) => d.code).toList(),
                'diagnostics',
                diagnostic == null ? isEmpty : contains(diagnostic),
              ),
        ),
      );
      // Never renamed, never rewritten.
      if (before != null) {
        expect(await file.readAsString(), before);
      }
      expect(
        tempRoot.listSync().map((e) => p.basename(e.path)),
        content == null ? isEmpty : equals(<String>['vault.json']),
      );
    }

    test(
      'rejects format 1 / missing / invalid / newer / channel, writing nothing',
      () async {
        await expectLoadError(
          validJson(format: 1, schema: 2),
          code: BlinkErrorCode.protocolMismatch,
          diagnostic: FileVaultDiagnosticCodes.format1RequiresMigration,
        );
        await expectLoadError(
          null,
          code: BlinkErrorCode.ioError,
          diagnostic: FileVaultDiagnosticCodes.vaultJsonMissing,
        );
        await expectLoadError(
          '{broken',
          code: BlinkErrorCode.ioError,
          diagnostic: FileVaultDiagnosticCodes.vaultJsonInvalid,
        );
        await expectLoadError(
          validJson(format: 3),
          code: BlinkErrorCode.protocolMismatch,
          diagnostic: FileVaultDiagnosticCodes.requiresNewerBlink,
        );
        await expectLoadError(
          validJson(schema: fileVaultSchemaVersion + 1),
          code: BlinkErrorCode.protocolMismatch,
          diagnostic: FileVaultDiagnosticCodes.requiresNewerBlink,
        );
        await expectLoadError(
          validJson(schema: 2),
          code: BlinkErrorCode.ioError,
          diagnostic: FileVaultDiagnosticCodes.vaultJsonInvalid,
        );
        await expectLoadError(
          validJson(),
          code: BlinkErrorCode.channelMismatch,
          channel: BlinkChannel.blink,
        );
      },
    );
  });

  group('R1: format 1 reader must stably refuse format 2 vault.json', () {
    test('isLiveVaultSync checks identity, format, and presence', () async {
      final file = File(p.join(tempRoot.path, 'vault.json'));
      final meta = FileVaultMeta.create(channel: BlinkChannel.blink);
      expect(FileVaultMetaStore.isLiveVaultSync(file, meta), isFalse);
      await FileVaultMetaStore.write(file, meta);
      expect(FileVaultMetaStore.isLiveVaultSync(file, meta), isTrue);
      final other = FileVaultMeta.create(channel: BlinkChannel.blink);
      expect(FileVaultMetaStore.isLiveVaultSync(file, other), isFalse);
      await file.writeAsString('{');
      expect(FileVaultMetaStore.isLiveVaultSync(file, meta), isFalse);
    });
    test('guard accepts encoded format 2 meta', () {
      final encoded = FileVaultMetaStore.encode(
        FileVaultMeta.create(channel: BlinkChannel.blink),
      );
      expect(
        () => FileVaultMetaStore.assertLegacyVaultJsonGuardCompatible(encoded),
        returnsNormally,
      );
    });

    test('guard rejects shapes an old build would rename or open', () {
      for (final bad in <Map<String, Object?>>[
        validJson(format: 1, schema: 2),
        validJson(format: 2.0),
        validJson()..remove('schema_version'),
        validJson()..['vault_id'] = 'nope',
        validJson()..['created_at_utc'] = 'yesterday',
      ]) {
        expect(
          () => FileVaultMetaStore.assertLegacyVaultJsonGuardCompatible(
            jsonEncode(bad),
          ),
          throwsStateError,
          reason: '$bad',
        );
      }
      expect(
        () => FileVaultMetaStore.assertLegacyVaultJsonGuardCompatible(
          '\uFEFF${jsonEncode(validJson())}',
        ),
        throwsStateError,
      );
    });

    test('format 1 VaultManager refuses a written format 2 vault twice with zero diff', () async {
      final vaultDir = Directory(p.join(tempRoot.path, 'f2'));
      await vaultDir.create();
      await FileVaultMetaStore.write(
        File(p.join(vaultDir.path, 'vault.json')),
        FileVaultMeta.create(channel: BlinkChannel.blinkDev),
      );
      final before = await File(p.join(vaultDir.path, 'vault.json'))
          .readAsString();
      for (var i = 0; i < 2; i++) {
        await expectLater(
          () => VaultManager.open(
            VaultConfig(
              vaultDir: vaultDir,
              expectedChannel: BlinkChannel.blinkDev,
              enableMirrorExporter: false,
            ),
          ),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.protocolMismatch,
            ),
          ),
        );
      }
      expect(
        vaultDir.listSync().map((e) => p.basename(e.path)).toList(),
        <String>['vault.json'],
      );
      expect(
        await File(p.join(vaultDir.path, 'vault.json')).readAsString(),
        before,
      );
    });
  });
}
