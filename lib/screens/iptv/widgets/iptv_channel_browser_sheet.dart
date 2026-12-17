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
import '../../../services/iptv/iptv_source_engine.dart';
import '../../../services/playback/iptv_playback_launcher.dart';
import '../../../services/tv_service.dart';
import '../../../widgets/tv_focus_wrapper.dart';
import '../../../widgets/tv_modal.dart';
import 'iptv_category_sheets.dart';
import 'iptv_svg_icon.dart';
import 'iptv_view_settings_sheet.dart';

final DateFormat _kEpgTimeFormat = DateFormat('HH:mm');
final RegExp _kBadStatePrefixRegex = RegExp(r'^Bad state:\s*');

const BorderRadius _kCardRadius = BorderRadius.all(Radius.circular(10));
const BorderRadius _kLogoRadius = BorderRadius.all(Radius.circular(8));
const BorderRadius _kProgressRadius = BorderRadius.all(Radius.circular(2));
const RoundedRectangleBorder _kCardShape =
    RoundedRectangleBorder(borderRadius: _kCardRadius);
const double _kScrollCacheExtent = 1000.0;

/// Fast, Unicode-safe two-word initials computation without RegExp/List allocations.
String _computeChannelInitials(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) return 'TV';
  var inWord = false;
  final buf = StringBuffer();
  var count = 0;
  for (final rune in trimmed.runes) {
    final isSpace = rune <= 0x20 || rune == 0xA0;
    if (isSpace) {
      inWord = false;
    } else if (!inWord) {
      inWord = true;
      buf.writeCharCode(rune);
      count++;
      if (count == 2) break;
    }
  }
  final res = buf.toString().toUpperCase();
  return res.isEmpty ? 'TV' : res;
}

