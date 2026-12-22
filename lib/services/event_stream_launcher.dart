import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/theme.dart';
import '../models/event.dart';
import '../providers/playback_providers.dart';
import 'playback/playback_session.dart';

/// Convenience launcher delegating Live Event launch prep to [PlaybackSessionCoordinator].
///
/// Launches `PlayerScreen` directly on the first stream server while passing all
/// resolved servers for in-player switching and automatic failover.
class EventStreamLauncher {
  EventStreamLauncher._();

  static const PlaybackSessionCoordinator _fallbackCoordinator =
      PlaybackSessionCoordinator();

  static PlaybackSessionCoordinator _resolveCoordinator(BuildContext context) {
    try {
      return ProviderScope.containerOf(context, listen: false)
          .read(playbackSessionCoordinatorProvider);
    } catch (_) {
      return _fallbackCoordinator;
    }
  }

  /// Resolves event streams and pushes `PlayerScreen` directly on tap.
  static Future<void> launch(
    BuildContext context,
    SportEvent event, {
    PlaybackSessionCoordinator? coordinator,
  }) async {
    final activeCoordinator = coordinator ?? _resolveCoordinator(context);
    final args = activeCoordinator.buildEventLaunch(event);
    if (args == null) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No active streams available yet. Check back closer to kickoff.'),
          backgroundColor: GoPlayTheme.error,
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }

    if (!context.mounted) return;
    await context.push(args.routeLocation, extra: args.toExtra());
  }

  /// Prefetches event streams in background so they're ready when user taps.
  ///
  /// This triggers stream resolution and caching without navigating to player.
  /// Safe to call multiple times - deduplicated by the resolver's internal cache.
  static Future<void> prefetch(
    BuildContext context,
    SportEvent event, {
    PlaybackSessionCoordinator? coordinator,
  }) async {
    final activeCoordinator = coordinator ?? _resolveCoordinator(context);

    // Check if this event type supports background prefetching
    final args = activeCoordinator.buildEventLaunch(event);
    if (args == null || args.sportEvent == null) {
      return; // No streams to prefetch (no links, no inline streams)
    }

    // Fire-and-forget background resolution
    // The resolver caches results (3min TTL in StreamDecryptor, 25s in WorkerAwareStreamResolver)
    unawaited(activeCoordinator.resolveSportEvent(
      const PlaybackSessionState(currentChannelId: ''),
      args.sportEvent!,
    ));
  }
}
