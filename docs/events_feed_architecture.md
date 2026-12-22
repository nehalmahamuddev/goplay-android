# Events Feed Architecture (`event.json` + Embedded Streams)

> Implemented in the Flutter app. The Supabase + Admin Dashboard redesign section below is planned for a future phase.

## 1. Architecture Overview

```mermaid
flowchart LR
    subgraph Remote["Remote Sources"]
        GH["GitHub raw event.json<br/>(updated every 5m, 181 KB,<br/>ETag + max-age=300)"]
        SB["Supabase AppUiConfig<br/>(events_api.events_feed_url)"]
        WK["Cloudflare Worker<br/>(events.nehal.bond)<br/>sp resolve=1 fallback only"]
    end

    subgraph Local["Device Local Cache (Hive)"]
        UICFG["settingsBox: ui_config_json<br/>(persists events_feed_url)"]
        SNAP["eventsBox: worker_api_events_snapshot_v1<br/>(events + inline_streams + ETag + feedUrl)"]
    end

    subgraph App["Flutter App"]
        EN["EventsNotifier<br/>(5m poll + tab/resume check)"]
        CLIENT["EventsApiClient<br/>(plain JSON + If-None-Match)"]
        RES["WorkerAwareStreamResolver<br/>(embedded-first, 0 extra calls)"]
        SP["SpResolver<br/>(on-device IP-bound resolve)"]
    end

    SB -. "Only on AppUiConfig version change" .-> UICFG
    UICFG --> EN
    SNAP --> EN
    EN --> CLIENT
    CLIENT -- "If-None-Match (ETag)" --> GH
    GH -- "304 (0 bytes) or 200 (fresh JSON)" --> CLIENT
    CLIENT --> SNAP
    EN --> RES
    RES -- "sp stream only" --> SP
    SP -- "only if on-device fails" --> WK
```

### Key Properties
1. **Zero redundant URL discovery**: `events_feed_url` lives inside `AppUiConfig` (`settingsBox` / Hive). Every event load reads the URL locally — Supabase is only consulted when `AppUiConfig` version changes during normal sync.
2. **Instant cold start + persistent ETag (`304 Not Modified`)**: `HiveEventsSnapshotStore` persists `events`, `inline_streams`, `etag`, `feed_url`, and `updated_at`. On cold start, cached events paint immediately, the saved `ETag` is primed into `EventsApiClient`, and a conditional `If-None-Match` check runs in the background. Unchanged feeds return `304` with zero body parsing and zero disk writes.
3. **URL-change safety**: If the remote `events_feed_url` changes, `EventsSnapshot.matchesFeedUrl(...)` returns `false`, immediately invalidating the old snapshot and `ETag` and fetching fresh from the new URL.
4. **`text/plain` GitHub Raw handling**: `raw.githubusercontent.com` serves JSON with `Content-Type: text/plain; charset=utf-8`. `EventsApiClient` requests `ResponseType.plain` and decodes JSON manually. It also strips `X-API-Key` so Worker credentials are never leaked to public CDN hosts.
5. **Embedded-first stream playback**: `EventDto` parses `streams[]` directly into `SportEvent.inlineStreams`. `WorkerAwareStreamResolver` serves `direct` and ClearKey DRM streams with **zero extra network requests**. Only `sp` streams run `SpResolver` on-device (preserving IP-bound playback tokens). If any `sp` stream fails on-device, only then does it fall back to Worker `GET /api/v1/events/{id}/streams?resolve=1`.
6. **Single 5-minute poll source**: `EventsNotifier` defaults both `listPollInterval` and `livePollInterval` to `300s` (matching `Cache-Control: max-age=300`), pauses while the player is active, and runs a conditional `refreshIfStale()` check when the user opens the Events tab or resumes the app. The duplicate 30s timer inside `UpcomingScreen` has been removed.

## 2. Modified App Files

