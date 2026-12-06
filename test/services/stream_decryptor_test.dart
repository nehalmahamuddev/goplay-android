import 'dart:convert';
import 'dart:typed_data';

import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/drm_config.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/services/playback/stream_resolver.dart';
import 'package:goplay/services/stream_decryptor.dart';

void main() {
  group('StreamDecryptor endpoint resolution, Sports_data.json, and failover', () {
    setUp(() {
      StreamDecryptor.resetEndpointStateForTest();
    });

    test('cold-start defaults point to rtsplays V2 getData.php with Sports_data.json fallback and preserve php/file URLs without trailing slash', () {
      const v2EndpointUrl = 'https://rtsplays.com/data/getData.php';
      const sportsDataUrl =
          'https://raw.githubusercontent.com/sm-monirulislam/Upcoming-and-Live-Sports-Data/refs/heads/main/Sports_data.json';

      expect(StreamDecryptor.defaultEventsApiUrl, v2EndpointUrl);
      expect(StreamDecryptor.fallbackEventsApiUrl, sportsDataUrl);
      expect(StreamDecryptor.defaultEventsProxyUrl, '');
      expect(StreamDecryptor.defaultBaseProUrl, v2EndpointUrl);
      expect(StreamDecryptor.isSignedEventsEndpointUrl(v2EndpointUrl), isTrue);
      expect(StreamDecryptor.isDirectFeedFileUrl(v2EndpointUrl), isFalse);
      expect(StreamDecryptor.isDirectFeedFileUrl(sportsDataUrl), isTrue);
      expect(StreamDecryptor.normalizeBaseUrl(v2EndpointUrl), v2EndpointUrl);
      expect(StreamDecryptor.normalizeBaseUrl(sportsDataUrl), sportsDataUrl);

      final directCandidates = StreamDecryptor.resolveCandidateBaseUrls(
        apiUrl: v2EndpointUrl,
        proxyUrl: '',
      );
      expect(directCandidates, [v2EndpointUrl]);

      final proxiedDir = StreamDecryptor.resolveCandidateBaseUrls(
        apiUrl: 'https://tourniquest.site',
        proxyUrl: 'https://late-star-9f28.test33644.workers.dev',
      );
      expect(proxiedDir, [
        'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
        'https://tourniquest.site/',
      ]);
    });

    test('resolveCandidateBaseUrls extracts direct apiUrl when only combined proxied baseUrl is supplied', () {
      final combined = StreamDecryptor.resolveCandidateBaseUrls(
        baseUrl:
            'https://late-star-9f28.test33644.workers.dev/https://raw.githubusercontent.com/org/repo/main/Sports_data.json',
      );
      expect(combined, [
        'https://late-star-9f28.test33644.workers.dev/https://raw.githubusercontent.com/org/repo/main/Sports_data.json',
        'https://raw.githubusercontent.com/org/repo/main/Sports_data.json',
      ]);

      final directOnly = StreamDecryptor.resolveCandidateBaseUrls(
        baseUrl: 'https://cached-mirror.example',
      );
      expect(directOnly, ['https://cached-mirror.example/']);
    });

    test('parses Sports_data.json matches directly, converts UTC+6 startTime, and resolves inline ClearKey streams', () async {
      const feedUrl =
          'https://raw.githubusercontent.com/sm-monirulislam/Upcoming-and-Live-Sports-Data/refs/heads/main/Sports_data.json';

      final sportsDataPayload = jsonEncode({
        'name': 'Live and Upcoming Sports Data',
        'total_matches': 2,
        'live_match': 1,
        'matches': [
          {
            'status': 'LIVE',
            'Category': 'Motorsports',
            'event_name': 'Formula 1 Vs Formula 1',
            'eventInfo': {
              'teamA': 'Formula 1',
              'teamB': 'Formula 1',
              'teamAFlag': 'https://img.test/f1a.png',
              'teamBFlag': 'https://img.test/f1b.png',
              'eventName': 'Formula 1',
              'event_logo': 'https://img.test/f1logo.jpg',
              'startTime': '06/12/2026 09:00:00 PM',
            },
            'streams': [
              {
                'channel_name': 'FANCODE FHD',
                'stream_url': 'https://cdn.example/cenc.mpd',
                'user_agent': 'Mozilla/5.0 CustomAgent',
                'referer': 'https://ref.example',
                'kid': '1994b1df7dfd2e8a8d7b9bf3fb900285',
                'key': '22a1444b3da18e139191665b3d652835',
              },
              {
                'channel_name': 'BACKUP HLS',
                'stream_url': 'https://cdn.example/live.m3u8',
              },
            ],
          },
          {
            'status': 'UPCOMING',
            'Category': 'Rugby',
            'event_name': 'Sale Sharks Vs Exeter Chiefs',
            'eventInfo': {
              'teamA': 'Sale Sharks',
              'teamB': 'Exeter Chiefs',
              'eventName': 'Prem Rugby',
              'startTime': '07/12/2026 12:30:00 AM',
            },
            'streams': [],
          },
        ],
      });

      final requestedUrls = <String>[];
      final res = await StreamDecryptor.fetchLiveEventsWithResult(
        customBaseUrl: feedUrl,
        httpFetcher: (url, _) async {
          requestedUrls.add(url);
          return (statusCode: 200, body: sportsDataPayload);
        },
      );

      expect(requestedUrls, hasLength(1));
      expect(requestedUrls.single, startsWith('$feedUrl?_t='));
      expect(requestedUrls.single, isNot(contains('events.txt')));
      expect(res.succeeded, isTrue);
      expect(res.events, hasLength(2));

      final liveEvent = res.events.first;
      expect(liveEvent.status, 'live');
      expect(liveEvent.sport, 'Motorsports');
      expect(liveEvent.league, 'Formula 1');
      expect(liveEvent.homeTeam.name, 'Formula 1');
      expect(liveEvent.banner, 'https://img.test/f1logo.jpg');
      // 06/12/2026 09:00:00 PM UTC+6 == 2026-12-06T15:00:00Z
      expect(liveEvent.startTime.toUtc(), DateTime.utc(2026, 12, 6, 15, 0, 0));
      expect(liveEvent.linkNames, ['FANCODE FHD', 'BACKUP HLS']);
      expect(liveEvent.links, startsWith('inline://'));
      expect(liveEvent.inlineStreams, hasLength(2));

      // Verify Hive JSON serialization round-trip preserves inline streams.
      final roundTripped = SportEvent.fromJson(liveEvent.toJson());
      expect(roundTripped.inlineStreams, hasLength(2));

      const resolver = DefaultStreamResolver();
      final cachedServers = resolver.getCachedEventStreams(roundTripped);
      expect(cachedServers, isNotNull);
      expect(cachedServers!, hasLength(2));
      expect(cachedServers[0].name, 'FANCODE FHD');
      expect(cachedServers[0].streamUrl, 'https://cdn.example/cenc.mpd');
      expect(cachedServers[0].headers['User-Agent'], 'Mozilla/5.0 CustomAgent');
      expect(cachedServers[0].headers['Referer'], 'https://ref.example');
      expect(cachedServers[0].drm?.type, DrmType.clearkey);
      expect(cachedServers[0].drm?.kid, '1994b1df7dfd2e8a8d7b9bf3fb900285');
      expect(cachedServers[0].drm?.key, '22a1444b3da18e139191665b3d652835');

      final upcomingEvent = res.events[1];
      expect(upcomingEvent.status, 'upcoming');
      // 07/12/2026 12:30:00 AM UTC+6 == 2026-12-06T18:30:00Z
      expect(
        upcomingEvent.startTime.toUtc(),
        DateTime.utc(2026, 12, 6, 18, 30, 0),
      );
    });

    test('fetchLiveEventsWithResult falls back to direct api_url when proxy fails on directory endpoint', () async {
      StreamDecryptor.setEventsEndpoints(
        apiUrl: 'https://tourniquest.site/',
        proxyUrl: 'https://late-star-9f28.test33644.workers.dev/',
      );

      final payload = jsonEncode([
        {
          'event': jsonEncode({
            'visible': true,
            'eventName': 'UCL Live',
            'category': 'Football',
            'teamAName': 'Real Madrid',
            'teamBName': 'Barcelona',
            'date': '06/12/2026',
            'time': '15:00:00',
            'end_date': '06/12/2026',
            'end_time': '17:00:00',
            'links': 'pro/ucl.txt',
          }),
        },
      ]);

      final requestedUrls = <String>[];
      final res = await StreamDecryptor.fetchLiveEventsWithResult(
        httpFetcher: (url, _) async {
          requestedUrls.add(url);
          if (url.startsWith('https://late-star-9f28.test33644.workers.dev/')) {
            return (statusCode: 502, body: 'Bad Gateway');
          }
          return (statusCode: 200, body: payload);
        },
      );

      expect(requestedUrls, hasLength(2));
      expect(
        requestedUrls.first,
        startsWith('https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/events.txt'),
      );
      expect(
        requestedUrls.last,
        startsWith('https://tourniquest.site/events.txt'),
      );
      expect(res.succeeded, isTrue);
      expect(res.events, hasLength(1));
      expect(res.events.single.id, 'pro_ucl.txt');
      expect(res.events.single.homeTeam.name, 'Real Madrid');
    });

    test('fetchAndDecryptStreams falls back to direct api_url when proxy fails', () async {
      StreamDecryptor.setEventsEndpoints(
        apiUrl: 'https://tourniquest.site/',
        proxyUrl: 'https://late-star-9f28.test33644.workers.dev/',
      );

      final streamPayload = jsonEncode([
        {
          'name': 'HD Server 1',
          'link': 'https://cdn.example/stream.m3u8|User-Agent=GoPlay',
        },
      ]);

      final requestedUrls = <String>[];
      final channels = await StreamDecryptor.fetchAndDecryptStreams(
        linksPath: 'pro/ucl.txt',
        eventId: 'pro_ucl.txt',
        eventTitle: 'UCL Live',
        forceRefresh: true,
        httpFetcher: (url, _) async {
          requestedUrls.add(url);
          if (url.startsWith('https://late-star-9f28.test33644.workers.dev/')) {
            throw Exception('Worker connection error');
          }
          return (statusCode: 200, body: streamPayload);
        },
      );

      expect(requestedUrls, hasLength(2));
      expect(
        requestedUrls.first,
        startsWith('https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/pro/ucl.txt'),
      );
      expect(
        requestedUrls.last,
        startsWith('https://tourniquest.site/pro/ucl.txt'),
      );
      expect(channels, hasLength(1));
      expect(channels.single.name, 'HD Server 1');
      expect(channels.single.streamUrl, 'https://cdn.example/stream.m3u8');
    });

    test('fetchEventCategories skips direct file feeds and caches 404 on directory feeds', () async {
      var requests = 0;
      Future<({int statusCode, String body})> fakeFetch(
        String url,
        Map<String, String> headers,
      ) async {
        requests++;
        return (statusCode: 404, body: 'Not Found');
      }

      // Direct file URL (Sports_data.json) skips event_cats.txt entirely.
      final skipped = await StreamDecryptor.fetchEventCategories(
        customBaseUrl: StreamDecryptor.fallbackEventsApiUrl,
        httpFetcher: fakeFetch,
      );
      expect(skipped, isEmpty);
      expect(requests, 0);

      // Directory URL caches 404 per baseUrl.
      StreamDecryptor.setEventsEndpoints(
        apiUrl: 'https://dir-events.example/',
        proxyUrl: '',
      );
      final first = await StreamDecryptor.fetchEventCategories(
        httpFetcher: fakeFetch,
      );
      final second = await StreamDecryptor.fetchEventCategories(
        httpFetcher: fakeFetch,
      );
      expect(first, isEmpty);
      expect(second, isEmpty);
      expect(requests, 1);

      // Switching base URL clears the 404 memo and tries once on the new host.
      StreamDecryptor.setEventsEndpoints(
        apiUrl: 'https://other-events.example/',
        proxyUrl: '',
      );
      final third = await StreamDecryptor.fetchEventCategories(
        httpFetcher: (url, _) async {
          requests++;
          return (
            statusCode: 200,
            body: jsonEncode({'Football': 'https://img.test/fb.png'}),
          );
        },
      );
      expect(requests, 2);
      expect(third, {'Football': 'https://img.test/fb.png'});
    });

    test('decryptAuto supports base APK Tier-2 and Tier-3 AES-CBC payloads and api-url.json manifest discovery', () async {
      final sampleJson = jsonEncode([
        {
          'event': jsonEncode({
            'visible': true,
            'eventName': 'IPL',
            'category': 'Cricket',
            'teamAName': 'India',
            'teamBName': 'Australia',
            'date': '06/12/2026',
            'time': '14:00:00',
            'links': 'pro/ipl.txt',
          }),
        },
      ]);

      // Tier-3: direct Base64(AES-CBC(key='m5Kl5nk4xK1kN7pN', iv='k5K4nM8mKlNL7l15'))
      final enc3 = enc.Encrypter(
        enc.AES(
          enc.Key(Uint8List.fromList(utf8.encode('m5Kl5nk4xK1kN7pN'))),
          mode: enc.AESMode.cbc,
        ),
      );
      final iv3 = enc.IV(Uint8List.fromList(utf8.encode('k5K4nM8mKlNL7l15')));
      final tier3Payload = enc3.encrypt(sampleJson, iv: iv3).base64;
      expect(StreamDecryptor.decryptAuto(tier3Payload), sampleJson);

      // Tier-2: subEncode(base64(base64(AES-CBC(key='b/1jml5nk4x5k7pN', iv='14nMk8mN5Kl5KL7l'))))
      final enc2 = enc.Encrypter(
        enc.AES(
          enc.Key(Uint8List.fromList(utf8.encode('b/1jml5nk4x5k7pN'))),
          mode: enc.AESMode.cbc,
        ),
      );
      final iv2 = enc.IV(Uint8List.fromList(utf8.encode('14nMk8mN5Kl5KL7l')));
      final b64Inner = enc2.encrypt(sampleJson, iv: iv2).base64;
      final b64Outer = base64.encode(utf8.encode(b64Inner));
      const plainAlpha = 'aAbBcCdDeEfFgGhHiIjJkKlLmMnNoOpPqQrRsStTuUvVwWxXyYzZ';
      const cipherAlpha = 'fFgGjJkKaApPbBmMoOzZeEnNcCdDrRqQtTvVuUxXhHiIwWyYlLsS';
      final encMap = <int, int>{
        for (int i = 0; i < plainAlpha.length; i++)
          plainAlpha.codeUnitAt(i): cipherAlpha.codeUnitAt(i),
      };
      final tier2Payload = String.fromCharCodes([
        for (final code in b64Outer.codeUnits) encMap[code] ?? code,
      ]);
      expect(StreamDecryptor.decryptAuto(tier2Payload), sampleJson);

      // api-url.json manifest discovery resolves proxy_url + api_url -> events.txt
      final requestedUrls = <String>[];
      final res = await StreamDecryptor.fetchLiveEventsWithResult(
        customBaseUrl: 'https://voltsphere.pages.dev/api-url.json',
        httpFetcher: (url, _) async {
          requestedUrls.add(url);
          if (url.contains('api-url.json')) {
            return (
              statusCode: 200,
              body: jsonEncode({
                'success': true,
                'api_url': 'https://dynamic-origin.example/',
                'proxy_url': 'https://worker.example/',
              }),
            );
          }
          if (url.startsWith('https://worker.example/https://dynamic-origin.example/events.txt')) {
            return (statusCode: 200, body: tier3Payload);
          }
          return (statusCode: 404, body: '');
        },
      );

      expect(requestedUrls.first, startsWith('https://voltsphere.pages.dev/api-url.json'));
      expect(
        requestedUrls.last,
        startsWith('https://worker.example/https://dynamic-origin.example/events.txt'),
      );
      expect(res.succeeded, isTrue);
      expect(res.events, hasLength(1));
      expect(res.events.single.homeTeam.name, 'India');
    });
  });

  group('StreamDecryptor Cricfy V2 signed client & decodeV2', () {
    setUp(() {
      StreamDecryptor.resetEndpointStateForTest();
    });

    String reverseThenSwapPairs(String input) {
      final chars = input.split('').reversed.toList();
      for (int i = 0; i < chars.length - 1; i += 2) {
        final tmp = chars[i];
        chars[i] = chars[i + 1];
        chars[i + 1] = tmp;
      }
      return chars.join();
    }

    String encodeV2Payload(String plainJson) {
      final b64Inner = base64.encode(utf8.encode(plainJson));
      final stage2Plain = reverseThenSwapPairs(b64Inner);
      final encV2 = enc.Encrypter(
        enc.AES(
          enc.Key(Uint8List.fromList(utf8.encode('WT1sdkEvUlR4ckd2'))),
          mode: enc.AESMode.cbc,
        ),
      );
      final ivV2 = enc.IV(Uint8List.fromList(utf8.encode('Q7sKcm9LR4VaX2pN')));
      final cipherB64 = encV2.encrypt(stage2Plain, iv: ivV2).base64;
      final stage1 = reverseThenSwapPairs('${cipherB64}abcdefghijklmnop');
      return base64.encode(utf8.encode(stage1));
    }

    test('q0Encode, v2AuthToken, buildSignedV2Url, and decodeV2 match events.py spec', () {
      expect(StreamDecryptor.q0Encode('v2/events.txt'), '2c68753f2c3f342e29742e222e');
      expect(StreamDecryptor.q0Encode('v2/event_cats.txt'), '2c68753f2c3f342e05393b2e29742e222e');
      expect(StreamDecryptor.v2AuthToken(), startsWith('8f4g'));
      expect(StreamDecryptor.v2AuthToken().length, 63);

      final signed = StreamDecryptor.buildSignedV2Url(
        'events.txt',
        timestampSeconds: 1700000000,
      );
      expect(
        signed,
        'https://rtsplays.com/data/getData.php'
        '?key=2c68753f2c3f342e29742e222e'
        '&hmac=${StreamDecryptor.q0Encode('1700000000|${StreamDecryptor.v2AuthToken()}')}',
      );

      const sampleJson = '{"ok":true,"msg":"hello v2"}';
      final encoded = encodeV2Payload(sampleJson);
      final wrapped = '${encoded.substring(0, 12)}\r\n  ${encoded.substring(12)} \n';
      expect(StreamDecryptor.decodeV2(encoded), sampleJson);
      expect(StreamDecryptor.decodeV2(wrapped), sampleJson);
      expect(StreamDecryptor.decryptAuto(encoded), sampleJson);

      expect(
        () => StreamDecryptor.decodeV2(base64.encode(utf8.encode('not_a_v2_payload'))),
        throwsFormatException,
      );
    });

    test('parses Cricfy V2 events payload, resolves inline streams with tag/tokenApi, and falls back to Sports_data.json only on failure', () async {
      final v2EventsJson = jsonEncode([
        {
          'id': 901,
          'order_index': 3,
          'event': jsonEncode({
            'id': 999,
            'order_index': 99,
            'visible': true,
            'priority': 5,
            'date': '06/12/2026',
            'time': '14:00:00',
            'end_time': '18:00:00',
            'eventDetails': {
              'category': 'Cricket',
              'eventName': 'BPL T20',
              'eventLogo': 'https://img.test/bpl.png',
            },
            'teamA': {
              'name': 'Dhaka',
              'logo': 'https://img.test/dhaka.png',
            },
            'teamB': {
              'name': 'Sylhet',
              'logo': 'https://img.test/sylhet.png',
            },
          }),
          'links': jsonEncode([
            {
              'name': 'Willow',
              'link': 'https://cdn.example/live.m3u8|Referer=https://ref.test&User-Agent=ExoPlayer',
              'api': '11111111111111111111111111111111:22222222222222222222222222222222',
              'tokenApi': 'https://tok.test/get',
              'tag': '1080p',
            },
          ]),
        },
        {
          'id': 902,
          'order_index': 4,
          'event': jsonEncode({
            'visible': false,
            'date': '06/12/2026',
            'time': '15:00:00',
            'eventDetails': {'category': 'Football'},
            'teamA': {'name': 'Hidden A'},
            'teamB': {'name': 'Hidden B'},
          }),
          'links': '[]',
        },
      ]);

      final requested = <({String url, Map<String, String> headers})>[];
      final res = await StreamDecryptor.fetchLiveEventsWithResult(
        httpFetcher: (url, headers) async {
          requested.add((url: url, headers: headers));
          return (statusCode: 200, body: encodeV2Payload(v2EventsJson));
        },
      );

      expect(requested, hasLength(1));
      expect(
        requested.single.url,
        startsWith(
          'https://rtsplays.com/data/getData.php?key=2c68753f2c3f342e29742e222e&hmac=',
        ),
      );
      expect(requested.single.headers['User-Agent'], 'okhttp/4.12.0');
      expect(res.succeeded, isTrue);
      expect(res.events, hasLength(1));

      final ev = res.events.single;
      expect(ev.id, '901');
      expect(ev.sport, 'Cricket');
      expect(ev.league, 'BPL T20');
      expect(ev.banner, 'https://img.test/bpl.png');
      expect(ev.homeTeam.name, 'Dhaka');
      expect(ev.homeTeam.flag, 'https://img.test/dhaka.png');
      expect(ev.awayTeam.name, 'Sylhet');
      expect(ev.awayTeam.flag, 'https://img.test/sylhet.png');
      expect(ev.startTime.toUtc(), DateTime.utc(2026, 12, 6, 14, 0, 0));
      expect(ev.endTime?.toUtc(), DateTime.utc(2026, 12, 6, 18, 0, 0));
      expect(ev.sortOrder, 5);
      expect(ev.links, 'inline://901');
      expect(ev.linkNames, ['Willow 1080p']);
      expect(ev.inlineStreams, hasLength(1));
      expect(ev.inlineStreams.single['tokenApi'], 'https://tok.test/get');
      expect(ev.inlineStreams.single['tag'], '1080p');

      final roundTripped = SportEvent.fromJson(ev.toJson());
      final servers = const DefaultStreamResolver().getCachedEventStreams(roundTripped);
      expect(servers, isNotNull);
      expect(servers!, hasLength(1));
      expect(servers.single.name, 'Willow');
      expect(servers.single.quality, '1080p');
      expect(servers.single.streamUrl, 'https://cdn.example/live.m3u8');
      expect(servers.single.headers['Referer'], 'https://ref.test');
      expect(servers.single.headers['User-Agent'], 'ExoPlayer');
      expect(servers.single.drm?.type, DrmType.clearkey);
      expect(servers.single.drm?.kid, '11111111111111111111111111111111');
      expect(servers.single.drm?.key, '22222222222222222222222222222222');

      // Clean empty V2 payload (0 events) must NOT fall back to Sports_data.json.
      StreamDecryptor.clearEventsCaches();
      final emptyReqs = <String>[];
      final emptyRes = await StreamDecryptor.fetchLiveEventsWithResult(
        forceRefresh: true,
        httpFetcher: (url, _) async {
          emptyReqs.add(url);
          return (statusCode: 200, body: encodeV2Payload('[]'));
        },
      );
      expect(emptyReqs, hasLength(1));
      expect(emptyReqs.single, contains('getData.php'));
      expect(emptyRes.succeeded, isTrue);
      expect(emptyRes.events, isEmpty);

      // Failed V2 request (e.g. HTTP 502) MUST fall back to Sports_data.json.
      StreamDecryptor.clearEventsCaches();
      final fallbackReqs = <String>[];
      final fallbackBody = jsonEncode({
        'matches': [
          {
            'status': 'LIVE',
            'Category': 'Football',
            'event_name': 'Arsenal Vs Chelsea',
            'eventInfo': {
              'teamA': 'Arsenal',
              'teamB': 'Chelsea',
              'eventName': 'EPL',
              'startTime': '06/12/2026 09:00:00 PM',
            },
            'streams': [],
          },
        ],
      });
      final fallbackRes = await StreamDecryptor.fetchLiveEventsWithResult(
        forceRefresh: true,
        httpFetcher: (url, _) async {
          fallbackReqs.add(url);
          if (url.contains('getData.php')) {
            return (statusCode: 502, body: 'Bad Gateway');
          }
          return (statusCode: 200, body: fallbackBody);
        },
      );
      expect(fallbackReqs, hasLength(2));
      expect(fallbackReqs.first, contains('getData.php'));
      expect(fallbackReqs.last, startsWith(StreamDecryptor.fallbackEventsApiUrl));
      expect(fallbackRes.succeeded, isTrue);
      expect(fallbackRes.events, hasLength(1));
      expect(fallbackRes.events.single.homeTeam.name, 'Arsenal');
    });

    test('fetchEventCategories fetches and decodes signed v2/event_cats.txt from rtsplays getData.php', () async {
      final catsJson = jsonEncode([
        {
          'id': 1,
          'cat': jsonEncode({
            'name': 'Cricket',
            'logo': 'https://img.test/cricket.png',
          }),
        },
        {
          'name': 'Football',
          'logo': 'https://img.test/football.png',
        },
      ]);

      final requested = <({String url, Map<String, String> headers})>[];
      final result = await StreamDecryptor.fetchEventCategories(
        httpFetcher: (url, headers) async {
          requested.add((url: url, headers: headers));
          return (statusCode: 200, body: encodeV2Payload(catsJson));
        },
      );

      expect(requested, hasLength(1));
      expect(
        requested.single.url,
        startsWith(
          'https://rtsplays.com/data/getData.php?key=2c68753f2c3f342e05393b2e29742e222e&hmac=',
        ),
      );
      expect(requested.single.headers['User-Agent'], 'okhttp/4.12.0');
      expect(result, {
        'Cricket': 'https://img.test/cricket.png',
        'Football': 'https://img.test/football.png',
      });
    });

    test('fetchChannelStreams decrypts off-isolate, populates cache, and serves cached lookups with zero fetches', () async {
      final channelStreamsJson = jsonEncode([
        {
          'name': 'Server Alpha',
          'link': 'https://cdn.example/alpha.mpd|User-Agent=ExoCustom&Referer=https://ref.alpha',
          'api': '11111111111111111111111111111111:22222222222222222222222222222222',
        },
        {
          'name': 'Server Beta',
          'link': 'https://cdn.example/beta.m3u8',
        },
      ]);
      final encryptedBody = encodeV2Payload(channelStreamsJson);

      var fetchCount = 0;
      Future<({int statusCode, String body})> fakeFetch(
        String url,
        Map<String, String> headers,
      ) async {
        fetchCount++;
        return (statusCode: 200, body: encryptedBody);
      }

      const linksPath = 'https://cdn.example/pro/ch_42.txt';
      const channelId = 'ch_42';

      // Cold lookup has nothing cached yet.
      expect(StreamDecryptor.getCachedStreams(linksPath, channelId), isNull);

      final first = await StreamDecryptor.fetchChannelStreams(
        linksPath: linksPath,
        channelId: channelId,
        channelName: 'Sports HD',
        category: 'sports',
        httpFetcher: fakeFetch,
      );

      expect(fetchCount, 1);
      expect(first, hasLength(2));
      expect(first[0].name, 'Server Alpha');
      expect(first[0].streamUrl, 'https://cdn.example/alpha.mpd');
      expect(first[0].headers['User-Agent'], 'ExoCustom');
      expect(first[0].headers['Referer'], 'https://ref.alpha');
      expect(first[0].drm?.type, DrmType.clearkey);
      expect(first[0].drm?.kid, '11111111111111111111111111111111');
      expect(first[0].drm?.key, '22222222222222222222222222222222');
      expect(first[1].name, 'Server Beta');
      expect(first[1].streamUrl, 'https://cdn.example/beta.m3u8');

      // Synchronous cache getter (used by DefaultStreamResolver) now hits immediately.
      final cached = StreamDecryptor.getCachedStreams(linksPath, channelId);
      expect(cached, isNotNull);
      expect(cached!, hasLength(2));

      // Repeat call within TTL skips the network completely.
      final second = await StreamDecryptor.fetchChannelStreams(
        linksPath: linksPath,
        channelId: channelId,
        channelName: 'Sports HD',
        category: 'sports',
        httpFetcher: fakeFetch,
      );
      expect(fetchCount, 1);
      expect(second, hasLength(2));

      // forceRefresh: true re-fetches from the network.
      final refreshed = await StreamDecryptor.fetchChannelStreams(
        linksPath: linksPath,
        channelId: channelId,
        channelName: 'Sports HD',
        category: 'sports',
        forceRefresh: true,
        httpFetcher: fakeFetch,
      );
      expect(fetchCount, 2);
      expect(refreshed, hasLength(2));
    });
  });
}
