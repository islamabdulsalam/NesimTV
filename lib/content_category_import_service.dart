import 'myseed.dart';
import 'shoof.dart';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'content_page_import_service.dart';

/// Discovers public detail pages from a public category/listing page.
/// It follows ordinary pagination only and never bypasses access controls.
class ContentCategoryImportService {
  static const int maxPages = 5000;
  static const int maxItems = 20000;
  static const int detailBatchSize = 50;
  static const int detailConcurrency = 2;
  static const int maxHtmlBytes = 2 * 1024 * 1024;


  /// Load one public catalogue page. No detail-page requests or database writes.
  static Future<({List<Map<String,dynamic>> items,String? next})> browsePage(String rawUrl) async {
    final uri=_validatedUri(rawUrl);
    if(!MySeed.site(uri)||!uri.path.startsWith('/category/')){
      throw const FormatException('أدخل رابط قسم ماي سيد');
    }
    final html=await _fetch(uri);
    return parseBrowsePage(uri,html);
  }

  static ({List<Map<String,dynamic>> items,String? next}) parseBrowsePage(Uri uri,String html){
    if(!MySeed.site(uri)||!uri.path.startsWith('/category/'))throw const FormatException('رابط القسم غير صالح');
    if(ContentPageImportService.isRejectedContentHtml(uri.toString(),html))throw const FormatException('المصدر لم يعرض القسم المطلوب');
    final items=_extractCards(html,uri,100,browse:true);
    final next=_findNextPage(html,uri);
    String section(Uri value)=>value.path.replaceFirst(RegExp(r'/page/\d+/?
    return (items:items,next:validNext?next.toString():null);
  }

  static String _mySeedPoster(String anchor,Uri base){
    final image=RegExp(r'<img\b[^>]*>',caseSensitive:false).firstMatch(anchor);
    final attrs=image==null?<String,String>{}:_attributes(image.group(0)!);
    final css=RegExp(r'''background-image\s*:\s*url\(\s*["']?([^"')]+)''',caseSensitive:false).firstMatch(anchor)?[1];
    final candidates=[attrs['data-src'],attrs['data-lazy-src'],attrs['data-original'],attrs['src'],css];
    for(final value in candidates){
      final raw=_clean(value);
      if(raw.isEmpty||raw.startsWith('data:'))continue;
      try{
        final imageUri=_validatedUri(base.resolve(raw).toString());
        if(imageUri.scheme=='https')return imageUri.toString();
      }catch(_){}
    }
    return '';
  }

  static Future<List<Map<String, dynamic>>> scan(
    String rawUrl, {
    int pageLimit = 0,
    int itemLimit = maxItems,
    Future<void> Function()? onProgress,
    Future<List<Map<String, dynamic>>> Function(String url)? dynamicServerResolver,
  }) async {
    var current = _validatedUri(rawUrl);
    if (ContentPageImportService.isRejectedContentPage(current.toString())) {
      throw const ContentPageNotImportableException(
        'رابط تسجيل الدخول أو الصفحة الرئيسية ليس رابط قسم محتوى. أدخل رابط قسم الأفلام أو المسلسلات.',
      );
    }
    if(MySeed.site(current) && MySeed.kind(MySeed.detail(current)).isNotEmpty){
      return [await ContentPageImportService.inspect(current.toString())];
    }
    if (Shoof.site(current)) {
      if(current.path.endsWith('/servers/')) current=Uri.https(current.host,current.pathSegments.take(2).join('/')+'/');
      if (Shoof.kind(current).isNotEmpty) return [await ContentPageImportService.inspect(current.toString())];
    }
    final visitedPages = <String>{};
    final candidates = <String, Map<String, dynamic>>{};
    var scanIncomplete = false;

    final isAkwamPaginatedSection =
        (current.host.toLowerCase() == 'akwam.ss' ||
            current.host.toLowerCase().endsWith('.akwam.ss')) &&
        RegExp(r'^/(movies|series)(/|$)').hasMatch(current.path);
    if (pageLimit != 0 && (pageLimit < 1 || pageLimit > 100)) {
      throw Exception('عدد الصفحات يجب أن يكون بين 1 و100، أو اختر جلب القسم بالكامل');
    }

    final sectionUri = current;
    final fullSection = pageLimit == 0;
    final pageCeiling = fullSection ? maxPages : pageLimit;
    int? discoveredLastPage;
    for (var page = 1; page <= pageCeiling && candidates.length < itemLimit; page++) {
      await onProgress?.call();
      final pageUri = isAkwamPaginatedSection
          ? sectionUri.replace(queryParameters: {
              ...sectionUri.queryParameters,
              'page': '$page',
            })
          : current;
      if (!visitedPages.add(pageUri.toString())) break;
      String html;
      try {
        html = await _fetchWithRetry(pageUri);
      } catch (_) {
        if (candidates.isEmpty) rethrow;
        scanIncomplete = true;
        break;
      }
      if (ContentPageImportService.isRejectedContentHtml(pageUri.toString(), html)) {
        if (candidates.isEmpty) {
          throw const ContentPageNotImportableException(
            'الموقع أعاد صفحة تسجيل الدخول أو الصفحة الرئيسية بدلاً من صفحة القسم.',
          );
        }
        scanIncomplete = true;
        break;
      }
      final candidateCountBeforePage = candidates.length;
      final pageItems = _extractCards(html, pageUri, itemLimit);
      for (final candidate in pageItems) {
        candidates.putIfAbsent(candidate['page_url'] as String, () => candidate);
        if (candidates.length >= itemLimit) break;
      }
      if (isAkwamPaginatedSection) {
        if (!fullSection) continue;
        final last = _findLastPageNumber(html, pageUri);
        if (last != null && (discoveredLastPage == null || last > discoveredLastPage)) discoveredLastPage = last;
        if (discoveredLastPage != null && page >= discoveredLastPage) break;
        if (pageItems.isEmpty || candidates.length == candidateCountBeforePage) break;
        continue;
      }
      final next = _findNextPage(html, pageUri);
      if (next == null || visitedPages.contains(next.toString())) break;
      current = next;
    }

    final results = <Map<String, dynamic>>[];
    final ordered = candidates.values.toList();

    // Inspect a limited number of detail pages at a time. Each batch is
    // processed with low concurrency to avoid overwhelming the source site
    // and to keep memory/network pressure predictable for large imports.
    for (var batchStart = 0;
        batchStart < ordered.length;
        batchStart += detailBatchSize) {
      final detailBatch = ordered.skip(batchStart).take(detailBatchSize).toList();
      for (var start = 0; start < detailBatch.length; start += detailConcurrency) {
        await onProgress?.call();
        final batch = detailBatch.skip(start).take(detailConcurrency);
        final inspected = await Future.wait(batch.map((candidate) async {
        try {
          final details = await ContentPageImportService.inspect(
            candidate['page_url'].toString(),
            dynamicServerResolver: dynamicServerResolver,
          );
          final inspectedTitle = details['title']?.toString() ?? '';
          if (ContentPageImportService.isRejectedContentPage(
            candidate['page_url'].toString(), title: inspectedTitle,
          )) return null;
          return <String, dynamic>{
            ...candidate,
            ...details,
            'page_url': details['page_url']??candidate['page_url'],
            'title': _first(details['title'], candidate['title']),
            'poster_url': _first(details['poster_url'], candidate['poster_url']),
            'category': _first(details['category'], candidate['category']),
          };
        } on ContentPageNotImportableException {
          return null;
        } catch (_) {
          if(MySeed.site(Uri.tryParse(candidate['page_url'].toString())))return null;
          if(Shoof.site(Uri.tryParse(candidate['page_url'].toString()))) return null;
          final candidateTitle = candidate['title']?.toString() ?? '';
          if (candidateTitle.trim().isEmpty ||
              ContentPageImportService.isRejectedContentPage(
                candidate['page_url'].toString(), title: candidateTitle,
              )) return null;
          final fallback = Map<String, dynamic>.from(candidate);
          if (dynamicServerResolver != null) {
            try {
              final dynamicServers = await dynamicServerResolver(
                candidate['page_url'].toString(),
              );
              if (dynamicServers.isNotEmpty) {
                fallback['stream_sources'] = dynamicServers
                    .take(40)
                    .map((server) => Map<String, dynamic>.from(server))
                    .toList();
              }
            } catch (_) {
              // Keep the discovered content card even if dynamic inspection fails.
            }
          }
          return fallback;
        }
        }));
        results.addAll(inspected.whereType<Map<String, dynamic>>());
      }
      // Small pause between groups of detail pages; the UI remains responsive.
      if (batchStart + detailBatchSize < ordered.length) {
        await Future.delayed(const Duration(milliseconds: 750));
      }
    }
    if (scanIncomplete) {
      for (final item in results) {
        item['_scan_incomplete'] = true;
      }
    }
    if(MySeed.site(current))return {for(final r in results) r['page_url'].toString():r}.values.toList();
    return results;
  }

  static Uri _validatedUri(String raw) {
    // Accept URLs copied from Markdown links or chat messages.
    var cleaned = raw.trim().replaceAll(r'\&', '&');
    final markdownTarget = RegExp(r'\]\((https?://[^)\s]+)\)', caseSensitive: false)
        .firstMatch(cleaned);
    if (markdownTarget != null) {
      cleaned = markdownTarget.group(1)!;
    } else {
      final embeddedUrl = RegExp(r'https?://[^\s<>"\]]+', caseSensitive: false)
          .firstMatch(cleaned);
      if (embeddedUrl != null) cleaned = embeddedUrl.group(0)!;
    }
    cleaned = cleaned.replaceFirst(RegExp(r'[),.;]+$'), '');
    final uri = Uri.tryParse(cleaned);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.hasPort && uri.port != 80 && uri.port != 443)) {
      throw Exception('أدخل رابط صفحة صحيح يبدأ بـ HTTPS أو HTTP');
    }
    final host = uri.host.toLowerCase();
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        host == '0.0.0.0' ||
        host == '::1' ||
        host.startsWith('127.') ||
        host.startsWith('10.') ||
        host.startsWith('192.168.') ||
        RegExp(r'^172\.(1[6-9]|2[0-9]|3[0-1])\.').hasMatch(host)) {
      throw Exception('لا يمكن تحليل روابط الشبكات المحلية');
    }
    return uri;
  }

  static Future<String> _fetch(Uri uri, {int redirectCount = 0}) async {
    if (redirectCount > 4) throw Exception('تجاوز الموقع عدد التحويلات المسموح');
    final client = http.Client();
    try {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll({
          'User-Agent': 'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
          'Accept': 'text/html,application/xhtml+xml;q=0.9,*/*;q=0.5',
          'Accept-Language': 'ar,en-US;q=0.9,en;q=0.8',
          'Cache-Control': 'no-cache',
        });
      final streamed = await client.send(request).timeout(const Duration(seconds: 18));
      if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
        final location = streamed.headers['location'];
        await streamed.stream.drain();
        if (location == null || location.isEmpty) throw Exception('الموقع أعاد تحويل غير صالح للرابط');
        final redirected = _validatedUri(uri.resolve(location).toString());
        if (redirected.host != uri.host) throw Exception('تم إيقاف تحويل الرابط إلى نطاق خارجي مختلف');
        return _fetch(redirected, redirectCount: redirectCount + 1);
      }
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        await streamed.stream.drain();
        throw Exception('الموقع رفض قراءة الصفحة (HTTP ${streamed.statusCode})');
      }
      final response = await http.Response.fromStream(streamed);
      if (response.bodyBytes.length > maxHtmlBytes) throw Exception('حجم صفحة الموقع أكبر من الحد المسموح للتحليل');
      final type = response.headers['content-type']?.toLowerCase() ?? '';
      if (type.isNotEmpty && !type.contains('text/html') && !type.contains('application/xhtml')) {
        throw Exception('الرابط لا يشير إلى صفحة HTML');
      }
      return utf8.decode(response.bodyBytes, allowMalformed: true);
    } finally {
      client.close();
    }
  }

  static Future<String> _fetchWithRetry(Uri uri) async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        return await _fetch(uri);
      } catch (error) {
        lastError = error;
        if (attempt < 2) {
          await Future.delayed(Duration(milliseconds: 700 * (attempt + 1)));
        }
      }
    }
    throw Exception('تعذر قراءة صفحة القسم بعد 3 محاولات: $lastError');
  }

  static List<Map<String, dynamic>> _extractCards(String html, Uri base, int itemLimit,{bool browse=false}) {
    final found = <String, Map<String, dynamic>>{};
    final anchorPattern = RegExp(r'<a\b[^>]*>[\s\S]*?</a>', caseSensitive: false);
    for (final match in anchorPattern.allMatches(html)) {
      final anchor = match.group(0)!;
      final opening = RegExp(r'<a\b[^>]*>', caseSensitive: false).firstMatch(anchor)?.group(0);
      if (opening == null) continue;
      final attrs = _attributes(opening);
      final href = (attrs['href'] ?? '').trim();
      if (href.isEmpty || href.startsWith('#') || href.toLowerCase().startsWith('javascript:')) continue;
      final resolved = _validatedCandidate(base, href);
      if (resolved == null || resolved.host != base.host) continue;
      if(MySeed.site(base)){
        if(!opening.contains('movie__block') || MySeed.kind(resolved).isEmpty) continue;
        final canonical=MySeed.detail(resolved).toString();
        if(!browse){
          found[canonical]={'page_url':canonical,'title':MySeed.parts(resolved).last};
          if(found.length>=itemLimit)break;
          continue;
        }
        final headings=RegExp(r'<h[1-6]\b[^>]*>([\s\S]*?)</h[1-6]>',caseSensitive:false).allMatches(anchor);
        final heading=headings.isEmpty?null:headings.last;
        final title=_first(_clean(heading?[1]),_first(_clean(attrs['title']),MySeed.parts(resolved).last.replaceAll('-',' ')));
        found[canonical]={'page_url':canonical,'title':title,'poster_url':_mySeedPoster(anchor,base),'media_type':MySeed.kind(MySeed.detail(resolved))};
        if(found.length>=itemLimit)break;
        continue;
      }
      if(Shoof.site(base) && !{'series','movie'}.contains(Shoof.kind(resolved))) continue;
      final path = resolved.path.toLowerCase();
      if (ContentPageImportService.isRejectedContentPage(resolved.toString())) continue;
      if (path.isEmpty || path == '/' || RegExp(r'\.(jpg|jpeg|png|webp|gif|css|js|pdf|zip)$').hasMatch(path)) continue;

      final imageMatch = RegExp(r'<img\b[^>]*>', caseSensitive: false).firstMatch(anchor);
      var poster = '';
      if (imageMatch != null) {
        final imageAttrs = _attributes(imageMatch.group(0)!);
        poster = imageAttrs['data-src'] ?? imageAttrs['data-lazy-src'] ?? imageAttrs['src'] ?? imageAttrs['data-original'] ?? '';
        final imageUri = Uri.tryParse(poster);
        if (imageUri != null) poster = base.resolveUri(imageUri).toString();
      }
      final title = _clean(attrs['title'] ?? (imageMatch == null ? anchor : anchor.replaceFirst(imageMatch.group(0)!, '')));
      final pathLooksLikeContent = RegExp(r'/(movie|movies|film|films|series|tv|show|shows|anime|watch|content)/').hasMatch(path);
      final hasDescriptiveSlug = path.split('/').where((part) => part.isNotEmpty).length >= 2 &&
          !RegExp(r'/(page|category|tag|genre|author|login|register)/').hasMatch(path);
      if (title.length < 2 ||
          ContentPageImportService.isRejectedContentPage(resolved.toString(), title: title) ||
          (!pathLooksLikeContent && poster.isEmpty && !hasDescriptiveSlug)) continue;

      final url = resolved.removeFragment().toString();
      final category = _extractAkwamCategories(html, match.start, match.end);
      found[url] = {
        'page_url': url,
        'title': title,
        'poster_url': poster,
        if (category.isNotEmpty) 'category': category,
      };
      if (found.length >= itemLimit) break;
    }
    return found.values.toList();
  }

  static String _extractAkwamCategories(String html, int anchorStart, int anchorEnd) {
    // Akwam places genre labels in the visible metadata of each movie card.
    // Include the poster/title anchor and its trailing metadata, stopping at
    // the next link so labels from the following card are not mixed in.
    final nextAnchor = RegExp(r'<a\b', caseSensitive: false)
        .firstMatch(html.substring(anchorEnd));
    final end = nextAnchor == null
        ? (anchorEnd + 1200).clamp(0, html.length).toInt()
        : (anchorEnd + nextAnchor.start).clamp(0, html.length).toInt();
    final snippet = html.substring(anchorStart, end);
    final visible = _clean(snippet)
        .replaceAll(RegExp(r'\b(?:WEB-DL|BluRay|HDRip|HDTV|NETFLIX|CAM)\b', caseSensitive: false), ' ')
        .toLowerCase();
    const genres = [
      'رسوم متحركة', 'خيال علمي', 'سيرة ذاتية', 'أكشن', 'اكشن',
      'مغامرة', 'كوميديا', 'كوميدي', 'جريمة', 'وثائقي', 'دراما',
      'عائلي', 'فانتازيا', 'تاريخي', 'رعب', 'موسيقي', 'موسيقى',
      'غموض', 'رومانسي', 'رومانسية', 'إثارة', 'اثارة', 'حربي',
      'غربي', 'رياضي', 'أنمي', 'انمي', 'مدبلج', 'أطفال', 'اطفال',
    ];
    final found = <String>[];
    for (final genre in genres) {
      if (visible.contains(genre.toLowerCase()) && !found.contains(genre)) {
        found.add(genre);
      }
    }
    return found.join('، ');
  }

  static Uri? _validatedCandidate(Uri base, String href) {
    try { return _validatedUri(base.resolve(href).toString()); } catch (_) { return null; }
  }

  static int? _findLastPageNumber(String html, Uri base) {
    final pages = <int>[];
    for (final match in RegExp(r'<a\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final attrs = _attributes(match.group(0)!);
      final href = attrs['href'] ?? '';
      if (href.isEmpty) continue;
      final uri = _validatedCandidate(base, href);
      if (uri == null || uri.host != base.host) continue;
      final queryPage = int.tryParse(uri.queryParameters['page'] ?? '');
      if (queryPage != null && queryPage > 0 && queryPage <= maxPages) pages.add(queryPage);
      final pathMatch = RegExp(r'/(?:page|p)/(\d+)/?$', caseSensitive: false).firstMatch(uri.path);
      final pathPage = int.tryParse(pathMatch?.group(1) ?? '');
      if (pathPage != null && pathPage > 0 && pathPage <= maxPages) pages.add(pathPage);
    }
    if (pages.isEmpty) return null;
    return pages.reduce((a, b) => a > b ? a : b);
  }

  static Uri? _findNextPage(String html, Uri base) {
    for (final match in RegExp(r'<a\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final attrs = _attributes(match.group(0)!);
      final rel = (attrs['rel'] ?? '').toLowerCase();
      final label = _clean(attrs['aria-label'] ?? attrs['title'] ?? '');
      final href = attrs['href'] ?? '';
      if (href.isEmpty) continue;
      final isNext = (MySeed.site(base) && (attrs['class']??'').split(' ').contains('next')) || rel.split(RegExp(r'\s+')).contains('next') ||
          RegExp(r'^(next|التالي|التالية|›|»|→)$', caseSensitive: false).hasMatch(label);
      if (!isNext) continue;
      final uri = _validatedCandidate(base, href);
      if (uri != null && uri.host == base.host &&
          !ContentPageImportService.isRejectedContentPage(uri.toString())) return uri;
    }
    return null;
  }
  static Map<String, String> _attributes(String tag) {
    final result = <String, String>{};
    final pattern = RegExp(r'''([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''');
    for (final match in pattern.allMatches(tag)) {
      result[match.group(1)!.toLowerCase()] = match.group(2) ?? match.group(3) ?? match.group(4) ?? '';
    }
    return result;
  }

  static String _clean(dynamic value) {
    if (value == null) return '';
    return value.toString().replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll('&amp;', '&').replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'").replaceAll('&nbsp;', ' ')
        .replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _first(dynamic first, dynamic second) {
    final a = first?.toString().trim() ?? '';
    return a.isNotEmpty ? a : second?.toString().trim() ?? '';
  }


}
),'/').replaceFirst(RegExp(r'/
    return (items:items,next:validNext?next.toString():null);
  }

  static String _mySeedPoster(String anchor,Uri base){
    final image=RegExp(r'<img\b[^>]*>',caseSensitive:false).firstMatch(anchor);
    final attrs=image==null?<String,String>{}:_attributes(image.group(0)!);
    final css=RegExp(r'''background-image\s*:\s*url\(\s*["']?([^"')]+)''',caseSensitive:false).firstMatch(anchor)?[1];
    final candidates=[attrs['data-src'],attrs['data-lazy-src'],attrs['data-original'],attrs['src'],css];
    for(final value in candidates){
      final raw=_clean(value);
      if(raw.isEmpty||raw.startsWith('data:'))continue;
      try{
        final imageUri=_validatedUri(base.resolve(raw).toString());
        if(imageUri.scheme=='https')return imageUri.toString();
      }catch(_){}
    }
    return '';
  }

  static Future<List<Map<String, dynamic>>> scan(
    String rawUrl, {
    int pageLimit = 0,
    int itemLimit = maxItems,
    Future<void> Function()? onProgress,
    Future<List<Map<String, dynamic>>> Function(String url)? dynamicServerResolver,
  }) async {
    var current = _validatedUri(rawUrl);
    if (ContentPageImportService.isRejectedContentPage(current.toString())) {
      throw const ContentPageNotImportableException(
        'رابط تسجيل الدخول أو الصفحة الرئيسية ليس رابط قسم محتوى. أدخل رابط قسم الأفلام أو المسلسلات.',
      );
    }
    if(MySeed.site(current) && MySeed.kind(MySeed.detail(current)).isNotEmpty){
      return [await ContentPageImportService.inspect(current.toString())];
    }
    if (Shoof.site(current)) {
      if(current.path.endsWith('/servers/')) current=Uri.https(current.host,current.pathSegments.take(2).join('/')+'/');
      if (Shoof.kind(current).isNotEmpty) return [await ContentPageImportService.inspect(current.toString())];
    }
    final visitedPages = <String>{};
    final candidates = <String, Map<String, dynamic>>{};
    var scanIncomplete = false;

    final isAkwamPaginatedSection =
        (current.host.toLowerCase() == 'akwam.ss' ||
            current.host.toLowerCase().endsWith('.akwam.ss')) &&
        RegExp(r'^/(movies|series)(/|$)').hasMatch(current.path);
    if (pageLimit != 0 && (pageLimit < 1 || pageLimit > 100)) {
      throw Exception('عدد الصفحات يجب أن يكون بين 1 و100، أو اختر جلب القسم بالكامل');
    }

    final sectionUri = current;
    final fullSection = pageLimit == 0;
    final pageCeiling = fullSection ? maxPages : pageLimit;
    int? discoveredLastPage;
    for (var page = 1; page <= pageCeiling && candidates.length < itemLimit; page++) {
      await onProgress?.call();
      final pageUri = isAkwamPaginatedSection
          ? sectionUri.replace(queryParameters: {
              ...sectionUri.queryParameters,
              'page': '$page',
            })
          : current;
      if (!visitedPages.add(pageUri.toString())) break;
      String html;
      try {
        html = await _fetchWithRetry(pageUri);
      } catch (_) {
        if (candidates.isEmpty) rethrow;
        scanIncomplete = true;
        break;
      }
      if (ContentPageImportService.isRejectedContentHtml(pageUri.toString(), html)) {
        if (candidates.isEmpty) {
          throw const ContentPageNotImportableException(
            'الموقع أعاد صفحة تسجيل الدخول أو الصفحة الرئيسية بدلاً من صفحة القسم.',
          );
        }
        scanIncomplete = true;
        break;
      }
      final candidateCountBeforePage = candidates.length;
      final pageItems = _extractCards(html, pageUri, itemLimit);
      for (final candidate in pageItems) {
        candidates.putIfAbsent(candidate['page_url'] as String, () => candidate);
        if (candidates.length >= itemLimit) break;
      }
      if (isAkwamPaginatedSection) {
        if (!fullSection) continue;
        final last = _findLastPageNumber(html, pageUri);
        if (last != null && (discoveredLastPage == null || last > discoveredLastPage)) discoveredLastPage = last;
        if (discoveredLastPage != null && page >= discoveredLastPage) break;
        if (pageItems.isEmpty || candidates.length == candidateCountBeforePage) break;
        continue;
      }
      final next = _findNextPage(html, pageUri);
      if (next == null || visitedPages.contains(next.toString())) break;
      current = next;
    }

    final results = <Map<String, dynamic>>[];
    final ordered = candidates.values.toList();

    // Inspect a limited number of detail pages at a time. Each batch is
    // processed with low concurrency to avoid overwhelming the source site
    // and to keep memory/network pressure predictable for large imports.
    for (var batchStart = 0;
        batchStart < ordered.length;
        batchStart += detailBatchSize) {
      final detailBatch = ordered.skip(batchStart).take(detailBatchSize).toList();
      for (var start = 0; start < detailBatch.length; start += detailConcurrency) {
        await onProgress?.call();
        final batch = detailBatch.skip(start).take(detailConcurrency);
        final inspected = await Future.wait(batch.map((candidate) async {
        try {
          final details = await ContentPageImportService.inspect(
            candidate['page_url'].toString(),
            dynamicServerResolver: dynamicServerResolver,
          );
          final inspectedTitle = details['title']?.toString() ?? '';
          if (ContentPageImportService.isRejectedContentPage(
            candidate['page_url'].toString(), title: inspectedTitle,
          )) return null;
          return <String, dynamic>{
            ...candidate,
            ...details,
            'page_url': details['page_url']??candidate['page_url'],
            'title': _first(details['title'], candidate['title']),
            'poster_url': _first(details['poster_url'], candidate['poster_url']),
            'category': _first(details['category'], candidate['category']),
          };
        } on ContentPageNotImportableException {
          return null;
        } catch (_) {
          if(MySeed.site(Uri.tryParse(candidate['page_url'].toString())))return null;
          if(Shoof.site(Uri.tryParse(candidate['page_url'].toString()))) return null;
          final candidateTitle = candidate['title']?.toString() ?? '';
          if (candidateTitle.trim().isEmpty ||
              ContentPageImportService.isRejectedContentPage(
                candidate['page_url'].toString(), title: candidateTitle,
              )) return null;
          final fallback = Map<String, dynamic>.from(candidate);
          if (dynamicServerResolver != null) {
            try {
              final dynamicServers = await dynamicServerResolver(
                candidate['page_url'].toString(),
              );
              if (dynamicServers.isNotEmpty) {
                fallback['stream_sources'] = dynamicServers
                    .take(40)
                    .map((server) => Map<String, dynamic>.from(server))
                    .toList();
              }
            } catch (_) {
              // Keep the discovered content card even if dynamic inspection fails.
            }
          }
          return fallback;
        }
        }));
        results.addAll(inspected.whereType<Map<String, dynamic>>());
      }
      // Small pause between groups of detail pages; the UI remains responsive.
      if (batchStart + detailBatchSize < ordered.length) {
        await Future.delayed(const Duration(milliseconds: 750));
      }
    }
    if (scanIncomplete) {
      for (final item in results) {
        item['_scan_incomplete'] = true;
      }
    }
    if(MySeed.site(current))return {for(final r in results) r['page_url'].toString():r}.values.toList();
    return results;
  }

  static Uri _validatedUri(String raw) {
    // Accept URLs copied from Markdown links or chat messages.
    var cleaned = raw.trim().replaceAll(r'\&', '&');
    final markdownTarget = RegExp(r'\]\((https?://[^)\s]+)\)', caseSensitive: false)
        .firstMatch(cleaned);
    if (markdownTarget != null) {
      cleaned = markdownTarget.group(1)!;
    } else {
      final embeddedUrl = RegExp(r'https?://[^\s<>"\]]+', caseSensitive: false)
          .firstMatch(cleaned);
      if (embeddedUrl != null) cleaned = embeddedUrl.group(0)!;
    }
    cleaned = cleaned.replaceFirst(RegExp(r'[),.;]+$'), '');
    final uri = Uri.tryParse(cleaned);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.hasPort && uri.port != 80 && uri.port != 443)) {
      throw Exception('أدخل رابط صفحة صحيح يبدأ بـ HTTPS أو HTTP');
    }
    final host = uri.host.toLowerCase();
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        host == '0.0.0.0' ||
        host == '::1' ||
        host.startsWith('127.') ||
        host.startsWith('10.') ||
        host.startsWith('192.168.') ||
        RegExp(r'^172\.(1[6-9]|2[0-9]|3[0-1])\.').hasMatch(host)) {
      throw Exception('لا يمكن تحليل روابط الشبكات المحلية');
    }
    return uri;
  }

  static Future<String> _fetch(Uri uri, {int redirectCount = 0}) async {
    if (redirectCount > 4) throw Exception('تجاوز الموقع عدد التحويلات المسموح');
    final client = http.Client();
    try {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll({
          'User-Agent': 'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
          'Accept': 'text/html,application/xhtml+xml;q=0.9,*/*;q=0.5',
          'Accept-Language': 'ar,en-US;q=0.9,en;q=0.8',
          'Cache-Control': 'no-cache',
        });
      final streamed = await client.send(request).timeout(const Duration(seconds: 18));
      if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
        final location = streamed.headers['location'];
        await streamed.stream.drain();
        if (location == null || location.isEmpty) throw Exception('الموقع أعاد تحويل غير صالح للرابط');
        final redirected = _validatedUri(uri.resolve(location).toString());
        if (redirected.host != uri.host) throw Exception('تم إيقاف تحويل الرابط إلى نطاق خارجي مختلف');
        return _fetch(redirected, redirectCount: redirectCount + 1);
      }
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        await streamed.stream.drain();
        throw Exception('الموقع رفض قراءة الصفحة (HTTP ${streamed.statusCode})');
      }
      final response = await http.Response.fromStream(streamed);
      if (response.bodyBytes.length > maxHtmlBytes) throw Exception('حجم صفحة الموقع أكبر من الحد المسموح للتحليل');
      final type = response.headers['content-type']?.toLowerCase() ?? '';
      if (type.isNotEmpty && !type.contains('text/html') && !type.contains('application/xhtml')) {
        throw Exception('الرابط لا يشير إلى صفحة HTML');
      }
      return utf8.decode(response.bodyBytes, allowMalformed: true);
    } finally {
      client.close();
    }
  }

  static Future<String> _fetchWithRetry(Uri uri) async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        return await _fetch(uri);
      } catch (error) {
        lastError = error;
        if (attempt < 2) {
          await Future.delayed(Duration(milliseconds: 700 * (attempt + 1)));
        }
      }
    }
    throw Exception('تعذر قراءة صفحة القسم بعد 3 محاولات: $lastError');
  }

  static List<Map<String, dynamic>> _extractCards(String html, Uri base, int itemLimit,{bool browse=false}) {
    final found = <String, Map<String, dynamic>>{};
    final anchorPattern = RegExp(r'<a\b[^>]*>[\s\S]*?</a>', caseSensitive: false);
    for (final match in anchorPattern.allMatches(html)) {
      final anchor = match.group(0)!;
      final opening = RegExp(r'<a\b[^>]*>', caseSensitive: false).firstMatch(anchor)?.group(0);
      if (opening == null) continue;
      final attrs = _attributes(opening);
      final href = (attrs['href'] ?? '').trim();
      if (href.isEmpty || href.startsWith('#') || href.toLowerCase().startsWith('javascript:')) continue;
      final resolved = _validatedCandidate(base, href);
      if (resolved == null || resolved.host != base.host) continue;
      if(MySeed.site(base)){
        if(!opening.contains('movie__block') || MySeed.kind(resolved).isEmpty) continue;
        final canonical=MySeed.detail(resolved).toString();
        if(!browse){
          found[canonical]={'page_url':canonical,'title':MySeed.parts(resolved).last};
          if(found.length>=itemLimit)break;
          continue;
        }
        final headings=RegExp(r'<h[1-6]\b[^>]*>([\s\S]*?)</h[1-6]>',caseSensitive:false).allMatches(anchor);
        final heading=headings.isEmpty?null:headings.last;
        final title=_first(_clean(heading?[1]),_first(_clean(attrs['title']),MySeed.parts(resolved).last.replaceAll('-',' ')));
        found[canonical]={'page_url':canonical,'title':title,'poster_url':_mySeedPoster(anchor,base),'media_type':MySeed.kind(MySeed.detail(resolved))};
        if(found.length>=itemLimit)break;
        continue;
      }
      if(Shoof.site(base) && !{'series','movie'}.contains(Shoof.kind(resolved))) continue;
      final path = resolved.path.toLowerCase();
      if (ContentPageImportService.isRejectedContentPage(resolved.toString())) continue;
      if (path.isEmpty || path == '/' || RegExp(r'\.(jpg|jpeg|png|webp|gif|css|js|pdf|zip)$').hasMatch(path)) continue;

      final imageMatch = RegExp(r'<img\b[^>]*>', caseSensitive: false).firstMatch(anchor);
      var poster = '';
      if (imageMatch != null) {
        final imageAttrs = _attributes(imageMatch.group(0)!);
        poster = imageAttrs['data-src'] ?? imageAttrs['data-lazy-src'] ?? imageAttrs['src'] ?? imageAttrs['data-original'] ?? '';
        final imageUri = Uri.tryParse(poster);
        if (imageUri != null) poster = base.resolveUri(imageUri).toString();
      }
      final title = _clean(attrs['title'] ?? (imageMatch == null ? anchor : anchor.replaceFirst(imageMatch.group(0)!, '')));
      final pathLooksLikeContent = RegExp(r'/(movie|movies|film|films|series|tv|show|shows|anime|watch|content)/').hasMatch(path);
      final hasDescriptiveSlug = path.split('/').where((part) => part.isNotEmpty).length >= 2 &&
          !RegExp(r'/(page|category|tag|genre|author|login|register)/').hasMatch(path);
      if (title.length < 2 ||
          ContentPageImportService.isRejectedContentPage(resolved.toString(), title: title) ||
          (!pathLooksLikeContent && poster.isEmpty && !hasDescriptiveSlug)) continue;

      final url = resolved.removeFragment().toString();
      final category = _extractAkwamCategories(html, match.start, match.end);
      found[url] = {
        'page_url': url,
        'title': title,
        'poster_url': poster,
        if (category.isNotEmpty) 'category': category,
      };
      if (found.length >= itemLimit) break;
    }
    return found.values.toList();
  }

  static String _extractAkwamCategories(String html, int anchorStart, int anchorEnd) {
    // Akwam places genre labels in the visible metadata of each movie card.
    // Include the poster/title anchor and its trailing metadata, stopping at
    // the next link so labels from the following card are not mixed in.
    final nextAnchor = RegExp(r'<a\b', caseSensitive: false)
        .firstMatch(html.substring(anchorEnd));
    final end = nextAnchor == null
        ? (anchorEnd + 1200).clamp(0, html.length).toInt()
        : (anchorEnd + nextAnchor.start).clamp(0, html.length).toInt();
    final snippet = html.substring(anchorStart, end);
    final visible = _clean(snippet)
        .replaceAll(RegExp(r'\b(?:WEB-DL|BluRay|HDRip|HDTV|NETFLIX|CAM)\b', caseSensitive: false), ' ')
        .toLowerCase();
    const genres = [
      'رسوم متحركة', 'خيال علمي', 'سيرة ذاتية', 'أكشن', 'اكشن',
      'مغامرة', 'كوميديا', 'كوميدي', 'جريمة', 'وثائقي', 'دراما',
      'عائلي', 'فانتازيا', 'تاريخي', 'رعب', 'موسيقي', 'موسيقى',
      'غموض', 'رومانسي', 'رومانسية', 'إثارة', 'اثارة', 'حربي',
      'غربي', 'رياضي', 'أنمي', 'انمي', 'مدبلج', 'أطفال', 'اطفال',
    ];
    final found = <String>[];
    for (final genre in genres) {
      if (visible.contains(genre.toLowerCase()) && !found.contains(genre)) {
        found.add(genre);
      }
    }
    return found.join('، ');
  }

  static Uri? _validatedCandidate(Uri base, String href) {
    try { return _validatedUri(base.resolve(href).toString()); } catch (_) { return null; }
  }

  static int? _findLastPageNumber(String html, Uri base) {
    final pages = <int>[];
    for (final match in RegExp(r'<a\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final attrs = _attributes(match.group(0)!);
      final href = attrs['href'] ?? '';
      if (href.isEmpty) continue;
      final uri = _validatedCandidate(base, href);
      if (uri == null || uri.host != base.host) continue;
      final queryPage = int.tryParse(uri.queryParameters['page'] ?? '');
      if (queryPage != null && queryPage > 0 && queryPage <= maxPages) pages.add(queryPage);
      final pathMatch = RegExp(r'/(?:page|p)/(\d+)/?$', caseSensitive: false).firstMatch(uri.path);
      final pathPage = int.tryParse(pathMatch?.group(1) ?? '');
      if (pathPage != null && pathPage > 0 && pathPage <= maxPages) pages.add(pathPage);
    }
    if (pages.isEmpty) return null;
    return pages.reduce((a, b) => a > b ? a : b);
  }

  static Uri? _findNextPage(String html, Uri base) {
    for (final match in RegExp(r'<a\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final attrs = _attributes(match.group(0)!);
      final rel = (attrs['rel'] ?? '').toLowerCase();
      final label = _clean(attrs['aria-label'] ?? attrs['title'] ?? '');
      final href = attrs['href'] ?? '';
      if (href.isEmpty) continue;
      final isNext = (MySeed.site(base) && (attrs['class']??'').split(' ').contains('next')) || rel.split(RegExp(r'\s+')).contains('next') ||
          RegExp(r'^(next|التالي|التالية|›|»|→)$', caseSensitive: false).hasMatch(label);
      if (!isNext) continue;
      final uri = _validatedCandidate(base, href);
      if (uri != null && uri.host == base.host &&
          !ContentPageImportService.isRejectedContentPage(uri.toString())) return uri;
    }
    return null;
  }
  static Map<String, String> _attributes(String tag) {
    final result = <String, String>{};
    final pattern = RegExp(r'''([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''');
    for (final match in pattern.allMatches(tag)) {
      result[match.group(1)!.toLowerCase()] = match.group(2) ?? match.group(3) ?? match.group(4) ?? '';
    }
    return result;
  }

  static String _clean(dynamic value) {
    if (value == null) return '';
    return value.toString().replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll('&amp;', '&').replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'").replaceAll('&nbsp;', ' ')
        .replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _first(dynamic first, dynamic second) {
    final a = first?.toString().trim() ?? '';
    return a.isNotEmpty ? a : second?.toString().trim() ?? '';
  }


}
),'');
    final validNext=next!=null && next!=uri && MySeed.site(next) && section(next)==section(uri);
    return (items:items,next:validNext?next.toString():null);
  }

  static String _mySeedPoster(String anchor,Uri base){
    final image=RegExp(r'<img\b[^>]*>',caseSensitive:false).firstMatch(anchor);
    final attrs=image==null?<String,String>{}:_attributes(image.group(0)!);
    final css=RegExp(r'''background-image\s*:\s*url\(\s*["']?([^"')]+)''',caseSensitive:false).firstMatch(anchor)?[1];
    final candidates=[attrs['data-src'],attrs['data-lazy-src'],attrs['data-original'],attrs['src'],css];
    for(final value in candidates){
      final raw=_clean(value);
      if(raw.isEmpty||raw.startsWith('data:'))continue;
      try{
        final imageUri=_validatedUri(base.resolve(raw).toString());
        if(imageUri.scheme=='https')return imageUri.toString();
      }catch(_){}
    }
    return '';
  }

  static Future<List<Map<String, dynamic>>> scan(
    String rawUrl, {
    int pageLimit = 0,
    int itemLimit = maxItems,
    Future<void> Function()? onProgress,
    Future<List<Map<String, dynamic>>> Function(String url)? dynamicServerResolver,
  }) async {
    var current = _validatedUri(rawUrl);
    if (ContentPageImportService.isRejectedContentPage(current.toString())) {
      throw const ContentPageNotImportableException(
        'رابط تسجيل الدخول أو الصفحة الرئيسية ليس رابط قسم محتوى. أدخل رابط قسم الأفلام أو المسلسلات.',
      );
    }
    if(MySeed.site(current) && MySeed.kind(MySeed.detail(current)).isNotEmpty){
      return [await ContentPageImportService.inspect(current.toString())];
    }
    if (Shoof.site(current)) {
      if(current.path.endsWith('/servers/')) current=Uri.https(current.host,current.pathSegments.take(2).join('/')+'/');
      if (Shoof.kind(current).isNotEmpty) return [await ContentPageImportService.inspect(current.toString())];
    }
    final visitedPages = <String>{};
    final candidates = <String, Map<String, dynamic>>{};
    var scanIncomplete = false;

    final isAkwamPaginatedSection =
        (current.host.toLowerCase() == 'akwam.ss' ||
            current.host.toLowerCase().endsWith('.akwam.ss')) &&
        RegExp(r'^/(movies|series)(/|$)').hasMatch(current.path);
    if (pageLimit != 0 && (pageLimit < 1 || pageLimit > 100)) {
      throw Exception('عدد الصفحات يجب أن يكون بين 1 و100، أو اختر جلب القسم بالكامل');
    }

    final sectionUri = current;
    final fullSection = pageLimit == 0;
    final pageCeiling = fullSection ? maxPages : pageLimit;
    int? discoveredLastPage;
    for (var page = 1; page <= pageCeiling && candidates.length < itemLimit; page++) {
      await onProgress?.call();
      final pageUri = isAkwamPaginatedSection
          ? sectionUri.replace(queryParameters: {
              ...sectionUri.queryParameters,
              'page': '$page',
            })
          : current;
      if (!visitedPages.add(pageUri.toString())) break;
      String html;
      try {
        html = await _fetchWithRetry(pageUri);
      } catch (_) {
        if (candidates.isEmpty) rethrow;
        scanIncomplete = true;
        break;
      }
      if (ContentPageImportService.isRejectedContentHtml(pageUri.toString(), html)) {
        if (candidates.isEmpty) {
          throw const ContentPageNotImportableException(
            'الموقع أعاد صفحة تسجيل الدخول أو الصفحة الرئيسية بدلاً من صفحة القسم.',
          );
        }
        scanIncomplete = true;
        break;
      }
      final candidateCountBeforePage = candidates.length;
      final pageItems = _extractCards(html, pageUri, itemLimit);
      for (final candidate in pageItems) {
        candidates.putIfAbsent(candidate['page_url'] as String, () => candidate);
        if (candidates.length >= itemLimit) break;
      }
      if (isAkwamPaginatedSection) {
        if (!fullSection) continue;
        final last = _findLastPageNumber(html, pageUri);
        if (last != null && (discoveredLastPage == null || last > discoveredLastPage)) discoveredLastPage = last;
        if (discoveredLastPage != null && page >= discoveredLastPage) break;
        if (pageItems.isEmpty || candidates.length == candidateCountBeforePage) break;
        continue;
      }
      final next = _findNextPage(html, pageUri);
      if (next == null || visitedPages.contains(next.toString())) break;
      current = next;
    }

    final results = <Map<String, dynamic>>[];
    final ordered = candidates.values.toList();

    // Inspect a limited number of detail pages at a time. Each batch is
    // processed with low concurrency to avoid overwhelming the source site
    // and to keep memory/network pressure predictable for large imports.
    for (var batchStart = 0;
        batchStart < ordered.length;
        batchStart += detailBatchSize) {
      final detailBatch = ordered.skip(batchStart).take(detailBatchSize).toList();
      for (var start = 0; start < detailBatch.length; start += detailConcurrency) {
        await onProgress?.call();
        final batch = detailBatch.skip(start).take(detailConcurrency);
        final inspected = await Future.wait(batch.map((candidate) async {
        try {
          final details = await ContentPageImportService.inspect(
            candidate['page_url'].toString(),
            dynamicServerResolver: dynamicServerResolver,
          );
          final inspectedTitle = details['title']?.toString() ?? '';
          if (ContentPageImportService.isRejectedContentPage(
            candidate['page_url'].toString(), title: inspectedTitle,
          )) return null;
          return <String, dynamic>{
            ...candidate,
            ...details,
            'page_url': details['page_url']??candidate['page_url'],
            'title': _first(details['title'], candidate['title']),
            'poster_url': _first(details['poster_url'], candidate['poster_url']),
            'category': _first(details['category'], candidate['category']),
          };
        } on ContentPageNotImportableException {
          return null;
        } catch (_) {
          if(MySeed.site(Uri.tryParse(candidate['page_url'].toString())))return null;
          if(Shoof.site(Uri.tryParse(candidate['page_url'].toString()))) return null;
          final candidateTitle = candidate['title']?.toString() ?? '';
          if (candidateTitle.trim().isEmpty ||
              ContentPageImportService.isRejectedContentPage(
                candidate['page_url'].toString(), title: candidateTitle,
              )) return null;
          final fallback = Map<String, dynamic>.from(candidate);
          if (dynamicServerResolver != null) {
            try {
              final dynamicServers = await dynamicServerResolver(
                candidate['page_url'].toString(),
              );
              if (dynamicServers.isNotEmpty) {
                fallback['stream_sources'] = dynamicServers
                    .take(40)
                    .map((server) => Map<String, dynamic>.from(server))
                    .toList();
              }
            } catch (_) {
              // Keep the discovered content card even if dynamic inspection fails.
            }
          }
          return fallback;
        }
        }));
        results.addAll(inspected.whereType<Map<String, dynamic>>());
      }
      // Small pause between groups of detail pages; the UI remains responsive.
      if (batchStart + detailBatchSize < ordered.length) {
        await Future.delayed(const Duration(milliseconds: 750));
      }
    }
    if (scanIncomplete) {
      for (final item in results) {
        item['_scan_incomplete'] = true;
      }
    }
    if(MySeed.site(current))return {for(final r in results) r['page_url'].toString():r}.values.toList();
    return results;
  }

  static Uri _validatedUri(String raw) {
    // Accept URLs copied from Markdown links or chat messages.
    var cleaned = raw.trim().replaceAll(r'\&', '&');
    final markdownTarget = RegExp(r'\]\((https?://[^)\s]+)\)', caseSensitive: false)
        .firstMatch(cleaned);
    if (markdownTarget != null) {
      cleaned = markdownTarget.group(1)!;
    } else {
      final embeddedUrl = RegExp(r'https?://[^\s<>"\]]+', caseSensitive: false)
          .firstMatch(cleaned);
      if (embeddedUrl != null) cleaned = embeddedUrl.group(0)!;
    }
    cleaned = cleaned.replaceFirst(RegExp(r'[),.;]+$'), '');
    final uri = Uri.tryParse(cleaned);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.hasPort && uri.port != 80 && uri.port != 443)) {
      throw Exception('أدخل رابط صفحة صحيح يبدأ بـ HTTPS أو HTTP');
    }
    final host = uri.host.toLowerCase();
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        host == '0.0.0.0' ||
        host == '::1' ||
        host.startsWith('127.') ||
        host.startsWith('10.') ||
        host.startsWith('192.168.') ||
        RegExp(r'^172\.(1[6-9]|2[0-9]|3[0-1])\.').hasMatch(host)) {
      throw Exception('لا يمكن تحليل روابط الشبكات المحلية');
    }
    return uri;
  }

  static Future<String> _fetch(Uri uri, {int redirectCount = 0}) async {
    if (redirectCount > 4) throw Exception('تجاوز الموقع عدد التحويلات المسموح');
    final client = http.Client();
    try {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll({
          'User-Agent': 'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
          'Accept': 'text/html,application/xhtml+xml;q=0.9,*/*;q=0.5',
          'Accept-Language': 'ar,en-US;q=0.9,en;q=0.8',
          'Cache-Control': 'no-cache',
        });
      final streamed = await client.send(request).timeout(const Duration(seconds: 18));
      if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
        final location = streamed.headers['location'];
        await streamed.stream.drain();
        if (location == null || location.isEmpty) throw Exception('الموقع أعاد تحويل غير صالح للرابط');
        final redirected = _validatedUri(uri.resolve(location).toString());
        if (redirected.host != uri.host) throw Exception('تم إيقاف تحويل الرابط إلى نطاق خارجي مختلف');
        return _fetch(redirected, redirectCount: redirectCount + 1);
      }
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        await streamed.stream.drain();
        throw Exception('الموقع رفض قراءة الصفحة (HTTP ${streamed.statusCode})');
      }
      final response = await http.Response.fromStream(streamed);
      if (response.bodyBytes.length > maxHtmlBytes) throw Exception('حجم صفحة الموقع أكبر من الحد المسموح للتحليل');
      final type = response.headers['content-type']?.toLowerCase() ?? '';
      if (type.isNotEmpty && !type.contains('text/html') && !type.contains('application/xhtml')) {
        throw Exception('الرابط لا يشير إلى صفحة HTML');
      }
      return utf8.decode(response.bodyBytes, allowMalformed: true);
    } finally {
      client.close();
    }
  }

  static Future<String> _fetchWithRetry(Uri uri) async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        return await _fetch(uri);
      } catch (error) {
        lastError = error;
        if (attempt < 2) {
          await Future.delayed(Duration(milliseconds: 700 * (attempt + 1)));
        }
      }
    }
    throw Exception('تعذر قراءة صفحة القسم بعد 3 محاولات: $lastError');
  }

  static List<Map<String, dynamic>> _extractCards(String html, Uri base, int itemLimit,{bool browse=false}) {
    final found = <String, Map<String, dynamic>>{};
    final anchorPattern = RegExp(r'<a\b[^>]*>[\s\S]*?</a>', caseSensitive: false);
    for (final match in anchorPattern.allMatches(html)) {
      final anchor = match.group(0)!;
      final opening = RegExp(r'<a\b[^>]*>', caseSensitive: false).firstMatch(anchor)?.group(0);
      if (opening == null) continue;
      final attrs = _attributes(opening);
      final href = (attrs['href'] ?? '').trim();
      if (href.isEmpty || href.startsWith('#') || href.toLowerCase().startsWith('javascript:')) continue;
      final resolved = _validatedCandidate(base, href);
      if (resolved == null || resolved.host != base.host) continue;
      if(MySeed.site(base)){
        if(!opening.contains('movie__block') || MySeed.kind(resolved).isEmpty) continue;
        final canonical=MySeed.detail(resolved).toString();
        if(!browse){
          found[canonical]={'page_url':canonical,'title':MySeed.parts(resolved).last};
          if(found.length>=itemLimit)break;
          continue;
        }
        final headings=RegExp(r'<h[1-6]\b[^>]*>([\s\S]*?)</h[1-6]>',caseSensitive:false).allMatches(anchor);
        final heading=headings.isEmpty?null:headings.last;
        final title=_first(_clean(heading?[1]),_first(_clean(attrs['title']),MySeed.parts(resolved).last.replaceAll('-',' ')));
        found[canonical]={'page_url':canonical,'title':title,'poster_url':_mySeedPoster(anchor,base),'media_type':MySeed.kind(MySeed.detail(resolved))};
        if(found.length>=itemLimit)break;
        continue;
      }
      if(Shoof.site(base) && !{'series','movie'}.contains(Shoof.kind(resolved))) continue;
      final path = resolved.path.toLowerCase();
      if (ContentPageImportService.isRejectedContentPage(resolved.toString())) continue;
      if (path.isEmpty || path == '/' || RegExp(r'\.(jpg|jpeg|png|webp|gif|css|js|pdf|zip)$').hasMatch(path)) continue;

      final imageMatch = RegExp(r'<img\b[^>]*>', caseSensitive: false).firstMatch(anchor);
      var poster = '';
      if (imageMatch != null) {
        final imageAttrs = _attributes(imageMatch.group(0)!);
        poster = imageAttrs['data-src'] ?? imageAttrs['data-lazy-src'] ?? imageAttrs['src'] ?? imageAttrs['data-original'] ?? '';
        final imageUri = Uri.tryParse(poster);
        if (imageUri != null) poster = base.resolveUri(imageUri).toString();
      }
      final title = _clean(attrs['title'] ?? (imageMatch == null ? anchor : anchor.replaceFirst(imageMatch.group(0)!, '')));
      final pathLooksLikeContent = RegExp(r'/(movie|movies|film|films|series|tv|show|shows|anime|watch|content)/').hasMatch(path);
      final hasDescriptiveSlug = path.split('/').where((part) => part.isNotEmpty).length >= 2 &&
          !RegExp(r'/(page|category|tag|genre|author|login|register)/').hasMatch(path);
      if (title.length < 2 ||
          ContentPageImportService.isRejectedContentPage(resolved.toString(), title: title) ||
          (!pathLooksLikeContent && poster.isEmpty && !hasDescriptiveSlug)) continue;

      final url = resolved.removeFragment().toString();
      final category = _extractAkwamCategories(html, match.start, match.end);
      found[url] = {
        'page_url': url,
        'title': title,
        'poster_url': poster,
        if (category.isNotEmpty) 'category': category,
      };
      if (found.length >= itemLimit) break;
    }
    return found.values.toList();
  }

  static String _extractAkwamCategories(String html, int anchorStart, int anchorEnd) {
    // Akwam places genre labels in the visible metadata of each movie card.
    // Include the poster/title anchor and its trailing metadata, stopping at
    // the next link so labels from the following card are not mixed in.
    final nextAnchor = RegExp(r'<a\b', caseSensitive: false)
        .firstMatch(html.substring(anchorEnd));
    final end = nextAnchor == null
        ? (anchorEnd + 1200).clamp(0, html.length).toInt()
        : (anchorEnd + nextAnchor.start).clamp(0, html.length).toInt();
    final snippet = html.substring(anchorStart, end);
    final visible = _clean(snippet)
        .replaceAll(RegExp(r'\b(?:WEB-DL|BluRay|HDRip|HDTV|NETFLIX|CAM)\b', caseSensitive: false), ' ')
        .toLowerCase();
    const genres = [
      'رسوم متحركة', 'خيال علمي', 'سيرة ذاتية', 'أكشن', 'اكشن',
      'مغامرة', 'كوميديا', 'كوميدي', 'جريمة', 'وثائقي', 'دراما',
      'عائلي', 'فانتازيا', 'تاريخي', 'رعب', 'موسيقي', 'موسيقى',
      'غموض', 'رومانسي', 'رومانسية', 'إثارة', 'اثارة', 'حربي',
      'غربي', 'رياضي', 'أنمي', 'انمي', 'مدبلج', 'أطفال', 'اطفال',
    ];
    final found = <String>[];
    for (final genre in genres) {
      if (visible.contains(genre.toLowerCase()) && !found.contains(genre)) {
        found.add(genre);
      }
    }
    return found.join('، ');
  }

  static Uri? _validatedCandidate(Uri base, String href) {
    try { return _validatedUri(base.resolve(href).toString()); } catch (_) { return null; }
  }

  static int? _findLastPageNumber(String html, Uri base) {
    final pages = <int>[];
    for (final match in RegExp(r'<a\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final attrs = _attributes(match.group(0)!);
      final href = attrs['href'] ?? '';
      if (href.isEmpty) continue;
      final uri = _validatedCandidate(base, href);
      if (uri == null || uri.host != base.host) continue;
      final queryPage = int.tryParse(uri.queryParameters['page'] ?? '');
      if (queryPage != null && queryPage > 0 && queryPage <= maxPages) pages.add(queryPage);
      final pathMatch = RegExp(r'/(?:page|p)/(\d+)/?$', caseSensitive: false).firstMatch(uri.path);
      final pathPage = int.tryParse(pathMatch?.group(1) ?? '');
      if (pathPage != null && pathPage > 0 && pathPage <= maxPages) pages.add(pathPage);
    }
    if (pages.isEmpty) return null;
    return pages.reduce((a, b) => a > b ? a : b);
  }

  static Uri? _findNextPage(String html, Uri base) {
    for (final match in RegExp(r'<a\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final attrs = _attributes(match.group(0)!);
      final rel = (attrs['rel'] ?? '').toLowerCase();
      final label = _clean(attrs['aria-label'] ?? attrs['title'] ?? '');
      final href = attrs['href'] ?? '';
      if (href.isEmpty) continue;
      final isNext = (MySeed.site(base) && (attrs['class']??'').split(' ').contains('next')) || rel.split(RegExp(r'\s+')).contains('next') ||
          RegExp(r'^(next|التالي|التالية|›|»|→)$', caseSensitive: false).hasMatch(label);
      if (!isNext) continue;
      final uri = _validatedCandidate(base, href);
      if (uri != null && uri.host == base.host &&
          !ContentPageImportService.isRejectedContentPage(uri.toString())) return uri;
    }
    return null;
  }
  static Map<String, String> _attributes(String tag) {
    final result = <String, String>{};
    final pattern = RegExp(r'''([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''');
    for (final match in pattern.allMatches(tag)) {
      result[match.group(1)!.toLowerCase()] = match.group(2) ?? match.group(3) ?? match.group(4) ?? '';
    }
    return result;
  }

  static String _clean(dynamic value) {
    if (value == null) return '';
    return value.toString().replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll('&amp;', '&').replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'").replaceAll('&nbsp;', ' ')
        .replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _first(dynamic first, dynamic second) {
    final a = first?.toString().trim() ?? '';
    return a.isNotEmpty ? a : second?.toString().trim() ?? '';
  }


}
