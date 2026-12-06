import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';

import '../errors/blink_error.dart';
import '../models/blink_models.dart';
import '../utils/atomic_io.dart';
import '../utils/uuid_v7.dart';
import '../vault/vault_schema.dart';
import 'file_vault_models.dart';

/// `vault.json.format_version` of the file-native vault.
const int fileVaultFormatVersion = 2;

/// `vault.json.schema_version` / `vault_meta.schema_version` of the format 2
/// `.blink/db/blink.db`. Starts at 3 so it is strictly above format 1's
/// [currentVaultSchemaVersion] (2).
const int fileVaultSchemaVersion = 3;

const Set<String> _requiredKeys = <String>{
  'format_version',
  'schema_version',
  'vault_id',
  'channel',
  'created_at_utc',
};

/// Parsed root `vault.json` of a format 2 vault.
///
/// Keeps all five format 1 fields with identical JSON types (R1 in
/// SPK-FV-05) and round-trips unknown extension keys verbatim.
@immutable
final class FileVaultMeta {
  FileVaultMeta({
    required this.formatVersion,
    required this.schemaVersion,
    required this.vaultId,
    required this.channel,
    required this.createdAtUtc,
    Map<String, Object?> extra = const <String, Object?>{},
  }) : extra = Map<String, Object?>.unmodifiable(extra);

  /// Fresh format 2 metadata for `FileVault.create`.
  factory FileVaultMeta.create({
    required BlinkChannel channel,
    DateTime? nowUtc,
  }) => FileVaultMeta(
    formatVersion: fileVaultFormatVersion,
    schemaVersion: fileVaultSchemaVersion,
    vaultId: generateUuidV7(),
    channel: channel,
    createdAtUtc: (nowUtc ?? DateTime.now()).toUtc(),
  );

  final int formatVersion;
  final int schemaVersion;
  final String vaultId;
  final BlinkChannel channel;
  final DateTime createdAtUtc;

  /// Additional keys written by newer builds (appended, never replacing the
  /// five required keys).
  final Map<String, Object?> extra;

  /// Same five fields as the format 1 [VaultMetadata].
  VaultMetadata toVaultMetadata() => VaultMetadata(
    formatVersion: formatVersion,
    schemaVersion: schemaVersion,
    vaultId: vaultId,
    channel: channel,
    createdAtUtc: createdAtUtc,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'format_version': formatVersion,
    'schema_version': schemaVersion,
    'vault_id': vaultId,
    'channel': channel.wireValue,
    'created_at_utc': createdAtUtc.toUtc().toIso8601String(),
    for (final entry in extra.entries)
      if (!_requiredKeys.contains(entry.key)) entry.key: entry.value,
  };

  FileVaultMeta copyWith({int? schemaVersion}) => FileVaultMeta(
    formatVersion: formatVersion,
    schemaVersion: schemaVersion ?? this.schemaVersion,
    vaultId: vaultId,
    channel: channel,
    createdAtUtc: createdAtUtc,
    extra: extra,
  );
}

/// Classification of whatever sits at `<dir>/vault.json`.
enum VaultJsonKind {
  /// No `vault.json`.
  missing,

  /// Present but not readable JSON or with wrong field types.
  invalid,

  /// Valid format 1 (database-as-source-of-truth) vault.
  format1,

  /// Valid format 2 (file-native) vault.
  format2,

  /// Valid shape but `format_version` > 2 (newer BLINK).
  newer,
}

/// Read-only probe of a `vault.json` (never renames, never writes).
@immutable
final class VaultJsonProbe {
  const VaultJsonProbe({
    required this.kind,
    this.json,
    this.channel,
    this.formatVersion,
    this.schemaVersion,
    this.error,
  });

  final VaultJsonKind kind;
  final Map<String, Object?>? json;
  final BlinkChannel? channel;
  final int? formatVersion;
  final int? schemaVersion;
  final String? error;

  /// Parsed `vault_id` when present as a non-empty string in `vault.json`.
  String? get vaultId {
    final raw = json?['vault_id'];
    return raw is String && raw.isNotEmpty ? raw : null;
  }

  /// A folder is a vault root (for nested-vault detection, `INV-06`) when its
  /// `vault.json` is a JSON object with a parseable `channel` field, whatever
  /// its format.
  bool get marksVaultRoot => channel != null;
}

