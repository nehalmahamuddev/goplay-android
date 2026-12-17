import 'dart:convert';
import 'dart:io' show gzip;

import '../../models/channel.dart';
import '../../models/drm_config.dart';
import '../../models/iptv_playlist.dart';
import 'stream_url_parser.dart';

/// Top-level result returned from isolate M3U/JSON playlist parsing.
class ParsedPlaylistResult {
  final List<Channel> channels;
  final String? detectedEpgUrl;

  const ParsedPlaylistResult({
    required this.channels,
    this.detectedEpgUrl,
  });
}

/// Isolate argument payload for [isolateParsePlaylist].
class PlaylistParseParams {
  final String content;
  final String playlistId;
  final Map<String, String> baseHeaders;
  final DrmConfig? defaultDrm;
  final String? defaultManifestType;

  const PlaylistParseParams({
    required this.content,
    required this.playlistId,
    this.baseHeaders = const {},
    this.defaultDrm,
    this.defaultManifestType,
  });
}

ParsedPlaylistResult isolateParsePlaylist(PlaylistParseParams params) {
  return parseM3uOrJsonContent(
    params.content,
    params.playlistId,
    baseHeaders: params.baseHeaders,
    defaultDrm: params.defaultDrm,
    defaultManifestType: params.defaultManifestType,
  );
}

/// Isolate argument payload for [isolateParseXmltvBytes].
class XmltvParseParams {
  final List<int> bytes;
  final DateTime now;
  final Duration pastWindow;
  final Duration futureWindow;

  const XmltvParseParams({
    required this.bytes,
    required this.now,
    this.pastWindow = const Duration(hours: 6),
    this.futureWindow = const Duration(hours: 48),
  });
}

/// Decompresses optional gzip bytes, decodes UTF-8, and parses XMLTV EPG data
/// with sliding time-window pruning entirely off the UI isolate.
Map<String, List<IptvEpgProgramme>> isolateParseXmltvBytes(
  XmltvParseParams params,
) {
  final bytes = params.bytes;
  if (bytes.isEmpty) return const {};
  final xmlBytes =
      (bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b)
          ? gzip.decode(bytes)
          : bytes;
  final xmlContent = utf8.decode(xmlBytes, allowMalformed: true);
  return parseXmltvEpg(
    xmlContent,
    now: params.now,
    pastWindow: params.pastWindow,
    futureWindow: params.futureWindow,
  );
}

/// Pure function to normalize a channel key for EPG lookup
/// (`lowercase().replaceAll(' ', '')`).
String normalizeEpgKey(String raw) =>
    raw.trim().toLowerCase().replaceAll(' ', '');

/// Quality suffix regex used when normalizing channel names for EPG fallback.
final RegExp kEpgQualityRegex =
    RegExp(r'(\s+hd|\s+fhd|\s+sd|\s+4k)$', caseSensitive: false);

/// Matches an EPG programme list for [channel] using `tvgId` first, then
/// [kEpgQualityRegex]-stripped `channel.name` fallback.
List<IptvEpgProgramme> lookupEpgProgrammesForChannel(
  Channel channel,
  Map<String, List<IptvEpgProgramme>> epgMap,
) {
  if (epgMap.isEmpty) return const [];

  if (channel.tvgId != null && channel.tvgId!.trim().isNotEmpty) {
    final key = normalizeEpgKey(channel.tvgId!);
    final matched = epgMap[key];
    if (matched != null && matched.isNotEmpty) return matched;
  }

  final rawTitle = channel.name.trim();
  if (rawTitle.isNotEmpty) {
    final stripped = rawTitle.replaceFirst(kEpgQualityRegex, '');
    final fallbackKey = normalizeEpgKey(stripped);
    final matched = epgMap[fallbackKey];
    if (matched != null && matched.isNotEmpty) return matched;

    final rawKey = normalizeEpgKey(rawTitle);
    final matchedRaw = epgMap[rawKey];
    if (matchedRaw != null && matchedRaw.isNotEmpty) return matchedRaw;
  }

  return const [];
}

