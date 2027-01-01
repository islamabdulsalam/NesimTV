import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'admin_auth_service.dart' show AuthService;
import 'content_category_import_service.dart';
import 'content_page_import_service.dart';
import 'direct_packages.dart';
import 'season_numbers.dart';
import 'vod_playback_cache.dart';
import 'stream_source_detector.dart';

String _s(dynamic v)=>v?.toString().trim()??'';
int? _n(dynamic v)=>int.tryParse(_s(v));

/// Metadata-only linking. A category is scoped to one existing package.
/// No content, season, episode or playback server database records are written.
class PackageLinkMatcher {
  static String edition(Map row,String hint){
    final actual=DirectCatalogueMerge.edition(row);
    if(actual=='mixed')return 'mixed';
    if(hint=='dub'||hint=='sub'){
      if(actual!='unknown'&&actual!=hint)return 'mixed';
      return hint;
    }
    return actual;
  }
  static int? season(Map row){
    final explicit=_n(row['linked_season'])??_n(row['season_number']);
    if(explicit!=null&&explicit>0)return explicit;
    final title=titledSeason(_s(row['title']));
    if(title!=null)return title;
    final uri=Uri.tryParse(_s(row['source_page_url']??row['page_url']));
    return uri==null?null:titledSeason(uri.pathSegments.join(' ').replaceAll('-',' '));
  }
  static Set<String> names(Map row,String type){
    String clean(String title){
      if(type!='series')return title;
      var n=normalizeSeasonWords(title);
      n=n.replaceAll(RegExp(r'\s+(?:الجزء|موسم|الموسم|season|part)\s*[-:#]?\s*\d{1,3}(?!\d)',caseSensitive:false),' ');
      return n;
    }
    final copy=Map<String,dynamic>.from(row);
    for(final key in ['title','original_title','original_name','alternative_title']){
      if(copy[key]!=null)copy[key]=clean(_s(copy[key]));
    }
    if(copy['aliases'] is List)copy['aliases']=(copy['aliases'] as List).whereType<String>().map(clean).toList();
    return DirectCatalogueMerge.names(copy,type);
  }
  static bool compatible(Map a,Map b,String type,String localHint,String remoteHint){
    final ea=edition(a,localHint),eb=edition(b,remoteHint);
    if(ea=='mixed'||eb=='mixed'||ea!=eb||(type=='series'&&ea=='unknown'))return false;
    final ay=DirectCatalogueMerge.year(a),by=DirectCatalogueMerge.year(b);
    if(ay.isNotEmpty&&by.isNotEmpty&&ay!=by)return false;
    if(type=='movie'&&(ay.isEmpty||by.isEmpty))return false;
    if(type=='series'&&season(a)!=null&&season(b)!=null&&season(a)!=season(b))return false;
    return names(a,type).any(names(b,type).contains);
  }
  /// Every result refers to an existing local ID. Ambiguous duplicate seasons
  /// and conflicting language editions are intentionally not auto-linked.
  static Map<String,List<Map<String,dynamic>>> match(
    List<Map<String,dynamic>> local,List<Map<String,dynamic>> remote,
    String type,{String localHint='auto',String remoteHint='auto'}){
    final index=<String,Set<int>>{},own=<String,Set<int>>{};
    for(var i=0;i<remote.length;i++){
      if(DirectPackageSettings.publicUrl(_s(remote[i]['page_url']))==null)continue;
      if(remote[i]['media_type']!=type)continue;
      for(final name in names(remote[i],type)){(index[name]??=<int>{}).add(i);}
    }
    for(var i=0;i<local.length;i++){
      for(final name in names(local[i],type)){(own[name]??=<int>{}).add(i);}
    }
    final out=<String,List<Map<String,dynamic>>>{};
    for(var i=0;i<local.length;i++){
      final row=local[i],id=_s(local[i]['id']);
      if(id.isEmpty)continue;
      final ns=names(row,type);
      final siblings=<int>{for(final name in ns)...(own[name]??const <int>{})}..remove(i);
      bool ambiguousLocal(Map other){
        if(edition(row,localHint)!=edition(other,localHint))return false;
        final y=DirectCatalogueMerge.year(row),z=DirectCatalogueMerge.year(other);
        if(y.isNotEmpty&&z.isNotEmpty&&y!=z)return false;
        return type=='movie'||season(row)==season(other);
      }
      if(siblings.any((j)=>ambiguousLocal(local[j])))continue;
      final candidates=<int>{for(final name in ns)...(index[name]??const <int>{})};
      final groups=<int,Map<String,Map<String,dynamic>>>{};
      for(final j in candidates){
        final other=remote[j];
        if(!compatible(row,other,type,localHint,remoteHint))continue;
        // A missing year is acceptable for a unique series, not for a
        // same-name remake with a different known year in this package.
        if(DirectCatalogueMerge.year(other).isEmpty&&siblings.any((k){
          final candidate=local[k];
          final y=DirectCatalogueMerge.year(row),z=DirectCatalogueMerge.year(candidate);
          return edition(row,localHint)==edition(candidate,localHint)&&y.isNotEmpty&&z.isNotEmpty&&y!=z;
        }))continue;
        final page=_s(other['page_url']),n=type=='series'?(season(other)??0):0;
        (groups[n]??={})[page]={'page_url':page,'season':n,'edition':edition(other,remoteHint)};
      }
      final links=<Map<String,dynamic>>[];
      for(final group in groups.values){if(group.length==1)links.add(group.values.single);}
      if(links.isNotEmpty)out[id]=links;
    }
    return out;
  }
  static String? exactEpisode(List<Map<String,dynamic>> rows,int season,int episode){
    final pages=<String>{
      for(final row in rows)
        if(_n(row['season_number'])==season&&_n(row['episode_number'])==episode&&
          DirectPackageSettings.publicUrl(_s(row['source_page_url']))!=null)_s(row['source_page_url'])
    };
    return pages.length==1?pages.single:null;
  }
}

