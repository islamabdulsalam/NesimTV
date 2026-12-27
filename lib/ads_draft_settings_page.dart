import 'dart:convert';

import 'package:flutter/material.dart';

import 'admin_auth_service.dart';
import 'app_theme.dart';

/// إعدادات مسودة فقط؛ لا تُرسل أي طلبات إعلانية ولا تحتوي على مفاتيح إنتاج.
class AdsSettingsDraft {
  static const providers = ['unity', 'admob', 'applovin'];
  static const formats = ['banner', 'interstitial', 'rewarded'];
  static const placements = ['home', 'navigation', 'optional'];
  static const editions = ['sham_tv', 'sham_tv_plus'];

  final String provider;
  final Set<String> selectedFormats;
  final String placement;
  final int intervalMinutes;
  final bool preview;

  const AdsSettingsDraft({
    this.provider = 'unity',
    this.selectedFormats = const {},
    this.placement = 'home',
    this.intervalMinutes = 15,
    this.preview = false,
  });

  factory AdsSettingsDraft.fromValue(dynamic value) {
    if (value is String) {
      try { value = jsonDecode(value); } catch (_) { return const AdsSettingsDraft(); }
    }
    if (value is! Map) return const AdsSettingsDraft();
    final provider = value['provider'];
    final placement = value['placement'];
    final rawFormats = value['formats'];
    final minutes = int.tryParse(value['interval_minutes'].toString()) ?? 15;
    return AdsSettingsDraft(
      provider: providers.contains(provider) ? provider as String : 'unity',
      placement: placements.contains(placement) ? placement as String : 'home',
      selectedFormats: rawFormats is List
          ? rawFormats.whereType<String>().where(formats.contains).toSet()
          : <String>{},
      intervalMinutes: minutes.clamp(5, 120).toInt(),
      preview: value['preview'] == true,
    );
  }

  Map<String, dynamic> toValue() => {
    'version': 1,
    'mode': 'preview_only',
    'live_enabled': false,
    'provider': provider,
    'formats': formats.where(selectedFormats.contains).toList(),
    'placement': placement,
    'interval_minutes': intervalMinutes,
    'preview': preview,
  };

  AdsSettingsDraft copyWith({
    String? provider,
    Set<String>? selectedFormats,
    String? placement,
    int? intervalMinutes,
    bool? preview,
  }) => AdsSettingsDraft(
    provider: provider ?? this.provider,
    selectedFormats: selectedFormats ?? this.selectedFormats,
    placement: placement ?? this.placement,
    intervalMinutes: intervalMinutes ?? this.intervalMinutes,
    preview: preview ?? this.preview,
  );

  /// لا يمكن لهذه المسودة تفعيل أي إعلانات حقيقية.
  bool get canRequestLiveAds => false;
}

/// نفس جدول الإعدادات الحالي، قراءة واحدة للإدارتين وحفظ صف النسخة المختارة فقط.
class AdsDraftSettingsStore {
  static const _keys = {
    'sham_tv': 'ads_settings_draft_sham_tv',
    'sham_tv_plus': 'ads_settings_draft_sham_tv_plus',
  };

  static void _checkAdmin() {
    if (!AuthService.isLoggedIn || !AuthService.isAdmin) {
      throw StateError('يلزم حساب إدارة لعرض أو تعديل المسودة.');
    }
  }

  static Future<Map<String, AdsSettingsDraft>> load() async {
    _checkAdmin();
    final rows = await AuthService.client.from('app_settings')
        .select('setting_key,setting_value')
        .inFilter('setting_key', _keys.values.toList());
    final result = {
      for (final edition in AdsSettingsDraft.editions)
        edition: const AdsSettingsDraft(),
    };
    for (final row in rows) {
      for (final entry in _keys.entries) {
        if (row['setting_key'] == entry.value) {
          result[entry.key] = AdsSettingsDraft.fromValue(row['setting_value']);
        }
      }
    }
    return result;
  }

  static Future<void> save(String edition, AdsSettingsDraft draft) async {
    _checkAdmin();
    final key = _keys[edition];
    if (key == null) throw ArgumentError.value(edition);
    await AuthService.client.from('app_settings').upsert(
      {'setting_key': key, 'setting_value': draft.toValue()},
      onConflict: 'setting_key',
    );
  }
}

class AdsDraftSettingsPage extends StatefulWidget {
  const AdsDraftSettingsPage({super.key});

  @override
  State<AdsDraftSettingsPage> createState() => _AdsDraftSettingsPageState();
}

