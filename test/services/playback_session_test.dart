import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/models/drm_config.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/models/stream_server.dart';
import 'package:goplay/services/playback/playback_session.dart';
import 'package:goplay/services/playback/stream_resolver.dart';

class _FakeStreamResolver implements StreamResolver {
  List<Channel>? cachedChannelStreams;
  List<Channel> resolvedChannelStreams = const [];
  bool throwOnChannelResolve = false;

  List<Channel>? cachedEventStreams;
  List<Channel> resolvedEventStreams = const [];
  bool throwOnEventResolve = false;

  Channel? resolvedIptv;
  bool throwOnIptvResolve = false;
  int iptvResolveCalls = 0;

  @override
  List<Channel>? getCachedChannelStreams(Channel channel) => cachedChannelStreams;

  @override
  Future<List<Channel>> resolveEncryptedChannel(Channel channel) async {
    if (throwOnChannelResolve) throw Exception('resolve failed');
    return resolvedChannelStreams;
  }

  @override
  List<Channel>? getCachedEventStreams(SportEvent event) => cachedEventStreams;

  @override
  Future<List<Channel>> resolveSportEvent(
    SportEvent event, {
    bool forceRefresh = false,
  }) async {
    if (throwOnEventResolve) throw Exception('event failed');
    return resolvedEventStreams;
  }

  @override
  Future<Channel> resolveIptvChannel(Channel channel) async {
    iptvResolveCalls++;
    if (throwOnIptvResolve) throw Exception('iptv resolve failed');
    return resolvedIptv ?? channel;
  }
}

