import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/core/constants.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/models/drm_config.dart';
import 'package:goplay/models/iptv_playlist.dart';
import 'package:goplay/services/iptv/iptv_catalog_index.dart';
import 'package:goplay/services/iptv/iptv_epg_index.dart';
import 'package:goplay/services/iptv/iptv_repository.dart';
import 'package:goplay/services/iptv/iptv_source_draft.dart';
import 'package:goplay/services/iptv/iptv_source_engine.dart';
import 'package:goplay/services/iptv/iptv_storage_adapter.dart';
import 'package:goplay/services/iptv/playlist_parser.dart';
import 'package:goplay/services/iptv/stream_url_parser.dart';
import 'package:hive/hive.dart';

typedef _MockHttpHandler = Future<IptvHttpResponse> Function(
  String method,
  String url,
  Map<String, String>? headers,
  bool asBytes,
);

class _MockIptvTransport implements IptvTransport {
  _MockIptvTransport({
    _MockHttpHandler? onRequest,
    Map<String, String>? localFiles,
  })  : _onRequest = onRequest,
        _localFiles = localFiles ?? <String, String>{};

  final _MockHttpHandler? _onRequest;
  final Map<String, String> _localFiles;
  final List<({String method, String url, Map<String, String>? headers})>
      requests = [];

  @override
  Future<IptvHttpResponse> request(
    String method,
    String url, {
    Map<String, String>? headers,
    bool asBytes = false,
    Duration? timeout,
  }) async {
    requests.add((method: method, url: url, headers: headers));
    final handler = _onRequest;
    if (handler != null) {
      return handler(method, url, headers, asBytes);
    }
    return const IptvHttpResponse(statusCode: 404, text: '');
  }

  @override
  Future<String?> probeContentType(
    String url, {
    Map<String, String>? headers,
  }) async =>
      'application/vnd.apple.mpegurl';

  @override
  Future<bool> localFileExists(String path) async =>
      _localFiles.containsKey(path);

  @override
  Future<String> readLocalFile(String path) async => _localFiles[path] ?? '';
}

