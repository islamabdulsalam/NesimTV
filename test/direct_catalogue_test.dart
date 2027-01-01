
import 'package:flutter_test/flutter_test.dart';
import '../lib/content_category_import_service.dart';

void main(){
  final root=Uri.parse('https://myseed.sbs/category/netflix/netflix-movies/');
  test('browse loads cards only, preserves order and follows same category',(){
    final result=ContentCategoryImportService.parseBrowsePage(root,'''
      <html><title>قسم أفلام تجريبي</title>
      <a href="/category/netflix/netflix-series/">قسم آخر</a>
      <a class="movie__block" href="/فيلم-test-2026/">
        <img data-src="/posters/a.webp" src="data:image/png;base64,a"/>
        <h3>فيلم اختبار أ</h3>
      </a>
      <a class="movie__block" href="/فيلم-demo-2025/">
        <div style="background-image:url('/posters/b.jpg')"></div>
        <h3>فيلم اختبار ب</h3>
      </a>
      <a class="next page-numbers" href="/category/netflix/netflix-movies/page/2/">التالي</a>
      </html>
    ''');
    expect(result.items.length,2);
    expect(result.items.first['title'],'فيلم اختبار أ');
    expect(result.items.first['poster_url'],'https://myseed.sbs/posters/a.webp');
    expect(result.items.last['poster_url'],'https://myseed.sbs/posters/b.jpg');
    expect(result.items.every((r)=>r['media_type']=='movie'),isTrue);
    expect(result.next,'https://myseed.sbs/category/netflix/netflix-movies/page/2/');
    expect(result.items.every((r)=>!r.containsKey('stream_sources')),isTrue);
  });
  test('cross-category or external pagination is ignored',(){
    for(final href in ['/category/netflix/netflix-series/page/2/','https://example.com/page/2/']){
      final result=ContentCategoryImportService.parseBrowsePage(root,'<title>قسم أفلام</title><a class="next" href="$href">التالي</a>');
      expect(result.next,isNull);
    }
  });
  test('movie details are not MySeed category pages; public generic category cards are accepted',(){
    expect(()=>ContentCategoryImportService.parseBrowsePage(Uri.parse('https://myseed.sbs/فيلم-test/'),''),throwsFormatException);
    final result=ContentCategoryImportService.parseBrowsePage(Uri.parse('https://example.org/category/movies/'),
      '<title>أفلام</title><a href="/movie/test"><img src="/poster.png"><h3>فيلم Example 2026</h3></a>');
    expect(result.items.single['title'],'فيلم Example 2026');
    expect(result.items.single['media_type'],'movie');
  });
}
