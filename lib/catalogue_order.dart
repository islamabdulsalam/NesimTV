import 'package:flutter/material.dart';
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
      .eq('package_id',id).eq('content_type','channel').order('sort_order').order('id').range(offset,offset+299);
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

Future<void> savePackageOrder(String kind,List<OrderRow> rows)async{
  final ok=await AuthService.client.rpc('sham_package_order',params:{
    'kind':kind,'ids':rows.map((r)=>r['id'].toString()).toList()});
  if(ok!=true)throw StateError('تعذر حفظ ترتيب الباقات');
}

Future<bool> editOrder(BuildContext context,String title,List<OrderRow> items,{String? packageId,String? kind})async{
  if(items.isEmpty)return false;
  return await showDialog<bool>(context:context,barrierDismissible:false,builder:(_)=>
    _OrderDialog(title,items.map((r)=>Map<String,dynamic>.from(r)).toList(),packageId,kind))??false;
}

class _OrderDialog extends StatefulWidget{
  final String title;
  final List<OrderRow> rows;
  final String? packageId,kind;
  const _OrderDialog(this.title,this.rows,this.packageId,this.kind);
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
      if(widget.packageId==null){
        await savePackageOrder(widget.kind!,rows);
      }else{
        final ok=await AuthService.client.rpc('reorder_channel_package_items',params:{
          'p_package_id':widget.packageId,'p_item_ids':rows.map((r)=>r['link_id'].toString()).toList()});
        if(ok!=true)throw StateError('تعذر حفظ الترتيب');
      }
      if(mounted)Navigator.pop(context,true);
    }catch(_){if(mounted)setState((){busy=false;error='تعذر الحفظ. تأكد من الاتصال أو أعد فتح القائمة إذا تغيّر محتواها.';});}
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
    ])))));
}
