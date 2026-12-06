import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/app_ui_config.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/providers/app_providers.dart';
import 'package:goplay/widgets/cards/modern_event_card.dart';
import 'package:goplay/widgets/countdown_timer.dart';

void main() {
  Future<void> pumpCard(WidgetTester tester, SportEvent event) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          uiConfigProvider.overrideWithValue(AppUiConfig.defaults()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 380,
                child: ModernEventCard(event: event),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets(
    'ModernEventCard shows only TODAY / TOMORROW without countdown timer for upcoming matches',
    (tester) async {
      final now = DateTime.now();
      final todayFuture = DateTime(now.year, now.month, now.day, 23, 59, 59);
      final tomorrowNoon = DateTime(now.year, now.month, now.day + 1, 12, 0, 0);

      final todayEvent = SportEvent(
        id: 'ev_today',
        sport: 'Football',
        league: 'LaLiga',
        homeTeam: const Team(name: 'Getafe'),
        awayTeam: const Team(name: 'Valencia'),
        startTime: todayFuture.toUtc(),
        status: 'upcoming',
      );

      await pumpCard(tester, todayEvent);

      expect(find.text('TODAY'), findsOneWidget);
      expect(find.byType(CountdownTimerWidget), findsNothing);
      expect(find.text(' · '), findsNothing);

      final tomorrowEvent = SportEvent(
        id: 'ev_tomorrow',
        sport: 'Basketball',
        league: 'NBA',
        homeTeam: const Team(name: 'Knicks'),
        awayTeam: const Team(name: 'Wizards'),
        startTime: tomorrowNoon.toUtc(),
        status: 'upcoming',
      );

      await pumpCard(tester, tomorrowEvent);

      expect(find.text('TOMORROW'), findsOneWidget);
      expect(find.byType(CountdownTimerWidget), findsNothing);
      expect(find.text(' · '), findsNothing);
    },
  );

  testWidgets(
    'ModernEventCard keeps LIVE badge and elapsed timer for live matches',
    (tester) async {
      final liveStart = DateTime.now().toUtc().subtract(
        const Duration(hours: 1, minutes: 5, seconds: 10),
      );
      final liveEvent = SportEvent(
        id: 'ev_live',
        sport: 'Cricket',
        league: 'ILT20',
        homeTeam: const Team(name: 'Team A'),
        awayTeam: const Team(name: 'Team B'),
        startTime: liveStart,
        status: 'live',
      );

      await pumpCard(tester, liveEvent);

      expect(find.text('LIVE'), findsOneWidget);
      expect(find.textContaining('01:05:'), findsOneWidget);
    },
  );
}
