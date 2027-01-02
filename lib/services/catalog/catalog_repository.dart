import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, mapEquals;

import '../../models/announcement.dart';
import '../../models/app_ui_config.dart';
import '../../models/category.dart';
import '../../models/channel.dart';
import '../../models/event.dart';
import '../../models/hero_banner_item.dart';
import '../../utils/channel_name.dart';
import '../category_m3u_service.dart';
import '../stream_decryptor.dart';
import 'catalog_store.dart';
import 'remote_catalog_adapter.dart';

/// Logical slices of the local catalog that can be refreshed independently.
enum CatalogSection {
  channels,
  categories,
  events,
  announcements,
  heroBanners,
  uiConfig,
}

/// Deep repository owning synchronized catalog storage, DB + category-M3U
/// channel merging, versioned sync, and change notifications.
///
/// Screens, widgets, and providers call this module instead of chaining
/// [SyncService], [CacheService], [SupabaseService], and manual
/// multi-provider `ref.invalidate(...)` choreography.
class CatalogRepository {
  CatalogRepository({
    required CatalogStore store,
    required RemoteCatalogAdapter remote,
    required CategoryM3uSyncService m3uSync,
    DateTime Function()? now,
    void Function(Set<CatalogSection> changed)? onSectionsChanged,
  })  : _store = store,
        _remote = remote,
        _m3uSync = m3uSync,
        _now = now ?? (() => DateTime.now().toUtc()),
        _onSectionsChanged = onSectionsChanged;

  final CatalogStore _store;
  final RemoteCatalogAdapter _remote;
  final CategoryM3uSyncService _m3uSync;
  final DateTime Function() _now;
  final void Function(Set<CatalogSection> changed)? _onSectionsChanged;

  Future<void>? _activeSync;
  Future<bool>? _activeEventsRefresh;
  DateTime? _lastCategoryVersionCheckAt;
  DateTime? _lastDirectEventsRefreshAt;
  final Map<(String, String), DateTime> _lastCategorySyncAttemptAt = {};

  bool hasAnyLocalChannelData() => _store.hasAnyLocalChannelData();

  AppUiConfig loadUiConfig() => _store.getLocalUiConfig();

  int? getLocalChannelsVersion() => _store.getLocalChannelsVersion();

  int? getLocalEventsVersion() => _store.getLocalEventsVersion();

  String? getLocalEventsBaseUrl() => _store.getLocalEventsBaseUrl();

  int? getLocalUiConfigVersion() => _store.getLocalUiConfigVersion();

  Stream<void> watchRemoteCatalogChanges() => _remote.watchAppSettingsChanges();

  /// Resolves ordered direct candidate events endpoints (signed Cricfy V2
  /// `getData.php` primary with `Sports_data.json` fallback) without reading
  /// Supabase or legacy Hive overrides.
  List<String> getEffectiveEventsCandidateUrls() {
    if (_store.getLocalEventsBaseUrl() != null ||
        _store.getLocalEventsApiUrl() != null ||
        _store.getLocalEventsProxyUrl() != null ||
        _store.getLocalEventsVersion() != null) {
      unawaited(_store.clearLocalEventsEndpointConfig());
    }
    StreamDecryptor.setEventsEndpoints(
      apiUrl: StreamDecryptor.defaultEventsApiUrl,
      proxyUrl: StreamDecryptor.defaultEventsProxyUrl,
    );
    return StreamDecryptor.activeCandidateBaseUrls;
  }

  /// Resolves the active direct events endpoint URL (never hits Supabase DB).
  String getEffectiveEventsBaseUrl() => getEffectiveEventsCandidateUrls().first;

  // ─── Unified Channel & Category Catalog ─────────────────────────────────

  /// Loads the unified channel list, merging DB channels with active local
  /// category M3U playlists and falling back to remote bootstrap on cold start.
  Future<List<Channel>> loadChannels() async {
    var merged = mergeLocalChannels();
    if (merged.isNotEmpty) return merged;

    final categories = _store.getLocalCategories();
    final hasM3uCategories =
        categories.any((c) => c.active && c.isDirectM3u);
    if (hasM3uCategories) {
      await _m3uSync.syncAllActiveCategories(
        minInterval: const Duration(minutes: 15),
      );
      merged = mergeLocalChannels();
      if (merged.isNotEmpty) return merged;
    }

    if (!_store.hasAnyLocalChannelData()) {
      try {
        final remoteChannels = await _remote.getChannels();
        if (remoteChannels.isNotEmpty) {
          await _store.saveLocalChannels(remoteChannels);
        }
        if (categories.isEmpty) {
          final remoteCategories = await _remote.getCategories();
          if (remoteCategories.isNotEmpty) {
            await _store.saveLocalCategories(remoteCategories);
          }
        }
      } catch (e) {
        debugPrint('CatalogRepository: cold remote channel fallback failed: $e');
      }
      merged = mergeLocalChannels();
    }

    return merged;
  }

