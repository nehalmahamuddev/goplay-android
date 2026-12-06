import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme.dart';
import '../../../core/typography.dart';
import '../../../providers/app_providers.dart';
import '../../../widgets/tv_focus_wrapper.dart';
import '../skeletons/home_skeletons.dart';

/// Shared Sport Category Filter Strip (`All`, `Football`, `Cricket`, etc.)
/// displaying category logos/icons and live match counts (`base (3).apk` `Ll4/m`).
class HomeSportCategoryFilterChips extends ConsumerWidget {
  final bool isHome;
  final double height;
  final EdgeInsetsGeometry padding;
  final bool? showCounts;

  const HomeSportCategoryFilterChips({
    super.key,
    this.isHome = true,
    this.height = 34.0,
    this.padding = const EdgeInsets.symmetric(horizontal: 10),
    this.showCounts,
  });

  Widget _buildLeadingIcon(
    SportCategoryGroup group,
    bool isSelected,
    Color textColor,
  ) {
    final logoUrl = group.logoUrl;
    if (logoUrl != null && logoUrl.isNotEmpty) {
      return ClipOval(
        child: Image.network(
          logoUrl,
          width: 15,
          height: 15,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => Icon(
            getSportCategoryIcon(group.name),
            size: 13.5,
            color: textColor,
          ),
        ),
      );
    }
    return Icon(
      getSportCategoryIcon(group.name),
      size: 13.5,
      color: textColor,
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final groupsAsync = ref.watch(sportCategoryGroupsProvider);
    final selectedSport = ref.watch(selectedSportFilterProvider);
    final showIcons = ref.watch(showSportCategoryIconsProvider);
    final showCountersPref = ref.watch(showSportCategoryCountersProvider);
    final effectiveShowCounts = showCounts ?? showCountersPref;
    final uiConfig = ref.watch(uiConfigProvider);

    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final hasOverride = uiConfig.componentStyles.categoryChips.useCustomOverride;
    final activeBg = hasOverride
        ? GoPlayTheme.parseHex(uiConfig.resolveCategoryChipActiveBg(isHome: isHome))
        : cs.primary;
    final inactiveBg = hasOverride
        ? GoPlayTheme.parseHex(uiConfig.resolveCategoryChipInactiveBg(isHome: isHome))
        : (isHome
            ? theme.cardColor
            : (isDark
                ? Color.alphaBlend(
                    cs.primary.withValues(alpha: 0.09),
                    cs.surfaceContainerHigh,
                  )
                : Color.alphaBlend(
                    cs.primary.withValues(alpha: 0.06),
                    cs.surfaceContainerHigh,
                  )));
    final activeTextColor = hasOverride
        ? GoPlayTheme.parseHex(
            uiConfig.resolveCategoryChipActiveTextColor(isHome: isHome),
          )
        : cs.onPrimary;
    final inactiveTextColor = hasOverride
        ? GoPlayTheme.parseHex(
            uiConfig.resolveCategoryChipInactiveTextColor(isHome: isHome),
          )
        : (isHome
            ? cs.onSurface
            : (isDark
                ? cs.onSurface.withValues(alpha: 0.88)
                : cs.onSurface.withValues(alpha: 0.75)));
    final chipRadius = uiConfig.resolveCategoryChipRadius(isHome: isHome);

    return groupsAsync.when(
      data: (groups) {
        return SizedBox(
          height: height,
          child: ListView.separated(
            padding: padding,
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            addRepaintBoundaries: false,
            addAutomaticKeepAlives: false,
            itemCount: groups.length,
            separatorBuilder: (context, index) => const SizedBox(width: 8),
            itemBuilder: (context, index) {
              final group = groups[index];
              final isSelected =
                  selectedSport.toLowerCase() == group.name.toLowerCase();
              final textColor = isSelected ? activeTextColor : inactiveTextColor;

              return TvFocusable(
                borderRadius: BorderRadius.circular(chipRadius),
                onTap: () {
                  ref
                      .read(selectedSportFilterProvider.notifier)
                      .select(group.name);
                },
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  curve: Curves.easeInOut,
                  padding: EdgeInsets.symmetric(
                    horizontal: showIcons ? 10 : 14,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: isSelected ? activeBg : inactiveBg,
                    borderRadius: BorderRadius.circular(chipRadius),
                  ),
                  child: Center(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (showIcons) ...[
                          _buildLeadingIcon(group, isSelected, textColor),
                          const SizedBox(width: 5),
                        ],
                        Text(
                          group.name,
                          style: TextStyle(
                            fontFamily: GoPlayType.family,
                            fontSize: GoPlayType.sm,
                            fontWeight:
                                isSelected ? FontWeight.w700 : FontWeight.w500,
                            color: textColor,
                            height: GoPlayType.leadingSnug,
                          ),
                        ),
                        if (effectiveShowCounts && group.totalCount > 0) ...[
                          const SizedBox(width: 5),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: textColor.withValues(
                                alpha: isSelected ? 0.16 : 0.10,
                              ),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              '${group.totalCount}',
                              style: TextStyle(
                                fontFamily: GoPlayType.family,
                                fontSize: 10.0,
                                fontWeight: FontWeight.w700,
                                color: textColor,
                                height: 1.1,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
      loading: () => isHome ? const ChipsSkeleton() : SizedBox(height: height),
      error: (err, stack) => const SizedBox.shrink(),
    );
  }
}

