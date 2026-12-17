import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants.dart';
import '../../core/theme.dart';
import '../../core/typography.dart';
import '../../models/app_theme_options.dart';
import '../../models/channel.dart';
import '../../models/iptv_playlist.dart';
import '../../providers/iptv_providers.dart';
import '../../providers/theme_provider.dart';
import '../../services/iptv/iptv_source_engine.dart';
import '../../services/playback/iptv_playback_launcher.dart';
import '../../widgets/tv_focus_wrapper.dart';
import '../../widgets/tv_modal.dart';
import 'widgets/iptv_add_menu_sheet.dart';
import 'widgets/iptv_animated_background.dart';
import 'widgets/iptv_category_sheets.dart';
import 'widgets/iptv_home_dialogs.dart';
import 'widgets/iptv_playlist_card.dart';
import 'widgets/iptv_svg_icon.dart';

/// Full IPTV Home Screen replicating the source APK's exact `fragment_playlist`
/// (`res/AT.xml`): compact header with working APK tools, clickable Telegram
/// banner, multi-select mode with batch delete/export, cross-playlist channel
/// search, sort options, EPG TV guide hub, and squircle `+` FAB.
class IptvScreen extends ConsumerStatefulWidget {
  const IptvScreen({super.key});

  @override
  ConsumerState<IptvScreen> createState() => _IptvScreenState();
}

class _IptvScreenState extends ConsumerState<IptvScreen> {
  static const double _kScrollCacheExtent = 900.0;
  static const double _kCardVerticalGap = 10.0;
  static const ScrollPhysics _kScrollPhysics = AlwaysScrollableScrollPhysics(
    parent: ClampingScrollPhysics(),
  );
  static const Widget _kPlaylistPrototype = _PlaylistCardPrototype();
  static const Widget _kChannelHitPrototype = _ChannelSearchHitPrototype();

  /// Responsive horizontal page gutter following a 4dp/8dp Material spatial grid:
  /// - Compact phones (< 600dp): 12dp so full-width cards maximize content area
  /// - Medium tablets (600–839dp): 16dp
  /// - Expanded / TV (>= 840dp): 24dp
  static double _horizontalMarginFor(double viewportWidth) {
    if (viewportWidth >= 840) return 24.0;
    if (viewportWidth >= 600) return 16.0;
    return 12.0;
  }

  final _searchController = TextEditingController();
  bool _isSearching = false;
  String _filterQuery = '';
  bool _isSelectionMode = false;
  final Set<String> _selectedIds = {};

  // Debounced lazy cross-playlist channel search state
  Timer? _searchDebounce;
  int _searchGeneration = 0;
  bool _isSearchingChannels = false;
  List<({IptvPlaylist playlist, Channel channel})> _channelHits = const [];

  // Memoized Home playlist filter cache (avoids per-build list/string work)
  List<IptvPlaylistSummary>? _lastSourceSummaries;
  String _lastFilterQuery = '';
  List<IptvPlaylistSummary> _cachedFilteredSummaries = const [];

  // Async background image existence check (avoids synchronous existsSync in build)
  String? _checkedBgPath;
  bool _bgImageExists = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(iptvPlaylistsProvider.notifier).syncStalePlaylists();
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged(String raw) {
    final normalized = raw.trim().toLowerCase();
    // distinctUntilChanged: ignore trailing whitespace or unchanged normalized queries
    if (normalized == _filterQuery) return;

    _searchDebounce?.cancel();
    final gen = ++_searchGeneration;
    final shouldSearchChannels = normalized.length >= 2;

    setState(() {
      _filterQuery = normalized;
      if (!shouldSearchChannels) {
        _channelHits = const [];
        _isSearchingChannels = false;
      } else {
        _isSearchingChannels = true;
      }
    });

    if (!shouldSearchChannels) return;

    _searchDebounce = Timer(const Duration(milliseconds: 300), () async {
      final hits = await ref
          .read(iptvRepositoryProvider)
          .searchChannelsAcrossPlaylists(normalized, limit: 60);
      if (!mounted || gen != _searchGeneration) return;
      setState(() {
        _channelHits = hits;
        _isSearchingChannels = false;
      });
    });
  }

  void _clearSearch({bool closeBar = false}) {
    _searchDebounce?.cancel();
    _searchGeneration++;
    _searchController.clear();
    setState(() {
      if (closeBar) _isSearching = false;
      _filterQuery = '';
      _channelHits = const [];
      _isSearchingChannels = false;
    });
  }

