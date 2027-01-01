import 'package:flutter_test/flutter_test.dart';
import '../lib/direct_packages.dart';
void main(){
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
