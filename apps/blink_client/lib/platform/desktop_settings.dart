import 'dart:convert';
import 'dart:io';

import 'package:blink_core/blink_core.dart'
    show
        AttachmentPlacement,
        FileVaultFolderSettings,
        FileVaultLayout,
        MarkdownLinkStyle,
        isSafeFileName;

import 'package:blink_client/platform/atomic_io.dart';

/// User-configurable appearance surface preference (`null` = follow system).
enum DesktopSurfacePreference {
  day('day', '日间清朗'),
  sepia('sepia', '暖纸伴读'),
  dark('dark', '夜间低眩光');

  const DesktopSurfacePreference(this.wireValue, this.label);

  final String wireValue;
  final String label;

  static DesktopSurfacePreference? tryParse(Object? value) {
    if (value is! String) {
      return null;
    }
    for (final item in DesktopSurfacePreference.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return null;
  }
}

/// User-configurable behavior when the main window close button is clicked.
enum CloseButtonBehavior {
  hideToTray('hide_to_tray', '隐藏到托盘'),
  exitApp('exit_app', '直接退出');

  const CloseButtonBehavior(this.wireValue, this.label);

  final String wireValue;
  final String label;

  static CloseButtonBehavior? tryParse(Object? value) {
    if (value is! String) {
      return null;
    }
    for (final item in CloseButtonBehavior.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return null;
  }
}

/// Preferred editing mode for long-form Markdown notes.
enum NoteEditorMode {
  wysiwyg('wysiwyg', '所见即所得'),
  source('source', '源代码');

  const NoteEditorMode(this.wireValue, this.label);

  final String wireValue;
  final String label;

  static NoteEditorMode? tryParse(Object? value) {
    if (value is! String) {
      return null;
    }
    for (final item in NoteEditorMode.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return null;
  }
}

/// A registered portable vault entry stored in `<settingsDir>/desktop.json`.
///
/// Only non-secret registry metadata (path, display name, cached `vault_id`)
/// lives here (`INV-08`).
class RegisteredVaultEntry {
  const RegisteredVaultEntry({
    required this.id,
    required this.path,
    required this.displayName,
    this.vaultId,
    required this.createdAtUtc,
  });

  /// Stable local registry entry identifier.
  final String id;

  /// Filesystem path to the portable vault root directory.
  final String path;

  /// User-facing display name shown in vault switchers and global tasks.
  final String displayName;

  /// Cached `vault_id` last observed from the folder's `vault.json`, if known.
  final String? vaultId;

  /// UTC timestamp when this entry was registered.
  final DateTime createdAtUtc;

  RegisteredVaultEntry copyWith({
    String? id,
    String? path,
    String? displayName,
    String? vaultId,
    bool clearVaultId = false,
    DateTime? createdAtUtc,
  }) {
    return RegisteredVaultEntry(
      id: id ?? this.id,
      path: path ?? this.path,
      displayName: displayName ?? this.displayName,
      vaultId: clearVaultId ? null : (vaultId ?? this.vaultId),
      createdAtUtc: createdAtUtc ?? this.createdAtUtc,
    );
  }

  Map<String, Object?> toJson() {
    final trimmedVaultId = vaultId?.trim();
    return <String, Object?>{
      'id': id.trim(),
      'path': path.trim(),
      'displayName': displayName.trim(),
      if (trimmedVaultId != null && trimmedVaultId.isNotEmpty)
        'vaultId': trimmedVaultId,
      'createdAtUtc': createdAtUtc.toUtc().toIso8601String(),
    };
  }

  /// Parses [raw] strictly; returns `null` if any required field is missing or
  /// malformed so callers can preserve corrupt `desktop.json` (`INV-07`).
  static RegisteredVaultEntry? tryFromJson(Object? raw) {
    if (raw is! Map) {
      return null;
    }
    final rawId = raw['id'];
    final rawPath = raw['path'];
    final rawDisplayName = raw['displayName'];
    final rawCreatedAt = raw['createdAtUtc'];
    if (rawId is! String ||
        rawPath is! String ||
        rawDisplayName is! String ||
        rawCreatedAt is! String) {
      return null;
    }
    final id = rawId.trim();
    final path = rawPath.trim();
    final displayName = rawDisplayName.trim();
    final createdAt = DateTime.tryParse(rawCreatedAt)?.toUtc();
    if (id.isEmpty ||
        path.isEmpty ||
        displayName.isEmpty ||
        createdAt == null) {
      return null;
    }
    String? vaultId;
    if (raw.containsKey('vaultId') && raw['vaultId'] != null) {
      final rawVaultId = raw['vaultId'];
      if (rawVaultId is! String) {
        return null;
      }
      final trimmed = rawVaultId.trim();
      vaultId = trimmed.isEmpty ? null : trimmed;
    }
    return RegisteredVaultEntry(
      id: id,
      path: path,
      displayName: displayName,
      vaultId: vaultId,
      createdAtUtc: createdAt,
    );
  }