/// Reads and writes the format 2 root `vault.json`.
abstract final class FileVaultMetaStore {
  /// Synchronous probe usable from scanner isolates.
  static VaultJsonProbe probeSync(File vaultJson) {
    String raw;
    try {
      if (!vaultJson.existsSync()) {
        return const VaultJsonProbe(kind: VaultJsonKind.missing);
      }
      raw = vaultJson.readAsStringSync();
    } on FileSystemException catch (error) {
      return VaultJsonProbe(kind: VaultJsonKind.invalid, error: '$error');
    } on FormatException catch (error) {
      return VaultJsonProbe(kind: VaultJsonKind.invalid, error: '$error');
    }
    return classify(raw);
  }

  /// Liveness gate used by the scanner and watcher before anything that could
  /// delete (SPK-FV-01 §2.4): `vault.json` exists, is a valid format 2 file,
  /// and still carries [expected]'s `vault_id` and `channel`.
  static bool isLiveVaultSync(File vaultJson, FileVaultMeta expected) {
    final probe = probeSync(vaultJson);
    return probe.kind == VaultJsonKind.format2 &&
        probe.channel == expected.channel &&
        probe.json?['vault_id'] == expected.vaultId;
  }

  /// Asynchronous variant of [probeSync].
  static Future<VaultJsonProbe> probe(File vaultJson) async {
    String raw;
    try {
      if (!await vaultJson.exists()) {
        return const VaultJsonProbe(kind: VaultJsonKind.missing);
      }
      raw = await vaultJson.readAsString();
    } on FileSystemException catch (error) {
      return VaultJsonProbe(kind: VaultJsonKind.invalid, error: '$error');
    } on FormatException catch (error) {
      return VaultJsonProbe(kind: VaultJsonKind.invalid, error: '$error');
    }
    return classify(raw);
  }

  /// Classifies raw `vault.json` text (a leading UTF-8 BOM is tolerated on
  /// read, like the format 1 reader; BLINK never writes one).
  static VaultJsonProbe classify(String raw) {
    final text = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (error) {
      return VaultJsonProbe(kind: VaultJsonKind.invalid, error: '$error');
    }
    if (decoded is! Map<String, Object?>) {
      return const VaultJsonProbe(
        kind: VaultJsonKind.invalid,
        error: 'vault.json root must be a JSON object',
      );
    }
    final rawChannel = decoded['channel'];
    final channel = rawChannel is String
        ? BlinkChannel.tryParse(rawChannel)
        : null;
    final formatVersion = decoded['format_version'];
    final schemaVersion = decoded['schema_version'];
    final vaultId = decoded['vault_id'];
    final createdAt = decoded['created_at_utc'];
    final shapeOk =
        formatVersion is int &&
        schemaVersion is int &&
        vaultId is String &&
        isValidUuidV7(vaultId) &&
        channel != null &&
        createdAt is String &&
        DateTime.tryParse(createdAt) != null &&
        formatVersion >= 1 &&
        schemaVersion >= 1;
    if (!shapeOk) {
      return VaultJsonProbe(
        kind: VaultJsonKind.invalid,
        json: decoded,
        channel: channel,
        formatVersion: formatVersion is int ? formatVersion : null,
        schemaVersion: schemaVersion is int ? schemaVersion : null,
        error: 'vault.json fields missing or of the wrong type',
      );
    }
    final kind = switch (formatVersion) {
      1 => VaultJsonKind.format1,
      fileVaultFormatVersion => VaultJsonKind.format2,
      _ => VaultJsonKind.newer,
    };
    return VaultJsonProbe(
      kind: kind,
      json: decoded,
      channel: channel,
      formatVersion: formatVersion,
      schemaVersion: schemaVersion,
    );
  }

