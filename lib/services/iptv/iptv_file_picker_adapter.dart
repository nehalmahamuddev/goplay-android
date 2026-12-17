import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// Result returned from picking a local M3U / JSON playlist file without
/// stuffing multi-megabyte raw text into a Flutter `TextField`.
class PickedLocalPlaylistFile {
  final String name;
  final String? path;
  final String content;
  final int byteLength;
  final int lineCount;

  const PickedLocalPlaylistFile({
    required this.name,
    this.path,
    required this.content,
    required this.byteLength,
    required this.lineCount,
  });

  String get formattedSize {
    if (byteLength >= 1024 * 1024) {
      return '${(byteLength / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (byteLength >= 1024) {
      return '${(byteLength / 1024).toStringAsFixed(1)} KB';
    }
    return '$byteLength B';
  }
}

/// Summary of an M3U / JSON file discovered on Android TV storage.
class DiscoveredPlaylistFile {
  final String name;
  final String path;
  final int size;
  final String folder;

  const DiscoveredPlaylistFile({
    required this.name,
    required this.path,
    required this.size,
    required this.folder,
  });

  String get formattedSize {
    if (size >= 1024 * 1024) {
      return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (size >= 1024) {
      return '${(size / 1024).toStringAsFixed(1)} KB';
    }
    return '$size B';
  }
}

/// Seam isolating Android SAF / TV storage file picking (`com.goplay/file_picker`)
/// from the Add/Edit IPTV Playlist form.
abstract interface class IptvFilePickerAdapter {
  Future<PickedLocalPlaylistFile?> pickPlaylistFile();
  Future<List<DiscoveredPlaylistFile>> scanLocalPlaylists();
  Future<PickedLocalPlaylistFile?> readLocalFileByPath(
    String path, {
    String? displayName,
  });
}

/// Production [IptvFilePickerAdapter] backed by Android `com.goplay/file_picker`.
class PlatformIptvFilePickerAdapter implements IptvFilePickerAdapter {
  const PlatformIptvFilePickerAdapter();

  static const MethodChannel _channel = MethodChannel('com.goplay/file_picker');
  static final RegExp _kPathSepRegex = RegExp(r'[/\\]');

  static int _countLines(String text) {
    if (text.isEmpty) return 0;
    var count = 1;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 0x0A) count++;
    }
    return count;
  }

  static PickedLocalPlaylistFile _buildPicked({
    required String name,
    String? path,
    required String content,
  }) {
    return PickedLocalPlaylistFile(
      name: name,
      path: path,
      content: content,
      byteLength: utf8.encode(content).length,
      lineCount: _countLines(content),
    );
  }

  @override
  Future<PickedLocalPlaylistFile?> pickPlaylistFile() async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'pickPlaylistFile',
      );
      if (result == null) return null;
      final content = (result['content'] as String?) ?? '';
      final name = (result['name'] as String?) ?? 'playlist.m3u';
      final rawPath = (result['path'] ?? result['uri'])?.toString();
      final usablePath =
          (rawPath != null && rawPath.startsWith('/')) ? rawPath : null;
      return _buildPicked(name: name, path: usablePath, content: content);
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<List<DiscoveredPlaylistFile>> scanLocalPlaylists() async {
    try {
      final raw =
          await _channel.invokeListMethod<dynamic>('listLocalPlaylistFiles');
      if (raw == null) return const [];
      return raw.whereType<Map>().map((m) {
        final path = (m['path'] ?? '').toString();
        final sep = path.lastIndexOf('/');
        final folder = sep > 0 ? path.substring(0, sep) : 'Storage';
        return DiscoveredPlaylistFile(
          name: (m['name'] ?? 'playlist.m3u').toString(),
          path: path,
          size: (m['size'] as num?)?.toInt() ?? 0,
          folder: (m['folder'] ?? folder).toString(),
        );
      }).where((f) => f.path.isNotEmpty).toList();
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<PickedLocalPlaylistFile?> readLocalFileByPath(
    String path, {
    String? displayName,
  }) async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'readLocalPlaylistFile',
        path,
      );
      if (result != null) {
        final content = (result['content'] as String?) ?? '';
        final name =
            (result['name'] as String?) ?? displayName ?? 'playlist.m3u';
        return _buildPicked(name: name, path: path, content: content);
      }
    } on MissingPluginException {
      // Fallback to dart:io File read on desktop / tests.
    } catch (_) {
      rethrow;
    }
    final file = File(path);
    if (await file.exists()) {
      final content = await file.readAsString();
      final sep = path.lastIndexOf(_kPathSepRegex);
      final inferred = sep >= 0 ? path.substring(sep + 1) : path;
      return _buildPicked(
        name: displayName ?? inferred,
        path: path,
        content: content,
      );
    }
    return null;
  }
}
