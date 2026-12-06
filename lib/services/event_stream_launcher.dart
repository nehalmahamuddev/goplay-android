import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import '../core/theme.dart';
import '../core/typography.dart';
import '../models/event.dart';
import '../widgets/tv_focus_wrapper.dart';
import '../widgets/tv_modal.dart';
import 'playback/playback_session.dart';

/// Parsed stream option metadata matching base APK `Yyc/h` quality extraction.
class _StreamOptionLabel {
  final String name;
  final String? badge;

  const _StreamOptionLabel({required this.name, this.badge});

  static final RegExp _qualityRegex = RegExp(
    r'\b(\d{3,4}[pi]|4K|UHD|FHD|HD|SD)\b',
    caseSensitive: false,
  );

  factory _StreamOptionLabel.parse(String raw) {
    final trimmed = raw.trim();
    final match = _qualityRegex.firstMatch(trimmed);
    if (match == null) {
      return _StreamOptionLabel(name: trimmed);
    }
    final badge = match.group(1)!.toUpperCase();
    final cleanedName = trimmed
        .replaceFirst(match.group(0)!, '')
        .replaceAll(RegExp(r'^[\s\-|]+|[\s\-|]+$'), '')
        .trim();
    return _StreamOptionLabel(
      name: cleanedName.isEmpty ? trimmed : cleanedName,
      badge: badge,
    );
  }
}

/// Convenience launcher delegating Live Event launch prep to [PlaybackSessionCoordinator].
///
/// Mirrors `base (3).apk` (`Lsc/k` / `LinksDialog`):
/// - Single stream link: launches `PlayerScreen` directly.
/// - Multiple stream links: presents a stream picker sheet/dialog with quality
///   badges before launching `PlayerScreen` on the selected server.
class EventStreamLauncher {
  EventStreamLauncher._();

  static const PlaybackSessionCoordinator _coordinator = PlaybackSessionCoordinator();

  static List<String> _resolveLinkLabels(SportEvent event) {
    if (event.linkNames.isNotEmpty) {
      return event.linkNames;
    }
    if (event.inlineStreams.isNotEmpty) {
      return [
        for (int i = 0; i < event.inlineStreams.length; i++)
          (event.inlineStreams[i]['channel_name'] as String? ??
                  event.inlineStreams[i]['name'] as String? ??
                  'Stream ${i + 1}')
              .trim(),
      ];
    }
    final cached = _coordinator.resolver.getCachedEventStreams(event);
    if (cached != null && cached.isNotEmpty) {
      return [for (final ch in cached) ch.name];
    }
    return event.channels;
  }

  /// Resolves event streams, shows stream picker when >1 option exists, and pushes `PlayerScreen`.
  static Future<void> launch(BuildContext context, SportEvent event) async {
    final initialArgs = _coordinator.buildEventLaunch(event);
    if (initialArgs == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No active streams available yet. Check back closer to kickoff.'),
          backgroundColor: GoPlayTheme.error,
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }

    final labels = _resolveLinkLabels(event);
    int selectedIndex = 0;

    if (labels.length > 1) {
      final picked = await _showLinksPicker(context, event, labels);
      if (picked == null || !context.mounted) return;
      selectedIndex = picked;
    }

    final args = _coordinator.buildEventLaunch(
      event,
      initialServerIndex: selectedIndex,
    );
    if (args == null || !context.mounted) return;
    await context.push(args.routeLocation, extra: args.toExtra());
  }

  static Future<int?> _showLinksPicker(
    BuildContext context,
    SportEvent event,
    List<String> labels,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final title = '${event.homeTeam.name} vs ${event.awayTeam.name}';
    final subtitle = event.league.isNotEmpty
        ? '${event.sport} · ${event.league}'
        : event.sport;

    return showAdaptiveSheet<int>(
      context: context,
      isScrollControlled: true,
      backgroundColor: isDark ? const Color(0xFF161616) : cs.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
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
                Row(
                  children: [
                    if (event.isLive)
                      Container(
                        width: 4,
                        height: 28,
                        margin: const EdgeInsets.only(right: 10),
                        decoration: BoxDecoration(
                          color: GoPlayTheme.liveBadge,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: (theme.textTheme.titleMedium ?? GoPlayType.title)
                                .copyWith(
                              color: cs.onSurface,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (subtitle.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: GoPlayType.bodySmall.copyWith(
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Text(
                  'SELECT STREAM (${labels.length})',
                  style: GoPlayType.labelSmall.copyWith(
                    color: cs.onSurfaceVariant,
                    letterSpacing: 1.1,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.45,
                  ),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: labels.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (_, index) {
                      final parsed = _StreamOptionLabel.parse(labels[index]);
                      return TvFocusable(
                        borderRadius: BorderRadius.circular(14),
                        onTap: () => Navigator.pop(sheetContext, index),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: isDark
                                ? const Color(0xFF202020)
                                : cs.surfaceContainerHighest.withValues(alpha: 0.5),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: cs.onSurface.withValues(alpha: 0.08),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.play_circle_outline_rounded,
                                size: 22,
                                color: cs.primary,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  parsed.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: GoPlayType.family,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurface,
                                  ),
                                ),
                              ),
                              if (parsed.badge != null) ...[
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: cs.primary.withValues(alpha: 0.16),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    parsed.badge!,
                                    style: TextStyle(
                                      fontFamily: GoPlayType.family,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: cs.primary,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
