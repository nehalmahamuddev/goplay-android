import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

HttpClient? _kkx4Client;
bool _isAuthorizingKkx4 = false;
Timer? _kkx4AuthTimer;

bool get isKkx4AuthTimerActive => _kkx4AuthTimer?.isActive == true;

Future<void> _authorizeKkx4IP() async {
  if (_isAuthorizingKkx4) return;
  final client = _kkx4Client;
  if (client == null) return;
  _isAuthorizingKkx4 = true;

  try {
    final request = await client
        .getUrl(Uri.parse('https://kkx4.livekhelatv.com/'))
        .timeout(const Duration(seconds: 3));

    request.headers.set(
      'User-Agent',
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
    );
    request.headers.set('Referer', 'https://kkx4.livekhelatv.com/');

    final response = await request.close().timeout(const Duration(seconds: 3));
    await response.drain<void>().timeout(const Duration(seconds: 3));
    debugPrint('CDN IP auth completed (${response.statusCode})');
  } catch (e) {
    debugPrint('CDN IP auth failed: $e');
  } finally {
    _isAuthorizingKkx4 = false;
  }
}

/// Starts periodic IP authorization for `otte.cache.aiv-cdn.net` using one
/// pooled [HttpClient] that is closed cleanly when [stopKkx4AuthTimer] runs.
void startKkx4AuthTimer({
  Duration interval = const Duration(seconds: 5),
  Future<void> Function()? authorizer,
}) {
  if (_kkx4AuthTimer != null) return;

  final runAuth = authorizer ??
      () {
        _kkx4Client ??= HttpClient()
          ..connectionTimeout = const Duration(seconds: 3);
        return _authorizeKkx4IP();
      };

  unawaited(runAuth());
  _kkx4AuthTimer = Timer.periodic(interval, (_) {
    unawaited(runAuth());
  });
}

void stopKkx4AuthTimer() {
  _kkx4AuthTimer?.cancel();
  _kkx4AuthTimer = null;
  _kkx4Client?.close(force: true);
  _kkx4Client = null;
  _isAuthorizingKkx4 = false;
}
