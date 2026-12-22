import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/event.dart';
import '../models/events_api_config.dart';
import '../services/events_api/events_api_client.dart';
import '../services/events_api/events_snapshot_store.dart';
import '../services/events_api/sp_resolver.dart';
import '../services/events_api/worker_events_repository.dart';
import 'app_providers.dart';

// ─── Config & infrastructure ───────────────────────────────────

/// Remote-configurable Worker API settings (see `AppUiConfig.eventsApi`).
final eventsApiConfigProvider = Provider<EventsApiConfig>((ref) {
  return ref.watch(uiConfigProvider.select((c) => c.eventsApi));
});

final eventsApiClientProvider = Provider<EventsApiClient>((ref) {
  return EventsApiClient(config: ref.watch(eventsApiConfigProvider));
});

final eventsSnapshotStoreProvider = Provider<EventsSnapshotStore>((ref) {
  return const HiveEventsSnapshotStore();
});

final workerEventsRepositoryProvider = Provider<WorkerEventsRepository>((ref) {
  return WorkerEventsRepository(
    client: ref.watch(eventsApiClientProvider),
    store: ref.watch(eventsSnapshotStoreProvider),
  );
});

final spResolverProvider = Provider<SpResolver>((ref) => SpResolver());

// ─── Events feed ───────────────────────────────────────────────

/// Single source of truth for the event list.
///
/// * `eventsApi.enabled == false` → legacy direct-PlayZ catalog path.
/// * otherwise → Worker API with stale-while-revalidate (Hive snapshot),
///   lifecycle-aware polling, exponential backoff, and automatic fallback to
///   the legacy path if the Worker is unreachable and no snapshot exists.
class EventsNotifier extends AsyncNotifier<List<SportEvent>> {
  static const Duration _maxSnapshotAge = Duration(hours: 12);
  static const Duration _maxBackoff = Duration(minutes: 5);

  final math.Random _jitterRng = math.Random();
  Timer? _timer;
  bool _inFlight = false;
  bool _builtOnce = false;
  int _failures = 0;
  DateTime? _lastSuccess;
  bool _foreground = true;
  _LifecycleObserver? _observer;

  /// Time of the last successful Worker fetch (null until one succeeds).
  DateTime? get lastSuccessAt => _lastSuccess;

  /// `true` after consecutive Worker failures (UI may show "offline/stale").
  bool get isStale => _failures > 0;

  @override
  Future<List<SportEvent>> build() async {
    ref.onDispose(_teardown);
    final cfg = ref.watch(eventsApiConfigProvider);

    if (!cfg.enabled) {
      ref.watch(catalogRevisionsProvider.select((r) => r.events));
      return ref.watch(catalogRepositoryProvider).loadEvents();
    }

    final repo = ref.watch(workerEventsRepositoryProvider);
    _attachLifecycle(cfg, repo);

    // Cold start: only reuse the snapshot (and its persisted ETag) when it
    // belongs to the active feed URL. If Supabase/Admin changed the feed URL,
    // immediately fetch fresh from the new endpoint with no stale ETag.
    final rawSnapshot = repo.readSnapshot();
    final matchesFeed =
        rawSnapshot != null && rawSnapshot.matchesFeedUrl(repo.activeFeedKey);
    final staleSnapshot = matchesFeed ? rawSnapshot : null;
    final snapshot = _builtOnce ? null : staleSnapshot;
    _builtOnce = true;

    if (snapshot != null && snapshot.age < _maxSnapshotAge) {
      // Seed the persisted HTTP ETag so the first background check gets 304
      // when event.json has not changed since the last app session.
      repo.primeEtagFromSnapshot(snapshot);
      debugPrint(
        'EventsNotifier: serving ${snapshot.events.length} cached events (${repo.activeFeedKey}); revalidating with ETag...',
      );
      _timer = Timer(const Duration(milliseconds: 50), () async {
        await _refresh(repo);
        _schedule(cfg, repo);
      });
      return snapshot.events;
    }

    _inFlight = true;
    try {
      final fresh = await repo.fetchFresh();
      debugPrint(
        'EventsNotifier: loaded ${fresh.length} events from (${repo.activeFeedKey})',
      );
      _markSuccess();
      _schedule(cfg, repo);
      return fresh;
    } catch (e) {
      debugPrint('EventsNotifier: events feed failed ($e)');
      _failures++;
      _schedule(cfg, repo);
      if (staleSnapshot != null) {
        debugPrint(
          'EventsNotifier: serving ${staleSnapshot.events.length} stale snapshot events',
        );
        return staleSnapshot.events;
      }
      if (cfg.allowLegacyFallback) {
        debugPrint('EventsNotifier: falling back to legacy events source');
        try {
          return await ref.read(catalogRepositoryProvider).loadEvents();
        } catch (_) {
          rethrow;
        }
      }
      rethrow;
    } finally {
      _inFlight = false;
    }
  }

  /// Explicit refresh (pull-to-refresh / manual refresh button).
  Future<void> refresh({bool force = true}) async {
    final cfg = ref.read(eventsApiConfigProvider);
    if (!cfg.enabled) {
      await ref
          .read(catalogRepositoryProvider)
          .refreshEventsDirectly(force: force);
      return;
    }
    await _refresh(ref.read(workerEventsRepositoryProvider));
    _schedule(cfg, ref.read(workerEventsRepositoryProvider));
  }

