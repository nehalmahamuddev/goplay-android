import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/models/events_api_config.dart';
import 'package:goplay/services/events_api/dto/event_dto.dart';
import 'package:goplay/services/events_api/dto/stream_dto.dart';
import 'package:goplay/services/events_api/events_api_client.dart';
import 'package:goplay/services/events_api/events_api_exception.dart';
import 'package:goplay/services/events_api/sp_resolver.dart';
import 'package:goplay/services/playback/stream_resolver.dart';
import 'package:goplay/services/playback/worker_aware_stream_resolver.dart';

class _NoopDelegate implements StreamResolver {
  @override
  List<Channel>? getCachedChannelStreams(Channel channel) => null;
  @override
  List<Channel>? getCachedEventStreams(SportEvent event) => null;
  @override
  Future<List<Channel>> resolveEncryptedChannel(Channel channel) async => [];
  @override
  Future<Channel> resolveIptvChannel(Channel channel) async => channel;
  @override
  Future<List<Channel>> resolveSportEvent(
    SportEvent event, {
    bool forceRefresh = false,
  }) async =>
      [];
}

/// Serves canned bodies by path, no network.
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);
  final ResponseBody Function(RequestOptions options) handler;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(Object body, {int status = 200}) => ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );

String _fixture(String name) =>
    File('test/fixtures/events_api/$name').readAsStringSync();

