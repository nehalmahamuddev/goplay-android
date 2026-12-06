import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/core/constants.dart';
import 'package:goplay/models/app_ui_config.dart';
import 'package:goplay/providers/app_providers.dart';
import 'package:goplay/screens/home/widgets/home_sport_category_filter_chips.dart';
import 'package:goplay/screens/settings/subpages/layout_settings_screen.dart';
import 'package:goplay/services/cache_service.dart';
import 'package:goplay/services/catalog/preferences_store.dart';
import 'package:hive/hive.dart';

void main() {
  group('Sport Category Counters preference & widget', () {
    test('showSportCategoryCountersProvider defaults to true and persists toggle via PreferencesStore', () async {
      final prefs = InMemoryPreferencesStore();
      final container = ProviderContainer(
        overrides: [
          preferencesStoreProvider.overrideWithValue(prefs),
        ],
      );
      addTearDown(container.dispose);

      expect(container.read(showSportCategoryCountersProvider), isTrue);

      await container.read(showSportCategoryCountersProvider.notifier).toggle(false);
      expect(container.read(showSportCategoryCountersProvider), isFalse);
      expect(prefs.getShowSportCategoryCountersUserPref(), isFalse);

      await container.read(showSportCategoryCountersProvider.notifier).toggle(true);
      expect(container.read(showSportCategoryCountersProvider), isTrue);
      expect(prefs.getShowSportCategoryCountersUserPref(), isTrue);
    });

    test('CacheService persists user_show_sport_category_counters in Hive', () async {
      final tempDir = await Directory.systemTemp.createTemp('hive_sport_counters_');
      addTearDown(() async {
        await Hive.close();
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      Hive.init(tempDir.path);
      await Hive.openBox(AppConstants.settingsBox);
      final cache = CacheService();

      expect(cache.getShowSportCategoryCountersUserPref(), isTrue);
      await cache.saveShowSportCategoryCountersUserPref(false);
      expect(cache.getShowSportCategoryCountersUserPref(), isFalse);
    });

    testWidgets('HomeSportCategoryFilterChips shows/hides event counters reactively and respects override', (tester) async {
      final prefs = InMemoryPreferencesStore();
      const sampleGroups = [
        SportCategoryGroup(
          name: 'All',
          totalCount: 12,
          liveCount: 3,
          todayCount: 5,
          tomorrowCount: 2,
          upcomingCount: 9,
          endedCount: 0,
        ),
        SportCategoryGroup(
          name: 'Cricket',
          totalCount: 5,
          liveCount: 2,
          todayCount: 2,
          tomorrowCount: 1,
          upcomingCount: 3,
          endedCount: 0,
        ),
      ];

      Future<void> pumpChips({bool? showCounts}) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              preferencesStoreProvider.overrideWithValue(prefs),
              uiConfigProvider.overrideWithValue(AppUiConfig.defaults()),
              sportCategoryGroupsProvider.overrideWithValue(
                const AsyncValue.data(sampleGroups),
              ),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: HomeSportCategoryFilterChips(showCounts: showCounts),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await pumpChips();

      expect(find.text('12'), findsOneWidget);
      expect(find.text('5'), findsOneWidget);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomeSportCategoryFilterChips)),
      );
      await container.read(showSportCategoryCountersProvider.notifier).toggle(false);
      await tester.pump();

      expect(find.text('12'), findsNothing);
      expect(find.text('5'), findsNothing);
      expect(find.text('All'), findsOneWidget);
      expect(find.text('Cricket'), findsOneWidget);

      // Re-enable in provider, but explicit showCounts: false still hides counts.
      await container.read(showSportCategoryCountersProvider.notifier).toggle(true);
      await pumpChips(showCounts: false);

      expect(find.text('12'), findsNothing);
      expect(find.text('5'), findsNothing);
    });

    testWidgets('LayoutSettingsScreen exposes Sport Category Counters switch wired to provider', (tester) async {
      final prefs = InMemoryPreferencesStore();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            preferencesStoreProvider.overrideWithValue(prefs),
            uiConfigProvider.overrideWithValue(AppUiConfig.defaults()),
          ],
          child: const MaterialApp(
            home: LayoutSettingsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final tileFinder = find.text('Sport Category Counters');
      await tester.scrollUntilVisible(
        tileFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(tileFinder, findsOneWidget);

      await tester.tap(tileFinder);
      await tester.pumpAndSettle();

      expect(prefs.getShowSportCategoryCountersUserPref(), isFalse);
    });
  });
}
