import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/services/playback/circuit_breaker.dart';
import 'package:goplay/services/playback/connectivity_service.dart';
import 'package:goplay/services/playback/playback_engine.dart';
import 'package:goplay/services/playback/playback_state.dart';

class _FakeConnectivityProbe implements ConnectivityProbe {
  InternetState nextState = InternetState.available;

  @override
  Future<InternetState> checkReachability() async => nextState;
}

class _FakeNativePlayerPort implements NativePlayerPort {
  final List<int> qualityCalls = [];
  final List<Map<String, dynamic>> playCalls = [];

  @override
  bool get isAttached => true;

  @override
  Future<void> play(Map<String, dynamic> params) async => playCalls.add(params);

  @override
  Future<void> setQuality(int height) async => qualityCalls.add(height);

  @override
  Future<List<int>?> getVideoQualities() async => const <int>[];

  @override
  Future<void> seekTo(int positionMs) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setBrightness(double brightness) async {}

  @override
  Future<void> setResizeMode(int mode) async {}

  @override
  Future<Map<dynamic, dynamic>?> getState() async => null;

  @override
  Future<Map<String, dynamic>?> getInitialState() async => null;

  @override
  Future<bool?> toggleSubtitles() async => null;

  @override
  Future<bool?> setPlaybackSpeed(double speed) async => true;

  @override
  void pause() {}

  @override
  void resume() {}

  @override
  void setChannel(MethodChannel? channel) {}
}

class _FakeKeepAlive implements StreamKeepAlive {
  final List<String> syncedUrls = [];
  bool stopped = false;

  @override
  void syncForUrl(String streamUrl) => syncedUrls.add(streamUrl);

  @override
  void stop() => stopped = true;
}

