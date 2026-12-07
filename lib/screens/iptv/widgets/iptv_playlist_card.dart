import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/theme.dart';
import '../../../core/typography.dart';
import '../../../models/iptv_playlist.dart';
import '../../../providers/iptv_providers.dart';
import '../../../providers/theme_provider.dart';
import '../../../widgets/tv_focus_wrapper.dart';
import 'iptv_add_source_dialog.dart';
import 'iptv_channel_browser_sheet.dart';
import 'iptv_home_dialogs.dart';
import 'iptv_svg_icon.dart';

/// Card component representing an imported IPTV playlist (drag/select handle,
/// playlist title, date & channel count metadata, source URL, stale badge, and options menu).
/// Matches the APK's per-playlist `progressLoading` sync indicator and `showExpiredDialog` pattern.
class IptvPlaylistCard extends ConsumerStatefulWidget {
  final IptvPlaylist playlist;
  final bool isGrid;
  final int? index;
  final bool selectionMode;
  final bool isSelected;
  final VoidCallback? onToggleSelect;
  final VoidCallback? onLongPress;

  const IptvPlaylistCard({
    super.key,
    required this.playlist,
    this.isGrid = false,
    this.index,
    this.selectionMode = false,
    this.isSelected = false,
    this.onToggleSelect,
    this.onLongPress,
  });

  @override
  ConsumerState<IptvPlaylistCard> createState() => _IptvPlaylistCardState();
}

class _IptvPlaylistCardState extends ConsumerState<IptvPlaylistCard> {
  final GlobalKey<PopupMenuButtonState<String>> _menuKey =
      GlobalKey<PopupMenuButtonState<String>>();

  IptvPlaylist get playlist => widget.playlist;
  bool get isGrid => widget.isGrid;
  int? get index => widget.index;
  bool get selectionMode => widget.selectionMode;
  bool get isSelected => widget.isSelected;
  VoidCallback? get onToggleSelect => widget.onToggleSelect;
  VoidCallback? get onLongPress => widget.onLongPress;

  void _handleCardTap(BuildContext context) {
    HapticFeedback.selectionClick();
    if (selectionMode) {
      onToggleSelect?.call();
    } else {
      IptvChannelBrowserSheet.show(context, playlist);
    }
  }

  Color _getAvatarColor(String name) {
    const colors = [
      Color(0xFFE58344),
      Color(0xFFDE6251),
      Color(0xFF4A90E2),
      Color(0xFF5B9E77),
      Color(0xFF9B51E0),
      Color(0xFFE6A23C),
      Color(0xFF3AAFA9),
    ];
    return colors[name.hashCode.abs() % colors.length];
  }

  static final RegExp _kWhitespaceRegex = RegExp(r'\s+');

  String _getInitials(String name) {
    final clean = name.trim();
    if (clean.isEmpty) return 'P';
    final parts = clean.split(_kWhitespaceRegex);
    if (parts.length >= 2 && parts[0].isNotEmpty && parts[1].isNotEmpty) {
      return '${parts[0][0]}${parts[1][0]}'.toUpperCase();
    }
    return clean.substring(0, 1).toUpperCase();
  }

  String _formatDate(DateTime dt) {
    final day = dt.day.toString().padLeft(2, '0');
    final month = dt.month.toString().padLeft(2, '0');
    final year = dt.year.toString();
    return '$day/$month/$year';
  }

  Future<void> _syncWithProgress(BuildContext context) async {
    try {
      await ref
          .read(iptvPlaylistsProvider.notifier)
          .refreshPlaylist(playlist.id, force: true);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Sync failed: ${e.toString().replaceFirst(RegExp(r'^Bad state:\s*'), '')}'),
            backgroundColor: GoPlayTheme.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  void _handleMenuAction(BuildContext context, WidgetRef ref, String action) async {
    switch (action) {
      case 'edit':
        await IptvAddSourceDialog.show(context, existingPlaylist: playlist);
        break;

      case 'refresh':
        HapticFeedback.lightImpact();
        await _syncWithProgress(context);
        break;

      case 'rename':
        final controller = TextEditingController(text: playlist.name);
        final themeMode = ref.read(activeThemeModeProvider);
        final accentColor = ref.read(activeAccentColorProvider);
        String? newName;
        try {
          newName = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: themeMode.surfaceContainerHigh,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(color: themeMode.dividerColor),
              ),
              title: Text(
                'Rename Playlist',
                style: TextStyle(color: themeMode.onSurfaceColor, fontWeight: FontWeight.bold),
              ),
              content: TextField(
                controller: controller,
                autofocus: true,
                style: TextStyle(color: themeMode.onSurfaceColor),
                decoration: InputDecoration(
                  filled: true,
                  fillColor: themeMode.cardColor,
                  hintText: 'Enter new playlist name',
                  hintStyle: TextStyle(color: themeMode.onSurfaceMutedColor),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide(color: themeMode.dividerColor),
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(null),
                  child: Text('CANCEL', style: TextStyle(color: themeMode.onSurfaceMutedColor)),
                ),
                ElevatedButton(
                  onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: accentColor.color,
                    foregroundColor: accentColor.onAccentColor,
                  ),
                  child: const Text('SAVE'),
                ),
              ],
            ),
          );
        } finally {
          controller.dispose();
        }

