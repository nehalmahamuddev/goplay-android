import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/models/events_api_config.dart';
import 'package:goplay/services/events_api/dto/event_dto.dart';
import 'package:goplay/services/events_api/events_api_client.dart';
import 'package:goplay/services/events_api/sp_resolver.dart';
import 'package:goplay/services/playback/stream_resolver.dart';
import 'package:goplay/services/playback/worker_aware_stream_resolver.dart';

class _LegacyResolver implements StreamResolver {
  int eventCalls = 0;
  @override
  List<Channel>? getCachedChannelStreams(Channel channel) => null;
  @override
  Future<List<Channel>> resolveEncryptedChannel(Channel channel) async => [];
  @override
  List<Channel>? getCachedEventStreams(SportEvent event) => null;
  @override
  Future<List<Channel>> resolveSportEvent(SportEvent event,
      {bool forceRefresh = false}) async {
    eventCalls++;
    return [];
  }

  @override
  Future<Channel> resolveIptvChannel(Channel channel) async => channel;
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);
  final String Function(RequestOptions o) respond;
  final requests = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<List<int>>? s, Future<void>? c) async {
    requests.add(o);
    return ResponseBody.fromString(respond(o), 200, headers: {
      Headers.contentTypeHeader: ['application/json'],
    });
  }

  @override
  void close({bool force = false}) {}
}

SportEvent _workerEvent() => SportEvent(
      id: 'evt_1',
      sport: 'Football',
      league: 'L',
      homeTeam: const Team(name: 'A'),
      awayTeam: const Team(name: 'B'),
      startTime: DateTime.utc(2026, 1, 1),
      links: workerLinkForEvent('evt_1'),
    );

void main() {
  const streamsJson = '''
{"success":true,"data":[
 {"index":1,"name":"SP","type":"sp","resolverUrl":"https://res.dev/?q=1"},
 {"index":2,"name":"DRM","type":"direct","url":"https://a/d.mpd","drm":{"kid":"aa","key":"bb","type":"clearkey"}},
 {"index":3,"name":"PLAIN","type":"direct","url":"https://a/p.m3u8"},
 {"index":4,"name":"EMB","type":"embed","resolverUrl":"https://e/"},
 {"index":5,"name":"NOURL","type":"direct","url":null}
]}''';

  WorkerAwareStreamResolver build({
    required _Adapter api,
    required _Adapter sp,
    required _LegacyResolver legacy,
    DateTime Function()? clock,
  }) {
    return WorkerAwareStreamResolver(
      delegate: legacy,
      client: EventsApiClient(
        config: const EventsApiConfig(),
        dio: Dio()..httpClientAdapter = api,
      ),
      spResolver: SpResolver(dio: Dio()..httpClientAdapter = sp),
      clock: clock,
    );
  }

  test('orders non-DRM direct → sp (device-resolved) → DRM, skips embed', () async {
    final legacy = _LegacyResolver();
    final api = _Adapter((_) => streamsJson);
    final sp = _Adapter((_) =>
        '{"success":true,"playback_url":"https://cdn/x.m3u8|referer=https://r"}');
    final r = build(api: api, sp: sp, legacy: legacy);

    final out = await r.resolveSportEvent(_workerEvent());
    expect(out.map((c) => c.name), ['PLAIN', 'SP', 'DRM']);
    expect(out.map((c) => c.id), ['live_evt_1_0', 'live_evt_1_1', 'live_evt_1_2']);
    expect(out[1].streamUrl, 'https://cdn/x.m3u8');
    expect(out[1].headers['Referer'], 'https://r');
    expect(out[2].drm?.clearKeys, {'aa': 'bb'});
    expect(legacy.eventCalls, 0);
    // on-device success → no server resolve call
    expect(api.requests.where((q) => q.queryParameters['resolve'] == 1), isEmpty);
  });

  test('falls back to server resolve when on-device sp fails', () async {
    final api = _Adapter((o) => o.queryParameters['resolve'] == 1
        ? '{"success":true,"data":[{"index":1,"name":"SP","type":"sp","resolvedOk":true,"url":"https://srv/x.m3u8"}]}'
        : streamsJson);
    final sp = _Adapter((_) => '{"success":false}');
    final out = await build(api: api, sp: sp, legacy: _LegacyResolver())
        .resolveSportEvent(_workerEvent());
    expect(out.map((c) => c.name), ['PLAIN', 'SP', 'DRM']);
    expect(out[1].streamUrl, 'https://srv/x.m3u8');
  });

  test('caches within TTL, refetches after / on forceRefresh', () async {
    var now = DateTime.utc(2026, 1, 1, 12);
    final api = _Adapter((_) => streamsJson);
    final sp = _Adapter((_) => '{"success":true,"playback_url":"https://c/x.m3u8"}');
    final r = build(api: api, sp: sp, legacy: _LegacyResolver(), clock: () => now);
    final ev = _workerEvent();

    await r.resolveSportEvent(ev);
    expect(r.getCachedEventStreams(ev), isNotNull);
    await r.resolveSportEvent(ev);
    expect(api.requests.length, 1);

    await r.resolveSportEvent(ev, forceRefresh: true);
    expect(api.requests.length, 2);

    now = now.add(const Duration(seconds: 26));
    expect(r.getCachedEventStreams(ev), isNull);
  });

  test('non-worker events are delegated to the legacy resolver', () async {
    final legacy = _LegacyResolver();
    final r = build(
        api: _Adapter((_) => streamsJson), sp: _Adapter((_) => '{}'), legacy: legacy);
    final legacyEvent = _workerEvent().copyWith(links: 'pro/abc.txt');
    await r.resolveSportEvent(legacyEvent);
    expect(legacy.eventCalls, 1);
  });
}