  List<IptvPlaylistSummary> _filterSummaries(
    List<IptvPlaylistSummary> summaries,
  ) {
    if (_filterQuery.isEmpty) return summaries;
    if (identical(summaries, _lastSourceSummaries) &&
        _filterQuery == _lastFilterQuery) {
      return _cachedFilteredSummaries;
    }
    final filtered = summaries
        .where((s) => s.searchIndex.contains(_filterQuery))
        .toList(growable: false);
    _lastSourceSummaries = summaries;
    _lastFilterQuery = _filterQuery;
    _cachedFilteredSummaries = filtered;
    return filtered;
  }

  void _ensureBgImageChecked(String? path) {
    if (path == _checkedBgPath) return;
    _checkedBgPath = path;
    if (path == null || path.trim().isEmpty) {
      _bgImageExists = false;
      return;
    }
    File(path).exists().then((exists) {
      if (!mounted || _checkedBgPath != path) return;
      if (_bgImageExists != exists) {
        setState(() => _bgImageExists = exists);
      }
    }).catchError((_) {
      if (mounted && _checkedBgPath == path && _bgImageExists) {
        setState(() => _bgImageExists = false);
      }
    });
  }

  Future<void> _playSearchHit(
    BuildContext context,
    IptvPlaylist playlist,
    Channel channel,
  ) async {
    if (isXtreamSeriesChannel(channel)) {
      await IptvSeriesEpisodesSheet.show(
        context,
        playlist: playlist,
        seriesChannel: channel,
      );
      return;
    }
    final scope = await ref.read(iptvRepositoryProvider).getChannels(playlist.id);
    if (!context.mounted) return;
    await launchIptvChannelPlayback(
      context,
      ref,
      channel: channel,
      scopeChannels: scope.isNotEmpty ? scope : [channel],
    );
  }

  Future<void> _openTelegramBanner(BuildContext context) async {
    HapticFeedback.lightImpact();
    await launchUrlWithTvFallback(
      context,
      AppConstants.telegramCommunityUrl,
      title: 'GoPlay Community',
      description:
          'Thank you for your support! Join our Telegram channel for updates, M3U/DRM tips, and new features.',
    );
  }

  void _toggleSelectionMode() {
    HapticFeedback.selectionClick();
    setState(() {
      _isSelectionMode = !_isSelectionMode;
      _selectedIds.clear();
    });
  }

  void _enterSelectionModeWith(String playlistId) {
    HapticFeedback.mediumImpact();
    setState(() {
      _isSelectionMode = true;
      _selectedIds
        ..clear()
        ..add(playlistId);
    });
  }

  void _toggleItemSelection(String id) {
    HapticFeedback.selectionClick();
    setState(() {
      if (!_selectedIds.add(id)) {
        _selectedIds.remove(id);
      }
    });
  }

