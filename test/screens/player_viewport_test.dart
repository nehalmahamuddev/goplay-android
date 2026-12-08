import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:goplay/core/router.dart';
import 'package:goplay/models/category.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/models/event.dart';
import 'package:goplay/providers/app_providers.dart';
import 'package:goplay/providers/tv_provider.dart';
import 'package:goplay/screens/player/player_screen.dart';
import 'package:goplay/services/analytics_service.dart';
import 'package:goplay/services/telemetry_transport.dart';

class _NoopDeviceIdentityAdapter implements DeviceIdentityAdapter {
  @override
  Future<DeviceIdentityInfo> resolveIdentity() async => const DeviceIdentityInfo(
        deviceId: 'test-device',
        deviceName: 'Test Phone',
        osVersion: 'Android 14',
        appVersion: '2.6.1',
        isTvDevice: false,
      );
}

class _NoopTelemetryTransport implements TelemetryTransport {
  @override
  Future<void> setUserId(String userId) async {}

  @override
  Future<void> setUserProperty(String name, String value) async {}

  @override
  Future<void> logScreenView({
    required String screenName,
    required String screenClass,
  }) async {}

  @override
  Future<void> logEvent(String name, Map<String, Object> parameters) async {}

  @override
  Future<void> logViewItem({
    required String itemId,
    required String itemName,
    required String itemCategory,
    required String itemBrand,
  }) async {}

  @override
  Future<void> logSearch({
    required String searchTerm,
    required int resultCount,
  }) async {}

  @override
  Future<void> upsertPresence(
    Map<String, dynamic> payload, {
    bool fireAndForget = false,
  }) async {}

  @override
  Future<void> recordVerifiedPlayback({
    required String channelId,
    required String deviceId,
    String? channelName,
    String? categoryId,
  }) async {}
}

class _FakeWatchHistoryNotifier extends WatchHistoryNotifier {
  @override
  List<Channel> build() => const <Channel>[];

  @override
  void addChannel(Channel channel) {}
}

class _SurfaceProbe extends StatefulWidget {
  final VoidCallback onInit;
  final VoidCallback onDispose;
  final VoidCallback onTap;
  final VoidCallback? onFullscreenToggle;
  final ValueChanged<bool>? onLockChanged;
  final bool isFullscreen;
  final bool showControls;
  final bool isLocked;
  final Channel channel;
  final FocusNode? focusNode;

  const _SurfaceProbe({
    super.key,
    required this.onInit,
    required this.onDispose,
    required this.onTap,
    required this.onFullscreenToggle,
    required this.onLockChanged,
    required this.isFullscreen,
    required this.showControls,
    required this.isLocked,
    required this.channel,
    this.focusNode,
  });

  @override
  State<_SurfaceProbe> createState() => _SurfaceProbeState();
}

class _SurfaceProbeState extends State<_SurfaceProbe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final content = ColoredBox(
      color: Colors.black,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text('SURFACE:${widget.channel.id}:${widget.isFullscreen ? "FULL" : "INLINE"}'),
          Text('CONTROLS:${widget.showControls ? "ON" : "OFF"}'),
          Text('LOCKED:${widget.isLocked ? "YES" : "NO"}'),
          GestureDetector(
            key: const ValueKey('probe_tap'),
            onTap: widget.onTap,
            child: const Text('TAP_SURFACE'),
          ),
          if (widget.onFullscreenToggle != null)
            GestureDetector(
              key: const ValueKey('probe_toggle_full'),
              onTap: widget.onFullscreenToggle,
              child: const Text('TOGGLE_FULL'),
            ),
          if (widget.onLockChanged != null)
            GestureDetector(
              key: const ValueKey('probe_lock'),
              onTap: () => widget.onLockChanged!(true),
              child: const Text('LOCK_SCREEN'),
            ),
        ],
      ),
    );
    if (widget.focusNode == null) return content;
    return Focus(
      focusNode: widget.focusNode,
      autofocus: true,
      child: content,
    );
  }
}