/// Formats one or more [playlists] as a lossless `#EXTM3U` document preserving
/// `url-tvg`, `#KODIPROP` (DRM + manifest + license headers), `#EXTVLCOPT`,
/// and `#EXTHTTP` headers so exported playlists round-trip cleanly.
String buildM3uExportString(
  Iterable<IptvPlaylist> playlists, {
  Map<String, List<Channel>>? channelsByPlaylistId,
}) {
  final epgUrls = <String>{};
  for (final p in playlists) {
    final epg = p.epgUrl?.trim();
    if (epg != null && epg.isNotEmpty) {
      epgUrls.add(epg);
    }
  }

  final buffer = StringBuffer('#EXTM3U');
  if (epgUrls.isNotEmpty) {
    buffer.write(' url-tvg="${epgUrls.join(',')}"');
  }
  buffer.writeln();

  for (final p in playlists) {
    final channels = channelsByPlaylistId?[p.id] ?? p.channels;
    for (final ch in channels) {
      final tvgId = ch.tvgId?.isNotEmpty == true ? ch.tvgId! : ch.id;
      final logo = ch.logo != null && ch.logo!.isNotEmpty
          ? ' tvg-logo="${_escapeM3uAttr(ch.logo!)}"'
          : '';
      final group = ch.category != null && ch.category!.isNotEmpty
          ? ' group-title="${_escapeM3uAttr(ch.category!)}"'
          : '';
      final tvgUrlAttr = ch.tvgUrl != null && ch.tvgUrl!.isNotEmpty
          ? ' tvg-url="${_escapeM3uAttr(ch.tvgUrl!)}"'
          : '';

      buffer.writeln(
        '#EXTINF:-1 tvg-id="${_escapeM3uAttr(tvgId)}"$logo$tvgUrlAttr$group,${ch.name}',
      );

      // Emit #KODIPROP tags for DRM and manifest hints.
      final drm = ch.drm;
      final manifestType =
          drm?.manifestType ?? ch.headers['X-Manifest-Type']?.toString();
      if (manifestType != null &&
          manifestType.trim().isNotEmpty &&
          manifestType.trim().toLowerCase() != 'auto') {
        buffer.writeln(
          '#KODIPROP:inputstream.adaptive.manifest_type=${manifestType.trim()}',
        );
      }

      if (drm != null) {
        final licenseType = switch (drm.type) {
          DrmType.clearkey => 'clearkey',
          DrmType.widevine => 'com.widevine.alpha',
          DrmType.playready => 'com.microsoft.playready',
        };
        buffer.writeln(
          '#KODIPROP:inputstream.adaptive.license_type=$licenseType',
        );

        String? licenseKeyValue;
        if (drm.isClearKey) {
          if (drm.clearKeys != null && drm.clearKeys!.isNotEmpty) {
            licenseKeyValue = drm.clearKeys!.entries
                .map((e) => '${e.key}:${e.value}')
                .join(',');
          } else if (drm.kid != null && drm.key != null) {
            licenseKeyValue = '${drm.kid}:${drm.key}';
          } else if (drm.licenseUrl != null && drm.licenseUrl!.isNotEmpty) {
            licenseKeyValue = drm.licenseUrl;
          }
        } else if (drm.licenseUrl != null && drm.licenseUrl!.isNotEmpty) {
          licenseKeyValue = drm.licenseUrl;
        }

        if (licenseKeyValue != null && licenseKeyValue.isNotEmpty) {
          buffer.writeln(
            '#KODIPROP:inputstream.adaptive.license_key=$licenseKeyValue',
          );
        }

        if (drm.licenseHeaders != null && drm.licenseHeaders!.isNotEmpty) {
          final encodedLicHeaders = drm.licenseHeaders!.entries
              .map((e) => '${e.key}=${Uri.encodeComponent(e.value)}')
              .join('&');
          buffer.writeln(
            '#KODIPROP:inputstream.adaptive.license_headers=$encodedLicHeaders',
          );
        }
      }

      // Emit #EXTVLCOPT for standard HTTP headers and #EXTHTTP for remaining headers.
      final extraHeaders = <String, String>{};
      for (final entry in ch.headers.entries) {
        final key = entry.key;
        final val = entry.value?.toString().trim() ?? '';
        if (val.isEmpty) continue;
        final lower = key.toLowerCase();
        if (lower == 'x-manifest-type' || lower == 'x-subtitle-url') continue;
        switch (lower) {
          case 'user-agent':
            buffer.writeln('#EXTVLCOPT:http-user-agent=$val');
            break;
          case 'referer':
          case 'referrer':
            buffer.writeln('#EXTVLCOPT:http-referrer=$val');
            break;
          case 'origin':
            buffer.writeln('#EXTVLCOPT:http-origin=$val');
            break;
          case 'cookie':
            buffer.writeln('#EXTVLCOPT:cookie=$val');
            break;
          default:
            extraHeaders[key] = val;
        }
      }
      if (extraHeaders.isNotEmpty) {
        buffer.writeln('#EXTHTTP:${jsonEncode(extraHeaders)}');
      }

      buffer.writeln(ch.streamUrl);
    }
  }
  return buffer.toString();
}

String _escapeM3uAttr(String raw) => raw.replaceAll('"', "'").trim();

// ─── Precompiled Regexes (zero per-line compilation churn) ──────────

final RegExp _kSupportedProtocolRegex = RegExp(
  r'^(https?|rtmp|rtsp|mms|udp|srt|wss?|ftp)://',
  caseSensitive: false,
);

final RegExp _kXmltvTimestampRegex = RegExp(
  r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})?(?:\s*([+-]\d{2}:?\d{2}|Z))?',
);

