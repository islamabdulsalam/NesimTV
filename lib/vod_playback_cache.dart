import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'vod_page_policy.dart';

/// A locally scoped, short-lived copy of a playback URL that already worked.
/// The original source remains authoritative. This never modifies a signature,
/// sends a URL to another device, or caches cookies/authorization headers.
class VodPlaybackLink {
  final String url;
  final Map<String, String> headers;
  const VodPlaybackLink(this.url, this.headers);
}

class VodPlaybackCache {
  static const _prefix = 'shamtv_vod_link_v1_';
  static const _limit = 512;
  final DateTime Function() now;
  VodPlaybackCache({DateTime Function()? now}) : now = now ?? DateTime.now;

  static String key(String account, String content, String source) =>
      _prefix + base64Url.encode(utf8.encode(jsonEncode([account, content, source])));

  static bool isMediaPrefix(String url,List<int> bytes){
    final path=Uri.parse(url).path.toLowerCase();
    final body=utf8.decode(bytes,allowMalformed:true).trimLeft();
    if(path.endsWith('.m3u8'))return body.startsWith('#EXTM3U') &&
      (body.contains('#EXT-X-STREAM-INF')||body.contains('#EXTINF:'));
    if(path.endsWith('.mp4')||path.endsWith('.m4v'))return bytes.length>=12 &&
      String.fromCharCodes(bytes.sublist(4,8))=='ftyp';
    return false;
  }

  static bool shareable(String url){
    final u=Uri.tryParse(url);
    return u!=null && u.scheme=='https' && u.port==443 && u.userInfo.isEmpty &&
      !u.hasQuery && !u.hasFragment && VodPagePolicy.choose([url]).isNotEmpty &&
      !RegExp(r'(token|session|signature|auth|expire|/\d{10}/)',caseSensitive:false).hasMatch(u.path);
  }

  VodPlaybackLink? sharedLink(dynamic value,String source) {
    if(value is! Map || value['source']!=source || !VodPagePolicy.isPage(source))return null;
    final url=value['url'];
    final expires=value['expires'];
    if(url is! String || expires is! int || expires<=_seconds || expires>_seconds+43200 ||
      !shareable(url)) return null;
    return VodPlaybackLink(url,{});
  }

  static int? expiresAt(String url, int issued) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.userInfo.isNotEmpty ||
        VodPagePolicy.choose([url]).isEmpty) return null;
    final q = uri.queryParameters;
    // Default for providers which do not supply an explicit expiration.
    var deadline = issued + 30 * 60;
    final absolute = int.tryParse(q['expires'] ?? q['exp'] ?? '');
    final s = int.tryParse(q['s'] ?? '');
    final e = int.tryParse(q['e'] ?? '');
    if (absolute != null) {
      if (absolute < 946684800) return null;
      deadline = absolute;
    } else if (s != null && e != null) {
      if (s < 946684800 || e <= 0 || e > 7 * 86400) return null;
      deadline = s + e;
    }
    final cap = issued + 12 * 3600;
    if (deadline > cap) deadline = cap;
    // Leave a small margin; never extend the original lifetime.
    return deadline - 60 > issued ? deadline - 60 : null;
  }

  static bool canStoreHeaders(Map<String, String> headers) =>
      headers.entries.every((e) =>
        const {'referer','user-agent','origin','accept'}.contains(e.key.toLowerCase()) &&
        !e.value.contains('\r') && !e.value.contains('\n'));

  int get _seconds => now().millisecondsSinceEpoch ~/ 1000;

  Future<VodPlaybackLink?> read(String cacheKey) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(cacheKey);
      if (raw == null) return null;
      final data = jsonDecode(raw) as Map;
      final expires = data['expires'] as int;
      final saved = data['saved'] as int;
      final url = data['url'] as String;
      final headers = Map<String, String>.from(data['headers'] as Map);
      final allowed = expiresAt(url, saved);
      if (saved > _seconds || expires <= _seconds || allowed == null ||
          expires > allowed || !canStoreHeaders(headers)) {
        await prefs.remove(cacheKey);
        return null;
      }
      return VodPlaybackLink(url, headers);
    } catch (_) { return null; }
  }

  /// Store only after playback or a successful media probe.
  Future<void> remember(String cacheKey, VodPlaybackLink link, int issued) async {
    try {
      final expires = expiresAt(link.url, issued);
      if (expires == null || expires <= _seconds || !canStoreHeaders(link.headers)) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(cacheKey, jsonEncode({
        'url':link.url,'headers':link.headers,'expires':expires,'saved':issued,
      }));
      final entries = <MapEntry<String,int>>[];
      for (final k in prefs.getKeys().where((k)=>k.startsWith(_prefix))) {
        try {
          final d = jsonDecode(prefs.getString(k) ?? '') as Map;
          if ((d['expires'] as int) <= _seconds) { await prefs.remove(k); }
          else { entries.add(MapEntry(k,d['saved'] as int)); }
        } catch (_) { await prefs.remove(k); }
      }
      entries.sort((a,b)=>b.value.compareTo(a.value));
      for (final entry in entries.skip(_limit)) { await prefs.remove(entry.key); }
    } catch (_) { /* Playback still works if local storage is unavailable. */ }
  }

  Future<void> forget(String cacheKey, {String? expectedUrl}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (expectedUrl != null) {
        final raw = prefs.getString(cacheKey);
        if (raw == null) return;
        final data = jsonDecode(raw) as Map;
        if (data['url'] != expectedUrl) return;
      }
      await prefs.remove(cacheKey);
    } catch (_) {}
  }

  /// Try the saved URL first. A failed cached attempt gets one fresh resolution.
  /// A canceled or failed fresh attempt never populates the cache.
  Future<VodPlaybackLink?> play(String cacheKey, {
    required Future<VodPlaybackLink?> Function() resolve,
    required Future<bool> Function(VodPlaybackLink, bool) open,
    required bool Function() active,
    bool allowCache = true,
    VodPlaybackLink? prepared,
    Future<VodPlaybackLink?>? Function()? preparing,
  }) async {
    final previous = allowCache ? ((await read(cacheKey)) ?? prepared) : null;
    if (!active()) return null;
    if (previous != null) {
      if (await open(previous,true)) return previous;
      if (!active()) return null;
      await forget(cacheKey,expectedUrl:previous.url);
    }
    if (!active()) return null;
    // Reuse the current resolver only on a cache miss. A failed saved link
    // always gets an independent retry, not the same stale candidate.
    final pending=previous==null && allowCache ? preparing?.call() : null;
    final candidate=pending==null ? null : await pending;
    if(!active())return null;
    if(candidate!=null){
      final started=_seconds;
      if(await open(candidate,true)){
        if(!active())return null;
        await remember(cacheKey,candidate,started);
        return candidate;
      }
      if(!active())return null;
    }
    final fresh = await resolve();
    if (fresh == null || !active()) return null;
    final issued = _seconds;
    if (!await open(fresh,false) || !active()) return null;
    if (allowCache) await remember(cacheKey,fresh,issued);
    return fresh;
  }
}

