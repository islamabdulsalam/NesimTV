/// Source-neutral catalog aggregation. Adapters supply authorized catalog data.
class TvCatalogEntry {
  const TvCatalogEntry({required this.source, required this.id, required this.name,
    this.logo = '', this.canonicalId, this.packages = const [], this.servers = const []});
  final String source, id, name, logo;
  final String? canonicalId;
  final List<String> packages;
  final List<TvCatalogServer> servers;
}
class TvCatalogServer {
  const TvCatalogServer(this.source, this.id, this.url, {this.headers = const {}});
  final String source, id, url;
  final Map<String, String> headers;
}
abstract class TvCatalogAdapter {
  String get source;
  Future<List<TvCatalogEntry>> fetchCatalog();
}
class TvCatalogGroup {
  TvCatalogGroup(this.key);
  final String key;
  final List<TvCatalogEntry> entries = [];
  Set<String> get packages => entries.expand((e) => e.packages).toSet();
  List<TvCatalogServer> get servers {
    final result = <String, TvCatalogServer>{};
    for (final entry in entries) {
      for (final server in entry.servers) {
        result['${server.source}:${server.id}'] = server;
      }
    }
    return result.values.toList();
  }
}
class TvCatalogAggregator {
  final Map<String, List<TvCatalogEntry>> _cache = {};
  final Map<String, String> errors = {};
  Future<void> refresh(TvCatalogAdapter adapter) async {
    try {
      final rows = await adapter.fetchCatalog();
      if (rows.isEmpty || rows.any((e) => e.source != adapter.source || e.id.isEmpty)) {
        throw StateError('Invalid or empty catalog');
      }
      _cache[adapter.source] = List.unmodifiable(rows);
      errors.remove(adapter.source);
    } catch (e) {
      errors[adapter.source] = e.toString();
    }
  }
  List<TvCatalogGroup> groups(Set<String> enabledSources) {
    final result = <String, TvCatalogGroup>{};
    for (final source in enabledSources) {
      for (final entry in _cache[source] ?? const <TvCatalogEntry>[]) {
        final canonical = entry.canonicalId?.trim() ?? '';
        final key = canonical.isEmpty ? 'source:${entry.source}:${entry.id}' : 'canonical:$canonical';
        result.putIfAbsent(key, () => TvCatalogGroup(key)).entries.add(entry);
      }
    }
    return result.values.toList();
  }
}
