import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Lightweight GPU-friendly animated chromatic mesh background.
///
/// Renders soft, Gaussian-curve diffused radial gradients in a single
/// `CustomPaint` driven directly by `repaint: _controller` (zero per-frame
/// widget rebuilds, zero offscreen `ImageFilter.blur` saveLayers). The animated
/// canvas is isolated inside its own [RepaintBoundary] so background ticks
/// never dirty or re-rasterize [child] (e.g. a scrolling playlist list).
class IptvAnimatedBackground extends StatefulWidget {
  final bool animate;
  final Widget? child;

  const IptvAnimatedBackground({
    super.key,
    this.animate = true,
    this.child,
  });

  @override
  State<IptvAnimatedBackground> createState() => _IptvAnimatedBackgroundState();
}

class _IptvAnimatedBackgroundState extends State<IptvAnimatedBackground>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const BoxDecoration _kBaseCanvasDecoration = BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      stops: [0.0, 0.50, 1.0],
      colors: [
        Color(0xFF030318),
        Color(0xFF02020E),
        Color(0xFF000000),
      ],
    ),
  );

  /// Single-pass composite of the ambient 19% dark wash (`0x30000000`) and
  /// bottom vignette depth (`Alignment(0, 0.1)` -> `bottomCenter`) to eliminate
  /// a full-screen alpha-blended overdraw layer.
  static const BoxDecoration _kVignetteOverlayDecoration = BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      stops: [0.0, 0.55, 0.80, 1.0],
      colors: [
        Color(0x30000000),
        Color(0x30000000),
        Color(0xD6000000),
        Color(0xFF000000),
      ],
    ),
  );

  late final AnimationController _controller;
  late final _IptvAmbientMeshPainter _painter;
  late final bool _isTest;
  bool _appResumed = true;
  bool _isAnimating = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 24),
    );
    _painter = _IptvAmbientMeshPainter(animation: _controller);

    // Suppress infinite repeating loop in widget test environment to prevent pumpAndSettle timeouts
    _isTest = !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (_appResumed == resumed) return;
    _appResumed = resumed;
    if (mounted) {
      _syncTickerState(allowSetState: true);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTickerState();
  }

  @override
  void didUpdateWidget(covariant IptvAnimatedBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animate != widget.animate) {
      _syncTickerState();
    }
  }

  /// Pauses the ambient animation whenever the route is covered, the app is
  /// backgrounded, tickers are disabled, or the user prefers reduced motion.
  void _syncTickerState({bool allowSetState = false}) {
    final routeIsCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final shouldAnimate = widget.animate &&
        !_isTest &&
        _appResumed &&
        routeIsCurrent &&
        tickerEnabled &&
        !disableAnimations;

    if (shouldAnimate) {
      if (!_controller.isAnimating) {
        _controller.repeat();
      }
    } else if (_controller.isAnimating) {
      _controller.stop(canceled: false);
    }

    if (_isAnimating != shouldAnimate) {
      if (allowSetState && mounted) {
        setState(() => _isAnimating = shouldAnimate);
      } else {
        _isAnimating = shouldAnimate;
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final backgroundLayer = RepaintBoundary(
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 1. Deep Midnight Base Canvas (#030318 -> #02020E -> #000000)
          const DecoratedBox(decoration: _kBaseCanvasDecoration),

          // 2. Unified Blur-Free Diffused Chromatic Mesh & Ambient Glow
          Positioned.fill(
            child: CustomPaint(
              painter: _painter,
              isComplex: true,
              willChange: _isAnimating,
              size: Size.infinite,
            ),
          ),

          // 3. Merged Ambient Dark Tint + Bottom Vignette Depth
          const Positioned.fill(
            child: DecoratedBox(decoration: _kVignetteOverlayDecoration),
          ),
        ],
      ),
    );

    if (widget.child == null) return backgroundLayer;

    // Keep foreground child outside the animated background's RepaintBoundary
    // so 60/120fps ticks never invalidate the scrollable playlist UI.
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(child: backgroundLayer),
        widget.child!,
      ],
    );
  }
}

/// Single-pass shader-mesh painter rendering diffused chromatic orbs, a soft
/// undulating wave luster, and ambient center glow with pre-tuned Gaussian
/// radial falloffs (zero `ImageFilter.blur` offscreen render targets).
class _IptvAmbientMeshPainter extends CustomPainter {
  final Animation<double> _animation;
  final Paint _paint = Paint();

  _IptvAmbientMeshPainter({required Animation<double> animation})
      : _animation = animation,
        super(repaint: animation);

  // Pre-allocated Gaussian-like radial gradient stops & color ramps
  static const List<double> _kSoftStops = [0.0, 0.28, 0.56, 0.80, 1.0];
  static const List<double> _kGlowStops = [0.0, 0.35, 0.70, 1.0];

  static const List<Color> _kPurpleColors = [
    Color(0xAD6B11A8), // ~68%
    Color(0x704B0880), // ~44%
    Color(0x362C0052), // ~21%
    Color(0x121A0032), // ~7%
    Color(0x00000000),
  ];