| File | Responsibility |
| --- | --- |
| [events_api_config.dart](file:///d:/Poject/GoPlay/android/lib/models/events_api_config.dart) | Added `defaultEventsFeedUrl`, `eventsFeedUrl` field (JSON key `events_feed_url`, alias `feed_url`), `usesStaticFeed`, and 300s default poll intervals. |
| [event_dto.dart](file:///d:/Poject/GoPlay/android/lib/services/events_api/dto/event_dto.dart) | Parses embedded `streams[]` into `SportEvent.inlineStreams`, derives `streamNames` when missing, marks `hasStreams` accordingly. |
| [events_snapshot_store.dart](file:///d:/Poject/GoPlay/android/lib/services/events_api/events_snapshot_store.dart) | Persists `etag`, `feed_url`, and `updated_at` in Hive; adds `matchesFeedUrl(...)`. |
| [events_api_client.dart](file:///d:/Poject/GoPlay/android/lib/services/events_api/events_api_client.dart) | Adds static feed fetching (`ResponseType.plain`, no `X-API-Key`, `If-None-Match` / `304`, `updatedAt`), `primeEtag(...)`, and keeps Worker mode + `fetchStreams(..., serverResolve: true)` fallback. |
| [worker_events_repository.dart](file:///d:/Poject/GoPlay/android/lib/services/events_api/worker_events_repository.dart) | Exposes `activeFeedKey`, `primeEtagFromSnapshot(...)`, and persists `etag`/`feedUrl`/`updatedAt`. |
| [events_api_providers.dart](file:///d:/Poject/GoPlay/android/lib/providers/events_api_providers.dart) | Checks `matchesFeedUrl(...)` on cold start, primes persisted ETag before background revalidation. |
| [worker_aware_stream_resolver.dart](file:///d:/Poject/GoPlay/android/lib/services/playback/worker_aware_stream_resolver.dart) | Uses embedded `inlineStreams` first (zero `/streams` request), keeps `direct → sp → drm` order, falls back to Worker `resolve=1` only on `sp` failure. |
| [upcoming_screen.dart](file:///d:/Poject/GoPlay/android/lib/screens/upcoming/upcoming_screen.dart) | Removed duplicate 30s polling timer; Events tab mount and lifecycle resume use conditional `refreshIfStale()`. |

## 3. Future Plan: Supabase + Admin Dashboard Redesign

No database migration or dashboard code is changed yet. When you are ready to redesign the Admin Dashboard, wire the existing `AppUiConfig` JSON key (`events_api`) directly:

### 3.1 Supabase Configuration Shape (`AppUiConfig.events_api`)

```json
{
  "enabled": true,
  "allow_legacy_fallback": false,
  "events_feed_url": "https://raw.githubusercontent.com/nehalDIU/goplay-events-api/refs/heads/main/event.json",
  "base_url": "https://events.nehal.bond",
  "timezone": "Asia/Dhaka",
  "list_poll_seconds": 300,
  "live_poll_seconds": 300
}
```

### 3.2 Admin Dashboard Form Fields
- **Events Feed URL (`events_feed_url`)**: Primary static JSON URL (e.g. GitHub raw, Cloudflare R2, or custom CDN). Validate `https://` and add a **Test Feed** button that verifies valid JSON with an `events` array and prints `updatedAt`, `counts.live`, `counts.upcoming`, and `ETag` status.
- **Worker Fallback URL (`base_url`)**: Optional Worker origin used solely when an `sp` stream fails on-device resolution (`resolve=1`).
- **Poll Interval (`list_poll_seconds` / `live_poll_seconds`)**: Number input (clamped ≥ 15s by the app; recommended `300` for 5-minute feeds).
- **Kill-Switch (`enabled`)**: Toggle to fall back to the legacy PlayZ source if needed.
- **Publish Action**: Saves the updated JSON into the Supabase `ui_config` row and **increments `ui_config_version`** so clients detect the version bump on their next sync, overwrite the locally cached `events_feed_url`, discard the old `ETag`, and immediately switch to the new URL without any app release.

### 3.3 Future Optional Enhancements
- **Embed stream playback**: Add an in-app WebView extractor/player path for `type: "embed"` streams (currently skipped; 12 streams in sample `event.json`).
- **CDN/R2 mirroring**: Because the URL is remote-configurable, you can switch from GitHub raw to Cloudflare R2/KV later by changing one field in the Admin Dashboard.
- **Feed health indicator**: Store the last check timestamp & HTTP status (`200`/`304`/error) in Admin Dashboard via a scheduled Worker/GitHub Action ping.
