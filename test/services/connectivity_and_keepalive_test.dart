import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/services/local_proxy_stub.dart' as proxy_stub;
import 'package:goplay/services/playback/circuit_breaker.dart';
import 'package:goplay/services/playback/connectivity_service.dart';
import 'package:goplay/services/playback/playback_engine.dart';
import 'package:goplay/services/playback/playback_state.dart';

class _CountingConnectivityProbe implements ConnectivityProbe {
  int probeCalls = 0;
  InternetState nextState = InternetState.available;

  @override
  Future<InternetState> checkReachability() async {
    probeCalls++;
    return nextState;
  }
}

void main() {
  group('On-demand ConnectivityService', () {
    test('performs zero probes during healthy playback and polls only while waitingForInternet', () async {
      final probe = _CountingConnectivityProbe();
      final connectivity = ConnectivityService(
        probe: probe,
        pollInterval: const Duration(milliseconds: 25),
      );
      final engine = PlaybackEngine(
        connectivityService: connectivity,
        circuitBreaker: CircuitBreaker(),
      );
      addTearDown(engine.dispose);

      // Healthy playback open + ready -> ZERO outbound connectivity probes
      engine.loadChannel(
        Channel(id: 'ch_1', name: 'Live TV', streamUrl: 'https://cdn.test/live.m3u8'),
      );
      engine.handleNativeStateEvent({'state': 'ready', 'isPlaying': true});
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(probe.probeCalls, 0);
      expect(connectivity.isRecoveryPolling, isFalse);

      // Network timeout triggers an on-demand probe; if offline, enters waitingForInternet
      // and starts recovery polling until connectivity returns.
      probe.nextState = InternetState.noInternet;
      engine.handleNativeError({
        'code': 2001,
        'errorCodeName': 'ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT',
        'message': 'Connection timed out',
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(probe.probeCalls, greaterThanOrEqualTo(1));
      expect(engine.state.phase, PlaybackPhase.waitingForInternet);
      expect(connectivity.isRecoveryPolling, isTrue);

      // Connectivity recovers -> recovery polling stops automatically
      probe.nextState = InternetState.available;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(engine.state.phase, PlaybackPhase.preparing);
      expect(connectivity.isRecoveryPolling, isFalse);

      final countAfterRecovery = probe.probeCalls;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(probe.probeCalls, countAfterRecovery);
    });
  });

  group('LocalProxy CDN keep-alive', () {
    test('starts idempotently, fires periodically, and stops cleanly', () async {
      int authCalls = 0;
      addTearDown(proxy_stub.stopKkx4AuthTimer);

      proxy_stub.startKkx4AuthTimer(
        interval: const Duration(milliseconds: 25),
        authorizer: () async {
          authCalls++;
        },
      );
      // Second call is idempotent
      proxy_stub.startKkx4AuthTimer(
        interval: const Duration(milliseconds: 25),
        authorizer: () async {
          authCalls += 100;
        },
      );

      expect(proxy_stub.isKkx4AuthTimerActive, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 65));
      expect(authCalls, greaterThanOrEqualTo(2));
      expect(authCalls, lessThan(50));

      proxy_stub.stopKkx4AuthTimer();
      expect(proxy_stub.isKkx4AuthTimerActive, isFalse);
      final countAtStop = authCalls;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(authCalls, countAtStop);
    });
  });
}
