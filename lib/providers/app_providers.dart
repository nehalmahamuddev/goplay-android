import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../core/constants.dart';
import '../services/supabase_service.dart';
import '../services/cache_service.dart';
import '../services/catalog/catalog_repository.dart';
import '../services/catalog/remote_catalog_adapter.dart';
import '../services/category_m3u_service.dart';
import '../services/sync_service.dart';
import '../services/analytics_service.dart';
import '../models/channel.dart';
import '../models/event.dart';
import '../models/category.dart';
import '../models/announcement.dart';
import '../models/hero_banner_item.dart';
import '../models/app_ui_config.dart';
import '../models/nav_destination.dart';
import 'theme_provider.dart';
import 'events_api_providers.dart';

class CatalogRevisions {
  final int channels;
  final int categories;
  final int events;
  final int announcements;
  final int heroBanners;
  final int uiConfig;

  const CatalogRevisions({
    this.channels = 0,
    this.categories = 0,
    this.events = 0,
    this.announcements = 0,
    this.heroBanners = 0,
    this.uiConfig = 0,
  });

  CatalogRevisions bump(Set<CatalogSection> sections) {
    return CatalogRevisions(
      channels: sections.contains(CatalogSection.channels)
          ? channels + 1
          : channels,
      categories: sections.contains(CatalogSection.categories)
          ? categories + 1
          : categories,
      events: sections.contains(CatalogSection.events) ? events + 1 : events,
      announcements: sections.contains(CatalogSection.announcements)
          ? announcements + 1
          : announcements,
      heroBanners: sections.contains(CatalogSection.heroBanners)
          ? heroBanners + 1
          : heroBanners,
      uiConfig: sections.contains(CatalogSection.uiConfig)
          ? uiConfig + 1
          : uiConfig,
    );
  }
}

class CatalogRevisionsNotifier extends Notifier<CatalogRevisions> {
  @override
  CatalogRevisions build() => const CatalogRevisions();

  void bump(Set<CatalogSection> sections) {
    if (sections.isEmpty) return;
    state = state.bump(sections);
  }
}

// ─── Core Service & Repository Providers ─────────────────────
final supabaseServiceProvider = Provider<SupabaseService>((ref) {
  try {
    return SupabaseService(Supabase.instance.client);
  } catch (_) {
    return SupabaseService();
  }
});

final cacheServiceProvider = Provider<CacheService>((ref) {
  return CacheService();
});

final catalogStoreProvider = Provider<CatalogStore>((ref) {
  return ref.watch(cacheServiceProvider);
});

final preferencesStoreProvider = Provider<PreferencesStore>((ref) {
  return ref.watch(cacheServiceProvider);
});

final remoteCatalogAdapterProvider = Provider<RemoteCatalogAdapter>((ref) {
  return SupabaseRemoteCatalogAdapter(
    supabase: ref.watch(supabaseServiceProvider),
  );
});

final categoryM3uSyncServiceProvider = Provider<CategoryM3uSyncService>((ref) {
  final store = ref.watch(catalogStoreProvider);
  return CategoryM3uSyncService(
    cache: store,
    edgeProxyBaseUrl: AppConstants.edgeProxyUrl,
  );
});

final catalogRevisionsProvider =
    NotifierProvider<CatalogRevisionsNotifier, CatalogRevisions>(
  CatalogRevisionsNotifier.new,
);

final catalogRepositoryProvider = Provider<CatalogRepository>((ref) {
  return CatalogRepository(
    store: ref.watch(catalogStoreProvider),
    remote: ref.watch(remoteCatalogAdapterProvider),
    m3uSync: ref.watch(categoryM3uSyncServiceProvider),
    onSectionsChanged: (sections) {
      ref.read(catalogRevisionsProvider.notifier).bump(sections);
    },
  );
});

final syncServiceProvider = Provider<SyncService>((ref) {
  return SyncService(
    ref.watch(catalogRepositoryProvider),
    onInvalidateChannels: () {
      ref.read(catalogRevisionsProvider.notifier).bump({
        CatalogSection.channels,
        CatalogSection.categories,
      });
    },
  );
});

final analyticsServiceProvider = Provider<AnalyticsService>((ref) {
  final service = AnalyticsService();
  ref.onDispose(() {
    service.dispose();
  });
  return service;
});

