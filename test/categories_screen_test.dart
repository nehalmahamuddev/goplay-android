import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/category.dart';
import 'package:goplay/models/channel.dart';
import 'package:goplay/providers/app_providers.dart';
import 'package:goplay/providers/playz_providers.dart';
import 'package:goplay/screens/categories/categories_screen.dart';
import 'package:goplay/services/cache_service.dart';
import 'package:goplay/services/category_m3u_service.dart';

class _ControllableImageProvider extends ImageProvider<_ControllableImageProvider> {
  _ControllableImageProvider(this.id, this.completer);

  final String id;
  final Completer<ui.Image> completer;

  @override
  Future<_ControllableImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<_ControllableImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    _ControllableImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return OneFrameImageStreamCompleter(
      completer.future.then((img) => ImageInfo(image: img.clone())),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is _ControllableImageProvider && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

Future<ui.Image> _createTestPixelImage(Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(const Rect.fromLTWH(0, 0, 2, 2), Paint()..color = color);
  final picture = recorder.endRecording();
  return picture.toImage(2, 2);
}

class _FakeCache extends CacheService {
  _FakeCache({required this.channels, required this.categories});

  final List<Channel> channels;
  final List<Category> categories;

  @override
  List<Channel> getLocalChannels() => channels;

  @override
  List<Category> getLocalCategories() => categories;

  @override
  Set<String> getFavoriteChannelIds() => <String>{};

  @override
  Future<void> saveFavoriteChannelIds(Set<String> ids) async {}
}

Category makeCategory(
  String id,
  String name,
  int sortOrder, {
  bool active = true,
  String? iconUrl,
  String? m3uUrl,
}) =>
    Category(
      id: id,
      name: name,
      sortOrder: sortOrder,
      active: active,
      iconUrl: iconUrl,
      m3uUrl: m3uUrl,
    );

Channel makeChannel(String id, String name, String category) => Channel(
      id: id,
      name: name,
      category: category,
      streamUrl: 'https://example.test/$id.m3u8',
    );

void main() {
  group('CategoriesScreen inactive filtering', () {
    testWidgets('only renders active categories, hiding inactive categories',
        (tester) async {
      final cache = _FakeCache(
        channels: [
          makeChannel('c1', 'Sports Channel', 'sports'),
          makeChannel('c2', 'News Channel', 'news'),
          makeChannel('c3', 'Movies Channel', 'movies'),
        ],
        categories: [
          makeCategory('sports', 'Sports', 0, active: true),
          makeCategory('news', 'News', 1, active: true),
          makeCategory('movies', 'Movies', 2, active: false),
        ],
      );

      final container = ProviderContainer(
        overrides: [cacheServiceProvider.overrideWithValue(cache)],
      );
      addTearDown(container.dispose);

      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: CategoriesScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Sports'), findsOneWidget);
      expect(find.text('News'), findsOneWidget);
      expect(find.text('Movies'), findsNothing);
    });

    testWidgets('playzCategoriesProvider only yields active categories',
        (tester) async {
      final cache = _FakeCache(
        channels: [],
        categories: [
          makeCategory('sports', 'Sports', 0, active: true),
          makeCategory('movies', 'Movies', 1, active: false),
        ],
      );

      final container = ProviderContainer(
        overrides: [cacheServiceProvider.overrideWithValue(cache)],
      );
      addTearDown(container.dispose);

      final cats = await container.read(playzCategoriesProvider.future);
      expect(cats.length, 1);
      expect(cats.first.id, 'sports');
    });

    testWidgets('navigates back to categories list if active category becomes inactive',
        (tester) async {
      final cache = _FakeCache(
        channels: [
          makeChannel('c1', 'Sports Channel', 'sports'),
        ],
        categories: [
          makeCategory('sports', 'Sports', 0, active: true),
          makeCategory('news', 'News', 1, active: true),
        ],
      );

      final container = ProviderContainer(
        overrides: [cacheServiceProvider.overrideWithValue(cache)],
      );
      addTearDown(container.dispose);

      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: CategoriesScreen()),
        ),
      );
      await tester.pumpAndSettle();

      // Tap on Sports category to open its channels
      await tester.tap(find.text('Sports'));
      await tester.pumpAndSettle();



      // Now we are on channels page inside categories screen
      expect(find.text('Sports Channel'), findsOneWidget);

      // Simulate Sports category becoming inactive during sync
      container.updateOverrides([
        cacheServiceProvider.overrideWithValue(
          _FakeCache(
            channels: [
              makeChannel('c1', 'Sports Channel', 'sports'),
            ],
            categories: [
              makeCategory('sports', 'Sports', 0, active: false),
              makeCategory('news', 'News', 1, active: true),
            ],
          ),
        ),
      ]);
      container.invalidate(categoriesProvider);
      container.invalidate(playzCategoriesProvider);
      await tester.pumpAndSettle();

      // Should automatically navigate back to Categories list, where News is shown and Sports is gone
      expect(find.text('News'), findsOneWidget);
      expect(find.text('Sports'), findsNothing);
      expect(find.text('Sports Channel'), findsNothing);
    });
  });

  group('CategoriesScreen icon lifecycle & enter/back preservation', () {
    testWidgets(
      'shows neutral placeholder while cold icon loads, atomically swaps name+icon, and preserves snapshot on error',
      (tester) async {
        final v1Completer = Completer<ui.Image>();
        final v2Completer = Completer<ui.Image>();
        final brokenCompleter = Completer<ui.Image>();
        final providers = <String, _ControllableImageProvider>{
          'https://cdn.test/sports-v1.png':
              _ControllableImageProvider('v1', v1Completer),
          'https://cdn.test/sports-v2.png':
              _ControllableImageProvider('v2', v2Completer),
          'https://cdn.test/broken.png':
              _ControllableImageProvider('broken', brokenCompleter),
        };
        final resolveCounts = <String, int>{};

        final cache = _FakeCache(
          channels: [makeChannel('c1', 'Star Sports', 'sports')],
          categories: [
            makeCategory(
              'sports',
              'Sports',
              0,
              iconUrl: 'https://cdn.test/sports-v1.png',
              m3uUrl: 'https://m3u.test/v1.m3u',
            ),
          ],
        );

        final m3uSync = CategoryM3uSyncService(
          cache: cache,
          fetcher: (url, {ifNoneMatch, ifModifiedSince}) async {
            return const CategoryM3uHttpResponse(
              statusCode: 200,
              body: '#EXTM3U\n#EXTINF:-1,Star Sports\nhttps://cdn.test/ss.m3u8\n',
            );
          },
        );

        final container = ProviderContainer(
          overrides: [
            cacheServiceProvider.overrideWithValue(cache),
            categoryM3uSyncServiceProvider.overrideWithValue(m3uSync),
          ],
        );
        addTearDown(container.dispose);

        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: CategoriesScreen(
                iconProviderBuilder: (url) {
                  resolveCounts[url] = (resolveCounts[url] ?? 0) + 1;
                  return providers[url]!;
                },
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // 1. Cold icon loading: neutral placeholder shown, NOT fallback glyph
        expect(find.byKey(const ValueKey('category_icon_neutral_placeholder')), findsOneWidget);
        expect(find.byIcon(Icons.sports_soccer_rounded), findsNothing);
        expect(find.byType(Image), findsNothing);

        // 2. Resolve v1 icon -> Image renders cleanly
        final v1Img = await _createTestPixelImage(const Color(0xFF00FF00));
        addTearDown(v1Img.dispose);
        v1Completer.complete(v1Img);
        await tester.pump();
        await tester.pump();

        expect(find.byType(Image), findsOneWidget);
        expect(find.byKey(const ValueKey('category_icon_neutral_placeholder')), findsNothing);
        expect(find.text('Sports'), findsOneWidget);

        // 3. Update name + iconUrl to v2: while v2 is loading, old name & v1 stay displayed
        container.updateOverrides([
          cacheServiceProvider.overrideWithValue(
            _FakeCache(
              channels: [makeChannel('c1', 'Star Sports', 'sports')],
              categories: [
                makeCategory(
                  'sports',
                  'Live Sports',
                  0,
                  iconUrl: 'https://cdn.test/sports-v2.png',
                  m3uUrl: 'https://m3u.test/v1.m3u',
                ),
              ],
            ),
          ),
          categoryM3uSyncServiceProvider.overrideWithValue(m3uSync),
        ]);
        container.invalidate(categoriesProvider);
        container.invalidate(playzCategoriesProvider);
        await tester.pump();
        await tester.pump();

        expect(find.text('Sports'), findsOneWidget);
        expect(find.text('Live Sports'), findsNothing);
        expect(find.byType(Image), findsOneWidget);

        // Resolve v2 -> name & icon reveal atomically together
        final v2Img = await _createTestPixelImage(const Color(0xFF0000FF));
        addTearDown(v2Img.dispose);
        v2Completer.complete(v2Img);
        await tester.pump();
        await tester.pump();

        expect(find.text('Live Sports'), findsOneWidget);
        expect(find.byType(Image), findsOneWidget);

        // 4. Icon fetch failure keeps previous usable snapshot, but tap still uses latest m3uUrl
        container.updateOverrides([
          cacheServiceProvider.overrideWithValue(
            _FakeCache(
              channels: [makeChannel('c1', 'Star Sports', 'sports')],
              categories: [
                makeCategory(
                  'sports',
                  'Broken Sports',
                  0,
                  iconUrl: 'https://cdn.test/broken.png',
                  m3uUrl: 'https://m3u.test/v2.m3u',
                ),
              ],
            ),
          ),
          categoryM3uSyncServiceProvider.overrideWithValue(m3uSync),
        ]);
        container.invalidate(categoriesProvider);
        container.invalidate(playzCategoriesProvider);
        await tester.pump();
        await tester.pump();

        brokenCompleter.completeError(Exception('404'));
        await tester.pump();
        await tester.pump();

        // Snapshot remains Live Sports + v2 image
        expect(find.text('Live Sports'), findsOneWidget);
        expect(find.text('Broken Sports'), findsNothing);
        expect(find.byType(Image), findsOneWidget);

        // Tap still passes the latest category (with v2 m3uUrl)
        await tester.tap(find.text('Live Sports'));
        await tester.pump();
        expect(
          container.read(playzSelectedCategoryProvider)?.m3uUrl,
          'https://m3u.test/v2.m3u',
        );

        // 5. Back navigation unhides preserved list with zero redundant icon re-resolution
        final v2CountBeforeBack = resolveCounts['https://cdn.test/sports-v2.png'];
        await tester.tap(find.byTooltip('Back to Categories'));
        await tester.pump();

        expect(find.text('Live Sports'), findsOneWidget);
        expect(find.byType(Image), findsOneWidget);
        expect(resolveCounts['https://cdn.test/sports-v2.png'], v2CountBeforeBack);
      },
    );
  });
}
