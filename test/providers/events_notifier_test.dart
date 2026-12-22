import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/models/events_api_config.dart';
import 'package:goplay/providers/app_providers.dart';
import 'package:goplay/providers/events_api_providers.dart';
import 'package:goplay/services/catalog/catalog_repository.dart';
import 'package:goplay/services/events_api/events_api_client.dart';
import 'package:goplay/services/events_api/events_snapshot_store.dart';
import 'package:goplay/services/events_api/worker_events_repository.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);
  Future<ResponseBody> Function(int call, RequestOptions options) respond;
  int calls = 0;
  final List<RequestOptions> requests = [];
  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<List<int>>? s, Future<void>? c) {
    requests.add(o);
    return respond(++calls, o);
  }
  @override
  void close({bool force = false}) {}
}

Future<ResponseBody> _ok(List<Map<String, dynamic>> rows, {String? etag}) async =>
    ResponseBody.fromString(
      jsonEncode({
        'updatedAt': '2026-12-22T08:50:30.596Z',
        'events': rows,
      }),
      200,
      headers: {
        Headers.contentTypeHeader: ['text/plain; charset=utf-8'],
        if (etag != null) 'etag': [etag],
      },
    );

Map<String, dynamic> _row(String id, {String status = 'upcoming'}) => {
      'id': id,
      'category': 'Football',
      'eventName': 'L',
      'teamA': 'A $id',
      'teamB': 'B',
      'startTime': '2030-01-01T10:00:00.000Z',
      'status': status,
      'hasStreams': true,
    };