  /// Refreshes from the Worker only if [minInterval] has elapsed since the last
  /// successful fetch. Safe to call on screen mount / tab switches.
  Future<void> refreshIfStale({
    Duration minInterval = const Duration(seconds: 15),
  }) async {
    final cfg = ref.read(eventsApiConfigProvider);
    if (!cfg.enabled) {
      await ref
          .read(catalogRepositoryProvider)
          .refreshEventsIfStale(cooldown: minInterval);
      return;
    }
    if (_inFlight) return;
    final last = _lastSuccess;
    if (last != null &&
        DateTime.now().toUtc().difference(last) < minInterval) {
      return;
    }
    await _refresh(ref.read(workerEventsRepositoryProvider));
    _schedule(cfg, ref.read(workerEventsRepositoryProvider));
  }

  // ── polling ──────────────────────────────────────────────────

  bool get _active => _foreground && !ref.read(isPlayerActiveProvider);

  void _schedule(EventsApiConfig cfg, WorkerEventsRepository repo) {
    _timer?.cancel();
    if (!ref.mounted) return;

    final hasLive = (state.value ?? const <SportEvent>[]).any((e) => e.isLive);
    final base = hasLive ? cfg.livePollInterval : cfg.listPollInterval;
    final factor = math.pow(2, math.min(_failures, 4)).toInt();
    var delayMs = base.inMilliseconds * factor;
    if (delayMs > _maxBackoff.inMilliseconds) {
      delayMs = _maxBackoff.inMilliseconds;
    }
    // ±10% jitter avoids synchronized polling bursts across clients.
    final jitterFactor = 0.9 + (_jitterRng.nextDouble() * 0.2);
    final delay = Duration(milliseconds: (delayMs * jitterFactor).round());

    _timer = Timer(delay, () async {
      if (!ref.mounted) return;
      if (_active) await _refresh(repo);
      _schedule(cfg, repo);
    });
  }

  Future<void> _refresh(WorkerEventsRepository repo) async {
    if (_inFlight || !ref.mounted) return;
    _inFlight = true;
    try {
      // Only send If-None-Match when we already hold events in memory.
      final hasCurrent = state.value != null && state.value!.isNotEmpty;
      final fresh = hasCurrent
          ? await repo.fetchConditional()
          : await repo.fetchFresh();
      if (!ref.mounted) return;
      _markSuccess();
      if (fresh == null) {
        debugPrint('EventsNotifier: 304 Not Modified (unchanged)');
        return;
      }
      final current = state.value;
      if (current == null || !_sameEvents(current, fresh)) {
        state = AsyncData(fresh);
      }
      debugPrint(
        'EventsNotifier: refreshed ${fresh.length} events from Worker API',
      );
    } catch (e) {
      _failures++;
      debugPrint('EventsNotifier: refresh failed ($e), failures=$_failures');
    } finally {
      _inFlight = false;
    }
  }

  void _markSuccess() {
    _failures = 0;
    _lastSuccess = DateTime.now().toUtc();
  }

  // ── lifecycle ────────────────────────────────────────────────

  void _attachLifecycle(EventsApiConfig cfg, WorkerEventsRepository repo) {
    _detachLifecycle();
    try {
      _observer = _LifecycleObserver((s) {
        _foreground = s == AppLifecycleState.resumed;
        if (_foreground) _resumeNow(cfg, repo);
      });
      WidgetsBinding.instance.addObserver(_observer!);
    } catch (_) {
      _observer = null; // binding not initialised (pure unit tests)
    }

    ref.listen<bool>(isPlayerActiveProvider, (previous, next) {
      if (previous == true && !next) _resumeNow(cfg, repo);
    });
  }

  /// Back in the foreground / player closed: refresh if the data is stale.
  void _resumeNow(EventsApiConfig cfg, WorkerEventsRepository repo) {
    if (!ref.mounted || !_active) return;
    if (_inFlight) return;
    final last = _lastSuccess;
    final stale = last == null ||
        DateTime.now().toUtc().difference(last) >= cfg.livePollInterval;
    if (stale) {
      _timer?.cancel();
      _timer = Timer(Duration.zero, () async {
        await _refresh(repo);
        _schedule(cfg, repo);
      });
    }
  }

  void _detachLifecycle() {
    final observer = _observer;
    if (observer != null) {
      try {
        WidgetsBinding.instance.removeObserver(observer);
      } catch (_) {}
      _observer = null;
    }
  }

  void _teardown() {
    _timer?.cancel();
    _timer = null;
    _detachLifecycle();
  }

  static bool _sameEvents(List<SportEvent> a, List<SportEvent> b) {
    if (a.length != b.length) return false;
    return jsonEncode(a.map((e) => e.toJson()).toList()) ==
        jsonEncode(b.map((e) => e.toJson()).toList());
  }
}

class _LifecycleObserver with WidgetsBindingObserver {
  _LifecycleObserver(this._onChange);
  final void Function(AppLifecycleState state) _onChange;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _onChange(state);
}
