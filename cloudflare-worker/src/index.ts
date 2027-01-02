import { PresenceAggregator } from "./presence_do";
import {
  buildSupabaseForwardHeaders,
  handleCachedCategoryM3u,
  handleUncachedCategoryM3u,
  handleCachedRestGet,
  handleCachedTrendingRpc,
  purgeCacheScope,
  resolveReadCachePolicy,
  type CacheScope,
} from "./cache_layer";
import { applyCorsHeaders, shouldUseGreenPipeline, timingSafeStringEqual } from "./security";
import type { PlaybackEventInput, PresenceRecordInput, WorkerEnv } from "./types";

export { PresenceAggregator };

const GLOBAL_PRESENCE_DO_NAME = "global-v1";

function jsonResponse(data: unknown, request: Request, status = 200, extraHeaders?: Record<string, string>): Response {
  const headers = new Headers({
    "Content-Type": "application/json; charset=utf-8",
    ...extraHeaders,
  });
  applyCorsHeaders(headers, request);
  return new Response(JSON.stringify(data), { status, headers });
}

function getPresenceStub(env: WorkerEnv): DurableObjectStub<PresenceAggregator> {
  return env.PRESENCE_HUB.getByName(GLOBAL_PRESENCE_DO_NAME);
}

/**
 * Transparent Blue-mode pass-through reverse proxy to Supabase.
 */
async function proxyToSupabaseDirect(request: Request, env: WorkerEnv, modeLabel: string): Promise<Response> {
  const url = new URL(request.url);
  const upstreamUrl = new URL(url.pathname + url.search, env.SUPABASE_URL);
  const forwardHeaders = buildSupabaseForwardHeaders(request, env);

  const init: RequestInit = {
    method: request.method,
    headers: forwardHeaders,
    redirect: "manual",
    ...(env.WORKER_CACHE_ENABLED !== "true" ? { cache: "no-store" as const } : {}),
  };
  if (request.method !== "GET" && request.method !== "HEAD") {
    init.body = request.body;
  }

  const upstreamResp = await fetch(upstreamUrl.toString(), init);
  const outHeaders = new Headers(upstreamResp.headers);
  if (env.WORKER_CACHE_ENABLED !== "true") outHeaders.set("Cache-Control", "no-store");
  outHeaders.set("X-GoPlay-Mode", modeLabel);
  outHeaders.set("X-GoPlay-Cache", "PASS-THROUGH");
  applyCorsHeaders(outHeaders, request);

  return new Response(upstreamResp.body, {
    status: upstreamResp.status,
    headers: outHeaders,
  });
}