/// Startup provider to trigger the background synchronization process.
final appSyncProvider = FutureProvider<void>((ref) async {
  final workerEnabled = ref.read(eventsApiConfigProvider).enabled;
  await ref.watch(catalogRepositoryProvider).sync(includeEvents: !workerEnabled);
});

/// Dynamic App UI Configuration Provider (cache-first, reactive on sync/reset).
final uiConfigProvider = Provider<AppUiConfig>((ref) {
  ref.watch(catalogRevisionsProvider.select((r) => r.uiConfig));
  return ref.watch(catalogRepositoryProvider).loadUiConfig();
});

/// Reactive Theme Provider that responds instantly to user selections or cloud updates
final appThemeProvider = Provider<ThemeData>((ref) {
  return ref.watch(activeAppThemeProvider);
});

// ─── Raw Channels (unfiltered, unified DB + Category M3U) ──────
final rawChannelsProvider = FutureProvider<List<Channel>>((ref) async {
  ref.watch(catalogRevisionsProvider.select((r) => r.channels));
  return ref.watch(catalogRepositoryProvider).loadChannels();
});

// ─── Channels (Filtered by active status and active categories) ──
final channelsProvider = FutureProvider<List<Channel>>((ref) async {
  final rawChannels = await ref.watch(rawChannelsProvider.future);
  final categories = await ref.watch(categoriesProvider.future);

  final activeCategoryIds =
      categories.where((c) => c.active).map((c) => c.id).toSet();

  // Strict mode: Only show active channels belonging to an explicitly active category
  return rawChannels.where((ch) {
    if (!ch.isLive) return false;
    final cat = ch.category;
    return cat != null && cat.isNotEmpty && activeCategoryIds.contains(cat);
  }).toList();
});

final trendingChannelsProvider = FutureProvider<List<Channel>>((ref) async {
  final channels = await ref.watch(channelsProvider.future);
  return ref
      .watch(catalogRepositoryProvider)
      .loadTrendingChannels(liveCatalog: channels);
});

/// Single O(n) grouping pass over the channel list.
final channelsByCategoryMapProvider =
    Provider<AsyncValue<Map<String, List<Channel>>>>((ref) {
  return ref
      .watch(channelsProvider)
      .whenData(CatalogRepository.groupChannelsByCategory);
});

/// Channels for one tab.
/// Supports 'trending', 'favorite', 'all', and specific category IDs.
final channelsByCategoryProvider = Provider.autoDispose
    .family<AsyncValue<List<Channel>>, String>((ref, categoryId) {
  if (categoryId == 'trending') {
    return ref.watch(trendingChannelsProvider);
  }
  if (categoryId == 'favorite') {
    return ref.watch(favoriteChannelsProvider);
  }
  if (categoryId == 'all') return ref.watch(channelsProvider);
  return ref
      .watch(channelsByCategoryMapProvider)
      .whenData((grouped) => grouped[categoryId] ?? const <Channel>[]);
});

final channelProvider =
    FutureProvider.family<Channel?, String>((ref, id) async {
  // Read from rawChannelsProvider so favorited/bookmarked channels can still be played
  final channels = await ref.watch(rawChannelsProvider.future);
  try {
    return channels.firstWhere((ch) => ch.id == id);
  } catch (_) {
    return null;
  }
});

// ─── Events ─────────────────────────────────────────────────────
final eventCategoriesProvider = FutureProvider<Map<String, String>>((ref) async {
  // Worker API events already embed `categoryLogo`, so skip the legacy
  // `event_cats.txt` fetch when the Worker is enabled.
  if (ref.watch(eventsApiConfigProvider.select((c) => c.enabled))) {
    return const <String, String>{};
  }
  return ref.watch(catalogRepositoryProvider).loadEventCategories();
});

/// Event feed. Worker API (stale-while-revalidate + polling) by default, with
/// the legacy direct-PlayZ catalog path as kill-switch/fallback. See
/// [EventsNotifier].
final eventsProvider =
    AsyncNotifierProvider<EventsNotifier, List<SportEvent>>(EventsNotifier.new);

// ─── Active Playback Session Flag ──────────────────────────────
/// Tracks whether any [PlayerScreen] Playback Session is currently mounted.
/// Reference-counted so overlapping route transitions never clear an active
/// session early.
class PlayerActiveNotifier extends Notifier<bool> {
  int _activeCount = 0;

