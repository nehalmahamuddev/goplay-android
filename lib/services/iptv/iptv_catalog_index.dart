import '../../models/channel.dart';
import '../../models/iptv_playlist.dart';

/// Immutable, pre-indexed view over a single [IptvPlaylist]'s Channels.
///
/// Built once per `(channels, sortCategoriesByCount, hideAllCategory)` change
/// so category tabs, O(1) ID lookups, search filtering, and bounded Playback
/// Session scoping never recompute or allocate inside widget `build()` paths.
class IptvChannelCatalogIndex {
  final List<Channel> allChannels;
  final List<IptvGroupedCategory> categories;
  final Map<String, Channel> byId;
  final Map<String, int> categoryIndexByLowerTitle;
  final Map<String, List<Channel>> channelsByCategory;
  final Map<String, List<Channel>>? _tabFilterCache;

  const IptvChannelCatalogIndex._({
    required this.allChannels,
    required this.categories,
    required this.byId,
    required this.categoryIndexByLowerTitle,
    required this.channelsByCategory,
    Map<String, List<Channel>>? tabFilterCache,
  }) : _tabFilterCache = tabFilterCache;

  static const IptvChannelCatalogIndex empty = IptvChannelCatalogIndex._(
    allChannels: <Channel>[],
    categories: <IptvGroupedCategory>[],
    byId: <String, Channel>{},
    categoryIndexByLowerTitle: <String, int>{},
    channelsByCategory: <String, List<Channel>>{},
  );

  /// Builds an immutable [IptvChannelCatalogIndex] using GoPlay's canonical
  /// category grouping and sorting rules:
  /// 1. Filters to valid channels with non-empty `streamUrl`.
  /// 2. Preserves insertion order across `groupTitle` (fallback `'Undefined'`).
  /// 3. Sorts non-All groups descending by channel count when [sortByCountDesc].
  /// 4. Prepends synthetic `"All"` tab at index 0 unless [hideAllCategory].
  factory IptvChannelCatalogIndex.build(
    List<Channel> channels, {
    bool sortByCountDesc = false,
    bool hideAllCategory = false,
  }) {
    final valid = <Channel>[];
    final byId = <String, Channel>{};
    final groupedMap = <String, List<Channel>>{};

    for (final ch in channels) {
      if (ch.streamUrl.trim().isEmpty) continue;
      valid.add(ch);
      byId.putIfAbsent(ch.id, () => ch);
      final rawCat = ch.category?.trim();
      final key = (rawCat != null && rawCat.isNotEmpty) ? rawCat : 'Undefined';
      groupedMap.putIfAbsent(key, () => <Channel>[]).add(ch);
    }

    final groups = <IptvGroupedCategory>[
      for (final entry in groupedMap.entries)
        IptvGroupedCategory(
          title: entry.key,
          channels: List<Channel>.unmodifiable(entry.value),
          tabLabel: '${entry.key} (${entry.value.length})',
        ),
    ];

    if (sortByCountDesc && groups.length > 1) {
      groups.sort((a, b) => b.count.compareTo(a.count));
    }

    final unmodifiableValid = List<Channel>.unmodifiable(valid);
    if (!hideAllCategory) {
      groups.insert(
        0,
        IptvGroupedCategory(
          title: 'All',
          channels: unmodifiableValid,
          isAllTab: true,
          tabLabel: 'All (${unmodifiableValid.length})',
        ),
      );
    }

    final unmodifiableGroups = List<IptvGroupedCategory>.unmodifiable(groups);
    final indexMap = <String, int>{};
    final byCategory = <String, List<Channel>>{};
    for (var i = 0; i < unmodifiableGroups.length; i++) {
      final group = unmodifiableGroups[i];
      indexMap[group.title.toLowerCase()] = i;
      byCategory[group.title] = group.channels;
    }

    return IptvChannelCatalogIndex._(
      allChannels: unmodifiableValid,
      categories: unmodifiableGroups,
      byId: Map<String, Channel>.unmodifiable(byId),
      categoryIndexByLowerTitle: Map<String, int>.unmodifiable(indexMap),
      channelsByCategory: Map<String, List<Channel>>.unmodifiable(byCategory),
      tabFilterCache: <String, List<Channel>>{},
    );
  }

  bool get isEmpty => allChannels.isEmpty;
  int get totalChannels => allChannels.length;

  /// O(1) lookup for pre-sliced immutable channels in a category by [title].
  List<Channel> channelsForCategory(String title) {
    final exact = channelsByCategory[title];
    if (exact != null) return exact;
    final idx = categoryIndexByLowerTitle[title.toLowerCase()];
    if (idx != null && idx >= 0 && idx < categories.length) {
      return categories[idx].channels;
    }
    return const <Channel>[];
  }

