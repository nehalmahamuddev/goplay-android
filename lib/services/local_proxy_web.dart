bool get isKkx4AuthTimerActive => false;

void startKkx4AuthTimer({
  Duration interval = const Duration(seconds: 5),
  Future<void> Function()? authorizer,
}) {
  // No-op on web
}

void stopKkx4AuthTimer() {
  // No-op on web
}
