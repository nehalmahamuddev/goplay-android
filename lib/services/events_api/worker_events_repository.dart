import '../../models/event.dart';
import 'events_api_client.dart';
import 'events_snapshot_store.dart';

/// Source of live/upcoming events backed by the static `event.json` feed
/// (with optional Worker API fallback).
///
/// Owns the network → domain mapping and persists the last good result (plus
/// its HTTP `ETag` and source URL) so the UI can paint instantly on cold start,
/// survive offline launches, and get cheap `304 Not Modified` checks.
class WorkerEventsRepository {
  WorkerEventsRepository({
    required EventsApiClient client,
    required EventsSnapshotStore store,
  })  : _client = client,
        _store = store;

  final EventsApiClient _client;
  final EventsSnapshotStore _store;

  /// Cache key identifying the active feed URL (static feed or Worker endpoint).
  String get activeFeedKey => _client.activeFeedKey;

  /// Last persisted snapshot, if any.
  EventsSnapshot? readSnapshot() => _store.read();

  /// Seeds the client's in-memory `ETag` from a Hive-persisted snapshot when
  /// the snapshot came from the exact same feed URL.
  void primeEtagFromSnapshot(EventsSnapshot? snapshot) {
    if (snapshot == null) return;
    if (!snapshot.matchesFeedUrl(activeFeedKey)) return;
    _client.primeEtag(activeFeedKey, snapshot.etag);
  }

  /// Fetches fresh events conditionally (`If-None-Match`). Returns `null` on
  /// HTTP `304 Not Modified` so callers skip state updates and disk writes.
  /// Throws `EventsApiException` on failure.
  Future<List<SportEvent>?> fetchConditional() async {
    final page = await _client.fetchActiveEvents(useConditionalEtag: true);
    if (page.notModified) return null;
    final events = page.events
        .map((dto) => dto.toSportEvent())
        .toList(growable: false);
    await _store.write(
      events,
      page.fetchedAt,
      etag: page.etag,
      feedUrl: page.feedUrl ?? activeFeedKey,
      updatedAt: page.updatedAt,
    );
    return events;
  }

  /// Fetches a full event list unconditionally and persists it with its ETag.
  Future<List<SportEvent>> fetchFresh() async {
    final page = await _client.fetchActiveEvents(useConditionalEtag: false);
    final events = page.events
        .map((dto) => dto.toSportEvent())
        .toList(growable: false);
    await _store.write(
      events,
      page.fetchedAt,
      etag: page.etag,
      feedUrl: page.feedUrl ?? activeFeedKey,
      updatedAt: page.updatedAt,
    );
    return events;
  }
}
