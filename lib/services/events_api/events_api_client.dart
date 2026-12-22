import 'dart:convert';

import 'package:dio/dio.dart';

import '../../models/events_api_config.dart';
import 'dto/event_dto.dart';
import 'dto/stream_dto.dart';
import 'events_api_exception.dart';

/// Result of an events list call.
class EventsPage {
  const EventsPage({
    required this.events,
    required this.fetchedAt,
    this.notModified = false,
    this.etag,
    this.feedUrl,
    this.updatedAt,
  });

  final List<EventDto> events;
  final DateTime fetchedAt;

  /// `true` when the server answered `304 Not Modified` for our `If-None-Match`
  /// ETag; callers should keep their existing event list without rewriting cache.
  final bool notModified;

  /// `ETag` response header for persistence across cold app restarts.
  final String? etag;

  /// The source URL fetched (static feed URL or Worker endpoint key).
  final String? feedUrl;

  /// Top-level `updatedAt` timestamp reported by `event.json`, if present.
  final DateTime? updatedAt;
}

/// Thin Dio client for the GoGoPlay Events feed (`event.json` static endpoint)
/// and Worker fallback API (`/api/v1/events/{id}/streams?resolve=1`).
///
/// Knows only the HTTP contract (headers, JSON envelope, ETag/304, errors);
/// mapping to app models is done by the DTOs and repository.
class EventsApiClient {
  EventsApiClient({required EventsApiConfig config, Dio? dio})
      : _config = config,
        _dio = dio ?? Dio() {
    _dio.options
      ..baseUrl = config.baseUrl
      ..connectTimeout = const Duration(seconds: 10)
      ..receiveTimeout = const Duration(seconds: 20)
      ..sendTimeout = const Duration(seconds: 10)
      ..responseType = ResponseType.json
      ..headers.addAll({
        'Accept': 'application/json',
        if (config.apiKey != null) 'X-API-Key': config.apiKey,
      });
  }

  final EventsApiConfig _config;
  final Dio _dio;
  final Map<String, String> _etags = {};

  /// Seeds a persisted `ETag` (from Hive) so the very first conditional check
  /// after a cold app restart can receive HTTP `304 Not Modified`.
  void primeEtag(String? cacheKey, String? etag) {
    final key = cacheKey?.trim() ?? '';
    final value = etag?.trim() ?? '';
    if (key.isEmpty || value.isEmpty) return;
    _etags[key] = value;
  }

  /// Active cache key identifying the configured events source URL.
  String get activeFeedKey => _config.usesStaticFeed
      ? _config.eventsFeedUrl
      : '/api/v1/events/active?tz=${_config.timezone}';

  /// Fetches every visible live + upcoming event from either:
  /// * `config.eventsFeedUrl` (static GitHub `event.json` with embedded streams)
  /// * Worker `GET /api/v1/events/active` when `config.eventsFeedUrl` is empty.
  ///
  /// When [useConditionalEtag] is `true` and a prior `ETag` is held, sends
  /// `If-None-Match` and returns `EventsPage(..., notModified: true)` on HTTP 304.
  Future<EventsPage> fetchActiveEvents({
    bool useConditionalEtag = false,
    CancelToken? cancelToken,
  }) async {
    if (_config.usesStaticFeed) {
      return _fetchStaticFeed(
        useConditionalEtag: useConditionalEtag,
        cancelToken: cancelToken,
      );
    }
    return _fetchWorkerActiveEvents(
      useConditionalEtag: useConditionalEtag,
      cancelToken: cancelToken,
    );
  }

