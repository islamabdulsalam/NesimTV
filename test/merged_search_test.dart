import 'package:flutter_test/flutter_test.dart';
import '../lib/supabase_service.dart';

void main() {
  for (final type in ['series', 'movie']) {
    test('one searchable card per merged $type, restored after unmerge', () async {
      final records = <Map<String,dynamic>>[
        for (int i=1; i<=6; i++) {'id': '$i', 'title': 'المداح الجزء $i'},
        {'id':'7','title':'مستقل'},
      ];
      final cards = await SupabaseService.groupForSearch(records, type, groupData: [
        {'id':'g','content_type':type,'primary_id':'1','title':'المداح',
         'members':[for (int i=1;i<=6;i++) {'id':'$i','order':i}]}
      ]);
      expect(cards.length, 2);
      final matches = cards.where((card) => SupabaseService.searchMembers(card)
        .any((member) => member['title'].toString().contains('الجزء 5')));
      expect(matches.single['title'], 'المداح');
      expect(matches.single['_similarGroupMembers'], hasLength(6));
      expect(await SupabaseService.groupForSearch(records,type,groupData: []), hasLength(7));
    });
  }
}
