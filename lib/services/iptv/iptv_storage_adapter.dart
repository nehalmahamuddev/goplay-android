import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show compute, debugPrint;
import 'package:hive_flutter/hive_flutter.dart';

import '../../core/constants.dart';
import '../../models/channel.dart';
import '../../models/iptv_playlist.dart';

const int _kIsolateDecodeCharThreshold = 12 * 1024;
const int _kIsolateEncodeChannelThreshold = 120;

List<Channel> _decodeChannelsJson(String rawJson) {
  final decoded = jsonDecode(rawJson);
  if (decoded is! List) {
    throw const FormatException('Expected JSON array for cached channels');
  }
  final out = <Channel>[];
  for (final item in decoded) {
    if (item is Map) {
      try {
        out.add(Channel.fromJson(Map<String, dynamic>.from(item)));
      } catch (_) {}
    }
  }
  return out;
}

String _encodeChannelsJson(List<Channel> channels) {
  return jsonEncode([for (final ch in channels) ch.toJson()]);
}

/// Persistence seam separating lightweight IPTV Playlist metadata, persisted
/// custom order, lazy per-playlist Channel storage, and IPTV-scoped settings,
/// view configs, IPTV Bookmarks, and EPG Sources across Hive and in-memory
/// adapters.
abstract interface class IptvStorageAdapter {
  bool get isInitialized;

  Future<void> ensureInitialized();

  /// Loads lightweight [IptvPlaylist] metadata (without embedded [Channel]s)
  /// in exact persisted custom order.
  Future<List<IptvPlaylist>> loadPlaylistMetadatas();

  /// Lazily loads and decodes all [Channel] rows for a single [playlistId].
  Future<List<Channel>> loadPlaylistChannels(String playlistId);

  /// Saves lightweight metadata for [metadata] without touching [Channel] rows.
  /// When [prependIfNew] is true and [metadata.id] is not yet in the order list,
  /// inserts it at index 0.
  Future<void> savePlaylistMetadata(
    IptvPlaylist metadata, {
    bool prependIfNew = false,
  });

  /// Replaces the lazily stored [Channel] list for [playlistId].
  Future<void> savePlaylistChannels(String playlistId, List<Channel> channels);

  /// Persists the exact custom display order of playlist IDs without touching
  /// any [Channel] payloads.
  Future<void> savePlaylistOrder(List<String> orderedIds);

  /// Deletes metadata, order entry, and lazy [Channel] rows for [id].
  Future<void> deletePlaylist(String id);

  /// Clears all persisted playlists, order, and lazy [Channel] rows.
  Future<void> clearAllPlaylists();

  IptvGlobalSettings loadGlobalSettingsSync();
  Future<IptvGlobalSettings> loadGlobalSettings();
  Future<void> saveGlobalSettings(IptvGlobalSettings settings);

  Map<String, IptvViewConfig> loadViewConfigsSync();
  Future<Map<String, IptvViewConfig>> loadViewConfigs();
  Future<void> saveViewConfigs(Map<String, IptvViewConfig> configs);

  Map<String, IptvBookmarkItem> loadBookmarksSync();
  Future<Map<String, IptvBookmarkItem>> loadBookmarks();
  Future<void> saveBookmarks(Map<String, IptvBookmarkItem> bookmarks);

  List<IptvEpgSource> loadSavedEpgSourcesSync();
  Future<List<IptvEpgSource>> loadSavedEpgSources();
  Future<void> saveEpgSources(List<IptvEpgSource> sources);
}

/// Production Hive-backed [IptvStorageAdapter] implementing ADR-0001's split
/// storage design:
/// - Eager box (`iptv_playlists`): lightweight metadata, persisted custom order,
///   IPTV settings, view configs, IPTV Bookmarks, and EPG Sources.
/// - Lazy box (`iptv_playlist_channels`): per-playlist Channel JSON arrays
///   decoded/encoded on a background isolate on demand.
class HiveIptvStorageAdapter implements IptvStorageAdapter {
  HiveIptvStorageAdapter({
    String metadataBoxName = 'iptv_playlists',
    String channelsBoxName = 'iptv_playlist_channels',
    Directory? channelCacheDirectory,
  })  : _metadataBoxName = metadataBoxName,
        _channelsBoxName = channelsBoxName,
        _explicitCacheDir = channelCacheDirectory;

