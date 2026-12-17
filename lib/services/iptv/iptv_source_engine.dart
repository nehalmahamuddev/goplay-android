import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show compute, debugPrint;

import '../../models/channel.dart';
import '../../models/drm_config.dart';
import '../../models/iptv_playlist.dart';
import 'playlist_parser.dart';
import 'stream_url_parser.dart';

const String _kDefaultBrowserUa =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
const String _kDefaultStalkerUa =
    'Mozilla/5.0 (QtEmbedded; U; Linux; C) AppleWebKit/533.3 '
    '(KHTML, like Gecko) MAG200 stbapp ver: 2 rev: 250 Safari/533.3';

/// HTTP response envelope returned across the [IptvTransport] seam.
class IptvHttpResponse {
  final int statusCode;
  final String? text;
  final List<int>? bytes;
  final Map<String, String> headers;

  const IptvHttpResponse({
    required this.statusCode,
    this.text,
    this.bytes,
    this.headers = const {},
  });

  String? header(String name) {
    final target = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == target) return entry.value;
    }
    return null;
  }
}

/// Transport seam isolating external HTTP and local file I/O from IPTV
/// protocol ingestion so every protocol can be tested deterministically with
/// a mock adapter.
abstract interface class IptvTransport {
  Future<IptvHttpResponse> request(
    String method,
    String url, {
    Map<String, String>? headers,
    bool asBytes = false,
    Duration? timeout,
  });

  Future<String?> probeContentType(
    String url, {
    Map<String, String>? headers,
  });

  Future<bool> localFileExists(String path);
  Future<String> readLocalFile(String path);
}

/// Production [IptvTransport] backed by a shared singleton Dio connection pool
/// (reusing TCP/TLS sockets across playlist & EPG fetches) and `dart:io` files.
class DioIptvTransport implements IptvTransport {
  static final Dio _sharedDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 35),
      headers: const {'User-Agent': _kDefaultBrowserUa},
    ),
  );

  DioIptvTransport({Dio? dio}) : _dio = dio ?? _sharedDio;

  final Dio _dio;

  @override
  Future<IptvHttpResponse> request(
    String method,
    String url, {
    Map<String, String>? headers,
    bool asBytes = false,
    Duration? timeout,
  }) async {
    final options = Options(
      method: method.toUpperCase(),
      headers: headers,
      responseType: asBytes ? ResponseType.bytes : ResponseType.plain,
      sendTimeout: timeout,
      receiveTimeout: timeout,
      validateStatus: (status) => status != null && status < 500,
    );
    final res = await _dio.request<dynamic>(url, options: options);
    final flatHeaders = <String, String>{};
    res.headers.forEach((key, values) {
      if (values.isNotEmpty) {
        flatHeaders[key.toLowerCase()] = values.join(', ');
      }
    });

    final status = res.statusCode ?? 0;
    if (asBytes) {
      final raw = res.data;
      final byteList = raw is List<int>
          ? raw
          : (raw is String ? utf8.encode(raw) : const <int>[]);
      return IptvHttpResponse(
        statusCode: status,
        bytes: byteList,
        headers: flatHeaders,
      );
    }

    final raw = res.data;
    final text = raw is String
        ? raw
        : (raw == null ? '' : jsonEncode(raw));
    return IptvHttpResponse(
      statusCode: status,
      text: text,
      headers: flatHeaders,
    );
  }

  @override
  Future<String?> probeContentType(
    String url, {
    Map<String, String>? headers,
  }) async {
    final probeOptions = Options(
      headers: headers,
      sendTimeout: const Duration(seconds: 5),
      receiveTimeout: const Duration(seconds: 5),
      followRedirects: true,
      validateStatus: (status) => status != null && status < 500,
    );

    try {
      final headRes = await _dio.head<dynamic>(url, options: probeOptions);
      final rawCt = headRes.headers.value('content-type');
      if (rawCt != null &&
          rawCt.trim().isNotEmpty &&
          headRes.statusCode != 405) {
        return rawCt.split(';').first.trim();
      }
    } catch (_) {}

    try {
      final rangeHeaders = <String, String>{
        if (headers != null) ...headers,
        'Range': 'bytes=0-0',
      };
      final getRes = await _dio.get<dynamic>(
        url,
        options: probeOptions.copyWith(
          headers: rangeHeaders,
          responseType: ResponseType.stream,
        ),
      );
      final rawCt = getRes.headers.value('content-type');
      if (getRes.data is ResponseBody) {
        await (getRes.data as ResponseBody)
            .stream
            .drain<void>()
            .catchError((_) {});
      }
      if (rawCt != null && rawCt.trim().isNotEmpty) {
        return rawCt.split(';').first.trim();
      }
    } catch (_) {}

    return null;
  }

  @override
  Future<bool> localFileExists(String path) => File(path).exists();

  @override
  Future<String> readLocalFile(String path) => File(path).readAsString();
}

/// Connection handshake & account probe result for Stalker / MAG portals.
class StalkerTestResult {
  final String? token;
  final String? expiry;
  final String mac;
  final String? error;

  const StalkerTestResult({
    this.token,
    this.expiry,
    required this.mac,
    this.error,
  });

  bool get isSuccess => error == null && token != null && token!.isNotEmpty;
}

/// Result returned by [IptvSourceEngine.fetchPlaylist].
class PlaylistFetchResult {
  final List<Channel> channels;
  final String? detectedEpgUrl;
  final String? etag;
  final String? lastModified;
  final String? contentHash;
  final String? stalkerToken;
  final String? stalkerExpiry;
  final String? xtreamExpiry;
  final bool notModified;

  const PlaylistFetchResult({
    this.channels = const <Channel>[],
    this.detectedEpgUrl,
    this.etag,
    this.lastModified,
    this.contentHash,
    this.stalkerToken,
    this.stalkerExpiry,
    this.xtreamExpiry,
    this.notModified = false,
  });
}

const int _kIsolateHashCharThreshold = 256 * 1024;

String _isolateComputeContentHash(String input) => computeContentHash(input);

class _LocalFileIsolateInput {
  final String filePath;
  final String playlistId;
  final Map<String, String> baseHeaders;
  final DrmConfig? defaultDrm;
  final String? defaultManifestType;

  const _LocalFileIsolateInput({
    required this.filePath,
    required this.playlistId,
    required this.baseHeaders,
    this.defaultDrm,
    this.defaultManifestType,
  });
}

class _LocalFileIsolateResult {
  final ParsedPlaylistResult parsed;
  final String contentHash;

  const _LocalFileIsolateResult({
    required this.parsed,
    required this.contentHash,
  });
}

