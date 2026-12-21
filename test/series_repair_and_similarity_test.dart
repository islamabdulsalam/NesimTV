import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import '../lib/series_repair_report.dart';
import '../lib/similar_families.dart';

void main() {
  Map<String, dynamic> record(String id, String title) => {'id':id,'title':title};
  Map<String, dynamic> group(String id, List<String> ids, {bool manual=false}) => {
    'id': id, 'merge_mode': manual ? 'manual' : 'automatic',
    'members': [for (final member in ids) {'id':member}],
  };

  test('similar content search matches Arabic, English and individual seasons', () {
    final titles = ['الهيبة الموسم الثالث', 'The Simpsons Season 33'];
    expect(matchesSimilarSearch(titles, 'الهِيبه'), isTrue);
    expect(matchesSimilarSearch(titles, 'الموسم ٣'), isTrue);
    expect(matchesSimilarSearch(titles, 'SIMPSONS'), isTrue);
    expect(matchesSimilarSearch(titles, 'Season 34'), isFalse);
    expect(matchesSimilarSearch(titles, '   '), isTrue);
    final rows = [record('1', 'The Simpsons Season 1'),
      record('2', 'The Simpsons Season 33')];
    final filtered = similarFamilies(rows, []).where((family) =>
        matchesSimilarSearch(family.map((r) => r['title'].toString()), 'Season 33'));
    expect(filtered.single, hasLength(2));
  });

  test('all 23 saved Simpsons records share the same base title', () {
    const seasons = [
      '37', 'الاول', 'التاسع عشر', 'الثالث', 'الثالث عشر',
      'الثالث و الثلاثون', 'الثالث والعشرون', 'الثامن عشر',
      'الثاني', 'الثاني عشر', 'الثاني و الثلاثون', 'الثاني والعشرون',
      'الحادي عشر', 'الحادي والعشرون', 'الخامس عشر',
      'الخامس و الثلاثون', 'الخامس والعشرون', 'الرابع عشر',
      'الرابع و الثلاثون', 'الرابع والعشرون', 'السابع عشر',
      'السادس عشر', 'العشرون',
    ];
    final rows = [
      for (var i=0; i<seasons.length; i++) record('$i', 'The Simpsons الموسم ${seasons[i]}'),
    ];
    expect(rows.map((r) => similarTitleKey(r['title'].toString())).toSet(), {'thesimpsons'});
    final groups = [
      group('old1',['0','1','2','3']),
      group('old2',['4','5','6','7']),
      group('old3',['8','9','10','11']),
      group('old4',['12','13','14','15','16','17','18','19']),
    ];
    final suggestions = similarFamilies(rows, groups);
    expect(suggestions, hasLength(1));
    expect(suggestions.single, hasLength(23));
    expect(similarFamilies(rows, groups, automatic:true).single, hasLength(23));
    expect(similarFamilies(rows, [group('unified', rows.map((r)=>r['id'].toString()).toList())]), isEmpty);
  });

  test('manual and mixed title groups are not absorbed automatically', () {
    final rows = [record('a','Example Season 1'),record('b','Example Season 2'),
      record('c','Example الموسم الثالث'),record('d','Other Season 1')];
    final manual = [group('old',['a','b'],manual:true)];
    expect(similarFamilies(rows,manual).single, hasLength(3));
    expect(similarFamilies(rows,manual, automatic:true), isEmpty);
    final mixed = [group('mixed',['a','d'])];
    expect(similarFamilies(rows,mixed,automatic:true),isEmpty);
    expect(expandSimilarSelection({'a','c'},mixed),{'a','c','d'});
  });

  test('numeric years remain meaningful title text', () {
    expect(similarTitleKey('Example 2010 Season 1'),isNot(similarTitleKey('Example 2020 Season 2')));
    expect(similarBaseTitle('The Simpsons الموسم الثالث و الثلاثون'), 'The Simpsons');
    expect(similarTitleKey('The Simpsons S33'),similarTitleKey('The Simpsons الموسم ٣٣'));
  });

  test('pagination does not stop at a server cap shorter than requested', () async {
    final catalog = List<int>.generate(1234,(i)=>i);
    final result = await fetchAllSimilarPages<int>((start,end) async =>
        catalog.skip(start).take(97).toList());
    expect(result,catalog);
  });

  test('source progress counts completed sources and unique series separately', () {
    final report=SeriesRepairReport(['a','a','b']);
    expect(report.completedSources,0);
    expect(report.totalSeries,2);
    report.finishSource('a','a1','A season 1');
    expect(report.completedSeries,0);
    report.finishSource('a','a2','A season 2',error:Exception('HTTP 503'));
    expect(report.completedSources,2);
    expect(report.completedSeries,1);
    expect(report.failedSources,1);
    expect(report.failedEpisodes,0);
    expect(report.format('status'),contains('HTTP 503'));
  });

  test('episodes count only after confirmed persistence and failed episode does not block others', () async {
    final report=SeriesRepairReport(['a']);
    final saving=Completer<RepairEpisodeOutcome>();
    final pending=report.runEpisode('a|1|1','A episode 1',()=>saving.future);
    expect(report.added,0);
    saving.complete(RepairEpisodeOutcome.added);
    await pending;
    expect(report.added,1);
    await report.runEpisode('a|1|2','A episode 2',() async {
      throw const SeriesRepairIssue('لم يتم التأكد من حفظ جميع سيرفرات الحلقة');
    });
    await report.runEpisode('a|1|3','A episode 3',() async => RepairEpisodeOutcome.added);
    expect(report.added,2);
    expect(report.failedEpisodes,1);
    expect(report.format('status'),contains('A episode 2'));
    await report.runEpisode('a|1|2','A episode 2',() async => RepairEpisodeOutcome.repaired);
    expect(report.repaired,1);
    expect(report.failedEpisodes,0);
    await report.runEpisode('a|1|3','A episode 3',() async => RepairEpisodeOutcome.existing);
    expect(report.added,2);
    expect(report.existing,0);
  });

  test('failure report does not expose playback credentials', () {
    final report=SeriesRepairReport(['a']);
    report.failEpisode('a|1|1','episode 1',Exception('SocketException https://user:secret@example.test/'));
    expect(report.format('status'),isNot(contains('secret')));
    expect(report.format('status'),contains('الشبكة'));
  });
}
