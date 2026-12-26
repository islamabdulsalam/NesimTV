import 'season_numbers.dart';
import 'similar_families.dart';

typedef XtreamRow = Map<String, dynamic>;

List<XtreamRow> xtreamCategories(dynamic data) {
  if (data is! List) throw const FormatException('Invalid category list');
  final found = <String,XtreamRow>{};
  for (final raw in data.whereType<Map>()) {
    final row = Map<String,dynamic>.from(raw);
    final id = row['category_id']?.toString().trim() ?? '';
    final name = row['category_name']?.toString().trim() ?? '';
    if (id.isNotEmpty && name.isNotEmpty) found.putIfAbsent(id,()=>row);
  }
  return found.values.toList();
}

/// Do not infer a different host, port or route from a supplied source URL.
String? xtreamDirectUrl(XtreamRow item) {
  for (final raw in [item['direct_source'],item['stream_url'], item['url']]) {
    final value = raw?.toString().trim() ?? '';
    final parsed = Uri.tryParse(value);
    if (parsed != null && (parsed.scheme=='http'||parsed.scheme=='https') &&
        parsed.host.isNotEmpty && parsed.userInfo.isEmpty &&
        value.length<=8192 && !value.contains(RegExp(r'\s'))) return value;
  }
  return null;
}

String xtreamExtension(String kind,XtreamRow item,dynamic outputFormats) {
  final direct=xtreamDirectUrl(item);
  final suffix=direct==null?null:RegExp(r'\.([a-zA-Z0-9]{2,5})$').firstMatch(Uri.parse(direct).path)?.group(1)?.toLowerCase();
  const media={'m3u8','ts','mp4','mkv','avi','mov','webm','mpg','mpeg','flv','m4v','mp3','aac'};
  if(suffix!=null&&media.contains(suffix))return suffix;
  final extension=item['container_extension']?.toString().trim().toLowerCase()??'';
  if(media.contains(extension))return extension;
  if(kind=='channel'){
    final allowed=outputFormats is List?outputFormats.map((v)=>v.toString().toLowerCase()).toSet():<String>{};
    if(allowed.contains('ts')||allowed.contains('mpegts'))return 'ts';
    if(allowed.contains('m3u8')||allowed.contains('hls'))return 'm3u8';
    return 'ts';
  }
  return 'mp4';
}

int? xtreamYear(XtreamRow item) {
  final direct = int.tryParse((item['year']??item['release_year']??'').toString());
  if(direct!=null&&direct>=1880&&direct<=2100)return direct;
  final date=RegExp(r'^(19\d{2}|20\d{2})').firstMatch((item['releaseDate']??item['release_date']??'').toString());
  if(date!=null)return int.tryParse(date[1]!);
  return int.tryParse(RegExp(r'\((19\d{2}|20\d{2})\)\s*$').firstMatch((item['name']??item['title']??'').toString())?.group(1)??'');
}

/// Clean the displayed channel name without stripping its real channel number,
/// region/language identifier or brand suffix. Keep the raw Xtream title for
/// server quality and playback URL handling.
String xtreamChannelDisplayName(String raw) {
  var value=raw.replaceAllMapped(RegExp(r'[ᴴᴰᶠᵁˢ]+'),(m)=>
      ' '+m[0]!.replaceAll('ᴴ','H').replaceAll('ᴰ','D')
        .replaceAll('ᶠ','F').replaceAll('ᵁ','U').replaceAll('ˢ','S')+' ')
    .replaceAllMapped(RegExp(r'[\uFF01-\uFF5E]'),(m)=>String.fromCharCode(m[0]!.codeUnitAt(0)-0xFEE0))
    .replaceAllMapped(RegExp('[٠-٩۰-۹]'),(m)=>(m[0]!.codeUnitAt(0)&15).toString())
    .toUpperCase()
    .replaceAll(RegExp(r'[\u064b-\u065f\u0670ـ\u200b-\u200f\uFEFF]'),'');
  value=value.replaceFirstMapped(RegExp(r'^\s*\|([\p{L}\p{N}]+)\|\s*\1(\s+|$)',unicode:true),(m)=>m[1]!+m[2]!)
    .replaceAll(RegExp(r'[^\p{L}\p{N}+&]+',unicode:true),' ').trim()
    .replaceAll(RegExp(r'\bFULL\s+HD\b'),'FHD')
    .replaceAll(RegExp(r'\bULTRA\s+HD\b'),'UHD')
    .replaceAllMapped(RegExp(r'\b(2|4|8)\s+K\b'),(m)=>m[1]!+'K');
  final quality=RegExp(r'^(SD|HD|FHD|UHD|FULLHD|ULTRAHD|2K|4K|8K|360P?|420P?|480P?|576P?|720P?|1080P?|1440P?|2160P?|4320P?|H264|H265|HEVC|AVC|X264|X265|HDR|HDR10)$');
  value = value.split(RegExp(r' +'))
    .map((t)=>t.replaceAllMapped(RegExp(r'^(FULLHD|ULTRAHD|FHD|UHD|HD|SD)([0-9]{1,4}P?)$'),(m)=>m[2]!)
      .replaceAllMapped(RegExp(r'([0-9])(FULLHD|ULTRAHD|FHD|UHD|HD|SD)$'),(m)=>m[1]!))
    .where((t)=>t.isNotEmpty&&!quality.hasMatch(t)).join(' ');
  for (var i=0;i<5;i++) {
    final cleaned = value.replaceFirst(RegExp(r'\s+(?:(?:NOT\s+)?(?:24\s+7|7\s+24|24H|24HR)|Q|VIP|LQ)$'), '').trim();
    if (cleaned == value || cleaned.isEmpty) break;
    value = cleaned;
  }
  if (value == 'ALMANA' || value == 'ALMANAR' || value == 'AL MANA') value = 'AL MANAR';
  return value;
}

