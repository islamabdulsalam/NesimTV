import 'myseed.dart';
import 'shoof.dart';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'stream_source_detector.dart';
import 'series_repair_report.dart';
import 'episode_identity.dart';
import 'season_numbers.dart';

/// Raised when a URL resolves to an authentication or site landing page,
/// rather than an actual movie or series detail page.
class ContentPageNotImportableException implements Exception {
  const ContentPageNotImportableException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Generic metadata importer for public movie/series pages.
///
/// Reads public page metadata and visible direct-media/iframe candidates.
/// It does not extract protected player URLs, cookies, tokens, DRM data,
/// or bypass site access controls.
class ContentPageImportService {
  static final _legacyChoices=<String,Future<List<Map<String,dynamic>>>>{};
  static Future<List<Map<String,dynamic>>> expandMySeed(List<Map<String,dynamic>> rows) async {
    final result=<Map<String,dynamic>>[];
    final indexed=<String>{};
    for(final row in rows){
      final u=Uri.tryParse(row['stream_url']?.toString()??'');
      if(u!=null&&MySeed.selector(u).isNotEmpty)indexed.add(u.removeFragment().toString());
    }
    for(final row in rows){
      final raw=row['stream_url']?.toString()??'';
      final page=Uri.tryParse(raw);
      if(page==null||!MySeed.watchPage(page)||page.hasFragment||
          ['cookie','drm_key','license_url'].any((k)=>(row[k]?.toString()??'').isNotEmpty)){
        result.add(row);continue;
      }
      if(indexed.contains(raw))continue;
      if(_legacyChoices.length>=128)_legacyChoices.remove(_legacyChoices.keys.first);
      final future=_legacyChoices.putIfAbsent(raw,() async {
        try{return MySeed.choices(page,await _fetchPublicHtml(page).timeout(const Duration(seconds:4)));}
        catch(_){return <Map<String,dynamic>>[];}
      });
      final choices=await future;
      if(choices.isEmpty){_legacyChoices.remove(raw);result.add(row);continue;}
      for(final entry in choices){
        result.add({...row,'stream_url':entry['url'],'server_name':entry['name'],
          'id':null,'prepared_vod':null,'virtual_myseed':true});
      }
    }
    return result;
  }

  static const int _maxHtmlBytes = 2 * 1024 * 1024;
  static const int _maxRedirects = 4;

  /// Rejects authentication routes and generic landing pages. Also checks
  /// the returned title because some sites serve a login/home page at a
  /// movie URL without changing the address.
  static bool isRejectedContentPage(String rawUrl, {String? title}) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.host.isEmpty) return true;

    final path = uri.path.toLowerCase();
    final segments = path.split('/').where((part) => part.isNotEmpty).toList();
    const blockedRoutes = {
      'login', 'signin', 'sign-in', 'log-in', 'auth', 'account',
      'register', 'signup', 'sign-up', 'user', 'users',
    };
    if (segments.any(blockedRoutes.contains)) return true;
    if (segments.isEmpty ||
        (segments.length == 1 &&
            const {'home', 'homepage', 'index', 'default'}.contains(segments.first))) {
      return true;
    }

    final normalizedTitle = (title ?? '')
        .toLowerCase()
        .replaceAll(RegExp(r'[|ـ_]+'), ' ')
        .replaceAll(RegExp(r'\\s+'), ' ')
        .trim();
    if (normalizedTitle.isEmpty) return false;

    const loginMarkers = [
      'تسجيل الدخول', 'تسجيل دخول', 'دخول إلى الحساب',
      'login', 'sign in', 'signin', 'log in',
    ];
    if (loginMarkers.any(normalizedTitle.contains)) return true;

    const homeMarkers = [
      'الصفحة الرئيسية', 'الرئيسية', 'أحدث الأفلام والمسلسلات',
      'latest movies and series', 'home page', 'homepage',
    ];
    final looksLikeHome = homeMarkers.any(normalizedTitle.contains);
    if (looksLikeHome) return true;