// Keep one short-lived list per title on the details screen. A tap while
// loading joins the same request. Never let player sorting mutate the list.
class VodServerLists {
  final _requests=<String,Future<List<Map<String,dynamic>>>>{};
  final _started=<String,DateTime>{};
  final DateTime Function() now;
  VodServerLists({DateTime Function()? clock}):now=clock??DateTime.now;
  void clear(){_requests.clear();_started.clear();}
  Future<List<Map<String,dynamic>>> get(String key,
      Future<List<Map<String,dynamic>>> Function() fetch) async {
    final start=_started[key];
    if(start==null || now().difference(start)>=const Duration(seconds:90)){
      if(_requests.length>=32){
        final first=_requests.keys.first;
        _requests.remove(first);_started.remove(first);
      }
      _started[key]=now();
      _requests[key]=Future.sync(fetch);
    }
    final pending=_requests[key]!;
    void discard(){
      if(identical(_requests[key],pending)){_requests.remove(key);_started.remove(key);}
    }
    try{
      final rows=await pending;
      if(rows.isEmpty)discard();
      return rows.map((r)=>Map<String,dynamic>.from(r)).toList();
    }catch(_){discard();rethrow;}
  }
}

class FirstServerSlot<T extends Object> {
  FirstServerSlot(this.release);
  final void Function(T) release;
  T? _value;
  String? _key;
  int _generation=0;
  int reset(){
    _generation++;
    final old=_value;
    _value=null;
    _key=null;
    if(old!=null)release(old);
    return _generation;
  }
  bool current(int token)=>token==_generation;
  bool attach(int token,String key,T value){
    if(!current(token)||_value!=null){release(value);return false;}
    _key=key;_value=value;return true;
  }
  T? peek(String key)=>_key==key?_value:null;
  T? claim(String key){
    final item=_key==key?_value:null;
    if(item!=null)_value=null;
    reset();
    return item;
  }
}

class VodLinkBatch {
  final requested=<String>{};
  final _claimed=<String>{};
  final _links=<String,({VodPlaybackLink link,int until})>{};
  final int Function() clock;
  bool stopped=false;
  VodLinkBatch({int Function()? now}):clock=now??(()=>DateTime.now().millisecondsSinceEpoch~/1000);

  Future<void> run(Iterable<String> keys,Future<VodPlaybackLink?> Function(String) fetch) async {
    final queue=keys.iterator;
    Future<void> worker() async {
      while(!stopped&&queue.moveNext()){
        final key=queue.current;
        if(!_claimed.add(key))continue;
        try{
          final link=await fetch(key);
          if(stopped||requested.contains(key)||link==null||!VodPlaybackCache.canStoreHeaders(link.headers))continue;
          final now=clock();
          final expires=VodPlaybackCache.expiresAt(link.url,now);
          if(expires!=null)_links[key]=(link:link,until:expires<now+180?expires:now+180);
        }catch(_){/* A failed option never prevents the next lookup. */}
      }
    }
    await Future.wait([worker(),worker()]);
  }
  bool ready(String key)=>!stopped&&(_links[key]?.until??0)>clock();
  VodPlaybackLink? take(String key){
    requested.add(key);
    _claimed.add(key);
    final item=_links.remove(key);
    return !stopped&&item!=null&&item.until>clock()?item.link:null;
  }
  void stop(){stopped=true;_links.clear();}
}
