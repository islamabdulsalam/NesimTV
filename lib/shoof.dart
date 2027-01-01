import 'season_numbers.dart';
import 'vod_page_policy.dart';

class Shoof {
  static bool site(Uri? u) => u != null && u.scheme == 'https' &&
      const {'shooflive.vip','shooflive.cloud'}.contains(u.host) && u.port == 443 && u.userInfo.isEmpty;
  static String kind(Uri u) {
    if (!site(u)) return '';
    final p = u.pathSegments.where((v)=>v.isNotEmpty).toList();
    if (p.length != 2 || p.last.contains('/')) return '';
    return const {'series':'series','movies':'movie','movie':'movie','episode':'episode'}[p.first] ?? '';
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

  static const _serverNames={'cdnplus':'Cdnplus','anafast':'AnaFast','mp4plus':'MP4Plus','vidspeed':'VidSpeed','voe':'Voe'};
  static String? _providerLabel(String text){
    final normalized=text.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'),'');
    for(final name in _serverNames.entries){
      if(normalized.contains(name.key))return name.value;
    }
    return null;
  }
  static Map<String,String> _attrs(String tag){
    final out=<String,String>{};
    for(final m in RegExp(r'''([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''').allMatches(tag)){
      out[m[1]!.toLowerCase()]=(m[2]??m[3]??m[4]??'').replaceAll('&amp;','&');
    }
    return out;
  }

  /// Only declared playback options, not social sharing, ads or trailers.
  /// The visible source labels are kept; numeric IDs are never guessed.
  static List<Map<String,dynamic>> providers(String html,{Uri? base}){
    final rows=<String,Map<String,dynamic>>{};
    final controls=RegExp(r'<(a|button|li|iframe|div|span)\b[^>]*>',caseSensitive:false);
    for(final match in controls.allMatches(html)){
      final opening=match.group(0)!;
      final attrs=_attrs(opening);
      final tail=html.substring(match.end,(match.end+1000).clamp(0,html.length).toInt());
      final end=RegExp('</'+match.group(1)!+'>',caseSensitive:false).firstMatch(tail);
      final inner=end==null?'':tail.substring(0,end.start);
      final text=inner.replaceAll(RegExp(r'<[^>]+>'),' ').trim();
      final label=_providerLabel([attrs['title'],attrs['aria-label'],attrs['data-name'],attrs['data-title'],attrs['data-server-name'],attrs['data-provider'],if(text.length<=90)text].whereType<String>().join(' '));
      for(final k in ['href','src','data-url','data-src','data-link','data-embed','data-href','data-server-url','data-player-url']){
        final raw=attrs[k]?.trim()??'';
        if(raw.isEmpty||raw.startsWith('#')||raw.startsWith('javascript:'))continue;
        final candidate=Uri.tryParse(raw);
        final u=candidate==null?null:base?.resolveUri(candidate)??candidate;
        if(u==null||u.scheme!='https'||u.port!=443||u.userInfo.isNotEmpty||u.host.isEmpty)continue;
        final host=u.host.toLowerCase();
        if(RegExp(r'(^|\.)(x\.com|twitter\.com|facebook\.com|t\.me|youtube\.com|youtu\.be|instagram\.com)$').hasMatch(host)||
            RegExp(r'/(download|share|trailer)(/|$)',caseSensitive:false).hasMatch(u.path))continue;
        final stable=VodPagePolicy.isPage(u.toString())&&
          (host=='shooof.online'||u.queryParameters.containsKey('serv'));
        // New providers are accepted only as a real, public labelled player
        // choice. The website's navigation/control URL is preserved unchanged.
        final labelled=label!=null&&
          ((host=='shooof.online'&&(u.path.startsWith('/play/')||u.path.startsWith('/albaplayer/')))||
            (site(u)&&u.queryParameters.containsKey('serv')&&u.path.contains('/servers'))||
            (!site(u)&&u.path.isNotEmpty&&u.path!='/'));
        if(!stable&&!labelled)continue;
        if({'div','span'}.contains(match.group(1)?.toLowerCase())&&label==null)continue;
        final url=u.removeFragment().toString();
        final old=rows[url];
        if(old==null||label!=null&&old['provider_name']==null){
          rows[url]={'url':url,'kind':'player_page',if(label!=null)'provider_name':label,if(label!=null)'name':label};
        }
      }
    }
    final values=rows.values.toList();
    final labelled=values.where((r)=>r['provider_name']!=null).toList();
    if(labelled.isNotEmpty){
      return [
        ...labelled.where((r)=>r['provider_name']=='Cdnplus'),
        ...labelled.where((r)=>r['provider_name']!='Cdnplus'),
        ...values.where((r)=>r['provider_name']==null&&Uri.parse(r['url']).queryParameters.containsKey('serv'))
      ];
    }
    final players=values.where((r)=>Uri.parse(r['url']).path.startsWith('/play/')).toList();
    return players.isEmpty?values:players;
  }

  static Future<List<Map<String,dynamic>>> servers(Uri detail,String html,Future<String> Function(Uri) read) async {
    var sources=providers(html,base:detail);
    final canonical=Uri.https(detail.host,'/'+detail.pathSegments.take(2).join('/')+'/');
    final page=canonical.resolve('servers/');
    Object? failure;
    bool readAny=html.isNotEmpty;
    if(sources.isEmpty||sources.every((r)=>r['provider_name']==null)){
      try{
        final pageHtml=await read(page);
        readAny=true;
        final siteSources=providers(pageHtml,base:page);
        if(siteSources.isNotEmpty)sources=siteSources;
      }catch(e){failure=e;}
    }
    // Some episode layouts declare their ordinary player choices on the
    // episode itself rather than the /servers/ subpage.
    if(sources.isEmpty&&html.isEmpty){
      try{
        final pageHtml=await read(canonical);
        readAny=true;
        sources=providers(pageHtml,base:canonical);
      }catch(e){failure=e;}
    }
    if(sources.length==1 && sources.first['provider_name']==null){
      final base=Uri.parse(sources.single['url']);
      if(base.host=='shooof.online'&&(base.path.startsWith('/albaplayer/')||!base.queryParameters.containsKey('serv'))){
        try{
          final nested=providers(await read(base),base:base);
          if(nested.isNotEmpty)return nested;
        }catch(_){}
      }
    }
    if(sources.isEmpty&&!readAny&&failure!=null)throw failure;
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
