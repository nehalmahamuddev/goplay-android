import { describe, expect, it, vi } from "vitest";

vi.mock("cloudflare:workers", () => ({
  DurableObject: class {},
}));

import worker from "../src/index";
import { shouldUseGreenPipeline, timingSafeStringEqual } from "../src/security";
import {
  handleUncachedCategoryM3u,
  resolveCategoryM3uCachePolicy,
  resolveReadCachePolicy,
} from "../src/cache_layer";
import type { WorkerEnv } from "../src/types";

const mockEnv = {
  M3U_CACHE_TTL_SECONDS: "86400",
  CATALOG_CACHE_TTL_SECONDS: "300",
  APP_SETTINGS_EDGE_TTL_SECONDS: "60",
} as WorkerEnv;

function createWorkerTestHarness(overrides: Partial<WorkerEnv> = {}) {
  const kvGet = vi.fn();
  const kvPut = vi.fn();
  const kvDelete = vi.fn();
  const recordPresence = vi.fn().mockResolvedValue({ buffered: 1 });
  const recordPlayback = vi.fn().mockResolvedValue({ buffered: true });
  const cacheMatch = vi.fn();
  const cachePut = vi.fn();

  const env = {
    SUPABASE_URL: "https://catalog.example",
    SUPABASE_ANON_KEY: "test-anon-key",
    ROUTING_MODE: "green",
    CANARY_PERCENT: "100",
    WORKER_CACHE_ENABLED: "false",
    FLUSH_INTERVAL_MS: "180000",
    FLUSH_MAX_BATCH: "200",
    OFFLINE_TTL_MS: "300000",
    M3U_CACHE_TTL_SECONDS: "86400",
    CATALOG_CACHE_TTL_SECONDS: "300",
    TRENDING_CACHE_TTL_SECONDS: "180",
    APP_SETTINGS_EDGE_TTL_SECONDS: "60",
    PURGE_SECRET: "purge-secret-123",
    GOPLAY_KV: {
      get: kvGet,
      put: kvPut,
      delete: kvDelete,
    } as unknown as KVNamespace,
    PRESENCE_HUB: {
      getByName: vi.fn().mockReturnValue({
        recordPresence,
        recordPlayback,
      }),
    } as unknown as WorkerEnv["PRESENCE_HUB"],
    ...overrides,
  } as WorkerEnv;

  const ctx = {
    waitUntil: vi.fn(),
    passThroughOnException: vi.fn(),
  } as unknown as ExecutionContext;

  return { env, ctx, kvGet, kvPut, kvDelete, cacheMatch, cachePut, recordPresence, recordPlayback };
}

describe("Blue-Green routing", () => {
  it("routes 100% pass-through in blue mode", () => {
    const req = new Request("https://edge.goplay.test/rest/v1/channels");
    expect(shouldUseGreenPipeline("blue", "100", req)).toBe(false);
  });

  it("routes 100% cached/batched in green mode", () => {
    const req = new Request("https://edge.goplay.test/rest/v1/channels");
    expect(shouldUseGreenPipeline("green", "0", req)).toBe(true);
  });

  it("routes deterministically by device id in canary mode", () => {
    const req = new Request("https://edge.goplay.test/rest/v1/channels", {
      headers: { "x-device-id": "device-alpha-01" },
    });
    const first = shouldUseGreenPipeline("canary", "50", req);
    const second = shouldUseGreenPipeline("canary", "50", req);
    expect(first).toBe(second);
    expect(shouldUseGreenPipeline("canary", "0", req)).toBe(false);
    expect(shouldUseGreenPipeline("canary", "100", req)).toBe(true);
  });
});

describe("Read cache policy resolution", () => {
  it("uses KV double-layer for app_settings and 24h TTL for categories", () => {
    const settingsPolicy = resolveReadCachePolicy("/rest/v1/app_settings", mockEnv);
    expect(settingsPolicy).toEqual({
      scope: "app_settings",
      ttlSeconds: 60,
      useKvDoubleLayer: true,
    });

    const categoriesPolicy = resolveReadCachePolicy("/rest/v1/categories", mockEnv);
    expect(categoriesPolicy).toEqual({
      scope: "categories",
      ttlSeconds: 86400,
      useKvDoubleLayer: true,
    });
  });

  it("caches channels and bypasses device-private tables", () => {
    expect(resolveReadCachePolicy("/rest/v1/channels", mockEnv)?.scope).toBe("channels");
    expect(resolveReadCachePolicy("/rest/v1/favorites", mockEnv)).toBeNull();
    expect(resolveReadCachePolicy("/rest/v1/watch_history", mockEnv)).toBeNull();
  });
});

