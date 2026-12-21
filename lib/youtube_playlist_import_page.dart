import 'package:flutter/material.dart';
import 'admin_auth_service.dart';
import 'sham_youtube_video.dart';

class YoutubePlaylistImportPage extends StatefulWidget {
  const YoutubePlaylistImportPage({super.key});
  @override
  State<YoutubePlaylistImportPage> createState()=>_YoutubePlaylistImportPageState();
}
class _YoutubePlaylistImportPageState extends State<YoutubePlaylistImportPage> {
  final _url=TextEditingController(), _title=TextEditingController(), _package=TextEditingController();
  final _selected=<String>{};
  final _items=<Map<String,dynamic>>[];
  String? _playlist, _poster;
  String _kind='series', _status='';
  bool _busy=false;
  @override
  void dispose(){_url.dispose();_title.dispose();_package.dispose();super.dispose();}
  Future<void> _fetch() async {
    if(_busy)return;
    final id=youtubePlaylistId(_url.text);
    if(id==null){setState(()=>_status='ألصق رابط قائمة تشغيل YouTube صالح');return;}
    setState((){
      _busy=true;_playlist=null;_items.clear();_selected.clear();
      _status='جاري جلب المقاطع…';
    });
    try{
      String? next;
      final tokens=<String>{};
      final found=<String>{};
      Map<String,dynamic>? meta;
      final gathered=<Map<String,dynamic>>[];
      int skipped=0;
      do {
        final result=await AuthService.client.functions.invoke('sham-youtube-playlist',
          body:{'playlist_id':id,if(next!=null)'page_token':next});
        if(result.status!=200 || result.data is! Map)throw StateError('تعذر قراءة قائمة التشغيل');
        final data=Map<String,dynamic>.from(result.data as Map);
        if(data['playlist'] is Map)meta=Map<String,dynamic>.from(data['playlist'] as Map);
        for(final row in (data['items'] as List)){
          final item=Map<String,dynamic>.from(row as Map);
          if(found.add(item['video_id'].toString()))gathered.add(item);
        }
        skipped+=(data['skipped'] as num?)?.toInt()??0;
        next=data['next_page_token']?.toString();
        if(next!=null && !tokens.add(next))throw StateError('تكرار صفحة الجلب');
        if(!mounted)return;
        setState(()=>_status='تم فحص '+(gathered.length+skipped).toString()+' مقطع');
      }while(next!=null && next.isNotEmpty);
      if(!mounted)return;
      final details=meta;
      if(details==null)throw StateError('لا توجد معلومات للقائمة');
      gathered.sort((a,b)=>(a['position'] as num).compareTo(b['position'] as num));
      setState((){
        _playlist=id;_poster=details['thumbnail']?.toString();
        _title.text=details['title']?.toString()??id;_package.text=_title.text;
        _items.addAll(gathered);_selected.addAll(found);
        _status=_items.length.toString()+' مقطع متاح • $skipped غير متاح أو غير مناسب للتضمين';
      });
    }catch(_){
      if(mounted)setState(()=>_status='تعذر جلب القائمة. تحقق من الرابط ومفتاح الخدمة وحصة YouTube ثم أعد المحاولة.');
    }finally{if(mounted)setState(()=>_busy=false);}
  }

