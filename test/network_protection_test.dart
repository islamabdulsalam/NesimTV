import 'package:flutter_test/flutter_test.dart';
import '../lib/network_protection.dart';
void main(){
  final policy=NetworkProtectionPolicy.fromJson({'block_monitor_apps':true,'block_vpn':true,'blocked_packages':['com.reqable.android','unknown.app']});
  String? decide({bool monitor=false,bool vpn=false,bool allowMonitor=false,bool allowVpn=false})=>networkProtectionDecision(policy:policy,monitorInstalled:monitor,vpnActive:vpn,allowMonitor:allowMonitor,allowVpn:allowVpn);
  test('only declared scanner targets are accepted',()=>expect(policy.blockedPackages,{'com.reqable.android'}));
  test('VPN and scanner restrictions are independent',(){
    expect(decide(vpn:true),'vpn');
    expect(decide(monitor:true),'monitor');
    expect(decide(monitor:true,vpn:true,allowVpn:true),'monitor');
    expect(decide(monitor:true,vpn:true,allowMonitor:true),'vpn');
    expect(decide(monitor:true,vpn:true,allowMonitor:true,allowVpn:true),isNull);
    expect(decide(),isNull);
  });
  test('default disabled policy does not block',(){
    expect(networkProtectionDecision(policy:NetworkProtectionPolicy.fromJson(null),monitorInstalled:true,vpnActive:true,allowMonitor:false,allowVpn:false),isNull);
  });
}