  @override
  bool build() => false;

  void enterPlayer() {
    _activeCount++;
    if (!ref.mounted) return;
    if (!state) state = true;
  }

  void exitPlayer() {
    if (_activeCount > 0) _activeCount--;
    if (!ref.mounted) return;
    if (_activeCount == 0 && state) state = false;
  }
}

final isPlayerActiveProvider =
    NotifierProvider<PlayerActiveNotifier, bool>(PlayerActiveNotifier.new);

/// Tick cadence for [eventClockTickerProvider] (overridable in tests).
final eventClockTickIntervalProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 5),
);

// ─── Real-Time Clock Ticker (Drives 0ms Lifecycle Transitions) ──
/// Emits a tick every 5 seconds to transition fixtures (Upcoming -> Live -> Ended)
/// dynamically without waiting for network polling or screen rebuilds.
///
/// Pauses completely while [isPlayerActiveProvider] is `true` so offscreen
/// Live Event providers do zero background sorting during Full View playback,
/// and emits an immediate catch-up tick when playback ends.
final eventClockTickerProvider = StreamProvider<DateTime>((ref) {
  final interval = ref.watch(eventClockTickIntervalProvider);
  final controller = StreamController<DateTime>();
  Timer? timer;

  void stopTimer() {
    timer?.cancel();
    timer = null;
  }

  void startTimer() {
    stopTimer();
    timer = Timer.periodic(interval, (_) {
      if (!controller.isClosed) {
        controller.add(DateTime.now().toUtc());
      }
    });
  }

  if (!ref.read(isPlayerActiveProvider)) {
    startTimer();
  }

  ref.listen<bool>(isPlayerActiveProvider, (previous, next) {
    if (next) {
      stopTimer();
    } else if (previous == true) {
      if (!controller.isClosed) {
        controller.add(DateTime.now().toUtc());
      }
      startTimer();
    }
  });

  ref.onDispose(() {
    stopTimer();
    controller.close();
  });

  return controller.stream;
});

bool _hasPlayableSource(SportEvent e) =>
    e.channels.isNotEmpty || (e.links != null && e.links!.isNotEmpty);

final liveEventsProvider = FutureProvider<List<SportEvent>>((ref) async {
  ref.watch(eventClockTickerProvider);
  final events = await ref.watch(eventsProvider.future);
  final list = events.where((e) => e.isLive && !e.isEnded).toList();

  // PlayZ TV live sorting architecture:
  // 1. Playable links first when available
  // 2. Priority descending (higher priority first)
  // 3. HOT/Featured matches next
  // 4. Earliest start time
  list.sort((a, b) {
    final playA = _hasPlayableSource(a);
    final playB = _hasPlayableSource(b);
    if (playA != playB) return playB ? 1 : -1;

    final priorityCmp = b.sortOrder.compareTo(a.sortOrder);
    if (priorityCmp != 0) return priorityCmp;

    if (a.isFeatured != b.isFeatured) {
      return b.isFeatured ? 1 : -1;
    }

    return a.startTime.compareTo(b.startTime);
  });
  return list;
});

final upcomingEventsProvider = FutureProvider<List<SportEvent>>((ref) async {
  ref.watch(eventClockTickerProvider);
  final events = await ref.watch(eventsProvider.future);
  final list = events.where((e) => e.isUpcoming && !e.isEnded).toList();
  list.sort((a, b) {
    final timeCmp = a.startTime.compareTo(b.startTime);
    if (timeCmp != 0) return timeCmp;
    return a.sortOrder.compareTo(b.sortOrder);
  });
  return list;
});

final featuredEventsProvider = Provider<AsyncValue<List<SportEvent>>>((ref) {
  ref.watch(eventClockTickerProvider);
  final eventsState = ref.watch(eventsProvider);
  return eventsState.whenData(
    (events) => events.where((e) => e.isFeatured && !e.isEnded).toList(),
  );
});