_LocalFileIsolateResult _isolateReadAndParseLocalFile(
  _LocalFileIsolateInput input,
) {
  final content = File(input.filePath).readAsStringSync();
  final contentHash = computeContentHash(content);
  final parsed = parseM3uOrJsonContent(
    content,
    input.playlistId,
    baseHeaders: input.baseHeaders,
    defaultDrm: input.defaultDrm,
    defaultManifestType: input.defaultManifestType,
  );
  return _LocalFileIsolateResult(parsed: parsed, contentHash: contentHash);
}

/// Fast FNV-1a 64-bit hex fingerprint for skipping redundant Hive writes when
/// remote playlists return identical bodies without an `ETag`.
String computeContentHash(String input) {
  var hash = 0x811c9dc5;
  for (var i = 0; i < input.length; i++) {
    hash ^= input.codeUnitAt(i);
    hash = (hash * 0x01000193) & 0xFFFFFFFF;
  }
  return '${input.length}_${hash.toRadixString(16).padLeft(8, '0')}';
}

/// Normalizes Stalker / MAG portal URLs by trimming trailing slashes and
/// stripping `/c` or `/c/index.html` while preserving subpaths like
/// `/stalker_portal`.
String normalizeStalkerPortalBase(String rawUrl) {
  var clean = rawUrl.trim();
  while (clean.endsWith('/')) {
    clean = clean.substring(0, clean.length - 1);
  }
  final lower = clean.toLowerCase();
  if (lower.endsWith('/c/index.html')) {
    clean = clean.substring(0, clean.length - '/c/index.html'.length);
  } else if (lower.endsWith('/c')) {
    clean = clean.substring(0, clean.length - '/c'.length);
  } else if (lower.endsWith('/server/load.php')) {
    clean = clean.substring(0, clean.length - '/server/load.php'.length);
  } else if (lower.endsWith('/portal.php')) {
    clean = clean.substring(0, clean.length - '/portal.php'.length);
  }
  while (clean.endsWith('/')) {
    clean = clean.substring(0, clean.length - 1);
  }
  return clean;
}

/// True when [channel] represents a lazy Xtream Codes Series container that
/// expands into selectable seasons and episodes on tap.
bool isXtreamSeriesChannel(Channel channel) {
  final headerId = channel.headers['X-Xtream-Series-Id']?.toString().trim();
  if (headerId != null && headerId.isNotEmpty) return true;
  return channel.streamUrl.contains('action=get_series_info');
}

/// Extracts the Xtream `series_id` from a lazy Xtream Series [channel].
String? extractXtreamSeriesId(Channel channel) {
  final headerId = channel.headers['X-Xtream-Series-Id']?.toString().trim();
  if (headerId != null && headerId.isNotEmpty) return headerId;
  final uri = Uri.tryParse(channel.streamUrl);
  return uri?.queryParameters['series_id']?.trim();
}

// ─── Background Isolate Payloads & Parsers ──────────────────────────

class _XtreamIsolateInput {
  final String cleanHost;
  final String encodedUser;
  final String encodedPass;
  final String playlistId;
  final String liveExt;
  final Map<String, String> headers;
  final String? liveCategoriesRaw;
  final String? vodCategoriesRaw;
  final String? seriesCategoriesRaw;
  final String? liveStreamsRaw;
  final String? vodStreamsRaw;
  final String? seriesRaw;

  const _XtreamIsolateInput({
    required this.cleanHost,
    required this.encodedUser,
    required this.encodedPass,
    required this.playlistId,
    required this.liveExt,
    required this.headers,
    this.liveCategoriesRaw,
    this.vodCategoriesRaw,
    this.seriesCategoriesRaw,
    this.liveStreamsRaw,
    this.vodStreamsRaw,
    this.seriesRaw,
  });
}

Map<String, String> _parseXtreamCategoryMap(String? raw) {
  if (raw == null || raw.trim().isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const {};
    final map = <String, String>{};
    for (final item in decoded) {
      if (item is Map) {
        final id = item['category_id']?.toString();
        final name = item['category_name']?.toString().trim();
        if (id != null && name != null && name.isNotEmpty) {
          map[id] = name;
        }
      }
    }
    return map;
  } catch (_) {
    return const {};
  }
}

List<Channel> _isolateParseXtreamPayload(_XtreamIsolateInput input) {
  final liveCatMap = _parseXtreamCategoryMap(input.liveCategoriesRaw);
  final vodCatMap = _parseXtreamCategoryMap(input.vodCategoriesRaw);
  final seriesCatMap = _parseXtreamCategoryMap(input.seriesCategoriesRaw);

  final allChannels = <Channel>[];
  var sortOrder = 0;

  if (input.liveStreamsRaw != null && input.liveStreamsRaw!.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(input.liveStreamsRaw!);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is! Map) continue;
          sortOrder++;
          final streamId = item['stream_id']?.toString() ?? '$sortOrder';
          final name = item['name']?.toString().trim() ?? 'Stream $sortOrder';
          final logo = item['stream_icon']?.toString().trim();
          final catId = item['category_id']?.toString();
          final epgId = item['epg_channel_id']?.toString().trim();
          final category = liveCatMap[catId] ?? 'Live TV';
          final streamUrl =
              '${input.cleanHost}/live/${input.encodedUser}/${input.encodedPass}/$streamId.${input.liveExt}';

          allChannels.add(
            Channel(
              id: '${input.playlistId}_xc_live_$streamId',
              name: name.isEmpty ? 'Stream $sortOrder' : name,
              logo: (logo != null && logo.isNotEmpty) ? logo : null,
              category: category,
              tvgId: (epgId != null && epgId.isNotEmpty) ? epgId : null,
              streamUrl: streamUrl,
              headers: input.headers,
              isLive: true,
              quality: 'HD',
              sortOrder: sortOrder,
            ),
          );
        }
      }
    } catch (_) {}
  }

  if (input.vodStreamsRaw != null && input.vodStreamsRaw!.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(input.vodStreamsRaw!);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is! Map) continue;
          sortOrder++;
          final streamId = item['stream_id']?.toString() ?? '$sortOrder';
          final name = item['name']?.toString().trim() ?? 'Movie $sortOrder';
          final logo = item['stream_icon']?.toString().trim();
          final catId = item['category_id']?.toString();
          final ext =
              (item['container_extension']?.toString().trim().isNotEmpty == true)
                  ? item['container_extension'].toString().trim()
                  : 'mp4';
          final streamUrl =
              '${input.cleanHost}/movie/${input.encodedUser}/${input.encodedPass}/$streamId.$ext';

          allChannels.add(
            Channel(
              id: '${input.playlistId}_xc_vod_$streamId',
              name: name.isEmpty ? 'Movie $sortOrder' : name,
              logo: (logo != null && logo.isNotEmpty) ? logo : null,
              category: vodCatMap[catId] ?? 'Movies / VOD',
              streamUrl: streamUrl,
              headers: input.headers,
              isLive: false,
              quality: 'FHD',
              sortOrder: sortOrder,
            ),
          );
        }
      }
    } catch (_) {}
  }

  if (input.seriesRaw != null && input.seriesRaw!.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(input.seriesRaw!);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is! Map) continue;
          sortOrder++;
          final seriesId = item['series_id']?.toString() ?? '$sortOrder';
          final name = item['name']?.toString().trim() ?? 'Series $sortOrder';
          final logo = item['cover']?.toString().trim();
          final catId = item['category_id']?.toString();

          // Lazy series marker URL — resolved on tap via `get_series_info`.
          final lazySeriesUrl =
              '${input.cleanHost}/player_api.php?action=get_series_info&series_id=${Uri.encodeComponent(seriesId)}';

          allChannels.add(
            Channel(
              id: '${input.playlistId}_xc_series_$seriesId',
              name: name.isEmpty ? 'Series $sortOrder' : name,
              logo: (logo != null && logo.isNotEmpty) ? logo : null,
              category: seriesCatMap[catId] ?? 'Series',
              streamUrl: lazySeriesUrl,
              headers: {
                ...input.headers,
                'X-Xtream-Series-Id': seriesId,
              },
              isLive: false,
              quality: 'SERIES',
              sortOrder: sortOrder,
            ),
          );
        }
      }
    } catch (_) {}
  }

  return allChannels;
}

