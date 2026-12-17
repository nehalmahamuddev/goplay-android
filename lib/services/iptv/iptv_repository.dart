import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show compute;

import '../../models/channel.dart';
import '../../models/iptv_playlist.dart';
import 'iptv_catalog_index.dart';
import 'iptv_source_engine.dart';
import 'iptv_storage_adapter.dart';
import 'playlist_parser.dart';

/// Top-level isolate JSON codec for lightweight backup export.
String _encodeBackupPayload(Map<String, dynamic> payload) {
  return const JsonEncoder.withIndent('  ').convert(payload);
}

/// Top-level isolate JSON decoder for backup import.
dynamic _decodeBackupPayload(String raw) => jsonDecode(raw);

/// Result of recovering a failed IPTV playback channel from its parent source.
class IptvRecoveredChannel {
  final Channel channel;
  final List<Channel> updatedScope;

  const IptvRecoveredChannel({
    required this.channel,
    required this.updatedScope,
  });
}

/// Deep IPTV Playlist repository coordinating split Hive persistence, an
/// in-memory Channel LRU cache, concurrent refresh coalescing, 24-hour cache
/// & ETag/hash validation, lazy cross-playlist search, and protocol ingestion
/// behind a single narrow interface.
class IptvRepository {
  IptvRepository({
    IptvStorageAdapter? storage,
    IptvSourceEngine? source,
    int channelCacheCapacity = 4,
    bool useIsolates = true,
  })  : _storage = storage ?? HiveIptvStorageAdapter(),
        _source = source ?? IptvSourceEngine(useIsolates: useIsolates),
        _channelCacheCapacity = channelCacheCapacity,
        _useIsolates = useIsolates;

  final IptvStorageAdapter _storage;
  final IptvSourceEngine _source;
  final int _channelCacheCapacity;
  final bool _useIsolates;

  /// LRU cache mapping `playlistId -> unmodifiable List<Channel>`.
  final LinkedHashMap<String, List<Channel>> _channelCache = LinkedHashMap();
  final Map<String, Future<IptvPlaylist?>> _inFlightRefreshes = {};
  List<IptvPlaylist>? _metadataCache;

  IptvSourceEngine get source => _source;
  bool get isStorageInitialized => _storage.isInitialized;

  Future<void> ensureInitialized() => _storage.ensureInitialized();

  void _putChannelCache(String playlistId, List<Channel> channels) {
    final immutable = List<Channel>.unmodifiable(channels);
    _channelCache.remove(playlistId);
    _channelCache[playlistId] = immutable;
    while (_channelCache.length > _channelCacheCapacity) {
      _channelCache.remove(_channelCache.keys.first);
    }
  }

  List<Channel>? _getChannelCache(String playlistId) {
    final hit = _channelCache.remove(playlistId);
    if (hit != null) {
      _channelCache[playlistId] = hit;
    }
    return hit;
  }

  /// Loads lightweight [IptvPlaylist] metadata in persisted custom order
  /// (never decodes Channel JSON blobs).
  Future<List<IptvPlaylist>> getPlaylists({bool bypassCache = false}) async {
    if (!bypassCache && _metadataCache != null) {
      return List<IptvPlaylist>.unmodifiable(_metadataCache!);
    }
    final list = await _storage.loadPlaylistMetadatas();
    _metadataCache = List<IptvPlaylist>.from(list);
    return List<IptvPlaylist>.unmodifiable(_metadataCache!);
  }

  /// Lazily loads [Channel]s for a single [playlistId] (LRU -> atomic disk
  /// cache / lazy Hive box). If the disk cache was corrupt and auto-deleted,
  /// transparently falls back to re-fetching the playlist when possible.
  Future<List<Channel>> getChannels(String playlistId) async {
    final cached = _getChannelCache(playlistId);
    if (cached != null) return cached;

    final loaded = await _storage.loadPlaylistChannels(playlistId);
    if (loaded.isEmpty &&
        _storage is HiveIptvStorageAdapter &&
        _storage.consumeCorruptCacheFlag(playlistId)) {
      try {
        final playlists = await getPlaylists();
        final owner = playlists.where((p) => p.id == playlistId).firstOrNull;
        if (owner != null && owner.canResync) {
          await refreshPlaylist(playlistId, force: true);
          final recovered = _getChannelCache(playlistId);
          if (recovered != null) return recovered;
        }
      } catch (_) {}
    }
    _putChannelCache(playlistId, loaded);
    return _channelCache[playlistId]!;
  }

