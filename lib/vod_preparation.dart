import 'package:media_kit/media_kit.dart' show Player, Media;
import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'admin_auth_service.dart';
import 'main.dart' show ShamTVServerResolverPage;
import 'vod_page_policy.dart';
import 'vod_playback_cache.dart';

class VodPreparation extends StatefulWidget {
  final String type;
  final List<String> ids;
  const VodPreparation({super.key,required this.type,required this.ids});
  static Future<void> show(BuildContext context,String type,List<String> ids) async {
    if(ids.isEmpty) return;
    await Navigator.push<void>(context, MaterialPageRoute(
      builder:(_)=>VodPreparation(type:type,ids:ids)));
  }
  @override
  State<VodPreparation> createState()=>_VodPreparationState();
}

class _VodPreparationState extends State<VodPreparation> with WidgetsBindingObserver {
  final cache=VodPlaybackCache();
  final rows=<Map<String,dynamic>>[];
  int done=0, local=0, shared=0, failed=0;
  bool finished=false;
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
  String? message;
  String? page;
  Completer<Map<String,dynamic>>? pending;
  late final String account;
  String get user=>AuthService.client.auth.currentUser?.id??'guest';
  bool get active=>mounted && user==account && ModalRoute.of(context)?.isCurrent==true;
  @override
  void initState(){
    super.initState();
    account=user;
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_)=>_run());
  }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state){
    if(state==AppLifecycleState.paused && mounted) {
      _finish({'failed':true});
      if(active) Navigator.pop(context);
    }
  }
  @override
  void dispose(){
    WidgetsBinding.instance.removeObserver(this);
    _finish({'failed':true});
    super.dispose();
  }
  void _finish(Map<String,dynamic> result){
    final c=pending;
    if(c!=null && !c.isCompleted)c.complete(result);
  }

  Future<void> _collect() async {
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
        for(final row in result){
          final url=row['stream_url'].toString();
          if(!VodPagePolicy.isPage(url) || !seen.add(row['id'].toString()))continue;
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
    setState(()=>page=source);
    final result=await c.future.timeout(const Duration(seconds:22),onTimeout:()=>{'reason':'انتهت مهلة التجهيز'});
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
    if(AuthService.isAdmin && VodPlaybackCache.shareable(url) && await _verify(plain) && active){
      try{
        final saved=await AuthService.client.from('playback_servers')
          .update({'prepared_vod':{'source':source,'url':url,'expires':expires}})
          .eq('id',row['id']).eq('stream_url',source).eq('is_active',true).select('id');
        if(saved.isNotEmpty){shared++;return;}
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
  }

  Future<void> _run() async {
    try{
      await _collect();
      if(!active)return;
      setState((){});
      if(rows.isEmpty)message='ما في سيرفرات شوف لايف أو ماي سيد قابلة للتجهيز';
      for(final row in rows){
        if(!active)return;
        try{await _prepare(row);}catch(_){_fail('تعذّرت معالجة السيرفر');}
        if(!active)return;
        setState((){page=null;done++;});
        if(done==6 && failed==done && rows.length>done && active){
          final resume=await showDialog<bool>(context:context,builder:(dialog)=>AlertDialog(
            title:const Text('توقّف الفحص مؤقتاً'),
            content:Text('ما تجهّز أي رابط بأول 6 محاولات.\n'+
              reasons.entries.map((e)=>e.key+' ('+e.value.toString()+')').join('\n')),
            actions:[
              TextButton(onPressed:()=>Navigator.pop(dialog,false),child:const Text('إيقاف')),
              FilledButton(onPressed:()=>Navigator.pop(dialog,true),child:const Text('متابعة الفحص')),
            ]));
          if(resume!=true){message='توقّف الفحص وتم الاحتفاظ بالجاهز';break;}
        }
        await Future<void>.delayed(const Duration(milliseconds:350));
      }
    }catch(_){message='تعذّر قراءة قائمة السيرفرات. تأكد من الاتصال وأعد المحاولة';}
    finally{if(mounted)setState((){finished=true;page=null;});}
  }
  @override
  Widget build(BuildContext context){
    final sourcePage=page;
    final target=pending;
    return Scaffold(
    appBar:AppBar(title:const Text('تجهيز السيرفرات')),
    body:Stack(children:[
      if(page!=null) Offstage(child:ShamTVServerResolverPage(
        key:ValueKey('$done-$page'),url:page!,title:'تجهيز السيرفر',onPrepared:(result){if(page==sourcePage && pending==target) _finish(result);})),
      Center(child:SingleChildScrollView(padding:const EdgeInsets.all(18),
        child:Column(mainAxisSize:MainAxisSize.min,children:[
          Text(message??(finished?'اكتمل الفحص':'جارٍ تجهيز روابط التشغيل')),
          const SizedBox(height:12),
          if(!finished)LinearProgressIndicator(value:rows.isEmpty?null:done/rows.length),
          Text('تم فحص $done من أصل ${rows.length}'),
          Text('جاهز للجميع $shared  •  على هالجهاز $local  •  بحاجة لجلب $failed'),
          for(final reason in reasons.entries)
            Text(reason.key+' ('+reason.value.toString()+')',textAlign:TextAlign.center),
          const SizedBox(height:12),
          FilledButton(onPressed:()=>Navigator.pop(context),
            child:Text(finished?'تم':'إيقاف والاحتفاظ بالجاهز')),
        ]))),
    ]));
  }
}
