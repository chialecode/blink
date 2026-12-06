import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'file_vault_layout.dart';
import 'file_vault_meta.dart';
import 'file_vault_models.dart';
import 'path_rules.dart' as rules;
import 'vault_rules.dart';

/// Opens an OS watch stream; injectable so tests can feed synthetic events.
typedef VaultWatchStreamFactory = Stream<FileSystemEvent> Function(
  Directory dir, {
  required bool recursive,
});

/// Tunables from SPK-FV-01 §2.4.
@immutable
final class VaultWatcherConfig {
  const VaultWatcherConfig({
    this.debounce = const Duration(milliseconds: 300),
    this.maxBatchWait = const Duration(milliseconds: 1500),
    this.stormDirtyPathThreshold = 500,
    this.stormEventsPerSecond = 1500,
    this.overflowBackoff = const <Duration>[
      Duration(milliseconds: 10),
      Duration(milliseconds: 100),
      Duration(milliseconds: 500),
      Duration(milliseconds: 2000),
    ],
    this.degradeAfterOverflows = 3,
    this.overflowWindow = const Duration(seconds: 60),
    this.unavailableRetry = const Duration(seconds: 3),
    this.unavailableRetryMax = const Duration(seconds: 30),
    this.includeHidden = false,
  });

  final Duration debounce;
  final Duration maxBatchWait;

  /// A batch with more dirty paths than this becomes `requiresFullScan`.
  final int stormDirtyPathThreshold;

  /// Raw event rate above which the watcher switches to a full scan.
  final int stormEventsPerSecond;
  final List<Duration> overflowBackoff;
  final int degradeAfterOverflows;
  final Duration overflowWindow;
  final Duration unavailableRetry;
  final Duration unavailableRetryMax;
  final bool includeHidden;
}

/// Recursive desktop watcher over the vault root (SPK-FV-01, DEC-038 ①).
///
/// OWNER: implementer D (#69). The interface, [VaultWatcherConfig],
/// [VaultWatchStreamFactory] and the constructor signature of
/// [DefaultVaultWatcher] are frozen; fill in the bodies.
///
/// Must implement:
/// - `dart:io` `Directory.watch(recursive: true)` (Windows/macOS; Windows runs
///   the OS stream in a dedicated isolate in production; an injected
///   [VaultWatchStreamFactory] may run in-isolate for tests). Linux:
///   filtered `watch-then-list` per directory, `ENOSPC` (28) →
///   [VaultWatchState.degradedPolling].
/// - 6-step pre-filter: `/` + NFC; drop `.blink/**` and root `vault.json`;
///   for `FileSystemMoveEvent` filter `path` and `destination` separately
///   (drop `.blink-tmp` source, keep the real target as dirty); drop other
///   `*.blink-tmp`; drop nested vault subtrees (`vault.json` with `channel`);
///   hidden names unless [VaultWatcherConfig.includeHidden] (never drop
///   `.blink-private`); never follow links.
/// - 300 ms debounce, 1,500 ms max wait; storms → one batch with
///   `requiresFullScan: true`; a directory `CREATE` marks the directory dirty
///   (scanner walks it); never trust `FileSystemDeleteEvent.isDirectory`.
/// - Overflow (`FileSystemException` "Directory watcher closed unexpectedly"):
///   re-subscribe first, then emit `requiresFullScan` (reason `overflow`);
///   ≥ 3 overflows in 60 s → `degradedPolling`.
/// - Non-recursive parent-directory sentinel + `vault.json` liveness: root
///   renamed/deleted or volume gone → stop the root stream and go
///   [VaultWatchState.vaultUnavailable] (never emit deletes for it); retry with
///   backoff and emit `requiresFullScan` when it comes back.
/// - [stop] cancels every OS subscription (releases parent-dir handles) and is
///   idempotent.
abstract interface class VaultWatcher {
  VaultWatchState get state;

  Stream<VaultWatchState> get stateChanges;

  /// Debounced batches, already filtered (paths are `os_rel_path`).
  Stream<VaultChangeBatch> get batches;

  Future<void> start();

  Future<void> stop();

  /// Window focus regained / periodic timer: emit a `requiresFullScan` batch
  /// (2 s cooldown for focus).
  void requestFullScan(String reason);

  /// Updates watched directory subscriptions after `.blink-rules.json` changes.
  void refreshRules();
}

