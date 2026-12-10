import 'package:flutter/material.dart';

import 'admin_auth_service.dart';
import 'app_theme.dart';

class MovieMonitorPage extends StatefulWidget {
  const MovieMonitorPage({super.key});
  @override
  State<MovieMonitorPage> createState() => _MovieMonitorPageState();
}

class _MovieMonitorPageState extends State<MovieMonitorPage> {
  bool loading = true;
  int selectedTab = 0;
  String? error;
  List<Map<String, dynamic>> monitors = [];
  List<Map<String, dynamic>> moviePageMonitors = [];
  Color get accent => AppTheme.primary;
  Color get bg => AppTheme.background;
  Color get panel => AppTheme.panel;

  @override
  void initState() { super.initState(); _load(); }

  List<List<Map<String, dynamic>>> _groupMonitors() {
    final groups = <String, List<Map<String, dynamic>>>{};
    for (final item in monitors) {
      final url = item['source_url']?.toString() ?? '';
      groups.putIfAbsent(url, () => []).add(item);
    }
    return groups.values.toList();
  }

  Future<void> _addPackageToMonitor(Map<String, dynamic> item) async {
    try {
      final rows = await AuthService.client.from('content_packages')
          .select('id,name').eq('content_type', 'movie').order('sort_order').order('created_at');
      final linked = monitors.where((row) => row['source_url'] == item['source_url'])
          .map((row) => row['package_id'].toString()).toSet();
      final choices = rows.where((row) => !linked.contains(row['id'].toString())).toList();
      if (choices.isEmpty) {
        _message('كل الباقات مرتبطة بهذا الرابط');
        return;
      }
      final selected = await showDialog<String>(
        context: context,
        builder: (dialogContext) => SimpleDialog(
          title: const Text('إضافة الباقة إلى رابط القسم'),
          children: choices.map((row) => SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, row['id'].toString()),
            child: Text(row['name']?.toString() ?? 'باقة أفلام'),
          )).toList(),
        ),
      );
      if (selected == null) return;
      final uri = Uri.parse(item['source_url'].toString());
      await AuthService.client.from('movie_source_monitors').upsert({
        'package_id': selected,
        'source_url': item['source_url'],
        'source_host': uri.host,
        'category': item['category'],
        'check_interval_minutes': item['check_interval_minutes'] ?? 15,
        'is_active': true,
      }, onConflict: 'package_id,source_url');
      await _load();
      _message('تم ربط الباقة بالرابط');
    } catch (e) {
      _message('تعذر إضافة الباقة: $e', true);
    }
  }

  Future<void> _load() async {
    setState(() { loading = true; error = null; });
    try {
      final rows = await AuthService.client.from('movie_source_monitors')
          .select('id,package_id,source_url,category,check_interval_minutes,is_active,last_checked_at,last_error,last_added_count,last_status,last_started_at,last_finished_at,content_packages(name)')
          .order('created_at', ascending: false);
      monitors = rows.map((row) => Map<String, dynamic>.from(row)).toList();
      final pageRows = await AuthService.client.from('movies')
          .select('id,title,source_page_url,source_monitor_enabled,source_monitor_interval_minutes,source_page_checked_at,source_page_last_error')
          .not('source_page_url', 'is', null)
          .order('source_page_checked_at', ascending: false)
          .limit(1000);
      moviePageMonitors = pageRows.map((row) => Map<String, dynamic>.from(row)).toList();
    } catch (e) { error = e.toString(); }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _addMonitor() async {
    final packageRows = await AuthService.client.from('content_packages')
        .select('id,name').eq('content_type', 'movie').order('sort_order').order('created_at');
    if (packageRows.isEmpty) {
      _message('أنشئ باقة أفلام أولاً', true);
      return;
    }
    final urlController = TextEditingController();
    final categoryController = TextEditingController();
    String? selectedPackage = packageRows.first['id'].toString();
    int interval = 15;
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          backgroundColor: panel,
          title: Text('إضافة قسم أفلام للمراقبة', style: TextStyle(color: accent)),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              DropdownButtonFormField<String>(
                value: selectedPackage, isExpanded: true,
                decoration: const InputDecoration(labelText: 'الباقة المستهدفة'),
                items: packageRows.map((row) => DropdownMenuItem<String>(
                  value: row['id'].toString(), child: Text(row['name']?.toString() ?? 'باقة أفلام'),
                )).toList(),
                onChanged: (value) => setDialogState(() => selectedPackage = value),
              ),
              const SizedBox(height: 10),
              TextField(controller: urlController, textDirection: TextDirection.ltr,
                decoration: const InputDecoration(labelText: 'رابط صفحة قسم الأفلام')),
              const SizedBox(height: 10),
              TextField(controller: categoryController,
                decoration: const InputDecoration(labelText: 'التصنيف (اختياري)', hintText: 'هندي، تركي، أكشن...')),
              const SizedBox(height: 10),
              DropdownButtonFormField<int>(
                value: interval,
                decoration: const InputDecoration(labelText: 'فترة الفحص'),
                items: const [
                  DropdownMenuItem(value: 15, child: Text('كل 15 دقيقة')),
                  DropdownMenuItem(value: 30, child: Text('كل 30 دقيقة')),
                  DropdownMenuItem(value: 60, child: Text('كل ساعة')),
                  DropdownMenuItem(value: 180, child: Text('كل 3 ساعات')),
                  DropdownMenuItem(value: 360, child: Text('كل 6 ساعات')),
                  DropdownMenuItem(value: 720, child: Text('كل 12 ساعة')),
                  DropdownMenuItem(value: 1440, child: Text('كل 24 ساعة')),
                ],
                onChanged: (value) => setDialogState(() => interval = value ?? 15),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: accent),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('حفظ المراقبة'),
            ),
          ],
        ),
      ),
    );
    if (result != true) { urlController.dispose(); categoryController.dispose(); return; }
    try {
      final uri = Uri.tryParse(urlController.text.trim());
      if (selectedPackage == null || uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
        throw Exception('أدخل رابط قسم صحيح يبدأ بـ HTTPS أو HTTP');
      }
      await AuthService.client.from('movie_source_monitors').upsert({
        'package_id': selectedPackage,
        'source_url': uri.toString(),
        'source_host': uri.host,
        'category': categoryController.text.trim().isEmpty ? null : categoryController.text.trim(),
        'check_interval_minutes': interval,
        'is_active': true,
      }, onConflict: 'package_id,source_url');
      if (!mounted) return;
      _message('تمت إضافة قسم الأفلام للمراقبة التلقائية');
      await _load();
    } catch (e) {
      _message('تعذر إضافة المراقبة: $e', true);
    } finally {
      urlController.dispose();
      categoryController.dispose();
    }
  }

  Future<void> _toggle(Map<String, dynamic> item, bool enabled) async {
    try {
      await AuthService.client.from('movie_source_monitors')
          .update({'is_active': enabled, 'updated_at': DateTime.now().toUtc().toIso8601String()})
          .eq('id', item['id'].toString());
      if (!mounted) return;
      setState(() => item['is_active'] = enabled);
      _message(enabled ? 'تم تشغيل مراقبة قسم الأفلام' : 'تم إيقاف مراقبة قسم الأفلام');
    } catch (e) { _message('تعذر تغيير حالة المراقبة: $e', true); }
  }

  Future<void> _changeInterval(Map<String, dynamic> item, int? minutes) async {
    if (minutes == null) return;
    try {
      await AuthService.client.from('movie_source_monitors')
          .update({'check_interval_minutes': minutes, 'updated_at': DateTime.now().toUtc().toIso8601String()})
          .eq('id', item['id'].toString());
      if (!mounted) return;
      setState(() => item['check_interval_minutes'] = minutes);
      _message('تم تحديث فترة الفحص');
    } catch (e) { _message('تعذر تحديث فترة الفحص: $e', true); }
  }

  Future<void> _deletePageMonitor(Map<String, dynamic> item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: panel,
        title: const Text('إزالة مراقبة الفيلم؟'),
        content: const Text('سيتم إيقاف مراقبة صفحة هذا الفيلم وإزالة رابط المصدر فقط. يبقى الفيلم وسيرفرات تشغيله في المكتبة.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(backgroundColor: Colors.red), child: const Text('حذف المراقبة')),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await AuthService.client.from('movies').update({
        'source_monitor_enabled': false,
        'source_page_url': null,
      }).eq('id', item['id'].toString());
      if (!mounted) return;
      setState(() => moviePageMonitors.removeWhere((row) => row['id'] == item['id']));
      _message('تم حذف مراقبة صفحة الفيلم');
    } catch (e) { _message('تعذر حذف المراقبة: $e', true); }
  }

  Future<void> _delete(Map<String, dynamic> item) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: panel,
        title: Text('حذف المراقبة؟', style: TextStyle(color: accent)),
        content: Text('سيبقى كل فيلم أُضيف سابقاً في المكتبة. سيتم حذف متابعة القسم فقط.',
            style: TextStyle(color: AppTheme.text)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true),
            style: FilledButton.styleFrom(backgroundColor: Colors.red), child: const Text('حذف')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await AuthService.client.from('movie_source_monitors').delete().eq('id', item['id'].toString());
      if (!mounted) return;
      setState(() => monitors.removeWhere((e) => e['id'] == item['id']));
      _message('تم حذف المراقبة');
    } catch (e) { _message('تعذر حذف المراقبة: $e', true); }
  }

  String _statusLabel(dynamic value) {
    switch (value?.toString()) {
      case 'running': return 'قيد الفحص';
      case 'updated': return 'تم التحديث';
      case 'no_new': return 'تم الفحص • لا يوجد جديد';
      case 'partial': return 'تم التحديث مع أخطاء';
      case 'failed': return 'فشل الفحص';
      default: return 'بانتظار الفحص';
    }
  }

  Color _statusColor(dynamic value) {
    switch (value?.toString()) {
      case 'running': return Colors.blueAccent;
      case 'updated': return Colors.green;
      case 'no_new': return Colors.lightBlueAccent;
      case 'partial': return Colors.orangeAccent;
      case 'failed': return Colors.redAccent;
      default: return AppTheme.secondaryText;
    }
  }

  String _date(dynamic value) {
    if (value == null) return 'لم يتم الفحص بعد';
    final date = DateTime.tryParse(value.toString())?.toLocal();
    if (date == null) return 'غير معروف';
    String two(int n) => n.toString().padLeft(2, '0');
    return '${date.year}/${two(date.month)}/${two(date.day)} - ${two(date.hour)}:${two(date.minute)}';
  }

  void _message(String value, [bool isError = false]) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(value), backgroundColor: isError ? Colors.red.shade800 : null,
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (!AuthService.isLoggedIn || !AuthService.isAdmin) {
      return Scaffold(backgroundColor: bg,
        appBar: AppBar(backgroundColor: bg, title: const Text('مراقبة الأفلام')),
        body: const Center(child: Text('ليس لديك صلاحية الوصول')));
    }
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          backgroundColor: bg,
          title: Text('المراقبة التلقائية للأفلام', style: TextStyle(color: accent)),
          actions: [
            IconButton(onPressed: _addMonitor, icon: const Icon(Icons.add_link)),
            IconButton(onPressed: loading ? null : _load, icon: const Icon(Icons.refresh)),
          ],
        ),
        body: loading
            ? Center(child: CircularProgressIndicator(color: accent))
            : error != null
                ? Center(child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.redAccent)),
                      const SizedBox(height: 12),
                      OutlinedButton(onPressed: _load, child: const Text('إعادة المحاولة')),
                    ]),
                  ))
                : ListView(
                        padding: const EdgeInsets.all(12),
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: SegmentedButton<int>(
                              segments: const [
                                ButtonSegment(value: 0, label: Text('روابط الأقسام'), icon: Icon(Icons.folder_outlined)),
                                ButtonSegment(value: 1, label: Text('أفلام'), icon: Icon(Icons.movie_outlined)),
                              ],
                              selected: {selectedTab},
                              onSelectionChanged: (values) => setState(() => selectedTab = values.first),
                            ),
                          ),
                          if (selectedTab == 1 && moviePageMonitors.isNotEmpty) ...[
                            Padding(
                              padding: const EdgeInsets.fromLTRB(4, 12, 4, 6),
                              child: Text('مراقبة صفحات الأفلام الفردية (${moviePageMonitors.length})',
                                style: TextStyle(color: accent, fontWeight: FontWeight.bold, fontSize: 15)),
                            ),
                            ...moviePageMonitors.map((item) {
                              final title = item['title']?.toString() ?? 'فيلم';
                              final active = item['source_monitor_enabled'] == true;
                              final interval = int.tryParse(item['source_monitor_interval_minutes']?.toString() ?? '') ?? 60;
                              final lastError = item['source_page_last_error']?.toString() ?? '';
                              return Card(
                                color: panel, margin: const EdgeInsets.only(bottom: 8),
                                child: Padding(
                                  padding: const EdgeInsets.all(12),
                                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                                    Row(children: [
                                      Expanded(child: Text(title, style: TextStyle(color: AppTheme.text, fontWeight: FontWeight.bold))),
                                      Icon(active ? Icons.check_circle : Icons.pause_circle,
                                        color: active ? Colors.green : Colors.orangeAccent, size: 19),
                                      IconButton(
                                        tooltip: 'حذف مراقبة الفيلم',
                                        onPressed: () => _deletePageMonitor(item),
                                        icon: const Icon(Icons.delete_outline, color: Colors.redAccent, size: 20),
                                      ),
                                    ]),
                                    const SizedBox(height: 5),
                                    SelectableText(item['source_page_url']?.toString() ?? '',
                                      textDirection: TextDirection.ltr,
                                      style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                                    const SizedBox(height: 6),
                                    Text('الفحص كل $interval دقيقة • ${active ? 'المراقبة مفعّلة' : 'المراقبة متوقفة'}',
                                      style: TextStyle(color: accent, fontSize: 11)),
                                    Text('آخر فحص: ${_date(item['source_page_checked_at'])}',
                                      style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                                    if (lastError.isNotEmpty)
                                      Padding(padding: const EdgeInsets.only(top: 5),
                                        child: Text('ملاحظة الفحص: $lastError',
                                          style: const TextStyle(color: Colors.orangeAccent, fontSize: 11))),
                                  ]),
                                ),
                              );
                            }),
                          ],
                          if (selectedTab == 0 && monitors.isNotEmpty) ...[
                          Card(color: panel, child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Text('عدد الأقسام: ${_groupMonitors().length} • الفحص الآلي يبدأ كل 15 دقيقة حسب الفترة المحددة لكل قسم. تُضاف الأفلام الجديدة مباشرة إلى الباقة المحددة.',
                              style: TextStyle(color: AppTheme.secondaryText, fontSize: 12)),
                          )),
                          ..._groupMonitors().map((group) {
                            final item = group.first;
                            final linkedPackages = group;
                            final title = 'رابط قسم • ${linkedPackages.length} باقات';
                            final lastError = item['last_error']?.toString() ?? '';
                            final count = int.tryParse(item['last_added_count']?.toString() ?? '') ?? 0;
                            return Card(
                              color: panel, margin: const EdgeInsets.only(bottom: 10),
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                                  Row(children: [
                                    Expanded(child: Text(title, style: TextStyle(color: AppTheme.text, fontWeight: FontWeight.bold))),
                                    IconButton(
                                      tooltip: 'إضافة باقة لهذا الرابط',
                                      onPressed: () => _addPackageToMonitor(item),
                                      icon: const Icon(Icons.add_circle_outline),
                                    ),
                                  ]),
                                  SelectableText(item['source_url']?.toString() ?? '',
                                    textDirection: TextDirection.ltr, style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                                  const SizedBox(height: 8),
                                  ...linkedPackages.map((association) {
                                    final linkedPackage = association['content_packages'] is Map
                                        ? Map<String, dynamic>.from(association['content_packages']) : <String, dynamic>{};
                                    final linkedName = linkedPackage['name']?.toString() ?? 'باقة محتوى';
                                    final linkedActive = association['is_active'] == true;
                                    final saved = int.tryParse(association['check_interval_minutes']?.toString() ?? '') ?? 15;
                                    final intervalValue = [15, 30, 60, 180, 360, 720, 1440].contains(saved) ? saved : 15;
                                    return Padding(
                                      padding: const EdgeInsets.symmetric(vertical: 3),
                                      child: Row(children: [
                                        Expanded(child: Text(linkedName, style: TextStyle(color: AppTheme.text, fontSize: 12))),
                                        Switch(
                                          value: linkedActive,
                                          activeColor: accent,
                                          onChanged: (value) => _toggle(association, value),
                                        ),
                                        DropdownButton<int>(
                                          value: intervalValue,
                                          dropdownColor: panel,
                                          underline: const SizedBox.shrink(),
                                          items: const [
                                            DropdownMenuItem(value: 15, child: Text('15 د')),
                                            DropdownMenuItem(value: 30, child: Text('30 د')),
                                            DropdownMenuItem(value: 60, child: Text('ساعة')),
                                            DropdownMenuItem(value: 180, child: Text('3 س')),
                                            DropdownMenuItem(value: 360, child: Text('6 س')),
                                            DropdownMenuItem(value: 720, child: Text('12 س')),
                                            DropdownMenuItem(value: 1440, child: Text('24 س')),
                                          ],
                                          onChanged: linkedActive ? (value) => _changeInterval(association, value) : null,
                                        ),
                                        IconButton(
                                          tooltip: 'إزالة الباقة من هذا الرابط',
                                          onPressed: () => _delete(association),
                                          icon: const Icon(Icons.link_off, color: Colors.redAccent, size: 19),
                                        ),
                                      ]),
                                    );
                                  }),
                                  if ((item['category']?.toString() ?? '').isNotEmpty)
                                    Padding(padding: const EdgeInsets.only(top: 6),
                                      child: Text('التصنيف: ${item['category']}', style: TextStyle(color: AppTheme.secondaryText, fontSize: 11))),
                                  Text('أضيف آخر فحص: $count فيلم',
                                    style: TextStyle(color: accent, fontSize: 11)),
                                  Text('آخر فحص: ${_date(item['last_checked_at'])}',
                                    style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                                  Text('حالة السيرفر: ${_statusLabel(item['last_status'])}',
                                    style: TextStyle(color: _statusColor(item['last_status']), fontSize: 11)),
                                  if (lastError.isNotEmpty) ...[
                                    const SizedBox(height: 6),
                                    Text('ملاحظة الفحص: $lastError',
                                      style: const TextStyle(color: Colors.orangeAccent, fontSize: 11)),
                                  ],
                                ]),
                              ),
                            );
                          }),
                          ],

                          if (selectedTab == 0 && monitors.isEmpty)
                            const Padding(
                              padding: EdgeInsets.all(24),
                              child: Center(child: Text('لا توجد روابط أقسام مراقَبة')),
                            ),
                          if (selectedTab == 1 && moviePageMonitors.isEmpty)
                            const Padding(
                              padding: EdgeInsets.all(24),
                              child: Center(child: Text('لا توجد صفحات فردية للمراقبة')),
                            ),
                        ],
                      ),
      ),
    );
  }
}
