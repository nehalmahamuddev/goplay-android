import 'package:dio/dio.dart';

import '../../models/events_api_config.dart';
import 'dto/event_dto.dart';
import 'dto/stream_dto.dart';
import 'events_api_exception.dart';

/// Result of an events list call.
class EventsPage {
  const EventsPage({required this.events, required this.fetchedAt});
  final List<EventDto> events;
  final DateTime fetchedAt;
}

/// Thin Dio client for the GoGoPlay Events Worker. Knows only the HTTP
/// contract (envelope, headers, errors); mapping to app models is done by the
/// DTOs and repository.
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

  /// `GET /api/v1/events/active` – every visible live + upcoming event.
  Future<EventsPage> fetchActiveEvents({CancelToken? cancelToken}) async {
    final data = await _get(
      '/api/v1/events/active',
      query: {'limit': 500, 'tz': _config.timezone},
      cancelToken: cancelToken,
    );
    final events = <EventDto>[];
    for (final row in data) {
      if (row is! Map) continue;
      final dto = EventDto.tryParse(Map<String, dynamic>.from(row));
      if (dto != null) events.add(dto);
    }
    return EventsPage(events: events, fetchedAt: DateTime.now().toUtc());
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
