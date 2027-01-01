import '../lib/myseed.dart';
import '../lib/source_pairs.dart';
import '../lib/episode_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/supabase_service.dart';

void main() {
  final original=<String,dynamic>{'id':'a','title':'Buzzkill','release_year':2026,'source_page_url':'https://akwam.ss/movie/1'};
  final second=<String,dynamic>{'id':'b','title':'فيلم Buzzkill 2026 مترجم','release_year':2026,'_origin':'myseed'};
  test('Buzzkill has one poster and seven distinct sources',()async{
    final cards=await SupabaseService.groupForSearch([second,original],'movie',groupData:[]);
    expect(cards.single['id'],'a');
    expect(cards.single['_similarGroupMembers'],hasLength(2));
    final streams=SourcePairs.combine([
      for(var i=0;i<6;i++){'movie_id':'b','stream_url':'https://myseed.sbs/watch/#ms-480-$i'},
      {'movie_id':'a','stream_url':'https://cdn.example/original.mp4'},
      {'movie_id':'b','stream_url':'https://cdn.example/original.mp4'},
    ],['a','b']);
    expect(streams,hasLength(7));
    expect(streams.first['movie_id'],'a');
    expect(streams.last['server_name'],'S7');
  });
  test('avoid edition, remake, sequel and ambiguous collisions',(){
    for(final row in [
      {...second,'title':'فيلم Buzzkill 2026 مدبلج'},
      {...second,'release_year':2025},{...second,'title':'Buzzkill 2'},
      {...second,'release_year':null},{...second,'is_published':false}
    ]){expect(SourcePairs.index([original,row],'movie'),isEmpty);}
    expect(SourcePairs.index([original,second,{...second,'id':'c'}],'movie'),isEmpty);
  });
  test('two series sources expose one season episode with both ids',(){
    final rows=[{...original,'title':'The Cage'},{...second,'title':'مسلسل The Cage 2026 مترجم'}];
    final group=SourcePairs.apply(rows,SourcePairs.index(rows,'series')).single;
    expect(group['_joinedSources'],true);
    final eps=visibleSeasonEpisodes([{'id':'one','episode_number':1},{'id':'two','episode_number':1}],mergeEqualNumbers:true);
    expect(eps.single['_also'],hasLength(1));
  });
  test('source choices are isolated by user, page and lifetime',(){
    var now=DateTime.utc(2027);
    final store=WatchTargets(clock:()=>now);
    final p=Uri.parse('https://myseed.sbs/فيلم-buzzkill-2026/watch/');
    store.record('owner',p,{for(var i=0;i<6;i++)'ms-480-$i':'/choice/$i'});
    for(var i=0;i<6;i++){
      final page=p.replace(fragment:'ms-480-$i');
      expect(store.read('owner',page),'/choice/$i');
      expect(store.read('guest',page),isNull);
    }
    now=now.add(const Duration(seconds:61));
    expect(store.read('owner',p.replace(fragment:'ms-480-0')),isNull);
  });
  for (final type in ['series', 'movie']) {
    test('one searchable card per merged $type, restored after unmerge', () async {
      final records = <Map<String,dynamic>>[
        for (int i=1; i<=6; i++) {'id': '$i', 'title': 'المداح الجزء $i'},
        {'id':'7','title':'مستقل'},
      ];
      final cards = await SupabaseService.groupForSearch(records, type, groupData: [
        {'id':'g','content_type':type,'primary_id':'1','title':'المداح',
         'members':[for (int i=1;i<=6;i++) {'id':'$i','order':i}]}
      ]);
      expect(cards.length, 2);
      final matches = cards.where((card) => SupabaseService.searchMembers(card)
        .any((member) => member['title'].toString().contains('الجزء 5')));
      expect(matches.single['title'], 'المداح');
      expect(matches.single['_similarGroupMembers'], hasLength(6));
      expect(await SupabaseService.groupForSearch(records,type,groupData: []), hasLength(7));
    });
  }
}
