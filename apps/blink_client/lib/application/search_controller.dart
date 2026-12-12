import 'dart:async';

import 'package:blink_core/blink_core.dart';
import 'package:flutter/foundation.dart';

/// Live CJK FTS5 search controller backing the `Ctrl+K` search modal (`INV-02`).
class BlinkSearchController extends ChangeNotifier {
  BlinkSearchController({
    required this.fileVaultProvider,
    this.debounce = const Duration(milliseconds: 120),
  });

  final FileVault? Function() fileVaultProvider;
  final Duration debounce;

  String _query = '';
  PrivacyScope _scope = PrivacyScope.localWithPrivate;
  bool _includeExcludedScopes = false;
  List<FileSearchHit> _fileHits = const <FileSearchHit>[];
  bool _isSearching = false;
  String? _errorMessage;
  bool _isDisposed = false;
  int _searchEpoch = 0;
  Timer? _debounceTimer;

  String get query => _query;
  PrivacyScope get scope => _scope;
  bool get includeExcludedScopes => _includeExcludedScopes;
  List<FileSearchHit> get fileHits => _fileHits;
  bool get isSearching => _isSearching;
  String? get errorMessage => _errorMessage;

  bool get isFileVaultActive {
    final fv = fileVaultProvider();
    return fv != null && fv.isOpen;
  }

  void setQuery(String nextQuery) {
    _query = nextQuery;
    _debounceTimer?.cancel();
    if (nextQuery.trim().isEmpty) {
      _fileHits = const <FileSearchHit>[];
      _isSearching = false;
      _errorMessage = null;
      _safeNotify();
      return;
    }
    _isSearching = true;
    _safeNotify();
    _debounceTimer = Timer(debounce, () {
      unawaited(searchNow(nextQuery));
    });
  }

  void setScope(PrivacyScope nextScope) {
    if (_scope == nextScope) {
      return;
    }
    _scope = nextScope;
    _safeNotify();
    if (_query.trim().isNotEmpty) {
      unawaited(searchNow(_query));
    }
  }

  /// Toggles whether Layer 2 workspace meta docs and search-excluded directory
  /// scopes are included in full-text search (never bypasses
  /// [PrivacyScope.normalOnly], `INV-03`).
  void setIncludeExcludedScopes(bool include) {
    if (_includeExcludedScopes == include) {
      return;
    }
    _includeExcludedScopes = include;
    _safeNotify();
    if (_query.trim().isNotEmpty) {
      unawaited(searchNow(_query));
    }
  }

  void clear() {
    _debounceTimer?.cancel();
    _query = '';
    _fileHits = const <FileSearchHit>[];
    _isSearching = false;
    _errorMessage = null;
    _safeNotify();
  }

  Future<List<FileSearchHit>> searchNow(String rawQuery) async {
    _query = rawQuery;
    final trimmed = rawQuery.trim();
    if (trimmed.isEmpty) {
      _fileHits = const <FileSearchHit>[];
      _isSearching = false;
      _errorMessage = null;
      _safeNotify();
      return _fileHits;
    }

    final fileVault = fileVaultProvider();
    if (fileVault == null || !fileVault.isOpen) {
      _fileHits = const <FileSearchHit>[];
      _isSearching = false;
      _errorMessage = '数据文件夹尚未打开，暂时无法检索。';
      _safeNotify();
      return _fileHits;
    }

    final epoch = ++_searchEpoch;
    _isSearching = true;
    _errorMessage = null;
    _safeNotify();
    try {
      final results = await fileVault.search.search(
        trimmed,
        scope: _scope,
        includeExcluded: _includeExcludedScopes,
        limit: 50,
      );
      if (_isDisposed || epoch != _searchEpoch) {
        return _fileHits;
      }
      _fileHits = List<FileSearchHit>.unmodifiable(results);
      _errorMessage = null;
      return _fileHits;
    } catch (error) {
      if (_isDisposed || epoch != _searchEpoch) {
        return _fileHits;
      }
      _fileHits = const <FileSearchHit>[];
      _errorMessage = '检索失败：$error';
      return _fileHits;
    } finally {
      if (!_isDisposed && epoch == _searchEpoch) {
        _isSearching = false;
        _safeNotify();
      }
    }
  }

  void _safeNotify() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _debounceTimer?.cancel();
    super.dispose();
  }
}
