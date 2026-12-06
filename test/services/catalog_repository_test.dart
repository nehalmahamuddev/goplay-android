import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/announcement.dart';
import 'package:goplay/models/app_ui_config.dart';
import 'package:goplay/models/category.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/models/hero_banner_item.dart';
import 'package:goplay/services/catalog/catalog_repository.dart';
import 'package:goplay/services/catalog/catalog_store.dart';
import 'package:goplay/services/catalog/preferences_store.dart';
import 'package:goplay/services/catalog/remote_catalog_adapter.dart';
import 'package:goplay/services/category_m3u_service.dart';
import 'package:goplay/services/stream_decryptor.dart';

class _FakeRemoteCatalogAdapter implements RemoteCatalogAdapter {
  Map<String, dynamic>? versions;
  List<Channel> channels = const [];
  List<Channel> trending = const [];
  List<Category> categories = const [];
  List<Announcement> announcements = const [];
  List<HeroBannerItem> banners = const [];
  AppUiConfig? uiConfig;
  List<SportEvent> liveEvents = const [];
  Map<String, String> eventCategories = const {};
  List<Channel> playzCategoryChannels = const [];

  int getChannelsCalls = 0;
  int getCategoriesCalls = 0;
  int getTrendingCalls = 0;
  int getCategoryChannelsCalls = 0;
  final StreamController<void> settingsChangesController =
      StreamController<void>.broadcast();

  @override
  Future<Map<String, dynamic>?> getSyncVersions() async => versions;

  @override
  Future<List<Channel>> getChannels({bool onlyLive = true}) async {
    getChannelsCalls++;
    return channels;
  }

  @override
  Future<List<Channel>> getTrendingChannels({
    int limit = 20,
    bool onlyLive = true,
  }) async {
    getTrendingCalls++;
    return trending;
  }

  @override
  Future<List<Channel>> getChannelsByCategory(
    String categoryId, {
    bool onlyLive = true,
  }) async {
    getCategoryChannelsCalls++;
    return channels
        .where((c) => c.category == categoryId && (!onlyLive || c.isLive))
        .toList(growable: false);
  }

  @override
  Future<List<Category>> getCategories() async {
    getCategoriesCalls++;
    return categories;
  }

  @override
  Future<List<Announcement>> getAnnouncements() async => announcements;

  @override
  Future<List<HeroBannerItem>> getHeroBanners() async => banners;

  String? eventsBaseUrl;
  EventsEndpointConfig? eventsEndpointConfig;
  int getEventsBaseUrlCalls = 0;
  int getEventsEndpointConfigCalls = 0;
  int fetchLiveEventsCalls = 0;
  String? lastFetchedEventsBaseUrl;
  List<String>? lastFetchedFallbackBaseUrls;
  final StreamController<String> eventsBaseUrlChangesController =
      StreamController<String>.broadcast();
  final StreamController<EventsEndpointConfig>
      eventsEndpointChangesController =
      StreamController<EventsEndpointConfig>.broadcast();

  @override
  Future<AppUiConfig?> getUiConfig() async => uiConfig;

  @override
  Future<List<SportEvent>> fetchLiveEvents({
    String? baseUrl,
    List<String>? fallbackBaseUrls,
    bool forceRefresh = false,
  }) async {
    fetchLiveEventsCalls++;
    lastFetchedEventsBaseUrl = baseUrl;
    lastFetchedFallbackBaseUrls = fallbackBaseUrls;
    return liveEvents;
  }

  @override
  Future<Map<String, String>> fetchEventCategories({String? baseUrl}) async =>
      eventCategories;

  @override
  Future<String?> getEventsBaseUrl() async {
    getEventsBaseUrlCalls++;
    return eventsBaseUrl;
  }

  @override
  Future<EventsEndpointConfig?> getEventsEndpointConfig() async {
    getEventsEndpointConfigCalls++;
    return eventsEndpointConfig;
  }

  @override
  Future<List<Channel>> fetchPlayzCategoryChannels({
    required String endpoint,
    required String categoryId,
  }) async =>
      playzCategoryChannels;