void main() {
  final sampleChannels = [
    Channel(
      id: 'ch_1',
      name: 'Sports One',
      category: 'sports',
      streamUrl: 'https://cdn.test/sports1.m3u8',
    ),
    Channel(
      id: 'ch_2',
      name: 'Sports Two',
      category: 'sports',
      streamUrl: 'https://cdn.test/sports2.m3u8',
    ),
  ];

  final sampleCategories = [
    Category(id: 'sports', name: 'Sports'),
  ];

  AnalyticsService buildNoopAnalytics() {
    final service = AnalyticsService(
      transport: _NoopTelemetryTransport(),
      deviceIdentity: _NoopDeviceIdentityAdapter(),
    );
    addTearDown(service.dispose);
    return service;
  }

  testWidgets(
    'toggling portrait, Full View, and widescreen split never recreates video surface and unmounts Catalog panel in Full View',
    (tester) async {
      int surfaceInitCount = 0;
      int surfaceDisposeCount = 0;
      final analytics = buildNoopAnalytics();

      // Start in portrait mobile dimensions
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            channelsProvider.overrideWith((ref) async => sampleChannels),
            categoriesProvider.overrideWith((ref) async => sampleCategories),
            isTvModeProvider.overrideWithValue(false),
            watchHistoryProvider.overrideWith(_FakeWatchHistoryNotifier.new),
            analyticsServiceProvider.overrideWithValue(analytics),
          ],
          child: MaterialApp(
            home: PlayerScreen(
              channelId: 'ch_1',
              videoSurfaceBuilder: ({
                Key? key,
                required Channel channel,
                VoidCallback? onFullscreenToggle,
                required bool isFullscreen,
                required bool showControls,
                required VoidCallback onTap,
                VoidCallback? onPreviousChannel,
                VoidCallback? onNextChannel,
                VoidCallback? onInteract,
                VoidCallback? onFocusChannelPanel,
                required bool isTvDevice,
                FocusNode? playPauseFocusNode,
                List<Channel>? servers,
                required int activeServerIndex,
                ValueChanged<int>? onServerSelected,
                ValueChanged<int>? onServerFailover,
                required bool isLocked,
                ValueChanged<bool>? onLockChanged,
                Future<Channel?> Function(Channel failedChannel)? onRefreshChannel,
              }) {
                return _SurfaceProbe(
                  key: key,
                  channel: channel,
                  isFullscreen: isFullscreen,
                  showControls: showControls,
                  isLocked: isLocked,
                  onTap: onTap,
                  onFullscreenToggle: onFullscreenToggle,
                  onLockChanged: onLockChanged,
                  onInit: () => surfaceInitCount++,
                  onDispose: () => surfaceDisposeCount++,
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Portrait mode: surface mounted once, Catalog panel mounted
      expect(surfaceInitCount, 1);
      expect(surfaceDisposeCount, 0);
      expect(find.byKey(const ValueKey<String>('player_catalog_panel')), findsOneWidget);
      expect(find.text('SURFACE:ch_1:INLINE'), findsOneWidget);

      // Toggle into Full View
      await tester.tap(find.byKey(const ValueKey('probe_toggle_full')));
      await tester.pump();

      expect(surfaceInitCount, 1);
      expect(surfaceDisposeCount, 0);
      expect(find.text('SURFACE:ch_1:FULL'), findsOneWidget);
      // Portrait Catalog panel is completely unmounted in Full View (no Offstage inside PlayerScreen!)
      expect(find.byKey(const ValueKey<String>('player_catalog_panel')), findsNothing);
      expect(
        find.descendant(
          of: find.byType(PlayerScreen),
          matching: find.byType(Offstage),
        ),
        findsNothing,
      );

      // Rotate to landscape widescreen while still in Full View
      tester.view.physicalSize = const Size(915, 412);
      await tester.pump();
      expect(surfaceInitCount, 1);
      expect(surfaceDisposeCount, 0);

      // Exit Full View while still landscape (widescreen split layout)
      await tester.tap(find.byKey(const ValueKey('probe_toggle_full')));
      await tester.pump();

      expect(surfaceInitCount, 1);
      expect(surfaceDisposeCount, 0);
      expect(find.text('SURFACE:ch_1:INLINE'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('player_catalog_panel')), findsOneWidget);

      // Rotate back to portrait
      tester.view.physicalSize = const Size(412, 915);
      await tester.pump();

      expect(surfaceInitCount, 1);
      expect(surfaceDisposeCount, 0);
      expect(find.byKey(const ValueKey<String>('player_catalog_panel')), findsOneWidget);

      // Clean up pending timers before testWidgets ends
      await tester.pumpWidget(const SizedBox.shrink());
      analytics.dispose();
      expect(surfaceDisposeCount, 1);
    },
  );

  testWidgets(
    'self-contained forceFullscreen IPTV session skips Catalog providers, hides fullscreen toggle, and pops cleanly on Back',
    (tester) async {
      int catalogReadCount = 0;
      int categoriesReadCount = 0;
      final analytics = buildNoopAnalytics();
      final iptvChannels = [
        Channel(
          id: 'iptv_1',
          name: 'IPTV Cinema',
          category: 'Movies',
          streamUrl: 'https://iptv.test/cinema.m3u8',
        ),
        Channel(
          id: 'iptv_2',
          name: 'IPTV News',
          category: 'News',
          streamUrl: 'https://iptv.test/news.m3u8',
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            channelsProvider.overrideWith((ref) async {
              catalogReadCount++;
              return sampleChannels;
            }),
            categoriesProvider.overrideWith((ref) async {
              categoriesReadCount++;
              return sampleCategories;
            }),
            isTvModeProvider.overrideWithValue(false),
            watchHistoryProvider.overrideWith(_FakeWatchHistoryNotifier.new),
            analyticsServiceProvider.overrideWithValue(analytics),
          ],
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => PlayerScreen(
                          channelId: 'iptv_1',
                          eventChannels: const ['iptv_1', 'iptv_2'],
                          dynamicChannels: iptvChannels,
                          forceFullscreen: true,
                          videoSurfaceBuilder: ({
                            Key? key,
                            required Channel channel,
                            VoidCallback? onFullscreenToggle,
                            required bool isFullscreen,
                            required bool showControls,
                            required VoidCallback onTap,
                            VoidCallback? onPreviousChannel,
                            VoidCallback? onNextChannel,
                            VoidCallback? onInteract,
                            VoidCallback? onFocusChannelPanel,
                            required bool isTvDevice,
                            FocusNode? playPauseFocusNode,
                            List<Channel>? servers,
                            required int activeServerIndex,
                            ValueChanged<int>? onServerSelected,
                            ValueChanged<int>? onServerFailover,
                            required bool isLocked,
                            ValueChanged<bool>? onLockChanged,
                            Future<Channel?> Function(Channel failedChannel)? onRefreshChannel,
                          }) {
                            return _SurfaceProbe(
                              key: key,
                              channel: channel,
                              isFullscreen: isFullscreen,
                              showControls: showControls,
                              isLocked: isLocked,
                              onTap: onTap,
                              onFullscreenToggle: onFullscreenToggle,
                              onLockChanged: onLockChanged,
                              onInit: () {},
                              onDispose: () {},
                            );
                          },
                        ),
                      ),
                    );
                  },
                  child: const Text('OPEN_IPTV'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_IPTV'));
      await tester.pumpAndSettle();

      // Zero global Catalog provider subscriptions!
      expect(catalogReadCount, 0);
      expect(categoriesReadCount, 0);

      // Strict Full View: no fullscreen-exit toggle, no portrait Catalog panel
      expect(find.byKey(const ValueKey('probe_toggle_full')), findsNothing);
      expect(find.byKey(const ValueKey<String>('player_catalog_panel')), findsNothing);
      expect(find.text('SURFACE:iptv_1:FULL'), findsOneWidget);

      // Controls visible initially -> top bar chips mounted lazily (normalized displayName)
      expect(find.text('Iptv Cinema'), findsOneWidget);
      expect(find.text('Iptv News'), findsOneWidget);

      // Tap surface -> hides controls and unmounts top bar lazily
      await tester.tap(find.byKey(const ValueKey('probe_tap')));
      await tester.pump();
      expect(find.text('CONTROLS:OFF'), findsOneWidget);
      expect(find.text('Iptv Cinema'), findsNothing);

      // System back pops strict Full View directly back to opener route
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      analytics.dispose();
      expect(find.text('OPEN_IPTV'), findsOneWidget);
    },
  );

  testWidgets(
    'inline Live Event opens directly in strict Full View without Catalog watch and blocks Back while locked',
    (tester) async {
      int catalogReadCount = 0;
      int surfaceDisposeCount = 0;
      bool disposedBeforePop = false;
      final analytics = buildNoopAnalytics();
      final observer = _PopCountingObserver(
        onPop: () => disposedBeforePop = surfaceDisposeCount == 1,
      );
      final inlineEvent = SportEvent(
        id: 'ev_77',
        sport: 'Cricket',
        league: 'WC',
        homeTeam: const Team(name: 'IND'),
        awayTeam: const Team(name: 'AUS'),
        startTime: DateTime.utc(2026, 12, 6, 14, 0),
        status: 'live',
        links: 'inline://ev_77',
      );
      final eventStreams = [
        Channel(
          id: 'live_ev_77_0',
          name: 'Main Feed HD',
          category: 'Cricket',
          streamUrl: 'https://cdn.test/ev77.m3u8',
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            channelsProvider.overrideWith((ref) async {
              catalogReadCount++;
              return sampleChannels;
            }),
            categoriesProvider.overrideWith((ref) async => sampleCategories),
            isTvModeProvider.overrideWithValue(false),
            watchHistoryProvider.overrideWith(_FakeWatchHistoryNotifier.new),
            analyticsServiceProvider.overrideWithValue(analytics),
          ],
          child: MaterialApp(
            navigatorObservers: [observer],
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => PlayerScreen(
                          channelId: 'live_ev_77_0',
                          eventChannels: const ['live_ev_77_0'],
                          dynamicChannels: eventStreams,
                          sportEvent: inlineEvent,
                          forceFullscreen: true,
                          videoSurfaceBuilder: _probeSurfaceBuilder(
                            onDispose: () => surfaceDisposeCount++,
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('OPEN_EVENT'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_EVENT'));
      await tester.pumpAndSettle();

      expect(catalogReadCount, 0);
      expect(find.text('SURFACE:live_ev_77_0:FULL'), findsOneWidget);

      // Lock screen -> Back should be blocked and reveal "Tap to unlock"
      await tester.tap(find.byKey(const ValueKey('probe_lock')));
      await tester.pump();
      expect(find.text('LOCKED:YES'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text('Tap to unlock'), findsOneWidget);
      expect(find.text('OPEN_EVENT'), findsNothing);
      expect(surfaceDisposeCount, 0);

      // Tap unlock pill -> unlocks, then Back unmounts surface before popping
      await tester.tap(find.text('Tap to unlock'));
      await tester.pump();
      expect(find.text('LOCKED:NO'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(surfaceDisposeCount, 1);
      expect(find.byType(_SurfaceProbe), findsNothing);

      await tester.pumpAndSettle();
      analytics.dispose();
      expect(disposedBeforePop, isTrue);
      expect(find.text('OPEN_EVENT'), findsOneWidget);
    },
  );

  testWidgets(
    'backing out of portrait PlayerScreen unmounts video surface and controls before route pop begins, and ignores duplicate back presses',
    (tester) async {
      int surfaceDisposeCount = 0;
      int popCount = 0;
      bool disposedBeforePop = false;
      final analytics = buildNoopAnalytics();

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final observer = _PopCountingObserver(
        onPop: () {
          popCount++;
          if (popCount == 1) {
            disposedBeforePop = surfaceDisposeCount == 1;
          }
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            channelsProvider.overrideWith((ref) async => sampleChannels),
            categoriesProvider.overrideWith((ref) async => sampleCategories),
            isTvModeProvider.overrideWithValue(false),
            watchHistoryProvider.overrideWith(_FakeWatchHistoryNotifier.new),
            analyticsServiceProvider.overrideWithValue(analytics),
          ],
          child: MaterialApp(
            navigatorObservers: [observer],
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => PlayerScreen(
                          channelId: 'ch_1',
                          videoSurfaceBuilder: _probeSurfaceBuilder(
                            onDispose: () => surfaceDisposeCount++,
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('OPEN_PORTRAIT'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_PORTRAIT'));
      await tester.pumpAndSettle();

      expect(find.text('SURFACE:ch_1:INLINE'), findsOneWidget);
      expect(find.byIcon(Icons.arrow_back_rounded), findsOneWidget);
      expect(surfaceDisposeCount, 0);

      // Tap portrait back arrow (and fire a second rapid back before pop completes)
      await tester.tap(find.byIcon(Icons.arrow_back_rounded));
      await tester.binding.handlePopRoute();
      // First frame after exit trigger: surface and back button are already unmounted
      await tester.pump();

      expect(surfaceDisposeCount, 1);
      expect(find.byType(_SurfaceProbe), findsNothing);
      expect(find.byIcon(Icons.arrow_back_rounded), findsNothing);

      // Finish route pop transition
      await tester.pumpAndSettle();
      analytics.dispose();

      expect(disposedBeforePop, isTrue);
      expect(popCount, 1);
      expect(find.text('OPEN_PORTRAIT'), findsOneWidget);
    },
  );

  testWidgets(
    'non-forced Full View collapses to portrait on first Back without disposing surface, then unmounts surface before popping on second Back',
    (tester) async {
      int surfaceInitCount = 0;
      int surfaceDisposeCount = 0;
      bool disposedBeforePop = false;
      final analytics = buildNoopAnalytics();

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final observer = _PopCountingObserver(
        onPop: () {
          disposedBeforePop = surfaceDisposeCount == 1;
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            channelsProvider.overrideWith((ref) async => sampleChannels),
            categoriesProvider.overrideWith((ref) async => sampleCategories),
            isTvModeProvider.overrideWithValue(false),
            watchHistoryProvider.overrideWith(_FakeWatchHistoryNotifier.new),
            analyticsServiceProvider.overrideWithValue(analytics),
          ],
          child: MaterialApp(
            navigatorObservers: [observer],
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => PlayerScreen(
                          channelId: 'ch_1',
                          videoSurfaceBuilder: _probeSurfaceBuilder(
                            onInit: () => surfaceInitCount++,
                            onDispose: () => surfaceDisposeCount++,
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('OPEN_FULL_FLOW'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_FULL_FLOW'));
      await tester.pumpAndSettle();

      // Enter non-forced Full View
      await tester.tap(find.byKey(const ValueKey('probe_toggle_full')));
      await tester.pump();
      expect(find.text('SURFACE:ch_1:FULL'), findsOneWidget);
      expect(surfaceInitCount, 1);
      expect(surfaceDisposeCount, 0);

      // First Back collapses Full View -> portrait without disposing surface
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text('SURFACE:ch_1:INLINE'), findsOneWidget);
      expect(surfaceInitCount, 1);
      expect(surfaceDisposeCount, 0);

      // Second Back unmounts surface immediately before popping route
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(surfaceDisposeCount, 1);
      expect(find.byType(_SurfaceProbe), findsNothing);

      await tester.pumpAndSettle();
      analytics.dispose();
      expect(disposedBeforePop, isTrue);
      expect(find.text('OPEN_FULL_FLOW'), findsOneWidget);
    },
  );

  testWidgets(
    'player route uses a 130ms FadeTransition CustomTransitionPage for both enter and exit',
    (tester) async {
      final router = createAppRouter();
      addTearDown(router.dispose);

      final playerRoute = router.configuration.routes
          .whereType<GoRoute>()
          .firstWhere((r) => r.name == 'player');

      expect(playerRoute.pageBuilder, isNotNull);

      late CustomTransitionPage<dynamic> builtPage;
      await tester.pumpWidget(
        MaterialApp(
          home: KeyedSubtree(
            key: const ValueKey('transition_host'),
            child: Builder(
              builder: (context) {
                final state = GoRouterState(
                  router.configuration,
                  uri: Uri.parse('/player/ch_1'),
                  matchedLocation: '/player/ch_1',
                  name: 'player',
                  path: '/player/:channelId',
                  fullPath: '/player/:channelId',
                  pathParameters: const {'channelId': 'ch_1'},
                  extra: null,
                  pageKey: const ValueKey('player_page_test'),
                );
                final page = playerRoute.pageBuilder!(context, state);
                expect(page, isA<CustomTransitionPage<dynamic>>());
                builtPage = page as CustomTransitionPage<dynamic>;
                return builtPage.transitionsBuilder(
                  context,
                  const AlwaysStoppedAnimation<double>(0.5),
                  kAlwaysDismissedAnimation,
                  const Text('PLAYER_CHILD'),
                );
              },
            ),
          ),
        ),
      );

      final host = find.byKey(const ValueKey('transition_host'));
      expect(builtPage.transitionDuration, const Duration(milliseconds: 130));
      expect(builtPage.reverseTransitionDuration, const Duration(milliseconds: 130));
      expect(
        find.descendant(of: host, matching: find.byType(FadeTransition)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: host, matching: find.byType(SlideTransition)),
        findsNothing,
      );
      expect(
        find.descendant(of: host, matching: find.byType(ScaleTransition)),
        findsNothing,
      );
      expect(find.text('PLAYER_CHILD'), findsOneWidget);
    },
  );

  testWidgets(
    'tapping a bottom Nav Destination from portrait PlayerScreen unmounts video surface before switching route',
    (tester) async {
      int surfaceDisposeCount = 0;
      bool disposedBeforeNav = false;
      final analytics = buildNoopAnalytics();

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final router = GoRouter(
        initialLocation: '/player/ch_1',
        routes: [
          GoRoute(
            path: '/home',
            builder: (_, _) {
              disposedBeforeNav = surfaceDisposeCount == 1;
              return const Scaffold(body: Center(child: Text('HOME_DEST')));
            },
          ),
          GoRoute(
            path: '/player/:channelId',
            builder: (_, state) => PlayerScreen(
              channelId: state.pathParameters['channelId']!,
              videoSurfaceBuilder: _probeSurfaceBuilder(
                onDispose: () => surfaceDisposeCount++,
              ),
            ),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            channelsProvider.overrideWith((ref) async => sampleChannels),
            categoriesProvider.overrideWith((ref) async => sampleCategories),
            isTvModeProvider.overrideWithValue(false),
            watchHistoryProvider.overrideWith(_FakeWatchHistoryNotifier.new),
            analyticsServiceProvider.overrideWithValue(analytics),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('SURFACE:ch_1:INLINE'), findsOneWidget);
      expect(surfaceDisposeCount, 0);

      // Tap Home in MainBottomNavBar
      await tester.tap(find.text('Home'));
      await tester.pump();

      // Surface is unmounted on frame 1 before GoRouter replaces the route
      expect(surfaceDisposeCount, 1);
      expect(find.byType(_SurfaceProbe), findsNothing);

      await tester.pumpAndSettle();
      analytics.dispose();
      expect(disposedBeforeNav, isTrue);
      expect(find.text('HOME_DEST'), findsOneWidget);
    },
  );

  testWidgets(
    'deep-linked PlayerScreen with no back stack navigates to Home on Back instead of trapping on a black screen, and TV Escape exits cleanly',
    (tester) async {
      int surfaceDisposeCount = 0;
      bool disposedBeforeNav = false;
      final analytics = buildNoopAnalytics();

      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final router = GoRouter(
        initialLocation: '/player/ch_1',
        routes: [
          GoRoute(
            path: '/home',
            builder: (_, _) {
              disposedBeforeNav = surfaceDisposeCount == 1;
              return const Scaffold(body: Center(child: Text('HOME_FALLBACK')));
            },
          ),
          GoRoute(
            path: '/player/:channelId',
            builder: (_, state) => PlayerScreen(
              channelId: state.pathParameters['channelId']!,
              videoSurfaceBuilder: _probeSurfaceBuilder(
                onDispose: () => surfaceDisposeCount++,
              ),
            ),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            channelsProvider.overrideWith((ref) async => sampleChannels),
            categoriesProvider.overrideWith((ref) async => sampleCategories),
            isTvModeProvider.overrideWithValue(true),
            watchHistoryProvider.overrideWith(_FakeWatchHistoryNotifier.new),
            analyticsServiceProvider.overrideWithValue(analytics),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('SURFACE:ch_1:INLINE'), findsOneWidget);

      // Send Escape key (TV remote Back) with no Navigator back stack
      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      expect(surfaceDisposeCount, 1);
      expect(find.byType(_SurfaceProbe), findsNothing);

      await tester.pumpAndSettle();
      analytics.dispose();
      expect(disposedBeforeNav, isTrue);
      expect(find.text('HOME_FALLBACK'), findsOneWidget);
    },
  );
}

PlayerVideoSurfaceBuilder _probeSurfaceBuilder({
  VoidCallback? onInit,
  VoidCallback? onDispose,
}) {
  return ({
    Key? key,
    required Channel channel,
    VoidCallback? onFullscreenToggle,
    required bool isFullscreen,
    required bool showControls,
    required VoidCallback onTap,
    VoidCallback? onPreviousChannel,
    VoidCallback? onNextChannel,
    VoidCallback? onInteract,
    VoidCallback? onFocusChannelPanel,
    required bool isTvDevice,
    FocusNode? playPauseFocusNode,
    List<Channel>? servers,
    required int activeServerIndex,
    ValueChanged<int>? onServerSelected,
    ValueChanged<int>? onServerFailover,
    required bool isLocked,
    ValueChanged<bool>? onLockChanged,
    Future<Channel?> Function(Channel failedChannel)? onRefreshChannel,
  }) {
    return _SurfaceProbe(
      key: key,
      channel: channel,
      isFullscreen: isFullscreen,
      showControls: showControls,
      isLocked: isLocked,
      onTap: onTap,
      onFullscreenToggle: onFullscreenToggle,
      onLockChanged: onLockChanged,
      focusNode: playPauseFocusNode,
      onInit: onInit ?? () {},
      onDispose: onDispose ?? () {},
    );
  };
}

class _PopCountingObserver extends NavigatorObserver {
  final VoidCallback onPop;
  _PopCountingObserver({required this.onPop});

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    onPop();
  }
}
