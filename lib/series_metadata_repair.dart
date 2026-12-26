import 'admin_auth_service.dart';
import 'content_page_import_service.dart';

/// Only repairs descriptive fields. Never touches series identity, seasons,
/// episodes, playback servers, publication status or package membership.
class SeriesMetadataRepair {
  static const columns = 'id,title,source_page_url,tmdb_id,poster_url,backdrop_url,description,director,cast,category,release_year,rating';
  static const _textFields = ['poster_url','backdrop_url','description','director','cast','category'];
  static bool missing(dynamic v) => v == null || v.toString().trim().isEmpty;
  static bool incomplete(Map<String,dynamic> row) =>
      missing(row['poster_url']) || missing(row['description']);

  static Map<String,dynamic> additions(Map<String,dynamic> old, Map<String,dynamic> candidate) {
    final result = <String,dynamic>{};
    for (final key in _textFields) {
      if (!missing(old[key]) || missing(candidate[key])) continue;
      final value = candidate[key].toString().trim();
      if (key.endsWith('_url')) {
        final uri = Uri.tryParse(value);
        if (uri == null || !['http','https'].contains(uri.scheme) || uri.host.isEmpty) continue;
      }
      result[key] = value;
    }
    if (missing(old['release_year'])) {
      final value = int.tryParse(candidate['release_year']?.toString() ?? '');
      if (value != null && value >= 1880 && value <= DateTime.now().year + 5) result['release_year'] = value;
    }
    if (missing(old['rating'])) {
      final value = double.tryParse(candidate['rating']?.toString() ?? '');
      if (value != null && value.isFinite && value > 0 && value <= 10) result['rating'] = value;
    }
    return result;
  }

  /// Reuses an exact stored page/ID, not a guessed title match.
  /// Called before a new row is saved, so retries cost no DB writes.
  static Future<Map<String,dynamic>> discover(Map<String,dynamic> row, {int attempts = 3}) async {
    final merged = Map<String,dynamic>.from(row);
    if (!AuthService.isAdmin || !incomplete(merged)) return {};
    final page = row['source_page_url']?.toString().trim() ?? '';
    final uri = Uri.tryParse(page);
    final hasPage = uri != null && ['http','https'].contains(uri.scheme) &&
        uri.host.isNotEmpty && !ContentPageImportService.isRejectedContentPage(page);
    final tmdb = int.tryParse(row['tmdb_id']?.toString() ?? '');
    if (!hasPage && (tmdb == null || tmdb <= 0)) return {};
    // A successful source which permanently lacks an image is not hammered.
    bool pageDone = !hasPage, tmdbDone = tmdb == null || tmdb <= 0;
    for (var attempt = 0; attempt < attempts && incomplete(merged); attempt++) {
      if (!pageDone) {
        try {
          final data = await ContentPageImportService.inspect(page, metadataOnly: true);
          merged.addAll(additions(merged, data));
          // Empty extraction can be temporary; bound retries to 3.
          pageDone = !missing(data['poster_url']) && !missing(data['description']);
        } catch (_) {}
      }
      if (incomplete(merged) && !tmdbDone) {
        try {
          final response = await AuthService.client.functions.invoke('tmdb-movie',
              body: {'tmdb_url': tmdb.toString(), 'media_type':'tv'});
          final data = response.data;
          if (data is Map && data['success'] == true) {
            merged.addAll(additions(merged, Map<String,dynamic>.from(data)));
            tmdbDone = true;
          }
        } catch (_) {}
      }
      if (!incomplete(merged) || (pageDone && tmdbDone)) break;
      if (attempt + 1 < attempts) await Future<void>.delayed(Duration(seconds: 2 << attempt));
    }
    return additions(row, merged);
  }

  static Future<void> enrichNew(Map<String,dynamic> data) async {
    if (!incomplete(data)) return;
    data.addAll(await discover(data));
  }

  static Future<int> repairOne(Map<String,dynamic> row) async {
    if (!AuthService.isAdmin || !incomplete(row)) return 0;
    final patch = await discover(row, attempts: 1);
    return applyKnown(row, patch);
  }

  /// Reuse metadata already returned by another authorised source request.
  static Future<int> applyKnown(Map<String,dynamic> row, Map<String,dynamic> candidate) async {
    if (!AuthService.isAdmin || !incomplete(row)) return 0;
    final patch = additions(row, candidate);
    if (patch.isEmpty) return 0;
    // Compare the previous missing values, so a simultaneous admin edit
    // cannot be replaced by a bulk repair. One conditional UPDATE per row.
    var query = AuthService.client.from('series').update(patch).eq('id', row['id'].toString());
    for (final key in patch.keys) {
      final old = row[key];
      query = old == null ? query.isFilter(key, null) : query.eq(key, old);
    }
    final saved = await query.select('id');
    return saved.isEmpty ? 0 : patch.length;
  }

  /// Keyset pagination continues correctly even as missing rows are repaired.
  static Future<void> repairAll(void Function(String) progress, bool Function() cancelled) async {
    if (!AuthService.isAdmin) throw StateError('هذه العملية مخصصة للإدارة');
    String? cursor;
    var checked = 0, repaired = 0, untouched = 0, failed = 0;
    const batchSize = 10;
    while (!cancelled()) {
      var request = AuthService.client.from('series').select(columns)
          .or('poster_url.is.null,poster_url.eq.,description.is.null,description.eq.');
      if (cursor != null) request = request.gt('id', cursor);
      final rows = await request.order('id').limit(batchSize);
      if (rows.isEmpty) break;
      for (final row in rows) {
        if (cancelled()) break;
        cursor = row['id'].toString();
        progress('جارٍ استيراد معلومات: ${row['title']} • فُحص $checked • تحسّن $repaired');
        try {
          final changed = await repairOne(Map<String,dynamic>.from(row));
          if (changed > 0) { repaired++; } else { untouched++; }
        } catch (_) { failed++; }
        checked++;
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
      if (rows.length < batchSize || cancelled()) break;
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    progress('${cancelled() ? 'تم الإيقاف' : 'انتهى الاستيراد'} • فُحص $checked • تحسّن $repaired • لم توجد بيانات إضافية $untouched • تعذّر $failed');
  }
}
