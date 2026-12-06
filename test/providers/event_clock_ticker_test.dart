import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:goplay/providers/app_providers.dart';
import 'package:goplay/providers/tv_provider.dart';

void main() {
  test('useSurfaceViewProvider defaults to true for Full View hardware compositing', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.read(useSurfaceViewProvider), isTrue);
  });

  test('eventClockTickerProvider pauses while Playback Session is active and emits immediate catch-up tick on exit', () async {
    final container = ProviderContainer(
      overrides: [
        eventClockTickIntervalProvider.overrideWithValue(
          const Duration(milliseconds: 25),
        ),
      ],
    );
    addTearDown(container.dispose);

    var tickCount = 0;
    final sub = container.listen<AsyncValue<DateTime>>(
      eventClockTickerProvider,
      (prev, next) {
        if (next.hasValue) {
          tickCount++;
        }
      },
      fireImmediately: true,
    );
    addTearDown(sub.close);

    // Ticks normally while no player is active.
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(tickCount, greaterThanOrEqualTo(2));

    // Entering playback pauses all ticks immediately with zero extra ticks.
    container.read(isPlayerActiveProvider.notifier).enterPlayer();
    expect(container.read(isPlayerActiveProvider), isTrue);
    final countWhilePaused = tickCount;

    await Future<void>.delayed(const Duration(milliseconds: 90));
    expect(tickCount, countWhilePaused);

    // Overlapping enter/exit ref-counting keeps playback active until the last exits.
    container.read(isPlayerActiveProvider.notifier).enterPlayer();
    container.read(isPlayerActiveProvider.notifier).exitPlayer();
    expect(container.read(isPlayerActiveProvider), isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(tickCount, countWhilePaused);

    // Final exit emits an immediate catch-up tick and resumes periodic ticking.
    container.read(isPlayerActiveProvider.notifier).exitPlayer();
    expect(container.read(isPlayerActiveProvider), isFalse);

    // Microtask flush delivers the immediate catch-up tick before the next 25ms interval.
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(tickCount, greaterThan(countWhilePaused));

    final countAfterCatchUp = tickCount;
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(tickCount, greaterThan(countAfterCatchUp));
  });
}
