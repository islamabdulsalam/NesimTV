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
  /// Presentation only: preserve the raw title, year, edition and identity.
  static String displayTitle(String raw){
    final original=raw.trim();
    final label=original.replaceFirst(
      RegExp(r'^(?:فيلم|فلم|مسلسل)(?:\s*[:：\-–—|]\s*|\s+)'), '').trim();
    return label.isEmpty?original:label;
  }
  static String title(Map<String,dynamic> row,String type) {
    var t=(row['title']??'').toString().trim();
    if(type=='series') {
      t=t.replaceAll(RegExp(r'\s+(?:الحلقة|الموسم|episode|season|s\d+e\d+)\s*.*$',caseSensitive:false),'');
      if(edition(row)=='dub'&&!t.contains('مدبلج'))t+=' مدبلج';
      if(edition(row)=='sub'&&!t.contains('مترجم'))t+=' مترجم';
    }
    return t.trim();
  }
  static String edition(Map row){
    final explicit=(row['edition']??'').toString().toLowerCase();
    if(explicit=='mixed')return 'mixed';
    final page=Uri.tryParse((row['page_url']??row['source_page_url']??'').toString());
    final text=[row['title']??'',row['category']??'',page?.pathSegments.join(' ')??'',explicit].join(' ').toLowerCase();
    final dub=explicit=='dub'||RegExp(r'مدبلج|dubbed|mdblj|(?:^|[- ])dub(?:$|[- ])').hasMatch(text);
    final sub=explicit=='sub'||RegExp(r'مترجم|subbed|subtitled|mtrjm|(?:^|[- ])sub(?:$|[- ])').hasMatch(text);
    return dub&&sub?'mixed':dub?'dub':sub?'sub':'unknown';
  }
  static String normalizedTitle(String raw,String type){
    var name=raw.trim().toLowerCase();
    for(var i=0;i<10;i++){name=name.replaceAll('٠١٢٣٤٥٦٧٨٩'[i],i.toString()).replaceAll('۰۱۲۳۴۵۶۷۸۹'[i],i.toString());}
    if(type=='series')name=name.replaceAll(RegExp(r'\s+(?:الحلقة|الموسم|episode|season|s\d+e\d+)\s*.*$',caseSensitive:false),'');
    name=name.replaceFirst(RegExp(r'^(?:فيلم|فلم|مسلسل|movie|film|series)(?:\s+|\s*[:：-]\s*)'),'')
      .replaceAll(RegExp(r'مدبلج(?:ة)?|مترجم(?:ة)?|dubbed|subbed|subtitled|مشاهدة|كامل|اون لاين|online|1080p|720p|480p',caseSensitive:false),' ')
      .replaceAll(RegExp(r'\b(19\d{2}|20\d{2})\b'),' ')
      .replaceAll(RegExp(r'[أإآ]'),'ا').replaceAll('ى','ي').replaceAll(RegExp(r'[\u064b-\u065f\u0640]'),'')
      .replaceAll(RegExp(r'[^a-z0-9\u00c0-\u02ff\u0600-\u06ff\u0400-\u052f\u3040-\u30ff\u4e00-\u9fff]+',unicode:true),' ').trim();
    // Exact aliases for the same work, without collapsing editions.
    if(type=='series'&&const {'في السابعة عشر','في السابعة عشرة','في السابع عشر','في 17','ما زلت في 17','مازلت في 17'}.contains(name))return 'في السابعة عشر';
    return name;
  }
  static String year(Map row){
    final saved=(row['release_year']??'').toString();
    if(RegExp(r'^(19|20)\d{2}$').hasMatch(saved))return saved;
    return RegExp(r'\b(19\d{2}|20\d{2})\b').firstMatch((row['title']??'').toString())?[0]??'';
  }
  static Set<String> names(Map row,String type){
    final values=<String>[(row['title']??'').toString()];
    for(final k in ['original_title','alternative_title','original_name']){
      if(row[k] is String)values.add(row[k] as String);
    }
    if(row['aliases'] is List)values.addAll((row['aliases'] as List).whereType<String>());
    return values.map((e)=>normalizedTitle(e,type)).where((v)=>v.isNotEmpty).toSet();
  }
  static String identity(Map<String,dynamic> row,String type){
    final name=normalizedTitle(title(row,type),type);
    final y=year(row);
    if(name.isEmpty||(type=='movie'&&y.isEmpty))return 'url:'+ (row['page_url']??row['id']).toString();
    return '$type|$name|$y|'+edition(row);
  }
  static void add(Map<String,Map<String,dynamic>> items,Map<String,dynamic> row,String type){
    final url=(row['page_url']??'').toString();
    final key=identity(row,type);
    Map<String,dynamic>? item=items[key];
    if(item==null){
      final n=names(row,type), y=year(row), v=edition(row);
      final compatible=items.values.where((old){
        final oldYear=year(old);
        if(v!=edition(old)||!names(old,type).any(n.contains))return false;
        if(y.isNotEmpty&&oldYear.isNotEmpty)return y==oldYear;
        return type=='series';
      }).toList();
      if(compatible.length==1)item=compatible.single;
    }
    item??=items.putIfAbsent(key,()=>{...row,'title':title(row,type),'_directPages':<String>[]});
    final pages=item['_directPages'] as List<String>;
    if(url.isNotEmpty&&!pages.contains(url)){
      if(type!='series'||row['media_type']!='episode'||!pages.any((p)=>Uri.tryParse(p)?.host==Uri.tryParse(url)?.host))pages.add(url);
    }
    final aliases=<String>{...names(item,type),...names(row,type)};
    item['aliases']=aliases.toList();
    if(year(item).isEmpty&&year(row).isNotEmpty)item['release_year']=year(row);
    if((item['poster_url']??'').toString().isEmpty)item['poster_url']=row['poster_url'];
  }

  static bool _akwam(String host)=>RegExp(r'(^|\.)akwam\.[a-z]{2,}$').hasMatch(host);
  static bool _myseed(String host)=>host=='myseed.sbs';
  static bool _direct(String name)=>name.contains('مباشر')||RegExp(r'\bdirect\b',caseSensitive:false).hasMatch(name);
  static String qualityLabel(Map row){
    final name=(row['server_name']??row['provider_name']??'').toString();
    if(name.toLowerCase()=='cdnplus')return 'متعددة الدقات';
    final raw=(row['quality']??'').toString().toLowerCase().trim();
    if(raw.isNotEmpty&&RegExp(r'^(?:multi|adaptive|auto|متعددة الدقات)$').hasMatch(raw))return 'متعددة الدقات';
    final values=RegExp(r'(?<!\d)(?:240|360|480|540|576|720|1080|1440|2160|4320)(?:p)?(?!\d)').allMatches(raw).map((m)=>m[0]!.replaceAll('p','')).toSet();
    if(values.length>1)return 'متعددة الدقات';
    if(values.length==1)return values.single+'p';
    if(const {'4k','8k','fhd','hd','sd','uhd'}.contains(raw))return raw.toUpperCase();
    return '';
  }
  static void orderServerChoices(List<Map<String,dynamic>> rows){
    bool akwam(Map r)=>_akwam((r['catalogue_source']??'').toString());
    bool myseed(Map r)=>_myseed((r['catalogue_source']??'').toString());
    final directMySeed=rows.where((r)=>myseed(r)&&_direct((r['server_name']??'').toString())).toList();
    final allMySeed=rows.where(myseed).toList();
    final firstMySeed=directMySeed.isNotEmpty?directMySeed.first:allMySeed.isNotEmpty?allMySeed.first:null;
    int priority(Map r){
      if((r['server_name']??'').toString().toLowerCase()=='cdnplus')return 0;
      if(akwam(r))return 1;
      if(identical(firstMySeed,r))return 2;
      return 3;
    }
    final indexed=rows.asMap().entries.toList()..sort((a,b){
      final p=priority(a.value).compareTo(priority(b.value));
      return p!=0?p:a.key.compareTo(b.key);
    });
    rows..clear()..addAll(indexed.map((e)=>e.value));
    const words=['الأول','الثاني','الثالث','الرابع','الخامس','السادس','السابع','الثامن','التاسع','العاشر'];
    for(var i=0;i<rows.length;i++){
      final row=rows[i];
      if(akwam(row)){row['server_name']='MP4';}
      else if(row['_unnamed']==true){row['server_name']=i<words.length?'السيرفر '+words[i]:'السيرفر '+(i+1).toString();}
      row['sort_order']=i;
    }
  }
  /// Merge declared playback choices and keep the source host only internally.
  static void addServerChoices(List<Map<String,dynamic>> rows, Map<String,dynamic> details, String page){
    final seen=rows.map((r)=>(r['stream_url']??'').toString()).toSet();
    for(final raw in (details['stream_sources'] as List? ?? const []).whereType<Map>()){
      final url=(raw['url']??'').toString().trim();
      final uri=Uri.tryParse(url);
      if(uri==null||uri.scheme!='https'||uri.host.isEmpty||uri.userInfo.isNotEmpty||
          StreamSourceDetector.isNonPlaybackHost(uri)||!seen.add(url))continue;
      final label=StreamSourceDetector.directCatalogueName(raw,rows.length);
      final unnamed=RegExp(r'^السيرفر (?:الأول|الثاني|الثالث|الرابع|الخامس|السادس|السابع|الثامن|التاسع|العاشر|\d+)$').hasMatch(label);
      rows.add({'stream_url':url,'server_name':label,'_unnamed':unnamed,
        'sort_order':rows.length,'is_active':true,'catalogue_source':Uri.tryParse(page)?.host??'',
        if(raw['quality']!=null)'quality':raw['quality'],
        if(raw['referer']!=null)'referer':raw['referer'],
        if(raw['user_agent']!=null)'user_agent':raw['user_agent'],
        if(raw['origin']!=null)'origin':raw['origin'],
        if(raw['headers'] is Map)'request_headers':raw['headers']});
    }
  }
}
