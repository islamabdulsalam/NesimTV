import 'package:flutter_test/flutter_test.dart';
import 'package:sham_tv/import_outcomes.dart';
import 'package:sham_tv/series_repair_report.dart';
import 'package:sham_tv/content_page_import_service.dart';

void main() {
  test('saved parent with failed episode is added and incomplete, not failed', () {
    final job = <String,dynamic>{};
    final result = EpisodeImportSummary();
    result.success(1, serverCount: 2);
    result.fail(2, const SeriesRepairIssue('رفض حفظ الحلقة'));
    result.success(3, serverCount: 1);
    recordImportOutcome(job, ImportItemDisposition.created, index:0, contentId:'s1', episodes:result);
    expect(job['imported'],1);
    expect(importCount(job,'failed'),0);
    expect(job['incomplete'],1);
    expect(job['added_incomplete'],1);
    expect(job['episode_failures'],1);
    expect(result.episodes,2);
    expect(result.servers,3);
    recordImportOutcome(job, ImportItemDisposition.failed,index:1,issue:'تعذر الحفظ');
    recordImportOutcome(job, ImportItemDisposition.updated,index:2);
    recordImportOutcome(job, ImportItemDisposition.duplicate,index:3);
    expect(job['processed'],4);
    expect(job['failed'],1);
    expect(job['updated'],1);
    expect(job['duplicates'],1);
  });
  test('an exception on episode two does not stop saving episode three', () async {
    final result=EpisodeImportSummary();
    final attempted=<int>[];
    for(final number in [1,2,3]){
      await result.runEpisode(number,1,() async {
        attempted.add(number);
        if(number==2)throw const SeriesRepairIssue('تعذر حفظ الحلقة');
        return RepairEpisodeOutcome.added;
      });
    }
    expect(attempted,[1,2,3]);
    expect(result.episodes,2);
    expect(result.failed,1);
    expect(result.incomplete,true);
  });

  test('a failed listing page keeps earlier discovered episode links', () async {
    final failures=<int>[];
    final links=await ContentPageImportService.collectEpisodeLinks(
      Uri.parse('https://akwam.ss/series/123/demo'),
      (uri) async {
        if(uri.queryParameters['page']=='2')throw Exception('HTTP 404');
        return '<a href="/episode/11/الحلقة-1">الحلقة 1</a><a href="?page=2">2</a>';
      },
      onPageFailure:(page,error)=>failures.add(page),
    );
    expect(links.length,1);
    expect(failures,[2]);
  });

  test('recovered episode clears its failure without double-counting', () {
    final result = EpisodeImportSummary();
    result.fail(1,const SeriesRepairIssue('لا يوجد رابط'),noServers:true);
    result.success(1,serverCount:2);
    result.success(1,serverCount:2);
    expect(result.incomplete,false);
    expect(result.episodes,1);
    expect(result.servers,2);
    expect(result.withoutServers,0);
  });
}