  /// Parses [json] or throws [FormatException] when malformed.
  factory RegisteredVaultEntry.fromJson(Map<String, Object?> json) {
    final parsed = tryFromJson(json);
    if (parsed == null) {
      throw const FormatException('Invalid RegisteredVaultEntry JSON payload.');
    }
    return parsed;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is RegisteredVaultEntry &&
        other.id == id &&
        other.path == path &&
        other.displayName == displayName &&
        other.vaultId == vaultId &&
        other.createdAtUtc.toUtc() == createdAtUtc.toUtc();
  }

  @override
  int get hashCode =>
      Object.hash(id, path, displayName, vaultId, createdAtUtc.toUtc());
}

/// Persisted desktop shell settings stored at `<dataRoot>/settings/desktop.json`.
class DesktopSettings {
  const DesktopSettings({
    this.closeButtonBehavior = CloseButtonBehavior.hideToTray,
    this.windowWidth,
    this.windowHeight,
    this.windowMaximized,
    this.surfaceMode,
    this.customVaultPath,
    this.registeredVaults = const <RegisteredVaultEntry>[],
    this.activeVaultId,
    this.defaultVaultId,
    this.defaultNoteEditorMode = NoteEditorMode.wysiwyg,
    this.blinksFolder = '小记',
    this.defaultNotesFolder = '笔记',
    this.attachmentsFolder = '附件',
    this.attachmentPlacement = AttachmentPlacement.vaultByMonth,
    this.attachmentLinkStyle = MarkdownLinkStyle.wikilink,
    this.showHiddenFiles = false,
    this.showFolderNotesInTree = false,
  });

  final CloseButtonBehavior closeButtonBehavior;
  final double? windowWidth;
  final double? windowHeight;
  final bool? windowMaximized;

  /// Optional theme surface override (`null` follows OS light/dark system theme).
  final DesktopSurfacePreference? surfaceMode;

  /// Optional custom `<BLINK_VAULT_DIR>` path (`null` uses the channel's
  /// default portable vault directory under Documents or the active sandbox).
  final String? customVaultPath;

  /// User-registered data folders (portable vaults) available for quick
  /// switching and cross-vault global tasks (`INV-08`: metadata only).
  final List<RegisteredVaultEntry> registeredVaults;

  /// Registry entry ID (`RegisteredVaultEntry.id`) currently selected active.
  final String? activeVaultId;

  /// Registry entry ID (`RegisteredVaultEntry.id`) marked as default vault.
  final String? defaultVaultId;

  /// Finds a registered vault entry by its local registry [id], or `null`.
  RegisteredVaultEntry? findRegisteredVaultById(String? id) {
    final target = id?.trim();
    if (target == null || target.isEmpty) {
      return null;
    }
    for (final entry in registeredVaults) {
      if (entry.id == target) {
        return entry;
      }
    }
    return null;
  }

  /// Currently active registered vault entry, if [activeVaultId] resolves.
  RegisteredVaultEntry? get activeRegisteredVault =>
      findRegisteredVaultById(activeVaultId);

  /// Default registered vault entry, if [defaultVaultId] resolves.
  RegisteredVaultEntry? get defaultRegisteredVault =>
      findRegisteredVaultById(defaultVaultId);

  /// Preferred default editor mode for long-form notes (`wysiwyg` or `source`).
  final NoteEditorMode defaultNoteEditorMode;

  /// Format 2 folder convention for Quick Memos (`小记`).
  final String blinksFolder;

  /// Format 2 default folder for newly created Notes (`笔记`).
  final String defaultNotesFolder;

  /// Format 2 root folder for attachments when using [AttachmentPlacement.vaultByMonth].
  final String attachmentsFolder;

  /// Where pasted or dropped note attachments are stored (`docs/ui.md` §4.5).
  final AttachmentPlacement attachmentPlacement;

  /// Link syntax used when embedding attachments (`wikilink` or `standard_markdown`).
  final MarkdownLinkStyle attachmentLinkStyle;

