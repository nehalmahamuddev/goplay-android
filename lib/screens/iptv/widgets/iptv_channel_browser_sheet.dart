import 'dart:async';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../core/theme.dart';
import '../../../core/typography.dart';
import '../../../models/app_theme_options.dart';
import '../../../models/channel.dart';
import '../../../models/iptv_playlist.dart';
import '../../../providers/iptv_providers.dart';
import '../../../providers/theme_provider.dart';
import '../../../services/iptv/iptv_catalog_index.dart';
import '../../../services/iptv/iptv_epg_index.dart';
import '../../../services/iptv/iptv_source_engine.dart';
import '../../../services/playback/iptv_playback_launcher.dart';
import '../../../services/tv_service.dart';
import '../../../widgets/tv_focus_wrapper.dart';
import '../../../widgets/tv_modal.dart';
import 'iptv_category_sheets.dart';
import 'iptv_svg_icon.dart';
import 'iptv_view_settings_sheet.dart';

final DateFormat _kEpgTimeFormat = DateFormat('HH:mm');
final RegExp _kLogoSplitRegex = RegExp(r'\s+');

/// Full-screen channel browser matching the APK opened playlist activity
/// (`All (N)` / group tabs, horizontal swipe via TabBarView, 300ms title search,
/// 24h smart cache + XMLTV EPG sync, 4 view modes, TabJump, Channel Info & Bookmarks).
class IptvChannelBrowserSheet extends ConsumerStatefulWidget {
  final IptvPlaylist playlist;

  const IptvChannelBrowserSheet({super.key, required this.playlist});

  static Future<void> show(BuildContext context, IptvPlaylist playlist) {
    return Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (context) => IptvChannelBrowserSheet(playlist: playlist),
      ),
    );
  }

  @override
  ConsumerState<IptvChannelBrowserSheet> createState() =>
      _IptvChannelBrowserSheetState();
}