  /// Fetches, validates, and persists a new [IptvPlaylist]. Rejects empty or
  /// failing sources rather than saving an empty or fake stub.
  Future<IptvPlaylist> addPlaylist(
    IptvPlaylist draft, {
    String? rawLocalContent,
  }) async {
    final fetchResult = await _source.fetchPlaylist(
      draft,
      rawLocalContent: rawLocalContent,
      forceRefresh: true,
    );
    if (fetchResult.channels.isEmpty) {
      throw StateError('No playable channels were found in "${draft.name}"');
    }

    final effectiveEpg =
        (draft.epgUrl != null && draft.epgUrl!.trim().isNotEmpty)
            ? draft.epgUrl
            : fetchResult.detectedEpgUrl;

    final savedMeta = draft.copyWith(
      epgUrl: effectiveEpg,
      etag: fetchResult.etag,
      lastModified: fetchResult.lastModified,
      contentHash: fetchResult.contentHash,
      stalkerToken: fetchResult.stalkerToken ?? draft.stalkerToken,
      stalkerExpiry: fetchResult.stalkerExpiry ?? draft.stalkerExpiry,
      xtreamExpiry: fetchResult.xtreamExpiry ?? draft.xtreamExpiry,
      lastSync: DateTime.now(),
      channelCount: fetchResult.channels.length,
      channels: const [],
    );

    await _storage.savePlaylistChannels(savedMeta.id, fetchResult.channels);
    await _storage.savePlaylistMetadata(savedMeta, prependIfNew: true);
    _putChannelCache(savedMeta.id, fetchResult.channels);

    final current = List<IptvPlaylist>.from(
      _metadataCache ?? await _storage.loadPlaylistMetadatas(),
    );
    current.removeWhere((p) => p.id == savedMeta.id);
    current.insert(0, savedMeta);
    _metadataCache = current;
    return savedMeta;
  }

  /// Saves an already-constructed playlist (e.g. demo/sample pack) directly
  /// into split storage without hitting the network.
  Future<IptvPlaylist> savePrebuiltPlaylist(
    IptvPlaylist playlist, {
    List<Channel>? channels,
    bool prependIfNew = true,
  }) async {
    final effectiveChannels = channels ?? playlist.channels;
    final meta = playlist.copyWith(
      channelCount: effectiveChannels.length,
      channels: const [],
    );
    await _storage.savePlaylistChannels(meta.id, effectiveChannels);
    await _storage.savePlaylistMetadata(meta, prependIfNew: prependIfNew);
    _putChannelCache(meta.id, effectiveChannels);

    final current = List<IptvPlaylist>.from(
      _metadataCache ?? await _storage.loadPlaylistMetadatas(),
    );
    final idx = current.indexWhere((p) => p.id == meta.id);
    if (idx >= 0) {
      current[idx] = meta;
    } else if (prependIfNew) {
      current.insert(0, meta);
    } else {
      current.add(meta);
    }
    _metadataCache = current;
    return meta;
  }

