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

    test('cold-start defaults point to Sports_data.json without proxy and preserve file URLs without trailing slash', () {
      const sportsDataUrl =
          'https://raw.githubusercontent.com/sm-monirulislam/Upcoming-and-Live-Sports-Data/refs/heads/main/Sports_data.json';

      expect(StreamDecryptor.defaultEventsApiUrl, sportsDataUrl);
      expect(StreamDecryptor.defaultEventsProxyUrl, '');
      expect(StreamDecryptor.defaultBaseProUrl, sportsDataUrl);
      expect(StreamDecryptor.isDirectFeedFileUrl(sportsDataUrl), isTrue);
      expect(StreamDecryptor.normalizeBaseUrl(sportsDataUrl), sportsDataUrl);

      final directCandidates = StreamDecryptor.resolveCandidateBaseUrls(
        apiUrl: sportsDataUrl,
        proxyUrl: '',
      );
      expect(directCandidates, [sportsDataUrl]);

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
}
