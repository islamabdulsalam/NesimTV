import 'dart:ui' as ui;
import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'transparent_overlay_image.dart';

const String _overlayBucket = 'tv-channel-overlays';

Widget _blurRegion(Map<String,dynamic> item,double width) {
  final strength=(item['strength'] as num?)?.toDouble()??12;
  final sigma=(strength*width/900).clamp(1.0,60.0).toDouble();
  return ClipRect(child:BackdropFilter(
    filter:ui.ImageFilter.blur(sigmaX:sigma,sigmaY:sigma),
    child:const ColoredBox(color:Colors.transparent),
  ));
}

class TvChannelOverlayService {
  static SupabaseClient get _client => Supabase.instance.client;
  static final ValueNotifier<Map<String, dynamic>?> editorPreview = ValueNotifier(null);

  static Future<void> setChannelPublished(String channelId, bool published) async {
    await _client.from('channels').update({'is_published': published}).eq('id', channelId);
  }

  static Future<List<Map<String, dynamic>>> load(String channelId) async {
    if (channelId.trim().isEmpty) return [];
    try {
      final row = await _client.from('tv_channel_overlays')
          .select('config').eq('channel_id', channelId).maybeSingle()
          .timeout(const Duration(seconds: 5));
      final config = row?['config'];
      if (config is! Map || config['items'] is! List) return [];
      return (config['items'] as List).whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item)).toList();
    } catch (_) { return []; }
  }

  static Future<List<Map<String, dynamic>>> loadForEditor(String channelId) async {
    if (channelId.trim().isEmpty) return [];
    try {
      final draft = await _client.from('tv_channel_overlay_drafts')
          .select('config').eq('channel_id', channelId).maybeSingle()
          .timeout(const Duration(seconds: 5));
      final draftConfig = draft?['config'];
      if (draftConfig is Map && draftConfig['items'] is List) {
        return (draftConfig['items'] as List).whereType<Map>()
            .map((item) => Map<String, dynamic>.from(item)).toList();
      }
      return load(channelId);
    } catch (_) { return load(channelId); }
  }

  static Future<Map<String, double>> loadVideoPosition(String channelId) async {
    const fallback = {'x': 0.0, 'y': 0.0};
    if (channelId.trim().isEmpty) return fallback;
    try {
      final draft = await _client.from('tv_channel_overlay_drafts')
          .select('config').eq('channel_id', channelId).maybeSingle()
          .timeout(const Duration(seconds: 5));
      var config = draft?['config'];
      var position = config is Map ? config['video_position'] : null;
      if (position is! Map) {
        final published = await _client.from('tv_channel_overlays')
            .select('config').eq('channel_id', channelId).maybeSingle()
            .timeout(const Duration(seconds: 5));
        config = published?['config'];
        position = config is Map ? config['video_position'] : null;
      }
      if (position is! Map) return fallback;
      return {
        'x': (double.tryParse(position['x']?.toString() ?? '') ?? 0).clamp(-0.25, 0.25).toDouble(),
        'y': (double.tryParse(position['y']?.toString() ?? '') ?? 0).clamp(-0.25, 0.25).toDouble(),
      };
    } catch (_) {
      return fallback;
    }
  }

  static Future<void> saveVideoPosition(String channelId, double x, double y) async {
    if (channelId.trim().isEmpty) throw StateError('معرّف القناة غير صالح');
    final draft = await _client.from('tv_channel_overlay_drafts')
        .select('config').eq('channel_id', channelId).maybeSingle();
    var config = draft?['config'];
    if (config is! Map) {
      final published = await _client.from('tv_channel_overlays')
          .select('config').eq('channel_id', channelId).maybeSingle();
      config = published?['config'];
    }
    final items = config is Map && config['items'] is List
        ? (config['items'] as List).whereType<Map>()
            .map((item) => Map<String, dynamic>.from(item)).toList()
        : <Map<String, dynamic>>[];
    await _client.from('tv_channel_overlay_drafts').upsert({
      'channel_id': channelId,
      'config': {
        'version': 1,
        'items': items,
        'video_position': {
          'x': x.clamp(-0.25, 0.25).toDouble(),
          'y': y.clamp(-0.25, 0.25).toDouble(),
        },
      },
      'updated_by': _client.auth.currentUser?.id,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, onConflict: 'channel_id');
    await _client.rpc('publish_tv_channel_overlay', params: {'p_channel_id': channelId});
  }

  static Future<void> saveDraft(String channelId, List<Map<String, dynamic>> items) async {
    final existing = await _client.from('tv_channel_overlay_drafts')
        .select('config').eq('channel_id', channelId).maybeSingle();
    final existingConfig = existing?['config'];
    var videoPosition = existingConfig is Map ? existingConfig['video_position'] : null;
    if (videoPosition is! Map) {
      final published = await _client.from('tv_channel_overlays')
          .select('config').eq('channel_id', channelId).maybeSingle();
      final publishedConfig = published?['config'];
      videoPosition = publishedConfig is Map ? publishedConfig['video_position'] : null;
    }
    final config = <String, dynamic>{'version': 1, 'items': items};
    if (videoPosition is Map) config['video_position'] = Map<String, dynamic>.from(videoPosition);
    await _client.from('tv_channel_overlay_drafts').upsert({
      'channel_id': channelId,
      'config': config,
      'updated_by': _client.auth.currentUser?.id,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, onConflict: 'channel_id');
  }

  static Future<void> publish(String channelId, List<Map<String, dynamic>> items) async {
    await saveDraft(channelId, items);
    await _client.rpc('publish_tv_channel_overlay', params: {'p_channel_id': channelId});
  }

  static Future<String> uploadImage(String channelId) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.image, allowMultiple: false, withData: true,
    );
    if (result == null || result.files.isEmpty) throw StateError('لم يتم اختيار صورة');
    final file = result.files.single;
    final Uint8List? bytes = file.bytes;
    if (bytes == null || bytes.isEmpty) throw StateError('تعذر قراءة الصورة');
    if (bytes.length > 5 * 1024 * 1024) throw StateError('حجم الصورة يجب ألا يتجاوز 5 ميغابايت');
    final extension = (file.extension ?? 'png').toLowerCase();
    const allowed = {'png', 'jpg', 'jpeg', 'webp'};
    if (!allowed.contains(extension)) throw StateError('صيغة الصورة غير مدعومة');
    final path = '$channelId/${DateTime.now().microsecondsSinceEpoch}.$extension';
    final contentType = extension == 'jpg' || extension == 'jpeg' ? 'image/jpeg' : 'image/$extension';
    await _client.storage.from(_overlayBucket).uploadBinary(
      path, bytes, fileOptions: FileOptions(contentType: contentType, upsert: false),
    );
    return _client.storage.from(_overlayBucket).getPublicUrl(path);
  }
}

