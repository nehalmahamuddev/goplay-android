import '../core/constants.dart';

/// Data model representing the remote update configuration.
class UpdateInfo {
  final String latestVersion;
  final String minimumVersion;
  final bool forceUpdate;
  final String apkUrl;
  final List<String> releaseNotes;
  final DateTime publishedAt;

  const UpdateInfo({
    required this.latestVersion,
    required this.minimumVersion,
    required this.forceUpdate,
    required this.apkUrl,
    required this.releaseNotes,
    required this.publishedAt,
  });

  /// Factory constructor to parse standard update.json.
  factory UpdateInfo.fromJson(Map<String, dynamic> json) {
    return UpdateInfo(
      latestVersion: (json['latestVersion'] ?? json['versionName'] ?? '') as String,
      minimumVersion: (json['minimumVersion'] ?? '1.0.0') as String,
      forceUpdate: json['forceUpdate'] as bool? ?? json['mandatory'] as bool? ?? false,
      apkUrl: (json['apkUrl'] ?? '') as String,
      releaseNotes: List<String>.from(json['releaseNotes'] ?? const []),
      publishedAt: json['publishedAt'] != null
          ? DateTime.tryParse(json['publishedAt'] as String) ?? DateTime.now()
          : DateTime.now(),
    );
  }

  /// Factory constructor to parse GitHub Releases API response.
  factory UpdateInfo.fromGithubRelease(Map<String, dynamic> json) {
    // 1. Extract Tag & Version
    final tagName = (json['tag_name'] as String? ?? '').trim();
    // Strip leading 'v' or 'V' and trailing tags like "-release"
    final cleanVersion = tagName.replaceFirst(RegExp(r'^[vV]'), '').split('-').first.trim();

    // 2. Find APK asset
    final assets = json['assets'] as List<dynamic>? ?? [];
    String apkDownloadUrl = '';
    for (final asset in assets) {
      if (asset is Map<String, dynamic>) {
        final name = (asset['name'] as String? ?? '').toLowerCase();
        final contentType = (asset['content_type'] as String? ?? '').toLowerCase();
        if (name.endsWith('.apk') || contentType == 'application/vnd.android.package-archive') {
          apkDownloadUrl = asset['browser_download_url'] as String? ?? '';
          break;
        }
      }
    }

    // Fallback direct download URL if asset wasn't matched explicitly
    if (apkDownloadUrl.isEmpty && tagName.isNotEmpty) {
      apkDownloadUrl =
          'https://github.com/${AppConstants.githubOwner}/${AppConstants.githubRepo}/releases/download/$tagName/goplay.apk';
    }

    // 3. Parse Release Notes from Body & check for mandatory flag
    final body = json['body'] as String? ?? '';
    final parsed = parseReleaseNotes(body);

    final publishedAtStr = json['published_at'] as String?;
    final publishedAt = publishedAtStr != null
        ? DateTime.tryParse(publishedAtStr) ?? DateTime.now()
        : DateTime.now();

    return UpdateInfo(
      latestVersion: cleanVersion.isNotEmpty ? cleanVersion : tagName,
      minimumVersion: '1.0.0',
      forceUpdate: parsed.isForce,
      apkUrl: apkDownloadUrl,
      releaseNotes: parsed.notes,
      publishedAt: publishedAt,
    );
  }

  /// Parses GitHub's `/releases.atom` feed (no API rate limits) to extract the
  /// latest release tag, published date, and full changelog bullets.
  static UpdateInfo? fromAtomFeed(String xml) {
    final entryMatch = RegExp(r'<entry>([\s\S]*?)</entry>').firstMatch(xml);
    if (entryMatch == null) return null;
    final entry = entryMatch.group(1) ?? '';

    String? tag;
    final linkMatch = RegExp(r'href="[^"]*/releases/tag/([^"]+)"').firstMatch(entry);
    if (linkMatch != null) {
      tag = Uri.decodeComponent(linkMatch.group(1) ?? '').trim();
    } else {
      final idMatch = RegExp(r'<id>[^<]*/([^/<]+)</id>').firstMatch(entry);
      if (idMatch != null) {
        tag = (idMatch.group(1) ?? '').trim();
      }
    }
    if (tag == null || tag.isEmpty) return null;

    DateTime? publishedAt;
    final updatedMatch = RegExp(r'<updated>([^<]+)</updated>').firstMatch(entry);
    if (updatedMatch != null) {
      publishedAt = DateTime.tryParse((updatedMatch.group(1) ?? '').trim());
    }

    var bodyText = '';
    final contentMatch = RegExp(r'<content[^>]*>([\s\S]*?)</content>').firstMatch(entry);
    if (contentMatch != null) {
      bodyText = _htmlToPlainLines(contentMatch.group(1) ?? '');
    }

    final parsed = parseReleaseNotes(bodyText);
    return UpdateInfo.fromTag(
      tag: tag,
      releaseNotes: parsed.notes,
      isForce: parsed.isForce,
      publishedAt: publishedAt,
    );
  }

