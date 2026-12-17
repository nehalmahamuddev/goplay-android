# GoGoPlay Events API — Cloudflare Free Plan Optimization Guide

> **Status (2026-12-17): Implemented & Deployed**
> - Deployed optimized `goplay-events-api` to Cloudflare (`sha256: e3bc1149...`), synced `D:\Poject\@REA\goplay-events-api\src\index.js`.
> - Attached custom domain `https://events.nehal.bond` directly to `goplay-events-api` (activating `caches.default`), with zone Rate Limiting (`30 req / 10s` per IP) and Cache Rules on `nehal.bond`. *(Note: manual proxied CNAME to a Worker Custom Domain/`workers.dev` returns Cloudflare 522, so `events.nehal.bond` is a native Worker Custom Domain; `goplay-events-api.nehaldiu.workers.dev` remains active as well.)*
> - Updated GoPlay Flutter client (`EventsApiConfig`, `EventsApiClient`, `WorkerEventsRepository`, `EventsNotifier`) to `https://events.nehal.bond`, `If-None-Match` / `304 Not Modified`, and `60s` live / `120s` list polling with `±10%` jitter.
> - Measured post-deploy Worker `cpuTimeP50`: **`0.94 ms`** (`939 µs`, down from `17.4 ms`), `72` requests -> `13` subrequests, `26 ms` cached response.

Captured from live inspection of `goplay-events-api` via Cloudflare MCP (`workersInvocationsAdaptive`, Worker source/settings, KV & Zones) and the Flutter client (`lib/providers/events_api_providers.dart`, `lib/services/events_api/`).

---

## 1. Baseline Snapshot (Verified via Cloudflare MCP)

| Item | Observed Value |
|---|---|
| Worker | `goplay-events-api` (`https://goplay-events-api.nehaldiu.workers.dev`) |
| Co-located Worker on same account | `goplay-edge-proxy` (shares the same daily Free Plan request quota) |
| KV Namespace | `goplay-edge-kv` (`fcc000995f834a14bf06596031ecebbb`) |
| Custom Zones / Domains | None (`zones: []`) |
| Worker Bindings / Secrets | None (`bindings: []`, no `API_KEY`) |
| 24h Traffic (`goplay-events-api`) | `177` requests, `0` errors, `148` upstream subrequests |
| 24h CPU Time (`goplay-events-api`) | `P50 = 17.4 ms`, `P99 = 43.1 ms` |
| 24h Traffic (`goplay-edge-proxy`) | `623` requests (`622` success + `1` `clientDisconnected`), `197` subrequests |
| `/api/v1/events/active` payload size | `~59.8 KB` (`55–57` active events) |

### Cloudflare Free Plan Constraints to Stay Within
- **Requests:** `100,000` requests/day **across all Workers in the account** (`goplay-events-api` + `goplay-edge-proxy`).
- **CPU Time:** `10 ms` CPU time per Worker invocation.
- **Subrequests:** `50` subrequests per invocation.
- **Workers KV:** `100,000` reads/day, `1,000` writes/day (max 1 write/sec to the same key).
- **Cache API (`caches.default`):** Ignored on `*.workers.dev` subdomains; requires a custom domain attached to a Cloudflare zone.

---

## 2. Bottlenecks Found & Concrete Fixes

### 2.1 `caches.default` Is a No-Op on `*.workers.dev` (Scaling & Quota Risk)
- **Why it matters:** Without a custom domain, `caches.default.match()` / `caches.default.put()` in `goplay-events-api` does nothing. Only per-isolate `memoryCache` works, so every new edge PoP or cold isolate hits `create-image-ai.fun` again (`177` requests triggered `148` upstream subrequests).
- **Quota math:** At `30s` live polling (`2 req/min = 120 req/hr`), ~`1,000` concurrent users watching for ~`1.5 hours` exceed `100,000` requests/day (especially alongside `goplay-edge-proxy`).
- **Fix options:**
  1. **Best (0 Worker invocations on cache hit):** Attach a **custom domain** on a Cloudflare Zone and add a Cache Rule in front of `/api/v1/events*` and `/api/v1/categories` honoring `Cache-Control: public, max-age=30, stale-while-revalidate=30`. CDN cache hits (`CF-Cache-Status: HIT`) do **not** count against the `100,000/day` Free Plan Worker quota.
  2. **Without a custom domain (staying on `workers.dev`):**
     - Increase `TTL_EVENTS` from `15_000` ms → `45_000–60_000` ms.
     - Increase Flutter polling intervals in `EventsApiConfig` (`livePollInterval`: `30s → 60–90s`, `listPollInterval`: `60s → 120s`) + add random jitter (`±10%`) so clients don't poll in synchronized spikes.
     - Optionally back `events.v2` with `goplay-edge-kv` **only** with a `>= 120s` write interval (~`720` writes/day, safely below the `1,000` writes/day Free KV cap).

