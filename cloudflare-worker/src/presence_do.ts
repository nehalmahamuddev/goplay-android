import { DurableObject } from "cloudflare:workers";
import type {
  FlushResult,
  LiveChannelStat,
  LiveStatsSnapshot,
  PlaybackEventInput,
  PresenceRecordInput,
  WorkerEnv,
} from "./types";

interface PresenceSqlRow {
  [key: string]: SqlStorageValue;
  device_id: string;
  device_name: string | null;
  os_version: string | null;
  app_version: string | null;
  status: string;
  current_page: string | null;
  current_channel_id: string | null;
  current_channel_name: string | null;
  current_event_id: string | null;
  current_event_name: string | null;
  ip_address: string;
  country_code: string;
  last_active_at: string;
  last_seen_ms: number;
  dirty: number;
}

interface PlaybackSqlRow {
  [key: string]: SqlStorageValue;
  channel_id: string;
  device_id: string;
  hour_bucket: string;
  channel_name: string | null;
  category_id: string | null;
  observed_at: string;
}

const MAX_RETAIN_MS = 24 * 60 * 60 * 1000; // Prune local DO state older than 24h after flush
const RETRY_DELAY_MS = 60 * 1000; // Retry failed Supabase flush after 60s

/**
 * PresenceAggregator Durable Object (SQLite-backed).
 *
 * Buffers high-frequency user_presence heartbeats and channel_playback_events at the edge,
 * serves real-time dashboard analytics with zero DB reads, and flushes dirty records
 * to Supabase in compact batches on a scheduled Alarm.
 */
export class PresenceAggregator extends DurableObject<WorkerEnv> {
  private lastFlushAt: string | null = null;
  private lastFlushError: string | null = null;
  private isFlushing = false;

  constructor(ctx: DurableObjectState, env: WorkerEnv) {
    super(ctx, env);
    this.ctx.blockConcurrencyWhile(async () => {
      this.ctx.storage.sql.exec(`
        CREATE TABLE IF NOT EXISTS presence_state (
          device_id TEXT PRIMARY KEY,
          device_name TEXT,
          os_version TEXT,
          app_version TEXT,
          status TEXT NOT NULL DEFAULT 'online',
          current_page TEXT,
          current_channel_id TEXT,
          current_channel_name TEXT,
          current_event_id TEXT,
          current_event_name TEXT,
          ip_address TEXT NOT NULL DEFAULT '127.0.0.1',
          country_code TEXT NOT NULL DEFAULT 'UN',
          last_active_at TEXT NOT NULL,
          last_seen_ms INTEGER NOT NULL,
          dirty INTEGER NOT NULL DEFAULT 1
        );

        CREATE INDEX IF NOT EXISTS idx_presence_state_seen
          ON presence_state (last_seen_ms);

        CREATE INDEX IF NOT EXISTS idx_presence_state_dirty
          ON presence_state (dirty);

        CREATE TABLE IF NOT EXISTS playback_queue (
          channel_id TEXT NOT NULL,
          device_id TEXT NOT NULL,
          hour_bucket TEXT NOT NULL,
          channel_name TEXT,
          category_id TEXT,
          observed_at TEXT NOT NULL,
          PRIMARY KEY (channel_id, device_id, hour_bucket)
        );
      `);
    });
  }

  private getFlushIntervalMs(): number {
    const parsed = Number.parseInt(this.env.FLUSH_INTERVAL_MS ?? "180000", 10);
    return Number.isFinite(parsed) && parsed >= 15000 ? parsed : 180000;
  }

  private getFlushMaxBatch(): number {
    const parsed = Number.parseInt(this.env.FLUSH_MAX_BATCH ?? "200", 10);
    return Number.isFinite(parsed) && parsed >= 10 ? parsed : 200;
  }

  private getOfflineTtlMs(): number {
    const parsed = Number.parseInt(this.env.OFFLINE_TTL_MS ?? "300000", 10);
    return Number.isFinite(parsed) && parsed >= 30000 ? parsed : 300000;
  }

  private async ensureAlarmScheduled(delayMs?: number): Promise<void> {
    const existing = await this.ctx.storage.getAlarm();
    const target = Date.now() + (delayMs ?? this.getFlushIntervalMs());
    if (existing === null || (delayMs !== undefined && existing > target)) {
      await this.ctx.storage.setAlarm(target);
    }
  }

