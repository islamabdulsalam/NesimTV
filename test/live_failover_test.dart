import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import '../lib/live_failover.dart';

void main() {
  test('a new channel cancels a slow network lookup without waiting for its timeout', () async {
    final cancellation=LiveAttemptCancellation();
    final slow=Completer<String>();
    final pending=cancellation.race(slow.future);
    cancellation.cancel();
    await expectLater(pending,throwsStateError);
    expect(cancellation.cancelled,isTrue);
    slow.complete('old channel');
  });

  test('S1 and S2 fail, S3 plays, S4 is never opened', () async {
    final attempted = <int>[];
    final result = await tryLiveServers(
      count: 4, start: 0, includeStart: true, isActive: () => true,
      attempt: (index) async { attempted.add(index); return index == 2; },
    );
    expect(result, 2);
    expect(attempted, [0, 1, 2]);
  });
  test('a failed playing server is skipped and order wraps once', () async {
    final attempted = <int>[];
    final result = await tryLiveServers(
      count: 4, start: 2, includeStart: false, isActive: () => true,
      attempt: (index) async { attempted.add(index); return false; },
    );
    expect(result, isNull);
    expect(attempted, [3, 0, 1]);
  });
  test('no server or one already failed server makes no further attempt', () async {
    for (final count in [0, 1]) {
      expect(await tryLiveServers(
        count: count, start: 0, includeStart: false, isActive: () => true,
        attempt: (_) async => throw StateError('unexpected server attempt'),
      ), isNull);
    }
  });
  test('a channel change stops remaining attempts', () async {
    final attempted = <int>[];
    var active = true;
    expect(await tryLiveServers(
      count: 4, start: 0, includeStart: true, isActive: () => active,
      attempt: (index) async { attempted.add(index); active = false; return false; },
    ), isNull);
    expect(attempted, [0]);
  });
  test('cancelled server success cannot override the new channel', () async {
    var active=true;
    expect(await tryLiveServers(count:3,start:0,includeStart:true,isActive:()=>active,
      attempt:(_)async{active=false;return true;}),isNull);
  });
  test('startup requires actual fresh progress and no buffering', () {
    final progress = LiveStartupProgress(const Duration(seconds: 40));
    expect(progress.observe(const Duration(seconds: 40), playing: true, buffering: false), false);
    expect(progress.observe(Duration.zero, playing: true, buffering: false), false);
    expect(progress.observe(const Duration(milliseconds: 250), playing: true, buffering: true), false);
    expect(progress.observe(const Duration(milliseconds: 500), playing: false, buffering: false), false);
    expect(progress.observe(const Duration(milliseconds: 750), playing: true, buffering: false), true);
  });
  test('a silent freeze fires after twelve seconds without advancing', () {
    final watch = LiveStallWatchdog();
    final position = const Duration(seconds: 25);
    expect(watch.observe(position, Duration.zero, active: true), false);
    expect(watch.observe(position, const Duration(seconds: 11), active: true), false);
    expect(watch.observe(position, const Duration(seconds: 12), active: true), true);
    expect(watch.observe(position, const Duration(seconds: 13), active: true), false);
  });
  test('progress and suspended or switching states reset the stall deadline', () {
    final watch = LiveStallWatchdog();
    expect(watch.observe(const Duration(seconds: 1), Duration.zero, active: true), false);
    expect(watch.observe(const Duration(seconds: 2), const Duration(seconds: 11), active: true), false);
    expect(watch.observe(const Duration(seconds: 2), const Duration(seconds: 20), active: false), false);
    expect(watch.observe(const Duration(seconds: 2), const Duration(seconds: 40), active: true), false);
    expect(watch.observe(const Duration(seconds: 2), const Duration(seconds: 51), active: true), false);
    expect(watch.observe(const Duration(seconds: 2), const Duration(seconds: 52), active: true), true);
  });
  test('catalogue stays covered through the post-frame handoff to player', () {
    expect(coverLiveLaunch(loading: true, starting: false, pending: false), true);
    expect(coverLiveLaunch(loading: false, starting: false, pending: true), true);
    expect(coverLiveLaunch(loading: false, starting: true, pending: false), true);
    expect(coverLiveLaunch(loading: false, starting: false, pending: false), false);
  });
}
