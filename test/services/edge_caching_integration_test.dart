import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/models/category.dart';
import 'package:goplay/services/catalog/catalog_store.dart';
import 'package:goplay/services/catalog/remote_catalog_adapter.dart';
import 'package:goplay/services/category_m3u_service.dart';
import 'package:goplay/services/supabase_service.dart';

class _StubSupabaseService extends SupabaseService {
  final List<Map<String, dynamic>?> responses;
  int callCount = 0;

  _StubSupabaseService(this.responses) : super(null);

  @override
  Future<Map<String, dynamic>?> getSyncVersions() async {
    final idx = callCount < responses.length ? callCount : responses.length - 1;
    callCount++;
    return responses[idx];
  }
}

void main() {
  group('SupabaseRemoteCatalogAdapter cached version polling', () {
    test('polls getSyncVersions without Realtime and emits only on version change', () async {
      final stub = _StubSupabaseService([
        {'channels_version': 10, 'ui_config_version': 2},
        {'channels_version': 10, 'ui_config_version': 2},
        {'channels_version': 11, 'ui_config_version': 2},
      ]);

      final adapter = SupabaseRemoteCatalogAdapter(
        supabase: stub,
        settingsPollInterval: const Duration(milliseconds: 30),
      );

      var emissions = 0;
      final sub = adapter.watchAppSettingsChanges().listen((_) => emissions++);
      addTearDown(sub.cancel);

      await Future<void>.delayed(const Duration(milliseconds: 130));
      await sub.cancel();

      expect(stub.callCount, greaterThanOrEqualTo(3));
      expect(emissions, 1);
    });
  });

  group('CategoryM3uSyncService edge proxy routing', () {
    const sampleM3u = '''
#EXTM3U
#EXTINF:-1 tvg-id="ch1" tvg-logo="https://img.test/1.png",Test Channel One
https://stream.test/live/1.m3u8
''';

    test('fetches M3U via Cloudflare edge proxy when configured', () async {
      final store = InMemoryCatalogStore();
      final requestedUrls = <String>[];

      final service = CategoryM3uSyncService(
        cache: store,
        edgeProxyBaseUrl: 'https://goplay-edge-proxy.workers.dev/',
        fetcher: (url, {ifNoneMatch, ifModifiedSince}) async {
          requestedUrls.add(url);
          return const CategoryM3uHttpResponse(
            statusCode: 200,
            body: sampleM3u,
            etag: '"edge-etag-1"',
          );
        },
      );

      final category = Category(
        id: 'sports',
        name: 'Sports',
        m3uUrl: 'https://origin.test/sports.m3u',
      );

      final changed = await service.syncCategory(category);
      expect(changed, isTrue);
      expect(requestedUrls, ['https://goplay-edge-proxy.workers.dev/api/m3u/sports']);
      expect(store.getCategoryM3uChannels('sports'), hasLength(1));
    });

    test('falls back to direct M3U URL if edge proxy fails', () async {
      final store = InMemoryCatalogStore();
      final requestedUrls = <String>[];

      final service = CategoryM3uSyncService(
        cache: store,
        edgeProxyBaseUrl: 'https://goplay-edge-proxy.workers.dev',
        fetcher: (url, {ifNoneMatch, ifModifiedSince}) async {
          requestedUrls.add(url);
          if (url.contains('/api/m3u/')) {
            throw Exception('Edge proxy unavailable');
          }
          return const CategoryM3uHttpResponse(
            statusCode: 200,
            body: sampleM3u,
            etag: '"origin-etag-1"',
          );
        },
      );

      final category = Category(
        id: 'news',
        name: 'News',
        m3uUrl: 'https://origin.test/news.m3u',
      );

      final changed = await service.syncCategory(category);
      expect(changed, isTrue);
      expect(requestedUrls, [
        'https://goplay-edge-proxy.workers.dev/api/m3u/news',
        'https://origin.test/news.m3u',
      ]);
      expect(store.getCategoryM3uChannels('news'), hasLength(1));
    });
  });
}
