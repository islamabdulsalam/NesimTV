import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

final ValueNotifier<int> appSettingsRefreshNotifier = ValueNotifier<int>(0);

class AppTheme {
  static const Map<String, String> defaults = {
    // ألوان عامة للتوافق مع الشاشات والمكونات القديمة.
    'background': '#090909',
    'primary': '#E50914',
    'panel': '#191919',
    'text': '#FFFFFF',
    'secondaryText': '#B3B3B3',
    'button': '#E50914',
    'border': '#333333',
    'badge': '#E50914',
    'packageBorder': '#555555',

    // ألوان مستقلة لشريط أسماء بطاقات المحتوى.
    'mediaTitleBackground': '#191919',
    'mediaTitleText': '#FFFFFF',
    'channelTitleBackground': '#191919',
    'channelTitleText': '#FFFFFF',

    // ألوان مستقلة لكل قسم: خلفية، أساسي، بطاقات، نص، نص ثانوي، أزرار.
    'home_background': '#090909',
    'home_primary': '#E50914',
    'home_panel': '#191919',
    'home_text': '#FFFFFF',
    'home_secondaryText': '#B3B3B3',
    'home_button': '#E50914',
    'home_border': '#333333',
    'home_badge': '#E50914',
    'home_packageBorder': '#555555',

    'movies_background': '#090909',
    'movies_primary': '#E50914',
    'movies_panel': '#191919',
    'movies_text': '#FFFFFF',
    'movies_secondaryText': '#B3B3B3',
    'movies_button': '#E50914',
    'movies_border': '#333333',
    'movies_badge': '#E50914',
    'movies_packageBorder': '#555555',

    'series_background': '#090909',
    'series_primary': '#E50914',
    'series_panel': '#191919',
    'series_text': '#FFFFFF',
    'series_secondaryText': '#B3B3B3',
    'series_button': '#E50914',
    'series_border': '#333333',
    'series_badge': '#E50914',
    'series_packageBorder': '#555555',

    'live_background': '#090909',
    'live_primary': '#E50914',
    'live_panel': '#191919',
    'live_text': '#FFFFFF',
    'live_secondaryText': '#B3B3B3',
    'live_button': '#E50914',
    'live_border': '#333333',
    'live_badge': '#E50914',
    'live_packageBorder': '#555555',

    'settings_background': '#090909',
    'settings_primary': '#E50914',
    'settings_panel': '#191919',
    'settings_text': '#FFFFFF',
    'settings_secondaryText': '#B3B3B3',
    'settings_button': '#E50914',
    'settings_border': '#333333',
    'settings_badge': '#E50914',
    'settings_packageBorder': '#555555',


    // ألوان مستقلة ومفصلة للمشغّل.
    'player_background': '#000000',
    'player_primary': '#E50914',
    'player_panel': '#191919',
    'player_button': '#E50914',
    'player_text': '#FFFFFF',
    'player_secondaryText': '#B3B3B3',
    'player_border': '#333333',
    'player_channelBackground': '#191919',
    'player_channelSelected': '#E50914',
    'player_channelText': '#FFFFFF',
    'player_selectedText': '#FFFFFF',
    'player_divider': '#444444',
    'player_serverBackground': '#191919',
    'player_serverSelected': '#E50914',
    'player_serverText': '#FFFFFF',
    'player_serverSelectedText': '#FFFFFF',
    'player_progress': '#E50914',

    // ألوان مستقلة للشريط السفلي.
    'bottomNavigation_background': '#191919',
    'bottomNavigation_primary': '#E50914',
    'bottomNavigation_panel': '#191919',
    'bottomNavigation_text': '#FFFFFF',
    'bottomNavigation_secondaryText': '#B3B3B3',
    'bottomNavigation_button': '#E50914',
    'bottomNavigation_border': '#333333',
    'bottomNavigation_badge': '#E50914',
    'bottomNavigation_packageBorder': '#555555',

    // ألوان مستقلة للقائمة الجانبية المنسدلة للباقات.
    'packageMenu_background': '#090909',
    'packageMenu_primary': '#E50914',
    'packageMenu_panel': '#191919',
    'packageMenu_text': '#FFFFFF',
    'packageMenu_secondaryText': '#B3B3B3',
    'packageMenu_button': '#E50914',
    'packageMenu_border': '#333333',
    'packageMenu_badge': '#E50914',
    'packageMenu_packageBorder': '#555555',
  };

