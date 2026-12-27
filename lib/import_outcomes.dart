import 'series_repair_report.dart';

/// An item's catalogue row and its later work are separate facts.
/// A saved title is never reported as a failed insert.
enum ImportItemDisposition { created, updated, duplicate, skipped, failed }

int importCount(Map<String, dynamic> row, String key) => (row[key] as num?)?.toInt() ?? 0;

class EpisodeImportSummary {
  final Map<int, String> _failures = {};
  final Set<int> _withoutServers = {};
  final Set<int> _saved = {};
  int servers = 0;
  String? sourceIssue;

  int get episodes => _saved.length;
  int get failed => _failures.length;
  int get withoutServers => _withoutServers.length;
  bool get incomplete => sourceIssue != null || _failures.isNotEmpty || _withoutServers.isNotEmpty;
  String? get lastIssue => _failures.isEmpty ? sourceIssue : _failures.values.last;

  void fail(int number, Object error, {bool noServers = false}) {
    if (_saved.contains(number)) return;
    _failures[number] = repairErrorDescription(error);
    if (noServers) _withoutServers.add(number);
  }

  void success(int number, {int serverCount = 0, bool existing = false}) {
    _failures.remove(number);
    _withoutServers.remove(number);
    if (!existing && _saved.add(number)) servers += serverCount;
  }

  Future<RepairEpisodeOutcome?> runEpisode(
    int number,int serverCount,Future<RepairEpisodeOutcome> Function() save,
    {bool noServers=false,void Function(Object)? onFailure}
  ) async {
    try {
      final outcome=await save();
      success(number,serverCount:serverCount,existing:outcome==RepairEpisodeOutcome.existing);
      return outcome;
    } catch(error) {
      fail(number,error,noServers:noServers);
      onFailure?.call(error);
      return null;
    }
  }

  Map<String, int> toStats() => {
    'episodes': episodes, 'servers': servers,
    'failed': failed, 'without_servers': withoutServers,
    'incomplete': incomplete ? 1 : 0,
  };
}

/// Only call when the item is checkpointed; a retry of the same index must
/// never count a second insertion. Incomplete is a subset of added/updated.
void recordImportOutcome(
  Map<String, dynamic> job, ImportItemDisposition disposition, {
  required int index, String? title, String? contentId,
  String? issue, EpisodeImportSummary? episodes,
}) {
  final key = switch(disposition) {
    ImportItemDisposition.created => 'imported',
    ImportItemDisposition.updated => 'updated',
    ImportItemDisposition.duplicate => 'duplicates',
    ImportItemDisposition.skipped => 'skipped',
    ImportItemDisposition.failed => 'failed',
  };
  job[key] = importCount(job, key)+1;
  final saved = disposition == ImportItemDisposition.created || disposition == ImportItemDisposition.updated;
  final incomplete = saved && (issue != null || episodes?.incomplete == true);
  if (incomplete) {
    job['incomplete'] = importCount(job,'incomplete')+1;
    if (disposition == ImportItemDisposition.created) {
      job['added_incomplete'] = importCount(job,'added_incomplete')+1;
    }
    final items = (job['incomplete_items'] as List? ?? []).whereType<Map>()
        .map((row)=>Map<String,dynamic>.from(row)).toList();
    items.add({'index': index, 'title': title, 'content_id': contentId,
      'reason': issue ?? episodes?.lastIssue ?? 'حلقات أو سيرفرات ناقصة'});
    job['incomplete_items'] = items;
  }
  if (episodes != null) {
    job['episode_failures'] = importCount(job, 'episode_failures') + episodes.failed;
    job['episodes_without_servers'] = importCount(job, 'episodes_without_servers') + episodes.withoutServers;
  }
  if (issue != null || episodes?.lastIssue != null) {
    job['last_error'] = issue ?? episodes?.lastIssue;
  }
  job['processed'] = importCount(job, 'processed')+1;
  job.remove('in_flight');
}
