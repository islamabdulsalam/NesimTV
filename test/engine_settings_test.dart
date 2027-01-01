import 'package:flutter_test/flutter_test.dart';
import '../lib/engine_settings.dart';
import '../lib/dual_player.dart';

void main(){
  test('engine preferences independent and backwards compatible',(){
    final map=EngineSettings.decode('{"movie":"exo","series":"kit","channel":"exo"}');
    expect(EngineSettings.select('movie',map),isTrue);
    expect(EngineSettings.select('episode',map),isFalse);
    expect(EngineSettings.select('channel',map),isTrue);
    expect(EngineSettings.select('channel',map,separateAudio:true),isFalse);
    expect(EngineSettings.decode(EngineSettings.encode(map)),map);
    expect(EngineSettings.decode('bad').values.every((v)=>!v),isTrue);
    expect(EngineSettings.select('episode',{'series':true}),isTrue);
  });
  for(final exo in [true,false]){
    test('only one failover for primary exo=$exo',(){
      final route=EngineRoute(exo);
      expect(route.exo,exo);
      expect(route.advance(),isTrue);
      expect(route.exo,!exo);
      expect(route.advance(),isFalse);
      expect(route.exo,!exo);
    });
  }
  test('do not reuse a prepared engine after changing preference',(){
    final prepared=EngineRoute(false);
    expect(prepared.matchesPreference(false),isTrue);
    expect(prepared.matchesPreference(true),isFalse);
    expect(prepared.advance(),isTrue);
    // A legitimate one-time fallback still belongs to its original preference.
    expect(prepared.matchesPreference(false),isTrue);
    expect(prepared.matchesPreference(true),isFalse);
  });
  test('separate audio stays on MediaKit',(){
    final route=EngineRoute(false,allowSwitch:false);
    expect(route.advance(),isFalse);
    expect(route.exo,isFalse);
  });
}