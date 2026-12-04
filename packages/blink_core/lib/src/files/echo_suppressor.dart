import 'package:meta/meta.dart';

import 'file_vault_models.dart';
import 'path_rules.dart' as rules;

/// Detects that BLINK's own writes come back as watcher events and must not be
/// treated as external changes (SPK-FV-01 §2.3 Exp 3, §2.4 "回声抑制两段式").
///
/// OWNER: implementer D (#69). The interface, [SelfWriteTicket] and the
/// constructor signature of [DefaultEchoSuppressor] are frozen; fill in the
/// bodies.
///
/// Protocol:
/// 1. Writer calls [beginSelfWrite] with the target path and expected hash
///    *before* touching disk (in-flight slot, timeout 30 s).
/// 2. After the atomic rename: [commitSelfWrite] (slot expires at now + 5 s),
///    or [abortSelfWrite] on failure.
/// 3. Moves / deletes by BLINK: [expectAbsent] for the source (5 s), and
///    [beginSelfWrite]/[commitSelfWrite] with the content hash for the target.
/// 4. After debounce the scanner calls [consumeIfEcho] with the hash it read
///    from disk (`null` = file absent). A hit keeps the slot until expiry so
///    trailing duplicate `MODIFY` events are swallowed; a miss is a real
///    external change and clears every *completed* slot for that path (keeps
///    in-flight ones).
/// Paths are matched on `pathKey(osRelPath)` (default `canonicalKey`), and the
/// watcher reports `MOVE.destination` for temp-file renames.
abstract interface class EchoSuppressor {
  SelfWriteTicket beginSelfWrite(
    String osRelPath,
    String expectedSha256, {
    int? expectedByteSize,
  });

  void commitSelfWrite(SelfWriteTicket ticket);

  void abortSelfWrite(SelfWriteTicket ticket);

  /// BLINK itself removed / moved away [osRelPath]; a following delete event
  /// within the TTL is an echo.
  void expectAbsent(String osRelPath);

  /// Whether any live (in-flight or unexpired) expectation exists for the path;
  /// lets the scanner skip hashing when there is nothing to compare.
  bool hasExpectation(String osRelPath);

  /// Returns `true` when the observed disk state ([diskSha256], `null` when the
  /// file is absent) matches a live expectation (i.e. it is our own echo).
  bool consumeIfEcho(String osRelPath, {required String? diskSha256});

  /// Drops all slots (vault switch / close).
  void clear();
}

/// Handle returned by [EchoSuppressor.beginSelfWrite].
@immutable
final class SelfWriteTicket {
  const SelfWriteTicket({
    required this.id,
    required this.pathKey,
    required this.expectedSha256,
    this.expectedByteSize,
  });

  final int id;
  final String pathKey;
  final String expectedSha256;
  final int? expectedByteSize;
}

final class DefaultEchoSuppressor implements EchoSuppressor {
  DefaultEchoSuppressor({
    VaultPathTransform? pathKey,
    VaultClock? clock,
    this.ttl = const Duration(seconds: 5),
    this.inFlightTimeout = const Duration(seconds: 30),
  }) : pathKey = pathKey ?? rules.canonicalKey,
       clock = clock ?? DateTime.now;

  final VaultPathTransform pathKey;
  final VaultClock clock;
  final Duration ttl;
  final Duration inFlightTimeout;

  @override
  SelfWriteTicket beginSelfWrite(
    String osRelPath,
    String expectedSha256, {
    int? expectedByteSize,
  }) {
    throw UnimplementedError('EchoSuppressor.beginSelfWrite (owner: D)');
  }

  @override
  void commitSelfWrite(SelfWriteTicket ticket) {
    throw UnimplementedError('EchoSuppressor.commitSelfWrite (owner: D)');
  }

  @override
  void abortSelfWrite(SelfWriteTicket ticket) {
    throw UnimplementedError('EchoSuppressor.abortSelfWrite (owner: D)');
  }

  @override
  void expectAbsent(String osRelPath) {
    throw UnimplementedError('EchoSuppressor.expectAbsent (owner: D)');
  }

  @override
  bool hasExpectation(String osRelPath) {
    throw UnimplementedError('EchoSuppressor.hasExpectation (owner: D)');
  }

  @override
  bool consumeIfEcho(String osRelPath, {required String? diskSha256}) {
    throw UnimplementedError('EchoSuppressor.consumeIfEcho (owner: D)');
  }

  @override
  void clear() {
    throw UnimplementedError('EchoSuppressor.clear (owner: D)');
  }
}
