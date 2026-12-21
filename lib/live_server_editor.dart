import 'package:flutter/material.dart';
import 'catalogue_order.dart';
import 'live_request_parser.dart';
import 'live_audio_url.dart';

Map<String, dynamic> newLiveServerDraft(int order) => {
  'server_name': '', 'stream_url': '', 'audio_url': '', 'sort_order': order,
  'is_active': true, 'user_agent': '', 'referer': '', 'origin': '', 'cookie': '',
  'drm_key': '', 'license_url': '', 'request_headers': <String, dynamic>{},
};

/// Edits caller-owned drafts. Collapsing details never discards header values.
class LiveServerDraftsEditor extends StatefulWidget {
  final List<Map<String, dynamic>> drafts;
  const LiveServerDraftsEditor({super.key, required this.drafts});

  @override
  State<LiveServerDraftsEditor> createState() => _LiveServerDraftsEditorState();
}

class _LiveServerDraftsEditorState extends State<LiveServerDraftsEditor> {
  List<Map<String, dynamic>> get drafts => widget.drafts;

  String _name(Map<String, dynamic> draft, int i) {
    final name = draft['server_name']?.toString().trim() ?? '';
    return name.isEmpty ? 'S${draft['sort_order'] ?? i + 1}' : name;
  }

  Future<void> _reorder() async {
    final snapshot = List<Map<String, dynamic>>.from(drafts);
    final rows = <Map<String,dynamic>>[
      for (var i = 0; i < snapshot.length; i++)
        {'id': '$i', 'name': _name(snapshot[i], i),
         'sort_order': int.tryParse('${snapshot[i]['sort_order']}') ?? i + 1}
    ]..sort((a,b)=>(a['sort_order'] as int).compareTo(b['sort_order'] as int));
    await editOrder(context, 'ترتيب السيرفرات', rows, persist: (ordered) async {
      if (!mounted) return;
      setState(() {
        drafts
          ..clear()
          ..addAll(ordered.map((row) => snapshot[int.parse(row['id'].toString())]));
        for (var i = 0; i < drafts.length; i++) {
          drafts[i]['sort_order'] = i + 1;
        }
      });
    });
  }

  Widget _field(Map<String,dynamic> draft, String key, String label, {
    TextInputType? keyboard, int maxLines = 1, String? Function(String?)? validator,
  }) => TextFormField(
    key: ValueKey('$key-${draft['_paste_rev'] ?? 0}-${key == 'sort_order' ? draft['sort_order'] : ''}'),
    initialValue: draft[key]?.toString() ?? '',
    keyboardType: keyboard, maxLines: maxLines, validator: validator,
    decoration: InputDecoration(labelText: label),
    onChanged: (value) => draft[key] = value,
  );

  Widget _card(Map<String,dynamic> draft, int index) => Card(
    key: ObjectKey(draft),
    margin: const EdgeInsets.symmetric(vertical: 5),
    child: Padding(padding: const EdgeInsets.all(8), child: Column(children: [
      Row(children: [
        Expanded(child: Text(_name(draft, index), style: const TextStyle(fontWeight: FontWeight.bold))),
        if (drafts.length > 1) IconButton(
          tooltip: 'حذف هذا السيرفر', icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
          onPressed: () => setState(() => drafts.remove(draft))),
      ]),
      _field(draft,'server_name','اسم السيرفر (اختياري)'),
      _field(draft,'stream_url','رابط السيرفر',keyboard: TextInputType.url),
      _field(draft,'audio_url','رابط الصوت المنفصل (اختياري)',keyboard: TextInputType.url,validator: liveAudioUrlError),
      _field(draft,'sort_order','رقم ترتيب السيرفر',keyboard: TextInputType.number),
      Align(alignment: AlignmentDirectional.centerStart, child: TextButton.icon(
        icon: const Icon(Icons.content_paste), label: const Text('لصق معلومات السيرفر'),
        onPressed: () async {
          final parsed = await pasteLiveHttpRequest(context,
            initialScheme: Uri.tryParse(draft['stream_url']?.toString() ?? '')?.scheme ?? 'https');
          if (parsed == null || !mounted || !drafts.contains(draft)) return;
          setState(() {draft.addAll(parsed); draft['_paste_rev'] = ((draft['_paste_rev'] as int?) ?? 0) + 1;});
        })),
      ExpansionTile(
        maintainState: true,
        onExpansionChanged: (_) => setState(() {}),
        tilePadding: EdgeInsets.zero,
        title: const Text('معلومات السيرفر المتقدمة'),
        children: [
          _field(draft,'user_agent','User-Agent'),
          _field(draft,'referer','Referer'),
          _field(draft,'origin','Origin'),
          _field(draft,'cookie','Cookie',maxLines: 2),
          _field(draft,'drm_key','DRM Key (اختياري)'),
          _field(draft,'license_url','رابط DRM License (اختياري)'),
          TextFormField(
            key: ValueKey('headers-${draft['_paste_rev'] ?? 0}'),
            initialValue: liveHeaderText(draft['request_headers']),
            minLines: 2, maxLines: 5,
            decoration: const InputDecoration(labelText: 'Headers إضافية (سطر لكل ترويسة)'),
            onChanged: (value) {
              final headers = <String,dynamic>{};
              for (final line in value.split(RegExp(r'\r?\n'))) {
                final separator=line.indexOf(':');
                if(separator<=0) continue;
                final key=line.substring(0,separator).trim(), val=line.substring(separator+1).trim();
                if(key.isNotEmpty && val.isNotEmpty) headers[key]=val;
              }
              draft['request_headers']=headers;
            },
          ),
        ],
      ),
    ])),
  );

  @override
  Widget build(BuildContext context) => Column(children: [
    if (drafts.length > 1) OutlinedButton.icon(
      onPressed: _reorder, icon: const Icon(Icons.reorder), label: const Text('ترتيب السيرفرات')),
    for (var i=0;i<drafts.length;i++) _card(drafts[i],i),
    TextButton.icon(icon: const Icon(Icons.add), label: const Text('إضافة سيرفر آخر'),
      onPressed: () => setState(() {
        final maxOrder = drafts.fold<int>(0,(max,row) {
          final n=int.tryParse('${row['sort_order']}')??0;
          return n>max?n:max;
        });
        drafts.add(newLiveServerDraft(maxOrder+1));
      })),
  ]);
}
