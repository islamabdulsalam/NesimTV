import 'content_page_import_service.dart';
import 'shamtv_background_import_service.dart';
import 'package:media_kit/media_kit.dart' show Player, Media;
import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'admin_auth_service.dart';
import 'main.dart' show ShamTVServerResolverPage;
import 'vod_page_policy.dart';
import 'vod_playback_cache.dart';

class VodAutoHost extends StatefulWidget {
  final Widget child;
  const VodAutoHost({super.key,required this.child});
  @override
  State<VodAutoHost> createState()=>_VodAutoHostState();
}
class _VodAutoHostState extends State<VodAutoHost> with WidgetsBindingObserver {
  final queue=<VodPreparation>[];
  final jobs=<String>{};
  Timer? timer;
  bool running=true,reading=false;
  String get account=>AuthService.isInitialized ? (AuthService.client.auth.currentUser?.id??'guest') : 'offline';
  late String owner;
  @override
  void initState(){
    super.initState();
    owner=account;
    WidgetsBinding.instance.addObserver(this);
    VodPreparation.host=this;
    timer=Timer.periodic(const Duration(seconds:30),(_)=>_check());
    WidgetsBinding.instance.addPostFrameCallback((_)=>_check());
  }
  void add(String type,List<String> ids,{bool priority=false,String? job,List<Map<String,dynamic>>? loaded}){
    if(!mounted||!AuthService.isInitialized||ids.isEmpty)return;
    if(owner!=account){owner=account;queue.clear();jobs.clear();}
    if(job!=null && !jobs.add(job))return;
    final unique=ids.where((e)=>e.isNotEmpty).toSet().toList();
    if(unique.isEmpty)return;
    final existing=queue.indexWhere((e)=>e.type==type && e.ids.join(',')==unique.join(','));
    if(existing>=0){
      if(priority && existing>0)setState(()=>queue.insert(0,queue.removeAt(existing)));
      return;
    }
    late final VodPreparation task;
    task=VodPreparation(key:UniqueKey(),type:type,ids:unique,loaded:loaded,onDone:(){
      if(!mounted||!queue.contains(task))return;
      setState(()=>queue.remove(task));
    });
    setState(()=>queue.insert(priority?0:queue.length,task));
  }
  Future<void> _check() async {
    if(!mounted||reading||!running)return;
    if(owner!=account)setState((){owner=account;queue.clear();jobs.clear();});
    if(!AuthService.isInitialized||!AuthService.isAdmin)return;
    reading=true;
    final user=account;
    try{
      final list=await ShamTVBackgroundImportService.jobs();
      if(!mounted||!running||user!=account||!AuthService.isAdmin)return;
      for(final entry in list){
        if(entry['status']!='completed'||entry['vod_targets'] is! List)continue;
        final date=DateTime.tryParse(entry['completed_at']?.toString()??entry['updated_at']?.toString()??'');
        if(date==null||DateTime.now().difference(date)>const Duration(hours:12))continue;
        add(entry['content_type']?.toString()??'series',
          (entry['vod_targets'] as List).map((e)=>e.toString()).toList(),job:entry['id'].toString());
      }
    }catch(_){/* Retry on the next foreground check. */}
    finally{reading=false;}
  }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state){
    if(!mounted)return;
    setState(()=>running=state==AppLifecycleState.resumed);
    if(running)unawaited(_check());
  }
  @override
  void dispose(){
    if(VodPreparation.host==this)VodPreparation.host=null;
    timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
  @override
  Widget build(BuildContext context)=>Stack(fit:StackFit.expand,children:[
    widget.child,
    if(running&&queue.isNotEmpty&&owner==account)
      ExcludeFocus(child:Offstage(child:queue.first)),
  ]);
}
class VodPreparation extends StatefulWidget {
  static _VodAutoHostState? host;
  final String type;
  final List<String> ids;
  final List<Map<String,dynamic>>? loaded;
  static final resolving=<String,Future<VodPlaybackLink?>>{};
  final VoidCallback onDone;
  const VodPreparation({super.key,this.loaded,required this.type,required this.ids,required this.onDone});
  static void warm(String type,List<String> ids,{List<Map<String,dynamic>>? loaded})=>host?.add(type,ids,priority:true,loaded:loaded);
  static Future<void> show(BuildContext context,String type,List<String> ids) async {
    await host?._check();
  }
  @override
  State<VodPreparation> createState()=>_VodPreparationState();
}

class _VodPreparationState extends State<VodPreparation> {
  final cache=VodPlaybackCache();
  final rows=<Map<String,dynamic>>[];
  int done=0, local=0, shared=0, failed=0;

