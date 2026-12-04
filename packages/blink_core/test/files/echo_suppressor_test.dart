import 'package:blink_core/blink_core.dart';
import 'package:test/test.dart';

/// Deterministic two-phase echo suppression tests (SPK-FV-01 Exp 3B).
void main() {
  late DateTime now;
  late DefaultEchoSuppressor echo;

  const v1 = '1111111111111111111111111111111111111111111111111111111111111111';
  const v2 = '2222222222222222222222222222222222222222222222222222222222222222';
  const v3 = '3333333333333333333333333333333333333333333333333333333333333333';

  void advance(Duration d) => now = now.add(d);

  setUp(() {
    now = DateTime.utc(2026, 12, 5, 8);
    echo = DefaultEchoSuppressor(pathKey: (p) => p, clock: () => now);
  });

  test('committed write is an echo and swallows trailing duplicates', () {
    final ticket = echo.beginSelfWrite('notes/a.md', v1, expectedByteSize: 3);
    expect(ticket.pathKey, 'notes/a.md');
    expect(echo.hasExpectation('notes/a.md'), isTrue);
    echo.commitSelfWrite(ticket);
    expect(echo.consumeIfEcho('notes/a.md', diskSha256: v1), isTrue);
    advance(const Duration(seconds: 2));
    // Windows reports two MODIFY events per save: the slot stays armed.
    expect(echo.consumeIfEcho('notes/a.md', diskSha256: v1), isTrue);
    advance(const Duration(seconds: 3, milliseconds: 1));
    expect(echo.hasExpectation('notes/a.md'), isFalse);
    expect(echo.consumeIfEcho('notes/a.md', diskSha256: v1), isFalse);
  });

  test('in-flight slot matches before commit and times out after 30 s', () {
    echo.beginSelfWrite('a.md', v1);
    advance(const Duration(seconds: 10));
    expect(echo.consumeIfEcho('a.md', diskSha256: v1), isTrue);
    advance(const Duration(seconds: 20));
    expect(echo.hasExpectation('a.md'), isFalse);
    expect(echo.consumeIfEcho('a.md', diskSha256: v1), isFalse);
  });

  test('commit after in-flight timeout still arms a TTL slot', () {
    final ticket = echo.beginSelfWrite('slow.md', v1);
    advance(const Duration(seconds: 31));
    expect(echo.hasExpectation('slow.md'), isFalse);
    echo.commitSelfWrite(ticket);
    expect(echo.consumeIfEcho('slow.md', diskSha256: v1), isTrue);
  });

  test('abort removes the expectation', () {
    final ticket = echo.beginSelfWrite('a.md', v1);
    echo.abortSelfWrite(ticket);
    expect(echo.hasExpectation('a.md'), isFalse);
    expect(echo.consumeIfEcho('a.md', diskSha256: v1), isFalse);
    // Aborting twice or after clear is harmless.
    echo.abortSelfWrite(ticket);
  });

  test('concurrent external rewrite inside the TTL is detected', () {
    // 3B-2: BLINK writes V1, an external program writes V2 35 ms later.
    final ticket = echo.beginSelfWrite('a.md', v1);
    echo.commitSelfWrite(ticket);
    advance(const Duration(milliseconds: 35));
    expect(echo.consumeIfEcho('a.md', diskSha256: v2), isFalse);
  });

  test('external revert to our hash after an external change is detected', () {
    // 3B-3: BLINK V1 → external V2 → external revert to V1, all within 5 s.
    echo.commitSelfWrite(echo.beginSelfWrite('a.md', v1));
    expect(echo.consumeIfEcho('a.md', diskSha256: v2), isFalse);
    advance(const Duration(milliseconds: 500));
    expect(echo.consumeIfEcho('a.md', diskSha256: v1), isFalse);
  });

  test('a miss keeps in-flight writes armed', () {
    echo.commitSelfWrite(echo.beginSelfWrite('a.md', v1));
    final inFlight = echo.beginSelfWrite('a.md', v3);
    expect(echo.consumeIfEcho('a.md', diskSha256: v2), isFalse);
    expect(echo.hasExpectation('a.md'), isTrue);
    // The completed V1 slot is gone, the in-flight V3 slot is not.
    expect(echo.consumeIfEcho('a.md', diskSha256: v3), isTrue);
    echo.commitSelfWrite(inFlight);
    expect(echo.consumeIfEcho('a.md', diskSha256: v1), isFalse);
  });

  test('a hit drops older completed slots but keeps newer ones', () {
    echo.commitSelfWrite(echo.beginSelfWrite('a.md', v1));
    echo.commitSelfWrite(echo.beginSelfWrite('a.md', v2));
    echo.commitSelfWrite(echo.beginSelfWrite('a.md', v3));
    expect(echo.consumeIfEcho('a.md', diskSha256: v2), isTrue);
    expect(echo.consumeIfEcho('a.md', diskSha256: v3), isTrue);
    expect(echo.consumeIfEcho('a.md', diskSha256: v1), isFalse);
  });

  test('expectAbsent matches only an absent file', () {
    echo.expectAbsent('old/a.md');
    expect(echo.hasExpectation('old/a.md'), isTrue);
    expect(echo.consumeIfEcho('old/a.md', diskSha256: null), isTrue);
    expect(echo.consumeIfEcho('old/a.md', diskSha256: v1), isFalse);
    // The miss cleared the absent expectation too.
    expect(echo.consumeIfEcho('old/a.md', diskSha256: null), isFalse);
  });

  test('path keys come from the injected transform', () {
    final ci = DefaultEchoSuppressor(
      pathKey: (p) => p.toLowerCase(),
      clock: () => now,
    );
    ci.commitSelfWrite(ci.beginSelfWrite('Notes/A.md', v1));
    expect(ci.consumeIfEcho('notes/a.md', diskSha256: v1), isTrue);
    expect(echo.hasExpectation('Notes/A.md'), isFalse);
  });

  test('clear drops everything', () {
    echo.commitSelfWrite(echo.beginSelfWrite('a.md', v1));
    echo.beginSelfWrite('b.md', v2);
    echo.expectAbsent('c.md');
    echo.clear();
    for (final path in <String>['a.md', 'b.md', 'c.md']) {
      expect(echo.hasExpectation(path), isFalse);
    }
  });

  test('110 rapid self writes produce zero false positives', () {
    var falsePositives = 0;
    for (var i = 0; i < 110; i++) {
      final path = i < 100 ? 'n/$i.md' : 'n/burst.md';
      final sha = i.toRadixString(16).padLeft(64, '0');
      final ticket = echo.beginSelfWrite(path, sha);
      advance(const Duration(milliseconds: 2));
      echo.commitSelfWrite(ticket);
      // Each atomic write yields several events; the scanner asks per batch.
      for (var dup = 0; dup < 3; dup++) {
        if (!echo.consumeIfEcho(path, diskSha256: sha)) {
          falsePositives++;
        }
      }
      advance(const Duration(milliseconds: 3));
    }
    expect(falsePositives, 0);
  });

  test('expired slots of many paths are swept', () {
    for (var i = 0; i < 300; i++) {
      echo.expectAbsent('p$i');
    }
    advance(const Duration(seconds: 6));
    echo.expectAbsent('fresh');
    for (var i = 0; i < 300; i++) {
      expect(echo.hasExpectation('p$i'), isFalse);
    }
    expect(echo.hasExpectation('fresh'), isTrue);
  });
}
