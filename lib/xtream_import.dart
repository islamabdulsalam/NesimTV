import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'admin_auth_service.dart' show AuthService;

typedef RowData = Map<String,dynamic>;

class XtreamImport extends StatefulWidget {
  static bool acceptsServer(Uri base) =>
      (base.scheme=='https'||base.scheme=='http')&&base.userInfo.isEmpty&&!base.hasQuery&&!base.hasFragment&&
      RegExp(r'^(?:([a-z0-9-]+\.)+[a-z]{2,}|(?:[0-9]{1,3}\.){3}[0-9]{1,3})$',caseSensitive:false).hasMatch(base.host);
  const XtreamImport({super.key});
  @override
  State<XtreamImport> createState()=>_XtreamState();
}

class _XtreamState extends State<XtreamImport>{
  final db=AuthService.client;
  List<RowData> accounts=[];
  bool busy=false,stop=false;
  String status='';
  void report(String s){if(mounted)setState(()=>status=s);}
  @override
  void initState(){super.initState();guard(load);}
  Future<void> load()async{
    final rows=await db.from('sham_xtream_accounts').select('id,name,active,base_url').order('created_at');
    if(mounted)setState(()=>accounts=rows);
  }
  Future<void> guard(Future<void> Function() fn)async{
    if(busy)return;
    setState((){busy=true;stop=false;status='جارٍ الاتصال';});
    try{await fn();if(status=='جارٍ الاتصال')report('');}
    catch(_){report('تعذرت العملية. تحقق من الاشتراك والاتصال وصلاحيات الإدارة. يمكنك إعادة المحاولة.');}
    finally{if(mounted)setState(()=>busy=false);}
  }
  Future<dynamic> api(RowData a,String action,[Map<String,String> args=const {}])async{
    final base=Uri.parse(a['base_url']);
    if(!XtreamImport.acceptsServer(base))throw const FormatException();
    final u=base.replace(path:base.path.replaceFirst(RegExp(r'/+$'),'')+'/player_api.php',queryParameters:{
      'username':a['login'],'password':a['passcode'],if(action.isNotEmpty)'action':action,...args});
    final client=http.Client();
    try{
      final req=http.Request('GET',u)..followRedirects=false;
      final res=await client.send(req).timeout(const Duration(seconds:25));
      if(res.statusCode!=200)throw const FormatException();
      return jsonDecode(await res.stream.bytesToString().timeout(const Duration(seconds:60)));
    }finally{client.close();}
  }
  Future<void> verify(RowData a)async{
    final info=(await api(a,''))['user_info'];
    if(info['auth'].toString()!='1'||info['status'].toString().toLowerCase()!='active')throw const FormatException();
    final expiry=int.tryParse(info['exp_date'].toString());
    report('الاشتراك فعّال'+(expiry==null||expiry==0?'':' حتى '+DateTime.fromMillisecondsSinceEpoch(expiry*1000).toLocal().toString().split(' ').first));
  }
  Future<void> edit([RowData? source])async{
    final a=source==null?<String,dynamic>{}:await db.from('sham_xtream_accounts').select().eq('id',source['id']).single();
    if(!mounted)return;
    final values=<String,dynamic>{};
    const fields={'name':'اسم المصدر','base_url':'الخادم http:// أو https:// مع المنفذ','login':'اسم المستخدم','passcode':'كلمة المرور'};
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
      title:const Text('حساب Xtream'),content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
        for(final f in fields.entries)TextFormField(initialValue:f.key=='passcode'?'':a[f.key],obscureText:f.key=='passcode',
          autocorrect:false,enableSuggestions:false,decoration:InputDecoration(labelText:f.value,hintText:f.key=='passcode'&&source!=null?'اتركها فارغة للاحتفاظ بها':null),
          onChanged:(s){if(f.key!='passcode'||s.isNotEmpty)values[f.key]=f.key=='passcode'?s:s.trim();else values.remove(f.key);}),
      ])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('فحص وحفظ'))]));
    if(ok!=true)return;
    final record={...a,...values};
    if(fields.keys.any((k)=>(record[k]??'').toString().isEmpty))return report('أكمل جميع الحقول');
    if(source!=null && values['base_url']!=null && values['base_url']!=a['base_url']&&!values.containsKey('passcode'))return report('أدخل كلمة المرور مجدداً عند تغيير الخادم');
    if(Uri.tryParse(record['base_url'])?.scheme=='http'){
      if(!mounted)return;
      final accepted=await showDialog<bool>(context:context,builder:(c)=>AlertDialog(
        title:const Text('اتصال HTTP غير مشفّر'),
        content:const Text('اسم المستخدم وكلمة المرور وبيانات البث ستُنقل دون تشفير عند الفحص والجلب والتشغيل. استخدم HTTPS إذا كان متاحاً.'),
        actions:[TextButton(onPressed:()=>Navigator.pop(c,false),child:const Text('رجوع')),
          FilledButton(onPressed:()=>Navigator.pop(c,true),child:const Text('متابعة عبر HTTP'))]));
      if(accepted!=true)return;
    }
    await verify(record);
    if(source==null){await db.from('sham_xtream_accounts').insert(values);}
    else if(values.isNotEmpty){await db.from('sham_xtream_accounts').update(values).eq('id',a['id']);}
    await load();
  }
  Future<void> stateChange(RowData a,bool remove)async{
    if(remove&&await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
      title:Text('حذف ${a['name']}؟'),content:const Text('تُحذف بيانات الحساب وسيرفراته ويختفي محتواه المستقل. تبقى الباقات والسجلات الأصلية.'),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('حذف'))]))!=true)return;
    await db.rpc('sham_xtream_state',params:{'p_id':a['id'],'p_active':!remove&&a['active']!=true,'p_remove':remove});
    await load();
  }
  Future<RowData?> pick(String title,List<RowData> rows,String label)async{
    if(!mounted)return null;
    if(rows.isEmpty){report('لا توجد خيارات متاحة');return null;}
    return showDialog<RowData>(context:context,builder:(c)=>SimpleDialog(title:Text(title),children:[
      for(final r in rows)SimpleDialogOption(onPressed:()=>Navigator.pop(c,r),child:Text(r[label].toString()))
    ]));
  }
  Future<void> sync(RowData source,String kind)async{
    final a=await db.from('sham_xtream_accounts').select().eq('id',source['id']).single();
    await verify(a);
    final type=kind=='movie'?'vod':kind=='channel'?'live':'series';
    final cats=await api(a,'get_'+type+'_categories') as List;
    final cat=await pick('اختر القسم',<RowData>[{'category_name':'جميع الأقسام'},...cats.cast<RowData>()],'category_name');
    if(cat==null)return;
    final packages=await db.from('content_packages').select('id,name').eq('content_type',kind).order('sort_order');
    var pkg=await pick('الباقة المستهدفة',[...packages,{'name':'＋ إنشاء باقة'}],'name');
    if(pkg==null||!mounted)return;
    if(pkg['id']==null){
      String name='';
      if(await showDialog<bool>(context:context,builder:(c)=>AlertDialog(title:const Text('اسم الباقة'),content:TextField(onChanged:(s)=>name=s.trim()),
        actions:[FilledButton(onPressed:()=>Navigator.pop(c,name.isNotEmpty),child:const Text('إنشاء'))]))!=true)return;
      pkg=await db.from('content_packages').insert({'name':name,'content_type':kind}).select('id').single();
    }
    final packageId=pkg['id'];
    final list=await api(a,type=='series'?'get_series':'get_'+type+'_streams',
      {if(cat['category_id']!=null)'category_id':cat['category_id'].toString()}) as List;
    int done=0,failed=0,episodes=0;
    Future<String> save(String k,RowData item,{String? parent,int? season})async{
      final remote=(item['series_id']!=null&&k=='series'?item['series_id']:item['stream_id']??item['id']).toString();
      final image=(item['cover']??item['stream_icon']??'').toString();
      final poster=Uri.tryParse(image);
      final safe=poster!=null&&poster.scheme=='https'&&poster.userInfo.isEmpty&&!poster.hasQuery&&
        !image.contains(a['passcode'])&&!image.contains(a['login']);
      final value=await db.rpc('sham_import_item',params:{
        'a':a['id'],'pkg':packageId,'k':k,'remote':remote,'parent_id':parent,'sn':season,
        'en':int.tryParse(item['episode_num'].toString()),'cover':safe?image:null,
        'title_text':k=='episode'?'الحلقة ${item['episode_num']}':item['name'],
        'ext':k=='channel'?'ts':(item['container_extension']??'mp4').toString().toLowerCase()
      });
      return value.toString();
    }
    for(final item in list){
      if(stop||!mounted)break;
      try{
        final id=await save(kind,item);
        if(kind=='series'){
          final data=await api(a,'get_series_info',{'series_id':item['series_id'].toString()});
          final seasons=data['episodes'] as Map;
          for(final s in seasons.entries){
            if(stop||!mounted)break;
            for(final ep in s.value as List){
              if(stop||!mounted)break;
              try{await save('episode',ep,parent:id,season:int.tryParse(s.key.toString()));episodes++;}
              catch(_){failed++;}
              report('مسلسل ${done+1} من ${list.length} • الحلقات $episodes • تعذر $failed');
            }
          }
        }
      }catch(_){failed++;}
      done++;
      report('معالجة $done من ${list.length} • الحلقات $episodes • تعذر $failed');
    }
    report('${stop?"توقف":"انتهى"} • معالجة $done من ${list.length} • الحلقات $episodes • تعذر $failed');
  }
  @override
  Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('مصادر Xtream'),actions:[
    IconButton(onPressed:busy?null:()=>guard(()=>edit()),icon:const Icon(Icons.add))
  ]),body:ListView(padding:const EdgeInsets.all(16),children:[
    if(busy)const LinearProgressIndicator(),
    Text(status),if(busy)TextButton(onPressed:()=>stop=true,child:const Text('إيقاف الاستيراد')),
    if(accounts.isEmpty&&!busy)const Text('أضف حساباً عبر زر + ثم اختر نوع المحتوى والقسم والباقة.'),
    for(final a in accounts)Card(child:Column(children:[
      SwitchListTile(title:Text(a['name']),subtitle:Text(a['base_url']),value:a['active']==true,onChanged:busy?null:(_)=>guard(()=>stateChange(a,false))),
      Wrap(children:[
        if(a['active']==true)for(final k in const {'movie':'أفلام','series':'مسلسلات','channel':'قنوات'}.entries)
          TextButton(onPressed:busy?null:()=>guard(()=>sync(a,k.key)),child:Text('جلب وتحديث '+k.value)),
        TextButton(onPressed:busy?null:()=>guard(()=>edit(a)),child:const Text('تعديل وفحص')),
        IconButton(onPressed:busy?null:()=>guard(()=>stateChange(a,true)),icon:const Icon(Icons.delete_outline)),
      ])
    ]))
  ]));
}
