import 'echo_suppressor.dart';
import 'file_vault_layout.dart';
import 'file_vault_models.dart';
import 'path_rules.dart' as rules;
import 'vault_file_index.dart';

/// In-app recycle bin under `.blink/trash/<stamp>/<original rel path>`
/// (`docs/design/file-vault.md` §6 "删除", DEC-034: kept until restored,
/// purged, or the user confirms emptying).
///
/// OWNER: implementer C (#69). The interface and the constructor signature of
/// [DefaultTrashStore] are frozen; fill in the bodies.
///
/// Rules:
/// - [moveToTrash] renames (never copies+deletes) the file or folder into the
///   trash, registers `echo.expectAbsent` first, tombstones the affected
///   `vault_files` rows via [VaultFileIndex.markDeleted], and inserts a
///   `trash_items` row. Root `vault.json` and `.blink/**` are refused
///   (`invalidArgument`).
/// - [restore] moves back to the original path; if taken, appends ` (2)` via
///   `dedupeName` compared on [pathKey]; revives rows via
///   [VaultFileIndex.restore] (same `file_id`). Missing parent folders are
///   recreated.
/// - [purge] permanently deletes one trashed item; [emptyTrash] purges all
///   (UI must have confirmed twice). Purged rows keep `purged_at`.
abstract interface class TrashStore {
  Future<TrashItem> moveToTrash(
    String osRelPath, {
    TrashOrigin origin = TrashOrigin.app,
  });

  /// Returns the `os_rel_path` the item was restored to.
  Future<String> restore(String trashId);

  Future<void> purge(String trashId);

  /// Returns the number of purged items.
  Future<int> emptyTrash();

  /// Live (not restored, not purged) items, newest first.
  List<TrashItem> listItems();
}

final class DefaultTrashStore implements TrashStore {
  DefaultTrashStore({
    required this.layout,
    required this.db,
    required this.runWriteTx,
    required this.index,
    required this.echo,
    VaultPathTransform? pathKey,
    VaultClock? clock,
  }) : pathKey = pathKey ?? rules.canonicalKey,
       clock = clock ?? DateTime.now;

  final FileVaultLayout layout;
  final MainDbProvider db;
  final WriteTransactionRunner runWriteTx;
  final VaultFileIndex index;
  final EchoSuppressor echo;
  final VaultPathTransform pathKey;
  final VaultClock clock;

  @override
  Future<TrashItem> moveToTrash(
    String osRelPath, {
    TrashOrigin origin = TrashOrigin.app,
  }) {
    throw UnimplementedError('TrashStore.moveToTrash (owner: C)');
  }

  @override
  Future<String> restore(String trashId) {
    throw UnimplementedError('TrashStore.restore (owner: C)');
  }

  @override
  Future<void> purge(String trashId) {
    throw UnimplementedError('TrashStore.purge (owner: C)');
  }

  @override
  Future<int> emptyTrash() {
    throw UnimplementedError('TrashStore.emptyTrash (owner: C)');
  }

  @override
  List<TrashItem> listItems() {
    throw UnimplementedError('TrashStore.listItems (owner: C)');
  }
}
