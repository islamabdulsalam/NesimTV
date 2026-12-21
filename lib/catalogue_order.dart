import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient, PostgrestException;
import 'admin_auth_service.dart' show AuthService;

typedef OrderRow=Map<String,dynamic>;

void moveToPosition(List<OrderRow> rows,int from,int to){
  if(from<0||from>=rows.length||to<0||to>=rows.length)return;
  rows.insert(to,rows.removeAt(from));
  for(var i=0;i<rows.length;i++){rows[i]['sort_order']=i+1;}
}

Future<List<OrderRow>> packageChannels(String id)async{
  final links=<OrderRow>[];
  for(var offset=0;;){
    final batch=await AuthService.client.from('content_package_items').select('id,content_id,sort_order')
      .eq('package_id',id).eq('content_type','channel').order('sort_order', ascending: true).order('id', ascending: true).range(offset,offset+299);
    if(batch.isEmpty)break;
    links.addAll(batch);offset+=batch.length;
  }
  final lookup=<String,OrderRow>{};
  for(var i=0;i<links.length;i+=60){
    final ids=links.skip(i).take(60).map((r)=>r['content_id'].toString()).toList();
    final rows=await AuthService.client.from('channels').select('id,name,stream_url').inFilter('id',ids);
    for(final row in rows){lookup[row['id'].toString()]=row;}
  }
  return [for(final link in links){
    'name':'قناة غير متاحة',...?lookup[link['content_id'].toString()],
    'id':link['content_id'],'link_id':link['id'],'sort_order':link['sort_order']
  }];
}

/// Always read every package in its own section, including empty packages.
Future<List<OrderRow>> loadOrderedPackages(String kind, {SupabaseClient? client}) async {
  final result = <OrderRow>[];
  for (var offset = 0;;) {
    final page = await (client ?? AuthService.client).from('content_packages')
        .select('id,name,content_type,sort_order,created_at')
        .eq('content_type', kind).order('sort_order', ascending: true)
        .order('created_at', ascending: true).order('id', ascending: true).range(offset, offset + 299);
    if (page.isEmpty) return result;
    result.addAll(page.map((row) => Map<String, dynamic>.from(row)));
    offset += page.length;
  }
}

bool matchesPackageOrder(List<OrderRow> expected, List<OrderRow> saved) {
  if (expected.length != saved.length) return false;
  for (var i = 0; i < expected.length; i++) {
    if (expected[i]['id'].toString() != saved[i]['id'].toString() ||
        saved[i]['sort_order'] != i + 1) return false;
  }
  return true;
}

Future<void> savePackageOrder(String kind,List<OrderRow> rows,{SupabaseClient? client})async{
  final ok=await (client ?? AuthService.client).rpc('sham_package_order',params:{
    'kind':kind,'ids':rows.map((r)=>r['id'].toString()).toList()});
  if(ok!=true)throw StateError('تعذر حفظ ترتيب الباقات');
  final saved = await loadOrderedPackages(kind,client:client);
  if (!matchesPackageOrder(rows, saved)) {
    throw StateError('ترتيب الباقات المحفوظ لا يطابق الترتيب المطلوب');
  }
}

/// All administration and playback entry points use the channel-order dialog.
Future<List<OrderRow>?> editPackageOrder(
    BuildContext context, String kind, String title) async {
  if (!AuthService.isAdmin) return null;
  final rows = await loadOrderedPackages(kind);
  if (!context.mounted || rows.isEmpty) return null;
  if (!await editOrder(context, title, rows, kind: kind)) return null;
  return loadOrderedPackages(kind);
}

Future<bool> editOrder(BuildContext context,String title,List<OrderRow> items,{
  String? packageId,String? kind,
  Future<void> Function(List<OrderRow>)? persist,
})async{
  if(items.isEmpty)return false;
  return await showDialog<bool>(context:context,barrierDismissible:false,builder:(_)=>
    _OrderDialog(title,items.map((r)=>Map<String,dynamic>.from(r)).toList(),packageId,kind,persist))??false;
}

class _OrderDialog extends StatefulWidget{
  final String title;
  final List<OrderRow> rows;
  final String? packageId,kind;
  final Future<void> Function(List<OrderRow>)? persist;
  const _OrderDialog(this.title,this.rows,this.packageId,this.kind,this.persist);
  @override
  State<_OrderDialog> createState()=>_OrderState();
}

class _OrderState extends State<_OrderDialog>{
  bool busy=false;
  String? error;
  List<OrderRow> get rows=>widget.rows;
  Future<void> number(int i)async{
    var value=i+1;
    final n=await showDialog<int>(context:context,builder:(c)=>AlertDialog(
      title:Text(rows[i]['name'].toString()),scrollable:true,
      content:TextFormField(initialValue:'$value',autofocus:true,keyboardType:TextInputType.number,
        decoration:InputDecoration(labelText:'رقم الترتيب من 1 إلى ${rows.length}'),
        onChanged:(s)=>value=int.tryParse(s.trim().replaceAllMapped(RegExp('[٠-٩۰-۹]'),(m)=>(m[0]!.codeUnitAt(0)&15).toString()))??0),
      actions:[TextButton(onPressed:()=>Navigator.pop(c),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(c,value),child:const Text('نقل'))]));
    if(!mounted||n==null)return;
    setState((){
      if(n<1||n>rows.length){error='اختر رقماً من 1 إلى ${rows.length}';return;}
      error=null;moveToPosition(rows,i,n-1);
    });
  }