void main() {
  group('EventsApiConfig', () {
    test('defaults and clamping', () {
      final c = EventsApiConfig.fromJson({
        'base_url': 'https://x.dev/',
        'live_poll_seconds': 1,
        'api_key': '  ',
      });
      expect(c.baseUrl, 'https://x.dev');
      expect(c.apiKey, isNull);
      expect(c.livePollInterval, const Duration(seconds: 15)); // clamped
      expect(c.enabled, isTrue);
      expect(EventsApiConfig.fromJson(null), const EventsApiConfig.defaults());
      expect(EventsApiConfig.defaults().baseUrl, 'https://events.nehal.bond');
      expect(
        EventsApiConfig.defaults().eventsFeedUrl,
        EventsApiConfig.defaultEventsFeedUrl,
      );
      expect(
        EventsApiConfig.defaults().listPollInterval,
        const Duration(seconds: 300),
      );
      expect(
        EventsApiConfig.defaults().livePollInterval,
        const Duration(seconds: 300),
      );
      expect(
        EventsApiConfig.fromJson({
          'events_feed_url': 'https://cdn.example.com/event.json',
          'base_url': 'https://goplay-events-api.nehaldiu.workers.dev/',
        }).eventsFeedUrl,
        'https://cdn.example.com/event.json',
      );
      expect(
        EventsApiConfig.fromJson({
          'base_url': 'https://goplay-events-api.nehaldiu.workers.dev/',
        }).baseUrl,
        'https://events.nehal.bond',
      );
    });
  });

  group('EventDto', () {
    test('maps live fixture to SportEvent', () {
      final body = jsonDecode(_fixture('events_active.json')) as Map;
      final row = Map<String, dynamic>.from((body['data'] as List).first as Map);
      final dto = EventDto.tryParse(row)!;
      final e = dto.toSportEvent();

      expect(e.id, row['id']);
      expect(e.homeTeam.name, row['teamA']);
      expect(e.awayTeam.flag, row['teamBFlag']);
      expect(e.sport, 'Football');
      expect(e.startTime.isUtc, isTrue);
      expect(e.startTime, DateTime.parse(row['startTime'] as String));
      expect(isWorkerEventLink(e.links), isTrue);
      expect(workerEventIdFromLink(e.links!), row['id']);
      expect(e.linkNames, isNotEmpty);
    });

    test('event without streams has no links; bad rows are dropped', () {
      final dto = EventDto.tryParse({
        'id': 'evt_1',
        'startTime': '2026-12-17T11:30:00.000Z',
        'hasStreams': false,
      })!;
      expect(dto.toSportEvent().links, isNull);
      expect(EventDto.tryParse({'id': '', 'startTime': 'x'}), isNull);
      expect(EventDto.tryParse({'id': 'a', 'startTime': 'garbage'}), isNull);
    });

    test('parses embedded streams[] from event.json and derives streamNames', () {
      final dto = EventDto.tryParse({
        'id': 'evt_emb',
        'category': 'Cricket',
        'eventName': 'BBL',
        'teamA': 'Sixers',
        'teamB': 'Renegades',
        'startTime': '2026-12-22T08:15:00.000Z',
        'status': 'live',
        'streams': [
          {
            'index': 1,
            'name': 'HD 1',
            'type': 'direct',
            'url': 'https://cdn.example.com/live.m3u8',
            'headers': {'User-Agent': 'UA'},
          },
        ],
      })!;
      final e = dto.toSportEvent();
      expect(e.inlineStreams, hasLength(1));
      expect(e.linkNames, ['HD 1']);
      expect(isWorkerEventLink(e.links), isTrue);
    });
  });

  group('StreamDto', () {
    test('parses fixture streams, DRM and Channel mapping', () {
      final body = jsonDecode(_fixture('streams.json')) as Map;
      final list = (body['data'] as List)
          .map((m) => StreamDto.fromJson(Map<String, dynamic>.from(m as Map)))
          .toList();
      expect(list, isNotEmpty);

      final drm = StreamDto.fromJson({
        'index': 1,
        'name': 'SONY',
        'type': 'direct',
        'url': 'https://a/b.mpd',
        'headers': {'User-Agent': 'UA'},
        'drm': {'type': 'clearkey', 'kid': 'aa', 'key': 'bb'},
      });
      expect(drm.isDrmProtected, isTrue);
      final ch = drm.toChannel(eventId: 'evt_1', position: 3);
      expect(ch.id, 'live_evt_1_3');
      expect(ch.drm?.clearKeys, {'aa': 'bb'});
      expect(ch.headers['User-Agent'], 'UA');
    });
  });

  group('SpResolver', () {
    test('parses encoded url + header suffix', () {
      const body =
          '{"success":true,"playback_url":"https%3A%2F%2Fcdn.x%2Findex.m3u8%3Fip%3D1.2.3.4%26token%3Dabc|referer=https://s.com/live.php?stream=a&b=1&user-agent=Mozilla/5.0 (X)"}';
      final r = SpResolver.parseResolverBody(body);
      expect(r.url, 'https://cdn.x/index.m3u8?ip=1.2.3.4&token=abc');
      // '&b=1' belongs to the Referer URL, not a new header.
      expect(r.headers['Referer'], 'https://s.com/live.php?stream=a&b=1');
      expect(r.headers['User-Agent'], 'Mozilla/5.0 (X)');
    });

    test('plain url, custom key, and failures', () {
      expect(
        SpResolver.parseResolverBody('{"u":"https://a/b.m3u8"}', key: 'u').url,
        'https://a/b.m3u8',
      );
      expect(
        () => SpResolver.parseResolverBody('{"success":false}'),
        throwsA(isA<EventsApiException>()),
      );
      expect(
        () => SpResolver.parseResolverBody('{"success":true}'),
        throwsA(isA<EventsApiException>()),
      );
      expect(
        () => SpResolver.parseResolverBody('not json'),
        throwsA(isA<EventsApiException>()),
      );
    });

    test('resolve() encodes spaces and merges headers', () async {
      final adapter = _FakeAdapter(
        (_) => _json({'success': true, 'playback_url': 'https://a/x.m3u8|referer=https://r'}),
      );
      final sp = SpResolver(dio: Dio()..httpClientAdapter = adapter);
      final out = await sp.resolve(const StreamDto(
        index: 1,
        name: 'sp',
        type: WorkerStreamType.sp,
        resolverUrl: 'https://res.dev/?q=WWE Monday Night RAW',
        headers: {'X-A': '1'},
      ));
      expect(out.url, 'https://a/x.m3u8');
      expect(out.headers, {'X-A': '1', 'Referer': 'https://r'});
      expect(adapter.requests.single.uri.toString(), contains('WWE%20Monday'));
    });
  });

  group('EventsApiClient', () {
    EventsApiClient clientWith(
      _FakeAdapter a, {
      String? apiKey,
      String eventsFeedUrl = '',
    }) =>
        EventsApiClient(
          config: EventsApiConfig(
            apiKey: apiKey,
            eventsFeedUrl: eventsFeedUrl,
          ),
          dio: Dio()..httpClientAdapter = a,
        );

    test('fetchActiveEvents reads static event.json (text/plain), ETag/304, no API key leak', () async {
      var call = 0;
      final feedUrl = 'https://raw.example.com/event.json';
      final adapter = _FakeAdapter((req) {
        call++;
        expect(req.uri.toString(), feedUrl);
        expect(req.headers['X-API-Key'], isNull);
        expect(req.queryParameters, isEmpty);
        if (call == 1) {
          return ResponseBody.fromString(
            jsonEncode({
              'updatedAt': '2026-12-22T08:50:30.596Z',
              'events': [
                {
                  'id': 'evt_gh_1',
                  'category': 'Cricket',
                  'eventName': 'BBL',
                  'teamA': 'Team A',
                  'teamB': 'Team B',
                  'startTime': '2026-12-22T08:15:00.000Z',
                  'status': 'live',
                  'streams': [
                    {
                      'index': 1,
                      'name': 'MAIN',
                      'type': 'direct',
                      'url': 'https://cdn.example.com/a.m3u8',
                    },
                  ],
                },
              ],
            }),
            200,
            headers: {
              Headers.contentTypeHeader: ['text/plain; charset=utf-8'],
              'etag': ['"gh-etag-1"'],
            },
          );
        }
        expect(req.headers['If-None-Match'], '"gh-etag-1"');
        return ResponseBody.fromString('', 304);
      });
      final c = clientWith(adapter, apiKey: 'secret-worker-key', eventsFeedUrl: feedUrl);
      final p1 = await c.fetchActiveEvents(useConditionalEtag: true);
      expect(p1.notModified, isFalse);
      expect(p1.etag, '"gh-etag-1"');
      expect(p1.feedUrl, feedUrl);
      expect(p1.updatedAt, DateTime.parse('2026-12-22T08:50:30.596Z'));
      expect(p1.events.single.inlineStreams, hasLength(1));

      final p2 = await c.fetchActiveEvents(useConditionalEtag: true);
      expect(p2.notModified, isTrue);
      expect(p2.events, isEmpty);
    });

    test('fetchActiveEvents parses Worker envelope when eventsFeedUrl is empty', () async {
      final adapter = _FakeAdapter((_) => ResponseBody.fromString(
            _fixture('events_active.json'),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          ));
      final page = await clientWith(adapter, apiKey: 'k').fetchActiveEvents();
      expect(page.events, isNotEmpty);
      final req = adapter.requests.single;
      expect(req.path, '/api/v1/events/active');
      expect(req.queryParameters, {'limit': 500, 'tz': 'Asia/Dhaka'});
      expect(req.headers['X-API-Key'], 'k');
    });

    test('maps Worker error envelope to EventsApiException', () async {
      final adapter = _FakeAdapter((_) => _json({
            'success': false,
            'error': {'code': 'EVENT_NOT_FOUND', 'message': 'nope'},
          }, status: 404));
      await expectLater(
        clientWith(adapter).fetchStreams('evt_x'),
        throwsA(isA<EventsApiException>()
            .having((e) => e.isNotFound, 'isNotFound', isTrue)
            .having((e) => e.message, 'message', 'nope')),
      );
    });

    test('fetchStreams passes resolve=1 only when asked', () async {
      final adapter = _FakeAdapter((_) => _json({'success': true, 'data': []}));
      final c = clientWith(adapter);
      await c.fetchStreams('evt_1');
      await c.fetchStreams('evt_1', serverResolve: true);
      expect(adapter.requests[0].queryParameters, isEmpty);
      expect(adapter.requests[1].queryParameters, {'resolve': 1});
    });

    test('fetchActiveEvents sends If-None-Match and handles 304 Not Modified', () async {
      var call = 0;
      final adapter = _FakeAdapter((req) {
        call++;
        if (call == 1) {
          return ResponseBody.fromString(
            _fixture('events_active.json'),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
              'etag': ['W/"abc-3"'],
            },
          );
        }
        expect(req.headers['If-None-Match'], 'W/"abc-3"');
        return ResponseBody.fromString('', 304);
      });
      final c = clientWith(adapter);
      final p1 = await c.fetchActiveEvents(useConditionalEtag: true);
      expect(p1.notModified, isFalse);
      expect(p1.events, isNotEmpty);

      final p2 = await c.fetchActiveEvents(useConditionalEtag: true);
      expect(p2.notModified, isTrue);
      expect(p2.events, isEmpty);
    });
  });

  group('WorkerAwareStreamResolver embedded streams', () {
    test('uses embedded direct streams with zero Worker requests', () async {
      final workerAdapter = _FakeAdapter((_) => _json({'success': true, 'data': []}));
      final resolver = WorkerAwareStreamResolver(
        delegate: _NoopDelegate(),
        client: EventsApiClient(
          config: const EventsApiConfig(),
          dio: Dio()..httpClientAdapter = workerAdapter,
        ),
        spResolver: SpResolver(dio: Dio()..httpClientAdapter = workerAdapter),
      );
      final event = SportEvent(
        id: 'evt_emb_1',
        sport: 'Cricket',
        league: 'BBL',
        homeTeam: const Team(name: 'A'),
        awayTeam: const Team(name: 'B'),
        startTime: DateTime.utc(2026, 12, 22, 8, 15),
        links: workerLinkForEvent('evt_emb_1'),
        inlineStreams: const [
          {
            'index': 1,
            'name': 'DRM STREAM',
            'type': 'direct',
            'url': 'https://cdn.example.com/drm.mpd',
            'drm': {'type': 'clearkey', 'kid': 'k1', 'key': 'v1'},
          },
          {
            'index': 2,
            'name': 'DIRECT HD',
            'type': 'direct',
            'url': 'https://cdn.example.com/live.m3u8',
          },
          {
            'index': 3,
            'name': 'EMBED SKIP',
            'type': 'embed',
            'resolverUrl': 'https://embed.example.com',
          },
        ],
      );

      final channels = await resolver.resolveSportEvent(event);
      expect(workerAdapter.requests, isEmpty);
      expect(channels.map((c) => c.name).toList(), ['DIRECT HD', 'DRM STREAM']);
      expect(channels[1].drm?.clearKeys, {'k1': 'v1'});
    });

    test('falls back to Worker resolve=1 only when on-device sp resolution fails', () async {
      final workerAdapter = _FakeAdapter((req) {
        expect(req.path, '/api/v1/events/evt_sp_1/streams');
        expect(req.queryParameters, {'resolve': 1});
        return _json({
          'success': true,
          'data': [
            {
              'index': 1,
              'name': 'SP STREAM',
              'type': 'sp',
              'url': 'https://fallback.example.com/resolved.m3u8',
            },
          ],
        });
      });
      final spAdapter = _FakeAdapter((_) => ResponseBody.fromString('fail', 500));
      final resolver = WorkerAwareStreamResolver(
        delegate: _NoopDelegate(),
        client: EventsApiClient(
          config: const EventsApiConfig(),
          dio: Dio()..httpClientAdapter = workerAdapter,
        ),
        spResolver: SpResolver(dio: Dio()..httpClientAdapter = spAdapter),
      );
      final event = SportEvent(
        id: 'evt_sp_1',
        sport: 'Cricket',
        league: 'BBL',
        homeTeam: const Team(name: 'A'),
        awayTeam: const Team(name: 'B'),
        startTime: DateTime.utc(2026, 12, 22, 8, 15),
        links: workerLinkForEvent('evt_sp_1'),
        inlineStreams: const [
          {
            'index': 1,
            'name': 'SP STREAM',
            'type': 'sp',
            'resolverUrl': 'https://sp-resolver.example.com/?q=1',
          },
        ],
      );

      final channels = await resolver.resolveSportEvent(event);
      expect(spAdapter.requests, hasLength(1));
      expect(workerAdapter.requests, hasLength(1));
      expect(channels.single.streamUrl, 'https://fallback.example.com/resolved.m3u8');
    });
  });
}