  /// Updates an existing playlist.
  /// - When [resync] is false: updates metadata locally with zero network calls
  ///   and preserves existing Channels intact.
  /// - When [resync] is true: fetches fresh Channels first; if fetching fails,
  ///   rethrows while leaving existing cached Channels untouched.
  Future<IptvPlaylist> updatePlaylist(
    IptvPlaylist updated, {
    bool resync = false,
    String? rawLocalContent,
  }) async {
    IptvPlaylist effectiveMeta = updated.withoutChannels();

    if (resync) {
      final fetchResult = await _source.fetchPlaylist(
        updated,
        rawLocalContent: rawLocalContent,
        forceRefresh: true,
      );
      if (!fetchResult.notModified) {
        if (fetchResult.channels.isEmpty) {
          throw StateError(
            'Updated source returned 0 channels; keeping cached channels',
          );
        }
        await _storage.savePlaylistChannels(
          updated.id,
          fetchResult.channels,
        );
        _putChannelCache(updated.id, fetchResult.channels);
      }

      final effectiveEpg =
          (updated.epgUrl != null && updated.epgUrl!.trim().isNotEmpty)
              ? updated.epgUrl
              : fetchResult.detectedEpgUrl;

      effectiveMeta = effectiveMeta.copyWith(
        epgUrl: effectiveEpg,
        etag: fetchResult.etag ?? updated.etag,
        lastModified: fetchResult.lastModified ?? updated.lastModified,
        contentHash: fetchResult.contentHash ?? updated.contentHash,
        stalkerToken: fetchResult.stalkerToken ?? updated.stalkerToken,
        stalkerExpiry: fetchResult.stalkerExpiry ?? updated.stalkerExpiry,
        xtreamExpiry: fetchResult.xtreamExpiry ?? updated.xtreamExpiry,
        lastSync: DateTime.now(),
        channelCount: fetchResult.notModified
            ? updated.effectiveChannelCount
            : fetchResult.channels.length,
      );
    }

    await _storage.savePlaylistMetadata(effectiveMeta);

    final current = List<IptvPlaylist>.from(
      _metadataCache ?? await _storage.loadPlaylistMetadatas(),
    );
    final idx = current.indexWhere((p) => p.id == effectiveMeta.id);
    if (idx >= 0) {
      current[idx] = effectiveMeta;
    } else {
      current.insert(0, effectiveMeta);
    }
    _metadataCache = current;
    return effectiveMeta;
  }

  /// Refreshes a single playlist by [id], deduplicating concurrent requests.
  ///
  /// When [force] is false and [cacheEnabled] is true, skips remote fetch while
  /// the 24-hour freshness window holds. When revalidating, honors `304 Not
  /// Modified` and identical content hashes without rewriting Channel storage.
  Future<IptvPlaylist?> refreshPlaylist(
    String id, {
    bool force = false,
    bool cacheEnabled = true,
  }) {
    final existing = _inFlightRefreshes[id];
    if (existing != null) return existing;

    final future = _performRefresh(
      id,
      force: force,
      cacheEnabled: cacheEnabled,
    ).whenComplete(() {
      _inFlightRefreshes.remove(id);
    });
    _inFlightRefreshes[id] = future;
    return future;
  }

  /// Checks whether a file-backed local playlist's source file has been
  /// modified more recently than its cached copy (`source.mtime > cache.mtime`).
  Future<bool> _isLocalFileStale(
    IptvPlaylist playlist, {
    required bool cacheEnabled,
  }) async {
    final localPath = playlist.localFilePath;
    if (localPath == null) return false;
    if (playlist.effectiveChannelCount == 0 || !cacheEnabled) return true;

    DateTime? sourceMtime;
    try {
      final file = File(localPath);
      if (!await file.exists()) return false;
      sourceMtime = await file.lastModified();
    } catch (_) {
      return false;
    }

    DateTime? cacheMtime;
    if (_storage is HiveIptvStorageAdapter) {
      cacheMtime = await _storage.getChannelCacheLastModified(playlist.id);
    }
    cacheMtime ??= playlist.lastSync;
    if (cacheMtime == null) return true;

    return sourceMtime.isAfter(cacheMtime);
  }

