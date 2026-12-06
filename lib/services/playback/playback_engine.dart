import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../../models/channel.dart';
import '../analytics_service.dart';
import '../local_proxy.dart';
import 'circuit_breaker.dart';
import 'connectivity_service.dart';
import 'error_classifier.dart';
import 'playback_state.dart';

/// Shared process-wide circuit breaker so channel outage memory persists
/// across individual player sessions.
final CircuitBreaker sharedPlaybackCircuitBreaker = CircuitBreaker();

/// Seam abstracting native video player commands (`MethodChannel` in production,
/// fake in tests).
abstract class NativePlayerPort {
  bool get isAttached;
  Future<void> play(Map<String, dynamic> params);
  Future<void> setQuality(int height);
  Future<List<int>?> getVideoQualities();
  Future<void> seekTo(int positionMs);
  Future<void> setVolume(double volume);
  Future<void> setBrightness(double brightness);
  Future<void> setResizeMode(int mode);
  Future<Map<dynamic, dynamic>?> getState();
  Future<Map<String, dynamic>?> getInitialState();
  Future<bool?> toggleSubtitles();
  Future<bool?> setPlaybackSpeed(double speed);
  void pause();
  void resume();
  void setChannel(MethodChannel? channel);
}

/// Production adapter wrapping ExoPlayer's `MethodChannel`.
class MethodChannelNativePlayerPort implements NativePlayerPort {
  MethodChannel? _channel;

  MethodChannelNativePlayerPort([this._channel]);

  @override
  bool get isAttached => _channel != null;

  @override
  void setChannel(MethodChannel? channel) {
    _channel = channel;
  }

  @override
  Future<void> play(Map<String, dynamic> params) async {
    await _channel?.invokeMethod('play', params);
  }

  @override
  Future<void> setQuality(int height) async {
    await _channel?.invokeMethod('setQuality', height);
  }

  @override
  Future<List<int>?> getVideoQualities() async {
    return _channel?.invokeListMethod<int>('getVideoQualities');
  }

  @override
  Future<void> seekTo(int positionMs) async {
    await _channel?.invokeMethod('seekTo', positionMs);
  }

  @override
  Future<void> setVolume(double volume) async {
    await _channel?.invokeMethod('setVolume', volume);
  }

  @override
  Future<void> setBrightness(double brightness) async {
    await _channel?.invokeMethod('setBrightness', brightness);
  }

  @override
  Future<void> setResizeMode(int mode) async {
    await _channel?.invokeMethod('setResizeMode', mode);
  }

  @override
  Future<Map<dynamic, dynamic>?> getState() async {
    return _channel?.invokeMethod<Map>('getState');
  }

  @override
  Future<Map<String, dynamic>?> getInitialState() async {
    return _channel?.invokeMapMethod<String, dynamic>('getInitialState');
  }

  @override
  Future<bool?> toggleSubtitles() async {
    return _channel?.invokeMethod<bool>('toggleSubtitles');
  }

  @override
  Future<bool?> setPlaybackSpeed(double speed) async {
    return _channel?.invokeMethod<bool>('setPlaybackSpeed', speed);
  }

  @override
  void pause() {
    _channel?.invokeMethod('pause');
  }

  @override
  void resume() {
    _channel?.invokeMethod('resume');
  }
}

/// Seam isolating CDN auth keep-alive side effects (`otte.cache.aiv-cdn.net`).
abstract class StreamKeepAlive {
  void syncForUrl(String streamUrl);
  void stop();
}

/// Production keep-alive adapter delegating to [LocalProxy].
class LocalProxyKeepAlive implements StreamKeepAlive {
  bool _active = false;

  @override
  void syncForUrl(String streamUrl) {
    final needsKeepAlive = streamUrl.contains('otte.cache.aiv-cdn.net');
    if (needsKeepAlive && !_active) {
      _active = true;
      LocalProxy.startKkx4Auth();
    } else if (!needsKeepAlive && _active) {
      stop();
    }
  }

  @override
  void stop() {
    if (!_active) return;
    _active = false;
    LocalProxy.stopKkx4Auth();
  }
}

