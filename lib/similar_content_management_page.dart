import 'dart:convert';
import 'package:flutter/material.dart';
import 'admin_auth_service.dart';

class SimilarContentManagementPage extends StatefulWidget {
  const SimilarContentManagementPage({super.key});

  @override
  State<SimilarContentManagementPage> createState() => _SimilarContentManagementPageState();
}

class _SimilarContentManagementPageState extends State<SimilarContentManagementPage> {
  static const String _settingKey = 'similar_content_groups';
  String _type = 'series';
  bool _loading = true;
  bool _saving = false;
  List<Map<String, dynamic>> _records = [];
  List<Map<String, dynamic>> _groups = [];
  final Set<String> _selected = <String>{};
  final Map<String, int> _seasonNumbers = <String, int>{};

  Color get _bg => const Color(0xFF101010);
  Color get _panel => const Color(0xFF1C1C1C);
  Color get _gold => const Color(0xFFD6AD55);

  @override
  void initState() {
    super.initState();
    _load();
  }

  String _normalize(String value) {
    final normalizedDigits = value
        .replaceAll('٠', '0').replaceAll('١', '1').replaceAll('٢', '2')
        .replaceAll('٣', '3').replaceAll('٤', '4').replaceAll('٥', '5')
        .replaceAll('٦', '6').replaceAll('٧', '7').replaceAll('٨', '8')
        .replaceAll('٩', '9');
    return normalizedDigits.toLowerCase()
        .replaceAll(RegExp(r'[\u064B-\u065F\u0670]'), '')
        .replaceAll('أ', 'ا').replaceAll('إ', 'ا').replaceAll('آ', 'ا')
        .replaceAll('ى', 'ي').replaceAll('ة', 'ه').replaceAll('ـ', '')
        .replaceAll(RegExp(r'(?:الموسم|موسم|season|الجزء|جزء|part)\s*[-_:#.]?\s*(?:الاول|الثاني|الثالث|الرابع|الخامس|السادس|السابع|الثامن|التاسع|العاشر|\d{1,3})?|\bs\s*[-_:#.]?\s*\d{1,3}\b'), '')
        .replaceAll(RegExp(r'[^a-z0-9\u0600-\u06FF]+'), '');
  }

  int? _variantNumber(String value) {
    final text = value.toLowerCase()
      .replaceAll('أ', 'ا').replaceAll('إ', 'ا').replaceAll('آ', 'ا')
      .replaceAll('١', '1').replaceAll('٢', '2').replaceAll('٣', '3')
      .replaceAll('٤', '4').replaceAll('٥', '5').replaceAll('٦', '6')
      .replaceAll('٧', '7').replaceAll('٨', '8').replaceAll('٩', '9')
      .replaceAll('٠', '0');
    final match = RegExp(r'(?:الموسم|موسم|season|الجزء|part)\s*[-:#]?\s*(\d{1,2}|الاول|الثاني|الثالث|الرابع|الخامس|السادس|السابع|الثامن|التاسع|العاشر)').firstMatch(text);
    if (match == null) return null;
    final raw = match.group(1) ?? '';
    final parsed = int.tryParse(raw);
    if (parsed != null) return parsed;
    const ordinals = {'الاول':1,'الثاني':2,'الثالث':3,'الرابع':4,'الخامس':5,'السادس':6,'السابع':7,'الثامن':8,'التاسع':9,'العاشر':10};
    return ordinals[raw];
  }

