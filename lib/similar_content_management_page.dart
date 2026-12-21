import 'season_numbers.dart';
import 'similar_families.dart';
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
  final _searchController = TextEditingController();
  String _searchQuery = '';
  bool _loading = true;
  bool _saving = false;
  List<Map<String, dynamic>> _records = [];
  List<Map<String, dynamic>> _groups = [];
  final Set<String> _selected = <String>{};
  final Map<String, int> _seasonNumbers = <String, int>{};
  final Map<String, Set<int>> _seasonLists = {};

  Color get _bg => const Color(0xFF101010);
  Color get _panel => const Color(0xFF1C1C1C);
  Color get _gold => const Color(0xFFD6AD55);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _setSearch(String value) => setState(() => _searchQuery = value);

  String _normalize(String value) => similarTitleKey(value);

  int? _variantNumber(String value) {
    final text=normalizeSeasonWords(value).toLowerCase().replaceAll(RegExp(r'[\u064B-\u065F\u0670]'),'')
      .replaceAll('أ','ا').replaceAll('إ','ا').replaceAll('آ','ا')
      .replaceAll('١','1').replaceAll('٢','2').replaceAll('٣','3').replaceAll('٤','4')
      .replaceAll('٥','5').replaceAll('٦','6').replaceAll('٧','7').replaceAll('٨','8')
      .replaceAll('٩','9').replaceAll('٠','0');
    final patterns=[
      RegExp(r'(?:الموسم|موسم|season|sezon|الجزء|جزء|part)\s*[-:#.]?\s*(\d{1,3}|الاول|الاولى|الثاني|الثانية|الثالث|الثالثة|الرابع|الرابعة|الخامس|الخامسة|السادس|السادسة|السابع|السابعة|الثامن|الثامنة|التاسع|التاسعة|العاشر|العاشرة|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)'),
      RegExp(r'\bS\s*[-_.#]?\s*(\d{1,3})\b'),
      RegExp(r'\b(\d{1,3})\s*\.?\s*(?:season|sezon)\b')
    ];
    const ordinals={'الاول':1,'الاولى':1,'الثاني':2,'الثانية':2,'الثالث':3,'الثالثة':3,'الرابع':4,'الرابعة':4,'الخامس':5,'الخامسة':5,'السادس':6,'السادسة':6,'السابع':7,'السابعة':7,'الثامن':8,'الثامنة':8,'التاسع':9,'التاسعة':9,'العاشر':10,'العاشرة':10,'first':1,'second':2,'third':3,'fourth':4,'fifth':5,'sixth':6,'seventh':7,'eighth':8,'ninth':9,'tenth':10};
    for(final pattern in patterns){
      final match=pattern.firstMatch(text); if(match==null)continue;
      final raw=match.group(1)??''; final number=int.tryParse(raw);
      if(number!=null)return number; if(ordinals[raw]!=null)return ordinals[raw];
    }
    return null;
  }

  int? _explicitSeasonNumber(Map<String,dynamic> record){
    // The season encoded in the record title/source is authoritative. A related
    // seasons row often starts at 1 for every imported season-record, so it must
    // not override "Season 2" in the record title.
    return _variantNumber('${record['title']??''} ${record['source_page_url']??''}') ??
      _seasonNumbers[record['id']?.toString()??''];
  }

  int _recordSeasonNumber(Map<String,dynamic> record,int fallback){
    return _explicitSeasonNumber(record) ?? fallback;
  }

  String _baseTitle(String value) => similarBaseTitle(value);

  Future<void> _load() async {
    if (mounted) setState(() { _loading = true; _selected.clear(); });
    try {
      final table = _type == 'movie' ? 'movies' : 'series';
      final rows = await fetchAllSimilarPages<Map<String, dynamic>>(
        (start, end) async => await AuthService.client.from(table)
          .select('id,title,poster_url,release_year,source_page_url,created_at')
          .order('id').range(start, end));
      rows.sort((a, b) => (b['created_at']?.toString() ?? '')
          .compareTo(a['created_at']?.toString() ?? ''));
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
          ? await fetchAllSimilarPages<Map<String, dynamic>>(
              (start, end) async => await AuthService.client.from('seasons')
                .select('series_id,season_number').order('id').range(start, end))
          : <dynamic>[];
      final seasonNumbers = <String, int>{};
      final seasonLists = <String, Set<int>>{};
      for (final season in seasons) {
        final id = season['series_id']?.toString() ?? '';
        final number = int.tryParse(season['season_number']?.toString() ?? '');
        if (id.isNotEmpty && number != null) {
          seasonLists.putIfAbsent(id, () => <int>{}).add(number);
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
        _seasonLists..clear()..addAll(seasonLists);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر تحميل المحتوى المتشابه: $e')));
    }
  }

  List<List<Map<String, dynamic>>> get _suggestedGroups =>
      similarFamilies(_records, _groups)
        ..sort((a, b) => b.length.compareTo(a.length));

  List<List<Map<String,dynamic>>> _automaticCandidates(
      List<Map<String,dynamic>> groups) =>
      similarFamilies(_records, groups, automatic: true)
          .where((items) {
        final numbers = items.map((record) => _variantNumber(
          '${record['title'] ?? ''} ${record['source_page_url'] ?? ''}'))
          .whereType<int>().toSet();
        return numbers.length > 1;
      }).toList();

  List<Map<String,dynamic>> _orderedFamily(List<Map<String,dynamic>> family) =>
      [...family]..sort((x, y) {
        final nx = _recordSeasonNumber(x, 999999);
        final ny = _recordSeasonNumber(y, 999999);
        if (nx != ny) return nx.compareTo(ny);
        return (x['created_at']?.toString() ?? '').compareTo(y['created_at']?.toString() ?? '');
      });

  String _seasonSummary(Map<String, dynamic> record) {
    if (_type != 'series') return record['release_year']?.toString() ?? '';
    final seasons = (_seasonLists[record['id'].toString()] ?? <int>{}).toList()..sort();
    return seasons.length > 1
        ? 'المواسم ${seasons.join('، ')}'
        : _memberLabel(record, seasons.isEmpty ? 1 : seasons.first);
  }

  String _familySummary(List<Map<String, dynamic>> family) {
    if (_type != 'series') return '${family.length} سجل';
    final seasons = <int>{};
    for (final record in family) {
      final actual = _seasonLists[record['id'].toString()] ?? <int>{};
      if (actual.length > 1) {
        seasons.addAll(actual);
      } else {
        final number = _explicitSeasonNumber(record);
        if (number != null) seasons.add(number);
      }
    }
    return '${family.length} سجل • ${seasons.length} موسم معروف';
  }

  String _autoGroupTitle(List<Map<String,dynamic>> records){
    final title=_baseTitle(records.first['title']?.toString()??'');
    return title.isEmpty?'مجموعة جديدة':title;
  }

  Future<void> _autoGroupSimilarContent() async {
    if(_saving)return;
    final candidates=_automaticCandidates(_groups);
    if(candidates.isEmpty){
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('لا توجد مجموعات جديدة مؤهلة للدمج التلقائي')));
      return;
    }
    final approved=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
      backgroundColor:_panel,title:Text('مراجعة الدمج التلقائي',style:TextStyle(color:_gold)),
      content:SizedBox(width:480,height:420,child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        const Text('سيتم جمع السجلات المتطابقة بعد إزالة رقم الموسم من الاسم. سيتم أيضاً توحيد المجموعات التلقائية المجزّأة للعنوان نفسه. المجموعات اليدوية لن تتغير، ولن تُحذف أي سجلات أو حلقات أو سيرفرات.',style:TextStyle(color:Colors.white70)),
        const SizedBox(height:12),Expanded(child:ListView(children:[
          for(final items in candidates) Card(color:const Color(0xFF292929),child:ListTile(
            title:Text(_baseTitle(items.first['title']?.toString()??''),style:const TextStyle(color:Colors.white)),
            subtitle:Text(items.map((r)=>r['title']?.toString()??'').join(' • '),style:const TextStyle(color:Colors.white60)),
            trailing:Text(items.length.toString(),style:TextStyle(color:_gold,fontWeight:FontWeight.bold)),
          ))
        ]))
      ])),
      actions:[
        TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton.icon(onPressed:()=>Navigator.pop(ctx,true),icon:const Icon(Icons.auto_awesome),label:const Text('تأكيد دمج الجميع'))
      ]
    ));
    if(approved!=true)return;
    setState(()=>_saving=true);
    try{
      final allGroups=await _loadAllGroups();
      final latestCandidates = _automaticCandidates(allGroups
          .where((g) => g['content_type']?.toString() == _type).toList());
      final absorbed = <String>{};
      final created=<Map<String,dynamic>>[];
      for (final candidate in candidates) {
        final ids = candidate.map((r) => r['id'].toString()).toSet();
        if (!latestCandidates.any((current) =>
            current.length == ids.length &&
            current.every((r) => ids.contains(r['id'].toString())))) continue;
        final members = _orderedFamily(candidate);
        final primary=members.first;
        final title=_baseTitle(primary['title']?.toString()??'');
        created.add({
          'id':DateTime.now().microsecondsSinceEpoch.toString()+'_${created.length}',
          'content_type':_type,'merge_mode':'automatic',
          'title':title.isEmpty?primary['title']:title,
          'poster_url':primary['poster_url'],'primary_id':primary['id'].toString(),
          'members':[for(var i=0;i<members.length;i++){
            'id':members[i]['id'].toString(),'order':i+1,'label':_memberLabel(members[i],i+1)
          }]
        });
        for (final group in allGroups) {
          if (group['content_type'] == _type &&
              group['merge_mode'] == 'automatic' &&
              similarGroupMemberIds(group).any(ids.contains)) {
            absorbed.add(group['id'].toString());
          }
        }
      }
      if(created.isEmpty)throw StateError('لم يتم إنشاء مجموعات جديدة؛ ربما أُضيفت السجلات إلى مجموعات أخرى.');
      await _persistGroups([...allGroups.where((g) => !absorbed.contains(g['id'].toString())),...created]);
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تم إنشاء ${created.length} مجموعة تلقائياً مع الحفاظ على جميع البيانات.')));
      await _load();
    }catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تنفيذ الدمج التلقائي: $e')));
    }finally{if(mounted)setState(()=>_saving=false);}
  }

  Future<void> _unmergeAllAutomaticGroups() async {
    if(_saving)return;
    final all=await _loadAllGroups();
    final automatic=all.where((g)=>g['content_type']?.toString()==_type && g['merge_mode']?.toString()=='automatic').toList();
    if(automatic.isEmpty){
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('لا توجد مجموعات دمج تلقائي لفكها.')));
      return;
    }
    final approved=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
      backgroundColor:_panel,title:const Text('فك الدمج التلقائي للجميع'),
      content:Text('سيتم فك ${automatic.length} مجموعة تلقائية في قسم ${_type=='series'?'المسلسلات':'الأفلام'} فقط. المجموعات اليدوية والسجلات والبوسترات والحلقات والسيرفرات ستبقى محفوظة.'),
      actions:[
        TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(style:FilledButton.styleFrom(backgroundColor:Colors.deepOrange),onPressed:()=>Navigator.pop(ctx,true),child:const Text('فك دمج الجميع'))
      ]
    ));
    if(approved!=true)return;
    setState(()=>_saving=true);
    try{
      final latest=await _loadAllGroups();final before=latest.length;
      latest.removeWhere((g)=>g['content_type']?.toString()==_type && g['merge_mode']?.toString()=='automatic');
      await _persistGroups(latest);await _load();
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تم فك ${before-latest.length} مجموعة تلقائية دون حذف أي بيانات.')));
    }catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر فك الدمج التلقائي: $e')));
    }finally{if(mounted)setState(()=>_saving=false);}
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
    final selectedIds = expandSimilarSelection(_selected, _groups);
    final selectedRecords = _records.where((r) => selectedIds.contains(r['id']?.toString())).toList();
    if (selectedRecords.length != selectedIds.length) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('بعض عناصر المجموعة غير متاحة. حدّث القائمة قبل الدمج.')));
      return;
    }
    if (selectedRecords.length < 2) return;
    var ordered = _orderedFamily(selectedRecords);
    final nameController = TextEditingController(text: _baseTitle(ordered.first['title']?.toString() ?? ''));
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
        'merge_mode': 'manual',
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
      final ids = orderedRecords.map((r) => r['id'].toString()).toSet();
      final touched = allGroups.where((g) => g['content_type'] == _type &&
          similarGroupMemberIds(g).any(ids.contains)).toList();
      if (touched.any((g) => !ids.containsAll(similarGroupMemberIds(g)))) {
        throw StateError('تغيّرت إحدى المجموعات أثناء المراجعة. حدّث القائمة وأعد المحاولة.');
      }
      allGroups.removeWhere(touched.contains);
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
                if (record == null) throw StateError('بعض عناصر المجموعة غير متاحة. حدّث القائمة قبل الدمج.');
                orderedRecords.add(Map<String, dynamic>.from(record));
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
        'merge_mode': 'manual',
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
      // Each member is a separate source record. When its title has no season
      // marker, use its stable position instead of the first seasons-table row,
      // which is commonly "1" on every imported record.
      final number = _variantNumber('${record['title'] ?? ''} ${record['source_page_url'] ?? ''}') ?? order;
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
    final recordsById = {
      for (final record in _records) record['id'].toString(): record,
    };
    final suggestions = _suggestedGroups.where((family) =>
      matchesSimilarSearch([
        _autoGroupTitle(family),
        for (final record in family) record['title']?.toString() ?? '',
      ], _searchQuery)).toList();
    final visibleGroups = _groups.where((group) =>
      matchesSimilarSearch([
        group['title']?.toString() ?? '',
        for (final id in similarGroupMemberIds(group))
          recordsById[id]?['title']?.toString() ?? '',
      ], _searchQuery)).toList();
    final groupedIds = _groups.expand(similarGroupMemberIds).toSet();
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
            : ListView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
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
                  padding: const EdgeInsets.only(bottom: 8),
                  child: TextField(
                    controller: _searchController,
                    onChanged: _setSearch,
                    textInputAction: TextInputAction.search,
                    style: const TextStyle(color: Colors.white),
                    decoration: InputDecoration(
                      hintText: _type == 'movie'
                          ? 'بحث عن فيلم أو مجموعة'
                          : 'بحث عن مسلسل أو مجموعة مواسم',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _searchQuery.isEmpty ? null : IconButton(
                        tooltip: 'مسح البحث',
                        icon: const Icon(Icons.close),
                        onPressed: () {
                          _searchController.clear();
                          _setSearch('');
                        },
                      ),
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Column(children: [
                    SizedBox(width: double.infinity, child: OutlinedButton.icon(
                      onPressed: _saving ? null : _autoGroupSimilarContent,
                      icon: const Icon(Icons.auto_awesome),
                      label: const Text('الدمج التلقائي لجميع المتشابهات'),
                    )),
                    const SizedBox(height: 7),
                    SizedBox(width: double.infinity, child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(foregroundColor: Colors.deepOrangeAccent,side: const BorderSide(color: Colors.deepOrangeAccent)),
                      onPressed: _saving ? null : _unmergeAllAutomaticGroups,
                      icon: const Icon(Icons.call_split),
                      label: const Text('فك الدمج التلقائي للجميع'),
                    )),
                  ]),
                ),
                if (_selected.length > 1)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: FilledButton.icon(
                      onPressed: _saving ? null : _createGroup,
                      icon: const Icon(Icons.merge_type),
                      label: Text('دمج وترتيب ${_selected.length} محتويات'),
                    ),
                  ),
                    if (visibleGroups.isNotEmpty) ...[
                      Text('المجموعات المدمجة', style: TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 8),
                      for (final group in visibleGroups)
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
                      Padding(padding: const EdgeInsets.all(24), child: Text(
                        _searchQuery.trim().isEmpty
                            ? 'لا توجد مجموعات متشابهة تحتاج إلى توحيد حالياً'
                            : 'لا توجد مجموعات متشابهة مطابقة للبحث',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white60),
                      )),
                    for (final group in suggestions) ...[
                      Card(color: _panel, child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          Row(children: [
                            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(_autoGroupTitle(group), style: TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                              Text(_familySummary(group), style: const TextStyle(color: Colors.white60)),
                            ])),
                            TextButton(
                              onPressed: _saving ? null : () => setState(() {
                                final ids = group.map((r) => r['id'].toString()).toSet();
                                if (_selected.containsAll(ids)) {
                                  _selected.removeAll(ids);
                                } else {
                                  _selected.addAll(ids);
                                }
                              }),
                              child: Text(group.every((r) => _selected.contains(r['id'].toString())) ? 'إلغاء التحديد' : 'تحديد الكل'),
                            ),
                          ]),
                          for (final record in _orderedFamily(group))
                            CheckboxListTile(
                              dense: true,
                              value: _selected.contains(record['id']?.toString()),
                              onChanged: _saving ? null : (v) => setState(() {
                                final id = record['id'].toString();
                                if (v == true) _selected.add(id); else _selected.remove(id);
                              }),
                              title: Text(record['title']?.toString() ?? '', style: const TextStyle(color: Colors.white)),
                              subtitle: Text('${_seasonSummary(record)}${groupedIds.contains(record['id'].toString()) ? ' • مدمج سابقاً' : ''}', style: const TextStyle(color: Colors.white54)),
                              controlAffinity: ListTileControlAffinity.leading,
                            ),
                        ]),
                      )),
                    ],
                if (_saving) LinearProgressIndicator(color: _gold),
              ]),
      ),
    );
  }
}
