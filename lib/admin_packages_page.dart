import 'package:flutter/material.dart';

import 'admin_auth_service.dart' show AuthService;
import 'app_theme.dart';

Color get packageBg => AppTheme.background;
Color get packageGold => AppTheme.primary;
Color get packagePanel => AppTheme.panel;

class AdminPackagesPage extends StatefulWidget {
  final String contentType;
  final String title;

  const AdminPackagesPage({
    super.key,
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
      final rows = await AuthService.client
          .from('content_packages')
          .select('id,name,content_type,sort_order,created_at')
          .eq('content_type', widget.contentType)
          .order('sort_order')
          .order('created_at');
      packages = rows.map((row) => Map<String, dynamic>.from(row)).toList();
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _editPackage({Map<String, dynamic>? existing}) async {
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _PackageEditorDialog(
        initialName: existing?['name']?.toString() ?? '',
        initialOrder:
            existing?['sort_order']?.toString() ?? '${packages.length + 1}',
        isEditing: existing != null,
        fallbackOrder: packages.length + 1,
      ),
    );
    if (!mounted || result == null) return;

    try {
      if (existing == null) {
        await AuthService.client.from('content_packages').insert({
          ...result,
          'content_type': widget.contentType,
        });
      } else {
        await AuthService.client
            .from('content_packages')
            .update(result)
            .eq('id', existing['id'].toString());
      }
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

  Future<void> _reorderPackageContent(Map<String, dynamic> item) async {
    final packageId = item['id']?.toString() ?? '';
    if (packageId.isEmpty || widget.contentType != 'channel') return;
    final controllers = <String, TextEditingController>{};
    try {
      final rows = <Map<String, dynamic>>[];
      for (var offset = 0;; offset += 500) {
        final page = await AuthService.client
            .from('content_package_items')
            .select('id,content_id,sort_order')
            .eq('package_id', packageId)
            .eq('content_type', 'channel')
            .order('sort_order')
            .order('id')
            .range(offset, offset + 499);
        rows.addAll(page.map((row) => Map<String, dynamic>.from(row)));
        if (page.length < 500) break;
      }
      if (rows.isEmpty) {
        if (mounted) _message('هذه الباقة لا تحتوي على قنوات لترتيبها');
        return;
      }
      final ids = rows.map((row) => row['content_id']?.toString() ?? '')
          .where((id) => id.isNotEmpty).toList();
      final channelRows = await AuthService.client.from('channels')
          .select('id,name').inFilter('id', ids);
      final names = {for (final channel in channelRows)
        channel['id'].toString(): channel['name']?.toString() ?? 'قناة'};
      final ordered = rows.map((row) => <String, dynamic>{
        'id': row['id'].toString(),
        'content_id': row['content_id'].toString(),
        'name': names[row['content_id'].toString()] ?? 'قناة محذوفة',
        'sort_order': row['sort_order'],
      }).toList();
      for (var i = 0; i < ordered.length; i++) {
        final value = (ordered[i]['sort_order'] as num?)?.toInt() ?? 0;
        controllers[ordered[i]['id'].toString()] =
            TextEditingController(text: value > 0 ? '$value' : '${i + 1}');
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor: packagePanel,
            title: Text('ترقيم قنوات ${item['name'] ?? ''}',
                style: TextStyle(color: packageGold)),
            content: SizedBox(
              width: double.maxFinite,
              height: (MediaQuery.of(dialogContext).size.height * 0.68)
                  .clamp(300.0, 560.0).toDouble(),
              child: ListView.builder(
                itemCount: ordered.length,
                itemBuilder: (context, index) {
                  final channel = ordered[index];
                  final controller = controllers[channel['id'].toString()]!;
                  return Card(
                    color: packageBg,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      child: Row(children: [
                        Expanded(child: Text(channel['name'].toString(),
                            style: TextStyle(color: AppTheme.text))),
                        const SizedBox(width: 12),
                        SizedBox(
                          width: 82,
                          child: TextField(
                            controller: controller,
                            keyboardType: TextInputType.number,
                            textAlign: TextAlign.center,
                            decoration: const InputDecoration(
                              labelText: 'رقم الترتيب',
                              isDense: true,
                            ),
                          ),
                        ),
                      ]),
                    ),
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text('إلغاء', style: TextStyle(color: AppTheme.secondaryText)),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: packageGold, foregroundColor: AppTheme.text),
                onPressed: () {
                  final values = ordered.map((row) =>
                    int.tryParse(controllers[row['id'].toString()]!.text.trim())
                  ).toList();
                  if (values.any((value) => value == null || value < 1) ||
                      values.toSet().length != values.length) {
                    ScaffoldMessenger.of(dialogContext).showSnackBar(
                      const SnackBar(content: Text('أدخل أرقاماً صحيحة ومختلفة لكل قناة')));
                    return;
                  }
                  Navigator.pop(dialogContext, true);
                },
                child: const Text('حفظ الأرقام'),
              ),
            ],
          ),
        ),
      );
      if (confirmed != true) return;
      final itemIds = ordered.map((row) => row['id'].toString()).toList();
      final sortOrders = ordered.map((row) =>
        int.parse(controllers[row['id'].toString()]!.text.trim())).toList();
      final rpcResult = await AuthService.client.rpc(
        'set_channel_package_item_orders',
        params: {
          'p_package_id': packageId,
          'p_item_ids': itemIds,
          'p_sort_orders': sortOrders,
        },
      );
      if (rpcResult != true) throw Exception('قاعدة البيانات لم تؤكد حفظ أرقام الترتيب');
      final savedRows = await AuthService.client.from('content_package_items')
          .select('id,sort_order')
          .eq('package_id', packageId)
          .eq('content_type', 'channel')
          .inFilter('id', itemIds);
      final saved = {for (final row in savedRows)
        row['id'].toString(): (row['sort_order'] as num).toInt()};
      if (savedRows.length != itemIds.length ||
          itemIds.asMap().entries.any((entry) => saved[entry.value] != sortOrders[entry.key])) {
        throw Exception('تم إرسال الترتيب لكن فشل التحقق من الأرقام المحفوظة');
      }
      if (mounted) _message('تم حفظ أرقام ترتيب القنوات والتحقق منها');
    } catch (e) {
      if (mounted) _message('تعذر حفظ ترتيب القنوات: $e', isError: true);
    } finally {
      for (final controller in controllers.values) {
        controller.dispose();
      }
    }
  }

  Future<void> _deletePackage(Map<String, dynamic> item) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: packagePanel,
        title: Text('حذف الباقة؟', style: TextStyle(color: packageGold)),
        content: Text('سيتم حذف باقة «${item['name']}» وإزالة ربطها بالمحتوى.',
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
      final links = await AuthService.client.from('content_package_items')
        .select('content_id,sort_order')
        .eq('package_id', package['id'].toString())
        .eq('content_type', 'channel')
        .order('sort_order')
        .order('id');
      final ids = links.map((row) => row['content_id'].toString()).toList();
      final channelRows = ids.isEmpty ? <dynamic>[] : await AuthService.client
        .from('channels').select('id,name,stream_url').inFilter('id', ids);
      final byId = {for (final row in channelRows) row['id'].toString(): Map<String, dynamic>.from(row)};
      final channels = ids.where(byId.containsKey).map((id) => byId[id]!).toList();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor: packagePanel,
            title: Text('قنوات باقة ${package['name'] ?? ''}', style: TextStyle(color: packageGold)),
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
                          subtitle: Text('ترتيب القناة: ${index + 1}', style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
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
              if (widget.contentType == 'channel')
                FilledButton.icon(
                  onPressed: () async {
                    Navigator.pop(dialogContext);
                    final added = await _addChannelToPackage(package);
                    if (added && mounted) await _openChannelPackage(package);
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
          .order('sort_order')
          .order('id');
      final existingIds = existingLinks
          .map((row) => row['content_id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toSet();

      final available = <Map<String, dynamic>>[];
      for (var offset = 0;; offset += 500) {
        final page = await AuthService.client
            .from('channels')
            .select('id,name,logo_url')
            .order('name')
            .order('id')
            .range(offset, offset + 499);
        available.addAll(page
            .map((row) => Map<String, dynamic>.from(row))
            .where((channel) => !existingIds.contains(channel['id'].toString())));
        if (page.length < 500) break;
      }

      if (!mounted) return false;
      if (available.isEmpty) {
        _message('كل القنوات الموجودة مضافة مسبقاً إلى هذه الباقة');
        return false;
      }

      final searchController = TextEditingController();
      final selected = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            final query = searchController.text.trim().toLowerCase();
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
                        controller: searchController,
                        autofocus: true,
                        style: TextStyle(color: AppTheme.text),
                        decoration: InputDecoration(
                          hintText: 'ابحث عن اسم القناة',
                          prefixIcon: Icon(Icons.search, color: packageGold),
                        ),
                        onChanged: (_) => setDialogState(() {}),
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
      searchController.dispose();
      if (selected == null) return false;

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
    try {
      final rows = await AuthService.client.from('playback_servers')
        .select('id,server_name,stream_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers')
        .eq('channel_id', channelId)
        .order('sort_order');
      servers = rows.map((row) => Map<String, dynamic>.from(row)).toList();
    } catch (e) {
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
                          title: Text((server['server_name']?.toString().trim().isNotEmpty == true && !RegExp(r'^(السيرفر|سيرفر)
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
                                setDialogState(() => servers.removeWhere((row) => row['id'] == server['id']));
                              }),
                          ]),
                        ),
                      );
                    },
                  ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إغلاق')),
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
              TextField(controller: name, decoration: const InputDecoration(labelText: 'اسم السيرفر (اختياري)')),
              TextField(controller: url, keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'رابط التشغيل')),
              TextField(controller: order, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'رقم ترتيب السيرفر')),
              TextField(controller: userAgent, decoration: const InputDecoration(labelText: 'User-Agent')),
              TextField(controller: referer, decoration: const InputDecoration(labelText: 'Referer')),
              TextField(controller: origin, decoration: const InputDecoration(labelText: 'Origin')),
              TextField(controller: cookie, maxLines: 2, decoration: const InputDecoration(labelText: 'Cookie')),
              TextField(controller: drmKey, decoration: const InputDecoration(labelText: 'DRM Key (اختياري)')),
              TextField(controller: licenseUrl, decoration: const InputDecoration(labelText: 'DRM License URL (اختياري)')),
              SwitchListTile(value: active, title: const Text('السيرفر فعال'),
                onChanged: (value) => setDialogState(() => active = value)),
            ])),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
              FilledButton(onPressed: () {
                final raw = url.text.trim();
                final cleaned = raw.replaceFirst(RegExp(r'[.]mp4#$', caseSensitive: false), '.mp4');
                final orderValue = int.tryParse(order.text.trim());
                if (cleaned.isEmpty || orderValue == null || orderValue < 1) {
                  _message('أدخل رابطاً صحيحاً ورقم ترتيب يبدأ من 1', isError: true);
                  return;
                }
                Navigator.pop(dialogContext, {
                  'server_name': name.text.trim().isEmpty ? 'S$orderValue' : name.text.trim(),
                  'stream_url': cleaned,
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
    name.dispose(); url.dispose(); order.dispose();
    userAgent.dispose(); referer.dispose(); origin.dispose(); cookie.dispose();
    drmKey.dispose(); licenseUrl.dispose();
    if (data == null) return null;
    try {
      if (existing == null) {
        final rows = await AuthService.client.from('playback_servers')
          .insert({...data, 'channel_id': channelId})
          .select('id,server_name,stream_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers');
        return rows.isEmpty ? null : Map<String, dynamic>.from(rows.first);
      } else {
        final rows = await AuthService.client.from('playback_servers')
          .update(data).eq('id', existing['id'].toString()).eq('channel_id', channelId)
          .select('id,server_name,stream_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers');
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
          actions: [IconButton(onPressed: _load, icon: Icon(Icons.refresh, color: packageGold))],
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
                          return Card(
                            color: packagePanel,
                            child: ListTile(
                              onTap: widget.contentType == 'channel'
                                  ? () => _openChannelPackage(item)
                                  : null,
                              leading: CircleAvatar(
                                backgroundColor: packageGold.withOpacity(0.15),
                                child: Icon(Icons.folder_open, color: packageGold),
                              ),
                              title: Text(item['name']?.toString() ?? 'باقة',
                                  style: TextStyle(color: AppTheme.text, fontWeight: FontWeight.bold)),
                              subtitle: Text('الترتيب: ${item['sort_order'] ?? 0}',
                                  style: TextStyle(color: AppTheme.secondaryText)),
                              trailing: Wrap(children: [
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
                              ]),
                            ),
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
    _nameController = TextEditingController(text: widget.initialName);
    _orderController = TextEditingController(text: widget.initialOrder);
  }

  @override
  void dispose() {
    _nameController.dispose();
    _orderController.dispose();
    super.dispose();
  }

  void _save() {
    final name = _nameController.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop({
      'name': name,
      'sort_order':
          int.tryParse(_orderController.text.trim()) ?? widget.fallbackOrder,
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
              autofocus: true,
              style: TextStyle(color: AppTheme.text),
              decoration: InputDecoration(
                labelText: 'اسم الباقة',
                labelStyle: TextStyle(color: AppTheme.secondaryText),
              ),
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 12),
            TextField(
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
).hasMatch(server['server_name'].toString().trim())) ? server['server_name'].toString() : 'S${(server['sort_order'] as num?)?.toInt() ?? index + 1}', style: TextStyle(color: AppTheme.text)),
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
                                setDialogState(() => servers.removeWhere((row) => row['id'] == server['id']));
                              }),
                          ]),
                        ),
                      );
                    },
                  ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إغلاق')),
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
    final name = TextEditingController(text: existing?['server_name']?.toString() ?? '');
    final url = TextEditingController(text: existing?['stream_url']?.toString() ?? '');
    final order = TextEditingController(text: existing?['sort_order']?.toString() ?? '0');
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
              TextField(controller: name, decoration: const InputDecoration(labelText: 'اسم السيرفر مثل HD أو FHD')),
              TextField(controller: url, decoration: const InputDecoration(labelText: 'رابط التشغيل')),
              TextField(controller: order, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'ترتيب السيرفر')),
              SwitchListTile(value: active, title: const Text('السيرفر فعال'),
                onChanged: (value) => setDialogState(() => active = value)),
            ])),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
              FilledButton(onPressed: () {
                final raw = url.text.trim();
                final cleaned = raw.replaceFirst(RegExp(r'[.]mp4#$', caseSensitive: false), '.mp4');
                Navigator.pop(dialogContext, {
                  'server_name': name.text.trim().isEmpty ? 'سيرفر' : name.text.trim(),
                  'stream_url': cleaned,
                  'sort_order': int.tryParse(order.text.trim()) ?? 0,
                  'is_active': active,
                });
              }, child: const Text('حفظ')),
            ],
          ),
        ),
      ),
    );
    name.dispose(); url.dispose(); order.dispose();
    if (data == null || (data['stream_url'] as String).isEmpty) return null;
    try {
      if (existing == null) {
        final rows = await AuthService.client.from('playback_servers')
          .insert({...data, 'channel_id': channelId}).select('id,server_name,stream_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers');
        return Map<String, dynamic>.from(rows.first);
      } else {
        final rows = await AuthService.client.from('playback_servers')
          .update(data).eq('id', existing['id'].toString()).eq('channel_id', channelId)
          .select('id,server_name,stream_url,sort_order,is_active,user_agent,referer,origin,cookie,drm_key,license_url,request_headers');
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
          actions: [IconButton(onPressed: _load, icon: Icon(Icons.refresh, color: packageGold))],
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
                          return Card(
                            color: packagePanel,
                            child: ListTile(
                              onTap: widget.contentType == 'channel'
                                  ? () => _openChannelPackage(item)
                                  : null,
                              leading: CircleAvatar(
                                backgroundColor: packageGold.withOpacity(0.15),
                                child: Icon(Icons.folder_open, color: packageGold),
                              ),
                              title: Text(item['name']?.toString() ?? 'باقة',
                                  style: TextStyle(color: AppTheme.text, fontWeight: FontWeight.bold)),
                              subtitle: Text('الترتيب: ${item['sort_order'] ?? 0}',
                                  style: TextStyle(color: AppTheme.secondaryText)),
                              trailing: Wrap(children: [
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
                              ]),
                            ),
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
    _nameController = TextEditingController(text: widget.initialName);
    _orderController = TextEditingController(text: widget.initialOrder);
  }

  @override
  void dispose() {
    _nameController.dispose();
    _orderController.dispose();
    super.dispose();
  }

  void _save() {
    final name = _nameController.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop({
      'name': name,
      'sort_order':
          int.tryParse(_orderController.text.trim()) ?? widget.fallbackOrder,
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
              autofocus: true,
              style: TextStyle(color: AppTheme.text),
              decoration: InputDecoration(
                labelText: 'اسم الباقة',
                labelStyle: TextStyle(color: AppTheme.secondaryText),
              ),
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 12),
            TextField(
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
