import 'package:flutter_test/flutter_test.dart';
import '../lib/xtream_catalog.dart';

void main(){
  test('channel qualities share identity and channel numbers stay distinct',(){
    final catalogue=XtreamCatalog('channel',[{'id':'manual','name':'بين سبورت 1'}],{},[]);
    for(final name in ['BEIN SPORTS 1 HD','beIN SPORT 1 FHD','بين سبورت 1 4K','BEIN SPORTS 1 UHD','BEIN SPORTS 1HD','Bein Sports HD1 1080','BEIN SPORTS 1 2160','BEIN SPORTS 1 720','BEIN SPORTS 1 420','⚽ beIN SPORTS 1ᴴᴰ']){
      expect(catalogue.match({'name':name}).primaryId,'manual');
    }
    expect(catalogue.match({'name':'BEIN SPORTS 2 HD'}).primaryId,isNull);
    expect(catalogue.match({'name':'BEIN SPORTS 1 MAX'}).primaryId,isNull);
    expect(catalogue.match({'name':'|FR| BEIN SPORTS 1 HD'}).primaryId,isNull);
    expect(catalogue.match({'name':'BEIN SPORTS HD2 1080'}).primaryId,isNull);
  });

  test('clean decorated names while keeping identity, region and numbers',(){
    expect(xtreamChannelDisplayName('★★ ALWAN SPORT 1080 - FULL HD ■'),'ALWAN SPORT');
    expect(xtreamChannelDisplayName('  ألوان سبورت ١٠٨٠  '),'ألوان سبورت');
    expect(xtreamChannelDisplayName('⚽ beIN Newsᴴᴰ'),'BEIN NEWS');
    expect(xtreamChannelDisplayName('|BeiN| beIN Sports ENG 1'),'BEIN SPORTS ENG 1');
    expect(xtreamChannelDisplayName('|FR| BEIN SPORTS 1 HD'),'FR BEIN SPORTS 1');
    expect(xtreamChannelDisplayName('ON SPORT HD2 1080'),'ON SPORT 2');
    expect(xtreamChannelDisplayName('ALWAN SPORT FHD1080'),'ALWAN SPORT');
    expect(xtreamChannelDisplayName('ALWAN SPORT 1080FULLHD'),'ALWAN SPORT');
    expect(xtreamChannelDisplayName('ALWAN SPORT 4 K'),'ALWAN SPORT');
    expect(xtreamChannelDisplayName('Canal+ HD'),'CANAL+');
    expect(xtreamChannelDisplayName('1080 FHD'),'');
    expect(xtreamChannelKey('ALWAN SPORT 720p'),xtreamChannelKey('★★ ALWAN SPORT 1080 - FULL HD ■'));
    expect(xtreamChannelKey('BEIN SPORTS 1'),isNot(xtreamChannelKey('BEIN SPORTS 2')));
    expect(xtreamChannelKey('Canal+ HD'),isNot(xtreamChannelKey('Canal HD')));
    expect(xtreamChannelKey('BEIN SPORTS 1'),isNot(xtreamChannelKey('|FR| BEIN SPORTS 1 HD')));
  });

  test('categories are unique and keep original names',(){
    final result=xtreamCategories([
      {'category_id':'1','category_name':'مسلسلات عربية'},
      {'category_id':'2','category_name':'أفلام تركية'},
      {'category_id':'1','category_name':'اسم مكرر'},
      {'category_id':'','category_name':'invalid'},
    ]);
    expect(result.map((r)=>r['category_name']),['مسلسلات عربية','أفلام تركية']);
  });
  test('source direct URL is unchanged, including HTTP host port path and query',(){
    const url='http://stream.example.com:8080/movie/u/p/123.mkv?token=a%2Bb';
    final item={'direct_source':url,'container_extension':'mp4'};
    expect(xtreamDirectUrl(item),url);
    expect(xtreamExtension('movie',item,[]),'mkv');
    expect(xtreamExtension('channel',{},['m3u8']),'m3u8');
    expect(xtreamExtension('channel',{'container_extension':'m3u8'},['ts']),'m3u8');
    expect(xtreamDirectUrl({'direct_source':'ftp://example.com/x'}),isNull);
  });
  test('link the original movie rather than a source-owned duplicate',(){
    final catalog=XtreamCatalog('movie',[
      {'id':'manual','title':'الهيبة','release_year':2022},
      {'id':'duplicate','title':'الهيبة','release_year':2022},
    ],{'duplicate'},[]);
    expect(catalog.match({'name':'الهيبه (2022)'}).primaryId,'manual');
    expect(catalog.match({'name':'الهيبة (2023)'}).primaryId,isNull);
    final variants=XtreamCatalog('movie',[
      {'id':'a','title':'Movie Part 1'}, {'id':'b','title':'Movie Part 2'},
    ],{},[]);
    expect(variants.match({'name':'Movie Part 2'}).primaryId,'b');
  });
  test('ambiguous matches are not guessed',(){
    final catalog=XtreamCatalog('channel',[{'id':'one','name':'القناة الأولى'},{'id':'two','name':'القناة الاولى'}],{},[]);
    expect(catalog.match({'name':'القناة الاولى'}).ambiguous,isTrue);
  });
  test('match season records by displayed season, keeping original episode targets',(){
    final catalog=XtreamCatalog('series',[
      {'id':'s1','title':'The Simpsons الموسم الاول','release_year':2010},
      {'id':'s33','title':'The Simpsons الموسم الثالث و الثلاثون','release_year':2021},
    ],{},[
      {'id':'first','series_id':'s1','season_number':1},
      {'id':'last','series_id':'s33','season_number':1,'display_season_number':33},
    ]);
    final match=catalog.match({'name':'The Simpsons','year':2021});
    expect(match.records,hasLength(2));
    expect(catalog.matchingSeasons(match,1).single['id'],'first');
    expect(catalog.matchingSeasons(match,33).single['id'],'last');
    expect(catalog.matchingSeasons(match,34),isEmpty);
  });
  test('known manual group can include an unnumbered primary title',(){
    final catalog=XtreamCatalog('series',[
      {'id':'a','title':'الهيبة'},
      {'id':'b','title':'الهيبة الموسم الثاني'},
    ],{},[],groups:[{'primary_id':'a','members':[{'id':'a'},{'id':'b'}]}]);
    final match=catalog.match({'name':'الهيبة'});
    expect(match.primaryId,'a');expect(match.records,hasLength(2));
  });
}
