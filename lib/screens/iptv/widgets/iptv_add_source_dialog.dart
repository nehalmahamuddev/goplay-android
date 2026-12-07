import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/theme.dart';
import '../../../core/typography.dart';
import '../../../models/app_theme_options.dart';
import '../../../models/iptv_playlist.dart';
import '../../../providers/iptv_providers.dart';
import '../../../providers/theme_provider.dart';
import '../../../services/iptv/iptv_file_picker_adapter.dart';
import '../../../services/iptv/iptv_source_draft.dart';
import '../../../services/tv_service.dart';
import '../../../widgets/tv_focus_wrapper.dart';
import '../../../widgets/tv_modal.dart';
import 'iptv_add_helpers.dart';

/// Unified Add / Edit dialog matching the reference APK's 5 media/playlist forms:
/// Network Video Stream, Playlist Link (M3U/JSON), Local Playlist (M3U/JSON),
/// Xtream Codes Api, and STB / Stalker / MAC Portal.
class IptvAddSourceDialog extends ConsumerStatefulWidget {
  final IptvSourceType initialType;
  final IptvPlaylist? existingPlaylist;

  const IptvAddSourceDialog({
    super.key,
    this.initialType = IptvSourceType.m3uUrl,
    this.existingPlaylist,
  });

  static Future<IptvPlaylist?> show(
    BuildContext context, {
    IptvSourceType initialType = IptvSourceType.m3uUrl,
    IptvPlaylist? existingPlaylist,
  }) {
    return showAdaptiveSheet<IptvPlaylist>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      maxDialogWidth: 620,
      builder: (context) => IptvAddSourceDialog(
        initialType: existingPlaylist?.sourceType ?? initialType,
        existingPlaylist: existingPlaylist,
      ),
    );
  }

  @override
  ConsumerState<IptvAddSourceDialog> createState() => _IptvAddSourceDialogState();
}

class _IptvAddSourceDialogState extends ConsumerState<IptvAddSourceDialog> {
  final _formKey = GlobalKey<FormState>();

  late IptvSourceType _sourceType;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _subtitleUrlCtrl;
  late final TextEditingController _drmLicenseCtrl;
  late final TextEditingController _epgCtrl;
  late final TextEditingController _userAgentCtrl;
  late final TextEditingController _refererCtrl;
  late final TextEditingController _cookieCtrl;
  late final TextEditingController _originCtrl;
  late final TextEditingController _authorizationCtrl;
  late final TextEditingController _extraHeadersCtrl;

  // Compact manual paste box (picked files stay in `_pickedLocalFile`, NEVER pasted into TextField)
  late final TextEditingController _localContentCtrl;
  PickedLocalPlaylistFile? _pickedLocalFile;
  bool _isPickingFile = false;

  // Xtream fields
  late final TextEditingController _xtreamHostCtrl;
  late final TextEditingController _xtreamUserCtrl;
  late final TextEditingController _xtreamPassCtrl;
  bool _obscureXtreamPassword = true;
  String _xtreamStreamFormat = 'TS';
  String _xtreamParserType = 'API Codes';
  bool _importLive = true;
  bool _importVod = true;
  bool _importSeries = true;

  // Stalker fields & live probe state
  late final TextEditingController _stalkerUrlCtrl;
  late final TextEditingController _stalkerMacCtrl;
  String? _stalkerToken;
  String? _stalkerExpiry;
  String? _stalkerTestError;
  bool _isTestingStalker = false;

  // Dropdown state
  String _drmScheme = 'none'; // none, clearkey, widevine, playready
  String _manifestType = 'auto'; // auto, mp4, hls, dash, ss
  String _keyEncoding = 'auto'; // auto, base64, hex
  String _requestType = 'download'; // download, get, post
  bool _showMoreOptions = false;

  // URL watcher & MIME inspection state
  Timer? _mimeDebounce;
  String? _probedMime;
  bool _isProbingMime = false;
  bool _showVideoLinkSwitchHint = false;
  bool _nameEditedManually = false;

  bool _isSaving = false;
  String? _errorMsg;

  bool get _isEditing => widget.existingPlaylist != null;