class _AdsDraftSettingsPageState extends State<AdsDraftSettingsPage> {
  static const _providerLabels = {
    'unity': 'Unity Ads',
    'admob': 'Google AdMob',
    'applovin': 'AppLovin',
  };
  static const _formatLabels = {
    'banner': 'بانر',
    'interstitial': 'ملء الشاشة',
    'rewarded': 'فيديو بمكافأة',
  };
  static const _placementLabels = {
    'home': 'الرئيسية',
    'navigation': 'بين الصفحات',
    'optional': 'إجراء اختياري',
  };
  Map<String, AdsSettingsDraft> _drafts = {};
  final Set<String> _dirty = {};
  String _edition = 'sham_tv';
  bool _loading = true, _saving = false;
  String? _error;
  AdsSettingsDraft get _draft => _drafts[_edition] ?? const AdsSettingsDraft();

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    setState(() { _loading = true; _error = null; });
    try {
      final values = await AdsDraftSettingsStore.load();
      if (!mounted) return;
      setState(() { _drafts = values; _dirty.clear(); _loading = false; });
    } catch (e) {
      if (!mounted) return;
      setState(() { _error = 'تعذر تحميل المسودات: $e'; _loading = false; });
    }
  }

  void _change(AdsSettingsDraft draft) {
    setState(() { _drafts[_edition] = draft; _dirty.add(_edition); });
  }

  Future<void> _save() async {
    if (_saving || !_dirty.contains(_edition)) return;
    final edition = _edition;
    final draft = _draft;
    setState(() => _saving = true);
    try {
      await AdsDraftSettingsStore.save(edition, draft);
      if (!mounted) return;
      setState(() => _dirty.remove(edition));
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم حفظ المسودة. لا توجد إعلانات فعلية.')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر الحفظ: $e')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _select(String title, String value, Map<String, String> options,
      ValueChanged<String> onChanged) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: DropdownButtonFormField<String>(
      key: ValueKey('$title:$value'),
      initialValue: value, isExpanded: true,
      decoration: InputDecoration(labelText: title, border: const OutlineInputBorder()),
      items: options.entries.map((e) => DropdownMenuItem(
        value: e.key, child: Text(e.value),
      )).toList(),
      onChanged: _saving ? null : (v) { if (v != null) onChanged(v); },
    ),
  );

  @override
  Widget build(BuildContext context) {
    final permitted = AuthService.isLoggedIn && AuthService.isAdmin;
    final draft = _draft;
    return Scaffold(
      appBar: AppBar(
        title: const Text('إدارة الإعلانات'),
        foregroundColor: AppTheme.color('text'),
        backgroundColor: AppTheme.background,
      ),
      backgroundColor: AppTheme.background,
      body: !permitted ? const Center(child: Text('للإدارة فقط'))
          : _loading ? const Center(child: CircularProgressIndicator())
          : _error != null ? Center(child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_error!, textAlign: TextAlign.center),
                TextButton(onPressed: _load, child: const Text('إعادة المحاولة')),
              ],
            ))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Text('مسودة الإعدادات والمعاينة المحلية فقط؛ لا توجد خدمة إعلانية مرتبطة.'),
                const SizedBox(height: 16),
                _select('نسخة التطبيق', _edition, const {
                  'sham_tv': 'SHAM TV — الهواتف والأجهزة اللوحية',
                  'sham_tv_plus': 'SHAM TV Plus — الشاشات',
                }, (v) => setState(() => _edition = v)),
                _select('منصة الإعلان المقترحة', draft.provider, _providerLabels,
                    (v) => _change(draft.copyWith(provider: v))),
                const Text('أنواع الإعلانات المقترحة'),
                for (final entry in _formatLabels.entries)
                  CheckboxListTile(
                    title: Text(entry.value),
                    value: draft.selectedFormats.contains(entry.key),
                    onChanged: _saving ? null : (v) {
                      final formats = {...draft.selectedFormats};
                      if (v == true) { formats.add(entry.key); }
                      else { formats.remove(entry.key); }
                      _change(draft.copyWith(selectedFormats: formats));
                    },
                  ),
                const SizedBox(height: 12),
                _select('الموضع المقترح', draft.placement, _placementLabels,
                    (v) => _change(draft.copyWith(placement: v))),
                Text('الفاصل المقترح: ${draft.intervalMinutes} دقيقة'),
                Slider(
                  min: 5, max: 120, divisions: 23,
                  value: draft.intervalMinutes.toDouble(),
                  onChanged: _saving ? null : (v) => _change(draft.copyWith(intervalMinutes: v.round())),
                ),
                SwitchListTile(
                  title: const Text('إظهار المعاينة داخل الإدارة'),
                  value: draft.preview,
                  onChanged: _saving ? null : (v) => _change(draft.copyWith(preview: v)),
                ),
                if (draft.preview)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('معاينة محلية — ليست إعلاناً'),
                          Text(_providerLabels[draft.provider]!),
                          for (final format in draft.selectedFormats)
                            Text(_formatLabels[format] ?? format),
                        ],
                      ),
                    ),
                  ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: _saving || !_dirty.contains(_edition) ? null : _save,
                  icon: const Icon(Icons.save_outlined),
                  label: Text(_saving ? 'جاري الحفظ...' : 'حفظ إعدادات النسخة'),
                ),
              ],
            ),
    );
  }
}