### 2.2 CPU Time Exceeds 10 ms Free Limit (`P50 17.4 ms`, `P99 43.1 ms`)
- **Root cause in `goplay-events-api/index.js`:**
  1. `formatInTimeZone(ms, tz)` creates **`new Intl.DateTimeFormat("en-CA", ...)` twice per event on every request** (110+ instantiations for 55+ events, even on `memory` cache hits).
  2. `decryptPayload()` splits strings (`innerB64.split("")`, `.reverse().join("")`) and uses byte-by-byte string loops instead of `Uint8Array` operations.
  3. On every `15s` cache miss, `loadEventsBase` runs `74` `crypto.subtle.digest("SHA-256", ...)` calls and `publicEvent()` rebuilds formatted objects per request.
- **Fixes:**
  1. **Cache `Intl.DateTimeFormat` instances** in a module-level `Map<string, Intl.DateTimeFormat>`:
     ```js
     const tzFormatters = new Map();
     function getFormatter(tz) {
       let fmt = tzFormatters.get(tz);
       if (!fmt) {
         fmt = new Intl.DateTimeFormat("en-CA", {
           timeZone: tz,
           year: "numeric", month: "2-digit", day: "2-digit",
           hour: "2-digit", minute: "2-digit", second: "2-digit",
           hour12: false,
         });
         tzFormatters.set(tz, fmt);
       }
       return fmt;
     }
     ```
     Even faster for fixed-offset zones (like `Asia/Dhaka` UTC+6): compute via `new Date(ms + 6 * 3600_000)` + `getUTC*` with zero `Intl` calls.
  2. **Pre-format local strings per cached event** (or cache the serialized `events/active` response per `(tz, status)` for `15–30s`), instead of re-formatting 55+ events on every memory hit.
  3. **Optimize `decryptPayload()` using `Uint8Array`:**
     Swap adjacent pairs and reverse directly on `Uint8Array` without `split("")` / `join("")` / intermediate UTF-16 string allocations.

### 2.3 Thundering Herd on Cache Expiry (No In-Flight Coalescing)
- **Root cause:** `cachedJson(key, ttlMs, loader, ctx)` has no in-flight promise map. When `TTL_EVENTS` or `TTL_STREAMS` expires during a match kickoff, 100 simultaneous user requests launch 100 identical fetches + decryptions to `create-image-ai.fun`.
- **Fix:** Add an isolate-level `inFlight = new Map()` inside `cachedJson()`:
  ```js
  const existing = inFlight.get(key);
  if (existing) return existing;
  const pending = (async () => {
    try { /* fetch, decrypt, store */ }
    finally { inFlight.delete(key); }
  })();
  inFlight.set(key, pending);
  return pending;
  ```
  Apply to both `events.v2` and `streams.v1:*` (`loadStreamsFile`) so tap bursts at kickoff coalesce into a single upstream request.

### 2.4 Bandwidth & Mobile Parsing: Missing `ETag` / `304 Not Modified`
- **Root cause:** `/api/v1/events/active` sends ~`59.8 KB` JSON on every poll even when the event list and statuses haven't changed.
- **Fix:**
  - **Worker:** Compute a lightweight version tag (e.g., `eventsStoredAt + ":" + liveCount + ":" + upcomingCount`) as `ETag`, check `If-None-Match`, and return `304 Not Modified` with empty body.
  - **Flutter (`EventsApiClient`):** Store last `ETag`, send `If-None-Match` on polls, and treat `304` as unchanged (`EventsNotifier._refresh` does zero JSON decode / Hive write).

### 2.5 Stream Tap Latency & Security Hardening
- **Fast match tap:**
  - Keep `handleEventStreams` fast by indexing `eventsById` in a `Map` inside `events.v2` (`O(1)` lookup instead of `.find(...)`) and coalescing `loadStreamsFile` calls.
  - Optionally prefetch `WorkerAwareStreamResolver.resolveSportEvent()` when a user focuses/presses down on a live card (25s cache is already in place).
- **Protect Free Plan quota from external scrapers:**
  - Worker currently has `bindings: []` (no `API_KEY`) and `Access-Control-Allow-Origin: *`.
  - Add an `API_KEY` secret on `goplay-events-api` (`wrangler secret put API_KEY`) and distribute the key via Supabase `app_settings.ui_config -> events_api.api_key` (`EventsApiClient` already attaches `X-API-Key` automatically).
  - Consider adding a Cloudflare WAF / Rate Limiting rule (Free tier gives 1 basic rate-limiting rule on a custom zone) once on a custom domain.

---

## 3. Recommended Implementation Order

1. **Worker CPU + Coalescing (Free, immediate win):**
   - Cache `Intl.DateTimeFormat` + fast-path `Asia/Dhaka` UTC+6.
   - Add `inFlight` coalescing to `cachedJson()`.
   - Optimize `decryptPayload()` to `Uint8Array`.
   - Target: drop Worker CPU from `17.4 ms / 43.1 ms` down below `5 ms`.
2. **ETag / `304` + Polling Tuning:**
   - Add `ETag` / `If-None-Match` in `goplay-events-api` and `lib/services/events_api/events_api_client.dart`.
   - Tune `EventsApiConfig` defaults (`live_poll_seconds: 60`, `list_poll_seconds: 120`, with jitter).
3. **Custom Domain + Edge Cache Rule + `API_KEY`:**
   - Attach custom domain so Cloudflare CDN absorbs repeat `/events/active` hits with `0` Worker invocations.
   - Enable `API_KEY` secret on the Worker and set `events_api.api_key` in Supabase `ui_config`.
