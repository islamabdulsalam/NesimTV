import 'dart:async';

enum RepairEpisodeOutcome { added, repaired, existing }

/// Error messages may contain credentials or URLs. Only surface known reasons.
String repairErrorDescription(Object error) {
  if (error is SeriesRepairIssue) return error.message;
  final raw = error.toString();
  final http = RegExp(r'HTTP\s+([1-5]\d\d)').firstMatch(raw);
  if (http != null) return 'المصدر أعاد HTTP ${http[1]}';
  if (error is TimeoutException || raw.contains('TimeoutException')) {
    return 'انتهت مهلة الاتصال';
  }
  if (raw.contains('SocketException') || raw.contains('Failed host lookup') ||
      raw.contains('ClientException')) return 'تعذر الاتصال بالشبكة أو المصدر';
  if (raw.contains('42501') || raw.contains('row-level security')) {
    return 'لا توجد صلاحية كافية لحفظ البيانات';
  }
  if (raw.contains('23505')) return 'تعارض مع سجل موجود';
  if (raw.contains('23503')) return 'السجل المرتبط غير موجود';
  if (raw.contains('لم أجد روابط حلقات')) return 'لم تظهر روابط حلقات في المصدر';
  if (raw.contains('تعذر قراءة صفحات الحلقات')) return 'تعذر قراءة جميع صفحات الحلقات';
  if (raw.contains('رقم الحلقة غير واضح')) return 'رقم الحلقة غير واضح';
  if (raw.contains('التحويلات المسموح')) return 'تجاوز حد تحويلات المصدر';
  if (raw.contains('أكبر من الحد المسموح')) return 'حجم صفحة المصدر أكبر من الحد المسموح';
  if (raw.contains('PostgrestException')) return 'رفضت قاعدة البيانات العملية';
  return 'تعذر تنفيذ العملية (${error.runtimeType})';
}

class SeriesRepairIssue implements Exception {
  const SeriesRepairIssue(this.message);
  final String message;
}

/// A distinct series/season/episode is counted once, independent of source count.
class SeriesRepairReport {
  SeriesRepairReport(Iterable<String> seriesIds) {
    for (final id in seriesIds) {
      _remaining[id] = (_remaining[id] ?? 0) + 1;
      totalSources++;
    }
  }
  final _remaining = <String, int>{};
  final _outcomes = <String, RepairEpisodeOutcome>{};
  final _episodeFailures = <String, String>{};
  final _sourceFailures = <String, String>{};
  int totalSources = 0;
  int completedSources = 0;

  int get totalSeries => _remaining.length;
  int get completedSeries => _remaining.values.where((n) => n == 0).length;
  int get added => _outcomes.values.where((v) => v == RepairEpisodeOutcome.added).length;
  int get repaired => _outcomes.values.where((v) => v == RepairEpisodeOutcome.repaired).length;
  int get existing => _outcomes.values.where((v) => v == RepairEpisodeOutcome.existing).length;
  int get failedEpisodes => _episodeFailures.length;
  int get failedSources => _sourceFailures.length;

  void failEpisode(String key, String label, Object error) {
    if (!_outcomes.containsKey(key)) {
      _episodeFailures[key] = '$label: ${repairErrorDescription(error)}';
    }
  }

  Future<void> runEpisode(String key, String label,
      Future<RepairEpisodeOutcome> Function() save) async {
    try {
      final outcome = await save();
      // Do not increment a successful counter before persistence has completed.
      final old = _outcomes[key];
      if (old == null || old == RepairEpisodeOutcome.existing) {
        _outcomes[key] = outcome;
      }
      _episodeFailures.remove(key);
    } catch (error) {
      failEpisode(key, label, error);
    }
  }

  void finishSource(String seriesId, String sourceKey, String label, {Object? error}) {
    completedSources++;
    _remaining[seriesId] = (_remaining[seriesId] ?? 1) - 1;
    if (error != null) _sourceFailures[sourceKey] = '$label: ${repairErrorDescription(error)}';
  }

  String format(String headline) => [
    headline,
    'سجلات المسلسلات التي انتهى فحصها: $completedSeries من $totalSeries',
    'المصادر التي انتهى فحصها: $completedSources من $totalSources',
    'حلقات أضيفت وحُفظت سيرفراتها: $added',
    'حلقات استُكملت سيرفراتها: $repaired',
    'حلقات موجودة تُركت كما هي: $existing',
    'حلقات تعذر فحصها أو حفظها: $failedEpisodes',
    'مصادر تعذر فحصها بالكامل: $failedSources',
    if (_sourceFailures.isNotEmpty) ...['\nتفاصيل المصادر المتعذرة', ..._sourceFailures.values],
    if (_episodeFailures.isNotEmpty) ...['\nتفاصيل الحلقات المتعذرة', ..._episodeFailures.values],
  ].join('\n');
}