final class DefaultVaultWatcher implements VaultWatcher {
  DefaultVaultWatcher({
    required this.layout,
    this.config = const VaultWatcherConfig(),
    this.rulesProvider,
    this.watchFactory,
    VaultClock? clock,
    @visibleForTesting this.perDirectoryOverride,
  }) : clock = clock ?? DateTime.now;

  final FileVaultLayout layout;
  final VaultWatcherConfig config;
  final VaultRulesMatcher Function()? rulesProvider;

  /// `null` = real `Directory.watch`.
  final VaultWatchStreamFactory? watchFactory;
  final VaultClock clock;

  VaultRulesMatcher? get _rulesMatcher => rulesProvider?.call();

  /// Test hook forcing Linux per-directory (`inotify`) or recursive mode.
  @visibleForTesting
  final bool? perDirectoryOverride;

  /// Degraded polling cadence (SPK-FV-01 §2.4: foreground 15 s).
  static const Duration _degradedPollInterval = Duration(seconds: 15);

  /// Native watching is retried after this long in degraded mode.
  static const Duration _degradedResumeAfter = Duration(minutes: 5);

  /// Focus-regain full scans closer together than this are dropped.
  static const Duration _focusCooldown = Duration(seconds: 2);

  static const String _overflowMessagePrefix =
      'Directory watcher closed unexpectedly';

  VaultWatchState _state = VaultWatchState.idle;
  final StreamController<VaultWatchState> _stateController =
      StreamController<VaultWatchState>.broadcast();
  final StreamController<VaultChangeBatch> _batchController =
      StreamController<VaultChangeBatch>.broadcast();

  bool _running = false;
  String _rootAbs = '';
  String? _rootReal;

  /// `vault_id` adopted at the first successful liveness check; a different
  /// vault appearing at the same path is not "the vault came back".
  String? _vaultId;

  // Subscriptions. Generations make callbacks of torn-down streams no-ops.
  int _rootGen = 0;
  int _sentinelGen = 0;
  StreamSubscription<FileSystemEvent>? _rootSub;
  StreamSubscription<FileSystemEvent>? _sentinelSub;

  /// Linux only: one non-recursive watch per directory (inotify).
  final Map<String, StreamSubscription<FileSystemEvent>> _dirSubs =
      <String, StreamSubscription<FileSystemEvent>>{};
  final Set<Future<void>> _pendingCancels = <Future<void>>{};

  // Pending batch.
  final Set<String> _dirty = <String>{};
  final List<VaultPathMove> _moves = <VaultPathMove>[];
  bool _pendingFull = false;
  String? _pendingReason;
  Timer? _debounceTimer;
  Timer? _maxWaitTimer;

  // Storm / overflow / recovery bookkeeping.
  DateTime? _rateWindowStart;
  int _rateCount = 0;
  final List<DateTime> _overflows = <DateTime>[];
  Timer? _retryTimer;
  Duration _unavailableDelay = Duration.zero;
  Timer? _pollTimer;
  Timer? _resumeTimer;
  DateTime? _lastFocusScan;
  final Map<String, bool> _nestedCache = <String, bool>{};

  bool get _perDirectory => perDirectoryOverride ?? Platform.isLinux;

  @override
  VaultWatchState get state => _state;

  @override
  Stream<VaultWatchState> get stateChanges => _stateController.stream;

  @override
  Stream<VaultChangeBatch> get batches => _batchController.stream;

  @override
  Future<void> start() async {
    if (_running) {
      return;
    }
    _running = true;
    _rootAbs = p.normalize(p.absolute(layout.root.path));
    _rootReal = null;
    try {
      final real = p.normalize(Directory(_rootAbs).resolveSymbolicLinksSync());
      if (real != _rootAbs) {
        // macOS reports /private/var/... for /var/...
        _rootReal = real;
      }
    } on FileSystemException {
      // Root missing: handled by the liveness check below.
    }
    if (!_isAlive()) {
      _enterUnavailable();
      return;
    }
    if (await _attachRoot()) {
      _attachSentinel();
      _setState(VaultWatchState.active);
    }
  }

  @override
  Future<void> stop() async {
    _running = false;
    _retryTimer?.cancel();
    _retryTimer = null;
    _stopDegradedTimers();
    _clearPending();
    _detachRoot();
    _detachSentinel();
    _nestedCache.clear();
    _overflows.clear();
    await _drainCancels();
    _setState(VaultWatchState.idle);
  }

