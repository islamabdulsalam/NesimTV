import 'dart:convert';
import 'package:flutter/material.dart';
import 'admin_auth_service.dart';
import 'stream_source_detector.dart';

class DirectPackageSettings {
  static const prefix = 'sham_direct_package_v1_';
  static Map<String,List<String>> _last = {};
  static String? publicUrl(String raw) {
    final u=Uri.tryParse(raw.trim());
    if(u==null||u.scheme!='https'||u.host.isEmpty||u.userInfo.isNotEmpty||u.port!=443||
       !u.host.contains('.')||RegExp(r'^[\d.]+$').hasMatch(u.host)||
       u.host.endsWith('.local')||u.host.endsWith('.localhost')||u.host.endsWith('.internal')||
       u.path.isEmpty||u.path=='/') return null;
    return u.removeFragment().toString();
  }
  static List<String> decode(dynamic value) {
    if(value is String){try{value=jsonDecode(value);}catch(_){return [];}}
    if(value is! Map||value['urls'] is! List)return [];
    return (value['urls'] as List).whereType<String>().map(publicUrl).whereType<String>().toSet().toList();
  }
  static Future<Map<String,List<String>>> load({bool strict=false}) async {
    try {
      final rows=await AuthService.client.from('app_settings').select('setting_key,setting_value')
        .like('setting_key',prefix+'%').timeout(const Duration(seconds:6));
      _last={for(final r in rows) r['setting_key'].toString().substring(prefix.length):decode(r['setting_value'])};
    }catch(_){if(strict)rethrow;}
    return Map.of(_last);
  }
  static Future<void> save(String id,List<String> urls)async {
    if(!AuthService.isAdmin)throw StateError('للإدارة فقط');
    final values=decode({'urls':urls});
    await AuthService.client.from('app_settings').upsert(
      {'setting_key':prefix+id,'setting_value':{'urls':values}},onConflict:'setting_key');
    _last[id]=values;
  }
  static Future<void> edit(BuildContext context,String id,String name)async {
    Map<String,List<String>> all;
    try{all=await load(strict:true);}catch(_){
      if(context.mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذّر قراءة إعدادات الباقة')));
      return;
    }
    if(!context.mounted)return;
    await showDialog<void>(context:context,builder:(_)=>_DirectSourcesEditor(id:id,name:name,initial:all[id]??[]));
  }
}
class _DirectSourcesEditor extends StatefulWidget {
  final String id,name;
  final List<String> initial;
  const _DirectSourcesEditor({required this.id,required this.name,required this.initial});
  @override
  State<_DirectSourcesEditor> createState()=>_DirectSourcesEditorState();
}
class _DirectSourcesEditorState extends State<_DirectSourcesEditor>{
  late final List<String> urls=List.of(widget.initial);
  final input=TextEditingController();
  String? error;
  bool saving=false;
  void add(){
    final u=DirectPackageSettings.publicUrl(input.text);
    if(u==null){setState(()=>error='أدخل رابط قسم عاماً يبدأ بـ HTTPS');return;}
    setState((){if(!urls.contains(u))urls.add(u);input.clear();error=null;});
  }
  Future<void> save()async{
    if(input.text.trim().isNotEmpty){add();if(error!=null)return;}
    setState(()=>saving=true);
    try{
      await DirectPackageSettings.save(widget.id,urls);
      if(mounted)Navigator.pop(context);
    }catch(_){if(mounted)setState((){saving=false;error='تعذّر حفظ الروابط. حاول مجدداً.';});}
  }
  @override
  void dispose(){input.dispose();super.dispose();}
  @override
  Widget build(BuildContext context)=>AlertDialog(
    title:Text('روابط الأقسام المباشرة — '+widget.name),
    content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
      for(final u in urls) ListTile(
        title:Text(u,textDirection:TextDirection.ltr,maxLines:3,overflow:TextOverflow.ellipsis),
        trailing:IconButton(onPressed:saving?null:()=>setState(()=>urls.remove(u)),icon:const Icon(Icons.delete_outline))),
      TextField(controller:input,enabled:!saving,textDirection:TextDirection.ltr,keyboardType:TextInputType.url,
        onSubmitted:(_)=>add(),decoration:InputDecoration(labelText:'رابط قسم HTTPS',
          suffixIcon:IconButton(onPressed:saving?null:add,icon:const Icon(Icons.add)))),
      const Text('يمكن إضافة عدة أقسام من مواقع مختلفة. المحتوى يظهر مباشرة دون استيراد. المواقع غير المدعومة قد تحتاج إعداداً إضافياً.'),
      if(error!=null) Text(error!,style:const TextStyle(color:Colors.redAccent)),
    ])),
    actions:[TextButton(onPressed:saving?null:()=>Navigator.pop(context),child:const Text('إلغاء')),
      FilledButton(onPressed:saving?null:save,child:Text(saving?'جار الحفظ...':'حفظ'))],
  );
}

