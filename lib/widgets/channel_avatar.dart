import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../core/theme.dart';
import '../core/typography.dart';
import '../models/channel.dart';

/// Reusable lightweight channel avatar — extracted to avoid duplicating
/// the same logo/initials code in TrendingChannels and RecentlyWatched.
class ChannelAvatar extends StatelessWidget {
  final Channel channel;
  final double size;
  final bool showBorder;

  const ChannelAvatar({
    super.key,
    required this.channel,
    this.size = 52,
    this.showBorder = true,
  });

  static final _initialsStyle = GoPlayType.label.copyWith(
    color: GoPlayTheme.primary,
    fontWeight: FontWeight.w800,
  );

  static const _liveBorder = Border.fromBorderSide(
    BorderSide(
      color: Color(0x50C8FF00), // GoPlayTheme.primary @ 31%
      width: 2,
    ),
  );

  static const _defaultBorder = Border.fromBorderSide(
    BorderSide(
      color: GoPlayTheme.cardBorder,
      width: 2,
    ),
  );

  static Widget _buildCircularImage(
    BuildContext context,
    ImageProvider<Object> imageProvider,
  ) {
    return DecoratedBox(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        image: DecorationImage(
          image: imageProvider,
          fit: BoxFit.cover,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final initials = channel.initials;
    final logoUrl = channel.logo?.trim();
    final hasLogo = logoUrl != null && logoUrl.isNotEmpty;
    final fallback = Center(child: Text(initials, style: _initialsStyle));

    Widget child;
    if (hasLogo) {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final cachePx = (size * dpr).round().clamp(32, 512);
      child = CachedNetworkImage(
        imageUrl: logoUrl,
        fit: BoxFit.cover,
        memCacheWidth: cachePx,
        memCacheHeight: cachePx,
        fadeInDuration: Duration.zero,
        fadeOutDuration: Duration.zero,
        imageBuilder: _buildCircularImage,
        placeholder: (_, _) => fallback,
        errorWidget: (_, _, _) => fallback,
      );
    } else {
      child = fallback;
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        shape: BoxShape.circle,
        border: showBorder
            ? (channel.isLive ? _liveBorder : _defaultBorder)
            : null,
      ),
      child: SizedBox(
        width: size,
        height: size,
        child: child,
      ),
    );
  }
}