/// Device-only staged store. Every category has its own snapshot so a failed
/// scan cannot erase links from other categories, or its last successful scan.
class PackageSourceLinks {
  static const _key='shamtv_package_source_links_preview_v2';
  static final instance=PackageSourceLinks();
  Map<String,dynamic>? _store;
  final _episodes=<String,({DateTime at,List<Map<String,dynamic>> rows})>{};
  final _choices=<String,({DateTime at,List<Map<String,dynamic>> rows})>{};
  final _episodeJobs=<String,Future<List<Map<String,dynamic>>>>{};
  final _choiceJobs=<String,Future<List<Map<String,dynamic>>>>{};
  Future<Map<String,dynamic>> load()async{
    if(_store!=null)return _store!;
    final prefs=await SharedPreferences.getInstance();
    try{_store=Map<String,dynamic>.from(jsonDecode(prefs.getString(_key)??'{}') as Map);}
    catch(_){_store={};}
    return _store!;
  }
  Future<List<Map<String,dynamic>>> categories(String id)async{
    final store=await load();
    return (store[id] as List? ??const []).whereType<Map>().map((r)=>Map<String,dynamic>.from(r)).toList();
  }
  Future<void> save(String id,List<Map<String,dynamic>> configs)async{
    final old=await load();
    final next=<String,dynamic>{...old,id:configs};
    final prefs=await SharedPreferences.getInstance();
    if(!await prefs.setString(_key,jsonEncode(next)))throw StateError('تعذر الحفظ');
    _store=next;
    _episodes.clear();_choices.clear();
  }
  Future<List<Map<String,dynamic>>> matches(Iterable<String> ids,{int? season})async{
    final store=await load();
    final result=<String,Map<String,dynamic>>{};
    for(final configs in store.values){
      for(final config in (configs as List? ??const []).whereType<Map>()){
        final matches=config['matches'];
        if(matches is! Map)continue;
        for(final id in ids){
          for(final r in (matches[id] as List? ??const []).whereType<Map>()){
            final page=_s(r['page_url']),n=_n(r['season'])??0;
            if(DirectPackageSettings.publicUrl(page)==null||(season!=null&&n!=0&&n!=season))continue;
            result[page]=Map<String,dynamic>.from(r);
          }
        }
      }
    }
    final values=result.values.toList();
    final editions=values.map((r)=>_s(r['edition'])).where((e)=>e=='sub'||e=='dub').toSet();
    // If the same record was assigned to contradicting language packages,
    // do not mix both editions during playback.
    return editions.length>1?[]:values;
  }
  static String provider(String page){
    final host=Uri.tryParse(page)?.host.toLowerCase()??'';
    if(RegExp(r'(^|\.)akwam\.[a-z]{2,}$').hasMatch(host))return 'akwam';
    if(RegExp(r'(^|\.)shooflive\.[a-z]{2,}$').hasMatch(host))return 'shooflive';
    if(RegExp(r'(^|\.)myseed\.[a-z]{2,}$').hasMatch(host))return 'myseed';
    return host;
  }
  Future<List<Map<String,dynamic>>> _listEpisodes(String page)async{
    final old=_episodes[page];
    if(old!=null&&DateTime.now().difference(old.at)<const Duration(minutes:15))return old.rows;
    final pending=_episodeJobs[page];
    if(pending!=null)return pending;
    final job=()async{
      try{
        final rows=await ContentPageImportService.browseEpisodes(page).timeout(const Duration(seconds:18));
        if(rows.isNotEmpty){
          if(_episodes.length>=128)_episodes.remove(_episodes.keys.first);
          _episodes[page]=(at:DateTime.now(),rows:rows);
        }
        return rows;
      }catch(_){return old?.rows??<Map<String,dynamic>>[];}
    }();
    _episodeJobs[page]=job;
    try{return await job;}finally{if(identical(_episodeJobs[page],job))_episodeJobs.remove(page);}
  }
  Future<List<Map<String,dynamic>>> _options(String type,String page)async{
    final key='$type:$page',old=_choices[key];
    if(old!=null&&DateTime.now().difference(old.at)<const Duration(seconds:75)){
      final ready=_valid(old.rows,old.at);
      if(ready.isNotEmpty&&ready.length==old.rows.length)return ready;
    }
    final pending=_choiceJobs[key];
    if(pending!=null)return pending;
    final job=()async{
      try{
        final details=type=='episode'
          ? <String,dynamic>{'stream_sources':await ContentPageImportService.browseEpisodeServers(page).timeout(const Duration(seconds:16))}
          : await ContentPageImportService.inspect(page,directCatalogue:true).timeout(const Duration(seconds:16));
        final rows=<Map<String,dynamic>>[];
        DirectCatalogueMerge.addServerChoices(rows,details,page);
        if(rows.isNotEmpty){
          if(_choices.length>=128)_choices.remove(_choices.keys.first);
          final now=DateTime.now();
          _choices[key]=(at:now,rows:rows);
          return _valid(rows,now);
        }
      }catch(_){/* A failed request must not erase the last usable result. */}
      return old==null?<Map<String,dynamic>>[]:_valid(old.rows,old.at);
    }();
    _choiceJobs[key]=job;
    try{return await job;}finally{if(identical(_choiceJobs[key],job))_choiceJobs.remove(key);}
  }
  static List<Map<String,dynamic>> _valid(List<Map<String,dynamic>> rows,DateTime issued){
    final now=DateTime.now(),created=issued.millisecondsSinceEpoch~/1000;
    if(now.difference(issued)>const Duration(minutes:2))return [];
    return rows.where((r){
      final url=_s(r['stream_url']);
      final exp=VodPlaybackCache.expiresAt(url,created);
      return StreamSourceDetector.isDirectMediaUrl(url)?exp!=null&&exp>now.millisecondsSinceEpoch~/1000:now.difference(issued)<const Duration(seconds:75);
    }).map((r)=>Map<String,dynamic>.from(r)).toList();
  }
  /// Resolve the actual declared choice list only when entering a work or
  /// episode. No direct stream URLs are persisted. Match the exact ordinal;
  /// never reuse a previous episode's playback page.
  Future<List<Map<String,dynamic>>> choices(String type,List<String> ids,List<String> originalPages,
      {int? season,int? episode})async{
    final pages=<String>{...originalPages.where((p)=>DirectPackageSettings.publicUrl(p)!=null)};
    final linked=await matches(ids,season:season);
    final originalProviders=pages.map(provider).toSet();
    if(type=='movie'){
      final groups=<String,Set<String>>{};
      for(final r in linked){
        final page=_s(r['page_url']),p=provider(page);
        if(!originalProviders.contains(p))(groups[p]??=<String>{}).add(page);
      }
      for(final group in groups.values){if(group.length==1)pages.add(group.single);}
    }else if(season!=null&&episode!=null&&season>0&&episode>0){
      final byProvider=<String,List<Map<String,dynamic>>>{};
      for(final r in linked){(byProvider[provider(_s(r['page_url']))]??=[]).add(r);}
      // A particular season page is stronger evidence than a series master.
      final candidates=<String>[];
      for(final entry in byProvider.entries){
        if(originalProviders.contains(entry.key))continue;
        final group=entry.value;
        final exact=group.where((r)=>_n(r['season'])==season).toList();
        final targets=(exact.isNotEmpty?exact:group).map((r)=>_s(r['page_url'])).toSet();
        if(targets.length==1)candidates.add(targets.single);
      }
      for(var i=0;i<candidates.length;i+=3){
        final results=await Future.wait(candidates.skip(i).take(3).map((page)=>_listEpisodes(page)));
        for(final rows in results){
          final ep=PackageLinkMatcher.exactEpisode(rows,season,episode);
          if(ep!=null)pages.add(ep);
        }
      }
    }
    final unique=<String,Map<String,dynamic>>{};
    final list=pages.toList();
    for(var i=0;i<list.length;i+=3){
      final groups=await Future.wait(list.skip(i).take(3).map((page)=>_options(type,page)));
      for(final group in groups){for(final row in group){unique.putIfAbsent(_s(row['stream_url']),()=>row);}}
    }
    final rows=unique.values.toList();
    DirectCatalogueMerge.orderServerChoices(rows);
    return rows;
  }
  /// Fallback only on a failed source (during staged testing). A successfully
  /// refreshed source never keeps its old entries alongside new ones.
  static List<Map<String,dynamic>> mergeFallback(List<Map<String,dynamic>> fresh,List<Map<String,dynamic>> saved){
    final seen=<String>{};
    final successful=fresh.map((r)=>provider(_s(r['catalogue_source']).contains('://')?
      _s(r['catalogue_source']):'https://'+_s(r['catalogue_source']))).where((s)=>s.isNotEmpty).toSet();
    final rows=<Map<String,dynamic>>[];
    for(final row in fresh){
      final url=_s(row['stream_url']);
      if(url.isNotEmpty&&seen.add(url))rows.add(Map.of(row));
    }
    for(final raw in saved){
      final page=_s(raw['source_page_url']),p=page.isNotEmpty?provider(page):
        provider('https://'+_s(raw['catalogue_source']));
      if(successful.contains(p)||(fresh.isNotEmpty&&p.isEmpty))continue;
      final url=_s(raw['stream_url']);
      if(url.isEmpty||!seen.add(url)||raw['is_active']==false)continue;
      final row=Map<String,dynamic>.from(raw);
      if(p.isNotEmpty)row['catalogue_source']=Uri.tryParse(page)?.host.isNotEmpty==true?Uri.parse(page).host:_s(raw['catalogue_source']);
      if(_s(row['server_name']).isEmpty||RegExp(r'^S\d+$',caseSensitive:false).hasMatch(_s(row['server_name'])))row['_unnamed']=true;
      rows.add(row);
    }
    DirectCatalogueMerge.orderServerChoices(rows);
    return rows;
  }

