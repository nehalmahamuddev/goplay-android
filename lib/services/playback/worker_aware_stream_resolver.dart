import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../models/channel.dart';
import '../../models/event.dart';
import '../events_api/dto/event_dto.dart';
import '../events_api/dto/stream_dto.dart';
import '../events_api/events_api_client.dart';
import '../events_api/sp_resolver.dart';
import 'stream_resolver.dart';

/// [StreamResolver] that resolves streams for feed/Worker-sourced events
/// (events with embedded `inlineStreams` from `event.json` or `links` starting
/// with [kWorkerEventLinkScheme]) and delegates everything else to [delegate].
///
/// Embedded-first behavior (zero extra network call on tap when `event.json`
/// includes `streams[]`):
/// 1. non-DRM `direct`
/// 2. `sp` resolved on-device (IP-bound URLs), Worker `resolve=1` fallback
/// 3. ClearKey (DRM) `direct`
/// `embed`/`resolver`/`unavailable`/unknown streams are skipped in v1.
class WorkerAwareStreamResolver implements StreamResolver {
  WorkerAwareStreamResolver({
    required StreamResolver delegate,
    required EventsApiClient client,
    required SpResolver spResolver,
    Duration cacheTtl = const Duration(seconds: 25),
    DateTime Function()? clock,
  })  : _delegate = delegate,
        _client = client,
        _sp = spResolver,
        _ttl = cacheTtl,
        _now = clock ?? DateTime.now;

  final StreamResolver _delegate;
  final EventsApiClient _client;
  final SpResolver _sp;
  final Duration _ttl;
  final DateTime Function() _now;

  // Worker caches streams for 30s and tokens/IP bindings expire quickly, so
  // keep our copy strictly shorter than that.
  final Map<String, ({DateTime at, List<Channel> channels})> _cache = {};
  final Map<String, Future<List<Channel>>> _inFlight = {};

  bool _handlesEvent(SportEvent event) =>
      isWorkerEventLink(event.links) || event.inlineStreams.isNotEmpty;

  String _eventKey(SportEvent event) =>
      isWorkerEventLink(event.links)
          ? workerEventIdFromLink(event.links!)
          : event.id;

  @override
  List<Channel>? getCachedEventStreams(SportEvent event) {
    if (!_handlesEvent(event)) {
      return _delegate.getCachedEventStreams(event);
    }
    final hit = _cache[_eventKey(event)];
    if (hit == null) return null;
    if (_now().difference(hit.at) > _ttl) return null;
    return hit.channels;
  }

  @override
  Future<List<Channel>> resolveSportEvent(
    SportEvent event, {
    bool forceRefresh = false,
  }) {
    if (!_handlesEvent(event)) {
      return _delegate.resolveSportEvent(event, forceRefresh: forceRefresh);
    }
    final id = _eventKey(event);

    if (!forceRefresh) {
      final cached = getCachedEventStreams(event);
      if (cached != null) return Future.value(cached);
    }
    // Coalesce concurrent callers (tap + prefetch) into a single pass.
    return _inFlight[id] ??= _load(event, id).whenComplete(() {
      _inFlight.remove(id);
    });
  }

  Future<List<Channel>> _load(SportEvent event, String eventId) async {
    final List<StreamDto> raw;
    if (event.inlineStreams.isNotEmpty) {
      debugPrint(
        'WorkerAwareStreamResolver: using ${event.inlineStreams.length} embedded streams for $eventId',
      );
      raw = [
        for (var i = 0; i < event.inlineStreams.length; i++)
          StreamDto.fromJson(event.inlineStreams[i], fallbackIndex: i),
      ];
    } else {
      debugPrint(
        'WorkerAwareStreamResolver: fetching streams for $eventId from Worker API',
      );
      raw = await _client.fetchStreams(eventId);
    }

    final nonDrmDirect = <StreamDto>[];
    final sp = <StreamDto>[];
    final drmDirect = <StreamDto>[];
    for (final s in raw) {
      switch (s.type) {
        case WorkerStreamType.direct:
          if (!s.hasPlayableUrl) break;
          (s.isDrmProtected ? drmDirect : nonDrmDirect).add(s);
        case WorkerStreamType.sp:
          sp.add(s);
        case WorkerStreamType.embed:
        case WorkerStreamType.resolver:
        case WorkerStreamType.unavailable:
        case WorkerStreamType.unknown:
          break;
      }
    }

    final resolvedSp = await _resolveSpStreams(eventId, sp);

    final ordered = [...nonDrmDirect, ...resolvedSp, ...drmDirect];
    final channels = <Channel>[
      for (var i = 0; i < ordered.length; i++)
        ordered[i].toChannel(eventId: eventId, position: i, logo: event.banner),
    ];

    if (channels.isNotEmpty) {
      _cache[eventId] = (at: _now(), channels: channels);
    }
    return channels;
  }

  /// On-device resolution first (IP-bound tokens); any stream that fails is
  /// retried through the Worker's `resolve=1` once.
  Future<List<StreamDto>> _resolveSpStreams(
    String eventId,
    List<StreamDto> streams,
  ) async {
    if (streams.isEmpty) return const [];

    final local = await Future.wait(streams.map((s) async {
      try {
        return await _sp.resolve(s);
      } catch (e) {
        debugPrint('WorkerAwareStreamResolver: on-device sp failed '
            '(${s.name}): $e');
        return null;
      }
    }));

    final out = <StreamDto?>[...local];
    if (out.any((s) => s == null)) {
      try {
        final server = await _client.fetchStreams(eventId, serverResolve: true);
        final byIndex = {for (final s in server) s.index: s};
        for (var i = 0; i < streams.length; i++) {
          if (out[i] != null) continue;
          final candidate = byIndex[streams[i].index];
          if (candidate != null && candidate.hasPlayableUrl) {
            out[i] = candidate;
          }
        }
      } catch (e) {
        debugPrint('WorkerAwareStreamResolver: server resolve failed: $e');
      }
    }
    return out.whereType<StreamDto>().where((s) => s.hasPlayableUrl).toList();
  }

  // ── legacy passthroughs ──────────────────────────────────────

  @override
  List<Channel>? getCachedChannelStreams(Channel channel) =>
      _delegate.getCachedChannelStreams(channel);

  @override
  Future<List<Channel>> resolveEncryptedChannel(Channel channel) =>
      _delegate.resolveEncryptedChannel(channel);

  @override
  Future<Channel> resolveIptvChannel(Channel channel) =>
      _delegate.resolveIptvChannel(channel);
}
