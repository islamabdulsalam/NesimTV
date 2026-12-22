import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'admin_auth_service.dart';
import 'auth_page.dart';

const supportedMonitorPackages=<String,String>{
  'com.guoshi.httpcanary':'HttpCanary',
  'com.guoshi.httpcanary.premium':'HttpCanary Premium',
  'com.reqable.android':'Reqable',
  'com.emanuelef.remote_capture':'PCAPdroid',
  'tech.httptoolkit.android.v1':'HTTP Toolkit',
  'app.greyshirts.sslcapture':'Packet Capture',
  'jp.co.taosoftware.android.packetcapture':'tPacketCapture',
  'jp.co.taosoftware.android.packetcapturepro':'tPacketCapture Pro',
  'com.minhui.networkcapture':'NetCapture',
};

class NetworkProtectionPolicy {
  final bool blockMonitorApps,blockVpn;
  final Set<String> blockedPackages;
  const NetworkProtectionPolicy({required this.blockMonitorApps,required this.blockVpn,required this.blockedPackages});
  factory NetworkProtectionPolicy.fromJson(dynamic json){
    final row=json is Map?json:const {};
    final raw=row['blocked_packages'];
    return NetworkProtectionPolicy(
      blockMonitorApps:row['block_monitor_apps']==true,
      blockVpn:row['block_vpn']==true,
      blockedPackages:raw is List
          ? raw.map((v)=>v.toString()).where(supportedMonitorPackages.containsKey).toSet()
          : supportedMonitorPackages.keys.toSet(),
    );
  }
  Map<String,dynamic> toJson()=>{'block_monitor_apps':blockMonitorApps,'block_vpn':blockVpn,'blocked_packages':blockedPackages.toList()..sort()};
}

String? networkProtectionDecision({
  required NetworkProtectionPolicy policy,
  required bool monitorInstalled,required bool vpnActive,
  required bool allowMonitor,required bool allowVpn,
}){
  if(policy.blockMonitorApps&&!allowMonitor&&monitorInstalled)return 'monitor';
  if(policy.blockVpn&&!allowVpn&&vpnActive)return 'vpn';
  return null;
}

class NetworkProtectionController {
  static final instance=NetworkProtectionController._();
  NetworkProtectionController._();
  static const _channel=MethodChannel('shamtv/network_protection');
  static const _cacheKey='shamtv_network_protection_policy_v1';
  final reason=ValueNotifier<String?>('checking');
  NetworkProtectionPolicy policy=NetworkProtectionPolicy.fromJson(null);
  Timer? _timer;
  DateTime? _lastRemote;
  String? _exceptionUser;
  bool _allowVpn=false,_allowMonitor=false,_busy=false,_forcePending=false;

  void start(){
    _timer?.cancel();
    unawaited(refresh(force:true));
    _timer=Timer.periodic(const Duration(seconds:4),(_){
      final state=WidgetsBinding.instance.lifecycleState;
      if(state==null||state==AppLifecycleState.resumed)unawaited(refresh());
    });
  }
  void stop(){_timer?.cancel();_timer=null;}
  Future<void> refresh({bool force=false}) async {
    if(_busy){_forcePending|=force;return;}
    _busy=true;
    try{
      SharedPreferences? prefs;
      if(_lastRemote==null){
        try{
          prefs=await SharedPreferences.getInstance();
          final raw=prefs.getString(_cacheKey);
          if(raw!=null)policy=NetworkProtectionPolicy.fromJson(jsonDecode(raw));
        }catch(_){}
      }
      final user=AuthService.isInitialized?AuthService.client.auth.currentUser?.id:null;
      final accountChanged=user!=_exceptionUser;
      if(accountChanged){_allowVpn=false;_allowMonitor=false;_exceptionUser=user;}
      final now=DateTime.now();
      if(force||accountChanged||_lastRemote==null||now.difference(_lastRemote!)>=const Duration(seconds:60)){
        _lastRemote=now;
        if(AuthService.isInitialized){
          try{
            final row=await AuthService.client.from('app_settings').select('setting_value').eq('setting_key','network_protection').maybeSingle().timeout(const Duration(seconds:6));
            policy=NetworkProtectionPolicy.fromJson(row?['setting_value']);
            prefs??=await SharedPreferences.getInstance();
            await prefs.setString(_cacheKey,jsonEncode(policy.toJson()));
          }catch(_){}
          if(user!=null){
            try{
              final row=await AuthService.client.from('user_network_exceptions').select('allow_vpn,allow_monitor_apps').eq('user_id',user).maybeSingle().timeout(const Duration(seconds:6));
              if(AuthService.client.auth.currentUser?.id==user){
                _allowVpn=row?['allow_vpn']==true;
                _allowMonitor=row?['allow_monitor_apps']==true;
              }
            }catch(_){_allowVpn=false;_allowMonitor=false;}
          }
        }
      }
      if(AuthService.isInitialized&&AuthService.client.auth.currentUser?.id!=user){
        _forcePending=true;
        return;
      }
      if((!policy.blockMonitorApps||_allowMonitor)&&(!policy.blockVpn||_allowVpn)){
        reason.value=null;return;
      }
      try{
        final result=await _channel.invokeMapMethod<String,dynamic>('inspect',{
          'packages':policy.blockMonitorApps&&!_allowMonitor?policy.blockedPackages.toList():<String>[],
          'checkVpn':policy.blockVpn&&!_allowVpn,
        }).timeout(const Duration(seconds:3));
        reason.value=networkProtectionDecision(policy:policy,
          monitorInstalled:result?['monitorInstalled']==true,vpnActive:result?['vpnActive']==true,
          allowMonitor:_allowMonitor,allowVpn:_allowVpn);
      }catch(_){
        // A transient platform failure must not invent a detected application.
        if(reason.value=='checking')reason.value=null;
      }
    }finally{
      _busy=false;
      if(_forcePending){_forcePending=false;unawaited(refresh(force:true));}
    }
  }
}

