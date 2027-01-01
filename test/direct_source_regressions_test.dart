import 'package:flutter_test/flutter_test.dart';
import '../lib/content_category_import_service.dart';
import '../lib/content_page_import_service.dart';
import '../lib/direct_packages.dart';
import '../lib/playback_diagnostics.dart';
import '../lib/myseed.dart';
import '../lib/shoof.dart';
import '../lib/stream_source_detector.dart';

void main(){
  test('Shoof cloud excludes category cards and retains ordinary pagination',(){
    final root=Uri.parse('https://shooflive.cloud/turkish-series/');
    final result=ContentCategoryImportService.parseBrowsePage(root,'''
      <title>مسلسلات تركية</title>
      <a href="/arabic-series/"><img src="/category.jpg"><h3>مسلسلات عربية</h3></a>
      <a href="/series/مسلسل-اختبار/"><img src="/poster.jpg"><h3>مسلسل اختبار</h3></a>
      <a href="/turkish-series/page/2/">2</a>
    ''',type:'series');
    expect(result.items.single['title'],'مسلسل اختبار');
    expect(result.next,'https://shooflive.cloud/turkish-series/page/2/');
  });
  test('Akwam combines separate title and poster anchors and preserves filters',(){
    final root=Uri.parse('https://akwam.ss/series?section=32&category=0');
    final result=ContentCategoryImportService.parseBrowsePage(root,'''
      <title>مسلسلات</title>
      <a href="/series/123/example"><img src="/poster.jpg">←</a>
      <a href="/series/123/example">مسلسل اختبار</a>
      <a href="/series?page=2">2</a>
    ''',type:'series');
    expect(result.items.single['title'],'مسلسل اختبار');
    expect(Uri.parse(result.next!).queryParameters,{'section':'32','category':'0','page':'2'});
  });
  test('Shoof retains only actual declared choices, with Cdnplus first',(){
    final base=Uri.parse('https://shooflive.cloud/episode/example/servers/');
    final rows=Shoof.providers('''
      <li><a href="https://shooof.online/play/example?serv=2">AnaFast</a></li>
      <a href="https://shooof.online/play/example?serv=1">Cdnplus</a>
      <button data-url="https://shooof.online/play/example?serv=3">MP4Plus</button>
      <a href="https://shooof.online/play/example?serv=4">VidSpeed</a>
      <a href="https://example.org/player/demo">Voe</a>
      <a href="https://x.com/share">Twitter</a>
    ''',base:base);
    expect(rows.map((r)=>r['provider_name']).toList(),['Cdnplus','AnaFast','MP4Plus','VidSpeed','Voe']);
  });
  test('Akwam watch page lists one player, not trailer or download',(){
    final uri=Uri.parse('https://akwam.ss/watch/123/example');
    final rows=ContentPageImportService.parseAkwamWatchChoices(uri,'''
      <title>مشاهدة مسلسل اختبار</title><video controls></video><span>720p</span>
      <a href="https://www.youtube.com/watch?v=demo">إعلان</a>
      <a href="/download/123/example">تحميل</a>
    ''');
    expect(rows.single['url'],uri.toString());
    expect(rows.single['quality'],'720p');
  });
  test('MySeed preserves the five distinct public buttons and direct label',(){
    final watch=Uri.parse('https://myseed.sbs/مسلسل-اختبار/watch/');
    final rows=MySeed.choices(watch,'''
      <button data-server="0" data-qu="480" data-link="/player/0"><span>سيرفر ماي سيد المباشر</span></button>
      <li data-server="1" data-qu="480" data-link="/player/1">سيرفر 1</li>
      <li data-server="2" data-qu="480" data-link="/player/2">سيرفر 2</li>
      <li data-server="3" data-qu="480" data-link="/player/3">سيرفر 3</li>
      <li data-server="4" data-qu="480" data-link="/player/4">سيرفر 4</li>
    ''');
    expect(rows.length,5);
    expect(StreamSourceDetector.directCatalogueName(rows.first,0),'سيرفر مباشر');
    expect(StreamSourceDetector.directCatalogueName(rows[1],1),'السيرفر الثاني');
  });
  test('description contains the plot, not provider branding',(){
    final story=ContentPageImportService.publicStory('''
      <h2>قصة المسلسل</h2><p>تبدأ القصة حين ينتقل البطل إلى مدينة جديدة ويلتقي بأصدقائه القدامى.</p>
      <h2>معلومات</h2>
    ''');
    final cleaned=ContentPageImportService.cleanPublicDescription('$story\nشاهد على موقع ماي سيد الآن.');
    expect(cleaned,contains('مدينة جديدة'));
    expect(cleaned,isNot(contains('ماي سيد')));
  });
  test('same title across two sources keeps one card and all unique choices',(){
    final items=<String,Map<String,dynamic>>{};
    const pages=['https://one.example/movie/a','https://two.example/movie/a'];
    for(final page in pages){
      DirectCatalogueMerge.add(items,{'title':'فيلم اختبار 2026 مترجم','page_url':page,'media_type':'movie'},'movie');
    }
    expect(items.length,1);
    expect(items.values.single['_directPages'],pages);
    final rows=<Map<String,dynamic>>[];
    DirectCatalogueMerge.addServerChoices(rows,{'stream_sources':[
      {'url':'https://one.example/player/a','provider_name':'سيرفر مباشر'},
      {'url':'https://shared.example/player/b','provider_name':'Voe'}
    ]},pages[0]);
    DirectCatalogueMerge.addServerChoices(rows,{'stream_sources':[
      {'url':'https://shared.example/player/b','provider_name':'Voe'},
      {'url':'https://two.example/player/c','provider_name':'AnaFast'},
      {'url':'https://x.com/share'}
    ]},pages[1]);
    expect(rows.map((r)=>r['server_name']),['سيرفر مباشر','Voe','AnaFast']);
    expect(rows.map((r)=>r['catalogue_source']),['one.example','one.example','two.example']);
  });

  test('same work aliases join only compatible editions and release years',(){
    final items=<String,Map<String,dynamic>>{};
    DirectCatalogueMerge.add(items,{'page_url':'https://one.example/series/a','title':'مسلسل في السابعة عشر مترجم','release_year':2026,'media_type':'series'},'series');
    DirectCatalogueMerge.add(items,{'page_url':'https://two.example/series/b','title':'ما زلت في ١٧ مترجمة','media_type':'series'},'series');
    DirectCatalogueMerge.add(items,{'page_url':'https://three.example/series/c','title':'ما زلت في 17 مدبلج','media_type':'series'},'series');
    expect(items.length,2);
    expect(items.values.first['_directPages'],['https://one.example/series/a','https://two.example/series/b']);
    DirectCatalogueMerge.add(items,{'page_url':'https://four.example/series/d','title':'ما زلت في 17 مترجم','release_year':2020,'media_type':'series'},'series');
    expect(items.length,3);
  });
  test('priority is Cdnplus, Akwam, first MySeed then other declared choices',(){
    final rows=<Map<String,dynamic>>[];
    void add(String page,String host,String name,String quality){
      DirectCatalogueMerge.addServerChoices(rows,{'stream_sources':[{'url':host,'provider_name':name,'quality':quality}]},page);
    }
    add('https://myseed.sbs/demo','https://example.org/player/a','سيرفر مباشر','480');
    add('https://myseed.sbs/demo','https://example.org/player/b','Server 2','720p');
    add('https://shooflive.cloud/episode/demo','https://example.org/player/c','AnaFast','');
    add('https://akwam.ss/series/demo','https://example.org/player/d','سيرفر مباشر','720p');
    add('https://shooflive.cloud/episode/demo','https://example.org/player/e','Cdnplus','');
    DirectCatalogueMerge.orderServerChoices(rows);
    expect(rows.map((r)=>r['server_name']).toList(),['Cdnplus','أكوام','سيرفر مباشر','السيرفر الرابع','AnaFast']);
    expect(rows.map(DirectCatalogueMerge.qualityLabel).toList(),['متعددة الدقات','720p','480p','720p','']);
    expect(rows.map((r)=>r['sort_order']).toList(),[0,1,2,3,4]);
  });
  test('episode detail can declare choices directly, no invented endpoints',()async{
    final page=Uri.parse('https://shooflive.cloud/episode/example/');
    final rows=await Shoof.servers(page,'',(u)async=>u.path.endsWith('/servers/')?
      '<title>empty</title>':'<div data-provider="Cdnplus" data-player-url="https://example.org/player/demo">Cdnplus</div>');
    expect(rows.single['provider_name'],'Cdnplus');
  });
  test('diagnostics classify without revealing URLs or copying credentials',(){
    expect(PlaybackDiagnostics.classify('HTTP 403 https://example.org/?token=secret'),'رفض المصدر الوصول (401/403)');
    expect(PlaybackDiagnostics.classify('timeout'),contains('مهلة'));
    expect(PlaybackDiagnostics.publicHeaders({'user_agent':'Test Agent','request_headers':{'Authorization':'private','Cookie':'session','Referer':'https://example.org/page'}}),
      {'User-Agent':'Test Agent','Referer':'https://example.org/page'});
  });
}
