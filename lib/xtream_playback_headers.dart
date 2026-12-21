import 'package:flutter/material.dart';
import 'live_request_parser.dart';

const xtreamPlaybackFields = <String, String>{
  'user_agent': 'User-Agent',
  'referer': 'Referer',
  'origin': 'Origin',
  'cookie': 'Cookie',
};

/// Only playback settings are retained. The pasted request URL is deliberately
/// ignored: each channel keeps its original Xtream URL.
Map<String, dynamic> xtreamPlaybackFieldsFromRequest(Map<String, dynamic> parsed) {
  return {
    for (final key in xtreamPlaybackFields.keys)
      key: parsed[key]?.toString().trim() ?? '',
    'request_headers': Map<String, dynamic>.from(
      parsed['request_headers'] as Map? ?? const {},
    ),
  };
}

Future<Map<String, dynamic>?> editXtreamPlaybackHeaders(
  BuildContext context, {
  Map<String, dynamic>? existing,
  String initialScheme = 'https',
}) async {
  final fields = {
    for (final key in xtreamPlaybackFields.keys)
      key: TextEditingController(text: existing?[key]?.toString() ?? ''),
  };
  final extra = TextEditingController(
    text: liveHeaderText(existing?['request_headers']),
  );
  String? error;
  try {
    return await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, refresh) => AlertDialog(
          title: const Text('إضافة معلومات الإكستريم'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('تُطبق على سيرفرات القنوات التابعة لهذا المصدر فقط. لا يتغير رابط أي قناة. استخدم ترويسات التشغيل المصرح بمشاركتها مع المشاهدين، وليس بيانات دخول الإدارة.'),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  icon: const Icon(Icons.paste),
                  label: const Text('لصق معلومات السيرفر'),
                  onPressed: () async {
                    final parsed = await pasteLiveHttpRequest(
                      ctx, initialScheme: initialScheme,
                    );
                    if (parsed == null || !ctx.mounted) return;
                    final values = xtreamPlaybackFieldsFromRequest(parsed);
                    for (final key in fields.keys) {
                      fields[key]!.text = values[key] as String;
                    }
                    extra.text = liveHeaderText(values['request_headers']);
                    refresh(() => error = null);
                  },
                ),
                for (final field in xtreamPlaybackFields.entries)
                  TextField(
                    controller: fields[field.key],
                    textDirection: TextDirection.ltr,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(labelText: field.value),
                  ),
                TextField(
                  controller: extra,
                  textDirection: TextDirection.ltr,
                  autocorrect: false,
                  enableSuggestions: false,
                  minLines: 2,
                  maxLines: 6,
                  decoration: const InputDecoration(
                    labelText: 'الترويسات الإضافية',
                    hintText: 'Header: Value',
                  ),
                ),
                if (error != null)
                  Text(error!, style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('إلغاء')),
            FilledButton(
              onPressed: () {
                try {
                  final raw = [
                    'GET https://example.invalid/ HTTP/1.1',
                    extra.text,
                    for (final field in xtreamPlaybackFields.entries)
                      '${field.value}: ${fields[field.key]!.text}',
                  ].join('\n');
                  final parsed = parseLiveHttpRequest(raw);
                  final result = xtreamPlaybackFieldsFromRequest(parsed);
                  if (result.toString().length > 16000) {
                    throw const FormatException('معلومات السيرفر طويلة جداً');
                  }
                  Navigator.pop(ctx, result);
                } on FormatException catch (e) {
                  refresh(() => error = e.message);
                }
              },
              child: const Text('حفظ المعلومات'),
            ),
          ],
        ),
      ),
    );
  } finally {
    for (final controller in fields.values) {
      controller.dispose();
    }
    extra.dispose();
  }
}
