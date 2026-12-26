import 'series_metadata_repair.dart';
import 'season_numbers.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'admin_auth_service.dart';
import 'app_theme.dart';
import 'content_category_import_service.dart';
import 'dynamic_site_scanner.dart';
import 'content_page_import_service.dart';
import 'shamtv_background_import_service.dart';

class ContentImportPage extends StatefulWidget {
  const ContentImportPage({super.key});
  @override
  State<ContentImportPage> createState() => _ContentImportPageState();
}

class _ContentImportPageState extends State<ContentImportPage> {
  late final DynamicSiteScanner _dynamicScanner = DynamicSiteScanner();
  final url = TextEditingController();
  final category = TextEditingController();
  final pageCount = TextEditingController(text: '1');
  final Set<String> selectedCategories = {};
  String type = 'movie';
  bool fetchAllPages = false;
  final Set<String> packageIds = {};
  List<Map<String, dynamic>> packages = [];
  List<Map<String, dynamic>> items = [];
  final Set<String> selected = {};
  bool loadingPackages = true, scanning = false, importing = false, publish = true;
  bool previewExpanded = false;
  bool monitorSeries = true;
  bool monitorMovies = true;
  int monitorInterval = 15;
  int movieMonitorInterval = 15;
  int movieMonitorCreated = 0;
  int movieMonitorFailures = 0;
  int monitorsCreated = 0;
  int monitorFailures = 0;
  int imported = 0, duplicates = 0, failed = 0;
  final List<Map<String, dynamic>> manualDuplicates = [];
  String? error;
  Timer? _backgroundJobTimer;
  Map<String, dynamic>? backgroundJob;
  Map<String, dynamic>? scanJob;
  String? _restoredScanJobId;
  String? _scannedCategoryUrl;
  String? _scannedContentType;
  int? _scannedPageLimit;
  final List<Map<String, dynamic>> _scanQueue = [];
  bool _drainingScanQueue = false;
  bool _manualScanLeaseHeld = false;
  DateTime? _lastScanLeaseRenewal;

  Future<void> _setManualScanLease(bool active) async {
    final now = DateTime.now().toUtc();
    await AuthService.client.from('content_scan_control').upsert({
      'id': true,
      'scan_active': active,
      'lease_expires_at': active
          ? now.add(const Duration(minutes: 3)).toIso8601String()
          : null,
      'updated_at': now.toIso8601String(),
    }, onConflict: 'id');
    _manualScanLeaseHeld = active;
  }

  Future<void> _renewManualScanLease() async {
    final now = DateTime.now();
    if (_lastScanLeaseRenewal != null &&
        now.difference(_lastScanLeaseRenewal!) < const Duration(seconds: 30)) {
      return;
    }
    await _setManualScanLease(true);
    _lastScanLeaseRenewal = now;
  }

  Future<void> _waitForAutomaticMonitoring() async {
    var notified = false;
    while (mounted) {
      final checks = await Future.wait([
        AuthService.client.from('content_monitor_runs').select('id')
            .eq('status', 'running').limit(1),
        AuthService.client.from('movie_source_monitors').select('id')
            .eq('last_status', 'running').limit(1),
        AuthService.client.from('series_source_monitors').select('id')
            .eq('last_status', 'running').limit(1),
        AuthService.client.from('series_section_monitors').select('id')
            .eq('last_status', 'running').limit(1),
      ]);
      final busy = checks.any((rows) => rows.isNotEmpty);
      if (!busy) return;
      if (!notified) {
        message('بانتظار انتهاء فحص المراقبة التلقائي قبل بدء الجلب.');
        notified = true;
      }
      await Future.delayed(const Duration(seconds: 4));
    }
  }

  double get _backgroundProgress {
    final total = (backgroundJob?['total'] as num?)?.toDouble() ?? 0;
    final processed = (backgroundJob?['processed'] as num?)?.toDouble() ?? 0;
    if (total <= 0) return 0;
    return (processed / total).clamp(0.0, 1.0).toDouble();
  }

  Color get accent => AppTheme.primary;
  Color get bg => AppTheme.background;
  Color get panel => AppTheme.panel;

  @override
  void initState() {
    super.initState();
    loadPackages();
    _refreshBackgroundJob();
    _backgroundJobTimer = Timer.periodic(const Duration(seconds: 3), (_) => _refreshBackgroundJob());
  }
  @override
  void dispose() {
    _backgroundJobTimer?.cancel();
    _dynamicScanner.dispose();
    url.dispose();
    category.dispose();
    pageCount.dispose();
    super.dispose();
  }

  Future<void> _refreshBackgroundJob() async {
    var allJobs = await ShamTVBackgroundImportService.jobs();
    // Reconcile local job cards with the authoritative Android WorkManager state.
    for (final job in allJobs.where((entry) => ['queued', 'running'].contains(entry['status']))) {
      final id = job['id']?.toString();
      if (id != null && id.isNotEmpty) {
        await ShamTVBackgroundImportService.refreshWorkState(id);
      }
    }
    allJobs = await ShamTVBackgroundImportService.jobs();
    if (!mounted) return;

    Map<String, dynamic>? pickJob(
      Iterable<Map<String, dynamic>> source,
    ) {
      final list = source.toList();
      for (final job in list) {
        if (job['status'] == 'running') return job;
      }
      for (final job in list) {
        if (job['status'] == 'queued') return job;
      }
      return list.isEmpty ? null : list.first;
    }

    final imports = allJobs.where((job) => job['scan_only'] != true);
    final scans = allJobs.where((job) => job['scan_only'] == true);
    final import = pickJob(imports);
    final scan = pickJob(scans);
    final importStatus = import?['status']?.toString();
    final scanStatus = scan?['status']?.toString();
    final hasActiveJob = [importStatus, scanStatus]
        .any((status) => status == 'queued' || status == 'running');

    setState(() {
      backgroundJob = import;
      scanJob = scan;

      final scanId = scan?['id']?.toString();
      if (scan != null &&
          scanStatus == 'completed' &&
          scanId != null &&
          scanId != _restoredScanJobId) {
        _restoredScanJobId = scanId;
        final restored = (scan['items'] as List? ?? [])
            .whereType<Map>()
            .map((item) => Map<String, dynamic>.from(item))
            .toList();
        items = restored;
        selected
          ..clear()
          ..addAll(restored
              .map((item) => item['page_url']?.toString() ?? '')
              .where((value) => value.isNotEmpty));
        final savedType = scan['content_type']?.toString();
        if (savedType == 'movie' || savedType == 'series') {
          type = savedType!;
        }
        final savedUrl = scan['category_url']?.toString() ?? '';
        if (savedUrl.isNotEmpty) url.text = savedUrl;
        _scannedCategoryUrl = savedUrl;
        _scannedContentType = savedType;
        _scannedPageLimit = (scan['page_limit'] as num?)?.toInt();
        fetchAllPages = _scannedPageLimit == 0;
        previewExpanded = restored.isNotEmpty;
      }
    });

    if (hasActiveJob) {
      _backgroundJobTimer ??= Timer.periodic(
        const Duration(seconds: 3),
        (_) => _refreshBackgroundJob(),
      );
    } else {
      _backgroundJobTimer?.cancel();
      _backgroundJobTimer = null;
    }
  }

