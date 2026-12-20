import 'package:flutter/services.dart';

/// Uppercase English letters only; preserve Arabic, punctuation and selection.
String uppercaseEnglishName(String value) =>
    value.replaceAllMapped(RegExp(r'[a-z]'), (match) => match[0]!.toUpperCase());

class UppercaseEnglishNameFormatter extends TextInputFormatter {
  const UppercaseEnglishNameFormatter();

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    // Do not interrupt an active IME composition.
    if (!newValue.composing.isCollapsed) return newValue;
    return newValue.copyWith(text: uppercaseEnglishName(newValue.text));
  }
}
