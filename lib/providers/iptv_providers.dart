import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/channel.dart';
import '../models/drm_config.dart';
import '../models/iptv_playlist.dart';
import '../services/iptv/iptv_catalog_index.dart';
import '../services/iptv/iptv_epg_index.dart';
import '../services/iptv/iptv_file_picker_adapter.dart';
import '../services/iptv/iptv_repository.dart';
import '../services/iptv/iptv_source_engine.dart';
import '../services/iptv/iptv_storage_adapter.dart';

// ─── Core Seam Providers (overridable in tests) ────────────────────

final iptvStorageAdapterProvider = Provider<IptvStorageAdapter>(
  (ref) => HiveIptvStorageAdapter(),
);

final iptvSourceEngineProvider = Provider<IptvSourceEngine>(
  (ref) => IptvSourceEngine(),
);

final iptvFilePickerProvider = Provider<IptvFilePickerAdapter>(
  (ref) => const PlatformIptvFilePickerAdapter(),
);

final iptvRepositoryProvider = Provider<IptvRepository>((ref) {
  return IptvRepository(
    storage: ref.watch(iptvStorageAdapterProvider),
    source: ref.watch(iptvSourceEngineProvider),
  );
});

// ─── Home Sort Mode ────────────────────────────────────────────────

/// Playlist Home sort mode: `'default'`, `'newest'`, `'oldest'`, `'asc'`, `'desc'`, `'count'`.
final iptvHomeSortModeProvider =
    NotifierProvider<IptvHomeSortModeNotifier, String>(
  IptvHomeSortModeNotifier.new,
);

class IptvHomeSortModeNotifier extends Notifier<String> {
  @override
  String build() => 'default';

  void setSort(String mode) => state = mode;
}

// ─── Global IPTV Settings (isolated in dedicated IPTV Hive box) ────

final iptvSettingsProvider =
    NotifierProvider<IptvSettingsNotifier, IptvGlobalSettings>(
  IptvSettingsNotifier.new,
);

class IptvSettingsNotifier extends Notifier<IptvGlobalSettings> {
  bool _dirty = false;

  @override
  IptvGlobalSettings build() {
    _dirty = false;
    final repo = ref.watch(iptvRepositoryProvider);
    final initial = repo.loadGlobalSettingsSync();
    if (!repo.isStorageInitialized) {
      Future<void>.microtask(() async {
        final loaded = await repo.loadGlobalSettings();
        if (!_dirty && ref.mounted) {
          state = loaded;
        }
      });
    }
    return initial;
  }

  Future<void> reloadFromStorage() async {
    _dirty = false;
    final loaded = await ref.read(iptvRepositoryProvider).loadGlobalSettings();
    if (ref.mounted) state = loaded;
  }

  Future<void> updateSettings(IptvGlobalSettings next) async {
    _dirty = true;
    state = next;
    await ref.read(iptvRepositoryProvider).saveGlobalSettings(next);
  }

  Future<void> toggleSortCategoriesByCount([bool? value]) async {
    final next = value ?? !state.sortCategoriesByCount;
    await updateSettings(state.copyWith(sortCategoriesByCount: next));
  }

  Future<void> toggleHideAllCategory([bool? value]) async {
    final next = value ?? !state.hideAllCategory;
    await updateSettings(state.copyWith(hideAllCategory: next));
  }

  Future<void> toggleCacheEnabled([bool? value]) async {
    final next = value ?? !state.cacheEnabled;
    await updateSettings(state.copyWith(cacheEnabled: next));
  }

  Future<void> saveBookmarkChoice({
    required bool remember,
    required List<String> categories,
  }) async {
    final normalized = categories.where((e) => e.trim().isNotEmpty).toList();
    await updateSettings(
      state.copyWith(
        rememberBookmarkChoice: remember,
        rememberedCategories:
            remember && normalized.isNotEmpty ? normalized : const ['All'],
      ),
    );
  }

  Future<void> addBookmarkCategory(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    if (state.bookmarkCategories
        .any((c) => c.toLowerCase() == trimmed.toLowerCase())) {
      return;
    }
    await updateSettings(
      state.copyWith(
        bookmarkCategories: [...state.bookmarkCategories, trimmed],
      ),
    );
  }

  Future<void> removeBookmarkCategory(String name) async {
    if (name.toLowerCase() == 'all') return;
    final nextCats = state.bookmarkCategories
        .where((c) => c.toLowerCase() != name.toLowerCase())
        .toList();
    await updateSettings(state.copyWith(bookmarkCategories: nextCats));
  }

  Future<void> setBackgroundMode(
    IptvBackgroundMode mode, {
    String? imagePath,
  }) async {
    await updateSettings(
      state.copyWith(
        backgroundMode: mode,
        backgroundImagePath: imagePath,
        clearBackgroundImagePath: mode != IptvBackgroundMode.customImage,
      ),
    );
  }
}

/// Isolated background config selector so unrelated settings toggles
/// (`cacheEnabled`, `bookmarkCategories`, etc.) never rebuild Home background.
final iptvBackgroundConfigProvider =
    Provider<({IptvBackgroundMode mode, String? imagePath})>((ref) {
  return ref.watch(
    iptvSettingsProvider.select(
      (s) => (mode: s.backgroundMode, imagePath: s.backgroundImagePath),
    ),
  );
});

// ─── Per-Playlist View Configs ─────────────────────────────────────

final iptvViewConfigsProvider =
    NotifierProvider<IptvViewConfigsNotifier, Map<String, IptvViewConfig>>(
  IptvViewConfigsNotifier.new,
);

