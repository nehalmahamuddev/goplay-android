import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../core/theme.dart';
import '../models/event.dart';
import 'playback/playback_session.dart';

/// Convenience launcher delegating Live Event launch prep to [PlaybackSessionCoordinator].
///
/// Launches `PlayerScreen` directly on the first stream server while passing all
/// resolved servers for in-player switching and automatic failover.
class EventStreamLauncher {
  EventStreamLauncher._();

  static const PlaybackSessionCoordinator _coordinator = PlaybackSessionCoordinator();

  /// Resolves event streams and pushes `PlayerScreen` directly on tap.
  static Future<void> launch(BuildContext context, SportEvent event) async {
    final args = _coordinator.buildEventLaunch(event);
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
}