  static const List<Color> _kCyanColors = [
    Color(0x9900B4D8), // ~60%
    Color(0x660077B6), // ~40%
    Color(0x2E023E8A), // ~18%
    Color(0x0F01265C), // ~6%
    Color(0x00000000),
  ];

  static const List<Color> _kMagentaColors = [
    Color(0x8FD81B60), // ~56%
    Color(0x5C8E0050), // ~36%
    Color(0x264A0033), // ~15%
    Color(0x0D2E0020), // ~5%
    Color(0x00000000),
  ];

  static const List<Color> _kBlueColors = [
    Color(0x851A237E), // ~52%
    Color(0x4D0D1248), // ~30%
    Color(0x1F080C33), // ~12%
    Color(0x0804061A), // ~3%
    Color(0x00000000),
  ];

  static const List<Color> _kWaveColors = [
    Color(0x66007799), // ~40%
    Color(0x527B1FA2), // ~32%
    Color(0x244A148C), // ~14%
    Color(0x00000000),
  ];

  static const List<Color> _kCenterGlowColors = [
    Color(0x4700E5FF), // ~28%
    Color(0x29AA00FF), // ~16%
    Color(0x0D6200EA), // ~5%
    Color(0x00000000),
  ];

  static const RadialGradient _kPurpleGradient = RadialGradient(
    colors: _kPurpleColors,
    stops: _kSoftStops,
  );
  static const RadialGradient _kCyanGradient = RadialGradient(
    colors: _kCyanColors,
    stops: _kSoftStops,
  );
  static const RadialGradient _kMagentaGradient = RadialGradient(
    colors: _kMagentaColors,
    stops: _kSoftStops,
  );
  static const RadialGradient _kBlueGradient = RadialGradient(
    colors: _kBlueColors,
    stops: _kSoftStops,
  );
  static const RadialGradient _kWaveGradient = RadialGradient(
    colors: _kWaveColors,
    stops: _kGlowStops,
  );
  static const RadialGradient _kCenterGlowGradient = RadialGradient(
    colors: _kCenterGlowColors,
    stops: _kGlowStops,
  );

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final w = size.width;
    final h = size.height;
    final progress = _animation.value;

    // Harmonic timers for organic fluid motion
    final t1 = progress * 2.0 * math.pi;
    final t2 = progress * 3.0 * math.pi;
    final t3 = progress * 1.5 * math.pi;
    final t4 = progress * 2.5 * math.pi;

    // 1. Neon Purple / Royal Violet Well (top-right drift)
    _drawOrb(
      canvas,
      w * 0.72 + math.sin(t1) * (w * 0.14),
      h * 0.22 + math.cos(t2) * (h * 0.08),
      w * 0.80,
      _kPurpleGradient,
    );

    // 2. Cyan / Electric Teal Orb (mid-left floating toward center)
    _drawOrb(
      canvas,
      w * 0.22 + math.cos(t3) * (w * 0.16),
      h * 0.40 + math.sin(t1) * (h * 0.10),
      w * 0.84,
      _kCyanGradient,
    );

    // 3. Magenta / Hot Fuchsia Aurora Orb (center-right sweeping)
    _drawOrb(
      canvas,
      w * 0.78 + math.sin(t2) * (w * 0.14),
      h * 0.50 + math.cos(t4) * (h * 0.12),
      w * 0.74,
      _kMagentaGradient,
    );

    // 4. Deep Indigo / Electric Blue Well (bottom-left)
    _drawOrb(
      canvas,
      w * 0.30 + math.cos(t1) * (w * 0.12),
      h * 0.62 + math.sin(t3) * (h * 0.09),
      w * 0.72,
      _kBlueGradient,
    );

    // 5. Soft Chromatic Undulating Ribbon (elliptical radial gradient — zero Path/blur cost)
    final waveShift = math.sin(t1);
    final ribbonCenterX = w * 0.50 + waveShift * (w * 0.08);
    final ribbonCenterY = h * 0.46 + waveShift * 26.0;
    final ribbonRadius = w * 0.78;
    canvas.save();
    canvas.translate(ribbonCenterX, ribbonCenterY);
    canvas.rotate(-0.14 + waveShift * 0.08);
    canvas.scale(1.15, 0.34);
    _paint.shader = _kWaveGradient.createShader(
      Rect.fromCircle(center: Offset.zero, radius: ribbonRadius),
    );
    canvas.drawCircle(Offset.zero, ribbonRadius, _paint);
    canvas.restore();

    // 6. Ambient Floating Center Micro-Glow
    _drawOrb(
      canvas,
      w * 0.50 + math.sin(t1) * (w * 0.08),
      h * 0.45 + math.cos(t1) * (h * 0.06),
      w * 0.68,
      _kCenterGlowGradient,
    );
  }

  void _drawOrb(
    Canvas canvas,
    double cx,
    double cy,
    double radius,
    RadialGradient gradient,
  ) {
    final center = Offset(cx, cy);
    _paint.shader = gradient.createShader(
      Rect.fromCircle(center: center, radius: radius),
    );
    canvas.drawCircle(center, radius, _paint);
  }

  @override
  bool shouldRepaint(covariant _IptvAmbientMeshPainter oldDelegate) {
    return oldDelegate._animation != _animation;
  }
}
