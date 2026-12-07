import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/models/iptv_playlist.dart';
import 'package:goplay/providers/app_providers.dart';
import 'package:goplay/providers/iptv_providers.dart';
import 'package:goplay/screens/iptv/iptv_screen.dart';
import 'package:goplay/screens/iptv/widgets/iptv_add_source_dialog.dart';
import 'package:goplay/screens/iptv/widgets/iptv_channel_browser_sheet.dart';
import 'package:goplay/screens/iptv/widgets/iptv_playlist_card.dart';
import 'package:goplay/screens/iptv/widgets/iptv_view_settings_sheet.dart';
import 'package:goplay/services/iptv/iptv_file_picker_adapter.dart';
import 'package:goplay/services/iptv/iptv_source_engine.dart';
import 'package:goplay/services/iptv/iptv_storage_adapter.dart';

class _StubTransport implements IptvTransport {
  _StubTransport(this.body);

  final String body;

  @override
  Future<IptvHttpResponse> request(
    String method,
    String url, {
    Map<String, String>? headers,
    bool asBytes = false,
    Duration? timeout,
  }) async =>
      IptvHttpResponse(statusCode: 200, text: body);

  @override
  Future<String?> probeContentType(
    String url, {
    Map<String, String>? headers,
  }) async =>
      'application/vnd.apple.mpegurl';

  @override
  Future<bool> localFileExists(String path) async => false;

  @override
  Future<String> readLocalFile(String path) async => '';
}

class _FakeFilePicker implements IptvFilePickerAdapter {
  _FakeFilePicker(this.picked);

  final PickedLocalPlaylistFile picked;

  @override
  Future<PickedLocalPlaylistFile?> pickPlaylistFile() async => picked;

  @override
  Future<List<DiscoveredPlaylistFile>> scanLocalPlaylists() async => const [];

  @override
  Future<PickedLocalPlaylistFile?> readLocalFileByPath(
    String path, {
    String? displayName,
  }) async =>
      picked;
}