class NetworkProtectionBlockedPage extends StatelessWidget {
  const NetworkProtectionBlockedPage({super.key});
  @override
  Widget build(BuildContext context)=>ValueListenableBuilder<String?>(
    valueListenable:NetworkProtectionController.instance.reason,
    builder:(context,reason,_){
      final checking=reason=='checking';
      if(checking)return Scaffold(
        backgroundColor:Colors.black,
        body:Center(child:LayoutBuilder(builder:(context,constraints){
          final wide=constraints.maxWidth>constraints.maxHeight;
          return SizedBox.expand(child:Image.asset(
            wide?'assets/branding/splash_landscape.webp':'assets/branding/splash.webp',
            fit:BoxFit.contain,alignment:Alignment.center,
          ));
        })),
      );
      return Scaffold(body:SafeArea(child:Center(child:SingleChildScrollView(
        padding:const EdgeInsets.all(24),
        child:Column(mainAxisSize:MainAxisSize.min,children:[
          if(checking)const CircularProgressIndicator() else const Icon(Icons.shield_outlined,color:Colors.redAccent,size:60),
          const SizedBox(height:12),
          Text(checking?'جاري التحقق من إعدادات الحماية':
            reason=='monitor'?'تطبيق مراقبة شبكة محظور مثبت على الجهاز':'استخدام VPN محظور حالياً',
            textAlign:TextAlign.center,style:const TextStyle(fontSize:20,fontWeight:FontWeight.bold)),
          if(!checking)...[
            const SizedBox(height:8),
            Text(reason=='monitor'?'أزل تطبيق المراقبة المحظور للمتابعة، أو سجّل الدخول بحساب مستثنى.':'أوقف اتصال VPN للمتابعة، أو سجّل الدخول بحساب مستثنى.',textAlign:TextAlign.center),
            const SizedBox(height:16),
            FilledButton.icon(onPressed:()=>NetworkProtectionController.instance.refresh(force:true),icon:const Icon(Icons.refresh),label:const Text('إعادة الفحص')),
            if(AuthService.isInitialized)TextButton(onPressed:() async{
              if(AuthService.client.auth.currentUser!=null)await AuthService.signOut();
              if(context.mounted)await Navigator.of(context).push(MaterialPageRoute(builder:(_)=>const AuthPage()));
              unawaited(NetworkProtectionController.instance.refresh(force:true));
            },child:Text(AuthService.isLoggedIn?'استخدام حساب آخر':'تسجيل الدخول')),
          ],
        ]),
      ))));
    },
  );
}

