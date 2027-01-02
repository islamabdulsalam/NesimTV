import 'live_request_parser.dart';
import 'direct_packages.dart';
import 'package_source_linking_page.dart';
import 'live_audio_url.dart';
import 'catalogue_order.dart';
import 'live_name_format.dart';
import 'package:flutter/material.dart';

import 'admin_auth_service.dart' show AuthService;
import 'app_theme.dart';

Color get packageBg => AppTheme.background;
Color get packageGold => AppTheme.primary;
Color get packagePanel => AppTheme.panel;


/// Keep the order and title on their own row. Action buttons use the full
/// card width, so narrow portrait screens never compress the Arabic title.
class AdminPackageCard extends StatelessWidget {
  final String name;
  final int position;
  final VoidCallback onOrder;
  final VoidCallback? onTap;
  final List<Widget> actions;
  const AdminPackageCard({super.key,required this.name,required this.position,
    required this.onOrder,this.onTap,required this.actions});

  @override
  Widget build(BuildContext context) => Card(
    color: packagePanel,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          onTap: onTap,
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          leading: OutlinedButton(
            onPressed: onOrder,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(44,42),
              padding: const EdgeInsets.symmetric(horizontal:8),
            ),
            child: Text('${position}'),
          ),
          title: Text(name, maxLines: 2, overflow: TextOverflow.ellipsis,
            style: TextStyle(color:AppTheme.text,fontWeight:FontWeight.bold)),
          subtitle: Text('الترتيب: $position',style:TextStyle(color:AppTheme.secondaryText)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(8,0,8,6),
          child: Wrap(alignment:WrapAlignment.start,spacing:2,runSpacing:2,children:actions),
        ),
      ],
    ),
  );
}

class AdminPackagesPage extends StatefulWidget {
  final Future<void> Function(String) createChannel;
  final String contentType;
  final String title;

  const AdminPackagesPage({
    super.key,
    required this.createChannel,
    required this.contentType,
    required this.title,
  });

  @override
  State<AdminPackagesPage> createState() => _AdminPackagesPageState();
}

class _AdminPackagesPageState extends State<AdminPackagesPage> {
  bool loading = true;
  String? error;
  List<Map<String, dynamic>> packages = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      packages = await loadOrderedPackages(widget.contentType);
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _reorderPackages() async {
    if (loading || !AuthService.isAdmin) return;
    try {
      final saved = await editPackageOrder(context, widget.contentType,
          'ترتيب باقات ${widget.title}');
      if (saved == null || !mounted) return;
      setState(() => packages = saved);
      _message('تم حفظ ترتيب الباقات');
    } catch (e) {
      if (mounted) _message('تعذر ترتيب الباقات: $e', isError: true);
    }
  }

  Future<void> _editPackage({Map<String, dynamic>? existing}) async {
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _PackageEditorDialog(
        initialName: existing?['name']?.toString() ?? '',
        initialOrder:
            existing == null ? '${packages.length + 1}' :
              '${packages.indexWhere((p) => p['id'] == existing['id']) + 1}',
        isEditing: existing != null,
        fallbackOrder: packages.length + 1,
      ),
    );
    if (!mounted || result == null) return;