  static const Map<String, String> sectionLabels = {
    'home': 'الرئيسية',
    'movies': 'الأفلام',
    'series': 'المسلسلات',
    'live': 'البث المباشر',
    'settings': 'الإعدادات',
    'bottomNavigation': 'الشريط السفلي',
    'packageMenu': 'القائمة المنسدلة للباقات',
    'player': 'المشغّل',
  };

  static const Map<String, String> colorLabels = {
    'background': 'خلفية القسم',
    'primary': 'اللون الأساسي والعناوين',
    'panel': 'البطاقات واللوحات',
    'text': 'النص الرئيسي',
    'secondaryText': 'النص الثانوي',
    'button': 'الأزرار',
    'border': 'الحدود والفواصل',
    'badge': 'الشارات والليبل',
    'packageBorder': 'حواف أزرار الباقات',
  };

  static const Map<String, String> playerColorLabels = {
    'background': 'خلفية المشغّل',
    'primary': 'اللون الأساسي وعنوان المشغّل',
    'panel': 'خلفية اللوحات والنوافذ داخل المشغّل',
    'button': 'أزرار المشغّل والأيقونات',
    'text': 'لون الكتابة',
    'secondaryText': 'النص الثانوي ورسائل الحالة',
    'border': 'حدود القوائم',
    'channelBackground': 'خلفية قائمة القنوات',
    'channelSelected': 'خلفية القناة المحددة',
    'channelText': 'لون أسماء القنوات',
    'selectedText': 'لون كتابة العنصر المحدد',
    'divider': 'الفواصل بين القنوات والسيرفرات',
    'serverBackground': 'خلفية قائمة السيرفرات',
    'serverSelected': 'خلفية السيرفر المحدد',
    'serverText': 'لون أسماء السيرفرات',
    'serverSelectedText': 'لون اسم السيرفر المحدد',
    'progress': 'شريط التقدم والتحكم',

  };

  static const String settingsSuffix = 'sham_tv_plus';
  static const String settingKey = 'app_theme_palette_sham_tv_plus';

  static final ValueNotifier<int> revision = ValueNotifier<int>(0);
  static Map<String, String> _colors = Map<String, String>.from(defaults);

  static Map<String, String> get colors => Map<String, String>.unmodifiable(_colors);
  static Color get background => color('background');
  static Color get primary => color('primary');
  static Color get panel => color('panel');
  static Color get text => color('text');
  static Color get secondaryText => color('secondaryText');
  static Color get button => color('button');

  static Color color(String key) {
    final value = _colors[key] ?? defaults[key] ?? defaults['primary']!;
    return Color(int.parse(value.substring(1), radix: 16) | 0xFF000000);
  }

  static Color sectionColor(String section, String role) =>
      color('${section}_${role}');

  static String normalizeHex(String value, String fallback) {
    var hex = value.trim().replaceAll('#', '').toUpperCase();
    if (hex.length == 6 && RegExp(r'^[0-9A-F]{6}$').hasMatch(hex)) return '#$hex';
    return fallback;
  }

  static Map<String, String> normalize(Map<String, dynamic>? values) {
    final result = <String, String>{};
    for (final key in defaults.keys) {
      result[key] = normalizeHex(values?[key]?.toString() ?? '', defaults[key]!);
    }
    return result;
  }

  static void preview(Map<String, String> values) {
    _colors = normalize(values);
    revision.value++;
  }

  static Future<void> load() async {
    try {
      final row = await Supabase.instance.client
          .from('app_settings')
          .select('setting_value')
          .eq('setting_key', settingKey)
          .maybeSingle();
      final value = row?['setting_value'];
      if (value is Map) {
        _colors = normalize(Map<String, dynamic>.from(value));
        revision.value++;
      }
    } catch (_) {
      // يستخدم التطبيق ألوان Netflix الافتراضية عند تعذر تحميل الإعداد.
    }
  }

  static Future<void> save(Map<String, String> values) async {
    final normalized = normalize(values);
    await Supabase.instance.client.from('app_settings').upsert({
      'setting_key': settingKey,
      'setting_value': normalized,
    }, onConflict: 'setting_key');
    _colors = normalized;
    revision.value++;
  }

  static void restorePreview() {
    _colors = Map<String, String>.from(defaults);
    revision.value++;
  }
}

// آخر تعديل: نقل إشعار تحديث إعدادات التطبيق إلى ملف الثيم المشترك ليستخدمه التطبيق ولوحة الإدارة | التاريخ: 2026-11-21 | الوقت: 23:35:00 بتوقيت تركيا
