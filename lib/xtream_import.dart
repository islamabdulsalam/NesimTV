import 'series_metadata_repair.dart';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'admin_auth_service.dart' show AuthService;
import 'xtream_catalog.dart';
import 'xtream_playback_headers.dart';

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
  List<RowData> jobs=[];
  bool busy=false,stop=false;
  String status='';
  void report(String s){if(mounted)setState(()=>status=s);}
  String failureReason(Object error) {
    if (error is PostgrestException) {
      final code=error.code??'';
      if(code=='42501')return 'صلاحية قاعدة البيانات غير كافية (42501)';
      if(code=='23505')return 'تعارض مع سجل موجود (23505)';
      if(code=='23503')return 'مرجع المحتوى غير موجود (23503)';
      if(RegExp(r'^[A-Za-z0-9]{3,12}$').hasMatch(code))return 'خطأ قاعدة البيانات ($code)';
    }
    if(error is FormatException)return 'استجابة المصدر غير صالحة';
    if(error is http.ClientException)return 'تعذر الاتصال بالمصدر';
    return 'تعذر إتمام العملية';
  }
  @override
  void initState(){super.initState();guard(load);}
  Future<void> load()async{
    final rows=await db.from('sham_xtream_accounts').select('id,name,active,base_url').order('created_at');
    final scheduled=await db.from('sham_xtream_sync_jobs').select(
      'account,kind,remote_category,interval_hours,enabled,next_run_at,last_finished_at,status,created_count,linked_count,saved_count,unchanged_count,failed_count,review_count');
    if(mounted)setState((){accounts=rows;jobs=scheduled;});
  }
  Future<void> guard(Future<void> Function() fn)async{
    if(busy)return;
    setState((){busy=true;stop=false;status='جارٍ الاتصال';});
    try{await fn();if(status=='جارٍ الاتصال')report('');}
    catch(error){report('${failureReason(error)}. تحقق من الاشتراك والاتصال وصلاحيات الإدارة. يمكنك إعادة المحاولة.');}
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
  Future<RowData> verify(RowData a)async{
    final info=(await api(a,''))['user_info'];
    if(info['auth'].toString()!='1'||info['status'].toString().toLowerCase()!='active')throw const FormatException();
    final expiry=int.tryParse(info['exp_date'].toString());
    report('الاشتراك فعّال'+(expiry==null||expiry==0?'':' حتى '+DateTime.fromMillisecondsSinceEpoch(expiry*1000).toLocal().toString().split(' ').first));
    return Map<String,dynamic>.from(info as Map);
  }
  Future<void> edit([RowData? source])async{
    final a=source==null?<String,dynamic>{}:await db.from('sham_xtream_accounts').select().eq('id',source['id']).single();
    if(!mounted)return;
    final values=<String,dynamic>{};
    const fields={'name':'اسم المصدر','base_url':'الخادم http:// أو https:// مع المنفذ','login':'اسم المستخدم','passcode':'كلمة المرور'};
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
      title:const Text('حساب Xtream'),content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
        TextFormField(initialValue:a['server_prefix']?.toString()??'',
          autocorrect:false,enableSuggestions:false,maxLength:5,
          textCapitalization:TextCapitalization.characters,
          decoration:const InputDecoration(labelText:'رمز السيرفر (اختياري)',hintText:'EO أو EO2'),
          onChanged:(value){final v=value.trim().toUpperCase();values['server_prefix']=v.isEmpty?null:v;}),

        for(final f in fields.entries)TextFormField(initialValue:f.key=='passcode'?'':a[f.key],obscureText:f.key=='passcode',
          autocorrect:false,enableSuggestions:false,decoration:InputDecoration(labelText:f.value,hintText:f.key=='passcode'&&source!=null?'اتركها فارغة للاحتفاظ بها':null),
          onChanged:(s){if(f.key!='passcode'||s.isNotEmpty)values[f.key]=f.key=='passcode'?s:s.trim();else values.remove(f.key);}),
        OutlinedButton.icon(
          icon:const Icon(Icons.tune),
          label:const Text('إضافة معلومات الإكستريم'),
          onPressed:() async {
            final existing=values['channel_playback_headers']??a['channel_playback_headers'];
            final headers=await editXtreamPlaybackHeaders(ctx,
              existing:existing is Map?Map<String,dynamic>.from(existing):null,
              initialScheme:Uri.tryParse((values['base_url']??a['base_url']??'').toString())?.scheme??'https');
            if(headers!=null)values['channel_playback_headers']=headers;
          }),
      ])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('فحص وحفظ'))]));
    if(ok!=true)return;
    final record={...a,...values};
    if(fields.keys.any((k)=>(record[k]??'').toString().isEmpty))return report('أكمل جميع الحقول');
    if(record['server_prefix']!=null&&(!RegExp(r'^[A-Z][A-Z0-9]{0,4}$').hasMatch(record['server_prefix'].toString())||const ['S','EX','SD','HD','FHD','UHD'].contains(record['server_prefix'])))return report('الرمز: من حرف إلى 5 أحرف أو أرقام، يبدأ بحرف إنجليزي وغير محجوز');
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
  Future<void> editPlaybackHeaders(RowData source) async {
    final a=await db.from('sham_xtream_accounts')
      .select('id,base_url,channel_playback_headers').eq('id',source['id']).single();
    if(!mounted)return;
    final stored=a['channel_playback_headers'];
    final headers=await editXtreamPlaybackHeaders(context,
      existing:stored is Map?Map<String,dynamic>.from(stored):null,
      initialScheme:Uri.tryParse(a['base_url'].toString())?.scheme??'https');
    if(headers==null)return;
    await db.from('sham_xtream_accounts').update({'channel_playback_headers':headers})
      .eq('id',a['id']).select('id').single();
    report('تم حفظ معلومات الإكستريم وتطبيقها على سيرفرات قنوات المصدر');
  }
  Future<void> stateChange(RowData a,bool remove,{bool clean=false})async{
    final enable=!remove&&!clean&&a['active']!=true;
    if(!enable){
      final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
        title:Text(remove?'حذف ${a['name']}؟':'حذف محتوى المصدر المستورد؟'),
        content:const Text('سيتم حذف سيرفرات هذا الاشتراك والمحتوى الذي أنشأه وحده نهائياً. تبقى باقاتك والمحتوى السابق وسيرفراته المستقلة. عند تفعيل المصدر مجدداً يجب إعادة الجلب.'),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
          FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:Text(remove?'حذف المصدر':'حذف المحتوى وإيقاف المصدر'))]));
      if(ok!=true)return;
    }
    final result=await db.rpc('sham_xtream_state_v2',params:{'p_id':a['id'],'p_active':enable,'p_remove':remove});
    report(enable?'تم تفعيل المصدر، اختر الأقسام لجلبها مجدداً':
      'تم حذف ${result['removed_servers']} سيرفر و${result['removed_items']} سجل تابع للمصدر وحده');
    await load();
  }

  Future<void> configureSchedule(RowData a)async{
    final categories=await db.from('sham_xtream_category_links').select('kind,remote_category,package_id,selected_remote_keys').eq('account',a['id']);
    if(categories.isEmpty){report('اجلب الأقسام أولاً حتى تتمكن من تحديثها تلقائياً');return;}
    final names=<String,String>{};
    // Avoid a long URL filter for accounts with many packages.
    final ids=categories.map((c)=>c['package_id'].toString()).toSet().toList();
    for(var offset=0;offset<ids.length;offset+=50){
      final rows=await db.from('content_packages').select('id,name').inFilter('id',ids.skip(offset).take(50).toList());
      for(final row in rows)names[row['id'].toString()]=row['name'].toString();
    }
    String key(RowData c)=>"${c['kind']}:${c['remote_category']}";
    final existing=jobs.where((j)=>j['account']==a['id']).toList();
    final selected=existing.isEmpty?categories.map(key).toSet():existing.where((j)=>j['enabled']==true).map(key).toSet();
    bool enabled=existing.any((j)=>j['enabled']==true);
    int hours=existing.isEmpty?6:(existing.first['interval_hours'] as num).toInt();
    if(!mounted)return;
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,update)=>AlertDialog(
      title:const Text('التحديث التلقائي لـ Xtream'),
      content:SizedBox(width:500,height:430,child:Column(children:[
        SwitchListTile(title:const Text('تحديث تلقائي من السيرفر'),subtitle:const Text('يعمل حتى والتطبيق مغلق'),value:enabled,onChanged:(v)=>update(()=>enabled=v)),
        DropdownButtonFormField<int>(value:hours,decoration:const InputDecoration(labelText:'الفاصل بين التحديثات'),
          items:[for(final h in [1,6,12,24])DropdownMenuItem(value:h,child:Text('كل $h ساعة'))],
          onChanged:(v)=>update(()=>hours=v??6)),
        const SizedBox(height:10),
        const Text('حدد الباقات المستوردة التي تريد تحديثها'),
        Expanded(child:ListView(children:[
          for(final c in categories)CheckboxListTile(
            title:Text(names[c['package_id'].toString()]??c['remote_category'].toString()),
            subtitle:Text((const {'movie':'أفلام','series':'مسلسلات','channel':'قنوات'}[c['kind']]??'')+(c['selected_remote_keys'] is List?' • ${(c['selected_remote_keys'] as List).length} عنصر محدد':'')),
            value:selected.contains(key(c)),onChanged:(v)=>update(()=>v==true?selected.add(key(c)):selected.remove(key(c)))),
        ])),
      ])),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:enabled&&selected.isEmpty?null:()=>Navigator.pop(ctx,true),child:const Text('حفظ'))])));
    if(ok!=true)return;
    await db.rpc('sham_xtream_schedule_set',params:{'p_account':a['id'],'p_hours':hours,'p_enabled':enabled,
      'p_categories':categories.where((c)=>selected.contains(key(c))).map((c)=>{'kind':c['kind'],'remote_category':c['remote_category']}).toList()});
    await load();report(enabled?'تم تفعيل التحديث التلقائي':'تم إيقاف التحديث التلقائي');
  }
  String scheduleSummary(RowData a){
    final active=jobs.where((j)=>j['account']==a['id']&&j['enabled']==true).toList();
    if(active.isEmpty)return 'التحديث التلقائي: متوقف';
    final finished=active.map((j)=>DateTime.tryParse(j['last_finished_at']?.toString()??'')).whereType<DateTime>().toList()..sort();
    String state=active.any((j)=>j['status']=='running'||j['status']=='pending')?'جارٍ التحديث':
      active.any((j)=>j['status']=='retry')?'بانتظار إعادة المحاولة':'مجدول';
    int sum(String k)=>active.fold(0,(int total,j)=>total+(j[k] as num? ?? 0).toInt());
    return '$state • كل ${active.first['interval_hours']} ساعة • ${active.length} باقة'+
      (finished.isEmpty?'':'\nآخر انتهاء: ${finished.last.toLocal().toString().split('.').first}')+
      '\nجديد: ${sum('created_count')} • ربط: ${sum('linked_count')} • حلقات: ${sum('saved_count')} • تعذر: ${sum('failed_count')} • مراجعة: ${sum('review_count')}';
  }

  String remoteKey(String kind,RowData item)=>
      (kind=='series'?item['series_id']:item['stream_id']??item['id']).toString();

  Future<RowData?> categoryOptions(BuildContext dialogContext,RowData cat,List<RowData> packages,RowData? previous)async{
    String destination=previous?['_target_package']?.toString()??'';
    if(!packages.any((p)=>p['id'].toString()==destination))destination='';
    bool partial=previous?['_partial']==true;
    return showDialog<RowData>(context:dialogContext,builder:(ctx)=>StatefulBuilder(builder:(ctx,update)=>AlertDialog(
      title:Text(cat['category_name'].toString()),
      content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
        DropdownButtonFormField<String>(value:destination,isExpanded:true,
          decoration:const InputDecoration(labelText:'الباقة المستهدفة'),
          items:[const DropdownMenuItem(value:'',child:Text('تلقائي: باقة المصدر أو الربط السابق')),
            for(final p in packages)DropdownMenuItem(value:p['id'].toString(),
              child:Text(p['name'].toString(),overflow:TextOverflow.ellipsis))],
          onChanged:(v)=>update(()=>destination=v??'')),
        SwitchListTile(title:const Text('فتح الباقة واختيار عناصر محددة'),
          subtitle:const Text('عند الإيقاف يتم دمج القسم كاملاً'),value:partial,onChanged:(v)=>update(()=>partial=v)),
        const Text('تُضاف السيرفرات إلى العناصر المطابقة، والجديد إلى الباقة المختارة. لا تُحذف باقاتك أو المحتوى السابق عند تغيير الوجهة.'),
      ])),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,{'_target_package':destination,'_partial':partial,
          '_prior_keys':previous?['_prior_keys']}),child:const Text('اختيار'))])));
  }

  Future<List<RowData>?> selectCategories(List<RowData> categories,List<RowData> packages,List<RowData> links)async{
    if(!mounted)return null;
    if(categories.isEmpty){report('لا توجد أقسام متاحة');return null;}
    final selected=<String>{};
    final choices=<String,RowData>{};
    for(final link in links){
      choices[link['remote_category'].toString()]={'_target_package':link['package_id'].toString(),
        '_partial':link['selected_remote_keys'] is List,'_prior_keys':link['selected_remote_keys']};
    }
    String search='';
    return showDialog<List<RowData>>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,update){
      final visible=categories.where((c)=>c['category_name'].toString().toLowerCase().contains(search.trim().toLowerCase())).toList();
      String description(RowData? choice){
        final target=choice?['_target_package']?.toString()??'';
        final matches=packages.where((p)=>p['id'].toString()==target);
        final package=matches.isEmpty?null:matches.first;
        final mode=choice?['_partial']==true?'اختيار عناصر':'القسم كاملاً';
        return '$mode • ${package?['name']??'وجهة تلقائية'}';
      }
      return AlertDialog(
        title:const Text('اختر باقات Xtream وطريقة الدمج'),
        content:SizedBox(width:550,height:420,child:Column(children:[
          TextField(decoration:const InputDecoration(prefixIcon:Icon(Icons.search),hintText:'ابحث عن قسم'),
            onChanged:(s)=>update(()=>search=s)),
          Row(children:[
            Expanded(child:Text('تم تحديد ${selected.length} من ${categories.length}')),
            TextButton(onPressed:()=>update(()=>selected.addAll(visible.map((c)=>c['category_id'].toString()))),
              child:const Text('تحديد الظاهر')),
            TextButton(onPressed:()=>update(()=>selected.clear()),child:const Text('إلغاء الكل')),
          ]),
          Expanded(child:ListView.builder(itemCount:visible.length,itemBuilder:(_,i){
            final cat=visible[i],id=cat['category_id'].toString();
            return Row(children:[
              Expanded(child:CheckboxListTile(value:selected.contains(id),title:Text(cat['category_name'].toString()),
                subtitle:Text(description(choices[id])),
                onChanged:(value)=>update(()=>value==true?selected.add(id):selected.remove(id)))),
              IconButton(icon:const Icon(Icons.tune),tooltip:'دمج الباقة أو اختيار عناصر',
                onPressed:()async{
                  final option=await categoryOptions(ctx,cat,packages,choices[id]);
                  if(option!=null&&ctx.mounted)update((){choices[id]=option;selected.add(id);});
                }),
            ]);
          })),
          const Text('اضغط إعدادات أي باقة لاختيار دمجها مع باقة موجودة أو تحديد عناصر منها.'),
        ])),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
          FilledButton(onPressed:selected.isEmpty?null:()=>Navigator.pop(ctx,[
            for(final c in categories.where((c)=>selected.contains(c['category_id'].toString())))
              {...c,...?choices[c['category_id'].toString()]}
          ]),child:Text('متابعة (${selected.length})'))]);
    }));
  }

  Future<Set<String>?> selectItems(String name,String kind,List<RowData> items,dynamic prior)async{
    if(!mounted)return null;
    final available=items.map((i)=>remoteKey(kind,i)).where((id)=>RegExp(r'^[0-9]{1,16}$').hasMatch(id)).toSet();
    final selected=prior is List?prior.map((v)=>v.toString()).where(available.contains).toSet():<String>{};
    String search='';
    return showDialog<Set<String>>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,update){
      final visible=items.where((i)=>available.contains(remoteKey(kind,i))&&
        (i['name']??'').toString().toLowerCase().contains(search.trim().toLowerCase())).toList();
      return AlertDialog(title:Text('اختيار محتوى $name'),
        content:SizedBox(width:540,height:440,child:Column(children:[
          TextField(decoration:const InputDecoration(prefixIcon:Icon(Icons.search),hintText:'ابحث عن المحتوى'),
            onChanged:(v)=>update(()=>search=v)),
          Row(children:[Expanded(child:Text('${selected.length} محدد')),
            TextButton(onPressed:()=>update(()=>selected.addAll(visible.map((i)=>remoteKey(kind,i)))),child:const Text('تحديد الظاهر')),
            TextButton(onPressed:()=>update(()=>selected.clear()),child:const Text('إلغاء الكل'))]),
          Expanded(child:ListView.builder(itemCount:visible.length,itemBuilder:(_,i){
            final item=visible[i],id=remoteKey(kind,item);
            return CheckboxListTile(title:Text((item['name']??id).toString()),value:selected.contains(id),
              onChanged:(v)=>update(()=>v==true?selected.add(id):selected.remove(id)));
          })),
          const Text('التحديث التلقائي سيقتصر على العناصر المحددة فقط.'),
        ])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
          FilledButton(onPressed:selected.isEmpty?null:()=>Navigator.pop(ctx,selected),child:Text('دمج ${selected.length} عنصر'))]);
    }));
  }

  Future<List<RowData>> readAll(Future<List<RowData>> Function(int,int) fetch)async{
    final rows=<RowData>[];
    for(var offset=0;;){
      if(stop||!mounted)return rows;
      final page=await fetch(offset,offset+299);
      if(page.isEmpty)return rows;
      rows.addAll(page);offset+=page.length;
    }
  }

  Future<void> sync(RowData source,String kind)async{
    final a=await db.from('sham_xtream_accounts').select().eq('id',source['id']).single();
    final userInfo=await verify(a);
    final type=kind=='movie'?'vod':kind=='channel'?'live':'series';
    final cats=xtreamCategories(await api(a,'get_'+type+'_categories'));
    final packages=await readAll((start,end)async=>await db.from('content_packages').select('id,name').eq('content_type',kind).order('sort_order').order('id').range(start,end));
    final links=await readAll((start,end)async=>await db.from('sham_xtream_category_links')
      .select('remote_category,package_id,selected_remote_keys').eq('account',a['id']).eq('kind',kind).order('remote_category').range(start,end));
    final selected=await selectCategories(cats,packages,links);
    if(selected==null||selected.isEmpty||stop||!mounted)return;
    report('جارٍ تجهيز فهرس المحتوى الموجود');
    final table=kind=='movie'?'movies':kind=='channel'?'channels':'series';
    final fields=kind=='channel'?'id,name':kind=='series'?'id,title,release_year,poster_url,description,director,cast,category,rating,backdrop_url':'id,title,release_year';
    final records=await readAll((start,end)async=>await db.from(table).select(fields).order('id').range(start,end));
    final refs=await readAll((start,end)async=>await db.from('sham_xtream_catalog_refs')
      .select('local_id,source_owned').eq('kind',kind).order('account').order('remote_key').range(start,end));
    final own=await readAll((start,end)async=>await db.from('sham_xtream_items')
      .select('local_id,remote_key,managed').eq('account',a['id']).eq('kind',kind).order('remote_key').range(start,end));
    final owned={...refs.where((r)=>r['source_owned']==true).map((r)=>r['local_id'].toString()),
      ...own.where((r)=>r['managed']==true).map((r)=>r['local_id'].toString())};
    final mapped={for(final row in own)row['remote_key'].toString():row['local_id'].toString()};
    final byId={for(final row in records)row['id'].toString():row};
    final seasons=kind=='series'?await readAll((start,end)async=>await db.from('seasons')
      .select('id,series_id,season_number,display_season_number').order('id').range(start,end)):<RowData>[];
    final groups=<RowData>[];
    if(kind=='series'){
      final setting=await db.from('app_settings').select('setting_value').eq('setting_key','similar_content_groups').maybeSingle();
      final raw=setting?['setting_value'];
      final decoded=raw is String?jsonDecode(raw):raw;
      if(decoded is Map){
        groups.addAll((decoded['groups'] as List? ?? []).whereType<Map>()
          .map((g)=>Map<String,dynamic>.from(g)).where((g)=>g['content_type']=='series'));
      }
    }
    final catalog=XtreamCatalog(kind,records,owned,seasons,groups:groups);
    int completed=0,created=0,linked=0,episodes=0,unchanged=0,failed=0,reviewCount=0;
    final review=<String>[];
    void statusFor(String prefix)=>report('$prefix\nالأقسام: $completed من ${selected.length}\nمحتوى جديد: $created • ربط موجود: $linked\nالحلقات المحفوظة: $episodes • دون تغيير: $unchanged • تعذر: $failed • للمراجعة: $reviewCount'+
      (review.isEmpty?'':'\n'+review.join('\n')));
    void needsReview(String name,String reason){
      reviewCount++;
      if(review.length<100)review.add('$name: $reason');
    }
    Future<RowData> save(String k,RowData item,String pkg,{String? parent,int? season,String? target,String? seasonId})async{
      final remote=(item['series_id']!=null&&k=='series'?item['series_id']:item['stream_id']??item['id']).toString();
      final image=(item['cover']??item['stream_icon']??'').toString();
      final poster=Uri.tryParse(image);
      final safe=poster!=null&&poster.scheme=='https'&&poster.userInfo.isEmpty&&!poster.hasQuery&&
        !image.contains(a['passcode'].toString())&&!image.contains(a['login'].toString());
      final value=await db.rpc('sham_import_item_v2',params:{
        'a':a['id'],'pkg':pkg,'k':k,'remote':remote,'parent_id':parent,'sn':season,
        'en':int.tryParse(item['episode_num'].toString()),'cover':safe?image:null,
        'title_text':k=='episode'?'الحلقة ${item['episode_num']}':item['name'],
        'ext':xtreamExtension(k,item,userInfo['allowed_output_formats']),
        'target_id':target,'target_season':seasonId,'direct_url':xtreamDirectUrl(item),
        'item_year':k=='movie'||k=='series'?xtreamYear(item):null,
      });
      return Map<String,dynamic>.from(value as Map);
    }
    for(final cat in selected){
      if(stop||!mounted)break;
      final name=cat['category_name'].toString();
      final catId=cat['category_id'].toString();
      statusFor('جارٍ جلب $name');
      try{
        final list=await api(a,type=='series'?'get_series':'get_'+type+'_streams',{'category_id':catId}) as List;
        // Some providers ignore category_id; never accidentally import the whole catalogue.
        var items=list.whereType<Map>().map((m)=>Map<String,dynamic>.from(m)).where((item){
          final id=item['category_id']?.toString();
          final ids=item['category_ids'];
          if(id!=null&&id.isNotEmpty)return id==catId||(ids is List&&ids.any((v)=>v.toString()==catId));
          if(ids is List&&ids.isNotEmpty)return ids.any((v)=>v.toString()==catId);
          return true; // Provider response was already requested for precisely this category.
        }).toList();
        if(items.isEmpty){completed++;statusFor('لا يوجد محتوى في $name');continue;}
        Set<String>? selectedKeys;
        if(cat['_partial']==true){
          selectedKeys=await selectItems(name,kind,items,cat['_prior_keys']);
          if(selectedKeys==null||selectedKeys.isEmpty){completed++;statusFor('تم تجاوز $name');continue;}
          final chosen=selectedKeys;
          items=items.where((i)=>chosen.contains(remoteKey(kind,i))).toList();
        }
        final destination=cat['_target_package']?.toString()??'';
        final pkg=(await db.rpc('sham_xtream_choose_category',params:{
          'p_account':a['id'],'p_kind':kind,'p_category':catId,'p_name':name,
          'p_target':destination.isEmpty?null:destination,'p_selected':selectedKeys?.toList()})).toString();
        var done=0;
        for(final item in items){
          if(stop||!mounted)break;
          if(done>0&&done%5==0)await Future<void>.delayed(const Duration(seconds:2));
          if(stop||!mounted)break;
          final title=(item['name']??'بدون اسم').toString();
          try{
            final remote=(kind=='series'?item['series_id']:item['stream_id']??item['id']).toString();
            final oldId=mapped[remote];
            final old=oldId==null?null:byId[oldId];
            final candidate=catalog.match(item);
            var match=old==null?candidate:kind=='series'&&candidate.records.any((r)=>r['id']==old['id'])
                ?XtreamMatch([old,...candidate.records.where((r)=>r['id']!=old['id'])])
                :XtreamMatch([old]);
            if(match.ambiguous){needsReview(title,'أكثر من سجل مشابه؛ لم يتم إنشاء نسخة مكررة');continue;}
            final saved=await save(kind,item,pkg,target:match.primaryId);
            final id=saved['id'].toString();
            if(saved['created']==true)created++;else linked++;
            final local=byId.putIfAbsent(id,()=>{'id':id,(kind=='channel'?'name':'title'):title,'release_year':xtreamYear(item)});
            if(saved['source_owned']==true)owned.add(id);
            catalog.add(local);mapped[remote]=id;
            if(kind=='series'){
              if(match.records.isEmpty)match=XtreamMatch([local]);
              final data=await api(a,'get_series_info',{'series_id':item['series_id'].toString()});
              // get_series_info is already needed for the episodes. Reuse its
              // descriptive fields without making another provider request.
              if (SeriesMetadataRepair.incomplete(local) && data is Map && data['info'] is Map) {
                try {
                  final info=Map<String,dynamic>.from(data['info'] as Map);
                  String? safeImage(dynamic raw) {
                    final image=raw?.toString().trim()??'';
                    final uri=Uri.tryParse(image);
                    return uri!=null&&uri.scheme=='https'&&uri.host.isNotEmpty&&uri.userInfo.isEmpty&&!uri.hasQuery&&
                      !image.contains(a['passcode'].toString())&&!image.contains(a['login'].toString())?image:null;
                  }
                  if (saved['created']==true) local['poster_url']=safeImage(item['cover']??item['stream_icon']);
                  final candidate=<String,dynamic>{
                    'poster_url':safeImage(info['cover']??info['movie_image']),
                    'description':info['plot']??info['description'],
                    'director':info['director'],'cast':info['cast'],'category':info['genre'],
                    'rating':info['rating'],
                  };
                  final changed=await SeriesMetadataRepair.applyKnown(local,candidate);
                  if(changed>0)local.addAll(SeriesMetadataRepair.additions(local,candidate));
                }catch(_){/* Metadata must not delay or cancel episode saving. */}
              }
              final groups=data['episodes'] as Map;
              for(final entry in groups.entries){
                if(stop||!mounted)break;
                final season=int.tryParse(entry.key.toString());
                if(season==null){needsReview(title,'رقم موسم غير معروف');continue;}
                final possible=catalog.matchingSeasons(match,season);
                if(possible.length>1){needsReview('$title • الموسم $season','أكثر من موسم مطابق');continue;}
                final seasonId=possible.isEmpty?null:possible.single['id'].toString();
                final rows=entry.value as List;
                for(var offset=0;offset<rows.length;offset+=25){
                  if(stop||!mounted)break;
                  if(offset>0)await Future<void>.delayed(const Duration(milliseconds:750));
                  final batch=<RowData>[];
                  for(final raw in rows.skip(offset).take(25)){
                    try{
                      final ep=Map<String,dynamic>.from(raw as Map);
                      batch.add({'remote':(ep['stream_id']??ep['id']).toString(),
                        'en':int.tryParse(ep['episode_num'].toString()),
                        'ext':xtreamExtension('episode',ep,userInfo['allowed_output_formats']),
                        'direct_url':xtreamDirectUrl(ep)});
                    }catch(error){failed++;needsReview('$title • الموسم $season',failureReason(error));}
                  }
                  if(batch.isEmpty)continue;
                  try{
                    final result=Map<String,dynamic>.from(await db.rpc('sham_xtream_batch_episodes',params:{
                      'p_account':a['id'],'p_package':pkg,'p_parent':id,'p_season':season,
                      'p_target_season':seasonId,'p_episodes':batch}) as Map);
                    episodes+=(result['saved'] as num).toInt();
                    unchanged+=(result['unchanged'] as num).toInt();
                    final count=(result['failed'] as num).toInt();
                    failed+=count;
                    if(count>0){reviewCount+=count;if(review.length<100)review.add('$title • الموسم $season: تعذر حفظ $count حلقة');}
                  }catch(error){failed+=batch.length;reviewCount+=batch.length;
                    if(review.length<100)review.add('$title • الموسم $season: ${failureReason(error)}');}
                  statusFor('$name • مسلسل ${done+1} من ${items.length}');
                }
              }
            }
          }catch(error){failed++;needsReview(title,failureReason(error));}
          finally{done++;statusFor('$name • معالجة $done من ${items.length}');}
        }
        if(!stop)completed++;
      }catch(error){failed++;needsReview(name,failureReason(error));completed++;}
    }
    statusFor(stop?'تم الإيقاف':'انتهى الجلب');
  }
  @override
  Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('مصادر Xtream'),actions:[
    IconButton(onPressed:busy?null:()=>guard(load),icon:const Icon(Icons.refresh)),
    IconButton(onPressed:busy?null:()=>guard(()=>edit()),icon:const Icon(Icons.add))
  ]),body:ListView(padding:const EdgeInsets.all(16),children:[
    if(busy)const LinearProgressIndicator(),
    Text(status),if(busy)TextButton(onPressed:()=>stop=true,child:const Text('إيقاف الاستيراد')),
    if(accounts.isEmpty&&!busy)const Text('أضف حساباً عبر زر + ثم حدد الأقسام التي تريد جلبها.'),
    for(final a in accounts)Card(child:Column(children:[
      SwitchListTile(title:Text(a['name']),subtitle:Text(a['base_url']),value:a['active']==true,onChanged:busy?null:(_)=>guard(()=>stateChange(a,false))),
      if(a['active']==true)Padding(padding:const EdgeInsets.symmetric(horizontal:12),child:Text(scheduleSummary(a))),
      Wrap(children:[
        if(a['active']==true)TextButton(onPressed:busy?null:()=>guard(()=>configureSchedule(a)),child:const Text('التحديث التلقائي')),
        if(a['active']==true)for(final k in const {'movie':'أفلام','series':'مسلسلات','channel':'قنوات'}.entries)
          TextButton(onPressed:busy?null:()=>guard(()=>sync(a,k.key)),child:Text('جلب وتحديث '+k.value)),
        if(a['active']!=true)TextButton(onPressed:busy?null:()=>guard(()=>stateChange(a,false,clean:true)),child:const Text('تنظيف محتوى المصدر المتوقف')),
        TextButton(onPressed:busy?null:()=>guard(()=>editPlaybackHeaders(a)),child:const Text('إضافة معلومات الإكستريم')),
        TextButton(onPressed:busy?null:()=>guard(()=>edit(a)),child:const Text('تعديل وفحص')),
        IconButton(onPressed:busy?null:()=>guard(()=>stateChange(a,true)),icon:const Icon(Icons.delete_outline)),
      ])
    ]))
  ]));
}
