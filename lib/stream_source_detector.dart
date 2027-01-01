import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// أسماء مصادر المحتوى التي يتعرّف عليها ShamTV.
/// التعرّف على المصدر لا يعني أن كل خوادمه أو محتواه متاح دائماً.
class StreamSourceDetector {
  static final Set<String> _verifiedHlsPlaylistUrls = <String>{};

  static const List<String> supportedSourceNames = [
    'm3u8', 'mp4', 'mkv', 'php',
    'Animixplay', 'Dropbox', 'DoodStream', 'Dailymotion', 'Embed',
    'Fembed', 'Facebook', 'GoogleDrive', 'GogoAnime', 'MixDrop',
    'MediaShore', 'Onedrive', 'OKru', 'StreamTape', 'StreamSB',
    'Twitter', 'VK', 'Voesx', 'Voot', 'Vudeo', 'Vimeo', 'Yandex',
    'YoutubeLive', 'Youtube',
  ];

  static const Map<String, List<String>> _hostAliases = {
    'Animixplay': ['animixplay'],
    'Dropbox': ['dropbox.com', 'dropboxusercontent.com'],
    'DoodStream': ['doodstream', 'dood.'],
    'Dailymotion': ['dailymotion.com', 'dai.ly'],
    'Fembed': ['fembed'],
    'Facebook': ['facebook.com', 'fb.watch', 'fbcdn.net'],
    'GoogleDrive': ['drive.google.com', 'googleusercontent.com'],
    'GogoAnime': ['gogoanime'],
    'MixDrop': ['mixdrop'],
    'MediaShore': ['mediashore'],
    'Onedrive': ['onedrive.live.com', '1drv.ms'],
    'OKru': ['ok.ru'],
    'StreamTape': ['streamtape'],
    'StreamSB': ['streamsb', 'sbembed'],
    'Twitter': ['twitter.com', 'x.com', 'twimg.com'],
    'VK': ['vk.com', 'vkvideo.ru'],
    'Voesx': ['voesx', 'voe.sx', 'voe.to', 'voe.st'],
    'LuluStream': ['lulustream.com', 'lulustream.net', 'lulu.st'],
    'Voot': ['voot.com', 'jiotv.com'],
    'Vudeo': ['vudeo'],
    'Vimeo': ['vimeo.com', 'vimeocdn.com'],
    'Yandex': ['yandex.', 'disk.yandex'],
    'YoutubeLive': ['youtube.com/live'],
    'Youtube': ['youtube.com', 'youtu.be', 'googlevideo.com'],
  };

  /// يتحقق من محتوى رابط HTTP قبل تصنيفه كصفحة تضمين؛ بعض مزودي البث
  /// يعيدون قائمة HLS فعلية من endpoint لا ينتهي بـ .m3u8.
  static Future<String?> probeHlsPlaylistUrl(
    String rawUrl, {
    Map<String, String> headers = const <String, String>{},
  }) async {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || !{'http', 'https'}.contains(uri.scheme.toLowerCase())) {
      return null;
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.getUrl(uri).timeout(const Duration(seconds: 6));
      request.followRedirects = true;
      request.headers.set(HttpHeaders.acceptHeader,
          'application/vnd.apple.mpegurl, application/x-mpegURL, */*');
      request.headers.set(HttpHeaders.userAgentHeader,
          headers.entries.firstWhere(
            (entry) => entry.key.toLowerCase() == 'user-agent',
            orElse: () => const MapEntry('User-Agent',
                'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120.0 Mobile Safari/537.36'),
          ).value);
      for (final entry in headers.entries) {
        final key = entry.key.trim();
        if (key.isEmpty || RegExp(
          r'^(host|content-length|connection|proxy-)',
          caseSensitive: false,
        ).hasMatch(key)) continue;
        if (key.toLowerCase() == 'user-agent') continue;
        request.headers.set(key, entry.value);
      }
      final response = await request.close().timeout(const Duration(seconds: 6));
      if (response.statusCode < 200 || response.statusCode >= 300) return null;
      final iterator = StreamIterator<List<int>>(response);
      final bytes = <int>[];
      try {
        while (bytes.length < 65536 &&
            await iterator.moveNext().timeout(const Duration(seconds: 5))) {
          bytes.addAll(iterator.current);
          final preview = latin1.decode(bytes, allowInvalid: true);
          if (preview.contains('#EXTM3U')) break;
        }
      } finally {
        await iterator.cancel();
      }
      final body = utf8.decode(bytes, allowMalformed: true)
          .replaceFirst('\uFEFF', '').trimLeft();
      if (!body.startsWith('#EXTM3U')) return null;
      final finalUrl = response.redirects.isNotEmpty
          ? uri.resolve(response.redirects.last.location.toString()).toString()
          : uri.toString();
      _verifiedHlsPlaylistUrls
        ..add(rawUrl.trim())
        ..add(finalUrl);
      return finalUrl;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static bool isDirectMediaUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    if (_verifiedHlsPlaylistUrls.contains(rawUrl.trim()) ||
        _verifiedHlsPlaylistUrls.contains(uri.toString())) return true;

    // Some live providers serve HLS playlists through dynamic PHP endpoints.
    // Let the media engine inspect the response instead of relying on its suffix.
    const extensions =
        r'\.(m3u8|mp4|mkv|m4v|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|mpd|mp3|aac|m4a|ogg|wav|php)$';
    return RegExp(extensions).hasMatch(uri.path.toLowerCase());
  }

