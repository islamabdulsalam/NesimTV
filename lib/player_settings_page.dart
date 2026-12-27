import 'package:flutter/material.dart';
import 'admin_auth_service.dart' show AuthService;
import 'app_theme.dart';

class ShamTVPlayerSettingsPage extends StatefulWidget {
  const ShamTVPlayerSettingsPage({super.key});
  @override
  State<ShamTVPlayerSettingsPage> createState() => _ShamTVPlayerSettingsPageState();
}
class _ShamTVPlayerSettingsPageState extends State<ShamTVPlayerSettingsPage> {
  Map<String,dynamic> values = Map<String,dynamic>.from(AppTheme.playerOptions);
  bool loading = true, saving = false;
  Color get gold => AppTheme.sectionColor('settings','primary');
  Color get bg => AppTheme.sectionColor('settings','background');
  Color get text => AppTheme.sectionColor('settings','text');
  Color get panel => AppTheme.sectionColor('settings','panel');
  bool get allowed => AuthService.isLoggedIn && AuthService.isAdmin;
  @override
  void initState() {
    super.initState();
    _load();
  }
  Future<void> _load() async {
    if (allowed) await AppTheme.load();
    if (!mounted) return;
    setState(() { values = Map<String,dynamic>.from(AppTheme.playerOptions); loading = false; });
  }
  Future<void> _save() async {
    if (!allowed || saving) return;
    setState(() => saving = true);
    try {
      await AppTheme.savePlayerOptions(values);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ إعدادات المشغل لهذا التطبيق')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر حفظ الإعدادات: $e')));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }
  Widget _toggle(String key,String title) => SwitchListTile(
    title: Text(title, style: TextStyle(color:text)), activeColor:gold,
    value: values[key] == true,
    onChanged: saving ? null : (v) => setState(() => values[key] = v),
  );
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.rtl,
    child: Scaffold(backgroundColor:bg,appBar:AppBar(backgroundColor:bg,title:Text('إعدادات المشغل',style:TextStyle(color:text))),
      body: !allowed ? Center(child:Text('هذه الصفحة مخصصة للمديرين فقط',style:TextStyle(color:text)))
          : loading ? Center(child:CircularProgressIndicator(color:gold))
          : ListView(padding:const EdgeInsets.all(16),children:[
            Text('تطبق هذه الإعدادات على نسخة التطبيق الحالية لدى المستخدمين عند تحميل إعدادات التطبيق.',style:TextStyle(color:text)),
            const SizedBox(height:12),
            Card(color:panel,child:Column(children:[
              ListTile(title:Text('المشغل الافتراضي للأفلام والمسلسلات',style:TextStyle(color:text)),
                subtitle:DropdownButton<String>(
                  value:values['preferredPlayer'] as String,isExpanded:true,dropdownColor:panel,style:TextStyle(color:text),
                  items:const [DropdownMenuItem(value:'internal',child:Text('المشغل الداخلي')),DropdownMenuItem(value:'vlc',child:Text('VLC')),DropdownMenuItem(value:'mx',child:Text('MX Player'))],
                  onChanged:saving ? null : (v) {if(v!=null)setState(()=>values['preferredPlayer']=v);},
                )),
              _toggle('volumeGesture','التحكم بالصوت بالسحب على اليمين'),
              _toggle('liveInfo','شريط معلومات البث المباشر'),
              _toggle('liveQuickNav','إظهار أزرار التنقل بين القنوات'),
              if(values['liveInfo']==true) ListTile(
                title:Text('مدة ظهور الشريط: ${values['liveInfoSeconds']} ثانية',style:TextStyle(color:text)),
                subtitle:Slider(value:(values['liveInfoSeconds'] as int).toDouble(),min:1,max:10,divisions:9,activeColor:gold,
                  onChanged:saving?null:(v)=>setState(()=>values['liveInfoSeconds']=v.round()))),
            ])),
            const SizedBox(height:12),
            FilledButton.icon(onPressed:saving?null:_save,icon:saving?const SizedBox(width:16,height:16,child:CircularProgressIndicator(strokeWidth:2)):const Icon(Icons.save),
              label:const Text('حفظ إعدادات المشغل')),
          ])));
}
