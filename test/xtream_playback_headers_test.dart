import 'package:flutter_test/flutter_test.dart';
import 'package:sham_tv/live_request_parser.dart';
import 'package:sham_tv/xtream_playback_headers.dart';

void main() {
  test('raw request distributes headers without retaining the channel URL', () {
    final result = xtreamPlaybackFieldsFromRequest(parseLiveHttpRequest(
      'GET /live/example.m3u8 HTTP/1.1\nHost: example.com\nUser-Agent: Player\nReferer: https://example.com/\nOrigin: https://example.com\nCookie: sample=1\nX-Example: a:b\nConnection: keep-alive',
    ));
    expect(result['user_agent'], 'Player');
    expect(result['referer'], 'https://example.com/');
    expect(result['origin'], 'https://example.com');
    expect(result['cookie'], 'sample=1');
    expect(result['request_headers'], {'x-example':'a:b'});
    expect(result.containsKey('stream_url'), isFalse);
  });
  test('full URL plus headers and empty headers are supported', () {
    final result = xtreamPlaybackFieldsFromRequest(parseLiveHttpRequest(
      'http://example.com/live/1.ts\nUser-Agent: Test',
    ));
    expect(result['user_agent'], 'Test');
    expect(result['referer'], '');
    expect(result['request_headers'], isEmpty);
    expect(result.containsKey('stream_url'), isFalse);
  });
}