class NetworkProtectionSettingsPage extends StatefulWidget {
  const NetworkProtectionSettingsPage({super.key});
  @override
  State<NetworkProtectionSettingsPage> createState()=>_NetworkProtectionSettingsPageState();
}
class _NetworkProtectionSettingsPageState extends State<NetworkProtectionSettingsPage> {
  bool _loading=true,_saving=false,_monitor=false,_vpn=false,_loaded=false;
  String? _error;
  final _blocked=<String>{};
  @override
  void initState(){super.initState();_load();}
  Future<void> _load() async{
    try{
      final row=await AuthService.client.from('app_settings').select('setting_value').eq('setting_key','network_protection').maybeSingle();
      final p=NetworkProtectionPolicy.fromJson(row?['setting_value']);
      if(mounted)setState((){_monitor=p.blockMonitorApps;_vpn=p.blockVpn;_blocked..clear()..addAll(p.blockedPackages);_loading=false;_loaded=true;});
    }catch(_){if(mounted)setState((){_loading=false;_error='تعذر تحميل إعدادات الحماية';});}
  }
  Future<void> _save() async{
    if(_saving)return;
    if(_monitor||_vpn){
      final confirm=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
        title:const Text('تأكيد إعدادات الحماية'),
        content:const Text('قد يُحظر حسابك أيضاً إذا كان الجهاز يستخدم VPN أو تطبيق مراقبة ولم يكن حسابك مستثنى. تأكد من الاستثناء قبل التفعيل.'),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('حفظ'))],
      ));
      if(confirm!=true||!mounted)return;
    }
    setState(()=>_saving=true);
    try{
      await AuthService.client.from('app_settings').upsert({
        'setting_key':'network_protection','setting_value':NetworkProtectionPolicy(blockMonitorApps:_monitor,blockVpn:_vpn,blockedPackages:_blocked).toJson(),
      });
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم حفظ إعدادات الحماية')));
      unawaited(NetworkProtectionController.instance.refresh(force:true));
    }catch(_){if(mounted)setState(()=>_error='تعذر حفظ الإعدادات');}
    finally{if(mounted)setState(()=>_saving=false);}
  }
  @override
  Widget build(BuildContext context)=>Scaffold(
    appBar:AppBar(title:const Text('إعدادات الحماية')),
    body:_loading?const Center(child:CircularProgressIndicator()):SafeArea(child:ListView(
      padding:const EdgeInsets.all(12),children:[
        if(_error!=null)Text(_error!,style:const TextStyle(color:Colors.redAccent)),
        SwitchListTile(value:_monitor,onChanged:_saving?null:(v)=>setState(()=>_monitor=v),title:const Text('الحماية من تطبيقات مراقبة الشبكة')),
        SwitchListTile(value:_vpn,onChanged:_saving?null:(v)=>setState(()=>_vpn=v),title:const Text('حظر استخدام VPN')),
        const Divider(),
        const Text('التطبيقات المحظورة المدعومة',style:TextStyle(fontWeight:FontWeight.bold)),
        for(final entry in supportedMonitorPackages.entries)
          CheckboxListTile(value:_blocked.contains(entry.key),onChanged:_saving?null:(v)=>setState(()=>v==true?_blocked.add(entry.key):_blocked.remove(entry.key)),
            title:Text(entry.value),subtitle:Text(entry.key)),
        const Text('الفحص محلي على الجهاز. إضافة معرّف غير مدعوم تتطلب تحديث التطبيق.'),
        const SizedBox(height:12),
        FilledButton(onPressed:_saving||!_loaded?null:_save,child:Text(_saving?'جاري الحفظ':'حفظ إعدادات الحماية')),
      ],
    )),
  );
}

Future<void> editUserNetworkException(BuildContext context,String userId,String email) async{
  try{
    final row=await AuthService.client.from('user_network_exceptions').select('allow_vpn,allow_monitor_apps').eq('user_id',userId).maybeSingle();
    if(!context.mounted)return;
    bool vpn=row?['allow_vpn']==true,monitor=row?['allow_monitor_apps']==true;
    final confirmed=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,setState)=>AlertDialog(
      title:const Text('استثناءات الحماية'),
      content:Column(mainAxisSize:MainAxisSize.min,children:[
        Text(email),
        SwitchListTile(value:vpn,onChanged:(v)=>setState(()=>vpn=v),title:const Text('السماح باستخدام VPN')),
        SwitchListTile(value:monitor,onChanged:(v)=>setState(()=>monitor=v),title:const Text('استثناء من حماية تطبيقات المراقبة')),
      ]),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('حفظ'))],
    )));
    if(confirmed!=true||!context.mounted)return;
    await AuthService.client.from('user_network_exceptions').upsert({'user_id':userId,'allow_vpn':vpn,'allow_monitor_apps':monitor,'updated_at':DateTime.now().toUtc().toIso8601String()});
    if(context.mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم حفظ استثناءات الحساب')));
    unawaited(NetworkProtectionController.instance.refresh(force:true));
  }catch(_){if(context.mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر حفظ أو تحميل استثناءات الحساب')));}
}