  Future<IptvPlaylist?> _performRefresh(
    String id, {
    required bool force,
    required bool cacheEnabled,
  }) async {
    final list = await getPlaylists();
    final idx = list.indexWhere((p) => p.id == id);
    if (idx == -1) return null;
    final target = list[idx];

    if (!force) {
      if (target.hasRemoteEndpoint) {
        if (!target.needsBackgroundRevalidation(cacheEnabled: cacheEnabled)) {
          return target;
        }
      } else if (target.localFilePath != null) {
        final localStale = await _isLocalFileStale(
          target,
          cacheEnabled: cacheEnabled,
        );
        if (!localStale) return target;
      } else {
        return target;
      }
    }

    final fetchResult = await _source.fetchPlaylist(
      target,
      forceRefresh: force,
    );

    if (fetchResult.notModified) {
      final touched = target.copyWith(
        etag: fetchResult.etag ?? target.etag,
        lastModified: fetchResult.lastModified ?? target.lastModified,
        contentHash: fetchResult.contentHash ?? target.contentHash,
        lastSync: DateTime.now(),
        channels: const [],
      );
      await _storage.savePlaylistMetadata(touched);
      _updateMetadataCacheItem(touched);
      return touched;
    }

    if (fetchResult.channels.isEmpty) {
      throw StateError(
        'Remote playlist returned 0 channels; keeping cached channels',
      );
    }

    final effectiveEpg =
        (target.epgUrl != null && target.epgUrl!.trim().isNotEmpty)
            ? target.epgUrl
            : fetchResult.detectedEpgUrl;

    final refreshedMeta = target.copyWith(
      epgUrl: effectiveEpg,
      etag: fetchResult.etag,
      lastModified: fetchResult.lastModified,
      contentHash: fetchResult.contentHash,
      stalkerToken: fetchResult.stalkerToken ?? target.stalkerToken,
      stalkerExpiry: fetchResult.stalkerExpiry ?? target.stalkerExpiry,
      xtreamExpiry: fetchResult.xtreamExpiry ?? target.xtreamExpiry,
      lastSync: DateTime.now(),
      channelCount: fetchResult.channels.length,
      channels: const [],
    );

    await _storage.savePlaylistChannels(id, fetchResult.channels);
    await _storage.savePlaylistMetadata(refreshedMeta);
    _putChannelCache(id, fetchResult.channels);
    _updateMetadataCacheItem(refreshedMeta);
    return refreshedMeta;
  }

  void _updateMetadataCacheItem(IptvPlaylist item) {
    final current = _metadataCache;
    if (current == null) return;
    final idx = current.indexWhere((p) => p.id == item.id);
    if (idx >= 0) {
      current[idx] = item;
    }
  }

  /// Revalidates stale remote playlists (24h TTL) and modified local file
  /// playlists (mtime check) with bounded concurrency (max 3 in flight) while
  /// strictly honoring [cacheEnabled].
  Future<void> syncStalePlaylists({
    required bool cacheEnabled,
    int maxConcurrency = 3,
    void Function(String id)? onStart,
    void Function(String id)? onDone,
    void Function(String id, String error)? onError,
  }) async {
    final list = await getPlaylists();
    final stale = <IptvPlaylist>[];
    for (final p in list) {
      if (p.needsBackgroundRevalidation(cacheEnabled: cacheEnabled)) {
        stale.add(p);
      } else if (p.localFilePath != null &&
          await _isLocalFileStale(p, cacheEnabled: cacheEnabled)) {
        stale.add(p);
      }
    }
    if (stale.isEmpty) return;

    await _runBounded(stale, maxConcurrency, (p) async {
      onStart?.call(p.id);
      try {
        await refreshPlaylist(p.id, force: false, cacheEnabled: cacheEnabled);
        onDone?.call(p.id);
      } catch (e) {
        onError?.call(p.id, e.toString());
      }
    });
  }

  /// Persists a reordered list of playlist IDs without touching Channel blobs.
  Future<List<IptvPlaylist>> reorderPlaylists(int oldIndex, int newIndex) async {
    final current = List<IptvPlaylist>.from(await getPlaylists());
    if (oldIndex < 0 || oldIndex >= current.length) return current;
    if (newIndex < 0 || newIndex > current.length) return current;

    if (oldIndex < newIndex) newIndex -= 1;
    final item = current.removeAt(oldIndex);
    current.insert(newIndex, item);

    _metadataCache = current;
    await _storage.savePlaylistOrder([for (final p in current) p.id]);
    return List<IptvPlaylist>.unmodifiable(current);
  }

  /// Deletes playlists, their lazy Channel rows, LRU entries, and orphaned
  /// per-playlist view configs in one cascading operation.
  Future<List<IptvPlaylist>> deletePlaylists(Iterable<String> ids) async {
    final idSet = ids.toSet();
    if (idSet.isEmpty) return await getPlaylists();

    for (final id in idSet) {
      await _storage.deletePlaylist(id);
      _channelCache.remove(id);
    }

    // Cascade cleanup of per-playlist view configs.
    final configs = Map<String, IptvViewConfig>.from(
      await _storage.loadViewConfigs(),
    );
    var configsChanged = false;
    for (final id in idSet) {
      if (configs.remove(id) != null) configsChanged = true;
    }
    if (configsChanged) {
      await _storage.saveViewConfigs(configs);
    }

    final remaining = (await getPlaylists())
        .where((p) => !idSet.contains(p.id))
        .toList();
    _metadataCache = remaining;
    return List<IptvPlaylist>.unmodifiable(remaining);
  }