class _StalkerIsolateInput {
  final String portalBase;
  final String portalEndpoint;
  final String cleanMac;
  final String token;
  final String playlistId;
  final Map<String, String> channelHeaders;
  final Map<String, String> genreMap;
  final String rawChannelsJson;

  const _StalkerIsolateInput({
    required this.portalBase,
    required this.portalEndpoint,
    required this.cleanMac,
    required this.token,
    required this.playlistId,
    required this.channelHeaders,
    required this.genreMap,
    required this.rawChannelsJson,
  });
}

final RegExp _kStalkerCmdPrefixRegex =
    RegExp(r'^(ffmpeg|ffrt\d*|auto)\s+', caseSensitive: false);
final RegExp _kLocalhostUrlRegex =
    RegExp(r'^https?://(localhost|127\.0\.0\.1)(:\d+)?(/|$)', caseSensitive: false);

List<Channel> _isolateParseStalkerChannels(_StalkerIsolateInput input) {
  final decoded = _tryDecodeJson(input.rawChannelsJson);
  if (decoded is! Map) return const <Channel>[];
  final js = decoded['js'];
  final List? items =
      js is Map ? (js['data'] as List?) : (js is List ? js : null);
  if (items == null) return const <Channel>[];

  final channels = <Channel>[];
  var sortOrder = 0;

  for (final item in items) {
    if (item is! Map) continue;
    sortOrder++;
    final id = item['id']?.toString() ?? '$sortOrder';
    final name = item['name']?.toString().trim() ?? 'Channel $sortOrder';
    final cmd = item['cmd']?.toString().trim() ?? '';
    final logo = item['logo']?.toString().trim();
    final genreId = item['tv_genre_id']?.toString();

    final stripped = cmd.replaceFirst(_kStalkerCmdPrefixRegex, '').trim();
    final isDirectlyPlayable = (stripped.startsWith('http://') ||
            stripped.startsWith('https://')) &&
        !_kLocalhostUrlRegex.hasMatch(stripped);

    final effectiveUrl = isDirectlyPlayable
        ? stripped
        : '${input.portalBase}?action=create_link'
            '&portal_endpoint=${Uri.encodeComponent(input.portalEndpoint)}'
            '&stalker_mac=${Uri.encodeComponent(input.cleanMac)}'
            '&stalker_token=${Uri.encodeComponent(input.token)}'
            '&cmd=${Uri.encodeComponent(cmd)}';

    final resolvedLogo = (logo != null && logo.isNotEmpty)
        ? (logo.startsWith('http://') || logo.startsWith('https://')
            ? logo
            : '${input.portalBase}/${logo.startsWith('/') ? logo.substring(1) : logo}')
        : null;

    channels.add(
      Channel(
        id: '${input.playlistId}_stalker_$id',
        name: name.isEmpty ? 'Channel $sortOrder' : name,
        logo: resolvedLogo,
        category: input.genreMap[genreId] ?? 'Stalker TV',
        streamUrl: effectiveUrl,
        headers: input.channelHeaders,
        isLive: true,
        quality: 'HD',
        sortOrder: sortOrder,
      ),
    );
  }
  return channels;
}

dynamic _tryDecodeJson(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  try {
    return jsonDecode(raw);
  } catch (_) {
    return null;
  }
}

/// Deep IPTV ingestion module hiding all five protocols (M3U URL, Local File,
/// Xtream Codes, Stalker/MAG portal, Direct Stream) and XMLTV EPG parsing
/// behind a narrow 6-operation interface and a single [IptvTransport] seam.
class IptvSourceEngine {
  IptvSourceEngine({
    IptvTransport? transport,
    Dio? dio,
    bool useIsolates = true,
  })  : _transport = transport ?? DioIptvTransport(dio: dio),
        _useIsolates = useIsolates;

  final IptvTransport _transport;
  final bool _useIsolates;

  Map<String, String> _buildPlaylistHeaders(IptvPlaylist playlist) {
    final out = Map<String, String>.from(playlist.headers);
    if (playlist.userAgent != null && playlist.userAgent!.trim().isNotEmpty) {
      out['User-Agent'] = playlist.userAgent!.trim();
    }
    if (playlist.referer != null && playlist.referer!.trim().isNotEmpty) {
      out['Referer'] = playlist.referer!.trim();
    }
    if (playlist.cookie != null && playlist.cookie!.trim().isNotEmpty) {
      out['Cookie'] = playlist.cookie!.trim();
    }
    if (playlist.origin != null && playlist.origin!.trim().isNotEmpty) {
      out['Origin'] = playlist.origin!.trim();
    }
    if (playlist.authorization != null &&
        playlist.authorization!.trim().isNotEmpty) {
      out['Authorization'] = playlist.authorization!.trim();
    }
    return out;
  }

  Map<String, String> _withConditionalOrNoCache(
    Map<String, String>? base, {
    String? etag,
    String? lastModified,
    bool forceRefresh = false,
  }) {
    final out = <String, String>{if (base != null) ...base};
    if (!forceRefresh) {
      if (etag != null && etag.trim().isNotEmpty) {
        out['If-None-Match'] = etag.trim();
      }
      if (lastModified != null && lastModified.trim().isNotEmpty) {
        out['If-Modified-Since'] = lastModified.trim();
      }
    } else {
      final lowerKeys = out.keys.map((k) => k.toLowerCase()).toSet();
      if (!lowerKeys.contains('cache-control')) {
        out['Cache-Control'] = 'no-cache, no-store, must-revalidate';
      }
      if (!lowerKeys.contains('pragma')) {
        out['Pragma'] = 'no-cache';
      }
    }
    return out;
  }

