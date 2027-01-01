import 'content_page_import_service.dart';

import 'dart:convert';
import 'package:http/http.dart' as http;

// Shared catalogue grouping: similar items remain separate records but display as one selectable collection.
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
  ) async {
    final rows=<Map<String,dynamic>>[];
    while(true){
      final page=await _getRows('episodes', {
        'season_id': 'eq.$seasonId','is_published':'eq.true',
        'order':'episode_number.asc,id.asc','offset':rows.length.toString(),'limit':'500'
      });
      rows.addAll(page);
      if(page.length<500) return rows;
    }
  }

  static Map<String,dynamic> playbackRow(Map<String,dynamic> row){
    final uri=Uri.tryParse(row['stream_url']?.toString()??'');
    if(uri?.host!='xtream.invalid'||row['id']==null||uri!.pathSegments.length!=3)return row;
    final extension=uri.pathSegments.last.split('.').last;
    return {...row,'stream_url':'$projectUrl/functions/v1/sham-stream/${row['id']}.$extension'};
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
    }).then((rows) async {
      rows=rows.map(playbackRow).toList();
      // Movie and episode servers always use sequential S labels.
      // Live-channel labels remain quality-specific and untouched.
      if (contentType != 'movie' && contentType != 'episode') return rows;
      rows=await ContentPageImportService.expandMySeed(rows);
      return [
        for (var i = 0; i < rows.length; i++)
          {...rows[i], 'server_name': 'S' + (i + 1).toString()},
      ];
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

  static Future<List<Map<String, dynamic>>> _getSimilarContentGroups() async {
    try {
      final rows = await _getRows('app_settings', {
        'setting_key': 'eq.similar_content_groups',
      });
      if (rows.isEmpty) return [];
      final raw = rows.first['setting_value'];
      final value = raw is Map
          ? Map<String, dynamic>.from(raw)
          : raw is String && raw.trim().isNotEmpty
              ? Map<String, dynamic>.from(jsonDecode(raw) as Map)
              : <String, dynamic>{};
      return (value['groups'] as List? ?? const [])
          .whereType<Map>()
          .map((group) => Map<String, dynamic>.from(group))
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<List<Map<String, dynamic>>> _getGroupedContent(
    String table,
    String contentType, {
    int? limit,
  }) async {
    final records = await _getData(table, limit: limit);
    return groupForSearch(records, contentType, limit: limit, fetchMissing: true);
  }

  static Iterable<Map<String, dynamic>> searchMembers(Map<String, dynamic> item) sync* {
    yield item;
    final members = item['_similarGroupMembers'];
    if (members is List) yield* members.whereType<Map<String, dynamic>>();
  }

  static Future<List<Map<String, dynamic>>> groupForSearch(
    List<Map<String, dynamic>> records, String contentType, {
    int? limit, bool fetchMissing = false, List<Map<String, dynamic>>? groupData,
  }) async {
    final table = contentType == 'movie' ? 'movies' : 'series';
    final groups = (groupData ?? await _getSimilarContentGroups())
        .where((group) => group['content_type']?.toString() == contentType)
        .toList();
    if (groups.isEmpty) return records;
    final byId = <String, Map<String, dynamic>>{
      for (final record in records)
        if (record['id'] != null) record['id'].toString(): record,
    };
    final groupedIds = <String>{};
    final groupCards = <Map<String, dynamic>>[];
    for (final group in groups) {
      final members = (group['members'] as List? ?? const [])
          .whereType<Map>()
          .map((member) => Map<String, dynamic>.from(member))
          .toList()
        ..sort((a, b) => ((a['order'] as num?)?.toInt() ?? 0)
            .compareTo((b['order'] as num?)?.toInt() ?? 0));
      final ids = members.map((member) => member['id']?.toString() ?? '')
          .where((id) => id.isNotEmpty).toList();
      if (ids.length < 2) continue;
      final missing = ids.where((id) => !byId.containsKey(id)).toList();
      if (fetchMissing && missing.isNotEmpty) {
        try {
          final fetched = await _getRows(table, {
            'id': 'in.(${missing.join(',')})',
            'is_published': 'eq.true',
          });
          for (final row in fetched) {
            final id = row['id']?.toString() ?? '';
            if (id.isNotEmpty) byId[id] = row;
          }
        } catch (_) {}
      }
      final resolvedMembers = <Map<String, dynamic>>[];
      for (final member in members) {
        final id = member['id']?.toString() ?? '';
        final record = byId[id];
        if (record == null) continue;
        resolvedMembers.add({
          ...record,
          '_groupLabel': member['label']?.toString() ?? '',
          '_groupOrder': member['order'] ?? resolvedMembers.length + 1,
        });
      }
      if (resolvedMembers.length < 2) continue;
      final primaryId = group['primary_id']?.toString() ?? ids.first;
      final primary = byId[primaryId] ?? resolvedMembers.first;
      final newestDate = resolvedMembers
          .map((member) => member['created_at']?.toString() ?? '')
          .fold<String>('', (a, b) => b.compareTo(a) > 0 ? b : a);
      for (final member in resolvedMembers) {
        groupedIds.add(member['id'].toString());
      }
      groupCards.add({
        ...primary,
        'id': 'similar-group:${group['id']}',
        'title': group['title']?.toString() ?? primary['title'],
        'poster_url': group['poster_url']?.toString().trim().isNotEmpty == true
            ? group['poster_url'] : primary['poster_url'],
        'created_at': newestDate.isEmpty ? primary['created_at'] : newestDate,
        '_isSimilarGroup': true,
        '_similarGroupType': contentType,
        '_similarGroupMembers': resolvedMembers,
      });
    }
    final result = <Map<String, dynamic>>[
      ...records.where((record) => !groupedIds.contains(record['id']?.toString())),
      ...groupCards,
    ];
    result.sort((a, b) {
      final dateA = DateTime.tryParse(a['created_at']?.toString() ?? '') ?? DateTime(1970);
      final dateB = DateTime.tryParse(b['created_at']?.toString() ?? '') ?? DateTime(1970);
      return dateB.compareTo(dateA);
    });
    return limit == null ? result : result.take(limit).toList();
  }

  static Future<List<Map<String, dynamic>>> getMovies({int? limit}) {
    return _getGroupedContent('movies', 'movie', limit: limit);
  }

  static Future<List<Map<String, dynamic>>> getSeries({int? limit}) {
    return _getGroupedContent('series', 'series', limit: limit);
  }

  static Future<List<Map<String, dynamic>>> getChannels({int? limit}) {
    return _getData('channels', limit: limit);
  }
}
// ShamTV - آخر تحديث: 21-11-2026
// تمت إضافة جلب المواسم والحلقات وسيرفرات التشغيل من Supabase.
// ShamTV - آخر تعديل: تحديد مهلة 12 ثانية لطلبات واجهة المحتوى حتى لا تبقى الواجهات معلقة عند ضعف الشبكة | التاريخ والوقت: 22/11/2026، 01:00 بتوقيت تركيا.
