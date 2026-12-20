import 'package:flutter_test/flutter_test.dart';
import '../lib/live_request_parser.dart';
void main(){
 test('relative GET and custom headers',(){
 final data=parseLiveHttpRequest('GET /stream.m3u8?x=a%2Fb HTTP/1.1\nHost: example.org:8080\nUser-Agent: curl/7.81.0\nX-Media-Access-Token: demo\nConnection: keep-alive',scheme:'http');
 expect(data['stream_url'],'http://example.org:8080/stream.m3u8?x=a%2Fb');
 expect(data['user_agent'],'curl/7.81.0');
 expect(data['request_headers'],{'x-media-access-token':'demo'});
 });
 test('absolute URL preserved and invalid host rejected',(){
 expect(parseLiveHttpRequest('GET http://example.org:8080/stream?token=a%2Fb HTTP/1.1')['stream_url'],'http://example.org:8080/stream?token=a%2Fb');
 expect(()=>parseLiveHttpRequest('GET /stream HTTP/1.1'),throwsFormatException);
 });
}