/// Fine-grained per-playlist view config selector (value-equal [IptvViewConfig]).
final iptvViewConfigForPlaylistProvider =
    Provider.autoDispose.family<IptvViewConfig, String>((ref, playlistId) {
  return ref.watch(
    iptvViewConfigsProvider.select(
      (m) => m[playlistId] ?? m['default'] ?? const IptvViewConfig(),
    ),
  );
});

class IptvViewConfigsNotifier extends Notifier<Map<String, IptvViewConfig>> {
  bool _dirty = false;

  @override
  Map<String, IptvViewConfig> build() {
    _dirty = false;
    final repo = ref.watch(iptvRepositoryProvider);
    final initial = repo.loadViewConfigsSync();
    if (!repo.isStorageInitialized) {
      Future<void>.microtask(() async {
        final loaded = await repo.loadViewConfigs();
        if (!_dirty && ref.mounted) {
          state = loaded;
        }
      });
    }
    return initial;
  }

  Future<void> reloadFromStorage() async {
    _dirty = false;
    final loaded = await ref.read(iptvRepositoryProvider).loadViewConfigs();
    if (ref.mounted) state = loaded;
  }

  IptvViewConfig configFor(String playlistId) {
    return state[playlistId] ?? state['default'] ?? const IptvViewConfig();
  }

  Future<void> setConfig(String playlistId, IptvViewConfig config) async {
    _dirty = true;
    final next = Map<String, IptvViewConfig>.from(state);
    next[playlistId] = config;
    state = next;
    await ref.read(iptvRepositoryProvider).saveViewConfigs(next);
  }

  Future<void> resetPlaylist(String playlistId) async {
    _dirty = true;
    final next = Map<String, IptvViewConfig>.from(state)..remove(playlistId);
    state = next;
    await ref.read(iptvRepositoryProvider).saveViewConfigs(next);
  }

  Future<void> removePlaylists(Iterable<String> ids) async {
    final next = Map<String, IptvViewConfig>.from(state);
    var changed = false;
    for (final id in ids) {
      if (next.remove(id) != null) changed = true;
    }
    if (!changed) return;
    _dirty = true;
    state = next;
  }

  Future<void> resetAll() async {
    _dirty = true;
    state = const {};
    await ref.read(iptvRepositoryProvider).saveViewConfigs(const {});
  }
}

// ─── Isolated IPTV Bookmarks (ADR-0001: never mutates favoritesBox) ─

final iptvBookmarksProvider =
    NotifierProvider<IptvBookmarksNotifier, Map<String, IptvBookmarkItem>>(
  IptvBookmarksNotifier.new,
);

class IptvBookmarksNotifier extends Notifier<Map<String, IptvBookmarkItem>> {
  bool _dirty = false;

  @override
  Map<String, IptvBookmarkItem> build() {
    _dirty = false;
    final repo = ref.watch(iptvRepositoryProvider);
    final initial = repo.loadBookmarksSync();
    if (!repo.isStorageInitialized) {
      Future<void>.microtask(() async {
        final loaded = await repo.loadBookmarks();
        if (!_dirty && ref.mounted) {
          state = loaded;
        }
      });
    }
    return initial;
  }

  Future<void> reloadFromStorage() async {
    _dirty = false;
    final loaded = await ref.read(iptvRepositoryProvider).loadBookmarks();
    if (ref.mounted) state = loaded;
  }

  bool isBookmarked(String channelId) => state.containsKey(channelId);

  Future<void> saveBookmark({
    required Channel channel,
    required String playlistId,
    required String playlistName,
    List<String> categories = const ['All'],
  }) async {
    _dirty = true;
    final cleanCats = categories.where((c) => c.trim().isNotEmpty).toList();
    if (!cleanCats.any((c) => c.toLowerCase() == 'all')) {
      cleanCats.add('All');
    }

    final next = Map<String, IptvBookmarkItem>.from(state);
    next[channel.id] = IptvBookmarkItem(
      channel: channel,
      playlistId: playlistId,
      playlistName: playlistName,
      categories: cleanCats,
      savedAt: DateTime.now(),
    );
    state = next;
    await ref.read(iptvRepositoryProvider).saveBookmarks(next);
  }

  Future<void> removeBookmark(String channelId) async {
    if (!state.containsKey(channelId)) return;
    _dirty = true;
    final next = Map<String, IptvBookmarkItem>.from(state)..remove(channelId);
    state = next;
    await ref.read(iptvRepositoryProvider).saveBookmarks(next);
  }
}

/// Bulk O(1) unmodifiable `Set<String>` of bookmarked IPTV channel IDs.
final iptvBookmarkedChannelIdsProvider = Provider<Set<String>>((ref) {
  final bookmarks = ref.watch(iptvBookmarksProvider);
  if (bookmarks.isEmpty) return const <String>{};
  return Set<String>.unmodifiable(bookmarks.keys);
});

/// Bulk O(1) unmodifiable `Set<String>` of bookmarked IPTV stream URLs.
final iptvBookmarkedUrlsProvider = Provider<Set<String>>((ref) {
  final bookmarks = ref.watch(iptvBookmarksProvider);
  if (bookmarks.isEmpty) return const <String>{};
  final urls = <String>{
    for (final item in bookmarks.values)
      if (item.channel.streamUrl.isNotEmpty) item.channel.streamUrl,
  };
  return Set<String>.unmodifiable(urls);
});

