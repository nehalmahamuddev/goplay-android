import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../models/channel.dart';
import '../../providers/playback_providers.dart';
import 'playback_session.dart';

/// Unified IPTV playback entry point: bounds the adjacent channel scope,
/// resolves lazy Stalker / remote ClearKey channels through the injected
/// [PlaybackSessionCoordinator], and navigates into `PlayerScreen` with
/// `isIptvSession: true` so ADR-0001 isolation is strictly enforced.
Future<void> launchIptvChannelPlayback(
  BuildContext context,
  WidgetRef ref, {
  required Channel channel,
  required List<Channel> scopeChannels,
}) async {
  HapticFeedback.selectionClick();
  final coordinator = ref.read(playbackSessionCoordinatorProvider);

  if (PlaybackSessionCoordinator.needsIptvResolution(channel) &&
      context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Connecting to "${channel.name}"...'),
        duration: const Duration(milliseconds: 900),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  final args = await coordinator.prepareIptvLaunch(
    channel,
    scopeChannels: scopeChannels,
  );
  if (!context.mounted) return;

  await context.push(args.routeLocation, extra: args.toExtra());
}
