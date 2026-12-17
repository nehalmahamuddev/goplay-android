import 'dart:math' as math;
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../core/theme.dart';
import '../../../core/typography.dart';
import '../../../models/channel.dart';
import '../../../models/iptv_playlist.dart';
import '../../../providers/iptv_providers.dart';
import '../../../providers/theme_provider.dart';
import '../../../services/playback/iptv_playback_launcher.dart';
import '../../../widgets/tv_focus_wrapper.dart';
import '../../../widgets/tv_modal.dart';

final DateFormat _kEpgTimeFmt = DateFormat('HH:mm');
final RegExp _kBadStatePrefixRegex = RegExp(r'^Bad state:\s*');
const BorderRadius _kSheetTopRadius =
    BorderRadius.vertical(top: Radius.circular(20));
const BorderRadius _kCardRadius = BorderRadius.all(Radius.circular(10));
const BorderRadius _kSmallRadius = BorderRadius.all(Radius.circular(8));
const BorderRadius _kHandleRadius = BorderRadius.all(Radius.circular(2));
const BorderRadius _kBadgeRadius = BorderRadius.all(Radius.circular(4));

/// Quick 3-column category jump bottom sheet replicating `action_tab` (`res/F4.xml`, `context.md` §7.2).
class IptvTabJumpSheet extends ConsumerWidget {
  final List<IptvGroupedCategory> categories;
  final String activeCategoryTitle;
  final ValueChanged<int> onSelectTabIndex;

  const IptvTabJumpSheet({
    super.key,
    required this.categories,
    required this.activeCategoryTitle,
    required this.onSelectTabIndex,
  });