  Future<void> _import() async{
    if(_busy||_playlist==null||_selected.isEmpty||_title.text.trim().isEmpty||_package.text.trim().isEmpty)return;
    final picked=_items.where((row)=>_selected.contains(row['video_id'])).toList();
    final confirmed=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
      title:const Text('استيراد قائمة YouTube'),
      content:Text('إضافة '+picked.length.toString()+' مقطع إلى '+(_kind=='series'?'مسلسل':'باقة قنوات')+'؟'),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('استيراد'))],
    ));
    if(confirmed!=true||!mounted)return;
    setState(()=>_busy=true);
    int created=0,existing=0,saved=0;
    try{
      for(var i=0;i<picked.length;i+=50){
        final end=i+50<picked.length?i+50:picked.length;
        final result=await AuthService.client.rpc('sham_import_youtube_playlist',params:{
          'p_playlist':_playlist,'p_title':_title.text.trim(),'p_thumbnail':_poster??'',
          'p_kind':_kind,'p_package':_package.text.trim(),'p_items':picked.sublist(i,end),
        });
        final data=Map<String,dynamic>.from(result as Map);
        created+=(data['created'] as num).toInt();existing+=(data['existing'] as num).toInt();saved=end;
        if(!mounted)return;
        setState(()=>_status='حفظ $saved من '+picked.length.toString()+' • جديد $created • موجود $existing');
      }
      if(mounted)setState(()=>_status='اكتمل الاستيراد • جديد $created • موجود $existing');
    }catch(_){
      if(mounted)setState(()=>_status='تعذر إكمال الحفظ بعد $saved مقطع. أعد الاستيراد دون تكرار المحفوظ.');
    }finally{if(mounted)setState(()=>_busy=false);}
  }

  @override
  Widget build(BuildContext context)=>Scaffold(
    appBar:AppBar(title:const Text('استيراد قائمة YouTube')),
    body:SafeArea(child:Column(children:[
      Padding(padding:const EdgeInsets.all(12),child:Column(children:[
        Row(children:[
          Expanded(child:TextField(controller:_url,enabled:!_busy,keyboardType:TextInputType.url,
            decoration:const InputDecoration(labelText:'رابط Playlist'))),
          IconButton(onPressed:_busy?null:_fetch,icon:const Icon(Icons.search),tooltip:'جلب القائمة'),
        ]),
        if(_playlist!=null) ...[
          SegmentedButton<String>(segments:const [
            ButtonSegment(value:'series',label:Text('مسلسل وحلقات')),
            ButtonSegment(value:'channel',label:Text('باقة قنوات')),
          ],selected:{_kind},onSelectionChanged:_busy?null:(s)=>setState(()=>_kind=s.first)),
          TextField(controller:_title,enabled:!_busy,decoration:const InputDecoration(labelText:'اسم المحتوى')),
          TextField(controller:_package,enabled:!_busy,decoration:const InputDecoration(labelText:'اسم الباقة (موجودة أو جديدة)')),
        ],
        Text(_status,textAlign:TextAlign.center),
        if(_busy)const LinearProgressIndicator(),
        if(_items.isNotEmpty)Row(children:[
          TextButton(onPressed:_busy?null:()=>setState(()=>_selected.addAll(_items.map((r)=>r['video_id'].toString()))),child:const Text('تحديد الكل')),
          TextButton(onPressed:_busy?null:()=>setState(_selected.clear),child:const Text('إلغاء التحديد')),
          const Spacer(),Text(_selected.length.toString()+' / '+_items.length.toString()),
        ]),
      ])),
      Expanded(child:ListView.builder(itemCount:_items.length,itemBuilder:(context,i){
        final row=_items[i], id=row['video_id'].toString(), picture=row['thumbnail']?.toString()??'';
        return CheckboxListTile(
          key:ValueKey(id),value:_selected.contains(id),
          onChanged:_busy?null:(v)=>setState(()=>v==true?_selected.add(id):_selected.remove(id)),
          title:Text(row['title'].toString(),maxLines:2,overflow:TextOverflow.ellipsis),
          subtitle:Text(((row['position'] as num).toInt()+1).toString()),
          secondary:picture.isEmpty?const Icon(Icons.play_circle_outline):
            Image.network(picture,width:68,height:42,fit:BoxFit.contain,errorBuilder:(_,__,___)=>const Icon(Icons.play_circle_outline)),
        );
      })),
      if(_playlist!=null)Padding(padding:const EdgeInsets.all(10),child:FilledButton.icon(
        onPressed:_busy||_selected.isEmpty?null:_import,icon:const Icon(Icons.download),label:Text('استيراد '+_selected.length.toString()+' مقطع'),
      )),
    ])),
  );
}
