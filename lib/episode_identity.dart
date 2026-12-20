/// Akwam's /episode/<id>/... contains a database/page ID, not the
/// ordinal of an episode. Older imports sometimes stored that ID as a number.
int? akwamEpisodePageId(dynamic value) {
  final uri = Uri.tryParse(value?.toString().trim() ?? '');
  if (uri == null || !(uri.host == 'akwam.ss' || uri.host.endsWith('.akwam.ss')) ||
      uri.pathSegments.length < 2 || uri.pathSegments.first.toLowerCase() != 'episode') {
    return null;
  }
  return int.tryParse(uri.pathSegments[1]);
}

/// Do not infer a number from the remote page ID; prefer explicit ordinal
/// evidence from the URL slug or the displayed title.
int? resolveAkwamEpisodeOrdinal(Uri uri, Iterable<int?> evidence) {
  final pageId = akwamEpisodePageId(uri);
  for (final number in evidence) {
    if (number != null && number > 0 && number != pageId) return number;
  }
  return null;
}

int? _number(Map<String, dynamic> row) => int.tryParse(row['episode_number']?.toString() ?? '');

void _attach(Map<String,dynamic> primary, Map<String,dynamic> alias) {
  final id = primary['id']?.toString();
  final ids = <String>{
    ...((primary['_also'] as List?) ?? const []).map((v) => v.toString()),
    if (alias['id'] != null) alias['id'].toString(),
    ...((alias['_also'] as List?) ?? const []).map((v) => v.toString()),
  }..remove(id);
  if (ids.isNotEmpty) primary['_also'] = ids.toList();
}

/// Consolidate only proven duplicate page-ID rows: an identical Akwam
/// episode page and one unambiguous canonical episode number in this season.
/// No source rows or playback servers are deleted; their IDs stay attached.
List<Map<String,dynamic>> visibleSeasonEpisodes(
    List<Map<String,dynamic>> input, {required bool mergeEqualNumbers}) {
  final rows = input.map((row) => Map<String,dynamic>.from(row)).toList();
  final byPage = <String,List<Map<String,dynamic>>>{};
  for (final row in rows) {
    final uri = Uri.tryParse(row['source_page_url']?.toString().trim() ?? '');
    if (uri == null || akwamEpisodePageId(uri) == null) continue;
    // The season scope is explicit; distinct seasons cannot be conflated.
    final scope = row['_sourceSeasonId'] ?? row['season_id'] ?? '';
    final key = '$scope|${uri.removeFragment()}';
    (byPage[key] ??= []).add(row);
  }
  final excluded = <Map<String,dynamic>>{};
  for (final group in byPage.values) {
    final pageId = akwamEpisodePageId(group.first['source_page_url']);
    final real = group.where((row) => _number(row) != null && _number(row)! > 0 && _number(row) != pageId).toList();
    final numbers = real.map(_number).toSet();
    if (numbers.length != 1) continue;
    for (final row in group) {
      if (_number(row) != pageId || identical(row,real.first)) continue;
      _attach(real.first,row);
      excluded.add(row);
    }
  }
  rows.removeWhere(excluded.contains);
  rows.sort((a,b) {
    final result = (_number(a) ?? 999999999).compareTo(_number(b) ?? 999999999);
    if (result != 0) return result;
    return (a['created_at']?.toString() ?? '').compareTo(b['created_at']?.toString() ?? '');
  });
  if (!mergeEqualNumbers) return rows;
  final unique = <String,Map<String,dynamic>>{};
  for (final row in rows) {
    final key = (row['episode_number'] ?? row['id']).toString();
    final primary = unique.putIfAbsent(key, () => row);
    if (!identical(primary,row)) _attach(primary,row);
  }
  return unique.values.toList();
}