/// Per-channel bookmark selector so toggling one bookmark never rebuilds the
/// entire channel list.
final iptvIsChannelBookmarkedProvider =
    Provider.autoDispose.family<bool, String>((ref, channelId) {
  return ref.watch(
    iptvBookmarksProvider.select((m) => m.containsKey(channelId)),
  );
});

/// Lightweight bookmark count selector for Home menus/badges.
final iptvBookmarkCountProvider = Provider<int>((ref) {
  return ref.watch(iptvBookmarksProvider.select((m) => m.length));
});

// ─── Unified EPG Store (canonical URL-keyed, zero duplicate maps) ──

final iptvEpgProvider = NotifierProvider<IptvEpgNotifier,
    Map<String, Map<String, List<IptvEpgProgramme>>>>(
  IptvEpgNotifier.new,
);

class IptvEpgNotifier
    extends Notifier<Map<String, Map<String, List<IptvEpgProgramme>>>> {
  final Map<String, Future<int>> _inFlightEpg = {};

  @override
  Map<String, Map<String, List<IptvEpgProgramme>>> build() => const {};

  Future<void> loadEpgForPlaylist(
    IptvPlaylist playlist, {
    bool forceRefresh = false,
  }) async {
    final epgUrl = playlist.epgUrl?.trim();
    if (epgUrl == null || epgUrl.isEmpty) return;

    final headers = <String, String>{
      ...playlist.headers,
      if (playlist.userAgent != null && playlist.userAgent!.isNotEmpty)
        'User-Agent': playlist.userAgent!,
    };
    await loadEpgUrl(
      epgUrl,
      key: epgUrl,
      headers: headers.isNotEmpty ? headers : null,
      forceRefresh: forceRefresh,
    );
  }

  /// Lazily loads any saved global EPG sources not yet cached in memory.
  Future<void> ensureGlobalSourcesLoaded() async {
    final saved = ref.read(iptvSavedEpgSourcesProvider);
    if (saved.isEmpty) return;
    final missing = saved
        .where((s) => s.url.trim().isNotEmpty && !state.containsKey(s.url.trim()))
        .toList();
    if (missing.isEmpty) return;
    await Future.wait([
      for (final s in missing) loadEpgUrl(s.url, key: s.url.trim()),
    ]);
  }

  void setEpgForTesting(
    String key,
    Map<String, List<IptvEpgProgramme>> map,
  ) {
    state = {...state, key: map};
  }

  Future<int> loadEpgUrl(
    String epgUrl, {
    String? key,
    Map<String, String>? headers,
    bool forceRefresh = false,
  }) {
    final trimmed = epgUrl.trim();
    if (trimmed.isEmpty) return Future<int>.value(0);
    final storeKey = key ?? trimmed;
    if (!forceRefresh && state[storeKey] != null) {
      return Future<int>.value(state[storeKey]!.length);
    }

    final existing = _inFlightEpg[storeKey];
    if (existing != null && !forceRefresh) return existing;

    final future = () async {
      final parsed = await ref
          .read(iptvRepositoryProvider)
          .fetchEpg(trimmed, headers: headers);
      if (parsed.isNotEmpty && ref.mounted) {
        state = {...state, storeKey: parsed};
      }
      return parsed.length;
    }()
        .whenComplete(() => _inFlightEpg.remove(storeKey));

    _inFlightEpg[storeKey] = future;
    return future;
  }

  void removeKey(String key) {
    if (!state.containsKey(key)) return;
    final next = Map<String, Map<String, List<IptvEpgProgramme>>>.from(state)
      ..remove(key);
    state = next;
  }

  void pruneUnreferencedKeys({
    required Iterable<IptvPlaylist> playlists,
    required Iterable<IptvEpgSource> globalSources,
  }) {
    if (state.isEmpty) return;
    final keep = <String>{
      for (final p in playlists) ...[
        p.id,
        if (p.epgUrl != null && p.epgUrl!.trim().isNotEmpty) p.epgUrl!.trim(),
      ],
      for (final s in globalSources)
        if (s.url.trim().isNotEmpty) s.url.trim(),
    };
    final next = <String, Map<String, List<IptvEpgProgramme>>>{};
    var removed = false;
    for (final entry in state.entries) {
      if (keep.contains(entry.key)) {
        next[entry.key] = entry.value;
      } else {
        removed = true;
      }
    }
    if (removed) state = next;
  }

  void clearAll() {
    state = const {};
  }
}

/// Global user-saved XMLTV EPG feeds managed in "Manage TV Guide".
final iptvSavedEpgSourcesProvider =
    NotifierProvider<IptvSavedEpgSourcesNotifier, List<IptvEpgSource>>(
  IptvSavedEpgSourcesNotifier.new,
);

class IptvSavedEpgSourcesNotifier extends Notifier<List<IptvEpgSource>> {
  bool _dirty = false;

  @override
  List<IptvEpgSource> build() {
    _dirty = false;
    final repo = ref.watch(iptvRepositoryProvider);
    final initial = repo.loadSavedEpgSourcesSync();
    if (!repo.isStorageInitialized) {
      Future<void>.microtask(() async {
        final loaded = await repo.loadSavedEpgSources();
        if (!_dirty && ref.mounted) {
          state = loaded;
        }
      });
    }
    return initial;
  }

  Future<void> reloadFromStorage() async {
    _dirty = false;
    final loaded = await ref.read(iptvRepositoryProvider).loadSavedEpgSources();
    if (ref.mounted) state = loaded;
  }

