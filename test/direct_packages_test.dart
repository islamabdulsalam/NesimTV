import 'package:flutter_test/flutter_test.dart';
import '../lib/direct_packages.dart';
import '../lib/stream_source_detector.dart';
import '../lib/myseed.dart';
void main(){
  test('catalogue display strips only a leading type label, preserves the rest',(){
    expect(DirectCatalogueMerge.displayTitle('فيلم Alpha 2026 مترجم'),'Alpha 2026 مترجم');
    expect(DirectCatalogueMerge.displayTitle('فلم: 418'),'418');
    expect(DirectCatalogueMerge.displayTitle('  مسلسل - أشرف تيك الموسم الثاني مدبلج  '),'أشرف تيك الموسم الثاني مدبلج');
    expect(DirectCatalogueMerge.displayTitle('قصة فيلم قديم'),'قصة فيلم قديم');
    expect(DirectCatalogueMerge.displayTitle('فيلم'),'فيلم');
    expect(DirectCatalogueMerge.displayTitle('مسلسلات عربية'),'مسلسلات عربية');
    final cards=<String,Map<String,dynamic>>{};
    final original={'title':'فيلم Example 2026 مترجم','page_url':'https://one.example/movie/a','media_type':'movie'};
    DirectCatalogueMerge.add(cards,original,'movie');
    DirectCatalogueMerge.add(cards,{'title':'Example 2026 مترجم','page_url':'https://two.example/movie/a','media_type':'movie'},'movie');
    expect(cards,hasLength(1));
    expect(DirectCatalogueMerge.displayTitle(cards.values.single['title'] as String),'Example 2026 مترجم');
    expect(original['title'],'فيلم Example 2026 مترجم');
    expect(cards.values.single['_directPages'],hasLength(2));
  });
  test('actual provider names replace S labels and unnamed choices keep numbering',(){
    expect(StreamSourceDetector.namedServer({'name':'S1','provider_name':'StreamTape'},0),'StreamTape');
    expect(StreamSourceDetector.namedServer({'name':'720p - Embed','url':'https://example.org/video/a'},1),'S2');
    expect(StreamSourceDetector.namedServer({'name':'VOE'},2),'VOE');
    final rows=MySeed.choices(Uri.parse('https://myseed.sbs/فيلم-test/watch/'),
      '<li data-server="1" data-qu="720" data-link="https://voe.sx/e/test">Server 1</li>'
      '<li data-server="2" data-qu="720" data-link="/watch.php">2</li>');
    expect(StreamSourceDetector.namedServer(rows[0],0),'Voesx');
    expect(StreamSourceDetector.namedServer(rows[1],1),'S2');
  });
  test('direct package permits multiple public sources without a domain allowlist',(){
    expect(DirectPackageSettings.decode({'urls':[
      'https://example.org/movies/', 'https://other.example/series/',
      'https://example.org/movies/', 'http://example.org/a',
      'https://127.0.0.1/private','https://u:p@example.org/movies/',
    ]}),['https://example.org/movies/','https://other.example/series/']);
  });
  test('exact movie matches keep unique source pages, not duplicate posters or different editions',(){
    final items=<String,Map<String,dynamic>>{};
    Map<String,dynamic> row(String url,String title)=>{'page_url':url,'title':title,'media_type':'movie'};
    DirectCatalogueMerge.add(items,row('https://one.example/movie/a','فيلم Test 2026 مترجم'),'movie');
    DirectCatalogueMerge.add(items,row('https://two.example/movie/a','Test 2026 مترجم'),'movie');
    DirectCatalogueMerge.add(items,row('https://two.example/movie/a','Test 2026 مترجم'),'movie');
    DirectCatalogueMerge.add(items,row('https://three.example/movie/a','Test 2026 مدبلج'),'movie');
    expect(items.length,2);
    expect(items.values.first['_directPages'],['https://one.example/movie/a','https://two.example/movie/a']);
  });
  test('series episode cards group by actual name without collapsing distinct editions',(){
    final items=<String,Map<String,dynamic>>{};
    for(final row in [
      {'title':'مسلسل Example الحلقة 1 مترجم','page_url':'https://one.example/episode/1','media_type':'episode'},
      {'title':'مسلسل Example الحلقة 2 مترجم','page_url':'https://one.example/episode/2','media_type':'episode'},
      {'title':'مسلسل Example الحلقة 1 مدبلج','page_url':'https://one.example/episode/d1','media_type':'episode'},
    ]) DirectCatalogueMerge.add(items,row,'series');
    expect(items.length,2);
  });
}
