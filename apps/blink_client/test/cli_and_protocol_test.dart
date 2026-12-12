import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:blink_client/platform/cli_args.dart';
import 'package:blink_client/platform/control_protocol.dart';

void main() {
  group('CLI argument parsing (M2-K03)', () {
    test('defaults to normal interactive mode when no args given', () {
      final opts = parseLaunchOptions(
        const <String>[],
        environment: const <String, String>{},
      );
      expect(opts.mode, LaunchMode.normal);
      expect(opts.isBackground, isFalse);
      expect(opts.isQuitForUpdate, isFalse);
      expect(opts.quiet, isFalse);
      expect(opts.unknownArgs, isEmpty);
    });

    test('parses --background and BLINK_QUIET=1', () {
      final opts = parseLaunchOptions(
        const <String>['--background'],
        environment: const <String, String>{'BLINK_QUIET': '1'},
      );
      expect(opts.mode, LaunchMode.background);
      expect(opts.isBackground, isTrue);
      expect(opts.quiet, isTrue);
    });

    test('parses --quit-for-update with priority over --background', () {
      final opts = parseLaunchOptions(
        const <String>['--background', '--quit-for-update', '--extra'],
        environment: const <String, String>{'BLINK_QUIET': '0'},
      );
      expect(opts.mode, LaunchMode.quitForUpdate);
      expect(opts.isQuitForUpdate, isTrue);
      expect(opts.quiet, isFalse);
      expect(opts.unknownArgs, const <String>['--extra']);
      expect(opts.standaloneMarkdownMode, isFalse);
      expect(opts.standaloneMarkdownPath, isNull);
    });

    test('exports single-source standalone Markdown constants', () {
      expect(kOpenMarkdownFlag, '--open-markdown');
      expect(kStandaloneMarkdownExtensions, const <String>['.md', '.markdown']);
      expect(isStandaloneMarkdownFilePath('notes.md'), isTrue);
      expect(isStandaloneMarkdownFilePath(r'docs\README.MD'), isTrue);
      expect(isStandaloneMarkdownFilePath('guide.MarkDown'), isTrue);
      expect(isStandaloneMarkdownFilePath('notes.txt'), isFalse);
      expect(isStandaloneMarkdownFilePath('.md'), isFalse);
      expect(isStandaloneMarkdownFilePath('--open-markdown'), isFalse);
    });

    test('parses --open-markdown with file path, =path, and empty path', () {
      final withFile = parseLaunchOptions(const <String>[
        '--open-markdown',
        r'notes\hello world.md',
      ], environment: const <String, String>{});
      expect(withFile.mode, LaunchMode.standaloneMarkdown);
      expect(withFile.standaloneMarkdownMode, isTrue);
      expect(withFile.standaloneMarkdownPath, r'notes\hello world.md');
      expect(withFile.unknownArgs, isEmpty);

      final withPlainText = parseLaunchOptions(const <String>[
        '--open-markdown=draft.txt',
      ], environment: const <String, String>{});
      expect(withPlainText.mode, LaunchMode.standaloneMarkdown);
      expect(withPlainText.standaloneMarkdownMode, isTrue);
      expect(withPlainText.standaloneMarkdownPath, 'draft.txt');
      expect(withPlainText.unknownArgs, isEmpty);

      final emptyPath = parseLaunchOptions(
        const <String>['--open-markdown'],
        environment: const <String, String>{'BLINK_QUIET': '1'},
      );
      expect(emptyPath.mode, LaunchMode.standaloneMarkdown);
      expect(emptyPath.standaloneMarkdownMode, isTrue);
      expect(emptyPath.standaloneMarkdownPath, isNull);
      expect(emptyPath.quiet, isTrue);
      expect(emptyPath.unknownArgs, isEmpty);

      final flagFollowedByUnknown = parseLaunchOptions(const <String>[
        '--open-markdown',
        '--unknown-flag',
      ], environment: const <String, String>{});
      expect(flagFollowedByUnknown.standaloneMarkdownMode, isTrue);
      expect(flagFollowedByUnknown.standaloneMarkdownPath, isNull);
      expect(flagFollowedByUnknown.unknownArgs, const <String>[
        '--unknown-flag',
      ]);
    });

    test('parses bare positional .md and .markdown paths into standalone mode', () {
      final mdOpts = parseLaunchOptions(const <String>[
        r'folder\README.MD',
      ], environment: const <String, String>{});
      expect(mdOpts.mode, LaunchMode.standaloneMarkdown);
      expect(mdOpts.standaloneMarkdownMode, isTrue);
      expect(mdOpts.standaloneMarkdownPath, r'folder\README.MD');
      expect(mdOpts.unknownArgs, isEmpty);

      final markdownOpts = parseLaunchOptions(const <String>[
        'spec.markdown',
      ], environment: const <String, String>{});
      expect(markdownOpts.mode, LaunchMode.standaloneMarkdown);
      expect(markdownOpts.standaloneMarkdownMode, isTrue);
      expect(markdownOpts.standaloneMarkdownPath, 'spec.markdown');
      expect(markdownOpts.unknownArgs, isEmpty);

      // Non-markdown bare positional argument stays in normal mode unknownArgs.
      final txtOpts = parseLaunchOptions(const <String>[
        'plain.txt',
      ], environment: const <String, String>{});
      expect(txtOpts.mode, LaunchMode.normal);
      expect(txtOpts.standaloneMarkdownMode, isFalse);
      expect(txtOpts.standaloneMarkdownPath, isNull);
      expect(txtOpts.unknownArgs, const <String>['plain.txt']);
    });

    test(
      '--quit-for-update and --background precedence over bare markdown path',
      () {
        final quitVsFlag = parseLaunchOptions(const <String>[
          '--quit-for-update',
          '--open-markdown',
          'doc.md',
        ], environment: const <String, String>{});
        expect(quitVsFlag.mode, LaunchMode.quitForUpdate);
        expect(quitVsFlag.isQuitForUpdate, isTrue);
        expect(quitVsFlag.standaloneMarkdownMode, isFalse);
        expect(quitVsFlag.standaloneMarkdownPath, isNull);

        final quitVsPositional = parseLaunchOptions(const <String>[
          '--quit-for-update',
          'doc.md',
        ], environment: const <String, String>{});
        expect(quitVsPositional.mode, LaunchMode.quitForUpdate);
        expect(quitVsPositional.standaloneMarkdownMode, isFalse);
        expect(quitVsPositional.unknownArgs, const <String>['doc.md']);

        final bgVsPositional = parseLaunchOptions(const <String>[
          '--background',
          'doc.md',
        ], environment: const <String, String>{});
        expect(bgVsPositional.mode, LaunchMode.background);
        expect(bgVsPositional.isBackground, isTrue);
        expect(bgVsPositional.standaloneMarkdownMode, isFalse);
        expect(bgVsPositional.unknownArgs, const <String>['doc.md']);
      },
    );
  });

  group('Control pipe JSON protocol (M2-K03)', () {
    test('encodes and decodes all supported commands', () {
      for (final cmd in ControlCommand.values) {
        final encoded = ControlRequest.fromCommand(cmd).encodeLine();
        expect(encoded.endsWith('\n'), isTrue);
        final parsed = parseControlRequestBytes(utf8.encode(encoded));
        expect(parsed.isValid, isTrue);
        expect(parsed.command, cmd);
        expect(parsed.errorResponse, isNull);
      }
    });

    test('encodes and decodes ok and error responses', () {
      const ok = ControlResponse.ok();
      expect(ok.encodeLine(), '{"ok":true}\n');
      expect(ControlResponse.tryDecodeLine(ok.encodeLine()), ok);

      const busy = ControlResponse.error('busy');
      expect(busy.encodeLine(), '{"ok":false,"reason":"busy"}\n');
      expect(ControlResponse.tryDecodeLine(busy.encodeLine()), busy);

      expect(ControlResponse.tryDecodeLine(''), isNull);
      expect(ControlResponse.tryDecodeLine('not-json'), isNull);
      expect(ControlResponse.tryDecodeLine('{"ok":"yes"}'), isNull);
    });

    test('rejects unknown commands cleanly', () {
      final parsed = parseControlRequestBytes(
        utf8.encode('{"cmd":"restart"}\n'),
      );
      expect(parsed.isValid, isFalse);
      expect(
        parsed.errorResponse,
        const ControlResponse.error('unknown_command'),
      );
    });

    test('rejects malformed JSON, non-object JSON, and invalid UTF-8 without throwing', () {
      for (final sample in <List<int>>[
        utf8.encode(''),
        utf8.encode('   \r\n'),
        utf8.encode('{bad json'),
        utf8.encode('["focus"]'),
        utf8.encode('{"cmd": 123}'),
        utf8.encode('{"cmd": ""}'),
        utf8.encode('{}'),
        <int>[0xFF, 0xFE, 0xFD],
      ]) {
        final parsed = parseControlRequestBytes(sample);
        expect(parsed.isValid, isFalse);
        expect(
          parsed.errorResponse,
          const ControlResponse.error('invalid_request'),
        );
      }
    });

    test('rejects oversized lines exceeding kMaxControlLineBytes', () {
      final huge = List<int>.filled(kMaxControlLineBytes + 1, 0x61);
      final parsed = parseControlRequestBytes(huge);
      expect(parsed.isValid, isFalse);
      expect(
        parsed.errorResponse,
        const ControlResponse.error('invalid_request'),
      );
    });
  });
}
