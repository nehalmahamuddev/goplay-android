import 'dart:convert';

import 'package:dio/dio.dart';

import 'dto/stream_dto.dart';
import 'events_api_exception.dart';

/// Resolves Worker `sp` streams on the device.
///
/// `sp` playback URLs may be bound to the caller's IP (`?ip=…&token=…`), so the
/// resolver endpoint must be called from the phone's own connection.
class SpResolver {
  SpResolver({Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 8),
              receiveTimeout: const Duration(seconds: 12),
              responseType: ResponseType.plain,
              headers: const {'User-Agent': 'okhttp/4.12.0'},
            ));

  final Dio _dio;

  /// Returns [stream] with `url` + `headers` filled in from its resolver.
  /// Throws [EventsApiException] when the resolver fails.
  Future<StreamDto> resolve(StreamDto stream, {CancelToken? cancelToken}) async {
    final resolverUrl = stream.resolverUrl;
    if (resolverUrl == null || resolverUrl.trim().isEmpty) {
      throw const EventsApiException('Stream has no resolverUrl');
    }
    final String body;
    try {
      // Upstream resolver URLs can contain raw spaces (?q=WWE Monday Night RAW).
      final res = await _dio.get<String>(
        resolverUrl.trim().replaceAll(' ', '%20'),
        cancelToken: cancelToken,
      );
      if ((res.statusCode ?? 0) < 200 || (res.statusCode ?? 0) >= 300) {
        throw EventsApiException(
          'Resolver HTTP ${res.statusCode}',
          statusCode: res.statusCode,
        );
      }
      body = res.data ?? '';
    } on DioException catch (e) {
      throw EventsApiException(
        'Resolver request failed',
        statusCode: e.response?.statusCode,
        cause: e,
      );
    }

    final parsed = parseResolverBody(body, key: stream.resolverKey);
    return stream.copyWith(url: parsed.url, headers: {
      ...stream.headers,
      ...parsed.headers,
    });
  }

  /// Parses a resolver JSON body such as
  /// `{"success":true,"playback_url":"https%3A%2F%2F…m3u8%3F…|referer=…&user-agent=…"}`.
  static ({String url, Map<String, String> headers}) parseResolverBody(
    String body, {
    String? key,
  }) {
    final dynamic json;
    try {
      json = jsonDecode(body);
    } catch (_) {
      throw const EventsApiException('Resolver returned invalid JSON');
    }
    if (json is! Map) {
      throw const EventsApiException('Resolver returned invalid JSON');
    }
    if (json['success'] == false) {
      throw const EventsApiException('Resolver reported failure');
    }
    final field = (key == null || key.isEmpty) ? 'playback_url' : key;
    var value = '${json[field] ?? ''}'.trim();
    if (value.isEmpty) {
      throw EventsApiException("Resolver missing '$field'");
    }
    // NB: the integration doc checks `startsWith("http%3A")`, which misses the
    // `https%3A…` form the resolver actually returns.
    if (RegExp(r'^https?%3a', caseSensitive: false).hasMatch(value)) {
      try {
        value = Uri.decodeComponent(value);
      } on FormatException {
        // keep raw value; the URL check below will surface any real problem
      }
    }
    final sep = value.indexOf('|');
    final url = (sep >= 0 ? value.substring(0, sep) : value).trim();
    if (url.isEmpty) {
      throw EventsApiException("Resolver '$field' empty");
    }
    final headers =
        sep >= 0 ? parseHeaderSuffix(value.substring(sep + 1)) : <String, String>{};
    return (url: url, headers: headers);
  }

  // Header names that may legitimately start a new `&key=value` pair. Used so
  // `&` inside a Referer URL's own query string doesn't split the value.
  static final RegExp _headerBoundary = RegExp(
    r'&(?=(?:referer|referrer|user-agent|origin|cookie|host|authorization|x-[a-z0-9-]+)=)',
    caseSensitive: false,
  );

  /// Parses `referer=…&user-agent=…` style suffixes into canonical headers.
  static Map<String, String> parseHeaderSuffix(String suffix) {
    final headers = <String, String>{};
    for (final part in suffix.split(_headerBoundary)) {
      final i = part.indexOf('=');
      if (i <= 0) continue;
      final rawKey = part.substring(0, i).trim();
      final value = part.substring(i + 1).trim();
      if (value.isEmpty) continue;
      headers[_canonicalHeader(rawKey)] = value;
    }
    return headers;
  }

  static String _canonicalHeader(String raw) {
    switch (raw.toLowerCase()) {
      case 'referer':
      case 'referrer':
        return 'Referer';
      case 'user-agent':
        return 'User-Agent';
      case 'origin':
        return 'Origin';
      case 'cookie':
        return 'Cookie';
      case 'host':
        return 'Host';
      case 'authorization':
        return 'Authorization';
      default:
        return raw;
    }
  }
}