class _IptvChannelBrowserSheetState
    extends ConsumerState<IptvChannelBrowserSheet>
    with TickerProviderStateMixin {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  TabController? _tabController;
  List<String> _tabTitles = const [];
  final List<TabController> _staleControllers = [];

  Timer? _searchDebounce;
  bool _isSearching = false;
  bool _isRefreshing = false;
  double _syncProgress = 0.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(selectedIptvPlaylistIdProvider.notifier).select(widget.playlist.id);
      ref.read(iptvSearchQueryProvider.notifier).setQuery('');
      ref.read(iptvSelectedCategoryProvider.notifier).select('All');
      _initCacheAndEpg();
    });
  }

  Future<void> _initCacheAndEpg() async {
    final settings = ref.read(iptvSettingsProvider);
    final playlist = widget.playlist;

    if (playlist.epgUrl != null && playlist.epgUrl!.isNotEmpty) {
      unawaited(ref.read(iptvEpgProvider.notifier).loadEpgForPlaylist(playlist));
    }
    unawaited(ref.read(iptvEpgProvider.notifier).ensureGlobalSourcesLoaded());

    if (!playlist.hasRemoteEndpoint) return;

    // Strictly honor the 24-hour Smart Cache setting; revalidate only when
    // cache is disabled, empty, or past its 24h freshness window.
    if (playlist.needsBackgroundRevalidation(
      cacheEnabled: settings.cacheEnabled,
    )) {
      await _refreshPlaylist(
        force: false,
        silentOnSuccess: true,
        silentOnError: playlist.effectiveChannelCount > 0,
      );
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    _searchFocus.dispose();
    _tabController?.removeListener(_handleTabChanged);
    _tabController?.dispose();
    for (final c in _staleControllers) {
      c.dispose();
    }
    super.dispose();
  }

  void _ensureTabController(List<IptvGroupedCategory> groups) {
    final nextTitles = groups.map((g) => g.title).toList(growable: false);
    if (_tabController != null && listEquals(_tabTitles, nextTitles)) {
      return;
    }

    final old = _tabController;
    int nextIndex = 0;
    if (old != null && _tabTitles.isNotEmpty) {
      final prevTitle =
          old.index >= 0 && old.index < _tabTitles.length
              ? _tabTitles[old.index]
              : 'All';
      final match = nextTitles.indexOf(prevTitle);
      if (match >= 0) nextIndex = match;
    }

    old?.removeListener(_handleTabChanged);
    if (old != null) {
      _staleControllers.add(old);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_staleControllers.remove(old)) {
          old.dispose();
        }
      });
    }

    _tabTitles = nextTitles;
    if (nextTitles.isEmpty) {
      _tabController = null;
      return;
    }

    final created = TabController(
      length: nextTitles.length,
      vsync: this,
      initialIndex: nextIndex.clamp(0, nextTitles.length - 1),
    );
    created.addListener(_handleTabChanged);
    _tabController = created;
  }

  void _handleTabChanged() {
    final tc = _tabController;
    if (tc == null || tc.indexIsChanging) return;
    if (tc.index >= 0 && tc.index < _tabTitles.length) {
      final title = _tabTitles[tc.index];
      if (ref.read(iptvSelectedCategoryProvider) != title) {
        ref.read(iptvSelectedCategoryProvider.notifier).select(title);
      }
    }
  }

  void _onSearchChanged(String raw) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      ref.read(iptvSearchQueryProvider.notifier).setQuery(raw);
    });
  }

  Future<void> _refreshPlaylist({
    bool force = true,
    bool silentOnSuccess = false,
    bool silentOnError = false,
  }) async {
    if (_isRefreshing) return;
    final current = ref.read(selectedIptvPlaylistProvider) ?? widget.playlist;
    setState(() {
      _isRefreshing = true;
      _syncProgress = 0.25;
    });

    try {
      final refreshed = await ref
          .read(iptvPlaylistsProvider.notifier)
          .refreshPlaylist(current.id, force: force);

      if (mounted) setState(() => _syncProgress = 0.92);

      if (mounted && refreshed != null && !silentOnSuccess) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Synced ${refreshed.effectiveChannelCount} channels',
            ),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (mounted && !silentOnError) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Sync failed: ${e.toString().replaceFirst(RegExp(r'^Bad state:\s*'), '')}',
            ),
            backgroundColor: GoPlayTheme.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _syncProgress = 1.0;
          _isRefreshing = false;
        });
      }
    }
  }

  Future<void> _onChannelTap(
    Channel ch,
    List<Channel> scope,
    IptvPlaylist activePlaylist,
  ) async {
    if (isXtreamSeriesChannel(ch)) {
      await IptvSeriesEpisodesSheet.show(
        context,
        playlist: activePlaylist,
        seriesChannel: ch,
      );
      return;
    }
    await launchIptvChannelPlayback(
      context,
      ref,
      channel: ch,
      scopeChannels: scope,
    );
  }

  Future<void> _handleBookmarkTap(
    Channel ch,
    IptvPlaylist activePlaylist,
    bool currentlyBookmarked,
  ) async {
    HapticFeedback.selectionClick();
    final notifier = ref.read(iptvBookmarksProvider.notifier);

    if (currentlyBookmarked) {
      await notifier.removeBookmark(ch.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text('Removed "${ch.name}" from Bookmarks'),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
      return;
    }

    final settings = ref.read(iptvSettingsProvider);
    if (settings.rememberBookmarkChoice &&
        settings.rememberedCategories.isNotEmpty) {
      await notifier.saveBookmark(
        channel: ch,
        playlistId: activePlaylist.id,
        playlistName: activePlaylist.name,
        categories: settings.rememberedCategories,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              'Bookmarked "${ch.name}" in ${settings.rememberedCategories.join(", ")}',
            ),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 3),
            action: SnackBarAction(
              label: 'Change',
              textColor: const Color(0xFFA8C7FA),
              onPressed: () async {
                await ref
                    .read(iptvSettingsProvider.notifier)
                    .saveBookmarkChoice(
                      remember: false,
                      categories: settings.rememberedCategories,
                    );
                if (!mounted) return;
                final picked = await IptvCategorySelectorDialog.show(context, ch);
                if (picked != null && mounted) {
                  await notifier.saveBookmark(
                    channel: ch,
                    playlistId: activePlaylist.id,
                    playlistName: activePlaylist.name,
                    categories: picked,
                  );
                }
              },
            ),
          ),
        );
      return;
    }

    final chosen = await IptvCategorySelectorDialog.show(context, ch);
    if (chosen == null || !mounted) return;

    await notifier.saveBookmark(
      channel: ch,
      playlistId: activePlaylist.id,
      playlistName: activePlaylist.name,
      categories: chosen,
    );

    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text('Saved "${ch.name}" to ${chosen.join(", ")}'),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 3),
          action: SnackBarAction(
            label: 'View',
            textColor: const Color(0xFFA8C7FA),
            onPressed: () {
              IptvBookmarksSheet.show(
                context,
                onPlayChannel: (target, scope) => launchIptvChannelPlayback(
                  context,
                  ref,
                  channel: target,
                  scopeChannels: scope,
                ),
              );
            },
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final headerBg =
        theme.bottomNavigationBarTheme.backgroundColor ?? themeMode.bottomNavColor;
    final selectedFromState = ref.watch(selectedIptvPlaylistProvider);
    final activePlaylist =
        (selectedFromState != null && selectedFromState.id == widget.playlist.id)
            ? selectedFromState
            : widget.playlist;

    final catalogAsync = ref.watch(iptvCatalogIndexProvider(activePlaylist.id));
    final catalog = catalogAsync.value ?? IptvChannelCatalogIndex.empty;
    final groups = catalog.categories;
    final isLoadingChannels = catalogAsync.isLoading && catalog.isEmpty;

    _ensureTabController(groups);

    final tc = _tabController;
    final activeTitle = (tc != null &&
            groups.isNotEmpty &&
            tc.index >= 0 &&
            tc.index < groups.length)
        ? groups[tc.index].title
        : 'All';

    return PopScope(
      canPop: !_isSearching,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _isSearching) {
          _searchDebounce?.cancel();
          _searchController.clear();
          ref.read(iptvSearchQueryProvider.notifier).setQuery('');
          setState(() => _isSearching = false);
        }
      },
      child: Scaffold(
        backgroundColor: themeMode.surfaceColor,
        body: NestedScrollView(
          floatHeaderSlivers: true,
          headerSliverBuilder: (BuildContext context, bool innerBoxIsScrolled) {
            final hasTabs = groups.isNotEmpty && tc != null;
            return <Widget>[
              SliverAppBar(
                backgroundColor: headerBg,
                surfaceTintColor: Colors.transparent,
                elevation: 0,
                scrolledUnderElevation: 0,
                titleSpacing: 0,
                floating: !_isSearching,
                snap: !_isSearching,
                pinned: hasTabs,
                systemOverlayStyle: SystemUiOverlayStyle(
                  statusBarColor: Colors.transparent,
                  statusBarIconBrightness:
                      themeMode.isDark ? Brightness.light : Brightness.dark,
                  statusBarBrightness:
                      themeMode.isDark ? Brightness.dark : Brightness.light,
                ),
                leading: TvFocusable(
                  isCircle: true,
                  excludeChildFocus: true,
                  semanticLabel: 'Back',
                  onTap: () {
                    if (_isSearching) {
                      _searchDebounce?.cancel();
                      _searchController.clear();
                      ref.read(iptvSearchQueryProvider.notifier).setQuery('');
                      setState(() => _isSearching = false);
                    } else {
                      Navigator.of(context).pop();
                    }
                  },
                  child: Center(
                    child: IptvSvgIcon(
                      IptvSvgIcons.arrowLeft,
                      color: themeMode.onSurfaceColor,
                      size: 20,
                    ),
                  ),
                ),
                title: _isSearching
                    ? Focus(
                        canRequestFocus: false,
                        onKeyEvent: (node, event) => handleTvTextFieldKeyEvent(
                          _searchFocus,
                          event,
                          context,
                        ),
                        child: TextField(
                          controller: _searchController,
                          focusNode: _searchFocus,
                          autofocus: !TvScope.isTvOf(context),
                          textInputAction: TextInputAction.search,
                          style: TextStyle(
                            fontFamily: GoPlayType.family,
                            color: themeMode.onSurfaceColor,
                            fontSize: 16,
                          ),
                          cursorColor: accentColor.color,
                          decoration: InputDecoration(
                            hintText: 'Search channels...',
                            hintStyle: TextStyle(
                              fontFamily: GoPlayType.family,
                              color: themeMode.onSurfaceMutedColor,
                              fontSize: 15,
                            ),
                            border: InputBorder.none,
                            isDense: true,
                          ),
                          onChanged: _onSearchChanged,
                        ),
                      )
                    : Text(
                        activePlaylist.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: GoPlayType.family,
                          color: themeMode.onSurfaceColor,
                          fontSize: 18,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                actions: _isSearching
                    ? [
                        Tooltip(
                          message: 'Clear search',
                          child: TvFocusable(
                            isCircle: true,
                            excludeChildFocus: true,
                            semanticLabel: 'Clear search',
                            onTap: () {
                              _searchDebounce?.cancel();
                              _searchController.clear();
                              ref
                                  .read(iptvSearchQueryProvider.notifier)
                                  .setQuery('');
                              setState(() => _isSearching = false);
                            },
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: IptvSvgIcon(
                                IptvSvgIcons.close,
                                color: themeMode.onSurfaceColor,
                                size: 20,
                              ),
                            ),
                          ),
                        ),
                      ]
                    : [
                        Tooltip(
                          message: 'Search channels',
                          child: TvFocusable(
                            isCircle: true,
                            excludeChildFocus: true,
                            semanticLabel: 'Search channels',
                            onTap: () {
                              setState(() => _isSearching = true);
                            },
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: IptvSvgIcon(
                                IptvSvgIcons.search,
                                color: themeMode.onSurfaceColor,
                                size: 20,
                              ),
                            ),
                          ),
                        ),
                        Tooltip(
                          message: 'View settings',
                          child: TvFocusable(
                            isCircle: true,
                            excludeChildFocus: true,
                            semanticLabel: 'View settings',
                            onTap: () => IptvViewSettingsSheet.show(
                              context,
                              activePlaylist.id,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: IptvSvgIcon(
                                IptvSvgIcons.layoutGrid,
                                color: themeMode.onSurfaceColor,
                                size: 20,
                              ),
                            ),
                          ),
                        ),
                        Tooltip(
                          message: 'Category tabs',
                          child: TvFocusable(
                            isCircle: true,
                            excludeChildFocus: true,
                            semanticLabel: 'Category tabs',
                            onTap: groups.isEmpty
                                ? null
                                : () {
                                    IptvTabJumpSheet.show(
                                      context,
                                      categories: groups,
                                      activeCategoryTitle: activeTitle,
                                      onSelectTabIndex: (idx) {
                                        final controller = _tabController;
                                        if (controller != null &&
                                            idx >= 0 &&
                                            idx < groups.length) {
                                          controller.animateTo(idx);
                                        }
                                      },
                                    );
                                  },
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: IptvSvgIcon(
                                IptvSvgIcons.layoutList,
                                color: themeMode.onSurfaceColor,
                                size: 20,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                      ],
                bottom: hasTabs
                    ? PreferredSize(
                        preferredSize: Size.fromHeight(
                          44.0 + (_isRefreshing ? 2.5 : 0.0),
                        ),
                        child: Container(
                          color: headerBg,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                height: 44,
                                child: TabBar(
                                  controller: tc,
                                  isScrollable: true,
                                  tabAlignment: TabAlignment.start,
                                  indicatorColor: accentColor.color,
                                  indicatorWeight: 2.5,
                                  indicatorSize: TabBarIndicatorSize.label,
                                  dividerColor: Colors.transparent,
                                  labelColor: accentColor.color,
                                  unselectedLabelColor:
                                      themeMode.onSurfaceMutedColor,
                                  labelPadding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                  ),
                                  labelStyle: const TextStyle(
                                    fontFamily: GoPlayType.family,
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                  unselectedLabelStyle: const TextStyle(
                                    fontFamily: GoPlayType.family,
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                  tabs: [
                                    for (final g in groups)
                                      Tab(height: 42, text: g.tabLabel),
                                  ],
                                ),
                              ),
                              if (_isRefreshing)
                                LinearProgressIndicator(
                                  value: _syncProgress > 0 && _syncProgress < 1
                                      ? _syncProgress
                                      : null,
                                  minHeight: 2.5,
                                  backgroundColor:
                                      themeMode.surfaceContainerHigh,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    accentColor.color,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      )
                    : (_isRefreshing
                        ? PreferredSize(
                            preferredSize: const Size.fromHeight(2.5),
                            child: LinearProgressIndicator(
                              value: _syncProgress > 0 && _syncProgress < 1
                                  ? _syncProgress
                                  : null,
                              minHeight: 2.5,
                              backgroundColor: themeMode.surfaceContainerHigh,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                accentColor.color,
                              ),
                            ),
                          )
                        : null),
              ),
            ];
          },
          body: groups.isEmpty || tc == null
              ? ((_isRefreshing || isLoadingChannels)
                  ? _buildLoadingState(
                      accentColor.color,
                      themeMode.onSurfaceColor,
                      themeMode.onSurfaceMutedColor,
                    )
                  : _buildEmptyState(
                      hasSearch: false,
                      themeMode: themeMode,
                    ))
              : TabBarView(
                  controller: tc,
                  children: [
                    for (var i = 0; i < groups.length; i++)
                      _CategoryTabView(
                        key: ValueKey('${activePlaylist.id}_tab_${groups[i].title}'),
                        playlist: activePlaylist,
                        tabIndex: i,
                        group: groups[i],
                        onRefresh: _refreshPlaylist,
                        onTapChannel: (ch, scope) =>
                            _onChannelTap(ch, scope, activePlaylist),
                        onBookmarkTap: (ch, isBookmarked) =>
                            _handleBookmarkTap(ch, activePlaylist, isBookmarked),
                      ),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _buildLoadingState(
    Color accentColor,
    Color onSurfaceColor,
    Color onSurfaceMutedColor,
  ) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: accentColor),
            const SizedBox(height: 16),
            Text(
              'Loading playlist channels...',
              style: TextStyle(
                fontFamily: GoPlayType.family,
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: onSurfaceColor,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Preparing indexed channel categories',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: GoPlayType.family,
                fontSize: 12.5,
                color: onSurfaceMutedColor,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState({
    required bool hasSearch,
    required AppThemeMode themeMode,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              hasSearch ? Icons.search_off_rounded : Icons.live_tv_rounded,
              size: 46,
              color: themeMode.onSurfaceMutedColor,
            ),
            const SizedBox(height: 12),
            Text(
              hasSearch ? 'No matching channels' : 'No channels in this playlist',
              style: TextStyle(
                fontFamily: GoPlayType.family,
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: themeMode.onSurfaceColor,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              hasSearch
                  ? 'Try clearing or shortening your title filter.'
                  : 'Tap Re-sync Now or pull down to fetch channels from source.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: GoPlayType.family,
                fontSize: 12.5,
                color: themeMode.onSurfaceMutedColor,
              ),
            ),
            if (!hasSearch && widget.playlist.hasRemoteEndpoint) ...[
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _isRefreshing ? null : () => _refreshPlaylist(),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Re-sync Now'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Dedicated lazy tab child widget mounted by `TabBarView` ONLY for the active
/// (and adjacent swipe) category tab. Filters only its own tab using the
/// pre-indexed `Channel.searchIndex` and subscribes to the `autoDispose`
/// 60-second EPG clock ONLY when the playlist actually has matched EPG data.
class _CategoryTabView extends ConsumerWidget {
  final IptvPlaylist playlist;
  final int tabIndex;
  final IptvGroupedCategory group;
  final Future<void> Function() onRefresh;
  final Future<void> Function(Channel ch, List<Channel> scope) onTapChannel;
  final Future<void> Function(Channel ch, bool isBookmarked) onBookmarkTap;

  const _CategoryTabView({
    super.key,
    required this.playlist,
    required this.tabIndex,
    required this.group,
    required this.onRefresh,
    required this.onTapChannel,
    required this.onBookmarkTap,
  });

  String _groupLabel(Channel ch) =>
      (ch.category != null && ch.category!.trim().isNotEmpty)
          ? ch.category!.trim()
          : 'Undefined';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final searchQuery = ref.watch(iptvSearchQueryProvider);
    final viewConfig = ref.watch(
      iptvViewConfigsProvider.select(
        (m) => m[playlist.id] ?? m['default'] ?? const IptvViewConfig(),
      ),
    );
    final bookmarks = ref.watch(iptvBookmarksProvider);
    final epgIndex = ref.watch(iptvEpgIndexProvider(playlist.id));

    // Only activate the autoDispose 60s clock when this playlist has EPG data.
    final DateTime now;
    if (epgIndex.isNotEmpty) {
      now = ref.watch(iptvEpgClockProvider).value ?? DateTime.now();
    } else {
      now = DateTime.now();
    }

    final channels = IptvChannelCatalogIndex.filterChannels(
      group.channels,
      searchQuery,
    );

    if (channels.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.search_off_rounded,
                size: 46,
                color: themeMode.onSurfaceMutedColor,
              ),
              const SizedBox(height: 12),
              Text(
                'No matching channels',
                style: TextStyle(
                  fontFamily: GoPlayType.family,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: themeMode.onSurfaceColor,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Try clearing or shortening your title filter.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: GoPlayType.family,
                  fontSize: 12.5,
                  color: themeMode.onSurfaceMutedColor,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final Widget content;
    switch (viewConfig.mode) {
      case IptvDisplayMode.list:
        content = ListView.separated(
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 24),
          itemCount: channels.length,
          separatorBuilder: (_, _) => const SizedBox(height: 8),
          itemBuilder: (context, index) {
            final ch = channels[index];
            return _buildListCard(
              context: context,
              ch: ch,
              scope: channels,
              isBookmarked: bookmarks.containsKey(ch.id),
              epgIndex: epgIndex,
              now: now,
              themeMode: themeMode,
              accentColor: accentColor,
            );
          },
        );
        break;

      case IptvDisplayMode.poster:
        final cols = viewConfig.spanCount.clamp(1, 12);
        final ratio =
            IptvPosterRatioPreset.byIndex(viewConfig.posterRatioIndex)
                .aspectRatio;
        content = GridView.builder(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 24),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
            childAspectRatio: ratio,
          ),
          itemCount: channels.length,
          itemBuilder: (context, index) {
            final ch = channels[index];
            return _buildPosterCard(
              context: context,
              ch: ch,
              scope: channels,
              isBookmarked: bookmarks.containsKey(ch.id),
              epgIndex: epgIndex,
              now: now,
              themeMode: themeMode,
              accentColor: accentColor,
            );
          },
        );
        break;

      case IptvDisplayMode.square:
        final cols = viewConfig.spanCount.clamp(1, 12);
        content = GridView.builder(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 24),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
            childAspectRatio: cols >= 4 ? 0.72 : 0.78,
          ),
          itemCount: channels.length,
          itemBuilder: (context, index) {
            final ch = channels[index];
            return _buildSquareCard(
              context: context,
              ch: ch,
              scope: channels,
              isBookmarked: bookmarks.containsKey(ch.id),
              epgIndex: epgIndex,
              now: now,
              themeMode: themeMode,
              accentColor: accentColor,
            );
          },
        );
        break;

      case IptvDisplayMode.grid:
        final cols = viewConfig.spanCount.clamp(1, 12);
        content = GridView.builder(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 24),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
            childAspectRatio: cols <= 2 ? 0.96 : 0.85,
          ),
          itemCount: channels.length,
          itemBuilder: (context, index) {
            final ch = channels[index];
            return _buildGridCard(
              context: context,
              ch: ch,
              scope: channels,
              isBookmarked: bookmarks.containsKey(ch.id),
              epgIndex: epgIndex,
              now: now,
              themeMode: themeMode,
              accentColor: accentColor,
            );
          },
        );
        break;
    }

    return RefreshIndicator(
      onRefresh: onRefresh,
      color: accentColor.color,
      child: content,
    );
  }

  Widget _buildGridCard({
    required BuildContext context,
    required Channel ch,
    required List<Channel> scope,
    required bool isBookmarked,
    required IptvEpgIndex epgIndex,
    required DateTime now,
    required AppThemeMode themeMode,
    required AppAccentColor accentColor,
  }) {
    final liveProg = epgIndex.liveProgrammeAt(ch, now);
    final groupLabel = _groupLabel(ch);
    final isSeries = isXtreamSeriesChannel(ch);
    final subtitle = liveProg != null
        ? liveProg.title
        : (isSeries ? 'Series • Tap for episodes' : 'No TV guide available | $groupLabel');

    return TvFocusable(
      excludeChildFocus: true,
      borderRadius: BorderRadius.circular(10),
      onTap: () => onTapChannel(ch, scope),
      onLongPress: () => IptvEpgInfoBottomSheet.show(
        context,
        channel: ch,
        programmes: epgIndex.programmesFor(ch),
        onPlay: () => onTapChannel(ch, scope),
      ),
      child: Material(
        color: themeMode.cardColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              flex: 11,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _ChannelLogoView(channel: ch, fit: BoxFit.cover),
                  Positioned(
                    top: 2,
                    right: 2,
                    child: _BookmarkHeartButton(
                      isBookmarked: isBookmarked,
                      onTap: () => onBookmarkTap(ch, isBookmarked),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              flex: 7,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      ch.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: themeMode.onSurfaceColor,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Flexible(
                      child: Text(
                        subtitle,
                        maxLines: liveProg != null ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: GoPlayType.family,
                          fontSize: 11.2,
                          height: 1.22,
                          color: (liveProg != null || isSeries)
                              ? accentColor.color
                              : themeMode.onSurfaceMutedColor,
                        ),
                      ),
                    ),
                    if (liveProg != null) ...[
                      const SizedBox(height: 4),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: LinearProgressIndicator(
                          value: liveProg.progressAt(now),
                          minHeight: 2.5,
                          backgroundColor: themeMode.surfaceContainerHigh,
                          valueColor: AlwaysStoppedAnimation<Color>(
                            accentColor.color,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildListCard({
    required BuildContext context,
    required Channel ch,
    required List<Channel> scope,
    required bool isBookmarked,
    required IptvEpgIndex epgIndex,
    required DateTime now,
    required AppThemeMode themeMode,
    required AppAccentColor accentColor,
  }) {
    final liveProg = epgIndex.liveProgrammeAt(ch, now);
    final groupLabel = _groupLabel(ch);
    final isSeries = isXtreamSeriesChannel(ch);
    final subtitle = liveProg != null
        ? '${_kEpgTimeFormat.format(liveProg.startTime)}-${_kEpgTimeFormat.format(liveProg.stopTime)} ${liveProg.title}'
        : (isSeries ? 'Series • Tap for seasons & episodes' : 'No TV guide available | $groupLabel');

    return TvFocusable(
      excludeChildFocus: true,
      borderRadius: BorderRadius.circular(10),
      onTap: () => onTapChannel(ch, scope),
      onLongPress: () => IptvEpgInfoBottomSheet.show(
        context,
        channel: ch,
        programmes: epgIndex.programmesFor(ch),
        onPlay: () => onTapChannel(ch, scope),
      ),
      child: Material(
        color: themeMode.cardColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  width: 74,
                  height: 54,
                  child: _ChannelLogoView(channel: ch, fit: BoxFit.cover),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      ch.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: themeMode.onSurfaceColor,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 11.5,
                        color: (liveProg != null || isSeries)
                            ? accentColor.color
                            : themeMode.onSurfaceMutedColor,
                      ),
                    ),
                    if (liveProg != null) ...[
                      const SizedBox(height: 5),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: LinearProgressIndicator(
                          value: liveProg.progressAt(now),
                          minHeight: 2.5,
                          backgroundColor: themeMode.surfaceContainerHigh,
                          valueColor: AlwaysStoppedAnimation<Color>(
                            accentColor.color,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                icon: Icon(
                  Icons.info_outline_rounded,
                  color: themeMode.onSurfaceMutedColor,
                  size: 20,
                ),
                tooltip: 'Channel info',
                onPressed: () => IptvChannelInfoListSheet.show(context, ch),
              ),
              _BookmarkHeartButton(
                isBookmarked: isBookmarked,
                onTap: () => onBookmarkTap(ch, isBookmarked),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPosterCard({
    required BuildContext context,
    required Channel ch,
    required List<Channel> scope,
    required bool isBookmarked,
    required IptvEpgIndex epgIndex,
    required DateTime now,
    required AppThemeMode themeMode,
    required AppAccentColor accentColor,
  }) {
    final liveProg = epgIndex.liveProgrammeAt(ch, now);
    final groupLabel = _groupLabel(ch);

    return TvFocusable(
      excludeChildFocus: true,
      borderRadius: BorderRadius.circular(10),
      onTap: () => onTapChannel(ch, scope),
      onLongPress: () => IptvEpgInfoBottomSheet.show(
        context,
        channel: ch,
        programmes: epgIndex.programmesFor(ch),
        onPlay: () => onTapChannel(ch, scope),
      ),
      child: Material(
        color: themeMode.cardColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            _ChannelLogoView(channel: ch, fit: BoxFit.cover),
            const Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Color(0x440C0D10),
                      Color(0xEB0C0D10),
                    ],
                    stops: [0.35, 0.68, 1.0],
                  ),
                ),
              ),
            ),
            Positioned(
              top: 2,
              right: 2,
              child: _BookmarkHeartButton(
                isBookmarked: isBookmarked,
                onTap: () => onBookmarkTap(ch, isBookmarked),
              ),
            ),
            Positioned(
              left: 8,
              right: 8,
              bottom: 8,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    ch.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: GoPlayType.family,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    liveProg != null ? liveProg.title : groupLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: GoPlayType.family,
                      fontSize: 10.5,
                      color: liveProg != null
                          ? accentColor.color
                          : const Color(0xFFAEAEBA),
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

  Widget _buildSquareCard({
    required BuildContext context,
    required Channel ch,
    required List<Channel> scope,
    required bool isBookmarked,
    required IptvEpgIndex epgIndex,
    required DateTime now,
    required AppThemeMode themeMode,
    required AppAccentColor accentColor,
  }) {
    final liveProg = epgIndex.liveProgrammeAt(ch, now);
    final groupLabel = _groupLabel(ch);

    return TvFocusable(
      excludeChildFocus: true,
      borderRadius: BorderRadius.circular(10),
      onTap: () => onTapChannel(ch, scope),
      onLongPress: () => IptvEpgInfoBottomSheet.show(
        context,
        channel: ch,
        programmes: epgIndex.programmesFor(ch),
        onPlay: () => onTapChannel(ch, scope),
      ),
      child: Material(
        color: themeMode.cardColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AspectRatio(
              aspectRatio: 1.0,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _ChannelLogoView(channel: ch, fit: BoxFit.cover),
                  Positioned(
                    top: 2,
                    right: 2,
                    child: _BookmarkHeartButton(
                      isBookmarked: isBookmarked,
                      onTap: () => onBookmarkTap(ch, isBookmarked),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 5, 8, 5),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      ch.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: themeMode.onSurfaceColor,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      liveProg != null ? liveProg.title : groupLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 10.5,
                        color: liveProg != null
                            ? accentColor.color
                            : themeMode.onSurfaceMutedColor,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BookmarkHeartButton extends ConsumerWidget {
  final bool isBookmarked;
  final VoidCallback onTap;

  const _BookmarkHeartButton({
    required this.isBookmarked,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accentColor = ref.watch(activeAccentColorProvider);
    final themeMode = ref.watch(activeThemeModeProvider);
    final activeHeartColor = (accentColor.color == Colors.white || accentColor.color.computeLuminance() > 0.8)
        ? const Color(0xFFEF4444)
        : accentColor.color;

    return Material(
      type: MaterialType.transparency,
      child: InkResponse(
        onTap: onTap,
        radius: 18,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: IptvSvgIcon(
            isBookmarked ? IptvSvgIcons.heartFilled : IptvSvgIcons.heart,
            size: 20,
            color: isBookmarked
                ? activeHeartColor
                : themeMode.onSurfaceMutedColor.withAlpha(140),
          ),
        ),
      ),
    );
  }
}

class _ChannelLogoView extends ConsumerWidget {
  final Channel channel;
  final BoxFit fit;

  const _ChannelLogoView({
    required this.channel,
    required this.fit,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final logoUrl = channel.logo?.trim() ?? '';
    if (logoUrl.isEmpty) {
      return _FallbackLogo(name: channel.name);
    }

    return Container(
      color: themeMode.surfaceContainerHigh,
      child: CachedNetworkImage(
        imageUrl: logoUrl,
        fit: fit,
        memCacheWidth: 160,
        memCacheHeight: 160,
        placeholder: (_, _) => _FallbackLogo(name: channel.name),
        errorWidget: (_, _, _) => _FallbackLogo(name: channel.name),
      ),
    );
  }
}

class _FallbackLogo extends ConsumerWidget {
  final String name;

  const _FallbackLogo({required this.name});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final clean = name.trim();
    final initials = clean.isEmpty
        ? 'TV'
        : clean
            .split(_kLogoSplitRegex)
            .where((w) => w.isNotEmpty)
            .take(2)
            .map((w) => w[0].toUpperCase())
            .join();
    return Container(
      color: themeMode.surfaceContainerHigh,
      alignment: Alignment.center,
      child: Text(
        initials,
        style: TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 18,
          fontWeight: FontWeight.w700,
          color: themeMode.onSurfaceMutedColor,
        ),
      ),
    );
  }
}