void main() {
  group('PlaybackEngine (deep recovery seam)', () {
    test('populates PlaybackState.channelId and syncs StreamKeepAlive on loadChannel', () {
      final probe = _FakeConnectivityProbe();
      final connectivity = ConnectivityService(probe: probe);
      final keepAlive = _FakeKeepAlive();
      final port = _FakeNativePlayerPort();

      final engine = PlaybackEngine(
        connectivityService: connectivity,
        circuitBreaker: CircuitBreaker(),
        nativePort: port,
        keepAlive: keepAlive,
      );
      addTearDown(engine.dispose);

      final channel = Channel(
        id: 'ch_toffee',
        name: 'Toffee Live',
        streamUrl: 'https://otte.cache.aiv-cdn.net/live/index.m3u8',
      );
      engine.loadChannel(channel);

      expect(engine.state.channelId, 'ch_toffee');
      expect(engine.state.phase, PlaybackPhase.preparing);
      expect(keepAlive.syncedUrls, ['https://otte.cache.aiv-cdn.net/live/index.m3u8']);
    });

    test('fails over sequentially across servers without wrap-around and transitions to failed when no adjacent channel exists', () {
      final probe = _FakeConnectivityProbe();
      final connectivity = ConnectivityService(probe: probe);
      final engine = PlaybackEngine(
        connectivityService: connectivity,
        circuitBreaker: CircuitBreaker(),
        nativePort: _FakeNativePlayerPort(),
        keepAlive: _FakeKeepAlive(),
      );
      addTearDown(engine.dispose);

      final s1 = Channel(id: 's1', name: 'S1', streamUrl: 'https://a.test/1.m3u8');
      final s2 = Channel(id: 's2', name: 'S2', streamUrl: 'https://b.test/2.m3u8');
      final failedOverTo = <int>[];

      engine.onServerFailover = (idx) {
        failedOverTo.add(idx);
        engine.loadChannel([s1, s2][idx], servers: [s1, s2], activeServerIndex: idx);
      };
      // Host reports no adjacent channel available (single channel / Live Event / last item)
      engine.onNextChannelRequested = () => false;
      engine.onPreviousChannelRequested = () => false;

      engine.loadChannel(s1, servers: [s1, s2], activeServerIndex: 0);

      // Server 0 dead -> fails over to server 1
      engine.handleNativeError({
        'code': 2004,
        'httpStatus': 404,
        'message': 'HTTP 404 Not Found',
      });
      expect(failedOverTo, [1]);

      // Server 1 dead -> no more servers and no adjacent channel -> terminal failed (no silent hang!)
      engine.handleNativeError({
        'code': 2004,
        'httpStatus': 404,
        'message': 'HTTP 404 Not Found',
      });
      expect(failedOverTo, [1]);
      expect(engine.state.phase, PlaybackPhase.failed);
      expect(engine.state.error?.type, ErrorType.deadStream);
    });

    test('fast-skips Stream Servers with an open CircuitBreaker during failover', () {
      final breaker = CircuitBreaker();
      // Trip circuit breaker for s2 (5 failures opens it)
      for (int i = 0; i < 5; i++) {
        breaker.recordFailure('s2');
      }
      expect(breaker.isOpen('s2'), isTrue);

      final engine = PlaybackEngine(
        connectivityService: ConnectivityService(probe: _FakeConnectivityProbe()),
        circuitBreaker: breaker,
        nativePort: _FakeNativePlayerPort(),
        keepAlive: _FakeKeepAlive(),
      );
      addTearDown(engine.dispose);

      final s1 = Channel(id: 's1', name: 'S1', streamUrl: 'https://a.test/1.m3u8');
      final s2 = Channel(id: 's2', name: 'S2', streamUrl: 'https://b.test/2.m3u8');
      final s3 = Channel(id: 's3', name: 'S3', streamUrl: 'https://c.test/3.m3u8');
      final failedOverTo = <int>[];

      engine.onServerFailover = failedOverTo.add;
      engine.loadChannel(s1, servers: [s1, s2, s3], activeServerIndex: 0);

      engine.handleNativeError({
        'code': 2004,
        'httpStatus': 404,
        'message': 'HTTP 404 Not Found',
      });

      // Skipped open-circuit s2 directly to s3 (index 2)
      expect(failedOverTo, [2]);
    });

    test('retries with backoff on transient server error, then fails cleanly after max attempts', () async {
      final engine = PlaybackEngine(
        connectivityService: ConnectivityService(probe: _FakeConnectivityProbe()),
        circuitBreaker: CircuitBreaker(),
        nativePort: _FakeNativePlayerPort(),
        keepAlive: _FakeKeepAlive(),
        retryDelayOverride: const Duration(milliseconds: 10),
      );
      addTearDown(engine.dispose);

      int retryCount = 0;
      engine.onRetryRequested = () => retryCount++;
      engine.onNextChannelRequested = () => false;

      engine.loadChannel(Channel(id: 'ch_1', name: 'TV 1', streamUrl: 'https://a.test/1.m3u8'));

      // Server error (502) allows 2 retry attempts
      engine.handleNativeError({'code': 2004, 'httpStatus': 502, 'message': 'Bad Gateway'});
      expect(engine.state.phase, PlaybackPhase.retrying);
      expect(engine.state.retryAttempt, 1);

      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(retryCount, 1);
      expect(engine.state.phase, PlaybackPhase.preparing);

      engine.handleNativeError({'code': 2004, 'httpStatus': 502, 'message': 'Bad Gateway'});
      expect(engine.state.phase, PlaybackPhase.retrying);
      expect(engine.state.retryAttempt, 2);

      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(retryCount, 2);

      // 3rd failure exceeds maxAttempts (2) -> terminal failed
      engine.handleNativeError({'code': 2004, 'httpStatus': 502, 'message': 'Bad Gateway'});
      expect(engine.state.phase, PlaybackPhase.failed);
    });

    test('waits for internet when offline and auto-resumes when connectivity returns', () async {
      final probe = _FakeConnectivityProbe()..nextState = InternetState.noInternet;
      final connectivity = ConnectivityService(probe: probe);
      final engine = PlaybackEngine(
        connectivityService: connectivity,
        circuitBreaker: CircuitBreaker(),
        nativePort: _FakeNativePlayerPort(),
        keepAlive: _FakeKeepAlive(),
      );
      addTearDown(engine.dispose);

      int retryCount = 0;
      engine.onRetryRequested = () => retryCount++;

      engine.loadChannel(Channel(id: 'ch_1', name: 'TV 1', streamUrl: 'https://a.test/1.m3u8'));

      // Probe detects offline (yield one microtask for broadcast stream delivery)
      await connectivity.checkNow();
      await Future<void>.delayed(Duration.zero);
      expect(engine.state.phase, PlaybackPhase.waitingForInternet);

      // Connectivity recovers -> auto-resumes
      probe.nextState = InternetState.available;
      await connectivity.checkNow();
      await Future<void>.delayed(Duration.zero);
      expect(engine.state.phase, PlaybackPhase.preparing);
      expect(retryCount, 1);
    });

    test('detects buffering stall once per stall window and resets when bufferedPosition grows', () async {
      final engine = PlaybackEngine(
        connectivityService: ConnectivityService(probe: _FakeConnectivityProbe()),
        circuitBreaker: CircuitBreaker(),
        nativePort: _FakeNativePlayerPort(),
        keepAlive: _FakeKeepAlive(),
        bufferStallTimeout: const Duration(milliseconds: 40),
        retryDelayOverride: const Duration(milliseconds: 250),
      );
      addTearDown(engine.dispose);

      engine.loadChannel(Channel(id: 'ch_stall', name: 'Live', streamUrl: 'https://a.test/1.m3u8'));

      // Enter buffering with initial bufferedPosition
      engine.handleNativeStateEvent({
        'state': 'buffering',
        'isPlaying': false,
        'bufferedPosition': 1000,
        'position': 500,
      });
      expect(engine.state.phase, PlaybackPhase.buffering);

      // Progress arrives before timeout -> resets stall timer and sets isBufferGrowing
      await Future<void>.delayed(const Duration(milliseconds: 20));
      engine.handleNativeStateEvent({
        'state': 'buffering',
        'isPlaying': false,
        'bufferedPosition': 2500,
        'position': 500,
      });
      expect(engine.state.isBufferGrowing, isTrue);
      expect(engine.state.phase, PlaybackPhase.buffering);

      // Now stall for >40ms with no further growth -> transitions to retrying
      await Future<void>.delayed(const Duration(milliseconds: 55));
      expect(engine.state.phase, PlaybackPhase.retrying);
    });

    test('downgrades manual quality to Auto on repeated stalls', () {
      var clock = DateTime(2026, 11, 28, 12, 0, 0);
      final port = _FakeNativePlayerPort();
      final engine = PlaybackEngine(
        connectivityService: ConnectivityService(probe: _FakeConnectivityProbe()),
        circuitBreaker: CircuitBreaker(),
        nativePort: port,
        keepAlive: _FakeKeepAlive(),
        now: () => clock,
      );
      addTearDown(engine.dispose);

      bool downgraded = false;
      engine.onDowngradedToAuto = () => downgraded = true;
      engine.setQualityLabel('1080p');

      engine.loadChannel(
        Channel(id: 'ch_1', name: 'HD TV', streamUrl: 'https://cdn.test/live.m3u8'),
      );

      // Initial playback ready
      engine.handleNativeStateEvent({'state': 'ready', 'isPlaying': true});

      // 3 stalls within 30s
      for (int i = 0; i < 3; i++) {
        clock = clock.add(const Duration(seconds: 5));
        engine.handleNativeStateEvent({'state': 'buffering', 'isPlaying': false});
        if (i < 2) {
          clock = clock.add(const Duration(seconds: 2));
          engine.handleNativeStateEvent({'state': 'playing', 'isPlaying': true});
        }
      }

      expect(downgraded, isTrue);
      expect(engine.currentQuality, 'Auto');
      expect(port.qualityCalls, [-1]);
    });
  });
}