String _channelGroupLabel(Channel ch) {
  final raw = ch.category;
  if (raw == null || raw.isEmpty) return 'Undefined';
  final trimmed = raw.trim();
  return trimmed.isEmpty ? 'Undefined' : trimmed;
}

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
  List<IptvGroupedCategory>? _lastGroups;
  List<String> _tabTitles = const [];
  List<Widget> _cachedTabs = const [];
  final List<TabController> _staleControllers = [];

  late IptvPlaylist _activePlaylist;
  Timer? _searchDebounce;
  bool _isSearching = false;
  bool _isRefreshing = false;
  double _syncProgress = 0.0;

  @override
  void initState() {
    super.initState();
    _activePlaylist = widget.playlist;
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
    if (identical(groups, _lastGroups) &&
        (groups.isEmpty || _tabController != null)) {
      return;
    }
    _lastGroups = groups;
    _cachedTabs = [
      for (final g in groups) Tab(height: 42, text: g.tabLabel),
    ];

    final nextTitles = [for (final g in groups) g.title];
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
              'Sync failed: ${e.toString().replaceFirst(_kBadStatePrefixRegex, '')}',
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

  Future<void> _handleTabChannelTap(Channel ch, List<Channel> scope) {
    return _onChannelTap(ch, scope, _activePlaylist);
  }

  Future<void> _handleTabBookmarkTap(Channel ch, bool currentlyBookmarked) {
    return _handleBookmarkTap(ch, _activePlaylist, currentlyBookmarked);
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
    _activePlaylist = activePlaylist;

    final catalogAsync = ref.watch(iptvCatalogIndexProvider(activePlaylist.id));
    final catalog = catalogAsync.value ?? IptvChannelCatalogIndex.empty;
    final groups = catalog.categories;
    final isLoadingChannels = catalogAsync.isLoading && catalog.isEmpty;

    _ensureTabController(groups);

    final tc = _tabController;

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
                                    final controller = _tabController;
                                    final currentTitle = (controller != null &&
                                            controller.index >= 0 &&
                                            controller.index < groups.length)
                                        ? groups[controller.index].title
                                        : 'All';
                                    IptvTabJumpSheet.show(
                                      context,
                                      categories: groups,
                                      activeCategoryTitle: currentTitle,
                                      onSelectTabIndex: (idx) {
                                        final c = _tabController;
                                        if (c != null &&
                                            idx >= 0 &&
                                            idx < groups.length) {
                                          c.animateTo(idx);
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
                                  tabs: _cachedTabs,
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
                        playlistId: activePlaylist.id,
                        tabIndex: i,
                        group: groups[i],
                        catalog: catalog,
                        onRefresh: _refreshPlaylist,
                        onTapChannel: _handleTabChannelTap,
                        onBookmarkTap: _handleTabBookmarkTap,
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

/// Hoisted visual tokens computed once per `_CategoryTabView.build()` to avoid
/// per-row `TextStyle`, `AlwaysStoppedAnimation`, and color allocations during scroll.
class _CardVisualTokens {
  final Color cardColor;
  final Color surfaceContainerHigh;
  final Color onSurfaceMutedColor;
  final Color activeHeartColor;
  final Color inactiveHeartColor;
  final AlwaysStoppedAnimation<Color> progressValueColor;
  final TextStyle listTitleStyle;
  final TextStyle listSubtitleAccentStyle;
  final TextStyle listSubtitleMutedStyle;
  final TextStyle gridTitleStyle;
  final TextStyle gridSubtitleAccentStyle;
  final TextStyle gridSubtitleMutedStyle;
  final TextStyle posterSubtitleAccentStyle;
  final TextStyle squareTitleStyle;
  final TextStyle squareSubtitleAccentStyle;
  final TextStyle squareSubtitleMutedStyle;
  final TextStyle fallbackInitialsStyle;

  static const TextStyle posterTitleStyle = TextStyle(
    fontFamily: GoPlayType.family,
    fontSize: 12.5,
    fontWeight: FontWeight.w700,
    color: Colors.white,
  );

  static const TextStyle posterSubtitleMutedStyle = TextStyle(
    fontFamily: GoPlayType.family,
    fontSize: 10.5,
    color: Color(0xFFAEAEBA),
  );

  _CardVisualTokens({
    required AppThemeMode themeMode,
    required AppAccentColor accentColor,
  })  : cardColor = themeMode.cardColor,
        surfaceContainerHigh = themeMode.surfaceContainerHigh,
        onSurfaceMutedColor = themeMode.onSurfaceMutedColor,
        activeHeartColor = (accentColor.color == Colors.white ||
                accentColor.color.computeLuminance() > 0.8)
            ? const Color(0xFFEF4444)
            : accentColor.color,
        inactiveHeartColor = themeMode.onSurfaceMutedColor.withAlpha(140),
        progressValueColor = AlwaysStoppedAnimation<Color>(accentColor.color),
        listTitleStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: themeMode.onSurfaceColor,
        ),
        listSubtitleAccentStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 11.5,
          color: accentColor.color,
        ),
        listSubtitleMutedStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 11.5,
          color: themeMode.onSurfaceMutedColor,
        ),
        gridTitleStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: themeMode.onSurfaceColor,
        ),
        gridSubtitleAccentStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 11.2,
          height: 1.22,
          color: accentColor.color,
        ),
        gridSubtitleMutedStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 11.2,
          height: 1.22,
          color: themeMode.onSurfaceMutedColor,
        ),
        posterSubtitleAccentStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 10.5,
          color: accentColor.color,
        ),
        squareTitleStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: themeMode.onSurfaceColor,
        ),
        squareSubtitleAccentStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 10.5,
          color: accentColor.color,
        ),
        squareSubtitleMutedStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 10.5,
          color: themeMode.onSurfaceMutedColor,
        ),
        fallbackInitialsStyle = TextStyle(
          fontFamily: GoPlayType.family,
          fontSize: 18,
          fontWeight: FontWeight.w700,
          color: themeMode.onSurfaceMutedColor,
        );
}

/// Dedicated lazy tab child widget mounted by `TabBarView` ONLY for the active
/// (and adjacent swipe) category tab. Memoizes filtered results per tab (with
/// prefix-narrowing on typing), reads bulk O(1) active EPG lookups, and scopes
/// bookmark reactivity to individual heart buttons so bookmark toggles never
/// rebuild the channel list.
class _CategoryTabView extends ConsumerStatefulWidget {
  final String playlistId;
  final int tabIndex;
  final IptvGroupedCategory group;
  final IptvChannelCatalogIndex catalog;
  final Future<void> Function() onRefresh;
  final Future<void> Function(Channel ch, List<Channel> scope) onTapChannel;
  final Future<void> Function(Channel ch, bool isBookmarked) onBookmarkTap;

