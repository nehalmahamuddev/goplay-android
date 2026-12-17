/// Typed failure raised by the Events Worker API layer.
class EventsApiException implements Exception {
  const EventsApiException(
    this.message, {
    this.code,
    this.statusCode,
    this.cause,
  });

  final String message;

  /// Worker error code, e.g. `EVENT_NOT_FOUND`, `UNAUTHORIZED`.
  final String? code;
  final int? statusCode;
  final Object? cause;

  bool get isNotFound => code == 'EVENT_NOT_FOUND' || statusCode == 404;
  bool get isUnauthorized => code == 'UNAUTHORIZED' || statusCode == 401;
  bool get isServerError => (statusCode ?? 0) >= 500;

  @override
  String toString() =>
      'EventsApiException(${code ?? statusCode ?? 'error'}): $message';
}
