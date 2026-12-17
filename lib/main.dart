
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:android_intent_plus/android_intent.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:file_picker/file_picker.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'supabase_service.dart';
import 'app_theme.dart';
import 'admin_auth_service.dart';
import 'auth_page.dart';
import 'admin_page.dart';
import 'shamtv_cloud_service.dart';
import 'shamtv_presence_service.dart';
import 'shamtv_background_import_service.dart';
import 'stream_source_detector.dart';
import 'tv_channel_overlay.dart';

final GlobalKey<ScaffoldMessengerState> messengerKey =
    GlobalKey<ScaffoldMessengerState>();

final ValueNotifier<int> authRefreshNotifier = ValueNotifier<int>(0);
final ValueNotifier<int> channelRefreshNotifier = ValueNotifier<int>(0);
final ValueNotifier<Locale> appLocaleNotifier = ValueNotifier<Locale>(const Locale('ar'));

bool _isPlayableChannelVideoServer(Map<String, dynamic> server) {
  final rawUrl = valueOf(server['stream_url']).trim();
  if (rawUrl.isEmpty) return false;
  final path = Uri.tryParse(rawUrl)?.path.toLowerCase() ?? '';
  // Edgenext may expose the audio rendition as a separate playlist row.
  // It is not a video fallback/server and would open with sound but no picture.
  if (path.contains('/manifest/audio')) return false;
  return true;
}

DateTime _seriesDisplayDate(Map<String, dynamic> item) {
  final createdAt = DateTime.tryParse(item['created_at']?.toString() ?? '');
  final lastEpisodeAt =
      DateTime.tryParse(item['last_episode_at']?.toString() ?? '');
  if (createdAt == null) return lastEpisodeAt ?? DateTime.fromMillisecondsSinceEpoch(0);
  if (lastEpisodeAt == null) return createdAt;
  return lastEpisodeAt.isAfter(createdAt) ? lastEpisodeAt : createdAt;
}

Future<void> applyAppOrientationPolicy([bool? forceLandscape]) async {
  // SHAM TV العرضي: كل الشاشات أفقية افتراضياً.
  await SystemChrome.setPreferredOrientations(
    const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight],
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSize = 300;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 80 << 20;

  // لا نجعل أي خدمة خارجية أو عملية ترحيل محلية تمنع ظهور واجهة التطبيق.
  try {
    MediaKit.ensureInitialized();
  } catch (error) {
    debugPrint('ShamTV MediaKit startup warning: $error');
  }

  try {
    await AuthService.initialize().timeout(const Duration(seconds: 5));
  } catch (error) {
    debugPrint('ShamTV auth startup warning: $error');
  }

  try {
    await ShamTVLocalStore.initialize().timeout(const Duration(seconds: 4));
  } catch (error) {
    debugPrint('ShamTV local store startup warning: $error');
  }

  try {
    final startupPrefs = await SharedPreferences.getInstance()
        .timeout(const Duration(seconds: 3));
    final savedLanguage = startupPrefs.getString('shamtv_language') ?? 'ar';
    appLocaleNotifier.value = Locale(savedLanguage);
    await applyAppOrientationPolicy(true).timeout(const Duration(seconds: 2));
  } catch (error) {
    debugPrint('ShamTV preferences startup warning: $error');
  }

  // Register WorkManager before the UI can enqueue long-running imports.
  try {
    await ShamTVBackgroundImportService.initialize().timeout(const Duration(seconds: 5));
  } catch (error) {
    debugPrint('ShamTV background worker initialization warning: $error');
  }

  // اعرض الواجهة أولاً؛ تحميل الألوان والمزامنة السحابية أعمال خلفية.
  runApp(const ShamTVApp());

  if (AuthService.isInitialized) {
    unawaited(AppTheme.load().timeout(
      const Duration(seconds: 8),
      onTimeout: () => debugPrint('ShamTV theme load timed out'),
    ).catchError((Object error) {
      debugPrint('ShamTV theme load warning: $error');
    }));
    unawaited(syncShamTVCloudData());
  }
}

Color get bg => AppTheme.background;
Color get gold => AppTheme.primary;
Color get panel => AppTheme.panel;

String valueOf(dynamic value, [String fallback = '']) {
  if (value == null || value.toString().trim().isEmpty) {
    return fallback;
  }
  return value.toString();
}

String appText(String arabic, String english, String turkish) {
  switch (appLocaleNotifier.value.languageCode) {
    case 'en':
      return english;
    case 'tr':
      return turkish;
    default:
      return arabic;
  }
}


final ValueNotifier<int> localProfileRefreshNotifier = ValueNotifier<int>(0);

class ShamTVLocalStore {
  static const String _profilesKey = 'shamtv_local_profiles';
  static const String _activeProfileKey = 'shamtv_active_profile';
  static String activeProfileId = 'main';
  static final Map<String, int> _lastCloudProgressSync = <String, int>{};

  static Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_profilesKey);
    if (raw == null || raw.isEmpty) {
      await prefs.setString(_profilesKey, jsonEncode([{'id': 'main', 'name': 'ملفي الرئيسي'}]));
    }
    final profiles = await getProfiles();
    if (profiles.isEmpty) {
      await prefs.setString(_profilesKey, jsonEncode([{'id': 'main', 'name': 'ملفي الرئيسي'}]));
    }
    final available = await getProfiles();
    await consolidateLocalProfiles(available);
    activeProfileId = 'main';
    await prefs.setString(_activeProfileKey, 'main');
  }

  static Future<void> consolidateLocalProfiles(
    List<Map<String, dynamic>> profiles,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final ids = profiles.map((profile) => profile['id']?.toString() ?? 'main').toSet();
    ids.add('main');
    for (final collection in ['favorites', 'history']) {
      final combined = <Map<String, dynamic>>[];
      for (final id in ids) {
        combined.addAll(await getListForProfile(id, collection));
      }
      await setListForProfile('main', collection, mergeRecords(combined));
    }
    await setProfiles([{'id': 'main', 'name': 'ملفي الرئيسي'}]);
    activeProfileId = 'main';
    await prefs.setString(_activeProfileKey, 'main');
    for (final id in ids.where((id) => id != 'main')) {
      for (final key in prefs.getKeys().toList()) {
        if (key.startsWith('shamtv_profile_${id}_') ||
            key.startsWith('shamtv_player_${id}_')) {
          await prefs.remove(key);
        }
      }
    }
  }

  static List<Map<String, dynamic>> mergeRecords(
    List<Map<String, dynamic>> records,
  ) {
    final byContent = <String, Map<String, dynamic>>{};
    for (final record in records) {
      final type = record['contentType']?.toString() ?? '';
      final id = record['contentId']?.toString() ?? '';
      if (type.isEmpty || id.isEmpty) continue;
      final key = '$type:$id';
      final old = byContent[key];
      final nextTime = int.tryParse(record['updatedAt']?.toString() ?? '') ?? 0;
      final oldTime = int.tryParse(old?['updatedAt']?.toString() ?? '') ?? -1;
      if (old == null || nextTime >= oldTime) {
        byContent[key] = Map<String, dynamic>.from(record);
      }
    }
    final merged = byContent.values.toList()
      ..sort((a, b) => (int.tryParse(b['updatedAt']?.toString() ?? '') ?? 0)
          .compareTo(int.tryParse(a['updatedAt']?.toString() ?? '') ?? 0));
    return merged.take(50).toList();
  }

  static String _key(String suffix) => 'shamtv_profile_${activeProfileId}_$suffix';
  static String _keyForProfile(String profileId, String suffix) => 'shamtv_profile_${profileId}_$suffix';

  static Future<List<Map<String, dynamic>>> getListForProfile(String profileId, String collection) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final decoded = jsonDecode(prefs.getString(_keyForProfile(profileId, collection)) ?? '[]') as List;
      return decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList();
    } catch (_) { return []; }
  }

  static Future<void> setListForProfile(String profileId, String collection, List<Map<String, dynamic>> items) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyForProfile(profileId, collection), jsonEncode(items));
  }

  static Future<void> setProfiles(List<Map<String, dynamic>> profiles) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_profilesKey, jsonEncode(profiles));
  }

  static String playerPrefix(String progressKey, String title) {
    final base = progressKey.isEmpty ? title.hashCode : progressKey;
    return activeProfileId == 'main' ? 'shamtv_player_$base' : 'shamtv_player_${activeProfileId}_$base';
  }

  static Future<List<Map<String, dynamic>>> getProfiles() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final decoded = jsonDecode(prefs.getString(_profilesKey) ?? '[]') as List;
      return decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList();
    } catch (_) {
      return [{'id': 'main', 'name': 'ملفي الرئيسي'}];
    }
  }

  static Future<List<Map<String, dynamic>>> _readList(String key) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final decoded = jsonDecode(prefs.getString(_key(key)) ?? '[]') as List;
      return decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _writeList(String key, List<Map<String, dynamic>> value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key(key), jsonEncode(value));
    localProfileRefreshNotifier.value++;
  }

  static Future<List<Map<String, dynamic>>> getFavorites() => _readList('favorites');
  static Future<bool> isFavorite(String type, String id) async {
    final items = await getFavorites();
    return items.any((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
  }

  static Future<bool> toggleFavorite(Map<String, dynamic> record) async {
    final items = await getFavorites();
    final type = record['contentType']?.toString() ?? '';
    final id = record['contentId']?.toString() ?? '';
    final exists = items.any((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    if (exists) {
      items.removeWhere((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    } else {
      items.insert(0, record);
    }
    await _writeList('favorites', items);
    if (exists) {
      unawaited(ShamTVCloudService.removeRecord(profileId: activeProfileId, collection: 'favorites', contentType: type, contentId: id).catchError((_) {}));
    } else {
      record['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
      unawaited(ShamTVCloudService.saveRecord(profileId: activeProfileId, collection: 'favorites', record: record).catchError((_) {}));
    }
    return !exists;
  }

  static Future<void> removeFavorite(String type, String id) async {
    final items = await getFavorites();
    items.removeWhere((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    await _writeList('favorites', items);
    unawaited(ShamTVCloudService.removeRecord(profileId: activeProfileId, collection: 'favorites', contentType: type, contentId: id).catchError((_) {}));
  }

  static Future<List<Map<String, dynamic>>> getHistory() => _readList('history');
  static Future<void> addHistory(Map<String, dynamic> record) async {
    final items = await getHistory();
    final type = record['contentType']?.toString() ?? '';
    final id = record['contentId']?.toString() ?? '';
    final old = items.where((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id).toList();
    if (old.isNotEmpty) record['position'] = old.first['position'] ?? 0;
    items.removeWhere((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    record['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    items.insert(0, record);
    if (items.length > 50) items.removeRange(50, items.length);
    await _writeList('history', items);
    unawaited(ShamTVCloudService.saveRecord(profileId: activeProfileId, collection: 'history', record: record).catchError((_) {}));
  }

  static Future<void> updateProgress(String progressKey, int position) async {
    final items = await getHistory();
    final index = items.indexWhere((item) => item['progressKey'] == progressKey);
    if (index < 0) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    items[index]['position'] = position;
    items[index]['updatedAt'] = now;
    await _writeList('history', items);
    final lastCloudSync = _lastCloudProgressSync[progressKey] ?? 0;
    if (now - lastCloudSync >= 30000) {
      _lastCloudProgressSync[progressKey] = now;
      unawaited(ShamTVCloudService.saveRecord(profileId: activeProfileId, collection: 'history', record: items[index]).catchError((_) {}));
    }
  }

  static Future<void> removeHistory(String type, String id) async {
    final items = await getHistory();
    items.removeWhere((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    await _writeList('history', items);
    unawaited(ShamTVCloudService.removeRecord(profileId: activeProfileId, collection: 'history', contentType: type, contentId: id).catchError((_) {}));
  }
  static Future<void> clearHistory() async {
    await _writeList('history', []);
    unawaited(ShamTVCloudService.clearCollection(profileId: activeProfileId, collection: 'history').catchError((_) {}));
  }
}

Future<void> syncShamTVCloudData() async {
  if (!ShamTVCloudService.isAvailable) return;
  try {
    final prefs = await SharedPreferences.getInstance();
    final userId = AuthService.client.auth.currentUser?.id;
    if (userId == null) return;
    final previousOwner = prefs.getString('shamtv_cloud_owner_id');
    var profiles = await ShamTVLocalStore.getProfiles();
    if (previousOwner != null && previousOwner != userId) {
      profiles = [{'id': 'main', 'name': 'ملفي الرئيسي'}];
      await ShamTVLocalStore.setProfiles(profiles);
      await ShamTVLocalStore.setListForProfile('main', 'favorites', []);
      await ShamTVLocalStore.setListForProfile('main', 'history', []);
    }
    profiles = await ShamTVCloudService.syncProfiles(profiles);
    if (!profiles.any((p) => p['id'] == 'main')) {
      profiles.insert(0, {'id': 'main', 'name': 'ملفي الرئيسي'});
    }
    for (final collection in ['favorites', 'history']) {
      final combined = <Map<String, dynamic>>[];
      for (final profile in profiles) {
        final id = profile['id'].toString();
        final local = await ShamTVLocalStore.getListForProfile(id, collection);
        final merged = await ShamTVCloudService.syncCollection(
          profileId: id,
          collection: collection,
          localRecords: local,
        );
        combined.addAll(merged);
      }
      final consolidated = ShamTVLocalStore.mergeRecords(combined);
      final mainRecords = await ShamTVCloudService.syncCollection(
        profileId: 'main',
        collection: collection,
        localRecords: consolidated,
      );
      await ShamTVLocalStore.setListForProfile('main', collection, mainRecords);
    }
    for (final profile in profiles) {
      final id = profile['id'].toString();
      if (id != 'main') {
        await ShamTVCloudService.removeProfile(id);
      }
    }
    await ShamTVLocalStore.setProfiles([{'id': 'main', 'name': 'ملفي الرئيسي'}]);
    ShamTVLocalStore.activeProfileId = 'main';
    await prefs.setString('shamtv_active_profile', 'main');
    await prefs.setString('shamtv_cloud_owner_id', userId);
    localProfileRefreshNotifier.value++;
  } catch (_) {
    // تبقى البيانات المحلية متاحة إذا تعذر الاتصال بالسحابة.
  }
}

String formatWatchPosition(dynamic milliseconds) {
  final value = int.tryParse(milliseconds?.toString() ?? '') ?? 0;
  final duration = Duration(milliseconds: value);
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
}

// Resolve a healthy alternate source without blocking the Watch action for the
// full duration of remote site scraping. The caller may use the result if it
// arrives quickly; otherwise the saved server remains an immediate fallback.
Future<List<Map<String, dynamic>>> refreshManagedPlaybackSource({
  required String contentType,
  required String contentId,
  String failedServerId = '',
  bool rotateOnly = false,
}) async {
  if ((contentType != 'movie' && contentType != 'episode') || contentId.trim().isEmpty) return [];
  try {
    final response = await Supabase.instance.client.functions.invoke(
      'refresh-playback-link',
      body: {
        'contentType': contentType,
        'contentId': contentId,
        'mode': 'refresh_candidates',
        'failedServerId': failedServerId,
        'rotateOnly': rotateOnly,
      },
    ).timeout(const Duration(seconds: 45));
    final data = response.data;
    if (data is! Map || data['success'] != true) return [];
    final rows = data['newServers'] ?? data['servers'];
    if (rows is! List) return [];
    return rows.whereType<Map>().map((row) => Map<String, dynamic>.from(row)).toList();
  } catch (_) {
    // The saved server remains available if source scraping is slow or unavailable.
    return [];
  }
}



/// Merge refreshed sources with every server already saved for this item.
/// A source refresh is allowed to add/update entries, never to hide unrelated
/// manual or previously saved fallback servers.
List<Map<String, dynamic>> mergePlaybackServerLists(
  List<Map<String, dynamic>> saved,
  List<Map<String, dynamic>> refreshed,
) {
  final merged = <String, Map<String, dynamic>>{};
  for (final server in [...saved, ...refreshed]) {
    final url = valueOf(server['stream_url']).trim();
    if (url.isEmpty) continue;
    final id = valueOf(server['id']).trim();
    final key = id.isNotEmpty ? 'id:$id' : 'url:$url';
    merged[key] = {...?merged[key], ...Map<String, dynamic>.from(server)};
  }
  return merged.values.toList();
}

Future<void> saveWatchRecord({
  required String contentType,
  required Map<String, dynamic> item,
  required String title,
  bool isSeries = false,
  bool isChannel = false,
  String? fallbackPoster,
}) async {
  final id = item['id']?.toString() ?? '';
  if (id.isEmpty) return;
  final savedItem = Map<String, dynamic>.from(item);
  if (valueOf(savedItem['poster_url']).isEmpty && (fallbackPoster ?? '').isNotEmpty) savedItem['poster_url'] = fallbackPoster;
  await ShamTVLocalStore.addHistory({
    'contentType': contentType, 'contentId': id, 'progressKey': '$contentType-$id',
    'title': title, 'poster_url': valueOf(savedItem['poster_url'] ?? savedItem['logo_url']),
    'item': savedItem, 'isSeries': isSeries, 'isChannel': isChannel, 'position': 0,
  });
}

Future<void> openWatchRecord(BuildContext context, Map<String, dynamic> record) async {
  final item = Map<String, dynamic>.from(record['item'] is Map ? record['item'] as Map : <String, dynamic>{});
  final type = record['contentType']?.toString() ?? 'movie';
  final id = record['contentId']?.toString() ?? item['id']?.toString() ?? '';
  final title = record['title']?.toString() ?? 'ShamTV';
  final progressKey = record['progressKey']?.toString() ?? '$type-$id';
  try {
    final networkPrefs = await SharedPreferences.getInstance();
    if (networkPrefs.getBool('shamtv_wifi_only') == true) {
      final connections = await Connectivity().checkConnectivity();
      if (!connections.contains(ConnectivityResult.wifi)) {
        if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('التشغيل مسموح عبر Wi-Fi فقط.')),
        );
        return;
      }
    }
    var servers = <Map<String, dynamic>>[];
    if (id.isNotEmpty) {
      try {
        servers = await SupabaseService.getPlaybackServers(contentType: type, contentId: id);
        // Rotate away from the previously saved server on every movie/episode
        // watch attempt. The resolver removes it only after a healthy replacement
        // has been found and saved; otherwise this saved row remains as fallback.
        if (type == 'movie' || type == 'episode') {
          // Start refreshing Akwam-managed sources in the background. Never
          // delay opening a server that is already saved and playable.
          unawaited(refreshManagedPlaybackSource(
            contentType: type,
            contentId: id,
            failedServerId: servers.isNotEmpty ? valueOf(servers.first['id']).trim() : '',
            rotateOnly: true,
          ).then<void>((_) {}));
        }
      } catch (_) {
        // إذا تعذر جلب السيرفرات نجرّب رابط التشغيل المحفوظ مع المحتوى.
      }
    }
    final serverUrl = servers.isNotEmpty ? valueOf(servers.first['stream_url']) : '';
    final url = serverUrl.isNotEmpty ? serverUrl : valueOf(item['stream_url']);
    final uri = Uri.tryParse(url);
    if (url.isEmpty || uri == null || !uri.hasScheme) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('رابط استكمال المشاهدة غير متوفر حالياً')));
      return;
    }
    final isDirectMedia = RegExp(r'\.(mp4|m4v|mkv|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|m3u8|mpd|mp3|aac|m4a|ogg|wav)$', caseSensitive: false).hasMatch(uri.path);
    if (!isDirectMedia) {
      if (uri.scheme == 'http' || uri.scheme == 'https') {
        if (!context.mounted) return;
        await Navigator.push(context, MaterialPageRoute(builder: (_) => ShamTVWebPage(url: url, title: title)));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('رابط الاستكمال غير مدعوم')));
      }
      return;
    }
    if (!context.mounted) return;
    await Navigator.push(context, MaterialPageRoute(builder: (_) => ShamTVPlayerPage(url: url, title: title, servers: servers, progressKey: progressKey)));
  } catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر استكمال المشاهدة: $e')));
  }
}


class ShamTVApp extends StatefulWidget {
  const ShamTVApp({super.key});

  @override
  State<ShamTVApp> createState() => _ShamTVAppState();
}

class _ShamTVAppState extends State<ShamTVApp> with WidgetsBindingObserver {
  StreamSubscription<AuthState>? authSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addObserver(this);
    unawaited(ShamTVPresenceService.start());

    if (AuthService.isInitialized) {
      authSubscription =
        AuthService.client.auth.onAuthStateChange.listen(
      (data) {
        authRefreshNotifier.value++;
        if (data.event == AuthChangeEvent.signedIn || data.event == AuthChangeEvent.signedOut || data.event == AuthChangeEvent.initialSession) {
          unawaited(ShamTVPresenceService.sendHeartbeat());
        }
        if (data.event == AuthChangeEvent.signedIn || data.event == AuthChangeEvent.initialSession) {
          unawaited(syncShamTVCloudData());
        }

        if (data.event == AuthChangeEvent.passwordRecovery) {
          messengerKey.currentState?.showSnackBar(
            const SnackBar(
              content: Text(
                'تم التحقق من رابط الاستعادة. يمكنك تعيين كلمة مرور جديدة.',
              ),
              backgroundColor: Colors.green,
              duration: Duration(seconds: 5),
            ),
          );
        }
      },
      onError: (error) {
        messengerKey.currentState?.showSnackBar(
          const SnackBar(
            content: Text('حدث خطأ أثناء تحديث حالة الحساب'),
            backgroundColor: Colors.red,
          ),
        );
      },
    );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ShamTVPresenceService.start());
    } else {
      unawaited(ShamTVPresenceService.stop());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(ShamTVPresenceService.stop());
    authSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: AppTheme.revision,
      builder: (context, _) => ValueListenableBuilder<Locale>(
      valueListenable: appLocaleNotifier,
      builder: (context, locale, _) => MaterialApp(
      locale: locale,
      supportedLocales: const [Locale('ar'), Locale('en'), Locale('tr')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      scaffoldMessengerKey: messengerKey,
      debugShowCheckedModeBanner: false,
      title: 'ShamTV',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: AppTheme.background,
        canvasColor: AppTheme.background,
        dividerColor: Colors.white12,
        colorScheme: ColorScheme.dark(
          primary: AppTheme.primary,
          secondary: AppTheme.primary,
          surface: AppTheme.panel,
          onPrimary: AppTheme.text,
          onSecondary: AppTheme.text,
          onSurface: AppTheme.text,
        ),
        appBarTheme: AppBarTheme(
          backgroundColor: AppTheme.background,
          foregroundColor: AppTheme.primary,
          elevation: 0,
          surfaceTintColor: Colors.transparent,
        ),
        iconTheme: IconThemeData(color: AppTheme.primary),
        progressIndicatorTheme: ProgressIndicatorThemeData(
          color: AppTheme.primary,
          linearTrackColor: AppTheme.panel,
        ),
        textSelectionTheme: TextSelectionThemeData(
          cursorColor: AppTheme.primary,
          selectionColor: AppTheme.primary.withOpacity(0.25),
          selectionHandleColor: AppTheme.primary,
        ),
        snackBarTheme: SnackBarThemeData(
          backgroundColor: AppTheme.panel,
          contentTextStyle: TextStyle(color: AppTheme.text),
          behavior: SnackBarBehavior.floating,
        ),
        floatingActionButtonTheme: FloatingActionButtonThemeData(
          backgroundColor: AppTheme.button,
          foregroundColor: AppTheme.text,
        ),
      ),
      home: const HomePage(),
    ),
    ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  DateTime? _lastAutomaticUpdateCheckAt;
  bool _automaticUpdateCheckInProgress = false;
  int selectedTab = 0;
  int selectedCategory = 0;
  DateTime? _lastBackPressedAt;

  void _handleSystemBack(bool didPop) {
    if (didPop || !mounted) return;
    if (selectedTab != 0) {
      setState(() => selectedTab = 0);
      _lastBackPressedAt = null;
      return;
    }
    final now = DateTime.now();
    final last = _lastBackPressedAt;
    if (last == null || now.difference(last) > const Duration(seconds: 2)) {
      _lastBackPressedAt = now;
      messengerKey.currentState?.showSnackBar(
        SnackBar(
          content: Text(appText('اضغط زر الرجوع مرة ثانية للخروج', 'Press back again to exit', 'Çıkmak için geri tuşuna tekrar basın')),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    SystemNavigator.pop();
  }

  Color get bg => AppTheme.sectionColor('home', 'background');
  Color get gold => AppTheme.sectionColor('home', 'primary');
  Color get panel => AppTheme.sectionColor('home', 'panel');
  Color get homeText => AppTheme.sectionColor('home', 'text');
  Color get homeSecondaryText => AppTheme.sectionColor('home', 'secondaryText');
  Color get homeButton => AppTheme.sectionColor('home', 'button');
  Color get homeBorder => AppTheme.sectionColor('home', 'border');
  Color get homeBadge => AppTheme.sectionColor('home', 'badge');
  Color get bottomNavBackground => AppTheme.sectionColor('bottomNavigation', 'background');
  Color get bottomNavPrimary => AppTheme.sectionColor('bottomNavigation', 'primary');
  Color get bottomNavPanel => AppTheme.sectionColor('bottomNavigation', 'panel');
  Color get bottomNavText => AppTheme.sectionColor('bottomNavigation', 'text');
  Color get bottomNavSecondaryText => AppTheme.sectionColor('bottomNavigation', 'secondaryText');

  // إعداد إظهار أو إخفاء شارة التصنيف
  bool showCategoryBadge = true;
  int homeMoviesStripCount = 5;
  int homeSeriesStripCount = 5;

  late Future<List<Map<String, dynamic>>> movies;
  late Future<List<Map<String, dynamic>>> series;
  late Future<List<Map<String, dynamic>>> anime;
  late Future<List<Map<String, dynamic>>> channels;
  late Future<List<Map<String, dynamic>>> recentHistory;
  late Future<List<Map<String, dynamic>>> featuredItems;
  final PageController _featuredController = PageController();
  Timer? _featuredTimer;
  int _featuredIndex = 0;

  final List<String> categories = [
    'الكل',
    'أكشن',
    'دراما',
    'كوميديا',
    'رعب',
    'خيال علمي',
  ];

  @override
  void initState() {
    super.initState();
    AppTheme.revision.addListener(_onThemeChanged);
    loadData();
    unawaited(loadHomeStripCounts());
    recentHistory = ShamTVLocalStore.getHistory();
    loadCategoryBadgeSetting();
    authRefreshNotifier.addListener(onAuthChanged);
    appSettingsRefreshNotifier.addListener(onHomeSettingsChanged);
    localProfileRefreshNotifier.addListener(onProfileChanged);
    channelRefreshNotifier.addListener(onChannelsChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_checkMandatoryUpdateOnLaunch());
    });
  }

  Future<void> _checkMandatoryUpdateOnLaunch() async {
    if (!AuthService.isInitialized || !mounted ||
        _automaticUpdateCheckInProgress) return;
    final lastCheck = _lastAutomaticUpdateCheckAt;
    if (lastCheck != null &&
        DateTime.now().difference(lastCheck) < const Duration(hours: 6)) return;
    _automaticUpdateCheckInProgress = true;
    try {
      final row = await AuthService.client.from('app_settings')
          .select('setting_value').eq('setting_key', 'app_update_plus').maybeSingle();
      _lastAutomaticUpdateCheckAt = DateTime.now();
      final value = row?['setting_value'];
      final releaseTag = value is Map
          ? value['release_tag']?.toString().trim() ?? ''
          : '';
      if (value is! Map || value['published'] != true || releaseTag.isEmpty) return;
      final forceUpdate = value['force_update'] == true;

      final releaseResponse = await AuthService.client.functions.invoke(
        'github-release-proxy',
        body: {'action': 'published', 'app': 'plus'},
      );
      if (releaseResponse.status < 200 || releaseResponse.status >= 300 ||
          releaseResponse.data is! Map) return;
      final release = Map<String, dynamic>.from(releaseResponse.data as Map);
      if (release['published'] != true || release['tag_name']?.toString() != releaseTag) return;
      final apkUrl = release['download_url']?.toString() ?? '';
      final latestVersion = release['version']?.toString() ?? '';
      final latestBuild = int.tryParse(release['buildNumber']?.toString() ?? '') ?? 0;
      if (apkUrl.isEmpty || latestVersion.isEmpty || latestBuild < 1) return;

      final packageInfo = await PackageInfo.fromPlatform();
      final currentBuild = int.tryParse(packageInfo.buildNumber) ?? 0;
      int compareVersions(String first, String second) {
        final a = first.split('.').map((part) => int.tryParse(part) ?? 0).toList();
        final b = second.split('.').map((part) => int.tryParse(part) ?? 0).toList();
        for (var index = 0; index < (a.length > b.length ? a.length : b.length); index++) {
          final av = index < a.length ? a[index] : 0;
          final bv = index < b.length ? b[index] : 0;
          if (av != bv) return av.compareTo(bv);
        }
        return 0;
      }
      if (latestBuild <= currentBuild ||
          compareVersions(packageInfo.version, latestVersion) > 0 ||
          !mounted) return;

      var install = false;
      await showDialog<void>(
        context: context,
        barrierDismissible: !forceUpdate,
        builder: (dialogContext) => PopScope(
          canPop: !forceUpdate,
          child: AlertDialog(
            backgroundColor: panel,
            title: Text(
              forceUpdate ? 'تحديث إجباري متوفر' : 'يتوفر تحديث جديد',
              style: TextStyle(color: gold),
            ),
            content: Text(
              forceUpdate
                  ? 'لازم تحدّث ShamTV للمتابعة. الإصدار الجديد: $latestVersion'
                  : 'يتوفر إصدار جديد من ShamTV: $latestVersion',
              style: TextStyle(color: homeText),
            ),
            actions: [
              if (!forceUpdate)
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('لاحقاً'),
                ),
              FilledButton(
                onPressed: () {
                  install = true;
                  Navigator.pop(dialogContext);
                },
                child: Text(forceUpdate ? 'تحديث إجباري - تنزيل وتثبيت' : 'تنزيل وتثبيت'),
              ),
            ],
          ),
        ),
      );
      if (install) await _downloadMandatoryUpdate(apkUrl);
    } catch (e) {
      if (mounted) {
        messengerKey.currentState?.showSnackBar(
          SnackBar(content: Text('تعذر التحقق من التحديث الإجباري: $e')),
        );
      }
    } finally {
      _automaticUpdateCheckInProgress = false;
    }
  }

  Future<void> _downloadMandatoryUpdate(String apkUrl) async {
    HttpClient? client;
    try {
      final uri = Uri.tryParse(apkUrl);
      if (uri == null || uri.scheme != 'https') {
        throw Exception('رابط ملف التحديث غير صالح');
      }
      client = HttpClient();
      final request = await client.getUrl(uri);
      final response = await request.close();
      if (response.statusCode != 200) {
        throw Exception('فشل تنزيل التحديث (${response.statusCode})');
      }
      final directory = await getTemporaryDirectory();
      final file = File('${directory.path}/shamtv-update.apk');
      if (await file.exists()) await file.delete();
      await response.pipe(file.openWrite());
      final header = await file.openRead(0, 2).fold<List<int>>(
        <int>[],
        (all, chunk) => all..addAll(chunk),
      );
      if (await file.length() < 1024 || header.length < 2 ||
          header[0] != 0x50 || header[1] != 0x4B) {
        await file.delete();
        throw Exception('الملف الذي تم تنزيله ليس APK صالحاً');
      }
      await OpenFilex.open(
        file.path,
        type: 'application/vnd.android.package-archive',
      );
    } catch (e) {
      if (mounted) messengerKey.currentState?.showSnackBar(
        SnackBar(content: Text('تعذر تنزيل التحديث الإجباري: $e')),
      );
    } finally {
      client?.close(force: true);
    }
  }

  // جلب إعداد الشارة من Supabase
  Future<void> loadCategoryBadgeSetting() async {
    try {
      final result = await AuthService.client
          .from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'show_category_badge')
          .maybeSingle();

      if (!mounted) return;

      final value = result?['setting_value'];

      setState(() {
        showCategoryBadge = value == true ||
            value.toString().toLowerCase() == 'true';
      });
    } catch (_) {
      // في حال فشل الاتصال يبقى الإعداد السابق كما هو.
    }
  }

  Future<void> loadHomeStripCounts() async {
    try {
      final rows = await AuthService.client
          .from('app_settings')
          .select('setting_key,setting_value')
          .inFilter('setting_key', ['movies_grid_columns', 'series_grid_columns']);
      int moviesCount = homeMoviesStripCount;
      int seriesCount = homeSeriesStripCount;
      for (final row in rows) {
        final key = row['setting_key']?.toString();
        final count = int.tryParse(row['setting_value']?.toString() ?? '');
        if (count == null) continue;
        if (key == 'movies_grid_columns') moviesCount = count;
        if (key == 'series_grid_columns') seriesCount = count;
      }
      if (!mounted) return;
      setState(() {
        homeMoviesStripCount = moviesCount.clamp(2, 6).toInt();
        homeSeriesStripCount = seriesCount.clamp(2, 6).toInt();
      });
    } catch (_) {
      // Keep the default poster count if the setting is unavailable.
    }
  }

  void _onThemeChanged() {
    if (mounted) setState(() {});
  }

  void onHomeSettingsChanged() {
    unawaited(loadHomeStripCounts());
    unawaited(loadCategoryBadgeSetting());
  }

  void onAuthChanged() {
    if (mounted) setState(() {});
  }

  void onProfileChanged() {
    recentHistory = ShamTVLocalStore.getHistory();
    if (mounted) setState(() {});
  }

  void onChannelsChanged() {
    if (mounted) setState(() {
      channels = SupabaseService.getChannels(limit: 10);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      unawaited(_checkMandatoryUpdateOnLaunch());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AppTheme.revision.removeListener(_onThemeChanged);
    authRefreshNotifier.removeListener(onAuthChanged);
    appSettingsRefreshNotifier.removeListener(onHomeSettingsChanged);
    localProfileRefreshNotifier.removeListener(onProfileChanged);
    channelRefreshNotifier.removeListener(onChannelsChanged);
    _featuredTimer?.cancel();
    _featuredController.dispose();
    super.dispose();
  }

  Future<List<Map<String, dynamic>>> _loadAnimeFromPackages() async {
    try {
      // Read anime-named packages regardless of singular/plural type spelling.
      final packageRows = await AuthService.client
          .from('content_packages')
          .select('id,name,content_type');
      final animePackages = packageRows
          .map((row) => Map<String, dynamic>.from(row))
          .where((row) {
            final name = valueOf(row['name'])
                .toLowerCase()
                .replaceAll('أ', 'ا')
                .replaceAll('إ', 'ا')
                .replaceAll('آ', 'ا');
            return name.contains('انمي') || name.contains('anime');
          })
          .toList();

      final byKey = <String, Map<String, dynamic>>{};
      await Future.wait(animePackages.map((package) async {
        final rawType = valueOf(package['content_type']).toLowerCase();
        final type = (rawType == 'movie' || rawType == 'movies' ||
                rawType == 'film' || rawType == 'films')
            ? 'movie'
            : (rawType == 'series' || rawType == 'serie' ||
                    rawType == 'tv' || rawType == 'show')
                ? 'series'
                : '';
        if (type.isEmpty) return;

        final packageId = valueOf(package['id']);
        if (packageId.isEmpty) return;
        // The package already determines the content table. Do not require
        // an exact content_type match on the junction table.
        final links = <Map<String, dynamic>>[];
        for (var offset = 0;; offset += 500) {
          final page = await AuthService.client
              .from('content_package_items')
              .select('content_id')
              .eq('package_id', packageId)
              .order('id')
              .range(offset, offset + 499);
          links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
          if (page.length < 500) break;
        }
        final ids = links
            .map((row) => valueOf(row['content_id']))
            .where((id) => id.isNotEmpty)
            .toSet()
            .toList();
        if (ids.isEmpty) return;

        final table = type == 'movie' ? 'movies' : 'series';
        // Load package content in small batches. Anime packages can contain
        // hundreds of movies, and one huge IN-filter creates an oversized URL.
        const batchSize = 50;
        for (var start = 0; start < ids.length; start += batchSize) {
          final end = (start + batchSize < ids.length)
              ? start + batchSize
              : ids.length;
          final batchIds = ids.sublist(start, end);
          final rows = await AuthService.client
              .from(table)
              .select()
              .inFilter('id', batchIds)
              .eq('is_published', true)
              .order('created_at', ascending: false)
              .limit(10);
          for (final row in rows) {
            final item = Map<String, dynamic>.from(row);
            final id = valueOf(item['id']);
            if (id.isEmpty) continue;
            byKey['$type:$id'] = {...item, '_isSeries': type == 'series'};
          }
        }
      }));

      final result = byKey.values.toList();
      result.sort((a, b) {
        final dateA = DateTime.tryParse(valueOf(a['created_at'])) ?? DateTime(1970);
        final dateB = DateTime.tryParse(valueOf(b['created_at'])) ?? DateTime(1970);
        return dateB.compareTo(dateA);
      });
      return result.take(10).toList();
    } catch (_) {
      // Fallback: include anime-tagged records from the published catalogs.
      final lists = await Future.wait([movies, series]);
      return [
        ...lists[0]
            .where((item) => _hasAnimeCategory(item['category']))
            .take(10)
            .map((item) => {...item, '_isSeries': false}),
        ...lists[1]
            .where((item) => _hasAnimeCategory(item['category']))
            .take(10)
            .map((item) => {...item, '_isSeries': true}),
      ];
    }
  }

  bool _hasAnimeCategory(dynamic value) {
    final category = valueOf(value).toLowerCase();
    return category.contains('أنمي') ||
        category.contains('انمي') ||
        category.contains('anime');
  }

  Future<List<Map<String, dynamic>>> _applyHomeSimilarGroups(
    List<Map<String, dynamic>> sourceItems,
    String contentType,
  ) async {
    try {
      final row = await AuthService.client.from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'similar_content_groups').maybeSingle();
      final raw = row?['setting_value'];
      final value = raw is Map
          ? Map<String, dynamic>.from(raw)
          : raw is String && raw.trim().isNotEmpty
              ? Map<String, dynamic>.from(jsonDecode(raw) as Map)
              : <String, dynamic>{};
      final groups = (value['groups'] as List? ?? const [])
          .whereType<Map>()
          .map((g) => Map<String, dynamic>.from(g))
          .where((g) => g['content_type']?.toString() == contentType)
          .toList();
      if (groups.isEmpty) return sourceItems;
      final byId = <String, Map<String, dynamic>>{
        for (final item in sourceItems)
          if (valueOf(item['id']).isNotEmpty) valueOf(item['id']): item,
      };
      final replacements = <int, Map<String, dynamic>>{};
      final hidden = <String>{};
      final claimedIds = <String>{};
      for (final group in groups) {
        final members = (group['members'] as List? ?? const [])
            .whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
          ..sort((a, b) => ((a['order'] as num?)?.toInt() ?? 0)
              .compareTo((b['order'] as num?)?.toInt() ?? 0));
        if (members.length < 2) continue;
        final ids = members.map((m) => valueOf(m['id'])).toList();
        if (ids.any((id) => id.isEmpty) || ids.toSet().length != ids.length) continue;
        if (ids.any(claimedIds.contains)) continue;
        final missingIds = ids.where((id) => !byId.containsKey(id)).toList();
        final table = contentType == 'movie' ? 'movies' : 'series';
        for (var start = 0; start < missingIds.length; start += 50) {
          final end = start + 50 < missingIds.length ? start + 50 : missingIds.length;
          final rows = await AuthService.client.from(table).select()
              .inFilter('id', missingIds.sublist(start, end))
              .eq('is_published', true);
          for (final row in rows) {
            final record = Map<String, dynamic>.from(row);
            byId[valueOf(record['id'])] = record;
          }
        }
        if (ids.any((id) => !byId.containsKey(id))) continue;
        final records = <Map<String, dynamic>>[];
        for (var i = 0; i < members.length; i++) {
          final member = Map<String, dynamic>.from(byId[ids[i]]!);
          member['_groupOrder'] = (members[i]['order'] as num?)?.toInt() ?? i + 1;
          member['_groupLabel'] = valueOf(members[i]['label'],
              contentType == 'series' ? 'الموسم ${i + 1}' : 'الجزء ${i + 1}');
          records.add(member);
        }
        final primaryId = valueOf(group['primary_id']);
        final primary = records.firstWhere((record) => valueOf(record['id']) == primaryId,
            orElse: () => records.first);
        final firstIndex = sourceItems.indexWhere((item) => ids.contains(valueOf(item['id'])));
        if (firstIndex < 0) continue;
        replacements[firstIndex] = {
          ...primary,
          'title': valueOf(group['title'], valueOf(primary['title'])),
          'poster_url': valueOf(group['poster_url'], valueOf(primary['poster_url'])),
          '_isSimilarGroup': true,
          '_similarGroupType': contentType,
          '_similarGroupMembers': records,
          '_isSeries': contentType == 'series',
        };
        hidden.addAll(ids);
        claimedIds.addAll(ids);
      }
      final result = <Map<String, dynamic>>[];
      for (var i = 0; i < sourceItems.length; i++) {
        if (replacements[i] != null) result.add(replacements[i]!);
        if (!hidden.contains(valueOf(sourceItems[i]['id']))) result.add(sourceItems[i]);
      }
      return result;
    } catch (_) {
      return sourceItems;
    }
  }

  void loadData() {
    movies = SupabaseService.getMovies(limit: 10).then((items) => _applyHomeSimilarGroups(items, 'movie'));
    series = SupabaseService.getSeries(limit: 10).then((items) => _applyHomeSimilarGroups(items, 'series'));
    anime = _loadAnimeFromPackages();
    channels = SupabaseService.getChannels();
    featuredItems = Future.wait([movies, series]).then((lists) {
      final latestMovies = lists[0].take(2).map((item) => {...item, '_isSeries': false});
      final latestSeries = lists[1].take(2).map((item) => {...item, '_isSeries': true});
      return [...latestMovies, ...latestSeries];
    });
    _featuredTimer?.cancel();
    _featuredTimer = null;
    _featuredIndex = 0;
    if (_featuredController.hasClients) {
      _featuredController.jumpToPage(0);
    }
  }

  void _startFeaturedTimer(int count) {
    if (count < 2 || _featuredTimer != null) return;
    _featuredTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted || !_featuredController.hasClients) return;
      final next = (_featuredIndex + 1) % count;
      _featuredController.animateToPage(
        next,
        duration: const Duration(milliseconds: 550),
        curve: Curves.easeInOut,
      );
    });
  }

  Future<void> refreshData() async {
    setState(() { loadData(); recentHistory = ShamTVLocalStore.getHistory(); });

    await Future.wait([
      movies.then((_) {}).catchError((_) {}),
      series.then((_) {}).catchError((_) {}),
      channels.then((_) {}).catchError((_) {}),
      loadCategoryBadgeSetting(),
    ]);
  }

  List<Map<String, dynamic>> filterCategory(
    List<Map<String, dynamic>> items,
  ) {
    if (selectedCategory == 0) return items;

    final selected = categories[selectedCategory];

    return items.where((item) {
      final itemCategories = valueOf(item['category'])
          .split(RegExp(r'[,،|]'))
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty);
      return itemCategories.contains(selected);
    }).toList();
  }

  Widget sectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 22, 16, 12),
      child: Row(
        children: [
          Container(width: 4, height: 22, color: gold),
          const SizedBox(width: 9),
          Text(
            title,
            style: TextStyle(
              color: homeText,
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }

  Widget posterImage(String? url, {double height = 142}) {
    if (url == null || url.isEmpty) {
      return Container(
        height: height,
        color: panel,
        child: Center(
          child: Icon(Icons.movie, color: gold, size: 48),
        ),
      );
    }

    return Image.network(
      url,
      height: height,
      width: double.infinity,
      fit: BoxFit.cover,
      errorBuilder: (_, __, ___) {
        return Container(
          height: height,
          color: panel,
          child: Center(
            child: Icon(Icons.movie, color: gold, size: 48),
          ),
        );
      },
    );
  }

  void openDetails(
    Map<String, dynamic> item, {
    required bool isSeries,
  }) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => DetailsPage(
          item: item,
          isSeries: isSeries,
        ),
      ),
    );
  }

  Widget mediaCard(
    Map<String, dynamic> item, {
    required bool isSeries,
  }) {
    final poster = valueOf(item['poster_url']);
    final category = valueOf(item['category']);

    return GestureDetector(
      onTap: () => openDetails(item, isSeries: isSeries),
      child: Container(
        width: 108,
        margin: const EdgeInsets.only(left: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: SizedBox(
                width: 108,
                height: 142,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    posterImage(poster),

                    // إظهار التصنيف فوق البوستر حسب إعداد الإدارة
                    if (showCategoryBadge &&
                        category.trim().isNotEmpty)
                      Positioned(
                        top: 8,
                        right: 8,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: homeBadge,
                            borderRadius: BorderRadius.circular(7),
                          ),
                          child: Text(
                            category,
                            style: TextStyle(
                              color: homeText,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Container(
              width: double.infinity,
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              decoration: BoxDecoration(
                color: AppTheme.color('mediaTitleBackground'),
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(12)),
              ),
              child: Center(
                child: Text(
                  valueOf(item['title'], appText('بدون عنوان', 'Untitled', 'Başlıksız')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppTheme.color('mediaTitleText'),
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget mediaSection(
    String title,
    Future<List<Map<String, dynamic>>> future, {
    required bool isSeries,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        sectionTitle(title),
        SizedBox(
          height: 194,
          child: FutureBuilder<List<Map<String, dynamic>>>(
            future: future,
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return Center(
                  child: CircularProgressIndicator(color: gold),
                );
              }

              if (snapshot.hasError) {
                return Center(
                  child: Text(
                    'تعذر تحميل البيانات',
                    style: TextStyle(color: homeSecondaryText),
                  ),
                );
              }

              final sourceItems = snapshot.data ?? [];
              final items = sourceItems;

              if (items.isEmpty) {
                return Center(
                  child: Text(
                    'لا يوجد محتوى منشور حالياً',
                    style: TextStyle(color: homeSecondaryText),
                  ),
                );
              }

              return ListView.builder(
                scrollDirection: Axis.horizontal,
                reverse: true,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: items.length,
                itemBuilder: (context, index) {
                  final item = items[index];
                  return mediaCard(
                    item,
                    isSeries: item.containsKey('_isSeries')
                        ? item['_isSeries'] == true
                        : isSeries,
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }


  Widget recentChannelsSection() {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: recentHistory,
      builder: (context, snapshot) {
        final records = (snapshot.data ?? []).where((item) {
          final type = valueOf(item['contentType']).toLowerCase();
          return type == 'channel' || item['isChannel'] == true;
        }).take(12).toList();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            sectionTitle(appText('آخر القنوات مشاهدة', 'Recently Watched Channels', 'Son İzlenen Kanallar')),
            SizedBox(
              height: 112,
              child: snapshot.connectionState == ConnectionState.waiting
                  ? Center(child: CircularProgressIndicator(color: gold))
                  : records.isEmpty
                      ? Center(child: Text(appText('لا توجد قنوات تمت مشاهدتها بعد', 'No channels watched yet', 'Henüz kanal izlenmedi'), style: TextStyle(color: homeSecondaryText)))
                      : ListView.builder(
                          scrollDirection: Axis.horizontal,
                          reverse: true,
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          itemCount: records.length,
                          itemBuilder: (context, index) {
                            final record = records[index];
                            final item = record['item'] is Map
                                ? Map<String, dynamic>.from(record['item'] as Map)
                                : <String, dynamic>{};
                            final logo = valueOf(item['logo_url'] ?? record['poster_url']);
                            return GestureDetector(
                              onTap: () => openWatchRecord(context, record),
                              child: Container(
                                width: 150,
                                margin: const EdgeInsets.only(left: 10),
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(12)),
                                child: Row(children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(30),
                                    child: SizedBox(
                                      width: 62, height: 62,
                                      child: logo.isEmpty
                                          ? ColoredBox(color: bg, child: Icon(Icons.live_tv, color: gold))
                                          : Image.network(logo, fit: BoxFit.cover,
                                              errorBuilder: (_, __, ___) => ColoredBox(color: bg, child: Icon(Icons.live_tv, color: gold))),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(child: Text(valueOf(record['title'], appText('قناة', 'Channel', 'Kanal')), maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(color: homeText, fontWeight: FontWeight.bold))),
                                ]),
                              ),
                            );
                          },
                        ),
            ),
          ],
        );
      },
    );
  }

  Widget continueWatchingSection() {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: recentHistory,
      builder: (context, snapshot) {
        final records = (snapshot.data ?? []).where((item) =>
          (int.tryParse(item['position']?.toString() ?? '') ?? 0) > 0).take(12).toList();
        if (snapshot.connectionState == ConnectionState.waiting || records.isEmpty) return const SizedBox.shrink();
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          sectionTitle('تابع المشاهدة'),
          SizedBox(height: 205, child: ListView.builder(
            scrollDirection: Axis.horizontal, reverse: true,
            padding: const EdgeInsets.symmetric(horizontal: 16), itemCount: records.length,
            itemBuilder: (context, index) {
              final record = records[index]; final poster = valueOf(record['poster_url']);
              return GestureDetector(
                onTap: () => openWatchRecord(context, record),
                child: Container(width: 145, margin: const EdgeInsets.only(left: 12),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    ClipRRect(borderRadius: BorderRadius.circular(10), child: SizedBox(width: 145, height: 145,
                      child: poster.isEmpty ? Container(color: panel, child: Icon(Icons.play_circle, color: gold, size: 42)) :
                        Image.network(poster, fit: BoxFit.cover, errorBuilder: (_, __, ___) =>
                          Container(color: panel, child: Icon(Icons.play_circle, color: gold, size: 42))))),
                    const SizedBox(height: 7),
                    Text(valueOf(record['title'], appText('محتوى', 'Content', 'İçerik')), maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: homeText, fontWeight: FontWeight.bold)),
                    Text('متابعة من ${formatWatchPosition(record['position'])}', style: TextStyle(color: gold, fontSize: 11)),
                  ]),
                ),
              );
            },
          )),
        ]);
      },
    );
  }

  Widget featuredHero() {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: featuredItems,
      builder: (context, snapshot) {
        final items = snapshot.data ?? [];
        if (snapshot.connectionState == ConnectionState.waiting && items.isEmpty) {
          return Container(
            height: 365,
            margin: const EdgeInsets.fromLTRB(12, 2, 12, 12),
            decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
            child: Center(child: CircularProgressIndicator(color: gold)),
          );
        }
        if (items.isEmpty) {
          return Container(
            height: 365,
            margin: const EdgeInsets.fromLTRB(12, 2, 12, 12),
            decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
            child: Center(
              child: Text(
                appText('لا يوجد محتوى مضاف حديثاً', 'No recent additions', 'Yeni eklenen içerik yok'),
                style: TextStyle(color: homeSecondaryText),
              ),
            ),
          );
        }
        _startFeaturedTimer(items.length);
        return Container(
          height: 365,
          margin: const EdgeInsets.fromLTRB(12, 2, 12, 12),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: const Color(0xFF171717),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              PageView.builder(
                controller: _featuredController,
                itemCount: items.length,
                onPageChanged: (index) {
                  if (mounted) setState(() => _featuredIndex = index);
                },
                itemBuilder: (context, index) {
                  final featured = items[index];
                  final isSeries = featured['_isSeries'] == true;
                  final poster = valueOf(featured['poster_url']);
                  final title = valueOf(
                    featured['title'],
                    appText('محتوى مميز', 'Featured content', 'Öne Çıkan İçerik'),
                  );
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      if (poster.isNotEmpty)
                        Image.network(
                          poster,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => const ColoredBox(color: Color(0xFF171717)),
                        )
                      else
                        const ColoredBox(color: Color(0xFF171717)),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black.withOpacity(0.05),
                              Colors.black.withOpacity(0.28),
                              Colors.black.withOpacity(0.96),
                            ],
                            stops: const [0.0, 0.42, 1.0],
                          ),
                        ),
                      ),
                      Positioned(
                        top: 14,
                        right: 14,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(color: gold, borderRadius: BorderRadius.circular(5)),
                          child: Text(
                            isSeries
                                ? appText('مسلسل جديد', 'NEW SERIES', 'YENİ DİZİ')
                                : appText('فيلم جديد', 'NEW MOVIE', 'YENİ FİLM'),
                            style: TextStyle(color: homeText, fontSize: 10, fontWeight: FontWeight.w900, letterSpacing: 1),
                          ),
                        ),
                      ),
                      Positioned(
                        left: 18,
                        right: 18,
                        bottom: 20,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              appText('أحدث الإضافات', 'LATEST ADDITIONS', 'SON EKLENENLER'),
                              style: const TextStyle(color: Color(0xFFFF4B55), fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 1),
                            ),
                            const SizedBox(height: 7),
                            Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: homeText, fontSize: 27, fontWeight: FontWeight.w900, height: 1.1),
                            ),
                            const SizedBox(height: 14),
                            Row(
                              children: [
                                ElevatedButton.icon(
                                  onPressed: () => openDetails(featured, isSeries: isSeries),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: gold,
                                    foregroundColor: homeText,
                                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
                                  ),
                                  icon: const Icon(Icons.play_arrow, size: 21),
                                  label: Text(appText('مشاهدة', 'Watch', 'İzle'), style: const TextStyle(fontWeight: FontWeight.bold)),
                                ),
                                const SizedBox(width: 9),
                                OutlinedButton.icon(
                                  onPressed: () => openDetails(featured, isSeries: isSeries),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: homeText,
                                    side: BorderSide(color: homeSecondaryText),
                                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
                                  ),
                                  icon: const Icon(Icons.info_outline, size: 18),
                                  label: Text(appText('التفاصيل', 'Details', 'Detaylar')),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
              if (items.length > 1)
                Positioned(
                  bottom: 7,
                  left: 0,
                  right: 0,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: List.generate(items.length, (index) {
                      final active = index == _featuredIndex;
                      return AnimatedContainer(
                        duration: const Duration(milliseconds: 220),
                        width: active ? 18 : 6,
                        height: 6,
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        decoration: BoxDecoration(
                          color: active ? gold : Colors.white54,
                          borderRadius: BorderRadius.circular(6),
                        ),
                      );
                    }),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget homeContent() {
    Widget mainCard({
      required IconData icon,
      required String title,
      required String subtitle,
      required Color accent,
      required VoidCallback onTap,
      bool live = false,
    }) {
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: onTap,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [accent.withOpacity(0.16), const Color(0xFF10151D)],
                  ),
                  border: Border.all(color: accent.withOpacity(0.30), width: 1),
                ),
                child: Stack(
                  children: [
                    Positioned(
                      right: 10, bottom: 7,
                      child: Icon(icon, size: 76, color: accent.withOpacity(0.045)),
                    ),
                    if (live)
                      Positioned(
                        top: 8, left: 9,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFF8D3441).withOpacity(0.24),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: const Color(0xFFE66D75).withOpacity(0.7)),
                          ),
                          child: const Text('● LIVE', style: TextStyle(color: Color(0xFFFF8585), fontSize: 9, fontWeight: FontWeight.w900, letterSpacing: 1)),
                        ),
                      ),
                    Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 48, height: 48,
                            decoration: BoxDecoration(
                              color: accent.withOpacity(0.14),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: accent.withOpacity(0.28)),
                            ),
                            child: Icon(icon, color: accent, size: 36),
                          ),
                          const SizedBox(height: 5),
                          Text(title, style: TextStyle(color: homeText, fontSize: 20, fontWeight: FontWeight.w800)),
                          const SizedBox(height: 2),
                          Text(subtitle, textAlign: TextAlign.center,
                            style: TextStyle(color: homeSecondaryText, fontSize: 11),
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget homePosterStrip(
      String title,
      Future<List<Map<String, dynamic>>> future, {
      required bool isSeries,
      required int visibleCount,
    }) {
      return SizedBox(
        height: 105,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 3, right: 3, bottom: 5),
              child: Row(
                children: [
                  Container(width: 3, height: 15, color: gold),
                  const SizedBox(width: 7),
                  Text(title, style: TextStyle(color: homeText, fontSize: 13, fontWeight: FontWeight.bold)),
                ],
              ),
            ),
            Expanded(
              child: FutureBuilder<List<Map<String, dynamic>>>(
                future: future,
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: gold)));
                  }
                  final items = snapshot.data ?? [];
                  if (items.isEmpty) {
                    return Align(
                      alignment: Alignment.centerRight,
                      child: Text('لا يوجد محتوى منشور حالياً', style: TextStyle(color: homeSecondaryText, fontSize: 10)),
                    );
                  }
                  return LayoutBuilder(
                    builder: (context, constraints) {
                      final count = visibleCount.clamp(2, 6).toInt();
                      final itemWidth = ((constraints.maxWidth - 8 * (count - 1)) / count).clamp(72.0, constraints.maxWidth).toDouble();
                      return ListView.builder(
                        scrollDirection: Axis.horizontal,
                        reverse: true,
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        itemCount: items.length,
                        itemBuilder: (context, index) {
                          final item = items[index];
                          final imageUrl = valueOf(item['poster_url'], valueOf(item['backdrop_url'], valueOf(item['logo_url'])));
                          final itemTitle = valueOf(item['title'], valueOf(item['name'], ''));
                          return GestureDetector(
                            onTap: () => openDetails(item, isSeries: isSeries),
                            child: Container(
                              width: itemWidth,
                              margin: const EdgeInsets.only(left: 8),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    if (imageUrl.isNotEmpty)
                                      Image.network(imageUrl, fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) => Container(color: panel, child: Icon(isSeries ? Icons.video_library : Icons.movie, color: gold, size: 22)))
                                    else
                                      Container(color: panel, child: Icon(isSeries ? Icons.video_library : Icons.movie, color: gold, size: 22)),
                                    Align(
                                      alignment: Alignment.bottomCenter,
                                      child: Container(
                                        width: double.infinity,
                                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                                        color: Colors.black.withOpacity(0.66),
                                        child: Text(itemTitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.w600)),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      );
    }

    Widget actionButton(IconData icon, String label, VoidCallback onTap, {Color? accent}) {
      final color = accent ?? homeText;
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5),
          child: SizedBox(
            height: 40,
            child: Material(
              color: const Color(0xFF292E38),
              borderRadius: BorderRadius.circular(12),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: onTap,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(icon, color: color, size: 17),
                    const SizedBox(width: 6),
                    Flexible(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: homeText, fontSize: 10, fontWeight: FontWeight.w600))),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final categoryCardsHeight = (MediaQuery.of(context).size.height * 0.46)
        .clamp(160.0, 230.0).toDouble();
    return Container(
      color: const Color(0xFF080E13),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 10, 22, 12),
        child: Column(
          children: [
            SizedBox(
              height: 54,
              child: Row(
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      RichText(text: TextSpan(children: [
                        TextSpan(text: 'SHAM ', style: TextStyle(color: homeText, fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 1)),
                        TextSpan(text: 'TV PLUS', style: TextStyle(color: const Color(0xFF27B889), fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 1)),
                      ])),
                      Text('عالمك الترفيهي في مكان واحد', style: TextStyle(color: homeSecondaryText, fontSize: 9)),
                    ],
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                    decoration: BoxDecoration(color: const Color(0xFF26343A), borderRadius: BorderRadius.circular(22)),
                    child: const Text('جاهز للمشاهدة...', style: TextStyle(color: Color(0xFF35C99A), fontSize: 10, fontWeight: FontWeight.w600)),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: appText('الإعدادات', 'Settings', 'Ayarlar'),
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AppSettingsPage())),
                    icon: const Icon(Icons.settings_rounded, color: Color(0xFFE5EAF0), size: 22),
                    style: IconButton.styleFrom(backgroundColor: const Color(0xFF29313B), fixedSize: const Size(42, 42)),
                  ),
                  const SizedBox(width: 12),
                  Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(TimeOfDay.now().format(context), style: TextStyle(color: homeText, fontSize: 17, fontWeight: FontWeight.w700)),
                      Text(DateTime.now().toString().substring(0, 10), style: TextStyle(color: homeSecondaryText, fontSize: 9)),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 7),
            SizedBox(
              height: categoryCardsHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  mainCard(icon: Icons.video_library_rounded, title: 'المسلسلات', subtitle: 'أحدث وأقوى المسلسلات',
                    accent: const Color(0xFF8588F5), onTap: () => setState(() => selectedTab = 2)),
                  mainCard(icon: Icons.live_tv_rounded, title: 'القنوات', subtitle: 'أفضل القنوات بين يديك',
                    accent: const Color(0xFF39C99C), live: true,
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ChannelsPackagesPage(cinemaLaunch: true)))),
                  mainCard(icon: Icons.local_movies_rounded, title: 'الأفلام', subtitle: 'أحدث الأفلام وأفضلها',
                    accent: const Color(0xFFF2B84D), onTap: () => setState(() => selectedTab = 1)),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
        ),
      ),
    );
  }

  Widget moviesPage() {
    return PackageCatalogPage(
      contentType: 'movie',
      title: appText('الأفلام', 'Movies', 'Filmler'),
      onSelect: (item) => openDetails(item, isSeries: false),
      onHome: () { if (mounted) setState(() => selectedTab = 0); },
    );
  }

  Widget tvPage() {
    return PackageCatalogPage(
      contentType: 'series',
      title: appText('المسلسلات', 'Series', 'Diziler'),
      onSelect: (item) => openDetails(item, isSeries: true),
      onHome: () { if (mounted) setState(() => selectedTab = 0); },
    );
  }

  Widget channelsPage() {
    return const ChannelsPackagesPage();
  }

  Widget _buildFloatingNavItem({
    required IconData icon,
    required IconData selectedIcon,
    required String label,
    required int index,
  }) {
    final selected = selectedTab == index;
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(19),
            onTap: () {
              if (index == 3) {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => const ChannelsPackagesPage(cinemaLaunch: true),
                  ),
                );
                return;
              }
              if (index == 4) {
                Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AppSettingsPage()));
                return;
              }
              if (selectedTab != index) {
                setState(() => selectedTab = index);
              }
            },
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 230),
              curve: Curves.easeOutCubic,
              decoration: BoxDecoration(
                gradient: selected
                    ? LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          Color.lerp(bottomNavPrimary, Colors.white, 0.18)!,
                          bottomNavPrimary,
                          Color.lerp(bottomNavPrimary, Colors.black, 0.12)!,
                        ],
                      )
                    : null,
                borderRadius: BorderRadius.circular(18),
                boxShadow: selected
                    ? [
                        BoxShadow(
                          color: bottomNavPrimary.withOpacity(0.32),
                          blurRadius: 13,
                          spreadRadius: -2,
                          offset: const Offset(0, 3),
                        ),
                        BoxShadow(
                          color: Colors.white.withOpacity(0.18),
                          blurRadius: 3,
                          offset: const Offset(0, 1),
                        ),
                      ]
                    : const [],
              ),
              child: Center(
                child: AnimatedScale(
                  scale: selected ? 1.04 : 1,
                  duration: const Duration(milliseconds: 220),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        selected ? selectedIcon : icon,
                        size: selected ? 21 : 20,
                        color: selected
                            ? Colors.black.withOpacity(0.88)
                            : bottomNavSecondaryText,
                      ),
                      const SizedBox(height: 3),
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: selected
                              ? Colors.black.withOpacity(0.9)
                              : bottomNavSecondaryText,
                          fontSize: selected ? 9.5 : 9,
                          fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      homeContent(),
      moviesPage(),
      tvPage(),
      const SizedBox.shrink(),
      const SizedBox.shrink(),
    ];

    return PopScope(
      canPop: false,
      onPopInvoked: _handleSystemBack,
      child: Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: bg,
        body: SafeArea(
          child: IndexedStack(
            index: selectedTab,
            children: pages,
          ),
        ),
      ),
      ),
    );
  }
}

class PackageCatalogPage extends StatefulWidget {
  final String contentType;
  final String title;
  final ValueChanged<Map<String, dynamic>> onSelect;
  final VoidCallback? onHome;

  const PackageCatalogPage({
    super.key,
    required this.contentType,
    required this.title,
    required this.onSelect,
    this.onHome,
  });

  @override
  State<PackageCatalogPage> createState() => _PackageCatalogPageState();
}

class _PackageCatalogPageState extends State<PackageCatalogPage> {
  String get themeSection => widget.contentType == 'movie'
      ? 'movies'
      : widget.contentType == 'series'
          ? 'series'
          : 'live';
  Color get sectionBackground => AppTheme.sectionColor(themeSection, 'background');
  Color get sectionPrimary => AppTheme.sectionColor(themeSection, 'primary');
  Color get sectionPanel => AppTheme.sectionColor(themeSection, 'panel');
  Color get sectionText => AppTheme.sectionColor(themeSection, 'text');
  Color get sectionSecondaryText => AppTheme.sectionColor(themeSection, 'secondaryText');
  Color get sectionButton => AppTheme.sectionColor(themeSection, 'button');
  Color get sectionBorder => AppTheme.sectionColor(themeSection, 'border');
  Color get sectionPackageBorder => AppTheme.sectionColor(themeSection, 'packageBorder');
  Color get sectionBadge => AppTheme.sectionColor(themeSection, 'badge');
  Color get packageMenuBackground => AppTheme.sectionColor('packageMenu', 'background');
  Color get packageMenuPrimary => AppTheme.sectionColor('packageMenu', 'primary');
  Color get packageMenuPanel => AppTheme.sectionColor('packageMenu', 'panel');
  Color get packageMenuText => AppTheme.sectionColor('packageMenu', 'text');
  Color get packageMenuSecondaryText => AppTheme.sectionColor('packageMenu', 'secondaryText');
  Color get packageMenuBorder => AppTheme.sectionColor('packageMenu', 'border');

  bool loading = true;
  bool sidebarOpen = false;
  bool swipeSidebarEnabled = true;
  String? error;
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  String _searchQuery = '';
  String? _selectedSearchCategory;
  bool _searchFocused = false;
  String? selectedPackageId;
  int gridColumns = 5;
  int _packagePageIndex = 0;
  double titleFontSize = 12;
  double posterScale = 1.0;
  double sidebarWidth = 110;
  double sidebarButtonSize = 42;
  double packageFontSize = 11;
  double sectionFontSize = 12;
  double packageIconSize = 15;
  double packageItemHeight = 38;
  double sidebarButtonX = 2;
  double sidebarButtonY = 2;
  List<Map<String, dynamic>> packages = [];
  static const int _packagePageSize = 50;
  final Map<String, List<Map<String, dynamic>>> packageContents = {};
  final Map<String, List<Map<String, dynamic>>> _allPackageSeriesContents = {};
  final Map<String, int> _packageOffsets = {};
  final Map<String, bool> _packageHasMore = {};
  final Map<String, bool> _packageLoadingMore = {};
  List<Map<String, dynamic>> allCatalogItems = [];
  bool _allCatalogItemsLoaded = false;
  Future<void>? _searchCatalogFuture;

  String get tableName => widget.contentType == 'movie' ? 'movies' : 'series';

  @override
  void initState() {
    super.initState();
    AppTheme.revision.addListener(_onThemeChanged);
    appSettingsRefreshNotifier.addListener(_onSidebarSettingsChanged);
    _loadSidebarSettings();
    _loadGridColumnsSetting();
    _searchFocusNode.addListener(() {
      if (mounted) setState(() => _searchFocused = _searchFocusNode.hasFocus);
      if (_searchFocusNode.hasFocus) {
        _loadAllCatalogItemsForSearch();
      }
    });
    _loadPackages();
  }

  void _onThemeChanged() {
    if (mounted) setState(() {});
  }

  void _onSidebarSettingsChanged() {
    _loadSidebarSettings();
    _loadGridColumnsSetting();
  }

  Future<void> _loadGridColumnsSetting() async {
    try {
      final key = widget.contentType == 'movie'
          ? 'movies_grid_columns_sham_tv_plus'
          : 'series_grid_columns_sham_tv_plus';
      final rows = await AuthService.client
          .from('app_settings')
          .select('setting_key,setting_value')
          .inFilter('setting_key', [
            key,
            widget.contentType == 'movie'
                ? 'movies_title_font_size_sham_tv_plus'
                : 'series_title_font_size_sham_tv_plus',
            widget.contentType == 'movie'
                ? 'movies_poster_scale_sham_tv_plus'
                : 'series_poster_scale_sham_tv_plus',
          ]);
      int? columns;
      double? fontSize;
      double? savedPosterScale;
      for (final row in rows) {
        final settingKey = row['setting_key']?.toString();
        if (settingKey == key) {
          columns = int.tryParse(row['setting_value']?.toString() ?? '');
        } else if (settingKey?.endsWith('_title_font_size_sham_tv_plus') == true) {
          fontSize = double.tryParse(row['setting_value']?.toString() ?? '');
        } else if (settingKey?.endsWith('_poster_scale_sham_tv_plus') == true) {
          savedPosterScale = double.tryParse(row['setting_value']?.toString() ?? '');
        }
      }
      if (mounted) {
        setState(() {
          if (columns != null) gridColumns = columns!.clamp(2, 6).toInt();
          if (fontSize != null) titleFontSize = fontSize!.clamp(9, 18).toDouble();
          if (savedPosterScale != null) posterScale = savedPosterScale!.clamp(0.35, 2.0).toDouble();
        });
      }
    } catch (_) {}
  }

  Future<void> _loadSidebarSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      sidebarWidth = (prefs.getDouble('shamtv_catalog_sidebar_width') ?? 110).clamp(90, 160).toDouble();
      sidebarButtonSize = (prefs.getDouble('shamtv_catalog_sidebar_button') ?? 42).clamp(34, 56).toDouble();
      sidebarButtonX = (prefs.getDouble('shamtv_catalog_button_x') ?? 2).clamp(0, 100).toDouble();
      sidebarButtonY = (prefs.getDouble('shamtv_catalog_button_y') ?? 2).clamp(0, 100).toDouble();
      packageFontSize = (prefs.getDouble('shamtv_catalog_package_font') ?? 11).clamp(9, 15).toDouble();
      sectionFontSize = (prefs.getDouble('shamtv_catalog_section_font') ?? 12).clamp(10, 16).toDouble();
      packageIconSize = (prefs.getDouble('shamtv_catalog_package_icon') ?? 15).clamp(12, 22).toDouble();
      packageItemHeight = (prefs.getDouble('shamtv_catalog_package_height') ?? 38).clamp(30, 60).toDouble();
      swipeSidebarEnabled = prefs.getBool('shamtv_swipe_packages_sidebar') ?? true;
    });
  }

  @override
  void dispose() {
    AppTheme.revision.removeListener(_onThemeChanged);
    appSettingsRefreshNotifier.removeListener(_onSidebarSettingsChanged);
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  Future<void> _loadAllCatalogItemsForSearch() async {
    if (_allCatalogItemsLoaded) return;
    if (_searchCatalogFuture != null) return _searchCatalogFuture!;
    _searchCatalogFuture = () async {
      try {
        final rows = <Map<String, dynamic>>[];
        for (var offset = 0;; offset += 500) {
          final page = await AuthService.client
              .from(tableName)
              .select()
              .eq('is_published', true)
              .order('created_at', ascending: false)
              .order('id')
              .range(offset, offset + 499);
          rows.addAll(page.map((row) => Map<String, dynamic>.from(row)));
          if (page.length < 500) break;
        }
        rows.sort((a, b) => _seriesDisplayDate(b).compareTo(_seriesDisplayDate(a)));
         allCatalogItems = rows;
        _allCatalogItemsLoaded = true;
      } catch (_) {
        // Search can still use the items already loaded in package batches.
      } finally {
        _searchCatalogFuture = null;
        if (mounted) setState(() {});
      }
    }();
    return _searchCatalogFuture!;
  }

  Future<List<Map<String, dynamic>>> _applySimilarContentGroups(
    List<Map<String, dynamic>> sourceItems, {
    String? packageId,
  }) async {
    if (widget.contentType != 'movie' && widget.contentType != 'series') {
      return sourceItems;
    }
    try {
      final row = await AuthService.client
          .from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'similar_content_groups')
          .maybeSingle();
      final raw = row?['setting_value'];
      final value = raw is Map
          ? Map<String, dynamic>.from(raw)
          : raw is String && raw.trim().isNotEmpty
              ? Map<String, dynamic>.from(jsonDecode(raw) as Map)
              : <String, dynamic>{};
      final groups = (value['groups'] as List? ?? const [])
          .whereType<Map>()
          .map((group) => Map<String, dynamic>.from(group))
          .where((group) => group['content_type']?.toString() == widget.contentType)
          .toList();
      if (groups.isEmpty) return sourceItems;

      final flatItems = <Map<String, dynamic>>[];
      for (final item in sourceItems) {
        if (item['_isSimilarGroup'] == true) {
          flatItems.addAll((item['_similarGroupMembers'] as List? ?? const [])
              .whereType<Map>()
              .map((member) => Map<String, dynamic>.from(member)));
        } else {
          flatItems.add(Map<String, dynamic>.from(item));
        }
      }
      final byId = <String, Map<String, dynamic>>{
        for (final item in flatItems)
          if (valueOf(item['id']).isNotEmpty) valueOf(item['id']): item,
      };
      final replacements = <int, Map<String, dynamic>>{};
      final hiddenIds = <String>{};
      final claimedIds = <String>{};

      for (final group in groups) {
        final members = (group['members'] as List? ?? const [])
            .whereType<Map>()
            .map((member) => Map<String, dynamic>.from(member))
            .toList()
          ..sort((a, b) => ((a['order'] as num?)?.toInt() ?? 0)
              .compareTo((b['order'] as num?)?.toInt() ?? 0));
        if (members.length < 2) continue;
        final memberIds = members.map((m) => valueOf(m['id'])).toList();
        if (memberIds.any((id) => id.isEmpty) || memberIds.toSet().length != memberIds.length) continue;
        if (memberIds.any(claimedIds.contains)) continue;
        if (packageId != null) {
          final links = await AuthService.client.from('content_package_items')
              .select('content_id')
              .eq('package_id', packageId)
              .eq('content_type', widget.contentType)
              .inFilter('content_id', memberIds);
          final linkedIds = links.map((link) => valueOf(link['content_id'])).toSet();
          // A merged group belongs here when at least one member is linked to this package.
          // Keep all group members together so seasons/parts remain accessible.
          if (!memberIds.any(linkedIds.contains)) continue;
        }
        final missingIds = memberIds.where((id) => !byId.containsKey(id)).toList();
        for (var start = 0; start < missingIds.length; start += 50) {
          final end = start + 50 < missingIds.length ? start + 50 : missingIds.length;
          final rows = await AuthService.client.from(tableName).select()
              .inFilter('id', missingIds.sublist(start, end))
              .eq('is_published', true);
          for (final row in rows) {
            final record = Map<String, dynamic>.from(row);
            byId[valueOf(record['id'])] = record;
          }
        }
        if (memberIds.any((id) => !byId.containsKey(id))) continue;
        final records = <Map<String, dynamic>>[];
        for (var i = 0; i < members.length; i++) {
          final record = Map<String, dynamic>.from(byId[memberIds[i]]!);
          record['_groupOrder'] = (members[i]['order'] as num?)?.toInt() ?? i + 1;
          record['_groupLabel'] = valueOf(members[i]['label'],
              widget.contentType == 'series' ? 'الموسم ${i + 1}' : 'الجزء ${i + 1}');
          records.add(record);
        }
        final primaryId = valueOf(group['primary_id']);
        final primary = records.firstWhere((record) => valueOf(record['id']) == primaryId,
            orElse: () => records.first);
        final firstIndex = flatItems.indexWhere((item) => memberIds.contains(valueOf(item['id'])));
        if (firstIndex < 0) continue;
        replacements[firstIndex] = {
          ...primary,
          'title': valueOf(group['title'], valueOf(primary['title'])),
          'poster_url': valueOf(group['poster_url'], valueOf(primary['poster_url'])),
          '_isSimilarGroup': true,
          '_similarGroupType': widget.contentType,
          '_similarGroupMembers': records,
          '_isSeries': widget.contentType == 'series',
        };
        hiddenIds.addAll(memberIds);
        claimedIds.addAll(memberIds);
      }

      final result = <Map<String, dynamic>>[];
      for (var i = 0; i < flatItems.length; i++) {
        final replacement = replacements[i];
        if (replacement != null) result.add(replacement);
        if (!hiddenIds.contains(valueOf(flatItems[i]['id']))) {
          result.add(flatItems[i]);
        }
      }
      return result;
    } catch (_) {
      return sourceItems;
    }
  }

  Future<void> _loadMorePackage(String packageId) async {
    if (_packageLoadingMore[packageId] == true ||
        _packageHasMore[packageId] != true) return;
    if (mounted) {
      setState(() => _packageLoadingMore[packageId] = true);
    }
    try {
      final offset = _packageOffsets[packageId] ?? 0;
      final cachedSeries = _allPackageSeriesContents[packageId];
      if (widget.contentType == 'series' && cachedSeries != null) {
        final nextItems = cachedSeries.skip(offset).take(_packagePageSize).toList();
        packageContents[packageId] = [
          ...(packageContents[packageId] ?? <Map<String, dynamic>>[]),
          ...nextItems,
        ];
        _packageOffsets[packageId] = offset + nextItems.length;
        _packageHasMore[packageId] = _packageOffsets[packageId]! < cachedSeries.length;
        return;
      }
      final links = await AuthService.client
          .from('content_package_items')
          .select('content_id')
          .eq('package_id', packageId)
          .eq('content_type', widget.contentType)
          .order('id')
          .range(offset, offset + _packagePageSize - 1);
      final ids = links
          .map((row) => row['content_id'].toString())
          .where((id) => id.isNotEmpty)
          .toList();
      final items = <Map<String, dynamic>>[];
      if (ids.isNotEmpty) {
        final contentRows = await AuthService.client
            .from(tableName)
            .select()
            .inFilter('id', ids)
            .eq('is_published', true);
        items.addAll(contentRows.map((row) => Map<String, dynamic>.from(row)));
      }
      final current = packageContents[packageId] ?? <Map<String, dynamic>>[];
      final seen = current.map((item) => valueOf(item['id'])).toSet();
      current.addAll(items.where((item) => !seen.contains(valueOf(item['id']))));
      current.sort((a, b) => _seriesDisplayDate(b).compareTo(_seriesDisplayDate(a)));
      packageContents[packageId] = await _applySimilarContentGroups(current, packageId: packageId);
      _packageOffsets[packageId] = offset + links.length;
      _packageHasMore[packageId] = links.length == _packagePageSize;
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) {
        setState(() => _packageLoadingMore[packageId] = false);
      }
    }
  }

  Widget _loadMorePackageButton(String packageId) {
    if (_packageHasMore[packageId] != true) return const SizedBox.shrink();
    final isLoading = _packageLoadingMore[packageId] == true;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Center(
        child: OutlinedButton(
          onPressed: isLoading ? null : () => _loadMorePackage(packageId),
          style: OutlinedButton.styleFrom(
            foregroundColor: sectionPrimary,
            side: BorderSide(color: sectionPrimary.withOpacity(0.55)),
          ),
          child: isLoading
              ? SizedBox(
                  width: 17,
                  height: 17,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: sectionPrimary,
                  ),
                )
              : Text(appText('تحميل المزيد', 'Load more', 'Daha fazla yükle')),
        ),
      ),
    );
  }

  Future<void> _loadPackages() async {
    if (mounted) {
      setState(() {
        loading = true;
        error = null;
        selectedPackageId = null;
      });
    }
    try {
      try {
        final namespacedGridKey = widget.contentType == 'movie'
            ? 'movies_grid_columns_sham_tv_plus'
            : 'series_grid_columns_sham_tv_plus';
        final legacyGridKey = widget.contentType == 'movie'
            ? 'movies_grid_columns'
            : 'series_grid_columns';
        var gridSetting = await AuthService.client
            .from('app_settings')
            .select('setting_value')
            .eq('setting_key', namespacedGridKey)
            .maybeSingle();
        // Preserve the previous layout the first time this app-specific key is used.
        gridSetting ??= await AuthService.client
            .from('app_settings')
            .select('setting_value')
            .eq('setting_key', legacyGridKey)
            .maybeSingle();
        final savedColumns = int.tryParse(
          gridSetting?['setting_value']?.toString() ?? '',
        );
        gridColumns = (savedColumns ?? 5).clamp(2, 6).toInt();
      } catch (_) {
        gridColumns = 5;
      }

      final rows = await AuthService.client
          .from('content_packages')
          .select('id,name,sort_order')
          .eq('content_type', widget.contentType)
          .order('sort_order')
          .order('created_at');

      final loadedPackages =
          rows.map((row) => Map<String, dynamic>.from(row)).toList();
      packageContents.clear();
      _packageOffsets.clear();
      _allPackageSeriesContents.clear();
      _packageHasMore.clear();
      _packageLoadingMore.clear();
      allCatalogItems = [];
      _allCatalogItemsLoaded = false;

      await Future.wait(loadedPackages.map((package) async {
        final packageId = package['id'].toString();
        // Fetch package links in bounded pages. Series packages may contain
        // thousands of records; avoid one unbounded response and a giant IN filter.
        final links = <Map<String, dynamic>>[];
        if (widget.contentType == 'series') {
          for (var linkOffset = 0;; linkOffset += 500) {
            final page = await AuthService.client
                .from('content_package_items')
                .select('content_id')
                .eq('package_id', packageId)
                .eq('content_type', widget.contentType)
                .order('id')
                .range(linkOffset, linkOffset + 499);
            links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
            if (page.length < 500) break;
          }
        } else {
          final page = await AuthService.client
              .from('content_package_items')
              .select('content_id')
              .eq('package_id', packageId)
              .eq('content_type', widget.contentType)
              .order('id')
              .range(0, _packagePageSize - 1);
          links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
        }
        final ids = links
            .map((row) => row['content_id'].toString())
            .where((id) => id.isNotEmpty)
            .toSet()
            .toList();
        var items = <Map<String, dynamic>>[];
        // Keep each PostgREST IN filter short instead of sending every series ID.
        const contentBatchSize = 50;
        for (var start = 0; start < ids.length; start += contentBatchSize) {
          final end = (start + contentBatchSize < ids.length)
              ? start + contentBatchSize
              : ids.length;
          final contentRows = await AuthService.client
              .from(tableName)
              .select()
              .inFilter('id', ids.sublist(start, end))
              .eq('is_published', true);
          items.addAll(contentRows.map((row) => Map<String, dynamic>.from(row)));
        }
        items.sort((a, b) => _seriesDisplayDate(b).compareTo(_seriesDisplayDate(a)));
        items = await _applySimilarContentGroups(items, packageId: packageId);
        if (widget.contentType == 'series') {
          _allPackageSeriesContents[packageId] = items;
          items = items.take(_packagePageSize).toList();
          _packageOffsets[packageId] = items.length;
          _packageHasMore[packageId] =
              _packageOffsets[packageId]! < _allPackageSeriesContents[packageId]!.length;
        } else {
          _packageOffsets[packageId] = links.length;
          _packageHasMore[packageId] = links.length == _packagePageSize;
        }
        packageContents[packageId] = items;
        _packageLoadingMore[packageId] = false;
      }));

      packages = loadedPackages;
      selectedPackageId = loadedPackages.isNotEmpty
          ? loadedPackages.first['id'].toString()
          : null;
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
  }

  List<String> get _availableSearchCategories {
    final categories = <String>{};
    for (final item in allCatalogItems) {
      categories.addAll(valueOf(item['category'])
          .split(RegExp(r'[,،|;؛]+'))
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty));
    }
    return categories.toList()..sort();
  }

  List<Map<String, dynamic>> _filterCatalogItems(List<Map<String, dynamic>> items) {
    final q = _searchQuery.trim().toLowerCase();
    return items.where((item) {
      final categoryText = valueOf(item['category']);
      final matchesCategory = _selectedSearchCategory == null ||
          categoryText.split(RegExp(r'[,،|;؛]+'))
              .map((value) => value.trim())
              .contains(_selectedSearchCategory);
      final text = [item['title'], item['title_en'], item['original_title'], item['category'], item['release_year']]
          .map((v) => v?.toString() ?? '').join(' ').toLowerCase();
      return matchesCategory && (q.isEmpty || text.contains(q));
    }).toList();
  }

  List<Map<String, dynamic>> get selectedItems {
    if (_searchQuery.trim().isNotEmpty || _selectedSearchCategory != null) {
      return _filterCatalogItems(allCatalogItems);
    }
    return selectedPackageId == null ? [] : _filterCatalogItems(packageContents[selectedPackageId!] ?? []);
  }

  void _openPackage(String id) {
    setState(() {
      selectedPackageId = id;
      _packagePageIndex = 0;
      sidebarOpen = false;
    });
  }

  Widget _poster(Map<String, dynamic> item, {double width = 66}) {
    final url = valueOf(item['poster_url']);
    final displayWidth = width.isFinite ? width * posterScale : width;
    return ClipRRect(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
      child: SizedBox(
        width: displayWidth,
        child: AspectRatio(
          aspectRatio: 0.68,
          child: url.isEmpty
              ? Container(
                  color: sectionPanel,
                  child: Icon(Icons.movie, color: sectionPrimary, size: 28),
                )
              : Image.network(
                  url,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => Container(
                    color: sectionPanel,
                    child: Icon(Icons.movie, color: sectionPrimary, size: 28),
                  ),
                ),
        ),
      ),
    );
  }

  Widget _packageShelf(Map<String, dynamic> package, double cardWidth) {
    final id = package['id'].toString();
    final contents = _filterCatalogItems(packageContents[id] ?? []);
    final name = package['name']?.toString() ?? 'باقة';

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: sectionText,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Text(
                '${contents.length} ${appText('عنصر', 'items', 'içerik')}',
                style: TextStyle(color: sectionSecondaryText, fontSize: 10),
              ),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: sectionButton),
                onPressed: () => _openPackage(id),
                child: Text(
                  appText('عرض الكل', 'See all', 'Tümünü gör'),
                  style: TextStyle(color: sectionPrimary, fontSize: 11),
                ),
              ),
            ],
          ),
          if (contents.isEmpty)
            Container(
              height: 82,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: sectionPanel,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                appText('لا يوجد محتوى في هذه الباقة حالياً',
                    'No content in this package yet',
                    'Bu pakette henüz içerik yok'),
                style: TextStyle(color: sectionSecondaryText, fontSize: 11),
              ),
            )
          else
            SizedBox(
              height: cardWidth / 0.68 + 42,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: contents.length,
                separatorBuilder: (_, __) => const SizedBox(width: 7),
                itemBuilder: (context, index) {
                  final item = contents[index];
                  return SizedBox(
                    width: cardWidth,
                    child: GestureDetector(
                      onTap: () => widget.onSelect(item),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _poster(item, width: cardWidth),
                          Container(
                            height: 42,
                            width: double.infinity,
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            decoration: BoxDecoration(
                              color: AppTheme.color('mediaTitleBackground'),
                              borderRadius: const BorderRadius.vertical(bottom: Radius.circular(8)),
                            ),
                            child: Text(
                              valueOf(item['title'],
                                  appText('بدون عنوان', 'Untitled', 'Başlıksız')),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: AppTheme.color('mediaTitleText'),
                                fontSize: titleFontSize.clamp(9, 18).toDouble(),
                                fontWeight: FontWeight.bold,
                                height: 1.12,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          _loadMorePackageButton(id),
          const SizedBox(height: 5),
          Divider(color: sectionBorder, height: 1),
        ],
      ),
    );
  }

  Widget _sidebar() {
    return Container(
      width: sidebarWidth,
      decoration: BoxDecoration(
        color: packageMenuBackground,
        border: Border(right: BorderSide(color: packageMenuBorder)),
      ),
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 8),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(7, 4, 7, 10),
            child: Text(
              appText('الباقات', 'PACKAGES', 'PAKETLER'),
              style: TextStyle(
                color: packageMenuText,
                fontSize: sectionFontSize,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          ...packages.map((package) {
            final id = package['id'].toString();
            final active = id == selectedPackageId;
            return Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Material(
                color: active ? packageMenuPrimary : packageMenuPanel,
                borderRadius: BorderRadius.circular(8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _openPackage(id),
                  child: SizedBox(
                    height: packageItemHeight,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Row(
                        children: [
                          Icon(
                            Icons.live_tv,
                            color: active ? packageMenuText : packageMenuSecondaryText,
                            size: packageIconSize,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              package['name']?.toString() ?? 'باقة',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: packageMenuText,
                                fontSize: packageFontSize,
                                fontWeight: active
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _allShelves() {
    return LayoutBuilder(
      builder: (context, constraints) {
        // أربع إلى خمس بطاقات تقريباً ضمن عرض الرف، مع إمكانية السحب لبقية المحتوى.
        final cardWidth =
            ((constraints.maxWidth - 30) / 4.4).clamp(48.0, 82.0).toDouble();
        return ListView.builder(
          padding: EdgeInsets.zero,
          itemCount: packages.length,
          itemBuilder: (context, index) =>
              _packageShelf(packages[index], cardWidth),
        );
      },
    );
  }

  Widget _packageDetails() {
    final package = packages.firstWhere(
      (entry) => entry['id'].toString() == selectedPackageId,
      orElse: () => <String, dynamic>{},
    );
    final contents = selectedItems;
    // The admin setting controls the number of posters in each row.
    final effectiveGridColumns = gridColumns.clamp(2, 6).toInt();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 5, 8, 5),
          child: Row(
            children: [
              Container(
                width: 3,
                height: 22,
                decoration: BoxDecoration(
                  color: sectionPrimary,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  package['name']?.toString() ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: sectionText,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Text(
                '${contents.length}',
                style: TextStyle(color: sectionSecondaryText, fontSize: 12),
              ),
            ],
          ),
        ),
        Expanded(
          child: contents.isEmpty
              ? RefreshIndicator(
                  color: sectionPrimary,
                  backgroundColor: sectionPanel,
                  onRefresh: _loadPackages,
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    children: [
                      SizedBox(
                        height: 220,
                        child: Center(
                          child: Text(
                            appText('لا يوجد محتوى في هذه الباقة حالياً',
                                'No content in this package yet',
                                'Bu pakette henüz içerik yok'),
                            style: TextStyle(color: sectionSecondaryText),
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              : RefreshIndicator(
                  color: sectionPrimary,
                  backgroundColor: sectionPanel,
                  onRefresh: _loadPackages,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      // Show two rows at a time. The admin setting controls
                      // how many posters appear across each row; remaining
                      // posters are reached by vertical scrolling.
                      final gridCellWidth = (constraints.maxWidth - 12 -
                              (effectiveGridColumns - 1) * 4) /
                          effectiveGridColumns;
                      // Fill each grid cell: previously the narrower centered
                      // card left large unused gaps between neighboring posters.
                      // Match the regular app's portrait poster ratio exactly.
                      // Do not clamp image height: that was stretching posters into
                      // wide rectangles on landscape screens.
                      final posterImageHeight = gridCellWidth / 0.68;
                      final rowHeight = posterImageHeight + 42;
                      final posterBaseWidth = gridCellWidth / posterScale;
                      return NotificationListener<ScrollNotification>(
                        onNotification: (notification) {
                          if (notification.metrics.axis == Axis.vertical &&
                              notification.metrics.extentAfter < 360 &&
                              _packageHasMore[selectedPackageId] == true) {
                            _loadMorePackage(selectedPackageId!);
                          }
                          return false;
                        },
                        child: GridView.builder(
                        scrollDirection: Axis.vertical,
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(6, 6, 6, 16),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: effectiveGridColumns,
                          mainAxisExtent: rowHeight,
                          crossAxisSpacing: 4,
                          mainAxisSpacing: 5,
                        ),
                        itemCount: contents.length,
                        itemBuilder: (context, index) {
                          final item = contents[index];
                          return GestureDetector(
                            onTap: () => widget.onSelect(item),
                            child: SizedBox(
                              width: double.infinity,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SizedBox(
                                    width: double.infinity,
                                    height: posterImageHeight,
                                    child: _poster(item, width: posterBaseWidth),
                                  ),
                                    Container(
                                      height: 42,
                                      alignment: Alignment.center,
                                      padding: const EdgeInsets.symmetric(horizontal: 4),
                                      decoration: BoxDecoration(
                                        color: AppTheme.color('mediaTitleBackground'),
                                        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(8)),
                                      ),
                                      child: Text(
                                        valueOf(item['title'],
                                            appText('بدون عنوان', 'Untitled', 'Başlıksız')),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          color: AppTheme.color('mediaTitleText'),
                                          fontWeight: FontWeight.bold,
                                          fontSize: titleFontSize.clamp(9, 18).toDouble(),
                                          height: 1.12,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final isArabic = appLocaleNotifier.value.languageCode == 'ar';
    return Container(
      color: const Color(0xFF050A08),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            SizedBox(
              height: 52,
              child: Directionality(
                textDirection: isArabic ? TextDirection.rtl : TextDirection.ltr,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 2, 14, 2),
                  child: Row(
                    children: [
                      Text(widget.title, style: TextStyle(
                        color: sectionText, fontSize: 20, fontWeight: FontWeight.w800)),
                      const Spacer(),
                      SizedBox(
                        width: 230,
                        height: 40,
                        child: TextField(
                          controller: _searchController,
                          focusNode: _searchFocusNode,
                          textDirection: TextDirection.rtl,
                          style: TextStyle(color: sectionText, fontSize: 13),
                          onChanged: (value) {
                            setState(() {
                              _searchQuery = value;
                              _selectedSearchCategory = null;
                            });
                            if (value.trim().isNotEmpty) _loadAllCatalogItemsForSearch();
                          },
                          decoration: InputDecoration(
                            hintText: widget.contentType == 'movie'
                                ? appText('بحث عن فيلم', 'Search movies', 'Film ara')
                                : appText('بحث عن مسلسل', 'Search series', 'Dizi ara'),
                            prefixIcon: Icon(Icons.search, color: sectionPrimary, size: 19),
                            suffixIcon: _searchQuery.isEmpty ? null : IconButton(
                              onPressed: () {
                                _searchController.clear();
                                setState(() => _searchQuery = '');
                              },
                              icon: Icon(Icons.close, color: sectionSecondaryText, size: 18),
                            ),
                            filled: true,
                            fillColor: const Color(0xFF101B16),
                            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(22),
                              borderSide: BorderSide(color: sectionBorder)),
                            enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(22),
                              borderSide: BorderSide(color: sectionBorder)),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Expanded(
              child: Row(
                children: [
                  SizedBox(
                    width: sidebarWidth.clamp(150.0, 205.0).toDouble(),
                    child: _sidebar(),
                  ),
                  Expanded(
                    child: Directionality(
                      textDirection: isArabic ? TextDirection.rtl : TextDirection.ltr,
                      child: Column(
                        children: [
                          if (_searchFocused && _searchQuery.trim().isEmpty && !loading)
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                children: _availableSearchCategories.map((category) => ActionChip(
                                  label: Text(category, style: const TextStyle(color: Colors.white)),
                                  backgroundColor: _selectedSearchCategory == category ? sectionPrimary : sectionPanel,
                                  side: BorderSide(color: sectionPrimary.withOpacity(0.45)),
                                  onPressed: () {
                                    setState(() {
                                      _selectedSearchCategory = category;
                                      _searchQuery = '';
                                      _searchController.clear();
                                      _searchFocusNode.unfocus();
                                    });
                                  },
                                )).toList(),
                              ),
                            ),
                          Expanded(
                            child: loading
                                ? Center(child: CircularProgressIndicator(color: sectionPrimary))
                                : error != null
                                    ? Center(child: Text(error!, style: const TextStyle(color: Colors.redAccent)))
                                    : packages.isEmpty
                                        ? Center(child: Text(
                                            appText('لا توجد باقات حالياً', 'No packages yet', 'Henüz paket yok'),
                                            style: TextStyle(color: sectionSecondaryText),
                                          ))
                                        : Padding(
                                            padding: const EdgeInsets.fromLTRB(8, 0, 12, 6),
                                            child: _packageDetails(),
                                          ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}


class AccountPage extends StatefulWidget {
  const AccountPage({super.key});

  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  bool loading = false;
  bool linkingGoogle = false;
  StreamSubscription<AuthState>? _accountAuthSubscription;

  @override
  void initState() {
    super.initState();
    authRefreshNotifier.addListener(onAuthChanged);
    _accountAuthSubscription =
        AuthService.client.auth.onAuthStateChange.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    authRefreshNotifier.removeListener(onAuthChanged);
    _accountAuthSubscription?.cancel();
    super.dispose();
  }

  void onAuthChanged() {
    if (mounted) setState(() {});
  }

  bool get isGoogleLinked {
    final user = AuthService.client.auth.currentUser;

    if (user == null) return false;

    return user.identities?.any(
          (identity) => identity.provider == 'google',
        ) ??
        false;
  }

  Future<void> openLogin() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const AuthPage(),
      ),
    );

    if (mounted) setState(() {});
  }

  Future<void> linkGoogleAccount() async {
    if (!AuthService.isLoggedIn) {
      showMessage('يرجى تسجيل الدخول أولاً');
      return;
    }

    if (isGoogleLinked) {
      showMessage('حساب Google مربوط بالفعل');
      return;
    }

    setState(() => linkingGoogle = true);

    try {
      await AuthService.linkGoogle();

      if (!mounted) return;

      showMessage(
        'تم فتح صفحة Google. أكمل الموافقة لربط حسابك.',
      );
    } catch (e) {
      if (!mounted) return;

      showMessage(
        e.toString().replaceFirst('Exception: ', ''),
      );
    } finally {
      if (mounted) {
        setState(() => linkingGoogle = false);
      }
    }
  }

  Future<void> logout() async {
    setState(() => loading = true);

    try {
      await AuthService.signOut();

      if (!mounted) return;

      setState(() {});
      showMessage('تم تسجيل الخروج');
    } catch (_) {
      if (!mounted) return;
      showMessage('تعذر تسجيل الخروج');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  void showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> inviteFriend() async {
    try {
      final row = await AuthService.client.from('app_settings')
          .select('setting_value').eq('setting_key', 'invite_link').maybeSingle();
      final raw = row?['setting_value'];
      final link = valueOf(raw is Map ? raw['url'] : raw);
      if (link.isEmpty) {
        showMessage('رابط الدعوة لم تتم إضافته بعد من لوحة الإدارة');
        return;
      }
      await AndroidIntent(
        action: 'android.intent.action.SEND',
        type: 'text/plain',
        arguments: {'android.intent.extra.TEXT': 'جرّب تطبيق ShamTV: $link'},
      ).launch();
    } catch (e) {
      showMessage('تعذر فتح المشاركة: $e');
    }
  }

  Widget accountTile({
    required IconData icon,
    required String title,
    String? subtitle,
    VoidCallback? onTap,
  }) {
    return Card(
      color: panel,
      margin: const EdgeInsets.symmetric(vertical: 6),
      child: ListTile(
        leading: Icon(icon, color: gold),
        title: Text(
          title,
          style: TextStyle(color: Colors.white),
        ),
        subtitle: subtitle == null
            ? null
            : Text(
                subtitle,
                style: TextStyle(color: Colors.white70),
              ),
        trailing: Icon(
          Icons.chevron_left,
          color: gold,
        ),
        onTap: onTap,
      ),
    );
  }

  Widget googleAccountTile() {
    final linked = isGoogleLinked;

    return Card(
      color: panel,
      margin: const EdgeInsets.symmetric(vertical: 6),
      child: ListTile(
        leading: Icon(
          Icons.g_mobiledata,
          color: gold,
          size: 32,
        ),
        title: Text(
          linked ? 'حساب Google مربوط' : 'ربط حساب Google',
          style: TextStyle(color: Colors.white),
        ),
        subtitle: Text(
          linked
              ? 'يمكنك تسجيل الدخول باستخدام Google'
              : 'اربط Gmail بحسابك الحالي دون إنشاء حساب جديد',
          style: TextStyle(color: Colors.white70),
        ),
        trailing: linked
            ? const Icon(
                Icons.check_circle,
                color: Colors.green,
              )
            : linkingGoogle
                ? SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      color: gold,
                      strokeWidth: 2,
                    ),
                  )
                : Icon(
                    Icons.link,
                    color: gold,
                  ),
        onTap: linked || linkingGoogle
            ? null
            : linkGoogleAccount,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final loggedIn = AuthService.isLoggedIn;

    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        const SizedBox(height: 25),
        Icon(
          Icons.account_circle,
          color: gold,
          size: 85,
        ),
        const SizedBox(height: 12),
        Center(
          child: Text(
            appText('حسابي', 'My Account', 'Hesabım'),
            style: TextStyle(
              color: Colors.white,
              fontSize: 25,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        const SizedBox(height: 25),

        if (!loggedIn) ...[
          Center(
            child: Text(
              appText('أهلاً بك في ShamTV', 'Welcome to ShamTV', 'ShamTV\'e hoş geldiniz'),
              style: TextStyle(
                color: Colors.white70,
                fontSize: 16,
              ),
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            height: 52,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: gold,
                foregroundColor: Colors.white,
              ),
              onPressed: openLogin,
              icon: const Icon(Icons.login),
              label: Text(
                appText('تسجيل الدخول أو إنشاء حساب', 'Sign in or create an account', 'Giriş yap veya hesap oluştur'),
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ),
          const SizedBox(height: 15),
          accountTile(icon: Icons.favorite_outline, title: appText('المفضلة', 'Favorites', 'Favoriler'), subtitle: appText('أفلامك ومسلسلاتك المحفوظة', 'Your saved movies and series', 'Kaydettiğiniz film ve diziler'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const FavoritesPage()))),
          accountTile(icon: Icons.history, title: appText('سجل المشاهدة', 'Watch History', 'İzleme Geçmişi'), subtitle: appText(appText('آخر ما شاهدته', 'What you watched recently', 'Son izledikleriniz'), 'What you watched recently', 'Son izledikleriniz'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const WatchHistoryPage()))),
          accountTile(icon: Icons.settings_outlined, title: appText('إعدادات التطبيق', 'App Settings', 'Uygulama Ayarları'), subtitle: appText('المشغل واللغة والشبكة والتخزين', 'Player, language, network and storage', 'Oynatıcı, dil, ağ ve depolama'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AppSettingsPage()))),
          accountTile(icon: Icons.person_add_alt_1, title: appText('دعوة صديق', 'Invite a Friend', 'Arkadaşını Davet Et'), subtitle: appText('مشاركة رابط ShamTV', 'Share the ShamTV link', 'ShamTV bağlantısını paylaş'),
            onTap: inviteFriend),
          accountTile(icon: Icons.policy_outlined, title: appText('حقوق التطبيق والخصوصية', 'Copyright & Privacy', 'Telif Hakkı ve Gizlilik'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PrivacyPage()))),
        ] else ...[
          Card(
            color: panel,
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                children: [
                  Icon(
                    Icons.account_circle,
                    color: gold,
                    size: 55,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    AuthService.userEmail ?? 'مستخدم ShamTV',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF493B25),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      AuthService.isOwner
                          ? appText('مالك التطبيق', 'App Owner', 'Uygulama Sahibi')
                          : AuthService.isAdmin
                              ? appText('مدير', 'Admin', 'Yönetici')
                              : appText('مستخدم', 'User', 'Kullanıcı'),
                      style: TextStyle(
                        color: gold,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          googleAccountTile(),

          if (AuthService.isAdmin)
            accountTile(
              icon: Icons.admin_panel_settings,
              title: appText('إدارة ShamTV', 'ShamTV Admin', 'ShamTV Yönetimi'),
              subtitle: appText('إعدادات وأدوات الإدارة', 'Administration settings and tools', 'Yönetim ayarları ve araçları'),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => AdminPage(
                      onPreviewChannel: (channel) async {
                        final channelId = valueOf(channel['id']).trim();
                        if (channelId.isEmpty) return;
                        try {
                          final loaded = await SupabaseService.getPlaybackServers(
                            contentType: 'channel',
                            contentId: channelId,
                          );
                          final servers = loaded
                              .where((server) => server['is_active'] != false &&
                                  _isPlayableChannelVideoServer(server))
                              .map((server) => Map<String, dynamic>.from(server))
                              .toList();
                          if (servers.isEmpty && valueOf(channel['stream_url']).trim().isNotEmpty) {
                            servers.add({'server_name': 'البث الأساسي', 'stream_url': valueOf(channel['stream_url']).trim(), 'is_active': true});
                          }
                          if (servers.isEmpty) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('لا يوجد رابط تشغيل فعال لهذه القناة')),
                            );
                            return;
                          }
                          var selected = servers.indexWhere((server) =>
                            valueOf(server['stream_url']).trim().isNotEmpty &&
                            StreamSourceDetector.isDirectMediaUrl(valueOf(server['stream_url']).trim()));
                          if (selected < 0) selected = 0;
                          await Navigator.of(context).push(MaterialPageRoute(
                            builder: (_) => ShamTVPlayerPage(
                              url: valueOf(servers[selected]['stream_url']).trim(),
                              title: valueOf(channel['name'], 'معاينة قناة'),
                              servers: servers,
                              initialServerIndex: selected,
                              progressKey: 'channel-$channelId',
                              contentType: 'channel',
                              contentId: channelId,
                              channelQueue: [Map<String, dynamic>.from(channel)],
                              channelIndex: 0,
                            ),
                          ));
                        } catch (error) {
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('تعذر فتح القناة: $error')),
                            );
                          }
                        }
                      },
                      openImportPage: (url, title, onSourcesDetected) async {
                        await Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => ShamTVWebPage(
                              url: url,
                              title: title,
                              onSourcesDetected: onSourcesDetected,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                );
              },
            ),

          accountTile(icon: Icons.favorite_outline, title: appText('المفضلة', 'Favorites', 'Favoriler'), subtitle: appText('أفلامك ومسلسلاتك المحفوظة', 'Your saved movies and series', 'Kaydettiğiniz film ve diziler'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const FavoritesPage()))),
          accountTile(icon: Icons.history, title: appText('سجل المشاهدة', 'Watch History', 'İzleme Geçmişi'), subtitle: appText(appText('آخر ما شاهدته', 'What you watched recently', 'Son izledikleriniz'), 'What you watched recently', 'Son izledikleriniz'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const WatchHistoryPage()))),
          accountTile(icon: Icons.settings_outlined, title: appText('إعدادات التطبيق', 'App Settings', 'Uygulama Ayarları'), subtitle: appText('المشغل واللغة والشبكة والتخزين', 'Player, language, network and storage', 'Oynatıcı, dil, ağ ve depolama'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AppSettingsPage()))),
          accountTile(icon: Icons.person_add_alt_1, title: appText('دعوة صديق', 'Invite a Friend', 'Arkadaşını Davet Et'), subtitle: appText('مشاركة رابط ShamTV', 'Share the ShamTV link', 'ShamTV bağlantısını paylaş'),
            onTap: inviteFriend),
          accountTile(icon: Icons.policy_outlined, title: appText('حقوق التطبيق والخصوصية', 'Copyright & Privacy', 'Telif Hakkı ve Gizlilik'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PrivacyPage()))),

          const SizedBox(height: 15),

          SizedBox(
            height: 50,
            child: OutlinedButton.icon(
              onPressed: loading ? null : logout,
              style: OutlinedButton.styleFrom(
                foregroundColor: gold,
                side: BorderSide(color: gold),
              ),
              icon: loading
                  ? SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        color: gold,
                        strokeWidth: 2,
                      ),
                    )
                  : const Icon(Icons.logout),
              label: Text(appText('تسجيل الخروج', 'Sign out', 'Çıkış yap')),
            ),
          ),
        ],
      ],
    );
  }
}


class AppSettingsPage extends StatefulWidget {
  const AppSettingsPage({super.key});
  @override
  State<AppSettingsPage> createState() => _AppSettingsPageState();
}

class _AppSettingsPageState extends State<AppSettingsPage> {
  StreamSubscription<AuthState>? _settingsAuthSubscription;
  bool loading = true, wifiOnly = false, busy = false;
  Color get bg => AppTheme.sectionColor('settings', 'background');
  Color get gold => AppTheme.sectionColor('settings', 'primary');
  Color get panel => AppTheme.sectionColor('settings', 'panel');
  Color get settingsText => AppTheme.sectionColor('settings', 'text');
  Color get settingsSecondaryText => AppTheme.sectionColor('settings', 'secondaryText');
  Color get settingsButton => AppTheme.sectionColor('settings', 'button');
  Color get settingsBorder => AppTheme.sectionColor('settings', 'border');
  bool swipeSidebarEnabled = true;
  String language = 'ar';
  double sidebarWidth = 110;
  double sidebarButtonSize = 42;
  double sidebarButtonX = 2;
  double sidebarButtonY = 2;
  double packageFontSize = 11;
  double sectionFontSize = 12;
  double packageIconSize = 15;
  double packageItemHeight = 38;

  @override
  void initState() {
    super.initState();
    // الإعدادات ولوحة الإدارة فقط تعملان بالوضع الطولي.
    unawaited(SystemChrome.setPreferredOrientations(
      const [DeviceOrientation.portraitUp, DeviceOrientation.portraitDown],
    ));
    authRefreshNotifier.addListener(_refreshSettingsAuth);
    _settingsAuthSubscription = AuthService.client.auth.onAuthStateChange.listen((_) {
      _refreshSettingsAuth();
    });
    AppTheme.revision.addListener(_onThemeChanged);
    _load();
  }

  void _refreshSettingsAuth() {
    if (mounted) setState(() {});
  }

  void _onThemeChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    authRefreshNotifier.removeListener(_refreshSettingsAuth);
    _settingsAuthSubscription?.cancel();
    AppTheme.revision.removeListener(_onThemeChanged);
    unawaited(applyAppOrientationPolicy(true));
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      wifiOnly = prefs.getBool('shamtv_wifi_only') ?? false;
      language = prefs.getString('shamtv_language') ?? 'ar';
      sidebarWidth = (prefs.getDouble('shamtv_catalog_sidebar_width') ?? 110).clamp(90, 160).toDouble();
      sidebarButtonSize = (prefs.getDouble('shamtv_catalog_sidebar_button') ?? 42).clamp(34, 56).toDouble();
      sidebarButtonX = (prefs.getDouble('shamtv_catalog_button_x') ?? 2).clamp(0, 100).toDouble();
      sidebarButtonY = (prefs.getDouble('shamtv_catalog_button_y') ?? 2).clamp(0, 100).toDouble();
      packageFontSize = (prefs.getDouble('shamtv_catalog_package_font') ?? 11).clamp(9, 15).toDouble();
      sectionFontSize = (prefs.getDouble('shamtv_catalog_section_font') ?? 12).clamp(10, 16).toDouble();
      packageIconSize = (prefs.getDouble('shamtv_catalog_package_icon') ?? 15).clamp(12, 22).toDouble();
      packageItemHeight = (prefs.getDouble('shamtv_catalog_package_height') ?? 38).clamp(30, 60).toDouble();
      swipeSidebarEnabled = prefs.getBool('shamtv_swipe_packages_sidebar') ?? true;
      loading = false;
    });
  }

  Future<void> _setSwipeSidebar(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('shamtv_swipe_packages_sidebar', value);
    if (mounted) setState(() => swipeSidebarEnabled = value);
    appSettingsRefreshNotifier.value++;
  }

  Future<void> _saveSidebarSetting(String key, double value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(key, value);
    appSettingsRefreshNotifier.value++;
  }

  Future<void> _setWifiOnly(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('shamtv_wifi_only', value);
    if (mounted) setState(() => wifiOnly = value);
  }

  Future<void> _setLanguage(String? value) async {
    if (value == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('shamtv_language', value);
    appLocaleNotifier.value = Locale(value);
    if (mounted) setState(() => language = value);
    appSettingsRefreshNotifier.value++;
  }

  Future<void> _clearStorage() async {
    setState(() => busy = true);
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      final temp = await getTemporaryDirectory();
      if (await temp.exists()) {
        for (final entity in temp.listSync()) {
          try { await entity.delete(recursive: true); } catch (_) {}
        }
      }
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم مسح الملفات المؤقتة وذاكرة الصور')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر مسح التخزين: $e')));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _clearHistory() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: panel,
        title: Text('مسح سجل المشاهدة بالكامل؟', style: TextStyle(color: gold)),
        content: Text('سيتم حذف سجل المشاهدة من هذا الجهاز والحساب السحابي.', style: TextStyle(color: settingsSecondaryText)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('مسح السجل', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (confirm != true) return;
    await ShamTVLocalStore.clearHistory();
    try {
      await ShamTVCloudService.clearCollection(profileId: ShamTVLocalStore.activeProfileId, collection: 'history');
    } catch (_) {}
    localProfileRefreshNotifier.value++;
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم مسح سجل المشاهدة بالكامل')));
  }

  Future<void> _refreshChannels() async {
    setState(() => busy = true);
    try {
      await SupabaseService.getChannels();
      channelRefreshNotifier.value++;
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم تحديث قائمة القنوات')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر تحديث القنوات: $e')));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  int _compareVersions(String current, String latest) {
    List<int> parts(String value) => value.split('+').first
        .split('.').map((part) => int.tryParse(part.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0).toList();
    final a = parts(current), b = parts(latest);
    final length = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < length; i++) {
      final av = i < a.length ? a[i] : 0;
      final bv = i < b.length ? b[i] : 0;
      if (av != bv) return av.compareTo(bv);
    }
    return 0;
  }

  Future<void> _downloadAndInstallUpdate(String apkUrl) async {
    if (!mounted) return;
    setState(() => busy = true);
    HttpClient? client;
    final receivedBytes = ValueNotifier<int>(0);
    final totalBytes = ValueNotifier<int>(-1);
    var progressDialogOpen = false;
    try {
      final uri = Uri.tryParse(apkUrl);
      if (uri == null || !['https', 'http'].contains(uri.scheme)) {
        throw Exception('رابط ملف التحديث غير صالح');
      }
      final dialogFuture = showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => PopScope(
          canPop: false,
          child: AlertDialog(
            backgroundColor: panel,
            title: Text('جارٍ تنزيل تحديث ShamTV', style: TextStyle(color: gold)),
            content: ValueListenableBuilder<int>(
              valueListenable: receivedBytes,
              builder: (context, received, _) => ValueListenableBuilder<int>(
                valueListenable: totalBytes,
                builder: (context, total, _) {
                  final known = total > 0;
                  final fraction = known ? (received / total).clamp(0.0, 1.0) : null;
                  final receivedMb = (received / (1024 * 1024)).toStringAsFixed(1);
                  final totalMb = known ? ' / ${(total / (1024 * 1024)).toStringAsFixed(1)} MB' : '';
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      LinearProgressIndicator(value: fraction, color: gold, backgroundColor: Colors.white24),
                      const SizedBox(height: 12),
                      Text(
                        known ? '${(fraction! * 100).round()}%  •  $receivedMb$totalMb' : 'تم تنزيل $receivedMb MB',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: settingsText),
                      ),
                      const SizedBox(height: 6),
                      Text('يرجى إبقاء التطبيق مفتوحاً حتى اكتمال التنزيل.', textAlign: TextAlign.center,
                        style: TextStyle(color: settingsSecondaryText, fontSize: 12)),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
      progressDialogOpen = true;
      client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
      final request = await client.getUrl(uri);
      request.followRedirects = true;
      request.headers.set('apikey', SupabaseService.publishableKey);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${SupabaseService.publishableKey}');
      request.headers.set(HttpHeaders.userAgentHeader, 'ShamTV-Android-App');
      final response = await request.close();
      if (response.statusCode != 200) throw Exception('فشل تنزيل التحديث (${response.statusCode})');
      totalBytes.value = response.contentLength;
      final directory = await getTemporaryDirectory();
      final apkFile = File('${directory.path}/shamtv-update.apk');
      if (await apkFile.exists()) await apkFile.delete();
      final sink = apkFile.openWrite();
      try {
        await for (final chunk in response) {
          sink.add(chunk);
          receivedBytes.value += chunk.length;
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      final fileLength = await apkFile.length();
      final header = await apkFile.openRead(0, 2).fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
      if (fileLength < 1024 || header.length < 2 || header[0] != 0x50 || header[1] != 0x4B) {
        await apkFile.delete();
        throw Exception('الملف الذي تم تنزيله ليس ملف APK صالحاً');
      }
      if (progressDialogOpen && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        progressDialogOpen = false;
      }
      await dialogFuture;
      await OpenFilex.open(
        apkFile.path,
        type: 'application/vnd.android.package-archive',
      );
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('اكتمل تنزيل التحديث. أكمل التثبيت من نافذة أندرويد.')),
      );
    } catch (e) {
      if (progressDialogOpen && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        progressDialogOpen = false;
      }
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر تنزيل التحديث أو تثبيته: $e')),
      );
    } finally {
      client?.close(force: true);
      receivedBytes.dispose();
      totalBytes.dispose();
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _checkForUpdate() async {
    if (busy || !AuthService.isInitialized) return;
    if (!mounted) return;
    setState(() => busy = true);
    try {
      final row = await AuthService.client.from('app_settings')
          .select('setting_value').eq('setting_key', 'app_update_plus').maybeSingle();
      final value = row?['setting_value'];
      final releaseTag = value is Map ? value['release_tag']?.toString().trim() ?? '' : '';
      if (value is! Map || value['published'] != true || releaseTag.isEmpty) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لا يوجد تحديث منشور حالياً.')),
        );
        return;
      }

      final releaseResponse = await AuthService.client.functions.invoke(
        'github-release-proxy',
        body: {'action': 'published', 'app': 'plus'},
      );
      if (releaseResponse.status < 200 || releaseResponse.status >= 300 ||
          releaseResponse.data is! Map) {
        final data = releaseResponse.data;
        throw Exception(data is Map
            ? (data['error']?.toString() ?? 'تعذر جلب الإصدار المنشور')
            : 'تعذر جلب الإصدار المنشور (${releaseResponse.status})');
      }
      final release = Map<String, dynamic>.from(releaseResponse.data as Map);
      if (release['published'] != true || release['tag_name']?.toString() != releaseTag) {
        throw Exception('الإصدار المنشور لا يطابق إعدادات هذا التطبيق');
      }
      final apkUrl = release['download_url']?.toString() ?? '';
      final latest = release['version']?.toString() ?? '';
      final latestBuild = int.tryParse(release['buildNumber']?.toString() ?? '') ?? 0;
      if (apkUrl.isEmpty) throw Exception('رابط تنزيل APK غير متوفر');

      if (latestBuild < 1) throw Exception('صيغة رقم الإصدار على GitHub غير صحيحة');
      final packageInfo = await PackageInfo.fromPlatform();
      final currentBuild = int.tryParse(packageInfo.buildNumber) ?? 0;
      final isNewer = latestBuild > currentBuild &&
          _compareVersions(packageInfo.version, latest) <= 0;
      if (!isNewer) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('أنت تستخدم أحدث إصدار (${packageInfo.version} / ${packageInfo.buildNumber}).')),
        );
        return;
      }
      if (!mounted) return;
      final forceUpdate = value['force_update'] == true;
      var installAfterDialog = false;
      await showDialog<void>(
        context: context,
        barrierDismissible: !forceUpdate,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: panel,
          title: Text('يتوفر تحديث جديد', style: TextStyle(color: gold)),
          content: SingleChildScrollView(child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('الإصدار الحالي: ${packageInfo.version}', style: TextStyle(color: settingsSecondaryText)),
              Text('الإصدار الجديد: $latest', style: TextStyle(color: settingsText, fontWeight: FontWeight.bold)),
              if ((value['release_notes']?.toString() ?? '').trim().isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('ما الجديد؟', style: TextStyle(color: gold, fontWeight: FontWeight.bold)),
                const SizedBox(height: 5),
                Text(value['release_notes'].toString(), style: TextStyle(color: settingsSecondaryText)),
              ],
            ],
          )),
          actions: [
            if (!forceUpdate) TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('لاحقاً')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: settingsButton, foregroundColor: settingsText),
              onPressed: () {
                installAfterDialog = true;
                Navigator.pop(dialogContext);
              },
              child: Text(forceUpdate ? 'تحديث إلزامي - تنزيل وتثبيت' : 'تنزيل وتثبيت'),
            ),
          ],
        ),
      );
      if (installAfterDialog) await _downloadAndInstallUpdate(apkUrl);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر التحقق من التحديث: $e')),
      );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget _sidebarSlider({
    required String title,
    required double value,
    required double min,
    required double max,
    required String unit,
    required ValueChanged<double> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(child: Text(title, style: TextStyle(color: settingsSecondaryText, fontSize: 12))),
            Text('${value.round()}$unit', style: TextStyle(color: gold, fontWeight: FontWeight.bold)),
          ]),
          Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            divisions: (max - min).round(),
            activeColor: gold,
            inactiveColor: Colors.white24,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  Widget _tile(IconData icon, String title, String subtitle, VoidCallback onTap) => Card(
    color: panel,
    child: ListTile(
      leading: Icon(icon, color: gold),
      title: Text(title, style: TextStyle(color: settingsText, fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle, style: TextStyle(color: settingsSecondaryText, fontSize: 12)),
      trailing: Icon(Icons.chevron_left, color: gold),
      onTap: busy ? null : onTap,
    ),
  );

  @override
  Widget build(BuildContext context) {
    if (loading) return Scaffold(backgroundColor: bg, body: Center(child: CircularProgressIndicator(color: gold)));
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          backgroundColor: bg,
          foregroundColor: gold,
          title: Text(appText('إعدادات التطبيق', 'App Settings', 'Uygulama Ayarları'), style: TextStyle(color: settingsText)),
        ),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          if (AuthService.isAdmin)
            _tile(
              Icons.admin_panel_settings_outlined,
              appText('إعدادات إدارة شام تي في', 'SHAM TV Administration', 'SHAM TV Yönetim Ayarları'),
              appText('إدارة المحتوى والباقات والاستيراد والمستخدمين وإعدادات الإدارة', 'Manage content, packages, imports, users and administration settings', 'İçerik, paketler, içe aktarma, kullanıcılar ve yönetim ayarları'),
              () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AdminPage())),
            ),
          _tile(
            Icons.account_circle_outlined,
            appText('الحساب وتسجيل الدخول', 'Account & Sign in', 'Hesap ve Giriş'),
            AuthService.isLoggedIn
                ? appText('إدارة الحساب وصلاحيات المدير', 'Manage account and admin access', 'Hesabı ve yönetici erişimini yönet')
                : appText('التسجيل اختياري؛ يمكنك المشاهدة كضيف', 'Sign-in is optional; watch as a guest', 'Giriş isteğe bağlıdır; misafir olarak izleyin'),
            () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AccountPage())),
          ),
          Card(
            color: panel,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(children: [
                Icon(Icons.language, color: gold),
                const SizedBox(width: 12),
                Expanded(child: Text(appText('لغة التطبيق', 'App Language', 'Uygulama Dili'), style: TextStyle(color: settingsText, fontWeight: FontWeight.w600))),
                DropdownButton<String>(
                  value: language, dropdownColor: panel, underline: const SizedBox.shrink(),
                  style: TextStyle(color: settingsText),
                  items: const [
                    DropdownMenuItem(value: 'ar', child: Text('العربية')),
                    DropdownMenuItem(value: 'en', child: Text('English')),
                    DropdownMenuItem(value: 'tr', child: Text('Türkçe')),
                  ],
                  onChanged: _setLanguage,
                ),
              ]),
            ),
          ),
          Card(
            color: panel,
            child: SwitchListTile(
              value: swipeSidebarEnabled,
              activeColor: gold,
              secondary: Icon(Icons.swipe, color: gold),
              title: Text(appText('فتح وإغلاق قائمة الباقات بالسحب', 'Swipe to open/close package menu', 'Paket menüsünü kaydırarak aç/kapat'), style: TextStyle(color: settingsText)),
              subtitle: Text(appText('اسحب يميناً أو يساراً لإظهار القائمة الجانبية أو إخفائها في الأفلام والمسلسلات والبث المباشر', 'Swipe horizontally to show or hide the package sidebar in Movies, Series and Live TV', 'Film, Dizi ve Canlı TV sayfalarında paket kenar çubuğunu yatay kaydırarak açıp kapatın'), style: TextStyle(color: settingsSecondaryText, fontSize: 12)),
              onChanged: _setSwipeSidebar,
            ),
          ),
          Card(
            color: panel,
            child: SwitchListTile(
              value: wifiOnly, activeColor: gold, secondary: Icon(Icons.wifi, color: gold),
              title: Text(appText('التشغيل عبر Wi-Fi فقط', 'Wi-Fi Only Playback', 'Yalnızca Wi-Fi ile oynat'), style: TextStyle(color: settingsText)),
              subtitle: Text(appText('منع تشغيل الفيديو باستخدام بيانات الهاتف', 'Prevent video playback over mobile data', 'Mobil veriyle video oynatımını engelle'), style: TextStyle(color: settingsSecondaryText, fontSize: 12)),
              onChanged: _setWifiOnly,
            ),
          ),
          _tile(Icons.cleaning_services_outlined, appText('مسح التخزين المؤقت', 'Clear Cache', 'Önbelleği Temizle'), appText('مسح الملفات المؤقتة وذاكرة الصور فقط', 'Clear temporary files and image cache only', 'Yalnızca geçici dosyaları ve görsel önbelleğini temizle'), _clearStorage),
          _tile(Icons.history, appText('مسح السجل بالكامل', 'Clear Watch History', 'İzleme Geçmişini Temizle'), appText('حذف سجل المشاهدة من الجهاز والحساب', 'Delete watch history from this device and account', 'İzleme geçmişini cihazdan ve hesaptan sil'), _clearHistory),
          _tile(Icons.refresh, appText('تحديث قائمة القنوات', 'Refresh Channel List', 'Kanal Listesini Yenile'), appText('جلب أحدث القنوات المنشورة', 'Fetch the latest published channels', 'En yeni yayınlanan kanalları getir'), _refreshChannels),
          _tile(Icons.system_update_alt, appText('البحث عن تحديث للتطبيق', 'Check for App Updates', 'Uygulama Güncellemelerini Kontrol Et'), appText('التحقق من وجود إصدار جديد', 'Check whether a new version is available', 'Yeni sürüm olup olmadığını kontrol et'), _checkForUpdate),
          if (busy) Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator(color: gold))),
        ]),
      ),
    );
  }
}


class PrivacyPage extends StatelessWidget {
  const PrivacyPage({super.key});
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      backgroundColor: bg,
      appBar: AppBar(backgroundColor: bg, title: Text(appText('حقوق التطبيق والخصوصية', 'Copyright & Privacy', 'Telif Hakkı ve Gizlilik'))),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        Text('SHAM TV', style: TextStyle(color: gold, fontSize: 25, fontWeight: FontWeight.bold)),
        SizedBox(height: 14),
        Text(appText('حقوق النشر', 'Copyright', 'Telif Hakkı'), style: TextStyle(color: gold, fontSize: 18, fontWeight: FontWeight.bold)),
        SizedBox(height: 8),
        Text(appText('حقوق تصميم تطبيق ShamTV واسمه وواجهته محفوظة لأصحاب التطبيق. المحتوى وروابط البث تخضع لحقوق أصحابها ومصادرها.', 'The SHAM TV name, design and interface are protected by their owners. Displayed content and streaming links remain subject to their respective rights holders.', 'ShamTV adı, tasarımı ve arayüzü sahiplerine aittir. Gösterilen içerikler ve yayın bağlantıları ilgili hak sahiplerinin koşullarına tabidir.'), style: TextStyle(color: Colors.white70, height: 1.7)),
        SizedBox(height: 20),
        Text(appText('الخصوصية', 'Privacy', 'Gizlilik'), style: TextStyle(color: gold, fontSize: 18, fontWeight: FontWeight.bold)),
        SizedBox(height: 8),
        Text(appText('يستخدم التطبيق بيانات أساسية لتشغيل الحسابات وحفظ المفضلة وسجل المشاهدة وتحسين الخدمة.', 'The app uses basic data to operate accounts, save favorites and watch history, and improve the service.', 'Uygulama; hesapları çalıştırmak, favorileri ve izleme geçmişini kaydetmek ve hizmeti geliştirmek için temel verileri kullanır.'), style: TextStyle(color: Colors.white70, height: 1.7)),
      ]),
    ),
  );
}

class ShamTVNotificationsPage extends StatefulWidget {
  const ShamTVNotificationsPage({super.key});
  @override
  State<ShamTVNotificationsPage> createState() => _ShamTVNotificationsPageState();
}
class _ShamTVNotificationsPageState extends State<ShamTVNotificationsPage> {
  late Future<List<Map<String, dynamic>>> notifications;
  @override
  void initState() { super.initState(); notifications = ShamTVCloudService.getNotifications(); }
  void reload() { setState(() => notifications = ShamTVCloudService.getNotifications()); }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      backgroundColor: bg,
      appBar: AppBar(backgroundColor: bg, title: Text(appText('إشعارات ShamTV', 'ShamTV Notifications', 'ShamTV Bildirimleri')),
        actions: [IconButton(onPressed: reload, icon: Icon(Icons.refresh, color: gold))]),
      body: FutureBuilder<List<Map<String, dynamic>>>(
        future: notifications,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) return Center(child: CircularProgressIndicator(color: gold));
          if (snapshot.hasError) return Center(child: Text(appText('تعذر تحميل الإشعارات. سجّل الدخول وحاول مجدداً.', 'Could not load notifications. Sign in and try again.', 'Bildirimler yüklenemedi. Giriş yapıp tekrar deneyin.'), style: TextStyle(color: Colors.white70)));
          final items = snapshot.data ?? [];
          if (items.isEmpty) return Center(child: Text(appText('لا توجد إشعارات جديدة حالياً', 'No new notifications', 'Yeni bildirim yok'), style: TextStyle(color: Colors.white70)));
          return ListView.builder(
            padding: const EdgeInsets.all(12), itemCount: items.length,
            itemBuilder: (context, index) {
              final item = items[index];
              final read = item['is_read'] == true;
              return Card(color: panel, child: ListTile(
                leading: Icon(item['content_type'] == 'episode' ? Icons.video_library : Icons.notifications_active, color: gold),
                title: Text(valueOf(item['title'], appText('محتوى جديد', 'New Content', 'Yeni İçerik')), style: TextStyle(color: Colors.white, fontWeight: read ? FontWeight.normal : FontWeight.bold)),
                subtitle: Text(valueOf(item['body']), style: TextStyle(color: Colors.white70)),
                trailing: PopupMenuButton<String>(
                  icon: Icon(Icons.more_vert, color: Colors.white70),
                  onSelected: (value) async {
                    if (value == 'read') await ShamTVCloudService.markNotificationRead(item['id'].toString());
                    if (value == 'delete') await ShamTVCloudService.deleteNotification(item['id'].toString());
                    if (mounted) reload();
                  },
                  itemBuilder: (_) => [
                    if (!read) PopupMenuItem(value: 'read', child: Text(appText('تحديد كمقروء', 'Mark as Read', 'Okundu Olarak İşaretle'))),
                    PopupMenuItem(value: 'delete', child: Text(appText('حذف', 'Delete', 'Sil'))),
                  ],
                ),
                onTap: () async {
                  if (!read) await ShamTVCloudService.markNotificationRead(item['id'].toString());
                  if (mounted) reload();
                },
              ));
            },
          );
        },
      ),
    ),
  );
}

class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key});
  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}
class _FavoritesPageState extends State<FavoritesPage> {
  late Future<List<Map<String, dynamic>>> favorites;
  @override
  void initState() { super.initState(); favorites = ShamTVLocalStore.getFavorites(); localProfileRefreshNotifier.addListener(reload); }
  void reload() { if (mounted) setState(() => favorites = ShamTVLocalStore.getFavorites()); }
  @override
  void dispose() { localProfileRefreshNotifier.removeListener(reload); super.dispose(); }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      backgroundColor: bg, appBar: AppBar(backgroundColor: bg, title: Text(appText('المفضلة', 'Favorites', 'Favoriler'))),
      body: FutureBuilder<List<Map<String, dynamic>>>(future: favorites, builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) return Center(child: CircularProgressIndicator(color: gold));
        final items = snapshot.data ?? [];
        if (items.isEmpty) return Center(child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(Icons.favorite_border, color: gold, size: 64), const SizedBox(height: 12),
          Text(appText('قائمتك فارغة حالياً', 'Your list is empty', 'Listeniz şu anda boş'), style: TextStyle(color: Colors.white70)),
          const SizedBox(height: 5), Text(appText('أضف الأفلام والمسلسلات من صفحة التفاصيل', 'Add movies and series from their details pages', 'Film ve dizileri detay sayfalarından ekleyin'), style: TextStyle(color: Colors.white70)),
        ]));
        return ListView.builder(padding: const EdgeInsets.all(12), itemCount: items.length, itemBuilder: (context, index) {
          final record = items[index];
          final item = Map<String, dynamic>.from(record['item'] is Map ? record['item'] as Map : <String, dynamic>{});
          final poster = valueOf(record['poster_url']);
          return Card(color: panel, child: ListTile(
            leading: SizedBox(width: 48, height: 64, child: poster.isEmpty ? Icon(Icons.movie, color: gold) :
              ClipRRect(borderRadius: BorderRadius.circular(6), child: Image.network(poster, fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Icon(Icons.movie, color: gold)))),
            title: Text(valueOf(record['title'], appText('محتوى', 'Content', 'İçerik')), style: TextStyle(color: Colors.white)),
            subtitle: Text(record['isSeries'] == true ? appText('مسلسل', 'Series', 'Dizi') : record['isChannel'] == true ? appText('قناة', 'Channel', 'Kanal') : appText('فيلم', 'Movie', 'Film'),
              style: TextStyle(color: gold)),
            trailing: IconButton(icon: Icon(Icons.favorite, color: gold), tooltip: 'إزالة من المفضلة',
              onPressed: () async => ShamTVLocalStore.removeFavorite(record['contentType'].toString(), record['contentId'].toString())),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DetailsPage(
              item: item, isSeries: record['isSeries'] == true, isChannel: record['isChannel'] == true))),
          ));
        });
      }),
    ),
  );
}

class WatchHistoryPage extends StatefulWidget {
  const WatchHistoryPage({super.key});
  @override
  State<WatchHistoryPage> createState() => _WatchHistoryPageState();
}
class _WatchHistoryPageState extends State<WatchHistoryPage> {
  late Future<List<Map<String, dynamic>>> history;
  @override
  void initState() { super.initState(); history = ShamTVLocalStore.getHistory(); localProfileRefreshNotifier.addListener(reload); }
  void reload() { if (mounted) setState(() => history = ShamTVLocalStore.getHistory()); }
  @override
  void dispose() { localProfileRefreshNotifier.removeListener(reload); super.dispose(); }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      backgroundColor: bg,
      appBar: AppBar(backgroundColor: bg, title: Text(appText('سجل المشاهدة', 'Watch History', 'İzleme Geçmişi')),
        actions: [IconButton(tooltip: 'مسح السجل', icon: Icon(Icons.delete_sweep_outlined, color: gold),
          onPressed: () async => ShamTVLocalStore.clearHistory())]),
      body: FutureBuilder<List<Map<String, dynamic>>>(future: history, builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) return Center(child: CircularProgressIndicator(color: gold));
        final items = snapshot.data ?? [];
        if (items.isEmpty) return Center(child: Text(appText('لا يوجد سجل مشاهدة بعد', 'No watch history yet', 'Henüz izleme geçmişi yok'), style: TextStyle(color: Colors.white70)));
        return ListView.builder(padding: const EdgeInsets.all(12), itemCount: items.length, itemBuilder: (context, index) {
          final record = items[index]; final poster = valueOf(record['poster_url']);
          return Card(color: panel, child: ListTile(
            leading: SizedBox(width: 48, height: 64, child: poster.isEmpty ? Icon(Icons.play_circle, color: gold) :
              ClipRRect(borderRadius: BorderRadius.circular(6), child: Image.network(poster, fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Icon(Icons.play_circle, color: gold)))),
            title: Text(valueOf(record['title'], appText('محتوى', 'Content', 'İçerik')), style: TextStyle(color: Colors.white)),
            subtitle: Text('${appText('آخر مشاهدة:', 'Last watched:', 'Son izleme:')} ${formatWatchPosition(record['position'])}', style: TextStyle(color: Colors.white70)),
            trailing: IconButton(icon: Icon(Icons.close, color: Colors.white70),
              onPressed: () async => ShamTVLocalStore.removeHistory(record['contentType'].toString(), record['contentId'].toString())),
            onTap: () => openWatchRecord(context, record),
          ));
        });
      }),
    ),
  );
}

class DetailsPage extends StatefulWidget {
  final Map<String, dynamic> item;
  final bool isSeries;
  final bool isChannel;

  const DetailsPage({
    super.key,
    required this.item,
    this.isSeries = false,
    this.isChannel = false,
  });

  @override
  State<DetailsPage> createState() => _DetailsPageState();
}

class _DetailsPageState extends State<DetailsPage> {
  bool isFavorite = false;
  bool seasonsLoading = false;
  double myRating = 0;
  String myReaction = 'none';
  Map<String, dynamic> ratingSummary = {'average': 0.0, 'count': 0, 'likes': 0, 'dislikes': 0};
  List<Map<String, dynamic>> seasons = [];
  String? seasonsError;
  String? selectedSeasonId;
  final Map<String, List<Map<String, dynamic>>> _episodesBySeason = {};
  final Set<String> _loadingEpisodeSeasons = {};
  final Map<String, String> _episodeSeasonErrors = {};

  @override
  void initState() {
    super.initState();
    _loadFavoriteState();
    if (widget.isSeries) _loadSeasons();
  }

  Future<void> _loadFavoriteState() async {
    final type = widget.isChannel ? 'channel' : widget.isSeries ? 'series' : 'movie';
    final id = widget.item['id']?.toString() ?? '';
    final saved = id.isNotEmpty && await ShamTVLocalStore.isFavorite(type, id);
    if (mounted) setState(() => isFavorite = saved);
  }

  Future<void> _toggleFavorite() async {
    final type = widget.isChannel ? 'channel' : widget.isSeries ? 'series' : 'movie';
    final id = widget.item['id']?.toString() ?? '';
    if (id.isEmpty) return;
    final saved = await ShamTVLocalStore.toggleFavorite({
      'contentType': type, 'contentId': id,
      'title': valueOf(widget.item['title'] ?? widget.item['name'], appText('محتوى', 'Content', 'İçerik')),
      'poster_url': valueOf(widget.item['poster_url'] ?? widget.item['logo_url']),
      'item': Map<String, dynamic>.from(widget.item),
      'isSeries': widget.isSeries, 'isChannel': widget.isChannel,
    });
    if (mounted) {
      setState(() => isFavorite = saved);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(saved ? appText('تمت الإضافة إلى المفضلة', 'Added to favorites', 'Favorilere eklendi') : appText('تمت الإزالة من المفضلة', 'Removed from favorites', 'Favorilerden kaldırıldı'))));
    }
  }

  Future<void> _loadEngagement() async {
    final type = widget.isChannel ? 'channel' : widget.isSeries ? 'series' : 'movie';
    final id = widget.item['id']?.toString() ?? '';
    if (id.isEmpty) return;
    try {
      final summary = await ShamTVCloudService.getRatingSummary(contentType: type, contentId: id);
      final mine = await ShamTVCloudService.getMyRating(contentType: type, contentId: id);
      if (!mounted) return;
      setState(() {
        ratingSummary = summary;
        myRating = (mine?['rating'] as num?)?.toDouble() ?? 0;
        myReaction = mine?['reaction']?.toString() ?? 'none';
      });
    } catch (_) {}
  }

  Future<void> _saveEngagement({double? rating, String? reaction}) async {
    if (!AuthService.isLoggedIn) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('سجّل الدخول أولاً لتقييم المحتوى')));
      return;
    }
    final type = widget.isChannel ? 'channel' : widget.isSeries ? 'series' : 'movie';
    final id = widget.item['id']?.toString() ?? '';
    try {
      await ShamTVCloudService.saveRating(
        contentType: type,
        contentId: id,
        rating: (rating ?? (myRating == 0 ? 5 : myRating)).round(),
        reaction: reaction ?? myReaction,
      );
      await _loadEngagement();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ تقييمك')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
    }
  }

  Widget _engagementPanel() {
    final average = (ratingSummary['average'] as num?)?.toDouble() ?? 0;
    final count = ratingSummary['count'] ?? 0;
    return Card(
      color: panel,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(appText('تقييمك للمحتوى', 'Your Rating', 'Puanınız'), style: TextStyle(color: gold, fontSize: 17, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Row(children: [
            for (int i = 1; i <= 5; i++)
              IconButton(
                visualDensity: VisualDensity.compact,
                onPressed: () => _saveEngagement(rating: i.toDouble()),
                icon: Icon(i <= myRating ? Icons.star : Icons.star_border, color: gold),
              ),
            const Spacer(),
            Text(average == 0 ? appText('لا يوجد تقييم', 'No rating yet', 'Henüz puan yok') : average.toStringAsFixed(1), style: TextStyle(color: Colors.white)),
            Icon(Icons.star, color: gold, size: 17),
            Text(' ($count)', style: TextStyle(color: Colors.white70, fontSize: 12)),
          ]),
          Row(children: [
            TextButton.icon(onPressed: () => _saveEngagement(reaction: 'like'),
              icon: Icon(Icons.thumb_up, color: myReaction == 'like' ? gold : Colors.white70), label: Text(appText('إعجاب', 'Like', 'Beğen'))),
            TextButton.icon(onPressed: () => _saveEngagement(reaction: 'dislike'),
              icon: Icon(Icons.thumb_down, color: myReaction == 'dislike' ? gold : Colors.white70), label: Text(appText('لا يعجبني', 'Dislike', 'Beğenmedim'))),
          ]),
        ]),
      ),
    );
  }

  Future<void> _loadSeasons() async {
    setState(() { seasonsLoading = true; seasonsError = null; });
    try {
      final loaded = <Map<String, dynamic>>[];
      if (widget.item['_isSimilarGroup'] == true &&
          widget.item['_similarGroupType']?.toString() == 'series') {
        final members = (widget.item['_similarGroupMembers'] as List? ?? const [])
            .whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
          ..sort((a, b) => ((a['_groupOrder'] as num?)?.toInt() ?? 0)
              .compareTo((b['_groupOrder'] as num?)?.toInt() ?? 0));
        // Preserve each source season independently. Grouping by season_number
        // merged every season-1 row and mixed the episodes/servers from distinct records.
        for (final member in members) {
          final seriesId = member['id']?.toString() ?? '';
          if (seriesId.isEmpty) continue;
          final rows = await SupabaseService.getSeasons(seriesId);
          final memberOrder = (member['_groupOrder'] as num?)?.toInt() ?? loaded.length + 1;
          final memberLabel = valueOf(member['_groupLabel'], 'الموسم $memberOrder');
          for (final row in rows) {
            final sourceSeasonId = valueOf(row['id']);
            if (sourceSeasonId.isEmpty) continue;
            final number = int.tryParse(row['season_number']?.toString() ?? '');
            final rowName = valueOf(row['name'], number == null ? 'الموسم' : 'الموسم $number');
            final label = rows.length == 1 ? memberLabel : '$memberLabel • $rowName';
            loaded.add({
              'id': 'merged-$seriesId-$sourceSeasonId',
              'season_number': memberOrder,
              'name': label,
              '_groupOrder': memberOrder,
              '_sourceSeasonRows': [{
                'season': Map<String, dynamic>.from(row),
                'series': member,
              }],
            });
          }
        }
        loaded.sort((a, b) {
          final ao = (a['_groupOrder'] as num?)?.toInt() ?? 999999;
          final bo = (b['_groupOrder'] as num?)?.toInt() ?? 999999;
          if (ao != bo) return ao.compareTo(bo);
          final an = int.tryParse(a['season_number']?.toString() ?? '') ?? 999999;
          final bn = int.tryParse(b['season_number']?.toString() ?? '') ?? 999999;
          if (an != bn) return an.compareTo(bn);
          return valueOf(a['id']).compareTo(valueOf(b['id']));
        });
      } else {
        final id = widget.item['id']?.toString();
        if (id == null || id.isEmpty) return;
        loaded.addAll(await SupabaseService.getSeasons(id));
        loaded.sort((a, b) =>
            (int.tryParse(a['season_number']?.toString() ?? '') ?? 999999)
                .compareTo(int.tryParse(b['season_number']?.toString() ?? '') ?? 999999));
      }
      if (!mounted) return;
      setState(() {
        seasons = loaded;
        selectedSeasonId = loaded.isNotEmpty ? loaded.first['id']?.toString() : null;
      });
      if (loaded.isNotEmpty) await _loadEpisodesForSeason(loaded.first);
    } catch (e) {
      if (!mounted) return;
      setState(() => seasonsError = e.toString());
    } finally {
      if (mounted) setState(() => seasonsLoading = false);
    }
  }


  Future<void> _loadEpisodesForSeason(Map<String, dynamic> season) async {
    final id = season['id']?.toString() ?? '';
    if (id.isEmpty) return;
    setState(() => selectedSeasonId = id);
    if (_episodesBySeason.containsKey(id) || _loadingEpisodeSeasons.contains(id)) return;
    setState(() {
      _loadingEpisodeSeasons.add(id);
      _episodeSeasonErrors.remove(id);
    });
    try {
      final sources = (season['_sourceSeasonRows'] as List? ?? const [])
          .whereType<Map>().map((source) => Map<String, dynamic>.from(source)).toList();
      final rows = <Map<String, dynamic>>[];
      if (sources.isNotEmpty) {
        for (final source in sources) {
          final sourceSeason = Map<String, dynamic>.from(source['season'] as Map);
          final sourceSeries = Map<String, dynamic>.from(source['series'] as Map);
          final sourceId = sourceSeason['id']?.toString() ?? '';
          if (sourceId.isEmpty) continue;
          final episodes = await SupabaseService.getEpisodes(sourceId);
          for (final episode in episodes) {
            rows.add({
              ...episode,
              '_sourceSeries': sourceSeries,
              '_sourceSeasonId': sourceId,
            });
          }
        }
        rows.sort((a, b) {
          final an = int.tryParse(a['episode_number']?.toString() ?? '') ?? 999999;
          final bn = int.tryParse(b['episode_number']?.toString() ?? '') ?? 999999;
          if (an != bn) return an.compareTo(bn);
          return valueOf(a['created_at']).compareTo(valueOf(b['created_at']));
        });
      } else {
        rows.addAll(await SupabaseService.getEpisodes(id));
      }
      if (!mounted) return;
      setState(() => _episodesBySeason[id] = rows);
    } catch (e) {
      if (!mounted) return;
      setState(() => _episodeSeasonErrors[id] = e.toString());
    } finally {
      if (mounted) setState(() => _loadingEpisodeSeasons.remove(id));
    }
  }


  Future<void> _playSeasonEpisode(Map<String, dynamic> episode, List<Map<String, dynamic>> episodes,
      int index, Map<String, dynamic> season) async {
    final source = episode['_sourceSeries'] is Map
        ? Map<String, dynamic>.from(episode['_sourceSeries'] as Map)
        : season['_sourceSeries'] is Map
            ? Map<String, dynamic>.from(season['_sourceSeries'] as Map)
            : widget.item;
    final posterUrl = valueOf(source['poster_url'], valueOf(widget.item['poster_url']));
    final record = Map<String, dynamic>.from(episode);
    if (valueOf(record['poster_url']).isEmpty) record['poster_url'] = posterUrl;
    final episodeTitle = valueOf(record['title'], 'الحلقة ${record['episode_number'] ?? index + 1}');
    await saveWatchRecord(contentType: 'episode', item: record, title: episodeTitle, fallbackPoster: posterUrl);
    await _chooseAndPlay(contentType: 'episode', contentId: episode['id'].toString(), title: episodeTitle,
      legacyUrl: episode['stream_url']?.toString(), episodeQueue: episodes, episodeIndex: index);
  }

  Future<void> _chooseAndPlay({
    required String contentType,
    required String contentId,
    required String title,
    String? legacyUrl,
    List<Map<String, dynamic>> episodeQueue = const [],
    int episodeIndex = -1,
  }) async {
    if (contentType != 'episode') {
      await saveWatchRecord(contentType: contentType, item: widget.item, title: title,
        isSeries: widget.isSeries, isChannel: widget.isChannel);
    }
    // Load the current row, ask the resolver for a different healthy source,
    // then reload. The old row is deleted only after replacement verification.
    List<Map<String, dynamic>> servers = [];
    try {
      servers = await SupabaseService.getPlaybackServers(
        contentType: contentType,
        contentId: contentId,
      );
      if (contentType == 'movie' || contentType == 'episode') {
        // Refresh in the background; the player receives the complete cached
        // server list immediately and performs fresh resolution only on failure.
        unawaited(refreshManagedPlaybackSource(
          contentType: contentType,
          contentId: contentId,
          failedServerId: servers.isNotEmpty ? valueOf(servers.first['id']).trim() : '',
          rotateOnly: true,
        ).then<void>((_) {}));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر تحميل سيرفرات التشغيل: $e')),
      );
      return;
    }
    if (!mounted) return;
    final serverPrefs = await SharedPreferences.getInstance();
    final preferredServer = serverPrefs.getString('shamtv_preferred_server_$contentType-$contentId');
    if (preferredServer != null && preferredServer.isNotEmpty) {
      servers.sort((a, b) {
        final aKey = valueOf(a['id'] ?? a['server_name']);
        final bKey = valueOf(b['id'] ?? b['server_name']);
        return (aKey == preferredServer ? 0 : 1).compareTo(bKey == preferredServer ? 0 : 1);
      });
    }

    // Pass the complete saved server list to the player so the user can
    // choose any source and automatic failover can try every alternative.
    servers = servers.map((server) => Map<String, dynamic>.from(server)).toList();

    if (servers.isEmpty) {
      final fallback = legacyUrl?.trim() ?? '';
      if (fallback.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لا توجد روابط تشغيل لهذا المحتوى')),
        );
        return;
      }
      await _startPlayback(fallback, title,
        progressKey: '$contentType-$contentId',
        contentType: contentType, contentId: contentId,
        episodeQueue: episodeQueue, episodeIndex: episodeIndex);
      return;
    }

    const selectedPlayer = 'internal';
    if (selectedPlayer == 'internal') {
      await _startPlayback(
        servers.first['stream_url'].toString(),
        title,
        servers: servers,
        progressKey: '$contentType-$contentId',
        contentType: contentType, contentId: contentId,
        episodeQueue: episodeQueue, episodeIndex: episodeIndex,
      );
      return;
    }

    if (servers.length == 1) {
      await _startPlayback(servers.first['stream_url'].toString(), title,
        progressKey: '$contentType-$contentId',
        contentType: contentType, contentId: contentId,
        episodeQueue: episodeQueue, episodeIndex: episodeIndex);
      return;
    }

    final selected = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sheetContext) {
        final size = MediaQuery.sizeOf(sheetContext);
        return Directionality(
          textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
          child: SafeArea(
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 220, maxHeight: size.height * 0.30),
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xF2171717),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.all(12),
                    children: [
                      Text(appText('اختر سيرفر التشغيل', 'Choose a Server', 'Sunucu Seçin'), textAlign: TextAlign.center,
                        style: TextStyle(color: gold, fontSize: 14, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 6),
                      ...servers.map((server) => ListTile(
                        dense: true,
                        visualDensity: const VisualDensity(vertical: -2),
                        contentPadding: EdgeInsets.zero,
                        title: Text('${valueOf(server['server_name'], 'سيرفر')}${valueOf(server['id'] ?? server['server_name']) == preferredServer ? ' • المفضل' : ''}',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white, fontSize: 12)),
                        onTap: () => Navigator.pop(sheetContext, server),
                      )),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    if (selected == null || !mounted) return;
    final selectedIndex = servers.indexOf(selected);
    await _startPlayback(
      selected['stream_url'].toString(),
      title,
      servers: servers,
      initialServerIndex: selectedIndex < 0 ? 0 : selectedIndex,
      progressKey: '$contentType-$contentId',
      contentType: contentType, contentId: contentId,
      episodeQueue: episodeQueue, episodeIndex: episodeIndex,
    );
  }

  Map<String, String> _playbackProbeHeaders(
    List<Map<String, dynamic>> servers, [int serverIndex = 0]) {
    if (servers.isEmpty || serverIndex < 0 || serverIndex >= servers.length) {
      return const <String, String>{};
    }
    final server = servers[serverIndex];
    final result = <String, String>{};
    final rawHeaders = server['request_headers'];
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        final key = entry.key.toString().trim();
        final value = entry.value?.toString() ?? '';
        if (key.isNotEmpty && value.isNotEmpty) result[key] = value;
      }
    }
    for (final field in ['user_agent', 'referer', 'origin', 'cookie']) {
      final value = valueOf(server[field]).trim();
      if (value.isEmpty) continue;
      final name = field == 'user_agent' ? 'User-Agent' :
          field[0].toUpperCase() + field.substring(1);
      result[name] = value;
    }
    return result;
  }

  bool _isDirectMediaUrl(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !uri.hasScheme) return false;

    const scheme = <String>{
      'rtsp', 'rtmp', 'udp', 'rtp', 'tcp',
    };
    if (scheme.contains(uri.scheme.toLowerCase())) return true;

    const mediaExtensions = <String>{
      '.mp4', '.m4v', '.mkv', '.mov', '.webm', '.avi', '.wmv', '.flv',
      '.mpg', '.mpeg', '.mpe', '.m1v', '.m2v', '.3gp', '.3g2', '.ts',
      '.m2ts', '.mts', '.vob', '.ogv', '.asf', '.rm', '.rmvb', '.f4v',
      '.divx', '.mxf', '.nut', '.y4m', '.mp4v', '.m3u', '.m3u8', '.mpd',
      '.m4s', '.mp3', '.aac', '.m4a', '.ogg', '.oga', '.opus', '.wav',
      '.flac', '.ac3', '.eac3',
    };
    final path = uri.path.toLowerCase();
    return mediaExtensions.any((extension) => path.endsWith(extension));
  }

  Future<void> _startPlayback(
    String url,
    String title, {
    List<Map<String, dynamic>> servers = const [],
    int initialServerIndex = 0,
    String progressKey = '',
    String contentType = '',
    String contentId = '',
    List<Map<String, dynamic>> episodeQueue = const [],
    int episodeIndex = -1,
  }) async {
    url = ShamTVVideoProviders.normalize(url);
    final prefsForNetwork = await SharedPreferences.getInstance();
    if (prefsForNetwork.getBool('shamtv_wifi_only') == true) {
      final connections = await Connectivity().checkConnectivity();
      if (!connections.contains(ConnectivityResult.wifi)) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('التشغيل مسموح عبر Wi-Fi فقط. غيّر إعداد الشبكة للمتابعة.')),
        );
        return;
      }
    }
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasScheme) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(appText('رابط التشغيل غير صالح', 'Invalid playback link', 'Geçersiz oynatma bağlantısı'))),
      );
      return;
    }
    // افحص محتوى الرابط نفسه؛ بعض قنوات HLS تعيد #EXTM3U من مسار HTML/PHP
    // أو endpoint بلا امتداد m3u8، وتستخدم أسماء مقاطع غير تقليدية مثل .js.
    final isMovieOrEpisode = contentType == 'movie' || contentType == 'episode';
    final detectedHlsUrl = isMovieOrEpisode || _isDirectMediaUrl(url)
        ? null
        : await StreamSourceDetector.probeHlsPlaylistUrl(
            url, headers: _playbackProbeHeaders(servers, initialServerIndex));
    if (detectedHlsUrl != null) url = detectedHlsUrl;
    if (!_isDirectMediaUrl(url) && detectedHlsUrl == null && !isMovieOrEpisode) {
      if ((contentType == 'movie' || contentType == 'episode') &&
          (uri.scheme == 'http' || uri.scheme == 'https')) {
        // First resolve public player/embed pages automatically. If extraction
        // fails, the resolver offers the original page for manual inspection.
        final resolved = await Navigator.push<Map<String, dynamic>>(
          context,
          MaterialPageRoute(
            builder: (_) => ShamTVServerResolverPage(url: url, title: title),
          ),
        );
        if (!mounted || resolved == null) return;
        final resolvedUrl = resolved['url']?.toString().trim() ?? '';
        if (resolvedUrl.isEmpty || !_isDirectMediaUrl(resolvedUrl)) return;
        await _startPlayback(
          resolvedUrl,
          title,
          servers: servers,
          initialServerIndex: initialServerIndex,
          progressKey: progressKey,
          contentType: contentType,
          contentId: contentId,
          episodeQueue: episodeQueue,
          episodeIndex: episodeIndex,
        );
      } else if (uri.scheme == 'http' || uri.scheme == 'https') {
        Navigator.push(context, MaterialPageRoute(
          builder: (_) => ShamTVWebPage(url: url, title: title, playerOnly: true),
        ));
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(appText('نوع الرابط غير مدعوم داخل التطبيق', 'This link type is not supported in the app', 'Bu bağlantı türü uygulamada desteklenmiyor'))),
        );
      }
      return;
    }
    const selectedPlayer = 'internal';
    if (!mounted) return;
    if (selectedPlayer == 'internal') {
      Navigator.push(context, MaterialPageRoute(
        builder: (_) => ShamTVPlayerPage(
          url: url,
          title: title,
          servers: servers,
          initialServerIndex: initialServerIndex,
          progressKey: progressKey,
          contentType: contentType,
          contentId: contentId,
          episodeQueue: episodeQueue,
          episodeIndex: episodeIndex,
        ),
      ));
      return;
    }
    final packages = selectedPlayer == 'vlc'
        ? <String>['org.videolan.vlc']
        : <String>['com.mxtech.videoplayer.ad', 'com.mxtech.videoplayer.pro'];
    try {
      var launched = false;
      for (final packageName in packages) {
        final intent = AndroidIntent(
          action: 'action_view',
          data: url,
          type: 'video/*',
          package: packageName,
        );
        if (await intent.canResolveActivity() == true) {
          await intent.launch();
          launched = true;
          break;
        }
      }
      if (!launched && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(selectedPlayer == 'vlc'
              ? 'لم يتم العثور على VLC. تأكد من تثبيته.'
              : 'لم يتم العثور على MX Player. تأكد من تثبيته.'),
          action: SnackBarAction(
            label: appText('داخلي', 'Built-in', 'Dahili'),
            onPressed: () => Navigator.push(context, MaterialPageRoute(
              builder: (_) => ShamTVPlayerPage(
                url: url,
                title: title,
                servers: servers,
                initialServerIndex: initialServerIndex,
                progressKey: progressKey,
                contentType: contentType,
                contentId: contentId,
              ),
            )),
          ),
        ));
      }
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تعذر تشغيل المشغل الخارجي. جرّب المشغل الداخلي.')),
      );
    }
  }

  void _showPlayerMissing(String player) {
    final name = player == 'vlc' ? 'VLC' : 'MX Player';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('تأكد من تثبيت $name على جهازك')),
    );
  }

  Widget _detailsHero(String title, String poster, String backdrop, {required bool isChannel}) {
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    final screenSize = MediaQuery.sizeOf(context);
    final posterWidth = isLandscape
        ? (screenSize.width * 0.072).clamp(56.0, 72.0).toDouble()
        : 88.0;
    final posterHeight = posterWidth * 1.38;
    final heroHeight = isLandscape
        ? (screenSize.height * 0.34).clamp(122.0, 152.0).toDouble()
        : 240.0;
    final heroImage = backdrop.isNotEmpty ? backdrop : (isChannel ? poster : '');
    return SizedBox(
      width: double.infinity, height: heroHeight,
      child: Stack(fit: StackFit.expand, children: [
        if (heroImage.isNotEmpty)
          Image.network(heroImage, fit: BoxFit.cover, errorBuilder: (_, __, ___) => ColoredBox(color: panel))
        else ColoredBox(color: panel),
        const DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(
          begin: Alignment.topCenter, end: Alignment.bottomCenter,
          colors: [Color(0x22000000), Color(0x55000000), Color(0xFF090909)],
          stops: [0.0, 0.52, 1.0]))),
        Positioned(
          right: 18, left: 18, bottom: 16,
          child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            if (!isChannel) ClipRRect(
              borderRadius: BorderRadius.circular(9),
              child: SizedBox(width: posterWidth, height: posterHeight,
                child: poster.isEmpty
                  ? Container(color: panel, child: Icon(Icons.movie, color: gold, size: 42))
                  : Image.network(poster, width: posterWidth, height: posterHeight, fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(color: panel, child: Icon(Icons.movie, color: gold, size: 42))))),
            if (!isChannel) const SizedBox(width: 14),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(color: gold, borderRadius: BorderRadius.circular(4)),
                child: Text(isChannel ? appText('مباشر', 'LIVE', 'CANLI') : 'SHAM TV',
                  style: TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.bold))),
              const SizedBox(height: 8),
              Text(title, maxLines: isLandscape ? 2 : 3, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Colors.white, fontSize: isLandscape ? 19 : 23, fontWeight: FontWeight.bold,
                  shadows: [Shadow(color: Colors.black, blurRadius: 12)])),
            ])),
          ]),
        ),
      ]),
    );
  }

  Widget _detailsInformation(Map<String, dynamic> item, {required bool isSeries, required bool isChannel,
    required String description, required String director, required String cast}) {
    final year = valueOf(item['release_year']);
    final category = valueOf(item['category']);
    final rating = valueOf(item['rating']);
    final duration = valueOf(item['duration'] ?? item['runtime']);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Wrap(spacing: 8, runSpacing: 8, children: [
        if (rating.isNotEmpty) _detailTag(Icons.star, rating),
        if (year.isNotEmpty) _detailTag(Icons.calendar_today, year),
        if (duration.isNotEmpty && !isSeries) _detailTag(Icons.schedule, duration),
        _detailTag(isChannel ? Icons.live_tv : isSeries ? Icons.tv : Icons.movie,
          isChannel ? appText('قناة', 'Channel', 'Kanal') : isSeries ? appText('مسلسل', 'Series', 'Dizi') : appText('فيلم', 'Movie', 'Film')),
      ]),
      if (category.isNotEmpty) ...[
        const SizedBox(height: 14),
        Wrap(spacing: 8, runSpacing: 8, children: category.split(RegExp(r'[,،|]')).map((genre) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
          decoration: BoxDecoration(color: const Color(0xFF292929), borderRadius: BorderRadius.circular(20)),
          child: Text(genre.trim(), style: TextStyle(color: Colors.white70, fontSize: 12)),
        )).toList()),
      ],
      const SizedBox(height: 20),
      Text(appText('القصة والوصف', 'About this title', 'Hikâye ve Açıklama'),
        style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
      const SizedBox(height: 9),
      Text(description, style: TextStyle(color: Colors.white70, height: 1.55, fontSize: 12.5)),
      if (director.isNotEmpty) ...[
        const SizedBox(height: 14),
        Text('${appText('المخرج', 'Director', 'Yönetmen')}: $director', style: TextStyle(color: Colors.white70, fontSize: 13)),
      ],
      if (cast.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text('${appText('الممثلون', 'Cast', 'Oyuncular')}: $cast', style: TextStyle(color: Colors.white70, fontSize: 13, height: 1.5)),
      ],
      const SizedBox(height: 18),
    ]);
  }

  Widget _moviePlaySection(Map<String, dynamic> item, String title, {required bool isChannel}) {
    return SizedBox(width: double.infinity, child: FilledButton.icon(
      style: FilledButton.styleFrom(backgroundColor: gold, foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 18),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10))),
      onPressed: () => _chooseAndPlay(contentType: isChannel ? 'channel' : 'movie',
        contentId: item['id'].toString(), title: title, legacyUrl: item['stream_url']?.toString()),
      icon: const Icon(Icons.play_arrow_rounded, size: 25),
      label: Text(isChannel ? appText('تشغيل القناة الآن', 'Watch Live', 'Canlı İzle') : appText('مشاهدة الآن', 'Watch Now', 'Şimdi İzle'),
        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
    ));
  }

  Widget _seriesEpisodesSection() {
    Map<String, dynamic>? selected;
    for (final season in seasons) {
      if (season['id']?.toString() == selectedSeasonId) { selected = season; break; }
    }
    final sid = selectedSeasonId ?? '';
    final episodes = _episodesBySeason[sid] ?? const <Map<String, dynamic>>[];
    final loading = _loadingEpisodeSeasons.contains(sid);
    final error = _episodeSeasonErrors[sid];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(appText('المواسم والحلقات', 'Seasons & Episodes', 'Sezonlar ve Bölümler'),
        style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold)),
      const SizedBox(height: 8),
      if (seasonsLoading)
        SizedBox(height: 260, child: Center(child: CircularProgressIndicator(color: gold)))
      else if (seasonsError != null)
        Text('تعذر تحميل المواسم: $seasonsError', style: const TextStyle(color: Colors.redAccent))
      else if (seasons.isEmpty)
        Text(appText('لا توجد مواسم منشورة حالياً', 'No seasons published yet', 'Henüz sezon yayınlanmadı'),
          style: const TextStyle(color: Colors.white70))
      else
        Container(height: 390, clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.white10)),
          child: Row(children: [
            SizedBox(width: 132, child: Column(children: [
              Padding(padding: const EdgeInsets.all(9), child: Text(appText('المواسم', 'Seasons', 'Sezonlar'),
                style: TextStyle(color: gold, fontWeight: FontWeight.bold))),
              const Divider(height: 1, color: Colors.white12),
              Expanded(child: ListView.separated(padding: const EdgeInsets.all(7), itemCount: seasons.length,
                separatorBuilder: (_, __) => const SizedBox(height: 6),
                itemBuilder: (context, index) {
                  final season = seasons[index]; final id = season['id']?.toString() ?? '';
                  final active = id == selectedSeasonId;
                  final name = valueOf(season['name'], appText('الموسم ${season['season_number']}', 'Season ${season['season_number']}', 'Sezon ${season['season_number']}'));
                  final group = valueOf(season['_groupLabel']);
                  return Material(color: active ? gold.withOpacity(0.18) : Colors.white.withOpacity(0.035),
                    borderRadius: BorderRadius.circular(8), child: InkWell(borderRadius: BorderRadius.circular(8),
                      onTap: () => _loadEpisodesForSeason(season),
                      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 11),
                        child: Text(group.isEmpty ? name : '$group\n$name', textAlign: TextAlign.center, maxLines: 3,
                          overflow: TextOverflow.ellipsis, style: TextStyle(color: active ? gold : Colors.white, fontSize: 11,
                            fontWeight: active ? FontWeight.bold : FontWeight.normal)))));
                })),
            ])),
            const VerticalDivider(width: 1, color: Colors.white12),
            Expanded(child: Column(children: [
              Padding(padding: const EdgeInsets.all(9), child: Text(selected == null ? appText('الحلقات', 'Episodes', 'Bölümler') :
                valueOf(selected['name'], appText('الموسم ${selected['season_number']}', 'Season ${selected['season_number']}', 'Sezon ${selected['season_number']}')),
                maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold))),
              const Divider(height: 1, color: Colors.white12),
              Expanded(child: loading ? Center(child: CircularProgressIndicator(color: gold))
                : error != null ? const Center(child: Text('تعذر تحميل الحلقات', style: TextStyle(color: Colors.redAccent)))
                : episodes.isEmpty ? Center(child: Text(selected == null ? appText('اختر موسماً', 'Select a season', 'Sezon seçin') :
                    appText('لا توجد حلقات منشورة', 'No published episodes', 'Yayınlanmış bölüm yok'), style: const TextStyle(color: Colors.white60)))
                : ListView.separated(padding: const EdgeInsets.all(7), itemCount: episodes.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 5),
                  itemBuilder: (context, index) {
                    final ep = episodes[index]; final number = ep['episode_number']?.toString() ?? '${index + 1}';
                    return Material(color: Colors.white.withOpacity(0.045), borderRadius: BorderRadius.circular(8),
                      child: InkWell(borderRadius: BorderRadius.circular(8),
                        onTap: selected == null ? null : () => _playSeasonEpisode(ep, episodes, index, selected!),
                        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                          child: Row(children: [Icon(Icons.play_circle_outline, color: gold, size: 20), const SizedBox(width: 6),
                            Expanded(child: Text(valueOf(ep['title'], 'الحلقة $number'), maxLines: 2, overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white, fontSize: 11)))]))));
                  })),
            ])),
          ])),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final isSeries = widget.isSeries;
    final isChannel = widget.isChannel;
    final title = valueOf(item['title'] ?? item['name'], appText('بدون عنوان', 'Untitled', 'Başlıksız'));
    final poster = valueOf(item['poster_url'] ?? item['logo_url']);
    final backdrop = valueOf(item['backdrop_url']);
    final director = valueOf(item['director']);
    final cast = valueOf(item['cast']);
    final description = valueOf(item['description'], appText('لا يوجد وصف لهذا المحتوى حالياً.', 'No description is available for this title yet.', 'Bu içerik için henüz açıklama yok.'));
    Widget information = _detailsInformation(item, isSeries: isSeries, isChannel: isChannel,
      description: description, director: director, cast: cast);

    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(backgroundColor: bg, title: Text(title), actions: [
          IconButton(
            tooltip: appText('الرئيسية', 'Home', 'Ana Sayfa'),
            onPressed: () => Navigator.of(context).popUntil((route) => route.isFirst),
            icon: Icon(Icons.home_rounded, color: gold),
          ),
          IconButton(tooltip: isFavorite ? 'إزالة من المفضلة' : 'إضافة للمفضلة',
            onPressed: _toggleFavorite,
            icon: Icon(isFavorite ? Icons.favorite : Icons.favorite_border, color: isFavorite ? gold : Colors.white)),
        ]),
        body: MediaQuery.of(context).orientation == Orientation.landscape && !isChannel
            ? Stack(
                fit: StackFit.expand,
                children: [
                  if (backdrop.isNotEmpty)
                    Image.network(backdrop, fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => ColoredBox(color: bg))
                  else
                    ColoredBox(color: bg),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        colors: [
                          Color(0xCC050505),
                          Color(0xB8050505),
                          Color(0xE6050505),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: MediaQuery.sizeOf(context).width * 0.22,
                          child: Center(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: AspectRatio(
                                aspectRatio: 2 / 3,
                                child: poster.isEmpty
                                    ? ColoredBox(color: panel,
                                        child: Icon(Icons.movie, color: gold, size: 54))
                                    : Image.network(poster, fit: BoxFit.contain,
                                        errorBuilder: (_, __, ___) => ColoredBox(
                                          color: panel,
                                          child: Icon(Icons.movie, color: gold, size: 54),
                                        )),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 24),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(title, maxLines: 2, overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white, fontSize: 25,
                                  fontWeight: FontWeight.bold)),
                              const SizedBox(height: 10),
                              Expanded(
                                flex: isSeries ? 4 : 6,
                                child: SingleChildScrollView(
                                  physics: const BouncingScrollPhysics(),
                                  child: Padding(
                                    padding: const EdgeInsets.only(right: 6, bottom: 8),
                                    child: information,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 12),
                              if (item['_isSimilarGroup'] == true && !isSeries)
                                Expanded(flex: 6, child: SingleChildScrollView(child: _similarGroupMembersSection()))
                              else if (isSeries)
                                Expanded(flex: 6, child: SingleChildScrollView(
                                  physics: const BouncingScrollPhysics(),
                                  child: _seriesEpisodesSection(),
                                ))
                              else
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: SizedBox(
                                    width: 230,
                                    child: _moviePlaySection(item, title, isChannel: false),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              )
            : SingleChildScrollView(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  _detailsHero(title, poster, backdrop, isChannel: isChannel),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 18),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      if (item['_isSimilarGroup'] == true) ...[
                        information,
                        const SizedBox(height: 20),
                        if (isSeries) _seriesEpisodesSection() else _similarGroupMembersSection(),
                      ] else ...[
                        if (!isSeries) ...[
                          _moviePlaySection(item, title, isChannel: isChannel),
                          const SizedBox(height: 20),
                        ],
                        information,
                        if (isSeries) ...[
                          const SizedBox(height: 24),
                          _seriesEpisodesSection(),
                        ],
                      ],
                    ]),
                  ),
                ]),
              ),
      ),
    );
  }

  Widget _similarGroupMembersSection() {
    final isSeriesGroup = widget.item['_similarGroupType']?.toString() == 'series';
    final members = (widget.item['_similarGroupMembers'] as List? ?? const [])
        .whereType<Map>()
        .map((member) => Map<String, dynamic>.from(member))
        .toList()
      ..sort((a, b) => ((a['_groupOrder'] as num?)?.toInt() ?? 0)
          .compareTo((b['_groupOrder'] as num?)?.toInt() ?? 0));
    if (members.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(isSeriesGroup ? 'المواسم' : 'الأجزاء',
          style: TextStyle(color: gold, fontSize: 19, fontWeight: FontWeight.bold)),
      const SizedBox(height: 10),
      for (final member in members)
        Card(
          color: panel,
          margin: const EdgeInsets.only(bottom: 10),
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            leading: ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: valueOf(member['poster_url']).isEmpty
                  ? Container(width: 48, height: 66, color: bg,
                      child: Icon(isSeriesGroup ? Icons.tv : Icons.movie, color: gold))
                  : Image.network(valueOf(member['poster_url']), width: 48, height: 66,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(width: 48, height: 66,
                        color: bg, child: Icon(isSeriesGroup ? Icons.tv : Icons.movie, color: gold))),
            ),
            title: Text(valueOf(member['_groupLabel'], isSeriesGroup ? 'موسم' : 'جزء'),
                style: TextStyle(color: gold, fontWeight: FontWeight.bold)),
            subtitle: Text(valueOf(member['title']),
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70)),
            trailing: const Icon(Icons.play_circle_outline, color: Colors.white70),
            onTap: () => Navigator.push(context, MaterialPageRoute(
              builder: (_) => DetailsPage(item: member, isSeries: isSeriesGroup),
            )),
          ),
        ),
    ]);
  }

  Widget _detailTag(IconData icon, String text) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: gold, size: 16),
        const SizedBox(width: 5),
        Text(text, style: TextStyle(color: Colors.white70)),
      ],
    );
  }
}


class SeasonEpisodesPage extends StatelessWidget {
  final String seriesTitle;
  final Map<String, dynamic> season;
  final Future<List<Map<String, dynamic>>> episodesFuture;
  final Future<void> Function(
    Map<String, dynamic> episode,
    List<Map<String, dynamic>> episodes,
    int index,
  ) onPlayEpisode;

  const SeasonEpisodesPage({
    super.key,
    required this.seriesTitle,
    required this.season,
    required this.episodesFuture,
    required this.onPlayEpisode,
  });

  @override
  Widget build(BuildContext context) {
    final seasonName = valueOf(
      season['name'],
      appText('الموسم ${season['season_number']}', 'Season ${season['season_number']}', 'Sezon ${season['season_number']}'),
    );
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar'
          ? TextDirection.rtl
          : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: AppTheme.background,
        appBar: AppBar(
          backgroundColor: AppTheme.background,
          title: Text('$seriesTitle • $seasonName'),
        ),
        body: FutureBuilder<List<Map<String, dynamic>>>(
          future: episodesFuture,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return Center(child: CircularProgressIndicator(color: AppTheme.primary));
            }
            if (snapshot.hasError) {
              return const Center(
                child: Text('تعذر تحميل الحلقات', style: TextStyle(color: Colors.redAccent)),
              );
            }
            final episodes = snapshot.data ?? const <Map<String, dynamic>>[];
            if (episodes.isEmpty) {
              return Center(
                child: Text(
                  appText('لا توجد حلقات منشورة في هذا الموسم', 'No episodes published in this season', 'Bu sezonda yayınlanmış bölüm yok'),
                  style: const TextStyle(color: Colors.white70),
                ),
              );
            }
            return ListView.separated(
              padding: const EdgeInsets.all(14),
              itemCount: episodes.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (context, index) {
                final episode = episodes[index];
                final number = episode['episode_number']?.toString() ?? '${index + 1}';
                final title = valueOf(episode['title'], 'الحلقة $number');
                final duration = valueOf(episode['duration'] ?? episode['runtime']);
                return Container(
                  decoration: BoxDecoration(
                    color: AppTheme.panel,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
                    leading: Container(
                      width: 46,
                      height: 46,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: AppTheme.primary.withOpacity(0.14),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(number, style: TextStyle(
                        color: AppTheme.primary, fontWeight: FontWeight.bold, fontSize: 16,
                      )),
                    ),
                    title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 14)),
                    subtitle: Text(
                      duration.isEmpty
                          ? appText('تشغيل الحلقة', 'Play episode', 'Bölümü oynat')
                          : '$duration • ${appText('دقيقة', 'min', 'dk')}',
                      style: const TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                    trailing: Icon(Icons.play_circle_fill_rounded, color: AppTheme.primary, size: 30),
                    onTap: () {
                      onPlayEpisode(episode, episodes, index);
                    },
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

const String _playerPreferenceKey = 'shamtv_player_preference';

class ShamTVPlayerSettingsPage extends StatefulWidget {
  const ShamTVPlayerSettingsPage({super.key});

  @override
  State<ShamTVPlayerSettingsPage> createState() => _ShamTVPlayerSettingsPageState();
}

class _ShamTVPlayerSettingsPageState extends State<ShamTVPlayerSettingsPage> {
  String selectedPlayer = 'internal';
  bool loading = true;

  Color get bg => AppTheme.sectionColor('settings', 'background');
  Color get gold => AppTheme.sectionColor('settings', 'primary');
  Color get panel => AppTheme.sectionColor('settings', 'panel');
  Color get settingsText => AppTheme.sectionColor('settings', 'text');
  Color get settingsSecondaryText => AppTheme.sectionColor('settings', 'secondaryText');

  @override
  void initState() {
    super.initState();
    AppTheme.revision.addListener(_onThemeChanged);
    _load();
  }

  void _onThemeChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    AppTheme.revision.removeListener(_onThemeChanged);
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      selectedPlayer = prefs.getString(_playerPreferenceKey) ?? 'internal';
      loading = false;
    });
  }

  Future<void> _save(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_playerPreferenceKey, value);
    if (!mounted) return;
    setState(() => selectedPlayer = value);
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ اختيار المشغل')));
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(backgroundColor: bg, title: Text(appText('إعدادات المشغل', 'Player Settings', 'Oynatıcı Ayarları'), style: TextStyle(color: settingsText))),
        body: loading
            ? Center(child: CircularProgressIndicator(color: gold))
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Text(appText('اختر المشغل الافتراضي لجميع الأفلام والحلقات والقنوات', 'Choose the default player for movies, episodes and channels', 'Film, bölüm ve kanallar için varsayılan oynatıcıyı seçin'), style: TextStyle(color: settingsSecondaryText)),
                  const SizedBox(height: 14),
                  _playerOption('internal', 'المشغل الداخلي', 'تشغيل داخل تطبيق ShamTV', Icons.smart_display),
                  _playerOption('vlc', 'VLC', 'يتطلب تثبيت تطبيق VLC', Icons.play_circle),
                  _playerOption('mx', 'MX Player', 'يتطلب تثبيت تطبيق MX Player', Icons.ondemand_video),
                ],
              ),
      ),
    );
  }

  Widget _playerOption(String value, String title, String subtitle, IconData icon) {
    return Card(
      color: panel,
      child: RadioListTile<String>(
        value: value,
        groupValue: selectedPlayer,
        activeColor: gold,
        secondary: Icon(icon, color: gold),
        title: Text(title, style: TextStyle(color: settingsText)),
        subtitle: Text(subtitle, style: TextStyle(color: settingsSecondaryText)),
        onChanged: (next) { if (next != null) _save(next); },
      ),
    );
  }
}

class ChannelsPackagesPage extends StatefulWidget {
  final bool cinemaLaunch;
  final VoidCallback? onHome;
  const ChannelsPackagesPage({super.key, this.cinemaLaunch = false, this.onHome});

  @override
  State<ChannelsPackagesPage> createState() => _ChannelsPackagesPageState();
}

class _ChannelsPackagesPageState extends State<ChannelsPackagesPage> {
  Color get liveBackground => AppTheme.sectionColor('live', 'background');
  Color get livePrimary => AppTheme.sectionColor('live', 'primary');
  Color get livePanel => AppTheme.sectionColor('live', 'panel');
  Color get liveText => AppTheme.sectionColor('live', 'text');
  Color get liveSecondaryText => AppTheme.sectionColor('live', 'secondaryText');
  Color get liveButton => AppTheme.sectionColor('live', 'button');
  Color get liveBorder => AppTheme.sectionColor('live', 'border');
  Color get livePackageBorder => AppTheme.sectionColor('live', 'packageBorder');
  Color get packageMenuBackground => AppTheme.sectionColor('packageMenu', 'background');
  Color get packageMenuPrimary => AppTheme.sectionColor('packageMenu', 'primary');
  Color get packageMenuPanel => AppTheme.sectionColor('packageMenu', 'panel');
  Color get packageMenuText => AppTheme.sectionColor('packageMenu', 'text');
  Color get packageMenuSecondaryText => AppTheme.sectionColor('packageMenu', 'secondaryText');
  Color get packageMenuBorder => AppTheme.sectionColor('packageMenu', 'border');

  bool loading = true;
  String? error;
  List<Map<String, dynamic>> packages = [];
  List<Map<String, dynamic>> channels = [];
  List<Map<String, dynamic>> allChannels = [];
  final Map<String, int> packageChannelCounts = {};
  String? selectedPackageId;
  int gridColumns = 5;
  double channelTitleFontSize = 11;
  bool starting = false;
  bool _didAutoLaunchFirstChannel = false;
  final Map<String, List<Map<String, dynamic>>> _allPackageChannels = {};
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  String _searchQuery = '';
  bool sidebarOpen=false;
  bool swipeSidebarEnabled = true;
  double sidebarWidth=110,sidebarButtonSize=42,packageFontSize=11,sectionFontSize=12,packageIconSize=15,packageItemHeight=38;
  double sidebarButtonX=2, sidebarButtonY=2;
  double liveMenuOpacity = 0.95;

  @override
  void initState() {
    super.initState();
    AppTheme.revision.addListener(_onThemeChanged);
    appSettingsRefreshNotifier.addListener(_onSidebarSettingsChanged);
    _load();
    _loadLiveSidebarSettings();
    channelRefreshNotifier.addListener(_onExternalRefresh);
  }

  void _onExternalRefresh() { _load(); }
  void _onThemeChanged() { if (mounted) setState(() {}); }
  void _onSidebarSettingsChanged() {
    _loadLiveSidebarSettings();
    _loadChannelGridColumnsSetting();
  }

  Future<void> _loadChannelGridColumnsSetting() async {
    try {
      final rows = await AuthService.client
          .from('app_settings')
          .select('setting_key,setting_value')
          .inFilter('setting_key', [
            'channels_grid_columns',
            'channels_title_font_size',
          ]);
      int? columns;
      double? fontSize;
      for (final row in rows) {
        if (row['setting_key'] == 'channels_grid_columns') {
          columns = int.tryParse(row['setting_value']?.toString() ?? '');
        } else {
          fontSize = double.tryParse(row['setting_value']?.toString() ?? '');
        }
      }
      if (mounted) {
        setState(() {
          if (columns != null) gridColumns = columns!.clamp(2, 6).toInt();
          if (fontSize != null) channelTitleFontSize = fontSize!.clamp(9, 18).toDouble();
        });
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    channelRefreshNotifier.removeListener(_onExternalRefresh);
    appSettingsRefreshNotifier.removeListener(_onSidebarSettingsChanged);
    AppTheme.revision.removeListener(_onThemeChanged);
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }


  Future<void> _loadLiveSidebarSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      sidebarWidth = (prefs.getDouble('shamtv_catalog_sidebar_width') ?? 110).clamp(90, 160).toDouble();
      sidebarButtonSize = (prefs.getDouble('shamtv_catalog_sidebar_button') ?? 42).clamp(34, 56).toDouble();
      sidebarButtonX = (prefs.getDouble('shamtv_catalog_button_x') ?? 2).clamp(0, 100).toDouble();
      sidebarButtonY = (prefs.getDouble('shamtv_catalog_button_y') ?? 2).clamp(0, 100).toDouble();
      packageFontSize = (prefs.getDouble('shamtv_catalog_package_font') ?? 11).clamp(9, 15).toDouble();
      sectionFontSize = (prefs.getDouble('shamtv_catalog_section_font') ?? 12).clamp(10, 16).toDouble();
      packageIconSize = (prefs.getDouble('shamtv_catalog_package_icon') ?? 15).clamp(12, 22).toDouble();
      packageItemHeight = (prefs.getDouble('shamtv_catalog_package_height') ?? 38).clamp(30, 60).toDouble();
    });
    try {
      final row = await AuthService.client
          .from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'player_channel_list')
          .maybeSingle();
      final value = row?['setting_value'];
      if (value is Map && mounted) {
        final opacity = double.tryParse(value['opacity']?.toString() ?? '');
        if (opacity != null) {
          setState(() => liveMenuOpacity = opacity.clamp(0.20, 1).toDouble());
        }
      }
    } catch (_) {
      // Keep the last known opacity if shared settings cannot be loaded.
    }
  }

  String _livePackageLabel(Map<String, dynamic> package) {
    final rawName = package['name']?.toString() ?? 'باقة';
    var name = rawName.replaceAll('قنوات تلقائية', '').trim();
    while (name.isNotEmpty &&
        (name.startsWith('-') || name.startsWith('–') ||
         name.startsWith('—') || name.startsWith(':') ||
         name.startsWith('|') || name.startsWith('•') ||
         name.startsWith('·'))) {
      name = name.substring(1).trim();
    }
    while (name.isNotEmpty &&
        (name.endsWith('-') || name.endsWith('–') ||
         name.endsWith('—') || name.endsWith(':') ||
         name.endsWith('|') || name.endsWith('•') ||
         name.endsWith('·'))) {
      name = name.substring(0, name.length - 1).trim();
    }
    if (name.isEmpty) name = rawName.trim();
    final count = packageChannelCounts[package['id'].toString()] ?? 0;
    return '*$name* $count';
  }

  Widget _liveFloatingMenu() {
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeInOutCubic,
      left: sidebarOpen ? 0 : -sidebarWidth - 4,
      top: 0,
      bottom: 0,
      width: sidebarWidth,
      child: Material(
        elevation: 12,
        color: packageMenuBackground.withOpacity(liveMenuOpacity),
        child: ListView(
          padding: const EdgeInsets.all(8),
          children: [
            Text('الباقات', style: TextStyle(color: packageMenuText, fontSize: sectionFontSize, fontWeight: FontWeight.bold)),
            ...packages.map((package) {
              final id = package['id'].toString();
              final active = id == selectedPackageId;
              return Padding(
                padding: const EdgeInsets.only(top: 7),
                child: Material(
                  color: active
                      ? packageMenuPrimary.withOpacity(liveMenuOpacity)
                      : packageMenuPanel.withOpacity(liveMenuOpacity),
                  borderRadius: BorderRadius.circular(8),
                  child: InkWell(
                    onTap: () {
                      _selectPackage(id);
                      setState(() => sidebarOpen = false);
                    },
                    child: SizedBox(
                      height: packageItemHeight,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 7),
                        child: Row(children: [
                          Expanded(child: Text(
                            _livePackageLabel(package),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: packageMenuText, fontSize: packageFontSize),
                          )),
                        ]),
                      ),
                    ),
                  ),
                ),
              );
            }),
          ],
        ),
      ),
    );
  }

  
  Future<void> _load() async {
    setState(() { loading = true; error = null; });
    try {
      try {
        final gridSetting = await AuthService.client
            .from('app_settings')
            .select('setting_value')
            .eq('setting_key', 'channels_grid_columns')
            .maybeSingle();
        final savedColumns = int.tryParse(
          gridSetting?['setting_value']?.toString() ?? '',
        );
        gridColumns = (savedColumns ?? 5).clamp(2, 6).toInt();
      } catch (_) {
        gridColumns = 5;
      }
      final packageRows = await AuthService.client
          .from('content_packages')
          .select('id,name,sort_order')
          .eq('content_type', 'channel')
          .order('sort_order');
      packages = packageRows.map((row) => Map<String, dynamic>.from(row)).toList();
      packageChannelCounts.clear();
      final allPackageLinks = <Map<String, dynamic>>[];
      for (var offset = 0;; offset += 500) {
        final page = await AuthService.client
            .from('content_package_items')
            .select('package_id,content_id,sort_order')
            .eq('content_type', 'channel')
            .order('sort_order').order('id')
            .range(offset, offset + 499);
        allPackageLinks.addAll(
          page.map((row) => Map<String, dynamic>.from(row)),
        );
        if (page.length < 500) break;
      }
      for (final link in allPackageLinks) {
        final id = link['package_id']?.toString() ?? '';
        if (id.isNotEmpty) packageChannelCounts[id] = (packageChannelCounts[id] ?? 0) + 1;
      }
      selectedPackageId = packages.isEmpty ? null : packages.first['id'].toString();
      await _loadChannels();
      _allPackageChannels.clear();
      final byId = {for (final channel in allChannels) channel['id'].toString(): channel};
      for (final link in allPackageLinks) {
        final packageId = link['package_id']?.toString() ?? '';
        final channel = byId[link['content_id']?.toString() ?? ''];
        if (packageId.isNotEmpty && channel != null) {
          _allPackageChannels.putIfAbsent(packageId, () => <Map<String, dynamic>>[]).add(channel);
        }
      }
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
    if (mounted && !_didAutoLaunchFirstChannel && channels.isNotEmpty) {
      _didAutoLaunchFirstChannel = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !starting && channels.isNotEmpty) _playChannel(channels.first, cinemaMode: true);
      });
    }
  }

  Future<void> _loadChannels() async {
    final allChannelRows = <Map<String, dynamic>>[];
    for (var offset = 0;; offset += 500) {
      final page = AuthService.isAdmin
          ? await AuthService.client.from('channels').select()
              .order('name').order('id').range(offset, offset + 499)
          : await AuthService.client.from('channels').select()
              .eq('is_published', true).order('name').order('id')
              .range(offset, offset + 499);
      allChannelRows.addAll(
        page.map((row) => Map<String, dynamic>.from(row)),
      );
      if (page.length < 500) break;
    }
    allChannels = allChannelRows;
    if (selectedPackageId == null) {
      channels = allChannels;
      return;
    }
    final links = <Map<String, dynamic>>[];
    for (var offset = 0;; offset += 500) {
      final page = await AuthService.client
          .from('content_package_items')
          .select('id,content_id,sort_order')
          .eq('content_type', 'channel')
          .eq('package_id', selectedPackageId!)
          .order('sort_order')
          .order('id')
          .range(offset, offset + 499);
      links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
      if (page.length < 500) break;
    }
    final ids = links.map((row) => row['content_id'].toString()).toList();
    if (ids.isEmpty) {
      channels = [];
      return;
    }
    final rows = AuthService.isAdmin
        ? await AuthService.client.from('channels').select()
            .inFilter('id', ids)
        : await AuthService.client.from('channels').select()
            .inFilter('id', ids).eq('is_published', true);
    final byId = <String, Map<String, dynamic>>{
      for (final row in rows)
        row['id'].toString(): Map<String, dynamic>.from(row),
    };
    channels = links
        .map((link) => byId[link['content_id'].toString()])
        .whereType<Map<String, dynamic>>()
        .toList();
  }

  List<Map<String, dynamic>> get _filteredChannels {
    final q = _searchQuery.trim().toLowerCase();
    final source = q.isEmpty ? channels : allChannels;
    if (q.isEmpty) return source;
    return source.where((channel) => [channel['name'], channel['name_en'], channel['group_title'], channel['country']]
        .map((v) => v?.toString() ?? '').join(' ').toLowerCase().contains(q)).toList();
  }

  Future<void> _selectPackage(String? id) async {
    setState(() { selectedPackageId = id; loading = true; error = null; });
    try {
      await _loadChannels();
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _showChannelReorderDialog() async {
    final packageId = selectedPackageId;
    if (!AuthService.isAdmin || packageId == null) return;
    final links = <Map<String, dynamic>>[];
    for (var offset = 0;; offset += 500) {
      final page = await AuthService.client
          .from('content_package_items')
          .select('id,content_id,sort_order')
          .eq('content_type', 'channel')
          .eq('package_id', packageId)
          .order('sort_order')
          .order('id')
          .range(offset, offset + 499);
      links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
      if (page.length < 500) break;
    }
    final channelById = <String, Map<String, dynamic>>{
      for (final channel in allChannels)
        channel['id'].toString(): channel,
    };
    final ordered = <Map<String, dynamic>>[];
    for (final link in links) {
      final channel = channelById[link['content_id'].toString()];
      if (channel != null) ordered.add({...channel, '_packageItemId': link['id'].toString()});
    }
    if (!mounted) return;
    var saving = false;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          backgroundColor: livePanel,
          title: Text(appText('ترتيب قنوات الباقة', 'Reorder package channels', 'Paket kanallarını sırala'),
              style: TextStyle(color: liveText, fontWeight: FontWeight.bold)),
          content: SizedBox(
            width: double.maxFinite,
            height: MediaQuery.of(dialogContext).size.height * 0.62,
            child: ordered.isEmpty
                ? Center(child: Text(appText('لا توجد قنوات لترتيبها', 'No channels to reorder', 'Sıralanacak kanal yok'),
                    style: TextStyle(color: liveSecondaryText)))
                : ReorderableListView.builder(
                    buildDefaultDragHandles: false,
                    itemCount: ordered.length,
                    onReorder: (oldIndex, newIndex) {
                      if (saving) return;
                      setDialogState(() {
                        if (newIndex > oldIndex) newIndex--;
                        final item = ordered.removeAt(oldIndex);
                        ordered.insert(newIndex, item);
                      });
                    },
                    itemBuilder: (context, index) {
                      final channel = ordered[index];
                      final logo = valueOf(channel['logo_url']);
                      return ListTile(
                        key: ValueKey(channel['_packageItemId']),
                        leading: CircleAvatar(
                          backgroundColor: liveBackground,
                          backgroundImage: logo.isEmpty ? null : NetworkImage(logo),
                          child: logo.isEmpty ? Icon(Icons.live_tv, color: livePrimary, size: 18) : null,
                        ),
                        title: Text(valueOf(channel['name'], appText('قناة', 'Channel', 'Kanal')),
                            maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: liveText, fontSize: 13)),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: appText('إنزال القناة', 'Move channel down', 'Kanalı aşağı taşı'),
                              visualDensity: VisualDensity.compact,
                              onPressed: saving || index >= ordered.length - 1 ? null : () {
                                setDialogState(() {
                                  final moved = ordered.removeAt(index);
                                  ordered.insert(index + 1, moved);
                                });
                              },
                              icon: const Icon(Icons.keyboard_arrow_down),
                              color: livePrimary,
                            ),
                            IconButton(
                              tooltip: appText('رفع القناة', 'Move channel up', 'Kanalı yukarı taşı'),
                              visualDensity: VisualDensity.compact,
                              onPressed: saving || index <= 0 ? null : () {
                                setDialogState(() {
                                  final moved = ordered.removeAt(index);
                                  ordered.insert(index - 1, moved);
                                });
                              },
                              icon: const Icon(Icons.keyboard_arrow_up),
                              color: livePrimary,
                            ),
                            ReorderableDragStartListener(
                              index: index,
                              child: Icon(Icons.drag_handle, color: liveSecondaryText),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.pop(dialogContext),
              child: Text(appText('إلغاء', 'Cancel', 'İptal')),
            ),
            FilledButton.icon(
              onPressed: saving || ordered.isEmpty ? null : () async {
                setDialogState(() => saving = true);
                try {
                  for (var i = 0; i < ordered.length; i++) {
                    await AuthService.client.from('content_package_items')
                        .update({'sort_order': i})
                        .eq('id', ordered[i]['_packageItemId'])
                        .eq('package_id', packageId);
                  }
                  if (dialogContext.mounted) Navigator.pop(dialogContext);
                  await _loadChannels();
                  if (mounted) {
                    setState(() {});
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(appText('تم حفظ ترتيب القنوات', 'Channel order saved', 'Kanal sıralaması kaydedildi'))),
                    );
                  }
                } catch (e) {
                  setDialogState(() => saving = false);
                  if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('تعذر حفظ الترتيب: $e')),
                  );
                }
              },
              icon: saving
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.save),
              label: Text(appText('حفظ الترتيب', 'Save order', 'Sıralamayı kaydet')),
            ),
          ],
        ),
      ),
    );
  }

  Future<String> _resolveAloulaLiveUrl(Map<String, dynamic> channel) async {
    String normalize(String value) => value
        .toLowerCase()
        .replaceAll(RegExp(r'[\u064B-\u065F\u0670]'), '')
        .replaceAll(RegExp(r'[\s\-_]+'), '')
        .replaceAll(RegExp(r'[أإآ]'), 'ا')
        .replaceAll('ى', 'ي');

    final channelNames = <String>{
      normalize(channel['name_en']?.toString() ?? ''),
      normalize(channel['name']?.toString() ?? ''),
    }..remove('');
    if (channelNames.isEmpty) {
      throw StateError('اسم قناة الأولى غير متوفر لتحديث رابط البث');
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      Future<dynamic> getJson(Uri uri) async {
        final request = await client.getUrl(uri).timeout(const Duration(seconds: 10));
        request.headers.set('User-Agent',
            'Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 Chrome/120.0.0.0 Mobile Safari/537.36');
        request.headers.set('Origin', 'https://www.aloula.sa');
        request.headers.set('Referer', 'https://www.aloula.sa/');
        request.headers.set('Accept', 'application/json');
        final response = await request.close().timeout(const Duration(seconds: 12));
        final body = await utf8.decoder.bind(response).join().timeout(const Duration(seconds: 12));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw HttpException('Aloula API HTTP ${response.statusCode}', uri: uri);
        }
        return jsonDecode(body);
      }

      final payload = await getJson(Uri.parse('https://aloula.faulio.com/api/v1/channels'));
      final rows = payload is List
          ? payload
          : payload is Map && payload['channels'] is List
              ? payload['channels'] as List
              : payload is Map && payload['data'] is List
                  ? payload['data'] as List
                  : const <dynamic>[];
      Map<String, dynamic>? matched;
      for (final item in rows) {
        if (item is! Map) continue;
        final row = Map<String, dynamic>.from(item);
        final live = row['has_live'] == true ||
            row['has_live'] == 1 ||
            row['has_live']?.toString().toLowerCase() == 'true';
        if (!live) continue;
        final apiNames = <String>{
          normalize(row['title']?.toString() ?? ''),
          normalize(row['name']?.toString() ?? ''),
        }..remove('');
        if (apiNames.any(channelNames.contains)) {
          matched = row;
          break;
        }
      }
      if (matched == null) {
        throw StateError('لم يتم العثور على بث مباشر مطابق لقناة الأولى');
      }

      final channelId = matched['id'] ?? matched['channel_id'];
      if (channelId == null || channelId.toString().trim().isEmpty) {
        throw StateError('معرّف قناة الأولى غير متوفر');
      }
      final playerPayload = await getJson(Uri.parse(
          'https://aloula.faulio.com/api/v1.1/channels/${Uri.encodeComponent(channelId.toString())}/player'));
      final streams = playerPayload is Map ? playerPayload['streams'] : null;
      final data = playerPayload is Map ? playerPayload['data'] : null;
      final nestedStreams = data is Map ? data['streams'] : null;
      final settings = playerPayload is Map ? playerPayload['settings'] : null;
      final protocols = settings is Map ? settings['protocols'] : null;
      final rawUrl = (streams is Map ? streams['hls'] : null) ??
          (nestedStreams is Map ? nestedStreams['hls'] : null) ??
          (protocols is Map ? protocols['hls'] : null);
      final uri = Uri.tryParse(rawUrl?.toString() ?? '');
      if (uri == null || uri.scheme != 'https' ||
          !uri.path.toLowerCase().endsWith('.m3u8')) {
        throw StateError('الأولى لم تُرجع رابط HLS صالحاً للقناة');
      }
      return uri.toString();
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _playChannel(Map<String, dynamic> channel, {bool cinemaMode = false}) async {
    if (starting) return;
    setState(() => starting = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('shamtv_wifi_only') == true) {
        final connections = await Connectivity().checkConnectivity();
        if (!connections.contains(ConnectivityResult.wifi)) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('التشغيل مسموح عبر Wi-Fi فقط.')),
          );
          return;
        }
      }
      final id = channel['id']?.toString() ?? '';
      var servers = id.isEmpty ? <Map<String, dynamic>>[] :
          await SupabaseService.getPlaybackServers(contentType: 'channel', contentId: id);
      servers = servers
          .where((server) => server['is_active'] != false &&
              _isPlayableChannelVideoServer(server))
          .map((server) => Map<String, dynamic>.from(server))
          .toList();
      if (servers.isEmpty && valueOf(channel['stream_url']).trim().isNotEmpty) {
        servers.add({
          'server_name': 'البث الأساسي',
          'stream_url': valueOf(channel['stream_url']).trim(),
          'is_active': true,
        });
      }
      var selectedServerIndex = servers.indexWhere((server) =>
          StreamSourceDetector.isDirectMediaUrl(valueOf(server['stream_url']).trim()));
      if (selectedServerIndex < 0 && servers.isNotEmpty) selectedServerIndex = 0;
      var url = selectedServerIndex >= 0
          ? valueOf(servers[selectedServerIndex]['stream_url'])
          : '';

      // Aloula issues time-limited HLS URLs. Resolve a fresh player URL at tap time.
      final aloulaIndex = servers.indexWhere((server) =>
          valueOf(server['source_id']).startsWith('website:aloula:'));
      if (aloulaIndex >= 0) {
        try {
          final freshUrl = await _resolveAloulaLiveUrl(channel);
          final refreshedServers = servers
              .map((server) => Map<String, dynamic>.from(server))
              .toList();
          final aloulaServer = {
            ...refreshedServers.removeAt(aloulaIndex),
            'stream_url': freshUrl,
          };
          refreshedServers.insert(0, aloulaServer);
          servers = refreshedServers;
          selectedServerIndex = 0;
          url = freshUrl;
        } catch (error) {
          // Keep another source as a fallback when the same channel has one.
          if (aloulaIndex == 0 && servers.length > 1) {
            final fallbackServer = servers.removeAt(1);
            servers.removeAt(0);
            servers.insert(0, fallbackServer);
            url = valueOf(fallbackServer['stream_url']);
          } else if (servers.length == 1) {
            rethrow;
          }
        }
      }
      final uri = Uri.tryParse(url);
      if (url.isEmpty || uri == null || !uri.hasScheme) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('رابط القناة غير متوفر حالياً')),
        );
        return;
      }
      // History is auxiliary: a local-history write failure must never
      // prevent a channel from opening (admin preview does not write history).
      try {
        await ShamTVLocalStore.addHistory({
          'contentType': 'channel',
          'contentId': id,
          'title': valueOf(channel['name'], appText('قناة', 'Channel', 'Kanal')),
          'poster_url': valueOf(channel['logo_url']),
          'item': Map<String, dynamic>.from(channel),
          'isChannel': true,
          'progressKey': 'channel-$id',
        });
      } catch (historyError) {
        debugPrint('SHAM TV channel history write skipped: $historyError');
      }
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ShamTVPlayerPage(
            url: url,
            title: valueOf(channel['name'], appText('قناة', 'Channel', 'Kanal')),
            servers: servers,
            initialServerIndex: selectedServerIndex < 0 ? 0 : selectedServerIndex,
            progressKey: 'channel-$id',
            contentType: 'channel',
            contentId: id,
            channelQueue: List<Map<String, dynamic>>.from(channels),
            channelIndex: channels.indexWhere((item) => valueOf(item['id']) == id),
            liveTvCinemaMode: cinemaMode,
            livePackages: List<Map<String, dynamic>>.from(packages),
            livePackageChannels: _allPackageChannels,
            livePackageId: selectedPackageId ?? '',
            embedded: false,
          ),
        ),
      );
      if (cinemaMode && mounted) {
        Navigator.of(context).maybePop();
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر تشغيل القناة: $e')),
      );
    } finally {
      if (mounted) setState(() => starting = false);
    }
  }

  Widget _channelTile(Map<String, dynamic> channel) {
    final logo = valueOf(channel['logo_url']);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => _playChannel(channel),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Column(
          children: [
            Expanded(
              child: SizedBox.expand(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ColoredBox(
                      color: liveBackground,
                      child: logo.isEmpty
                          ? Icon(Icons.live_tv, color: livePrimary, size: 30)
                          : Image.network(
                              logo,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) =>
                                  Icon(Icons.live_tv, color: livePrimary, size: 30),
                            ),
                    ),
                    Positioned(
                      top: 4,
                      right: 4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                        decoration: BoxDecoration(
                          color: liveButton,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          'LIVE',
                          style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Container(
              height: 42,
              width: double.infinity,
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 3),
              color: AppTheme.color('channelTitleBackground'),
              child: Text(
                valueOf(channel['name'], appText('قناة', 'Channel', 'Kanal')),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: AppTheme.color('channelTitleText'),
                  fontSize: (channelTitleFontSize *
                      (5 / gridColumns).clamp(0.78, 1.22).toDouble())
                      .clamp(9, 18).toDouble(),
                  height: 1.08,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _packageSidebar() {
    return Container(
      width: 126,
      decoration: BoxDecoration(
        color: liveBackground,
        border: Border(right: BorderSide(color: liveBorder)),
      ),
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 8),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(7, 4, 7, 10),
            child: Text(appText('الباقات', 'PACKAGES', 'PAKETLER'),
              style: TextStyle(color: liveText, fontSize: 11, fontWeight: FontWeight.bold)),
          ),
          ...packages.map((package) {
            final id = package['id'].toString();
            final active = id == selectedPackageId;
            return Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Material(
                color: active ? const Color(0xFFE50914) : livePanel,
                borderRadius: BorderRadius.circular(8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _selectPackage(id),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                    child: Row(children: [
                      Icon(Icons.live_tv, color: active ? Colors.white : Colors.white70, size: 17),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(package['name']?.toString() ?? 'باقة',
                          maxLines: 2, overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: active ? Colors.white : Colors.white, fontSize: 11,
                            fontWeight: active ? FontWeight.bold : FontWeight.normal)),
                      ),
                    ]),
                  ),
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.cinemaLaunch && (loading || starting)) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(color: Color(0xFFD6AC55)),
              SizedBox(height: 14),
              Text('جاري تجهيز البث المباشر...', style: TextStyle(color: Colors.white70, fontSize: 14)),
            ],
          ),
        ),
      );
    }
    if (loading || starting) {
      return const ColoredBox(color: Colors.black);
    }
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Container(
        color: liveBackground,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
              child: Row(children: [
                Container(width: 4, height: 22, color: livePrimary),
                const SizedBox(width: 9),
                Text(appText('البث المباشر', 'Live TV', 'Canlı TV'),
                  style: TextStyle(color: liveText, fontSize: 19, fontWeight: FontWeight.bold)),
                IconButton(
                  tooltip: appText('الرئيسية', 'Home', 'Ana Sayfa'),
                  onPressed: widget.onHome ?? () => Navigator.of(context).popUntil((route) => route.isFirst),
                  icon: Icon(Icons.home_rounded, color: livePrimary),
                ),
                IconButton(
                  tooltip: appText('بحث', 'Search', 'Ara'),
                  onPressed: () => _searchFocusNode.requestFocus(),
                  icon: Icon(Icons.search, color: livePrimary),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: TextField(
                controller: _searchController,
                focusNode: _searchFocusNode,
                textDirection: TextDirection.rtl,
                style: TextStyle(color: liveText),
                onChanged: (value) => setState(() => _searchQuery = value),
                decoration: InputDecoration(
                  hintText: appText('ابحث عن قناة...', 'Search channels...', 'Kanal ara...'),
                  prefixIcon: Icon(Icons.search, color: livePrimary),
                  suffixIcon: _searchQuery.isEmpty ? null : IconButton(onPressed: () { _searchController.clear(); setState(() => _searchQuery = ''); }, icon: Icon(Icons.close, color: liveSecondaryText)),
                  filled: true, fillColor: livePanel,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                ),
              ),
            ),
            if (starting)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: LinearProgressIndicator(color: livePrimary, backgroundColor: livePanel),
              ),
            Expanded(
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onHorizontalDragEnd: (details) {
                        if (!swipeSidebarEnabled) return;
                        final velocity = details.primaryVelocity ?? 0;
                        if (velocity > 250 && !sidebarOpen) setState(() => sidebarOpen = true);
                        if (velocity < -250 && sidebarOpen) setState(() => sidebarOpen = false);
                      },
                      child: Row(
                      textDirection: TextDirection.ltr,
                      children: [
                        Expanded(
                          child: Directionality(
                            textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
                            child: Column(children: [
                              if (selectedPackageId != null)
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          packages.firstWhere((p) => p['id'].toString() == selectedPackageId,
                                            orElse: () => <String, dynamic>{'name': ''})['name']?.toString().replaceAll(RegExp(r'قنوات\s*تلقائية\s*[-:|]?\s*', caseSensitive: false), '').trim() ?? '',
                                          textAlign: TextAlign.right,
                                          style: TextStyle(color: liveText, fontSize: 14, fontWeight: FontWeight.bold),
                                        ),
                                      ),
                                      if (AuthService.isAdmin)
                                        IconButton(
                                          tooltip: appText('ترتيب المحتوى', 'Reorder channels', 'Kanalları sırala'),
                                          visualDensity: VisualDensity.compact,
                                          onPressed: _showChannelReorderDialog,
                                          icon: Icon(Icons.swap_vert, color: livePrimary),
                                        ),
                                    ],
                                  ),
                                ),
                              
                              Expanded(
                                child: loading
                                    ? Center(child: CircularProgressIndicator(color: livePrimary))
                                    : error != null
                                        ? Center(child: Text(error!, style: const TextStyle(color: Colors.redAccent)))
                                        : RefreshIndicator(
                                                color: livePrimary,
                                                backgroundColor: livePanel,
                                                onRefresh: _load,
                                                child: _filteredChannels.isEmpty
                                                    ? ListView(
                                                        physics: const AlwaysScrollableScrollPhysics(),
                                                        children: [
                                                          SizedBox(
                                                            height: 220,
                                                            child: Center(
                                                              child: Text(
                                                                appText('لا توجد قنوات في هذه الباقة', 'No channels in this package', 'Bu pakette kanal yok'),
                                                                style: TextStyle(color: liveSecondaryText),
                                                              ),
                                                            ),
                                                          ),
                                                        ],
                                                      )
                                                    : GridView.builder(
                                                        physics: const AlwaysScrollableScrollPhysics(),
                                                        padding: const EdgeInsets.fromLTRB(8, 6, 8, 16),
                                                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                                                          crossAxisCount: gridColumns,
                                                          crossAxisSpacing: 9,
                                                          mainAxisSpacing: 9,
                                                          childAspectRatio: 0.68,
                                                        ),
                                                        itemCount: _filteredChannels.length,
                                                        itemBuilder: (context, index) => _channelTile(_filteredChannels[index]),
                                                      ),
                              ),
                              ),
                            ]),
                          ),
                        ),
                      ],
                    ),
                    ),
                  ),
                  if (sidebarOpen)
                    Positioned.fill(
                      child: GestureDetector(
                        onTap: () => setState(() => sidebarOpen = false),
                        onHorizontalDragEnd: (details) {
                          if (!swipeSidebarEnabled) return;
                          if ((details.primaryVelocity ?? 0) < -250) setState(() => sidebarOpen = false);
                        },
                        child: Container(color: Colors.black54),
                      ),
                    ),
                  _liveFloatingMenu(),
                  Positioned(
                    left: sidebarOpen
                        ? sidebarWidth + 8
                        : ((MediaQuery.of(context).size.width - sidebarButtonSize) * sidebarButtonX / 100).clamp(0, MediaQuery.of(context).size.width - sidebarButtonSize).toDouble(),
                    top: ((MediaQuery.of(context).size.height - sidebarButtonSize - 150) * sidebarButtonY / 100).clamp(0, MediaQuery.of(context).size.height - sidebarButtonSize - 150).toDouble(),
                    child: SizedBox(
                      width: sidebarButtonSize,
                      height: sidebarButtonSize,
                      child: Material(
                        color: livePrimary,
                        elevation: 7,
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () => setState(() => sidebarOpen = !sidebarOpen),
                          child: Icon(
                            sidebarOpen ? Icons.close : Icons.menu,
                            color: Colors.white,
                            size: (sidebarButtonSize * .48).clamp(16, 26).toDouble(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}



class _HlsQualityVariant {
  final String label;
  final String url;
  final int? height;
  final int? bandwidth;
  final int? serverIndex;
  const _HlsQualityVariant({required this.label, required this.url, this.height, this.bandwidth, this.serverIndex});
}

class ShamTVPlayerPage extends StatefulWidget {
  final String url;
  final String title;
  final List<Map<String, dynamic>> servers;
  final int initialServerIndex;
  final String progressKey;
  final String contentType;
  final String contentId;
  final List<Map<String, dynamic>> episodeQueue;
  final int episodeIndex;
  final List<Map<String, dynamic>> channelQueue;
  final int channelIndex;
  final bool liveTvCinemaMode;
  final List<Map<String, dynamic>> livePackages;
  final Map<String, List<Map<String, dynamic>>> livePackageChannels;
  final String livePackageId;
  final bool embedded;
  final VoidCallback? onClose;
  final Map<String, String> headers;

  const ShamTVPlayerPage({
    super.key,
    required this.url,
    required this.title,
    this.servers = const [],
    this.initialServerIndex = 0,
    this.progressKey = '',
    this.contentType = '',
    this.contentId = '',
    this.episodeQueue = const [],
    this.episodeIndex = -1,
    this.channelQueue = const [],
    this.channelIndex = -1,
    this.liveTvCinemaMode = false,
    this.livePackages = const [],
    this.livePackageChannels = const {},
    this.livePackageId = '',
    this.embedded = false,
    this.onClose,
    this.headers = const {},
  });

  @override
  State<ShamTVPlayerPage> createState() => _ShamTVPlayerPageState();
}

class _ShamTVPlayerPageState extends State<ShamTVPlayerPage> {
  // قائمة سرعات موحدة للوضعين العمودي والأفقي.
  static const List<double> _playbackSpeeds = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0];
  late final Player player;
  late final VideoController controller;
  Timer? controlsTimer;
  String? error;
  bool opening = true;
  String? loadingMessage;
  bool controlsVisible = true;
  bool _welcomeVisible = false;
  bool _welcomeDontShowAgain = false;
  String _welcomeMessage = 'اهلا وسهلا بكم في تطبيق sham flix جميع الافلام والمسلسلات سيرفراتها تعمل باستمرار يرجى الانتظار عشر ثواني لجلب احدث سيرفر للمشاهدة';
  static const String _welcomeDismissedKey = 'shamtv_player_welcome_dismissed';
  bool seeking = false;
  double seekValue = 0;
  bool landscape = true;
  bool controlsLocked = false;
  int videoFitMode = 0; // 0: احتواء، 1: ملء مع قص، 2: تمديد.
  int? _adminChannelFitMode; // null/ -1: السماح للمستخدم، وإلا وضع مفروض من الإدارة.
  late int currentServerIndex;
  late List<Map<String, dynamic>> _runtimeServers;
  late int _currentChannelIndex;
  late List<Map<String, dynamic>> _liveChannelQueue;
  late List<Map<String, dynamic>> _livePackages;
  late Map<String, List<Map<String, dynamic>>> _livePackageChannels;
  late String _selectedLivePackageId;
  String _currentChannelTitle = '';
  String _currentChannelId = '';
  List<Map<String, dynamic>> _channelOverlayItems = [];
  bool _channelListVisible = false;
  double _channelListWidth = 300;
  double _channelListHeightFactor = 0.88;
  double _channelListFontSize = 14;
  double _channelListOpacity = 0.95;
  final Set<String> _favoriteLiveChannelIds = <String>{};
  final Set<String> _hiddenLiveChannelIds = <String>{};
  final Set<String> _hiddenLivePackageIds = <String>{};
  String _channelSearchQuery = '';
  final Set<int> _failedServers = <int>{};
  bool _failoverInProgress = false;
  bool _playbackErrorPending = false;
  bool _preferredServerSavedForPlayback = false;
  bool _sourceRefreshAttempted = false;
  final Set<String> _serverHealthCheckedKeys = <String>{};
  String? _embedFallbackUrl;
  String? _embedFallbackName;
  StreamSubscription<Duration>? _positionSubscription;
  int _lastSavedSecond = -1;
  String? _currentPlaybackUrl;
  String? _qualityMasterUrl;
  List<_HlsQualityVariant> _qualityVariants = const [];
  _HlsQualityVariant? _selectedQualityVariant;
  int _qualityMasterServerIndex = -1;
  bool _qualityLoading = false;
  StreamSubscription<Tracks>? _tracksSubscription;
  List<VideoTrack> _dashQualityTracks = const [];

  String get _settingsPrefix =>
      ShamTVLocalStore.playerPrefix(widget.progressKey, widget.title);

  @override
  void initState() {
    super.initState();
    _runtimeServers = widget.servers.map((server) => Map<String, dynamic>.from(server)).toList();
    _currentChannelIndex = widget.channelIndex;
    _liveChannelQueue = widget.channelQueue.map((e) => Map<String, dynamic>.from(e)).toList();
    _livePackages = widget.livePackages.map((e) => Map<String, dynamic>.from(e)).toList();
    _livePackageChannels = widget.livePackageChannels.map((key, value) => MapEntry(key, value.map((e) => Map<String, dynamic>.from(e)).toList()));
    _selectedLivePackageId = widget.livePackageId;
    _currentChannelTitle = widget.title;
    _currentChannelId = widget.contentType == 'channel' ? widget.contentId : '';
    currentServerIndex = _runtimeServers.isEmpty
        ? 0
        : widget.initialServerIndex.clamp(0, _runtimeServers.length - 1).toInt();
    player = Player();
    controller = VideoController(player);
    landscape = !widget.embedded;
    if (widget.liveTvCinemaMode) {
      _channelListVisible = true;
      videoFitMode = 2;
    }
    if ((widget.contentType == 'movie' || widget.contentType == 'episode') &&
        !StreamSourceDetector.isDirectMediaUrl(widget.url)) {
      _embedFallbackUrl = widget.url;
      _embedFallbackName = 'صفحة المصدر الأصلية';
    }
    if (!widget.embedded) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      _setLandscape(true);
    }
    player.stream.error.listen(_handlePlaybackError);
    _positionSubscription = player.stream.position.listen(_saveProgressAtPosition);
    _tracksSubscription = player.stream.tracks.listen(_handleDashTracks);
    unawaited(_loadPlaybackWelcome());
    unawaited(_loadChannelListSettings());
    unawaited(_loadLiveFavorites());
    unawaited(_loadLiveHiddenItems());
    if (widget.contentType == 'channel') unawaited(_loadCurrentChannelOverlay());
    _open();
  }


  Future<void> _loadCurrentChannelOverlay() async {
    final channelId = _currentChannelId;
    if (channelId.isEmpty) return;
    final items = await TvChannelOverlayService.load(channelId);
    if (!mounted || channelId != _currentChannelId) return;
    setState(() => _channelOverlayItems = items);
  }

  Future<void> _editCurrentChannelOverlay() async {
    if (!AuthService.isAdmin || _currentChannelId.isEmpty) return;
    final saved = await Navigator.of(context).push<bool>(
      PageRouteBuilder<bool>(
        opaque: false,
        barrierColor: Colors.transparent,
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (_, __, ___) => TvChannelOverlayEditorPage(
          channelId: _currentChannelId,
          channelTitle: _currentChannelTitle,
          channelIsPublished: _currentChannelIndex >= 0 &&
              _currentChannelIndex < _liveChannelQueue.length &&
              _liveChannelQueue[_currentChannelIndex]['is_published'] == true,
          onChannelPublicationChanged: () => channelRefreshNotifier.value++,
        ),
      ),
    );
    if (saved == true) await _loadCurrentChannelOverlay();
  }

  String get _liveFavoritesKey => 'shamtv_live_favorites_${AuthService.client.auth.currentUser?.id ?? 'guest'}';

  Future<void> _loadLiveHiddenItems() async {
    try {
      final row = await AuthService.client.from('app_settings').select('setting_value')
          .eq('setting_key', 'live_tv_hidden_items').maybeSingle();
      final value = row?['setting_value'];
      if (!mounted || value is! Map) return;
      setState(() {
        _hiddenLivePackageIds
          ..clear()
          ..addAll((value['packages'] as List? ?? const []).map((e) => e.toString()));
        _hiddenLiveChannelIds
          ..clear()
          ..addAll((value['channels'] as List? ?? const []).map((e) => e.toString()));
      });
      if (!AuthService.isAdmin && _hiddenLivePackageIds.contains(_selectedLivePackageId)) {
        for (final package in _livePackages) {
          final packageId = valueOf(package['id']);
          if (_hiddenLivePackageIds.contains(packageId)) continue;
          final visibleChannels = (_livePackageChannels[packageId] ?? const <Map<String, dynamic>>[])
              .where((channel) => !_hiddenLiveChannelIds.contains(valueOf(channel['id'])))
              .toList();
          if (visibleChannels.isEmpty) continue;
          setState(() {
            _selectedLivePackageId = packageId;
            _liveChannelQueue = visibleChannels.map((e) => Map<String, dynamic>.from(e)).toList();
          });
          for (var attempt = 0; attempt < 60 && mounted && opening; attempt++) {
            await Future.delayed(const Duration(milliseconds: 500));
          }
          if (!mounted) return;
          await _selectChannelInPlayer(0);
          break;
        }
      }
    } catch (_) {}
  }

  Future<void> _saveLiveHiddenItems() async {
    await AuthService.client.from('app_settings').upsert({
      'setting_key': 'live_tv_hidden_items',
      'setting_value': {
        'packages': _hiddenLivePackageIds.toList(),
        'channels': _hiddenLiveChannelIds.toList(),
      },
    }, onConflict: 'setting_key');
  }

  Future<void> _toggleLiveChannelHidden(Map<String, dynamic> channel) async {
    final id = valueOf(channel['id']);
    setState(() {
      if (!_hiddenLiveChannelIds.add(id)) _hiddenLiveChannelIds.remove(id);
    });
    try { await _saveLiveHiddenItems(); _message(_hiddenLiveChannelIds.contains(id) ? 'تم إخفاء القناة عن المستخدمين' : 'تم إظهار القناة للمستخدمين'); }
    catch (e) { _message('تعذر حفظ حالة إخفاء القناة: $e'); }
  }

  Future<void> _toggleLivePackageHidden(Map<String, dynamic> package) async {
    final id = valueOf(package['id']);
    setState(() {
      if (!_hiddenLivePackageIds.add(id)) _hiddenLivePackageIds.remove(id);
    });
    try { await _saveLiveHiddenItems(); _message(_hiddenLivePackageIds.contains(id) ? 'تم إخفاء الباقة عن المستخدمين' : 'تم إظهار الباقة للمستخدمين'); }
    catch (e) { _message('تعذر حفظ حالة إخفاء الباقة: $e'); }
  }

  Future<void> _loadLiveFavorites() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_liveFavoritesKey) ?? const <String>[];
      if (!mounted) return;
      setState(() {
        _favoriteLiveChannelIds
          ..clear()
          ..addAll(saved);
      });
    } catch (_) {}
  }

  Future<void> _toggleLiveFavorite(Map<String, dynamic> channel) async {
    final id = valueOf(channel['id']).trim();
    if (id.isEmpty) return;
    final added = !_favoriteLiveChannelIds.contains(id);
    setState(() {
      if (added) {
        _favoriteLiveChannelIds.add(id);
      } else {
        _favoriteLiveChannelIds.remove(id);
      }
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_liveFavoritesKey, _favoriteLiveChannelIds.toList());
    } catch (_) {
      _message('تعذر حفظ المفضلة على هذا الجهاز');
    }
  }

  List<Map<String, dynamic>> get _visibleLiveChannels {
    final query = _channelSearchQuery.trim().toLowerCase();
    final allChannels = _livePackageChannels.entries.expand((entry) =>
        entry.value.map((channel) =>
            <String, dynamic>{...channel, '_live_package_id': entry.key})).toList();
    final source = query.isEmpty
        ? <Map<String, dynamic>>[
            ...allChannels.where((channel) =>
                _favoriteLiveChannelIds.contains(valueOf(channel['id']))),
            ..._liveChannelQueue,
          ]
        : allChannels;
    final seen = <String>{};
    final items = source.where((channel) {
      final id = valueOf(channel['id']);
      if (!seen.add(id)) return false;
      final packageId = valueOf(channel['_live_package_id'], _selectedLivePackageId);
      if (!AuthService.isAdmin &&
          (_hiddenLiveChannelIds.contains(id) || _hiddenLivePackageIds.contains(packageId))) return false;
      if (query.isEmpty) return true;
      return valueOf(channel['name']).toLowerCase().contains(query);
    }).toList();
    items.sort((a, b) {
      final aFav = _favoriteLiveChannelIds.contains(valueOf(a['id']));
      final bFav = _favoriteLiveChannelIds.contains(valueOf(b['id']));
      return aFav == bFav ? 0 : (aFav ? -1 : 1);
    });
    return items;
  }

  Future<void> _selectLiveChannelFromList(Map<String, dynamic> channel) async {
    final packageId = valueOf(channel['_live_package_id'], _selectedLivePackageId);
    if (packageId != _selectedLivePackageId) {
      final channels = _livePackageChannels[packageId] ?? const <Map<String, dynamic>>[];
      setState(() {
        _selectedLivePackageId = packageId;
        _liveChannelQueue = channels.map((e) => Map<String, dynamic>.from(e)).toList();
      });
    }
    final index = _liveChannelQueue.indexWhere((item) => valueOf(item['id']) == valueOf(channel['id']));
    if (index >= 0) await _selectChannelInPlayer(index);
  }

  Future<void> _showLiveChannelActionsFromList(Map<String, dynamic> channel) async {
    final packageId = valueOf(channel['_live_package_id'], _selectedLivePackageId);
    if (packageId != _selectedLivePackageId) {
      final channels = _livePackageChannels[packageId] ?? const <Map<String, dynamic>>[];
      setState(() {
        _selectedLivePackageId = packageId;
        _liveChannelQueue = channels.map((e) => Map<String, dynamic>.from(e)).toList();
      });
    }
    final index = _liveChannelQueue.indexWhere((item) => valueOf(item['id']) == valueOf(channel['id']));
    if (index >= 0) await _showLiveChannelActions(index);
  }

  Future<void> _loadChannelListSettings() async {
    try {
      final row = await AuthService.client
          .from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'player_channel_list')
          .maybeSingle()
          .timeout(const Duration(seconds: 5));
      final value = row?['setting_value'];
      if (value is Map && mounted) {
        setState(() {
          _channelListWidth = (double.tryParse(value['width']?.toString() ?? '') ?? 300).clamp(220, 420).toDouble();
          _channelListHeightFactor = (double.tryParse(value['height_factor']?.toString() ?? '') ?? 0.88).clamp(0.55, 0.95).toDouble();
          _channelListFontSize = (double.tryParse(value['font_size']?.toString() ?? '') ?? 14).clamp(11, 22).toDouble();
          _channelListOpacity = (double.tryParse(value['opacity']?.toString() ?? '') ?? 0.95).clamp(0.20, 1).toDouble();
        });
      }
    } catch (_) {
      // Keep safe defaults if the shared settings cannot be loaded.
    }
  }

  Future<void> _loadPlaybackWelcome() async {
    if (widget.contentType != 'movie' && widget.contentType != 'episode') return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_welcomeDismissedKey) == true || !mounted) return;

      var enabled = true;
      try {
        final row = await AuthService.client
            .from('app_settings')
            .select('setting_value')
            .eq('setting_key', 'player_welcome')
            .maybeSingle()
            .timeout(const Duration(seconds: 4));
        final value = row?['setting_value'];
        if (value is Map) {
          enabled = value['enabled'] != false;
          final message = value['message']?.toString().trim() ?? '';
          if (message.isNotEmpty) _welcomeMessage = message;
        }
      } catch (_) {
        // Keep the built-in welcome text if the settings service is unavailable.
      }
      if (mounted && enabled && prefs.getBool(_welcomeDismissedKey) != true) {
        setState(() => _welcomeVisible = true);
      }
    } catch (_) {
      // A local preferences failure must never interrupt video playback.
    }
  }

  Future<void> _closePlaybackWelcome() async {
    final dontShowAgain = _welcomeDontShowAgain;
    if (mounted) setState(() => _welcomeVisible = false);
    if (dontShowAgain) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_welcomeDismissedKey, true);
      } catch (_) {}
    }
  }

  Future<void> _setLandscape(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    final landscapeOnly = prefs.getBool('shamtv_force_landscape') ?? false;
    final shouldUseLandscape = landscapeOnly || value;
    landscape = shouldUseLandscape;
    await SystemChrome.setPreferredOrientations(
      shouldUseLandscape
          ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
          : const [
              DeviceOrientation.portraitUp,
              DeviceOrientation.portraitDown,
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ],
    );
  }

  Map<String, String> _headersForServer([int? serverIndex, String? requestUrl]) {
    final result = serverIndex == null ? Map<String, String>.from(widget.headers) : <String, String>{};
    final index = serverIndex ?? currentServerIndex;
    if (index >= 0 && index < _runtimeServers.length) {
      final server = _runtimeServers[index];
      final rawHeaders = server['request_headers'];
      if (rawHeaders is Map) {
        for (final entry in rawHeaders.entries) {
          final key = entry.key.toString();
          final value = entry.value?.toString() ?? '';
          if (value.isNotEmpty &&
              !RegExp(r'^(host|content-length|connection|cookie|proxy-|origin|forwarded|x-forwarded-)', caseSensitive: false).hasMatch(key) &&
              !result.keys.any((existing) => existing.toLowerCase() == key.toLowerCase())) {
            result[key] = value;
          }
        }
      }
      final userAgent = valueOf(server['user_agent']).trim();
      final referer = valueOf(server['referer']).trim();
      final origin = valueOf(server['origin']).trim();
      final cookie = valueOf(server['cookie']).trim();
      if (userAgent.isNotEmpty && !result.keys.any((key) => key.toLowerCase() == 'user-agent')) {
        result['User-Agent'] = userAgent;
      }
      if (referer.isNotEmpty && !result.keys.any((key) => key.toLowerCase() == 'referer')) {
        result['Referer'] = referer;
      }
      if (origin.isNotEmpty && !result.keys.any((key) => key.toLowerCase() == 'origin')) {
        result['Origin'] = origin;
      }
      if (cookie.isNotEmpty && !result.keys.any((key) => key.toLowerCase() == 'cookie')) {
        result['Cookie'] = cookie;
      }
    }
    final requestUri = Uri.tryParse((requestUrl ?? '').trim());
    final isGoostonePhp = requestUri != null &&
        requestUri.host.toLowerCase() == 'goostone26.optikl.ink' &&
        requestUri.path.toLowerCase().endsWith('/main.php');
    if (isGoostonePhp) {
      void setIfMissing(String name, String value) {
        if (!result.keys.any((key) => key.toLowerCase() == name.toLowerCase())) {
          result[name] = value;
        }
      }
      // Reproduce the request headers already proven to work with the external player.
      setIfMissing('User-Agent',
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36');
      setIfMissing('Referer', 'https://www.w2.maziikaaaaa.shop/');
      setIfMissing('Origin', 'https://www.w2.maziikaaaaa.shop');
      setIfMissing('sec-ch-ua',
          '"Not/A)Brand";v="99", "Google Chrome";v="136", "Chromium";v="136"');
      setIfMissing('Sec-Fetch-Site', 'cross-site');
      setIfMissing('Sec-Fetch-Mode', 'cors');
      setIfMissing('Sec-Fetch-Dest', 'empty');
    }
    return result;
  }

  bool get _isDashPlayback {
    final rawUrl = _qualityMasterUrl ?? _currentPlaybackUrl ?? widget.url;
    final uri = Uri.tryParse(rawUrl);
    return uri != null && uri.path.toLowerCase().endsWith('.mpd');
  }

  void _handleDashTracks(Tracks tracks) {
    if (!mounted) return;
    if (!_isDashPlayback) {
      if (_dashQualityTracks.isNotEmpty) {
        setState(() => _dashQualityTracks = const []);
      }
      return;
    }
    final available = tracks.video.where((track) {
      final id = track.id.toLowerCase();
      return id != 'auto' && id != 'no' &&
          (track.h != null || (track.title ?? '').trim().isNotEmpty || track.bitrate != null);
    }).toList();
    setState(() => _dashQualityTracks = available);
  }

  String _dashQualityLabel(VideoTrack track) {
    if (track.h != null && track.h! > 0) return '${track.h}p';
    final title = (track.title ?? '').trim();
    if (title.isNotEmpty) return title;
    if (track.bitrate != null && track.bitrate! > 0) {
      return '${(track.bitrate! / 1000).round()} kbps';
    }
    return 'مسار ${track.id}';
  }

  Future<void> _pickDashQuality() async {
    final tracks = _dashQualityTracks;
    if (tracks.length < 2) return;
    final selected = await showModalBottomSheet<Object?>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => SafeArea(
        child: Container(
          margin: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: const Color(0xF2171717), borderRadius: BorderRadius.circular(14)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Text('جودة البث', style: TextStyle(color: AppTheme.color('player_button'), fontWeight: FontWeight.bold, fontSize: 15)),
              ),
              ListTile(
                dense: true,
                title: Text(appText('تلقائي', 'Auto', 'Otomatik'), textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white)),
                trailing: player.state.track.video.id == 'auto' ? Icon(Icons.check_circle, color: AppTheme.color('player_button')) : null,
                onTap: () => Navigator.pop(sheetContext, 'auto'),
              ),
              for (final track in tracks)
                ListTile(
                  dense: true,
                  title: Text(_dashQualityLabel(track), textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white)),
                  trailing: player.state.track.video.id == track.id ? Icon(Icons.check_circle, color: AppTheme.color('player_button')) : null,
                  onTap: () => Navigator.pop(sheetContext, track),
                ),
            ],
          ),
        ),
      ),
    );
    if (selected == null) return;
    try {
      if (selected == 'auto') {
        await player.setVideoTrack(VideoTrack.auto());
      } else if (selected is VideoTrack) {
        await player.setVideoTrack(selected);
      }
      if (mounted) setState(() {});
      _showControls();
    } catch (_) {
      _message('تعذر تغيير جودة بث DASH');
    }
  }

  Future<void> _pickQuality() async {
    if (_qualityVariants.length > 1) {
      await _pickHlsQuality();
    } else if (_dashQualityTracks.length > 1) {
      await _pickDashQuality();
    }
  }

  Future<String> _resolveDynamicChannelUrl(String rawUrl) async {
    final initialUri = Uri.tryParse(rawUrl.trim());
    if (initialUri == null || !['http', 'https'].contains(initialUri.scheme)) {
      return rawUrl;
    }
    // The PHP endpoint is the playback URL. A preliminary Dart GET can receive
    // its static poster response instead of the actual media-player request.
    if (initialUri.host.toLowerCase() == 'goostone26.optikl.ink' &&
        initialUri.path.toLowerCase().endsWith('/main.php')) {
      return rawUrl;
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    final visited = <String>{};

    bool isHttpUri(String value) {
      final uri = Uri.tryParse(value);
      return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
    }

    int candidateRank(String value) {
      final path = Uri.tryParse(value)?.path.toLowerCase() ?? '';
      if (path.endsWith('.m3u8')) return 0;
      if (path.endsWith('.mpd')) return 1;
      if (path.endsWith('.json')) return 2;
      if (path.endsWith('.php')) return 3;
      if (path.endsWith('.mp4') || path.endsWith('.ts')) return 4;
      return 5;
    }

    Future<String> inspect(Uri uri, int depth) async {
      final key = uri.toString();
      if (depth > 4 || !visited.add(key)) return key;

      final request = await client.getUrl(uri).timeout(const Duration(seconds: 12));
      for (final entry in _headersForServer().entries) {
        request.headers.set(entry.key, entry.value);
      }
      request.headers.set(HttpHeaders.acceptHeader,
          'application/vnd.apple.mpegurl, application/x-mpegURL, application/json, text/plain, text/html, */*');
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-131071');

      final response = await request.close().timeout(const Duration(seconds: 15));
      if (response.statusCode < 200 || response.statusCode >= 400) {
        await response.drain<void>();
        debugPrint('ShamTV channel resolver: HTTP ${response.statusCode} for $uri');
        return key;
      }

      var finalUri = uri;
      for (final redirect in response.redirects) {
        finalUri = finalUri.resolveUri(redirect.location);
      }
      final contentType = response.headers.contentType?.mimeType.toLowerCase() ?? '';
      final bytes = <int>[];
      final iterator = StreamIterator<List<int>>(response);
      try {
        while (bytes.length < 131072 && await iterator.moveNext()) {
          final chunk = iterator.current;
          final remaining = 131072 - bytes.length;
          bytes.addAll(chunk.length > remaining ? chunk.take(remaining) : chunk);
        }
      } finally {
        await iterator.cancel();
      }
      final body = utf8.decode(bytes, allowMalformed: true).trim();
      debugPrint('ShamTV channel resolver: ${response.statusCode} $contentType ${finalUri.path} (${bytes.length} bytes)');

      if (body.startsWith('#EXTM3U')) return finalUri.toString();

      final candidates = <String>{};
      void collect(dynamic value) {
        if (value is Map) {
          for (final entry in value.entries) {
            collect(entry.value);
          }
        } else if (value is List) {
          for (final item in value) {
            collect(item);
          }
        } else if (value is String) {
          final text = value.trim();
          if (isHttpUri(text)) {
            candidates.add(text);
          } else if (text.startsWith('/') || text.startsWith('./') || text.startsWith('../')) {
            candidates.add(finalUri.resolve(text).toString());
          }
        }
      }

      var parsedJson = false;
      try {
        collect(jsonDecode(body));
        parsedJson = true;
      } catch (_) {}

      if (!parsedJson && body.isNotEmpty) {
        final absolutePattern = RegExp(r'''https?://[^\s"'<>]+''', caseSensitive: false);
        final sourcePattern = RegExp(r'''(?:src|file|url|playlist|source)\s*[:=]\s*["']([^"']+)["']''', caseSensitive: false);
        for (final match in absolutePattern.allMatches(body)) {
          candidates.add(match.group(0)!);
        }
        for (final match in sourcePattern.allMatches(body)) {
          final value = match.group(1)!.trim();
          if (isHttpUri(value)) {
            candidates.add(value);
          } else if (value.startsWith('/')) {
            candidates.add(finalUri.resolve(value).toString());
          }
        }
        if (candidates.isEmpty && isHttpUri(body)) candidates.add(body);
      }

      if (candidates.isEmpty) return finalUri.toString();

      final ordered = candidates.toList()
        ..sort((a, b) => candidateRank(a).compareTo(candidateRank(b)));
      for (final candidate in ordered) {
        final candidateUri = Uri.tryParse(candidate);
        if (candidateUri == null || !['http', 'https'].contains(candidateUri.scheme)) continue;
        final path = candidateUri.path.toLowerCase();
        final looksLikeManifestOrMedia = RegExp(
          r'\.(m3u8|mpd|mp4|mkv|m4v|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|php|json)$',
        ).hasMatch(path);
        if (!looksLikeManifestOrMedia && depth > 0) continue;
        final resolved = await inspect(candidateUri, depth + 1);
        if (resolved.isNotEmpty) return resolved;
      }
      return finalUri.toString();
    }

    try {
      return await inspect(initialUri, 0);
    } catch (error) {
      debugPrint('ShamTV channel resolver failed: $error');
      return rawUrl;
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> _prepareChannelServerUrl(String rawUrl, int serverIndex) async {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || !{'http', 'https'}.contains(uri.scheme.toLowerCase())) {
      return null;
    }

    // First follow dynamic watch/redirect pages using the selected server's headers.
    final resolved = await _resolveDynamicChannelUrl(rawUrl.trim());
    final resolvedUri = Uri.tryParse(resolved);
    if (resolvedUri == null || !{'http', 'https'}.contains(resolvedUri.scheme.toLowerCase())) {
      return null;
    }

    final headers = _headersForServer(serverIndex, resolved);
    // Some live providers return a real HLS manifest from extensionless/PHP URLs.
    final playlist = await StreamSourceDetector.probeHlsPlaylistUrl(
      resolved,
      headers: headers,
    );
    if (playlist != null) return playlist;

    if (StreamSourceDetector.isDirectMediaUrl(resolved)) return resolved;
    return null;
  }

  Future<void> _open([String? url]) async {
    try {
      _currentPlaybackUrl = url ?? widget.url;
      if (widget.contentType == 'channel') {
        final prepared = await _prepareChannelServerUrl(_currentPlaybackUrl!, currentServerIndex);
        _currentPlaybackUrl = prepared ?? await _resolveDynamicChannelUrl(_currentPlaybackUrl!);
      }
      _qualityMasterUrl = _currentPlaybackUrl;
      _qualityMasterServerIndex = currentServerIndex;
      _selectedQualityVariant = null;
      _qualityVariants = const [];
      if (widget.contentType == 'channel') {
        try {
          final row = await AuthService.client
              .from('app_settings')
              .select('setting_value')
              .eq('setting_key', 'player_channel_fit')
              .maybeSingle()
              .timeout(const Duration(seconds: 5));
          final value = row?['setting_value'];
          final mode = value is Map ? value['mode']?.toString() : null;
          _adminChannelFitMode = mode == 'contain'
              ? 0
              : mode == 'cover'
                  ? 1
                  : mode == 'fill'
                      ? 2
                      : -1;
        } catch (_) {
          _adminChannelFitMode = -1;
        }
      }
      _preferredServerSavedForPlayback = false;
      await player.open(Media(_currentPlaybackUrl!, httpHeaders: _headersForServer(null, _currentPlaybackUrl))).timeout(const Duration(seconds: 20));
      if (widget.contentType == 'movie' || widget.contentType == 'episode') {
        await _waitForPlaybackStart();
      }
      if (!mounted) return;
      await _savePreferredServer();
      final prefs = await SharedPreferences.getInstance();
      final savedRate = prefs.getDouble('${_settingsPrefix}_rate') ?? 1.0;
      final savedFit = prefs.getInt('${_settingsPrefix}_fit') ?? (widget.contentType == 'channel' ? 2 : 0);
      if (_playbackSpeeds.contains(savedRate)) await player.setRate(savedRate);
      if (mounted) setState(() {
        videoFitMode = widget.contentType == 'channel' &&
                _adminChannelFitMode != null && _adminChannelFitMode! >= 0
            ? _adminChannelFitMode!
            : savedFit.clamp(0, 2).toInt();
        opening = false;
        error = null;
      });
      await _restorePlaybackPosition(prefs);
      await _restoreTrackPreferences(prefs);
      if (mounted) _showControls();
      unawaited(_loadHlsQualityVariants());
    } catch (e) {
      _handlePlaybackError('تعذر تشغيل هذا الرابط: $e');
    }
  }

  Map<String, String> _parseHlsAttributes(String raw) {
    final result = <String, String>{};
    final pattern = RegExp(r'([A-Z0-9-]+)=("(?:[^"]*)"|[^,]*)', caseSensitive: false);
    for (final match in pattern.allMatches(raw)) {
      result[match.group(1)!.toUpperCase()] = (match.group(2) ?? '').replaceAll('"', '').trim();
    }
    return result;
  }

  Future<void> _loadHlsQualityVariants() async {
    final masterUrl = _qualityMasterUrl ?? _currentPlaybackUrl ?? widget.url;
    final uri = Uri.tryParse(masterUrl);
    if (uri == null || !uri.hasScheme || !uri.path.toLowerCase().endsWith('.m3u8')) {
      if (mounted) setState(() => _qualityVariants = const []);
      return;
    }
    if (mounted) setState(() => _qualityLoading = true);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client.getUrl(uri).timeout(const Duration(seconds: 8));
      for (final entry in _headersForServer().entries) {
        request.headers.set(entry.key, entry.value);
      }
      request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.apple.mpegurl,application/x-mpegURL,*/*');
      final response = await request.close().timeout(const Duration(seconds: 8));
      if (response.statusCode < 200 || response.statusCode >= 300 ||
          response.contentLength > 2 * 1024 * 1024) return;
      final baseUri = response.redirects.isNotEmpty ? response.redirects.last.location : uri;
      final body = await response.transform(utf8.decoder).join();
      if (body.length > 2 * 1024 * 1024) return;
      final variants = <_HlsQualityVariant>[];
      Map<String, String>? pending;
      for (final rawLine in body.split(RegExp(r'\r?\n'))) {
        final line = rawLine.trim();
        if (line.isEmpty) continue;
        if (line.startsWith('#EXT-X-STREAM-INF:')) {
          pending = _parseHlsAttributes(line.substring('#EXT-X-STREAM-INF:'.length));
          continue;
        }
        if (pending == null || line.startsWith('#')) continue;
        var variantUri = baseUri.resolve(line);
        if (!{'http', 'https'}.contains(variantUri.scheme)) { pending = null; continue; }
        if (variantUri.host == baseUri.host && !variantUri.hasQuery && baseUri.hasQuery) {
          variantUri = variantUri.replace(queryParameters: baseUri.queryParameters);
        }
        final resolution = pending['RESOLUTION'] ?? '';
        final height = int.tryParse(resolution.split('x').last);
        final bandwidth = int.tryParse(pending['AVERAGE-BANDWIDTH'] ?? pending['BANDWIDTH'] ?? '');
        final label = height != null ? '${height}p' :
            bandwidth != null ? '${(bandwidth / 1000000).toStringAsFixed(1)} Mbps' :
            'جودة ${variants.length + 1}';
        variants.add(_HlsQualityVariant(label: label, url: variantUri.toString(), height: height, bandwidth: bandwidth));
        pending = null;
      }
      final unique = <String, _HlsQualityVariant>{};
      for (final variant in variants) {
        final key = variant.height != null ? 'h:${variant.height}' :
            variant.bandwidth != null ? 'b:${variant.bandwidth}' : variant.url;
        unique.putIfAbsent(key, () => variant);
      }
      final result = unique.values.toList();
      final currentSourceId = currentServerIndex >= 0 && currentServerIndex < _runtimeServers.length
          ? valueOf(_runtimeServers[currentServerIndex]['source_id']).trim()
          : '';
      if (currentSourceId.isNotEmpty) {
        final sourceVariants = <_HlsQualityVariant>[];
        for (int index = 0; index < _runtimeServers.length; index++) {
          final server = _runtimeServers[index];
          if (valueOf(server['source_id']).trim() != currentSourceId) continue;
          final streamUrl = valueOf(server['stream_url']).trim();
          if (!StreamSourceDetector.isDirectMediaUrl(streamUrl)) continue;
          final rawName = valueOf(server['server_name']).toUpperCase();
          final match = RegExp(r'\b(8K|4K|FHD|HD|SD|[0-9]{3,4}P)\b').firstMatch(rawName);
          if (match == null) continue;
          final rawQuality = match.group(1)!;
          final height = rawQuality == '8K' ? 4320 :
              rawQuality == '4K' ? 2160 :
              rawQuality == 'FHD' ? 1080 :
              rawQuality == 'HD' ? 720 :
              rawQuality == 'SD' ? 480 :
              int.tryParse(rawQuality.replaceAll('P', ''));
          if (height == null) continue;
          final label = '${height}p';
          if (!result.any((item) => item.label == label)) {
            sourceVariants.add(_HlsQualityVariant(
              label: label, url: streamUrl, height: height, serverIndex: index,
            ));
          }
        }
        final allQualityLabels = <String>{
          ...result.map((item) => item.label),
          ...sourceVariants.map((item) => item.label),
        };
        if (allQualityLabels.length > 1) {
          if (result.isEmpty) {
            for (final candidate in sourceVariants) {
              if (candidate.serverIndex == currentServerIndex) {
                if (mounted) setState(() => _selectedQualityVariant = candidate);
                break;
              }
            }
          }
          result.addAll(sourceVariants);
        }
      }
      final ordered = result..sort((a, b) {
        final byHeight = (b.height ?? 0).compareTo(a.height ?? 0);
        return byHeight != 0 ? byHeight : (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0);
      });
      if (mounted) setState(() => _qualityVariants = ordered);
    } catch (_) {
      if (mounted) setState(() => _qualityVariants = const []);
    } finally {
      client.close(force: true);
      if (mounted) setState(() => _qualityLoading = false);
    }
  }

  Future<void> _changeHlsQuality(_HlsQualityVariant? variant) async {
    final targetUrl = variant?.url ?? _qualityMasterUrl ?? widget.url;
    final targetServerIndex = variant?.serverIndex ?? _qualityMasterServerIndex;
    final previousUrl = _currentPlaybackUrl ?? widget.url;
    final previousServerIndex = currentServerIndex;
    final previousVariant = _selectedQualityVariant;
    if (targetUrl == previousUrl && targetServerIndex == previousServerIndex) {
      if (mounted) setState(() => _selectedQualityVariant = variant);
      return;
    }
    final savedPosition = player.state.position;
    if (mounted) setState(() {
      opening = true;
      _selectedQualityVariant = variant;
      if (targetServerIndex >= 0 && targetServerIndex < _runtimeServers.length) {
        currentServerIndex = targetServerIndex;
      }
    });
    try {
      final headers = targetServerIndex >= 0 && targetServerIndex < _runtimeServers.length
          ? _headersForServer(targetServerIndex) : _headersForServer();
      await player.open(Media(targetUrl, httpHeaders: headers)).timeout(const Duration(seconds: 20));
      _currentPlaybackUrl = targetUrl;
      await _savePreferredServer();
      for (int attempt = 0; attempt < 8 && player.state.duration <= Duration.zero; attempt++) {
        await Future.delayed(const Duration(milliseconds: 250));
      }
      final duration = player.state.duration;
      if (savedPosition > Duration.zero && duration > Duration.zero &&
          savedPosition < duration - const Duration(seconds: 3)) await player.seek(savedPosition);
      if (mounted) setState(() => opening = false);
      _showControls();
    } catch (_) {
      _currentPlaybackUrl = previousUrl;
      if (mounted) setState(() {
        currentServerIndex = previousServerIndex;
        _selectedQualityVariant = previousVariant;
      });
      try {
        final headers = previousServerIndex >= 0 && previousServerIndex < _runtimeServers.length
            ? _headersForServer(previousServerIndex) : _headersForServer();
        await player.open(Media(previousUrl, httpHeaders: headers)).timeout(const Duration(seconds: 20));
      } catch (_) {}
      if (mounted) setState(() => opening = false);
      _message('تعذر تغيير جودة البث');
    }
  }

  Future<void> _pickHlsQuality() async {
    if (_qualityVariants.length < 2 || _qualityLoading) return;
    final selected = await showModalBottomSheet<Object?>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => SafeArea(
        child: Container(
          margin: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: const Color(0xF2171717), borderRadius: BorderRadius.circular(14)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Text('جودة البث', style: TextStyle(color: AppTheme.color('player_button'), fontWeight: FontWeight.bold, fontSize: 15)),
              ),
              ListTile(
                dense: true,
                title: Text(appText('افتراضي المصدر', 'Source default', 'Kaynak varsayılanı'),
                  textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
                trailing: _selectedQualityVariant == null ? Icon(Icons.check_circle, color: AppTheme.color('player_button')) : null,
                onTap: () => Navigator.pop(sheetContext, 'auto'),
              ),
              for (final quality in _qualityVariants)
                ListTile(
                  dense: true,
                  title: Text(quality.label, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
                  trailing: _selectedQualityVariant?.url == quality.url ? Icon(Icons.check_circle, color: AppTheme.color('player_button')) : null,
                  onTap: () => Navigator.pop(sheetContext, quality),
                ),
            ],
          ),
        ),
      ),
    );
    if (selected == null) return;
    if (selected == 'auto') {
      await _changeHlsQuality(null);
      return;
    }
    if (selected is _HlsQualityVariant) await _changeHlsQuality(selected);
  }

  Future<void> _savePreferredServer() async {
    if (_runtimeServers.isEmpty || currentServerIndex < 0 || currentServerIndex >= _runtimeServers.length || widget.progressKey.isEmpty) return;
    final server = _runtimeServers[currentServerIndex];
    final key = valueOf(server['id'] ?? server['server_name']);
    if (key.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('shamtv_preferred_server_${widget.progressKey}', key);
    _preferredServerSavedForPlayback = true;
  }

  Future<void> _restorePlaybackPosition(SharedPreferences prefs) async {
    final savedMs = prefs.getInt('${_settingsPrefix}_position') ?? 0;
    var duration = player.state.duration;
    for (int attempt = 0; attempt < 8 && duration <= Duration.zero; attempt++) {
      await Future.delayed(const Duration(milliseconds: 250));
      duration = player.state.duration;
    }
    if (savedMs > 10000 && duration > Duration.zero &&
        savedMs < duration.inMilliseconds - 15000) {
      await player.seek(Duration(milliseconds: savedMs));
      if (mounted) {
        _message('تم استكمال المشاهدة من مكان التوقف');
      }
    }
  }

  Future<void> _restoreTrackPreferences(SharedPreferences prefs) async {
    final audioId = prefs.getString('${_settingsPrefix}_audio');
    final subtitleId = prefs.getString('${_settingsPrefix}_subtitle');
    final externalSubtitle = prefs.getString('${_settingsPrefix}_external_subtitle');
    var restoredExternalSubtitle = false;
    if (externalSubtitle != null && externalSubtitle.trim().isNotEmpty) {
      final externalUri = Uri.tryParse(externalSubtitle);
      final isRemote = externalUri != null &&
          (externalUri.scheme == 'http' || externalUri.scheme == 'https');
      if (isRemote || await File(externalSubtitle).exists()) {
        final subtitleName = isRemote && externalUri!.pathSegments.isNotEmpty
            ? externalUri.pathSegments.last
            : externalSubtitle.split(Platform.pathSeparator).last;
        await player.setSubtitleTrack(
          SubtitleTrack.uri(externalSubtitle, title: subtitleName),
        );
        restoredExternalSubtitle = true;
      } else {
        await prefs.remove('${_settingsPrefix}_external_subtitle');
      }
    }
    if (audioId != null) {
      for (final track in player.state.tracks.audio) {
        if (track.id.toString() == audioId) {
          await player.setAudioTrack(track);
          break;
        }
      }
    }
    if (subtitleId != null && !restoredExternalSubtitle) {
      if (subtitleId == 'no') {
        await player.setSubtitleTrack(SubtitleTrack.no());
      } else {
        for (final track in player.state.tracks.subtitle) {
          if (track.id.toString() == subtitleId) {
            await player.setSubtitleTrack(track);
            break;
          }
        }
      }
    }
  }

  Future<void> _saveProgressAtPosition(Duration position) async {
    if (position > Duration.zero && !_preferredServerSavedForPlayback) {
      _preferredServerSavedForPlayback = true;
      unawaited(_savePreferredServer());
    }
    if (position > Duration.zero && mounted && (opening || error != null || loadingMessage != null)) {
      setState(() {
        opening = false;
        loadingMessage = null;
        error = null;
      });
    }
    if (position.inSeconds < 1 || position.inSeconds - _lastSavedSecond < 5) return;
    _lastSavedSecond = position.inSeconds;
    final duration = player.state.duration;
    if (duration <= Duration.zero) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('${_settingsPrefix}_position', position.inMilliseconds);
    if (widget.progressKey.isNotEmpty) await ShamTVLocalStore.updateProgress(widget.progressKey, position.inMilliseconds);
  }

  Future<void> _savePlayerSetting(String key, Object value) async {
    final prefs = await SharedPreferences.getInstance();
    if (value is int) await prefs.setInt('${_settingsPrefix}_$key', value);
    if (value is double) await prefs.setDouble('${_settingsPrefix}_$key', value);
    if (value is String) await prefs.setString('${_settingsPrefix}_$key', value);
  }

  Future<void> _playAdjacentEpisode(int targetIndex) async {
    if (targetIndex < 0 || targetIndex >= widget.episodeQueue.length || !mounted) return;
    final episode = widget.episodeQueue[targetIndex];
    final id = valueOf(episode['id']).trim();
    if (id.isEmpty) return;
    final number = valueOf(episode['episode_number'], '${targetIndex + 1}');
    final title = valueOf(episode['title'], 'الحلقة $number');
    setState(() { opening = true; controlsVisible = false; error = null; });
    try {
      final savedServers = await SupabaseService.getPlaybackServers(contentType: 'episode', contentId: id);
      if (!mounted) return;
      // Keep the next episode ready immediately from its cached servers.
      // Source refresh runs in the background and failover can request fresh
      // candidates if every cached server fails.
      unawaited(refreshManagedPlaybackSource(
        contentType: 'episode',
        contentId: id,
        failedServerId: savedServers.isNotEmpty ? valueOf(savedServers.first['id']).trim() : '',
        rotateOnly: true,
      ).then<void>((_) {}));
      final servers = savedServers;
      final directServers = servers.where((server) =>
        StreamSourceDetector.isDirectMediaUrl(valueOf(server['stream_url']).trim())).toList();
      final nonDirectServers = servers.where((server) =>
        !StreamSourceDetector.isDirectMediaUrl(valueOf(server['stream_url']).trim())).toList();
      // Prefer a direct URL for the first attempt, but keep every player-page
      // server in the session so it remains selectable as a fallback.
      final orderedServers = [...directServers, ...nonDirectServers];
      final url = orderedServers.isNotEmpty
          ? valueOf(orderedServers.first['stream_url'])
          : valueOf(episode['stream_url']);
      if (url.isEmpty) { setState(() { opening = false; controlsVisible = true; }); return; }
      await Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => ShamTVPlayerPage(
        url: url, title: title, servers: orderedServers, progressKey: 'episode-$id',
        contentType: 'episode', contentId: id,
        episodeQueue: widget.episodeQueue, episodeIndex: targetIndex,
      )));
    } catch (_) {
      if (mounted) setState(() { opening = false; controlsVisible = true; });
    }
  }


  Future<void> _addLivePackageFromPlayer() async {
    if (!AuthService.isAdmin) return;
    final name = await _askLiveText('اسم الباقة الجديدة', '');
    if (name == null || name.trim().isEmpty || !mounted) return;
    try {
      final nextOrder = _livePackages.isEmpty ? 0 : _livePackages.map((p) => (p['sort_order'] as num?)?.toInt() ?? 0).reduce((a,b) => a > b ? a : b) + 1;
      final row = await AuthService.client.from('content_packages').insert({'name': name.trim(), 'content_type': 'channel', 'sort_order': nextOrder}).select('id,name,sort_order').single();
      final package = Map<String,dynamic>.from(row);
      if (!mounted) return;
      setState(() { _livePackages.add(package); _livePackageChannels[valueOf(package['id'])] = []; _selectedLivePackageId = valueOf(package['id']); _liveChannelQueue = []; _currentChannelIndex = -1; });
      _message('تمت إضافة الباقة');
    } catch(e) { _message('تعذرت إضافة الباقة: $e'); }
  }

  Future<void> _addLiveChannelFromPlayer() async {
    if (!AuthService.isAdmin) return;
    if (_livePackages.isEmpty) { _message('أضف باقة أولاً'); return; }
    final nameController = TextEditingController(), urlController = TextEditingController();
    var packageId = _livePackages.any((p) => valueOf(p['id']) == _selectedLivePackageId) ? _selectedLivePackageId : valueOf(_livePackages.first['id']);
    final result = await showDialog<Map<String,String>>(context: context, builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) => AlertDialog(
        backgroundColor: AppTheme.color('player_panel'), title: const Text('إضافة قناة جديدة', style: TextStyle(color: Colors.white)),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: nameController, style: const TextStyle(color: Colors.white), decoration: const InputDecoration(labelText: 'اسم القناة')),
          TextField(controller: urlController, style: const TextStyle(color: Colors.white), keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'رابط البث')),
          DropdownButtonFormField<String>(value: packageId, dropdownColor: AppTheme.color('player_channelBackground'), decoration: const InputDecoration(labelText: 'الباقة'),
            items: _livePackages.map((p) => DropdownMenuItem(value: valueOf(p['id']), child: Text(valueOf(p['name']), style: const TextStyle(color: Colors.white)))).toList(),
            onChanged: (v) { if (v != null) setDialogState(() => packageId = v); }),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
          FilledButton(onPressed: () { final n=nameController.text.trim(), u=urlController.text.trim(); if(n.isEmpty || Uri.tryParse(u)?.hasScheme != true) return; Navigator.pop(dialogContext, {'name':n,'url':u,'packageId':packageId}); }, child: const Text('إضافة')),
        ],
      ),
    ));
    nameController.dispose(); urlController.dispose();
    if (result == null || !mounted) return;
    try {
      final row = await AuthService.client.from('channels').insert({'name':result['name'],'stream_url':result['url'],'is_live':true,'is_published':true}).select().single();
      final channel = Map<String,dynamic>.from(row), targetId = result['packageId']!;
      final current = _livePackageChannels[targetId] ?? <Map<String,dynamic>>[];
      await AuthService.client.from('content_package_items').insert({'content_type':'channel','package_id':targetId,'content_id':channel['id'],'sort_order':current.length});
      await AuthService.client.from('playback_servers').insert({'channel_id':channel['id'],'server_name':'السيرفر 1','stream_url':result['url'],'sort_order':0,'is_active':true,'request_headers':<String,dynamic>{}});
      if (!mounted) return;
      setState(() { _livePackageChannels[targetId] = [...current,channel]; if (_selectedLivePackageId == targetId) _liveChannelQueue = List<Map<String,dynamic>>.from(_livePackageChannels[targetId]!); });
      _message('تمت إضافة القناة إلى الباقة المحددة');
    } catch(e) { _message('تعذرت إضافة القناة: $e'); }
  }

  Future<String?> _askLiveText(String title, String initial) async {
    final c = TextEditingController(text: initial);
    final result = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
      backgroundColor: AppTheme.color('player_panel'),
      title: Text(title, style: const TextStyle(color: Colors.white)),
      content: TextField(controller: c, autofocus: true, style: const TextStyle(color: Colors.white)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
        TextButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('حفظ')),
      ],
    ));
    c.dispose();
    return result;
  }

  Future<void> _mergeLiveChannelIntoExisting(
    Map<String, dynamic> sourceChannel,
    Map<String, dynamic> targetChannel,
  ) async {
    final sourceId = valueOf(sourceChannel['id']);
    final targetId = valueOf(targetChannel['id']);
    final sourceServers = await AuthService.client
        .from('playback_servers')
        .select('id')
        .eq('channel_id', sourceId);
    if (sourceServers.isEmpty) {
      final fallbackUrl = valueOf(sourceChannel['stream_url']).trim();
      if (fallbackUrl.isNotEmpty) {
        final targetServers = await AuthService.client
            .from('playback_servers')
            .select('sort_order')
            .eq('channel_id', targetId)
            .order('sort_order', ascending: false)
            .limit(1);
        final nextOrder = targetServers.isEmpty
            ? 0
            : ((targetServers.first['sort_order'] as num?)?.toInt() ?? 0) + 1;
        await AuthService.client.from('playback_servers').insert({
          'channel_id': targetId,
          'server_name': 'سيرفر مدمج',
          'stream_url': fallbackUrl,
          'sort_order': nextOrder,
          'is_active': true,
          'request_headers': <String, dynamic>{},
        });
      }
    } else {
      await AuthService.client.from('playback_servers')
          .update({'channel_id': targetId}).eq('channel_id', sourceId);
    }
    final oldLinks = await AuthService.client.from('content_package_items')
        .select('package_id,sort_order')
        .eq('content_type', 'channel').eq('content_id', sourceId);
    for (final raw in oldLinks) {
      final link = Map<String, dynamic>.from(raw);
      final packageId = valueOf(link['package_id']);
      final existingLink = await AuthService.client.from('content_package_items')
          .select('id').eq('content_type', 'channel')
          .eq('package_id', packageId).eq('content_id', targetId).maybeSingle();
      if (existingLink == null) {
        await AuthService.client.from('content_package_items').insert({
          'content_type': 'channel',
          'package_id': packageId,
          'content_id': targetId,
          'sort_order': link['sort_order'] ?? 0,
        });
      }
    }
    await AuthService.client.from('content_package_items').delete()
        .eq('content_type', 'channel').eq('content_id', sourceId);
    await AuthService.client.from('channels').update({'is_published': false}).eq('id', sourceId);
    for (final packageChannels in _livePackageChannels.values) {
      final hadSource = packageChannels.any((item) => valueOf(item['id']) == sourceId);
      packageChannels.removeWhere((item) => valueOf(item['id']) == sourceId);
      if (hadSource && !packageChannels.any((item) => valueOf(item['id']) == targetId)) {
        packageChannels.add(Map<String, dynamic>.from(targetChannel));
      }
    }
    if (mounted) {
      setState(() {
        _liveChannelQueue.removeWhere((item) => valueOf(item['id']) == sourceId);
        _favoriteLiveChannelIds.remove(sourceId);
        _currentChannelIndex = _liveChannelQueue.indexWhere(
          (item) => valueOf(item['id']) == _currentChannelId,
        );
      });
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_liveFavoritesKey, _favoriteLiveChannelIds.toList());
  }

  Future<void> _manageLiveChannelServers(Map<String, dynamic> channel) async {
    if (!AuthService.isAdmin) return;
    final channelId = valueOf(channel['id']).trim();
    if (channelId.isEmpty) return;
    List<Map<String, dynamic>> servers = [];
    Future<void> load() async {
      final rows = await AuthService.client.from('playback_servers').select('id,server_name,stream_url,sort_order,is_active').eq('channel_id', channelId).order('sort_order');
      servers = rows.map((r) => Map<String, dynamic>.from(r)).toList();
    }
    try { await load(); } catch (e) { _message('تعذر تحميل السيرفرات: ' + e.toString()); return; }
    if (!mounted) return;
    await showDialog<void>(context: context, builder: (ctx) => StatefulBuilder(
      builder: (ctx, refresh) => Directionality(textDirection: TextDirection.rtl, child: AlertDialog(
        backgroundColor: AppTheme.color('player_serverBackground'),
        title: Text('سيرفرات ' + valueOf(channel['name']), style: TextStyle(color: AppTheme.color('player_button'))),
        content: SizedBox(width: 560, height: 440, child: servers.isEmpty
          ? const Center(child: Text('لا توجد سيرفرات محفوظة', style: TextStyle(color: Colors.white70)))
          : ListView.builder(itemCount: servers.length, itemBuilder: (ctx, i) {
              final server = servers[i];
              return ListTile(dense: true,
                title: Text(valueOf(server['server_name']), style: TextStyle(color: AppTheme.color('player_serverText'))),
                subtitle: Text(valueOf(server['stream_url']), maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppTheme.color('player_secondaryText'), fontSize: 11)),
                trailing: Wrap(spacing: 0, children: [
                  IconButton(tooltip: 'تعديل', icon: Icon(Icons.edit, color: AppTheme.color('player_button')), onPressed: () async {
                    final saved = await _editLiveChannelServer(channelId, existing: server);
                    if (saved != null) refresh(() { servers[i] = saved; servers.sort((a,b) => ((a['sort_order'] as num?)?.toInt() ?? 0).compareTo((b['sort_order'] as num?)?.toInt() ?? 0)); });
                  }),
                  IconButton(tooltip: 'حذف', icon: const Icon(Icons.delete_outline, color: Colors.redAccent), onPressed: () async {
                    final yes = await showDialog<bool>(context: ctx, builder: (d) => AlertDialog(
                      backgroundColor: AppTheme.color('player_serverBackground'), title: const Text('حذف السيرفر؟'),
                      actions: [TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')), TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('حذف'))]));
                    if (yes != true) return;
                    try { await AuthService.client.from('playback_servers').delete().eq('id', valueOf(server['id'])).eq('channel_id', channelId); refresh(() => servers.removeWhere((s) => valueOf(s['id']) == valueOf(server['id']))); }
                    catch (e) { _message('تعذر حذف السيرفر: ' + e.toString()); }
                  }),
                ]),
              );
            })),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إغلاق')),
          FilledButton.icon(onPressed: () async {
            final saved = await _editLiveChannelServer(channelId);
            if (saved != null) refresh(() { servers.add(saved); servers.sort((a,b) => ((a['sort_order'] as num?)?.toInt() ?? 0).compareTo((b['sort_order'] as num?)?.toInt() ?? 0)); });
          }, icon: Icon(Icons.add, color: AppTheme.color('player_text')), label: const Text('إضافة سيرفر'), style: FilledButton.styleFrom(backgroundColor: AppTheme.color('player_button'), foregroundColor: AppTheme.color('player_text'))),
        ],
      )),
    ));
    if (_currentChannelId == channelId && mounted) {
      try {
        final rows = await AuthService.client.from('playback_servers').select('id,server_name,stream_url,sort_order,is_active,request_headers').eq('channel_id', channelId).eq('is_active', true).order('sort_order');
        final oldId = _runtimeServers.isNotEmpty && currentServerIndex < _runtimeServers.length ? valueOf(_runtimeServers[currentServerIndex]['id']) : '';
        final fresh = rows.map((r) => Map<String, dynamic>.from(r)).toList();
        if (fresh.isNotEmpty) setState(() { _runtimeServers = fresh; final found = fresh.indexWhere((s) => valueOf(s['id']) == oldId); currentServerIndex = found < 0 ? 0 : found; });
      } catch (e) { _message('تعذر تحديث أزرار السيرفرات: ' + e.toString()); }
    }
  }

  Future<Map<String, dynamic>?> _editLiveChannelServer(String channelId, {Map<String, dynamic>? existing}) async {
    final name = TextEditingController(text: valueOf(existing?['server_name']));
    final url = TextEditingController(text: valueOf(existing?['stream_url']));
    final order = TextEditingController(text: valueOf(existing?['sort_order'], '0'));
    var active = existing?['is_active'] != false;
    final data = await showDialog<Map<String, dynamic>>(context: context, builder: (d) => StatefulBuilder(
      builder: (d, refresh) => Directionality(textDirection: TextDirection.rtl, child: AlertDialog(
        backgroundColor: AppTheme.color('player_serverBackground'),
        title: Text(existing == null ? 'إضافة سيرفر' : 'تعديل السيرفر', style: TextStyle(color: AppTheme.color('player_button'))),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: name, decoration: const InputDecoration(labelText: 'اسم السيرفر')),
          TextField(controller: url, keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'رابط التشغيل')),
          TextField(controller: order, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'ترتيب السيرفر')),
          SwitchListTile(value: active, title: const Text('السيرفر فعال'), onChanged: (v) => refresh(() => active = v)),
        ])),
        actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
          FilledButton(onPressed: () {
            final raw = url.text.trim();
            if (raw.isEmpty || Uri.tryParse(raw)?.hasScheme != true) { _message('أدخل رابطاً صحيحاً'); return; }
            Navigator.pop(d, {'server_name': name.text.trim().isEmpty ? 'السيرفر' : name.text.trim(),
              'stream_url': raw.replaceFirst(RegExp(r'[.]mp4#$', caseSensitive: false), '.mp4'),
              'sort_order': int.tryParse(order.text.trim()) ?? 0, 'is_active': active});
          }, child: const Text('حفظ'))],
      )),
    ));
    name.dispose(); url.dispose(); order.dispose();
    if (data == null) return null;
    try {
      if (existing == null) {
        final rows = await AuthService.client.from('playback_servers').insert({...data, 'channel_id': channelId, 'request_headers': <String, dynamic>{}}).select('id,server_name,stream_url,sort_order,is_active');
        return rows.isEmpty ? null : Map<String, dynamic>.from(rows.first);
      }
      final rows = await AuthService.client.from('playback_servers').update(data).eq('id', valueOf(existing['id'])).eq('channel_id', channelId).select('id,server_name,stream_url,sort_order,is_active');
      return rows.isEmpty ? null : Map<String, dynamic>.from(rows.first);
    } catch (e) { _message('تعذر حفظ السيرفر: ' + e.toString()); return null; }
  }
  Future<void> _showLiveChannelActions(int index) async {
    if (!AuthService.isAdmin || index < 0 || index >= _liveChannelQueue.length) return;
    final channel = _liveChannelQueue[index];
    final action = await showModalBottomSheet<String>(context: context, backgroundColor: AppTheme.color('player_panel'),
      builder: (ctx) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(leading: Icon(Icons.dns_rounded, color: AppTheme.color('player_button')), title: const Text('إدارة سيرفرات القناة', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'servers')),
        ListTile(title: const Text('تغيير اسم القناة', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'rename')),
        ListTile(title: const Text('نقل إلى باقة أخرى', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'move')),
        ListTile(title: const Text('رفع القناة للأعلى', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'up')),
        ListTile(title: const Text('تنزيل القناة للأسفل', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'down')),
        ListTile(leading: Icon(_hiddenLiveChannelIds.contains(valueOf(channel['id'])) ? Icons.visibility_rounded : Icons.visibility_off_rounded, color: AppTheme.color('player_button')), title: Text(_hiddenLiveChannelIds.contains(valueOf(channel['id'])) ? 'إظهار القناة للمستخدمين' : 'إخفاء القناة عن المستخدمين', style: const TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'toggle_hidden')),
      ])));
    if (action == null || !mounted) return;
    final id = valueOf(channel['id']);
    try {
      if (action == 'servers') {
        await _manageLiveChannelServers(channel);
        return;
      } else if (action == 'toggle_hidden') {
        await _toggleLiveChannelHidden(channel);
        return;
      } else if (action == 'rename') {
        final name = await _askLiveText('اسم القناة', valueOf(channel['name']));
        if (name == null || name.isEmpty) return;
        final duplicate = await AuthService.client.from('channels')
            .select('id,name,stream_url,logo_url,category,is_live,is_published')
            .eq('name', name).neq('id', id).limit(1).maybeSingle();
        if (duplicate != null) {
          final choice = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: AppTheme.color('player_panel'),
              title: const Text('الاسم موجود مسبقاً', style: TextStyle(color: Colors.white)),
              content: Text('توجد قناة باسم «$name». كيف تريد المتابعة؟',
                  style: const TextStyle(color: Colors.white70)),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, 'separate'),
                    child: const Text('إبقاء قناة مستقلة')),
                ElevatedButton(onPressed: () => Navigator.pop(ctx, 'merge'),
                    child: const Text('دمج كسيرفر إضافي')),
              ],
            ),
          );
          if (choice == null) return;
          if (choice == 'merge') {
            await _mergeLiveChannelIntoExisting(channel, Map<String, dynamic>.from(duplicate));
            _message('تم دمج روابط القناة مع القناة الموجودة');
            return;
          }
        }
        await AuthService.client.from('channels').update({'name': name}).eq('id', id);
        channel['name'] = name;
        for (final packageChannels in _livePackageChannels.values) {
          for (final item in packageChannels) {
            if (valueOf(item['id']) == id) item['name'] = name;
          }
        }
        if (_currentChannelId == id) _currentChannelTitle = name;
      } else if (action == 'move') {
        final targets = _livePackages.where((p) => valueOf(p['id']) != _selectedLivePackageId).toList();
        if (targets.isEmpty) { _message('لا توجد باقات أخرى'); return; }
        final target = await showDialog<Map<String,dynamic>>(context: context, builder: (ctx) => SimpleDialog(
          backgroundColor: AppTheme.color('player_panel'), title: const Text('اختر الباقة', style: TextStyle(color: Colors.white)),
          children: targets.map((p) => SimpleDialogOption(onPressed: () => Navigator.pop(ctx,p),
            child: Text(valueOf(p['name']), style: const TextStyle(color: Colors.white)))).toList()));
        if (target == null) return;
        final targetId = valueOf(target['id']);
        final targetChannels = _livePackageChannels[targetId] ?? <Map<String,dynamic>>[];
        if (targetChannels.any((c) => valueOf(c['id']) == id)) { _message('القناة موجودة في الباقة مسبقاً'); return; }
        await AuthService.client.from('content_package_items').delete()
          .eq('content_type','channel').eq('package_id',_selectedLivePackageId).eq('content_id',id);
        await AuthService.client.from('content_package_items').insert({
          'content_type':'channel','package_id':targetId,'content_id':id,'sort_order':targetChannels.length,
        });
        _livePackageChannels[_selectedLivePackageId]?.removeWhere((c) => valueOf(c['id']) == id);
        _livePackageChannels.putIfAbsent(targetId, () => <Map<String,dynamic>>[]).add(Map<String,dynamic>.from(channel));
        if (mounted) setState(() {
          _liveChannelQueue.removeWhere((c) => valueOf(c['id']) == id);
          if (_currentChannelId == id) {
            _currentChannelIndex = -1;
          } else if (_currentChannelIndex > index) {
            _currentChannelIndex--;
          }
        });
        _message('تم نقل القناة مع الحفاظ على روابط السيرفرات');
        return;
      } else {
        final next = action == 'up' ? index - 1 : index + 1;
        if (next < 0 || next >= _liveChannelQueue.length) return;

        // Re-read the package links as the single source of truth, then save a
        // compact, unique order so equal sort_order values cannot reorder by id.
        final rows = await AuthService.client
            .from('content_package_items')
            .select('id,content_id,sort_order')
            .eq('content_type', 'channel')
            .eq('package_id', _selectedLivePackageId)
            .order('sort_order')
            .order('id');
        final orderedLinks = rows
            .map((row) => Map<String, dynamic>.from(row))
            .toList();
        final from = orderedLinks.indexWhere((row) => valueOf(row['content_id']) == id);
        final toId = valueOf(_liveChannelQueue[next]['id']);
        final to = orderedLinks.indexWhere((row) => valueOf(row['content_id']) == toId);
        if (from < 0 || to < 0) throw StateError('تعذر تحديد ترتيب القنوات داخل الباقة');
        final moved = orderedLinks.removeAt(from);
        orderedLinks.insert(to, moved);

        for (var orderIndex = 0; orderIndex < orderedLinks.length; orderIndex++) {
          final saved = await AuthService.client
              .from('content_package_items')
              .update({'sort_order': orderIndex})
              .eq('id', valueOf(orderedLinks[orderIndex]['id']))
              .select('id,sort_order');
          if (saved.length != 1 ||
              (saved.first['sort_order'] as num?)?.toInt() != orderIndex) {
            throw StateError('لم يتم حفظ ترتيب القناة رقم ${orderIndex + 1}');
          }
        }

        final verifiedRows = await AuthService.client
            .from('content_package_items')
            .select('content_id,sort_order')
            .eq('content_type', 'channel')
            .eq('package_id', _selectedLivePackageId)
            .order('sort_order')
            .order('id');
        final verifiedIds = verifiedRows.map((row) => valueOf(row['content_id'])).toList();
        final expectedIds = orderedLinks.map((row) => valueOf(row['content_id'])).toList();
        if (verifiedIds.length != expectedIds.length ||
            List.generate(verifiedIds.length, (i) => verifiedIds[i] == expectedIds[i]).contains(false)) {
          throw StateError('ترتيب الباقة المحفوظ لا يطابق الترتيب المطلوب');
        }

        final channelById = <String, Map<String, dynamic>>{
          for (final item in (_livePackageChannels[_selectedLivePackageId] ?? _liveChannelQueue))
            valueOf(item['id']): Map<String, dynamic>.from(item),
        };
        final orderedChannels = expectedIds
            .where(channelById.containsKey)
            .map((channelId) => channelById[channelId]!)
            .toList();
        if (mounted) {
          setState(() {
            _liveChannelQueue = orderedChannels;
            _livePackageChannels[_selectedLivePackageId] = orderedChannels;
          });
        }
        _message('تم حفظ ترتيب الباقة والتحقق منه'); 
        return;
      }
      if (mounted) setState(() {});
      _message('تم حفظ تعديل القناة');
    } catch (e) { _message('تعذر تعديل القناة: $e'); }
  }

  Future<void> _showLivePackageActions(Map<String,dynamic> package) async {
    if (!AuthService.isAdmin) return;
    final action = await showModalBottomSheet<String>(context: context, backgroundColor: AppTheme.color('player_panel'),
      builder: (ctx) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(title: const Text('تغيير اسم الباقة', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx,'rename')),
        ListTile(title: const Text('رفع الباقة للأعلى', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx,'up')),
        ListTile(title: const Text('تنزيل الباقة للأسفل', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx,'down')),
        ListTile(leading: Icon(_hiddenLivePackageIds.contains(valueOf(package['id'])) ? Icons.visibility_rounded : Icons.visibility_off_rounded, color: AppTheme.color('player_button')), title: Text(_hiddenLivePackageIds.contains(valueOf(package['id'])) ? 'إظهار الباقة للمستخدمين' : 'إخفاء الباقة عن المستخدمين', style: const TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx,'toggle_hidden')),
      ])));
    if (action == null || !mounted) return;
    final id = valueOf(package['id']);
    try {
      if (action == 'toggle_hidden') {
        await _toggleLivePackageHidden(package);
        return;
      } else if (action == 'rename') {
        final name = await _askLiveText('اسم الباقة', valueOf(package['name']));
        if (name == null || name.isEmpty) return;
        await AuthService.client.from('content_packages').update({'name':name}).eq('id',id);
        package['name'] = name;
      } else {
        final current = _livePackages.indexWhere((p) => valueOf(p['id']) == id);
        final next = action == 'up' ? current - 1 : current + 1;
        if (current < 0 || next < 0 || next >= _livePackages.length) return;
        final other = _livePackages[next];
        final previousOrder = package['sort_order'];
        await AuthService.client.from('content_packages').update({'sort_order':other['sort_order']}).eq('id',id);
        await AuthService.client.from('content_packages').update({'sort_order':previousOrder}).eq('id',valueOf(other['id']));
        package['sort_order'] = other['sort_order'];
        other['sort_order'] = previousOrder;
        final updated = List<Map<String,dynamic>>.from(_livePackages);
        updated[current] = other; updated[next] = package; _livePackages = updated;
      }
      if (mounted) setState(() {});
      _message('تم حفظ تعديل الباقة');
    } catch (e) { _message('تعذر تعديل الباقة: $e'); }
  }

  Future<void> _selectLivePackageInPlayer(String packageId) async {
    if (!AuthService.isAdmin && _hiddenLivePackageIds.contains(packageId)) return;
    final nextChannels = (_livePackageChannels[packageId] ?? const <Map<String, dynamic>>[])
        .where((channel) => AuthService.isAdmin || !_hiddenLiveChannelIds.contains(valueOf(channel['id'])))
        .toList();
    if (nextChannels.isEmpty) return;
    setState(() {
      _selectedLivePackageId = packageId;
      _liveChannelQueue = nextChannels.map((e) => Map<String, dynamic>.from(e)).toList();
      _currentChannelIndex = -1;
    });
    await _selectChannelInPlayer(0);
  }

  Future<void> _selectChannelInPlayer(int index) async {
    if (index < 0 || index >= _liveChannelQueue.length) return;
    if (_currentChannelId == valueOf(_liveChannelQueue[index]['id'])) {
      setState(() => _channelListVisible = widget.liveTvCinemaMode);
      return;
    }

    final channel = _liveChannelQueue[index];
    final id = valueOf(channel['id']).trim();
    if (id.isEmpty) return;

    controlsTimer?.cancel();
    setState(() {
      _channelListVisible = widget.liveTvCinemaMode;
      opening = true;
      error = null;
      controlsVisible = true;
    });

    try {
      final loadedServers = await SupabaseService.getPlaybackServers(
        contentType: 'channel',
        contentId: id,
      );
      final servers = loadedServers
          .map((server) => Map<String, dynamic>.from(server))
          .where(_isPlayableChannelVideoServer)
          .toList();

      // Keep every active server (including dynamic HLS/PHP endpoints); do not
      // reject a server merely because its URL has no conventional media suffix.
      if (servers.isEmpty && valueOf(channel['stream_url']).trim().isNotEmpty) {
        servers.add({
          'server_name': 'البث الأساسي',
          'stream_url': valueOf(channel['stream_url']).trim(),
        });
      }
      if (servers.isEmpty) {
        throw StateError('لا توجد روابط تشغيل محفوظة لهذه القناة');
      }

      _runtimeServers = servers;
      var opened = false;
      var nextUrl = '';
      var selectedIndex = 0;
      _failoverInProgress = true;

      for (var candidateIndex = 0; candidateIndex < _runtimeServers.length; candidateIndex++) {
        final rawUrl = valueOf(_runtimeServers[candidateIndex]['stream_url']).trim();
        final candidateUrl = await _prepareChannelServerUrl(rawUrl, candidateIndex);
        if (candidateUrl == null || candidateUrl.isEmpty) {
          _failedServers.add(candidateIndex);
          continue;
        }
        try {
          currentServerIndex = candidateIndex;
          await player.open(
            Media(candidateUrl, httpHeaders: _headersForServer(candidateIndex, candidateUrl)),
          ).timeout(const Duration(seconds: 25));
          nextUrl = candidateUrl;
          selectedIndex = candidateIndex;
          opened = true;
          break;
        } catch (_) {
          _failedServers.add(candidateIndex);
        }
      }

      _failoverInProgress = false;
      if (!opened) throw StateError('تعذر تشغيل جميع سيرفرات القناة');
      currentServerIndex = selectedIndex;
      _currentChannelIndex = index;
      _currentChannelId = id;
      _channelOverlayItems = [];
      _currentChannelTitle = valueOf(
        channel['name'],
        appText('قناة', 'Channel', 'Kanal'),
      );
      _failedServers.clear();
      _sourceRefreshAttempted = false;
      _serverHealthCheckedKeys.clear();
      _preferredServerSavedForPlayback = false;
      _currentPlaybackUrl = nextUrl;
      _qualityMasterUrl = nextUrl;
      _qualityMasterServerIndex = selectedIndex;
      _selectedQualityVariant = null;
      _qualityVariants = const [];
      _dashQualityTracks = const [];

      if (!mounted) return;
      await _savePreferredServer();
      unawaited(_loadCurrentChannelOverlay());
      setState(() {
        opening = false;
        error = null;
        controlsVisible = true;
      });
      _showControls();
      unawaited(_loadHlsQualityVariants());
    } catch (e) {
      _failoverInProgress = false;
      if (!mounted) return;
      if (widget.liveTvCinemaMode && _liveChannelQueue.isNotEmpty) {
        final movedToNext = await _playNextChannelAfterFailure();
        if (movedToNext || !mounted) return;
      }
      setState(() {
        opening = false;
        error = null;
        controlsVisible = true;
        _channelListVisible = true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('تعذر تشغيل ${valueOf(channel['name'], 'القناة')}: $e'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    }
  }

  Future<bool> _playNextChannelAfterFailure() async {
    if (_liveChannelQueue.isEmpty || _currentChannelIndex < 0 ||
        _currentChannelIndex >= _liveChannelQueue.length - 1) {
      return false;
    }

    final failedTitle = _currentChannelTitle;
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('القناة متوقفة: $failedTitle — جارٍ الانتقال للقناة التالية'),
          backgroundColor: Colors.red.shade800,
          duration: const Duration(seconds: 3),
        ),
      );
    }

    for (var nextIndex = _currentChannelIndex + 1;
        nextIndex < _liveChannelQueue.length;
        nextIndex++) {
      if (!mounted) return false;
      final channel = _liveChannelQueue[nextIndex];
      final id = valueOf(channel['id']).trim();
      if (id.isEmpty) continue;

      try {
        final loaded = await SupabaseService.getPlaybackServers(
          contentType: 'channel',
          contentId: id,
        );
        final candidates = loaded
            .map((server) => Map<String, dynamic>.from(server))
            .where(_isPlayableChannelVideoServer)
            .toList();
        if (candidates.isEmpty && valueOf(channel['stream_url']).trim().isNotEmpty) {
          candidates.add({
            'server_name': 'البث الأساسي',
            'stream_url': valueOf(channel['stream_url']).trim(),
          });
        }

        for (var candidateIndex = 0; candidateIndex < candidates.length; candidateIndex++) {
          final rawUrl = valueOf(candidates[candidateIndex]['stream_url']).trim();
          final nextUrl = await _prepareChannelServerUrl(rawUrl, candidateIndex);
          if (nextUrl == null || nextUrl.isEmpty) continue;

          _runtimeServers = candidates;
          currentServerIndex = candidateIndex;
          _currentChannelIndex = nextIndex;
          _currentChannelId = id;
          _channelOverlayItems = [];
          _currentChannelTitle = valueOf(
            channel['name'],
            appText('قناة', 'Channel', 'Kanal'),
          );
          _sourceRefreshAttempted = false;
          _failedServers.clear();
          _currentPlaybackUrl = nextUrl;
          _qualityMasterUrl = nextUrl;
          _qualityMasterServerIndex = candidateIndex;
          _selectedQualityVariant = null;
          _qualityVariants = const [];
          if (mounted) {
            setState(() {
              opening = true;
              error = null;
              controlsVisible = true;
            });
          }

          try {
            await player.open(
              Media(nextUrl, httpHeaders: _headersForServer(candidateIndex, nextUrl)),
            ).timeout(const Duration(seconds: 20));
            if (!mounted) return true;
            await _savePreferredServer();
            unawaited(_loadCurrentChannelOverlay());
            setState(() {
              opening = false;
              error = null;
              controlsVisible = true;
            });
            _showControls();
            unawaited(_loadHlsQualityVariants());
            return true;
          } catch (_) {
            continue;
          }
        }
      } catch (_) {
        // Try the next channel if this channel has no working source.
      }
    }

    if (mounted) {
      setState(() {
        opening = false;
        error = null;
        controlsVisible = true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('لا توجد قنوات متاحة حالياً ضمن هذه الباقة'),
          backgroundColor: Color(0xFF292929),
        ),
      );
    }
    return true;
  }

  Future<void> _waitForPlaybackStart({
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (!mounted) throw StateError('تم إغلاق صفحة المشغل');
      if (player.state.position > Duration.zero) return;
      await Future.delayed(const Duration(milliseconds: 250));
    }
    throw TimeoutException('انتهت مهلة انتظار بدء الفيديو');
  }

  Future<bool> _tryMovieServer(int index) async {
    if (index < 0 || index >= _runtimeServers.length || !mounted) return false;
    final server = _runtimeServers[index];
    final nextUrl = valueOf(server['stream_url']).trim();
    if (nextUrl.isEmpty) return false;
    currentServerIndex = index;
    _preferredServerSavedForPlayback = false;
    setState(() {
      opening = true;
      loadingMessage = 'جاري تشغيل البث';
      error = null;
      controlsVisible = true;
    });
    try {
      _currentPlaybackUrl = nextUrl;
      _qualityMasterUrl = nextUrl;
      _qualityMasterServerIndex = index;
      _selectedQualityVariant = null;
      _qualityVariants = const [];
      await player.open(
        Media(nextUrl, httpHeaders: _headersForServer(index, nextUrl)),
      ).timeout(const Duration(seconds: 12));
      await _waitForPlaybackStart();
      if (!mounted) return false;
      final prefs = await SharedPreferences.getInstance();
      await _restoreTrackPreferences(prefs);
      await _savePreferredServer();
      setState(() {
        opening = false;
        loadingMessage = null;
        error = null;
      });
      _showControls();
      unawaited(_loadHlsQualityVariants());
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _handlePlaybackError(String message) async {
    if (!mounted || _failoverInProgress || _playbackErrorPending) return;
    _playbackErrorPending = true;

    // Some HLS/live origins emit a transient demuxer/network error even
    // after the first video/audio packets have started playing. Give the
    // player a short grace period and trust its actual playback state before
    // marking the server as failed or showing the error overlay.
    await Future.delayed(const Duration(seconds: 10));
    if (!mounted || _failoverInProgress) {
      _playbackErrorPending = false;
      return;
    }
    if (((widget.contentType != 'movie' && widget.contentType != 'episode') && player.state.playing) ||
        player.state.position > Duration.zero) {
      _playbackErrorPending = false;
      if (mounted) {
        setState(() {
          error = null;
          opening = false;
          loadingMessage = null;
        });
      }
      return;
    }
    _playbackErrorPending = false;

    final isMovieOrEpisode =
        widget.contentType == 'movie' || widget.contentType == 'episode';

    // Live channels keep their existing saved-server failover behavior.
    if (!isMovieOrEpisode && _runtimeServers.length > 1) {
      _failoverInProgress = true;
      _failedServers.add(currentServerIndex);
      for (int offset = 1; offset <= _runtimeServers.length; offset++) {
        final next = (currentServerIndex + offset) % _runtimeServers.length;
        if (_failedServers.contains(next)) continue;
        final nextUrl = valueOf(_runtimeServers[next]['stream_url']).trim();
        if (nextUrl.isEmpty || !StreamSourceDetector.isDirectMediaUrl(nextUrl)) {
          _failedServers.add(next);
          continue;
        }
        if (mounted) {
          setState(() {
            currentServerIndex = next;
            opening = true;
            loadingMessage = null;
            error = null;
            controlsVisible = true;
          });
        }
        try {
          _currentPlaybackUrl = nextUrl;
          _qualityMasterUrl = nextUrl;
          _qualityMasterServerIndex = next;
          _selectedQualityVariant = null;
          _qualityVariants = const [];
          await player.open(
            Media(nextUrl, httpHeaders: _headersForServer(next, nextUrl)),
          ).timeout(const Duration(seconds: 20));
          if (!mounted) return;
          final playbackPrefs = await SharedPreferences.getInstance();
          await _restoreTrackPreferences(playbackPrefs);
          await _savePreferredServer();
          _failedServers.clear();
          setState(() {
            opening = false;
            loadingMessage = null;
          });
          _failoverInProgress = false;
          _showControls();
          unawaited(_loadHlsQualityVariants());
          return;
        } catch (_) {
          _failedServers.add(next);
        }
      }
      _failoverInProgress = false;
    }

    if (!mounted) return;

    // Movies and episodes: try every stored server before requesting a refresh.
    if (isMovieOrEpisode && widget.contentId.isNotEmpty) {
      _failoverInProgress = true;
      _failedServers.add(currentServerIndex);
      setState(() {
        opening = true;
        loadingMessage = 'جاري تشغيل البث';
        error = null;
        controlsVisible = true;
      });

      final firstIndex = currentServerIndex;
      for (var offset = 1; offset <= _runtimeServers.length; offset++) {
        final nextIndex = (firstIndex + offset) % _runtimeServers.length;
        if (_failedServers.contains(nextIndex)) continue;
        if (await _tryMovieServer(nextIndex)) {
          _failedServers.clear();
          _failoverInProgress = false;
          return;
        }
        _failedServers.add(nextIndex);
      }

      if (!mounted) {
        _failoverInProgress = false;
        return;
      }

      // All stored links failed: refresh once from the original content source.
      setState(() {
        opening = true;
        loadingMessage = 'جاري تحديث السيرفرات';
        error = null;
      });
      try {
        final failedIds = <String>[
          for (final index in _failedServers)
            if (index >= 0 && index < _runtimeServers.length)
              valueOf(_runtimeServers[index]['id']).trim(),
        ].where((id) => id.isNotEmpty).toList();
        final currentId = _runtimeServers.isNotEmpty &&
                currentServerIndex >= 0 &&
                currentServerIndex < _runtimeServers.length
            ? valueOf(_runtimeServers[currentServerIndex]['id']).trim()
            : '';
        final response = await Supabase.instance.client.functions.invoke(
          'refresh-playback-link',
          body: {
            'contentType': widget.contentType,
            'contentId': widget.contentId,
            'mode': 'refresh_candidates',
            'failedServerId': currentId,
            'failedServerIds': failedIds,
          },
        );
        final payload = response.data;
        final rawNewServers = payload is Map ? payload['newServers'] : null;
        final newServers = rawNewServers is List
            ? rawNewServers
                .whereType<Map>()
                .map((row) => Map<String, dynamic>.from(row))
                .toList()
            : <Map<String, dynamic>>[];

        if (payload is Map && payload['success'] == true && newServers.isNotEmpty) {
          // The Edge Function saves and verifies replacements before deleting
          // stale rows owned by this same source page.
          _runtimeServers = newServers;
          _failedServers.clear();
          currentServerIndex = 0;
          for (var index = 0; index < _runtimeServers.length; index++) {
            if (await _tryMovieServer(index)) {
              _failedServers.clear();
              _failoverInProgress = false;
              return;
            }
            _failedServers.add(index);
          }
        }
      } catch (_) {
        // Keep old database rows if refresh/save/verification fails.
      } finally {
        _failoverInProgress = false;
      }
    }

    if (_liveChannelQueue.isNotEmpty) {
      _failoverInProgress = true;
      final moved = await _playNextChannelAfterFailure();
      _failoverInProgress = false;
      if (moved || !mounted) return;
    }

    if (!mounted) return;

    if (widget.contentType == 'channel') {
      setState(() {
        error = message;
        opening = false;
        loadingMessage = null;
        controlsVisible = true;
      });
      _showControls();
      return;
    }

    setState(() {
      error = isMovieOrEpisode
          ? 'تعذر العثور على سيرفر صالح. حاول مرة أخرى لاحقاً.'
          : message;
      opening = false;
      loadingMessage = null;
      controlsVisible = true;
    });
    _showControls();
  }

  Future<void> _runPlaybackServerHealthCheck() async {
    if ((widget.contentType != 'movie' && widget.contentType != 'episode') ||
        widget.contentId.isEmpty) {
      return;
    }

    // Let the stream begin before treating the selected server as a confirmed fallback.
    await Future.delayed(const Duration(seconds: 2));
    if (!mounted || !player.state.playing) return;

    final currentServer = _runtimeServers.isNotEmpty &&
            currentServerIndex >= 0 &&
            currentServerIndex < _runtimeServers.length
        ? _runtimeServers[currentServerIndex]
        : <String, dynamic>{};
    final currentServerId = valueOf(currentServer['id']).trim();
    final checkKey = currentServerId.isNotEmpty
        ? currentServerId
        : valueOf(currentServer['stream_url']).trim();
    if (checkKey.isEmpty || !_serverHealthCheckedKeys.add(checkKey)) return;

    try {
      final response = await Supabase.instance.client.functions.invoke(
        'refresh-playback-link',
        body: {
          'contentType': widget.contentType,
          'contentId': widget.contentId,
          'mode': 'health_check',
          'preserveServerId': currentServerId,
        },
      );
      final payload = response.data;
      final rawServers = payload is Map ? payload['servers'] : null;
      if (payload is! Map || payload['success'] != true || rawServers is! List) {
        return;
      }

      final refreshed = rawServers
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      if (!mounted || refreshed.isEmpty) return;

      final selectedIndex = currentServerId.isNotEmpty
          ? refreshed.indexWhere((server) => valueOf(server['id']) == currentServerId)
          : refreshed.indexWhere((server) =>
              valueOf(server['stream_url']) == valueOf(currentServer['stream_url']));
      setState(() {
        _runtimeServers = refreshed;
        if (selectedIndex >= 0) {
          currentServerIndex = selectedIndex;
        } else {
          currentServerIndex = currentServerIndex
              .clamp(0, _runtimeServers.length - 1)
              .toInt();
        }
      });
    } catch (_) {
      // A failed health check must never interrupt the currently playing stream.
    }
  }

  void _showControls() {
    controlsTimer?.cancel();
    if (!mounted) return;
    setState(() => controlsVisible = true);
    if (player.state.playing && !opening && error == null && !controlsLocked) {
      controlsTimer = Timer(const Duration(seconds: 4), () {
        if (mounted && player.state.playing && !seeking) {
          setState(() => controlsVisible = false);
        }
      });
    }
  }

  void _toggleControls() {
    if (widget.liveTvCinemaMode) {
      setState(() => _channelListVisible = !_channelListVisible);
      if (_channelListVisible) _showControls();
      return;
    }
    if (controlsLocked) {
      setState(() => controlsVisible = true);
      return;
    }
    if (controlsVisible) {
      controlsTimer?.cancel();
      setState(() => controlsVisible = false);
    } else {
      _showControls();
    }
  }

  String _time(Duration value) {
    String two(int n) => n.toString().padLeft(2, '0');
    final h = value.inHours;
    final m = value.inMinutes.remainder(60);
    final s = value.inSeconds.remainder(60);
    if (h > 0) return '${two(h)}:${two(m)}:${two(s)}';
    return '${two(m)}:${two(s)}';
  }

  Future<void> _pickSpeed() async {
    final selected = await showModalBottomSheet<double>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sheetContext) {
        final size = MediaQuery.sizeOf(sheetContext);
        return SafeArea(
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 112, maxHeight: size.height * 0.30),
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xF2171717),
                  borderRadius: BorderRadius.circular(14),
                ),
                clipBehavior: Clip.antiAlias,
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  children: [
                    for (final speed in _playbackSpeeds)
                      ListTile(
                        dense: true,
                        visualDensity: const VisualDensity(vertical: -3),
                        contentPadding: EdgeInsets.zero,
                        title: Text('${speed}x', textAlign: TextAlign.center,
                          style: TextStyle(color: player.state.rate == speed ? AppTheme.color('player_button') : Colors.white, fontSize: 13)),
                        onTap: () => Navigator.pop(sheetContext, speed),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
    if (selected != null) {
      await player.setRate(selected);
      await _savePlayerSetting('rate', selected);
      _showControls();
    }
  }

  String _friendlyTrackLabel(dynamic track, int index) {
    final language = (track.language ?? '').toString().trim().toLowerCase();
    final title = (track.title ?? '').toString().trim();
    const languages = <String, String>{
      'ar': 'العربية', 'ara': 'العربية', 'arabic': 'العربية',
      'en': 'الإنجليزية', 'eng': 'الإنجليزية', 'english': 'الإنجليزية',
      'tr': 'التركية', 'tur': 'التركية', 'turkish': 'التركية',
      'fr': 'الفرنسية', 'fra': 'الفرنسية', 'fre': 'الفرنسية',
      'de': 'الألمانية', 'deu': 'الألمانية', 'ger': 'الألمانية',
      'es': 'الإسبانية', 'spa': 'الإسبانية',
      'ru': 'الروسية', 'rus': 'الروسية',
      'ku': 'الكردية', 'kur': 'الكردية',
      'und': 'غير محدد', 'unknown': 'غير محدد',
    };
    final readableLanguage = languages[language] ??
        (language.isEmpty ? '' : language.toUpperCase());
    if (readableLanguage.isNotEmpty && title.isNotEmpty &&
        title.toLowerCase() != language) {
      return '$readableLanguage - $title';
    }
    if (readableLanguage.isNotEmpty) return readableLanguage;
    if (title.isNotEmpty) return title;
    return 'مسار ${index + 1}';
  }

  Future<void> _pickAudioTrack() async {
    final tracks = player.state.tracks.audio;
    if (tracks.isEmpty) {
      _message('لا توجد مسارات صوت إضافية لهذا المصدر');
      return;
    }
    final selected = await showModalBottomSheet<AudioTrack>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sheetContext) {
        final size = MediaQuery.sizeOf(sheetContext);
        return SafeArea(
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 220, maxHeight: size.height * 0.30),
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xF2171717),
                  borderRadius: BorderRadius.circular(14),
                ),
                clipBehavior: Clip.antiAlias,
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    ListTile(title: Text(appText('مسار الصوت', 'Audio Track', 'Ses Parçası'), textAlign: TextAlign.center,
                      style: TextStyle(color: AppTheme.color('player_button'), fontSize: 14, fontWeight: FontWeight.bold))),
                    for (int index = 0; index < tracks.length; index++)
                      ListTile(
                        dense: true,
                        visualDensity: const VisualDensity(vertical: -2),
                        title: Text(_friendlyTrackLabel(tracks[index], index), textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white, fontSize: 12)),
                        onTap: () => Navigator.pop(sheetContext, tracks[index]),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
    if (selected != null) {
      await player.setAudioTrack(selected);
      await _savePlayerSetting('audio', selected.id.toString());
      _showControls();
    }
  }

  Future<void> _pickSubtitleTrack() async {
    final tracks = player.state.tracks.subtitle;
    final selected = await showModalBottomSheet<Object?>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sheetContext) {
        final size = MediaQuery.sizeOf(sheetContext);
        return SafeArea(
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 220, maxHeight: size.height * 0.30),
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xF2171717),
                  borderRadius: BorderRadius.circular(14),
                ),
                clipBehavior: Clip.antiAlias,
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    ListTile(title: Text(appText('الترجمة', 'Subtitles', 'Altyazılar'), textAlign: TextAlign.center,
                      style: TextStyle(color: AppTheme.color('player_button'), fontSize: 14, fontWeight: FontWeight.bold))),
                    ListTile(
                      dense: true,
                      visualDensity: const VisualDensity(vertical: -2),
                      leading: Icon(Icons.folder_open_rounded, color: AppTheme.color('player_button'), size: 18),
                      title: Text(appText('تحميل ترجمة من الجهاز', 'Load Subtitle File', 'Cihazdan Altyazı Yükle'), textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: 12)),
                      onTap: () => Navigator.pop(sheetContext, '__local_subtitle__'),
                    ),
                    ListTile(
                      dense: true,
                      visualDensity: const VisualDensity(vertical: -2),
                      leading: Icon(Icons.link_rounded, color: AppTheme.color('player_button'), size: 18),
                      title: Text(appText('إضافة ترجمة من رابط', 'Load Subtitle from URL', 'URL ile Altyazı Yükle'), textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: 12)),
                      onTap: () => Navigator.pop(sheetContext, '__url_subtitle__'),
                    ),
                    ListTile(
                      dense: true,
                      visualDensity: const VisualDensity(vertical: -2),
                      title: Text(appText('إيقاف الترجمة', 'Turn Subtitles Off', 'Altyazıları Kapat'), textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: 12)),
                      onTap: () => Navigator.pop(sheetContext, SubtitleTrack.no()),
                    ),
                    for (int index = 0; index < tracks.length; index++)
                      ListTile(
                        dense: true,
                        visualDensity: const VisualDensity(vertical: -2),
                        title: Text(_friendlyTrackLabel(tracks[index], index), textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white, fontSize: 12)),
                        onTap: () => Navigator.pop(sheetContext, tracks[index]),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
    if (selected == '__local_subtitle__') {
      await _pickLocalSubtitle();
      return;
    }
    if (selected == '__url_subtitle__') {
      await _pickSubtitleFromUrl();
      return;
    }
    if (selected is SubtitleTrack) {
      await player.setSubtitleTrack(selected);
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('${_settingsPrefix}_external_subtitle');
      await _savePlayerSetting('subtitle', selected.id.toString());
      _showControls();
    }
  }

  Future<void> _pickLocalSubtitle() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['srt', 'ass', 'ssa', 'vtt', 'sub', 'smi', 'txt'],
        allowMultiple: false,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final picked = result.files.single;
      var bytes = picked.bytes;
      if (bytes == null && picked.path != null) {
        bytes = await File(picked.path!).readAsBytes();
      }
      if (bytes == null || bytes.isEmpty) {
        _message('ملف الترجمة فارغ أو تعذر قراءته');
        return;
      }
      final temporaryDirectory = await getTemporaryDirectory();
      final subtitleDirectory = Directory(
        '${temporaryDirectory.path}${Platform.pathSeparator}shamtv_subtitles',
      );
      await subtitleDirectory.create(recursive: true);
      final safeName = picked.name.replaceAll(
        RegExp(r'[^A-Za-z0-9._-]'),
        '_',
      );
      final subtitleFile = File(
        '${subtitleDirectory.path}${Platform.pathSeparator}${DateTime.now().microsecondsSinceEpoch}_$safeName',
      );
      await subtitleFile.writeAsBytes(bytes, flush: true);
      await player.setSubtitleTrack(
        SubtitleTrack.uri(subtitleFile.path, title: picked.name),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        '${_settingsPrefix}_external_subtitle',
        subtitleFile.path,
      );
      await prefs.remove('${_settingsPrefix}_subtitle');
      _message('تم تحميل الترجمة: ${picked.name}');
      _showControls();
    } catch (e) {
      _message('تعذر تحميل ملف الترجمة: $e');
    }
  }

  Future<void> _pickSubtitleFromUrl() async {
    final urlController = TextEditingController();
    try {
      final enteredUrl = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: AppTheme.color('player_channelBackground'),
          title: Text(
            appText('رابط ملف الترجمة', 'Subtitle URL', 'Altyazı URL\'si'),
            style: TextStyle(color: Colors.white),
          ),
          content: TextField(
            controller: urlController,
            keyboardType: TextInputType.url,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              hintText: 'https://example.com/subtitle.srt',
              hintStyle: const TextStyle(color: Colors.white38),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(appText('إلغاء', 'Cancel', 'İptal')),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: AppTheme.color('player_button')),
              onPressed: () => Navigator.pop(dialogContext, urlController.text.trim()),
              child: Text(appText('تحميل', 'Load', 'Yükle')),
            ),
          ],
        ),
      );
      if (enteredUrl == null || enteredUrl.isEmpty) return;
      final uri = Uri.tryParse(enteredUrl);
      if (uri == null ||
          !uri.hasAuthority ||
          (uri.scheme != 'http' && uri.scheme != 'https')) {
        _message('أدخل رابط ترجمة صحيحاً يبدأ بـ http أو https');
        return;
      }
      await player.setSubtitleTrack(
        SubtitleTrack.uri(
          uri.toString(),
          title: uri.pathSegments.isNotEmpty
              ? uri.pathSegments.last
              : 'External Subtitle',
        ),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        '${_settingsPrefix}_external_subtitle',
        uri.toString(),
      );
      await prefs.remove('${_settingsPrefix}_subtitle');
      _message('تم تحميل الترجمة الخارجية');
      _showControls();
    } catch (e) {
      _message('تعذر تحميل الترجمة من الرابط: $e');
    } finally {
      urlController.dispose();
    }
  }

  void _message(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: AppTheme.color('player_serverBackground')),
    );
  }

  Future<void> _switchServer(int index) async {
    if (index < 0 || index >= _runtimeServers.length ||
        index == currentServerIndex) return;
    final rawUrl = valueOf(_runtimeServers[index]['stream_url']).trim();
    if (rawUrl.isEmpty) {
      _message('رابط هذا السيرفر غير متوفر');
      return;
    }

    var url = rawUrl;
    if (widget.contentType == 'channel') {
      final prepared = await _prepareChannelServerUrl(rawUrl, index);
      if (prepared == null || prepared.isEmpty) {
        _message('تعذر تجهيز رابط البث من هذا السيرفر');
        return;
      }
      url = prepared;
    } else if (!StreamSourceDetector.isDirectMediaUrl(url)) {
      await _setLandscape(true);
      await Navigator.push(context, MaterialPageRoute(
        builder: (_) => ShamTVWebPage(
          url: url,
          title: widget.title,
          playerOnly: true,
          returnToPlayer: true,
        ),
      ));
      if (mounted && !widget.embedded) {
        await _setLandscape(true);
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      }
      return;
    }

    controlsTimer?.cancel();
    _failedServers
      ..clear()
      ..add(currentServerIndex);
    setState(() {
      currentServerIndex = index;
      opening = true;
      error = null;
      controlsVisible = true;
    });
    await _open(url);
  }

  Widget _serverButton(int index) {
    final active = index == currentServerIndex;
    final name = valueOf(_runtimeServers[index]['server_name'], 'السيرفر ${index + 1}');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Tooltip(
        message: name,
        child: Material(
          color: active
              ? AppTheme.color('player_serverSelected')
              : AppTheme.color('player_serverBackground'),
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: () => _switchServer(index),
            child: SizedBox(
              width: 36,
              height: 36,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(name.trim().isEmpty ? 'S${index + 1}' : name.trim().toUpperCase(),
                      maxLines: 1,
                      style: TextStyle(
                        color: active
                            ? AppTheme.color('player_serverSelectedText')
                            : AppTheme.color('player_serverText'),
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

void _toggleControlsLock() {
    controlsTimer?.cancel();
    setState(() {
      controlsLocked = !controlsLocked;
      controlsVisible = true;
    });
    if (!controlsLocked) _showControls();
  }

  Widget _toolButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white, size: 19),
            const SizedBox(height: 4),
            Text(label, style: TextStyle(color: Colors.white70, fontSize: 9)),
          ],
        ),
      ),
    );
  }

  void _cycleVideoFit() {
    if (widget.contentType == 'channel' && _adminChannelFitMode != null && _adminChannelFitMode! >= 0) return;
    setState(() => videoFitMode = (videoFitMode + 1) % 3);
    _savePlayerSetting('fit', videoFitMode);
    _showControls();
  }

  BoxFit get _currentVideoFit {
    switch (videoFitMode) {
      case 1:
        return BoxFit.cover;
      case 2:
        return BoxFit.fill;
      default:
        return BoxFit.contain;
    }
  }

  String get _videoFitTooltip {
    switch (videoFitMode) {
      case 1:
        return 'ملء الشاشة مع قص';
      case 2:
        return 'تمديد الصورة';
      default:
        return 'احتواء كامل';
    }
  }

  @override
  void dispose() {
    controlsTimer?.cancel();
    _positionSubscription?.cancel();
    _tracksSubscription?.cancel();
    _saveProgressAtPosition(player.state.position);
    _savePlayerSetting('rate', player.state.rate);
    _savePlayerSetting('fit', videoFitMode);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    unawaited(applyAppOrientationPolicy());
    player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: AppTheme.color('player_background'),
        body: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggleControls,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (!opening)
                      Video(
                        controller: controller,
                        fit: _currentVideoFit,
                        controls: NoVideoControls,
                      ),
                    if (!opening && widget.contentType == 'channel')
                      ValueListenableBuilder<Map<String, dynamic>?>(
                        valueListenable: TvChannelOverlayService.editorPreview,
                        builder: (context, preview, _) {
                          final isOwnDraft = AuthService.isAdmin && preview != null &&
                              preview['channel_id'] == _currentChannelId && preview['items'] is List;
                          final visibleItems = isOwnDraft
                              ? (preview!['items'] as List).whereType<Map>()
                                  .map((item) => Map<String, dynamic>.from(item)).toList()
                              : _channelOverlayItems;
                          return visibleItems.isEmpty
                              ? const SizedBox.shrink()
                              : Positioned.fill(child: TvChannelOverlayLayer(items: visibleItems));
                        },
                      ),
                    if (opening)
                      Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircularProgressIndicator(color: AppTheme.color('player_button')),
                            const SizedBox(height: 14),
                            Text(
                              loadingMessage ?? 'جاري تشغيل المحتوى…',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (error != null && !opening)
                      Center(
                        child: Container(
                          margin: const EdgeInsets.all(28),
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: const Color(0xE6191919),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: Colors.redAccent.withValues(alpha: 0.55)),
                          ),
                          child: Text(
                            'تعذر تشغيل البث\\n$error',
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.white, fontSize: 13),
                          ),
                        ),
                      ),
                    if (controlsLocked)
                      Positioned(
                        bottom: 20,
                        left: 0,
                        right: 0,
                        child: SafeArea(
                          child: Center(
                            child: Material(
                              color: Colors.black.withOpacity(0.78),
                              shape: const StadiumBorder(),
                              child: TextButton.icon(
                                onPressed: _toggleControlsLock,
                                icon: Icon(Icons.lock_open_rounded, color: AppTheme.color('player_button')),
                                label: Text(appText('فتح القفل', 'Unlock', 'Kilidi Aç'),
                                    style: TextStyle(color: Colors.white)),
                              ),
                            ),
                          ),
                        ),
                      )
                    else
                      AnimatedOpacity(
                        opacity: controlsVisible ? 1 : 0,
                        duration: const Duration(milliseconds: 250),
                        child: IgnorePointer(
                          ignoring: !controlsVisible,
                          child: Container(
                            decoration: const BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Color(0xE6000000),
                                  Color(0x22000000),
                                  Colors.transparent,
                                  Color(0x33000000),
                                  Color(0xF0000000),
                                ],
                                stops: [0, 0.18, 0.48, 0.72, 1],
                              ),
                            ),
                            child: SafeArea(
                              child: Column(
                                children: [
                                  SizedBox(
                                    height: 50,
                                    child: Stack(
                                      children: [
                                        if (_liveChannelQueue.isNotEmpty)
                                          Positioned(
                                            left: 2, top: 0, bottom: 0,
                                            child: IconButton(
                                              tooltip: 'قائمة الباقات والقنوات',
                                              onPressed: () {
                                                setState(() => _channelListVisible = !_channelListVisible);
                                                if (_channelListVisible) _showControls();
                                              },
                                              icon: Icon(
                                                _channelListVisible ? Icons.menu_open_rounded : Icons.menu_rounded,
                                                color: AppTheme.color('player_button'), size: 27,
                                              ),
                                            ),
                                          ),
                                        if (_runtimeServers.length > 1)
                                          Positioned.fill(
                                            child: Center(
                                              child: ConstrainedBox(
                                                constraints: const BoxConstraints(maxWidth: 250),
                                                child: SingleChildScrollView(
                                                  scrollDirection: Axis.horizontal,
                                                  child: Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      for (int index = 0; index < _runtimeServers.length; index++)
                                                        _serverButton(index),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        Positioned(
                                          right: 0, top: 0, bottom: 0,
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              if (!widget.embedded)
                                                _controlButton(
                                                  icon: Icons.home_rounded,
                                                  size: 22,
                                                  onTap: () => Navigator.of(context).popUntil((route) => route.isFirst),
                                                ),
                                              _controlButton(
                                                icon: widget.embedded ? Icons.close_rounded : Icons.arrow_back_rounded,
                                                size: 22,
                                                onTap: widget.embedded ? (widget.onClose ?? () {}) : () => Navigator.pop(context),
                                              ),
                                              const SizedBox(width: 8),
                                              SizedBox(
                                                width: 150,
                                                child: Column(
                                                  mainAxisAlignment: MainAxisAlignment.center,
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    Text(_currentChannelTitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                                                      style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold)),
                                                    Text('SHAM TV PLAYER', style: TextStyle(color: AppTheme.color('player_primary'), fontSize: 9, letterSpacing: 2, fontWeight: FontWeight.w700)),
                                                  ],
                                                ),
                                              ),
                                              if (widget.contentType == 'channel' && AuthService.isAdmin)
                                                IconButton(
                                                  tooltip: 'تعديل طبقات البث لهذه القناة',
                                                  onPressed: _editCurrentChannelOverlay,
                                                  icon: Icon(Icons.layers_rounded, color: AppTheme.color('player_button'), size: 22),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Spacer(),
                                  StreamBuilder<bool>(
                                    stream: player.stream.playing,
                                    builder: (context, snapshot) {
                                      final playing = snapshot.data ?? false;
                                      return Row(
                                        mainAxisAlignment: MainAxisAlignment.center,
                                        children: [
                                          if (widget.contentType == 'episode' && widget.episodeIndex > 0)
                                            _controlButton(icon: Icons.skip_previous_rounded, size: 30,
                                              onTap: () => _playAdjacentEpisode(widget.episodeIndex - 1)),
                                          if (widget.contentType == 'episode' && widget.episodeIndex > 0)
                                            const SizedBox(width: 10),
                                          _controlButton(
                                            icon: Icons.replay_10_rounded,
                                            size: 38,
                                            onTap: () {
                                              final next = player.state.position - const Duration(seconds: 10);
                                              player.seek(next.isNegative ? Duration.zero : next);
                                              _showControls();
                                            },
                                          ),
                                          const SizedBox(width: 30),
                                          Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              _controlButton(
                                                icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                                size: 38,
                                                onTap: () async {
                                                  await player.playOrPause();
                                                  _showControls();
                                                },
                                                filled: false,
                                              ),
                                              const SizedBox(height: 7),
                                              StreamBuilder<bool>(
                                                stream: player.stream.buffering,
                                                builder: (context, snapshot) {
                                                  if (snapshot.data != true || player.state.playing) {
                                                    return const SizedBox.shrink();
                                                  }
                                                  return SizedBox(
                                                    width: 12,
                                                    height: 12,
                                                    child: CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                      color: Colors.white,
                                                    ),
                                                  );
                                                },
                                              ),
                                            ],
                                          ),
                                          const SizedBox(width: 30),
                                          _controlButton(
                                            icon: Icons.forward_10_rounded,
                                            size: 38,
                                            onTap: () {
                                              player.seek(player.state.position + const Duration(seconds: 10));
                                              _showControls();
                                            },
                                          ),
                                          if (widget.contentType == 'episode' && widget.episodeIndex >= 0 && widget.episodeIndex < widget.episodeQueue.length - 1)
                                            const SizedBox(width: 10),
                                          if (widget.contentType == 'episode' && widget.episodeIndex >= 0 && widget.episodeIndex < widget.episodeQueue.length - 1)
                                            _controlButton(icon: Icons.skip_next_rounded, size: 30,
                                              onTap: () => _playAdjacentEpisode(widget.episodeIndex + 1)),
                                        ],
                                      );
                                    },
                                  ),
                                  const Spacer(),
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(22, 0, 22, 12),
                                    child: StreamBuilder<Duration>(
                                      stream: player.stream.position,
                                      builder: (context, positionSnapshot) {
                                        final position = positionSnapshot.data ?? Duration.zero;
                                        return StreamBuilder<Duration>(
                                          stream: player.stream.duration,
                                          builder: (context, durationSnapshot) {
                                            final duration = durationSnapshot.data ?? Duration.zero;
                                            final max = duration.inMilliseconds > 0
                                                ? duration.inMilliseconds.toDouble()
                                                : 1.0;
                                            final current = seeking
                                                ? seekValue
                                                : position.inMilliseconds.toDouble().clamp(0.0, max).toDouble();
                                            return Column(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                SliderTheme(
                                                  data: SliderTheme.of(context).copyWith(
                                                    trackHeight: 3.5,
                                                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                                                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                                                  ),
                                                  child: Slider(
                                                    value: current.clamp(0.0, max).toDouble(),
                                                    max: max,
                                                    activeColor: AppTheme.color('player_progress'),
                                                    inactiveColor: AppTheme.color('player_border'),
                                                    onChangeStart: duration == Duration.zero
                                                        ? null
                                                        : (value) {
                                                            setState(() {
                                                              seeking = true;
                                                              seekValue = value;
                                                            });
                                                            controlsTimer?.cancel();
                                                          },
                                                    onChanged: duration == Duration.zero
                                                        ? null
                                                        : (value) => setState(() => seekValue = value),
                                                    onChangeEnd: duration == Duration.zero
                                                        ? null
                                                        : (value) {
                                                            player.seek(Duration(milliseconds: value.round()));
                                                            setState(() => seeking = false);
                                                            _showControls();
                                                          },
                                                  ),
                                                ),
                                                Row(
                                                  children: [
                                                    Text(_time(position),
                                                        style: TextStyle(color: Colors.white70, fontSize: 9)),
                                                    const Spacer(),
                                                    Text(_time(duration),
                                                        style: TextStyle(color: Colors.white70, fontSize: 9)),
                                                  ],
                                                ),
                                                const SizedBox(height: 8),
                                                Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                                  decoration: BoxDecoration(
                                                    color: Colors.white.withOpacity(0.07),
                                                    borderRadius: BorderRadius.circular(16),
                                                    border: Border.all(color: Colors.white12),
                                                  ),
                                                  child: Row(
                                                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                                                    children: [
                                                      StreamBuilder<bool>(
                                                        stream: player.stream.buffering,
                                                        builder: (context, snapshot) {
                                                          final buffering = snapshot.data == true;
                                                          return _toolButton(
                                                            icon: Icons.wifi_tethering_rounded,
                                                            label: buffering
                                                                ? appText('جاري التحميل', 'Buffering', 'Yükleniyor')
                                                                : appText('متصل بالبث', 'Connected', 'Bağlandı'),
                                                            onTap: _showControls,
                                                          );
                                                        },
                                                      ),
                                                      if (_qualityVariants.length > 1 || _dashQualityTracks.length > 1)
                                                        _toolButton(
                                                          icon: Icons.hd_rounded,
                                                          label: _selectedQualityVariant?.label ??
                                                              (_isDashPlayback && player.state.track.video.id != 'auto'
                                                                  ? _dashQualityLabel(player.state.track.video)
                                                                  : appText('تلقائي', 'Auto', 'Otomatik')),
                                                          onTap: _pickQuality,
                                                        ),
                               _toolButton(
                                                        icon: Icons.audiotrack_rounded,
                                                        label: appText('الصوت', 'Audio', 'Ses'),
                                                        onTap: _pickAudioTrack,
                                                      ),
                                                      _toolButton(
                                                        icon: Icons.subtitles_rounded,
                                                        label: appText('الترجمة', 'Subtitles', 'Altyazılar'),
                                                        onTap: _pickSubtitleTrack,
                                                      ),
                                                      _toolButton(
                                                        icon: Icons.speed_rounded,
                                                        label: '${player.state.rate}x',
                                                        onTap: _pickSpeed,
                                                      ),
                                                      if (widget.contentType != 'channel' ||
                                                          _adminChannelFitMode == null ||
                                                          _adminChannelFitMode! < 0)
                                                        _toolButton(
                                                          icon: Icons.fit_screen_rounded,
                                                          label: appText('حجم الصورة', 'Picture Size', 'Görüntü Boyutu'),
                                                          onTap: _cycleVideoFit,
                                                        ),
                                                      _toolButton(
                                                        icon: controlsLocked
                                                            ? Icons.lock_open_rounded
                                                            : Icons.lock_outline_rounded,
                                                        label: controlsLocked ? appText('فتح القفل', 'Unlock', 'Kilidi Aç') : appText('قفل اللمس', 'Lock Touch', 'Dokunmayı Kilitle'),
                                                        onTap: _toggleControlsLock,
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ],
                                            );
                                          },
                                        );
                                      },
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (_channelListVisible && _liveChannelQueue.isNotEmpty)
                      Positioned.fill(
                        child: GestureDetector(
                          onTap: () => setState(() => _channelListVisible = false),
                          child: Container(color: Colors.black45),
                        ),
                      ),
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      left: _channelListVisible && _liveChannelQueue.isNotEmpty
                          ? 0
                          : -MediaQuery.sizeOf(context).width,
                      top: _channelListVisible
                          ? MediaQuery.sizeOf(context).height * (1 - _channelListHeightFactor) / 2
                          : 0,
                      bottom: _channelListVisible
                          ? MediaQuery.sizeOf(context).height * (1 - _channelListHeightFactor) / 2
                          : 0,
                      width: (widget.liveTvCinemaMode ? _channelListWidth * 1.6 : _channelListWidth).clamp(220.0, MediaQuery.sizeOf(context).width * 0.92).toDouble(),
                      child: IgnorePointer(
                        ignoring: !_channelListVisible || _liveChannelQueue.isEmpty,
                        child: Material(
                          color: AppTheme.color('player_channelBackground').withOpacity(_channelListOpacity),
                          elevation: 18,
                          child: SafeArea(
                            child: Column(
                              children: [
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
                                  child: Row(
                                    children: [
                                      Icon(Icons.live_tv_rounded, color: AppTheme.color('player_button'), size: 21),
                                      const SizedBox(width: 9),
                                      Expanded(
                                        child: Text(
                                          appText('قنوات الباقة', 'Package Channels', 'Paket Kanalları'),
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 15,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ),
                                      if (AuthService.isAdmin)
                                        PopupMenuButton<String>(
                                          tooltip: 'إضافة', color: AppTheme.color('player_channelBackground'),
                                          icon: Icon(Icons.add_circle_outline_rounded, color: AppTheme.color('player_button')),
                                          onSelected: (value) { if (value == 'package') _addLivePackageFromPlayer(); if (value == 'channel') _addLiveChannelFromPlayer(); },
                                          itemBuilder: (_) => const [
                                            PopupMenuItem(value: 'package', child: Text('إضافة باقة', style: TextStyle(color: Colors.white))),
                                            PopupMenuItem(value: 'channel', child: Text('إضافة قناة', style: TextStyle(color: Colors.white))),
                                          ],
                                        ),
                                      IconButton(
                                        tooltip: appText('إغلاق', 'Close', 'Kapat'),
                                        onPressed: () => setState(() => _channelListVisible = false),
                                        icon: const Icon(Icons.close_rounded, color: Colors.white70),
                                      ),
                                    ],
                                  ),
                                ),
                                Divider(height: 1, color: AppTheme.color('player_divider')),
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
                                  child: TextField(
                                    onChanged: (value) => setState(() => _channelSearchQuery = value),
                                    style: const TextStyle(color: Colors.white, fontSize: 13),
                                    decoration: InputDecoration(
                                      hintText: 'ابحث عن قناة ضمن جميع الباقات...',
                                      hintStyle: const TextStyle(color: Colors.white54, fontSize: 12),
                                      prefixIcon: Icon(Icons.search_rounded, color: AppTheme.color('player_button'), size: 20),
                                      isDense: true,
                                      filled: true,
                                      fillColor: Colors.white.withOpacity(0.07 * _channelListOpacity),
                                      contentPadding: const EdgeInsets.symmetric(vertical: 9, horizontal: 10),
                                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(9), borderSide: BorderSide.none),
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Row(
                                    textDirection: TextDirection.ltr,
                                    children: [
                                      if (widget.liveTvCinemaMode && _livePackages.isNotEmpty)
                                        SizedBox(
                                          width: 132,
                                          child: ListView(
                                            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 5),
                                            children: _livePackages.where((package) => AuthService.isAdmin || !_hiddenLivePackageIds.contains(valueOf(package['id']))).map((package) {
                                              final packageId = package['id']?.toString() ?? '';
                                              final activePackage = packageId == _selectedLivePackageId;
                                              return Padding(
                                                padding: const EdgeInsets.only(bottom: 6),
                                                child: Material(
                                                  color: activePackage ? AppTheme.color('player_channelSelected').withOpacity(0.22 * _channelListOpacity) : AppTheme.color('player_channelBackground').withOpacity(0.65 * _channelListOpacity),
                                                  borderRadius: BorderRadius.circular(7),
                                                  child: InkWell(
                                                    onTap: () => _selectLivePackageInPlayer(packageId),
                                                    onLongPress: AuthService.isAdmin ? () => _showLivePackageActions(package) : null,
                                                    child: Padding(
                                                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
                                                      child: Row(
                                                        children: [
                                                          Expanded(child: Text(package['name']?.toString() ?? 'باقة', maxLines: 2, overflow: TextOverflow.ellipsis,
                                                            style: TextStyle(color: activePackage ? AppTheme.color('player_selectedText') : AppTheme.color('player_channelText'), fontSize: 11, fontWeight: activePackage ? FontWeight.bold : FontWeight.normal))),
                                                          if (AuthService.isAdmin && _hiddenLivePackageIds.contains(packageId))
                                                            const Icon(Icons.visibility_off_rounded, color: Colors.orangeAccent, size: 14),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              );
                                            }).toList(),
                                          ),
                                        ),
                                      if (widget.liveTvCinemaMode)
                                        VerticalDivider(width: 1, color: AppTheme.color('player_divider')),
                                      Expanded(
                                        child: ListView.separated(
                                          padding: const EdgeInsets.symmetric(vertical: 2),
                                          itemCount: _visibleLiveChannels.length,
                                    separatorBuilder: (_, __) => const SizedBox.shrink(),
                                    itemBuilder: (context, index) {
                                      final channel = _visibleLiveChannels[index];
                                      final active = valueOf(channel['id']) == _currentChannelId;
                                      final channelName = valueOf(
                                        channel['name'],
                                        appText('قناة ${index + 1}', 'Channel ${index + 1}', 'Kanal ${index + 1}'),
                                      );
                                      return Material(
                                        color: active ? AppTheme.color('player_channelSelected').withOpacity(0.16 * _channelListOpacity) : Colors.transparent,
                                        child: InkWell(
                                          onTap: () => _selectLiveChannelFromList(channel),
                                          onLongPress: AuthService.isAdmin ? () => _showLiveChannelActionsFromList(channel) : null,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                                            child: Row(
                                              children: [
                                                if (active)
                                                  Icon(Icons.equalizer_rounded, color: AppTheme.color('player_button'), size: 19)
                                                else
                                                  const Icon(Icons.play_arrow_rounded, color: Colors.white54, size: 19),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Text(
                                                    channelName,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      color: active ? AppTheme.color('player_selectedText') : AppTheme.color('player_channelText'),
                                                      fontSize: _channelListFontSize,
                                                      fontWeight: active ? FontWeight.bold : FontWeight.w500,
                                                    ),
                                                  ),
                                                ),
                                                IconButton(
                                                  tooltip: _favoriteLiveChannelIds.contains(valueOf(channel['id'])) ? 'إزالة من المفضلة' : 'إضافة للمفضلة',
                                                  visualDensity: VisualDensity.compact,
                                                  onPressed: () => _toggleLiveFavorite(channel),
                                                  icon: Icon(
                                                    _favoriteLiveChannelIds.contains(valueOf(channel['id'])) ? Icons.star_rounded : Icons.star_border_rounded,
                                                    color: AppTheme.color('player_button'),
                                                    size: 19,
                                                  ),
                                                ),
                                                if (AuthService.isAdmin && _hiddenLiveChannelIds.contains(valueOf(channel['id'])))
                                                  const Icon(Icons.visibility_off_rounded, color: Colors.orangeAccent, size: 15),
                                                if (active)
                                                  Container(
                                                    width: 6,
                                                    height: 6,
                                                    decoration: BoxDecoration(color: AppTheme.color('player_button'), shape: BoxShape.circle),
                                                  ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      );
                                          },
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (_welcomeVisible)
                      Positioned.fill(
                        child: Material(
                          color: Colors.black.withOpacity(0.78),
                          child: SafeArea(
                            child: Center(
                              child: GestureDetector(
                                onTap: () {},
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 520),
                                  child: Container(
                                    margin: const EdgeInsets.all(22),
                                    padding: const EdgeInsets.all(22),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF171717),
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(color: AppTheme.color('player_button').withOpacity(0.75), width: 1.2),
                                      boxShadow: const [
                                        BoxShadow(color: Colors.black54, blurRadius: 24, spreadRadius: 2),
                                      ],
                                    ),
                                    child: Directionality(
                                      textDirection: TextDirection.rtl,
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(Icons.waving_hand_rounded, color: AppTheme.color('player_button'), size: 34),
                                          const SizedBox(height: 10),
                                          Text(
                                            'أهلاً وسهلاً بكم',
                                            style: TextStyle(color: AppTheme.color('player_button'), fontSize: 20, fontWeight: FontWeight.bold),
                                          ),
                                          const SizedBox(height: 14),
                                          Text(
                                            _welcomeMessage,
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(color: Colors.white, height: 1.8, fontSize: 15),
                                          ),
                                          const SizedBox(height: 14),
                                          CheckboxListTile(
                                            contentPadding: EdgeInsets.zero,
                                            value: _welcomeDontShowAgain,
                                            activeColor: AppTheme.color('player_button'),
                                            checkColor: Colors.black,
                                            controlAffinity: ListTileControlAffinity.leading,
                                            title: const Text(
                                              'عدم إظهارها مرة أخرى',
                                              style: TextStyle(color: Colors.white, fontSize: 13),
                                            ),
                                            onChanged: (value) => setState(() => _welcomeDontShowAgain = value == true),
                                          ),
                                          const SizedBox(height: 8),
                                          SizedBox(
                                            width: double.infinity,
                                            child: ElevatedButton(
                                              style: ElevatedButton.styleFrom(
                                                backgroundColor: AppTheme.color('player_button'),
                                                foregroundColor: Colors.black,
                                                padding: const EdgeInsets.symmetric(vertical: 12),
                                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                              ),
                                              onPressed: _closePlaybackWelcome,
                                              child: const Text('إغلاق', style: TextStyle(fontWeight: FontWeight.bold)),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _controlButton({
    required IconData icon,
    required double size,
    required VoidCallback onTap,
    bool filled = false,
  }) {
    return Material(
      color: filled
          ? AppTheme.color('player_button').withOpacity(0.95)
          : AppTheme.color('player_panel').withOpacity(0.88),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: SizedBox(
          width: size + 12,
          height: size + 12,
          child: Icon(icon, color: AppTheme.color('player_text'), size: size),
        ),
      ),
    );
  }
}


/// Supported hosted-video providers. Pages that do not expose a public direct
/// media URL remain playable through their own interactive embed in WebView.
class ShamTVVideoProviders {
  static const Map<String, List<String>> _hosts = {
    'VOE': ['voe.sx', 'voe.to'],
    'DoodStream': ['doodstream.com', 'dood.to', 'dood.so', 'dood.la', 'dood.ws', 'dood.pm', 'dood.re'],
    'Streamtape': ['streamtape.com', 'streamtape.to', 'streamtape.net', 'streamtape.cc', 'streamtape.site'],
    'MixDrop': ['mixdrop.co', 'mixdrop.to', 'mixdrop.ag', 'mixdrop.is', 'mixdrop.bz'],
    'FileMoon': ['filemoon.sx', 'filemoon.to', 'filemoon.in'],
    'Vidoza': ['vidoza.net', 'vidoza.org'],
    'Vidmoly': ['vidmoly.to', 'vidmoly.me'],
    'StreamWish': ['streamwish.to', 'streamwish.com', 'streamwish.site'],
    'Netu.tv': ['netu.tv', 'netu.io'],
    'VK Video': ['vk.com', 'vkvideo.ru'],
    'OK.ru': ['ok.ru'],
  };

  static String? detect(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return null;
    final rawHost = uri.host.toLowerCase();
    final host = rawHost.startsWith('www.') ? rawHost.substring(4) : rawHost;
    for (final entry in _hosts.entries) {
      if (entry.value.any((domain) => host == domain || host.endsWith('.$domain'))) {
        return entry.key;
      }
    }
    return null;
  }

  /// MySeed wraps the original VOE URL in a Base64 id query parameter.
  /// Decode only known VOE hosts; leave all other URLs untouched.
  static String normalize(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return raw;
    final host = uri.host.toLowerCase();
    if (host != 'myseed.tv' && host != 'www.myseed.tv') return raw;
    final encoded = uri.queryParameters['id'];
    if (encoded == null || encoded.isEmpty) return raw;
    try {
      final decoded = utf8.decode(base64Url.decode(base64Url.normalize(encoded)));
      final target = Uri.tryParse(decoded.trim());
      if (target == null || target.scheme != 'https' || !target.hasAuthority) return raw;
      final targetHost = target.host.toLowerCase();
      if (targetHost != 'voe.sx' && targetHost != 'www.voe.sx' &&
          targetHost != 'voe.to' && targetHost != 'www.voe.to') return raw;
      return target.toString();
    } catch (_) {
      return raw;
    }
  }
}
class ShamTVServerResolverPage extends StatefulWidget {
  final String url;
  final String title;
  final Map<String, String> headers;

  const ShamTVServerResolverPage({
    super.key,
    required this.url,
    required this.title,
    this.headers = const {},
  });

  @override
  State<ShamTVServerResolverPage> createState() => _ShamTVServerResolverPageState();
}

class _ShamTVServerResolverPageState extends State<ShamTVServerResolverPage> {
  late final WebViewController controller;
  Timer? timeoutTimer;
  String currentUrl = '';
  String get providerName => ShamTVVideoProviders.detect(widget.url) ?? 'مشغّل الفيديو';
  bool checking = false;
  bool fallbackVisible = false;
  int navigationDepth = 0;
  int scanAttempts = 0;
  final Set<String> visitedUrls = <String>{};

  static const String _scanScript = r'''
(() => {
  const media = new Set();
  const frames = [];
  const addMedia = raw => {
    if (!raw || typeof raw !== 'string') return;
    try {
      const u = new URL(raw.trim(), location.href);
      if (!/^https?:$/i.test(u.protocol)) return;
      if (/\.(m3u8|mp4|m4v|mkv|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|mp3|aac|m4a|ogg|wav)(?:$|[?#])/i.test(u.href)) {
        media.add(u.href.split('#')[0]);
      }
    } catch (_) {}
  };
  document.querySelectorAll('video, audio, source').forEach(el => {
    addMedia(el.currentSrc || el.src || el.getAttribute('src') ||
      el.getAttribute('data-src') || el.getAttribute('data-file'));
  });
  try {
    performance.getEntriesByType('resource').forEach(entry => addMedia(entry.name));
  } catch (_) {}

  // Read public source metadata exposed by common HTML5 player APIs.
  // This only inspects values already exposed to the page; it does not
  // bypass DRM, authentication, encrypted media, or access controls.
  const addPlayerValue = value => {
    if (!value) return;
    if (typeof value === 'string') { addMedia(value); return; }
    if (Array.isArray(value)) { value.slice(0, 40).forEach(addPlayerValue); return; }
    if (typeof value !== 'object') return;
    Object.keys(value).slice(0, 80).forEach(key => {
      const item = value[key];
      if (/^(file|src|source|sources|hls|playlist|manifest|url|currentSrc|media)$/i.test(key)) {
        if (typeof item === 'string' || Array.isArray(item)) addPlayerValue(item);
        else if (item && typeof item === 'object') addPlayerValue(item);
      }
    });
  };
  try {
    if (typeof window.jwplayer === 'function') {
      const jw = window.jwplayer();
      if (jw) {
        if (typeof jw.getPlaylist === 'function') addPlayerValue(jw.getPlaylist());
        if (typeof jw.getConfig === 'function') addPlayerValue(jw.getConfig());
      }
    }
  } catch (_) {}
  try {
    if (window.videojs && typeof window.videojs.getPlayers === 'function') {
      Object.values(window.videojs.getPlayers()).forEach(player => {
        try {
          if (typeof player.currentSrc === 'function') addMedia(player.currentSrc());
          if (typeof player.src === 'function') addPlayerValue(player.src());
          if (typeof player.currentSources === 'function') addPlayerValue(player.currentSources());
        } catch (_) {}
      });
    }
  } catch (_) {}
  try {
    const globals = [window.player, window.theoplayer, window.kalturaPlayer,
      window.flowplayer, window.clapprPlayer, window.mangomoloPlayer];
    globals.forEach(player => {
      if (!player || typeof player !== 'object') return;
      try {
        if (typeof player.currentSrc === 'function') addMedia(player.currentSrc());
        if (typeof player.getSource === 'function') addPlayerValue(player.getSource());
        if (typeof player.getSources === 'function') addPlayerValue(player.getSources());
        if (typeof player.getConfig === 'function') addPlayerValue(player.getConfig());
        if (player.source) addPlayerValue(player.source);
        if (player.sources) addPlayerValue(player.sources);
        if (player.options) addPlayerValue(player.options);
        if (player.config) addPlayerValue(player.config);
      } catch (_) {}
    });
  } catch (_) {}
  const html = document.documentElement ? document.documentElement.innerHTML : '';
  const patterns = [
    /https?:\/\/[^\s"'<>\\]+?\.(?:m3u8|mp4|m4v|mkv|mpd|ts)(?:\?[^\s"'<>\\]*)?/ig,
    /(?:file|src|source|hls|playlist)\s*[:=]\s*["']([^"']+)["']/ig
  ];
  patterns.forEach((pattern, index) => {
    let match, count = 0;
    while ((match = pattern.exec(html)) && count++ < 80) {
      addMedia(index === 0 ? match[0] : match[1]);
    }
  });
  [...document.querySelectorAll('iframe, frame')].forEach(el => {
    const rect = el.getBoundingClientRect();
    const raw = el.src || el.getAttribute('src') || el.getAttribute('data-src');
    const hint = ((el.id || '') + ' ' + (el.className || '') + ' ' + (el.title || '')).toLowerCase();
    const ad = /advert|(^|[\s_-])(ad|ads|banner|popup|promo)([\s_-]|$)/i.test(hint);
    if (!raw || ad || (rect.width < 100 && rect.height < 70)) return;
    try {
      const u = new URL(raw, location.href);
      if (/^https?:$/.test(u.protocol)) {
        frames.push({url:u.href, score:(/player|video|embed|stream|watch/i.test(hint) ? 100000 : 0) + rect.width * rect.height});
      }
    } catch (_) {}
  });
  frames.sort((a,b) => b.score-a.score);
  return JSON.stringify({media:[...media].slice(0,40),frames:frames.slice(0,12).map(x=>x.url)});
})()
''';

  Map<String, String> _safeHeaders({String? referer}) {
    final safe = <String, String>{};
    for (final entry in widget.headers.entries) {
      if (RegExp(r'^(cookie|authorization|proxy-authorization|origin|host|content-length|connection|forwarded|x-forwarded-)', caseSensitive: false).hasMatch(entry.key)) {
        continue;
      }
      safe[entry.key] = entry.value;
    }
    if (referer != null && referer.isNotEmpty) safe['Referer'] = referer;
    return safe;
  }

  bool _validPageUrl(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasAuthority || (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.userInfo.isNotEmpty) return false;
    final host = uri.host.toLowerCase();
    return host.isNotEmpty && host != 'localhost' &&
        !host.endsWith('.localhost') && !host.endsWith('.local') &&
        !host.endsWith('.internal');
  }

  @override
  void initState() {
    super.initState();
    currentUrl = widget.url;
    visitedUrls.add(widget.url);
    controller = WebViewController();
    // Allow HTML5 players (including providers that rely on MSE) to start
    // playback after the user's tap without requiring a second native gesture.
    final webPlatform = controller.platform;
    if (webPlatform is AndroidWebViewController) {
      unawaited(webPlatform.setMediaPlaybackRequiresUserGesture(false));
    }
    controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (url) {
          currentUrl = url;
          scanAttempts = 0;
          if (mounted) setState(() => fallbackVisible = false);
        },
        onPageFinished: (url) {
          currentUrl = url;
          Future<void>.delayed(const Duration(milliseconds: 900), _inspectPage);
        },
        onWebResourceError: (error) {
          if (error.isForMainFrame == true) _showFallback();
        },
      ))
      ..loadRequest(Uri.parse(widget.url), headers: _safeHeaders());
    timeoutTimer = Timer(const Duration(seconds: 90), _showFallback);
  }

  Future<void> _inspectPage() async {
    if (!mounted || checking) return;
    checking = true;
    try {
      final raw = await controller.runJavaScriptReturningResult(_scanScript);
      dynamic decoded = raw;
      if (decoded is String) {
        decoded = jsonDecode(decoded);
        if (decoded is String) decoded = jsonDecode(decoded);
      }
      if (decoded is! Map) {
        _showFallback();
        return;
      }
      final media = decoded['media'] is List ? decoded['media'] as List : const [];
      final direct = media.map((item) => item.toString()).firstWhere(
        (url) => StreamSourceDetector.isDirectMediaUrl(url),
        orElse: () => '',
      );
      if (direct.isNotEmpty) {
        final playbackHeaders = _safeHeaders(referer: currentUrl);
        timeoutTimer?.cancel();
        if (mounted) Navigator.pop<Map<String, dynamic>>(context, {
          'url': direct,
          'headers': playbackHeaders,
        });
        return;
      }

      final frames = decoded['frames'] is List ? decoded['frames'] as List : const [];
      for (final item in frames) {
        final candidate = item.toString();
        if (!_validPageUrl(candidate) || !visitedUrls.add(candidate)) continue;
        if (navigationDepth >= 5) break;
        navigationDepth++;
        final previousUrl = currentUrl;
        await controller.loadRequest(
          Uri.parse(candidate),
          headers: _safeHeaders(referer: previousUrl),
        );
        return;
      }
      scanAttempts++;
      if (scanAttempts >= 45) {
        _showFallback();
      } else {
        Future<void>.delayed(const Duration(seconds: 2), _inspectPage);
      }
    } catch (_) {
      scanAttempts++;
      if (scanAttempts >= 45) {
        _showFallback();
      } else {
        Future<void>.delayed(const Duration(seconds: 2), _inspectPage);
      }
    } finally {
      checking = false;
    }
  }

  void _showFallback() {
    if (!mounted || fallbackVisible) return;
    setState(() => fallbackVisible = true);
  }

  void _openOriginalPage() {
    Navigator.pushReplacement(context, MaterialPageRoute(
      builder: (_) => ShamTVWebPage(
        url: widget.url,
        title: widget.title,
        headers: _safeHeaders(),
      ),
    ));
  }

  @override
  void dispose() {
    timeoutTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Keep the provider page visible and interactive. Several providers
          // require the user to press Play before the media URL is exposed.
          WebViewWidget(controller: controller),
          Positioned(
            top: 8,
            left: 8,
            right: 8,
            child: SafeArea(
              child: Row(
                children: [
                  Material(
                    color: Colors.black54,
                    shape: const CircleBorder(),
                    child: IconButton(
                      tooltip: 'رجوع',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.black.withOpacity(0.72),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      'اضغط تشغيل داخل صفحة $providerName إذا لم يبدأ تلقائياً',
                      style: TextStyle(color: Colors.white, fontSize: 11),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (fallbackVisible)
            Positioned(
              left: 14,
              right: 14,
              bottom: 18,
              child: SafeArea(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.82),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: gold.withOpacity(0.65)),
                  ),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'ما زلنا نبحث عن رابط الفيديو. شغّل الفيديو من الصفحة، ثم أعد الفحص.',
                          style: TextStyle(color: Colors.white, fontSize: 12),
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          setState(() {
                            fallbackVisible = false;
                            scanAttempts = 0;
                          });
                          _inspectPage();
                        },
                        child: Text('إعادة الفحص', style: TextStyle(color: gold)),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

}


class ShamTVWebPage extends StatefulWidget {
  final String url;
  final String title;
  final Map<String, String> headers;
  final bool playerOnly;
  final bool returnToPlayer;
  final ValueChanged<List<Map<String, dynamic>>>? onSourcesDetected;
  const ShamTVWebPage({super.key, required this.url, required this.title, this.headers = const {}, this.playerOnly = false, this.returnToPlayer = false, this.onSourcesDetected});
  @override
  State<ShamTVWebPage> createState() => _ShamTVWebPageState();
}
class _ShamTVWebPageState extends State<ShamTVWebPage> {
  late final WebViewController controller;
  bool inspectingSources = false;

  static const String _playerOnlyScript = r'''
(() => {
  const score = (el) => {
    const tag = el.tagName.toLowerCase();
    const rect = el.getBoundingClientRect();
    const style = getComputedStyle(el);
    const src = (el.getAttribute('src') || el.getAttribute('data-src') || el.getAttribute('data-lazy-src') || el.getAttribute('data') || '').toLowerCase();
    const classes = typeof el.className === 'string' ? el.className : '';
    const hint = ((el.id || '') + ' ' + classes + ' ' + (el.getAttribute('title') || '') + ' ' + src).toLowerCase();
    const adLike = /(^|[\\s_-])(ad|ads|advert|banner|promo|popup|sponsor|tracking)([\\s_-]|$)/i.test(hint);
    const visible = rect.width > 100 && rect.height > 70 &&
      rect.bottom > 0 && rect.right > 0 && rect.top < innerHeight && rect.left < innerWidth &&
      style.display !== 'none' && style.visibility !== 'hidden' && style.opacity !== '0';
    if (!visible || adLike) return -1;
    const area = Math.min(rect.width, innerWidth) * Math.min(rect.height, innerHeight);
    const playerHint = /player|video|embed|stream|watch|hls|movie/i.test(hint) ? 50000 : 0;
    const tagPriority = tag === 'video' ? 300000 : tag === 'iframe' ? 100000 : 50000;
    return tagPriority + playerHint + area;
  };
  const candidates = [...document.querySelectorAll('video, iframe, embed, object')]
    .map(el => ({el, score: score(el)}))
    .filter(item => item.score >= 0)
    .sort((a, b) => b.score - a.score);
  const chosen = candidates.length ? candidates[0].el : null;
  if (chosen) {
    let node = chosen;
    let depth = 0;
    while (node && node !== document.body && depth++ < 8) {
      const parent = node.parentElement;
      if (!parent) break;
      [...parent.children].forEach(sibling => {
        if (sibling !== node) sibling.style.setProperty('display', 'none', 'important');
      });
      node.style.setProperty('display', 'block', 'important');
      node.style.setProperty('visibility', 'visible', 'important');
      node.style.setProperty('opacity', '1', 'important');
      node.style.setProperty('width', '100%', 'important');
      node.style.setProperty('height', '100%', 'important');
      node.style.setProperty('max-width', 'none', 'important');
      node.style.setProperty('max-height', 'none', 'important');
      node.style.setProperty('margin', '0', 'important');
      node.style.setProperty('padding', '0', 'important');
      node.style.setProperty('position', 'relative', 'important');
      node = parent;
    }
    chosen.style.setProperty('width', '100vw', 'important');
    chosen.style.setProperty('height', '100vh', 'important');
    chosen.style.setProperty('max-width', '100vw', 'important');
    chosen.style.setProperty('max-height', '100vh', 'important');
    chosen.style.setProperty('border', '0', 'important');
  }
  document.documentElement.style.setProperty('width', '100%', 'important');
  document.documentElement.style.setProperty('height', '100%', 'important');
  document.documentElement.style.setProperty('margin', '0', 'important');
  document.documentElement.style.setProperty('padding', '0', 'important');
  document.documentElement.style.setProperty('overflow', 'hidden', 'important');
  document.documentElement.style.setProperty('background', '#000', 'important');
  document.body.style.setProperty('width', '100%', 'important');
  document.body.style.setProperty('height', '100%', 'important');
  document.body.style.setProperty('margin', '0', 'important');
  document.body.style.setProperty('padding', '0', 'important');
  document.body.style.setProperty('overflow', 'hidden', 'important');
  document.body.style.setProperty('background', '#000', 'important');
})();
''';

  static const String _sourceScanScript = r'''
(() => {
  const found = new Map();
  const add = (raw, kind, label) => {
    if (!raw || typeof raw !== 'string') return;
    let url;
    try { url = new URL(raw.trim(), location.href).href; } catch (_) { return; }
    if (!/^https?:\/\//i.test(url) || url.length > 4096) return;
    const key = url.split('#')[0];
    const path = (() => { try { return new URL(key).pathname.toLowerCase(); } catch (_) { return ''; } })();
    const direct = /\.(m3u8|mp4|mkv|m4v|mov|webm|avi|mpd|ts)(?:$)/i.test(path);
    const old = found.get(key);
    if (!old || (direct && !old.direct)) found.set(key, {
      url: key, kind: direct ? 'media' : kind,
      label: label || (direct ? 'رابط فيديو مباشر' : 'صفحة تضمين'), direct: direct
    });
  };

  document.querySelectorAll('video[src], video[data-src], video source[src], video source[data-src], audio[src], audio source[src], source[src], source[data-src]').forEach(el => {
    add(el.src || el.getAttribute('src') || el.getAttribute('data-src'), 'media', 'وسم فيديو/مصدر');
  });
  document.querySelectorAll('iframe[src], iframe[data-src], iframe[data-lazy-src], frame[src], frame[data-src]').forEach(el => {
    add(el.src || el.getAttribute('src') || el.getAttribute('data-src') || el.getAttribute('data-lazy-src') || el.getAttribute('data-url'), 'iframe', 'إطار تضمين');
  });
  document.querySelectorAll('embed[src], object[data]').forEach(el => {
    add(el.src || el.data || el.getAttribute('src') || el.getAttribute('data'), 'embed', 'مشغل مضمّن');
  });
  document.querySelectorAll('a[href]').forEach(el => {
    const href = el.href || el.getAttribute('href');
    if (href && /\.(m3u8|mp4|mkv|m4v|mov|webm|avi|mpd)(?:$|[?#])/i.test(href)) {
      add(href, 'media', 'رابط فيديو');
    }
  });
  try {
    performance.getEntriesByType('resource').forEach(entry => {
      if (/\.(m3u8|mp4|mkv|m4v|mov|webm|avi|mpd)(?:$|[?#])/i.test(entry.name)) {
        add(entry.name, 'media', 'مورد فيديو محمّل');
      }
    });
  } catch (_) {}

  const html = document.documentElement ? document.documentElement.innerHTML : '';
  const patterns = [
    /https?:\/\/[^\s"'<>\\]+\.(?:m3u8|mp4|mkv|mpd)(?:\?[^\s"'<>\\]*)?/ig,
    /(?:file|src|source|hls|mp4|playlist)\s*[:=]\s*["']([^"']+)["']/ig
  ];
  patterns.forEach((pattern, index) => {
    let match, count = 0;
    while ((match = pattern.exec(html)) && count++ < 100) {
      add(index === 0 ? match[0] : match[1], 'media', 'عنوان ضمن إعدادات الصفحة');
    }
  });
  return JSON.stringify(Array.from(found.values()).slice(0, 80));
})()
''';

  Future<void> _inspectPageSources() async {
    if (inspectingSources) return;
    setState(() => inspectingSources = true);
    try {
      final result = await controller.runJavaScriptReturningResult(_sourceScanScript);
      dynamic decoded = result;
      if (decoded is String) {
        decoded = jsonDecode(decoded);
        if (decoded is String) decoded = jsonDecode(decoded);
      }
      final entries = decoded is List
          ? decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList()
          : <Map<String, dynamic>>[];
      if (!mounted) return;
      widget.onSourcesDetected?.call(entries);
      if (entries.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لم نعثر على روابط فيديو ظاهرة في الصفحة حالياً. جرّب تشغيل الفيديو ثم افحص مرة أخرى.')),
        );
        return;
      }
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: panel,
        builder: (sheetContext) => SafeArea(
          child: SizedBox(
            height: MediaQuery.of(sheetContext).size.height * 0.65,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(children: [
                    Icon(Icons.travel_explore, color: gold),
                    const SizedBox(width: 10),
                    Expanded(child: Text('الروابط المكتشفة (' + entries.length.toString() + ')',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16))),
                  ]),
                ),
                const Divider(height: 1),
                Expanded(child: ListView.separated(
                  itemCount: entries.length,
                  separatorBuilder: (_, __) => const Divider(height: 1, color: Colors.white10),
                  itemBuilder: (context, index) {
                    final item = entries[index];
                    final url = valueOf(item['url']);
                    final direct = item['direct'] == true ||
                        StreamSourceDetector.isDirectMediaUrl(url);
                    final host = Uri.tryParse(url)?.host ?? url;
                    return ListTile(
                      leading: Icon(direct ? Icons.video_file : Icons.web, color: direct ? Colors.greenAccent : gold),
                      title: Text(valueOf(item['label'], direct ? 'رابط فيديو مباشر' : 'صفحة تضمين'),
                        style: const TextStyle(color: Colors.white)),
                      subtitle: Text(StreamSourceDetector.sourceName(url) + ' • ' + host, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white60, fontSize: 11)),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'نسخ الرابط',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.copy, color: Colors.white70, size: 20),
                            onPressed: () async {
                              await Clipboard.setData(ClipboardData(text: url));
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('تم نسخ الرابط')),
                                );
                              }
                            },
                          ),
                          Icon(direct ? Icons.play_circle_outline : Icons.open_in_browser, color: gold),
                        ],
                      ),
                      onTap: () async {
                        Navigator.pop(sheetContext);
                        if (direct) {
                          await Navigator.push(context, MaterialPageRoute(
                            builder: (_) => ShamTVPlayerPage(url: url, title: widget.title),
                          ));
                        } else {
                          await controller.loadRequest(Uri.parse(url));
                        }
                      },
                    );
                  },
                )),
              ],
            ),
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر فحص روابط الصفحة: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => inspectingSources = false);
    }
  }
  int progress = 0;
  bool canGoBack = false;
  bool canGoForward = false;
  String? pageError;
  @override
  void initState() {
    super.initState();
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setNavigationDelegate(NavigationDelegate(
        onProgress: (value) {
          if (mounted) setState(() => progress = value);
        },
        onPageStarted: (_) {
          if (mounted) setState(() => pageError = null);
        },
        onPageFinished: (_) async {
          // Keep HTML5 video inline and visible in the embedded player.
          try {
            await controller.runJavaScript("document.querySelectorAll('video').forEach(v => { v.playsInline = true; v.setAttribute('playsinline', ''); v.setAttribute('webkit-playsinline', ''); v.controls = true; v.style.maxWidth = '100vw'; v.style.maxHeight = '100vh'; v.style.objectFit = 'contain'; });");
          } catch (_) {}
          if (widget.playerOnly) {
            try { await controller.runJavaScript(_playerOnlyScript); } catch (_) {}
          }
          final back = await controller.canGoBack();
          final forward = await controller.canGoForward();
          if (mounted) setState(() {
            canGoBack = back;
            canGoForward = forward;
            progress = 100;
          });
        },
        onWebResourceError: (error) {
          if (error.isForMainFrame == true && mounted) {
            setState(() => pageError =
                'تعذر تحميل الصفحة. تحقق من اتصال الإنترنت أو جرّب سيرفراً آخر.');
          }
        },
      ))
      ..loadRequest(Uri.parse(widget.url), headers: widget.headers);
    if (widget.playerOnly) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));
      unawaited(SystemChrome.setPreferredOrientations(const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]));
    }
  }

  @override
  void dispose() {
    if (widget.playerOnly && !widget.returnToPlayer) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      unawaited(applyAppOrientationPolicy());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.playerOnly) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Stack(fit: StackFit.expand, children: [
          WebViewWidget(controller: controller),
          Positioned(
            top: 8, left: 8,
            child: SafeArea(child: Material(
              color: Colors.black54,
              shape: const CircleBorder(),
              child: IconButton(
                tooltip: 'إغلاق المشغل',
                onPressed: () => Navigator.maybePop(context),
                icon: const Icon(Icons.arrow_back, color: Colors.white),
              ),
            )),
          ),
        ]),
      );
    }
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: bg,
          title: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          actions: [
            IconButton(tooltip: 'رجوع', onPressed: canGoBack ? () => controller.goBack() : null,
                icon: const Icon(Icons.arrow_back)),
            IconButton(tooltip: 'تقدم', onPressed: canGoForward ? () => controller.goForward() : null,
                icon: const Icon(Icons.arrow_forward)),
            IconButton(tooltip: 'تحديث', onPressed: () => controller.reload(),
                icon: const Icon(Icons.refresh)),
            IconButton(tooltip: 'فحص روابط البث', onPressed: inspectingSources ? null : _inspectPageSources,
                icon: inspectingSources ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.travel_explore)),
          ],
        ),
        body: Column(children: [
          if (progress < 100)
            LinearProgressIndicator(value: progress / 100, color: gold, backgroundColor: panel),
          Expanded(
            child: pageError != null
                ? Center(child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(pageError!, textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white70)),
                  ))
                : WebViewWidget(controller: controller),
          ),
        ]),
      ),
    );
  }
}

class ShamTVSearch extends SearchDelegate {
  String categoryFilter = 'الكل';
  String yearFilter = '';
  List<String> availableCategories = ['الكل'];

  Future<List<Map<String, dynamic>>> searchContent() async {
    final movieResults = await SupabaseService.getMovies();
    final seriesResults = await SupabaseService.getSeries();

    final allResults = [
      ...movieResults.map((item) => {...item, '_isSeries': false}),
      ...seriesResults.map((item) => {...item, '_isSeries': true}),
    ];

    final categories = <String>{'الكل'};
    for (final item in allResults) {
      categories.addAll(valueOf(item['category'])
          .split(RegExp(r'[,،|;؛]+'))
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty));
    }
    availableCategories = categories.toList()..sort((a, b) {
      if (a == 'الكل') return -1;
      if (b == 'الكل') return 1;
      return a.compareTo(b);
    });

    final searchText = query.trim().toLowerCase();

    if (searchText.isEmpty && categoryFilter == 'الكل' && yearFilter.trim().isEmpty) return [];

    return allResults.where((item) {
      final searchable = [valueOf(item['title']), valueOf(item['category']), valueOf(item['release_year']), valueOf(item['description'])].join(' ').toLowerCase();
      final matchesText = searchText.isEmpty || searchable.contains(searchText);
      final itemCategories = valueOf(item['category'])
          .split(RegExp(r'[,،|]'))
          .map((value) => value.trim());
      final matchesCategory = categoryFilter == 'الكل' || itemCategories.contains(categoryFilter);
      final matchesYear = yearFilter.trim().isEmpty || valueOf(item['release_year']).contains(yearFilter.trim());
      return matchesText && matchesCategory && matchesYear;
    }).toList();
  }

  @override
  String get searchFieldLabel => 'ابحث عن فيلم أو مسلسل';


  Future<void> openFilters(BuildContext context) async {
    final currentMovies = await SupabaseService.getMovies();
    final currentSeries = await SupabaseService.getSeries();
    final categorySet = <String>{'الكل'};
    for (final item in [...currentMovies, ...currentSeries]) {
      categorySet.addAll(valueOf(item['category'])
          .split(RegExp(r'[,،|;؛]+'))
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty));
    }
    availableCategories = categorySet.toList()..sort((a, b) {
      if (a == 'الكل') return -1;
      if (b == 'الكل') return 1;
      return a.compareTo(b);
    });
    final yearController = TextEditingController(text: yearFilter);
    var selectedCategory = categoryFilter;
    await showDialog<void>(context: context, builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) => AlertDialog(
        backgroundColor: panel, title: Text(appText('تصفية البحث', 'Search Filters', 'Arama Filtreleri'), style: TextStyle(color: gold)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButtonFormField<String>(
            value: selectedCategory, dropdownColor: panel,
            decoration: InputDecoration(labelText: 'التصنيف', labelStyle: TextStyle(color: Colors.white70)),
            items: availableCategories
              .map((value) => DropdownMenuItem(value: value, child: Text(value, style: TextStyle(color: Colors.white)))).toList(),
            onChanged: (value) => setDialogState(() => selectedCategory = value ?? 'الكل')),
          const SizedBox(height: 12),
          TextField(controller: yearController, keyboardType: TextInputType.number, style: TextStyle(color: Colors.white),
            decoration: const InputDecoration(labelText: 'سنة الإصدار', hintText: 'مثال: 2026')),
        ]),
        actions: [
          TextButton(onPressed: () { categoryFilter = 'الكل'; yearFilter = ''; Navigator.pop(dialogContext); }, child: Text(appText('مسح التصفية', 'Clear Filters', 'Filtreleri Temizle'))),
          FilledButton(style: FilledButton.styleFrom(backgroundColor: gold, foregroundColor: Colors.white),
            onPressed: () { categoryFilter = selectedCategory; yearFilter = yearController.text; Navigator.pop(dialogContext); },
            child: Text(appText('تطبيق', 'Apply', 'Uygula'))),
        ],
      ),
    ));
    yearController.dispose();
    showResults(context);
  }

  @override
  List<Widget> buildActions(BuildContext context) => [
    IconButton(tooltip: 'تصفية حسب التصنيف والسنة', onPressed: () => openFilters(context),
      icon: Icon(Icons.tune, color: categoryFilter != 'الكل' || yearFilter.isNotEmpty ? gold : Colors.white)),
    IconButton(onPressed: () { query = ''; showSuggestions(context); }, icon: const Icon(Icons.clear)),
  ];

  @override
  Widget buildLeading(BuildContext context) {
    return IconButton(
      onPressed: () => close(context, null),
      icon: const Icon(Icons.arrow_back),
    );
  }

  Widget results(BuildContext context) {
    if (query.trim().isEmpty && categoryFilter == 'الكل' && yearFilter.trim().isEmpty) {
      return FutureBuilder<List<String>>(
        future: () async {
          final movies = await SupabaseService.getMovies();
          final series = await SupabaseService.getSeries();
          final categories = <String>{};
          for (final item in [...movies, ...series]) {
            categories.addAll(valueOf(item['category'])
                .split(RegExp(r'[,،|;؛]+'))
                .map((value) => value.trim())
                .where((value) => value.isNotEmpty));
          }
          return categories.toList()..sort();
        }(),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return Center(child: CircularProgressIndicator(color: gold));
          }
          final categories = snapshot.data ?? [];
          if (categories.isEmpty) {
            return Center(
              child: Text('ما في تصنيفات متوفرة حالياً', style: TextStyle(color: Colors.white70)),
            );
          }
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text('اختر تصنيفاً', style: TextStyle(color: gold, fontSize: 18, fontWeight: FontWeight.bold)),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: categories.map((category) => ActionChip(
                  label: Text(category, style: TextStyle(color: Colors.white)),
                  backgroundColor: panel,
                  side: BorderSide(color: gold.withOpacity(0.45)),
                  onPressed: () {
                    categoryFilter = category;
                    showResults(context);
                  },
                )).toList(),
              ),
            ],
          );
        },
      );
    }

    return FutureBuilder<List<Map<String, dynamic>>>(
      future: searchContent(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return Center(
            child: CircularProgressIndicator(color: gold),
          );
        }

        if (snapshot.hasError) {
          return Center(
            child: Text(
              'حدث خطأ أثناء البحث',
              style: TextStyle(color: Colors.white70),
            ),
          );
        }

        final items = snapshot.data ?? [];

        if (items.isEmpty) {
          return Center(
            child: Text(
              'لا توجد نتائج',
              style: TextStyle(color: Colors.white70),
            ),
          );
        }

        return ListView.builder(
          itemCount: items.length,
          itemBuilder: (context, index) {
            final item = items[index];
            final poster = valueOf(item['poster_url']);

            final isSeries = item['_isSeries'] == true;

            return ListTile(
              leading: SizedBox(
                width: 48,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: poster.isEmpty
                      ? Icon(Icons.movie, color: gold)
                      : Image.network(
                          poster,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) {
                            return Icon(
                              Icons.movie,
                              color: gold,
                            );
                          },
                        ),
                ),
              ),
              title: Text(
                valueOf(item['title'], appText('بدون عنوان', 'Untitled', 'Başlıksız')),
                style: TextStyle(color: Colors.white),
              ),
              subtitle: Text(
                isSeries ? appText('مسلسل', 'Series', 'Dizi') : appText('فيلم', 'Movie', 'Film'),
                style: TextStyle(color: gold),
              ),
              onTap: () {
                close(context, null);
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => DetailsPage(
                      item: item,
                      isSeries: isSeries,
                    ),
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  @override
  Widget buildResults(BuildContext context) {
    return results(context);
  }

  @override
  Widget buildSuggestions(BuildContext context) {
    return results(context);
  }
}

// آخر تعديل: إصلاح مراجع ألوان الصفحات العامة والتفاصيل والإعدادات والقنوات خارج صفحة الباقات | التاريخ: 2026-11-21 | الوقت: 23:50:00 بتوقيت تركيا

// ShamTV - آخر تعديل: استعادة الملف الأساسي وإضافة دعم الترجمات الخارجية وروابط البث الموسعة ومعالجة بدء التشغيل دون اتصال | التاريخ والوقت: 22/11/2026، 01:15 بتوقيت تركيا.
).hasMatch(path)) {
    return false;
  }
  return true;
}

DateTime _seriesDisplayDate(Map<String, dynamic> item) {
  final createdAt = DateTime.tryParse(item['created_at']?.toString() ?? '');
  final lastEpisodeAt =
      DateTime.tryParse(item['last_episode_at']?.toString() ?? '');
  if (createdAt == null) return lastEpisodeAt ?? DateTime.fromMillisecondsSinceEpoch(0);
  if (lastEpisodeAt == null) return createdAt;
  return lastEpisodeAt.isAfter(createdAt) ? lastEpisodeAt : createdAt;
}

Future<void> applyAppOrientationPolicy([bool? forceLandscape]) async {
  // SHAM TV العرضي: كل الشاشات أفقية افتراضياً.
  await SystemChrome.setPreferredOrientations(
    const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight],
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSize = 300;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 80 << 20;

  // لا نجعل أي خدمة خارجية أو عملية ترحيل محلية تمنع ظهور واجهة التطبيق.
  try {
    MediaKit.ensureInitialized();
  } catch (error) {
    debugPrint('ShamTV MediaKit startup warning: $error');
  }

  try {
    await AuthService.initialize().timeout(const Duration(seconds: 5));
  } catch (error) {
    debugPrint('ShamTV auth startup warning: $error');
  }

  try {
    await ShamTVLocalStore.initialize().timeout(const Duration(seconds: 4));
  } catch (error) {
    debugPrint('ShamTV local store startup warning: $error');
  }

  try {
    final startupPrefs = await SharedPreferences.getInstance()
        .timeout(const Duration(seconds: 3));
    final savedLanguage = startupPrefs.getString('shamtv_language') ?? 'ar';
    appLocaleNotifier.value = Locale(savedLanguage);
    await applyAppOrientationPolicy(true).timeout(const Duration(seconds: 2));
  } catch (error) {
    debugPrint('ShamTV preferences startup warning: $error');
  }

  // Register WorkManager before the UI can enqueue long-running imports.
  try {
    await ShamTVBackgroundImportService.initialize().timeout(const Duration(seconds: 5));
  } catch (error) {
    debugPrint('ShamTV background worker initialization warning: $error');
  }

  // اعرض الواجهة أولاً؛ تحميل الألوان والمزامنة السحابية أعمال خلفية.
  runApp(const ShamTVApp());

  if (AuthService.isInitialized) {
    unawaited(AppTheme.load().timeout(
      const Duration(seconds: 8),
      onTimeout: () => debugPrint('ShamTV theme load timed out'),
    ).catchError((Object error) {
      debugPrint('ShamTV theme load warning: $error');
    }));
    unawaited(syncShamTVCloudData());
  }
}

Color get bg => AppTheme.background;
Color get gold => AppTheme.primary;
Color get panel => AppTheme.panel;

String valueOf(dynamic value, [String fallback = '']) {
  if (value == null || value.toString().trim().isEmpty) {
    return fallback;
  }
  return value.toString();
}

String appText(String arabic, String english, String turkish) {
  switch (appLocaleNotifier.value.languageCode) {
    case 'en':
      return english;
    case 'tr':
      return turkish;
    default:
      return arabic;
  }
}


final ValueNotifier<int> localProfileRefreshNotifier = ValueNotifier<int>(0);

class ShamTVLocalStore {
  static const String _profilesKey = 'shamtv_local_profiles';
  static const String _activeProfileKey = 'shamtv_active_profile';
  static String activeProfileId = 'main';
  static final Map<String, int> _lastCloudProgressSync = <String, int>{};

  static Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_profilesKey);
    if (raw == null || raw.isEmpty) {
      await prefs.setString(_profilesKey, jsonEncode([{'id': 'main', 'name': 'ملفي الرئيسي'}]));
    }
    final profiles = await getProfiles();
    if (profiles.isEmpty) {
      await prefs.setString(_profilesKey, jsonEncode([{'id': 'main', 'name': 'ملفي الرئيسي'}]));
    }
    final available = await getProfiles();
    await consolidateLocalProfiles(available);
    activeProfileId = 'main';
    await prefs.setString(_activeProfileKey, 'main');
  }

  static Future<void> consolidateLocalProfiles(
    List<Map<String, dynamic>> profiles,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final ids = profiles.map((profile) => profile['id']?.toString() ?? 'main').toSet();
    ids.add('main');
    for (final collection in ['favorites', 'history']) {
      final combined = <Map<String, dynamic>>[];
      for (final id in ids) {
        combined.addAll(await getListForProfile(id, collection));
      }
      await setListForProfile('main', collection, mergeRecords(combined));
    }
    await setProfiles([{'id': 'main', 'name': 'ملفي الرئيسي'}]);
    activeProfileId = 'main';
    await prefs.setString(_activeProfileKey, 'main');
    for (final id in ids.where((id) => id != 'main')) {
      for (final key in prefs.getKeys().toList()) {
        if (key.startsWith('shamtv_profile_${id}_') ||
            key.startsWith('shamtv_player_${id}_')) {
          await prefs.remove(key);
        }
      }
    }
  }

  static List<Map<String, dynamic>> mergeRecords(
    List<Map<String, dynamic>> records,
  ) {
    final byContent = <String, Map<String, dynamic>>{};
    for (final record in records) {
      final type = record['contentType']?.toString() ?? '';
      final id = record['contentId']?.toString() ?? '';
      if (type.isEmpty || id.isEmpty) continue;
      final key = '$type:$id';
      final old = byContent[key];
      final nextTime = int.tryParse(record['updatedAt']?.toString() ?? '') ?? 0;
      final oldTime = int.tryParse(old?['updatedAt']?.toString() ?? '') ?? -1;
      if (old == null || nextTime >= oldTime) {
        byContent[key] = Map<String, dynamic>.from(record);
      }
    }
    final merged = byContent.values.toList()
      ..sort((a, b) => (int.tryParse(b['updatedAt']?.toString() ?? '') ?? 0)
          .compareTo(int.tryParse(a['updatedAt']?.toString() ?? '') ?? 0));
    return merged.take(50).toList();
  }

  static String _key(String suffix) => 'shamtv_profile_${activeProfileId}_$suffix';
  static String _keyForProfile(String profileId, String suffix) => 'shamtv_profile_${profileId}_$suffix';

  static Future<List<Map<String, dynamic>>> getListForProfile(String profileId, String collection) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final decoded = jsonDecode(prefs.getString(_keyForProfile(profileId, collection)) ?? '[]') as List;
      return decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList();
    } catch (_) { return []; }
  }

  static Future<void> setListForProfile(String profileId, String collection, List<Map<String, dynamic>> items) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyForProfile(profileId, collection), jsonEncode(items));
  }

  static Future<void> setProfiles(List<Map<String, dynamic>> profiles) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_profilesKey, jsonEncode(profiles));
  }

  static String playerPrefix(String progressKey, String title) {
    final base = progressKey.isEmpty ? title.hashCode : progressKey;
    return activeProfileId == 'main' ? 'shamtv_player_$base' : 'shamtv_player_${activeProfileId}_$base';
  }

  static Future<List<Map<String, dynamic>>> getProfiles() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final decoded = jsonDecode(prefs.getString(_profilesKey) ?? '[]') as List;
      return decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList();
    } catch (_) {
      return [{'id': 'main', 'name': 'ملفي الرئيسي'}];
    }
  }

  static Future<List<Map<String, dynamic>>> _readList(String key) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final decoded = jsonDecode(prefs.getString(_key(key)) ?? '[]') as List;
      return decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _writeList(String key, List<Map<String, dynamic>> value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key(key), jsonEncode(value));
    localProfileRefreshNotifier.value++;
  }

  static Future<List<Map<String, dynamic>>> getFavorites() => _readList('favorites');
  static Future<bool> isFavorite(String type, String id) async {
    final items = await getFavorites();
    return items.any((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
  }

  static Future<bool> toggleFavorite(Map<String, dynamic> record) async {
    final items = await getFavorites();
    final type = record['contentType']?.toString() ?? '';
    final id = record['contentId']?.toString() ?? '';
    final exists = items.any((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    if (exists) {
      items.removeWhere((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    } else {
      items.insert(0, record);
    }
    await _writeList('favorites', items);
    if (exists) {
      unawaited(ShamTVCloudService.removeRecord(profileId: activeProfileId, collection: 'favorites', contentType: type, contentId: id).catchError((_) {}));
    } else {
      record['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
      unawaited(ShamTVCloudService.saveRecord(profileId: activeProfileId, collection: 'favorites', record: record).catchError((_) {}));
    }
    return !exists;
  }

  static Future<void> removeFavorite(String type, String id) async {
    final items = await getFavorites();
    items.removeWhere((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    await _writeList('favorites', items);
    unawaited(ShamTVCloudService.removeRecord(profileId: activeProfileId, collection: 'favorites', contentType: type, contentId: id).catchError((_) {}));
  }

  static Future<List<Map<String, dynamic>>> getHistory() => _readList('history');
  static Future<void> addHistory(Map<String, dynamic> record) async {
    final items = await getHistory();
    final type = record['contentType']?.toString() ?? '';
    final id = record['contentId']?.toString() ?? '';
    final old = items.where((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id).toList();
    if (old.isNotEmpty) record['position'] = old.first['position'] ?? 0;
    items.removeWhere((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    record['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    items.insert(0, record);
    if (items.length > 50) items.removeRange(50, items.length);
    await _writeList('history', items);
    unawaited(ShamTVCloudService.saveRecord(profileId: activeProfileId, collection: 'history', record: record).catchError((_) {}));
  }

  static Future<void> updateProgress(String progressKey, int position) async {
    final items = await getHistory();
    final index = items.indexWhere((item) => item['progressKey'] == progressKey);
    if (index < 0) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    items[index]['position'] = position;
    items[index]['updatedAt'] = now;
    await _writeList('history', items);
    final lastCloudSync = _lastCloudProgressSync[progressKey] ?? 0;
    if (now - lastCloudSync >= 30000) {
      _lastCloudProgressSync[progressKey] = now;
      unawaited(ShamTVCloudService.saveRecord(profileId: activeProfileId, collection: 'history', record: items[index]).catchError((_) {}));
    }
  }

  static Future<void> removeHistory(String type, String id) async {
    final items = await getHistory();
    items.removeWhere((item) => item['contentType']?.toString() == type && item['contentId']?.toString() == id);
    await _writeList('history', items);
    unawaited(ShamTVCloudService.removeRecord(profileId: activeProfileId, collection: 'history', contentType: type, contentId: id).catchError((_) {}));
  }
  static Future<void> clearHistory() async {
    await _writeList('history', []);
    unawaited(ShamTVCloudService.clearCollection(profileId: activeProfileId, collection: 'history').catchError((_) {}));
  }
}

Future<void> syncShamTVCloudData() async {
  if (!ShamTVCloudService.isAvailable) return;
  try {
    final prefs = await SharedPreferences.getInstance();
    final userId = AuthService.client.auth.currentUser?.id;
    if (userId == null) return;
    final previousOwner = prefs.getString('shamtv_cloud_owner_id');
    var profiles = await ShamTVLocalStore.getProfiles();
    if (previousOwner != null && previousOwner != userId) {
      profiles = [{'id': 'main', 'name': 'ملفي الرئيسي'}];
      await ShamTVLocalStore.setProfiles(profiles);
      await ShamTVLocalStore.setListForProfile('main', 'favorites', []);
      await ShamTVLocalStore.setListForProfile('main', 'history', []);
    }
    profiles = await ShamTVCloudService.syncProfiles(profiles);
    if (!profiles.any((p) => p['id'] == 'main')) {
      profiles.insert(0, {'id': 'main', 'name': 'ملفي الرئيسي'});
    }
    for (final collection in ['favorites', 'history']) {
      final combined = <Map<String, dynamic>>[];
      for (final profile in profiles) {
        final id = profile['id'].toString();
        final local = await ShamTVLocalStore.getListForProfile(id, collection);
        final merged = await ShamTVCloudService.syncCollection(
          profileId: id,
          collection: collection,
          localRecords: local,
        );
        combined.addAll(merged);
      }
      final consolidated = ShamTVLocalStore.mergeRecords(combined);
      final mainRecords = await ShamTVCloudService.syncCollection(
        profileId: 'main',
        collection: collection,
        localRecords: consolidated,
      );
      await ShamTVLocalStore.setListForProfile('main', collection, mainRecords);
    }
    for (final profile in profiles) {
      final id = profile['id'].toString();
      if (id != 'main') {
        await ShamTVCloudService.removeProfile(id);
      }
    }
    await ShamTVLocalStore.setProfiles([{'id': 'main', 'name': 'ملفي الرئيسي'}]);
    ShamTVLocalStore.activeProfileId = 'main';
    await prefs.setString('shamtv_active_profile', 'main');
    await prefs.setString('shamtv_cloud_owner_id', userId);
    localProfileRefreshNotifier.value++;
  } catch (_) {
    // تبقى البيانات المحلية متاحة إذا تعذر الاتصال بالسحابة.
  }
}

String formatWatchPosition(dynamic milliseconds) {
  final value = int.tryParse(milliseconds?.toString() ?? '') ?? 0;
  final duration = Duration(milliseconds: value);
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
}

// Resolve a healthy alternate source without blocking the Watch action for the
// full duration of remote site scraping. The caller may use the result if it
// arrives quickly; otherwise the saved server remains an immediate fallback.
Future<List<Map<String, dynamic>>> refreshManagedPlaybackSource({
  required String contentType,
  required String contentId,
  String failedServerId = '',
  bool rotateOnly = false,
}) async {
  if ((contentType != 'movie' && contentType != 'episode') || contentId.trim().isEmpty) return [];
  try {
    final response = await Supabase.instance.client.functions.invoke(
      'refresh-playback-link',
      body: {
        'contentType': contentType,
        'contentId': contentId,
        'mode': 'refresh_candidates',
        'failedServerId': failedServerId,
        'rotateOnly': rotateOnly,
      },
    ).timeout(const Duration(seconds: 45));
    final data = response.data;
    if (data is! Map || data['success'] != true) return [];
    final rows = data['newServers'] ?? data['servers'];
    if (rows is! List) return [];
    return rows.whereType<Map>().map((row) => Map<String, dynamic>.from(row)).toList();
  } catch (_) {
    // The saved server remains available if source scraping is slow or unavailable.
    return [];
  }
}



/// Merge refreshed sources with every server already saved for this item.
/// A source refresh is allowed to add/update entries, never to hide unrelated
/// manual or previously saved fallback servers.
List<Map<String, dynamic>> mergePlaybackServerLists(
  List<Map<String, dynamic>> saved,
  List<Map<String, dynamic>> refreshed,
) {
  final merged = <String, Map<String, dynamic>>{};
  for (final server in [...saved, ...refreshed]) {
    final url = valueOf(server['stream_url']).trim();
    if (url.isEmpty) continue;
    final id = valueOf(server['id']).trim();
    final key = id.isNotEmpty ? 'id:$id' : 'url:$url';
    merged[key] = {...?merged[key], ...Map<String, dynamic>.from(server)};
  }
  return merged.values.toList();
}

Future<void> saveWatchRecord({
  required String contentType,
  required Map<String, dynamic> item,
  required String title,
  bool isSeries = false,
  bool isChannel = false,
  String? fallbackPoster,
}) async {
  final id = item['id']?.toString() ?? '';
  if (id.isEmpty) return;
  final savedItem = Map<String, dynamic>.from(item);
  if (valueOf(savedItem['poster_url']).isEmpty && (fallbackPoster ?? '').isNotEmpty) savedItem['poster_url'] = fallbackPoster;
  await ShamTVLocalStore.addHistory({
    'contentType': contentType, 'contentId': id, 'progressKey': '$contentType-$id',
    'title': title, 'poster_url': valueOf(savedItem['poster_url'] ?? savedItem['logo_url']),
    'item': savedItem, 'isSeries': isSeries, 'isChannel': isChannel, 'position': 0,
  });
}

Future<void> openWatchRecord(BuildContext context, Map<String, dynamic> record) async {
  final item = Map<String, dynamic>.from(record['item'] is Map ? record['item'] as Map : <String, dynamic>{});
  final type = record['contentType']?.toString() ?? 'movie';
  final id = record['contentId']?.toString() ?? item['id']?.toString() ?? '';
  final title = record['title']?.toString() ?? 'ShamTV';
  final progressKey = record['progressKey']?.toString() ?? '$type-$id';
  try {
    final networkPrefs = await SharedPreferences.getInstance();
    if (networkPrefs.getBool('shamtv_wifi_only') == true) {
      final connections = await Connectivity().checkConnectivity();
      if (!connections.contains(ConnectivityResult.wifi)) {
        if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('التشغيل مسموح عبر Wi-Fi فقط.')),
        );
        return;
      }
    }
    var servers = <Map<String, dynamic>>[];
    if (id.isNotEmpty) {
      try {
        servers = await SupabaseService.getPlaybackServers(contentType: type, contentId: id);
        // Rotate away from the previously saved server on every movie/episode
        // watch attempt. The resolver removes it only after a healthy replacement
        // has been found and saved; otherwise this saved row remains as fallback.
        if (type == 'movie' || type == 'episode') {
          // Start refreshing Akwam-managed sources in the background. Never
          // delay opening a server that is already saved and playable.
          unawaited(refreshManagedPlaybackSource(
            contentType: type,
            contentId: id,
            failedServerId: servers.isNotEmpty ? valueOf(servers.first['id']).trim() : '',
            rotateOnly: true,
          ).then<void>((_) {}));
        }
      } catch (_) {
        // إذا تعذر جلب السيرفرات نجرّب رابط التشغيل المحفوظ مع المحتوى.
      }
    }
    final serverUrl = servers.isNotEmpty ? valueOf(servers.first['stream_url']) : '';
    final url = serverUrl.isNotEmpty ? serverUrl : valueOf(item['stream_url']);
    final uri = Uri.tryParse(url);
    if (url.isEmpty || uri == null || !uri.hasScheme) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('رابط استكمال المشاهدة غير متوفر حالياً')));
      return;
    }
    final isDirectMedia = RegExp(r'\.(mp4|m4v|mkv|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|m3u8|mpd|mp3|aac|m4a|ogg|wav)$', caseSensitive: false).hasMatch(uri.path);
    if (!isDirectMedia) {
      if (uri.scheme == 'http' || uri.scheme == 'https') {
        if (!context.mounted) return;
        await Navigator.push(context, MaterialPageRoute(builder: (_) => ShamTVWebPage(url: url, title: title)));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('رابط الاستكمال غير مدعوم')));
      }
      return;
    }
    if (!context.mounted) return;
    await Navigator.push(context, MaterialPageRoute(builder: (_) => ShamTVPlayerPage(url: url, title: title, servers: servers, progressKey: progressKey)));
  } catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر استكمال المشاهدة: $e')));
  }
}


class ShamTVApp extends StatefulWidget {
  const ShamTVApp({super.key});

  @override
  State<ShamTVApp> createState() => _ShamTVAppState();
}

class _ShamTVAppState extends State<ShamTVApp> with WidgetsBindingObserver {
  StreamSubscription<AuthState>? authSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addObserver(this);
    unawaited(ShamTVPresenceService.start());

    if (AuthService.isInitialized) {
      authSubscription =
        AuthService.client.auth.onAuthStateChange.listen(
      (data) {
        authRefreshNotifier.value++;
        if (data.event == AuthChangeEvent.signedIn || data.event == AuthChangeEvent.signedOut || data.event == AuthChangeEvent.initialSession) {
          unawaited(ShamTVPresenceService.sendHeartbeat());
        }
        if (data.event == AuthChangeEvent.signedIn || data.event == AuthChangeEvent.initialSession) {
          unawaited(syncShamTVCloudData());
        }

        if (data.event == AuthChangeEvent.passwordRecovery) {
          messengerKey.currentState?.showSnackBar(
            const SnackBar(
              content: Text(
                'تم التحقق من رابط الاستعادة. يمكنك تعيين كلمة مرور جديدة.',
              ),
              backgroundColor: Colors.green,
              duration: Duration(seconds: 5),
            ),
          );
        }
      },
      onError: (error) {
        messengerKey.currentState?.showSnackBar(
          const SnackBar(
            content: Text('حدث خطأ أثناء تحديث حالة الحساب'),
            backgroundColor: Colors.red,
          ),
        );
      },
    );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ShamTVPresenceService.start());
    } else {
      unawaited(ShamTVPresenceService.stop());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(ShamTVPresenceService.stop());
    authSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: AppTheme.revision,
      builder: (context, _) => ValueListenableBuilder<Locale>(
      valueListenable: appLocaleNotifier,
      builder: (context, locale, _) => MaterialApp(
      locale: locale,
      supportedLocales: const [Locale('ar'), Locale('en'), Locale('tr')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      scaffoldMessengerKey: messengerKey,
      debugShowCheckedModeBanner: false,
      title: 'ShamTV',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: AppTheme.background,
        canvasColor: AppTheme.background,
        dividerColor: Colors.white12,
        colorScheme: ColorScheme.dark(
          primary: AppTheme.primary,
          secondary: AppTheme.primary,
          surface: AppTheme.panel,
          onPrimary: AppTheme.text,
          onSecondary: AppTheme.text,
          onSurface: AppTheme.text,
        ),
        appBarTheme: AppBarTheme(
          backgroundColor: AppTheme.background,
          foregroundColor: AppTheme.primary,
          elevation: 0,
          surfaceTintColor: Colors.transparent,
        ),
        iconTheme: IconThemeData(color: AppTheme.primary),
        progressIndicatorTheme: ProgressIndicatorThemeData(
          color: AppTheme.primary,
          linearTrackColor: AppTheme.panel,
        ),
        textSelectionTheme: TextSelectionThemeData(
          cursorColor: AppTheme.primary,
          selectionColor: AppTheme.primary.withOpacity(0.25),
          selectionHandleColor: AppTheme.primary,
        ),
        snackBarTheme: SnackBarThemeData(
          backgroundColor: AppTheme.panel,
          contentTextStyle: TextStyle(color: AppTheme.text),
          behavior: SnackBarBehavior.floating,
        ),
        floatingActionButtonTheme: FloatingActionButtonThemeData(
          backgroundColor: AppTheme.button,
          foregroundColor: AppTheme.text,
        ),
      ),
      home: const HomePage(),
    ),
    ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  DateTime? _lastAutomaticUpdateCheckAt;
  bool _automaticUpdateCheckInProgress = false;
  int selectedTab = 0;
  int selectedCategory = 0;
  DateTime? _lastBackPressedAt;

  void _handleSystemBack(bool didPop) {
    if (didPop || !mounted) return;
    if (selectedTab != 0) {
      setState(() => selectedTab = 0);
      _lastBackPressedAt = null;
      return;
    }
    final now = DateTime.now();
    final last = _lastBackPressedAt;
    if (last == null || now.difference(last) > const Duration(seconds: 2)) {
      _lastBackPressedAt = now;
      messengerKey.currentState?.showSnackBar(
        SnackBar(
          content: Text(appText('اضغط زر الرجوع مرة ثانية للخروج', 'Press back again to exit', 'Çıkmak için geri tuşuna tekrar basın')),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    SystemNavigator.pop();
  }

  Color get bg => AppTheme.sectionColor('home', 'background');
  Color get gold => AppTheme.sectionColor('home', 'primary');
  Color get panel => AppTheme.sectionColor('home', 'panel');
  Color get homeText => AppTheme.sectionColor('home', 'text');
  Color get homeSecondaryText => AppTheme.sectionColor('home', 'secondaryText');
  Color get homeButton => AppTheme.sectionColor('home', 'button');
  Color get homeBorder => AppTheme.sectionColor('home', 'border');
  Color get homeBadge => AppTheme.sectionColor('home', 'badge');
  Color get bottomNavBackground => AppTheme.sectionColor('bottomNavigation', 'background');
  Color get bottomNavPrimary => AppTheme.sectionColor('bottomNavigation', 'primary');
  Color get bottomNavPanel => AppTheme.sectionColor('bottomNavigation', 'panel');
  Color get bottomNavText => AppTheme.sectionColor('bottomNavigation', 'text');
  Color get bottomNavSecondaryText => AppTheme.sectionColor('bottomNavigation', 'secondaryText');

  // إعداد إظهار أو إخفاء شارة التصنيف
  bool showCategoryBadge = true;
  int homeMoviesStripCount = 5;
  int homeSeriesStripCount = 5;

  late Future<List<Map<String, dynamic>>> movies;
  late Future<List<Map<String, dynamic>>> series;
  late Future<List<Map<String, dynamic>>> anime;
  late Future<List<Map<String, dynamic>>> channels;
  late Future<List<Map<String, dynamic>>> recentHistory;
  late Future<List<Map<String, dynamic>>> featuredItems;
  final PageController _featuredController = PageController();
  Timer? _featuredTimer;
  int _featuredIndex = 0;

  final List<String> categories = [
    'الكل',
    'أكشن',
    'دراما',
    'كوميديا',
    'رعب',
    'خيال علمي',
  ];

  @override
  void initState() {
    super.initState();
    AppTheme.revision.addListener(_onThemeChanged);
    loadData();
    unawaited(loadHomeStripCounts());
    recentHistory = ShamTVLocalStore.getHistory();
    loadCategoryBadgeSetting();
    authRefreshNotifier.addListener(onAuthChanged);
    appSettingsRefreshNotifier.addListener(onHomeSettingsChanged);
    localProfileRefreshNotifier.addListener(onProfileChanged);
    channelRefreshNotifier.addListener(onChannelsChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_checkMandatoryUpdateOnLaunch());
    });
  }

  Future<void> _checkMandatoryUpdateOnLaunch() async {
    if (!AuthService.isInitialized || !mounted ||
        _automaticUpdateCheckInProgress) return;
    final lastCheck = _lastAutomaticUpdateCheckAt;
    if (lastCheck != null &&
        DateTime.now().difference(lastCheck) < const Duration(hours: 6)) return;
    _automaticUpdateCheckInProgress = true;
    try {
      final row = await AuthService.client.from('app_settings')
          .select('setting_value').eq('setting_key', 'app_update_plus').maybeSingle();
      _lastAutomaticUpdateCheckAt = DateTime.now();
      final value = row?['setting_value'];
      final releaseTag = value is Map
          ? value['release_tag']?.toString().trim() ?? ''
          : '';
      if (value is! Map || value['published'] != true || releaseTag.isEmpty) return;
      final forceUpdate = value['force_update'] == true;

      final releaseResponse = await AuthService.client.functions.invoke(
        'github-release-proxy',
        body: {'action': 'published', 'app': 'plus'},
      );
      if (releaseResponse.status < 200 || releaseResponse.status >= 300 ||
          releaseResponse.data is! Map) return;
      final release = Map<String, dynamic>.from(releaseResponse.data as Map);
      if (release['published'] != true || release['tag_name']?.toString() != releaseTag) return;
      final apkUrl = release['download_url']?.toString() ?? '';
      final latestVersion = release['version']?.toString() ?? '';
      final latestBuild = int.tryParse(release['buildNumber']?.toString() ?? '') ?? 0;
      if (apkUrl.isEmpty || latestVersion.isEmpty || latestBuild < 1) return;

      final packageInfo = await PackageInfo.fromPlatform();
      final currentBuild = int.tryParse(packageInfo.buildNumber) ?? 0;
      int compareVersions(String first, String second) {
        final a = first.split('.').map((part) => int.tryParse(part) ?? 0).toList();
        final b = second.split('.').map((part) => int.tryParse(part) ?? 0).toList();
        for (var index = 0; index < (a.length > b.length ? a.length : b.length); index++) {
          final av = index < a.length ? a[index] : 0;
          final bv = index < b.length ? b[index] : 0;
          if (av != bv) return av.compareTo(bv);
        }
        return 0;
      }
      if (latestBuild <= currentBuild ||
          compareVersions(packageInfo.version, latestVersion) > 0 ||
          !mounted) return;

      var install = false;
      await showDialog<void>(
        context: context,
        barrierDismissible: !forceUpdate,
        builder: (dialogContext) => PopScope(
          canPop: !forceUpdate,
          child: AlertDialog(
            backgroundColor: panel,
            title: Text(
              forceUpdate ? 'تحديث إجباري متوفر' : 'يتوفر تحديث جديد',
              style: TextStyle(color: gold),
            ),
            content: Text(
              forceUpdate
                  ? 'لازم تحدّث ShamTV للمتابعة. الإصدار الجديد: $latestVersion'
                  : 'يتوفر إصدار جديد من ShamTV: $latestVersion',
              style: TextStyle(color: homeText),
            ),
            actions: [
              if (!forceUpdate)
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('لاحقاً'),
                ),
              FilledButton(
                onPressed: () {
                  install = true;
                  Navigator.pop(dialogContext);
                },
                child: Text(forceUpdate ? 'تحديث إجباري - تنزيل وتثبيت' : 'تنزيل وتثبيت'),
              ),
            ],
          ),
        ),
      );
      if (install) await _downloadMandatoryUpdate(apkUrl);
    } catch (e) {
      if (mounted) {
        messengerKey.currentState?.showSnackBar(
          SnackBar(content: Text('تعذر التحقق من التحديث الإجباري: $e')),
        );
      }
    } finally {
      _automaticUpdateCheckInProgress = false;
    }
  }

  Future<void> _downloadMandatoryUpdate(String apkUrl) async {
    HttpClient? client;
    try {
      final uri = Uri.tryParse(apkUrl);
      if (uri == null || uri.scheme != 'https') {
        throw Exception('رابط ملف التحديث غير صالح');
      }
      client = HttpClient();
      final request = await client.getUrl(uri);
      final response = await request.close();
      if (response.statusCode != 200) {
        throw Exception('فشل تنزيل التحديث (${response.statusCode})');
      }
      final directory = await getTemporaryDirectory();
      final file = File('${directory.path}/shamtv-update.apk');
      if (await file.exists()) await file.delete();
      await response.pipe(file.openWrite());
      final header = await file.openRead(0, 2).fold<List<int>>(
        <int>[],
        (all, chunk) => all..addAll(chunk),
      );
      if (await file.length() < 1024 || header.length < 2 ||
          header[0] != 0x50 || header[1] != 0x4B) {
        await file.delete();
        throw Exception('الملف الذي تم تنزيله ليس APK صالحاً');
      }
      await OpenFilex.open(
        file.path,
        type: 'application/vnd.android.package-archive',
      );
    } catch (e) {
      if (mounted) messengerKey.currentState?.showSnackBar(
        SnackBar(content: Text('تعذر تنزيل التحديث الإجباري: $e')),
      );
    } finally {
      client?.close(force: true);
    }
  }

  // جلب إعداد الشارة من Supabase
  Future<void> loadCategoryBadgeSetting() async {
    try {
      final result = await AuthService.client
          .from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'show_category_badge')
          .maybeSingle();

      if (!mounted) return;

      final value = result?['setting_value'];

      setState(() {
        showCategoryBadge = value == true ||
            value.toString().toLowerCase() == 'true';
      });
    } catch (_) {
      // في حال فشل الاتصال يبقى الإعداد السابق كما هو.
    }
  }

  Future<void> loadHomeStripCounts() async {
    try {
      final rows = await AuthService.client
          .from('app_settings')
          .select('setting_key,setting_value')
          .inFilter('setting_key', ['movies_grid_columns', 'series_grid_columns']);
      int moviesCount = homeMoviesStripCount;
      int seriesCount = homeSeriesStripCount;
      for (final row in rows) {
        final key = row['setting_key']?.toString();
        final count = int.tryParse(row['setting_value']?.toString() ?? '');
        if (count == null) continue;
        if (key == 'movies_grid_columns') moviesCount = count;
        if (key == 'series_grid_columns') seriesCount = count;
      }
      if (!mounted) return;
      setState(() {
        homeMoviesStripCount = moviesCount.clamp(2, 6).toInt();
        homeSeriesStripCount = seriesCount.clamp(2, 6).toInt();
      });
    } catch (_) {
      // Keep the default poster count if the setting is unavailable.
    }
  }

  void _onThemeChanged() {
    if (mounted) setState(() {});
  }

  void onHomeSettingsChanged() {
    unawaited(loadHomeStripCounts());
    unawaited(loadCategoryBadgeSetting());
  }

  void onAuthChanged() {
    if (mounted) setState(() {});
  }

  void onProfileChanged() {
    recentHistory = ShamTVLocalStore.getHistory();
    if (mounted) setState(() {});
  }

  void onChannelsChanged() {
    if (mounted) setState(() {
      channels = SupabaseService.getChannels(limit: 10);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      unawaited(_checkMandatoryUpdateOnLaunch());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AppTheme.revision.removeListener(_onThemeChanged);
    authRefreshNotifier.removeListener(onAuthChanged);
    appSettingsRefreshNotifier.removeListener(onHomeSettingsChanged);
    localProfileRefreshNotifier.removeListener(onProfileChanged);
    channelRefreshNotifier.removeListener(onChannelsChanged);
    _featuredTimer?.cancel();
    _featuredController.dispose();
    super.dispose();
  }

  Future<List<Map<String, dynamic>>> _loadAnimeFromPackages() async {
    try {
      // Read anime-named packages regardless of singular/plural type spelling.
      final packageRows = await AuthService.client
          .from('content_packages')
          .select('id,name,content_type');
      final animePackages = packageRows
          .map((row) => Map<String, dynamic>.from(row))
          .where((row) {
            final name = valueOf(row['name'])
                .toLowerCase()
                .replaceAll('أ', 'ا')
                .replaceAll('إ', 'ا')
                .replaceAll('آ', 'ا');
            return name.contains('انمي') || name.contains('anime');
          })
          .toList();

      final byKey = <String, Map<String, dynamic>>{};
      await Future.wait(animePackages.map((package) async {
        final rawType = valueOf(package['content_type']).toLowerCase();
        final type = (rawType == 'movie' || rawType == 'movies' ||
                rawType == 'film' || rawType == 'films')
            ? 'movie'
            : (rawType == 'series' || rawType == 'serie' ||
                    rawType == 'tv' || rawType == 'show')
                ? 'series'
                : '';
        if (type.isEmpty) return;

        final packageId = valueOf(package['id']);
        if (packageId.isEmpty) return;
        // The package already determines the content table. Do not require
        // an exact content_type match on the junction table.
        final links = <Map<String, dynamic>>[];
        for (var offset = 0;; offset += 500) {
          final page = await AuthService.client
              .from('content_package_items')
              .select('content_id')
              .eq('package_id', packageId)
              .order('id')
              .range(offset, offset + 499);
          links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
          if (page.length < 500) break;
        }
        final ids = links
            .map((row) => valueOf(row['content_id']))
            .where((id) => id.isNotEmpty)
            .toSet()
            .toList();
        if (ids.isEmpty) return;

        final table = type == 'movie' ? 'movies' : 'series';
        // Load package content in small batches. Anime packages can contain
        // hundreds of movies, and one huge IN-filter creates an oversized URL.
        const batchSize = 50;
        for (var start = 0; start < ids.length; start += batchSize) {
          final end = (start + batchSize < ids.length)
              ? start + batchSize
              : ids.length;
          final batchIds = ids.sublist(start, end);
          final rows = await AuthService.client
              .from(table)
              .select()
              .inFilter('id', batchIds)
              .eq('is_published', true)
              .order('created_at', ascending: false)
              .limit(10);
          for (final row in rows) {
            final item = Map<String, dynamic>.from(row);
            final id = valueOf(item['id']);
            if (id.isEmpty) continue;
            byKey['$type:$id'] = {...item, '_isSeries': type == 'series'};
          }
        }
      }));

      final result = byKey.values.toList();
      result.sort((a, b) {
        final dateA = DateTime.tryParse(valueOf(a['created_at'])) ?? DateTime(1970);
        final dateB = DateTime.tryParse(valueOf(b['created_at'])) ?? DateTime(1970);
        return dateB.compareTo(dateA);
      });
      return result.take(10).toList();
    } catch (_) {
      // Fallback: include anime-tagged records from the published catalogs.
      final lists = await Future.wait([movies, series]);
      return [
        ...lists[0]
            .where((item) => _hasAnimeCategory(item['category']))
            .take(10)
            .map((item) => {...item, '_isSeries': false}),
        ...lists[1]
            .where((item) => _hasAnimeCategory(item['category']))
            .take(10)
            .map((item) => {...item, '_isSeries': true}),
      ];
    }
  }

  bool _hasAnimeCategory(dynamic value) {
    final category = valueOf(value).toLowerCase();
    return category.contains('أنمي') ||
        category.contains('انمي') ||
        category.contains('anime');
  }

  Future<List<Map<String, dynamic>>> _applyHomeSimilarGroups(
    List<Map<String, dynamic>> sourceItems,
    String contentType,
  ) async {
    try {
      final row = await AuthService.client.from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'similar_content_groups').maybeSingle();
      final raw = row?['setting_value'];
      final value = raw is Map
          ? Map<String, dynamic>.from(raw)
          : raw is String && raw.trim().isNotEmpty
              ? Map<String, dynamic>.from(jsonDecode(raw) as Map)
              : <String, dynamic>{};
      final groups = (value['groups'] as List? ?? const [])
          .whereType<Map>()
          .map((g) => Map<String, dynamic>.from(g))
          .where((g) => g['content_type']?.toString() == contentType)
          .toList();
      if (groups.isEmpty) return sourceItems;
      final byId = <String, Map<String, dynamic>>{
        for (final item in sourceItems)
          if (valueOf(item['id']).isNotEmpty) valueOf(item['id']): item,
      };
      final replacements = <int, Map<String, dynamic>>{};
      final hidden = <String>{};
      final claimedIds = <String>{};
      for (final group in groups) {
        final members = (group['members'] as List? ?? const [])
            .whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
          ..sort((a, b) => ((a['order'] as num?)?.toInt() ?? 0)
              .compareTo((b['order'] as num?)?.toInt() ?? 0));
        if (members.length < 2) continue;
        final ids = members.map((m) => valueOf(m['id'])).toList();
        if (ids.any((id) => id.isEmpty) || ids.toSet().length != ids.length) continue;
        if (ids.any(claimedIds.contains)) continue;
        final missingIds = ids.where((id) => !byId.containsKey(id)).toList();
        final table = contentType == 'movie' ? 'movies' : 'series';
        for (var start = 0; start < missingIds.length; start += 50) {
          final end = start + 50 < missingIds.length ? start + 50 : missingIds.length;
          final rows = await AuthService.client.from(table).select()
              .inFilter('id', missingIds.sublist(start, end))
              .eq('is_published', true);
          for (final row in rows) {
            final record = Map<String, dynamic>.from(row);
            byId[valueOf(record['id'])] = record;
          }
        }
        if (ids.any((id) => !byId.containsKey(id))) continue;
        final records = <Map<String, dynamic>>[];
        for (var i = 0; i < members.length; i++) {
          final member = Map<String, dynamic>.from(byId[ids[i]]!);
          member['_groupOrder'] = (members[i]['order'] as num?)?.toInt() ?? i + 1;
          member['_groupLabel'] = valueOf(members[i]['label'],
              contentType == 'series' ? 'الموسم ${i + 1}' : 'الجزء ${i + 1}');
          records.add(member);
        }
        final primaryId = valueOf(group['primary_id']);
        final primary = records.firstWhere((record) => valueOf(record['id']) == primaryId,
            orElse: () => records.first);
        final firstIndex = sourceItems.indexWhere((item) => ids.contains(valueOf(item['id'])));
        if (firstIndex < 0) continue;
        replacements[firstIndex] = {
          ...primary,
          'title': valueOf(group['title'], valueOf(primary['title'])),
          'poster_url': valueOf(group['poster_url'], valueOf(primary['poster_url'])),
          '_isSimilarGroup': true,
          '_similarGroupType': contentType,
          '_similarGroupMembers': records,
          '_isSeries': contentType == 'series',
        };
        hidden.addAll(ids);
        claimedIds.addAll(ids);
      }
      final result = <Map<String, dynamic>>[];
      for (var i = 0; i < sourceItems.length; i++) {
        if (replacements[i] != null) result.add(replacements[i]!);
        if (!hidden.contains(valueOf(sourceItems[i]['id']))) result.add(sourceItems[i]);
      }
      return result;
    } catch (_) {
      return sourceItems;
    }
  }

  void loadData() {
    movies = SupabaseService.getMovies(limit: 10).then((items) => _applyHomeSimilarGroups(items, 'movie'));
    series = SupabaseService.getSeries(limit: 10).then((items) => _applyHomeSimilarGroups(items, 'series'));
    anime = _loadAnimeFromPackages();
    channels = SupabaseService.getChannels();
    featuredItems = Future.wait([movies, series]).then((lists) {
      final latestMovies = lists[0].take(2).map((item) => {...item, '_isSeries': false});
      final latestSeries = lists[1].take(2).map((item) => {...item, '_isSeries': true});
      return [...latestMovies, ...latestSeries];
    });
    _featuredTimer?.cancel();
    _featuredTimer = null;
    _featuredIndex = 0;
    if (_featuredController.hasClients) {
      _featuredController.jumpToPage(0);
    }
  }

  void _startFeaturedTimer(int count) {
    if (count < 2 || _featuredTimer != null) return;
    _featuredTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted || !_featuredController.hasClients) return;
      final next = (_featuredIndex + 1) % count;
      _featuredController.animateToPage(
        next,
        duration: const Duration(milliseconds: 550),
        curve: Curves.easeInOut,
      );
    });
  }

  Future<void> refreshData() async {
    setState(() { loadData(); recentHistory = ShamTVLocalStore.getHistory(); });

    await Future.wait([
      movies.then((_) {}).catchError((_) {}),
      series.then((_) {}).catchError((_) {}),
      channels.then((_) {}).catchError((_) {}),
      loadCategoryBadgeSetting(),
    ]);
  }

  List<Map<String, dynamic>> filterCategory(
    List<Map<String, dynamic>> items,
  ) {
    if (selectedCategory == 0) return items;

    final selected = categories[selectedCategory];

    return items.where((item) {
      final itemCategories = valueOf(item['category'])
          .split(RegExp(r'[,،|]'))
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty);
      return itemCategories.contains(selected);
    }).toList();
  }

  Widget sectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 22, 16, 12),
      child: Row(
        children: [
          Container(width: 4, height: 22, color: gold),
          const SizedBox(width: 9),
          Text(
            title,
            style: TextStyle(
              color: homeText,
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }

  Widget posterImage(String? url, {double height = 142}) {
    if (url == null || url.isEmpty) {
      return Container(
        height: height,
        color: panel,
        child: Center(
          child: Icon(Icons.movie, color: gold, size: 48),
        ),
      );
    }

    return Image.network(
      url,
      height: height,
      width: double.infinity,
      fit: BoxFit.cover,
      errorBuilder: (_, __, ___) {
        return Container(
          height: height,
          color: panel,
          child: Center(
            child: Icon(Icons.movie, color: gold, size: 48),
          ),
        );
      },
    );
  }

  void openDetails(
    Map<String, dynamic> item, {
    required bool isSeries,
  }) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => DetailsPage(
          item: item,
          isSeries: isSeries,
        ),
      ),
    );
  }

  Widget mediaCard(
    Map<String, dynamic> item, {
    required bool isSeries,
  }) {
    final poster = valueOf(item['poster_url']);
    final category = valueOf(item['category']);

    return GestureDetector(
      onTap: () => openDetails(item, isSeries: isSeries),
      child: Container(
        width: 108,
        margin: const EdgeInsets.only(left: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: SizedBox(
                width: 108,
                height: 142,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    posterImage(poster),

                    // إظهار التصنيف فوق البوستر حسب إعداد الإدارة
                    if (showCategoryBadge &&
                        category.trim().isNotEmpty)
                      Positioned(
                        top: 8,
                        right: 8,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: homeBadge,
                            borderRadius: BorderRadius.circular(7),
                          ),
                          child: Text(
                            category,
                            style: TextStyle(
                              color: homeText,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Container(
              width: double.infinity,
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              decoration: BoxDecoration(
                color: AppTheme.color('mediaTitleBackground'),
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(12)),
              ),
              child: Center(
                child: Text(
                  valueOf(item['title'], appText('بدون عنوان', 'Untitled', 'Başlıksız')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppTheme.color('mediaTitleText'),
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget mediaSection(
    String title,
    Future<List<Map<String, dynamic>>> future, {
    required bool isSeries,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        sectionTitle(title),
        SizedBox(
          height: 194,
          child: FutureBuilder<List<Map<String, dynamic>>>(
            future: future,
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return Center(
                  child: CircularProgressIndicator(color: gold),
                );
              }

              if (snapshot.hasError) {
                return Center(
                  child: Text(
                    'تعذر تحميل البيانات',
                    style: TextStyle(color: homeSecondaryText),
                  ),
                );
              }

              final sourceItems = snapshot.data ?? [];
              final items = sourceItems;

              if (items.isEmpty) {
                return Center(
                  child: Text(
                    'لا يوجد محتوى منشور حالياً',
                    style: TextStyle(color: homeSecondaryText),
                  ),
                );
              }

              return ListView.builder(
                scrollDirection: Axis.horizontal,
                reverse: true,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: items.length,
                itemBuilder: (context, index) {
                  final item = items[index];
                  return mediaCard(
                    item,
                    isSeries: item.containsKey('_isSeries')
                        ? item['_isSeries'] == true
                        : isSeries,
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }


  Widget recentChannelsSection() {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: recentHistory,
      builder: (context, snapshot) {
        final records = (snapshot.data ?? []).where((item) {
          final type = valueOf(item['contentType']).toLowerCase();
          return type == 'channel' || item['isChannel'] == true;
        }).take(12).toList();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            sectionTitle(appText('آخر القنوات مشاهدة', 'Recently Watched Channels', 'Son İzlenen Kanallar')),
            SizedBox(
              height: 112,
              child: snapshot.connectionState == ConnectionState.waiting
                  ? Center(child: CircularProgressIndicator(color: gold))
                  : records.isEmpty
                      ? Center(child: Text(appText('لا توجد قنوات تمت مشاهدتها بعد', 'No channels watched yet', 'Henüz kanal izlenmedi'), style: TextStyle(color: homeSecondaryText)))
                      : ListView.builder(
                          scrollDirection: Axis.horizontal,
                          reverse: true,
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          itemCount: records.length,
                          itemBuilder: (context, index) {
                            final record = records[index];
                            final item = record['item'] is Map
                                ? Map<String, dynamic>.from(record['item'] as Map)
                                : <String, dynamic>{};
                            final logo = valueOf(item['logo_url'] ?? record['poster_url']);
                            return GestureDetector(
                              onTap: () => openWatchRecord(context, record),
                              child: Container(
                                width: 150,
                                margin: const EdgeInsets.only(left: 10),
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(12)),
                                child: Row(children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(30),
                                    child: SizedBox(
                                      width: 62, height: 62,
                                      child: logo.isEmpty
                                          ? ColoredBox(color: bg, child: Icon(Icons.live_tv, color: gold))
                                          : Image.network(logo, fit: BoxFit.cover,
                                              errorBuilder: (_, __, ___) => ColoredBox(color: bg, child: Icon(Icons.live_tv, color: gold))),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(child: Text(valueOf(record['title'], appText('قناة', 'Channel', 'Kanal')), maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(color: homeText, fontWeight: FontWeight.bold))),
                                ]),
                              ),
                            );
                          },
                        ),
            ),
          ],
        );
      },
    );
  }

  Widget continueWatchingSection() {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: recentHistory,
      builder: (context, snapshot) {
        final records = (snapshot.data ?? []).where((item) =>
          (int.tryParse(item['position']?.toString() ?? '') ?? 0) > 0).take(12).toList();
        if (snapshot.connectionState == ConnectionState.waiting || records.isEmpty) return const SizedBox.shrink();
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          sectionTitle('تابع المشاهدة'),
          SizedBox(height: 205, child: ListView.builder(
            scrollDirection: Axis.horizontal, reverse: true,
            padding: const EdgeInsets.symmetric(horizontal: 16), itemCount: records.length,
            itemBuilder: (context, index) {
              final record = records[index]; final poster = valueOf(record['poster_url']);
              return GestureDetector(
                onTap: () => openWatchRecord(context, record),
                child: Container(width: 145, margin: const EdgeInsets.only(left: 12),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    ClipRRect(borderRadius: BorderRadius.circular(10), child: SizedBox(width: 145, height: 145,
                      child: poster.isEmpty ? Container(color: panel, child: Icon(Icons.play_circle, color: gold, size: 42)) :
                        Image.network(poster, fit: BoxFit.cover, errorBuilder: (_, __, ___) =>
                          Container(color: panel, child: Icon(Icons.play_circle, color: gold, size: 42))))),
                    const SizedBox(height: 7),
                    Text(valueOf(record['title'], appText('محتوى', 'Content', 'İçerik')), maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: homeText, fontWeight: FontWeight.bold)),
                    Text('متابعة من ${formatWatchPosition(record['position'])}', style: TextStyle(color: gold, fontSize: 11)),
                  ]),
                ),
              );
            },
          )),
        ]);
      },
    );
  }

  Widget featuredHero() {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: featuredItems,
      builder: (context, snapshot) {
        final items = snapshot.data ?? [];
        if (snapshot.connectionState == ConnectionState.waiting && items.isEmpty) {
          return Container(
            height: 365,
            margin: const EdgeInsets.fromLTRB(12, 2, 12, 12),
            decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
            child: Center(child: CircularProgressIndicator(color: gold)),
          );
        }
        if (items.isEmpty) {
          return Container(
            height: 365,
            margin: const EdgeInsets.fromLTRB(12, 2, 12, 12),
            decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
            child: Center(
              child: Text(
                appText('لا يوجد محتوى مضاف حديثاً', 'No recent additions', 'Yeni eklenen içerik yok'),
                style: TextStyle(color: homeSecondaryText),
              ),
            ),
          );
        }
        _startFeaturedTimer(items.length);
        return Container(
          height: 365,
          margin: const EdgeInsets.fromLTRB(12, 2, 12, 12),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: const Color(0xFF171717),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              PageView.builder(
                controller: _featuredController,
                itemCount: items.length,
                onPageChanged: (index) {
                  if (mounted) setState(() => _featuredIndex = index);
                },
                itemBuilder: (context, index) {
                  final featured = items[index];
                  final isSeries = featured['_isSeries'] == true;
                  final poster = valueOf(featured['poster_url']);
                  final title = valueOf(
                    featured['title'],
                    appText('محتوى مميز', 'Featured content', 'Öne Çıkan İçerik'),
                  );
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      if (poster.isNotEmpty)
                        Image.network(
                          poster,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => const ColoredBox(color: Color(0xFF171717)),
                        )
                      else
                        const ColoredBox(color: Color(0xFF171717)),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black.withOpacity(0.05),
                              Colors.black.withOpacity(0.28),
                              Colors.black.withOpacity(0.96),
                            ],
                            stops: const [0.0, 0.42, 1.0],
                          ),
                        ),
                      ),
                      Positioned(
                        top: 14,
                        right: 14,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(color: gold, borderRadius: BorderRadius.circular(5)),
                          child: Text(
                            isSeries
                                ? appText('مسلسل جديد', 'NEW SERIES', 'YENİ DİZİ')
                                : appText('فيلم جديد', 'NEW MOVIE', 'YENİ FİLM'),
                            style: TextStyle(color: homeText, fontSize: 10, fontWeight: FontWeight.w900, letterSpacing: 1),
                          ),
                        ),
                      ),
                      Positioned(
                        left: 18,
                        right: 18,
                        bottom: 20,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              appText('أحدث الإضافات', 'LATEST ADDITIONS', 'SON EKLENENLER'),
                              style: const TextStyle(color: Color(0xFFFF4B55), fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 1),
                            ),
                            const SizedBox(height: 7),
                            Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: homeText, fontSize: 27, fontWeight: FontWeight.w900, height: 1.1),
                            ),
                            const SizedBox(height: 14),
                            Row(
                              children: [
                                ElevatedButton.icon(
                                  onPressed: () => openDetails(featured, isSeries: isSeries),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: gold,
                                    foregroundColor: homeText,
                                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
                                  ),
                                  icon: const Icon(Icons.play_arrow, size: 21),
                                  label: Text(appText('مشاهدة', 'Watch', 'İzle'), style: const TextStyle(fontWeight: FontWeight.bold)),
                                ),
                                const SizedBox(width: 9),
                                OutlinedButton.icon(
                                  onPressed: () => openDetails(featured, isSeries: isSeries),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: homeText,
                                    side: BorderSide(color: homeSecondaryText),
                                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
                                  ),
                                  icon: const Icon(Icons.info_outline, size: 18),
                                  label: Text(appText('التفاصيل', 'Details', 'Detaylar')),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
              if (items.length > 1)
                Positioned(
                  bottom: 7,
                  left: 0,
                  right: 0,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: List.generate(items.length, (index) {
                      final active = index == _featuredIndex;
                      return AnimatedContainer(
                        duration: const Duration(milliseconds: 220),
                        width: active ? 18 : 6,
                        height: 6,
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        decoration: BoxDecoration(
                          color: active ? gold : Colors.white54,
                          borderRadius: BorderRadius.circular(6),
                        ),
                      );
                    }),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget homeContent() {
    Widget mainCard({
      required IconData icon,
      required String title,
      required String subtitle,
      required Color accent,
      required VoidCallback onTap,
      bool live = false,
    }) {
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: onTap,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [accent.withOpacity(0.16), const Color(0xFF10151D)],
                  ),
                  border: Border.all(color: accent.withOpacity(0.30), width: 1),
                ),
                child: Stack(
                  children: [
                    Positioned(
                      right: 10, bottom: 7,
                      child: Icon(icon, size: 76, color: accent.withOpacity(0.045)),
                    ),
                    if (live)
                      Positioned(
                        top: 8, left: 9,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFF8D3441).withOpacity(0.24),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: const Color(0xFFE66D75).withOpacity(0.7)),
                          ),
                          child: const Text('● LIVE', style: TextStyle(color: Color(0xFFFF8585), fontSize: 9, fontWeight: FontWeight.w900, letterSpacing: 1)),
                        ),
                      ),
                    Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 48, height: 48,
                            decoration: BoxDecoration(
                              color: accent.withOpacity(0.14),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: accent.withOpacity(0.28)),
                            ),
                            child: Icon(icon, color: accent, size: 36),
                          ),
                          const SizedBox(height: 5),
                          Text(title, style: TextStyle(color: homeText, fontSize: 20, fontWeight: FontWeight.w800)),
                          const SizedBox(height: 2),
                          Text(subtitle, textAlign: TextAlign.center,
                            style: TextStyle(color: homeSecondaryText, fontSize: 11),
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget homePosterStrip(
      String title,
      Future<List<Map<String, dynamic>>> future, {
      required bool isSeries,
      required int visibleCount,
    }) {
      return SizedBox(
        height: 105,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 3, right: 3, bottom: 5),
              child: Row(
                children: [
                  Container(width: 3, height: 15, color: gold),
                  const SizedBox(width: 7),
                  Text(title, style: TextStyle(color: homeText, fontSize: 13, fontWeight: FontWeight.bold)),
                ],
              ),
            ),
            Expanded(
              child: FutureBuilder<List<Map<String, dynamic>>>(
                future: future,
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: gold)));
                  }
                  final items = snapshot.data ?? [];
                  if (items.isEmpty) {
                    return Align(
                      alignment: Alignment.centerRight,
                      child: Text('لا يوجد محتوى منشور حالياً', style: TextStyle(color: homeSecondaryText, fontSize: 10)),
                    );
                  }
                  return LayoutBuilder(
                    builder: (context, constraints) {
                      final count = visibleCount.clamp(2, 6).toInt();
                      final itemWidth = ((constraints.maxWidth - 8 * (count - 1)) / count).clamp(72.0, constraints.maxWidth).toDouble();
                      return ListView.builder(
                        scrollDirection: Axis.horizontal,
                        reverse: true,
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        itemCount: items.length,
                        itemBuilder: (context, index) {
                          final item = items[index];
                          final imageUrl = valueOf(item['poster_url'], valueOf(item['backdrop_url'], valueOf(item['logo_url'])));
                          final itemTitle = valueOf(item['title'], valueOf(item['name'], ''));
                          return GestureDetector(
                            onTap: () => openDetails(item, isSeries: isSeries),
                            child: Container(
                              width: itemWidth,
                              margin: const EdgeInsets.only(left: 8),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    if (imageUrl.isNotEmpty)
                                      Image.network(imageUrl, fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) => Container(color: panel, child: Icon(isSeries ? Icons.video_library : Icons.movie, color: gold, size: 22)))
                                    else
                                      Container(color: panel, child: Icon(isSeries ? Icons.video_library : Icons.movie, color: gold, size: 22)),
                                    Align(
                                      alignment: Alignment.bottomCenter,
                                      child: Container(
                                        width: double.infinity,
                                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                                        color: Colors.black.withOpacity(0.66),
                                        child: Text(itemTitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.w600)),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      );
    }

    Widget actionButton(IconData icon, String label, VoidCallback onTap, {Color? accent}) {
      final color = accent ?? homeText;
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5),
          child: SizedBox(
            height: 40,
            child: Material(
              color: const Color(0xFF292E38),
              borderRadius: BorderRadius.circular(12),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: onTap,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(icon, color: color, size: 17),
                    const SizedBox(width: 6),
                    Flexible(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: homeText, fontSize: 10, fontWeight: FontWeight.w600))),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final categoryCardsHeight = (MediaQuery.of(context).size.height * 0.46)
        .clamp(160.0, 230.0).toDouble();
    return Container(
      color: const Color(0xFF080E13),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 10, 22, 12),
        child: Column(
          children: [
            SizedBox(
              height: 54,
              child: Row(
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      RichText(text: TextSpan(children: [
                        TextSpan(text: 'SHAM ', style: TextStyle(color: homeText, fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 1)),
                        TextSpan(text: 'TV PLUS', style: TextStyle(color: const Color(0xFF27B889), fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 1)),
                      ])),
                      Text('عالمك الترفيهي في مكان واحد', style: TextStyle(color: homeSecondaryText, fontSize: 9)),
                    ],
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                    decoration: BoxDecoration(color: const Color(0xFF26343A), borderRadius: BorderRadius.circular(22)),
                    child: const Text('جاهز للمشاهدة...', style: TextStyle(color: Color(0xFF35C99A), fontSize: 10, fontWeight: FontWeight.w600)),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: appText('الإعدادات', 'Settings', 'Ayarlar'),
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AppSettingsPage())),
                    icon: const Icon(Icons.settings_rounded, color: Color(0xFFE5EAF0), size: 22),
                    style: IconButton.styleFrom(backgroundColor: const Color(0xFF29313B), fixedSize: const Size(42, 42)),
                  ),
                  const SizedBox(width: 12),
                  Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(TimeOfDay.now().format(context), style: TextStyle(color: homeText, fontSize: 17, fontWeight: FontWeight.w700)),
                      Text(DateTime.now().toString().substring(0, 10), style: TextStyle(color: homeSecondaryText, fontSize: 9)),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 7),
            SizedBox(
              height: categoryCardsHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  mainCard(icon: Icons.video_library_rounded, title: 'المسلسلات', subtitle: 'أحدث وأقوى المسلسلات',
                    accent: const Color(0xFF8588F5), onTap: () => setState(() => selectedTab = 2)),
                  mainCard(icon: Icons.live_tv_rounded, title: 'القنوات', subtitle: 'أفضل القنوات بين يديك',
                    accent: const Color(0xFF39C99C), live: true,
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ChannelsPackagesPage(cinemaLaunch: true)))),
                  mainCard(icon: Icons.local_movies_rounded, title: 'الأفلام', subtitle: 'أحدث الأفلام وأفضلها',
                    accent: const Color(0xFFF2B84D), onTap: () => setState(() => selectedTab = 1)),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
        ),
      ),
    );
  }

  Widget moviesPage() {
    return PackageCatalogPage(
      contentType: 'movie',
      title: appText('الأفلام', 'Movies', 'Filmler'),
      onSelect: (item) => openDetails(item, isSeries: false),
      onHome: () { if (mounted) setState(() => selectedTab = 0); },
    );
  }

  Widget tvPage() {
    return PackageCatalogPage(
      contentType: 'series',
      title: appText('المسلسلات', 'Series', 'Diziler'),
      onSelect: (item) => openDetails(item, isSeries: true),
      onHome: () { if (mounted) setState(() => selectedTab = 0); },
    );
  }

  Widget channelsPage() {
    return const ChannelsPackagesPage();
  }

  Widget _buildFloatingNavItem({
    required IconData icon,
    required IconData selectedIcon,
    required String label,
    required int index,
  }) {
    final selected = selectedTab == index;
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(19),
            onTap: () {
              if (index == 3) {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => const ChannelsPackagesPage(cinemaLaunch: true),
                  ),
                );
                return;
              }
              if (index == 4) {
                Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AppSettingsPage()));
                return;
              }
              if (selectedTab != index) {
                setState(() => selectedTab = index);
              }
            },
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 230),
              curve: Curves.easeOutCubic,
              decoration: BoxDecoration(
                gradient: selected
                    ? LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          Color.lerp(bottomNavPrimary, Colors.white, 0.18)!,
                          bottomNavPrimary,
                          Color.lerp(bottomNavPrimary, Colors.black, 0.12)!,
                        ],
                      )
                    : null,
                borderRadius: BorderRadius.circular(18),
                boxShadow: selected
                    ? [
                        BoxShadow(
                          color: bottomNavPrimary.withOpacity(0.32),
                          blurRadius: 13,
                          spreadRadius: -2,
                          offset: const Offset(0, 3),
                        ),
                        BoxShadow(
                          color: Colors.white.withOpacity(0.18),
                          blurRadius: 3,
                          offset: const Offset(0, 1),
                        ),
                      ]
                    : const [],
              ),
              child: Center(
                child: AnimatedScale(
                  scale: selected ? 1.04 : 1,
                  duration: const Duration(milliseconds: 220),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        selected ? selectedIcon : icon,
                        size: selected ? 21 : 20,
                        color: selected
                            ? Colors.black.withOpacity(0.88)
                            : bottomNavSecondaryText,
                      ),
                      const SizedBox(height: 3),
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: selected
                              ? Colors.black.withOpacity(0.9)
                              : bottomNavSecondaryText,
                          fontSize: selected ? 9.5 : 9,
                          fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      homeContent(),
      moviesPage(),
      tvPage(),
      const SizedBox.shrink(),
      const SizedBox.shrink(),
    ];

    return PopScope(
      canPop: false,
      onPopInvoked: _handleSystemBack,
      child: Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: bg,
        body: SafeArea(
          child: IndexedStack(
            index: selectedTab,
            children: pages,
          ),
        ),
      ),
      ),
    );
  }
}

class PackageCatalogPage extends StatefulWidget {
  final String contentType;
  final String title;
  final ValueChanged<Map<String, dynamic>> onSelect;
  final VoidCallback? onHome;

  const PackageCatalogPage({
    super.key,
    required this.contentType,
    required this.title,
    required this.onSelect,
    this.onHome,
  });

  @override
  State<PackageCatalogPage> createState() => _PackageCatalogPageState();
}

class _PackageCatalogPageState extends State<PackageCatalogPage> {
  String get themeSection => widget.contentType == 'movie'
      ? 'movies'
      : widget.contentType == 'series'
          ? 'series'
          : 'live';
  Color get sectionBackground => AppTheme.sectionColor(themeSection, 'background');
  Color get sectionPrimary => AppTheme.sectionColor(themeSection, 'primary');
  Color get sectionPanel => AppTheme.sectionColor(themeSection, 'panel');
  Color get sectionText => AppTheme.sectionColor(themeSection, 'text');
  Color get sectionSecondaryText => AppTheme.sectionColor(themeSection, 'secondaryText');
  Color get sectionButton => AppTheme.sectionColor(themeSection, 'button');
  Color get sectionBorder => AppTheme.sectionColor(themeSection, 'border');
  Color get sectionPackageBorder => AppTheme.sectionColor(themeSection, 'packageBorder');
  Color get sectionBadge => AppTheme.sectionColor(themeSection, 'badge');
  Color get packageMenuBackground => AppTheme.sectionColor('packageMenu', 'background');
  Color get packageMenuPrimary => AppTheme.sectionColor('packageMenu', 'primary');
  Color get packageMenuPanel => AppTheme.sectionColor('packageMenu', 'panel');
  Color get packageMenuText => AppTheme.sectionColor('packageMenu', 'text');
  Color get packageMenuSecondaryText => AppTheme.sectionColor('packageMenu', 'secondaryText');
  Color get packageMenuBorder => AppTheme.sectionColor('packageMenu', 'border');

  bool loading = true;
  bool sidebarOpen = false;
  bool swipeSidebarEnabled = true;
  String? error;
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  String _searchQuery = '';
  String? _selectedSearchCategory;
  bool _searchFocused = false;
  String? selectedPackageId;
  int gridColumns = 5;
  int _packagePageIndex = 0;
  double titleFontSize = 12;
  double posterScale = 1.0;
  double sidebarWidth = 110;
  double sidebarButtonSize = 42;
  double packageFontSize = 11;
  double sectionFontSize = 12;
  double packageIconSize = 15;
  double packageItemHeight = 38;
  double sidebarButtonX = 2;
  double sidebarButtonY = 2;
  List<Map<String, dynamic>> packages = [];
  static const int _packagePageSize = 50;
  final Map<String, List<Map<String, dynamic>>> packageContents = {};
  final Map<String, List<Map<String, dynamic>>> _allPackageSeriesContents = {};
  final Map<String, int> _packageOffsets = {};
  final Map<String, bool> _packageHasMore = {};
  final Map<String, bool> _packageLoadingMore = {};
  List<Map<String, dynamic>> allCatalogItems = [];
  bool _allCatalogItemsLoaded = false;
  Future<void>? _searchCatalogFuture;

  String get tableName => widget.contentType == 'movie' ? 'movies' : 'series';

  @override
  void initState() {
    super.initState();
    AppTheme.revision.addListener(_onThemeChanged);
    appSettingsRefreshNotifier.addListener(_onSidebarSettingsChanged);
    _loadSidebarSettings();
    _loadGridColumnsSetting();
    _searchFocusNode.addListener(() {
      if (mounted) setState(() => _searchFocused = _searchFocusNode.hasFocus);
      if (_searchFocusNode.hasFocus) {
        _loadAllCatalogItemsForSearch();
      }
    });
    _loadPackages();
  }

  void _onThemeChanged() {
    if (mounted) setState(() {});
  }

  void _onSidebarSettingsChanged() {
    _loadSidebarSettings();
    _loadGridColumnsSetting();
  }

  Future<void> _loadGridColumnsSetting() async {
    try {
      final key = widget.contentType == 'movie'
          ? 'movies_grid_columns_sham_tv_plus'
          : 'series_grid_columns_sham_tv_plus';
      final rows = await AuthService.client
          .from('app_settings')
          .select('setting_key,setting_value')
          .inFilter('setting_key', [
            key,
            widget.contentType == 'movie'
                ? 'movies_title_font_size_sham_tv_plus'
                : 'series_title_font_size_sham_tv_plus',
            widget.contentType == 'movie'
                ? 'movies_poster_scale_sham_tv_plus'
                : 'series_poster_scale_sham_tv_plus',
          ]);
      int? columns;
      double? fontSize;
      double? savedPosterScale;
      for (final row in rows) {
        final settingKey = row['setting_key']?.toString();
        if (settingKey == key) {
          columns = int.tryParse(row['setting_value']?.toString() ?? '');
        } else if (settingKey?.endsWith('_title_font_size_sham_tv_plus') == true) {
          fontSize = double.tryParse(row['setting_value']?.toString() ?? '');
        } else if (settingKey?.endsWith('_poster_scale_sham_tv_plus') == true) {
          savedPosterScale = double.tryParse(row['setting_value']?.toString() ?? '');
        }
      }
      if (mounted) {
        setState(() {
          if (columns != null) gridColumns = columns!.clamp(2, 6).toInt();
          if (fontSize != null) titleFontSize = fontSize!.clamp(9, 18).toDouble();
          if (savedPosterScale != null) posterScale = savedPosterScale!.clamp(0.35, 2.0).toDouble();
        });
      }
    } catch (_) {}
  }

  Future<void> _loadSidebarSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      sidebarWidth = (prefs.getDouble('shamtv_catalog_sidebar_width') ?? 110).clamp(90, 160).toDouble();
      sidebarButtonSize = (prefs.getDouble('shamtv_catalog_sidebar_button') ?? 42).clamp(34, 56).toDouble();
      sidebarButtonX = (prefs.getDouble('shamtv_catalog_button_x') ?? 2).clamp(0, 100).toDouble();
      sidebarButtonY = (prefs.getDouble('shamtv_catalog_button_y') ?? 2).clamp(0, 100).toDouble();
      packageFontSize = (prefs.getDouble('shamtv_catalog_package_font') ?? 11).clamp(9, 15).toDouble();
      sectionFontSize = (prefs.getDouble('shamtv_catalog_section_font') ?? 12).clamp(10, 16).toDouble();
      packageIconSize = (prefs.getDouble('shamtv_catalog_package_icon') ?? 15).clamp(12, 22).toDouble();
      packageItemHeight = (prefs.getDouble('shamtv_catalog_package_height') ?? 38).clamp(30, 60).toDouble();
      swipeSidebarEnabled = prefs.getBool('shamtv_swipe_packages_sidebar') ?? true;
    });
  }

  @override
  void dispose() {
    AppTheme.revision.removeListener(_onThemeChanged);
    appSettingsRefreshNotifier.removeListener(_onSidebarSettingsChanged);
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  Future<void> _loadAllCatalogItemsForSearch() async {
    if (_allCatalogItemsLoaded) return;
    if (_searchCatalogFuture != null) return _searchCatalogFuture!;
    _searchCatalogFuture = () async {
      try {
        final rows = <Map<String, dynamic>>[];
        for (var offset = 0;; offset += 500) {
          final page = await AuthService.client
              .from(tableName)
              .select()
              .eq('is_published', true)
              .order('created_at', ascending: false)
              .order('id')
              .range(offset, offset + 499);
          rows.addAll(page.map((row) => Map<String, dynamic>.from(row)));
          if (page.length < 500) break;
        }
        rows.sort((a, b) => _seriesDisplayDate(b).compareTo(_seriesDisplayDate(a)));
         allCatalogItems = rows;
        _allCatalogItemsLoaded = true;
      } catch (_) {
        // Search can still use the items already loaded in package batches.
      } finally {
        _searchCatalogFuture = null;
        if (mounted) setState(() {});
      }
    }();
    return _searchCatalogFuture!;
  }

  Future<List<Map<String, dynamic>>> _applySimilarContentGroups(
    List<Map<String, dynamic>> sourceItems, {
    String? packageId,
  }) async {
    if (widget.contentType != 'movie' && widget.contentType != 'series') {
      return sourceItems;
    }
    try {
      final row = await AuthService.client
          .from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'similar_content_groups')
          .maybeSingle();
      final raw = row?['setting_value'];
      final value = raw is Map
          ? Map<String, dynamic>.from(raw)
          : raw is String && raw.trim().isNotEmpty
              ? Map<String, dynamic>.from(jsonDecode(raw) as Map)
              : <String, dynamic>{};
      final groups = (value['groups'] as List? ?? const [])
          .whereType<Map>()
          .map((group) => Map<String, dynamic>.from(group))
          .where((group) => group['content_type']?.toString() == widget.contentType)
          .toList();
      if (groups.isEmpty) return sourceItems;

      final flatItems = <Map<String, dynamic>>[];
      for (final item in sourceItems) {
        if (item['_isSimilarGroup'] == true) {
          flatItems.addAll((item['_similarGroupMembers'] as List? ?? const [])
              .whereType<Map>()
              .map((member) => Map<String, dynamic>.from(member)));
        } else {
          flatItems.add(Map<String, dynamic>.from(item));
        }
      }
      final byId = <String, Map<String, dynamic>>{
        for (final item in flatItems)
          if (valueOf(item['id']).isNotEmpty) valueOf(item['id']): item,
      };
      final replacements = <int, Map<String, dynamic>>{};
      final hiddenIds = <String>{};
      final claimedIds = <String>{};

      for (final group in groups) {
        final members = (group['members'] as List? ?? const [])
            .whereType<Map>()
            .map((member) => Map<String, dynamic>.from(member))
            .toList()
          ..sort((a, b) => ((a['order'] as num?)?.toInt() ?? 0)
              .compareTo((b['order'] as num?)?.toInt() ?? 0));
        if (members.length < 2) continue;
        final memberIds = members.map((m) => valueOf(m['id'])).toList();
        if (memberIds.any((id) => id.isEmpty) || memberIds.toSet().length != memberIds.length) continue;
        if (memberIds.any(claimedIds.contains)) continue;
        if (packageId != null) {
          final links = await AuthService.client.from('content_package_items')
              .select('content_id')
              .eq('package_id', packageId)
              .eq('content_type', widget.contentType)
              .inFilter('content_id', memberIds);
          final linkedIds = links.map((link) => valueOf(link['content_id'])).toSet();
          // A merged group belongs here when at least one member is linked to this package.
          // Keep all group members together so seasons/parts remain accessible.
          if (!memberIds.any(linkedIds.contains)) continue;
        }
        final missingIds = memberIds.where((id) => !byId.containsKey(id)).toList();
        for (var start = 0; start < missingIds.length; start += 50) {
          final end = start + 50 < missingIds.length ? start + 50 : missingIds.length;
          final rows = await AuthService.client.from(tableName).select()
              .inFilter('id', missingIds.sublist(start, end))
              .eq('is_published', true);
          for (final row in rows) {
            final record = Map<String, dynamic>.from(row);
            byId[valueOf(record['id'])] = record;
          }
        }
        if (memberIds.any((id) => !byId.containsKey(id))) continue;
        final records = <Map<String, dynamic>>[];
        for (var i = 0; i < members.length; i++) {
          final record = Map<String, dynamic>.from(byId[memberIds[i]]!);
          record['_groupOrder'] = (members[i]['order'] as num?)?.toInt() ?? i + 1;
          record['_groupLabel'] = valueOf(members[i]['label'],
              widget.contentType == 'series' ? 'الموسم ${i + 1}' : 'الجزء ${i + 1}');
          records.add(record);
        }
        final primaryId = valueOf(group['primary_id']);
        final primary = records.firstWhere((record) => valueOf(record['id']) == primaryId,
            orElse: () => records.first);
        final firstIndex = flatItems.indexWhere((item) => memberIds.contains(valueOf(item['id'])));
        if (firstIndex < 0) continue;
        replacements[firstIndex] = {
          ...primary,
          'title': valueOf(group['title'], valueOf(primary['title'])),
          'poster_url': valueOf(group['poster_url'], valueOf(primary['poster_url'])),
          '_isSimilarGroup': true,
          '_similarGroupType': widget.contentType,
          '_similarGroupMembers': records,
          '_isSeries': widget.contentType == 'series',
        };
        hiddenIds.addAll(memberIds);
        claimedIds.addAll(memberIds);
      }

      final result = <Map<String, dynamic>>[];
      for (var i = 0; i < flatItems.length; i++) {
        final replacement = replacements[i];
        if (replacement != null) result.add(replacement);
        if (!hiddenIds.contains(valueOf(flatItems[i]['id']))) {
          result.add(flatItems[i]);
        }
      }
      return result;
    } catch (_) {
      return sourceItems;
    }
  }

  Future<void> _loadMorePackage(String packageId) async {
    if (_packageLoadingMore[packageId] == true ||
        _packageHasMore[packageId] != true) return;
    if (mounted) {
      setState(() => _packageLoadingMore[packageId] = true);
    }
    try {
      final offset = _packageOffsets[packageId] ?? 0;
      final cachedSeries = _allPackageSeriesContents[packageId];
      if (widget.contentType == 'series' && cachedSeries != null) {
        final nextItems = cachedSeries.skip(offset).take(_packagePageSize).toList();
        packageContents[packageId] = [
          ...(packageContents[packageId] ?? <Map<String, dynamic>>[]),
          ...nextItems,
        ];
        _packageOffsets[packageId] = offset + nextItems.length;
        _packageHasMore[packageId] = _packageOffsets[packageId]! < cachedSeries.length;
        return;
      }
      final links = await AuthService.client
          .from('content_package_items')
          .select('content_id')
          .eq('package_id', packageId)
          .eq('content_type', widget.contentType)
          .order('id')
          .range(offset, offset + _packagePageSize - 1);
      final ids = links
          .map((row) => row['content_id'].toString())
          .where((id) => id.isNotEmpty)
          .toList();
      final items = <Map<String, dynamic>>[];
      if (ids.isNotEmpty) {
        final contentRows = await AuthService.client
            .from(tableName)
            .select()
            .inFilter('id', ids)
            .eq('is_published', true);
        items.addAll(contentRows.map((row) => Map<String, dynamic>.from(row)));
      }
      final current = packageContents[packageId] ?? <Map<String, dynamic>>[];
      final seen = current.map((item) => valueOf(item['id'])).toSet();
      current.addAll(items.where((item) => !seen.contains(valueOf(item['id']))));
      current.sort((a, b) => _seriesDisplayDate(b).compareTo(_seriesDisplayDate(a)));
      packageContents[packageId] = await _applySimilarContentGroups(current, packageId: packageId);
      _packageOffsets[packageId] = offset + links.length;
      _packageHasMore[packageId] = links.length == _packagePageSize;
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) {
        setState(() => _packageLoadingMore[packageId] = false);
      }
    }
  }

  Widget _loadMorePackageButton(String packageId) {
    if (_packageHasMore[packageId] != true) return const SizedBox.shrink();
    final isLoading = _packageLoadingMore[packageId] == true;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Center(
        child: OutlinedButton(
          onPressed: isLoading ? null : () => _loadMorePackage(packageId),
          style: OutlinedButton.styleFrom(
            foregroundColor: sectionPrimary,
            side: BorderSide(color: sectionPrimary.withOpacity(0.55)),
          ),
          child: isLoading
              ? SizedBox(
                  width: 17,
                  height: 17,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: sectionPrimary,
                  ),
                )
              : Text(appText('تحميل المزيد', 'Load more', 'Daha fazla yükle')),
        ),
      ),
    );
  }

  Future<void> _loadPackages() async {
    if (mounted) {
      setState(() {
        loading = true;
        error = null;
        selectedPackageId = null;
      });
    }
    try {
      try {
        final namespacedGridKey = widget.contentType == 'movie'
            ? 'movies_grid_columns_sham_tv_plus'
            : 'series_grid_columns_sham_tv_plus';
        final legacyGridKey = widget.contentType == 'movie'
            ? 'movies_grid_columns'
            : 'series_grid_columns';
        var gridSetting = await AuthService.client
            .from('app_settings')
            .select('setting_value')
            .eq('setting_key', namespacedGridKey)
            .maybeSingle();
        // Preserve the previous layout the first time this app-specific key is used.
        gridSetting ??= await AuthService.client
            .from('app_settings')
            .select('setting_value')
            .eq('setting_key', legacyGridKey)
            .maybeSingle();
        final savedColumns = int.tryParse(
          gridSetting?['setting_value']?.toString() ?? '',
        );
        gridColumns = (savedColumns ?? 5).clamp(2, 6).toInt();
      } catch (_) {
        gridColumns = 5;
      }

      final rows = await AuthService.client
          .from('content_packages')
          .select('id,name,sort_order')
          .eq('content_type', widget.contentType)
          .order('sort_order')
          .order('created_at');

      final loadedPackages =
          rows.map((row) => Map<String, dynamic>.from(row)).toList();
      packageContents.clear();
      _packageOffsets.clear();
      _allPackageSeriesContents.clear();
      _packageHasMore.clear();
      _packageLoadingMore.clear();
      allCatalogItems = [];
      _allCatalogItemsLoaded = false;

      await Future.wait(loadedPackages.map((package) async {
        final packageId = package['id'].toString();
        // Fetch package links in bounded pages. Series packages may contain
        // thousands of records; avoid one unbounded response and a giant IN filter.
        final links = <Map<String, dynamic>>[];
        if (widget.contentType == 'series') {
          for (var linkOffset = 0;; linkOffset += 500) {
            final page = await AuthService.client
                .from('content_package_items')
                .select('content_id')
                .eq('package_id', packageId)
                .eq('content_type', widget.contentType)
                .order('id')
                .range(linkOffset, linkOffset + 499);
            links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
            if (page.length < 500) break;
          }
        } else {
          final page = await AuthService.client
              .from('content_package_items')
              .select('content_id')
              .eq('package_id', packageId)
              .eq('content_type', widget.contentType)
              .order('id')
              .range(0, _packagePageSize - 1);
          links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
        }
        final ids = links
            .map((row) => row['content_id'].toString())
            .where((id) => id.isNotEmpty)
            .toSet()
            .toList();
        var items = <Map<String, dynamic>>[];
        // Keep each PostgREST IN filter short instead of sending every series ID.
        const contentBatchSize = 50;
        for (var start = 0; start < ids.length; start += contentBatchSize) {
          final end = (start + contentBatchSize < ids.length)
              ? start + contentBatchSize
              : ids.length;
          final contentRows = await AuthService.client
              .from(tableName)
              .select()
              .inFilter('id', ids.sublist(start, end))
              .eq('is_published', true);
          items.addAll(contentRows.map((row) => Map<String, dynamic>.from(row)));
        }
        items.sort((a, b) => _seriesDisplayDate(b).compareTo(_seriesDisplayDate(a)));
        items = await _applySimilarContentGroups(items, packageId: packageId);
        if (widget.contentType == 'series') {
          _allPackageSeriesContents[packageId] = items;
          items = items.take(_packagePageSize).toList();
          _packageOffsets[packageId] = items.length;
          _packageHasMore[packageId] =
              _packageOffsets[packageId]! < _allPackageSeriesContents[packageId]!.length;
        } else {
          _packageOffsets[packageId] = links.length;
          _packageHasMore[packageId] = links.length == _packagePageSize;
        }
        packageContents[packageId] = items;
        _packageLoadingMore[packageId] = false;
      }));

      packages = loadedPackages;
      selectedPackageId = loadedPackages.isNotEmpty
          ? loadedPackages.first['id'].toString()
          : null;
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
  }

  List<String> get _availableSearchCategories {
    final categories = <String>{};
    for (final item in allCatalogItems) {
      categories.addAll(valueOf(item['category'])
          .split(RegExp(r'[,،|;؛]+'))
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty));
    }
    return categories.toList()..sort();
  }

  List<Map<String, dynamic>> _filterCatalogItems(List<Map<String, dynamic>> items) {
    final q = _searchQuery.trim().toLowerCase();
    return items.where((item) {
      final categoryText = valueOf(item['category']);
      final matchesCategory = _selectedSearchCategory == null ||
          categoryText.split(RegExp(r'[,،|;؛]+'))
              .map((value) => value.trim())
              .contains(_selectedSearchCategory);
      final text = [item['title'], item['title_en'], item['original_title'], item['category'], item['release_year']]
          .map((v) => v?.toString() ?? '').join(' ').toLowerCase();
      return matchesCategory && (q.isEmpty || text.contains(q));
    }).toList();
  }

  List<Map<String, dynamic>> get selectedItems {
    if (_searchQuery.trim().isNotEmpty || _selectedSearchCategory != null) {
      return _filterCatalogItems(allCatalogItems);
    }
    return selectedPackageId == null ? [] : _filterCatalogItems(packageContents[selectedPackageId!] ?? []);
  }

  void _openPackage(String id) {
    setState(() {
      selectedPackageId = id;
      _packagePageIndex = 0;
      sidebarOpen = false;
    });
  }

  Widget _poster(Map<String, dynamic> item, {double width = 66}) {
    final url = valueOf(item['poster_url']);
    final displayWidth = width.isFinite ? width * posterScale : width;
    return ClipRRect(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
      child: SizedBox(
        width: displayWidth,
        child: AspectRatio(
          aspectRatio: 0.68,
          child: url.isEmpty
              ? Container(
                  color: sectionPanel,
                  child: Icon(Icons.movie, color: sectionPrimary, size: 28),
                )
              : Image.network(
                  url,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => Container(
                    color: sectionPanel,
                    child: Icon(Icons.movie, color: sectionPrimary, size: 28),
                  ),
                ),
        ),
      ),
    );
  }

  Widget _packageShelf(Map<String, dynamic> package, double cardWidth) {
    final id = package['id'].toString();
    final contents = _filterCatalogItems(packageContents[id] ?? []);
    final name = package['name']?.toString() ?? 'باقة';

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: sectionText,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Text(
                '${contents.length} ${appText('عنصر', 'items', 'içerik')}',
                style: TextStyle(color: sectionSecondaryText, fontSize: 10),
              ),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: sectionButton),
                onPressed: () => _openPackage(id),
                child: Text(
                  appText('عرض الكل', 'See all', 'Tümünü gör'),
                  style: TextStyle(color: sectionPrimary, fontSize: 11),
                ),
              ),
            ],
          ),
          if (contents.isEmpty)
            Container(
              height: 82,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: sectionPanel,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                appText('لا يوجد محتوى في هذه الباقة حالياً',
                    'No content in this package yet',
                    'Bu pakette henüz içerik yok'),
                style: TextStyle(color: sectionSecondaryText, fontSize: 11),
              ),
            )
          else
            SizedBox(
              height: cardWidth / 0.68 + 42,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: contents.length,
                separatorBuilder: (_, __) => const SizedBox(width: 7),
                itemBuilder: (context, index) {
                  final item = contents[index];
                  return SizedBox(
                    width: cardWidth,
                    child: GestureDetector(
                      onTap: () => widget.onSelect(item),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _poster(item, width: cardWidth),
                          Container(
                            height: 42,
                            width: double.infinity,
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            decoration: BoxDecoration(
                              color: AppTheme.color('mediaTitleBackground'),
                              borderRadius: const BorderRadius.vertical(bottom: Radius.circular(8)),
                            ),
                            child: Text(
                              valueOf(item['title'],
                                  appText('بدون عنوان', 'Untitled', 'Başlıksız')),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: AppTheme.color('mediaTitleText'),
                                fontSize: titleFontSize.clamp(9, 18).toDouble(),
                                fontWeight: FontWeight.bold,
                                height: 1.12,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          _loadMorePackageButton(id),
          const SizedBox(height: 5),
          Divider(color: sectionBorder, height: 1),
        ],
      ),
    );
  }

  Widget _sidebar() {
    return Container(
      width: sidebarWidth,
      decoration: BoxDecoration(
        color: packageMenuBackground,
        border: Border(right: BorderSide(color: packageMenuBorder)),
      ),
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 8),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(7, 4, 7, 10),
            child: Text(
              appText('الباقات', 'PACKAGES', 'PAKETLER'),
              style: TextStyle(
                color: packageMenuText,
                fontSize: sectionFontSize,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          ...packages.map((package) {
            final id = package['id'].toString();
            final active = id == selectedPackageId;
            return Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Material(
                color: active ? packageMenuPrimary : packageMenuPanel,
                borderRadius: BorderRadius.circular(8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _openPackage(id),
                  child: SizedBox(
                    height: packageItemHeight,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Row(
                        children: [
                          Icon(
                            Icons.live_tv,
                            color: active ? packageMenuText : packageMenuSecondaryText,
                            size: packageIconSize,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              package['name']?.toString() ?? 'باقة',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: packageMenuText,
                                fontSize: packageFontSize,
                                fontWeight: active
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _allShelves() {
    return LayoutBuilder(
      builder: (context, constraints) {
        // أربع إلى خمس بطاقات تقريباً ضمن عرض الرف، مع إمكانية السحب لبقية المحتوى.
        final cardWidth =
            ((constraints.maxWidth - 30) / 4.4).clamp(48.0, 82.0).toDouble();
        return ListView.builder(
          padding: EdgeInsets.zero,
          itemCount: packages.length,
          itemBuilder: (context, index) =>
              _packageShelf(packages[index], cardWidth),
        );
      },
    );
  }

  Widget _packageDetails() {
    final package = packages.firstWhere(
      (entry) => entry['id'].toString() == selectedPackageId,
      orElse: () => <String, dynamic>{},
    );
    final contents = selectedItems;
    // The admin setting controls the number of posters in each row.
    final effectiveGridColumns = gridColumns.clamp(2, 6).toInt();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 5, 8, 5),
          child: Row(
            children: [
              Container(
                width: 3,
                height: 22,
                decoration: BoxDecoration(
                  color: sectionPrimary,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  package['name']?.toString() ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: sectionText,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Text(
                '${contents.length}',
                style: TextStyle(color: sectionSecondaryText, fontSize: 12),
              ),
            ],
          ),
        ),
        Expanded(
          child: contents.isEmpty
              ? RefreshIndicator(
                  color: sectionPrimary,
                  backgroundColor: sectionPanel,
                  onRefresh: _loadPackages,
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    children: [
                      SizedBox(
                        height: 220,
                        child: Center(
                          child: Text(
                            appText('لا يوجد محتوى في هذه الباقة حالياً',
                                'No content in this package yet',
                                'Bu pakette henüz içerik yok'),
                            style: TextStyle(color: sectionSecondaryText),
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              : RefreshIndicator(
                  color: sectionPrimary,
                  backgroundColor: sectionPanel,
                  onRefresh: _loadPackages,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      // Show two rows at a time. The admin setting controls
                      // how many posters appear across each row; remaining
                      // posters are reached by vertical scrolling.
                      final gridCellWidth = (constraints.maxWidth - 12 -
                              (effectiveGridColumns - 1) * 4) /
                          effectiveGridColumns;
                      // Fill each grid cell: previously the narrower centered
                      // card left large unused gaps between neighboring posters.
                      // Match the regular app's portrait poster ratio exactly.
                      // Do not clamp image height: that was stretching posters into
                      // wide rectangles on landscape screens.
                      final posterImageHeight = gridCellWidth / 0.68;
                      final rowHeight = posterImageHeight + 42;
                      final posterBaseWidth = gridCellWidth / posterScale;
                      return NotificationListener<ScrollNotification>(
                        onNotification: (notification) {
                          if (notification.metrics.axis == Axis.vertical &&
                              notification.metrics.extentAfter < 360 &&
                              _packageHasMore[selectedPackageId] == true) {
                            _loadMorePackage(selectedPackageId!);
                          }
                          return false;
                        },
                        child: GridView.builder(
                        scrollDirection: Axis.vertical,
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(6, 6, 6, 16),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: effectiveGridColumns,
                          mainAxisExtent: rowHeight,
                          crossAxisSpacing: 4,
                          mainAxisSpacing: 5,
                        ),
                        itemCount: contents.length,
                        itemBuilder: (context, index) {
                          final item = contents[index];
                          return GestureDetector(
                            onTap: () => widget.onSelect(item),
                            child: SizedBox(
                              width: double.infinity,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SizedBox(
                                    width: double.infinity,
                                    height: posterImageHeight,
                                    child: _poster(item, width: posterBaseWidth),
                                  ),
                                    Container(
                                      height: 42,
                                      alignment: Alignment.center,
                                      padding: const EdgeInsets.symmetric(horizontal: 4),
                                      decoration: BoxDecoration(
                                        color: AppTheme.color('mediaTitleBackground'),
                                        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(8)),
                                      ),
                                      child: Text(
                                        valueOf(item['title'],
                                            appText('بدون عنوان', 'Untitled', 'Başlıksız')),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          color: AppTheme.color('mediaTitleText'),
                                          fontWeight: FontWeight.bold,
                                          fontSize: titleFontSize.clamp(9, 18).toDouble(),
                                          height: 1.12,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final isArabic = appLocaleNotifier.value.languageCode == 'ar';
    return Container(
      color: const Color(0xFF050A08),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            SizedBox(
              height: 52,
              child: Directionality(
                textDirection: isArabic ? TextDirection.rtl : TextDirection.ltr,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 2, 14, 2),
                  child: Row(
                    children: [
                      Text(widget.title, style: TextStyle(
                        color: sectionText, fontSize: 20, fontWeight: FontWeight.w800)),
                      const Spacer(),
                      SizedBox(
                        width: 230,
                        height: 40,
                        child: TextField(
                          controller: _searchController,
                          focusNode: _searchFocusNode,
                          textDirection: TextDirection.rtl,
                          style: TextStyle(color: sectionText, fontSize: 13),
                          onChanged: (value) {
                            setState(() {
                              _searchQuery = value;
                              _selectedSearchCategory = null;
                            });
                            if (value.trim().isNotEmpty) _loadAllCatalogItemsForSearch();
                          },
                          decoration: InputDecoration(
                            hintText: widget.contentType == 'movie'
                                ? appText('بحث عن فيلم', 'Search movies', 'Film ara')
                                : appText('بحث عن مسلسل', 'Search series', 'Dizi ara'),
                            prefixIcon: Icon(Icons.search, color: sectionPrimary, size: 19),
                            suffixIcon: _searchQuery.isEmpty ? null : IconButton(
                              onPressed: () {
                                _searchController.clear();
                                setState(() => _searchQuery = '');
                              },
                              icon: Icon(Icons.close, color: sectionSecondaryText, size: 18),
                            ),
                            filled: true,
                            fillColor: const Color(0xFF101B16),
                            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(22),
                              borderSide: BorderSide(color: sectionBorder)),
                            enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(22),
                              borderSide: BorderSide(color: sectionBorder)),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Expanded(
              child: Row(
                children: [
                  SizedBox(
                    width: sidebarWidth.clamp(150.0, 205.0).toDouble(),
                    child: _sidebar(),
                  ),
                  Expanded(
                    child: Directionality(
                      textDirection: isArabic ? TextDirection.rtl : TextDirection.ltr,
                      child: Column(
                        children: [
                          if (_searchFocused && _searchQuery.trim().isEmpty && !loading)
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                children: _availableSearchCategories.map((category) => ActionChip(
                                  label: Text(category, style: const TextStyle(color: Colors.white)),
                                  backgroundColor: _selectedSearchCategory == category ? sectionPrimary : sectionPanel,
                                  side: BorderSide(color: sectionPrimary.withOpacity(0.45)),
                                  onPressed: () {
                                    setState(() {
                                      _selectedSearchCategory = category;
                                      _searchQuery = '';
                                      _searchController.clear();
                                      _searchFocusNode.unfocus();
                                    });
                                  },
                                )).toList(),
                              ),
                            ),
                          Expanded(
                            child: loading
                                ? Center(child: CircularProgressIndicator(color: sectionPrimary))
                                : error != null
                                    ? Center(child: Text(error!, style: const TextStyle(color: Colors.redAccent)))
                                    : packages.isEmpty
                                        ? Center(child: Text(
                                            appText('لا توجد باقات حالياً', 'No packages yet', 'Henüz paket yok'),
                                            style: TextStyle(color: sectionSecondaryText),
                                          ))
                                        : Padding(
                                            padding: const EdgeInsets.fromLTRB(8, 0, 12, 6),
                                            child: _packageDetails(),
                                          ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}


class AccountPage extends StatefulWidget {
  const AccountPage({super.key});

  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  bool loading = false;
  bool linkingGoogle = false;
  StreamSubscription<AuthState>? _accountAuthSubscription;

  @override
  void initState() {
    super.initState();
    authRefreshNotifier.addListener(onAuthChanged);
    _accountAuthSubscription =
        AuthService.client.auth.onAuthStateChange.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    authRefreshNotifier.removeListener(onAuthChanged);
    _accountAuthSubscription?.cancel();
    super.dispose();
  }

  void onAuthChanged() {
    if (mounted) setState(() {});
  }

  bool get isGoogleLinked {
    final user = AuthService.client.auth.currentUser;

    if (user == null) return false;

    return user.identities?.any(
          (identity) => identity.provider == 'google',
        ) ??
        false;
  }

  Future<void> openLogin() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const AuthPage(),
      ),
    );

    if (mounted) setState(() {});
  }

  Future<void> linkGoogleAccount() async {
    if (!AuthService.isLoggedIn) {
      showMessage('يرجى تسجيل الدخول أولاً');
      return;
    }

    if (isGoogleLinked) {
      showMessage('حساب Google مربوط بالفعل');
      return;
    }

    setState(() => linkingGoogle = true);

    try {
      await AuthService.linkGoogle();

      if (!mounted) return;

      showMessage(
        'تم فتح صفحة Google. أكمل الموافقة لربط حسابك.',
      );
    } catch (e) {
      if (!mounted) return;

      showMessage(
        e.toString().replaceFirst('Exception: ', ''),
      );
    } finally {
      if (mounted) {
        setState(() => linkingGoogle = false);
      }
    }
  }

  Future<void> logout() async {
    setState(() => loading = true);

    try {
      await AuthService.signOut();

      if (!mounted) return;

      setState(() {});
      showMessage('تم تسجيل الخروج');
    } catch (_) {
      if (!mounted) return;
      showMessage('تعذر تسجيل الخروج');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  void showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> inviteFriend() async {
    try {
      final row = await AuthService.client.from('app_settings')
          .select('setting_value').eq('setting_key', 'invite_link').maybeSingle();
      final raw = row?['setting_value'];
      final link = valueOf(raw is Map ? raw['url'] : raw);
      if (link.isEmpty) {
        showMessage('رابط الدعوة لم تتم إضافته بعد من لوحة الإدارة');
        return;
      }
      await AndroidIntent(
        action: 'android.intent.action.SEND',
        type: 'text/plain',
        arguments: {'android.intent.extra.TEXT': 'جرّب تطبيق ShamTV: $link'},
      ).launch();
    } catch (e) {
      showMessage('تعذر فتح المشاركة: $e');
    }
  }

  Widget accountTile({
    required IconData icon,
    required String title,
    String? subtitle,
    VoidCallback? onTap,
  }) {
    return Card(
      color: panel,
      margin: const EdgeInsets.symmetric(vertical: 6),
      child: ListTile(
        leading: Icon(icon, color: gold),
        title: Text(
          title,
          style: TextStyle(color: Colors.white),
        ),
        subtitle: subtitle == null
            ? null
            : Text(
                subtitle,
                style: TextStyle(color: Colors.white70),
              ),
        trailing: Icon(
          Icons.chevron_left,
          color: gold,
        ),
        onTap: onTap,
      ),
    );
  }

  Widget googleAccountTile() {
    final linked = isGoogleLinked;

    return Card(
      color: panel,
      margin: const EdgeInsets.symmetric(vertical: 6),
      child: ListTile(
        leading: Icon(
          Icons.g_mobiledata,
          color: gold,
          size: 32,
        ),
        title: Text(
          linked ? 'حساب Google مربوط' : 'ربط حساب Google',
          style: TextStyle(color: Colors.white),
        ),
        subtitle: Text(
          linked
              ? 'يمكنك تسجيل الدخول باستخدام Google'
              : 'اربط Gmail بحسابك الحالي دون إنشاء حساب جديد',
          style: TextStyle(color: Colors.white70),
        ),
        trailing: linked
            ? const Icon(
                Icons.check_circle,
                color: Colors.green,
              )
            : linkingGoogle
                ? SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      color: gold,
                      strokeWidth: 2,
                    ),
                  )
                : Icon(
                    Icons.link,
                    color: gold,
                  ),
        onTap: linked || linkingGoogle
            ? null
            : linkGoogleAccount,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final loggedIn = AuthService.isLoggedIn;

    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        const SizedBox(height: 25),
        Icon(
          Icons.account_circle,
          color: gold,
          size: 85,
        ),
        const SizedBox(height: 12),
        Center(
          child: Text(
            appText('حسابي', 'My Account', 'Hesabım'),
            style: TextStyle(
              color: Colors.white,
              fontSize: 25,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        const SizedBox(height: 25),

        if (!loggedIn) ...[
          Center(
            child: Text(
              appText('أهلاً بك في ShamTV', 'Welcome to ShamTV', 'ShamTV\'e hoş geldiniz'),
              style: TextStyle(
                color: Colors.white70,
                fontSize: 16,
              ),
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            height: 52,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: gold,
                foregroundColor: Colors.white,
              ),
              onPressed: openLogin,
              icon: const Icon(Icons.login),
              label: Text(
                appText('تسجيل الدخول أو إنشاء حساب', 'Sign in or create an account', 'Giriş yap veya hesap oluştur'),
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ),
          const SizedBox(height: 15),
          accountTile(icon: Icons.favorite_outline, title: appText('المفضلة', 'Favorites', 'Favoriler'), subtitle: appText('أفلامك ومسلسلاتك المحفوظة', 'Your saved movies and series', 'Kaydettiğiniz film ve diziler'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const FavoritesPage()))),
          accountTile(icon: Icons.history, title: appText('سجل المشاهدة', 'Watch History', 'İzleme Geçmişi'), subtitle: appText(appText('آخر ما شاهدته', 'What you watched recently', 'Son izledikleriniz'), 'What you watched recently', 'Son izledikleriniz'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const WatchHistoryPage()))),
          accountTile(icon: Icons.settings_outlined, title: appText('إعدادات التطبيق', 'App Settings', 'Uygulama Ayarları'), subtitle: appText('المشغل واللغة والشبكة والتخزين', 'Player, language, network and storage', 'Oynatıcı, dil, ağ ve depolama'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AppSettingsPage()))),
          accountTile(icon: Icons.person_add_alt_1, title: appText('دعوة صديق', 'Invite a Friend', 'Arkadaşını Davet Et'), subtitle: appText('مشاركة رابط ShamTV', 'Share the ShamTV link', 'ShamTV bağlantısını paylaş'),
            onTap: inviteFriend),
          accountTile(icon: Icons.policy_outlined, title: appText('حقوق التطبيق والخصوصية', 'Copyright & Privacy', 'Telif Hakkı ve Gizlilik'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PrivacyPage()))),
        ] else ...[
          Card(
            color: panel,
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                children: [
                  Icon(
                    Icons.account_circle,
                    color: gold,
                    size: 55,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    AuthService.userEmail ?? 'مستخدم ShamTV',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF493B25),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      AuthService.isOwner
                          ? appText('مالك التطبيق', 'App Owner', 'Uygulama Sahibi')
                          : AuthService.isAdmin
                              ? appText('مدير', 'Admin', 'Yönetici')
                              : appText('مستخدم', 'User', 'Kullanıcı'),
                      style: TextStyle(
                        color: gold,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          googleAccountTile(),

          if (AuthService.isAdmin)
            accountTile(
              icon: Icons.admin_panel_settings,
              title: appText('إدارة ShamTV', 'ShamTV Admin', 'ShamTV Yönetimi'),
              subtitle: appText('إعدادات وأدوات الإدارة', 'Administration settings and tools', 'Yönetim ayarları ve araçları'),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => AdminPage(
                      onPreviewChannel: (channel) async {
                        final channelId = valueOf(channel['id']).trim();
                        if (channelId.isEmpty) return;
                        try {
                          final loaded = await SupabaseService.getPlaybackServers(
                            contentType: 'channel',
                            contentId: channelId,
                          );
                          final servers = loaded
                              .where((server) => server['is_active'] != false &&
                                  _isPlayableChannelVideoServer(server))
                              .map((server) => Map<String, dynamic>.from(server))
                              .toList();
                          if (servers.isEmpty && valueOf(channel['stream_url']).trim().isNotEmpty) {
                            servers.add({'server_name': 'البث الأساسي', 'stream_url': valueOf(channel['stream_url']).trim(), 'is_active': true});
                          }
                          if (servers.isEmpty) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('لا يوجد رابط تشغيل فعال لهذه القناة')),
                            );
                            return;
                          }
                          var selected = servers.indexWhere((server) =>
                            valueOf(server['stream_url']).trim().isNotEmpty &&
                            StreamSourceDetector.isDirectMediaUrl(valueOf(server['stream_url']).trim()));
                          if (selected < 0) selected = 0;
                          await Navigator.of(context).push(MaterialPageRoute(
                            builder: (_) => ShamTVPlayerPage(
                              url: valueOf(servers[selected]['stream_url']).trim(),
                              title: valueOf(channel['name'], 'معاينة قناة'),
                              servers: servers,
                              initialServerIndex: selected,
                              progressKey: 'channel-$channelId',
                              contentType: 'channel',
                              contentId: channelId,
                              channelQueue: [Map<String, dynamic>.from(channel)],
                              channelIndex: 0,
                            ),
                          ));
                        } catch (error) {
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('تعذر فتح القناة: $error')),
                            );
                          }
                        }
                      },
                      openImportPage: (url, title, onSourcesDetected) async {
                        await Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => ShamTVWebPage(
                              url: url,
                              title: title,
                              onSourcesDetected: onSourcesDetected,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                );
              },
            ),

          accountTile(icon: Icons.favorite_outline, title: appText('المفضلة', 'Favorites', 'Favoriler'), subtitle: appText('أفلامك ومسلسلاتك المحفوظة', 'Your saved movies and series', 'Kaydettiğiniz film ve diziler'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const FavoritesPage()))),
          accountTile(icon: Icons.history, title: appText('سجل المشاهدة', 'Watch History', 'İzleme Geçmişi'), subtitle: appText(appText('آخر ما شاهدته', 'What you watched recently', 'Son izledikleriniz'), 'What you watched recently', 'Son izledikleriniz'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const WatchHistoryPage()))),
          accountTile(icon: Icons.settings_outlined, title: appText('إعدادات التطبيق', 'App Settings', 'Uygulama Ayarları'), subtitle: appText('المشغل واللغة والشبكة والتخزين', 'Player, language, network and storage', 'Oynatıcı, dil, ağ ve depolama'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AppSettingsPage()))),
          accountTile(icon: Icons.person_add_alt_1, title: appText('دعوة صديق', 'Invite a Friend', 'Arkadaşını Davet Et'), subtitle: appText('مشاركة رابط ShamTV', 'Share the ShamTV link', 'ShamTV bağlantısını paylaş'),
            onTap: inviteFriend),
          accountTile(icon: Icons.policy_outlined, title: appText('حقوق التطبيق والخصوصية', 'Copyright & Privacy', 'Telif Hakkı ve Gizlilik'),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PrivacyPage()))),

          const SizedBox(height: 15),

          SizedBox(
            height: 50,
            child: OutlinedButton.icon(
              onPressed: loading ? null : logout,
              style: OutlinedButton.styleFrom(
                foregroundColor: gold,
                side: BorderSide(color: gold),
              ),
              icon: loading
                  ? SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        color: gold,
                        strokeWidth: 2,
                      ),
                    )
                  : const Icon(Icons.logout),
              label: Text(appText('تسجيل الخروج', 'Sign out', 'Çıkış yap')),
            ),
          ),
        ],
      ],
    );
  }
}


class AppSettingsPage extends StatefulWidget {
  const AppSettingsPage({super.key});
  @override
  State<AppSettingsPage> createState() => _AppSettingsPageState();
}

class _AppSettingsPageState extends State<AppSettingsPage> {
  StreamSubscription<AuthState>? _settingsAuthSubscription;
  bool loading = true, wifiOnly = false, busy = false;
  Color get bg => AppTheme.sectionColor('settings', 'background');
  Color get gold => AppTheme.sectionColor('settings', 'primary');
  Color get panel => AppTheme.sectionColor('settings', 'panel');
  Color get settingsText => AppTheme.sectionColor('settings', 'text');
  Color get settingsSecondaryText => AppTheme.sectionColor('settings', 'secondaryText');
  Color get settingsButton => AppTheme.sectionColor('settings', 'button');
  Color get settingsBorder => AppTheme.sectionColor('settings', 'border');
  bool swipeSidebarEnabled = true;
  String language = 'ar';
  double sidebarWidth = 110;
  double sidebarButtonSize = 42;
  double sidebarButtonX = 2;
  double sidebarButtonY = 2;
  double packageFontSize = 11;
  double sectionFontSize = 12;
  double packageIconSize = 15;
  double packageItemHeight = 38;

  @override
  void initState() {
    super.initState();
    // الإعدادات ولوحة الإدارة فقط تعملان بالوضع الطولي.
    unawaited(SystemChrome.setPreferredOrientations(
      const [DeviceOrientation.portraitUp, DeviceOrientation.portraitDown],
    ));
    authRefreshNotifier.addListener(_refreshSettingsAuth);
    _settingsAuthSubscription = AuthService.client.auth.onAuthStateChange.listen((_) {
      _refreshSettingsAuth();
    });
    AppTheme.revision.addListener(_onThemeChanged);
    _load();
  }

  void _refreshSettingsAuth() {
    if (mounted) setState(() {});
  }

  void _onThemeChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    authRefreshNotifier.removeListener(_refreshSettingsAuth);
    _settingsAuthSubscription?.cancel();
    AppTheme.revision.removeListener(_onThemeChanged);
    unawaited(applyAppOrientationPolicy(true));
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      wifiOnly = prefs.getBool('shamtv_wifi_only') ?? false;
      language = prefs.getString('shamtv_language') ?? 'ar';
      sidebarWidth = (prefs.getDouble('shamtv_catalog_sidebar_width') ?? 110).clamp(90, 160).toDouble();
      sidebarButtonSize = (prefs.getDouble('shamtv_catalog_sidebar_button') ?? 42).clamp(34, 56).toDouble();
      sidebarButtonX = (prefs.getDouble('shamtv_catalog_button_x') ?? 2).clamp(0, 100).toDouble();
      sidebarButtonY = (prefs.getDouble('shamtv_catalog_button_y') ?? 2).clamp(0, 100).toDouble();
      packageFontSize = (prefs.getDouble('shamtv_catalog_package_font') ?? 11).clamp(9, 15).toDouble();
      sectionFontSize = (prefs.getDouble('shamtv_catalog_section_font') ?? 12).clamp(10, 16).toDouble();
      packageIconSize = (prefs.getDouble('shamtv_catalog_package_icon') ?? 15).clamp(12, 22).toDouble();
      packageItemHeight = (prefs.getDouble('shamtv_catalog_package_height') ?? 38).clamp(30, 60).toDouble();
      swipeSidebarEnabled = prefs.getBool('shamtv_swipe_packages_sidebar') ?? true;
      loading = false;
    });
  }

  Future<void> _setSwipeSidebar(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('shamtv_swipe_packages_sidebar', value);
    if (mounted) setState(() => swipeSidebarEnabled = value);
    appSettingsRefreshNotifier.value++;
  }

  Future<void> _saveSidebarSetting(String key, double value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(key, value);
    appSettingsRefreshNotifier.value++;
  }

  Future<void> _setWifiOnly(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('shamtv_wifi_only', value);
    if (mounted) setState(() => wifiOnly = value);
  }

  Future<void> _setLanguage(String? value) async {
    if (value == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('shamtv_language', value);
    appLocaleNotifier.value = Locale(value);
    if (mounted) setState(() => language = value);
    appSettingsRefreshNotifier.value++;
  }

  Future<void> _clearStorage() async {
    setState(() => busy = true);
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      final temp = await getTemporaryDirectory();
      if (await temp.exists()) {
        for (final entity in temp.listSync()) {
          try { await entity.delete(recursive: true); } catch (_) {}
        }
      }
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم مسح الملفات المؤقتة وذاكرة الصور')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر مسح التخزين: $e')));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _clearHistory() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: panel,
        title: Text('مسح سجل المشاهدة بالكامل؟', style: TextStyle(color: gold)),
        content: Text('سيتم حذف سجل المشاهدة من هذا الجهاز والحساب السحابي.', style: TextStyle(color: settingsSecondaryText)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('مسح السجل', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (confirm != true) return;
    await ShamTVLocalStore.clearHistory();
    try {
      await ShamTVCloudService.clearCollection(profileId: ShamTVLocalStore.activeProfileId, collection: 'history');
    } catch (_) {}
    localProfileRefreshNotifier.value++;
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم مسح سجل المشاهدة بالكامل')));
  }

  Future<void> _refreshChannels() async {
    setState(() => busy = true);
    try {
      await SupabaseService.getChannels();
      channelRefreshNotifier.value++;
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم تحديث قائمة القنوات')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر تحديث القنوات: $e')));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  int _compareVersions(String current, String latest) {
    List<int> parts(String value) => value.split('+').first
        .split('.').map((part) => int.tryParse(part.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0).toList();
    final a = parts(current), b = parts(latest);
    final length = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < length; i++) {
      final av = i < a.length ? a[i] : 0;
      final bv = i < b.length ? b[i] : 0;
      if (av != bv) return av.compareTo(bv);
    }
    return 0;
  }

  Future<void> _downloadAndInstallUpdate(String apkUrl) async {
    if (!mounted) return;
    setState(() => busy = true);
    HttpClient? client;
    final receivedBytes = ValueNotifier<int>(0);
    final totalBytes = ValueNotifier<int>(-1);
    var progressDialogOpen = false;
    try {
      final uri = Uri.tryParse(apkUrl);
      if (uri == null || !['https', 'http'].contains(uri.scheme)) {
        throw Exception('رابط ملف التحديث غير صالح');
      }
      final dialogFuture = showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => PopScope(
          canPop: false,
          child: AlertDialog(
            backgroundColor: panel,
            title: Text('جارٍ تنزيل تحديث ShamTV', style: TextStyle(color: gold)),
            content: ValueListenableBuilder<int>(
              valueListenable: receivedBytes,
              builder: (context, received, _) => ValueListenableBuilder<int>(
                valueListenable: totalBytes,
                builder: (context, total, _) {
                  final known = total > 0;
                  final fraction = known ? (received / total).clamp(0.0, 1.0) : null;
                  final receivedMb = (received / (1024 * 1024)).toStringAsFixed(1);
                  final totalMb = known ? ' / ${(total / (1024 * 1024)).toStringAsFixed(1)} MB' : '';
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      LinearProgressIndicator(value: fraction, color: gold, backgroundColor: Colors.white24),
                      const SizedBox(height: 12),
                      Text(
                        known ? '${(fraction! * 100).round()}%  •  $receivedMb$totalMb' : 'تم تنزيل $receivedMb MB',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: settingsText),
                      ),
                      const SizedBox(height: 6),
                      Text('يرجى إبقاء التطبيق مفتوحاً حتى اكتمال التنزيل.', textAlign: TextAlign.center,
                        style: TextStyle(color: settingsSecondaryText, fontSize: 12)),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
      progressDialogOpen = true;
      client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
      final request = await client.getUrl(uri);
      request.followRedirects = true;
      request.headers.set('apikey', SupabaseService.publishableKey);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${SupabaseService.publishableKey}');
      request.headers.set(HttpHeaders.userAgentHeader, 'ShamTV-Android-App');
      final response = await request.close();
      if (response.statusCode != 200) throw Exception('فشل تنزيل التحديث (${response.statusCode})');
      totalBytes.value = response.contentLength;
      final directory = await getTemporaryDirectory();
      final apkFile = File('${directory.path}/shamtv-update.apk');
      if (await apkFile.exists()) await apkFile.delete();
      final sink = apkFile.openWrite();
      try {
        await for (final chunk in response) {
          sink.add(chunk);
          receivedBytes.value += chunk.length;
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      final fileLength = await apkFile.length();
      final header = await apkFile.openRead(0, 2).fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
      if (fileLength < 1024 || header.length < 2 || header[0] != 0x50 || header[1] != 0x4B) {
        await apkFile.delete();
        throw Exception('الملف الذي تم تنزيله ليس ملف APK صالحاً');
      }
      if (progressDialogOpen && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        progressDialogOpen = false;
      }
      await dialogFuture;
      await OpenFilex.open(
        apkFile.path,
        type: 'application/vnd.android.package-archive',
      );
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('اكتمل تنزيل التحديث. أكمل التثبيت من نافذة أندرويد.')),
      );
    } catch (e) {
      if (progressDialogOpen && mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        progressDialogOpen = false;
      }
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر تنزيل التحديث أو تثبيته: $e')),
      );
    } finally {
      client?.close(force: true);
      receivedBytes.dispose();
      totalBytes.dispose();
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _checkForUpdate() async {
    if (busy || !AuthService.isInitialized) return;
    if (!mounted) return;
    setState(() => busy = true);
    try {
      final row = await AuthService.client.from('app_settings')
          .select('setting_value').eq('setting_key', 'app_update_plus').maybeSingle();
      final value = row?['setting_value'];
      final releaseTag = value is Map ? value['release_tag']?.toString().trim() ?? '' : '';
      if (value is! Map || value['published'] != true || releaseTag.isEmpty) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لا يوجد تحديث منشور حالياً.')),
        );
        return;
      }

      final releaseResponse = await AuthService.client.functions.invoke(
        'github-release-proxy',
        body: {'action': 'published', 'app': 'plus'},
      );
      if (releaseResponse.status < 200 || releaseResponse.status >= 300 ||
          releaseResponse.data is! Map) {
        final data = releaseResponse.data;
        throw Exception(data is Map
            ? (data['error']?.toString() ?? 'تعذر جلب الإصدار المنشور')
            : 'تعذر جلب الإصدار المنشور (${releaseResponse.status})');
      }
      final release = Map<String, dynamic>.from(releaseResponse.data as Map);
      if (release['published'] != true || release['tag_name']?.toString() != releaseTag) {
        throw Exception('الإصدار المنشور لا يطابق إعدادات هذا التطبيق');
      }
      final apkUrl = release['download_url']?.toString() ?? '';
      final latest = release['version']?.toString() ?? '';
      final latestBuild = int.tryParse(release['buildNumber']?.toString() ?? '') ?? 0;
      if (apkUrl.isEmpty) throw Exception('رابط تنزيل APK غير متوفر');

      if (latestBuild < 1) throw Exception('صيغة رقم الإصدار على GitHub غير صحيحة');
      final packageInfo = await PackageInfo.fromPlatform();
      final currentBuild = int.tryParse(packageInfo.buildNumber) ?? 0;
      final isNewer = latestBuild > currentBuild &&
          _compareVersions(packageInfo.version, latest) <= 0;
      if (!isNewer) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('أنت تستخدم أحدث إصدار (${packageInfo.version} / ${packageInfo.buildNumber}).')),
        );
        return;
      }
      if (!mounted) return;
      final forceUpdate = value['force_update'] == true;
      var installAfterDialog = false;
      await showDialog<void>(
        context: context,
        barrierDismissible: !forceUpdate,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: panel,
          title: Text('يتوفر تحديث جديد', style: TextStyle(color: gold)),
          content: SingleChildScrollView(child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('الإصدار الحالي: ${packageInfo.version}', style: TextStyle(color: settingsSecondaryText)),
              Text('الإصدار الجديد: $latest', style: TextStyle(color: settingsText, fontWeight: FontWeight.bold)),
              if ((value['release_notes']?.toString() ?? '').trim().isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('ما الجديد؟', style: TextStyle(color: gold, fontWeight: FontWeight.bold)),
                const SizedBox(height: 5),
                Text(value['release_notes'].toString(), style: TextStyle(color: settingsSecondaryText)),
              ],
            ],
          )),
          actions: [
            if (!forceUpdate) TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('لاحقاً')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: settingsButton, foregroundColor: settingsText),
              onPressed: () {
                installAfterDialog = true;
                Navigator.pop(dialogContext);
              },
              child: Text(forceUpdate ? 'تحديث إلزامي - تنزيل وتثبيت' : 'تنزيل وتثبيت'),
            ),
          ],
        ),
      );
      if (installAfterDialog) await _downloadAndInstallUpdate(apkUrl);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر التحقق من التحديث: $e')),
      );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget _sidebarSlider({
    required String title,
    required double value,
    required double min,
    required double max,
    required String unit,
    required ValueChanged<double> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(child: Text(title, style: TextStyle(color: settingsSecondaryText, fontSize: 12))),
            Text('${value.round()}$unit', style: TextStyle(color: gold, fontWeight: FontWeight.bold)),
          ]),
          Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            divisions: (max - min).round(),
            activeColor: gold,
            inactiveColor: Colors.white24,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  Widget _tile(IconData icon, String title, String subtitle, VoidCallback onTap) => Card(
    color: panel,
    child: ListTile(
      leading: Icon(icon, color: gold),
      title: Text(title, style: TextStyle(color: settingsText, fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle, style: TextStyle(color: settingsSecondaryText, fontSize: 12)),
      trailing: Icon(Icons.chevron_left, color: gold),
      onTap: busy ? null : onTap,
    ),
  );

  @override
  Widget build(BuildContext context) {
    if (loading) return Scaffold(backgroundColor: bg, body: Center(child: CircularProgressIndicator(color: gold)));
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(
          backgroundColor: bg,
          foregroundColor: gold,
          title: Text(appText('إعدادات التطبيق', 'App Settings', 'Uygulama Ayarları'), style: TextStyle(color: settingsText)),
        ),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          if (AuthService.isAdmin)
            _tile(
              Icons.admin_panel_settings_outlined,
              appText('إعدادات إدارة شام تي في', 'SHAM TV Administration', 'SHAM TV Yönetim Ayarları'),
              appText('إدارة المحتوى والباقات والاستيراد والمستخدمين وإعدادات الإدارة', 'Manage content, packages, imports, users and administration settings', 'İçerik, paketler, içe aktarma, kullanıcılar ve yönetim ayarları'),
              () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AdminPage())),
            ),
          _tile(
            Icons.account_circle_outlined,
            appText('الحساب وتسجيل الدخول', 'Account & Sign in', 'Hesap ve Giriş'),
            AuthService.isLoggedIn
                ? appText('إدارة الحساب وصلاحيات المدير', 'Manage account and admin access', 'Hesabı ve yönetici erişimini yönet')
                : appText('التسجيل اختياري؛ يمكنك المشاهدة كضيف', 'Sign-in is optional; watch as a guest', 'Giriş isteğe bağlıdır; misafir olarak izleyin'),
            () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AccountPage())),
          ),
          Card(
            color: panel,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(children: [
                Icon(Icons.language, color: gold),
                const SizedBox(width: 12),
                Expanded(child: Text(appText('لغة التطبيق', 'App Language', 'Uygulama Dili'), style: TextStyle(color: settingsText, fontWeight: FontWeight.w600))),
                DropdownButton<String>(
                  value: language, dropdownColor: panel, underline: const SizedBox.shrink(),
                  style: TextStyle(color: settingsText),
                  items: const [
                    DropdownMenuItem(value: 'ar', child: Text('العربية')),
                    DropdownMenuItem(value: 'en', child: Text('English')),
                    DropdownMenuItem(value: 'tr', child: Text('Türkçe')),
                  ],
                  onChanged: _setLanguage,
                ),
              ]),
            ),
          ),
          Card(
            color: panel,
            child: SwitchListTile(
              value: swipeSidebarEnabled,
              activeColor: gold,
              secondary: Icon(Icons.swipe, color: gold),
              title: Text(appText('فتح وإغلاق قائمة الباقات بالسحب', 'Swipe to open/close package menu', 'Paket menüsünü kaydırarak aç/kapat'), style: TextStyle(color: settingsText)),
              subtitle: Text(appText('اسحب يميناً أو يساراً لإظهار القائمة الجانبية أو إخفائها في الأفلام والمسلسلات والبث المباشر', 'Swipe horizontally to show or hide the package sidebar in Movies, Series and Live TV', 'Film, Dizi ve Canlı TV sayfalarında paket kenar çubuğunu yatay kaydırarak açıp kapatın'), style: TextStyle(color: settingsSecondaryText, fontSize: 12)),
              onChanged: _setSwipeSidebar,
            ),
          ),
          Card(
            color: panel,
            child: SwitchListTile(
              value: wifiOnly, activeColor: gold, secondary: Icon(Icons.wifi, color: gold),
              title: Text(appText('التشغيل عبر Wi-Fi فقط', 'Wi-Fi Only Playback', 'Yalnızca Wi-Fi ile oynat'), style: TextStyle(color: settingsText)),
              subtitle: Text(appText('منع تشغيل الفيديو باستخدام بيانات الهاتف', 'Prevent video playback over mobile data', 'Mobil veriyle video oynatımını engelle'), style: TextStyle(color: settingsSecondaryText, fontSize: 12)),
              onChanged: _setWifiOnly,
            ),
          ),
          _tile(Icons.cleaning_services_outlined, appText('مسح التخزين المؤقت', 'Clear Cache', 'Önbelleği Temizle'), appText('مسح الملفات المؤقتة وذاكرة الصور فقط', 'Clear temporary files and image cache only', 'Yalnızca geçici dosyaları ve görsel önbelleğini temizle'), _clearStorage),
          _tile(Icons.history, appText('مسح السجل بالكامل', 'Clear Watch History', 'İzleme Geçmişini Temizle'), appText('حذف سجل المشاهدة من الجهاز والحساب', 'Delete watch history from this device and account', 'İzleme geçmişini cihazdan ve hesaptan sil'), _clearHistory),
          _tile(Icons.refresh, appText('تحديث قائمة القنوات', 'Refresh Channel List', 'Kanal Listesini Yenile'), appText('جلب أحدث القنوات المنشورة', 'Fetch the latest published channels', 'En yeni yayınlanan kanalları getir'), _refreshChannels),
          _tile(Icons.system_update_alt, appText('البحث عن تحديث للتطبيق', 'Check for App Updates', 'Uygulama Güncellemelerini Kontrol Et'), appText('التحقق من وجود إصدار جديد', 'Check whether a new version is available', 'Yeni sürüm olup olmadığını kontrol et'), _checkForUpdate),
          if (busy) Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator(color: gold))),
        ]),
      ),
    );
  }
}


class PrivacyPage extends StatelessWidget {
  const PrivacyPage({super.key});
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      backgroundColor: bg,
      appBar: AppBar(backgroundColor: bg, title: Text(appText('حقوق التطبيق والخصوصية', 'Copyright & Privacy', 'Telif Hakkı ve Gizlilik'))),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        Text('SHAM TV', style: TextStyle(color: gold, fontSize: 25, fontWeight: FontWeight.bold)),
        SizedBox(height: 14),
        Text(appText('حقوق النشر', 'Copyright', 'Telif Hakkı'), style: TextStyle(color: gold, fontSize: 18, fontWeight: FontWeight.bold)),
        SizedBox(height: 8),
        Text(appText('حقوق تصميم تطبيق ShamTV واسمه وواجهته محفوظة لأصحاب التطبيق. المحتوى وروابط البث تخضع لحقوق أصحابها ومصادرها.', 'The SHAM TV name, design and interface are protected by their owners. Displayed content and streaming links remain subject to their respective rights holders.', 'ShamTV adı, tasarımı ve arayüzü sahiplerine aittir. Gösterilen içerikler ve yayın bağlantıları ilgili hak sahiplerinin koşullarına tabidir.'), style: TextStyle(color: Colors.white70, height: 1.7)),
        SizedBox(height: 20),
        Text(appText('الخصوصية', 'Privacy', 'Gizlilik'), style: TextStyle(color: gold, fontSize: 18, fontWeight: FontWeight.bold)),
        SizedBox(height: 8),
        Text(appText('يستخدم التطبيق بيانات أساسية لتشغيل الحسابات وحفظ المفضلة وسجل المشاهدة وتحسين الخدمة.', 'The app uses basic data to operate accounts, save favorites and watch history, and improve the service.', 'Uygulama; hesapları çalıştırmak, favorileri ve izleme geçmişini kaydetmek ve hizmeti geliştirmek için temel verileri kullanır.'), style: TextStyle(color: Colors.white70, height: 1.7)),
      ]),
    ),
  );
}

class ShamTVNotificationsPage extends StatefulWidget {
  const ShamTVNotificationsPage({super.key});
  @override
  State<ShamTVNotificationsPage> createState() => _ShamTVNotificationsPageState();
}
class _ShamTVNotificationsPageState extends State<ShamTVNotificationsPage> {
  late Future<List<Map<String, dynamic>>> notifications;
  @override
  void initState() { super.initState(); notifications = ShamTVCloudService.getNotifications(); }
  void reload() { setState(() => notifications = ShamTVCloudService.getNotifications()); }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      backgroundColor: bg,
      appBar: AppBar(backgroundColor: bg, title: Text(appText('إشعارات ShamTV', 'ShamTV Notifications', 'ShamTV Bildirimleri')),
        actions: [IconButton(onPressed: reload, icon: Icon(Icons.refresh, color: gold))]),
      body: FutureBuilder<List<Map<String, dynamic>>>(
        future: notifications,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) return Center(child: CircularProgressIndicator(color: gold));
          if (snapshot.hasError) return Center(child: Text(appText('تعذر تحميل الإشعارات. سجّل الدخول وحاول مجدداً.', 'Could not load notifications. Sign in and try again.', 'Bildirimler yüklenemedi. Giriş yapıp tekrar deneyin.'), style: TextStyle(color: Colors.white70)));
          final items = snapshot.data ?? [];
          if (items.isEmpty) return Center(child: Text(appText('لا توجد إشعارات جديدة حالياً', 'No new notifications', 'Yeni bildirim yok'), style: TextStyle(color: Colors.white70)));
          return ListView.builder(
            padding: const EdgeInsets.all(12), itemCount: items.length,
            itemBuilder: (context, index) {
              final item = items[index];
              final read = item['is_read'] == true;
              return Card(color: panel, child: ListTile(
                leading: Icon(item['content_type'] == 'episode' ? Icons.video_library : Icons.notifications_active, color: gold),
                title: Text(valueOf(item['title'], appText('محتوى جديد', 'New Content', 'Yeni İçerik')), style: TextStyle(color: Colors.white, fontWeight: read ? FontWeight.normal : FontWeight.bold)),
                subtitle: Text(valueOf(item['body']), style: TextStyle(color: Colors.white70)),
                trailing: PopupMenuButton<String>(
                  icon: Icon(Icons.more_vert, color: Colors.white70),
                  onSelected: (value) async {
                    if (value == 'read') await ShamTVCloudService.markNotificationRead(item['id'].toString());
                    if (value == 'delete') await ShamTVCloudService.deleteNotification(item['id'].toString());
                    if (mounted) reload();
                  },
                  itemBuilder: (_) => [
                    if (!read) PopupMenuItem(value: 'read', child: Text(appText('تحديد كمقروء', 'Mark as Read', 'Okundu Olarak İşaretle'))),
                    PopupMenuItem(value: 'delete', child: Text(appText('حذف', 'Delete', 'Sil'))),
                  ],
                ),
                onTap: () async {
                  if (!read) await ShamTVCloudService.markNotificationRead(item['id'].toString());
                  if (mounted) reload();
                },
              ));
            },
          );
        },
      ),
    ),
  );
}

class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key});
  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}
class _FavoritesPageState extends State<FavoritesPage> {
  late Future<List<Map<String, dynamic>>> favorites;
  @override
  void initState() { super.initState(); favorites = ShamTVLocalStore.getFavorites(); localProfileRefreshNotifier.addListener(reload); }
  void reload() { if (mounted) setState(() => favorites = ShamTVLocalStore.getFavorites()); }
  @override
  void dispose() { localProfileRefreshNotifier.removeListener(reload); super.dispose(); }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      backgroundColor: bg, appBar: AppBar(backgroundColor: bg, title: Text(appText('المفضلة', 'Favorites', 'Favoriler'))),
      body: FutureBuilder<List<Map<String, dynamic>>>(future: favorites, builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) return Center(child: CircularProgressIndicator(color: gold));
        final items = snapshot.data ?? [];
        if (items.isEmpty) return Center(child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(Icons.favorite_border, color: gold, size: 64), const SizedBox(height: 12),
          Text(appText('قائمتك فارغة حالياً', 'Your list is empty', 'Listeniz şu anda boş'), style: TextStyle(color: Colors.white70)),
          const SizedBox(height: 5), Text(appText('أضف الأفلام والمسلسلات من صفحة التفاصيل', 'Add movies and series from their details pages', 'Film ve dizileri detay sayfalarından ekleyin'), style: TextStyle(color: Colors.white70)),
        ]));
        return ListView.builder(padding: const EdgeInsets.all(12), itemCount: items.length, itemBuilder: (context, index) {
          final record = items[index];
          final item = Map<String, dynamic>.from(record['item'] is Map ? record['item'] as Map : <String, dynamic>{});
          final poster = valueOf(record['poster_url']);
          return Card(color: panel, child: ListTile(
            leading: SizedBox(width: 48, height: 64, child: poster.isEmpty ? Icon(Icons.movie, color: gold) :
              ClipRRect(borderRadius: BorderRadius.circular(6), child: Image.network(poster, fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Icon(Icons.movie, color: gold)))),
            title: Text(valueOf(record['title'], appText('محتوى', 'Content', 'İçerik')), style: TextStyle(color: Colors.white)),
            subtitle: Text(record['isSeries'] == true ? appText('مسلسل', 'Series', 'Dizi') : record['isChannel'] == true ? appText('قناة', 'Channel', 'Kanal') : appText('فيلم', 'Movie', 'Film'),
              style: TextStyle(color: gold)),
            trailing: IconButton(icon: Icon(Icons.favorite, color: gold), tooltip: 'إزالة من المفضلة',
              onPressed: () async => ShamTVLocalStore.removeFavorite(record['contentType'].toString(), record['contentId'].toString())),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DetailsPage(
              item: item, isSeries: record['isSeries'] == true, isChannel: record['isChannel'] == true))),
          ));
        });
      }),
    ),
  );
}

class WatchHistoryPage extends StatefulWidget {
  const WatchHistoryPage({super.key});
  @override
  State<WatchHistoryPage> createState() => _WatchHistoryPageState();
}
class _WatchHistoryPageState extends State<WatchHistoryPage> {
  late Future<List<Map<String, dynamic>>> history;
  @override
  void initState() { super.initState(); history = ShamTVLocalStore.getHistory(); localProfileRefreshNotifier.addListener(reload); }
  void reload() { if (mounted) setState(() => history = ShamTVLocalStore.getHistory()); }
  @override
  void dispose() { localProfileRefreshNotifier.removeListener(reload); super.dispose(); }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      backgroundColor: bg,
      appBar: AppBar(backgroundColor: bg, title: Text(appText('سجل المشاهدة', 'Watch History', 'İzleme Geçmişi')),
        actions: [IconButton(tooltip: 'مسح السجل', icon: Icon(Icons.delete_sweep_outlined, color: gold),
          onPressed: () async => ShamTVLocalStore.clearHistory())]),
      body: FutureBuilder<List<Map<String, dynamic>>>(future: history, builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) return Center(child: CircularProgressIndicator(color: gold));
        final items = snapshot.data ?? [];
        if (items.isEmpty) return Center(child: Text(appText('لا يوجد سجل مشاهدة بعد', 'No watch history yet', 'Henüz izleme geçmişi yok'), style: TextStyle(color: Colors.white70)));
        return ListView.builder(padding: const EdgeInsets.all(12), itemCount: items.length, itemBuilder: (context, index) {
          final record = items[index]; final poster = valueOf(record['poster_url']);
          return Card(color: panel, child: ListTile(
            leading: SizedBox(width: 48, height: 64, child: poster.isEmpty ? Icon(Icons.play_circle, color: gold) :
              ClipRRect(borderRadius: BorderRadius.circular(6), child: Image.network(poster, fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Icon(Icons.play_circle, color: gold)))),
            title: Text(valueOf(record['title'], appText('محتوى', 'Content', 'İçerik')), style: TextStyle(color: Colors.white)),
            subtitle: Text('${appText('آخر مشاهدة:', 'Last watched:', 'Son izleme:')} ${formatWatchPosition(record['position'])}', style: TextStyle(color: Colors.white70)),
            trailing: IconButton(icon: Icon(Icons.close, color: Colors.white70),
              onPressed: () async => ShamTVLocalStore.removeHistory(record['contentType'].toString(), record['contentId'].toString())),
            onTap: () => openWatchRecord(context, record),
          ));
        });
      }),
    ),
  );
}

class DetailsPage extends StatefulWidget {
  final Map<String, dynamic> item;
  final bool isSeries;
  final bool isChannel;

  const DetailsPage({
    super.key,
    required this.item,
    this.isSeries = false,
    this.isChannel = false,
  });

  @override
  State<DetailsPage> createState() => _DetailsPageState();
}

class _DetailsPageState extends State<DetailsPage> {
  bool isFavorite = false;
  bool seasonsLoading = false;
  double myRating = 0;
  String myReaction = 'none';
  Map<String, dynamic> ratingSummary = {'average': 0.0, 'count': 0, 'likes': 0, 'dislikes': 0};
  List<Map<String, dynamic>> seasons = [];
  String? seasonsError;
  String? selectedSeasonId;
  final Map<String, List<Map<String, dynamic>>> _episodesBySeason = {};
  final Set<String> _loadingEpisodeSeasons = {};
  final Map<String, String> _episodeSeasonErrors = {};

  @override
  void initState() {
    super.initState();
    _loadFavoriteState();
    if (widget.isSeries) _loadSeasons();
  }

  Future<void> _loadFavoriteState() async {
    final type = widget.isChannel ? 'channel' : widget.isSeries ? 'series' : 'movie';
    final id = widget.item['id']?.toString() ?? '';
    final saved = id.isNotEmpty && await ShamTVLocalStore.isFavorite(type, id);
    if (mounted) setState(() => isFavorite = saved);
  }

  Future<void> _toggleFavorite() async {
    final type = widget.isChannel ? 'channel' : widget.isSeries ? 'series' : 'movie';
    final id = widget.item['id']?.toString() ?? '';
    if (id.isEmpty) return;
    final saved = await ShamTVLocalStore.toggleFavorite({
      'contentType': type, 'contentId': id,
      'title': valueOf(widget.item['title'] ?? widget.item['name'], appText('محتوى', 'Content', 'İçerik')),
      'poster_url': valueOf(widget.item['poster_url'] ?? widget.item['logo_url']),
      'item': Map<String, dynamic>.from(widget.item),
      'isSeries': widget.isSeries, 'isChannel': widget.isChannel,
    });
    if (mounted) {
      setState(() => isFavorite = saved);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(saved ? appText('تمت الإضافة إلى المفضلة', 'Added to favorites', 'Favorilere eklendi') : appText('تمت الإزالة من المفضلة', 'Removed from favorites', 'Favorilerden kaldırıldı'))));
    }
  }

  Future<void> _loadEngagement() async {
    final type = widget.isChannel ? 'channel' : widget.isSeries ? 'series' : 'movie';
    final id = widget.item['id']?.toString() ?? '';
    if (id.isEmpty) return;
    try {
      final summary = await ShamTVCloudService.getRatingSummary(contentType: type, contentId: id);
      final mine = await ShamTVCloudService.getMyRating(contentType: type, contentId: id);
      if (!mounted) return;
      setState(() {
        ratingSummary = summary;
        myRating = (mine?['rating'] as num?)?.toDouble() ?? 0;
        myReaction = mine?['reaction']?.toString() ?? 'none';
      });
    } catch (_) {}
  }

  Future<void> _saveEngagement({double? rating, String? reaction}) async {
    if (!AuthService.isLoggedIn) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('سجّل الدخول أولاً لتقييم المحتوى')));
      return;
    }
    final type = widget.isChannel ? 'channel' : widget.isSeries ? 'series' : 'movie';
    final id = widget.item['id']?.toString() ?? '';
    try {
      await ShamTVCloudService.saveRating(
        contentType: type,
        contentId: id,
        rating: (rating ?? (myRating == 0 ? 5 : myRating)).round(),
        reaction: reaction ?? myReaction,
      );
      await _loadEngagement();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ تقييمك')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
    }
  }

  Widget _engagementPanel() {
    final average = (ratingSummary['average'] as num?)?.toDouble() ?? 0;
    final count = ratingSummary['count'] ?? 0;
    return Card(
      color: panel,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(appText('تقييمك للمحتوى', 'Your Rating', 'Puanınız'), style: TextStyle(color: gold, fontSize: 17, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Row(children: [
            for (int i = 1; i <= 5; i++)
              IconButton(
                visualDensity: VisualDensity.compact,
                onPressed: () => _saveEngagement(rating: i.toDouble()),
                icon: Icon(i <= myRating ? Icons.star : Icons.star_border, color: gold),
              ),
            const Spacer(),
            Text(average == 0 ? appText('لا يوجد تقييم', 'No rating yet', 'Henüz puan yok') : average.toStringAsFixed(1), style: TextStyle(color: Colors.white)),
            Icon(Icons.star, color: gold, size: 17),
            Text(' ($count)', style: TextStyle(color: Colors.white70, fontSize: 12)),
          ]),
          Row(children: [
            TextButton.icon(onPressed: () => _saveEngagement(reaction: 'like'),
              icon: Icon(Icons.thumb_up, color: myReaction == 'like' ? gold : Colors.white70), label: Text(appText('إعجاب', 'Like', 'Beğen'))),
            TextButton.icon(onPressed: () => _saveEngagement(reaction: 'dislike'),
              icon: Icon(Icons.thumb_down, color: myReaction == 'dislike' ? gold : Colors.white70), label: Text(appText('لا يعجبني', 'Dislike', 'Beğenmedim'))),
          ]),
        ]),
      ),
    );
  }

  Future<void> _loadSeasons() async {
    setState(() { seasonsLoading = true; seasonsError = null; });
    try {
      final loaded = <Map<String, dynamic>>[];
      if (widget.item['_isSimilarGroup'] == true &&
          widget.item['_similarGroupType']?.toString() == 'series') {
        final members = (widget.item['_similarGroupMembers'] as List? ?? const [])
            .whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList()
          ..sort((a, b) => ((a['_groupOrder'] as num?)?.toInt() ?? 0)
              .compareTo((b['_groupOrder'] as num?)?.toInt() ?? 0));
        // Preserve each source season independently. Grouping by season_number
        // merged every season-1 row and mixed the episodes/servers from distinct records.
        for (final member in members) {
          final seriesId = member['id']?.toString() ?? '';
          if (seriesId.isEmpty) continue;
          final rows = await SupabaseService.getSeasons(seriesId);
          final memberOrder = (member['_groupOrder'] as num?)?.toInt() ?? loaded.length + 1;
          final memberLabel = valueOf(member['_groupLabel'], 'الموسم $memberOrder');
          for (final row in rows) {
            final sourceSeasonId = valueOf(row['id']);
            if (sourceSeasonId.isEmpty) continue;
            final number = int.tryParse(row['season_number']?.toString() ?? '');
            final rowName = valueOf(row['name'], number == null ? 'الموسم' : 'الموسم $number');
            final label = rows.length == 1 ? memberLabel : '$memberLabel • $rowName';
            loaded.add({
              'id': 'merged-$seriesId-$sourceSeasonId',
              'season_number': memberOrder,
              'name': label,
              '_groupOrder': memberOrder,
              '_sourceSeasonRows': [{
                'season': Map<String, dynamic>.from(row),
                'series': member,
              }],
            });
          }
        }
        loaded.sort((a, b) {
          final ao = (a['_groupOrder'] as num?)?.toInt() ?? 999999;
          final bo = (b['_groupOrder'] as num?)?.toInt() ?? 999999;
          if (ao != bo) return ao.compareTo(bo);
          final an = int.tryParse(a['season_number']?.toString() ?? '') ?? 999999;
          final bn = int.tryParse(b['season_number']?.toString() ?? '') ?? 999999;
          if (an != bn) return an.compareTo(bn);
          return valueOf(a['id']).compareTo(valueOf(b['id']));
        });
      } else {
        final id = widget.item['id']?.toString();
        if (id == null || id.isEmpty) return;
        loaded.addAll(await SupabaseService.getSeasons(id));
        loaded.sort((a, b) =>
            (int.tryParse(a['season_number']?.toString() ?? '') ?? 999999)
                .compareTo(int.tryParse(b['season_number']?.toString() ?? '') ?? 999999));
      }
      if (!mounted) return;
      setState(() {
        seasons = loaded;
        selectedSeasonId = loaded.isNotEmpty ? loaded.first['id']?.toString() : null;
      });
      if (loaded.isNotEmpty) await _loadEpisodesForSeason(loaded.first);
    } catch (e) {
      if (!mounted) return;
      setState(() => seasonsError = e.toString());
    } finally {
      if (mounted) setState(() => seasonsLoading = false);
    }
  }


  Future<void> _loadEpisodesForSeason(Map<String, dynamic> season) async {
    final id = season['id']?.toString() ?? '';
    if (id.isEmpty) return;
    setState(() => selectedSeasonId = id);
    if (_episodesBySeason.containsKey(id) || _loadingEpisodeSeasons.contains(id)) return;
    setState(() {
      _loadingEpisodeSeasons.add(id);
      _episodeSeasonErrors.remove(id);
    });
    try {
      final sources = (season['_sourceSeasonRows'] as List? ?? const [])
          .whereType<Map>().map((source) => Map<String, dynamic>.from(source)).toList();
      final rows = <Map<String, dynamic>>[];
      if (sources.isNotEmpty) {
        for (final source in sources) {
          final sourceSeason = Map<String, dynamic>.from(source['season'] as Map);
          final sourceSeries = Map<String, dynamic>.from(source['series'] as Map);
          final sourceId = sourceSeason['id']?.toString() ?? '';
          if (sourceId.isEmpty) continue;
          final episodes = await SupabaseService.getEpisodes(sourceId);
          for (final episode in episodes) {
            rows.add({
              ...episode,
              '_sourceSeries': sourceSeries,
              '_sourceSeasonId': sourceId,
            });
          }
        }
        rows.sort((a, b) {
          final an = int.tryParse(a['episode_number']?.toString() ?? '') ?? 999999;
          final bn = int.tryParse(b['episode_number']?.toString() ?? '') ?? 999999;
          if (an != bn) return an.compareTo(bn);
          return valueOf(a['created_at']).compareTo(valueOf(b['created_at']));
        });
      } else {
        rows.addAll(await SupabaseService.getEpisodes(id));
      }
      if (!mounted) return;
      setState(() => _episodesBySeason[id] = rows);
    } catch (e) {
      if (!mounted) return;
      setState(() => _episodeSeasonErrors[id] = e.toString());
    } finally {
      if (mounted) setState(() => _loadingEpisodeSeasons.remove(id));
    }
  }


  Future<void> _playSeasonEpisode(Map<String, dynamic> episode, List<Map<String, dynamic>> episodes,
      int index, Map<String, dynamic> season) async {
    final source = episode['_sourceSeries'] is Map
        ? Map<String, dynamic>.from(episode['_sourceSeries'] as Map)
        : season['_sourceSeries'] is Map
            ? Map<String, dynamic>.from(season['_sourceSeries'] as Map)
            : widget.item;
    final posterUrl = valueOf(source['poster_url'], valueOf(widget.item['poster_url']));
    final record = Map<String, dynamic>.from(episode);
    if (valueOf(record['poster_url']).isEmpty) record['poster_url'] = posterUrl;
    final episodeTitle = valueOf(record['title'], 'الحلقة ${record['episode_number'] ?? index + 1}');
    await saveWatchRecord(contentType: 'episode', item: record, title: episodeTitle, fallbackPoster: posterUrl);
    await _chooseAndPlay(contentType: 'episode', contentId: episode['id'].toString(), title: episodeTitle,
      legacyUrl: episode['stream_url']?.toString(), episodeQueue: episodes, episodeIndex: index);
  }

  Future<void> _chooseAndPlay({
    required String contentType,
    required String contentId,
    required String title,
    String? legacyUrl,
    List<Map<String, dynamic>> episodeQueue = const [],
    int episodeIndex = -1,
  }) async {
    if (contentType != 'episode') {
      await saveWatchRecord(contentType: contentType, item: widget.item, title: title,
        isSeries: widget.isSeries, isChannel: widget.isChannel);
    }
    // Load the current row, ask the resolver for a different healthy source,
    // then reload. The old row is deleted only after replacement verification.
    List<Map<String, dynamic>> servers = [];
    try {
      servers = await SupabaseService.getPlaybackServers(
        contentType: contentType,
        contentId: contentId,
      );
      if (contentType == 'movie' || contentType == 'episode') {
        // Refresh in the background; the player receives the complete cached
        // server list immediately and performs fresh resolution only on failure.
        unawaited(refreshManagedPlaybackSource(
          contentType: contentType,
          contentId: contentId,
          failedServerId: servers.isNotEmpty ? valueOf(servers.first['id']).trim() : '',
          rotateOnly: true,
        ).then<void>((_) {}));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر تحميل سيرفرات التشغيل: $e')),
      );
      return;
    }
    if (!mounted) return;
    final serverPrefs = await SharedPreferences.getInstance();
    final preferredServer = serverPrefs.getString('shamtv_preferred_server_$contentType-$contentId');
    if (preferredServer != null && preferredServer.isNotEmpty) {
      servers.sort((a, b) {
        final aKey = valueOf(a['id'] ?? a['server_name']);
        final bKey = valueOf(b['id'] ?? b['server_name']);
        return (aKey == preferredServer ? 0 : 1).compareTo(bKey == preferredServer ? 0 : 1);
      });
    }

    // Pass the complete saved server list to the player so the user can
    // choose any source and automatic failover can try every alternative.
    servers = servers.map((server) => Map<String, dynamic>.from(server)).toList();

    if (servers.isEmpty) {
      final fallback = legacyUrl?.trim() ?? '';
      if (fallback.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لا توجد روابط تشغيل لهذا المحتوى')),
        );
        return;
      }
      await _startPlayback(fallback, title,
        progressKey: '$contentType-$contentId',
        contentType: contentType, contentId: contentId,
        episodeQueue: episodeQueue, episodeIndex: episodeIndex);
      return;
    }

    const selectedPlayer = 'internal';
    if (selectedPlayer == 'internal') {
      await _startPlayback(
        servers.first['stream_url'].toString(),
        title,
        servers: servers,
        progressKey: '$contentType-$contentId',
        contentType: contentType, contentId: contentId,
        episodeQueue: episodeQueue, episodeIndex: episodeIndex,
      );
      return;
    }

    if (servers.length == 1) {
      await _startPlayback(servers.first['stream_url'].toString(), title,
        progressKey: '$contentType-$contentId',
        contentType: contentType, contentId: contentId,
        episodeQueue: episodeQueue, episodeIndex: episodeIndex);
      return;
    }

    final selected = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sheetContext) {
        final size = MediaQuery.sizeOf(sheetContext);
        return Directionality(
          textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
          child: SafeArea(
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 220, maxHeight: size.height * 0.30),
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xF2171717),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.all(12),
                    children: [
                      Text(appText('اختر سيرفر التشغيل', 'Choose a Server', 'Sunucu Seçin'), textAlign: TextAlign.center,
                        style: TextStyle(color: gold, fontSize: 14, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 6),
                      ...servers.map((server) => ListTile(
                        dense: true,
                        visualDensity: const VisualDensity(vertical: -2),
                        contentPadding: EdgeInsets.zero,
                        title: Text('${valueOf(server['server_name'], 'سيرفر')}${valueOf(server['id'] ?? server['server_name']) == preferredServer ? ' • المفضل' : ''}',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white, fontSize: 12)),
                        onTap: () => Navigator.pop(sheetContext, server),
                      )),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    if (selected == null || !mounted) return;
    final selectedIndex = servers.indexOf(selected);
    await _startPlayback(
      selected['stream_url'].toString(),
      title,
      servers: servers,
      initialServerIndex: selectedIndex < 0 ? 0 : selectedIndex,
      progressKey: '$contentType-$contentId',
      contentType: contentType, contentId: contentId,
      episodeQueue: episodeQueue, episodeIndex: episodeIndex,
    );
  }

  Map<String, String> _playbackProbeHeaders(
    List<Map<String, dynamic>> servers, [int serverIndex = 0]) {
    if (servers.isEmpty || serverIndex < 0 || serverIndex >= servers.length) {
      return const <String, String>{};
    }
    final server = servers[serverIndex];
    final result = <String, String>{};
    final rawHeaders = server['request_headers'];
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        final key = entry.key.toString().trim();
        final value = entry.value?.toString() ?? '';
        if (key.isNotEmpty && value.isNotEmpty) result[key] = value;
      }
    }
    for (final field in ['user_agent', 'referer', 'origin', 'cookie']) {
      final value = valueOf(server[field]).trim();
      if (value.isEmpty) continue;
      final name = field == 'user_agent' ? 'User-Agent' :
          field[0].toUpperCase() + field.substring(1);
      result[name] = value;
    }
    return result;
  }

  bool _isDirectMediaUrl(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !uri.hasScheme) return false;

    const scheme = <String>{
      'rtsp', 'rtmp', 'udp', 'rtp', 'tcp',
    };
    if (scheme.contains(uri.scheme.toLowerCase())) return true;

    const mediaExtensions = <String>{
      '.mp4', '.m4v', '.mkv', '.mov', '.webm', '.avi', '.wmv', '.flv',
      '.mpg', '.mpeg', '.mpe', '.m1v', '.m2v', '.3gp', '.3g2', '.ts',
      '.m2ts', '.mts', '.vob', '.ogv', '.asf', '.rm', '.rmvb', '.f4v',
      '.divx', '.mxf', '.nut', '.y4m', '.mp4v', '.m3u', '.m3u8', '.mpd',
      '.m4s', '.mp3', '.aac', '.m4a', '.ogg', '.oga', '.opus', '.wav',
      '.flac', '.ac3', '.eac3',
    };
    final path = uri.path.toLowerCase();
    return mediaExtensions.any((extension) => path.endsWith(extension));
  }

  Future<void> _startPlayback(
    String url,
    String title, {
    List<Map<String, dynamic>> servers = const [],
    int initialServerIndex = 0,
    String progressKey = '',
    String contentType = '',
    String contentId = '',
    List<Map<String, dynamic>> episodeQueue = const [],
    int episodeIndex = -1,
  }) async {
    url = ShamTVVideoProviders.normalize(url);
    final prefsForNetwork = await SharedPreferences.getInstance();
    if (prefsForNetwork.getBool('shamtv_wifi_only') == true) {
      final connections = await Connectivity().checkConnectivity();
      if (!connections.contains(ConnectivityResult.wifi)) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('التشغيل مسموح عبر Wi-Fi فقط. غيّر إعداد الشبكة للمتابعة.')),
        );
        return;
      }
    }
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasScheme) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(appText('رابط التشغيل غير صالح', 'Invalid playback link', 'Geçersiz oynatma bağlantısı'))),
      );
      return;
    }
    // افحص محتوى الرابط نفسه؛ بعض قنوات HLS تعيد #EXTM3U من مسار HTML/PHP
    // أو endpoint بلا امتداد m3u8، وتستخدم أسماء مقاطع غير تقليدية مثل .js.
    final isMovieOrEpisode = contentType == 'movie' || contentType == 'episode';
    final detectedHlsUrl = isMovieOrEpisode || _isDirectMediaUrl(url)
        ? null
        : await StreamSourceDetector.probeHlsPlaylistUrl(
            url, headers: _playbackProbeHeaders(servers, initialServerIndex));
    if (detectedHlsUrl != null) url = detectedHlsUrl;
    if (!_isDirectMediaUrl(url) && detectedHlsUrl == null && !isMovieOrEpisode) {
      if ((contentType == 'movie' || contentType == 'episode') &&
          (uri.scheme == 'http' || uri.scheme == 'https')) {
        // First resolve public player/embed pages automatically. If extraction
        // fails, the resolver offers the original page for manual inspection.
        final resolved = await Navigator.push<Map<String, dynamic>>(
          context,
          MaterialPageRoute(
            builder: (_) => ShamTVServerResolverPage(url: url, title: title),
          ),
        );
        if (!mounted || resolved == null) return;
        final resolvedUrl = resolved['url']?.toString().trim() ?? '';
        if (resolvedUrl.isEmpty || !_isDirectMediaUrl(resolvedUrl)) return;
        await _startPlayback(
          resolvedUrl,
          title,
          servers: servers,
          initialServerIndex: initialServerIndex,
          progressKey: progressKey,
          contentType: contentType,
          contentId: contentId,
          episodeQueue: episodeQueue,
          episodeIndex: episodeIndex,
        );
      } else if (uri.scheme == 'http' || uri.scheme == 'https') {
        Navigator.push(context, MaterialPageRoute(
          builder: (_) => ShamTVWebPage(url: url, title: title, playerOnly: true),
        ));
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(appText('نوع الرابط غير مدعوم داخل التطبيق', 'This link type is not supported in the app', 'Bu bağlantı türü uygulamada desteklenmiyor'))),
        );
      }
      return;
    }
    const selectedPlayer = 'internal';
    if (!mounted) return;
    if (selectedPlayer == 'internal') {
      Navigator.push(context, MaterialPageRoute(
        builder: (_) => ShamTVPlayerPage(
          url: url,
          title: title,
          servers: servers,
          initialServerIndex: initialServerIndex,
          progressKey: progressKey,
          contentType: contentType,
          contentId: contentId,
          episodeQueue: episodeQueue,
          episodeIndex: episodeIndex,
        ),
      ));
      return;
    }
    final packages = selectedPlayer == 'vlc'
        ? <String>['org.videolan.vlc']
        : <String>['com.mxtech.videoplayer.ad', 'com.mxtech.videoplayer.pro'];
    try {
      var launched = false;
      for (final packageName in packages) {
        final intent = AndroidIntent(
          action: 'action_view',
          data: url,
          type: 'video/*',
          package: packageName,
        );
        if (await intent.canResolveActivity() == true) {
          await intent.launch();
          launched = true;
          break;
        }
      }
      if (!launched && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(selectedPlayer == 'vlc'
              ? 'لم يتم العثور على VLC. تأكد من تثبيته.'
              : 'لم يتم العثور على MX Player. تأكد من تثبيته.'),
          action: SnackBarAction(
            label: appText('داخلي', 'Built-in', 'Dahili'),
            onPressed: () => Navigator.push(context, MaterialPageRoute(
              builder: (_) => ShamTVPlayerPage(
                url: url,
                title: title,
                servers: servers,
                initialServerIndex: initialServerIndex,
                progressKey: progressKey,
                contentType: contentType,
                contentId: contentId,
              ),
            )),
          ),
        ));
      }
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تعذر تشغيل المشغل الخارجي. جرّب المشغل الداخلي.')),
      );
    }
  }

  void _showPlayerMissing(String player) {
    final name = player == 'vlc' ? 'VLC' : 'MX Player';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('تأكد من تثبيت $name على جهازك')),
    );
  }

  Widget _detailsHero(String title, String poster, String backdrop, {required bool isChannel}) {
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;
    final screenSize = MediaQuery.sizeOf(context);
    final posterWidth = isLandscape
        ? (screenSize.width * 0.072).clamp(56.0, 72.0).toDouble()
        : 88.0;
    final posterHeight = posterWidth * 1.38;
    final heroHeight = isLandscape
        ? (screenSize.height * 0.34).clamp(122.0, 152.0).toDouble()
        : 240.0;
    final heroImage = backdrop.isNotEmpty ? backdrop : (isChannel ? poster : '');
    return SizedBox(
      width: double.infinity, height: heroHeight,
      child: Stack(fit: StackFit.expand, children: [
        if (heroImage.isNotEmpty)
          Image.network(heroImage, fit: BoxFit.cover, errorBuilder: (_, __, ___) => ColoredBox(color: panel))
        else ColoredBox(color: panel),
        const DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(
          begin: Alignment.topCenter, end: Alignment.bottomCenter,
          colors: [Color(0x22000000), Color(0x55000000), Color(0xFF090909)],
          stops: [0.0, 0.52, 1.0]))),
        Positioned(
          right: 18, left: 18, bottom: 16,
          child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            if (!isChannel) ClipRRect(
              borderRadius: BorderRadius.circular(9),
              child: SizedBox(width: posterWidth, height: posterHeight,
                child: poster.isEmpty
                  ? Container(color: panel, child: Icon(Icons.movie, color: gold, size: 42))
                  : Image.network(poster, width: posterWidth, height: posterHeight, fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(color: panel, child: Icon(Icons.movie, color: gold, size: 42))))),
            if (!isChannel) const SizedBox(width: 14),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(color: gold, borderRadius: BorderRadius.circular(4)),
                child: Text(isChannel ? appText('مباشر', 'LIVE', 'CANLI') : 'SHAM TV',
                  style: TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.bold))),
              const SizedBox(height: 8),
              Text(title, maxLines: isLandscape ? 2 : 3, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Colors.white, fontSize: isLandscape ? 19 : 23, fontWeight: FontWeight.bold,
                  shadows: [Shadow(color: Colors.black, blurRadius: 12)])),
            ])),
          ]),
        ),
      ]),
    );
  }

  Widget _detailsInformation(Map<String, dynamic> item, {required bool isSeries, required bool isChannel,
    required String description, required String director, required String cast}) {
    final year = valueOf(item['release_year']);
    final category = valueOf(item['category']);
    final rating = valueOf(item['rating']);
    final duration = valueOf(item['duration'] ?? item['runtime']);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Wrap(spacing: 8, runSpacing: 8, children: [
        if (rating.isNotEmpty) _detailTag(Icons.star, rating),
        if (year.isNotEmpty) _detailTag(Icons.calendar_today, year),
        if (duration.isNotEmpty && !isSeries) _detailTag(Icons.schedule, duration),
        _detailTag(isChannel ? Icons.live_tv : isSeries ? Icons.tv : Icons.movie,
          isChannel ? appText('قناة', 'Channel', 'Kanal') : isSeries ? appText('مسلسل', 'Series', 'Dizi') : appText('فيلم', 'Movie', 'Film')),
      ]),
      if (category.isNotEmpty) ...[
        const SizedBox(height: 14),
        Wrap(spacing: 8, runSpacing: 8, children: category.split(RegExp(r'[,،|]')).map((genre) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
          decoration: BoxDecoration(color: const Color(0xFF292929), borderRadius: BorderRadius.circular(20)),
          child: Text(genre.trim(), style: TextStyle(color: Colors.white70, fontSize: 12)),
        )).toList()),
      ],
      const SizedBox(height: 20),
      Text(appText('القصة والوصف', 'About this title', 'Hikâye ve Açıklama'),
        style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
      const SizedBox(height: 9),
      Text(description, style: TextStyle(color: Colors.white70, height: 1.55, fontSize: 12.5)),
      if (director.isNotEmpty) ...[
        const SizedBox(height: 14),
        Text('${appText('المخرج', 'Director', 'Yönetmen')}: $director', style: TextStyle(color: Colors.white70, fontSize: 13)),
      ],
      if (cast.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text('${appText('الممثلون', 'Cast', 'Oyuncular')}: $cast', style: TextStyle(color: Colors.white70, fontSize: 13, height: 1.5)),
      ],
      const SizedBox(height: 18),
    ]);
  }

  Widget _moviePlaySection(Map<String, dynamic> item, String title, {required bool isChannel}) {
    return SizedBox(width: double.infinity, child: FilledButton.icon(
      style: FilledButton.styleFrom(backgroundColor: gold, foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 18),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10))),
      onPressed: () => _chooseAndPlay(contentType: isChannel ? 'channel' : 'movie',
        contentId: item['id'].toString(), title: title, legacyUrl: item['stream_url']?.toString()),
      icon: const Icon(Icons.play_arrow_rounded, size: 25),
      label: Text(isChannel ? appText('تشغيل القناة الآن', 'Watch Live', 'Canlı İzle') : appText('مشاهدة الآن', 'Watch Now', 'Şimdi İzle'),
        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
    ));
  }

  Widget _seriesEpisodesSection() {
    Map<String, dynamic>? selected;
    for (final season in seasons) {
      if (season['id']?.toString() == selectedSeasonId) { selected = season; break; }
    }
    final sid = selectedSeasonId ?? '';
    final episodes = _episodesBySeason[sid] ?? const <Map<String, dynamic>>[];
    final loading = _loadingEpisodeSeasons.contains(sid);
    final error = _episodeSeasonErrors[sid];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(appText('المواسم والحلقات', 'Seasons & Episodes', 'Sezonlar ve Bölümler'),
        style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold)),
      const SizedBox(height: 8),
      if (seasonsLoading)
        SizedBox(height: 260, child: Center(child: CircularProgressIndicator(color: gold)))
      else if (seasonsError != null)
        Text('تعذر تحميل المواسم: $seasonsError', style: const TextStyle(color: Colors.redAccent))
      else if (seasons.isEmpty)
        Text(appText('لا توجد مواسم منشورة حالياً', 'No seasons published yet', 'Henüz sezon yayınlanmadı'),
          style: const TextStyle(color: Colors.white70))
      else
        Container(height: 390, clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.white10)),
          child: Row(children: [
            SizedBox(width: 132, child: Column(children: [
              Padding(padding: const EdgeInsets.all(9), child: Text(appText('المواسم', 'Seasons', 'Sezonlar'),
                style: TextStyle(color: gold, fontWeight: FontWeight.bold))),
              const Divider(height: 1, color: Colors.white12),
              Expanded(child: ListView.separated(padding: const EdgeInsets.all(7), itemCount: seasons.length,
                separatorBuilder: (_, __) => const SizedBox(height: 6),
                itemBuilder: (context, index) {
                  final season = seasons[index]; final id = season['id']?.toString() ?? '';
                  final active = id == selectedSeasonId;
                  final name = valueOf(season['name'], appText('الموسم ${season['season_number']}', 'Season ${season['season_number']}', 'Sezon ${season['season_number']}'));
                  final group = valueOf(season['_groupLabel']);
                  return Material(color: active ? gold.withOpacity(0.18) : Colors.white.withOpacity(0.035),
                    borderRadius: BorderRadius.circular(8), child: InkWell(borderRadius: BorderRadius.circular(8),
                      onTap: () => _loadEpisodesForSeason(season),
                      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 11),
                        child: Text(group.isEmpty ? name : '$group\n$name', textAlign: TextAlign.center, maxLines: 3,
                          overflow: TextOverflow.ellipsis, style: TextStyle(color: active ? gold : Colors.white, fontSize: 11,
                            fontWeight: active ? FontWeight.bold : FontWeight.normal)))));
                })),
            ])),
            const VerticalDivider(width: 1, color: Colors.white12),
            Expanded(child: Column(children: [
              Padding(padding: const EdgeInsets.all(9), child: Text(selected == null ? appText('الحلقات', 'Episodes', 'Bölümler') :
                valueOf(selected['name'], appText('الموسم ${selected['season_number']}', 'Season ${selected['season_number']}', 'Sezon ${selected['season_number']}')),
                maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold))),
              const Divider(height: 1, color: Colors.white12),
              Expanded(child: loading ? Center(child: CircularProgressIndicator(color: gold))
                : error != null ? const Center(child: Text('تعذر تحميل الحلقات', style: TextStyle(color: Colors.redAccent)))
                : episodes.isEmpty ? Center(child: Text(selected == null ? appText('اختر موسماً', 'Select a season', 'Sezon seçin') :
                    appText('لا توجد حلقات منشورة', 'No published episodes', 'Yayınlanmış bölüm yok'), style: const TextStyle(color: Colors.white60)))
                : ListView.separated(padding: const EdgeInsets.all(7), itemCount: episodes.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 5),
                  itemBuilder: (context, index) {
                    final ep = episodes[index]; final number = ep['episode_number']?.toString() ?? '${index + 1}';
                    return Material(color: Colors.white.withOpacity(0.045), borderRadius: BorderRadius.circular(8),
                      child: InkWell(borderRadius: BorderRadius.circular(8),
                        onTap: selected == null ? null : () => _playSeasonEpisode(ep, episodes, index, selected!),
                        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                          child: Row(children: [Icon(Icons.play_circle_outline, color: gold, size: 20), const SizedBox(width: 6),
                            Expanded(child: Text(valueOf(ep['title'], 'الحلقة $number'), maxLines: 2, overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white, fontSize: 11)))]))));
                  })),
            ])),
          ])),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final isSeries = widget.isSeries;
    final isChannel = widget.isChannel;
    final title = valueOf(item['title'] ?? item['name'], appText('بدون عنوان', 'Untitled', 'Başlıksız'));
    final poster = valueOf(item['poster_url'] ?? item['logo_url']);
    final backdrop = valueOf(item['backdrop_url']);
    final director = valueOf(item['director']);
    final cast = valueOf(item['cast']);
    final description = valueOf(item['description'], appText('لا يوجد وصف لهذا المحتوى حالياً.', 'No description is available for this title yet.', 'Bu içerik için henüz açıklama yok.'));
    Widget information = _detailsInformation(item, isSeries: isSeries, isChannel: isChannel,
      description: description, director: director, cast: cast);

    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(backgroundColor: bg, title: Text(title), actions: [
          IconButton(
            tooltip: appText('الرئيسية', 'Home', 'Ana Sayfa'),
            onPressed: () => Navigator.of(context).popUntil((route) => route.isFirst),
            icon: Icon(Icons.home_rounded, color: gold),
          ),
          IconButton(tooltip: isFavorite ? 'إزالة من المفضلة' : 'إضافة للمفضلة',
            onPressed: _toggleFavorite,
            icon: Icon(isFavorite ? Icons.favorite : Icons.favorite_border, color: isFavorite ? gold : Colors.white)),
        ]),
        body: MediaQuery.of(context).orientation == Orientation.landscape && !isChannel
            ? Stack(
                fit: StackFit.expand,
                children: [
                  if (backdrop.isNotEmpty)
                    Image.network(backdrop, fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => ColoredBox(color: bg))
                  else
                    ColoredBox(color: bg),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        colors: [
                          Color(0xCC050505),
                          Color(0xB8050505),
                          Color(0xE6050505),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: MediaQuery.sizeOf(context).width * 0.22,
                          child: Center(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: AspectRatio(
                                aspectRatio: 2 / 3,
                                child: poster.isEmpty
                                    ? ColoredBox(color: panel,
                                        child: Icon(Icons.movie, color: gold, size: 54))
                                    : Image.network(poster, fit: BoxFit.contain,
                                        errorBuilder: (_, __, ___) => ColoredBox(
                                          color: panel,
                                          child: Icon(Icons.movie, color: gold, size: 54),
                                        )),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 24),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(title, maxLines: 2, overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white, fontSize: 25,
                                  fontWeight: FontWeight.bold)),
                              const SizedBox(height: 10),
                              Expanded(
                                flex: isSeries ? 4 : 6,
                                child: SingleChildScrollView(
                                  physics: const BouncingScrollPhysics(),
                                  child: Padding(
                                    padding: const EdgeInsets.only(right: 6, bottom: 8),
                                    child: information,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 12),
                              if (item['_isSimilarGroup'] == true && !isSeries)
                                Expanded(flex: 6, child: SingleChildScrollView(child: _similarGroupMembersSection()))
                              else if (isSeries)
                                Expanded(flex: 6, child: SingleChildScrollView(
                                  physics: const BouncingScrollPhysics(),
                                  child: _seriesEpisodesSection(),
                                ))
                              else
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: SizedBox(
                                    width: 230,
                                    child: _moviePlaySection(item, title, isChannel: false),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              )
            : SingleChildScrollView(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  _detailsHero(title, poster, backdrop, isChannel: isChannel),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 18),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      if (item['_isSimilarGroup'] == true) ...[
                        information,
                        const SizedBox(height: 20),
                        if (isSeries) _seriesEpisodesSection() else _similarGroupMembersSection(),
                      ] else ...[
                        if (!isSeries) ...[
                          _moviePlaySection(item, title, isChannel: isChannel),
                          const SizedBox(height: 20),
                        ],
                        information,
                        if (isSeries) ...[
                          const SizedBox(height: 24),
                          _seriesEpisodesSection(),
                        ],
                      ],
                    ]),
                  ),
                ]),
              ),
      ),
    );
  }

  Widget _similarGroupMembersSection() {
    final isSeriesGroup = widget.item['_similarGroupType']?.toString() == 'series';
    final members = (widget.item['_similarGroupMembers'] as List? ?? const [])
        .whereType<Map>()
        .map((member) => Map<String, dynamic>.from(member))
        .toList()
      ..sort((a, b) => ((a['_groupOrder'] as num?)?.toInt() ?? 0)
          .compareTo((b['_groupOrder'] as num?)?.toInt() ?? 0));
    if (members.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(isSeriesGroup ? 'المواسم' : 'الأجزاء',
          style: TextStyle(color: gold, fontSize: 19, fontWeight: FontWeight.bold)),
      const SizedBox(height: 10),
      for (final member in members)
        Card(
          color: panel,
          margin: const EdgeInsets.only(bottom: 10),
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            leading: ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: valueOf(member['poster_url']).isEmpty
                  ? Container(width: 48, height: 66, color: bg,
                      child: Icon(isSeriesGroup ? Icons.tv : Icons.movie, color: gold))
                  : Image.network(valueOf(member['poster_url']), width: 48, height: 66,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(width: 48, height: 66,
                        color: bg, child: Icon(isSeriesGroup ? Icons.tv : Icons.movie, color: gold))),
            ),
            title: Text(valueOf(member['_groupLabel'], isSeriesGroup ? 'موسم' : 'جزء'),
                style: TextStyle(color: gold, fontWeight: FontWeight.bold)),
            subtitle: Text(valueOf(member['title']),
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70)),
            trailing: const Icon(Icons.play_circle_outline, color: Colors.white70),
            onTap: () => Navigator.push(context, MaterialPageRoute(
              builder: (_) => DetailsPage(item: member, isSeries: isSeriesGroup),
            )),
          ),
        ),
    ]);
  }

  Widget _detailTag(IconData icon, String text) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: gold, size: 16),
        const SizedBox(width: 5),
        Text(text, style: TextStyle(color: Colors.white70)),
      ],
    );
  }
}


class SeasonEpisodesPage extends StatelessWidget {
  final String seriesTitle;
  final Map<String, dynamic> season;
  final Future<List<Map<String, dynamic>>> episodesFuture;
  final Future<void> Function(
    Map<String, dynamic> episode,
    List<Map<String, dynamic>> episodes,
    int index,
  ) onPlayEpisode;

  const SeasonEpisodesPage({
    super.key,
    required this.seriesTitle,
    required this.season,
    required this.episodesFuture,
    required this.onPlayEpisode,
  });

  @override
  Widget build(BuildContext context) {
    final seasonName = valueOf(
      season['name'],
      appText('الموسم ${season['season_number']}', 'Season ${season['season_number']}', 'Sezon ${season['season_number']}'),
    );
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar'
          ? TextDirection.rtl
          : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: AppTheme.background,
        appBar: AppBar(
          backgroundColor: AppTheme.background,
          title: Text('$seriesTitle • $seasonName'),
        ),
        body: FutureBuilder<List<Map<String, dynamic>>>(
          future: episodesFuture,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return Center(child: CircularProgressIndicator(color: AppTheme.primary));
            }
            if (snapshot.hasError) {
              return const Center(
                child: Text('تعذر تحميل الحلقات', style: TextStyle(color: Colors.redAccent)),
              );
            }
            final episodes = snapshot.data ?? const <Map<String, dynamic>>[];
            if (episodes.isEmpty) {
              return Center(
                child: Text(
                  appText('لا توجد حلقات منشورة في هذا الموسم', 'No episodes published in this season', 'Bu sezonda yayınlanmış bölüm yok'),
                  style: const TextStyle(color: Colors.white70),
                ),
              );
            }
            return ListView.separated(
              padding: const EdgeInsets.all(14),
              itemCount: episodes.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (context, index) {
                final episode = episodes[index];
                final number = episode['episode_number']?.toString() ?? '${index + 1}';
                final title = valueOf(episode['title'], 'الحلقة $number');
                final duration = valueOf(episode['duration'] ?? episode['runtime']);
                return Container(
                  decoration: BoxDecoration(
                    color: AppTheme.panel,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
                    leading: Container(
                      width: 46,
                      height: 46,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: AppTheme.primary.withOpacity(0.14),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(number, style: TextStyle(
                        color: AppTheme.primary, fontWeight: FontWeight.bold, fontSize: 16,
                      )),
                    ),
                    title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 14)),
                    subtitle: Text(
                      duration.isEmpty
                          ? appText('تشغيل الحلقة', 'Play episode', 'Bölümü oynat')
                          : '$duration • ${appText('دقيقة', 'min', 'dk')}',
                      style: const TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                    trailing: Icon(Icons.play_circle_fill_rounded, color: AppTheme.primary, size: 30),
                    onTap: () {
                      onPlayEpisode(episode, episodes, index);
                    },
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

const String _playerPreferenceKey = 'shamtv_player_preference';

class ShamTVPlayerSettingsPage extends StatefulWidget {
  const ShamTVPlayerSettingsPage({super.key});

  @override
  State<ShamTVPlayerSettingsPage> createState() => _ShamTVPlayerSettingsPageState();
}

class _ShamTVPlayerSettingsPageState extends State<ShamTVPlayerSettingsPage> {
  String selectedPlayer = 'internal';
  bool loading = true;

  Color get bg => AppTheme.sectionColor('settings', 'background');
  Color get gold => AppTheme.sectionColor('settings', 'primary');
  Color get panel => AppTheme.sectionColor('settings', 'panel');
  Color get settingsText => AppTheme.sectionColor('settings', 'text');
  Color get settingsSecondaryText => AppTheme.sectionColor('settings', 'secondaryText');

  @override
  void initState() {
    super.initState();
    AppTheme.revision.addListener(_onThemeChanged);
    _load();
  }

  void _onThemeChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    AppTheme.revision.removeListener(_onThemeChanged);
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      selectedPlayer = prefs.getString(_playerPreferenceKey) ?? 'internal';
      loading = false;
    });
  }

  Future<void> _save(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_playerPreferenceKey, value);
    if (!mounted) return;
    setState(() => selectedPlayer = value);
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ اختيار المشغل')));
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(backgroundColor: bg, title: Text(appText('إعدادات المشغل', 'Player Settings', 'Oynatıcı Ayarları'), style: TextStyle(color: settingsText))),
        body: loading
            ? Center(child: CircularProgressIndicator(color: gold))
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Text(appText('اختر المشغل الافتراضي لجميع الأفلام والحلقات والقنوات', 'Choose the default player for movies, episodes and channels', 'Film, bölüm ve kanallar için varsayılan oynatıcıyı seçin'), style: TextStyle(color: settingsSecondaryText)),
                  const SizedBox(height: 14),
                  _playerOption('internal', 'المشغل الداخلي', 'تشغيل داخل تطبيق ShamTV', Icons.smart_display),
                  _playerOption('vlc', 'VLC', 'يتطلب تثبيت تطبيق VLC', Icons.play_circle),
                  _playerOption('mx', 'MX Player', 'يتطلب تثبيت تطبيق MX Player', Icons.ondemand_video),
                ],
              ),
      ),
    );
  }

  Widget _playerOption(String value, String title, String subtitle, IconData icon) {
    return Card(
      color: panel,
      child: RadioListTile<String>(
        value: value,
        groupValue: selectedPlayer,
        activeColor: gold,
        secondary: Icon(icon, color: gold),
        title: Text(title, style: TextStyle(color: settingsText)),
        subtitle: Text(subtitle, style: TextStyle(color: settingsSecondaryText)),
        onChanged: (next) { if (next != null) _save(next); },
      ),
    );
  }
}

class ChannelsPackagesPage extends StatefulWidget {
  final bool cinemaLaunch;
  final VoidCallback? onHome;
  const ChannelsPackagesPage({super.key, this.cinemaLaunch = false, this.onHome});

  @override
  State<ChannelsPackagesPage> createState() => _ChannelsPackagesPageState();
}

class _ChannelsPackagesPageState extends State<ChannelsPackagesPage> {
  Color get liveBackground => AppTheme.sectionColor('live', 'background');
  Color get livePrimary => AppTheme.sectionColor('live', 'primary');
  Color get livePanel => AppTheme.sectionColor('live', 'panel');
  Color get liveText => AppTheme.sectionColor('live', 'text');
  Color get liveSecondaryText => AppTheme.sectionColor('live', 'secondaryText');
  Color get liveButton => AppTheme.sectionColor('live', 'button');
  Color get liveBorder => AppTheme.sectionColor('live', 'border');
  Color get livePackageBorder => AppTheme.sectionColor('live', 'packageBorder');
  Color get packageMenuBackground => AppTheme.sectionColor('packageMenu', 'background');
  Color get packageMenuPrimary => AppTheme.sectionColor('packageMenu', 'primary');
  Color get packageMenuPanel => AppTheme.sectionColor('packageMenu', 'panel');
  Color get packageMenuText => AppTheme.sectionColor('packageMenu', 'text');
  Color get packageMenuSecondaryText => AppTheme.sectionColor('packageMenu', 'secondaryText');
  Color get packageMenuBorder => AppTheme.sectionColor('packageMenu', 'border');

  bool loading = true;
  String? error;
  List<Map<String, dynamic>> packages = [];
  List<Map<String, dynamic>> channels = [];
  List<Map<String, dynamic>> allChannels = [];
  final Map<String, int> packageChannelCounts = {};
  String? selectedPackageId;
  int gridColumns = 5;
  double channelTitleFontSize = 11;
  bool starting = false;
  bool _didAutoLaunchFirstChannel = false;
  final Map<String, List<Map<String, dynamic>>> _allPackageChannels = {};
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  String _searchQuery = '';
  bool sidebarOpen=false;
  bool swipeSidebarEnabled = true;
  double sidebarWidth=110,sidebarButtonSize=42,packageFontSize=11,sectionFontSize=12,packageIconSize=15,packageItemHeight=38;
  double sidebarButtonX=2, sidebarButtonY=2;
  double liveMenuOpacity = 0.95;

  @override
  void initState() {
    super.initState();
    AppTheme.revision.addListener(_onThemeChanged);
    appSettingsRefreshNotifier.addListener(_onSidebarSettingsChanged);
    _load();
    _loadLiveSidebarSettings();
    channelRefreshNotifier.addListener(_onExternalRefresh);
  }

  void _onExternalRefresh() { _load(); }
  void _onThemeChanged() { if (mounted) setState(() {}); }
  void _onSidebarSettingsChanged() {
    _loadLiveSidebarSettings();
    _loadChannelGridColumnsSetting();
  }

  Future<void> _loadChannelGridColumnsSetting() async {
    try {
      final rows = await AuthService.client
          .from('app_settings')
          .select('setting_key,setting_value')
          .inFilter('setting_key', [
            'channels_grid_columns',
            'channels_title_font_size',
          ]);
      int? columns;
      double? fontSize;
      for (final row in rows) {
        if (row['setting_key'] == 'channels_grid_columns') {
          columns = int.tryParse(row['setting_value']?.toString() ?? '');
        } else {
          fontSize = double.tryParse(row['setting_value']?.toString() ?? '');
        }
      }
      if (mounted) {
        setState(() {
          if (columns != null) gridColumns = columns!.clamp(2, 6).toInt();
          if (fontSize != null) channelTitleFontSize = fontSize!.clamp(9, 18).toDouble();
        });
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    channelRefreshNotifier.removeListener(_onExternalRefresh);
    appSettingsRefreshNotifier.removeListener(_onSidebarSettingsChanged);
    AppTheme.revision.removeListener(_onThemeChanged);
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }


  Future<void> _loadLiveSidebarSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      sidebarWidth = (prefs.getDouble('shamtv_catalog_sidebar_width') ?? 110).clamp(90, 160).toDouble();
      sidebarButtonSize = (prefs.getDouble('shamtv_catalog_sidebar_button') ?? 42).clamp(34, 56).toDouble();
      sidebarButtonX = (prefs.getDouble('shamtv_catalog_button_x') ?? 2).clamp(0, 100).toDouble();
      sidebarButtonY = (prefs.getDouble('shamtv_catalog_button_y') ?? 2).clamp(0, 100).toDouble();
      packageFontSize = (prefs.getDouble('shamtv_catalog_package_font') ?? 11).clamp(9, 15).toDouble();
      sectionFontSize = (prefs.getDouble('shamtv_catalog_section_font') ?? 12).clamp(10, 16).toDouble();
      packageIconSize = (prefs.getDouble('shamtv_catalog_package_icon') ?? 15).clamp(12, 22).toDouble();
      packageItemHeight = (prefs.getDouble('shamtv_catalog_package_height') ?? 38).clamp(30, 60).toDouble();
    });
    try {
      final row = await AuthService.client
          .from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'player_channel_list')
          .maybeSingle();
      final value = row?['setting_value'];
      if (value is Map && mounted) {
        final opacity = double.tryParse(value['opacity']?.toString() ?? '');
        if (opacity != null) {
          setState(() => liveMenuOpacity = opacity.clamp(0.20, 1).toDouble());
        }
      }
    } catch (_) {
      // Keep the last known opacity if shared settings cannot be loaded.
    }
  }

  String _livePackageLabel(Map<String, dynamic> package) {
    final rawName = package['name']?.toString() ?? 'باقة';
    var name = rawName.replaceAll('قنوات تلقائية', '').trim();
    while (name.isNotEmpty &&
        (name.startsWith('-') || name.startsWith('–') ||
         name.startsWith('—') || name.startsWith(':') ||
         name.startsWith('|') || name.startsWith('•') ||
         name.startsWith('·'))) {
      name = name.substring(1).trim();
    }
    while (name.isNotEmpty &&
        (name.endsWith('-') || name.endsWith('–') ||
         name.endsWith('—') || name.endsWith(':') ||
         name.endsWith('|') || name.endsWith('•') ||
         name.endsWith('·'))) {
      name = name.substring(0, name.length - 1).trim();
    }
    if (name.isEmpty) name = rawName.trim();
    final count = packageChannelCounts[package['id'].toString()] ?? 0;
    return '*$name* $count';
  }

  Widget _liveFloatingMenu() {
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeInOutCubic,
      left: sidebarOpen ? 0 : -sidebarWidth - 4,
      top: 0,
      bottom: 0,
      width: sidebarWidth,
      child: Material(
        elevation: 12,
        color: packageMenuBackground.withOpacity(liveMenuOpacity),
        child: ListView(
          padding: const EdgeInsets.all(8),
          children: [
            Text('الباقات', style: TextStyle(color: packageMenuText, fontSize: sectionFontSize, fontWeight: FontWeight.bold)),
            ...packages.map((package) {
              final id = package['id'].toString();
              final active = id == selectedPackageId;
              return Padding(
                padding: const EdgeInsets.only(top: 7),
                child: Material(
                  color: active
                      ? packageMenuPrimary.withOpacity(liveMenuOpacity)
                      : packageMenuPanel.withOpacity(liveMenuOpacity),
                  borderRadius: BorderRadius.circular(8),
                  child: InkWell(
                    onTap: () {
                      _selectPackage(id);
                      setState(() => sidebarOpen = false);
                    },
                    child: SizedBox(
                      height: packageItemHeight,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 7),
                        child: Row(children: [
                          Expanded(child: Text(
                            _livePackageLabel(package),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: packageMenuText, fontSize: packageFontSize),
                          )),
                        ]),
                      ),
                    ),
                  ),
                ),
              );
            }),
          ],
        ),
      ),
    );
  }

  
  Future<void> _load() async {
    setState(() { loading = true; error = null; });
    try {
      try {
        final gridSetting = await AuthService.client
            .from('app_settings')
            .select('setting_value')
            .eq('setting_key', 'channels_grid_columns')
            .maybeSingle();
        final savedColumns = int.tryParse(
          gridSetting?['setting_value']?.toString() ?? '',
        );
        gridColumns = (savedColumns ?? 5).clamp(2, 6).toInt();
      } catch (_) {
        gridColumns = 5;
      }
      final packageRows = await AuthService.client
          .from('content_packages')
          .select('id,name,sort_order')
          .eq('content_type', 'channel')
          .order('sort_order');
      packages = packageRows.map((row) => Map<String, dynamic>.from(row)).toList();
      packageChannelCounts.clear();
      final allPackageLinks = <Map<String, dynamic>>[];
      for (var offset = 0;; offset += 500) {
        final page = await AuthService.client
            .from('content_package_items')
            .select('package_id,content_id,sort_order')
            .eq('content_type', 'channel')
            .order('sort_order').order('id')
            .range(offset, offset + 499);
        allPackageLinks.addAll(
          page.map((row) => Map<String, dynamic>.from(row)),
        );
        if (page.length < 500) break;
      }
      for (final link in allPackageLinks) {
        final id = link['package_id']?.toString() ?? '';
        if (id.isNotEmpty) packageChannelCounts[id] = (packageChannelCounts[id] ?? 0) + 1;
      }
      selectedPackageId = packages.isEmpty ? null : packages.first['id'].toString();
      await _loadChannels();
      _allPackageChannels.clear();
      final byId = {for (final channel in allChannels) channel['id'].toString(): channel};
      for (final link in allPackageLinks) {
        final packageId = link['package_id']?.toString() ?? '';
        final channel = byId[link['content_id']?.toString() ?? ''];
        if (packageId.isNotEmpty && channel != null) {
          _allPackageChannels.putIfAbsent(packageId, () => <Map<String, dynamic>>[]).add(channel);
        }
      }
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
    if (mounted && !_didAutoLaunchFirstChannel && channels.isNotEmpty) {
      _didAutoLaunchFirstChannel = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !starting && channels.isNotEmpty) _playChannel(channels.first, cinemaMode: true);
      });
    }
  }

  Future<void> _loadChannels() async {
    final allChannelRows = <Map<String, dynamic>>[];
    for (var offset = 0;; offset += 500) {
      final page = AuthService.isAdmin
          ? await AuthService.client.from('channels').select()
              .order('name').order('id').range(offset, offset + 499)
          : await AuthService.client.from('channels').select()
              .eq('is_published', true).order('name').order('id')
              .range(offset, offset + 499);
      allChannelRows.addAll(
        page.map((row) => Map<String, dynamic>.from(row)),
      );
      if (page.length < 500) break;
    }
    allChannels = allChannelRows;
    if (selectedPackageId == null) {
      channels = allChannels;
      return;
    }
    final links = <Map<String, dynamic>>[];
    for (var offset = 0;; offset += 500) {
      final page = await AuthService.client
          .from('content_package_items')
          .select('id,content_id,sort_order')
          .eq('content_type', 'channel')
          .eq('package_id', selectedPackageId!)
          .order('sort_order')
          .order('id')
          .range(offset, offset + 499);
      links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
      if (page.length < 500) break;
    }
    final ids = links.map((row) => row['content_id'].toString()).toList();
    if (ids.isEmpty) {
      channels = [];
      return;
    }
    final rows = AuthService.isAdmin
        ? await AuthService.client.from('channels').select()
            .inFilter('id', ids)
        : await AuthService.client.from('channels').select()
            .inFilter('id', ids).eq('is_published', true);
    final byId = <String, Map<String, dynamic>>{
      for (final row in rows)
        row['id'].toString(): Map<String, dynamic>.from(row),
    };
    channels = links
        .map((link) => byId[link['content_id'].toString()])
        .whereType<Map<String, dynamic>>()
        .toList();
  }

  List<Map<String, dynamic>> get _filteredChannels {
    final q = _searchQuery.trim().toLowerCase();
    final source = q.isEmpty ? channels : allChannels;
    if (q.isEmpty) return source;
    return source.where((channel) => [channel['name'], channel['name_en'], channel['group_title'], channel['country']]
        .map((v) => v?.toString() ?? '').join(' ').toLowerCase().contains(q)).toList();
  }

  Future<void> _selectPackage(String? id) async {
    setState(() { selectedPackageId = id; loading = true; error = null; });
    try {
      await _loadChannels();
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _showChannelReorderDialog() async {
    final packageId = selectedPackageId;
    if (!AuthService.isAdmin || packageId == null) return;
    final links = <Map<String, dynamic>>[];
    for (var offset = 0;; offset += 500) {
      final page = await AuthService.client
          .from('content_package_items')
          .select('id,content_id,sort_order')
          .eq('content_type', 'channel')
          .eq('package_id', packageId)
          .order('sort_order')
          .order('id')
          .range(offset, offset + 499);
      links.addAll(page.map((row) => Map<String, dynamic>.from(row)));
      if (page.length < 500) break;
    }
    final channelById = <String, Map<String, dynamic>>{
      for (final channel in allChannels)
        channel['id'].toString(): channel,
    };
    final ordered = <Map<String, dynamic>>[];
    for (final link in links) {
      final channel = channelById[link['content_id'].toString()];
      if (channel != null) ordered.add({...channel, '_packageItemId': link['id'].toString()});
    }
    if (!mounted) return;
    var saving = false;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          backgroundColor: livePanel,
          title: Text(appText('ترتيب قنوات الباقة', 'Reorder package channels', 'Paket kanallarını sırala'),
              style: TextStyle(color: liveText, fontWeight: FontWeight.bold)),
          content: SizedBox(
            width: double.maxFinite,
            height: MediaQuery.of(dialogContext).size.height * 0.62,
            child: ordered.isEmpty
                ? Center(child: Text(appText('لا توجد قنوات لترتيبها', 'No channels to reorder', 'Sıralanacak kanal yok'),
                    style: TextStyle(color: liveSecondaryText)))
                : ReorderableListView.builder(
                    buildDefaultDragHandles: false,
                    itemCount: ordered.length,
                    onReorder: (oldIndex, newIndex) {
                      if (saving) return;
                      setDialogState(() {
                        if (newIndex > oldIndex) newIndex--;
                        final item = ordered.removeAt(oldIndex);
                        ordered.insert(newIndex, item);
                      });
                    },
                    itemBuilder: (context, index) {
                      final channel = ordered[index];
                      final logo = valueOf(channel['logo_url']);
                      return ListTile(
                        key: ValueKey(channel['_packageItemId']),
                        leading: CircleAvatar(
                          backgroundColor: liveBackground,
                          backgroundImage: logo.isEmpty ? null : NetworkImage(logo),
                          child: logo.isEmpty ? Icon(Icons.live_tv, color: livePrimary, size: 18) : null,
                        ),
                        title: Text(valueOf(channel['name'], appText('قناة', 'Channel', 'Kanal')),
                            maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: liveText, fontSize: 13)),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: appText('إنزال القناة', 'Move channel down', 'Kanalı aşağı taşı'),
                              visualDensity: VisualDensity.compact,
                              onPressed: saving || index >= ordered.length - 1 ? null : () {
                                setDialogState(() {
                                  final moved = ordered.removeAt(index);
                                  ordered.insert(index + 1, moved);
                                });
                              },
                              icon: const Icon(Icons.keyboard_arrow_down),
                              color: livePrimary,
                            ),
                            IconButton(
                              tooltip: appText('رفع القناة', 'Move channel up', 'Kanalı yukarı taşı'),
                              visualDensity: VisualDensity.compact,
                              onPressed: saving || index <= 0 ? null : () {
                                setDialogState(() {
                                  final moved = ordered.removeAt(index);
                                  ordered.insert(index - 1, moved);
                                });
                              },
                              icon: const Icon(Icons.keyboard_arrow_up),
                              color: livePrimary,
                            ),
                            ReorderableDragStartListener(
                              index: index,
                              child: Icon(Icons.drag_handle, color: liveSecondaryText),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.pop(dialogContext),
              child: Text(appText('إلغاء', 'Cancel', 'İptal')),
            ),
            FilledButton.icon(
              onPressed: saving || ordered.isEmpty ? null : () async {
                setDialogState(() => saving = true);
                try {
                  for (var i = 0; i < ordered.length; i++) {
                    await AuthService.client.from('content_package_items')
                        .update({'sort_order': i})
                        .eq('id', ordered[i]['_packageItemId'])
                        .eq('package_id', packageId);
                  }
                  if (dialogContext.mounted) Navigator.pop(dialogContext);
                  await _loadChannels();
                  if (mounted) {
                    setState(() {});
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(appText('تم حفظ ترتيب القنوات', 'Channel order saved', 'Kanal sıralaması kaydedildi'))),
                    );
                  }
                } catch (e) {
                  setDialogState(() => saving = false);
                  if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('تعذر حفظ الترتيب: $e')),
                  );
                }
              },
              icon: saving
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.save),
              label: Text(appText('حفظ الترتيب', 'Save order', 'Sıralamayı kaydet')),
            ),
          ],
        ),
      ),
    );
  }

  Future<String> _resolveAloulaLiveUrl(Map<String, dynamic> channel) async {
    String normalize(String value) => value
        .toLowerCase()
        .replaceAll(RegExp(r'[\u064B-\u065F\u0670]'), '')
        .replaceAll(RegExp(r'[\s\-_]+'), '')
        .replaceAll(RegExp(r'[أإآ]'), 'ا')
        .replaceAll('ى', 'ي');

    final channelNames = <String>{
      normalize(channel['name_en']?.toString() ?? ''),
      normalize(channel['name']?.toString() ?? ''),
    }..remove('');
    if (channelNames.isEmpty) {
      throw StateError('اسم قناة الأولى غير متوفر لتحديث رابط البث');
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      Future<dynamic> getJson(Uri uri) async {
        final request = await client.getUrl(uri).timeout(const Duration(seconds: 10));
        request.headers.set('User-Agent',
            'Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 Chrome/120.0.0.0 Mobile Safari/537.36');
        request.headers.set('Origin', 'https://www.aloula.sa');
        request.headers.set('Referer', 'https://www.aloula.sa/');
        request.headers.set('Accept', 'application/json');
        final response = await request.close().timeout(const Duration(seconds: 12));
        final body = await utf8.decoder.bind(response).join().timeout(const Duration(seconds: 12));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw HttpException('Aloula API HTTP ${response.statusCode}', uri: uri);
        }
        return jsonDecode(body);
      }

      final payload = await getJson(Uri.parse('https://aloula.faulio.com/api/v1/channels'));
      final rows = payload is List
          ? payload
          : payload is Map && payload['channels'] is List
              ? payload['channels'] as List
              : payload is Map && payload['data'] is List
                  ? payload['data'] as List
                  : const <dynamic>[];
      Map<String, dynamic>? matched;
      for (final item in rows) {
        if (item is! Map) continue;
        final row = Map<String, dynamic>.from(item);
        final live = row['has_live'] == true ||
            row['has_live'] == 1 ||
            row['has_live']?.toString().toLowerCase() == 'true';
        if (!live) continue;
        final apiNames = <String>{
          normalize(row['title']?.toString() ?? ''),
          normalize(row['name']?.toString() ?? ''),
        }..remove('');
        if (apiNames.any(channelNames.contains)) {
          matched = row;
          break;
        }
      }
      if (matched == null) {
        throw StateError('لم يتم العثور على بث مباشر مطابق لقناة الأولى');
      }

      final channelId = matched['id'] ?? matched['channel_id'];
      if (channelId == null || channelId.toString().trim().isEmpty) {
        throw StateError('معرّف قناة الأولى غير متوفر');
      }
      final playerPayload = await getJson(Uri.parse(
          'https://aloula.faulio.com/api/v1.1/channels/${Uri.encodeComponent(channelId.toString())}/player'));
      final streams = playerPayload is Map ? playerPayload['streams'] : null;
      final data = playerPayload is Map ? playerPayload['data'] : null;
      final nestedStreams = data is Map ? data['streams'] : null;
      final settings = playerPayload is Map ? playerPayload['settings'] : null;
      final protocols = settings is Map ? settings['protocols'] : null;
      final rawUrl = (streams is Map ? streams['hls'] : null) ??
          (nestedStreams is Map ? nestedStreams['hls'] : null) ??
          (protocols is Map ? protocols['hls'] : null);
      final uri = Uri.tryParse(rawUrl?.toString() ?? '');
      if (uri == null || uri.scheme != 'https' ||
          !uri.path.toLowerCase().endsWith('.m3u8')) {
        throw StateError('الأولى لم تُرجع رابط HLS صالحاً للقناة');
      }
      return uri.toString();
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _playChannel(Map<String, dynamic> channel, {bool cinemaMode = false}) async {
    if (starting) return;
    setState(() => starting = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('shamtv_wifi_only') == true) {
        final connections = await Connectivity().checkConnectivity();
        if (!connections.contains(ConnectivityResult.wifi)) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('التشغيل مسموح عبر Wi-Fi فقط.')),
          );
          return;
        }
      }
      final id = channel['id']?.toString() ?? '';
      var servers = id.isEmpty ? <Map<String, dynamic>>[] :
          await SupabaseService.getPlaybackServers(contentType: 'channel', contentId: id);
      servers = servers
          .where((server) => server['is_active'] != false &&
              valueOf(server['stream_url']).trim().isNotEmpty)
          .map((server) => Map<String, dynamic>.from(server))
          .toList();
      if (servers.isEmpty && valueOf(channel['stream_url']).trim().isNotEmpty) {
        servers.add({
          'server_name': 'البث الأساسي',
          'stream_url': valueOf(channel['stream_url']).trim(),
          'is_active': true,
        });
      }
      var selectedServerIndex = servers.indexWhere((server) =>
          StreamSourceDetector.isDirectMediaUrl(valueOf(server['stream_url']).trim()));
      if (selectedServerIndex < 0 && servers.isNotEmpty) selectedServerIndex = 0;
      var url = selectedServerIndex >= 0
          ? valueOf(servers[selectedServerIndex]['stream_url'])
          : '';

      // Aloula issues time-limited HLS URLs. Resolve a fresh player URL at tap time.
      final aloulaIndex = servers.indexWhere((server) =>
          valueOf(server['source_id']).startsWith('website:aloula:'));
      if (aloulaIndex >= 0) {
        try {
          final freshUrl = await _resolveAloulaLiveUrl(channel);
          final refreshedServers = servers
              .map((server) => Map<String, dynamic>.from(server))
              .toList();
          final aloulaServer = {
            ...refreshedServers.removeAt(aloulaIndex),
            'stream_url': freshUrl,
          };
          refreshedServers.insert(0, aloulaServer);
          servers = refreshedServers;
          selectedServerIndex = 0;
          url = freshUrl;
        } catch (error) {
          // Keep another source as a fallback when the same channel has one.
          if (aloulaIndex == 0 && servers.length > 1) {
            final fallbackServer = servers.removeAt(1);
            servers.removeAt(0);
            servers.insert(0, fallbackServer);
            url = valueOf(fallbackServer['stream_url']);
          } else if (servers.length == 1) {
            rethrow;
          }
        }
      }
      final uri = Uri.tryParse(url);
      if (url.isEmpty || uri == null || !uri.hasScheme) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('رابط القناة غير متوفر حالياً')),
        );
        return;
      }
      // History is auxiliary: a local-history write failure must never
      // prevent a channel from opening (admin preview does not write history).
      try {
        await ShamTVLocalStore.addHistory({
          'contentType': 'channel',
          'contentId': id,
          'title': valueOf(channel['name'], appText('قناة', 'Channel', 'Kanal')),
          'poster_url': valueOf(channel['logo_url']),
          'item': Map<String, dynamic>.from(channel),
          'isChannel': true,
          'progressKey': 'channel-$id',
        });
      } catch (historyError) {
        debugPrint('SHAM TV channel history write skipped: $historyError');
      }
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ShamTVPlayerPage(
            url: url,
            title: valueOf(channel['name'], appText('قناة', 'Channel', 'Kanal')),
            servers: servers,
            initialServerIndex: selectedServerIndex < 0 ? 0 : selectedServerIndex,
            progressKey: 'channel-$id',
            contentType: 'channel',
            contentId: id,
            channelQueue: List<Map<String, dynamic>>.from(channels),
            channelIndex: channels.indexWhere((item) => valueOf(item['id']) == id),
            liveTvCinemaMode: cinemaMode,
            livePackages: List<Map<String, dynamic>>.from(packages),
            livePackageChannels: _allPackageChannels,
            livePackageId: selectedPackageId ?? '',
            embedded: false,
          ),
        ),
      );
      if (cinemaMode && mounted) {
        Navigator.of(context).maybePop();
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر تشغيل القناة: $e')),
      );
    } finally {
      if (mounted) setState(() => starting = false);
    }
  }

  Widget _channelTile(Map<String, dynamic> channel) {
    final logo = valueOf(channel['logo_url']);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => _playChannel(channel),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Column(
          children: [
            Expanded(
              child: SizedBox.expand(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ColoredBox(
                      color: liveBackground,
                      child: logo.isEmpty
                          ? Icon(Icons.live_tv, color: livePrimary, size: 30)
                          : Image.network(
                              logo,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) =>
                                  Icon(Icons.live_tv, color: livePrimary, size: 30),
                            ),
                    ),
                    Positioned(
                      top: 4,
                      right: 4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                        decoration: BoxDecoration(
                          color: liveButton,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          'LIVE',
                          style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Container(
              height: 42,
              width: double.infinity,
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 3),
              color: AppTheme.color('channelTitleBackground'),
              child: Text(
                valueOf(channel['name'], appText('قناة', 'Channel', 'Kanal')),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: AppTheme.color('channelTitleText'),
                  fontSize: (channelTitleFontSize *
                      (5 / gridColumns).clamp(0.78, 1.22).toDouble())
                      .clamp(9, 18).toDouble(),
                  height: 1.08,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _packageSidebar() {
    return Container(
      width: 126,
      decoration: BoxDecoration(
        color: liveBackground,
        border: Border(right: BorderSide(color: liveBorder)),
      ),
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 8),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(7, 4, 7, 10),
            child: Text(appText('الباقات', 'PACKAGES', 'PAKETLER'),
              style: TextStyle(color: liveText, fontSize: 11, fontWeight: FontWeight.bold)),
          ),
          ...packages.map((package) {
            final id = package['id'].toString();
            final active = id == selectedPackageId;
            return Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Material(
                color: active ? const Color(0xFFE50914) : livePanel,
                borderRadius: BorderRadius.circular(8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _selectPackage(id),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                    child: Row(children: [
                      Icon(Icons.live_tv, color: active ? Colors.white : Colors.white70, size: 17),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(package['name']?.toString() ?? 'باقة',
                          maxLines: 2, overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: active ? Colors.white : Colors.white, fontSize: 11,
                            fontWeight: active ? FontWeight.bold : FontWeight.normal)),
                      ),
                    ]),
                  ),
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.cinemaLaunch && (loading || starting)) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(color: Color(0xFFD6AC55)),
              SizedBox(height: 14),
              Text('جاري تجهيز البث المباشر...', style: TextStyle(color: Colors.white70, fontSize: 14)),
            ],
          ),
        ),
      );
    }
    if (loading || starting) {
      return const ColoredBox(color: Colors.black);
    }
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Container(
        color: liveBackground,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
              child: Row(children: [
                Container(width: 4, height: 22, color: livePrimary),
                const SizedBox(width: 9),
                Text(appText('البث المباشر', 'Live TV', 'Canlı TV'),
                  style: TextStyle(color: liveText, fontSize: 19, fontWeight: FontWeight.bold)),
                IconButton(
                  tooltip: appText('الرئيسية', 'Home', 'Ana Sayfa'),
                  onPressed: widget.onHome ?? () => Navigator.of(context).popUntil((route) => route.isFirst),
                  icon: Icon(Icons.home_rounded, color: livePrimary),
                ),
                IconButton(
                  tooltip: appText('بحث', 'Search', 'Ara'),
                  onPressed: () => _searchFocusNode.requestFocus(),
                  icon: Icon(Icons.search, color: livePrimary),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: TextField(
                controller: _searchController,
                focusNode: _searchFocusNode,
                textDirection: TextDirection.rtl,
                style: TextStyle(color: liveText),
                onChanged: (value) => setState(() => _searchQuery = value),
                decoration: InputDecoration(
                  hintText: appText('ابحث عن قناة...', 'Search channels...', 'Kanal ara...'),
                  prefixIcon: Icon(Icons.search, color: livePrimary),
                  suffixIcon: _searchQuery.isEmpty ? null : IconButton(onPressed: () { _searchController.clear(); setState(() => _searchQuery = ''); }, icon: Icon(Icons.close, color: liveSecondaryText)),
                  filled: true, fillColor: livePanel,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                ),
              ),
            ),
            if (starting)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: LinearProgressIndicator(color: livePrimary, backgroundColor: livePanel),
              ),
            Expanded(
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onHorizontalDragEnd: (details) {
                        if (!swipeSidebarEnabled) return;
                        final velocity = details.primaryVelocity ?? 0;
                        if (velocity > 250 && !sidebarOpen) setState(() => sidebarOpen = true);
                        if (velocity < -250 && sidebarOpen) setState(() => sidebarOpen = false);
                      },
                      child: Row(
                      textDirection: TextDirection.ltr,
                      children: [
                        Expanded(
                          child: Directionality(
                            textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
                            child: Column(children: [
                              if (selectedPackageId != null)
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          packages.firstWhere((p) => p['id'].toString() == selectedPackageId,
                                            orElse: () => <String, dynamic>{'name': ''})['name']?.toString().replaceAll(RegExp(r'قنوات\s*تلقائية\s*[-:|]?\s*', caseSensitive: false), '').trim() ?? '',
                                          textAlign: TextAlign.right,
                                          style: TextStyle(color: liveText, fontSize: 14, fontWeight: FontWeight.bold),
                                        ),
                                      ),
                                      if (AuthService.isAdmin)
                                        IconButton(
                                          tooltip: appText('ترتيب المحتوى', 'Reorder channels', 'Kanalları sırala'),
                                          visualDensity: VisualDensity.compact,
                                          onPressed: _showChannelReorderDialog,
                                          icon: Icon(Icons.swap_vert, color: livePrimary),
                                        ),
                                    ],
                                  ),
                                ),
                              
                              Expanded(
                                child: loading
                                    ? Center(child: CircularProgressIndicator(color: livePrimary))
                                    : error != null
                                        ? Center(child: Text(error!, style: const TextStyle(color: Colors.redAccent)))
                                        : RefreshIndicator(
                                                color: livePrimary,
                                                backgroundColor: livePanel,
                                                onRefresh: _load,
                                                child: _filteredChannels.isEmpty
                                                    ? ListView(
                                                        physics: const AlwaysScrollableScrollPhysics(),
                                                        children: [
                                                          SizedBox(
                                                            height: 220,
                                                            child: Center(
                                                              child: Text(
                                                                appText('لا توجد قنوات في هذه الباقة', 'No channels in this package', 'Bu pakette kanal yok'),
                                                                style: TextStyle(color: liveSecondaryText),
                                                              ),
                                                            ),
                                                          ),
                                                        ],
                                                      )
                                                    : GridView.builder(
                                                        physics: const AlwaysScrollableScrollPhysics(),
                                                        padding: const EdgeInsets.fromLTRB(8, 6, 8, 16),
                                                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                                                          crossAxisCount: gridColumns,
                                                          crossAxisSpacing: 9,
                                                          mainAxisSpacing: 9,
                                                          childAspectRatio: 0.68,
                                                        ),
                                                        itemCount: _filteredChannels.length,
                                                        itemBuilder: (context, index) => _channelTile(_filteredChannels[index]),
                                                      ),
                              ),
                              ),
                            ]),
                          ),
                        ),
                      ],
                    ),
                    ),
                  ),
                  if (sidebarOpen)
                    Positioned.fill(
                      child: GestureDetector(
                        onTap: () => setState(() => sidebarOpen = false),
                        onHorizontalDragEnd: (details) {
                          if (!swipeSidebarEnabled) return;
                          if ((details.primaryVelocity ?? 0) < -250) setState(() => sidebarOpen = false);
                        },
                        child: Container(color: Colors.black54),
                      ),
                    ),
                  _liveFloatingMenu(),
                  Positioned(
                    left: sidebarOpen
                        ? sidebarWidth + 8
                        : ((MediaQuery.of(context).size.width - sidebarButtonSize) * sidebarButtonX / 100).clamp(0, MediaQuery.of(context).size.width - sidebarButtonSize).toDouble(),
                    top: ((MediaQuery.of(context).size.height - sidebarButtonSize - 150) * sidebarButtonY / 100).clamp(0, MediaQuery.of(context).size.height - sidebarButtonSize - 150).toDouble(),
                    child: SizedBox(
                      width: sidebarButtonSize,
                      height: sidebarButtonSize,
                      child: Material(
                        color: livePrimary,
                        elevation: 7,
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () => setState(() => sidebarOpen = !sidebarOpen),
                          child: Icon(
                            sidebarOpen ? Icons.close : Icons.menu,
                            color: Colors.white,
                            size: (sidebarButtonSize * .48).clamp(16, 26).toDouble(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}



class _HlsQualityVariant {
  final String label;
  final String url;
  final int? height;
  final int? bandwidth;
  final int? serverIndex;
  const _HlsQualityVariant({required this.label, required this.url, this.height, this.bandwidth, this.serverIndex});
}

class ShamTVPlayerPage extends StatefulWidget {
  final String url;
  final String title;
  final List<Map<String, dynamic>> servers;
  final int initialServerIndex;
  final String progressKey;
  final String contentType;
  final String contentId;
  final List<Map<String, dynamic>> episodeQueue;
  final int episodeIndex;
  final List<Map<String, dynamic>> channelQueue;
  final int channelIndex;
  final bool liveTvCinemaMode;
  final List<Map<String, dynamic>> livePackages;
  final Map<String, List<Map<String, dynamic>>> livePackageChannels;
  final String livePackageId;
  final bool embedded;
  final VoidCallback? onClose;
  final Map<String, String> headers;

  const ShamTVPlayerPage({
    super.key,
    required this.url,
    required this.title,
    this.servers = const [],
    this.initialServerIndex = 0,
    this.progressKey = '',
    this.contentType = '',
    this.contentId = '',
    this.episodeQueue = const [],
    this.episodeIndex = -1,
    this.channelQueue = const [],
    this.channelIndex = -1,
    this.liveTvCinemaMode = false,
    this.livePackages = const [],
    this.livePackageChannels = const {},
    this.livePackageId = '',
    this.embedded = false,
    this.onClose,
    this.headers = const {},
  });

  @override
  State<ShamTVPlayerPage> createState() => _ShamTVPlayerPageState();
}

class _ShamTVPlayerPageState extends State<ShamTVPlayerPage> {
  // قائمة سرعات موحدة للوضعين العمودي والأفقي.
  static const List<double> _playbackSpeeds = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0];
  late final Player player;
  late final VideoController controller;
  Timer? controlsTimer;
  String? error;
  bool opening = true;
  String? loadingMessage;
  bool controlsVisible = true;
  bool _welcomeVisible = false;
  bool _welcomeDontShowAgain = false;
  String _welcomeMessage = 'اهلا وسهلا بكم في تطبيق sham flix جميع الافلام والمسلسلات سيرفراتها تعمل باستمرار يرجى الانتظار عشر ثواني لجلب احدث سيرفر للمشاهدة';
  static const String _welcomeDismissedKey = 'shamtv_player_welcome_dismissed';
  bool seeking = false;
  double seekValue = 0;
  bool landscape = true;
  bool controlsLocked = false;
  int videoFitMode = 0; // 0: احتواء، 1: ملء مع قص، 2: تمديد.
  int? _adminChannelFitMode; // null/ -1: السماح للمستخدم، وإلا وضع مفروض من الإدارة.
  late int currentServerIndex;
  late List<Map<String, dynamic>> _runtimeServers;
  late int _currentChannelIndex;
  late List<Map<String, dynamic>> _liveChannelQueue;
  late List<Map<String, dynamic>> _livePackages;
  late Map<String, List<Map<String, dynamic>>> _livePackageChannels;
  late String _selectedLivePackageId;
  String _currentChannelTitle = '';
  String _currentChannelId = '';
  List<Map<String, dynamic>> _channelOverlayItems = [];
  bool _channelListVisible = false;
  double _channelListWidth = 300;
  double _channelListHeightFactor = 0.88;
  double _channelListFontSize = 14;
  double _channelListOpacity = 0.95;
  final Set<String> _favoriteLiveChannelIds = <String>{};
  final Set<String> _hiddenLiveChannelIds = <String>{};
  final Set<String> _hiddenLivePackageIds = <String>{};
  String _channelSearchQuery = '';
  final Set<int> _failedServers = <int>{};
  bool _failoverInProgress = false;
  bool _playbackErrorPending = false;
  bool _preferredServerSavedForPlayback = false;
  bool _sourceRefreshAttempted = false;
  final Set<String> _serverHealthCheckedKeys = <String>{};
  String? _embedFallbackUrl;
  String? _embedFallbackName;
  StreamSubscription<Duration>? _positionSubscription;
  int _lastSavedSecond = -1;
  String? _currentPlaybackUrl;
  String? _qualityMasterUrl;
  List<_HlsQualityVariant> _qualityVariants = const [];
  _HlsQualityVariant? _selectedQualityVariant;
  int _qualityMasterServerIndex = -1;
  bool _qualityLoading = false;
  StreamSubscription<Tracks>? _tracksSubscription;
  List<VideoTrack> _dashQualityTracks = const [];

  String get _settingsPrefix =>
      ShamTVLocalStore.playerPrefix(widget.progressKey, widget.title);

  @override
  void initState() {
    super.initState();
    _runtimeServers = widget.servers.map((server) => Map<String, dynamic>.from(server)).toList();
    _currentChannelIndex = widget.channelIndex;
    _liveChannelQueue = widget.channelQueue.map((e) => Map<String, dynamic>.from(e)).toList();
    _livePackages = widget.livePackages.map((e) => Map<String, dynamic>.from(e)).toList();
    _livePackageChannels = widget.livePackageChannels.map((key, value) => MapEntry(key, value.map((e) => Map<String, dynamic>.from(e)).toList()));
    _selectedLivePackageId = widget.livePackageId;
    _currentChannelTitle = widget.title;
    _currentChannelId = widget.contentType == 'channel' ? widget.contentId : '';
    currentServerIndex = _runtimeServers.isEmpty
        ? 0
        : widget.initialServerIndex.clamp(0, _runtimeServers.length - 1).toInt();
    player = Player();
    controller = VideoController(player);
    landscape = !widget.embedded;
    if (widget.liveTvCinemaMode) {
      _channelListVisible = true;
      videoFitMode = 2;
    }
    if ((widget.contentType == 'movie' || widget.contentType == 'episode') &&
        !StreamSourceDetector.isDirectMediaUrl(widget.url)) {
      _embedFallbackUrl = widget.url;
      _embedFallbackName = 'صفحة المصدر الأصلية';
    }
    if (!widget.embedded) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      _setLandscape(true);
    }
    player.stream.error.listen(_handlePlaybackError);
    _positionSubscription = player.stream.position.listen(_saveProgressAtPosition);
    _tracksSubscription = player.stream.tracks.listen(_handleDashTracks);
    unawaited(_loadPlaybackWelcome());
    unawaited(_loadChannelListSettings());
    unawaited(_loadLiveFavorites());
    unawaited(_loadLiveHiddenItems());
    if (widget.contentType == 'channel') unawaited(_loadCurrentChannelOverlay());
    _open();
  }


  Future<void> _loadCurrentChannelOverlay() async {
    final channelId = _currentChannelId;
    if (channelId.isEmpty) return;
    final items = await TvChannelOverlayService.load(channelId);
    if (!mounted || channelId != _currentChannelId) return;
    setState(() => _channelOverlayItems = items);
  }

  Future<void> _editCurrentChannelOverlay() async {
    if (!AuthService.isAdmin || _currentChannelId.isEmpty) return;
    final saved = await Navigator.of(context).push<bool>(
      PageRouteBuilder<bool>(
        opaque: false,
        barrierColor: Colors.transparent,
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (_, __, ___) => TvChannelOverlayEditorPage(
          channelId: _currentChannelId,
          channelTitle: _currentChannelTitle,
          channelIsPublished: _currentChannelIndex >= 0 &&
              _currentChannelIndex < _liveChannelQueue.length &&
              _liveChannelQueue[_currentChannelIndex]['is_published'] == true,
          onChannelPublicationChanged: () => channelRefreshNotifier.value++,
        ),
      ),
    );
    if (saved == true) await _loadCurrentChannelOverlay();
  }

  String get _liveFavoritesKey => 'shamtv_live_favorites_${AuthService.client.auth.currentUser?.id ?? 'guest'}';

  Future<void> _loadLiveHiddenItems() async {
    try {
      final row = await AuthService.client.from('app_settings').select('setting_value')
          .eq('setting_key', 'live_tv_hidden_items').maybeSingle();
      final value = row?['setting_value'];
      if (!mounted || value is! Map) return;
      setState(() {
        _hiddenLivePackageIds
          ..clear()
          ..addAll((value['packages'] as List? ?? const []).map((e) => e.toString()));
        _hiddenLiveChannelIds
          ..clear()
          ..addAll((value['channels'] as List? ?? const []).map((e) => e.toString()));
      });
      if (!AuthService.isAdmin && _hiddenLivePackageIds.contains(_selectedLivePackageId)) {
        for (final package in _livePackages) {
          final packageId = valueOf(package['id']);
          if (_hiddenLivePackageIds.contains(packageId)) continue;
          final visibleChannels = (_livePackageChannels[packageId] ?? const <Map<String, dynamic>>[])
              .where((channel) => !_hiddenLiveChannelIds.contains(valueOf(channel['id'])))
              .toList();
          if (visibleChannels.isEmpty) continue;
          setState(() {
            _selectedLivePackageId = packageId;
            _liveChannelQueue = visibleChannels.map((e) => Map<String, dynamic>.from(e)).toList();
          });
          for (var attempt = 0; attempt < 60 && mounted && opening; attempt++) {
            await Future.delayed(const Duration(milliseconds: 500));
          }
          if (!mounted) return;
          await _selectChannelInPlayer(0);
          break;
        }
      }
    } catch (_) {}
  }

  Future<void> _saveLiveHiddenItems() async {
    await AuthService.client.from('app_settings').upsert({
      'setting_key': 'live_tv_hidden_items',
      'setting_value': {
        'packages': _hiddenLivePackageIds.toList(),
        'channels': _hiddenLiveChannelIds.toList(),
      },
    }, onConflict: 'setting_key');
  }

  Future<void> _toggleLiveChannelHidden(Map<String, dynamic> channel) async {
    final id = valueOf(channel['id']);
    setState(() {
      if (!_hiddenLiveChannelIds.add(id)) _hiddenLiveChannelIds.remove(id);
    });
    try { await _saveLiveHiddenItems(); _message(_hiddenLiveChannelIds.contains(id) ? 'تم إخفاء القناة عن المستخدمين' : 'تم إظهار القناة للمستخدمين'); }
    catch (e) { _message('تعذر حفظ حالة إخفاء القناة: $e'); }
  }

  Future<void> _toggleLivePackageHidden(Map<String, dynamic> package) async {
    final id = valueOf(package['id']);
    setState(() {
      if (!_hiddenLivePackageIds.add(id)) _hiddenLivePackageIds.remove(id);
    });
    try { await _saveLiveHiddenItems(); _message(_hiddenLivePackageIds.contains(id) ? 'تم إخفاء الباقة عن المستخدمين' : 'تم إظهار الباقة للمستخدمين'); }
    catch (e) { _message('تعذر حفظ حالة إخفاء الباقة: $e'); }
  }

  Future<void> _loadLiveFavorites() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_liveFavoritesKey) ?? const <String>[];
      if (!mounted) return;
      setState(() {
        _favoriteLiveChannelIds
          ..clear()
          ..addAll(saved);
      });
    } catch (_) {}
  }

  Future<void> _toggleLiveFavorite(Map<String, dynamic> channel) async {
    final id = valueOf(channel['id']).trim();
    if (id.isEmpty) return;
    final added = !_favoriteLiveChannelIds.contains(id);
    setState(() {
      if (added) {
        _favoriteLiveChannelIds.add(id);
      } else {
        _favoriteLiveChannelIds.remove(id);
      }
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_liveFavoritesKey, _favoriteLiveChannelIds.toList());
    } catch (_) {
      _message('تعذر حفظ المفضلة على هذا الجهاز');
    }
  }

  List<Map<String, dynamic>> get _visibleLiveChannels {
    final query = _channelSearchQuery.trim().toLowerCase();
    final allChannels = _livePackageChannels.entries.expand((entry) =>
        entry.value.map((channel) =>
            <String, dynamic>{...channel, '_live_package_id': entry.key})).toList();
    final source = query.isEmpty
        ? <Map<String, dynamic>>[
            ...allChannels.where((channel) =>
                _favoriteLiveChannelIds.contains(valueOf(channel['id']))),
            ..._liveChannelQueue,
          ]
        : allChannels;
    final seen = <String>{};
    final items = source.where((channel) {
      final id = valueOf(channel['id']);
      if (!seen.add(id)) return false;
      final packageId = valueOf(channel['_live_package_id'], _selectedLivePackageId);
      if (!AuthService.isAdmin &&
          (_hiddenLiveChannelIds.contains(id) || _hiddenLivePackageIds.contains(packageId))) return false;
      if (query.isEmpty) return true;
      return valueOf(channel['name']).toLowerCase().contains(query);
    }).toList();
    items.sort((a, b) {
      final aFav = _favoriteLiveChannelIds.contains(valueOf(a['id']));
      final bFav = _favoriteLiveChannelIds.contains(valueOf(b['id']));
      return aFav == bFav ? 0 : (aFav ? -1 : 1);
    });
    return items;
  }

  Future<void> _selectLiveChannelFromList(Map<String, dynamic> channel) async {
    final packageId = valueOf(channel['_live_package_id'], _selectedLivePackageId);
    if (packageId != _selectedLivePackageId) {
      final channels = _livePackageChannels[packageId] ?? const <Map<String, dynamic>>[];
      setState(() {
        _selectedLivePackageId = packageId;
        _liveChannelQueue = channels.map((e) => Map<String, dynamic>.from(e)).toList();
      });
    }
    final index = _liveChannelQueue.indexWhere((item) => valueOf(item['id']) == valueOf(channel['id']));
    if (index >= 0) await _selectChannelInPlayer(index);
  }

  Future<void> _showLiveChannelActionsFromList(Map<String, dynamic> channel) async {
    final packageId = valueOf(channel['_live_package_id'], _selectedLivePackageId);
    if (packageId != _selectedLivePackageId) {
      final channels = _livePackageChannels[packageId] ?? const <Map<String, dynamic>>[];
      setState(() {
        _selectedLivePackageId = packageId;
        _liveChannelQueue = channels.map((e) => Map<String, dynamic>.from(e)).toList();
      });
    }
    final index = _liveChannelQueue.indexWhere((item) => valueOf(item['id']) == valueOf(channel['id']));
    if (index >= 0) await _showLiveChannelActions(index);
  }

  Future<void> _loadChannelListSettings() async {
    try {
      final row = await AuthService.client
          .from('app_settings')
          .select('setting_value')
          .eq('setting_key', 'player_channel_list')
          .maybeSingle()
          .timeout(const Duration(seconds: 5));
      final value = row?['setting_value'];
      if (value is Map && mounted) {
        setState(() {
          _channelListWidth = (double.tryParse(value['width']?.toString() ?? '') ?? 300).clamp(220, 420).toDouble();
          _channelListHeightFactor = (double.tryParse(value['height_factor']?.toString() ?? '') ?? 0.88).clamp(0.55, 0.95).toDouble();
          _channelListFontSize = (double.tryParse(value['font_size']?.toString() ?? '') ?? 14).clamp(11, 22).toDouble();
          _channelListOpacity = (double.tryParse(value['opacity']?.toString() ?? '') ?? 0.95).clamp(0.20, 1).toDouble();
        });
      }
    } catch (_) {
      // Keep safe defaults if the shared settings cannot be loaded.
    }
  }

  Future<void> _loadPlaybackWelcome() async {
    if (widget.contentType != 'movie' && widget.contentType != 'episode') return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_welcomeDismissedKey) == true || !mounted) return;

      var enabled = true;
      try {
        final row = await AuthService.client
            .from('app_settings')
            .select('setting_value')
            .eq('setting_key', 'player_welcome')
            .maybeSingle()
            .timeout(const Duration(seconds: 4));
        final value = row?['setting_value'];
        if (value is Map) {
          enabled = value['enabled'] != false;
          final message = value['message']?.toString().trim() ?? '';
          if (message.isNotEmpty) _welcomeMessage = message;
        }
      } catch (_) {
        // Keep the built-in welcome text if the settings service is unavailable.
      }
      if (mounted && enabled && prefs.getBool(_welcomeDismissedKey) != true) {
        setState(() => _welcomeVisible = true);
      }
    } catch (_) {
      // A local preferences failure must never interrupt video playback.
    }
  }

  Future<void> _closePlaybackWelcome() async {
    final dontShowAgain = _welcomeDontShowAgain;
    if (mounted) setState(() => _welcomeVisible = false);
    if (dontShowAgain) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_welcomeDismissedKey, true);
      } catch (_) {}
    }
  }

  Future<void> _setLandscape(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    final landscapeOnly = prefs.getBool('shamtv_force_landscape') ?? false;
    final shouldUseLandscape = landscapeOnly || value;
    landscape = shouldUseLandscape;
    await SystemChrome.setPreferredOrientations(
      shouldUseLandscape
          ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
          : const [
              DeviceOrientation.portraitUp,
              DeviceOrientation.portraitDown,
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ],
    );
  }

  Map<String, String> _headersForServer([int? serverIndex, String? requestUrl]) {
    final result = serverIndex == null ? Map<String, String>.from(widget.headers) : <String, String>{};
    final index = serverIndex ?? currentServerIndex;
    if (index >= 0 && index < _runtimeServers.length) {
      final server = _runtimeServers[index];
      final rawHeaders = server['request_headers'];
      if (rawHeaders is Map) {
        for (final entry in rawHeaders.entries) {
          final key = entry.key.toString();
          final value = entry.value?.toString() ?? '';
          if (value.isNotEmpty &&
              !RegExp(r'^(host|content-length|connection|cookie|proxy-|origin|forwarded|x-forwarded-)', caseSensitive: false).hasMatch(key) &&
              !result.keys.any((existing) => existing.toLowerCase() == key.toLowerCase())) {
            result[key] = value;
          }
        }
      }
      final userAgent = valueOf(server['user_agent']).trim();
      final referer = valueOf(server['referer']).trim();
      final origin = valueOf(server['origin']).trim();
      final cookie = valueOf(server['cookie']).trim();
      if (userAgent.isNotEmpty && !result.keys.any((key) => key.toLowerCase() == 'user-agent')) {
        result['User-Agent'] = userAgent;
      }
      if (referer.isNotEmpty && !result.keys.any((key) => key.toLowerCase() == 'referer')) {
        result['Referer'] = referer;
      }
      if (origin.isNotEmpty && !result.keys.any((key) => key.toLowerCase() == 'origin')) {
        result['Origin'] = origin;
      }
      if (cookie.isNotEmpty && !result.keys.any((key) => key.toLowerCase() == 'cookie')) {
        result['Cookie'] = cookie;
      }
    }
    final requestUri = Uri.tryParse((requestUrl ?? '').trim());
    final isGoostonePhp = requestUri != null &&
        requestUri.host.toLowerCase() == 'goostone26.optikl.ink' &&
        requestUri.path.toLowerCase().endsWith('/main.php');
    if (isGoostonePhp) {
      void setIfMissing(String name, String value) {
        if (!result.keys.any((key) => key.toLowerCase() == name.toLowerCase())) {
          result[name] = value;
        }
      }
      // Reproduce the request headers already proven to work with the external player.
      setIfMissing('User-Agent',
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36');
      setIfMissing('Referer', 'https://www.w2.maziikaaaaa.shop/');
      setIfMissing('Origin', 'https://www.w2.maziikaaaaa.shop');
      setIfMissing('sec-ch-ua',
          '"Not/A)Brand";v="99", "Google Chrome";v="136", "Chromium";v="136"');
      setIfMissing('Sec-Fetch-Site', 'cross-site');
      setIfMissing('Sec-Fetch-Mode', 'cors');
      setIfMissing('Sec-Fetch-Dest', 'empty');
    }
    return result;
  }

  bool get _isDashPlayback {
    final rawUrl = _qualityMasterUrl ?? _currentPlaybackUrl ?? widget.url;
    final uri = Uri.tryParse(rawUrl);
    return uri != null && uri.path.toLowerCase().endsWith('.mpd');
  }

  void _handleDashTracks(Tracks tracks) {
    if (!mounted) return;
    if (!_isDashPlayback) {
      if (_dashQualityTracks.isNotEmpty) {
        setState(() => _dashQualityTracks = const []);
      }
      return;
    }
    final available = tracks.video.where((track) {
      final id = track.id.toLowerCase();
      return id != 'auto' && id != 'no' &&
          (track.h != null || (track.title ?? '').trim().isNotEmpty || track.bitrate != null);
    }).toList();
    setState(() => _dashQualityTracks = available);
  }

  String _dashQualityLabel(VideoTrack track) {
    if (track.h != null && track.h! > 0) return '${track.h}p';
    final title = (track.title ?? '').trim();
    if (title.isNotEmpty) return title;
    if (track.bitrate != null && track.bitrate! > 0) {
      return '${(track.bitrate! / 1000).round()} kbps';
    }
    return 'مسار ${track.id}';
  }

  Future<void> _pickDashQuality() async {
    final tracks = _dashQualityTracks;
    if (tracks.length < 2) return;
    final selected = await showModalBottomSheet<Object?>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => SafeArea(
        child: Container(
          margin: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: const Color(0xF2171717), borderRadius: BorderRadius.circular(14)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Text('جودة البث', style: TextStyle(color: AppTheme.color('player_button'), fontWeight: FontWeight.bold, fontSize: 15)),
              ),
              ListTile(
                dense: true,
                title: Text(appText('تلقائي', 'Auto', 'Otomatik'), textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white)),
                trailing: player.state.track.video.id == 'auto' ? Icon(Icons.check_circle, color: AppTheme.color('player_button')) : null,
                onTap: () => Navigator.pop(sheetContext, 'auto'),
              ),
              for (final track in tracks)
                ListTile(
                  dense: true,
                  title: Text(_dashQualityLabel(track), textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white)),
                  trailing: player.state.track.video.id == track.id ? Icon(Icons.check_circle, color: AppTheme.color('player_button')) : null,
                  onTap: () => Navigator.pop(sheetContext, track),
                ),
            ],
          ),
        ),
      ),
    );
    if (selected == null) return;
    try {
      if (selected == 'auto') {
        await player.setVideoTrack(VideoTrack.auto());
      } else if (selected is VideoTrack) {
        await player.setVideoTrack(selected);
      }
      if (mounted) setState(() {});
      _showControls();
    } catch (_) {
      _message('تعذر تغيير جودة بث DASH');
    }
  }

  Future<void> _pickQuality() async {
    if (_qualityVariants.length > 1) {
      await _pickHlsQuality();
    } else if (_dashQualityTracks.length > 1) {
      await _pickDashQuality();
    }
  }

  Future<String> _resolveDynamicChannelUrl(String rawUrl) async {
    final initialUri = Uri.tryParse(rawUrl.trim());
    if (initialUri == null || !['http', 'https'].contains(initialUri.scheme)) {
      return rawUrl;
    }
    // The PHP endpoint is the playback URL. A preliminary Dart GET can receive
    // its static poster response instead of the actual media-player request.
    if (initialUri.host.toLowerCase() == 'goostone26.optikl.ink' &&
        initialUri.path.toLowerCase().endsWith('/main.php')) {
      return rawUrl;
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    final visited = <String>{};

    bool isHttpUri(String value) {
      final uri = Uri.tryParse(value);
      return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
    }

    int candidateRank(String value) {
      final path = Uri.tryParse(value)?.path.toLowerCase() ?? '';
      if (path.endsWith('.m3u8')) return 0;
      if (path.endsWith('.mpd')) return 1;
      if (path.endsWith('.json')) return 2;
      if (path.endsWith('.php')) return 3;
      if (path.endsWith('.mp4') || path.endsWith('.ts')) return 4;
      return 5;
    }

    Future<String> inspect(Uri uri, int depth) async {
      final key = uri.toString();
      if (depth > 4 || !visited.add(key)) return key;

      final request = await client.getUrl(uri).timeout(const Duration(seconds: 12));
      for (final entry in _headersForServer().entries) {
        request.headers.set(entry.key, entry.value);
      }
      request.headers.set(HttpHeaders.acceptHeader,
          'application/vnd.apple.mpegurl, application/x-mpegURL, application/json, text/plain, text/html, */*');
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-131071');

      final response = await request.close().timeout(const Duration(seconds: 15));
      if (response.statusCode < 200 || response.statusCode >= 400) {
        await response.drain<void>();
        debugPrint('ShamTV channel resolver: HTTP ${response.statusCode} for $uri');
        return key;
      }

      var finalUri = uri;
      for (final redirect in response.redirects) {
        finalUri = finalUri.resolveUri(redirect.location);
      }
      final contentType = response.headers.contentType?.mimeType.toLowerCase() ?? '';
      final bytes = <int>[];
      final iterator = StreamIterator<List<int>>(response);
      try {
        while (bytes.length < 131072 && await iterator.moveNext()) {
          final chunk = iterator.current;
          final remaining = 131072 - bytes.length;
          bytes.addAll(chunk.length > remaining ? chunk.take(remaining) : chunk);
        }
      } finally {
        await iterator.cancel();
      }
      final body = utf8.decode(bytes, allowMalformed: true).trim();
      debugPrint('ShamTV channel resolver: ${response.statusCode} $contentType ${finalUri.path} (${bytes.length} bytes)');

      if (body.startsWith('#EXTM3U')) return finalUri.toString();

      final candidates = <String>{};
      void collect(dynamic value) {
        if (value is Map) {
          for (final entry in value.entries) {
            collect(entry.value);
          }
        } else if (value is List) {
          for (final item in value) {
            collect(item);
          }
        } else if (value is String) {
          final text = value.trim();
          if (isHttpUri(text)) {
            candidates.add(text);
          } else if (text.startsWith('/') || text.startsWith('./') || text.startsWith('../')) {
            candidates.add(finalUri.resolve(text).toString());
          }
        }
      }

      var parsedJson = false;
      try {
        collect(jsonDecode(body));
        parsedJson = true;
      } catch (_) {}

      if (!parsedJson && body.isNotEmpty) {
        final absolutePattern = RegExp(r'''https?://[^\s"'<>]+''', caseSensitive: false);
        final sourcePattern = RegExp(r'''(?:src|file|url|playlist|source)\s*[:=]\s*["']([^"']+)["']''', caseSensitive: false);
        for (final match in absolutePattern.allMatches(body)) {
          candidates.add(match.group(0)!);
        }
        for (final match in sourcePattern.allMatches(body)) {
          final value = match.group(1)!.trim();
          if (isHttpUri(value)) {
            candidates.add(value);
          } else if (value.startsWith('/')) {
            candidates.add(finalUri.resolve(value).toString());
          }
        }
        if (candidates.isEmpty && isHttpUri(body)) candidates.add(body);
      }

      if (candidates.isEmpty) return finalUri.toString();

      final ordered = candidates.toList()
        ..sort((a, b) => candidateRank(a).compareTo(candidateRank(b)));
      for (final candidate in ordered) {
        final candidateUri = Uri.tryParse(candidate);
        if (candidateUri == null || !['http', 'https'].contains(candidateUri.scheme)) continue;
        final path = candidateUri.path.toLowerCase();
        final looksLikeManifestOrMedia = RegExp(
          r'\.(m3u8|mpd|mp4|mkv|m4v|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|php|json)$',
        ).hasMatch(path);
        if (!looksLikeManifestOrMedia && depth > 0) continue;
        final resolved = await inspect(candidateUri, depth + 1);
        if (resolved.isNotEmpty) return resolved;
      }
      return finalUri.toString();
    }

    try {
      return await inspect(initialUri, 0);
    } catch (error) {
      debugPrint('ShamTV channel resolver failed: $error');
      return rawUrl;
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> _prepareChannelServerUrl(String rawUrl, int serverIndex) async {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || !{'http', 'https'}.contains(uri.scheme.toLowerCase())) {
      return null;
    }

    // First follow dynamic watch/redirect pages using the selected server's headers.
    final resolved = await _resolveDynamicChannelUrl(rawUrl.trim());
    final resolvedUri = Uri.tryParse(resolved);
    if (resolvedUri == null || !{'http', 'https'}.contains(resolvedUri.scheme.toLowerCase())) {
      return null;
    }

    final headers = _headersForServer(serverIndex, resolved);
    // Some live providers return a real HLS manifest from extensionless/PHP URLs.
    final playlist = await StreamSourceDetector.probeHlsPlaylistUrl(
      resolved,
      headers: headers,
    );
    if (playlist != null) return playlist;

    if (StreamSourceDetector.isDirectMediaUrl(resolved)) return resolved;
    return null;
  }

  Future<void> _open([String? url]) async {
    try {
      _currentPlaybackUrl = url ?? widget.url;
      if (widget.contentType == 'channel') {
        final prepared = await _prepareChannelServerUrl(_currentPlaybackUrl!, currentServerIndex);
        _currentPlaybackUrl = prepared ?? await _resolveDynamicChannelUrl(_currentPlaybackUrl!);
      }
      _qualityMasterUrl = _currentPlaybackUrl;
      _qualityMasterServerIndex = currentServerIndex;
      _selectedQualityVariant = null;
      _qualityVariants = const [];
      if (widget.contentType == 'channel') {
        try {
          final row = await AuthService.client
              .from('app_settings')
              .select('setting_value')
              .eq('setting_key', 'player_channel_fit')
              .maybeSingle()
              .timeout(const Duration(seconds: 5));
          final value = row?['setting_value'];
          final mode = value is Map ? value['mode']?.toString() : null;
          _adminChannelFitMode = mode == 'contain'
              ? 0
              : mode == 'cover'
                  ? 1
                  : mode == 'fill'
                      ? 2
                      : -1;
        } catch (_) {
          _adminChannelFitMode = -1;
        }
      }
      _preferredServerSavedForPlayback = false;
      await player.open(Media(_currentPlaybackUrl!, httpHeaders: _headersForServer(null, _currentPlaybackUrl))).timeout(const Duration(seconds: 20));
      if (widget.contentType == 'movie' || widget.contentType == 'episode') {
        await _waitForPlaybackStart();
      }
      if (!mounted) return;
      await _savePreferredServer();
      final prefs = await SharedPreferences.getInstance();
      final savedRate = prefs.getDouble('${_settingsPrefix}_rate') ?? 1.0;
      final savedFit = prefs.getInt('${_settingsPrefix}_fit') ?? (widget.contentType == 'channel' ? 2 : 0);
      if (_playbackSpeeds.contains(savedRate)) await player.setRate(savedRate);
      if (mounted) setState(() {
        videoFitMode = widget.contentType == 'channel' &&
                _adminChannelFitMode != null && _adminChannelFitMode! >= 0
            ? _adminChannelFitMode!
            : savedFit.clamp(0, 2).toInt();
        opening = false;
        error = null;
      });
      await _restorePlaybackPosition(prefs);
      await _restoreTrackPreferences(prefs);
      if (mounted) _showControls();
      unawaited(_loadHlsQualityVariants());
    } catch (e) {
      _handlePlaybackError('تعذر تشغيل هذا الرابط: $e');
    }
  }

  Map<String, String> _parseHlsAttributes(String raw) {
    final result = <String, String>{};
    final pattern = RegExp(r'([A-Z0-9-]+)=("(?:[^"]*)"|[^,]*)', caseSensitive: false);
    for (final match in pattern.allMatches(raw)) {
      result[match.group(1)!.toUpperCase()] = (match.group(2) ?? '').replaceAll('"', '').trim();
    }
    return result;
  }

  Future<void> _loadHlsQualityVariants() async {
    final masterUrl = _qualityMasterUrl ?? _currentPlaybackUrl ?? widget.url;
    final uri = Uri.tryParse(masterUrl);
    if (uri == null || !uri.hasScheme || !uri.path.toLowerCase().endsWith('.m3u8')) {
      if (mounted) setState(() => _qualityVariants = const []);
      return;
    }
    if (mounted) setState(() => _qualityLoading = true);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client.getUrl(uri).timeout(const Duration(seconds: 8));
      for (final entry in _headersForServer().entries) {
        request.headers.set(entry.key, entry.value);
      }
      request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.apple.mpegurl,application/x-mpegURL,*/*');
      final response = await request.close().timeout(const Duration(seconds: 8));
      if (response.statusCode < 200 || response.statusCode >= 300 ||
          response.contentLength > 2 * 1024 * 1024) return;
      final baseUri = response.redirects.isNotEmpty ? response.redirects.last.location : uri;
      final body = await response.transform(utf8.decoder).join();
      if (body.length > 2 * 1024 * 1024) return;
      final variants = <_HlsQualityVariant>[];
      Map<String, String>? pending;
      for (final rawLine in body.split(RegExp(r'\r?\n'))) {
        final line = rawLine.trim();
        if (line.isEmpty) continue;
        if (line.startsWith('#EXT-X-STREAM-INF:')) {
          pending = _parseHlsAttributes(line.substring('#EXT-X-STREAM-INF:'.length));
          continue;
        }
        if (pending == null || line.startsWith('#')) continue;
        var variantUri = baseUri.resolve(line);
        if (!{'http', 'https'}.contains(variantUri.scheme)) { pending = null; continue; }
        if (variantUri.host == baseUri.host && !variantUri.hasQuery && baseUri.hasQuery) {
          variantUri = variantUri.replace(queryParameters: baseUri.queryParameters);
        }
        final resolution = pending['RESOLUTION'] ?? '';
        final height = int.tryParse(resolution.split('x').last);
        final bandwidth = int.tryParse(pending['AVERAGE-BANDWIDTH'] ?? pending['BANDWIDTH'] ?? '');
        final label = height != null ? '${height}p' :
            bandwidth != null ? '${(bandwidth / 1000000).toStringAsFixed(1)} Mbps' :
            'جودة ${variants.length + 1}';
        variants.add(_HlsQualityVariant(label: label, url: variantUri.toString(), height: height, bandwidth: bandwidth));
        pending = null;
      }
      final unique = <String, _HlsQualityVariant>{};
      for (final variant in variants) {
        final key = variant.height != null ? 'h:${variant.height}' :
            variant.bandwidth != null ? 'b:${variant.bandwidth}' : variant.url;
        unique.putIfAbsent(key, () => variant);
      }
      final result = unique.values.toList();
      final currentSourceId = currentServerIndex >= 0 && currentServerIndex < _runtimeServers.length
          ? valueOf(_runtimeServers[currentServerIndex]['source_id']).trim()
          : '';
      if (currentSourceId.isNotEmpty) {
        final sourceVariants = <_HlsQualityVariant>[];
        for (int index = 0; index < _runtimeServers.length; index++) {
          final server = _runtimeServers[index];
          if (valueOf(server['source_id']).trim() != currentSourceId) continue;
          final streamUrl = valueOf(server['stream_url']).trim();
          if (!StreamSourceDetector.isDirectMediaUrl(streamUrl)) continue;
          final rawName = valueOf(server['server_name']).toUpperCase();
          final match = RegExp(r'\b(8K|4K|FHD|HD|SD|[0-9]{3,4}P)\b').firstMatch(rawName);
          if (match == null) continue;
          final rawQuality = match.group(1)!;
          final height = rawQuality == '8K' ? 4320 :
              rawQuality == '4K' ? 2160 :
              rawQuality == 'FHD' ? 1080 :
              rawQuality == 'HD' ? 720 :
              rawQuality == 'SD' ? 480 :
              int.tryParse(rawQuality.replaceAll('P', ''));
          if (height == null) continue;
          final label = '${height}p';
          if (!result.any((item) => item.label == label)) {
            sourceVariants.add(_HlsQualityVariant(
              label: label, url: streamUrl, height: height, serverIndex: index,
            ));
          }
        }
        final allQualityLabels = <String>{
          ...result.map((item) => item.label),
          ...sourceVariants.map((item) => item.label),
        };
        if (allQualityLabels.length > 1) {
          if (result.isEmpty) {
            for (final candidate in sourceVariants) {
              if (candidate.serverIndex == currentServerIndex) {
                if (mounted) setState(() => _selectedQualityVariant = candidate);
                break;
              }
            }
          }
          result.addAll(sourceVariants);
        }
      }
      final ordered = result..sort((a, b) {
        final byHeight = (b.height ?? 0).compareTo(a.height ?? 0);
        return byHeight != 0 ? byHeight : (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0);
      });
      if (mounted) setState(() => _qualityVariants = ordered);
    } catch (_) {
      if (mounted) setState(() => _qualityVariants = const []);
    } finally {
      client.close(force: true);
      if (mounted) setState(() => _qualityLoading = false);
    }
  }

  Future<void> _changeHlsQuality(_HlsQualityVariant? variant) async {
    final targetUrl = variant?.url ?? _qualityMasterUrl ?? widget.url;
    final targetServerIndex = variant?.serverIndex ?? _qualityMasterServerIndex;
    final previousUrl = _currentPlaybackUrl ?? widget.url;
    final previousServerIndex = currentServerIndex;
    final previousVariant = _selectedQualityVariant;
    if (targetUrl == previousUrl && targetServerIndex == previousServerIndex) {
      if (mounted) setState(() => _selectedQualityVariant = variant);
      return;
    }
    final savedPosition = player.state.position;
    if (mounted) setState(() {
      opening = true;
      _selectedQualityVariant = variant;
      if (targetServerIndex >= 0 && targetServerIndex < _runtimeServers.length) {
        currentServerIndex = targetServerIndex;
      }
    });
    try {
      final headers = targetServerIndex >= 0 && targetServerIndex < _runtimeServers.length
          ? _headersForServer(targetServerIndex) : _headersForServer();
      await player.open(Media(targetUrl, httpHeaders: headers)).timeout(const Duration(seconds: 20));
      _currentPlaybackUrl = targetUrl;
      await _savePreferredServer();
      for (int attempt = 0; attempt < 8 && player.state.duration <= Duration.zero; attempt++) {
        await Future.delayed(const Duration(milliseconds: 250));
      }
      final duration = player.state.duration;
      if (savedPosition > Duration.zero && duration > Duration.zero &&
          savedPosition < duration - const Duration(seconds: 3)) await player.seek(savedPosition);
      if (mounted) setState(() => opening = false);
      _showControls();
    } catch (_) {
      _currentPlaybackUrl = previousUrl;
      if (mounted) setState(() {
        currentServerIndex = previousServerIndex;
        _selectedQualityVariant = previousVariant;
      });
      try {
        final headers = previousServerIndex >= 0 && previousServerIndex < _runtimeServers.length
            ? _headersForServer(previousServerIndex) : _headersForServer();
        await player.open(Media(previousUrl, httpHeaders: headers)).timeout(const Duration(seconds: 20));
      } catch (_) {}
      if (mounted) setState(() => opening = false);
      _message('تعذر تغيير جودة البث');
    }
  }

  Future<void> _pickHlsQuality() async {
    if (_qualityVariants.length < 2 || _qualityLoading) return;
    final selected = await showModalBottomSheet<Object?>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => SafeArea(
        child: Container(
          margin: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: const Color(0xF2171717), borderRadius: BorderRadius.circular(14)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Text('جودة البث', style: TextStyle(color: AppTheme.color('player_button'), fontWeight: FontWeight.bold, fontSize: 15)),
              ),
              ListTile(
                dense: true,
                title: Text(appText('افتراضي المصدر', 'Source default', 'Kaynak varsayılanı'),
                  textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
                trailing: _selectedQualityVariant == null ? Icon(Icons.check_circle, color: AppTheme.color('player_button')) : null,
                onTap: () => Navigator.pop(sheetContext, 'auto'),
              ),
              for (final quality in _qualityVariants)
                ListTile(
                  dense: true,
                  title: Text(quality.label, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
                  trailing: _selectedQualityVariant?.url == quality.url ? Icon(Icons.check_circle, color: AppTheme.color('player_button')) : null,
                  onTap: () => Navigator.pop(sheetContext, quality),
                ),
            ],
          ),
        ),
      ),
    );
    if (selected == null) return;
    if (selected == 'auto') {
      await _changeHlsQuality(null);
      return;
    }
    if (selected is _HlsQualityVariant) await _changeHlsQuality(selected);
  }

  Future<void> _savePreferredServer() async {
    if (_runtimeServers.isEmpty || currentServerIndex < 0 || currentServerIndex >= _runtimeServers.length || widget.progressKey.isEmpty) return;
    final server = _runtimeServers[currentServerIndex];
    final key = valueOf(server['id'] ?? server['server_name']);
    if (key.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('shamtv_preferred_server_${widget.progressKey}', key);
    _preferredServerSavedForPlayback = true;
  }

  Future<void> _restorePlaybackPosition(SharedPreferences prefs) async {
    final savedMs = prefs.getInt('${_settingsPrefix}_position') ?? 0;
    var duration = player.state.duration;
    for (int attempt = 0; attempt < 8 && duration <= Duration.zero; attempt++) {
      await Future.delayed(const Duration(milliseconds: 250));
      duration = player.state.duration;
    }
    if (savedMs > 10000 && duration > Duration.zero &&
        savedMs < duration.inMilliseconds - 15000) {
      await player.seek(Duration(milliseconds: savedMs));
      if (mounted) {
        _message('تم استكمال المشاهدة من مكان التوقف');
      }
    }
  }

  Future<void> _restoreTrackPreferences(SharedPreferences prefs) async {
    final audioId = prefs.getString('${_settingsPrefix}_audio');
    final subtitleId = prefs.getString('${_settingsPrefix}_subtitle');
    final externalSubtitle = prefs.getString('${_settingsPrefix}_external_subtitle');
    var restoredExternalSubtitle = false;
    if (externalSubtitle != null && externalSubtitle.trim().isNotEmpty) {
      final externalUri = Uri.tryParse(externalSubtitle);
      final isRemote = externalUri != null &&
          (externalUri.scheme == 'http' || externalUri.scheme == 'https');
      if (isRemote || await File(externalSubtitle).exists()) {
        final subtitleName = isRemote && externalUri!.pathSegments.isNotEmpty
            ? externalUri.pathSegments.last
            : externalSubtitle.split(Platform.pathSeparator).last;
        await player.setSubtitleTrack(
          SubtitleTrack.uri(externalSubtitle, title: subtitleName),
        );
        restoredExternalSubtitle = true;
      } else {
        await prefs.remove('${_settingsPrefix}_external_subtitle');
      }
    }
    if (audioId != null) {
      for (final track in player.state.tracks.audio) {
        if (track.id.toString() == audioId) {
          await player.setAudioTrack(track);
          break;
        }
      }
    }
    if (subtitleId != null && !restoredExternalSubtitle) {
      if (subtitleId == 'no') {
        await player.setSubtitleTrack(SubtitleTrack.no());
      } else {
        for (final track in player.state.tracks.subtitle) {
          if (track.id.toString() == subtitleId) {
            await player.setSubtitleTrack(track);
            break;
          }
        }
      }
    }
  }

  Future<void> _saveProgressAtPosition(Duration position) async {
    if (position > Duration.zero && !_preferredServerSavedForPlayback) {
      _preferredServerSavedForPlayback = true;
      unawaited(_savePreferredServer());
    }
    if (position > Duration.zero && mounted && (opening || error != null || loadingMessage != null)) {
      setState(() {
        opening = false;
        loadingMessage = null;
        error = null;
      });
    }
    if (position.inSeconds < 1 || position.inSeconds - _lastSavedSecond < 5) return;
    _lastSavedSecond = position.inSeconds;
    final duration = player.state.duration;
    if (duration <= Duration.zero) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('${_settingsPrefix}_position', position.inMilliseconds);
    if (widget.progressKey.isNotEmpty) await ShamTVLocalStore.updateProgress(widget.progressKey, position.inMilliseconds);
  }

  Future<void> _savePlayerSetting(String key, Object value) async {
    final prefs = await SharedPreferences.getInstance();
    if (value is int) await prefs.setInt('${_settingsPrefix}_$key', value);
    if (value is double) await prefs.setDouble('${_settingsPrefix}_$key', value);
    if (value is String) await prefs.setString('${_settingsPrefix}_$key', value);
  }

  Future<void> _playAdjacentEpisode(int targetIndex) async {
    if (targetIndex < 0 || targetIndex >= widget.episodeQueue.length || !mounted) return;
    final episode = widget.episodeQueue[targetIndex];
    final id = valueOf(episode['id']).trim();
    if (id.isEmpty) return;
    final number = valueOf(episode['episode_number'], '${targetIndex + 1}');
    final title = valueOf(episode['title'], 'الحلقة $number');
    setState(() { opening = true; controlsVisible = false; error = null; });
    try {
      final savedServers = await SupabaseService.getPlaybackServers(contentType: 'episode', contentId: id);
      if (!mounted) return;
      // Keep the next episode ready immediately from its cached servers.
      // Source refresh runs in the background and failover can request fresh
      // candidates if every cached server fails.
      unawaited(refreshManagedPlaybackSource(
        contentType: 'episode',
        contentId: id,
        failedServerId: savedServers.isNotEmpty ? valueOf(savedServers.first['id']).trim() : '',
        rotateOnly: true,
      ).then<void>((_) {}));
      final servers = savedServers;
      final directServers = servers.where((server) =>
        StreamSourceDetector.isDirectMediaUrl(valueOf(server['stream_url']).trim())).toList();
      final nonDirectServers = servers.where((server) =>
        !StreamSourceDetector.isDirectMediaUrl(valueOf(server['stream_url']).trim())).toList();
      // Prefer a direct URL for the first attempt, but keep every player-page
      // server in the session so it remains selectable as a fallback.
      final orderedServers = [...directServers, ...nonDirectServers];
      final url = orderedServers.isNotEmpty
          ? valueOf(orderedServers.first['stream_url'])
          : valueOf(episode['stream_url']);
      if (url.isEmpty) { setState(() { opening = false; controlsVisible = true; }); return; }
      await Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => ShamTVPlayerPage(
        url: url, title: title, servers: orderedServers, progressKey: 'episode-$id',
        contentType: 'episode', contentId: id,
        episodeQueue: widget.episodeQueue, episodeIndex: targetIndex,
      )));
    } catch (_) {
      if (mounted) setState(() { opening = false; controlsVisible = true; });
    }
  }


  Future<void> _addLivePackageFromPlayer() async {
    if (!AuthService.isAdmin) return;
    final name = await _askLiveText('اسم الباقة الجديدة', '');
    if (name == null || name.trim().isEmpty || !mounted) return;
    try {
      final nextOrder = _livePackages.isEmpty ? 0 : _livePackages.map((p) => (p['sort_order'] as num?)?.toInt() ?? 0).reduce((a,b) => a > b ? a : b) + 1;
      final row = await AuthService.client.from('content_packages').insert({'name': name.trim(), 'content_type': 'channel', 'sort_order': nextOrder}).select('id,name,sort_order').single();
      final package = Map<String,dynamic>.from(row);
      if (!mounted) return;
      setState(() { _livePackages.add(package); _livePackageChannels[valueOf(package['id'])] = []; _selectedLivePackageId = valueOf(package['id']); _liveChannelQueue = []; _currentChannelIndex = -1; });
      _message('تمت إضافة الباقة');
    } catch(e) { _message('تعذرت إضافة الباقة: $e'); }
  }

  Future<void> _addLiveChannelFromPlayer() async {
    if (!AuthService.isAdmin) return;
    if (_livePackages.isEmpty) { _message('أضف باقة أولاً'); return; }
    final nameController = TextEditingController(), urlController = TextEditingController();
    var packageId = _livePackages.any((p) => valueOf(p['id']) == _selectedLivePackageId) ? _selectedLivePackageId : valueOf(_livePackages.first['id']);
    final result = await showDialog<Map<String,String>>(context: context, builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) => AlertDialog(
        backgroundColor: AppTheme.color('player_panel'), title: const Text('إضافة قناة جديدة', style: TextStyle(color: Colors.white)),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: nameController, style: const TextStyle(color: Colors.white), decoration: const InputDecoration(labelText: 'اسم القناة')),
          TextField(controller: urlController, style: const TextStyle(color: Colors.white), keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'رابط البث')),
          DropdownButtonFormField<String>(value: packageId, dropdownColor: AppTheme.color('player_channelBackground'), decoration: const InputDecoration(labelText: 'الباقة'),
            items: _livePackages.map((p) => DropdownMenuItem(value: valueOf(p['id']), child: Text(valueOf(p['name']), style: const TextStyle(color: Colors.white)))).toList(),
            onChanged: (v) { if (v != null) setDialogState(() => packageId = v); }),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
          FilledButton(onPressed: () { final n=nameController.text.trim(), u=urlController.text.trim(); if(n.isEmpty || Uri.tryParse(u)?.hasScheme != true) return; Navigator.pop(dialogContext, {'name':n,'url':u,'packageId':packageId}); }, child: const Text('إضافة')),
        ],
      ),
    ));
    nameController.dispose(); urlController.dispose();
    if (result == null || !mounted) return;
    try {
      final row = await AuthService.client.from('channels').insert({'name':result['name'],'stream_url':result['url'],'is_live':true,'is_published':true}).select().single();
      final channel = Map<String,dynamic>.from(row), targetId = result['packageId']!;
      final current = _livePackageChannels[targetId] ?? <Map<String,dynamic>>[];
      await AuthService.client.from('content_package_items').insert({'content_type':'channel','package_id':targetId,'content_id':channel['id'],'sort_order':current.length});
      await AuthService.client.from('playback_servers').insert({'channel_id':channel['id'],'server_name':'السيرفر 1','stream_url':result['url'],'sort_order':0,'is_active':true,'request_headers':<String,dynamic>{}});
      if (!mounted) return;
      setState(() { _livePackageChannels[targetId] = [...current,channel]; if (_selectedLivePackageId == targetId) _liveChannelQueue = List<Map<String,dynamic>>.from(_livePackageChannels[targetId]!); });
      _message('تمت إضافة القناة إلى الباقة المحددة');
    } catch(e) { _message('تعذرت إضافة القناة: $e'); }
  }

  Future<String?> _askLiveText(String title, String initial) async {
    final c = TextEditingController(text: initial);
    final result = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
      backgroundColor: AppTheme.color('player_panel'),
      title: Text(title, style: const TextStyle(color: Colors.white)),
      content: TextField(controller: c, autofocus: true, style: const TextStyle(color: Colors.white)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
        TextButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('حفظ')),
      ],
    ));
    c.dispose();
    return result;
  }

  Future<void> _mergeLiveChannelIntoExisting(
    Map<String, dynamic> sourceChannel,
    Map<String, dynamic> targetChannel,
  ) async {
    final sourceId = valueOf(sourceChannel['id']);
    final targetId = valueOf(targetChannel['id']);
    final sourceServers = await AuthService.client
        .from('playback_servers')
        .select('id')
        .eq('channel_id', sourceId);
    if (sourceServers.isEmpty) {
      final fallbackUrl = valueOf(sourceChannel['stream_url']).trim();
      if (fallbackUrl.isNotEmpty) {
        final targetServers = await AuthService.client
            .from('playback_servers')
            .select('sort_order')
            .eq('channel_id', targetId)
            .order('sort_order', ascending: false)
            .limit(1);
        final nextOrder = targetServers.isEmpty
            ? 0
            : ((targetServers.first['sort_order'] as num?)?.toInt() ?? 0) + 1;
        await AuthService.client.from('playback_servers').insert({
          'channel_id': targetId,
          'server_name': 'سيرفر مدمج',
          'stream_url': fallbackUrl,
          'sort_order': nextOrder,
          'is_active': true,
          'request_headers': <String, dynamic>{},
        });
      }
    } else {
      await AuthService.client.from('playback_servers')
          .update({'channel_id': targetId}).eq('channel_id', sourceId);
    }
    final oldLinks = await AuthService.client.from('content_package_items')
        .select('package_id,sort_order')
        .eq('content_type', 'channel').eq('content_id', sourceId);
    for (final raw in oldLinks) {
      final link = Map<String, dynamic>.from(raw);
      final packageId = valueOf(link['package_id']);
      final existingLink = await AuthService.client.from('content_package_items')
          .select('id').eq('content_type', 'channel')
          .eq('package_id', packageId).eq('content_id', targetId).maybeSingle();
      if (existingLink == null) {
        await AuthService.client.from('content_package_items').insert({
          'content_type': 'channel',
          'package_id': packageId,
          'content_id': targetId,
          'sort_order': link['sort_order'] ?? 0,
        });
      }
    }
    await AuthService.client.from('content_package_items').delete()
        .eq('content_type', 'channel').eq('content_id', sourceId);
    await AuthService.client.from('channels').update({'is_published': false}).eq('id', sourceId);
    for (final packageChannels in _livePackageChannels.values) {
      final hadSource = packageChannels.any((item) => valueOf(item['id']) == sourceId);
      packageChannels.removeWhere((item) => valueOf(item['id']) == sourceId);
      if (hadSource && !packageChannels.any((item) => valueOf(item['id']) == targetId)) {
        packageChannels.add(Map<String, dynamic>.from(targetChannel));
      }
    }
    if (mounted) {
      setState(() {
        _liveChannelQueue.removeWhere((item) => valueOf(item['id']) == sourceId);
        _favoriteLiveChannelIds.remove(sourceId);
        _currentChannelIndex = _liveChannelQueue.indexWhere(
          (item) => valueOf(item['id']) == _currentChannelId,
        );
      });
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_liveFavoritesKey, _favoriteLiveChannelIds.toList());
  }

  Future<void> _manageLiveChannelServers(Map<String, dynamic> channel) async {
    if (!AuthService.isAdmin) return;
    final channelId = valueOf(channel['id']).trim();
    if (channelId.isEmpty) return;
    List<Map<String, dynamic>> servers = [];
    Future<void> load() async {
      final rows = await AuthService.client.from('playback_servers').select('id,server_name,stream_url,sort_order,is_active').eq('channel_id', channelId).order('sort_order');
      servers = rows.map((r) => Map<String, dynamic>.from(r)).toList();
    }
    try { await load(); } catch (e) { _message('تعذر تحميل السيرفرات: ' + e.toString()); return; }
    if (!mounted) return;
    await showDialog<void>(context: context, builder: (ctx) => StatefulBuilder(
      builder: (ctx, refresh) => Directionality(textDirection: TextDirection.rtl, child: AlertDialog(
        backgroundColor: AppTheme.color('player_serverBackground'),
        title: Text('سيرفرات ' + valueOf(channel['name']), style: TextStyle(color: AppTheme.color('player_button'))),
        content: SizedBox(width: 560, height: 440, child: servers.isEmpty
          ? const Center(child: Text('لا توجد سيرفرات محفوظة', style: TextStyle(color: Colors.white70)))
          : ListView.builder(itemCount: servers.length, itemBuilder: (ctx, i) {
              final server = servers[i];
              return ListTile(dense: true,
                title: Text(valueOf(server['server_name']), style: TextStyle(color: AppTheme.color('player_serverText'))),
                subtitle: Text(valueOf(server['stream_url']), maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppTheme.color('player_secondaryText'), fontSize: 11)),
                trailing: Wrap(spacing: 0, children: [
                  IconButton(tooltip: 'تعديل', icon: Icon(Icons.edit, color: AppTheme.color('player_button')), onPressed: () async {
                    final saved = await _editLiveChannelServer(channelId, existing: server);
                    if (saved != null) refresh(() { servers[i] = saved; servers.sort((a,b) => ((a['sort_order'] as num?)?.toInt() ?? 0).compareTo((b['sort_order'] as num?)?.toInt() ?? 0)); });
                  }),
                  IconButton(tooltip: 'حذف', icon: const Icon(Icons.delete_outline, color: Colors.redAccent), onPressed: () async {
                    final yes = await showDialog<bool>(context: ctx, builder: (d) => AlertDialog(
                      backgroundColor: AppTheme.color('player_serverBackground'), title: const Text('حذف السيرفر؟'),
                      actions: [TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')), TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('حذف'))]));
                    if (yes != true) return;
                    try { await AuthService.client.from('playback_servers').delete().eq('id', valueOf(server['id'])).eq('channel_id', channelId); refresh(() => servers.removeWhere((s) => valueOf(s['id']) == valueOf(server['id']))); }
                    catch (e) { _message('تعذر حذف السيرفر: ' + e.toString()); }
                  }),
                ]),
              );
            })),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إغلاق')),
          FilledButton.icon(onPressed: () async {
            final saved = await _editLiveChannelServer(channelId);
            if (saved != null) refresh(() { servers.add(saved); servers.sort((a,b) => ((a['sort_order'] as num?)?.toInt() ?? 0).compareTo((b['sort_order'] as num?)?.toInt() ?? 0)); });
          }, icon: Icon(Icons.add, color: AppTheme.color('player_text')), label: const Text('إضافة سيرفر'), style: FilledButton.styleFrom(backgroundColor: AppTheme.color('player_button'), foregroundColor: AppTheme.color('player_text'))),
        ],
      )),
    ));
    if (_currentChannelId == channelId && mounted) {
      try {
        final rows = await AuthService.client.from('playback_servers').select('id,server_name,stream_url,sort_order,is_active,request_headers').eq('channel_id', channelId).eq('is_active', true).order('sort_order');
        final oldId = _runtimeServers.isNotEmpty && currentServerIndex < _runtimeServers.length ? valueOf(_runtimeServers[currentServerIndex]['id']) : '';
        final fresh = rows.map((r) => Map<String, dynamic>.from(r)).toList();
        if (fresh.isNotEmpty) setState(() { _runtimeServers = fresh; final found = fresh.indexWhere((s) => valueOf(s['id']) == oldId); currentServerIndex = found < 0 ? 0 : found; });
      } catch (e) { _message('تعذر تحديث أزرار السيرفرات: ' + e.toString()); }
    }
  }

  Future<Map<String, dynamic>?> _editLiveChannelServer(String channelId, {Map<String, dynamic>? existing}) async {
    final name = TextEditingController(text: valueOf(existing?['server_name']));
    final url = TextEditingController(text: valueOf(existing?['stream_url']));
    final order = TextEditingController(text: valueOf(existing?['sort_order'], '0'));
    var active = existing?['is_active'] != false;
    final data = await showDialog<Map<String, dynamic>>(context: context, builder: (d) => StatefulBuilder(
      builder: (d, refresh) => Directionality(textDirection: TextDirection.rtl, child: AlertDialog(
        backgroundColor: AppTheme.color('player_serverBackground'),
        title: Text(existing == null ? 'إضافة سيرفر' : 'تعديل السيرفر', style: TextStyle(color: AppTheme.color('player_button'))),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: name, decoration: const InputDecoration(labelText: 'اسم السيرفر')),
          TextField(controller: url, keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'رابط التشغيل')),
          TextField(controller: order, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'ترتيب السيرفر')),
          SwitchListTile(value: active, title: const Text('السيرفر فعال'), onChanged: (v) => refresh(() => active = v)),
        ])),
        actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
          FilledButton(onPressed: () {
            final raw = url.text.trim();
            if (raw.isEmpty || Uri.tryParse(raw)?.hasScheme != true) { _message('أدخل رابطاً صحيحاً'); return; }
            Navigator.pop(d, {'server_name': name.text.trim().isEmpty ? 'السيرفر' : name.text.trim(),
              'stream_url': raw.replaceFirst(RegExp(r'[.]mp4#$', caseSensitive: false), '.mp4'),
              'sort_order': int.tryParse(order.text.trim()) ?? 0, 'is_active': active});
          }, child: const Text('حفظ'))],
      )),
    ));
    name.dispose(); url.dispose(); order.dispose();
    if (data == null) return null;
    try {
      if (existing == null) {
        final rows = await AuthService.client.from('playback_servers').insert({...data, 'channel_id': channelId, 'request_headers': <String, dynamic>{}}).select('id,server_name,stream_url,sort_order,is_active');
        return rows.isEmpty ? null : Map<String, dynamic>.from(rows.first);
      }
      final rows = await AuthService.client.from('playback_servers').update(data).eq('id', valueOf(existing['id'])).eq('channel_id', channelId).select('id,server_name,stream_url,sort_order,is_active');
      return rows.isEmpty ? null : Map<String, dynamic>.from(rows.first);
    } catch (e) { _message('تعذر حفظ السيرفر: ' + e.toString()); return null; }
  }
  Future<void> _showLiveChannelActions(int index) async {
    if (!AuthService.isAdmin || index < 0 || index >= _liveChannelQueue.length) return;
    final channel = _liveChannelQueue[index];
    final action = await showModalBottomSheet<String>(context: context, backgroundColor: AppTheme.color('player_panel'),
      builder: (ctx) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(leading: Icon(Icons.dns_rounded, color: AppTheme.color('player_button')), title: const Text('إدارة سيرفرات القناة', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'servers')),
        ListTile(title: const Text('تغيير اسم القناة', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'rename')),
        ListTile(title: const Text('نقل إلى باقة أخرى', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'move')),
        ListTile(title: const Text('رفع القناة للأعلى', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'up')),
        ListTile(title: const Text('تنزيل القناة للأسفل', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'down')),
        ListTile(leading: Icon(_hiddenLiveChannelIds.contains(valueOf(channel['id'])) ? Icons.visibility_rounded : Icons.visibility_off_rounded, color: AppTheme.color('player_button')), title: Text(_hiddenLiveChannelIds.contains(valueOf(channel['id'])) ? 'إظهار القناة للمستخدمين' : 'إخفاء القناة عن المستخدمين', style: const TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx, 'toggle_hidden')),
      ])));
    if (action == null || !mounted) return;
    final id = valueOf(channel['id']);
    try {
      if (action == 'servers') {
        await _manageLiveChannelServers(channel);
        return;
      } else if (action == 'toggle_hidden') {
        await _toggleLiveChannelHidden(channel);
        return;
      } else if (action == 'rename') {
        final name = await _askLiveText('اسم القناة', valueOf(channel['name']));
        if (name == null || name.isEmpty) return;
        final duplicate = await AuthService.client.from('channels')
            .select('id,name,stream_url,logo_url,category,is_live,is_published')
            .eq('name', name).neq('id', id).limit(1).maybeSingle();
        if (duplicate != null) {
          final choice = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: AppTheme.color('player_panel'),
              title: const Text('الاسم موجود مسبقاً', style: TextStyle(color: Colors.white)),
              content: Text('توجد قناة باسم «$name». كيف تريد المتابعة؟',
                  style: const TextStyle(color: Colors.white70)),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, 'separate'),
                    child: const Text('إبقاء قناة مستقلة')),
                ElevatedButton(onPressed: () => Navigator.pop(ctx, 'merge'),
                    child: const Text('دمج كسيرفر إضافي')),
              ],
            ),
          );
          if (choice == null) return;
          if (choice == 'merge') {
            await _mergeLiveChannelIntoExisting(channel, Map<String, dynamic>.from(duplicate));
            _message('تم دمج روابط القناة مع القناة الموجودة');
            return;
          }
        }
        await AuthService.client.from('channels').update({'name': name}).eq('id', id);
        channel['name'] = name;
        for (final packageChannels in _livePackageChannels.values) {
          for (final item in packageChannels) {
            if (valueOf(item['id']) == id) item['name'] = name;
          }
        }
        if (_currentChannelId == id) _currentChannelTitle = name;
      } else if (action == 'move') {
        final targets = _livePackages.where((p) => valueOf(p['id']) != _selectedLivePackageId).toList();
        if (targets.isEmpty) { _message('لا توجد باقات أخرى'); return; }
        final target = await showDialog<Map<String,dynamic>>(context: context, builder: (ctx) => SimpleDialog(
          backgroundColor: AppTheme.color('player_panel'), title: const Text('اختر الباقة', style: TextStyle(color: Colors.white)),
          children: targets.map((p) => SimpleDialogOption(onPressed: () => Navigator.pop(ctx,p),
            child: Text(valueOf(p['name']), style: const TextStyle(color: Colors.white)))).toList()));
        if (target == null) return;
        final targetId = valueOf(target['id']);
        final targetChannels = _livePackageChannels[targetId] ?? <Map<String,dynamic>>[];
        if (targetChannels.any((c) => valueOf(c['id']) == id)) { _message('القناة موجودة في الباقة مسبقاً'); return; }
        await AuthService.client.from('content_package_items').delete()
          .eq('content_type','channel').eq('package_id',_selectedLivePackageId).eq('content_id',id);
        await AuthService.client.from('content_package_items').insert({
          'content_type':'channel','package_id':targetId,'content_id':id,'sort_order':targetChannels.length,
        });
        _livePackageChannels[_selectedLivePackageId]?.removeWhere((c) => valueOf(c['id']) == id);
        _livePackageChannels.putIfAbsent(targetId, () => <Map<String,dynamic>>[]).add(Map<String,dynamic>.from(channel));
        if (mounted) setState(() {
          _liveChannelQueue.removeWhere((c) => valueOf(c['id']) == id);
          if (_currentChannelId == id) {
            _currentChannelIndex = -1;
          } else if (_currentChannelIndex > index) {
            _currentChannelIndex--;
          }
        });
        _message('تم نقل القناة مع الحفاظ على روابط السيرفرات');
        return;
      } else {
        final next = action == 'up' ? index - 1 : index + 1;
        if (next < 0 || next >= _liveChannelQueue.length) return;

        // Re-read the package links as the single source of truth, then save a
        // compact, unique order so equal sort_order values cannot reorder by id.
        final rows = await AuthService.client
            .from('content_package_items')
            .select('id,content_id,sort_order')
            .eq('content_type', 'channel')
            .eq('package_id', _selectedLivePackageId)
            .order('sort_order')
            .order('id');
        final orderedLinks = rows
            .map((row) => Map<String, dynamic>.from(row))
            .toList();
        final from = orderedLinks.indexWhere((row) => valueOf(row['content_id']) == id);
        final toId = valueOf(_liveChannelQueue[next]['id']);
        final to = orderedLinks.indexWhere((row) => valueOf(row['content_id']) == toId);
        if (from < 0 || to < 0) throw StateError('تعذر تحديد ترتيب القنوات داخل الباقة');
        final moved = orderedLinks.removeAt(from);
        orderedLinks.insert(to, moved);

        for (var orderIndex = 0; orderIndex < orderedLinks.length; orderIndex++) {
          final saved = await AuthService.client
              .from('content_package_items')
              .update({'sort_order': orderIndex})
              .eq('id', valueOf(orderedLinks[orderIndex]['id']))
              .select('id,sort_order');
          if (saved.length != 1 ||
              (saved.first['sort_order'] as num?)?.toInt() != orderIndex) {
            throw StateError('لم يتم حفظ ترتيب القناة رقم ${orderIndex + 1}');
          }
        }

        final verifiedRows = await AuthService.client
            .from('content_package_items')
            .select('content_id,sort_order')
            .eq('content_type', 'channel')
            .eq('package_id', _selectedLivePackageId)
            .order('sort_order')
            .order('id');
        final verifiedIds = verifiedRows.map((row) => valueOf(row['content_id'])).toList();
        final expectedIds = orderedLinks.map((row) => valueOf(row['content_id'])).toList();
        if (verifiedIds.length != expectedIds.length ||
            List.generate(verifiedIds.length, (i) => verifiedIds[i] == expectedIds[i]).contains(false)) {
          throw StateError('ترتيب الباقة المحفوظ لا يطابق الترتيب المطلوب');
        }

        final channelById = <String, Map<String, dynamic>>{
          for (final item in (_livePackageChannels[_selectedLivePackageId] ?? _liveChannelQueue))
            valueOf(item['id']): Map<String, dynamic>.from(item),
        };
        final orderedChannels = expectedIds
            .where(channelById.containsKey)
            .map((channelId) => channelById[channelId]!)
            .toList();
        if (mounted) {
          setState(() {
            _liveChannelQueue = orderedChannels;
            _livePackageChannels[_selectedLivePackageId] = orderedChannels;
          });
        }
        _message('تم حفظ ترتيب الباقة والتحقق منه'); 
        return;
      }
      if (mounted) setState(() {});
      _message('تم حفظ تعديل القناة');
    } catch (e) { _message('تعذر تعديل القناة: $e'); }
  }

  Future<void> _showLivePackageActions(Map<String,dynamic> package) async {
    if (!AuthService.isAdmin) return;
    final action = await showModalBottomSheet<String>(context: context, backgroundColor: AppTheme.color('player_panel'),
      builder: (ctx) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(title: const Text('تغيير اسم الباقة', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx,'rename')),
        ListTile(title: const Text('رفع الباقة للأعلى', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx,'up')),
        ListTile(title: const Text('تنزيل الباقة للأسفل', style: TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx,'down')),
        ListTile(leading: Icon(_hiddenLivePackageIds.contains(valueOf(package['id'])) ? Icons.visibility_rounded : Icons.visibility_off_rounded, color: AppTheme.color('player_button')), title: Text(_hiddenLivePackageIds.contains(valueOf(package['id'])) ? 'إظهار الباقة للمستخدمين' : 'إخفاء الباقة عن المستخدمين', style: const TextStyle(color: Colors.white)), onTap: () => Navigator.pop(ctx,'toggle_hidden')),
      ])));
    if (action == null || !mounted) return;
    final id = valueOf(package['id']);
    try {
      if (action == 'toggle_hidden') {
        await _toggleLivePackageHidden(package);
        return;
      } else if (action == 'rename') {
        final name = await _askLiveText('اسم الباقة', valueOf(package['name']));
        if (name == null || name.isEmpty) return;
        await AuthService.client.from('content_packages').update({'name':name}).eq('id',id);
        package['name'] = name;
      } else {
        final current = _livePackages.indexWhere((p) => valueOf(p['id']) == id);
        final next = action == 'up' ? current - 1 : current + 1;
        if (current < 0 || next < 0 || next >= _livePackages.length) return;
        final other = _livePackages[next];
        final previousOrder = package['sort_order'];
        await AuthService.client.from('content_packages').update({'sort_order':other['sort_order']}).eq('id',id);
        await AuthService.client.from('content_packages').update({'sort_order':previousOrder}).eq('id',valueOf(other['id']));
        package['sort_order'] = other['sort_order'];
        other['sort_order'] = previousOrder;
        final updated = List<Map<String,dynamic>>.from(_livePackages);
        updated[current] = other; updated[next] = package; _livePackages = updated;
      }
      if (mounted) setState(() {});
      _message('تم حفظ تعديل الباقة');
    } catch (e) { _message('تعذر تعديل الباقة: $e'); }
  }

  Future<void> _selectLivePackageInPlayer(String packageId) async {
    if (!AuthService.isAdmin && _hiddenLivePackageIds.contains(packageId)) return;
    final nextChannels = (_livePackageChannels[packageId] ?? const <Map<String, dynamic>>[])
        .where((channel) => AuthService.isAdmin || !_hiddenLiveChannelIds.contains(valueOf(channel['id'])))
        .toList();
    if (nextChannels.isEmpty) return;
    setState(() {
      _selectedLivePackageId = packageId;
      _liveChannelQueue = nextChannels.map((e) => Map<String, dynamic>.from(e)).toList();
      _currentChannelIndex = -1;
    });
    await _selectChannelInPlayer(0);
  }

  Future<void> _selectChannelInPlayer(int index) async {
    if (index < 0 || index >= _liveChannelQueue.length) return;
    if (_currentChannelId == valueOf(_liveChannelQueue[index]['id'])) {
      setState(() => _channelListVisible = widget.liveTvCinemaMode);
      return;
    }

    final channel = _liveChannelQueue[index];
    final id = valueOf(channel['id']).trim();
    if (id.isEmpty) return;

    controlsTimer?.cancel();
    setState(() {
      _channelListVisible = widget.liveTvCinemaMode;
      opening = true;
      error = null;
      controlsVisible = true;
    });

    try {
      final loadedServers = await SupabaseService.getPlaybackServers(
        contentType: 'channel',
        contentId: id,
      );
      final servers = loadedServers
          .map((server) => Map<String, dynamic>.from(server))
          .where((server) => valueOf(server['stream_url']).trim().isNotEmpty)
          .toList();

      // Keep every active server (including dynamic HLS/PHP endpoints); do not
      // reject a server merely because its URL has no conventional media suffix.
      if (servers.isEmpty && valueOf(channel['stream_url']).trim().isNotEmpty) {
        servers.add({
          'server_name': 'البث الأساسي',
          'stream_url': valueOf(channel['stream_url']).trim(),
        });
      }
      if (servers.isEmpty) {
        throw StateError('لا توجد روابط تشغيل محفوظة لهذه القناة');
      }

      _runtimeServers = servers;
      var opened = false;
      var nextUrl = '';
      var selectedIndex = 0;
      _failoverInProgress = true;

      for (var candidateIndex = 0; candidateIndex < _runtimeServers.length; candidateIndex++) {
        final rawUrl = valueOf(_runtimeServers[candidateIndex]['stream_url']).trim();
        final candidateUrl = await _prepareChannelServerUrl(rawUrl, candidateIndex);
        if (candidateUrl == null || candidateUrl.isEmpty) {
          _failedServers.add(candidateIndex);
          continue;
        }
        try {
          currentServerIndex = candidateIndex;
          await player.open(
            Media(candidateUrl, httpHeaders: _headersForServer(candidateIndex, candidateUrl)),
          ).timeout(const Duration(seconds: 25));
          nextUrl = candidateUrl;
          selectedIndex = candidateIndex;
          opened = true;
          break;
        } catch (_) {
          _failedServers.add(candidateIndex);
        }
      }

      _failoverInProgress = false;
      if (!opened) throw StateError('تعذر تشغيل جميع سيرفرات القناة');
      currentServerIndex = selectedIndex;
      _currentChannelIndex = index;
      _currentChannelId = id;
      _channelOverlayItems = [];
      _currentChannelTitle = valueOf(
        channel['name'],
        appText('قناة', 'Channel', 'Kanal'),
      );
      _failedServers.clear();
      _sourceRefreshAttempted = false;
      _serverHealthCheckedKeys.clear();
      _preferredServerSavedForPlayback = false;
      _currentPlaybackUrl = nextUrl;
      _qualityMasterUrl = nextUrl;
      _qualityMasterServerIndex = selectedIndex;
      _selectedQualityVariant = null;
      _qualityVariants = const [];
      _dashQualityTracks = const [];

      if (!mounted) return;
      await _savePreferredServer();
      unawaited(_loadCurrentChannelOverlay());
      setState(() {
        opening = false;
        error = null;
        controlsVisible = true;
      });
      _showControls();
      unawaited(_loadHlsQualityVariants());
    } catch (e) {
      _failoverInProgress = false;
      if (!mounted) return;
      if (widget.liveTvCinemaMode && _liveChannelQueue.isNotEmpty) {
        final movedToNext = await _playNextChannelAfterFailure();
        if (movedToNext || !mounted) return;
      }
      setState(() {
        opening = false;
        error = null;
        controlsVisible = true;
        _channelListVisible = true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('تعذر تشغيل ${valueOf(channel['name'], 'القناة')}: $e'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    }
  }

  Future<bool> _playNextChannelAfterFailure() async {
    if (_liveChannelQueue.isEmpty || _currentChannelIndex < 0 ||
        _currentChannelIndex >= _liveChannelQueue.length - 1) {
      return false;
    }

    final failedTitle = _currentChannelTitle;
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('القناة متوقفة: $failedTitle — جارٍ الانتقال للقناة التالية'),
          backgroundColor: Colors.red.shade800,
          duration: const Duration(seconds: 3),
        ),
      );
    }

    for (var nextIndex = _currentChannelIndex + 1;
        nextIndex < _liveChannelQueue.length;
        nextIndex++) {
      if (!mounted) return false;
      final channel = _liveChannelQueue[nextIndex];
      final id = valueOf(channel['id']).trim();
      if (id.isEmpty) continue;

      try {
        final loaded = await SupabaseService.getPlaybackServers(
          contentType: 'channel',
          contentId: id,
        );
        final candidates = loaded
            .map((server) => Map<String, dynamic>.from(server))
            .where(_isPlayableChannelVideoServer)
            .toList();
        if (candidates.isEmpty && valueOf(channel['stream_url']).trim().isNotEmpty) {
          candidates.add({
            'server_name': 'البث الأساسي',
            'stream_url': valueOf(channel['stream_url']).trim(),
          });
        }

        for (var candidateIndex = 0; candidateIndex < candidates.length; candidateIndex++) {
          final rawUrl = valueOf(candidates[candidateIndex]['stream_url']).trim();
          final nextUrl = await _prepareChannelServerUrl(rawUrl, candidateIndex);
          if (nextUrl == null || nextUrl.isEmpty) continue;

          _runtimeServers = candidates;
          currentServerIndex = candidateIndex;
          _currentChannelIndex = nextIndex;
          _currentChannelId = id;
          _channelOverlayItems = [];
          _currentChannelTitle = valueOf(
            channel['name'],
            appText('قناة', 'Channel', 'Kanal'),
          );
          _sourceRefreshAttempted = false;
          _failedServers.clear();
          _currentPlaybackUrl = nextUrl;
          _qualityMasterUrl = nextUrl;
          _qualityMasterServerIndex = candidateIndex;
          _selectedQualityVariant = null;
          _qualityVariants = const [];
          if (mounted) {
            setState(() {
              opening = true;
              error = null;
              controlsVisible = true;
            });
          }

          try {
            await player.open(
              Media(nextUrl, httpHeaders: _headersForServer(candidateIndex, nextUrl)),
            ).timeout(const Duration(seconds: 20));
            if (!mounted) return true;
            await _savePreferredServer();
            unawaited(_loadCurrentChannelOverlay());
            setState(() {
              opening = false;
              error = null;
              controlsVisible = true;
            });
            _showControls();
            unawaited(_loadHlsQualityVariants());
            return true;
          } catch (_) {
            continue;
          }
        }
      } catch (_) {
        // Try the next channel if this channel has no working source.
      }
    }

    if (mounted) {
      setState(() {
        opening = false;
        error = null;
        controlsVisible = true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('لا توجد قنوات متاحة حالياً ضمن هذه الباقة'),
          backgroundColor: Color(0xFF292929),
        ),
      );
    }
    return true;
  }

  Future<void> _waitForPlaybackStart({
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (!mounted) throw StateError('تم إغلاق صفحة المشغل');
      if (player.state.position > Duration.zero) return;
      await Future.delayed(const Duration(milliseconds: 250));
    }
    throw TimeoutException('انتهت مهلة انتظار بدء الفيديو');
  }

  Future<bool> _tryMovieServer(int index) async {
    if (index < 0 || index >= _runtimeServers.length || !mounted) return false;
    final server = _runtimeServers[index];
    final nextUrl = valueOf(server['stream_url']).trim();
    if (nextUrl.isEmpty) return false;
    currentServerIndex = index;
    _preferredServerSavedForPlayback = false;
    setState(() {
      opening = true;
      loadingMessage = 'جاري تشغيل البث';
      error = null;
      controlsVisible = true;
    });
    try {
      _currentPlaybackUrl = nextUrl;
      _qualityMasterUrl = nextUrl;
      _qualityMasterServerIndex = index;
      _selectedQualityVariant = null;
      _qualityVariants = const [];
      await player.open(
        Media(nextUrl, httpHeaders: _headersForServer(index, nextUrl)),
      ).timeout(const Duration(seconds: 12));
      await _waitForPlaybackStart();
      if (!mounted) return false;
      final prefs = await SharedPreferences.getInstance();
      await _restoreTrackPreferences(prefs);
      await _savePreferredServer();
      setState(() {
        opening = false;
        loadingMessage = null;
        error = null;
      });
      _showControls();
      unawaited(_loadHlsQualityVariants());
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _handlePlaybackError(String message) async {
    if (!mounted || _failoverInProgress || _playbackErrorPending) return;
    _playbackErrorPending = true;

    // Some HLS/live origins emit a transient demuxer/network error even
    // after the first video/audio packets have started playing. Give the
    // player a short grace period and trust its actual playback state before
    // marking the server as failed or showing the error overlay.
    await Future.delayed(const Duration(seconds: 10));
    if (!mounted || _failoverInProgress) {
      _playbackErrorPending = false;
      return;
    }
    if (((widget.contentType != 'movie' && widget.contentType != 'episode') && player.state.playing) ||
        player.state.position > Duration.zero) {
      _playbackErrorPending = false;
      if (mounted) {
        setState(() {
          error = null;
          opening = false;
          loadingMessage = null;
        });
      }
      return;
    }
    _playbackErrorPending = false;

    final isMovieOrEpisode =
        widget.contentType == 'movie' || widget.contentType == 'episode';

    // Live channels keep their existing saved-server failover behavior.
    if (!isMovieOrEpisode && _runtimeServers.length > 1) {
      _failoverInProgress = true;
      _failedServers.add(currentServerIndex);
      for (int offset = 1; offset <= _runtimeServers.length; offset++) {
        final next = (currentServerIndex + offset) % _runtimeServers.length;
        if (_failedServers.contains(next)) continue;
        final nextUrl = valueOf(_runtimeServers[next]['stream_url']).trim();
        if (nextUrl.isEmpty || !StreamSourceDetector.isDirectMediaUrl(nextUrl)) {
          _failedServers.add(next);
          continue;
        }
        if (mounted) {
          setState(() {
            currentServerIndex = next;
            opening = true;
            loadingMessage = null;
            error = null;
            controlsVisible = true;
          });
        }
        try {
          _currentPlaybackUrl = nextUrl;
          _qualityMasterUrl = nextUrl;
          _qualityMasterServerIndex = next;
          _selectedQualityVariant = null;
          _qualityVariants = const [];
          await player.open(
            Media(nextUrl, httpHeaders: _headersForServer(next, nextUrl)),
          ).timeout(const Duration(seconds: 20));
          if (!mounted) return;
          final playbackPrefs = await SharedPreferences.getInstance();
          await _restoreTrackPreferences(playbackPrefs);
          await _savePreferredServer();
          _failedServers.clear();
          setState(() {
            opening = false;
            loadingMessage = null;
          });
          _failoverInProgress = false;
          _showControls();
          unawaited(_loadHlsQualityVariants());
          return;
        } catch (_) {
          _failedServers.add(next);
        }
      }
      _failoverInProgress = false;
    }

    if (!mounted) return;

    // Movies and episodes: try every stored server before requesting a refresh.
    if (isMovieOrEpisode && widget.contentId.isNotEmpty) {
      _failoverInProgress = true;
      _failedServers.add(currentServerIndex);
      setState(() {
        opening = true;
        loadingMessage = 'جاري تشغيل البث';
        error = null;
        controlsVisible = true;
      });

      final firstIndex = currentServerIndex;
      for (var offset = 1; offset <= _runtimeServers.length; offset++) {
        final nextIndex = (firstIndex + offset) % _runtimeServers.length;
        if (_failedServers.contains(nextIndex)) continue;
        if (await _tryMovieServer(nextIndex)) {
          _failedServers.clear();
          _failoverInProgress = false;
          return;
        }
        _failedServers.add(nextIndex);
      }

      if (!mounted) {
        _failoverInProgress = false;
        return;
      }

      // All stored links failed: refresh once from the original content source.
      setState(() {
        opening = true;
        loadingMessage = 'جاري تحديث السيرفرات';
        error = null;
      });
      try {
        final failedIds = <String>[
          for (final index in _failedServers)
            if (index >= 0 && index < _runtimeServers.length)
              valueOf(_runtimeServers[index]['id']).trim(),
        ].where((id) => id.isNotEmpty).toList();
        final currentId = _runtimeServers.isNotEmpty &&
                currentServerIndex >= 0 &&
                currentServerIndex < _runtimeServers.length
            ? valueOf(_runtimeServers[currentServerIndex]['id']).trim()
            : '';
        final response = await Supabase.instance.client.functions.invoke(
          'refresh-playback-link',
          body: {
            'contentType': widget.contentType,
            'contentId': widget.contentId,
            'mode': 'refresh_candidates',
            'failedServerId': currentId,
            'failedServerIds': failedIds,
          },
        );
        final payload = response.data;
        final rawNewServers = payload is Map ? payload['newServers'] : null;
        final newServers = rawNewServers is List
            ? rawNewServers
                .whereType<Map>()
                .map((row) => Map<String, dynamic>.from(row))
                .toList()
            : <Map<String, dynamic>>[];

        if (payload is Map && payload['success'] == true && newServers.isNotEmpty) {
          // The Edge Function saves and verifies replacements before deleting
          // stale rows owned by this same source page.
          _runtimeServers = newServers;
          _failedServers.clear();
          currentServerIndex = 0;
          for (var index = 0; index < _runtimeServers.length; index++) {
            if (await _tryMovieServer(index)) {
              _failedServers.clear();
              _failoverInProgress = false;
              return;
            }
            _failedServers.add(index);
          }
        }
      } catch (_) {
        // Keep old database rows if refresh/save/verification fails.
      } finally {
        _failoverInProgress = false;
      }
    }

    if (_liveChannelQueue.isNotEmpty) {
      _failoverInProgress = true;
      final moved = await _playNextChannelAfterFailure();
      _failoverInProgress = false;
      if (moved || !mounted) return;
    }

    if (!mounted) return;

    if (widget.contentType == 'channel') {
      setState(() {
        error = message;
        opening = false;
        loadingMessage = null;
        controlsVisible = true;
      });
      _showControls();
      return;
    }

    setState(() {
      error = isMovieOrEpisode
          ? 'تعذر العثور على سيرفر صالح. حاول مرة أخرى لاحقاً.'
          : message;
      opening = false;
      loadingMessage = null;
      controlsVisible = true;
    });
    _showControls();
  }

  Future<void> _runPlaybackServerHealthCheck() async {
    if ((widget.contentType != 'movie' && widget.contentType != 'episode') ||
        widget.contentId.isEmpty) {
      return;
    }

    // Let the stream begin before treating the selected server as a confirmed fallback.
    await Future.delayed(const Duration(seconds: 2));
    if (!mounted || !player.state.playing) return;

    final currentServer = _runtimeServers.isNotEmpty &&
            currentServerIndex >= 0 &&
            currentServerIndex < _runtimeServers.length
        ? _runtimeServers[currentServerIndex]
        : <String, dynamic>{};
    final currentServerId = valueOf(currentServer['id']).trim();
    final checkKey = currentServerId.isNotEmpty
        ? currentServerId
        : valueOf(currentServer['stream_url']).trim();
    if (checkKey.isEmpty || !_serverHealthCheckedKeys.add(checkKey)) return;

    try {
      final response = await Supabase.instance.client.functions.invoke(
        'refresh-playback-link',
        body: {
          'contentType': widget.contentType,
          'contentId': widget.contentId,
          'mode': 'health_check',
          'preserveServerId': currentServerId,
        },
      );
      final payload = response.data;
      final rawServers = payload is Map ? payload['servers'] : null;
      if (payload is! Map || payload['success'] != true || rawServers is! List) {
        return;
      }

      final refreshed = rawServers
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      if (!mounted || refreshed.isEmpty) return;

      final selectedIndex = currentServerId.isNotEmpty
          ? refreshed.indexWhere((server) => valueOf(server['id']) == currentServerId)
          : refreshed.indexWhere((server) =>
              valueOf(server['stream_url']) == valueOf(currentServer['stream_url']));
      setState(() {
        _runtimeServers = refreshed;
        if (selectedIndex >= 0) {
          currentServerIndex = selectedIndex;
        } else {
          currentServerIndex = currentServerIndex
              .clamp(0, _runtimeServers.length - 1)
              .toInt();
        }
      });
    } catch (_) {
      // A failed health check must never interrupt the currently playing stream.
    }
  }

  void _showControls() {
    controlsTimer?.cancel();
    if (!mounted) return;
    setState(() => controlsVisible = true);
    if (player.state.playing && !opening && error == null && !controlsLocked) {
      controlsTimer = Timer(const Duration(seconds: 4), () {
        if (mounted && player.state.playing && !seeking) {
          setState(() => controlsVisible = false);
        }
      });
    }
  }

  void _toggleControls() {
    if (widget.liveTvCinemaMode) {
      setState(() => _channelListVisible = !_channelListVisible);
      if (_channelListVisible) _showControls();
      return;
    }
    if (controlsLocked) {
      setState(() => controlsVisible = true);
      return;
    }
    if (controlsVisible) {
      controlsTimer?.cancel();
      setState(() => controlsVisible = false);
    } else {
      _showControls();
    }
  }

  String _time(Duration value) {
    String two(int n) => n.toString().padLeft(2, '0');
    final h = value.inHours;
    final m = value.inMinutes.remainder(60);
    final s = value.inSeconds.remainder(60);
    if (h > 0) return '${two(h)}:${two(m)}:${two(s)}';
    return '${two(m)}:${two(s)}';
  }

  Future<void> _pickSpeed() async {
    final selected = await showModalBottomSheet<double>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sheetContext) {
        final size = MediaQuery.sizeOf(sheetContext);
        return SafeArea(
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 112, maxHeight: size.height * 0.30),
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xF2171717),
                  borderRadius: BorderRadius.circular(14),
                ),
                clipBehavior: Clip.antiAlias,
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  children: [
                    for (final speed in _playbackSpeeds)
                      ListTile(
                        dense: true,
                        visualDensity: const VisualDensity(vertical: -3),
                        contentPadding: EdgeInsets.zero,
                        title: Text('${speed}x', textAlign: TextAlign.center,
                          style: TextStyle(color: player.state.rate == speed ? AppTheme.color('player_button') : Colors.white, fontSize: 13)),
                        onTap: () => Navigator.pop(sheetContext, speed),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
    if (selected != null) {
      await player.setRate(selected);
      await _savePlayerSetting('rate', selected);
      _showControls();
    }
  }

  String _friendlyTrackLabel(dynamic track, int index) {
    final language = (track.language ?? '').toString().trim().toLowerCase();
    final title = (track.title ?? '').toString().trim();
    const languages = <String, String>{
      'ar': 'العربية', 'ara': 'العربية', 'arabic': 'العربية',
      'en': 'الإنجليزية', 'eng': 'الإنجليزية', 'english': 'الإنجليزية',
      'tr': 'التركية', 'tur': 'التركية', 'turkish': 'التركية',
      'fr': 'الفرنسية', 'fra': 'الفرنسية', 'fre': 'الفرنسية',
      'de': 'الألمانية', 'deu': 'الألمانية', 'ger': 'الألمانية',
      'es': 'الإسبانية', 'spa': 'الإسبانية',
      'ru': 'الروسية', 'rus': 'الروسية',
      'ku': 'الكردية', 'kur': 'الكردية',
      'und': 'غير محدد', 'unknown': 'غير محدد',
    };
    final readableLanguage = languages[language] ??
        (language.isEmpty ? '' : language.toUpperCase());
    if (readableLanguage.isNotEmpty && title.isNotEmpty &&
        title.toLowerCase() != language) {
      return '$readableLanguage - $title';
    }
    if (readableLanguage.isNotEmpty) return readableLanguage;
    if (title.isNotEmpty) return title;
    return 'مسار ${index + 1}';
  }

  Future<void> _pickAudioTrack() async {
    final tracks = player.state.tracks.audio;
    if (tracks.isEmpty) {
      _message('لا توجد مسارات صوت إضافية لهذا المصدر');
      return;
    }
    final selected = await showModalBottomSheet<AudioTrack>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sheetContext) {
        final size = MediaQuery.sizeOf(sheetContext);
        return SafeArea(
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 220, maxHeight: size.height * 0.30),
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xF2171717),
                  borderRadius: BorderRadius.circular(14),
                ),
                clipBehavior: Clip.antiAlias,
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    ListTile(title: Text(appText('مسار الصوت', 'Audio Track', 'Ses Parçası'), textAlign: TextAlign.center,
                      style: TextStyle(color: AppTheme.color('player_button'), fontSize: 14, fontWeight: FontWeight.bold))),
                    for (int index = 0; index < tracks.length; index++)
                      ListTile(
                        dense: true,
                        visualDensity: const VisualDensity(vertical: -2),
                        title: Text(_friendlyTrackLabel(tracks[index], index), textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white, fontSize: 12)),
                        onTap: () => Navigator.pop(sheetContext, tracks[index]),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
    if (selected != null) {
      await player.setAudioTrack(selected);
      await _savePlayerSetting('audio', selected.id.toString());
      _showControls();
    }
  }

  Future<void> _pickSubtitleTrack() async {
    final tracks = player.state.tracks.subtitle;
    final selected = await showModalBottomSheet<Object?>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (sheetContext) {
        final size = MediaQuery.sizeOf(sheetContext);
        return SafeArea(
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 220, maxHeight: size.height * 0.30),
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xF2171717),
                  borderRadius: BorderRadius.circular(14),
                ),
                clipBehavior: Clip.antiAlias,
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    ListTile(title: Text(appText('الترجمة', 'Subtitles', 'Altyazılar'), textAlign: TextAlign.center,
                      style: TextStyle(color: AppTheme.color('player_button'), fontSize: 14, fontWeight: FontWeight.bold))),
                    ListTile(
                      dense: true,
                      visualDensity: const VisualDensity(vertical: -2),
                      leading: Icon(Icons.folder_open_rounded, color: AppTheme.color('player_button'), size: 18),
                      title: Text(appText('تحميل ترجمة من الجهاز', 'Load Subtitle File', 'Cihazdan Altyazı Yükle'), textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: 12)),
                      onTap: () => Navigator.pop(sheetContext, '__local_subtitle__'),
                    ),
                    ListTile(
                      dense: true,
                      visualDensity: const VisualDensity(vertical: -2),
                      leading: Icon(Icons.link_rounded, color: AppTheme.color('player_button'), size: 18),
                      title: Text(appText('إضافة ترجمة من رابط', 'Load Subtitle from URL', 'URL ile Altyazı Yükle'), textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: 12)),
                      onTap: () => Navigator.pop(sheetContext, '__url_subtitle__'),
                    ),
                    ListTile(
                      dense: true,
                      visualDensity: const VisualDensity(vertical: -2),
                      title: Text(appText('إيقاف الترجمة', 'Turn Subtitles Off', 'Altyazıları Kapat'), textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: 12)),
                      onTap: () => Navigator.pop(sheetContext, SubtitleTrack.no()),
                    ),
                    for (int index = 0; index < tracks.length; index++)
                      ListTile(
                        dense: true,
                        visualDensity: const VisualDensity(vertical: -2),
                        title: Text(_friendlyTrackLabel(tracks[index], index), textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white, fontSize: 12)),
                        onTap: () => Navigator.pop(sheetContext, tracks[index]),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
    if (selected == '__local_subtitle__') {
      await _pickLocalSubtitle();
      return;
    }
    if (selected == '__url_subtitle__') {
      await _pickSubtitleFromUrl();
      return;
    }
    if (selected is SubtitleTrack) {
      await player.setSubtitleTrack(selected);
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('${_settingsPrefix}_external_subtitle');
      await _savePlayerSetting('subtitle', selected.id.toString());
      _showControls();
    }
  }

  Future<void> _pickLocalSubtitle() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['srt', 'ass', 'ssa', 'vtt', 'sub', 'smi', 'txt'],
        allowMultiple: false,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final picked = result.files.single;
      var bytes = picked.bytes;
      if (bytes == null && picked.path != null) {
        bytes = await File(picked.path!).readAsBytes();
      }
      if (bytes == null || bytes.isEmpty) {
        _message('ملف الترجمة فارغ أو تعذر قراءته');
        return;
      }
      final temporaryDirectory = await getTemporaryDirectory();
      final subtitleDirectory = Directory(
        '${temporaryDirectory.path}${Platform.pathSeparator}shamtv_subtitles',
      );
      await subtitleDirectory.create(recursive: true);
      final safeName = picked.name.replaceAll(
        RegExp(r'[^A-Za-z0-9._-]'),
        '_',
      );
      final subtitleFile = File(
        '${subtitleDirectory.path}${Platform.pathSeparator}${DateTime.now().microsecondsSinceEpoch}_$safeName',
      );
      await subtitleFile.writeAsBytes(bytes, flush: true);
      await player.setSubtitleTrack(
        SubtitleTrack.uri(subtitleFile.path, title: picked.name),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        '${_settingsPrefix}_external_subtitle',
        subtitleFile.path,
      );
      await prefs.remove('${_settingsPrefix}_subtitle');
      _message('تم تحميل الترجمة: ${picked.name}');
      _showControls();
    } catch (e) {
      _message('تعذر تحميل ملف الترجمة: $e');
    }
  }

  Future<void> _pickSubtitleFromUrl() async {
    final urlController = TextEditingController();
    try {
      final enteredUrl = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: AppTheme.color('player_channelBackground'),
          title: Text(
            appText('رابط ملف الترجمة', 'Subtitle URL', 'Altyazı URL\'si'),
            style: TextStyle(color: Colors.white),
          ),
          content: TextField(
            controller: urlController,
            keyboardType: TextInputType.url,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              hintText: 'https://example.com/subtitle.srt',
              hintStyle: const TextStyle(color: Colors.white38),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(appText('إلغاء', 'Cancel', 'İptal')),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: AppTheme.color('player_button')),
              onPressed: () => Navigator.pop(dialogContext, urlController.text.trim()),
              child: Text(appText('تحميل', 'Load', 'Yükle')),
            ),
          ],
        ),
      );
      if (enteredUrl == null || enteredUrl.isEmpty) return;
      final uri = Uri.tryParse(enteredUrl);
      if (uri == null ||
          !uri.hasAuthority ||
          (uri.scheme != 'http' && uri.scheme != 'https')) {
        _message('أدخل رابط ترجمة صحيحاً يبدأ بـ http أو https');
        return;
      }
      await player.setSubtitleTrack(
        SubtitleTrack.uri(
          uri.toString(),
          title: uri.pathSegments.isNotEmpty
              ? uri.pathSegments.last
              : 'External Subtitle',
        ),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        '${_settingsPrefix}_external_subtitle',
        uri.toString(),
      );
      await prefs.remove('${_settingsPrefix}_subtitle');
      _message('تم تحميل الترجمة الخارجية');
      _showControls();
    } catch (e) {
      _message('تعذر تحميل الترجمة من الرابط: $e');
    } finally {
      urlController.dispose();
    }
  }

  void _message(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: AppTheme.color('player_serverBackground')),
    );
  }

  Future<void> _switchServer(int index) async {
    if (index < 0 || index >= _runtimeServers.length ||
        index == currentServerIndex) return;
    final rawUrl = valueOf(_runtimeServers[index]['stream_url']).trim();
    if (rawUrl.isEmpty) {
      _message('رابط هذا السيرفر غير متوفر');
      return;
    }

    var url = rawUrl;
    if (widget.contentType == 'channel') {
      final prepared = await _prepareChannelServerUrl(rawUrl, index);
      if (prepared == null || prepared.isEmpty) {
        _message('تعذر تجهيز رابط البث من هذا السيرفر');
        return;
      }
      url = prepared;
    } else if (!StreamSourceDetector.isDirectMediaUrl(url)) {
      await _setLandscape(true);
      await Navigator.push(context, MaterialPageRoute(
        builder: (_) => ShamTVWebPage(
          url: url,
          title: widget.title,
          playerOnly: true,
          returnToPlayer: true,
        ),
      ));
      if (mounted && !widget.embedded) {
        await _setLandscape(true);
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      }
      return;
    }

    controlsTimer?.cancel();
    _failedServers
      ..clear()
      ..add(currentServerIndex);
    setState(() {
      currentServerIndex = index;
      opening = true;
      error = null;
      controlsVisible = true;
    });
    await _open(url);
  }

  Widget _serverButton(int index) {
    final active = index == currentServerIndex;
    final name = valueOf(_runtimeServers[index]['server_name'], 'السيرفر ${index + 1}');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Tooltip(
        message: name,
        child: Material(
          color: active
              ? AppTheme.color('player_serverSelected')
              : AppTheme.color('player_serverBackground'),
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: () => _switchServer(index),
            child: SizedBox(
              width: 36,
              height: 36,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(name.trim().isEmpty ? 'S${index + 1}' : name.trim().toUpperCase(),
                      maxLines: 1,
                      style: TextStyle(
                        color: active
                            ? AppTheme.color('player_serverSelectedText')
                            : AppTheme.color('player_serverText'),
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

void _toggleControlsLock() {
    controlsTimer?.cancel();
    setState(() {
      controlsLocked = !controlsLocked;
      controlsVisible = true;
    });
    if (!controlsLocked) _showControls();
  }

  Widget _toolButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white, size: 19),
            const SizedBox(height: 4),
            Text(label, style: TextStyle(color: Colors.white70, fontSize: 9)),
          ],
        ),
      ),
    );
  }

  void _cycleVideoFit() {
    if (widget.contentType == 'channel' && _adminChannelFitMode != null && _adminChannelFitMode! >= 0) return;
    setState(() => videoFitMode = (videoFitMode + 1) % 3);
    _savePlayerSetting('fit', videoFitMode);
    _showControls();
  }

  BoxFit get _currentVideoFit {
    switch (videoFitMode) {
      case 1:
        return BoxFit.cover;
      case 2:
        return BoxFit.fill;
      default:
        return BoxFit.contain;
    }
  }

  String get _videoFitTooltip {
    switch (videoFitMode) {
      case 1:
        return 'ملء الشاشة مع قص';
      case 2:
        return 'تمديد الصورة';
      default:
        return 'احتواء كامل';
    }
  }

  @override
  void dispose() {
    controlsTimer?.cancel();
    _positionSubscription?.cancel();
    _tracksSubscription?.cancel();
    _saveProgressAtPosition(player.state.position);
    _savePlayerSetting('rate', player.state.rate);
    _savePlayerSetting('fit', videoFitMode);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    unawaited(applyAppOrientationPolicy());
    player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: AppTheme.color('player_background'),
        body: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggleControls,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (!opening)
                      Video(
                        controller: controller,
                        fit: _currentVideoFit,
                        controls: NoVideoControls,
                      ),
                    if (!opening && widget.contentType == 'channel')
                      ValueListenableBuilder<Map<String, dynamic>?>(
                        valueListenable: TvChannelOverlayService.editorPreview,
                        builder: (context, preview, _) {
                          final isOwnDraft = AuthService.isAdmin && preview != null &&
                              preview['channel_id'] == _currentChannelId && preview['items'] is List;
                          final visibleItems = isOwnDraft
                              ? (preview!['items'] as List).whereType<Map>()
                                  .map((item) => Map<String, dynamic>.from(item)).toList()
                              : _channelOverlayItems;
                          return visibleItems.isEmpty
                              ? const SizedBox.shrink()
                              : Positioned.fill(child: TvChannelOverlayLayer(items: visibleItems));
                        },
                      ),
                    if (opening)
                      Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircularProgressIndicator(color: AppTheme.color('player_button')),
                            const SizedBox(height: 14),
                            Text(
                              loadingMessage ?? 'جاري تشغيل المحتوى…',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (error != null && !opening)
                      Center(
                        child: Container(
                          margin: const EdgeInsets.all(28),
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: const Color(0xE6191919),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: Colors.redAccent.withValues(alpha: 0.55)),
                          ),
                          child: Text(
                            'تعذر تشغيل البث\\n$error',
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.white, fontSize: 13),
                          ),
                        ),
                      ),
                    if (controlsLocked)
                      Positioned(
                        bottom: 20,
                        left: 0,
                        right: 0,
                        child: SafeArea(
                          child: Center(
                            child: Material(
                              color: Colors.black.withOpacity(0.78),
                              shape: const StadiumBorder(),
                              child: TextButton.icon(
                                onPressed: _toggleControlsLock,
                                icon: Icon(Icons.lock_open_rounded, color: AppTheme.color('player_button')),
                                label: Text(appText('فتح القفل', 'Unlock', 'Kilidi Aç'),
                                    style: TextStyle(color: Colors.white)),
                              ),
                            ),
                          ),
                        ),
                      )
                    else
                      AnimatedOpacity(
                        opacity: controlsVisible ? 1 : 0,
                        duration: const Duration(milliseconds: 250),
                        child: IgnorePointer(
                          ignoring: !controlsVisible,
                          child: Container(
                            decoration: const BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Color(0xE6000000),
                                  Color(0x22000000),
                                  Colors.transparent,
                                  Color(0x33000000),
                                  Color(0xF0000000),
                                ],
                                stops: [0, 0.18, 0.48, 0.72, 1],
                              ),
                            ),
                            child: SafeArea(
                              child: Column(
                                children: [
                                  SizedBox(
                                    height: 50,
                                    child: Stack(
                                      children: [
                                        if (_liveChannelQueue.isNotEmpty)
                                          Positioned(
                                            left: 2, top: 0, bottom: 0,
                                            child: IconButton(
                                              tooltip: 'قائمة الباقات والقنوات',
                                              onPressed: () {
                                                setState(() => _channelListVisible = !_channelListVisible);
                                                if (_channelListVisible) _showControls();
                                              },
                                              icon: Icon(
                                                _channelListVisible ? Icons.menu_open_rounded : Icons.menu_rounded,
                                                color: AppTheme.color('player_button'), size: 27,
                                              ),
                                            ),
                                          ),
                                        if (_runtimeServers.length > 1)
                                          Positioned.fill(
                                            child: Center(
                                              child: ConstrainedBox(
                                                constraints: const BoxConstraints(maxWidth: 250),
                                                child: SingleChildScrollView(
                                                  scrollDirection: Axis.horizontal,
                                                  child: Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      for (int index = 0; index < _runtimeServers.length; index++)
                                                        _serverButton(index),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        Positioned(
                                          right: 0, top: 0, bottom: 0,
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              if (!widget.embedded)
                                                _controlButton(
                                                  icon: Icons.home_rounded,
                                                  size: 22,
                                                  onTap: () => Navigator.of(context).popUntil((route) => route.isFirst),
                                                ),
                                              _controlButton(
                                                icon: widget.embedded ? Icons.close_rounded : Icons.arrow_back_rounded,
                                                size: 22,
                                                onTap: widget.embedded ? (widget.onClose ?? () {}) : () => Navigator.pop(context),
                                              ),
                                              const SizedBox(width: 8),
                                              SizedBox(
                                                width: 150,
                                                child: Column(
                                                  mainAxisAlignment: MainAxisAlignment.center,
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    Text(_currentChannelTitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                                                      style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold)),
                                                    Text('SHAM TV PLAYER', style: TextStyle(color: AppTheme.color('player_primary'), fontSize: 9, letterSpacing: 2, fontWeight: FontWeight.w700)),
                                                  ],
                                                ),
                                              ),
                                              if (widget.contentType == 'channel' && AuthService.isAdmin)
                                                IconButton(
                                                  tooltip: 'تعديل طبقات البث لهذه القناة',
                                                  onPressed: _editCurrentChannelOverlay,
                                                  icon: Icon(Icons.layers_rounded, color: AppTheme.color('player_button'), size: 22),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Spacer(),
                                  StreamBuilder<bool>(
                                    stream: player.stream.playing,
                                    builder: (context, snapshot) {
                                      final playing = snapshot.data ?? false;
                                      return Row(
                                        mainAxisAlignment: MainAxisAlignment.center,
                                        children: [
                                          if (widget.contentType == 'episode' && widget.episodeIndex > 0)
                                            _controlButton(icon: Icons.skip_previous_rounded, size: 30,
                                              onTap: () => _playAdjacentEpisode(widget.episodeIndex - 1)),
                                          if (widget.contentType == 'episode' && widget.episodeIndex > 0)
                                            const SizedBox(width: 10),
                                          _controlButton(
                                            icon: Icons.replay_10_rounded,
                                            size: 38,
                                            onTap: () {
                                              final next = player.state.position - const Duration(seconds: 10);
                                              player.seek(next.isNegative ? Duration.zero : next);
                                              _showControls();
                                            },
                                          ),
                                          const SizedBox(width: 30),
                                          Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              _controlButton(
                                                icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                                size: 38,
                                                onTap: () async {
                                                  await player.playOrPause();
                                                  _showControls();
                                                },
                                                filled: false,
                                              ),
                                              const SizedBox(height: 7),
                                              StreamBuilder<bool>(
                                                stream: player.stream.buffering,
                                                builder: (context, snapshot) {
                                                  if (snapshot.data != true || player.state.playing) {
                                                    return const SizedBox.shrink();
                                                  }
                                                  return SizedBox(
                                                    width: 12,
                                                    height: 12,
                                                    child: CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                      color: Colors.white,
                                                    ),
                                                  );
                                                },
                                              ),
                                            ],
                                          ),
                                          const SizedBox(width: 30),
                                          _controlButton(
                                            icon: Icons.forward_10_rounded,
                                            size: 38,
                                            onTap: () {
                                              player.seek(player.state.position + const Duration(seconds: 10));
                                              _showControls();
                                            },
                                          ),
                                          if (widget.contentType == 'episode' && widget.episodeIndex >= 0 && widget.episodeIndex < widget.episodeQueue.length - 1)
                                            const SizedBox(width: 10),
                                          if (widget.contentType == 'episode' && widget.episodeIndex >= 0 && widget.episodeIndex < widget.episodeQueue.length - 1)
                                            _controlButton(icon: Icons.skip_next_rounded, size: 30,
                                              onTap: () => _playAdjacentEpisode(widget.episodeIndex + 1)),
                                        ],
                                      );
                                    },
                                  ),
                                  const Spacer(),
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(22, 0, 22, 12),
                                    child: StreamBuilder<Duration>(
                                      stream: player.stream.position,
                                      builder: (context, positionSnapshot) {
                                        final position = positionSnapshot.data ?? Duration.zero;
                                        return StreamBuilder<Duration>(
                                          stream: player.stream.duration,
                                          builder: (context, durationSnapshot) {
                                            final duration = durationSnapshot.data ?? Duration.zero;
                                            final max = duration.inMilliseconds > 0
                                                ? duration.inMilliseconds.toDouble()
                                                : 1.0;
                                            final current = seeking
                                                ? seekValue
                                                : position.inMilliseconds.toDouble().clamp(0.0, max).toDouble();
                                            return Column(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                SliderTheme(
                                                  data: SliderTheme.of(context).copyWith(
                                                    trackHeight: 3.5,
                                                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                                                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                                                  ),
                                                  child: Slider(
                                                    value: current.clamp(0.0, max).toDouble(),
                                                    max: max,
                                                    activeColor: AppTheme.color('player_progress'),
                                                    inactiveColor: AppTheme.color('player_border'),
                                                    onChangeStart: duration == Duration.zero
                                                        ? null
                                                        : (value) {
                                                            setState(() {
                                                              seeking = true;
                                                              seekValue = value;
                                                            });
                                                            controlsTimer?.cancel();
                                                          },
                                                    onChanged: duration == Duration.zero
                                                        ? null
                                                        : (value) => setState(() => seekValue = value),
                                                    onChangeEnd: duration == Duration.zero
                                                        ? null
                                                        : (value) {
                                                            player.seek(Duration(milliseconds: value.round()));
                                                            setState(() => seeking = false);
                                                            _showControls();
                                                          },
                                                  ),
                                                ),
                                                Row(
                                                  children: [
                                                    Text(_time(position),
                                                        style: TextStyle(color: Colors.white70, fontSize: 9)),
                                                    const Spacer(),
                                                    Text(_time(duration),
                                                        style: TextStyle(color: Colors.white70, fontSize: 9)),
                                                  ],
                                                ),
                                                const SizedBox(height: 8),
                                                Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                                  decoration: BoxDecoration(
                                                    color: Colors.white.withOpacity(0.07),
                                                    borderRadius: BorderRadius.circular(16),
                                                    border: Border.all(color: Colors.white12),
                                                  ),
                                                  child: Row(
                                                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                                                    children: [
                                                      StreamBuilder<bool>(
                                                        stream: player.stream.buffering,
                                                        builder: (context, snapshot) {
                                                          final buffering = snapshot.data == true;
                                                          return _toolButton(
                                                            icon: Icons.wifi_tethering_rounded,
                                                            label: buffering
                                                                ? appText('جاري التحميل', 'Buffering', 'Yükleniyor')
                                                                : appText('متصل بالبث', 'Connected', 'Bağlandı'),
                                                            onTap: _showControls,
                                                          );
                                                        },
                                                      ),
                                                      if (_qualityVariants.length > 1 || _dashQualityTracks.length > 1)
                                                        _toolButton(
                                                          icon: Icons.hd_rounded,
                                                          label: _selectedQualityVariant?.label ??
                                                              (_isDashPlayback && player.state.track.video.id != 'auto'
                                                                  ? _dashQualityLabel(player.state.track.video)
                                                                  : appText('تلقائي', 'Auto', 'Otomatik')),
                                                          onTap: _pickQuality,
                                                        ),
                               _toolButton(
                                                        icon: Icons.audiotrack_rounded,
                                                        label: appText('الصوت', 'Audio', 'Ses'),
                                                        onTap: _pickAudioTrack,
                                                      ),
                                                      _toolButton(
                                                        icon: Icons.subtitles_rounded,
                                                        label: appText('الترجمة', 'Subtitles', 'Altyazılar'),
                                                        onTap: _pickSubtitleTrack,
                                                      ),
                                                      _toolButton(
                                                        icon: Icons.speed_rounded,
                                                        label: '${player.state.rate}x',
                                                        onTap: _pickSpeed,
                                                      ),
                                                      if (widget.contentType != 'channel' ||
                                                          _adminChannelFitMode == null ||
                                                          _adminChannelFitMode! < 0)
                                                        _toolButton(
                                                          icon: Icons.fit_screen_rounded,
                                                          label: appText('حجم الصورة', 'Picture Size', 'Görüntü Boyutu'),
                                                          onTap: _cycleVideoFit,
                                                        ),
                                                      _toolButton(
                                                        icon: controlsLocked
                                                            ? Icons.lock_open_rounded
                                                            : Icons.lock_outline_rounded,
                                                        label: controlsLocked ? appText('فتح القفل', 'Unlock', 'Kilidi Aç') : appText('قفل اللمس', 'Lock Touch', 'Dokunmayı Kilitle'),
                                                        onTap: _toggleControlsLock,
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ],
                                            );
                                          },
                                        );
                                      },
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (_channelListVisible && _liveChannelQueue.isNotEmpty)
                      Positioned.fill(
                        child: GestureDetector(
                          onTap: () => setState(() => _channelListVisible = false),
                          child: Container(color: Colors.black45),
                        ),
                      ),
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      left: _channelListVisible && _liveChannelQueue.isNotEmpty
                          ? 0
                          : -MediaQuery.sizeOf(context).width,
                      top: _channelListVisible
                          ? MediaQuery.sizeOf(context).height * (1 - _channelListHeightFactor) / 2
                          : 0,
                      bottom: _channelListVisible
                          ? MediaQuery.sizeOf(context).height * (1 - _channelListHeightFactor) / 2
                          : 0,
                      width: (widget.liveTvCinemaMode ? _channelListWidth * 1.6 : _channelListWidth).clamp(220.0, MediaQuery.sizeOf(context).width * 0.92).toDouble(),
                      child: IgnorePointer(
                        ignoring: !_channelListVisible || _liveChannelQueue.isEmpty,
                        child: Material(
                          color: AppTheme.color('player_channelBackground').withOpacity(_channelListOpacity),
                          elevation: 18,
                          child: SafeArea(
                            child: Column(
                              children: [
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
                                  child: Row(
                                    children: [
                                      Icon(Icons.live_tv_rounded, color: AppTheme.color('player_button'), size: 21),
                                      const SizedBox(width: 9),
                                      Expanded(
                                        child: Text(
                                          appText('قنوات الباقة', 'Package Channels', 'Paket Kanalları'),
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 15,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ),
                                      if (AuthService.isAdmin)
                                        PopupMenuButton<String>(
                                          tooltip: 'إضافة', color: AppTheme.color('player_channelBackground'),
                                          icon: Icon(Icons.add_circle_outline_rounded, color: AppTheme.color('player_button')),
                                          onSelected: (value) { if (value == 'package') _addLivePackageFromPlayer(); if (value == 'channel') _addLiveChannelFromPlayer(); },
                                          itemBuilder: (_) => const [
                                            PopupMenuItem(value: 'package', child: Text('إضافة باقة', style: TextStyle(color: Colors.white))),
                                            PopupMenuItem(value: 'channel', child: Text('إضافة قناة', style: TextStyle(color: Colors.white))),
                                          ],
                                        ),
                                      IconButton(
                                        tooltip: appText('إغلاق', 'Close', 'Kapat'),
                                        onPressed: () => setState(() => _channelListVisible = false),
                                        icon: const Icon(Icons.close_rounded, color: Colors.white70),
                                      ),
                                    ],
                                  ),
                                ),
                                Divider(height: 1, color: AppTheme.color('player_divider')),
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
                                  child: TextField(
                                    onChanged: (value) => setState(() => _channelSearchQuery = value),
                                    style: const TextStyle(color: Colors.white, fontSize: 13),
                                    decoration: InputDecoration(
                                      hintText: 'ابحث عن قناة ضمن جميع الباقات...',
                                      hintStyle: const TextStyle(color: Colors.white54, fontSize: 12),
                                      prefixIcon: Icon(Icons.search_rounded, color: AppTheme.color('player_button'), size: 20),
                                      isDense: true,
                                      filled: true,
                                      fillColor: Colors.white.withOpacity(0.07 * _channelListOpacity),
                                      contentPadding: const EdgeInsets.symmetric(vertical: 9, horizontal: 10),
                                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(9), borderSide: BorderSide.none),
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Row(
                                    textDirection: TextDirection.ltr,
                                    children: [
                                      if (widget.liveTvCinemaMode && _livePackages.isNotEmpty)
                                        SizedBox(
                                          width: 132,
                                          child: ListView(
                                            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 5),
                                            children: _livePackages.where((package) => AuthService.isAdmin || !_hiddenLivePackageIds.contains(valueOf(package['id']))).map((package) {
                                              final packageId = package['id']?.toString() ?? '';
                                              final activePackage = packageId == _selectedLivePackageId;
                                              return Padding(
                                                padding: const EdgeInsets.only(bottom: 6),
                                                child: Material(
                                                  color: activePackage ? AppTheme.color('player_channelSelected').withOpacity(0.22 * _channelListOpacity) : AppTheme.color('player_channelBackground').withOpacity(0.65 * _channelListOpacity),
                                                  borderRadius: BorderRadius.circular(7),
                                                  child: InkWell(
                                                    onTap: () => _selectLivePackageInPlayer(packageId),
                                                    onLongPress: AuthService.isAdmin ? () => _showLivePackageActions(package) : null,
                                                    child: Padding(
                                                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
                                                      child: Row(
                                                        children: [
                                                          Expanded(child: Text(package['name']?.toString() ?? 'باقة', maxLines: 2, overflow: TextOverflow.ellipsis,
                                                            style: TextStyle(color: activePackage ? AppTheme.color('player_selectedText') : AppTheme.color('player_channelText'), fontSize: 11, fontWeight: activePackage ? FontWeight.bold : FontWeight.normal))),
                                                          if (AuthService.isAdmin && _hiddenLivePackageIds.contains(packageId))
                                                            const Icon(Icons.visibility_off_rounded, color: Colors.orangeAccent, size: 14),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              );
                                            }).toList(),
                                          ),
                                        ),
                                      if (widget.liveTvCinemaMode)
                                        VerticalDivider(width: 1, color: AppTheme.color('player_divider')),
                                      Expanded(
                                        child: ListView.separated(
                                          padding: const EdgeInsets.symmetric(vertical: 2),
                                          itemCount: _visibleLiveChannels.length,
                                    separatorBuilder: (_, __) => const SizedBox.shrink(),
                                    itemBuilder: (context, index) {
                                      final channel = _visibleLiveChannels[index];
                                      final active = valueOf(channel['id']) == _currentChannelId;
                                      final channelName = valueOf(
                                        channel['name'],
                                        appText('قناة ${index + 1}', 'Channel ${index + 1}', 'Kanal ${index + 1}'),
                                      );
                                      return Material(
                                        color: active ? AppTheme.color('player_channelSelected').withOpacity(0.16 * _channelListOpacity) : Colors.transparent,
                                        child: InkWell(
                                          onTap: () => _selectLiveChannelFromList(channel),
                                          onLongPress: AuthService.isAdmin ? () => _showLiveChannelActionsFromList(channel) : null,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                                            child: Row(
                                              children: [
                                                if (active)
                                                  Icon(Icons.equalizer_rounded, color: AppTheme.color('player_button'), size: 19)
                                                else
                                                  const Icon(Icons.play_arrow_rounded, color: Colors.white54, size: 19),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Text(
                                                    channelName,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      color: active ? AppTheme.color('player_selectedText') : AppTheme.color('player_channelText'),
                                                      fontSize: _channelListFontSize,
                                                      fontWeight: active ? FontWeight.bold : FontWeight.w500,
                                                    ),
                                                  ),
                                                ),
                                                IconButton(
                                                  tooltip: _favoriteLiveChannelIds.contains(valueOf(channel['id'])) ? 'إزالة من المفضلة' : 'إضافة للمفضلة',
                                                  visualDensity: VisualDensity.compact,
                                                  onPressed: () => _toggleLiveFavorite(channel),
                                                  icon: Icon(
                                                    _favoriteLiveChannelIds.contains(valueOf(channel['id'])) ? Icons.star_rounded : Icons.star_border_rounded,
                                                    color: AppTheme.color('player_button'),
                                                    size: 19,
                                                  ),
                                                ),
                                                if (AuthService.isAdmin && _hiddenLiveChannelIds.contains(valueOf(channel['id'])))
                                                  const Icon(Icons.visibility_off_rounded, color: Colors.orangeAccent, size: 15),
                                                if (active)
                                                  Container(
                                                    width: 6,
                                                    height: 6,
                                                    decoration: BoxDecoration(color: AppTheme.color('player_button'), shape: BoxShape.circle),
                                                  ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      );
                                          },
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (_welcomeVisible)
                      Positioned.fill(
                        child: Material(
                          color: Colors.black.withOpacity(0.78),
                          child: SafeArea(
                            child: Center(
                              child: GestureDetector(
                                onTap: () {},
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 520),
                                  child: Container(
                                    margin: const EdgeInsets.all(22),
                                    padding: const EdgeInsets.all(22),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF171717),
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(color: AppTheme.color('player_button').withOpacity(0.75), width: 1.2),
                                      boxShadow: const [
                                        BoxShadow(color: Colors.black54, blurRadius: 24, spreadRadius: 2),
                                      ],
                                    ),
                                    child: Directionality(
                                      textDirection: TextDirection.rtl,
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(Icons.waving_hand_rounded, color: AppTheme.color('player_button'), size: 34),
                                          const SizedBox(height: 10),
                                          Text(
                                            'أهلاً وسهلاً بكم',
                                            style: TextStyle(color: AppTheme.color('player_button'), fontSize: 20, fontWeight: FontWeight.bold),
                                          ),
                                          const SizedBox(height: 14),
                                          Text(
                                            _welcomeMessage,
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(color: Colors.white, height: 1.8, fontSize: 15),
                                          ),
                                          const SizedBox(height: 14),
                                          CheckboxListTile(
                                            contentPadding: EdgeInsets.zero,
                                            value: _welcomeDontShowAgain,
                                            activeColor: AppTheme.color('player_button'),
                                            checkColor: Colors.black,
                                            controlAffinity: ListTileControlAffinity.leading,
                                            title: const Text(
                                              'عدم إظهارها مرة أخرى',
                                              style: TextStyle(color: Colors.white, fontSize: 13),
                                            ),
                                            onChanged: (value) => setState(() => _welcomeDontShowAgain = value == true),
                                          ),
                                          const SizedBox(height: 8),
                                          SizedBox(
                                            width: double.infinity,
                                            child: ElevatedButton(
                                              style: ElevatedButton.styleFrom(
                                                backgroundColor: AppTheme.color('player_button'),
                                                foregroundColor: Colors.black,
                                                padding: const EdgeInsets.symmetric(vertical: 12),
                                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                              ),
                                              onPressed: _closePlaybackWelcome,
                                              child: const Text('إغلاق', style: TextStyle(fontWeight: FontWeight.bold)),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _controlButton({
    required IconData icon,
    required double size,
    required VoidCallback onTap,
    bool filled = false,
  }) {
    return Material(
      color: filled
          ? AppTheme.color('player_button').withOpacity(0.95)
          : AppTheme.color('player_panel').withOpacity(0.88),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: SizedBox(
          width: size + 12,
          height: size + 12,
          child: Icon(icon, color: AppTheme.color('player_text'), size: size),
        ),
      ),
    );
  }
}


/// Supported hosted-video providers. Pages that do not expose a public direct
/// media URL remain playable through their own interactive embed in WebView.
class ShamTVVideoProviders {
  static const Map<String, List<String>> _hosts = {
    'VOE': ['voe.sx', 'voe.to'],
    'DoodStream': ['doodstream.com', 'dood.to', 'dood.so', 'dood.la', 'dood.ws', 'dood.pm', 'dood.re'],
    'Streamtape': ['streamtape.com', 'streamtape.to', 'streamtape.net', 'streamtape.cc', 'streamtape.site'],
    'MixDrop': ['mixdrop.co', 'mixdrop.to', 'mixdrop.ag', 'mixdrop.is', 'mixdrop.bz'],
    'FileMoon': ['filemoon.sx', 'filemoon.to', 'filemoon.in'],
    'Vidoza': ['vidoza.net', 'vidoza.org'],
    'Vidmoly': ['vidmoly.to', 'vidmoly.me'],
    'StreamWish': ['streamwish.to', 'streamwish.com', 'streamwish.site'],
    'Netu.tv': ['netu.tv', 'netu.io'],
    'VK Video': ['vk.com', 'vkvideo.ru'],
    'OK.ru': ['ok.ru'],
  };

  static String? detect(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return null;
    final rawHost = uri.host.toLowerCase();
    final host = rawHost.startsWith('www.') ? rawHost.substring(4) : rawHost;
    for (final entry in _hosts.entries) {
      if (entry.value.any((domain) => host == domain || host.endsWith('.$domain'))) {
        return entry.key;
      }
    }
    return null;
  }

  /// MySeed wraps the original VOE URL in a Base64 id query parameter.
  /// Decode only known VOE hosts; leave all other URLs untouched.
  static String normalize(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return raw;
    final host = uri.host.toLowerCase();
    if (host != 'myseed.tv' && host != 'www.myseed.tv') return raw;
    final encoded = uri.queryParameters['id'];
    if (encoded == null || encoded.isEmpty) return raw;
    try {
      final decoded = utf8.decode(base64Url.decode(base64Url.normalize(encoded)));
      final target = Uri.tryParse(decoded.trim());
      if (target == null || target.scheme != 'https' || !target.hasAuthority) return raw;
      final targetHost = target.host.toLowerCase();
      if (targetHost != 'voe.sx' && targetHost != 'www.voe.sx' &&
          targetHost != 'voe.to' && targetHost != 'www.voe.to') return raw;
      return target.toString();
    } catch (_) {
      return raw;
    }
  }
}
class ShamTVServerResolverPage extends StatefulWidget {
  final String url;
  final String title;
  final Map<String, String> headers;

  const ShamTVServerResolverPage({
    super.key,
    required this.url,
    required this.title,
    this.headers = const {},
  });

  @override
  State<ShamTVServerResolverPage> createState() => _ShamTVServerResolverPageState();
}

class _ShamTVServerResolverPageState extends State<ShamTVServerResolverPage> {
  late final WebViewController controller;
  Timer? timeoutTimer;
  String currentUrl = '';
  String get providerName => ShamTVVideoProviders.detect(widget.url) ?? 'مشغّل الفيديو';
  bool checking = false;
  bool fallbackVisible = false;
  int navigationDepth = 0;
  int scanAttempts = 0;
  final Set<String> visitedUrls = <String>{};

  static const String _scanScript = r'''
(() => {
  const media = new Set();
  const frames = [];
  const addMedia = raw => {
    if (!raw || typeof raw !== 'string') return;
    try {
      const u = new URL(raw.trim(), location.href);
      if (!/^https?:$/i.test(u.protocol)) return;
      if (/\.(m3u8|mp4|m4v|mkv|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|mp3|aac|m4a|ogg|wav)(?:$|[?#])/i.test(u.href)) {
        media.add(u.href.split('#')[0]);
      }
    } catch (_) {}
  };
  document.querySelectorAll('video, audio, source').forEach(el => {
    addMedia(el.currentSrc || el.src || el.getAttribute('src') ||
      el.getAttribute('data-src') || el.getAttribute('data-file'));
  });
  try {
    performance.getEntriesByType('resource').forEach(entry => addMedia(entry.name));
  } catch (_) {}

  // Read public source metadata exposed by common HTML5 player APIs.
  // This only inspects values already exposed to the page; it does not
  // bypass DRM, authentication, encrypted media, or access controls.
  const addPlayerValue = value => {
    if (!value) return;
    if (typeof value === 'string') { addMedia(value); return; }
    if (Array.isArray(value)) { value.slice(0, 40).forEach(addPlayerValue); return; }
    if (typeof value !== 'object') return;
    Object.keys(value).slice(0, 80).forEach(key => {
      const item = value[key];
      if (/^(file|src|source|sources|hls|playlist|manifest|url|currentSrc|media)$/i.test(key)) {
        if (typeof item === 'string' || Array.isArray(item)) addPlayerValue(item);
        else if (item && typeof item === 'object') addPlayerValue(item);
      }
    });
  };
  try {
    if (typeof window.jwplayer === 'function') {
      const jw = window.jwplayer();
      if (jw) {
        if (typeof jw.getPlaylist === 'function') addPlayerValue(jw.getPlaylist());
        if (typeof jw.getConfig === 'function') addPlayerValue(jw.getConfig());
      }
    }
  } catch (_) {}
  try {
    if (window.videojs && typeof window.videojs.getPlayers === 'function') {
      Object.values(window.videojs.getPlayers()).forEach(player => {
        try {
          if (typeof player.currentSrc === 'function') addMedia(player.currentSrc());
          if (typeof player.src === 'function') addPlayerValue(player.src());
          if (typeof player.currentSources === 'function') addPlayerValue(player.currentSources());
        } catch (_) {}
      });
    }
  } catch (_) {}
  try {
    const globals = [window.player, window.theoplayer, window.kalturaPlayer,
      window.flowplayer, window.clapprPlayer, window.mangomoloPlayer];
    globals.forEach(player => {
      if (!player || typeof player !== 'object') return;
      try {
        if (typeof player.currentSrc === 'function') addMedia(player.currentSrc());
        if (typeof player.getSource === 'function') addPlayerValue(player.getSource());
        if (typeof player.getSources === 'function') addPlayerValue(player.getSources());
        if (typeof player.getConfig === 'function') addPlayerValue(player.getConfig());
        if (player.source) addPlayerValue(player.source);
        if (player.sources) addPlayerValue(player.sources);
        if (player.options) addPlayerValue(player.options);
        if (player.config) addPlayerValue(player.config);
      } catch (_) {}
    });
  } catch (_) {}
  const html = document.documentElement ? document.documentElement.innerHTML : '';
  const patterns = [
    /https?:\/\/[^\s"'<>\\]+?\.(?:m3u8|mp4|m4v|mkv|mpd|ts)(?:\?[^\s"'<>\\]*)?/ig,
    /(?:file|src|source|hls|playlist)\s*[:=]\s*["']([^"']+)["']/ig
  ];
  patterns.forEach((pattern, index) => {
    let match, count = 0;
    while ((match = pattern.exec(html)) && count++ < 80) {
      addMedia(index === 0 ? match[0] : match[1]);
    }
  });
  [...document.querySelectorAll('iframe, frame')].forEach(el => {
    const rect = el.getBoundingClientRect();
    const raw = el.src || el.getAttribute('src') || el.getAttribute('data-src');
    const hint = ((el.id || '') + ' ' + (el.className || '') + ' ' + (el.title || '')).toLowerCase();
    const ad = /advert|(^|[\s_-])(ad|ads|banner|popup|promo)([\s_-]|$)/i.test(hint);
    if (!raw || ad || (rect.width < 100 && rect.height < 70)) return;
    try {
      const u = new URL(raw, location.href);
      if (/^https?:$/.test(u.protocol)) {
        frames.push({url:u.href, score:(/player|video|embed|stream|watch/i.test(hint) ? 100000 : 0) + rect.width * rect.height});
      }
    } catch (_) {}
  });
  frames.sort((a,b) => b.score-a.score);
  return JSON.stringify({media:[...media].slice(0,40),frames:frames.slice(0,12).map(x=>x.url)});
})()
''';

  Map<String, String> _safeHeaders({String? referer}) {
    final safe = <String, String>{};
    for (final entry in widget.headers.entries) {
      if (RegExp(r'^(cookie|authorization|proxy-authorization|origin|host|content-length|connection|forwarded|x-forwarded-)', caseSensitive: false).hasMatch(entry.key)) {
        continue;
      }
      safe[entry.key] = entry.value;
    }
    if (referer != null && referer.isNotEmpty) safe['Referer'] = referer;
    return safe;
  }

  bool _validPageUrl(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasAuthority || (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.userInfo.isNotEmpty) return false;
    final host = uri.host.toLowerCase();
    return host.isNotEmpty && host != 'localhost' &&
        !host.endsWith('.localhost') && !host.endsWith('.local') &&
        !host.endsWith('.internal');
  }

  @override
  void initState() {
    super.initState();
    currentUrl = widget.url;
    visitedUrls.add(widget.url);
    controller = WebViewController();
    // Allow HTML5 players (including providers that rely on MSE) to start
    // playback after the user's tap without requiring a second native gesture.
    final webPlatform = controller.platform;
    if (webPlatform is AndroidWebViewController) {
      unawaited(webPlatform.setMediaPlaybackRequiresUserGesture(false));
    }
    controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (url) {
          currentUrl = url;
          scanAttempts = 0;
          if (mounted) setState(() => fallbackVisible = false);
        },
        onPageFinished: (url) {
          currentUrl = url;
          Future<void>.delayed(const Duration(milliseconds: 900), _inspectPage);
        },
        onWebResourceError: (error) {
          if (error.isForMainFrame == true) _showFallback();
        },
      ))
      ..loadRequest(Uri.parse(widget.url), headers: _safeHeaders());
    timeoutTimer = Timer(const Duration(seconds: 90), _showFallback);
  }

  Future<void> _inspectPage() async {
    if (!mounted || checking) return;
    checking = true;
    try {
      final raw = await controller.runJavaScriptReturningResult(_scanScript);
      dynamic decoded = raw;
      if (decoded is String) {
        decoded = jsonDecode(decoded);
        if (decoded is String) decoded = jsonDecode(decoded);
      }
      if (decoded is! Map) {
        _showFallback();
        return;
      }
      final media = decoded['media'] is List ? decoded['media'] as List : const [];
      final direct = media.map((item) => item.toString()).firstWhere(
        (url) => StreamSourceDetector.isDirectMediaUrl(url),
        orElse: () => '',
      );
      if (direct.isNotEmpty) {
        final playbackHeaders = _safeHeaders(referer: currentUrl);
        timeoutTimer?.cancel();
        if (mounted) Navigator.pop<Map<String, dynamic>>(context, {
          'url': direct,
          'headers': playbackHeaders,
        });
        return;
      }

      final frames = decoded['frames'] is List ? decoded['frames'] as List : const [];
      for (final item in frames) {
        final candidate = item.toString();
        if (!_validPageUrl(candidate) || !visitedUrls.add(candidate)) continue;
        if (navigationDepth >= 5) break;
        navigationDepth++;
        final previousUrl = currentUrl;
        await controller.loadRequest(
          Uri.parse(candidate),
          headers: _safeHeaders(referer: previousUrl),
        );
        return;
      }
      scanAttempts++;
      if (scanAttempts >= 45) {
        _showFallback();
      } else {
        Future<void>.delayed(const Duration(seconds: 2), _inspectPage);
      }
    } catch (_) {
      scanAttempts++;
      if (scanAttempts >= 45) {
        _showFallback();
      } else {
        Future<void>.delayed(const Duration(seconds: 2), _inspectPage);
      }
    } finally {
      checking = false;
    }
  }

  void _showFallback() {
    if (!mounted || fallbackVisible) return;
    setState(() => fallbackVisible = true);
  }

  void _openOriginalPage() {
    Navigator.pushReplacement(context, MaterialPageRoute(
      builder: (_) => ShamTVWebPage(
        url: widget.url,
        title: widget.title,
        headers: _safeHeaders(),
      ),
    ));
  }

  @override
  void dispose() {
    timeoutTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Keep the provider page visible and interactive. Several providers
          // require the user to press Play before the media URL is exposed.
          WebViewWidget(controller: controller),
          Positioned(
            top: 8,
            left: 8,
            right: 8,
            child: SafeArea(
              child: Row(
                children: [
                  Material(
                    color: Colors.black54,
                    shape: const CircleBorder(),
                    child: IconButton(
                      tooltip: 'رجوع',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.black.withOpacity(0.72),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      'اضغط تشغيل داخل صفحة $providerName إذا لم يبدأ تلقائياً',
                      style: TextStyle(color: Colors.white, fontSize: 11),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (fallbackVisible)
            Positioned(
              left: 14,
              right: 14,
              bottom: 18,
              child: SafeArea(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.82),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: gold.withOpacity(0.65)),
                  ),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'ما زلنا نبحث عن رابط الفيديو. شغّل الفيديو من الصفحة، ثم أعد الفحص.',
                          style: TextStyle(color: Colors.white, fontSize: 12),
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          setState(() {
                            fallbackVisible = false;
                            scanAttempts = 0;
                          });
                          _inspectPage();
                        },
                        child: Text('إعادة الفحص', style: TextStyle(color: gold)),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

}


class ShamTVWebPage extends StatefulWidget {
  final String url;
  final String title;
  final Map<String, String> headers;
  final bool playerOnly;
  final bool returnToPlayer;
  final ValueChanged<List<Map<String, dynamic>>>? onSourcesDetected;
  const ShamTVWebPage({super.key, required this.url, required this.title, this.headers = const {}, this.playerOnly = false, this.returnToPlayer = false, this.onSourcesDetected});
  @override
  State<ShamTVWebPage> createState() => _ShamTVWebPageState();
}
class _ShamTVWebPageState extends State<ShamTVWebPage> {
  late final WebViewController controller;
  bool inspectingSources = false;

  static const String _playerOnlyScript = r'''
(() => {
  const score = (el) => {
    const tag = el.tagName.toLowerCase();
    const rect = el.getBoundingClientRect();
    const style = getComputedStyle(el);
    const src = (el.getAttribute('src') || el.getAttribute('data-src') || el.getAttribute('data-lazy-src') || el.getAttribute('data') || '').toLowerCase();
    const classes = typeof el.className === 'string' ? el.className : '';
    const hint = ((el.id || '') + ' ' + classes + ' ' + (el.getAttribute('title') || '') + ' ' + src).toLowerCase();
    const adLike = /(^|[\\s_-])(ad|ads|advert|banner|promo|popup|sponsor|tracking)([\\s_-]|$)/i.test(hint);
    const visible = rect.width > 100 && rect.height > 70 &&
      rect.bottom > 0 && rect.right > 0 && rect.top < innerHeight && rect.left < innerWidth &&
      style.display !== 'none' && style.visibility !== 'hidden' && style.opacity !== '0';
    if (!visible || adLike) return -1;
    const area = Math.min(rect.width, innerWidth) * Math.min(rect.height, innerHeight);
    const playerHint = /player|video|embed|stream|watch|hls|movie/i.test(hint) ? 50000 : 0;
    const tagPriority = tag === 'video' ? 300000 : tag === 'iframe' ? 100000 : 50000;
    return tagPriority + playerHint + area;
  };
  const candidates = [...document.querySelectorAll('video, iframe, embed, object')]
    .map(el => ({el, score: score(el)}))
    .filter(item => item.score >= 0)
    .sort((a, b) => b.score - a.score);
  const chosen = candidates.length ? candidates[0].el : null;
  if (chosen) {
    let node = chosen;
    let depth = 0;
    while (node && node !== document.body && depth++ < 8) {
      const parent = node.parentElement;
      if (!parent) break;
      [...parent.children].forEach(sibling => {
        if (sibling !== node) sibling.style.setProperty('display', 'none', 'important');
      });
      node.style.setProperty('display', 'block', 'important');
      node.style.setProperty('visibility', 'visible', 'important');
      node.style.setProperty('opacity', '1', 'important');
      node.style.setProperty('width', '100%', 'important');
      node.style.setProperty('height', '100%', 'important');
      node.style.setProperty('max-width', 'none', 'important');
      node.style.setProperty('max-height', 'none', 'important');
      node.style.setProperty('margin', '0', 'important');
      node.style.setProperty('padding', '0', 'important');
      node.style.setProperty('position', 'relative', 'important');
      node = parent;
    }
    chosen.style.setProperty('width', '100vw', 'important');
    chosen.style.setProperty('height', '100vh', 'important');
    chosen.style.setProperty('max-width', '100vw', 'important');
    chosen.style.setProperty('max-height', '100vh', 'important');
    chosen.style.setProperty('border', '0', 'important');
  }
  document.documentElement.style.setProperty('width', '100%', 'important');
  document.documentElement.style.setProperty('height', '100%', 'important');
  document.documentElement.style.setProperty('margin', '0', 'important');
  document.documentElement.style.setProperty('padding', '0', 'important');
  document.documentElement.style.setProperty('overflow', 'hidden', 'important');
  document.documentElement.style.setProperty('background', '#000', 'important');
  document.body.style.setProperty('width', '100%', 'important');
  document.body.style.setProperty('height', '100%', 'important');
  document.body.style.setProperty('margin', '0', 'important');
  document.body.style.setProperty('padding', '0', 'important');
  document.body.style.setProperty('overflow', 'hidden', 'important');
  document.body.style.setProperty('background', '#000', 'important');
})();
''';

  static const String _sourceScanScript = r'''
(() => {
  const found = new Map();
  const add = (raw, kind, label) => {
    if (!raw || typeof raw !== 'string') return;
    let url;
    try { url = new URL(raw.trim(), location.href).href; } catch (_) { return; }
    if (!/^https?:\/\//i.test(url) || url.length > 4096) return;
    const key = url.split('#')[0];
    const path = (() => { try { return new URL(key).pathname.toLowerCase(); } catch (_) { return ''; } })();
    const direct = /\.(m3u8|mp4|mkv|m4v|mov|webm|avi|mpd|ts)(?:$)/i.test(path);
    const old = found.get(key);
    if (!old || (direct && !old.direct)) found.set(key, {
      url: key, kind: direct ? 'media' : kind,
      label: label || (direct ? 'رابط فيديو مباشر' : 'صفحة تضمين'), direct: direct
    });
  };

  document.querySelectorAll('video[src], video[data-src], video source[src], video source[data-src], audio[src], audio source[src], source[src], source[data-src]').forEach(el => {
    add(el.src || el.getAttribute('src') || el.getAttribute('data-src'), 'media', 'وسم فيديو/مصدر');
  });
  document.querySelectorAll('iframe[src], iframe[data-src], iframe[data-lazy-src], frame[src], frame[data-src]').forEach(el => {
    add(el.src || el.getAttribute('src') || el.getAttribute('data-src') || el.getAttribute('data-lazy-src') || el.getAttribute('data-url'), 'iframe', 'إطار تضمين');
  });
  document.querySelectorAll('embed[src], object[data]').forEach(el => {
    add(el.src || el.data || el.getAttribute('src') || el.getAttribute('data'), 'embed', 'مشغل مضمّن');
  });
  document.querySelectorAll('a[href]').forEach(el => {
    const href = el.href || el.getAttribute('href');
    if (href && /\.(m3u8|mp4|mkv|m4v|mov|webm|avi|mpd)(?:$|[?#])/i.test(href)) {
      add(href, 'media', 'رابط فيديو');
    }
  });
  try {
    performance.getEntriesByType('resource').forEach(entry => {
      if (/\.(m3u8|mp4|mkv|m4v|mov|webm|avi|mpd)(?:$|[?#])/i.test(entry.name)) {
        add(entry.name, 'media', 'مورد فيديو محمّل');
      }
    });
  } catch (_) {}

  const html = document.documentElement ? document.documentElement.innerHTML : '';
  const patterns = [
    /https?:\/\/[^\s"'<>\\]+\.(?:m3u8|mp4|mkv|mpd)(?:\?[^\s"'<>\\]*)?/ig,
    /(?:file|src|source|hls|mp4|playlist)\s*[:=]\s*["']([^"']+)["']/ig
  ];
  patterns.forEach((pattern, index) => {
    let match, count = 0;
    while ((match = pattern.exec(html)) && count++ < 100) {
      add(index === 0 ? match[0] : match[1], 'media', 'عنوان ضمن إعدادات الصفحة');
    }
  });
  return JSON.stringify(Array.from(found.values()).slice(0, 80));
})()
''';

  Future<void> _inspectPageSources() async {
    if (inspectingSources) return;
    setState(() => inspectingSources = true);
    try {
      final result = await controller.runJavaScriptReturningResult(_sourceScanScript);
      dynamic decoded = result;
      if (decoded is String) {
        decoded = jsonDecode(decoded);
        if (decoded is String) decoded = jsonDecode(decoded);
      }
      final entries = decoded is List
          ? decoded.whereType<Map>().map((item) => Map<String, dynamic>.from(item)).toList()
          : <Map<String, dynamic>>[];
      if (!mounted) return;
      widget.onSourcesDetected?.call(entries);
      if (entries.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لم نعثر على روابط فيديو ظاهرة في الصفحة حالياً. جرّب تشغيل الفيديو ثم افحص مرة أخرى.')),
        );
        return;
      }
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: panel,
        builder: (sheetContext) => SafeArea(
          child: SizedBox(
            height: MediaQuery.of(sheetContext).size.height * 0.65,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(children: [
                    Icon(Icons.travel_explore, color: gold),
                    const SizedBox(width: 10),
                    Expanded(child: Text('الروابط المكتشفة (' + entries.length.toString() + ')',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16))),
                  ]),
                ),
                const Divider(height: 1),
                Expanded(child: ListView.separated(
                  itemCount: entries.length,
                  separatorBuilder: (_, __) => const Divider(height: 1, color: Colors.white10),
                  itemBuilder: (context, index) {
                    final item = entries[index];
                    final url = valueOf(item['url']);
                    final direct = item['direct'] == true ||
                        StreamSourceDetector.isDirectMediaUrl(url);
                    final host = Uri.tryParse(url)?.host ?? url;
                    return ListTile(
                      leading: Icon(direct ? Icons.video_file : Icons.web, color: direct ? Colors.greenAccent : gold),
                      title: Text(valueOf(item['label'], direct ? 'رابط فيديو مباشر' : 'صفحة تضمين'),
                        style: const TextStyle(color: Colors.white)),
                      subtitle: Text(StreamSourceDetector.sourceName(url) + ' • ' + host, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white60, fontSize: 11)),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'نسخ الرابط',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.copy, color: Colors.white70, size: 20),
                            onPressed: () async {
                              await Clipboard.setData(ClipboardData(text: url));
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('تم نسخ الرابط')),
                                );
                              }
                            },
                          ),
                          Icon(direct ? Icons.play_circle_outline : Icons.open_in_browser, color: gold),
                        ],
                      ),
                      onTap: () async {
                        Navigator.pop(sheetContext);
                        if (direct) {
                          await Navigator.push(context, MaterialPageRoute(
                            builder: (_) => ShamTVPlayerPage(url: url, title: widget.title),
                          ));
                        } else {
                          await controller.loadRequest(Uri.parse(url));
                        }
                      },
                    );
                  },
                )),
              ],
            ),
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر فحص روابط الصفحة: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => inspectingSources = false);
    }
  }
  int progress = 0;
  bool canGoBack = false;
  bool canGoForward = false;
  String? pageError;
  @override
  void initState() {
    super.initState();
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setNavigationDelegate(NavigationDelegate(
        onProgress: (value) {
          if (mounted) setState(() => progress = value);
        },
        onPageStarted: (_) {
          if (mounted) setState(() => pageError = null);
        },
        onPageFinished: (_) async {
          // Keep HTML5 video inline and visible in the embedded player.
          try {
            await controller.runJavaScript("document.querySelectorAll('video').forEach(v => { v.playsInline = true; v.setAttribute('playsinline', ''); v.setAttribute('webkit-playsinline', ''); v.controls = true; v.style.maxWidth = '100vw'; v.style.maxHeight = '100vh'; v.style.objectFit = 'contain'; });");
          } catch (_) {}
          if (widget.playerOnly) {
            try { await controller.runJavaScript(_playerOnlyScript); } catch (_) {}
          }
          final back = await controller.canGoBack();
          final forward = await controller.canGoForward();
          if (mounted) setState(() {
            canGoBack = back;
            canGoForward = forward;
            progress = 100;
          });
        },
        onWebResourceError: (error) {
          if (error.isForMainFrame == true && mounted) {
            setState(() => pageError =
                'تعذر تحميل الصفحة. تحقق من اتصال الإنترنت أو جرّب سيرفراً آخر.');
          }
        },
      ))
      ..loadRequest(Uri.parse(widget.url), headers: widget.headers);
    if (widget.playerOnly) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky));
      unawaited(SystemChrome.setPreferredOrientations(const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]));
    }
  }

  @override
  void dispose() {
    if (widget.playerOnly && !widget.returnToPlayer) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      unawaited(applyAppOrientationPolicy());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.playerOnly) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Stack(fit: StackFit.expand, children: [
          WebViewWidget(controller: controller),
          Positioned(
            top: 8, left: 8,
            child: SafeArea(child: Material(
              color: Colors.black54,
              shape: const CircleBorder(),
              child: IconButton(
                tooltip: 'إغلاق المشغل',
                onPressed: () => Navigator.maybePop(context),
                icon: const Icon(Icons.arrow_back, color: Colors.white),
              ),
            )),
          ),
        ]),
      );
    }
    return Directionality(
      textDirection: appLocaleNotifier.value.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: bg,
          title: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          actions: [
            IconButton(tooltip: 'رجوع', onPressed: canGoBack ? () => controller.goBack() : null,
                icon: const Icon(Icons.arrow_back)),
            IconButton(tooltip: 'تقدم', onPressed: canGoForward ? () => controller.goForward() : null,
                icon: const Icon(Icons.arrow_forward)),
            IconButton(tooltip: 'تحديث', onPressed: () => controller.reload(),
                icon: const Icon(Icons.refresh)),
            IconButton(tooltip: 'فحص روابط البث', onPressed: inspectingSources ? null : _inspectPageSources,
                icon: inspectingSources ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.travel_explore)),
          ],
        ),
        body: Column(children: [
          if (progress < 100)
            LinearProgressIndicator(value: progress / 100, color: gold, backgroundColor: panel),
          Expanded(
            child: pageError != null
                ? Center(child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(pageError!, textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white70)),
                  ))
                : WebViewWidget(controller: controller),
          ),
        ]),
      ),
    );
  }
}

class ShamTVSearch extends SearchDelegate {
  String categoryFilter = 'الكل';
  String yearFilter = '';
  List<String> availableCategories = ['الكل'];

  Future<List<Map<String, dynamic>>> searchContent() async {
    final movieResults = await SupabaseService.getMovies();
    final seriesResults = await SupabaseService.getSeries();

    final allResults = [
      ...movieResults.map((item) => {...item, '_isSeries': false}),
      ...seriesResults.map((item) => {...item, '_isSeries': true}),
    ];

    final categories = <String>{'الكل'};
    for (final item in allResults) {
      categories.addAll(valueOf(item['category'])
          .split(RegExp(r'[,،|;؛]+'))
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty));
    }
    availableCategories = categories.toList()..sort((a, b) {
      if (a == 'الكل') return -1;
      if (b == 'الكل') return 1;
      return a.compareTo(b);
    });

    final searchText = query.trim().toLowerCase();

    if (searchText.isEmpty && categoryFilter == 'الكل' && yearFilter.trim().isEmpty) return [];

    return allResults.where((item) {
      final searchable = [valueOf(item['title']), valueOf(item['category']), valueOf(item['release_year']), valueOf(item['description'])].join(' ').toLowerCase();
      final matchesText = searchText.isEmpty || searchable.contains(searchText);
      final itemCategories = valueOf(item['category'])
          .split(RegExp(r'[,،|]'))
          .map((value) => value.trim());
      final matchesCategory = categoryFilter == 'الكل' || itemCategories.contains(categoryFilter);
      final matchesYear = yearFilter.trim().isEmpty || valueOf(item['release_year']).contains(yearFilter.trim());
      return matchesText && matchesCategory && matchesYear;
    }).toList();
  }

  @override
  String get searchFieldLabel => 'ابحث عن فيلم أو مسلسل';


  Future<void> openFilters(BuildContext context) async {
    final currentMovies = await SupabaseService.getMovies();
    final currentSeries = await SupabaseService.getSeries();
    final categorySet = <String>{'الكل'};
    for (final item in [...currentMovies, ...currentSeries]) {
      categorySet.addAll(valueOf(item['category'])
          .split(RegExp(r'[,،|;؛]+'))
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty));
    }
    availableCategories = categorySet.toList()..sort((a, b) {
      if (a == 'الكل') return -1;
      if (b == 'الكل') return 1;
      return a.compareTo(b);
    });
    final yearController = TextEditingController(text: yearFilter);
    var selectedCategory = categoryFilter;
    await showDialog<void>(context: context, builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) => AlertDialog(
        backgroundColor: panel, title: Text(appText('تصفية البحث', 'Search Filters', 'Arama Filtreleri'), style: TextStyle(color: gold)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButtonFormField<String>(
            value: selectedCategory, dropdownColor: panel,
            decoration: InputDecoration(labelText: 'التصنيف', labelStyle: TextStyle(color: Colors.white70)),
            items: availableCategories
              .map((value) => DropdownMenuItem(value: value, child: Text(value, style: TextStyle(color: Colors.white)))).toList(),
            onChanged: (value) => setDialogState(() => selectedCategory = value ?? 'الكل')),
          const SizedBox(height: 12),
          TextField(controller: yearController, keyboardType: TextInputType.number, style: TextStyle(color: Colors.white),
            decoration: const InputDecoration(labelText: 'سنة الإصدار', hintText: 'مثال: 2026')),
        ]),
        actions: [
          TextButton(onPressed: () { categoryFilter = 'الكل'; yearFilter = ''; Navigator.pop(dialogContext); }, child: Text(appText('مسح التصفية', 'Clear Filters', 'Filtreleri Temizle'))),
          FilledButton(style: FilledButton.styleFrom(backgroundColor: gold, foregroundColor: Colors.white),
            onPressed: () { categoryFilter = selectedCategory; yearFilter = yearController.text; Navigator.pop(dialogContext); },
            child: Text(appText('تطبيق', 'Apply', 'Uygula'))),
        ],
      ),
    ));
    yearController.dispose();
    showResults(context);
  }

  @override
  List<Widget> buildActions(BuildContext context) => [
    IconButton(tooltip: 'تصفية حسب التصنيف والسنة', onPressed: () => openFilters(context),
      icon: Icon(Icons.tune, color: categoryFilter != 'الكل' || yearFilter.isNotEmpty ? gold : Colors.white)),
    IconButton(onPressed: () { query = ''; showSuggestions(context); }, icon: const Icon(Icons.clear)),
  ];

  @override
  Widget buildLeading(BuildContext context) {
    return IconButton(
      onPressed: () => close(context, null),
      icon: const Icon(Icons.arrow_back),
    );
  }

  Widget results(BuildContext context) {
    if (query.trim().isEmpty && categoryFilter == 'الكل' && yearFilter.trim().isEmpty) {
      return FutureBuilder<List<String>>(
        future: () async {
          final movies = await SupabaseService.getMovies();
          final series = await SupabaseService.getSeries();
          final categories = <String>{};
          for (final item in [...movies, ...series]) {
            categories.addAll(valueOf(item['category'])
                .split(RegExp(r'[,،|;؛]+'))
                .map((value) => value.trim())
                .where((value) => value.isNotEmpty));
          }
          return categories.toList()..sort();
        }(),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return Center(child: CircularProgressIndicator(color: gold));
          }
          final categories = snapshot.data ?? [];
          if (categories.isEmpty) {
            return Center(
              child: Text('ما في تصنيفات متوفرة حالياً', style: TextStyle(color: Colors.white70)),
            );
          }
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text('اختر تصنيفاً', style: TextStyle(color: gold, fontSize: 18, fontWeight: FontWeight.bold)),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: categories.map((category) => ActionChip(
                  label: Text(category, style: TextStyle(color: Colors.white)),
                  backgroundColor: panel,
                  side: BorderSide(color: gold.withOpacity(0.45)),
                  onPressed: () {
                    categoryFilter = category;
                    showResults(context);
                  },
                )).toList(),
              ),
            ],
          );
        },
      );
    }

    return FutureBuilder<List<Map<String, dynamic>>>(
      future: searchContent(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return Center(
            child: CircularProgressIndicator(color: gold),
          );
        }

        if (snapshot.hasError) {
          return Center(
            child: Text(
              'حدث خطأ أثناء البحث',
              style: TextStyle(color: Colors.white70),
            ),
          );
        }

        final items = snapshot.data ?? [];

        if (items.isEmpty) {
          return Center(
            child: Text(
              'لا توجد نتائج',
              style: TextStyle(color: Colors.white70),
            ),
          );
        }

        return ListView.builder(
          itemCount: items.length,
          itemBuilder: (context, index) {
            final item = items[index];
            final poster = valueOf(item['poster_url']);

            final isSeries = item['_isSeries'] == true;

            return ListTile(
              leading: SizedBox(
                width: 48,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: poster.isEmpty
                      ? Icon(Icons.movie, color: gold)
                      : Image.network(
                          poster,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) {
                            return Icon(
                              Icons.movie,
                              color: gold,
                            );
                          },
                        ),
                ),
              ),
              title: Text(
                valueOf(item['title'], appText('بدون عنوان', 'Untitled', 'Başlıksız')),
                style: TextStyle(color: Colors.white),
              ),
              subtitle: Text(
                isSeries ? appText('مسلسل', 'Series', 'Dizi') : appText('فيلم', 'Movie', 'Film'),
                style: TextStyle(color: gold),
              ),
              onTap: () {
                close(context, null);
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => DetailsPage(
                      item: item,
                      isSeries: isSeries,
                    ),
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  @override
  Widget buildResults(BuildContext context) {
    return results(context);
  }

  @override
  Widget buildSuggestions(BuildContext context) {
    return results(context);
  }
}

// آخر تعديل: إصلاح مراجع ألوان الصفحات العامة والتفاصيل والإعدادات والقنوات خارج صفحة الباقات | التاريخ: 2026-11-21 | الوقت: 23:50:00 بتوقيت تركيا

// ShamTV - آخر تعديل: استعادة الملف الأساسي وإضافة دعم الترجمات الخارجية وروابط البث الموسعة ومعالجة بدء التشغيل دون اتصال | التاريخ والوقت: 22/11/2026، 01:15 بتوقيت تركيا.
