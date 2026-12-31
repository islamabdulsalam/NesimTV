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
  if(const bool.fromEnvironment('LIVE_MYSEED')){
    test('public series sample',()async{
      final result=await ContentCategoryImportService.scan(episode.toString());
      print('SAMPLE parent=${result.single["title"]}');
      final rows=await ContentPageImportService.shoofEpisodes(Uri.parse(result.single['page_url']));
      print('SAMPLE episodes=${rows.length}');
      expect(rows.length,5);
      for(final row in rows){
        final links=await ContentPageImportService.shoofServers(Uri.parse(row['source_page_url']));
        expect(VodPagePolicy.isPage(links.single['url']),true);
      }
    },timeout:const Timeout(Duration(minutes:3)));
    test('public movie sample',()async{
      final result=await ContentCategoryImportService.scan(movie);
      print('SAMPLE movie=${result.single["title"]} watch=${result.single["stream_sources"].length}');
      expect(result.single['stream_sources'].length,1);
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