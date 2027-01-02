import type { WorkerEnv } from "./types";
import { applyCorsHeaders } from "./security";

export type CacheScope =
  | "app_settings"
  | "categories"
  | "channels"
  | "trending"
  | "hero_banners"
  | "announcements"
  | "movies"
  | "m3u"
  | "all";

const EPOCH_PREFIX = "epoch:";
const KV_SNAPSHOT_PREFIX = "snapshot:";

/**
 * Reads a global cache epoch token from Cloudflare KV (cached at edge for 5s if needed).
 * Bumping this token in /internal/purge instantly invalidates Edge Cache across ALL PoPs worldwide.
 */
export async function getEpoch(env: WorkerEnv, scope: string): Promise<string> {
  try {
    const val = await env.GOPLAY_KV.get(`${EPOCH_PREFIX}${scope}`);
    return val ?? "1";
  } catch {
    return "1";
  }
}

/**
 * Bumps global epoch tokens in KV and clears KV snapshots for the requested scope.
 */
export async function purgeCacheScope(
  env: WorkerEnv,
  scope: CacheScope,
  categoryId?: string
): Promise<{ purged_scopes: string[]; epoch: string }> {
  const newEpoch = `${Date.now()}-${crypto.randomUUID().slice(0, 8)}`;
  const scopesToBump: string[] = [];

  if (scope === "all") {
    scopesToBump.push(
      "app_settings",
      "categories",
      "channels",
      "trending",
      "hero_banners",
      "announcements",
      "movies",
      "m3u"
    );
  } else {
    scopesToBump.push(scope);
    if (scope === "categories") {
      scopesToBump.push("m3u");
      if (categoryId) {
        scopesToBump.push(`m3u:${categoryId}`);
      }
    }
    if (scope === "m3u" && categoryId) {
      scopesToBump.push(`m3u:${categoryId}`);
    }
    if (scope === "channels") {
      scopesToBump.push("trending");
    }
  }

  await Promise.all(
    scopesToBump.map(async (s) => {
      await env.GOPLAY_KV.put(`${EPOCH_PREFIX}${s}`, newEpoch);
      if (s === "app_settings" || s === "categories" || s.startsWith("m3u:")) {
        await env.GOPLAY_KV.delete(`${KV_SNAPSHOT_PREFIX}${s}`);
      }
    })
  );

  return { purged_scopes: scopesToBump, epoch: newEpoch };
}

/**
 * Determines cache policy for read-only Supabase REST GET requests.
 */
export function resolveReadCachePolicy(
  pathname: string,
  env: WorkerEnv
): { scope: CacheScope; ttlSeconds: number; useKvDoubleLayer: boolean } | null {
  const m3uTtl = Number.parseInt(env.M3U_CACHE_TTL_SECONDS ?? "86400", 10) || 86400;
  const catalogTtl = Number.parseInt(env.CATALOG_CACHE_TTL_SECONDS ?? "300", 10) || 300;
  const settingsEdgeTtl = Number.parseInt(env.APP_SETTINGS_EDGE_TTL_SECONDS ?? "60", 10) || 60;

  if (pathname === "/rest/v1/app_settings") {
    return { scope: "app_settings", ttlSeconds: settingsEdgeTtl, useKvDoubleLayer: true };
  }
  if (pathname === "/rest/v1/categories") {
    return { scope: "categories", ttlSeconds: m3uTtl, useKvDoubleLayer: true };
  }
  if (pathname === "/rest/v1/channels" || pathname === "/rest/v1/stream_servers") {
    return { scope: "channels", ttlSeconds: catalogTtl, useKvDoubleLayer: false };
  }
  if (pathname === "/rest/v1/hero_banners") {
    return { scope: "hero_banners", ttlSeconds: catalogTtl, useKvDoubleLayer: false };
  }
  if (pathname === "/rest/v1/announcements") {
    return { scope: "announcements", ttlSeconds: catalogTtl, useKvDoubleLayer: false };
  }
  if (pathname === "/rest/v1/movies" || pathname === "/rest/v1/movie_categories") {
    return { scope: "movies", ttlSeconds: catalogTtl, useKvDoubleLayer: false };
  }
  return null;
}

