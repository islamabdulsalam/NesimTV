import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/live_name_format.dart';

void main() {
  test('uppercases English names and leaves Arabic, numbers and punctuation intact', () {
    expect(uppercaseEnglishName('bein sports 1 - سوريا'), 'BEIN SPORTS 1 - سوريا');
    expect(uppercaseEnglishName('القنوات ٢'), 'القنوات ٢');
  });
  test('preserves cursor during typing and leaves IME composition alone', () {
    const formatter = UppercaseEnglishNameFormatter();
    const typed = TextEditingValue(text: 'mbc 2', selection: TextSelection.collapsed(offset: 2));
    final formatted = formatter.formatEditUpdate(TextEditingValue.empty, typed);
    expect(formatted.text, 'MBC 2');
    expect(formatted.selection, typed.selection);
    const composing = TextEditingValue(text: 'a', composing: TextRange(start: 0, end: 1));
    expect(formatter.formatEditUpdate(TextEditingValue.empty, composing), composing);
  });
}
