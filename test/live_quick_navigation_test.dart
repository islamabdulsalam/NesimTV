import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sham_tv/live_catalogue.dart';
import 'package:sham_tv/live_quick_navigation.dart';

void main() {
  test('neighbors follow playback package order and visibility without wrapping', () {
    final catalogue = LiveCatalogue(
      packages: [{'id':'a'}, {'id':'b'}],
      packageChannels: {
        'a':[{'id':'first'},{'id':'hidden'},{'id':'middle'},{'id':'draft','is_published':false},{'id':'last'}],
        'b':[{'id':'other'}],
      },
      favoriteIds: ['last', 'first'], hiddenPackages: {}, hiddenChannels: {'hidden'}, admin: false,
    );
    final middle = catalogue.neighborsFor('a','middle');
    expect(liveId(middle.previous!), 'first');
    expect(liveId(middle.next!), 'last');
    expect(catalogue.neighborsFor('a','first').previous, isNull);
    expect(catalogue.neighborsFor('a','last').next, isNull);
    expect(catalogue.neighborsFor('b','middle').hasNeighbor, isFalse);
    expect(liveId(catalogue.neighborsFor(liveFavoritesPackageId,'last').next!), 'first');
  });

  testWidgets('expands to only two arrows and disables unavailable / busy actions', (tester) async {
    var expanded = false;
    var busy = false;
    var previous = 0;
    var next = 0;
    late StateSetter update;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: StatefulBuilder(
      builder:(context,setState) {
        update = setState;
        return Center(child: LiveQuickNavigation(
          expanded:expanded, canPrevious:false, canNext:true, busy:busy,
          color:Colors.white, toggleLabel:'channels',
          previousLabel:'previous', nextLabel:'next',
          onToggle:()=>setState(()=>expanded=true),
          onPrevious:()=>previous++, onNext:()=>next++,
        ));
      },
    ))));
    expect(find.byTooltip('channels'), findsOneWidget);
    expect(find.byTooltip('previous'), findsNothing);
    await tester.tap(find.byTooltip('channels'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('channels'), findsNothing);
    expect(find.byTooltip('previous'), findsOneWidget);
    expect(find.byTooltip('next'), findsOneWidget);
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.keyboard_arrow_up_rounded)).onPressed, isNull);
    await tester.tap(find.byTooltip('next'));
    expect(next,1);
    expect(previous,0);
    update(()=>busy=true);
    await tester.pump();
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.keyboard_arrow_down_rounded)).onPressed, isNull);
    update(()=>expanded=false);
    await tester.pumpAndSettle();
    expect(find.byTooltip('channels'), findsOneWidget);
  });
}
