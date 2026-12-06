import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme.dart';
import '../../core/typography.dart';
import '../../models/event.dart';
import '../countdown_timer.dart';
import '../team_flag.dart';
import '../tv_focus_wrapper.dart';

/// Modern Event Card for GoPlay
///
/// Pixel-perfect 1:1 implementation of the Figma "Live match card" design:
/// - Exact card dimensions: 91dp nominal height with 12dp rounded corners
/// - Dual-stop vertical gradient (#1A1E23 -> #080A0D)
/// - Hot event support: bottom border & 12dp bottom corners highlighted in neon volt (#D4ED41)
/// - Bottom-docked 52x18.2 neon volt "HOT" badge sitting at Y = 72.8 -> 91.0 flush with bottom border
/// - Centered trio: LIVE badge (top 32), Match timer (top 53.5), and HOT badge (bottom 0)
/// - Top centered league header: small 13x13 category/league icon + 10.4sp league title
/// - Clean 40x40 circular team logos with centered names underneath
/// - Proportional match dividers (#30323B) framing the center column
/// - 52x18 red gradient LIVE badge with animated pulsing dot and elapsed ticker (hh:mm:ss)
/// - Upcoming match layout with kickoff time and clean date pill
/// - Clean dark gradient container with dividers
/// - Android TV D-Pad focus & navigation support via [TvFocusable]
class ModernEventCard extends ConsumerStatefulWidget {
  final SportEvent event;
  final VoidCallback? onTap;

  const ModernEventCard({
    super.key,
    required this.event,
    this.onTap,
  });

  /// Painted nominal height of the card matching Figma (91dp).
  static double tileHeight(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(1.0);
    return (91.0 * scale).clamp(91.0, 105.0);
  }

  /// Total extent including 8dp vertical gap for SliverFixedExtentList / Grid.
  static double tileExtent(BuildContext context) => tileHeight(context) + 8.0;

  @override
  ConsumerState<ModernEventCard> createState() => _ModernEventCardState();
}

