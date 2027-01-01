import 'package:flutter_test/flutter_test.dart';
import '../lib/engine_settings.dart';
import '../lib/dual_player.dart';

void main(){
  test('engine preferences independent and backwards compatible',(){
    final map=EngineSettings.decode('{"movie":"exo","series":"kit","channel":"exo"}');
    expect(EngineSettings.select('movie',map),isTrue);
    expect(EngineSettings.select('episode',map),isFalse);
    expect(EngineSettings.select('channel',map),isTrue);
    expect(EngineSettings.decode(EngineSettings.encode(map)),map);
    expect(EngineSettings.decode('bad').values.every((v)=>!v),isTrue);
    expect(EngineSettings.select('episode',{'series':true}),isTrue);
  });
  test('automatic preferences and media routing are independent of manual mode',(){
    expect(EngineSettings.decodeModes('{"movie":"auto","series":"kit","channel":"exo"}'),
      {'movie':'auto','series':'kit','channel':'exo'});
    expect(EngineSettings.decodeModes('bad').values.every((v)=>v=='kit'),isTrue);
    for(final ext in ['mp4','m3u8','mpd']){
      expect(EngineSettings.autoExo('https://example.org/video.$ext',android:true),isTrue);
    }
    expect(EngineSettings.autoExo('https://example.org/video.mkv',android:true),isFalse);
    expect(EngineSettings.autoExo('https://example.org/video.m3u8',android:true,needsNative:true),isFalse);
    expect(EngineSettings.autoExo('https://example.org/video.mp4',android:false),isFalse);
  });
  for(final exo in [true,false]){
    test('engine choice remains fixed and stale warm sessions are detected: $exo',(){
      final route=EngineRoute(exo);
      expect(route.exo,exo);
      expect(route.matchesPreference(exo),isTrue);
      expect(route.matchesPreference(!exo),isFalse);
      expect(route.exo,exo);
    });
  }
}