/// Single-pass `#EXTINF` / `#EXTM3U` attribute scanner extracting `key="val"`
/// or `key='val'` pairs without running 10 separate regexes per line.
final RegExp _kSinglePassAttrRegex = RegExp(
  r'''([a-zA-Z0-9_-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''',
);

final Map<String, ({RegExp dbl, RegExp sgl})> _kAttrRegexCache = {
  for (final name in const [
    'url-tvg',
    'x-tvg-url',
    'tvg-url',
    'tvg-logo',
    'group-title',
    'tvg-id',
    'tvg-name',
    'channel',
    'start',
    'stop',
  ])
    name: (
      dbl: RegExp('$name="([^"]*)"', caseSensitive: false),
      sgl: RegExp("$name='([^']*)'", caseSensitive: false),
    ),
};

String? _extractAttr(String line, List<String> names) {
  for (final name in names) {
    final pair = _kAttrRegexCache[name] ??
        (
          dbl: RegExp('$name="([^"]*)"', caseSensitive: false),
          sgl: RegExp("$name='([^']*)'", caseSensitive: false),
        );
    final quoted = pair.dbl.firstMatch(line);
    if (quoted != null) return quoted.group(1)?.trim();
    final singleQuoted = pair.sgl.firstMatch(line);
    if (singleQuoted != null) return singleQuoted.group(1)?.trim();
  }
  return null;
}

/// Finds the first `,` in an `#EXTINF:` line that lies OUTSIDE single/double
/// quotes, so titles containing commas (e.g. `BBC News, UK`) are preserved.
int _findExtInfTitleComma(String line) {
  var inDouble = false;
  var inSingle = false;
  for (var i = '#EXTINF:'.length; i < line.length; i++) {
    final ch = line.codeUnitAt(i);
    if (ch == 0x22 /* " */ && !inSingle) {
      inDouble = !inDouble;
    } else if (ch == 0x27 /* ' */ && !inDouble) {
      inSingle = !inSingle;
    } else if (ch == 0x2C /* , */ && !inDouble && !inSingle) {
      return i;
    }
  }
  return -1;
}

void _mergeKodiHeaderPairs(String raw, Map<String, String> target) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return;
  if (trimmed.startsWith('{')) {
    StreamUrlParser.mergeExtHttpHeaders(trimmed, target);
    return;
  }
  for (final part in trimmed.split('&')) {
    final eqIdx = part.indexOf('=');
    if (eqIdx <= 0) continue;
    final k = part.substring(0, eqIdx).trim();
    var v = part.substring(eqIdx + 1).trim();
    try {
      v = Uri.decodeComponent(v);
    } catch (_) {}
    if (k.isNotEmpty && v.isNotEmpty) {
      target[k] = v;
    }
  }
}