class TvChannelOverlayLayer extends StatelessWidget {
  final List<Map<String, dynamic>> items;
  final ValueChanged<int>? onImageReady;
  const TvChannelOverlayLayer({super.key, required this.items, this.onImageReady});

  static double _number(dynamic value, double fallback) =>
      double.tryParse(value?.toString() ?? '') ?? fallback;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: LayoutBuilder(builder: (context, constraints) {
        final w = constraints.maxWidth, h = constraints.maxHeight;
        return Stack(fit: StackFit.expand, children: [
          for (var i = 0; i < items.length; i++)
            if (items[i]['visible'] != false) _buildItem(items[i], w, h, i),
        ]);
      }),
    );
  }

  Widget _buildItem(Map<String, dynamic> item, double viewportWidth, double viewportHeight, int index) {
    final x = _number(item['x'], .72).clamp(0.0, .98).toDouble();
    final y = _number(item['y'], .06).clamp(0.0, .98).toDouble();
    final width = _number(item['w'], .18).clamp(.02, 1.0).toDouble();
    final height = _number(item['h'], .12).clamp(.02, 1.0).toDouble();
    final opacity = _number(item['opacity'], 1).clamp(0.0, 1.0).toDouble();
    final left = x * viewportWidth, top = y * viewportHeight;
    final actualWidth = (width * viewportWidth).clamp(1.0, viewportWidth).toDouble();
    final actualHeight = (height * viewportHeight).clamp(1.0, viewportHeight).toDouble();
    final child = item['type']=='blur' ? _blurRegion(item,viewportWidth) : item['type'] == 'image'
        ? TransparentOverlayImage.network(item['url']?.toString() ?? '',
            opacity: opacity, removeBlackBackground: item['remove_black_background'] != false,
            onReady: () => onImageReady?.call(index))
        : FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(item['text']?.toString() ?? '', maxLines: 2,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Color(int.tryParse(item['color']?.toString() ?? '') ?? 0xFFFFFFFF),
                fontSize: (_number(item['fontSize'], 24) * viewportWidth / 900).clamp(8.0, 80.0).toDouble(),
                fontWeight: FontWeight.bold,
                shadows: const [Shadow(color: Colors.black87, blurRadius: 4, offset: Offset(1, 1))],
              ),
            ),
          );
    return Positioned(left: left, top: top, width: actualWidth, height: actualHeight,
      child: item['type'] == 'image' ? child : Opacity(opacity: opacity, child: child));
  }
}