  const _CategoryTabView({
    super.key,
    required this.playlistId,
    required this.tabIndex,
    required this.group,
    required this.catalog,
    required this.onRefresh,
    required this.onTapChannel,
    required this.onBookmarkTap,
  });

  @override
  ConsumerState<_CategoryTabView> createState() => _CategoryTabViewState();
}

class _CategoryTabViewState extends ConsumerState<_CategoryTabView> {
  List<Channel>? _lastSource;
  String _lastQuery = '';
  List<Channel> _filteredChannels = const [];

  List<Channel> _resolveFilteredChannels(String rawQuery) {
    final source = widget.group.channels;
    final normalized = rawQuery.trim().toLowerCase();
    if (identical(source, _lastSource) && normalized == _lastQuery) {
      return _filteredChannels;
    }

    final List<Channel> next;
    if (normalized.isEmpty) {
      next = source;
    } else if (identical(source, _lastSource) &&
        _lastQuery.isNotEmpty &&
        normalized.startsWith(_lastQuery)) {
      next = [
        for (final ch in _filteredChannels)
          if (ch.searchIndex.contains(normalized)) ch,
      ];
    } else {
      next = widget.catalog.filterTab(widget.tabIndex, normalized);
    }

    _lastSource = source;
    _lastQuery = normalized;
    _filteredChannels = next;
    return next;
  }

