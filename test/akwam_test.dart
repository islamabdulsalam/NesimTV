import '../lib/catalogue_order.dart';
import '../lib/season_numbers.dart';
import '../lib/xtream_import.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/content_page_import_service.dart';

void main(){
  test('drag down and move by number use ascending one-based positions',(){
    final rows=<OrderRow>[for(final key in ['a','b','c','d']){'id':key,'sort_order':0}];
    moveToPosition(rows,0,3);
    expect(rows.map((r)=>r['id']),['b','c','d','a']);
    expect(rows.map((r)=>r['sort_order']),[1,2,3,4]);
    moveToPosition(rows,2,0);
    expect(rows.map((r)=>r['id']),['d','b','c','a']);
    expect(rows.map((r)=>r['sort_order']),[1,2,3,4]);
  });
  test('Arabic compound seasons are not reduced to a single digit',(){
    expect(titledSeason('The Simpsons الموسم الثالث و الثلاثون'),33);
    expect(titledSeason('Family Guy الموسم التاسع عشر'),19);
    expect(titledSeason('الموسم العشرون'),20);
    expect(titledSeason('الموسم الحادي والعشرون'),21);
    expect(titledSeason('الموسم ١٢'),12);
    expect(titledSeason('عنوان 2024'),isNull);
  });
  test('HTTP and HTTPS providers with custom ports',(){
    for(final url in ['http://example.org:8080','http://203.0.113.22:8000','https://demo.example.org']){
      expect(XtreamImport.acceptsServer(Uri.parse(url)),isTrue);
    }
    for(final url in ['file:///abc','ftp://example.org','http://a:b@example.org','https://example.org/?password=secret']){
      expect(XtreamImport.acceptsServer(Uri.parse(url)),isFalse);
    }
  });
  test('collect all 100 in descending pages with 1-28 on page two',()async{
    var calls=0;
    final rows=await ContentPageImportService.collectEpisodeLinks(Uri.parse('https://akwam.ss/series/77'),(uri)async{
      calls++;
      final first=uri.queryParameters['page']==null;
      return [
        for(var n=first?100:28;n>=(first?29:1);n--)
          '<a href="/episode/${4000+n}">الحلقة $n</a>',
        '<a href="?page=2">التالي</a><a href="/series/11?page=3">آخر</a>',
      ].join();
    });
    expect(calls,2);
    expect(rows.length,100);
    expect(rows.values.map((r)=>int.parse(r['number']!)).toSet(),{for(var n=1;n<=100;n++)n});
    expect(ContentPageImportService.episodeNumber('الحلقة ١٢٣'),123);
  });
  test('identical titles must not collapse episodes to one',()async{
    final rows=await ContentPageImportService.collectEpisodeLinks(Uri.parse('https://akwam.ss/series/1'),(_)async=>List.generate(10,(i)=>'<a href="/episode/${8800+i}/show/الحلقة-${i+1}">الحلقة 1</a>').join());
    expect(rows.values.map((v)=>v['number']).toSet().length,10);
  });
  test('500 links including inline copies',()async{
    final rows=await ContentPageImportService.collectEpisodeLinks(Uri.parse('https://akwam.ss/series/7'),(_)async=>List.generate(500,(i)=>'<a href="/episode/${i+10000}">الحلقة ${i+1}</a>').join());
    expect(rows.length,500);
    expect(rows.values.last['number'],'500');
  });
}
