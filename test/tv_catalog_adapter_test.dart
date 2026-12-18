import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import '../lib/http_tv_catalog_adapter.dart';
import '../lib/tv_source_repository.dart';

void main() {
  test('authorized catalogs merge explicit identities and retain old data on failure', () async {
    final repo = TvSourceRepository();
    var fail = false;
    for (final code in ['OS', 'YS']) {
      final client = MockClient((request) async {
        if (fail) return http.Response('unavailable', 503);
        return http.Response(jsonEncode({'channels': [
          {'id': '1', 'name': 'Example', 'canonical_id': 'example',
           'packages': ['News'], 'servers': [
             {'id': '1', 'url': 'https://example.org/live.m3u8'}
           ]}
        ]}), 200);
      });
      repo.register(HttpTvCatalogAdapter(source: code,
        endpoint: Uri.parse('https://example.org/catalog'), client: client));
      repo.setEnabled(code, true);
    }
    await repo.refreshEnabled();
    expect(repo.channels(), hasLength(1));
    expect(repo.channels().single.servers, hasLength(2));
    fail = true;
    await repo.refreshEnabled();
    expect(repo.channels().single.servers, hasLength(2));
    expect(repo.aggregator.errors, hasLength(2));
    repo.setEnabled('OS', false);
    expect(repo.channels().single.servers, hasLength(1));
    expect(TvSourceRepository.supported.contains('OR'), isFalse);
  });
}
