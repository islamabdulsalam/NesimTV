import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/package_source_links.dart';
import '../lib/admin_packages_page.dart';

Map<String,dynamic> local(String id,String title,{int? year})=>
  {'id':id,'title':title,if(year!=null)'release_year':year};
Map<String,dynamic> remote(String title,String slug,{String type='series',int? year})=>
  {'title':title,'page_url':'https://catalogue.example/$type/$slug','media_type':type,if(year!=null)'release_year':year};

void main(){

  test('unmarked local movie links to translated metadata; different year and dub remain separate',(){
    final rows=[local('m','Example Film',year:2026)];
    final source=[
      remote('فلم Example Film 2026 مترجم','sub',type:'movie',year:2026),
      remote('فيلم Example Film 2026 مدبلج','dub',type:'movie',year:2026),
      remote('فيلم Example Film 2020 مترجم','remake',type:'movie',year:2020),
    ];
    final result=PackageCatalogueUnion.partition(rows,source,'movie');
    expect(result.matches['m']!.single['page_url'],endsWith('/sub'));
    expect(result.extra.map((r)=>r['page_url']),containsAll([
      'https://catalogue.example/movie/dub','https://catalogue.example/movie/remake']));
    expect(result.extra,hasLength(2));
    expect(PackageLinkMatcher.match([local('space','The Raja Saab',year:2026)],
      [remote('فيلم The Rajasaab 2026 مترجم','spelling',type:'movie',year:2026)],'movie')['space'],hasLength(1));
    expect(PackageLinkMatcher.match([{...rows.single,'category':'دراما، مدبلج'}],
      [source.first],'movie'),isEmpty);
    expect(PackageLinkMatcher.match([rows.single,local('duplicate','Example Film',year:2026)],
      [source.first],'movie'),isEmpty);
  });
  test('unmarked local series links translated same season and gains missing seasons',(){
    final old=[local('s','مسلسل تجريبي الموسم 1',year:2026)];
    final result=PackageCatalogueUnion.partition(old,[
      remote('مسلسل تجريبي الموسم 1 مترجم','s1',year:2026),
      remote('مسلسل تجريبي الموسم 2 مترجم','s2',year:2026),
      remote('مسلسل تجريبي الموسم 1 مدبلج','dub',year:2026)
    ],'series');
    expect(result.matches['s']!.map((r)=>r['season']),containsAll([1,2]));
    expect(result.extra.single['edition'],'dub');
  });
  testWidgets('package title has full width and five action buttons sit below on a narrow phone',(tester)async{
    await tester.binding.setSurfaceSize(const Size(300,600));
    addTearDown(()=>tester.binding.setSurfaceSize(null));
    const name='أفلام هندية';
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:Directionality(
      textDirection:TextDirection.rtl,
      child:AdminPackageCard(name:name,position:1,onOrder:(){},
        actions:List.generate(5,(i)=>IconButton(tooltip:'action $i',onPressed:(){},icon:const Icon(Icons.edit))),
      ),
    ))));
    expect(tester.takeException(),isNull);
    final title=find.text(name);
    expect(tester.getSize(title).width,greaterThan(140));
    expect(tester.getSize(title).height,lessThan(60));
    for(var i=0;i<5;i++){
      expect(tester.getTopLeft(find.byTooltip('action $i')).dy,
        greaterThan(tester.getBottomLeft(title).dy));
    }
  });

  test('package matching separates seasons, language versions and unrelated titles',(){
    final rows=[local('sub1','مسلسل الاختبار الموسم الأول مترجم',year:2026),
      local('sub2','مسلسل الاختبار الموسم الثاني مترجم',year:2026),
      local('dub','مسلسل الاختبار الموسم الأول مدبلج',year:2026)];
    final external=[remote('مسلسل الاختبار الموسم ١ مترجم','sub1',year:2026),
      remote('مسلسل الاختبار الموسم ٢ مترجم','sub2',year:2026),
      remote('مسلسل الاختبار الموسم ١ مدبلج','dub',year:2026),
      remote('مسلسل مختلف مترجم','unrelated',year:2026),
      remote('مسلسل الاختبار الموسم ١ مترجم','remake',year:2020)];
    final found=PackageLinkMatcher.match(rows,external,'series');
    expect(found.keys,containsAll(['sub1','sub2','dub']));
    expect(found['sub1']!.single['page_url'],endsWith('/sub1'));
    expect(found['sub2']!.single['page_url'],endsWith('/sub2'));
    expect(found['dub']!.single['page_url'],endsWith('/dub'));
  });
  test('edition can be supplied by explicitly classified package and section only',(){
    final localRows=[local('one','مسلسل معروف')];
    final external=[remote('مسلسل معروف','series')];
    expect(PackageLinkMatcher.match(localRows,external,'series'),isEmpty);
    expect(PackageLinkMatcher.match(localRows,external,'series',localHint:'sub',remoteHint:'sub')['one'],hasLength(1));
    expect(PackageLinkMatcher.match(localRows,external,'series',localHint:'sub',remoteHint:'dub'),isEmpty);
    expect(PackageLinkMatcher.match(localRows,[remote('مسلسل معروف مدبلج','dub')],'series',localHint:'sub',remoteHint:'sub'),isEmpty);
  });
  test('movie year required and ambiguous source copies are skipped',(){
    final rows=[local('m','فيلم تجريبي مترجم',year:2026)];
    expect(PackageLinkMatcher.match(rows,[remote('فيلم تجريبي مترجم','old',type:'movie',year:2020)],'movie'),isEmpty);
    expect(PackageLinkMatcher.match(rows,[remote('فيلم تجريبي مترجم','unknown',type:'movie')],'movie'),isEmpty);
    final matches=PackageLinkMatcher.match(rows,[remote('فيلم تجريبي مترجم','new',type:'movie',year:2026)],'movie');
    expect(matches['m']!.single['page_url'],endsWith('/new'));
    expect(PackageLinkMatcher.match(rows,[remote('فيلم تجريبي مترجم','one',type:'movie',year:2026),
      remote('فيلم تجريبي مترجم','two',type:'movie',year:2026)],'movie'),isEmpty);
  });
  test('series master never substitutes a different season or episode',(){
    final eps=[{'season_number':1,'episode_number':3,'source_page_url':'https://catalogue.example/episode/s1e3'},
      {'season_number':2,'episode_number':3,'source_page_url':'https://catalogue.example/episode/s2e3'}];
    expect(PackageLinkMatcher.exactEpisode(eps,2,3),endsWith('s2e3'));
    expect(PackageLinkMatcher.exactEpisode(eps,3,3),isNull);
    expect(PackageLinkMatcher.exactEpisode(eps,2,4),isNull);
    expect(PackageLinkMatcher.exactEpisode([...eps,{'season_number':2,'episode_number':3,'source_page_url':'https://catalogue.example/episode/ambiguous'}],2,3),isNull);
  });
  test('fresh options remove old options from the same source family only',(){
    final fresh=[{'stream_url':'https://media.example/video.mp4','catalogue_source':'akwam.ss','server_name':'MP4'}];
    final saved=[{'stream_url':'https://old.example/video.mp4','source_page_url':'https://akwam.to/series/1'},
      {'stream_url':'https://other.example/video.mp4','source_page_url':'https://else.example/movie/1'}];
    final rows=PackageSourceLinks.mergeFallback(fresh,saved);
    expect(rows.map((r)=>r['stream_url']),['https://media.example/video.mp4','https://other.example/video.mp4']);
    expect(PackageSourceLinks.mergeFallback([],saved),hasLength(2));
  });

  test('new work and missing season join the existing package without changing the original records',(){
    final old=[local('existing','مسلسل الاختبار الموسم 1 مترجم',year:2026)];
    final source=[remote('مسلسل الاختبار الموسم 1 مترجم','existing',year:2026),
      remote('مسلسل الاختبار الموسم 2 مترجم','season2',year:2026),
      remote('مسلسل آخر مترجم','new',year:2026),
      remote('مسلسل الاختبار الموسم 1 مدبلج','dub',year:2026)];
    final result=PackageCatalogueUnion.partition(old,source,'series');
    expect(result.matches['existing']!.map((r)=>r['season']),containsAll([1,2]));
    expect(result.extra.map((r)=>r['page_url']),containsAll([
      'https://catalogue.example/series/new','https://catalogue.example/series/dub']));
    expect(result.extra,hasLength(2));
    expect(old.single['id'],'existing');
  });
  test('classified packages never add titles from the opposite language edition',(){
    final result=PackageCatalogueUnion.partition([],[
      remote('مسلسل جديد مترجم','sub',year:2026),
      remote('مسلسل جديد مدبلج','dub',year:2026)
    ],'series',localHint:'sub');
    expect(result.extra,hasLength(1));
    expect(result.extra.single['edition'],'sub');
  });
  test('an empty existing package still exposes verified new catalogue cards',(){
    final result=PackageCatalogueUnion.partition([],[
      remote('مسلسل جديد مترجم','new',year:2026)
    ],'series');
    expect(result.matches,isEmpty);
    expect(PackageCatalogueUnion.cards(result.extra,'series'),hasLength(1));
  });
  test('new titles from two sources form a single poster, editions stay separate',(){
    final a=remote('مسلسل جديد الموسم 1 مترجم','first',year:2026);
    final b={...remote('مسلسل جديد الموسم 2 مترجم','second',year:2026),
      'page_url':'https://second.example/series/second'};
    final dub=remote('مسلسل جديد الموسم 1 مدبلج','dub',year:2026);
    final cards=PackageCatalogueUnion.cards([a,b,dub],'series');
    expect(cards,hasLength(2));
    final sub=cards.singleWhere((c)=>c['edition']=='sub');
    expect(sub['_directPages'],hasLength(2));
    expect(sub['_linkedNew'],true);
    expect(cards.singleWhere((c)=>c['edition']=='dub')['_directPages'],hasLength(1));
    final clean=PackageCatalogueUnion.metadata({...a,'stream_sources':[{'url':'https://media.example/file.mp4'}],'cookie':'secret'},'series','auto')!;
    expect(clean.containsKey('stream_sources'),false);
    expect(clean.containsKey('cookie'),false);
  });
  test('one stored episode becomes three without duplicating episode one or inventing gaps',(){
    Map<String,dynamic> ep(int s,int e,String host)=>{'season_number':s,'episode_number':e,
      'source_page_url':'https://$host.example/episode/$s/$e'};
    final external=PackageCatalogueUnion.episodes([ep(1,1,'source'),ep(1,2,'source'),ep(1,3,'source'),ep(2,1,'source')]);
    expect(external.keys,[1,2]);
    final old=[{'id':'real-id','episode_number':1,'title':'الحلقة 1','source_page_url':'https://local.example/episode/1/1'}];
    final visible=PackageCatalogueUnion.mergeEpisodes(old,external[1]!,'series-id',1,['series-id']);
    expect(visible.map((r)=>r['episode_number']),[1,2,3]);
    expect(visible.first['id'],'real-id');
    expect(visible.first['_previewEpisodePages'],hasLength(2));
    expect(visible[1]['id'],'linked-episode:series-id:1:2');
    expect(visible[1]['_linkedOnly'],true);
    expect(visible[2]['_previewEpisodePages'],['https://source.example/episode/1/3']);
    expect(old,hasLength(1));
    expect(PackageCatalogueUnion.mergeEpisodes([],external[2]!,'series-id',2,['series-id']).single['episode_number'],1);
  });
  test('conflicting pages from one provider do not invent an episode',(){
    final result=PackageCatalogueUnion.episodes([
      {'season_number':1,'episode_number':2,'source_page_url':'https://source.example/episode/a'},
      {'season_number':1,'episode_number':2,'source_page_url':'https://source.example/episode/b'},
      {'season_number':1,'episode_number':3,'source_page_url':'https://source.example/episode/c'},
      {'episode_number':4,'source_page_url':'https://source.example/episode/d'},
    ]);
    expect(result[1]!.map((r)=>r['episode_number']),[3]);
  });
  test('ambiguous remake with no year does not get a poster merged into the wrong work',(){
    final rows=[remote('مسلسل مشابه مترجم','first',year:2020),
      remote('مسلسل مشابه مترجم','second',year:2025),
      remote('مسلسل مشابه مترجم','unknown')];
    expect(PackageCatalogueUnion.cards(rows,'series'),hasLength(2));
  });

  testWidgets('shared picker presents fetching message before real choices', (tester)async{
    final pending=Completer<List<Map<String,dynamic>>>();
    int? selected;
    await tester.pumpWidget(MaterialApp(home:Builder(builder:(ctx)=>Scaffold(body:TextButton(
      onPressed:()async{selected=await showPackageVodPicker(ctx,pending.future);},child:const Text('مشاهدة'))))));
    await tester.tap(find.text('مشاهدة'));await tester.pump();await tester.pump(const Duration(milliseconds:300));
    expect(find.text('جاري جلب السيرفرات...'),findsOneWidget);
    pending.complete([{'stream_url':'https://media.example/demo.mp4','server_name':'MP4','quality':'720p'}]);
    await tester.pumpAndSettle();
    expect(find.text('MP4'),findsOneWidget);
    expect(find.text('720p'),findsOneWidget);
    await tester.tap(find.text('MP4'));await tester.pumpAndSettle();
    expect(selected,0);
  });
}