  @override
  void requestFullScan(String reason) {
    if (!_running || _state == VaultWatchState.vaultUnavailable) {
      return;
    }
    if (reason == 'focus') {
      final now = clock();
      final last = _lastFocusScan;
      if (last != null &&
          !now.isBefore(last) &&
          now.difference(last) < _focusCooldown) {
        return;
      }
      _lastFocusScan = now;
    }
    _markFull(reason);
    _flush();
  }

  @override
  void refreshRules() {
    if (!_running || !_perDirectory || _state != VaultWatchState.active) {
      return;
    }
    final matcher = _rulesMatcher;
    if (matcher != null) {
      final toDrop = <String>[
        for (final rel in _dirSubs.keys)
          if (rel.isNotEmpty && matcher.isIgnored(rel, isDirectory: true)) rel,
      ];
      for (final rel in toDrop) {
        _unwatchUnder(rel);
      }
    }
    _watchTree('', _rootGen);
  }

  // ---------------------------------------------------------------------------
  // Subscriptions
  // ---------------------------------------------------------------------------

  Stream<FileSystemEvent> _openRoot(
    Directory dir, {
    required bool recursive,
    Completer<void>? ready,
  }) {
    final factory = watchFactory;
    if (factory != null) {
      ready?.complete();
      return factory(dir, recursive: recursive);
    }
    // Windows: drain ReadDirectoryChangesW in a dedicated isolate so a busy
    // main isolate cannot overflow the 64 KiB buffer (SPK-FV-01 Exp 2B).
    if (Platform.isWindows) {
      return _isolateWatchStream(dir, recursive: recursive, ready: ready);
    }
    ready?.complete();
    return dir.watch(recursive: recursive);
  }

  Stream<FileSystemEvent> _openDirect(
    Directory dir, {
    required bool recursive,
  }) {
    final factory = watchFactory;
    if (factory != null) {
      return factory(dir, recursive: recursive);
    }
    return dir.watch(recursive: recursive);
  }

  /// (Re)subscribes the root stream(s). Returns `false` when the watcher
  /// moved to another state instead.
  Future<bool> _attachRoot() async {
    _detachRoot();
    final gen = _rootGen;
    try {
      if (_perDirectory) {
        _watchTree('', gen);
        // Yield a microtask so any immediate error queued during `listen()`
        // runs before we evaluate `gen == _rootGen`, matching `await ready`.
        await Future<void>.value();
        return gen == _rootGen && _running;
      }
      final ready = Completer<void>.sync();
      _rootSub = _openRoot(Directory(_rootAbs), recursive: true, ready: ready)
          .listen(
            (event) => _onEvent(event, gen),
            onError: (Object error, StackTrace _) => _onRootError(error, gen),
            onDone: () => _onRootDone(gen),
          );
      await ready.future;
      return gen == _rootGen && _running;
    } catch (error) {
      _detachRoot();
      if (_isNoSpace(error)) {
        _enterDegraded('enospc');
      } else {
        _enterUnavailable();
      }
      return false;
    }
  }

  /// Non-recursive watch on the parent folder: the only reliable signal that
  /// the root itself was renamed or deleted on Windows (SPK-FV-01 Exp 4A).
  void _attachSentinel() {
    _detachSentinel();
    final parent = p.dirname(_rootAbs);
    if (parent == _rootAbs) {
      return; // Volume root: nothing above to watch.
    }
    final gen = _sentinelGen;
    try {
      _sentinelSub = _openDirect(Directory(parent), recursive: false).listen(
        (event) => _onSentinel(event, gen),
        onError: (Object _, StackTrace _) {},
      );
    } catch (_) {
      // Parent not watchable (permissions): liveness is still checked before
      // every batch.
    }
  }

  void _detachRoot() {
    _rootGen++;
    final sub = _rootSub;
    _rootSub = null;
    if (sub != null) {
      _track(sub.cancel());
    }
    for (final dirSub in _dirSubs.values) {
      _track(dirSub.cancel());
    }
    _dirSubs.clear();
  }

  void _detachSentinel() {
    _sentinelGen++;
    final sub = _sentinelSub;
    _sentinelSub = null;
    if (sub != null) {
      _track(sub.cancel());
    }
  }

  void _track(Future<void> cancel) {
    final guarded = cancel.catchError((Object _) {});
    _pendingCancels.add(guarded);
    guarded.whenComplete(() => _pendingCancels.remove(guarded));
  }