  /// Snapshot only the existing package membership, in bounded read batches.
  static Future<List<Map<String,dynamic>>> packageItems(String id,String type)async{
    final ids=<String>{};
    for(var offset=0;;offset+=500){
      final rows=await AuthService.client.from('content_package_items').select('content_id')
        .eq('package_id',id).eq('content_type',type).order('content_id').range(offset,offset+499);
      ids.addAll(rows.map((r)=>_s(r['content_id'])).where((s)=>s.isNotEmpty));
      if(rows.length<500)break;
    }
    final result=<Map<String,dynamic>>[],list=ids.toList();
    for(var offset=0;offset<list.length;offset+=80){
      final rows=await AuthService.client.from(type=='movie'?'movies':'series')
        .select('id,title,release_year,source_page_url').inFilter('id',list.skip(offset).take(80).toList());
      result.addAll(rows.map((r)=>Map<String,dynamic>.from(r)));
    }
    return result;
  }
  static Future<({Map<String,List<Map<String,dynamic>>> matches,int pages,int cards})> scan(
    String start,List<Map<String,dynamic>> local,String type,String localHint,String remoteHint,
    {required bool Function() active,required void Function(int,int) progress})async{
    final seen=<String>{},all=<String,Map<String,dynamic>>{};
    final expected=<String>{for(final r in local)...PackageLinkMatcher.names(r,type)};
    final parentAttempts=<String,int>{};
    String? next=start;
    var pages=0,cards=0;
    while(next!=null){
      if(!active())throw StateError('cancelled');
      if(!seen.add(next)||pages>=ContentCategoryImportService.maxPages)throw StateError('incomplete pagination');
      final result=await ContentCategoryImportService.browsePage(next,type:type).timeout(const Duration(seconds:20));
      pages++;cards+=result.items.length;
      for(final r in result.items){
        if(!active())throw StateError('cancelled');
        final row=Map<String,dynamic>.from(r),page=_s(row['page_url']);
        if(page.isEmpty||!PackageLinkMatcher.names(row,type).any(expected.contains))continue;
        if(PackageLinkMatcher.edition(row,remoteHint)=='mixed')continue;
        if(row['media_type']=='episode'||(type=='movie'&&DirectCatalogueMerge.year(row).isEmpty)){
          // Read detail metadata for candidate titles only, never video data.
          final key=PackageLinkMatcher.names(row,type).join('|')+'|'+_s(PackageLinkMatcher.season(row))+'|'+PackageLinkMatcher.edition(row,remoteHint);
          if(row['media_type']=='episode'&&(parentAttempts[key]??0)>=2)continue;
          if(row['media_type']=='episode')parentAttempts[key]=(parentAttempts[key]??0)+1;
          try{
            final detail=await ContentPageImportService.inspect(page,metadataOnly:true).timeout(const Duration(seconds:15));
            if(detail['media_type']!=type)continue;
            final canonical=_s(detail['page_url']);
            if(DirectPackageSettings.publicUrl(canonical)==null)continue;
            final resolved=<String,dynamic>{...row,...detail,'page_url':canonical,'media_type':type};
            all[canonical]=resolved;
          }catch(_){/* Unverified title omitted, rather than guessed. */}
        }else if(row['media_type']==type){all[page]=row;}
      }
      progress(pages,cards);
      next=result.next;
      if(cards>=ContentCategoryImportService.maxItems&&next!=null)throw StateError('catalogue limit');
      if(next!=null)await Future<void>.delayed(const Duration(milliseconds:180));
    }
    if(cards==0)throw StateError('no catalogue cards');
    final matches=PackageLinkMatcher.match(local,all.values.toList(),type,localHint:localHint,remoteHint:remoteHint);
    return (matches:matches,pages:pages,cards:cards);
  }
}

