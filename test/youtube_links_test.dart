import 'package:flutter_test/flutter_test.dart';
import '../lib/sham_youtube_video.dart';
void main(){
  test('YouTube watch, short, live and embed forms',(){
    const id='aBcDeFgHiJ1';
    expect(youtubeVideoId('https://www.youtube.com/watch?v=$id'),id);
    expect(youtubeVideoId('https://youtu.be/$id?t=12'),id);
    expect(youtubeVideoId('https://youtube.com/live/$id'),id);
    expect(youtubeVideoId('https://www.youtube-nocookie.com/embed/$id'),id);
    expect(youtubeVideoId('https://youtube.com/shorts/$id'),id);
  });
  test('Lookalike or malformed YouTube URL rejected',(){
    expect(youtubeVideoId('https://youtube.com.evil.example/watch?v=aBcDeFgHiJ1'),isNull);
    expect(youtubeVideoId('https://youtube.com/watch?v=abc'),isNull);
    expect(youtubeVideoId('https://youtube.com@evil.example/watch?v=aBcDeFgHiJ1'),isNull);
    expect(youtubeVideoId('https://youtube.com/playlist?list=PLcourse'),isNull);
  });
  test('Playlist links and combined video list recognized',(){
    expect(youtubePlaylistId('https://www.youtube.com/playlist?list=PLcourse'),'PLcourse');
    expect(youtubePlaylistId('https://www.youtube.com/watch?v=aBcDeFgHiJ1&list=PLcourse'),'PLcourse');
    expect(youtubePlaylistId('https://www.youtube.com/playlist?list=WL'),isNull);
    expect(youtubePlaylistId('https://example.com/playlist?list=PLcourse'),isNull);
  });
}
