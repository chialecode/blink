import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show Rect;

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' as win32;

import 'package:blink_client/platform/atomic_io.dart';
import 'package:blink_client/platform/desktop_settings.dart';
import 'package:blink_client/platform/paths.dart';

/// Default standalone Markdown editor window width in logical pixels.
const double kStandaloneDefaultWindowWidth = 960.0;

/// Default standalone Markdown editor window height in logical pixels.
const double kStandaloneDefaultWindowHeight = 680.0;

/// Minimum standalone Markdown editor window width in logical pixels.
const double kStandaloneMinWindowWidth = 560.0;

/// Minimum standalone Markdown editor window height in logical pixels.
const double kStandaloneMinWindowHeight = 420.0;

/// Diagonal cascade offset applied when other live standalone windows exist.
const double kStandaloneWindowCascadeStep = 28.0;

/// Minimum visible overlap (in logical pixels) required along both axes to
/// consider a restored window position reachable on a display work area.
const double kStandaloneMinVisibleOverlapPx = 120.0;

/// Surface theme preference stored in `<appRoot>/standalone/settings.json`.
enum StandaloneSurfaceOverride {
  followSystem('system'),
  day('day'),
  sepia('sepia'),
  dark('dark');

  const StandaloneSurfaceOverride(this.wireValue);

  final String wireValue;

  DesktopSurfacePreference? toDesktopPreference() => switch (this) {
    StandaloneSurfaceOverride.followSystem => null,
    StandaloneSurfaceOverride.day => DesktopSurfacePreference.day,
    StandaloneSurfaceOverride.sepia => DesktopSurfacePreference.sepia,
    StandaloneSurfaceOverride.dark => DesktopSurfacePreference.dark,
  };

  static StandaloneSurfaceOverride fromDesktopPreference(
    DesktopSurfacePreference? pref,
  ) => switch (pref) {
    null => StandaloneSurfaceOverride.followSystem,
    DesktopSurfacePreference.day => StandaloneSurfaceOverride.day,
    DesktopSurfacePreference.sepia => StandaloneSurfaceOverride.sepia,
    DesktopSurfacePreference.dark => StandaloneSurfaceOverride.dark,
  };

