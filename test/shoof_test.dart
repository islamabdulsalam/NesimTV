import 'package:flutter_test/flutter_test.dart';
import '../lib/shoof.dart';

void main(){
  final series=Uri.parse('https://shooflive.vip/series/مسلسل-وادي-الذئاب/');
  final episode=Uri.parse('https://shooflive.vip/episode/مسلسل-وادي-الذئاب-الحلقة-1-مترجمة/');
  test('catalogue keeps parents and separates movies',(){
    expect(Shoof.kind(series),'series');
    expect(Shoof.kind(Uri.parse('https://shooflive.vip/movies/title/')),'movie');
    expect(Shoof.parent(episode,'<a href="/series/مسلسل-آخر/">آخر</a><a href="$series">الحلقات</a>'),series);
    expect(Shoof.kind(Uri.parse('https://other.invalid/series/test/')),'');
  });
  test('descending, repeated and related cards',(){
    final html=[for(int i=54;i>0;i--) '<a href="/episode/مسلسل-وادي-الذئاب-الحلقة-$i-مترجمة/">الحلقة$i</a>',
      '<a href="$episode">1</a>','<a href="/episode/مسلسل-آخر-الحلقة-99/">99</a>',
      '<a href="/episode/مسلسل-وادي-الذئاب-الحلقة-55/">قريباً</a>'].join();
    final rows=Shoof.listing(series,html);
    expect(rows.map((r)=>r['episode_number']),List.generate(54,(i)=>i+1));
    expect(rows.first['source_page_url'],episode.toString());
  });
  test('match only the same title and compatible year',(){
    const old={'title':'وادي الذئاب','release_year':2003};
    expect(Shoof.matchesTitle('مسلسل وادي الذئاب مترجم',2003,old),true);
    expect(Shoof.matchesTitle('مسلسل وادي الذئاب',2015,old),false);
    expect(Shoof.matchesTitle('مسلسل وادي الذئاب الكمين',2003,old),false);
  });
  test('season identity and editions',(){
    final rows=Shoof.listing(series,'<a href="$episode">1</a><a href="/episode/مسلسل-وادي-الذئاب-الموسم-الثاني-الحلقة-١/">1</a>');
    expect(rows.map((r)=>r['season_number']),[1,2]);
    expect(Shoof.key('مسلسل وادي الذئاب مترجم'),Shoof.key('وادي الذئاب'));
    expect(Shoof.edition('مدبلجة'),isNot(Shoof.edition('مترجمة')));
  });
  test('expand public embeds and deduplicate stable pages',()async{
    final rows=await Shoof.servers(episode,'',(u)async=>u.host==episode.host
        ? '<iframe src="https://shooof.online/albaplayer/1"></iframe>'
        : '<a href="https://shooof.online/play/1"></a><a href="https://shooof.online/play/1"></a><a href="https://shooof.online/play/2"></a>');
    expect(rows.length,2);
  });
  test('fill an empty record and match legacy servers suffix',(){
    expect(Shoof.canFill(null,episode.toString(),false),true);
    expect(Shoof.canFill(null,episode.toString(),true),false);
    expect(Shoof.canFill('${episode}servers/',episode.toString(),true),true);
    expect(Shoof.canFill('${episode}servers/',episode.toString().replaceFirst('-1-','-2-'),true),false);
  });
  test('refresh isolates provider and retains old rows on empty results',(){
    const row={'source_page_url':'one','stream_url':'https://shooof.online/play/1','is_active':true};
    expect(Shoof.stale(row,'two',{'next'}),false);
    expect(Shoof.stale(row,'one',{}),false);
    expect(Shoof.stale(row,'one',{row['stream_url'] as String}),false);
    expect(Shoof.stale(row,'one',{'next'}),true);
    expect(Shoof.stale({...row,'is_active':false},'one',{'next'}),false);
  });
}