  Future<IptvEpgSource> addOrUpdateSource({
    required String name,
    required String url,
  }) async {
    _dirty = true;
    final trimmedUrl = url.trim();
    final effectiveName =
        name.trim().isNotEmpty ? name.trim() : 'TV Guide (XMLTV)';
    final now = DateTime.now();

    final count = await ref
        .read(iptvEpgProvider.notifier)
        .loadEpgUrl(trimmedUrl, key: trimmedUrl, forceRefresh: true);

    final existingIdx = state.indexWhere((s) => s.url == trimmedUrl);
    final source = existingIdx >= 0
        ? state[existingIdx].copyWith(
            name: effectiveName,
            lastSynced: now,
            channelCount: count,
          )
        : IptvEpgSource(
            id: 'epg_${now.millisecondsSinceEpoch}',
            name: effectiveName,
            url: trimmedUrl,
            addedAt: now,
            lastSynced: now,
            channelCount: count,
          );

    final next = existingIdx >= 0
        ? (List<IptvEpgSource>.from(state)..[existingIdx] = source)
        : [source, ...state];

    state = next;
    await ref.read(iptvRepositoryProvider).saveEpgSources(next);
    return source;
  }

  Future<int> syncSource(String id) async {
    final idx = state.indexWhere((s) => s.id == id);
    if (idx < 0) return 0;
    _dirty = true;
    final target = state[idx];
    final count = await ref
        .read(iptvEpgProvider.notifier)
        .loadEpgUrl(target.url, key: target.url, forceRefresh: true);
    final updated = target.copyWith(
      lastSynced: DateTime.now(),
      channelCount: count,
    );
    final next = List<IptvEpgSource>.from(state)..[idx] = updated;
    state = next;
    await ref.read(iptvRepositoryProvider).saveEpgSources(next);
    return count;
  }

  Future<int> syncAllSources() async {
    _dirty = true;
    var totalSynced = 0;
    final next = <IptvEpgSource>[];
    for (final s in state) {
      final count = await ref
          .read(iptvEpgProvider.notifier)
          .loadEpgUrl(s.url, key: s.url, forceRefresh: true);
      totalSynced += count;
      next.add(s.copyWith(lastSynced: DateTime.now(), channelCount: count));
    }
    state = next;
    await ref.read(iptvRepositoryProvider).saveEpgSources(next);
    return totalSynced;
  }

  Future<void> removeSource(String id) async {
    _dirty = true;
    final target = state.where((s) => s.id == id).firstOrNull;
    if (target != null) {
      ref.read(iptvEpgProvider.notifier).removeKey(target.url);
    }
    final next = state.where((s) => s.id != id).toList();
    state = next;
    await ref.read(iptvRepositoryProvider).saveEpgSources(next);
  }

  Future<void> clearAllSources() async {
    _dirty = true;
    for (final s in state) {
      ref.read(iptvEpgProvider.notifier).removeKey(s.url);
    }
    state = const [];
    await ref.read(iptvRepositoryProvider).saveEpgSources(const []);
  }
}

/// Auto-disposed minute ticker watched ONLY inside EPG-bearing subtrees when
/// the opened playlist actually has matched EPG programmes.
final iptvEpgClockProvider = StreamProvider.autoDispose<DateTime>((ref) {
  return Stream<DateTime>.periodic(
    const Duration(seconds: 60),
    (_) => DateTime.now(),
  );
});

/// Unified [IptvEpgIndex] merging a playlist's attached EPG (highest priority)
/// with saved global EPG sources by reference (zero map duplication).
///
/// Uses `.select()` on ONLY the target playlist's `epgUrl` so unrelated Home
/// playlist reorders, renames, or syncs never invalidate the EPG memo cache.
final iptvEpgIndexProvider =
    Provider.autoDispose.family<IptvEpgIndex, String>((ref, playlistId) {
  final epgMaps = ref.watch(iptvEpgProvider);
  if (epgMaps.isEmpty) return IptvEpgIndex.empty;

  final playlistEpgUrl = ref.watch(
    iptvPlaylistsProvider.select((async) {
      final list = async.value;
      if (list == null) return null;
      for (final p in list) {
        if (p.id == playlistId) {
          final trimmed = p.epgUrl?.trim();
          return (trimmed != null && trimmed.isNotEmpty) ? trimmed : null;
        }
      }
      return null;
    }),
  );

  final playlistMap = playlistEpgUrl != null
      ? (epgMaps[playlistEpgUrl] ?? epgMaps[playlistId])
      : epgMaps[playlistId];

  final globalSources = ref.watch(iptvSavedEpgSourcesProvider);
  final globalMaps = <Map<String, List<IptvEpgProgramme>>>[];
  for (final src in globalSources) {
    final key = src.url.trim();
    if (key.isEmpty || key == playlistEpgUrl) continue;
    final map = epgMaps[key];
    if (map != null && map.isNotEmpty) {
      globalMaps.add(map);
    }
  }

  if ((playlistMap == null || playlistMap.isEmpty) && globalMaps.isEmpty) {
    return IptvEpgIndex.empty;
  }

  return IptvEpgIndex(playlistMap: playlistMap, globalMaps: globalMaps);
});

