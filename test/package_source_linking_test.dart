import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/package_source_links.dart';

Map<String,dynamic> local(String id,String title,{int? year})=>
  {'id':id,'title':title,if(year!=null)'release_year':year};
Map<String,dynamic> remote(String title,String slug,{String type='series',int? year})=>
  {'title':title,'page_url':'https://catalogue.example/$type/$slug','media_type':type,if(year!=null)'release_year':year};

void main(){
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