  Future<void> _deleteSelectedPlaylists(BuildContext context) async {
    if (_selectedIds.isEmpty) return;
    final count = _selectedIds.length;
    final themeMode = ref.read(activeThemeModeProvider);
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: themeMode.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: themeMode.dividerColor),
        ),
        title: Text(
          'Delete $count Playlist${count == 1 ? '' : 's'}?',
          style: TextStyle(
            color: themeMode.onSurfaceColor,
            fontWeight: FontWeight.bold,
          ),
        ),
        content: Text(
          'Are you sure you want to remove the $count selected playlist${count == 1 ? '' : 's'}? This action cannot be undone.',
          style: TextStyle(color: themeMode.onSurfaceVariantColor, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(
              'CANCEL',
              style: TextStyle(color: themeMode.onSurfaceMutedColor),
            ),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: ElevatedButton.styleFrom(
              backgroundColor: GoPlayTheme.error,
              foregroundColor: Colors.white,
            ),
            child: const Text('DELETE'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      final idsToDelete = List<String>.from(_selectedIds);
      await ref
          .read(iptvPlaylistsProvider.notifier)
          .deletePlaylists(idsToDelete);
      if (mounted) {
        setState(() {
          _selectedIds.clear();
          _isSelectionMode = false;
        });
      }
    }
  }

  Future<void> _exportSelectedPlaylists(
    BuildContext context,
    List<IptvPlaylistSummary> summaries,
  ) async {
    final selectedIds = [
      for (final s in summaries)
        if (_selectedIds.contains(s.id)) s.id,
    ];
    if (selectedIds.isEmpty) return;

    final exported =
        await ref.read(iptvRepositoryProvider).exportM3u(selectedIds);
    await Clipboard.setData(ClipboardData(text: exported.m3u));

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Exported ${selectedIds.length} playlist(s) (${exported.totalChannels} channels) to clipboard',
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  void _showSortMenu(BuildContext context) {
    final themeMode = ref.read(activeThemeModeProvider);
    final accentColor = ref.read(activeAccentColorProvider);
    showAdaptiveSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: themeMode.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => Consumer(
        builder: (ctx, sheetRef, _) {
          final currentMode = sheetRef.watch(iptvHomeSortModeProvider);
          final bookmarkCount = sheetRef.watch(iptvBookmarkCountProvider);

          Widget sortTile({
            required String mode,
            required IconData icon,
            required String label,
            bool autoFocus = false,
          }) {
            final selected = currentMode == mode;
            return TvFocusable(
              autoFocus: autoFocus,
              excludeChildFocus: true,
              borderRadius: BorderRadius.circular(10),
              onTap: () {
                Navigator.of(ctx).pop();
                ref.read(iptvHomeSortModeProvider.notifier).setSort(mode);
              },
              child: ListTile(
                dense: true,
                leading: Icon(
                  icon,
                  color: selected
                      ? accentColor.color
                      : themeMode.onSurfaceMutedColor,
                ),
                title: Text(
                  label,
                  style: TextStyle(
                    color:
                        selected ? accentColor.color : themeMode.onSurfaceColor,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
                trailing: selected
                    ? Icon(Icons.check_rounded, color: accentColor.color)
                    : null,
              ),
            );
          }

          return SafeArea(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                    child: Text(
                      'Sort by',
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: themeMode.onSurfaceColor,
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text(
                      'Tips: Long press and drag the dots icon to reorder items.',
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 12,
                        color: themeMode.onSurfaceMutedColor,
                      ),
                    ),
                  ),
                  sortTile(
                    mode: 'default',
                    icon: Icons.drag_indicator_rounded,
                    label: 'Sort by Custom Order',
                    autoFocus: true,
                  ),
                  sortTile(
                    mode: 'newest',
                    icon: Icons.schedule_rounded,
                    label: 'Sort by Date (Newest first)',
                  ),
                  sortTile(
                    mode: 'oldest',
                    icon: Icons.history_rounded,
                    label: 'Sort by Date (Oldest first)',
                  ),
                  sortTile(
                    mode: 'asc',
                    icon: Icons.sort_by_alpha_rounded,
                    label: 'Sort by Name (A-Z)',
                  ),
                  sortTile(
                    mode: 'desc',
                    icon: Icons.sort_by_alpha_rounded,
                    label: 'Sort by Name (Z-A)',
                  ),
                  sortTile(
                    mode: 'count',
                    icon: Icons.format_list_numbered_rounded,
                    label: 'Sort by Channel Count (High-Low)',
                  ),
                  Divider(color: themeMode.dividerColor, height: 1),
                  TvFocusable(
                    excludeChildFocus: true,
                    borderRadius: BorderRadius.circular(10),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      IptvBookmarksSheet.show(
                        context,
                        onPlayChannel: (ch, scope) => launchIptvChannelPlayback(
                          context,
                          ref,
                          channel: ch,
                          scopeChannels: scope,
                        ),
                      );
                    },
                    child: ListTile(
                      leading: Icon(
                        Icons.bookmark_outline_rounded,
                        color: accentColor.color,
                      ),
                      title: Text(
                        'Saved Channel Bookmarks ($bookmarkCount)',
                        style: TextStyle(
                          color: themeMode.onSurfaceColor,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      trailing: Icon(
                        Icons.chevron_right_rounded,
                        color: themeMode.onSurfaceMutedColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildHeaderIcon({
    String? svgIcon,
    IconData? icon,
    required String tooltip,
    required VoidCallback onPressed,
    Color color = Colors.white,
    double size = 20,
  }) {
    return Tooltip(
      message: tooltip,
      child: TvFocusable(
        isCircle: true,
        excludeChildFocus: true,
        semanticLabel: tooltip,
        onTap: onPressed,
        child: SizedBox(
          width: 36,
          height: 36,
          child: Center(
            child: svgIcon != null
                ? IptvSvgIcon(svgIcon, color: color, size: size)
                : Icon(icon, color: color, size: size),
          ),
        ),
      ),
    );
  }

  static Widget _reorderProxyDecorator(
    Widget child,
    int index,
    Animation<double> animation,
  ) {
    final repaintedChild = RepaintBoundary(child: child);
    return AnimatedBuilder(
      animation: animation,
      builder: (context, child) {
        final t = Curves.easeOutCubic.transform(animation.value);
        final scale = 1.0 + (0.025 * t);
        return Transform.scale(
          scale: scale,
          child: Material(
            color: Colors.transparent,
            child: child,
          ),
        );
      },
      child: repaintedChild,
    );
  }

  List<Widget> _buildContentSlivers({
    required BuildContext context,
    required AsyncValue<List<IptvPlaylistSummary>> summariesAsync,
    required bool isDefaultSort,
    required AppThemeMode themeMode,
    required AppAccentColor accentColor,
    required double horizontalMargin,
  }) {
    return summariesAsync.when(
      data: (loadedSummaries) {
        if (loadedSummaries.isEmpty) {
          return [
            SliverFillRemaining(
              hasScrollBody: false,
              child: _EmptyPlaylistsState(
                themeMode: themeMode,
                accentColor: accentColor,
                onImportSample: () {
                  HapticFeedback.lightImpact();
                  ref.read(iptvPlaylistsProvider.notifier).importSamplePlaylist();
                },
              ),
            ),
          ];
        }

        final filtered = _filterSummaries(loadedSummaries);
        final channelHits = _channelHits;

        if (filtered.isEmpty && channelHits.isEmpty && !_isSearchingChannels) {
          return [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 40,
                ),
                child: Column(
                  children: [
                    Icon(
                      Icons.search_off_rounded,
                      color: themeMode.onSurfaceMutedColor,
                      size: 40,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'Not found: "$_filterQuery"',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: themeMode.onSurfaceVariantColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ];
        }

        final allowReorder =
            !_isSelectionMode && _filterQuery.isEmpty && isDefaultSort;

        if (allowReorder) {
          return [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                horizontalMargin,
                4,
                horizontalMargin,
                12,
              ),
              sliver: SliverReorderableList(
                itemCount: filtered.length,
                prototypeItem: _kPlaylistPrototype,
                onReorderStart: (_) => HapticFeedback.mediumImpact(),
                onReorderEnd: (_) => HapticFeedback.lightImpact(),
                proxyDecorator: _reorderProxyDecorator,
                onReorder: (oldIndex, newIndex) {
                  HapticFeedback.lightImpact();
                  ref
                      .read(iptvPlaylistsProvider.notifier)
                      .reorderPlaylists(oldIndex, newIndex);
                },
                itemBuilder: (context, index) {
                  final summary = filtered[index];
                  return Padding(
                    key: ValueKey(summary.id),
                    padding: const EdgeInsets.only(bottom: _kCardVerticalGap),
                    child: IptvPlaylistCard(
                      playlist: summary.playlist,
                      summary: summary,
                      isGrid: false,
                      index: index,
                      onLongPress: () => _enterSelectionModeWith(summary.id),
                    ),
                  );
                },
              ),
            ),
          ];
        }

        final hasChannelSection =
            _isSearchingChannels || channelHits.isNotEmpty;

        return [
          if (filtered.isNotEmpty)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                horizontalMargin,
                4,
                horizontalMargin,
                hasChannelSection ? 4 : 16,
              ),
              sliver: SliverPrototypeExtentList(
                prototypeItem: _kPlaylistPrototype,
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final summary = filtered[index];
                    return Padding(
                      key: ValueKey(summary.id),
                      padding: const EdgeInsets.only(bottom: _kCardVerticalGap),
                      child: IptvPlaylistCard(
                        playlist: summary.playlist,
                        summary: summary,
                        isGrid: false,
                        selectionMode: _isSelectionMode,
                        isSelected: _selectedIds.contains(summary.id),
                        onToggleSelect: () => _toggleItemSelection(summary.id),
                        onLongPress: () => _enterSelectionModeWith(summary.id),
                      ),
                    );
                  },
                  childCount: filtered.length,
                  addAutomaticKeepAlives: false,
                ),
              ),
            ),
          if (hasChannelSection)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                horizontalMargin,
                6,
                horizontalMargin,
                8,
              ),
              sliver: SliverToBoxAdapter(
                child: Row(
                  children: [
                    Text(
                      _isSearchingChannels
                          ? 'Searching Channels...'
                          : 'Matching Channels (${channelHits.length})',
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: accentColor.color,
                      ),
                    ),
                    if (_isSearchingChannels) ...[
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: accentColor.color,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          if (channelHits.isNotEmpty)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                horizontalMargin,
                0,
                horizontalMargin,
                16,
              ),
              sliver: SliverPrototypeExtentList(
                prototypeItem: _kChannelHitPrototype,
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final hit = channelHits[index];
                    return _ChannelSearchHitTile(
                      key: ValueKey('${hit.playlist.id}_${hit.channel.id}'),
                      playlist: hit.playlist,
                      channel: hit.channel,
                      themeMode: themeMode,
                      accentColor: accentColor,
                      onTap: () => _playSearchHit(
                        context,
                        hit.playlist,
                        hit.channel,
                      ),
                    );
                  },
                  childCount: channelHits.length,
                  addAutomaticKeepAlives: false,
                ),
              ),
            ),
        ];
      },
      loading: () => [
        SliverFillRemaining(
          child: Center(
            child: CircularProgressIndicator(color: accentColor.color),
          ),
        ),
      ],
      error: (err, _) => [
        SliverFillRemaining(
          child: Center(
            child: Text(
              'Error loading playlists: $err',
              style: const TextStyle(color: GoPlayTheme.error),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final summariesAsync = ref.watch(iptvHomePlaylistSummariesProvider);
    final summaries = summariesAsync.value ?? const <IptvPlaylistSummary>[];
    final isDefaultSort = ref.watch(
      iptvHomeSortModeProvider.select((m) => m == 'default'),
    );
    final mediaQuery = MediaQuery.of(context);
    final bottomPadding = mediaQuery.padding.bottom;
    final horizontalMargin = _horizontalMarginFor(mediaQuery.size.width);
    final headerTrailingMargin = (horizontalMargin - 8.0).clamp(4.0, 24.0);
    final bgConfig = ref.watch(iptvBackgroundConfigProvider);
    final bgMode = bgConfig.mode;
    final bgImagePath = bgConfig.imagePath;
    if (bgMode == IptvBackgroundMode.customImage) {
      _ensureBgImageChecked(bgImagePath);
    }

    final theme = Theme.of(context);
    final headerBg =
        theme.bottomNavigationBarTheme.backgroundColor ?? themeMode.bottomNavColor;
    final overlayStyle = SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness:
          themeMode.isDark ? Brightness.light : Brightness.dark,
      statusBarBrightness:
          themeMode.isDark ? Brightness.dark : Brightness.light,
    );

    final contentSlivers = _buildContentSlivers(
      context: context,
      summariesAsync: summariesAsync,
      isDefaultSort: isDefaultSort,
      themeMode: themeMode,
      accentColor: accentColor,
      horizontalMargin: horizontalMargin,
    );

    // ── Build the scrollable body & FAB (shared across all bg modes) ──
    final bodyColumn = Column(
      children: [
        // Pinned Solid Header matching Channels, Categories & Home
        Container(
          color: headerBg,
          child: SafeArea(
            bottom: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Top Bar: IPTV title + header actions
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    horizontalMargin,
                    10,
                    headerTrailingMargin,
                    8,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _isSelectionMode
                              ? '${_selectedIds.length} Selected'
                              : 'Playlists',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontFamily: GoPlayType.family,
                            fontSize: 20,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                            letterSpacing: -0.3,
                          ),
                        ),
                      ),

                      // 1. Search Icon
                      _buildHeaderIcon(
                        tooltip: _isSearching
                            ? 'Close search'
                            : 'Search playlists & channels',
                        svgIcon: _isSearching
                            ? IptvSvgIcons.close
                            : IptvSvgIcons.search,
                        onPressed: () {
                          if (_isSearching) {
                            _clearSearch(closeBar: true);
                          } else {
                            setState(() => _isSearching = true);
                          }
                        },
                      ),
                      const SizedBox(width: 2),

                      // 2. Sort / Filter (APK filterImageViewPlaylist)
                      _buildHeaderIcon(
                        tooltip: 'Sort & Filter',
                        svgIcon: IptvSvgIcons.sliders,
                        onPressed: () => _showSortMenu(context),
                      ),
                      const SizedBox(width: 2),

                      // 3. Manage TV Guide / EPG (APK epgImageViewPlaylist)
                      _buildHeaderIcon(
                        tooltip: 'Manage TV Guide',
                        svgIcon: IptvSvgIcons.tv,
                        onPressed: () => IptvManageEpgSheet.show(context),
                      ),
                      const SizedBox(width: 2),

                      // 4. Settings Gear (APK moreImageViewPlaylist)
                      _buildHeaderIcon(
                        tooltip: 'IPTV Settings',
                        svgIcon: IptvSvgIcons.settings,
                        onPressed: () => context.push('/settings/iptv'),
                      ),
                    ],
                  ),
                ),

                // Expandable Search Bar inside the Header
                if (_isSearching)
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      horizontalMargin,
                      0,
                      horizontalMargin,
                      10,
                    ),
                    child: TextField(
                      controller: _searchController,
                      autofocus: true,
                      onChanged: _onSearchChanged,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                      decoration: InputDecoration(
                        hintText: 'Search playlists or channel names...',
                        hintStyle: const TextStyle(
                          color: Colors.white38,
                          fontSize: 12,
                        ),
                        prefixIcon: Padding(
                          padding: const EdgeInsets.all(12),
                          child: IptvSvgIcon(
                            IptvSvgIcons.search,
                            size: 16,
                            color: themeMode.onSurfaceMutedColor,
                          ),
                        ),
                        suffixIcon: _filterQuery.isNotEmpty
                            ? IconButton(
                                tooltip: 'Clear filter',
                                icon: IptvSvgIcon(
                                  IptvSvgIcons.close,
                                  size: 16,
                                  color: themeMode.onSurfaceMutedColor,
                                ),
                                onPressed: _clearSearch,
                              )
                            : null,
                        filled: true,
                        fillColor: themeMode.cardColor,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),

        // Scrollable Body over Selected Background
        Expanded(
          child: RefreshIndicator(
            color: accentColor.color,
            backgroundColor: themeMode.surfaceContainerHigh,
            onRefresh: () async {
              HapticFeedback.mediumImpact();
              await ref.read(iptvPlaylistsProvider.notifier).syncAllPlaylists();
            },
            child: ScrollConfiguration(
              behavior:
                  ScrollConfiguration.of(context).copyWith(overscroll: false),
              child: CustomScrollView(
                cacheExtent: _kScrollCacheExtent,
                physics: _kScrollPhysics,
                slivers: [
                  // Clickable Telegram Support Announcement Banner
                  SliverToBoxAdapter(
                    child: _TelegramSupportBanner(
                      themeMode: themeMode,
                      horizontalMargin: horizontalMargin,
                      onTap: () => _openTelegramBanner(context),
                    ),
                  ),

                  // Multi-Select Controls Bar
                  if (_isSelectionMode && summaries.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          horizontalMargin,
                          0,
                          horizontalMargin,
                          10,
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: themeMode.surfaceContainerHigh,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: themeMode.dividerColor),
                          ),
                          child: Row(
                            children: [
                              TextButton.icon(
                                onPressed: () {
                                  setState(() {
                                    if (_selectedIds.length ==
                                        summaries.length) {
                                      _selectedIds.clear();
                                    } else {
                                      _selectedIds
                                        ..clear()
                                        ..addAll(summaries.map((s) => s.id));
                                    }
                                  });
                                },
                                icon: Icon(
                                  _selectedIds.length == summaries.length
                                      ? Icons.deselect_rounded
                                      : Icons.select_all_rounded,
                                  size: 16,
                                  color: accentColor.color,
                                ),
                                label: Text(
                                  _selectedIds.length == summaries.length
                                      ? 'Clear All'
                                      : 'Select All',
                                  style: TextStyle(
                                    color: accentColor.color,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const Spacer(),
                              TextButton(
                                onPressed: _toggleSelectionMode,
                                child: Text(
                                  'DONE',
                                  style: TextStyle(
                                    color: themeMode.onSurfaceColor,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),

                  // Playlist Cards List + Cross-Playlist Channel Search Results
                  ...contentSlivers,

                  SliverToBoxAdapter(
                    child: SizedBox(height: 92 + bottomPadding),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );

    // Build the FAB
    final fab = Padding(
      padding: EdgeInsets.only(bottom: 16 + bottomPadding),
      child: _isSelectionMode
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FloatingActionButton.extended(
                  heroTag: 'iptv_export_selected',
                  onPressed: _selectedIds.isEmpty
                      ? null
                      : () => _exportSelectedPlaylists(context, summaries),
                  backgroundColor: themeMode.surfaceContainerHigh,
                  foregroundColor: accentColor.color,
                  icon: IptvSvgIcon(
                    IptvSvgIcons.share,
                    size: 19,
                    color: accentColor.color,
                  ),
                  label: Text(
                    'EXPORT (${_selectedIds.length})',
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FloatingActionButton.extended(
                  heroTag: 'iptv_delete_selected',
                  onPressed: _selectedIds.isEmpty
                      ? null
                      : () => _deleteSelectedPlaylists(context),
                  backgroundColor: _selectedIds.isEmpty
                      ? themeMode.cardColor
                      : GoPlayTheme.error,
                  foregroundColor: Colors.white,
                  icon: const IptvSvgIcon(
                    IptvSvgIcons.delete,
                    size: 19,
                    color: Colors.white,
                  ),
                  label: Text(
                    'DELETE (${_selectedIds.length})',
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                ),
              ],
            )
          : TvFocusable(
              excludeChildFocus: true,
              borderRadius: BorderRadius.circular(18),
              semanticLabel: 'Add playlist or stream',
              onTap: () {
                HapticFeedback.lightImpact();
                IptvAddMenuSheet.show(context);
              },
              child: Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: accentColor.color,
                  borderRadius: const BorderRadius.all(Radius.circular(18)),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x33000000),
                      blurRadius: 8,
                      offset: Offset(0, 4),
                    ),
                  ],
                ),
                child: Center(
                  child: IptvSvgIcon(
                    IptvSvgIcons.plus,
                    color: accentColor.onAccentColor,
                    size: 28,
                  ),
                ),
              ),
            ),
    );

    // ── Render with the correct background mode ──
    Widget scaffold;
    switch (bgMode) {
      case IptvBackgroundMode.animated:
        scaffold = Scaffold(
          backgroundColor: Colors.transparent,
          floatingActionButton: fab,
          body: IptvAnimatedBackground(child: bodyColumn),
        );
        break;
      case IptvBackgroundMode.customImage:
        final file =
            (bgImagePath != null && _bgImageExists) ? File(bgImagePath) : null;
        final viewportWidth = MediaQuery.sizeOf(context).width;
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final decodedWidth = (viewportWidth * dpr).round().clamp(1, 2560);
        scaffold = Scaffold(
          backgroundColor: theme.scaffoldBackgroundColor,
          floatingActionButton: fab,
          body: Stack(
            fit: StackFit.expand,
            children: [
              if (file != null)
                Positioned.fill(
                  child: RepaintBoundary(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Image.file(
                          file,
                          fit: BoxFit.cover,
                          cacheWidth: decodedWidth,
                          filterQuality: FilterQuality.low,
                          gaplessPlayback: true,
                        ),
                        // Dark overlay for text and card legibility
                        const ColoredBox(color: Color(0x99000000)),
                      ],
                    ),
                  ),
                ),
              bodyColumn,
            ],
          ),
        );
        break;
      case IptvBackgroundMode.defaultTheme:
        scaffold = Scaffold(
          backgroundColor: theme.scaffoldBackgroundColor,
          floatingActionButton: fab,
          body: bodyColumn,
        );
        break;
    }

    return PopScope(
      canPop: !_isSelectionMode,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _isSelectionMode) {
          _toggleSelectionMode();
        }
      },
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: overlayStyle,
        child: scaffold,
      ),
    );
  }
}

/// Isolated Telegram announcement banner with its own [RepaintBoundary].
class _TelegramSupportBanner extends StatelessWidget {
  final AppThemeMode themeMode;
  final double horizontalMargin;
  final VoidCallback onTap;

  const _TelegramSupportBanner({
    required this.themeMode,
    required this.horizontalMargin,
    required this.onTap,
  });

  static const BorderRadius _kRadius = BorderRadius.all(Radius.circular(12));
  static const Widget _kTelegramAvatar = DecoratedBox(
    decoration: BoxDecoration(
      color: Color(0xFF2AABEE),
      shape: BoxShape.circle,
    ),
    child: SizedBox(
      width: 24,
      height: 24,
      child: Center(
        child: IptvSvgIcon(
          IptvSvgIcons.telegram,
          color: Colors.white,
          size: 13,
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          horizontalMargin,
          10,
          horizontalMargin,
          8,
        ),
        child: TvFocusable(
          excludeChildFocus: true,
          borderRadius: _kRadius,
          onTap: onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: themeMode.cardColor,
              borderRadius: _kRadius,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 12,
              ),
              child: Row(
                children: [
                  _kTelegramAvatar,
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Thank you for your support! More innovative featu...',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 12.5,
                        color: themeMode.onSurfaceColor,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Extracted empty state widget receiving theme tokens directly (no duplicate ref.watch).
class _EmptyPlaylistsState extends StatelessWidget {
  final AppThemeMode themeMode;
  final AppAccentColor accentColor;
  final VoidCallback onImportSample;

  const _EmptyPlaylistsState({
    required this.themeMode,
    required this.accentColor,
    required this.onImportSample,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 300),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: themeMode.surfaceContainerHigh,
                  shape: BoxShape.circle,
                ),
                child: SizedBox(
                  width: 60,
                  height: 60,
                  child: Center(
                    child: IptvSvgIcon(
                      IptvSvgIcons.tvPlay,
                      color: accentColor.color,
                      size: 28,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'No playlists yet',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: GoPlayType.family,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: themeMode.onSurfaceColor,
                  letterSpacing: -0.2,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Add an M3U link, Xtream account, or local file to start watching.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: GoPlayType.family,
                  fontSize: 13,
                  color: themeMode.onSurfaceMutedColor,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 16),
              TvFocusable(
                excludeChildFocus: true,
                borderRadius: const BorderRadius.all(Radius.circular(8)),
                onTap: onImportSample,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Text(
                    'Try a sample playlist',
                    style: TextStyle(
                      fontFamily: GoPlayType.family,
                      color: themeMode.onSurfaceMutedColor,
                      fontWeight: FontWeight.w600,
                      fontSize: 12.5,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Lightweight cross-playlist channel search result tile.
class _ChannelSearchHitTile extends StatelessWidget {
  final IptvPlaylist playlist;
  final Channel channel;
  final AppThemeMode themeMode;
  final AppAccentColor accentColor;
  final VoidCallback onTap;

  const _ChannelSearchHitTile({
    super.key,
    required this.playlist,
    required this.channel,
    required this.themeMode,
    required this.accentColor,
    required this.onTap,
  });

  static const BorderRadius _kRadius = BorderRadius.all(Radius.circular(12));

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: TvFocusable(
        excludeChildFocus: true,
        borderRadius: _kRadius,
        onTap: onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: themeMode.cardColor,
            borderRadius: _kRadius,
            border: Border.all(color: themeMode.dividerColor),
          ),
          child: ListTile(
            dense: true,
            leading: CircleAvatar(
              radius: 18,
              backgroundColor: themeMode.surfaceContainerHigh,
              child: Icon(
                isXtreamSeriesChannel(channel)
                    ? Icons.video_library_rounded
                    : Icons.play_arrow_rounded,
                color: accentColor.color,
                size: 20,
              ),
            ),
            title: Text(
              channel.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: themeMode.onSurfaceColor,
                fontWeight: FontWeight.w600,
                fontSize: 13.5,
              ),
            ),
            subtitle: Text(
              '${playlist.name}  •  ${channel.category ?? "General"}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: themeMode.onSurfaceMutedColor,
                fontSize: 11.5,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Zero-provider prototype matching [IptvPlaylistCard] + 10px bottom spacing
/// so `SliverReorderableList` and `SliverPrototypeExtentList` skip per-item
/// intrinsic height measurement while still honoring system text scaling.
class _PlaylistCardPrototype extends StatelessWidget {
  const _PlaylistCardPrototype();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.only(bottom: _IptvScreenState._kCardVerticalGap),
      child: Padding(
        padding: EdgeInsets.fromLTRB(4, 14, 4, 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(width: 44, height: 44),
            SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Playlist',
                    maxLines: 1,
                    style: TextStyle(
                      fontFamily: GoPlayType.family,
                      fontSize: GoPlayType.md,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.2,
                      height: GoPlayType.leadingSnug,
                    ),
                  ),
                  SizedBox(height: 4),
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          '01/01/2026 • 100 ch',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: GoPlayType.family,
                            fontSize: GoPlayType.sm,
                            fontWeight: FontWeight.w500,
                            height: GoPlayType.leadingFlat,
                          ),
                        ),
                      ),
                      SizedBox(width: 8),
                      Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Text(
                          'EPG',
                          style: TextStyle(
                            fontFamily: GoPlayType.family,
                            fontSize: GoPlayType.xs,
                            fontWeight: FontWeight.w700,
                            letterSpacing: GoPlayType.trackingMeta,
                            height: GoPlayType.leadingFlat,
                          ),
                        ),
                      ),
                    ],
                  ),
                  SizedBox(height: 3),
                  Text(
                    'https://example.com/playlist.m3u',
                    maxLines: 1,
                    style: TextStyle(
                      fontFamily: GoPlayType.family,
                      fontSize: GoPlayType.xs,
                      fontWeight: FontWeight.w400,
                      height: GoPlayType.leadingSnug,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Zero-provider prototype matching [_ChannelSearchHitTile] for
/// `SliverPrototypeExtentList`.
class _ChannelSearchHitPrototype extends StatelessWidget {
  const _ChannelSearchHitPrototype();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: const BorderRadius.all(Radius.circular(12)),
          border: Border.all(),
        ),
        child: const ListTile(
          dense: true,
          leading: CircleAvatar(radius: 18),
          title: Text(
            'Channel',
            maxLines: 1,
            style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
          ),
          subtitle: Text(
            'Playlist  •  General',
            maxLines: 1,
            style: TextStyle(fontSize: 11.5),
          ),
        ),
      ),
    );
  }
}