/**
 * Serves a cacheable Supabase REST GET request through Edge Cache API + optional KV Double-Layer.
 */
export async function handleCachedRestGet(
  request: Request,
  env: WorkerEnv,
  ctx: ExecutionContext,
  policy: { scope: CacheScope; ttlSeconds: number; useKvDoubleLayer: boolean }
): Promise<Response> {
  const url = new URL(request.url);
  const epoch = await getEpoch(env, policy.scope);
  const acceptHeader = request.headers.get("Accept") || "application/json";
  const rangeHeader = request.headers.get("Range") || "";
  const preferHeader = request.headers.get("Prefer") || "";
  const variantKey = `${url.pathname}${url.search}|a=${acceptHeader}|r=${rangeHeader}|p=${preferHeader}`;

  const cache = caches.default;
  const syntheticCacheUrl = new URL("https://goplay-edge-cache.internal/rest");
  syntheticCacheUrl.searchParams.set("scope", policy.scope);
  syntheticCacheUrl.searchParams.set("epoch", epoch);
  syntheticCacheUrl.searchParams.set("k", variantKey);
  const cacheKey = new Request(syntheticCacheUrl.toString(), { method: "GET" });

  // Layer 1: Cloudflare Edge Cache API
  const edgeHit = await cache.match(cacheKey);
  if (edgeHit) {
    const outHeaders = new Headers(edgeHit.headers);
    outHeaders.set("X-GoPlay-Cache", "EDGE-HIT");
    outHeaders.set("X-GoPlay-Mode", "green");
    applyCorsHeaders(outHeaders, request);
    return new Response(edgeHit.body, { status: edgeHit.status, headers: outHeaders });
  }

  // Layer 2: Cloudflare KV Double-Layer (for app_settings & categories)
  const kvKey = `${KV_SNAPSHOT_PREFIX}${policy.scope}:${epoch}:${variantKey}`;
  if (policy.useKvDoubleLayer && kvKey.length <= 512) {
    const kvCached = await env.GOPLAY_KV.get<{
      body: string;
      status: number;
      contentType: string;
      contentRange: string | null;
    }>(kvKey, "json");

    if (kvCached) {
      const respHeaders = new Headers({
        "Content-Type": kvCached.contentType || "application/json; charset=utf-8",
        "Cache-Control": `public, max-age=${policy.ttlSeconds}, s-maxage=${policy.ttlSeconds}, stale-while-revalidate=300`,
        "X-GoPlay-Cache": "KV-HIT",
        "X-GoPlay-Mode": "green",
      });
      if (kvCached.contentRange) {
        respHeaders.set("Content-Range", kvCached.contentRange);
      }
      applyCorsHeaders(respHeaders, request);

      const response = new Response(kvCached.body, {
        status: kvCached.status,
        headers: respHeaders,
      });
      ctx.waitUntil(cache.put(cacheKey, response.clone()));
      return response;
    }
  }

  // Origin fetch from Supabase
  const upstreamUrl = new URL(url.pathname + url.search, env.SUPABASE_URL);
  const forwardHeaders = buildSupabaseForwardHeaders(request, env);
  const upstreamResp = await fetch(upstreamUrl.toString(), {
    method: "GET",
    headers: forwardHeaders,
  });

  if (!upstreamResp.ok) {
    const errHeaders = new Headers(upstreamResp.headers);
    errHeaders.set("X-GoPlay-Cache", "BYPASS-ERROR");
    applyCorsHeaders(errHeaders, request);
    return new Response(upstreamResp.body, { status: upstreamResp.status, headers: errHeaders });
  }

  const bodyText = await upstreamResp.text();
  const contentType = upstreamResp.headers.get("Content-Type") || "application/json; charset=utf-8";
  const contentRange = upstreamResp.headers.get("Content-Range");

  const outHeaders = new Headers({
    "Content-Type": contentType,
    "Cache-Control": `public, max-age=${policy.ttlSeconds}, s-maxage=${policy.ttlSeconds}, stale-while-revalidate=300`,
    "X-GoPlay-Cache": "MISS",
    "X-GoPlay-Mode": "green",
    "X-GoPlay-Epoch": epoch,
  });
  if (contentRange) {
    outHeaders.set("Content-Range", contentRange);
  }
  applyCorsHeaders(outHeaders, request);

  const response = new Response(bodyText, { status: upstreamResp.status, headers: outHeaders });

  ctx.waitUntil(cache.put(cacheKey, response.clone()));
  if (policy.useKvDoubleLayer && kvKey.length <= 512 && bodyText.length < 512_000) {
    ctx.waitUntil(
      env.GOPLAY_KV.put(
        kvKey,
        JSON.stringify({
          body: bodyText,
          status: upstreamResp.status,
          contentType,
          contentRange,
        }),
        { expirationTtl: Math.max(300, policy.ttlSeconds) }
      )
    );
  }

  return response;
}