  Future<void> clearAllPlaylists() async {
    await _storage.clearAllPlaylists();
    _channelCache.clear();
    _metadataCache = <IptvPlaylist>[];

    // Keep global `'default'` view config while removing playlist-specific ones.
    final configs = await _storage.loadViewConfigs();
    final defaultCfg = configs['default'];
    await _storage.saveViewConfigs(
      defaultCfg != null ? {'default': defaultCfg} : const {},
    );
  }

  /// Lazy cross-playlist search that scans cached/stored Channel lists without
  /// pinning all playlists permanently into RAM.
  Future<List<({IptvPlaylist playlist, Channel channel})>>
      searchChannelsAcrossPlaylists(
    String rawQuery, {
    int limit = 60,
  }) async {
    final query = rawQuery.trim().toLowerCase();
    if (query.length < 2) return const [];

    final playlists = await getPlaylists();
    final results = <({IptvPlaylist playlist, Channel channel})>[];

    for (final playlist in playlists) {
      // Read from LRU if already warm; otherwise load lazily without evicting
      // the user's active playlists from the small LRU cache.
      final channels = _channelCache[playlist.id] ??
          await _storage.loadPlaylistChannels(playlist.id);

      for (final ch in channels) {
        if (ch.searchIndex.contains(query)) {
          results.add((playlist: playlist, channel: ch));
          if (results.length >= limit) return results;
        }
      }
    }
    return results;
  }

  /// Resolves a lazy Stalker or remote ClearKey [Channel] right before play.
  Future<Channel> resolveChannelForPlayback(Channel channel) =>
      _source.resolveChannelForPlayback(channel);

  /// Loads seasons & playable episodes lazily for an Xtream Series channel.
  Future<List<XtreamSeriesSeason>> loadXtreamSeriesSeasons(
    IptvPlaylist playlist,
    Channel seriesChannel,
  ) =>
      _source.fetchXtreamSeriesSeasons(playlist, seriesChannel);

  /// Fast owner lookup & recovery when an active IPTV playback stream fails.
  ///
  /// Matches owning playlist by ID prefix FIRST against metadata alone — so
  /// curated Catalog channel IDs return `null` immediately without ever loading
  /// lazy Channel blobs.
  Future<IptvRecoveredChannel?> recoverFailedChannel(
    Channel failedChannel,
  ) async {
    final playlists = await getPlaylists();
    final owner = _findOwnerPlaylistMetadata(failedChannel, playlists);
    if (owner == null) return null;

    Channel? candidate;
    List<Channel> ownerChannels = await getChannels(owner.id);

    if (owner.hasRemoteEndpoint) {
      try {
        final refreshed = await refreshPlaylist(owner.id, force: true);
        if (refreshed != null) {
          ownerChannels = await getChannels(owner.id);
          candidate = IptvChannelCatalogIndex.findMatchingRefreshedChannel(
            failedChannel,
            ownerChannels,
          );
        }
      } catch (_) {}
    }

    final base = candidate ?? failedChannel;
    Channel? resolved;
    if (_needsIptvResolution(base)) {
      try {
        resolved = await _source.resolveChannelForPlayback(base);
      } catch (_) {}
    }

    final fresh = resolved ?? candidate;
    if (fresh == null) return null;

    final boundedScope = IptvChannelCatalogIndex.boundedPlaybackScope(
      ownerChannels,
      fresh,
    );
    return IptvRecoveredChannel(channel: fresh, updatedScope: boundedScope);
  }

  IptvPlaylist? _findOwnerPlaylistMetadata(
    Channel channel,
    List<IptvPlaylist> playlists,
  ) {
    // 1. O(P) fast prefix match (every IPTV channel ID is `<playlistId>_...`).
    for (final p in playlists) {
      if (channel.id.startsWith('${p.id}_')) {
        return p;
      }
    }
    // 2. Check already-warm LRU cache entries only (never wake cold playlists).
    for (final p in playlists) {
      final cached = _channelCache[p.id];
      if (cached != null && cached.any((c) => c.id == channel.id)) {
        return p;
      }
    }
    return null;
  }