  final String _metadataBoxName;
  final String _channelsBoxName;
  final Directory? _explicitCacheDir;

  static const String _metaPrefix = 'meta:';
  static const String _schemaVersionKey = '__schema_v2__';
  static const String _orderKey = '__playlist_order_v2__';
  static const String _settingsKey = '__settings_v2__';
  static const String _viewConfigsKey = '__view_configs_v2__';
  static const String _bookmarksKey = '__bookmarks_v2__';
  static const String _epgSourcesKey = '__epg_sources_v2__';

  // Legacy v1 keys previously stored in shared `AppConstants.settingsBox`.
  static const String _legacyGlobalSettingsKey = 'iptv_global_settings_v1';
  static const String _legacyBookmarksKey = 'iptv_bookmarks_map_v1';
  static const String _legacyViewConfigsKey = 'iptv_view_configs_map_v1';
  static const String _legacyEpgSourcesKey = 'iptv_epg_sources_v1';

  Box? _metaBox;
  LazyBox? _channelsBox;
  Directory? _resolvedCacheDir;
  Future<void>? _initFuture;
  bool _initialized = false;
  final Set<String> _corruptedPlaylistIds = {};

  @override
  bool get isInitialized => _initialized && (_metaBox?.isOpen ?? false);

  /// Returns `true` once if the last [loadPlaylistChannels] call for
  /// [playlistId] encountered and auto-deleted a corrupt disk cache payload.
  bool consumeCorruptCacheFlag(String playlistId) =>
      _corruptedPlaylistIds.remove(playlistId);

  /// Returns the on-disk modification timestamp of the pre-parsed `.json`
  /// channel cache file for [playlistId], or `null` if not cached on disk.
  Future<DateTime?> getChannelCacheLastModified(String playlistId) async {
    await ensureInitialized();
    final file = _cacheFileFor(playlistId);
    if (file == null) return null;
    try {
      if (await file.exists()) {
        return await file.lastModified();
      }
    } catch (_) {}
    return null;
  }

  File? _cacheFileFor(String playlistId) {
    final dir = _resolvedCacheDir;
    if (dir == null) return null;
    final safeName =
        base64Url.encode(utf8.encode(playlistId)).replaceAll('=', '');
    return File('${dir.path}${Platform.pathSeparator}$safeName.json');
  }

