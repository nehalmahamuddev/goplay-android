import '../../models/event.dart';
import 'events_api_client.dart';
import 'events_snapshot_store.dart';

/// Source of live/upcoming events backed by the Worker API.
///
/// Owns the network → domain mapping and persists the last good result so the
/// UI can paint instantly on cold start and while offline.
class WorkerEventsRepository {
  WorkerEventsRepository({
    required EventsApiClient client,
    required EventsSnapshotStore store,
  })  : _client = client,
        _store = store;

  final EventsApiClient _client;
  final EventsSnapshotStore _store;

  /// Last persisted snapshot, if any.
  EventsSnapshot? readSnapshot() => _store.read();

  /// Fetches fresh events from the Worker and persists them.
  /// When [allowNotModified] is `true`, sends `If-None-Match` and returns `null`
  /// on HTTP 304 so callers skip state updates and disk writes.
  /// Throws `EventsApiException` on failure.
  Future<List<SportEvent>?> fetchConditional() async {
    final page = await _client.fetchActiveEvents(useConditionalEtag: true);
    if (page.notModified) return null;
    final events = page.events
        .map((dto) => dto.toSportEvent())
        .toList(growable: false);
    await _store.write(events, page.fetchedAt);
    return events;
  }

  /// Fetches a full event list unconditionally and persists it.
  Future<List<SportEvent>> fetchFresh() async {
    final page = await _client.fetchActiveEvents(useConditionalEtag: false);
    final events = page.events
        .map((dto) => dto.toSportEvent())
        .toList(growable: false);
    await _store.write(events, page.fetchedAt);
    return events;
  }
}
