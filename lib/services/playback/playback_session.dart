import 'package:flutter/foundation.dart';
import '../../models/channel.dart';
import '../../models/event.dart';
import '../iptv/iptv_catalog_index.dart';
import 'stream_resolver.dart';
import 'circuit_breaker.dart';
import 'playback_engine.dart';

/// Typed navigation payload passed into `PlayerScreen` via GoRouter `extra`.
@immutable
class PlaybackLaunchArgs {
  final String channelId;
  final List<String>? eventChannels;
  final List<Channel>? dynamicChannels;
  final SportEvent? sportEvent;
  final bool forceFullscreen;
  final int initialServerIndex;

  /// True when launched from `/iptv` so `PlayerScreen` enforces ADR-0001
  /// isolation (never writes curated Home history and enables IPTV stream
  /// recovery only for IPTV Playback Sessions).
  final bool isIptvSession;

  const PlaybackLaunchArgs({
    required this.channelId,
    this.eventChannels,
    this.dynamicChannels,
    this.sportEvent,
    this.forceFullscreen = false,
    this.initialServerIndex = 0,
    this.isIptvSession = false,
  });

  String get routeLocation => '/player/${Uri.encodeComponent(channelId)}';

  Map<String, dynamic> toExtra() => {
        if (eventChannels != null) 'eventChannels': eventChannels,
        if (dynamicChannels != null) 'dynamicChannels': dynamicChannels,
        if (sportEvent != null) 'sportEvent': sportEvent,
        'forceFullscreen': forceFullscreen,
        if (initialServerIndex > 0) 'initialServerIndex': initialServerIndex,
        if (isIptvSession) 'isIptvSession': true,
      };

  factory PlaybackLaunchArgs.fromExtra(Object? extra, String channelId) {
    if (extra is PlaybackLaunchArgs) return extra;
    if (extra is Map<String, dynamic>) {
      return PlaybackLaunchArgs(
        channelId: channelId,
        eventChannels: (extra['eventChannels'] as List?)?.cast<String>(),
        dynamicChannels: (extra['dynamicChannels'] as List?)?.cast<Channel>(),
        sportEvent: extra['sportEvent'] as SportEvent?,
        forceFullscreen: extra['forceFullscreen'] as bool? ?? false,
        initialServerIndex: extra['initialServerIndex'] as int? ?? 0,
        isIptvSession: extra['isIptvSession'] as bool? ?? false,
      );
    }
    return PlaybackLaunchArgs(channelId: channelId);
  }
}

/// Immutable state snapshot observed by `PlayerScreen` during channel/event switching.
@immutable
class PlaybackSessionState {
  final String currentChannelId;
  final List<Channel> servers;
  final int activeServerIndex;
  final List<Channel> resolvedDynamicChannels;
  final List<String>? activeEventChannels;
  final bool isResolving;
  final bool resolutionFailed;

  const PlaybackSessionState({
    required this.currentChannelId,
    this.servers = const <Channel>[],
    this.activeServerIndex = 0,
    this.resolvedDynamicChannels = const <Channel>[],
    this.activeEventChannels,
    this.isResolving = false,
    this.resolutionFailed = false,
  });

  PlaybackSessionState copyWith({
    String? currentChannelId,
    List<Channel>? servers,
    int? activeServerIndex,
    List<Channel>? resolvedDynamicChannels,
    List<String>? activeEventChannels,
    bool? isResolving,
    bool? resolutionFailed,
  }) {
    return PlaybackSessionState(
      currentChannelId: currentChannelId ?? this.currentChannelId,
      servers: servers ?? this.servers,
      activeServerIndex: activeServerIndex ?? this.activeServerIndex,
      resolvedDynamicChannels:
          resolvedDynamicChannels ?? this.resolvedDynamicChannels,
      activeEventChannels: activeEventChannels ?? this.activeEventChannels,
      isResolving: isResolving ?? this.isResolving,
      resolutionFailed: resolutionFailed ?? this.resolutionFailed,
    );
  }