  /// Loads a format 2 `vault.json` for opening. Throws [BlinkException] and
  /// writes nothing on every failure:
  /// - missing → `ioError` + `vault_json_missing`
  /// - invalid → `ioError` + `vault_json_invalid` (file is NOT renamed)
  /// - format 1 → `protocolMismatch` + `vault_format_1_requires_migration`
  /// - newer format / schema → `protocolMismatch` + `vault_requires_newer_blink`
  /// - other channel → `channelMismatch`
  static Future<FileVaultMeta> load(
    File vaultJson, {
    required BlinkChannel expectedChannel,
  }) async {
    final probe = await FileVaultMetaStore.probe(vaultJson);
    switch (probe.kind) {
      case VaultJsonKind.missing:
        throw _error(
          BlinkErrorCode.ioError,
          FileVaultDiagnosticCodes.vaultJsonMissing,
          'vault.json not found; use FileVault.create for a new vault',
        );
      case VaultJsonKind.invalid:
        throw _error(
          BlinkErrorCode.ioError,
          FileVaultDiagnosticCodes.vaultJsonInvalid,
          'vault.json is invalid (${probe.error}); left untouched',
        );
      case VaultJsonKind.format1:
        throw _error(
          BlinkErrorCode.protocolMismatch,
          FileVaultDiagnosticCodes.format1RequiresMigration,
          'Vault is format 1; migrate it before opening as a file-native vault',
        );
      case VaultJsonKind.newer:
        throw _error(
          BlinkErrorCode.protocolMismatch,
          FileVaultDiagnosticCodes.requiresNewerBlink,
          'Vault requires a newer BLINK (format=${probe.formatVersion})',
        );
      case VaultJsonKind.format2:
        break;
    }
    final json = probe.json!;
    final schemaVersion = probe.schemaVersion!;
    if (schemaVersion > fileVaultSchemaVersion) {
      throw _error(
        BlinkErrorCode.protocolMismatch,
        FileVaultDiagnosticCodes.requiresNewerBlink,
        'Vault requires a newer BLINK (schema=$schemaVersion)',
      );
    }
    if (schemaVersion < fileVaultSchemaVersion) {
      throw _error(
        BlinkErrorCode.ioError,
        FileVaultDiagnosticCodes.vaultJsonInvalid,
        'format 2 vault.json has schema_version $schemaVersion < '
        '$fileVaultSchemaVersion; left untouched',
      );
    }
    final channel = probe.channel!;
    if (channel != expectedChannel) {
      throw BlinkException(
        code: BlinkErrorCode.channelMismatch,
        message:
            'Vault channel "${channel.wireValue}" does not match expected '
            'channel "${expectedChannel.wireValue}"',
      );
    }
    return FileVaultMeta(
      formatVersion: probe.formatVersion!,
      schemaVersion: schemaVersion,
      vaultId: json['vault_id']! as String,
      channel: channel,
      createdAtUtc: DateTime.parse(json['created_at_utc']! as String).toUtc(),
      extra: <String, Object?>{
        for (final entry in json.entries)
          if (!_requiredKeys.contains(entry.key)) entry.key: entry.value,
      },
    );
  }

  /// Encodes [meta] as pretty JSON (no BOM, trailing newline) after verifying
  /// that the format 1 reader would reject it with `protocol_mismatch`.
  static String encode(FileVaultMeta meta) {
    final text =
        '${const JsonEncoder.withIndent('  ').convert(meta.toJson())}\n';
    assertLegacyVaultJsonGuardCompatible(text);
    return text;
  }

  /// Atomically writes [meta] to [vaultJson] (`.blink-tmp` → flush → rename).
  static Future<void> write(File vaultJson, FileVaultMeta meta) async {
    await writeStringAtomically(vaultJson, encode(meta));
  }

  /// Replays the format 1 `VaultManager` `vault.json` checks on [encoded] and
  /// throws [StateError] unless an old build would stably refuse it with
  /// `protocol_mismatch` (never "corrupt → rename → create empty vault", R1).
  static void assertLegacyVaultJsonGuardCompatible(String encoded) {
    if (encoded.startsWith('\uFEFF')) {
      throw StateError('vault.json must not start with a BOM');
    }
    final decoded = jsonDecode(encoded);
    if (decoded is! Map<String, Object?>) {
      throw StateError('vault.json root must be an object');
    }
    final formatVersion = decoded['format_version'];
    final schemaVersion = decoded['schema_version'];
    final vaultId = decoded['vault_id'];
    final rawChannel = decoded['channel'];
    final rawCreatedAt = decoded['created_at_utc'];
    // Mirrors VaultManager._loadOrCreateVaultMetadata type checks: any failure
    // here would make an old build rename vault.json and create an empty vault.
    if (formatVersion is! int ||
        schemaVersion is! int ||
        vaultId is! String ||
        !isValidUuidV7(vaultId) ||
        rawChannel is! String ||
        rawCreatedAt is! String) {
      throw StateError('vault.json would be treated as corrupt by format 1');
    }
    if (BlinkChannel.tryParse(rawChannel) == null) {
      throw StateError('vault.json channel unknown to format 1');
    }
    if (DateTime.tryParse(rawCreatedAt) == null) {
      throw StateError('vault.json created_at_utc unparseable by format 1');
    }
    if (formatVersion <= currentVaultFormatVersion) {
      throw StateError(
        'format_version $formatVersion would be opened by a format 1 build',
      );
    }
  }

  static BlinkException _error(
    BlinkErrorCode code,
    String diagnostic,
    String message,
  ) => BlinkException(
    code: code,
    message: message,
    diagnostics: <BlinkDiagnostic>[
      BlinkDiagnostic(code: diagnostic, message: message, path: 'vault.json'),
    ],
  );
}
