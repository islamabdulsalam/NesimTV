import 'package:flutter_test/flutter_test.dart';

import '../lib/content_page_import_service.dart';

void main() {
  group('content page import filtering', () {
    test('rejects Akwam login routes', () {
      expect(ContentPageImportService.isRejectedContentPage(
        'https://akwam.ss/login',
      ), isTrue);
      expect(ContentPageImportService.isRejectedContentPage(
        'https://www.akwam.ss/account/sign-in',
      ), isTrue);
    });

    test('rejects Akwam homepage routes', () {
      expect(ContentPageImportService.isRejectedContentPage(
        'https://akwam.ss/',
      ), isTrue);
      expect(ContentPageImportService.isRejectedContentPage(
        'https://akwam.ss/home',
      ), isTrue);
    });

    test('rejects Akwam login and generic homepage titles on detail URLs', () {
      expect(ContentPageImportService.isRejectedContentPage(
        'https://akwam.ss/movie/some-slug', title: 'تسجيل الدخول - أكوام',
      ), isTrue);
      expect(ContentPageImportService.isRejectedContentPage(
        'https://akwam.ss/movie/some-slug', title: 'أكوام | الصفحة الرئيسية',
      ), isTrue);
    });

    test('rejects Akwam homepage SEO titles even on non-root URLs', () {
      expect(ContentPageImportService.isRejectedContentPage(
        'https://akwam.ss/movie/homepage-route',
        title: 'أكوام - أحدث الأفلام والمسلسلات',
      ), isTrue);
    });

    test('keeps real Akwam movie and series detail pages', () {
      expect(ContentPageImportService.isRejectedContentPage(
        'https://akwam.ss/movie/some-film', title: 'اسم الفيلم - أكوام',
      ), isFalse);
      expect(ContentPageImportService.isRejectedContentPage(
        'https://akwam.ss/series/some-series', title: 'اسم المسلسل - أكوام',
      ), isFalse);
    });

    test('rejects a category URL when the server returns an Akwam login page', () {
      expect(ContentPageImportService.isRejectedContentHtml(
        'https://akwam.ss/category/movies',
        '<html><head><title>تسجيل الدخول - أكوام</title></head></html>',
      ), isTrue);
    });

    test('rejects login routes on other sites too', () {
      expect(ContentPageImportService.isRejectedContentPage(
        'https://example.com/user/login', title: 'Welcome',
      ), isTrue);
    });
  });
}