  static StandaloneSurfaceOverride? tryParse(Object? raw) {
    if (raw is! String) {
      return null;
    }
    for (final value in StandaloneSurfaceOverride.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Standalone-only preferences persisted strictly in
/// `<appRoot>/standalone/settings.json` (never touching `desktop.json`).
class StandaloneEditorSettings {
  const StandaloneEditorSettings({
    this.autoSave = false,
    this.surfaceOverride,
    this.editorModeOverride,
  });

  /// Whether edits automatically flush to disk (defaults to `false`: explicit
  /// manual save via `Ctrl+S` or title-bar Save button).
  final bool autoSave;

  /// Standalone-local theme override (`null` inherits read-only initial value
  /// from `desktop.json`).
  final StandaloneSurfaceOverride? surfaceOverride;

  /// Standalone-local editor mode override (`null` inherits read-only initial
  /// value from `desktop.json`, defaulting to `wysiwyg`).
  final NoteEditorMode? editorModeOverride;

  StandaloneEditorSettings copyWith({
    bool? autoSave,
    StandaloneSurfaceOverride? surfaceOverride,
    bool clearSurfaceOverride = false,
    NoteEditorMode? editorModeOverride,
    bool clearEditorModeOverride = false,
  }) {
    return StandaloneEditorSettings(
      autoSave: autoSave ?? this.autoSave,
      surfaceOverride: clearSurfaceOverride
          ? null
          : (surfaceOverride ?? this.surfaceOverride),
      editorModeOverride: clearEditorModeOverride
          ? null
          : (editorModeOverride ?? this.editorModeOverride),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'autoSave': autoSave,
    if (surfaceOverride != null) 'surfaceMode': surfaceOverride!.wireValue,
    if (editorModeOverride != null) 'editorMode': editorModeOverride!.wireValue,
  };

  static StandaloneEditorSettings? tryFromJson(Map<String, Object?> json) {
    var autoSave = false;
    if (json.containsKey('autoSave') && json['autoSave'] != null) {
      final raw = json['autoSave'];
      if (raw is! bool) {
        return null;
      }
      autoSave = raw;
    }

    StandaloneSurfaceOverride? surface;
    if (json.containsKey('surfaceMode') && json['surfaceMode'] != null) {
      final parsed = StandaloneSurfaceOverride.tryParse(json['surfaceMode']);
      if (parsed == null) {
        return null;
      }
      surface = parsed;
    }

    NoteEditorMode? mode;
    if (json.containsKey('editorMode') && json['editorMode'] != null) {
      final parsed = NoteEditorMode.tryParse(json['editorMode']);
      if (parsed == null) {
        return null;
      }
      mode = parsed;
    }

    return StandaloneEditorSettings(
      autoSave: autoSave,
      surfaceOverride: surface,
      editorModeOverride: mode,
    );
  }
}

/// Atomic store for `<appRoot>/standalone/settings.json`.
class StandaloneEditorSettingsStore {
  const StandaloneEditorSettingsStore({required this.file});

  final File file;

  StandaloneEditorSettings loadSync() {
    if (!file.existsSync()) {
      return const StandaloneEditorSettings();
    }
    try {
      final raw = file.readAsStringSync(encoding: utf8);
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final typed = <String, Object?>{};
        for (final entry in decoded.entries) {
          if (entry.key is String) {
            typed[entry.key as String] = entry.value;
          }
        }
        return StandaloneEditorSettings.tryFromJson(typed) ??
            const StandaloneEditorSettings();
      }
    } catch (_) {
      // Corrupt standalone settings fall back safely to defaults.
    }
    return const StandaloneEditorSettings();
  }

  void saveSync(StandaloneEditorSettings settings) {
    const encoder = JsonEncoder.withIndent('  ');
    writeStringAtomicallySync(file, '${encoder.convert(settings.toJson())}\n');
  }
}

/// Read-only initial preferences inherited from `<appRoot>/settings/desktop.json`
/// without ever writing, touching, or renaming `desktop.json`.
({DesktopSurfacePreference? surfaceMode, NoteEditorMode editorMode})
readDesktopInitialPreferencesReadOnly(File desktopSettingsFile) {
  if (!desktopSettingsFile.existsSync()) {
    return (surfaceMode: null, editorMode: NoteEditorMode.wysiwyg);
  }
  try {
    final raw = desktopSettingsFile.readAsStringSync(encoding: utf8);
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      return (surfaceMode: null, editorMode: NoteEditorMode.wysiwyg);
    }
    final surface = DesktopSurfacePreference.tryParse(decoded['surfaceMode']);
    final mode =
        NoteEditorMode.tryParse(decoded['defaultNoteEditorMode']) ??
        NoteEditorMode.wysiwyg;
    return (surfaceMode: surface, editorMode: mode);
  } catch (_) {
    return (surfaceMode: null, editorMode: NoteEditorMode.wysiwyg);
  }
}

/// Persisted standalone window geometry (`<appRoot>/standalone/window.json`).
class StandaloneWindowBounds {
  const StandaloneWindowBounds({
    this.x,
    this.y,
    required this.width,
    required this.height,
    this.maximized = false,
  });

  final double? x;
  final double? y;
  final double width;
  final double height;
  final bool maximized;

  Rect? get rect =>
      (x != null && y != null) ? Rect.fromLTWH(x!, y!, width, height) : null;

  Map<String, Object?> toJson() => <String, Object?>{
    if (x != null) 'x': x,
    if (y != null) 'y': y,
    'width': width,
    'height': height,
    'maximized': maximized,
  };

  static StandaloneWindowBounds? tryFromJson(Map<String, Object?> json) {
    final rawWidth = json['width'];
    final rawHeight = json['height'];
    if (rawWidth is! num ||
        !rawWidth.isFinite ||
        rawWidth <= 0 ||
        rawHeight is! num ||
        !rawHeight.isFinite ||
        rawHeight <= 0) {
      return null;
    }

    double? x;
    if (json.containsKey('x') && json['x'] != null) {
      final rawX = json['x'];
      if (rawX is! num || !rawX.isFinite) {
        return null;
      }
      x = rawX.toDouble();
    }

    double? y;
    if (json.containsKey('y') && json['y'] != null) {
      final rawY = json['y'];
      if (rawY is! num || !rawY.isFinite) {
        return null;
      }
      y = rawY.toDouble();
    }

    var maximized = false;
    if (json.containsKey('maximized') && json['maximized'] != null) {
      final rawMax = json['maximized'];
      if (rawMax is! bool) {
        return null;
      }
      maximized = rawMax;
    }

    return StandaloneWindowBounds(
      x: x,
      y: y,
      width: rawWidth.toDouble(),
      height: rawHeight.toDouble(),
      maximized: maximized,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StandaloneWindowBounds &&
          other.x == x &&
          other.y == y &&
          other.width == width &&
          other.height == height &&
          other.maximized == maximized;

  @override
  int get hashCode => Object.hash(x, y, width, height, maximized);
}

/// Atomic store for `<appRoot>/standalone/window.json`.
class StandaloneWindowBoundsStore {
  const StandaloneWindowBoundsStore({required this.file});

  final File file;

  StandaloneWindowBounds? loadSync() {
    if (!file.existsSync()) {
      return null;
    }
    try {
      final raw = file.readAsStringSync(encoding: utf8);
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final typed = <String, Object?>{};
        for (final entry in decoded.entries) {
          if (entry.key is String) {
            typed[entry.key as String] = entry.value;
          }
        }
        return StandaloneWindowBounds.tryFromJson(typed);
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  void saveSync(StandaloneWindowBounds bounds) {
    const encoder = JsonEncoder.withIndent('  ');
    writeStringAtomicallySync(file, '${encoder.convert(bounds.toJson())}\n');
  }
}

/// Resolved initial window placement produced by [StandaloneWindowPlacement].
class ResolvedWindowPlacement {
  const ResolvedWindowPlacement({
    required this.bounds,
    required this.maximized,
  });

  final Rect bounds;
  final bool maximized;
}

/// Pure-Dart standalone window placement calculator handling default `960x680`
/// centering, `+28px` cascade offset for concurrent standalone windows, and
/// off-screen monitor clamping.
class StandaloneWindowPlacement {
  const StandaloneWindowPlacement._();

  static const Rect _fallbackWorkArea = Rect.fromLTWH(0, 0, 1440, 900);

  static ResolvedWindowPlacement resolve({
    StandaloneWindowBounds? saved,
    List<Rect> workAreas = const <Rect>[],
    Rect? primaryWorkArea,
    int activeOtherInstances = 0,
    double defaultWidth = kStandaloneDefaultWindowWidth,
    double defaultHeight = kStandaloneDefaultWindowHeight,
    double minWidth = kStandaloneMinWindowWidth,
    double minHeight = kStandaloneMinWindowHeight,
    double cascadeStep = kStandaloneWindowCascadeStep,
  }) {
    final normalizedAreas = workAreas
        .where((area) => area.width > 0 && area.height > 0)
        .toList(growable: false);
    final primary =
        (primaryWorkArea != null &&
            primaryWorkArea.width > 0 &&
            primaryWorkArea.height > 0)
        ? primaryWorkArea
        : (normalizedAreas.isNotEmpty
              ? normalizedAreas.first
              : _fallbackWorkArea);
    final allAreas = normalizedAreas.isNotEmpty
        ? normalizedAreas
        : <Rect>[primary];

    final effectiveOtherCount = math.max(0, activeOtherInstances);
    final cascadeOffset = effectiveOtherCount * cascadeStep;

    final rawW = saved?.width ?? defaultWidth;
    final rawH = saved?.height ?? defaultHeight;

    if (saved != null && saved.x != null && saved.y != null) {
      final candidate = Rect.fromLTWH(
        saved.x! + cascadeOffset,
        saved.y! + cascadeOffset,
        math.max(minWidth, rawW),
        math.max(minHeight, rawH),
      );
      final targetArea = _findContainingVisibleWorkArea(candidate, allAreas);
      if (targetArea != null) {
        final clamped = _clampToWorkArea(
          candidate,
          targetArea,
          minWidth: minWidth,
          minHeight: minHeight,
        );
        return ResolvedWindowPlacement(
          bounds: clamped,
          maximized: saved.maximized && effectiveOtherCount == 0,
        );
      }
    }

    // Center on primary work area (initial launch, no x/y, or saved monitor
    // disconnected / off-screen), then apply cascade offset and clamp safely.
    final clampedW = _clampDimension(rawW, minWidth, primary.width);
    final clampedH = _clampDimension(rawH, minHeight, primary.height);
    final centeredLeft = primary.left + (primary.width - clampedW) / 2.0;
    final centeredTop = primary.top + (primary.height - clampedH) / 2.0;
    final cascaded = Rect.fromLTWH(
      centeredLeft + cascadeOffset,
      centeredTop + cascadeOffset,
      clampedW,
      clampedH,
    );
    final finalBounds = _clampToWorkArea(
      cascaded,
      primary,
      minWidth: minWidth,
      minHeight: minHeight,
    );
    return ResolvedWindowPlacement(
      bounds: finalBounds,
      maximized: (saved?.maximized ?? false) && effectiveOtherCount == 0,
    );
  }

  static double _clampDimension(double value, double minVal, double maxVal) {
    if (maxVal <= 0) {
      return math.max(minVal, value);
    }
    if (maxVal < minVal) {
      return maxVal;
    }
    return value.clamp(minVal, maxVal);
  }

  static Rect? _findContainingVisibleWorkArea(
    Rect candidate,
    List<Rect> workAreas,
  ) {
    Rect? bestArea;
    var bestOverlapArea = 0.0;
    final minOverlapW = math.min(
      kStandaloneMinVisibleOverlapPx,
      candidate.width,
    );
    final minOverlapH = math.min(
      kStandaloneMinVisibleOverlapPx,
      candidate.height,
    );

    for (final area in workAreas) {
      final interLeft = math.max(candidate.left, area.left);
      final interTop = math.max(candidate.top, area.top);
      final interRight = math.min(candidate.right, area.right);
      final interBottom = math.min(candidate.bottom, area.bottom);
      final overlapW = interRight - interLeft;
      final overlapH = interBottom - interTop;
      final titleBarReachable =
          candidate.top >= area.top - 24 && candidate.top <= area.bottom - 44;
      if (overlapW >= minOverlapW &&
          overlapH >= minOverlapH &&
          titleBarReachable) {
        final overlapArea = overlapW * overlapH;
        if (overlapArea > bestOverlapArea) {
          bestOverlapArea = overlapArea;
          bestArea = area;
        }
      }
    }
    return bestArea;
  }

  static Rect _clampToWorkArea(
    Rect rect,
    Rect area, {
    required double minWidth,
    required double minHeight,
  }) {
    final width = _clampDimension(rect.width, minWidth, area.width);
    final height = _clampDimension(rect.height, minHeight, area.height);
    final maxLeft = math.max(area.left, area.right - width);
    final maxTop = math.max(area.top, area.bottom - height);
    final left = rect.left.clamp(area.left, maxLeft);
    final top = rect.top.clamp(area.top, maxTop);
    return Rect.fromLTWH(left, top, width, height);
  }
}

/// Decision returned by the standalone editor when a graceful quit request is
/// observed in `<appRoot>/standalone/runtime/quit-request.json`.
class StandaloneQuitDecision {
  const StandaloneQuitDecision.leaving() : leaving = true, reason = null;

  const StandaloneQuitDecision.refused({this.reason = 'unsaved_changes'})
    : leaving = false;

  final bool leaving;
  final String? reason;
}

typedef StandaloneQuitRequestHandler = Future<StandaloneQuitDecision> Function(
  String requestId,
  String? reason,
);

/// Coordinates standalone process liveness markers and installer graceful-quit
/// handshakes strictly under `<appRoot>/standalone/runtime/`.
///
/// Privacy invariant: NEVER persists any user file path, filename, or content
/// in runtime markers or acknowledgements.
class StandaloneRuntimeCoordinator {
  StandaloneRuntimeCoordinator({
    required this.paths,
    required this.identity,
    int? processId,
    DateTime Function()? nowUtc,
    bool Function(int pid)? isPidAlive,
  }) : processId = processId ?? pid,
       _nowUtc = nowUtc ?? (() => DateTime.now().toUtc()),
       _isPidAlive = isPidAlive ?? defaultIsPidAlive;

  final BlinkPaths paths;
  final String identity;
  final int processId;
  final DateTime Function() _nowUtc;
  final bool Function(int pid) _isPidAlive;

  DateTime? _startedAtUtc;
  bool _ready = false;
  bool _dirty = false;
  bool _cleanedUp = false;
  bool _pollingInFlight = false;
  Timer? _quitPollTimer;
  final Set<String> _handledQuitRequestIds = <String>{};

  File get instanceFile => paths.standaloneInstanceFile(processId);
  File get quitAckFile => paths.standaloneQuitAckFile(processId);
  File get quitRequestFile => paths.standaloneQuitRequestFile;

  /// Counts other live standalone editor instance marker files for `+28px`
  /// window cascading.
  int countOtherActiveInstances() {
    final dir = paths.standaloneInstancesDir;
    if (!dir.existsSync()) {
      return 0;
    }
    var count = 0;
    try {
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File || !entity.path.toLowerCase().endsWith('.json')) {
          continue;
        }
        try {
          final raw = entity.readAsStringSync(encoding: utf8);
          final decoded = jsonDecode(raw);
          if (decoded is! Map) {
            continue;
          }
          final markerPid = decoded['pid'];
          final ready = decoded['ready'];
          if (markerPid is! int || markerPid == processId || ready != true) {
            continue;
          }
          if (_isPidAlive(markerPid)) {
            count++;
          }
        } catch (_) {
          // Ignore partially written or corrupt sibling marker files.
        }
      }
    } catch (_) {
      return 0;
    }
    return count;
  }

  /// Atomically writes `<appRoot>/standalone/runtime/instances/<pid>.json`
  /// marking this standalone process ready (zero raw file path or filename).
  void markReady({required bool dirty}) {
    _startedAtUtc ??= _nowUtc().toUtc();
    _ready = true;
    _dirty = dirty;
    _cleanedUp = false;
    _writeInstanceMarkerSync();
  }

  /// Atomically updates the `dirty` boolean in `instances/<pid>.json`.
  void updateDirty(bool dirty) {
    if (!_ready || _cleanedUp || _dirty == dirty) {
      return;
    }
    _dirty = dirty;
    _writeInstanceMarkerSync();
  }

  void _writeInstanceMarkerSync() {
    final payload = <String, Object?>{
      'pid': processId,
      'identity': identity,
      'startedAt': (_startedAtUtc ?? _nowUtc().toUtc()).toIso8601String(),
      'dirty': _dirty,
      'ready': true,
    };
    const encoder = JsonEncoder.withIndent('  ');
    try {
      writeStringAtomicallySync(instanceFile, '${encoder.convert(payload)}\n');
    } catch (_) {
      // Best-effort runtime marker write; never crashes editor startup.
    }
  }

  /// Starts polling `<appRoot>/standalone/runtime/quit-request.json` every
  /// [interval] (default `300ms`).
  ///
  /// When [onQuitRequest] returns a `leaving` decision, `quit-ack-<pid>.json`
  /// is atomically written and `instances/<pid>.json` is removed BEFORE
  /// [onAfterLeavingAck] is invoked.
  void startQuitPolling({
    Duration interval = const Duration(milliseconds: 300),
    required StandaloneQuitRequestHandler onQuitRequest,
    Future<void> Function()? onAfterLeavingAck,
  }) {
    _quitPollTimer?.cancel();
    _quitPollTimer = Timer.periodic(interval, (_) {
      unawaited(
        pollQuitRequestOnce(
          onQuitRequest: onQuitRequest,
          onAfterLeavingAck: onAfterLeavingAck,
        ),
      );
    });
  }

  /// Performs one check of `<appRoot>/standalone/runtime/quit-request.json`.
  /// Exposed publicly so unit tests can drive handshake checks deterministically.
  Future<void> pollQuitRequestOnce({
    required StandaloneQuitRequestHandler onQuitRequest,
    Future<void> Function()? onAfterLeavingAck,
  }) async {
    if (_cleanedUp || _pollingInFlight) {
      return;
    }
    if (!quitRequestFile.existsSync()) {
      return;
    }
    _pollingInFlight = true;
    try {
      final raw = quitRequestFile.readAsStringSync(encoding: utf8);
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return;
      }
      final rawId = decoded['id'];
      if (rawId is! String || rawId.trim().isEmpty) {
        return;
      }
      final requestId = rawId.trim();
      if (_handledQuitRequestIds.contains(requestId)) {
        return;
      }
      final rawRequestedAt = decoded['requestedAt'];
      if (rawRequestedAt is String && rawRequestedAt.trim().isNotEmpty) {
        final requestedAtUtc = DateTime.tryParse(rawRequestedAt.trim())
            ?.toUtc();
        if (requestedAtUtc != null) {
          final now = _nowUtc().toUtc();
          final startedCutoff = (_startedAtUtc ?? now).subtract(
            const Duration(seconds: 5),
          );
          final ttlCutoff = now.subtract(const Duration(seconds: 60));
          if (requestedAtUtc.isBefore(startedCutoff) ||
              requestedAtUtc.isBefore(ttlCutoff)) {
            _handledQuitRequestIds.add(requestId);
            return;
          }
        }
      }
      _handledQuitRequestIds.add(requestId);
      final rawReason = decoded['reason'];
      final reason = rawReason is String ? rawReason.trim() : null;

      final decision = await onQuitRequest(requestId, reason);
      if (decision.leaving) {
        writeQuitAckSync(requestId: requestId, status: 'leaving');
        cleanupOnExit();
        await onAfterLeavingAck?.call();
      } else {
        writeQuitAckSync(
          requestId: requestId,
          status: 'refused',
          reason: decision.reason ?? 'unsaved_changes',
        );
      }
    } catch (_) {
      // Ignore transient concurrent writes/deletes of quit-request.json.
    } finally {
      _pollingInFlight = false;
    }
  }

  /// Atomically writes `<appRoot>/standalone/runtime/quit-ack-<pid>.json`.
  void writeQuitAckSync({
    required String requestId,
    required String status,
    String? reason,
  }) {
    final payload = <String, Object?>{
      'id': requestId,
      'pid': processId,
      'status': status,
      if (reason != null && reason.isNotEmpty) 'reason': reason,
      'at': _nowUtc().toUtc().toIso8601String(),
    };
    const encoder = JsonEncoder.withIndent('  ');
    try {
      writeStringAtomicallySync(quitAckFile, '${encoder.convert(payload)}\n');
    } catch (_) {
      // Best-effort ack write.
    }
  }

  /// Stops quit polling and removes `instances/<pid>.json`.
  void cleanupOnExit() {
    _cleanedUp = true;
    _quitPollTimer?.cancel();
    _quitPollTimer = null;
    try {
      if (instanceFile.existsSync()) {
        instanceFile.deleteSync();
      }
    } catch (_) {
      // Best-effort cleanup on shutdown.
    }
  }

  /// Checks whether OS process [targetPid] is still running.
  static bool defaultIsPidAlive(int targetPid) {
    if (targetPid <= 0) {
      return false;
    }
    if (targetPid == pid) {
      return true;
    }
    if (!Platform.isWindows) {
      return true;
    }
    const int stillActive = 259;
    final opened = win32.OpenProcess(
      win32.PROCESS_QUERY_LIMITED_INFORMATION,
      false,
      targetPid,
    );
    final handle = opened.value;
    if (handle == nullptr) {
      return false;
    }
    final exitCodePtr = calloc<Uint32>();
    try {
      final queried = win32.GetExitCodeProcess(handle, exitCodePtr);
      if (!queried.value) {
        return false;
      }
      return exitCodePtr.value == stillActive;
    } finally {
      calloc.free(exitCodePtr);
      win32.CloseHandle(handle);
    }
  }
}
