import 'season_numbers.dart';
import 'shoof.dart';
import 'stream_source_detector.dart';

class MySeed {
  static bool site(Uri? u)=>u!=null && u.scheme=='https' && u.host=='myseed.sbs' &&
      u.port==443 && u.userInfo.isEmpty;
  static List<String> parts(Uri u)=>u.pathSegments.where((s)=>s.isNotEmpty).toList();
  static String kind(Uri u){
    if(!site(u))return '';
    final p=parts(u);
    if(p.any((s)=>s.contains('/')))return '';
    if(p.length==2 && p.first=='selary')return 'series';
    if(p.length!=1)return '';
    if(p.first.startsWith('فيلم-'))return 'movie';
    if(p.first.startsWith('مسلسل-'))return 'episode';
    return '';
  }
  static Uri detail(Uri u){
    final p=parts(u);
    if(p.length==2 && {'watch','download'}.contains(p.last))p.removeLast();
    return Uri.https(u.host,'/'+p.join('/')+'/');
  }
  static Iterable<MapEntry<Uri,String>> anchors(Uri base,String html) sync* {
    for(final m in RegExp(r'<a\b([^>]*)>',caseSensitive:false).allMatches(html)){
      final tag=m[1]!;
      final href=RegExp(r'''(?:^|\s)href\s*=\s*["']([^"']+)["']''',caseSensitive:false).firstMatch(tag)?[1];
      if(href==null)continue;
      final target=Uri.tryParse(href);
      if(target==null)continue;
      final u=base.resolveUri(target);
      if(site(u))yield MapEntry(u,tag);
    }
  }
  static final ep=RegExp(r'(?:^|-)(?:s(\d+)-)?(?:eps?|الحلقة)-?(\d+)(?:-|$)',caseSensitive:false);
  static Uri parent(Uri base,String html){
    final slug=parts(base).first;
    final prefix=slug.split(ep).first;
    final candidates=anchors(base,html).where((a)=>kind(a.key)=='series')
      .map((a)=>detail(a.key)).where((u){
        final name=parts(u).last;
        return name==prefix || name.startsWith('$prefix-') ||
          Shoof.key(name)==Shoof.key(prefix);
      }).toSet();
    final roots=candidates.where((u)=>titledSeason(Shoof.clean(parts(u).last))==null).toList();
    if(roots.length==1)return roots.single;
    if(candidates.length==1)return candidates.single;
    throw const FormatException('استخدم رابط المسلسل الرئيسي من ماي سيد');
  }
  static List<Map<String,dynamic>> listing(Uri base,String html){
    final result=<String,Map<String,dynamic>>{};
    for(final block in RegExp(r'<ul\b[^>]*episodes__list[^>]*>([\s\S]*?)</ul>',caseSensitive:false).allMatches(html)){
      for(final a in anchors(base,block[1]!)){
        if(kind(a.key)!='episode')continue;
        final slug=parts(a.key).first;
        final match=ep.firstMatch(slug);
        final n=int.tryParse(match?[2]??'')??0;
        if(n<=0)continue;
        final season=int.tryParse(match?[1]??'')??titledSeason(Shoof.clean(slug))??titledSeason(Shoof.clean(parts(base).last))??1;
        final key='$season/$n';
        final url=detail(a.key).toString();
        if(result[key]!=null && result[key]!['source_page_url']!=url)throw const FormatException('تعارض في أرقام الحلقات');
        result[key]={'episode_number':n,'season_number':season,'source_page_url':url};
      }
    }
    return result.values.toList();
  }
  static Future<List<Map<String,dynamic>>> episodes(Uri base,Future<String> Function(Uri) read)async{
    final html=await read(base);
    final rows=listing(base,html);
    final seasons=anchors(base,html).where((a)=>kind(a.key)=='series' &&
        a.value.contains('season__btn')).map((a)=>detail(a.key)).toSet()..remove(detail(base));
    for(final season in seasons){
      final other=listing(season,await read(season));
      for(final row in other){
        if(rows.any((r)=>r['source_page_url']==row['source_page_url']))continue;
        if(rows.any((r)=>r['episode_number']==row['episode_number']&&r['season_number']==row['season_number'])){
          throw const FormatException('تعارض أرقام المواسم');
        }
        rows.add(row);
      }
    }
    return rows..sort((a,b){
      final c=(a['season_number'] as int).compareTo(b['season_number'] as int);
      return c!=0?c:(a['episode_number'] as int).compareTo(b['episode_number'] as int);
    });
  }
  static List<Map<String,dynamic>> watch(Uri u,String html){
    final watch=detail(u).resolve('watch/');
    if(!anchors(u,html).any((a)=>a.key.path==watch.path))return [];
    return [{'url':watch.toString()}];
  }

  static bool watchPage(Uri u){
    final p=parts(u);
    return site(u)&&p.length==2&&p.last=='watch'&&!p.first.contains('/')&&
      (p.first.startsWith('فيلم-')||p.first.startsWith('مسلسل-'));
  }