export default {
  async fetch(request: Request, env: WorkerEnv, ctx: ExecutionContext): Promise<Response> {
    if (request.method === "OPTIONS") {
      const headers = new Headers();
      applyCorsHeaders(headers, request);
      return new Response(null, { status: 204, headers });
    }

    const url = new URL(request.url);
    const pathname = url.pathname.replace(/\/+$/, "") || "/";

    // ─── Health Check ───────────────────────────────────────────
    if (pathname === "/health" && request.method === "GET") {
      return jsonResponse(
        {
          ok: true,
          service: "goplay-edge-proxy",
          routing_mode: env.ROUTING_MODE ?? "green",
          canary_percent: Number.parseInt(env.CANARY_PERCENT ?? "100", 10),
          timestamp: new Date().toISOString(),
        },
        request
      );
    }

    // ─── Internal Cache Purge Webhook (called by Supabase pg_net trigger) ───
    if (pathname === "/internal/purge" && request.method === "POST") {
      const providedSecret =
        request.headers.get("x-purge-secret") ||
        request.headers.get("authorization")?.replace(/^Bearer\s+/i, "");

      if (!timingSafeStringEqual(providedSecret, env.PURGE_SECRET)) {
        return jsonResponse({ error: "Unauthorized" }, request, 401);
      }

      let scope: CacheScope = "all";
      let categoryId: string | undefined;
      try {
        const body = (await request.json()) as { scope?: CacheScope; category_id?: string };
        if (body.scope) scope = body.scope;
        if (body.category_id) categoryId = body.category_id;
      } catch {
        // Default to "all" if body is empty
      }

      if (env.WORKER_CACHE_ENABLED !== "true") {
        return jsonResponse({ ok: true, cache_disabled: true }, request);
      }
      const result = await purgeCacheScope(env, scope, categoryId);
      console.log(JSON.stringify({ event: "cache_purged", ...result }));
      return jsonResponse({ ok: true, ...result }, request);
    }

    // ─── Admin Live Stats API (Real-Time Dashboard Views via Durable Object) ───
    if (pathname === "/api/admin/live-stats" && request.method === "GET") {
      const providedKey =
        request.headers.get("x-api-key") ||
        request.headers.get("x-admin-token") ||
        request.headers.get("authorization")?.replace(/^Bearer\s+/i, "");

      if (!timingSafeStringEqual(providedKey, env.ADMIN_API_KEY)) {
        return jsonResponse({ error: "Unauthorized" }, request, 401);
      }

      const ttlParam = url.searchParams.get("offline_ttl_ms");
      const overrideTtl = ttlParam ? Number.parseInt(ttlParam, 10) : undefined;
      const stub = getPresenceStub(env);
      const stats = await stub.getLiveStats(
        overrideTtl && Number.isFinite(overrideTtl) ? overrideTtl : undefined
      );
      return jsonResponse(stats, request, 200, { "Cache-Control": "no-store" });
    }

    // ─── Admin Manual Flush Endpoint (for verification / ops) ───
    if (pathname === "/api/admin/flush" && request.method === "POST") {
      const providedKey =
        request.headers.get("x-api-key") ||
        request.headers.get("x-admin-token") ||
        request.headers.get("authorization")?.replace(/^Bearer\s+/i, "");

      if (!timingSafeStringEqual(providedKey, env.ADMIN_API_KEY)) {
        return jsonResponse({ error: "Unauthorized" }, request, 401);
      }

      const stub = getPresenceStub(env);
      const result = await stub.flushNow();
      return jsonResponse({ ok: !result.error, ...result }, request);
    }

    // ─── Long-Term (24h+) Cached Category M3U Playlist Proxy ────
    if (pathname.startsWith("/api/m3u/") && request.method === "GET") {
      const categoryId = decodeURIComponent(pathname.slice("/api/m3u/".length));
      if (!categoryId) {
        return jsonResponse({ error: "Missing categoryId" }, request, 400);
      }
      return env.WORKER_CACHE_ENABLED === "true"
        ? handleCachedCategoryM3u(request, env, ctx, categoryId)
        : handleUncachedCategoryM3u(request, env, categoryId);
    }

    // ─── Blue-Green Decision for Supabase Reverse Proxy Routes ──
    const useGreen = shouldUseGreenPipeline(env.ROUTING_MODE, env.CANARY_PERCENT, request);
    if (!useGreen) {
      return proxyToSupabaseDirect(request, env, "blue");
    }

    // ─── Green: Intercept Presence Upserts -> Durable Object Batcher ───
    if (pathname === "/rest/v1/user_presence" && request.method === "POST") {
      try {
        const raw = (await request.json()) as PresenceRecordInput | PresenceRecordInput[];
        const records = Array.isArray(raw) ? raw : [raw];
        const clientIp =
          request.headers.get("cf-connecting-ip") ||
          request.headers.get("x-forwarded-for")?.split(",")[0]?.trim() ||
          "127.0.0.1";
        const cfCountry =
          (request.cf?.country as string | undefined) ||
          request.headers.get("cf-ipcountry") ||
          "UN";

        const stub = getPresenceStub(env);
        const result = await stub.recordPresence(records, clientIp, cfCountry);

        const prefer = request.headers.get("Prefer") || "";
        const headers = new Headers({
          "X-GoPlay-Mode": "green",
          "X-GoPlay-Cache": "DO-BUFFERED",
          "X-GoPlay-Buffered": String(result.buffered),
        });
        applyCorsHeaders(headers, request);

        if (prefer.includes("return=representation")) {
          headers.set("Content-Type", "application/json; charset=utf-8");
          return new Response(JSON.stringify(records), { status: 201, headers });
        }
        return new Response(null, { status: 201, headers });
      } catch (err) {
        console.error(JSON.stringify({ event: "presence_intercept_error", error: String(err) }));
        return jsonResponse({ error: "Invalid presence payload" }, request, 400);
      }
    }

    // ─── Green: Intercept Verified Playback RPC -> Durable Object Batcher ───
    if (pathname === "/rest/v1/rpc/record_channel_playback" && request.method === "POST") {
      try {
        const event = (await request.json()) as PlaybackEventInput;
        const stub = getPresenceStub(env);
        const result = await stub.recordPlayback(event);

        const headers = new Headers({
          "X-GoPlay-Mode": "green",
          "X-GoPlay-Cache": result.buffered ? "DO-BUFFERED" : "DO-SKIPPED",
        });
        applyCorsHeaders(headers, request);
        return new Response(null, { status: 204, headers });
      } catch (err) {
        console.error(JSON.stringify({ event: "playback_intercept_error", error: String(err) }));
        return jsonResponse({ error: "Invalid playback payload" }, request, 400);
      }
    }

    // ─── Green: Edge-Cached Dynamic Trending RPC ────────────────
    if (env.WORKER_CACHE_ENABLED === "true" && pathname === "/rest/v1/rpc/get_trending_channels" && request.method === "POST") {
      return handleCachedTrendingRpc(request, env, ctx);
    }

    // ─── Green: Edge Cache API + KV Double-Layer for Read-Heavy Tables ───
    if (env.WORKER_CACHE_ENABLED === "true" && request.method === "GET") {
      // Admin dashboard requests carrying x-admin-token bypass public edge cache for instant write-after-read visibility
      const isAdminBypass = Boolean(request.headers.get("x-admin-token"));
      if (!isAdminBypass) {
        const policy = resolveReadCachePolicy(pathname, env);
        if (policy) {
          return handleCachedRestGet(request, env, ctx, policy);
        }
      }
    }

    // ─── Fallback: Transparent Reverse Proxy for All Other Supabase Routes ───
    return proxyToSupabaseDirect(request, env, "green-passthrough");
  },
};