  /// Fetches and parses channels for any [IptvSourceType].
  Future<PlaylistFetchResult> fetchPlaylist(
    IptvPlaylist playlist, {
    String? rawLocalContent,
    bool forceRefresh = false,
  }) async {
    final combinedHeaders = _buildPlaylistHeaders(playlist);

    switch (playlist.sourceType) {
      case IptvSourceType.m3uUrl:
        return _fetchM3uUrl(
          playlist,
          combinedHeaders,
          forceRefresh: forceRefresh,
        );

      case IptvSourceType.m3uFile:
        return _fetchLocalFile(
          playlist,
          combinedHeaders,
          rawLocalContent: rawLocalContent,
        );

      case IptvSourceType.xtream:
        return _fetchXtream(playlist, combinedHeaders);

      case IptvSourceType.stalker:
        return _fetchStalker(playlist, combinedHeaders);

      case IptvSourceType.directStream:
        return _buildDirectStream(playlist, combinedHeaders);
    }
  }

  /// Resolves lazy Stalker `create_link` URLs (with automatic token-refresh
  /// re-handshake) and remote ClearKey JSON/TXT endpoints right before play.
  Future<Channel> resolveChannelForPlayback(Channel ch) async {
    var resolved = ch;

    final uri = Uri.tryParse(resolved.streamUrl);
    if (uri != null &&
        uri.queryParameters['action'] == 'create_link' &&
        (uri.queryParameters['stalker_token'] != null ||
            uri.queryParameters['stalker_mac'] != null)) {
      resolved = await _resolveStalkerLink(resolved, uri);
    }

    final drm = resolved.drm;
    if (drm != null &&
        drm.isClearKey &&
        (drm.clearKeys == null || drm.clearKeys!.isEmpty) &&
        drm.licenseUrl != null &&
        (drm.licenseUrl!.startsWith('http://') ||
            drm.licenseUrl!.startsWith('https://'))) {
      try {
        final reqHeaders = <String, String>{
          for (final e in resolved.headers.entries) e.key: e.value.toString(),
          if (drm.licenseHeaders != null) ...drm.licenseHeaders!,
        };
        final res = await _transport.request(
          'GET',
          drm.licenseUrl!,
          headers: _withConditionalOrNoCache(reqHeaders, forceRefresh: true),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          final parsedKeys = DrmConfig.parseClearKeys(
            res.text?.trim() ?? '',
            keyEncoding: drm.keyEncoding,
          );
          if (parsedKeys.isNotEmpty) {
            final first = parsedKeys.entries.first;
            resolved = _copyChannelWith(
              resolved,
              drm: drm.copyWith(
                kid: first.key,
                key: first.value,
                clearKeys: parsedKeys,
              ),
            );
          }
        }
      } catch (e) {
        debugPrint('[IptvSource] Remote ClearKey fetch failed: $e');
      }
    }

    return resolved;
  }

  /// Lazily resolves seasons & playable episode [Channel]s for an Xtream Codes
  /// series container via `action=get_series_info`.
  Future<List<XtreamSeriesSeason>> fetchXtreamSeriesSeasons(
    IptvPlaylist playlist,
    Channel seriesChannel,
  ) async {
    final seriesId = extractXtreamSeriesId(seriesChannel);
    if (seriesId == null || seriesId.isEmpty) {
      throw StateError('Missing Xtream series ID for "${seriesChannel.name}"');
    }

    final cleanHost = _trimTrailingSlash(playlist.url.trim());
    final encodedUser = Uri.encodeComponent(playlist.username ?? '');
    final encodedPass = Uri.encodeComponent(playlist.password ?? '');
    final headers = _buildPlaylistHeaders(playlist);

    final url =
        '$cleanHost/player_api.php?username=$encodedUser&password=$encodedPass'
        '&action=get_series_info&series_id=${Uri.encodeComponent(seriesId)}';

    final res = await _transport.request(
      'GET',
      url,
      headers: _withConditionalOrNoCache(headers, forceRefresh: true),
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('Failed to load series episodes (HTTP ${res.statusCode})');
    }

    final decoded = _tryDecodeJson(res.text);
    if (decoded is! Map) {
      throw StateError('Invalid series response from Xtream server');
    }

    final rawEpisodes = decoded['episodes'];
    if (rawEpisodes is! Map || rawEpisodes.isEmpty) {
      return const <XtreamSeriesSeason>[];
    }

    final seasons = <XtreamSeriesSeason>[];
    for (final entry in rawEpisodes.entries) {
      final seasonNum = int.tryParse(entry.key.toString()) ?? 1;
      if (entry.value is! List) continue;
      final epList = <XtreamSeriesEpisode>[];

      for (final rawEp in entry.value as List) {
        if (rawEp is! Map) continue;
        final epId = rawEp['id']?.toString().trim();
        if (epId == null || epId.isEmpty) continue;

        final epNum = int.tryParse(rawEp['episode_num']?.toString() ?? '') ??
            (epList.length + 1);
        final ext =
            (rawEp['container_extension']?.toString().trim().isNotEmpty == true)
                ? rawEp['container_extension'].toString().trim()
                : 'mp4';
        final rawTitle = rawEp['title']?.toString().trim() ?? '';
        final epTitle = rawTitle.isNotEmpty
            ? rawTitle
            : '${seriesChannel.name} • S${seasonNum.toString().padLeft(2, '0')}E${epNum.toString().padLeft(2, '0')}';

        final info = rawEp['info'] is Map
            ? Map<String, dynamic>.from(rawEp['info'] as Map)
            : const <String, dynamic>{};
        final poster = (info['movie_image'] ?? seriesChannel.logo)?.toString().trim();
        final duration = info['duration']?.toString().trim();
        final plot = info['plot']?.toString().trim();

        final streamUrl = '$cleanHost/series/$encodedUser/$encodedPass/$epId.$ext';
        final playable = Channel(
          id: '${playlist.id}_xc_ep_${seriesId}_$epId',
          name: epTitle,
          logo: (poster != null && poster.isNotEmpty) ? poster : seriesChannel.logo,
          category: seriesChannel.name,
          streamUrl: streamUrl,
          headers: headers,
          isLive: false,
          quality: 'HD',
          sortOrder: epNum,
        );

        epList.add(
          XtreamSeriesEpisode(
            episodeId: epId,
            seasonNumber: seasonNum,
            episodeNumber: epNum,
            title: epTitle,
            containerExtension: ext,
            duration: (duration != null && duration.isNotEmpty) ? duration : null,
            plot: (plot != null && plot.isNotEmpty) ? plot : null,
            poster: (poster != null && poster.isNotEmpty) ? poster : null,
            playableChannel: playable,
          ),
        );
      }

      if (epList.isNotEmpty) {
        epList.sort((a, b) => a.episodeNumber.compareTo(b.episodeNumber));
        seasons.add(
          XtreamSeriesSeason(
            seasonNumber: seasonNum,
            name: 'Season $seasonNum',
            episodes: epList,
          ),
        );
      }
    }

    seasons.sort((a, b) => a.seasonNumber.compareTo(b.seasonNumber));
    return seasons;
  }

