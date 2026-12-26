import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'admin_auth_service.dart';
import 'device_playback_refresh.dart';
import 'app_theme.dart';
import 'movie_monitor_page.dart';
import 'series_monitor_page.dart';

class AutomaticMonitoringPage extends StatefulWidget {
  final Future<void> Function({required bool forSeries})? onRefreshAllPlaybackServers;
  final Map<String,dynamic>? focusedContent;
  final bool focusedSeries;
  const AutomaticMonitoringPage({super.key, this.onRefreshAllPlaybackServers,
    this.focusedContent, this.focusedSeries = false});

  @override
  State<AutomaticMonitoringPage> createState() => _AutomaticMonitoringPageState();
}

class _AutomaticMonitoringPageState extends State<AutomaticMonitoringPage> {
  Map<String, dynamic>? _latestRun;
  bool _loading = true;
  bool _starting = false;
  bool _refreshPaused = false;
  String? _error;
  Timer? _pollTimer;
  int _refreshTotal = 0;
  int _refreshProcessed = 0;
  int _refreshSucceeded = 0;
  int _refreshFailed = 0;
  int _refreshSkipped = 0;
  List<Map<String, String>> _failedRefreshItems = [];
  Map<String, dynamic>? _lastRefreshLog;
  static const String _refreshLogKey = 'shamtv_playback_refresh_log_v1';

  @override
  void initState() {
    super.initState();
    if (widget.focusedContent != null) {
      _loading = false;
      return;
    }
    _loadLatest();
    _loadRefreshLog();
    _pollTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_latestRun?['status'] == 'running') _loadLatest(silent: true);
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadLatest({bool silent = false}) async {
    if (!AuthService.isLoggedIn || !AuthService.isAdmin) return;
    if (!silent && mounted) setState(() => _loading = true);
    try {
      final rows = await AuthService.client.from('content_monitor_runs')
          .select('id,status,movies_done,series_done,channels_done,movies_error,series_error,channels_error,started_at,finished_at,created_at')
          .order('created_at', ascending: false)
          .limit(1);
      if (!mounted) return;
      setState(() {
        _latestRun = rows.isEmpty ? null : Map<String, dynamic>.from(rows.first);
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<Map<String, dynamic>?> _chooseContent({required bool forSeries}) async {
    final controller = TextEditingController();
    List<Map<String, dynamic>> results = [];
    bool searching = false;
    String? searchError;
    final selected = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            backgroundColor: AppTheme.panel,
            title: Text(forSeries ? 'اختيار مسلسل' : 'اختيار فيلم',
              style: TextStyle(color: AppTheme.primary)),
            content: SizedBox(
              width: 520,
              height: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(children: [
                    Expanded(child: TextField(
                      controller: controller,
                      autofocus: true,
                      style: TextStyle(color: AppTheme.text),
                      decoration: const InputDecoration(hintText: 'اكتب اسم المحتوى للبحث'),
                      onSubmitted: (_) async {
                        setDialogState(() { searching = true; searchError = null; });
                        try {
                          final rows = await AuthService.client
                            .from(forSeries ? 'series' : 'movies')
                            .select('id,title')
                            .ilike('title', '%${controller.text.trim()}%')
                            .order('title')
                            .limit(30);
                          setDialogState(() => results = rows.map((e) => Map<String, dynamic>.from(e)).toList());
                        } catch (e) { setDialogState(() => searchError = e.toString()); }
                        finally { setDialogState(() => searching = false); }
                      },
                    )),
                    IconButton(
                      onPressed: searching ? null : () async {
                        setDialogState(() { searching = true; searchError = null; });
                        try {
                          final rows = await AuthService.client
                            .from(forSeries ? 'series' : 'movies')
                            .select('id,title')
                            .ilike('title', '%${controller.text.trim()}%')
                            .order('title')
                            .limit(30);
                          setDialogState(() => results = rows.map((e) => Map<String, dynamic>.from(e)).toList());
                        } catch (e) { setDialogState(() => searchError = e.toString()); }
                        finally { setDialogState(() => searching = false); }
                      },
                      icon: const Icon(Icons.search),
                    ),
                  ]),
                  const SizedBox(height: 8),
                  if (searching) const CircularProgressIndicator(),
                  if (searchError != null) Text(searchError!, style: const TextStyle(color: Colors.redAccent)),
                  if (!searching && results.isEmpty)
                    Text('ابحث عن ${forSeries ? 'مسلسل' : 'فيلم'} ثم اختره من النتائج',
                      style: TextStyle(color: AppTheme.secondaryText, fontSize: 12)),
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: results.length,
                      itemBuilder: (context, index) {
                        final item = results[index];
                        return ListTile(
                          title: Text(item['title']?.toString() ?? 'بدون عنوان',
                            style: TextStyle(color: AppTheme.text)),
                          onTap: () => Navigator.pop(dialogContext, item),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext),
                child: const Text('إلغاء')),
            ],
          ),
        ),
      ),
    );
    controller.dispose();
    return selected;
  }