  Future<void> _drainCancels() async {
    while (_pendingCancels.isNotEmpty) {
      await Future.wait(_pendingCancels.toList(growable: false));
    }
  }

  /// Linux: watch-then-list per directory so files created right after a
  /// `mkdir` are not missed; pruned like the scanner walk.
  void _watchTree(String startRel, int gen) {
    final matcher = _rulesMatcher;
    if (startRel.isNotEmpty) {
      if (FileSystemEntity.typeSync(_absOf(startRel), followLinks: false) !=
              FileSystemEntityType.directory ||
          _isNestedVaultRoot(startRel) ||
          (matcher?.isIgnored(startRel, isDirectory: true) ?? false)) {
        return;
      }
    }
    final stack = <String>[startRel];
    while (stack.isNotEmpty) {
      if (gen != _rootGen || !_running) {
        return;
      }
      final rel = stack.removeLast();
      if (_dirSubs.containsKey(rel)) {
        continue;
      }
      final dir = Directory(_absOf(rel));
      var done = false;
      late final StreamSubscription<FileSystemEvent> sub;
      try {
        sub = _openDirect(dir, recursive: false).listen(
          (event) => _onEvent(event, gen),
          onError: (Object error, StackTrace _) => _onDirError(error, rel, gen),
          onDone: () {
            done = true;
            if (_dirSubs[rel] == sub) {
              _dirSubs.remove(rel);
            }
            if (rel.isEmpty) {
              _onRootDone(gen);
            }
          },
        );
      } catch (error) {
        if (_isNoSpace(error)) {
          _enterDegraded('enospc');
          return;
        }
        if (rel.isEmpty) {
          rethrow;
        }
        continue;
      }
      if (gen != _rootGen || !_running) {
        _track(sub.cancel());
        return;
      }
      if (!done) {
        _dirSubs[rel] = sub;
      }
      List<FileSystemEntity> children;
      try {
        children = dir.listSync(followLinks: false);
      } on FileSystemException {
        continue;
      }
      for (final child in children) {
        if (child is! Directory) {
          continue;
        }
        final name = p.basename(child.path);
        final childRel = rel.isEmpty ? name : '$rel/$name';
        if (rel.isEmpty && name == FileVaultLayout.internalDirName) {
          continue;
        }
        if (!config.includeHidden && FileVaultLayout.isHiddenName(name)) {
          continue;
        }
        if (matcher?.isIgnored(childRel, isDirectory: true) ?? false) {
          continue;
        }
        if (_isNestedVaultRoot(childRel)) {
          continue;
        }
        stack.add(childRel);
      }
    }
  }

