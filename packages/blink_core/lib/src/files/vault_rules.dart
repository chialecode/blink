import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';

import '../errors/blink_error.dart';
import '../utils/atomic_io.dart';
import '../utils/uuid_v7.dart';
import 'file_vault_layout.dart';
import 'file_vault_models.dart';
import 'path_rules.dart' as rules;

/// Current schema version of `<BLINK_VAULT_DIR>/.blink-rules.json`.
const int vaultRulesSchemaVersion = 1;

/// Default maximum single-file size eligible for sync and eager scan hashing
/// (100 MiB). Files above this threshold stay intact on disk and are honestly
/// reported as skipped for sync (`INV-01`, `INV-11`). Setting `0` disables the
/// size limit.
const int defaultSyncMaxFileSizeBytes = 100 * 1024 * 1024;

/// Layer 1 complete-ignore rule kind (`docs/design/file-vault.md`).
enum VaultIgnoreRuleKind {
  /// Vault-relative path or folder prefix (e.g. `scripts`, `assets/raw`).
  pathPrefix('path_prefix'),

  /// Wildcard / glob pattern (e.g. `*.log`, `build/**`, `assets/**/*.psd`).
  glob('glob'),

  /// File extension without wildcard (e.g. `iso`, `zip`, `tar.gz`).
  extension('extension');

  const VaultIgnoreRuleKind(this.wireValue);

  final String wireValue;