        if (newName != null && newName.isNotEmpty && newName != playlist.name) {
          final updated = playlist.copyWith(name: newName);
          await ref.read(iptvPlaylistsProvider.notifier).updatePlaylist(updated);
        }
        break;

      case 'copy_url':
        HapticFeedback.selectionClick();
        await Clipboard.setData(ClipboardData(text: playlist.url));
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Playlist URL copied to clipboard'),
              duration: Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
        break;

      case 'export_m3u':
        HapticFeedback.selectionClick();
        final exported =
            await ref.read(iptvRepositoryProvider).exportM3u([playlist.id]);
        await Clipboard.setData(ClipboardData(text: exported.m3u));
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'M3U playlist copied (${exported.totalChannels} items)',
              ),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
        break;

      case 'info':
        await IptvPlaylistInfoDialog.show(context, playlist);
        break;

      case 'epg':
        await IptvManageEpgSheet.show(context);
        break;

      case 'delete':
        HapticFeedback.heavyImpact();
        final themeMode = ref.read(activeThemeModeProvider);
        final confirm = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            backgroundColor: themeMode.surfaceContainerHigh,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: themeMode.dividerColor),
            ),
            title: Text(
              'Delete Playlist?',
              style: TextStyle(
                color: themeMode.onSurfaceColor,
                fontWeight: FontWeight.bold,
              ),
            ),
            content: Text(
              'Are you sure you want to remove "${playlist.name}"? This action cannot be undone.',
              style: TextStyle(
                color: themeMode.onSurfaceVariantColor,
                fontSize: 13,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text(
                  'CANCEL',
                  style: TextStyle(color: themeMode.onSurfaceMutedColor),
                ),
              ),
              ElevatedButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: GoPlayTheme.error,
                  foregroundColor: Colors.white,
                ),
                child: const Text('DELETE'),
              ),
            ],
          ),
        );

        if (confirm == true) {
          await ref
              .read(iptvPlaylistsProvider.notifier)
              .deletePlaylist(playlist.id);
        }
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final syncState = ref.watch(
      iptvPlaylistSyncStatesProvider.select((m) => m[playlist.id]),
    );
    final isSyncing = syncState?.isSyncing ?? false;
    final syncError = syncState?.error;
    final avatarColor = _getAvatarColor(playlist.name);
    final initials = _getInitials(playlist.name);
    final dateStr = _formatDate(playlist.lastSync ?? playlist.addedAt);

    final hasEpg = playlist.epgUrl != null && playlist.epgUrl!.trim().isNotEmpty;
    final sourceSubtitle = playlist.displaySourceLabel;
    final hasSubtitle = sourceSubtitle.trim().isNotEmpty;
    final isStale = playlist.hasRemoteEndpoint &&
        playlist.lastSync != null &&
        !playlist.isCacheFresh;
    final selectedHighlight = selectionMode && isSelected;
    final cardBgColor = selectedHighlight
        ? accentColor.color.withValues(alpha: 0.14)
        : themeMode.cardColor;
    final borderColor = selectedHighlight
        ? accentColor.color
        : themeMode.dividerColor;
    const cardRadius = BorderRadius.all(Radius.circular(12));

    return Material(
      color: cardBgColor,
      shape: const RoundedRectangleBorder(borderRadius: cardRadius),
      clipBehavior: Clip.antiAlias,
      child: CustomPaint(
        foregroundPainter: _PlaylistCardBorderPainter(
          borderColor: borderColor,
          radius: 12.0,
          strokeWidth: 1.5,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                // 1. Leading 48dp touch-friendly drag handle (isolated from card tap/scale)
                if (!selectionMode)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: index != null
                        ? ReorderableDragStartListener(
                            index: index!,
                            child: Semantics(
                              label: 'Reorder ${playlist.name}',
                              child: MouseRegion(
                                cursor: SystemMouseCursors.grab,
                                child: SizedBox(
                                  width: 44,
                                  height: 48,
                                  child: ColoredBox(
                                    color: Colors.transparent,
                                    child: Center(
                                      child: IptvSvgIcon(
                                        IptvSvgIcons.dragHandle,
                                        color: themeMode.onSurfaceMutedColor
                                            .withAlpha(140),
                                        size: 22,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          )
                        : SizedBox(
                            width: 44,
                            height: 48,
                            child: Center(
                              child: IptvSvgIcon(
                                IptvSvgIcons.dragHandle,
                                color: themeMode.onSurfaceMutedColor
                                    .withAlpha(140),
                                size: 22,
                              ),
                            ),
                          ),
                  ),

                // 2. Main tappable card body (checkbox in multi-select + avatar + title/meta)
                Expanded(
                  child: TvFocusable(
                    excludeChildFocus: true,
                    borderRadius: cardRadius,
                    onTap: () => _handleCardTap(context),
                    onLongPress: selectionMode ? null : onLongPress,
                    child: InkWell(
                      canRequestFocus: false,
                      onTap: () => _handleCardTap(context),
                      onLongPress: selectionMode ? null : onLongPress,
                      borderRadius: cardRadius,
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          4,
                          14,
                          selectionMode ? 14 : 4,
                          14,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            if (selectionMode) ...[
                              SizedBox(
                                width: 44,
                                height: 48,
                                child: Center(
                                  child: IptvSvgIcon(
                                    isSelected
                                        ? IptvSvgIcons.checkSquare
                                        : IptvSvgIcons.dragHandle,
                                    color: isSelected
                                        ? accentColor.color
                                        : themeMode.onSurfaceMutedColor,
                                    size: 22,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                            ],

                            // Circle Avatar with Initials
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                color: avatarColor,
                                shape: BoxShape.circle,
                              ),
                              alignment: Alignment.center,
                              child: Text(
                                initials,
                                style: const TextStyle(
                                  fontFamily: GoPlayType.family,
                                  fontSize: GoPlayType.md,
                                  fontWeight: FontWeight.w700,
                                  height: GoPlayType.leadingFlat,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                            const SizedBox(width: 14),

                            // Title, Date/Channel Count, and URL Column
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // Playlist Name
                                  Text(
                                    playlist.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontFamily: GoPlayType.family,
                                      fontSize: GoPlayType.md,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.2,
                                      height: GoPlayType.leadingSnug,
                                      color: themeMode.onSurfaceColor,
                                    ),
                                  ),
                                  const SizedBox(height: 4),

                                  // Date & channel count (e.g. "24/11/2026 • 76 ch") + optional badges
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          '$dateStr • ${playlist.effectiveChannelCount} ch',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontFamily: GoPlayType.family,
                                            fontSize: GoPlayType.sm,
                                            fontWeight: FontWeight.w500,
                                            height: GoPlayType.leadingFlat,
                                            color:
                                                themeMode.onSurfaceMutedColor,
                                          ),
                                        ),
                                      ),
                                      if (isSyncing) ...[
                                        const SizedBox(width: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color:
                                                accentColor.color.withAlpha(25),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            'SYNCING',
                                            style: TextStyle(
                                              fontFamily: GoPlayType.family,
                                              fontSize: GoPlayType.xs,
                                              fontWeight: FontWeight.w700,
                                              letterSpacing:
                                                  GoPlayType.trackingMeta,
                                              height: GoPlayType.leadingFlat,
                                              color: accentColor.color,
                                            ),
                                          ),
                                        ),
                                      ] else if (syncError != null) ...[
                                        const SizedBox(width: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color:
                                                GoPlayTheme.error.withAlpha(30),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: const Text(
                                            'SYNC ERROR',
                                            style: TextStyle(
                                              fontFamily: GoPlayType.family,
                                              fontSize: GoPlayType.xs,
                                              fontWeight: FontWeight.w700,
                                              letterSpacing:
                                                  GoPlayType.trackingMeta,
                                              height: GoPlayType.leadingFlat,
                                              color: GoPlayTheme.error,
                                            ),
                                          ),
                                        ),
                                      ] else if (isStale) ...[
                                        const SizedBox(width: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFF59E0B)
                                                .withAlpha(28),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: const Text(
                                            'STALE',
                                            style: TextStyle(
                                              fontFamily: GoPlayType.family,
                                              fontSize: GoPlayType.xs,
                                              fontWeight: FontWeight.w700,
                                              letterSpacing:
                                                  GoPlayType.trackingMeta,
                                              height: GoPlayType.leadingFlat,
                                              color: Color(0xFFF59E0B),
                                            ),
                                          ),
                                        ),
                                      ],
                                      if (hasEpg) ...[
                                        const SizedBox(width: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color:
                                                accentColor.color.withAlpha(25),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            'EPG',
                                            style: TextStyle(
                                              fontFamily: GoPlayType.family,
                                              fontSize: GoPlayType.xs,
                                              fontWeight: FontWeight.w700,
                                              letterSpacing:
                                                  GoPlayType.trackingMeta,
                                              height: GoPlayType.leadingFlat,
                                              color: accentColor.color,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  if (syncError != null) ...[
                                    const SizedBox(height: 3),
                                    Text(
                                      syncError,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontFamily: GoPlayType.family,
                                        fontSize: GoPlayType.xs,
                                        fontWeight: FontWeight.w500,
                                        height: GoPlayType.leadingSnug,
                                        color: GoPlayTheme.error,
                                      ),
                                    ),
                                  ] else if (hasSubtitle) ...[
                                    const SizedBox(height: 3),

                                    // Compact source URL or local filename
                                    Text(
                                      sourceSubtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: GoPlayType.family,
                                        fontSize: GoPlayType.xs,
                                        fontWeight: FontWeight.w400,
                                        height: GoPlayType.leadingSnug,
                                        color: themeMode.onSurfaceMutedColor
                                            .withValues(alpha: 0.85),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

                // 3. Trailing 3-dots popup menu (48dp touch target, isolated from card tap/scale, hidden in multi-select)
                if (!selectionMode)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Theme(
                      data: Theme.of(context).copyWith(
                        dividerColor: themeMode.dividerColor,
                        splashColor: accentColor.color.withValues(alpha: 0.12),
                        highlightColor:
                            accentColor.color.withValues(alpha: 0.08),
                      ),
                      child: TvFocusable(
                        isCircle: true,
                        excludeChildFocus: true,
                        semanticLabel: 'Playlist Options',
                        onTap: () => _menuKey.currentState?.showButtonMenu(),
                        child: PopupMenuButton<String>(
                          key: _menuKey,
                          icon: IptvSvgIcon(
                            IptvSvgIcons.moreVertical,
                            color: themeMode.onSurfaceMutedColor,
                            size: 22,
                          ),
                          iconSize: 22,
                          style: IconButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            fixedSize: const Size(48, 48),
                            tapTargetSize: MaterialTapTargetSize.padded,
                          ),
                          tooltip: 'Playlist Options',
                          color: themeMode.cardColor,
                          surfaceTintColor: Colors.transparent,
                          elevation: 4,
                          shadowColor: Colors.black.withValues(alpha: 0.35),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(minWidth: 200),
                          position: PopupMenuPosition.under,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          menuPadding: const EdgeInsets.symmetric(vertical: 6),
                          onSelected: (val) =>
                              _handleMenuAction(context, ref, val),
                          itemBuilder: (ctx) => [
                            if (playlist.canResync)
                              _buildMenuItem(
                                value: 'refresh',
                                icon: IptvSvgIcons.refresh,
                                title: 'Re-sync Channels',
                                iconColor: themeMode.onSurfaceColor
                                    .withValues(alpha: 0.85),
                                textColor: themeMode.onSurfaceColor,
                              ),
                            _buildMenuItem(
                              value: 'edit',
                              icon: IptvSvgIcons.sliders,
                              title: 'Edit Source',
                              iconColor: themeMode.onSurfaceColor
                                  .withValues(alpha: 0.85),
                              textColor: themeMode.onSurfaceColor,
                            ),
                            _buildMenuItem(
                              value: 'rename',
                              icon: IptvSvgIcons.edit,
                              title: 'Rename Playlist',
                              iconColor: themeMode.onSurfaceColor
                                  .withValues(alpha: 0.85),
                              textColor: themeMode.onSurfaceColor,
                            ),
                            if (playlist.url.trim().isNotEmpty)
                              _buildMenuItem(
                                value: 'copy_url',
                                icon: IptvSvgIcons.copy,
                                title: 'Copy Source URL',
                                iconColor: themeMode.onSurfaceColor
                                    .withValues(alpha: 0.85),
                                textColor: themeMode.onSurfaceColor,
                              ),
                            _buildMenuItem(
                              value: 'export_m3u',
                              icon: IptvSvgIcons.download,
                              title: 'Export M3U Playlist',
                              iconColor: themeMode.onSurfaceColor
                                  .withValues(alpha: 0.85),
                              textColor: themeMode.onSurfaceColor,
                            ),
                            _buildMenuItem(
                              value: 'epg',
                              icon: IptvSvgIcons.epg,
                              title: 'TV Guide / EPG',
                              iconColor: accentColor.color,
                              textColor: themeMode.onSurfaceColor,
                            ),
                            _buildMenuItem(
                              value: 'info',
                              icon: IptvSvgIcons.info,
                              title: 'Playlist Info',
                              iconColor: themeMode.onSurfaceColor
                                  .withValues(alpha: 0.85),
                              textColor: themeMode.onSurfaceColor,
                            ),
                            const PopupMenuDivider(height: 12),
                            _buildMenuItem(
                              value: 'delete',
                              icon: IptvSvgIcons.delete,
                              title: 'Delete Playlist',
                              iconColor: GoPlayTheme.error,
                              textColor: GoPlayTheme.error,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            if (isSyncing)
              LinearProgressIndicator(
                minHeight: 2.5,
                backgroundColor: Colors.transparent,
                valueColor: AlwaysStoppedAnimation<Color>(accentColor.color),
              ),
          ],
        ),
      ),
    );
  }

  PopupMenuItem<String> _buildMenuItem({
    required String value,
    required String icon,
    required String title,
    required Color iconColor,
    required Color textColor,
    double size = 18,
  }) {
    return PopupMenuItem<String>(
      value: value,
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          IptvSvgIcon(icon, color: iconColor, size: size),
          const SizedBox(width: 12),
          Text(
            title,
            style: TextStyle(
              fontFamily: GoPlayType.family,
              color: textColor,
              fontSize: GoPlayType.base,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

/// Custom painter that draws a 1.5dp left-side accent border wrapping smoothly
/// around the top-left and bottom-left 12dp corners and fading to 0% alpha
/// at the top and bottom endpoints.
class _PlaylistCardBorderPainter extends CustomPainter {
  final Color borderColor;
  final double radius;
  final double strokeWidth;

  const _PlaylistCardBorderPainter({
    required this.borderColor,
    this.radius = 12.0,
    this.strokeWidth = 1.5,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || borderColor.a == 0) return;

    final halfStroke = strokeWidth / 2.0;
    final cornerRadius = (radius - halfStroke).clamp(1.0, radius);
    final fadeEndX = (radius * 1.75).clamp(radius, size.width);

    final leftPath = Path()
      ..moveTo(fadeEndX, halfStroke)
      ..lineTo(radius, halfStroke)
      ..arcToPoint(
        Offset(halfStroke, radius),
        radius: Radius.circular(cornerRadius),
        clockwise: false,
      )
      ..lineTo(halfStroke, size.height - radius)
      ..arcToPoint(
        Offset(radius, size.height - halfStroke),
        radius: Radius.circular(cornerRadius),
        clockwise: false,
      )
      ..lineTo(fadeEndX, size.height - halfStroke);

    final cornerStop = ((radius * 0.85) / size.width).clamp(0.0, 1.0);
    final fadeEndStop = (fadeEndX / size.width).clamp(cornerStop, 1.0);

    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..shader = LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: [
          borderColor,
          borderColor.withValues(alpha: borderColor.a * 0.45),
          borderColor.withValues(alpha: 0.0),
          borderColor.withValues(alpha: 0.0),
        ],
        stops: [
          0.0,
          cornerStop,
          fadeEndStop,
          1.0,
        ],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));

    canvas.drawPath(leftPath, paint);
  }

  @override
  bool shouldRepaint(covariant _PlaylistCardBorderPainter oldDelegate) =>
      oldDelegate.borderColor != borderColor ||
      oldDelegate.radius != radius ||
      oldDelegate.strokeWidth != strokeWidth;
}