  void _unwatchUnder(String rel) {
    final keys = _dirSubs.keys
        .where((key) => key == rel || key.startsWith('$rel/'))
        .toList(growable: false);
    for (final key in keys) {
      final sub = _dirSubs.remove(key);
      if (sub != null) {
        _track(sub.cancel());
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Events
  // ---------------------------------------------------------------------------

  void _onEvent(FileSystemEvent event, int gen) {
    if (gen != _rootGen ||
        !_running ||
        _state == VaultWatchState.vaultUnavailable ||
        _state == VaultWatchState.degradedPolling) {
      return;
    }
    var touched = false;
    if (event is FileSystemMoveEvent) {
      final src = _relOf(event.path);
      final destination = event.destination;
      final dst = destination == null ? null : _relOf(destination);
      if (src == FileVaultLayout.vaultJsonFileName ||
          dst == FileVaultLayout.vaultJsonFileName) {
        if (!_isAlive()) {
          _enterUnavailable();
          return;
        }
      }
      if (_isReserved(src) && _isReserved(dst)) {
        return;
      }
      _countRate();
      _noteSubVaultJson(src);
      _noteSubVaultJson(dst);
      // Filter each end separately: an atomic save is MOVE(.x.blink-tmp →
      // x); dropping the whole event would leave only DELETE(x).
      final keepSrc =
          src != null && _accept(src, isDirectory: event.isDirectory);
      final keepDst =
          dst != null && _accept(dst, isDirectory: event.isDirectory);
      if (!_pendingFull) {
        if (keepSrc && keepDst) {
          _moves.add(
            VaultPathMove(
              fromOsRelPath: src,
              toOsRelPath: dst,
              isDirectory: event.isDirectory,
            ),
          );
          touched = true;
        } else if (keepDst) {
          _dirty.add(dst);
          touched = true;
        } else if (keepSrc) {
          _dirty.add(src);
          touched = true;
        }
        touched = _dirtySubVaultFolder(src) || touched;
        touched = _dirtySubVaultFolder(dst) || touched;
      } else if (keepSrc || keepDst) {
        touched = true;
      }
      if (_perDirectory) {
        if (src != null) {
          _unwatchUnder(src);
        }
        if (keepDst && event.isDirectory) {
          _watchTree(dst, gen);
        }
      }
    } else {
      final rel = _relOf(event.path);
      if (rel == null) {
        return;
      }
      if (rel == FileVaultLayout.vaultJsonFileName) {
        if (!_isAlive()) {
          _enterUnavailable();
        }
        return;
      }
      if (_isReserved(rel)) {
        return;
      }
      _countRate();
      _noteSubVaultJson(rel);
      if (!_pendingFull) {
        touched = _dirtySubVaultFolder(rel);
      }
      final eventIsDir = event is! FileSystemDeleteEvent && event.isDirectory;
      if (_accept(rel, isDirectory: eventIsDir)) {
        // Directory CREATE (e.g. a folder moved in from outside) only reports
        // the folder: the scanner walks it. DELETE.isDirectory is never
        // trusted; the scanner resolves directories via the index prefix.
        if (!_pendingFull) {
          _dirty.add(rel);
        }
        touched = true;
        if (_perDirectory &&
            event is FileSystemCreateEvent &&
            event.isDirectory) {
          _watchTree(rel, gen);
        }
      }
      if (_perDirectory && event is FileSystemDeleteEvent) {
        _unwatchUnder(rel);
      }
    }
    if (!touched && !_pendingFull) {
      return;
    }
    if (_dirty.length + _moves.length > config.stormDirtyPathThreshold) {
      _markFull('storm');
    }
    _schedule();
  }

  void _onSentinel(FileSystemEvent event, int gen) {
    if (gen != _sentinelGen || !_running) {
      return;
    }
    if (event is! FileSystemDeleteEvent && event is! FileSystemMoveEvent) {
      return;
    }
    bool isRoot(String? path) =>
        path != null &&
        (p.equals(
              p.normalize(p.absolute(rules.stripExtendedLengthPrefix(path))),
              _rootAbs,
            ) ||
            (_rootReal != null &&
                p.equals(
                  p.normalize(
                    p.absolute(rules.stripExtendedLengthPrefix(path)),
                  ),
                  _rootReal!,
                )));
    final concerned =
        isRoot(event.path) ||
        (event is FileSystemMoveEvent && isRoot(event.destination));
    if (concerned && !_isAlive()) {
      _enterUnavailable();
    }
  }

  void _onRootError(Object error, int gen) {
    if (gen != _rootGen || !_running) {
      return;
    }
    if (_isNoSpace(error) && _perDirectory) {
      _enterDegraded('enospc');
      return;
    }
    if (error is FileSystemException &&
        error.message.startsWith(_overflowMessagePrefix)) {
      _handleOverflow('overflow');
      return;
    }
    if (!_isAlive()) {
      _enterUnavailable();
      return;
    }
    _handleOverflow('watch_error');
  }

  void _onDirError(Object error, String rel, int gen) {
    if (gen != _rootGen || !_running) {
      return;
    }
    if (_isNoSpace(error)) {
      _enterDegraded('enospc');
      return;
    }
    if (rel.isEmpty) {
      _onRootError(error, gen);
      return;
    }
    // A sub-folder that vanished or became unreadable: drop its watch; the
    // parent's events still cover it.
    _unwatchUnder(rel);
  }

  void _onRootDone(int gen) {
    if (gen != _rootGen || !_running) {
      return;
    }
    if (!_isAlive()) {
      _enterUnavailable();
      return;
    }
    _handleOverflow('watch_closed');
  }

  /// Overflow / unexpected close: re-subscribe first (so changes made while
  /// the full scan runs are not missed), then request a full scan.
  void _handleOverflow(String reason) {
    _detachRoot();
    _clearPending();
    final now = clock();
    _overflows
      ..add(now)
      ..removeWhere((t) => now.difference(t) > config.overflowWindow);
    if (!_isAlive()) {
      _enterUnavailable();
      return;
    }
    if (_overflows.length >= config.degradeAfterOverflows) {
      _enterDegraded(reason);
      return;
    }
    final backoff = config.overflowBackoff;
    final delay = backoff.isEmpty
        ? Duration.zero
        : backoff[min(_overflows.length - 1, backoff.length - 1)];
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () async {
      _retryTimer = null;
      if (!_running) {
        return;
      }
      if (!_isAlive()) {
        _enterUnavailable();
        return;
      }
      if (await _attachRoot()) {
        if (_sentinelSub == null) {
          _attachSentinel();
        }
        _setState(VaultWatchState.active);
        _markFull(reason);
        _flush();
      }
    });
  }

  void _enterUnavailable() {
    final wasUnavailable = _state == VaultWatchState.vaultUnavailable;
    _detachRoot();
    _detachSentinel();
    // Events seen while the root disappears (phantom DELETEs, old-prefix
    // CREATEs after a rename) are never emitted (INV-11).
    _clearPending();
    _stopDegradedTimers();
    _retryTimer?.cancel();
    _retryTimer = null;
    _nestedCache.clear();
    _setState(VaultWatchState.vaultUnavailable);
    if (!_running) {
      return;
    }
    if (!wasUnavailable) {
      _unavailableDelay = config.unavailableRetry;
    } else {
      final doubled = _unavailableDelay * 2;
      _unavailableDelay = doubled > config.unavailableRetryMax
          ? config.unavailableRetryMax
          : doubled;
    }
    _retryTimer = Timer(_unavailableDelay, _tryRecover);
  }

  Future<void> _tryRecover() async {
    _retryTimer = null;
    if (!_running || _state != VaultWatchState.vaultUnavailable) {
      return;
    }
    if (!_isAlive()) {
      _enterUnavailable(); // Re-arms with a longer delay.
      return;
    }
    _overflows.clear();
    if (!await _attachRoot()) {
      return;
    }
    _attachSentinel();
    _setState(VaultWatchState.active);
    _markFull('vault_available');
    _flush();
  }

  void _enterDegraded(String reason) {
    _detachRoot();
    _retryTimer?.cancel();
    _retryTimer = null;
    _setState(VaultWatchState.degradedPolling);
    _markFull(reason);
    _flush();
    _stopDegradedTimers();
    _pollTimer = Timer.periodic(_degradedPollInterval, (_) {
      if (!_running || _state != VaultWatchState.degradedPolling) {
        return;
      }
      _markFull('periodic');
      _flush();
    });
    _resumeTimer = Timer(_degradedResumeAfter, () async {
      _resumeTimer = null;
      if (!_running || _state != VaultWatchState.degradedPolling) {
        return;
      }
      if (!_isAlive()) {
        _enterUnavailable();
        return;
      }
      _stopDegradedTimers();
      _overflows.clear();
      if (await _attachRoot()) {
        if (_sentinelSub == null) {
          _attachSentinel();
        }
        _setState(VaultWatchState.active);
        _markFull('resume');
        _flush();
      }
    });
  }

  void _stopDegradedTimers() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _resumeTimer?.cancel();
    _resumeTimer = null;
  }

  // ---------------------------------------------------------------------------
  // Batching
  // ---------------------------------------------------------------------------

  void _countRate() {
    final now = clock();
    final start = _rateWindowStart;
    if (start == null ||
        now.isBefore(start) ||
        now.difference(start) >= const Duration(seconds: 1)) {
      _rateWindowStart = now;
      _rateCount = 0;
    }
    _rateCount++;
    if (_rateCount > config.stormEventsPerSecond) {
      _markFull('storm');
    }
  }

  void _markFull(String reason) {
    _pendingFull = true;
    _pendingReason ??= reason;
    _dirty.clear();
    _moves.clear();
  }

  void _schedule() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(config.debounce, _flush);
    _maxWaitTimer ??= Timer(config.maxBatchWait, _flush);
  }

