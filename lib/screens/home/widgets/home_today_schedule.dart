import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme.dart';
import '../../../models/event.dart';
import '../../../providers/app_providers.dart';
import '../../../services/event_stream_launcher.dart';
import '../../../services/tv_service.dart';
import '../../../widgets/cards/modern_event_card.dart';
import '../skeletons/home_skeletons.dart';

/// Today's schedule & live matches section on HomeScreen
class HomeTodaySchedule extends ConsumerStatefulWidget {
  const HomeTodaySchedule({super.key});

  @override
  ConsumerState<HomeTodaySchedule> createState() => _HomeTodayScheduleState();
}

class _HomeTodayScheduleState extends ConsumerState<HomeTodaySchedule> {
  bool _isLaunching = false;

  Future<void> _handleEventTap(BuildContext context, SportEvent event) async {
    if (_isLaunching) return;
    _isLaunching = true;
    try {
      await EventStreamLauncher.launch(context, event);
    } finally {
      if (mounted) {
        Future.delayed(const Duration(milliseconds: 500), () {
          if (mounted) _isLaunching = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final selectedSport = ref.watch(selectedSportFilterProvider);
    // Show Live + Today's matches first; if none today, show Upcoming matches for the sport.
    final todayAsync = ref.watch(filteredTodayEventsProvider(selectedSport));
    final upcomingAsync = ref.watch(filteredUpcomingEventsProvider);
    final eventsAsync = todayAsync.whenData((todayList) {
      if (todayList.isNotEmpty) return todayList;
      final upcomingList = upcomingAsync.value ?? const <SportEvent>[];
      return upcomingList;
    });

    return eventsAsync.when(
      data: (events) {
        if (events.isEmpty) {
          final emptyText = selectedSport.toLowerCase() == 'all'
              ? 'No matches scheduled for today'
              : 'No $selectedSport matches scheduled for today';
          return SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 16),
              child: Text(
                emptyText,
                style: const TextStyle(color: GoPlayTheme.onSurfaceVariant),
              ),
            ),
          );
        }

        final size = MediaQuery.sizeOf(context);
        final isTv = TvScope.isTvOf(context);
        final isDesktopOrTv = size.width >= 800 || (size.width > size.height && size.width > 600) || isTv;

        if (isDesktopOrTv) {
          final crossAxisCount = size.width >= 1200 ? 4 : (size.width >= 800 ? 3 : 2);
          return SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            sliver: SliverGrid.builder(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: crossAxisCount,
                mainAxisExtent: ModernEventCard.tileExtent(context),
                crossAxisSpacing: 8,
                mainAxisSpacing: 0,
              ),
              itemCount: events.length,
              itemBuilder: (context, index) {
                final event = events[index];
                return ModernEventCard(
                  key: ValueKey(event.id),
                  event: event,
                  onTap: () => _handleEventTap(context, event),
                );
              },
            ),
          );
        }

        return SliverFixedExtentList.builder(
          itemExtent: ModernEventCard.tileExtent(context),
          itemCount: events.length,
          itemBuilder: (context, index) {
            final event = events[index];
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: ModernEventCard(
                key: ValueKey(event.id),
                event: event,
                onTap: () => _handleEventTap(context, event),
              ),
            );
          },
        );
      },
      loading: () => const ScheduleSkeleton(),
      error: (err, stack) => const SliverToBoxAdapter(child: SizedBox.shrink()),
    );
  }
}