/// Bulk pre-indexed `channelId -> active live IptvEpgProgramme` map for one
/// opened playlist. Subscribes to the 60-second [iptvEpgClockProvider] ONLY
/// when the playlist actually has matched EPG entries, so channel list/grid
/// `itemBuilder`s perform a single O(1) `activeMap[ch.id]` lookup during scroll.
final iptvActiveEpgMapProvider = Provider.autoDispose
    .family<Map<String, IptvEpgProgramme>, String>((ref, playlistId) {
  final epgIndex = ref.watch(iptvEpgIndexProvider(playlistId));
  if (epgIndex.isEmpty) return const <String, IptvEpgProgramme>{};

  final catalog = ref.watch(iptvCatalogIndexProvider(playlistId)).value;
  if (catalog == null || catalog.isEmpty) {
    return const <String, IptvEpgProgramme>{};
  }
  if (!epgIndex.hasAnyMatchFor(catalog.allChannels)) {
    return const <String, IptvEpgProgramme>{};
  }

  final now = ref.watch(iptvEpgClockProvider).value ?? DateTime.now();
  return epgIndex.buildActiveProgrammesMap(catalog.allChannels, now);
});

/// Fine-grained per-channel live EPG selector over [iptvActiveEpgMapProvider].
final iptvChannelLiveEpgProvider = Provider.autoDispose.family<
    IptvEpgProgramme?, ({String playlistId, String channelId})>((ref, args) {
  return ref.watch(
    iptvActiveEpgMapProvider(args.playlistId)
        .select((m) => m[args.channelId]),
  );
});

/// Lightweight per-playlist EPG badge indicator for Home cards without
/// subscribing to the full EPG programme payloads.
final iptvPlaylistHasEpgProvider =
    Provider.autoDispose.family<bool, String>((ref, playlistId) {
  final hasUrl = ref.watch(
    iptvPlaylistsProvider.select((async) {
      final list = async.value;
      if (list == null) return false;
      for (final p in list) {
        if (p.id == playlistId) {
          return p.epgUrl != null && p.epgUrl!.trim().isNotEmpty;
        }
      }
      return false;
    }),
  );
  if (hasUrl) return true;
  return ref.watch(
    iptvEpgProvider.select((m) => m[playlistId]?.isNotEmpty ?? false),
  );
});

// ─── Active Selection, Lazy Channel Hydration & Pre-Indexed Catalog ─

final selectedIptvPlaylistIdProvider =
    NotifierProvider<SelectedIptvPlaylistIdNotifier, String?>(
  SelectedIptvPlaylistIdNotifier.new,
);

class SelectedIptvPlaylistIdNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void select(String? playlistId) => state = playlistId;
}

/// Currently opened playlist metadata derived cleanly from [iptvPlaylistsProvider].
final selectedIptvPlaylistProvider = Provider<IptvPlaylist?>((ref) {
  final selectedId = ref.watch(selectedIptvPlaylistIdProvider);
  if (selectedId == null) return null;
  final playlists = ref.watch(iptvPlaylistsProvider).value;
  if (playlists == null) return null;
  for (final p in playlists) {
    if (p.id == selectedId) return p;
  }
  return null;
});

/// Per-playlist revision counter incremented whenever channel rows change so
/// lazy channel providers re-read immediately from the repository LRU cache.
final iptvPlaylistChannelVersionProvider =
    NotifierProvider<IptvPlaylistChannelVersionNotifier, Map<String, int>>(
  IptvPlaylistChannelVersionNotifier.new,
);

class IptvPlaylistChannelVersionNotifier extends Notifier<Map<String, int>> {
  @override
  Map<String, int> build() => const {};

  void bump(String playlistId) {
    state = {...state, playlistId: (state[playlistId] ?? 0) + 1};
  }

  void bumpAll(Iterable<String> playlistIds) {
    final next = Map<String, int>.from(state);
    for (final id in playlistIds) {
      next[id] = (next[id] ?? 0) + 1;
    }
    state = next;
  }
}

/// Lazily loads [Channel] rows for ONE opened playlist on demand.
final iptvPlaylistChannelsProvider =
    FutureProvider.autoDispose.family<List<Channel>, String>(
  (ref, playlistId) async {
    ref.watch(
      iptvPlaylistChannelVersionProvider.select((m) => m[playlistId] ?? 0),
    );
    final repo = ref.watch(iptvRepositoryProvider);
    return repo.getChannels(playlistId);
  },
);

/// Pre-indexed [IptvChannelCatalogIndex] for one opened playlist, built once
/// per `(channels, sortCategoriesByCount, hideAllCategory)` change.
final iptvCatalogIndexProvider = Provider.autoDispose
    .family<AsyncValue<IptvChannelCatalogIndex>, String>((ref, playlistId) {
  final channelsAsync = ref.watch(iptvPlaylistChannelsProvider(playlistId));
  final sortByCountDesc = ref.watch(
    iptvSettingsProvider.select((s) => s.sortCategoriesByCount),
  );
  final globalHideAll = ref.watch(
    iptvSettingsProvider.select((s) => s.hideAllCategory),
  );
  final playlistHideAll = ref.watch(
    iptvPlaylistsProvider.select((async) {
      final list = async.value;
      if (list == null) return false;
      for (final p in list) {
        if (p.id == playlistId) return p.hideAllCategory;
      }
      return false;
    }),
  );

  return channelsAsync.whenData(
    (channels) => IptvChannelCatalogIndex.build(
      channels,
      sortByCountDesc: sortByCountDesc,
      hideAllCategory: playlistHideAll || globalHideAll,
    ),
  );
});

/// Active search query in opened playlist.
final iptvSearchQueryProvider =
    NotifierProvider<IptvSearchQueryNotifier, String>(
  IptvSearchQueryNotifier.new,
);