final todayEventsProvider = Provider<AsyncValue<List<SportEvent>>>((ref) {
  ref.watch(eventClockTickerProvider);
  final eventsState = ref.watch(eventsProvider);
  return eventsState.whenData((events) {
    final list = events.where((e) {
      if (e.isEnded) return false;
      return e.isLive || e.lifecycleStatus == EventLifecycleStatus.todays;
    }).toList();

    // Sort: Hot (isFeatured) first, then Live, then sortOrder ascending, then earliest startTime
    list.sort((a, b) {
      if (a.isFeatured != b.isFeatured) {
        return b.isFeatured ? 1 : -1;
      }
      if (a.isLive != b.isLive) {
        return a.isLive ? -1 : 1;
      }
      final orderCmp = a.sortOrder.compareTo(b.sortOrder);
      if (orderCmp != 0) return orderCmp;
      return a.startTime.compareTo(b.startTime);
    });
    return list;
  });
});

final tomorrowEventsProvider = Provider<AsyncValue<List<SportEvent>>>((ref) {
  ref.watch(eventClockTickerProvider);
  final eventsState = ref.watch(eventsProvider);
  return eventsState.whenData((events) {
    final list = events
        .where((e) => e.lifecycleStatus == EventLifecycleStatus.tomorrow && !e.isEnded)
        .toList();
    list.sort((a, b) {
      final timeCmp = a.startTime.compareTo(b.startTime);
      if (timeCmp != 0) return timeCmp;
      return a.sortOrder.compareTo(b.sortOrder);
    });
    return list;
  });
});

final endedEventsProvider = Provider<AsyncValue<List<SportEvent>>>((ref) {
  ref.watch(eventClockTickerProvider);
  final eventsState = ref.watch(eventsProvider);
  return eventsState.whenData((events) {
    final list = events.where((e) => e.isEnded).toList();
    list.sort((a, b) => b.startTime.compareTo(a.startTime));
    return list;
  });
});

final allEventsSortedProvider = Provider<AsyncValue<List<SportEvent>>>((ref) {
  ref.watch(eventClockTickerProvider);
  final eventsState = ref.watch(eventsProvider);
  return eventsState.whenData((events) {
    final list = List<SportEvent>.from(events);
    // Match base APK Lq2/q0: Active (Live -> Today/Tomorrow/Upcoming) before Ended.
    list.sort((a, b) {
      if (a.isEnded != b.isEnded) return a.isEnded ? 1 : -1;
      if (a.isLive != b.isLive) return a.isLive ? -1 : 1;
      if (a.isFeatured != b.isFeatured) return b.isFeatured ? 1 : -1;
      final priorityCmp = b.sortOrder.compareTo(a.sortOrder);
      if (priorityCmp != 0) return priorityCmp;
      return a.isEnded
          ? b.startTime.compareTo(a.startTime)
          : a.startTime.compareTo(b.startTime);
    });
    return list;
  });
});

/// Sport category bucket with logo and per-status event counts (`Yyc/d` in base APK).
class SportCategoryGroup {
  final String name;
  final String? logoUrl;
  final int totalCount;
  final int liveCount;
  final int todayCount;
  final int tomorrowCount;
  final int upcomingCount;
  final int endedCount;

  const SportCategoryGroup({
    required this.name,
    this.logoUrl,
    required this.totalCount,
    required this.liveCount,
    required this.todayCount,
    required this.tomorrowCount,
    required this.upcomingCount,
    required this.endedCount,
  });
}

// ─── Sorted Sport Categories (cached, not recomputed on chip tap) ─────
const List<String> _popularSportsPriority = [
  'Cricket', 'Football', 'Motorsports', 'Motorsport', 'Formula 1',
  'Tennis', 'Golf', 'Volleyball', 'Basketball', 'Boxing',
  'Baseball', 'Rugby', 'American Football', 'Cycling',
];

int _sportPriorityIndex(String sport) {
  final lower = sport.trim().toLowerCase();
  for (int i = 0; i < _popularSportsPriority.length; i++) {
    if (_popularSportsPriority[i].toLowerCase() == lower) return i;
  }
  return 999;
}