/// Parses either a M3U/M3U8 text playlist or a JSON playlist (`M3U8Entry` array
/// or flat channel array) purely in memory (safe for background isolates).
///
/// Uses zero-copy index line scanning (avoiding `LineSplitter().convert`
/// double-buffering), a single pre-compiled attribute regex pass per `#EXTINF`,
/// and copy-on-write header sharing to minimize GC churn on 50k+ channel feeds.
ParsedPlaylistResult parseM3uOrJsonContent(
  String content,
  String playlistId, {
  Map<String, String> baseHeaders = const {},
  DrmConfig? defaultDrm,
  String? defaultManifestType,
}) {
  final contentLen = content.length;
  var firstNonWs = 0;
  while (firstNonWs < contentLen && content.codeUnitAt(firstNonWs) <= 0x20) {
    firstNonWs++;
  }
  if (firstNonWs >= contentLen) {
    return const ParsedPlaylistResult(channels: []);
  }

  // Immutable shared headers reused across all channels that do not override
  // per-channel HTTP headers or manifest hints (avoids 4-5 Map copies/channel).
  final Map<String, String> sharedBaseHeaders = baseHeaders.isEmpty
      ? const <String, String>{}
      : Map<String, String>.unmodifiable(baseHeaders);
  final String? normalizedDefaultManifest =
      (defaultManifestType != null &&
              defaultManifestType.trim().isNotEmpty &&
              defaultManifestType.trim().toLowerCase() != 'auto')
          ? defaultManifestType.trim()
          : null;
  final Map<String, String> sharedDefaultFinalHeaders =
      (defaultDrm == null && normalizedDefaultManifest != null)
          ? Map<String, String>.unmodifiable({
              ...sharedBaseHeaders,
              'X-Manifest-Type': normalizedDefaultManifest,
            })
          : sharedBaseHeaders;

  final firstChar = content.codeUnitAt(firstNonWs);
  if (firstChar == 0x5B /* [ */ || firstChar == 0x7B /* { */) {
    try {
      final decoded = jsonDecode(
        firstNonWs == 0 ? content : content.substring(firstNonWs),
      );
      final List rawList;
      if (decoded is List) {
        rawList = decoded;
      } else if (decoded is Map) {
        final inner = decoded['channels'] ??
            decoded['items'] ??
            decoded['entries'] ??
            decoded['data'];
        if (inner is List) {
          rawList = inner;
        } else {
          rawList = [decoded];
        }
      } else {
        rawList = const [];
      }

      final channels = <Channel>[];
      var index = 0;
      for (final row in rawList) {
        if (row is! Map) continue;

        final extInf = row['EXTINF'] is Map ? row['EXTINF'] as Map : null;
        final kodiProp = row['KODIPROP'] is Map ? row['KODIPROP'] as Map : null;
        final extVlcOpt =
            row['EXTVLCOPT'] is Map ? row['EXTVLCOPT'] as Map : null;

        final rawUrl = (row['url'] ?? row['stream_url'] ?? row['streamUrl'] ?? '')
            .toString()
            .trim();
        if (rawUrl.isEmpty) continue;

        index++;
        final name = (extInf?['title'] ??
                extInf?['tvgName'] ??
                extInf?['tvg_name'] ??
                row['name'] ??
                row['title'] ??
                'Channel $index')
            .toString()
            .trim();
        final logo = (extInf?['tvgLogo'] ??
                extInf?['tvg_logo'] ??
                extInf?['logo'] ??
                row['logo'] ??
                row['tvg-logo'])
            ?.toString();
        final group = (extInf?['groupTitle'] ??
                extInf?['group_title'] ??
                extInf?['group-title'] ??
                row['group'] ??
                row['category'])
            ?.toString();
        final tvgId = (extInf?['tvgId'] ??
                extInf?['tvg_id'] ??
                extInf?['tvg-id'] ??
                row['tvgId'] ??
                row['tvg_id'])
            ?.toString();
        final tvgUrl = (extInf?['tvgUrl'] ??
                extInf?['tvg_url'] ??
                extInf?['tvg-url'] ??
                row['tvgUrl'] ??
                row['tvg_url'])
            ?.toString();

        Map<String, String>? customHeaders;
        Map<String, String> ensureEntryHeaders() =>
            customHeaders ??= Map<String, String>.from(sharedBaseHeaders);

        if (row['headers'] is Map && (row['headers'] as Map).isNotEmpty) {
          final target = ensureEntryHeaders();
          for (final h in (row['headers'] as Map).entries) {
            target[h.key.toString()] = h.value.toString();
          }
        }
        final exthttpRaw = row['exthttp']?.toString();
        if (exthttpRaw != null && exthttpRaw.trim().isNotEmpty) {
          StreamUrlParser.mergeExtHttpHeaders(exthttpRaw, ensureEntryHeaders());
        }
        final authRaw = row['authorization']?.toString();
        if (authRaw != null && authRaw.trim().isNotEmpty) {
          ensureEntryHeaders()['Authorization'] = authRaw.trim();
        }
        if (extVlcOpt != null) {
          final ua = extVlcOpt['httpUserAgent'] ?? extVlcOpt['http-user-agent'];
          final ref = extVlcOpt['httpReferrer'] ?? extVlcOpt['http-referrer'];
          final cookie = extVlcOpt['cookie'];
          final origin = extVlcOpt['httpOrigin'] ?? extVlcOpt['http-origin'];
          if (ua != null && ua.toString().isNotEmpty) {
            ensureEntryHeaders()['User-Agent'] = ua.toString();
          }
          if (ref != null && ref.toString().isNotEmpty) {
            ensureEntryHeaders()['Referer'] = ref.toString();
          }
          if (cookie != null && cookie.toString().isNotEmpty) {
            ensureEntryHeaders()['Cookie'] = cookie.toString();
          }
          if (origin != null && origin.toString().isNotEmpty) {
            ensureEntryHeaders()['Origin'] = origin.toString();
          }
        }

        String? entryManifest = defaultManifestType;
        DrmConfig? entryDrm = DrmConfig.fromJson(row['drm']) ?? defaultDrm;
        if (kodiProp != null) {
          final licType =
              (kodiProp['licenseType'] ?? kodiProp['license_type'])?.toString();
          final licKey =
              (kodiProp['licenseKey'] ?? kodiProp['license_key'])?.toString();
          final manifest =
              (kodiProp['manifestType'] ?? kodiProp['manifest_type'])
                  ?.toString();
          if (manifest != null && manifest.trim().isNotEmpty) {
            entryManifest = manifest.trim().toLowerCase();
          }
          entryDrm = StreamUrlParser.buildDrmFromKodiProps(
                licenseType: licType,
                licenseKey: licKey,
                manifestType: entryManifest,
                keyEncoding: defaultDrm?.keyEncoding,
                headers: customHeaders ?? sharedBaseHeaders,
              ) ??
              entryDrm;
        }

        final String finalStreamUrl;
        final Map<String, String> finalHeaders;
        final DrmConfig? finalDrm;

        if (!rawUrl.contains('|')) {
          finalStreamUrl = rawUrl;
          finalDrm = entryDrm;
          if (customHeaders == null &&
              entryManifest == defaultManifestType &&
              finalDrm == defaultDrm) {
            finalHeaders = sharedDefaultFinalHeaders;
          } else {
            final baseMap = customHeaders ?? sharedBaseHeaders;
            if (finalDrm == null &&
                entryManifest != null &&
                entryManifest.isNotEmpty &&
                entryManifest != 'auto') {
              finalHeaders = Map<String, String>.from(baseMap)
                ..['X-Manifest-Type'] = entryManifest;
            } else {
              finalHeaders = baseMap;
            }
          }
        } else {
          final parsedUrl = StreamUrlParser.parseUrlWithParams(
            rawUrl,
            baseHeaders: customHeaders ?? sharedBaseHeaders,
            baseDrm: entryDrm,
            baseManifestType: entryManifest,
          );
          finalStreamUrl = parsedUrl.url;
          finalDrm = parsedUrl.drm;
          if (finalDrm == null &&
              entryManifest != null &&
              entryManifest.isNotEmpty &&
              entryManifest != 'auto') {
            finalHeaders = Map<String, String>.from(parsedUrl.headers)
              ..['X-Manifest-Type'] = entryManifest;
          } else {
            finalHeaders = parsedUrl.headers;
          }
        }

        final trimmedTvgId = tvgId?.trim();
        final trimmedLogo = logo?.trim();
        final trimmedGroup = group?.trim();
        final trimmedTvgUrl = tvgUrl?.trim();

        channels.add(
          Channel(
            id: '${playlistId}_j_${(trimmedTvgId != null && trimmedTvgId.isNotEmpty) ? trimmedTvgId : index}_$index',
            name: name.isEmpty ? 'Channel $index' : name,
            logo: (trimmedLogo != null && trimmedLogo.isNotEmpty)
                ? trimmedLogo
                : null,
            category: (trimmedGroup != null && trimmedGroup.isNotEmpty)
                ? trimmedGroup
                : 'Undefined',
            tvgId: (trimmedTvgId != null && trimmedTvgId.isNotEmpty)
                ? trimmedTvgId
                : null,
            tvgUrl: (trimmedTvgUrl != null && trimmedTvgUrl.isNotEmpty)
                ? trimmedTvgUrl
                : null,
            streamUrl: finalStreamUrl,
            headers: finalHeaders,
            drm: finalDrm,
            isLive: true,
            quality: _inferQualityBadge(name),
            sortOrder: index,
          ),
        );
      }

      if (channels.isNotEmpty) {
        return ParsedPlaylistResult(channels: channels);
      }
    } catch (_) {
      // Fall through to M3U parser if not valid playlist JSON.
    }
  }

  final channels = <Channel>[];

  String? detectedEpgUrl;
  String? currentName;
  String? currentLogo;
  String? currentGroup;
  String? currentTvgId;
  String? currentTvgUrl;
  Map<String, String>? currentHeaders;
  Map<String, String>? currentLicenseHeaders;
  String? currentLicenseType;
  String? currentLicenseKey;
  var currentManifestType = defaultManifestType;
  var hasExtInf = false;

  Map<String, String> ensureHeaders() =>
      currentHeaders ??= Map<String, String>.from(sharedBaseHeaders);
  Map<String, String> ensureLicenseHeaders() =>
      currentLicenseHeaders ??= <String, String>{};

  void resetItemState() {
    currentName = null;
    currentLogo = null;
    currentGroup = null;
    currentTvgId = null;
    currentTvgUrl = null;
    currentHeaders = null;
    currentLicenseHeaders = null;
    currentLicenseType = null;
    currentLicenseKey = null;
    currentManifestType = defaultManifestType;
    hasExtInf = false;
  }

  var index = 0;
  var lineStart = firstNonWs;

  while (lineStart < contentLen) {
    var lineEnd = content.indexOf('\n', lineStart);
    if (lineEnd == -1) lineEnd = contentLen;
    final nextLineStart = lineEnd + 1;
    if (lineEnd > lineStart &&
        content.codeUnitAt(lineEnd - 1) == 0x0D /* \r */) {
      lineEnd--;
    }

    var trimStart = lineStart;
    var trimEnd = lineEnd;
    while (trimStart < trimEnd && content.codeUnitAt(trimStart) <= 0x20) {
      trimStart++;
    }
    while (trimEnd > trimStart && content.codeUnitAt(trimEnd - 1) <= 0x20) {
      trimEnd--;
    }
    lineStart = nextLineStart;
    if (trimStart >= trimEnd) continue;

    final line = content.substring(trimStart, trimEnd);
    final firstUnit = line.codeUnitAt(0);

    if (firstUnit == 0x23 /* # */) {
      if (line.startsWith('#EXTINF:')) {
        resetItemState();
        hasExtInf = true;

        final commaIndex = _findExtInfTitleComma(line);
        final attrSlice = commaIndex != -1
            ? line.substring('#EXTINF:'.length, commaIndex)
            : line.substring('#EXTINF:'.length);

        String? tvgName;
        if (attrSlice.contains('=')) {
          for (final m in _kSinglePassAttrRegex.allMatches(attrSlice)) {
            final key = m.group(1)!.toLowerCase();
            final rawVal = m.group(2) ?? m.group(3);
            if (rawVal == null) continue;
            final val = rawVal.trim();
            switch (key) {
              case 'tvg-logo':
                currentLogo ??= val;
                break;
              case 'group-title':
                currentGroup ??= val;
                break;
              case 'tvg-id':
                currentTvgId ??= val;
                break;
              case 'tvg-url':
                currentTvgUrl ??= val;
                break;
              case 'tvg-name':
                tvgName ??= val;
                break;
            }
          }
        }

        if (commaIndex != -1 && commaIndex < line.length - 1) {
          final titlePart = line.substring(commaIndex + 1).trim();
          currentName = titlePart.isNotEmpty ? titlePart : tvgName;
        } else {
          currentName = tvgName;
        }
        continue;
      }

      if (line.startsWith('#EXTM3U')) {
        final epgAttr =
            _extractAttr(line, const ['url-tvg', 'x-tvg-url', 'tvg-url']);
        if (epgAttr != null && epgAttr.isNotEmpty) {
          detectedEpgUrl = epgAttr;
        }
        continue;
      }

      if (line.startsWith('#EXTVLCOPT:')) {
        final opt = line.substring('#EXTVLCOPT:'.length).trim();
        final eqIdx = opt.indexOf('=');
        if (eqIdx > 0) {
          final k = opt.substring(0, eqIdx).trim().toLowerCase();
          final v = opt.substring(eqIdx + 1).trim();
          if (v.isNotEmpty) {
            switch (k) {
              case 'http-user-agent':
                ensureHeaders()['User-Agent'] = v;
                break;
              case 'http-referrer':
              case 'http-referer':
                ensureHeaders()['Referer'] = v;
                break;
              case 'cookie':
                ensureHeaders()['Cookie'] = v;
                break;
              case 'http-origin':
                ensureHeaders()['Origin'] = v;
                break;
            }
          }
        }
        continue;
      }

      if (line.startsWith('#EXTHTTP:')) {
        final rawHttp = line.substring('#EXTHTTP:'.length).trim();
        if (rawHttp.isNotEmpty) {
          StreamUrlParser.mergeExtHttpHeaders(rawHttp, ensureHeaders());
        }
        continue;
      }

      if (line.startsWith('#KODIPROP:')) {
        final prop = line.substring('#KODIPROP:'.length).trim();
        final eqIdx = prop.indexOf('=');
        if (eqIdx > 0) {
          final k = prop.substring(0, eqIdx).trim().toLowerCase();
          final v = prop.substring(eqIdx + 1).trim();
          if (k.contains('license_type') || k == 'licensetype') {
            currentLicenseType = v.toLowerCase();
          } else if (k.contains('license_key') || k == 'licensekey') {
            currentLicenseKey = v;
          } else if (k.contains('manifest_type') || k == 'manifesttype') {
            currentManifestType = v.toLowerCase();
          } else if (k.contains('stream_headers') || k == 'streamheaders') {
            _mergeKodiHeaderPairs(v, ensureHeaders());
          } else if (k.contains('license_headers') || k == 'licenseheaders') {
            _mergeKodiHeaderPairs(v, ensureLicenseHeaders());
          }
        }
        continue;
      }

      // Commented-out stream URL fallback (only lowercases `#`-prefixed lines).
      final lower = line.toLowerCase();
      if (!(lower.startsWith('#http://') ||
          lower.startsWith('#https://') ||
          lower.startsWith('#rtmp://') ||
          lower.startsWith('#rtsp://'))) {
        continue;
      }
    }

    final candidateStream =
        firstUnit == 0x23 /* # */ ? line.substring(1).trim() : line;

    final isSupportedProtocol =
        hasExtInf || _kSupportedProtocolRegex.hasMatch(candidateStream);
    if (!isSupportedProtocol) {
      continue;
    }

    final hasCustomDrmOrManifest = currentLicenseType != null ||
        currentLicenseKey != null ||
        currentLicenseHeaders != null ||
        currentManifestType != defaultManifestType;
    final hasPipeParams = candidateStream.contains('|');

    final String finalStreamUrl;
    final Map<String, String> finalHeaders;
    final DrmConfig? finalDrm;

    if (!hasCustomDrmOrManifest && !hasPipeParams && currentHeaders == null) {
      // Zero-allocation fast path for standard M3U entries.
      finalStreamUrl = candidateStream;
      finalHeaders = sharedDefaultFinalHeaders;
      finalDrm = defaultDrm;
    } else {
      final effectiveHeaders = currentHeaders ?? sharedBaseHeaders;
      final Map<String, String> mergedLicHeaders;
      if (currentLicenseHeaders != null && currentLicenseHeaders!.isNotEmpty) {
        mergedLicHeaders = <String, String>{
          ...effectiveHeaders,
          ...currentLicenseHeaders!,
        };
      } else {
        mergedLicHeaders = effectiveHeaders;
      }

      final baseDrm = hasCustomDrmOrManifest
          ? (StreamUrlParser.buildDrmFromKodiProps(
                licenseType: currentLicenseType,
                licenseKey: currentLicenseKey,
                manifestType: currentManifestType,
                keyEncoding: defaultDrm?.keyEncoding,
                headers: mergedLicHeaders,
              ) ??
              defaultDrm)
          : defaultDrm;

      if (hasPipeParams) {
        final parsedUrl = StreamUrlParser.parseUrlWithParams(
          candidateStream,
          baseHeaders: effectiveHeaders,
          baseDrm: baseDrm,
          baseManifestType: currentManifestType,
        );
        finalStreamUrl = parsedUrl.url;
        finalDrm = parsedUrl.drm;
        if (finalDrm == null &&
            currentManifestType != null &&
            currentManifestType!.trim().isNotEmpty &&
            currentManifestType!.trim().toLowerCase() != 'auto') {
          finalHeaders = Map<String, String>.from(parsedUrl.headers)
            ..['X-Manifest-Type'] = currentManifestType!.trim();
        } else {
          finalHeaders = parsedUrl.headers;
        }
      } else {
        finalStreamUrl = candidateStream;
        finalDrm = baseDrm;
        if (finalDrm == null &&
            currentManifestType != null &&
            currentManifestType!.trim().isNotEmpty &&
            currentManifestType!.trim().toLowerCase() != 'auto') {
          finalHeaders = Map<String, String>.from(effectiveHeaders)
            ..['X-Manifest-Type'] = currentManifestType!.trim();
        } else {
          finalHeaders = effectiveHeaders;
        }
      }
    }

    index++;
    final displayTitle = (currentName != null && currentName!.isNotEmpty)
        ? currentName!
        : 'Channel $index';
    final safeIdPart =
        (currentTvgId != null && currentTvgId!.isNotEmpty)
            ? currentTvgId!
            : '$index';

    channels.add(
      Channel(
        id: '${playlistId}_c_${safeIdPart}_$index',
        name: displayTitle,
        logo: (currentLogo != null && currentLogo!.isNotEmpty)
            ? currentLogo
            : null,
        category: (currentGroup != null && currentGroup!.isNotEmpty)
            ? currentGroup!
            : 'Undefined',
        tvgId: (currentTvgId != null && currentTvgId!.isNotEmpty)
            ? currentTvgId
            : null,
        tvgUrl: (currentTvgUrl != null && currentTvgUrl!.isNotEmpty)
            ? currentTvgUrl
            : null,
        streamUrl: finalStreamUrl,
        headers: finalHeaders,
        drm: finalDrm,
        isLive: true,
        quality: _inferQualityBadge(displayTitle),
        sortOrder: index,
      ),
    );

    resetItemState();
  }

  return ParsedPlaylistResult(
    channels: channels,
    detectedEpgUrl: detectedEpgUrl,
  );
}

