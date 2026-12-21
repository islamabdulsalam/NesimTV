import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/live_server_editor.dart';

void main() {
  testWidgets('server details are collapsed and edits survive reopening', (tester) async {
    final draft=newLiveServerDraft(1);
    draft['user_agent']='original agent';
    final drafts=[draft];
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:SingleChildScrollView(
      child:LiveServerDraftsEditor(drafts:drafts),
    ))));
    expect(find.text('User-Agent'),findsNothing);
    expect(find.text('اسم السيرفر (اختياري)'),findsOneWidget);
    expect(find.text('رابط السيرفر'),findsOneWidget);
    expect(find.text('رابط الصوت المنفصل (اختياري)'),findsOneWidget);
    expect(find.text('رقم ترتيب السيرفر'),findsOneWidget);
    final advanced=find.text('معلومات السيرفر المتقدمة');
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final agent=find.widgetWithText(TextFormField,'User-Agent');
    await tester.ensureVisible(agent);
    await tester.enterText(agent,'edited agent');
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    expect(draft['user_agent'],'edited agent');
    expect(find.text('User-Agent'),findsNothing);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final reopenedAgent=find.widgetWithText(TextFormField,'User-Agent');
    expect(reopenedAgent,findsOneWidget);
    final editable=find.descendant(of:reopenedAgent,matching:find.byType(EditableText));
    expect(tester.widget<EditableText>(editable).controller.text,'edited agent');
  });
}
