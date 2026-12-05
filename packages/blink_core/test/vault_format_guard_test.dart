import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// SPK-FV-05 1K: the format 1 `VaultManager` must refuse `format_version < 1`
/// or `schema_version < 1` without renaming or populating the folder.
void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('blink_vault_guard_test_');
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  for (final versions in <(int, int)>[(0, 2), (-1, 2), (1, 0)]) {
    test(
      'refuses format_version=${versions.$1} schema_version=${versions.$2}',
      () async {
        final dir = Directory(
          p.join(tempRoot.path, 'v${versions.$1}_${versions.$2}'),
        );
        await dir.create();
        final vaultJson = File(p.join(dir.path, 'vault.json'));
        final content = jsonEncode(<String, Object?>{
          'format_version': versions.$1,
          'schema_version': versions.$2,
          'vault_id': generateUuidV7(),
          'channel': 'blink-dev',
          'created_at_utc': DateTime.utc(2026, 12, 4).toIso8601String(),
        });
        await vaultJson.writeAsString(content);

        for (var i = 0; i < 2; i++) {
          await expectLater(
            () => VaultManager.open(
              VaultConfig(
                vaultDir: dir,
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
        expect(dir.listSync().map((e) => p.basename(e.path)).toList(), <String>[
          'vault.json',
        ]);
        expect(await vaultJson.readAsString(), content);
      },
    );
  }
}
