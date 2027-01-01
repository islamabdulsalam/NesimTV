import 'package:flutter_test/flutter_test.dart';
import '../lib/linked_catalogue_preview.dart';

Map<String,dynamic> work(String id,String title,{String type='series',int year=2026})=>
  {'id':id,'title':title,'type':type,'release_year':year};
Map<String,dynamic> remote(String provider,String title,{String type='series',int year=2026,String path='show'})=>
  {...work('',title,type:type,year:year),'provider_id':provider,'playback_endpoint':'https://api.example.org/$path'};

void main(){
 test('matches only existing IDs, preserves edition, year and type, skips collisions',(){
   final local=[work('s1','مسلسل اختبار مترجم'),work('s2','مسلسل اختبار مدبلج'),
      work('m1','فيلم اختبار مترجم',type:'movie'),work('s3','مسلسل آخر مترجم')];
   final found=LinkedCataloguePreview.match(local,[
      remote('provider-a','اختبار مترجم'),remote('provider-b','اختبار مترجم'),
      remote('provider-c','اختبار مدبلج'),remote('provider-a','آخر مترجم',year:2024),
      remote('provider-x','فيلم اختبار مترجم',type:'movie'),
      remote('ambiguous','اختبار مترجم',path:'one'),remote('ambiguous','اختبار مترجم',path:'two'),
   ]);
   expect(found.keys,containsAll(['series:s1','series:s2','movie:m1']));
   expect(found.keys,isNot(contains('series:s3')));
   expect(found['series:s1']!.map((e)=>e['provider_id']),['provider-a','provider-b']);
   expect(found['series:s2']!.single['provider_id'],'provider-c');
 });
 test('only unambiguous titles match in the local catalogue',(){
   expect(LinkedCataloguePreview.match([work('a','اختبار مترجم'),work('b','اختبار مترجم')],
     [remote('provider-a','اختبار مترجم')]),isEmpty);
 });
 test('successful source replaces only its own options; exact duplicates removed',(){
   final now=DateTime.utc(2026,12,31);
   final old=[{'stream_url':'https://old.example/a.mp4','catalogue_source':'provider-a'},
     {'stream_url':'https://old.example/b.mp4','catalogue_source':'provider-b'}];
   final fresh=[{'stream_url':'https://fresh.example/a.mp4','catalogue_source':'provider-a','_linkedExpires':now.add(const Duration(hours:1)).toIso8601String()},
     {'stream_url':'https://fresh.example/a.mp4','catalogue_source':'provider-a','_linkedExpires':now.add(const Duration(hours:1)).toIso8601String()}];
   final result=LinkedCataloguePreview.combine(old,fresh,now:now);
   expect(result.map((r)=>r['stream_url']),['https://fresh.example/a.mp4','https://old.example/b.mp4']);
   expect(LinkedCataloguePreview.combine(old,[],now:now).length,2);
   expect(LinkedCataloguePreview.validRows(fresh,now.add(const Duration(hours:2))),isEmpty);
 });
 test('rejects unsafe or non-JSON endpoint configurations',(){
   expect(LinkedCataloguePreview.endpoint('http://api.example.org/a'),isNull);
   expect(LinkedCataloguePreview.endpoint('https://user:pass@api.example.org/a'),isNull);
   expect(LinkedCataloguePreview.endpoint('https://api.example.org/a?secret=1'),isNull);
   expect(LinkedCataloguePreview.endpoint('https://127.0.0.1/a'),isNull);
   expect(LinkedCataloguePreview.endpoint('https://api.example.org/a'),isNotNull);
 });
}
