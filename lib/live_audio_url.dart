String? liveAudioUrlError(Object? raw) {
  final value = raw?.toString().trim() ?? '';
  if (value.isEmpty) return null;
  final uri = Uri.tryParse(value);
  if (value.length > 8192 || RegExp(r'\s').hasMatch(value) || uri == null || !['http','https'].contains(uri.scheme.toLowerCase()) || uri.host.isEmpty || uri.userInfo.isNotEmpty) return 'رابط الصوت غير صالح';
  return null;
}
String? optionalLiveAudioUrl(Object? raw) {
  final value = raw?.toString().trim() ?? '';
  if (liveAudioUrlError(value) != null) throw const FormatException('رابط الصوت غير صالح');
  return value.isEmpty ? null : value;
}
