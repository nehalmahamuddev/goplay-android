import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../../core/constants.dart';
import '../../models/event.dart';

/// Last-good event list captured from the Events feed / Worker API.
class EventsSnapshot {
  const EventsSnapshot({
    required this.events,
    required this.fetchedAt,
    this.etag,
    this.feedUrl,
    this.updatedAt,
  });

  final List<SportEvent> events;
  final DateTime fetchedAt;

  /// HTTP `ETag` header returned with this snapshot (for conditional 304 checks).
  final String? etag;

  /// Source URL that produced this snapshot (guards against stale ETags when
  /// the remote URL changes via Supabase / Admin Dashboard).
  final String? feedUrl;

  /// Top-level `updatedAt` timestamp reported by `event.json`, if present.
  final DateTime? updatedAt;

  Duration get age => DateTime.now().toUtc().difference(fetchedAt);

  /// Returns `true` when this snapshot belongs to [activeFeedUrl].
  /// Snapshots written by older builds without `feedUrl` are treated as valid
  /// only for the default URL.
  bool matchesFeedUrl(String activeFeedUrl) {
    final stored = feedUrl?.trim() ?? '';
    final active = activeFeedUrl.trim();
    if (stored.isEmpty) return true;
    return stored == active;
  }
}

/// Persistence seam for stale-while-revalidate. Kept separate from the legacy
/// `saveLocalEvents` cache so the two sources never overwrite each other.
abstract class EventsSnapshotStore {
  EventsSnapshot? read();
  Future<void> write(
    List<SportEvent> events,
    DateTime fetchedAt, {
    String? etag,
    String? feedUrl,
    DateTime? updatedAt,
  });
}

class InMemoryEventsSnapshotStore implements EventsSnapshotStore {
  EventsSnapshot? _snapshot;

  @override
  EventsSnapshot? read() => _snapshot;

  @override
  Future<void> write(
    List<SportEvent> events,
    DateTime fetchedAt, {
    String? etag,
    String? feedUrl,
    DateTime? updatedAt,
  }) async {
    _snapshot = EventsSnapshot(
      events: events,
      fetchedAt: fetchedAt,
      etag: etag,
      feedUrl: feedUrl,
      updatedAt: updatedAt,
    );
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
      final rawEtag = (json['etag'] as String?)?.trim();
      final rawFeedUrl = (json['feed_url'] as String?)?.trim();
      final rawUpdatedAt = (json['updated_at'] as String?)?.trim();
      return EventsSnapshot(
        events: events,
        fetchedAt: fetchedAt.toUtc(),
        etag: (rawEtag == null || rawEtag.isEmpty) ? null : rawEtag,
        feedUrl: (rawFeedUrl == null || rawFeedUrl.isEmpty) ? null : rawFeedUrl,
        updatedAt: (rawUpdatedAt == null || rawUpdatedAt.isEmpty)
            ? null
            : DateTime.tryParse(rawUpdatedAt)?.toUtc(),
      );
    } catch (e) {
      debugPrint('HiveEventsSnapshotStore.read failed: $e');
      return null;
    }
  }

  @override
  Future<void> write(
    List<SportEvent> events,
    DateTime fetchedAt, {
    String? etag,
    String? feedUrl,
    DateTime? updatedAt,
  }) async {
    final box = _box;
    if (box == null) return;
    try {
      await box.put(
        _key,
        jsonEncode({
          'fetched_at': fetchedAt.toUtc().toIso8601String(),
          if (etag != null && etag.isNotEmpty) 'etag': etag,
          if (feedUrl != null && feedUrl.isNotEmpty) 'feed_url': feedUrl,
          if (updatedAt != null) 'updated_at': updatedAt.toUtc().toIso8601String(),
          'events': events.map((e) => e.toJson()).toList(),
        }),
      );
    } catch (e) {
      debugPrint('HiveEventsSnapshotStore.write failed: $e');
    }
  }
}
