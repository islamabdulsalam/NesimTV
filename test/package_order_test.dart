import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/catalogue_order.dart';

List<OrderRow> packages() => [
  {'id':'a','name':'Package A','sort_order':4},
  {'id':'b','name':'Package B','sort_order':7},
  {'id':'c','name':'Package C','sort_order':11},
];

void main() {

  test('real REST package read and save requests use ascending order', () async {
    var stored = packages();
    var reads = 0;
    var saves = 0;
    final client = SupabaseClient('https://example.org','test-key',httpClient: MockClient((request) async {
      final responseHeaders = {'content-type':'application/json'};
      if (request.url.path.endsWith('/rpc/sham_package_order')) {
        saves++;
        final body = jsonDecode(request.body) as Map<String,dynamic>;
        expect(body['kind'],'channel');
        final ids = (body['ids'] as List).cast<String>();
        stored = [for(var i=0;i<ids.length;i++)
          {...stored.singleWhere((row)=>row['id']==ids[i]),'sort_order':i+1}];
        return http.Response('true',200,headers:responseHeaders,request:request);
      }
      if (request.url.path.endsWith('/content_packages')) {
        reads++;
        final order = request.url.queryParameters['order']!.split(',');
        expect(order.map((entry)=>entry.split('.').take(2).join('.')).toList(),
          ['sort_order.asc','created_at.asc','id.asc']);
        final offset = int.parse(request.url.queryParameters['offset'] ?? '0');
        return http.Response(jsonEncode(offset == 0 ? stored : <OrderRow>[]),200,headers:responseHeaders,request:request);
      }
      throw StateError('Unexpected request: ${request.url.path}');
    }));
    addTearDown(client.dispose);
    final rows = await loadOrderedPackages('channel',client:client);
    moveToPosition(rows,2,0);
    await savePackageOrder('channel',rows,client:client);
    expect(stored.map((row)=>row['id']),['c','a','b']);
    expect(stored.map((row)=>row['sort_order']),[1,2,3]);
    expect(saves,1);
    expect(reads,4);
  });

  test('saved order must contain every package in consecutive ascending positions', () {
    final expected = packages();
    moveToPosition(expected,2,0);
    expect(expected.map((r)=>r['id']),['c','a','b']);
    expect(matchesPackageOrder(expected, expected),isTrue);
    expect(matchesPackageOrder(expected, [...expected.reversed]),isFalse);
    expect(matchesPackageOrder(expected, expected.take(2).toList()),isFalse);
    final wrong = expected.map((r)=>Map<String,dynamic>.from(r)).toList();
    wrong[1]['sort_order']=8;
    expect(matchesPackageOrder(expected,wrong),isFalse);
  });

  for (final kind in ['movie','series','channel']) {
    testWidgets('$kind packages support numeric location and drag order', (tester) async {
      final original = packages();
      List<OrderRow>? persisted;
      bool? result;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(
        builder:(context)=>TextButton(child:const Text('Open'),onPressed:() async {
          result=await editOrder(context,'ترتيب الباقات',original,kind:kind,
            persist:(rows) async { persisted=rows.map((r)=>Map<String,dynamic>.from(r)).toList(); });
        }),
      ))));
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.byType(ReorderableDragStartListener),findsNWidgets(3));
      await tester.tap(find.widgetWithText(OutlinedButton,'3'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField),'١');
      await tester.tap(find.text('نقل'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('Package C')).dy,
        lessThan(tester.getTopLeft(find.text('Package A')).dy));
      final list=tester.widget<ReorderableListView>(find.byType(ReorderableListView));
      // The drag callback uses Flutter's destination index after the last item.
      list.onReorder?.call(0,3);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('Package C')).dy,
        greaterThan(tester.getTopLeft(find.text('Package B')).dy));
      await tester.tap(find.text('حفظ الترتيب'));
      await tester.pumpAndSettle();
      expect(result,isTrue);
      expect(persisted!.map((r)=>r['id']),['a','b','c']);
      expect(persisted!.map((r)=>r['sort_order']),[1,2,3]);
      expect(original.map((r)=>r['sort_order']),[4,7,11]);
    });
  }

  testWidgets('cancel does not persist or mutate package ordering', (tester) async {
    final original=packages();
    bool persisted=false;
    bool? result;
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:Builder(
      builder:(context)=>TextButton(child:const Text('Open'),onPressed:() async {
        result=await editOrder(context,'ترتيب الباقات',original,kind:'series',
          persist:(_)async { persisted=true; });
      }),
    ))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    tester.widget<ReorderableListView>(find.byType(ReorderableListView)).onReorder?.call(0,3);
    await tester.pumpAndSettle();
    await tester.tap(find.text('إلغاء'));
    await tester.pumpAndSettle();
    expect(result,isFalse);
    expect(persisted,isFalse);
    expect(original.map((r)=>r['id']),['a','b','c']);
  });
}