final sportCategoryGroupsProvider =
    Provider<AsyncValue<List<SportCategoryGroup>>>((ref) {
  ref.watch(eventClockTickerProvider);
  final eventsState = ref.watch(eventsProvider);
  final catLogos = ref.watch(eventCategoriesProvider).value ?? const <String, String>{};

  return eventsState.whenData((events) {
    final buckets = <String, List<SportEvent>>{};
    final resolvedLogos = <String, String>{};

    // Build case-insensitive lookup over event_cats.txt entries
    final catLogoLower = <String, String>{
      for (final entry in catLogos.entries)
        entry.key.trim().toLowerCase(): entry.value,
    };

    for (final e in events) {
      final sport = e.sport.trim();
      if (sport.isEmpty) continue;
      buckets.putIfAbsent(sport, () => []).add(e);

      if (!resolvedLogos.containsKey(sport)) {
        final bySport = catLogoLower[sport.toLowerCase()];
        final byLeague = e.league.isNotEmpty
            ? catLogoLower[e.league.trim().toLowerCase()]
            : null;
        final logo = bySport ??
            byLeague ??
            (e.categoryLogo?.trim().isNotEmpty == true ? e.categoryLogo!.trim() : null);
        if (logo != null && logo.isNotEmpty) {
          resolvedLogos[sport] = logo;
        }
      }
    }

    SportCategoryGroup summarize(String name, List<SportEvent> items, {String? logoUrl}) {
      int live = 0, today = 0, tomorrow = 0, upcoming = 0, ended = 0;
      for (final e in items) {
        if (e.isEnded) {
          ended++;
        } else if (e.isLive) {
          live++;
          today++;
        } else {
          upcoming++;
          final ls = e.lifecycleStatus;
          if (ls == EventLifecycleStatus.todays) {
            today++;
          } else if (ls == EventLifecycleStatus.tomorrow) {
            tomorrow++;
          }
        }
      }
      return SportCategoryGroup(
        name: name,
        logoUrl: logoUrl,
        totalCount: items.length,
        liveCount: live,
        todayCount: today,
        tomorrowCount: tomorrow,
        upcomingCount: upcoming,
        endedCount: ended,
      );
    }

    final sortedNames = buckets.keys.toList()
      ..sort((a, b) {
        final pA = _sportPriorityIndex(a);
        final pB = _sportPriorityIndex(b);
        if (pA != pB) return pA.compareTo(pB);
        return a.compareTo(b);
      });

    return [
      summarize('All', events),
      for (final name in sortedNames)
        summarize(name, buckets[name]!, logoUrl: resolvedLogos[name]),
    ];
  });
});

final sortedSportCategoriesProvider = Provider<AsyncValue<List<String>>>((ref) {
  return ref.watch(sportCategoryGroupsProvider).whenData(
        (groups) => groups.map((g) => g.name).toList(growable: false),
      );
});

List<SportEvent> _filterEventsBySport(List<SportEvent> allEvents, String sport) {
  final target = sport.trim().toLowerCase();
  if (target == 'all' || target.isEmpty) return allEvents;
  return allEvents
      .where((e) => e.sport.trim().toLowerCase() == target)
      .toList();
}

// ─── Filtered Events by Sport across all tabs ────────────────────────
final filteredAllEventsProvider = Provider.autoDispose
    .family<AsyncValue<List<SportEvent>>, String>((ref, sport) {
  return ref
      .watch(allEventsSortedProvider)
      .whenData((allEvents) => _filterEventsBySport(allEvents, sport));
});

final filteredLiveEventsProvider = Provider.autoDispose
    .family<AsyncValue<List<SportEvent>>, String>((ref, sport) {
  return ref
      .watch(liveEventsProvider)
      .whenData((allEvents) => _filterEventsBySport(allEvents, sport));
});

final filteredTodayEventsProvider = Provider.autoDispose
    .family<AsyncValue<List<SportEvent>>, String>((ref, sport) {
  return ref
      .watch(todayEventsProvider)
      .whenData((allEvents) => _filterEventsBySport(allEvents, sport));
});

final filteredTomorrowEventsProvider =
    Provider<AsyncValue<List<SportEvent>>>((ref) {
  final sport = ref.watch(selectedSportFilterProvider);
  return ref
      .watch(tomorrowEventsProvider)
      .whenData((allEvents) => _filterEventsBySport(allEvents, sport));
});

final filteredUpcomingEventsProvider =
    Provider<AsyncValue<List<SportEvent>>>((ref) {
  final sport = ref.watch(selectedSportFilterProvider);
  return ref
      .watch(upcomingEventsProvider)
      .whenData((allEvents) => _filterEventsBySport(allEvents, sport));
});

final filteredEndedEventsProvider =
    Provider<AsyncValue<List<SportEvent>>>((ref) {
  final sport = ref.watch(selectedSportFilterProvider);
  return ref
      .watch(endedEventsProvider)
      .whenData((allEvents) => _filterEventsBySport(allEvents, sport));
});

