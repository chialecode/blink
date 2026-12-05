import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart';
import 'package:test/test.dart';

void main() {
  group('SPK-FV-04 FileSyncPathMapper (PT-01..PT-04, PT-12, PT-16)', () {
    const winCaps = SyncTargetPlatformCapabilities.windowsNtfs(
      vaultRootLength: 32,
    );
    const linuxCaps = SyncTargetPlatformCapabilities.linuxPosix();

    test('PT-01 & PT-02: maps Windows 32 reserved names and keeps safe names intact', () {
      const reservedSamples = <String>[
        'CON',
        'nul.txt',
        'PRN.tar.gz',
        'NUL   .md',
        'COM\u00B9.md',
        'LPT\u00B3 .txt',
        'CONIN\$.md',
        'AUX/note.md',
      ];
      for (final sample in reservedSamples) {
        final mapped = FileSyncPathMapper.mapLogicalPathForTarget(
          sample,
          capabilities: winCaps,
        );
        expect(mapped.relPath, equals(sample));
        expect(mapped.isRemapped, isTrue, reason: 'Expected remap for $sample');
        expect(
          mapped.remapReason,
          anyOf('win_reserved', 'parent_remapped'),
          reason: 'Unexpected reason for $sample',
        );
        // Deterministic repeated mapping.
        final mappedAgain = FileSyncPathMapper.mapLogicalPathForTarget(
          sample,
          capabilities: winCaps,
        );
        expect(mappedAgain.localRelPath, equals(mapped.localRelPath));
        for (final seg in mapped.localRelPath.split('/')) {
          expect(
            isWindowsReservedName(seg),
            isFalse,
            reason: 'Mapped segment $seg must not be reserved',
          );
        }
      }

      const safeSamples = <String>[
        'CON1.md',
        'COM10.md',
        'NULL.md',
        '_CON.md',
        'my.CON',
        '.CON',
        'Secret/.blink-private',
      ];
      for (final sample in safeSamples) {
        final mapped = FileSyncPathMapper.mapLogicalPathForTarget(
          sample,
          capabilities: winCaps,
        );
        expect(
          mapped.isRemapped,
          isFalse,
          reason: 'False positive for $sample',
        );
        expect(mapped.localRelPath, equals(sample));
      }
    });

    test('PT-03 & PT-04: rejects U+0000/dot-dot/reserved roots and maps ADS, illegal chars, trailing dots/spaces', () {
      for (final rejected in const <String>[
        'a\u0000b.md',
        '../escape.md',
        'notes/../escape.md',
        '.',
        '..',
        'vault.json',
        '.blink/db/blink.db',
        'notes/.foo.123.abcd.blink-tmp',
      ]) {
        expect(
          () => FileSyncPathMapper.mapLogicalPathForTarget(
            rejected,
            capabilities: winCaps,
          ),
          throwsA(
            isA<BlinkException>().having(
              (e) => e.code,
              'code',
              BlinkErrorCode.invalidArgument,
            ),
          ),
          reason: 'Should hard-reject $rejected',
        );
      }

      final adsMapped = FileSyncPathMapper.mapLogicalPathForTarget(
        'Notes/2026: 复盘?.md',
        capabilities: winCaps,
      );
      expect(adsMapped.relPath, equals('Notes/2026: 复盘?.md'));
      expect(adsMapped.remapReason, equals('invalid_chars'));
      expect(adsMapped.localRelPath, isNot(contains(':')));
      expect(adsMapped.localRelPath, isNot(contains('?')));
      expect(adsMapped.localRelPath, endsWith('.md'));

      final trailingDot = FileSyncPathMapper.mapLogicalPathForTarget(
        'draft...',
        capabilities: winCaps,
      );
      expect(trailingDot.remapReason, equals('trailing_dot_space'));
      expect(trailingDot.localRelPath.endsWith('.'), isFalse);
      expect(trailingDot.localRelPath.endsWith(' '), isFalse);

      final allDots = FileSyncPathMapper.mapLogicalPathForTarget(
        '...',
        capabilities: winCaps,
      );
      expect(allDots.remapReason, equals('trailing_dot_space'));
      expect(allDots.localRelPath, startsWith('_unnamed ['));

      // Regression #6a: leading/trailing spaces MUST NOT be stripped by `.trim()`.
      final trailingSpace = FileSyncPathMapper.mapLogicalPathForTarget(
        'Notes/todo ',
        capabilities: winCaps,
      );
      expect(trailingSpace.relPath, equals('Notes/todo '));
      expect(trailingSpace.remapReason, equals('trailing_dot_space'));
      expect(trailingSpace.localRelPath, startsWith('Notes/todo ['));
      expect(trailingSpace.localRelPath.endsWith(' '), isFalse);

      final mixedTrailing = FileSyncPathMapper.mapLogicalPathForTarget(
        'a. . ',
        capabilities: winCaps,
      );
      expect(mixedTrailing.relPath, equals('a. . '));
      expect(mixedTrailing.remapReason, equals('trailing_dot_space'));
      expect(mixedTrailing.localRelPath.endsWith(' '), isFalse);
      expect(mixedTrailing.localRelPath.endsWith('.'), isFalse);

      final leadingSpace = FileSyncPathMapper.mapLogicalPathForTarget(
        'Notes/ draft.md',
        capabilities: winCaps,
      );
      expect(leadingSpace.relPath, equals('Notes/ draft.md'));
      expect(leadingSpace.localRelPath, equals('Notes/ draft.md'));
      expect(leadingSpace.remapReason, isNull);
    });

    test('PT-12: deterministic cross-timezone conflict copy naming, grapheme truncation, and UUIDv7 derivation', () {
      final longStem = '${'长标题测试' * 16}👨‍👩‍👧‍👦';
      final mainRel = '笔记/$longStem.md';
      const dirtyDevice =
          'Work/Laptop:Super*LongDeviceNameWithEmoji🚀1234567890';

      final pathUtcPlus8 = FileSyncPathMapper.buildConflictCopyLogicalPath(
        mainLogicalRelPath: mainRel,
        losingDeviceName: dirtyDevice,
        losingOpLocalTime: '2026-12-05T15:42:10.000+08:00',
        losingFallbackUtc: DateTime.utc(2026, 12, 5, 7, 42, 10),
      );
      final pathSameFromDifferentReceiver =
          FileSyncPathMapper.buildConflictCopyLogicalPath(
            mainLogicalRelPath: mainRel,
            losingDeviceName: dirtyDevice,
            losingOpLocalTime: '2026-12-05T15:42:10.000+08:00',
            losingFallbackUtc: DateTime.utc(2026, 12, 5, 2, 0, 0),
          );

      expect(pathUtcPlus8, equals(pathSameFromDifferentReceiver));
      final leaf = pathUtcPlus8.split('/').last;
      expect(leaf, contains('冲突副本 '));
      expect(leaf, contains('2026-12-05 1542'));
      expect(leaf, endsWith('.md'));
      expect(
        utf8.encode(leaf).length,
        lessThanOrEqualTo(conflictCopyMaxUtf8Bytes),
      );
      expect(leaf.length, lessThanOrEqualTo(conflictCopyMaxUtf16Units));
      // Ensure UTF-8 round-trip has zero broken surrogate pairs.
      expect(
        utf8.decode(utf8.encode(leaf), allowMalformed: false),
        equals(leaf),
      );

      // Negative timezone offset stays faithful to losing device wall clock.
      final pathUtcMinus5 = FileSyncPathMapper.buildConflictCopyLogicalPath(
        mainLogicalRelPath: '笔记/计划.md',
        losingDeviceName: 'Phone-B',
        losingOpLocalTime: '2026-12-04T22:15:00.000-05:00',
        losingFallbackUtc: DateTime.utc(2026, 12, 5, 3, 15),
      );
      expect(pathUtcMinus5, equals('笔记/计划 (冲突副本 Phone-B 2026-12-04 2215).md'));

      // Deterministic conflict copy file_id is a valid RFC 9562 UUIDv7.
      final copyId1 = FileSyncPathMapper.deriveConflictCopyFileId(
        'op-lose-001',
      );
      final copyId2 = FileSyncPathMapper.deriveConflictCopyFileId(
        'op-lose-001',
      );
      final copyIdOther = FileSyncPathMapper.deriveConflictCopyFileId(
        'op-lose-002',
      );
      expect(copyId1, equals(copyId2));
      expect(copyId1, isNot(equals(copyIdOther)));
      expect(isValidUuidV7(copyId1), isTrue);
    });

    test('PT-16 & Windows long path: truncates >255 UTF-8 byte segment on POSIX and >255 full path on Windows', () {
      // 100 Chinese characters = 300 UTF-8 bytes (> 255 POSIX limit).
      final hundredHanzi = '${'汉' * 100}.md';
      final posixMapped = FileSyncPathMapper.mapLogicalPathForTarget(
        'notes/$hundredHanzi',
        capabilities: linuxCaps,
      );
      expect(posixMapped.remapReason, equals('segment_too_long'));
      final posixLeaf = posixMapped.localRelPath.split('/').last;
      expect(utf8.encode(posixLeaf).length, lessThanOrEqualTo(255));
      expect(posixLeaf, endsWith('.md'));

      // Deep Windows path > 255 compresses to <= 240.
      const deepWinCaps = SyncTargetPlatformCapabilities.windowsNtfs(
        vaultRootLength: 80,
      );
      final deepRel =
          '${'folder_segment_alpha_' * 3}/${'subfolder_segment_beta_' * 3}/${'document_name_gamma_' * 3}.md';
      final winLongMapped = FileSyncPathMapper.mapLogicalPathForTarget(
        deepRel,
        capabilities: deepWinCaps,
      );
      expect(winLongMapped.remapReason, equals('path_too_long'));
      expect(
        deepWinCaps.vaultRootLength + 1 + winLongMapped.localRelPath.length,
        lessThanOrEqualTo(deepWinCaps.targetWindowsFullPathBudget),
      );

      // Regression #6b: Windows long path with long extension (`abcdef.markdown`,
      // where `~<sha6>.markdown` > segment length) must NEVER throw ArgumentError!
      const nearLimitWinCaps = SyncTargetPlatformCapabilities.windowsNtfs(
        vaultRootLength: 230,
      );
      final longExtLeaf = FileSyncPathMapper.mapLogicalPathForTarget(
        'dir/subdir/abcdef.markdown',
        capabilities: nearLimitWinCaps,
      );
      expect(longExtLeaf.relPath, equals('dir/subdir/abcdef.markdown'));
      expect(longExtLeaf.remapReason, equals('path_too_long'));
      expect(
        nearLimitWinCaps.vaultRootLength + 1 + longExtLeaf.localRelPath.length,
        lessThanOrEqualTo(nearLimitWinCaps.maxWindowsFullPathLength),
      );

      // When a directory segment can shrink, preserve the file's `.markdown` ext.
      const dirShrinkCaps = SyncTargetPlatformCapabilities.windowsNtfs(
        vaultRootLength: 215,
      );
      final dirShrinkMapped = FileSyncPathMapper.mapLogicalPathForTarget(
        'very_long_directory_name_here/abcdef.markdown',
        capabilities: dirShrinkCaps,
      );
      expect(dirShrinkMapped.remapReason, equals('path_too_long'));
      expect(dirShrinkMapped.localRelPath, endsWith('/abcdef.markdown'));
      expect(
        dirShrinkCaps.vaultRootLength + 1 + dirShrinkMapped.localRelPath.length,
        lessThanOrEqualTo(dirShrinkCaps.targetWindowsFullPathBudget),
      );
    });

    test(
      'probeCapabilities runs cleanly in isolated vault and removes .fs-probe',
      () async {
        final tmp = await Directory.systemTemp.createTemp('blink_probe_test_');
        addTearDown(() async {
          if (await tmp.exists()) {
            await tmp.delete(recursive: true);
          }
        });
        final vault = await FileVault.create(
          FileVaultConfig(
            vaultDir: tmp,
            expectedChannel: BlinkChannel.blinkDev,
          ),
        );
        addTearDown(vault.close);

        final caps = FileSyncPathMapper.probeCapabilities(vault.layout);
        expect(caps.isWindows, equals(Platform.isWindows));
        expect(
          Directory('${vault.layout.internalDir.path}/.fs-probe').existsSync(),
          isFalse,
        );
      },
    );
  });
}