  void _flush() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _maxWaitTimer?.cancel();
    _maxWaitTimer = null;
    if (!_running) {
      return;
    }
    if (!_pendingFull && _dirty.isEmpty && _moves.isEmpty) {
      return;
    }
    // Liveness gate before anything that could be read as deletes.
    if (!_isAlive()) {
      _enterUnavailable();
      return;
    }
    final batch = _pendingFull
        ? VaultChangeBatch(requiresFullScan: true, reason: _pendingReason)
        : VaultChangeBatch(dirtyOsRelPaths: _dirty, moves: _moves);
    _clearPending();
    _batchController.add(batch);
  }

  void _clearPending() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _maxWaitTimer?.cancel();
    _maxWaitTimer = null;
    _dirty.clear();
    _moves.clear();
    _pendingFull = false;
    _pendingReason = null;
  }

  void _setState(VaultWatchState next) {
    if (_state == next) {
      return;
    }
    _state = next;
    _stateController.add(next);
  }

  // ---------------------------------------------------------------------------
  // Path filtering
  // ---------------------------------------------------------------------------

  bool _isAlive() {
    try {
      if (!Directory(_rootAbs).existsSync()) {
        return false;
      }
      final probe = FileVaultMetaStore.probeSync(
        File(p.join(_rootAbs, FileVaultLayout.vaultJsonFileName)),
      );
      if (probe.kind != VaultJsonKind.format2) {
        return false;
      }
      final id = probe.json?['vault_id'];
      if (id is! String) {
        return false;
      }
      _vaultId ??= id;
      return _vaultId == id;
    } catch (_) {
      return false;
    }
  }

  String? _relOf(String path) {
    final abs = p.normalize(p.absolute(rules.stripExtendedLengthPrefix(path)));
    for (final root in <String?>[_rootAbs, _rootReal]) {
      if (root != null && p.isWithin(root, abs)) {
        return p.split(p.relative(abs, from: root)).join('/');
      }
    }
    return null;
  }

  static bool _isReserved(String? rel) =>
      rel == null || FileVaultLayout.isReservedRootEntry(rel);

  bool _accept(String rel, {bool isDirectory = false}) =>
      FileVaultLayout.shouldIndex(rel, includeHidden: config.includeHidden) &&
      !_underNestedVault(rel) &&
      !(_rulesMatcher?.isIgnored(rel, isDirectory: isDirectory) ?? false);

  /// `true` when a strict ancestor folder is another vault (`INV-06`).
  bool _underNestedVault(String rel) {
    final segments = rel.split('/');
    for (var i = 1; i < segments.length; i++) {
      if (_isNestedVaultRoot(segments.sublist(0, i).join('/'))) {
        return true;
      }
    }
    return false;
  }

  bool _isNestedVaultRoot(String relDir) => _nestedCache.putIfAbsent(
    relDir,
    () => FileVaultMetaStore.probeSync(
      File(p.join(_absOf(relDir), FileVaultLayout.vaultJsonFileName)),
    ).marksVaultRoot,
  );

  /// A `vault.json` inside a sub-folder may turn it into (or out of) a nested
  /// vault: forget cached answers.
  void _noteSubVaultJson(String? rel) {
    if (rel != null &&
        rel.contains('/') &&
        p.posix.basename(rel) == FileVaultLayout.vaultJsonFileName) {
      _nestedCache.clear();
    }
  }

  /// For a sub-folder `vault.json` event, marks the folder itself dirty so the
  /// scanner re-walks it (and stops at it if it is now a vault).
  bool _dirtySubVaultFolder(String? rel) {
    if (rel == null ||
        !rel.contains('/') ||
        p.posix.basename(rel) != FileVaultLayout.vaultJsonFileName) {
      return false;
    }
    final folder = p.posix.dirname(rel);
    if (!_accept(folder)) {
      return false;
    }
    _dirty.add(folder);
    return true;
  }

  String _absOf(String rel) =>
      rel.isEmpty ? _rootAbs : p.joinAll(<String>[_rootAbs, ...rel.split('/')]);

  static bool _isNoSpace(Object error) =>
      error is FileSystemException && error.osError?.errorCode == 28;
}