  /// Synchronously builds the merged local channel catalog without triggering
  /// network fetches.
  List<Channel> mergeLocalChannels() {
    return mergeDbAndCategoryM3uChannels(
      dbChannels: _store.getLocalChannels(),
      categories: _store.getLocalCategories(),
      readCategoryM3u: _store.getCategoryM3uChannels,
    );
  }

  /// Combines [dbChannels] with cached M3U playlists for active M3U-backed
  /// categories, strictly replacing and excluding DB rows for those categories while keeping
  /// standard custom categories intact.
  static List<Channel> mergeDbAndCategoryM3uChannels({
    required List<Channel> dbChannels,
    required List<Category> categories,
    required List<Channel> Function(String categoryId) readCategoryM3u,
  }) {
    final m3uCategories = categories
        .where((c) => c.active && c.isDirectM3u)
        .toList(growable: false);

    if (m3uCategories.isEmpty) {
      return dbChannels;
    }

    final excludedKeys = <String>{};
    for (final cat in m3uCategories) {
      final idKey = cat.id.trim().toLowerCase();
      final nameKey = cat.name.trim().toLowerCase();
      if (idKey.isNotEmpty) excludedKeys.add(idKey);
      if (nameKey.isNotEmpty) excludedKeys.add(nameKey);
    }

    final merged = <Channel>[];
    final seenIds = <String>{};

    for (final ch in dbChannels) {
      final chCat = (ch.category ?? '').trim().toLowerCase();
      if (excludedKeys.contains(chCat)) continue;
      if (ch.id.isEmpty || seenIds.add(ch.id)) {
        merged.add(ch);
      }
    }

    for (final cat in m3uCategories) {
      final m3uChannels = readCategoryM3u(cat.id);
      for (final ch in m3uChannels) {
        if (ch.id.isEmpty || seenIds.add(ch.id)) {
          merged.add(ch);
        }
      }
    }

    return merged;
  }

  /// True if [channel] belongs to [category] by exact or case-insensitive id/name.
  static bool channelMatchesCategory(Channel channel, Category category) {
    final raw = (channel.category ?? '').trim();
    if (raw.isEmpty) return false;
    if (raw == category.id || raw == category.name) return true;
    final lower = raw.toLowerCase();
    return lower == category.id.trim().toLowerCase() ||
        lower == category.name.trim().toLowerCase();
  }

  static const String uncategorizedKey = 'uncategorized';

  /// Groups [channels] by trimmed and lowercase category keys so every lookup
  /// caller shares the same O(n) index.
  static Map<String, List<Channel>> groupChannelsByCategory(
    List<Channel> channels,
  ) {
    final map = <String, List<Channel>>{};
    for (final ch in channels) {
      final raw = (ch.category ?? '').trim();
      final key = raw.isEmpty ? uncategorizedKey : raw;
      (map[key] ??= <Channel>[]).add(ch);
      final lower = key.toLowerCase();
      if (lower != key) {
        (map[lower] ??= <Channel>[]).add(ch);
      }
    }
    return map;
  }

  Future<List<Category>> loadCategories() async {
    var categories = _store.getLocalCategories();
    if (categories.isEmpty) {
      try {
        final remoteCategories = await _remote.getCategories();
        if (remoteCategories.isNotEmpty) {
          await _store.saveLocalCategories(remoteCategories);
          categories = remoteCategories;
        }
      } catch (e) {
        debugPrint('CatalogRepository: remote categories fetch failed: $e');
      }
    }
    final sorted = categories.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    return sorted;
  }

