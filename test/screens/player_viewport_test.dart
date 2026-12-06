import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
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
    return ColoredBox(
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
      final analytics = buildNoopAnalytics();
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

      // Tap unlock pill -> unlocks, then Back pops cleanly
      await tester.tap(find.text('Tap to unlock'));
      await tester.pump();
      expect(find.text('LOCKED:NO'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      analytics.dispose();
      expect(find.text('OPEN_EVENT'), findsOneWidget);
    },
  );
}