class IptvSearchQueryNotifier extends Notifier<String> {
  @override
  String build() => '';

  void setQuery(String q) => state = q;
}

/// Selected category inside an opened playlist.
final iptvSelectedCategoryProvider =
    NotifierProvider<IptvSelectedCategoryNotifier, String>(
  IptvSelectedCategoryNotifier.new,
);

class IptvSelectedCategoryNotifier extends Notifier<String> {
  @override
  String build() => 'All';

  void select(String cat) => state = cat;
}

// ─── Per-Playlist Sync Status ──────────────────────────────────────

final iptvPlaylistSyncStatesProvider = NotifierProvider<
    IptvPlaylistSyncStatesNotifier, Map<String, IptvPlaylistSyncState>>(
  IptvPlaylistSyncStatesNotifier.new,
);

class IptvPlaylistSyncState {
  final bool isSyncing;
  final String? error;
  const IptvPlaylistSyncState({this.isSyncing = false, this.error});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IptvPlaylistSyncState &&
          isSyncing == other.isSyncing &&
          error == other.error;

  @override
  int get hashCode => Object.hash(isSyncing, error);
}

/// Fine-grained per-playlist sync state selector so syncing one playlist
/// never rebuilds unrelated Home playlist cards.
final iptvPlaylistSyncStateProvider = Provider.autoDispose
    .family<IptvPlaylistSyncState, String>((ref, playlistId) {
  return ref.watch(
    iptvPlaylistSyncStatesProvider.select(
      (m) => m[playlistId] ?? const IptvPlaylistSyncState(),
    ),
  );
});

class IptvPlaylistSyncStatesNotifier
    extends Notifier<Map<String, IptvPlaylistSyncState>> {
  static final RegExp _kErrorPrefixRegex =
      RegExp(r'^(Bad state|Exception|FormatException):\s*');

  @override
  Map<String, IptvPlaylistSyncState> build() => const {};

  void setLoading(String id) {
    final current = state[id];
    if (current != null && current.isSyncing && current.error == null) return;
    state = {...state, id: const IptvPlaylistSyncState(isSyncing: true)};
  }

  void setError(String id, String message) {
    final cleaned = message.replaceFirst(_kErrorPrefixRegex, '').trim();
    state = {...state, id: IptvPlaylistSyncState(isSyncing: false, error: cleaned)};
  }

  void setDone(String id) {
    if (!state.containsKey(id)) return;
    final next = Map<String, IptvPlaylistSyncState>.from(state)..remove(id);
    state = next;
  }

  void clearError(String id) => setDone(id);

  bool isSyncing(String id) => state[id]?.isSyncing ?? false;
  String? errorFor(String id) => state[id]?.error;
}

// ─── Playlists Metadata List (lightweight — zero Channels in RAM) ──

final iptvPlaylistsProvider =
    AsyncNotifierProvider<IptvPlaylistsNotifier, List<IptvPlaylist>>(
  IptvPlaylistsNotifier.new,
);

