import 'local_proxy_stub.dart'
    if (dart.library.html) 'local_proxy_web.dart';

/// Platform-conditional CDN IP authorization keep-alive facade.
class LocalProxy {
  static bool get isKkx4AuthActive => isKkx4AuthTimerActive;
  static void startKkx4Auth() => startKkx4AuthTimer();
  static void stopKkx4Auth() => stopKkx4AuthTimer();
}