  Future<void> _load() async {
    if (mounted) setState(() { _loading = true; _selected.clear(); });
    try {
      final table = _type == 'movie' ? 'movies' : 'series';
      final rows = await AuthService.client.from(table)
          .select('id,title,poster_url,release_year,source_page_url,created_at')
          .order('created_at', ascending: false);
      final settings = await AuthService.client.from('app_settings')
          .select('setting_value').eq('setting_key', _settingKey).maybeSingle();
      final raw = settings?['setting_value'];
      final settingValue = raw is Map
          ? Map<String, dynamic>.from(raw)
          : raw is String && raw.trim().isNotEmpty
              ? Map<String, dynamic>.from(jsonDecode(raw) as Map)
              : <String, dynamic>{};
      final groupRows = settingValue['groups'] as List? ?? const [];
      final groups = groupRows.whereType<Map>().map((e) => Map<String, dynamic>.from(e))
          .where((e) => e['content_type']?.toString() == _type).toList();
      final seasons = _type == 'series'
          ? await AuthService.client.from('seasons').select('series_id,season_number')
          : <dynamic>[];
      final seasonNumbers = <String, int>{};
      for (final season in seasons) {
        final id = season['series_id']?.toString() ?? '';
        final number = int.tryParse(season['season_number']?.toString() ?? '');
        if (id.isNotEmpty && number != null) {
          final old = seasonNumbers[id];
          if (old == null || number < old) seasonNumbers[id] = number;
        }
      }
      if (!mounted) return;
      setState(() {
        _records = rows.map((e) => Map<String, dynamic>.from(e)).toList();
        _groups = groups;
        _seasonNumbers
          ..clear()
          ..addAll(seasonNumbers);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر تحميل المحتوى المتشابه: $e')));
    }
  }

  List<List<Map<String, dynamic>>> get _suggestedGroups {
    final grouped = <String, List<Map<String, dynamic>>>{};
    final groupedIds = _groups.expand((g) => (g['members'] as List? ?? const [])
        .whereType<Map>().map((m) => m['id']?.toString() ?? '')).toSet();
    for (final record in _records) {
      final id = record['id']?.toString() ?? '';
      if (id.isEmpty || groupedIds.contains(id)) continue;
      final key = _normalize(record['title']?.toString() ?? '');
      if (key.isEmpty) continue;
      grouped.putIfAbsent(key, () => []).add(record);
    }
    return grouped.values.where((items) => items.length > 1).toList();
  }


  List<List<Map<String, dynamic>>> get _autoGroupCandidates {
    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final record in _records) {
      final key = _normalize(record['title']?.toString() ?? '');
      if (key.isEmpty) continue;
      grouped.putIfAbsent(key, () => []).add(record);
    }
    return grouped.values.where((items) => items.length > 1).toList();
  }

  String _autoGroupTitle(List<Map<String, dynamic>> records) {
    final ids = records.map((r) => r['id'].toString()).toSet();
    for (final group in _groups) {
      final memberIds = (group['members'] as List? ?? const [])
          .whereType<Map>().map((m) => m['id']?.toString() ?? '').toSet();
      if (memberIds.any(ids.contains) && (group['title']?.toString().trim().isNotEmpty ?? false)) {
        return group['title'].toString();
      }
    }
    final raw = records.first['title']?.toString() ?? 'مجموعة جديدة';
    return raw.replaceFirst(
      RegExp(r'\s*(?:الموسم|موسم|الجزء|جزء|season|part)\s*[-_:#.]?\s*(?:الاول|الأول|الثاني|الثالث|الرابع|الخامس|السادس|السابع|الثامن|التاسع|العاشر|\d{1,3})\s*
    await AuthService.client.from('app_settings').upsert({
      'setting_key': _settingKey,
      'setting_value': {'groups': next},
    }, onConflict: 'setting_key');
    if (mounted) setState(() => _groups = next.where((g) => g['content_type']?.toString() == _type).toList());
  }

  Future<void> _createGroup() async {
    if (_selected.length < 2 || _saving) return;
    final selectedRecords = _records.where((r) => _selected.contains(r['id']?.toString())).toList();
    if (selectedRecords.length < 2) return;
    final nameController = TextEditingController(text: selectedRecords.first['title']?.toString() ?? '');
    var ordered = List<Map<String, dynamic>>.from(selectedRecords);
    var primaryId = ordered.first['id'].toString();
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(builder: (context, setDialogState) => AlertDialog(
        backgroundColor: _panel,
        title: Text('دمج المحتويات وترتيبها', style: TextStyle(color: _gold)),
        content: SizedBox(
          width: 440,
          height: 430,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            TextField(controller: nameController, style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(labelText: 'الاسم الرئيسي', labelStyle: TextStyle(color: Colors.white70))),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              value: primaryId,
              dropdownColor: _panel,
              decoration: const InputDecoration(labelText: 'المحتوى الرئيسي'),
              items: ordered.map((r) => DropdownMenuItem(
                value: r['id'].toString(),
                child: Text(r['title']?.toString() ?? 'بدون عنوان', overflow: TextOverflow.ellipsis),
              )).toList(),
              onChanged: (v) { if (v != null) setDialogState(() => primaryId = v); },
            ),
            const SizedBox(height: 12),
            Text('رتّب المواسم أو الأجزاء بالسحب', style: TextStyle(color: _gold)),
            const SizedBox(height: 8),
            Expanded(child: ReorderableListView(
              onReorder: (oldIndex, newIndex) {
                setDialogState(() {
                  if (newIndex > oldIndex) newIndex--;
                  final item = ordered.removeAt(oldIndex);
                  ordered.insert(newIndex, item);
                });
              },
              children: [
                for (var i = 0; i < ordered.length; i++)
                  ListTile(
                    key: ValueKey(ordered[i]['id']),
                    dense: true,
                    leading: CircleAvatar(radius: 13, child: Text('${i + 1}', style: const TextStyle(fontSize: 12))),
                    title: Text(ordered[i]['title']?.toString() ?? '', style: const TextStyle(color: Colors.white), maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: const Icon(Icons.drag_handle, color: Colors.white54),
                  ),
              ],
            )),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
          FilledButton(onPressed: () {
            if (nameController.text.trim().isEmpty) return;
            Navigator.pop(dialogContext, {'title': nameController.text.trim(), 'primary_id': primaryId, 'ordered': ordered});
          }, child: const Text('تأكيد الدمج')),
        ],
      )),
    );
    nameController.dispose();
    if (result == null) return;
    setState(() => _saving = true);
    try {
      final orderedRecords = (result['ordered'] as List).cast<Map<String, dynamic>>();
      final primary = orderedRecords.firstWhere((r) => r['id'].toString() == result['primary_id']);
      final group = <String, dynamic>{
        'id': DateTime.now().microsecondsSinceEpoch.toString(),
        'content_type': _type,
        'title': result['title'],
        'poster_url': primary['poster_url'],
        'primary_id': result['primary_id'],
        'members': [
          for (var i = 0; i < orderedRecords.length; i++)
            {
              'id': orderedRecords[i]['id'].toString(),
              'order': i + 1,
              'label': _memberLabel(orderedRecords[i], i + 1),
            },
        ],
      };
      final allGroups = await _loadAllGroups();
      allGroups.add(group);
      await _persistGroups(allGroups);
      if (mounted) {
        setState(() { _selected.clear(); _saving = false; });
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم إنشاء المجموعة دون حذف أي محتوى أو سيرفر')));
      }
      await _load();
    } catch (e) {
      if (mounted) setState(() => _saving = false);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر حفظ الدمج: $e')));
    }
  }

  Future<void> _editGroup(Map<String, dynamic> group) async {
    if (_saving) return;
    final groupId = group['id']?.toString() ?? '';
    final currentMembers = (group['members'] as List? ?? const [])
        .whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
      ..sort((a, b) => ((a['order'] as num?)?.toInt() ?? 0)
          .compareTo((b['order'] as num?)?.toInt() ?? 0));
    final byId = {for (final r in _records) r['id'].toString(): r};
    final ordered = <Map<String, dynamic>>[
      for (final m in currentMembers)
        if (byId.containsKey(m['id']?.toString()))
          Map<String, dynamic>.from(byId[m['id'].toString()]!),
    ];
    final selectedIds = ordered.map((r) => r['id'].toString()).toSet();
    final nameController = TextEditingController(text: group['title']?.toString() ?? '');
    final searchController = TextEditingController();
    var primaryId = group['primary_id']?.toString() ??
        (ordered.isNotEmpty ? ordered.first['id'].toString() : '');
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(builder: (context, setDialogState) => AlertDialog(
        backgroundColor: _panel,
        title: Text('تعديل المجموعة وإضافة مواسم', style: TextStyle(color: _gold)),
        content: SizedBox(
          width: 520,
          height: 560,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            TextField(controller: nameController, style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(labelText: 'اسم المسلسل أو الفيلم')),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              value: ordered.any((r) => r['id'].toString() == primaryId)
                  ? primaryId : (ordered.isNotEmpty ? ordered.first['id'].toString() : null),
              dropdownColor: _panel,
              decoration: const InputDecoration(labelText: 'العنصر الرئيسي'),
              items: ordered.map((r) => DropdownMenuItem<String>(
                value: r['id'].toString(),
                child: Text(r['title']?.toString() ?? '', overflow: TextOverflow.ellipsis),
              )).toList(),
              onChanged: (v) { if (v != null) setDialogState(() => primaryId = v); },
            ),
            const SizedBox(height: 8),
            Text('العناصر داخل المجموعة — اسحب لتغيير الترتيب', style: TextStyle(color: _gold)),
            Expanded(child: ReorderableListView(
              onReorder: (oldIndex, newIndex) {
                setDialogState(() {
                  if (newIndex > oldIndex) newIndex--;
                  final item = ordered.removeAt(oldIndex);
                  ordered.insert(newIndex, item);
                });
              },
              children: [
                for (var i = 0; i < ordered.length; i++)
                  ListTile(
                    key: ValueKey('ordered-${ordered[i]['id']}'),
                    dense: true,
                    leading: CircleAvatar(radius: 13, child: Text('${i + 1}', style: const TextStyle(fontSize: 12))),
                    title: Text(ordered[i]['title']?.toString() ?? '',
                        maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white)),
                    trailing: IconButton(
                      icon: const Icon(Icons.remove_circle_outline, color: Colors.redAccent),
                      onPressed: () => setDialogState(() {
                        final removed = ordered.removeAt(i);
                        selectedIds.remove(removed['id'].toString());
                        if (primaryId == removed['id'].toString()) {
                          primaryId = ordered.isNotEmpty ? ordered.first['id'].toString() : '';
                        }
                      }),
                    ),
                  ),
              ],
            )),
            const Divider(color: Colors.white24),
            Text('إضافة سجلات أو مواسم أخرى', style: TextStyle(color: _gold)),
            TextField(
              controller: searchController,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(
                isDense: true,
                prefixIcon: Icon(Icons.search),
                hintText: 'ابحث عن مسلسل أو موسم لإضافته',
              ),
              onChanged: (_) => setDialogState(() {}),
            ),
            SizedBox(
              height: 145,
              child: ListView(
                children: [
                  for (final record in _records)
                    if (!selectedIds.contains(record['id'].toString()) &&
                        (searchController.text.trim().isEmpty ||
                         _normalize(record['title']?.toString() ?? '')
                             .contains(_normalize(searchController.text))))
                      CheckboxListTile(
                        dense: true,
                        value: false,
                        title: Text(record['title']?.toString() ?? '',
                            style: const TextStyle(color: Colors.white), maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        subtitle: Text(_memberLabel(record, ordered.length + 1),
                            style: const TextStyle(color: Colors.white54)),
                        onChanged: (checked) {
                          if (checked != true) return;
                          setDialogState(() {
                            ordered.add(Map<String, dynamic>.from(record));
                            selectedIds.add(record['id'].toString());
                            if (primaryId.isEmpty) primaryId = record['id'].toString();
                          });
                        },
                        controlAffinity: ListTileControlAffinity.leading,
                      ),
                ],
              ),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
          FilledButton(
            onPressed: ordered.length < 2 || nameController.text.trim().isEmpty
                ? null
                : () => Navigator.pop(dialogContext, {
                    'title': nameController.text.trim(),
                    'primary_id': primaryId,
                    'ordered': List<Map<String, dynamic>>.from(ordered),
                  }),
            child: const Text('حفظ المجموعة'),
          ),
        ],
      )),
    );
    nameController.dispose();
    searchController.dispose();
    if (result == null) return;
    setState(() => _saving = true);
    try {
      final orderedRecords = (result['ordered'] as List).cast<Map<String, dynamic>>();
      final ids = orderedRecords.map((r) => r['id'].toString()).toSet();
      final allGroups = await _loadAllGroups();

      // Absorb every entire existing group touched by a selected member.
      var changed = true;
      while (changed) {
        changed = false;
        for (final existing in allGroups) {
          if (existing['id']?.toString() == groupId ||
              existing['content_type']?.toString() != _type) continue;
          final existingMembers = (existing['members'] as List? ?? const [])
              .whereType<Map>().map((m) => m['id']?.toString() ?? '').toSet();
          if (existingMembers.any(ids.contains)) {
            for (final id in existingMembers) {
              if (ids.add(id)) {
                final record = byId[id];
                if (record != null) orderedRecords.add(Map<String, dynamic>.from(record));
                changed = true;
              }
            }
          }
        }
      }
      if (orderedRecords.length < 2) throw Exception('يجب أن تحتوي المجموعة على عنصرين على الأقل');
      final primary = orderedRecords.firstWhere(
          (r) => r['id'].toString() == result['primary_id'],
          orElse: () => orderedRecords.first);
      final updatedGroup = <String, dynamic>{
        'id': groupId.isEmpty ? DateTime.now().microsecondsSinceEpoch.toString() : groupId,
        'content_type': _type,
        'title': result['title'],
        'poster_url': primary['poster_url'],
        'primary_id': primary['id'].toString(),
        'members': [
          for (var i = 0; i < orderedRecords.length; i++)
            {'id': orderedRecords[i]['id'].toString(), 'order': i + 1,
             'label': _memberLabel(orderedRecords[i], i + 1)},
        ],
      };
      allGroups.removeWhere((existing) {
        if (existing['id']?.toString() == groupId) return true;
        if (existing['content_type']?.toString() != _type) return false;
        final memberIds = (existing['members'] as List? ?? const [])
            .whereType<Map>().map((m) => m['id']?.toString() ?? '').toSet();
        return memberIds.any(ids.contains);
      });
      allGroups.add(updatedGroup);
      await _persistGroups(allGroups);
      if (mounted) {
        setState(() { _selected.clear(); _saving = false; });
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('تم تحديث المجموعة وضم المواسم دون حذف أي بيانات')));
      }
      await _load();
    } catch (e) {
      if (mounted) setState(() => _saving = false);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر تحديث المجموعة: $e')));
    }
  }

  String _memberLabel(Map<String, dynamic> record, int order) {
    if (_type == 'series') {
      final number = _seasonNumbers[record['id']?.toString() ?? ''] ?? _variantNumber('${record['title'] ?? ''} ${record['source_page_url'] ?? ''}') ?? order;
      return 'الموسم $number';
    }
    final number = _variantNumber('${record['title'] ?? ''} ${record['source_page_url'] ?? ''}') ?? order;
    return 'الجزء $number';
  }

  Future<List<Map<String, dynamic>>> _loadAllGroups() async {
    final row = await AuthService.client.from('app_settings').select('setting_value')
        .eq('setting_key', _settingKey).maybeSingle();
    final raw = row?['setting_value'];
    final value = raw is Map
        ? Map<String, dynamic>.from(raw)
        : raw is String && raw.trim().isNotEmpty
            ? Map<String, dynamic>.from(jsonDecode(raw) as Map)
            : <String, dynamic>{};
    return (value['groups'] as List? ?? const []).whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e)).toList();
  }

  Future<void> _unmerge(Map<String, dynamic> group) async {
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      backgroundColor: _panel,
      title: const Text('فك الدمج'),
      content: Text('سيتم إظهار المحتويات كعناصر منفصلة مجدداً، دون حذف الحلقات أو السيرفرات.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('فك الدمج')),
      ],
    ));
    if (ok != true) return;
    setState(() => _saving = true);
    try {
      final all = await _loadAllGroups();
      all.removeWhere((g) => g['id']?.toString() == group['id']?.toString());
      await _persistGroups(all);
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر فك الدمج: $e')));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final suggestions = _suggestedGroups;
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: _bg,
        appBar: AppBar(
          backgroundColor: _bg,
          title: const Text('المحتوى المتشابه'),
          actions: [IconButton(onPressed: _loading || _saving ? null : _load, icon: const Icon(Icons.refresh))],
        ),
        body: _loading
            ? Center(child: CircularProgressIndicator(color: _gold))
            : Column(children: [
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'movie', label: Text('الأفلام'), icon: Icon(Icons.movie)),
                      ButtonSegment(value: 'series', label: Text('المسلسلات'), icon: Icon(Icons.tv)),
                    ],
                    selected: {_type},
                    onSelectionChanged: _saving ? null : (value) {
                      setState(() => _type = value.first);
                      _load();
                    },
                  ),
                ),

                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                  child: SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _saving ? null : _autoGroupSimilarContent,
                      icon: const Icon(Icons.auto_awesome),
                      label: const Text('الجمع التلقائي للمحتويات المتشابهة'),
                    ),
                  ),
                ),
                if (_selected.length > 1)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                    child: FilledButton.icon(
                      onPressed: _saving ? null : _createGroup,
                      icon: const Icon(Icons.merge_type),
                      label: Text('دمج وترتيب ${_selected.length} محتويات'),
                    ),
                  ),
                Expanded(child: ListView(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
                  children: [
                    if (_groups.isNotEmpty) ...[
                      Text('المجموعات المدمجة', style: TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 8),
                      for (final group in _groups)
                        Card(color: _panel, child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          child: Column(children: [
                            ListTile(
                              title: Text(group['title']?.toString() ?? '',
                                  style: const TextStyle(color: Colors.white)),
                              subtitle: Text('${(group['members'] as List? ?? const []).length} مواسم / أجزاء ضمن مجموعة واحدة',
                                  style: const TextStyle(color: Colors.white60)),
                            ),
                            Row(children: [
                              Expanded(child: TextButton.icon(
                                onPressed: _saving ? null : () => _editGroup(group),
                                icon: const Icon(Icons.edit),
                                label: const Text('تعديل وإضافة مواسم / أجزاء'),
                              )),
                              IconButton(
                                onPressed: _saving ? null : () => _unmerge(group),
                                icon: const Icon(Icons.call_split, color: Colors.orangeAccent),
                                tooltip: 'فك الدمج',
                              ),
                            ]),
                          ]),
                        )),
                      const Divider(color: Colors.white24),
                    ],
                    Text('المحتويات المتشابهة', style: TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    if (suggestions.isEmpty)
                      const Padding(padding: EdgeInsets.all(24), child: Text('لا توجد مجموعات متشابهة غير مدمجة حالياً', textAlign: TextAlign.center, style: TextStyle(color: Colors.white60))),
                    for (final group in suggestions) ...[
                      Card(color: _panel, child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          Text(group.first['title']?.toString() ?? '', style: TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                          for (final record in group)
                            CheckboxListTile(
                              dense: true,
                              value: _selected.contains(record['id']?.toString()),
                              onChanged: _saving ? null : (v) => setState(() {
                                final id = record['id'].toString();
                                if (v == true) _selected.add(id); else _selected.remove(id);
                              }),
                              title: Text(record['title']?.toString() ?? '', style: const TextStyle(color: Colors.white)),
                              subtitle: Text(record['release_year']?.toString() ?? _memberLabel(record, 1), style: const TextStyle(color: Colors.white54)),
                              controlAffinity: ListTileControlAffinity.leading,
                            ),
                        ]),
                      )),
                    ],
                  ],
                )),
                if (_saving) LinearProgressIndicator(color: _gold),
              ]),
      ),
    );
  }
}
, caseSensitive: false),
      '',
    ).trim().replaceAll(RegExp(r'\s+'), ' ');
  }

  Future<void> _autoGroupSimilarContent() async {
    if (_saving) return;
    final candidates = _autoGroupCandidates;
    if (candidates.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('ما في سجلات متشابهة كافية للجمع التلقائي')),
      );
      return;
    }
    final approved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: _panel,
        title: Text('مراجعة الجمع التلقائي', style: TextStyle(color: _gold)),
        content: SizedBox(
          width: 480,
          height: 420,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const Text(
              'سيتم جمع السجلات المتشابهة بالاسم في مجموعة واحدة لكل عنوان. لن تُحذف السجلات أو الحلقات أو السيرفرات.',
              style: TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 12),
            Expanded(child: ListView(children: [
              for (final items in candidates)
                Card(
                  color: const Color(0xFF292929),
                  child: ListTile(
                    title: Text(_autoGroupTitle(items), style: const TextStyle(color: Colors.white)),
                    subtitle: Text(items.map((r) => r['title']?.toString() ?? '').join(' • '),
                        style: const TextStyle(color: Colors.white60)),
                    trailing: Text(items.length.toString(),
                        style: TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                  ),
                ),
            ])),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('مراجعة لاحقاً')),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.auto_awesome),
            label: const Text('تأكيد جمع المجموعات'),
          ),
        ],
      ),
    );
    if (approved != true) return;

    setState(() => _saving = true);
    try {
      final allGroups = await _loadAllGroups();
      final candidateIds = candidates.expand((items) => items)
          .map((r) => r['id'].toString()).toSet();
      final updated = <Map<String, dynamic>>[
        ...allGroups.where((g) {
          if (g['content_type']?.toString() != _type) return true;
          final memberIds = (g['members'] as List? ?? const [])
              .whereType<Map>().map((m) => m['id']?.toString() ?? '').toSet();
          return !memberIds.any(candidateIds.contains);
        }),
      ];
      final recordsById = {for (final r in _records) r['id'].toString(): r};

      for (final candidate in candidates) {
        final ids = candidate.map((r) => r['id'].toString()).toSet();
        final touchedGroups = <Map<String, dynamic>>[];
        var expanded = true;
        while (expanded) {
          expanded = false;
          for (final old in allGroups) {
            if (old['content_type']?.toString() != _type ||
                touchedGroups.any((g) => g['id']?.toString() == old['id']?.toString())) continue;
            final oldIds = (old['members'] as List? ?? const [])
                .whereType<Map>().map((m) => m['id']?.toString() ?? '').toSet();
            if (oldIds.any(ids.contains)) {
              touchedGroups.add(old);
              for (final id in oldIds) {
                if (ids.add(id)) expanded = true;
              }
            }
          }
        }

        final members = <Map<String, dynamic>>[];
        for (final id in ids) {
          final record = recordsById[id];
          if (record != null) members.add(record);
        }
        if (members.length < 2) continue;
        members.sort((a, b) {
          final an = _variantNumber(a['title']?.toString() ?? '');
          final bn = _variantNumber(b['title']?.toString() ?? '');
          if (an != null && bn != null && an != bn) return an.compareTo(bn);
          if (an != null && bn == null) return -1;
          if (an == null && bn != null) return 1;
          return (a['created_at']?.toString() ?? '').compareTo(b['created_at']?.toString() ?? '');
        });

        final oldPrimary = touchedGroups.map((g) => g['primary_id']?.toString() ?? '')
            .firstWhere((id) => ids.contains(id), orElse: () => '');
        final primaryId = ids.contains(oldPrimary) ? oldPrimary : members.first['id'].toString();
        final primary = members.firstWhere((r) => r['id'].toString() == primaryId);
        final oldGroup = touchedGroups.isNotEmpty ? touchedGroups.first : null;
        updated.add({
          'id': oldGroup?['id']?.toString() ?? DateTime.now().microsecondsSinceEpoch.toString(),
          'content_type': _type,
          'title': _autoGroupTitle(candidate),
          'poster_url': primary['poster_url'],
          'primary_id': primaryId,
          'members': [
            for (var i = 0; i < members.length; i++)
              {'id': members[i]['id'].toString(), 'order': i + 1, 'label': _memberLabel(members[i], i + 1)},
          ],
        });
      }

      await _persistGroups(updated);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تم الجمع التلقائي لـ ' + candidates.length.toString() + ' مجموعة، دون حذف أي سجل أو حلقة أو سيرفر')),
        );
      }
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر تنفيذ الجمع التلقائي: ' + e.toString())),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _persistGroups(List<Map<String, dynamic>> next) async {
    await AuthService.client.from('app_settings').upsert({
      'setting_key': _settingKey,
      'setting_value': {'groups': next},
    }, onConflict: 'setting_key');
    if (mounted) setState(() => _groups = next.where((g) => g['content_type']?.toString() == _type).toList());
  }

  Future<void> _createGroup() async {
    if (_selected.length < 2 || _saving) return;
    final selectedRecords = _records.where((r) => _selected.contains(r['id']?.toString())).toList();
    if (selectedRecords.length < 2) return;
    final nameController = TextEditingController(text: selectedRecords.first['title']?.toString() ?? '');
    var ordered = List<Map<String, dynamic>>.from(selectedRecords);
    var primaryId = ordered.first['id'].toString();
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(builder: (context, setDialogState) => AlertDialog(
        backgroundColor: _panel,
        title: Text('دمج المحتويات وترتيبها', style: TextStyle(color: _gold)),
        content: SizedBox(
          width: 440,
          height: 430,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            TextField(controller: nameController, style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(labelText: 'الاسم الرئيسي', labelStyle: TextStyle(color: Colors.white70))),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              value: primaryId,
              dropdownColor: _panel,
              decoration: const InputDecoration(labelText: 'المحتوى الرئيسي'),
              items: ordered.map((r) => DropdownMenuItem(
                value: r['id'].toString(),
                child: Text(r['title']?.toString() ?? 'بدون عنوان', overflow: TextOverflow.ellipsis),
              )).toList(),
              onChanged: (v) { if (v != null) setDialogState(() => primaryId = v); },
            ),
            const SizedBox(height: 12),
            Text('رتّب المواسم أو الأجزاء بالسحب', style: TextStyle(color: _gold)),
            const SizedBox(height: 8),
            Expanded(child: ReorderableListView(
              onReorder: (oldIndex, newIndex) {
                setDialogState(() {
                  if (newIndex > oldIndex) newIndex--;
                  final item = ordered.removeAt(oldIndex);
                  ordered.insert(newIndex, item);
                });
              },
              children: [
                for (var i = 0; i < ordered.length; i++)
                  ListTile(
                    key: ValueKey(ordered[i]['id']),
                    dense: true,
                    leading: CircleAvatar(radius: 13, child: Text('${i + 1}', style: const TextStyle(fontSize: 12))),
                    title: Text(ordered[i]['title']?.toString() ?? '', style: const TextStyle(color: Colors.white), maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: const Icon(Icons.drag_handle, color: Colors.white54),
                  ),
              ],
            )),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
          FilledButton(onPressed: () {
            if (nameController.text.trim().isEmpty) return;
            Navigator.pop(dialogContext, {'title': nameController.text.trim(), 'primary_id': primaryId, 'ordered': ordered});
          }, child: const Text('تأكيد الدمج')),
        ],
      )),
    );
    nameController.dispose();
    if (result == null) return;
    setState(() => _saving = true);
    try {
      final orderedRecords = (result['ordered'] as List).cast<Map<String, dynamic>>();
      final primary = orderedRecords.firstWhere((r) => r['id'].toString() == result['primary_id']);
      final group = <String, dynamic>{
        'id': DateTime.now().microsecondsSinceEpoch.toString(),
        'content_type': _type,
        'title': result['title'],
        'poster_url': primary['poster_url'],
        'primary_id': result['primary_id'],
        'members': [
          for (var i = 0; i < orderedRecords.length; i++)
            {
              'id': orderedRecords[i]['id'].toString(),
              'order': i + 1,
              'label': _memberLabel(orderedRecords[i], i + 1),
            },
        ],
      };
      final allGroups = await _loadAllGroups();
      allGroups.add(group);
      await _persistGroups(allGroups);
      if (mounted) {
        setState(() { _selected.clear(); _saving = false; });
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم إنشاء المجموعة دون حذف أي محتوى أو سيرفر')));
      }
      await _load();
    } catch (e) {
      if (mounted) setState(() => _saving = false);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر حفظ الدمج: $e')));
    }
  }

  Future<void> _editGroup(Map<String, dynamic> group) async {
    if (_saving) return;
    final groupId = group['id']?.toString() ?? '';
    final currentMembers = (group['members'] as List? ?? const [])
        .whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
      ..sort((a, b) => ((a['order'] as num?)?.toInt() ?? 0)
          .compareTo((b['order'] as num?)?.toInt() ?? 0));
    final byId = {for (final r in _records) r['id'].toString(): r};
    final ordered = <Map<String, dynamic>>[
      for (final m in currentMembers)
        if (byId.containsKey(m['id']?.toString()))
          Map<String, dynamic>.from(byId[m['id'].toString()]!),
    ];
    final selectedIds = ordered.map((r) => r['id'].toString()).toSet();
    final nameController = TextEditingController(text: group['title']?.toString() ?? '');
    final searchController = TextEditingController();
    var primaryId = group['primary_id']?.toString() ??
        (ordered.isNotEmpty ? ordered.first['id'].toString() : '');
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(builder: (context, setDialogState) => AlertDialog(
        backgroundColor: _panel,
        title: Text('تعديل المجموعة وإضافة مواسم', style: TextStyle(color: _gold)),
        content: SizedBox(
          width: 520,
          height: 560,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            TextField(controller: nameController, style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(labelText: 'اسم المسلسل أو الفيلم')),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              value: ordered.any((r) => r['id'].toString() == primaryId)
                  ? primaryId : (ordered.isNotEmpty ? ordered.first['id'].toString() : null),
              dropdownColor: _panel,
              decoration: const InputDecoration(labelText: 'العنصر الرئيسي'),
              items: ordered.map((r) => DropdownMenuItem<String>(
                value: r['id'].toString(),
                child: Text(r['title']?.toString() ?? '', overflow: TextOverflow.ellipsis),
              )).toList(),
              onChanged: (v) { if (v != null) setDialogState(() => primaryId = v); },
            ),
            const SizedBox(height: 8),
            Text('العناصر داخل المجموعة — اسحب لتغيير الترتيب', style: TextStyle(color: _gold)),
            Expanded(child: ReorderableListView(
              onReorder: (oldIndex, newIndex) {
                setDialogState(() {
                  if (newIndex > oldIndex) newIndex--;
                  final item = ordered.removeAt(oldIndex);
                  ordered.insert(newIndex, item);
                });
              },
              children: [
                for (var i = 0; i < ordered.length; i++)
                  ListTile(
                    key: ValueKey('ordered-${ordered[i]['id']}'),
                    dense: true,
                    leading: CircleAvatar(radius: 13, child: Text('${i + 1}', style: const TextStyle(fontSize: 12))),
                    title: Text(ordered[i]['title']?.toString() ?? '',
                        maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white)),
                    trailing: IconButton(
                      icon: const Icon(Icons.remove_circle_outline, color: Colors.redAccent),
                      onPressed: () => setDialogState(() {
                        final removed = ordered.removeAt(i);
                        selectedIds.remove(removed['id'].toString());
                        if (primaryId == removed['id'].toString()) {
                          primaryId = ordered.isNotEmpty ? ordered.first['id'].toString() : '';
                        }
                      }),
                    ),
                  ),
              ],
            )),
            const Divider(color: Colors.white24),
            Text('إضافة سجلات أو مواسم أخرى', style: TextStyle(color: _gold)),
            TextField(
              controller: searchController,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(
                isDense: true,
                prefixIcon: Icon(Icons.search),
                hintText: 'ابحث عن مسلسل أو موسم لإضافته',
              ),
              onChanged: (_) => setDialogState(() {}),
            ),
            SizedBox(
              height: 145,
              child: ListView(
                children: [
                  for (final record in _records)
                    if (!selectedIds.contains(record['id'].toString()) &&
                        (searchController.text.trim().isEmpty ||
                         _normalize(record['title']?.toString() ?? '')
                             .contains(_normalize(searchController.text))))
                      CheckboxListTile(
                        dense: true,
                        value: false,
                        title: Text(record['title']?.toString() ?? '',
                            style: const TextStyle(color: Colors.white), maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        subtitle: Text(_memberLabel(record, ordered.length + 1),
                            style: const TextStyle(color: Colors.white54)),
                        onChanged: (checked) {
                          if (checked != true) return;
                          setDialogState(() {
                            ordered.add(Map<String, dynamic>.from(record));
                            selectedIds.add(record['id'].toString());
                            if (primaryId.isEmpty) primaryId = record['id'].toString();
                          });
                        },
                        controlAffinity: ListTileControlAffinity.leading,
                      ),
                ],
              ),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
          FilledButton(
            onPressed: ordered.length < 2 || nameController.text.trim().isEmpty
                ? null
                : () => Navigator.pop(dialogContext, {
                    'title': nameController.text.trim(),
                    'primary_id': primaryId,
                    'ordered': List<Map<String, dynamic>>.from(ordered),
                  }),
            child: const Text('حفظ المجموعة'),
          ),
        ],
      )),
    );
    nameController.dispose();
    searchController.dispose();
    if (result == null) return;
    setState(() => _saving = true);
    try {
      final orderedRecords = (result['ordered'] as List).cast<Map<String, dynamic>>();
      final ids = orderedRecords.map((r) => r['id'].toString()).toSet();
      final allGroups = await _loadAllGroups();

      // Absorb every entire existing group touched by a selected member.
      var changed = true;
      while (changed) {
        changed = false;
        for (final existing in allGroups) {
          if (existing['id']?.toString() == groupId ||
              existing['content_type']?.toString() != _type) continue;
          final existingMembers = (existing['members'] as List? ?? const [])
              .whereType<Map>().map((m) => m['id']?.toString() ?? '').toSet();
          if (existingMembers.any(ids.contains)) {
            for (final id in existingMembers) {
              if (ids.add(id)) {
                final record = byId[id];
                if (record != null) orderedRecords.add(Map<String, dynamic>.from(record));
                changed = true;
              }
            }
          }
        }
      }
      if (orderedRecords.length < 2) throw Exception('يجب أن تحتوي المجموعة على عنصرين على الأقل');
      final primary = orderedRecords.firstWhere(
          (r) => r['id'].toString() == result['primary_id'],
          orElse: () => orderedRecords.first);
      final updatedGroup = <String, dynamic>{
        'id': groupId.isEmpty ? DateTime.now().microsecondsSinceEpoch.toString() : groupId,
        'content_type': _type,
        'title': result['title'],
        'poster_url': primary['poster_url'],
        'primary_id': primary['id'].toString(),
        'members': [
          for (var i = 0; i < orderedRecords.length; i++)
            {'id': orderedRecords[i]['id'].toString(), 'order': i + 1,
             'label': _memberLabel(orderedRecords[i], i + 1)},
        ],
      };
      allGroups.removeWhere((existing) {
        if (existing['id']?.toString() == groupId) return true;
        if (existing['content_type']?.toString() != _type) return false;
        final memberIds = (existing['members'] as List? ?? const [])
            .whereType<Map>().map((m) => m['id']?.toString() ?? '').toSet();
        return memberIds.any(ids.contains);
      });
      allGroups.add(updatedGroup);
      await _persistGroups(allGroups);
      if (mounted) {
        setState(() { _selected.clear(); _saving = false; });
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('تم تحديث المجموعة وضم المواسم دون حذف أي بيانات')));
      }
      await _load();
    } catch (e) {
      if (mounted) setState(() => _saving = false);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر تحديث المجموعة: $e')));
    }
  }

  String _memberLabel(Map<String, dynamic> record, int order) {
    if (_type == 'series') {
      final number = _seasonNumbers[record['id']?.toString() ?? ''] ?? _variantNumber('${record['title'] ?? ''} ${record['source_page_url'] ?? ''}') ?? order;
      return 'الموسم $number';
    }
    final number = _variantNumber('${record['title'] ?? ''} ${record['source_page_url'] ?? ''}') ?? order;
    return 'الجزء $number';
  }

  Future<List<Map<String, dynamic>>> _loadAllGroups() async {
    final row = await AuthService.client.from('app_settings').select('setting_value')
        .eq('setting_key', _settingKey).maybeSingle();
    final raw = row?['setting_value'];
    final value = raw is Map
        ? Map<String, dynamic>.from(raw)
        : raw is String && raw.trim().isNotEmpty
            ? Map<String, dynamic>.from(jsonDecode(raw) as Map)
            : <String, dynamic>{};
    return (value['groups'] as List? ?? const []).whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e)).toList();
  }

  Future<void> _unmerge(Map<String, dynamic> group) async {
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      backgroundColor: _panel,
      title: const Text('فك الدمج'),
      content: Text('سيتم إظهار المحتويات كعناصر منفصلة مجدداً، دون حذف الحلقات أو السيرفرات.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('فك الدمج')),
      ],
    ));
    if (ok != true) return;
    setState(() => _saving = true);
    try {
      final all = await _loadAllGroups();
      all.removeWhere((g) => g['id']?.toString() == group['id']?.toString());
      await _persistGroups(all);
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر فك الدمج: $e')));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final suggestions = _suggestedGroups;
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: _bg,
        appBar: AppBar(
          backgroundColor: _bg,
          title: const Text('المحتوى المتشابه'),
          actions: [IconButton(onPressed: _loading || _saving ? null : _load, icon: const Icon(Icons.refresh))],
        ),
        body: _loading
            ? Center(child: CircularProgressIndicator(color: _gold))
            : Column(children: [
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'movie', label: Text('الأفلام'), icon: Icon(Icons.movie)),
                      ButtonSegment(value: 'series', label: Text('المسلسلات'), icon: Icon(Icons.tv)),
                    ],
                    selected: {_type},
                    onSelectionChanged: _saving ? null : (value) {
                      setState(() => _type = value.first);
                      _load();
                    },
                  ),
                ),
                if (_selected.length > 1)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                    child: FilledButton.icon(
                      onPressed: _saving ? null : _createGroup,
                      icon: const Icon(Icons.merge_type),
                      label: Text('دمج وترتيب ${_selected.length} محتويات'),
                    ),
                  ),
                Expanded(child: ListView(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
                  children: [
                    if (_groups.isNotEmpty) ...[
                      Text('المجموعات المدمجة', style: TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 8),
                      for (final group in _groups)
                        Card(color: _panel, child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          child: Column(children: [
                            ListTile(
                              title: Text(group['title']?.toString() ?? '',
                                  style: const TextStyle(color: Colors.white)),
                              subtitle: Text('${(group['members'] as List? ?? const []).length} مواسم / أجزاء ضمن مجموعة واحدة',
                                  style: const TextStyle(color: Colors.white60)),
                            ),
                            Row(children: [
                              Expanded(child: TextButton.icon(
                                onPressed: _saving ? null : () => _editGroup(group),
                                icon: const Icon(Icons.edit),
                                label: const Text('تعديل وإضافة مواسم / أجزاء'),
                              )),
                              IconButton(
                                onPressed: _saving ? null : () => _unmerge(group),
                                icon: const Icon(Icons.call_split, color: Colors.orangeAccent),
                                tooltip: 'فك الدمج',
                              ),
                            ]),
                          ]),
                        )),
                      const Divider(color: Colors.white24),
                    ],
                    Text('المحتويات المتشابهة', style: TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    if (suggestions.isEmpty)
                      const Padding(padding: EdgeInsets.all(24), child: Text('لا توجد مجموعات متشابهة غير مدمجة حالياً', textAlign: TextAlign.center, style: TextStyle(color: Colors.white60))),
                    for (final group in suggestions) ...[
                      Card(color: _panel, child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          Text(group.first['title']?.toString() ?? '', style: TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                          for (final record in group)
                            CheckboxListTile(
                              dense: true,
                              value: _selected.contains(record['id']?.toString()),
                              onChanged: _saving ? null : (v) => setState(() {
                                final id = record['id'].toString();
                                if (v == true) _selected.add(id); else _selected.remove(id);
                              }),
                              title: Text(record['title']?.toString() ?? '', style: const TextStyle(color: Colors.white)),
                              subtitle: Text(record['release_year']?.toString() ?? _memberLabel(record, 1), style: const TextStyle(color: Colors.white54)),
                              controlAffinity: ListTileControlAffinity.leading,
                            ),
                        ]),
                      )),
                    ],
                  ],
                )),
                if (_saving) LinearProgressIndicator(color: _gold),
              ]),
      ),
    );
  }
}