// -----------------------------------------------------------------------------
// Windows: OS watch stream drained in a dedicated isolate.
// -----------------------------------------------------------------------------

typedef _WatchIsolateArgs = (SendPort, String, bool);

Stream<FileSystemEvent> _isolateWatchStream(
  Directory dir, {
  required bool recursive,
  Completer<void>? ready,
}) {
  late final StreamController<FileSystemEvent> controller;
  // Single port for both messages and onExit (VM sends `null` on termination)
  // so an error sent right before Isolate.exit() is always delivered before
  // the stream closes.
  final events = ReceivePort();
  final exited = Completer<void>();
  Isolate? isolate;
  SendPort? control;
  var cancelled = false;

  void signalReady() {
    if (ready != null && !ready.isCompleted) {
      ready.complete();
    }
  }

  controller = StreamController<FileSystemEvent>(
    onListen: () async {
      events.listen((Object? message) {
        if (message == null) {
          signalReady();
          if (!exited.isCompleted) {
            exited.complete();
          }
          events.close();
          if (!controller.isClosed) {
            controller.close();
          }
          return;
        }
        if (message is SendPort) {
          control = message;
          signalReady();
          if (cancelled) {
            message.send('stop');
          }
          return;
        }
        if (cancelled || controller.isClosed) {
          return;
        }
        _deliverWatchMessage(controller, message);
      });
      try {
        isolate = await Isolate.spawn<_WatchIsolateArgs>(
          _watchIsolateMain,
          (events.sendPort, dir.path, recursive),
          onExit: events.sendPort,
          debugName: 'blink-vault-watcher',
        );
      } catch (error, stackTrace) {
        signalReady();
        if (!exited.isCompleted) {
          exited.complete();
        }
        events.close();
        if (!cancelled && !controller.isClosed) {
          controller.addError(error, stackTrace);
          await controller.close();
        }
      }
    },
    onCancel: () async {
      cancelled = true;
      signalReady();
      control?.send('stop');
      // Wait until the isolate released the OS handle (parent-directory
      // renames fail with osCode 5 while it is held), then force it.
      await exited.future.timeout(
        const Duration(seconds: 2),
        onTimeout: () {
          isolate?.kill(priority: Isolate.immediate);
          events.close();
        },
      );
    },
  );
  return controller.stream;
}