  Future<void> save()async{
    if(busy)return;
    setState((){busy=true;error=null;});
    try{
      // Even saving an unchanged list normalizes legacy zero or duplicate positions.
      for (var i = 0; i < rows.length; i++) { rows[i]['sort_order'] = i + 1; }
      if (widget.persist != null) {
        await widget.persist!(rows);
      } else if(widget.packageId==null){
        await savePackageOrder(widget.kind!,rows);
      }else{
        final ok=await AuthService.client.rpc('reorder_channel_package_items',params:{
          'p_package_id':widget.packageId,'p_item_ids':rows.map((r)=>r['link_id'].toString()).toList()});
        if(ok!=true)throw StateError('تعذر حفظ الترتيب');
      }
      if(mounted)Navigator.pop(context,true);
    }catch(e){if(mounted)setState((){busy=false;error=e is StateError ? e.message.toString() : e is PostgrestException && e.message=='package_count_changed' ? 'تغيّر عدد الباقات. أعد فتح القائمة.' : e is PostgrestException && e.message=='admin_only' ? 'لا تملك صلاحية الترتيب.' : 'تعذر الحفظ. تحقق من الاتصال وأعد المحاولة.';});}
  }

  @override
  Widget build(BuildContext context)=>Directionality(textDirection:TextDirection.rtl,child:Dialog(
    insetPadding:const EdgeInsets.symmetric(horizontal:16,vertical:10),
    child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:520,maxHeight:640),child:Column(children:[
      ListTile(title:Text(widget.title,maxLines:1,overflow:TextOverflow.ellipsis),
        subtitle:Text(error??'اسحب من المقبض أو اضغط الرقم لنقل العنصر',style:TextStyle(color:error==null?null:Colors.red))),
      Expanded(child:ReorderableListView.builder(
        buildDefaultDragHandles:false,itemCount:rows.length,
        onReorder:(old,next){if(!busy)setState(()=>moveToPosition(rows,old,next>old?next-1:next));},
        itemBuilder:(_,i)=>ListTile(key:ValueKey(rows[i]['link_id']??rows[i]['id']),
          leading:OutlinedButton(onPressed:busy?null:()=>number(i),child:Text('${i+1}')),
          title:Text(rows[i]['name'].toString(),maxLines:2,overflow:TextOverflow.ellipsis),
          trailing:ReorderableDragStartListener(index:i,enabled:!busy,child:const Padding(
            padding:EdgeInsets.all(12),child:Icon(Icons.drag_handle)))))),
      if(busy)const LinearProgressIndicator(),
      Row(mainAxisAlignment:MainAxisAlignment.spaceEvenly,children:[
        TextButton(onPressed:busy?null:()=>Navigator.pop(context,false),child:const Text('إلغاء')),
        FilledButton.icon(onPressed:busy?null:save,icon:const Icon(Icons.save),label:const Text('حفظ الترتيب'))]),
      const SizedBox(height:8)
    ]))));
}

Future<List<OrderRow>> loadChannelServerOrder(String channelId, {SupabaseClient? client}) async {
  final rows=<OrderRow>[];
  for(var offset=0;;) {
    final batch=await (client??AuthService.client).from('playback_servers')
      .select('id,server_name,sort_order').eq('channel_id',channelId)
      .order('sort_order',ascending:true).order('id').range(offset,offset+299);
    if(batch.isEmpty) return rows;
    for(final row in batch) {
      rows.add({...row,'name': (row['server_name']?.toString().trim().isNotEmpty ?? false)
          ? row['server_name'].toString() : 'S${rows.length+1}'});
    }
    offset+=batch.length;
  }
}

Future<bool> editChannelServerOrder(BuildContext context,String channelId) async {
  if(!AuthService.isAdmin) return false;
  final rows=await loadChannelServerOrder(channelId);
  if(!context.mounted || rows.isEmpty) return false;
  return editOrder(context,'ترتيب السيرفرات',rows,persist:(ordered) async {
    final ok=await AuthService.client.rpc('sham_reorder_channel_servers',params:{
      'p_channel':channelId,'p_ids':ordered.map((row)=>row['id'].toString()).toList(),
    });
    if(ok!=true) throw StateError('تعذر حفظ ترتيب السيرفرات');
    if(!matchesPackageOrder(ordered,await loadChannelServerOrder(channelId))) {
      throw StateError('تغيّر ترتيب السيرفرات المحفوظ، أعد فتح القائمة');
    }
  });
}
