import { describe, expect, it } from "vitest";
import { shouldUseGreenPipeline, timingSafeStringEqual } from "../src/security";
import { resolveCategoryM3uCachePolicy, resolveReadCachePolicy } from "../src/cache_layer";
import type { WorkerEnv } from "../src/types";

const mockEnv = {
  M3U_CACHE_TTL_SECONDS: "86400",
  CATALOG_CACHE_TTL_SECONDS: "300",
  APP_SETTINGS_EDGE_TTL_SECONDS: "60",
} as WorkerEnv;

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
