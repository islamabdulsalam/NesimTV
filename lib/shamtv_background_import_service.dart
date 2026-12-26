import 'series_metadata_repair.dart';
import 'season_numbers.dart';
import 'series_repair_report.dart';
import 'dart:convert';
import 'dart:ui' show DartPluginRegistrant;
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';
import 'package:permission_handler/permission_handler.dart';
import 'admin_auth_service.dart';
import 'content_category_import_service.dart';
import 'content_page_import_service.dart';
import 'stream_source_detector.dart';

const _jobKey = 'shamtv_background_import_job';
const _workName = 'shamtv_content_import';
const _scanWorkName = 'shamtv_content_scan';
String _jobStorageKey(String id) => '${_jobKey}_${id}';
const _taskName = 'shamtv_content_import';

@pragma('vm:entry-point')
void shamtvImportCallbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    DartPluginRegistrant.ensureInitialized();
    if (task != _taskName) return true;
    final jobId = inputData?['job_id']?.toString();
    try {
      final previousJob = jobId == null
          ? null
          : await ShamTVBackgroundImportService.job(jobId);
      final recoveringConnection = previousJob?['error'] != null;
      await ShamTVBackgroundImportService._status(
        'running',
        message: recoveringConnection
            ? 'عاد الاتصال؛ جارٍ استئناف الاستيراد من آخر نقطة محفوظة'
            : 'تم تشغيل عامل الاستيراد بالخلفية، جارٍ التحقق من جلسة الإدارة',
        clearError: recoveringConnection,
        expectedJobId: jobId,
      );
      final ok = await AuthService.initialize();
      if (!ok) {
        final initializationError = AuthService.initializationError ?? '';
        final transientConnectionFailure = RegExp(
          r'(SocketException|Failed host lookup|ClientException|TimeoutException|HandshakeException|Connection reset|Network is unreachable|connection timed out|No address associated with hostname)',
          caseSensitive: false,
        ).hasMatch(initializationError);
        if (transientConnectionFailure) {
          await ShamTVBackgroundImportService._status(
            'failed',
            error: 'انقطع الاتصال بالخادم مؤقتاً؛ ستُعاد محاولة الاستيراد تلقائياً عند عودة الاتصال.',
            message: 'بانتظار عودة الاتصال لاستئناف الاستيراد من آخر نقطة محفوظة.',
            expectedJobId: jobId,
          );
          return false;
        }
        await ShamTVBackgroundImportService._status(
          'failed',
          expectedJobId: jobId,
          error: 'تعذرت تهيئة جلسة المدير. افتح التطبيق وسجّل الدخول ثم أعد المحاولة.',
        );
        return true;
      }
      if (!AuthService.isAdmin) {
        await ShamTVBackgroundImportService._status('failed',
          expectedJobId: jobId,
          error: 'انتهت جلسة المدير أو لم تعد صالحة. افتح التطبيق وسجّل الدخول ثم أعد المحاولة.');
        // Do not retry authorization failures; later queued jobs can proceed.
        return true;
      }
      await ShamTVBackgroundImportService._run(inputData?['job_id']?.toString());
      return true;
    } catch (e) {
      await ShamTVBackgroundImportService._status('failed', error: e.toString(), expectedJobId: inputData?['job_id']?.toString());
      // Ask WorkManager to retry transient failures. The job checkpoint is
      // persisted after each completed item, and writes are idempotent.
      return false;
    }
  });
}

class ShamTVBackgroundImportService {
  static bool _initialized = false;

  static Future<void> initialize() async {
    if (_initialized) return;
    await Workmanager().initialize(shamtvImportCallbackDispatcher);
    _initialized = true;
  }