/// Deep playback orchestrator owning lifecycle transitions, error classification,
/// retry backoff, buffering stall detection, circuit-breaker-aware Stream Server
/// failover, stall-to-Auto quality downgrade, telemetry, and CDN keep-alive
/// behind narrow external seams.
class PlaybackEngine extends ChangeNotifier {
  PlaybackEngine({
    ConnectivityService? connectivityService,
    CircuitBreaker? circuitBreaker,
    ErrorClassifier? errorClassifier,
    AnalyticsService? analytics,
    NativePlayerPort? nativePort,
    StreamKeepAlive? keepAlive,
    Duration bufferStallTimeout = const Duration(seconds: 20),
    Duration qualityStallTimeout = const Duration(seconds: 10),
    Duration? retryDelayOverride,
    DateTime Function()? now,
  })  : _connectivity = connectivityService ?? ConnectivityService(),
        _circuitBreaker = circuitBreaker ?? sharedPlaybackCircuitBreaker,
        _classifier = errorClassifier ?? const ErrorClassifier(),
        _analytics = analytics,
        _nativePort = nativePort ?? MethodChannelNativePlayerPort(),
        _keepAlive = keepAlive ?? LocalProxyKeepAlive(),
        _bufferStallTimeout = bufferStallTimeout,
        _qualityStallTimeout = qualityStallTimeout,
        _retryDelayOverride = retryDelayOverride,
        _now = now ?? DateTime.now {
    _internetSub = _connectivity.stream.listen(_onInternetStateChanged);
  }

  final ConnectivityService _connectivity;
  final CircuitBreaker _circuitBreaker;
  final ErrorClassifier _classifier;
  final AnalyticsService? _analytics;
  final NativePlayerPort _nativePort;
  final StreamKeepAlive _keepAlive;
  final Duration _bufferStallTimeout;
  final Duration _qualityStallTimeout;
  final Duration? _retryDelayOverride;
  final DateTime Function() _now;

  StreamSubscription<InternetState>? _internetSub;

  // ─── Playback lifecycle state ────────────────────────────────────
  PlaybackState _state = const PlaybackState();
  Channel? _currentChannel;
  DateTime? _playbackStartTime;

  // ─── Server failover scope ───────────────────────────────────────
  List<Channel> _servers = const <Channel>[];
  int _activeServerIndex = 0;

  // ─── Retry backoff timer (inlined) ───────────────────────────────
  Timer? _retryTimer;

  // ─── Buffering stall detector (one-shot per stall window) ────────
  Timer? _bufferStallTimer;
  int? _lastBufferedMs;
  bool _isBufferProgressing = false;

  // ─── Manual-quality stall downgrade tracking ─────────────────────
  String _currentQuality = 'Auto';
  bool _hasPlayedInitially = false;
  bool _isBuffering = false;
  int _consecutiveStalls = 0;
  DateTime? _lastStallTime;
  Timer? _qualityStallTimer;

  // ─── Engine -> Host callbacks ────────────────────────────────────
  VoidCallback? onRetryRequested;
  ValueChanged<int>? onServerFailover;

  /// Returns `true` if the host actually switched to an adjacent channel,
  /// or `false` when no adjacent channel exists (triggering terminal failure).
  bool Function()? onNextChannelRequested;
  bool Function()? onPreviousChannelRequested;
  VoidCallback? onDowngradedToAuto;

  PlaybackState get state => _state;
  Channel? get currentChannel => _currentChannel;
  NativePlayerPort get nativePort => _nativePort;
  StreamKeepAlive get keepAlive => _keepAlive;
  String get currentQuality => _currentQuality;
  int get consecutiveStalls => _consecutiveStalls;

  void updateServerScope(List<Channel>? servers, int activeServerIndex) {
    _servers = servers ?? const <Channel>[];
    _activeServerIndex = activeServerIndex;
  }

  void setQualityLabel(String label) {
    _currentQuality = label;
    _consecutiveStalls = 0;
    if (label == 'Auto') {
      _cancelQualityStallTimer();
    }
  }

  /// Begin playback of a channel. Resets all recovery and stall state.
  void loadChannel(
    Channel channel, {
    List<Channel>? servers,
    int activeServerIndex = 0,
  }) {
    if (servers != null) {
      _servers = servers;
    }
    _activeServerIndex = activeServerIndex;
    _currentChannel = channel;
    _playbackStartTime = _now();

    _cancelRetry();
    _resetBufferStall();
    _cancelQualityStallTimer();

    _hasPlayedInitially = false;
    _isBuffering = true;
    _consecutiveStalls = 0;
    _lastStallTime = null;

    _keepAlive.syncForUrl(channel.streamUrl);

    _state = _state.copyWith(
      channelId: channel.id,
      isBufferGrowing: false,
    );
    _transition(PlaybackPhase.preparing, clearError: true);
  }