class _FakeCatalog implements CatalogRepository {
  _FakeCatalog(this.events);
  final List<SportEvent> events;
  int loads = 0;
  @override
  Future<List<SportEvent>> loadEvents() async {
    loads++;
    return events;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

SportEvent _legacyEvent() => SportEvent(
      id: 'legacy',
      sport: 'Cricket',
      league: 'x',
      homeTeam: const Team(name: 'L1'),
      awayTeam: const Team(name: 'L2'),
      startTime: DateTime.utc(2030),
    );

ProviderContainer _container({
  required EventsApiConfig config,
  required _Adapter adapter,
  required EventsSnapshotStore store,
  required _FakeCatalog catalog,
}) {
  final repo = WorkerEventsRepository(
    client: EventsApiClient(config: config, dio: Dio()..httpClientAdapter = adapter),
    store: store,
  );
  final c = ProviderContainer(overrides: [
    eventsApiConfigProvider.overrideWithValue(config),
    workerEventsRepositoryProvider.overrideWithValue(repo),
    catalogRepositoryProvider.overrideWithValue(catalog),
  ]);
  addTearDown(c.dispose);
  return c;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const fast = EventsApiConfig(
    listPollInterval: Duration(milliseconds: 60),
    livePollInterval: Duration(milliseconds: 60),
  );

  test('loads from Worker, maps to SportEvent, persists snapshot', () async {
    final store = InMemoryEventsSnapshotStore();
    final c = _container(
      config: const EventsApiConfig(listPollInterval: Duration(minutes: 5), livePollInterval: Duration(minutes: 5)),
      adapter: _Adapter((_, __) => _ok([_row('evt_a')], etag: '"e1"')),
      store: store,
      catalog: _FakeCatalog([_legacyEvent()]),
    );
    final events = await c.read(eventsProvider.future);
    expect(events.single.id, 'evt_a');
    expect(store.read()!.events.single.id, 'evt_a');
    expect(store.read()!.etag, '"e1"');
    expect(store.read()!.feedUrl, EventsApiConfig.defaultEventsFeedUrl);
  });

  test('cold start serves snapshot instantly, then revalidates with persisted ETag', () async {
    final store = InMemoryEventsSnapshotStore();
    await store.write(
      [(await WorkerEventsRepository(
        client: EventsApiClient(
            config: fast,
            dio: Dio()..httpClientAdapter = _Adapter((_, __) => _ok([_row('evt_old')]))),
        store: InMemoryEventsSnapshotStore(),
      ).fetchFresh())
          .single],
      DateTime.now().toUtc(),
      etag: '"persisted-etag"',
      feedUrl: EventsApiConfig.defaultEventsFeedUrl,
    );

    final adapter = _Adapter((_, __) => _ok([_row('evt_new')]));
    final c = _container(
      config: const EventsApiConfig(listPollInterval: Duration(minutes: 5), livePollInterval: Duration(minutes: 5)),
      adapter: adapter,
      store: store,
      catalog: _FakeCatalog([_legacyEvent()]),
    );
    final first = await c.read(eventsProvider.future);
    expect(first.single.id, 'evt_old'); // from snapshot, no network wait

    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(c.read(eventsProvider).value!.single.id, 'evt_new');
    expect(adapter.calls, greaterThanOrEqualTo(1));
    expect(adapter.requests.first.headers['If-None-Match'], '"persisted-etag"');
  });

  test('changing eventsFeedUrl ignores stale snapshot and ETag', () async {
    final store = InMemoryEventsSnapshotStore();
    await store.write(
      [(await WorkerEventsRepository(
        client: EventsApiClient(
            config: fast,
            dio: Dio()..httpClientAdapter = _Adapter((_, __) => _ok([_row('evt_old_url')]))),
        store: InMemoryEventsSnapshotStore(),
      ).fetchFresh())
          .single],
      DateTime.now().toUtc(),
      etag: '"old-url-etag"',
      feedUrl: 'https://old.example.com/event.json',
    );

    final adapter = _Adapter((_, __) => _ok([_row('evt_new_url')]));
    final c = _container(
      config: const EventsApiConfig(
        eventsFeedUrl: 'https://new.example.com/event.json',
        listPollInterval: Duration(minutes: 5),
        livePollInterval: Duration(minutes: 5),
      ),
      adapter: adapter,
      store: store,
      catalog: _FakeCatalog([_legacyEvent()]),
    );
    final events = await c.read(eventsProvider.future);
    expect(events.single.id, 'evt_new_url');
    expect(adapter.requests.single.uri.toString(), 'https://new.example.com/event.json');
    expect(adapter.requests.single.headers['If-None-Match'], isNull);
  });

  test('polls without loading flashes, and pauses while player is active', () async {
    final adapter = _Adapter((n, __) => _ok([_row('evt_$n')]));
    final c = _container(
      config: fast,
      adapter: adapter,
      store: InMemoryEventsSnapshotStore(),
      catalog: _FakeCatalog([_legacyEvent()]),
    );
    var sawLoading = false;
    final ids = <String>[];
    c.listen<AsyncValue<List<SportEvent>>>(eventsProvider, (_, next) {
      if (next.isLoading) sawLoading = true;
      if (next.hasValue) ids.add(next.value!.single.id);
    }, fireImmediately: true);

    await c.read(eventsProvider.future);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ids.toSet().length, greaterThanOrEqualTo(2)); // updated by polling
    expect(sawLoading, isTrue); // only the initial load
    final loadingAfterFirst = ids.length;
    expect(loadingAfterFirst, greaterThan(1));

    c.read(isPlayerActiveProvider.notifier).enterPlayer();
    final callsBefore = adapter.calls;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    // at most one in-flight request may still land after entering the player
    expect(adapter.calls - callsBefore, lessThanOrEqualTo(1));
  });

  test('Worker failure with no snapshot does not use legacy backup by default; recovers on poll', () async {
    final catalog = _FakeCatalog([_legacyEvent()]);
    var allowSuccess = false;
    final adapter = _Adapter((_, __) async {
      if (!allowSuccess) {
        return ResponseBody.fromString('boom', 500);
      }
      return _ok([_row('evt_recovered')]);
    });
    final c = _container(
      config: fast,
      adapter: adapter,
      store: InMemoryEventsSnapshotStore(),
      catalog: catalog,
    );
    final sub = c.listen(eventsProvider, (_, _) {});
    addTearDown(sub.close);

    // Wait for the initial failed build without racing the recovery poll.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(c.read(eventsProvider).hasError, isTrue);
    expect(catalog.loads, 0);

    allowSuccess = true;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(c.read(eventsProvider).value!.single.id, 'evt_recovered');
  });

  test('Worker failure falls back to legacy only when allowLegacyFallback is true', () async {
    final catalog = _FakeCatalog([_legacyEvent()]);
    final adapter = _Adapter((_, __) async => ResponseBody.fromString('boom', 500));
    final c = _container(
      config: const EventsApiConfig(
        allowLegacyFallback: true,
        listPollInterval: Duration(minutes: 5),
        livePollInterval: Duration(minutes: 5),
      ),
      adapter: adapter,
      store: InMemoryEventsSnapshotStore(),
      catalog: catalog,
    );
    final first = await c.read(eventsProvider.future);
    expect(first.single.id, 'legacy');
    expect(catalog.loads, 1);
  });

  test('kill-switch (enabled=false) uses legacy only, never calls Worker', () async {
    final adapter = _Adapter((_, __) => _ok([_row('evt_x')]));
    final catalog = _FakeCatalog([_legacyEvent()]);
    final c = _container(
      config: const EventsApiConfig(enabled: false),
      adapter: adapter,
      store: InMemoryEventsSnapshotStore(),
      catalog: catalog,
    );
    final events = await c.read(eventsProvider.future);
    expect(events.single.id, 'legacy');
    expect(adapter.calls, 0);
  });

  test('refresh() hits Worker; refreshIfStale() respects minInterval', () async {
    final adapter = _Adapter((n, __) => _ok([_row('evt_$n')]));
    final c = _container(
      config: const EventsApiConfig(
        listPollInterval: Duration(minutes: 5),
        livePollInterval: Duration(minutes: 5),
      ),
      adapter: adapter,
      store: InMemoryEventsSnapshotStore(),
      catalog: _FakeCatalog([_legacyEvent()]),
    );
    await c.read(eventsProvider.future);
    expect(adapter.calls, 1);

    // Within minInterval -> no extra call
    await c.read(eventsProvider.notifier).refreshIfStale(
          minInterval: const Duration(minutes: 1),
        );
    expect(adapter.calls, 1);

    // Explicit refresh -> fetches immediately and updates state
    await c.read(eventsProvider.notifier).refresh();
    expect(adapter.calls, 2);
    expect(c.read(eventsProvider).value!.single.id, 'evt_2');
  });
}
