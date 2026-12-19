// Normalize only season markers. A year in the series title is never a season.
String normalizeSeasonWords(String title) {
  const units={'الحادي':1,'الاول':1,'الثاني':2,'الثالث':3,'الرابع':4,'الخامس':5,
    'السادس':6,'السابع':7,'الثامن':8,'التاسع':9,'العاشر':10};
  const tens={'العشرون':20,'الثلاثون':30,'الاربعون':40,'الخمسون':50,'الستون':60,
    'السبعون':70,'الثمانون':80,'التسعون':90};
  final cleaned=title.replaceAllMapped(RegExp('[٠-٩۰-۹]'),(m)=>(m[0]!.codeUnitAt(0)&15).toString())
    .replaceAll(RegExp('[أإآ]'),'ا').replaceAll(RegExp(r'[\u064b-\u065f]'),'');
  final pattern=RegExp(r'(الموسم|موسم|الجزء)\s*[-:#]?\s*(?:('+
    units.keys.join('|')+r')(?:\s+(عشر)|\s*و\s*('+tens.keys.join('|')+r'))?|('+
    tens.keys.join('|')+r'))(?=$|[\s.,/،#:()_-])');
  return cleaned.replaceAllMapped(pattern,(m){
    final n=(units[m[2]]??0)+(m[3]!=null?10:tens[m[4]??m[5]]??0);
    return '${m[1]} $n';
  });
}

int? titledSeason(String title){
  final m=RegExp(r'(?:الموسم|موسم|season|الجزء|part)\s*[-:#]?\s*(\d{1,3})(?!\d)',caseSensitive:false)
      .firstMatch(normalizeSeasonWords(title));
  final n=int.tryParse(m?.group(1)??'');
  return n!=null&&n>0?n:null;
}
