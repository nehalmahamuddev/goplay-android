import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_flutter/hive_flutter.dart';
import '../../../core/constants.dart';
import '../../../core/typography.dart';
import '../../../providers/theme_provider.dart';
import '../../../providers/tv_provider.dart';
import '../../../widgets/tv_focus_wrapper.dart';
import '../widgets/setting_section_header.dart';
import '../widgets/setting_tile.dart';

/// Player and Video Playback Settings Screen matching Upstream's 'Player' subpage.
class PlayerSettingsScreen extends ConsumerStatefulWidget {
  const PlayerSettingsScreen({super.key});

  @override
  ConsumerState<PlayerSettingsScreen> createState() => _PlayerSettingsScreenState();
}

class _PlayerSettingsScreenState extends ConsumerState<PlayerSettingsScreen> {
  bool _volumeBrightnessGestures = true;
  bool _extraBrightness = false;
  bool _doubleTapSeek = false;
  String _selectedBufferMode = 'Balanced';
  String _selectedAspectRatio = '16:9 (Fit)';
  String _selectedQuality = 'Auto';

  final List<String> _bufferModes = ['Fast Load', 'Balanced', 'High Stability'];
  final List<String> _aspectRatios = ['16:9 (Fit)', 'Stretch', 'Original'];
  final List<String> _qualityOptions = ['Auto', '1080p', '720p', '480p', '360p'];

  @override
  void initState() {
    super.initState();
    try {
      if (Hive.isBoxOpen(AppConstants.settingsBox)) {
        final box = Hive.box(AppConstants.settingsBox);
        _selectedQuality =
            box.get(AppConstants.defaultVideoQualityKey) as String? ?? 'Auto';
        _selectedBufferMode =
            box.get(AppConstants.defaultBufferModeKey) as String? ?? 'Balanced';
        _selectedAspectRatio =
            box.get(AppConstants.defaultAspectRatioKey) as String? ?? '16:9 (Fit)';
        _volumeBrightnessGestures = box.get(AppConstants.volumeBrightnessGesturesKey) as bool? ?? true;
        _extraBrightness = box.get(AppConstants.extraBrightnessKey) as bool? ?? false;
        _doubleTapSeek = box.get(AppConstants.doubleTapSeekKey) as bool? ?? false;
      }
    } catch (_) {}
  }

