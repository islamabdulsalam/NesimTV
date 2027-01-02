import 'dart:async';
import 'package:flutter/material.dart';

import 'admin_auth_service.dart' show AuthService;
import 'catalogue_order.dart';
import 'direct_packages.dart';
import 'package_source_links.dart';

class PackageSourceLinkingHub extends StatefulWidget {
  const PackageSourceLinkingHub({super.key});
  @override
  State<PackageSourceLinkingHub> createState()=>_PackageSourceLinkingHubState();
}
class _PackageSourceLinkingHubState extends State<PackageSourceLinkingHub>{
  late final Future<List<Map<String,dynamic>>> data=_load();
  Future<List<Map<String,dynamic>>> _load()async{
    final rows=<Map<String,dynamic>>[];
    for(final type in ['movie','series']){
      for(final p in await loadOrderedPackages(type)){
        rows.add({...p,'type':type});
      }
    }
    return rows;
  }
  @override
  Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('ربط مصادر الباقات الموجودة')),
    body:FutureBuilder<List<Map<String,dynamic>>>(future:data,builder:(context,snapshot){
      if(snapshot.connectionState!=ConnectionState.done)return const Center(child:CircularProgressIndicator());
      if(snapshot.hasError)return const Center(child:Text('تعذّر تحميل الباقات'));
      final rows=snapshot.data??[];
      return ListView.builder(itemCount:rows.length,itemBuilder:(context,i){
        final row=rows[i];
        return ListTile(leading:Icon(row['type']=='movie'?Icons.movie_outlined:Icons.tv),
          title:Text(row['name'].toString()),trailing:const Icon(Icons.link),
          onTap:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>PackageSourceLinkingPage(
            id:row['id'].toString(),name:row['name'].toString(),type:row['type'].toString()))));
      });
    }));
}
class PackageSourceLinkingPage extends StatefulWidget{
  final String id,name,type;
  const PackageSourceLinkingPage({super.key,required this.id,required this.name,required this.type});
  @override
  State<PackageSourceLinkingPage> createState()=>_PackageSourceLinkingPageState();
}
class _PackageSourceLinkingPageState extends State<PackageSourceLinkingPage>{
  final input=TextEditingController();
  final configs=<Map<String,dynamic>>[];
  bool busy=false,loading=true,cancelled=false;
  String status='',edition='auto';
  String get hint{
    final e=DirectCatalogueMerge.edition({'title':widget.name});
    return e=='sub'||e=='dub'?e:'auto';
  }
  int count(Map config)=>config['matches'] is Map?(config['matches'] as Map).length:0;
  int extras(Map config)=>config['extra'] is List?(config['extra'] as List).length:0;
  String label(String? e)=>e=='dub'?'مدبلج':e=='sub'?'مترجم':'حسب العنوان';
  @override
  void initState(){super.initState();if(hint!='auto')edition=hint;unawaited(_load());}
  Future<void> _load()async{
    final rows=await PackageSourceLinks.instance.categories(widget.id);
    if(!mounted)return;
    setState((){configs.addAll(rows);loading=false;});
  }
  Future<bool> _persist()async{
    if(!AuthService.isAdmin)return false;
    try{
      await PackageSourceLinks.instance.save(widget.id,configs.map((r)=>Map<String,dynamic>.from(r)).toList());
      return true;
    }catch(_){if(mounted)setState(()=>status='تعذّر حفظ الروابط على الجهاز');return false;}
  }
  Future<void> _add()async{
    if(busy||!AuthService.isAdmin)return;
    final url=DirectPackageSettings.publicUrl(input.text);
    if(url==null){setState(()=>status='أدخل رابط القسم العام HTTPS');return;}
    if(configs.any((r)=>r['url']==url)){setState(()=>status='هذا القسم مضاف مسبقاً');return;}
    setState((){configs.add({'url':url,'edition':edition,'matches':<String,dynamic>{}});input.clear();status='تمت إضافة القسم. اضغط فحص وربط.';});
    await _persist();
  }
  Future<void> _remove(int index)async{
    if(busy||!AuthService.isAdmin)return;
    final old=configs[index];
    setState(()=>configs.removeAt(index));
    if(!await _persist()&&mounted)setState(()=>configs.insert(index,old));
  }
  Future<void> _run()async{
    if(busy||loading||!AuthService.isAdmin)return;
    if(input.text.trim().isNotEmpty)await _add();
    if(configs.isEmpty)return;
    setState((){busy=true;cancelled=false;status='جاري قراءة محتوى الباقة الموجود...';});
    bool active()=>mounted&&!cancelled&&AuthService.isAdmin;
    int completed=0,failed=0;
    try{
      final local=await PackageSourceLinks.packageItems(widget.id,widget.type);
      if(!active())return;
      for(var i=0;i<configs.length;i++){
        if(!active())break;
        final cfg=configs[i];
        setState(()=>status='القسم ${i+1} من ${configs.length} — جاري فحص العناوين');
        try{
          final result=await PackageSourceLinks.scan(cfg['url'].toString(),local,widget.type,hint,cfg['edition'].toString(),
            active:active,progress:(pages,cards){if(active())setState((){
              status='القسم ${i+1}/${configs.length} • صفحات: $pages • عناوين: $cards • المكتبة: ${local.length}';
            });});
          if(!active())break;
          final old=Map<String,dynamic>.from(cfg);
          // Empty or partial responses must not silently remove previous links.
          if(result.matches.isEmpty&&result.extra.isEmpty&&(count(cfg)>0||extras(cfg)>0)){failed++;continue;}
          cfg['matches']=result.matches;
          cfg['extra']=result.extra;
          cfg['pages']=result.pages;
          cfg['cards']=result.cards;
          cfg['scanned_at']=DateTime.now().toIso8601String();
          cfg['match_revision']=PackageSourceLinks.matchRevision;
          if(!await _persist()){configs[i]=old;failed++;}else{completed++;}
        }catch(_){if(active())failed++;}
      }
      final unique=<String>{for(final cfg in configs)if(cfg['matches'] is Map)...(cfg['matches'] as Map).keys.map((k)=>k.toString())};
      final cards=await PackageSourceLinks.instance.extraCards([{'id':widget.id}],widget.type);
      if(mounted)setState(()=>status='تم ربط ${unique.length} من ${local.length} عمل • عناوين إضافية: ${cards[widget.id]?.length??0} • أقسام مكتملة: $completed • تعذر: $failed${cancelled?' • توقف الفحص مع الاحتفاظ بالجاهز':''}');
    }catch(_){if(mounted)setState(()=>status='تعذر قراءة الباقة؛ لم تتغير المطابقات السابقة.');}
    finally{if(mounted)setState(()=>busy=false);}
  }
  @override
  void dispose(){cancelled=true;input.dispose();super.dispose();}
  @override
  Widget build(BuildContext context)=>Scaffold(
    appBar:AppBar(title:Text('ربط المصادر — ${widget.name}')),
    body:loading?const Center(child:CircularProgressIndicator()):ListView(padding:const EdgeInsets.all(16),children:[
      const Text('أضف أقساماً من المصادر المصرّح بها. تُطابق العناوين والمواسم داخل الباقة، وتظهر الأعمال الجديدة والحلقات الناقصة دون إعادة الاستيراد أو تخزين روابط الفيديو.'),
      const SizedBox(height:12),
      Text('نسخة الباقة: ${label(hint)}'),
      for(var i=0;i<configs.length;i++)Card(child:ListTile(
        title:Text(configs[i]['url'].toString(),textDirection:TextDirection.ltr,maxLines:3,overflow:TextOverflow.ellipsis),
        subtitle:Text('${label(configs[i]['edition']?.toString())} • مرتبط: ${count(configs[i])} • إضافي: ${extras(configs[i])}'),
        trailing:IconButton(onPressed:busy?null:()=>_remove(i),icon:const Icon(Icons.delete_outline)))),
      const SizedBox(height:10),
      TextField(controller:input,enabled:!busy,keyboardType:TextInputType.url,textDirection:TextDirection.ltr,
        decoration:const InputDecoration(labelText:'رابط قسم المصدر (HTTPS)')),
      DropdownButtonFormField<String>(value:edition,
        decoration:const InputDecoration(labelText:'نسخة القسم المضاف'),
        items:const [DropdownMenuItem(value:'auto',child:Text('حسب العنوان')),
          DropdownMenuItem(value:'sub',child:Text('مترجم')),DropdownMenuItem(value:'dub',child:Text('مدبلج'))],
        onChanged:busy?null:(v){if(v!=null)setState(()=>edition=v);}),
      const SizedBox(height:10),
      OutlinedButton.icon(onPressed:busy?null:_add,icon:const Icon(Icons.add),label:const Text('إضافة قسم')),
      const SizedBox(height:8),
      FilledButton.icon(onPressed:busy?null:_run,icon:const Icon(Icons.link),label:const Text('فحص وربط وتحديث الباقة')),
      if(busy)...[const SizedBox(height:10),const LinearProgressIndicator(),
        TextButton(onPressed:()=>setState(()=>cancelled=true),child:const Text('إيقاف والاحتفاظ بالجاهز'))],
      const SizedBox(height:12),Text(status),
      const SizedBox(height:12),
      const Text('هذه النسخة تحفظ فهرس العناوين والصفحات على جهاز التجربة فقط، وتحدّثه في الخلفية عند فتح الباقة. لا تغيّر سجلات Supabase.'),
    ]));
}
