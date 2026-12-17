import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/providers/app_providers.dart';
import 'package:goplay/providers/events_api_providers.dart';

/// Fixed-list stand-in for [EventsNotifier] (no network / Hive).
class _FixedEventsNotifier extends EventsNotifier {
  _FixedEventsNotifier(this._events);
  final List<SportEvent> _events;

  @override
  Future<List<SportEvent>> build() async => _events;
}

SportEvent _makeEvent({
  required String id,
  required DateTime startTime,
  DateTime? endTime,
  String status = 'upcoming',
  bool isFeatured = false,
  int sortOrder = 0,
}) {
  return SportEvent(
    id: id,
    sport: 'Football',
    league: 'Premier League',
    homeTeam: const Team(name: 'Home'),
    awayTeam: const Team(name: 'Away'),
    startTime: startTime,
    endTime: endTime,
    status: status,
    channels: const ['ch1'],
    isFeatured: isFeatured,
    sortOrder: sortOrder,
  );
}

void main() {
  test('todayEventsProvider sorts Hot events first: Live+Hot -> Upcoming+Hot -> Live -> Upcoming', () async {
    final nowUtc = DateTime.now().toUtc();
    final liveStart = nowUtc.subtract(const Duration(minutes: 30));
    final upcomingEarly = nowUtc.add(const Duration(minutes: 5));
    final upcomingLate = nowUtc.add(const Duration(minutes: 10));

    final sampleEvents = [
      _makeEvent(id: 'upcoming-normal', startTime: upcomingEarly, status: 'upcoming', isFeatured: false, sortOrder: 0),
      _makeEvent(id: 'live-normal', startTime: liveStart, status: 'live', isFeatured: false, sortOrder: 0),
      _makeEvent(id: 'upcoming-hot-late', startTime: upcomingLate, status: 'upcoming', isFeatured: true, sortOrder: 1),
      _makeEvent(id: 'upcoming-hot-early', startTime: upcomingEarly, status: 'upcoming', isFeatured: true, sortOrder: 1),
      _makeEvent(id: 'upcoming-hot-order0', startTime: upcomingLate, status: 'upcoming', isFeatured: true, sortOrder: 0),
      _makeEvent(id: 'live-hot', startTime: liveStart, status: 'live', isFeatured: true, sortOrder: 5),
    ];

    final container = ProviderContainer(
      overrides: [
        eventsProvider.overrideWith(() => _FixedEventsNotifier(sampleEvents)),
      ],
    );
    addTearDown(container.dispose);

    await container.read(eventsProvider.future);
    final sorted = container.read(todayEventsProvider).requireValue;

    expect(
      sorted.map((e) => e.id).toList(),
      [
        'live-hot',
        'upcoming-hot-order0',
        'upcoming-hot-early',
        'upcoming-hot-late',
        'live-normal',
        'upcoming-normal',
      ],
    );
  });

  test('SportEvent lifecycle trusts feed status + UTC startTime/endTime without artificial live cutoffs', () {
    final nowUtc = DateTime.now().toUtc();

    final longLiveNoEnd = _makeEvent(
      id: 'live-long',
      startTime: nowUtc.subtract(const Duration(hours: 20)),
      status: 'LIVE',
    );
    expect(longLiveNoEnd.isLive, isTrue);
    expect(longLiveNoEnd.isEnded, isFalse);
    expect(longLiveNoEnd.lifecycleStatus, EventLifecycleStatus.live);

    final pastUpcoming = _makeEvent(
      id: 'upcoming-started',
      startTime: nowUtc.subtract(const Duration(minutes: 2)),
      status: 'UPCOMING',
    );
    expect(pastUpcoming.isLive, isTrue);
    expect(pastUpcoming.lifecycleStatus, EventLifecycleStatus.live);

    final endedByStatus = _makeEvent(
      id: 'ended-status',
      startTime: nowUtc.subtract(const Duration(hours: 2)),
      status: 'ENDED',
    );
    expect(endedByStatus.isEnded, isTrue);
    expect(endedByStatus.isLive, isFalse);
    expect(endedByStatus.lifecycleStatus, EventLifecycleStatus.ended);

    final endedByEndTime = _makeEvent(
      id: 'ended-endtime',
      startTime: nowUtc.subtract(const Duration(hours: 3)),
      endTime: nowUtc.subtract(const Duration(minutes: 10)),
      status: 'LIVE',
    );
    expect(endedByEndTime.isEnded, isTrue);
    expect(endedByEndTime.isLive, isFalse);
    expect(endedByEndTime.lifecycleStatus, EventLifecycleStatus.ended);
  });
}