  /// Fetches an XMLTV EPG feed and decompresses + parses + time-window-prunes
  /// it entirely off the UI isolate.
  Future<Map<String, List<IptvEpgProgramme>>> fetchEpg(
    String epgUrl, {
    Map<String, String>? headers,
    DateTime? now,
  }) async {
    final trimmed = epgUrl.trim();
    if (trimmed.isEmpty) return const {};

    try {
      final res = await _transport.request(
        'GET',
        trimmed,
        headers: _withConditionalOrNoCache(headers, forceRefresh: true),
        asBytes: true,
        timeout: const Duration(seconds: 45),
      );
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return const {};
      }
      final bytes = res.bytes;
      if (bytes == null || bytes.isEmpty) return const {};

      final params = XmltvParseParams(
        bytes: bytes,
        now: now ?? DateTime.now(),
      );
      return _useIsolates
          ? await compute(isolateParseXmltvBytes, params)
          : isolateParseXmltvBytes(params);
    } catch (e) {
      debugPrint('[IptvSource] EPG fetch failed for $trimmed: $e');
      return const {};
    }
  }

  /// Lightweight HEAD / Range MIME probe for Add/Edit URL previews.
  Future<String?> probeUrlMimeType(
    String url, {
    Map<String, String>? headers,
  }) async {
    final trimmed = url.trim();
    final lower = trimmed.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return null;
    }
    return _transport.probeContentType(trimmed, headers: headers);
  }

  /// Tests Stalker / MAG portal handshake + profile metadata using normalized
  /// `/c/` portal path resolution and `Authorization: Bearer` headers.
  Future<StalkerTestResult> testStalkerConnection({
    required String portalUrl,
    required String macAddress,
    Map<String, String>? headers,
  }) async {
    final cleanBase = normalizeStalkerPortalBase(portalUrl);
    final cleanMac = macAddress.trim().replaceAll('-', ':').toUpperCase();
    if (cleanBase.isEmpty || cleanMac.isEmpty) {
      return StalkerTestResult(
        mac: cleanMac,
        error: 'Portal URL and MAC address are required',
      );
    }

    try {
      final handshake = await _stalkerHandshake(
        cleanBase,
        cleanMac,
        customHeaders: headers,
        timeout: const Duration(seconds: 10),
      );
      if (handshake == null) {
        return StalkerTestResult(
          mac: cleanMac,
          error: 'No handshake token returned by portal',
        );
      }

      String? expiry;
      try {
        final profileUrl =
            '${handshake.endpoint}?type=stb&action=get_profile'
            '&token=${Uri.encodeComponent(handshake.token)}&JsHttpRequest=1-xml';
        final profileRes = await _transport.request(
          'GET',
          profileUrl,
          headers: _buildStalkerHeaders(
            cleanMac,
            token: handshake.token,
            customHeaders: headers,
          ),
          timeout: const Duration(seconds: 8),
        );
        final payload = _tryDecodeJson(profileRes.text);
        final pJs = payload is Map ? payload['js'] : null;
        if (pJs is Map) {
          final expireBilling =
              pJs['expire_billing_date'] ?? pJs['tariff_plan_name'];
          if (expireBilling != null && expireBilling.toString().trim().isNotEmpty) {
            expiry = expireBilling.toString().trim();
          } else if (pJs['phone'] != null &&
              pJs['phone'].toString().trim().isNotEmpty) {
            expiry = pJs['phone'].toString().trim();
          }
        }
      } catch (_) {}

      return StalkerTestResult(
        token: handshake.token,
        expiry: expiry,
        mac: cleanMac,
      );
    } catch (e) {
      return StalkerTestResult(mac: cleanMac, error: e.toString());
    }
  }

  // ─── Private Protocol Implementations ────────────────────────────

  Future<PlaylistFetchResult> _fetchM3uUrl(
    IptvPlaylist playlist,
    Map<String, String> combinedHeaders, {
    required bool forceRefresh,
  }) async {
    final method =
        (playlist.requestType ?? 'download').toLowerCase() == 'post'
            ? 'POST'
            : 'GET';
    final requestHeaders = _withConditionalOrNoCache(
      combinedHeaders,
      etag: playlist.etag,
      lastModified: playlist.lastModified,
      forceRefresh: forceRefresh,
    );

    final res = await _transport.request(
      method,
      playlist.url.trim(),
      headers: requestHeaders,
    );

    if (res.statusCode == 304) {
      return PlaylistFetchResult(
        notModified: true,
        etag: res.header('etag') ?? playlist.etag,
        lastModified: res.header('last-modified') ?? playlist.lastModified,
        contentHash: playlist.contentHash,
      );
    }

    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError('Playlist request failed (HTTP ${res.statusCode})');
    }

    final content = res.text ?? '';
    final contentHash =
        (_useIsolates && content.length >= _kIsolateHashCharThreshold)
            ? await compute(_isolateComputeContentHash, content)
            : computeContentHash(content);
    final newEtag = res.header('etag');
    final newLastModified = res.header('last-modified');

    if (!forceRefresh &&
        playlist.contentHash != null &&
        playlist.contentHash == contentHash &&
        playlist.effectiveChannelCount > 0) {
      return PlaylistFetchResult(
        notModified: true,
        etag: newEtag ?? playlist.etag,
        lastModified: newLastModified ?? playlist.lastModified,
        contentHash: contentHash,
      );
    }

    final parseParams = PlaylistParseParams(
      content: content,
      playlistId: playlist.id,
      baseHeaders: combinedHeaders,
      defaultDrm: playlist.drm,
      defaultManifestType: playlist.manifestType,
    );
    final parsed = _useIsolates
        ? await compute(isolateParsePlaylist, parseParams)
        : isolateParsePlaylist(parseParams);

    if (parsed.channels.isEmpty) {
      throw StateError('Remote playlist returned 0 playable channels');
    }

    return PlaylistFetchResult(
      channels: parsed.channels,
      detectedEpgUrl: parsed.detectedEpgUrl,
      etag: newEtag,
      lastModified: newLastModified,
      contentHash: contentHash,
    );
  }

  Future<PlaylistFetchResult> _fetchLocalFile(
    IptvPlaylist playlist,
    Map<String, String> combinedHeaders, {
    String? rawLocalContent,
  }) async {
    var content = rawLocalContent ?? '';

    if (content.trim().isEmpty) {
      final pathOrText = playlist.url.trim();
      if (_looksLikeLocalFilePath(pathOrText)) {
        final filePath = pathOrText.startsWith('file://')
            ? Uri.parse(pathOrText).toFilePath()
            : pathOrText;
        if (!await _transport.localFileExists(filePath)) {
          throw StateError(
            'Local playlist file is no longer accessible; re-import the file to update.',
          );
        }

        // When using production dart:io transport with isolates enabled, read,
        // hash, and parse the local file inside a single background isolate so
        // multi-MB raw M3U text never touches the UI isolate heap.
        if (_useIsolates && _transport is DioIptvTransport) {
          final result = await compute(
            _isolateReadAndParseLocalFile,
            _LocalFileIsolateInput(
              filePath: filePath,
              playlistId: playlist.id,
              baseHeaders: combinedHeaders,
              defaultDrm: playlist.drm,
              defaultManifestType: playlist.manifestType,
            ),
          );
          if (result.parsed.channels.isEmpty) {
            throw StateError('Local playlist contains 0 valid channels');
          }
          return PlaylistFetchResult(
            channels: result.parsed.channels,
            detectedEpgUrl: result.parsed.detectedEpgUrl,
            contentHash: result.contentHash,
          );
        }

        content = await _transport.readLocalFile(filePath);
      } else {
        content = pathOrText;
      }
    }

    final parseParams = PlaylistParseParams(
      content: content,
      playlistId: playlist.id,
      baseHeaders: combinedHeaders,
      defaultDrm: playlist.drm,
      defaultManifestType: playlist.manifestType,
    );
    final parsed = _useIsolates
        ? await compute(isolateParsePlaylist, parseParams)
        : isolateParsePlaylist(parseParams);

    if (parsed.channels.isEmpty) {
      throw StateError('Local playlist contains 0 valid channels');
    }

    final contentHash =
        (_useIsolates && content.length >= _kIsolateHashCharThreshold)
            ? await compute(_isolateComputeContentHash, content)
            : computeContentHash(content);

    return PlaylistFetchResult(
      channels: parsed.channels,
      detectedEpgUrl: parsed.detectedEpgUrl,
      contentHash: contentHash,
    );
  }

  Future<PlaylistFetchResult> _fetchXtream(
    IptvPlaylist playlist,
    Map<String, String> combinedHeaders,
  ) async {
    final cleanHost = _trimTrailingSlash(playlist.url.trim());
    final username = playlist.username?.trim() ?? '';
    final password = playlist.password?.trim() ?? '';
    if (cleanHost.isEmpty || username.isEmpty || password.isEmpty) {
      throw StateError('Xtream host URL, username, and password are required');
    }

    final encodedUser = Uri.encodeComponent(username);
    final encodedPass = Uri.encodeComponent(password);
    final liveExt =
        (playlist.streamFormat ?? 'TS').trim().toLowerCase() == 'hls'
            ? 'm3u8'
            : 'ts';
    final apiUrl =
        '$cleanHost/player_api.php?username=$encodedUser&password=$encodedPass';
    final reqHeaders = _withConditionalOrNoCache(
      combinedHeaders,
      forceRefresh: true,
    );

    // 1. Validate credentials & inspect user_info via player_api.php.
    String? xtreamExpiry;
    final authRes = await _transport.request('GET', apiUrl, headers: reqHeaders);
    if (authRes.statusCode == 401 || authRes.statusCode == 403) {
      throw StateError('Xtream authentication failed (HTTP ${authRes.statusCode})');
    }
    if (authRes.statusCode >= 200 && authRes.statusCode < 300) {
      final authJson = _tryDecodeJson(authRes.text);
      if (authJson is Map) {
        final userInfo = authJson['user_info'];
        if (userInfo is Map) {
          final authVal = userInfo['auth']?.toString();
          if (authVal == '0' || authVal?.toLowerCase() == 'false') {
            final msg = userInfo['message']?.toString().trim();
            throw StateError(
              (msg != null && msg.isNotEmpty)
                  ? 'Xtream login rejected: $msg'
                  : 'Invalid Xtream Codes username or password',
            );
          }
          xtreamExpiry = _formatXtreamExpiry(userInfo);
        }
      }
    }

    // 2. Support `m3u_plus` mode while respecting Live/VOD/Series toggles.
    if ((playlist.parserType ?? 'API Codes').trim().toLowerCase() == 'm3u_plus') {
      final directM3uUrl =
          '$cleanHost/get.php?username=$encodedUser&password=$encodedPass'
          '&type=m3u_plus&output=$liveExt';
      final m3uRes = await _transport.request(
        'GET',
        directM3uUrl,
        headers: reqHeaders,
      );
      if (m3uRes.statusCode >= 200 && m3uRes.statusCode < 300) {
        final params = PlaylistParseParams(
          content: m3uRes.text ?? '',
          playlistId: playlist.id,
          baseHeaders: combinedHeaders,
          defaultDrm: playlist.drm,
          defaultManifestType: playlist.manifestType,
        );
        final parsed = _useIsolates
            ? await compute(isolateParsePlaylist, params)
            : isolateParsePlaylist(params);
        final filtered = parsed.channels.where((ch) {
          final urlLower = ch.streamUrl.toLowerCase();
          if (urlLower.contains('/movie/')) return playlist.importVod;
          if (urlLower.contains('/series/')) return playlist.importSeries;
          return playlist.importLive;
        }).toList(growable: false);

        if (filtered.isNotEmpty) {
          return PlaylistFetchResult(
            channels: filtered,
            detectedEpgUrl: parsed.detectedEpgUrl,
            xtreamExpiry: xtreamExpiry,
          );
        }
      }
    }

    // 3. Parallel fetch of categories & streams.
    Future<String?> fetchAction(String action, bool enabled) async {
      if (!enabled) return null;
      try {
        final res = await _transport.request(
          'GET',
          '$apiUrl&action=$action',
          headers: reqHeaders,
        );
        if (res.statusCode >= 200 && res.statusCode < 300) {
          return res.text;
        }
      } catch (e) {
        debugPrint('[IptvSource] Xtream $action error: $e');
      }
      return null;
    }

    final results = await Future.wait<String?>([
      fetchAction('get_live_categories', playlist.importLive),
      fetchAction('get_vod_categories', playlist.importVod),
      fetchAction('get_series_categories', playlist.importSeries),
      fetchAction('get_live_streams', playlist.importLive),
      fetchAction('get_vod_streams', playlist.importVod),
      fetchAction('get_series', playlist.importSeries),
    ]);

    final isolateInput = _XtreamIsolateInput(
      cleanHost: cleanHost,
      encodedUser: encodedUser,
      encodedPass: encodedPass,
      playlistId: playlist.id,
      liveExt: liveExt,
      headers: combinedHeaders,
      liveCategoriesRaw: results[0],
      vodCategoriesRaw: results[1],
      seriesCategoriesRaw: results[2],
      liveStreamsRaw: results[3],
      vodStreamsRaw: results[4],
      seriesRaw: results[5],
    );

    final channels = _useIsolates
        ? await compute(_isolateParseXtreamPayload, isolateInput)
        : _isolateParseXtreamPayload(isolateInput);

    if (channels.isEmpty) {
      // Fallback once to get.php m3u_plus if player_api returned no streams.
      try {
        final fallbackUrl =
            '$cleanHost/get.php?username=$encodedUser&password=$encodedPass'
            '&type=m3u_plus&output=$liveExt';
        final fallbackRes = await _transport.request(
          'GET',
          fallbackUrl,
          headers: reqHeaders,
        );
        if (fallbackRes.statusCode >= 200 && fallbackRes.statusCode < 300) {
          final params = PlaylistParseParams(
            content: fallbackRes.text ?? '',
            playlistId: playlist.id,
            baseHeaders: combinedHeaders,
          );
          final parsed = _useIsolates
              ? await compute(isolateParsePlaylist, params)
              : isolateParsePlaylist(params);
          if (parsed.channels.isNotEmpty) {
            return PlaylistFetchResult(
              channels: parsed.channels,
              detectedEpgUrl: parsed.detectedEpgUrl,
              xtreamExpiry: xtreamExpiry,
            );
          }
        }
      } catch (_) {}

      throw StateError('Xtream account returned 0 channels for selected categories');
    }

    return PlaylistFetchResult(
      channels: channels,
      xtreamExpiry: xtreamExpiry,
    );
  }

  Future<PlaylistFetchResult> _fetchStalker(
    IptvPlaylist playlist,
    Map<String, String> combinedHeaders,
  ) async {
    final cleanBase = normalizeStalkerPortalBase(playlist.url);
    final cleanMac =
        (playlist.macAddress ?? '').trim().replaceAll('-', ':').toUpperCase();
    if (cleanBase.isEmpty || cleanMac.isEmpty) {
      throw StateError('Stalker portal URL and MAC address are required');
    }

    final handshake = await _stalkerHandshake(
      cleanBase,
      cleanMac,
      customHeaders: combinedHeaders,
    );
    if (handshake == null) {
      throw StateError('Stalker portal handshake failed (no token returned)');
    }

    final authHeaders = _buildStalkerHeaders(
      cleanMac,
      token: handshake.token,
      customHeaders: combinedHeaders,
    );

    // Fetch genres and channels concurrently once handshake succeeds.
    Future<IptvHttpResponse?> fetchGenresSafe() async {
      try {
        return await _transport.request(
          'GET',
          '${handshake.endpoint}?type=itv&action=get_genres'
              '&token=${Uri.encodeComponent(handshake.token)}&JsHttpRequest=1-xml',
          headers: authHeaders,
        );
      } catch (_) {
        return null;
      }
    }

    final responses = await Future.wait<IptvHttpResponse?>([
      fetchGenresSafe(),
      _transport.request(
        'GET',
        '${handshake.endpoint}?type=itv&action=get_all_channels'
            '&token=${Uri.encodeComponent(handshake.token)}&JsHttpRequest=1-xml',
        headers: authHeaders,
      ),
    ]);

    final genreMap = <String, String>{};
    final genreRes = responses[0];
    if (genreRes != null &&
        genreRes.statusCode >= 200 &&
        genreRes.statusCode < 300) {
      final decodedGenres = _tryDecodeJson(genreRes.text);
      final jsGenres = decodedGenres is Map ? decodedGenres['js'] : null;
      if (jsGenres is List) {
        for (final g in jsGenres) {
          if (g is Map && g['id'] != null && g['title'] != null) {
            genreMap[g['id'].toString()] = g['title'].toString();
          }
        }
      }
    }

    final chRes = responses[1];
    if (chRes == null || chRes.statusCode < 200 || chRes.statusCode >= 300) {
      throw StateError(
        'Stalker portal channel fetch failed (HTTP ${chRes?.statusCode ?? 0})',
      );
    }

    final channelHeaders = _buildStalkerHeaders(
      cleanMac,
      customHeaders: combinedHeaders,
    );
    final isolateInput = _StalkerIsolateInput(
      portalBase: cleanBase,
      portalEndpoint: handshake.endpoint,
      cleanMac: cleanMac,
      token: handshake.token,
      playlistId: playlist.id,
      channelHeaders: channelHeaders,
      genreMap: genreMap,
      rawChannelsJson: chRes.text ?? '',
    );

    final channels = _useIsolates
        ? await compute(_isolateParseStalkerChannels, isolateInput)
        : _isolateParseStalkerChannels(isolateInput);

    if (channels.isEmpty) {
      throw StateError('Stalker portal returned 0 channels');
    }

    return PlaylistFetchResult(
      channels: channels,
      stalkerToken: handshake.token,
      stalkerExpiry: playlist.stalkerExpiry,
    );
  }

  Future<({String endpoint, String token})?> _stalkerHandshake(
    String cleanBase,
    String cleanMac, {
    Map<String, String>? customHeaders,
    Duration? timeout,
  }) async {
    final endpoints = <String>[
      '$cleanBase/server/load.php',
      '$cleanBase/portal.php',
    ];
    final headers = _buildStalkerHeaders(cleanMac, customHeaders: customHeaders);

    for (final endpoint in endpoints) {
      try {
        final res = await _transport.request(
          'GET',
          '$endpoint?type=stb&action=handshake&token=&JsHttpRequest=1-xml',
          headers: headers,
          timeout: timeout,
        );
        if (res.statusCode == 404) continue;
        if (res.statusCode < 200 || res.statusCode >= 300) continue;

        final payload = _tryDecodeJson(res.text);
        final js = payload is Map ? payload['js'] : null;
        final token = js is Map ? js['token']?.toString().trim() : null;
        if (token != null && token.isNotEmpty) {
          return (endpoint: endpoint, token: token);
        }
      } catch (e) {
        debugPrint('[IptvSource] Stalker handshake error at $endpoint: $e');
      }
    }
    return null;
  }

  Future<Channel> _resolveStalkerLink(Channel ch, Uri uri) async {
    final mac = uri.queryParameters['stalker_mac'] ?? '';
    final token = uri.queryParameters['stalker_token'] ?? '';
    final cmd = uri.queryParameters['cmd'] ?? '';
    final explicitEndpoint = uri.queryParameters['portal_endpoint']?.trim();
    final portPart = uri.hasPort ? ':${uri.port}' : '';
    final fallbackBase = normalizeStalkerPortalBase(
      '${uri.scheme}://${uri.host}$portPart${uri.path}',
    );
    final endpoint = (explicitEndpoint != null && explicitEndpoint.isNotEmpty)
        ? explicitEndpoint
        : '$fallbackBase/server/load.php';

    final existingHeaders = <String, String>{
      for (final e in ch.headers.entries) e.key: e.value.toString(),
    };

    Future<String?> requestCreateLink(String activeEndpoint, String activeToken) async {
      final apiUrl =
          '$activeEndpoint?type=itv&action=create_link'
          '&cmd=${Uri.encodeComponent(cmd)}'
          '&token=${Uri.encodeComponent(activeToken)}'
          '&JsHttpRequest=1-xml';
      final res = await _transport.request(
        'GET',
        apiUrl,
        headers: _buildStalkerHeaders(
          mac,
          token: activeToken,
          customHeaders: existingHeaders,
        ),
      );
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      final decoded = _tryDecodeJson(res.text);
      final freshCmd =
          (decoded is Map && decoded['js'] is Map)
              ? decoded['js']['cmd']?.toString()
              : null;
      if (freshCmd == null || freshCmd.trim().isEmpty) return null;
      final cleanUrl =
          freshCmd.replaceFirst(_kStalkerCmdPrefixRegex, '').trim();
      return cleanUrl.isNotEmpty ? cleanUrl : null;
    }

    try {
      String? cleanUrl;
      if (token.isNotEmpty) {
        cleanUrl = await requestCreateLink(endpoint, token);
      }

      // Expired Stalker token? Re-handshake once and retry create_link.
      if (cleanUrl == null && mac.isNotEmpty) {
        final refreshed = await _stalkerHandshake(
          normalizeStalkerPortalBase(endpoint),
          mac,
          customHeaders: existingHeaders,
        );
        if (refreshed != null) {
          cleanUrl = await requestCreateLink(refreshed.endpoint, refreshed.token);
        }
      }

      if (cleanUrl != null && cleanUrl.isNotEmpty) {
        return _copyChannelWith(ch, streamUrl: cleanUrl);
      }
    } catch (e) {
      debugPrint('[IptvSource] Stalker create_link resolution failed: $e');
    }
    return ch;
  }

  Map<String, String> _buildStalkerHeaders(
    String mac, {
    String? token,
    Map<String, String>? customHeaders,
  }) {
    final out = <String, String>{
      if (customHeaders != null) ...customHeaders,
    };

    // Preserve user-specified User-Agent if present, else MAG200 UA.
    final hasUa = out.keys.any((k) => k.toLowerCase() == 'user-agent');
    if (!hasUa) {
      out['User-Agent'] = _kDefaultStalkerUa;
    }

    if (mac.isNotEmpty) {
      final existingCookieKey = out.keys
          .where((k) => k.toLowerCase() == 'cookie')
          .firstOrNull;
      final existingCookie =
          existingCookieKey != null ? out[existingCookieKey] ?? '' : '';
      if (!existingCookie.toLowerCase().contains('mac=')) {
        out['Cookie'] = existingCookie.isEmpty
            ? 'mac=$mac'
            : '$existingCookie; mac=$mac';
      }
    }

    if (token != null && token.isNotEmpty) {
      out['Authorization'] = 'Bearer $token';
    }

    out['Cache-Control'] = 'no-cache, no-store, must-revalidate';
    return out;
  }

  PlaylistFetchResult _buildDirectStream(
    IptvPlaylist playlist,
    Map<String, String> combinedHeaders,
  ) {
    final parsedUrl = StreamUrlParser.parseUrlWithParams(
      playlist.url,
      baseHeaders: combinedHeaders,
      baseDrm: playlist.drm,
      baseManifestType: playlist.manifestType,
    );
    if (parsedUrl.url.trim().isEmpty) {
      throw StateError('Direct stream URL cannot be empty');
    }

    final directHeaders = Map<String, dynamic>.from(parsedUrl.headers);
    if (playlist.subtitleUrl != null && playlist.subtitleUrl!.trim().isNotEmpty) {
      directHeaders['X-Subtitle-Url'] = playlist.subtitleUrl!.trim();
    }
    if (playlist.manifestType != null &&
        playlist.manifestType!.trim().isNotEmpty &&
        playlist.manifestType!.trim().toLowerCase() != 'auto' &&
        parsedUrl.drm == null) {
      directHeaders['X-Manifest-Type'] = playlist.manifestType!.trim();
    }

    return PlaylistFetchResult(
      channels: [
        Channel(
          id: '${playlist.id}_direct',
          name: playlist.name,
          streamUrl: parsedUrl.url,
          quality: 'HD',
          isLive: true,
          drm: parsedUrl.drm,
          headers: directHeaders,
          category: 'Direct Stream',
        ),
      ],
    );
  }

  static String _trimTrailingSlash(String url) {
    var out = url;
    while (out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  static final RegExp _kWindowsDriveRegex = RegExp(r'^[a-zA-Z]:[\\/]');

  static bool _looksLikeLocalFilePath(String trimmed) {
    if (trimmed.contains('\n')) return false;
    return trimmed.startsWith('/') ||
        trimmed.startsWith('file://') ||
        _kWindowsDriveRegex.hasMatch(trimmed);
  }

  static String? _formatXtreamExpiry(Map userInfo) {
    final rawExp = userInfo['exp_date']?.toString().trim();
    if (rawExp != null && rawExp.isNotEmpty && rawExp != 'null') {
      final secs = int.tryParse(rawExp);
      if (secs != null && secs > 0) {
        final dt = DateTime.fromMillisecondsSinceEpoch(secs * 1000);
        return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
      }
      return rawExp;
    }
    final status = userInfo['status']?.toString().trim();
    return (status != null && status.isNotEmpty) ? status : null;
  }

  static Channel _copyChannelWith(Channel c, {String? streamUrl, DrmConfig? drm}) {
    return Channel(
      id: c.id,
      name: c.name,
      logo: c.logo,
      category: c.category,
      country: c.country,
      language: c.language,
      isLive: c.isLive,
      isTrending: c.isTrending,
      quality: c.quality,
      streamUrl: streamUrl ?? c.streamUrl,
      headers: c.headers,
      sortOrder: c.sortOrder,
      addedAt: c.addedAt,
      proxy: c.proxy,
      drm: drm ?? c.drm,
      playzLinks: c.playzLinks,
      isPlaylist: c.isPlaylist,
      linkNames: c.linkNames,
      hasVpnDetection: c.hasVpnDetection,
      streamServers: c.streamServers,
      tvgId: c.tvgId,
      tvgUrl: c.tvgUrl,
    );
  }
}
