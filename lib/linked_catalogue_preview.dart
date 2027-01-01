import 'dart:convert';
import 'dart:io';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'admin_auth_service.dart' show AuthService;
import 'direct_packages.dart';
import 'playback_diagnostics.dart';
import 'stream_source_detector.dart';

/// Local staged integration for explicitly supplied, licensed provider indexes.
/// Never imports content records or writes to the shared database.
class LinkedCataloguePreview {
  static const preferenceKey='shamtv_linked_catalogue_preview_v1';
  static final instance=LinkedCataloguePreview();
  final _cache=<String,({DateTime fetched,List<Map<String,dynamic>> rows})>{};
  final _pending=<String,Future<List<Map<String,dynamic>>>>{};
  Map<String,dynamic>? _links;
  static String str(dynamic v)=>v?.toString().trim()??'';
  static Uri? endpoint(dynamic value){
    final u=Uri.tryParse(str(value));
    if(u==null||u.scheme!='https'||u.host.isEmpty||u.port!=443||u.userInfo.isNotEmpty||
       u.hasFragment||u.hasQuery||!u.host.contains('.')||InternetAddress.tryParse(u.host)!=null||
       u.host.endsWith('.local')||u.host.endsWith('.internal'))return null;
    return u;
  }
  /// Strict matching: both sides must have the same year and edition.
  /// Reject ambiguous title collisions within either catalogue.
  static Map<String,List<Map<String,dynamic>>> match(
      List<Map<String,dynamic>> local,List<Map<String,dynamic>> external){
    final index=<String,Set<int>>{}, localIndex=<String,Set<int>>{};
    Iterable<String> keys(Map<String,dynamic> row)sync*{
      final type=str(row['type']);
      final year=DirectCatalogueMerge.year(row);
      if(!const {'movie','series'}.contains(type)||year.isEmpty)return;
      final edition=DirectCatalogueMerge.edition(row);
      if(edition=='mixed')return;
      for(final name in DirectCatalogueMerge.names(row,type)){
        yield '$type|$year|$edition|$name';
      }
    }
    for(var i=0;i<external.length;i++){
      if(endpoint(external[i]['playback_endpoint'])==null||str(external[i]['provider_id']).isEmpty)continue;
      for(final k in keys(external[i])){(index[k]??=<int>{}).add(i);}
    }
    for(var i=0;i<local.length;i++){
      for(final k in keys(local[i])){(localIndex[k]??=<int>{}).add(i);}
    }
    final result=<String,List<Map<String,dynamic>>>{};
    for(var i=0;i<local.length;i++){
      final row=local[i];
      final id=str(row['id']), type=str(row['type']);
      if(id.isEmpty)continue;
      final ks=keys(row).toList();
      if(ks.any((k)=>(localIndex[k]?.length??0)>1))continue;
      final hits=<int>{for(final k in ks)...(index[k]??const <int>{})};
      final bySource=<String,List<Map<String,dynamic>>>{};
      for(final indexId in hits){
        final e=external[indexId];
        final src=str(e['provider_id']);
        (bySource[src]??=[]).add({'provider_id':src,'playback_endpoint':str(e['playback_endpoint'])});
      }
      final unique=bySource.values.where((v)=>v.length==1).map((v)=>v.single).toList();
      if(unique.isNotEmpty)result['$type:$id']=unique;
    }
    return result;
  }
  Future<Map<String,dynamic>> links()async{
    if(_links!=null)return _links!;
    final prefs=await SharedPreferences.getInstance();
    try{_links=Map<String,dynamic>.from(jsonDecode(prefs.getString(preferenceKey)??'{}') as Map);}
    catch(_){_links={};}
    return _links!;
  }
  Future<void> save(Map<String,List<Map<String,dynamic>>> matches,Set<String> providers)async{
    final stored=await links();
    final next=<String,dynamic>{};
    for(final item in stored.entries){
      final retained=(item.value as List).whereType<Map>().where((r)=>!providers.contains(str(r['provider_id']))).toList();
      if(retained.isNotEmpty)next[item.key]=retained;
    }
    for(final item in matches.entries){
      next[item.key]=[...(next[item.key] as List? ??const []),...item.value];
    }
    final prefs=await SharedPreferences.getInstance();
    if(!await prefs.setString(preferenceKey,jsonEncode(next)))throw StateError('save failed');
    _links=next;
    _cache.clear();
  }
  Future<void> clear()async{
    final prefs=await SharedPreferences.getInstance();
    await prefs.remove(preferenceKey);
    _links={};_cache.clear();
  }
  static List<Map<String,dynamic>> validRows(Iterable<Map<String,dynamic>> rows,DateTime now)=>
      rows.where((r){
        final until=DateTime.tryParse(str(r['_linkedExpires']));
        return r['_linkedExpires']==null||(until!=null&&until.isAfter(now.add(const Duration(seconds:10))));
      }).map((r)=>Map<String,dynamic>.from(r)).toList();
  /// The endpoint returns JSON, not HTML or media. No redirects or credentials.
  Future<List<Map<String,dynamic>>> _fetch(Uri url,String provider)async{
    final client=HttpClient()..connectionTimeout=const Duration(seconds:5);
    try{
      final request=await client.getUrl(url).timeout(const Duration(seconds:6));
      request.followRedirects=false;
      request.headers.set('Accept','application/json');
      final response=await request.close().timeout(const Duration(seconds:7));
      if(response.statusCode!=200||response.headers.contentType?.mimeType!='application/json')throw StateError('metadata unavailable');
      final bytes=<int>[];
      await for(final chunk in response.timeout(const Duration(seconds:5))){
        bytes.addAll(chunk);
        if(bytes.length>512*1024)throw StateError('response too large');
      }
      final raw=jsonDecode(utf8.decode(bytes)) as Map;
      final now=DateTime.now();
      final rows=<Map<String,dynamic>>[];
      for(final source in (raw['servers'] as List? ?? const []).whereType<Map>().take(32)){
        final link=str(source['url']);
        final parsed=Uri.tryParse(link);
        if(parsed==null||parsed.scheme!='https'||parsed.userInfo.isNotEmpty||parsed.host.isEmpty||
           InternetAddress.tryParse(parsed.host)!=null||!StreamSourceDetector.isDirectMediaUrl(link))continue;
        final expiry=DateTime.tryParse(str(source['expires_at']));
        if(expiry==null||!expiry.isAfter(now.add(const Duration(seconds:10))))continue;
        rows.add({'stream_url':link,'server_name':str(source['name']),'quality':str(source['quality']),
          'catalogue_source':provider,'_linkedExpires':expiry.toIso8601String(),
          '_unnamed':str(source['name']).isEmpty,'is_active':true,
          'request_headers':PlaybackDiagnostics.publicHeaders(Map<String,dynamic>.from(source))});
      }
      if(rows.isEmpty)throw StateError('no valid options');
      return rows;
    }finally{client.close(force:true);}
  }
  Future<List<Map<String,dynamic>>> _source(Map row,int? season,int? episode)async{
    final base=endpoint(row['playback_endpoint']);
    if(base==null)return [];
    final url=season==null?base:base.replace(queryParameters:{'season':season.toString(),'episode':episode.toString()});
    final provider=str(row['provider_id']), key='$provider|$url';
    final old=_cache[key];
    if(old!=null&&DateTime.now().difference(old.fetched)<const Duration(seconds:90)){
      final valid=validRows(old.rows,DateTime.now());
      if(valid.length==old.rows.length&&valid.isNotEmpty)return valid;
    }
    final existing=_pending[key];
    if(existing!=null)return existing;
    final future=()async{
      try{
        final rows=await _fetch(url,provider);
        if(_cache.length>=128)_cache.remove(_cache.keys.first);
        _cache[key]=(fetched:DateTime.now(),rows:rows);
        return validRows(rows,DateTime.now());
      }catch(_){return validRows(old?.rows??const [],DateTime.now());}
    }();
    _pending[key]=future;
    try{return await future;}finally{if(identical(_pending[key],future))_pending.remove(key);}
  }
  Future<List<Map<String,dynamic>>> rows(String type,Iterable<String> ids,{int? season,int? episode})async{
    if(type=='series'&&(season==null||episode==null||season<1||episode<1))return [];
    final all=await links();
    final choices=<String,Map>{};
    for(final id in ids){
      for(final row in (all['$type:$id'] as List? ?? const []).whereType<Map>()){
        choices[str(row['provider_id'])+'|'+str(row['playback_endpoint'])]=row;
      }
    }
    // A merge group can contain several copies of the work. Never guess from
    // conflicting endpoints belonging to the same provider.
    final counts=<String,int>{};
    for(final row in choices.values){final p=str(row['provider_id']);counts[p]=(counts[p]??0)+1;}
    final targets=choices.values.where((r)=>counts[str(r['provider_id'])]==1).toList();
    final result=<Map<String,dynamic>>[];
    for(var i=0;i<targets.length;i+=3){
      final groups=await Future.wait(targets.skip(i).take(3).map((r)=>_source(r,season,episode)));
      for(final group in groups){result.addAll(group);}
    }
    return result;
  }
  static List<Map<String,dynamic>> combine(List<Map<String,dynamic>> saved,List<Map<String,dynamic>> added,{DateTime? now}){
    final active=validRows(added,now??DateTime.now());
    final newProviders=active.map((r)=>str(r['catalogue_source'])).where((s)=>s.isNotEmpty).toSet();
    final seen=<String>{};
    final result=<Map<String,dynamic>>[];
    for(final raw in [...active,...saved]){
      if(!active.contains(raw)&&newProviders.contains(providerOf(raw)))continue;
      final url=str(raw['stream_url']);
      if(url.isEmpty||raw['is_active']==false||!seen.add(url))continue;
      final row=Map<String,dynamic>.from(raw);
      row['catalogue_source']=providerOf(raw);
      final label=str(row['server_name']);
      if(label.isEmpty||RegExp(r'^s\d+$',caseSensitive:false).hasMatch(label))row['_unnamed']=true;
      result.add(row);
    }
    DirectCatalogueMerge.orderServerChoices(result);
    return result;
  }
  static String providerOf(Map row){
    final explicit=str(row['catalogue_source']);
    if(explicit.isNotEmpty)return explicit;
    return Uri.tryParse(str(row['source_page_url']))?.host??'';
  }
}

