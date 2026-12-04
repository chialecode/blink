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

  /// Live slots grouped by path key, oldest first.
  final Map<String, List<_EchoSlot>> _slots = <String, List<_EchoSlot>>{};
  int _nextId = 1;

  @override
  SelfWriteTicket beginSelfWrite(
    String osRelPath,
    String expectedSha256, {
    int? expectedByteSize,
  }) {
    final key = pathKey(osRelPath);
    final now = clock();
    _purgeKey(key, now);
    final ticket = SelfWriteTicket(
      id: _nextId++,
      pathKey: key,
      expectedSha256: expectedSha256,
      expectedByteSize: expectedByteSize,
    );
    _slotsFor(key).add(
      _EchoSlot(
        id: ticket.id,
        sha256: expectedSha256,
        inFlight: true,
        deadline: now.add(inFlightTimeout),
      ),
    );
    return ticket;
  }

  @override
  void commitSelfWrite(SelfWriteTicket ticket) {
    final now = clock();
    _purgeKey(ticket.pathKey, now);
    final slots = _slotsFor(ticket.pathKey);
    final index = slots.indexWhere((slot) => slot.id == ticket.id);
    final committed = _EchoSlot(
      id: ticket.id,
      sha256: ticket.expectedSha256,
      inFlight: false,
      deadline: now.add(ttl),
    );
    if (index >= 0) {
      slots[index] = committed;
    } else {
      // The in-flight slot timed out (very slow write); the bytes did land,
      // so the echo is still ours for the TTL.
      slots.add(committed);
    }
  }

  @override
  void abortSelfWrite(SelfWriteTicket ticket) {
    final slots = _slots[ticket.pathKey];
    if (slots == null) {
      return;
    }
    slots.removeWhere((slot) => slot.id == ticket.id);
    if (slots.isEmpty) {
      _slots.remove(ticket.pathKey);
    }
  }

  @override
  void expectAbsent(String osRelPath) {
    final key = pathKey(osRelPath);
    final now = clock();
    _purgeKey(key, now);
    _slotsFor(key).add(
      _EchoSlot(
        id: _nextId++,
        sha256: null,
        inFlight: false,
        deadline: now.add(ttl),
      ),
    );
  }

  @override
  bool hasExpectation(String osRelPath) {
    final key = pathKey(osRelPath);
    _purgeKey(key, clock());
    return _slots.containsKey(key);
  }

  @override
  bool consumeIfEcho(String osRelPath, {required String? diskSha256}) {
    final key = pathKey(osRelPath);
    _purgeKey(key, clock());
    final slots = _slots[key];
    if (slots == null) {
      return false;
    }
    _EchoSlot? hit;
    for (final slot in slots.reversed) {
      if (slot.sha256 == diskSha256) {
        hit = slot;
        break;
      }
    }
    if (hit != null) {
      // Our own echo: keep the hit (trailing duplicate MODIFY events) and
      // drop older completed expectations that can no longer match.
      final hitId = hit.id;
      slots.removeWhere((slot) => slot.id < hitId && !slot.inFlight);
      return true;
    }
    // A real external change: every completed expectation is stale now, so a
    // later external revert to one of those hashes is still detected.
    // In-flight writes stay armed.
    slots.removeWhere((slot) => !slot.inFlight);
    if (slots.isEmpty) {
      _slots.remove(key);
    }
    return false;
  }

  @override
  void clear() {
    _slots.clear();
  }

  List<_EchoSlot> _slotsFor(String key) =>
      _slots.putIfAbsent(key, () => <_EchoSlot>[]);

  void _purgeKey(String key, DateTime now) {
    final slots = _slots[key];
    if (slots == null) {
      return;
    }
    slots.removeWhere((slot) => !now.isBefore(slot.deadline));
    if (slots.isEmpty) {
      _slots.remove(key);
    }
    // Opportunistic global sweep so abandoned paths do not accumulate.
    if (_slots.length > 256) {
      _slots.removeWhere((_, list) {
        list.removeWhere((slot) => !now.isBefore(slot.deadline));
        return list.isEmpty;
      });
    }
  }
}

final class _EchoSlot {
  _EchoSlot({
    required this.id,
    required this.sha256,
    required this.inFlight,
    required this.deadline,
  });

  final int id;

  /// `null` = BLINK expects the path to be absent (own delete / move source).
  final String? sha256;
  final bool inFlight;
  final DateTime deadline;
}