  /// Handle a state event pushed from `NativePlayerView.kt`.
  void handleNativeStateEvent(Map<String, dynamic> args) {
    final stateStr = args['state'] as String? ?? '';
    final isPlaying = args['isPlaying'] as bool? ?? false;
    final bufferedMs = (args['bufferedPosition'] as num?)?.toInt();

    final nowBuffering = stateStr == 'buffering';
    final isReady = stateStr == 'ready' || stateStr == 'playing';

    switch (stateStr) {
      case 'buffering':
        if (_state.phase != PlaybackPhase.buffering &&
            _state.phase != PlaybackPhase.retrying) {
          _transition(PlaybackPhase.buffering);
          _startBufferStallTimer(initialBufferedMs: bufferedMs);
        } else if (bufferedMs != null) {
          _recordBufferProgress(bufferedMs);
        }
        break;

      case 'ready':
      case 'playing':
        if (isPlaying) {
          _onPlaybackStarted();
        }
        break;

      case 'idle':
      case 'ended':
        _resetBufferStall();
        break;
    }

    final wasBuffering = _isBuffering;
    _isBuffering = nowBuffering;
    if (isReady) {
      _hasPlayedInitially = true;
    }

    // Quality stall detection: when locked to manual quality, downgrade to Auto
    // after 3 stalls within 30s or a single 10s stall.
    if (!wasBuffering &&
        nowBuffering &&
        _hasPlayedInitially &&
        _currentQuality != 'Auto') {
      final currentNow = _now();
      if (_lastStallTime != null &&
          currentNow.difference(_lastStallTime!).inSeconds <= 30) {
        _consecutiveStalls++;
      } else {
        _consecutiveStalls = 1;
      }
      _lastStallTime = currentNow;

      _cancelQualityStallTimer();
      _qualityStallTimer = Timer(_qualityStallTimeout, () {
        if (_isBuffering && _hasPlayedInitially && _currentQuality != 'Auto') {
          _triggerStallDowngrade();
        }
      });

      if (_consecutiveStalls >= 3) {
        _triggerStallDowngrade();
      }
    } else if (!nowBuffering) {
      _cancelQualityStallTimer();
    }
  }

  /// Handle a raw error payload pushed from `NativePlayerView.kt`.
  void handleNativeError(Map<String, dynamic> rawError) {
    _resetBufferStall();
    _cancelQualityStallTimer();

    final classified = _classifier.classify(
      rawError: rawError,
      internetState: _connectivity.state,
      isBufferGrowing: _isBufferProgressing,
    );

    debugPrint('PlaybackEngine: classified ${classified.type} -> ${classified.strategy}');

    _analytics?.trackPlaybackError(
      channelId: _currentChannel?.id ?? '',
      channelName: _currentChannel?.name ?? '',
      errorType: classified.type.name,
      errorMessage: classified.rawMessage,
    );

    // Probe real internet reachability on demand when a network/timeout error
    // occurs — zero background HTTP polling during healthy playback.
    if (classified.type == ErrorType.cdnTimeout ||
        classified.type == ErrorType.unknown) {
      unawaited(_connectivity.checkNow());
    }

    _applyRecoveryStrategy(classified);
  }

  /// Manual retry triggered by user tapping Retry.
  void manualRetry() {
    _cancelRetry();
    _resetBufferStall();
    _cancelQualityStallTimer();
    _transition(PlaybackPhase.preparing, clearError: true);
    onRetryRequested?.call();
  }

  // ─── Recovery strategy & failover ────────────────────────────────

  void _applyRecoveryStrategy(ClassifiedError error) {
    switch (error.strategy) {
      case RecoveryStrategy.waitForInternet:
        _cancelRetry();
        _resetBufferStall();
        _transition(PlaybackPhase.waitingForInternet, error: error);
        break;

      case RecoveryStrategy.keepBuffering:
        break;

      case RecoveryStrategy.retryWithBackoff:
      case RecoveryStrategy.refreshAuth:
      case RecoveryStrategy.refreshDrm:
        _attemptRetry(error);
        break;

      case RecoveryStrategy.skip:
        _circuitBreaker.recordFailure(_currentChannel?.id ?? '');
        _handleFailoverOrSkip(error);
        break;

      case RecoveryStrategy.showError:
        _circuitBreaker.recordFailure(_currentChannel?.id ?? '');
        _transition(PlaybackPhase.failed, error: error);
        break;
    }
  }

