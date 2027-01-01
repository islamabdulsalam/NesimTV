import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:video_player/video_player.dart' as vp;
import 'engine_settings.dart';

class EngineRoute {
  final bool exo;
  const EngineRoute(this.exo);
  bool matchesPreference(bool preferred)=>exo==preferred;
}

class DualPlayer {
  final String type;
  final Player native;
  late final VideoController controller=VideoController(native);
  final revision=ValueNotifier<int>(0);
  final _error=StreamController<String>.broadcast();
  final _playing=StreamController<bool>.broadcast();
  final _buffering=StreamController<bool>.broadcast();
  final _position=StreamController<Duration>.broadcast();
  final _duration=StreamController<Duration>.broadcast();
  final _subs=<StreamSubscription<dynamic>>[];
  vp.VideoPlayerController? _video;
  bool Function()? needsNative;
  bool _dead=false,_changing=false;
  int _generation=0;
  Media? _media;
  late EngineRoute _route;
  late String _mode;
  // Short-lived results only, scoped to an exact media URI on this device.
  static final _successful=<String,bool>{};
  bool _requiresNative(Media media)=>!(media.uri.startsWith('http://')||media.uri.startsWith('https://'))||needsNative?.call()==true;
  bool _autoRoute(Media media){
    if(!Platform.isAndroid||_requiresNative(media))return false;
    return _successful[media.uri]??EngineSettings.autoExo(media.uri,android:Platform.isAndroid);
  }
  bool _nativeUsed=false;
  bool get changing=>_changing;
  bool get matchesPreference {
    final preference=EngineSettings.mode(type);
    if(_mode!=preference)return false;
    if(preference=='auto')return !exo||_media==null||!_requiresNative(_media!);
    return _route.matchesPreference(Platform.isAndroid&&preference=='exo');
  }
  void adoptPreference(){
    _mode=EngineSettings.mode(type);
    _route=EngineRoute(Platform.isAndroid&&(_mode=='auto'?(_media!=null&&_autoRoute(_media!)):_mode=='exo'));
    _notify();
  }
  double _volume=100,_rate=1;
  bool get exo=>_route.exo;
  String get label=>exo?'ExoPlayer':'MediaKit';
  DualPlayer(this.type,{bool warm=false}):native=warm
      ?Player(configuration:const PlayerConfiguration(bufferSize:4*1024*1024)):Player(){
    _mode=EngineSettings.mode(type);
    _route=EngineRoute(Platform.isAndroid&&_mode=='exo');
    _subs.addAll([
      native.stream.position.listen((v){if(!_dead&&!exo)_position.add(v);}),
      native.stream.duration.listen((v){if(!_dead&&!exo)_duration.add(v);}),
      native.stream.playing.listen((v){if(!_dead&&!exo)_playing.add(v);}),
      native.stream.buffering.listen((v){if(!_dead&&!exo)_buffering.add(v);}),
      native.stream.error.listen((msg){if(!_dead&&!exo&&!_changing&&_media!=null)_failed(msg);}),
    ]);
  }
  DualPlayer get stream=>this;
  Stream<Duration> get position=>_position.stream;
  Stream<Duration> get duration=>_duration.stream;
  Stream<bool> get playing=>_playing.stream;
  Stream<bool> get buffering=>_buffering.stream;
  Stream<String> get error=>_error.stream;
  Stream<Tracks> get tracks=>native.stream.tracks.where((_)=>!exo);
  PlayerState get state{
    if(!exo)return native.state;
    final v=_video?.value;
    return PlayerState(position:v?.position??Duration.zero,duration:v?.duration??Duration.zero,
      playing:v?.isPlaying??false,buffering:v?.isBuffering??true,rate:_rate,volume:_volume);
  }
  vp.VideoPlayerValue? _last;
  void _emit(){
    if(_dead||!exo||_video==null)return;
    final v=_video!.value,old=_last;
    _last=v;
    if(v.hasError&&!_changing&&old?.hasError!=true){_failed('تعذّر تشغيل الفيديو');return;}
    if(v.position!=old?.position)_position.add(v.position);
    if(v.duration!=old?.duration)_duration.add(v.duration);
    if(v.isPlaying!=old?.isPlaying)_playing.add(v.isPlaying);
    if(v.isBuffering!=old?.isBuffering)_buffering.add(v.isBuffering);
  }
  void _notify(){
    if(!_dead)revision.value++;
  }
  void _check(int id){
    if(_dead||id!=_generation)throw StateError('Playback changed');
  }
  Future<void> _detach()async{
    final previous=_video;
    _video=null;_last=null;
    if(previous!=null){
      previous.removeListener(_emit);
      try{await previous.dispose().timeout(const Duration(seconds:2));}catch(_){}
    }
  }
  Future<void> _load(int id,Media media,bool start,Duration resume)async{
    _check(id);
    await _detach();
    _check(id);
    if(exo){
      if(_nativeUsed){
        try{await native.stop().timeout(const Duration(seconds:2));_nativeUsed=false;}catch(_){}
      }
      _check(id);
      final uri=Uri.parse(media.uri);
      final path=uri.path.toLowerCase();
      final hint=path.endsWith('.m3u8')?vp.VideoFormat.hls:path.endsWith('.mpd')?vp.VideoFormat.dash:null;
      final c=vp.VideoPlayerController.networkUrl(uri,httpHeaders:media.httpHeaders??const <String,String>{},formatHint:hint);
      _video=c;c.addListener(_emit);_notify();
      await c.initialize().timeout(const Duration(seconds:7));
      _check(id);
      if(c.value.hasError)throw StateError('Video initialization failed');
      await c.setVolume((_volume/100).clamp(0.0,1.0).toDouble());
      if(_rate!=1)await c.setPlaybackSpeed(_rate);
      if(resume>Duration.zero&&type!='channel')await c.seekTo(resume);
      _check(id);
      if(start)await c.play();
      _check(id);_emit();
    }else{
      controller;
      _notify();
      _nativeUsed=true;
      await native.open(media,play:start).timeout(const Duration(seconds:8));
      _check(id);
      if(_volume!=100)await native.setVolume(_volume);
      if(_rate!=1)await native.setRate(_rate);
      if(resume>Duration.zero&&type!='channel')await native.seek(resume);
    }
    _check(id);_notify();
  }
  Future<void> open(Media media,{bool play=true})async{
    final id=++_generation;
    _media=media;_changing=true;
    if(_mode=='auto')_route=EngineRoute(_autoRoute(media));
    _notify();
    try{
      if(exo && (!(media.uri.startsWith('http://')||media.uri.startsWith('https://')) || needsNative?.call()==true)){
        await _detach();
        if(_nativeUsed){try{await native.stop().timeout(const Duration(seconds:2));_nativeUsed=false;}catch(_){}}
        _notify();
        throw UnsupportedError('هذا السيرفر يتطلب MediaKit');
      }
      try{
        await _load(id,media,play,Duration.zero);
      }catch(_){
        _check(id);
        // Only automatic mode can try the other compatible engine.
        if(_mode!='auto'||!Platform.isAndroid||_requiresNative(media))rethrow;
        _route=EngineRoute(!exo);
        _notify();
        await _load(id,media,play,Duration.zero);
      }
      if(_mode=='auto'&&Platform.isAndroid&&!_requiresNative(media)){
        if(_successful.length>=80)_successful.remove(_successful.keys.first);
        _successful[media.uri]=exo;
      }
    }finally{if(id==_generation)_changing=false;}
  }
  void _failed(String message){
    if(!_dead&&!_changing)_error.add(message);
  }
  Future<void> stop()async{
    _generation++;_media=null;_changing=false;
    await _detach();
    if(!_dead&&_nativeUsed){await native.stop();_nativeUsed=false;}
    _notify();
  }
  Future<void> play()async{
    if(exo){await _video?.play();}else{await native.play();}
  }
  Future<void> playOrPause()async{
    if(!state.playing)return play();
    if(exo){await _video?.pause();}else{await native.pause();}
  }
  Future<void> seek(Duration value)async{
    if(exo){await _video?.seekTo(value);}else{await native.seek(value);}
  }
  Future<void> setRate(double value)async{
    _rate=value;
    if(exo){await _video?.setPlaybackSpeed(value);}else{await native.setRate(value);}
  }
  Future<void> setVolume(double value)async{
    _volume=value;
    if(exo){await _video?.setVolume((value/100).clamp(0.0,1.0).toDouble());}else{await native.setVolume(value);}
  }
  Future<void> setAudioTrack(AudioTrack track)async{if(!exo)await native.setAudioTrack(track);}
  Future<void> setVideoTrack(VideoTrack track)async{if(!exo)await native.setVideoTrack(track);}
  Future<void> setSubtitleTrack(SubtitleTrack track)async{if(!exo)await native.setSubtitleTrack(track);}
  Future<void> dispose()async{
    if(_dead)return;
    _dead=true;_generation++;_media=null;
    for(final s in _subs){await s.cancel();}
    await _detach();
    await native.dispose();
    _error.close();_playing.close();_position.close();_duration.close();_buffering.close();
    revision.dispose();
  }
  Widget surface(BoxFit fit)=>ValueListenableBuilder<int>(
    valueListenable:revision,builder:(context,_,child){
      if(!exo)return Video(controller:controller,fit:fit,controls:NoVideoControls);
      final c=_video;
      if(c==null||!c.value.isInitialized)return const ColoredBox(color:Colors.black);
      final size=c.value.size;
      return ClipRect(child:FittedBox(fit:fit,child:SizedBox(width:size.width,height:size.height,child:vp.VideoPlayer(c))));
    });
}
