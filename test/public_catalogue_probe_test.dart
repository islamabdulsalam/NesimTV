import 'package:flutter_test/flutter_test.dart';
import '../lib/content_page_import_service.dart';
import '../lib/content_category_import_service.dart';
import 'package:http/http.dart' as http;
void main(){
 test('public catalogue and first two episode pages',()async{
   final uri=Uri.parse('https://shooflive.vip/series/مسلسل-وادي-الذئاب/');
   final rows=await ContentPageImportService.shoofEpisodes(uri);
   print('SHOOF count=${rows.length}');
   expect(rows.length,greaterThan(1));
   for(final row in rows.take(2)){
     final page=Uri.parse(row['source_page_url']);
     final providers=await ContentPageImportService.shoofServers(page);
     print('SHOOF episode=${row["episode_number"]} players=${providers.length} paths=${providers.map((p)=>Uri.parse(p["url"]).pathSegments.first).toSet()}');
     if(providers.length<2){
       final res=await http.get(page.resolve('servers/'));
       print('SHOOF public frames ${RegExp(r"<iframe[^>]*>").allMatches(res.body).map((m)=>m[0]!.replaceAll(RegExp(r"[?].*"),"")).take(3)}');
     }
   }
   final scan=await ContentCategoryImportService.scan(uri.toString());
   print('SHOOF parent=${scan.single["title"]} edition=${scan.single["edition"]} year=${scan.single["release_year"]}');
 },timeout:const Timeout(Duration(minutes:3)));
}