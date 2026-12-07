# 1. Local IPTV Playlist Hub (`/iptv`)

GoPlay is designed as an event-first, operator-curated streaming app serving static metadata from Cloudflare R2 with zero video hosting cost. To satisfy user demand for custom IPTV playback without compromising the core product principles, we decided to introduce a self-contained, user-managed IPTV Hub under the `/iptv` route.

## Context and Decision

Users require playback of arbitrary M3U playlists, Xtream Codes accounts, Stalker/MAC portals, and direct DRM-protected streams. We considered merging external channels directly into the curated home catalog, but rejected this because it would pollute curated event-first schedules and violate GoPlay's verified metadata guarantees.

Instead, the `/iptv` screen operates as an isolated on-device client:
- Dedicated Hive storage is split into two boxes: an eager metadata box (`iptv_playlists`) storing lightweight `IPTV Playlist` metadata, persisted custom order, IPTV preferences, view configs, IPTV Bookmarks, and EPG Sources; and a lazy Channel box (`iptv_playlist_channels`) decoded per playlist on a background isolate with an in-memory LRU cache.
- IPTV data never writes into curated `settingsBox`, `favoritesBox`, or Home `watchHistoryProvider`, and does not touch or alter the Cloudflare R2 / Supabase sync pipeline.
- Playback routes directly into GoPlay's high-performance `PlayerScreen` and `ChannelVideoPlayer` through the shared `PlaybackSessionCoordinator` seam, reusing the existing playback state machine, DRM engine (ClearKey, Widevine, PlayReady), gestures, and PiP capabilities with bounded adjacent Channel scope.