  /// Whether dot-prefixed hidden files and folders are shown in the File Explorer.
  final bool showHiddenFiles;

  /// Whether same-name folder notes (`X/X.md`) are also listed as child items
  /// inside their folder in the File Explorer tree (default `false`: hidden
  /// from child items and opened via clicking the folder name).
  final bool showFolderNotesInTree;

  /// Converts persisted folder preferences into [FileVaultFolderSettings].
  FileVaultFolderSettings get fileVaultFolders => FileVaultFolderSettings(
    blinksDir: blinksFolder,
    notesDir: defaultNotesFolder,
    attachmentsDir: attachmentsFolder,
    attachmentPlacement: attachmentPlacement,
    attachmentLinkStyle: attachmentLinkStyle,
  );

  /// Validates a user-configured vault-relative folder path for "文件与文件夹".
  ///
  /// Rejects empty paths, `.`/`..` traversal segments, `.blink` internal tree,
  /// root `vault.json`, `.blink-private`, `.blink-tmp`, and any OS-unsafe
  /// segment (`INV-06`, `INV-12`).
  static ({String? normalized, String? error}) validateVaultFolderPath(
    String raw, {
    String fieldLabel = '文件夹路径',
  }) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return (normalized: null, error: '$fieldLabel不能为空。');
    }
    final slashNormalized = trimmed.replaceAll(r'\', '/');
    if (slashNormalized.startsWith('/') ||
        RegExp(r'^[A-Za-z]:').hasMatch(slashNormalized)) {
      return (normalized: null, error: '$fieldLabel必须使用数据文件夹内的相对路径。');
    }
    final stripped = slashNormalized.replaceAll(RegExp(r'/+$'), '');
    if (stripped.isEmpty) {
      return (normalized: null, error: '$fieldLabel不能为空。');
    }
    final segments = stripped.split('/');
    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (seg.isEmpty) {
        return (normalized: null, error: '$fieldLabel不能包含空路径段（如连续斜杠）。');
      }
      if (seg == '.' || seg == '..') {
        return (normalized: null, error: '$fieldLabel不能包含“.”或“..”路径穿越段。');
      }
      if (FileVaultLayout.isBlinkTempName(seg) ||
          seg == FileVaultLayout.privateFolderMarker) {
        return (normalized: null, error: '$fieldLabel不能使用系统保留名称“$seg”。');
      }
      if (!isSafeFileName(seg)) {
        return (normalized: null, error: '$fieldLabel包含不安全或系统保留的名称“$seg”。');
      }
    }
    final first = segments.first;
    if (first.toLowerCase() == FileVaultLayout.internalDirName ||
        first.toLowerCase() == FileVaultLayout.vaultJsonFileName ||
        FileVaultLayout.isReservedRootEntry(stripped)) {
      return (
        normalized: null,
        error: '$fieldLabel不能指向系统保留目录或文件（如 .blink 或 vault.json）。',
      );
    }
    return (normalized: stripped, error: null);
  }