/// Memoized sorted Home playlist list derived once per `(playlists, sortMode)`
/// change instead of re-sorting inside Home `build()`.
final iptvSortedHomePlaylistsProvider =
    Provider<AsyncValue<List<IptvPlaylist>>>((ref) {
  final playlistsAsync = ref.watch(iptvPlaylistsProvider);
  final sortMode = ref.watch(iptvHomeSortModeProvider);

  return playlistsAsync.whenData((playlists) {
    if (sortMode == 'default' || playlists.length <= 1) {
      return playlists;
    }
    final sorted = List<IptvPlaylist>.from(playlists);
    switch (sortMode) {
      case 'newest':
        sorted.sort((a, b) => b.addedAt.compareTo(a.addedAt));
        break;
      case 'oldest':
        sorted.sort((a, b) => a.addedAt.compareTo(b.addedAt));
        break;
      case 'asc':
        sorted.sort(
          (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        );
        break;
      case 'desc':
        sorted.sort(
          (a, b) => b.name.toLowerCase().compareTo(a.name.toLowerCase()),
        );
        break;
      case 'count':
        sorted.sort(
          (a, b) => b.effectiveChannelCount.compareTo(a.effectiveChannelCount),
        );
        break;
    }
    return List<IptvPlaylist>.unmodifiable(sorted);
  });
});

/// Memoized lightweight Home playlist card summaries in current Home sort
/// order (pre-computed initials, color index, date, source label, EPG flag,
/// and lowercase search haystack — zero Channel loading or per-build RegExp).
final iptvHomePlaylistSummariesProvider =
    Provider<AsyncValue<List<IptvPlaylistSummary>>>((ref) {
  final sortedAsync = ref.watch(iptvSortedHomePlaylistsProvider);
  final epgMaps = ref.watch(iptvEpgProvider);

  return sortedAsync.whenData((playlists) {
    return List<IptvPlaylistSummary>.unmodifiable([
      for (final p in playlists)
        IptvPlaylistSummary.fromPlaylist(
          p,
          hasLoadedEpg: (epgMaps[p.id]?.isNotEmpty ?? false) ||
              (p.epgUrl != null &&
                  p.epgUrl!.trim().isNotEmpty &&
                  (epgMaps[p.epgUrl!.trim()]?.isNotEmpty ?? false)),
        ),
    ]);
  });
});

class IptvPlaylistsNotifier extends AsyncNotifier<List<IptvPlaylist>> {
  @override
  Future<List<IptvPlaylist>> build() async {
    final repo = ref.watch(iptvRepositoryProvider);
    final playlists = await repo.getPlaylists();
    return playlists;
  }

  /// Synchronizes provider metadata state with the repository after an
  /// external recovery or background mutation.
  Future<void> syncFromRepository() async {
    final repo = ref.read(iptvRepositoryProvider);
    final playlists = await repo.getPlaylists();
    if (ref.mounted) {
      state = AsyncData(playlists);
    }
  }

  Future<IptvPlaylist> addPlaylist(
    IptvPlaylist playlist, {
    String? rawLocalContent,
  }) async {
    final repo = ref.read(iptvRepositoryProvider);
    final saved = await repo.addPlaylist(
      playlist,
      rawLocalContent: rawLocalContent,
    );
    ref.read(iptvPlaylistChannelVersionProvider.notifier).bump(saved.id);
    state = AsyncData(await repo.getPlaylists());
    return saved;
  }

  Future<IptvPlaylist> updatePlaylist(
    IptvPlaylist updated, {
    bool resync = false,
    String? rawLocalContent,
  }) async {
    final repo = ref.read(iptvRepositoryProvider);
    final saved = await repo.updatePlaylist(
      updated,
      resync: resync,
      rawLocalContent: rawLocalContent,
    );
    if (resync) {
      ref.read(iptvPlaylistChannelVersionProvider.notifier).bump(saved.id);
      ref.read(iptvPlaylistSyncStatesProvider.notifier).setDone(saved.id);
    }
    state = AsyncData(await repo.getPlaylists());
    return saved;
  }

  /// Refreshes a single playlist. When [force] is true (manual tap / pull),
  /// bypasses the 24-hour cache window; otherwise respects `settings.cacheEnabled`.
  Future<IptvPlaylist?> refreshPlaylist(
    String id, {
    bool force = true,
  }) async {
    final repo = ref.read(iptvRepositoryProvider);
    final cacheEnabled = ref.read(iptvSettingsProvider).cacheEnabled;
    final syncStates = ref.read(iptvPlaylistSyncStatesProvider.notifier);

    syncStates.setLoading(id);
    try {
      final refreshed = await repo.refreshPlaylist(
        id,
        force: force,
        cacheEnabled: cacheEnabled,
      );
      if (refreshed != null) {
        ref.read(iptvPlaylistChannelVersionProvider.notifier).bump(id);
        state = AsyncData(await repo.getPlaylists());
        if (refreshed.epgUrl != null && refreshed.epgUrl!.isNotEmpty) {
          await ref
              .read(iptvEpgProvider.notifier)
              .loadEpgForPlaylist(refreshed, forceRefresh: force);
        }
      }
      syncStates.setDone(id);
      return refreshed;
    } catch (e) {
      syncStates.setError(id, e.toString());
      rethrow;
    }
  }

  /// Background stale revalidation respecting `settings.cacheEnabled` (24h).
  Future<void> syncStalePlaylists() async {
    final repo = ref.read(iptvRepositoryProvider);
    final cacheEnabled = ref.read(iptvSettingsProvider).cacheEnabled;
    final syncStates = ref.read(iptvPlaylistSyncStatesProvider.notifier);

    await repo.syncStalePlaylists(
      cacheEnabled: cacheEnabled,
      onStart: syncStates.setLoading,
      onDone: (id) {
        syncStates.setDone(id);
        ref.read(iptvPlaylistChannelVersionProvider.notifier).bump(id);
      },
      onError: syncStates.setError,
    );

    if (ref.mounted) {
      state = AsyncData(await repo.getPlaylists());
    }
  }

  Future<void> syncAllPlaylists() async {
    final list = List<IptvPlaylist>.from(state.value ?? await future);
    for (final p in list) {
      if (!p.hasRemoteEndpoint) continue;
      try {
        await refreshPlaylist(p.id, force: true);
      } catch (_) {}
    }
  }

  Future<void> reorderPlaylists(int oldIndex, int newIndex) async {
    final repo = ref.read(iptvRepositoryProvider);
    final updated = await repo.reorderPlaylists(oldIndex, newIndex);
    state = AsyncData(updated);
  }

  Future<void> deletePlaylist(String id) => deletePlaylists([id]);

  Future<void> deletePlaylists(Iterable<String> ids) async {
    final idSet = ids.toSet();
    if (idSet.isEmpty) return;

    final repo = ref.read(iptvRepositoryProvider);
    final remaining = await repo.deletePlaylists(idSet);
    state = AsyncData(remaining);

    // Cascade cleanup across providers (selection, view configs, sync states, EPG RAM).
    final selectedId = ref.read(selectedIptvPlaylistIdProvider);
    if (selectedId != null && idSet.contains(selectedId)) {
      ref.read(selectedIptvPlaylistIdProvider.notifier).select(null);
    }
    await ref.read(iptvViewConfigsProvider.notifier).removePlaylists(idSet);
    final syncStates = ref.read(iptvPlaylistSyncStatesProvider.notifier);
    for (final id in idSet) {
      syncStates.setDone(id);
    }
    ref.read(iptvEpgProvider.notifier).pruneUnreferencedKeys(
          playlists: remaining,
          globalSources: ref.read(iptvSavedEpgSourcesProvider),
        );
  }

  Future<void> clearAll() async {
    final repo = ref.read(iptvRepositoryProvider);
    await repo.clearAllPlaylists();
    state = const AsyncData([]);
    ref.read(selectedIptvPlaylistIdProvider.notifier).select(null);
    await ref.read(iptvViewConfigsProvider.notifier).reloadFromStorage();
    ref.read(iptvEpgProvider.notifier).pruneUnreferencedKeys(
          playlists: const [],
          globalSources: ref.read(iptvSavedEpgSourcesProvider),
        );
  }

  Future<IptvPlaylist> importSamplePlaylist() async {
    final sampleChannels = [
      Channel(
        id: 'sample_ch_1',
        name: 'Big Buck Bunny (HLS ClearKey DRM)',
        streamUrl:
            'https://bitmovin-a.akamaihd.net/content/MI201109210084_1/m3u8s/f08e80da-bf1d-4e3d-8899-f0f6155f6efa.m3u8',
        logo:
            'https://upload.wikimedia.org/wikipedia/commons/c/c5/Big_buck_bunny_poster_big.jpg',
        category: 'DRM Demo',
        quality: '1080p',
        isLive: false,
        drm: const DrmConfig(
          type: DrmType.clearkey,
          kid: 'eb6767cf0234eabb89452292f159abb1',
          key: '89aeb5261c23f0ab956681246005c9b8',
          clearKeys: {
            'eb6767cf0234eabb89452292f159abb1':
                '89aeb5261c23f0ab956681246005c9b8',
          },
        ),
      ),
      Channel(
        id: 'sample_ch_2',
        name: 'Tears of Steel (4K UHD DASH)',
        streamUrl: 'https://dash.akamaized.net/akamai/bbb_30fps/bbb_30fps.mpd',
        logo:
            'https://upload.wikimedia.org/wikipedia/commons/b/b8/Tears_of_Steel_poster.jpg',
        category: 'Movies',
        quality: '4K',
        isLive: false,
      ),
      Channel(
        id: 'sample_ch_3',
        name: 'Sintel Open Movie (Full HD)',
        streamUrl:
            'https://commondatastorage.googleapis.com/gtv-videos-bucket/sample/Sintel.mp4',
        logo:
            'https://upload.wikimedia.org/wikipedia/commons/thumb/8/8f/Sintel_poster.jpg/800px-Sintel_poster.jpg',
        category: 'Family',
        quality: '1080p',
        isLive: false,
      ),
      Channel(
        id: 'sample_ch_4',
        name: 'Red Bull TV Live Stream',
        streamUrl:
            'https://rbmn-live.akamaized.net/hls/live/590964/BoRB-AT/master.m3u8',
        logo:
            'https://upload.wikimedia.org/wikipedia/en/thumb/f/f5/Red_Bull_TV_logo.svg/512px-Red_Bull_TV_logo.svg.png',
        category: 'Sports',
        quality: '1080p60',
        isLive: true,
      ),
      Channel(
        id: 'sample_ch_5',
        name: 'NASA TV HD',
        streamUrl:
            'https://ntv1.akamaized.net/hls/live/2014075/NASA-NTV1-HLS/master.m3u8',
        logo:
            'https://upload.wikimedia.org/wikipedia/commons/e/e5/NASA_logo.svg',
        category: 'Documentary',
        quality: 'HD',
        isLive: true,
      ),
    ];

    final sample = IptvPlaylist(
      id: 'iptv_sample_${DateTime.now().millisecondsSinceEpoch}',
      name: 'Sample IPTV & DRM Demo Streams',
      sourceType: IptvSourceType.m3uFile,
      url: '',
      localFileName: 'Built-in Demo Streams',
      addedAt: DateTime.now(),
      lastSync: DateTime.now(),
      channelCount: sampleChannels.length,
    );

    final repo = ref.read(iptvRepositoryProvider);
    final saved = await repo.savePrebuiltPlaylist(
      sample,
      channels: sampleChannels,
    );
    ref.read(iptvPlaylistChannelVersionProvider.notifier).bump(saved.id);
    state = AsyncData(await repo.getPlaylists());
    return saved;
  }

  Future<String> exportBackupJson() =>
      ref.read(iptvRepositoryProvider).exportBackupJson();

  Future<int> importBackupJson(String rawJson) async {
    final repo = ref.read(iptvRepositoryProvider);
    final imported = await repo.importBackupJson(rawJson);
    if (imported > 0) {
      final playlists = await repo.getPlaylists();
      state = AsyncData(playlists);
      ref
          .read(iptvPlaylistChannelVersionProvider.notifier)
          .bumpAll(playlists.map((p) => p.id));
      await ref.read(iptvSettingsProvider.notifier).reloadFromStorage();
      await ref.read(iptvViewConfigsProvider.notifier).reloadFromStorage();
      await ref.read(iptvBookmarksProvider.notifier).reloadFromStorage();
      await ref.read(iptvSavedEpgSourcesProvider.notifier).reloadFromStorage();
    }
    return imported;
  }
}

// ─── Thin Pure Helpers Re-exported for Convenience ─────────────────

List<IptvGroupedCategory> buildGroupedCategories(
  List<Channel> channels, {
  bool sortByCountDesc = false,
  bool hideAllCategory = false,
}) =>
    IptvChannelCatalogIndex.build(
      channels,
      sortByCountDesc: sortByCountDesc,
      hideAllCategory: hideAllCategory,
    ).categories;

List<Channel> filterIptvCategoryChannels(List<Channel> source, String rawQuery) =>
    IptvChannelCatalogIndex.filterChannels(source, rawQuery);

Channel? findMatchingRefreshedChannel(Channel target, List<Channel> candidates) =>
    IptvChannelCatalogIndex.findMatchingRefreshedChannel(target, candidates);
