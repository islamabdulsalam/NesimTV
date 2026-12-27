import 'dart:async';
import 'package:flutter/material.dart';
import 'app_theme.dart';
import 'shamtv_background_import_service.dart';
import 'series_repair_report.dart';

class BackgroundImportStatusPage extends StatefulWidget {
  const BackgroundImportStatusPage({super.key});

  @override
  State<BackgroundImportStatusPage> createState() => _BackgroundImportStatusPageState();
}

class _BackgroundImportStatusPageState extends State<BackgroundImportStatusPage> {
  Timer? _timer;
  List<Map<String, dynamic>> _jobs = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final jobs = await ShamTVBackgroundImportService.jobs();
    if (!mounted) return;
    setState(() {
      _jobs = jobs;
      _loading = false;
    });
  }

  int get _finishedCount => _jobs
      .where((job) => const {'completed', 'failed', 'cancelled'}.contains(job['status']?.toString()) &&
          !((job['pending_duplicates'] as List? ?? []).any((entry) => entry is Map && entry['resolved'] != true)))
      .length;

  Future<void> _reviewDuplicates(Map<String, dynamic> originalJob) async {
    final jobId = originalJob['id']?.toString() ?? '';
    if (jobId.isEmpty) return;
    var job = await ShamTVBackgroundImportService.job(jobId);
    if (job == null) return;
    final pending = (job['pending_duplicates'] as List? ?? []).map((v) => Map<String, dynamic>.from(v as Map)).toList();
    for (var i = 0; i < pending.length && mounted; i++) {
      final entry = pending[i];
      if (entry['resolved'] == true) continue;
      final item = Map<String, dynamic>.from(entry['item'] as Map? ?? {});
      final matches = (entry['matches'] as List? ?? []).whereType<Map>().map((v) => Map<String, dynamic>.from(v)).toList();
      final title = item['title']?.toString() ?? 'بدون عنوان';
      final matchText = matches.map((m) => (m['title'] ?? 'بدون عنوان').toString() + (m['release_year'] == null ? '' : ' (${m['release_year']})')).join('، ');
      final sourceUrl = item['page_url']?.toString() ?? '';
      final reason = entry['reason']?.toString();
      final action = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
        backgroundColor: AppTheme.panel,
        title: const Text('مراجعة عنصر متشابه'),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('العنصر الجديد: $title', style: const TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text('العنصر الموجود: ${matchText.isEmpty ? 'تطابق رابط المصدر' : matchText}'),
          if ((item['release_year'] ?? '').toString().isNotEmpty) Text('السنة: ${item['release_year']}'),
          if (sourceUrl.isNotEmpty) SelectableText('رابط المصدر: $sourceUrl'),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, 'skip'), child: const Text('تخطي')),
          if (reason != 'source_url' &&
              ((job!['content_type'] == 'series' && matches.any((m) => (m['id'] ?? '').toString().isNotEmpty)) ||
               (job!['content_type'] == 'movie' && matches.where((m) => (m['id'] ?? '').toString().isNotEmpty).length == 1)))
            TextButton(onPressed: () => Navigator.pop(ctx, 'merge'),
                child: Text(job!['content_type'] == 'movie' ? 'دمج السيرفرات مع الفيلم الموجود' : 'دمج كموسم')),
          if (reason != 'source_url') FilledButton(onPressed: () => Navigator.pop(ctx, 'separate'), child: const Text('استيراد منفرد')),
        ],
      ));
      if (action == null) break;
      String? seriesId;
      var seasonNumber = (entry['detected_season_number'] as num?)?.toInt() ?? 2;
      if (action == 'merge') {
        final valid = matches.where((m) => (m['id'] ?? '').toString().isNotEmpty).toList();
        if (valid.isEmpty) continue;
        if (job!['content_type'] == 'movie') {
          if (valid.length != 1) continue;
          seriesId = valid.single['id'].toString();
        } else {
          String selectedId = valid.first['id'].toString();
          final seasonController = TextEditingController(text: seasonNumber.toString());
          Map<String, dynamic>? choice;
          try {
            choice = await showDialog<Map<String, dynamic>>(context: context, builder: (ctx) => StatefulBuilder(builder: (ctx, setDialogState) => AlertDialog(
              backgroundColor: AppTheme.panel,
              title: const Text('دمج الموسم مع مسلسل موجود'),
              content: Column(mainAxisSize: MainAxisSize.min, children: [
                DropdownButtonFormField<String>(
                  value: selectedId, isExpanded: true,
                  decoration: const InputDecoration(labelText: 'المسلسل الأساسي'),
                  items: valid.map((m) => DropdownMenuItem<String>(value: m['id'].toString(), child: Text((m['title'] ?? 'بدون عنوان').toString(), overflow: TextOverflow.ellipsis))).toList(),
                  onChanged: (v) { if (v != null) setDialogState(() => selectedId = v); },
                ),
                TextField(controller: seasonController, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'رقم الموسم')),
                const Text('ستضاف الحلقات والسيرفرات دون حذف الموجود.'),
              ]),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
                FilledButton(onPressed: () {
                  final n = int.tryParse(seasonController.text.trim());
                  if (n == null || n < 1 || n > 100) return;
                  Navigator.pop(ctx, {'series_id': selectedId, 'season_number': n});
                }, child: const Text('اعتماد الدمج')),
              ],
            )));
          } finally { seasonController.dispose(); }
          if (choice == null) continue;
          seriesId = choice['series_id'].toString();
          seasonNumber = (choice['season_number'] as num).toInt();
        }
      }
      await ShamTVBackgroundImportService.resolveDuplicate(jobId: jobId, duplicateIndex: i, action: action, existingSeriesId: seriesId, seasonNumber: seasonNumber);
      job = await ShamTVBackgroundImportService.job(jobId);
      if (job == null) break;
    }
    await _refresh();
  }

  Future<void> _repairPrevious(Map<String,dynamic> job) async {
    final agreed=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
      title:const Text('استكمال الحلقات الناقصة'),
      content:const Text('يتم فحص روابط المسلسلات في هذه العملية فقط، وإضافة الحلقات والسيرفرات الناقصة بدفعات صغيرة. لا تُنشأ مسلسلات مكررة ولا تُحذف السيرفرات الموجودة.'),
      actions:[
        TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('استكمال')),
      ],
    ));
    if(agreed!=true||!mounted)return;
    try {
      await ShamTVBackgroundImportService.repairPreviousImport(job);
      await _refresh();
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('بدأ استكمال العملية بالخلفية')));
    }catch(error){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(repairErrorDescription(error))));
    }
  }

  Future<void> _clearFinishedJobs() async {
    if (_finishedCount == 0) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppTheme.panel,
        title: const Text('تنظيف سجل العمليات'),
        content: Text(
          'سيتم حذف سجلات العمليات المكتملة أو الفاشلة أو الملغاة فقط ($_finishedCount). '
          'لن يتم حذف أي عملية جارية أو محتوى مستورد أو روابط باقات.',
          style: TextStyle(color: AppTheme.text),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('تنظيف السجل'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final removed = await ShamTVBackgroundImportService.clearFinishedJobs();
    await _refresh();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('تم حذف $removed من سجلات العمليات المنتهية')),
    );
  }

  String _status(String? value) {
    switch (value) {
      case 'queued': return 'بانتظار التنفيذ';
      case 'running': return 'قيد الاستيراد';
      case 'completed': return 'مكتمل';
      case 'failed': return 'فشل';
      case 'cancelled': return 'ملغي';
      default: return value ?? 'غير معروف';
    }
  }

  double _progress(Map<String, dynamic> job) {
    final total = (job['total'] as num?)?.toDouble() ?? 0;
    final done = (job['processed'] as num?)?.toDouble() ?? 0;
    return total <= 0 ? 0 : (done / total).clamp(0.0, 1.0).toDouble();
  }

  @override
  Widget build(BuildContext context) {
    final accent = AppTheme.primary;
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: AppTheme.background,
        appBar: AppBar(
          backgroundColor: AppTheme.background,
          title: Text('حالات الاستيراد', style: TextStyle(color: accent)),
          actions: [
            IconButton(
              tooltip: 'تنظيف السجل المنتهي',
              onPressed: _finishedCount == 0 ? null : _clearFinishedJobs,
              icon: Icon(Icons.delete_sweep_outlined,
                  color: _finishedCount == 0 ? AppTheme.secondaryText : accent),
            ),
            IconButton(
              tooltip: 'تحديث',
              onPressed: _refresh,
              icon: Icon(Icons.refresh, color: accent),
            ),
          ],
        ),
        body: _loading
            ? Center(child: CircularProgressIndicator(color: accent))
            : _jobs.isEmpty
                ? const Center(child: Text('لا توجد عمليات استيراد حتى الآن'))
                : ListView(
                    padding: const EdgeInsets.all(14),
                    children: [
                      Text('كل عملية استيراد تظهر هنا بشكل مستقل، ويتم تحديث تقدمها تلقائياً.',
                          style: TextStyle(color: AppTheme.secondaryText)),
                      const SizedBox(height: 10),
                      ..._jobs.map((job) {
                        final active = ['queued', 'running'].contains(job['status']);
                        final total = job['total'] ?? 0;
                        final processed = job['processed'] ?? 0;
                        final unresolvedCount = (job['pending_duplicates'] as List? ?? []).where((entry) => entry is Map && entry['resolved'] != true).length;
                        final currentStats=job['outcome_version']==2;
                        final repair=job['repair_only']==true;
                        final canRepair=!active && job['content_type']=='series' && job['scan_only']!=true &&
                          (job['items'] as List? ?? []).isNotEmpty &&
                          (!currentStats || (job['incomplete'] as num? ?? 0)>0);
                        final type = repair ? 'استكمال استيراد مسلسلات سابق' : job['scan_only'] == true
                            ? (job['content_type'] == 'series'
                                ? 'فحص قسم المسلسلات'
                                : 'فحص قسم الأفلام')
                            : (job['content_type'] == 'series'
                                ? 'استيراد مسلسلات'
                                : 'استيراد أفلام');
                        return Card(
                          color: AppTheme.panel,
                          margin: const EdgeInsets.only(bottom: 10),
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
                                      child: Text(type, style: TextStyle(
                                        color: AppTheme.text,
                                        fontWeight: FontWeight.bold,
                                      )),
                                    ),
                                    Text(_status(job['status']?.toString()),
                                        style: TextStyle(color: active ? accent : AppTheme.secondaryText)),
                                  ],
                                ),
                                const SizedBox(height: 9),
                                LinearProgressIndicator(value: _progress(job), color: accent),
                                const SizedBox(height: 8),
                                Text(job['message']?.toString() ?? '',
                                    style: TextStyle(color: AppTheme.text)),
                                const SizedBox(height: 4),
                                Text('المعالجة: $processed / $total',style:TextStyle(color:AppTheme.secondaryText,fontSize:12)),
                                if(currentStats) ...[
                                  Text(repair
                                    ? 'فُحص الموجود: ${job['updated']??0}  •  ناقص: ${job['incomplete']??0}  •  غير مطابق: ${job['skipped']??0}'
                                    : 'أضيف فعلياً: ${job['imported']??0}  •  موجود/استكمال: ${job['updated']??0}  •  مكرر: ${job['duplicates']??0}',
                                    style:TextStyle(color:AppTheme.secondaryText,fontSize:12)),
                                  Text('ناقص من المحفوظ: ${job['incomplete']??0} (منها ${job['added_incomplete']??0} مضاف جديد)  •  فشل قبل الحفظ: ${job['failed']??0}',
                                    style:TextStyle(color:AppTheme.secondaryText,fontSize:12)),
                                  if(job['content_type']=='series')
                                    Text('حلقات تعذر حفظها أو فحصها: ${job['episode_failures']??0}  •  بلا سيرفر: ${job['episodes_without_servers']??0}',
                                      style:TextStyle(color:AppTheme.secondaryText,fontSize:12)),
                                ] else ...[
                                  Text('أضيف حسب السجل القديم: ${job['imported']??0}  •  مكرر: ${job['duplicates']??0}  •  فشل حسب السجل: ${job['failed']??0}',
                                    style:TextStyle(color:AppTheme.secondaryText,fontSize:12)),
                                  if(job['scan_only']!=true)
                                    Text('السجل القديم قد يحسب عناصر محفوظة جزئياً كفشل؛ استكمل العملية بدل إعادة استيرادها.',
                                      style:TextStyle(color:AppTheme.secondaryText,fontSize:12)),
                                ],
                                if(canRepair)
                                  Align(alignment:Alignment.centerLeft,child:TextButton.icon(
                                    onPressed:()=>_repairPrevious(job),icon:const Icon(Icons.build_circle_outlined),
                                    label:const Text('استكمال الحلقات الناقصة لهذا الاستيراد'))),
                                if ((job['error'] ?? job['last_error'] ?? '').toString().isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: Text((job['error'] ?? job['last_error']).toString(),
                                        style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
                                  ),
                                if (!active && unresolvedCount > 0)
                                  Align(
                                    alignment: Alignment.centerLeft,
                                    child: TextButton.icon(
                                      onPressed: () => _reviewDuplicates(job),
                                      icon: const Icon(Icons.content_copy_outlined),
                                      label: Text('عرض المكررات واتخاذ القرار ($unresolvedCount)'),
                                    ),
                                  ),
                                if (active)
                                  Align(
                                    alignment: Alignment.centerLeft,
                                    child: TextButton.icon(
                                      onPressed: () async {
                                        await ShamTVBackgroundImportService.cancelJob(job['id'].toString());
                                        await _refresh();
                                      },
                                      icon: const Icon(Icons.stop_circle_outlined),
                                      label: const Text('إلغاء هذه العملية'),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        );
                      }),
                    ],
                  ),
      ),
    );
  }
}