  Future<void> _choosePackages() async {
    final temporary = Set<String>.from(packageIds);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: panel,
          title: const Text('اختيار الباقات المستهدفة'),
          content: SizedBox(
            width: double.maxFinite,
            height: 340,
            child: ListView(
              children: packages.map((p) {
                final id = p['id'].toString();
                return CheckboxListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  value: temporary.contains(id),
                  activeColor: accent,
                  title: Text(p['name'].toString()),
                  onChanged: scanning || importing
                      ? null
                      : (checked) => setDialogState(() {
                            if (checked == true) {
                              temporary.add(id);
                            } else {
                              temporary.remove(id);
                            }
                          }),
                );
              }).toList(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: scanning || importing
                  ? null
                  : () {
                      setState(() {
                        packageIds
                          ..clear()
                          ..addAll(temporary);
                      });
                      Navigator.pop(dialogContext);
                    },
              child: const Text('اعتماد الاختيار'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> cancelBackgroundImport() async {
    final status = backgroundJob?['status']?.toString();
    if (status == null || !['queued', 'running'].contains(status)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: panel,
        title: const Text('إيقاف الاستيراد؟'),
        content: const Text('سيتم إيقاف المهمة بالخلفية وحفظ العناصر التي تمت معالجتها حتى الآن.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('متابعة الاستيراد'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('إيقاف'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final jobId = backgroundJob?['id']?.toString();
    if (jobId != null && jobId.isNotEmpty) {
      await ShamTVBackgroundImportService.cancelJob(jobId);
    }
    await _refreshBackgroundJob();
    if (mounted) message('تم إرسال طلب إيقاف الاستيراد');
  }

  Future<void> startBackgroundImport({bool useScannedItems = false}) async {
    if (_backgroundImportRunning) {
      message('هناك عملية استيراد قيد التنفيذ بالفعل. يمكنك فحص رابط آخر بالتوازي.', true);
      return;
    }
    if (category.text.trim().isNotEmpty) _addCategoriesFromInput();
    final requestedUrl = url.text.trim();
    final requestedPages = fetchAllPages ? 0 : (int.tryParse(pageCount.text.trim()) ?? 1);
    final chosen = useScannedItems
        ? items
            .where((item) => selected.contains(item['page_url']?.toString()))
            .toList()
            .reversed
            .toList()
        : <Map<String, dynamic>>[];
    final jobUrl = useScannedItems ? '' : requestedUrl;

    if (packageIds.isEmpty) {
      message('اختر باقة واحدة على الأقل', true);
      return;
    }
    if (!useScannedItems && requestedUrl.isEmpty) {
      message('أدخل رابط القسم للاستيراد المباشر', true);
      return;
    }
    if (!fetchAllPages && (requestedPages < 1 || requestedPages > 100)) {
      message('عدد الصفحات يجب أن يكون بين 1 و100، أو اختر جلب القسم بالكامل', true);
      return;
    }
    if (useScannedItems && chosen.isEmpty) {
      message('حدد عنصراً واحداً على الأقل من نتائج الفحص', true);
      return;
    }
    try {
      await ShamTVBackgroundImportService.start(
        items: chosen,
        packageIds: packageIds.toList(),
        contentType: type,
        categories: selectedCategories.toList(),
        publish: publish,
        monitorSeries: monitorSeries,
        monitorMovies: monitorMovies,
        seriesMonitorInterval: monitorInterval,
        movieMonitorInterval: movieMonitorInterval,
        categoryUrl: jobUrl,
        pageLimit: requestedPages,
      );
      await _refreshBackgroundJob();
      _backgroundJobTimer ??= Timer.periodic(
        const Duration(seconds: 3),
        (_) => _refreshBackgroundJob(),
      );
      message(useScannedItems
          ? 'تم إرسال نتائج الفحص المحددة إلى الاستيراد بالخلفية.'
          : 'بدأ الاستيراد المباشر بالخلفية. سيجري فحص الرابط ثم إضافة المحتوى تلقائياً.');
    } catch (e) {
      message(e.toString().replaceFirst('Exception: ', ''), true);
    }
  }

  Future<void> loadPackages() async {
    setState(() => loadingPackages = true);
    try {
      final rows = await AuthService.client.from('content_packages')
          .select('id,name,content_type').eq('content_type', type)
          .order('sort_order').order('created_at');
      packages = rows.map((e) => Map<String, dynamic>.from(e)).toList();
      packageIds.clear();
      error = null;
    } catch (e) { error = 'تعذر تحميل الباقات: $e'; }
    if (mounted) setState(() => loadingPackages = false);
  }

  bool get _backgroundImportRunning {
    final status = backgroundJob?['status']?.toString();
    return status == 'queued' || status == 'running';
  }

  bool get _backgroundScanRunning {
    final status = scanJob?['status']?.toString();
    return status == 'queued' || status == 'running';
  }

  bool get _preflightReady {
    final requestedPages = fetchAllPages ? 0 : (int.tryParse(pageCount.text.trim()) ?? 1);
    return _scannedCategoryUrl == url.text.trim() &&
        _scannedContentType == type &&
        _scannedPageLimit == requestedPages &&
        scanJob?['status'] == 'completed';
  }

  Future<void> scan() async {
    if (scanning || _backgroundScanRunning) {
      message('يوجد فحص آخر قيد التنفيذ حالياً.', true);
      return;
    }
    if (category.text.trim().isNotEmpty) _addCategoriesFromInput();
    final requestedUrl = url.text.trim();
    final requestedPages = fetchAllPages ? 0 : (int.tryParse(pageCount.text.trim()) ?? 1);
    if (requestedUrl.isEmpty) {
      message('أدخل رابط صفحة القسم', true);
      return;
    }
    if (!fetchAllPages && (requestedPages < 1 || requestedPages > 100)) {
      message('عدد الصفحات يجب أن يكون بين 1 و100، أو اختر جلب القسم بالكامل', true);
      return;
    }
    try {
      setState(() {
        items = [];
        selected.clear();
        previewExpanded = false;
        _scannedCategoryUrl = null;
        _scannedContentType = null;
        _scannedPageLimit = null;
      });
      await ShamTVBackgroundImportService.start(
        items: const [],
        packageIds: const [],
        contentType: type,
        categories: selectedCategories.toList(),
        publish: publish,
        monitorSeries: monitorSeries,
        monitorMovies: monitorMovies,
        seriesMonitorInterval: monitorInterval,
        movieMonitorInterval: movieMonitorInterval,
        categoryUrl: requestedUrl,
        pageLimit: requestedPages,
        scanOnly: true,
      );
      await _refreshBackgroundJob();
      _backgroundJobTimer ??= Timer.periodic(
        const Duration(seconds: 3),
        (_) => _refreshBackgroundJob(),
      );
      message('بدأ فحص الرابط. يمكنك متابعة الاستيراد الجاري بالتوازي، وستظهر النتائج هنا عند اكتمال الفحص.');
    } catch (e) {
      message(e.toString().replaceFirst('Exception: ', ''), true);
    }
  }

  Future<void> scanThenImport() async {
    if (!_preflightReady) {
      await scan();
      return;
    }
    if (items.isEmpty || selected.isEmpty) {
      message('اكتمل الفحص ولم يتم العثور على عناصر قابلة للاستيراد.', true);
      return;
    }
    await startBackgroundImport(useScannedItems: true);
  }

  Future<void> _drainScanQueue() async {
    if (_drainingScanQueue || importing) return;
    _drainingScanQueue = true;
    try {
      await _waitForAutomaticMonitoring();
      if (!mounted || _scanQueue.isEmpty) return;
      await _setManualScanLease(true);
      while (mounted && _scanQueue.isNotEmpty && !importing) {
        final request = _scanQueue.removeAt(0);
        final requestUrl = request['url'].toString();
        final requestPages = request['pages'] as int;
        setState(() {
          scanning = true;
          error = null;
        });
        try {
          final foundItems = await ContentCategoryImportService.scan(
            requestUrl,
            pageLimit: requestPages,
            onProgress: _renewManualScanLease,
            dynamicServerResolver: _dynamicScanner.inspect,
          );
          if (!mounted) return;
          setState(() {
            final knownUrls = items
                .map((item) => item['page_url']?.toString() ?? '')
                .toSet();
            final newItems = foundItems
                .where((item) => !knownUrls.contains(item['page_url']?.toString() ?? ''))
                .map((item) => {...item, '_category_url': requestUrl})
                .toList();
            items.addAll(newItems);
            selected.addAll(newItems.map((e) => e['page_url'].toString()));
            previewExpanded = true;
          });
          final incomplete = foundItems.any((item) => item['_scan_incomplete'] == true);
          message(foundItems.isEmpty
              ? 'لم نعثر على عناصر في: $requestUrl'
              : incomplete
                  ? 'تم اكتشاف ${foundItems.length} عنصر، لكن تعذر الوصول إلى صفحة لاحقة.'
                  : 'اكتمل الجلب: تم اكتشاف ${foundItems.length} عنصر.');
        } catch (e) {
          if (mounted) setState(() => error = e.toString().replaceFirst('Exception: ', ''));
        } finally {
          if (mounted) setState(() => scanning = false);
        }
      }
    } finally {
      if (_manualScanLeaseHeld) {
        try { await _setManualScanLease(false); } catch (_) {}
      }
      _drainingScanQueue = false;
      if (mounted) setState(() {});
    }
  }

  String normalize(String value) => value.toLowerCase()
      .replaceAll(RegExp(r'[\u064B-\u065F\u0670]'), '')
      .replaceAll('أ', 'ا').replaceAll('إ', 'ا').replaceAll('آ', 'ا').replaceAll('ى', 'ي')
      .replaceAll('ـ', '')
      .replaceAll(RegExp(r'[^a-z0-9\u0600-\u06FF]+'), '');

  String _comparisonTitle(String value) => normalize(normalizeSeasonWords(value)).replaceAll(
      RegExp(r'(?:الموسم|موسم|season|الجزء|part)(?:الاول|الثاني|الثالث|الرابع|الخامس|السادس|السابع|الثامن|التاسع|العاشر|\d+)?'),
      '');

  int? _extractSeasonNumber(String value) => titledSeason(value);

  double _titleSimilarity(String first, String second) {
    final a = _comparisonTitle(first);
    final b = _comparisonTitle(second);
    if (a.isEmpty || b.isEmpty) return 0;
    if (a == b) return 1;
    if (a.length > 100 || b.length > 100) return 0;
    var previous = List<int>.generate(b.length + 1, (i) => i);
    for (var i = 1; i <= a.length; i++) {
      final current = List<int>.filled(b.length + 1, 0);
      current[0] = i;
      for (var j = 1; j <= b.length; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        current[j] = [current[j - 1] + 1, previous[j] + 1, previous[j - 1] + cost].reduce((x, y) => x < y ? x : y);
      }
      previous = current;
    }
    final distance = previous[b.length];
    return 1 - distance / (a.length > b.length ? a.length : b.length);
  }

  bool _isAkwamPage(dynamic value) {
    final uri = Uri.tryParse(value?.toString().trim() ?? '');
    final host = uri?.host.toLowerCase() ?? '';
    return host == 'akwam.ss' || host.endsWith('.akwam.ss');
  }

  bool _isAkwamPlaybackPage(dynamic value) {
    final raw = value?.toString().trim() ?? '';
    final uri = Uri.tryParse(raw);
    if (uri == null || !_isAkwamPage(raw)) return false;
    // نسمح بملفات الوسائط المباشرة فقط، ونرفض صفحات الموقع مثل /watch و/episode.
    return !RegExp(r'\.(m3u8|mp4|m4v|mov|webm|avi|mpd)(?:$)', caseSensitive: false)
        .hasMatch(uri.path);
  }

  // Import visible Akwam episode pages and their public playback-page links.
  // Existing episodes/servers are updated or deduplicated, so rerunning a
  // category import can also backfill episodes for series imported earlier.
  Future<Map<String, dynamic>?> _askSeasonMerge(
    String importedTitle,
    List<Map<String, dynamic>> existingSeries, {
    int suggestedSeason = 2,
  }) async {
    if (existingSeries.isEmpty) return null;
    String selectedSeriesId = existingSeries.first['id'].toString();
    final seasonController = TextEditingController(text: suggestedSeason.toString());
    try {
      return await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('ضم الموسم إلى مسلسل موجود'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('تم العثور على مسلسل مشابه لـ: ' + importedTitle),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  value: selectedSeriesId,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'المسلسل الأساسي'),
                  items: existingSeries.map((series) => DropdownMenuItem<String>(
                    value: series['id'].toString(),
                    child: Text(
                      (series['title'] ?? 'بدون عنوان').toString() +
                      (series['release_year'] == null ? '' : ' (' + series['release_year'].toString() + ')'),
                      overflow: TextOverflow.ellipsis,
                    ),
                  )).toList(),
                  onChanged: (value) {
                    if (value != null) {
                      setDialogState(() => selectedSeriesId = value);
                    }
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: seasonController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'رقم الموسم لهذا الرابط',
                    hintText: 'مثلاً 2',
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  'سيتم إضافة الحلقات والسيرفرات إلى الموسم المحدد دون حذف المسلسل أو مواسمه الحالية.',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('تخطي'),
              ),
              FilledButton(
                onPressed: () {
                  final seasonNumber = int.tryParse(seasonController.text.trim());
                  if (seasonNumber == null || seasonNumber < 1 || seasonNumber > 100) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('أدخل رقم موسم صحيحاً')),
                    );
                    return;
                  }
                  Navigator.pop(dialogContext, {
                    'series_id': selectedSeriesId,
                    'season_number': seasonNumber,
                  });
                },
                child: const Text('ضم الموسم'),
              ),
            ],
          ),
        ),
      );
    } finally {
      seasonController.dispose();
    }
  }

  Future<void> _ensureContentInPackages(String contentType, String contentId) async {
    for (final targetPackageId in packageIds) {
      final existing = await AuthService.client
          .from('content_package_items')
          .select('id')
          .eq('package_id', targetPackageId)
          .eq('content_type', contentType)
          .eq('content_id', contentId)
          .limit(1);
      if (existing.isEmpty) {
        await AuthService.client.from('content_package_items').insert({
          'package_id': targetPackageId,
          'content_type': contentType,
          'content_id': contentId,
        });
      }
    }
  }

  Future<void> _ensureSeriesInPackage(String seriesId) async {
    await _ensureContentInPackages('series', seriesId);
  }

  Future<Map<String, int>> _saveAkwamSeriesEpisodes(
    String seriesId,
    String pageUrl, {
    int seasonNumber = 1, bool missingOnly=false,
  }) async {
    final importedEpisodes =
        await ContentPageImportService.inspectAkwamSeries(
          pageUrl,
          dynamicServerResolver: _dynamicScanner.inspect,
        );
    final seasons = await AuthService.client
        .from('seasons')
        .select('id,season_number')
        .eq('series_id', seriesId);
    String? seasonId;
    for (final season in seasons) {
      if (int.tryParse(season['season_number']?.toString() ?? '') == seasonNumber) {
        seasonId = season['id']?.toString();
        break;
      }
    }
    if (seasonId == null) {
      final seasonName = seasonNumber == 1
          ? 'الموسم الأول'
          : seasonNumber == 2
              ? 'الموسم الثاني'
              : seasonNumber == 3
                  ? 'الموسم الثالث'
                  : 'الموسم ' + seasonNumber.toString();
      final savedSeason = await AuthService.client.from('seasons').insert({
        'series_id': seriesId,
        'season_number': seasonNumber,
        'name': seasonName,
      }).select('id').single();
      seasonId = savedSeason['id']?.toString();
    }
    if (seasonId == null || seasonId.isEmpty) {
      throw Exception('تعذر إنشاء الموسم الأول');
    }

    final existingRows = await AuthService.client
        .from('episodes')
        .select('id,episode_number,title,stream_url')
        .eq('season_id', seasonId);
    final existingByNumber = <int, Map<String, dynamic>>{};
    for (final row in existingRows) {
      final number = int.tryParse(row['episode_number']?.toString() ?? '');
      if (number != null) {
        existingByNumber[number] = Map<String, dynamic>.from(row);
      }
    }

    var savedEpisodes = 0;
    var savedServers = 0;
    var failedEpisodes = 0;
    var episodesWithoutServers = 0;
    for (final episode in importedEpisodes) {
      final number = int.tryParse(episode['episode_number']?.toString() ?? '');
      if (number == null || number < 1) continue;
      try {
        final servers = (episode['servers'] as List? ?? [])
            .whereType<Map>()
            .map((server) => Map<String, dynamic>.from(server))
            .where((server) =>
                (server['url']?.toString() ?? '').trim().isNotEmpty &&
                !_isAkwamPlaybackPage(server['url']))
            .toList();
        final firstUrl = servers.isEmpty ? '' : servers.first['url'].toString();
        final existing = existingByNumber[number];
        if(missingOnly && existing!=null)continue;
        String episodeId;
        final episodeData = <String, dynamic>{
          'title': 'الحلقة $number',
          'is_published': publish,
          'source_page_url': emptyNull(episode['source_page_url']),
          'source_monitor_enabled': monitorSeries,
          'source_monitor_interval_minutes': monitorInterval,
        };
        if (firstUrl.isNotEmpty) episodeData['stream_url'] = firstUrl;
        if (existing == null) {
          final saved = await AuthService.client.from('episodes').insert({
            'season_id': seasonId,
            'episode_number': number,
            ...episodeData,
            'stream_url': firstUrl,
            'description': null,
          }).select('id').single();
          episodeId = saved['id'].toString();
          existingByNumber[number] = {'id': episodeId, 'episode_number': number};
        } else {
          episodeId = existing['id'].toString();
          await AuthService.client.from('episodes')
              .update(episodeData).eq('id', episodeId);
        }

        final currentServers = await AuthService.client
            .from('playback_servers')
            .select('id,stream_url,sort_order,source_page_url')
            .eq('episode_id', episodeId)
            .order('sort_order');
        if (servers.isNotEmpty) {
          final keepUrls = servers
              .map((server) => server['url']?.toString().trim() ?? '')
              .where((url) => url.isNotEmpty)
              .toSet();
          final currentUrls = currentServers
              .map((server) => server['stream_url']?.toString() ?? '')
              .toSet();
          final seenUrls = <String>{...currentUrls};
          final newRows = <Map<String, dynamic>>[];
          final sourcePageUrl = emptyNull(episode['source_page_url'])?.toString() ?? '';
          for (var serverIndex = 0; serverIndex < servers.length; serverIndex++) {
            final server = servers[serverIndex];
            final serverUrl = server['url'].toString().trim();
            if (serverUrl.isEmpty) continue;
            Map<String, dynamic>? existingSourceRow;
            for (final currentRow in currentServers) {
              if ((currentRow['stream_url']?.toString().trim() ?? '') == serverUrl &&
                  (currentRow['source_page_url']?.toString().trim() ?? '') == sourcePageUrl) {
                existingSourceRow = Map<String, dynamic>.from(currentRow);
                break;
              }
            }
            if (existingSourceRow != null) {
              await AuthService.client.from('playback_servers').update({
                'server_name': 'S' + (serverIndex + 1).toString(),
                'sort_order': serverIndex,
                'is_active': true,
              }).eq('id', existingSourceRow['id']);
              continue;
            }
            if (!seenUrls.add(serverUrl)) continue;
            newRows.add({
              'episode_id': episodeId,
              'source_page_url': emptyNull(episode['source_page_url']),
              'server_name': 'S' + (serverIndex + 1).toString(),
              'stream_url': serverUrl,
              'sort_order': serverIndex,
              'is_active': true,
            });
          }
          if (newRows.isNotEmpty) {
            await AuthService.client.from('playback_servers').insert(newRows);
          }
          final savedRows = await AuthService.client.from('playback_servers')
              .select('id,stream_url').eq('episode_id', episodeId);
          final savedUrls = savedRows
              .map((row) => row['stream_url']?.toString() ?? '')
              .toSet();
          if (!keepUrls.every(savedUrls.contains)) {
            throw Exception('تعذّر التأكد من حفظ السيرفرات الجديدة؛ احتُفظ بالروابط القديمة');
          }
          if (sourcePageUrl.isNotEmpty) {
            for (final old in currentServers) {
              final oldSource = old['source_page_url']?.toString().trim() ?? '';
              if (oldSource == sourcePageUrl &&
                  !keepUrls.contains(old['stream_url']?.toString() ?? '')) {
                await AuthService.client.from('playback_servers')
                    .delete().eq('id', old['id']);
              }
            }
          }
          savedServers += newRows.length;
        }
        if (servers.isEmpty && currentServers.isEmpty) {
          episodesWithoutServers++;
        }
        savedEpisodes++;
      } catch (_) {
        failedEpisodes++;
      }
    }
    return {
      'episodes': savedEpisodes,
      'servers': savedServers,
      'failed': failedEpisodes,
      'without_servers': episodesWithoutServers,
    };
  }

  Future<void> _reviewManualDuplicates() async {
    for (var i = 0; i < manualDuplicates.length && mounted; i++) {
      final entry = manualDuplicates[i]; if (entry['resolved'] == true) continue;
      final item = Map<String, dynamic>.from(entry['item'] as Map? ?? {});
      final matches = (entry['matches'] as List? ?? []).whereType<Map>().map((v) => Map<String, dynamic>.from(v)).toList();
      final title = item['title']?.toString() ?? 'بدون عنوان';
      final matchText = matches.map((m) => (m['title'] ?? 'بدون عنوان').toString() + (m['release_year'] == null ? '' : ' (' + m['release_year'].toString() + ')')).join('، ');
      final action = await showDialog<String>(context: context, builder: (dialogContext) => AlertDialog(backgroundColor: panel, title: const Text('مراجعة عنصر مشابه'), content: Text('العنصر الجديد: ' + title + '\nالموجود: ' + (matchText.isEmpty ? 'تطابق رابط المصدر' : matchText)), actions: [
        TextButton(onPressed: () => Navigator.pop(dialogContext, 'skip'), child: const Text('تخطي')),
        if (entry['reason'] != 'source_url' &&
            ((type == 'series' && matches.isNotEmpty) ||
             (type == 'movie' && matches.where((m) => (m['id'] ?? '').toString().isNotEmpty).length == 1)))
          TextButton(onPressed: () => Navigator.pop(dialogContext, 'merge'),
              child: Text(type == 'movie' ? 'دمج السيرفرات مع الفيلم الموجود' : 'دمج كموسم')),
        if (entry['reason'] != 'source_url') TextButton(onPressed: () => Navigator.pop(dialogContext, 'separate'), child: const Text('استيراد منفرد')),
      ]));
      if (action == null) return;
      if (action == 'merge') {
        if (type == 'movie') {
          final valid = matches.where((m) => (m['id'] ?? '').toString().isNotEmpty).toList();
          if (valid.length != 1) continue;
          final movieId = valid.single['id'].toString();
          final sources = (item['stream_sources'] as List? ?? [])
              .whereType<Map>().map((v) => Map<String, dynamic>.from(v))
              .where((v) => (v['url']?.toString() ?? '').trim().isNotEmpty).toList();
          final oldServers = await AuthService.client.from('playback_servers')
              .select('stream_url').eq('movie_id', movieId);
          final knownUrls = oldServers.map((v) => v['stream_url']?.toString() ?? '').toSet();
          var nextOrder = oldServers.length;
          for (var j = 0; j < sources.length; j++) {
            final streamUrl = sources[j]['url'].toString().trim();
            if (!knownUrls.add(streamUrl)) continue;
            await AuthService.client.from('playback_servers').insert({
              'movie_id': movieId,
              'source_page_url': emptyNull(item['page_url']),
              'server_name': 'S' + (nextOrder + 1).toString(),
              'stream_url': streamUrl, 'sort_order': nextOrder++, 'is_active': true,
            });
          }
          await _ensureContentInPackages('movie', movieId);
        } else {
          final choice = await _askSeasonMerge(
            title, matches,
            suggestedSeason: _extractSeasonNumber(
                  '$title ${item['page_url'] ?? ''}') ?? 2,
          ); if (choice == null) continue;
          final seriesId = choice['series_id']?.toString() ?? '';
          final seasonNumber = (choice['season_number'] as num?)?.toInt() ?? 2;
          if (_isAkwamPage(item['page_url'])) await _saveAkwamSeriesEpisodes(seriesId, item['page_url'].toString(), seasonNumber: seasonNumber);
          await _ensureSeriesInPackage(seriesId);
        }
      } else if (action == 'separate') {
        final data = <String, dynamic>{'title': title, 'poster_url': emptyNull(item['poster_url']), 'backdrop_url': emptyNull(item['backdrop_url']), 'description': emptyNull(item['description']), 'category': _categoriesForItem(item), 'release_year': int.tryParse(item['release_year']?.toString() ?? ''), 'rating': double.tryParse(item['rating']?.toString() ?? ''), 'director': emptyNull(item['director']), 'cast': emptyNull(item['cast']), 'is_published': publish, 'source_page_url': emptyNull(item['page_url'])};
        final table = type == 'series' ? 'series' : 'movies';
        if (type == 'series') await SeriesMetadataRepair.enrichNew(data);
        final saved = await AuthService.client.from(table).insert(data).select('id').single();
        final id = saved['id'].toString(); await _ensureContentInPackages(type, id);
        if (type == 'series' && _isAkwamPage(item['page_url'])) await _saveAkwamSeriesEpisodes(id, item['page_url'].toString(), seasonNumber: titledSeason(title)??1);
        if (type == 'movie') { final sources = (item['stream_sources'] as List? ?? []).whereType<Map>().map((v) => Map<String, dynamic>.from(v)).where((v) => (v['url']?.toString() ?? '').trim().isNotEmpty).toList(); if (sources.isNotEmpty) await AuthService.client.from('playback_servers').insert([for (var j = 0; j < sources.length; j++) {'movie_id': id, 'source_page_url': emptyNull(item['page_url']), 'server_name': 'S' + (j + 1).toString(), 'stream_url': sources[j]['url'].toString(), 'sort_order': j, 'is_active': true}]); }
        if (mounted) setState(() => imported++);
      }
      entry['resolved'] = true; entry['resolution'] = action;
      if (mounted) setState(() {});
    }
  }
  Future<void> importSelected() async {
    if (scanning || importing || _backgroundImportRunning) {
      message('انتظر حتى ينتهي جلب الصفحات أو الاستيراد الجاري أولاً.', true);
      return;
    }
    if (category.text.trim().isNotEmpty) _addCategoriesFromInput();
    final chosen = items.where((e) => selected.contains(e['page_url']?.toString())).toList().reversed.toList();
    if (chosen.isEmpty || packageIds.isEmpty) {
      message(packageIds.isEmpty ? 'اختر باقة واحدة على الأقل قبل الحفظ' : 'حدد العناصر التي تريد استيرادها', true);
      return;
    }
    setState(() { importing = true; imported = 0; duplicates = 0; failed = 0; manualDuplicates.clear(); monitorsCreated = 0; monitorFailures = 0; movieMonitorCreated = 0; movieMonitorFailures = 0; });
    try {
      final table = type == 'movie' ? 'movies' : 'series';
      final rows = await AuthService.client.from(table).select();
      final existingRecords = rows.map((row) => Map<String, dynamic>.from(row)).toList();
      final blockedRows = await AuthService.client
          .from('blocked_content_titles')
          .select('normalized_title')
          .eq('content_type', type);
      final blockedTitles = blockedRows
          .map((row) => row['normalized_title']?.toString() ?? '')
          .where((value) => value.isNotEmpty)
          .toSet();
      var akwamSeriesCount = 0;
      var episodeCount = 0;
      var episodeServerCount = 0;
      var episodeImportFailures = 0;
      var episodesWithoutServers = 0;
      for (var itemIndex = 0; itemIndex < chosen.length; itemIndex++) {
        if (!mounted) break;
        // Process large imports in groups of 5 with a brief delay between groups.
        if (itemIndex > 0 && itemIndex % 5 == 0) {
          if (mounted) setState(() {});
          await Future.delayed(const Duration(seconds: 2));
        }
        final item = chosen[itemIndex];
        final title = (item['title']?.toString() ?? '').trim();
        if (ContentPageImportService.isRejectedContentPage(
          item['page_url']?.toString() ?? '', title: title,
        )) {
          setState(() => failed++);
          continue;
        }
        if (title.isEmpty) { setState(() => failed++); continue; }
        if (blockedTitles.contains(normalize(title))) {
          setState(() => duplicates++);
          continue;
        }
        final year = int.tryParse(item['release_year']?.toString() ?? '');
        final sourceUrl = item['page_url']?.toString().trim() ?? '';
        final sourceAlreadyExists = sourceUrl.isNotEmpty && existingRecords.any(
          (record) => record['source_page_url']?.toString().trim() == sourceUrl,
        );
        if (sourceAlreadyExists && type=='series' && _isAkwamPage(sourceUrl)) {
          try{
          final match=existingRecords.firstWhere((row)=>row['source_page_url']?.toString().trim()==sourceUrl);
          final stats=await _saveAkwamSeriesEpisodes(match['id'].toString(),sourceUrl,seasonNumber:titledSeason(title)??1,missingOnly:true);
          episodeCount+=stats['episodes']??0;
          episodeServerCount+=stats['servers']??0;
          await _ensureSeriesInPackage(match['id'].toString());
          if(mounted)setState(()=>imported++);
          akwamSeriesCount++;
          } catch(_){if(mounted)setState(()=>failed++);}
          continue;
        }
        if (sourceAlreadyExists) {
          manualDuplicates.add({'item': item, 'matches': existingRecords.where((record) => record['source_page_url']?.toString().trim() == sourceUrl).toList(), 'reason': 'source_url', 'resolved': false});
          setState(() => duplicates++);
          continue;
        }
        final detectedVariantNumber =
            _extractSeasonNumber('$title $sourceUrl');
        final normalizedBaseTitle = _comparisonTitle(title);
        final exactTitleMatches = normalizedBaseTitle.isEmpty
            ? <Map<String, dynamic>>[]
            : existingRecords.where((record) {
                final oldYear = record['release_year']?.toString() ?? '';
                final newYear = year?.toString() ?? '';
                final yearsCompatible = oldYear.isEmpty || newYear.isEmpty || oldYear == newYear;
                return _comparisonTitle(record['title']?.toString() ?? '') ==
                    normalizedBaseTitle && yearsCompatible;
              }).toList();
        if(type=='series'&&detectedVariantNumber!=null&&exactTitleMatches.length==1&&_isAkwamPage(sourceUrl)){
          try{
          final id=exactTitleMatches.single['id'].toString();
          final stats=await _saveAkwamSeriesEpisodes(id,sourceUrl,seasonNumber:detectedVariantNumber,missingOnly:true);
          episodeCount+=stats['episodes']??0;
          episodeServerCount+=stats['servers']??0;
          await _ensureSeriesInPackage(id);
          if(mounted)setState(()=>imported++);
          akwamSeriesCount++;
          } catch(_){if(mounted)setState(()=>failed++);}
          continue;
        }
        var sameVariantAlreadyImported = false;
        if (exactTitleMatches.isNotEmpty) {
          if (detectedVariantNumber == null) {
            sameVariantAlreadyImported = true;
          } else if (type == 'series') {
            for (final record in exactTitleMatches) {
              final existingSeasons = await AuthService.client.from('seasons')
                  .select('id').eq('series_id', record['id'].toString())
                  .eq('season_number', detectedVariantNumber).limit(1);
              if (existingSeasons.isNotEmpty) {
                sameVariantAlreadyImported = true;
                break;
              }
            }
          } else {
            sameVariantAlreadyImported = exactTitleMatches.any((record) =>
              _extractSeasonNumber('${record['title'] ?? ''} ${record['source_page_url'] ?? ''}') ==
              detectedVariantNumber);
          }
        }
        if (sameVariantAlreadyImported) {
          setState(() => duplicates++);
          continue;
        }
        try {
          final data = <String, dynamic>{
            'title': title,
            'poster_url': emptyNull(item['poster_url']),
            'backdrop_url': emptyNull(item['backdrop_url']),
            'description': emptyNull(item['description']),
            'category': _categoriesForItem(item),
            'release_year': year,
            'rating': double.tryParse(item['rating']?.toString() ?? ''),
            'director': emptyNull(item['director']),
            'cast': emptyNull(item['cast']),
            'is_published': publish,
          };
          data['source_page_url'] = emptyNull(item['page_url']);
          data['source_monitor_enabled'] = type == 'movie'
              ? monitorMovies
              : monitorSeries;
          data['source_monitor_interval_minutes'] =
              type == 'movie' ? movieMonitorInterval : monitorInterval;
          if (type == 'series') await SeriesMetadataRepair.enrichNew(data);
          final saved = await AuthService.client.from(table).insert(data).select('id').single();
          final id = saved['id'].toString();
          existingRecords.add({'id': id, 'title': title, 'release_year': year, 'source_page_url': emptyNull(item['page_url'])});
          await _ensureContentInPackages(type, id);

          if (type == 'series' && _isAkwamPage(item['page_url'])) {
            akwamSeriesCount++;
            try {
              final stats = await _saveAkwamSeriesEpisodes(
                id, item['page_url'].toString(),
                seasonNumber: detectedVariantNumber ?? 1,
              );
              episodeCount += stats['episodes'] ?? 0;
              episodeServerCount += stats['servers'] ?? 0;
              episodeImportFailures += stats['failed'] ?? 0;
              episodesWithoutServers += stats['without_servers'] ?? 0;
            } catch (_) {
              episodeImportFailures++;
            }
          }

          if (type == 'series' && monitorSeries) {
            final sourceUrl = item['page_url']?.toString().trim() ?? '';
            final sourceUri = Uri.tryParse(sourceUrl);
            if (sourceUri != null &&
                (sourceUri.scheme == 'https' || sourceUri.scheme == 'http') &&
                sourceUri.host.isNotEmpty) {
              try {
                await AuthService.client.from('series_source_monitors').upsert({
                  'series_id': id,
                  'source_url': sourceUri.toString(),
                  'source_host': sourceUri.host,
                  'season_number': detectedVariantNumber ?? 1,
                  'check_interval_minutes': monitorInterval,
                  'is_active': true,
                }, onConflict: 'series_id,source_url');
                monitorsCreated++;
              } catch (_) {
                monitorFailures++;
              }
            } else {
              monitorFailures++;
            }
          }
          final sources = (item['stream_sources'] as List? ?? [])
              .whereType<Map>().map((e) => Map<String, dynamic>.from(e))
              .where((e) => (e['url']?.toString() ?? '').trim().isNotEmpty).toList();
          if (type == 'movie' && sources.isNotEmpty) {
            final serverRows = <Map<String, dynamic>>[];
            for (var i = 0; i < sources.length; i++) {
              final source = sources[i];
              serverRows.add({
                'movie_id': id,
                'source_page_url': emptyNull(item['page_url']),
                'server_name': 'S' + (i + 1).toString(),
                'stream_url': source['url'].toString(), 'sort_order': i, 'is_active': true,
              });
            }
            await AuthService.client.from('playback_servers').insert(serverRows);
          }
          setState(() => imported++);
        } catch (e) {
          if (e.toString().contains('23505') ||
              e.toString().contains('movies_source_page_url_unique') ||
              e.toString().contains('series_source_page_url_unique')) {
            setState(() => duplicates++);
          } else {
            setState(() => failed++);
          }
        }
      }
      if (type == 'movie' && monitorMovies) {
        final sourceUri = Uri.tryParse(url.text.trim());
        if (sourceUri != null &&
            (sourceUri.scheme == 'https' || sourceUri.scheme == 'http') &&
            sourceUri.host.isNotEmpty && sourceUri.userInfo.isEmpty) {
          try {
            for (final targetPackageId in packageIds) {
              await AuthService.client.from('movie_source_monitors').upsert({
                'package_id': targetPackageId,
                'source_url': sourceUri.toString(),
                'source_host': sourceUri.host,
                'category': selectedCategories.isEmpty ? null : selectedCategories.join('، '),
                'check_interval_minutes': movieMonitorInterval,
                'is_active': true,
              }, onConflict: 'package_id,source_url');
              movieMonitorCreated++;
            }
          } catch (_) {
            movieMonitorFailures = 1;
          }
        } else {
          movieMonitorFailures = 1;
        }
      }
      if (type == 'series' && monitorSeries) {
        final categoryUri = Uri.tryParse(url.text.trim());
        if (categoryUri != null &&
            (categoryUri.scheme == 'https' || categoryUri.scheme == 'http') &&
            categoryUri.host.isNotEmpty && categoryUri.userInfo.isEmpty) {
          try {
            for (final targetPackageId in packageIds) {
              await AuthService.client.from('series_section_monitors').upsert({
                'package_id': targetPackageId,
                'source_url': categoryUri.toString(),
                'source_host': categoryUri.host,
                'category': selectedCategories.isEmpty ? null : selectedCategories.join('، '),
                'check_interval_minutes': monitorInterval,
                'is_active': true,
              }, onConflict: 'package_id,source_url');
            }
          } catch (_) {
            monitorFailures = 1;
          }
        } else {
          monitorFailures = 1;
        }
      }
      message('اكتمل الاستيراد: $imported جديد • $duplicates مكرر • $failed تعذر استيراده' +
          (type == 'series' && akwamSeriesCount > 0
              ? ' • أكوام: تمت معالجة $akwamSeriesCount مسلسل، وحُفظت $episodeCount حلقة و$episodeServerCount سيرفر'
                  + (episodeImportFailures > 0 ? ' • تعذر استيراد/حفظ $episodeImportFailures' : '')
                  + (episodesWithoutServers > 0 ? ' • $episodesWithoutServers حلقة بلا سيرفر' : '')
              : '') +
          (type == 'series' && monitorSeries
              ? ' • تمت جدولة $monitorsCreated للمراقبة • تعذر تفعيل المراقبة لـ $monitorFailures'
              : type == 'movie' && monitorMovies
                  ? (movieMonitorCreated > 0
                      ? ' • تم حفظ قسم الأفلام للمراقبة التلقائية'
                      : ' • تعذر حفظ رابط المراقبة')
                  : ''));
    } catch (e) { message('تعذر الاستيراد: $e', true); }
    finally { if (mounted) setState(() => importing = false); }
  }

  String? _categoriesForItem(Map<String, dynamic> item) {
    final values = <String>{};
    final raw = item['category']?.toString() ?? '';
    values.addAll(raw.split(RegExp(r'[,،|;؛]+')).map((v) => v.trim()).where((v) => v.isNotEmpty));
    values.addAll(selectedCategories);
    return values.isEmpty ? null : values.join('، ');
  }

  dynamic emptyNull(dynamic value) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? null : text;
  }

  void _addCategoriesFromInput() {
    final values = category.text
        .split(RegExp(r'[,،|;؛\n]+'))
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty);
    setState(() {
      selectedCategories.addAll(values);
      category.clear();
    });
  }

  void message(String text, [bool isError = false]) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(text), backgroundColor: isError ? Colors.red.shade800 : null,
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (!AuthService.isLoggedIn || !AuthService.isAdmin) {
      return Scaffold(backgroundColor: bg, body: const Center(child: Text('ليس لديك صلاحية الوصول')));
    }
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: bg,
        appBar: AppBar(backgroundColor: bg, title: Text('استيراد المحتوى من المواقع', style: TextStyle(color: accent))),
        body: Stack(children: [
          ListView(padding: const EdgeInsets.all(14), children: [
          Card(color: panel, child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              TextField(controller: url, textDirection: TextDirection.ltr,
                style: TextStyle(color: AppTheme.text),
                decoration: const InputDecoration(labelText: 'رابط صفحة القسم', hintText: 'https://example.com/indian-movies')),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: fetchAllPages,
                activeColor: accent,
                title: const Text('جلب القسم بالكامل'),
                subtitle: const Text('اكتشاف آخر صفحة ومتابعة الجلب حتى نهاية القسم'),
                onChanged: scanning || importing
                    ? null
                    : (value) => setState(() {
                          fetchAllPages = value;
                          items = [];
                          selected.clear();
                          _scannedCategoryUrl = null;
                          _scannedContentType = null;
                          _scannedPageLimit = null;
                        }),
              ),
              const SizedBox(height: 4),
              TextField(
                controller: pageCount,
                keyboardType: TextInputType.number,
                textDirection: TextDirection.ltr,
                style: TextStyle(color: AppTheme.text),
                decoration: const InputDecoration(
                  labelText: 'عدد الصفحات المطلوب استيرادها',
                  hintText: 'مثلاً 20 أو 30 (من 1 إلى 100)',
                ),
                enabled: !importing && !fetchAllPages,
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                value: type, dropdownColor: panel,
                decoration: const InputDecoration(labelText: 'نوع المحتوى'),
                items: const [
                  DropdownMenuItem(value: 'movie', child: Text('أفلام')),
                  DropdownMenuItem(value: 'series', child: Text('مسلسلات')),
                ],
                onChanged: scanning || importing ? null : (v) async {
                  if (v == null) return;
                  setState(() {
                    type = v;
                    items = [];
                    selected.clear();
                    packageIds.clear();
                    _scannedCategoryUrl = null;
                    _scannedContentType = null;
                    _scannedPageLimit = null;
                  });
                  await loadPackages();
                },
              ),
              const SizedBox(height: 12),
              if (loadingPackages)
                Center(child: CircularProgressIndicator(color: accent))
              else if (packages.isNotEmpty) ...[
                OutlinedButton.icon(
                  onPressed: scanning || importing ? null : _choosePackages,
                  icon: const Icon(Icons.inventory_2_outlined),
                  label: Text(packageIds.isEmpty
                      ? 'اختيار الباقات المستهدفة'
                      : 'الباقات المستهدفة: ${packageIds.length} محددة'),
                ),
                if (packageIds.isNotEmpty)
                  Text(
                    packages
                        .where((p) => packageIds.contains(p['id'].toString()))
                        .map((p) => p['name'].toString())
                        .join(' • '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppTheme.secondaryText, fontSize: 11),
                  ),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: category,
                style: TextStyle(color: AppTheme.text),
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _addCategoriesFromInput(),
                decoration: InputDecoration(
                  labelText: 'التصنيفات الاختيارية',
                  hintText: 'أدخل تصنيفاً واضغط إضافة، ويمكن اختيار عدة تصنيفات',
                  suffixIcon: IconButton(
                    tooltip: 'إضافة التصنيف',
                    onPressed: scanning || importing ? null : _addCategoriesFromInput,
                    icon: const Icon(Icons.add_circle_outline),
                  ),
                ),
              ),
              if (selectedCategories.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: selectedCategories.map((value) => InputChip(
                    label: Text(value),
                    onDeleted: scanning || importing
                        ? null
                        : () => setState(() => selectedCategories.remove(value)),
                  )).toList(),
                ),
                TextButton.icon(
                  onPressed: scanning || importing
                      ? null
                      : () => setState(() => selectedCategories.clear()),
                  icon: const Icon(Icons.clear),
                  label: const Text('مسح التصنيفات المختارة'),
                ),
              ],
              SwitchListTile(
                contentPadding: EdgeInsets.zero, value: publish, activeColor: accent,
                title: const Text('النشر مباشرة بعد الاستيراد'),
                subtitle: const Text('عند إيقافه تُحفظ العناصر كمسودات'),
                onChanged: scanning || importing ? null : (v) => setState(() => publish = v),
              ),
              if (type == 'movie') ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: monitorMovies,
                  activeColor: accent,
                  title: const Text('مراقبة قسم الأفلام وإضافة الجديد تلقائياً'),
                  subtitle: const Text('يحفظ رابط القسم والباقة المحددة، ويضيف أي فيلم جديد يظهر لاحقاً تلقائياً'),
                  onChanged: scanning || importing ? null : (v) => setState(() => monitorMovies = v),
                ),
                if (monitorMovies)
                  DropdownButtonFormField<int>(
                    value: movieMonitorInterval,
                    dropdownColor: panel,
                    decoration: const InputDecoration(labelText: 'فترة فحص قسم الأفلام'),
                    items: const [
                      DropdownMenuItem(value: 15, child: Text('كل 15 دقيقة')),
                      DropdownMenuItem(value: 30, child: Text('كل 30 دقيقة')),
                      DropdownMenuItem(value: 60, child: Text('كل ساعة')),
                      DropdownMenuItem(value: 180, child: Text('كل 3 ساعات')),
                      DropdownMenuItem(value: 360, child: Text('كل 6 ساعات')),
                      DropdownMenuItem(value: 720, child: Text('كل 12 ساعة')),
                      DropdownMenuItem(value: 1440, child: Text('كل 24 ساعة')),
                    ],
                    onChanged: scanning || importing ? null : (v) {
                      if (v != null) setState(() => movieMonitorInterval = v);
                    },
                  ),
              ],
              if (type == 'series') ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: monitorSeries,
                  activeColor: accent,
                  title: const Text('مراقبة المسلسلات وإضافة الحلقات تلقائياً'),
                  subtitle: const Text('يحفظ رابط صفحة كل مسلسل ويفحص الحلقات الجديدة بالخلفية'),
                  onChanged: scanning || importing ? null : (v) => setState(() => monitorSeries = v),
                ),
                if (monitorSeries)
                  DropdownButtonFormField<int>(
                    value: monitorInterval,
                    dropdownColor: panel,
                    decoration: const InputDecoration(labelText: 'فترة فحص الحلقات'),
                    items: const [
                      DropdownMenuItem(value: 15, child: Text('كل 15 دقيقة')),
                      DropdownMenuItem(value: 30, child: Text('كل 30 دقيقة')),
                      DropdownMenuItem(value: 60, child: Text('كل ساعة')),
                      DropdownMenuItem(value: 180, child: Text('كل 3 ساعات')),
                      DropdownMenuItem(value: 360, child: Text('كل 6 ساعات')),
                      DropdownMenuItem(value: 720, child: Text('كل 12 ساعة')),
                      DropdownMenuItem(value: 1440, child: Text('كل 24 ساعة')),
                    ],
                    onChanged: scanning || importing ? null : (v) {
                      if (v != null) setState(() => monitorInterval = v);
                    },
                  ),
              ],
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: scanning ||
                              _backgroundScanRunning ||
                              (_preflightReady && _backgroundImportRunning)
                          ? null
                          : scanThenImport,
                      icon: _backgroundScanRunning
                          ? const SizedBox(
                              width: 17,
                              height: 17,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(_preflightReady
                              ? Icons.cloud_upload_outlined
                              : Icons.travel_explore),
                      label: Text(_preflightReady
                          ? 'استيراد نتائج الفحص'
                          : 'فحص ثم استيراد'),
                      style: FilledButton.styleFrom(
                        backgroundColor: accent,
                        foregroundColor: Colors.white,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: importing || _backgroundImportRunning
                          ? null
                          : () => startBackgroundImport(),
                      icon: const Icon(Icons.downloading_outlined),
                      label: const Text('استيراد مباشر'),
                    ),
                  ),
                ],
              ),
              if (_backgroundScanRunning && scanJob != null)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    scanJob!['message']?.toString() ?? 'جارٍ فحص الرابط...',
                    style: TextStyle(
                      color: AppTheme.secondaryText,
                      fontSize: 11,
                    ),
                  ),
                ),
              if (_preflightReady)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    'اكتمل الفحص: تم العثور على ${items.length} عنصر. راجع النتائج وحدد ما تريد استيراده ثم اضغط «استيراد نتائج الفحص».',
                    style: TextStyle(
                      color: AppTheme.secondaryText,
                      fontSize: 11,
                      height: 1.5,
                    ),
                  ),
                ),
              Text('يفحص عدد الصفحات الذي تحدده (حتى 100 صفحة) ويجمع حتى ' + ContentCategoryImportService.maxItems.toString() +
                  ' عنصر على دفعات لتخفيف الضغط على الموقع والجهاز. في أكوام ينتقل تلقائياً من الصفحة الأولى إلى التالية بتغيير رقم page. قد تحتاج المواقع المعتمدة على JavaScript أو التي تمنع القراءة إلى محلّل خاص.',
                style: TextStyle(color: AppTheme.secondaryText, fontSize: 11, height: 1.5)),
            ]),
          )),
          if (error != null) Card(color: panel, child: Padding(
            padding: const EdgeInsets.all(12), child: Text(error!, style: const TextStyle(color: Colors.redAccent)),
          )),
          if (items.isNotEmpty || backgroundJob != null) ...[
            if (items.isNotEmpty) Card(
              color: panel,
              child: ExpansionTile(
                initiallyExpanded: previewExpanded,
                onExpansionChanged: (expanded) => setState(() => previewExpanded = expanded),
                title: Text('معاينة المحتوى (${items.length})', style: TextStyle(color: accent, fontWeight: FontWeight.bold)),
                subtitle: Text('تم تحديد ${selected.length} من ${items.length} • افتح القائمة لاختيار ما تريد', style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      onPressed: importing ? null : () => setState(() {
                        if (selected.length == items.length) { selected.clear(); }
                        else { selected.addAll(items.map((e) => e['page_url'].toString())); }
                      }),
                      child: Text(selected.length == items.length ? 'إلغاء تحديد الكل' : 'تحديد الكل'),
                    ),
                  ),
                  SizedBox(
                    height: 420,
                    child: ListView.builder(
                      itemCount: items.length,
                      itemBuilder: (context, index) {
                        final item = items[index];
                        final page = item['page_url'].toString();
                        final poster = item['poster_url']?.toString() ?? '';
                        return CheckboxListTile(
                          value: selected.contains(page),
                          activeColor: accent,
                          onChanged: importing ? null : (v) => setState(() {
                            if (v == true) selected.add(page); else selected.remove(page);
                          }),
                          title: Text(item['title']?.toString() ?? 'بدون عنوان', style: TextStyle(color: AppTheme.text)),
                          subtitle: Text([
                            if ((item['release_year']?.toString() ?? '').isNotEmpty) item['release_year'].toString(),
                            if ((item['category']?.toString() ?? '').isNotEmpty) item['category'].toString(),
                          ].join(' • '), style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                          secondary: poster.isEmpty ? Icon(Icons.movie, color: accent)
                              : Image.network(poster, width: 48, height: 68, fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) => Icon(Icons.movie, color: accent)),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),

            if (backgroundJob != null)
              Card(
                color: panel,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.downloading_outlined, color: accent),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'حالة الاستيراد: ${backgroundJob!['status'] == 'running' ? 'قيد التنفيذ' : backgroundJob!['status'] == 'queued' ? 'بانتظار التنفيذ' : backgroundJob!['status'] == 'completed' ? 'مكتمل' : backgroundJob!['status'] == 'failed' ? 'فشل' : 'ملغي'}',
                              style: TextStyle(color: AppTheme.text, fontWeight: FontWeight.bold),
                            ),
                          ),
                          Text(
                            '${backgroundJob!['processed'] ?? 0}/${backgroundJob!['total'] ?? 0}',
                            style: TextStyle(color: accent, fontWeight: FontWeight.bold),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      LinearProgressIndicator(
                        value: _backgroundProgress,
                        minHeight: 7,
                        backgroundColor: AppTheme.secondaryText.withOpacity(0.18),
                        valueColor: AlwaysStoppedAnimation<Color>(accent),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        backgroundJob!['message']?.toString() ?? '',
                        style: TextStyle(color: AppTheme.secondaryText, fontSize: 12),
                      ),

                      if (['queued', 'running'].contains(backgroundJob!['status']))
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: cancelBackgroundImport,
                            icon: const Icon(Icons.stop_circle_outlined, color: Colors.redAccent),
                            label: const Text('إيقاف الاستيراد', style: TextStyle(color: Colors.redAccent)),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            if (manualDuplicates.any((v) => v['resolved'] != true))
              Align(alignment: Alignment.centerLeft, child: TextButton.icon(onPressed: importing ? null : _reviewManualDuplicates, icon: const Icon(Icons.content_copy_outlined), label: Text('مراجعة المكررات (' + manualDuplicates.where((v) => v['resolved'] != true).length.toString() + ')'))),
            if (imported + duplicates + failed > 0)
              Card(color: panel, child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text('تمت الإضافة: $imported • المكرر: $duplicates • تعذر: $failed'),
              )),
          ],
          ]),
          Positioned(
            left: 0,
            bottom: 0,
            child: IgnorePointer(
              child: Opacity(opacity: 0.01, child: _dynamicScanner.buildView()),
            ),
          ),
        ]),
      ),
    );
  }
}