  @override
  Stream<void> watchAppSettingsChanges() => settingsChangesController.stream;

  @override
  Stream<String> watchEventsBaseUrlChanges() =>
      eventsBaseUrlChangesController.stream;

  @override
  Stream<EventsEndpointConfig> watchEventsEndpointChanges() =>
      eventsEndpointChangesController.stream;
}

Channel _channel(
  String id,
  String name, {
  String category = 'sports',
  bool isLive = true,
  bool isTrending = false,
}) =>
    Channel(
      id: id,
      name: name,
      category: category,
      streamUrl: 'https://cdn.test/$id.m3u8',
      isLive: isLive,
      isTrending: isTrending,
    );

void main() {
  group('CatalogRepository', () {
    test('loadCategoryChannels reads unified merged M3U catalog without remote DB hit', () async {
      final store = InMemoryCatalogStore();
      final remote = _FakeRemoteCatalogAdapter();
      const sports = Category(
        id: 'sports',
        name: 'Sports',
        m3uUrl: 'https://m3u.test/sports.m3u',
        active: true,
      );
      await store.saveLocalCategories([sports]);
      await store.saveLocalChannels([
        _channel('db_stale', 'Old DB Sports', category: 'sports'),
        _channel('db_news', 'News 24', category: 'news'),
      ]);
      await store.saveCategoryM3uChannels('sports', [
        _channel('m3u_ss1', 'Star Sports 1', category: 'sports'),
      ]);
      await store.saveCategoryM3uMeta(
        'sports',
        CategoryM3uMeta(
          m3uUrl: 'https://m3u.test/sports.m3u',
          lastSyncedAt: DateTime.utc(2026, 11, 27, 12),
        ),
      );

      final m3uSync = CategoryM3uSyncService(
        cache: store,
        now: () => DateTime.utc(2026, 11, 27, 12, 0, 5),
        fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
            const CategoryM3uHttpResponse(statusCode: 304),
      );
      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: m3uSync,
        now: () => DateTime.utc(2026, 11, 27, 12, 0, 5),
      );

      final merged = await repo.loadChannels();
      expect(merged.map((c) => c.id), ['db_news', 'm3u_ss1']);

      final sportsChannels =
          await repo.loadCategoryChannels(sports, liveCatalog: merged);
      expect(sportsChannels.single.id, 'm3u_ss1');
      expect(remote.getCategoryChannelsCalls, 0);
    });

    test('sync notifies only updated catalog sections and saveLocalEvents persists sorted order', () async {
      final store = InMemoryCatalogStore();
      final remote = _FakeRemoteCatalogAdapter()
        ..versions = {
          'channels_version': 2,
          'events_version': 3,
          'ui_config_version': 4,
        }
        ..categories = const [
          Category(id: 'news', name: 'News', active: true),
        ]
        ..channels = [_channel('n1', 'News One', category: 'news')]
        ..liveEvents = [
          SportEvent(
            id: 'e2',
            league: 'L2',
            sport: 'Football',
            homeTeam: const Team(name: 'C'),
            awayTeam: const Team(name: 'D'),
            startTime: DateTime.utc(2026, 11, 28, 12),
            endTime: DateTime.utc(2026, 11, 28, 14),
            sortOrder: 10,
          ),
          SportEvent(
            id: 'e1',
            league: 'L1',
            sport: 'Cricket',
            homeTeam: const Team(name: 'A'),
            awayTeam: const Team(name: 'B'),
            startTime: DateTime.utc(2026, 11, 28, 10),
            endTime: DateTime.utc(2026, 11, 28, 12),
            sortOrder: 1,
          ),
        ]
        ..uiConfig = AppUiConfig.defaults();

      final notifications = <Set<CatalogSection>>[];
      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
        onSectionsChanged: notifications.add,
      );

      await repo.sync();

      expect(notifications, hasLength(1));
      expect(
        notifications.single,
        containsAll([
          CatalogSection.channels,
          CatalogSection.categories,
          CatalogSection.events,
          CatalogSection.uiConfig,
        ]),
      );
      expect(store.getLocalEvents().map((e) => e.id), ['e1', 'e2']);

      await repo.saveUiConfig(AppUiConfig.defaults());
      expect(notifications.last, {CatalogSection.uiConfig});

      await repo.clearAllCache();
      expect(notifications.last, CatalogSection.values.toSet());
      expect(store.getLocalChannels(), isEmpty);
    });

    test('watchRemoteCatalogChanges forwards stream events cleanly', () async {
      final store = InMemoryCatalogStore();
      final remote = _FakeRemoteCatalogAdapter();
      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
      );
      addTearDown(remote.settingsChangesController.close);

      var eventsSeen = 0;
      final sub = repo.watchRemoteCatalogChanges().listen((_) => eventsSeen++);
      addTearDown(sub.cancel);

      remote.settingsChangesController.add(null);
      await pumpEventQueue();
      expect(eventsSeen, 1);
    });

    test('InMemoryPreferencesStore keeps user prefs independent from catalog clear', () async {
      final prefs = InMemoryPreferencesStore();
      await prefs.saveFavoriteChannelIds({'c1'});
      await prefs.saveDefaultLaunchPageUserPref('channels');

      expect(prefs.getFavoriteChannelIds(), {'c1'});
      expect(prefs.getDefaultLaunchPageUserPref(), 'channels');
    });

    test('loadTrendingChannels resolves DB and legacy M3U trending rows against active M3U catalog', () async {
      final store = InMemoryCatalogStore();
      final remote = _FakeRemoteCatalogAdapter()
        ..trending = [
          // DB ID replaced locally by an M3U channel with the same name & category
          _channel('somoy_tv', 'Somoy TV', category: 'bangla'),
          // Same display name in a different active category must map to that category
          _channel('toffee_somoy_tv', 'Somoy TV', category: 'toffee'),
          // Duplicate hit for bangla Somoy TV using another ID format must deduplicate
          _channel('m3u_bangla_somoy_tv', 'Somoy TV HD', category: 'bangla'),
          // Missing category on remote row still resolves by normalized name
          Channel(
            id: 'legacy_star_jalsha',
            name: 'STAR JALSHA HD',
            category: null,
            streamUrl: '',
            isLive: true,
          ),
        ];

      final m3uSync = CategoryM3uSyncService(
        cache: store,
        fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
            const CategoryM3uHttpResponse(statusCode: 304),
      );
      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: m3uSync,
      );

      final liveCatalog = [
        _channel('m3u_bangla_44', 'Somoy TV', category: 'bangla'),
        _channel('m3u_toffee_12', 'Somoy TV', category: 'toffee'),
        _channel('m3u_indian_bangla_star_jalsha', 'Star Jalsha', category: 'indian_bangla'),
      ];

      final resolved = await repo.loadTrendingChannels(liveCatalog: liveCatalog);

      expect(
        resolved.map((c) => c.id),
        [
          'm3u_bangla_44',
          'm3u_toffee_12',
          'm3u_indian_bangla_star_jalsha',
        ],
      );
    });

    test('loadTrendingChannels falls back to local isTrending pins when remote matches nothing', () async {
      final store = InMemoryCatalogStore();
      final remote = _FakeRemoteCatalogAdapter()
        ..trending = [
          _channel('removed_channel', 'Deleted Channel', category: 'bangla'),
        ];

      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
      );

      final resolved = await repo.loadTrendingChannels(
        liveCatalog: [
          _channel('local_pin', 'Local Pin', isTrending: true),
          _channel('other', 'Other'),
        ],
      );

      expect(resolved.map((c) => c.id), ['local_pin']);
    });

    test('refreshEventsDirectly uses local events_base_url without querying DB', () async {
      final store = InMemoryCatalogStore();
      await store.saveLocalEventsBaseUrl('https://cached-mirror.example/');

      final remote = _FakeRemoteCatalogAdapter()
        ..liveEvents = [
          SportEvent(
            id: 'ev1',
            sport: 'Football',
            league: 'UCL',
            homeTeam: const Team(name: 'Team A'),
            awayTeam: const Team(name: 'Team B'),
            startTime: DateTime.utc(2026, 11, 28, 15, 0),
            status: 'live',
            links: 'pro/match1.txt',
          ),
        ];

      final changedSections = <CatalogSection>[];
      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
        onSectionsChanged: (s) => changedSections.addAll(s),
      );

      final updated = await repo.refreshEventsDirectly();
      expect(updated, isTrue);
      expect(remote.fetchLiveEventsCalls, 1);
      expect(remote.lastFetchedEventsBaseUrl, 'https://cached-mirror.example/');
      expect(remote.getEventsBaseUrlCalls, 0);
      expect(changedSections, [CatalogSection.events]);

      // Second poll with identical events skips save & UI notification
      final second = await repo.refreshEventsDirectly();
      expect(second, isFalse);
      expect(remote.getEventsBaseUrlCalls, 0);
      expect(changedSections.length, 1);
    });

    test('onRemoteEventsBaseUrlChanged persists new URL locally and immediately refreshes', () async {
      final store = InMemoryCatalogStore();
      await store.saveLocalEventsBaseUrl('https://old.example/');

      final remote = _FakeRemoteCatalogAdapter()
        ..liveEvents = [
          SportEvent(
            id: 'ev2',
            sport: 'Cricket',
            league: 'T20',
            homeTeam: const Team(name: 'IND'),
            awayTeam: const Team(name: 'AUS'),
            startTime: DateTime.utc(2026, 11, 28, 16, 0),
            status: 'live',
            links: 'pro/cricket.txt',
          ),
        ];

      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
      );

      await repo.onRemoteEventsBaseUrlChanged('https://new-admin-domain.shop');
      expect(store.getLocalEventsBaseUrl(), 'https://new-admin-domain.shop/');
      expect(remote.lastFetchedEventsBaseUrl, 'https://new-admin-domain.shop/');
      expect(remote.fetchLiveEventsCalls, 1);
      expect(remote.getEventsBaseUrlCalls, 0);
    });

    test('refreshEventsDirectly falls back to throttled DB check only on error/empty', () async {
      var now = DateTime.utc(2026, 11, 28, 15, 0);
      final store = InMemoryCatalogStore();
      await store.saveLocalEventsBaseUrl('https://down.example/');

      final remote = _FakeRemoteCatalogAdapter()
        ..eventsBaseUrl = 'https://recovered.example/';

      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
        now: () => now,
      );

      await repo.refreshEventsDirectly();
      expect(remote.getEventsBaseUrlCalls, 1);
      expect(store.getLocalEventsBaseUrl(), 'https://recovered.example/');
      expect(remote.lastFetchedEventsBaseUrl, 'https://recovered.example/');

      // Within 2 minute cooldown, subsequent empty fetches do NOT hammer DB
      now = now.add(const Duration(seconds: 30));
      await repo.refreshEventsDirectly();
      expect(remote.getEventsBaseUrlCalls, 1);
    });

    test('loadCategoryChannels strictly prioritizes Direct M3U and never falls back to DB', () async {
      final store = InMemoryCatalogStore();
      final remote = _FakeRemoteCatalogAdapter()
        ..channels = [
          _channel('db_kids', 'Old DB Kids Channel', category: 'kids'),
        ];

      const kidsCategory = Category(
        id: 'kids',
        name: 'Kids',
        type: 'm3u',
        m3uUrl: 'https://m3u.test/kids.m3u',
        active: true,
      );

      await store.saveLocalCategories([kidsCategory]);
      // Simulate stale DB channels stored in cache under 'kids'
      await store.saveLocalChannels([
        _channel('db_kids_cached', 'Stale DB Kids in Cache', category: 'kids'),
      ]);

      var m3uFetchCalled = false;
      final m3uSync = CategoryM3uSyncService(
        cache: store,
        fetcher: (url, {ifNoneMatch, ifModifiedSince}) async {
          m3uFetchCalled = true;
          return const CategoryM3uHttpResponse(
            statusCode: 200,
            body: '#EXTM3U\n#EXTINF:-1 tvg-id="k1",Cartoons Live\nhttps://m3u.test/stream.m3u8',
          );
        },
      );

      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: m3uSync,
      );

      final channels = await repo.loadCategoryChannels(kidsCategory);

      // Must have fetched M3U immediately and returned ONLY M3U channels
      expect(m3uFetchCalled, isTrue);
      expect(channels, hasLength(1));
      expect(channels.single.name, 'Cartoons Live');
      expect(channels.single.id, contains('m3u_kids_'));
      expect(remote.getCategoryChannelsCalls, 0);
    });

    test('sync purges DB channels belonging to active Direct M3U categories from store', () async {
      final store = InMemoryCatalogStore();
      final remote = _FakeRemoteCatalogAdapter()
        ..versions = {'channels_version': 10}
        ..categories = const [
          Category(
            id: 'bangla',
            name: 'Bangla',
            type: 'm3u',
            m3uUrl: 'https://m3u.test/bangla.m3u',
            active: true,
          ),
          Category(
            id: 'music',
            name: 'Music',
            type: 'custom',
            active: true,
          ),
        ]
        ..channels = [
          _channel('b1', 'Bangla Channel from DB', category: 'bangla'),
          _channel('m1', 'Music Channel from DB', category: 'music'),
        ];

      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
      );

      await repo.sync();

      final localDbChannels = store.getLocalChannels();
      // b1 (belonging to Direct M3U 'bangla') must have been expunged
      expect(localDbChannels.map((c) => c.id), ['m1']);
    });

    test('sync persists events_api_url and events_proxy_url and passes direct fallback to live event fetch', () async {
      StreamDecryptor.resetEndpointStateForTest();
      final store = InMemoryCatalogStore();
      final remote = _FakeRemoteCatalogAdapter()
        ..versions = {
          'channels_version': 1,
          'events_version': 8180,
          'events_api_url': 'https://tourniquest.site/',
          'events_proxy_url': 'https://late-star-9f28.test33644.workers.dev/',
          'events_base_url':
              'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
        }
        ..liveEvents = [
          SportEvent(
            id: 'ev_tq_1',
            sport: 'Football',
            league: 'UCL',
            homeTeam: const Team(name: 'Arsenal'),
            awayTeam: const Team(name: 'PSG'),
            startTime: DateTime.utc(2026, 12, 6, 19, 0),
            status: 'live',
            links: 'pro/ucl.txt',
          ),
        ];

      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
      );

      await repo.sync();

      expect(store.getLocalEventsApiUrl(), 'https://tourniquest.site/');
      expect(
        store.getLocalEventsProxyUrl(),
        'https://late-star-9f28.test33644.workers.dev/',
      );
      expect(
        store.getLocalEventsBaseUrl(),
        'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
      );
      expect(
        remote.lastFetchedEventsBaseUrl,
        'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
      );
      expect(
        remote.lastFetchedFallbackBaseUrls,
        ['https://tourniquest.site/'],
      );
      expect(StreamDecryptor.eventsApiUrl, 'https://tourniquest.site/');
      expect(
        StreamDecryptor.eventsProxyUrl,
        'https://late-star-9f28.test33644.workers.dev/',
      );
    });

    test('onRemoteEventsEndpointChanged updates api/proxy URLs and refreshes immediately', () async {
      StreamDecryptor.resetEndpointStateForTest();
      final store = InMemoryCatalogStore();
      await store.saveLocalEventsApiUrl('https://old-api.example/');
      await store.saveLocalEventsProxyUrl('https://old-proxy.example/');
      await store.saveLocalEventsBaseUrl(
        'https://old-proxy.example/https://old-api.example/',
      );

      final remote = _FakeRemoteCatalogAdapter()
        ..liveEvents = [
          SportEvent(
            id: 'ev_rt_1',
            sport: 'Cricket',
            league: 'BPL',
            homeTeam: const Team(name: 'Dhaka'),
            awayTeam: const Team(name: 'Sylhet'),
            startTime: DateTime.utc(2026, 12, 6, 18, 0),
            status: 'live',
          ),
        ];

      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
      );

      await repo.onRemoteEventsEndpointChanged(
        const EventsEndpointConfig(
          apiUrl: 'https://tourniquest.site',
          proxyUrl: 'https://late-star-9f28.test33644.workers.dev',
        ),
      );

      expect(store.getLocalEventsApiUrl(), 'https://tourniquest.site/');
      expect(
        store.getLocalEventsProxyUrl(),
        'https://late-star-9f28.test33644.workers.dev/',
      );
      expect(
        store.getLocalEventsBaseUrl(),
        'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
      );
      expect(remote.fetchLiveEventsCalls, 1);
      expect(
        remote.lastFetchedFallbackBaseUrls,
        ['https://tourniquest.site/'],
      );
    });

    test('refreshEventsDirectly recovers structured api and proxy config when initial fetch is empty', () async {
      StreamDecryptor.resetEndpointStateForTest();
      final store = InMemoryCatalogStore();
      await store.saveLocalEventsBaseUrl('https://dead.example/');

      final remote = _FakeRemoteCatalogAdapter()
        ..eventsEndpointConfig = const EventsEndpointConfig(
          apiUrl: 'https://tourniquest.site/',
          proxyUrl: 'https://late-star-9f28.test33644.workers.dev/',
          baseUrl:
              'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
        );

      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
        now: () => DateTime.utc(2026, 12, 6, 15, 0),
      );

      await repo.refreshEventsDirectly();

      expect(remote.getEventsEndpointConfigCalls, 1);
      expect(store.getLocalEventsApiUrl(), 'https://tourniquest.site/');
      expect(
        store.getLocalEventsProxyUrl(),
        'https://late-star-9f28.test33644.workers.dev/',
      );
      expect(
        remote.lastFetchedEventsBaseUrl,
        'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
      );
      expect(
        remote.lastFetchedFallbackBaseUrls,
        ['https://tourniquest.site/'],
      );
    });

    test('clearAllCache resets event_cats 404 memo and null proxy disables old proxy cleanly', () async {
      StreamDecryptor.resetEndpointStateForTest();
      final store = InMemoryCatalogStore();
      final remote = _FakeRemoteCatalogAdapter();
      final repo = CatalogRepository(
        store: store,
        remote: remote,
        m3uSync: CategoryM3uSyncService(
          cache: store,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async =>
              const CategoryM3uHttpResponse(statusCode: 304),
        ),
      );

      // Simulate proxy disabled while stale events_base_url still holds proxy+api.
      final changed = await repo.applyRemoteEventsEndpoints(
        baseUrl: 'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
        apiUrl: 'https://tourniquest.site/',
        proxyUrl: null,
      );
      expect(changed, isTrue);
      expect(store.getLocalEventsBaseUrl(), 'https://tourniquest.site/');
      expect(store.getLocalEventsProxyUrl(), '');
      expect(repo.getEffectiveEventsCandidateUrls(), ['https://tourniquest.site/']);

      // Simulate proxy-only update enabling worker prefix over existing api_url.
      final proxyEnabled = await repo.applyRemoteEventsEndpoints(
        proxyUrl: 'https://late-star-9f28.test33644.workers.dev/',
      );
      expect(proxyEnabled, isTrue);
      expect(
        store.getLocalEventsBaseUrl(),
        'https://late-star-9f28.test33644.workers.dev/https://tourniquest.site/',
      );

      // Cache a 404 for event_cats.txt, verify skip, then clearAllCache must allow retry.
      var reqCount = 0;
      Future<({int statusCode, String body})> fakeFetch(
        String url,
        Map<String, String> headers,
      ) async {
        reqCount++;
        return (statusCode: 404, body: 'Not Found');
      }

      await StreamDecryptor.fetchEventCategories(httpFetcher: fakeFetch);
      await StreamDecryptor.fetchEventCategories(httpFetcher: fakeFetch);
      expect(reqCount, 1);

      await repo.clearAllCache();
      await StreamDecryptor.fetchEventCategories(httpFetcher: fakeFetch);
      expect(reqCount, 2);
    });
  });
}