  static VaultIgnoreRuleKind? tryParse(String? raw) {
    for (final value in VaultIgnoreRuleKind.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// Layer 2 workspace meta-doc / AI-rule matcher kind.
enum WorkspaceMetaDocRuleKind {
  /// Matches a file basename anywhere in the vault (e.g. `AGENTS.md`).
  fileName('file_name'),

  /// Matches an exact vault-relative file path (e.g. `docs/AI_RULES.md`).
  exactPath('exact_path'),

  /// Matches all files under a vault-relative folder prefix (e.g. `ai-rules`).
  folderPrefix('folder_prefix');

  const WorkspaceMetaDocRuleKind(this.wireValue);

  final String wireValue;

  static WorkspaceMetaDocRuleKind? tryParse(String? raw) {
    for (final value in WorkspaceMetaDocRuleKind.values) {
      if (value.wireValue == raw) {
        return value;
      }
    }
    return null;
  }
}

/// One Layer 1 complete-ignore rule.
///
/// Matching paths are excluded from the file tree, scanner, hashing, FTS5
/// index, and file-level sync while NEVER being deleted or moved on disk
/// (`INV-01`).
@immutable
final class VaultIgnoreRule {
  const VaultIgnoreRule({
    required this.id,
    required this.kind,
    required this.pattern,
    this.enabled = true,
    this.note = '',
  });

  factory VaultIgnoreRule.create({
    required VaultIgnoreRuleKind kind,
    required String pattern,
    bool enabled = true,
    String note = '',
    String? id,
  }) => VaultIgnoreRule(
    id: id ?? generateUuidV7(),
    kind: kind,
    pattern: normalizePattern(kind, pattern),
    enabled: enabled,
    note: note.trim(),
  );

  final String id;
  final VaultIgnoreRuleKind kind;
  final String pattern;
  final bool enabled;
  final String note;

  /// Normalizes a user-entered pattern into canonical vault-relative NFC form.
  /// Throws [FormatException] when empty or unsafe.
  static String normalizePattern(VaultIgnoreRuleKind kind, String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('忽略规则不能为空');
    }
    _assertNoControlChars(trimmed, '忽略规则');
    switch (kind) {
      case VaultIgnoreRuleKind.extension:
        final stripped = trimmed.startsWith('.')
            ? trimmed.substring(1)
            : trimmed;
        final nfc = rules.toNfc(stripped);
        if (nfc.isEmpty ||
            nfc.startsWith('.') ||
            nfc.endsWith('.') ||
            nfc.contains('..') ||
            nfc.contains('/') ||
            nfc.contains(r'\') ||
            nfc.contains('*') ||
            nfc.contains('?') ||
            RegExp(r'\s').hasMatch(nfc)) {
          throw FormatException('无效的扩展名规则: $raw');
        }
        return rules.canonicalKey(nfc);
      case VaultIgnoreRuleKind.pathPrefix:
        final normalized = _normalizeVaultRelPath(
          trimmed,
          fieldName: '忽略路径',
          allowTrailingSlash: true,
        );
        final key = rules.canonicalKey(normalized);
        if (key == FileVaultLayout.rulesFileName ||
            key == FileVaultLayout.privateFolderMarker ||
            key.endsWith('/${FileVaultLayout.privateFolderMarker}') ||
            key == FileVaultLayout.vaultJsonFileName ||
            key == FileVaultLayout.internalDirName ||
            key.startsWith('${FileVaultLayout.internalDirName}/')) {
          throw FormatException('不能忽略受保护的 BLINK 系统路径: $raw');
        }
        return normalized;
      case VaultIgnoreRuleKind.glob:
        return _normalizeGlobPattern(trimmed);
    }
  }

  VaultIgnoreRule copyWith({
    String? id,
    VaultIgnoreRuleKind? kind,
    String? pattern,
    bool? enabled,
    String? note,
  }) => VaultIgnoreRule(
    id: id ?? this.id,
    kind: kind ?? this.kind,
    pattern: pattern ?? this.pattern,
    enabled: enabled ?? this.enabled,
    note: note ?? this.note,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'kind': kind.wireValue,
    'pattern': pattern,
    'enabled': enabled,
    if (note.isNotEmpty) 'note': note,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VaultIgnoreRule &&
          id == other.id &&
          kind == other.kind &&
          pattern == other.pattern &&
          enabled == other.enabled &&
          note == other.note;

  @override
  int get hashCode => Object.hash(id, kind, pattern, enabled, note);
}

/// One Layer 2 workspace meta-doc / AI-rule entry.
///
/// Matching files stay in place on disk for external AI tools, are hidden from
/// Notes mode and Tasks extraction, and are excluded by default from regular
/// FTS search and wikilink short-name collision competition.
@immutable
final class WorkspaceMetaDocRule {
  const WorkspaceMetaDocRule({
    required this.id,
    required this.kind,
    required this.pattern,
    this.enabled = true,
    this.builtIn = false,
    this.label = '',
  });

  factory WorkspaceMetaDocRule.create({
    required WorkspaceMetaDocRuleKind kind,
    required String pattern,
    bool enabled = true,
    bool builtIn = false,
    String label = '',
    String? id,
  }) => WorkspaceMetaDocRule(
    id: id ?? generateUuidV7(),
    kind: kind,
    pattern: normalizePattern(kind, pattern),
    enabled: enabled,
    builtIn: builtIn,
    label: label.trim(),
  );

  final String id;
  final WorkspaceMetaDocRuleKind kind;
  final String pattern;
  final bool enabled;
  final bool builtIn;
  final String label;

  static String normalizePattern(WorkspaceMetaDocRuleKind kind, String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('工作区元文档规则不能为空');
    }
    _assertNoControlChars(trimmed, '工作区元文档规则');
    switch (kind) {
      case WorkspaceMetaDocRuleKind.fileName:
        if (trimmed.contains('/') || trimmed.contains(r'\')) {
          throw FormatException('文件名规则不能包含路径分隔符: $raw');
        }
        if (trimmed == '.' || trimmed == '..') {
          throw FormatException('无效的文件名规则: $raw');
        }
        return rules.toNfc(trimmed);
      case WorkspaceMetaDocRuleKind.exactPath:
        return _normalizeVaultRelPath(
          trimmed,
          fieldName: '元文档路径',
          allowTrailingSlash: false,
        );
      case WorkspaceMetaDocRuleKind.folderPrefix:
        return _normalizeVaultRelPath(
          trimmed,
          fieldName: '规则目录路径',
          allowTrailingSlash: true,
        );
    }
  }

  WorkspaceMetaDocRule copyWith({
    String? id,
    WorkspaceMetaDocRuleKind? kind,
    String? pattern,
    bool? enabled,
    bool? builtIn,
    String? label,
  }) => WorkspaceMetaDocRule(
    id: id ?? this.id,
    kind: kind ?? this.kind,
    pattern: pattern ?? this.pattern,
    enabled: enabled ?? this.enabled,
    builtIn: builtIn ?? this.builtIn,
    label: label ?? this.label,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'kind': kind.wireValue,
    'pattern': pattern,
    'enabled': enabled,
    if (builtIn) 'built_in': true,
    if (label.isNotEmpty) 'label': label,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WorkspaceMetaDocRule &&
          id == other.id &&
          kind == other.kind &&
          pattern == other.pattern &&
          enabled == other.enabled &&
          builtIn == other.builtIn &&
          label == other.label;

  @override
  int get hashCode => Object.hash(id, kind, pattern, enabled, builtIn, label);
}

/// One Layer 2 per-directory scope configuration (e.g. archive folders or
/// script-generated asset directories).
@immutable
final class VaultDirectoryScopeRule {
  const VaultDirectoryScopeRule({
    required this.id,
    required this.folderPath,
    this.enabled = true,
    this.excludeFromTasks = false,
    this.excludeFromDefaultSearchAndLinks = false,
    this.readOnlyNotice = false,
    this.readOnlyHint = '',
  });

  factory VaultDirectoryScopeRule.create({
    required String folderPath,
    bool enabled = true,
    bool excludeFromTasks = false,
    bool excludeFromDefaultSearchAndLinks = false,
    bool readOnlyNotice = false,
    String readOnlyHint = '',
    String? id,
  }) => VaultDirectoryScopeRule(
    id: id ?? generateUuidV7(),
    folderPath: normalizeFolderPath(folderPath),
    enabled: enabled,
    excludeFromTasks: excludeFromTasks,
    excludeFromDefaultSearchAndLinks: excludeFromDefaultSearchAndLinks,
    readOnlyNotice: readOnlyNotice,
    readOnlyHint: readOnlyHint.trim(),
  );

  final String id;
  final String folderPath;
  final bool enabled;

  /// Excludes files in this directory from Tasks aggregation.
  final bool excludeFromTasks;

  /// Excludes files in this directory by default from regular FTS search,
  /// wikilink autocomplete, and wikilink short-name collision competition.
  final bool excludeFromDefaultSearchAndLinks;

  /// Shows a non-blocking read-only warning banner when opening a file in
  /// this directory (reminding that it may be script-generated, without
  /// locking out edits).
  final bool readOnlyNotice;

  /// Optional custom message shown inside the non-blocking read-only banner.
  final String readOnlyHint;

  static String normalizeFolderPath(String raw) => _normalizeVaultRelPath(
    raw,
    fieldName: '目录作用域路径',
    allowTrailingSlash: true,
  );

  VaultDirectoryScopeRule copyWith({
    String? id,
    String? folderPath,
    bool? enabled,
    bool? excludeFromTasks,
    bool? excludeFromDefaultSearchAndLinks,
    bool? readOnlyNotice,
    String? readOnlyHint,
  }) => VaultDirectoryScopeRule(
    id: id ?? this.id,
    folderPath: folderPath ?? this.folderPath,
    enabled: enabled ?? this.enabled,
    excludeFromTasks: excludeFromTasks ?? this.excludeFromTasks,
    excludeFromDefaultSearchAndLinks:
        excludeFromDefaultSearchAndLinks ??
        this.excludeFromDefaultSearchAndLinks,
    readOnlyNotice: readOnlyNotice ?? this.readOnlyNotice,
    readOnlyHint: readOnlyHint ?? this.readOnlyHint,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'folder_path': folderPath,
    'enabled': enabled,
    'exclude_from_tasks': excludeFromTasks,
    'exclude_from_default_search_and_links': excludeFromDefaultSearchAndLinks,
    'read_only_notice': readOnlyNotice,
    if (readOnlyHint.isNotEmpty) 'read_only_hint': readOnlyHint,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VaultDirectoryScopeRule &&
          id == other.id &&
          folderPath == other.folderPath &&
          enabled == other.enabled &&
          excludeFromTasks == other.excludeFromTasks &&
          excludeFromDefaultSearchAndLinks ==
              other.excludeFromDefaultSearchAndLinks &&
          readOnlyNotice == other.readOnlyNotice &&
          readOnlyHint == other.readOnlyHint;

  @override
  int get hashCode => Object.hash(
    id,
    folderPath,
    enabled,
    excludeFromTasks,
    excludeFromDefaultSearchAndLinks,
    readOnlyNotice,
    readOnlyHint,
  );
}

/// Pure, isolate-sendable declarative rules configuration persisted in
/// `<BLINK_VAULT_DIR>/.blink-rules.json`.
///
/// Never stores credentials or tokens (`INV-08`).
@immutable
final class VaultRulesConfig {
  VaultRulesConfig({
    this.schemaVersion = vaultRulesSchemaVersion,
    this.syncMaxFileSizeBytes = defaultSyncMaxFileSizeBytes,
    List<VaultIgnoreRule> ignoreRules = const <VaultIgnoreRule>[],
    List<WorkspaceMetaDocRule> metaDocRules = const <WorkspaceMetaDocRule>[],
    List<VaultDirectoryScopeRule> directoryScopes =
        const <VaultDirectoryScopeRule>[],
    Map<String, Object?> extra = const <String, Object?>{},
  }) : ignoreRules = List<VaultIgnoreRule>.unmodifiable(ignoreRules),
       metaDocRules = List<WorkspaceMetaDocRule>.unmodifiable(metaDocRules),
       directoryScopes = List<VaultDirectoryScopeRule>.unmodifiable(
         directoryScopes,
       ),
       extra = Map<String, Object?>.unmodifiable(extra);

  /// Built-in workspace meta-doc presets (`AGENTS.md` and `CLAUDE.md` enabled
  /// by default; `README.md` available as a one-click toggle so ordinary
  /// `README.md` notes are unaffected unless opted in).
  static const List<WorkspaceMetaDocRule> defaultMetaDocRules =
      <WorkspaceMetaDocRule>[
        WorkspaceMetaDocRule(
          id: 'builtin-agents-md',
          kind: WorkspaceMetaDocRuleKind.fileName,
          pattern: 'AGENTS.md',
          enabled: true,
          builtIn: true,
          label: 'AGENTS.md',
        ),
        WorkspaceMetaDocRule(
          id: 'builtin-claude-md',
          kind: WorkspaceMetaDocRuleKind.fileName,
          pattern: 'CLAUDE.md',
          enabled: true,
          builtIn: true,
          label: 'CLAUDE.md',
        ),
        WorkspaceMetaDocRule(
          id: 'builtin-readme-md',
          kind: WorkspaceMetaDocRuleKind.fileName,
          pattern: 'README.md',
          enabled: false,
          builtIn: true,
          label: 'README.md',
        ),
      ];

  /// Default ruleset used when `.blink-rules.json` is absent on disk.
  factory VaultRulesConfig.defaults() => VaultRulesConfig(
    schemaVersion: vaultRulesSchemaVersion,
    syncMaxFileSizeBytes: defaultSyncMaxFileSizeBytes,
    ignoreRules: const <VaultIgnoreRule>[],
    metaDocRules: defaultMetaDocRules,
    directoryScopes: const <VaultDirectoryScopeRule>[],
  );

  final int schemaVersion;

  /// Maximum single-file size in bytes eligible for sync and eager scan
  /// hashing (`0` = unlimited).
  final int syncMaxFileSizeBytes;

  /// Layer 1 complete ignore rules.
  final List<VaultIgnoreRule> ignoreRules;

  /// Layer 2 workspace meta-doc / AI-rule definitions.
  final List<WorkspaceMetaDocRule> metaDocRules;

  /// Layer 2 per-directory scope options.
  final List<VaultDirectoryScopeRule> directoryScopes;

  /// Unknown top-level keys preserved for forward compatibility.
  final Map<String, Object?> extra;

  bool get hasSyncFileSizeLimit => syncMaxFileSizeBytes > 0;

  /// Whether a file of [byteSize] exceeds [syncMaxFileSizeBytes].
  bool exceedsSyncFileSizeLimit(int byteSize) =>
      syncMaxFileSizeBytes > 0 && byteSize > syncMaxFileSizeBytes;

  /// Validates all fields and returns a list of human-readable errors.
  List<String> validate() {
    final errors = <String>[];
    if (schemaVersion < 1) {
      errors.add('schema_version 必须 >= 1');
    }
    if (syncMaxFileSizeBytes < 0) {
      errors.add('单文件同步上限不能为负数');
    }
    final ignoreIds = <String>{};
    for (final rule in ignoreRules) {
      if (rule.id.trim().isEmpty) {
        errors.add('忽略规则缺少 id');
      } else if (!ignoreIds.add(rule.id)) {
        errors.add('忽略规则 id 重复: ${rule.id}');
      }
      try {
        VaultIgnoreRule.normalizePattern(rule.kind, rule.pattern);
      } on FormatException catch (e) {
        errors.add(e.message);
      }
    }
    final metaIds = <String>{};
    for (final rule in metaDocRules) {
      if (rule.id.trim().isEmpty) {
        errors.add('工作区元文档规则缺少 id');
      } else if (!metaIds.add(rule.id)) {
        errors.add('工作区元文档规则 id 重复: ${rule.id}');
      }
      try {
        WorkspaceMetaDocRule.normalizePattern(rule.kind, rule.pattern);
      } on FormatException catch (e) {
        errors.add(e.message);
      }
    }
    final scopeIds = <String>{};
    for (final scope in directoryScopes) {
      if (scope.id.trim().isEmpty) {
        errors.add('目录作用域规则缺少 id');
      } else if (!scopeIds.add(scope.id)) {
        errors.add('目录作用域规则 id 重复: ${scope.id}');
      }
      try {
        VaultDirectoryScopeRule.normalizeFolderPath(scope.folderPath);
      } on FormatException catch (e) {
        errors.add(e.message);
      }
      try {
        _assertNoControlChars(scope.readOnlyHint, '只读提示文案');
      } on FormatException catch (e) {
        errors.add(e.message);
      }
    }
    return errors;
  }

  /// Normalizes all rule patterns and validates them, throwing
  /// [BlinkException] (`invalidArgument`) on invalid input.
  VaultRulesConfig normalizedAndValidated() {
    final errors = validate();
    if (errors.isNotEmpty) {
      throw BlinkException(
        code: BlinkErrorCode.invalidArgument,
        message: '工作区规则无效: ${errors.join('; ')}',
        diagnostics: <BlinkDiagnostic>[
          BlinkDiagnostic(
            code: FileVaultDiagnosticCodes.rulesInvalid,
            message: errors.join('; '),
            path: FileVaultLayout.rulesFileName,
          ),
        ],
      );
    }
    return VaultRulesConfig(
      schemaVersion: vaultRulesSchemaVersion,
      syncMaxFileSizeBytes: syncMaxFileSizeBytes,
      ignoreRules: <VaultIgnoreRule>[
        for (final rule in ignoreRules)
          rule.copyWith(
            id: rule.id.trim(),
            pattern: VaultIgnoreRule.normalizePattern(rule.kind, rule.pattern),
            note: rule.note.trim(),
          ),
      ],
      metaDocRules: <WorkspaceMetaDocRule>[
        for (final rule in metaDocRules)
          rule.copyWith(
            id: rule.id.trim(),
            pattern: WorkspaceMetaDocRule.normalizePattern(
              rule.kind,
              rule.pattern,
            ),
            label: rule.label.trim(),
          ),
      ],
      directoryScopes: <VaultDirectoryScopeRule>[
        for (final scope in directoryScopes)
          scope.copyWith(
            id: scope.id.trim(),
            folderPath: VaultDirectoryScopeRule.normalizeFolderPath(
              scope.folderPath,
            ),
            readOnlyHint: scope.readOnlyHint.trim(),
          ),
      ],
      extra: extra,
    );
  }

  /// Convenience compiled matcher for one-off queries. Hot loops should reuse
  /// a [VaultRulesMatcher] instance.
  VaultRulesMatcher compile() => VaultRulesMatcher(this);

  bool isIgnored(String osRelPath, {bool isDirectory = false}) =>
      compile().isIgnored(osRelPath, isDirectory: isDirectory);

  VaultFileScope scopeForPath(String osRelPath, {bool isDirectory = false}) =>
      compile().scopeForPath(osRelPath, isDirectory: isDirectory);

  VaultRulesConfig copyWith({
    int? schemaVersion,
    int? syncMaxFileSizeBytes,
    List<VaultIgnoreRule>? ignoreRules,
    List<WorkspaceMetaDocRule>? metaDocRules,
    List<VaultDirectoryScopeRule>? directoryScopes,
    Map<String, Object?>? extra,
  }) => VaultRulesConfig(
    schemaVersion: schemaVersion ?? this.schemaVersion,
    syncMaxFileSizeBytes: syncMaxFileSizeBytes ?? this.syncMaxFileSizeBytes,
    ignoreRules: ignoreRules ?? this.ignoreRules,
    metaDocRules: metaDocRules ?? this.metaDocRules,
    directoryScopes: directoryScopes ?? this.directoryScopes,
    extra: extra ?? this.extra,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'schema_version': schemaVersion,
    'sync': <String, Object?>{'max_file_size_bytes': syncMaxFileSizeBytes},
    'ignore_rules': <Map<String, Object?>>[
      for (final rule in ignoreRules) rule.toJson(),
    ],
    'workspace_meta_docs': <Map<String, Object?>>[
      for (final rule in metaDocRules) rule.toJson(),
    ],
    'directory_scopes': <Map<String, Object?>>[
      for (final scope in directoryScopes) scope.toJson(),
    ],
    for (final entry in extra.entries)
      if (!_knownTopLevelKeys.contains(entry.key)) entry.key: entry.value,
  };

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! VaultRulesConfig) return false;
    return schemaVersion == other.schemaVersion &&
        syncMaxFileSizeBytes == other.syncMaxFileSizeBytes &&
        _listEquals(ignoreRules, other.ignoreRules) &&
        _listEquals(metaDocRules, other.metaDocRules) &&
        _listEquals(directoryScopes, other.directoryScopes);
  }

  @override
  int get hashCode => Object.hash(
    schemaVersion,
    syncMaxFileSizeBytes,
    Object.hashAll(ignoreRules),
    Object.hashAll(metaDocRules),
    Object.hashAll(directoryScopes),
  );
}

/// Effective Layer 1 + Layer 2 scope evaluation for a single vault-relative
/// path.
@immutable
final class VaultFileScope {
  VaultFileScope({
    required this.isIgnored,
    required this.isWorkspaceMetaDoc,
    required this.excludeFromNotes,
    required this.excludeFromTasks,
    required this.excludeFromDefaultSearch,
    required this.excludeFromWikiShortName,
    required this.showReadOnlyNotice,
    this.readOnlyHint = '',
    this.readOnlyRuleFolderPath,
    this.matchedIgnoreRule,
    this.matchedMetaDocRule,
    List<VaultDirectoryScopeRule> matchedDirectoryScopes =
        const <VaultDirectoryScopeRule>[],
  }) : matchedDirectoryScopes = List<VaultDirectoryScopeRule>.unmodifiable(
         matchedDirectoryScopes,
       );

  static final VaultFileScope normal = VaultFileScope(
    isIgnored: false,
    isWorkspaceMetaDoc: false,
    excludeFromNotes: false,
    excludeFromTasks: false,
    excludeFromDefaultSearch: false,
    excludeFromWikiShortName: false,
    showReadOnlyNotice: false,
  );

  /// Layer 1 complete ignore: hidden from tree, scanner, hashing, FTS, sync.
  final bool isIgnored;

  /// Layer 2 workspace meta doc / AI rule doc (`AGENTS.md`, `CLAUDE.md`, etc.).
  final bool isWorkspaceMetaDoc;

  /// Excluded from Notes mode ("笔记").
  final bool excludeFromNotes;

  /// Excluded from Tasks ("待办") aggregation.
  final bool excludeFromTasks;

  /// Excluded from default FTS search (included when user opts in via Search).
  final bool excludeFromDefaultSearch;

  /// Excluded from wikilink short-name collision competition and default `[[`
  /// autocomplete (explicit vault-relative paths still resolve).
  final bool excludeFromWikiShortName;

  /// Shows a non-blocking read-only guard banner when opening the file.
  final bool showReadOnlyNotice;

  /// Optional custom banner text configured on the deepest matching scope rule.
  final String readOnlyHint;

  /// Deepest folder rule path that triggered [showReadOnlyNotice].
  final String? readOnlyRuleFolderPath;

  final VaultIgnoreRule? matchedIgnoreRule;
  final WorkspaceMetaDocRule? matchedMetaDocRule;
  final List<VaultDirectoryScopeRule> matchedDirectoryScopes;

  /// `true` when the file is excluded from default search because of a
  /// directory scope rule (distinct from being a workspace meta doc).
  bool get isExcludedByDirectoryScope =>
      !isWorkspaceMetaDoc &&
      matchedDirectoryScopes.any((s) => s.excludeFromDefaultSearchAndLinks);
}

/// Pre-compiled matcher for fast evaluation during scanning, watching,
/// derivation, search filtering, and UI rendering.
final class VaultRulesMatcher {
  VaultRulesMatcher(this.config)
    : _ignoreMatchers = <_CompiledIgnoreRule>[
        for (final rule in config.ignoreRules)
          if (rule.enabled) _CompiledIgnoreRule.compile(rule),
      ],
      _metaMatchers = <_CompiledMetaDocRule>[
        for (final rule in config.metaDocRules)
          if (rule.enabled) _CompiledMetaDocRule.compile(rule),
      ],
      _dirMatchers = <_CompiledDirectoryScope>[
        for (final scope in config.directoryScopes)
          if (scope.enabled) _CompiledDirectoryScope.compile(scope),
      ] {
    // Shallowest folder first so deeper directory scopes override custom hints.
    _dirMatchers.sort(
      (a, b) => a.canonicalPrefix.length.compareTo(b.canonicalPrefix.length),
    );
  }

  final VaultRulesConfig config;
  final List<_CompiledIgnoreRule> _ignoreMatchers;
  final List<_CompiledMetaDocRule> _metaMatchers;
  final List<_CompiledDirectoryScope> _dirMatchers;

  /// Returns `true` if [osRelPath] is completely ignored by Layer 1 rules.
  ///
  /// Protected system markers:
  /// - Root `.blink-rules.json` is NEVER ignored.
  /// - `.blink-private` at vault root is NEVER ignored (`INV-03`).
  /// - `<dir>/.blink-private` is ignored ONLY when `<dir>` itself is ignored
  ///   as a directory (so a glob like `*private*` can never silently disable
  ///   folder privacy on a non-ignored folder).
  bool isIgnored(String osRelPath, {bool isDirectory = false}) =>
      firstMatchingIgnoreRule(osRelPath, isDirectory: isDirectory) != null;

  /// Returns the first enabled Layer 1 rule matching [osRelPath], or `null`.
  VaultIgnoreRule? firstMatchingIgnoreRule(
    String osRelPath, {
    bool isDirectory = false,
  }) {
    final normalized = _safeLogical(osRelPath);
    if (normalized == null || normalized.isEmpty) {
      return null;
    }
    if (FileVaultLayout.isRulesFilePath(normalized)) {
      return null;
    }
    if (!isDirectory && FileVaultLayout.isPrivateMarkerPath(normalized)) {
      final slash = normalized.lastIndexOf('/');
      if (slash < 0) {
        // Root `.blink-private` is never ignorable (`INV-03`).
        return null;
      }
      // Subfolder `.blink-private` follows its parent directory's ignore state
      // exclusively, preventing wildcard rules from stripping folder privacy.
      final parentDir = normalized.substring(0, slash);
      return firstMatchingIgnoreRule(parentDir, isDirectory: true);
    }
    if (_ignoreMatchers.isEmpty) {
      return null;
    }
    final canonical = rules.canonicalKey(normalized);
    final segments = canonical.split('/');
    for (final matcher in _ignoreMatchers) {
      if (matcher.matches(
        canonicalPath: canonical,
        segments: segments,
        isDirectory: isDirectory,
      )) {
        return matcher.rule;
      }
    }
    return null;
  }

  /// Evaluates Layer 1 and Layer 2 scope flags for [osRelPath].
  VaultFileScope scopeForPath(String osRelPath, {bool isDirectory = false}) {
    final normalized = _safeLogical(osRelPath);
    if (normalized == null || normalized.isEmpty) {
      return VaultFileScope.normal;
    }
    if (FileVaultLayout.isRulesFilePath(normalized) ||
        FileVaultLayout.isReservedRootEntry(normalized)) {
      return VaultFileScope.normal;
    }

    final ignoreRule = firstMatchingIgnoreRule(
      normalized,
      isDirectory: isDirectory,
    );
    if (ignoreRule != null) {
      return VaultFileScope(
        isIgnored: true,
        isWorkspaceMetaDoc: false,
        excludeFromNotes: true,
        excludeFromTasks: true,
        excludeFromDefaultSearch: true,
        excludeFromWikiShortName: true,
        showReadOnlyNotice: false,
        matchedIgnoreRule: ignoreRule,
      );
    }

    if (!isDirectory && FileVaultLayout.isPrivateMarkerPath(normalized)) {
      return VaultFileScope.normal;
    }

    final canonical = rules.canonicalKey(normalized);
    final slash = canonical.lastIndexOf('/');
    final canonicalBaseName = slash < 0
        ? canonical
        : canonical.substring(slash + 1);

    WorkspaceMetaDocRule? matchedMeta;
    if (!isDirectory) {
      for (final matcher in _metaMatchers) {
        if (matcher.matches(
          canonicalPath: canonical,
          canonicalBaseName: canonicalBaseName,
        )) {
          matchedMeta = matcher.rule;
          break;
        }
      }
    }

    final matchedScopes = <VaultDirectoryScopeRule>[];
    var excludeTasks = matchedMeta != null;
    var excludeDefaultSearchAndLinks = matchedMeta != null;
    var showReadOnly = false;
    var readOnlyHint = '';
    String? readOnlyFolder;

    for (final dirMatcher in _dirMatchers) {
      if (dirMatcher.matches(canonical, isDirectory: isDirectory)) {
        final s = dirMatcher.rule;
        matchedScopes.add(s);
        if (s.excludeFromTasks) {
          excludeTasks = true;
        }
        if (s.excludeFromDefaultSearchAndLinks) {
          excludeDefaultSearchAndLinks = true;
        }
        if (s.readOnlyNotice) {
          showReadOnly = true;
          readOnlyFolder = s.folderPath;
          if (s.readOnlyHint.isNotEmpty) {
            readOnlyHint = s.readOnlyHint;
          }
        }
      }
    }

    if (matchedMeta == null && matchedScopes.isEmpty) {
      return VaultFileScope.normal;
    }

    return VaultFileScope(
      isIgnored: false,
      isWorkspaceMetaDoc: matchedMeta != null,
      excludeFromNotes: matchedMeta != null,
      excludeFromTasks: excludeTasks,
      excludeFromDefaultSearch: excludeDefaultSearchAndLinks,
      excludeFromWikiShortName: excludeDefaultSearchAndLinks,
      showReadOnlyNotice: showReadOnly,
      readOnlyHint: readOnlyHint,
      readOnlyRuleFolderPath: readOnlyFolder,
      matchedMetaDocRule: matchedMeta,
      matchedDirectoryScopes: matchedScopes,
    );
  }
}

/// Outcome of loading `<BLINK_VAULT_DIR>/.blink-rules.json`.
///
/// If the file is missing, [config] holds defaults with `error == null`.
/// If the file exists but is unreadable or invalid, [config] falls back to
/// defaults while preserving the file untouched on disk and surfacing an honest
/// [error] message (`INV-07`, `INV-11`).
@immutable
final class VaultRulesLoadResult {
  const VaultRulesLoadResult({
    required this.config,
    required this.existsOnDisk,
    this.error,
    this.diagnosticCode,
  });

  final VaultRulesConfig config;
  final bool existsOnDisk;
  final String? error;
  final String? diagnosticCode;

  bool get hasError => error != null;
}

/// Reader / encoder / atomic writer for `<BLINK_VAULT_DIR>/.blink-rules.json`.
abstract final class VaultRulesStore {
  static VaultRulesLoadResult loadSync(File rulesFile) {
    String raw;
    try {
      if (!rulesFile.existsSync()) {
        return VaultRulesLoadResult(
          config: VaultRulesConfig.defaults(),
          existsOnDisk: false,
        );
      }
      raw = rulesFile.readAsStringSync();
    } on FileSystemException catch (error) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error: '无法读取 ${FileVaultLayout.rulesFileName}: $error',
        diagnosticCode: FileVaultDiagnosticCodes.rulesInvalid,
      );
    } on FormatException catch (error) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error: '无法解码 ${FileVaultLayout.rulesFileName}: $error',
        diagnosticCode: FileVaultDiagnosticCodes.rulesInvalid,
      );
    }
    return parseJsonString(raw);
  }