  static String _htmlToPlainLines(String encodedHtml) {
    var s = encodedHtml
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&amp;', '&');
    s = s
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</(p|li|h[1-6]|div)>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '');
    return s;
  }

  /// Shared release-note normalizer used by both REST API and Atom feed parsers.
  static ({List<String> notes, bool isForce}) parseReleaseNotes(String body) {
    final bodyUpper = body.toUpperCase();
    final isForce =
        bodyUpper.contains('[MANDATORY]') || bodyUpper.contains('[FORCE_UPDATE]');

    final notes = <String>[];
    for (final rawLine in body.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#') || line.startsWith('---') || line.startsWith('===')) {
        continue;
      }
      var cleaned = line;
      if (cleaned.startsWith('•') || cleaned.startsWith('-') || cleaned.startsWith('*')) {
        cleaned = cleaned.substring(1).trim();
      }
      cleaned = cleaned.replaceAllMapped(
        RegExp(r'\[(.*?)\]\(.*?\)'),
        (m) => m[1] ?? '',
      );
      cleaned = cleaned.replaceAll('**', '').trim();
      final upperCleaned = cleaned.toUpperCase();
      if (upperCleaned == '[MANDATORY]' || upperCleaned == '[FORCE_UPDATE]') {
        continue;
      }
      if (cleaned.isNotEmpty && !cleaned.toLowerCase().contains('full changelog')) {
        notes.add(cleaned);
      }
    }

    if (notes.isEmpty) {
      notes.add('Bug fixes and performance improvements.');
    }
    return (notes: notes, isForce: isForce);
  }

  /// Factory constructor when resolving tag directly from GitHub web redirect.
  factory UpdateInfo.fromTag({
    required String tag,
    String? apkUrl,
    List<String>? releaseNotes,
    bool isForce = false,
    DateTime? publishedAt,
  }) {
    final cleanVersion = tag.replaceFirst(RegExp(r'^[vV]'), '').split('-').first.trim();
    final finalApkUrl = (apkUrl != null && apkUrl.isNotEmpty)
        ? apkUrl
        : 'https://github.com/${AppConstants.githubOwner}/${AppConstants.githubRepo}/releases/download/$tag/goplay.apk';
    return UpdateInfo(
      latestVersion: cleanVersion.isNotEmpty ? cleanVersion : tag,
      minimumVersion: '1.0.0',
      forceUpdate: isForce,
      apkUrl: finalApkUrl,
      releaseNotes: releaseNotes ?? const [
        'Latest updates and performance improvements from GitHub Release.',
      ],
      publishedAt: publishedAt ?? DateTime.now(),
    );
  }

  /// Convert model back to JSON map.
  Map<String, dynamic> toJson() {
    return {
      'latestVersion': latestVersion,
      'minimumVersion': minimumVersion,
      'forceUpdate': forceUpdate,
      'apkUrl': apkUrl,
      'releaseNotes': releaseNotes,
      'publishedAt': publishedAt.toIso8601String(),
    };
  }
}

/// Helper class for comparing semantic versions.
class VersionUtils {
  /// Compares two semantic version strings (e.g., '1.10.0' and '1.9.9').
  /// Returns:
  ///   1 if version1 > version2
  ///  -1 if version1 < version2
  ///   0 if version1 == version2
  static int compare(String version1, String version2) {
    // Strip build numbers (+...) or pre-release tags (-...)
    final cleanV1 = version1.replaceFirst(RegExp(r'^[vV]'), '').split('+').first.split('-').first;
    final cleanV2 = version2.replaceFirst(RegExp(r'^[vV]'), '').split('+').first.split('-').first;

    final parts1 = cleanV1.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final parts2 = cleanV2.split('.').map((e) => int.tryParse(e) ?? 0).toList();

    final length = parts1.length > parts2.length ? parts1.length : parts2.length;
    for (int i = 0; i < length; i++) {
      final val1 = i < parts1.length ? parts1[i] : 0;
      final val2 = i < parts2.length ? parts2[i] : 0;

      if (val1 > val2) return 1;
      if (val1 < val2) return -1;
    }

    // If main semantic versions are identical, compare build codes (suffixes after '+')
    final hasBuild1 = version1.contains('+');
    final hasBuild2 = version2.contains('+');
    if (hasBuild1 || hasBuild2) {
      final build1Str = hasBuild1 ? version1.split('+').last.split('-').first : '';
      final build2Str = hasBuild2 ? version2.split('+').last.split('-').first : '';
      final build1 = int.tryParse(build1Str) ?? 0;
      final build2 = int.tryParse(build2Str) ?? 0;
      
      if (build1 > build2) return 1;
      if (build1 < build2) return -1;
    }

    return 0;
  }
}