describe("Secret verification", () => {
  it("accepts exact matches and rejects mismatched or missing tokens", () => {
    expect(timingSafeStringEqual("secret-123", "secret-123")).toBe(true);
    expect(timingSafeStringEqual(null, "secret-123")).toBe(false);
    expect(timingSafeStringEqual("wrong", "secret-123")).toBe(false);
    expect(timingSafeStringEqual("secret-124", "secret-123")).toBe(false);
  });
});

describe("Category M3U smart cache policy", () => {
  it("applies 5-minute TTL for tokenized playlists such as Toffee", () => {
    const toffeeM3u = `#EXTM3U name="Toffee Live TV"
#EXTINF:-1 tvg-id="toffee_tv",Toffee TV
https://prod-linear-media.toffeelive.com/cdn/live/toffee_drama/playlist.m3u8?edge-cache-token=Expires=1797584440~Starts=1797580840~Signature=abc`;
    expect(resolveCategoryM3uCachePolicy(toffeeM3u, mockEnv)).toEqual({
      ttlSeconds: 300,
      swrSeconds: 60,
      isTokenized: true,
    });
  });

  it("caps standard auto-synced playlists at 15 minutes", () => {
    const banglaM3u = `#EXTM3U
#EXTINF:-1 tvg-id="somoy_tv",Somoy TV
https://example.com/live/somoy/index.m3u8`;
    expect(resolveCategoryM3uCachePolicy(banglaM3u, mockEnv)).toEqual({
      ttlSeconds: 900,
      swrSeconds: 300,
      isTokenized: false,
    });
  });

  it("respects a lower configured M3U_CACHE_TTL_SECONDS cap", () => {
    const lowCapEnv = { ...mockEnv, M3U_CACHE_TTL_SECONDS: "120" } as WorkerEnv;
    expect(resolveCategoryM3uCachePolicy("#EXTM3U\nhttps://example.com/a.m3u8", lowCapEnv)).toEqual({
      ttlSeconds: 120,
      swrSeconds: 300,
      isTokenized: false,
    });
  });
});

describe("Uncached M3U proxy", () => {
  it("uses fresh lookups, forwards validators and preserves 304 without cache access", async () => {
    const upstream = vi.fn()
      .mockResolvedValueOnce(Response.json([{ id: "sports", m3u_url: "https://media.example/sports.m3u", active: true }]))
      .mockResolvedValueOnce(new Response(null, { status: 304, headers: { ETag: '"playlist-v2"' } }));
    vi.stubGlobal("fetch", upstream);
    try {
      const request = new Request("https://proxy.example/api/m3u/sports", {
        headers: { "If-None-Match": '"playlist-v2"' },
      });
      const response = await handleUncachedCategoryM3u(request, {
        ...mockEnv, SUPABASE_ANON_KEY: "test-only", SUPABASE_URL: "https://catalog.example",
      }, "sports");
      expect(upstream).toHaveBeenCalledTimes(2);
      expect(upstream.mock.calls[0][1].cache).toBe("no-store");
      expect(upstream.mock.calls[1][1].cache).toBe("no-store");
      expect(upstream.mock.calls[1][1].headers.get("If-None-Match")).toBe('"playlist-v2"');
      expect(response.status).toBe(304);
      expect(response.body).toBeNull();
      expect(response.headers.get("Content-Type")).toBeNull();
      expect(response.headers.get("Cache-Control")).toBe("no-store");
      expect(response.headers.get("ETag")).toBe('"playlist-v2"');
    } finally {
      vi.unstubAllGlobals();
    }
  });
});

