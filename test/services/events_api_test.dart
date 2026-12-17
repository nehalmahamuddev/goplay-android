import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/events_api_config.dart';
import 'package:goplay/services/events_api/dto/event_dto.dart';
import 'package:goplay/services/events_api/dto/stream_dto.dart';
import 'package:goplay/services/events_api/events_api_client.dart';
import 'package:goplay/services/events_api/events_api_exception.dart';
import 'package:goplay/services/events_api/sp_resolver.dart';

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
    EventsApiClient clientWith(_FakeAdapter a, {String? apiKey}) => EventsApiClient(
          config: EventsApiConfig(apiKey: apiKey),
          dio: Dio()..httpClientAdapter = a,
        );

    test('fetchActiveEvents parses envelope and sends tz/limit/key', () async {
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
}