class LinkedCataloguePreviewPage extends StatefulWidget {
  const LinkedCataloguePreviewPage({super.key});
  @override
  State<LinkedCataloguePreviewPage> createState()=>_LinkedCataloguePreviewPageState();
}
class _LinkedCataloguePreviewPageState extends State<LinkedCataloguePreviewPage>{
  bool busy=false;
  String status='لم يتم تحميل فهرس';
  @override
  void initState(){super.initState();unawaited(_count());}
  Future<void> _count()async{
    final links=await LinkedCataloguePreview.instance.links();
    if(mounted)setState(()=>status='مرتبط على هذا الجهاز: ${links.length} عمل');
  }
  Future<void> _import()async{
    if(busy||!AuthService.isAdmin)return;
    setState(()=>busy=true);
    try{
      final file=await FilePicker.platform.pickFiles(type:FileType.custom,allowedExtensions:['json'],withData:true);
      if(file==null)return;
      final bytes=file.files.single.bytes;
      if(bytes==null||bytes.length>16*1024*1024)throw const FormatException('invalid file size');
      final json=jsonDecode(utf8.decode(bytes)) as Map;
      final external=(json['items'] as List).whereType<Map>().map((r)=>Map<String,dynamic>.from(r)).toList();
      if(external.isEmpty||external.any((r)=>LinkedCataloguePreview.endpoint(r['playback_endpoint'])==null||
        LinkedCataloguePreview.str(r['provider_id']).isEmpty))throw const FormatException('invalid index');
      final providers=external.map((r)=>LinkedCataloguePreview.str(r['provider_id'])).toSet();
      final local=<Map<String,dynamic>>[];
      for(final type in ['movie','series']){
        for(var offset=0;;offset+=500){
          if(!mounted||!AuthService.isAdmin)return;
          final result=await AuthService.client.from(type=='movie'?'movies':'series')
            .select('id,title,release_year,source_page_url').order('id').range(offset,offset+499);
          local.addAll(result.map((r)=><String,dynamic>{...r,'type':type}));
          if(mounted)setState(()=>status='جارٍ قراءة العناوين الموجودة: ${local.length}');
          if(result.length<500)break;
        }
      }
      final matches=LinkedCataloguePreview.match(local,external);
      if(!mounted||!AuthService.isAdmin)return;
      final confirmed=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
        title:const Text('نتيجة المطابقة'),
        content:Text('المكتبة: ${local.length}\nالفهرس: ${external.length}\nمطابق بشكل مؤكد: ${matches.length}\nالحالات غير المؤكدة لن تُربط. لن تُعدّل قاعدة البيانات.'),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
          FilledButton(onPressed:matches.isEmpty?null:()=>Navigator.pop(ctx,true),child:const Text('حفظ المطابقة على الجهاز'))]));
      if(confirmed==true&&mounted&&AuthService.isAdmin)await LinkedCataloguePreview.instance.save(matches,providers);
      await _count();
    }catch(_){if(mounted)setState(()=>status='تعذرت قراءة الفهرس أو المكتبة. لم تُحفظ تغييرات.');}
    finally{if(mounted)setState(()=>busy=false);}
  }
  @override
  Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('ربط سيرفرات المحتوى — تجريبي')),
    body:SingleChildScrollView(padding:const EdgeInsets.all(20),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      const Text('اربط فهرساً مرخّصاً بالمكتبة الحالية دون إعادة استيراد. المطابقة بالاسم والسنة والنسخة، وتُحفظ على هذا الجهاز فقط.'),
      const SizedBox(height:16),
      FilledButton.icon(onPressed:busy?null:_import,icon:const Icon(Icons.file_open),label:const Text('اختيار فهرس JSON والمطابقة')),
      const SizedBox(height:14),if(busy)const LinearProgressIndicator(),Text(status),
      TextButton(onPressed:busy?null:()async{await LinkedCataloguePreview.instance.clear();await _count();},child:const Text('إزالة روابط التجربة من الجهاز')),
    ])));
}
