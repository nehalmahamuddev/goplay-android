import '../../models/channel.dart';
import '../../models/iptv_playlist.dart';
import 'playlist_parser.dart';

/// Pure in-process EPG lookup module that merges a playlist's attached EPG map
/// (highest priority) with loaded global EPG sources by reference (zero
/// duplicate maps or re-downloads), memoizes per-channel resolution, and finds
/// live/upcoming broadcasts via binary search (`O(log P)`).
class IptvEpgIndex {
  IptvEpgIndex({
    Map<String, List<IptvEpgProgramme>>? playlistMap,
    List<Map<String, List<IptvEpgProgramme>>> globalMaps = const [],
  })  : _playlistMap = playlistMap ?? const {},
        _globalMaps = globalMaps;

  static final IptvEpgIndex empty = IptvEpgIndex();

  final Map<String, List<IptvEpgProgramme>> _playlistMap;
  final List<Map<String, List<IptvEpgProgramme>>> _globalMaps;
  final Map<String, List<IptvEpgProgramme>> _channelMemo = {};
  Iterable<Channel>? _lastMatchCheckChannels;
  bool? _lastMatchCheckResult;

  bool get isEmpty =>
      _playlistMap.isEmpty && _globalMaps.every((m) => m.isEmpty);

  bool get isNotEmpty => !isEmpty;

  /// Resolves sorted programmes for [channel] in O(1) after first lookup,
  /// checking playlist-attached EPG first and then global EPG sources.
  List<IptvEpgProgramme> programmesFor(Channel channel) {
    if (isEmpty) return const <IptvEpgProgramme>[];
    final cached = _channelMemo[channel.id];
    if (cached != null) return cached;

    List<IptvEpgProgramme> resolved = const <IptvEpgProgramme>[];
    if (_playlistMap.isNotEmpty) {
      resolved = lookupEpgProgrammesForChannel(channel, _playlistMap);
    }
    if (resolved.isEmpty && _globalMaps.isNotEmpty) {
      for (final map in _globalMaps) {
        if (map.isEmpty) continue;
        final hit = lookupEpgProgrammesForChannel(channel, map);
        if (hit.isNotEmpty) {
          resolved = hit;
          break;
        }
      }
    }

    _channelMemo[channel.id] = resolved;
    return resolved;
  }

  /// True when at least one channel in [channels] matches an EPG programme
  /// (used to decide whether the scoped 60-second live EPG ticker should run).
  bool hasAnyMatchFor(Iterable<Channel> channels) {
    if (isEmpty) return false;
    if (identical(channels, _lastMatchCheckChannels) &&
        _lastMatchCheckResult != null) {
      return _lastMatchCheckResult!;
    }
    var found = false;
    for (final ch in channels) {
      if (programmesFor(ch).isNotEmpty) {
        found = true;
        break;
      }
    }
    _lastMatchCheckChannels = channels;
    _lastMatchCheckResult = found;
    return found;
  }

  /// Pre-maps all currently airing programmes for [channels] at [now] in a
  /// single bulk pass (`channelId -> live IptvEpgProgramme`), so UI list/grid
  /// `itemBuilder`s only perform an O(1) map lookup with zero per-row search.
  Map<String, IptvEpgProgramme> buildActiveProgrammesMap(
    Iterable<Channel> channels,
    DateTime now,
  ) {
    if (isEmpty) return const <String, IptvEpgProgramme>{};
    final active = <String, IptvEpgProgramme>{};
    for (final ch in channels) {
      final live = liveProgrammeAt(ch, now);
      if (live != null) {
        active[ch.id] = live;
      }
    }
    if (active.isEmpty) return const <String, IptvEpgProgramme>{};
    return Map<String, IptvEpgProgramme>.unmodifiable(active);
  }

  /// Binary-searches the sorted programme list for the broadcast live at [now].
  IptvEpgProgramme? liveProgrammeAt(Channel channel, DateTime now) {
    final list = programmesFor(channel);
    if (list.isEmpty) return null;
    return findLiveProgrammeBinary(list, now);
  }

  /// Returns current + upcoming programmes starting at the first programme
  /// whose `stopTime >= now`, using binary search (`O(log P)`).
  List<IptvEpgProgramme> upcomingAt(
    Channel channel,
    DateTime now, {
    int limit = 20,
  }) {
    final list = programmesFor(channel);
    if (list.isEmpty) return const <IptvEpgProgramme>[];
    final startIdx = _firstNotEndedIndex(list, now);
    if (startIdx >= list.length) return const <IptvEpgProgramme>[];
    final endIdx = (startIdx + limit).clamp(startIdx, list.length);
    return list.sublist(startIdx, endIdx);
  }

  /// Pure `O(log P)` binary search over a chronologically sorted list of
  /// [IptvEpgProgramme] slots.
  static IptvEpgProgramme? findLiveProgrammeBinary(
    List<IptvEpgProgramme> sorted,
    DateTime now,
  ) {
    if (sorted.isEmpty) return null;
    var low = 0;
    var high = sorted.length - 1;
    var candidate = -1;

    while (low <= high) {
      final mid = (low + high) >> 1;
      if (!sorted[mid].startTime.isAfter(now)) {
        candidate = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }

    if (candidate >= 0 && sorted[candidate].isLiveAt(now)) {
      return sorted[candidate];
    }
    // Handle slightly overlapping adjacent XMLTV schedules by checking
    // immediate predecessor if candidate already ended.
    if (candidate > 0 && sorted[candidate - 1].isLiveAt(now)) {
      return sorted[candidate - 1];
    }
    return null;
  }

  static int _firstNotEndedIndex(List<IptvEpgProgramme> sorted, DateTime now) {
    var low = 0;
    var high = sorted.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (sorted[mid].stopTime.isBefore(now)) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }
}
