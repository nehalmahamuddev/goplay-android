import 'dart:convert';

import '../../models/drm_config.dart';

/// Shared URL, pipe-parameter, and DRM header parser used across Catalog
/// channels, Category M3U playlists, StreamDecryptor payloads, and IPTV sources.
abstract final class StreamUrlParser {
  /// Extracts base stream URL and `|`-delimited HTTP headers
  /// (e.g. `https://example.com/live.m3u8|User-Agent=Mozilla...&Referer=https://...`).
  ///
  /// Preserves percent-encoding on the base URL so signed CDN tokens (`%2F`,
  /// `%2B`, `%3D`, `%26`) and lazy Stalker query parameters survive Hive
  /// round-trips intact.
  static ({String url, Map<String, String> headers}) parsePipeHeaders(
    String rawUrl,
  ) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return (url: '', headers: const <String, String>{});
    }

    var pipeIdx = trimmed.indexOf('|');
    var delimiterLen = 1;
    if (pipeIdx == -1) {
      final encodedPipe = _kEncodedPipeRegex.firstMatch(trimmed);
      if (encodedPipe != null) {
        final suffix = trimmed.substring(encodedPipe.end);
        if (suffix.contains('=')) {
          pipeIdx = encodedPipe.start;
          delimiterLen = 3;
        }
      }
    }

    if (pipeIdx == -1) {
      return (url: trimmed, headers: const <String, String>{});
    }

    final streamUrl = trimmed.substring(0, pipeIdx).trim();
    final rawParams = trimmed.substring(pipeIdx + delimiterLen).trim();
    if (rawParams.isEmpty) {
      return (url: streamUrl, headers: const <String, String>{});
    }

    final headers = <String, String>{};
    for (final param in rawParams.split('&')) {
      final eqIdx = param.indexOf('=');
      if (eqIdx <= 0) continue;
      final key = _safeDecodeComponent(param.substring(0, eqIdx).trim());
      final value = _safeDecodeComponent(param.substring(eqIdx + 1).trim());
      if (key.isNotEmpty) {
        headers[key] = value;
      }
    }

    return (url: streamUrl, headers: headers);
  }

  static final RegExp _kEncodedPipeRegex =
      RegExp(r'%7c', caseSensitive: false);
  static final RegExp _kBase64Regex = RegExp(r'^[A-Za-z0-9+/_\-=]+$');

  static String _safeDecodeComponent(String value) {
    if (!value.contains('%')) return value;
    try {
      return Uri.decodeComponent(value);
    } catch (_) {
      return value;
    }
  }

  /// Parses `|`-delimited stream parameters including `exthttp`, `User-Agent`,
  /// `Referer`, `Origin`, `Cookie`, `drmscheme`, `drmlicense`, `clearkeys`,
  /// `widevine`, `playready`, and `manifesttype`.
  static ({String url, Map<String, String> headers, DrmConfig? drm})
      parseUrlWithParams(
    String rawUrl, {
    Map<String, String> baseHeaders = const {},
    DrmConfig? baseDrm,
    String? baseManifestType,
  }) {
    final headers = Map<String, String>.from(baseHeaders);
    String? licenseType;
    String? licenseKey;
    String? manifestType = baseManifestType;
    DrmConfig? drm = baseDrm;

    final pipeIdx = rawUrl.indexOf('|');
    if (pipeIdx == -1) {
      return (url: rawUrl.trim(), headers: headers, drm: drm);
    }

    final cleanUrl = rawUrl.substring(0, pipeIdx).trim();
    final paramString = rawUrl.substring(pipeIdx + 1).trim();

    const metadataKeys = {
      'event',
      'title',
      'duration',
      'formatted',
      'tvglogo',
      'datemodified',
      'grouptitle',
    };

    final unusedParams = <String, String>{};
    var sawExtHttp = false;

    for (final token in paramString.split('&')) {
      if (token.trim().isEmpty) continue;
      final eqIdx = token.indexOf('=');
      if (eqIdx <= 0) continue;

      final rawKey = token.substring(0, eqIdx).trim();
      final keyLower = rawKey.toLowerCase();
      var value = token.substring(eqIdx + 1).trim();
      try {
        value = Uri.decodeComponent(value);
      } catch (_) {}

      if (metadataKeys.contains(keyLower)) {
        continue;
      }

      switch (keyLower) {
        case 'exthttp':
        case 'extraheader':
          sawExtHttp = true;
          mergeExtHttpHeaders(value, headers);
          break;
        case 'authorization':
          headers['Authorization'] = value;
          break;
        case 'user-agent':
        case 'useragent':
        case 'httpuseragent':
        case 'http-useragent':
          headers['User-Agent'] = value;
          break;
        case 'referer':
        case 'referrer':
        case 'httpreferer':
        case 'httpreferrer':
          headers['Referer'] = value;
          break;
        case 'origin':
        case 'httporigin':
          headers['Origin'] = value;
          break;
        case 'cookie':
        case 'httpcookie':
          headers['Cookie'] = value;
          break;
        case 'drmscheme':
        case 'licensetype':
          licenseType = value.toLowerCase();
          break;
        case 'drmlicense':
        case 'licensekey':
        case 'clearkeys':
        case 'clearkey':
        case 'widevine':
        case 'playready':
          if (keyLower == 'clearkeys' || keyLower == 'clearkey') {
            licenseType ??= 'clearkey';
          } else if (keyLower == 'widevine') {
            licenseType ??= 'widevine';
          } else if (keyLower == 'playready') {
            licenseType ??= 'playready';
          }
          licenseKey = value;
          break;
        case 'manifesttype':
        case 'manifest_type':
        case 'manifest-type':
        case 'mime':
        case 'mimetype':
          manifestType = value.toLowerCase();
          break;
        default:
          unusedParams[rawKey] = value;
      }
    }

    if (!sawExtHttp && unusedParams.isNotEmpty) {
      headers.addAll(unusedParams);
    }

    final DrmConfig? overrideDrm = (licenseType != null || licenseKey != null)
        ? buildDrmFromKodiProps(
            licenseType: licenseType ?? drm?.type.name,
            licenseKey: licenseKey ?? drm?.licenseUrl,
            manifestType: manifestType,
            keyEncoding: drm?.keyEncoding,
            headers: headers,
          )
        : null;

    if (overrideDrm != null) {
      drm = overrideDrm;
    } else if (drm != null &&
        manifestType != null &&
        drm.manifestType != manifestType) {
      drm = drm.copyWith(manifestType: manifestType);
    }

    return (url: cleanUrl, headers: headers, drm: drm);
  }

  /// Decodes plain JSON or Base64 JSON `#EXTHTTP` header objects (including
  /// auto-decoding Base64 `dt-custom-data` values) into [target].
  static void mergeExtHttpHeaders(String raw, Map<String, String> target) {
    var candidate = raw.trim();
    if (!candidate.startsWith('{') && _looksLikeBase64(candidate)) {
      try {
        candidate = utf8.decode(base64Decode(base64.normalize(candidate)));
      } catch (_) {}
    }
    if (!candidate.startsWith('{')) return;
    try {
      final decoded = jsonDecode(candidate);
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          final k = entry.key.toString();
          var v = entry.value?.toString() ?? '';
          if (k.toLowerCase() == 'dt-custom-data' && _looksLikeBase64(v)) {
            try {
              final decodedCustom =
                  utf8.decode(base64Decode(base64.normalize(v.trim())));
              if (decodedCustom.isNotEmpty) v = decodedCustom;
            } catch (_) {}
          }
          target[k] = v;
        }
      }
    } catch (_) {}
  }

  /// Resolves a [DrmConfig] from KODIPROP or pipe DRM scheme/key attributes.
  static DrmConfig? buildDrmFromKodiProps({
    String? licenseType,
    String? licenseKey,
    String? manifestType,
    String? keyEncoding,
    Map<String, String>? headers,
  }) {
    final typeRaw = licenseType?.trim().toLowerCase() ?? '';
    final keyRaw = licenseKey?.trim() ?? '';

    if (typeRaw.isEmpty &&
        keyRaw.isEmpty &&
        (manifestType == null || manifestType.isEmpty)) {
      return null;
    }

    DrmType resolvedType;
    if (typeRaw.contains('clearkey') || typeRaw == 'org.w3.clearkey') {
      resolvedType = DrmType.clearkey;
    } else if (typeRaw.contains('playready') ||
        typeRaw.contains('com.microsoft.playready')) {
      resolvedType = DrmType.playready;
    } else if (typeRaw.contains('widevine') ||
        typeRaw.contains('com.widevine.alpha')) {
      resolvedType = DrmType.widevine;
    } else if (keyRaw.startsWith('{') ||
        (!keyRaw.startsWith('http') && keyRaw.contains(':'))) {
      resolvedType = DrmType.clearkey;
    } else if (keyRaw.startsWith('http')) {
      resolvedType = DrmType.widevine;
    } else {
      return null;
    }

    if (resolvedType == DrmType.clearkey) {
      if (keyRaw.startsWith('http://') || keyRaw.startsWith('https://')) {
        return DrmConfig(
          type: DrmType.clearkey,
          licenseUrl: keyRaw,
          licenseHeaders:
              headers?.isNotEmpty == true ? Map.from(headers!) : null,
          manifestType: manifestType,
          keyEncoding: keyEncoding,
        );
      }
      final parsedKeys =
          DrmConfig.parseClearKeys(keyRaw, keyEncoding: keyEncoding);
      if (parsedKeys.isNotEmpty) {
        final first = parsedKeys.entries.first;
        return DrmConfig(
          type: DrmType.clearkey,
          kid: first.key,
          key: first.value,
          clearKeys: parsedKeys,
          manifestType: manifestType,
          keyEncoding: keyEncoding,
        );
      }
      return DrmConfig(
        type: DrmType.clearkey,
        manifestType: manifestType,
        keyEncoding: keyEncoding,
      );
    }

    return DrmConfig(
      type: resolvedType,
      licenseUrl: keyRaw.isNotEmpty ? keyRaw : null,
      licenseHeaders: headers?.isNotEmpty == true ? Map.from(headers!) : null,
      manifestType: manifestType,
      keyEncoding: keyEncoding,
    );
  }

  static bool _looksLikeBase64(String s) {
    final trimmed = s.trim();
    if (trimmed.length < 4 || trimmed.contains('{') || trimmed.contains(' ')) {
      return false;
    }
    return _kBase64Regex.hasMatch(trimmed);
  }
}

/// Top-level helper preserved for callers importing `parseUrlWithParams`.
({String url, Map<String, String> headers, DrmConfig? drm}) parseUrlWithParams(
  String rawUrl, {
  Map<String, String> baseHeaders = const {},
  DrmConfig? baseDrm,
  String? baseManifestType,
}) =>
    StreamUrlParser.parseUrlWithParams(
      rawUrl,
      baseHeaders: baseHeaders,
      baseDrm: baseDrm,
      baseManifestType: baseManifestType,
    );
