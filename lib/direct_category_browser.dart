import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'content_category_import_service.dart';

/// An optional, visible, user-operated browsing session. No challenge
/// automation, cookies, credentials or hidden playback requests are used.
class DirectCategoryBrowser extends StatefulWidget {
  final Uri page;
  final String type;
  const DirectCategoryBrowser({super.key,required this.page,required this.type});

  @override
  State<DirectCategoryBrowser> createState()=>_DirectCategoryBrowserState();
}
class _DirectCategoryBrowserState extends State<DirectCategoryBrowser>{
  late final WebViewController _controller;
  bool _reading=false;
  String? _error;

  @override
  void initState(){
    super.initState();
    _controller=WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(onNavigationRequest:(request){
        final u=Uri.tryParse(request.url);
        if(!request.isMainFrame)return NavigationDecision.navigate;
        if(u==null||u.scheme!='https'||u.host!=widget.page.host||u.userInfo.isNotEmpty||u.port!=443){
          return NavigationDecision.prevent;
        }
        return NavigationDecision.navigate;
      }))
      ..loadRequest(widget.page);
  }

  Future<void> _read()async{
    setState((){_reading=true;_error=null;});
    try{
      final current=Uri.tryParse(await _controller.currentUrl()??'');
      if(current==null||current.host!=widget.page.host||current.scheme!='https')throw const FormatException();
      final raw=await _controller.runJavaScriptReturningResult("""
        (() => {
          const links = Array.from(document.querySelectorAll('a[href]'))
            .filter(a => a.getClientRects().length && getComputedStyle(a).visibility !== 'hidden')
            .slice(0,2000).map(a => {
              const node = a.cloneNode(true);
              node.querySelectorAll('script,style,iframe,form,input,video,audio').forEach(n => n.remove());
              return node.outerHTML;
            });
          const title = document.createElement('title');
          title.textContent = document.title;
          return JSON.stringify(title.outerHTML + links.join(''));
        })()
      """);
      dynamic value=raw;
      for(var i=0;i<2&&value is String;i++){
        if(value.startsWith('<'))break;
        value=jsonDecode(value);
      }
      if(value is! String||value.length>ContentCategoryImportService.maxHtmlBytes)throw const FormatException();
      final result=ContentCategoryImportService.parseBrowsePage(current,value,type:widget.type);
      if(result.items.isEmpty)throw const FormatException();
      if(mounted)Navigator.pop(context,result);
    }catch(_){
      if(mounted)setState(()=>_error='لم تظهر بطاقات القسم بعد. أكمل التحقق في الموقع وحاول مجدداً.');
    }finally{
      if(mounted)setState(()=>_reading=false);
    }
  }

  @override
  Widget build(BuildContext context)=>Scaffold(
    appBar:AppBar(title:const Text('فتح القسم والتحقق')),
    body:Column(children:[
      const Padding(padding:EdgeInsets.all(8),child:Text('أكمل التحقق بنفسك إن طلبه الموقع، ثم اضغط عرض القسم.')),
      Expanded(child:WebViewWidget(controller:_controller)),
      if(_error!=null)Text(_error!,style:const TextStyle(color:Colors.redAccent)),
      SafeArea(child:FilledButton(onPressed:_reading?null:_read,child:Text(_reading?'جار قراءة القسم...':'عرض القسم')))
    ]),
  );
}