    try {
      final updated=packages.map((p)=>Map<String,dynamic>.from(p)).toList();
      var from=updated.indexWhere((p)=>p['id']==existing?['id']);
      if(existing==null){
        final inserted=await AuthService.client.from('content_packages').insert({
          'name':result['name'],'content_type':widget.contentType,'sort_order':updated.length+1
        }).select('id,name,sort_order').single();
        updated.add(inserted);from=updated.length-1;
        if (!mounted) return;
        await _load();
        if (mounted) _message('تمت إضافة الباقة في آخر القائمة');
        return;
      }else{
        await AuthService.client.from('content_packages').update({'name':result['name']}).eq('id',existing['id']);
      }
      final dest=((int.tryParse(result['sort_order'].toString())??1)-1).clamp(0,updated.length-1).toInt();
      moveToPosition(updated,from,dest);
      await savePackageOrder(widget.contentType,updated);
      if (!mounted) return;
      await _load();
      if (mounted) {
        _message(existing == null ? 'تمت إضافة الباقة' : 'تم تعديل الباقة');
      }
    } catch (e) {
      if (mounted) _message('تعذر حفظ الباقة: $e', isError: true);
    }
  }

  Future<void> _managePackageContent(Map<String, dynamic> item) async {
    final packageId = item['id']?.toString() ?? '';
    final packageName = item['name']?.toString() ?? '';
    if (packageId.isEmpty) return;

    final action = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: packagePanel,
        title: Text('إدارة محتوى الباقة', style: TextStyle(color: packageGold)),
        content: Text('اختر العملية المطلوبة لباقة «$packageName».',
            style: TextStyle(color: AppTheme.secondaryText)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, 'cancel'),
              child: Text('إلغاء', style: TextStyle(color: AppTheme.secondaryText))),
          TextButton(onPressed: () => Navigator.pop(dialogContext, 'clean'),
              child: const Text('تنظيف الباقة', style: TextStyle(color: Colors.orangeAccent))),
          TextButton(onPressed: () => Navigator.pop(dialogContext, 'delete'),
              child: const Text('حذف المحتوى من التطبيق', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (action == null || action == 'cancel') return;

    try {
      final rows = await AuthService.client.from('content_package_items')
          .select('content_id').eq('package_id', packageId)
          .eq('content_type', widget.contentType);
      final ids = rows.map((row) => row['content_id']?.toString() ?? '')
          .where((id) => id.isNotEmpty).toSet().toList();

      if (action == 'clean') {
        await AuthService.client.from('content_package_items').delete()
            .eq('package_id', packageId);
        if (mounted) _message('تم تنظيف الباقة من ${ids.length} عنصر، والمحتوى بقي في التطبيق');
        return;
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: packagePanel,
          title: const Text('تأكيد الحذف النهائي', style: TextStyle(color: Colors.redAccent)),
          content: Text(
            'سيتم حذف ${ids.length} عنصر من التطبيق نهائياً، وليس من هذه الباقة فقط. وستُزال ارتباطاتها من جميع الباقات. لا يمكن التراجع عن هذا الإجراء.',
            style: TextStyle(color: AppTheme.secondaryText)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false),
                child: Text('رجوع', style: TextStyle(color: AppTheme.secondaryText))),
            TextButton(onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('حذف نهائي', style: TextStyle(color: Colors.redAccent))),
          ],
        ),
      );
      if (confirmed != true || ids.isEmpty) return;

      final table = switch (widget.contentType) {
        'movie' => 'movies',
        'series' => 'series',
        'channel' => 'channels',
        _ => '',
      };
      if (table.isEmpty) throw Exception('نوع المحتوى غير معروف');

      for (var i = 0; i < ids.length; i += 50) {
        final batch = ids.skip(i).take(50).toList();
        await AuthService.client.from(table).delete().inFilter('id', batch);
      }
      if (mounted) _message('تم حذف ${ids.length} عنصر من التطبيق وإزالة ارتباطاتها من الباقات');
    } catch (e) {
      if (mounted) _message('تعذر تنفيذ العملية: $e', isError: true);
    }
  }

  Future<void> _reorderPackageContent(Map<String,dynamic> item)async{
    try{
      final id=item['id'].toString();
      final rows=await packageChannels(id);
      if(!mounted)return;
      if(rows.isEmpty){_message('لا توجد قنوات لترتيبها');return;}
      if(await editOrder(context,'ترتيب قنوات ${item['name']}',rows,packageId:id)&&mounted)_message('تم حفظ الترتيب');
    }catch(e){if(mounted)_message('تعذر تحميل القنوات: $e',isError:true);}
  }

  Future<void> _deletePackage(Map<String, dynamic> item) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: packagePanel,
        title: Text('حذف الباقة؟', style: TextStyle(color: packageGold)),
        content: Text('سيتم حذف باقة «${item['name']}» وإزالة ارتباطاتها. تُحذف قنوات Xtream الخاصة بها فقط إذا لم تكن مرتبطة بباقات أخرى أو بسيرفرات يدوية.',
            style: TextStyle(color: AppTheme.secondaryText)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false),
              child: Text('إلغاء', style: TextStyle(color: AppTheme.secondaryText))),
          TextButton(onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('حذف', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (yes != true) return;
    try {
      await AuthService.client.from('content_packages').delete()
          .eq('id', item['id'].toString());
      await _load();
      if (mounted) _message('تم حذف الباقة');
    } catch (e) {
      if (mounted) _message('تعذر حذف الباقة: $e', isError: true);
    }
  }

  Future<void> _openChannelPackage(Map<String, dynamic> package) async {
    try {
      final channels=await packageChannels(package['id'].toString());
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor: packagePanel,
            title: Row(children:[Expanded(child:Text('قنوات باقة ${package['name'] ?? ''}', style: TextStyle(color: packageGold))),
              IconButton(tooltip:'ترتيب بالسحب أو الرقم',icon:const Icon(Icons.swap_vert),onPressed:()async{
                Navigator.pop(dialogContext);
                await _reorderPackageContent(package);
                if(mounted)await _openChannelPackage(package);
              })]),
            content: SizedBox(
              width: 520,
              height: 460,
              child: channels.isEmpty
                ? Center(child: Text('لا توجد قنوات ضمن هذه الباقة', style: TextStyle(color: AppTheme.secondaryText)))
                : ListView.builder(
                    itemCount: channels.length,
                    itemBuilder: (context, index) {
                      final channel = channels[index];
                      return Card(
                        color: packageBg,
                        child: ListTile(
                          title: Text(channel['name']?.toString() ?? 'قناة', style: TextStyle(color: AppTheme.text)),
                          subtitle: Text('ترتيب القناة: ${channel['sort_order'] ?? index + 1}', style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                          trailing: IconButton(
                            tooltip: 'تعديل سيرفرات القناة',
                            icon: Icon(Icons.edit_outlined, color: packageGold),
                            onPressed: () => _manageChannelServers(channel),
                          ),
                        ),
                      );
                    },
                  ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إغلاق')),
              FilledButton.icon(onPressed:()async{
                Navigator.pop(dialogContext);
                await widget.createChannel(package['id'].toString());
                if(mounted)await _openChannelPackage(package);
              },icon:const Icon(Icons.add_circle_outline),label:const Text('إضافة قناة جديدة')),
              if (widget.contentType == 'channel')
                FilledButton.icon(
                  onPressed: () async {
                    Navigator.pop(dialogContext);
                    await _addChannelToPackage(package);
                    if (mounted) await _openChannelPackage(package);
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('إضافة قناة'),
                ),
            ],
          ),
        ),
      );
    } catch (e) {
      if (mounted) _message('تعذر فتح قنوات الباقة: $e', isError: true);
    }
  }

  Future<bool> _addChannelToPackage(Map<String, dynamic> packageItem) async {
    final packageId = packageItem['id']?.toString() ?? '';
    if (packageId.isEmpty) return false;

    try {
      final existingLinks = await AuthService.client
          .from('content_package_items')
          .select('content_id,sort_order')
          .eq('package_id', packageId)
          .eq('content_type', 'channel')
          .order('sort_order', ascending: true)
          .order('id', ascending: true);
      final existingIds = existingLinks
          .map((row) => row['content_id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toSet();

      final available = <Map<String, dynamic>>[];
      for (var offset = 0;; offset += 500) {
        final page = await AuthService.client
            .from('channels')
            .select('id,name,logo_url')
            .order('name', ascending: true)
            .order('id', ascending: true)
            .range(offset, offset + 499);
        available.addAll(page
            .map((row) => Map<String, dynamic>.from(row))
            .where((channel) => !existingIds.contains(channel['id'].toString())));
        if (page.length < 500) break;
      }

      if (!mounted) return false;
      String searchTerm='';
      final selected = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            final query = searchTerm.trim().toLowerCase();
            final filtered = available.where((channel) =>
                (channel['name']?.toString() ?? '').toLowerCase().contains(query))
                .toList();
            return Directionality(
              textDirection: TextDirection.rtl,
              child: AlertDialog(
                backgroundColor: packagePanel,
                title: Text('إضافة قناة إلى ${packageItem['name'] ?? 'الباقة'}',
                    style: TextStyle(color: packageGold)),
                content: SizedBox(
                  width: 520,
                  height: 480,
                  child: Column(
                    children: [
                      TextField(
                        autofocus: false,
                        style: TextStyle(color: AppTheme.text),
                        decoration: InputDecoration(
                          hintText: 'ابحث عن اسم القناة',
                          prefixIcon: Icon(Icons.search, color: packageGold),
                        ),
                        onChanged: (value) => setDialogState(() { searchTerm=value; }),
                      ),
                      const SizedBox(height: 10),
                      Expanded(
                        child: filtered.isEmpty
                            ? Center(child: Text('لا توجد قنوات مطابقة',
                                style: TextStyle(color: AppTheme.secondaryText)))
                            : ListView.builder(
                                itemCount: filtered.length,
                                itemBuilder: (context, index) {
                                  final channel = filtered[index];
                                  return ListTile(
                                    key: ValueKey(channel['id']),
                                    title: Text(channel['name']?.toString() ?? 'قناة',
                                        style: TextStyle(color: AppTheme.text)),
                                    trailing: Icon(Icons.add_circle_outline,
                                        color: packageGold),
                                    onTap: () => Navigator.pop(dialogContext, channel),
                                  );
                                },
                              ),
                      ),
                    ],
                  ),
                ),
                actions: [
                  FilledButton.icon(onPressed:()=>Navigator.pop(dialogContext,<String,dynamic>{'createNew':true}),
                    icon:const Icon(Icons.add),label:const Text('إضافة قناة جديدة')),
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: Text('إلغاء',
                        style: TextStyle(color: AppTheme.secondaryText)),
                  ),
                ],
              ),
            );
          },
        ),
      );
      if (selected == null || !mounted) return false;
      if(selected['createNew']==true){
        await widget.createChannel(packageId);
        return true;
      }

      final channelId = selected['id'].toString();
      final duplicate = await AuthService.client
          .from('content_package_items')
          .select('id')
          .eq('package_id', packageId)
          .eq('content_type', 'channel')
          .eq('content_id', channelId)
          .limit(1);
      if (duplicate.isNotEmpty) {
        _message('هذه القناة موجودة مسبقاً في الباقة');
        return false;
      }

      final maxOrder = existingLinks.fold<int>(-1, (current, row) {
        final value = row['sort_order'];
        final order = value is num ? value.toInt() : int.tryParse('$value') ?? -1;
        return order > current ? order : current;
      });
      final inserted = await AuthService.client
          .from('content_package_items')
          .insert({
            'package_id': packageId,
            'content_type': 'channel',
            'content_id': channelId,
            'sort_order': maxOrder + 1,
          })
          .select('id,content_id,sort_order');
      if (inserted.length != 1) {
        throw Exception('لم يتم تأكيد إضافة القناة إلى الباقة');
      }
      if (mounted) _message('تمت إضافة قناة ${selected['name'] ?? ''} إلى الباقة');
      return true;
    } catch (e) {
      if (mounted) _message('تعذرت إضافة القناة إلى الباقة: $e', isError: true);
      return false;
    }
  }

  Future<void> _manageChannelServers(Map<String, dynamic> channel) async {
    final channelId = channel['id'].toString();
    List<Map<String, dynamic>> servers = [];
    Future<void> loadServers() async {
      final rows = await AuthService.client.from('playback_servers')
        .select('id,server_name,stream_url,audio_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers')
        .eq('channel_id', channelId)
        .order('sort_order', ascending: true);
      servers = rows.map((row) => Map<String, dynamic>.from(row)).toList();
    }
    try { await loadServers(); } catch (e) {
      if (mounted) _message('تعذر تحميل سيرفرات القناة: $e', isError: true);
      return;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor: packagePanel,
            title: Text('سيرفرات ${channel['name'] ?? 'القناة'}', style: TextStyle(color: packageGold)),
            content: SizedBox(
              width: 540,
              height: 460,
              child: servers.isEmpty
                ? Center(child: Text('لا توجد سيرفرات محفوظة لهذه القناة', style: TextStyle(color: AppTheme.secondaryText)))
                : ListView.builder(
                    itemCount: servers.length,
                    itemBuilder: (context, index) {
                      final server = servers[index];
                      return Card(
                        color: packageBg,
                        child: ListTile(
                          title: Text(server['server_name']?.toString().trim().isNotEmpty == true ? server['server_name'].toString() : 'S${(server['sort_order'] as num?)?.toInt() ?? index + 1}', style: TextStyle(color: AppTheme.text)),
                          subtitle: Text(server['stream_url']?.toString() ?? '', maxLines: 2, overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                          leading: Icon(server['is_active'] == true ? Icons.check_circle : Icons.pause_circle,
                            color: server['is_active'] == true ? Colors.green : Colors.orange),
                          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                            IconButton(icon: Icon(Icons.edit, color: packageGold),
                              onPressed: () async {
                                final saved = await _editChannelServer(channelId, existing: server);
                                if (saved != null) {
                                  final index = servers.indexWhere((row) => row['id'] == saved['id']);
                                  if (index >= 0) servers[index] = saved;
                                  servers.sort((a, b) =>
                                    ((a['sort_order'] as num?)?.toInt() ?? 0).compareTo(
                                      (b['sort_order'] as num?)?.toInt() ?? 0));
                                  setDialogState(() {});
                                }
                              }),
                            IconButton(icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                              onPressed: () async {
                                await AuthService.client.from('playback_servers').delete()
                                  .eq('id', server['id'].toString()).eq('channel_id', channelId);
                                await loadServers();
                                if (context.mounted) setDialogState(() {});
                              }),
                          ]),
                        ),
                      );
                    },
                  ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إغلاق')),
              if (servers.length > 1) TextButton.icon(icon: const Icon(Icons.reorder), label: const Text('ترتيب السيرفرات'), onPressed: () async {
                try { if(await editChannelServerOrder(dialogContext,channelId)){await loadServers();if(dialogContext.mounted)setDialogState((){});} }
                catch(e){_message('تعذر ترتيب السيرفرات: $e',isError:true);}
              }),
              FilledButton.icon(
                onPressed: () async {
                  final saved = await _editChannelServer(channelId);
                  if (saved != null) setDialogState(() {
                    servers.add(saved);
                    servers.sort((a, b) =>
                      ((a['sort_order'] as num?)?.toInt() ?? 0).compareTo(
                        (b['sort_order'] as num?)?.toInt() ?? 0));
                  });
                },
                icon: const Icon(Icons.add),
                label: const Text('إضافة سيرفر'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<Map<String, dynamic>?> _editChannelServer(
    String channelId, {Map<String, dynamic>? existing}
  ) async {
    var nextOrder = (existing?['sort_order'] as num?)?.toInt() ?? 0;
    if (existing == null) {
      final latest = await AuthService.client.from('playback_servers')
          .select('sort_order').eq('channel_id', channelId)
          .order('sort_order', ascending: false).limit(1);
      nextOrder = latest.isEmpty ? 1 :
          ((latest.first['sort_order'] as num?)?.toInt() ?? 0) + 1;
    } else if (nextOrder < 1) {
      nextOrder = 1;
    }
    final name = TextEditingController(text: existing?['server_name']?.toString() ?? '');
    final url = TextEditingController(text: existing?['stream_url']?.toString() ?? '');
    final audio = TextEditingController(text: existing?['audio_url']?.toString() ?? '');
    final order = TextEditingController(text: '$nextOrder');
    final userAgent = TextEditingController(text: existing?['user_agent']?.toString() ?? '');
    final referer = TextEditingController(text: existing?['referer']?.toString() ?? '');
    final origin = TextEditingController(text: existing?['origin']?.toString() ?? '');
    final cookie = TextEditingController(text: existing?['cookie']?.toString() ?? '');
    final drmKey = TextEditingController(text: existing?['drm_key']?.toString() ?? '');
    final licenseUrl = TextEditingController(text: existing?['license_url']?.toString() ?? '');
    final requestHeaders = existing?['request_headers'] is Map
        ? Map<String, dynamic>.from(existing!['request_headers'] as Map)
        : <String, dynamic>{};
    final headersText = TextEditingController(text: requestHeaders.entries.map((entry) => '${entry.key}: ${entry.value}').join('\n'));
    bool active = existing?['is_active'] != false;
    final data = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor: packagePanel,
            title: Text(existing == null ? 'إضافة سيرفر للقناة' : 'تعديل السيرفر', style: TextStyle(color: packageGold)),
            content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextButton.icon(icon: const Icon(Icons.content_paste), label: const Text('لصق معلومات السيرفر'), onPressed: () async {
                final parsed = await pasteLiveHttpRequest(context, initialScheme: Uri.tryParse(url.text)?.scheme ?? 'https');
                if (parsed == null) return;
                url.text = parsed['stream_url'] as String;
                if (parsed.containsKey('user_agent')) userAgent.text = parsed['user_agent'] as String;
                if (parsed.containsKey('referer')) referer.text = parsed['referer'] as String;
                if (parsed.containsKey('origin')) origin.text = parsed['origin'] as String;
                if (parsed.containsKey('cookie')) cookie.text = parsed['cookie'] as String;
                headersText.text = liveHeaderText(parsed['request_headers']);
              }),
              TextField(controller: name, decoration: const InputDecoration(labelText: 'اسم السيرفر (اختياري)')),
              TextField(controller: url, keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'رابط التشغيل')),
              TextField(controller: audio, keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'رابط الصوت المنفصل (اختياري)')),
              TextField(controller: order, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'رقم ترتيب السيرفر')),
              ExpansionTile(tilePadding: EdgeInsets.zero, title: const Text('معلومات السيرفر المتقدمة'), children: [
              TextField(controller: userAgent, decoration: const InputDecoration(labelText: 'User-Agent')),
              TextField(controller: referer, decoration: const InputDecoration(labelText: 'Referer')),
              TextField(controller: origin, decoration: const InputDecoration(labelText: 'Origin')),
              TextField(controller: cookie, maxLines: 2, decoration: const InputDecoration(labelText: 'Cookie')),
              TextField(controller: drmKey, decoration: const InputDecoration(labelText: 'DRM Key (اختياري)')),
              TextField(controller: licenseUrl, decoration: const InputDecoration(labelText: 'DRM License URL (اختياري)')),
              TextField(controller: headersText, minLines: 2, maxLines: 5, style: const TextStyle(fontFamily: 'monospace', fontSize: 11), decoration: const InputDecoration(labelText: 'Headers إضافية (سطر لكل ترويسة)')),
              ]),
              SwitchListTile(value: active, title: const Text('السيرفر فعال'),
                onChanged: (value) => setDialogState(() => active = value)),
            ])),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
              FilledButton(onPressed: () {
                final raw = url.text.trim();
                final cleaned = raw.replaceFirst(RegExp(r'[.]mp4#$', caseSensitive: false), '.mp4');
                final orderValue = int.tryParse(order.text.trim());
                if (liveAudioUrlError(audio.text) != null) { _message('رابط الصوت غير صالح', isError: true); return; }
                if (cleaned.isEmpty || orderValue == null || orderValue < 1) {
                  _message('أدخل رابطاً صحيحاً ورقم ترتيب يبدأ من 1', isError: true);
                  return;
                }
                requestHeaders.clear();
                for (final line in headersText.text.split(RegExp(r'\r?\n'))) {
                  final separator = line.indexOf(':');
                  if (separator <= 0) continue;
                  final key = line.substring(0, separator).trim();
                  final headerValue = line.substring(separator + 1).trim();
                  if (key.isNotEmpty && headerValue.isNotEmpty) requestHeaders[key] = headerValue;
                }
                Navigator.pop(dialogContext, {
                  'server_name': name.text.trim().isEmpty || name.text.trim() == 'سيرفر' || name.text.trim() == 'السيرفر' || name.text.trim().toLowerCase() == 'server' ? 'S$orderValue' : name.text.trim(),
                  'stream_url': cleaned,
              'audio_url': optionalLiveAudioUrl(audio.text),
                  'sort_order': orderValue,
                  'is_active': active,
                  'user_agent': userAgent.text.trim(),
                  'referer': referer.text.trim(),
                  'origin': origin.text.trim(),
                  'cookie': cookie.text.trim(),
                  'drm_key': drmKey.text.trim(),
                  'license_url': licenseUrl.text.trim(),
                  'request_headers': requestHeaders,
                });
              }, child: const Text('حفظ')),
            ],
          ),
        ),
      ),
    );
    name.dispose(); url.dispose(); order.dispose(); audio.dispose();
    userAgent.dispose(); referer.dispose(); origin.dispose(); cookie.dispose();
    drmKey.dispose(); licenseUrl.dispose(); headersText.dispose();
    if (data == null) return null;
    try {
      var duplicateOrderQuery = AuthService.client.from('playback_servers')
          .select('id').eq('channel_id', channelId)
          .eq('sort_order', data['sort_order']);
      if (existing != null) {
        duplicateOrderQuery = duplicateOrderQuery.neq('id', existing['id'].toString());
      }
      final duplicateOrder = await duplicateOrderQuery.maybeSingle();
      if (duplicateOrder != null) {
        _message('رقم ترتيب السيرفر مستخدم مسبقاً لهذه القناة', isError: true);
        return null;
      }
      if (existing == null) {
        final rows = await AuthService.client.from('playback_servers')
          .insert({...data, 'channel_id': channelId})
          .select('id,server_name,stream_url,audio_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers');
        return rows.isEmpty ? null : Map<String, dynamic>.from(rows.first);
      } else {
        final rows = await AuthService.client.from('playback_servers')
          .update(data).eq('id', existing['id'].toString()).eq('channel_id', channelId)
          .select('id,server_name,stream_url,audio_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers');
        return rows.isEmpty ? null : Map<String, dynamic>.from(rows.first);
      }
    } catch (e) {
      if (mounted) _message('تعذر حفظ السيرفر: $e', isError: true);
      return null;
    }
  }

  void _message(String value, {bool isError = false}) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(value),
      backgroundColor: isError ? Colors.red.shade800 : null,
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (!AuthService.isLoggedIn || !AuthService.isAdmin) {
      return Scaffold(
        backgroundColor: packageBg,
        body: Center(child: Text('ليس لديك صلاحية الوصول', style: TextStyle(color: AppTheme.text))),
      );
    }
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: packageBg,
        appBar: AppBar(
          backgroundColor: packageBg,
          title: Text('باقات ${widget.title}', style: TextStyle(color: packageGold)),
          actions: [IconButton(onPressed: loading ? null : _load, icon: Icon(Icons.refresh, color: packageGold))],
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(52),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
              child: SizedBox(width: double.infinity, child: OutlinedButton.icon(
                onPressed: loading || error != null || packages.isEmpty ? null : _reorderPackages,
                icon: Icon(Icons.swap_vert, color: packageGold),
                label: const Text('ترتيب الباقات بالسحب أو الرقم'),
              )),
            ),
          ),
        ),
        floatingActionButton: FloatingActionButton.extended(
          backgroundColor: packageGold,
          foregroundColor: AppTheme.text,
          onPressed: () => _editPackage(),
          icon: const Icon(Icons.add),
          label: const Text('إضافة باقة'),
        ),
        body: loading
            ? Center(child: CircularProgressIndicator(color: packageGold))
            : error != null
                ? Center(child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.redAccent)),
                      const SizedBox(height: 12),
                      FilledButton(onPressed: _load, child: const Text('إعادة المحاولة')),
                    ]),
                  ))
                : packages.isEmpty
                    ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.inventory_2_outlined, color: packageGold, size: 48),
                        const SizedBox(height: 12),
                        Text('لا توجد باقات بعد', style: TextStyle(color: AppTheme.secondaryText)),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: () => _editPackage(),
                          icon: const Icon(Icons.add),
                          label: const Text('إنشاء أول باقة'),
                          style: OutlinedButton.styleFrom(foregroundColor: packageGold),
                        ),
                      ]))
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(14, 14, 14, 90),
                        itemCount: packages.length,
                        itemBuilder: (context, index) {
                          final item = packages[index];
                          return AdminPackageCard(
                            name: item['name']?.toString() ?? 'باقة',
                            position: index + 1,
                            onOrder: _reorderPackages,
                            onTap: widget.contentType == 'channel'
                                ? () => _openChannelPackage(item) : null,
                            actions: [
                                if(widget.contentType!='channel')
                                  IconButton(
                                    tooltip:'ربط مصادر بالمحتوى الموجود',
                                    onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>PackageSourceLinkingPage(
                                      id:item['id'].toString(),name:item['name'].toString(),type:widget.contentType))),
                                    icon:Icon(Icons.hub_outlined,color:packageGold),
                                  ),
                                if(widget.contentType!='channel')
                                  IconButton(
                                    tooltip:'روابط الأقسام المباشرة',
                                    onPressed:()=>DirectPackageSettings.edit(context,item['id'].toString(),item['name'].toString()),
                                    icon:Icon(Icons.link,color:packageGold),
                                  ),
                                if (widget.contentType == 'channel')
                                  IconButton(
                                    tooltip: 'ترتيب قنوات الباقة',
                                    onPressed: () => _reorderPackageContent(item),
                                    icon: Icon(Icons.swap_vert, color: packageGold),
                                  ),
                                IconButton(
                                  tooltip: 'تنظيف الباقة أو حذف محتواها من التطبيق',
                                  onPressed: () => _managePackageContent(item),
                                  icon: const Icon(Icons.cleaning_services_outlined, color: Colors.orangeAccent),
                                ),
                                IconButton(onPressed: () => _editPackage(existing: item),
                                    icon: Icon(Icons.edit_outlined, color: packageGold)),
                                IconButton(onPressed: () => _deletePackage(item),
                                    icon: const Icon(Icons.delete_outline, color: Colors.redAccent)),
                            ],
                          );
                        },
                      ),
      ),
    );
  }
}