/**
 * Caches POST /rest/v1/rpc/get_trending_channels responses at the Edge using synthetic GET keys.
 */
export async function handleCachedTrendingRpc(
  request: Request,
  env: WorkerEnv,
  ctx: ExecutionContext
): Promise<Response> {
  const ttlSeconds = Number.parseInt(env.TRENDING_CACHE_TTL_SECONDS ?? "180", 10) || 180;
  const rawBody = await request.text();
  let limit = 20;
  try {
    const parsed = rawBody ? (JSON.parse(rawBody) as { p_limit?: unknown }) : {};
    if (typeof parsed.p_limit === "number" && Number.isFinite(parsed.p_limit)) {
      limit = Math.max(1, Math.min(100, Math.trunc(parsed.p_limit)));
    }
  } catch {
    // Keep default limit = 20
  }

  const epoch = await getEpoch(env, "trending");
  const cache = caches.default;
  const syntheticUrl = `https://goplay-edge-cache.internal/rpc/get_trending_channels?limit=${limit}&epoch=${epoch}`;
  const cacheKey = new Request(syntheticUrl, { method: "GET" });

  const cached = await cache.match(cacheKey);
  if (cached) {
    const outHeaders = new Headers(cached.headers);
    outHeaders.set("X-GoPlay-Cache", "EDGE-HIT");
    outHeaders.set("X-GoPlay-Mode", "green");
    applyCorsHeaders(outHeaders, request);
    return new Response(cached.body, { status: cached.status, headers: outHeaders });
  }

  const upstreamUrl = new URL("/rest/v1/rpc/get_trending_channels", env.SUPABASE_URL);
  const forwardHeaders = buildSupabaseForwardHeaders(request, env);
  forwardHeaders.set("Content-Type", "application/json");

  const upstreamResp = await fetch(upstreamUrl.toString(), {
    method: "POST",
    headers: forwardHeaders,
    body: JSON.stringify({ p_limit: limit }),
  });

  if (!upstreamResp.ok) {
    const errHeaders = new Headers(upstreamResp.headers);
    errHeaders.set("X-GoPlay-Cache", "BYPASS-ERROR");
    applyCorsHeaders(errHeaders, request);
    return new Response(upstreamResp.body, { status: upstreamResp.status, headers: errHeaders });
  }

  const bodyText = await upstreamResp.text();
  const outHeaders = new Headers({
    "Content-Type": upstreamResp.headers.get("Content-Type") || "application/json; charset=utf-8",
    "Cache-Control": `public, max-age=${ttlSeconds}, s-maxage=${ttlSeconds}, stale-while-revalidate=60`,
    "X-GoPlay-Cache": "MISS",
    "X-GoPlay-Mode": "green",
    "X-GoPlay-Epoch": epoch,
  });
  applyCorsHeaders(outHeaders, request);

  const response = new Response(bodyText, { status: upstreamResp.status, headers: outHeaders });
  ctx.waitUntil(cache.put(cacheKey, response.clone()));
  return response;
}

const TOKENIZED_M3U_PATTERN = /(?:edge-cache-token=|hdnea=|hdnts=|[?&~]expires=\d+)/i;
const DEFAULT_TOKENIZED_M3U_TTL_SECONDS = 300; // 5 min for short-lived signed tokens (e.g. Toffee)
const DEFAULT_STANDARD_M3U_TTL_SECONDS = 900; // 15 min for auto-synced M3U playlists