  DesktopSettings copyWith({
    CloseButtonBehavior? closeButtonBehavior,
    double? windowWidth,
    double? windowHeight,
    bool? windowMaximized,
    DesktopSurfacePreference? surfaceMode,
    bool clearSurfaceMode = false,
    String? customVaultPath,
    bool clearCustomVaultPath = false,
    List<RegisteredVaultEntry>? registeredVaults,
    String? activeVaultId,
    bool clearActiveVaultId = false,
    String? defaultVaultId,
    bool clearDefaultVaultId = false,
    NoteEditorMode? defaultNoteEditorMode,
    String? blinksFolder,
    String? defaultNotesFolder,
    String? attachmentsFolder,
    AttachmentPlacement? attachmentPlacement,
    MarkdownLinkStyle? attachmentLinkStyle,
    bool? showHiddenFiles,
    bool? showFolderNotesInTree,
  }) {
    return DesktopSettings(
      closeButtonBehavior: closeButtonBehavior ?? this.closeButtonBehavior,
      windowWidth: windowWidth ?? this.windowWidth,
      windowHeight: windowHeight ?? this.windowHeight,
      windowMaximized: windowMaximized ?? this.windowMaximized,
      surfaceMode: clearSurfaceMode ? null : (surfaceMode ?? this.surfaceMode),
      customVaultPath: clearCustomVaultPath
          ? null
          : (customVaultPath ?? this.customVaultPath),
      registeredVaults: registeredVaults != null
          ? List<RegisteredVaultEntry>.unmodifiable(registeredVaults)
          : this.registeredVaults,
      activeVaultId: clearActiveVaultId
          ? null
          : (activeVaultId ?? this.activeVaultId),
      defaultVaultId: clearDefaultVaultId
          ? null
          : (defaultVaultId ?? this.defaultVaultId),
      defaultNoteEditorMode:
          defaultNoteEditorMode ?? this.defaultNoteEditorMode,
      blinksFolder: blinksFolder ?? this.blinksFolder,
      defaultNotesFolder: defaultNotesFolder ?? this.defaultNotesFolder,
      attachmentsFolder: attachmentsFolder ?? this.attachmentsFolder,
      attachmentPlacement: attachmentPlacement ?? this.attachmentPlacement,
      attachmentLinkStyle: attachmentLinkStyle ?? this.attachmentLinkStyle,
      showHiddenFiles: showHiddenFiles ?? this.showHiddenFiles,
      showFolderNotesInTree:
          showFolderNotesInTree ?? this.showFolderNotesInTree,
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'closeButtonBehavior': closeButtonBehavior.wireValue,
      if (windowWidth != null) 'windowWidth': windowWidth,
      if (windowHeight != null) 'windowHeight': windowHeight,
      if (windowMaximized != null) 'windowMaximized': windowMaximized,
      if (surfaceMode != null) 'surfaceMode': surfaceMode!.wireValue,
      if (customVaultPath != null && customVaultPath!.trim().isNotEmpty)
        'customVaultPath': customVaultPath!.trim(),
      if (registeredVaults.isNotEmpty)
        'registeredVaults': registeredVaults
            .map((entry) => entry.toJson())
            .toList(growable: false),
      if (activeVaultId != null && activeVaultId!.trim().isNotEmpty)
        'activeVaultId': activeVaultId!.trim(),
      if (defaultVaultId != null && defaultVaultId!.trim().isNotEmpty)
        'defaultVaultId': defaultVaultId!.trim(),
      'defaultNoteEditorMode': defaultNoteEditorMode.wireValue,
      'blinksFolder': blinksFolder,
      'defaultNotesFolder': defaultNotesFolder,
      'attachmentsFolder': attachmentsFolder,
      'attachmentPlacement': attachmentPlacement.wireValue,
      'attachmentLinkStyle': attachmentLinkStyle.wireValue,
      'showHiddenFiles': showHiddenFiles,
      'showFolderNotesInTree': showFolderNotesInTree,
    };
  }

