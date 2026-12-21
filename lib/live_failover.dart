import 'dart:async';

// Cancel pending network and startup waits when the viewer selects a new channel.
// Native player commands remain serialized: no overlapping open/stop calls.
class LiveAttemptCancellation {
  final Completer<void> _cancelled=Completer<void>();
  bool get cancelled=>_cancelled.isCompleted;
  Future<void> get whenCancelled=>_cancelled.future;
  void cancel(){if(!cancelled)_cancelled.complete();}
  Future<T> race<T>(Future<T> future)=>Future.any<T>([
    future,whenCancelled.then<T>((_)=>throw StateError('live attempt cancelled')),
  ]);
}

/// Try each active server at most once, in the saved order, wrapping around
/// after a manual selection. A failed current server is never retried in this pass.
Future<int?> tryLiveServers({
  required int count,
  required int start,
  required bool includeStart,
  required Future<bool> Function(int) attempt,
  required bool Function() isActive,
}) async {
  if (count <= 0) return null;
  final first = start.clamp(0, count - 1).toInt();
  for (var offset = includeStart ? 0 : 1; offset < count; offset++) {
    if (!isActive()) return null;
    final index = (first + offset) % count;
    final opened=await attempt(index);
    if (!isActive()) return null;
    if (opened) return index;
  }
  return null;
}

/// Position must actually advance after opening the new stream; an old,
/// nonzero position or a still-buffering player is not proof of playback.
class LiveStartupProgress {
  Duration _previous;
  LiveStartupProgress(this._previous);

  bool observe(Duration position, {required bool playing, required bool buffering}) {
    final advanced = position > _previous;
    _previous = position;
    return position > Duration.zero && advanced && playing && !buffering;
  }
}

/// Uses monotonic elapsed time. A suspended app or an intentional transition
/// resets the deadline, whereas a silent freeze or stopped player triggers it.
class LiveStallWatchdog {
  final Duration timeout;
  Duration? _lastPosition;
  Duration? _lastProgressAt;

  LiveStallWatchdog({this.timeout = const Duration(seconds: 12)});

  void reset() {
    _lastPosition = null;
    _lastProgressAt = null;
  }

  bool observe(Duration position, Duration elapsed, {required bool active}) {
    if (!active) {
      reset();
      return false;
    }
    if (_lastPosition != position || _lastProgressAt == null) {
      _lastPosition = position;
      _lastProgressAt = elapsed;
      return false;
    }
    if (elapsed - _lastProgressAt! < timeout) return false;
    _lastProgressAt = elapsed;
    return true;
  }
}

/// Keep the loading surface visible between catalogue loading and the
/// post-frame navigation to the player.
bool coverLiveLaunch({required bool loading, required bool starting, required bool pending}) =>
    loading || starting || pending;
