import 'tv_catalog_aggregator.dart';

/// Hierarchical provider contract: categories first, channels on demand,
/// playback resolution only when a channel is selected.
class TvSourceNode {
  const TvSourceNode(this.id, this.name, {this.logo = '', this.hasChildren = false});
  final String id, name, logo;
  final bool hasChildren;
}

abstract class HierarchicalTvProvider {
  String get source;
  Future<List<TvSourceNode>> categories();
  Future<List<TvSourceNode>> children(String categoryId);
  Future<List<TvCatalogServer>> resolve(String channelId);
}

class HierarchicalTvBrowser {
  HierarchicalTvBrowser(this.provider);
  final HierarchicalTvProvider provider;
  final Map<String, List<TvSourceNode>> _pages = {};
  final Map<String, List<TvCatalogServer>> _streams = {};

  Future<List<TvSourceNode>> open([String? categoryId]) async {
    final key = categoryId == null ? 'root' : 'category:$categoryId';
    try {
      final rows = categoryId == null
          ? await provider.categories() : await provider.children(categoryId);
      if (rows.isEmpty) throw StateError('Empty category');
      return _pages[key] = List.unmodifiable(rows);
    } catch (_) {
      if (_pages.containsKey(key)) return _pages[key]!;
      rethrow;
    }
  }

  Future<List<TvCatalogServer>> play(String channelId) async {
    try {
      final rows = await provider.resolve(channelId);
      if (rows.isEmpty || rows.any((s) => s.source != provider.source)) {
        throw StateError('Invalid playback response');
      }
      return _streams[channelId] = List.unmodifiable(rows);
    } catch (_) {
      if (_streams.containsKey(channelId)) return _streams[channelId]!;
      rethrow;
    }
  }
}
