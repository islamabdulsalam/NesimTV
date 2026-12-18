import 'dart:convert';
import 'package:http/http.dart' as http;
import 'tv_catalog_aggregator.dart';

/// Adapter for an explicitly authorized, normalized HTTPS catalog endpoint.
/// No provider credentials or endpoints are embedded in the application.
class HttpTvCatalogAdapter implements TvCatalogAdapter {
  HttpTvCatalogAdapter({required this.source, required this.endpoint, required this.client});
  @override
  final String source;
  final Uri endpoint;
  final http.Client client;

  @override
  Future<List<TvCatalogEntry>> fetchCatalog() async {
    if (endpoint.scheme != 'https' || endpoint.host.isEmpty || endpoint.userInfo.isNotEmpty) {
      throw ArgumentError('HTTPS catalog endpoint required');
    }
    final response = await client.get(endpoint, headers: {'Accept': 'application/json'})
        .timeout(const Duration(seconds: 25));
    if (response.statusCode != 200) {
      throw StateError('Catalog HTTP ${response.statusCode}');
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    final rows = decoded is List ? decoded : (decoded as Map)['channels'] as List;
    return rows.map<TvCatalogEntry>((raw) {
      final row = Map<String, dynamic>.from(raw as Map);
      final id = row['id'].toString();
      final name = row['name'] as String;
      if (row['id'] == null || id.trim().isEmpty || name.trim().isEmpty) {
        throw const FormatException('Missing channel identity');
      }
      final servers = (row['servers'] as List? ?? []).map<TvCatalogServer>((rawServer) {
        final s = Map<String, dynamic>.from(rawServer as Map);
        final url = Uri.parse(s['url'] as String);
        if (!['http', 'https'].contains(url.scheme) || url.host.isEmpty || s['id'] == null) {
          throw const FormatException('Invalid server');
        }
        return TvCatalogServer(source, s['id'].toString(), url.toString(),
          headers: Map<String, String>.from(s['headers'] as Map? ?? {}));
      }).toList();
      return TvCatalogEntry(source: source, id: id, name: name,
        logo: row['logo'] as String? ?? '', canonicalId: row['canonical_id'] as String?,
        packages: List<String>.from(row['packages'] as List? ?? []), servers: servers);
    }).toList();
  }
}