  static Future<List<Map<String, dynamic>>> jobs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final legacy = prefs.getString(_jobKey);
    if (legacy != null) {
      try {
        final old = Map<String, dynamic>.from(jsonDecode(legacy) as Map);
        final id = old['id']?.toString();
        if (id != null && id.isNotEmpty) await prefs.setString(_jobStorageKey(id), legacy);
        await prefs.remove(_jobKey);
      } catch (_) {}
    }
    final result = <Map<String, dynamic>>[];
    for (final key in prefs.getKeys().where((key) => key.startsWith('${_jobKey}_'))) {
      final raw = prefs.getString(key);
      if (raw == null) continue;
      try { result.add(Map<String, dynamic>.from(jsonDecode(raw) as Map)); } catch (_) {}
    }
    result.sort((a, b) => (b['started_at'] ?? '').toString().compareTo((a['started_at'] ?? '').toString()));
    return result;
  }

  /// Removes only terminal job-history records. Active and queued jobs are
  /// deliberately preserved, and imported media/package records are untouched.
  static Future<int> clearFinishedJobs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    const finishedStatuses = {'completed', 'failed', 'cancelled'};
    final keys = prefs.getKeys()
        .where((key) => key.startsWith('${_jobKey}_'))
        .toList();
    var removed = 0;
    for (final key in keys) {
      final raw = prefs.getString(key);
      if (raw == null) continue;
      try {
        final job = Map<String, dynamic>.from(jsonDecode(raw) as Map);
        final status = job['status']?.toString();
        final pending = (job['pending_duplicates'] as List? ?? []);
        final hasUnresolved = pending.any((entry) => entry is Map && entry['resolved'] != true);
        if (finishedStatuses.contains(status) && !hasUnresolved) {
          await prefs.remove(key);
          removed++;
        }
      } catch (_) {
        // Leave unreadable records untouched rather than risk deleting data.
      }
    }
    // Also clean up the legacy single-job key only when it is terminal.
    final legacy = prefs.getString(_jobKey);
    if (legacy != null) {
      try {
        final job = Map<String, dynamic>.from(jsonDecode(legacy) as Map);
        final pending = (job['pending_duplicates'] as List? ?? []);
        final hasUnresolved = pending.any((entry) => entry is Map && entry['resolved'] != true);
        if (finishedStatuses.contains(job['status']?.toString()) && !hasUnresolved) {
          await prefs.remove(_jobKey);
          removed++;
        }
      } catch (_) {}
    }
    return removed;
  }

  static Future<Map<String, dynamic>?> currentJob() async {
    final all = await jobs();
    // Show the actively running job before newer jobs waiting in the queue.
    for (final job in all) {
      if (job['status'] == 'running') return job;
    }
    for (final job in all) {
      if (job['status'] == 'queued') return job;
    }
    return all.isEmpty ? null : all.first;
  }

  static Future<Map<String, dynamic>?> job(String id) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    var raw = prefs.getString(_jobStorageKey(id));
    // ترحيل المهمة القديمة ذات المفتاح المفرد حتى لا تضيع عند تحديث التطبيق.
    if (raw == null) {
      final legacy = prefs.getString(_jobKey);
      if (legacy != null) {
        try {
          final old = Map<String, dynamic>.from(jsonDecode(legacy) as Map);
          if (old['id']?.toString() == id) {
            raw = legacy;
            await prefs.setString(_jobStorageKey(id), legacy);
            await prefs.remove(_jobKey);
          }
        } catch (_) {}
      }
    }
    if (raw == null) return null;
    try { return Map<String, dynamic>.from(jsonDecode(raw) as Map); } catch (_) { return null; }
  }

  static Future<void> start({
    required List<Map<String, dynamic>> items,
    required List<String> packageIds,
    required String contentType,
    required List<String> categories,
    required bool publish,
    required bool monitorSeries,
    required bool monitorMovies,
    required int seriesMonitorInterval,
    required int movieMonitorInterval,
    required String categoryUrl,
    int pageLimit = 1,
    bool scanOnly = false,
  }) async {
    if ((items.isEmpty && categoryUrl.trim().isEmpty) || (!scanOnly && packageIds.isEmpty)) {
      throw Exception('أدخل رابط القسم واختر باقة واحدة على الأقل');
    }
    if (pageLimit != 0 && (pageLimit < 1 || pageLimit > 100)) throw Exception('عدد الصفحات يجب أن يكون بين 1 و100، أو اختر جلب القسم بالكامل');
    await initialize();
    final notificationPermission = await Permission.notification.request();
    if (!notificationPermission.isGranted) {
      throw Exception('يجب السماح بإشعارات ShamTV حتى يظهر إشعار الاستيراد أثناء العمل بالخلفية');
    }
    final job = <String, dynamic>{
      'id': DateTime.now().microsecondsSinceEpoch.toString(),
      'status': 'queued', 'content_type': contentType,
      'items': items, 'scan_in_background': items.isEmpty, 'scan_only': scanOnly,
      'page_limit': pageLimit, 'package_ids': packageIds, 'categories': categories,
      'publish': publish, 'monitor_series': monitorSeries, 'monitor_movies': monitorMovies,
      'series_monitor_interval': seriesMonitorInterval,
      'movie_monitor_interval': movieMonitorInterval, 'category_url': categoryUrl,
      'total': items.length, 'processed': 0, 'imported': 0, 'duplicates': 0,
      'failed': 0, 'pending_duplicates': <Map<String, dynamic>>[], 'scan_progress': 0, 'phase': items.isEmpty ? 'scan' : 'import',
      'message': items.isEmpty ? 'بانتظار فحص رابط القسم بالخلفية' : 'بانتظار بدء الاستيراد',
      'started_at': DateTime.now().toIso8601String(),
      'work_unique_name': 'shamtv_job_${DateTime.now().microsecondsSinceEpoch}',
    };
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_jobStorageKey(job['id'].toString()), jsonEncode(job));
    try {
      // Every job gets its own WorkManager identity. A previous stuck scan/import
      // can no longer absorb or replace a newly submitted job.
      final workName = job['work_unique_name'].toString();
      await Workmanager().registerOneOffTask(
        workName, _taskName,
        inputData: {'job_id': job['id']},
        tag: 'shamtv_content_jobs',
        existingWorkPolicy: ExistingWorkPolicy.replace,
        constraints: Constraints(networkType: NetworkType.connected),
        foregroundServiceConfig: ForegroundServiceConfig(
          notificationTitle: 'ShamTV',
          notificationText: 'جارٍ استيراد المحتوى في الخلفية',
          notificationChannelId: 'shamtv_imports',
          notificationChannelName: 'استيراد المحتوى',
          notificationId: 7314 + (int.tryParse(job['id'].toString()) ?? 0) % 10000,
          foregroundServiceType: ForegroundServiceType.dataSync,
        ),
      );
    } catch (e) {
      await _status('failed', error: e.toString(), expectedJobId: job['id']?.toString());
      rethrow;
    }
  }

  static String _uniqueNameForJob(Map<String, dynamic> job) {
    final stored = job['work_unique_name']?.toString();
    if (stored != null && stored.isNotEmpty) return stored;
    // Compatibility with jobs created by older app versions.
    return job['scan_only'] == true ? _scanWorkName : _workName;
  }

  static Future<void> refreshWorkState(String id) async {
    final job = await ShamTVBackgroundImportService.job(id);
    if (job == null || !['queued', 'running'].contains(job['status'])) return;
    try {
      final info = await Workmanager().getWorkInfo(_uniqueNameForJob(job));
      if (info == null) return;
      if (info.state == WorkState.running && job['status'] != 'running') {
        await _status('running', message: 'بدأ عامل الخلفية تنفيذ المهمة', expectedJobId: id);
      } else if (info.state == WorkState.failed || info.state == WorkState.cancelled) {
        await _status('failed',
          error: info.state == WorkState.failed
              ? 'فشل نظام أندرويد في تشغيل مهمة الخلفية. أعد المحاولة.'
              : 'ألغى نظام أندرويد مهمة الخلفية قبل اكتمالها. أعد المحاولة.',
          message: 'توقفت مهمة الخلفية قبل بدء الفحص أو إكمال الاستيراد.',
          expectedJobId: id);
      } else if (info.state == WorkState.succeeded && ['queued', 'running'].contains(job['status'])) {
        await _status('failed',
          error: 'انتهى عامل الخلفية دون تسجيل اكتمال المهمة. أعد المحاولة.',
          message: 'لم يتم تأكيد اكتمال الفحص أو الاستيراد.',
          expectedJobId: id);
      }
    } catch (_) {
      // Keep local status intact if the platform query is temporarily unavailable.
    }
  }

  static Future<void> cancelJob(String id) async {
    final job = await ShamTVBackgroundImportService.job(id);
    if (job != null) {
      try { await Workmanager().cancelByUniqueName(_uniqueNameForJob(job)); } catch (_) {}
    }
    await _status('cancelled', message: 'تم إيقاف الاستيراد وإلغاء مهمة الخلفية', expectedJobId: id);
  }

  static Future<void> cancel() async {
    final active = await currentJob();
    if (active != null && ['queued', 'running'].contains(active['status'])) {
      await cancelJob(active['id'].toString());
    }
  }

  static Future<void> _save(Map<String, dynamic> job) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_jobStorageKey(job['id'].toString()), jsonEncode(job));
  }

  static Future<bool> _saveIfCurrent(Map<String, dynamic> job, String expectedJobId) async {
    final latest = await ShamTVBackgroundImportService.job(expectedJobId);
    if (latest == null || latest['id']?.toString() != expectedJobId || !['queued', 'running'].contains(latest['status'])) return false;
    await _save(job);
    return true;
  }

  static Future<void> _status(String value, {String? error, String? message, String? expectedJobId, bool clearError = false}) async {
    final job = expectedJobId == null ? await currentJob() : await ShamTVBackgroundImportService.job(expectedJobId);
    if (job == null || (expectedJobId != null && job['id']?.toString() != expectedJobId) || (job['status'] == 'cancelled' && value != 'cancelled')) return;
    job['status'] = value;
    if (error != null) job['error'] = error;
    if (clearError) job.remove('error');
    if (message != null) job['message'] = message;
    job['updated_at'] = DateTime.now().toIso8601String();
    await _save(job);
  }

  static String _normalize(String value) => value.toLowerCase()
      .replaceAll(RegExp(r'[\u064B-\u065F\u0670]'), '')
      .replaceAll('أ', 'ا').replaceAll('إ', 'ا').replaceAll('آ', 'ا')
      .replaceAll('ى', 'ي')
      .replaceAll('ـ', '').replaceAll(RegExp(r'[^a-z0-9\u0600-\u06FF]+'), '');

  static String _comparisonTitle(String value) => _normalize(normalizeSeasonWords(value)).replaceAll(
      RegExp(r'(?:الموسم|موسم|season|الجزء|part)(?:الاول|الثاني|الثالث|الرابع|الخامس|السادس|السابع|الثامن|التاسع|العاشر|\d+)?'),
      '');

  // Read an explicit season/part number from Arabic or English titles and source URLs.
  static int? _extractSeasonNumber(String value) => titledSeason(value);

  static dynamic _nullIfEmpty(dynamic value) {
    final s = value?.toString().trim() ?? '';
    return s.isEmpty ? null : s;
  }

  // Persist playback servers in small idempotent batches. If Android stops the
  // worker mid-write, the next run checks existing URLs and safely continues.
  static Future<void> _insertPlaybackServerRows(
    List<Map<String, dynamic>> rows, {
    required String parentColumn,
    required String parentId,
  }) async {
    if (rows.isEmpty) return;
    final existingRows = await _retryWrite(() => AuthService.client
        .from('playback_servers')
        .select('stream_url')
        .eq(parentColumn, parentId));
    final knownUrls = existingRows
        .map((row) => row['stream_url']?.toString() ?? '')
        .where((url) => url.isNotEmpty)
        .toSet();
    final pending = <Map<String, dynamic>>[];
    for (final row in rows) {
      final url = row['stream_url']?.toString().trim() ?? '';
      if (url.isEmpty || !knownUrls.add(url)) continue;
      pending.add(row);
    }
    for (var offset = 0; offset < pending.length; offset += 10) {
      final batch = pending.skip(offset).take(10).toList();
      await _retryWrite(() => AuthService.client
          .from('playback_servers')
          .insert(batch));
    }
  }

  // Replace an item's Akwam server list only after a complete, non-empty refresh
  // has been fetched and the new rows have been saved successfully.
  static Future<void> _replacePlaybackServerRows(
    List<Map<String, dynamic>> rows, {
    required String parentColumn,
    required String parentId,
  }) async {
    final validRows = rows.where((row) =>
      (row['stream_url']?.toString().trim() ?? '').isNotEmpty).toList();
    if (validRows.isEmpty) return;
    final oldRows = await _retryWrite(() => AuthService.client
      .from('playback_servers')
      .select('id,stream_url,source_page_url')
      .eq(parentColumn, parentId));
    await _insertPlaybackServerRows(validRows,
      parentColumn: parentColumn, parentId: parentId);
    final keepUrls = validRows.map((row) => row['stream_url'].toString().trim()).toSet();
    final sourcePageUrl = validRows
      .map((row) => row['source_page_url']?.toString().trim() ?? '')
      .firstWhere((value) => value.isNotEmpty, orElse: () => '');
    // Refresh names/order for already saved Akwam rows as well as newly inserted rows.
    for (var i = 0; i < validRows.length; i++) {
      final url = validRows[i]['stream_url']?.toString().trim() ?? '';
      final existing = oldRows.where((old) =>
        (old['stream_url']?.toString().trim() ?? '') == url &&
        (old['source_page_url']?.toString().trim() ?? '') == sourcePageUrl);
      if (existing.isNotEmpty) {
        await _retryWrite(() => AuthService.client.from('playback_servers').update({
          'server_name': 'S' + (i + 1).toString(),
          'sort_order': i,
          'is_active': true,
        }).eq('id', existing.first['id']));
      }
    }
    final refreshedRows = await _retryWrite(() => AuthService.client
      .from('playback_servers')
      .select('id,stream_url')
      .eq(parentColumn, parentId));
    final confirmedUrls = refreshedRows
      .map((row) => row['stream_url']?.toString().trim() ?? '')
      .where((url) => url.isNotEmpty).toSet();
    if (!keepUrls.every(confirmedUrls.contains)) {
      throw Exception('تعذّر التأكد من حفظ جميع السيرفرات الجديدة؛ تم الاحتفاظ بالقديمة');
    }
    if (sourcePageUrl.isNotEmpty) {
      for (final old in oldRows) {
        final oldUrl = old['stream_url']?.toString().trim() ?? '';
        final oldSource = old['source_page_url']?.toString().trim() ?? '';
        if (oldSource == sourcePageUrl && oldUrl.isNotEmpty && !keepUrls.contains(oldUrl)) {
          await _retryWrite(() => AuthService.client.from('playback_servers')
            .delete().eq('id', old['id']));
        }
      }
    }
  }

  static Future<T> _retryWrite<T>(Future<T> Function() operation) async {
    Object? lastError;
    for (var attempt = 0; attempt < 4; attempt++) {
      try {
        return await operation().timeout(const Duration(seconds: 25));
      } catch (error) {
        lastError = error;
        if (attempt == 3) break;
        await Future.delayed(Duration(seconds: 1 << attempt));
      }
    }
    throw Exception('تعذّر حفظ البيانات بعد عدة محاولات: $lastError');
  }

  static Future<void> _run(String? expectedJobId) async {
    final job = expectedJobId == null ? null : await ShamTVBackgroundImportService.job(expectedJobId);
    if (job == null) throw Exception('بيانات مهمة الاستيراد غير موجودة');
    if (expectedJobId == null || job['id']?.toString() != expectedJobId) return;
    if (job['status'] == 'cancelled') return;
    if (job['status'] == 'completed') return;
    job['status'] = 'running';
    job['message'] = 'بدأ استيراد المحتوى';
    if (!await _saveIfCurrent(job, expectedJobId)) return;

    final type = job['content_type'] == 'series' ? 'series' : 'movie';
    final table = type == 'movie' ? 'movies' : 'series';
    var items = (job['items'] as List? ?? []).whereType<Map>()
        .map((v) => Map<String, dynamic>.from(v)).toList().reversed.toList();
    if (job['scan_in_background'] == true && items.isEmpty) {
      job['phase'] = 'scan';
      job['message'] = 'جارٍ فحص صفحات القسم وجمع روابط المحتوى بالخلفية';
      job['scan_progress'] = 0;
      await _save(job);
      var scanSteps = 0;
      final found = await ContentCategoryImportService.scan(
        job['category_url'].toString(),
        pageLimit: (job['page_limit'] as num?)?.toInt() ?? 1,
        onProgress: () async {
          scanSteps++;
          final latestScan = await ShamTVBackgroundImportService.job(expectedJobId);
          if (latestScan == null || latestScan['status'] == 'cancelled') {
            throw Exception('تم إيقاف مهمة الجلب');
          }
          job['scan_progress'] = scanSteps;
          job['message'] = 'جارٍ فحص القسم وتحليل صفحات المحتوى ($scanSteps)';
          job['updated_at'] = DateTime.now().toIso8601String();
          await _saveIfCurrent(job, expectedJobId);
        },
      );
      final latestAfterScan = await ShamTVBackgroundImportService.job(expectedJobId);
      if (latestAfterScan == null || latestAfterScan['status'] == 'cancelled') return;
      items = found.reversed.toList();
      job['items'] = items;
      job['total'] = items.length;
      job['processed'] = 0;
      job['phase'] = job['scan_only'] == true ? 'scan_completed' : 'import';
      job['scan_completed_at'] = DateTime.now().toIso8601String();
      job['message'] = job['scan_only'] == true
          ? 'اكتمل الفحص بالخلفية: تم العثور على ${items.length} عنصر'
          : 'اكتمل الفحص: تم العثور على ${items.length} عنصر، وبدأ الاستيراد';
      await _saveIfCurrent(job, expectedJobId);
      if (job['scan_only'] == true) {
        job['status'] = 'completed';
        job['completed_at'] = DateTime.now().toIso8601String();
        await _saveIfCurrent(job, expectedJobId);
        return;
      }
      if (items.isEmpty) {
        job['status'] = 'completed';
        job['message'] = 'اكتمل الفحص ولم يتم العثور على عناصر';
        job['completed_at'] = DateTime.now().toIso8601String();
        await _saveIfCurrent(job, expectedJobId);
        return;
      }
    }
    final packages = (job['package_ids'] as List? ?? []).map((v) => v.toString()).toList();
    final categories = (job['categories'] as List? ?? []).map((v) => v.toString()).toList();
    final known = <Map<String,dynamic>>[];
    for (var offset=0;;) {
      final page = await AuthService.client.from(table).select('id,title,release_year,source_page_url')
          .order('id').range(offset,offset+499);
      if (page.isEmpty) break;
      known.addAll(page);
      offset+=page.length;
    }
    final blockedRows = await AuthService.client
        .from('blocked_content_titles')
        .select('normalized_title')
        .eq('content_type', type);
    final blockedTitles = blockedRows
        .map((row) => row['normalized_title']?.toString() ?? '')
        .where((value) => value.isNotEmpty)
        .toSet();

    job['phase'] = 'import';
    final resumeAt = ((job['processed'] as num?) ?? 0).toInt().clamp(0, items.length);
    for (var itemIndex = resumeAt; itemIndex < items.length; itemIndex++) {
      if (itemIndex > resumeAt && (itemIndex - resumeAt) % 5 == 0) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      final item = items[itemIndex];
      final latest = await ShamTVBackgroundImportService.job(expectedJobId);
      if (latest == null || latest['id']?.toString() != expectedJobId || latest['status'] == 'cancelled') return;
      try {
        final itemUrl = item['page_url']?.toString() ?? '';
        final title = item['title']?.toString().trim() ?? '';
        if (ContentPageImportService.isRejectedContentPage(itemUrl, title: title)) {
          throw const ContentPageNotImportableException(
            'تم تخطي صفحة تسجيل الدخول أو الصفحة الرئيسية أثناء الاستيراد بالخلفية.',
          );
        }
        if (title.isEmpty) throw Exception('عنصر بلا عنوان');
        if (blockedTitles.contains(_normalize(title))) {
          throw Exception('SHAMFLIX_BLOCKED_TITLE');
        }
        final year = int.tryParse(item['release_year']?.toString() ?? '');
        final sourceAlreadyExists = itemUrl.trim().isNotEmpty && known.any(
          (record) => record['source_page_url']?.toString().trim() == itemUrl.trim(),
        );
        final detectedSeason = _extractSeasonNumber('$title $itemUrl');
        final baseTitle = _comparisonTitle(title);
        final exactTitleMatches = baseTitle.isEmpty
            ? <Map<String, dynamic>>[]
            : known.where((record) {
                final oldYear = record['release_year']?.toString() ?? '';
                final newYear = year?.toString() ?? '';
                final yearsCompatible = oldYear.isEmpty || newYear.isEmpty || oldYear == newYear;
                return _comparisonTitle(record['title']?.toString() ?? '') == baseTitle &&
                    yearsCompatible;
              }).toList();
        var sameVariantAlreadyImported = false;
        Map<String, dynamic>? autoMergeSeries;
        if (exactTitleMatches.isNotEmpty) {
          if (detectedSeason == null) {
            sameVariantAlreadyImported = true;
          } else if (type == 'series') {
            // Auto-attach a clearly identified new season only when there is
            // exactly one matching series. Never guess between duplicate titles.
            if (exactTitleMatches.length == 1) {
              autoMergeSeries = exactTitleMatches.single;
            } else {
              sameVariantAlreadyImported = true;
              for (final record in exactTitleMatches) {
                final existingSeasons = await AuthService.client.from('seasons')
                    .select('id').eq('series_id', record['id'].toString())
                    .eq('season_number', detectedSeason).limit(1);
                if (existingSeasons.isNotEmpty) {
                  sameVariantAlreadyImported = true;
                  break;
                }
              }
            }
          } else {
            sameVariantAlreadyImported = exactTitleMatches.any((record) =>
              (_extractSeasonNumber('${record['title'] ?? ''} ${record['source_page_url'] ?? ''}') ?? 1) == detectedSeason);
          }
        }
        if (sourceAlreadyExists) {
          final existing = known.firstWhere(
            (record) => record['source_page_url']?.toString().trim() == itemUrl.trim(),
          );
          final existingId = existing['id'].toString();
          if (type == 'movie') {
            final sources = (item['stream_sources'] as List? ?? [])
                .whereType<Map>()
                .map((v) => Map<String, dynamic>.from(v))
                .where((v) => (v['url']?.toString() ?? '').trim().isNotEmpty)
                .toList();
            await _replacePlaybackServerRows([
              for (var i = 0; i < sources.length; i++)
                {
                  'movie_id': existingId,
                  'source_page_url': _nullIfEmpty(itemUrl),
                  'server_name': 'S' + (i + 1).toString(),
                  'stream_url': sources[i]['url'].toString().trim(),
                  'sort_order': i, 'is_active': true,
                }
            ], parentColumn: 'movie_id', parentId: existingId);
          } else {
            final seasonNumber = detectedSeason ?? 1;
            await _ensureSeriesSeason(existingId, seasonNumber);
            await _saveAkwamEpisodes(
              existingId, itemUrl, job['publish'] == true,
              seasonNumber: seasonNumber,
            );
          }
          for (final packageId in packages) {
            final found = await AuthService.client.from('content_package_items')
                .select('id').eq('package_id', packageId)
                .eq('content_type', type).eq('content_id', existingId).limit(1);
            if (found.isEmpty) {
              await AuthService.client.from('content_package_items').insert({
                'package_id': packageId, 'content_type': type, 'content_id': existingId,
              });
            }
          }
          job['imported'] = (job['imported'] as int) + 1;
        } else if (autoMergeSeries != null) {
          final existingId = autoMergeSeries['id'].toString();
          final seasonNumber = detectedSeason!;
          await _ensureSeriesSeason(existingId, seasonNumber);
          await _saveAkwamEpisodes(
            existingId, itemUrl, job['publish'] == true,
            seasonNumber: seasonNumber, missingOnly:true,
          );
          if (job['monitor_series'] == true) {
            final uri = Uri.tryParse(itemUrl);
            if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty) {
              await AuthService.client.from('series_source_monitors').upsert({
                'series_id': existingId, 'source_url': uri.toString(), 'source_host': uri.host,
                'season_number': seasonNumber,
                'check_interval_minutes': job['series_monitor_interval'] ?? 60,
                'is_active': true,
              }, onConflict: 'series_id,source_url');
            }
          }
          for (final packageId in packages) {
            final found = await AuthService.client.from('content_package_items')
                .select('id').eq('package_id', packageId)
                .eq('content_type', 'series').eq('content_id', existingId).limit(1);
            if (found.isEmpty) {
              await AuthService.client.from('content_package_items').insert({
                'package_id': packageId, 'content_type': 'series', 'content_id': existingId,
              });
            }
          }
          job['imported'] = (job['imported'] as int) + 1;
        } else if (sameVariantAlreadyImported) {
          job['duplicates'] = (job['duplicates'] as int) + 1;
        } else {
          final data = <String, dynamic>{
            'title': title,
            'poster_url': _nullIfEmpty(item['poster_url']),
            'backdrop_url': _nullIfEmpty(item['backdrop_url']),
            'description': _nullIfEmpty(item['description']),
            'category': categories.isEmpty ? _nullIfEmpty(item['category']) : categories.join('، '),
            'release_year': year,
            'rating': double.tryParse(item['rating']?.toString() ?? ''),
            'director': _nullIfEmpty(item['director']),
            'cast': _nullIfEmpty(item['cast']),
            'is_published': job['publish'] == true,
          };
          final sourcePageUrl = _nullIfEmpty(item['page_url']);
          data['source_page_url'] = sourcePageUrl;
          if (type == 'series') {
            data['source_monitor_enabled'] = job['monitor_series'] == true;
            data['source_monitor_interval_minutes'] = job['series_monitor_interval'] ?? 60;
          }
          if (type == 'movie') {
            data['source_monitor_enabled'] = job['monitor_movies'] == true;
            data['source_monitor_interval_minutes'] = job['movie_monitor_interval'] ?? 60;
          }
          if (type == 'series') await SeriesMetadataRepair.enrichNew(data);
          final saved = await AuthService.client.from(table).insert(data).select('id').single();
          final id = saved['id'].toString();
          for (final packageId in packages) {
            final found = await AuthService.client.from('content_package_items')
                .select('id').eq('package_id', packageId)
                .eq('content_type', type).eq('content_id', id).limit(1);
            if (found.isEmpty) {
              await AuthService.client.from('content_package_items').insert({
                'package_id': packageId, 'content_type': type, 'content_id': id,
              });
            }
          }
          if (type == 'movie') {
            final sources = (item['stream_sources'] as List? ?? []).whereType<Map>()
                .map((v) => Map<String, dynamic>.from(v))
                .where((v) => (v['url']?.toString() ?? '').trim().isNotEmpty).toList();
            if (sources.isNotEmpty) {
              await _insertPlaybackServerRows([
                for (var i = 0; i < sources.length; i++)
                  {
                    'movie_id': id,
                    'source_page_url': _nullIfEmpty(item['page_url']),
                    'server_name': 'S' + (i + 1).toString(),
                    'stream_url': sources[i]['url'].toString(),
                    'sort_order': i, 'is_active': true,
                  }
              ], parentColumn: 'movie_id', parentId: id);
            }
            if (job['monitor_movies'] == true) {
              final uri = Uri.tryParse(job['category_url']?.toString() ?? '');
              if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty) {
                for (final packageId in packages) {
                  await AuthService.client.from('movie_source_monitors').upsert({
                    'package_id': packageId, 'source_url': uri.toString(),
                    'source_host': uri.host,
                    'category': categories.isEmpty ? null : categories.join('، '),
                    'check_interval_minutes': job['movie_monitor_interval'] ?? 60,
                    'is_active': true,
                  }, onConflict: 'package_id,source_url');
                }
              }
            }
          } else {
            if (job['monitor_series'] == true) {
              final uri = Uri.tryParse(item['page_url']?.toString() ?? '');
              if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty) {
                await AuthService.client.from('series_source_monitors').upsert({
                  'series_id': id, 'source_url': uri.toString(), 'source_host': uri.host,
                  'season_number': detectedSeason ?? 1,
                  'check_interval_minutes': job['series_monitor_interval'] ?? 60,
                  'is_active': true,
                }, onConflict: 'series_id,source_url');
              }
            }
            final seasonNumber = detectedSeason ?? 1;
            await _ensureSeriesSeason(id, seasonNumber);
            await _saveAkwamEpisodes(
              id, item['page_url']?.toString() ?? '', job['publish'] == true,
              seasonNumber: seasonNumber,
            );
          }
          known.add({
            'id': id, 'title': title, 'release_year': year,
            'source_page_url': sourcePageUrl,
          });
          job['imported'] = (job['imported'] as int) + 1;
        }
      } catch (e) {
        final transientConnectionFailure = RegExp(
          r'(SocketException|Failed host lookup|ClientException|TimeoutException|HandshakeException|Connection reset|Network is unreachable|connection timed out|No address associated with hostname)',
          caseSensitive: false,
        ).hasMatch(e.toString());
        if (transientConnectionFailure) {
          // Do not mark this item as processed. WorkManager retries the job
          // and resumes from the last successfully checkpointed item.
          throw Exception('انقطع الاتصال مؤقتاً أثناء معالجة المحتوى: $e');
        }
        if (e.toString().contains('SHAMFLIX_BLOCKED_TITLE') ||
            e.toString().contains('قائمة الحظر')) {
          job['duplicates'] = (job['duplicates'] as int) + 1;
        } else if (e.toString().contains('23505') ||
            e.toString().contains('source_page_url_unique')) {
          job['duplicates'] = (job['duplicates'] as int) + 1;
        } else {
          job['failed'] = (job['failed'] as int) + 1;
          job['last_error'] = e.toString();
        }
      }
      // لا تسمح لنسخة المهمة المحلية بالكتابة فوق طلب إلغاء وصل أثناء معالجة العنصر.
      final latestAfterItem = await ShamTVBackgroundImportService.job(expectedJobId);
      if (latestAfterItem == null || latestAfterItem['id']?.toString() != expectedJobId || latestAfterItem['status'] == 'cancelled') {
        return;
      }
      job['processed'] = (job['processed'] as int) + 1;
      job['message'] = 'تمت معالجة ' + job['processed'].toString() + ' من ' + job['total'].toString();
      job['updated_at'] = DateTime.now().toIso8601String();
      if (!await _saveIfCurrent(job, expectedJobId)) return;
      await Workmanager().reportProgress({
        'processed': job['processed'],
        'total': job['total'],
        'imported': job['imported'],
        'duplicates': job['duplicates'],
        'failed': job['failed'],
      });
    }
    // Keep the category URL monitored separately from each imported series page.
    // The individual series_source_monitors above remain responsible for episode updates.
    if (type == 'series' && job['monitor_series'] == true) {
      final categoryUri = Uri.tryParse(job['category_url']?.toString() ?? '');
      if (categoryUri != null &&
          (categoryUri.scheme == 'http' || categoryUri.scheme == 'https') &&
          categoryUri.host.isNotEmpty && categoryUri.userInfo.isEmpty) {
        for (final packageId in packages) {
          await AuthService.client.from('series_section_monitors').upsert({
            'package_id': packageId,
            'source_url': categoryUri.toString(),
            'source_host': categoryUri.host,
            'category': categories.isEmpty ? null : categories.join('، '),
            'check_interval_minutes': job['series_monitor_interval'] ?? 60,
            'is_active': true,
          }, onConflict: 'package_id,source_url');
        }
      }
    }

    final latestBeforeComplete = await ShamTVBackgroundImportService.job(expectedJobId);
    if (latestBeforeComplete == null || latestBeforeComplete['id']?.toString() != expectedJobId || latestBeforeComplete['status'] == 'cancelled') return;
    job['status'] = 'completed';
    job['message'] = 'اكتمل الاستيراد';
    job['completed_at'] = DateTime.now().toIso8601String();
    if (!await _saveIfCurrent(job, expectedJobId)) return;
  }

  static Future<void> resolveDuplicate({required String jobId, required int duplicateIndex, required String action, String? existingSeriesId, int seasonNumber = 2}) async {
    final job = await ShamTVBackgroundImportService.job(jobId);
    if (job == null) throw Exception('عملية الاستيراد غير موجودة');
    final pending = (job['pending_duplicates'] as List? ?? []).map((v) => Map<String, dynamic>.from(v as Map)).toList();
    if (duplicateIndex < 0 || duplicateIndex >= pending.length) return;
    final duplicate = pending[duplicateIndex]; if (duplicate['resolved'] == true) return;
    final item = Map<String, dynamic>.from(duplicate['item'] as Map? ?? {});
    final type = job['content_type'] == 'series' ? 'series' : 'movie';
    final packages = (job['package_ids'] as List? ?? []).map((v) => v.toString()).toList();
    if (action == 'separate') {
      if (duplicate['reason'] == 'source_url') throw Exception('رابط المصدر نفسه موجود مسبقاً؛ لا يمكن إنشاء نسخة ثانية من الرابط ذاته.');
      final data = <String, dynamic>{'title': item['title']?.toString().trim(), 'poster_url': _nullIfEmpty(item['poster_url']), 'backdrop_url': _nullIfEmpty(item['backdrop_url']), 'description': _nullIfEmpty(item['description']), 'category': (job['categories'] as List? ?? []).isEmpty ? _nullIfEmpty(item['category']) : (job['categories'] as List).join('، '), 'release_year': int.tryParse(item['release_year']?.toString() ?? ''), 'rating': double.tryParse(item['rating']?.toString() ?? ''), 'director': _nullIfEmpty(item['director']), 'cast': _nullIfEmpty(item['cast']), 'is_published': job['publish'] == true, 'source_page_url': _nullIfEmpty(item['page_url'])};
      if (type == 'series') await SeriesMetadataRepair.enrichNew(data);
      final saved = await AuthService.client.from(type == 'series' ? 'series' : 'movies').insert(data).select('id').single();
      final newId = saved['id'].toString();
      for (final packageId in packages) { await AuthService.client.from('content_package_items').insert({'package_id': packageId, 'content_type': type, 'content_id': newId}); }
      if (type == 'series') { await _saveAkwamEpisodes(newId, item['page_url']?.toString() ?? '', job['publish'] == true, seasonNumber: _extractSeasonNumber("${item['title']} ${item['page_url']}")??1); }
      else { final sources = (item['stream_sources'] as List? ?? []).whereType<Map>().map((v) => Map<String, dynamic>.from(v)).where((v) => (v['url']?.toString() ?? '').trim().isNotEmpty).toList(); if (sources.isNotEmpty) await _insertPlaybackServerRows([for (var i = 0; i < sources.length; i++) {'movie_id': newId, 'source_page_url': _nullIfEmpty(item['page_url']), 'server_name': 'S' + (i + 1).toString(), 'stream_url': sources[i]['url'].toString(), 'sort_order': i, 'is_active': true}], parentColumn: 'movie_id', parentId: newId); }
      job['imported'] = ((job['imported'] as num?)?.toInt() ?? 0) + 1;
    } else if (action == 'merge') {
      if (existingSeriesId == null || existingSeriesId.isEmpty) throw Exception('لم يتم تحديد المحتوى الموجود للدمج معه');
      if (type == 'series') {
        if (seasonNumber < 1 || seasonNumber > 100) throw Exception('رقم الموسم غير صحيح');
        await _saveAkwamEpisodes(existingSeriesId, item['page_url']?.toString() ?? '', job['publish'] == true, seasonNumber: seasonNumber);
      } else {
        final sources = (item['stream_sources'] as List? ?? []).whereType<Map>()
            .map((v) => Map<String, dynamic>.from(v))
            .where((v) => (v['url']?.toString() ?? '').trim().isNotEmpty).toList();
        final oldRows = await AuthService.client.from('playback_servers')
            .select('stream_url').eq('movie_id', existingSeriesId);
        var nextOrder = oldRows.length;
        await _insertPlaybackServerRows([
          for (var i = 0; i < sources.length; i++)
            {
              'movie_id': existingSeriesId,
              'source_page_url': _nullIfEmpty(item['page_url']),
              'server_name': 'S' + (nextOrder + i + 1).toString(),
              'stream_url': sources[i]['url'].toString().trim(),
              'sort_order': nextOrder + i, 'is_active': true,
            }
        ], parentColumn: 'movie_id', parentId: existingSeriesId);
      }
      for (final packageId in packages) {
        final found = await AuthService.client.from('content_package_items').select('id')
            .eq('package_id', packageId).eq('content_type', type)
            .eq('content_id', existingSeriesId).limit(1);
        if (found.isEmpty) await AuthService.client.from('content_package_items').insert({
          'package_id': packageId, 'content_type': type, 'content_id': existingSeriesId,
        });
      }
    }
    duplicate['resolved'] = true; duplicate['resolution'] = action; duplicate['resolved_at'] = DateTime.now().toIso8601String();
    job['pending_duplicates'] = pending; job['updated_at'] = DateTime.now().toIso8601String(); job['message'] = 'تم تحديث قرارات العناصر المكررة'; await _save(job);
  }
  static Future<String> _ensureSeriesSeason(String seriesId, int seasonNumber) async {
    final existing = await AuthService.client.from('seasons').select('id')
        .eq('series_id', seriesId).eq('season_number', seasonNumber).maybeSingle();
    if (existing != null) return existing['id'].toString();
    try {
      final inserted = await AuthService.client.from('seasons').insert({
        'series_id': seriesId,
        'season_number': seasonNumber,
        'name': 'الموسم ' + seasonNumber.toString(),
      }).select('id').single();
      return inserted['id'].toString();
    } catch (_) {
      // A concurrent import may have created the same season first.
      final raced = await AuthService.client.from('seasons').select('id')
          .eq('series_id', seriesId).eq('season_number', seasonNumber).maybeSingle();
      if (raced == null) rethrow;
      return raced['id'].toString();
    }
  }

  static Future<void> repairSeries(void Function(String) progress, bool Function() cancelled, {bool singles=false, int? maxEpisodes}) async {
    final threshold = maxEpisodes ?? (singles ? 1 : null);
    final jobs = <String,Map<String,dynamic>>{};
    final titles = <String, String>{};
    final publication = <String, bool>{};
    for (final table in ['series','series_source_monitors']) {
      for(var offset=0;;) {
        final rows=await AuthService.client.from(table).select(table=='series'
          ? 'id,title,source_page_url,is_published' : 'id,series_id,source_url,season_number').order('id').range(offset,offset+299);
        if(rows.isEmpty) break;
        offset+=rows.length;
        for(final row in rows){
          if (table == 'series') {
            titles[row['id'].toString()] = row['title']?.toString() ?? '';
            publication[row['id'].toString()] = row['is_published'] == true;
          }
          final url=(row['source_page_url']??row['source_url']??'').toString();
          final host=Uri.tryParse(url)?.host??'';
          if(host!='akwam.ss'&&!host.endsWith('.akwam.ss'))continue;
          final id=(row['series_id']??row['id']).toString();
          final key='$id|$url';
          jobs[key]={...?jobs[key],...row,'sid':id,'url':url};
        }
      }
    }
    if(threshold != null){
      final candidates=<String,int>{};
      for(var start=0;;){
        final page=await AuthService.client.from('seasons').select('id,series_id,season_number,episodes(count)').order('id').range(start,start+299);
        if(page.isEmpty)break;
        start+=page.length;
        for(final row in page){
          final id=row['series_id'].toString();
          final nested = row['episodes'] as List? ?? const [];
          final count = nested.isEmpty ? 0 : (nested.first['count'] as num? ?? 0).toInt();
          candidates[id]=(candidates[id]??0)+count;
          if(count > 0 && count <= threshold){
            for(final job in jobs.values.where((j)=>j['sid']==id)){
              job['season_number']??=_extractSeasonNumber("${job['title']} ${job['url']}")??row['season_number'];
            }
          }
        }
      }
      jobs.removeWhere((_,job)=>(candidates[job['sid']] ?? 0) > threshold);
    }
    jobs.removeWhere((_,job)=>!publication.containsKey(job['sid']));
    final report = SeriesRepairReport(jobs.values.map((job) => job['sid'].toString()));
    var completedSources = 0;
    for (final entry in jobs.entries) {
      if (cancelled()) break;
      if (completedSources > 0 && completedSources % 5 == 0) await Future<void>.delayed(const Duration(seconds: 2));
      if (cancelled()) break;
      final job = entry.value;
      final id = job['sid'].toString();
      final title = titles[id] ?? job['title']?.toString() ?? 'مسلسل غير معروف';
      final season = int.tryParse('${job['season_number']}') ??
          _extractSeasonNumber("${job['title']} ${job['url']}") ?? 1;
      final label = '$title • الموسم $season';
      void refresh() => progress(report.format('جارٍ فحص $label'));
      refresh();
      Object? sourceError;
      try {
        await _saveAkwamEpisodes(id,job['url'].toString(),publication[id] == true,
          seasonNumber:season,missingOnly:true,repair:report,
          repairLabel:label,onRepairProgress:refresh);
      } catch (error) {
        sourceError = error;
      }
      completedSources++;
      report.finishSource(id, entry.key, label, error: sourceError);
      progress(report.format('انتهى فحص $label'));
    }
    progress(report.format(cancelled()
        ? 'تم الإيقاف. يمكن إعادة الفحص دون تكرار الحلقات.'
        : 'انتهى الفحص'));
  }

  static Future<RepairEpisodeOutcome> _saveMissingAkwamEpisode(
    String seasonId, int number, Map<String, dynamic> episode,
    List<Map<String, dynamic>> servers, bool publish,
  ) async {
    Future<Map<String, dynamic>?> findEpisode() async =>
        await AuthService.client.from('episodes')
            .select('id,source_page_url,stream_url').eq('season_id', seasonId)
            .eq('episode_number', number).maybeSingle();

    var old = await _retryWrite(findEpisode);
    final source = episode['source_page_url']?.toString().trim() ?? '';
    Future<List<Map<String, dynamic>>> savedServers(String id) async =>
        await AuthService.client.from('playback_servers')
            .select('stream_url,is_active,sort_order').eq('episode_id', id);
    bool validUrl(dynamic value) {
      final uri = Uri.tryParse(value?.toString().trim() ?? '');
      return uri != null && uri.host.isNotEmpty &&
          (uri.scheme == 'http' || uri.scheme == 'https');
    }
    Future<bool> preserveExisting(Map<String,dynamic> existing) async {
      final saved = await _retryWrite(() => savedServers(existing['id'].toString()));
      // Never replace working rows or turn a deliberately disabled row back on.
      if (saved.any((row) => validUrl(row['stream_url']))) return true;
      final oldSource = existing['source_page_url']?.toString().trim() ?? '';
      // Do not modify an independently imported or manually assigned stream.
      if (oldSource != source && (oldSource.isNotEmpty || validUrl(existing['stream_url']))) return true;
      return false;
    }
    if (old != null && await preserveExisting(old)) return RepairEpisodeOutcome.existing;
    if (servers.isEmpty) {
      throw SeriesRepairIssue(episode['server_error']?.toString() ??
          'لم تظهر سيرفرات صالحة للحلقة');
    }

    final firstUrl = servers.first['url'].toString().trim();
    var inserted = false;
    if (old == null) {
      try {
        old = await AuthService.client.from('episodes').insert({
          'season_id': seasonId, 'episode_number': number,
          'source_page_url': _nullIfEmpty(source), 'title': 'الحلقة $number',
          'is_published': publish, 'description': null, 'stream_url': firstUrl,
        }).select('id,source_page_url,stream_url').single();
        inserted = true;
      } catch (_) {
        // A concurrent import or an interrupted response may have created it.
        old = await _retryWrite(findEpisode);
        if (old == null) rethrow;
        if (await preserveExisting(old)) return RepairEpisodeOutcome.existing;
      }
    }
    final savedEpisode = old;
    if (savedEpisode == null) throw const SeriesRepairIssue('تعذر التأكد من حفظ الحلقة');
    final episodeId = savedEpisode['id'].toString();
    final urls = servers.map((s) => s['url'].toString().trim()).toSet().toList();
    // A single insert keeps all rows for this episode together. On a response
    // failure re-read the saved rows before retrying, avoiding duplicate URLs.
    await _retryWrite(() async {
      final saved = await savedServers(episodeId);
      final known = saved.map((r) => r['stream_url']?.toString().trim() ?? '').toSet();
      final orders = saved.map((r) => (r['sort_order'] as num?)?.toInt() ?? -1);
      var order = orders.fold<int>(-1, (max, n) => n > max ? n : max) + 1;
      final pending = <Map<String,dynamic>>[];
      for (final url in urls) {
        if (!known.add(url)) continue;
        pending.add({
          'episode_id': episodeId, 'source_page_url': _nullIfEmpty(source),
          'server_name': 'S${order + 1}', 'stream_url': url,
          'sort_order': order++, 'is_active': true,
        });
      }
      if (pending.isNotEmpty) {
        await AuthService.client.from('playback_servers').insert(pending);
      }
    });
    final confirmed = await _retryWrite(() => savedServers(episodeId));
    final activeUrls = confirmed.where((r) => r['is_active'] == true)
        .map((r) => r['stream_url']?.toString().trim() ?? '').toSet();
    if (!activeUrls.containsAll(urls)) {
      throw const SeriesRepairIssue('لم يتم التأكد من حفظ جميع سيرفرات الحلقة');
    }
    if ((savedEpisode['stream_url']?.toString().trim() ?? '').isEmpty) {
      // This is only a fallback field; don't overwrite an existing stream.
      final update = AuthService.client.from('episodes')
          .update({'stream_url': firstUrl}).eq('id', episodeId);
      if (savedEpisode['stream_url'] == null) {
        await update.isFilter('stream_url', null);
      } else {
        await update.eq('stream_url', savedEpisode['stream_url'].toString());
      }
    }
    return inserted ? RepairEpisodeOutcome.added : RepairEpisodeOutcome.repaired;
  }

  static Future<void> _saveAkwamEpisodes(String seriesId, String pageUrl, bool publish, {
    int seasonNumber = 1, bool missingOnly=false,
    SeriesRepairReport? repair, String repairLabel = '',
    void Function()? onRepairProgress,
  }) async {
    final uri = Uri.tryParse(pageUrl);
    if (uri == null || (uri.host.toLowerCase() != 'akwam.ss' &&
        !uri.host.toLowerCase().endsWith('.akwam.ss'))) return;
    String episodeKey(int number) => '$seriesId|$seasonNumber|$number';
    String episodeLabel(int number) => '$repairLabel • الحلقة $number';
    String? storedSeasonId;
    final existingNumbers = <int>{};
    final existingUrls = <String>{};
    if (missingOnly) {
      final row = await AuthService.client.from('seasons').select('id')
        .eq('series_id',seriesId).eq('season_number',seasonNumber).maybeSingle();
      storedSeasonId = row?['id']?.toString();
      if (storedSeasonId != null) {
        for (var offset = 0;;offset += 50) {
          final saved = await AuthService.client.from('episodes').select('id,episode_number,source_page_url')
            .eq('season_id',storedSeasonId).order('id').range(offset,offset+49);
          if (saved.isEmpty) break;
          final ids = saved.map((row)=>row['id'].toString()).toList();
          final linked = <String>{};
          for(var serverOffset = 0;;serverOffset += 200) {
            final servers = await AuthService.client.from('playback_servers').select('id,episode_id,stream_url')
              .inFilter('episode_id',ids).order('id').range(serverOffset,serverOffset+199);
            for (final server in servers) {
              final uri = Uri.tryParse(server['stream_url']?.toString() ?? '');
              if (uri != null && uri.host.isNotEmpty && ['http','https'].contains(uri.scheme)) {
                linked.add(server['episode_id'].toString());
              }
            }
            if (servers.length < 200) break;
          }
          for (final episode in saved) {
            if (!linked.contains(episode['id'].toString())) continue;
            final number = int.tryParse(episode['episode_number'].toString());
            if (number != null) existingNumbers.add(number);
            final url = Uri.tryParse(episode['source_page_url']?.toString() ?? '');
            if (url != null && url.host.isNotEmpty) existingUrls.add(url.removeFragment().toString());
          }
          if (saved.length < 50) break;
        }
      }
    }
    final episodes = await ContentPageImportService.inspectAkwamSeries(pageUrl,
      existingEpisodeNumbers: existingNumbers, existingEpisodeUrls: existingUrls,
      onEpisodeInspectionFailed: repair == null ? null : (number, error) {
        repair.failEpisode(episodeKey(number), episodeLabel(number), error);
        onRepairProgress?.call();
      });
    if (episodes.isEmpty) return;
    final seasonId = storedSeasonId ?? await _ensureSeriesSeason(seriesId, seasonNumber);
    var episodeIndex = 0;
    for (final episode in episodes) {
      if (episodeIndex++ > 0 && episodeIndex % 5 == 0) await Future<void>.delayed(const Duration(seconds: 1));
      final number = int.tryParse(episode['episode_number']?.toString() ?? '');
      if (number == null || number < 1) continue;
      final servers = (episode['servers'] as List? ?? []).whereType<Map>()
          .map((v) => Map<String, dynamic>.from(v))
          .where((v) {
            final rawUrl = v['url']?.toString().trim() ?? '';
            final uri = Uri.tryParse(rawUrl);
            if (uri == null ||
                (uri.scheme != 'http' && uri.scheme != 'https') ||
                uri.host.isEmpty) return false;
            // Akwam often links to an external player page (Voe, MixDrop,
            // StreamTape, etc.) rather than exposing a direct media URL.
            // Keep those provider pages for the in-app player resolver, but
            // never save Akwam's own /watch or /episode page as a server.
            final host = uri.host.toLowerCase();
            final isAkwamHost = host == 'akwam.ss' || host.endsWith('.akwam.ss');
            return !isAkwamHost || StreamSourceDetector.isDirectMediaUrl(rawUrl);
          }).toList();
      if (missingOnly) {
        Future<RepairEpisodeOutcome> save() =>
            _saveMissingAkwamEpisode(seasonId, number, episode, servers, publish);
        if (repair != null) {
          await repair.runEpisode(episodeKey(number), episodeLabel(number), save);
          onRepairProgress?.call();
        } else if (servers.isNotEmpty) {
          await save();
        }
        continue;
      }
      final firstUrl = servers.isEmpty ? '' : servers.first['url'].toString();
      final oldEpisode = await AuthService.client.from('episodes')
          .select('id').eq('season_id', seasonId)
          .eq('episode_number', number).maybeSingle();
      final episodeData = <String,dynamic>{
        'source_page_url': episode['source_page_url'],
        'title': 'الحلقة ' + number.toString(),
        'is_published': publish,
        'description': null,
      };
      if (firstUrl.isNotEmpty) episodeData['stream_url'] = firstUrl;
      final episodeId = oldEpisode == null
          ? (await AuthService.client.from('episodes').insert({
              'season_id': seasonId,
              'episode_number': number,
              ...episodeData,
            }).select('id').single())['id'].toString()
          : oldEpisode['id'].toString();
      if (oldEpisode != null && firstUrl.isNotEmpty) {
        final current = await AuthService.client.from('episodes').select('stream_url').eq('id', episodeId).maybeSingle();
        if ((current?['stream_url']?.toString() ?? '').trim().isEmpty) {
          await AuthService.client.from('episodes').update({'stream_url':firstUrl}).eq('id', episodeId);
        }
      }
      await _replacePlaybackServerRows([
        for (var i = 0; i < servers.length; i++)
          {
            'episode_id': episodeId,
            'source_page_url': _nullIfEmpty(episode['source_page_url']),
            'server_name': 'S' + (i + 1).toString(),
            'stream_url': servers[i]['url'].toString().trim(),
            'sort_order': i, 'is_active': true,
          }
      ], parentColumn: 'episode_id', parentId: episodeId);
    }
  }
}