  Future<void> _loadRefreshLog() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_refreshLogKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is Map && mounted) {
        final log = Map<String, dynamic>.from(decoded);
        final failed = (log['failed_items'] as List? ?? const [])
            .whereType<Map>()
            .map((item) => Map<String, String>.from(item.map(
              (key, value) => MapEntry(key.toString(), value.toString()),
            )))
            .toList();
        setState(() {
          _lastRefreshLog = log;
          _failedRefreshItems = failed;
        });
      }
    } catch (_) {}
  }

  Future<void> _saveRefreshLog(Map<String, dynamic> log) async {
    _lastRefreshLog = log;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_refreshLogKey, jsonEncode(log));
    } catch (_) {}
    if (mounted) setState(() {});
  }

  // Pause the refresh loop during connectivity loss and continue once a network returns.
  Future<void> _waitForNetwork() async {
    while (mounted) {
      try {
        final connections = await Connectivity().checkConnectivity();
        if (connections.any((connection) => connection != ConnectivityResult.none)) {
          if (_refreshPaused && mounted) setState(() => _refreshPaused = false);
          return;
        }
      } catch (_) {
        // Treat an unavailable connectivity service as a temporary outage.
      }
      if (!_refreshPaused && mounted) setState(() => _refreshPaused = true);
      await Future.delayed(const Duration(seconds: 3));
    }
  }

  Future<void> _runRefreshItems(List<Map<String, String>> items, String label, {bool allowDeviceFallback = false}) async {
    final startedAt = DateTime.now().toIso8601String();
    _failedRefreshItems = [];
    setState(() {
      _refreshTotal = items.length;
      _refreshProcessed = 0;
      _refreshSucceeded = 0;
      _refreshFailed = 0;
      _refreshSkipped = 0;
      _refreshPaused = false;
    });

    Future<Map<String, String>> process(Map<String, String> item) async {
      final id = item['id'] ?? '';
      final type = item['contentType'] ?? 'movie';
      if (id.isEmpty) return {'status': 'skipped'};
      try {
        final response = await AuthService.client.functions.invoke(
          'refresh-playback-link',
          body: {
            'contentType': type,
            'contentId': id,
            'mode': 'refresh_candidates',
            'rotateOnly': false,
          },
        ).timeout(const Duration(seconds: 45));
        final data = response.data;
        if (data is Map && data['success'] == true &&
            ((data['servers'] is List && (data['servers'] as List).isNotEmpty) ||
             (data['newServers'] is List && (data['newServers'] as List).isNotEmpty))) {
          return {'status': 'success'};
        }
        if (data is Map && data['reason'] == 'no_source_page') return {'status': 'skipped'};
        if (allowDeviceFallback && mounted && data is Map &&
            const ['no_healthy_new_sources', 'no_verified_movie_media'].contains(data['reason'])) {
          try {
            final count = await DevicePlaybackRefresh.refresh(type, id);
            if (count > 0) return {'status': 'success'};
            return {'status': 'failed', 'reason': 'لم يعثر الخادم ولا الجهاز على رابط فيديو مباشر صالح؛ بقيت السيرفرات القديمة'};
          } catch (_) {
            return {'status': 'failed', 'reason': 'تعذر الفحص أو الحفظ من الجهاز؛ بقيت السيرفرات القديمة'};
          }
        }
        return {
          'status': 'failed',
          'reason': data is Map
              ? (data['error'] ?? data['reason'] ?? 'لم يتم العثور على سيرفر صالح').toString()
              : 'استجابة غير متوقعة من الخادم',
        };
      } on SocketException catch (e) {
        return {'status': 'network', 'reason': e.message};
      } on HandshakeException catch (e) {
        return {'status': 'network', 'reason': e.message};
      } on TimeoutException catch (e) {
        return {'status': 'network', 'reason': e.message ?? 'انتهت مهلة الاتصال'};
      } catch (e) {
        final message = e.toString();
        if (message.contains('SocketException') ||
            message.contains('Failed host lookup') ||
            message.contains('Failed to fetch')) {
          return {'status': 'network', 'reason': message};
        }
        return {'status': 'failed', 'reason': message};
      }
    }

    for (var start = 0; start < items.length; start += 2) {
      if (!mounted) return;
      if (start > 0) await Future<void>.delayed(const Duration(milliseconds: 900));
      var pending = items.skip(start).take(2).toList();
      while (pending.isNotEmpty && mounted) {
        await _waitForNetwork();
        if (!mounted) return;
        final results = await Future.wait(pending.map(process));
        final retry = <Map<String, String>>[];
        for (var index = 0; index < results.length; index++) {
          final result = results[index];
          final status = result['status'];
          if (status == 'network') {
            retry.add(pending[index]);
          } else {
            if (status == 'success') {
              _refreshSucceeded++;
            } else if (status == 'skipped') {
              _refreshSkipped++;
            } else {
              _refreshFailed++;
              _failedRefreshItems.add({
                ...pending[index],
                'reason': result['reason'] ?? 'فشل التحديث',
              });
            }
            _refreshProcessed++;
          }
        }
        if (retry.isNotEmpty) {
          if (mounted) setState(() => _refreshPaused = true);
          await Future.delayed(const Duration(seconds: 4));
          pending = retry;
        } else {
          pending = [];
        }
        if (mounted) setState(() {});
      }
    }

    final log = <String, dynamic>{
      'label': label,
      'started_at': startedAt,
      'finished_at': DateTime.now().toIso8601String(),
      'total': _refreshTotal,
      'processed': _refreshProcessed,
      'succeeded': _refreshSucceeded,
      'failed': _refreshFailed,
      'skipped': _refreshSkipped,
      'failed_items': _failedRefreshItems,
    };
    await _saveRefreshLog(log);
    if (mounted) setState(() => _refreshPaused = false);
    _message('انتهى $label: فُحص $_refreshProcessed • نجح $_refreshSucceeded • فشل $_refreshFailed • بلا مصدر $_refreshSkipped');
  }

  Future<void> _refreshSingleContent({required bool forSeries, Map<String,dynamic>? selectedContent}) async {
    if (_starting) return;
    final selected = selectedContent ?? await _chooseContent(forSeries: forSeries);
    if (selected == null || !mounted) return;
    setState(() => _starting = true);
    try {
      final items = <Map<String, String>>[];
      if (forSeries) {
        final seasons = await AuthService.client.from('seasons')
          .select('id').eq('series_id', selected['id'].toString());
        for (final season in seasons) {
          for (var offset=0;;offset+=200) {
            final episodes = await AuthService.client.from('episodes')
              .select('id').eq('season_id', season['id'].toString()).order('id').range(offset,offset+199);
            items.addAll(episodes.map((e) => {'id': e['id'].toString(), 'contentType': 'episode'}));
            if (episodes.length < 200) break;
          }
        }
      } else {
        items.add({'id': selected['id'].toString(), 'contentType': 'movie'});
      }
      if (items.isEmpty) {
        _message(forSeries ? 'المسلسل لا يحتوي على حلقات' : 'لم يتم العثور على الفيلم');
        return;
      }
      await _runRefreshItems(items, 'تحديث سيرفرات ${selected['title']}', allowDeviceFallback: true);
    } catch (e) {
      _message('تعذر تحديث المحتوى: $e', error: true);
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _runAllPlaybackRefresh({required bool forSeries}) async {
    if (_starting) return;
    setState(() => _starting = true);
    try {
      final table = forSeries ? 'episodes' : 'movies';
      final contentType = forSeries ? 'episode' : 'movie';
      final items = <Map<String, String>>[];
      const pageSize = 300;
      var offset = 0;
      while (true) {
        final rows = await AuthService.client.from(table).select('id')
            .eq('is_published', true).order('id')
            .range(offset, offset + pageSize - 1);
        items.addAll(rows.map((row) => {'id': row['id'].toString(), 'contentType': contentType}));
        if (rows.length < pageSize) break;
        offset += pageSize;
      }
      if (items.isEmpty) {
        _message('لا يوجد محتوى منشور لتحديث سيرفراته');
        return;
      }
      await _runRefreshItems(items, forSeries ? 'تحديث سيرفرات جميع المسلسلات' : 'تحديث سيرفرات جميع الأفلام');
    } catch (e) {
      _message('تعذر بدء التحديث الشامل: $e', error: true);
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _retryFailedRefreshItems() async {
    if (_starting || _failedRefreshItems.isEmpty) return;
    final retryItems = List<Map<String, String>>.from(_failedRefreshItems);
    setState(() => _starting = true);
    try {
      await _runRefreshItems(retryItems, 'إعادة محاولة السيرفرات الفاشلة', allowDeviceFallback: retryItems.length <= 10);
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _startScan() async {
    if (_starting) return;
    setState(() => _starting = true);
    try {
      final response = await AuthService.client.functions.invoke(
        'content-monitor-trigger',
        body: const <String, dynamic>{},
      );
      if (response.status < 200 || response.status >= 300) {
        throw Exception(response.data?.toString() ?? 'تعذر بدء الفحص');
      }
      await _loadLatest(silent: true);
      if (!mounted) return;
      final data = response.data;
      final alreadyRunning = data is Map && data['already_running'] == true;
      _message(alreadyRunning
          ? 'الفحص يعمل بالفعل بالخلفية، تم عرض حالته الحالية'
          : 'بدأ فحص مصادر الأفلام والمسلسلات بالخلفية');
    } catch (e) {
      if (mounted) _message('تعذر بدء الفحص: $e', error: true);
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  void _message(String value, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(value),
      backgroundColor: error ? Colors.red.shade800 : null,
    ));
  }

  String _date(dynamic value) {
    final date = DateTime.tryParse(value?.toString() ?? '')?.toLocal();
    if (date == null) return 'غير متوفر';
    String two(int n) => n.toString().padLeft(2, '0');
    return '${date.year}/${two(date.month)}/${two(date.day)} • ${two(date.hour)}:${two(date.minute)}';
  }

  String _runLabel(String? status) {
    switch (status) {
      case 'running': return 'الفحص يعمل بالخلفية';
      case 'completed': return 'اكتمل الفحص بنجاح';
      case 'partial': return 'اكتمل الفحص مع وجود أخطاء';
      case 'failed': return 'فشل الفحص';
      default: return 'لم يبدأ فحص يدوي بعد';
    }
  }

  Color _runColor(String? status) {
    switch (status) {
      case 'running': return Colors.blueAccent;
      case 'completed': return Colors.green;
      case 'partial': return Colors.orangeAccent;
      case 'failed': return Colors.redAccent;
      default: return AppTheme.secondaryText;
    }
  }

  String _partLabel(dynamic done, dynamic error) {
    if (done != true) return 'قيد التنفيذ أو بانتظار دورها';
    if (error != null && error.toString().isNotEmpty) return 'انتهى مع أخطاء';
    return 'اكتمل';
  }

  Widget _categoryCard({
    required IconData icon,
    required String title,
    required String subtitle,
    required String status,
    required VoidCallback onTap,
  }) {
    return Card(
      color: AppTheme.panel,
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        leading: Icon(icon, color: AppTheme.primary, size: 28),
        title: Text(title, style: TextStyle(color: AppTheme.text, fontWeight: FontWeight.bold)),
        subtitle: Text('$subtitle\n$status',
          style: TextStyle(color: AppTheme.secondaryText, fontSize: 12)),
        isThreeLine: true,
        trailing: Icon(Icons.chevron_left, color: AppTheme.primary),
        onTap: onTap,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!AuthService.isLoggedIn || !AuthService.isAdmin) {
      return Scaffold(
        backgroundColor: AppTheme.background,
        appBar: AppBar(title: const Text('مراقبة السيرفرات')),
        body: const Center(child: Text('ليس لديك صلاحية الوصول')),
      );
    }

    if (widget.focusedContent != null) {
      final item = widget.focusedContent!;
      return Scaffold(
        backgroundColor: AppTheme.background,
        appBar: AppBar(title: Text('تحديث سيرفرات ${item['title'] ?? 'المحتوى'}')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          FilledButton.icon(onPressed: _starting ? null : () => _refreshSingleContent(
            forSeries: widget.focusedSeries, selectedContent:item),
            icon: const Icon(Icons.refresh), label: Text(_starting ? 'جارٍ التحديث...' : 'تحديث السيرفرات الآن')),
          if (_starting) LinearProgressIndicator(value: _refreshTotal == 0 ? null : _refreshProcessed / _refreshTotal),
          if (_refreshTotal > 0)
            Text('تم فحص $_refreshProcessed من $_refreshTotal • نجح $_refreshSucceeded • فشل $_refreshFailed • بلا مصدر $_refreshSkipped'),
          if (_refreshPaused) const Text('بانتظار عودة الاتصال'),
          if (!_starting && _failedRefreshItems.isNotEmpty)
            TextButton(onPressed: _retryFailedRefreshItems, child: const Text('إعادة محاولة العناصر الفاشلة')),
        ]),
      );
    }
    final run = _latestRun;
    final runStatus = run?['status']?.toString();
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: AppTheme.background,
        appBar: AppBar(
          backgroundColor: AppTheme.background,
          title: Text('مراقبة السيرفرات', style: TextStyle(color: AppTheme.primary)),
          actions: [
            IconButton(
              tooltip: 'تحديث الحالة',
              onPressed: () => _loadLatest(),
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        body: _loading
            ? Center(child: CircularProgressIndicator(color: AppTheme.primary))
            : ListView(
                padding: const EdgeInsets.all(14),
                children: [
                  Card(
                    color: AppTheme.panel,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text('فحص مصادر الأفلام والمسلسلات', style: TextStyle(
                            color: AppTheme.primary, fontSize: 17, fontWeight: FontWeight.bold)),
                          const SizedBox(height: 7),
                          Text('ابدأ فحص مصادر الأفلام والمسلسلات فوراً. سيستمر الفحص على الخادم بالخلفية حتى لو غادرت هذه الصفحة.',
                            style: TextStyle(color: AppTheme.secondaryText, fontSize: 12)),
                          const SizedBox(height: 14),
                          FilledButton.icon(
                            onPressed: _starting ? null : _startScan,
                            icon: _starting
                                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                                : const Icon(Icons.radar),
                            label: Text(_starting ? 'جارٍ بدء الفحص...' : runStatus == 'running' ? 'الفحص يعمل • تحديث الحالة' : 'فحص الأفلام والمسلسلات الآن'),
                            style: FilledButton.styleFrom(
                              backgroundColor: AppTheme.primary,
                              foregroundColor: Colors.black,
                              padding: const EdgeInsets.symmetric(vertical: 13),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Card(
                    color: AppTheme.panel,
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text('تحديث سيرفرات الأفلام والمسلسلات', style: TextStyle(
                            color: AppTheme.primary, fontSize: 16, fontWeight: FontWeight.bold)),
                          const SizedBox(height: 6),
                          Text('يجلب السيرفرات الجديدة، ولا يستبدل القديمة إلا بعد نجاح حفظ البدائل والتحقق منها.',
                            style: TextStyle(color: AppTheme.secondaryText, fontSize: 12)),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            onPressed: _starting ? null : () => _runAllPlaybackRefresh(forSeries: false),
                            icon: const Icon(Icons.movie_filter_outlined),
                            label: Text(_starting ? 'جارٍ التحديث...' : 'تحديث سيرفرات جميع الأفلام'),
                          ),
                          const SizedBox(height: 8),
                          OutlinedButton.icon(
                            onPressed: _starting ? null : () => _refreshSingleContent(forSeries: false),
                            icon: const Icon(Icons.search),
                            label: const Text('تحديث سيرفرات فيلم محدد'),
                          ),
                          const SizedBox(height: 6),
                          OutlinedButton.icon(
                            onPressed: _starting ? null : () => _refreshSingleContent(forSeries: true),
                            icon: const Icon(Icons.search),
                            label: const Text('تحديث سيرفرات مسلسل محدد'),
                          ),
                          if (_starting) ...[
                            const SizedBox(height: 10),
                            LinearProgressIndicator(
                              value: _refreshTotal == 0 ? null : _refreshProcessed / _refreshTotal,
                            ),
                            const SizedBox(height: 5),
                            Text(_refreshPaused ? 'انقطع الاتصال مؤقتاً؛ ستُستأنف العملية تلقائياً عند عودته. تم فحص $_refreshProcessed من $_refreshTotal.' : 'تم فحص $_refreshProcessed من $_refreshTotal • نجح $_refreshSucceeded • فشل $_refreshFailed • بلا مصدر $_refreshSkipped',
                              style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                          ],
                          const SizedBox(height: 8),
                          FilledButton.icon(
                            onPressed: _starting ? null : () => _runAllPlaybackRefresh(forSeries: true),
                            icon: const Icon(Icons.video_library_outlined),
                            label: Text(_starting ? 'جارٍ التحديث...' : 'تحديث سيرفرات جميع المسلسلات'),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Card(
                    color: AppTheme.panel,
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(children: [
                            Expanded(child: Text(_runLabel(runStatus),
                              style: TextStyle(color: _runColor(runStatus), fontWeight: FontWeight.bold))),
                            if (runStatus == 'running')
                              const SizedBox(width: 16, height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2)),
                          ]),
                          const SizedBox(height: 6),
                          Text('آخر بدء: ${_date(run?['started_at'])}',
                            style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                          if (run?['finished_at'] != null)
                            Text('انتهى: ${_date(run?['finished_at'])}',
                              style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                          if (run != null) ...[
                            const Divider(height: 20),
                            Text('الأفلام: ${_partLabel(run['movies_done'], run['movies_error'])}',
                              style: TextStyle(color: AppTheme.text, fontSize: 12)),
                            if ((run['movies_error']?.toString() ?? '').isNotEmpty)
                              Text(run['movies_error'].toString(), style: const TextStyle(color: Colors.orangeAccent, fontSize: 11)),
                            const SizedBox(height: 5),
                            Text('المسلسلات: ${_partLabel(run['series_done'], run['series_error'])}',
                              style: TextStyle(color: AppTheme.text, fontSize: 12)),
                            if ((run['series_error']?.toString() ?? '').isNotEmpty)
                              Text(run['series_error'].toString(), style: const TextStyle(color: Colors.orangeAccent, fontSize: 11)),
                          ],
                        ],
                      ),
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(_error!, style: const TextStyle(color: Colors.redAccent)),
                    ),
                  if (_lastRefreshLog != null)
                    Card(
                      color: AppTheme.panel,
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          Text('سجل آخر تحديث لسيرفرات الأفلام والمسلسلات',
                            style: TextStyle(color: AppTheme.primary, fontWeight: FontWeight.bold)),
                          const SizedBox(height: 6),
                          Text(_lastRefreshLog!['label']?.toString() ?? '',
                            style: TextStyle(color: AppTheme.text, fontSize: 12)),
                          Text('البدء: ${_date(_lastRefreshLog!['started_at'])}',
                            style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                          Text('الانتهاء: ${_date(_lastRefreshLog!['finished_at'])}',
                            style: TextStyle(color: AppTheme.secondaryText, fontSize: 11)),
                          Text('فُحص ${_lastRefreshLog!['processed'] ?? 0} • نجح ${_lastRefreshLog!['succeeded'] ?? 0} • فشل ${_lastRefreshLog!['failed'] ?? 0} • بلا مصدر ${_lastRefreshLog!['skipped'] ?? 0}',
                            style: TextStyle(color: AppTheme.text, fontSize: 12)),
                          for (final failedItem in _failedRefreshItems.take(10))
                            Text('${failedItem['id']}: ${failedItem['reason'] ?? 'فشل التحديث'}', style: const TextStyle(color: Colors.orangeAccent, fontSize: 10), maxLines: 2, overflow: TextOverflow.ellipsis),
                          if (_failedRefreshItems.isNotEmpty)
                            FilledButton.icon(
                              onPressed: _starting ? null : _retryFailedRefreshItems,
                              icon: const Icon(Icons.replay),
                              label: Text('إعادة محاولة العناصر الفاشلة (${_failedRefreshItems.length})'),
                            ),
                        ]),
                      ),
                    ),
                  const SizedBox(height: 12),
                  Text('حالة مصادر الأفلام والمسلسلات بالتفصيل', style: TextStyle(
                    color: AppTheme.primary, fontWeight: FontWeight.bold, fontSize: 15)),
                  const SizedBox(height: 8),
                  Card(
                    color: AppTheme.panel,
                    child: ListTile(
                      leading: Icon(Icons.tv, color: AppTheme.primary, size: 28),
                      title: Text('سيرفرات القنوات • إدارة يدوية',
                        style: TextStyle(color: AppTheme.text, fontWeight: FontWeight.bold)),
                      subtitle: Text('إضافة وتعديل وحذف السيرفرات من إدارة باقات القنوات فقط.',
                        style: TextStyle(color: AppTheme.secondaryText, fontSize: 12)),
                    ),
                  ),
                  _categoryCard(
                    icon: Icons.movie_outlined,
                    title: 'سيرفرات الأفلام',
                    subtitle: 'حالة كل قسم أفلام وعدد الأفلام المضافة',
                    status: 'فحص دوري كل 15 دقيقة',
                    onTap: () => Navigator.push(context, MaterialPageRoute(
                      builder: (_) => const MovieMonitorPage())),
                  ),
                  _categoryCard(
                    icon: Icons.live_tv_outlined,
                    title: 'سيرفرات المسلسلات',
                    subtitle: 'حالة كل قسم مسلسل وعدد الحلقات المضافة',
                    status: 'فحص دوري كل 15 دقيقة',
                    onTap: () => Navigator.push(context, MaterialPageRoute(
                      builder: (_) => const SeriesMonitorPage())),
                  ),
                ],
              ),
      ),
    );
  }
}
