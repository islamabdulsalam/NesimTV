import 'package:flutter/material.dart';
import '../lib/vod_preparation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../lib/vod_playback_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('standby resolves at most two concurrently and skips selected or duplicate pages',()async{
    final batch=VodLinkBatch(now:()=>1800000000);
    final seen=<String>[];
    int active=0,peak=0;
    final work=batch.run(['two','three','four','two','five'],(key)async{
      seen.add(key);
      active++;if(active>peak)peak=active;
      await Future<void>.delayed(Duration.zero);
      active--;
      if(key=='three')throw StateError('unavailable');
      return VodPlaybackLink('https://media.example/$key.mp4',{});
    });
    expect(batch.take('four'),isNull);
    await work;
    expect(peak,2);
    expect(seen,['two','three','five']);
    expect(batch.take('two')?.url,endsWith('/two.mp4'));
    expect(batch.take('two'),isNull);
    expect(batch.take('three'),isNull);
    batch.stop();
    expect(batch.take('five'),isNull);
  });
  test('expired and private standby links are discarded',()async{
    var now=1800000000;
    final batch=VodLinkBatch(now:()=>now);
    await batch.run(['expired','private','ok'],(k)async=>VodPlaybackLink(
      'https://cdn.example/file.mp4'+(k=='expired'?'?expires=1799999999':''),
      k=='private'?{'Cookie':'session'}:{}));
    expect(batch.take('expired'),isNull);
    expect(batch.take('private'),isNull);
    now+=181;
    expect(batch.take('ok'),isNull);
  });
  test('failed standby URL is resolved again on demand',()async{
    SharedPreferences.setMockInitialValues({});
    final cache=VodPlaybackCache();
    final attempts=<String>[];
    final link=await cache.play('standby-fallback',active:()=>true,
      preparing:()async=>const VodPlaybackLink('https://media.example/old.mp4',{}),
      resolve:()async=>const VodPlaybackLink('https://media.example/new.mp4',{}),
      open:(candidate,cached)async{attempts.add(candidate.url);return candidate.url.endsWith('/new.mp4');});
    expect(attempts.length,2);
    expect(link?.url,endsWith('/new.mp4'));
  });

  test('S1 transfers once and outlives its details screen',(){
    final released=<String>[];
    final slot=FirstServerSlot<String>(released.add);
    final token=slot.reset();
    expect(slot.attach(token,'user:movie:1:S1','paused'),isTrue);
    expect(slot.claim('user:movie:1:S1'),'paused');
    expect(slot.claim('user:movie:1:S1'),isNull);
    slot.reset();
    expect(released,isEmpty);
  });
  test('changing episodes or servers discards stale preloads',(){
    final released=<String>[];
    final slot=FirstServerSlot<String>(released.add);
    final old=slot.reset();
    final next=slot.reset();
    expect(slot.attach(old,'ep1','old'),isFalse);
    expect(slot.attach(next,'ep2:S1','current'),isTrue);
    expect(slot.claim('ep2:S2'),isNull);
    expect(released,['old','current']);
  });

  test('detail and play share one request, isolate edits, expire and retry',()async{
    var time=DateTime.utc(2027);
    final lists=VodServerLists(clock:()=>time);
    int calls=0;
    Future<List<Map<String,dynamic>>> rows()async=>[{'id':++calls}];
    final both=await Future.wait([lists.get('a',rows),lists.get('a',rows)]);
    expect(calls,1);
    both.first.first['id']=99;
    expect(both.last.first['id'],1);
    time=time.add(const Duration(seconds:91));
    expect((await lists.get('a',rows)).first['id'],2);
    await expectLater(lists.get('b',()async=>throw StateError('fail')),throwsStateError);
    expect((await lists.get('b',rows)).first['id'],3);
    lists.clear();
    expect((await lists.get('a',rows)).first['id'],4);
  });
  test('tap reuses a matching pending link and saves only after playback',()async{
    SharedPreferences.setMockInitialValues({});
    final cache=VodPlaybackCache();
    const link=VodPlaybackLink('https://media.example/video.mp4',{});
    final key=VodPlaybackCache.key('test','movie:42','source');
    final result=await cache.play(key,active:()=>true,
      preparing:()=>Future.value(link),
      resolve:()async=>throw StateError('second resolution'),
      open:(candidate,cached)async=>candidate.url==link.url);
    expect(result?.url,link.url);
    expect((await cache.read(key))?.url,link.url);
  });

  testWidgets('automatic preparation leaves navigation usable without backend', (tester) async {
    var tapped=false;
    await tester.pumpWidget(MaterialApp(
      builder:(context,child)=>VodAutoHost(child:child!),
      home:Scaffold(body:TextButton(onPressed:(){tapped=true;},child:const Text('details'))),
    ));
    VodPreparation.warm('episode',['one']);
    await tester.pump();
    expect(find.text('تجهيز السيرفرات'),findsNothing);
    await tester.tap(find.text('details'));
    expect(tapped,isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(),isNull);
  });
  const source = 'https://shooof.online/play/demo?serv=1';
  const other = 'https://shooof.online/play/demo?serv=2';
  const good = VodPlaybackLink('https://media.example/a.m3u8',
    {'Referer':'https://provider.example/'});
  const next = VodPlaybackLink('https://media.example/b.m3u8', {});
  late DateTime clock;
  late VodPlaybackCache cache;
  late String key;
  int getSeconds(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    clock = DateTime.utc(2027,1,1);
    cache = VodPlaybackCache(now:()=>clock);
    key = VodPlaybackCache.key('guest','episode:1',source);
  });

  test('prepared server starts on the first tap without visiting the provider',()async{
    final seconds=getSeconds(clock);
    final row={'source':source,'url':good.url,'expires':seconds+100};
    expect(cache.sharedLink(row,other),isNull);
    expect(cache.sharedLink({...row,'source':'https://other.example/play/demo'},'https://other.example/play/demo'),isNull);
    expect(cache.sharedLink({...row,'expires':seconds},source),isNull);
    expect(cache.sharedLink({...row,'url':good.url+'?token=private'},source),isNull);
    final result=await cache.play(key,active:()=>true,prepared:cache.sharedLink(row,source),
      resolve:()async=>throw StateError('unexpected resolution'),
      open:(link,saved)async=>saved);
    expect(result?.url,good.url);
    final retry=await cache.play(key,active:()=>true,prepared:cache.sharedLink(row,source),
      resolve:()async=>next,open:(link,saved)async=>!saved);
    expect(retry?.url,next.url);
  });
  test('verify actual playlist and reject error html and segments',(){
    expect(VodPlaybackCache.isMediaPrefix(good.url,'#EXTM3U\\n#EXTINF:5,'.codeUnits),true);
    expect(VodPlaybackCache.isMediaPrefix(good.url,'<html>error</html>'.codeUnits),false);
    expect(VodPlaybackCache.isMediaPrefix('https://media.example/v.ts',[0,1]),false);
  });
  test('first verified play is saved; next open never calls resolver', () async {
    var resolutions=0;
    var opened=0;
    Future<VodPlaybackLink?> resolve() async {resolutions++;return good;}
    Future<bool> open(VodPlaybackLink link,bool cached) async {
      expect(link.headers,good.headers);
      expect(cached,opened>0);
      opened++;
      return true;
    }
    expect((await cache.play(key,resolve:resolve,open:open,active:()=>true))?.url,good.url);
    final reopened = VodPlaybackCache(now:()=>clock);
    expect((await reopened.play(key,resolve:resolve,open:open,active:()=>true))?.url,good.url);
    expect(resolutions,1);
    expect(opened,2);
  });

  test('a cached playback failure resolves the same source once and replaces it', () async {
    await cache.remember(key,good,getSeconds(clock));
    final attempts=<String>[];
    var resolutions=0;
    final result=await cache.play(key,active:()=>true,
      resolve:()async {resolutions++;return next;},
      open:(link,saved)async {attempts.add(link.url);return !saved;});
    expect(result?.url,next.url);
    expect(attempts,[good.url,next.url]);
    expect(resolutions,1);
    expect((await cache.read(key))?.url,next.url);
  });

  test('expired link is never opened and valid link is used until its expiry', () async {
    final start=getSeconds(clock);
    final signed=VodPlaybackLink('https://media.example/a.m3u8?s=$start&e=7200',{});
    await cache.remember(key,signed,start);
    clock=clock.add(const Duration(hours:1));
    expect((await cache.read(key))?.url,signed.url);
    clock=clock.add(const Duration(minutes:59,seconds:1));
    expect(await cache.read(key),isNull);
    final attempts=<String>[];
    await cache.play(key,active:()=>true,resolve:()async=>next,
      open:(link,saved)async {expect(saved,false);attempts.add(link.url);return true;});
    expect(attempts,[next.url]);
  });

  test('unknown expiry is limited and successful cache reuse does not extend it', () async {
    await cache.remember(key,good,getSeconds(clock));
    clock=clock.add(const Duration(minutes:25));
    await cache.play(key,active:()=>true,resolve:()async=>throw StateError('unexpected resolver'),
      open:(link,saved) async=>true);
    clock=clock.add(const Duration(minutes:5));
    expect(await cache.read(key),isNull);
  });

  test('different users, episodes and server URLs cannot share cached URLs', () async {
    await cache.remember(key,good,getSeconds(clock));
    for(final k in [
      VodPlaybackCache.key('guest','episode:1',other),
      VodPlaybackCache.key('guest','episode:2',source),
      VodPlaybackCache.key('another','episode:1',source),
    ]) {expect(await cache.read(k),isNull);}
  });

  test('fresh failure, cancellation and secret headers never enter storage', () async {
    expect(await cache.play(key,active:()=>true,resolve:()async=>good,
      open:(link,saved)async=>false),isNull);
    expect(await cache.read(key),isNull);
    expect(await cache.play(key,active:()=>true,resolve:()async=>null,
      open:(link,saved)async=>throw StateError('unexpected open')),isNull);
    const private = VodPlaybackLink('https://media.example/v.mp4',{'Cookie':'private'});
    await cache.remember(key,private,getSeconds(clock));
    expect(await cache.read(key),isNull);
    await cache.remember(key,good,getSeconds(clock));
    await cache.forget(key,expectedUrl:next.url);
    expect((await cache.read(key))?.url,good.url);
    await cache.forget(key,expectedUrl:good.url);
    expect(await cache.read(key),isNull);
  });

  test('expired or non-media URLs cannot be cached', () async {
    final seconds=getSeconds(clock);
    for(final url in [
      'https://media.example/v.m3u8?exp='+ (seconds-5).toString(),
      'https://media.example/v.m3u8?s='+ (seconds-500).toString()+'&e=100',
      'https://provider.example/player',
      'https://name:pass@media.example/v.m3u8',
    ]) {expect(VodPlaybackCache.expiresAt(url,seconds),isNull);}
  });
}
