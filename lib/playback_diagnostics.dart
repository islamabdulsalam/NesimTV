import 'dart:async';

/// The diagnostics contain only a fixed classification; never the request URL,
/// response body, cookies, tokens or server-provided raw error messages.
class PlaybackDiagnostics {
  static String classify(Object? error){
    final text=error?.toString().toLowerCase()??'';
    if(RegExp(r'(?:\bhttp(?: status| error)?\s*[:=(]?\s*|response code[:= ]+|statuscode[:= ]+)(401|403)\b').hasMatch(text))return 'رفض المصدر الوصول (401/403)';
    if(RegExp(r'(?:\bhttp(?: status| error)?\s*[:=(]?\s*|response code[:= ]+|statuscode[:= ]+)404\b').hasMatch(text))return 'الرابط غير موجود (404)';
    if(RegExp(r'(?:\bhttp(?: status| error)?\s*[:=(]?\s*|response code[:= ]+|statuscode[:= ]+)429\b').hasMatch(text))return 'طلبات كثيرة (429)';
    if(error is TimeoutException||RegExp(r'timeout|timed out|مهلة').hasMatch(text))return 'انتهت مهلة بدء الفيديو';
    if(RegExp(r'codec|decoder|unsupported|not supported|format|غير مدعوم|يتطلب mediakit|تهيئة غير مدعومة').hasMatch(text))return 'لم يتمكن المشغّل من تهيئة صيغة الفيديو';
    if(RegExp(r'socket|host lookup|network|connection|اتصال|شبكة').hasMatch(text))return 'تعذّر الاتصال بالسيرفر';
    if(RegExp(r'لم يظهر رابط|خيار المشاهدة غير متاح|خيار غير صالح|عنوان سيرفر غير صالح|لم يتم اختيار رابط|لم يوفر المصدر').hasMatch(text))return 'لم يعرض المصدر رابط تشغيل متاحاً';
    if(text.contains('تعذّر تحميل صفحة')||text.contains('تعذر تحميل صفحة'))return 'تعذّر فتح صفحة المشاهدة';
    return 'تعذّر بدء تشغيل الفيديو';
  }
  /// Only explicit non-secret playback metadata. Do not manufacture a header
  /// or copy private credentials from a website session.
  static Map<String,String> publicHeaders(Map row){
    final result=<String,String>{};
    void add(Object? name,Object? value){
      final key=name?.toString().trim().toLowerCase()??'';
      final text=value?.toString().trim()??'';
      const allowed={'user-agent':'User-Agent','referer':'Referer','accept':'Accept'};
      if(allowed.containsKey(key)&&text.isNotEmpty&&text.length<=2048&&!text.contains('\n')&&!text.contains('\r')){
        result[allowed[key]!]=text;
      }
    }
    final mapped=row['request_headers'];
    if(mapped is Map){for(final e in mapped.entries){add(e.key,e.value);}}
    add('User-Agent',row['user_agent']);
    add('Referer',row['referer']);
    return result;
  }
}
