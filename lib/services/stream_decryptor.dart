import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show compute, visibleForTesting;
import 'package:dio/dio.dart';
import 'package:encrypt/encrypt.dart' as enc;
import '../models/channel.dart';
import '../models/category.dart';
import '../models/drm_config.dart';
import '../models/event.dart';
import 'iptv/playlist_parser.dart';
import 'iptv/stream_url_parser.dart';

/// Immutable events API + proxy endpoint configuration synced from Supabase.
class EventsEndpointConfig {
  final String? baseUrl;
  final String? apiUrl;
  final String? proxyUrl;

  const EventsEndpointConfig({
    this.baseUrl,
    this.apiUrl,
    this.proxyUrl,
  });

  bool get isEmpty =>
      (baseUrl?.trim().isEmpty ?? true) &&
      (apiUrl?.trim().isEmpty ?? true) &&
      (proxyUrl?.trim().isEmpty ?? true);

  List<String> toCandidateBaseUrls() => StreamDecryptor.resolveCandidateBaseUrls(
        baseUrl: baseUrl,
        apiUrl: apiUrl,
        proxyUrl: proxyUrl,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EventsEndpointConfig &&
          runtimeType == other.runtimeType &&
          baseUrl == other.baseUrl &&
          apiUrl == other.apiUrl &&
          proxyUrl == other.proxyUrl;

  @override
  int get hashCode => Object.hash(baseUrl, apiUrl, proxyUrl);

  @override
  String toString() =>
      'EventsEndpointConfig(baseUrl: $baseUrl, apiUrl: $apiUrl, proxyUrl: $proxyUrl)';
}

typedef StreamHttpFetcher = Future<({int statusCode, String body})> Function(
  String url,
  Map<String, String> headers,
);

/// Stream Decryptor & Parser for Live Events
///
/// Implements reverse-engineered algorithms from PlayZ TV:
/// - Tier-1 AES-128-CBC Decryption (`decryptPx` with byte swapping & reversal)
/// - Section 4: `sc.a.b` Custom Alphabet Substitution Cipher + Base64
/// - Section 7.1: URL-encoded Pipe Header Parser (`parseStreamUrl`)
/// - Section 7.3: ClearKey DRM Hex-to-JWK format converter (`convertHexToClearKeyJson`)
class StreamDecryptor {
  StreamDecryptor._();

  static const String _plain =
      'aAbBcCdDeEfFgGhHiIjJkKlLmMnNoOpPqQrRsStTuUvVwWxXyYzZ';
  static const String _cipher =
      'fFgGjJkKaApPbBmMoOzZeEnNcCdDrRqQtTvVuUxXhHiIwWyYlLsS';


  static final List<int> _decryptMap = List<int>.generate(128, (i) => i);
  static bool _initialized = false;

  static const String v2EventsEndpointUrl =
      'https://rtsplays.com/data/getData.php';
  static const String v2Prefix = 'v2/';
  static const String v2Marker = 'abcdefghijklmnop';
  static const List<int> _v2TokenBytes = [
    13, 83, 1, 82, 93, 84, 12, 84, 83, 83, 80, 80, 82, 82, 2, 86, 92, 82,
    84, 83, 81, 82, 86, 2, 93, 80, 82, 83, 94, 80, 83, 84, 92, 86, 92, 82,
    81, 82, 82, 4, 93, 84, 83, 83, 93, 80, 94, 82, 80, 80, 92, 82, 86, 83,
    82, 84, 93, 80, 81, 83, 93, 80, 83,
  ];

  // Cricfy V2 AES-128-CBC keys (a.g / app.cricfy.tv.utils.a.g)
  static final enc.Key _keyV2 =
      enc.Key(Uint8List.fromList(utf8.encode('WT1sdkEvUlR4ckd2')));
  static final enc.IV _ivV2 =
      enc.IV(Uint8List.fromList(utf8.encode('Q7sKcm9LR4VaX2pN')));

  // Tier-1 PlayZ TV AES Keys
  static final enc.Key _keyPx =
      enc.Key(Uint8List.fromList(utf8.encode('cz14RStkN01PVE5w')));
  static final enc.IV _ivPx =
      enc.IV(Uint8List.fromList(utf8.encode('WTlEvckd2UR41sdk')));

  // Base APK fallback AES-CBC tiers (from Lzc/m;->b)
  static final enc.Key _keyTier2 =
      enc.Key(Uint8List.fromList(utf8.encode('b/1jml5nk4x5k7pN')));
  static final enc.IV _ivTier2 =
      enc.IV(Uint8List.fromList(utf8.encode('14nMk8mN5Kl5KL7l')));

  static final enc.Key _keyTier3 =
      enc.Key(Uint8List.fromList(utf8.encode('m5Kl5nk4xK1kN7pN')));
  static final enc.IV _ivTier3 =
      enc.IV(Uint8List.fromList(utf8.encode('k5K4nM8mKlNL7l15')));

  static const String fallbackEventsApiUrl =
      'https://raw.githubusercontent.com/sm-monirulislam/Upcoming-and-Live-Sports-Data/refs/heads/main/Sports_data.json';
  static const String defaultEventsApiUrl = v2EventsEndpointUrl;
  static const String defaultEventsProxyUrl = '';
  static const String defaultBaseProUrl = defaultEventsApiUrl;

  static String _activeEventsApiUrl = defaultEventsApiUrl;
  static String _activeEventsProxyUrl = defaultEventsProxyUrl;
  static String _activeBaseProUrl = defaultBaseProUrl;

  /// Active base URL used for `events.txt`, `event_cats.txt`, and `pro/` streams.
  static String get baseProUrl => _activeBaseProUrl;

  /// Active direct API origin URL without proxy prefix.
  static String get eventsApiUrl => _activeEventsApiUrl;

  /// Active worker/proxy prefix URL (empty string when direct-only).
  static String get eventsProxyUrl => _activeEventsProxyUrl;

  /// Ordered active candidate base URLs (`proxy+api` primary, direct `api` fallback).
  static List<String> get activeCandidateBaseUrls => resolveCandidateBaseUrls(
        baseUrl: _activeBaseProUrl,
        apiUrl: _activeEventsApiUrl,
        proxyUrl: _activeEventsProxyUrl,
      );

  /// Normalizes a domain/feed URL (`/` suffix for directories, no trailing `/`
  /// for direct `.json`/`.txt`/`.m3u` files).
  static String normalizeBaseUrl(String rawUrl) {
    final norm = normalizeOptionalUrl(rawUrl);
    return norm.isEmpty ? defaultBaseProUrl : norm;
  }

  /// Returns `true` when [rawUrl] points directly to a feed file (e.g. `.json`,
  /// `.txt`, `.m3u`, `.m3u8`) rather than a directory base URL.
  static bool isDirectFeedFileUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final cleanPath = trimmed.split('#').first.split('?').first.replaceAll(RegExp(r'/+$'), '');
    return RegExp(r'\.(json|txt|m3u8?)$', caseSensitive: false)
        .hasMatch(cleanPath);
  }