  /// Resolves channels for [category]. If [category] is configured for Direct M3U Sync
  /// (`isDirectM3u`), channels are STRICTLY loaded from the M3U source and never fall
  /// back to database channels.
  Future<List<Channel>> loadCategoryChannels(
    Category category, {
    List<Channel>? liveCatalog,
  }) async {
    if (!category.active) return const [];

    // ── Direct M3U Sync: Strict Isolation & Zero DB Fallback ──
    if (category.isDirectM3u) {
      var m3uChannels = _store.getCategoryM3uChannels(category.id);
      final meta = _store.getCategoryM3uMeta(category.id);

      // Cold start, empty cache, or expired tokenized streams: sync immediately
      if (m3uChannels.isEmpty ||
          meta == null ||
          _hasExpiredTokenizedStreams(m3uChannels, meta)) {
        final changed = await _m3uSync.syncCategory(category, force: true);
        if (changed) {
          _notify({CatalogSection.channels});
        }
        m3uChannels = _store.getCategoryM3uChannels(category.id);
      } else {
        // Trigger background refresh if due
        unawaited(refreshM3uCategoryIfDue(category).catchError((_) => false));
      }

      return m3uChannels.where((c) => c.isLive).toList(growable: false);
    }

    final catalog = liveCatalog ??
        mergeLocalChannels().where((c) => c.isLive).toList(growable: false);
    final fromCatalog = catalog
        .where((ch) => channelMatchesCategory(ch, category))
        .toList(growable: false);

    if (fromCatalog.isNotEmpty) return fromCatalog;

    try {
      final remoteDb = await _remote.getChannelsByCategory(category.id);
      final liveRemote = remoteDb.where((c) => c.isLive).toList(growable: false);
      if (liveRemote.isNotEmpty) return liveRemote;
    } catch (e) {
      debugPrint('CatalogRepository: category DB fetch failed for ${category.id}: $e');
    }

    final endpoint = (category.playzEndpoint ?? '').trim();
    if (category.isCustom && endpoint.isNotEmpty) {
      final direct = await _remote.fetchPlayzCategoryChannels(
        endpoint: endpoint,
        categoryId: category.id,
      );
      final liveDirect = direct.where((c) => c.isLive).toList(growable: false);
      if (liveDirect.isNotEmpty) return liveDirect;
    }

    return _store
        .getLocalChannels()
        .where((c) => c.isLive && channelMatchesCategory(c, category))
        .toList(growable: false);
  }

  Future<List<Channel>> loadTrendingChannels({
    List<Channel>? liveCatalog,
    int limit = 20,
  }) async {
    final channels = liveCatalog ??
        (await loadChannels()).where((c) => c.isLive).toList(growable: false);

    try {
      final remoteTrending = await _remote.getTrendingChannels(limit: limit);
      if (remoteTrending.isNotEmpty) {
        final resolved = resolveTrendingChannels(
          remoteTrending: remoteTrending,
          liveCatalog: channels,
          limit: limit,
        );
        if (resolved.isNotEmpty) {
          return resolved;
        }
      }
    } catch (e) {
      debugPrint('CatalogRepository: trending fetch fallback: $e');
    }

    return channels
        .where((ch) => ch.isTrending && ch.isLive)
        .take(limit)
        .toList(growable: false);
  }

  /// Resolves remote trending entries against [liveCatalog] by exact ID first,
  /// then by `(category, normalizedName)` and finally by `normalizedName` so
  /// DB-backed trending rows and legacy M3U IDs map cleanly to active M3U
  /// channels without duplicates.
  static List<Channel> resolveTrendingChannels({
    required List<Channel> remoteTrending,
    required List<Channel> liveCatalog,
    int limit = 20,
  }) {
    if (remoteTrending.isEmpty || liveCatalog.isEmpty || limit <= 0) {
      return const <Channel>[];
    }

    final byId = <String, Channel>{};
    final byCategoryAndName = <(String, String), Channel>{};
    final byName = <String, Channel>{};

    for (final ch in liveCatalog) {
      if (!ch.isLive) continue;
      if (ch.id.isNotEmpty) {
        byId.putIfAbsent(ch.id, () => ch);
      }
      final nameKey = _trendingNameMatchKey(ch.name);
      if (nameKey.isEmpty) continue;
      final catKey = (ch.category ?? '').trim().toLowerCase();
      if (catKey.isNotEmpty) {
        byCategoryAndName.putIfAbsent((catKey, nameKey), () => ch);
      }
      byName.putIfAbsent(nameKey, () => ch);
    }

    final resolved = <Channel>[];
    final seenIds = <String>{};

    for (final remote in remoteTrending) {
      if (!remote.isLive) continue;

      Channel? match = byId[remote.id];
      if (match == null) {
        final nameKey = _trendingNameMatchKey(remote.name);
        if (nameKey.isNotEmpty) {
          final catKey = (remote.category ?? '').trim().toLowerCase();
          if (catKey.isNotEmpty) {
            match = byCategoryAndName[(catKey, nameKey)];
          }
          match ??= byName[nameKey];
        }
      }

      if (match == null) continue;
      if (match.id.isEmpty || seenIds.add(match.id)) {
        resolved.add(match);
        if (resolved.length >= limit) break;
      }
    }

    return resolved;
  }

