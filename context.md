# GoPlay — Supabase, M3U Categories & Trending Channels Architecture Context

This document describes the backend schema, M3U category sync, catalog merging, and dynamic trending pipeline used by GoPlay Android, so an Android TV app can share the exact same Supabase database and behavior.

---

## 1. Supabase Database & RPCs

### Key Tables
- **`app_settings` (`id = 1`)**:
  - `channels_version` (int): Incremented when categories or DB channels change.
  - `events_version` (int): Incremented when live sports events change.
  - `ui_config_version` (int) & `ui_config` (jsonb): Remote UI/feature flags (`home_screen.show_trending_section`, `home_screen.section_order`, `channels_tab.show_trending_tab`, etc.).
- **`categories`**:
  - `id` (text), `name` (text), `sort_order` (int), `active` (bool), `icon_url` (text)
  - `type` (text): `'m3u'` for direct M3U-backed categories, `'custom'` for DB/PlayZ categories.
  - `m3u_url` (text): Direct M3U/M3U8 playlist URL when `type = 'm3u'`.
  - `playz_endpoint` (text, nullable): Optional direct endpoint for custom categories.
- **`channels`** & **`stream_servers`**:
  - Standard DB channels (`id`, `name`, `logo`, `category`, `is_live`, `is_trending`, `stream_url`, `headers`, `drm`, `sort_order`, etc.) used by non-M3U categories and legacy/fallback lookups.
- **`channel_playback_events`**:
  - `channel_id` (text), `device_id` (text), `hour_bucket` (timestamptz, truncated to UTC hour), `channel_name` (text), `category_id` (text).
  - Unique constraint on `(channel_id, device_id, hour_bucket)`.

### RPCs
1. **`record_channel_playback(p_channel_id text, p_device_id text, p_channel_name text, p_category_id text)`**
   - Skips temporary live event streams (`p_channel_id LIKE 'live_%'`).
   - Inserts into `channel_playback_events` with `hour_bucket = date_trunc('hour', NOW() AT TIME ZONE 'UTC')` and `ON CONFLICT DO NOTHING` (1 verified play per device per channel per UTC hour).
2. **`get_trending_channels(p_limit int)`**
   - Aggregates `COUNT(DISTINCT device_id)` per `channel_id` over the last **48 hours** (`hour_bucket >= NOW() - INTERVAL '48 hours'`), excluding `live_%`.
   - Returns up to `p_limit` (default `20`) rows:
     1. **Admin-pinned** channels (`is_trending = true`), ordered by `sort_order ASC`.
     2. **Dynamic top-played** channels (combining `public.channels` and M3U-only rows from `channel_playback_events`), ordered by `play_count DESC, sort_order ASC`.

---

## 2. Category M3U Sync & Local Catalog Merging

### Syncing M3U Categories
1. Fetch `app_settings` versions (`getSyncVersions()`).
2. When `channels_version` changes (or local cache is empty), fetch `categories` and `channels` from Supabase.
3. For every active category with a non-empty `m3u_url`:
   - Fetch the M3U URL directly using conditional HTTP headers (`If-None-Match` / `If-Modified-Since`).
   - On `304 Not Modified`, update `lastSyncedAt` and skip parsing.
   - On `200 OK`, compare a fast content hash; if changed, parse the M3U/JSON playlist in the background.
4. **Parsing & Deterministic IDs** (`parseCategoryM3uContent`):
   - Assigns every entry's `category` to `category.id`.
   - Groups entries with the same normalized display name into a single `Channel` with multiple `StreamServer` entries (`Server 1`, `Server 2`, ...).
   - Generates deterministic IDs: `m3u_<sanitized_categoryId>_<sanitized_tvgId_or_name>`.

### Merging DB + M3U Channels
In `mergeDbAndCategoryM3uChannels`:
1. Collect all active categories that have an `m3u_url`.
2. Exclude any DB channel from `public.channels` whose `category` matches one of those M3U-backed categories (case-insensitive by `id` or `name`).
3. Append the locally cached M3U channels for each active M3U category, deduplicating by `channel.id`.
4. Filter to `ch.isLive == true` and active categories (`category.active == true`).

---

## 3. Trending Channels: Tracking & Client Resolution

### Recording Playback
- When a user starts watching a channel, wait **4 seconds** before recording verified playback.
- Call `record_channel_playback` with:
  - `p_channel_id`: `channel.id` (e.g. `m3u_bangla_44` or DB `id`)
  - `p_device_id`: persistent device UUID
  - `p_channel_name`: `channel.name` (important for M3U channels not in `public.channels`)
  - `p_category_id`: `channel.category` (category `id`, e.g. `bangla`)

### Resolving Trending Channels on the Client
Because M3U-backed categories replace DB channel IDs (e.g. `somoy_tv`) with M3U IDs (e.g. `m3u_bangla_44`), **do not** match `get_trending_channels` results by `id` alone. Resolve each live item from `get_trending_channels(limit: 20)` against the active local `liveCatalog` in this order:
1. **Exact `id` match** (`byId[remote.id]`).
2. **`(category, normalizedName)` match**: normalize `name` (strip leading ordinals like `0. `, strip quality suffixes like `HD`/`FHD`/`SD`/`1080p`, lowercase alphanumeric only) and match within the same `category`. This keeps same-named channels in different categories (e.g. `Somoy TV` in `bangla` vs `toffee`) distinct.
3. **`normalizedName` fallback**: if `category` is null/empty on the remote row, match by normalized name across `liveCatalog`.
4. **Deduplicate** by resolved local `channel.id` while preserving the remote ranking order.
5. **Fallback**: if remote fails, returns empty, or resolves to 0 local channels, fall back to `liveCatalog.where((ch) => ch.isTrending && ch.isLive)`.
