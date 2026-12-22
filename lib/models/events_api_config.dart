import 'package:flutter/foundation.dart';

/// Remote-configurable settings for the GoGoPlay Events feed & Worker fallback.
/// Delivered through [AppUiConfig] (`events_api` key) so the feed URL,
/// Worker fallback URL, kill-switch and optional API key can change from
/// Supabase / Admin Dashboard without an app release.
@immutable
class EventsApiConfig {
  static const String legacyWorkersDevBaseUrl =
      'https://goplay-events-api.nehaldiu.workers.dev';
  static const String defaultBaseUrl = 'https://events.nehal.bond';
  static const String defaultEventsFeedUrl =
      'https://raw.githubusercontent.com/nehalDIU/goplay-events-api/refs/heads/main/event.json';
  static const String defaultTimezone = 'Asia/Dhaka';

  /// Master switch. When `false` the app uses the legacy direct-PlayZ path.
  final bool enabled;

  /// Whether a feed/Worker outage may fall back to the legacy direct-PlayZ
  /// events source. Turned off by default so events strictly use the new feed.
  final bool allowLegacyFallback;

  /// Primary static JSON feed URL (e.g. GitHub raw `event.json`).
  /// Persisted locally inside Hive (`AppUiConfig`) and updated automatically
  /// whenever remote Supabase config changes it.
  /// When empty, [EventsApiClient] falls back to Worker `/api/v1/events/active`.
  final String eventsFeedUrl;

  /// Worker base URL without trailing slash (used for `sp` `resolve=1` fallback
  /// and Worker-only mode when [eventsFeedUrl] is empty).
  final String baseUrl;

  /// Optional `X-API-Key` (only sent to the Worker, never to public feed URLs).
  final String? apiKey;

  /// IANA timezone forwarded as `tz=` for Worker-only mode.
  final String timezone;

  /// Foreground polling cadence for the full event list (matches 5-min feed).
  final Duration listPollInterval;

  /// Foreground polling cadence while live events are on screen.
  final Duration livePollInterval;

  /// `true` when reading from a static JSON feed URL (e.g. GitHub `event.json`).
  bool get usesStaticFeed => eventsFeedUrl.isNotEmpty;

  const EventsApiConfig({
    this.enabled = true,
    this.allowLegacyFallback = false,
    this.eventsFeedUrl = defaultEventsFeedUrl,
    this.baseUrl = defaultBaseUrl,
    this.apiKey,
    this.timezone = defaultTimezone,
    this.listPollInterval = const Duration(seconds: 300),
    this.livePollInterval = const Duration(seconds: 300),
  });

  const EventsApiConfig.defaults() : this();

  factory EventsApiConfig.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const EventsApiConfig.defaults();
    final rawBase = (json['base_url'] as String?)?.trim() ?? '';
    final normalizedBase = _normalizeBase(rawBase);
    final effectiveBase = (normalizedBase.isEmpty ||
            normalizedBase == legacyWorkersDevBaseUrl)
        ? defaultBaseUrl
        : normalizedBase;
    final rawFeed = ((json['events_feed_url'] ?? json['feed_url']) as String?)
            ?.trim() ??
        '';
    final effectiveFeed =
        rawFeed.isEmpty ? defaultEventsFeedUrl : rawFeed;
    final rawKey = (json['api_key'] as String?)?.trim();
    final rawTz = (json['timezone'] as String?)?.trim() ?? '';
    return EventsApiConfig(
      enabled: json['enabled'] as bool? ?? true,
      allowLegacyFallback: json['allow_legacy_fallback'] as bool? ?? false,
      eventsFeedUrl: effectiveFeed,
      baseUrl: effectiveBase,
      apiKey: (rawKey == null || rawKey.isEmpty) ? null : rawKey,
      timezone: rawTz.isEmpty ? defaultTimezone : rawTz,
      listPollInterval: _seconds(json['list_poll_seconds'], 300, min: 15),
      livePollInterval: _seconds(json['live_poll_seconds'], 300, min: 15),
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'allow_legacy_fallback': allowLegacyFallback,
        'events_feed_url': eventsFeedUrl,
        'base_url': baseUrl,
        if (apiKey != null) 'api_key': apiKey,
        'timezone': timezone,
        'list_poll_seconds': listPollInterval.inSeconds,
        'live_poll_seconds': livePollInterval.inSeconds,
      };

  static String _normalizeBase(String url) =>
      url.endsWith('/') ? url.substring(0, url.length - 1) : url;

  /// Clamps to [min] so a bad remote value can never hammer the endpoint.
  static Duration _seconds(dynamic raw, int fallback, {required int min}) {
    final value = raw is num ? raw.toInt() : int.tryParse('$raw') ?? fallback;
    return Duration(seconds: value < min ? min : value);
  }

  @override
  bool operator ==(Object other) =>
      other is EventsApiConfig &&
      other.enabled == enabled &&
      other.allowLegacyFallback == allowLegacyFallback &&
      other.eventsFeedUrl == eventsFeedUrl &&
      other.baseUrl == baseUrl &&
      other.apiKey == apiKey &&
      other.timezone == timezone &&
      other.listPollInterval == listPollInterval &&
      other.livePollInterval == livePollInterval;

  @override
  int get hashCode => Object.hash(
        enabled,
        allowLegacyFallback,
        eventsFeedUrl,
        baseUrl,
        apiKey,
        timezone,
        listPollInterval,
        livePollInterval,
      );
}