// ─── Categories ───────────────────────────────────────────────
final categoriesProvider = FutureProvider<List<Category>>((ref) async {
  ref.watch(catalogRevisionsProvider.select((r) => r.categories));
  return ref.watch(catalogRepositoryProvider).loadCategories();
});

final activeCategoriesWithCountsProvider = Provider<AsyncValue<List<(Category, int)>>>((ref) {
  final categoriesAsync = ref.watch(categoriesProvider);
  final groupedAsync = ref.watch(channelsByCategoryMapProvider);

  if (categoriesAsync.isLoading || groupedAsync.isLoading) {
    return const AsyncValue.loading();
  }
  if (categoriesAsync.hasError) {
    return AsyncValue.error(categoriesAsync.error!, categoriesAsync.stackTrace!);
  }
  if (groupedAsync.hasError) {
    return AsyncValue.error(groupedAsync.error!, groupedAsync.stackTrace!);
  }

  final categories = categoriesAsync.requireValue;
  final grouped = groupedAsync.requireValue;

  // Counts come straight from the shared grouping map — no extra scan.
  final list = <(Category, int)>[];
  for (final cat in categories) {
    final count = grouped[cat.id]?.length ?? 0;
    if (count > 0 && cat.active) {
      list.add((cat, count));
    }
  }

  list.sort((a, b) {
    final byOrder = a.$1.sortOrder.compareTo(b.$1.sortOrder);
    // Stable, deterministic ordering when sort_order collides, otherwise the
    // tab order can shuffle between syncs and desync the TabController.
    return byOrder != 0 ? byOrder : a.$1.id.compareTo(b.$1.id);
  });

  return AsyncValue.data(list);
});

// ─── Announcements & Hero Banners ─────────────────────────────
final announcementsProvider = FutureProvider<List<Announcement>>((ref) async {
  ref.watch(catalogRevisionsProvider.select((r) => r.announcements));
  return ref.watch(catalogRepositoryProvider).loadAnnouncements();
});

final heroBannersProvider = FutureProvider<List<HeroBannerItem>>((ref) async {
  ref.watch(catalogRevisionsProvider.select((r) => r.heroBanners));
  return ref.watch(catalogRepositoryProvider).loadHeroBanners();
});

// ─── Search ───────────────────────────────────────────────────
final searchQueryProvider = NotifierProvider<SearchQueryNotifier, String>(
  SearchQueryNotifier.new,
);

class SearchQueryNotifier extends Notifier<String> {
  @override
  String build() => '';

  void update(String query) => state = query;
}

final filteredChannelsProvider =
    FutureProvider.family<List<Channel>, String>((ref, query) async {
  if (query.isEmpty) return const [];
  final channels = await ref.watch(channelsProvider.future);
  final lowerQuery = query.toLowerCase();
  // Uses the cached per-channel search index instead of allocating four
  // lowercase strings per channel on every query.
  return channels.where((ch) => ch.searchIndex.contains(lowerQuery)).toList();
});

final filteredEventsProvider =
    FutureProvider.family<List<SportEvent>, String>((ref, query) async {
  if (query.isEmpty) return const [];
  final events = await ref.watch(eventsProvider.future);
  final lowerQuery = query.toLowerCase();
  return events.where((e) {
    return e.league.toLowerCase().contains(lowerQuery) ||
        e.sport.toLowerCase().contains(lowerQuery) ||
        e.homeTeam.name.toLowerCase().contains(lowerQuery) ||
        e.awayTeam.name.toLowerCase().contains(lowerQuery);
  }).toList();
});

// ─── Selected Category ───────────────────────────────────────
final selectedCategoryProvider =
    NotifierProvider<SelectedCategoryNotifier, String>(
  SelectedCategoryNotifier.new,
);

class SelectedCategoryNotifier extends Notifier<String> {
  @override
  String build() => 'all';

  void select(String category) => state = category;
}

// ─── User Preference: Show Trending Tab ──────────────────────────
final showTrendingTabProvider =
    NotifierProvider<ShowTrendingTabNotifier, bool>(
  ShowTrendingTabNotifier.new,
);

class ShowTrendingTabNotifier extends Notifier<bool> {
  @override
  bool build() {
    return ref.read(preferencesStoreProvider).getShowTrendingTabUserPref();
  }

