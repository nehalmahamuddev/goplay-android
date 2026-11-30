import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/providers/app_providers.dart';

SportEvent _makeEvent({
  required String id,
  required DateTime startTime,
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
        eventsProvider.overrideWith((ref) async => sampleEvents),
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
}
