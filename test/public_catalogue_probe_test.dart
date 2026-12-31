import 'package:flutter_test/flutter_test.dart';
import '../lib/content_page_import_service.dart';
import '../lib/content_category_import_service.dart';

void main(){
 test('public catalogue and first two episode pages',()async{
   final uri=Uri.parse('https://shooflive.vip/series/مسلسل-وادي-الذئاب/');
   final rows=await ContentPageImportService.shoofEpisodes(uri);
   print('SHOOF count=${rows.length}');
   expect(rows.length,greaterThan(1));
   final single=await ContentCategoryImportService.scan(Uri.parse(rows[1]['source_page_url']).resolve('servers/').toString());
   print('SHOOF episode parent=${single.single["page_url"]==uri.toString()}');
   final seen=<String>{};
   var ok=0;
   for(final row in rows){
     final page=Uri.parse(row['source_page_url']);
     final providers=await ContentPageImportService.shoofServers(page);
     final urls=providers.map((p)=>p['url'].toString()).toSet();
     final indexes=urls.map((url)=>Uri.parse(url).queryParameters['serv']).toSet();
     if(urls.length!=6 || indexes.length!=6 || urls.intersection(seen).isNotEmpty) {
       print('SHOOF differences episode=${row["episode_number"]} count=${urls.length} overlap=${urls.intersection(seen).length}');
     }
     expect(urls,isNotEmpty);
     expect(indexes.length,urls.length);
     expect(urls.intersection(seen),isEmpty);
     if(urls.length==6 && indexes.length==6 && !indexes.contains(null) && urls.intersection(seen).isEmpty) ok++;
     seen.addAll(urls);
     await Future<void>.delayed(const Duration(milliseconds:1150));
   }
   print('SHOOF checked=${rows.length} unique=${seen.length} sixDistinct=$ok');
   final scan=await ContentCategoryImportService.scan(uri.toString());
   print('SHOOF parent=${scan.single["title"]} edition=${scan.single["edition"]} year=${scan.single["release_year"]}');
 },timeout:const Timeout(Duration(minutes:6)));
 test('movie catalogue',()async{
   final movie=await ContentCategoryImportService.scan('https://shooflive.vip/movies/fylm-vrushakarma-2026-mtrjm/');
   print('SHOOF movie=${movie.single["media_type"]} sources=${movie.single["stream_sources"].length}');
 });
}