void _watchIsolateMain(_WatchIsolateArgs args) {
  final (out, path, recursive) = args;
  final control = ReceivePort();
  late final StreamSubscription<FileSystemEvent> sub;
  try {
    sub = Directory(path)
        .watch(recursive: recursive)
        .listen(
          (event) => out.send(_encodeWatchEvent(event)),
          onError: (Object error) => out.send(_encodeWatchError(error)),
          onDone: () {
            out.send(const <Object?>['done']);
            control.close();
          },
        );
  } catch (error) {
    out.send(_encodeWatchError(error));
    control.close();
    Isolate.exit();
  }
  control.listen((Object? message) async {
    if (message == 'stop') {
      await sub.cancel();
      control.close();
      Isolate.exit();
    }
  });
  out.send(control.sendPort);
}

List<Object?> _encodeWatchEvent(FileSystemEvent event) => switch (event) {
  FileSystemCreateEvent() => <Object?>['create', event.path, event.isDirectory],
  FileSystemModifyEvent() => <Object?>[
    'modify',
    event.path,
    event.isDirectory,
    event.contentChanged,
  ],
  // DELETE.isDirectory is always false on Windows (and deprecated): drop it.
  FileSystemDeleteEvent() => <Object?>['delete', event.path, false],
  FileSystemMoveEvent() => <Object?>[
    'move',
    event.path,
    event.isDirectory,
    event.destination,
  ],
};

List<Object?> _encodeWatchError(Object error) {
  if (error is FileSystemException) {
    return <Object?>[
      'error',
      error.message,
      error.path,
      error.osError?.message,
      error.osError?.errorCode,
    ];
  }
  return <Object?>['error', '$error', null, null, null];
}

void _deliverWatchMessage(
  StreamController<FileSystemEvent> controller,
  Object? message,
) {
  if (message is! List<Object?> || message.isEmpty) {
    return;
  }
  switch (message[0]) {
    case 'create':
      controller.add(
        FileSystemCreateEvent(message[1]! as String, message[2]! as bool),
      );
    case 'modify':
      controller.add(
        FileSystemModifyEvent(
          message[1]! as String,
          message[2]! as bool,
          message[3]! as bool,
        ),
      );
    case 'delete':
      controller.add(
        FileSystemDeleteEvent(message[1]! as String, message[2]! as bool),
      );
    case 'move':
      controller.add(
        FileSystemMoveEvent(
          message[1]! as String,
          message[2]! as bool,
          message[3] as String?,
        ),
      );
    case 'error':
      final osCode = message[4] as int?;
      controller.addError(
        FileSystemException(
          message[1]! as String,
          message[2] as String? ?? '',
          osCode == null ? null : OSError(message[3] as String? ?? '', osCode),
        ),
      );
    case 'done':
      controller.close();
  }
}
