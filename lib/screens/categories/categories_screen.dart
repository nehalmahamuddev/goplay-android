import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../../core/theme.dart';
import '../../core/typography.dart';
import '../../models/category.dart';
import '../../models/channel.dart';
import '../../providers/app_providers.dart';
import '../../providers/theme_provider.dart';
import '../../providers/playz_providers.dart';
import '../../widgets/cards/channel_card.dart';
import '../../widgets/tv_focus_wrapper.dart';
import '../../widgets/tv_modal.dart';
import '../../widgets/search_pill_card.dart';
import 'package:go_router/go_router.dart';

enum CategorySortOption { defaultOrder, nameAsc, countDesc }
enum ChannelSortOption { defaultOrder, nameAsc, nameDesc }

typedef CategoryIconProviderBuilder = ImageProvider Function(String url);

const double _kCategoryGridSpacing = 8.0;
const double _kCategoryGridEdgeInset = 12.0;

int _calculateCategoryColumnsForWidth(BuildContext context, int configured) {
  final width = MediaQuery.sizeOf(context).width;
  if (width >= 1200) return math.max(4, configured);
  if (width >= 720) return math.max(3, configured);
  return (configured >= 1 && configured <= 4) ? configured : 2;
}

double _calculateCategoryAspectRatioForColumns(int columns) {
  if (columns >= 4) return 2.85;
  if (columns == 3) return 2.75;
  return 2.65; // Mobile 2-column cards: compact 66dp height
}

SliverGridDelegateWithFixedCrossAxisCount _buildChannelGridDelegateForWidth(
  BuildContext context,
  double crossAxisExtent,
) {
  final int cols;
  if (crossAxisExtent >= 1180) {
    cols = 6;
  } else if (crossAxisExtent >= 880) {
    cols = 5;
  } else if (crossAxisExtent >= 580) {
    cols = 4;
  } else {
    cols = 3;
  }

  final tileWidth =
      (crossAxisExtent - _kCategoryGridSpacing * (cols - 1)) / cols;
  final tileHeight = math.max(tileWidth, ChannelCard.measureHeight(context));

  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: cols,
    childAspectRatio: tileWidth <= 0 ? 1.0 : tileWidth / tileHeight,
    crossAxisSpacing: _kCategoryGridSpacing,
    mainAxisSpacing: _kCategoryGridSpacing,
  );
}

/// Categories Screen matching the reference UI with GoPlay's dark theme & volt styling.
///
/// Features:
/// - Screen 1: 2-column Category list with circular emblems, bold typography, and volt hover glow.
/// - Screen 2: 4-column Channel grid per category with circular logos, 2-line titles, and star favorites.
/// - In-page search toggle for both Categories and Channels.
/// - Star toggle to filter favorite categories / channels.
/// - Smooth transitions between list and grid while keeping the list mounted for instant back navigation.
/// - Full D-Pad Android TV support via [TvFocusable].
/// - Handles Android back navigation seamlessly via [PopScope].
class CategoriesScreen extends ConsumerStatefulWidget {
  final CategoryIconProviderBuilder? iconProviderBuilder;

  const CategoriesScreen({super.key, this.iconProviderBuilder});

  @override
  ConsumerState<CategoriesScreen> createState() => _CategoriesScreenState();
}

class _CategoriesScreenState extends ConsumerState<CategoriesScreen> {
  // Navigation & selection
  Category? _selectedCategory;
  String? _lastSelectedCategoryId;
  final Map<String, FocusNode> _categoryFocusNodes = {};

  FocusNode _getFocusNodeForCategory(String id) {
    return _categoryFocusNodes.putIfAbsent(id, () => FocusNode(debugLabel: 'Cat_$id'));
  }

  // Search states
  final TextEditingController _categorySearchController = TextEditingController();
  final FocusNode _categorySearchFocusNode = FocusNode(debugLabel: 'CategorySearch');
  String _categorySearchQuery = '';

  final TextEditingController _channelSearchController = TextEditingController();
  final FocusNode _channelSearchFocusNode = FocusNode(debugLabel: 'ChannelSearch');
  String _channelSearchQuery = '';

  // Filter & Sort states
  CategorySortOption _categorySort = CategorySortOption.defaultOrder;
  ChannelSortOption _channelSort = ChannelSortOption.defaultOrder;
  bool _filterFavoriteCategories = false;
  bool _filterFavoriteChannels = false;

  final ScrollController _categoryScrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _categorySearchController.addListener(() {
      final q = _categorySearchController.text.trim().toLowerCase();
      if (q.isEmpty && _categorySearchQuery.isNotEmpty) {
        setState(() => _categorySearchQuery = '');
      }
    });

