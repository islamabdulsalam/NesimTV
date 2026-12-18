import 'tv_catalog_aggregator.dart';

/// Independent adapters are registered by source code. No implicit fallback.
class TvSourceRepository {
  TvSourceRepository({TvCatalogAggregator? aggregator})
      : aggregator = aggregator ?? TvCatalogAggregator();
  final TvCatalogAggregator aggregator;
  static const supported = {'OS','YS','ED','GN','DR','AY','BS','FK','AE'};
  final Map<String, TvCatalogAdapter> _adapters = {};
  final Set<String> _enabled = {};
  final Set<String> _busy = {};
  Set<String> get enabled => Set.unmodifiable(_enabled);
  Set<String> get configured => Set.unmodifiable(_adapters.keys);
  void register(TvCatalogAdapter adapter) {
    if (!supported.contains(adapter.source)) {
      throw ArgumentError('Unsupported source');
    }
    _adapters[adapter.source] = adapter;
  }
  void setEnabled(String source, bool enabled) {
    if (!supported.contains(source)) throw ArgumentError('Unsupported source');
    if (enabled) {
      if (!_adapters.containsKey(source)) throw StateError('Source not configured');
      _enabled.add(source);
    } else {
      _enabled.remove(source);
    }
  }
  Future<void> refresh(String source) async {
    final adapter = _adapters[source];
    if (adapter == null || !_enabled.contains(source)) {
      throw StateError('Source not enabled or configured');
    }
    if (!_busy.add(source)) return;
    try {
      await aggregator.refresh(adapter);
    } finally {
      _busy.remove(source);
    }
  }
  Future<void> refreshEnabled() async {
    await Future.wait(_enabled.toList().map(refresh));
  }
  List<TvCatalogGroup> channels({String? source, String? package}) {
    final selected = source == null ? _enabled : _enabled.intersection({source});
    final groups = aggregator.groups(selected);
    return package == null ? groups : groups.where((g) => g.packages.contains(package)).toList();
  }
  Set<String> packages({String? source}) =>
      channels(source: source).expand((g) => g.packages).toSet();
}

/// Adapter for a provider that exposes a permitted normalized catalog.
class CallbackTvSourceAdapter implements TvCatalogAdapter {
  CallbackTvSourceAdapter(this.source, this.loader);
  @override
  final String source;
  final Future<List<TvCatalogEntry>> Function() loader;
  @override
  Future<List<TvCatalogEntry>> fetchCatalog() => loader();
}