  void _showChannelEpgSheet(Channel ch, List<Channel> scope) {
    final programmes =
        ref.read(iptvEpgIndexProvider(widget.playlistId)).programmesFor(ch);
    IptvEpgInfoBottomSheet.show(
      context,
      channel: ch,
      programmes: programmes,
      onPlay: () => widget.onTapChannel(ch, scope),
    );
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final searchQuery = ref.watch(iptvSearchQueryProvider);
    final viewConfig = ref.watch(
      iptvViewConfigForPlaylistProvider(widget.playlistId),
    );
    // Bulk O(1) active EPG map (ticks every 60s ONLY when this playlist has
    // matched EPG programmes). Never triggers per-row binary search on scroll.
    final activeEpgMap = ref.watch(iptvActiveEpgMapProvider(widget.playlistId));
    final now = activeEpgMap.isNotEmpty ? DateTime.now() : null;

    final channels = _resolveFilteredChannels(searchQuery);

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

    final tokens = _CardVisualTokens(
      themeMode: themeMode,
      accentColor: accentColor,
    );
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final screenWidth = MediaQuery.sizeOf(context).width;
    final storageKey = PageStorageKey<String>(
      'iptv_tab_${widget.playlistId}_${widget.group.title}_${viewConfig.mode.name}',
    );

    final Widget content;
    switch (viewConfig.mode) {
      case IptvDisplayMode.list:
        final textScale =
            MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
        final listItemExtent =
            textScale <= 1.15 ? 80.0 : (80.0 * textScale).ceilToDouble();
        final logoCacheW = (74 * dpr).round().clamp(64, 256);
        final logoCacheH = (54 * dpr).round().clamp(48, 256);
        content = ListView.builder(
          key: storageKey,
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 24),
          itemExtent: listItemExtent,
          cacheExtent: _kScrollCacheExtent,
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: true,
          itemCount: channels.length,
          itemBuilder: (context, index) {
            final ch = channels[index];
            return _ListChannelCard(
              key: ValueKey(ch.id),
              ch: ch,
              scope: channels,
              liveProg: activeEpgMap.isNotEmpty ? activeEpgMap[ch.id] : null,
              now: now,
              tokens: tokens,
              logoCacheWidth: logoCacheW,
              logoCacheHeight: logoCacheH,
              onTapChannel: widget.onTapChannel,
              onLongPressChannel: _showChannelEpgSheet,
              onBookmarkTap: widget.onBookmarkTap,
            );
          },
        );
        break;

      case IptvDisplayMode.poster:
        final cols = viewConfig.spanCount.clamp(1, 12);
        final ratio =
            IptvPosterRatioPreset.byIndex(viewConfig.posterRatioIndex)
                .aspectRatio;
        final tileWidth = (screenWidth - 16 - (cols - 1) * 8) / cols;
        final tileHeight = tileWidth / ratio;
        final logoCacheW = (tileWidth * dpr).round().clamp(96, 512);
        final logoCacheH = (tileHeight * dpr).round().clamp(96, 640);
        content = GridView.builder(
          key: storageKey,
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 24),
          cacheExtent: _kScrollCacheExtent,
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: true,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
            childAspectRatio: ratio,
          ),
          itemCount: channels.length,
          itemBuilder: (context, index) {
            final ch = channels[index];
            return _PosterChannelCard(
              key: ValueKey(ch.id),
              ch: ch,
              scope: channels,
              liveProg: activeEpgMap.isNotEmpty ? activeEpgMap[ch.id] : null,
              tokens: tokens,
              logoCacheWidth: logoCacheW,
              logoCacheHeight: logoCacheH,
              onTapChannel: widget.onTapChannel,
              onLongPressChannel: _showChannelEpgSheet,
              onBookmarkTap: widget.onBookmarkTap,
            );
          },
        );
        break;

      case IptvDisplayMode.square:
        final cols = viewConfig.spanCount.clamp(1, 12);
        final tileWidth = (screenWidth - 16 - (cols - 1) * 8) / cols;
        final logoCachePx = (tileWidth * dpr).round().clamp(96, 512);
        content = GridView.builder(
          key: storageKey,
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 24),
          cacheExtent: _kScrollCacheExtent,
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: true,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
            childAspectRatio: cols >= 4 ? 0.72 : 0.78,
          ),
          itemCount: channels.length,
          itemBuilder: (context, index) {
            final ch = channels[index];
            return _SquareChannelCard(
              key: ValueKey(ch.id),
              ch: ch,
              scope: channels,
              liveProg: activeEpgMap.isNotEmpty ? activeEpgMap[ch.id] : null,
              tokens: tokens,
              logoCacheSize: logoCachePx,
              onTapChannel: widget.onTapChannel,
              onLongPressChannel: _showChannelEpgSheet,
              onBookmarkTap: widget.onBookmarkTap,
            );
          },
        );
        break;

      case IptvDisplayMode.grid:
        final cols = viewConfig.spanCount.clamp(1, 12);
        final aspectRatio = cols <= 2 ? 0.96 : 0.85;
        final tileWidth = (screenWidth - 16 - (cols - 1) * 8) / cols;
        final logoHeight = (tileWidth / aspectRatio) * (11 / 18);
        final logoCacheW = (tileWidth * dpr).round().clamp(96, 512);
        final logoCacheH = (logoHeight * dpr).round().clamp(64, 512);
        content = GridView.builder(
          key: storageKey,
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 24),
          cacheExtent: _kScrollCacheExtent,
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: true,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
            childAspectRatio: aspectRatio,
          ),
          itemCount: channels.length,
          itemBuilder: (context, index) {
            final ch = channels[index];
            return _GridChannelCard(
              key: ValueKey(ch.id),
              ch: ch,
              scope: channels,
              liveProg: activeEpgMap.isNotEmpty ? activeEpgMap[ch.id] : null,
              now: now,
              tokens: tokens,
              logoCacheWidth: logoCacheW,
              logoCacheHeight: logoCacheH,
              onTapChannel: widget.onTapChannel,
              onLongPressChannel: _showChannelEpgSheet,
              onBookmarkTap: widget.onBookmarkTap,
            );
          },
        );
        break;
    }

    return RefreshIndicator(
      onRefresh: widget.onRefresh,
      color: accentColor.color,
      child: content,
    );
  }
}

class _GridChannelCard extends StatelessWidget {
  final Channel ch;
  final List<Channel> scope;
  final IptvEpgProgramme? liveProg;
  final DateTime? now;
  final _CardVisualTokens tokens;
  final int logoCacheWidth;
  final int logoCacheHeight;
  final Future<void> Function(Channel ch, List<Channel> scope) onTapChannel;
  final void Function(Channel ch, List<Channel> scope) onLongPressChannel;
  final Future<void> Function(Channel ch, bool isBookmarked) onBookmarkTap;

