import '../../models/drm_config.dart';
import '../../models/iptv_playlist.dart';
import 'iptv_source_engine.dart';
import 'stream_url_parser.dart';

/// Immutable raw form input collected from the Add/Edit IPTV Playlist sheet.
class IptvSourceDraftInput {
  final IptvSourceType sourceType;
  final String name;
  final String url;
  final String username;
  final String password;
  final String macAddress;
  final String epgUrl;
  final String userAgent;
  final String referer;
  final String cookie;
  final String origin;
  final String authorization;
  final String subtitleUrl;
  final String manifestType;
  final String drmScheme; // none | clearkey | widevine | playready
  final String drmLicenseKey;
  final String drmKeyEncoding; // auto | hex | base64
  final String requestType; // download | get | post
  final String streamFormat; // TS | HLS
  final String parserType; // API Codes | M3U_PLUS
  final bool importLive;
  final bool importVod;
  final bool importSeries;
  final bool hideAllCategory;
  final Map<String, String> extraHeaders;
  final String? localFileName;
  final String? localFilePath;
  final String? rawLocalContent;
  final String? stalkerToken;
  final String? stalkerExpiry;

  const IptvSourceDraftInput({
    required this.sourceType,
    this.name = '',
    this.url = '',
    this.username = '',
    this.password = '',
    this.macAddress = '',
    this.epgUrl = '',
    this.userAgent = '',
    this.referer = '',
    this.cookie = '',
    this.origin = '',
    this.authorization = '',
    this.subtitleUrl = '',
    this.manifestType = 'auto',
    this.drmScheme = 'none',
    this.drmLicenseKey = '',
    this.drmKeyEncoding = 'auto',
    this.requestType = 'download',
    this.streamFormat = 'TS',
    this.parserType = 'API Codes',
    this.importLive = true,
    this.importVod = true,
    this.importSeries = true,
    this.hideAllCategory = false,
    this.extraHeaders = const {},
    this.localFileName,
    this.localFilePath,
    this.rawLocalContent,
    this.stalkerToken,
    this.stalkerExpiry,
  });
}

/// Output of [IptvSourceDraft.compile]: either a validation error message or a
/// normalized [IptvPlaylist] plus whether a remote/local resync is required
/// and optional ephemeral [rawLocalContent] (never persisted into metadata).
class CompiledSourceDraft {
  final IptvPlaylist? playlist;
  final bool requiresResync;
  final String? rawLocalContent;
  final String? validationError;

  const CompiledSourceDraft.ok({
    required IptvPlaylist this.playlist,
    required this.requiresResync,
    this.rawLocalContent,
  }) : validationError = null;

  const CompiledSourceDraft.error(String this.validationError)
      : playlist = null,
        requiresResync = false,
        rawLocalContent = null;

  bool get isValid => validationError == null && playlist != null;
}

/// Pure in-process domain module owning IPTV source form validation, scheme
/// checks, title inference, DRM & header assembly, and smart edit diffing.
abstract final class IptvSourceDraft {
  static final RegExp _kHttpSchemeRegex =
      RegExp(r'^https?://', caseSensitive: false);
  static final RegExp _kStreamSchemeRegex = RegExp(
    r'^(https?|rtmp|rtsp|mms|udp|srt|wss?|ftp)://',
    caseSensitive: false,
  );
  static final RegExp _kMacRegex =
      RegExp(r'^([0-9A-Fa-f]{2}[:-]){5}([0-9A-Fa-f]{2})$');

  /// Infers a friendly title from a URL's `?title=` query param, filename,
  /// or host when the user leaves the playlist name blank.
  static String? inferTitleFromUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return null;
    final cleanUrl = trimmed.split('|').first.trim();
    final uri = Uri.tryParse(cleanUrl);
    if (uri == null) return null;