  static String _trendingNameMatchKey(String rawName) {
    final trimmed = rawName.trim();
    if (trimmed.isEmpty || trimmed == 'Unknown Channel') return '';
    final normalized = normalizeChannelName(trimmed).toLowerCase();
    return normalized.replaceAll(RegExp(r'[^a-z0-9]'), '');
  }

  // ─── Events, Announcements, Hero Banners, UI Config ─────────────────────

  Future<Map<String, String>> loadEventCategories() =>
      _remote.fetchEventCategories(baseUrl: getEffectiveEventsBaseUrl());

  Future<List<SportEvent>> loadEvents() async {
    final localEvents = _store.getLocalEvents();
    if (localEvents.isNotEmpty) return localEvents;

    await refreshEventsDirectly(force: true);
    return _store.getLocalEvents();
  }

  /// Refreshes live events directly when [cooldown] has elapsed since the last
  /// attempt, coalescing concurrent calls from Home and Events screens.
  Future<bool> refreshEventsIfStale({
    bool force = false,
    Duration cooldown = const Duration(seconds: 15),
  }) {
    final active = _activeEventsRefresh;
    if (active != null) return active;

    final now = _now();
    if (!force &&
        _lastDirectEventsRefreshAt != null &&
        now.difference(_lastDirectEventsRefreshAt!) < cooldown) {
      return Future<bool>.value(false);
    }

    _lastDirectEventsRefreshAt = now;
    final run = refreshEventsDirectly(force: force);
    _activeEventsRefresh = run;
    return run.whenComplete(() {
      if (identical(_activeEventsRefresh, run)) {
        _activeEventsRefresh = null;
      }
    });
  }

  Future<bool> _syncDirectEvents({bool force = false}) async {
    await _store.clearLocalEventsEndpointConfig();
    final candidates = getEffectiveEventsCandidateUrls();
    final res = await _remote.fetchLiveEventsWithResult(
      baseUrl: candidates.first,
      fallbackBaseUrls: candidates.skip(1).toList(growable: false),
      forceRefresh: force,
    );

    if (!res.succeeded) return false;

    final existing = _store.getLocalEvents();
    if (!force && !_eventsChanged(existing, res.events)) {
      return false;
    }

    await _store.saveLocalEvents(res.events);
    return true;
  }

  /// Refreshes live events directly from the configured public sports endpoint
  /// without querying Supabase DB or Realtime.
  ///
  /// Only writes to Hive and notifies listeners when events actually changed.
  Future<bool> refreshEventsDirectly({bool force = false}) async {
    _lastDirectEventsRefreshAt = _now();
    try {
      final changed = await _syncDirectEvents(force: force);
      if (changed) {
        _notify({CatalogSection.events});
      }
      return changed;
    } catch (e) {
      debugPrint('CatalogRepository: refreshEventsDirectly error: $e');
      return false;
    }
  }

  bool _inlineStreamsChanged(
    List<Map<String, dynamic>> prev,
    List<Map<String, dynamic>> next,
  ) {
    if (prev.length != next.length) return true;
    for (int i = 0; i < prev.length; i++) {
      if (!mapEquals(prev[i], next[i])) return true;
    }
    return false;
  }

  bool _eventsChanged(List<SportEvent> prev, List<SportEvent> next) {
    if (prev.length != next.length) return true;
    for (int i = 0; i < prev.length; i++) {
      final a = prev[i];
      final b = next[i];
      if (a.id != b.id ||
          a.status != b.status ||
          a.links != b.links ||
          a.startTime != b.startTime ||
          a.endTime != b.endTime ||
          a.linkNames.length != b.linkNames.length ||
          _inlineStreamsChanged(a.inlineStreams, b.inlineStreams) ||
          a.channels.length != b.channels.length) {
        return true;
      }
    }
    return false;
  }

