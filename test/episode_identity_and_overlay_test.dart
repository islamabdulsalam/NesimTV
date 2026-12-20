import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import '../lib/episode_identity.dart';
import '../lib/transparent_overlay_image.dart';

void main() {
  test('legacy remote page number is consolidated with real episode and retains all playback IDs', () {
    final page='https://akwam.ss/episode/8992/example/episode-title';
    final rows = visibleSeasonEpisodes([
      {'id':'normal','episode_number':1,'season_id':'season','source_page_url':page},
      {'id':'legacy','episode_number':8992,'season_id':'season','source_page_url':page},
      {'id':'real-high','episode_number':8993,'season_id':'season','source_page_url':'https://akwam.ss/episode/10/other'},
    ],mergeEqualNumbers:false);
    expect(rows.map((r)=>r['episode_number']),[1,8993]);
    expect(rows.first['_also'],['legacy']);
    expect(rows.first['id'],'normal');
    expect(akwamEpisodePageId(page),8992);
    expect(resolveAkwamEpisodeOrdinal(Uri.parse(page),[8992,1]),1);
    expect(resolveAkwamEpisodeOrdinal(Uri.parse(page),[8992,null]),isNull);
  });
  test('duplicate metadata across merged seasons attaches all associated IDs', () {
    final page='https://akwam.ss/episode/8992/example';
    final rows=visibleSeasonEpisodes([
      {'id':'a','episode_number':1,'season_id':'a','source_page_url':page,'created_at':'2020'},
      {'id':'old','episode_number':8992,'season_id':'a','source_page_url':page},
      {'id':'b','episode_number':1,'season_id':'b','created_at':'2019'},
    ],mergeEqualNumbers:true);
    expect(rows.length,1);
    expect(rows.single['id'],'b');
    expect(rows.single['_also'],containsAll(['a','old']));
  });
  test('no guessing when page is shared by conflicting numbers', () {
    final page='https://akwam.ss/episode/8992/example';
    final rows=visibleSeasonEpisodes([
      {'id':'a','episode_number':1,'source_page_url':page},
      {'id':'b','episode_number':2,'source_page_url':page},
      {'id':'c','episode_number':8992,'source_page_url':page},
    ],mergeEqualNumbers:false);
    expect(rows.length,3);
    expect(akwamEpisodePageId('https://other.example/episode/8992/example'),isNull);
  });
  test('opaque black edge becomes transparent but black detail inside logo is retained', () {
    final rgba=Uint8List(5*5*4);
    for(var p=0;p<25;p++){
      final x=p%5,y=p~/5;
      final value=x>0&&x<4&&y>0&&y<4&&p!=12?255:0;
      rgba.setRange(p*4,p*4+4,[value,value,value,255]);
    }
    final filtered=removeOpaqueBlackBorder(rgba,5,5)!;
    expect(filtered[3],0);
    expect(filtered[12*4+3],255);
    expect(filtered[6*4],255);
    expect(rgba[3],255);
  });
  test('transparent logos and logos without black border are left unchanged', () {
    expect(removeOpaqueBlackBorder(Uint8List.fromList([0,0,0,0,0,0,0,255]),2,1),isNull);
    expect(removeOpaqueBlackBorder(Uint8List.fromList([255,255,255,255]),1,1),isNull);
  });
}
