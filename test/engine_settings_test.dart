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