  // Store a stable choice, never the provider's temporary data-link.
  static String selector(Uri u){
    if(!watchPage(u))return '';
    final m=RegExp(r'^ms-(\d{1,4})-(\d{1,4})$').firstMatch(u.fragment);
    if(m==null)return '';
    return '[data-server="'+m[2]!+'"][data-qu="'+m[1]!+'"][data-link]';
  }
  static List<Map<String,dynamic>> choices(Uri page,String html){
    if(!watchPage(page))return [];
    final seen=<String>{}, keys=<String>{};
    final out=<Map<String,dynamic>>[];
    final attrs=RegExp(r'''(?:^|\s)(data-(?:server|qu|link))\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''',caseSensitive:false);
    for(final match in RegExp(r'<(?:li|button|a|div)\b([^>]*)>',caseSensitive:false).allMatches(html)){
      final a={for(final x in attrs.allMatches(match[1]!))x[1]!.toLowerCase():(x[2]??x[3]??x[4]??'').trim()};
      final id=a['data-server']??'', q=a['data-qu']??'', link=a['data-link']??'';
      if(!RegExp(r'^\d{1,4}$').hasMatch(id)||!RegExp(r'^\d{1,4}$').hasMatch(q)||
         !(link.startsWith('https://')||link.startsWith('/')))continue;
      final target=Uri.tryParse(link.replaceAll('&amp;','&'));
      if(target==null||target.userInfo.isNotEmpty)continue;
      final absolute=page.resolveUri(target);
      if(absolute.scheme!='https'||absolute.host.isEmpty)continue;
      final key='ms-$q-$id';
      if(keys.contains(key))continue;
      final tail=html.substring(match.end,(match.end+1200).clamp(0,html.length).toInt());
      final block=RegExp(r'^([\s\S]*?)</(?:li|button|a|div)>',caseSensitive:false).firstMatch(tail)?[1]??'';
      final visible=block.replaceAll(RegExp(r'<[^>]+>'),' ').replaceAll(RegExp(r'\s+'),' ').trim();
      // Distinct, explicitly labelled source buttons may point at the same
      // site's wrapper. Suppress ordinary duplicate markup but retain the
      // real named choices.
      final hasVisibleLabel=visible.isNotEmpty&&!RegExp(r'^S\d+$',caseSensitive:false).hasMatch(visible);
      if(!seen.add(absolute.toString())&&!hasVisibleLabel)continue;
      keys.add(key);
      final label=RegExp(r'''(?:^|\s)(?:data-name|data-title|title|aria-label)\s*=\s*["']([^"']+)["']''',caseSensitive:false).firstMatch(match[1]!)?[1];
      final publicLabel=[label??'',visible].join(' ');
      final isDirect=RegExp(r'مباشر|(?:^|\s)direct(?:\s|$)',caseSensitive:false).hasMatch(publicLabel);
      final provider=isDirect?'سيرفر مباشر':StreamSourceDetector.explicitSourceName(label)??
        StreamSourceDetector.actualProvider(absolute.toString())??StreamSourceDetector.explicitSourceName(visible);
      out.add({'url':page.replace(fragment:key).toString(),'name':'S'+(out.length+1).toString(),
        'quality':q,if(provider!=null)'provider_name':provider,
        if(absolute.host!=page.host)'provider_host':absolute.host});
    }
    return out;
  }
  static Future<List<Map<String,dynamic>>> servers(Uri u,String html,Future<String> Function(Uri) read) async {
    final fallback=watch(u,html);
    if(fallback.isEmpty)return [];
    final page=detail(u).resolve('watch/');
    try{
      final list=choices(page,await read(page));
      if(list.isNotEmpty)return list;
    }catch(_){/* Keep a usable watch page if discovery was unavailable. */}
    return fallback;
  }
}

// Transient mapping only. Never persist provider URLs or share between accounts.
class WatchTargets {
  final _entries=<String,({DateTime until,Map<String,String> links})>{};
  final DateTime Function() now;
  WatchTargets({DateTime Function()? clock}):now=clock??DateTime.now;
  String _key(String account,Uri page)=>account+'|'+page.removeFragment().toString();
  void record(String account,Uri page,Map entries){
    final links=<String,String>{};
    for(final e in entries.entries){
      if(e.value is! String||e.key is! String)continue;
      if(MySeed.selector(page.replace(fragment:e.key as String)).isEmpty)continue;
      final link=(e.value as String).trim();
      if(!link.startsWith('/')&&!link.startsWith('https://'))continue;
      links[e.key as String]=link;
    }
    if(links.isEmpty)return;
    if(_entries.length>=12)_entries.remove(_entries.keys.first);
    _entries[_key(account,page)]=(links:links,until:now().add(const Duration(seconds:60)));
  }
  String? read(String account,Uri page){
    final item=_entries[_key(account,page)];
    if(item==null||!now().isBefore(item.until))return null;
    return item.links[page.fragment];
  }
  void invalidate(String account,Uri page)=>_entries.remove(_key(account,page));
}