  Future<List<Announcement>> loadAnnouncements() async {
    final local = _store.getLocalAnnouncements();
    if (local.isNotEmpty) return local;

    try {
      final remote = await _remote.getAnnouncements();
      await _store.saveLocalAnnouncements(remote);
      return remote;
    } catch (_) {
      return local;
    }
  }

  Future<List<HeroBannerItem>> loadHeroBanners() async {
    final local = _store.getLocalHeroBanners();
    if (local.isNotEmpty) return local;

    try {
      final remote = await _remote.getHeroBanners();
      await _store.saveLocalHeroBanners(remote);
      return remote;
    } catch (_) {
      return local;
    }
  }

  Future<void> saveUiConfig(AppUiConfig config) async {
    await _store.saveLocalUiConfig(config);
    _notify({CatalogSection.uiConfig});
  }

  Future<void> resetUiConfigToDefaults() async {
    await _store.resetLocalUiConfigToDefaults();
    _notify({CatalogSection.uiConfig});
  }

  Future<void> clearAllCache() async {
    await _store.clearAllCache();
    StreamDecryptor.clearEventsCaches();
    _notify(CatalogSection.values.toSet());
  }

  // ─── Background Sync & M3U Lifecycle ────────────────────────────────────

  /// Runs a coalesced version check against remote settings and refreshes any
  /// stale channels, categories, M3U playlists, events, announcements, banners,
  /// and UI config, notifying observers once for changed sections.
  Future<void> sync({
    bool forceM3uRefresh = false,
    bool includeEvents = true,
  }) {
    final existing = _activeSync;
    if (existing != null && !forceM3uRefresh) {
      return existing;
    }

    final run = _runSync(
      forceM3uRefresh: forceM3uRefresh,
      includeEvents: includeEvents,
    );
    _activeSync = run;
    return run.whenComplete(() {
      if (identical(_activeSync, run)) {
        _activeSync = null;
      }
    });
  }

