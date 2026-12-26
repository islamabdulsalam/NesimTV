import 'package:flutter_test/flutter_test.dart';
import '../lib/series_metadata_repair.dart';
import '../lib/xtream_catalog.dart';

void main() {
  test('metadata repair fills blanks and leaves existing data untouched', () {
    final patch=SeriesMetadataRepair.additions(
      {'title':'Original','description':'Keep me','poster_url':null,'rating':null},
      {'title':'Other','description':'Wrong','poster_url':'https://example.com/poster.jpg',
        'rating':7.5,'source_page_url':'https://example.com/other','is_published':false}
    );
    expect(patch,{'poster_url':'https://example.com/poster.jpg','rating':7.5});
  });
  test('metadata repair rejects invalid image URL and invalid year', () {
    expect(SeriesMetadataRepair.additions({}, {'poster_url':'file:///tmp/image','release_year':50}),isEmpty);
  });
  test('known channel suffixes and exact aliases normalize without removing numbers', () {
    expect(xtreamChannelKey('AL MANAR 7/24 Q HD'),xtreamChannelKey('ALMANA'));
    expect(xtreamChannelDisplayName('ALMANAR NOT 24/7 VIP'), 'AL MANAR');
    expect(xtreamChannelKey('AL KASS 7 FHD'),isNot(xtreamChannelKey('AL KASS 8 FHD')));
    expect(xtreamChannelDisplayName('Q'),'Q');
  });
}