// آخر تعديل: ربط ألوان النصوص والأزرار والواجهات بإعدادات لوحة الإدارة | التاريخ: 2026-11-21 | الوقت: 22:05:00 بتوقيت تركيا

/// نافذة مستقلة تملك وحدها حقول الإدخال، حتى لا يتم التخلص من
/// TextEditingController قبل اكتمال خروج نافذة الحوار من شجرة الواجهات.
class _PackageEditorDialog extends StatefulWidget {
  final String initialName;
  final String initialOrder;
  final bool isEditing;
  final int fallbackOrder;

  const _PackageEditorDialog({
    required this.initialName,
    required this.initialOrder,
    required this.isEditing,
    required this.fallbackOrder,
  });

  @override
  State<_PackageEditorDialog> createState() => _PackageEditorDialogState();
}

class _PackageEditorDialogState extends State<_PackageEditorDialog> {
  late final TextEditingController _nameController;
  late final TextEditingController _orderController;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: uppercaseEnglishName(widget.initialName));
    _orderController = TextEditingController(text: widget.initialOrder);
  }

  @override
  void dispose() {
    _nameController.dispose();
    _orderController.dispose();
    super.dispose();
  }

  void _save() {
    final name = uppercaseEnglishName(_nameController.text.trim());
    if (name.isEmpty) return;
    Navigator.of(context).pop({
      'name': name,
      'sort_order':
          int.tryParse(_orderController.text.trim().replaceAllMapped(
            RegExp('[٠-٩۰-۹]'), (m) => (m[0]!.codeUnitAt(0) & 15).toString())) ?? widget.fallbackOrder,
    });
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        backgroundColor: packagePanel,
        title: Text(
          widget.isEditing ? 'تعديل الباقة' : 'إضافة باقة',
          style: TextStyle(color: packageGold),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _nameController,
              inputFormatters: const [UppercaseEnglishNameFormatter()],
              autofocus: true,
              style: TextStyle(color: AppTheme.text),
              decoration: InputDecoration(
                labelText: 'اسم الباقة',
                labelStyle: TextStyle(color: AppTheme.secondaryText),
              ),
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 12),
            if (widget.isEditing) TextField(
              controller: _orderController,
              keyboardType: TextInputType.number,
              style: TextStyle(color: AppTheme.text),
              decoration: InputDecoration(
                labelText: 'ترتيب الباقة',
                labelStyle: TextStyle(color: AppTheme.secondaryText),
              ),
              onSubmitted: (_) => _save(),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(
              'إلغاء',
              style: TextStyle(color: AppTheme.secondaryText),
            ),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: packageGold,
              foregroundColor: AppTheme.text,
            ),
            onPressed: _save,
            child: const Text('حفظ'),
          ),
        ],
      ),
    );
  }
}