  static Future<VaultRulesLoadResult> load(File rulesFile) async {
    String raw;
    try {
      if (!await rulesFile.exists()) {
        return VaultRulesLoadResult(
          config: VaultRulesConfig.defaults(),
          existsOnDisk: false,
        );
      }
      raw = await rulesFile.readAsString();
    } on FileSystemException catch (error) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error: '无法读取 ${FileVaultLayout.rulesFileName}: $error',
        diagnosticCode: FileVaultDiagnosticCodes.rulesInvalid,
      );
    } on FormatException catch (error) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error: '无法解码 ${FileVaultLayout.rulesFileName}: $error',
        diagnosticCode: FileVaultDiagnosticCodes.rulesInvalid,
      );
    }
    return parseJsonString(raw);
  }

  /// Parses raw JSON text from `.blink-rules.json`. Tolerates a leading UTF-8
  /// BOM on read (never written by BLINK).
  static VaultRulesLoadResult parseJsonString(String raw) {
    final text = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (error) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error: '${FileVaultLayout.rulesFileName} JSON 语法错误: ${error.message}',
        diagnosticCode: FileVaultDiagnosticCodes.rulesInvalid,
      );
    }
    if (decoded is! Map<String, Object?>) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error: '${FileVaultLayout.rulesFileName} 根节点必须是 JSON 对象',
        diagnosticCode: FileVaultDiagnosticCodes.rulesInvalid,
      );
    }

    final rawSchema = decoded['schema_version'];
    if (rawSchema is! int || rawSchema < 1) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error: '${FileVaultLayout.rulesFileName} 缺少有效的 schema_version',
        diagnosticCode: FileVaultDiagnosticCodes.rulesInvalid,
      );
    }
    if (rawSchema > vaultRulesSchemaVersion) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error:
            '${FileVaultLayout.rulesFileName} 版本 ($rawSchema) 高于当前 BLINK 支持版本 ($vaultRulesSchemaVersion)，已暂时使用默认规则且未覆盖原文件',
        diagnosticCode: FileVaultDiagnosticCodes.requiresNewerBlink,
      );
    }

    try {
      var syncMaxBytes = defaultSyncMaxFileSizeBytes;
      final rawSync = decoded['sync'];
      if (rawSync != null) {
        if (rawSync is! Map<String, Object?>) {
          throw const FormatException('sync 字段必须是 JSON 对象');
        }
        final rawLimit = rawSync['max_file_size_bytes'];
        if (rawLimit != null) {
          if (rawLimit is! int || rawLimit < 0) {
            throw const FormatException('sync.max_file_size_bytes 必须是非负整数');
          }
          syncMaxBytes = rawLimit;
        }
      }

      final ignoreRules = <VaultIgnoreRule>[];
      final rawIgnore = decoded['ignore_rules'];
      if (rawIgnore != null) {
        if (rawIgnore is! List<Object?>) {
          throw const FormatException('ignore_rules 必须是数组');
        }
        for (var i = 0; i < rawIgnore.length; i++) {
          final item = rawIgnore[i];
          if (item is! Map<String, Object?>) {
            throw FormatException('ignore_rules[$i] 必须是对象');
          }
          final rawKind = item['kind'];
          if (rawKind is! String) {
            throw FormatException('ignore_rules[$i].kind 必须是字符串');
          }
          final kind = VaultIgnoreRuleKind.tryParse(rawKind);
          if (kind == null) {
            throw FormatException('ignore_rules[$i].kind 无效');
          }
          final rawPattern = item['pattern'];
          if (rawPattern is! String) {
            throw FormatException('ignore_rules[$i].pattern 必须是字符串');
          }
          final rawId = item['id'];
          final id = (rawId is String && rawId.trim().isNotEmpty)
              ? rawId.trim()
              : 'ignore-$i';
          final rawEnabled = item['enabled'];
          if (rawEnabled != null && rawEnabled is! bool) {
            throw FormatException('ignore_rules[$i].enabled 必须是布尔值');
          }
          final rawNote = item['note'];
          if (rawNote != null && rawNote is! String) {
            throw FormatException('ignore_rules[$i].note 必须是字符串');
          }
          ignoreRules.add(
            VaultIgnoreRule(
              id: id,
              kind: kind,
              pattern: VaultIgnoreRule.normalizePattern(kind, rawPattern),
              enabled: (rawEnabled as bool?) ?? true,
              note: ((rawNote as String?) ?? '').trim(),
            ),
          );
        }
      }

      final List<WorkspaceMetaDocRule> metaDocRules;
      if (!decoded.containsKey('workspace_meta_docs')) {
        metaDocRules = VaultRulesConfig.defaultMetaDocRules;
      } else {
        final rawMeta = decoded['workspace_meta_docs'];
        if (rawMeta is! List<Object?>) {
          throw const FormatException('workspace_meta_docs 必须是数组');
        }
        metaDocRules = <WorkspaceMetaDocRule>[];
        for (var i = 0; i < rawMeta.length; i++) {
          final item = rawMeta[i];
          if (item is! Map<String, Object?>) {
            throw FormatException('workspace_meta_docs[$i] 必须是对象');
          }
          final rawKind = item['kind'];
          if (rawKind is! String) {
            throw FormatException('workspace_meta_docs[$i].kind 必须是字符串');
          }
          final kind = WorkspaceMetaDocRuleKind.tryParse(rawKind);
          if (kind == null) {
            throw FormatException('workspace_meta_docs[$i].kind 无效');
          }
          final rawPattern = item['pattern'];
          if (rawPattern is! String) {
            throw FormatException('workspace_meta_docs[$i].pattern 必须是字符串');
          }
          final rawId = item['id'];
          final id = (rawId is String && rawId.trim().isNotEmpty)
              ? rawId.trim()
              : 'meta-$i';
          final rawEnabled = item['enabled'];
          if (rawEnabled != null && rawEnabled is! bool) {
            throw FormatException('workspace_meta_docs[$i].enabled 必须是布尔值');
          }
          final rawBuiltIn = item['built_in'];
          if (rawBuiltIn != null && rawBuiltIn is! bool) {
            throw FormatException('workspace_meta_docs[$i].built_in 必须是布尔值');
          }
          final rawLabel = item['label'];
          if (rawLabel != null && rawLabel is! String) {
            throw FormatException('workspace_meta_docs[$i].label 必须是字符串');
          }
          metaDocRules.add(
            WorkspaceMetaDocRule(
              id: id,
              kind: kind,
              pattern: WorkspaceMetaDocRule.normalizePattern(kind, rawPattern),
              enabled: (rawEnabled as bool?) ?? true,
              builtIn: (rawBuiltIn as bool?) ?? false,
              label: ((rawLabel as String?) ?? '').trim(),
            ),
          );
        }
      }

      final directoryScopes = <VaultDirectoryScopeRule>[];
      final rawScopes = decoded['directory_scopes'];
      if (rawScopes != null) {
        if (rawScopes is! List<Object?>) {
          throw const FormatException('directory_scopes 必须是数组');
        }
        for (var i = 0; i < rawScopes.length; i++) {
          final item = rawScopes[i];
          if (item is! Map<String, Object?>) {
            throw FormatException('directory_scopes[$i] 必须是对象');
          }
          final rawFolder = item['folder_path'];
          if (rawFolder is! String) {
            throw FormatException('directory_scopes[$i].folder_path 必须是字符串');
          }
          final rawId = item['id'];
          final id = (rawId is String && rawId.trim().isNotEmpty)
              ? rawId.trim()
              : 'scope-$i';
          bool readBool(String key, bool fallback) {
            final v = item[key];
            if (v == null) return fallback;
            if (v is! bool) {
              throw FormatException('directory_scopes[$i].$key 必须是布尔值');
            }
            return v;
          }

          final rawHint = item['read_only_hint'];
          if (rawHint != null && rawHint is! String) {
            throw FormatException('directory_scopes[$i].read_only_hint 必须是字符串');
          }
          final hint = ((rawHint as String?) ?? '').trim();
          _assertNoControlChars(hint, '只读提示文案');
          directoryScopes.add(
            VaultDirectoryScopeRule(
              id: id,
              folderPath: VaultDirectoryScopeRule.normalizeFolderPath(
                rawFolder,
              ),
              enabled: readBool('enabled', true),
              excludeFromTasks: readBool('exclude_from_tasks', false),
              excludeFromDefaultSearchAndLinks: readBool(
                'exclude_from_default_search_and_links',
                false,
              ),
              readOnlyNotice: readBool('read_only_notice', false),
              readOnlyHint: hint,
            ),
          );
        }
      }

      final extra = <String, Object?>{
        for (final entry in decoded.entries)
          if (!_knownTopLevelKeys.contains(entry.key)) entry.key: entry.value,
      };
      final config = VaultRulesConfig(
        schemaVersion: rawSchema,
        syncMaxFileSizeBytes: syncMaxBytes,
        ignoreRules: ignoreRules,
        metaDocRules: metaDocRules,
        directoryScopes: directoryScopes,
        extra: extra,
      ).normalizedAndValidated();
      return VaultRulesLoadResult(config: config, existsOnDisk: true);
    } on FormatException catch (error) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error: '${FileVaultLayout.rulesFileName} 规则配置无效: ${error.message}',
        diagnosticCode: FileVaultDiagnosticCodes.rulesInvalid,
      );
    } on BlinkException catch (error) {
      return VaultRulesLoadResult(
        config: VaultRulesConfig.defaults(),
        existsOnDisk: true,
        error: error.message,
        diagnosticCode: FileVaultDiagnosticCodes.rulesInvalid,
      );
    }
  }

  /// Validates and encodes [config] as pretty UTF-8 JSON (no BOM, LF newline).
  static String encode(VaultRulesConfig config) {
    final normalized = config.normalizedAndValidated();
    final encoded = const JsonEncoder.withIndent('  ')
        .convert(normalized.toJson());
    return '${encoded.replaceAll('\r\n', '\n')}\n';
  }

  /// Atomically writes [config] to [rulesFile] via temp + flush + rename
  /// (`INV-07`). Callers inside an open `FileVault` should prefer
  /// `FileVault.saveRules` so echo suppression, history, sync capture, and
  /// incremental convergence also run.
  static Future<void> writeAtomically(
    File rulesFile,
    VaultRulesConfig config,
  ) async {
    await writeStringAtomically(rulesFile, encode(config));
  }
}

