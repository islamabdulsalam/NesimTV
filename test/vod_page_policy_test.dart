import 'package:flutter_test/flutter_test.dart';
import '../lib/vod_page_policy.dart';

void main() {
  test('accept player pages and keep direct playback separate', () {
    for (var i=1; i<=6; i++) {
      expect(VodPagePolicy.isPage('https://shooof.online/play/demo?serv=$i'), isTrue);
    }
    expect(VodPagePolicy.isPage('https://shooflive.vip/episode/demo/servers/'), isTrue);
    expect(VodPagePolicy.isPage('https://shooof.online.fake.test/play/demo'), isFalse);
    expect(VodPagePolicy.isPage('https://cdn.example.org/movie.mp4'), isFalse);
  });
  test('skip partial media and preserve the complete HLS URL', () {
    const hls = 'https://cdn.example.org/index-v1.m3u8?t=a%2Bb&e=20';
    expect(VodPagePolicy.choose(['https://cdn.example.org/seg.ts', 'https://cdn.example.org/video.mp4', hls]), hls);
    expect(VodPagePolicy.choose(['https://cdn.example.org/seg.ts', 'blob:test', null]), isEmpty);
    expect(VodPagePolicy.choose(['https://cdn.example.org/movie.mp4']), 'https://cdn.example.org/movie.mp4');
  });
}