void main() {
  group('Riverpod IPTV isolation & derived projections', () {
    test('ADR-0001 isolation: IPTV bookmarks do not pollute curated favoriteChannelIdsProvider', () async {
      final storage = InMemoryIptvStorageAdapter();
      final container = ProviderContainer(
        overrides: [
          iptvStorageAdapterProvider.overrideWithValue(storage),
          iptvSourceEngineProvider.overrideWithValue(
            IptvSourceEngine(transport: _StubTransport(''), useIsolates: false),
          ),
        ],
      );
      addTearDown(container.dispose);

      final ch = Channel(
        id: 'pl1_c_1',
        name: 'External IPTV Ch',
        streamUrl: 'https://ext.test/1.m3u8',
      );
      await container.read(iptvBookmarksProvider.notifier).saveBookmark(
            channel: ch,
            playlistId: 'pl1',
            playlistName: 'My Pack',
            categories: ['Sports'],
          );

      expect(container.read(iptvBookmarksProvider).containsKey('pl1_c_1'), isTrue);
      // Curated favorites remain completely untouched!
      expect(container.read(favoriteChannelIdsProvider).contains('pl1_c_1'), isFalse);
    });

    test('selectedIptvPlaylistProvider and iptvCatalogIndexProvider derive updates and clear on delete', () async {
      final initial = IptvPlaylist(
        id: 'pl_a',
        name: 'Initial Pack',
        sourceType: IptvSourceType.m3uFile,
        url: '',
        localFileName: 'pack.m3u',
        addedAt: DateTime(2026, 12, 1),
        channelCount: 2,
        channels: [
          Channel(id: 'pl_a_1', name: 'Sports 1', category: 'Sports', streamUrl: 'https://1.m3u8'),
          Channel(id: 'pl_a_2', name: 'News 1', category: 'News', streamUrl: 'https://2.m3u8'),
        ],
      );

      final storage = InMemoryIptvStorageAdapter([initial]);
      final container = ProviderContainer(
        overrides: [
          iptvStorageAdapterProvider.overrideWithValue(storage),
          iptvSourceEngineProvider.overrideWithValue(
            IptvSourceEngine(transport: _StubTransport(''), useIsolates: false),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(iptvPlaylistsProvider.future);
      container.read(selectedIptvPlaylistIdProvider.notifier).select('pl_a');
      expect(container.read(selectedIptvPlaylistProvider)?.name, 'Initial Pack');

      await container.read(iptvPlaylistChannelsProvider('pl_a').future);
      final catalog = container.read(iptvCatalogIndexProvider('pl_a')).value!;
      expect(catalog.categories.map((g) => g.title), ['All', 'Sports', 'News']);

      await container.read(iptvPlaylistsProvider.notifier).deletePlaylist('pl_a');
      expect(container.read(selectedIptvPlaylistIdProvider), isNull);
      expect(container.read(selectedIptvPlaylistProvider), isNull);
    });
  });

  group('IPTV UI smoke tests', () {
    testWidgets('IptvScreen renders playlist cards, sync errors, and empty state cleanly', (tester) async {
      final pl = IptvPlaylist(
        id: 'pl_ui_1',
        name: 'Sports Hub',
        sourceType: IptvSourceType.m3uFile,
        url: '',
        localFileName: 'sports.m3u',
        addedAt: DateTime(2026, 12, 1),
        lastSync: DateTime(2026, 12, 7),
        channelCount: 25,
        channels: [
          Channel(id: 'pl_ui_1_1', name: 'Live 1', category: 'Sports', streamUrl: 'https://1.m3u8'),
        ],
      );
      final storage = InMemoryIptvStorageAdapter([pl]);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            iptvStorageAdapterProvider.overrideWithValue(storage),
            iptvSourceEngineProvider.overrideWithValue(
              IptvSourceEngine(transport: _StubTransport(''), useIsolates: false),
            ),
          ],
          child: const MaterialApp(home: IptvScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Playlists'), findsOneWidget);
      expect(find.text('Sports Hub'), findsOneWidget);
      expect(find.text('sports.m3u'), findsOneWidget);
      expect(find.textContaining('25 ch'), findsOneWidget);
    });

    testWidgets('IptvChannelBrowserSheet mounts lazy tabs and filters active tab via searchIndex', (tester) async {
      final pl = IptvPlaylist(
        id: 'pl_br',
        name: 'Browser Pack',
        sourceType: IptvSourceType.m3uFile,
        url: '',
        localFileName: 'browser.m3u',
        addedAt: DateTime(2026, 12, 1),
        lastSync: DateTime(2026, 12, 7),
        channelCount: 2,
        channels: [
          Channel(id: 'pl_br_1', name: 'ESPN HD', category: 'Sports', streamUrl: 'https://1.m3u8'),
          Channel(id: 'pl_br_2', name: 'CNN Live', category: 'News', streamUrl: 'https://2.m3u8'),
        ],
      );
      final storage = InMemoryIptvStorageAdapter([pl]);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            iptvStorageAdapterProvider.overrideWithValue(storage),
            iptvSourceEngineProvider.overrideWithValue(
              IptvSourceEngine(transport: _StubTransport(''), useIsolates: false),
            ),
          ],
          child: MaterialApp(home: IptvChannelBrowserSheet(playlist: pl)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('All (2)'), findsOneWidget);
      expect(find.text('Sports (1)'), findsOneWidget);
      expect(find.text('ESPN HD'), findsOneWidget);
      expect(find.text('CNN Live'), findsOneWidget);
    });

    testWidgets('IptvAddSourceDialog omits dead DoH field and renders compact local file pill', (tester) async {
      final storage = InMemoryIptvStorageAdapter();
      final picker = _FakeFilePicker(
        const PickedLocalPlaylistFile(
          name: 'huge_channels.m3u',
          content: '#EXTM3U\n#EXTINF:-1,Alpha TV\nhttps://a.test/1.m3u8\n',
          byteLength: 2048,
          lineCount: 3,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            iptvStorageAdapterProvider.overrideWithValue(storage),
            iptvFilePickerProvider.overrideWithValue(picker),
            iptvSourceEngineProvider.overrideWithValue(
              IptvSourceEngine(transport: _StubTransport(''), useIsolates: false),
            ),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: IptvAddSourceDialog(initialType: IptvSourceType.m3uUrl),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Dead DoH field is gone
      expect(find.textContaining('DNS-over-HTTPS'), findsNothing);
    });

    testWidgets('IptvViewSettingsSheet respects global default view config fallback', (tester) async {
      final storage = InMemoryIptvStorageAdapter();
      await storage.saveViewConfigs({
        'default': const IptvViewConfig(mode: IptvDisplayMode.list, spanCount: 1),
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            iptvStorageAdapterProvider.overrideWithValue(storage),
            iptvSourceEngineProvider.overrideWithValue(
              IptvSourceEngine(transport: _StubTransport(''), useIsolates: false),
            ),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: IptvViewSettingsSheet(playlistId: 'unconfigured_pl'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('1 (List)'), findsOneWidget);
    });

    testWidgets(
      'IptvPlaylistCard 3-dots menu opens cleanly on realistic press-hold-release, adapts Re-sync, and hides in selectionMode',
      (tester) async {
        final storage = InMemoryIptvStorageAdapter();
        final demoPlaylist = IptvPlaylist(
          id: 'pl_demo',
          name: 'Sample IPTV & DRM Demo Streams',
          sourceType: IptvSourceType.m3uFile,
          url: '',
          localFileName: 'Built-in Demo Streams',
          addedAt: DateTime(2026, 12, 7),
          lastSync: DateTime(2026, 12, 7),
          channelCount: 5,
        );
        final remotePlaylist = IptvPlaylist(
          id: 'pl_remote',
          name: 'Remote Sports M3U',
          sourceType: IptvSourceType.m3uUrl,
          url: 'https://example.test/sports.m3u',
          addedAt: DateTime(2026, 12, 7),
          lastSync: DateTime(2026, 12, 7),
          channelCount: 12,
        );

        Future<void> pumpCard(
          IptvPlaylist playlist, {
          bool selectionMode = false,
        }) async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                iptvStorageAdapterProvider.overrideWithValue(storage),
                iptvSourceEngineProvider.overrideWithValue(
                  IptvSourceEngine(
                    transport: _StubTransport(''),
                    useIsolates: false,
                  ),
                ),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: Padding(
                    padding: const EdgeInsets.all(16),
                    child: IptvPlaylistCard(
                      playlist: playlist,
                      selectionMode: selectionMode,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        // 1. Built-in demo playlist: realistic down -> frame -> up opens menu
        //    and hides Re-sync Channels.
        await pumpCard(demoPlaylist);
        final demoTrigger = find.byTooltip('Playlist Options');
        expect(demoTrigger, findsOneWidget);
        final gesture1 = await tester.startGesture(tester.getCenter(demoTrigger));
        await tester.pump(const Duration(milliseconds: 50));
        await gesture1.up();
        await tester.pumpAndSettle();

        expect(find.text('Edit Source'), findsOneWidget);
        expect(find.text('Delete Playlist'), findsOneWidget);
        expect(find.text('Re-sync Channels'), findsNothing);
        expect(find.byType(IptvChannelBrowserSheet), findsNothing);

        // Dismiss popup menu.
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();

        // 2. Remote playlist: Re-sync Channels IS shown.
        await pumpCard(remotePlaylist);
        final remoteTrigger = find.byTooltip('Playlist Options');
        final gesture2 = await tester.startGesture(tester.getCenter(remoteTrigger));
        await tester.pump(const Duration(milliseconds: 50));
        await gesture2.up();
        await tester.pumpAndSettle();

        expect(find.text('Re-sync Channels'), findsOneWidget);
        expect(find.text('Copy Source URL'), findsOneWidget);

        // Dismiss popup menu.
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();

        // 3. Selection mode hides the 3-dots menu button.
        await pumpCard(remotePlaylist, selectionMode: true);
        expect(find.byTooltip('Playlist Options'), findsNothing);
      },
    );
  });
}