  final reasons=<String,int>{};
  String probeReason='تعذّر التحقق من الفيديو';
  void _fail(String reason) {
    failed++;
    reasons[reason]=(reasons[reason]??0)+1;
  }
  // Some HLS origins reject partial GETs or return a redirect. Let the
  // native player load metadata without playing or saving an unverified URL.
  Future<bool> _nativeCheck(VodPlaybackLink link) async {
    if(!active)return false;
    final player=Player();
    try {
      await player.open(Media(link.url,httpHeaders:link.headers),play:false)
          .timeout(const Duration(seconds:7));
      for(int i=0;i<24 && active;i++){
        if(player.state.duration>Duration.zero) return true;
        await Future<void>.delayed(const Duration(milliseconds:200));
      }
      return false;
    }catch(_){return false;}
    finally{try{await player.dispose();}catch(_){}}
  }

  String? page;
  Completer<Map<String,dynamic>>? pending;
  late final String account;
  String get user=>AuthService.isInitialized ? (AuthService.client.auth.currentUser?.id??'guest') : 'offline';
  bool get active=>mounted && user==account && VodPreparation.host?.running==true;
  @override
  void initState(){
    super.initState();
    account=user;
    WidgetsBinding.instance.addPostFrameCallback((_){if(mounted)unawaited(_run());});
  }
  @override
  void dispose(){
    _finish({'failed':true});
    super.dispose();
  }
  void _finish(Map<String,dynamic> result){
    final c=pending;
    if(c!=null && !c.isCompleted)c.complete(result);
  }

  Future<void> _collect() async {
    if(widget.loaded!=null){
      for(final row in widget.loaded!){
        if(!VodPagePolicy.isPage(row['stream_url']?.toString()??''))continue;
        if(['cookie','drm_key','license_url'].any((k)=>(row[k]?.toString()??'').isNotEmpty))continue;
        rows.add({...row,'target':widget.ids.first});
      }
      return;
    }
    final db=AuthService.client;
    final ids=<String>{};
    if(widget.type=='series'){
      for(final series in widget.ids){
        if(!active)return;
        final seasons=await db.from('seasons').select('id').eq('series_id',series);
        for(final season in seasons){
          if(!active)return;
          for(int i=0;;i+=200){
            final episodes=await db.from('episodes').select('id').eq('season_id',season['id'])
              .order('episode_number').range(i,i+199);
            ids.addAll(episodes.map((e)=>e['id'].toString()));
            if(episodes.length<200)break;
          }
        }
      }
    } else { ids.addAll(widget.ids); }
    final column=widget.type=='movie'?'movie_id':'episode_id';
    final seen=<String>{};
    for(int i=0;i<ids.length;i+=20){
      if(!active)return;
      final batch=ids.skip(i).take(20).toList();
      for(int offset=0;;offset+=200){
        if(!active)return;
        final result=await db.from('playback_servers')
          .select('id,$column,stream_url,prepared_vod,cookie,drm_key,license_url')
          .eq('is_active',true).inFilter(column,batch).order('sort_order').order('id')
          .range(offset,offset+199);
        for(final row in await ContentPageImportService.expandMySeed(result)){
          final url=row['stream_url'].toString();
          if(!VodPagePolicy.isPage(url) || !seen.add(row['virtual_myseed']==true?row[column].toString()+url:row['id'].toString()))continue;
          if(['cookie','drm_key','license_url'].any((k)=>(row[k]?.toString()??'').isNotEmpty))continue;
          rows.add({...row,'target':row[column].toString()});
        }
        if(result.length<200) break;
      }
    }
  }

  Future<bool> _verify(VodPlaybackLink link) async {
    probeReason='رابط غير صالح للفحص';
    final uri=Uri.tryParse(link.url);
    if(uri==null || uri.scheme!='https'||uri.port!=443||uri.userInfo.isNotEmpty||
      !uri.host.contains('.')||InternetAddress.tryParse(uri.host)!=null||
      uri.host.endsWith('.local')||uri.host.endsWith('.internal')) return false;
    final client=HttpClient()..connectionTimeout=const Duration(seconds:5);
    try{
      final req=await client.getUrl(uri).timeout(const Duration(seconds:6));
      req.followRedirects=false;
      link.headers.forEach((k,v)=>req.headers.set(k,v));
      if(!uri.path.toLowerCase().endsWith('.m3u8')) req.headers.set('Range','bytes=0-4095');
      final response=await req.close().timeout(const Duration(seconds:7));
      if(response.statusCode!=200 && response.statusCode!=206){
        probeReason='ردّ السيرفر HTTP '+response.statusCode.toString();
        return false;
      }
      final data=<int>[];
      await for(final part in response.timeout(const Duration(seconds:5))){
        data.addAll(part.take(4096-data.length));
        if(data.length>=4096)break;
      }
      probeReason='تعذّر تأكيد صيغة الفيديو';
      return VodPlaybackCache.isMediaPrefix(link.url,data);
    }catch(_){probeReason='تعذّر الاتصال بسيرفر الفيديو';return false;}finally{client.close(force:true);}
  }