String xtreamChannelKey(String raw) {
  final key=xtreamChannelDisplayName(raw).toLowerCase()
    .replaceAll(RegExp('[أإآ]'),'ا').replaceAll('ى','ي').replaceAll('ة','ه')
    .replaceAll(RegExp(r'[^\p{L}\p{N}+&]+',unicode:true),'');
  return key.replaceAllMapped(RegExp(r'^bein([0-9]+)$'),(m)=>'beinsports'+m[1]!)
    .replaceAllMapped(RegExp(r'^(beinsports?|بينسبورتس?|بيانسبورتس?)([0-9]*)$'),(m)=>'beinsports'+m[2]!);
}

String xtreamTitleKey(String kind,String raw) {
  if(kind=='channel')return xtreamChannelKey(raw);
  var value=raw.trim();
  if(kind=='series')return similarTitleKey(value);
  if(kind=='movie')value=value.replaceFirst(RegExp(r'\s*\((?:19|20)\d{2}\)\s*$'),'');
  return value.toLowerCase().replaceAll(RegExp(r'[\u064b-\u065f\u0670ـ]'),'')
    .replaceAll(RegExp('[أإآ]'),'ا').replaceAll('ى','ي').replaceAll('ة','ه')
    .replaceAllMapped(RegExp('[٠-٩۰-۹]'),(m)=>(m[0]!.codeUnitAt(0)&15).toString())
    .replaceAll(RegExp(r'[\s._\-:،!؟|()\[\]]+'),'');
}

class XtreamMatch {
  const XtreamMatch(this.records,{this.ambiguous=false});
  final List<XtreamRow> records;
  final bool ambiguous;
  String? get primaryId=>records.isEmpty?null:records.first['id'].toString();
}

class XtreamCatalog {
  XtreamCatalog(this.kind, List<XtreamRow> rows, this.owned, this.seasons,{this.groups=const []}) {
    for(final row in rows) add(row);
  }
  final String kind;
  final Set<String> owned;
  final List<XtreamRow> seasons;
  final List<XtreamRow> groups;
  final _index=<String,List<XtreamRow>>{};
  void add(XtreamRow row) {
    final title=(row[kind=='channel'?'name':'title']??'').toString();
    final key=xtreamTitleKey(kind,title);
    if(key.isEmpty)return;
    final list=_index.putIfAbsent(key,()=>[]);
    if(!list.any((old)=>old['id']==row['id']))list.add(row);
  }
  XtreamMatch match(XtreamRow item) {
    final key=xtreamTitleKey(kind,(item['name']??item['title']??'').toString());
    final year=xtreamYear(item);
    var candidates=List<XtreamRow>.from(_index[key]??[]);
    if(kind=='movie' && year!=null) {
      final exact=candidates.where((r)=>xtreamYear(r)==year).toList();
      candidates=exact.isNotEmpty?exact:candidates.where((r)=>xtreamYear(r)==null).toList();
    }
    final independent=candidates.where((r)=>!owned.contains(r['id'].toString())).toList();
    if(independent.isNotEmpty)candidates=independent;
    if(candidates.length<2)return XtreamMatch(candidates);
    if(kind!='series')return const XtreamMatch([],ambiguous:true);
    final ids=candidates.map((r)=>r['id'].toString()).toSet();
    for(final group in groups){
      final memberIds=similarGroupMemberIds(group);
      if(!memberIds.containsAll(ids))continue;
      final primary=group['primary_id']?.toString();
      candidates.sort((a,b)=>a['id'].toString()==primary?-1:b['id'].toString()==primary?1:0);
      return XtreamMatch(candidates);
    }
    // Multi-season records sharing this title can be one family only when
    // each explicitly represents a distinct season; otherwise ask for review.
    final numbers=candidates.map((r)=>titledSeason(r['title']?.toString()??'')).toList();
    if(numbers.any((n)=>n==null)||numbers.toSet().length!=numbers.length){
      if(year!=null){
        final exact=candidates.where((r)=>xtreamYear(r)==year).toList();
        if(exact.length==1)return XtreamMatch(exact);
      }
      return const XtreamMatch([],ambiguous:true);
    }
    candidates.sort((a,b)=>titledSeason(a['title'].toString())!.compareTo(titledSeason(b['title'].toString())!));
    return XtreamMatch(candidates);
  }

  /// A local record may contain a single season numbered 1 even when its
  /// original title explicitly described season 20. Prefer display number.
  List<XtreamRow> matchingSeasons(XtreamMatch match,int number) {
    final result=<XtreamRow>[];
    for(final record in match.records) {
      final rows=seasons.where((s)=>s['series_id'].toString()==record['id'].toString()).toList();
      for(final row in rows){
        final display=int.tryParse(row['display_season_number']?.toString()??'');
        final stored=int.tryParse(row['season_number'].toString());
        final explicit=titledSeason(record['title']?.toString()??'');
        final actual=display??(rows.length==1&&stored==1&&explicit!=null?explicit:stored);
        if(actual==number)result.add(row);
      }
    }
    return result;
  }
}