  private countPendingItems(): { presence: number; playback: number } {
    const pRow = this.ctx.storage.sql
      .exec<{ cnt: number }>("SELECT COUNT(*) AS cnt FROM presence_state WHERE dirty = 1")
      .one();
    const eRow = this.ctx.storage.sql
      .exec<{ cnt: number }>("SELECT COUNT(*) AS cnt FROM playback_queue")
      .one();
    return {
      presence: Number(pRow.cnt ?? 0),
      playback: Number(eRow.cnt ?? 0),
    };
  }

  /**
   * Buffers one or more presence records into DO SQLite and ensures a batch alarm is scheduled.
   */
  async recordPresence(
    records: PresenceRecordInput[],
    clientIp: string,
    countryCode: string
  ): Promise<{ buffered: number }> {
    const nowMs = Date.now();
    const nowIso = new Date(nowMs).toISOString();
    let buffered = 0;

    for (const raw of records) {
      const deviceId = typeof raw.device_id === "string" ? raw.device_id.trim() : "";
      if (!deviceId) continue;

      const ip =
        (typeof raw.ip_address === "string" && raw.ip_address.trim() !== ""
          ? raw.ip_address.trim()
          : clientIp) || "127.0.0.1";
      const country =
        (typeof raw.country_code === "string" && raw.country_code.trim().length === 2
          ? raw.country_code.trim().toUpperCase()
          : countryCode.toUpperCase()) || "UN";
      const status =
        typeof raw.status === "string" && raw.status.trim() !== "" ? raw.status.trim() : "online";

      this.ctx.storage.sql.exec(
        `
        INSERT INTO presence_state (
          device_id, device_name, os_version, app_version, status,
          current_page, current_channel_id, current_channel_name,
          current_event_id, current_event_name,
          ip_address, country_code, last_active_at, last_seen_ms, dirty
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
        ON CONFLICT(device_id) DO UPDATE SET
          device_name = COALESCE(excluded.device_name, presence_state.device_name),
          os_version = COALESCE(excluded.os_version, presence_state.os_version),
          app_version = COALESCE(excluded.app_version, presence_state.app_version),
          status = excluded.status,
          current_page = excluded.current_page,
          current_channel_id = excluded.current_channel_id,
          current_channel_name = excluded.current_channel_name,
          current_event_id = excluded.current_event_id,
          current_event_name = excluded.current_event_name,
          ip_address = excluded.ip_address,
          country_code = excluded.country_code,
          last_active_at = excluded.last_active_at,
          last_seen_ms = excluded.last_seen_ms,
          dirty = 1
        `,
        deviceId,
        raw.device_name ?? null,
        raw.os_version ?? null,
        raw.app_version ?? null,
        status,
        raw.current_page ?? null,
        raw.current_channel_id ?? null,
        raw.current_channel_name ?? null,
        raw.current_event_id ?? null,
        raw.current_event_name ?? null,
        ip,
        country,
        nowIso,
        nowMs
      );
      buffered++;
    }

    if (buffered > 0) {
      const pending = this.countPendingItems();
      if (pending.presence + pending.playback >= this.getFlushMaxBatch()) {
        this.ctx.waitUntil(this.flushToSupabase());
      } else {
        await this.ensureAlarmScheduled();
      }
    }

    return { buffered };
  }

  /**
   * Deduplicates & buffers a verified playback event (per device + channel + UTC hour bucket).
   */
  async recordPlayback(event: PlaybackEventInput): Promise<{ buffered: boolean }> {
    const channelId = typeof event.p_channel_id === "string" ? event.p_channel_id.trim() : "";
    const deviceId = typeof event.p_device_id === "string" ? event.p_device_id.trim() : "";

    if (!channelId || !deviceId || channelId.startsWith("live_")) {
      return { buffered: false };
    }

    const now = new Date();
    const hourDate = new Date(
      Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate(), now.getUTCHours(), 0, 0, 0)
    );
    const hourBucket = hourDate.toISOString();
    const observedAt = now.toISOString();

    this.ctx.storage.sql.exec(
      `
      INSERT OR IGNORE INTO playback_queue (
        channel_id, device_id, hour_bucket, channel_name, category_id, observed_at
      ) VALUES (?, ?, ?, ?, ?, ?)
      `,
      channelId,
      deviceId,
      hourBucket,
      event.p_channel_name?.trim() || null,
      event.p_category_id?.trim() || null,
      observedAt
    );