  /// Returns `true` when [rawUrl] points to a signed `getData.php` endpoint.
  static bool isSignedEventsEndpointUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final cleanPath =
        trimmed.split('#').first.split('?').first.replaceAll(RegExp(r'/+$'), '').toLowerCase();
    return cleanPath.endsWith('/getdata.php') || cleanPath == 'getdata.php';
  }

  /// Normalizes an optional URL (`''` stays `''`; directory URLs keep a single
  /// trailing `/` while direct `.json`/`.txt`/`.m3u`/`.php` file URLs omit it).
  static String normalizeOptionalUrl(String? rawUrl) {
    final trimmed = rawUrl?.trim() ?? '';
    if (trimmed.isEmpty) return '';
    final noTrailingSlash = trimmed.replaceAll(RegExp(r'/+$'), '');
    if (isDirectFeedFileUrl(noTrailingSlash) ||
        isSignedEventsEndpointUrl(noTrailingSlash)) {
      return noTrailingSlash;
    }
    return '$noTrailingSlash/';
  }

  /// Decodes the embedded Cricfy V2 auth token (`x9.e` XOR 53).
  static String v2AuthToken() =>
      String.fromCharCodes(_v2TokenBytes.map((b) => b ^ 53));

  /// Encodes UTF-8 bytes of [text] as lowercase hex XOR `0x5A` (`x9.q0`).
  static String q0Encode(String text) {
    final bytes = utf8.encode(text);
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(((b ^ 90) & 0xFF).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// Builds `getData.php?key=<q0(v2/path)>&hmac=<q0(ts|token)>`.
  static String buildSignedV2Url(
    String path, {
    String? baseUrl,
    int? timestampSeconds,
  }) {
    final rawBase = (baseUrl ?? v2EventsEndpointUrl).trim();
    final noQuery = rawBase.split('#').first.split('?').first.replaceAll(RegExp(r'/+$'), '');
    final endpointUrl = isSignedEventsEndpointUrl(noQuery)
        ? noQuery
        : '$noQuery/getData.php';
    final ts = timestampSeconds ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);
    final cleanPath = path.replaceAll(RegExp(r'^/+'), '');
    final key = q0Encode('$v2Prefix$cleanPath');
    final mac = q0Encode('$ts|${v2AuthToken()}');
    return '$endpointUrl?key=$key&hmac=$mac';
  }

  static ({String proxyUrl, String apiUrl}) _splitProxiedBaseUrl(String baseUrl) {
    final normalized = normalizeBaseUrl(baseUrl);
    final innerIdx = normalized.indexOf(RegExp(r'https?://'), 8);
    if (innerIdx > 8) {
      return (
        proxyUrl: normalizeOptionalUrl(normalized.substring(0, innerIdx)),
        apiUrl: normalizeBaseUrl(normalized.substring(innerIdx)),
      );
    }
    return (proxyUrl: '', apiUrl: normalized);
  }

  /// Single shared normalizer for structured (`baseUrl`, `apiUrl`, `proxyUrl`) triples.
  static ({String baseUrl, String? apiUrl, String? proxyUrl}) normalizeEndpointConfig({
    String? baseUrl,
    String? apiUrl,
    String? proxyUrl,
  }) {
    final cleanApi = normalizeOptionalUrl(apiUrl);
    final cleanBase = normalizeOptionalUrl(baseUrl);

    if (cleanApi.isNotEmpty) {
      final cleanProxy = normalizeOptionalUrl(proxyUrl);
      final combined = (cleanProxy.isNotEmpty && !cleanApi.startsWith(cleanProxy))
          ? '$cleanProxy$cleanApi'
          : (cleanBase.isNotEmpty && cleanProxy.isNotEmpty
              ? cleanBase
              : cleanApi);
      return (baseUrl: combined, apiUrl: cleanApi, proxyUrl: cleanProxy);
    }

    if (cleanBase.isNotEmpty) {
      final split = _splitProxiedBaseUrl(cleanBase);
      if (split.proxyUrl.isNotEmpty) {
        return (
          baseUrl: cleanBase,
          apiUrl: split.apiUrl,
          proxyUrl: split.proxyUrl,
        );
      }
      return (baseUrl: cleanBase, apiUrl: null, proxyUrl: null);
    }

    return (
      baseUrl: defaultBaseProUrl,
      apiUrl: defaultEventsApiUrl,
      proxyUrl: defaultEventsProxyUrl,
    );
  }

  /// Resolves ordered, deduplicated base URL candidates (`proxy+api` first,
  /// direct `api_url` fallback second) without duplicating logic across callers.
  static List<String> resolveCandidateBaseUrls({
    String? baseUrl,
    String? apiUrl,
    String? proxyUrl,
  }) {
    final candidates = <String>[];
    void addCandidate(String? raw) {
      final norm = normalizeOptionalUrl(raw);
      if (norm.isNotEmpty && !candidates.contains(norm)) {
        candidates.add(norm);
      }
    }

    final cleanApi = normalizeOptionalUrl(apiUrl);
    final cleanProxy = normalizeOptionalUrl(proxyUrl);
    final cleanBase = normalizeOptionalUrl(baseUrl);

    if (cleanApi.isNotEmpty) {
      if (cleanProxy.isNotEmpty && !cleanApi.startsWith(cleanProxy)) {
        addCandidate('$cleanProxy$cleanApi');
      }
      if (cleanBase.isNotEmpty) {
        addCandidate(cleanBase);
      }
      addCandidate(cleanApi);
      return candidates;
    }

    if (cleanBase.isNotEmpty) {
      addCandidate(cleanBase);
      final split = _splitProxiedBaseUrl(cleanBase);
      if (split.proxyUrl.isNotEmpty) {
        addCandidate(split.apiUrl);
      }
      return candidates;
    }

    addCandidate(_activeBaseProUrl);
    if (_activeEventsApiUrl.isNotEmpty) {
      addCandidate(_activeEventsApiUrl);
    }
    return candidates;
  }

  /// Updates the active base URL in-memory and drops stale caches when changed.
  static bool setBaseProUrl(String newUrl) {
    final split = _splitProxiedBaseUrl(newUrl);
    return setEventsEndpoints(
      baseUrl: newUrl,
      apiUrl: split.apiUrl,
      proxyUrl: split.proxyUrl,
    );
  }

  /// Updates active `api_url`, `proxy_url`, and effective primary `baseUrl`.
  static bool setEventsEndpoints({
    String? baseUrl,
    String? apiUrl,
    String? proxyUrl,
  }) {
    final resolved = normalizeEndpointConfig(
      baseUrl: baseUrl,
      apiUrl: apiUrl,
      proxyUrl: proxyUrl,
    );
    final nextBase = resolved.baseUrl;
    final nextApi = resolved.apiUrl ?? resolved.baseUrl;
    final nextProxy = resolved.proxyUrl ?? '';

    final changed = nextBase != _activeBaseProUrl ||
        nextApi != _activeEventsApiUrl ||
        nextProxy != _activeEventsProxyUrl;
    if (!changed) return false;

    _activeBaseProUrl = nextBase;
    _activeEventsApiUrl = nextApi;
    _activeEventsProxyUrl = nextProxy;
    clearEventsCaches();
    return true;
  }

  /// Clears in-memory event and stream caches (e.g., on admin domain swap).
  static void clearEventsCaches() {
    _lastRawEventsData = '';
    _lastEventsSucceeded = false;
    _cachedLiveEvents = [];
    _streamCache.clear();
    _missingEventCatsBaseUrls.clear();
  }

  @visibleForTesting
  static void resetEndpointStateForTest() {
    _activeEventsApiUrl = defaultEventsApiUrl;
    _activeEventsProxyUrl = defaultEventsProxyUrl;
    _activeBaseProUrl = defaultBaseProUrl;
    clearEventsCaches();
  }

  static void _init() {
    if (_initialized) return;
    for (int i = 0; i < _plain.length; i++) {
      final cipherCode = _cipher.codeUnitAt(i);
      if (cipherCode < 128) {
        _decryptMap[cipherCode] = _plain.codeUnitAt(i);
      }
    }
    _initialized = true;
  }

  static String _decryptAesCbcBytes(
    Uint8List cipherBytes,
    enc.Key key,
    enc.IV iv,
  ) {
    final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.cbc));
    return encrypter.decrypt(enc.Encrypted(cipherBytes), iv: iv);
  }

  static String _swapPairsThenReverse(String text) {
    final chars = text.split('');
    for (int i = 0; i < chars.length - 1; i += 2) {
      final tmp = chars[i];
      chars[i] = chars[i + 1];
      chars[i + 1] = tmp;
    }
    return chars.reversed.join();
  }

  /// Decodes a Cricfy GenZ-mode V2 payload (`a.g` equivalent).
  static String decodeV2(String raw) {
    final compactRaw = raw.replaceAll(RegExp(r'\s+'), '');
    final stage1Bytes = base64.decode(base64.normalize(compactRaw));
    final stage1 = _swapPairsThenReverse(utf8.decode(stage1Bytes));
    if (!stage1.endsWith(v2Marker)) {
      throw const FormatException('V2 marker not found');
    }
    final innerB64 = stage1
        .substring(0, stage1.length - v2Marker.length)
        .replaceAll(RegExp(r'\s+'), '');
    final ciphertext = Uint8List.fromList(base64.decode(base64.normalize(innerB64)));
    final plain = _decryptAesCbcBytes(ciphertext, _keyV2, _ivV2);
    final stage2 = _swapPairsThenReverse(plain);
    final cleaned = stage2.replaceAll(RegExp(r'[^A-Za-z0-9+/]'), '');
    return utf8.decode(base64.decode(base64.normalize(cleaned)));
  }

  /// Decrypts Tier-1 AES-128-CBC cipher:
  /// 1. Base64 decode
  /// 2. Swap adjacent bytes [i] <-> [i+1]
  /// 3. Reverse entire bytearray
  /// 4. Base64 decode second layer
  /// 5. AES-128-CBC Decrypt + PKCS7 unpad
  static String decryptPx(String rawB64Str) {
    final clean = rawB64Str.replaceAll('\n', '').replaceAll('\r', '').trim();
    if (clean.startsWith('[') || clean.startsWith('{')) {
      return clean;
    }

    final step1 = Uint8List.fromList(base64.decode(base64.normalize(clean)));
    for (int i = 0; i < step1.length - 1; i += 2) {
      final tmp = step1[i];
      step1[i] = step1[i + 1];
      step1[i + 1] = tmp;
    }
    // In-place byte reversal on Uint8List: 0 heap allocations
    for (int left = 0, right = step1.length - 1; left < right; left++, right--) {
      final tmp = step1[left];
      step1[left] = step1[right];
      step1[right] = tmp;
    }
    final step4 = base64.decode(base64.normalize(utf8.decode(step1)));

    return _decryptAesCbcBytes(Uint8List.fromList(step4), _keyPx, _ivPx);
  }

  /// Applies custom alphabet substitution + Base64 decode (matching `Lad/a;->b`).
  static String _decodeSubstitutionStage(String encryptedContent) {
    _init();
    final trimmed = encryptedContent.trim();
    final codeUnits = List<int>.filled(trimmed.length, 0);
    for (int i = 0; i < trimmed.length; i++) {
      final code = trimmed.codeUnitAt(i);
      codeUnits[i] = code < 128 ? _decryptMap[code] : code;
    }
    final substituted = String.fromCharCodes(codeUnits);
    final decodedBytes = base64.decode(base64.normalize(substituted));
    return utf8.decode(decodedBytes);
  }

  /// Decrypts substitution-cipher ciphertext string into plain JSON string.
  /// Matches PlayZ TV `sc.a.b.java` / `Lad/a;->b`.
  static String decryptSubstitution(String encryptedContent) {
    _init();
    final trimmed = encryptedContent.trim();
    if (trimmed.startsWith('[') || trimmed.startsWith('{')) {
      return trimmed; // Already plain JSON
    }

    try {
      return _decodeSubstitutionStage(trimmed);
    } catch (_) {
      final codeUnits = List<int>.filled(trimmed.length, 0);
      for (int i = 0; i < trimmed.length; i++) {
        final code = trimmed.codeUnitAt(i);
        codeUnits[i] = code < 128 ? _decryptMap[code] : code;
      }
      return String.fromCharCodes(codeUnits);
    }
  }

  static bool _looksLikeJson(String value) {
    final t = value.trimLeft();
    return t.startsWith('{') || t.startsWith('[');
  }

  /// Automatically attempts all PlayZ / base APK decryption tiers cleanly:
  /// 1. Plain JSON passthrough
  /// 2. Tier-1 byte-swapped AES-CBC (`decryptPx`)
  /// 3. Tier-2 substitution + Base64 + AES-CBC (`_keyTier2` / `_ivTier2`)
  /// 4. Tier-3 direct Base64 + AES-CBC (`_keyTier3` / `_ivTier3`)
  /// 5. Plain substitution + Base64 fallback (`decryptSubstitution`)
  static String decryptAuto(String rawPayload) {
    final trimmed = rawPayload.trim();
    if (_looksLikeJson(trimmed)) {
      return trimmed;
    }

    final attempts = <String Function()>[
      () => decodeV2(trimmed),
      () => decryptPx(trimmed),
      () {
        final decoded = _decodeSubstitutionStage(trimmed);
        if (_looksLikeJson(decoded)) return decoded;
        final cipherBytes = base64.decode(base64.normalize(decoded.trim()));
        return _decryptAesCbcBytes(
          Uint8List.fromList(cipherBytes),
          _keyTier2,
          _ivTier2,
        );
      },
      () {
        final cipherBytes = base64.decode(base64.normalize(trimmed));
        return _decryptAesCbcBytes(
          Uint8List.fromList(cipherBytes),
          _keyTier3,
          _ivTier3,
        );
      },
      () => decryptSubstitution(trimmed),
    ];

    for (final attempt in attempts) {
      try {
        final result = attempt().trim();
        if (_looksLikeJson(result)) {
          return result;
        }
      } catch (_) {}
    }

    return trimmed;
  }

  /// Parses stream URL and pipe-separated headers.
  /// Example: `https://domain.com/live.m3u8|User-Agent=Mozilla...&Referer=https://...`
  /// Matches Section 7.1 specification.
  static ({String url, Map<String, String> headers}) parseStreamUrl(
      String rawUrl) {
    return StreamUrlParser.parsePipeHeaders(rawUrl);
  }

  /// Converts hex "kid:key" to W3C ClearKey JSON Web Key (JWK) format.
  /// Matches Section 7.3 (`wc.d.s` and `wc.d.n`).
  static String convertHexToClearKeyJson(String hexPair) {
    final trimmed = hexPair.trim();
    if (trimmed.startsWith('{')) return trimmed; // Already JSON

    final tokens = trimmed.split(':');
    final keys = <String>[];

    for (int i = 0; i < tokens.length - 1; i += 2) {
      final hexKid = tokens[i].trim();
      final hexKey = tokens[i + 1].trim();

      final base64Kid = _hexToBase64(hexKid).replaceAll('=', '');
      final base64Key = _hexToBase64(hexKey).replaceAll('=', '');

      keys.add('{"kty":"oct","k":"$base64Key","kid":"$base64Kid"}');
    }

    return '{"keys":[${keys.join(',')}],"type":"temporary"}';
  }

  static String _hexToBase64(String hex) {
    final len = hex.length;
    final bytes = List<int>.filled(len ~/ 2, 0);
    for (int i = 0; i < len; i += 2) {
      final byteVal = int.parse(hex.substring(i, i + 2), radix: 16);
      bytes[i ~/ 2] = byteVal;
    }
    return base64.encode(bytes);
  }

  // ── In-Memory Caches for Instant (0ms) Response ───────────────────
  static final Map<String, ({DateTime cachedAt, String rawPayload, List<Channel> channels})> _streamCache = {};
  static String _lastRawEventsData = '';
  static bool _lastEventsSucceeded = false;
  static List<SportEvent> _cachedLiveEvents = [];
  static final Set<String> _missingEventCatsBaseUrls = <String>{};

  /// Returns cached streams for this event if available and fresh (< 3 mins).
  static List<Channel>? getCachedStreams(String linksPath, String eventId) {
    final cacheKey = '$linksPath::$eventId';
    final cached = _streamCache[cacheKey];
    if (cached != null && DateTime.now().difference(cached.cachedAt).inSeconds < 180) {
      return cached.channels;
    }
    return null;
  }

  /// Fetches the raw encrypted file from `{baseProUrl}/{linksPath}`,
  static StreamHttpFetcher _resolveFetcher(
    StreamHttpFetcher? httpFetcher, {
    Duration timeout = const Duration(seconds: 10),
  }) {
    return httpFetcher ??
        (url, headers) => _defaultHttpGet(url, headers, timeout: timeout);
  }

  // Pooled Dio client reused across all StreamDecryptor HTTP calls (zero per-call socket leaks)
  static final Dio _sharedDio = Dio(
    BaseOptions(
      validateStatus: (status) => status != null && status < 500,
    ),
  );

  static Future<({int statusCode, String body})> _defaultHttpGet(
    String url,
    Map<String, String> headers, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final response = await _sharedDio.get<String>(
      url,
      options: Options(
        headers: headers,
        sendTimeout: timeout,
        receiveTimeout: timeout,
      ),
    );
    return (
      statusCode: response.statusCode ?? 0,
      body: response.data?.trim() ?? '',
    );
  }

  /// Isolate-safe entrypoint for decrypting and parsing Live Event streams.
  static List<Channel> parseEventStreamsFromRaw(
    ({String raw, String eventId, String? logo}) args,
  ) {
    final decrypted = decryptAuto(args.raw);
    final dynamic decoded = json.decode(decrypted);
    if (decoded is! List) return const <Channel>[];
    return channelsFromRawStreams(
      decoded,
      eventId: args.eventId,
      logo: args.logo,
    );
  }

  /// Isolate-safe entrypoint for decrypting and parsing encrypted Channel server lists.
  static List<Channel> parseChannelStreamsFromRaw(
    ({String raw, String channelId, String? category, String? logo}) args,
  ) {
    final decrypted = decryptAuto(args.raw);
    final dynamic decoded = json.decode(decrypted);
    if (decoded is! List) return const <Channel>[];

    final streams = <Channel>[];
    final safeChannelId = args.channelId.replaceAll('/', '_');
    for (int i = 0; i < decoded.length; i++) {
      final item = decoded[i];
      if (item is! Map) continue;

      final map = Map<String, dynamic>.from(item);
      final rawLink = map['link'] as String? ?? '';
      if (rawLink.isEmpty) continue;

      final parsed = parseStreamUrl(rawLink);
      final streamServerName = map['name'] as String? ?? 'Server ${i + 1}';
      final apiKey = map['api'] as String?;

      Map<String, dynamic>? drmMap;
      if (apiKey != null && apiKey.contains(':')) {
        final tokens = apiKey.split(':');
        if (tokens.length >= 2) {
          drmMap = {
            'type': 'clearkey',
            'kid': tokens[0].trim(),
            'key': tokens[1].trim(),
          };
        }
      }

      streams.add(Channel(
        id: '${safeChannelId}_server_$i',
        name: streamServerName,
        logo: args.logo,
        category: args.category ?? 'direct',
        streamUrl: parsed.url,
        headers: parsed.headers,
        drm: DrmConfig.fromJson(drmMap),
        isLive: true,
        quality: 'HD',
      ));
    }
    return streams;
  }

  static List<String> _mergeCandidateBaseUrls({
    String? customBaseUrl,
    List<String>? fallbackBaseUrls,
  }) {
    final merged = <String>[];
    void addAllUnique(Iterable<String> urls) {
      for (final raw in urls) {
        final norm = normalizeOptionalUrl(raw);
        if (norm.isNotEmpty && !merged.contains(norm)) {
          merged.add(norm);
        }
      }
    }

    if (customBaseUrl != null && customBaseUrl.trim().isNotEmpty) {
      addAllUnique(resolveCandidateBaseUrls(baseUrl: customBaseUrl));
      if (fallbackBaseUrls == null &&
          normalizeBaseUrl(customBaseUrl) == _activeBaseProUrl &&
          _activeEventsApiUrl.isNotEmpty) {
        addAllUnique([_activeEventsApiUrl]);
      }
    } else {
      addAllUnique(activeCandidateBaseUrls);
    }

    if (fallbackBaseUrls != null) {
      addAllUnique(fallbackBaseUrls);
    }
    return merged;
  }

  /// Converts either PlayZ `[{"name","link","api"}]` items or `Sports_data.json`
  /// `[{"channel_name","stream_url","user_agent","referer","kid","key"}]` items
  /// into playable [Channel] servers.
  static List<Channel> channelsFromRawStreams(
    List<dynamic> rawStreams, {
    required String eventId,
    String? logo,
  }) {
    final channels = <Channel>[];
    final safeEventId = eventId.replaceAll('/', '_');

    for (int i = 0; i < rawStreams.length; i++) {
      final item = rawStreams[i];
      if (item is! Map) continue;

      final map = Map<String, dynamic>.from(item);
      final rawLink =
          (map['stream_url'] as String? ?? map['link'] as String? ?? '').trim();
      if (rawLink.isEmpty) continue;

      final parsed = parseStreamUrl(rawLink);
      final headers = Map<String, String>.from(parsed.headers);
      final userAgent = (map['user_agent'] as String? ?? '').trim();
      final referer = (map['referer'] as String? ?? '').trim();
      final origin = (map['origin'] as String? ?? '').trim();
      if (userAgent.isNotEmpty) headers.putIfAbsent('User-Agent', () => userAgent);
      if (referer.isNotEmpty) headers.putIfAbsent('Referer', () => referer);
      if (origin.isNotEmpty) headers.putIfAbsent('Origin', () => origin);

      final rawName =
          (map['channel_name'] as String? ?? map['name'] as String? ?? '').trim();
      final streamName = rawName.isEmpty ? 'Stream ${i + 1}' : rawName;

      Map<String, dynamic>? drmMap;
      final kid = (map['kid'] as String? ?? '').trim();
      final key = (map['key'] as String? ?? '').trim();
      final apiKey = map['api'] as String?;
      if (kid.isNotEmpty && key.isNotEmpty) {
        drmMap = {'type': 'clearkey', 'kid': kid, 'key': key};
      } else if (apiKey != null && apiKey.contains(':')) {
        final tokens = apiKey.split(':');
        if (tokens.length >= 2) {
          drmMap = {
            'type': 'clearkey',
            'kid': tokens[0].trim(),
            'key': tokens[1].trim(),
          };
        }
      }

      final rawTag = (map['tag'] as String? ?? '').trim();
      final quality = rawTag.isNotEmpty ? rawTag : 'HD';

      channels.add(Channel(
        id: 'live_${safeEventId}_$i',
        name: streamName,
        logo: logo,
        category: 'events',
        streamUrl: parsed.url,
        headers: headers,
        drm: DrmConfig.fromJson(drmMap),
        isLive: true,
        quality: quality,
      ));
    }
    return channels;
  }

  /// Resolves an event's relative `links` path (e.g., `pro/MTc2NjcwNjkyMTM2OA==.txt`),
  /// trying `proxy + api` first and falling back to direct `api_url` on failure.
  ///
  /// When [forceRefresh] is `true`, performs raw-payload diffing so unchanged
  /// stream files cost 0ms CPU while channel updates propagate immediately.
  static Future<List<Channel>> fetchAndDecryptStreams({
    required String linksPath,
    required String eventId,
    String? eventTitle,
    String? logo,
    String? customBaseUrl,
    List<String>? fallbackBaseUrls,
    bool forceRefresh = false,
    StreamHttpFetcher? httpFetcher,
  }) async {
    if (linksPath.isEmpty) return const [];

    final cacheKey = '$linksPath::$eventId';
    final cached = _streamCache[cacheKey];
    if (!forceRefresh &&
        cached != null &&
        DateTime.now().difference(cached.cachedAt).inSeconds < 180) {
      return cached.channels;
    }

    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final cleanLinks = linksPath.replaceAll(RegExp(r'^/+'), '');
    final requestUrls = linksPath.startsWith('http')
        ? <String>[linksPath]
        : _mergeCandidateBaseUrls(
            customBaseUrl: customBaseUrl,
            fallbackBaseUrls: fallbackBaseUrls,
          )
            .map(
              (base) =>
                  '${base.replaceAll(RegExp(r'/+$'), '')}/$cleanLinks?_t=$timestamp',
            )
            .toList(growable: false);

    final fetch = _resolveFetcher(httpFetcher);
    const headers = <String, String>{
      'User-Agent': 'Dalvik/2.1.0',
      'Cache-Control': 'no-cache, no-store, must-revalidate',
      'Pragma': 'no-cache',
    };

    for (final fullUrl in requestUrls) {
      try {
        final response = await fetch(fullUrl, headers);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          continue;
        }
        final raw = response.body.trim();
        if (raw.isEmpty) continue;

        // Fast 0ms path if stream payload is identical to cached raw string
        if (cached != null &&
            raw == cached.rawPayload &&
            cached.channels.isNotEmpty) {
          _streamCache[cacheKey] = (
            cachedAt: DateTime.now(),
            rawPayload: raw,
            channels: cached.channels,
          );
          return cached.channels;
        }

        final channels = await compute(
          StreamDecryptor.parseEventStreamsFromRaw,
          (raw: raw, eventId: eventId, logo: logo),
        );

        if (channels.isNotEmpty) {
          _streamCache[cacheKey] = (
            cachedAt: DateTime.now(),
            rawPayload: raw,
            channels: channels,
          );
          return channels;
        }
      } catch (_) {
        // Try next candidate URL (direct api_url fallback).
      }
    }

    return cached?.channels ?? const [];
  }

  static DateTime? _parseSportsDataTimeUtcOrNull(String? rawTime) {
    final trimmed = rawTime?.trim() ?? '';
    if (trimmed.isEmpty) return null;
    final match = RegExp(
      r'^(\d{1,2})/(\d{1,2})/(\d{4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*(AM|PM)$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (match != null) {
      final day = int.parse(match.group(1)!);
      final month = int.parse(match.group(2)!);
      final year = int.parse(match.group(3)!);
      var hour = int.parse(match.group(4)!);
      final minute = int.parse(match.group(5)!);
      final second = int.parse(match.group(6) ?? '0');
      final meridiem = match.group(7)!.toUpperCase();

      if (meridiem == 'AM' && hour == 12) {
        hour = 0;
      } else if (meridiem == 'PM' && hour != 12) {
        hour += 12;
      }
      // Sports_data.json timestamps are published in Asia/Dhaka (UTC+6).
      return DateTime.utc(year, month, day, hour, minute, second)
          .subtract(const Duration(hours: 6));
    }
    return DateTime.tryParse(trimmed)?.toUtc();
  }

  static DateTime _parseSportsDataStartTimeUtc(String? rawStartTime) =>
      _parseSportsDataTimeUtcOrNull(rawStartTime) ?? DateTime.now().toUtc();

  static String _slugPart(String input) {
    final slug = input
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return slug.isEmpty ? 'x' : slug;
  }

  static SportEvent? _parseSportsDataEvent(
    Map<String, dynamic> rawMatch,
    Map<String, int> seenIds,
  ) {
    final infoRaw = rawMatch['eventInfo'];
    final info = infoRaw is Map
        ? Map<String, dynamic>.from(infoRaw)
        : const <String, dynamic>{};

    final category =
        (rawMatch['Category'] as String? ?? rawMatch['sport'] as String? ?? 'Sports')
            .trim();
    final rawStatus = (rawMatch['status'] as String? ?? 'upcoming').trim().toLowerCase();
    final teamA = (info['teamA'] as String? ?? '').trim();
    final teamB = (info['teamB'] as String? ?? '').trim();
    final eventTitle = (rawMatch['event_name'] as String? ?? '').trim();
    final fallbackTeams = eventTitle.split(RegExp(r'\s+vs\.?\s+', caseSensitive: false));

    final resolvedTeamA =
        teamA.isNotEmpty ? teamA : (fallbackTeams.isNotEmpty ? fallbackTeams.first.trim() : 'Team A');
    final resolvedTeamB = teamB.isNotEmpty
        ? teamB
        : (fallbackTeams.length > 1 ? fallbackTeams.sublist(1).join(' vs ').trim() : 'TBD');

    final league =
        (info['eventName'] as String? ?? rawMatch['event_name'] as String? ?? category)
            .trim();
    final startRaw = info['startTime'] as String?;
    final startUtc = _parseSportsDataStartTimeUtc(startRaw);
    final endRaw = (info['endTime'] ?? rawMatch['endTime']) as String?;
    final endUtc = _parseSportsDataTimeUtcOrNull(endRaw);

    final streamsRaw = rawMatch['streams'];
    final inlineStreams = streamsRaw is List
        ? streamsRaw
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList(growable: false)
        : const <Map<String, dynamic>>[];

    final linkNames = inlineStreams
        .map((s) => (s['channel_name'] as String? ?? s['name'] as String? ?? '').trim())
        .where((name) => name.isNotEmpty)
        .toList(growable: false);

    final baseId =
        'sd_${_slugPart(category)}_${_slugPart(resolvedTeamA)}_${_slugPart(resolvedTeamB)}_${_slugPart(startRaw ?? startUtc.toIso8601String())}';
    final count = (seenIds[baseId] ?? 0) + 1;
    seenIds[baseId] = count;
    final id = count == 1 ? baseId : '${baseId}_$count';

    final rawFlagA = (info['teamAFlag'] as String? ?? '').trim();
    final rawFlagB = (info['teamBFlag'] as String? ?? '').trim();
    final rawBanner = (info['event_logo'] as String? ?? '').trim();

    return SportEvent(
      id: id,
      sport: category.isEmpty ? 'Sports' : category,
      league: league,
      homeTeam: Team(name: resolvedTeamA, flag: rawFlagA.isEmpty ? null : rawFlagA),
      awayTeam: Team(name: resolvedTeamB, flag: rawFlagB.isEmpty ? null : rawFlagB),
      startTime: startUtc,
      endTime: endUtc,
      status: rawStatus,
      linkNames: linkNames,
      links: inlineStreams.isNotEmpty ? 'inline://$id' : null,
      inlineStreams: inlineStreams,
      banner: rawBanner.isEmpty ? null : rawBanner,
    );
  }

  static SportEvent? _parseListEventEntry(Map<String, dynamic> outerMap) {
    final Map<String, dynamic> eventMap;
    if (outerMap.containsKey('event')) {
      final dynamic inner = outerMap['event'];
      if (inner is String) {
        final parsedInner = json.decode(inner);
        if (parsedInner is! Map) return null;
        eventMap = Map<String, dynamic>.from(parsedInner);
      } else if (inner is Map) {
        eventMap = Map<String, dynamic>.from(inner);
      } else {
        return null;
      }
    } else {
      eventMap = Map<String, dynamic>.from(outerMap);
    }

    if (eventMap['visible'] == false) return null;

    if (outerMap['id'] != null) {
      eventMap['id'] = outerMap['id'];
    }
    if (outerMap['order_index'] != null) {
      eventMap['order_index'] = outerMap['order_index'];
    }

    final dynamic rawLinks = outerMap['links'] ?? eventMap['links'];
    List<dynamic>? decodedLinks;
    if (rawLinks is List) {
      decodedLinks = rawLinks;
    } else if (rawLinks is String) {
      final trimmed = rawLinks.trim();
      if (trimmed.startsWith('[')) {
        try {
          final parsed = json.decode(trimmed);
          if (parsed is List) {
            decodedLinks = parsed;
          }
        } catch (_) {}
      } else if (trimmed.isNotEmpty) {
        eventMap['links'] = trimmed;
      }
    }

    if (decodedLinks != null) {
      final inlineStreams = decodedLinks
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList(growable: false);
      final linkNames = <String>[];
      for (final s in inlineStreams) {
        final name =
            (s['channel_name'] as String? ?? s['name'] as String? ?? '').trim();
        final tag = (s['tag'] as String? ?? '').trim();
        if (name.isEmpty && tag.isEmpty) continue;
        if (tag.isNotEmpty &&
            name.isNotEmpty &&
            !name.toLowerCase().contains(tag.toLowerCase())) {
          linkNames.add('$name $tag');
        } else {
          linkNames.add(name.isNotEmpty ? name : tag);
        }
      }
      final resolvedId = (eventMap['id'] ?? '').toString().replaceAll('/', '_');
      eventMap['inline_streams'] = inlineStreams;
      if (linkNames.isNotEmpty) {
        eventMap['link_names'] = linkNames;
      }
      eventMap['links'] =
          inlineStreams.isNotEmpty && resolvedId.isNotEmpty
              ? 'inline://$resolvedId'
              : (inlineStreams.isNotEmpty ? 'inline://event' : null);
    }

    return SportEvent.fromJson(eventMap);
  }

  /// Parses and decrypts event payload, distinguishing a valid empty feed from
  /// a decode/parse failure. Designed to run inside a background isolate.
  static ({List<SportEvent> events, bool valid}) parseEventsResultFromRaw(
    String raw,
  ) {
    try {
      final decrypted = decryptAuto(raw);
      final dynamic decoded = json.decode(decrypted);

      if (decoded is Map && decoded['matches'] is List) {
        final matches = decoded['matches'] as List;
        final events = <SportEvent>[];
        final seenIds = <String, int>{};
        for (final item in matches) {
          if (item is! Map) continue;
          final parsed = _parseSportsDataEvent(
            Map<String, dynamic>.from(item),
            seenIds,
          );
          if (parsed != null) events.add(parsed);
        }
        return (events: events, valid: true);
      }

      if (decoded is! List) return const (events: [], valid: false);

      final events = <SportEvent>[];
      for (final item in decoded) {
        if (item is! Map) continue;
        try {
          final parsed = _parseListEventEntry(Map<String, dynamic>.from(item));
          if (parsed != null) events.add(parsed);
        } catch (_) {}
      }

      return (events: events, valid: true);
    } catch (_) {
      return const (events: [], valid: false);
    }
  }

  /// Parses and decrypts event payload. Designed to run inside a background isolate.
  static List<SportEvent> parseEventsFromRaw(String raw) =>
      parseEventsResultFromRaw(raw).events;

  /// Extracts dynamic `api_url` / `proxy_url` candidates from an `api-url.json`
  /// manifest payload (`{"success": true, "api_url": "...", "proxy_url": "..."}`).
  static List<String> parseEndpointManifest(String rawPayload) {
    try {
      final decrypted = decryptAuto(rawPayload);
      final dynamic decoded = json.decode(decrypted);
      if (decoded is! Map) return const [];
      if (decoded['success'] == false) return const [];
      final apiUrl = (decoded['api_url'] as String?)?.trim() ?? '';
      if (apiUrl.isEmpty) return const [];
      final proxyUrl = (decoded['proxy_url'] as String?)?.trim() ?? '';
      return resolveCandidateBaseUrls(apiUrl: apiUrl, proxyUrl: proxyUrl);
    } catch (_) {
      return const [];
    }
  }

  static ({String url, Map<String, String> headers}) _resolveEventsRequest(
    String path,
    String baseUrl, {
    int? timestampMs,
    bool includeNoCache = false,
  }) {
    final isSignedV2 = isSignedEventsEndpointUrl(baseUrl);
    final url = isSignedV2
        ? buildSignedV2Url(path, baseUrl: baseUrl)
        : (isDirectFeedFileUrl(baseUrl)
            ? (timestampMs != null
                ? '$baseUrl${baseUrl.contains('?') ? '&' : '?'}_t=$timestampMs'
                : baseUrl)
            : (timestampMs != null
                ? '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/$path?_t=$timestampMs'
                : '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/$path'));
    final headers = <String, String>{
      'User-Agent': isSignedV2
          ? 'okhttp/4.12.0'
          : 'Mozilla/5.0 (Linux; Android 10; Pixel 3 XL) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36',
      if (includeNoCache) ...const {
        'Cache-Control': 'no-cache, no-store, must-revalidate',
        'Pragma': 'no-cache',
      },
    };
    return (url: url, headers: headers);
  }

  /// Fetches raw encrypted `events.txt` from candidate base URLs (`proxy+api`
  /// first, direct `api_url` fallback), resolving any `api-url.json` manifest
  /// and decrypting in a background isolate. Falls back to [defaultEventsApiUrl]
  /// in live runtime when configured endpoints fail or return undecodable data.
  static Future<({List<SportEvent> events, bool changed, bool succeeded})>
      fetchLiveEventsWithResult({
    String? customBaseUrl,
    List<String>? fallbackBaseUrls,
    bool forceRefresh = false,
    StreamHttpFetcher? httpFetcher,
  }) async {
    final queue = _mergeCandidateBaseUrls(
      customBaseUrl: customBaseUrl,
      fallbackBaseUrls: fallbackBaseUrls,
    );
    final isUsingDefaultV2 =
        (fallbackBaseUrls == null || fallbackBaseUrls.isEmpty) &&
        (customBaseUrl == null ||
            normalizeOptionalUrl(customBaseUrl) == defaultEventsApiUrl) &&
        _activeBaseProUrl == defaultEventsApiUrl;
    if (isUsingDefaultV2 && !queue.contains(fallbackEventsApiUrl)) {
      queue.add(fallbackEventsApiUrl);
    }
    if (httpFetcher == null) {
      if (!queue.contains(defaultEventsApiUrl)) {
        queue.add(defaultEventsApiUrl);
      }
      if (!queue.contains(fallbackEventsApiUrl)) {
        queue.add(fallbackEventsApiUrl);
      }
    }

    final visited = <String>{};
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final fetch = _resolveFetcher(
      httpFetcher,
      timeout: const Duration(seconds: 12),
    );

    for (int i = 0; i < queue.length; i++) {
      final baseUrl = queue[i];
      if (!visited.add(baseUrl)) continue;

      final request = _resolveEventsRequest(
        'events.txt',
        baseUrl,
        timestampMs: timestamp,
        includeNoCache: true,
      );
      try {
        final response = await fetch(request.url, request.headers);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          continue;
        }
        final raw = response.body.trim();
        if (raw.isEmpty) continue;

        final manifestCandidates = parseEndpointManifest(raw);
        if (manifestCandidates.isNotEmpty) {
          for (int k = manifestCandidates.length - 1; k >= 0; k--) {
            final nextCandidate = manifestCandidates[k];
            if (!visited.contains(nextCandidate) &&
                !queue.contains(nextCandidate)) {
              queue.insert(i + 1, nextCandidate);
            }
          }
          continue;
        }

        // Fast zero-cost return if backend payload hasn't changed
        if (!forceRefresh &&
            raw == _lastRawEventsData &&
            _lastEventsSucceeded) {
          return (
            events: List<SportEvent>.from(_cachedLiveEvents),
            changed: false,
            succeeded: true,
          );
        }

        // Offload heavy crypto + JSON decodes to background worker isolate
        final parsed = await compute(StreamDecryptor.parseEventsResultFromRaw, raw);
        if (parsed.valid) {
          final payloadChanged = raw != _lastRawEventsData;
          _lastRawEventsData = raw;
          _lastEventsSucceeded = true;
          _cachedLiveEvents = parsed.events;
          return (
            events: List<SportEvent>.from(parsed.events),
            changed: payloadChanged,
            succeeded: true,
          );
        }
      } catch (_) {
        // Fall through to next candidate URL (direct api_url fallback).
      }
    }

    return (
      events: List<SportEvent>.from(_cachedLiveEvents),
      changed: false,
      succeeded: false,
    );
  }

  /// Fetches raw encrypted `events.txt` from active [baseProUrl] / candidates,
  /// decrypts it, and maps to [SportEvent] objects.
  static Future<List<SportEvent>> fetchLiveEvents({
    String? customBaseUrl,
    List<String>? fallbackBaseUrls,
    bool forceRefresh = false,
    StreamHttpFetcher? httpFetcher,
  }) async {
    final res = await fetchLiveEventsWithResult(
      customBaseUrl: customBaseUrl,
      fallbackBaseUrls: fallbackBaseUrls,
      forceRefresh: forceRefresh,
      httpFetcher: httpFetcher,
    );
    return res.events;
  }

  /// Fetches optional event category logos from `{baseUrl}/event_cats.txt`.
  /// Caches HTTP 404/410 per base URL so missing files are skipped on repeated
  /// refreshes until endpoints change or cache is cleared.
  static Future<Map<String, String>> fetchEventCategories({
    String? customBaseUrl,
    bool forceRetry = false,
    StreamHttpFetcher? httpFetcher,
  }) async {
    final baseUrl = normalizeBaseUrl(customBaseUrl ?? _activeBaseProUrl);
    if (isDirectFeedFileUrl(baseUrl)) {
      return const {};
    }
    if (!forceRetry && _missingEventCatsBaseUrls.contains(baseUrl)) {
      return const {};
    }

    final request = _resolveEventsRequest('event_cats.txt', baseUrl);
    final fetch = _resolveFetcher(httpFetcher);

    try {
      final response = await fetch(request.url, request.headers);
      if (response.statusCode == 404) {
        _missingEventCatsBaseUrls.add(baseUrl);
        return const {};
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return const {};
      }
      final raw = response.body.trim();
      if (raw.isEmpty) return const {};

      final decrypted = decryptAuto(raw);
      final dynamic decoded = json.decode(decrypted);

      final result = <String, String>{};
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          result[entry.key.toString()] = entry.value.toString();
        }
      } else if (decoded is List) {
        for (final item in decoded) {
          if (item is! Map) continue;
          Map<String, dynamic>? catMap;
          if (item.containsKey('cat')) {
            final dynamic catData = item['cat'];
            if (catData is String) {
              try {
                final parsed = json.decode(catData);
                if (parsed is Map) catMap = Map<String, dynamic>.from(parsed);
              } catch (_) {}
            } else if (catData is Map) {
              catMap = Map<String, dynamic>.from(catData);
            }
          } else {
            catMap = Map<String, dynamic>.from(item);
          }
          if (catMap != null &&
              catMap['name'] != null &&
              catMap['logo'] != null) {
            result[catMap['name'].toString()] = catMap['logo'].toString();
          }
        }
      }
      return result;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) {
        _missingEventCatsBaseUrls.add(baseUrl);
      }
      return const {};
    } catch (_) {
      return const {};
    }
  }

  /// Fetches and decrypts a category's channel list from `https://pabbdyzone.shop/{endpoint}`
  /// (e.g. `channels/Qk4xNzY3MDIzMTU1NzMy.txt` for Bangla, `channels/SW5kaWExNzY3MDA3MjE1ODgz.txt` for India).
  static Future<List<Channel>> fetchCategoryChannels({
    required String endpoint,
    required String categoryId,
    String? customBaseUrl,
  }) async {
    final baseUrl = customBaseUrl ?? baseProUrl;
    final url = endpoint.startsWith('http')
        ? endpoint
        : '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/${endpoint.replaceAll(RegExp(r'^/+'), '')}';

    try {
      final response = await _sharedDio.get<String>(
        url,
        options: Options(
          sendTimeout: const Duration(seconds: 12),
          receiveTimeout: const Duration(seconds: 12),
          headers: const {
            'User-Agent':
                'Mozilla/5.0 (Linux; Android 10; Pixel 3 XL) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36',
          },
        ),
      );
      if ((response.statusCode ?? 0) < 200 || (response.statusCode ?? 0) >= 300) {
        return const [];
      }
      final raw = response.data?.trim() ?? '';
      if (raw.isEmpty) return const [];

      final decrypted = decryptAuto(raw);
      final dynamic decoded = json.decode(decrypted);
      if (decoded is! List) return const [];

      final channels = <Channel>[];
      for (int i = 0; i < decoded.length; i++) {
        final item = decoded[i];
        if (item is! Map) continue;

        Map<String, dynamic>? channelMap;
        if (item.containsKey('channel')) {
          final dynamic inner = item['channel'];
          if (inner is String) {
            try {
              final parsedInner = json.decode(inner);
              if (parsedInner is Map) {
                channelMap = Map<String, dynamic>.from(parsedInner);
              }
            } catch (_) {}
          } else if (inner is Map) {
            channelMap = Map<String, dynamic>.from(inner);
          }
        } else {
          channelMap = Map<String, dynamic>.from(item);
        }

        if (channelMap == null) continue;
        if (channelMap['visible'] == false) continue;

        final rawName = channelMap['name'] as String? ?? 'Channel ${i + 1}';
        final logo = channelMap['logo'] as String?;
        final links = channelMap['links'] as String? ?? '';
        if (links.isEmpty) continue;

        final safeSuffix = rawName.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_').replaceAll(RegExp(r'^_+|_+$'), '');
        final safeId = 'playz_${categoryId}_${safeSuffix.isEmpty ? i : safeSuffix}';

        channels.add(Channel(
          id: safeId,
          name: rawName,
          logo: logo,
          category: categoryId,
          streamUrl: links,
          isLive: true,
          quality: 'HD',
          sortOrder: i,
        ));
      }

      return channels;
    } catch (_) {
      return const [];
    }
  }

  /// Fetches and decrypts dynamic stream servers from a channel's manifest (`pro/*.txt`).
  /// Each server is mapped to a playable [Channel] object with parsed headers and DRM.
  /// Results are cached in [_streamCache] so repeated opens resolve in 0ms.
  static Future<List<Channel>> fetchChannelStreams({
    required String linksPath,
    required String channelId,
    required String channelName,
    String? category,
    String? logo,
    String? customBaseUrl,
    bool forceRefresh = false,
    StreamHttpFetcher? httpFetcher,
  }) async {
    final trimmedLinks = linksPath.trim();
    if (trimmedLinks.isEmpty) return const [];

    final cacheKey = '$trimmedLinks::$channelId';
    final cached = _streamCache[cacheKey];
    if (!forceRefresh &&
        cached != null &&
        DateTime.now().difference(cached.cachedAt).inSeconds < 180) {
      return cached.channels;
    }

    final baseUrl = customBaseUrl ?? baseProUrl;
    final fullUrl = trimmedLinks.startsWith('http')
        ? trimmedLinks
        : '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/${trimmedLinks.replaceAll(RegExp(r'^/+'), '')}';

    final fetch = _resolveFetcher(httpFetcher);
    const headers = <String, String>{
      'User-Agent':
          'Mozilla/5.0 (Linux; Android 10; Pixel 3 XL) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36',
    };

    try {
      final response = await fetch(fullUrl, headers);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return cached?.channels ?? const [];
      }
      final raw = response.body.trim();
      if (raw.isEmpty) return cached?.channels ?? const [];

      if (cached != null && raw == cached.rawPayload && cached.channels.isNotEmpty) {
        _streamCache[cacheKey] = (
          cachedAt: DateTime.now(),
          rawPayload: raw,
          channels: cached.channels,
        );
        return cached.channels;
      }

      final streams = await compute(
        StreamDecryptor.parseChannelStreamsFromRaw,
        (raw: raw, channelId: channelId, category: category, logo: logo),
      );

      if (streams.isNotEmpty) {
        _streamCache[cacheKey] = (
          cachedAt: DateTime.now(),
          rawPayload: raw,
          channels: streams,
        );
      }
      return streams;
    } catch (_) {
      return cached?.channels ?? const [];
    }
  }

  /// Fetches and decrypts the master categories directory from PlayZ (`categories.txt`).
  static Future<List<Category>> fetchPlayzRemoteCategories({String? customBaseUrl}) async {
    final baseUrl = customBaseUrl ?? baseProUrl;
    final fullUrl = '${baseUrl.replaceAll(RegExp(r'/+$'), '')}/categories.txt';

    try {
      final response = await _sharedDio.get<String>(
        fullUrl,
        options: Options(
          sendTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 10),
          headers: const {
            'User-Agent':
                'Mozilla/5.0 (Linux; Android 10; Pixel 3 XL) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36',
          },
        ),
      );
      if ((response.statusCode ?? 0) < 200 || (response.statusCode ?? 0) >= 300) {
        return const [];
      }
      final raw = response.data?.trim() ?? '';
      if (raw.isEmpty) return const [];

      final decrypted = decryptAuto(raw);
      final dynamic decoded = json.decode(decrypted);
      if (decoded is! List) return const [];

      final categories = <Category>[];
      for (int i = 0; i < decoded.length; i++) {
        final item = decoded[i];
        if (item is! Map) continue;

        Map<String, dynamic>? catMap;
        if (item.containsKey('cat')) {
          final dynamic inner = item['cat'];
          if (inner is String) {
            try {
              final parsedInner = json.decode(inner);
              if (parsedInner is Map) {
                catMap = Map<String, dynamic>.from(parsedInner);
              }
            } catch (_) {}
          } else if (inner is Map) {
            catMap = Map<String, dynamic>.from(inner);
          }
        } else {
          catMap = Map<String, dynamic>.from(item);
        }

        if (catMap == null) continue;
        if (catMap['visible'] == false) continue;

        final name = (catMap['name'] as String? ?? '').trim();
        if (name.isEmpty) continue;

        final type = catMap['type'] as String? ?? 'custom';
        final api = catMap['api'] as String?;
        final logo = catMap['logo'] as String?;
        final xorKey = catMap['xorKey'] as String? ?? '';
        final hasHeader = catMap['hasHeader'] as bool? ?? false;
        final hasVpnDetection = catMap['hasVpnDetection'] as bool? ?? false;

        final slug = name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_').replaceAll(RegExp(r'^_+|_+$'), '');
        final id = slug.isEmpty ? 'cat_$i' : slug;

        categories.add(Category(
          id: id,
          name: name,
          iconUrl: logo,
          type: type,
          playzEndpoint: type == 'custom' ? api : null,
          m3uUrl: type == 'm3u' ? api : null,
          xorKey: xorKey,
          hasHeader: hasHeader,
          hasVpnDetection: hasVpnDetection,
          sortOrder: i + 1,
          active: true,
        ));
      }

      return categories;
    } catch (_) {
      return const [];
    }
  }

  /// Parses an M3U / M3U8 text playlist into a list of playable Channels.
  static Future<List<Channel>> fetchM3uChannels({
    required String m3uUrl,
    required String categoryId,
  }) async {
    try {
      final response = await _sharedDio.get<String>(
        m3uUrl,
        options: Options(
          sendTimeout: const Duration(seconds: 12),
          receiveTimeout: const Duration(seconds: 12),
        ),
      );
      if ((response.statusCode ?? 0) < 200 || (response.statusCode ?? 0) >= 300) {
        return const [];
      }
      final raw = response.data ?? '';
      if (raw.isEmpty) return const [];

      final parsed = parseM3uOrJsonContent(raw, 'm3u_$categoryId');
      return [
        for (var i = 0; i < parsed.channels.length; i++)
          Channel(
            id: 'm3u_${categoryId}_$i',
            name: parsed.channels[i].name,
            logo: parsed.channels[i].logo,
            category: categoryId,
            streamUrl: parsed.channels[i].streamUrl,
            headers: parsed.channels[i].headers,
            drm: parsed.channels[i].drm,
            isLive: true,
            quality: 'HD',
            sortOrder: i,
          ),
      ];
    } catch (_) {
      return const [];
    }
  }
}
