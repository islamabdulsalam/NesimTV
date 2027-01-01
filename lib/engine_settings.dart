import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'admin_auth_service.dart';

class EngineSettings {
  static const key='sham_playback_engines_v1';
  static const labels={'movie':'الأفلام','series':'المسلسلات','channel':'البث المباشر'};
  static Map<String,bool> decode(dynamic data){
    if(data is String){try{data=jsonDecode(data);}catch(_){data=null;}}
    return {for(final section in labels.keys)section:data is Map && data[section]=='exo'};
  }
  static Map<String,String> encode(Map<String,bool> values)=>
      {for(final k in labels.keys)k:values[k]==true?'exo':'kit'};
  static Map<String,String> decodeModes(dynamic data){
    if(data is String){try{data=jsonDecode(data);}catch(_){data=null;}}
    return {for(final section in labels.keys)
      section:data is Map&&const {'auto','exo','kit'}.contains(data[section])?data[section] as String:'kit'};
  }
  static Map<String,String> remote=decodeModes(null);
  static String get localKey=>key+'_local_'+(AuthService.userId??'');
  static SharedPreferences? prefs;
  static Map<String,String>? get local {
    final raw=prefs?.getString(localKey);
    return AuthService.isAdmin&&AuthService.userId!=null&&raw!=null?decodeModes(raw):null;
  }
  static bool select(String type,Map<String,bool> options){
    return options[type=='episode'?'series':type]??false;
  }
  static String mode(String type)=>(local??remote)[type=='episode'?'series':type]??'kit';
  static bool exo(String type)=>mode(type)=='exo';
  /// Automatic routing is based on the actual media URI, not its website.
  /// Standard Android streaming formats use ExoPlayer; special inputs and
  /// separately attached tracks retain MediaKit. This is a compatibility
  /// heuristic, not a promise that one engine is always faster.
  static bool autoExo(String raw,{required bool android,bool needsNative=false}){
    if(!android||needsNative)return false;
    final uri=Uri.tryParse(raw);
    if(uri==null||!{'http','https'}.contains(uri.scheme)||uri.host.isEmpty)return false;
    final path=uri.path.toLowerCase();
    if(RegExp(r'\.(?:mkv|avi|flv|wmv|asf|rmvb|ts|m2ts|mpeg|mpg|vob)$').hasMatch(path))return false;
    return true;
  }
  static void load(SharedPreferences value){
    prefs=value;
    remote=decodeModes(value.getString(key));
  }
  static Future<void>? _task;
  static DateTime? _last;
  static int _revision=0;
  static Future<void> refresh({bool force=false})async{
    if(!AuthService.isInitialized)return;
    if(_task!=null)return _task!;
    if(!force&&_last!=null&&DateTime.now().difference(_last!).inSeconds<60)return;
    _task=_read();
    try{await _task;}finally{_task=null;}
  }
  static Future<void> _read()async{
    final version=_revision;
    try{
      final row=await AuthService.client.from('app_settings').select('setting_value')
        .eq('setting_key',key).maybeSingle().timeout(const Duration(seconds:6));
      if(version!=_revision)return;
      remote=decodeModes(row?['setting_value']);_last=DateTime.now();
      await prefs?.setString(key,jsonEncode(remote));
    }catch(_){/* Continue with the last successfully read settings. */}
  }
  static Future<void> save(Map<String,String> values,{required bool everyone})async{
    if(!AuthService.isAdmin||AuthService.userId==null)throw StateError('صلاحية الإدارة مطلوبة');
    final p=prefs??=await SharedPreferences.getInstance();
    final id=localKey;
    final data=decodeModes(values);
    if(everyone){
      final saved=await AuthService.client.from('app_settings')
        .upsert({'setting_key':key,'setting_value':data},onConflict:'setting_key')
        .select('setting_value').single().timeout(const Duration(seconds:10));
      _revision++;
      remote=decodeModes(saved['setting_value']);_last=DateTime.now();
      await p.setString(key,jsonEncode(remote));
      await p.remove(id);
    }else if(!await p.setString(id,jsonEncode(data))){throw StateError('تعذر حفظ التجربة');}
  }
}