class _ModernEventCardState extends ConsumerState<ModernEventCard>
    with SingleTickerProviderStateMixin {
  Timer? _liveTimer;
  late AnimationController _pulseController;
  late Animation<double> _dotFade;

  static const _kMonths = [
    'JAN', 'FEB', 'MAR', 'APR', 'MAY', 'JUN',
    'JUL', 'AUG', 'SEP', 'OCT', 'NOV', 'DEC',
  ];

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );

    _dotFade = Tween<double>(begin: 0.35, end: 1.0).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );

    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant ModernEventCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.event.isLive != widget.event.isLive) {
      _syncTimer();
    }
  }

  void _syncTimer() {
    if (widget.event.isLive) {
      if (!_pulseController.isAnimating) {
        _pulseController.repeat(reverse: true);
      }
      _liveTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _liveTimer?.cancel();
      _liveTimer = null;
      if (_pulseController.isAnimating) {
        _pulseController.stop();
      }
    }
  }

  @override
  void dispose() {
    _liveTimer?.cancel();
    _pulseController.dispose();
    super.dispose();
  }

  static String _formatTime(DateTime time) {
    final t = time.toLocal();
    final h = t.hour;
    final m = t.minute.toString().padLeft(2, '0');
    final period = h >= 12 ? 'PM' : 'AM';
    final display = h % 12 == 0 ? 12 : h % 12;
    return '$display:$m $period';
  }

  static String _formatTimeInfo(SportEvent event) {
    final t = event.startTime.toLocal();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final tomorrow = today.add(const Duration(days: 1));
    final eventDay = DateTime(t.year, t.month, t.day);

    if (eventDay == today) return 'TODAY';
    if (eventDay == tomorrow) return 'TOMORROW';
    return '${_kMonths[t.month - 1]} ${t.day.toString().padLeft(2, '0')}';
  }

  String _formatElapsed(DateTime startTime) {
    final now = DateTime.now();
    final elapsed = now.difference(startTime);
    if (elapsed.isNegative) return '00:00:00';
    final h = elapsed.inHours.toString().padLeft(2, '0');
    final m = (elapsed.inMinutes % 60).toString().padLeft(2, '0');
    final s = (elapsed.inSeconds % 60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  Widget _buildLeagueIcon(SportEvent event) {
    final logoUrl = event.banner ?? event.categoryLogo;
    if (logoUrl != null && logoUrl.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(2),
        child: Image.network(
          logoUrl,
          width: 13.0,
          height: 13.0,
          fit: BoxFit.contain,
          errorBuilder: (context, error, stackTrace) =>
              _buildSportIconFallback(event.sport),
        ),
      );
    }
    return _buildSportIconFallback(event.sport);
  }

  Widget _buildSportIconFallback(String sport) {
    final s = sport.toLowerCase().trim();
    Color bg = const Color(0xFF1E88E5);
    IconData icon = Icons.sports_soccer;

    if (s.contains('tennis')) {
      bg = const Color(0xFF3234FF);
      icon = Icons.sports_tennis;
    } else if (s.contains('cricket')) {
      bg = const Color(0xFFE65100);
      icon = Icons.sports_cricket;
    } else if (s.contains('dart')) {
      bg = const Color(0xFF8D6E63);
      icon = Icons.adjust;
    } else if (s.contains('basket')) {
      bg = const Color(0xFFFF8A00);
      icon = Icons.sports_basketball;
    } else if (s.contains('racing') || s.contains('motor')) {
      bg = const Color(0xFFFF1818);
      icon = Icons.sports_motorsports;
    }

    return Container(
      width: 13.0,
      height: 13.0,
      decoration: BoxDecoration(
        color: bg,
        shape: BoxShape.circle,
      ),
      child: Center(
        child: Icon(
          icon,
          size: 8.5,
          color: Colors.white,
        ),
      ),
    );
  }

  static Color? _parseOptionalStrokeColor(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return null;
    final lower = trimmed.toLowerCase();
    // Ignore PlayZ's default faint neutral border unless explicitly colored.
    if (lower == '#33ffffff' || lower == 'transparent') return null;
    try {
      return GoPlayTheme.parseHex(trimmed);
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final event = widget.event;
    final isEnded = event.isEnded;
    final isLive = event.isLive;
    final isFeatured = event.isFeatured;
    final customStroke = _parseOptionalStrokeColor(event.strokeColor);
    final cardHeight = ModernEventCard.tileHeight(context);
    final theme = Theme.of(context);
    final primaryColor = theme.colorScheme.primary;
    final surfaceColor = theme.cardColor;
    final badgeTextColor =
        ThemeData.estimateBrightnessForColor(primaryColor) == Brightness.dark
            ? Colors.white
            : const Color(0xFF000000);

    final leagueText = event.league.isNotEmpty
        ? (event.sport.isNotEmpty
            ? '${event.sport.toUpperCase()} || ${event.league.toUpperCase()}'
            : event.league.toUpperCase())
        : (event.sport.isNotEmpty ? event.sport.toUpperCase() : 'LIVE MATCH');

    return Padding(
      padding: const EdgeInsets.only(bottom: 8.0),
      child: RepaintBoundary(
        child: TvFocusable(
          borderRadius: BorderRadius.circular(12),
          onTap: widget.onTap,
          child: SizedBox(
            height: cardHeight,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final w = constraints.maxWidth;

                final cardContent = Stack(
                  children: [
                    // --- TOP HEADER: Small 13x13 Logo + League Title ---
                    Positioned(
                      top: 6.0,
                      left: 16.0,
                      right: 16.0,
                      height: 15.0,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          _buildLeagueIcon(event),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              leagueText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontFamily: GoPlayType.family,
                                color: Color(0xFFBFC0D0),
                                fontSize: 10.4,
                                fontWeight: FontWeight.w500,
                                letterSpacing: 0.3,
                                height: 1.1,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                    // --- LEFT: HOME TEAM (Exact Figma 3px margin, 90px width, 40x40 logo + 2px gap + name) ---
                    Positioned(
                      top: isFeatured ? 22.0 : 20.0,
                      left: w * (3.0 / 380.0),
                      width: w * (90.0 / 380.0),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TeamFlagWidget(
                            flag: event.homeTeam.flag,
                            size: 33.3, // size 33.3 * 1.2 = 40.0dp
                            showBorder: false,
                          ),
                          const SizedBox(height: 2.0),
                          Text(
                            event.homeTeam.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontFamily: GoPlayType.family,
                              color: Color(0xFFD2D2DC),
                              fontSize: 10.2,
                              fontWeight: FontWeight.w500,
                              height: 1.15,
                            ),
                          ),
                        ],
                      ),
                    ),

                    // --- RIGHT: AWAY TEAM (Exact Figma 3px margin, 90px width, 40x40 logo + 2px gap + name) ---
                    Positioned(
                      top: isFeatured ? 22.0 : 20.0,
                      right: w * (3.0 / 380.0),
                      width: w * (90.0 / 380.0),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TeamFlagWidget(
                            flag: event.awayTeam.flag,
                            size: 33.3, // size 33.3 * 1.2 = 40.0dp
                            showBorder: false,
                          ),
                          const SizedBox(height: 2.0),
                          Text(
                            event.awayTeam.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontFamily: GoPlayType.family,
                              color: Color(0xFFD2D2DC),
                              fontSize: 10.2,
                              fontWeight: FontWeight.w500,
                              height: 1.15,
                            ),
                          ),
                        ],
                      ),
                    ),

                    // --- MATCH DIVIDER (LEFT) ---
                    Positioned(
                      top: isFeatured ? 37.0 : 34.0,
                      left: w * (119.0 / 380.0),
                      width: 1.0,
                      height: 21.0,
                      child: Container(color: const Color(0xFF30323B)),
                    ),

                    // --- MATCH DIVIDER (RIGHT) ---
                    Positioned(
                      top: isFeatured ? 37.0 : 34.0,
                      left: w * (261.0 / 380.0),
                      width: 1.0,
                      height: 21.0,
                      child: Container(color: const Color(0xFF30323B)),
                    ),

                    // --- CENTER ELEMENTS (Exact Figma vertical placement) ---
                    if (isEnded) ...[
                      Positioned(
                        top: isFeatured ? 31.0 : 30.0,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8.0,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(9.0),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.12),
                                width: 0.5,
                              ),
                            ),
                            child: const Text(
                              'ENDED',
                              style: TextStyle(
                                fontFamily: GoPlayType.family,
                                color: Color(0xFF9BA0A6),
                                fontSize: 9.5,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.5,
                                height: 1.0,
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: isFeatured ? 53.0 : 52.0,
                        left: 0,
                        right: 0,
                        child: Text(
                          '${_formatTimeInfo(event)} · ${_formatTime(event.startTime)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontFamily: GoPlayType.family,
                            color: Color(0xFF8C8F9B),
                            fontSize: 9.5,
                            fontWeight: FontWeight.w500,
                            height: 1.1,
                          ),
                        ),
                      ),
                    ] else if (isLive) ...[
                      // LIVE Badge (52x18)
                      Positioned(
                        top: isFeatured ? 32.0 : 29.0,
                        left: (w - 52.0) / 2.0,
                        width: 52.0,
                        height: 18.0,
                        child: _buildLiveBadge(),
                      ),
                      // Match timer (02:58:44)
                      Positioned(
                        top: isFeatured ? 53.5 : 51.0,
                        left: 0,
                        right: 0,
                        child: Text(
                          _formatElapsed(event.startTime),
                          maxLines: 1,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontFamily: GoPlayType.family,
                            color: Color(0xFFC9C9DC),
                            fontSize: 11.0,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.2,
                            height: 1.1,
                          ),
                        ),
                      ),
                    ] else ...[
                      // Upcoming match time + day badge
                      Positioned(
                        top: isFeatured ? 28.0 : 30.0,
                        left: 0,
                        right: 0,
                        child: Text(
                          _formatTime(event.startTime),
                          maxLines: 1,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontFamily: GoPlayType.family,
                            color: Color(0xFFF1F1F1),
                            fontSize: 11.2,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.3,
                            height: 1.1,
                          ),
                        ),
                      ),
                      // Live countdown + date pill matching base APK Led/d auto-flip to LIVE
                      Positioned(
                        top: isFeatured ? 45.0 : 48.0,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7.0,
                              vertical: 2.0,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(4.0),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _formatTimeInfo(event),
                                  maxLines: 1,
                                  style: const TextStyle(
                                    fontFamily: GoPlayType.family,
                                    color: Color(0xFFBFC0D0),
                                    fontSize: 8.8,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 0.2,
                                    height: 1.1,
                                  ),
                                ),
                                const Text(
                                  ' · ',
                                  style: TextStyle(
                                    color: Color(0xFF7D8090),
                                    fontSize: 8.8,
                                    height: 1.1,
                                  ),
                                ),
                                CountdownTimerWidget(
                                  startTime: event.startTime,
                                  style: TextStyle(
                                    fontFamily: GoPlayType.family,
                                    color: primaryColor,
                                    fontSize: 8.8,
                                    fontWeight: FontWeight.w700,
                                    height: 1.1,
                                  ),
                                  onTimerFinished: () {
                                    if (mounted) {
                                      _syncTimer();
                                      setState(() {});
                                    }
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],

                    // --- DOCKED "HOT" BADGE (Pinned to bottom: 0, 80x16 curved tab) ---
                    if (isFeatured)
                      Positioned(
                        bottom: 0.0,
                        left: (w - 80.0) / 2.0,
                        width: 80.0,
                        height: 16.0,
                        child: _buildHotBadge(primaryColor, badgeTextColor),
                      ),
                  ],
                );

                return Stack(
                  clipBehavior: Clip.none,
                  children: [
                    // --- 1. CARD CONTAINER (Theme surface color, rounded corners for HOT / notched bottom for non-hot) ---
                    Positioned.fill(
                      child: isFeatured
                          ? DecoratedBox(
                              decoration: BoxDecoration(
                                borderRadius: const BorderRadius.all(Radius.circular(12)),
                                color: surfaceColor,
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(12),
                                child: cardContent,
                              ),
                            )
                          : ClipPath(
                              clipper: const _NotchedCardClipper(),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: surfaceColor,
                                  borderRadius: customStroke != null
                                      ? const BorderRadius.all(Radius.circular(12))
                                      : null,
                                  border: customStroke != null
                                      ? Border.all(
                                          color: customStroke.withValues(alpha: 0.55),
                                          width: 1.0,
                                        )
                                      : null,
                                ),
                                child: cardContent,
                              ),
                            ),
                    ),

                    // --- 2. CARD BORDER (Bottom theme highlight for HOT events; no border for non-hot) ---
                    if (isFeatured)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: CustomPaint(
                            painter: _CardBorderPainter(
                              isFeatured: isFeatured,
                              primaryColor: primaryColor,
                              radius: 12.0,
                              strokeWidth: 1.0,
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  /// Exact 52x18 Figma LIVE badge with red gradient and pulsing dot.
  Widget _buildLiveBadge() {
    return Container(
      width: 52.0,
      height: 18.0,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(9.0),
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xFFE22745),
            Color(0xFFBE1430),
          ],
        ),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.14),
          width: 0.5,
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0x33E22745),
            blurRadius: 4,
            offset: Offset(0, 1),
          ),
        ],
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          FadeTransition(
            opacity: _dotFade,
            child: Container(
              width: 4.0,
              height: 4.0,
              decoration: const BoxDecoration(
                color: Colors.white,
                shape: BoxShape.circle,
              ),
            ),
          ),
          const SizedBox(width: 4.5),
          const Text(
            'LIVE',
            style: TextStyle(
              fontFamily: GoPlayType.family,
              color: Colors.white,
              fontSize: 10.0,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.5,
              height: 1.0,
            ),
          ),
        ],
      ),
    );
  }

  /// Exact 80x16 Figma "Hot badge · curved tab" (node-id=29:36)
  /// Features reverse-curve shoulders, vector flame icon, and bold "HOT" typography.
  /// All colors dynamically flow from the active theme's [primaryColor].
  Widget _buildHotBadge(Color primaryColor, Color textColor) {
    return SizedBox(
      width: 80.0,
      height: 16.0,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // 1. Curved shoulder theme primary tab background
          Positioned.fill(
            child: CustomPaint(
              painter: _CurvedTabPainter(color: primaryColor),
            ),
          ),

          // 2. Centered content: flame icon (9.05x11) + 4px gap + HOT text (11.2sp)
          Positioned(
            top: 2.0,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: 9.05,
                  height: 11.0,
                  child: CustomPaint(
                    painter: _FlameIconPainter(color: textColor),
                  ),
                ),
                const SizedBox(width: 4.0),
                Text(
                  'HOT',
                  style: TextStyle(
                    fontFamily: GoPlayType.family,
                    color: textColor,
                    fontSize: 11.2,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.3,
                    height: 1.0,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Custom painter for Figma "Lime tab with curved shoulders" (node-id=29:37)
/// Bezier path: M0 16 C7 16 9 13 12 6 C14 1 18 0 23 0 H57 C62 0 66 1 68 6 C71 13 73 16 80 16 H0 Z
class _CurvedTabPainter extends CustomPainter {
  final Color color;

  const _CurvedTabPainter({this.color = const Color(0xFFD4FF00)});

  @override
  void paint(Canvas canvas, Size size) {
    final scaleX = size.width / 80.0;
    final scaleY = size.height / 16.0;

    final path = Path()
      ..moveTo(0.0 * scaleX, 16.0 * scaleY)
      ..cubicTo(
        7.0 * scaleX,
        16.0 * scaleY,
        9.0 * scaleX,
        13.0 * scaleY,
        12.0 * scaleX,
        6.0 * scaleY,
      )
      ..cubicTo(
        14.0 * scaleX,
        1.0 * scaleY,
        18.0 * scaleX,
        0.0 * scaleY,
        23.0 * scaleX,
        0.0 * scaleY,
      )
      ..lineTo(57.0 * scaleX, 0.0 * scaleY)
      ..cubicTo(
        62.0 * scaleX,
        0.0 * scaleY,
        66.0 * scaleX,
        1.0 * scaleY,
        68.0 * scaleX,
        6.0 * scaleY,
      )
      ..cubicTo(
        71.0 * scaleX,
        13.0 * scaleY,
        73.0 * scaleX,
        16.0 * scaleY,
        80.0 * scaleX,
        16.0 * scaleY,
      )
      ..lineTo(0.0 * scaleX, 16.0 * scaleY)
      ..close();

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _CurvedTabPainter oldDelegate) => oldDelegate.color != color;
}

/// Exact vector flame icon painter from Figma (node-id=29:38)
/// Path dimensions: 9.05 x 11.0
class _FlameIconPainter extends CustomPainter {
  final Color color;

  const _FlameIconPainter({this.color = Colors.black});

  @override
  void paint(Canvas canvas, Size size) {
    final scaleX = size.width / 9.05;
    final scaleY = size.height / 11.0;

    final path = Path()
      ..moveTo(4.6 * scaleX, 0.0 * scaleY)
      ..cubicTo(
        4.5 * scaleX,
        2.0 * scaleY,
        7.0 * scaleX,
        2.8 * scaleY,
        6.8 * scaleX,
        5.1 * scaleY,
      )
      ..cubicTo(
        7.6 * scaleX,
        4.9 * scaleY,
        7.8 * scaleX,
        4.0 * scaleY,
        7.7 * scaleX,
        3.3 * scaleY,
      )
      ..cubicTo(
        8.9 * scaleX,
        4.7 * scaleY,
        9.3 * scaleX,
        6.2 * scaleY,
        8.9 * scaleX,
        7.8 * scaleY,
      )
      ..cubicTo(
        8.4 * scaleX,
        9.8 * scaleY,
        6.7 * scaleX,
        11.0 * scaleY,
        4.5 * scaleX,
        11.0 * scaleY,
      )
      ..cubicTo(
        1.8 * scaleX,
        11.0 * scaleY,
        0.0 * scaleX,
        9.3 * scaleY,
        0.0 * scaleX,
        6.8 * scaleY,
      )
      ..cubicTo(
        0.0 * scaleX,
        5.2 * scaleY,
        0.8 * scaleX,
        3.7 * scaleY,
        1.8 * scaleX,
        2.9 * scaleY,
      )
      ..cubicTo(
        1.6 * scaleX,
        4.5 * scaleY,
        2.2 * scaleX,
        5.0 * scaleY,
        2.8 * scaleX,
        5.1 * scaleY,
      )
      ..cubicTo(
        2.4 * scaleX,
        3.1 * scaleY,
        3.3 * scaleX,
        1.6 * scaleY,
        4.6 * scaleX,
        0.0 * scaleY,
      )
      ..close();

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _FlameIconPainter oldDelegate) => oldDelegate.color != color;
}

/// Custom painter for card border:
/// When isFeatured is true, the bottom border is highlighted in the active theme's primary
/// color, smoothly blending through the bottom-left and bottom-right 12dp corner radii.
/// When isFeatured is false, no border is drawn (clean borderless surface).
class _CardBorderPainter extends CustomPainter {
  final bool isFeatured;
  final Color primaryColor;
  final double radius;
  final double strokeWidth;

  const _CardBorderPainter({
    required this.isFeatured,
    required this.primaryColor,
    this.radius = 12.0,
    this.strokeWidth = 1.0,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (!isFeatured) return;

    final halfStroke = strokeWidth / 2.0;
    final cornerRadius = (radius - halfStroke).clamp(1.0, radius);

    // Featured highlight along the bottom edge and bottom 2 corners
    // Smoothly blends from 0% alpha at the top of the corner to 100% theme primary color at the bottom edge.
    final bottomPath = Path()
      ..moveTo(halfStroke, size.height - radius)
      ..arcToPoint(
        Offset(radius, size.height - halfStroke),
        radius: Radius.circular(cornerRadius),
        clockwise: false,
      )
      ..lineTo(size.width - radius, size.height - halfStroke)
      ..arcToPoint(
        Offset(size.width - halfStroke, size.height - radius),
        radius: Radius.circular(cornerRadius),
        clockwise: false,
      );

    final cornerTopRatio = ((size.height - radius) / size.height).clamp(0.0, 1.0);

    final highlightPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          primaryColor.withValues(alpha: 0.0),
          primaryColor.withValues(alpha: 0.0),
          primaryColor,
        ],
        stops: [
          0.0,
          cornerTopRatio,
          1.0,
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));

    canvas.drawPath(bottomPath, highlightPaint);
  }

  @override
  bool shouldRepaint(covariant _CardBorderPainter oldDelegate) =>
      oldDelegate.isFeatured != isFeatured ||
      oldDelegate.primaryColor != primaryColor ||
      oldDelegate.radius != radius ||
      oldDelegate.strokeWidth != strokeWidth;
}

/// Builds the path for the non-hot card with the bottom center notch.
///
/// Exact Bézier path extracted from Figma (node-id=45:199, "Card surface · bottom notch"):
/// M 12 0 H 368 C 376 0 380 4 380 12 V 79 C 380 87 376 91 368 91 H 228
/// C 217 91 220 75 208 75 H 172 C 160 75 163 91 152 91 H 12 C 4 91 0 87 0 79
/// V 12 C 0 4 4 0 12 0 Z
///
/// Parameterized with [inset] and [radius] to support both clipping ([inset] = 0)
/// and stroke painting ([inset] = strokeWidth / 2.0).
Path buildNotchedCardPath(
  double width,
  double height, {
  double inset = 0.0,
  double radius = 12.0,
}) {
  final topY = inset;
  final bottomY = height - inset;
  final leftX = inset;
  final rightX = width - inset;
  final r = (radius - inset).clamp(1.0, radius);
  final cx = width / 2.0;

  // Notch constants from Figma (nominal 380x91):
  // Notch spans X: [cx - 38.0, cx + 38.0] (width = 76dp)
  // Notch flat top X: [cx - 18.0, cx + 18.0] (width = 36dp)
  // Notch depth: 16dp from bottom edge
  final notchTopY = bottomY - 16.0;

  return Path()
    ..moveTo(leftX + r, topY)
    ..lineTo(rightX - r, topY)
    ..arcToPoint(
      Offset(rightX, topY + r),
      radius: Radius.circular(r),
      clockwise: true,
    )
    ..lineTo(rightX, bottomY - r)
    ..arcToPoint(
      Offset(rightX - r, bottomY),
      radius: Radius.circular(r),
      clockwise: true,
    )
    // Bottom edge moving right to left towards notch
    ..lineTo(cx + 38.0, bottomY)
    // Entering notch (right shoulder)
    ..cubicTo(
      cx + 27.0,
      bottomY,
      cx + 30.0,
      notchTopY,
      cx + 18.0,
      notchTopY,
    )
    // Notch flat ceiling
    ..lineTo(cx - 18.0, notchTopY)
    // Exiting notch (left shoulder)
    ..cubicTo(
      cx - 30.0,
      notchTopY,
      cx - 27.0,
      bottomY,
      cx - 38.0,
      bottomY,
    )
    // Bottom edge moving left to bottom-left corner
    ..lineTo(leftX + r, bottomY)
    ..arcToPoint(
      Offset(leftX, bottomY - r),
      radius: Radius.circular(r),
      clockwise: true,
    )
    ..lineTo(leftX, topY + r)
    ..arcToPoint(
      Offset(leftX + r, topY),
      radius: Radius.circular(r),
      clockwise: true,
    )
    ..close();
}

/// Custom clipper for the non-hot card surface featuring the bottom center notch.
class _NotchedCardClipper extends CustomClipper<Path> {
  const _NotchedCardClipper();

  @override
  Path getClip(Size size) {
    return buildNotchedCardPath(
      size.width,
      size.height,
      inset: 0.0,
      radius: 12.0,
    );
  }

  @override
  bool shouldReclip(covariant _NotchedCardClipper oldClipper) => false;
}