  Future<EventsPage> _fetchStaticFeed({
    required bool useConditionalEtag,
    CancelToken? cancelToken,
  }) async {
    final feedUrl = _config.eventsFeedUrl;
    final priorEtag = useConditionalEtag ? _etags[feedUrl] : null;

    final Response<dynamic> res;
    try {
      res = await _dio.get<dynamic>(
        feedUrl,
        options: Options(
          // raw.githubusercontent.com serves JSON as `text/plain; charset=utf-8`,
          // so always read plain text and decode manually.
          responseType: ResponseType.plain,
          headers: {
            'Accept': 'application/json, text/plain, */*',
            // Never leak the Worker's X-API-Key to a public GitHub/CDN host.
            if (_config.apiKey != null) 'X-API-Key': null,
            if (priorEtag != null && priorEtag.isNotEmpty)
              'If-None-Match': priorEtag,
          },
          validateStatus: (status) =>
              status != null && ((status >= 200 && status < 300) || status == 304),
        ),
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      throw _mapDioError(e);
    }

    if (res.statusCode == 304) {
      return EventsPage(
        events: const [],
        fetchedAt: DateTime.now().toUtc(),
        notModified: true,
        etag: priorEtag,
        feedUrl: feedUrl,
      );
    }

    final etag = res.headers.value('etag')?.trim();
    if (etag != null && etag.isNotEmpty) {
      _etags[feedUrl] = etag;
    }

    final body = _decodeJsonMap(res);
    final rawList = body['events'] is List
        ? body['events'] as List
        : (body['success'] == true && body['data'] is List
            ? body['data'] as List
            : null);
    if (rawList == null) {
      throw EventsApiException(
        'Events feed returned no events list',
        statusCode: res.statusCode,
      );
    }

    final updatedAt = body['updatedAt'] is String
        ? DateTime.tryParse(body['updatedAt'] as String)?.toUtc()
        : null;

    final events = <EventDto>[];
    for (final row in rawList) {
      if (row is! Map) continue;
      final dto = EventDto.tryParse(Map<String, dynamic>.from(row));
      if (dto != null) events.add(dto);
    }
    return EventsPage(
      events: events,
      fetchedAt: DateTime.now().toUtc(),
      etag: etag ?? priorEtag,
      feedUrl: feedUrl,
      updatedAt: updatedAt,
    );
  }

  Future<EventsPage> _fetchWorkerActiveEvents({
    required bool useConditionalEtag,
    CancelToken? cancelToken,
  }) async {
    const path = '/api/v1/events/active';
    final query = {'limit': 500, 'tz': _config.timezone};
    final cacheKey = '$path?tz=${_config.timezone}';
    final priorEtag = useConditionalEtag ? _etags[cacheKey] : null;

    final Response<dynamic> res;
    try {
      res = await _dio.get<dynamic>(
        path,
        queryParameters: query,
        options: Options(
          headers: {
            if (priorEtag != null && priorEtag.isNotEmpty)
              'If-None-Match': priorEtag,
          },
          validateStatus: (status) =>
              status != null && ((status >= 200 && status < 300) || status == 304),
        ),
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      throw _mapDioError(e);
    }

    if (res.statusCode == 304) {
      return EventsPage(
        events: const [],
        fetchedAt: DateTime.now().toUtc(),
        notModified: true,
        etag: priorEtag,
        feedUrl: cacheKey,
      );
    }

    final etag = res.headers.value('etag')?.trim();
    if (etag != null && etag.isNotEmpty) {
      _etags[cacheKey] = etag;
    }

    final data = _extractDataList(res);
    final events = <EventDto>[];
    for (final row in data) {
      if (row is! Map) continue;
      final dto = EventDto.tryParse(Map<String, dynamic>.from(row));
      if (dto != null) events.add(dto);
    }
    return EventsPage(
      events: events,
      fetchedAt: DateTime.now().toUtc(),
      etag: etag ?? priorEtag,
      feedUrl: cacheKey,
    );
  }

  /// `GET /api/v1/events/{id}/streams`. With [serverResolve] the Worker also
  /// resolves `sp` streams (`resolve=1`); prefer on-device resolution because
  /// playback URLs can be bound to the caller's IP.
  Future<List<StreamDto>> fetchStreams(
    String eventId, {
    bool serverResolve = false,
    CancelToken? cancelToken,
  }) async {
    final data = await _get(
      '/api/v1/events/${Uri.encodeComponent(eventId)}/streams',
      query: {if (serverResolve) 'resolve': 1},
      cancelToken: cancelToken,
    );
    final streams = <StreamDto>[];
    for (var i = 0; i < data.length; i++) {
      final row = data[i];
      if (row is! Map) continue;
      streams.add(StreamDto.fromJson(
        Map<String, dynamic>.from(row),
        fallbackIndex: i,
      ));
    }
    return streams;
  }

  Future<List<dynamic>> _get(
    String path, {
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
  }) async {
    final Response<dynamic> res;
    try {
      res = await _dio.get<dynamic>(
        path,
        queryParameters: query,
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      throw _mapDioError(e);
    }

    return _extractDataList(res);
  }

  Map<String, dynamic> _decodeJsonMap(Response<dynamic> res) {
    final raw = res.data;
    if (raw is Map) {
      return Map<String, dynamic>.from(raw);
    }
    if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (e) {
        throw EventsApiException(
          'Invalid JSON from events feed',
          statusCode: res.statusCode,
          cause: e,
        );
      }
    }
    throw EventsApiException(
      'Unexpected response from events feed',
      statusCode: res.statusCode,
    );
  }

  List<dynamic> _extractDataList(Response<dynamic> res) {
    final body = res.data;
    if (body is! Map || body['success'] != true) {
      throw EventsApiException(
        'Unexpected response from events API',
        statusCode: res.statusCode,
      );
    }
    final data = body['data'];
    if (data is! List) {
      throw EventsApiException(
        'Events API returned no list',
        statusCode: res.statusCode,
      );
    }
    return data;
  }

  EventsApiException _mapDioError(DioException e) {
    final status = e.response?.statusCode;
    final body = e.response?.data;
    if (body is Map && body['error'] is Map) {
      final err = Map<String, dynamic>.from(body['error'] as Map);
      return EventsApiException(
        (err['message'] as String?) ?? 'Events API error',
        code: err['code'] as String?,
        statusCode: status,
        cause: e,
      );
    }
    final message = switch (e.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.sendTimeout =>
        'Events API timed out',
      DioExceptionType.connectionError => 'No connection to events API',
      DioExceptionType.cancel => 'Request cancelled',
      _ => 'Events API request failed',
    };
    return EventsApiException(message, statusCode: status, cause: e);
  }
}