  static Future<void> show(
    BuildContext context, {
    required List<IptvGroupedCategory> categories,
    required String activeCategoryTitle,
    required ValueChanged<int> onSelectTabIndex,
  }) {
    return showAdaptiveSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => IptvTabJumpSheet(
        categories: categories,
        activeCategoryTitle: activeCategoryTitle,
        onSelectTabIndex: onSelectTabIndex,
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final sortByCount = ref.watch(
      iptvSettingsProvider.select((s) => s.sortCategoriesByCount),
    );
    final size = MediaQuery.sizeOf(context);
    final bottomPadding = MediaQuery.paddingOf(context).bottom;
    final activeTitleLower = activeCategoryTitle.toLowerCase();

    const mainAxisExtent = 62.0;
    const mainAxisSpacing = 8.0;
    final rowCount = (categories.length + 2) ~/ 3;
    final naturalGridHeight = rowCount > 0
        ? rowCount * mainAxisExtent + (rowCount - 1) * mainAxisSpacing
        : 0.0;
    final maxGridHeight = math.max(120.0, size.height * 0.78 - 104.0 - bottomPadding);
    final gridHeight = math.min(naturalGridHeight, maxGridHeight);

    final selectedDecoration = BoxDecoration(
      color: accentColor.color.withAlpha(28),
      borderRadius: _kCardRadius,
      border: Border.all(color: accentColor.color, width: 1.4),
    );
    final defaultDecoration = BoxDecoration(
      color: themeMode.cardColor,
      borderRadius: _kCardRadius,
      border: Border.all(color: themeMode.dividerColor, width: 1),
    );
    final selectedTitleStyle = TextStyle(
      fontFamily: GoPlayType.family,
      fontSize: 12,
      fontWeight: FontWeight.w700,
      color: accentColor.color,
    );
    final defaultTitleStyle = TextStyle(
      fontFamily: GoPlayType.family,
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: themeMode.onSurfaceColor,
    );
    final selectedCountStyle = TextStyle(
      fontFamily: GoPlayType.family,
      fontSize: 10.5,
      fontWeight: FontWeight.w600,
      color: accentColor.color,
    );
    final defaultCountStyle = TextStyle(
      fontFamily: GoPlayType.family,
      fontSize: 10.5,
      fontWeight: FontWeight.w600,
      color: themeMode.onSurfaceMutedColor,
    );

    return Container(
      constraints: BoxConstraints(maxHeight: size.height * 0.78),
      decoration: BoxDecoration(
        color: themeMode.surfaceContainerHigh,
        borderRadius: _kSheetTopRadius,
        border: Border(top: BorderSide(color: themeMode.dividerColor)),
      ),
      padding: EdgeInsets.fromLTRB(16, 10, 16, 16 + bottomPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 36,
            height: 4,
            margin: const EdgeInsets.only(bottom: 14),
            decoration: BoxDecoration(
              color: themeMode.dividerColor,
              borderRadius: _kHandleRadius,
            ),
          ),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Categories',
                  style: TextStyle(
                    fontFamily: GoPlayType.family,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: themeMode.onSurfaceColor,
                  ),
                ),
              ),
              InkWell(
                onTap: () {
                  HapticFeedback.selectionClick();
                  ref.read(iptvSettingsProvider.notifier).toggleSortCategoriesByCount();
                },
                borderRadius: _kSmallRadius,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: sortByCount
                        ? accentColor.color.withAlpha(30)
                        : themeMode.cardColor,
                    borderRadius: _kSmallRadius,
                    border: Border.all(
                      color: sortByCount
                          ? accentColor.color
                          : themeMode.dividerColor,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.sort_rounded,
                        size: 15,
                        color: sortByCount
                            ? accentColor.color
                            : themeMode.onSurfaceMutedColor,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        sortByCount ? 'By Count' : 'Default Order',
                        style: TextStyle(
                          fontFamily: GoPlayType.family,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: sortByCount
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
          const SizedBox(height: 12),
          SizedBox(
            height: gridHeight,
            child: GridView.builder(
              cacheExtent: 600,
              addAutomaticKeepAlives: false,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: mainAxisSpacing,
                crossAxisSpacing: 8,
                mainAxisExtent: mainAxisExtent,
              ),
              itemCount: categories.length,
              itemBuilder: (context, index) {
                final group = categories[index];
                final isSelected =
                    group.title.toLowerCase() == activeTitleLower;
                return TvFocusable(
                  key: ValueKey(group.title),
                  autoFocus: isSelected,
                  excludeChildFocus: true,
                  borderRadius: _kCardRadius,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    Navigator.of(context).pop();
                    onSelectTabIndex(index);
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    decoration:
                        isSelected ? selectedDecoration : defaultDecoration,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          group.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: isSelected
                              ? selectedTitleStyle
                              : defaultTitleStyle,
                        ),
                        Text(
                          '${group.count}',
                          style: isSelected
                              ? selectedCountStyle
                              : defaultCountStyle,
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Bookmark Category Selector Dialog (`R.layout.dialog_category_selector` / `res/CE.xml`,
/// `context.md` §7.3).
/// Returns selected categories on Confirm, `null` if cancelled via back arrow, or `['All']`
/// automatically if dismissed by outside tap/back press (matching `ILIlilIi1i.onDismiss`).
class IptvCategorySelectorDialog extends ConsumerStatefulWidget {
  final Channel channel;

  const IptvCategorySelectorDialog({super.key, required this.channel});

  static Future<List<String>?> show(BuildContext context, Channel channel) {
    bool cancelledViaBackIcon = false;
    return showDialog<List<String>>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return Dialog(
          backgroundColor: theme.cardColor,
          insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: theme.dividerColor),
          ),
          child: _CategorySelectorWrapper(
            channel: channel,
            onCancelBack: () {
              cancelledViaBackIcon = true;
              Navigator.of(ctx).pop(const <String>[]);
            },
            onConfirm: (selected) {
              Navigator.of(ctx).pop(selected);
            },
          ),
        );
      },
    ).then((result) {
      if (cancelledViaBackIcon) return null;
      // Outside/system-back dismissal defaults to auto-save in ['All'] (`context.md` §7.3)
      if (result == null) return const ['All'];
      if (result.isEmpty) return null;
      return result;
    });
  }

  @override
  ConsumerState<IptvCategorySelectorDialog> createState() =>
      _IptvCategorySelectorDialogState();
}

class _CategorySelectorWrapper extends StatelessWidget {
  final Channel channel;
  final VoidCallback onCancelBack;
  final ValueChanged<List<String>> onConfirm;

  const _CategorySelectorWrapper({
    required this.channel,
    required this.onCancelBack,
    required this.onConfirm,
  });

  @override
  Widget build(BuildContext context) {
    return _IptvCategorySelectorBody(
      channel: channel,
      onCancelBack: onCancelBack,
      onConfirm: onConfirm,
    );
  }
}

class _IptvCategorySelectorDialogState
    extends ConsumerState<IptvCategorySelectorDialog> {
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

class _IptvCategorySelectorBody extends ConsumerStatefulWidget {
  final Channel channel;
  final VoidCallback onCancelBack;
  final ValueChanged<List<String>> onConfirm;

  const _IptvCategorySelectorBody({
    required this.channel,
    required this.onCancelBack,
    required this.onConfirm,
  });

  @override
  ConsumerState<_IptvCategorySelectorBody> createState() =>
      _IptvCategorySelectorBodyState();
}

class _IptvCategorySelectorBodyState
    extends ConsumerState<_IptvCategorySelectorBody> {
  final Set<String> _selected = <String>{'All'};
  bool _rememberChoice = false;
  final _newCategoryController = TextEditingController();

  @override
  void initState() {
    super.initState();
    final settings = ref.read(iptvSettingsProvider);
    _rememberChoice = settings.rememberBookmarkChoice;
    _selected.addAll(settings.rememberedCategories);
  }

  @override
  void dispose() {
    _newCategoryController.dispose();
    super.dispose();
  }

  Future<void> _showManageCategoriesDialog() async {
    final themeMode = ref.read(activeThemeModeProvider);
    final accentColor = ref.read(activeAccentColorProvider);

    await showDialog<void>(
      context: context,
      builder: (ctx) => Consumer(
        builder: (context, ref, _) {
          final cats = ref.watch(
            iptvSettingsProvider.select((s) => s.bookmarkCategories),
          );
          return AlertDialog(
            backgroundColor: themeMode.surfaceContainerHigh,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: themeMode.dividerColor),
            ),
            title: Text(
              'Manage Bookmark Categories',
              style: TextStyle(color: themeMode.onSurfaceColor, fontSize: 16, fontWeight: FontWeight.w700),
            ),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _newCategoryController,
                          style: TextStyle(color: themeMode.onSurfaceColor, fontSize: 13),
                          decoration: InputDecoration(
                            hintText: 'New category name',
                            hintStyle: TextStyle(color: themeMode.onSurfaceMutedColor, fontSize: 12),
                            isDense: true,
                            filled: true,
                            fillColor: themeMode.cardColor,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(8),
                              borderSide: BorderSide(color: themeMode.dividerColor),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        icon: Icon(Icons.add_circle_rounded, color: accentColor.color),
                        onPressed: () {
                          final name = _newCategoryController.text.trim();
                          if (name.isNotEmpty) {
                            ref.read(iptvSettingsProvider.notifier).addBookmarkCategory(name);
                            _newCategoryController.clear();
                          }
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: ListView.builder(
                      shrinkWrap: true,
                      addAutomaticKeepAlives: false,
                      itemCount: cats.length,
                      itemBuilder: (c, i) {
                        final cat = cats[i];
                        final isAll = cat.toLowerCase() == 'all';
                        return ListTile(
                          key: ValueKey(cat),
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(cat, style: TextStyle(color: themeMode.onSurfaceColor, fontSize: 13.5)),
                          trailing: isAll
                              ? Icon(Icons.lock_outline_rounded, size: 16, color: themeMode.onSurfaceMutedColor)
                              : IconButton(
                                  icon: const Icon(Icons.delete_outline_rounded,
                                      size: 18, color: Color(0xFFFF6B6B)),
                                  onPressed: () {
                                    ref.read(iptvSettingsProvider.notifier).removeBookmarkCategory(cat);
                                    _selected.remove(cat);
                                  },
                                ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text('DONE', style: TextStyle(color: accentColor.color)),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final categories = ref.watch(
      iptvSettingsProvider.select((s) => s.bookmarkCategories),
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconButton(
                icon: Icon(Icons.arrow_back_rounded, color: themeMode.onSurfaceColor, size: 20),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed: widget.onCancelBack,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Save "${widget.channel.name}"',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: GoPlayType.family,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: themeMode.onSurfaceColor,
                  ),
                ),
              ),
              TextButton(
                onPressed: _showManageCategoriesDialog,
                child: Text(
                  'Manage',
                  style: TextStyle(color: accentColor.color, fontSize: 12.5),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: ListView.builder(
              shrinkWrap: true,
              addAutomaticKeepAlives: false,
              itemCount: categories.length,
              itemBuilder: (context, i) {
                final cat = categories[i];
                final isAll = cat.toLowerCase() == 'all';
                final checked = isAll || _selected.contains(cat);
                return CheckboxListTile(
                  key: ValueKey(cat),
                  value: checked,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  activeColor: accentColor.color,
                  checkColor: accentColor.onAccentColor,
                  title: Text(
                    cat,
                    style: TextStyle(color: themeMode.onSurfaceColor, fontSize: 13.5),
                  ),
                  onChanged: isAll
                      ? null
                      : (v) {
                          setState(() {
                            if (v == true) {
                              _selected.add(cat);
                            } else {
                              _selected.remove(cat);
                            }
                          });
                        },
                );
              },
            ),
          ),
          Divider(color: themeMode.dividerColor),
          InkWell(
            onTap: () => setState(() => _rememberChoice = !_rememberChoice),
            borderRadius: BorderRadius.circular(8),
            child: Row(
              children: [
                Checkbox(
                  value: _rememberChoice,
                  activeColor: accentColor.color,
                  checkColor: accentColor.onAccentColor,
                  onChanged: (v) => setState(() => _rememberChoice = v ?? false),
                ),
                Expanded(
                  child: Text(
                    'Remember my choice next time',
                    style: TextStyle(color: themeMode.onSurfaceMutedColor, fontSize: 13),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          ElevatedButton(
            onPressed: () async {
              final list = _selected.toList();
              if (!list.any((e) => e.toLowerCase() == 'all')) {
                list.add('All');
              }
              await ref.read(iptvSettingsProvider.notifier).saveBookmarkChoice(
                    remember: _rememberChoice,
                    categories: list,
                  );
              widget.onConfirm(list);
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: accentColor.color,
              foregroundColor: accentColor.onAccentColor,
              padding: const EdgeInsets.symmetric(vertical: 12),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            child: const Text(
              'CONFIRM',
              style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}

/// Long-press `EpgInfoBottomSheet` (`R.layout.dialog_epg_info_bottom_sheet` / `res/2o.xml`,
/// `context.md` §8.2) constrained to 70% max screen height, showing Upcoming/Live before Past
/// programmes along with full stream metadata & playback actions.
class IptvEpgInfoBottomSheet extends ConsumerWidget {
  final Channel channel;
  final List<IptvEpgProgramme> programmes;
  final VoidCallback onPlay;

  const IptvEpgInfoBottomSheet({
    super.key,
    required this.channel,
    required this.programmes,
    required this.onPlay,
  });

  static Future<void> show(
    BuildContext context, {
    required Channel channel,
    required List<IptvEpgProgramme> programmes,
    required VoidCallback onPlay,
  }) {
    return showAdaptiveSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => IptvEpgInfoBottomSheet(
        channel: channel,
        programmes: programmes,
        onPlay: onPlay,
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final now = DateTime.now();
    final size = MediaQuery.sizeOf(context);
    final bottomPadding = MediaQuery.paddingOf(context).bottom;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final logoCachePx = (36 * dpr).round().clamp(36, 256);

    // Single-pass partition: upcoming/live programmes before past programmes (`context.md` §8.2)
    final upcoming = <IptvEpgProgramme>[];
    final past = <IptvEpgProgramme>[];
    for (final p in programmes) {
      if (p.isUpcomingAt(now)) {
        upcoming.add(p);
      } else {
        past.add(p);
      }
    }
    final ordered = upcoming.isEmpty
        ? past
        : (past.isEmpty ? upcoming : [...upcoming, ...past]);

    final logoUrl = channel.logo?.trim();
    final initialsFallback = Center(
      child: Text(
        channel.initials,
        style: const TextStyle(
          fontWeight: FontWeight.w800,
          color: Colors.black87,
        ),
      ),
    );
    final titleStyle = TextStyle(
      fontFamily: GoPlayType.family,
      fontSize: 13,
      fontWeight: FontWeight.w600,
      color: themeMode.onSurfaceColor,
    );
    final descStyle = TextStyle(
      fontSize: 11.5,
      color: themeMode.onSurfaceMutedColor,
    );
    final liveDecoration = BoxDecoration(
      color: const Color(0xFF1A2622),
      borderRadius: _kCardRadius,
      border: Border.all(color: const Color(0xFF32D74B)),
    );
    final normalDecoration = BoxDecoration(
      color: themeMode.cardColor,
      borderRadius: _kCardRadius,
      border: Border.all(color: themeMode.dividerColor),
    );
    final pastBadgeDecoration = BoxDecoration(
      color: themeMode.dividerColor.withAlpha(80),
      borderRadius: _kBadgeRadius,
    );

    return Container(
      constraints: BoxConstraints(maxHeight: size.height * 0.70),
      decoration: BoxDecoration(
        color: themeMode.surfaceContainerHigh,
        borderRadius: _kSheetTopRadius,
        border: Border(top: BorderSide(color: themeMode.dividerColor)),
      ),
      padding: EdgeInsets.fromLTRB(16, 10, 16, 16 + bottomPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: themeMode.dividerColor,
                borderRadius: _kHandleRadius,
              ),
            ),
          ),

          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: const BoxDecoration(
                  color: Colors.white,
                  borderRadius: _kSmallRadius,
                ),
                padding: const EdgeInsets.all(4),
                child: logoUrl != null && logoUrl.isNotEmpty
                    ? CachedNetworkImage(
                        imageUrl: logoUrl,
                        fit: BoxFit.contain,
                        memCacheWidth: logoCachePx,
                        memCacheHeight: logoCachePx,
                        fadeInDuration: Duration.zero,
                        fadeOutDuration: Duration.zero,
                        placeholder: (_, _) => initialsFallback,
                        errorWidget: (_, _, _) => initialsFallback,
                      )
                    : initialsFallback,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      channel.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: themeMode.onSurfaceColor,
                      ),
                    ),
                    Text(
                      'Item information • ${channel.category ?? "Undefined"}',
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 12,
                        color: themeMode.onSurfaceMutedColor,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: Icon(Icons.info_outline_rounded, color: accentColor.color),
                tooltip: 'Channel Metadata',
                onPressed: () {
                  Navigator.of(context).pop();
                  IptvChannelInfoListSheet.show(context, channel);
                },
              ),
            ],
          ),
          const SizedBox(height: 12),
          Divider(height: 1, color: themeMode.dividerColor),
          const SizedBox(height: 10),

          Flexible(
            child: ordered.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.tv_off_rounded,
                            color: themeMode.onSurfaceMutedColor, size: 34),
                        const SizedBox(height: 8),
                        Text(
                          'No TV guide available',
                          style: TextStyle(
                            fontFamily: GoPlayType.family,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: themeMode.onSurfaceMutedColor,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          channel.streamUrl,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: themeMode.onSurfaceMutedColor.withAlpha(140),
                          ),
                        ),
                      ],
                    ),
                  )
                : ListView.separated(
                    shrinkWrap: true,
                    cacheExtent: 600,
                    addAutomaticKeepAlives: false,
                    itemCount: ordered.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, idx) {
                      final p = ordered[idx];
                      final isLive = p.isLiveAt(now);
                      final isUpcoming = !isLive && p.isUpcomingAt(now);
                      return Container(
                        key: ValueKey(
                          '${p.startTime.millisecondsSinceEpoch}_${p.title}',
                        ),
                        padding: const EdgeInsets.all(10),
                        decoration: isLive ? liveDecoration : normalDecoration,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 2),
                                  decoration: isLive
                                      ? const BoxDecoration(
                                          color: Color(0x2232D74B),
                                          borderRadius: _kBadgeRadius,
                                        )
                                      : isUpcoming
                                          ? const BoxDecoration(
                                              color: Color(0x22FFD54F),
                                              borderRadius: _kBadgeRadius,
                                            )
                                          : pastBadgeDecoration,
                                  child: Text(
                                    '${_kEpgTimeFmt.format(p.startTime)} - ${_kEpgTimeFmt.format(p.stopTime)}',
                                    style: TextStyle(
                                      fontFamily: GoPlayType.family,
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w700,
                                      color: isLive
                                          ? const Color(0xFF32D74B)
                                          : isUpcoming
                                              ? const Color(0xFFFFD54F)
                                              : themeMode.onSurfaceMutedColor,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                if (isLive)
                                  const Text(
                                    'LIVE',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF32D74B),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 5),
                            Text(p.title, style: titleStyle),
                            if (p.description != null && p.description!.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(
                                p.description!,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: descStyle,
                              ),
                            ],
                            if (isLive) ...[
                              const SizedBox(height: 6),
                              ClipRRect(
                                borderRadius: _kHandleRadius,
                                child: LinearProgressIndicator(
                                  value: p.progressAt(now),
                                  minHeight: 3,
                                  backgroundColor: themeMode.dividerColor,
                                  valueColor: const AlwaysStoppedAnimation<Color>(
                                    Color(0xFF32D74B),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
          ),

          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: channel.streamUrl));
                    if (context.mounted) {
                      Navigator.of(context).pop();
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Stream URL copied to clipboard'),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                    }
                  },
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: const Text('COPY URL'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: themeMode.onSurfaceColor,
                    side: BorderSide(color: themeMode.dividerColor),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 2,
                child: ElevatedButton.icon(
                  onPressed: () {
                    Navigator.of(context).pop();
                    onPlay();
                  },
                  icon: const Icon(Icons.play_arrow_rounded, size: 20),
                  label: const Text('PLAY NOW'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: accentColor.color,
                    foregroundColor: accentColor.onAccentColor,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Raw channel metadata sheet replicating `R.layout.dialog_info_list` (`res/RQ.xml` + `res/M-.xml`),
/// launched from the `@id/infoItems` button in List view (`context.md` §6.1).
class IptvChannelInfoListSheet extends ConsumerWidget {
  final Channel channel;

  const IptvChannelInfoListSheet({super.key, required this.channel});

  static Future<void> show(BuildContext context, Channel channel) {
    return showAdaptiveSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => IptvChannelInfoListSheet(channel: channel),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final entries = <MapEntry<String, String>>[
      MapEntry('Title', channel.name),
      MapEntry('Group', channel.category ?? 'Undefined'),
      if (channel.tvgId != null && channel.tvgId!.isNotEmpty)
        MapEntry('TVG ID', channel.tvgId!),
      if (channel.tvgUrl != null && channel.tvgUrl!.isNotEmpty)
        MapEntry('TVG URL', channel.tvgUrl!),
      MapEntry('Stream URL', channel.streamUrl),
      if (channel.hasDrm) ...[
        MapEntry('DRM Scheme', channel.drm!.type.name),
        if (channel.drm?.manifestType != null)
          MapEntry('Manifest Type', channel.drm!.manifestType!),
        if (channel.drm?.kid != null) MapEntry('Key ID (KID)', channel.drm!.kid!),
        if (channel.drm?.key != null) MapEntry('DRM Key', channel.drm!.key!),
        if (channel.drm?.licenseUrl != null)
          MapEntry('License URL', channel.drm!.licenseUrl!),
      ],
      for (final h in channel.headers.entries)
        MapEntry('Header: ${h.key}', h.value.toString()),
    ];

    final size = MediaQuery.sizeOf(context);
    final bottomPadding = MediaQuery.paddingOf(context).bottom;

    return Container(
      constraints: BoxConstraints(maxHeight: size.height * 0.72),
      decoration: BoxDecoration(
        color: themeMode.surfaceContainerHigh,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        border: Border(top: BorderSide(color: themeMode.dividerColor)),
      ),
      padding: EdgeInsets.fromLTRB(18, 12, 18, 18 + bottomPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                color: themeMode.dividerColor,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          Text(
            'Stream Information',
            style: TextStyle(
              fontFamily: GoPlayType.family,
              fontSize: 17,
              fontWeight: FontWeight.w700,
              color: themeMode.onSurfaceColor,
            ),
          ),
          const SizedBox(height: 12),
          Flexible(
            child: ListView.separated(
              shrinkWrap: true,
              addAutomaticKeepAlives: false,
              itemCount: entries.length,
              separatorBuilder: (_, _) =>
                  Divider(height: 1, color: themeMode.dividerColor),
              itemBuilder: (context, idx) {
                final item = entries[idx];
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 105,
                        child: Text(
                          item.key,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: themeMode.onSurfaceMutedColor,
                          ),
                        ),
                      ),
                      Expanded(
                        child: SelectableText(
                          item.value,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11.5,
                            color: themeMode.onSurfaceColor,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: Icon(Icons.copy_rounded,
                            size: 16, color: accentColor.color),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: item.value));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('${item.key} copied'),
                                duration: const Duration(seconds: 1),
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                          }
                        },
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Bookmarks viewer & category filter sheet accessible from the `/iptv` page.
class IptvBookmarksSheet extends ConsumerStatefulWidget {
  final Future<void> Function(Channel ch, List<Channel> scope) onPlayChannel;

  const IptvBookmarksSheet({super.key, required this.onPlayChannel});

  static Future<void> show(
    BuildContext context, {
    required Future<void> Function(Channel ch, List<Channel> scope) onPlayChannel,
  }) {
    return showAdaptiveSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => IptvBookmarksSheet(onPlayChannel: onPlayChannel),
    );
  }

  @override
  ConsumerState<IptvBookmarksSheet> createState() => _IptvBookmarksSheetState();
}

class _IptvBookmarksSheetState extends ConsumerState<IptvBookmarksSheet> {
  String _selectedCat = 'All';
  Map<String, IptvBookmarkItem>? _cachedSourceMap;
  String? _cachedSelectedCat;
  List<IptvBookmarkItem> _cachedItems = const [];
  List<Channel> _cachedScope = const [];

  void _syncFilteredCache(Map<String, IptvBookmarkItem> bookmarksMap) {
    if (identical(_cachedSourceMap, bookmarksMap) &&
        _cachedSelectedCat == _selectedCat) {
      return;
    }
    _cachedSourceMap = bookmarksMap;
    _cachedSelectedCat = _selectedCat;

    final selectedLower = _selectedCat.toLowerCase();
    final isAll = selectedLower == 'all';
    final filtered = <IptvBookmarkItem>[
      for (final b in bookmarksMap.values)
        if (isAll || b.categories.any((c) => c.toLowerCase() == selectedLower))
          b,
    ]..sort((a, b) => b.savedAt.compareTo(a.savedAt));

    _cachedItems = filtered;
    _cachedScope = [for (final e in filtered) e.channel];
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final bookmarksMap = ref.watch(iptvBookmarksProvider);
    final categories = ref.watch(
      iptvSettingsProvider.select((s) => s.bookmarkCategories),
    );
    _syncFilteredCache(bookmarksMap);
    final items = _cachedItems;
    final scope = _cachedScope;

    final size = MediaQuery.sizeOf(context);
    final bottomPadding = MediaQuery.paddingOf(context).bottom;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final logoCachePx = (34 * dpr).round().clamp(34, 256);
    final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final rowExtent = textScale <= 1.15 ? 80.0 : (80.0 * textScale).ceilToDouble();
    final maxListHeight = math.max(140.0, size.height * 0.80 - 150.0 - bottomPadding);
    final listHeight = math.min(items.length * rowExtent, maxListHeight);
    final selectedCatLower = _selectedCat.toLowerCase();

    final cardDecoration = BoxDecoration(
      color: themeMode.cardColor,
      borderRadius: _kCardRadius,
      border: Border.all(color: themeMode.dividerColor),
    );
    final titleStyle = TextStyle(
      color: themeMode.onSurfaceColor,
      fontWeight: FontWeight.w700,
      fontSize: 13.5,
    );
    final subtitleStyle = TextStyle(
      color: themeMode.onSurfaceMutedColor,
      fontSize: 11.5,
    );

    return Container(
      constraints: BoxConstraints(maxHeight: size.height * 0.80),
      decoration: BoxDecoration(
        color: themeMode.surfaceContainerHigh,
        borderRadius: _kSheetTopRadius,
        border: Border(top: BorderSide(color: themeMode.dividerColor)),
      ),
      padding: EdgeInsets.fromLTRB(16, 10, 16, 16 + bottomPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                color: themeMode.dividerColor,
                borderRadius: _kHandleRadius,
              ),
            ),
          ),
          Row(
            children: [
              Icon(Icons.bookmarks_rounded, color: accentColor.color, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Bookmarked Channels (${bookmarksMap.length})',
                  style: TextStyle(
                    fontFamily: GoPlayType.family,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: themeMode.onSurfaceColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 34,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              addAutomaticKeepAlives: false,
              itemCount: categories.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, idx) {
                final cat = categories[idx];
                final selected = cat.toLowerCase() == selectedCatLower;
                return ChoiceChip(
                  key: ValueKey(cat),
                  label: Text(cat),
                  selected: selected,
                  onSelected: (_) {
                    if (_selectedCat != cat) {
                      setState(() => _selectedCat = cat);
                    }
                  },
                  selectedColor: accentColor.color,
                  backgroundColor: themeMode.cardColor,
                  labelStyle: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: selected ? accentColor.onAccentColor : themeMode.onSurfaceMutedColor,
                  ),
                  side: BorderSide(
                    color: selected ? accentColor.color : themeMode.dividerColor,
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 12),
          if (items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 36),
              child: Center(
                child: Text(
                  'No bookmarked IPTV channels yet.\nTap the heart icon on any channel to save it here.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: themeMode.onSurfaceMutedColor, fontSize: 13),
                ),
              ),
            )
          else
            SizedBox(
              height: listHeight,
              child: ListView.builder(
                key: PageStorageKey<String>('iptv_bookmarks_$_selectedCat'),
                itemExtent: rowExtent,
                cacheExtent: 800,
                addAutomaticKeepAlives: false,
                itemCount: items.length,
                itemBuilder: (context, idx) {
                  final bm = items[idx];
                  final ch = bm.channel;
                  final logoUrl = ch.logo?.trim();
                  final fallback = Center(
                    child: Text(
                      ch.initials,
                      style: const TextStyle(
                        fontWeight: FontWeight.w800,
                        color: Colors.black87,
                      ),
                    ),
                  );
                  return Padding(
                    key: ValueKey(ch.id),
                    padding: const EdgeInsets.only(bottom: 8),
                    child: InkWell(
                      onTap: () {
                        Navigator.of(context).pop();
                        widget.onPlayChannel(ch, scope);
                      },
                      borderRadius: _kCardRadius,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 10),
                        decoration: cardDecoration,
                        child: Row(
                          children: [
                            Container(
                              width: 42,
                              height: 42,
                              decoration: const BoxDecoration(
                                color: Colors.white,
                                borderRadius: _kSmallRadius,
                              ),
                              padding: const EdgeInsets.all(4),
                              child: logoUrl != null && logoUrl.isNotEmpty
                                  ? CachedNetworkImage(
                                      imageUrl: logoUrl,
                                      fit: BoxFit.contain,
                                      memCacheWidth: logoCachePx,
                                      memCacheHeight: logoCachePx,
                                      fadeInDuration: Duration.zero,
                                      fadeOutDuration: Duration.zero,
                                      placeholder: (_, _) => fallback,
                                      errorWidget: (_, _, _) => fallback,
                                    )
                                  : fallback,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Text(
                                    ch.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: titleStyle,
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${bm.playlistName} • ${bm.categories.join(", ")}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: subtitleStyle,
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints(
                                minWidth: 40,
                                minHeight: 40,
                              ),
                              icon: const Icon(
                                Icons.delete_outline_rounded,
                                color: Color(0xFFFF6B6B),
                                size: 20,
                              ),
                              onPressed: () => ref
                                  .read(iptvBookmarksProvider.notifier)
                                  .removeBookmark(ch.id),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// Lazy season & episode picker for Xtream Codes Series entries resolved on
/// tap via `get_series_info` without bloating initial playlist sync.
class IptvSeriesEpisodesSheet extends ConsumerStatefulWidget {
  final IptvPlaylist playlist;
  final Channel seriesChannel;

  const IptvSeriesEpisodesSheet({
    super.key,
    required this.playlist,
    required this.seriesChannel,
  });

  static Future<void> show(
    BuildContext context, {
    required IptvPlaylist playlist,
    required Channel seriesChannel,
  }) {
    return showAdaptiveSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => IptvSeriesEpisodesSheet(
        playlist: playlist,
        seriesChannel: seriesChannel,
      ),
    );
  }

  @override
  ConsumerState<IptvSeriesEpisodesSheet> createState() =>
      _IptvSeriesEpisodesSheetState();
}

class _IptvSeriesEpisodesSheetState
    extends ConsumerState<IptvSeriesEpisodesSheet> {
  late Future<List<XtreamSeriesSeason>> _seasonsFuture;
  int _selectedSeasonIdx = 0;

  @override
  void initState() {
    super.initState();
    _seasonsFuture = ref.read(iptvRepositoryProvider).loadXtreamSeriesSeasons(
          widget.playlist,
          widget.seriesChannel,
        );
  }

  void _retry() {
    setState(() {
      _selectedSeasonIdx = 0;
      _seasonsFuture = ref.read(iptvRepositoryProvider).loadXtreamSeriesSeasons(
            widget.playlist,
            widget.seriesChannel,
          );
    });
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final bottomPadding = MediaQuery.paddingOf(context).bottom;

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.78,
      ),
      decoration: BoxDecoration(
        color: themeMode.surfaceContainerHigh,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        border: Border(top: BorderSide(color: themeMode.dividerColor)),
      ),
      padding: EdgeInsets.fromLTRB(16, 12, 16, 16 + bottomPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: themeMode.dividerColor,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          Row(
            children: [
              Icon(Icons.video_library_rounded,
                  color: accentColor.color, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  widget.seriesChannel.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: GoPlayType.family,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: themeMode.onSurfaceColor,
                  ),
                ),
              ),
              IconButton(
                icon: Icon(Icons.close_rounded,
                    color: themeMode.onSurfaceMutedColor),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Flexible(
            child: FutureBuilder<List<XtreamSeriesSeason>>(
              future: _seasonsFuture,
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 40),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(color: accentColor.color),
                        const SizedBox(height: 12),
                        Text(
                          'Loading seasons & episodes...',
                          style: TextStyle(
                            color: themeMode.onSurfaceMutedColor,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  );
                }

                if (snapshot.hasError) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 28),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.error_outline_rounded,
                            color: GoPlayTheme.error, size: 36),
                        const SizedBox(height: 8),
                        Text(
                          'Could not load episodes',
                          style: TextStyle(
                            color: themeMode.onSurfaceColor,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          snapshot.error
                              .toString()
                              .replaceFirst(_kBadStatePrefixRegex, ''),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: themeMode.onSurfaceMutedColor,
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _retry,
                          icon: const Icon(Icons.refresh_rounded, size: 16),
                          label: const Text('Retry'),
                        ),
                      ],
                    ),
                  );
                }

                final seasons = snapshot.data ?? const [];
                if (seasons.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 32),
                    child: Text(
                      'No playable episodes returned for this series.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: themeMode.onSurfaceMutedColor,
                        fontSize: 13,
                      ),
                    ),
                  );
                }

                final safeSeasonIdx =
                    _selectedSeasonIdx.clamp(0, seasons.length - 1);
                final activeSeason = seasons[safeSeasonIdx];
                final seasonScope = activeSeason.episodes
                    .map((e) => e.playableChannel)
                    .toList(growable: false);

                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (seasons.length > 1) ...[
                      SizedBox(
                        height: 36,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: seasons.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
                          itemBuilder: (_, idx) {
                            final selected = idx == safeSeasonIdx;
                            return ChoiceChip(
                              label: Text(seasons[idx].name),
                              selected: selected,
                              selectedColor:
                                  accentColor.color.withValues(alpha: 0.2),
                              labelStyle: TextStyle(
                                fontSize: 12,
                                fontWeight: selected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: selected
                                    ? accentColor.color
                                    : themeMode.onSurfaceColor,
                              ),
                              onSelected: (_) =>
                                  setState(() => _selectedSeasonIdx = idx),
                            );
                          },
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        cacheExtent: 600,
                        addAutomaticKeepAlives: false,
                        itemCount: activeSeason.episodes.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (ctx, idx) {
                          final ep = activeSeason.episodes[idx];
                          return TvFocusable(
                            key: ValueKey(ep.playableChannel.id),
                            excludeChildFocus: true,
                            borderRadius: _kCardRadius,
                            onTap: () async {
                              Navigator.of(ctx).pop();
                              await launchIptvChannelPlayback(
                                context,
                                ref,
                                channel: ep.playableChannel,
                                scopeChannels: seasonScope,
                              );
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: themeMode.cardColor,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: themeMode.dividerColor,
                                ),
                              ),
                              child: Row(
                                children: [
                                  CircleAvatar(
                                    radius: 16,
                                    backgroundColor: accentColor.color
                                        .withValues(alpha: 0.16),
                                    child: Text(
                                      'E${ep.episodeNumber}',
                                      style: TextStyle(
                                        color: accentColor.color,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          ep.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: themeMode.onSurfaceColor,
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        if (ep.duration != null)
                                          Text(
                                            ep.duration!,
                                            style: TextStyle(
                                              color:
                                                  themeMode.onSurfaceMutedColor,
                                              fontSize: 11.5,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  Icon(
                                    Icons.play_arrow_rounded,
                                    color: accentColor.color,
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
