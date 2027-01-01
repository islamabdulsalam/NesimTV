import 'package:flutter_test/flutter_test.dart';
import '../lib/content_category_import_service.dart';
import '../lib/content_page_import_service.dart';
import '../lib/myseed.dart';
import '../lib/vod_page_policy.dart';

void main(){
  final episode=Uri.parse('https://myseed.sbs/مسلسل-the-cage-2026-s1-eps5/');
  final series=Uri.parse('https://myseed.sbs/selary/مسلسل-the-cage-2026-مترجم/');
  const movie='https://myseed.sbs/فيلم-زنقة-ستات-2015/';
  test('MySeed canonical parent, season and watch page',(){
    expect(MySeed.parent(episode,'<a href="$series">series</a>'),series);
    final rows=MySeed.listing(series,'<ul class="episodes__list"><a href="$episode">5</a></ul><a href="/مسلسل-آخر-s2-eps7/">7</a>');
    expect(rows.single['episode_number'],5);
    expect(rows.single['season_number'],1);
    expect(VodPagePolicy.isPage(episode.resolve('watch/').toString()),true);
    expect(VodPagePolicy.isPage(episode.resolve('download/').toString()),false);
    expect(MySeed.watch(episode,'<a href="/other/watch/">other</a>'),isEmpty);
  });
  test('Buzzkill: six separate stable choices and no temporary links',()async{
    final u=Uri.parse('https://myseed.sbs/فيلم-buzzkill-2026-مترجم/');
    final page=u.resolve('watch/');
    final buttons=List.generate(6,(n)=>'<li data-post="200002272" data-server="$n" data-qu="480" data-link="/vids.php?t=temporary$n" role="button">S$n</li>').join();
    final rows=await MySeed.servers(u,'<a href="$page">watch</a>',(p)async{
      expect(p,page);return buttons+buttons+'<li data-server="8" data-qu="480" data-link="/vids.php?t=temporary2"></li>';
    });
    expect(rows.length,6);
    for(int n=0;n<6;n++){
      final url=rows[n]['url'] as String;
      expect(VodPagePolicy.isPage(url),true);
      expect(url,endsWith('#ms-480-$n'));
      expect(url, isNot(contains('temporary')));
      expect(MySeed.selector(Uri.parse(url)),contains('data-server="$n"'));
    }
    final fallback=await MySeed.servers(u,'<a href="$page">watch</a>',(p)async=>throw Exception());
    expect(fallback.single['url'],page.toString());
  });
  test('episode choices respect quality and reject malformed links',(){
    final p=episode.resolve('watch/');
    final list=MySeed.choices(p,"<li data-link='https://example.org/v' data-qu='720' data-server='1'></li>"
      "<li data-link='javascript:bad' data-qu='480' data-server='1'></li>");
    expect(list.single['url'],endsWith('#ms-720-1'));
    expect(MySeed.selector(p.replace(fragment:'ms-a-b')),isEmpty);
  });
  if(const bool.fromEnvironment('LIVE_MYSEED')){
    test('public series sample',()async{
      final result=await ContentCategoryImportService.scan(episode.toString());
      print('SAMPLE parent=${result.single["title"]}');
      final rows=await ContentPageImportService.shoofEpisodes(Uri.parse(result.single['page_url']));
      print('SAMPLE episodes=${rows.length}');
      expect(rows.length,5);
      for(final row in rows){
        final links=await ContentPageImportService.shoofServers(Uri.parse(row['source_page_url']));
        expect(links,isNotEmpty);expect(links.every((e)=>VodPagePolicy.isPage(e['url'])),true);
      }
    },timeout:const Timeout(Duration(minutes:3)));
    test('public movie sample',()async{
      final result=await ContentCategoryImportService.scan(movie);
      print('SAMPLE movie=${result.single["title"]} watch=${result.single["stream_sources"].length}');
      expect(result.single['stream_sources'],isNotEmpty);
    });
    for(final cat in ['arabic-movies','turkish-series']){
      test('public category $cat',()async{
        final result=await ContentCategoryImportService.scan('https://myseed.sbs/category/$cat/',itemLimit:2,pageLimit:1);
        print('SAMPLE $cat count=${result.length} types=${result.map((r)=>r["media_type"])}');
        expect(result,isNotEmpty);
      });
    }
  }
}