  Future<void> _prepare(Map<String,dynamic> row) async {
    final source=row['stream_url'].toString();
    final content=(widget.type=='movie'?'movie:':'episode:')+row['target'].toString();
    final key=VodPlaybackCache.key(account,content,source);
    if(cache.sharedLink(row['prepared_vod'],source)!=null){shared++;return;}
    if(await cache.read(key)!=null){local++;return;}
    if(!active)return;
    final c=Completer<Map<String,dynamic>>();
    pending=c;
    final request=c.future.then<VodPlaybackLink?>((result){
      final url=VodPagePolicy.choose([result['url']]);
      final headers=Map<String,String>.from(result['headers'] as Map? ?? {});
      if(url.isEmpty||!VodPlaybackCache.canStoreHeaders(headers))return null;
      return VodPlaybackLink(url,headers);
    });
    VodPreparation.resolving[key]=request;
    try{
    setState(()=>page=source);
    final result=await c.future.timeout(const Duration(seconds:22),onTimeout:()=>{'reason':'انتهت مهلة التجهيز'});
    if(!c.isCompleted)c.complete({});
    pending=null;
    if(!active)return;
    setState(()=>page=null);
    await WidgetsBinding.instance.endOfFrame;
    if(!active)return;
    final url=VodPagePolicy.choose([result['url']]);
    final now=DateTime.now().millisecondsSinceEpoch~/1000;
    final expires=VodPlaybackCache.expiresAt(url,now);
    if(url.isEmpty){_fail(result['reason']?.toString()??'لم يظهر رابط فيديو');return;}
    if(expires==null){_fail('رابط منتهي أو غير قابل للحفظ');return;}
    final plain=VodPlaybackLink(url,{});
    if(row['id']!=null && AuthService.isAdmin && VodPlaybackCache.shareable(url) && await _verify(plain) && active){
      try{
        final saved=await AuthService.client.from('playback_servers')
          .update({'prepared_vod':{'source':source,'url':url,'expires':expires}})
          .eq('id',row['id']).eq('stream_url',source).eq('is_active',true).select('id');
        if(saved.isNotEmpty){await cache.remember(key,plain,now);shared++;return;}
      }catch(_){ /* A local copy is still usable. */ }
    }
    final headers=Map<String,String>.from(result['headers'] as Map? ?? {});
    final link=VodPlaybackLink(url,headers);
    if(!active)return;
    if(!VodPlaybackCache.canStoreHeaders(headers)){_fail('يتطلب بيانات جلسة خاصة');return;}
    if(!await _verify(link)){
      if(probeReason=='رابط غير صالح للفحص'||probeReason.startsWith('ردّ السيرفر HTTP ')|| !await _nativeCheck(link)){
        _fail(probeReason);return;
      }
    }
    if(!active)return;
    await cache.remember(key,link,now);
    if(await cache.read(key)!=null){local++;}else{_fail('تعذّر حفظ الرابط على الجهاز');}
    }finally{
      if(!c.isCompleted)c.complete({});
      if(identical(VodPreparation.resolving[key],request))VodPreparation.resolving.remove(key);
    }
  }

  Future<void> _run() async {
    try{
      await _collect();
      if(!active)return;
      setState((){});
      for(final row in rows){
        if(!active)return;
        try{await _prepare(row);}catch(_){_fail('تعذّرت معالجة السيرفر');}
        if(!active)return;
        setState((){page=null;done++;});
        await Future<void>.delayed(const Duration(milliseconds:350));
      }
    }catch(_){_fail('تعذّر قراءة قائمة السيرفرات');}
    finally{
      if(mounted){
        debugPrint('VodPreparation: shared=$shared local=$local failed=$failed $reasons');
        widget.onDone();
      }
    }
  }
  @override
  Widget build(BuildContext context){
    final source=page;
    final target=pending;
    if(source==null)return const SizedBox.shrink();
    return ShamTVServerResolverPage(key:ValueKey('$done-$source'),url:source,
      title:'تجهيز السيرفر',onPrepared:(result){
        if(mounted && page==source && pending==target)_finish(result);
      });
  }
}