  @override
  void initState() {
    super.initState();
    final existing = widget.existingPlaylist;
    _sourceType = existing?.sourceType ?? widget.initialType;
    _nameEditedManually = existing != null && existing.name.trim().isNotEmpty;

    _nameCtrl = TextEditingController(text: existing?.name ?? '');
    _urlCtrl = TextEditingController(
      text: (_sourceType == IptvSourceType.m3uUrl || _sourceType == IptvSourceType.directStream)
          ? (existing?.url ?? '')
          : '',
    );
    _subtitleUrlCtrl = TextEditingController(text: existing?.subtitleUrl ?? '');
    _localContentCtrl = TextEditingController(
      text: (_sourceType == IptvSourceType.m3uFile &&
              existing != null &&
              existing.url.trim().isNotEmpty &&
              !existing.url.contains('\n'))
          ? existing.url
          : '',
    );

    String initLicense = '';
    if (existing?.drm != null) {
      final drm = existing!.drm!;
      _drmScheme = drm.type.name;
      if (drm.manifestType != null && drm.manifestType!.isNotEmpty) {
        _manifestType = drm.manifestType!;
      }
      if (drm.keyEncoding != null && drm.keyEncoding!.isNotEmpty) {
        _keyEncoding = drm.keyEncoding!;
      }
      if (drm.licenseUrl != null && drm.licenseUrl!.isNotEmpty) {
        initLicense = drm.licenseUrl!;
      } else if (drm.clearKeys != null && drm.clearKeys!.isNotEmpty) {
        initLicense = drm.clearKeys!.entries.map((e) => '${e.key}:${e.value}').join(',');
      } else if (drm.kid != null && drm.key != null) {
        initLicense = '${drm.kid}:${drm.key}';
      }
    }
    if (existing?.manifestType != null && existing!.manifestType!.isNotEmpty) {
      _manifestType = existing.manifestType!;
    }

    _drmLicenseCtrl = TextEditingController(text: initLicense);
    _epgCtrl = TextEditingController(text: existing?.epgUrl ?? '');

    final initialUa = existing != null ? (existing.userAgent ?? '') : kDefaultIptvUserAgent;
    _userAgentCtrl = TextEditingController(text: initialUa);
    _refererCtrl = TextEditingController(text: existing?.referer ?? '');
    _cookieCtrl = TextEditingController(text: existing?.cookie ?? '');
    _originCtrl = TextEditingController(text: existing?.origin ?? '');
    _authorizationCtrl = TextEditingController(text: existing?.authorization ?? '');
    _extraHeadersCtrl = TextEditingController(
      text: existing != null ? formatExtraHeadersJson(existing.headers) : '',
    );
    _requestType = existing?.requestType ?? 'download';

    _xtreamHostCtrl = TextEditingController(
      text: _sourceType == IptvSourceType.xtream ? (existing?.url ?? '') : '',
    );
    _xtreamUserCtrl = TextEditingController(text: existing?.username ?? '');
    _xtreamPassCtrl = TextEditingController(text: existing?.password ?? '');
    _xtreamStreamFormat = existing?.streamFormat ?? 'TS';
    _xtreamParserType = existing?.parserType ?? 'API Codes';
    _importLive = existing?.importLive ?? true;
    _importVod = existing?.importVod ?? true;
    _importSeries = existing?.importSeries ?? true;

    _stalkerUrlCtrl = TextEditingController(
      text: _sourceType == IptvSourceType.stalker ? (existing?.url ?? '') : '',
    );
    _stalkerMacCtrl = TextEditingController(text: existing?.macAddress ?? '');
    _stalkerToken = existing?.stalkerToken;
    _stalkerExpiry = existing?.stalkerExpiry;

    // Expand Advanced Options automatically when editing a playlist with custom EPG or headers
    if (existing != null &&
        ((existing.epgUrl?.isNotEmpty ?? false) ||
            (existing.referer?.isNotEmpty ?? false) ||
            (existing.cookie?.isNotEmpty ?? false) ||
            (existing.origin?.isNotEmpty ?? false) ||
            (existing.authorization?.isNotEmpty ?? false) ||
            existing.headers.isNotEmpty ||
            (existing.requestType != null && existing.requestType != 'download'))) {
      _showMoreOptions = true;
    }

    if (_urlCtrl.text.isNotEmpty) {
      _scheduleMimeProbe(_urlCtrl.text);
    }
  }

  @override
  void dispose() {
    _mimeDebounce?.cancel();
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    _subtitleUrlCtrl.dispose();
    _drmLicenseCtrl.dispose();
    _epgCtrl.dispose();
    _userAgentCtrl.dispose();
    _refererCtrl.dispose();
    _cookieCtrl.dispose();
    _originCtrl.dispose();
    _authorizationCtrl.dispose();
    _extraHeadersCtrl.dispose();
    _localContentCtrl.dispose();
    _xtreamHostCtrl.dispose();
    _xtreamUserCtrl.dispose();
    _xtreamPassCtrl.dispose();
    _stalkerUrlCtrl.dispose();
    _stalkerMacCtrl.dispose();
    super.dispose();
  }

  String get _dialogTitle {
    final prefix = _isEditing ? 'Edit' : '';
    switch (_sourceType) {
      case IptvSourceType.directStream:
        return _isEditing ? '$prefix Video Stream' : 'Network Video Stream';
      case IptvSourceType.m3uUrl:
        return _isEditing ? '$prefix Playlist' : 'Add New Playlist';
      case IptvSourceType.m3uFile:
        return _isEditing ? '$prefix Local Playlist' : 'Local Playlist (M3U/JSON)';
      case IptvSourceType.xtream:
        return _isEditing ? '$prefix Xtream Codes Api' : 'Xtream Codes Api';
      case IptvSourceType.stalker:
        return _isEditing ? '$prefix STB / Stalker Portal' : 'STB / Stalker / MAC Portal';
    }
  }

  void _onUrlChanged(String value) {
    final titleParam = extractTitleQueryParam(value);
    if (titleParam != null && !_nameEditedManually && _nameCtrl.text.trim() != titleParam) {
      _nameCtrl.text = titleParam;
    }

    final shouldSuggestVideo = _sourceType == IptvSourceType.m3uUrl && looksLikeDirectVideoUrl(value);
    if (shouldSuggestVideo != _showVideoLinkSwitchHint) {
      setState(() => _showVideoLinkSwitchHint = shouldSuggestVideo);
    } else {
      setState(() {});
    }

    _scheduleMimeProbe(value);
  }

  void _scheduleMimeProbe(String url) {
    _mimeDebounce?.cancel();
    final trimmed = url.trim().toLowerCase();
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      if (_probedMime != null || _isProbingMime) {
        setState(() {
          _probedMime = null;
          _isProbingMime = false;
        });
      }
      return;
    }

    setState(() {
      _isProbingMime = true;
      _probedMime = null;
    });

