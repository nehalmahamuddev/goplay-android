import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../models/announcement.dart';
import '../../models/app_ui_config.dart';
import '../../models/category.dart';
import '../../models/channel.dart';
import '../../models/event.dart';
import '../../models/hero_banner_item.dart';
import '../stream_decryptor.dart';
import '../supabase_service.dart';

/// Seam isolating remote catalog & realtime transport (Supabase DB,
/// Supabase Realtime, and direct live-event APIs) from [CatalogRepository].
abstract interface class RemoteCatalogAdapter {
  Future<Map<String, dynamic>?> getSyncVersions();
  Future<List<Channel>> getChannels({bool onlyLive = true});
  Future<List<Channel>> getTrendingChannels({
    int limit = 20,
    bool onlyLive = true,
  });
  Future<List<Channel>> getChannelsByCategory(
    String categoryId, {
    bool onlyLive = true,
  });
  Future<List<Category>> getCategories();
  Future<List<Announcement>> getAnnouncements();
  Future<List<HeroBannerItem>> getHeroBanners();
  Future<AppUiConfig?> getUiConfig();
  Future<({List<SportEvent> events, bool succeeded})> fetchLiveEventsWithResult({
    String? baseUrl,
    List<String>? fallbackBaseUrls,
    bool forceRefresh = false,
  });
  Future<List<SportEvent>> fetchLiveEvents({
    String? baseUrl,
    List<String>? fallbackBaseUrls,
    bool forceRefresh = false,
  });
  Future<Map<String, String>> fetchEventCategories({String? baseUrl});
  Future<List<Channel>> fetchPlayzCategoryChannels({
    required String endpoint,
    required String categoryId,
  });

  /// Emits whenever remote `app_settings` metadata (such as `channels_version`
  /// or `ui_config_version`) changes, using cached version polling instead of
  /// persistent Realtime WebSocket subscriptions.
  Stream<void> watchAppSettingsChanges();
}

/// Production [RemoteCatalogAdapter] backed by [SupabaseService] (routed through
/// Cloudflare Edge Reverse Proxy when configured) and [StreamDecryptor].
class SupabaseRemoteCatalogAdapter implements RemoteCatalogAdapter {
  final SupabaseService _supabase;
  final Duration _settingsPollInterval;

  const SupabaseRemoteCatalogAdapter({
    required SupabaseService supabase,
    SupabaseClient? realtimeClient,
    bool allowAmbientSupabaseInstance = true,
    Duration settingsPollInterval = const Duration(minutes: 30),
  })  : _supabase = supabase,
        _settingsPollInterval = settingsPollInterval;

  @override
  Future<Map<String, dynamic>?> getSyncVersions() =>
      _supabase.getSyncVersions();

  @override
  Future<List<Channel>> getChannels({bool onlyLive = true}) =>
      _supabase.getChannels(onlyLive: onlyLive);

  @override
  Future<List<Channel>> getTrendingChannels({
    int limit = 20,
    bool onlyLive = true,
  }) =>
      _supabase.getTrendingChannels(limit: limit, onlyLive: onlyLive);

  @override
  Future<List<Channel>> getChannelsByCategory(
    String categoryId, {
    bool onlyLive = true,
  }) =>
      _supabase.getChannelsByCategory(categoryId, onlyLive: onlyLive);

  @override
  Future<List<Category>> getCategories() => _supabase.getCategories();

  @override
  Future<List<Announcement>> getAnnouncements() =>
      _supabase.getAnnouncements();

  @override
  Future<List<HeroBannerItem>> getHeroBanners() => _supabase.getHeroBanners();

  @override
  Future<AppUiConfig?> getUiConfig() => _supabase.getUiConfig();

  @override
  Future<({List<SportEvent> events, bool succeeded})> fetchLiveEventsWithResult({
    String? baseUrl,
    List<String>? fallbackBaseUrls,
    bool forceRefresh = false,
  }) async {
    final res = await StreamDecryptor.fetchLiveEventsWithResult(
      customBaseUrl: baseUrl,
      fallbackBaseUrls: fallbackBaseUrls,
      forceRefresh: forceRefresh,
    );
    return (events: res.events, succeeded: res.succeeded);
  }

  @override
  Future<List<SportEvent>> fetchLiveEvents({
    String? baseUrl,
    List<String>? fallbackBaseUrls,
    bool forceRefresh = false,
  }) =>
      StreamDecryptor.fetchLiveEvents(
        customBaseUrl: baseUrl,
        fallbackBaseUrls: fallbackBaseUrls,
        forceRefresh: forceRefresh,
      );

  @override
  Future<Map<String, String>> fetchEventCategories({String? baseUrl}) =>
      StreamDecryptor.fetchEventCategories(customBaseUrl: baseUrl);

  @override
  Future<List<Channel>> fetchPlayzCategoryChannels({
    required String endpoint,
    required String categoryId,
  }) =>
      StreamDecryptor.fetchCategoryChannels(
        endpoint: endpoint,
        categoryId: categoryId,
      );

  @override
  Stream<void> watchAppSettingsChanges() {
    late final StreamController<void> controller;
    Timer? pollTimer;
    int? lastChannelsVersion;
    int? lastUiConfigVersion;
    bool initialized = false;
    bool inFlight = false;

    Future<void> checkVersions() async {
      if (inFlight || controller.isClosed) return;
      inFlight = true;
      try {
        final versions = await _supabase.getSyncVersions();
        if (versions == null || controller.isClosed) return;

        final nextChannels = versions['channels_version'] as int?;
        final nextUiConfig = versions['ui_config_version'] as int?;

        if (!initialized) {
          lastChannelsVersion = nextChannels;
          lastUiConfigVersion = nextUiConfig;
          initialized = true;
          return;
        }

        final changed = (nextChannels != null && nextChannels != lastChannelsVersion) ||
            (nextUiConfig != null && nextUiConfig != lastUiConfigVersion);
        if (changed) {
          lastChannelsVersion = nextChannels ?? lastChannelsVersion;
          lastUiConfigVersion = nextUiConfig ?? lastUiConfigVersion;
          controller.add(null);
        }
      } catch (e) {
        debugPrint('RemoteCatalogAdapter: cached version poll error: $e');
      } finally {
        inFlight = false;
      }
    }

    controller = StreamController<void>.broadcast(
      onListen: () {
        pollTimer?.cancel();
        pollTimer = Timer.periodic(_settingsPollInterval, (_) {
          unawaited(checkVersions());
        });
      },
      onCancel: () {
        pollTimer?.cancel();
        pollTimer = null;
      },
    );

    return controller.stream;
  }
}
