// Keep provider pages stable in the catalogue. Temporary URLs are device-local.
class VodPagePolicy {
  static bool isPage(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.scheme != 'https' || uri.userInfo.isNotEmpty) return false;
    final host = uri.host.toLowerCase();
    if(host=='myseed.sbs' && uri.port==443){
      final p=uri.pathSegments.where((s)=>s.isNotEmpty).toList();
      return p.length==2 && p.last=='watch' && !p.first.contains('/') &&
        (p.first.startsWith('فيلم-')||p.first.startsWith('مسلسل-'));
    }
    return (host=='akwam.ss'&&uri.port==443&&uri.path.startsWith('/watch/')) ||
        (host == 'shooof.online' &&
            (uri.path.startsWith('/play/') || uri.path.startsWith('/albaplayer/'))) ||
        (const {'shooflive.vip','shooflive.cloud'}.contains(host) && (uri.path.startsWith('/episode/')||uri.path.startsWith('/movies/')) &&
            uri.path.endsWith('/servers/'));
  }

  static String choose(Iterable<dynamic> values) {
    String fallback = '';
    for (final value in values) {
      if (value is! String) continue;
      final uri = Uri.tryParse(value);
      if (uri == null || !{'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty || uri.userInfo.isNotEmpty) continue;
      final path = uri.path.toLowerCase();
      if (path.endsWith('.m3u8')) return value;
      if (fallback.isEmpty && RegExp(r'\.(mp4|webm|mkv|m4v|mov|mpd)$').hasMatch(path)) {
        fallback = value;
      }
    }
    return fallback;
  }
}
