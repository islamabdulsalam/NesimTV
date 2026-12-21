import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

String? youtubeVideoId(String raw) {
  final u=Uri.tryParse(raw.trim());
  if(u==null || !{'https','http'}.contains(u.scheme) || u.userInfo.isNotEmpty) return null;
  final host=u.host.toLowerCase();
  String? id;
  if(host=='youtu.be' && u.pathSegments.isNotEmpty) {
    id=u.pathSegments.first;
  } else if({'youtube.com','www.youtube.com','m.youtube.com','youtube-nocookie.com','www.youtube-nocookie.com'}.contains(host)) {
    if(u.path=='/watch') id=u.queryParameters['v'];
    if(u.pathSegments.length==2 && {'live','embed','shorts','v'}.contains(u.pathSegments.first)) id=u.pathSegments[1];
  }
  return id!=null && RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(id)?id:null;
}

String? youtubePlaylistId(String raw) {
  final u=Uri.tryParse(raw.trim());
  if(u==null || !{'https','http'}.contains(u.scheme) || u.userInfo.isNotEmpty ||
      !{'youtube.com','www.youtube.com','m.youtube.com','youtu.be'}.contains(u.host.toLowerCase())) return null;
  final id=u.queryParameters['list'];
  return id!=null && RegExp(r'^[A-Za-z0-9_-]{1,150}$').hasMatch(id) && !{'WL','HL'}.contains(id)?id:null;
}

/// Official YouTube IFrame API: no media URL extraction, no custom overlays.
class ShamYoutubeVideo extends StatefulWidget {
  final String videoId;
  final VoidCallback onFailed, onReady;
  const ShamYoutubeVideo({super.key,required this.videoId,required this.onFailed,required this.onReady});
  @override
  State<ShamYoutubeVideo> createState()=>_ShamYoutubeVideoState();
}

class _ShamYoutubeVideoState extends State<ShamYoutubeVideo> {
  late final WebViewController _controller;
  bool _failed=false;
  void _fail(){
    if(!mounted||_failed)return;
    _failed=true;
    widget.onFailed();
  }
  @override
  void initState(){
    super.initState();
    _controller=WebViewController();
    _load();
  }
  Future<void> _load() async {
    try{
      final app=await PackageInfo.fromPlatform();
      if(!mounted)return;
      final base='https://' + app.packageName;
      await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      await _controller.setBackgroundColor(Colors.black);
      await _controller.addJavaScriptChannel('ShamYoutube',onMessageReceived:(message){
        if(message.message.startsWith('error:')) _fail();
        if(message.message=='ready' && mounted && !_failed) widget.onReady();
      });
      await _controller.setNavigationDelegate(NavigationDelegate(
        onNavigationRequest:(request){
          if(!request.isMainFrame)return NavigationDecision.navigate;
          final url=Uri.tryParse(request.url);
          return url?.host==app.packageName || request.url=='about:blank'
              ? NavigationDecision.navigate : NavigationDecision.prevent;
        },
        onWebResourceError:(error){if(error.isForMainFrame==true)_fail();},
      ));
      final platform=_controller.platform;
      if(platform is AndroidWebViewController) {
        await platform.setMediaPlaybackRequiresUserGesture(false);
      }
      final id=jsonEncode(widget.videoId);
      final origin=jsonEncode(base);
      await _controller.loadHtmlString('''
<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
<style>html,body,#player{margin:0;width:100%;height:100%;background:#000;overflow:hidden}</style></head>
<body><div id="player"></div>
<script>
let ready=false;
function failed(code){ShamYoutube.postMessage("error:"+code);}
function onYouTubeIframeAPIReady(){
  new YT.Player("player", {host:"https://www.youtube-nocookie.com",width:"100%",height:"100%",videoId:$id,
    playerVars:{origin:$origin,playsinline:1,autoplay:1,controls:1,rel:0},
    events:{onReady:function(){ready=true;ShamYoutube.postMessage('ready');},onError:function(e){failed(e.data);}}});
}
setTimeout(function(){if(!ready)failed("timeout");},20000);
</script><script src="https://www.youtube.com/iframe_api"></script></body></html>
''',baseUrl:base);
    }catch(_){_fail();}
  }
  @override
  Widget build(BuildContext context)=>WebViewWidget(controller:_controller);
}