  /// Display an actual provider label only; generic placeholders, media
  /// extensions and a bare quality are not source names.
  static String? explicitSourceName(Object? label) {
    var name=label?.toString().trim()??'';
    name=name.replaceFirst(RegExp(r'^(?:\d{3,4}p|[248]k|fhd|hd|sd)\s*[-–|:]\s*',caseSensitive:false),'').trim();
    if(name.isEmpty||name.length>48||name.contains('://')||
      RegExp(r'^(?:s\s*\d+|(?:server|السيرفر|سيرفر|الخادم|خادم)(?:\s*(?:رقم\s*)?(?:\d+|الاول|الأول|الثاني|الثالث|الرابع|الخامس|السادس))?|embed|direct(?:\s+media)?|player(?:_page)?|رابط غير معروف|\d+|\d{3,4}p|[248]k|fhd|hd|sd|m3u8|mp4|mkv|m4v|mov|webm|ts|mpd|php|video)$',caseSensitive:false).hasMatch(name))return null;
    return name;
  }
  static String? actualProvider(String url)=>explicitSourceName(sourceName(url));

  static String namedServer(Map row,int index){
    for(final candidate in [row['provider_name'],row['name'],row['server_name']]){
      final label=explicitSourceName(candidate);
      if(label!=null)return label;
    }
    return actualProvider((row['url']??row['stream_url']??'').toString())??'S'+(index+1).toString();
  }

  static bool isNonPlaybackHost(Uri u)=>RegExp(
    r'(^|\.)(x\.com|twitter\.com|facebook\.com|t\.me|youtube\.com|youtu\.be|instagram\.com)$',
    caseSensitive:false).hasMatch(u.host);
  static String directCatalogueName(Map row,int index){
    final url=(row['url']??row['stream_url']??'').toString();
    final labels=[row['provider_name'],row['name'],row['server_name']];
    if(labels.any((v)=>RegExp(r'مباشر|(?:^|\s)direct(?:\s|$)',caseSensitive:false).hasMatch(v?.toString()??'')))return 'سيرفر مباشر';
    for(final candidate in labels){
      final name=explicitSourceName(candidate);
      if(name!=null)return name;
    }
    if(RegExp(r'\.(?:mp4|m3u8|mpd|webm)$',caseSensitive:false).hasMatch(Uri.tryParse(url)?.path??''))return 'سيرفر مباشر';
    final detected=actualProvider(url);
    if(detected!=null)return detected;
    const words=['الأول','الثاني','الثالث','الرابع','الخامس','السادس','السابع','الثامن','التاسع','العاشر'];
    return index>=0&&index<words.length?'السيرفر '+words[index]:'السيرفر '+(index+1).toString();
  }

  static String sourceName(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.host.isEmpty) return 'رابط غير معروف';
    final host = uri.host.toLowerCase();
    final full = rawUrl.toLowerCase();
    for (final entry in _hostAliases.entries) {
      if (entry.value.any((alias) => host.contains(alias) || full.contains(alias))) {
        return entry.key;
      }
    }
    if (isDirectMediaUrl(rawUrl)) {
      return uri.path.split('.').last.toLowerCase();
    }
    return 'Embed';
  }
}
