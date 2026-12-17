import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../models/channel.dart';
import '../../models/event.dart';
import '../events_api/dto/event_dto.dart';
import '../events_api/dto/stream_dto.dart';
import '../events_api/events_api_client.dart';
import '../events_api/sp_resolver.dart';
import 'stream_resolver.dart';

/// [StreamResolver] that routes Worker-sourced events (`links` starting with
/// [kWorkerEventLinkScheme]) to the Events API and delegates everything else to
/// the legacy [delegate] untouched.
///
/// Stream order for the player's failover list:
/// 1. non-DRM `direct`
/// 2. `sp` resolved on-device (IP-bound URLs), server-side `resolve=1` fallback
/// 3. ClearKey (DRM) `direct`
/// `embed`/`unavailable`/unknown streams are skipped in v1.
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

  @override
  List<Channel>? getCachedEventStreams(SportEvent event) {
    if (!isWorkerEventLink(event.links)) {
      return _delegate.getCachedEventStreams(event);
    }
    final hit = _cache[workerEventIdFromLink(event.links!)];
    if (hit == null) return null;
    if (_now().difference(hit.at) > _ttl) return null;
    return hit.channels;
  }

  @override
  Future<List<Channel>> resolveSportEvent(
    SportEvent event, {
    bool forceRefresh = false,
  }) {
    if (!isWorkerEventLink(event.links)) {
      return _delegate.resolveSportEvent(event, forceRefresh: forceRefresh);
    }
    final id = workerEventIdFromLink(event.links!);

    if (!forceRefresh) {
      final cached = getCachedEventStreams(event);
      if (cached != null) return Future.value(cached);
    }
    // Coalesce concurrent callers (tap + prefetch) into a single network pass.
    return _inFlight[id] ??= _load(id, event.banner).whenComplete(() {
      _inFlight.remove(id);
    });
  }

  Future<List<Channel>> _load(String eventId, String? logo) async {
    debugPrint('WorkerAwareStreamResolver: fetching streams for $eventId from Worker API');
    final raw = await _client.fetchStreams(eventId);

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
        ordered[i].toChannel(eventId: eventId, position: i, logo: logo),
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