// ---------------------------------------------------------------------------
// Internal compiled matchers and normalization helpers.
// ---------------------------------------------------------------------------

const Set<String> _knownTopLevelKeys = <String>{
  'schema_version',
  'sync',
  'ignore_rules',
  'workspace_meta_docs',
  'directory_scopes',
};

final RegExp _drivePrefixPattern = RegExp(r'^[A-Za-z]:');

void _assertNoControlChars(String value, String fieldName) {
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit < 0x20 || unit == 0x7F) {
      throw FormatException('$fieldName 不能包含控制字符');
    }
  }
}

String _normalizeVaultRelPath(
  String raw, {
  required String fieldName,
  required bool allowTrailingSlash,
}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw FormatException('$fieldName 不能为空');
  }
  _assertNoControlChars(trimmed, fieldName);
  if (trimmed.startsWith('/') ||
      trimmed.startsWith(r'\') ||
      _drivePrefixPattern.hasMatch(trimmed)) {
    throw FormatException('$fieldName 必须是工作区内的相对路径: $raw');
  }
  final unified = trimmed.replaceAll(r'\', '/');
  if (!allowTrailingSlash && unified.endsWith('/')) {
    throw FormatException('$fieldName 不能以斜杠结尾: $raw');
  }
  final rawSegments = unified.split('/');
  final segments = <String>[];
  for (var i = 0; i < rawSegments.length; i++) {
    final seg = rawSegments[i];
    if (seg.isEmpty) {
      // Allow trailing slash(es) when allowTrailingSlash is true, reject
      // empty internal segments like `a//b`? Collapsing trailing only.
      if (allowTrailingSlash && i == rawSegments.length - 1) {
        continue;
      }
      throw FormatException('$fieldName 包含空的路径段: $raw');
    }
    if (seg == '.' || seg == '..') {
      throw FormatException('$fieldName 不能包含 "." 或 ".." 路径穿越段: $raw');
    }
    segments.add(seg);
  }
  if (segments.isEmpty) {
    throw FormatException('$fieldName 不能为空');
  }
  return rules.toNfc(segments.join('/'));
}

String _normalizeGlobPattern(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw const FormatException('通配符规则不能为空');
  }
  _assertNoControlChars(trimmed, '通配符规则');
  if (trimmed.startsWith('/') ||
      trimmed.startsWith(r'\') ||
      _drivePrefixPattern.hasMatch(trimmed)) {
    throw FormatException('通配符规则必须是工作区内的相对模式: $raw');
  }
  final unified = trimmed.replaceAll(r'\', '/');
  final trailingSlash = unified.endsWith('/');
  final body = trailingSlash
      ? unified.replaceFirst(RegExp(r'/+$'), '')
      : unified;
  if (body.isEmpty) {
    throw FormatException('通配符规则不能为空: $raw');
  }
  final rawSegments = body.split('/');
  for (final seg in rawSegments) {
    if (seg.isEmpty || seg == '.' || seg == '..') {
      throw FormatException('通配符规则不能包含空段、"." 或 "..": $raw');
    }
  }
  final nfc = rules.toNfc(rawSegments.join('/'));
  return trailingSlash ? '$nfc/' : nfc;
}

String? _safeLogical(String osRelPath) {
  final trimmed = osRelPath.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  try {
    return rules.toLogicalRelPath(trimmed, windows: true);
  } on ArgumentError {
    return null;
  }
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

final class _CompiledIgnoreRule {
  _CompiledIgnoreRule._({
    required this.rule,
    this.canonicalPrefix,
    this.canonicalExtSuffix,
    this.segmentRegex,
    this.pathRegex,
    this.dirPruneRegex,
    this.dirOnly = false,
  });

  factory _CompiledIgnoreRule.compile(VaultIgnoreRule rule) {
    switch (rule.kind) {
      case VaultIgnoreRuleKind.pathPrefix:
        final normalized = VaultIgnoreRule.normalizePattern(
          rule.kind,
          rule.pattern,
        );
        return _CompiledIgnoreRule._(
          rule: rule,
          canonicalPrefix: rules.canonicalKey(normalized),
        );
      case VaultIgnoreRuleKind.extension:
        final ext = VaultIgnoreRule.normalizePattern(rule.kind, rule.pattern);
        return _CompiledIgnoreRule._(rule: rule, canonicalExtSuffix: '.$ext');
      case VaultIgnoreRuleKind.glob:
        final normalized = VaultIgnoreRule.normalizePattern(
          rule.kind,
          rule.pattern,
        );
        final dirOnly = normalized.endsWith('/');
        final body = dirOnly
            ? normalized.substring(0, normalized.length - 1)
            : normalized;
        final canonicalBody = rules.canonicalKey(body);
        if (!canonicalBody.contains('/')) {
          return _CompiledIgnoreRule._(
            rule: rule,
            segmentRegex: _compileSegmentGlob(canonicalBody),
            dirOnly: dirOnly,
          );
        }
        final compiled = _compilePathGlob(canonicalBody);
        return _CompiledIgnoreRule._(
          rule: rule,
          pathRegex: compiled.pathRegex,
          dirPruneRegex: compiled.dirPruneRegex,
          dirOnly: dirOnly,
        );
    }
  }

  final VaultIgnoreRule rule;
  final String? canonicalPrefix;
  final String? canonicalExtSuffix;
  final RegExp? segmentRegex;
  final RegExp? pathRegex;
  final RegExp? dirPruneRegex;
  final bool dirOnly;

  bool matches({
    required String canonicalPath,
    required List<String> segments,
    required bool isDirectory,
  }) {
    final prefix = canonicalPrefix;
    if (prefix != null) {
      return canonicalPath == prefix || canonicalPath.startsWith('$prefix/');
    }

    final extSuffix = canonicalExtSuffix;
    if (extSuffix != null) {
      if (isDirectory) {
        return false;
      }
      final base = segments.last;
      return base.length > extSuffix.length && base.endsWith(extSuffix);
    }

    final segRe = segmentRegex;
    if (segRe != null) {
      final limit = (dirOnly && !isDirectory)
          ? segments.length - 1
          : segments.length;
      for (var i = 0; i < limit; i++) {
        if (segRe.hasMatch(segments[i])) {
          return true;
        }
      }
      return false;
    }

    final pRe = pathRegex;
    if (pRe != null) {
      if (isDirectory) {
        if (dirPruneRegex != null && dirPruneRegex!.hasMatch(canonicalPath)) {
          return true;
        }
        if (pRe.hasMatch(canonicalPath)) {
          return true;
        }
      } else if (!dirOnly && pRe.hasMatch(canonicalPath)) {
        return true;
      }
      // Check ancestor directories so files inside a glob-matched directory
      // are also consistently ignored.
      if (segments.length > 1) {
        final buf = StringBuffer();
        for (var i = 0; i < segments.length - 1; i++) {
          if (i > 0) buf.write('/');
          buf.write(segments[i]);
          final ancestor = buf.toString();
          if (pRe.hasMatch(ancestor) ||
              (dirPruneRegex != null && dirPruneRegex!.hasMatch(ancestor))) {
            return true;
          }
        }
      }
    }
    return false;
  }

  static RegExp _compileSegmentGlob(String pattern) {
    final buf = StringBuffer('^');
    var i = 0;
    while (i < pattern.length) {
      final ch = pattern[i];
      if (ch == '*') {
        // Collapse consecutive `*` to prevent redundant backtracking.
        while (i + 1 < pattern.length && pattern[i + 1] == '*') {
          i++;
        }
        buf.write('[^/]*');
      } else if (ch == '?') {
        buf.write('[^/]');
      } else {
        buf.write(RegExp.escape(ch));
      }
      i++;
    }
    buf.write(r'$');
    return RegExp(buf.toString());
  }

  static ({RegExp pathRegex, RegExp? dirPruneRegex}) _compilePathGlob(
    String pattern,
  ) {
    RegExp? pruneRegex;
    if (pattern.endsWith('/**')) {
      final dirPart = pattern.substring(0, pattern.length - 3);
      if (dirPart.isNotEmpty) {
        pruneRegex = _globBodyToRegex(dirPart);
      }
    }
    return (pathRegex: _globBodyToRegex(pattern), dirPruneRegex: pruneRegex);
  }

  static RegExp _globBodyToRegex(String pattern) {
    final buf = StringBuffer('^');
    var i = 0;
    while (i < pattern.length) {
      if (pattern.startsWith('/**/', i)) {
        buf.write('(?:/(?:[^/]+/)*)');
        i += 4;
      } else if (pattern.startsWith('**/', i) &&
          (i == 0 || pattern[i - 1] == '/')) {
        buf.write('(?:[^/]+/)*');
        i += 3;
      } else if (pattern.startsWith('/**', i) && i + 3 == pattern.length) {
        buf.write('/.+');
        i += 3;
      } else if (pattern[i] == '*') {
        var stars = 1;
        while (i + stars < pattern.length && pattern[i + stars] == '*') {
          stars++;
        }
        buf.write(stars >= 2 ? '.*' : '[^/]*');
        i += stars;
      } else if (pattern[i] == '?') {
        buf.write('[^/]');
        i++;
      } else {
        buf.write(RegExp.escape(pattern[i]));
        i++;
      }
    }
    buf.write(r'$');
    return RegExp(buf.toString());
  }
}

final class _CompiledMetaDocRule {
  _CompiledMetaDocRule._({required this.rule, required this.canonicalPattern});

  factory _CompiledMetaDocRule.compile(WorkspaceMetaDocRule rule) {
    final normalized = WorkspaceMetaDocRule.normalizePattern(
      rule.kind,
      rule.pattern,
    );
    return _CompiledMetaDocRule._(
      rule: rule,
      canonicalPattern: rules.canonicalKey(normalized),
    );
  }

  final WorkspaceMetaDocRule rule;
  final String canonicalPattern;

  bool matches({
    required String canonicalPath,
    required String canonicalBaseName,
  }) {
    switch (rule.kind) {
      case WorkspaceMetaDocRuleKind.fileName:
        return canonicalBaseName == canonicalPattern;
      case WorkspaceMetaDocRuleKind.exactPath:
        return canonicalPath == canonicalPattern;
      case WorkspaceMetaDocRuleKind.folderPrefix:
        return canonicalPath == canonicalPattern ||
            canonicalPath.startsWith('$canonicalPattern/');
    }
  }
}

final class _CompiledDirectoryScope {
  _CompiledDirectoryScope._({
    required this.rule,
    required this.canonicalPrefix,
  });

  factory _CompiledDirectoryScope.compile(VaultDirectoryScopeRule rule) {
    final normalized = VaultDirectoryScopeRule.normalizeFolderPath(
      rule.folderPath,
    );
    return _CompiledDirectoryScope._(
      rule: rule,
      canonicalPrefix: rules.canonicalKey(normalized),
    );
  }

  final VaultDirectoryScopeRule rule;
  final String canonicalPrefix;

  bool matches(String canonicalPath, {required bool isDirectory}) {
    if (isDirectory && canonicalPath == canonicalPrefix) {
      return true;
    }
    return canonicalPath.startsWith('$canonicalPrefix/');
  }
}
