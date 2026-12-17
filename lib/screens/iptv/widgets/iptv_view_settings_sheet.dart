import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/typography.dart';
import '../../../models/app_theme_options.dart';
import '../../../models/iptv_playlist.dart';
import '../../../providers/iptv_providers.dart';
import '../../../providers/theme_provider.dart';
import '../../../widgets/tv_modal.dart';

/// Theme-aware bottom sheet for switching List / Grid / Poster / Square modes,
/// tuning Columns & Poster Aspect Ratio, and resetting per-playlist or global
/// view customization.
class IptvViewSettingsSheet extends ConsumerWidget {
  final String playlistId;

  const IptvViewSettingsSheet({super.key, required this.playlistId});

  static Future<void> show(BuildContext context, String playlistId) {
    return showAdaptiveSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => IptvViewSettingsSheet(playlistId: playlistId),
    );
  }

  int _maxColumnsForWidth(double widthDp) {
    final base = (widthDp / 120.0).floor().clamp(1, 10);
    return base + 3;
  }

  Future<void> _confirmReset(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final themeMode = ref.read(activeThemeModeProvider);
    final accentColor = ref.read(activeAccentColorProvider);
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: themeMode.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: themeMode.dividerColor),
        ),
        title: Text(
          'Reset View Settings',
          style: TextStyle(
            fontFamily: GoPlayType.family,
            color: themeMode.onSurfaceColor,
            fontWeight: FontWeight.w700,
            fontSize: 16,
          ),
        ),
        content: Text(
          'Reset layout customization for only this playlist or across all saved playlists?',
          style: TextStyle(
            fontFamily: GoPlayType.family,
            color: themeMode.onSurfaceVariantColor,
            fontSize: 13,
            height: 1.4,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(
              'CANCEL',
              style: TextStyle(color: themeMode.onSurfaceMutedColor),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('this'),
            child: Text(
              'RESET THIS ONLY',
              style: TextStyle(
                color: accentColor.color,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop('all'),
            style: ElevatedButton.styleFrom(
              backgroundColor: accentColor.color,
              foregroundColor: accentColor.onAccentColor,
            ),
            child: const Text(
              'RESET ALL',
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
          ),
        ],
      ),
    );

    if (action == 'this') {
      await ref.read(iptvViewConfigsProvider.notifier).resetPlaylist(playlistId);
    } else if (action == 'all') {
      await ref.read(iptvViewConfigsProvider.notifier).resetAll();
    }
  }

  static const _sheetRadius = BorderRadius.vertical(top: Radius.circular(20));
  static const _handleRadius = BorderRadius.all(Radius.circular(2));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final config = ref.watch(iptvViewConfigForPlaylistProvider(playlistId));
    final widthDp = MediaQuery.sizeOf(context).width;
    final bottomPadding = MediaQuery.paddingOf(context).bottom;
    final maxCols = _maxColumnsForWidth(widthDp);
    final clampedSpan = config.spanCount.clamp(1, maxCols);
    final clampedRatioIndex = config.posterRatioIndex.clamp(0, 8);
    final ratioPreset = IptvPosterRatioPreset.byIndex(clampedRatioIndex);

    final columnsEnabled = config.mode == IptvDisplayMode.poster ||
        config.mode == IptvDisplayMode.square;
    final ratioEnabled = config.mode == IptvDisplayMode.poster;
    final sliderTheme = SliderTheme.of(context).copyWith(
      activeTrackColor: accentColor.color,
      inactiveTrackColor: themeMode.dividerColor,
      thumbColor: accentColor.color,
      overlayColor: accentColor.color.withValues(alpha: 0.2),
    );

    return Container(
      decoration: BoxDecoration(
        color: themeMode.surfaceContainerHigh,
        borderRadius: _sheetRadius,
        border: Border(
          top: BorderSide(color: themeMode.dividerColor, width: 1),
        ),
      ),
      padding: EdgeInsets.fromLTRB(20, 12, 20, 20 + bottomPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 16),
              decoration: BoxDecoration(
                color: themeMode.dividerColor,
                borderRadius: _handleRadius,
              ),
            ),
          ),

          Row(
            children: [
              Expanded(
                child: Text(
                  'View Settings',
                  style: TextStyle(
                    fontFamily: GoPlayType.family,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: themeMode.onSurfaceColor,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: () => _confirmReset(context, ref),
                icon: Icon(
                  Icons.restart_alt_rounded,
                  size: 17,
                  color: accentColor.color,
                ),
                label: Text(
                  'Reset',
                  style: TextStyle(
                    fontFamily: GoPlayType.family,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: accentColor.color,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          Text(
            'DISPLAY MODE',
            style: TextStyle(
              fontFamily: GoPlayType.family,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: themeMode.onSurfaceMutedColor,
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 10),

          Row(
            children: [
              _ModeChip(
                icon: Icons.view_list_rounded,
                label: 'List',
                selected: config.mode == IptvDisplayMode.list,
                themeMode: themeMode,
                accentColor: accentColor,
                onTap: () => _updateMode(ref, config, IptvDisplayMode.list),
              ),
              const SizedBox(width: 8),
              _ModeChip(
                icon: Icons.grid_view_rounded,
                label: 'Grid',
                selected: config.mode == IptvDisplayMode.grid,
                themeMode: themeMode,
                accentColor: accentColor,
                onTap: () => _updateMode(ref, config, IptvDisplayMode.grid),
              ),
              const SizedBox(width: 8),
              _ModeChip(
                icon: Icons.stay_current_portrait_rounded,
                label: 'Poster',
                selected: config.mode == IptvDisplayMode.poster,
                themeMode: themeMode,
                accentColor: accentColor,
                onTap: () => _updateMode(ref, config, IptvDisplayMode.poster),
              ),
              const SizedBox(width: 8),
              _ModeChip(
                icon: Icons.crop_square_rounded,
                label: 'Square',
                selected: config.mode == IptvDisplayMode.square,
                themeMode: themeMode,
                accentColor: accentColor,
                onTap: () => _updateMode(ref, config, IptvDisplayMode.square),
              ),
            ],
          ),
          const SizedBox(height: 18),

          Opacity(
            opacity: columnsEnabled ? 1.0 : 0.42,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Columns',
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: themeMode.onSurfaceColor,
                      ),
                    ),
                    Text(
                      columnsEnabled
                          ? '$clampedSpan columns'
                          : (config.mode == IptvDisplayMode.list
                              ? '1 (List)'
                              : '2 (Fixed)'),
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: accentColor.color,
                      ),
                    ),
                  ],
                ),
                SliderTheme(
                  data: sliderTheme,
                  child: Slider(
                    min: 1.0,
                    max: maxCols.toDouble(),
                    divisions: (maxCols - 1).clamp(1, 20),
                    value: clampedSpan.toDouble(),
                    onChanged: columnsEnabled
                        ? (v) {
                            final nextSpan = v.round();
                            if (nextSpan == clampedSpan) return;
                            HapticFeedback.selectionClick();
                            ref.read(iptvViewConfigsProvider.notifier).setConfig(
                                  playlistId,
                                  config.copyWith(spanCount: nextSpan),
                                );
                          }
                        : null,
                  ),
                ),
              ],
            ),
          ),

          Opacity(
            opacity: ratioEnabled ? 1.0 : 0.42,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Poster Aspect Ratio',
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: themeMode.onSurfaceColor,
                      ),
                    ),
                    Text(
                      ratioPreset.label,
                      style: TextStyle(
                        fontFamily: GoPlayType.family,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: accentColor.color,
                      ),
                    ),
                  ],
                ),
                SliderTheme(
                  data: sliderTheme,
                  child: Slider(
                    min: 0.0,
                    max: 8.0,
                    divisions: 8,
                    value: clampedRatioIndex.toDouble(),
                    onChanged: ratioEnabled
                        ? (v) {
                            final nextRatio = v.round();
                            if (nextRatio == clampedRatioIndex) return;
                            HapticFeedback.selectionClick();
                            ref.read(iptvViewConfigsProvider.notifier).setConfig(
                                  playlistId,
                                  config.copyWith(posterRatioIndex: nextRatio),
                                );
                          }
                        : null,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _updateMode(
    WidgetRef ref,
    IptvViewConfig current,
    IptvDisplayMode mode,
  ) {
    if (current.mode == mode) return;
    HapticFeedback.selectionClick();
    final defaultSpan = switch (mode) {
      IptvDisplayMode.list => 1,
      IptvDisplayMode.grid => 2,
      IptvDisplayMode.poster => current.spanCount < 2 ? 2 : current.spanCount,
      IptvDisplayMode.square => current.spanCount < 3 ? 3 : current.spanCount,
    };
    ref.read(iptvViewConfigsProvider.notifier).setConfig(
          playlistId,
          current.copyWith(mode: mode, spanCount: defaultSpan),
        );
  }
}

class _ModeChip extends StatelessWidget {
  static const _chipRadius = BorderRadius.all(Radius.circular(10));

  final IconData icon;
  final String label;
  final bool selected;
  final AppThemeMode themeMode;
  final AppAccentColor accentColor;
  final VoidCallback onTap;

  const _ModeChip({
    required this.icon,
    required this.label,
    required this.selected,
    required this.themeMode,
    required this.accentColor,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: _chipRadius,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: selected
                ? accentColor.color.withValues(alpha: 0.14)
                : themeMode.cardColor,
            borderRadius: _chipRadius,
            border: Border.all(
              color: selected ? accentColor.color : themeMode.dividerColor,
              width: selected ? 1.4 : 1,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                color: selected
                    ? accentColor.color
                    : themeMode.onSurfaceVariantColor,
                size: 20,
              ),
              const SizedBox(height: 4),
              Text(
                label,
                style: TextStyle(
                  fontFamily: GoPlayType.family,
                  fontSize: 11.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected
                      ? themeMode.onSurfaceColor
                      : themeMode.onSurfaceMutedColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
