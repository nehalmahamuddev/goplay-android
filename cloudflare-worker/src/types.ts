import type { PresenceAggregator } from "./presence_do";

export interface WorkerEnv {
  SUPABASE_URL: string;
  WORKER_CACHE_ENABLED?: string;
  ROUTING_MODE: string; // "blue" | "green" | "canary"
  CANARY_PERCENT: string;
  FLUSH_INTERVAL_MS: string;
  FLUSH_MAX_BATCH: string;
  OFFLINE_TTL_MS: string;
  M3U_CACHE_TTL_SECONDS: string;
  CATALOG_CACHE_TTL_SECONDS: string;
  TRENDING_CACHE_TTL_SECONDS: string;
  APP_SETTINGS_EDGE_TTL_SECONDS: string;

  // Secrets (set via `wrangler secret put`)
  SUPABASE_ANON_KEY?: string;
  SUPABASE_SERVICE_ROLE_KEY?: string;
  ADMIN_API_KEY?: string;
  PURGE_SECRET?: string;

  // Bindings
  GOPLAY_KV: KVNamespace;
  PRESENCE_HUB: DurableObjectNamespace<PresenceAggregator>;
}

export interface PresenceRecordInput {
  device_id: string;
  device_name?: string | null;
  os_version?: string | null;
  app_version?: string | null;
  status?: string | null;
  current_page?: string | null;
  current_channel_id?: string | null;
  current_channel_name?: string | null;
  current_event_id?: string | null;
  current_event_name?: string | null;
  ip_address?: string | null;
  country_code?: string | null;
  last_active_at?: string | null;
}

export interface PlaybackEventInput {
  p_channel_id: string;
  p_device_id: string;
  p_channel_name?: string | null;
  p_category_id?: string | null;
  observed_at?: string;
}

export interface LiveChannelStat {
  channel_id: string;
  channel_name: string;
  viewers: number;
}

export interface LiveStatsSnapshot {
  generated_at: string;
  offline_ttl_ms: number;
  total_active_users: number;
  watching_users: number;
  browsing_users: number;
  pending_presence_flush: number;
  pending_playback_flush: number;
  last_flush_at: string | null;
  last_flush_error: string | null;
  top_channels: LiveChannelStat[];
  countries: Record<string, number>;
  active_devices: Array<{
    device_id: string;
    device_name: string | null;
    app_version: string | null;
    status: string;
    current_page: string | null;
    current_channel_id: string | null;
    current_channel_name: string | null;
    current_event_name: string | null;
    country_code: string;
    last_active_at: string;
  }>;
}

export interface FlushResult {
  flushed_presence: number;
  flushed_playback: number;
  skipped: boolean;
  error?: string;
}