Future<int?> showPackageVodPicker(BuildContext context,Future<List<Map<String,dynamic>>> future,
    {bool Function(Map<String,dynamic>)? ready,String? Function()? errorText})=>
  showDialog<int>(context:context,builder:(ctx)=>AlertDialog(
    title:const Text('اختر سيرفر المشاهدة'),
    content:FutureBuilder<List<Map<String,dynamic>>>(future:future,builder:(_,snapshot){
      if(snapshot.connectionState!=ConnectionState.done)return const SizedBox(
        width:320,height:128,child:Center(child:Column(mainAxisSize:MainAxisSize.min,children:[
          CircularProgressIndicator(),SizedBox(height:16),
          Text('جاري جلب السيرفرات...',textAlign:TextAlign.center),
        ])));
      final rows=snapshot.data??const <Map<String,dynamic>>[];
      if(snapshot.hasError||rows.isEmpty)return Text(errorText?.call()??'لم يعثر التطبيق على خيارات مشاهدة متاحة.');
      Widget list()=>SizedBox(width:380,height:math.min(360.0,rows.length*76.0),
        child:ListView.builder(itemCount:rows.length,itemBuilder:(_,i){
          final row=rows[i],quality=DirectCatalogueMerge.qualityLabel(rows[i]);
          return ListTile(leading:Icon(ready?.call(row)==true?Icons.check_circle:Icons.play_circle_outline),
            title:Text(_s(row['server_name'])),
            subtitle:quality.isEmpty?null:Text(quality,maxLines:1,overflow:TextOverflow.ellipsis),
            onTap:()=>Navigator.pop(ctx,i));
        }));
      return ready==null?list():StreamBuilder<int>(stream:Stream.periodic(const Duration(milliseconds:500),(n)=>n),
        builder:(_,__)=>list());
    }),
    actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء'))],
  ));
