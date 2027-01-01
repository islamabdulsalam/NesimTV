import 'shoof.dart';

class SourcePairs {
  static String origin(Map row){
    if(row['_origin']=='myseed'||row['_origin']=='shoof')return row['_origin'];
    final host=Uri.tryParse(row['source_page_url']?.toString()??'')?.host??'';
    if(host=='myseed.sbs')return 'myseed';
    if(host=='shooflive.vip'||host=='shooof.online')return 'shoof';
    if(RegExp(r'(^|\.)(akwam|akoam)\.[a-z]+$').hasMatch(host))return 'akwam';
    return '';
  }
  static String title(Map row,String type){
    final year=int.tryParse(row['release_year']?.toString()??'');
    if(year==null||year<1880||year>2100)return '';
    var text=Shoof.clean(row['title']?.toString()??'').replaceFirst(
      RegExp(type=='movie'?r'^فيلم +':r'^مسلسل +'),'');
    if(type=='series')text=text.replaceAll(RegExp(r'(?:^| )(?:الموسم|season|s) *\d+(?= |$)'),' ');
    text=text.replaceAll(RegExp(r'(?:^| )(?:مترجم|مدبلج)ة?(?= |$)'),' ').trim();
    if(text.endsWith(' $year'))text=text.substring(0,text.length-5);
    return text.replaceAll(RegExp(r'\s+'),' ').trim();
  }
  static String edition(Map row){
    final path=Uri.tryParse(row['source_page_url']?.toString()??'')?.pathSegments.join(' ')??'';
    return Shoof.edition([row['title'],path,row['category']].join(' '));
  }
  static String key(Map row,String type){
    final t=title(row,type);
    if(t.isEmpty||origin(row).isEmpty||row['is_published']==false||row['_isSimilarGroup']==true)return '';
    return '$type|'+row['release_year'].toString()+'|'+t;
  }
  static bool compatible(Iterable<Map> rows){
    final editions=rows.map(edition).toSet();
    return !editions.contains('mixed')&&(!editions.contains('dub')||editions.length==1);
  }
  static Map<String,Map<String,dynamic>> index(List<Map<String,dynamic>> rows,String type){
    final buckets=<String,List<Map<String,dynamic>>>{};
    for(final row in rows){
      final k=key(row,type);
      if(k.isNotEmpty&&row['id']!=null)(buckets[k]??=[]).add(row);
    }
    final out=<String,Map<String,dynamic>>{};
    const order=['akwam','myseed','shoof'];
    for(final items in buckets.values){
      if(items.length<2||items.map(origin).toSet().length!=items.length||!compatible(items))continue;
      items.sort((a,b)=>order.indexOf(origin(a)).compareTo(order.indexOf(origin(b))));
      final card=<String,dynamic>{...items.first,
        '_joinedSources':true,'_similarGroupMembers':items,'_similarGroupType':type,
        if(type=='series')'_isSimilarGroup':true,
        'created_at':items.map((r)=>r['created_at']?.toString()??'').reduce((a,b)=>a.compareTo(b)>0?a:b)};
      for(final item in items){out[item['id'].toString()]=card;}
    }
    return out;
  }
  static List<Map<String,dynamic>> apply(List<Map<String,dynamic>> rows,Map<String,Map<String,dynamic>> index){
    if(index.isEmpty)return rows;
    final seen=<String>{};
    final result=<Map<String,dynamic>>[];
    for(final row in rows){
      final card=index[row['id'].toString()]??row;
      if(card['id']==null||seen.add(card['id'].toString()))result.add(card);
    }
    return result;
  }
  static List<Map<String,dynamic>> combine(List<Map<String,dynamic>> rows,List<String> ids){
    final seen=<String>{};
    final out=<Map<String,dynamic>>[];
    for(final id in ids){
      for(final r in rows){
        if(r['movie_id']?.toString()!=id)continue;
        final url=r['stream_url']?.toString().trim()??'';
        if(url.isNotEmpty&&seen.add(url))out.add({...r,'server_name':'S'+(out.length+1).toString()});
      }
    }
    return out;
  }
}