  /// Returns the active server stream when multi-server is present, else [fallback].
  Channel activePlayableChannel(Channel fallback) {
    if (servers.isNotEmpty && activeServerIndex < servers.length) {
      return servers[activeServerIndex];
    }
    return fallback;
  }
}

/// Deep module unifying stream-server expansion, encrypted/IPTV resolution,
/// scope filtering, and player launch preparation behind a narrow interface.
class PlaybackSessionCoordinator {
  final StreamResolver resolver;

  const PlaybackSessionCoordinator({
    this.resolver = const DefaultStreamResolver(),
  });

  /// True when a stream URL points to an encrypted PlayZ manifest (`pro/*.txt`).
  static bool isEncryptedManifestUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    return trimmed.startsWith('pro/') || trimmed.contains('.txt');
  }

  /// True when an IPTV channel requires lazy Stalker `create_link` or remote ClearKey lookup.
  static bool needsIptvResolution(Channel channel) {
    return channel.streamUrl.contains('action=create_link') ||
        (channel.drm?.isClearKey == true &&
            (channel.drm?.clearKeys?.isEmpty ?? true) &&
            channel.drm?.licenseUrl != null);
  }

  /// Expands active direct [StreamServer] entries into playable [Channel] servers.
  static List<Channel> expandPlayableServers(Channel channel) {
    final activeServers = channel.streamServers
        .where(
          (s) =>
              s.active &&
              s.streamUrl.trim().isNotEmpty &&
              !isEncryptedManifestUrl(s.streamUrl),
        )
        .toList();
    if (activeServers.isEmpty) return const <Channel>[];

    return activeServers
        .map(
          (s) => s.toPlayableChannel(
            parentChannelId: channel.id,
            parentName: channel.name,
            logo: channel.logo,
            category: channel.category,
          ),
        )
        .toList(growable: false);
  }

  /// Sorts a list of stream servers by circuit breaker health.
  ///
  /// Servers with closed (healthy) circuits come first, then half-open (recovering),
  /// then open (failed) circuits. Within each group, servers with fewer failures come first.
  /// This ensures the most reliable server is tried first.
  static List<Channel> sortServersByHealth(
    List<Channel> servers,
    CircuitBreaker circuitBreaker,
  ) {
    if (servers.isEmpty) return servers;
    final sorted = servers.toList()
      ..sort((a, b) {
        final aState = circuitBreaker.getState(a.id);
        final bState = circuitBreaker.getState(b.id);
        final aFailures = circuitBreaker.getFailureCount(a.id);
        final bFailures = circuitBreaker.getFailureCount(b.id);

        // Priority: closed < halfOpen < open
        final stateOrder = {CircuitState.closed: 0, CircuitState.halfOpen: 1, CircuitState.open: 2};
        final stateDiff = (stateOrder[aState] ?? 3) - (stateOrder[bState] ?? 3);
        if (stateDiff != 0) return stateDiff;

        // Within same state, fewer failures first
        return aFailures - bFailures;
      });
    return sorted;
  }

  /// Expands playable servers and sorts them by circuit breaker health.
  static List<Channel> expandAndSortPlayableServers(
    Channel channel,
    CircuitBreaker circuitBreaker,
  ) {
    final servers = expandPlayableServers(channel);
    return sortServersByHealth(servers, circuitBreaker);
  }

  /// Single source of truth for merging resolved/refreshed channels, scoped
  /// dynamic channels, and static catalog into one priority-ordered list.
  static List<Channel> mergeCatalog({
    required List<Channel> catalog,
    List<Channel>? dynamicChannels,
    List<Channel> resolvedDynamicChannels = const <Channel>[],
    Channel? eventPlaceholder,
  }) {
    final seenIds = <String>{};
    final merged = <Channel>[];
    void addAllUnique(Iterable<Channel>? list) {
      if (list == null) return;
      for (final ch in list) {
        if (seenIds.add(ch.id)) {
          merged.add(ch);
        }
      }
    }

    addAllUnique(resolvedDynamicChannels);
    addAllUnique(dynamicChannels);
    addAllUnique(catalog);
    if (eventPlaceholder != null && seenIds.add(eventPlaceholder.id)) {
      merged.add(eventPlaceholder);
    }
    return merged;
  }

  /// True when every channel referenced by [args] is supplied locally (e.g.
  /// an inline/encrypted Live Event or an IPTV Playlist launch) so the player
  /// does not need to subscribe to the global Catalog providers.
  static bool isSelfContained(PlaybackLaunchArgs args) {
    if (args.sportEvent != null) {
      return args.sportEvent!.channels.isEmpty;
    }
    final dynamicList = args.dynamicChannels;
    if (dynamicList == null || dynamicList.isEmpty) {
      return false;
    }
    final dynamicIds = <String>{
      for (final ch in dynamicList) ch.id,
    };
    if (!dynamicIds.contains(args.channelId)) {
      return false;
    }
    final scope = args.eventChannels;
    if (scope != null && scope.isNotEmpty) {
      for (final id in scope) {
        if (!dynamicIds.contains(id)) return false;
      }
      return true;
    }
    return args.forceFullscreen;
  }

  /// Resolves adjacent channels from an already-merged channel list to avoid
  /// re-running [mergeCatalog] on every lookup.
  static List<Channel> resolveRelatedFromMerged({
    required List<Channel> mergedChannels,
    List<String>? eventChannels,
    String? category,
  }) {
    if (eventChannels != null) {
      final byId = <String, Channel>{};
      for (final ch in mergedChannels) {
        byId.putIfAbsent(ch.id, () => ch);
      }
      return [
        for (final id in eventChannels)
          if (byId.containsKey(id)) byId[id]!,
      ];
    }

    return mergedChannels
        .where((c) => c.category == category && !c.id.contains('_server_'))
        .toList(growable: false);
  }

  /// Single source of truth for resolving adjacent channels in the player's
  /// prev/next buttons, side channel panel, and fullscreen top chip strip.
  static List<Channel> resolveRelatedChannels({
    required List<Channel> catalog,
    List<String>? eventChannels,
    List<Channel>? dynamicChannels,
    List<Channel> resolvedDynamicChannels = const <Channel>[],
    String? category,
  }) {
    final all = mergeCatalog(
      catalog: catalog,
      dynamicChannels: dynamicChannels,
      resolvedDynamicChannels: resolvedDynamicChannels,
    );
    return resolveRelatedFromMerged(
      mergedChannels: all,
      eventChannels: eventChannels,
      category: category,
    );
  }

  /// Builds typed launch arguments for a TV or M3U channel across every screen.
  PlaybackLaunchArgs buildChannelLaunch(
    Channel channel, {
    List<Channel>? scope,
    bool forceFullscreen = false,
  }) {
    final scopeIds = (scope != null && scope.length > 1)
        ? scope.map((c) => c.id).toList(growable: false)
        : null;

    // 1. Direct DB multi-server expansion (active only when >= 2 servers exist)
    final expanded = expandAndSortPlayableServers(channel, sharedPlaybackCircuitBreaker);
    if (expanded.length > 1) {
      return PlaybackLaunchArgs(
        channelId: channel.id,
        eventChannels: scopeIds,
        dynamicChannels: expanded,
        forceFullscreen: forceFullscreen,
      );
    }

    // 2. Direct single-stream channel
    if (!isEncryptedManifestUrl(channel.streamUrl)) {
      return PlaybackLaunchArgs(
        channelId: channel.id,
        eventChannels: scopeIds,
        forceFullscreen: forceFullscreen,
      );
    }

    // 3. Cached PlayZ encrypted manifest
    final cached = resolver.getCachedChannelStreams(channel);
    if (cached != null && cached.isNotEmpty) {
      final sortedCached = sortServersByHealth(
        List<Channel>.from(cached),
        sharedPlaybackCircuitBreaker,
      );
      return PlaybackLaunchArgs(
        channelId: channel.id,
        eventChannels: scopeIds,
        dynamicChannels: sortedCached,
        forceFullscreen: forceFullscreen,
      );
    }

    return PlaybackLaunchArgs(
      channelId: channel.id,
      eventChannels: scopeIds,
      forceFullscreen: forceFullscreen,
    );
  }

  /// Builds typed launch arguments for a live sports event, or `null` when
  /// neither event channels nor encrypted manifest links exist yet.
  PlaybackLaunchArgs? buildEventLaunch(
    SportEvent event, {
    int initialServerIndex = 0,
  }) {
    if (event.channels.isNotEmpty) {
      // Sort pre-defined event channels by health
      final sortedChannels = sortServersByHealth(
        List<Channel>.from(event.channels),
        sharedPlaybackCircuitBreaker,
      );
      final safeIdx = initialServerIndex.clamp(0, sortedChannels.length - 1);
      return PlaybackLaunchArgs(
        channelId: sortedChannels[safeIdx].id,
        eventChannels: sortedChannels.map((c) => c.id).toList(growable: false),
        dynamicChannels: sortedChannels,
        sportEvent: event,
        forceFullscreen: true,
        initialServerIndex: safeIdx,
      );
    }

    final linksPath = event.links;
    if (linksPath != null && linksPath.isNotEmpty) {
      final cached = resolver.getCachedEventStreams(event);
      if (cached != null && cached.isNotEmpty) {
        // Sort cached streams by health
        final sortedCached = sortServersByHealth(
          List<Channel>.from(cached),
          sharedPlaybackCircuitBreaker,
        );
        final safeIdx = initialServerIndex.clamp(0, sortedCached.length - 1);
        return PlaybackLaunchArgs(
          channelId: sortedCached[safeIdx].id,
          eventChannels: sortedCached.map((c) => c.id).toList(growable: false),
          dynamicChannels: sortedCached,
          sportEvent: event,
          forceFullscreen: true,
          initialServerIndex: safeIdx,
        );
      }

      return PlaybackLaunchArgs(
        channelId: 'live_${event.id.replaceAll('/', '_')}_0',
        sportEvent: event,
        forceFullscreen: true,
        initialServerIndex: initialServerIndex,
      );
    }

    return null;
  }

  /// Resolves lazy IPTV Stalker/ClearKey endpoints, bounds adjacent channel
  /// scope for large playlists, and returns typed launch args marked with
  /// `isIptvSession: true`.
  Future<PlaybackLaunchArgs> prepareIptvLaunch(
    Channel channel, {
    required List<Channel> scopeChannels,
    int maxScope = 300,
    int halfWindow = 150,
  }) async {
    final bounded = IptvChannelCatalogIndex.boundedPlaybackScope(
      scopeChannels,
      channel,
      maxScope: maxScope,
      halfWindow: halfWindow,
    );

    final resolved = needsIptvResolution(channel)
        ? await resolver.resolveIptvChannel(channel)
        : channel;

    final updatedScope = <Channel>[
      for (final c in bounded) (c.id == resolved.id) ? resolved : c,
    ];
    if (!updatedScope.any((c) => c.id == resolved.id)) {
      updatedScope.insert(0, resolved);
    }

    return PlaybackLaunchArgs(
      channelId: resolved.id,
      eventChannels: updatedScope.map((c) => c.id).toList(growable: false),
      dynamicChannels: updatedScope,
      forceFullscreen: true,
      isIptvSession: true,
    );
  }

  /// Computes initial session state upon opening `PlayerScreen`.
  PlaybackSessionState createInitialState(PlaybackLaunchArgs args) {
    final dynamicList = args.dynamicChannels;
    final hasDistinctPlaylistChannels = dynamicList != null &&
        dynamicList.isNotEmpty &&
        args.eventChannels != null &&
        dynamicList.any((c) => c.id == args.channelId && !c.id.contains('_server_'));

    if (dynamicList != null && dynamicList.isNotEmpty && !hasDistinctPlaylistChannels) {
      final safeIdx = args.initialServerIndex.clamp(0, dynamicList.length - 1);
      return PlaybackSessionState(
        currentChannelId: dynamicList[safeIdx].id,
        servers: List<Channel>.from(dynamicList),
        activeServerIndex: safeIdx,
        activeEventChannels: args.eventChannels,
      );
    }

    if (args.sportEvent != null) {
      return PlaybackSessionState(
        currentChannelId: args.channelId,
        activeServerIndex: args.initialServerIndex,
        activeEventChannels: args.eventChannels,
        isResolving: true,
      );
    }

    return PlaybackSessionState(
      currentChannelId: args.channelId,
      activeEventChannels: args.eventChannels,
    );
  }

  /// Resolves channel selection, server expansion, lazy IPTV Stalker/ClearKey
  /// channels, and lazy encrypted PlayZ streams.
  Future<PlaybackSessionState> selectChannel(
    PlaybackSessionState current,
    String id,
    List<Channel> allChannels,
  ) async {
    Channel? candidate;
    for (final c in allChannels) {
      if (c.id == id) {
        candidate = c;
        break;
      }
    }

    if (candidate != null) {
      final servers = expandPlayableServers(candidate);
      if (servers.isNotEmpty) {
        return current.copyWith(
          currentChannelId: candidate.id,
          servers: servers,
          activeServerIndex: 0,
          isResolving: false,
          resolutionFailed: false,
        );
      }

      if (needsIptvResolution(candidate)) {
        try {
          final resolved = await resolver.resolveIptvChannel(candidate);
          final updatedDynamic = <Channel>[
            resolved,
            for (final c in current.resolvedDynamicChannels)
              if (c.id != resolved.id) c,
          ];
          return current.copyWith(
            currentChannelId: resolved.id,
            servers: const <Channel>[],
            activeServerIndex: 0,
            resolvedDynamicChannels: updatedDynamic,
            isResolving: false,
            resolutionFailed: false,
          );
        } catch (_) {
          return current.copyWith(
            currentChannelId: id,
            servers: const <Channel>[],
            activeServerIndex: 0,
            isResolving: false,
            resolutionFailed: true,
          );
        }
      }

      if (isEncryptedManifestUrl(candidate.streamUrl)) {
        try {
          final streams = await resolver.resolveEncryptedChannel(candidate);
          if (streams.isNotEmpty) {
            final prefix = '${candidate.id}_';
            final mergedDynamic = [
              ...current.resolvedDynamicChannels.where((c) => !c.id.startsWith(prefix)),
              ...streams,
            ];
            return current.copyWith(
              currentChannelId: candidate.id,
              servers: streams,
              activeServerIndex: 0,
              resolvedDynamicChannels: mergedDynamic,
              isResolving: false,
              resolutionFailed: false,
            );
          }
        } catch (_) {}

        return current.copyWith(
          currentChannelId: id,
          isResolving: false,
          resolutionFailed: true,
        );
      }
    }

    return current.copyWith(
      currentChannelId: id,
      servers: const <Channel>[],
      activeServerIndex: 0,
      isResolving: false,
      resolutionFailed: false,
    );
  }

  /// Merges a freshly recovered IPTV [freshChannel] and its bounded
  /// [ownerScope] into [current] in `O(N)` time, updating `activeEventChannels`
  /// when an M3U index-based channel ID shifted across syncs.
  static PlaybackSessionState applyRefreshedIptvChannel(
    PlaybackSessionState current, {
    required Channel failedChannel,
    required Channel freshChannel,
    required List<Channel> ownerScope,
    List<String>? fallbackEventChannels,
  }) {
    final ownerIds = <String>{
      freshChannel.id,
      failedChannel.id,
      for (final c in ownerScope) c.id,
    };

    final updatedResolved = <Channel>[
      freshChannel,
      for (final c in ownerScope)
        if (c.id != freshChannel.id) c,
      for (final c in current.resolvedDynamicChannels)
        if (!ownerIds.contains(c.id)) c,
    ];

    final existingScopeIds = current.activeEventChannels ?? fallbackEventChannels;
    List<String>? nextEventChannels = existingScopeIds;
    if (existingScopeIds != null) {
      if (failedChannel.id != freshChannel.id) {
        final mapped = <String>[];
        final seen = <String>{};
        var replaced = false;
        for (final id in existingScopeIds) {
          final nextId = id == failedChannel.id ? freshChannel.id : id;
          if (id == failedChannel.id) replaced = true;
          if (seen.add(nextId)) mapped.add(nextId);
        }
        if (!replaced && seen.add(freshChannel.id)) {
          mapped.insert(0, freshChannel.id);
        }
        nextEventChannels = mapped;
      } else if (!existingScopeIds.contains(freshChannel.id)) {
        nextEventChannels = [freshChannel.id, ...existingScopeIds];
      }
    }

    return current.copyWith(
      currentChannelId:
          current.currentChannelId == failedChannel.id ? freshChannel.id : null,
      resolvedDynamicChannels: updatedResolved,
      activeEventChannels: nextEventChannels,
      servers: const <Channel>[],
      activeServerIndex: 0,
      isResolving: false,
      resolutionFailed: false,
    );
  }

  /// Resolves live sports event streams into dynamic server channels.
  Future<PlaybackSessionState> resolveSportEvent(
    PlaybackSessionState current,
    SportEvent event,
  ) async {
    final linksPath = event.links;
    if (linksPath == null || linksPath.isEmpty) {
      return current.copyWith(
        isResolving: false,
        resolutionFailed: true,
      );
    }

    try {
      final streams = await resolver.resolveSportEvent(event);
      if (streams.isNotEmpty) {
        // Sort resolved streams by circuit breaker health
        final sortedStreams = sortServersByHealth(
          List<Channel>.from(streams),
          sharedPlaybackCircuitBreaker,
        );
        final safeIdx = current.activeServerIndex.clamp(0, sortedStreams.length - 1);
        final prefix = 'live_${event.id.replaceAll('/', '_')}';
        final mergedDynamic = [
          ...current.resolvedDynamicChannels.where((c) => !c.id.startsWith(prefix)),
          ...sortedStreams,
        ];
        return PlaybackSessionState(
          currentChannelId: sortedStreams[safeIdx].id,
          servers: sortedStreams,
          activeServerIndex: safeIdx,
          resolvedDynamicChannels: mergedDynamic,
          isResolving: false,
          resolutionFailed: false,
        );
      }
    } catch (_) {}

    return current.copyWith(
      isResolving: false,
      resolutionFailed: true,
    );
  }

  /// Silently refreshes streams for an active [SportEvent] without interrupting
  /// the currently playing channel, keeping the server switcher live.
  Future<PlaybackSessionState?> refreshSportEventStreams(
    PlaybackSessionState current,
    SportEvent event,
  ) async {
    final linksPath = event.links;
    if (linksPath == null || linksPath.isEmpty) return null;

    try {
      final streams = await resolver.resolveSportEvent(
        event,
        forceRefresh: true,
      );
      if (streams.isEmpty) return null;

      // Sort refreshed streams by circuit breaker health
      final sortedStreams = sortServersByHealth(
        List<Channel>.from(streams),
        sharedPlaybackCircuitBreaker,
      );

      final currentUrl = (current.activeServerIndex >= 0 &&
              current.activeServerIndex < current.servers.length)
          ? current.servers[current.activeServerIndex].streamUrl
          : null;
      final matchedIdx = currentUrl == null
          ? -1
          : sortedStreams.indexWhere((s) => s.streamUrl == currentUrl);
      final nextIndex = matchedIdx >= 0
          ? matchedIdx
          : (current.activeServerIndex < sortedStreams.length
              ? current.activeServerIndex
              : 0);

      final prefix = 'live_${event.id.replaceAll('/', '_')}';
      final mergedDynamic = [
        ...current.resolvedDynamicChannels.where((c) => !c.id.startsWith(prefix)),
        ...sortedStreams,
      ];

      return current.copyWith(
        servers: sortedStreams,
        activeServerIndex: nextIndex,
        resolvedDynamicChannels: mergedDynamic,
      );
    } catch (_) {
      return null;
    }
  }
}