  Future<void> toggle(bool enabled) async {
    state = enabled;
    await ref.read(preferencesStoreProvider).saveShowTrendingTabUserPref(enabled);
  }
}

// ─── User Preference: Show Live Tab Counter ──────────────────────
final showLiveTabCounterProvider =
    NotifierProvider<ShowLiveTabCounterNotifier, bool>(
  ShowLiveTabCounterNotifier.new,
);

class ShowLiveTabCounterNotifier extends Notifier<bool> {
  @override
  bool build() {
    return ref.read(preferencesStoreProvider).getShowLiveTabCounterUserPref();
  }

  Future<void> toggle(bool enabled) async {
    state = enabled;
    await ref.read(preferencesStoreProvider).saveShowLiveTabCounterUserPref(enabled);
  }
}

// ─── User Preference: Show Sport Category Icons ──────────────────
final showSportCategoryIconsProvider =
    NotifierProvider<ShowSportCategoryIconsNotifier, bool>(
  ShowSportCategoryIconsNotifier.new,
);

class ShowSportCategoryIconsNotifier extends Notifier<bool> {
  @override
  bool build() {
    return ref.read(preferencesStoreProvider).getShowSportCategoryIconsUserPref();
  }

  Future<void> toggle(bool enabled) async {
    state = enabled;
    await ref.read(preferencesStoreProvider).saveShowSportCategoryIconsUserPref(enabled);
  }
}

// ─── User Preference: Show Sport Category Counters ───────────────
final showSportCategoryCountersProvider =
    NotifierProvider<ShowSportCategoryCountersNotifier, bool>(
  ShowSportCategoryCountersNotifier.new,
);

class ShowSportCategoryCountersNotifier extends Notifier<bool> {
  @override
  bool build() {
    return ref.read(preferencesStoreProvider).getShowSportCategoryCountersUserPref();
  }

  Future<void> toggle(bool enabled) async {
    state = enabled;
    await ref
        .read(preferencesStoreProvider)
        .saveShowSportCategoryCountersUserPref(enabled);
  }
}

// ─── User Preference: Navigation Tabs ───────────────────────────
final customNavTabsProvider =
    NotifierProvider<CustomNavTabsNotifier, List<NavDestination>>(
  CustomNavTabsNotifier.new,
);

class CustomNavTabsNotifier extends Notifier<List<NavDestination>> {
  @override
  List<NavDestination> build() {
    final ids = ref.read(preferencesStoreProvider).getCustomNavTabsUserPref();
    return ids.map(NavDestination.fromId).toList();
  }

  Future<bool> setTabs(List<NavDestination> tabs) async {
    if (tabs.length < 3 || tabs.length > 5) return false;
    state = List<NavDestination>.unmodifiable(tabs);
    await ref.read(preferencesStoreProvider).saveCustomNavTabsUserPref(
      tabs.map((t) => t.id).toList(),
    );
    return true;
  }

  Future<void> resetToDefault() async {
    state = List<NavDestination>.unmodifiable(NavDestination.defaultTabs);
    await ref.read(preferencesStoreProvider).saveCustomNavTabsUserPref(
      NavDestination.defaultTabIds,
    );
  }
}

// ─── User Preference: Default Launch Page ────────────────────────
final defaultLaunchPageProvider =
    NotifierProvider<DefaultLaunchPageNotifier, String>(
  DefaultLaunchPageNotifier.new,
);

class DefaultLaunchPageNotifier extends Notifier<String> {
  @override
  String build() {
    return ref.read(preferencesStoreProvider).getDefaultLaunchPageUserPref();
  }

  Future<void> setLaunchPage(String page) async {
    state = page;
    await ref.read(preferencesStoreProvider).saveDefaultLaunchPageUserPref(page);
  }
}

// ─── User Preference: Last Active Nav Tab ─────────────────────────
final lastActiveNavTabProvider =
    NotifierProvider<LastActiveNavTabNotifier, String>(
  LastActiveNavTabNotifier.new,
);

class LastActiveNavTabNotifier extends Notifier<String> {
  @override
  String build() {
    return ref.read(preferencesStoreProvider).getLastActiveNavTabUserPref();
  }

  Future<void> setActiveTab(String tab) async {
    if (state == tab) return;
    state = tab;
    await ref.read(preferencesStoreProvider).saveLastActiveNavTabUserPref(tab);
  }
}

