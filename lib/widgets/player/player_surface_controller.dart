import 'package:flutter/foundation.dart';

/// Immutable playback timeline snapshot driving leaf seekbar/time widgets via
/// [ValueNotifier] so progress updates never trigger root player `setState()`.
@immutable
class PlayerProgress {
  static const PlayerProgress zero = PlayerProgress(
    position: Duration.zero,
    duration: Duration.zero,
    bufferedPosition: Duration.zero,
    isLive: false,
  );

  final Duration position;
  final Duration duration;
  final Duration bufferedPosition;
  final bool isLive;

  const PlayerProgress({
    required this.position,
    required this.duration,
    required this.bufferedPosition,
    required this.isLive,
  });

  bool get isLiveNoDvr => isLive && duration == Duration.zero;

  PlayerProgress copyWith({
    Duration? position,
    Duration? duration,
    Duration? bufferedPosition,
    bool? isLive,
  }) {
    return PlayerProgress(
      position: position ?? this.position,
      duration: duration ?? this.duration,
      bufferedPosition: bufferedPosition ?? this.bufferedPosition,
      isLive: isLive ?? this.isLive,
    );
  }

  /// Parses progress fields from a native `onStateChanged` or `getState` map.
  factory PlayerProgress.fromNativeMap(
    Map<dynamic, dynamic> map, {
    PlayerProgress fallback = PlayerProgress.zero,
  }) {
    final posMs = (map['position'] as num?)?.toInt();
    final durMs = (map['duration'] as num?)?.toInt();
    final bufMs = (map['bufferedPosition'] as num?)?.toInt();
    final live = map['isLive'] as bool?;
    return PlayerProgress(
      position: posMs != null ? Duration(milliseconds: posMs) : fallback.position,
      duration: durMs != null ? Duration(milliseconds: durMs) : fallback.duration,
      bufferedPosition:
          bufMs != null ? Duration(milliseconds: bufMs) : fallback.bufferedPosition,
      isLive: live ?? fallback.isLive,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is PlayerProgress &&
        other.position == position &&
        other.duration == duration &&
        other.bufferedPosition == bufferedPosition &&
        other.isLive == isLive;
  }

  @override
  int get hashCode => Object.hash(position, duration, bufferedPosition, isLive);
}

/// Coalesces 60–120Hz vertical pan gesture updates (brightness/volume) into
/// frame-paced native IPC calls while keeping the local OSD instantaneous.
///
/// A value is dispatched only when both [minInterval] has elapsed and the value
/// moved by at least [minDelta] since the last dispatch. Call [takePendingFlush]
/// on `onPanEnd`/`onPanCancel` to guarantee the exact final value reaches native.
class GestureIpcThrottler {
  final Duration minInterval;
  final double minDelta;
  final DateTime Function() _now;

  double? _lastSentValue;
  DateTime? _lastSentAt;
  double? _pendingValue;

  GestureIpcThrottler({
    this.minInterval = const Duration(milliseconds: 33),
    this.minDelta = 0.015,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// Records [value] and returns it when native IPC should be invoked now, or
  /// `null` when the update should be coalesced.
  double? accept(double value) {
    final now = _now();
    final lastVal = _lastSentValue;
    final lastAt = _lastSentAt;

    if (lastVal == null || lastAt == null) {
      _lastSentValue = value;
      _lastSentAt = now;
      _pendingValue = null;
      return value;
    }

    final movedEnough = (value - lastVal).abs() >= minDelta;
    final intervalElapsed = now.difference(lastAt) >= minInterval;
    if (movedEnough && intervalElapsed) {
      _lastSentValue = value;
      _lastSentAt = now;
      _pendingValue = null;
      return value;
    }

    _pendingValue = value;
    return null;
  }

  /// Returns any unsent trailing value on pan completion, or `null` if the
  /// native side is already up to date.
  double? takePendingFlush() {
    final pending = _pendingValue;
    _pendingValue = null;
    if (pending == null) return null;
    if (_lastSentValue != null && (pending - _lastSentValue!).abs() < 0.0001) {
      return null;
    }
    _lastSentValue = pending;
    _lastSentAt = _now();
    return pending;
  }

  void reset() {
    _lastSentValue = null;
    _lastSentAt = null;
    _pendingValue = null;
  }
}