    final queryTitle =
        uri.queryParameters['title'] ?? uri.queryParameters['name'];
    if (queryTitle != null && queryTitle.trim().isNotEmpty) {
      return queryTitle.trim();
    }
    if (uri.pathSegments.isNotEmpty) {
      final last = uri.pathSegments.last.trim();
      if (last.isNotEmpty && last != 'get.php' && last != 'player_api.php') {
        final dot = last.lastIndexOf('.');
        final stem = dot > 0 ? last.substring(0, dot) : last;
        if (stem.isNotEmpty) return stem;
      }
    }
    return uri.host.isNotEmpty ? uri.host : null;
  }

  /// Strips file extensions from a local filename to suggest a playlist title.
  static String inferTitleFromFileName(String fileName) {
    final cleaned = fileName.trim();
    if (cleaned.isEmpty) return 'Local Playlist';
    final dot = cleaned.lastIndexOf('.');
    return dot > 0 ? cleaned.substring(0, dot) : cleaned;
  }

  /// Validates [input], builds a normalized [IptvPlaylist] preserving existing
  /// sync state when editing [existing], and determines whether a resync is
  /// actually required.
  static CompiledSourceDraft compile(
    IptvSourceDraftInput input, {
    IptvPlaylist? existing,
    DateTime? now,
  }) {
    final ts = now ?? DateTime.now();
    final rawUrl = input.url.trim();
    final rawUser = input.username.trim();
    final rawPass = input.password.trim();
    final rawMac = input.macAddress.trim().replaceAll('-', ':').toUpperCase();

    // 1. Source-specific validation
    switch (input.sourceType) {
      case IptvSourceType.m3uUrl:
        if (rawUrl.isEmpty) {
          return const CompiledSourceDraft.error('Enter a playlist URL');
        }
        final baseUrl = rawUrl.split('|').first.trim();
        if (!_kHttpSchemeRegex.hasMatch(baseUrl)) {
          return const CompiledSourceDraft.error(
            'Playlist URL must start with http:// or https://',
          );
        }
        break;

      case IptvSourceType.m3uFile:
        final hasNewContent =
            input.rawLocalContent != null && input.rawLocalContent!.trim().isNotEmpty;
        final hasPath =
            input.localFilePath != null && input.localFilePath!.trim().isNotEmpty;
        final hasExistingChannels =
            existing != null && existing.effectiveChannelCount > 0;
        if (!hasNewContent && !hasPath && !hasExistingChannels) {
          return const CompiledSourceDraft.error(
            'Pick a local M3U/JSON file or paste playlist content',
          );
        }
        break;

      case IptvSourceType.xtream:
        if (rawUrl.isEmpty || !_kHttpSchemeRegex.hasMatch(rawUrl)) {
          return const CompiledSourceDraft.error(
            'Enter a valid Xtream server URL (http:// or https://)',
          );
        }
        if (rawUser.isEmpty || rawPass.isEmpty) {
          return const CompiledSourceDraft.error(
            'Username and password are required for Xtream Codes',
          );
        }
        if (!input.importLive && !input.importVod && !input.importSeries) {
          return const CompiledSourceDraft.error(
            'Select at least one category (Live, VOD, or Series)',
          );
        }
        break;

      case IptvSourceType.stalker:
        if (rawUrl.isEmpty || !_kHttpSchemeRegex.hasMatch(rawUrl)) {
          return const CompiledSourceDraft.error(
            'Enter a valid Stalker portal URL (http:// or https://)',
          );
        }
        if (rawMac.isEmpty || !_kMacRegex.hasMatch(rawMac)) {
          return const CompiledSourceDraft.error(
            'Enter a valid MAC address (e.g. 00:1A:79:AA:BB:CC)',
          );
        }
        break;

      case IptvSourceType.directStream:
        if (rawUrl.isEmpty) {
          return const CompiledSourceDraft.error('Enter a stream URL');
        }
        final baseUrl = rawUrl.split('|').first.trim();
        if (!_kStreamSchemeRegex.hasMatch(baseUrl)) {
          return const CompiledSourceDraft.error(
            'Stream URL must start with http(s), rtmp, rtsp, udp, srt, or mms',
          );
        }
        break;
    }

    // 2. Build headers & DRM payload (including PlayReady + keyEncoding; no DoH)
    final extraHeaders = <String, String>{};
    for (final entry in input.extraHeaders.entries) {
      final k = entry.key.trim();
      final v = entry.value.trim();
      if (k.isNotEmpty && v.isNotEmpty) {
        extraHeaders[k] = v;
      }
    }

    final drmScheme = input.drmScheme.trim().toLowerCase();
    final drmKeyRaw = input.drmLicenseKey.trim();
    final manifestNorm = input.manifestType.trim().toLowerCase();
    final effectiveManifest =
        (manifestNorm.isEmpty || manifestNorm == 'auto') ? null : manifestNorm;
    final keyEncodingNorm = input.drmKeyEncoding.trim().toLowerCase();
    final effectiveKeyEncoding =
        (keyEncodingNorm.isEmpty || keyEncodingNorm == 'auto')
            ? null
            : keyEncodingNorm;

    DrmConfig? drmConfig;
    if (drmScheme != 'none' && drmScheme.isNotEmpty) {
      if (drmKeyRaw.isEmpty) {
        return CompiledSourceDraft.error(
          'Enter a ${drmScheme.toUpperCase()} key or license URL',
        );
      }
      final licHeaders = <String, String>{
        ...extraHeaders,
        if (input.userAgent.trim().isNotEmpty)
          'User-Agent': input.userAgent.trim(),
        if (input.referer.trim().isNotEmpty) 'Referer': input.referer.trim(),
        if (input.origin.trim().isNotEmpty) 'Origin': input.origin.trim(),
        if (input.cookie.trim().isNotEmpty) 'Cookie': input.cookie.trim(),
        if (input.authorization.trim().isNotEmpty)
          'Authorization': input.authorization.trim(),
      };
      drmConfig = StreamUrlParser.buildDrmFromKodiProps(
        licenseType: drmScheme,
        licenseKey: drmKeyRaw,
        manifestType: effectiveManifest,
        keyEncoding: effectiveKeyEncoding,
        headers: licHeaders,
      );
      if (drmConfig == null ||
          (drmConfig.isClearKey &&
              (drmConfig.clearKeys == null || drmConfig.clearKeys!.isEmpty) &&
              (drmConfig.licenseUrl == null || drmConfig.licenseUrl!.isEmpty))) {
        return const CompiledSourceDraft.error(
          'Invalid ClearKey format — use kid:key, JWK JSON, or an http(s) URL',
        );
      }
    }

    // 3. Resolve effective URL & display name without storing raw multi-MB text
    String effectiveUrl;
    String? effectiveLocalFileName = input.localFileName?.trim();
    String? ephemeralLocalContent;

    if (input.sourceType == IptvSourceType.m3uFile) {
      final path = input.localFilePath?.trim();
      final rawLocal = input.rawLocalContent?.trim();
      if (rawLocal != null && rawLocal.isNotEmpty) {
        ephemeralLocalContent = rawLocal;
      }
      // Keep metadata lightweight: store only file path (if available) or compact
      // marker, NEVER stuffing multi-megabyte raw M3U content into `playlist.url`.
      if (path != null && path.isNotEmpty) {
        effectiveUrl = path;
      } else if (existing != null &&
          existing.sourceType == IptvSourceType.m3uFile &&
          !existing.url.contains('\n')) {
        effectiveUrl = existing.url;
      } else {
        effectiveUrl = '';
      }
      effectiveLocalFileName = (effectiveLocalFileName != null &&
              effectiveLocalFileName.isNotEmpty)
          ? effectiveLocalFileName
          : existing?.localFileName ??
              (ephemeralLocalContent != null ? 'Pasted M3U / JSON' : null);
    } else if (input.sourceType == IptvSourceType.stalker) {
      effectiveUrl = normalizeStalkerPortalBase(rawUrl);
    } else {
      effectiveUrl = rawUrl;
    }

    String effectiveName = input.name.trim();
    if (effectiveName.isEmpty) {
      if (input.sourceType == IptvSourceType.m3uFile) {
        effectiveName = inferTitleFromFileName(
          effectiveLocalFileName ?? 'Local Playlist',
        );
      } else {
        effectiveName =
            inferTitleFromUrl(effectiveUrl) ?? input.sourceType.label;
      }
    }

    String? cleanOpt(String v) {
      final t = v.trim();
      return t.isEmpty ? null : t;
    }

    final epgTrimmed = cleanOpt(input.epgUrl);
    final nextPlaylist = IptvPlaylist(
      id: existing?.id ?? 'iptv_${ts.millisecondsSinceEpoch}',
      name: effectiveName,
      sourceType: input.sourceType,
      url: effectiveUrl,
      username: input.sourceType == IptvSourceType.xtream ? rawUser : null,
      password: input.sourceType == IptvSourceType.xtream ? rawPass : null,
      macAddress: input.sourceType == IptvSourceType.stalker ? rawMac : null,
      epgUrl: epgTrimmed,
      userAgent: cleanOpt(input.userAgent),
      referer: cleanOpt(input.referer),
      cookie: cleanOpt(input.cookie),
      origin: cleanOpt(input.origin),
      authorization: cleanOpt(input.authorization),
      subtitleUrl: input.sourceType == IptvSourceType.directStream
          ? cleanOpt(input.subtitleUrl)
          : null,
      manifestType: effectiveManifest,
      drm: drmConfig,
      headers: extraHeaders,
      importLive: input.importLive,
      importVod: input.importVod,
      importSeries: input.importSeries,
      hideAllCategory: input.hideAllCategory,
      requestType: input.sourceType == IptvSourceType.m3uUrl
          ? cleanOpt(input.requestType)
          : null,
      streamFormat: input.sourceType == IptvSourceType.xtream
          ? cleanOpt(input.streamFormat) ?? 'TS'
          : null,
      parserType: input.sourceType == IptvSourceType.xtream
          ? cleanOpt(input.parserType) ?? 'API Codes'
          : null,
      stalkerToken: cleanOpt(input.stalkerToken ?? existing?.stalkerToken ?? ''),
      stalkerExpiry:
          cleanOpt(input.stalkerExpiry ?? existing?.stalkerExpiry ?? ''),
      xtreamExpiry: existing?.xtreamExpiry,
      localFileName: effectiveLocalFileName,
      etag: existing?.etag,
      lastModified: existing?.lastModified,
      contentHash: existing?.contentHash,
      addedAt: existing?.addedAt ?? ts,
      lastSync: existing?.lastSync,
      channelCount: existing?.effectiveChannelCount ?? 0,
      channels: const [],
    );

    final needsResync = existing == null
        ? true
        : requiresResync(
            existing,
            nextPlaylist,
            hasNewLocalContent: ephemeralLocalContent != null,
          );

    // Clear ETag/hash when connection/source parameters changed so the resync
    // won't short-circuit on stale validators.
    final finalPlaylist = (existing != null && needsResync)
        ? nextPlaylist.copyWith(etag: '', lastModified: '', contentHash: '')
        : nextPlaylist;

    return CompiledSourceDraft.ok(
      playlist: finalPlaylist,
      requiresResync: needsResync,
      rawLocalContent: ephemeralLocalContent,
    );
  }

  /// Returns true ONLY when fields that affect fetched channels/streams changed
  /// — metadata-only edits (name, EPG URL, hideAllCategory) return false so
  /// edits stay instantaneous and never trigger unnecessary network syncs.
  static bool requiresResync(
    IptvPlaylist existing,
    IptvPlaylist updated, {
    bool hasNewLocalContent = false,
  }) {
    if (hasNewLocalContent) return true;
    if (existing.sourceType != updated.sourceType) return true;
    if (existing.url.trim() != updated.url.trim()) return true;
    if ((existing.username ?? '') != (updated.username ?? '')) return true;
    if ((existing.password ?? '') != (updated.password ?? '')) return true;
    if ((existing.macAddress ?? '') != (updated.macAddress ?? '')) return true;
    if ((existing.userAgent ?? '') != (updated.userAgent ?? '')) return true;
    if ((existing.referer ?? '') != (updated.referer ?? '')) return true;
    if ((existing.cookie ?? '') != (updated.cookie ?? '')) return true;
    if ((existing.origin ?? '') != (updated.origin ?? '')) return true;
    if ((existing.authorization ?? '') != (updated.authorization ?? '')) {
      return true;
    }
    if ((existing.subtitleUrl ?? '') != (updated.subtitleUrl ?? '')) return true;
    if ((existing.manifestType ?? 'auto') != (updated.manifestType ?? 'auto')) {
      return true;
    }
    if ((existing.requestType ?? 'download') !=
        (updated.requestType ?? 'download')) {
      return true;
    }
    if ((existing.streamFormat ?? 'TS') != (updated.streamFormat ?? 'TS')) {
      return true;
    }
    if ((existing.parserType ?? 'API Codes') !=
        (updated.parserType ?? 'API Codes')) {
      return true;
    }
    if (existing.importLive != updated.importLive ||
        existing.importVod != updated.importVod ||
        existing.importSeries != updated.importSeries) {
      return true;
    }
    if (!_mapEquals(existing.headers, updated.headers)) return true;
    if (!_drmEquals(existing.drm, updated.drm)) return true;
    // Direct stream uses `playlist.name` as its single channel name.
    if (updated.sourceType == IptvSourceType.directStream &&
        existing.name != updated.name) {
      return true;
    }
    return false;
  }

  static bool _mapEquals(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  static bool _drmEquals(DrmConfig? a, DrmConfig? b) {
    if (a == null && b == null) return true;
    if (a == null || b == null) return false;
    return a.type == b.type &&
        a.kid == b.kid &&
        a.key == b.key &&
        a.licenseUrl == b.licenseUrl &&
        a.manifestType == b.manifestType &&
        a.keyEncoding == b.keyEncoding &&
        _mapEquals(a.clearKeys ?? const {}, b.clearKeys ?? const {});
  }
}