  /// Filters channels for a single mounted category tab [tabIndex] without
  /// touching any other tab, reusing cached `Channel.searchIndex` and memoizing
  /// recent `(tabIndex, query)` results so unrelated widget rebuilds stay O(1).
  List<Channel> filterTab(int tabIndex, String rawQuery) {
    if (tabIndex < 0 || tabIndex >= categories.length) {
      return const <Channel>[];
    }
    final query = rawQuery.trim().toLowerCase();
    final source = categories[tabIndex].channels;
    if (query.isEmpty) return source;

    final cache = _tabFilterCache;
    if (cache != null) {
      final cacheKey = '$tabIndex\u0000$query';
      final hit = cache[cacheKey];
      if (hit != null) return hit;

      final filtered = List<Channel>.unmodifiable([
        for (final ch in source)
          if (ch.searchIndex.contains(query)) ch,
      ]);
      if (cache.length >= 16) {
        cache.remove(cache.keys.first);
      }
      cache[cacheKey] = filtered;
      return filtered;
    }

    return filterChannels(source, query);
  }

  /// Fast title/category filter reusing `Channel.searchIndex`.
  static List<Channel> filterChannels(List<Channel> source, String rawQuery) {
    final query = rawQuery.trim().toLowerCase();
    if (query.isEmpty) return source;
    return [
      for (final ch in source)
        if (ch.searchIndex.contains(query)) ch,
    ];
  }

  /// Bounds the adjacent [Channel] scope passed into `PlaybackSessionCoordinator`
  /// so launching a channel from a 15,000-entry `"All"` tab stays instant and
  /// lightweight while preserving smooth Next/Prev zapping around [selected].
  static List<Channel> boundedPlaybackScope(
    List<Channel> scopeChannels,
    Channel selected, {
    int maxScope = 300,
    int halfWindow = 150,
  }) {
    if (scopeChannels.isEmpty) return <Channel>[selected];
    if (scopeChannels.length <= maxScope) {
      final hasSelected = scopeChannels.any((c) => c.id == selected.id);
      if (hasSelected) return List<Channel>.unmodifiable(scopeChannels);
      return List<Channel>.unmodifiable([selected, ...scopeChannels]);
    }

    final idx = scopeChannels.indexWhere((c) => c.id == selected.id);
    if (idx < 0) {
      final slice = scopeChannels.take(maxScope - 1);
      return List<Channel>.unmodifiable([selected, ...slice]);
    }

    var start = idx - halfWindow;
    var end = idx + halfWindow;
    if (start < 0) {
      end = (end - start).clamp(0, scopeChannels.length);
      start = 0;
    } else if (end > scopeChannels.length) {
      start = (start - (end - scopeChannels.length)).clamp(0, scopeChannels.length);
      end = scopeChannels.length;
    }

    return List<Channel>.unmodifiable(scopeChannels.sublist(start, end));
  }

  /// Matches an updated [Channel] inside a freshly parsed playlist, resilient
  /// to shifted M3U item indices when upstream channels are added or removed.
  static Channel? findMatchingRefreshedChannel(
    Channel target,
    List<Channel> candidates,
  ) {
    if (candidates.isEmpty) return null;

    final targetNameNorm = target.name.trim().toLowerCase();
    final targetTvgNorm = target.tvgId?.trim().toLowerCase();
    final targetCatNorm = target.category?.trim().toLowerCase();

    for (final c in candidates) {
      if (c.id == target.id && c.name.trim().toLowerCase() == targetNameNorm) {
        return c;
      }
    }
    if (targetTvgNorm != null && targetTvgNorm.isNotEmpty) {
      Channel? tvgFallback;
      for (final c in candidates) {
        if (c.tvgId?.trim().toLowerCase() == targetTvgNorm) {
          if (c.name.trim().toLowerCase() == targetNameNorm) return c;
          tvgFallback ??= c;
        }
      }
      if (tvgFallback != null) return tvgFallback;
    }
    if (targetNameNorm.isNotEmpty) {
      Channel? nameFallback;
      for (final c in candidates) {
        if (c.name.trim().toLowerCase() == targetNameNorm) {
          if (targetCatNorm != null &&
              targetCatNorm.isNotEmpty &&
              c.category?.trim().toLowerCase() == targetCatNorm) {
            return c;
          }
          nameFallback ??= c;
        }
      }
      if (nameFallback != null) return nameFallback;
    }
    for (final c in candidates) {
      if (c.id == target.id) return c;
    }
    return null;
  }
}
