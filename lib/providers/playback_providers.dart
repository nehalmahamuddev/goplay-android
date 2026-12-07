import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/channel.dart';
import '../services/iptv/iptv_repository.dart';
import '../services/playback/playback_session.dart';
import '../services/playback/stream_resolver.dart';
import 'iptv_providers.dart';

/// Narrow recovery callback type passed across the playback seam so
/// `PlayerScreen` never imports IPTV providers or models directly.
typedef IptvChannelRecoveryCallback = Future<IptvRecoveredChannel?> Function(
  Channel failedChannel,
);

/// Production [StreamResolver] wired to the injected [IptvSourceEngine].
final playbackStreamResolverProvider = Provider<StreamResolver>((ref) {
  final sourceEngine = ref.watch(iptvSourceEngineProvider);
  return DefaultStreamResolver(iptvSourceEngine: sourceEngine);
});

/// Shared [PlaybackSessionCoordinator] backed by [playbackStreamResolverProvider].
final playbackSessionCoordinatorProvider =
    Provider<PlaybackSessionCoordinator>((ref) {
  return PlaybackSessionCoordinator(
    resolver: ref.watch(playbackStreamResolverProvider),
  );
});

/// Recovery seam invoked ONLY for active IPTV Playback Sessions when a stream
/// token or playlist URL expires mid-playback.
final iptvChannelRecoveryProvider =
    Provider<IptvChannelRecoveryCallback>((ref) {
  return (Channel failedChannel) async {
    final repo = ref.read(iptvRepositoryProvider);
    final recovered = await repo.recoverFailedChannel(failedChannel);
    if (recovered != null) {
      await ref.read(iptvPlaylistsProvider.notifier).syncFromRepository();
    }
    return recovered;
  };
});