  Future<void> _runSync({
    required bool forceM3uRefresh,
    required bool includeEvents,
  }) async {
    debugPrint('CatalogRepository: Starting background sync...');
    final changedSections = <CatalogSection>{};

    try {
      final remoteVersions = await _remote.getSyncVersions();
      if (remoteVersions == null) {
        debugPrint(
          'CatalogRepository: Remote versions unavailable; running direct M3U & events refresh.',
        );
        final m3uChanged = await _m3uSync.syncAllActiveCategories(
          force: forceM3uRefresh,
          minInterval: forceM3uRefresh ? null : const Duration(minutes: 15),
        );
        if (m3uChanged) {
          changedSections.addAll([
            CatalogSection.channels,
            CatalogSection.categories,
          ]);
        }
        if (includeEvents) {
          try {
            if (await _syncDirectEvents(force: forceM3uRefresh)) {
              changedSections.add(CatalogSection.events);
            }
          } catch (e) {
            debugPrint('CatalogRepository: Live events sync non-fatal error: $e');
          }
        }
        if (changedSections.isNotEmpty) {
          _notify(changedSections);
        }
        if (!_store.hasAnyLocalChannelData()) {
          throw Exception(
            'Failed to connect to server. Please check your internet connection.',
          );
        }
        return;
      }

      final remoteChannelsVer = remoteVersions['channels_version'] as int?;
      final remoteUiVer = remoteVersions['ui_config_version'] as int?;

      final localChannelsVer = _store.getLocalChannelsVersion();

      debugPrint(
        'CatalogRepository: Versions — Channels local=$localChannelsVer/remote=$remoteChannelsVer',
      );

      final cachedCategories = _store.getLocalCategories();
      final hasM3uCategories = cachedCategories.any((c) => c.active && c.isDirectM3u);
      final channelsOutdated = remoteChannelsVer == null ||
          remoteChannelsVer != localChannelsVer ||
          cachedCategories.isEmpty ||
          (_store.getLocalChannels().isEmpty && !hasM3uCategories);

      if (channelsOutdated) {
        debugPrint(
          'CatalogRepository: Channels/categories changed or empty; syncing from remote...',
        );
        final results = await Future.wait([
          _remote.getChannels(),
          _remote.getCategories(),
        ]);
        final remoteChannels = results[0] as List<Channel>;
        final remoteCategories = results[1] as List<Category>;

        final prevChannels = _store.getLocalChannels();
        final filteredChannels = _filterNonM3uChannels(
          remoteChannels,
          remoteCategories,
        );

        await _store.saveLocalChannels(filteredChannels);
        await _store.saveLocalCategories(remoteCategories);
        if (remoteChannelsVer != null) {
          await _store.saveLocalChannelsVersion(remoteChannelsVer);
        }

        final m3uChanged = await _m3uSync.reconcileCategories(remoteCategories);
        changedSections.add(CatalogSection.categories);
        if (m3uChanged || _channelsListChanged(prevChannels, filteredChannels)) {
          changedSections.add(CatalogSection.channels);
        }
      } else {
        final m3uChanged = await _m3uSync.syncAllActiveCategories(
          force: forceM3uRefresh,
          minInterval: forceM3uRefresh ? null : const Duration(minutes: 15),
        );
        if (m3uChanged) {
          changedSections.addAll([
            CatalogSection.channels,
            CatalogSection.categories,
          ]);
        }
      }

      if (includeEvents) {
        try {
          debugPrint('CatalogRepository: Syncing live events directly...');
          if (await _syncDirectEvents(force: forceM3uRefresh)) {
            changedSections.add(CatalogSection.events);
          }
        } catch (e) {
          debugPrint('CatalogRepository: Live events sync non-fatal error: $e');
        }
      }

      try {
        final remoteAnnouncements = await _remote.getAnnouncements();
        await _store.saveLocalAnnouncements(remoteAnnouncements);
        changedSections.add(CatalogSection.announcements);
      } catch (e) {
        debugPrint('CatalogRepository: Announcements sync failed: $e');
      }

      try {
        final remoteHeroBanners = await _remote.getHeroBanners();
        await _store.saveLocalHeroBanners(remoteHeroBanners);
        changedSections.add(CatalogSection.heroBanners);
      } catch (e) {
        debugPrint('CatalogRepository: Hero banners sync failed: $e');
      }

      try {
        final localUiVer = _store.getLocalUiConfigVersion();
        if (remoteUiVer != null &&
            (remoteUiVer != localUiVer || !_store.hasLocalUiConfig())) {
          debugPrint(
            'CatalogRepository: UI Config version changed ($localUiVer -> $remoteUiVer).',
          );
          AppUiConfig? uiConfig;
          if (remoteVersions['ui_config'] is Map) {
            uiConfig = AppUiConfig.fromJson(
              Map<String, dynamic>.from(remoteVersions['ui_config'] as Map),
            );
          } else {
            uiConfig = await _remote.getUiConfig();
          }
          if (uiConfig != null) {
            await _store.saveLocalUiConfig(uiConfig);
            await _store.saveLocalUiConfigVersion(remoteUiVer);
            changedSections.add(CatalogSection.uiConfig);
          }
        }
      } catch (e) {
        debugPrint('CatalogRepository: UI Config sync failed: $e');
      }

      if (changedSections.isNotEmpty) {
        _notify(changedSections);
      }
      debugPrint('CatalogRepository: Background sync completed.');
    } catch (e, stackTrace) {
      debugPrint('CatalogRepository: Error during sync: $e\n$stackTrace');
    }
  }

  /// Refreshes all active M3U-backed categories directly from their stored
  /// `m3u_url` endpoints without hitting Supabase database tables.
  Future<bool> refreshM3uDirectly({
    bool force = false,
    Duration? minInterval,
  }) async {
    final changed = await _m3uSync.syncAllActiveCategories(
      force: force,
      minInterval: minInterval,
    );
    if (changed) {
      _notify({CatalogSection.channels, CatalogSection.categories});
    }
    return changed;
  }

  /// Refreshes a single M3U-backed [category] directly if due (throttled per
  /// category + URL by [cooldown] unless [force] is true).
  Future<bool> refreshM3uCategoryIfDue(
    Category category, {
    bool force = false,
    Duration cooldown = const Duration(seconds: 15),
  }) async {
    final url = category.effectiveM3uUrl;
    if (!category.active || url == null) return false;

    final key = (category.id, url);
    final now = _now();
    final last = _lastCategorySyncAttemptAt[key];
    if (!force && last != null && now.difference(last) < cooldown) {
      return false;
    }
    _lastCategorySyncAttemptAt[key] = now;

    final changed = await _m3uSync.syncCategory(category, force: force);
    if (changed) {
      _notify({CatalogSection.channels, CatalogSection.categories});
    }
    return changed;
  }