class DirectCatalogueMerge {
  static String title(Map<String,dynamic> row,String type) {
    var t=(row['title']??'').toString().trim();
    if(type=='series') {
      t=t.replaceAll(RegExp(r'\s+(?:الحلقة|الموسم|episode|season|s\d+e\d+)\s*.*$',caseSensitive:false),'');
      if(RegExp(r'مدبلج|dubbed',caseSensitive:false).hasMatch(row['title'].toString())&&!t.contains('مدبلج'))t+=' مدبلج';
      if(RegExp(r'مترجم|subbed|subtitled',caseSensitive:false).hasMatch(row['title'].toString())&&!t.contains('مترجم'))t+=' مترجم';
    }
    return t.trim();
  }
  static String identity(Map<String,dynamic> row,String type){
    final original=(row['title']??'').toString().toLowerCase();
    final version=RegExp(r'مدبلج|dubbed').hasMatch(original)?'dub':
        RegExp(r'مترجم|subbed|subtitled').hasMatch(original)?'sub':'unknown';
    final savedYear=(row['release_year']??'').toString();
    final year=savedYear.isNotEmpty?savedYear:RegExp(r'\b(19\d{2}|20\d{2})\b').firstMatch(original)?[0]??'';
    var name=title(row,type).toLowerCase().replaceFirst(RegExp(r'^(?:فيلم|مسلسل|movie|series)\s+'),'')
      .replaceAll(RegExp(r'مدبلج|مترجم|dubbed|subbed|subtitled|مشاهدة|كامل|اون لاين|online|1080p|720p|480p',caseSensitive:false),' ')
      .replaceAll(RegExp(r'\b(19\d{2}|20\d{2})\b'),' ')
      .replaceAll(RegExp(r'[أإآ]'),'ا').replaceAll('ى','ي').replaceAll(RegExp(r'[\u064b-\u065f\u0640]'),'')
      .replaceAll(RegExp(r'[^a-z0-9\u00c0-\u02ff\u0600-\u06ff\u0400-\u052f\u3040-\u30ff\u4e00-\u9fff]+',unicode:true),' ').trim();
    if(name.isEmpty||(type=='movie'&&year.isEmpty))return 'url:'+ (row['page_url']??row['id']).toString();
    return type+'|'+name+'|'+year+'|'+version;
  }
  static void add(Map<String,Map<String,dynamic>> items,Map<String,dynamic> row,String type){
    final url=(row['page_url']??'').toString();
    final key=identity(row,type);
    final item=items.putIfAbsent(key,()=>{...row,'title':title(row,type),'_directPages':<String>[]});
    final pages=item['_directPages'] as List<String>;
    if(url.isNotEmpty&&!pages.contains(url)){
      // Keep all distinct movie pages. For episode cards keep a representative per host;
      // a supported series adapter expands it into the full episode listing on demand.
      if(type!='series'||row['media_type']!='episode'||!pages.any((p)=>Uri.tryParse(p)?.host==Uri.tryParse(url)?.host))pages.add(url);
    }
    if((item['poster_url']??'').toString().isEmpty)item['poster_url']=row['poster_url'];
  }
  /// Merge the declared options for one movie or one season/episode only.
  /// Stable selector fragments distinguish two options declared by one host.
  static void addServerChoices(List<Map<String,dynamic>> rows, Map<String,dynamic> details, String page){
    final seen=rows.map((r)=>(r['stream_url']??'').toString()).toSet();
    for(final raw in (details['stream_sources'] as List? ?? const []).whereType<Map>()){
      final url=(raw['url']??'').toString().trim();
      final uri=Uri.tryParse(url);
      if(uri==null||uri.scheme!='https'||uri.host.isEmpty||uri.userInfo.isNotEmpty||
          StreamSourceDetector.isNonPlaybackHost(uri)||!seen.add(url))continue;
      rows.add({'stream_url':url,'server_name':StreamSourceDetector.directCatalogueName(raw,rows.length),
        'sort_order':rows.length,'is_active':true,'catalogue_source':Uri.tryParse(page)?.host??'',
        if(raw['provider_host']!=null)'provider_host':raw['provider_host'],
        if(raw['quality']!=null)'quality':raw['quality'],
        if(raw['referer']!=null)'referer':raw['referer'],
        if(raw['headers'] is Map)'request_headers':raw['headers']});
    }
  }

}