  static bool _needsIptvResolution(Channel ch) {
    return ch.streamUrl.contains('action=create_link') ||
        (ch.drm?.isClearKey == true &&
            (ch.drm?.clearKeys?.isEmpty ?? true) &&
            ch.drm?.licenseUrl != null);
  }

  /// Exports selected playlists as a lossless `#EXTM3U` document preserving
  /// `url-tvg`, `#KODIPROP`, `#EXTVLCOPT`, and `#EXTHTTP`.
  Future<({String m3u, int totalChannels})> exportM3u(
    Iterable<String> playlistIds,
  ) async {
    final idSet = playlistIds.toSet();
    final playlists = (await getPlaylists())
        .where((p) => idSet.contains(p.id))
        .toList();
    final byId = <String, List<Channel>>{};
    var total = 0;

    for (final p in playlists) {
      final chs = await getChannels(p.id);
      byId[p.id] = chs;
      total += chs.length;
    }

    final m3u = buildM3uExportString(playlists, channelsByPlaylistId: byId);
    return (m3u: m3u, totalChannels: total);
  }

  /// Exports a lightweight v2 JSON backup on a background isolate:
  /// - Includes playlist definitions in custom order, IPTV settings, view
  ///   configs, IPTV Bookmarks, and EPG Sources.
  /// - Omits re-syncable remote Channel blobs (M3U URL, Xtream, Stalker), while
  ///   embedding Channels for offline `m3uFile` and `directStream` playlists.
  Future<String> exportBackupJson() async {
    final playlists = await getPlaylists();
    final exportedPlaylists = <Map<String, dynamic>>[];

    for (final p in playlists) {
      if (!p.isRemoteSource) {
        final chs = await getChannels(p.id);
        exportedPlaylists.add(p.copyWith(channels: chs).toJson());
      } else {
        exportedPlaylists.add(p.toMetadataJson());
      }
    }

    final payload = <String, dynamic>{
      'version': 2,
      'exportedAt': DateTime.now().toIso8601String(),
      'playlists': exportedPlaylists,
      'settings': (await _storage.loadGlobalSettings()).toJson(),
      'viewConfigs': (await _storage.loadViewConfigs())
          .map((k, v) => MapEntry(k, v.toJson())),
      'bookmarks': (await _storage.loadBookmarks())
          .map((k, v) => MapEntry(k, v.toJson())),
      'epgSources': (await _storage.loadSavedEpgSources())
          .map((e) => e.toJson())
          .toList(),
    };

    return _useIsolates
        ? await compute(_encodeBackupPayload, payload)
        : _encodeBackupPayload(payload);
  }

  /// Imports either a lightweight v2 backup envelope or a legacy v1 JSON list
  /// on a background isolate.
  Future<int> importBackupJson(String rawJson) async {
    final decoded = _useIsolates
        ? await compute(_decodeBackupPayload, rawJson)
        : _decodeBackupPayload(rawJson);

    List rawPlaylists;
    if (decoded is List) {
      rawPlaylists = decoded;
    } else if (decoded is Map) {
      rawPlaylists = (decoded['playlists'] as List?) ?? const [];

      if (decoded['settings'] is Map) {
        await _storage.saveGlobalSettings(
          IptvGlobalSettings.fromJson(
            Map<String, dynamic>.from(decoded['settings'] as Map),
          ),
        );
      }
      if (decoded['viewConfigs'] is Map) {
        final existing = Map<String, IptvViewConfig>.from(
          await _storage.loadViewConfigs(),
        );
        for (final entry in (decoded['viewConfigs'] as Map).entries) {
          if (entry.value is Map) {
            existing[entry.key.toString()] = IptvViewConfig.fromJson(
              Map<String, dynamic>.from(entry.value as Map),
            );
          }
        }
        await _storage.saveViewConfigs(existing);
      }
      if (decoded['bookmarks'] is Map) {
        final existing = Map<String, IptvBookmarkItem>.from(
          await _storage.loadBookmarks(),
        );
        for (final entry in (decoded['bookmarks'] as Map).entries) {
          if (entry.value is Map) {
            try {
              existing[entry.key.toString()] = IptvBookmarkItem.fromJson(
                Map<String, dynamic>.from(entry.value as Map),
              );
            } catch (_) {}
          }
        }
        await _storage.saveBookmarks(existing);
      }
      if (decoded['epgSources'] is List) {
        final existing = List<IptvEpgSource>.from(
          await _storage.loadSavedEpgSources(),
        );
        final existingUrls = existing.map((e) => e.url).toSet();
        for (final item in decoded['epgSources'] as List) {
          if (item is Map) {
            final src = IptvEpgSource.fromJson(Map<String, dynamic>.from(item));
            if (src.url.isNotEmpty && existingUrls.add(src.url)) {
              existing.add(src);
            }
          }
        }
        await _storage.saveEpgSources(existing);
      }
    } else {
      return 0;
    }

    var imported = 0;
    final current = List<IptvPlaylist>.from(await getPlaylists());

    for (final item in rawPlaylists) {
      if (item is! Map) continue;
      try {
        final playlist = IptvPlaylist.fromJson(Map<String, dynamic>.from(item));
        final meta = playlist.withoutChannels();
        if (playlist.channels.isNotEmpty) {
          await _storage.savePlaylistChannels(meta.id, playlist.channels);
          _putChannelCache(meta.id, playlist.channels);
        }
        await _storage.savePlaylistMetadata(meta, prependIfNew: true);
        current.removeWhere((p) => p.id == meta.id);
        current.insert(0, meta);
        imported++;
      } catch (_) {}
    }

    _metadataCache = current;
    await _storage.savePlaylistOrder([for (final p in current) p.id]);
    return imported;
  }