class TvChannelOverlayEditorPage extends StatefulWidget {
  final String channelId;
  final String channelTitle;
  final bool channelIsPublished;
  final VoidCallback? onChannelPublicationChanged;
  const TvChannelOverlayEditorPage({super.key, required this.channelId, required this.channelTitle, this.channelIsPublished = true, this.onChannelPublicationChanged});
  @override
  State<TvChannelOverlayEditorPage> createState() => _TvChannelOverlayEditorPageState();
}

class _TvChannelOverlayEditorPageState extends State<TvChannelOverlayEditorPage> {
  final List<Map<String, dynamic>> _items = [];
  int _selected = -1;
  bool _loading = true, _saving = false, _preview = false, _settingsExpanded = true;
  late bool _channelIsPublished = widget.channelIsPublished;
  Timer? _draftSaveTimer;

  double _n(dynamic value, double fallback) => double.tryParse(value?.toString() ?? '') ?? fallback;

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    final items = await TvChannelOverlayService.loadForEditor(widget.channelId);
    if (!mounted) return;
    setState(() { _items..clear()..addAll(items); _selected = _items.isEmpty ? -1 : 0; _loading = false; });
    _syncPreview(persist: false);
  }

  void _syncPreview({bool persist = true}) {
    TvChannelOverlayService.editorPreview.value = {
      'channel_id': widget.channelId,
      'items': _items.map((item) => Map<String, dynamic>.from(item)).toList(),
    };
    if (!persist || _loading || _saving) return;
    _draftSaveTimer?.cancel();
    _draftSaveTimer = Timer(const Duration(milliseconds: 650), () async {
      try { await TvChannelOverlayService.saveDraft(widget.channelId, _items); } catch (_) {}
    });
  }

  @override
  void dispose() {
    final hadPendingDraft = _draftSaveTimer?.isActive ?? false;
    _draftSaveTimer?.cancel();
    if (hadPendingDraft) unawaited(TvChannelOverlayService.saveDraft(widget.channelId, _items).catchError((_) {}));
    if (TvChannelOverlayService.editorPreview.value?['channel_id'] == widget.channelId) {
      TvChannelOverlayService.editorPreview.value = null;
    }
    super.dispose();
  }

  void _message(String value, {bool error = false}) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(value), backgroundColor: error ? Colors.red.shade800 : const Color(0xFF333333),
    ));
  }

  Future<void> _addText() async {
    if (_items.any((item) => item['type'] == 'text')) { _message('يمكن إضافة نص واحد فقط'); return; }
    final controller = TextEditingController();
    final value = await showDialog<String>(context: context, builder: (context) => AlertDialog(
      backgroundColor: const Color(0xFF191919),
      title: const Text('إضافة نص', style: TextStyle(color: Colors.white)),
      content: TextField(controller: controller, autofocus: true,
        style: const TextStyle(color: Colors.white),
        decoration: const InputDecoration(hintText: 'اكتب النص هنا', hintStyle: TextStyle(color: Colors.white54))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        ElevatedButton(onPressed: () => Navigator.pop(context, controller.text.trim()), child: const Text('إضافة')),
      ],
    ));
    controller.dispose();
    if (value == null || value.isEmpty) return;
    setState(() {
      _items.add({'id':'text-${DateTime.now().microsecondsSinceEpoch}','type':'text','text':value,
        'x':.68,'y':.08,'w':.25,'h':.12,'fontSize':26,'opacity':1.0,'visible':true,'color':'4294967295'});
      _selected = _items.length - 1;
    });
    _syncPreview();
  }

  void _addBlur(){
    setState((){
      _items.insert(0,{'id':'blur-${DateTime.now().microsecondsSinceEpoch}','type':'blur',
        'x':.4,'y':.35,'w':.2,'h':.14,'visible':true,'opacity':1.0,'strength':12.0});
      _selected=0;
      _preview=false;
      _settingsExpanded=true;
    });
    _syncPreview();
  }

  Future<void> _addImage() async {
    if (_items.where((item) => item['type'] == 'image').length >= 2) { _message('الحد الأقصى صورتان لكل قناة'); return; }
    try {
      final url = await TvChannelOverlayService.uploadImage(widget.channelId);
      if (!mounted) return;
      setState(() {
        _items.add({'id':'image-${DateTime.now().microsecondsSinceEpoch}','type':'image','url':url,
          'x':.72,'y':.05,'w':.18,'h':.18,'opacity':1.0,'visible':true,'remove_black_background':true});
        _selected = _items.length - 1;
      });
      _syncPreview();
    } catch (error) {
      if (mounted) _message(error.toString().replaceFirst('Bad state: ', ''), error: true);
    }
  }

  Future<void> _saveDraft() async {
    _draftSaveTimer?.cancel();
    setState(() => _saving = true);
    try {
      await TvChannelOverlayService.saveDraft(widget.channelId, _items);
      if (mounted) _message('تم حفظ المسودة، ولم تظهر للمشاهدين');
    } catch (error) {
      if (mounted) _message('تعذر حفظ المسودة: $error', error: true);
    } finally { if (mounted) setState(() => _saving = false); }
  }

  Future<void> _toggleChannelPublication() async {
    setState(() => _saving = true);
    try {
      await TvChannelOverlayService.setChannelPublished(widget.channelId, !_channelIsPublished);
      if (!mounted) return;
      setState(() => _channelIsPublished = !_channelIsPublished);
      widget.onChannelPublicationChanged?.call();
      _message(_channelIsPublished ? 'تم نشر القناة للعامة' : 'أصبحت القناة متاحة للإدارة فقط');
    } catch (error) {
      if (mounted) _message('تعذر تغيير حالة نشر القناة: $error', error: true);
    } finally { if (mounted) setState(() => _saving = false); }
  }

  Future<void> _publish() async {
    setState(() => _saving = true);
    try {
      _draftSaveTimer?.cancel();
      await TvChannelOverlayService.publish(widget.channelId, _items);
      if (mounted) {
        _message('تم نشر الطبقات على القناة');
        TvChannelOverlayService.editorPreview.value = null;
        Navigator.pop(context, true);
      }
    } catch (error) {
      if (mounted) _message('تعذر نشر التعديلات: $error', error: true);
    } finally { if (mounted) setState(() => _saving = false); }
  }

  void _moveSelected(DragUpdateDetails details, Size size) {
    if (_selected < 0 || _selected >= _items.length || size.width <= 0 || size.height <= 0) return;
    setState(() {
      final item = _items[_selected];
      item['x'] = (_n(item['x'], .5) + details.delta.dx / size.width).clamp(0.0, 1.0 - _n(item['w'], .18));
      item['y'] = (_n(item['y'], .1) + details.delta.dy / size.height).clamp(0.0, 1.0 - _n(item['h'], .12));
    });
    _syncPreview();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // This route is intentionally transparent so the live channel player
      // underneath remains visible while the admin edits overlay layers.
      backgroundColor: Colors.transparent,
      appBar: null,
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SafeArea(
              child: LayoutBuilder(
              builder: (context, constraints) {
                final size = Size(constraints.maxWidth, constraints.maxHeight);
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    for (int i = 0; i < _items.length; i++)
                      if (_items[i]['visible'] != false)
                        Positioned(
                          left: _n(_items[i]['x'], .5) * size.width,
                          top: _n(_items[i]['y'], .1) * size.height,
                          width: _n(_items[i]['w'], .18) * size.width,
                          height: _n(_items[i]['h'], .12) * size.height,
                          child: GestureDetector(
                            behavior: HitTestBehavior.translucent,
                            onPanUpdate: _preview
                                ? null
                                : (details) {
                                    setState(() => _selected = i);
                                    _moveSelected(details, size);
                                  },
                            onTap: _preview ? null : () => setState(() => _selected = i),
                            child: Container(
                              decoration: BoxDecoration(
                                border: !_preview && _selected == i
                                    ? Border.all(color: const Color(0xFFD6AC55), width: 2)
                                    : null,
                              ),
                              child: _items[i]['type'] == 'image'
                                  ? TransparentOverlayImage.network(_items[i]['url'].toString(),
                                      opacity: _n(_items[i]['opacity'], 1),
                                      removeBlackBackground: _items[i]['remove_black_background'] != false)
                                  : Opacity(
                                opacity: _n(_items[i]['opacity'], 1).clamp(0.0, 1.0).toDouble(),
                                child: _items[i]['type']=='blur' ? _blurRegion(_items[i],size.width) : FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          _items[i]['text']?.toString() ?? '',
                                          style: TextStyle(
                                            color: Color(int.tryParse(_items[i]['color']?.toString() ?? '') ?? 0xFFFFFFFF),
                                            fontSize: (_n(_items[i]['fontSize'], 24) * size.width / 900)
                                                .clamp(8.0, 80.0).toDouble(),
                                            fontWeight: FontWeight.bold,
                                            shadows: const [Shadow(color: Colors.black, blurRadius: 4)],
                                          ),
                                        ),
                                      ),
                              ),
                            ),
                          ),
                        ),
                    if (!_preview)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: SafeArea(
                          top: false,
                          child: Container(
                            color: const Color(0xEE191919),
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  children: [
                                    IconButton(
                                      tooltip: 'رجوع',
                                      onPressed: () => Navigator.maybePop(context),
                                      icon: const Icon(Icons.arrow_back, color: Colors.white70),
                                    ),
                                    Expanded(
                                      child: Text('طبقات القناة • ${widget.channelTitle}',
                                        maxLines: 1, overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                                    ),
                                    TextButton.icon(
                                      onPressed: () => setState(() => _preview = !_preview),
                                      icon: Icon(Icons.visibility, color: const Color(0xFFD6AC55)),
                                      label: const Text('معاينة', style: TextStyle(color: Color(0xFFD6AC55))),
                                    ),
                                  ],
                                ),
                                Wrap(
                                  alignment: WrapAlignment.center,
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    OutlinedButton.icon(
                                      onPressed: _saving || _loading ? null : _toggleChannelPublication,
                                      icon: Icon(_channelIsPublished ? Icons.visibility_off : Icons.public),
                                      label: Text(_channelIsPublished ? 'إخفاء عن العامة' : 'نشر القناة'),
                                    ),
                                    OutlinedButton.icon(
                                      onPressed: _saving || _loading ? null : _saveDraft,
                                      icon: const Icon(Icons.save_outlined),
                                      label: const Text('حفظ كمسودة'),
                                    ),
                                    ElevatedButton.icon(
                                      onPressed: _saving || _loading ? null : _publish,
                                      icon: const Icon(Icons.publish),
                                      label: const Text('نشر التعديلات'),
                                    ),
                                    OutlinedButton.icon(
                                      onPressed: _addText,
                                      icon: const Icon(Icons.text_fields),
                                      label: const Text('إضافة نص'),
                                    ),
                                    OutlinedButton.icon(
                                      onPressed: _addBlur,
                                      icon: const Icon(Icons.blur_on),
                                      label: const Text('إضافة تمويه'),
                                    ),
                                    OutlinedButton.icon(
                                      onPressed: _addImage,
                                      icon: const Icon(Icons.add_photo_alternate),
                                      label: const Text('إضافة صورة'),
                                    ),
                                    if (_selected >= 0 && _selected < _items.length)
                                      OutlinedButton.icon(
                                        onPressed: () {
                                          setState(() {
                                            _items.removeAt(_selected);
                                            _selected = _items.isEmpty ? -1 : 0;
                                          });
                                          _syncPreview();
                                        },
                                        icon: const Icon(Icons.delete_outline),
                                        label: const Text('حذف'),
                                      ),
                                  ],
                                ),
                                if (_selected >= 0 && _selected < _items.length)
                                  _settingsPanel(_items[_selected]),
                              ],
                            ),
                          ),
                        ),
                      )
                    else
                      Positioned(
                        bottom: 12,
                        left: 12,
                        right: 12,
                        child: SafeArea(
                          top: false,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(color: const Color(0xEE191919), borderRadius: BorderRadius.circular(12)),
                            child: Row(
                              children: [
                                const Expanded(child: Text('معاينة الطبقات قبل النشر', style: TextStyle(color: Colors.white70))),
                                TextButton.icon(
                                  onPressed: () => setState(() => _preview = false),
                                  icon: const Icon(Icons.edit, color: Color(0xFFD6AC55)),
                                  label: const Text('العودة للتحرير', style: TextStyle(color: Color(0xFFD6AC55))),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
            ),
    );
  }

  Widget _settingsPanel(Map<String,dynamic> item) {
    final isText = item['type'] == 'text';
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.38,
      ),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 8),
        decoration: const BoxDecoration(
          color: Color(0xF2191919),
          borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    isText ? 'إعدادات النص' : item['type']=='blur'?'إعدادات التمويه':'إعدادات الصورة',
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                  ),
                ),
                TextButton.icon(
                  onPressed: () => setState(() => _settingsExpanded = !_settingsExpanded),
                  icon: Icon(_settingsExpanded ? Icons.expand_more : Icons.expand_less, color: const Color(0xFFD6AC55)),
                  label: Text(_settingsExpanded ? 'تصغير' : 'عرض الإعدادات', style: const TextStyle(color: Color(0xFFD6AC55))),
                ),
                const Text('إظهار', style: TextStyle(color: Colors.white70, fontSize: 12)),
                Switch(
                  value: item['visible'] != false,
                  onChanged: (v) { setState(() => item['visible'] = v); _syncPreview(); },
                  activeColor: const Color(0xFFD6AC55),
                ),
              ],
            ),
            if (_settingsExpanded)
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _slider('الموقع الأفقي', _n(item['x'], .5), 0,
                        (1 - _n(item['w'], .18)).clamp(.02, 1.0).toDouble(),
                        (v) { setState(() => item['x'] = v); _syncPreview(); }),
                      _slider('الموقع العمودي', _n(item['y'], .1), 0,
                        (1 - _n(item['h'], .12)).clamp(.02, 1.0).toDouble(),
                        (v) { setState(() => item['y'] = v); _syncPreview(); }),
                      _slider('العرض', _n(item['w'], .18), .04, .8,
                        (v) { setState(() {item['w']=v;item['x']=_n(item['x'],0).clamp(0.0,1-v).toDouble();}); _syncPreview(); }),
                      _slider('الارتفاع', _n(item['h'], .12), .04, .8,
                        (v) { setState(() {item['h']=v;item['y']=_n(item['y'],0).clamp(0.0,1-v).toDouble();}); _syncPreview(); }),
                      if(item['type']=='blur')
                        _slider('شدّة التمويه',_n(item['strength'],12),1,40,
                          (v){setState(()=>item['strength']=v);_syncPreview();})
                      else
                      _slider('الشفافية', _n(item['opacity'], 1), .1, 1,
                        (v) { setState(() => item['opacity'] = v); _syncPreview(); }),
                      if (item['type']=='image')
                        SwitchListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: const Text('إزالة الخلفية السوداء',style: TextStyle(color: Colors.white,fontSize:12)),
                          value: item['remove_black_background'] != false,
                          onChanged: (v) { setState(() => item['remove_black_background'] = v); _syncPreview(); },
                        ),
                      if (isText)
                        _slider('حجم الخط', _n(item['fontSize'], 24), 10, 72,
                          (v) { setState(() => item['fontSize'] = v); _syncPreview(); }),
                      const Padding(
                        padding: EdgeInsets.only(top: 4),
                        child: Text('اسحب العنصر داخل شاشة المعاينة لتغيير مكانه',
                          style: TextStyle(color: Colors.white54, fontSize: 11)),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _slider(String label,double value,double min,double max,ValueChanged<double> onChanged) {
    return Row(children:[
      SizedBox(width:68,child:Text(label,style:const TextStyle(color:Colors.white70,fontSize:12))),
      Expanded(child:Slider(value:value.clamp(min,max).toDouble(),min:min,max:max,onChanged:onChanged,activeColor:const Color(0xFFD6AC55))),
      SizedBox(width:42,child:Text(value <= 1 ? '${(value*100).round()}%' : value.round().toString(),textAlign:TextAlign.end,style:const TextStyle(color:Colors.white54,fontSize:11))),
    ]);
  }
}