class EngineSettingsPage extends StatefulWidget {
  const EngineSettingsPage({super.key});
  @override
  State<EngineSettingsPage> createState()=>_EngineSettingsPageState();
}
class _EngineSettingsPageState extends State<EngineSettingsPage>{
  bool global=false,busy=true;
  var values=<String,String>{};
  @override
  void initState(){super.initState();_init();}
  Future<void> _init()async{
    await EngineSettings.refresh(force:true);
    if(mounted)setState((){busy=false;_select(false);});
  }
  void _select(bool all){
    global=all;
    values=Map.of(all?EngineSettings.remote:(EngineSettings.local??EngineSettings.remote));
  }
  Future<void> _save({bool clear=false})async{
    if(busy||!AuthService.isAdmin)return;
    if(global&&!clear){
      final confirm=await showDialog<bool>(context:context,builder:(c)=>AlertDialog(
        title:const Text('اعتماد الإعدادات للجميع؟'),
        content:const Text('سيُطبّق الاختيار على العادي وبلس بالإصدارات الداعمة عند تحديث الإعدادات وفتح المشغّل من جديد. تنتهي تجربتك المحلية على هذا الجهاز.'),
        actions:[TextButton(onPressed:()=>Navigator.pop(c,false),child:const Text('إلغاء')),
          FilledButton(onPressed:()=>Navigator.pop(c,true),child:const Text('اعتماد للجميع'))]));
      if(confirm!=true||!mounted)return;
    }
    setState(()=>busy=true);
    try{
      if(clear){
        await EngineSettings.prefs?.remove(EngineSettings.localKey);
      }else{
        await EngineSettings.save(values,everyone:global);
      }
      if(!mounted)return;
      setState(()=>_select(global));
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(clear?'تم الرجوع لإعدادات الجميع':global?'تم حفظ إعدادات الجميع':'تم حفظ التجربة على هذا الجهاز فقط')));
    }catch(_){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذّر الحفظ. تحقق من الصلاحية والاتصال.')));
    }finally{if(mounted)setState(()=>busy=false);}
  }
  @override
  Widget build(BuildContext context)=>Directionality(textDirection:TextDirection.rtl,child:Scaffold(
    appBar:AppBar(title:const Text('محرّكات التشغيل')),
    body:!AuthService.isAdmin?const Center(child:Text('للإدارة فقط')):busy?const Center(child:CircularProgressIndicator()):
    ListView(padding:const EdgeInsets.all(20),children:[
      SegmentedButton<bool>(segments:const [
        ButtonSegment(value:false,label:Text('جهازي فقط')),
        ButtonSegment(value:true,label:Text('الجميع'))],
        selected:{global},onSelectionChanged:(v)=>setState(()=>_select(v.first))),
      const SizedBox(height:16),
      Text(EngineSettings.local==null?'الجهاز يتبع إعدادات الجميع':'تجربة محلية مفعّلة لهذا الحساب على هذا الجهاز'),
      for(final e in EngineSettings.labels.entries)Padding(padding:const EdgeInsets.symmetric(vertical:12),child:
        Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          Text(e.value,style:const TextStyle(fontWeight:FontWeight.bold,fontSize:17)),
          const SizedBox(height:6),
          SegmentedButton<String>(segments:const [
            ButtonSegment(value:'auto',label:Text('تلقائي')),
            ButtonSegment(value:'kit',label:Text('MediaKit')),
            ButtonSegment(value:'exo',label:Text('ExoPlayer'))],
            selected:{values[e.key]??'kit'},onSelectionChanged:(v)=>setState(()=>values[e.key]=v.first)),
        ])),
      const Text('اختيار تلقائي يحدد المحرّك المناسب لكل رابط ويجرب الآخر عند تعذّر تهيئته إذا كان متوافقاً. الاختيار اليدوي يبقى ثابتاً عند الانتقال بين السيرفرات. بعض القنوات ذات الصوت المنفصل تحتاج MediaKit.'),
      const SizedBox(height:16),
      FilledButton(onPressed:()=>_save(),child:Text(global?'حفظ للجميع':'حفظ التجربة على جهازي')),
      if(!global&&EngineSettings.local!=null)TextButton(onPressed:()=>_save(clear:true),child:const Text('إنهاء التجربة والرجوع لإعدادات الجميع')),
    ])));
}