  Future<void> _writeAtomicFile(File target, String content) async {
    final dir = target.parent;
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final tmpFile = File('${target.path}.tmp');
    try {
      await tmpFile.writeAsString(content, flush: true);
      try {
        await tmpFile.rename(target.path);
      } on FileSystemException {
        if (await target.exists()) {
          await target.delete();
        }
        await tmpFile.rename(target.path);
      }
    } catch (_) {
      try {
        if (await tmpFile.exists()) {
          await tmpFile.delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _deleteCacheFileIfExists(String playlistId) async {
    final file = _cacheFileFor(playlistId);
    if (file == null) return;
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
    try {
      final tmp = File('${file.path}.tmp');
      if (await tmp.exists()) {
        await tmp.delete();
      }
    } catch (_) {}
  }

  @override
  Future<void> ensureInitialized() {
    if (isInitialized && (_channelsBox?.isOpen ?? false)) {
      return Future<void>.value();
    }
    return _initFuture ??= _openAndMigrate().whenComplete(() {
      _initFuture = null;
    });
  }

  Future<void> _openAndMigrate() async {
    _metaBox = Hive.isBoxOpen(_metadataBoxName)
        ? Hive.box(_metadataBoxName)
        : await Hive.openBox(_metadataBoxName);
    _channelsBox = Hive.isBoxOpen(_channelsBoxName)
        ? Hive.lazyBox(_channelsBoxName)
        : await Hive.openLazyBox(_channelsBoxName);

    if (_explicitCacheDir != null) {
      _resolvedCacheDir = _explicitCacheDir;
    } else {
      final boxPath = _metaBox?.path;
      if (boxPath != null && boxPath.isNotEmpty) {
        final parent = File(boxPath).parent;
        _resolvedCacheDir = Directory(
          '${parent.path}${Platform.pathSeparator}iptv_channel_cache',
        );
      }
    }

    await _migrateV1IfNeeded(_metaBox!, _channelsBox!);
    _initialized = true;
  }

  Box? _openMetaBoxSyncOrNull() {
    if (_metaBox != null && _metaBox!.isOpen) return _metaBox;
    if (Hive.isBoxOpen(_metadataBoxName)) {
      _metaBox = Hive.box(_metadataBoxName);
      return _metaBox;
    }
    return null;
  }

  Box? _legacySettingsBoxOrNull() {
    try {
      if (!Hive.isBoxOpen(AppConstants.settingsBox)) return null;
      return Hive.box(AppConstants.settingsBox);
    } catch (_) {
      return null;
    }
  }

  Future<void> _migrateV1IfNeeded(Box metaBox, LazyBox channelsBox) async {
    final alreadyMigrated = metaBox.get(_schemaVersionKey) == true;

    // 1. Migrate any legacy monolithic playlist entries in `iptv_playlists`.
    final legacyPlaylistKeys = <dynamic>[];
    for (final key in metaBox.keys) {
      final k = key.toString();
      if (k.startsWith('__') || k.startsWith(_metaPrefix)) continue;
      legacyPlaylistKeys.add(key);
    }

    if (legacyPlaylistKeys.isNotEmpty) {
      final migratedOrder = _readOrderList(metaBox);
      for (final key in legacyPlaylistKeys) {
        try {
          final raw = metaBox.get(key);
          Map<String, dynamic>? decoded;
          if (raw is String && raw.isNotEmpty) {
            final parsed = jsonDecode(raw);
            if (parsed is Map) decoded = Map<String, dynamic>.from(parsed);
          } else if (raw is Map) {
            decoded = Map<String, dynamic>.from(raw);
          }
          if (decoded != null && decoded['id'] is String) {
            final playlist = IptvPlaylist.fromJson(decoded);
            final meta = playlist.withoutChannels();
            await metaBox.put(
              '$_metaPrefix${meta.id}',
              jsonEncode(meta.toMetadataJson()),
            );
            if (playlist.channels.isNotEmpty &&
                !channelsBox.containsKey(meta.id)) {
              await _writeChannelsBox(channelsBox, meta.id, playlist.channels);
            }
            if (!migratedOrder.contains(meta.id)) {
              migratedOrder.add(meta.id);
            }
          }
          await metaBox.delete(key);
        } catch (e) {
          debugPrint('[IptvStorage] v1 playlist migration skipped key $key: $e');
        }
      }
      await metaBox.put(_orderKey, jsonEncode(migratedOrder));
    }

    // 2. Migrate legacy IPTV prefs/bookmarks/viewConfigs/EPG out of curated settingsBox.
    if (!alreadyMigrated) {
      final legacyBox = _legacySettingsBoxOrNull();
      if (legacyBox != null) {
        await _migrateKeyFromLegacySettings(
          legacyBox: legacyBox,
          metaBox: metaBox,
          legacyKey: _legacyGlobalSettingsKey,
          targetKey: _settingsKey,
        );
        await _migrateKeyFromLegacySettings(
          legacyBox: legacyBox,
          metaBox: metaBox,
          legacyKey: _legacyViewConfigsKey,
          targetKey: _viewConfigsKey,
        );
        await _migrateKeyFromLegacySettings(
          legacyBox: legacyBox,
          metaBox: metaBox,
          legacyKey: _legacyBookmarksKey,
          targetKey: _bookmarksKey,
        );
        await _migrateKeyFromLegacySettings(
          legacyBox: legacyBox,
          metaBox: metaBox,
          legacyKey: _legacyEpgSourcesKey,
          targetKey: _epgSourcesKey,
        );
      }
      await metaBox.put(_schemaVersionKey, true);
    }
  }

  Future<void> _migrateKeyFromLegacySettings({
    required Box legacyBox,
    required Box metaBox,
    required String legacyKey,
    required String targetKey,
  }) async {
    try {
      final legacyRaw = legacyBox.get(legacyKey);
      if (legacyRaw != null && !metaBox.containsKey(targetKey)) {
        final normalized = legacyRaw is String
            ? legacyRaw
            : jsonEncode(legacyRaw);
        await metaBox.put(targetKey, normalized);
      }
      if (legacyRaw != null) {
        await legacyBox.delete(legacyKey);
      }
    } catch (e) {
      debugPrint('[IptvStorage] Legacy settings key $legacyKey migration error: $e');
    }
  }

  List<String> _readOrderList(Box metaBox) {
    final raw = metaBox.get(_orderKey);
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          return decoded.map((e) => e.toString()).toList();
        }
      } catch (_) {}
    } else if (raw is List) {
      return raw.map((e) => e.toString()).toList();
    }
    return <String>[];
  }

  Future<void> _writeChannelsBox(
    LazyBox box,
    String playlistId,
    List<Channel> channels,
  ) async {
    final encoded = channels.length >= _kIsolateEncodeChannelThreshold
        ? await compute(_encodeChannelsJson, channels)
        : _encodeChannelsJson(channels);

    // Prefer atomic `.tmp -> rename` per-playlist JSON disk cache to avoid
    // Hive append-only compaction bloat and partial writes on crash.
    final cacheFile = _cacheFileFor(playlistId);
    if (cacheFile != null) {
      try {
        await _writeAtomicFile(cacheFile, encoded);
        _corruptedPlaylistIds.remove(playlistId);
        // Clean any legacy Hive blob for this playlist to save disk space.
        if (box.containsKey(playlistId)) {
          await box.delete(playlistId);
        }
        return;
      } catch (e) {
        debugPrint(
          '[IptvStorage] Atomic cache write failed for $playlistId, falling back to Hive: $e',
        );
      }
    }

    await box.put(playlistId, encoded);
  }

  @override
  Future<List<IptvPlaylist>> loadPlaylistMetadatas() async {
    try {
      await ensureInitialized();
      final metaBox = _metaBox!;
      final byId = <String, IptvPlaylist>{};

      for (final key in metaBox.keys) {
        final k = key.toString();
        if (!k.startsWith(_metaPrefix)) continue;
        final raw = metaBox.get(key);
        try {
          Map<String, dynamic>? decoded;
          if (raw is String && raw.isNotEmpty) {
            final parsed = jsonDecode(raw);
            if (parsed is Map) decoded = Map<String, dynamic>.from(parsed);
          } else if (raw is Map) {
            decoded = Map<String, dynamic>.from(raw);
          }
          if (decoded != null && decoded['id'] is String) {
            final pl = IptvPlaylist.fromJson(decoded).withoutChannels();
            byId[pl.id] = pl;
          }
        } catch (e) {
          debugPrint('[IptvStorage] Skipping malformed metadata $k: $e');
        }
      }

      if (byId.isEmpty) return const <IptvPlaylist>[];

      final savedOrder = _readOrderList(metaBox);
      final ordered = <IptvPlaylist>[];
      final seen = <String>{};

      for (final id in savedOrder) {
        final item = byId[id];
        if (item != null && seen.add(id)) {
          ordered.add(item);
        }
      }

      final remaining = byId.values
          .where((p) => !seen.contains(p.id))
          .toList()
        ..sort((a, b) => b.addedAt.compareTo(a.addedAt));
      ordered.addAll(remaining);

      // Heal order list if entries were missing or stale.
      final canonicalIds = [for (final p in ordered) p.id];
      if (canonicalIds.length != savedOrder.length ||
          !_listEquals(canonicalIds, savedOrder)) {
        await metaBox.put(_orderKey, jsonEncode(canonicalIds));
      }

      return ordered;
    } catch (e) {
      debugPrint('[IptvStorage] loadPlaylistMetadatas error: $e');
      return const <IptvPlaylist>[];
    }
  }

  @override
  Future<List<Channel>> loadPlaylistChannels(String playlistId) async {
    try {
      await ensureInitialized();

      // 1. Primary: atomic per-playlist `.json` disk cache with corrupt-cache
      //    auto-delete and seamless fallback.
      final cacheFile = _cacheFileFor(playlistId);
      if (cacheFile != null && await cacheFile.exists()) {
        try {
          final raw = await cacheFile.readAsString();
          if (raw.length >= 2) {
            final channels = raw.length >= _kIsolateDecodeCharThreshold
                ? await compute(_decodeChannelsJson, raw)
                : _decodeChannelsJson(raw);
            _corruptedPlaylistIds.remove(playlistId);
            return channels;
          }
          // Truncated/empty file -> treat as corrupt and delete.
          throw const FormatException('Truncated playlist disk cache');
        } catch (e) {
          debugPrint(
            '[IptvStorage] Corrupt disk cache for $playlistId, deleting: $e',
          );
          _corruptedPlaylistIds.add(playlistId);
          await _deleteCacheFileIfExists(playlistId);
        }
      }

      // 2. Fallback / migration: legacy Hive LazyBox channel payload.
      final raw = await _channelsBox!.get(playlistId);
      if (raw is String && raw.isNotEmpty) {
        try {
          final channels = raw.length >= _kIsolateDecodeCharThreshold
              ? await compute(_decodeChannelsJson, raw)
              : _decodeChannelsJson(raw);
          _corruptedPlaylistIds.remove(playlistId);
          // Opportunistically migrate legacy blob to atomic `.json` file.
          if (cacheFile != null) {
            try {
              await _writeAtomicFile(cacheFile, raw);
              await _channelsBox!.delete(playlistId);
            } catch (_) {}
          }
          return channels;
        } catch (e) {
          debugPrint(
            '[IptvStorage] Corrupt Hive channel blob for $playlistId, deleting: $e',
          );
          _corruptedPlaylistIds.add(playlistId);
          await _channelsBox!.delete(playlistId);
          return const <Channel>[];
        }
      }
      if (raw is List) {
        return raw
            .whereType<Map>()
            .map((m) => Channel.fromJson(Map<String, dynamic>.from(m)))
            .toList();
      }
      return const <Channel>[];
    } catch (e) {
      debugPrint('[IptvStorage] loadPlaylistChannels($playlistId) error: $e');
      return const <Channel>[];
    }
  }

  @override
  Future<void> savePlaylistMetadata(
    IptvPlaylist metadata, {
    bool prependIfNew = false,
  }) async {
    await ensureInitialized();
    final metaBox = _metaBox!;
    final cleanMeta = metadata.withoutChannels();
    await metaBox.put(
      '$_metaPrefix${cleanMeta.id}',
      jsonEncode(cleanMeta.toMetadataJson()),
    );

    final order = _readOrderList(metaBox);
    if (!order.contains(cleanMeta.id)) {
      if (prependIfNew) {
        order.insert(0, cleanMeta.id);
      } else {
        order.add(cleanMeta.id);
      }
      await metaBox.put(_orderKey, jsonEncode(order));
    }
  }

  @override
  Future<void> savePlaylistChannels(
    String playlistId,
    List<Channel> channels,
  ) async {
    await ensureInitialized();
    await _writeChannelsBox(_channelsBox!, playlistId, channels);
  }

  @override
  Future<void> savePlaylistOrder(List<String> orderedIds) async {
    await ensureInitialized();
    await _metaBox!.put(_orderKey, jsonEncode(orderedIds));
  }

  @override
  Future<void> deletePlaylist(String id) async {
    await ensureInitialized();
    final metaBox = _metaBox!;
    await metaBox.delete('$_metaPrefix$id');
    await metaBox.delete(id); // Clean any stray legacy key if present.
    await _channelsBox!.delete(id);
    await _deleteCacheFileIfExists(id);
    _corruptedPlaylistIds.remove(id);

    final order = _readOrderList(metaBox)..removeWhere((e) => e == id);
    await metaBox.put(_orderKey, jsonEncode(order));
  }

  @override
  Future<void> clearAllPlaylists() async {
    await ensureInitialized();
    final metaBox = _metaBox!;
    final keysToDelete = <dynamic>[
      for (final key in metaBox.keys)
        if (key.toString().startsWith(_metaPrefix) ||
            !key.toString().startsWith('__'))
          key,
    ];
    if (keysToDelete.isNotEmpty) {
      await metaBox.deleteAll(keysToDelete);
    }
    await metaBox.put(_orderKey, jsonEncode(const <String>[]));
    await _channelsBox!.clear();
    _corruptedPlaylistIds.clear();
    final dir = _resolvedCacheDir;
    if (dir != null) {
      try {
        if (await dir.exists()) {
          await for (final entity in dir.list()) {
            if (entity is File &&
                (entity.path.endsWith('.json') ||
                    entity.path.endsWith('.json.tmp'))) {
              await entity.delete();
            }
          }
        }
      } catch (e) {
        debugPrint('[IptvStorage] Error clearing disk cache dir: $e');
      }
    }
  }

  IptvGlobalSettings _parseGlobalSettings(dynamic raw) {
    if (raw is String && raw.isNotEmpty) {
      return IptvGlobalSettings.fromJson(
        Map<String, dynamic>.from(jsonDecode(raw) as Map),
      );
    }
    if (raw is Map) {
      return IptvGlobalSettings.fromJson(Map<String, dynamic>.from(raw));
    }
    return const IptvGlobalSettings();
  }

  @override
  IptvGlobalSettings loadGlobalSettingsSync() {
    try {
      final metaBox = _openMetaBoxSyncOrNull();
      final v2 = metaBox?.get(_settingsKey);
      if (v2 != null) return _parseGlobalSettings(v2);
      final legacy = _legacySettingsBoxOrNull()?.get(_legacyGlobalSettingsKey);
      if (legacy != null) return _parseGlobalSettings(legacy);
    } catch (e) {
      debugPrint('[IptvStorage] loadGlobalSettingsSync error: $e');
    }
    return const IptvGlobalSettings();
  }

  @override
  Future<IptvGlobalSettings> loadGlobalSettings() async {
    await ensureInitialized();
    return loadGlobalSettingsSync();
  }

  @override
  Future<void> saveGlobalSettings(IptvGlobalSettings settings) async {
    await ensureInitialized();
    await _metaBox!.put(_settingsKey, jsonEncode(settings.toJson()));
  }

  Map<String, IptvViewConfig> _parseViewConfigs(dynamic raw) {
    Map? map;
    if (raw is String && raw.isNotEmpty) {
      final decoded = jsonDecode(raw);
      if (decoded is Map) map = decoded;
    } else if (raw is Map) {
      map = raw;
    }
    if (map == null) return const {};
    return map.map(
      (k, v) => MapEntry(
        k.toString(),
        IptvViewConfig.fromJson(Map<String, dynamic>.from(v as Map)),
      ),
    );
  }

  @override
  Map<String, IptvViewConfig> loadViewConfigsSync() {
    try {
      final metaBox = _openMetaBoxSyncOrNull();
      final v2 = metaBox?.get(_viewConfigsKey);
      if (v2 != null) return _parseViewConfigs(v2);
      final legacy = _legacySettingsBoxOrNull()?.get(_legacyViewConfigsKey);
      if (legacy != null) return _parseViewConfigs(legacy);
    } catch (e) {
      debugPrint('[IptvStorage] loadViewConfigsSync error: $e');
    }
    return const {};
  }

  @override
  Future<Map<String, IptvViewConfig>> loadViewConfigs() async {
    await ensureInitialized();
    return loadViewConfigsSync();
  }

  @override
  Future<void> saveViewConfigs(Map<String, IptvViewConfig> configs) async {
    await ensureInitialized();
    final encoded = configs.map((k, v) => MapEntry(k, v.toJson()));
    await _metaBox!.put(_viewConfigsKey, jsonEncode(encoded));
  }

  Map<String, IptvBookmarkItem> _parseBookmarks(dynamic raw) {
    Map? map;
    if (raw is String && raw.isNotEmpty) {
      final decoded = jsonDecode(raw);
      if (decoded is Map) map = decoded;
    } else if (raw is Map) {
      map = raw;
    }
    if (map == null) return const {};
    final out = <String, IptvBookmarkItem>{};
    for (final entry in map.entries) {
      if (entry.value is Map) {
        try {
          out[entry.key.toString()] = IptvBookmarkItem.fromJson(
            Map<String, dynamic>.from(entry.value as Map),
          );
        } catch (_) {}
      }
    }
    return out;
  }

  @override
  Map<String, IptvBookmarkItem> loadBookmarksSync() {
    try {
      final metaBox = _openMetaBoxSyncOrNull();
      final v2 = metaBox?.get(_bookmarksKey);
      if (v2 != null) return _parseBookmarks(v2);
      final legacy = _legacySettingsBoxOrNull()?.get(_legacyBookmarksKey);
      if (legacy != null) return _parseBookmarks(legacy);
    } catch (e) {
      debugPrint('[IptvStorage] loadBookmarksSync error: $e');
    }
    return const {};
  }

  @override
  Future<Map<String, IptvBookmarkItem>> loadBookmarks() async {
    await ensureInitialized();
    return loadBookmarksSync();
  }

  @override
  Future<void> saveBookmarks(Map<String, IptvBookmarkItem> bookmarks) async {
    await ensureInitialized();
    final encoded = bookmarks.map((k, v) => MapEntry(k, v.toJson()));
    await _metaBox!.put(_bookmarksKey, jsonEncode(encoded));
  }

  List<IptvEpgSource> _parseEpgSources(dynamic raw) {
    List? list;
    if (raw is String && raw.isNotEmpty) {
      final decoded = jsonDecode(raw);
      if (decoded is List) list = decoded;
    } else if (raw is List) {
      list = raw;
    }
    if (list == null) return const [];
    return list
        .whereType<Map>()
        .map((m) => IptvEpgSource.fromJson(Map<String, dynamic>.from(m)))
        .where((s) => s.url.trim().isNotEmpty)
        .toList();
  }

  @override
  List<IptvEpgSource> loadSavedEpgSourcesSync() {
    try {
      final metaBox = _openMetaBoxSyncOrNull();
      final v2 = metaBox?.get(_epgSourcesKey);
      if (v2 != null) return _parseEpgSources(v2);
      final legacy = _legacySettingsBoxOrNull()?.get(_legacyEpgSourcesKey);
      if (legacy != null) return _parseEpgSources(legacy);
    } catch (e) {
      debugPrint('[IptvStorage] loadSavedEpgSourcesSync error: $e');
    }
    return const [];
  }

  @override
  Future<List<IptvEpgSource>> loadSavedEpgSources() async {
    await ensureInitialized();
    return loadSavedEpgSourcesSync();
  }

  @override
  Future<void> saveEpgSources(List<IptvEpgSource> sources) async {
    await ensureInitialized();
    final encoded = sources.map((s) => s.toJson()).toList();
    await _metaBox!.put(_epgSourcesKey, jsonEncode(encoded));
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// Pure in-memory [IptvStorageAdapter] mirroring the split metadata / lazy
/// Channel storage contract for deterministic interface tests without Hive.
class InMemoryIptvStorageAdapter implements IptvStorageAdapter {
  InMemoryIptvStorageAdapter([List<IptvPlaylist>? initialPlaylists]) {
    if (initialPlaylists != null) {
      for (final p in initialPlaylists) {
        _order.add(p.id);
        _metadatas[p.id] = p.withoutChannels();
        if (p.channels.isNotEmpty) {
          _channels[p.id] = List<Channel>.unmodifiable(p.channels);
        }
      }
    }
  }

  final List<String> _order = [];
  final Map<String, IptvPlaylist> _metadatas = {};
  final Map<String, List<Channel>> _channels = {};
  IptvGlobalSettings _settings = const IptvGlobalSettings();
  Map<String, IptvViewConfig> _viewConfigs = {};
  Map<String, IptvBookmarkItem> _bookmarks = {};
  List<IptvEpgSource> _epgSources = [];

  int channelLoadCount = 0;

  @override
  bool get isInitialized => true;

  @override
  Future<void> ensureInitialized() async {}

  @override
  Future<List<IptvPlaylist>> loadPlaylistMetadatas() async {
    return [
      for (final id in _order)
        if (_metadatas.containsKey(id)) _metadatas[id]!,
    ];
  }

  @override
  Future<List<Channel>> loadPlaylistChannels(String playlistId) async {
    channelLoadCount++;
    return List<Channel>.unmodifiable(_channels[playlistId] ?? const []);
  }

  @override
  Future<void> savePlaylistMetadata(
    IptvPlaylist metadata, {
    bool prependIfNew = false,
  }) async {
    final clean = metadata.withoutChannels();
    _metadatas[clean.id] = clean;
    if (!_order.contains(clean.id)) {
      if (prependIfNew) {
        _order.insert(0, clean.id);
      } else {
        _order.add(clean.id);
      }
    }
  }

  @override
  Future<void> savePlaylistChannels(
    String playlistId,
    List<Channel> channels,
  ) async {
    _channels[playlistId] = List<Channel>.unmodifiable(channels);
  }

  @override
  Future<void> savePlaylistOrder(List<String> orderedIds) async {
    _order
      ..clear()
      ..addAll(orderedIds.where(_metadatas.containsKey));
  }

  @override
  Future<void> deletePlaylist(String id) async {
    _metadatas.remove(id);
    _channels.remove(id);
    _order.remove(id);
  }

  @override
  Future<void> clearAllPlaylists() async {
    _metadatas.clear();
    _channels.clear();
    _order.clear();
  }

  @override
  IptvGlobalSettings loadGlobalSettingsSync() => _settings;

  @override
  Future<IptvGlobalSettings> loadGlobalSettings() async => _settings;

  @override
  Future<void> saveGlobalSettings(IptvGlobalSettings settings) async {
    _settings = settings;
  }

  @override
  Map<String, IptvViewConfig> loadViewConfigsSync() =>
      Map<String, IptvViewConfig>.unmodifiable(_viewConfigs);

  @override
  Future<Map<String, IptvViewConfig>> loadViewConfigs() async =>
      loadViewConfigsSync();

  @override
  Future<void> saveViewConfigs(Map<String, IptvViewConfig> configs) async {
    _viewConfigs = Map<String, IptvViewConfig>.from(configs);
  }

  @override
  Map<String, IptvBookmarkItem> loadBookmarksSync() =>
      Map<String, IptvBookmarkItem>.unmodifiable(_bookmarks);

  @override
  Future<Map<String, IptvBookmarkItem>> loadBookmarks() async =>
      loadBookmarksSync();

  @override
  Future<void> saveBookmarks(Map<String, IptvBookmarkItem> bookmarks) async {
    _bookmarks = Map<String, IptvBookmarkItem>.from(bookmarks);
  }

  @override
  List<IptvEpgSource> loadSavedEpgSourcesSync() =>
      List<IptvEpgSource>.unmodifiable(_epgSources);

  @override
  Future<List<IptvEpgSource>> loadSavedEpgSources() async =>
      loadSavedEpgSourcesSync();

  @override
  Future<void> saveEpgSources(List<IptvEpgSource> sources) async {
    _epgSources = List<IptvEpgSource>.from(sources);
  }
}