    // Akwam's SEO landing title can appear on arbitrary detail paths.
    if (isAkwamHost(uri.host) &&
        normalizedTitle.contains('أكوام') &&
        (normalizedTitle.contains('أحدث الأفلام') ||
         normalizedTitle.contains('أحدث المسلسلات'))) {
      return true;
    }
    return false;
  }

  static bool isRejectedContentHtml(String rawUrl, String html) {
    final title = RegExp(
      r'<title\b[^>]*>([\s\S]*?)</title>',
      caseSensitive: false,
    ).firstMatch(html)?.group(1)?.replaceAll(RegExp(r'<[^>]*>'), ' ').trim();
    return isRejectedContentPage(rawUrl, title: title);
  }

  static bool isAkwamHost(String host) {
    final value = host.toLowerCase();
    return value == 'akwam.ss' || value.endsWith('.akwam.ss') ||
        RegExp(r'(^|\.)akwam\.[a-z]{2,}$').hasMatch(value);
  }

  static Future<Map<String, dynamic>> inspect(
    String rawUrl, {
    Future<List<Map<String, dynamic>>> Function(String url)? dynamicServerResolver,
    bool metadataOnly = false,
    bool directCatalogue = false,
  }) async {
    if (isRejectedContentPage(rawUrl)) {
      throw const ContentPageNotImportableException(
        'تم تجاهل صفحة تسجيل الدخول أو الصفحة الرئيسية؛ أدخل رابط صفحة الفيلم أو المسلسل نفسه.',
      );
    }
    final input = _validatedUri(rawUrl);
    final initial = MySeed.site(input)?MySeed.detail(input):input;
    final client = http.Client();
    try {
      var uri = initial;
      http.Response? response;
      for (var redirect = 0; redirect <= _maxRedirects; redirect++) {
        final request = http.Request('GET', uri)
          ..followRedirects = false
          ..headers.addAll({
            'User-Agent': 'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
            'Accept': 'text/html,application/xhtml+xml;q=0.9,*/*;q=0.5',
          });
        final streamed = await client.send(request).timeout(
          const Duration(seconds: 18),
        );
        if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
          final location = streamed.headers['location'];
          await streamed.stream.drain();
          if (location == null || location.isEmpty) {
            throw Exception('الموقع أعاد تحويل غير صالح للرابط');
          }
          if (redirect == _maxRedirects) {
            throw Exception('الموقع يحوّل بين صفحات كثيرة');
          }
          uri = _validatedUri(uri.resolve(location).toString());
          continue;
        }
        response = await http.Response.fromStream(streamed);
        break;
      }

      if (response == null) throw Exception('تعذر قراءة صفحة الموقع');
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception('الموقع رفض قراءة الصفحة (HTTP ${response.statusCode})');
      }
      if (response.bodyBytes.length > _maxHtmlBytes) {
        throw Exception('حجم صفحة الموقع أكبر من الحد المسموح للتحليل');
      }
      final contentType = response.headers['content-type']?.toLowerCase() ?? '';
      if (contentType.isNotEmpty &&
          !contentType.contains('text/html') &&
          !contentType.contains('application/xhtml')) {
        throw Exception('الرابط لا يشير إلى صفحة ويب HTML');
      }

      final html = utf8.decode(response.bodyBytes, allowMalformed: true);
      final metadata = _parseHtml(html);
      final story=publicStory(html);
      metadata['description']=cleanPublicDescription(story.isNotEmpty?story:metadata['description']?.toString()??'');
      if (isRejectedContentPage(uri.toString(), title: metadata['title']?.toString())) {
        throw const ContentPageNotImportableException(
          'الصفحة التي أعادها الموقع هي تسجيل دخول أو صفحة رئيسية وليست صفحة فيلم أو مسلسل.',
        );
      }
      if(MySeed.site(uri)){
        final kind=MySeed.kind(uri);
        if(kind=='episode')return inspect(MySeed.parent(uri,html).toString(),metadataOnly:metadataOnly,directCatalogue:directCatalogue);
        if(!{'movie','series'}.contains(kind))throw const FormatException('رابط ماي سيد غير مدعوم');
        metadata['media_type']=kind;
        final heading=RegExp(r'<h1\b[^>]*>([\s\S]*?)</h1>',caseSensitive:false).firstMatch(html);
        final title=_clean(heading?[1]??metadata['title']).split('|').first.trim();
        metadata['title']=title;
        metadata['edition']=Shoof.edition(title);
        metadata['release_year']=RegExp(r'\b(?:19|20)\d{2}\b').firstMatch(title)?[0]??'';
        if(!metadataOnly && kind=='series' && MySeed.listing(uri,html).isEmpty && !html.contains('season__btn')){
          throw const FormatException('لا توجد حلقات مؤكدة');
        }
        if(!metadataOnly && kind=='movie')metadata['stream_sources']=await MySeed.servers(uri,html,_fetchPublicHtml);
      }
      if (Shoof.site(uri)) {
        if(uri.path.endsWith('/servers/')) uri=Uri.https(uri.host,uri.pathSegments.take(2).join('/')+'/');
        final kind = Shoof.kind(uri);
        if (kind=='episode') {
          return inspect(Shoof.parent(uri,html).toString(),metadataOnly:metadataOnly,directCatalogue:directCatalogue);
        }
        if(kind!='series' && kind!='movie') throw const FormatException('رابط العمل غير صالح');
        metadata['media_type']=kind;
        final heading = RegExp(r'<h1\b[^>]*>([\s\S]*?)</h1>',caseSensitive:false).firstMatch(html);
        metadata['title']=Shoof.label(_clean(heading?[1] ?? metadata['title']));
        if (heading!=null) {
          final info=html.substring(heading.end);
          final block=info.substring(0,info.length>2400?2400:info.length);
          final year=RegExp(r'>\s*((?:19|20)\d\d)\s*<').firstMatch(block)?[1];
          if(year!=null) metadata['release_year']=year;
        }
        if(!metadataOnly && kind=='series') {
          final listing=Shoof.listing(uri,html);
          if(listing.isEmpty) throw const FormatException('لم يتم تحديد حلقات لهذا المسلسل');
          metadata['edition']=Shoof.edition(listing.map((e)=>Uri.parse(e['source_page_url']).pathSegments[1]).join(' '));
        }
        if(!metadataOnly && kind=='movie') {
          final choices=await Shoof.servers(uri,html,_fetchPublicHtml);
          metadata['stream_sources']=directCatalogue?choices:choices.take(3).toList();
        }
      }
      if (metadataOnly || Shoof.site(uri) || MySeed.site(uri)) {
        metadata['poster_url'] = _resolveImage(uri, metadata['poster_url']?.toString() ?? '');
        metadata['backdrop_url'] = _resolveImage(uri, metadata['backdrop_url']?.toString() ?? '');
        metadata['page_url'] = uri.toString();
        metadata['source_host'] = uri.host;
        if ((metadata['title']?.toString() ?? '').trim().isEmpty) {
          throw Exception('لم نجد عنواناً واضحاً للعمل');
        }
        return metadata;
      }
      if(directCatalogue&&isAkwamHost(uri.host)&&
          (uri.path.startsWith('/movie/')||uri.path.startsWith('/episode/'))){
        metadata['stream_sources']=await _browseAkwamOptions(uri,html,_fetchPublicHtml);
        metadata['poster_url']=_resolveImage(uri,metadata['poster_url']?.toString()??'');
        metadata['backdrop_url']=_resolveImage(uri,metadata['backdrop_url']?.toString()??'');
        metadata['page_url']=uri.toString();
        return metadata;
      }
      final sources = <Map<String, dynamic>>[
        ..._extractStreamSources(html, uri),
      ];

      // Akwam movie pages commonly keep the playable page behind a public
      // /watch/ link. Follow that ordinary page just like the episode importer.
      final isAkwam = uri.host.toLowerCase() == 'akwam.ss' ||
          uri.host.toLowerCase().endsWith('.akwam.ss');
      final isAkwamMovie = isAkwam && uri.path.toLowerCase().contains('/movie/');
      if (isAkwamMovie) {
        sources.clear();
        String? watchUrl;
        for (final match in RegExp(r'<a\b[^>]*>', caseSensitive: false).allMatches(html)) {
          final attrs = _attributes(match.group(0)!);
          final href = (attrs['href'] ?? '').trim();
          if (href.isEmpty) continue;
          final candidate = uri.resolve(href);
          if (candidate.host.toLowerCase() == uri.host.toLowerCase() &&
              candidate.path.toLowerCase().contains('/watch/')) {
            try {
              _validatedUri(candidate.toString());
              watchUrl = candidate.toString();
              break;
            } catch (_) {}
          }
        }
        if (watchUrl != null) {
          final watchUri = _validatedUri(watchUrl);
          final watchHtml = await _fetchPublicHtml(watchUri);
          final buttonServers = _extractAkwamServerButtons(watchHtml, watchUri);
          final seenUrls = <String>{};
          for (final server in buttonServers) {
            final rawServerUrl = server['url']?.toString().trim() ?? '';
            if (rawServerUrl.isEmpty) continue;
            final serverUri = _validatedUri(rawServerUrl);
            final serverUrl = serverUri.replace(fragment: '').toString();
            if (!seenUrls.add(serverUrl)) continue;
            sources.add({
              'url': serverUrl,
              'name': 'S' + (sources.length + 1).toString(),
              'kind': 'player_page',
            });
          }
          // لا نضيف صفحات المشغّل الداخلية أو مصادرها المتداخلة كسيرفرات مستقلة.
        }
      }

      if (!isAkwamMovie) {
      // Generic public server buttons/links: do not depend on provider names.
      // Follow ordinary watch/player pages and collect their visible media/embed candidates.
      // MySeed places the real providers behind its public watch page.
      // Inspect the watch page itself, then follow its visible provider buttons
      // (Voe, MixDrop, LuluStream, etc.) one additional public hop.
      final serverPages = _extractPublicServerPageLinks(html, uri);
      final visitedPlayerPages = <String>{};

      // Keep the ordinary/static path fast: inspect a bounded number of pages
      // concurrently, then use the JS-aware WebView only when static extraction
      // did not produce a real media stream.
      Future<void> inspectServerPage(Map<String, dynamic> candidate) async {
        final pageUrl = candidate['url']?.toString() ?? '';
        if (pageUrl.isEmpty || !visitedPlayerPages.add(pageUrl)) return;
        try {
          final playerUri = _validatedUri(pageUrl);
          final playerHtml = await _fetchPublicHtml(playerUri)
              .timeout(const Duration(seconds: 10));
          final extracted = _extractStreamSources(playerHtml, playerUri);
          sources.addAll(extracted.map((source) => {
            ...source,
            'name': candidate['name']?.toString().trim().isNotEmpty == true
                ? '${candidate['name']} - ${source['name'] ?? playerUri.host}'
                : source['name'],
          }));

          final nestedPages = _extractPublicServerPageLinks(playerHtml, playerUri);
          final nestedBatch = nestedPages.take(8).toList();
          for (var start = 0; start < nestedBatch.length; start += 2) {
            final group = nestedBatch.skip(start).take(2);
            await Future.wait(group.map((nested) async {
              final nestedUrl = nested['url']?.toString() ?? '';
              if (nestedUrl.isEmpty || !visitedPlayerPages.add(nestedUrl)) return;
              try {
                final providerUri = _validatedUri(nestedUrl);
                final providerHtml = await _fetchPublicHtml(providerUri)
                    .timeout(const Duration(seconds: 10));
                final providerSources = _extractStreamSources(providerHtml, providerUri);
                if (providerSources.isEmpty) {
                  if (providerUri.host.toLowerCase() != playerUri.host.toLowerCase()) {
                    sources.add({
                      'url': providerUri.toString(),
                      'name': nested['name']?.toString().trim().isNotEmpty == true
                          ? nested['name'].toString().trim()
                          : StreamSourceDetector.sourceName(providerUri.toString()),
                      'kind': 'player_page',
                    });
                  }
                } else {
                  sources.addAll(providerSources.map((source) => {
                    ...source,
                    'name': nested['name']?.toString().trim().isNotEmpty == true
                        ? '${nested['name']} - ${source['name'] ?? providerUri.host}'
                        : source['name'],
                  }));
                }
              } catch (_) {
                // An unavailable provider must not delay the other servers.
              }
            }));
          }

          if (extracted.isEmpty &&
              nestedPages.isEmpty &&
              playerUri.host.toLowerCase() != uri.host.toLowerCase()) {
            sources.add({
              'url': playerUri.toString(),
              'name': candidate['name']?.toString().trim().isNotEmpty == true
                  ? candidate['name'].toString().trim()
                  : StreamSourceDetector.sourceName(playerUri.toString()),
              'kind': 'player_page',
            });
          }
        } catch (_) {
          // Keep processing the remaining public server pages.
        }
      }

      final serverBatch = serverPages.take(12).toList();
      for (var start = 0; start < serverBatch.length; start += 2) {
        await Future.wait(
          serverBatch.skip(start).take(2).map(inspectServerPage),
        );
      }

      // Dynamic inspection is expensive. Run it only if static inspection
      // found no direct stream, and prefer watch/player pages over the detail page.
      final hasDirectStream = sources.any((source) =>
          (source['kind']?.toString() ?? '') == 'stream');
      if (dynamicServerResolver != null && !hasDirectStream) {
        final dynamicPages = <String>{
          if (serverPages.isNotEmpty)
            ...serverPages.take(2).map((entry) => entry['url']?.toString() ?? '')
                .where((value) => value.isNotEmpty)
          else
            uri.toString(),
        };
        for (final dynamicPage in dynamicPages) {
          List<Map<String, dynamic>> candidates = [];
          try {
            candidates = await dynamicServerResolver(dynamicPage);
          } catch (_) {
            // A dynamic failure must never discard static sources.
          }
          for (final candidate in candidates.take(16)) {
            final candidateUrl = candidate['url']?.toString().trim() ?? '';
            if (candidateUrl.isEmpty) continue;
            final candidateKind = candidate['kind']?.toString() ?? 'player_page';
            if (candidateKind == 'stream') {
              sources.add({
                'url': candidateUrl,
                'name': candidate['name']?.toString().trim().isNotEmpty == true
                    ? candidate['name'].toString().trim()
                    : StreamSourceDetector.sourceName(candidateUrl),
                'kind': 'stream',
              });
              continue;
            }
            try {
              final candidateUri = _validatedUri(candidateUrl);
              final candidateHtml = await _fetchPublicHtml(candidateUri)
                  .timeout(const Duration(seconds: 10));
              final candidateSources = _extractStreamSources(candidateHtml, candidateUri);
              if (candidateSources.isEmpty) {
                sources.add({
                  'url': candidateUri.toString(),
                  'name': candidate['name']?.toString().trim().isNotEmpty == true
                      ? candidate['name'].toString().trim()
                      : StreamSourceDetector.sourceName(candidateUri.toString()),
                  'kind': 'player_page',
                });
              } else {
                sources.addAll(candidateSources.map((source) => {
                  ...source,
                  'name': candidate['name']?.toString().trim().isNotEmpty == true
                      ? '${candidate['name']} - ${source['name'] ?? candidateUri.host}'
                      : source['name'],
                }));
              }
            } catch (_) {
              try {
                final candidateUri = _validatedUri(candidateUrl);
                sources.add({
                  'url': candidateUri.toString(),
                  'name': candidate['name']?.toString().trim().isNotEmpty == true
                      ? candidate['name'].toString().trim()
                      : StreamSourceDetector.sourceName(candidateUri.toString()),
                  'kind': 'player_page',
                });
              } catch (_) {}
            }
          }
        }
      }

      }

      final uniqueSources = <String, Map<String, dynamic>>{};
      for (final source in sources) {
        final sourceUrl = _normalizeMalformedSourceUrl(source['url']?.toString() ?? '');
        if (sourceUrl.isNotEmpty) uniqueSources[sourceUrl] = {...source, 'url': sourceUrl};
      }
      metadata['stream_sources'] = uniqueSources.values.toList();
      metadata['poster_url'] = _resolveImage(uri, metadata['poster_url']?.toString() ?? '');
      metadata['backdrop_url'] = _resolveImage(uri, metadata['backdrop_url']?.toString() ?? '');
      metadata['page_url'] = uri.toString();
      metadata['source_host'] = uri.host;
      if ((metadata['title']?.toString() ?? '').trim().isEmpty) {
        throw Exception('وصلنا إلى الصفحة، لكن لم نجد عنواناً واضحاً للعمل');
      }
      return metadata;
    } on http.ClientException {
      throw Exception('تعذر الاتصال بالموقع');
    } finally {
      client.close();
    }
  }

  static int? routeEpisodeNumber(Uri uri) {
    for(final part in uri.pathSegments.skip(2).toList().reversed){
      if(RegExp(r'(?:حلقة|episode|\bep)',caseSensitive:false).hasMatch(part)){
        final n=episodeNumber(part);
        if(n!=null&&n>0)return n;
      }
    }
    return null;
  }

  static int? episodeNumber(String text) {
    final digits = text.replaceAllMapped(RegExp('[٠-٩۰-۹]'),
        (m) => (m[0]!.codeUnitAt(0) & 15).toString());
    final match = RegExp(r'(?:الحلقة|حلقة|episode|\bep)\s*[:#_\-]?\s*(\d+)', caseSensitive:false).firstMatch(digits);
    return int.tryParse(match?.group(1) ?? digits.trim());
  }

  static Future<Map<String,Map<String,String>>> collectEpisodeLinks(
      Uri seriesUri, Future<String> Function(Uri) read, {void Function(int,Object)? onPageFailure}) async {

    final episodeLinks = <String, Map<String, String>>{};

    void addEpisodeLink(String rawValue, String title) {
      final normalized = rawValue.trim().replaceAll(r'\/', '/').replaceAll('&amp;', '&');
      final routeMatch = RegExp(
        r'''(?:https?://[^\s"'<>]+)?(/episode/[^\s"'<>\\]+)''',
        caseSensitive: false,
      ).firstMatch(normalized);
      if (routeMatch == null) return;
      final rawRoute = routeMatch.group(0)!;
      final uri = Uri.tryParse(rawRoute.startsWith('/episode/')
          ? seriesUri.resolve(rawRoute).toString()
          : rawRoute);
      if (uri == null || uri.host.toLowerCase() != seriesUri.host.toLowerCase()) return;
      try { _validatedUri(uri.toString()); } catch (_) { return; }
      final key = uri.removeFragment().toString();
      final number = routeEpisodeNumber(uri) ?? episodeNumber(title);
      if (episodeLinks.containsKey(key) &&
          (number == null || episodeLinks[key]!['number'] != '0')) return;
      episodeLinks[key] = {'title': title, 'number': (number ?? 0).toString()};
    }

    final pending = <int, Uri>{1: seriesUri};
    final seen = <int>{};
    while (pending.isNotEmpty) {
      final page = pending.keys.first;
      final current = pending.remove(page)!;
      if (!seen.add(page)) continue;
      String? html;
      Object? failure;
      for (var attempt=0;attempt<3;attempt++) {
        try { html=await read(current); break; }
        catch(error) {
          failure=error;
          if (attempt==2 || RegExp(r'HTTP\s+(401|403|404|410|429)').hasMatch(error.toString())) break;
          await Future<void>.delayed(Duration(milliseconds:600*(attempt+1)));
        }
      }
      if (html==null) {
        if (failure!=null) onPageFailure?.call(page,failure);
        if (episodeLinks.isEmpty && pending.isEmpty && failure!=null) throw failure;
        continue;
      }
      final before = episodeLinks.length;
      final anchorPattern = RegExp(r'<a\b[^>]*>[\s\S]*?</a>', caseSensitive: false);
      for (final match in anchorPattern.allMatches(html)) {
        final tag = match.group(0)!;
        final opening = RegExp(r'<a\b[^>]*>', caseSensitive: false).firstMatch(tag)?.group(0);
        if (opening == null) continue;
        final attrs = _attributes(opening);
        final title = _clean(attrs['title'] ?? attrs['aria-label'] ??
            tag.replaceAll(RegExp(r'<[^>]*>'), ' '));
        for (final key in ['href', 'data-href', 'data-url', 'data-link', 'data-src', 'onclick']) {
          final value = attrs[key];
          if (value != null && value.toLowerCase().contains('/episode/')) {
            addEpisodeLink(value, title);
          }
        }
      }
  
      // Some layouts use buttons/cards with data attributes instead of anchors.
      {
        final tagPattern = RegExp(r'<(?:button|div|li)[^>]*>', caseSensitive: false);
        for (final match in tagPattern.allMatches(html)) {
          final attrs = _attributes(match.group(0)!);
          final title = _clean(attrs['title'] ?? attrs['aria-label'] ?? attrs['data-title'] ?? '');
          for (final key in ['href', 'data-href', 'data-url', 'data-link', 'data-src', 'onclick']) {
            final value = attrs[key];
            if (value != null && value.toLowerCase().contains('/episode/')) {
              addEpisodeLink(value, title);
            }
          }
        }
      }
  
      // Also collect public episode routes exposed in inline scripts/JSON.
      {
        final rawPattern = RegExp(
          r'''(?:https?://[^\s"'<>]+)?/episode/[^\s"'<>\\]+''',
          caseSensitive: false,
        );
        for (final match in rawPattern.allMatches(html.replaceAll(r'\/', '/'))) {
          addEpisodeLink(match.group(0)!, '');
        }
      }
      if (seen.length > 1 && before == episodeLinks.length) continue;
      for (final tag in RegExp(r'<(?:a|link)\b[^>]*>',caseSensitive:false).allMatches(html)) {
        final href = _attributes(tag.group(0)!)['href'];
        if (href == null) continue;
        final target = Uri.tryParse(href.replaceAll('&amp;', '&'));
        if (target == null) continue;
        final next = current.resolveUri(target);
        if (!next.hasAuthority || next.scheme != seriesUri.scheme || next.origin != seriesUri.origin || next.userInfo.isNotEmpty ||
            next.path != seriesUri.path) continue;
        final n = int.tryParse(next.queryParameters['page'] ?? '');
        if (n == null || n < 1 || seen.contains(n)) continue;
        pending[n] = seriesUri.replace(queryParameters: {...seriesUri.queryParameters,'page':'$n'});
      }
    }
    return episodeLinks;
  }

  /// Imports publicly visible episode links from an Akwam series page.
  /// Only follows ordinary public episode/watch pages; it does not bypass
  /// authentication, anti-bot challenges, DRM, or protected player controls.
  static Future<List<Map<String, dynamic>>> inspectAkwamSeries(
    String rawUrl, {
    void Function(int)? onIncomplete,
    void Function(int, Object)? onEpisodeInspectionFailed,
    void Function(int, Object)? onListingPageFailed,
    Set<int> existingEpisodeNumbers = const {},
    Set<String> existingEpisodeUrls = const {},
    Future<List<Map<String, dynamic>>> Function(String url)? dynamicServerResolver,
  }) async {
    final seriesUri = _validatedUri(rawUrl).removeFragment();
    if (seriesUri.host.toLowerCase() != 'akwam.ss' &&
        !seriesUri.host.toLowerCase().endsWith('.akwam.ss')) {
      throw Exception('استيراد الحلقات التلقائي متاح حالياً لصفحات أكوام');
    }
    final episodeLinks = await collectEpisodeLinks(seriesUri, _fetchPublicHtml,onPageFailure:onListingPageFailed);
    if (episodeLinks.isEmpty) {
      throw Exception('لم أجد روابط حلقات ظاهرة في صفحة أكوام');
    }

    final episodes = <Map<String, dynamic>>[];
    final ordered = episodeLinks.entries.where((entry) {
      final ordinal = routeEpisodeNumber(Uri.parse(entry.key));
      return !existingEpisodeUrls.contains(entry.key) &&
          (ordinal == null || !existingEpisodeNumbers.contains(ordinal));
    }).toList()
      ..sort((a, b) => int.parse(a.value['number']!).compareTo(int.parse(b.value['number']!)));
    Future<Map<String, dynamic>> inspectEpisode(
      MapEntry<String, Map<String, String>> entry,
    ) async {
      final episodeUri = _validatedUri(entry.key);
      final episodeHtml = await _fetchPublicHtml(episodeUri);
      final episodePageTitle = _clean(_parseHtml(episodeHtml)['title']);
      final linkTitle = _clean(entry.value['title']);
      final resolvedEpisodeNumber = resolveAkwamEpisodeOrdinal(episodeUri, [
        routeEpisodeNumber(episodeUri), episodeNumber(episodePageTitle),
        episodeNumber(linkTitle), int.tryParse(entry.value['number'] ?? ''),
      ]);
      if (resolvedEpisodeNumber == null) throw const FormatException('رقم الحلقة غير واضح');
      final resolvedEpisodeTitle = 'الحلقة $resolvedEpisodeNumber';
      final watchUrl = _findPublicWatchUrl(episodeHtml, episodeUri);
      final servers = <Map<String, dynamic>>[];
      String? serverError = watchUrl == null ? 'لم يظهر رابط المشاهدة في صفحة الحلقة' : null;
      if (watchUrl != null) {
        final watchUri = _validatedUri(watchUrl);
        for(var attempt=0;attempt<3;attempt++){
          try {
          final watchHtml = await _fetchPublicHtml(watchUri);
          // أكوام فقط: نعتمد روابط أزرار السيرفرات الظاهرة على صفحة المشاهدة.
          // لا نتبع صفحات المزود ولا نستخرج روابط المشغّل الداخلية كي لا نعدّها
          // سيرفرات إضافية غير موجودة ضمن خيارات أكوام الأصلية.
          final buttonServers = _extractAkwamServerButtons(watchHtml, watchUri);
          final seenServerUrls = <String>{};
          for (final server in buttonServers) {
            final rawServerUrl = server['url']?.toString().trim() ?? '';
            if (rawServerUrl.isEmpty) continue;
            final serverUri = _validatedUri(rawServerUrl);
            final normalizedUrl = serverUri.replace(fragment: '').toString();
            if (!seenServerUrls.add(normalizedUrl)) continue;
            servers.add({
              'url': normalizedUrl,
              'name': 'S${servers.length + 1}',
              'kind': 'player_page',
            });
          }
          if(servers.isNotEmpty) break;
          serverError='لم تظهر سيرفرات صالحة في صفحة المشاهدة';
          } catch (error) {
            serverError = repairErrorDescription(error);
            // Do not retry permanent not-found or restricted public pages.
            if(RegExp(r'HTTP\s+(401|403|404|410|429)').hasMatch(error.toString())) break;
          }
          if(attempt<2) await Future<void>.delayed(Duration(milliseconds:700*(attempt+1)));
        }
        // لا نستخدم dynamicServerResolver هنا: قد يضيف روابط داخلية ليست أزرار أكوام.
      }
      return {
        'episode_number': resolvedEpisodeNumber,
        'title': resolvedEpisodeTitle,
        'source_page_url': episodeUri.toString(),
        'watch_url': watchUrl,
        'servers': servers,
        if (servers.isEmpty) 'server_error': serverError ?? 'لم تظهر سيرفرات صالحة في صفحة المشاهدة',
      };
    }

    // Process small batches independently; one failed episode cannot cancel its siblings.
    final failedEpisodeNumbers = <int>[];
    final inspectionErrors = <int, Object>{};
    for (var start = 0; start < ordered.length; start += 2) {
      if (start > 0) await Future<void>.delayed(const Duration(milliseconds: 700));
      final batch = ordered.skip(start).take(2);
      final inspected = await Future.wait(batch.map((entry) async {
        try {
          for(var attempt=0;;attempt++){
            try { return await inspectEpisode(entry); }
            catch(_){
              if(attempt>=2) rethrow;
              await Future.delayed(Duration(milliseconds:500*(attempt+1)));
            }
          }
        } catch (error) {
          final number = int.tryParse(entry.value['number'] ?? '') ?? 0;
          failedEpisodeNumbers.add(number);
          inspectionErrors[number] = error;
          return null;
        }
      }));
      episodes.addAll(inspected.whereType<Map<String, dynamic>>());
    }
    final inspectedNumbers = episodes.map((row) => row['episode_number'] as int).toSet();
    final unresolved = inspectionErrors.entries.where((entry) => !inspectedNumbers.contains(entry.key));
    for (final entry in unresolved) {
      onEpisodeInspectionFailed?.call(entry.key, entry.value);
    }
    if (unresolved.isNotEmpty) onIncomplete?.call(unresolved.length);
    if (episodes.isEmpty && failedEpisodeNumbers.isNotEmpty) {
      throw Exception('تعذر قراءة صفحات الحلقات المتاحة؛ فشل فحص ${failedEpisodeNumbers.length} حلقة');
    }
    episodes.sort((a,b) => (a['episode_number'] as int).compareTo(b['episode_number'] as int));
    final unique = <int,Map<String,dynamic>>{};
    for (final row in episodes) {
      final old = unique.putIfAbsent(row['episode_number'] as int, () => row);
      if (identical(old,row)) continue;
      final servers = old['servers'] as List;
      final urls = servers.map((s)=>s['url']).toSet();
      for (final s in row['servers'] as List) {
        if (urls.add(s['url'])) servers.add(s);
      }
    }
    return unique.values.toList();
  }

  /// Read only the listing, not every episode's playback links.
  static Future<List<Map<String,dynamic>>> browseEpisodes(String page) async {
    var uri=_validatedUri(page);
    if(MySeed.site(uri)||Shoof.site(uri)){
      if((MySeed.site(uri)&&MySeed.kind(uri)=='series')||(Shoof.site(uri)&&Shoof.kind(uri)=='series')){
        return shoofEpisodes(uri);
      }
      final meta=await inspect(page,metadataOnly:true);
      uri=_validatedUri(meta['page_url'].toString());
      if(meta['media_type']!='series')return [];
      return shoofEpisodes(uri);
    }
    final links=await collectEpisodeLinks(uri,_fetchPublicHtml);
    final season=titledSeason(Uri.decodeComponent(uri.path).replaceAll('-',' '))??1;
    final rows=<Map<String,dynamic>>[];
    for(final entry in links.entries){
      final episodeUri=Uri.parse(entry.key);
      final number=resolveAkwamEpisodeOrdinal(episodeUri,[routeEpisodeNumber(episodeUri),
        episodeNumber(entry.value['title']??''),int.tryParse(entry.value['number']??'')]);
      if(number==null||number<1)continue;
      final title=(entry.value['title']??'')+' '+Uri.decodeComponent(episodeUri.path).replaceAll('-',' ');
      rows.add({'episode_number':number,'season_number':titledSeason(title)??season,'source_page_url':entry.key});
    }
    return rows;
  }
  static Future<List<Map<String,dynamic>>> browseEpisodeServers(String page) async {
    final uri=_validatedUri(page);
    if(MySeed.site(uri)||Shoof.site(uri))return shoofServers(uri);
    final result=await inspect(page,directCatalogue:true);
    return (result['stream_sources'] as List? ?? const []).whereType<Map>()
        .map((row)=>Map<String,dynamic>.from(row)).toList();
  }

  /// Akwam's first-level public watch link represents the actual option.
  /// A download button or trailer is not another server. Never scrape a
  /// private stream endpoint or guess a signed media URL.
  static Future<List<Map<String,dynamic>>> _browseAkwamOptions(Uri uri,String html,Future<String> Function(Uri) read) async {
    final watch=_findPublicWatchUrl(html,uri);
    if(watch==null)return [];
    final watchUri=_validatedUri(watch);
    final body=await read(watchUri);
    return parseAkwamWatchChoices(watchUri,body);
  }

  static List<Map<String,dynamic>> parseAkwamWatchChoices(Uri watchUri,String html){
    if(!isAkwamHost(watchUri.host)||watchUri.scheme!='https'||!watchUri.path.startsWith('/watch/')||
        isRejectedContentHtml(watchUri.toString(),html))return [];
    final choices=<String,Map<String,dynamic>>{};
    for(final row in _extractAkwamServerButtons(html,watchUri)){
      final raw=row['url']?.toString()??'';
      final u=Uri.tryParse(raw);
      final name=row['name']?.toString()??'';
      if(u==null||u.scheme!='https'||u.userInfo.isNotEmpty||
        RegExp(r'(^|\.)(youtube\.com|youtu\.be|x\.com|twitter\.com|facebook\.com|t\.me|instagram\.com)$').hasMatch(u.host)||
        RegExp(r'تحميل|download|trailer|اعلان|إعلان|share|مشاركة',caseSensitive:false).hasMatch(name+' '+u.path))continue;
      final quality=RegExp(r'\b(?:240|360|480|540|576|720|1080|1440|2160)p\b',caseSensitive:false).firstMatch(name)?[0];
      choices[u.toString()]={...row,if(quality!=null)'quality':quality};
    }
    // A page containing the site's own player is itself a single watch
    // option. Do not count the download control as a second server.
    if(choices.isEmpty&&RegExp(r'''<video\b|(?:id|class)\s*=\s*["'][^"']*(?:video-player|videoPlayer|plyr|jwplayer|player)[^"']*["']''',caseSensitive:false).hasMatch(html)){
      final visible=_clean(html.replaceAll(RegExp(r'<script\b[\s\S]*?</script>|<style\b[\s\S]*?</style>',caseSensitive:false),' '));
      final qualities=RegExp(r'\b(?:240|360|480|540|576|720|1080|1440|2160)p\b',caseSensitive:false).allMatches(visible).map((m)=>m[0]!.toLowerCase()).toSet();
      choices[watchUri.toString()]={'url':watchUri.toString(),'name':'سيرفر مباشر','provider_name':'سيرفر مباشر','kind':'player_page',if(qualities.length==1)'quality':qualities.single};
    }
    return choices.values.toList();
  }

  static Future<List<Map<String,dynamic>>> shoofEpisodes(Uri uri) async =>
      MySeed.site(uri)?await MySeed.episodes(uri,_fetchPublicHtml):Shoof.listing(uri,await _fetchPublicHtml(uri));

  static Future<List<Map<String,dynamic>>> shoofServers(Uri uri) async =>
      MySeed.site(uri)?await MySeed.servers(uri,await _fetchPublicHtml(uri),_fetchPublicHtml):await Shoof.servers(uri,'',_fetchPublicHtml);

  static Future<String> _fetchPublicHtml(Uri initial) async {
    final client = http.Client();
    try {
      var uri = initial;
      for (var redirect = 0; redirect <= _maxRedirects; redirect++) {
        final request = http.Request('GET', uri)
          ..followRedirects = false
          ..headers.addAll({
            'User-Agent': 'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
            'Accept': 'text/html,application/xhtml+xml;q=0.9,*/*;q=0.5',
          });
        final streamed = await client.send(request).timeout(const Duration(seconds: 18));
        if (streamed.statusCode >= 300 && streamed.statusCode < 400) {
          final location = streamed.headers['location'];
          await streamed.stream.drain();
          if (location == null || redirect == _maxRedirects) {
            throw Exception('تعذر متابعة رابط إحدى الحلقات');
          }
          uri = _validatedUri(uri.resolve(location).toString());
          continue;
        }
        final response = await http.Response.fromStream(streamed);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw Exception('تعذر قراءة صفحة حلقة (HTTP ${response.statusCode})');
        }
        if (response.bodyBytes.length > _maxHtmlBytes) {
          throw Exception('صفحة إحدى الحلقات أكبر من الحد المسموح');
        }
        return utf8.decode(response.bodyBytes, allowMalformed: true);
      }
      throw Exception('تجاوز الموقع عدد التحويلات المسموح');
    } finally {
      client.close();
    }
  }

  static String _normalizeMalformedSourceUrl(String raw) {
    return raw.trim()
        .replaceFirstMapped(RegExp(r'^https?://(https?)//', caseSensitive: false),
            (match) => '${match.group(1)}://')
        .replaceFirst(RegExp(r'^https?://(?=https?://)', caseSensitive: false), '');
  }

  static Uri _validatedUri(String raw) {
    final uri = Uri.tryParse(_normalizeMalformedSourceUrl(raw));
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.hasPort && uri.port != 80 && uri.port != 443)) {
      throw Exception('أدخل رابط صفحة صحيح يبدأ بـ HTTPS أو HTTP');
    }
    final host = uri.host.toLowerCase();
    if (host == 'http' || host == 'https' || host == 'localhost' ||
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


  static String? _findPublicWatchUrl(String html, Uri pageUri) {
    final normalizedHtml = html.replaceAll(r'\/', '/').replaceAll('&amp;', '&');
    final candidateValues = <String>[];
    final tagPattern = RegExp(
      r'<(?:a|button|iframe|frame|form|div|span)[^>]*>',
      caseSensitive: false,
    );
    const urlAttributes = [
      'href', 'src', 'action', 'data-href', 'data-url', 'data-src',
      'data-lazy-src', 'data-embed', 'data-video', 'data-file', 'value',
      'onclick',
    ];
    for (final match in tagPattern.allMatches(normalizedHtml)) {
      final attrs = _attributes(match.group(0)!);
      for (final key in urlAttributes) {
        final value = attrs[key];
        if (value != null && value.trim().isNotEmpty) candidateValues.add(value.trim());
      }
    }
    final routePattern = RegExp(
      r'''(?:https?://[^\s"'<>]+)?/watch/[^\s"'<>\\]+''',
      caseSensitive: false,
    );
    for (final match in routePattern.allMatches(normalizedHtml)) {
      candidateValues.add(match.group(0)!);
    }
    for (final value in candidateValues) {
      final cleaned = value.replaceAll(r'\/', '/')
          .replaceAll('&amp;', '&').replaceAll(r'\u0026', '&');
      final routeMatch = RegExp(
        r'''(?:https?://[^\s"'<>]+)?(/watch/[^\s"'<>\\]+)''',
        caseSensitive: false,
      ).firstMatch(cleaned);
      if (routeMatch == null) continue;
      final rawRoute = routeMatch.group(0)!;
      final uri = Uri.tryParse(rawRoute.startsWith('/watch/')
          ? pageUri.resolve(rawRoute).toString()
          : rawRoute);
      if (uri == null ||
          uri.host.toLowerCase() != pageUri.host.toLowerCase() ||
          !uri.path.toLowerCase().contains('/watch/')) continue;
      try {
        _validatedUri(uri.toString());
        return uri.toString();
      } catch (_) {}
    }
    return null;
  }

  static List<Map<String, dynamic>> _extractAkwamServerButtons(String html, Uri pageUri) {
    final found = <String, Map<String, dynamic>>{};
    final normalized = html
        .replaceAll(r'\/', '/')
        .replaceAll(r'\u0026', '&')
        .replaceAll('&amp;', '&');
    final tagPattern = RegExp(
      r'<(?:a|button)\b[^>]*>[\s\S]*?</(?:a|button)>|<button\b[^>]*/?>',
      caseSensitive: false,
    );
    final openingPattern = RegExp(r'^<(?:a|button)\b[^>]*>', caseSensitive: false);
    final knownProvider = RegExp(
      r'(voe\.(?:sx|to|st)|doodstream|dood\.|mixdrop|streamtape|ok\.ru|vk\.com|vkvideo|uqload|filemoon|vidmoly|streamwish)',
      caseSensitive: false,
    );
    final serverMarker = RegExp(
      r'(server|stream|player|embed|quality|\bhd\b|4k|1080|720|480|سيرفر|جودة|مشاهدة|تشغيل|مشغل|بث)',
      caseSensitive: false,
    );
    for (final match in tagPattern.allMatches(normalized)) {
      final block = match.group(0)!;
      final opening = openingPattern.firstMatch(block)?.group(0);
      if (opening == null) continue;
      final attrs = _attributes(opening);
      final label = _clean(attrs['title'] ?? attrs['aria-label'] ??
          attrs['data-title'] ?? block.replaceAll(RegExp(r'<[^>]*>'), ' '));
      final hint = [
        attrs['class'] ?? '', attrs['id'] ?? '', attrs['name'] ?? '',
        attrs['role'] ?? '', attrs['data-server'] ?? '',
      ].join(' ');
      final candidates = <String>[];
      for (final key in [
        'href', 'data-href', 'data-url', 'data-link', 'data-src',
        'data-server', 'data-server-url', 'data-embed', 'onclick',
      ]) {
        final value = attrs[key];
        if (value == null || value.trim().isEmpty) continue;
        final urlMatch = RegExp(r'''(?:https?://[^\s"'<>]+|/[^\s"'<>]+)''')
            .firstMatch(value.replaceAll(r'\/', '/').replaceAll('&amp;', '&'));
        if (urlMatch != null) candidates.add(urlMatch.group(0)!);
      }
      for (final raw in candidates) {
        final parsed = Uri.tryParse(_normalizeMalformedSourceUrl(raw));
        if (parsed == null) continue;
        final target = pageUri.resolveUri(parsed);
        if ((target.scheme != 'http' && target.scheme != 'https') || target.host.isEmpty) continue;
        if (target.host.toLowerCase() == pageUri.host.toLowerCase()) continue;
        final marker = label + ' ' + hint + ' ' + target.host + ' ' + target.path;
        if (!knownProvider.hasMatch(marker) && !serverMarker.hasMatch(marker)) continue;
        try {
          _validatedUri(target.toString());
        } catch (_) {
          continue;
        }
        final canonical = target.replace(fragment: '').toString();
        found.putIfAbsent(canonical, () => {
          'url': canonical,
          'name': label.isEmpty ? 'Server' : label,
          'kind': 'player_page',
        });
      }
    }
    return found.values.toList();
  }

  static List<Map<String, dynamic>> _extractPublicServerPageLinks(String html, Uri pageUri) {
    final found = <String, Map<String, dynamic>>{};
    final normalized = html
        .replaceAll(r'\/', '/')
        .replaceAll(r'\u0026', '&')
        .replaceAll('&amp;', '&');
    const attributes = [
      'href', 'data-href', 'data-url', 'data-src', 'data-embed',
      'data-video', 'data-link', 'data-server', 'data-server-url',
      'data-iframe', 'data-source', 'data-provider-url', 'data-file',
      'data-target', 'onclick',
    ];

    void consider(String? raw, String label, String hint) {
      if (raw == null || raw.trim().isEmpty) return;
      final cleaned = raw.trim()
          .replaceAll(r'\/', '/')
          .replaceAll('&amp;', '&')
          .replaceAll(r'\u0026', '&');
      final match = RegExp(r'''(?:https?://[^\s"'<>]+|/[^\s"'<>]+|\.{1,2}/[^\s"'<>]+)''')
          .firstMatch(cleaned);
      if (match == null) return;
      final parsed = Uri.tryParse(_normalizeMalformedSourceUrl(match.group(0)!));
      if (parsed == null) return;
      final target = pageUri.resolveUri(parsed);
      if ((target.scheme != 'http' && target.scheme != 'https') ||
          target.host.isEmpty || target.toString() == pageUri.toString()) return;

      final marker = (label + ' ' + hint + ' ' + target.host + ' ' + target.path).toLowerCase();
      // Dots in raw RegExp strings must be escaped once, not twice.
      final looksLikeProvider = RegExp(
        r'(voe\.sx|voe\.to|voe\.st|lulustream|lulu\.st|mixdrop|doodstream|streamtape|streamsb|voesx)',
        caseSensitive: false,
      ).hasMatch(marker);
      final looksLikeServerPage = RegExp(
        r'(server|stream|player|embed|watch|play|video|quality|مشاهدة|شاهد|سيرفر|جودة|تشغيل|مشغل|بث)',
        caseSensitive: false,
      ).hasMatch(marker);
      if (!looksLikeProvider && !looksLikeServerPage) return;

      try { _validatedUri(target.toString()); } catch (_) { return; }
      final name = label.trim().isNotEmpty
          ? label.trim()
          : StreamSourceDetector.sourceName(target.toString());
      found[target.toString()] = {'url': target.toString(), 'name': name};
    }

    // Read links with their visible labels.
    final anchorPattern = RegExp(r'<a\b[^>]*>[\s\S]*?</a>', caseSensitive: false);
    for (final match in anchorPattern.allMatches(normalized)) {
      final block = match.group(0)!;
      final opening = RegExp(r'<a\b[^>]*>', caseSensitive: false)
          .firstMatch(block)?.group(0);
      if (opening == null) continue;
      final attrs = _attributes(opening);
      final label = _clean(attrs['title'] ?? attrs['aria-label'] ??
          attrs['data-title'] ?? block.replaceAll(RegExp(r'<[^>]*>'), ' '));
      final hint = (attrs['class'] ?? '') + ' ' + (attrs['id'] ?? '') + ' ' + (attrs['rel'] ?? '');
      for (final key in attributes) {
        consider(attrs[key], label, hint);
      }
    }

    // MySeed and similar pages also put server URLs on buttons, divs, and
    // iframe/data attributes rather than ordinary anchor hrefs.
    final tagPattern = RegExp(
      r'<(?:button|div|li|span|iframe|frame|source|video)\b[^>]*>',
      caseSensitive: false,
    );
    for (final match in tagPattern.allMatches(normalized)) {
      final tag = match.group(0)!;
      final attrs = _attributes(tag);
      final label = _clean(attrs['title'] ?? attrs['aria-label'] ??
          attrs['data-title'] ?? attrs['alt'] ?? '');
      final hint = (attrs['class'] ?? '') + ' ' + (attrs['id'] ?? '') + ' ' + (attrs['name'] ?? '');
      for (final key in attributes) {
        consider(attrs[key], label, hint);
      }
    }

    // Some public pages expose provider buttons as URLs in inline JavaScript/JSON.
    final scriptUrlPattern = RegExp(r'''https?://[^\s"'<>\\]+''', caseSensitive: false);
    for (final match in scriptUrlPattern.allMatches(normalized)) {
      consider(match.group(0), '', 'script');
    }
    final relativeUrlPattern = RegExp(r'''["']((?:/|\.{1,2}/)[^"']{1,500})["']''');
    for (final match in relativeUrlPattern.allMatches(normalized)) {
      consider(match.group(1), '', 'script');
    }

    return found.values.take(40).toList();
  }

    /// Read only direct media explicitly present in a public page's HTML.
  static Future<List<Map<String, dynamic>>> inspectPublicMediaPage(String rawUrl) async {
    final uri = _validatedUri(rawUrl);
    if (isRejectedContentPage(rawUrl)) return [];
    final html = await _fetchPublicHtml(uri);
    return _extractStreamSources(html, uri)
        .where((source) => source['kind'] == 'media').toList();
  }

  static List<Map<String, dynamic>> _extractStreamSources(String html, Uri pageUri) {
    final found = <String, Map<String, dynamic>>{};

    bool isDirectMedia(Uri uri) => RegExp(
      r'\.(?:m3u8|mp4|mkv|m4v|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|mpd)$',
      caseSensitive: false,
    ).hasMatch(uri.path);

    bool isGenericPage(Uri uri) =>
        uri.path == '/' ||
        RegExp(r'\.(?:jpe?g|png|gif|webp|svg|css|js|pdf|zip|woff2?|ico)$', caseSensitive: false).hasMatch(uri.path) ||
        RegExp(r'/(?:movies?|films?|series|shows?|episodes?|episode|seasons?|profile|favorite|favorites|contactus|recent|category|categories|tag|genre|login|register|search|about)(?:/|$)', caseSensitive: false).hasMatch(uri.path);

    bool isPlayerEmbed(Uri uri) {
      if (isDirectMedia(uri)) return true;
      if (isGenericPage(uri)) return false;
      final playerPath = RegExp(r'/(?:embed|player|video|stream|e|d|v)/[^/]+(?:/|$)', caseSensitive: false).hasMatch(uri.path) ||
          RegExp(r'/(?:embed|player)\.php$', caseSensitive: false).hasMatch(uri.path);
      if (!playerPath) return false;
      if (uri.host.toLowerCase() == pageUri.host.toLowerCase() &&
          !RegExp(r'/(?:embed|player|video|stream)/', caseSensitive: false).hasMatch(uri.path)) return false;
      if (RegExp(r'(?:facebook\.com|fbcdn\.net|instagram\.com|twitter\.com|x\.com|tiktok\.com)$', caseSensitive: false).hasMatch(uri.host)) return false;
      return true;
    }

    String qualityLabel(String value) {
      final match = RegExp(r'(2160p|4k|1440p|1080p|720p|480p|360p|240p)',
          caseSensitive: false).firstMatch(value);
      if (match == null) return '';
      final raw = match.group(1)!.toLowerCase();
      return raw == '4k' ? '2160p' : raw;
    }

    void add(String? raw, {
      required String kind,
      required bool embed,
      String qualityHint = '',
    }) {
      if (raw == null || raw.trim().isEmpty) return;
      final cleaned = raw.trim().replaceAll('&amp;', '&').replaceAll(r'\/', '/');
      final resolved = Uri.tryParse(_normalizeMalformedSourceUrl(cleaned));
      if (resolved == null) return;
      final uri = pageUri.resolveUri(resolved);
      if ((uri.scheme != 'http' && uri.scheme != 'https') ||
          (embed ? !isPlayerEmbed(uri) : !isDirectMedia(uri))) return;
      try { _validatedUri(uri.toString()); } catch (_) { return; }
      final url = uri.toString();
      final quality = qualityLabel('$qualityHint $url');
      final providerName = StreamSourceDetector.sourceName(url);
      found[url] = {
        'url': url,
        'name': quality.isEmpty ? providerName : '$quality - $providerName',
        'kind': isDirectMedia(uri) ? 'media' : kind,
        'referer': pageUri.toString(),
        if (quality.isNotEmpty) 'quality': quality,
      };
    }

    for (final match in RegExp(r'<(?:iframe|frame|embed)\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final attrs = _attributes(match.group(0)!);
      for (final key in ['src','data-src','data-lazy-src','data-url','data-embed','data-video','data-href','data-file']) {
        add(attrs[key], kind: 'iframe', embed: true);
      }
    }
    for (final match in RegExp(r'<(?:video|source)\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final attrs = _attributes(match.group(0)!);
      final qualityHint = [
        attrs['label'], attrs['title'], attrs['data-title'], attrs['data-quality'],
        attrs['quality'], attrs['data-res'], attrs['res'], attrs['aria-label'],
      ].whereType<String>().join(' ');
      for (final key in ['src','data-src','data-lazy-src','data-url','data-file']) {
        add(attrs[key], kind: 'media', embed: false, qualityHint: qualityHint);
      }
    }
    final normalized = html.replaceAll(r'\/', '/').replaceAll(r'\u0026', '&').replaceAll('&amp;', '&');
    final directPattern = RegExp(
      r'''https?://[^\s"'<>\\]+?\.(?:m3u8|mp4|mkv|m4v|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|mpd)(?:\?[^\s"'<>]*)?''',
      caseSensitive: false,
    );
    for (final match in directPattern.allMatches(normalized)) {
      final contextStart = (match.start - 140).clamp(0, normalized.length).toInt();
      final contextEnd = (match.end + 140).clamp(0, normalized.length).toInt();
      add(match.group(0), kind: 'media', embed: false,
          qualityHint: normalized.substring(contextStart, contextEnd));
      if (found.length >= 80) break;
    }
    return found.values.take(80).toList();
  }

  /// Read the visible story paragraph, not a search-engine boilerplate title.
  static String cleanPublicDescription(String raw){
    // Site marketing belongs outside the synopsis. Keep the story itself,
    // without site-brand phrases or links.
    final brand=RegExp(r'(?:شوف\s*لايف|ماي\s*سيد|عرب\s*سيد|[أا]كوام|توك\s*توك\s*سينما|shoof\s*live(?:\.[a-z0-9]+)?|my\s*seed(?:\.[a-z0-9]+)?|arab\s*seed(?:\.[a-z0-9]+)?|akwam(?:\.[a-z0-9]+)?|tuktuk\s*cinemas(?:\.[a-z0-9]+)?)',caseSensitive:false);
    final parts=raw.split(RegExp(r'(?<=[.!؟\n])\s+'));
    final out=<String>[];
    for(var text in parts){
      final promotional=brand.hasMatch(text)&&RegExp(r'^(?:شاهد|مشاهدة|تحم[ي]?ل|متوفر|تابع|زور|ادخل|watch|download|available)',caseSensitive:false).hasMatch(text.trim());
      if(promotional)continue;
      text=text.replaceAll(RegExp(r'https?://[^\s<>]+',caseSensitive:false),'')
        .replaceAll(RegExp(r'(?:على|عبر|من خلال|في موقع|موقع|منصة|on|via)\s*'+brand.pattern,caseSensitive:false),'')
        .replaceAll(brand,'').replaceAll(RegExp(r'\s+'),' ').trim();
      if(text.isNotEmpty)out.add(text);
    }
    return out.join(' ').trim();
  }

  static String publicStory(String html){
    for(final h in RegExp(r'<h[1-6]\b[^>]*>([\s\S]*?)</h[1-6]>',caseSensitive:false).allMatches(html)){
      final label=_clean(h[1]);
      if(!RegExp(r'^(?:قصة (?:الفيلم|المسلسل|العمل)|القصة(?: والوصف)?|الوصف|story|synopsis|plot)$',caseSensitive:false).hasMatch(label))continue;
      final tail=html.substring(h.end,(h.end+12000).clamp(0,html.length).toInt());
      final until=RegExp(r'<h[1-6]\b',caseSensitive:false).firstMatch(tail);
      final section=until==null?tail:tail.substring(0,until.start);
      final paragraphs=RegExp(r'<p\b[^>]*>([\s\S]*?)</p>',caseSensitive:false).allMatches(section)
        .map((m)=>_clean(m[1])).where((t)=>t.length>=25).take(3).toList();
      if(paragraphs.isNotEmpty)return paragraphs.join('\n');
    }
    for(final m in RegExp(r'''<(?:p|div)\b[^>]*(?:itemprop\s*=\s*["']description["']|class\s*=\s*["'][^"']*(?:story|synopsis|plot)[^"']*["'])[^>]*>([\s\S]*?)</(?:p|div)>''',caseSensitive:false).allMatches(html)){
      final t=_clean(m[1]);
      if(t.length>=30&&t.length<=2500)return t;
    }
    return '';
  }

  static Map<String, dynamic> _parseHtml(String html) {
    final meta = <String, String>{};
    for (final match in RegExp(r'<meta\b[^>]*>', caseSensitive: false).allMatches(html)) {
      final tag = match.group(0)!;
      final attrs = _attributes(tag);
      final key = (attrs['property'] ?? attrs['name'] ?? attrs['itemprop'] ?? '').toLowerCase();
      final value = attrs['content'] ?? '';
      if (key.isNotEmpty && value.isNotEmpty) meta[key] = _clean(value);
    }

    final titleTag = RegExp(r'<title\b[^>]*>([\s\S]*?)</title>', caseSensitive: false)
        .firstMatch(html)?.group(1);
    final jsonLd = <Map<String, dynamic>>[];
    for (final match in RegExp(
      r"""<script\b[^>]*type=["\']application/ld\+json["\'][^>]*>([\s\S]*?)</script>""",
      caseSensitive: false,
    ).allMatches(html)) {
      try {
        final decoded = jsonDecode(match.group(1)!.trim());
        _collectJsonLd(decoded, jsonLd);
      } catch (_) {
        // Ignore malformed structured data and keep standard page metadata.
      }
    }

    final structured = jsonLd.firstWhere(
      (item) => _hasMediaType(item),
      orElse: () => jsonLd.isNotEmpty ? jsonLd.first : <String, dynamic>{},
    );
    final title = _firstNonEmpty([
      structured['name'],
      structured['headline'],
      meta['og:title'],
      meta['twitter:title'],
      meta['title'],
      titleTag,
    ]);
    final description = _firstNonEmpty([
      structured['description'],
      meta['og:description'],
      meta['twitter:description'],
      meta['description'],
    ]);
    final structuredImage = _firstImage(structured['image']);
    final image = structuredImage.isNotEmpty
        ? structuredImage
        : _firstNonEmpty([meta['og:image'], meta['twitter:image'], meta['image']]);
    final date = _firstNonEmpty([
      structured['datePublished'],
      structured['dateCreated'],
      meta['article:published_time'],
      meta['release_date'],
    ]);
    final ratingValue = _nestedValue(structured['aggregateRating'], 'ratingValue') ??
        meta['rating'];
    final genres = structured['genre'] ?? meta['genre'];
    final director = _personNames(structured['director']);
    final actors = _personNames(structured['actor']);

    return {
      'title': _clean(title),
      'description': _clean(description),
      'poster_url': image,
      'backdrop_url': _firstNonEmpty([
        meta['og:image:secure_url'],
        meta['twitter:image'],
      ]),
      'release_year': _year(date),
      'rating': double.tryParse(ratingValue?.toString() ?? ''),
      'category': genres is List ? genres.map(_clean).join('، ') : _clean(genres),
      'director': director,
      'cast': actors,
      'media_type': _mediaType(structured),
    };
  }

  static Map<String, String> _attributes(String tag) {
    final result = <String, String>{};
    final pattern = RegExp(r'''([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''');
    for (final match in pattern.allMatches(tag)) {
      result[match.group(1)!.toLowerCase()] =
          match.group(2) ?? match.group(3) ?? match.group(4) ?? '';
    }
    return result;
  }

  static void _collectJsonLd(dynamic value, List<Map<String, dynamic>> output) {
    if (value is List) {
      for (final item in value) {
        _collectJsonLd(item, output);
      }
    } else if (value is Map) {
      final map = Map<String, dynamic>.from(value);
      output.add(map);
      final graph = map['@graph'];
      if (graph != null) _collectJsonLd(graph, output);
      final main = map['mainEntity'];
      if (main != null) _collectJsonLd(main, output);
    }
  }

  static bool _hasMediaType(Map<String, dynamic> item) =>
      _mediaType(item) != 'unknown';

  static String _mediaType(Map<String, dynamic> item) {
    final raw = item['@type'];
    final types = raw is List ? raw.map((e) => e.toString()).join(' ') : raw?.toString() ?? '';
    final value = types.toLowerCase();
    if (value.contains('movie') || value.contains('tvseries') || value.contains('series')) {
      return value.contains('movie') ? 'movie' : 'series';
    }
    return 'unknown';
  }

  static dynamic _nestedValue(dynamic value, String key) {
    if (value is Map) return value[key];
    return null;
  }

  static String _firstImage(dynamic value) {
    if (value is String) return value;
    if (value is List && value.isNotEmpty) return _firstImage(value.first);
    if (value is Map) return _firstNonEmpty([value['url'], value['contentUrl']]);
    return '';
  }

  static String _personNames(dynamic value) {
    if (value == null) return '';
    final values = value is List ? value : [value];
    return values.map((person) {
      if (person is Map) return _clean(person['name']);
      return _clean(person);
    }).where((name) => name.isNotEmpty).join('، ');
  }

  static String _firstNonEmpty(Iterable<dynamic> values) {
    for (final value in values) {
      if (value == null) continue;
      final text = value.toString().trim();
      if (text.isNotEmpty && text != 'null') return text;
    }
    return '';
  }

  static String _resolveImage(Uri pageUri, String value) {
    if (value.trim().isEmpty) return '';
    final imageUri = Uri.tryParse(value.trim());
    if (imageUri == null) return '';
    return pageUri.resolveUri(imageUri).toString();
  }

  static String _year(String value) {
    final match = RegExp(r'\b(19|20)\d{2}\b').firstMatch(value);
    return match?.group(0) ?? '';
  }

  static String _clean(dynamic value) {
    if (value == null) return '';
    var text = value.toString().replaceAll(RegExp(r'<[^>]*>'), ' ').trim();
    const entities = {
      '&amp;': '&',
      '&quot;': '"',
      '&#39;': "'",
      '&apos;': "'",
      '&lt;': '<',
      '&gt;': '>',
      '&nbsp;': ' ',
    };
    entities.forEach((key, replacement) {
      text = text.replaceAll(key, replacement);
    });
    return text.replaceAll(RegExp(r'\s+'), ' ').trim();
  }
}
