import '../../../models/channel.dart';
import '../../../models/drm_config.dart';

enum WorkerStreamType { direct, sp, embed, resolver, unavailable, unknown }

WorkerStreamType _parseType(String? raw) {
  switch ((raw ?? '').toLowerCase()) {
    case 'direct':
      return WorkerStreamType.direct;
    case 'sp':
      return WorkerStreamType.sp;
    case 'embed':
      return WorkerStreamType.embed;
    case 'resolver':
      return WorkerStreamType.resolver;
    case 'unavailable':
      return WorkerStreamType.unavailable;
    default:
      return WorkerStreamType.unknown;
  }
}

/// Wire model of one entry in `GET /api/v1/events/{id}/streams` → `data[]`.
class StreamDto {
  const StreamDto({
    required this.index,
    required this.name,
    required this.type,
    this.url,
    this.headers = const {},
    this.drmKid,
    this.drmKey,
    this.resolverUrl,
    this.resolverKey,
    this.resolvedOk = false,
  });

  final int index;
  final String name;
  final WorkerStreamType type;
  final String? url;
  final Map<String, String> headers;
  final String? drmKid;
  final String? drmKey;
  final String? resolverUrl;
  final String? resolverKey;

  /// `true` when the Worker resolved the stream itself (`?resolve=1`).
  final bool resolvedOk;

  bool get isDrmProtected =>
      (drmKid ?? '').isNotEmpty && (drmKey ?? '').isNotEmpty;

  bool get hasPlayableUrl => (url ?? '').trim().isNotEmpty;

  factory StreamDto.fromJson(Map<String, dynamic> json, {int fallbackIndex = 0}) {
    final drm = json['drm'] is Map ? Map<String, dynamic>.from(json['drm'] as Map) : null;
    final rawHeaders = json['headers'];
    final headers = <String, String>{};
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) {
        if (v != null && '$v'.isNotEmpty) headers['$k'] = '$v';
      });
    }
    final url = (json['url'] as String?)?.trim();
    final resolverKey = (json['resolverKey'] as String?)?.trim();
    return StreamDto(
      index: (json['index'] as num?)?.toInt() ?? fallbackIndex,
      name: ((json['name'] as String?) ?? '').trim().isEmpty
          ? 'Stream ${fallbackIndex + 1}'
          : (json['name'] as String).trim(),
      type: _parseType(json['type'] as String?),
      url: (url == null || url.isEmpty) ? null : url,
      headers: headers,
      drmKid: (drm?['kid'] as String?)?.trim(),
      drmKey: (drm?['key'] as String?)?.trim(),
      resolverUrl: (json['resolverUrl'] as String?)?.trim(),
      resolverKey: (resolverKey == null || resolverKey.isEmpty) ? null : resolverKey,
      resolvedOk: json['resolvedOk'] as bool? ?? false,
    );
  }

  StreamDto copyWith({String? url, Map<String, String>? headers}) => StreamDto(
        index: index,
        name: name,
        type: type,
        url: url ?? this.url,
        headers: headers ?? this.headers,
        drmKid: drmKid,
        drmKey: drmKey,
        resolverUrl: resolverUrl,
        resolverKey: resolverKey,
        resolvedOk: resolvedOk,
      );

  /// Builds a playable [Channel] server entry. Requires [hasPlayableUrl].
  /// [position] is the 0-based slot in the final server list (matches the
  /// `live_<eventId>_<n>` ids the playback coordinator expects).
  Channel toChannel({
    required String eventId,
    required int position,
    String? logo,
  }) {
    return Channel(
      id: 'live_${eventId}_$position',
      name: name,
      logo: logo,
      category: 'events',
      streamUrl: url!,
      headers: Map<String, dynamic>.from(headers),
      // Same shape StreamDecryptor feeds DrmConfig.fromJson, so clearKeys is
      // populated identically to the legacy path.
      drm: isDrmProtected
          ? DrmConfig.fromJson({
              'type': 'clearkey',
              'kid': drmKid,
              'key': drmKey,
            })
          : null,
      isLive: true,
      quality: 'HD',
    );
  }
}