  void _attemptRetry(ClassifiedError error) {
    if (_circuitBreaker.isGlobalOutage) {
      final isOffline = _connectivity.isOffline;
      _transition(
        PlaybackPhase.failed,
        error: ClassifiedError(
          type: isOffline ? ErrorType.noInternet : ErrorType.serverError,
          strategy: RecoveryStrategy.showError,
          rawMessage: isOffline
              ? 'No internet connection. Please check your network.'
              : 'Multiple channels failing. The provider server may be offline.',
          isRecoverable: true,
        ),
      );
      return;
    }

    final config = _classifier.getRetryConfig(error.type);
    final nextAttempt = _state.retryAttempt + 1;

    if (nextAttempt > config.maxAttempts || config.maxAttempts <= 0) {
      _circuitBreaker.recordFailure(_currentChannel?.id ?? '');
      _handleFailoverOrSkip(error);
      return;
    }

    final delay = _retryDelayOverride ?? _computeBackoffDelay(config, nextAttempt);
    _cancelRetry();

    _state = _state.copyWith(
      phase: PlaybackPhase.retrying,
      error: error,
      retryAttempt: nextAttempt,
      maxRetries: config.maxAttempts,
    );
    notifyListeners();

    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (_state.phase == PlaybackPhase.retrying) {
        _transition(PlaybackPhase.preparing, clearError: true);
        onRetryRequested?.call();
      }
    });
  }

  Duration _computeBackoffDelay(RetryConfig config, int attempt) {
    final exponent = math.max(0, attempt - 1);
    final multiplier = math.pow(config.backoffMultiplier, exponent).toDouble();
    final ms = (config.baseDelay.inMilliseconds * multiplier).round();
    final clampedMs = ms.clamp(0, config.maxDelay.inMilliseconds);
    return Duration(milliseconds: clampedMs);
  }

  /// Deterministic non-wrapping Stream Server failover with CircuitBreaker
  /// fast-skip, falling back to adjacent Channel or terminal failure.
  void _handleFailoverOrSkip(ClassifiedError error) {
    _cancelRetry();
    _resetBufferStall();

    if (_servers.length > 1 && _activeServerIndex < _servers.length - 1) {
      // Advance sequentially without wrapping; fast-skip servers with open circuits.
      for (int idx = _activeServerIndex + 1; idx < _servers.length; idx++) {
        final candidate = _servers[idx];
        if (_circuitBreaker.isOpen(candidate.id)) {
          debugPrint('PlaybackEngine: skipping open-circuit server $idx (${candidate.id})');
          continue;
        }
        final nextName = candidate.name.isNotEmpty
            ? candidate.name
            : 'Server ${idx + 1}';
        debugPrint(
          'PlaybackEngine: failing over from server $_activeServerIndex to $idx ($nextName)',
        );
        _activeServerIndex = idx;
        _analytics?.trackServerSwitch(
          channelId: _currentChannel?.id ?? '',
          channelName: _currentChannel?.name ?? '',
          serverIndex: idx,
          serverName: nextName,
          isAutoFailover: true,
        );
        onServerFailover?.call(idx);
        return;
      }
    }

    // All remaining Stream Servers exhausted — try adjacent Channel once.
    if (onNextChannelRequested?.call() == true) {
      debugPrint('PlaybackEngine: skipped to next channel');
      return;
    }
    if (onPreviousChannelRequested?.call() == true) {
      debugPrint('PlaybackEngine: skipped to previous channel');
      return;
    }

    // Terminal failure — never hang silently.
    debugPrint('PlaybackEngine: failover exhausted — transitioning to failed');
    _transition(PlaybackPhase.failed, error: error);
  }

  // ─── Buffer stall & playback lifecycle helpers ───────────────────

  void _startBufferStallTimer({int? initialBufferedMs}) {
    _bufferStallTimer?.cancel();
    _lastBufferedMs = initialBufferedMs;
    _isBufferProgressing = false;
    _bufferStallTimer = Timer(_bufferStallTimeout, _onBufferStalled);
  }

  void _recordBufferProgress(int bufferedMs) {
    final prev = _lastBufferedMs;
    if (prev == null) {
      _lastBufferedMs = bufferedMs;
      return;
    }
    if (bufferedMs > prev) {
      _lastBufferedMs = bufferedMs;
      _isBufferProgressing = true;
      if (!_state.isBufferGrowing) {
        _state = _state.copyWith(isBufferGrowing: true);
        notifyListeners();
      }
      // Reset the one-shot stall timer because real buffer progress occurred.
      _bufferStallTimer?.cancel();
      _bufferStallTimer = Timer(_bufferStallTimeout, _onBufferStalled);
    }
  }

  void _onBufferStalled() {
    _bufferStallTimer = null;
    if (_state.phase != PlaybackPhase.buffering) return;

    if (_connectivity.isOffline) {
      _transition(
        PlaybackPhase.waitingForInternet,
        error: const ClassifiedError(
          type: ErrorType.noInternet,
          strategy: RecoveryStrategy.waitForInternet,
          rawMessage: 'Internet connection lost while buffering',
          isRecoverable: true,
        ),
      );
      return;
    }

    // Verify internet on demand during stall without polling healthy streams.
    if (_connectivity.state == InternetState.unknown) {
      unawaited(_connectivity.checkNow());
    }

    _attemptRetry(
      ClassifiedError(
        type: ErrorType.cdnTimeout,
        strategy: RecoveryStrategy.retryWithBackoff,
        rawMessage:
            'Stream stalled — no data received for ${_bufferStallTimeout.inSeconds}s',
        isRecoverable: true,
      ),
    );
  }

  void _onPlaybackStarted() {
    if (_state.phase == PlaybackPhase.playing) return;

    _resetBufferStall();
    _cancelRetry();

    final ch = _currentChannel;
    if (ch != null) {
      _circuitBreaker.recordSuccess(ch.id);
      if (_playbackStartTime != null) {
        final startupMs = _now().difference(_playbackStartTime!).inMilliseconds;
        _analytics?.trackPlaybackStartup(
          channelId: ch.id,
          channelName: ch.name,
          startupTimeMs: startupMs,
        );
      }
    }

    _transition(PlaybackPhase.playing, clearError: true);
  }

  void _onInternetStateChanged(InternetState internetState) {
    if (internetState == InternetState.available) {
      if (_state.phase == PlaybackPhase.waitingForInternet) {
        _cancelRetry();
        _transition(PlaybackPhase.preparing, clearError: true);
        onRetryRequested?.call();
      }
    } else if (internetState == InternetState.noInternet ||
        internetState == InternetState.dnsFailure) {
      if (_state.isActive && _state.phase != PlaybackPhase.waitingForInternet) {
        _cancelRetry();
        _resetBufferStall();
        _transition(
          PlaybackPhase.waitingForInternet,
          error: const ClassifiedError(
            type: ErrorType.noInternet,
            strategy: RecoveryStrategy.waitForInternet,
            rawMessage: 'Internet connection lost',
            isRecoverable: true,
          ),
        );
      }
    }
  }

  void _triggerStallDowngrade() {
    if (_currentQuality == 'Auto') return;
    _consecutiveStalls = 0;
    _cancelQualityStallTimer();
    _currentQuality = 'Auto';
    _nativePort.setQuality(-1);
    onDowngradedToAuto?.call();
  }

  void _transition(
    PlaybackPhase phase, {
    ClassifiedError? error,
    bool clearError = false,
  }) {
    final oldPhase = _state.phase;
    final shouldResetRetry = phase == PlaybackPhase.playing ||
        (phase == PlaybackPhase.preparing && oldPhase != PlaybackPhase.retrying);

    if (phase == PlaybackPhase.waitingForInternet) {
      _connectivity.startRecoveryPolling();
    } else if (oldPhase == PlaybackPhase.waitingForInternet) {
      _connectivity.stopRecoveryPolling();
    }

    _state = _state.copyWith(
      phase: phase,
      error: error,
      clearError: clearError && error == null,
      retryAttempt: shouldResetRetry ? 0 : null,
      isBufferGrowing: phase == PlaybackPhase.buffering ? null : false,
    );
    notifyListeners();
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _resetBufferStall() {
    _bufferStallTimer?.cancel();
    _bufferStallTimer = null;
    _lastBufferedMs = null;
    _isBufferProgressing = false;
  }

  void _cancelQualityStallTimer() {
    _qualityStallTimer?.cancel();
    _qualityStallTimer = null;
  }

  @override
  void dispose() {
    _internetSub?.cancel();
    _cancelRetry();
    _resetBufferStall();
    _cancelQualityStallTimer();
    _keepAlive.stop();
    _connectivity.dispose();
    super.dispose();
  }
}
