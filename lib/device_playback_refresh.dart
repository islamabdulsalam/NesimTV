import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'admin_auth_service.dart';
import 'content_page_import_service.dart';

/// Foreground admin-only fallback for public, directly accessible media.
/// No cookies, authentication tokens, DRM or protected player extraction.
class DevicePlaybackRefresh {
  static const _agent =
      'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36';

  static Uri? _publicUri(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.userInfo.isNotEmpty || uri.host.isEmpty ||
        (uri.port != 80 && uri.port != 443)) return null;
    final host = uri.host.toLowerCase();
    if (!host.contains('.') || host.contains(':') ||
        RegExp(r'^[0-9.]+$').hasMatch(host) ||
        host.endsWith('.local') || host.endsWith('.localhost') ||
        host.endsWith('.internal') || host.endsWith('.lan')) return null;
    return uri;
  }

  static Future<bool> _probe(String url, String referer) async {
    var uri = _publicUri(url);
    if (uri == null || _publicUri(referer) == null) return false;
    final client = http.Client();
    try {
      for (var hop = 0; hop < 4; hop++) {
        final request = http.Request('GET', uri!)
          ..followRedirects = false
          ..headers.addAll({
            'User-Agent': _agent,
            'Referer': referer,
            'Accept': '*/*',
            'Range': 'bytes=0-1023',
          });
        final response = await client.send(request)
            .timeout(const Duration(seconds: 8));
        if (response.statusCode >= 300 && response.statusCode < 400) {
          final location = response.headers['location'];
          await response.stream.listen((_) {}).cancel();
          if (location == null) return false;
          uri = _publicUri(uri!.resolve(location).toString());
          if (uri == null) return false;
          continue;
        }
        if (response.statusCode != 200 && response.statusCode != 206) return false;
        final bytes = <int>[];
        await response.stream.takeWhile((chunk) {
          bytes.addAll(chunk.take(1024 - bytes.length));
          return bytes.length < 1024;
        }).drain<void>().timeout(const Duration(seconds: 5));
        if (bytes.length < 12) return false;
        final prefix = utf8.decode(bytes, allowMalformed: true).trimLeft();
        final type = (response.headers['content-type'] ?? '').toLowerCase();
        if (type.contains('text/html') || prefix.startsWith('<!DOCTYPE html') ||
            prefix.toLowerCase().startsWith('<html')) return false;
        // Require a recognizable container signature, not a successful HTTP
        // status or a filename. Manifest-only responses are not accepted.
        return (bytes[4] == 0x66 && bytes[5] == 0x74 &&
                bytes[6] == 0x79 && bytes[7] == 0x70) ||
            (bytes[0] == 0x1a && bytes[1] == 0x45 &&
                bytes[2] == 0xdf && bytes[3] == 0xa3) ||
            (bytes[0] == 0x47 && bytes.length > 376 &&
                bytes[188] == 0x47 && bytes[376] == 0x47);
      }
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
    return false;
  }

  static Future<int> refresh(String type, String id) async {
    if (!AuthService.isAdmin || !AuthService.isLoggedIn ||
        (type != 'movie' && type != 'episode')) return 0;
    final table = type == 'movie' ? 'movies' : 'episodes';
    final row = await AuthService.client.from(table)
        .select('source_page_url,is_published').eq('id', id).maybeSingle();
    final source = row?['source_page_url']?.toString() ?? '';
    if (row?['is_published'] != true || _publicUri(source) == null) return 0;
    final metadata = await ContentPageImportService.inspect(source)
        .timeout(const Duration(seconds: 35));
    final raw = metadata['stream_sources'];
    if (raw is! List) return 0;
    final candidates = <String, String>{};
    final media = <Map>[...raw.whereType<Map>()];
    final sourceUri = _publicUri(source)!;
    final publicPages = raw.whereType<Map>().where((entry) {
      final page = _publicUri(entry['url']?.toString() ?? '');
      return entry['kind'] == 'player_page' && page != null &&
          page.host == sourceUri.host;
    }).take(3);
    for (final page in publicPages) {
      try {
        media.addAll(await ContentPageImportService.inspectPublicMediaPage(
          page['url'].toString(),
        ).timeout(const Duration(seconds: 12)));
      } catch (_) {
        // No direct media on this publicly accessible page.
      }
    }
    for (final entry in media) {
      if (entry['kind'] != 'media') continue;
      final url = entry['url']?.toString() ?? '';
      final referer = entry['referer']?.toString() ?? source;
      if (_publicUri(url) == null || _publicUri(referer) == null) continue;
      candidates.putIfAbsent(url, () => referer);
      if (candidates.length >= 12) break;
    }
    final entries = candidates.entries.toList();
    final verified = <Map<String, dynamic>>[];
    for (var i = 0; i < entries.length && verified.length < 3; i += 3) {
      final batch = entries.skip(i).take(3).toList();
      final result = await Future.wait(batch.map((e) => _probe(e.key, e.value)));
      for (var j = 0; j < batch.length && verified.length < 3; j++) {
        if (result[j]) verified.add({
          'stream_url': batch[j].key,
          'referer': batch[j].value,
        });
      }
    }
    if (verified.isEmpty || !AuthService.isAdmin) return 0;
    final saved = await AuthService.client.rpc(
      'sham_admin_save_device_verified_servers',
      params: {
        'p_type': type,
        'p_content_id': id,
        'p_source_page': source,
        'p_servers': verified,
      },
    );
    return saved is List ? saved.length : 0;
  }
}