/// Resolves a relevant Material sport icon for a given sport name or category.
IconData getSportCategoryIcon(String sport) {
  final s = sport.trim().toLowerCase();
  if (s == 'all') return Icons.sports_rounded;
  if (s.contains('cricket')) return Icons.sports_cricket_rounded;
  if (s.contains('football') || s.contains('soccer')) return Icons.sports_soccer_rounded;
  if (s.contains('motor') || s.contains('racing') || s.contains('formula') || s.contains('f1')) {
    return Icons.sports_motorsports_rounded;
  }
  if (s.contains('tennis') || s.contains('badminton') || s.contains('ping pong') || s.contains('table tennis')) {
    return Icons.sports_tennis_rounded;
  }
  if (s.contains('basket')) return Icons.sports_basketball_rounded;
  if (s.contains('volley')) return Icons.sports_volleyball_rounded;
  if (s.contains('base')) return Icons.sports_baseball_rounded;
  if (s.contains('golf')) return Icons.sports_golf_rounded;
  if (s.contains('rugby') || s.contains('american football') || s.contains('nfl')) {
    return Icons.sports_rugby_rounded;
  }
  if (s.contains('box') || s.contains('mma') || s.contains('ufc') || s.contains('fight')) {
    return Icons.sports_mma_rounded;
  }
  if (s.contains('wrestl') || s.contains('kabaddi')) return Icons.sports_kabaddi_rounded;
  if (s.contains('cycl') || s.contains('bike')) return Icons.directions_bike_rounded;
  if (s.contains('swim') || s.contains('pool')) return Icons.pool_rounded;
  if (s.contains('dart')) return Icons.adjust_rounded;
  if (s.contains('hockey')) return Icons.sports_hockey_rounded;
  if (s.contains('handball')) return Icons.sports_handball_rounded;
  return Icons.sports_rounded;
}

// ─── Favorites (persisted to Hive) ────────────────────────────
final favoriteChannelIdsProvider =
    NotifierProvider<FavoriteNotifier, Set<String>>(
  FavoriteNotifier.new,
);

class FavoriteNotifier extends Notifier<Set<String>> {
  @override
  Set<String> build() => ref.read(preferencesStoreProvider).getFavoriteChannelIds();

  void toggle(String channelId) {
    final next = <String>{...state};
    if (!next.remove(channelId)) next.add(channelId);
    state = next;
    // Fire-and-forget write; the in-memory memo is updated synchronously so a
    // failed disk write never desyncs the UI within the session.
    ref.read(preferencesStoreProvider).saveFavoriteChannelIds(next);
  }

  bool isFavorite(String channelId) => state.contains(channelId);
}

final favoriteChannelsProvider = Provider<AsyncValue<List<Channel>>>((ref) {
  // Read from rawChannelsProvider so bookmarked channels remain visible even if their category is inactive
  final channelsAsync = ref.watch(rawChannelsProvider);
  final favIds = ref.watch(favoriteChannelIdsProvider);

  return channelsAsync.whenData((channels) {
    return channels.where((ch) => favIds.contains(ch.id)).toList();
  });
});

// ─── Watch History (local) ────────────────────────────────────
final watchHistoryProvider =
    NotifierProvider<WatchHistoryNotifier, List<Channel>>(
  WatchHistoryNotifier.new,
);

class WatchHistoryNotifier extends Notifier<List<Channel>> {
  @override
  List<Channel> build() => [];

  void addChannel(Channel channel) {
    // Remove if exists, then prepend
    final updated = state.where((c) => c.id != channel.id).toList();
    updated.insert(0, channel);
    // Keep only last 20
    state = updated.take(20).toList();
  }
}

// ─── Navigation ───────────────────────────────────────────────
final selectedTabProvider = NotifierProvider<SelectedTabNotifier, int>(
  SelectedTabNotifier.new,
);

class SelectedTabNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void select(int tab) => state = tab;
}

// ─── Selected Sport Filter ────────────────────────────────────
final selectedSportFilterProvider =
    NotifierProvider<SelectedSportFilterNotifier, String>(
  SelectedSportFilterNotifier.new,
);

class SelectedSportFilterNotifier extends Notifier<String> {
  @override
  String build() => 'All';

  void select(String sport) => state = sport;
}




