/**
 * Constant-time string comparison using Web Crypto to prevent timing leaks
 * when verifying ADMIN_API_KEY and PURGE_SECRET headers.
 */
export function timingSafeStringEqual(provided: string | null | undefined, expected: string | undefined): boolean {
  if (!provided || !expected) return false;
  const encoder = new TextEncoder();
  const a = encoder.encode(provided);
  const b = encoder.encode(expected);
  if (a.byteLength !== b.byteLength) return false;

  if (typeof crypto?.subtle?.timingSafeEqual === "function") {
    return crypto.subtle.timingSafeEqual(a, b);
  }

  let diff = 0;
  for (let i = 0; i < a.byteLength; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

/**
 * Deterministic Blue-Green / Canary routing decision.
 * - "blue": direct pass-through to Supabase (zero edge cache / DO interception)
 * - "green": full edge cache + KV + Durable Object batching
 * - "canary": deterministic bucket based on device/IP hash vs CANARY_PERCENT
 */
export function shouldUseGreenPipeline(
  routingMode: string | undefined,
  canaryPercentRaw: string | undefined,
  request: Request
): boolean {
  const mode = (routingMode ?? "green").trim().toLowerCase();
  if (mode === "blue") return false;
  if (mode === "green") return true;

  if (mode === "canary") {
    const pct = Math.max(0, Math.min(100, Number.parseInt(canaryPercentRaw ?? "0", 10) || 0));
    if (pct <= 0) return false;
    if (pct >= 100) return true;

    const seed =
      request.headers.get("x-device-id") ||
      request.headers.get("cf-connecting-ip") ||
      "anonymous";
    let hash = 2166136261;
    for (let i = 0; i < seed.length; i++) {
      hash ^= seed.charCodeAt(i);
      hash = Math.imul(hash, 16777619);
    }
    const bucket = (hash >>> 0) % 100;
    return bucket < pct;
  }

  return true;
}

export function applyCorsHeaders(headers: Headers, request: Request): void {
  const origin = request.headers.get("Origin");
  headers.set("Access-Control-Allow-Origin", origin || "*");
  headers.set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS, HEAD");
  headers.set(
    "Access-Control-Allow-Headers",
    request.headers.get("Access-Control-Request-Headers") ||
      "apikey, authorization, content-type, prefer, x-client-info, x-device-id, x-admin-token, x-api-key, x-purge-secret, range"
  );
  headers.set("Access-Control-Max-Age", "86400");
}