  static AttachmentPlacement? _parseAttachmentPlacement(Object? value) {
    if (value is! String) {
      return null;
    }
    for (final item in AttachmentPlacement.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return null;
  }

  static MarkdownLinkStyle? _parseMarkdownLinkStyle(Object? value) {
    if (value is! String) {
      return null;
    }
    for (final item in MarkdownLinkStyle.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return null;
  }

  /// Parses [json] strictly; returns null if any known field has an invalid
  /// type or unsupported enum value so callers can preserve the corrupt file.
  static DesktopSettings? tryFromJson(Map<String, Object?> json) {
    CloseButtonBehavior behavior = CloseButtonBehavior.hideToTray;
    if (json.containsKey('closeButtonBehavior')) {
      final parsed = CloseButtonBehavior.tryParse(json['closeButtonBehavior']);
      if (parsed == null) {
        return null;
      }
      behavior = parsed;
    }

    double? width;
    if (json.containsKey('windowWidth') && json['windowWidth'] != null) {
      final raw = json['windowWidth'];
      if (raw is! num || !raw.isFinite || raw <= 0) {
        return null;
      }
      width = raw.toDouble();
    }

    double? height;
    if (json.containsKey('windowHeight') && json['windowHeight'] != null) {
      final raw = json['windowHeight'];
      if (raw is! num || !raw.isFinite || raw <= 0) {
        return null;
      }
      height = raw.toDouble();
    }

    bool? maximized;
    if (json.containsKey('windowMaximized') &&
        json['windowMaximized'] != null) {
      final raw = json['windowMaximized'];
      if (raw is! bool) {
        return null;
      }
      maximized = raw;
    }

    DesktopSurfacePreference? surfaceMode;
    if (json.containsKey('surfaceMode') && json['surfaceMode'] != null) {
      final parsed = DesktopSurfacePreference.tryParse(json['surfaceMode']);
      if (parsed == null) {
        return null;
      }
      surfaceMode = parsed;
    }

    String? customVaultPath;
    if (json.containsKey('customVaultPath') &&
        json['customVaultPath'] != null) {
      final raw = json['customVaultPath'];
      if (raw is! String) {
        return null;
      }
      final trimmed = raw.trim();
      customVaultPath = trimmed.isEmpty ? null : trimmed;
    }

    var registeredVaults = const <RegisteredVaultEntry>[];
    if (json.containsKey('registeredVaults') &&
        json['registeredVaults'] != null) {
      final rawList = json['registeredVaults'];
      if (rawList is! List) {
        return null;
      }
      final parsed = <RegisteredVaultEntry>[];
      final seenIds = <String>{};
      for (final item in rawList) {
        final entry = RegisteredVaultEntry.tryFromJson(item);
        if (entry == null || !seenIds.add(entry.id)) {
          return null;
        }
        parsed.add(entry);
      }
      registeredVaults = List<RegisteredVaultEntry>.unmodifiable(parsed);
    }

    String? activeVaultId;
    if (json.containsKey('activeVaultId') && json['activeVaultId'] != null) {
      final raw = json['activeVaultId'];
      if (raw is! String) {
        return null;
      }
      final trimmed = raw.trim();
      activeVaultId = trimmed.isEmpty ? null : trimmed;
    }

    String? defaultVaultId;
    if (json.containsKey('defaultVaultId') && json['defaultVaultId'] != null) {
      final raw = json['defaultVaultId'];
      if (raw is! String) {
        return null;
      }
      final trimmed = raw.trim();
      defaultVaultId = trimmed.isEmpty ? null : trimmed;
    }

    NoteEditorMode defaultNoteEditorMode = NoteEditorMode.wysiwyg;
    if (json.containsKey('defaultNoteEditorMode') &&
        json['defaultNoteEditorMode'] != null) {
      final parsed = NoteEditorMode.tryParse(json['defaultNoteEditorMode']);
      if (parsed == null) {
        return null;
      }
      defaultNoteEditorMode = parsed;
    }

    var blinksFolder = '小记';
    if (json.containsKey('blinksFolder') && json['blinksFolder'] != null) {
      final raw = json['blinksFolder'];
      if (raw is! String) {
        return null;
      }
      final checked = validateVaultFolderPath(raw);
      if (checked.normalized != null) {
        blinksFolder = checked.normalized!;
      }
    }

    var defaultNotesFolder = '笔记';
    if (json.containsKey('defaultNotesFolder') &&
        json['defaultNotesFolder'] != null) {
      final raw = json['defaultNotesFolder'];
      if (raw is! String) {
        return null;
      }
      final checked = validateVaultFolderPath(raw);
      if (checked.normalized != null) {
        defaultNotesFolder = checked.normalized!;
      }
    }

    var attachmentsFolder = '附件';
    if (json.containsKey('attachmentsFolder') &&
        json['attachmentsFolder'] != null) {
      final raw = json['attachmentsFolder'];
      if (raw is! String) {
        return null;
      }
      final checked = validateVaultFolderPath(raw);
      if (checked.normalized != null) {
        attachmentsFolder = checked.normalized!;
      }
    }

    var attachmentPlacement = AttachmentPlacement.vaultByMonth;
    if (json.containsKey('attachmentPlacement') &&
        json['attachmentPlacement'] != null) {
      final parsed = _parseAttachmentPlacement(json['attachmentPlacement']);
      if (parsed == null) {
        return null;
      }
      attachmentPlacement = parsed;
    }

    var attachmentLinkStyle = MarkdownLinkStyle.wikilink;
    if (json.containsKey('attachmentLinkStyle') &&
        json['attachmentLinkStyle'] != null) {
      final parsed = _parseMarkdownLinkStyle(json['attachmentLinkStyle']);
      if (parsed == null) {
        return null;
      }
      attachmentLinkStyle = parsed;
    }

    var showHiddenFiles = false;
    if (json.containsKey('showHiddenFiles') &&
        json['showHiddenFiles'] != null) {
      final raw = json['showHiddenFiles'];
      if (raw is! bool) {
        return null;
      }
      showHiddenFiles = raw;
    }

    var showFolderNotesInTree = false;
    if (json.containsKey('showFolderNotesInTree') &&
        json['showFolderNotesInTree'] != null) {
      final raw = json['showFolderNotesInTree'];
      if (raw is! bool) {
        return null;
      }
      showFolderNotesInTree = raw;
    }

    return DesktopSettings(
      closeButtonBehavior: behavior,
      windowWidth: width,
      windowHeight: height,
      windowMaximized: maximized,
      surfaceMode: surfaceMode,
      customVaultPath: customVaultPath,
      registeredVaults: registeredVaults,
      activeVaultId: activeVaultId,
      defaultVaultId: defaultVaultId,
      defaultNoteEditorMode: defaultNoteEditorMode,
      blinksFolder: blinksFolder,
      defaultNotesFolder: defaultNotesFolder,
      attachmentsFolder: attachmentsFolder,
      attachmentPlacement: attachmentPlacement,
      attachmentLinkStyle: attachmentLinkStyle,
      showHiddenFiles: showHiddenFiles,
      showFolderNotesInTree: showFolderNotesInTree,
    );
  }

  static bool _vaultListsEqual(
    List<RegisteredVaultEntry> a,
    List<RegisteredVaultEntry> b,
  ) {
    if (identical(a, b)) {
      return true;
    }
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is DesktopSettings &&
        other.closeButtonBehavior == closeButtonBehavior &&
        other.windowWidth == windowWidth &&
        other.windowHeight == windowHeight &&
        other.windowMaximized == windowMaximized &&
        other.surfaceMode == surfaceMode &&
        other.customVaultPath == customVaultPath &&
        _vaultListsEqual(other.registeredVaults, registeredVaults) &&
        other.activeVaultId == activeVaultId &&
        other.defaultVaultId == defaultVaultId &&
        other.defaultNoteEditorMode == defaultNoteEditorMode &&
        other.blinksFolder == blinksFolder &&
        other.defaultNotesFolder == defaultNotesFolder &&
        other.attachmentsFolder == attachmentsFolder &&
        other.attachmentPlacement == attachmentPlacement &&
        other.attachmentLinkStyle == attachmentLinkStyle &&
        other.showHiddenFiles == showHiddenFiles &&
        other.showFolderNotesInTree == showFolderNotesInTree;
  }

  @override
  int get hashCode => Object.hash(
    closeButtonBehavior,
    windowWidth,
    windowHeight,
    windowMaximized,
    surfaceMode,
    customVaultPath,
    Object.hashAll(registeredVaults),
    activeVaultId,
    defaultVaultId,
    defaultNoteEditorMode,
    blinksFolder,
    defaultNotesFolder,
    attachmentsFolder,
    attachmentPlacement,
    attachmentLinkStyle,
    showHiddenFiles,
    showFolderNotesInTree,
  );
}

/// Outcome of loading [DesktopSettings] from disk.
class DesktopSettingsLoadResult {
  const DesktopSettingsLoadResult({
    required this.settings,
    required this.recoveredFromCorrupt,
    this.preservedCorruptFile,
  });

  final DesktopSettings settings;
  final bool recoveredFromCorrupt;
  final File? preservedCorruptFile;
}

/// Atomic persistence store for `<dataRoot>/settings/desktop.json`.
class DesktopSettingsStore {
  DesktopSettingsStore({required this.file, DateTime Function()? nowUtc})
    : _nowUtc = nowUtc ?? (() => DateTime.now().toUtc());

  final File file;
  final DateTime Function() _nowUtc;

  DesktopSettingsLoadResult loadSync() {
    final jsonResult = readJsonObjectOrDefaultSync(file, nowUtc: _nowUtc);
    if (jsonResult.wasCorrupt) {
      return DesktopSettingsLoadResult(
        settings: const DesktopSettings(),
        recoveredFromCorrupt: true,
        preservedCorruptFile: jsonResult.preservedCorruptFile,
      );
    }
    if (!jsonResult.exists) {
      return const DesktopSettingsLoadResult(
        settings: DesktopSettings(),
        recoveredFromCorrupt: false,
      );
    }

    final parsed = DesktopSettings.tryFromJson(jsonResult.data);
    if (parsed == null) {
      final preserved = file.existsSync()
          ? preserveCorruptFileSync(file, nowUtc: _nowUtc)
          : null;
      return DesktopSettingsLoadResult(
        settings: const DesktopSettings(),
        recoveredFromCorrupt: true,
        preservedCorruptFile: preserved,
      );
    }

    return DesktopSettingsLoadResult(
      settings: parsed,
      recoveredFromCorrupt: false,
    );
  }

  void saveSync(DesktopSettings settings) {
    const encoder = JsonEncoder.withIndent('  ');
    final payload = '${encoder.convert(settings.toJson())}\n';
    writeStringAtomicallySync(file, payload);
  }
}
