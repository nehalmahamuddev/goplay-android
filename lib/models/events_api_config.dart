import 'package:flutter/foundation.dart';

/// Remote-configurable settings for the GoGoPlay Events Worker API
/// (`goplay-events-api`). Delivered through [AppUiConfig] (`events_api` key) so
/// the base URL, kill-switch and optional API key can change without a release.
@immutable
class EventsApiConfig {
  static const String legacyWorkersDevBaseUrl =
      'https://goplay-events-api.nehaldiu.workers.dev';
  static const String defaultBaseUrl = 'https://events.nehal.bond';
  static const String defaultTimezone = 'Asia/Dhaka';

  /// Master switch. When `false` the app uses the legacy direct-PlayZ path.
  final bool enabled;

  /// Whether a Worker API outage may fall back to the legacy direct-PlayZ
  /// events source. Turned off by default so events strictly use the Worker.
  final bool allowLegacyFallback;

  /// Worker base URL without trailing slash.
  final String baseUrl;

  /// Optional `X-API-Key` (only needed once the Worker enables `API_KEY`).
  final String? apiKey;

  /// IANA timezone forwarded as `tz=`.
  final String timezone;

  /// Foreground polling cadence for the full event list.
  final Duration listPollInterval;

  /// Foreground polling cadence while live events are on screen.
  final Duration livePollInterval;

  const EventsApiConfig({
    this.enabled = true,
    this.allowLegacyFallback = false,
    this.baseUrl = defaultBaseUrl,
    this.apiKey,
    this.timezone = defaultTimezone,
    this.listPollInterval = const Duration(seconds: 120),
    this.livePollInterval = const Duration(seconds: 60),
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
    final rawKey = (json['api_key'] as String?)?.trim();
    final rawTz = (json['timezone'] as String?)?.trim() ?? '';
    return EventsApiConfig(
      enabled: json['enabled'] as bool? ?? true,
      allowLegacyFallback: json['allow_legacy_fallback'] as bool? ?? false,
      baseUrl: effectiveBase,
      apiKey: (rawKey == null || rawKey.isEmpty) ? null : rawKey,
      timezone: rawTz.isEmpty ? defaultTimezone : rawTz,
      listPollInterval: _seconds(json['list_poll_seconds'], 120, min: 15),
      livePollInterval: _seconds(json['live_poll_seconds'], 60, min: 15),
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'allow_legacy_fallback': allowLegacyFallback,
        'base_url': baseUrl,
        if (apiKey != null) 'api_key': apiKey,
        'timezone': timezone,
        'list_poll_seconds': listPollInterval.inSeconds,
        'live_poll_seconds': livePollInterval.inSeconds,
      };

  static String _normalizeBase(String url) =>
      url.endsWith('/') ? url.substring(0, url.length - 1) : url;

  /// Clamps to [min] so a bad remote value can never hammer the Worker.
  static Duration _seconds(dynamic raw, int fallback, {required int min}) {
    final value = raw is num ? raw.toInt() : int.tryParse('$raw') ?? fallback;
    return Duration(seconds: value < min ? min : value);
  }

  @override
  bool operator ==(Object other) =>
      other is EventsApiConfig &&
      other.enabled == enabled &&
      other.allowLegacyFallback == allowLegacyFallback &&
      other.baseUrl == baseUrl &&
      other.apiKey == apiKey &&
      other.timezone == timezone &&
      other.listPollInterval == listPollInterval &&
      other.livePollInterval == livePollInterval;

  @override
  int get hashCode => Object.hash(
        enabled,
        allowLegacyFallback,
        baseUrl,
        apiKey,
        timezone,
        listPollInterval,
        livePollInterval,
      );
}
