import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../../core/navigation_coordinator.dart';
import '../../core/theme.dart';
import '../../core/typography.dart';
import '../../providers/app_providers.dart';
import '../../providers/playback_providers.dart';
import '../../providers/tv_provider.dart';
import '../../models/channel.dart';
import '../../models/category.dart';
import '../../models/event.dart';
import '../../models/nav_destination.dart';
import '../../widgets/player/channel_video_player.dart';
import '../../widgets/tv_focus_wrapper.dart';
import '../../widgets/main_bottom_nav_bar.dart';
import '../../services/analytics_service.dart';
import '../../services/playback/playback_session.dart';
import '../../services/tv_service.dart';

// ─── Pre-cached top-level constants — zero per-frame allocations ─

// Top-bar gradient pre-cached — avoids allocation on every fullscreen build
const _kTopBarGradient = BoxDecoration(
  gradient: LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color(0xDC000000), Color(0x78000000), Colors.transparent],
  ),
);

// Avatar decoration
const _kAvatarDeco = BoxDecoration(
  color: Color(0x14FFFFFF),
  shape: BoxShape.circle,
  border: Border.fromBorderSide(
    BorderSide(color: Color(0x1AFFFFFF), width: 1.0),
  ),
);

const _kSectionLabelStyle = TextStyle(
  fontFamily: GoPlayType.family,
  color: GoPlayTheme.darkOnSurfaceVariant,
  fontSize: GoPlayType.sm,
  fontWeight: FontWeight.w700,
  height: GoPlayType.leadingFlat,
  letterSpacing: GoPlayType.trackingWide,
);

const _kTileNameActiveStyle = TextStyle(
  fontFamily: GoPlayType.family,
  height: GoPlayType.leadingSnug,
  color: GoPlayTheme.primary,
  fontSize: GoPlayType.base,
  fontWeight: FontWeight.w700,
  letterSpacing: 0.1,
);
const _kTileNameNormalStyle = TextStyle(
  fontFamily: GoPlayType.family,
  height: GoPlayType.leadingSnug,
  color: GoPlayTheme.darkOnSurface,
  fontSize: GoPlayType.base,
  fontWeight: FontWeight.w600,
  letterSpacing: 0.1,
);

const _kTileMetaActiveStyle = TextStyle(
  fontFamily: GoPlayType.family,
  color: GoPlayTheme.primary,
  fontSize: GoPlayType.xs,
  height: GoPlayType.leadingSnug,
);
const _kTileMetaNormalStyle = TextStyle(
  fontFamily: GoPlayType.family,
  color: GoPlayTheme.darkOnSurfaceMuted,
  fontSize: GoPlayType.xs,
  height: GoPlayType.leadingSnug,
);

// Cached identity matrix — never reallocated
final _kIdentityMatrix = Matrix4.identity();
final _kHoverMatrix = Matrix4.translationValues(0.0, -1.0, 0.0);

/// Adapter seam for rendering the video surface inside [PlayerScreen].
///
/// Production mounts [ChannelVideoPlayer.create]; tests supply a lightweight
/// fake surface to verify layout identity and Full View invariants in-process.
typedef PlayerVideoSurfaceBuilder = Widget Function({
  Key? key,
  required Channel channel,
  VoidCallback? onFullscreenToggle,
  required bool isFullscreen,
  required bool showControls,
  required VoidCallback onTap,
  VoidCallback? onPreviousChannel,
  VoidCallback? onNextChannel,
  VoidCallback? onInteract,
  VoidCallback? onFocusChannelPanel,
  required bool isTvDevice,
  FocusNode? playPauseFocusNode,
  List<Channel>? servers,
  required int activeServerIndex,
  ValueChanged<int>? onServerSelected,
  ValueChanged<int>? onServerFailover,
  required bool isLocked,
  ValueChanged<bool>? onLockChanged,
  Future<Channel?> Function(Channel failedChannel)? onRefreshChannel,
});

/// Owns transient viewport overlay state (controls visibility, screen lock,
/// unlock pill) behind [ValueNotifier]s so taps and auto-hide timers rebuild
/// only leaf overlay widgets instead of the entire [PlayerScreen].
class _ViewportOverlayController {
  final ValueNotifier<bool> controlsVisible = ValueNotifier<bool>(true);
  final ValueNotifier<bool> isLocked = ValueNotifier<bool>(false);
  final ValueNotifier<bool> showUnlockButton = ValueNotifier<bool>(false);

  Timer? _controlsTimer;
  Timer? _unlockButtonTimer;
  bool _disposed = false;

  void startControlsTimer({required bool isTv}) {
    _controlsTimer?.cancel();
    final delay = isTv ? const Duration(seconds: 8) : const Duration(seconds: 4);
    _controlsTimer = Timer(delay, () {
      if (!_disposed) {
        controlsVisible.value = false;
      }
    });
  }

  void cancelControlsTimer() {
    _controlsTimer?.cancel();
  }

  void showControls({required bool isTv, bool autoHide = true}) {
    if (_disposed) return;
    controlsVisible.value = true;
    if (autoHide) {
      startControlsTimer(isTv: isTv);
    } else {
      cancelControlsTimer();
    }
  }

  void hideControls() {
    if (_disposed) return;
    _controlsTimer?.cancel();
    controlsVisible.value = false;
  }

  void onTap({required bool isTv}) {
    if (_disposed) return;
    if (isLocked.value) {
      showUnlockPrompt();
      return;
    }
    final next = !controlsVisible.value;
    controlsVisible.value = next;
    if (next) {
      startControlsTimer(isTv: isTv);
    } else {
      _controlsTimer?.cancel();
    }
  }

  void onInteract({required bool isTv}) {
    if (_disposed) return;
    if (controlsVisible.value && !isLocked.value) {
      startControlsTimer(isTv: isTv);
    }
  }

  void setLocked(bool locked, {required bool isTv}) {
    if (_disposed) return;
    isLocked.value = locked;
    if (locked) {
      _controlsTimer?.cancel();
      controlsVisible.value = false;
    } else {
      _unlockButtonTimer?.cancel();
      showUnlockButton.value = false;
      controlsVisible.value = true;
      startControlsTimer(isTv: isTv);
    }
  }

  void showUnlockPrompt() {
    if (_disposed) return;
    _unlockButtonTimer?.cancel();
    showUnlockButton.value = true;
    _unlockButtonTimer = Timer(const Duration(seconds: 3), () {
      if (!_disposed) {
        showUnlockButton.value = false;
      }
    });
  }

  void unlock({required bool isTv}) {
    if (_disposed) return;
    setLocked(false, isTv: isTv);
    HapticFeedback.mediumImpact();
  }

  void resetForFullscreenExit({required bool isTv}) {
    if (_disposed) return;
    _unlockButtonTimer?.cancel();
    isLocked.value = false;
    showUnlockButton.value = false;
    controlsVisible.value = true;
    startControlsTimer(isTv: isTv);
  }

  void dispose() {
    _disposed = true;
    _controlsTimer?.cancel();
    _unlockButtonTimer?.cancel();
    controlsVisible.dispose();
    isLocked.dispose();
    showUnlockButton.dispose();
  }
}

class PlayerScreen extends ConsumerStatefulWidget {
  final String channelId;

  /// The ordered channel list this player session is scoped to.
  ///
  /// Despite the name this is not only an event's channels — it is "the list
  /// the user came from", and it drives prev/next, the side panel, and the
  /// top-bar chips. An event passes its own channels; the Home rails pass the
  /// rail they were tapped in.
  ///
  /// When null, the player falls back to every channel sharing the current
  /// channel's category. That fallback is right for the category grid and
  /// search, and wrong for any curated list — a caller that renders a specific
  /// set of channels must pass that set here, or the user will be dropped into
  /// the whole category on the first channel switch.
  final List<String>? eventChannels;
  final List<Channel>? dynamicChannels;
  final SportEvent? sportEvent;