String _inferQualityBadge(String name) {
  final upper = name.toUpperCase();
  if (upper.contains('4K') || upper.contains('UHD')) return '4K';
  if (upper.contains('FHD') || upper.contains('1080')) return 'FHD';
  if (upper.contains('SD')) return 'SD';
  return 'HD';
}

final RegExp _kChannelTagRegex = RegExp(
  r'<channel\b[^>]*id="([^"]*)"[^>]*>([\s\S]*?)<\/channel>',
  caseSensitive: false,
);
final RegExp _kDisplayNameRegex = RegExp(
  r'<display-name[^>]*>([\s\S]*?)<\/display-name>',
  caseSensitive: false,
);
final RegExp _kProgrammeTagRegex = RegExp(
  r'<programme\b([^>]*)>([\s\S]*?)<\/programme>',
  caseSensitive: false,
);
final RegExp _kTitleTagRegex = RegExp(
  r'<title[^>]*>([\s\S]*?)<\/title>',
  caseSensitive: false,
);
final RegExp _kDescTagRegex = RegExp(
  r'<desc[^>]*>([\s\S]*?)<\/desc>',
  caseSensitive: false,
);

/// Parses an XMLTV EPG document into normalized channel keys (`lowercase + no spaces`)
/// mapping both `<channel id>` and every `<display-name>` alias to a SINGLE shared
/// sorted programme list per channel (avoiding list duplication across aliases).
///
/// When [now] is provided, prunes programmes outside `[now - pastWindow, now + futureWindow]`
/// to bound memory usage on multi-week EPG feeds.
Map<String, List<IptvEpgProgramme>> parseXmltvEpg(
  String xmlContent, {
  DateTime? now,
  Duration pastWindow = const Duration(hours: 6),
  Duration futureWindow = const Duration(hours: 48),
}) {
  if (xmlContent.trim().isEmpty) return const {};

  final DateTime? windowStart = now?.subtract(pastWindow);
  final DateTime? windowEnd = now?.add(futureWindow);

  final channelAliases = <String, Set<String>>{};
  for (final m in _kChannelTagRegex.allMatches(xmlContent)) {
    final id = m.group(1)?.trim();
    final body = m.group(2) ?? '';
    if (id == null || id.isEmpty) continue;
    final normId = normalizeEpgKey(id);
    final aliases = channelAliases.putIfAbsent(normId, () => {normId});
    for (final dn in _kDisplayNameRegex.allMatches(body)) {
      final nameText = _decodeXmlEntities(dn.group(1) ?? '');
      if (nameText.isNotEmpty) {
        aliases.add(normalizeEpgKey(nameText));
      }
    }
  }

  final byCanonicalChannel = <String, List<IptvEpgProgramme>>{};
  for (final m in _kProgrammeTagRegex.allMatches(xmlContent)) {
    final attrs = m.group(1) ?? '';
    final body = m.group(2) ?? '';

    final chRaw = _extractAttr(attrs, const ['channel']);
    final startRaw = _extractAttr(attrs, const ['start']);
    final stopRaw = _extractAttr(attrs, const ['stop']);
    if (chRaw == null || startRaw == null || stopRaw == null) continue;

    final startTime = _parseXmltvTimestamp(startRaw);
    final stopTime = _parseXmltvTimestamp(stopRaw);
    if (startTime == null || stopTime == null) continue;

    if (windowStart != null && stopTime.isBefore(windowStart)) continue;
    if (windowEnd != null && startTime.isAfter(windowEnd)) continue;

    final titleMatch = _kTitleTagRegex.firstMatch(body);
    final title = _decodeXmlEntities(titleMatch?.group(1) ?? '').trim();
    if (title.isEmpty) continue;

    final descMatch = _kDescTagRegex.firstMatch(body);
    final desc = descMatch != null
        ? _decodeXmlEntities(descMatch.group(1) ?? '').trim()
        : null;

    final normCh = normalizeEpgKey(chRaw);
    final prog = IptvEpgProgramme(
      channelKey: normCh,
      title: title,
      description: (desc != null && desc.isNotEmpty) ? desc : null,
      startTime: startTime,
      stopTime: stopTime,
    );

    byCanonicalChannel
        .putIfAbsent(normCh, () => <IptvEpgProgramme>[])
        .add(prog);
  }

  final out = <String, List<IptvEpgProgramme>>{};
  for (final entry in byCanonicalChannel.entries) {
    final list = entry.value
      ..sort((a, b) => a.startTime.compareTo(b.startTime));
    final unmodifiable = List<IptvEpgProgramme>.unmodifiable(list);
    final targetKeys = channelAliases[entry.key] ?? {entry.key};
    for (final key in targetKeys) {
      out.putIfAbsent(key, () => unmodifiable);
    }
  }
  return out;
}

