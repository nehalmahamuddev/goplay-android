import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Internet reachability states verified via lightweight HTTP HEAD probes.
enum InternetState {
  /// Device has verified internet access.
  available,

  /// No network interface or verified unreachable.
  noInternet,

  /// Connected to a network but intercepted by a captive portal.
  captivePortal,

  /// DNS resolution is failing.
  dnsFailure,

  /// Not yet determined.
  unknown,
}

/// Seam isolating network reachability probes from [ConnectivityService].
abstract class ConnectivityProbe {
  Future<InternetState> checkReachability();
}

/// Production probe adapter executing lightweight HTTP HEAD requests with
/// guaranteed socket cleanup on errors and timeouts.
class HttpConnectivityProbe implements ConnectivityProbe {
  const HttpConnectivityProbe();

  static const _probeUrls = [
    'https://connectivitycheck.gstatic.com/generate_204',
    'https://clients3.google.com/generate_204',
    'https://cp.cloudflare.com/',
  ];

  @override
  Future<InternetState> checkReachability() async {
    for (final url in _probeUrls) {
      HttpClient? client;
      try {
        client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
        final request = await client.headUrl(Uri.parse(url));
        final response = await request.close().timeout(
              const Duration(seconds: 5),
            );
        await response.drain<void>();

        final code = response.statusCode;

        if (code == 204 || code == 200) {
          return InternetState.available;
        }

        if (code >= 300 && code < 400) {
          return InternetState.captivePortal;
        }
      } on SocketException catch (e) {
        if (e.osError?.message.contains('host lookup') == true ||
            e.message.contains('Failed host lookup') ||
            e.message.contains('nodename nor servname')) {
          return InternetState.dnsFailure;
        }
        continue;
      } on TimeoutException {
        continue;
      } catch (_) {
        continue;
      } finally {
        client?.close(force: true);
      }
    }

    return InternetState.noInternet;
  }
}

/// On-demand internet reachability module using an injected [ConnectivityProbe].
///
/// Performs **zero** background HTTP polling during healthy playback. Call
/// [checkNow] on playback error/stall, and [startRecoveryPolling] only while
/// waiting for offline->online recovery (polling stops automatically once
/// [InternetState.available] is verified).
class ConnectivityService {
  ConnectivityService({
    ConnectivityProbe? probe,
    Duration pollInterval = const Duration(seconds: 6),
  })  : _probe = probe ?? const HttpConnectivityProbe(),
        _pollInterval = pollInterval;

  final ConnectivityProbe _probe;
  final Duration _pollInterval;

  /// Current verified internet state.
  InternetState get state => _stateNotifier.value;

  /// Listenable notifier for UI / engine binding.
  ValueNotifier<InternetState> get stateNotifier => _stateNotifier;

  final ValueNotifier<InternetState> _stateNotifier =
      ValueNotifier(InternetState.unknown);

  /// Stream that emits only when the state actually changes.
  Stream<InternetState> get stream => _controller.stream;
  final StreamController<InternetState> _controller =
      StreamController<InternetState>.broadcast();

  Timer? _pollingTimer;
  Future<InternetState>? _inFlightCheck;
  bool _disposed = false;

  /// Whether periodic offline-recovery polling is currently active.
  bool get isRecoveryPolling => _pollingTimer?.isActive == true;

  /// Perform an on-demand reachability check (coalesces concurrent calls).
  Future<InternetState> checkNow() {
    if (_disposed) return Future.value(InternetState.unknown);
    final existing = _inFlightCheck;
    if (existing != null) return existing;

    final future = _runProbe();
    _inFlightCheck = future;
    future.whenComplete(() {
      if (identical(_inFlightCheck, future)) {
        _inFlightCheck = null;
      }
    });
    return future;
  }

  Future<InternetState> _runProbe() async {
    try {
      final result = await _probe.checkReachability();
      _updateState(result);
      return result;
    } catch (_) {
      _updateState(InternetState.noInternet);
      return InternetState.noInternet;
    }
  }

  /// Begins periodic polling strictly while offline/waiting for internet so
  /// playback auto-resumes once reachability returns.
  void startRecoveryPolling() {
    if (_disposed || isRecoveryPolling) return;
    _pollingTimer = Timer.periodic(_pollInterval, (_) {
      if (!_disposed) {
        unawaited(checkNow());
      }
    });
  }

  /// Stops periodic recovery polling immediately (e.g. once online or idle).
  void stopRecoveryPolling() {
    _pollingTimer?.cancel();
    _pollingTimer = null;
  }

  void _updateState(InternetState newState) {
    if (_disposed) return;
    if (newState == InternetState.available) {
      stopRecoveryPolling();
    }
    if (_stateNotifier.value != newState) {
      _stateNotifier.value = newState;
      _controller.add(newState);
      debugPrint('ConnectivityService: state → $newState');
    }
  }

  /// Whether internet is currently believed to be offline.
  bool get isOffline =>
      state == InternetState.noInternet ||
      state == InternetState.dnsFailure ||
      state == InternetState.captivePortal;

  /// Clean up resources.
  void dispose() {
    _disposed = true;
    stopRecoveryPolling();
    _stateNotifier.dispose();
    _controller.close();
  }
}
