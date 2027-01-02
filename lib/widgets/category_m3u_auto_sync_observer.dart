import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/app_providers.dart';

/// Listens for live playlist & category updates via [CatalogRepository] without
/// reaching into Supabase Realtime directly from UI widgets.
class CategoryM3uAutoSyncObserver extends ConsumerStatefulWidget {
  final Widget child;
  final Duration pollInterval;
  final Duration eventsPollInterval;
  final Duration resumeVersionCooldown;

  const CategoryM3uAutoSyncObserver({
    super.key,
    required this.child,
    this.pollInterval = const Duration(minutes: 15),
    this.eventsPollInterval = const Duration(seconds: 30),
    this.resumeVersionCooldown = const Duration(minutes: 2),
  });

  @override
  ConsumerState<CategoryM3uAutoSyncObserver> createState() =>
      _CategoryM3uAutoSyncObserverState();
}

class _CategoryM3uAutoSyncObserverState
    extends ConsumerState<CategoryM3uAutoSyncObserver>
    with WidgetsBindingObserver {
  Timer? _timer;
  Timer? _eventsTimer;
  StreamSubscription<void>? _remoteSub;
  bool _inFlight = false;
  bool _eventsInFlight = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer.periodic(widget.pollInterval, (_) => _pollM3u());
    _startEventsTimer();
    _subscribeRemoteChanges();
  }

  void _startEventsTimer() {
    _eventsTimer?.cancel();
    _eventsTimer = Timer.periodic(
      widget.eventsPollInterval,
      (_) => _pollEvents(),
    );
  }

  void _stopEventsTimer() {
    _eventsTimer?.cancel();
    _eventsTimer = null;
  }

  void _subscribeRemoteChanges() {
    final repo = ref.read(catalogRepositoryProvider);
    _remoteSub = repo.watchRemoteCatalogChanges().listen(
      (_) => _checkCategoryVersions(forceM3uIfUnchanged: true),
      onError: (Object e) {
        debugPrint('CategoryM3uAutoSyncObserver: realtime stream error: $e');
      },
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startEventsTimer();
      unawaited(_onAppResumed());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _stopEventsTimer();
    }
  }

  Future<void> _onAppResumed() async {
    await Future.wait([
      _pollEvents(),
      _syncOnResume(),
    ]);
  }

  Future<void> _syncOnResume() async {
    if (!mounted) return;
    try {
      final repo = ref.read(catalogRepositoryProvider);
      final changed = await repo.checkForCategoryChangesIfDue(
        cooldown: widget.resumeVersionCooldown,
        m3uMinInterval: const Duration(seconds: 15),
      );
      if (!changed && mounted) {
        await _pollM3u();
      }
    } catch (e) {
      debugPrint('CategoryM3uAutoSyncObserver: resume sync failed: $e');
    }
  }

  Future<void> _pollEvents() async {
    if (_eventsInFlight || !mounted) return;
    _eventsInFlight = true;
    try {
      await ref.read(eventsProvider.notifier).refreshIfStale();
    } catch (e) {
      debugPrint('CategoryM3uAutoSyncObserver: events poll failed: $e');
    } finally {
      _eventsInFlight = false;
    }
  }

  Future<void> _pollM3u() async {
    if (_inFlight || !mounted) return;
    _inFlight = true;
    try {
      await ref.read(catalogRepositoryProvider).refreshM3uDirectly(
            minInterval: const Duration(seconds: 15),
          );
    } catch (e) {
      debugPrint('CategoryM3uAutoSyncObserver: poll failed: $e');
    } finally {
      _inFlight = false;
    }
  }

  Future<void> _checkCategoryVersions({
    Duration cooldown = Duration.zero,
    bool forceM3uIfUnchanged = false,
  }) async {
    if (!mounted) return;
    try {
      final repo = ref.read(catalogRepositoryProvider);
      final changed = await repo.checkForCategoryChangesIfDue(cooldown: cooldown);
      if (forceM3uIfUnchanged && !changed) await _pollM3u();
    } catch (e) {
      debugPrint('CategoryM3uAutoSyncObserver: version check failed: $e');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _eventsTimer?.cancel();
    unawaited(_remoteSub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
