import 'package:flutter_test/flutter_test.dart';
import '../lib/live_audio_url.dart';
void main() {
 test('optional audio keeps original HTTP link', () {
  expect(optionalLiveAudioUrl(null), isNull);
  expect(optionalLiveAudioUrl('http://example.org:8080/audio.m3u8?key=a%2Fb'), 'http://example.org:8080/audio.m3u8?key=a%2Fb');
  expect(() => optionalLiveAudioUrl('file:///secret'), throwsFormatException);
 });
}