DateTime? _parseXmltvTimestamp(String raw) {
  final cleaned = raw.trim();
  final match = _kXmltvTimestampRegex.firstMatch(cleaned);
  if (match == null) return DateTime.tryParse(cleaned)?.toLocal();

  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);
  final hour = int.parse(match.group(4)!);
  final minute = int.parse(match.group(5)!);
  final second = int.tryParse(match.group(6) ?? '0') ?? 0;
  final tzRaw = match.group(7);

  if (tzRaw == null) {
    return DateTime(year, month, day, hour, minute, second);
  }
  if (tzRaw == 'Z') {
    return DateTime.utc(year, month, day, hour, minute, second).toLocal();
  }

  final compactTz = tzRaw.replaceAll(':', '');
  if (compactTz.length == 5) {
    final sign = compactTz[0] == '-' ? -1 : 1;
    final tzH = int.tryParse(compactTz.substring(1, 3)) ?? 0;
    final tzM = int.tryParse(compactTz.substring(3, 5)) ?? 0;
    final offset = Duration(hours: tzH, minutes: tzM) * sign;
    return DateTime.utc(year, month, day, hour, minute, second)
        .subtract(offset)
        .toLocal();
  }
  return DateTime(year, month, day, hour, minute, second);
}

String _decodeXmlEntities(String input) {
  return input
      .replaceAll('<![CDATA[', '')
      .replaceAll(']]>', '')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&#39;', "'")
      .trim();
}
