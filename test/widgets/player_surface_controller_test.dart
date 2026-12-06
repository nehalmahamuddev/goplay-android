import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/services/playback/playback_engine.dart';
import 'package:goplay/widgets/player/player_surface_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PlayerProgress', () {
    test('parses native state map and computes isLiveNoDvr cleanly', () {
      final live = PlayerProgress.fromNativeMap({
        'position': 12000,
        'duration': 0,
        'bufferedPosition': 15000,
        'isLive': true,
      });

      expect(live.position, const Duration(seconds: 12));
      expect(live.duration, Duration.zero);
      expect(live.bufferedPosition, const Duration(seconds: 15));
      expect(live.isLive, isTrue);
      expect(live.isLiveNoDvr, isTrue);

      final vod = live.copyWith(duration: const Duration(minutes: 30), isLive: false);
      expect(vod.isLiveNoDvr, isFalse);
      expect(vod, isNot(equals(live)));
    });
  });

  group('GestureIpcThrottler', () {
    test('coalesces 120Hz swipe bursts and flushes final value on pan end', () {
      var clock = DateTime(2026, 12, 6, 22, 0, 0);
      final throttler = GestureIpcThrottler(
        minInterval: const Duration(milliseconds: 33),
        minDelta: 0.015,
        now: () => clock,
      );

      final sent = <double>[];

      // First value always dispatches immediately
      final first = throttler.accept(0.50);
      expect(first, 0.50);
      sent.add(first!);

      // Simulate 120Hz (8ms per frame) smooth drag over 168ms (21 frames — ends mid-window)
      double v = 0.50;
      for (int i = 0; i < 21; i++) {
        clock = clock.add(const Duration(milliseconds: 8));
        v += 0.01;
        final dispatch = throttler.accept(v);
        if (dispatch != null) sent.add(dispatch);
      }

      // Should drastically reduce 22 pointer frames to ~5 IPC calls
      expect(sent.length, lessThanOrEqualTo(6));
      expect(sent.length, greaterThanOrEqualTo(3));

      // Final flush delivers the exact ending value
      final flushed = throttler.takePendingFlush();
      expect(flushed, closeTo(0.71, 0.0001));
      // Subsequent flush is a no-op
      expect(throttler.takePendingFlush(), isNull);
    });

    test('suppresses sub-threshold jitter even after interval elapses', () {
      var clock = DateTime(2026, 12, 6, 22, 0, 0);
      final throttler = GestureIpcThrottler(
        minInterval: const Duration(milliseconds: 33),
        minDelta: 0.02,
        now: () => clock,
      );

      expect(throttler.accept(0.50), 0.50);
      clock = clock.add(const Duration(milliseconds: 100));
      expect(throttler.accept(0.51), isNull);
      // Pan end still flushes final resting value
      expect(throttler.takePendingFlush(), 0.51);
    });
  });

  group('MethodChannelNativePlayerPort', () {
    test('routes setPlaybackSpeed, setBrightness, getInitialState, and getVideoQualities with exact native method names', () async {
      const channel = MethodChannel('com.goplay/test_native_port');
      final recorded = <(String method, Object? args)>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        recorded.add((call.method, call.arguments));
        return switch (call.method) {
          'setPlaybackSpeed' => true,
          'getInitialState' => <String, dynamic>{'volume': 0.8, 'brightness': 0.6},
          'getVideoQualities' => <int>[1080, 720],
          _ => true,
        };
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final port = MethodChannelNativePlayerPort(channel);
      expect(port.isAttached, isTrue);
      expect(await port.setPlaybackSpeed(1.5), isTrue);
      await port.setBrightness(0.75);
      expect(await port.getInitialState(), {'volume': 0.8, 'brightness': 0.6});
      expect(await port.getVideoQualities(), [1080, 720]);

      expect(recorded.map((r) => r.$1), [
        'setPlaybackSpeed',
        'setBrightness',
        'getInitialState',
        'getVideoQualities',
      ]);
      expect(recorded[0].$2, 1.5);
      expect(recorded[1].$2, 0.75);
    });
  });
}