  /// Lightweight check for admin `m3u_url` edits when realtime events were missed
  /// while backgrounded.
  Future<bool> checkForCategoryChangesIfDue({
    Duration cooldown = const Duration(minutes: 2),
    Duration? m3uMinInterval,
  }) async {
    final now = _now();
    if (_lastCategoryVersionCheckAt != null &&
        now.difference(_lastCategoryVersionCheckAt!) < cooldown) {
      return false;
    }
    _lastCategoryVersionCheckAt = now;

    try {
      final remoteVersions = await _remote.getSyncVersions();
      if (remoteVersions == null) return false;

      final remoteChannelsVer = remoteVersions['channels_version'] as int?;
      final localChannelsVer = _store.getLocalChannelsVersion();

      if (remoteChannelsVer != null && remoteChannelsVer != localChannelsVer) {
        final results = await Future.wait([
          _remote.getCategories(),
          _remote.getChannels(),
        ]);
        final remoteCategories = results[0] as List<Category>;
        final remoteChannels = results[1] as List<Channel>;
        final prevChannels = _store.getLocalChannels();
        final filteredChannels = _filterNonM3uChannels(
          remoteChannels,
          remoteCategories,
        );

        await _store.saveLocalCategories(remoteCategories);
        await _store.saveLocalChannels(filteredChannels);
        await _store.saveLocalChannelsVersion(remoteChannelsVer);

        final m3uChanged = await _m3uSync.reconcileCategories(remoteCategories);
        final sections = <CatalogSection>{CatalogSection.categories};
        if (m3uChanged || _channelsListChanged(prevChannels, filteredChannels)) {
          sections.add(CatalogSection.channels);
        }
        _notify(sections);
        return true;
      }

      return await refreshM3uDirectly(minInterval: m3uMinInterval);
    } catch (e) {
      debugPrint('CatalogRepository: Category change check failed: $e');
      return false;
    }
  }

  List<Channel> _filterNonM3uChannels(
    List<Channel> remoteChannels,
    List<Category> remoteCategories,
  ) {
    final m3uCategoryKeys = <String>{};
    for (final cat in remoteCategories.where((c) => c.active && c.isDirectM3u)) {
      final idKey = cat.id.trim().toLowerCase();
      final nameKey = cat.name.trim().toLowerCase();
      if (idKey.isNotEmpty) m3uCategoryKeys.add(idKey);
      if (nameKey.isNotEmpty) m3uCategoryKeys.add(nameKey);
    }

    if (m3uCategoryKeys.isEmpty) {
      return remoteChannels;
    }

    return remoteChannels.where((ch) {
      final chCat = (ch.category ?? '').trim().toLowerCase();
      return !m3uCategoryKeys.contains(chCat);
    }).toList(growable: false);
  }

  bool _channelsListChanged(List<Channel> prev, List<Channel> next) {
    if (prev.length != next.length) return true;
    for (var i = 0; i < prev.length; i++) {
      final a = prev[i];
      final b = next[i];
      if (a.id != b.id ||
          a.name != b.name ||
          a.streamUrl != b.streamUrl ||
          a.category != b.category ||
          a.isLive != b.isLive ||
          a.logo != b.logo) {
        return true;
      }
    }
    return false;
  }

  bool _hasExpiredTokenizedStreams(
    List<Channel> channels,
    CategoryM3uMeta meta,
  ) {
    if (channels.isEmpty) return false;
    final sampleUrl = channels.first.streamUrl;
    final hasToken = sampleUrl.contains('edge-cache-token=') ||
        RegExp(r'(?:^|[?&~])expires=\d+', caseSensitive: false)
            .hasMatch(sampleUrl);
    if (!hasToken) return false;

    final now = _now();
    final expiresMatch = RegExp(
      r'(?:^|[?&~])expires=(\d+)',
      caseSensitive: false,
    ).firstMatch(sampleUrl);
    if (expiresMatch != null) {
      final expiresSec = int.tryParse(expiresMatch.group(1)!);
      if (expiresSec != null &&
          expiresSec <= (now.millisecondsSinceEpoch ~/ 1000) + 60) {
        return true;
      }
    }

    final lastSyncedAt = meta.lastSyncedAt;
    return lastSyncedAt == null ||
        now.difference(lastSyncedAt) >= const Duration(minutes: 25);
  }

  void _notify(Set<CatalogSection> sections) {
    if (sections.isEmpty) return;
    _onSectionsChanged?.call(sections);
  }
}