export interface CategoryM3uCachePolicy {
  ttlSeconds: number;
  swrSeconds: number;
  isTokenized: boolean;
}

/**
 * Resolves the Edge Cache TTL for a fetched category M3U playlist.
 * Short-lived tokenized playlists (e.g., Toffee `edge-cache-token`) get a 5-minute TTL
 * so expired stream tokens are never served, while standard playlists cap at 15 minutes.
 */
export function resolveCategoryM3uCachePolicy(
  playlistBody: string,
  env: WorkerEnv
): CategoryM3uCachePolicy {
  const configuredCap = Number.parseInt(env.M3U_CACHE_TTL_SECONDS ?? "86400", 10) || 86400;
  const isTokenized = TOKENIZED_M3U_PATTERN.test(playlistBody);
  if (isTokenized) {
    const ttlSeconds = Math.min(configuredCap, DEFAULT_TOKENIZED_M3U_TTL_SECONDS);
    return { ttlSeconds, swrSeconds: 60, isTokenized: true };
  }
  const ttlSeconds = Math.min(configuredCap, DEFAULT_STANDARD_M3U_TTL_SECONDS);
  return { ttlSeconds, swrSeconds: 300, isTokenized: false };
}

/**
 * Smart Edge + KV proxy for category M3U playlists (`/api/m3u/:categoryId`).
 * Automatically applies a short TTL for tokenized playlists and caps standard playlists
 * so auto-synced upstream feeds stay fresh without sacrificing Edge cache hit rates.
 */
export async function handleCachedCategoryM3u(
  request: Request,
  env: WorkerEnv,
  ctx: ExecutionContext,
  categoryId: string
): Promise<Response> {
  const globalM3uEpoch = await getEpoch(env, "m3u");
  const catEpoch = await getEpoch(env, `m3u:${categoryId}`);
  const combinedEpoch = `${globalM3uEpoch}-${catEpoch}`;

  const cache = caches.default;
  const cacheKey = new Request(
    `https://goplay-edge-cache.internal/m3u/${encodeURIComponent(categoryId)}?epoch=${encodeURIComponent(combinedEpoch)}`,
    { method: "GET" }
  );

  // Layer 1: Edge Cache API
  const edgeHit = await cache.match(cacheKey);
  if (edgeHit) {
    const outHeaders = new Headers(edgeHit.headers);
    outHeaders.set("X-GoPlay-Cache", "EDGE-HIT");
    applyCorsHeaders(outHeaders, request);
    return new Response(edgeHit.body, { status: edgeHit.status, headers: outHeaders });
  }

  const m3uResp = await fetchCategoryPlaylist(request, env, categoryId, false);
  if (!m3uResp.ok) return m3uResp;

  const playlistBody = await m3uResp.text();
  const { ttlSeconds, swrSeconds, isTokenized } = resolveCategoryM3uCachePolicy(playlistBody, env);
  const etag = m3uResp.headers.get("ETag") || `"m3u-${combinedEpoch}-${playlistBody.length}"`;

  if (request.headers.get("If-None-Match") === etag) {
    const notModHeaders = new Headers({
      ETag: etag,
      "Cache-Control": `public, max-age=${ttlSeconds}, s-maxage=${ttlSeconds}, stale-while-revalidate=${swrSeconds}`,
      "X-GoPlay-Cache": "NOT-MODIFIED",
      "X-GoPlay-M3U-Tier": isTokenized ? "tokenized" : "standard",
    });
    applyCorsHeaders(notModHeaders, request);
    return new Response(null, { status: 304, headers: notModHeaders });
  }

  const outHeaders = new Headers({
    "Content-Type": "application/vnd.apple.mpegurl; charset=utf-8",
    "Cache-Control": `public, max-age=${ttlSeconds}, s-maxage=${ttlSeconds}, stale-while-revalidate=${swrSeconds}`,
    ETag: etag,
    "X-GoPlay-Cache": "MISS",
    "X-GoPlay-Epoch": combinedEpoch,
    "X-GoPlay-M3U-Tier": isTokenized ? "tokenized" : "standard",
  });
  applyCorsHeaders(outHeaders, request);

  const response = new Response(playlistBody, { status: 200, headers: outHeaders });
  ctx.waitUntil(cache.put(cacheKey, response.clone()));
  return response;
}