void main() {
  group('PlaybackSessionCoordinator', () {
    test('buildChannelLaunch expands active non-encrypted StreamServers when multiple exist', () {
      final ch = Channel(
        id: 'sony_ten',
        name: 'Sony Ten 1',
        category: 'sports',
        streamUrl: 'https://primary.test/stream.m3u8',
        streamServers: const [
          StreamServer(id: 's1', channelId: 'sony_ten', name: 'HD 1', streamUrl: 'https://cdn1.test/1.m3u8', active: true),
          StreamServer(id: 's2', channelId: 'sony_ten', name: 'HD 2', streamUrl: 'https://cdn2.test/2.m3u8', active: true),
          StreamServer(id: 's3', channelId: 'sony_ten', name: 'Encrypted', streamUrl: 'pro/foo.txt', active: true),
          StreamServer(id: 's4', channelId: 'sony_ten', name: 'Off', streamUrl: 'https://off.test/4.m3u8', active: false),
        ],
      );

      const coordinator = PlaybackSessionCoordinator();
      final args = coordinator.buildChannelLaunch(ch, scope: [ch]);

      expect(args.routeLocation, '/player/sony_ten');
      expect(args.dynamicChannels, hasLength(2));
      expect(args.dynamicChannels!.map((s) => s.streamUrl), [
        'https://cdn1.test/1.m3u8',
        'https://cdn2.test/2.m3u8',
      ]);
      expect(args.eventChannels, isNull); // scope length < 2
    });

    test('selectChannel resolves encrypted manifests through StreamResolver seam', () async {
      final fakeResolver = _FakeStreamResolver()
        ..resolvedChannelStreams = [
          Channel(
            id: 'enc_ch_srv_1',
            name: 'Server 1',
            streamUrl: 'https://resolved.test/1.m3u8',
          ),
        ];

      final coordinator = PlaybackSessionCoordinator(resolver: fakeResolver);
      final catalog = [
        Channel(id: 'enc_ch', name: 'Encrypted Ch', streamUrl: 'pro/secret.txt'),
      ];

      final initial = coordinator.createInitialState(
        const PlaybackLaunchArgs(channelId: 'enc_ch'),
      );
      final next = await coordinator.selectChannel(initial, 'enc_ch', catalog);

      expect(next.currentChannelId, 'enc_ch');
      expect(next.servers, hasLength(1));
      expect(next.activePlayableChannel(catalog.first).streamUrl, 'https://resolved.test/1.m3u8');
      expect(next.resolutionFailed, isFalse);

      // Failure path
      fakeResolver.throwOnChannelResolve = true;
      final failed = await coordinator.selectChannel(initial, 'enc_ch', catalog);
      expect(failed.resolutionFailed, isTrue);
      expect(failed.isResolving, isFalse);
    });

    test('resolveSportEvent transitions to resolved stream and handles missing links', () async {
      final fakeResolver = _FakeStreamResolver()
        ..resolvedEventStreams = [
          Channel(
            id: 'live_ev1_0',
            name: 'Live Feed 1',
            streamUrl: 'https://match.test/live.m3u8',
          ),
        ];
      final coordinator = PlaybackSessionCoordinator(resolver: fakeResolver);

      final eventWithLinks = SportEvent(
        id: 'ev1',
        sport: 'Cricket',
        league: 'ICC',
        homeTeam: const Team(name: 'Team A'),
        awayTeam: const Team(name: 'Team B'),
        startTime: DateTime.utc(2026, 11, 27, 12, 0),
        status: 'live',
        channels: const [],
        linkNames: const [],
        links: 'pro/match.txt',
      );

      final launch = coordinator.buildEventLaunch(eventWithLinks);
      expect(launch, isNotNull);
      final initState = coordinator.createInitialState(launch!);
      expect(initState.isResolving, isTrue);

      final resolved = await coordinator.resolveSportEvent(initState, eventWithLinks);
      expect(resolved.isResolving, isFalse);
      expect(resolved.resolutionFailed, isFalse);
      expect(resolved.servers.single.streamUrl, 'https://match.test/live.m3u8');
    });

    test('resolveRelatedChannels preserves event scope and excludes synthetic _server_ entries by default', () {
      final catalog = [
        Channel(id: 'c1', name: 'C1', category: 'sports', streamUrl: 'https://1.m3u8'),
        Channel(id: 'c1_server_1', name: 'S1', category: 'sports', streamUrl: 'https://1a.m3u8'),
        Channel(id: 'c2', name: 'C2', category: 'news', streamUrl: 'https://2.m3u8'),
      ];

      final byCategory = PlaybackSessionCoordinator.resolveRelatedChannels(
        catalog: catalog,
        category: 'sports',
      );
      expect(byCategory.map((c) => c.id), ['c1']);

      final byScope = PlaybackSessionCoordinator.resolveRelatedChannels(
        catalog: catalog,
        eventChannels: ['c2', 'c1'],
        category: 'sports',
      );
      expect(byScope.map((c) => c.id), ['c2', 'c1']);
    });

    test('prepareIptvLaunch uses StreamResolver for lazy Stalker/ClearKey and URL-encodes ID', () async {
      final rawIptv = Channel(
        id: 'iptv:stalker/42',
        name: 'Stalker 42',
        streamUrl: 'http://portal/server/load.php?action=create_link&cmd=123',
        drm: const DrmConfig(type: DrmType.clearkey, licenseUrl: 'https://keys.test/ck'),
      );
      final resolvedIptv = Channel(
        id: 'iptv:stalker/42',
        name: 'Stalker 42',
        streamUrl: 'https://cdn.test/resolved.m3u8',
      );

      final fakeResolver = _FakeStreamResolver()..resolvedIptv = resolvedIptv;
      final coordinator = PlaybackSessionCoordinator(resolver: fakeResolver);

      expect(PlaybackSessionCoordinator.needsIptvResolution(rawIptv), isTrue);

      final launch = await coordinator.prepareIptvLaunch(
        rawIptv,
        scopeChannels: [rawIptv],
      );
      expect(launch.routeLocation, '/player/iptv%3Astalker%2F42');
      expect(launch.isIptvSession, isTrue);
      expect(launch.dynamicChannels!.single.streamUrl, 'https://cdn.test/resolved.m3u8');
    });

    test('prepareIptvLaunch bounds oversized scopes to 300 adjacent channels centered on target', () async {
      final scope = List.generate(
        1000,
        (i) => Channel(
          id: 'pl_c_$i',
          name: 'Channel $i',
          streamUrl: 'https://cdn.test/$i.m3u8',
        ),
      );
      final target = scope[500];
      final coordinator = PlaybackSessionCoordinator(resolver: _FakeStreamResolver());

      final launch = await coordinator.prepareIptvLaunch(
        target,
        scopeChannels: scope,
      );

      expect(launch.isIptvSession, isTrue);
      expect(launch.dynamicChannels!.length, 300);
      expect(launch.eventChannels!.length, 300);
      expect(launch.dynamicChannels!.first.id, 'pl_c_350');
      expect(launch.dynamicChannels!.last.id, 'pl_c_649');
      expect(launch.dynamicChannels!.any((c) => c.id == 'pl_c_500'), isTrue);
    });

    test('selectChannel resolves lazy Stalker and remote ClearKey IPTV channels on zapping', () async {
      final stalkerCh = Channel(
        id: 'pl_stalker_9',
        name: 'Stalker Sports',
        streamUrl:
            'http://portal.test?action=create_link&stalker_mac=00%3A1A&stalker_token=tok&cmd=ffrt%20http%3A%2F%2Flocalhost%2Fch%2F9',
      );
      final resolvedCh = Channel(
        id: 'pl_stalker_9',
        name: 'Stalker Sports',
        streamUrl: 'https://edge.test/live/9.m3u8',
      );

      final fakeResolver = _FakeStreamResolver()..resolvedIptv = resolvedCh;
      final coordinator = PlaybackSessionCoordinator(resolver: fakeResolver);

      final initial = const PlaybackSessionState(currentChannelId: 'pl_stalker_1');
      final next = await coordinator.selectChannel(
        initial,
        stalkerCh.id,
        [stalkerCh],
      );

      expect(fakeResolver.iptvResolveCalls, 1);
      expect(next.currentChannelId, 'pl_stalker_9');
      expect(next.resolutionFailed, isFalse);
      expect(
        next.resolvedDynamicChannels.first.streamUrl,
        'https://edge.test/live/9.m3u8',
      );

      // Failure path surfaces resolutionFailed cleanly
      fakeResolver.throwOnIptvResolve = true;
      final failed = await coordinator.selectChannel(
        initial,
        stalkerCh.id,
        [stalkerCh],
      );
      expect(failed.resolutionFailed, isTrue);
    });

    test('applyRefreshedIptvChannel swaps shifted M3U IDs in activeEventChannels in O(N)', () {
      final failed = Channel(
        id: 'pl_c_espn_1',
        name: 'ESPN HD',
        streamUrl: 'https://old.test/espn.m3u8',
      );
      final fresh = Channel(
        id: 'pl_c_espn_2',
        name: 'ESPN HD',
        streamUrl: 'https://fresh.test/espn.m3u8',
      );
      final sibling = Channel(
        id: 'pl_c_bbc_3',
        name: 'BBC News',
        streamUrl: 'https://fresh.test/bbc.m3u8',
      );

      const initial = PlaybackSessionState(
        currentChannelId: 'pl_c_espn_1',
        activeEventChannels: ['pl_c_espn_1', 'pl_c_bbc_2'],
      );

      final updated = PlaybackSessionCoordinator.applyRefreshedIptvChannel(
        initial,
        failedChannel: failed,
        freshChannel: fresh,
        ownerScope: [fresh, sibling],
      );

      expect(updated.currentChannelId, 'pl_c_espn_2');
      expect(updated.activeEventChannels, ['pl_c_espn_2', 'pl_c_bbc_2']);
      expect(updated.resolvedDynamicChannels.first.streamUrl, 'https://fresh.test/espn.m3u8');
    });

    test('refreshSportEventStreams updates servers while keeping active stream selected', () async {
      final event = SportEvent(
        id: 'ev_live',
        sport: 'Football',
        league: 'EPL',
        homeTeam: const Team(name: 'Man Utd'),
        awayTeam: const Team(name: 'Brentford'),
        startTime: DateTime.utc(2026, 11, 28, 15, 0),
        status: 'live',
        links: 'pro/epl.txt',
      );

      final s1 = Channel(
        id: 'live_ev_live_0',
        name: 'Server 1',
        streamUrl: 'https://cdn.test/s1.m3u8',
      );
      final s2 = Channel(
        id: 'live_ev_live_1',
        name: 'Server 2',
        streamUrl: 'https://cdn.test/s2.m3u8',
      );
      final s3New = Channel(
        id: 'live_ev_live_2',
        name: 'Server 3 FHD',
        streamUrl: 'https://cdn.test/s3.m3u8',
      );

      final fakeResolver = _FakeStreamResolver()..resolvedEventStreams = [s1, s2];
      final coordinator = PlaybackSessionCoordinator(resolver: fakeResolver);

      final initial = PlaybackSessionState(
        currentChannelId: s2.id,
        servers: [s1, s2],
        activeServerIndex: 1,
        resolvedDynamicChannels: [s1, s2],
      );

      // Update streams: s2 moved to index 0, s3New added
      fakeResolver.resolvedEventStreams = [s2, s1, s3New];
      final refreshed = await coordinator.refreshSportEventStreams(initial, event);

      expect(refreshed, isNotNull);
      expect(refreshed!.servers.length, 3);
      expect(refreshed.activeServerIndex, 0);
      expect(refreshed.servers[refreshed.activeServerIndex].streamUrl,
          'https://cdn.test/s2.m3u8');
    });

    test('isSelfContained distinguishes IPTV and inline Live Events from Catalog channels', () {
      final iptv1 = Channel(
        id: 'iptv_1',
        name: 'IPTV One',
        streamUrl: 'https://iptv.test/1.m3u8',
      );
      final iptv2 = Channel(
        id: 'iptv_2',
        name: 'IPTV Two',
        streamUrl: 'https://iptv.test/2.m3u8',
      );

      // IPTV Playlist launch: all scope IDs exist in dynamicChannels
      expect(
        PlaybackSessionCoordinator.isSelfContained(
          PlaybackLaunchArgs(
            channelId: 'iptv_1',
            eventChannels: const ['iptv_1', 'iptv_2'],
            dynamicChannels: [iptv1, iptv2],
            forceFullscreen: true,
          ),
        ),
        isTrue,
      );

      // Inline/encrypted Live Event (no curated Catalog channel IDs)
      final inlineEvent = SportEvent(
        id: 'ev_inline',
        sport: 'Cricket',
        league: 'T20',
        homeTeam: const Team(name: 'A'),
        awayTeam: const Team(name: 'B'),
        startTime: DateTime.utc(2026, 12, 6, 14, 0),
        status: 'live',
        links: 'inline://ev_inline',
      );
      expect(
        PlaybackSessionCoordinator.isSelfContained(
          PlaybackLaunchArgs(
            channelId: 'live_ev_inline_0',
            sportEvent: inlineEvent,
            forceFullscreen: true,
          ),
        ),
        isTrue,
      );

      // Channel-mapped Live Event (references curated Catalog channel IDs)
      final catalogEvent = SportEvent(
        id: 'ev_cat',
        sport: 'Football',
        league: 'UCL',
        homeTeam: const Team(name: 'C'),
        awayTeam: const Team(name: 'D'),
        startTime: DateTime.utc(2026, 12, 6, 19, 0),
        status: 'live',
        channels: const ['cat_ch_1'],
      );
      expect(
        PlaybackSessionCoordinator.isSelfContained(
          PlaybackLaunchArgs(
            channelId: 'cat_ch_1',
            eventChannels: const ['cat_ch_1'],
            sportEvent: catalogEvent,
            forceFullscreen: true,
          ),
        ),
        isFalse,
      );

      // Curated Catalog channel with expanded multi-server dynamicChannels
      final server0 = Channel(
        id: 'ch_1_server_0',
        name: 'Server 1',
        streamUrl: 'https://cdn.test/s0.m3u8',
      );
      expect(
        PlaybackSessionCoordinator.isSelfContained(
          PlaybackLaunchArgs(
            channelId: 'ch_1',
            eventChannels: const ['ch_1', 'ch_2'],
            dynamicChannels: [server0],
          ),
        ),
        isFalse,
      );
    });
  });
}
