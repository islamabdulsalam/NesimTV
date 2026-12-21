import 'package:flutter/material.dart';

/// Parse an HTTP request without rewriting its path or query. The HTTP version
/// in a request line does not indicate its scheme, so let the admin choose.
Map<String, dynamic> parseLiveHttpRequest(String raw, {String scheme = 'https'}) {
  final lines = raw.trim().split(RegExp(r'\r?\n'));
  // A full copied URL followed by header lines is also accepted.
  if (RegExp(r'^https?://\S+$', caseSensitive: false).hasMatch(lines.first.trim())) {
    lines[0] = 'GET ${lines.first.trim()} HTTP/1.1';
  }
  final request = RegExp(r'^GET\s+(\S+)\s+HTTP/\d(?:\.\d)?$', caseSensitive: false).firstMatch(lines.first.trim());
  if (request == null || !['http','https'].contains(scheme)) throw const FormatException('طلب GET غير صالح');
  final headers = <String,String>{};
  for (final line in lines.skip(1)) {
    if (line.trim().isEmpty) continue;
    final pos = line.indexOf(':');
    if (pos <= 0) throw const FormatException('ترويسة غير صالحة');
    final key = line.substring(0,pos).trim();
    final val = line.substring(pos+1).trim();
    if (!RegExp(r"^[A-Za-z0-9!#$%&'*+.^_`|~-]+$").hasMatch(key)) throw const FormatException('ترويسة غير صالحة');
    if (val.isNotEmpty) headers[key.toLowerCase()] = val;
  }
  final target = request.group(1)!;
  final host = headers.remove('host');
  final url = target.startsWith('/') ? '$scheme://${host ?? ''}$target' : target;
  final uri = Uri.tryParse(url);
  if (uri == null || !['http','https'].contains(uri.scheme.toLowerCase()) || uri.host.isEmpty || uri.userInfo.isNotEmpty || (target.startsWith('/') && (host == null || host.contains('/') || RegExp(r'\s').hasMatch(host)))) throw const FormatException('الرابط أو Host غير صالح');
  final fields = <String,dynamic>{'stream_url':url};
  for (final entry in {'user-agent':'user_agent','referer':'referer','origin':'origin','cookie':'cookie'}.entries) {
    final val = headers.remove(entry.key);
    if (val != null) fields[entry.value] = val;
  }
  // The HTTP engine sets these transport headers itself.
  headers.removeWhere((key,_) => ['host','connection','content-length','accept-encoding','transfer-encoding','keep-alive','upgrade','te','trailer'].contains(key) || key.startsWith('proxy-') || key.startsWith('x-forwarded-') || key == 'forwarded');
  fields['request_headers'] = headers;
  return fields;
}

String liveHeaderText(Object? headers) => headers is Map
  ? headers.entries.map((e) => '${e.key}: ${e.value}').join('\n') : '';

Future<Map<String,dynamic>?> pasteLiveHttpRequest(BuildContext context, {String initialScheme = 'https'}) async {
  final controller = TextEditingController();
  var scheme = initialScheme == 'http' ? 'http' : 'https';
  String? error;
  final result = await showDialog<Map<String,dynamic>>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,refresh)=>AlertDialog(
    title:const Text('لصق معلومات السيرفر'),
    content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
      DropdownButtonFormField<String>(value:scheme,decoration:const InputDecoration(labelText:'بروتوكول الرابط النسبي'),items:const [DropdownMenuItem(value:'https',child:Text('HTTPS')),DropdownMenuItem(value:'http',child:Text('HTTP'))],onChanged:(v)=>refresh(()=>scheme=v??'https')),
      TextField(controller:controller,minLines:5,maxLines:12,textDirection:TextDirection.ltr,decoration:InputDecoration(hintText:'GET /... HTTP/1.1',errorText:error)),
    ])),actions:[
      TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إلغاء')),
      FilledButton(onPressed:(){try{Navigator.pop(ctx,parseLiveHttpRequest(controller.text,scheme:scheme));}on FormatException catch(e){refresh(()=>error=e.message);}},child:const Text('توزيع المعلومات')),
    ])));
  controller.dispose();
  return result;
}