void main() {
  group('StreamUrlParser & DrmConfig', () {
    test('parsePipeHeaders preserves percent-encoded CDN tokens and Stalker queries', () {
      const signedUrl =
          'https://cdn.example.com/live/out.m3u8?sig=abc%2Fdef%2B123%3D%3D&exp=999%26x%3D1';
      final parsed = StreamUrlParser.parsePipeHeaders(
        '$signedUrl|User-Agent=ExoPlayer%2F2.19&Referer=https%3A%2F%2Fapp.test%2F',
      );
      expect(parsed.url, signedUrl);
      expect(parsed.headers['User-Agent'], 'ExoPlayer/2.19');
      expect(parsed.headers['Referer'], 'https://app.test/');

      // Survives Channel.toJson -> Channel.fromJson round-trip intact
      final ch = Channel(
        id: 'pl_stalker_1',
        name: 'Stalker 1',
        streamUrl:
            'http://portal.test?action=create_link&stalker_mac=00%3A1A%3A79%3A00%3A11%3A22&cmd=ffmpeg%20http%3A%2F%2Flocalhost%2Fch%2F1',
      );
      final roundTrip = Channel.fromJson(ch.toJson());
      expect(roundTrip.streamUrl, ch.streamUrl);
    });

    test('parseClearKeys honors explicit hex vs base64 keyEncoding', () {
      // 16-byte all-0xAB hex string vs base64
      const hexKid = '00112233445566778899aabbccddeeff';
      const hexKey = 'ffeeddccbbaa99887766554433221100';
      final b64Kid = base64Url
          .encode(List<int>.generate(16, (i) => i))
          .replaceAll('=', '');
      final b64Key = base64Url
          .encode(List<int>.generate(16, (i) => 255 - i))
          .replaceAll('=', '');

      // Explicit hex rejects non-hex base64
      expect(
        DrmConfig.parseClearKeys('$b64Kid:$b64Key', keyEncoding: 'hex'),
        isEmpty,
      );
      expect(
        DrmConfig.parseClearKeys('$hexKid:$hexKey', keyEncoding: 'hex'),
        {hexKid: hexKey},
      );

      // Explicit base64 decodes base64 even when string looks hex-like
      final b64OnlyHexChars = 'abcdef0123456789abcdef01'; // 24 valid base64 chars (18 bytes)
      final decodedAsBase64 = DrmConfig.parseClearKeys(
        '$b64OnlyHexChars:$b64OnlyHexChars',
        keyEncoding: 'base64',
      );
      expect(decodedAsBase64.keys.single.length, 36); // 18 bytes -> 36 hex chars

      // PlayReady scheme helper
      final pr = StreamUrlParser.buildDrmFromKodiProps(
        licenseType: 'com.microsoft.playready',
        licenseKey: 'https://pr.example.com/rightsmanager.asmx',
      );
      expect(pr, isNotNull);
      expect(pr!.isPlayReady, isTrue);
      expect(pr.licenseUrl, 'https://pr.example.com/rightsmanager.asmx');
    });
  });

  group('M3U, JSON & XMLTV parsers (lossless export + gzip window)', () {
    test('preserves commas in #EXTINF names, non-DRM manifest_type, stream_headers & lossless export', () {
      const m3u = '''
#EXTM3U url-tvg="https://epg.example.com/guide.xml.gz"
#EXTINF:-1 tvg-id="bbc.uk" tvg-logo="https://img/bbc.png" group-title="News, UK",BBC News, Live HD
#KODIPROP:inputstream.adaptive.manifest_type=dash
#KODIPROP:inputstream.adaptive.stream_headers=X-Token=abc123
#EXTVLCOPT:http-user-agent=GoPlayBot/2
#EXTHTTP:{"X-Custom":"val1"}
https://stream.example.com/bbc.mpd
#EXTINF:-1 tvg-id="drm.1" group-title="Movies",DRM Movie
#KODIPROP:inputstream.adaptive.license_type=clearkey
#KODIPROP:inputstream.adaptive.license_key=00112233445566778899aabbccddeeff:ffeeddccbbaa99887766554433221100
#KODIPROP:inputstream.adaptive.manifest_type=mpd
https://stream.example.com/drm.mpd
#EXTINF:-1 group-title="UDP",Multicast Feed
udp://239.0.0.1:1234
''';

      final parsed = parseM3uOrJsonContent(m3u, 'pl1');
      expect(parsed.detectedEpgUrl, 'https://epg.example.com/guide.xml.gz');
      expect(parsed.channels, hasLength(3));

      final bbc = parsed.channels[0];
      expect(bbc.name, 'BBC News, Live HD');
      expect(bbc.category, 'News, UK');
      expect(bbc.headers['X-Manifest-Type'], 'dash');
      expect(bbc.headers['X-Token'], 'abc123');
      expect(bbc.headers['User-Agent'], 'GoPlayBot/2');
      expect(bbc.headers['X-Custom'], 'val1');

      final drmCh = parsed.channels[1];
      expect(drmCh.drm?.isClearKey, isTrue);
      expect(drmCh.drm?.manifestType, 'mpd');

      expect(parsed.channels[2].streamUrl, 'udp://239.0.0.1:1234');

      // Lossless export round-trip
      final playlist = IptvPlaylist(
        id: 'pl1',
        name: 'Pack',
        sourceType: IptvSourceType.m3uUrl,
        url: 'https://example.com/list.m3u',
        epgUrl: parsed.detectedEpgUrl,
        addedAt: DateTime(2026, 12, 1),
      );
      final exported = buildM3uExportString(
        [playlist],
        channelsByPlaylistId: {'pl1': parsed.channels},
      );
      expect(exported, contains('url-tvg="https://epg.example.com/guide.xml.gz"'));
      expect(exported, contains('#KODIPROP:inputstream.adaptive.license_type=clearkey'));
      expect(exported, contains('#EXTVLCOPT:http-user-agent=GoPlayBot/2'));
      expect(exported, contains('#EXTHTTP:'));

      final reparsed = parseM3uOrJsonContent(exported, 'pl2');
      expect(reparsed.detectedEpgUrl, 'https://epg.example.com/guide.xml.gz');
      expect(reparsed.channels[0].name, 'BBC News, Live HD');
      expect(reparsed.channels[0].headers['User-Agent'], 'GoPlayBot/2');
      expect(reparsed.channels[1].drm?.kid, '00112233445566778899aabbccddeeff');
    });

    test('isolateParseXmltvBytes decompresses gzip, shares alias lists, and prunes outside window', () {
      final now = DateTime.utc(2026, 12, 7, 12, 0);
      const xml = '''
<tv>
  <channel id="espn.us">
    <display-name>ESPN</display-name>
    <display-name>ESPN HD</display-name>
  </channel>
  <programme channel="espn.us" start="20261201000000 +0000" stop="20261201010000 +0000">
    <title>Ancient Show</title>
  </programme>
  <programme channel="espn.us" start="20261207113000 +0000" stop="20261207130000 +0000">
    <title>Live Match</title>
  </programme>
  <programme channel="espn.us" start="20261220120000 +0000" stop="20261220130000 +0000">
    <title>Far Future Show</title>
  </programme>
</tv>
''';
      final gzBytes = gzip.encode(utf8.encode(xml));
      final map = isolateParseXmltvBytes(
        XmltvParseParams(bytes: gzBytes, now: now),
      );

      expect(map['espn.us'], hasLength(1));
      expect(map['espn.us']!.single.title, 'Live Match');
      // Alias points to the exact same unmodifiable list instance (zero duplication)
      expect(identical(map['espn.us'], map['espnhd']), isTrue);
    });
  });

  group('IptvSourceEngine protocol suite (mock IptvTransport)', () {
    test('M3U URL honors 304 Not Modified and identical content hash skip', () async {
      const m3uBody = '#EXTM3U\n#EXTINF:-1,Sports 1\nhttps://cdn.test/1.m3u8\n';
      var return304 = false;

      final transport = _MockIptvTransport(
        onRequest: (method, url, headers, asBytes) async {
          if (return304 && headers?['If-None-Match'] == '"v1"') {
            return const IptvHttpResponse(statusCode: 304, text: '');
          }
          return const IptvHttpResponse(
            statusCode: 200,
            text: m3uBody,
            headers: {'etag': '"v1"'},
          );
        },
      );

      final engine = IptvSourceEngine(transport: transport, useIsolates: false);
      final pl = IptvPlaylist(
        id: 'm1',
        name: 'Pack',
        sourceType: IptvSourceType.m3uUrl,
        url: 'https://list.test/play.m3u',
        addedAt: DateTime(2026, 12, 1),
      );

      final first = await engine.fetchPlaylist(pl, forceRefresh: true);
      expect(first.notModified, isFalse);
      expect(first.etag, '"v1"');
      expect(first.channels, hasLength(1));

      // Identical content hash skips re-parse when not forced
      final cachedPl = pl.copyWith(
        etag: first.etag,
        contentHash: first.contentHash,
        channelCount: 1,
      );
      final hashSkipped =
          await engine.fetchPlaylist(cachedPl, forceRefresh: false);
      expect(hashSkipped.notModified, isTrue);

      // Explicit HTTP 304 Not Modified
      return304 = true;
      final res304 = await engine.fetchPlaylist(cachedPl, forceRefresh: false);
      expect(res304.notModified, isTrue);
    });

    test('Xtream validates auth, encodes credentials, parses parallel feeds, and resolves series lazily', () async {
      final transport = _MockIptvTransport(
        onRequest: (method, url, headers, asBytes) async {
          if (url.contains('password=wrong')) {
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode({'user_info': {'auth': 0, 'message': 'Expired'}}),
            );
          }
          if (url.contains('action=get_live_categories')) {
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode([{'category_id': '1', 'category_name': 'Sports'}]),
            );
          }
          if (url.contains('action=get_live_streams')) {
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode([
                {'stream_id': 101, 'name': 'Sky Sports', 'category_id': '1', 'epg_channel_id': 'sky.uk'},
              ]),
            );
          }
          if (url.contains('action=get_series_categories')) {
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode([{'category_id': '9', 'category_name': 'Drama'}]),
            );
          }
          if (url.contains('action=get_series') && !url.contains('get_series_info')) {
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode([
                {'series_id': 55, 'name': 'Planet Earth', 'category_id': '9'},
              ]),
            );
          }
          if (url.contains('action=get_series_info')) {
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode({
                'episodes': {
                  '1': [
                    {
                      'id': '9001',
                      'episode_num': 1,
                      'title': 'Episode 1 - Poles',
                      'container_extension': 'mkv',
                      'info': {'duration': '50m'},
                    },
                  ],
                },
              }),
            );
          }
          // Base player_api auth response
          return IptvHttpResponse(
            statusCode: 200,
            text: jsonEncode({
              'user_info': {'auth': 1, 'status': 'Active', 'exp_date': '1893456000'},
            }),
          );
        },
      );

      final engine = IptvSourceEngine(transport: transport, useIsolates: false);

      // Invalid credentials throw cleanly (no silent empty save)
      final badXtream = IptvPlaylist(
        id: 'x_bad',
        name: 'Bad',
        sourceType: IptvSourceType.xtream,
        url: 'http://xc.test:8080',
        username: 'u',
        password: 'wrong',
        addedAt: DateTime(2026, 12, 1),
      );
      await expectLater(engine.fetchPlaylist(badXtream), throwsStateError);

      // Valid credentials with special chars encoded properly
      final goodXtream = IptvPlaylist(
        id: 'x_ok',
        name: 'Good',
        sourceType: IptvSourceType.xtream,
        url: 'http://xc.test:8080/',
        username: 'user@1',
        password: 'p#s/w',
        importLive: true,
        importVod: false,
        importSeries: true,
        streamFormat: 'HLS',
        addedAt: DateTime(2026, 12, 1),
      );
      final res = await engine.fetchPlaylist(goodXtream);
      expect(res.xtreamExpiry, isNotNull);
      expect(res.channels, hasLength(2));
      expect(
        res.channels[0].streamUrl,
        'http://xc.test:8080/live/user%401/p%23s%2Fw/101.m3u8',
      );
      expect(isXtreamSeriesChannel(res.channels[1]), isTrue);

      // Lazy series episode resolution
      final seasons = await engine.fetchXtreamSeriesSeasons(
        goodXtream,
        res.channels[1],
      );
      expect(seasons, hasLength(1));
      expect(seasons.single.episodes.single.playableChannel.streamUrl,
          'http://xc.test:8080/series/user%401/p%23s%2Fw/9001.mkv');
    });

    test('Stalker normalizes /c/ URLs, sends Bearer, handles localhost cmds, refreshes expired token, never wipes with dummy channel', () async {
      var handshakeCount = 0;
      var createLinkCalls = 0;

      final transport = _MockIptvTransport(
        onRequest: (method, url, headers, asBytes) async {
          if (url.contains('action=handshake')) {
            handshakeCount++;
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode({'js': {'token': 'tok_$handshakeCount'}}),
            );
          }
          if (url.contains('action=get_genres')) {
            expect(headers?['Authorization'], 'Bearer tok_1');
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode({'js': [{'id': '5', 'title': 'News'}]}),
            );
          }
          if (url.contains('action=get_all_channels')) {
            expect(headers?['Authorization'], 'Bearer tok_1');
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode({
                'js': {
                  'data': [
                    {
                      'id': '77',
                      'name': 'Localhost Cmd Ch',
                      'cmd': 'ffrt http://localhost/ch/77',
                      'tv_genre_id': '5',
                    },
                  ],
                },
              }),
            );
          }
          if (url.contains('action=create_link')) {
            createLinkCalls++;
            if (createLinkCalls == 1) {
              // Simulate expired token on first attempt
              return const IptvHttpResponse(statusCode: 200, text: '{"js":{"cmd":""}}');
            }
            expect(headers?['Authorization'], 'Bearer tok_2');
            return IptvHttpResponse(
              statusCode: 200,
              text: jsonEncode({'js': {'cmd': 'ffrt2 https://edge.test/live/77.ts'}}),
            );
          }
          return const IptvHttpResponse(statusCode: 404, text: '');
        },
      );

      expect(
        normalizeStalkerPortalBase('http://portal.test/stalker_portal/c/'),
        'http://portal.test/stalker_portal',
      );

      final engine = IptvSourceEngine(transport: transport, useIsolates: false);
      final pl = IptvPlaylist(
        id: 'st_1',
        name: 'Portal',
        sourceType: IptvSourceType.stalker,
        url: 'http://portal.test/stalker_portal/c/',
        macAddress: '00-1a-79-aa-bb-cc',
        addedAt: DateTime(2026, 12, 1),
      );

      final fetched = await engine.fetchPlaylist(pl);
      expect(fetched.channels, hasLength(1));
      final ch = fetched.channels.single;
      expect(ch.category, 'News');
      // localhost placeholder routed through create_link (not treated as direct stream!)
      expect(ch.streamUrl, contains('action=create_link'));
      expect(ch.streamUrl, contains('portal_endpoint='));

      // Resolve refreshes expired tok_1 -> tok_2 automatically!
      final resolved = await engine.resolveChannelForPlayback(ch);
      expect(handshakeCount, 2);
      expect(createLinkCalls, 2);
      expect(resolved.streamUrl, 'https://edge.test/live/77.ts');

      // Broken portal throws StateError instead of returning fake 1-channel stub
      final brokenEngine = IptvSourceEngine(
        transport: _MockIptvTransport(),
        useIsolates: false,
      );
      await expectLater(brokenEngine.fetchPlaylist(pl), throwsStateError);
    });
  });

  group('HiveIptvStorageAdapter split migration & custom order persistence', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('goplay_iptv_hive_');
      Hive.init(tempDir.path);
    });

    tearDown(() async {
      await Hive.close();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('migrates legacy v1 blobs and settingsBox keys, and preserves custom reorder across restart', () async {
      // Seed legacy v1 data directly into Hive
      final legacyPlaylistsBox = await Hive.openBox('iptv_playlists');
      final legacySettingsBox = await Hive.openBox(AppConstants.settingsBox);

      final pA = IptvPlaylist(
        id: 'z_first',
        name: 'Z First',
        sourceType: IptvSourceType.m3uUrl,
        url: 'https://a.test/1.m3u',
        addedAt: DateTime(2026, 12, 1),
        channelCount: 1,
        channels: [
          Channel(
            id: 'z_first_c_1',
            name: 'Ch A',
            streamUrl: 'https://cdn.test/a.m3u8?sig=1%2F2%3D',
          ),
        ],
      );
      final pB = IptvPlaylist(
        id: 'a_second',
        name: 'A Second',
        sourceType: IptvSourceType.m3uUrl,
        url: 'https://b.test/2.m3u',
        addedAt: DateTime(2026, 12, 2),
        channelCount: 1,
        channels: [
          Channel(id: 'a_second_c_1', name: 'Ch B', streamUrl: 'https://cdn.test/b.m3u8'),
        ],
      );

      await legacyPlaylistsBox.put(pA.id, jsonEncode(pA.toJson()));
      await legacyPlaylistsBox.put(pB.id, jsonEncode(pB.toJson()));
      await legacySettingsBox.put(
        'iptv_global_settings_v1',
        jsonEncode(const IptvGlobalSettings(hideAllCategory: true).toJson()),
      );

      // Initialize new split adapter
      final adapter1 = HiveIptvStorageAdapter();
      final metas = await adapter1.loadPlaylistMetadatas();
      expect(metas, hasLength(2));
      // Metadata rows have NO embedded channels
      expect(metas.every((m) => m.channels.isEmpty), isTrue);
      // Legacy settingsBox key migrated & cleaned up!
      expect((await adapter1.loadGlobalSettings()).hideAllCategory, isTrue);
      expect(legacySettingsBox.containsKey('iptv_global_settings_v1'), isFalse);

      // Reorder explicitly so `z_first` comes BEFORE `a_second` (opposite of lexicographic key sort!)
      await adapter1.savePlaylistOrder(['z_first', 'a_second']);

      // Verify channels load lazily with percent-encoding intact
      final chsA = await adapter1.loadPlaylistChannels('z_first');
      expect(chsA.single.streamUrl, 'https://cdn.test/a.m3u8?sig=1%2F2%3D');

      // Simulate cold restart by closing & reopening Hive
      await Hive.close();
      Hive.init(tempDir.path);

      final adapter2 = HiveIptvStorageAdapter();
      final reloaded = await adapter2.loadPlaylistMetadatas();
      expect(reloaded.map((p) => p.id).toList(), ['z_first', 'a_second']);
      expect((await adapter2.loadGlobalSettings()).hideAllCategory, isTrue);
    });
  });

  group('IptvRepository deep interface', () {
    test('lazy channel loading, 24h cache policy, edit preservation, cascading delete, search & v2 backup', () async {
      var fetchCount = 0;
      var failNextFetch = false;

      final transport = _MockIptvTransport(
        onRequest: (method, url, headers, asBytes) async {
          fetchCount++;
          if (failNextFetch) {
            return const IptvHttpResponse(statusCode: 500, text: 'Server down');
          }
          return const IptvHttpResponse(
            statusCode: 200,
            text: '#EXTM3U\n#EXTINF:-1 group-title="Sports",Premier HD\nhttps://cdn.test/pl.m3u8\n',
          );
        },
      );

      final storage = InMemoryIptvStorageAdapter();
      final engine = IptvSourceEngine(transport: transport, useIsolates: false);
      final repo = IptvRepository(
        storage: storage,
        source: engine,
        useIsolates: false,
      );

      final draft = IptvPlaylist(
        id: 'pl_1',
        name: 'Sports Pack',
        sourceType: IptvSourceType.m3uUrl,
        url: 'https://remote.test/sports.m3u',
        addedAt: DateTime(2026, 12, 1),
      );
      final saved = await repo.addPlaylist(draft);
      expect(saved.effectiveChannelCount, 1);
      expect(fetchCount, 1);

      // Reading playlists NEVER touches lazy channel storage
      expect(storage.channelLoadCount, 0);
      await repo.getPlaylists(bypassCache: true);
      expect(storage.channelLoadCount, 0);

      // 24h cache enabled -> non-forced refresh skips HTTP!
      await repo.refreshPlaylist('pl_1', force: false, cacheEnabled: true);
      expect(fetchCount, 1);

      // Metadata-only edit skips HTTP & preserves channels
      final renamed = await repo.updatePlaylist(
        saved.copyWith(name: 'Sports Renamed'),
        resync: false,
      );
      expect(renamed.name, 'Sports Renamed');
      expect(fetchCount, 1);
      expect((await repo.getChannels('pl_1')).single.name, 'Premier HD');

      // Failed resync edit throws AND preserves cached channels
      failNextFetch = true;
      await expectLater(
        repo.updatePlaylist(
          renamed.copyWith(url: 'https://remote.test/broken.m3u'),
          resync: true,
        ),
        throwsStateError,
      );
      expect((await repo.getChannels('pl_1')).single.name, 'Premier HD');
      failNextFetch = false;

      // Lazy cross-playlist search
      final hits = await repo.searchChannelsAcrossPlaylists('premier');
      expect(hits, hasLength(1));
      expect(hits.single.channel.name, 'Premier HD');

      // Curated Catalog channel ID returns null immediately without waking lazy storage
      final loadsBefore = storage.channelLoadCount;
      final curatedMiss = await repo.recoverFailedChannel(
        Channel(id: 'curated_ch_99', name: 'Curated', streamUrl: 'https://c.test/1.m3u8'),
      );
      expect(curatedMiss, isNull);
      expect(storage.channelLoadCount, loadsBefore);

      // Lightweight v2 backup omits remote channel blobs
      final backupJson = await repo.exportBackupJson();
      final decodedBackup = jsonDecode(backupJson) as Map<String, dynamic>;
      expect(decodedBackup['version'], 2);
      final exportedList = decodedBackup['playlists'] as List;
      expect((exportedList.single as Map).containsKey('channels'), isFalse);

      // Cascading delete clears per-playlist view config
      await repo.saveViewConfigs({
        'default': const IptvViewConfig(mode: IptvDisplayMode.list),
        'pl_1': const IptvViewConfig(mode: IptvDisplayMode.poster),
      });
      await repo.deletePlaylists(['pl_1']);
      final remainingConfigs = await repo.loadViewConfigs();
      expect(remainingConfigs.containsKey('pl_1'), isFalse);
      expect(remainingConfigs.containsKey('default'), isTrue);
    });
  });

  group('Pure indexes & IptvSourceDraft', () {
    test('IptvChannelCatalogIndex groups, sorts by count, hides All, and filters via searchIndex', () {
      final channels = [
        Channel(id: '1', name: 'News One', category: 'News', streamUrl: 'https://1.m3u8'),
        Channel(id: '2', name: 'Sports A', category: 'Sports', streamUrl: 'https://2.m3u8'),
        Channel(id: '3', name: 'Sports B', category: 'Sports', streamUrl: 'https://3.m3u8'),
        Channel(id: '4', name: 'Empty URL', category: 'Broken', streamUrl: '   '),
      ];

      final sorted = IptvChannelCatalogIndex.build(
        channels,
        sortByCountDesc: true,
        hideAllCategory: false,
      );
      expect(sorted.totalChannels, 3);
      expect(sorted.categories.map((g) => g.title), ['All', 'Sports', 'News']);
      expect(sorted.byId['2']?.name, 'Sports A');
      expect(sorted.filterTab(1, 'sports b').map((c) => c.id), ['3']);

      final hiddenAll = IptvChannelCatalogIndex.build(
        channels,
        sortByCountDesc: true,
        hideAllCategory: true,
      );
      expect(hiddenAll.categories.map((g) => g.title), ['Sports', 'News']);
    });

    test('IptvEpgIndex merges playlist priority + global EPG fallback with binary search', () {
      final now = DateTime(2026, 12, 7, 15, 30);
      final ch1 = Channel(
        id: 'c1',
        name: 'ESPN HD',
        tvgId: 'espn.us',
        streamUrl: 'https://1.m3u8',
      );
      final ch2 = Channel(
        id: 'c2',
        name: 'BBC News',
        tvgId: 'bbc.uk',
        streamUrl: 'https://2.m3u8',
      );

      final playlistMap = {
        'espn.us': [
          IptvEpgProgramme(
            channelKey: 'espn.us',
            title: 'Playlist Live Match',
            startTime: DateTime(2026, 12, 7, 15, 0),
            stopTime: DateTime(2026, 12, 7, 16, 0),
          ),
        ],
      };
      final globalMap = {
        'espn.us': [
          IptvEpgProgramme(
            channelKey: 'espn.us',
            title: 'Global Fallback Match',
            startTime: DateTime(2026, 12, 7, 15, 0),
            stopTime: DateTime(2026, 12, 7, 16, 0),
          ),
        ],
        'bbc.uk': [
          IptvEpgProgramme(
            channelKey: 'bbc.uk',
            title: 'Early News',
            startTime: DateTime(2026, 12, 7, 13, 0),
            stopTime: DateTime(2026, 12, 7, 14, 0),
          ),
          IptvEpgProgramme(
            channelKey: 'bbc.uk',
            title: 'Global BBC Live',
            startTime: DateTime(2026, 12, 7, 15, 0),
            stopTime: DateTime(2026, 12, 7, 16, 0),
          ),
          IptvEpgProgramme(
            channelKey: 'bbc.uk',
            title: 'Evening News',
            startTime: DateTime(2026, 12, 7, 16, 0),
            stopTime: DateTime(2026, 12, 7, 17, 0),
          ),
        ],
      };

      final index = IptvEpgIndex(
        playlistMap: playlistMap,
        globalMaps: [globalMap],
      );

      expect(index.liveProgrammeAt(ch1, now)?.title, 'Playlist Live Match');
      expect(index.liveProgrammeAt(ch2, now)?.title, 'Global BBC Live');
      expect(index.upcomingAt(ch2, now).map((p) => p.title), [
        'Global BBC Live',
        'Evening News',
      ]);
      expect(index.hasAnyMatchFor([ch1, ch2]), isTrue);
    });

    test('IptvSourceDraft validates schemes, builds PlayReady, keeps local files out of url, and diffs edits', () {
      // Rejects unsupported ftp:// on M3U URL
      final badM3u = IptvSourceDraft.compile(
        const IptvSourceDraftInput(
          sourceType: IptvSourceType.m3uUrl,
          url: 'ftp://legacy.test/list.m3u',
        ),
      );
      expect(badM3u.isValid, isFalse);

      // Local file stores display filename without stuffing raw text into `url`
      final localCompiled = IptvSourceDraft.compile(
        const IptvSourceDraftInput(
          sourceType: IptvSourceType.m3uFile,
          localFileName: 'big_list.m3u',
          rawLocalContent: '#EXTM3U\n#EXTINF:-1,One\nhttps://1.m3u8\n',
        ),
      );
      expect(localCompiled.isValid, isTrue);
      expect(localCompiled.playlist!.url, isEmpty);
      expect(localCompiled.playlist!.localFileName, 'big_list.m3u');
      expect(localCompiled.rawLocalContent, contains('#EXTM3U'));

      // Metadata-only edit (name + EPG) requiresResync == false and preserves existing channelCount
      final existing = IptvPlaylist(
        id: 'pl_edit',
        name: 'Old Name',
        sourceType: IptvSourceType.m3uUrl,
        url: 'https://valid.test/list.m3u',
        addedAt: DateTime(2026, 12, 1),
        lastSync: DateTime(2026, 12, 7),
        channelCount: 420,
      );
      final metaOnly = IptvSourceDraft.compile(
        const IptvSourceDraftInput(
          sourceType: IptvSourceType.m3uUrl,
          name: 'New Name',
          url: 'https://valid.test/list.m3u',
          epgUrl: 'https://epg.test/guide.xml',
        ),
        existing: existing,
      );
      expect(metaOnly.isValid, isTrue);
      expect(metaOnly.requiresResync, isFalse);
      expect(metaOnly.playlist!.channelCount, 420);

      // Changing URL flips requiresResync == true
      final urlChanged = IptvSourceDraft.compile(
        const IptvSourceDraftInput(
          sourceType: IptvSourceType.m3uUrl,
          name: 'Old Name',
          url: 'https://valid.test/other.m3u',
        ),
        existing: existing,
      );
      expect(urlChanged.requiresResync, isTrue);
    });
  });
}
