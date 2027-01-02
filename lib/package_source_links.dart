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
  // Legacy local titles are stored without a translation marker. Only the
  // local side may use the catalogue's normal (subtitled) default. Explicit
  // language markers and a classified package still take precedence.
  static String localEdition(Map row,String hint){
    final actual=edition(row,hint);
    return actual=='unknown'?'sub':actual;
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
    final normalized=DirectCatalogueMerge.names(copy,type);
    // Exact compact aliases cover punctuation/spacing variants in Latin
    // catalogue titles without stripping sequel numbers.
    return <String>{...normalized,for(final name in normalized)
      if(RegExp(r'^[a-z0-9 ]+$').hasMatch(name)&&name.replaceAll(' ','').length>=7)
        name.replaceAll(' ','')};
  }
  static bool compatible(Map a,Map b,String type,String localHint,String remoteHint){
    final ea=localEdition(a,localHint),eb=edition(b,remoteHint);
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
        if(localEdition(row,localHint)!=localEdition(other,localHint))return false;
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
          return localEdition(row,localHint)==localEdition(candidate,localHint)&&y.isNotEmpty&&z.isNotEmpty&&y!=z;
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


/// Union of verified catalogue metadata. An exact season match remains the
/// first choice; an additional season can attach to a unique existing work.
class PackageCatalogueUnion {
  static bool sameWork(Map a,Map b,String type,{String localHint='auto',String remoteHint='auto',bool localRecord=false}){
    final ea=localRecord?PackageLinkMatcher.localEdition(a,localHint):PackageLinkMatcher.edition(a,localHint),eb=PackageLinkMatcher.edition(b,remoteHint);
    if(ea=='mixed'||eb=='mixed'||ea!=eb||(type=='series'&&ea=='unknown'))return false;
    final ay=DirectCatalogueMerge.year(a),by=DirectCatalogueMerge.year(b);
    if(ay.isNotEmpty&&by.isNotEmpty&&ay!=by)return false;
    if(type=='movie'&&(ay.isEmpty||by.isEmpty))return false;
    return PackageLinkMatcher.names(a,type).any(PackageLinkMatcher.names(b,type).contains);
  }

  // Do not persist streams, headers, cookies, or arbitrary page values.
  static Map<String,dynamic>? metadata(Map row,String type,String hint){
    final page=DirectPackageSettings.publicUrl(_s(row['page_url']));
    final edition=PackageLinkMatcher.edition(row,hint);
    if(page==null||row['media_type']!=type||edition=='mixed'||_s(row['title']).isEmpty)return null;
    final clean=<String,dynamic>{'page_url':page,'media_type':type,'edition':edition};
    for(final k in ['title','original_title','original_name','alternative_title','release_year',
        'poster_url','backdrop_url','description','category','rating','director','cast','runtime_minutes']){
      final v=row[k];if(v is String||v is num)clean[k]=v;
    }
    final names=PackageLinkMatcher.names(row,type);
    if(names.isEmpty)return null;
    clean['aliases']=names.toList();
    final season=PackageLinkMatcher.season(row);
    if(season!=null)clean['linked_season']=season;
    return clean;
  }

  static ({Map<String,List<Map<String,dynamic>>> matches,List<Map<String,dynamic>> extra}) partition(
      List<Map<String,dynamic>> local,List<Map<String,dynamic>> remote,String type,
      {String localHint='auto',String remoteHint='auto'}){
    final clean=remote.map((r)=>metadata(r,type,remoteHint)).whereType<Map<String,dynamic>>()
      .where((r)=>localHint!='sub'&&localHint!='dub'||r['edition']==localHint).toList();
    final matches=PackageLinkMatcher.match(local,clean,type,localHint:localHint,remoteHint:remoteHint);
    final linked=<String>{for(final list in matches.values)for(final r in list)_s(r['page_url'])};
    final index=<String,Set<int>>{};
    for(var i=0;i<local.length;i++){
      for(final name in PackageLinkMatcher.names(local[i],type)){(index[name]??=<int>{}).add(i);}
    }
    final extra=<Map<String,dynamic>>[];
    for(final row in clean){
      final page=_s(row['page_url']);
      if(linked.contains(page))continue;
      final nearby=<int>{for(final n in PackageLinkMatcher.names(row,type))...(index[n]??const <int>{})}
        .map((i)=>local[i]).where((r)=>_s(r['id']).isNotEmpty).toList();
      final possible=nearby.where((r)=>sameWork(r,row,type,localHint:localHint,remoteHint:remoteHint,localRecord:true)).toList();
      if(possible.isNotEmpty){
        // An unmatched season belongs to the work only if there is no
        // ambiguity about title, release year or edition. Keep the original
        // strict matches for same-season duplicates.
        if(type=='series'&&PackageLinkMatcher.season(row)!=null&&
           possible.every((r)=>PackageLinkMatcher.season(r)!=PackageLinkMatcher.season(row))){
          final edition=PackageLinkMatcher.edition(row,remoteHint);
          final years=nearby.where((r)=>PackageLinkMatcher.localEdition(r,localHint)==edition)
            .map(DirectCatalogueMerge.year).where((y)=>y.isNotEmpty).toSet();
          final seasonNumbers=possible.map(PackageLinkMatcher.season).toList();
          final remoteYear=DirectCatalogueMerge.year(row);
          if((years.length<=1||remoteYear.isNotEmpty)&&
             (possible.length==1||(seasonNumbers.every((n)=>n!=null)&&seasonNumbers.toSet().length==possible.length))){
            final id=_s(possible.first['id']);
            (matches[id]??=[]).add({'page_url':page,'season':PackageLinkMatcher.season(row),
              'edition':edition});
          }
        }
        // Ambiguous matches are not duplicated as additional posters.
        continue;
      }
      final ambiguous=nearby.any((r){
        final a=PackageLinkMatcher.localEdition(r,localHint),b=PackageLinkMatcher.edition(row,remoteHint);
        final ay=DirectCatalogueMerge.year(r),by=DirectCatalogueMerge.year(row);
        return (a==b||a=='unknown'||b=='unknown')&&(ay.isEmpty||by.isEmpty||ay==by);
      });
      if(!ambiguous)extra.add(row);
    }
    return (matches:matches,extra:extra);
  }

  /// Only locally cached, unmatched metadata. Combine independent source
  /// snapshots while keeping unknown or conflicting editions separate.
  static List<Map<String,dynamic>> cards(Iterable<Map<String,dynamic>> rows,String type,
      {List<Map<String,dynamic>> existing=const []}){
    final index=<String,Set<int>>{};
    for(var i=0;i<existing.length;i++){
      for(final n in PackageLinkMatcher.names(existing[i],type)){(index[n]??=<int>{}).add(i);}
    }
    final merged=<String,Map<String,dynamic>>{},unknown=<String,Map<String,dynamic>>{};
    final byName=<String,Set<String>>{},seenPages=<String>{};
    final verified=rows.map((row)=>metadata(row,type,'auto')).whereType<Map<String,dynamic>>().toList();
    final yearsByName=<String,Set<String>>{};
    for(final row in verified){
      final year=DirectCatalogueMerge.year(row);
      if(year.isEmpty)continue;
      for(final name in PackageLinkMatcher.names(row,type)){
        (yearsByName['${row['edition']}|$name']??=<String>{}).add(year);
      }
    }
    for(final row in verified){
      final page=_s(row['page_url']);
      if(!seenPages.add(page))continue;
      final candidates=<int>{for(final n in PackageLinkMatcher.names(row,type))...(index[n]??const <int>{})};
      if(candidates.any((i)=>sameWork(existing[i],row,type,localRecord:true)))continue;
      final possibleYears=<String>{for(final name in PackageLinkMatcher.names(row,type))
        ...(yearsByName['${row['edition']}|$name']??const <String>{})};
      if(type=='series'&&DirectCatalogueMerge.year(row).isEmpty&&possibleYears.length>1)continue;
      if(type=='series'&&row['edition']=='unknown'){
        final page=_s(row['page_url']);
        unknown[page]={...row,'_directPages':[page]};
      }else{
        final names=PackageLinkMatcher.names(row,type);
        final edition=_s(row['edition']);
        final keys=<String>{for(final name in names)...(byName['$edition|$name']??const <String>{})};
        final related=keys.where((k)=>sameWork(merged[k]!,row,type)).toList();
        if(related.length>1)continue;
        final key=related.isEmpty?page:related.single;
        final item=merged.putIfAbsent(key,()=>{...row,'title':DirectCatalogueMerge.title(row,type),'_directPages':<String>[]});
        final pages=item['_directPages'] as List<String>;
        if(!pages.contains(page))pages.add(page);
        item['aliases']=<String>{...PackageLinkMatcher.names(item,type),...names}.toList();
        for(final name in PackageLinkMatcher.names(item,type)){(byName['$edition|$name']??=<String>{}).add(key);}
        for(final field in ['poster_url','backdrop_url','description','category','release_year','rating']){
          if(_s(item[field]).isEmpty&&_s(row[field]).isNotEmpty)item[field]=row[field];
        }
      }
    }
    return [...merged.values,...unknown.values].map((row)=>{
      ...row,'id':_s(row['page_url']),'source_page_url':_s(row['page_url']),'_linkedNew':true,
    }).toList();
  }

  static List<Map<String,dynamic>> filterExistingCards(List<Map<String,dynamic>> cards,
      List<Map<String,dynamic>> local,String type){
    final index=<String,List<Map<String,dynamic>>>{};
    for(final row in local){
      for(final name in PackageLinkMatcher.names(row,type)){(index[name]??=[]).add(row);}
    }
    return cards.where((row)=>!PackageLinkMatcher.names(row,type).any((n)=>
      (index[n]??const <Map<String,dynamic>>[]).any((old)=>sameWork(old,row,type,localRecord:true)))).toList();
  }

  /// Exact ordinal union. Preserve real database IDs, and give only new
  /// episodes synthetic device IDs. Never invent gaps or reuse another
  /// episode's page. Conflicting pages from a single provider are omitted.
  static Map<int,List<Map<String,dynamic>>> episodes(Iterable<Map<String,dynamic>> input){
    final groups=<int,Map<int,Map<String,Set<String>>>>{};
    for(final row in input){
      final n=_n(row['season_number']),e=_n(row['episode_number']);
      final p=DirectPackageSettings.publicUrl(_s(row['source_page_url']));
      if(n==null||e==null||n<1||e<1||p==null)continue;
      (((groups[n]??={})[e]??={})[PackageSourceLinks.provider(p)]??=<String>{}).add(p);
    }
    final result=<int,List<Map<String,dynamic>>>{};
    for(final n in groups.keys.toList()..sort()){
      final entries=groups[n]!;
      for(final e in entries.keys.toList()..sort()){
        final pages=entries[e]!.values.where((p)=>p.length==1).map((p)=>p.single).toList();
        if(pages.isNotEmpty)(result[n]??=[]).add({'season_number':n,'episode_number':e,
          'source_page_url':pages.first,'_previewEpisodePages':pages});
      }
    }
    return result;
  }
  static List<Map<String,dynamic>> mergeEpisodes(List<Map<String,dynamic>> local,
      List<Map<String,dynamic>> linked,String workId,int season,List<String> seriesIds){
    final rows=local.map((r)=>Map<String,dynamic>.from(r)).toList();
    for(final external in linked){
      final n=_n(external['episode_number']);
      if(n==null||n<1||_n(external['season_number'])!=season)continue;
      final extPages=(external['_previewEpisodePages'] as List? ?? const []).whereType<String>();
      final same=rows.where((r)=>_n(r['episode_number'])==n).toList();
      if(same.isEmpty){
        rows.add({'id':'linked-episode:$workId:$season:$n','episode_number':n,'title':'الحلقة $n',
          'source_page_url':external['source_page_url'],'_previewEpisodePages':extPages.toList(),
          '_previewSeasonNumber':season,'_previewSeriesIds':seriesIds,'_linkedOnly':true});
      }else{
        // If existing local records themselves are ambiguous, don't attach
        // a new provider to one of them arbitrarily.
        if(same.length!=1)continue;
        final r=same.single;
        final pages=<String>{_s(r['source_page_url']),
          ...(r['_previewEpisodePages'] as List? ?? const []).whereType<String>(),...extPages}
          ..removeWhere((p)=>p.isEmpty);
        r['_previewEpisodePages']=pages.toList();
        r['_previewSeriesIds']=<String>{...seriesIds,...(r['_previewSeriesIds'] as List? ?? const []).whereType<String>()}.toList();
        r['_previewSeasonNumber']=season;
      }
    }
    rows.sort((a,b)=>(_n(a['episode_number'])??999999).compareTo(_n(b['episode_number'])??999999));
    return rows;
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
  final _refreshJobs=<String,Future<bool>>{};
  final _refreshAttempts=<String,DateTime>{};
  Future<void> _writeQueue=Future<void>.value();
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
  Future<void> save(String id,List<Map<String,dynamic>> configs,{String? expected})async{
    final proposed=jsonDecode(jsonEncode(configs)) as List;
    final previous=_writeQueue;
    final job=()async{
      try{await previous;}catch(_){}
      final old=await load();
      if(expected!=null&&jsonEncode(old[id]??const [])!=expected)throw StateError('changed');
      final next=<String,dynamic>{...old,id:proposed};
      final prefs=await SharedPreferences.getInstance();
      if(!await prefs.setString(_key,jsonEncode(next)))throw StateError('تعذر الحفظ');
      _store=next;
      _episodes.clear();_choices.clear();
    }();
    _writeQueue=job;
    await job;
  }

  /// Refresh the chosen package in the background, at most every six hours
  /// after a successful scan (and not more than once per half hour on failure).
  /// Old v2 links are automatically migrated by a complete metadata scan.
  static const int matchRevision=2;
  Future<bool> refreshIfDue(String id,String type,String packageName)async{
    final pending=_refreshJobs[id];if(pending!=null)return pending;
    final configs=await categories(id);
    if(configs.isEmpty)return false;
    final now=DateTime.now();
    bool due(Map c){
      final time=DateTime.tryParse(_s(c['scanned_at']));
      return c['match_revision']!=matchRevision||c['extra'] is! List||time==null||now.difference(time)>const Duration(hours:6);
    }
    if(!configs.any(due))return false;
    final recent=_refreshAttempts[id];
    if(recent!=null&&now.difference(recent)<const Duration(minutes:30))return false;
    if(_refreshJobs[id]!=null)return _refreshJobs[id]!;
    _refreshAttempts[id]=now;
    final expected=jsonEncode(configs);
    final job=()async{
      try{
        final local=await packageItems(id,type);
        final hint=PackageLinkMatcher.edition({'title':packageName},'auto');
        bool changed=false;
        for(final cfg in configs.where(due)){
          try{
            final result=await scan(_s(cfg['url']),local,type,
              hint=='sub'||hint=='dub'?hint:'auto',_s(cfg['edition']),
              active:()=>true,progress:(_,__) {});
            if(result.matches.isEmpty&&result.extra.isEmpty)continue;
            cfg['matches']=result.matches;cfg['extra']=result.extra;
            cfg['pages']=result.pages;cfg['cards']=result.cards;
            cfg['scanned_at']=DateTime.now().toIso8601String();
            cfg['match_revision']=matchRevision;
            changed=true;
          }catch(_){/* Retain the last successful snapshot. */}
        }
        if(!changed)return false;
        await save(id,configs,expected:expected);
        return true;
      }catch(_){return false;}
    }();
    _refreshJobs[id]=job;
    try{return await job;}finally{if(identical(_refreshJobs[id],job))_refreshJobs.remove(id);}
  }
  Future<Map<String,List<Map<String,dynamic>>>> extraCards(Iterable<Map<String,dynamic>> packages,String type)async{
    final store=await load();
    return {for(final p in packages)
      _s(p['id']):PackageCatalogueUnion.cards(
        (store[_s(p['id'])] as List? ?? const []).whereType<Map>()
          .expand((c)=>(c['extra'] as List? ?? const []).whereType<Map>().map((r)=>Map<String,dynamic>.from(r))),
        type)};
  }
  Future<List<Map<String,dynamic>>> allExtraCards(String type,{List<Map<String,dynamic>> existing=const []})async{
    final store=await load();
    return PackageCatalogueUnion.cards(
      store.values.whereType<List>().expand((list)=>list.whereType<Map>())
        .expand((c)=>(c['extra'] as List? ?? const []).whereType<Map>().map((r)=>Map<String,dynamic>.from(r))),
      type,existing:existing);
  }

  Future<Map<int,List<Map<String,dynamic>>>> linkedEpisodes(List<String> ids)async{
    final links=await matches(ids);
    final rows=<Map<String,dynamic>>[];
    for(var start=0;start<links.length;start+=3){
      final batch=links.skip(start).take(3).toList();
      final result=await Future.wait(batch.map((link)=>_listEpisodes(_s(link['page_url']))));
      for(var i=0;i<batch.length;i++){
        final declared=_n(batch[i]['season'])??0;
        rows.addAll(result[i].where((r)=>declared==0||_n(r['season_number'])==declared));
      }
    }
    return PackageCatalogueUnion.episodes(rows);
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
        .select('id,title,release_year,source_page_url,category').inFilter('id',list.skip(offset).take(80).toList());
      result.addAll(rows.map((r)=>Map<String,dynamic>.from(r)));
    }
    return result;
  }
  static Future<({Map<String,List<Map<String,dynamic>>> matches,List<Map<String,dynamic>> extra,int pages,int cards})> scan(
    String start,List<Map<String,dynamic>> local,String type,String localHint,String remoteHint,
    {required bool Function() active,required void Function(int,int) progress})async{
    final seen=<String>{},all=<String,Map<String,dynamic>>{};
    final parentAttempts=<String,int>{};
    final resolvedParents=<String>{};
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
        if(page.isEmpty||PackageLinkMatcher.names(row,type).isEmpty)continue;
        if(PackageLinkMatcher.edition(row,remoteHint)=='mixed')continue;
        if(row['media_type']=='episode'||(type=='movie'&&DirectCatalogueMerge.year(row).isEmpty)){
          // Read detail metadata for candidate titles only, never video data.
          final key=PackageLinkMatcher.names(row,type).join('|')+'|'+_s(PackageLinkMatcher.season(row))+'|'+PackageLinkMatcher.edition(row,remoteHint);
          if(row['media_type']=='episode'&&(resolvedParents.contains(key)||(parentAttempts[key]??0)>=2))continue;
          if(row['media_type']=='episode')parentAttempts[key]=(parentAttempts[key]??0)+1;
          try{
            final detail=await ContentPageImportService.inspect(page,metadataOnly:true).timeout(const Duration(seconds:15));
            if(detail['media_type']!=type)continue;
            final canonical=_s(detail['page_url']);
            if(DirectPackageSettings.publicUrl(canonical)==null)continue;
            final resolved=<String,dynamic>{...row,...detail,'page_url':canonical,'media_type':type};
            all[canonical]=resolved;
            if(row['media_type']=='episode')resolvedParents.add(key);
          }catch(_){/* Unverified title omitted, rather than guessed. */}
        }else if(row['media_type']==type){all[page]=row;}
      }
      progress(pages,cards);
      next=result.next;
      if(cards>=ContentCategoryImportService.maxItems&&next!=null)throw StateError('catalogue limit');
      if(next!=null)await Future<void>.delayed(const Duration(milliseconds:180));
    }
    if(cards==0)throw StateError('no catalogue cards');
    final result=PackageCatalogueUnion.partition(local,all.values.toList(),type,localHint:localHint,remoteHint:remoteHint);
    return (matches:result.matches,extra:result.extra,pages:pages,cards:cards);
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
