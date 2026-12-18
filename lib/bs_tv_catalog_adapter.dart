import 'dart:convert';
import 'package:http/http.dart' as http;
import 'tv_catalog_aggregator.dart';

class BsTvCatalogAdapter implements TvCatalogAdapter {
  BsTvCatalogAdapter(this.client);
  final http.Client client;
  @override
  String get source => 'BS';
  Future<List<dynamic>> _load(String method) async {
    final response = await client.post(Uri.parse('https://albashatv.site/api.php'),
      headers: {'Accept': 'application/json, text/plain, */*'},
      body: {'method': method, 'event': 'view'}).timeout(const Duration(seconds: 25));
    if (response.statusCode != 200) throw StateError('BS HTTP ${response.statusCode}');
    return jsonDecode(utf8.decode(response.bodyBytes)) as List;
  }
  @override
  Future<List<TvCatalogEntry>> fetchCatalog() async {
    final categories = await _load('o2');
    final channels = await _load('o6');
    final names = <String, String>{};
    for (final item in categories.whereType<Map>()) {
      final name = (item['group_title'] ?? '').toString().trim();
      if (name.isNotEmpty) names[name.toLowerCase()] = name;
    }
    final result = <TvCatalogEntry>[];
    for (final item in channels.whereType<Map>()) {
      final id = (item['id'] ?? '').toString();
      final name = (item['name'] ?? '').toString().trim();
      final url = Uri.tryParse((item['url'] ?? '').toString().trim());
      if (id.isEmpty || name.isEmpty || url == null || url.host.isEmpty ||
          !['http','https'].contains(url.scheme)) continue;
      if ((item['om'] ?? '').toString().isNotEmpty) continue;
      final group = (item['group_title'] ?? '').toString().trim();
      final headers = <String,String>{};
      for (final pair in {'user_agent':'User-Agent','refrens':'Referer','origin':'Origin'}.entries) {
        final value = (item[pair.key] ?? '').toString().trim();
        if (value.isNotEmpty) headers[pair.value] = value;
      }
      result.add(TvCatalogEntry(source: source, id: id, name: name,
        logo: (item['logo'] ?? '').toString(),
        packages: [if (group.isNotEmpty) names[group.toLowerCase()] ?? group],
        servers: [TvCatalogServer(source,id,url.toString(),headers:headers)]));
    }
    return result;
  }
}
