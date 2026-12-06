import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/services/stream_decryptor.dart';

void main() {
  group('StreamDecryptor endpoint resolution and failover', () {
    setUp(() {
      StreamDecryptor.resetEndpointStateForTest();
    });

    test('cold-start defaults use tourniquest.site via Cloudflare worker proxy with direct fallback', () {
      expect(StreamDecryptor.defaultEventsApiUrl, 'https://tourniquest.site/');
      expect(
        StreamDecryptor.defaultEventsProxyUrl,
        'https://late-star-9f28.test33644.workers.dev/',
      );
      expect(
        StreamDecryptor.defaultBaseProUrl,
        'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
      );

      final candidates = StreamDecryptor.resolveCandidateBaseUrls(
        apiUrl: 'https://tourniquest.site',
        proxyUrl: 'https://late-star-9f28.test33644.workers.dev',
      );
      expect(candidates, [
        'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
        'https://tourniquest.site/',
      ]);
    });

    test('resolveCandidateBaseUrls extracts direct apiUrl when only combined proxied baseUrl is supplied', () {
      final combined = StreamDecryptor.resolveCandidateBaseUrls(
        baseUrl:
            'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
      );
      expect(combined, [
        'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
        'https://tourniquest.site/',
      ]);

      final directOnly = StreamDecryptor.resolveCandidateBaseUrls(
        baseUrl: 'https://cached-mirror.example',
      );
      expect(directOnly, ['https://cached-mirror.example/']);
    });

    test('fetchLiveEventsWithResult falls back to direct api_url when proxy fails', () async {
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

    test('fetchEventCategories caches 404 per baseUrl and skips duplicate network calls', () async {
      var requests = 0;
      Future<({int statusCode, String body})> fakeFetch(
        String url,
        Map<String, String> headers,
      ) async {
        requests++;
        return (statusCode: 404, body: 'Not Found');
      }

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
  });
}
