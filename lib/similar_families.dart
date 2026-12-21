import 'season_numbers.dart';

/// Match any title in a group without removing its other members or season numbers.
bool matchesSimilarSearch(Iterable<String> titles, String query) {
  String key(String value) => normalizeSeasonWords(value).toLowerCase()
      .replaceAll(RegExp(r'[\u064B-\u065F\u0670]'), '')
      .replaceAll('أ', 'ا').replaceAll('إ', 'ا').replaceAll('آ', 'ا')
      .replaceAll('ى', 'ي').replaceAll('ة', 'ه').replaceAll('ـ', '')
      .replaceAll(RegExp(r'[\s._\-:،,|]+'), '');
  final needle = key(query);
  return needle.isEmpty || titles.any((title) => key(title).contains(needle));
}

String similarTitleKey(String value) {
    final digits = normalizeSeasonWords(value).replaceAll('٠','0').replaceAll('١','1').replaceAll('٢','2')
      .replaceAll('٣','3').replaceAll('٤','4').replaceAll('٥','5').replaceAll('٦','6')
      .replaceAll('٧','7').replaceAll('٨','8').replaceAll('٩','9');
    return digits.toLowerCase().replaceAll(RegExp(r'[\u064B-\u065F\u0670]'),'')
      .replaceAll('أ','ا').replaceAll('إ','ا').replaceAll('آ','ا')
      .replaceAll('ى','ي').replaceAll('ة','ه').replaceAll('ـ','')
      .replaceAll(RegExp(r'[\s._-]*(?:الموسم|موسم|season|sezon|الجزء|جزء|part)\s*[-_:#.]?\s*(?:الاول|الاولى|الثاني|الثانية|الثالث|الثالثة|الرابع|الرابعة|الخامس|الخامسة|السادس|السابعة|السابع|الثامن|الثامنة|التاسع|التاسعة|العاشر|العاشرة|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d{1,3})',caseSensitive:false),'')
      .replaceAll(RegExp(r'\bS\s*[-_.#]?\s*\d{1,3}\b',caseSensitive:false),'')
      .replaceAll(RegExp(r'\b\d{1,3}\s*\.?\s*(?:season|sezon)\b',caseSensitive:false),'')
      .replaceAll(RegExp(r'[^a-z0-9\u0600-\u06FF]+'),'');
  }


String similarBaseTitle(String value){
    var title=normalizeSeasonWords(value).trim().replaceAll('أ','ا').replaceAll('إ','ا').replaceAll('آ','ا')
      .replaceAll('١','1').replaceAll('٢','2').replaceAll('٣','3').replaceAll('٤','4')
      .replaceAll('٥','5').replaceAll('٦','6').replaceAll('٧','7').replaceAll('٨','8')
      .replaceAll('٩','9').replaceAll('٠','0');
    title=title.replaceAll(RegExp(r'[\s._-]*(?:الموسم|موسم|season|sezon|الجزء|جزء|part)\s*[-_:#.]?\s*(?:الاول|الاولى|الثاني|الثانية|الثالث|الثالثة|الرابع|الرابعة|الخامس|الخامسة|السادس|السادسة|السابع|السابعة|الثامن|الثامنة|التاسع|التاسعة|العاشر|العاشرة|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d{1,3})',caseSensitive:false),'');
    title=title.replaceAll(RegExp(r'\bS\s*[-_.#]?\s*\d{1,3}\b',caseSensitive:false),'');
    title=title.replaceAll(RegExp(r'\b\d{1,3}\s*\.?\s*(?:season|sezon)\b',caseSensitive:false),'');
    return title.replaceAll(RegExp(r'[\s\-_.:|]+$'),'').trim();
  }


Set<String> similarGroupMemberIds(Map<String, dynamic> group) =>
    (group['members'] as List? ?? const []).whereType<Map>()
        .map((member) => member['id']?.toString() ?? '')
        .where((id) => id.isNotEmpty).toSet();

/// Show families spread across distinct saved groups or ungrouped records.
/// Never offer an automatic merge that would alter a manual or mixed-title group.
List<List<Map<String, dynamic>>> similarFamilies(
  List<Map<String, dynamic>> records,
  List<Map<String, dynamic>> groups, {
  bool automatic = false,
}) {
  final families = <String, List<Map<String, dynamic>>>{};
  final owners = <String, Set<String>>{};
  final membersByGroup = <String, Set<String>>{};
  final manualGroups = <String>{};
  for (final group in groups) {
    final id = group['id']?.toString() ?? '';
    if (id.isEmpty) continue;
    final members = similarGroupMemberIds(group);
    membersByGroup[id] = members;
    if (group['merge_mode'] != 'automatic') manualGroups.add(id);
    for (final member in members) {
      owners.putIfAbsent(member, () => <String>{}).add(id);
    }
  }
  for (final record in records) {
    final id = record['id']?.toString() ?? '';
    final key = similarTitleKey(record['title']?.toString() ?? '');
    if (id.isEmpty || key.isEmpty) continue;
    families.putIfAbsent(key, () => []).add(record);
  }
  return families.values.where((family) {
    if (family.length < 2) return false;
    final ids = family.map((r) => r['id'].toString()).toSet();
    final touched = ids.expand((id) => owners[id] ?? <String>{}).toSet();
    final ungrouped = ids.where((id) => !owners.containsKey(id)).length;
    if (touched.length + ungrouped < 2) return false;
    if (automatic && touched.any((id) =>
        manualGroups.contains(id) || !ids.containsAll(membersByGroup[id]!))) {
      return false;
    }
    return true;
  }).toList();
}

/// Include every member of every saved group that the selection touches.
Set<String> expandSimilarSelection(
    Set<String> selection, List<Map<String, dynamic>> groups) {
  final ids = {...selection};
  var changed = true;
  while (changed) {
    changed = false;
    for (final group in groups) {
      final members = similarGroupMemberIds(group);
      if (members.any(ids.contains)) {
        for (final id in members) {
          if (ids.add(id)) changed = true;
        }
      }
    }
  }
  return ids;
}

Future<List<T>> fetchAllSimilarPages<T>(
    Future<List<T>> Function(int start, int end) fetch) async {
  final result = <T>[];
  for (var offset = 0;;) {
    final page = await fetch(offset, offset + 299);
    if (page.isEmpty) return result;
    result.addAll(page);
    offset += page.length;
  }
}
