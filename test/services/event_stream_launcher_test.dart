import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/services/event_stream_launcher.dart';
import 'package:goplay/services/playback/playback_session.dart';

void main() {
  Future<({String? location, Map<String, dynamic>? extra})> pumpAndOpenEvent(
    WidgetTester tester,
    SportEvent event, {
    bool settle = true,
  }) async {
    String? capturedLocation;
    Map<String, dynamic>? capturedExtra;

    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
          path: '/',
          builder: (context, _) => Scaffold(
            body: ElevatedButton(
              onPressed: () => EventStreamLauncher.launch(context, event),
              child: const Text('Open Event'),
            ),
          ),
        ),
        GoRoute(
          path: '/player/:channelId',
          builder: (context, state) {
            capturedLocation = state.matchedLocation;
            capturedExtra = state.extra as Map<String, dynamic>?;
            return const Scaffold(body: Text('Player'));
          },
        ),
      ],
    );

    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.tap(find.text('Open Event'));
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
    }
    return (location: capturedLocation, extra: capturedExtra);
  }

  testWidgets(
    'EventStreamLauncher.launch pushes player directly for multi-stream event without showing stream picker',
    (tester) async {
      final multiStreamEvent = SportEvent(
        id: '901',
        sport: 'Cricket',
        league: 'ILT20',
        homeTeam: const Team(name: 'ILT20 A'),
        awayTeam: const Team(name: 'ILT20 B'),
        startTime: DateTime.utc(2026, 12, 6, 14, 0),
        status: 'live',
        linkNames: const ['WILLOW FHD', 'TNT SPORTS FHD', 'FANCODE HD'],
        links: 'inline://901',
        inlineStreams: const [
          {
            'name': 'WILLOW',
            'link': 'https://cdn.test/willow.m3u8',
            'tag': 'FHD',
          },
          {
            'name': 'TNT SPORTS',
            'link': 'https://cdn.test/tnt.m3u8',
            'tag': 'FHD',
          },
          {
            'name': 'FANCODE',
            'link': 'https://cdn.test/fancode.m3u8',
            'tag': 'HD',
          },
        ],
      );

      final result = await pumpAndOpenEvent(tester, multiStreamEvent);

      expect(find.textContaining('SELECT STREAM'), findsNothing);
      expect(find.text('Player'), findsOneWidget);
      expect(result.location, '/player/live_901_0');
      final parsedArgs = PlaybackLaunchArgs.fromExtra(result.extra, 'live_901_0');
      expect(parsedArgs.initialServerIndex, 0);
      expect(parsedArgs.forceFullscreen, isTrue);
      expect(parsedArgs.dynamicChannels, hasLength(3));
      expect(
        parsedArgs.dynamicChannels!.map((c) => c.name),
        ['WILLOW', 'TNT SPORTS', 'FANCODE'],
      );
    },
  );

  testWidgets(
    'EventStreamLauncher.launch shows snackbar when event has no streams',
    (tester) async {
      final unplayableEvent = SportEvent(
        id: '902',
        sport: 'Football',
        league: 'EPL',
        homeTeam: const Team(name: 'Team A'),
        awayTeam: const Team(name: 'Team B'),
        startTime: DateTime.utc(2026, 12, 7, 14, 0),
        status: 'upcoming',
      );

      final result = await pumpAndOpenEvent(
        tester,
        unplayableEvent,
        settle: false,
      );

      expect(result.location, isNull);
      expect(
        find.text('No active streams available yet. Check back closer to kickoff.'),
        findsOneWidget,
      );
    },
  );
}