    _channelSearchController.addListener(() {
      final q = _channelSearchController.text.trim().toLowerCase();
      if (q.isEmpty && _channelSearchQuery.isNotEmpty) {
        setState(() => _channelSearchQuery = '');
      }
    });
  }

  @override
  void dispose() {
    _categorySearchController.dispose();
    _categorySearchFocusNode.dispose();
    _channelSearchController.dispose();
    _channelSearchFocusNode.dispose();
    _categoryScrollController.dispose();
    for (final fn in _categoryFocusNodes.values) {
      fn.dispose();
    }
    _categoryFocusNodes.clear();
    super.dispose();
  }

  void _onCategoryTapped(Category category) {
    HapticFeedback.selectionClick();
    _categorySearchFocusNode.unfocus();
    _lastSelectedCategoryId = category.id;
    setState(() {
      _selectedCategory = category;
      _channelSearchController.clear();
      _channelSearchQuery = '';
      _filterFavoriteChannels = false;
      _channelSort = ChannelSortOption.defaultOrder;
    });
    ref.read(playzSelectedCategoryProvider.notifier).select(category);
    ref.read(analyticsServiceProvider).trackCategorySelect(category.id, category.name);
  }

  void _refreshCategoryChannels(Category category) {
    if (category.hasM3uUrl) {
      unawaited(
        ref
            .read(syncServiceProvider)
            .refreshM3uCategoryIfDue(category, force: true)
            .whenComplete(() {
          if (mounted) {
            ref.invalidate(playzCategoryChannelsProvider(category));
          }
        }),
      );
    } else {
      ref.invalidate(playzCategoryChannelsProvider(category));
    }
  }

  void _goBackToCategories() {
    HapticFeedback.lightImpact();
    _channelSearchFocusNode.unfocus();
    setState(() {
      _channelSearchController.clear();
      _channelSearchQuery = '';
      _filterFavoriteChannels = false;
      _channelSort = ChannelSortOption.defaultOrder;
      _selectedCategory = null;
    });
    ref.read(playzSelectedCategoryProvider.notifier).select(null);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _lastSelectedCategoryId != null) {
        _categoryFocusNodes[_lastSelectedCategoryId]?.requestFocus();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final themeMode = ref.watch(activeThemeModeProvider);
    final headerBg = theme.bottomNavigationBarTheme.backgroundColor ?? themeMode.bottomNavColor;

    // Only subscribe to categories at the shell level when a category is open,
    // so we can fall back cleanly if it becomes inactive or adopt metadata updates.
    if (_selectedCategory != null) {
      final categoriesAsync = ref.watch(playzCategoriesProvider);
      if (categoriesAsync.hasValue) {
        final activeList = categoriesAsync.value ?? const [];
        final id = _selectedCategory!.id;
        _selectedCategory = activeList.where((c) => c.id == id && c.active).firstOrNull;
      }
    }

    final isDark = theme.brightness == Brightness.dark;
    final overlayStyle = SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
      statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
    );

    final selected = _selectedCategory;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: PopScope(
        canPop: selected == null &&
            _categorySearchQuery.isEmpty &&
            !_filterFavoriteCategories &&
            _categorySort == CategorySortOption.defaultOrder,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) {
            if (_channelSearchQuery.isNotEmpty) {
              _channelSearchController.clear();
            } else if (_filterFavoriteChannels || _channelSort != ChannelSortOption.defaultOrder) {
              setState(() {
                _filterFavoriteChannels = false;
                _channelSort = ChannelSortOption.defaultOrder;
              });
            } else if (_selectedCategory != null) {
              _goBackToCategories();
            } else if (_categorySearchQuery.isNotEmpty) {
              _categorySearchController.clear();
            } else if (_filterFavoriteCategories || _categorySort != CategorySortOption.defaultOrder) {
              setState(() {
                _filterFavoriteCategories = false;
                _categorySort = CategorySortOption.defaultOrder;
              });
            }
          }
        },
        child: Scaffold(
          backgroundColor: cs.surface,
          body: Stack(
            fit: StackFit.expand,
            children: [
              Offstage(
                offstage: selected != null,
                child: TickerMode(
                  enabled: selected == null,
                  child: RepaintBoundary(
                    child: _CategoriesListPage(
                      headerBg: headerBg,
                      searchController: _categorySearchController,
                      searchFocusNode: _categorySearchFocusNode,
                      scrollController: _categoryScrollController,
                      searchQuery: _categorySearchQuery,
                      filterFavorites: _filterFavoriteCategories,
                      sortOption: _categorySort,
                      getFocusNode: _getFocusNodeForCategory,
                      iconProviderBuilder: widget.iconProviderBuilder,
                      onSearchChanged: (q) {
                        if (q != _categorySearchQuery) {
                          setState(() => _categorySearchQuery = q);
                        }
                      },
                      onSearchCleared: () => setState(() => _categorySearchQuery = ''),
                      onFilterTap: () => _showCategoryFilterSheet(context),
                      onClearFavoriteFilter: () =>
                          setState(() => _filterFavoriteCategories = false),
                      onCategoryTapped: _onCategoryTapped,
                    ),
                  ),
                ),
              ),
              if (selected != null)
                Positioned.fill(
                  child: ColoredBox(
                    color: cs.surface,
                    child: RepaintBoundary(
                      child: _CategoryChannelsPage(
                        key: ValueKey('category_channels_${selected.id}'),
                        category: selected,
                        headerBg: headerBg,
                        searchController: _channelSearchController,
                        searchFocusNode: _channelSearchFocusNode,
                        searchQuery: _channelSearchQuery,
                        filterFavorites: _filterFavoriteChannels,
                        sortOption: _channelSort,
                        onSearchChanged: (q) {
                          if (q != _channelSearchQuery) {
                            setState(() => _channelSearchQuery = q);
                          }
                        },
                        onSearchCleared: () => setState(() => _channelSearchQuery = ''),
                        onFilterTap: () => _showChannelFilterSheet(context, selected),
                        onClearFavoriteFilter: () =>
                            setState(() => _filterFavoriteChannels = false),
                        onBack: _goBackToCategories,
                        onRefresh: () => _refreshCategoryChannels(selected),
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

  void _showCategoryFilterSheet(BuildContext context) {
    HapticFeedback.lightImpact();
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    showAdaptiveSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: isDark ? const Color(0xFF161616) : cs.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (bottomSheetContext) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            final hasActiveFilters = _filterFavoriteCategories ||
                _categorySort != CategorySortOption.defaultOrder;

            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Drag Handle
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(
                          color: cs.onSurface.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Header Row
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Filters & Sorting',
                          style: (Theme.of(context).textTheme.titleMedium ?? GoPlayType.title).copyWith(
                            color: cs.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (hasActiveFilters)
                          TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: GoPlayTheme.primary,
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 10),
                            ),
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              setState(() {
                                _filterFavoriteCategories = false;
                                _categorySort = CategorySortOption.defaultOrder;
                              });
                              setSheetState(() {});
                            },
                            child: const Text('Reset'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),

                    // Filter Options
                    Text(
                      'FILTER',
                      style: GoPlayType.labelSmall.copyWith(
                        color: cs.onSurfaceVariant,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      decoration: BoxDecoration(
                        color: isDark ? const Color(0xFF202020) : cs.surfaceContainerHighest.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: SwitchListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                        secondary: Icon(
                          _filterFavoriteCategories ? Icons.star_rounded : Icons.star_outline_rounded,
                          color: _filterFavoriteCategories ? GoPlayTheme.primary : cs.onSurfaceVariant,
                        ),
                        title: Text(
                          'Favorites Only',
                          style: TextStyle(
                            fontFamily: GoPlayType.family,
                            fontSize: 15,
                            fontWeight: FontWeight.w500,
                            color: cs.onSurface,
                          ),
                        ),
                        subtitle: Text(
                          'Show only categories with favorite channels',
                          style: TextStyle(
                            fontFamily: GoPlayType.family,
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        activeThumbColor: Colors.white,
                        activeTrackColor: cs.primary,
                        inactiveThumbColor: const Color(0xFFB0B0B0),
                        inactiveTrackColor: const Color(0xFF2C2C2E),
                        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        value: _filterFavoriteCategories,
                        onChanged: (val) {
                          HapticFeedback.selectionClick();
                          setState(() => _filterFavoriteCategories = val);
                          setSheetState(() {});
                        },
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Sort Options
                    Text(
                      'SORT BY',
                      style: GoPlayType.labelSmall.copyWith(
                        color: cs.onSurfaceVariant,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      decoration: BoxDecoration(
                        color: isDark ? const Color(0xFF202020) : cs.surfaceContainerHighest.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Column(
                        children: [
                          _buildSortTile(
                            context: context,
                            title: 'Default (Original order)',
                            icon: Icons.sort_rounded,
                            isSelected: _categorySort == CategorySortOption.defaultOrder,
                            onTap: () {
                              HapticFeedback.selectionClick();
                              setState(() => _categorySort = CategorySortOption.defaultOrder);
                              setSheetState(() {});
                            },
                          ),
                          Divider(height: 1, color: cs.onSurface.withValues(alpha: 0.06), indent: 48),
                          _buildSortTile(
                            context: context,
                            title: 'Alphabetical (A to Z)',
                            icon: Icons.sort_by_alpha_rounded,
                            isSelected: _categorySort == CategorySortOption.nameAsc,
                            onTap: () {
                              HapticFeedback.selectionClick();
                              setState(() => _categorySort = CategorySortOption.nameAsc);
                              setSheetState(() {});
                            },
                          ),
                          Divider(height: 1, color: cs.onSurface.withValues(alpha: 0.06), indent: 48),
                          _buildSortTile(
                            context: context,
                            title: 'Most Channels',
                            icon: Icons.format_list_numbered_rounded,
                            isSelected: _categorySort == CategorySortOption.countDesc,
                            onTap: () {
                              HapticFeedback.selectionClick();
                              setState(() => _categorySort = CategorySortOption.countDesc);
                              setSheetState(() {});
                            },
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Quick Actions
                    Text(
                      'QUICK ACTIONS',
                      style: GoPlayType.labelSmall.copyWith(
                        color: cs.onSurfaceVariant,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _buildActionCard(
                            context: context,
                            icon: Icons.refresh_rounded,
                            label: 'Refresh',
                            onTap: () {
                              Navigator.pop(bottomSheetContext);
                              HapticFeedback.mediumImpact();
                              ref.invalidate(playzCategoriesProvider);
                            },
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: _buildActionCard(
                            context: context,
                            icon: Icons.settings_outlined,
                            label: 'Settings',
                            onTap: () {
                              Navigator.pop(bottomSheetContext);
                              context.push('/settings');
                            },
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  void _showChannelFilterSheet(BuildContext context, Category category) {
    HapticFeedback.lightImpact();
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    showAdaptiveSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: isDark ? const Color(0xFF161616) : cs.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (bottomSheetContext) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            final hasActiveFilters = _filterFavoriteChannels ||
                _channelSort != ChannelSortOption.defaultOrder;

            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Drag Handle
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(
                          color: cs.onSurface.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Header Row
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Filters & Sorting',
                          style: (Theme.of(context).textTheme.titleMedium ?? GoPlayType.title).copyWith(
                            color: cs.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (hasActiveFilters)
                          TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: GoPlayTheme.primary,
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 10),
                            ),
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              setState(() {
                                _filterFavoriteChannels = false;
                                _channelSort = ChannelSortOption.defaultOrder;
                              });
                              setSheetState(() {});
                            },
                            child: const Text('Reset'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),

                    // Filter Options
                    Text(
                      'FILTER',
                      style: GoPlayType.labelSmall.copyWith(
                        color: cs.onSurfaceVariant,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      decoration: BoxDecoration(
                        color: isDark ? const Color(0xFF202020) : cs.surfaceContainerHighest.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: SwitchListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                        secondary: Icon(
                          _filterFavoriteChannels ? Icons.star_rounded : Icons.star_outline_rounded,
                          color: _filterFavoriteChannels ? GoPlayTheme.primary : cs.onSurfaceVariant,
                        ),
                        title: Text(
                          'Favorites Only',
                          style: TextStyle(
                            fontFamily: GoPlayType.family,
                            fontSize: 15,
                            fontWeight: FontWeight.w500,
                            color: cs.onSurface,
                          ),
                        ),
                        subtitle: Text(
                          'Show only favorite channels in ${category.name}',
                          style: TextStyle(
                            fontFamily: GoPlayType.family,
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        activeThumbColor: Colors.white,
                        activeTrackColor: cs.primary,
                        inactiveThumbColor: const Color(0xFFB0B0B0),
                        inactiveTrackColor: const Color(0xFF2C2C2E),
                        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        value: _filterFavoriteChannels,
                        onChanged: (val) {
                          HapticFeedback.selectionClick();
                          setState(() => _filterFavoriteChannels = val);
                          setSheetState(() {});
                        },
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Sort Options
                    Text(
                      'SORT BY',
                      style: GoPlayType.labelSmall.copyWith(
                        color: cs.onSurfaceVariant,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      decoration: BoxDecoration(
                        color: isDark ? const Color(0xFF202020) : cs.surfaceContainerHighest.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Column(
                        children: [
                          _buildSortTile(
                            context: context,
                            title: 'Default',
                            icon: Icons.sort_rounded,
                            isSelected: _channelSort == ChannelSortOption.defaultOrder,
                            onTap: () {
                              HapticFeedback.selectionClick();
                              setState(() => _channelSort = ChannelSortOption.defaultOrder);
                              setSheetState(() {});
                            },
                          ),
                          Divider(height: 1, color: cs.onSurface.withValues(alpha: 0.06), indent: 48),
                          _buildSortTile(
                            context: context,
                            title: 'Alphabetical (A to Z)',
                            icon: Icons.sort_by_alpha_rounded,
                            isSelected: _channelSort == ChannelSortOption.nameAsc,
                            onTap: () {
                              HapticFeedback.selectionClick();
                              setState(() => _channelSort = ChannelSortOption.nameAsc);
                              setSheetState(() {});
                            },
                          ),
                          Divider(height: 1, color: cs.onSurface.withValues(alpha: 0.06), indent: 48),
                          _buildSortTile(
                            context: context,
                            title: 'Alphabetical (Z to A)',
                            icon: Icons.sort_by_alpha_rounded,
                            isSelected: _channelSort == ChannelSortOption.nameDesc,
                            onTap: () {
                              HapticFeedback.selectionClick();
                              setState(() => _channelSort = ChannelSortOption.nameDesc);
                              setSheetState(() {});
                            },
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Quick Actions
                    Text(
                      'QUICK ACTIONS',
                      style: GoPlayType.labelSmall.copyWith(
                        color: cs.onSurfaceVariant,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _buildActionCard(
                            context: context,
                            icon: Icons.refresh_rounded,
                            label: 'Refresh',
                            onTap: () {
                              Navigator.pop(bottomSheetContext);
                              HapticFeedback.mediumImpact();
                              _refreshCategoryChannels(category);
                            },
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: _buildActionCard(
                            context: context,
                            icon: Icons.settings_outlined,
                            label: 'Settings',
                            onTap: () {
                              Navigator.pop(bottomSheetContext);
                              context.push('/settings');
                            },
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildSortTile({
    required BuildContext context,
    required String title,
    required IconData icon,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    final cs = Theme.of(context).colorScheme;
    return TvFocusable(
      excludeChildFocus: true,
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Icon(
              icon,
              size: 20,
              color: isSelected ? GoPlayTheme.primary : cs.onSurfaceVariant,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  fontFamily: GoPlayType.family,
                  fontSize: 14,
                  fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
                  color: isSelected ? GoPlayTheme.primary : cs.onSurface,
                ),
              ),
            ),
            if (isSelected)
              const Icon(
                Icons.check_rounded,
                size: 20,
                color: GoPlayTheme.primary,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildActionCard({
    required BuildContext context,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return TvFocusable(
      excludeChildFocus: true,
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF202020) : cs.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(14),
        ),
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 18, color: cs.onSurface),
            const SizedBox(width: 8),
            Text(
              label,
              style: TextStyle(
                fontFamily: GoPlayType.family,
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: cs.onSurface,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ==========================================
//         SCREEN 1: CATEGORIES LIST
// ==========================================
class _CategoriesListPage extends ConsumerStatefulWidget {
  final Color headerBg;
  final TextEditingController searchController;
  final FocusNode searchFocusNode;
  final ScrollController scrollController;
  final String searchQuery;
  final bool filterFavorites;
  final CategorySortOption sortOption;
  final FocusNode Function(String id) getFocusNode;
  final CategoryIconProviderBuilder? iconProviderBuilder;
  final ValueChanged<String> onSearchChanged;
  final VoidCallback onSearchCleared;
  final VoidCallback onFilterTap;
  final VoidCallback onClearFavoriteFilter;
  final ValueChanged<Category> onCategoryTapped;

  const _CategoriesListPage({
    required this.headerBg,
    required this.searchController,
    required this.searchFocusNode,
    required this.scrollController,
    required this.searchQuery,
    required this.filterFavorites,
    required this.sortOption,
    required this.getFocusNode,
    required this.iconProviderBuilder,
    required this.onSearchChanged,
    required this.onSearchCleared,
    required this.onFilterTap,
    required this.onClearFavoriteFilter,
    required this.onCategoryTapped,
  });

  @override
  ConsumerState<_CategoriesListPage> createState() => _CategoriesListPageState();
}

class _CategoriesListPageState extends ConsumerState<_CategoriesListPage> {
  List<Category>? _lastCategories;
  Map<String, List<Channel>>? _lastChannelsMap;
  Set<String>? _lastFavoriteIds;
  String? _lastQuery;
  bool? _lastFilterFavorites;
  CategorySortOption? _lastSortOption;
  List<Category> _memoizedDisplayList = const [];

  static int? _channelCountFor(Category c, Map<String, List<Channel>>? map) {
    if (map == null) return null;
    return map[c.id]?.length ??
        map[c.name]?.length ??
        map[c.id.toLowerCase()]?.length;
  }

  List<Category> _resolveDisplayList(
    List<Category> categories,
    Map<String, List<Channel>>? channelsMap,
    Set<String>? favoriteIds,
  ) {
    final needsMap =
        widget.filterFavorites || widget.sortOption == CategorySortOption.countDesc;
    final effectiveMap = needsMap ? channelsMap : null;
    final effectiveFavs = widget.filterFavorites ? favoriteIds : null;

    if (identical(_lastCategories, categories) &&
        identical(_lastChannelsMap, effectiveMap) &&
        identical(_lastFavoriteIds, effectiveFavs) &&
        _lastQuery == widget.searchQuery &&
        _lastFilterFavorites == widget.filterFavorites &&
        _lastSortOption == widget.sortOption) {
      return _memoizedDisplayList;
    }

    var list = categories.where((c) => c.active).toList();
    if (widget.searchQuery.isNotEmpty) {
      list = list
          .where((c) => c.name.toLowerCase().contains(widget.searchQuery))
          .toList();
    }
    if (widget.filterFavorites && favoriteIds != null) {
      list = list.where((c) {
        final channels = channelsMap?[c.id] ??
            channelsMap?[c.name] ??
            channelsMap?[c.id.toLowerCase()];
        return channels != null && channels.any((ch) => favoriteIds.contains(ch.id));
      }).toList();
    }

    switch (widget.sortOption) {
      case CategorySortOption.nameAsc:
        final lower = {for (final c in list) c.id: c.name.toLowerCase()};
        list.sort((a, b) => lower[a.id]!.compareTo(lower[b.id]!));
        break;
      case CategorySortOption.countDesc:
        final counts = {
          for (final c in list) c.id: _channelCountFor(c, channelsMap) ?? 0,
        };
        list.sort((a, b) => counts[b.id]!.compareTo(counts[a.id]!));
        break;
      case CategorySortOption.defaultOrder:
        break;
    }

    _lastCategories = categories;
    _lastChannelsMap = effectiveMap;
    _lastFavoriteIds = effectiveFavs;
    _lastQuery = widget.searchQuery;
    _lastFilterFavorites = widget.filterFavorites;
    _lastSortOption = widget.sortOption;
    _memoizedDisplayList = list;
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final categoriesAsync = ref.watch(playzCategoriesProvider);
    final channelsMap =
        ref.watch(channelsByCategoryMapProvider.select((v) => v.value));
    final favoriteIds =
        widget.filterFavorites ? ref.watch(favoriteChannelIdsProvider) : null;
    final configuredColumns = ref.watch(
      uiConfigProvider.select((c) => c.categoriesScreen.categoryGridColumns),
    );
    final isFilterActive =
        widget.filterFavorites || widget.sortOption != CategorySortOption.defaultOrder;

    return Column(
      key: const ValueKey('categories_list_view'),
      children: [
        Container(
          color: widget.headerBg,
          child: SafeArea(
            bottom: false,
            child: SearchPillCard(
              controller: widget.searchController,
              focusNode: widget.searchFocusNode,
              hintText: 'Search categories...',
              isFilterActive: isFilterActive,
              onChanged: (val) => widget.onSearchChanged(val.trim().toLowerCase()),
              onClear: widget.onSearchCleared,
              onFilterTap: widget.onFilterTap,
            ),
          ),
        ),
        Expanded(
          child: categoriesAsync.when(
            data: (categories) {
              final displayList =
                  _resolveDisplayList(categories, channelsMap, favoriteIds);

              if (displayList.isEmpty) {
                final isFav = widget.filterFavorites;
                final isSearch = widget.searchQuery.isNotEmpty;
                return _CategoriesEmptyState(
                  icon: isFav ? Icons.star_border_rounded : Icons.category_outlined,
                  message: isSearch
                      ? 'No categories match "${widget.searchQuery}"'
                      : isFav
                          ? 'No categories contain favorite channels'
                          : 'No categories available',
                  actionLabel: isSearch
                      ? 'Clear Search'
                      : isFav
                          ? 'Show All Categories'
                          : 'Refresh',
                  onAction: () {
                    if (isSearch) {
                      widget.searchController.clear();
                    } else if (isFav) {
                      widget.onClearFavoriteFilter();
                    } else {
                      ref.invalidate(playzCategoriesProvider);
                    }
                  },
                );
              }

              final columns =
                  _calculateCategoryColumnsForWidth(context, configuredColumns);
              return RefreshIndicator(
                color: Theme.of(context).colorScheme.primary,
                onRefresh: () async {
                  HapticFeedback.mediumImpact();
                  await ref
                      .read(catalogRepositoryProvider)
                      .refreshM3uDirectly(force: true);
                },
                child: GridView.builder(
                  key: const PageStorageKey('categories_grid_page_storage'),
                  controller: widget.scrollController,
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 88),
                  cacheExtent: 250.0,
                  physics: const BouncingScrollPhysics(
                    parent: AlwaysScrollableScrollPhysics(),
                  ),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    crossAxisSpacing: 8,
                    mainAxisSpacing: 8,
                    childAspectRatio:
                        _calculateCategoryAspectRatioForColumns(columns),
                  ),
                  itemCount: displayList.length,
                  itemBuilder: (context, index) {
                    final category = displayList[index];
                    return _CategoryPillCard(
                      key: ValueKey(category.id),
                      category: category,
                      channelCount: _channelCountFor(category, channelsMap),
                      focusNode: widget.getFocusNode(category.id),
                      iconProviderBuilder: widget.iconProviderBuilder,
                      onTap: () => widget.onCategoryTapped(category),
                    );
                  },
                ),
              );
            },
            loading: () => _buildSkeleton(context, configuredColumns),
            error: (err, _) => _CategoriesErrorState(
              message: 'Failed to load categories',
              onRetry: () => ref.invalidate(playzCategoriesProvider),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSkeleton(BuildContext context, int configuredColumns) {
    final columns = _calculateCategoryColumnsForWidth(context, configuredColumns);

    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 88),
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
        childAspectRatio: _calculateCategoryAspectRatioForColumns(columns),
      ),
      itemCount: columns * 6,
      itemBuilder: (context, index) {
        return Container(
          decoration: BoxDecoration(
            color: Theme.of(context).cardColor,
            borderRadius: BorderRadius.circular(10),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: Color(0xFF202226),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 70,
                      height: 12,
                      decoration: BoxDecoration(
                        color: const Color(0xFF222428),
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Container(
                      width: 45,
                      height: 10,
                      decoration: BoxDecoration(
                        color: const Color(0xFF1D1F23),
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ==========================================
//         SCREEN 2: CHANNELS GRID
// ==========================================
class _CategoryChannelsPage extends ConsumerStatefulWidget {
  final Category category;
  final Color headerBg;
  final TextEditingController searchController;
  final FocusNode searchFocusNode;
  final String searchQuery;
  final bool filterFavorites;
  final ChannelSortOption sortOption;
  final ValueChanged<String> onSearchChanged;
  final VoidCallback onSearchCleared;
  final VoidCallback onFilterTap;
  final VoidCallback onClearFavoriteFilter;
  final VoidCallback onBack;
  final VoidCallback onRefresh;

  const _CategoryChannelsPage({
    super.key,
    required this.category,
    required this.headerBg,
    required this.searchController,
    required this.searchFocusNode,
    required this.searchQuery,
    required this.filterFavorites,
    required this.sortOption,
    required this.onSearchChanged,
    required this.onSearchCleared,
    required this.onFilterTap,
    required this.onClearFavoriteFilter,
    required this.onBack,
    required this.onRefresh,
  });

  @override
  ConsumerState<_CategoryChannelsPage> createState() =>
      _CategoryChannelsPageState();
}

class _CategoryChannelsPageState extends ConsumerState<_CategoryChannelsPage> {
  final ScrollController _scrollController = ScrollController();

  List<Channel>? _lastChannels;
  Set<String>? _lastFavoriteIds;
  String? _lastQuery;
  bool? _lastFilterFavorites;
  ChannelSortOption? _lastSortOption;
  List<Channel> _memoizedDisplayList = const [];

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  List<Channel> _resolveDisplayList(
    List<Channel> channels,
    Set<String>? favoriteIds,
  ) {
    final effectiveFavs = widget.filterFavorites ? favoriteIds : null;
    if (identical(_lastChannels, channels) &&
        identical(_lastFavoriteIds, effectiveFavs) &&
        _lastQuery == widget.searchQuery &&
        _lastFilterFavorites == widget.filterFavorites &&
        _lastSortOption == widget.sortOption) {
      return _memoizedDisplayList;
    }

    var list = channels;
    if (widget.searchQuery.isNotEmpty) {
      list = list
          .where((c) => c.name.toLowerCase().contains(widget.searchQuery))
          .toList();
    }
    if (widget.filterFavorites && favoriteIds != null) {
      list = list.where((c) => favoriteIds.contains(c.id)).toList();
    }

    if (widget.sortOption != ChannelSortOption.defaultOrder) {
      if (identical(list, channels)) {
        list = channels.toList();
      }
      final lower = {for (final c in list) c.id: c.name.toLowerCase()};
      if (widget.sortOption == ChannelSortOption.nameAsc) {
        list.sort((a, b) => lower[a.id]!.compareTo(lower[b.id]!));
      } else {
        list.sort((a, b) => lower[b.id]!.compareTo(lower[a.id]!));
      }
    }

    _lastChannels = channels;
    _lastFavoriteIds = effectiveFavs;
    _lastQuery = widget.searchQuery;
    _lastFilterFavorites = widget.filterFavorites;
    _lastSortOption = widget.sortOption;
    _memoizedDisplayList = list;
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final category = widget.category;
    final channelsAsync = ref.watch(playzCategoryChannelsProvider(category));
    final favoriteIds =
        widget.filterFavorites ? ref.watch(favoriteChannelIdsProvider) : null;
    final cs = Theme.of(context).colorScheme;
    final isFilterActive =
        widget.filterFavorites || widget.sortOption != ChannelSortOption.defaultOrder;

    return Column(
      children: [
        Container(
          color: widget.headerBg,
          child: SafeArea(
            bottom: false,
            child: SearchPillCard(
              controller: widget.searchController,
              focusNode: widget.searchFocusNode,
              hintText: 'Search in ${category.name}...',
              isFilterActive: isFilterActive,
              onChanged: (val) => widget.onSearchChanged(val.trim().toLowerCase()),
              onClear: widget.onSearchCleared,
              onFilterTap: widget.onFilterTap,
              leading: IconButton(
                icon: Icon(Icons.arrow_back_rounded, color: cs.onSurface, size: 24),
                tooltip: 'Back to Categories',
                splashRadius: 20,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                onPressed: widget.onBack,
              ),
            ),
          ),
        ),
        Expanded(
          child: channelsAsync.when(
            data: (channels) {
              final displayList = _resolveDisplayList(channels, favoriteIds);

              if (displayList.isEmpty) {
                return _CategoriesEmptyState(
                  icon: widget.filterFavorites
                      ? Icons.star_border_rounded
                      : Icons.tv_off_rounded,
                  message: widget.searchQuery.isNotEmpty
                      ? 'No channels match "${widget.searchQuery}"'
                      : widget.filterFavorites
                          ? 'No favorite channels in ${category.name}'
                          : 'No channels available in ${category.name}',
                  actionLabel: widget.searchQuery.isNotEmpty
                      ? 'Clear Search'
                      : widget.filterFavorites
                          ? 'Show All'
                          : 'Retry',
                  onAction: () {
                    if (widget.searchQuery.isNotEmpty) {
                      widget.searchController.clear();
                    } else if (widget.filterFavorites) {
                      widget.onClearFavoriteFilter();
                    } else {
                      widget.onRefresh();
                    }
                  },
                );
              }

              return LayoutBuilder(
                builder: (context, constraints) {
                  final availableWidth =
                      constraints.maxWidth - (_kCategoryGridEdgeInset * 2);
                  final gridDelegate =
                      _buildChannelGridDelegateForWidth(context, availableWidth);

                  return RefreshIndicator(
                    color: cs.primary,
                    onRefresh: () async {
                      HapticFeedback.mediumImpact();
                      if (category.hasM3uUrl) {
                        await ref
                            .read(catalogRepositoryProvider)
                            .refreshM3uCategoryIfDue(category, force: true);
                      } else {
                        ref.invalidate(playzCategoryChannelsProvider(category));
                      }
                    },
                    child: GridView.builder(
                      key: PageStorageKey('category_channels_${category.id}'),
                      controller: _scrollController,
                      padding: const EdgeInsets.fromLTRB(
                        _kCategoryGridEdgeInset,
                        8,
                        _kCategoryGridEdgeInset,
                        88,
                      ),
                      cacheExtent: 250.0,
                      physics: const BouncingScrollPhysics(
                        parent: AlwaysScrollableScrollPhysics(),
                      ),
                      gridDelegate: gridDelegate,
                      itemCount: displayList.length,
                      itemBuilder: (context, index) {
                        final ch = displayList[index];
                        return RepaintBoundary(
                          child: ChannelCard(
                            key: ValueKey(ch.id),
                            channel: ch,
                            scope: displayList,
                          ),
                        );
                      },
                    ),
                  );
                },
              );
            },
            loading: () => _buildSkeleton(context),
            error: (err, _) => _CategoriesErrorState(
              message: 'Failed to load channels for ${category.name}',
              onRetry: widget.onRefresh,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSkeleton(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final availableWidth =
            constraints.maxWidth - (_kCategoryGridEdgeInset * 2);
        final gridDelegate =
            _buildChannelGridDelegateForWidth(context, availableWidth);

        return GridView.builder(
          padding: const EdgeInsets.fromLTRB(
            _kCategoryGridEdgeInset,
            8,
            _kCategoryGridEdgeInset,
            88,
          ),
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: gridDelegate,
          itemCount: 12,
          itemBuilder: (context, index) => const _ChannelShimmerCard(),
        );
      },
    );
  }
}

// ==========================================
//             HELPER WIDGETS
// ==========================================
class _CategoriesEmptyState extends StatelessWidget {
  final IconData icon;
  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  const _CategoriesEmptyState({
    required this.icon,
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A1C),
                shape: BoxShape.circle,
                border: Border.all(color: const Color(0x1AFFFFFF)),
              ),
              child: Icon(icon, size: 36, color: GoPlayTheme.primary),
            ),
            const SizedBox(height: 16),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: GoPlayType.family,
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: Color(0xAAFFFFFF),
              ),
            ),
            const SizedBox(height: 14),
            TextButton(
              onPressed: onAction,
              style: TextButton.styleFrom(
                foregroundColor: GoPlayTheme.primary,
                backgroundColor: const Color(0xFF222416),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              child: Text(
                actionLabel,
                style: const TextStyle(
                  fontFamily: GoPlayType.family,
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CategoriesErrorState extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const _CategoriesErrorState({
    required this.message,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.error_outline_rounded, size: 40, color: GoPlayTheme.error),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: GoPlayType.family,
                fontSize: 14,
                color: Colors.white70,
              ),
            ),
            const SizedBox(height: 14),
            ElevatedButton(
              onPressed: onRetry,
              style: ElevatedButton.styleFrom(
                backgroundColor: GoPlayTheme.primary,
                foregroundColor: Colors.black,
                elevation: 0,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              child: const Text(
                'Retry',
                style: TextStyle(fontFamily: GoPlayType.family, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ==========================================
//    PILL CATEGORY CARD (2-COLUMN GRID)
// ==========================================
class _CategoryPillCard extends ConsumerStatefulWidget {
  final Category category;
  final int? channelCount;
  final VoidCallback onTap;
  final FocusNode? focusNode;
  final CategoryIconProviderBuilder? iconProviderBuilder;

  const _CategoryPillCard({
    super.key,
    required this.category,
    this.channelCount,
    required this.onTap,
    this.focusNode,
    this.iconProviderBuilder,
  });

  @override
  ConsumerState<_CategoryPillCard> createState() => _CategoryPillCardState();
}

class _CategoryPillCardState extends ConsumerState<_CategoryPillCard> {
  late Category _displayed;
  Category? _pendingCategory;
  String? _loadingUrl;
  ImageStream? _pendingStream;
  ImageStreamListener? _pendingListener;
  ImageProvider? _readyImage;

  @override
  void initState() {
    super.initState();
    _displayed = widget.category;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _prepareIcon();
  }

  @override
  void didUpdateWidget(covariant _CategoryPillCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.category.name != widget.category.name ||
        oldWidget.category.iconUrl != widget.category.iconUrl ||
        oldWidget.iconProviderBuilder != widget.iconProviderBuilder) {
      _prepareIcon();
    }
  }

  void _stopListening() {
    final listener = _pendingListener;
    if (listener != null) _pendingStream?.removeListener(listener);
    _pendingStream = null;
    _pendingListener = null;
    _loadingUrl = null;
    _pendingCategory = null;
  }

  void _prepareIcon() {
    final next = widget.category;
    final url = next.iconUrl?.trim() ?? '';
    if (url.isEmpty) {
      _stopListening();
      _displayed = next;
      _readyImage = null;
      return;
    }
    if (_readyImage != null && (_displayed.iconUrl?.trim() ?? '') == url) {
      _stopListening();
      _displayed = next;
      return;
    }
    if (_loadingUrl == url && _pendingStream != null) {
      _pendingCategory = next;
      return;
    }

    _stopListening();
    _loadingUrl = url;
    _pendingCategory = next;

    final image = widget.iconProviderBuilder?.call(url) ??
        ResizeImage(CachedNetworkImageProvider(url), width: 80, height: 80);
    final stream = image.resolve(createLocalImageConfiguration(context));
    final listener = ImageStreamListener(
      (info, synchronous) {
        info.dispose();
        final committed = _pendingCategory ?? next;
        _stopListening();
        void commit() {
          _displayed = committed;
          _readyImage = image;
        }
        if (synchronous) {
          commit();
        } else if (mounted) {
          setState(commit);
        }
      },
      onError: (Object error, StackTrace? stack) {
        _stopListening();
      },
    );
    _pendingStream = stream;
    _pendingListener = listener;
    stream.addListener(listener);
  }

  @override
  void dispose() {
    _stopListening();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final category = _displayed;
    final catConfig = ref.watch(
      uiConfigProvider.select((c) => c.categoriesScreen),
    );
    final hasIconUrl = category.iconUrl?.trim().isNotEmpty ?? false;
    final visuals = hasIconUrl ? null : CategoryVisuals.resolve(category);
    final count = widget.channelCount;
    final countText = (count != null && count > 0)
        ? '$count ${count == 1 ? 'channel' : 'channels'}'
        : null;

    return TvFocusable(
      focusNode: widget.focusNode,
      onTap: widget.onTap,
      borderRadius: BorderRadius.circular(10),
      focusedScale: 1.03,
      semanticLabel: countText != null
          ? '${category.name}, $countText'
          : category.name,
      child: Container(
        decoration: BoxDecoration(
          color: Theme.of(context).cardColor,
          borderRadius: BorderRadius.circular(10),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          children: [
            // Avatar plate (40x40)
            if (catConfig.showCategoryEmblems) ...[
              RepaintBoundary(
                child: _buildAvatar(context, visuals, hasIconUrl),
              ),
              const SizedBox(width: 10),
            ],

            // Category Name and Channel Count
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    category.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: GoPlayType.family,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFF1F1F1),
                      letterSpacing: -0.2,
                      height: 1.2,
                    ),
                  ),
                  if (catConfig.showCategoryChannelCounts && countText != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      countText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: Color(0x8AFFFFFF),
                        letterSpacing: -0.1,
                        height: 1.1,
                      ),
                    ),
                  ],
                ],
              ),
            ),

            const SizedBox(width: 4),

            // Subtle chevron indicator
            const Icon(
              Icons.chevron_right_rounded,
              size: 16,
              color: Color(0x2EFFFFFF),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAvatar(
    BuildContext context,
    CategoryVisuals? visuals,
    bool hasIconUrl,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final placeholderColor = isDark
        ? const Color(0xFF202226)
        : Theme.of(context).colorScheme.surfaceContainerHighest;

    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: hasIconUrl ? placeholderColor : null,
        gradient: (!hasIconUrl && visuals != null)
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: visuals.gradientColors,
              )
            : null,
        border: Border.all(
          color: const Color(0x24FFFFFF),
          width: 1.0,
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0x28000000),
            blurRadius: 4,
            offset: Offset(0, 1.5),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: _readyImage != null
          ? Image(
              image: _readyImage!,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => const SizedBox.expand(),
            )
          : hasIconUrl
              ? const SizedBox.expand(
                  key: ValueKey('category_icon_neutral_placeholder'),
                )
              : _buildFallbackVisual(visuals!),
    );
  }

  Widget _buildFallbackVisual(CategoryVisuals visuals) {
    if (visuals.isBangladesh) {
      return Center(
        child: Container(
          width: 17,
          height: 17,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            color: Color(0xFFF42A41),
          ),
        ),
      );
    }

    return Center(
      child: Icon(
        visuals.icon,
        size: 19,
        color: visuals.accentColor,
      ),
    );
  }
}

// ==========================================
//    CATEGORY VISUALS RESOLVER
// ==========================================
class CategoryVisuals {
  final IconData icon;
  final List<Color> gradientColors;
  final Color accentColor;
  final bool isBangladesh;

  const CategoryVisuals({
    required this.icon,
    required this.gradientColors,
    required this.accentColor,
    this.isBangladesh = false,
  });

  static CategoryVisuals resolve(Category category) {
    final key = '${category.id} ${category.name}'.toLowerCase();

    if (key.contains('bangla') || key.contains('bangladesh') || key.contains('bd')) {
      return const CategoryVisuals(
        icon: Icons.flag_rounded,
        gradientColors: [Color(0xFF006A4E), Color(0xFF004D38)],
        accentColor: Color(0xFFF42A41),
        isBangladesh: true,
      );
    }
    if (key.contains('kids') || key.contains('cartoon') || key.contains('child') || key.contains('animation')) {
      return const CategoryVisuals(
        icon: Icons.child_care_rounded,
        gradientColors: [Color(0xFFE65100), Color(0xFFFF6D00)],
        accentColor: Color(0xFFFFD54F),
      );
    }
    if (key.contains('kolkata') || key.contains('calcutta')) {
      return const CategoryVisuals(
        icon: Icons.theater_comedy_rounded,
        gradientColors: [Color(0xFFBF360C), Color(0xFFD84315)],
        accentColor: Color(0xFFFF8A65),
      );
    }
    if (key.contains('sports') || key.contains('sport') || key.contains('cricket') || key.contains('football')) {
      return const CategoryVisuals(
        icon: Icons.sports_soccer_rounded,
        gradientColors: [Color(0xFF1B5E20), Color(0xFF00796B)],
        accentColor: GoPlayTheme.primary,
      );
    }
    if (key.contains('hindi') || key.contains('bollywood')) {
      return const CategoryVisuals(
        icon: Icons.movie_filter_rounded,
        gradientColors: [Color(0xFF4A148C), Color(0xFF7B1FA2)],
        accentColor: Color(0xFFFFB300),
      );
    }
    if (key.contains('doc') || key.contains('nature') || key.contains('earth') || key.contains('discovery') || key.contains('geo')) {
      return const CategoryVisuals(
        icon: Icons.public_rounded,
        gradientColors: [Color(0xFF004D40), Color(0xFF00838F)],
        accentColor: Color(0xFF4DD0E1),
      );
    }
    if (key.contains('islam') || key.contains('quran') || key.contains('deen') || key.contains('makkah')) {
      return const CategoryVisuals(
        icon: Icons.brightness_3_rounded,
        gradientColors: [Color(0xFF004D40), Color(0xFF00695C)],
        accentColor: Color(0xFFFFD54F),
      );
    }
    if (key.contains('music') || key.contains('song') || key.contains('audio')) {
      return const CategoryVisuals(
        icon: Icons.music_note_rounded,
        gradientColors: [Color(0xFF880E4F), Color(0xFFC2185B)],
        accentColor: Color(0xFFFF4081),
      );
    }
    if (key.contains('news') || key.contains('khobor') || key.contains('headline')) {
      return const CategoryVisuals(
        icon: Icons.newspaper_rounded,
        gradientColors: [Color(0xFF8E0000), Color(0xFFC62828)],
        accentColor: Color(0xFFFF5252),
      );
    }
    if (key.contains('movie') || key.contains('cinema') || key.contains('film')) {
      return const CategoryVisuals(
        icon: Icons.movie_creation_rounded,
        gradientColors: [Color(0xFFBF360C), Color(0xFFE65100)],
        accentColor: Color(0xFFFFB74D),
      );
    }
    if (key.contains('entertainment') || key.contains('natok') || key.contains('drama')) {
      return const CategoryVisuals(
        icon: Icons.auto_awesome_rounded,
        gradientColors: [Color(0xFF311B92), Color(0xFF512DA8)],
        accentColor: Color(0xFFB388FF),
      );
    }
    if (key.contains('info')) {
      return const CategoryVisuals(
        icon: Icons.lightbulb_rounded,
        gradientColors: [Color(0xFF01579B), Color(0xFF0277BD)],
        accentColor: Color(0xFF40C4FF),
      );
    }
    if (key.contains('radio')) {
      return const CategoryVisuals(
        icon: Icons.radio_rounded,
        gradientColors: [Color(0xFFE64A19), Color(0xFFF57C00)],
        accentColor: Color(0xFFFFAB40),
      );
    }
    if (key.contains('indian') || key.contains('india')) {
      return const CategoryVisuals(
        icon: Icons.live_tv_rounded,
        gradientColors: [Color(0xFFE65100), Color(0xFF1B5E20)],
        accentColor: Color(0xFFFF9933),
      );
    }
    if (key.contains('pakistan') || key.contains('pk')) {
      return const CategoryVisuals(
        icon: Icons.star_rounded,
        gradientColors: [Color(0xFF002811), Color(0xFF01411C)],
        accentColor: Colors.white,
      );
    }
    if (key.contains('nepal')) {
      return const CategoryVisuals(
        icon: Icons.landscape_rounded,
        gradientColors: [Color(0xFF003893), Color(0xFFDC143C)],
        accentColor: Colors.white,
      );
    }
    if (key.contains('ayna') || key.contains('ott') || key.contains('tvlink') || key.contains('iptv')) {
      return const CategoryVisuals(
        icon: Icons.stream_rounded,
        gradientColors: [Color(0xFF192227), Color(0xFF263238)],
        accentColor: GoPlayTheme.primary,
      );
    }

    return const CategoryVisuals(
      icon: Icons.category_rounded,
      gradientColors: [Color(0xFF181A1E), Color(0xFF23252B)],
      accentColor: GoPlayTheme.primary,
    );
  }
}

// ==========================================
//    CHANNEL SHIMMER LOADING SKELETON
// ==========================================
class _ChannelShimmerCard extends StatelessWidget {
  const _ChannelShimmerCard();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: const BorderRadius.all(Radius.circular(10)),
      ),
      child: Center(
        child: SizedBox(
          width: 54,
          height: 54,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: cs.onSurface.withValues(alpha: 0.06),
              shape: BoxShape.circle,
            ),
          ),
        ),
      ),
    );
  }
}