    _mimeDebounce = Timer(const Duration(milliseconds: 450), () async {
      final target = _urlCtrl.text.trim();
      final mime = await ref.read(iptvRepositoryProvider).probeUrlMimeType(
            target,
            headers: _buildHeaderPreview(),
          );
      if (!mounted || _urlCtrl.text.trim() != target) return;
      setState(() {
        _isProbingMime = false;
        _probedMime = mime;
      });
    });
  }

  Map<String, String> _buildHeaderPreview() {
    final map = <String, String>{
      ...parseExtraHeadersInput(_extraHeadersCtrl.text),
    };
    if (_userAgentCtrl.text.trim().isNotEmpty) {
      map['User-Agent'] = _userAgentCtrl.text.trim();
    }
    if (_refererCtrl.text.trim().isNotEmpty) {
      map['Referer'] = _refererCtrl.text.trim();
    }
    if (_cookieCtrl.text.trim().isNotEmpty) {
      map['Cookie'] = _cookieCtrl.text.trim();
    }
    if (_originCtrl.text.trim().isNotEmpty) {
      map['Origin'] = _originCtrl.text.trim();
    }
    if (_authorizationCtrl.text.trim().isNotEmpty) {
      map['Authorization'] = _authorizationCtrl.text.trim();
    }
    return map;
  }

  Future<void> _openUserAgentPicker() async {
    final chosen = await showUserAgentPickerDialog(
      context,
      currentValue: _userAgentCtrl.text,
    );
    if (!mounted || chosen == null) return;
    setState(() {
      _userAgentCtrl.text = chosen;
    });
  }

  Future<void> _openExtraHeadersEditor() async {
    final updatedJson = await showManageExtraHeadersDialog(
      context,
      initialJson: _extraHeadersCtrl.text,
    );
    if (!mounted || updatedJson == null) return;
    setState(() {
      _extraHeadersCtrl.text = updatedJson;
    });
  }

  Future<void> _browseLocalFile() async {
    setState(() {
      _isPickingFile = true;
      _errorMsg = null;
    });
    final picker = ref.read(iptvFilePickerProvider);
    try {
      PickedLocalPlaylistFile? picked;
      if (TvDeviceInfo.instance.canOpenDocument) {
        picked = await picker.pickPlaylistFile();
      } else {
        picked = await _showTvLocalFilePickerDialog();
      }
      if (!mounted) return;
      if (picked != null) {
        final stem = IptvSourceDraft.inferTitleFromFileName(picked.name);
        setState(() {
          _pickedLocalFile = picked;
          _localContentCtrl.clear();
          if (!_nameEditedManually && stem.isNotEmpty) {
            _nameCtrl.text = stem;
          }
        });
      }
    } on PlatformException catch (e) {
      if (!mounted) return;
      if (e.code == 'NO_FILE_PICKER') {
        final fallback = await _showTvLocalFilePickerDialog();
        if (!mounted) return;
        if (fallback != null) {
          final stem = IptvSourceDraft.inferTitleFromFileName(fallback.name);
          setState(() {
            _pickedLocalFile = fallback;
            _localContentCtrl.clear();
            if (!_nameEditedManually && stem.isNotEmpty) {
              _nameCtrl.text = stem;
            }
          });
        }
        return;
      }
      setState(() {
        _errorMsg = e.message ?? 'Could not read selected file.';
      });
    } finally {
      if (mounted) {
        setState(() => _isPickingFile = false);
      }
    }
  }

  Future<PickedLocalPlaylistFile?> _showTvLocalFilePickerDialog() async {
    final picker = ref.read(iptvFilePickerProvider);
    final files = await picker.scanLocalPlaylists();
    if (!mounted) return null;
    final themeMode = ref.read(activeThemeModeProvider);
    final accentColor = ref.read(activeAccentColorProvider);

    final selected = await showDialog<DiscoveredPlaylistFile>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: themeMode.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: themeMode.dividerColor),
        ),
        title: Text(
          'Local Playlists on Device',
          style: TextStyle(
            fontFamily: GoPlayType.family,
            color: themeMode.onSurfaceColor,
            fontWeight: FontWeight.w700,
            fontSize: 17,
          ),
        ),
        content: SizedBox(
          width: 460,
          child: files.isEmpty
              ? Text(
                  'No .m3u or .m3u8 files were found in Downloads or internal storage.\n\n'
                  'You can copy a playlist file to your Downloads folder or paste its M3U content directly into the text box.',
                  style: TextStyle(
                    fontFamily: GoPlayType.family,
                    color: themeMode.onSurfaceMutedColor,
                    fontSize: 13,
                    height: 1.45,
                  ),
                )
              : ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: files.length,
                    itemBuilder: (context, index) {
                      final file = files[index];
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: TvFocusable(
                          autoFocus: index == 0,
                          excludeChildFocus: true,
                          borderRadius: BorderRadius.circular(10),
                          onTap: () => Navigator.of(ctx).pop(file),
                          child: ListTile(
                            dense: true,
                            leading: Icon(
                              Icons.playlist_play_rounded,
                              color: accentColor.color,
                            ),
                            title: Text(
                              file.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: themeMode.onSurfaceColor,
                                fontWeight: FontWeight.w600,
                                fontSize: 13.5,
                              ),
                            ),
                            subtitle: Text(
                              '${file.path} • ${file.formattedSize}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: themeMode.onSurfaceMutedColor,
                                fontSize: 11,
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
        ),
        actions: [
          TvFocusable(
            autoFocus: files.isEmpty,
            borderRadius: BorderRadius.circular(10),
            onTap: () => Navigator.of(ctx).pop(null),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Text(
                'CLOSE',
                style: TextStyle(
                  color: accentColor.color,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        ],
      ),
    );

    if (selected == null) return null;
    return picker.readLocalFileByPath(selected.path, displayName: selected.name);
  }

  Future<void> _testStalkerPortal() async {
    final portal = _stalkerUrlCtrl.text.trim();
    final mac = _stalkerMacCtrl.text.trim();
    if (!portal.toLowerCase().startsWith('http://') &&
        !portal.toLowerCase().startsWith('https://')) {
      setState(() {
        _stalkerTestError = 'Enter a valid http:// or https:// Portal URL first.';
      });
      return;
    }
    if (mac.isEmpty) {
      setState(() {
        _stalkerTestError = 'Enter a MAC Address first.';
      });
      return;
    }

    setState(() {
      _isTestingStalker = true;
      _stalkerTestError = null;
    });

    final result = await ref.read(iptvRepositoryProvider).testStalkerConnection(
          portalUrl: portal,
          macAddress: mac,
          headers: _buildHeaderPreview(),
        );
    if (!mounted) return;

    setState(() {
      _isTestingStalker = false;
      _stalkerToken = result.token;
      _stalkerExpiry = result.expiry;
      _stalkerTestError = result.error;
    });
  }

  Future<void> _submit() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;

    final String targetUrl = switch (_sourceType) {
      IptvSourceType.m3uUrl || IptvSourceType.directStream => _urlCtrl.text.trim(),
      IptvSourceType.xtream => _xtreamHostCtrl.text.trim(),
      IptvSourceType.stalker => _stalkerUrlCtrl.text.trim(),
      IptvSourceType.m3uFile => '',
    };

    String? localFilePath;
    String? rawLocalContent;
    String? localFileName;
    if (_sourceType == IptvSourceType.m3uFile) {
      if (_pickedLocalFile != null) {
        localFilePath = _pickedLocalFile!.path;
        rawLocalContent = _pickedLocalFile!.content;
        localFileName = _pickedLocalFile!.name;
      } else {
        final manual = _localContentCtrl.text.trim();
        if (manual.isNotEmpty) {
          if (!manual.contains('\n') &&
              (manual.startsWith('/') ||
                  manual.startsWith('file://') ||
                  RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(manual))) {
            localFilePath = manual;
          } else {
            rawLocalContent = manual;
          }
        }
      }
    }

    final compiled = IptvSourceDraft.compile(
      IptvSourceDraftInput(
        sourceType: _sourceType,
        name: _nameCtrl.text,
        url: targetUrl,
        username: _xtreamUserCtrl.text,
        password: _xtreamPassCtrl.text,
        macAddress: _stalkerMacCtrl.text,
        epgUrl: _epgCtrl.text,
        userAgent: _userAgentCtrl.text,
        referer: _refererCtrl.text,
        cookie: _cookieCtrl.text,
        origin: _originCtrl.text,
        authorization: _authorizationCtrl.text,
        subtitleUrl: _subtitleUrlCtrl.text,
        manifestType: _manifestType,
        drmScheme: _drmScheme,
        drmLicenseKey: _drmLicenseCtrl.text,
        drmKeyEncoding: _keyEncoding,
        requestType: _requestType,
        streamFormat: _xtreamStreamFormat,
        parserType: _xtreamParserType,
        importLive: _importLive,
        importVod: _importVod,
        importSeries: _importSeries,
        hideAllCategory: widget.existingPlaylist?.hideAllCategory ?? false,
        extraHeaders: parseExtraHeadersInput(_extraHeadersCtrl.text),
        localFileName: localFileName,
        localFilePath: localFilePath,
        rawLocalContent: rawLocalContent,
        stalkerToken: _stalkerToken,
        stalkerExpiry: _stalkerExpiry,
      ),
      existing: widget.existingPlaylist,
    );

    if (!compiled.isValid) {
      setState(() => _errorMsg = compiled.validationError);
      return;
    }

    setState(() {
      _isSaving = true;
      _errorMsg = null;
    });

    try {
      final notifier = ref.read(iptvPlaylistsProvider.notifier);
      final saved = _isEditing
          ? await notifier.updatePlaylist(
              compiled.playlist!,
              resync: compiled.requiresResync,
              rawLocalContent: compiled.rawLocalContent,
            )
          : await notifier.addPlaylist(
              compiled.playlist!,
              rawLocalContent: compiled.rawLocalContent,
            );

      if (mounted) {
        Navigator.of(context).pop(saved);
      }
    } catch (e) {
      if (!mounted) return;
      final cleaned = e
          .toString()
          .replaceFirst(RegExp(r'^(Bad state|Exception|FormatException):\s*'), '')
          .trim();
      setState(() {
        _errorMsg = cleaned.isEmpty ? 'Failed to save source.' : cleaned;
        _isSaving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final sheetBg =
        Theme.of(context).bottomNavigationBarTheme.backgroundColor ??
            themeMode.bottomNavColor;
    final viewInsetsBottom = MediaQuery.viewInsetsOf(context).bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: viewInsetsBottom),
      child: Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.88,
        ),
        decoration: BoxDecoration(
          color: sheetBg,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Drag handle matching Add New & Guide sheets
            Center(
              child: Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(top: 10, bottom: 4),
                decoration: BoxDecoration(
                  color: themeMode.dividerColor,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            _buildHeader(themeMode),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 6, 20, 14),
                child: Form(
                  key: _formKey,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_errorMsg != null) ...[
                        _buildErrorBanner(_errorMsg!),
                        const SizedBox(height: 12),
                      ],
                      if (_sourceType == IptvSourceType.directStream) _buildVideoLinkForm(),
                      if (_sourceType == IptvSourceType.m3uUrl) _buildPlaylistLinkForm(),
                      if (_sourceType == IptvSourceType.m3uFile) _buildLocalPlaylistForm(),
                      if (_sourceType == IptvSourceType.xtream) _buildXtreamForm(),
                      if (_sourceType == IptvSourceType.stalker) _buildStalkerForm(),
                    ],
                  ),
                ),
              ),
            ),
            _buildFooter(themeMode, accentColor),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(AppThemeMode themeMode) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 12, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              _dialogTitle,
              style: GoPlayType.title.copyWith(
                color: themeMode.onSurfaceColor,
                fontSize: 18,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          IconButton(
            onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
            icon: Icon(Icons.close_rounded, color: themeMode.onSurfaceMutedColor),
            tooltip: 'Close',
          ),
        ],
      ),
    );
  }

  Widget _buildErrorBanner(String message) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: GoPlayTheme.error.withAlpha(26),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: GoPlayTheme.error.withAlpha(110)),
      ),
      child: Text(
        message,
        style: const TextStyle(color: GoPlayTheme.error, fontSize: 12.5),
      ),
    );
  }

  Widget _buildVideoLinkForm() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildField(
          controller: _nameCtrl,
          label: 'Enter video name',
          hint: 'Auto-detected if left empty',
          onChanged: (_) => _nameEditedManually = true,
        ),
        const SizedBox(height: 14),
        _buildField(
          controller: _urlCtrl,
          label: 'Media Stream URL',
          hint: 'https://example.com/stream.mpd or .m3u8',
          helper:
              'File video: MP4, MOV, MKV, AVI, 3GP, WebM. Streaming: M3U8, MPD, TS. Protocol: http, https, udp, rtsp, rtmp, ws, srt, ftp',
          keyboardType: TextInputType.url,
          onChanged: _onUrlChanged,
          validator: (v) {
            final t = v?.trim() ?? '';
            if (t.isEmpty) return 'Enter a stream URL';
            if (!isSupportedIptvScheme(t)) {
              return 'Start with http://, https://, rtsp://, udp://, rtmp://, ws://, srt://, or ftp://';
            }
            return null;
          },
        ),
        _buildMimeHelperRow(),
        const SizedBox(height: 14),
        _buildField(
          controller: _drmLicenseCtrl,
          label: 'DRM License (optional)',
          hint: 'kid:key, JSON, or https://license...',
          helper:
              'Supported formats: TEXT, kid:key, JSON, HTTP, and HTTPS. If you wish to use more than one kid:key pair, separate each pair with a comma (,). Example: kid1:key1,kid2:key2,kid3:key3.',
          maxLines: 3,
          minLines: 1,
          onChanged: (val) {
            final t = val.trim();
            if (_drmScheme == 'none' &&
                t.isNotEmpty &&
                (t.contains(':') && !t.startsWith('http') || t.startsWith('{'))) {
              setState(() => _drmScheme = 'clearkey');
            }
          },
        ),
        const SizedBox(height: 14),
        _buildDropdown<String>(
          label: 'DRM Scheme (optional)',
          value: _drmScheme,
          helper: 'It must match the type of DRM that has been inserted',
          items: kIptvDrmSchemeOptions
              .map((o) => DropdownMenuItem(value: o.value, child: Text(o.label)))
              .toList(),
          onChanged: (v) => setState(() => _drmScheme = v ?? 'none'),
        ),
        const SizedBox(height: 14),
        _buildDropdown<String>(
          label: 'Manifest type (optional)',
          value: _manifestType,
          helper:
              'Sometimes certain videos require a specific manifest type, leave this empty if you are not sure',
          items: kIptvManifestOptions
              .map((o) => DropdownMenuItem(value: o.value, child: Text(o.label)))
              .toList(),
          onChanged: (v) => setState(() => _manifestType = v ?? 'auto'),
        ),
        const SizedBox(height: 14),
        _buildDropdown<String>(
          label: 'DRM Key Encoding (Optional)',
          value: _keyEncoding,
          helper: 'Select the encoding type for the DRM key. If unsure, leave it empty.',
          items: kIptvKeyEncodingOptions
              .map((o) => DropdownMenuItem(value: o.value, child: Text(o.label)))
              .toList(),
          onChanged: (v) => setState(() => _keyEncoding = v ?? 'auto'),
        ),
        const SizedBox(height: 14),
        _buildField(
          controller: _subtitleUrlCtrl,
          label: 'Subtitle URL (optional)',
          hint: 'https://example.com/subtitles.vtt or .srt',
          keyboardType: TextInputType.url,
        ),
        const SizedBox(height: 12),
        _buildMoreOptionsAccordion(includeDrmFallback: false),
      ],
    );
  }

  Widget _buildPlaylistLinkForm() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildField(
          controller: _nameCtrl,
          label: 'Playlist Name',
          hint: 'Auto-detected from URL or ?title= if empty',
          onChanged: (_) => _nameEditedManually = true,
        ),
        const SizedBox(height: 14),
        _buildField(
          controller: _urlCtrl,
          label: 'Playlist URL',
          hint: 'https://example.com/playlist.m3u8',
          helper: 'Supports .m3u, .m3u8, and .json links (http, https)',
          keyboardType: TextInputType.url,
          onChanged: _onUrlChanged,
          validator: (v) {
            final t = v?.trim() ?? '';
            if (t.isEmpty) return 'Enter a playlist URL';
            final lower = t.toLowerCase();
            if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
              return 'Start with http:// or https://';
            }
            return null;
          },
        ),
        _buildMimeHelperRow(),
        if (_showVideoLinkSwitchHint) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: ref.watch(activeAccentColorProvider).color.withAlpha(22),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: ref.watch(activeAccentColorProvider).color.withAlpha(90)),
            ),
            child: Row(
              children: [
                Icon(Icons.movie_filter_rounded, size: 18, color: ref.watch(activeAccentColorProvider).color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'This looks like a direct video URL — switch to Video Link?',
                    style: TextStyle(
                      color: ref.watch(activeThemeModeProvider).onSurfaceColor,
                      fontSize: 12,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () {
                    setState(() {
                      _sourceType = IptvSourceType.directStream;
                      _showVideoLinkSwitchHint = false;
                    });
                  },
                  child: Text(
                    'SWITCH',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: ref.watch(activeAccentColorProvider).color,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        _buildUserAgentField(),
        const SizedBox(height: 12),
        _buildMoreOptionsAccordion(
          includeUserAgent: false,
          includeEpgUrl: true,
          includeDrmFallback: true,
        ),
      ],
    );
  }

  Widget _buildLocalPlaylistForm() {
    final picked = _pickedLocalFile;
    final hasExistingCached =
        _isEditing && (widget.existingPlaylist?.effectiveChannelCount ?? 0) > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OutlinedButton.icon(
          onPressed: (_isSaving || _isPickingFile) ? null : _browseLocalFile,
          icon: _isPickingFile
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.folder_open_rounded, size: 19),
          label: Text(
            _isPickingFile ? 'OPENING FILE PICKER...' : 'BROWSE DEVICE FILE (.M3U / .JSON)',
            style: const TextStyle(fontWeight: FontWeight.w700, letterSpacing: 0.3),
          ),
          style: OutlinedButton.styleFrom(
            foregroundColor: ref.watch(activeAccentColorProvider).color,
            backgroundColor: ref.watch(activeAccentColorProvider).color.withAlpha(18),
            side: BorderSide(color: ref.watch(activeAccentColorProvider).color.withAlpha(90)),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        ),
        if (picked != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: GoPlayTheme.success.withAlpha(24),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: GoPlayTheme.success.withAlpha(80)),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.check_circle_outline_rounded,
                  size: 18,
                  color: GoPlayTheme.success,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        picked.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: GoPlayTheme.success,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        '${picked.formattedSize} • ${picked.lineCount} lines • parsed off main thread',
                        style: TextStyle(
                          color: ref.watch(activeThemeModeProvider).onSurfaceMutedColor,
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Clear selected file',
                  icon: Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: ref.watch(activeThemeModeProvider).onSurfaceMutedColor,
                  ),
                  onPressed: () => setState(() => _pickedLocalFile = null),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        _buildField(
          controller: _nameCtrl,
          label: 'Playlist Name',
          hint: 'e.g. Local Channels',
          onChanged: (_) => _nameEditedManually = true,
        ),
        if (picked == null) ...[
          const SizedBox(height: 14),
          _buildField(
            controller: _localContentCtrl,
            label: 'Or Paste M3U / JSON Text or File Path',
            hint: '#EXTM3U\n#EXTINF:-1,Channel Name\nhttps://...\nOR /storage/emulated/0/Download/list.m3u',
            helper: hasExistingCached
                ? 'Leave empty to keep existing ${widget.existingPlaylist!.effectiveChannelCount} cached channels.'
                : 'Use Browse above for large files, or paste compact M3U/JSON text here.',
            maxLines: 5,
            minLines: 3,
            validator: (v) {
              if (_pickedLocalFile != null || hasExistingCached) return null;
              if (v == null || v.trim().isEmpty) {
                return 'Pick a local file or paste M3U / JSON content';
              }
              return null;
            },
          ),
        ],
        const SizedBox(height: 12),
        _buildMoreOptionsAccordion(
          includeEpgUrl: true,
          includeDrmFallback: true,
        ),
      ],
    );
  }

  Widget _buildXtreamForm() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildField(
          controller: _nameCtrl,
          label: 'Playlist Name',
          hint: 'Auto-detected from Host if empty',
          onChanged: (_) => _nameEditedManually = true,
        ),
        const SizedBox(height: 14),
        _buildField(
          controller: _xtreamHostCtrl,
          label: 'Host URL',
          hint: 'http://provider.example.com:8080',
          keyboardType: TextInputType.url,
          validator: (v) {
            final t = v?.trim() ?? '';
            if (t.isEmpty) return 'Enter Xtream host URL';
            if (!t.startsWith('http://') && !t.startsWith('https://')) {
              return 'Host must start with http:// or https://';
            }
            return null;
          },
        ),
        const SizedBox(height: 14),
        _buildField(
          controller: _xtreamUserCtrl,
          label: 'Username',
          hint: 'username',
          validator: (v) => (v == null || v.trim().isEmpty) ? 'Enter username' : null,
        ),
        const SizedBox(height: 14),
        TextFormField(
          controller: _xtreamPassCtrl,
          obscureText: _obscureXtreamPassword,
          style: const TextStyle(color: Colors.white, fontSize: 14),
          decoration: _inputDecoration(
            label: 'Password',
            hint: 'password',
            suffixIcon: IconButton(
              icon: Icon(
                _obscureXtreamPassword ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                size: 18,
                color: Colors.white54,
              ),
              tooltip: _obscureXtreamPassword ? 'Show Password' : 'Hide Password',
              onPressed: () => setState(() => _obscureXtreamPassword = !_obscureXtreamPassword),
            ),
          ),
          validator: (v) => (v == null || v.trim().isEmpty) ? 'Enter password' : null,
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: _buildDropdown<String>(
                label: 'Stream Format',
                value: _xtreamStreamFormat,
                items: kIptvXtreamStreamFormats
                    .map((f) => DropdownMenuItem(value: f, child: Text(f)))
                    .toList(),
                onChanged: (v) => setState(() => _xtreamStreamFormat = v ?? 'TS'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _buildDropdown<String>(
                label: 'Parser Type',
                value: _xtreamParserType,
                items: kIptvXtreamParserTypes
                    .map((p) => DropdownMenuItem(value: p, child: Text(p)))
                    .toList(),
                onChanged: (v) => setState(() => _xtreamParserType = v ?? 'API Codes'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Container(
          decoration: BoxDecoration(
            color: Colors.white.withAlpha(6),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white.withAlpha(18)),
          ),
          child: Column(
            children: [
              SwitchListTile.adaptive(
                value: _importLive,
                onChanged: (v) => setState(() => _importLive = v),
                title: const Text(
                  'Import live channel',
                  style: TextStyle(color: Colors.white, fontSize: 13.5),
                ),
                dense: true,
                activeThumbColor: ref.watch(activeAccentColorProvider).color,
              ),
              Divider(height: 1, color: Colors.white.withAlpha(14)),
              SwitchListTile.adaptive(
                value: _importVod,
                onChanged: (v) => setState(() => _importVod = v),
                title: const Text(
                  'Import VODs',
                  style: TextStyle(color: Colors.white, fontSize: 13.5),
                ),
                dense: true,
                activeThumbColor: ref.watch(activeAccentColorProvider).color,
              ),
              Divider(height: 1, color: Colors.white.withAlpha(14)),
              SwitchListTile.adaptive(
                value: _importSeries,
                onChanged: (v) => setState(() => _importSeries = v),
                title: const Text(
                  'Import series',
                  style: TextStyle(color: Colors.white, fontSize: 13.5),
                ),
                dense: true,
                activeThumbColor: ref.watch(activeAccentColorProvider).color,
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _buildMoreOptionsAccordion(includeDrmFallback: false),
      ],
    );
  }

  Widget _buildStalkerForm() {
    final portalPreview =
        _stalkerUrlCtrl.text.trim().isEmpty ? '—' : _stalkerUrlCtrl.text.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildField(
          controller: _nameCtrl,
          label: 'Playlist Name',
          hint: 'Auto-detected from Portal if empty',
          onChanged: (_) => _nameEditedManually = true,
        ),
        const SizedBox(height: 14),
        _buildField(
          controller: _stalkerUrlCtrl,
          label: 'Server Address / Portal URL',
          hint: 'http://portal.example.com/c/',
          keyboardType: TextInputType.url,
          onChanged: (_) => setState(() {}),
          validator: (v) {
            final t = v?.trim() ?? '';
            if (t.isEmpty) return 'Enter Stalker portal URL';
            if (!t.startsWith('http://') && !t.startsWith('https://')) {
              return 'Portal URL must start with http:// or https://';
            }
            return null;
          },
        ),
        const SizedBox(height: 14),
        _buildField(
          controller: _stalkerMacCtrl,
          label: 'MAC Address',
          hint: '00:1A:79:XX:XX:XX',
          helper: 'Standard MAG STB hardware MAC address associated with this portal.',
          validator: (v) => (v == null || v.trim().isEmpty) ? 'Enter a valid MAC address' : null,
        ),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: ref.watch(activeThemeModeProvider).cardColor,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: ref.watch(activeThemeModeProvider).dividerColor),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.router_rounded, size: 16, color: ref.watch(activeAccentColorProvider).color),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'Portal Status',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: (_isSaving || _isTestingStalker) ? null : _testStalkerPortal,
                    icon: _isTestingStalker
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.wifi_tethering_rounded, size: 16),
                    label: Text(_isTestingStalker ? 'TESTING...' : 'TEST CONNECTION'),
                    style: TextButton.styleFrom(
                      foregroundColor: ref.watch(activeAccentColorProvider).color,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              _buildStatusRow('TOKEN', _stalkerToken ?? 'Not tested'),
              const SizedBox(height: 4),
              _buildStatusRow('EXPIRED', _stalkerExpiry ?? '—'),
              const SizedBox(height: 4),
              _buildStatusRow('MAC PORTAL', portalPreview),
              if (_stalkerTestError != null) ...[
                const SizedBox(height: 6),
                Text(
                  _stalkerTestError!,
                  style: const TextStyle(color: GoPlayTheme.error, fontSize: 11.5),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildStatusRow(String label, String value) {
    final themeMode = ref.watch(activeThemeModeProvider);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 92,
          child: Text(
            '$label:',
            style: TextStyle(
              color: themeMode.onSurfaceMutedColor,
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: themeMode.onSurfaceColor, fontSize: 12),
          ),
        ),
      ],
    );
  }

  Widget _buildMimeHelperRow() {
    if (!_isProbingMime && (_probedMime == null || _probedMime!.isEmpty)) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 6, left: 4),
      child: Row(
        children: [
          if (_isProbingMime)
            const Padding(
              padding: EdgeInsets.only(right: 6),
              child: SizedBox(
                width: 11,
                height: 11,
                child: CircularProgressIndicator(strokeWidth: 1.8),
              ),
            ),
          Expanded(
            child: Text(
              '> Mime Type: ${_isProbingMime ? 'Loading...' : _probedMime}',
              style: TextStyle(
                color: ref.watch(activeAccentColorProvider).color,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUserAgentField() {
    final themeMode = ref.watch(activeThemeModeProvider);
    return TextFormField(
      controller: _userAgentCtrl,
      style: TextStyle(color: themeMode.onSurfaceColor, fontSize: 13.5),
      onChanged: (_) => setState(() {}),
      decoration: _inputDecoration(
        label: 'User-Agent',
        hint: 'Custom browser or player User-Agent',
        suffixIcon: IconButton(
          icon: Icon(Icons.add_circle_outline_rounded, size: 19, color: ref.watch(activeAccentColorProvider).color),
          tooltip: 'Choose User-Agent Preset',
          onPressed: _openUserAgentPicker,
          constraints: const BoxConstraints.tightFor(width: 34, height: 34),
          padding: EdgeInsets.zero,
        ),
      ),
    );
  }

  Widget _buildExtraHeaderField() {
    final themeMode = ref.watch(activeThemeModeProvider);
    return TextFormField(
      controller: _extraHeadersCtrl,
      maxLines: 3,
      minLines: 1,
      style: TextStyle(color: themeMode.onSurfaceColor, fontSize: 13.5),
      onChanged: (_) => setState(() {}),
      decoration: _inputDecoration(
        label: 'Extra Header (optional)',
        hint: '{"X-Api-Key": "value"} or Header: Value',
        suffixIcon: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              icon: Icon(Icons.add_circle_outline_rounded, size: 19, color: ref.watch(activeAccentColorProvider).color),
              tooltip: 'Manage Extra Headers',
              onPressed: _openExtraHeadersEditor,
              constraints: const BoxConstraints.tightFor(width: 34, height: 34),
              padding: EdgeInsets.zero,
            ),
            if (_extraHeadersCtrl.text.isNotEmpty)
              IconButton(
                icon: Icon(Icons.close_rounded, size: 18, color: themeMode.onSurfaceMutedColor),
                tooltip: 'Clear Extra Headers',
                onPressed: () => setState(() => _extraHeadersCtrl.clear()),
                constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                padding: EdgeInsets.zero,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildMoreOptionsAccordion({
    bool includeUserAgent = true,
    bool includeEpgUrl = false,
    required bool includeDrmFallback,
  }) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() => _showMoreOptions = !_showMoreOptions),
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            child: Row(
              children: [
                Icon(
                  Icons.tune_rounded,
                  size: 17,
                  color: _showMoreOptions ? accentColor.color : themeMode.onSurfaceMutedColor,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _showMoreOptions ? 'Hide Advanced Options' : 'Advanced Options',
                    style: TextStyle(
                      color: _showMoreOptions ? accentColor.color : themeMode.onSurfaceColor,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Icon(
                  _showMoreOptions ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                  color: themeMode.onSurfaceMutedColor,
                ),
              ],
            ),
          ),
        ),
        if (_showMoreOptions) ...[
          const SizedBox(height: 8),
          if (includeEpgUrl) ...[
            _buildField(
              controller: _epgCtrl,
              label: 'EPG URL (optional)',
              hint: 'https://example.com/guide.xml',
              helper: "Auto-detected from the playlist's url-tvg tag if left blank.",
              keyboardType: TextInputType.url,
            ),
            const SizedBox(height: 12),
          ],
          if (_sourceType == IptvSourceType.m3uUrl) ...[
            _buildDropdown<String>(
              label: 'Request Type',
              value: _requestType,
              items: kIptvRequestTypes
                  .map((r) => DropdownMenuItem(value: r, child: Text(r.toUpperCase())))
                  .toList(),
              onChanged: (v) => setState(() => _requestType = v ?? 'download'),
            ),
            const SizedBox(height: 12),
          ],
          if (includeUserAgent) ...[
            _buildUserAgentField(),
            const SizedBox(height: 12),
          ],
          _buildField(
            controller: _refererCtrl,
            label: 'Referer (optional)',
            hint: 'https://player-origin.example.com/',
          ),
          const SizedBox(height: 12),
          _buildField(
            controller: _originCtrl,
            label: 'Origin (optional)',
            hint: 'https://player-origin.example.com',
          ),
          const SizedBox(height: 12),
          _buildField(
            controller: _authorizationCtrl,
            label: 'Authorization (optional)',
            hint: 'Bearer <access_token>',
          ),
          const SizedBox(height: 12),
          _buildField(
            controller: _cookieCtrl,
            label: 'Cookie (optional)',
            hint: 'session=...; Edge-Cache-Cookie=...',
          ),
          const SizedBox(height: 12),
          _buildExtraHeaderField(),
          if (includeDrmFallback) ...[
            const SizedBox(height: 14),
            const Text(
              'Default DRM Fallback (optional)',
              style: TextStyle(
                color: Colors.white70,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            _buildDropdown<String>(
              label: 'DRM Scheme (optional)',
              value: _drmScheme,
              items: kIptvDrmSchemeOptions
                  .map((o) => DropdownMenuItem(value: o.value, child: Text(o.label)))
                  .toList(),
              onChanged: (v) => setState(() => _drmScheme = v ?? 'none'),
            ),
            if (_drmScheme != 'none') ...[
              const SizedBox(height: 10),
              _buildField(
                controller: _drmLicenseCtrl,
                label: 'Default DRM License',
                hint: 'kid:key or https://license.example.com/',
              ),
            ],
            const SizedBox(height: 10),
            _buildDropdown<String>(
              label: 'Manifest type (optional)',
              value: _manifestType,
              items: kIptvManifestOptions
                  .map((o) => DropdownMenuItem(value: o.value, child: Text(o.label)))
                  .toList(),
              onChanged: (v) => setState(() => _manifestType = v ?? 'auto'),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildFooter(AppThemeMode themeMode, AppAccentColor accentColor) {
    final bottomPadding = MediaQuery.viewInsetsOf(context).bottom > 0
        ? 0.0
        : MediaQuery.paddingOf(context).bottom;

    return Container(
      padding: EdgeInsets.fromLTRB(20, 12, 20, 16 + bottomPadding),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: themeMode.dividerColor)),
      ),
      child: Row(
        children: [
          Expanded(
            child: OutlinedButton(
              onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
              style: OutlinedButton.styleFrom(
                foregroundColor: themeMode.onSurfaceMutedColor,
                side: BorderSide(color: themeMode.dividerColor),
                padding: const EdgeInsets.symmetric(vertical: 13),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              child: const Text('CANCEL', style: TextStyle(fontWeight: FontWeight.w700)),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: FilledButton(
              onPressed: _isSaving ? null : _submit,
              style: FilledButton.styleFrom(
                backgroundColor: accentColor.color,
                foregroundColor: accentColor.onAccentColor,
                padding: const EdgeInsets.symmetric(vertical: 13),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              child: _isSaving
                  ? SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: accentColor.onAccentColor),
                    )
                  : Text(
                      _isEditing ? 'SAVE' : 'ADD PLAYLIST',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildField({
    required TextEditingController controller,
    required String label,
    String? hint,
    String? helper,
    TextInputType? keyboardType,
    int maxLines = 1,
    int? minLines,
    ValueChanged<String>? onChanged,
    String? Function(String?)? validator,
  }) {
    return TextFormField(
      controller: controller,
      keyboardType: keyboardType,
      maxLines: maxLines,
      minLines: minLines,
      onChanged: (val) {
        if (onChanged != null) {
          onChanged(val);
        } else {
          setState(() {});
        }
      },
      validator: validator,
      style: TextStyle(color: ref.watch(activeThemeModeProvider).onSurfaceColor, fontSize: 13.5),
      decoration: _inputDecoration(
        label: label,
        hint: hint,
        helper: helper,
        suffixIcon: controller.text.isNotEmpty
            ? IconButton(
                icon: Icon(
                  Icons.close_rounded,
                  size: 17,
                  color: ref.watch(activeThemeModeProvider).onSurfaceMutedColor,
                ),
                tooltip: 'Clear $label',
                onPressed: () {
                  controller.clear();
                  if (onChanged != null) {
                    onChanged('');
                  } else {
                    setState(() {});
                  }
                },
              )
            : null,
      ),
    );
  }

  Widget _buildDropdown<T>({
    required String label,
    required T value,
    required List<DropdownMenuItem<T>> items,
    required ValueChanged<T?> onChanged,
    String? helper,
  }) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final sheetBg =
        Theme.of(context).bottomNavigationBarTheme.backgroundColor ??
            themeMode.bottomNavColor;

    return DropdownButtonFormField<T>(
      key: ValueKey('${label}_$value'),
      initialValue: value,
      items: items,
      onChanged: onChanged,
      isExpanded: true,
      dropdownColor: sheetBg,
      style: TextStyle(color: themeMode.onSurfaceColor, fontSize: 13.5),
      decoration: _inputDecoration(label: label, helper: helper),
    );
  }

  InputDecoration _inputDecoration({
    required String label,
    String? hint,
    String? helper,
    Widget? suffixIcon,
  }) {
    final themeMode = ref.watch(activeThemeModeProvider);
    final accentColor = ref.watch(activeAccentColorProvider);
    final sheetBg =
        Theme.of(context).bottomNavigationBarTheme.backgroundColor ??
            themeMode.bottomNavColor;
    final recessedBg = Color.lerp(
      sheetBg,
      Colors.black,
      themeMode.isDark ? 0.38 : 0.04,
    )!;

    return InputDecoration(
      labelText: label,
      hintText: hint,
      helperText: helper,
      helperMaxLines: 4,
      helperStyle: TextStyle(color: themeMode.onSurfaceMutedColor, fontSize: 11.5),
      labelStyle: TextStyle(color: themeMode.onSurfaceMutedColor, fontSize: 13.5),
      hintStyle: TextStyle(color: themeMode.onSurfaceMutedColor.withAlpha(120), fontSize: 13),
      suffixIcon: suffixIcon,
      filled: true,
      fillColor: recessedBg,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: themeMode.dividerColor),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: themeMode.dividerColor),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: accentColor.color, width: 1.5),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: GoPlayTheme.error),
      ),
    );
  }
}
