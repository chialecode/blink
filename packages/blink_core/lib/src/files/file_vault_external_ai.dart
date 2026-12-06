import 'package:blink_sanitizer/blink_sanitizer.dart';

import '../bfm/bfm_engine.dart';
import '../errors/blink_error.dart';
import '../models/blink_models.dart';
import 'file_link_service.dart';
import 'file_vault_derivation_models.dart';
import 'file_vault_models.dart';
import 'file_vault_repository.dart';
import 'file_vault_search.dart';

/// Compile-time `INV-01` & `INV-03` firewall for format 2 external CLI/MCP AI
/// readers (`docs/design/file-vault.md` §7 & §8).
///
/// Exposes ZERO file-mutation methods (`INV-01`). Under default
/// [PrivacyScope.normalOnly], queries exclusively `v_normal_*` views &
/// `fts_normal`, returns `null` (or opaque [BlinkErrorCode.notFound]) for
/// private files (0-byte leakage), and redacts cross-privacy references inside
/// returned normal Markdown files.
abstract interface class FileVaultExternalAiRepository {
  PrivacyScope get scope;

  /// Returns `null` when missing OR when target is private under `normalOnly`.
  VaultFileRecord? getFile(String fileId);

  /// Throws opaque [BlinkErrorCode.notFound] when missing OR private under `normalOnly`.
  VaultFileRecord requireFile(String fileId);

  /// Reads textual content with cross-privacy references redacted under `normalOnly`.
  Future<String> readFileText(String fileId);

  List<VaultFileRecord> listFiles({
    FileVaultMode mode = FileVaultMode.files,
    String? folderPrefix,
    int? limit,
    int offset = 0,
  });

  List<DerivedFileTask> listTasks({
    List<TaskStatus>? statuses,
    String? focusDate,
    String? fileId,
  });

  Map<String, int> listTagCounts();

  List<FileLinkRecord> listOutgoingLinks(String sourceFileId);

  List<FileLinkRecord> listBacklinks(String targetFileId);

  List<BfmHeading> listHeadings(String fileId);

  Future<List<FileSearchHit>> search(
    String query, {
    List<String>? docKinds,
    FileVaultMode? mode,
    bool includeExcluded = false,
    int limit = 20,
  });
}

/// View-enforced implementation of [FileVaultExternalAiRepository].
final class DefaultFileVaultExternalAiRepository
    implements FileVaultExternalAiRepository {
  DefaultFileVaultExternalAiRepository({
    required this.scope,
    required this.db,
    required this.repository,
    required this.links,
    required this.searchService,
    required this.bfm,
  });

  @override
  final PrivacyScope scope;

  final MainDbProvider db;
  final FileVaultRepository repository;
  final FileLinkService links;
  final FileVaultSearchService searchService;
  final BfmEngine bfm;

  @override
  VaultFileRecord? getFile(String fileId) =>
      repository.getFile(fileId, scope: scope);

  @override
  VaultFileRecord requireFile(String fileId) =>
      repository.requireFile(fileId, scope: scope);

  @override
  Future<String> readFileText(String fileId) async {
    final record = requireFile(fileId);
    final rawText = await repository.readFileText(fileId, scope: scope);
    if (scope != PrivacyScope.normalOnly ||
        record.kind != VaultFileKind.markdown) {
      return rawText;
    }
    return _redactPrivateReferencesInFile(record, rawText);
  }

  @override
  List<VaultFileRecord> listFiles({
    FileVaultMode mode = FileVaultMode.files,
    String? folderPrefix,
    int? limit,
    int offset = 0,
  }) => repository.listFiles(
    mode: mode,
    folderPrefix: folderPrefix,
    scope: scope,
    limit: limit,
    offset: offset,
  );

  @override
  List<DerivedFileTask> listTasks({
    List<TaskStatus>? statuses,
    String? focusDate,
    String? fileId,
  }) => repository.listTasks(
    statuses: statuses,
    focusDate: focusDate,
    fileId: fileId,
    scope: scope,
  );

  @override
  Map<String, int> listTagCounts() => repository.listTagCounts(scope: scope);

  @override
  List<FileLinkRecord> listOutgoingLinks(String sourceFileId) {
    if (getFile(sourceFileId) == null) {
      return const <FileLinkRecord>[];
    }
    return links.listOutgoingLinks(sourceFileId, scope: scope);
  }

  @override
  List<FileLinkRecord> listBacklinks(String targetFileId) {
    if (getFile(targetFileId) == null) {
      return const <FileLinkRecord>[];
    }
    return links.listBacklinks(targetFileId, scope: scope);
  }

  @override
  List<BfmHeading> listHeadings(String fileId) {
    if (getFile(fileId) == null) {
      return const <BfmHeading>[];
    }
    return repository.listHeadings(fileId, scope: scope);
  }

  @override
  Future<List<FileSearchHit>> search(
    String query, {
    List<String>? docKinds,
    FileVaultMode? mode,
    bool includeExcluded = false,
    int limit = 20,
  }) => searchService.search(
    query,
    scope: scope,
    docKinds: docKinds,
    mode: mode,
    includeExcluded: includeExcluded,
    limit: limit,
  );

  String _redactPrivateReferencesInFile(VaultFileRecord file, String rawText) {
    final privateFileIds = db()
        .select(
          "SELECT file_id FROM file_privacy WHERE privacy_level = 'private'",
        )
        .map((r) => r['file_id'] as String)
        .toSet();
    if (privateFileIds.isEmpty) {
      return rawText;
    }

    final snapshot = links.buildLookupSnapshot();
    final extracted = bfm.extractForIndex(rawText);
    final spansToRedact = <(int, int)>[];
    for (final occ in extracted.linkOccurrences) {
      final res = links.resolveOccurrence(
        occ,
        sourceRelPath: file.relPath,
        snapshot: snapshot,
      );
      final targetsPrivate =
          (res.targetFileId != null &&
              privateFileIds.contains(res.targetFileId)) ||
          res.candidateFileIds.any(privateFileIds.contains);
      if (targetsPrivate) {
        spansToRedact.add((occ.startOffset, occ.endOffset));
      }
    }
    if (spansToRedact.isEmpty) {
      return rawText;
    }
    // Merge overlapping / nested spans (e.g. a private image nested inside a
    // link to a private note) before applying right-to-left replacements.
    spansToRedact.sort((a, b) {
      final cmp = a.$1.compareTo(b.$1);
      return cmp != 0 ? cmp : b.$2.compareTo(a.$2);
    });
    final merged = <(int, int)>[];
    for (final span in spansToRedact) {
      if (merged.isEmpty || span.$1 > merged.last.$2) {
        merged.add(span);
      } else if (span.$2 > merged.last.$2) {
        merged[merged.length - 1] = (merged.last.$1, span.$2);
      }
    }
    var out = rawText;
    for (var i = merged.length - 1; i >= 0; i--) {
      final (start, end) = merged[i];
      out = out.replaceRange(start, end, '[private-ref]');
    }
    return out;
  }
}