    const pending = this.countPendingItems();
    if (pending.presence + pending.playback >= this.getFlushMaxBatch()) {
      this.ctx.waitUntil(this.flushToSupabase());
    } else {
      await this.ensureAlarmScheduled();
    }

    return { buffered: true };
  }

  /**
   * Returns real-time dashboard analytics directly from DO SQLite (zero Supabase DB reads).
   */
  async getLiveStats(overrideOfflineTtlMs?: number): Promise<LiveStatsSnapshot> {
    const ttlMs = overrideOfflineTtlMs ?? this.getOfflineTtlMs();
    const cutoffMs = Date.now() - ttlMs;

    const activeRows = this.ctx.storage.sql
      .exec<PresenceSqlRow>(
        `
        SELECT * FROM presence_state
        WHERE last_seen_ms >= ? AND status <> 'offline'
        ORDER BY last_seen_ms DESC
        LIMIT 500
        `,
        cutoffMs
      )
      .toArray();

    const channelMap = new Map<string, LiveChannelStat>();
    const countries: Record<string, number> = {};
    let watchingUsers = 0;

    for (const row of activeRows) {
      const country = row.country_code || "UN";
      countries[country] = (countries[country] ?? 0) + 1;

      if (row.status === "watching" && row.current_channel_id) {
        watchingUsers++;
        const existing = channelMap.get(row.current_channel_id);
        if (existing) {
          existing.viewers += 1;
        } else {
          channelMap.set(row.current_channel_id, {
            channel_id: row.current_channel_id,
            channel_name: row.current_channel_name || row.current_channel_id,
            viewers: 1,
          });
        }
      }
    }

    const topChannels = Array.from(channelMap.values()).sort((a, b) => b.viewers - a.viewers);
    const pending = this.countPendingItems();

    return {
      generated_at: new Date().toISOString(),
      offline_ttl_ms: ttlMs,
      total_active_users: activeRows.length,
      watching_users: watchingUsers,
      browsing_users: Math.max(0, activeRows.length - watchingUsers),
      pending_presence_flush: pending.presence,
      pending_playback_flush: pending.playback,
      last_flush_at: this.lastFlushAt,
      last_flush_error: this.lastFlushError,
      top_channels: topChannels,
      countries,
      active_devices: activeRows.map((r) => ({
        device_id: r.device_id,
        device_name: r.device_name,
        app_version: r.app_version,
        status: r.status,
        current_page: r.current_page,
        current_channel_id: r.current_channel_id,
        current_channel_name: r.current_channel_name,
        current_event_name: r.current_event_name,
        country_code: r.country_code,
        last_active_at: r.last_active_at,
      })),
    };
  }

  /**
   * Manually triggers an immediate batch flush to Supabase.
   */
  async flushNow(): Promise<FlushResult> {
    return this.flushToSupabase();
  }

  /**
   * Cloudflare DO Alarm handler: flushes accumulated presence & playback rows in batch.
   */
  override async alarm(): Promise<void> {
    await this.flushToSupabase();
  }

  private async flushToSupabase(): Promise<FlushResult> {
    if (this.isFlushing) {
      return { flushed_presence: 0, flushed_playback: 0, skipped: true };
    }

    const apiKey = this.env.SUPABASE_SERVICE_ROLE_KEY || this.env.SUPABASE_ANON_KEY;
    if (!apiKey || !this.env.SUPABASE_URL) {
      this.lastFlushError = "Missing SUPABASE_URL or SUPABASE API key secret";
      return {
        flushed_presence: 0,
        flushed_playback: 0,
        skipped: true,
        error: this.lastFlushError,
      };
    }

    this.isFlushing = true;
    let flushedPresence = 0;
    let flushedPlayback = 0;

    try {
      const dirtyPresence = this.ctx.storage.sql
        .exec<PresenceSqlRow>("SELECT * FROM presence_state WHERE dirty = 1 LIMIT 500")
        .toArray();

      const pendingPlayback = this.ctx.storage.sql
        .exec<PlaybackSqlRow>("SELECT * FROM playback_queue LIMIT 500")
        .toArray();

      if (dirtyPresence.length === 0 && pendingPlayback.length === 0) {
        return { flushed_presence: 0, flushed_playback: 0, skipped: true };
      }

      const baseUrl = this.env.SUPABASE_URL.replace(/\/+$/, "");
      const baseHeaders = {
        apikey: apiKey,
        Authorization: `Bearer ${apiKey}`,
        "Content-Type": "application/json",
      };

      // 1. Batch Upsert user_presence (single HTTP call with x-goplay-batch: 1)
      if (dirtyPresence.length > 0) {
        const snapshotTimestamps = new Map<string, number>();
        const payload = dirtyPresence.map((row) => {
          snapshotTimestamps.set(row.device_id, row.last_seen_ms);
          return {
            device_id: row.device_id,
            device_name: row.device_name,
            os_version: row.os_version,
            app_version: row.app_version,
            status: row.status,
            current_page: row.current_page,
            current_channel_id: row.current_channel_id,
            current_channel_name: row.current_channel_name,
            current_event_id: row.current_event_id,
            current_event_name: row.current_event_name,
            ip_address: row.ip_address,
            country_code: row.country_code,
            last_active_at: row.last_active_at,
          };
        });

        const res = await fetch(`${baseUrl}/rest/v1/user_presence?on_conflict=device_id`, {
          method: "POST",
          headers: {
            ...baseHeaders,
            Prefer: "resolution=merge-duplicates,return=minimal",
            "x-goplay-batch": "1",
          },
          body: JSON.stringify(payload),
        });

        if (!res.ok) {
          const errText = await res.text();
          throw new Error(`Supabase user_presence batch failed (${res.status}): ${errText.slice(0, 300)}`);
        }

        // Mark only unchanged rows as clean (if a newer heartbeat arrived mid-flight, keep dirty = 1)
        for (const [deviceId, seenMs] of snapshotTimestamps.entries()) {
          this.ctx.storage.sql.exec(
            "UPDATE presence_state SET dirty = 0 WHERE device_id = ? AND last_seen_ms = ?",
            deviceId,
            seenMs
          );
        }
        flushedPresence = dirtyPresence.length;
      }

      // 2. Batch Insert channel_playback_events via single RPC call
      if (pendingPlayback.length > 0) {
        const eventsPayload = pendingPlayback.map((ev) => ({
          channel_id: ev.channel_id,
          device_id: ev.device_id,
          channel_name: ev.channel_name,
          category_id: ev.category_id,
          observed_at: ev.observed_at,
        }));

        const res = await fetch(`${baseUrl}/rest/v1/rpc/record_channel_playback_batch`, {
          method: "POST",
          headers: baseHeaders,
          body: JSON.stringify({ p_events: eventsPayload }),
        });

        if (!res.ok) {
          const errText = await res.text();
          throw new Error(`Supabase playback batch RPC failed (${res.status}): ${errText.slice(0, 300)}`);
        }

        for (const ev of pendingPlayback) {
          this.ctx.storage.sql.exec(
            "DELETE FROM playback_queue WHERE channel_id = ? AND device_id = ? AND hour_bucket = ?",
            ev.channel_id,
            ev.device_id,
            ev.hour_bucket
          );
        }
        flushedPlayback = pendingPlayback.length;
      }

      // Prune clean presence rows older than 24 hours
      const pruneCutoff = Date.now() - MAX_RETAIN_MS;
      this.ctx.storage.sql.exec(
        "DELETE FROM presence_state WHERE dirty = 0 AND last_seen_ms < ?",
        pruneCutoff
      );

      this.lastFlushAt = new Date().toISOString();
      this.lastFlushError = null;

      // If more dirty items remain (or arrived during flush), schedule next alarm
      const remaining = this.countPendingItems();
      if (remaining.presence > 0 || remaining.playback > 0) {
        await this.ensureAlarmScheduled();
      }

      return {
        flushed_presence: flushedPresence,
        flushed_playback: flushedPlayback,
        skipped: false,
      };
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      this.lastFlushError = message;
      console.error(JSON.stringify({ event: "do_flush_error", error: message }));
      // Reschedule retry so buffered events are never dropped
      await this.ctx.storage.setAlarm(Date.now() + RETRY_DELAY_MS);
      return {
        flushed_presence: flushedPresence,
        flushed_playback: flushedPlayback,
        skipped: false,
        error: message,
      };
    } finally {
      this.isFlushing = false;
    }
  }
}
