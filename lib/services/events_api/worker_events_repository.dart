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
  /// Throws `EventsApiException` on failure.
  Future<List<SportEvent>> fetchFresh() async {
    final page = await _client.fetchActiveEvents();
    final events = page.events
        .map((dto) => dto.toSportEvent())
        .toList(growable: false);
    await _store.write(events, page.fetchedAt);
    return events;
  }
}
