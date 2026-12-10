
import 'dart:convert';
import 'package:http/http.dart' as http;

class SupabaseService {
  static const String projectUrl = String.fromEnvironment('SUPABASE_URL');

  static const String publishableKey = String.fromEnvironment('SUPABASE_PUBLISHABLE_KEY');

  static void _requireBackend() {
    if (projectUrl.isEmpty || publishableKey.isEmpty) {
      throw StateError('SHAM TV backend is not connected. Configure SUPABASE_URL and SUPABASE_PUBLISHABLE_KEY.');
    }
  }

  static Future<List<Map<String, dynamic>>> _getData(
    String table, {
    int? limit,
  }) async {
    _requireBackend();
    final uri = Uri.parse(
      '$projectUrl/rest/v1/$table',
    ).replace(
      queryParameters: {
        'select': '*',
        'is_published': 'eq.true',
        'order': 'created_at.desc',
        if (limit != null) 'limit': limit.toString(),
      },
    );

    final response = await http.get(
      uri,
      headers: {
        'apikey': publishableKey,
        'Authorization': 'Bearer $publishableKey',
        'Accept': 'application/json',
      },
    ).timeout(const Duration(seconds: 12));

    if (response.statusCode != 200) {
      throw Exception(
        'Supabase error: ${response.statusCode} ${response.body}',
      );
    }

    final List<dynamic> data =
        jsonDecode(response.body);

    return data
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }


  static Future<List<Map<String, dynamic>>> _getRows(
    String table,
    Map<String, String> filters,
  ) async {
    _requireBackend();
    final uri = Uri.parse('$projectUrl/rest/v1/$table').replace(
      queryParameters: {
        'select': '*',
        ...filters,
      },
    );

    final response = await http.get(
      uri,
      headers: {
        'apikey': publishableKey,
        'Authorization': 'Bearer $publishableKey',
        'Accept': 'application/json',
      },
    ).timeout(const Duration(seconds: 12));

    if (response.statusCode != 200) {
      throw Exception(
        'Supabase error: ${response.statusCode} ${response.body}',
      );
    }

    final List<dynamic> data = jsonDecode(response.body);
    return data
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  static Future<List<Map<String, dynamic>>> getSeasons(
    String seriesId,
  ) {
    return _getRows('seasons', {
      'series_id': 'eq.$seriesId',
      'order': 'season_number.asc',
    });
  }

  static Future<List<Map<String, dynamic>>> getEpisodes(
    String seasonId,
  ) {
    return _getRows('episodes', {
      'season_id': 'eq.$seasonId',
      'is_published': 'eq.true',
      'order': 'episode_number.asc',
    });
  }

  static Future<List<Map<String, dynamic>>> getPlaybackServers({
    required String contentType,
    required String contentId,
  }) {
    final String foreignKey;
    switch (contentType) {
      case 'movie':
        foreignKey = 'movie_id';
        break;
      case 'episode':
        foreignKey = 'episode_id';
        break;
      case 'channel':
        foreignKey = 'channel_id';
        break;
      default:
        throw ArgumentError.value(
          contentType,
          'contentType',
          'يجب أن تكون movie أو episode أو channel',
        );
    }

    return _getRows('playback_servers', {
      foreignKey: 'eq.$contentId',
      'is_active': 'eq.true',
      'order': 'sort_order.asc,created_at.asc',
    });
  }

  static Future<List<Map<String, dynamic>>> getLiveMatches() {
    return _getRows('live_matches', {
      'is_visible': 'eq.true',
      'order': 'kickoff_at.asc',
      'limit': '250',
    });
  }

  static Future<List<Map<String, dynamic>>> getLiveMatchServers(String matchId) {
    return _getRows('live_match_servers', {
      'match_id': 'eq.$matchId',
      'is_active': 'eq.true',
      'order': 'sort_order.asc,created_at.asc',
      'limit': '30',
    });
  }

  static Future<List<Map<String, dynamic>>> getMovies({int? limit}) {
    return _getData('movies', limit: limit);
  }

  static Future<List<Map<String, dynamic>>> getSeries({int? limit}) {
    return _getData('series', limit: limit);
  }

  static Future<List<Map<String, dynamic>>> getChannels({int? limit}) {
    return _getData('channels', limit: limit);
  }
}
// ShamTV - آخر تحديث: 21-11-2026
// تمت إضافة جلب المواسم والحلقات وسيرفرات التشغيل من Supabase.
// ShamTV - آخر تعديل: تحديد مهلة 12 ثانية لطلبات واجهة المحتوى حتى لا تبقى الواجهات معلقة عند ضعف الشبكة | التاريخ والوقت: 22/11/2026، 01:00 بتوقيت تركيا.
