import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../../core/constants.dart';
import '../../models/event.dart';

/// Last-good event list captured from the Worker API.
class EventsSnapshot {
  const EventsSnapshot({required this.events, required this.fetchedAt});
  final List<SportEvent> events;
  final DateTime fetchedAt;

  Duration get age => DateTime.now().toUtc().difference(fetchedAt);
}

/// Persistence seam for stale-while-revalidate. Kept separate from the legacy
/// `saveLocalEvents` cache so the two sources never overwrite each other.
abstract class EventsSnapshotStore {
  EventsSnapshot? read();
  Future<void> write(List<SportEvent> events, DateTime fetchedAt);
}

class InMemoryEventsSnapshotStore implements EventsSnapshotStore {
  EventsSnapshot? _snapshot;

  @override
  EventsSnapshot? read() => _snapshot;

  @override
  Future<void> write(List<SportEvent> events, DateTime fetchedAt) async {
    _snapshot = EventsSnapshot(events: events, fetchedAt: fetchedAt);
  }
}

/// Hive-backed snapshot stored as a single JSON string (immune to the
/// `_Map<dynamic,dynamic>` cast issues of raw Hive maps).
class HiveEventsSnapshotStore implements EventsSnapshotStore {
  const HiveEventsSnapshotStore();

  static const String _key = 'worker_api_events_snapshot_v1';

  Box? get _box {
    try {
      return Hive.isBoxOpen(AppConstants.eventsBox)
          ? Hive.box(AppConstants.eventsBox)
          : null;
    } catch (_) {
      return null;
    }
  }

  @override
  EventsSnapshot? read() {
    try {
      final raw = _box?.get(_key);
      if (raw is! String) return null;
      final json = jsonDecode(raw) as Map<String, dynamic>;
      final fetchedAt = DateTime.tryParse('${json['fetched_at']}');
      final list = json['events'];
      if (fetchedAt == null || list is! List) return null;
      final events = list
          .whereType<Map>()
          .map((m) => SportEvent.fromJson(Map<String, dynamic>.from(m)))
          .toList(growable: false);
      if (events.isEmpty) return null;
      return EventsSnapshot(events: events, fetchedAt: fetchedAt.toUtc());
    } catch (e) {
      debugPrint('HiveEventsSnapshotStore.read failed: $e');
      return null;
    }
  }

  @override
  Future<void> write(List<SportEvent> events, DateTime fetchedAt) async {
    final box = _box;
    if (box == null) return;
    try {
      await box.put(
        _key,
        jsonEncode({
          'fetched_at': fetchedAt.toUtc().toIso8601String(),
          'events': events.map((e) => e.toJson()).toList(),
        }),
      );
    } catch (e) {
      debugPrint('HiveEventsSnapshotStore.write failed: $e');
    }
  }
}