describe("Worker uncached proxy mode (WORKER_CACHE_ENABLED=false)", () => {
  it("bypasses Cache API and KV for categories, app_settings, trending RPC, and M3U proxy while keeping proxy & DO routing", async () => {
    const h = createWorkerTestHarness();
    const upstream = vi.fn(async (input: string | URL, _init?: RequestInit) => {
      const url = String(input);
      if (url.includes("/rest/v1/categories") && url.includes("id=eq.sports")) {
        return Response.json([{ id: "sports", m3u_url: "https://cdn.example/sports.m3u", active: true }]);
      }
      if (url === "https://cdn.example/sports.m3u") {
        return new Response("#EXTM3U\n#EXTINF:-1,Star\nhttps://cdn.example/s.m3u8\n", {
          status: 200,
          headers: { ETag: '"m3u-1"' },
        });
      }
      return Response.json([{ ok: true }], { status: 200, headers: { "Cache-Control": "max-age=600" } });
    });

    vi.stubGlobal("fetch", upstream);
    vi.stubGlobal("caches", { default: { match: h.cacheMatch, put: h.cachePut } });
    try {
      // 1. Categories GET
      const catResp = await worker.fetch(
        new Request("https://proxy.example/rest/v1/categories?select=*"),
        h.env,
        h.ctx,
      );
      expect(catResp.status).toBe(200);
      expect(catResp.headers.get("Cache-Control")).toBe("no-store");
      expect(catResp.headers.get("X-GoPlay-Cache")).toBe("PASS-THROUGH");

      // 2. App Settings GET
      const settingsResp = await worker.fetch(
        new Request("https://proxy.example/rest/v1/app_settings?id=eq.1"),
        h.env,
        h.ctx,
      );
      expect(settingsResp.status).toBe(200);
      expect(settingsResp.headers.get("Cache-Control")).toBe("no-store");
      expect(settingsResp.headers.get("X-GoPlay-Cache")).toBe("PASS-THROUGH");

      // 3. Trending RPC POST
      const trendingResp = await worker.fetch(
        new Request("https://proxy.example/rest/v1/rpc/get_trending_channels", {
          method: "POST",
          body: JSON.stringify({ limit_count: 10 }),
        }),
        h.env,
        h.ctx,
      );
      expect(trendingResp.status).toBe(200);
      expect(trendingResp.headers.get("Cache-Control")).toBe("no-store");
      expect(trendingResp.headers.get("X-GoPlay-Cache")).toBe("PASS-THROUGH");

      // 4. Category M3U Proxy GET (200)
      const m3uResp = await worker.fetch(
        new Request("https://proxy.example/api/m3u/sports"),
        h.env,
        h.ctx,
      );
      expect(m3uResp.status).toBe(200);
      expect(m3uResp.headers.get("Content-Type")).toContain("application/vnd.apple.mpegurl");
      expect(m3uResp.headers.get("Cache-Control")).toBe("no-store");
      expect(m3uResp.headers.get("X-GoPlay-Cache")).toBe("PASS-THROUGH");
      expect(m3uResp.headers.get("ETag")).toBe('"m3u-1"');

      // 5. Durable Object presence batcher still works when caching is disabled
      const presenceResp = await worker.fetch(
        new Request("https://proxy.example/rest/v1/user_presence", {
          method: "POST",
          body: JSON.stringify({ device_id: "dev-1", status: "online" }),
        }),
        h.env,
        h.ctx,
      );
      expect(presenceResp.status).toBe(201);
      expect(presenceResp.headers.get("X-GoPlay-Cache")).toBe("DO-BUFFERED");
      expect(h.recordPresence).toHaveBeenCalledTimes(1);

      // 6. Purge endpoint is a safe no-op without KV writes
      const purgeResp = await worker.fetch(
        new Request("https://proxy.example/internal/purge", {
          method: "POST",
          headers: { "x-purge-secret": "purge-secret-123" },
          body: JSON.stringify({ scope: "categories" }),
        }),
        h.env,
        h.ctx,
      );
      expect(purgeResp.status).toBe(200);
      expect(await purgeResp.json()).toEqual({ ok: true, cache_disabled: true });

      // Assert ZERO KV reads/writes and ZERO Cache API reads/writes
      expect(h.kvGet).not.toHaveBeenCalled();
      expect(h.kvPut).not.toHaveBeenCalled();
      expect(h.kvDelete).not.toHaveBeenCalled();
      expect(h.cacheMatch).not.toHaveBeenCalled();
      expect(h.cachePut).not.toHaveBeenCalled();

      // Assert every upstream fetch passed cache: "no-store"
      for (const call of upstream.mock.calls) {
        const init = call[1] as RequestInit | undefined;
        expect(init?.cache).toBe("no-store");
      }
    } finally {
      vi.unstubAllGlobals();
    }
  });
});