  final bool forceFullscreen;
  final int initialServerIndex;
  final bool isIptvSession;
  final PlayerVideoSurfaceBuilder? videoSurfaceBuilder;

  const PlayerScreen({
    super.key,
    required this.channelId,
    this.eventChannels,
    this.dynamicChannels,
    this.sportEvent,
    this.forceFullscreen = false,
    this.initialServerIndex = 0,
    this.isIptvSession = false,
    this.videoSurfaceBuilder,
  });

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen> {
  static const _pipChannel = MethodChannel('com.goplay/pip');
  static const _videoSurfaceKey = ValueKey<String>('player_video_surface');

  late final PlaybackSessionCoordinator _sessionCoordinator;
  late PlaybackSessionState _session;
  late final bool _isSelfContained;
  late final AnalyticsService _analytics;
  late final PlayerActiveNotifier _playerActiveNotifier;
  bool _registeredPlayerActive = false;
  final _ViewportOverlayController _overlay = _ViewportOverlayController();

  String get _currentChannelId => _session.currentChannelId;
  List<Channel> get _currentChannelServers => _session.servers;
  int get _activeServerIndex => _session.activeServerIndex;
  List<Channel> get _resolvedDynamicChannels => _session.resolvedDynamicChannels;
  bool get _isResolvingStream => _session.isResolving;
  bool get _resolutionFailed => _session.resolutionFailed;

  bool _isFullViewMode = false;
  bool get _isFullView => widget.forceFullscreen || _isFullViewMode;
  bool _isExiting = false;
  String? _lastHistoryChannelId;
  String? _requestedEncryptedChannelId;
  bool _isTvDevice = false;

  // Memoized catalog & related channel resolution (avoids O(N) re-scans per build)
  List<Channel>? _memoCatalogSource;
  List<Channel>? _memoDynamicSource;
  List<Channel>? _memoResolvedSource;
  String? _memoPlaceholderId;
  List<Channel> _memoAllChannels = const <Channel>[];

  List<Channel>? _memoRelatedMergedSource;
  List<String>? _memoRelatedEventScope;
  String? _memoRelatedCategory;
  List<Channel> _memoRelatedChannels = const <Channel>[];

  // ── TV Panel Focus Routing ──────────────────────────────────────
  // Dedicated focus scope for the channel-list side panel.
  // When the user presses D-Pad Right from the player, focus shifts here.
  // When the user presses D-Pad Left from the channel list, focus returns to player.
  final FocusScopeNode _channelPanelFocusScope = FocusScopeNode(debugLabel: 'ChannelPanelScope');
  final FocusNode _playPauseFocusNode = FocusNode(debugLabel: 'PlayPauseFocusNode');
  // Exposed to the inner ChannelVideoPlayerNative so it can call
  // _channelPanelFocusScope.requestFocus() when D-Pad Right is pressed.
  bool _channelPanelHasFocus = false;

  void _setPipActive(bool active) {
    unawaited(
      _pipChannel.invokeMethod('setPlayerActive', active).catchError((_) {}),
    );
  }

  void _setWakelock(bool enabled) {
    unawaited(
      (enabled ? WakelockPlus.enable() : WakelockPlus.disable())
          .catchError((_) {}),
    );
  }

  List<Channel> _getAllChannels(List<Channel> catalog, Channel? eventPlaceholder) {
    if (identical(catalog, _memoCatalogSource) &&
        identical(widget.dynamicChannels, _memoDynamicSource) &&
        identical(_resolvedDynamicChannels, _memoResolvedSource) &&
        eventPlaceholder?.id == _memoPlaceholderId) {
      return _memoAllChannels;
    }
    _memoCatalogSource = catalog;
    _memoDynamicSource = widget.dynamicChannels;
    _memoResolvedSource = _resolvedDynamicChannels;
    _memoPlaceholderId = eventPlaceholder?.id;
    _memoAllChannels = PlaybackSessionCoordinator.mergeCatalog(
      catalog: catalog,
      dynamicChannels: widget.dynamicChannels,
      resolvedDynamicChannels: _resolvedDynamicChannels,
      eventPlaceholder: eventPlaceholder,
    );
    return _memoAllChannels;
  }

  List<Channel> _getRelatedChannels(List<Channel> allChannels, String? category) {
    final activeScope = _session.activeEventChannels ?? widget.eventChannels;
    if (identical(allChannels, _memoRelatedMergedSource) &&
        identical(activeScope, _memoRelatedEventScope) &&
        category == _memoRelatedCategory) {
      return _memoRelatedChannels;
    }
    _memoRelatedMergedSource = allChannels;
    _memoRelatedEventScope = activeScope;
    _memoRelatedCategory = category;
    _memoRelatedChannels = PlaybackSessionCoordinator.resolveRelatedFromMerged(
      mergedChannels: allChannels,
      eventChannels: activeScope,
      category: category,
    );
    return _memoRelatedChannels;
  }

  void _handleServerSelected(
    int index,
    List<Channel> effectiveServers, {
    bool isAutoFailover = false,
  }) {
    if (effectiveServers.isEmpty || index < 0 || index >= effectiveServers.length) return;
    if (index == _activeServerIndex && _currentChannelServers.isNotEmpty) return;
    final selected = effectiveServers[index];
    setState(() {
      _session = _session.copyWith(
        servers: _currentChannelServers.isEmpty ? effectiveServers : null,
        activeServerIndex: index,
      );
    });
    // Automatic failover already logs `auto_failover: true` from PlaybackEngine.
    if (!isAutoFailover) {
      _analytics.trackServerSwitch(
        channelId: _currentChannelId,
        channelName: selected.name,
        serverIndex: index,
        serverName: selected.name,
      );
    }
  }

  Future<void> _selectChannel(String id, List<Channel> allChannels) async {
    final candidate = allChannels.cast<Channel?>().firstWhere(
      (c) => c?.id == id,
      orElse: () => null,
    );
    if (candidate != null &&
        PlaybackSessionCoordinator.expandPlayableServers(candidate).isEmpty &&
        (PlaybackSessionCoordinator.needsIptvResolution(candidate) ||
            PlaybackSessionCoordinator.isEncryptedManifestUrl(
              candidate.streamUrl,
            )) &&
        mounted) {
      setState(() => _session = _session.copyWith(isResolving: true));
    }

    final next = await _sessionCoordinator.selectChannel(_session, id, allChannels);
    if (!mounted) return;
    _requestedEncryptedChannelId = null;
    setState(() => _session = next);
    if (!next.resolutionFailed) {
      _overlay.startControlsTimer(isTv: _isTvDevice);
    }
  }

  DateTime? _lastSourceRefreshAt;

  Future<Channel?> _refreshFailedIptvChannel(Channel failedChannel) async {
    if (!widget.isIptvSession) return null;

    final now = DateTime.now();
    // Avoid tight refresh loops when a stream server is genuinely down, while
    // allowing fresh pulls whenever a token/playlist rotated after >10s.
    if (_lastSourceRefreshAt != null &&
        now.difference(_lastSourceRefreshAt!) < const Duration(seconds: 10)) {
      return null;
    }
    _lastSourceRefreshAt = now;

    final recover = ref.read(iptvChannelRecoveryProvider);
    final recovered = await recover(failedChannel);
    if (!mounted || recovered == null) return null;

    setState(() {
      _session = PlaybackSessionCoordinator.applyRefreshedIptvChannel(
        _session,
        failedChannel: failedChannel,
        freshChannel: recovered.channel,
        ownerScope: recovered.updatedScope,
        fallbackEventChannels: widget.eventChannels,
      );
    });
    return recovered.channel;
  }

  Future<void> _resolveSportEvent(SportEvent event) async {
    final next = await _sessionCoordinator.resolveSportEvent(_session, event);
    if (!mounted) return;
    setState(() => _session = next);
    if (!next.resolutionFailed) {
      _overlay.startControlsTimer(isTv: _isTvDevice);
      _startEventStreamsRefreshTimer(event);
    }
  }

  Timer? _eventStreamsRefreshTimer;

  void _startEventStreamsRefreshTimer(SportEvent event) {
    _eventStreamsRefreshTimer?.cancel();
    // Skip periodic polling when the event carries inline streams with no remote refresh path.
    final linksPath = event.links;
    if (linksPath == null || linksPath.isEmpty || linksPath.startsWith('inline://')) {
      return;
    }
    _eventStreamsRefreshTimer = Timer.periodic(
      const Duration(seconds: 20),
      (_) => _refreshSportEventStreams(event),
    );
  }

  Future<void> _refreshSportEventStreams(SportEvent event) async {
    if (!mounted) return;
    final next =
        await _sessionCoordinator.refreshSportEventStreams(_session, event);
    if (!mounted || next == null) return;
    setState(() => _session = next);
  }

  @override
  void initState() {
    super.initState();
    _sessionCoordinator = ref.read(playbackSessionCoordinatorProvider);
    final launchArgs = PlaybackLaunchArgs(
      channelId: widget.channelId,
      eventChannels: widget.eventChannels,
      dynamicChannels: widget.dynamicChannels,
      sportEvent: widget.sportEvent,
      forceFullscreen: widget.forceFullscreen,
      initialServerIndex: widget.initialServerIndex,
      isIptvSession: widget.isIptvSession,
    );
    _isSelfContained = PlaybackSessionCoordinator.isSelfContained(launchArgs);
    _session = _sessionCoordinator.createInitialState(launchArgs);

    // Resolve cached TV mode and analytics synchronously in initState so
    // non-TV Full View launches lock orientation immediately and dispose()
    // never touches `ref` after unmount.
    _isTvDevice = ref.read(isTvModeProvider);
    _analytics = ref.read(analyticsServiceProvider);
    _playerActiveNotifier = ref.read(isPlayerActiveProvider.notifier);
    Future.microtask(() {
      if (mounted && !_registeredPlayerActive) {
        _registeredPlayerActive = true;
        _playerActiveNotifier.enterPlayer();
      }
    });

    if (_session.isResolving && widget.sportEvent != null) {
      _resolveSportEvent(widget.sportEvent!);
    } else if (widget.sportEvent != null) {
      _startEventStreamsRefreshTimer(widget.sportEvent!);
    }
    _overlay.startControlsTimer(isTv: _isTvDevice);

    // Keep screen awake while player is active
    _setWakelock(true);

    if (widget.forceFullscreen) {
      _isFullViewMode = true;
      _applyFullscreenOrientation();
    }

    // Only enable PiP on app minimize when in Full View mode
    _setPipActive(widget.forceFullscreen);
    _pipChannel.setMethodCallHandler((call) async {
      if (call.method == 'onPiPModeChanged') {
        final isInPiP = call.arguments as bool? ?? false;
        if (isInPiP) {
          _overlay.hideControls();
        }
      }
    });
  }

  void _onPlayerTap() => _overlay.onTap(isTv: _isTvDevice);

  void _onPlayerInteract() => _overlay.onInteract(isTv: _isTvDevice);

  /// Coordinated exit sequence: immediately unmounts the native video surface
  /// and overlays to a solid black viewport so the SurfaceView is completely
  /// detached before the route transition begins, then dispatches navigation
  /// once on the following frame.
  void _exitPlayer({VoidCallback? navigate}) {
    if (_isExiting) return;
    final VoidCallback exitAction;
    if (navigate != null) {
      exitAction = navigate;
    } else if (Navigator.of(context).canPop()) {
      exitAction = () => Navigator.of(context).pop();
    } else if (GoRouter.maybeOf(context) != null) {
      exitAction = () => navigateToDestination(context, ref, NavDestination.home);
    } else {
      return;
    }

    _setPipActive(false);
    _overlay.hideControls();
    setState(() {
      _isExiting = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      exitAction();
    });
  }

  void _handleBackAction() {
    if (_isExiting) return;
    if (_overlay.isLocked.value) {
      _overlay.showUnlockPrompt();
      return;
    }
    if (!widget.forceFullscreen && _isFullViewMode) {
      _toggleFullscreen();
      return;
    }
    _exitPlayer();
  }

  void _toggleFullscreen() {
    // Strict Full View sessions (Live Events & IPTV Playlists) never collapse
    // into portrait Catalog panels; Back pops the route directly.
    if (widget.forceFullscreen) return;

    final nextFullView = !_isFullViewMode;
    setState(() {
      _isFullViewMode = nextFullView;
      if (nextFullView) {
        _channelPanelHasFocus = false;
      }
    });

    if (nextFullView) {
      _overlay.showControls(isTv: _isTvDevice);
      _applyFullscreenOrientation();
    } else {
      _overlay.resetForFullscreenExit(isTv: _isTvDevice);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      _safeSetOrientation(DeviceOrientation.values);
    }

    // Toggle PiP mode on minimize — only active in Full View mode
    _setPipActive(nextFullView);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _playPauseFocusNode.requestFocus();
      }
    });
  }

  /// Apply Full View orientation lock — skipped on TV devices (always landscape)
  void _applyFullscreenOrientation() {
    if (!_isTvDevice) {
      _safeSetOrientation([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  /// Wraps setPreferredOrientations in try-catch — some TV dongles/sticks
  /// throw PlatformException when you try to lock orientation.
  void _safeSetOrientation(List<DeviceOrientation> orientations) {
    try {
      SystemChrome.setPreferredOrientations(orientations);
    } catch (_) {
      // Silently ignore on TV devices that don't support orientation changes
    }
  }

  @override
  void dispose() {
    if (_registeredPlayerActive) {
      _registeredPlayerActive = false;
      Future.microtask(_playerActiveNotifier.exitPlayer);
    }
    _overlay.dispose();
    _eventStreamsRefreshTimer?.cancel();
    _channelPanelFocusScope.dispose();
    _playPauseFocusNode.dispose();
    _setPipActive(false);
    _pipChannel.setMethodCallHandler(null);
    // Allow screen to sleep again when leaving the player
    _setWakelock(false);
    _safeSetOrientation(DeviceOrientation.values);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);

    // Stop tracking active channel (cached ref — safe after unmount)
    _analytics.stopWatching();

    super.dispose();
  }

  void _addToHistory(Channel channel) {
    if (_lastHistoryChannelId != channel.id) {
      _lastHistoryChannelId = channel.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          // ADR-0001 isolation: external IPTV Playback Sessions never write
          // into curated Home watch history.
          if (!widget.isIptvSession) {
            ref.read(watchHistoryProvider.notifier).addChannel(channel);
          }
          final ev = widget.sportEvent;
          final eventTitle = ev != null
              ? '${ev.homeTeam.name} vs ${ev.awayTeam.name}'
              : null;
          // Track active channel or live sports event playback
          ref.read(analyticsServiceProvider).startWatching(
                channel.id,
                channel.name,
                categoryName: channel.category,
                eventId: ev?.id,
                eventName: eventTitle,
                sport: ev?.sport,
              );
        }
      });
    }
  }

  /// Screen-level key handler.
  ///
  /// Handles:
  ///  - F key          → toggle Full View (when allowed)
  ///  - Escape / Back  → unlock prompt if locked, exit Full View if non-forced, else pop
  ///
  /// All other keys bubble to the inner ChannelVideoPlayerNative FocusNode.
  KeyEventResult _handlePlayerKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_isExiting) {
      return KeyEventResult.handled;
    }

    final lKey = event.logicalKey;
    final pKey = event.physicalKey;

    // F key → toggle Full View mode
    if (lKey == LogicalKeyboardKey.keyF ||
        pKey == PhysicalKeyboardKey.keyF) {
      if (!widget.forceFullscreen) {
        _toggleFullscreen();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    // Escape / Back → honor screen lock, else exit non-forced Full View, else pop
    if (lKey == LogicalKeyboardKey.goBack ||
        lKey == LogicalKeyboardKey.escape) {
      _handleBackAction();
      return KeyEventResult.handled;
    }

    // Never intercept media/channel/directional keys here when hidden if the
    // channel panel isn't focused — ChannelVideoPlayerNative handles CH+/CH-,
    // media keys, VOD seek, and D-Pad Up/Down zapping cleanly.
    if (!_overlay.controlsVisible.value && !_channelPanelHasFocus) {
      if (lKey == LogicalKeyboardKey.select ||
          lKey == LogicalKeyboardKey.enter ||
          lKey == LogicalKeyboardKey.space ||
          lKey == LogicalKeyboardKey.gameButtonA ||
          lKey == LogicalKeyboardKey.accept ||
          lKey == LogicalKeyboardKey.numpadEnter) {
        _overlay.showControls(isTv: _isTvDevice);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _playPauseFocusNode.requestFocus();
          }
        });
        return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  /// Called by [ChannelVideoPlayerNative] when D-Pad Right is pressed
  /// and the user wants to shift focus to the channel list panel.
  void _focusChannelPanel() {
    if (!_channelPanelHasFocus) {
      _overlay.showControls(isTv: _isTvDevice, autoHide: false);
      setState(() {
        _channelPanelHasFocus = true;
      });
      // Request focus on the side-panel scope
      _channelPanelFocusScope.requestFocus();
    }
  }

  /// Called by the channel panel's FocusScope when it loses focus back to player.
  void _focusPlayer() {
    if (_channelPanelHasFocus) {
      setState(() {
        _channelPanelHasFocus = false;
      });
      _overlay.startControlsTimer(isTv: _isTvDevice);
    }
  }

  Widget _buildViewportBody({
    required BuildContext context,
    required ColorScheme cs,
    required List<Channel> catalogChannels,
    required List<Category>? categories,
    required Size size,
    required EdgeInsets padding,
    required bool isTv,
    required bool isWide,
    required bool isFullView,
    required double responsivePlayerHeight,
  }) {
    final eventPlaceholder = widget.sportEvent != null &&
            !_resolvedDynamicChannels.any((c) => c.id == _currentChannelId)
        ? Channel(
            id: _currentChannelId,
            name: '${widget.sportEvent!.homeTeam.name} vs ${widget.sportEvent!.awayTeam.name}',
            category: widget.sportEvent!.sport.isNotEmpty ? widget.sportEvent!.sport : 'Live Sports',
            streamUrl: '',
            logo: widget.sportEvent!.banner,
            headers: const {},
          )
        : null;

    final allChannels = _getAllChannels(catalogChannels, eventPlaceholder);

    final channel = allChannels.cast<Channel?>().firstWhere(
      (c) => c?.id == _currentChannelId,
      orElse: () => null,
    );

    if (channel == null ||
        (_resolutionFailed &&
            channel.streamUrl.isEmpty &&
            _currentChannelServers.isEmpty)) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.live_tv_rounded, size: 48, color: GoPlayTheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              widget.sportEvent != null
                  ? 'Live feed is not currently active.\nKickoff might not have started yet.'
                  : 'Channel not found',
              textAlign: TextAlign.center,
              style: GoPlayType.body.copyWith(color: GoPlayTheme.darkOnSurface),
            ),
            if (widget.sportEvent != null) ...[
              const SizedBox(height: 16),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: cs.primary,
                  foregroundColor: cs.onPrimary,
                ),
                onPressed: () {
                  setState(() {
                    _session = _session.copyWith(
                      resolutionFailed: false,
                      isResolving: true,
                    );
                  });
                  _resolveSportEvent(widget.sportEvent!);
                },
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Retry Connection'),
              ),
            ],
          ],
        ),
      );
    }

    // Derive playable Stream Servers cleanly without mutating _session inside build().
    final effectiveServers = _currentChannelServers.isNotEmpty
        ? _currentChannelServers
        : PlaybackSessionCoordinator.expandPlayableServers(channel);

    // Auto-resolve encrypted stream asynchronously without mutating _session inside build().
    if (PlaybackSessionCoordinator.isEncryptedManifestUrl(channel.streamUrl) &&
        effectiveServers.isEmpty &&
        !_isResolvingStream &&
        _requestedEncryptedChannelId != channel.id) {
      _requestedEncryptedChannelId = channel.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _currentChannelId == channel.id) {
          _selectChannel(channel.id, allChannels);
        }
      });
    }

    final safeServerIndex = effectiveServers.isNotEmpty
        ? _activeServerIndex.clamp(0, effectiveServers.length - 1)
        : 0;
    final currentPlayChannel = effectiveServers.isNotEmpty
        ? effectiveServers[safeServerIndex]
        : _session.activePlayableChannel(channel);

    _addToHistory(channel);

    // Memoized adjacent channels — computed once per session/catalog change, never per tap.
    final relatedChannels = _getRelatedChannels(allChannels, channel.category);

    final currentIndex = relatedChannels.indexWhere((c) => c.id == channel.id);
    final prevChannel = (currentIndex > 0) ? relatedChannels[currentIndex - 1] : null;
    final nextChannel = (currentIndex != -1 && currentIndex < relatedChannels.length - 1)
        ? relatedChannels[currentIndex + 1]
        : null;

    final onPrev = prevChannel != null
        ? () => _selectChannel(prevChannel.id, allChannels)
        : null;
    final onNext = nextChannel != null
        ? () => _selectChannel(nextChannel.id, allChannels)
        : null;

    final sidePanelWidth = math.min(
      size.width > 1100 ? 380.0 : 320.0,
      size.width * 0.42,
    );

    // Build top bar lazily inside _PlayerViewportSlot only when controls are visible.
    final bool showTopBar = isFullView || isWide;
    Widget buildTopBar(BuildContext context) {
      return _FullscreenTopBar(
        relatedChannels: relatedChannels,
        currentChannelId: channel.id,
        isFullscreen: isFullView,
        onBackPressed: (!isFullView || widget.forceFullscreen)
            ? _exitPlayer
            : _toggleFullscreen,
        onChannelSelected: (id) => _selectChannel(id, allChannels),
        onFocusDown: () => _playPauseFocusNode.requestFocus(),
        onInteract: _onPlayerInteract,
      );
    }

    // Compute section title ONLY when the portrait/side Catalog panel is mounted.
    String sectionTitle = 'SWITCH CHANNEL';
    if (!isFullView &&
        widget.sportEvent == null &&
        channel.category != null &&
        channel.category!.trim().isNotEmpty) {
      final catTrimmed = channel.category!.trim();
      final matchedCategory = categories?.cast<Category?>().firstWhere(
            (c) =>
                c != null &&
                (c.id.toLowerCase() == catTrimmed.toLowerCase() ||
                    c.name.toLowerCase() == catTrimmed.toLowerCase()),
            orElse: () => null,
          );
      final rawName = (matchedCategory?.name.trim().isNotEmpty == true)
          ? matchedCategory!.name.trim()
          : catTrimmed;
      final upper = rawName.toUpperCase();
      sectionTitle = upper.endsWith(' CHANNELS') ? upper : '$upper CHANNELS';
    }

    // INVARIANT TREE ACROSS PORTRAIT, WIDESCREEN SPLIT, AND FULL VIEW:
    // One FocusTraversalGroup + one Stack with two permanent slots:
    //   - index 0: Catalog panel (SizedBox.shrink when in Full View)
    //   - index 1: Pinned Video Viewport (paints above catalog so the portrait
    //              edge-to-edge seekbar thumb and touch target never clip under
    //              scrolled channel cards or sticky server pills)
    // Toggling Full View or rotating only updates the Positioned rect — the
    // native AndroidView / ExoPlayer element never detaches or recreates.
    return FocusTraversalGroup(
      policy: ReadingOrderTraversalPolicy(),
      child: Stack(
        children: [
          // 1. Portrait / Side Catalog Panel — index 0 (replaced with empty box in Full View)
          isFullView
              ? const SizedBox.shrink(
                  key: ValueKey<String>('player_catalog_panel_empty'),
                )
              : Positioned(
                  key: const ValueKey<String>('player_catalog_panel'),
                  top: isWide ? 0 : (padding.top + responsivePlayerHeight),
                  left: isWide ? (size.width - sidePanelWidth) : 0,
                  right: 0,
                  bottom: 0,
                  child: isWide
                      ? FocusScope(
                          node: _channelPanelFocusScope,
                          onFocusChange: (hasFocus) {
                            if (!hasFocus && _channelPanelHasFocus) {
                              _focusPlayer();
                            }
                          },
                          child: Focus(
                            canRequestFocus: false,
                            onKeyEvent: (node, event) {
                              if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
                                  event.logicalKey == LogicalKeyboardKey.arrowLeft) {
                                FocusScope.of(context).previousFocus();
                                _focusPlayer();
                                return KeyEventResult.handled;
                              }
                              return KeyEventResult.ignored;
                            },
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 200),
                              decoration: _channelPanelHasFocus
                                  ? BoxDecoration(
                                      color: cs.surfaceContainerLow,
                                      border: Border(
                                        left: BorderSide(color: cs.primary, width: 1.5),
                                      ),
                                    )
                                  : BoxDecoration(
                                      color: cs.surface,
                                      border: Border(
                                        left: BorderSide(
                                          color: cs.outline.withValues(alpha: 0.2),
                                          width: 0.8,
                                        ),
                                      ),
                                    ),
                              child: SafeArea(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (effectiveServers.length > 1)
                                      _ServerBadgesRow(
                                        servers: effectiveServers,
                                        activeServerIndex: safeServerIndex,
                                        onServerSelected: (idx) =>
                                            _handleServerSelected(idx, effectiveServers),
                                      ),
                                    Expanded(
                                      child: _RelatedChannelsList(
                                        header: _SectionLabel(text: sectionTitle),
                                        relatedChannels: relatedChannels,
                                        currentChannelId: channel.id,
                                        isScrollable: true,
                                        onChannelSelected: (id) async {
                                          await _selectChannel(id, allChannels);
                                          if (isTv) _focusPlayer();
                                        },
                                        panelHasFocus: _channelPanelHasFocus && isTv,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        )
                      : ClipRect(
                          child: SafeArea(
                            top: false,
                            bottom: true,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (effectiveServers.length > 1)
                                  _ServerBadgesRow(
                                    servers: effectiveServers,
                                    activeServerIndex: safeServerIndex,
                                    onServerSelected: (idx) =>
                                        _handleServerSelected(idx, effectiveServers),
                                  ),
                                Expanded(
                                  child: _RelatedChannelsList(
                                    header: _SectionLabel(text: sectionTitle),
                                    relatedChannels: relatedChannels,
                                    currentChannelId: channel.id,
                                    isScrollable: true,
                                    onChannelSelected: (id) =>
                                        _selectChannel(id, allChannels),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                ),

          // 2. Pinned Video Viewport — ALWAYS index 1 with stable key
          Positioned(
            key: const ValueKey<String>('player_video_positioned'),
            top: isFullView ? 0 : (isWide ? 0 : padding.top),
            left: 0,
            right: isFullView ? 0 : (isWide ? sidePanelWidth : 0),
            bottom: (isFullView || isWide) ? 0 : null,
            height: (isFullView || isWide) ? null : responsivePlayerHeight,
            child: _PlayerViewportSlot(
              key: const ValueKey<String>('player_viewport_slot'),
              surfaceKey: _videoSurfaceKey,
              videoSurfaceBuilder: widget.videoSurfaceBuilder ?? ChannelVideoPlayer.create,
              overlay: _overlay,
              isExiting: _isExiting,
              channel: currentPlayChannel,
              servers: effectiveServers.length > 1 ? effectiveServers : null,
              activeServerIndex: safeServerIndex,
              onServerSelected: (idx) => _handleServerSelected(idx, effectiveServers),
              onServerFailover: (idx) => _handleServerSelected(
                idx,
                effectiveServers,
                isAutoFailover: true,
              ),
              isFullscreen: isFullView,
              onTap: _onPlayerTap,
              onFullscreenToggle: widget.forceFullscreen ? null : _toggleFullscreen,
              showBackButton: false,
              onBackPressed: _exitPlayer,
              topBarBuilder: showTopBar ? buildTopBar : null,
              onPreviousChannel: onPrev,
              onNextChannel: onNext,
              onInteract: _onPlayerInteract,
              onFocusChannelPanel: (!isFullView && isWide && isTv) ? _focusChannelPanel : null,
              isTvDevice: isTv,
              playPauseFocusNode: _playPauseFocusNode,
              onUnlock: () => _overlay.unlock(isTv: _isTvDevice),
              onLockChanged: (locked) => _overlay.setLocked(locked, isTv: _isTvDevice),
              onRefreshChannel:
                  widget.isIptvSession ? _refreshFailedIptvChannel : null,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);

    // TV detection via TvScope (native detection + user override + directional mode)
    final isTv = TvScope.isTvOf(context);
    if (!_isTvDevice && isTv) _isTvDevice = true;

    final isLandscape = size.width > size.height;
    final isWide = isTv || isLandscape || size.width >= 600;
    final isFullView = _isFullView;
    final maxPlayerH = size.height * 0.45;
    final responsivePlayerHeight = (size.width * 9 / 16)
        .clamp(maxPlayerH < 180.0 ? maxPlayerH : 180.0, maxPlayerH);

    // Self-contained Playback Sessions (inline/encrypted Live Events and IPTV
    // Playlists) never subscribe to global Catalog providers.
    final AsyncValue<List<Channel>>? channelsAsync =
        _isSelfContained ? null : ref.watch(channelsProvider);
    final List<Category>? categories = (_isSelfContained || isFullView)
        ? null
        : ref.watch(categoriesProvider).asData?.value;

    final Widget bodyContent = channelsAsync == null
        ? _buildViewportBody(
            context: context,
            cs: cs,
            catalogChannels: const <Channel>[],
            categories: null,
            size: size,
            padding: padding,
            isTv: isTv,
            isWide: isWide,
            isFullView: isFullView,
            responsivePlayerHeight: responsivePlayerHeight,
          )
        : channelsAsync.when(
            data: (channels) => _buildViewportBody(
              context: context,
              cs: cs,
              catalogChannels: channels,
              categories: categories,
              size: size,
              padding: padding,
              isTv: isTv,
              isWide: isWide,
              isFullView: isFullView,
              responsivePlayerHeight: responsivePlayerHeight,
            ),
            loading: () => _isExiting
                ? const SizedBox.shrink()
                : Center(
                    child: CircularProgressIndicator(
                      color: cs.primary,
                      strokeWidth: 2,
                    ),
                  ),
            error: (e, s) => Center(
              child: Text(
                'Error: $e',
                style: GoPlayType.body.copyWith(color: GoPlayTheme.error),
              ),
            ),
          );

    return PopScope(
      // Always intercept Back so leaving PlayerScreen unmounts the native
      // SurfaceView before the route fade begins, while still honoring screen
      // lock and non-forced Full View collapse first.
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleBackAction();
      },
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: _handlePlayerKeyEvent,
        child: Scaffold(
          backgroundColor: isFullView ? Colors.black : cs.surface,
          bottomNavigationBar: (!isWide && !isFullView)
              ? MainBottomNavBar(
                  currentIndex: 2,
                  onDestinationTap: (dest) => _exitPlayer(
                    navigate: () => navigateToDestination(context, ref, dest),
                  ),
                  onTap: (targetIndex) {
                    final match = NavDestination.values.firstWhere(
                      (d) => d.branchIndex == targetIndex,
                      orElse: () => NavDestination.home,
                    );
                    _exitPlayer(
                      navigate: () => navigateToDestination(context, ref, match),
                    );
                  },
                )
              : null,
          body: DecoratedBox(
            decoration: BoxDecoration(color: isFullView ? Colors.black : cs.surface),
            child: bodyContent,
          ),
        ),
      ),
    );
  }
}

// ─── Pinned Video Viewport Slot (isolated repaints & reactive overlays) ──

class _PlayerViewportSlot extends StatelessWidget {
  final Key surfaceKey;
  final PlayerVideoSurfaceBuilder videoSurfaceBuilder;
  final _ViewportOverlayController overlay;
  final bool isExiting;
  final Channel channel;
  final List<Channel>? servers;
  final int activeServerIndex;
  final ValueChanged<int>? onServerSelected;
  final ValueChanged<int>? onServerFailover;
  final bool isFullscreen;
  final VoidCallback onTap;
  final VoidCallback? onFullscreenToggle;
  final bool showBackButton;
  final VoidCallback onBackPressed;
  final WidgetBuilder? topBarBuilder;
  final VoidCallback? onPreviousChannel;
  final VoidCallback? onNextChannel;
  final VoidCallback? onInteract;
  final VoidCallback? onFocusChannelPanel;
  final bool isTvDevice;
  final FocusNode? playPauseFocusNode;
  final VoidCallback? onUnlock;
  final ValueChanged<bool>? onLockChanged;
  final Future<Channel?> Function(Channel failedChannel)? onRefreshChannel;

  const _PlayerViewportSlot({
    super.key,
    required this.surfaceKey,
    required this.videoSurfaceBuilder,
    required this.overlay,
    this.isExiting = false,
    required this.channel,
    this.servers,
    this.activeServerIndex = 0,
    this.onServerSelected,
    this.onServerFailover,
    required this.isFullscreen,
    required this.onTap,
    this.onFullscreenToggle,
    this.showBackButton = false,
    required this.onBackPressed,
    this.topBarBuilder,
    this.onPreviousChannel,
    this.onNextChannel,
    this.onInteract,
    this.onFocusChannelPanel,
    this.isTvDevice = false,
    this.playPauseFocusNode,
    this.onUnlock,
    this.onLockChanged,
    this.onRefreshChannel,
  });

  @override
  Widget build(BuildContext context) {
    if (isExiting) {
      return const SizedBox.expand(
        child: ColoredBox(color: Colors.black),
      );
    }

    final controlsAndLock = Listenable.merge([
      overlay.controlsVisible,
      overlay.isLocked,
    ]);

    return SizedBox.expand(
      child: ColoredBox(
        color: Colors.black,
        child: Stack(
          children: [
            // Video — isolated from overlay repaints; listens only to leaf overlay notifiers
            RepaintBoundary(
              child: ListenableBuilder(
                listenable: controlsAndLock,
                builder: (context, _) {
                  final isLocked = overlay.isLocked.value;
                  final controlsVisible = overlay.controlsVisible.value;
                  return videoSurfaceBuilder(
                    key: surfaceKey,
                    channel: channel,
                    isFullscreen: isFullscreen,
                    onFullscreenToggle: onFullscreenToggle,
                    showControls: isLocked ? false : controlsVisible,
                    onTap: onTap,
                    onPreviousChannel: onPreviousChannel,
                    onNextChannel: onNextChannel,
                    onInteract: onInteract,
                    onFocusChannelPanel: onFocusChannelPanel,
                    isTvDevice: isTvDevice,
                    playPauseFocusNode: playPauseFocusNode,
                    servers: servers,
                    activeServerIndex: activeServerIndex,
                    onServerSelected: onServerSelected,
                    onServerFailover: onServerFailover,
                    isLocked: isLocked,
                    onLockChanged: onLockChanged,
                    onRefreshChannel: onRefreshChannel,
                  );
                },
              ),
            ),

            // Screen lock tap catcher — mounted only while locked
            ValueListenableBuilder<bool>(
              valueListenable: overlay.isLocked,
              builder: (context, isLocked, _) {
                if (!isLocked) return const SizedBox.shrink();
                return Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onTap,
                    child: const ColoredBox(color: Colors.transparent),
                  ),
                );
              },
            ),

            // Floating Unlock Pill — mounted only while unlock prompt is active
            ValueListenableBuilder<bool>(
              valueListenable: overlay.showUnlockButton,
              builder: (context, showUnlock, _) {
                if (!showUnlock || onUnlock == null) {
                  return const SizedBox.shrink();
                }
                return Positioned(
                  bottom: isFullscreen ? 50 : 24,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(begin: 0.0, end: 1.0),
                      duration: const Duration(milliseconds: 200),
                      curve: Curves.easeOutCubic,
                      builder: (context, value, child) {
                        return Opacity(
                          opacity: value,
                          child: Transform.scale(
                            scale: 0.92 + (0.08 * value),
                            child: child,
                          ),
                        );
                      },
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: onUnlock,
                          borderRadius: BorderRadius.circular(30),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                            decoration: BoxDecoration(
                              color: const Color(0xEE141418),
                              borderRadius: BorderRadius.circular(30),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.lock_open_rounded,
                                  color: Theme.of(context).colorScheme.primary,
                                  size: 19,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  'Tap to unlock',
                                  style: TextStyle(
                                    fontFamily: GoPlayType.family,
                                    color: Colors.white,
                                    fontSize: GoPlayType.sm,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),

            // Portrait Back Button — mounted lazily only when controls are visible
            if (showBackButton && topBarBuilder == null)
              ListenableBuilder(
                listenable: controlsAndLock,
                builder: (context, _) {
                  if (!overlay.controlsVisible.value || overlay.isLocked.value) {
                    return const SizedBox.shrink();
                  }
                  return Positioned(
                    top: 16,
                    left: 16,
                    child: _BackButton(onPressed: onBackPressed),
                  );
                },
              ),

            // Full View / Widescreen Top Bar — mounted lazily ONLY when controls are visible
            if (topBarBuilder != null)
              ListenableBuilder(
                listenable: controlsAndLock,
                builder: (context, _) {
                  if (!overlay.controlsVisible.value || overlay.isLocked.value) {
                    return const SizedBox.shrink();
                  }
                  return Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: topBarBuilder!(context),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}

// ─── Back Button (premium glass design) ─────────────────────────

class _BackButton extends StatelessWidget {
  final VoidCallback onPressed;
  const _BackButton({required this.onPressed});

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: onPressed,
      icon: const Icon(
        Icons.arrow_back_rounded,
        color: Colors.white,
      ),
      iconSize: 24,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(),
    );
  }
}

// ─── Stream Server Filter Chips (Matches Homepage Today's Matches category chips) ──

class _ServerBadgesRow extends StatelessWidget {
  final List<Channel> servers;
  final int activeServerIndex;
  final ValueChanged<int> onServerSelected;

  const _ServerBadgesRow({
    required this.servers,
    required this.activeServerIndex,
    required this.onServerSelected,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(
          bottom: BorderSide(
            color: cs.outline.withValues(alpha: 0.12),
            width: 0.8,
          ),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.only(top: 14, bottom: 10),
        child: SizedBox(
          height: 32,
          child: ListView.separated(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            itemCount: servers.length,
            separatorBuilder: (_, _) => const SizedBox(width: 8),
            itemBuilder: (context, index) {
              final s = servers[index];
              final isSelected = index == activeServerIndex;
              final name = s.name.isNotEmpty ? s.name : 'Server ${index + 1}';

              return TvFocusable(
                borderRadius: BorderRadius.circular(999),
                onTap: () {
                  HapticFeedback.lightImpact();
                  onServerSelected(index);
                },
                child: GestureDetector(
                  onTap: () {
                    HapticFeedback.lightImpact();
                    onServerSelected(index);
                  },
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 150),
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                    decoration: BoxDecoration(
                      color: isSelected
                          ? cs.primary
                          : cs.surfaceContainerHighest.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: isSelected
                            ? cs.primary
                            : cs.outline.withValues(alpha: 0.14),
                        width: 1,
                      ),
                    ),
                    child: Center(
                      child: Text(
                        name,
                        style: TextStyle(
                          fontFamily: GoPlayType.family,
                          color: isSelected ? cs.onPrimary : cs.onSurfaceVariant,
                          fontSize: GoPlayType.sm,
                          fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                          height: GoPlayType.leadingSnug,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

// ─── Section Label ──────────────────────────────────────────────

class _SectionLabel extends StatelessWidget {
  final String text;
  const _SectionLabel({required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
      child: Text(text, style: _kSectionLabelStyle),
    );
  }
}

// ─── Channel Avatar (lightweight) ───────────────────────────────

class _ChannelAvatar extends StatelessWidget {
  final String name;
  final String? logo;
  final double size;
  const _ChannelAvatar({required this.name, this.logo, this.size = 40});

  @override
  Widget build(BuildContext context) {
    final initials = name.substring(0, name.length >= 2 ? 2 : 1).toUpperCase();
    return SizedBox(
      width: size,
      height: size,
      child: DecoratedBox(
        decoration: _kAvatarDeco,
        child: logo != null && logo!.isNotEmpty
            ? CachedNetworkImage(
                imageUrl: logo!,
                fit: BoxFit.cover,
                width: size,
                height: size,
                memCacheWidth: (size * 2).toInt(),
                memCacheHeight: (size * 2).toInt(),
                fadeInDuration: const Duration(milliseconds: 150),
                imageBuilder: (context, imageProvider) => Container(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    image: DecorationImage(
                      image: imageProvider,
                      fit: BoxFit.cover,
                    ),
                  ),
                ),
                placeholder: (context, url) => Center(
                  child: Text(
                    initials,
                    style: GoPlayType.inter(
                      color: GoPlayTheme.darkOnSurfaceVariant,
                      fontSize: size * 0.28,
                      fontWeight: FontWeight.w800,
                      height: GoPlayType.leadingFlat,
                    ),
                  ),
                ),
                errorWidget: (context, url, err) => Center(
                  child: Text(
                    initials,
                    style: GoPlayType.inter(
                      color: GoPlayTheme.darkOnSurfaceVariant,
                      fontSize: size * 0.28,
                      fontWeight: FontWeight.w800,
                      height: GoPlayType.leadingFlat,
                    ),
                  ),
                ),
              )
            : Center(
                child: Text(
                  initials,
                  style: GoPlayType.inter(
                    color: GoPlayTheme.darkOnSurfaceVariant,
                    fontSize: size * 0.28,
                    fontWeight: FontWeight.w800,
                    height: GoPlayType.leadingFlat,
                  ),
                ),
              ),
      ),
    );
  }
}

class _RelatedChannelsList extends StatefulWidget {
  final Widget? header;
  final List<Channel> relatedChannels;
  final String currentChannelId;
  final bool isScrollable;
  final Function(String) onChannelSelected;
  /// When true (TV + panel has focus), the current playing or last-focused channel item gets autofocus
  final bool panelHasFocus;

  const _RelatedChannelsList({
    this.header,
    required this.relatedChannels,
    required this.currentChannelId,
    required this.isScrollable,
    required this.onChannelSelected,
    this.panelHasFocus = false,
  });

  @override
  State<_RelatedChannelsList> createState() => _RelatedChannelsListState();
}

class _RelatedChannelsListState extends State<_RelatedChannelsList> {
  String? _lastFocusedChannelId;

  @override
  Widget build(BuildContext context) {
    final related = widget.relatedChannels;

    if (related.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(20),
        child: Center(
          child: Text(
            'No other channels in this category',
            textAlign: TextAlign.center,
            style: GoPlayType.body.copyWith(color: GoPlayTheme.darkOnSurfaceMuted),
          ),
        ),
      );
    }

    // Target last focused channel if available; fallback to currently playing channel
    final targetId = _lastFocusedChannelId ?? widget.currentChannelId;
    int targetIdx = related.indexWhere((c) => c.id == targetId);
    if (targetIdx == -1) {
      targetIdx = related.indexWhere((c) => c.id == widget.currentChannelId);
    }
    if (targetIdx == -1) targetIdx = 0;

    final autoFocusIdx = widget.panelHasFocus ? targetIdx : -1;

    if (widget.isScrollable) {
      final hasHeader = widget.header != null;
      return ListView.builder(
        padding: const EdgeInsets.only(bottom: 20),
        itemCount: related.length + (hasHeader ? 1 : 0),
        physics: const BouncingScrollPhysics(),
        itemBuilder: (context, index) {
          if (hasHeader && index == 0) {
            return widget.header!;
          }
          final itemIndex = hasHeader ? index - 1 : index;
          final ch = related[itemIndex];
          final isCurrent = ch.id == widget.currentChannelId;
          return _ChannelTile(
            key: ValueKey(ch.id),
            channel: ch,
            isCurrent: isCurrent,
            autoFocus: itemIndex == autoFocusIdx,
            onFocused: () {
              _lastFocusedChannelId = ch.id;
            },
            onTap: () => widget.onChannelSelected(ch.id),
          );
        },
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.header != null) widget.header!,
        for (final ch in related)
          _ChannelTile(
            channel: ch,
            isCurrent: ch.id == widget.currentChannelId,
            onTap: () => widget.onChannelSelected(ch.id),
          ),
      ],
    );
  }
}

// ─── Channel Tile (interactive hover & stateful animation) ──────

class _ChannelTile extends StatefulWidget {
  final Channel channel;
  final bool isCurrent;
  final VoidCallback onTap;
  final bool autoFocus;
  final VoidCallback? onFocused;

  const _ChannelTile({
    super.key,
    required this.channel,
    required this.isCurrent,
    required this.onTap,
    this.autoFocus = false,
    this.onFocused,
  });

  @override
  State<_ChannelTile> createState() => _ChannelTileState();
}

class _ChannelTileState extends State<_ChannelTile> {
  bool _isHovered = false;
  late final FocusNode _tileFocusNode;

  @override
  void initState() {
    super.initState();
    _tileFocusNode = FocusNode(debugLabel: 'TileFocus-${widget.channel.name}');
    _tileFocusNode.addListener(_onFocusChange);
    if (widget.autoFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _tileFocusNode.requestFocus();
      });
    }
  }

  void _onFocusChange() {
    if (_tileFocusNode.hasFocus) {
      widget.onFocused?.call();
    }
  }

  @override
  void didUpdateWidget(_ChannelTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.autoFocus && !oldWidget.autoFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _tileFocusNode.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _tileFocusNode.removeListener(_onFocusChange);
    _tileFocusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final channel = widget.channel;
    final isCurrent = widget.isCurrent;

    final normalDeco = BoxDecoration(
      color: cs.surfaceContainer,
      borderRadius: const BorderRadius.all(Radius.circular(16)),
    );
    final activeDeco = BoxDecoration(
      color: cs.surfaceContainerHigh,
      borderRadius: const BorderRadius.all(Radius.circular(16)),
      border: Border.fromBorderSide(
        BorderSide(color: cs.primary, width: 1.0),
      ),
      boxShadow: [
        BoxShadow(color: cs.primary.withValues(alpha: 0.2), blurRadius: 8, offset: const Offset(0, 2)),
      ],
    );
    final hoveredDeco = BoxDecoration(
      color: cs.surfaceContainerHigh,
      borderRadius: const BorderRadius.all(Radius.circular(16)),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: TvFocusable(
        focusNode: _tileFocusNode,
        borderRadius: BorderRadius.circular(16),
        autoFocus: widget.autoFocus,
        onTap: widget.onTap,
        child: MouseRegion(
          onEnter: (_) => setState(() => _isHovered = true),
          onExit: (_) => setState(() => _isHovered = false),
          cursor: isCurrent ? SystemMouseCursors.basic : SystemMouseCursors.click,
          child: GestureDetector(
            onTap: isCurrent ? null : widget.onTap,
            child: AnimatedContainer(
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeInOut,
            transform: _isHovered && !isCurrent
                ? _kHoverMatrix
                : _kIdentityMatrix,
            decoration: isCurrent
                ? activeDeco
                : (_isHovered ? hoveredDeco : normalDeco),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  _ChannelAvatar(
                    name: channel.displayName,
                    logo: channel.logo,
                    size: 38,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                channel.displayName,
                                style: isCurrent
                                    ? _kTileNameActiveStyle.copyWith(color: cs.primary)
                                    : _kTileNameNormalStyle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          [
                            channel.quality,
                            channel.category,
                            channel.country,
                          ].where((s) => s != null && s.isNotEmpty).join(' · '),
                          style: isCurrent
                              ? _kTileMetaActiveStyle.copyWith(color: cs.primary)
                              : _kTileMetaNormalStyle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (isCurrent)
                    _buildPlayingTag(cs)
                  else if (channel.isLive)
                    const _LiveDot(),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
    );
  }

  Widget _buildPlayingTag(ColorScheme cs) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.15),
        borderRadius: const BorderRadius.all(Radius.circular(12)),
        border: Border.all(color: cs.primary.withValues(alpha: 0.35), width: 0.8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        child: Text(
          'PLAYING',
          style: TextStyle(
            fontFamily: GoPlayType.family,
            color: cs.primary,
            fontSize: GoPlayType.xs,
            fontWeight: FontWeight.w800,
            height: GoPlayType.leadingFlat,
            letterSpacing: GoPlayType.trackingMeta,
          ),
        ),
      ),
    );
  }
}

class _LiveDot extends StatelessWidget {
  const _LiveDot();
  @override
  Widget build(BuildContext context) {
    return const SizedBox(
      width: 6,
      height: 6,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: GoPlayTheme.liveBadge,
          shape: BoxShape.circle,
        ),
      ),
    );
  }
}

// ─── Full View Top Bar ──────────────────────────────────────────

class _FullscreenTopBar extends StatelessWidget {
  final List<Channel> relatedChannels;
  final String currentChannelId;
  final VoidCallback onBackPressed;
  final Function(String) onChannelSelected;
  final bool isFullscreen;
  /// Called when D-Pad Down is pressed in the top bar, allowing the parent
  /// to move focus explicitly to the center player controls.
  final VoidCallback? onFocusDown;
  final VoidCallback? onInteract;

  const _FullscreenTopBar({
    required this.relatedChannels,
    required this.currentChannelId,
    required this.onBackPressed,
    required this.onChannelSelected,
    this.isFullscreen = true,
    this.onFocusDown,
    this.onInteract,
  });

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final padding = MediaQuery.paddingOf(context);
    final bool isCompact = width < 580;
    final double iconSize = isFullscreen ? (isCompact ? 22.0 : 28.0) : 24.0;
    final double leftInset = isFullscreen ? math.max(16.0, padding.left) : 8.0;
    final double rightInset = isFullscreen ? math.max(16.0, padding.right) : 8.0;

    final bar = DecoratedBox(
      decoration: _kTopBarGradient,
      child: SafeArea(
        top: isFullscreen,
        bottom: false,
        left: false,
        right: false,
        child: Padding(
          padding: EdgeInsets.only(
            top: isFullscreen ? 8.0 : 4.0,
            bottom: isFullscreen ? 6.0 : 4.0,
            left: leftInset,
            right: rightInset,
          ),
          child: SizedBox(
            height: isFullscreen ? 56 : 42,
            child: Row(
              children: [
                // 1. Back button (meets 48dp minimum touch target with standardized icon size)
                TvFocusable(
                  isCircle: true,
                  onTap: onBackPressed,
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: Center(
                      child: Icon(
                        Icons.arrow_back_rounded,
                        color: Colors.white,
                        size: iconSize,
                      ),
                    ),
                  ),
                ),

                const SizedBox(width: 12),

                // 2. Horizontal Channels list (uses memoized list — zero re-computation)
                Expanded(
                  child: relatedChannels.isEmpty
                      ? const SizedBox.shrink()
                      : ListView.builder(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.only(right: 8),
                          physics: const BouncingScrollPhysics(),
                          itemCount: relatedChannels.length,
                          itemBuilder: (context, index) {
                            final ch = relatedChannels[index];
                            final isCurrent = ch.id == currentChannelId;
                            return _ServerChip(
                              label: ch.displayName,
                              isCurrent: isCurrent,
                              onTap: () => onChannelSelected(ch.id),
                              onFocusDown: onFocusDown,
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (onFocusDown == null) return bar;

    // Wrap bar in a Focus that intercepts D-Pad Down → move focus to
    // center controls explicitly, bypassing any Stack-traversal ambiguity.
    return Focus(
      canRequestFocus: false,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent || event is KeyRepeatEvent) {
          onInteract?.call();
          final key = event.logicalKey;
          if (key == LogicalKeyboardKey.arrowDown) {
            onFocusDown!();
            return KeyEventResult.handled;
          }
          if (key == LogicalKeyboardKey.arrowUp) {
            // Prevent focus loss when pressing Up on top-most row!
            return KeyEventResult.handled;
          }
        }
        return KeyEventResult.ignored;
      },
      child: bar,
    );
  }
}

class _ServerChip extends StatefulWidget {
  final String label;
  final bool isCurrent;
  final VoidCallback onTap;
  /// Optional: called when D-Pad Down is pressed while this chip is focused.
  final VoidCallback? onFocusDown;

  const _ServerChip({
    required this.label,
    required this.isCurrent,
    required this.onTap,
    this.onFocusDown,
  });

  @override
  State<_ServerChip> createState() => _ServerChipState();
}

class _ServerChipState extends State<_ServerChip> {
  bool _isPressed = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final activeDeco = BoxDecoration(
      color: cs.primary,
      borderRadius: const BorderRadius.all(Radius.circular(20)),
    );
    final inactiveDeco = BoxDecoration(
      color: Colors.white.withValues(alpha: 0.18),
      borderRadius: const BorderRadius.all(Radius.circular(20)),
    );

    final activeStyle = TextStyle(
      fontFamily: GoPlayType.family,
      height: GoPlayType.leadingSnug,
      color: cs.onPrimary,
      fontSize: GoPlayType.sm,
      fontWeight: FontWeight.w700,
      letterSpacing: 0.1,
    );
    final inactiveStyle = const TextStyle(
      fontFamily: GoPlayType.family,
      height: GoPlayType.leadingSnug,
      color: Colors.white,
      fontSize: GoPlayType.sm,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.1,
    );

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5),
        child: TvFocusable(
          borderRadius: BorderRadius.circular(20),
          onTap: widget.isCurrent ? null : widget.onTap,
          child: GestureDetector(
            onTapDown: (_) => setState(() => _isPressed = true),
            onTapUp: (_) => setState(() => _isPressed = false),
            onTapCancel: () => setState(() => _isPressed = false),
            onTap: widget.isCurrent ? null : widget.onTap,
            child: AnimatedScale(
              scale: _isPressed ? 0.95 : 1.0,
              duration: const Duration(milliseconds: 100),
              curve: Curves.easeOut,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeInOut,
                decoration: widget.isCurrent ? activeDeco : inactiveDeco,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                  child: Text(
                    widget.label,
                    style: widget.isCurrent ? activeStyle : inactiveStyle,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