  const _GridChannelCard({
    super.key,
    required this.ch,
    required this.scope,
    required this.liveProg,
    required this.now,
    required this.tokens,
    required this.logoCacheWidth,
    required this.logoCacheHeight,
    required this.onTapChannel,
    required this.onLongPressChannel,
    required this.onBookmarkTap,
  });

  @override
  Widget build(BuildContext context) {
    final prog = liveProg;
    final isSeries = prog == null && isXtreamSeriesChannel(ch);
    final subtitle = prog != null
        ? prog.title
        : (isSeries
            ? 'Series • Tap for episodes'
            : 'No TV guide available | ${_channelGroupLabel(ch)}');

    return TvFocusable(
      excludeChildFocus: true,
      borderRadius: _kCardRadius,
      onTap: () => onTapChannel(ch, scope),
      onLongPress: () => onLongPressChannel(ch, scope),
      child: Material(
        color: tokens.cardColor,
        shape: _kCardShape,
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              flex: 11,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _ChannelLogoView(
                    channel: ch,
                    fit: BoxFit.cover,
                    cacheWidth: logoCacheWidth,
                    cacheHeight: logoCacheHeight,
                    backgroundColor: tokens.surfaceContainerHigh,
                    initialsStyle: tokens.fallbackInitialsStyle,
                  ),
                  Positioned(
                    top: 2,
                    right: 2,
                    child: _BookmarkHeartButton(
                      channel: ch,
                      activeHeartColor: tokens.activeHeartColor,
                      inactiveHeartColor: tokens.inactiveHeartColor,
                      onBookmarkTap: onBookmarkTap,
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
                      style: tokens.gridTitleStyle,
                    ),
                    const SizedBox(height: 2),
                    Flexible(
                      child: Text(
                        subtitle,
                        maxLines: prog != null ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: (prog != null || isSeries)
                            ? tokens.gridSubtitleAccentStyle
                            : tokens.gridSubtitleMutedStyle,
                      ),
                    ),
                    if (prog != null && now != null) ...[
                      const SizedBox(height: 4),
                      ClipRRect(
                        borderRadius: _kProgressRadius,
                        child: LinearProgressIndicator(
                          value: prog.progressAt(now!),
                          minHeight: 2.5,
                          backgroundColor: tokens.surfaceContainerHigh,
                          valueColor: tokens.progressValueColor,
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
}

class _ListChannelCard extends StatelessWidget {
  final Channel ch;
  final List<Channel> scope;
  final IptvEpgProgramme? liveProg;
  final DateTime? now;
  final _CardVisualTokens tokens;
  final int logoCacheWidth;
  final int logoCacheHeight;
  final Future<void> Function(Channel ch, List<Channel> scope) onTapChannel;
  final void Function(Channel ch, List<Channel> scope) onLongPressChannel;
  final Future<void> Function(Channel ch, bool isBookmarked) onBookmarkTap;

  const _ListChannelCard({
    super.key,
    required this.ch,
    required this.scope,
    required this.liveProg,
    required this.now,
    required this.tokens,
    required this.logoCacheWidth,
    required this.logoCacheHeight,
    required this.onTapChannel,
    required this.onLongPressChannel,
    required this.onBookmarkTap,
  });

  @override
  Widget build(BuildContext context) {
    final prog = liveProg;
    final isSeries = prog == null && isXtreamSeriesChannel(ch);
    final subtitle = prog != null
        ? '${_kEpgTimeFormat.format(prog.startTime)}-${_kEpgTimeFormat.format(prog.stopTime)} ${prog.title}'
        : (isSeries
            ? 'Series • Tap for seasons & episodes'
            : 'No TV guide available | ${_channelGroupLabel(ch)}');

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: TvFocusable(
        excludeChildFocus: true,
        borderRadius: _kCardRadius,
        onTap: () => onTapChannel(ch, scope),
        onLongPress: () => onLongPressChannel(ch, scope),
        child: Material(
          color: tokens.cardColor,
          shape: _kCardShape,
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: _kLogoRadius,
                  child: SizedBox(
                    width: 74,
                    height: 54,
                    child: _ChannelLogoView(
                      channel: ch,
                      fit: BoxFit.cover,
                      cacheWidth: logoCacheWidth,
                      cacheHeight: logoCacheHeight,
                      backgroundColor: tokens.surfaceContainerHigh,
                      initialsStyle: tokens.fallbackInitialsStyle,
                    ),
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
                        style: tokens.listTitleStyle,
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: (prog != null || isSeries)
                            ? tokens.listSubtitleAccentStyle
                            : tokens.listSubtitleMutedStyle,
                      ),
                      if (prog != null && now != null) ...[
                        const SizedBox(height: 5),
                        ClipRRect(
                          borderRadius: _kProgressRadius,
                          child: LinearProgressIndicator(
                            value: prog.progressAt(now!),
                            minHeight: 2.5,
                            backgroundColor: tokens.surfaceContainerHigh,
                            valueColor: tokens.progressValueColor,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                IconButton(
                  icon: Icon(
                    Icons.info_outline_rounded,
                    color: tokens.onSurfaceMutedColor,
                    size: 20,
                  ),
                  tooltip: 'Channel info',
                  onPressed: () => IptvChannelInfoListSheet.show(context, ch),
                ),
                _BookmarkHeartButton(
                  channel: ch,
                  activeHeartColor: tokens.activeHeartColor,
                  inactiveHeartColor: tokens.inactiveHeartColor,
                  onBookmarkTap: onBookmarkTap,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PosterChannelCard extends StatelessWidget {
  final Channel ch;
  final List<Channel> scope;
  final IptvEpgProgramme? liveProg;
  final _CardVisualTokens tokens;
  final int logoCacheWidth;
  final int logoCacheHeight;
  final Future<void> Function(Channel ch, List<Channel> scope) onTapChannel;
  final void Function(Channel ch, List<Channel> scope) onLongPressChannel;
  final Future<void> Function(Channel ch, bool isBookmarked) onBookmarkTap;

  const _PosterChannelCard({
    super.key,
    required this.ch,
    required this.scope,
    required this.liveProg,
    required this.tokens,
    required this.logoCacheWidth,
    required this.logoCacheHeight,
    required this.onTapChannel,
    required this.onLongPressChannel,
    required this.onBookmarkTap,
  });

  @override
  Widget build(BuildContext context) {
    final prog = liveProg;
    return TvFocusable(
      excludeChildFocus: true,
      borderRadius: _kCardRadius,
      onTap: () => onTapChannel(ch, scope),
      onLongPress: () => onLongPressChannel(ch, scope),
      child: Material(
        color: tokens.cardColor,
        shape: _kCardShape,
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            _ChannelLogoView(
              channel: ch,
              fit: BoxFit.cover,
              cacheWidth: logoCacheWidth,
              cacheHeight: logoCacheHeight,
              backgroundColor: tokens.surfaceContainerHigh,
              initialsStyle: tokens.fallbackInitialsStyle,
            ),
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
                channel: ch,
                activeHeartColor: tokens.activeHeartColor,
                inactiveHeartColor: tokens.inactiveHeartColor,
                onBookmarkTap: onBookmarkTap,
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
                    style: _CardVisualTokens.posterTitleStyle,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    prog != null ? prog.title : _channelGroupLabel(ch),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: prog != null
                        ? tokens.posterSubtitleAccentStyle
                        : _CardVisualTokens.posterSubtitleMutedStyle,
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

class _SquareChannelCard extends StatelessWidget {
  final Channel ch;
  final List<Channel> scope;
  final IptvEpgProgramme? liveProg;
  final _CardVisualTokens tokens;
  final int logoCacheSize;
  final Future<void> Function(Channel ch, List<Channel> scope) onTapChannel;
  final void Function(Channel ch, List<Channel> scope) onLongPressChannel;
  final Future<void> Function(Channel ch, bool isBookmarked) onBookmarkTap;

  const _SquareChannelCard({
    super.key,
    required this.ch,
    required this.scope,
    required this.liveProg,
    required this.tokens,
    required this.logoCacheSize,
    required this.onTapChannel,
    required this.onLongPressChannel,
    required this.onBookmarkTap,
  });

  @override
  Widget build(BuildContext context) {
    final prog = liveProg;
    return TvFocusable(
      excludeChildFocus: true,
      borderRadius: _kCardRadius,
      onTap: () => onTapChannel(ch, scope),
      onLongPress: () => onLongPressChannel(ch, scope),
      child: Material(
        color: tokens.cardColor,
        shape: _kCardShape,
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AspectRatio(
              aspectRatio: 1.0,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _ChannelLogoView(
                    channel: ch,
                    fit: BoxFit.cover,
                    cacheWidth: logoCacheSize,
                    cacheHeight: logoCacheSize,
                    backgroundColor: tokens.surfaceContainerHigh,
                    initialsStyle: tokens.fallbackInitialsStyle,
                  ),
                  Positioned(
                    top: 2,
                    right: 2,
                    child: _BookmarkHeartButton(
                      channel: ch,
                      activeHeartColor: tokens.activeHeartColor,
                      inactiveHeartColor: tokens.inactiveHeartColor,
                      onBookmarkTap: onBookmarkTap,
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
                      style: tokens.squareTitleStyle,
                    ),
                    const SizedBox(height: 1),
                    Text(
                      prog != null ? prog.title : _channelGroupLabel(ch),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: prog != null
                          ? tokens.squareSubtitleAccentStyle
                          : tokens.squareSubtitleMutedStyle,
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

/// Scoped bookmark heart button subscribing ONLY to this channel's O(1)
/// bookmarked boolean so toggling a bookmark rebuilds only this button.
class _BookmarkHeartButton extends ConsumerWidget {
  final Channel channel;
  final Color activeHeartColor;
  final Color inactiveHeartColor;
  final Future<void> Function(Channel ch, bool isBookmarked) onBookmarkTap;

  const _BookmarkHeartButton({
    required this.channel,
    required this.activeHeartColor,
    required this.inactiveHeartColor,
    required this.onBookmarkTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isBookmarked = ref.watch(iptvIsChannelBookmarkedProvider(channel.id));

    return Material(
      type: MaterialType.transparency,
      child: InkResponse(
        onTap: () => onBookmarkTap(channel, isBookmarked),
        radius: 18,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: IptvSvgIcon(
            isBookmarked ? IptvSvgIcons.heartFilled : IptvSvgIcons.heart,
            size: 20,
            color: isBookmarked ? activeHeartColor : inactiveHeartColor,
          ),
        ),
      ),
    );
  }
}

/// Stateless exact-size logo view using DPR-scaled `memCacheWidth` /
/// `memCacheHeight`, zero fade animation overhead on fast flings, and shared
/// fallback rendering with zero per-card Riverpod subscriptions.
class _ChannelLogoView extends StatelessWidget {
  final Channel channel;
  final BoxFit fit;
  final int cacheWidth;
  final int cacheHeight;
  final Color backgroundColor;
  final TextStyle initialsStyle;

  const _ChannelLogoView({
    required this.channel,
    required this.fit,
    required this.cacheWidth,
    required this.cacheHeight,
    required this.backgroundColor,
    required this.initialsStyle,
  });

  @override
  Widget build(BuildContext context) {
    final logoUrl = channel.logo?.trim() ?? '';
    final fallback = _FallbackLogo(
      name: channel.name,
      backgroundColor: backgroundColor,
      initialsStyle: initialsStyle,
    );
    if (logoUrl.isEmpty) {
      return fallback;
    }

    return ColoredBox(
      color: backgroundColor,
      child: CachedNetworkImage(
        imageUrl: logoUrl,
        fit: fit,
        memCacheWidth: cacheWidth,
        memCacheHeight: cacheHeight,
        fadeInDuration: Duration.zero,
        fadeOutDuration: Duration.zero,
        placeholder: (_, _) => fallback,
        errorWidget: (_, _, _) => fallback,
      ),
    );
  }
}

class _FallbackLogo extends StatelessWidget {
  final String name;
  final Color backgroundColor;
  final TextStyle initialsStyle;

  const _FallbackLogo({
    required this.name,
    required this.backgroundColor,
    required this.initialsStyle,
  });

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: backgroundColor,
      child: Center(
        child: Text(
          _computeChannelInitials(name),
          style: initialsStyle,
        ),
      ),
    );
  }
}