  // ─── Settings, View Configs, Bookmarks & EPG Sources ─────────────

  IptvGlobalSettings loadGlobalSettingsSync() =>
      _storage.loadGlobalSettingsSync();
  Future<IptvGlobalSettings> loadGlobalSettings() =>
      _storage.loadGlobalSettings();
  Future<void> saveGlobalSettings(IptvGlobalSettings settings) =>
      _storage.saveGlobalSettings(settings);

  Map<String, IptvViewConfig> loadViewConfigsSync() =>
      _storage.loadViewConfigsSync();
  Future<Map<String, IptvViewConfig>> loadViewConfigs() =>
      _storage.loadViewConfigs();
  Future<void> saveViewConfigs(Map<String, IptvViewConfig> configs) =>
      _storage.saveViewConfigs(configs);

  Map<String, IptvBookmarkItem> loadBookmarksSync() =>
      _storage.loadBookmarksSync();
  Future<Map<String, IptvBookmarkItem>> loadBookmarks() =>
      _storage.loadBookmarks();
  Future<void> saveBookmarks(Map<String, IptvBookmarkItem> bookmarks) =>
      _storage.saveBookmarks(bookmarks);

  List<IptvEpgSource> loadSavedEpgSourcesSync() =>
      _storage.loadSavedEpgSourcesSync();
  Future<List<IptvEpgSource>> loadSavedEpgSources() =>
      _storage.loadSavedEpgSources();
  Future<void> saveEpgSources(List<IptvEpgSource> sources) =>
      _storage.saveEpgSources(sources);

  Future<Map<String, List<IptvEpgProgramme>>> fetchEpg(
    String epgUrl, {
    Map<String, String>? headers,
    DateTime? now,
  }) =>
      _source.fetchEpg(epgUrl, headers: headers, now: now);

  Future<String?> probeUrlMimeType(
    String url, {
    Map<String, String>? headers,
  }) =>
      _source.probeUrlMimeType(url, headers: headers);

  Future<StalkerTestResult> testStalkerConnection({
    required String portalUrl,
    required String macAddress,
    Map<String, String>? headers,
  }) =>
      _source.testStalkerConnection(
        portalUrl: portalUrl,
        macAddress: macAddress,
        headers: headers,
      );

  static Future<void> _runBounded<T>(
    List<T> items,
    int maxConcurrency,
    Future<void> Function(T item) task,
  ) async {
    if (items.isEmpty) return;
    final limit = maxConcurrency.clamp(1, items.length);
    var nextIndex = 0;

    Future<void> worker() async {
      while (true) {
        final idx = nextIndex++;
        if (idx >= items.length) break;
        await task(items[idx]);
      }
    }

    await Future.wait([for (var i = 0; i < limit; i++) worker()]);
  }
}