export function buildSupabaseForwardHeaders(request: Request, env: WorkerEnv): Headers {
  const headers = new Headers();
  const allowedForward = [
    "accept",
    "accept-profile",
    "authorization",
    "apikey",
    "content-type",
    "content-profile",
    "prefer",
    "range",
    "x-client-info",
    "x-device-id",
    "x-admin-token",
    "x-supabase-api-version",
  ];

  for (const name of allowedForward) {
    const val = request.headers.get(name);
    if (val !== null) {
      headers.set(name, val);
    }
  }

  if (!headers.has("apikey") && env.SUPABASE_ANON_KEY) {
    headers.set("apikey", env.SUPABASE_ANON_KEY);
  }
  if (!headers.has("authorization") && env.SUPABASE_ANON_KEY) {
    headers.set("authorization", `Bearer ${env.SUPABASE_ANON_KEY}`);
  }

  return headers;
}

async function fetchCategoryPlaylist(
  request: Request, env: WorkerEnv, categoryId: string, uncached: boolean,
): Promise<Response> {
  // Resolve the saved category URL from Supabase.
  const apiKey = env.SUPABASE_ANON_KEY || request.headers.get("apikey") || "";
  if (!apiKey) {
    return Response.json({ error: "Missing Supabase API key" }, { status: 500 });
  }

  const catLookupUrl = new URL("/rest/v1/categories", env.SUPABASE_URL);
  catLookupUrl.searchParams.set("select", "id,m3u_url,active");
  catLookupUrl.searchParams.set("id", `eq.${categoryId}`);

  const catResp = await fetch(catLookupUrl.toString(), {
    ...(uncached ? { cache: "no-store" as const } : {}),
    headers: {
      apikey: apiKey,
      Authorization: `Bearer ${apiKey}`,
    },
  });

  if (!catResp.ok) {
    return Response.json({ error: "Failed to resolve category M3U URL" }, { status: 502 });
  }

  const rows = (await catResp.json()) as Array<{ id: string; m3u_url: string | null; active: boolean | null }>;
  const category = rows[0];
  const m3uUrl = category?.m3u_url?.trim();

  if (!category || !m3uUrl || (!m3uUrl.startsWith("http://") && !m3uUrl.startsWith("https://"))) {
    return Response.json({ error: "Category M3U URL not found" }, { status: 404 });
  }

  // Fetch upstream M3U playlist
  const playlistHeaders = new Headers({
    "User-Agent":
        "Mozilla/5.0 (Linux; Android 10; Pixel 3 XL) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Mobile Safari/537.36",
  });
  if (uncached) {
    for (const name of ["If-None-Match", "If-Modified-Since"]) {
      const value = request.headers.get(name);
      if (value) playlistHeaders.set(name, value);
    }
  }
  const m3uResp = await fetch(m3uUrl, {
    headers: playlistHeaders,
    ...(uncached ? { cache: "no-store" as const } : {}),
  });

  if (!m3uResp.ok && !(uncached && m3uResp.status === 304)) {
    return Response.json(
      { error: "Upstream M3U fetch failed", upstream_status: m3uResp.status },
      { status: 502 }
    );
  }

  return m3uResp;
}

export async function handleUncachedCategoryM3u(
  request: Request, env: WorkerEnv, categoryId: string,
): Promise<Response> {
  const upstream = await fetchCategoryPlaylist(request, env, categoryId, true);
  const isNotModified = upstream.status === 304;
  const headers = new Headers({
    "Cache-Control": "no-store",
    "X-GoPlay-Cache": "PASS-THROUGH",
  });
  if (!isNotModified) {
    headers.set(
      "Content-Type",
      upstream.ok
        ? "application/vnd.apple.mpegurl; charset=utf-8"
        : (upstream.headers.get("Content-Type") || "application/json; charset=utf-8"),
    );
  }
  for (const name of ["ETag", "Last-Modified"]) {
    const value = upstream.headers.get(name);
    if (value) headers.set(name, value);
  }
  applyCorsHeaders(headers, request);
  return new Response(isNotModified ? null : upstream.body, {
    status: upstream.status,
    headers,
  });
}
