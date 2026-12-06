import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

bool _safeCondition(bool Function() condition) {
  try {
    return condition();
  } on FileSystemException {
    // Transient Windows sharing violations (errno 32) or mid-rename gaps while
    // polling an in-flight atomic write simply mean the condition is not yet met.
    return false;
  }
}

/// Pumps frames and yields to the real Dart event loop (`tester.runAsync`)
/// until [condition] returns `true` or [timeout] elapses.
///
/// The first few iterations yield with `Duration.zero` so synchronous UI
/// rebuilds and fast local I/O finish in sub-millisecond time; slower real-I/O
/// operations then poll on [pollInterval] up to [timeout] so tests neither
/// waste fixed sleep rounds nor flake under heavy CPU contention.
Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 15),
  Duration pollInterval = const Duration(milliseconds: 10),
  bool settle = true,
}) async {
  final sw = Stopwatch()..start();
  await tester.pump();
  var fastYields = 0;
  while (!_safeCondition(condition) && sw.elapsed < timeout) {
    final delay = fastYields < 3
        ? Duration.zero
        : fastYields < 12
        ? pollInterval
        : const Duration(milliseconds: 25);
    final fakeStep = fastYields < 3
        ? Duration.zero
        : const Duration(milliseconds: 20);
    fastYields++;
    await tester.runAsync(() => Future<void>.delayed(delay));
    await tester.pump(fakeStep);
  }
  if (settle) {
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
  }
}

/// Pumps and yields to real I/O until an asynchronous [condition] returns
/// `true` or [timeout] elapses.
Future<void> pumpUntilAsync(
  WidgetTester tester,
  Future<bool> Function() condition, {
  Duration timeout = const Duration(seconds: 15),
  Duration pollInterval = const Duration(milliseconds: 10),
  bool settle = true,
}) async {
  final sw = Stopwatch()..start();
  await tester.pump();
  var fastYields = 0;
  while (sw.elapsed < timeout) {
    try {
      final matched = (await tester.runAsync(condition)) ?? false;
      if (matched) {
        break;
      }
    } on FileSystemException {
      // Retry transient file-sharing races on the next poll turn.
    }
    final delay = fastYields < 3
        ? Duration.zero
        : fastYields < 12
        ? pollInterval
        : const Duration(milliseconds: 25);
    final fakeStep = fastYields < 3
        ? Duration.zero
        : const Duration(milliseconds: 20);
    fastYields++;
    await tester.runAsync(() => Future<void>.delayed(delay));
    await tester.pump(fakeStep);
  }
  if (settle) {
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
  }
}

/// Pumps and yields to real I/O until [finder] matches at least one widget.
Future<void> pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 15),
  bool settle = true,
}) => pumpUntil(
  tester,
  () => finder.evaluate().isNotEmpty,
  timeout: timeout,
  settle: settle,
);

/// Pumps and yields to real I/O until [finder] matches zero widgets.
Future<void> pumpUntilGone(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 15),
  bool settle = true,
}) => pumpUntil(
  tester,
  () => finder.evaluate().isEmpty,
  timeout: timeout,
  settle: settle,
);

/// Bounded real-I/O drain helper for widget tests.
///
/// When [until] is provided, delegates directly to [pumpUntil] (returning
/// immediately once satisfied, with up to [timeout] headroom). Without
/// [until], yields a short bounded number of real event-loop turns.
Future<void> drainRealIo(
  WidgetTester tester, {
  bool Function()? until,
  Duration timeout = const Duration(seconds: 15),
  int settleRounds = 4,
  Duration step = const Duration(milliseconds: 10),
  bool settle = true,
}) async {
  if (until != null) {
    await pumpUntil(
      tester,
      until,
      timeout: timeout,
      pollInterval: step,
      settle: settle,
    );
    return;
  }
  await tester.pump();
  for (var i = 0; i < settleRounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(i == 0 ? Duration.zero : step),
    );
    await tester.pump();
  }
  if (settle) {
    await tester.pumpAndSettle();
  }
}