  void _showSingleChoiceDialog({
    required String title,
    required List<String> options,
    required String currentValue,
    required ValueChanged<String> onSelected,
  }) {
    final cs = Theme.of(context).colorScheme;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: const Color(0xFF161616),
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: Color(0x1AFFFFFF), width: 1),
        ),
        titlePadding: const EdgeInsets.fromLTRB(24, 22, 24, 14),
        contentPadding: const EdgeInsets.symmetric(vertical: 8),
        actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
        title: Text(
          title,
          style: TextStyle(
            fontFamily: GoPlayType.family,
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: cs.onSurface,
          ),
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: RadioGroup<String>(
              groupValue: currentValue,
              onChanged: (val) {
                if (val != null) {
                  onSelected(val);
                  Navigator.of(context).pop();
                }
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: options.map((opt) {
                  final isSelected = opt == currentValue;
                  return Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                    child: TvFocusable(
                      autoFocus: isSelected,
                      excludeChildFocus: true,
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        onSelected(opt);
                        Navigator.of(context).pop();
                      },
                      child: Container(
                        decoration: BoxDecoration(
                          color: isSelected
                              ? cs.primary.withValues(alpha: 0.10)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                opt,
                                style: TextStyle(
                                  fontFamily: GoPlayType.family,
                                  fontSize: 15,
                                  fontWeight: isSelected
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: isSelected ? cs.primary : cs.onSurface,
                                ),
                              ),
                            ),
                            Radio<String>(
                              value: opt,
                              activeColor: cs.primary,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                              visualDensity: VisualDensity.compact,
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            style: TextButton.styleFrom(
              foregroundColor: cs.onSurfaceVariant,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            ),
            child: Text(
              'Cancel',
              style: TextStyle(
                fontFamily: GoPlayType.family,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final themeMode = ref.watch(activeThemeModeProvider);
    final headerBg = theme.bottomNavigationBarTheme.backgroundColor ?? themeMode.bottomNavColor;
    final hwAcceleration = ref.watch(hwAccelerationProvider);
    final useSurfaceView = ref.watch(useSurfaceViewProvider);
    final autoPlay = ref.watch(autoPlayOnOpenProvider);
    final backgroundAudio = ref.watch(backgroundAudioProvider);

    return Scaffold(
      backgroundColor: cs.surface,
      body: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (Navigator.of(context).canPop()) {
            Navigator.of(context).pop();
          } else {
            context.go('/settings');
          }
        },
        child: CustomScrollView(
          physics: const BouncingScrollPhysics(),
          slivers: [
            // Pinned App Bar
            SliverAppBar(
              pinned: true,
              floating: false,
              backgroundColor: headerBg,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              scrolledUnderElevation: 0,
              automaticallyImplyLeading: false,
              leading: TvFocusable(
                isCircle: true,
                excludeChildFocus: true,
                semanticLabel: 'Back',
                onTap: () {
                  if (Navigator.of(context).canPop()) {
                    Navigator.of(context).pop();
                  } else {
                    context.go('/settings');
                  }
                },
                child: Center(
                  child: Icon(Icons.arrow_back_rounded, color: cs.onSurface, size: 24),
                ),
              ),
              title: Text(
                'Player',
                style: TextStyle(
                  fontFamily: GoPlayType.family,
                  fontSize: 20,
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
                letterSpacing: -0.3,
              ),
            ),
          ),

          SliverList(
            delegate: SliverChildListDelegate([
              // ─── Playback Engine Section ───
              const SettingSectionHeader(title: 'Playback Engine'),
              SettingSwitchTile(
                icon: Icons.memory_rounded,
                title: 'Hardware Acceleration',
                subtitle: 'Uses GPU hardware decoders; turn off to prefer software decoding on incompatible TV boxes',
                value: hwAcceleration,
                onChanged: (val) => ref.read(hwAccelerationProvider.notifier).setEnabled(val),
              ),
              SettingSwitchTile(
                icon: Icons.layers_outlined,
                title: 'SurfaceView Rendering (DRM / 4K TV)',
                subtitle: 'Hardware overlay rendering for smoother Full View & Widevine DRM; turn off if video flickers on older TV boxes',
                value: useSurfaceView,
                onChanged: (val) => ref.read(useSurfaceViewProvider.notifier).setEnabled(val),
              ),
              SettingSwitchTile(
                icon: Icons.play_circle_outline_rounded,
                title: 'Auto-play Stream on Open',
                subtitle: 'Automatically start live broadcast upon entering the player view',
                value: autoPlay,
                onChanged: (val) => ref.read(autoPlayOnOpenProvider.notifier).setEnabled(val),
              ),
              SettingSwitchTile(
                icon: Icons.headphones_outlined,
                title: 'Background Audio Playback',
                subtitle: 'Keep audio active when screen is turned off or navigating away',
                value: backgroundAudio,
                onChanged: (val) => ref.read(backgroundAudioProvider.notifier).setEnabled(val),
              ),

              const SizedBox(height: 12),

              // ─── Gestures & Controls Section ───
              const SettingSectionHeader(title: 'Gestures & Controls'),
              SettingSwitchTile(
                icon: Icons.swipe_vertical_rounded,
                title: 'Swipe for Volume & Brightness',
                subtitle: 'Slide up/down on screen edges in fullscreen to adjust volume and brightness',
                value: _volumeBrightnessGestures,
                onChanged: (val) {
                  setState(() => _volumeBrightnessGestures = val);
                  try {
                    if (Hive.isBoxOpen(AppConstants.settingsBox)) {
                      Hive.box(AppConstants.settingsBox).put(AppConstants.volumeBrightnessGesturesKey, val);
                    }
                  } catch (_) {}
                },
              ),
              SettingSwitchTile(
                icon: Icons.wb_sunny_rounded,
                title: 'Extra Brightness',
                subtitle: 'Allows brightening the screen beyond 100% with a display overlay filter',
                value: _extraBrightness,
                onChanged: (val) {
                  setState(() => _extraBrightness = val);
                  try {
                    if (Hive.isBoxOpen(AppConstants.settingsBox)) {
                      Hive.box(AppConstants.settingsBox).put(AppConstants.extraBrightnessKey, val);
                    }
                  } catch (_) {}
                },
              ),
              SettingSwitchTile(
                icon: Icons.touch_app_rounded,
                title: 'Double-tap to Seek (10s)',
                subtitle: 'Double-tap left or right side of the screen to seek 10 seconds backward or forward',
                value: _doubleTapSeek,
                onChanged: (val) {
                  setState(() => _doubleTapSeek = val);
                  try {
                    if (Hive.isBoxOpen(AppConstants.settingsBox)) {
                      Hive.box(AppConstants.settingsBox).put(AppConstants.doubleTapSeekKey, val);
                    }
                  } catch (_) {}
                },
              ),

              const SizedBox(height: 12),

              // ─── Buffering & Video Layout Section ───
              const SettingSectionHeader(title: 'Buffering & Layout'),
              SettingTile(
                icon: Icons.high_quality_rounded,
                title: 'Default Video Quality',
                subtitle: _selectedQuality == 'Auto' ? 'Auto (Adaptive)' : '$_selectedQuality (Target)',
                onTap: () {
                  _showSingleChoiceDialog(
                    title: 'Select Default Video Quality',
                    options: _qualityOptions,
                    currentValue: _selectedQuality,
                    onSelected: (val) {
                      setState(() => _selectedQuality = val);
                      try {
                        if (Hive.isBoxOpen(AppConstants.settingsBox)) {
                          Hive.box(AppConstants.settingsBox)
                              .put(AppConstants.defaultVideoQualityKey, val);
                        }
                      } catch (_) {}
                    },
                  );
                },
              ),
              SettingTile(
                icon: Icons.speed_rounded,
                title: 'Buffer Profile',
                subtitle: _selectedBufferMode,
                onTap: () {
                  _showSingleChoiceDialog(
                    title: 'Select Buffer Profile',
                    options: _bufferModes,
                    currentValue: _selectedBufferMode,
                    onSelected: (val) {
                      setState(() => _selectedBufferMode = val);
                      try {
                        if (Hive.isBoxOpen(AppConstants.settingsBox)) {
                          Hive.box(AppConstants.settingsBox)
                              .put(AppConstants.defaultBufferModeKey, val);
                        }
                      } catch (_) {}
                    },
                  );
                },
              ),
              SettingTile(
                icon: Icons.aspect_ratio_rounded,
                title: 'Default Aspect Ratio',
                subtitle: _selectedAspectRatio,
                onTap: () {
                  _showSingleChoiceDialog(
                    title: 'Select Default Aspect Ratio',
                    options: _aspectRatios,
                    currentValue: _selectedAspectRatio,
                    onSelected: (val) {
                      setState(() => _selectedAspectRatio = val);
                      try {
                        if (Hive.isBoxOpen(AppConstants.settingsBox)) {
                          Hive.box(AppConstants.settingsBox)
                              .put(AppConstants.defaultAspectRatioKey, val);
                        }
                      } catch (_) {}
                    },
                  );
                },
              ),
              const SizedBox(height: 40),
            ]),
          ),
        ],
      ),
    ),
  );
  }
}

