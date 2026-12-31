import 'season_numbers.dart';
import 'vod_page_policy.dart';

class Shoof {
  static bool site(Uri? u) => u != null && u.scheme == 'https' &&
      u.host == 'shooflive.vip' && u.port == 443 && u.userInfo.isEmpty;
  static String kind(Uri u) {
    if (!site(u)) return '';
    final p = u.pathSegments.where((v)=>v.isNotEmpty).toList();
    if (p.length != 2 || p.last.contains('/')) return '';
    return const {'series':'series','movies':'movie','episode':'episode'}[p.first] ?? '';
  }

  static String clean(String s) => normalizeSeasonWords(s.toLowerCase())
      .replaceAll(RegExp(r'[-_،|.()\s]+'),' ').trim();
  static String key(String s) => clean(s)
      .replaceFirst(RegExp(r'^(?:مسلسل|فيلم) +'),'')
      .replaceAll(RegExp(r'(?:الموسم|الجزء|season|part) +\d+(?= |$)'),'')
      .replaceAll(RegExp(r'(?:^| )(?:مترجم|مدبلج)ة?(?= |$)'),'')
      .replaceAll(' ','');
  static bool matchesTitle(String title, int? year, Map old) {
    final oldYear=int.tryParse(old['release_year'].toString());
    return key(title).isNotEmpty && key(title)==key(old['title'].toString()) &&
      (year==null || oldYear==null || year==oldYear);
  }
  static String edition(String s) {
    final v = clean(s);
    final dub = v.contains('مدبلج') || v.contains('mdblj');
    final sub = v.contains('مترجم') || v.contains('mtrjm');
    return dub && sub ? 'mixed' : dub ? 'dub' : sub ? 'sub' : '';
  }
  static String label(String raw) => raw.replaceFirst(
      RegExp(r'\s*[-|–]\s*شوف لايف.*$'),'').trim();

  static final _anchor = RegExp(r'<a\b([^>]*)>([\s\S]*?)</a>',caseSensitive:false);
  static final _href = RegExp(r'''(?:^|\s)href\s*=\s*["']([^"']+)["']''',caseSensitive:false);
  static Iterable<MapEntry<Uri,String>> links(Uri base,String html) sync* {
    for (final a in _anchor.allMatches(html)) {
      final href = _href.firstMatch(a[1]!)?[1];
      if (href == null) continue;
      final dest = Uri.tryParse(href);
      if (dest == null) continue;
      final u = base.resolveUri(dest);
      if (site(u)) yield MapEntry(Uri.https(u.host,u.pathSegments.join('/')),
        a[2]!.replaceAll(RegExp(r'<[^>]+>'),' ').trim());
    }
  }
  static String prefix(String slug) => clean(slug).split(RegExp(r' (?:الحلقة|حلقة|episode|alhlqh|alhlkt) *\d+')).first;
  static Uri parent(Uri episode,String html) {
    final name = prefix(episode.pathSegments[1]);
    final parents = links(episode,html).map((e)=>e.key)
        .where((u)=>kind(u)=='series' && key(u.pathSegments[1])==key(name)).toSet();
    if (parents.length != 1) throw FormatException('تعذر تحديد المسلسل من الحلقة. استخدم رابط المسلسل');
    return parents.single;
  }

  static List<Map<String,dynamic>> listing(Uri base,String html) {
    final records = <String,Map<String,dynamic>>{};
    final slug = base.pathSegments[1];
    final baseSeason = titledSeason(clean(slug)) ?? 1;
    for (final link in links(base,html)) {
      final u = link.key;
      if (kind(u)!='episode' || clean(link.value).contains('قريبا')) continue;
      final child = u.pathSegments[1];
      final name = prefix(child);
      if (name==clean(child) || key(name)!=key(slug)) continue;
      final n = int.tryParse(RegExp(r'(?:الحلقة|حلقة|episode|alhlqh|alhlkt) *(\d+)')
          .firstMatch(clean(child))?[1] ?? '');
      if (n==null || n<1) continue;
      final season = titledSeason(clean(child)) ?? baseSeason;
      final id = '$season/$n';
      if (records.containsKey(id) && records[id]!['source_page_url']!=u.toString()) {
        throw FormatException('أكثر من نسخة للحلقة $n في الموسم $season');
      }
      records[id]={'source_page_url':u.toString(),'episode_number':n,'season_number':season};
    }
    final rows=records.values.toList()..sort((a,b){
      final season=(a['season_number'] as int).compareTo(b['season_number'] as int);
      return season!=0 ? season : (a['episode_number'] as int).compareTo(b['episode_number'] as int);
    });
    return rows;
  }

  static List<Map<String,dynamic>> providers(String html) {
    final found=<String>{};
    final pattern=RegExp(r'''https://shooof\.online/(?:play|albaplayer)/[^\s"'<>\\]+''');
    for(final m in pattern.allMatches(html.replaceAll(r'\/','/').replaceAll('&amp;','&'))){
      final u=Uri.tryParse(m[0]!);
      if(u!=null && u.port==443 && VodPagePolicy.isPage(u.toString())) {
        found.add(u.removeFragment().toString());
      }
    }
    final players=found.where((v)=>Uri.parse(v).path.startsWith('/play/')).toList();
    return [for(final url in (players.isEmpty ? found.toList() : players)) {'url':url}];
  }
  static Future<List<Map<String,dynamic>>> servers(Uri detail,String html,Future<String> Function(Uri) read) async {
    var sources=providers(html);
    if(sources.isEmpty) {
      final page = Uri.https(detail.host,'/'+detail.pathSegments.take(2).join('/')+'/servers/');
      sources=providers(await read(page));
    }
    final outer=sources.where((v)=>Uri.parse(v['url']).path.startsWith('/albaplayer/')).toList();
    if(sources.length==1 && (outer.isNotEmpty || !Uri.parse(sources.first['url']).queryParameters.containsKey('serv'))){
      try {
        final base=Uri.parse(sources.single['url']);
        final body=await read(base);
        final nested=providers(body);
        final relative=RegExp(r'''(?:href|data-url|data-src)\s*=\s*["']([^"']*\?serv=\d+)["']''');
        for(final m in relative.allMatches(body)){
          final u=base.resolve(m[1]!);
          if(u.host=='shooof.online' && u.path.startsWith('/play/') && VodPagePolicy.isPage(u.toString()) &&
              !nested.any((r)=>r['url']==u.toString())) nested.add({'url':u.toString()});
        }
        if(nested.any((v)=>Uri.parse(v['url']).path.startsWith('/play/'))) return nested;
      } catch (_) { /* Keep the public embed if it cannot be expanded. */ }
    }
    return sources;
  }

  static bool sameEpisode(String a,String b){
    String canonical(String raw)=>raw.replaceFirst(RegExp(r'/(?:servers/?)?$'), '');
    return site(Uri.tryParse(a)) && canonical(a)==canonical(b);
  }
  static bool canFill(String? source,String page,bool hasStream) =>
      ((source??'').isEmpty && !hasStream) || sameEpisode(source??'',page);

  static bool stale(Map row,String page,Set<String> keep) =>
      keep.isNotEmpty && (row['source_page_url']==page || sameEpisode(row['source_page_url']?.toString()??'',page)) &&
      row['is_active']==true && !keep.contains(row['stream_url']) &&
      VodPagePolicy.isPage(row['stream_url']?.toString()??'');
}
