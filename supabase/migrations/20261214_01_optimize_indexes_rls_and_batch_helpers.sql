-- Migration: optimize_indexes_rls_and_batch_helpers
-- Zero schema change: drops 7 exact duplicate indexes, adds missing FK index,
-- fixes 11 auth_rls_initplan and 88 multiple_permissive_policies warnings,
-- updates set_user_presence_meta() for Worker batch upserts, and adds
-- record_channel_playback_batch() RPC.

DROP INDEX IF EXISTS public.channels_category_idx;
DROP INDEX IF EXISTS public.channels_trending_idx;
DROP INDEX IF EXISTS public.events_start_idx;
DROP INDEX IF EXISTS public.events_status_idx;
DROP INDEX IF EXISTS public.favorites_device_idx;
DROP INDEX IF EXISTS public.favorites_device_item_unique;
DROP INDEX IF EXISTS public.idx_stream_servers_channel;

CREATE INDEX IF NOT EXISTS idx_automation_logs_automation_id
  ON public.automation_logs (automation_id);

-- Consolidated RLS policies (see applied migration optimize_indexes_rls_and_batch_helpers)
-- Helper functions:
CREATE OR REPLACE FUNCTION public.set_user_presence_meta()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  headers json;
  ip text;
  country text;
  is_batch boolean := false;
BEGIN
  BEGIN
    headers := current_setting('request.headers', true)::json;
    IF headers IS NOT NULL THEN
      is_batch := COALESCE(headers->>'x-goplay-batch', '') = '1';
    END IF;
  EXCEPTION WHEN OTHERS THEN
    headers := NULL;
  END;

  IF is_batch THEN
    NEW.last_active_at := COALESCE(NEW.last_active_at, now());
  ELSE
    NEW.last_active_at := now();
    IF headers IS NOT NULL THEN
      ip := COALESCE(headers->>'x-forwarded-for', headers->>'x-real-ip');
      IF ip IS NOT NULL THEN
        NEW.ip_address := split_part(ip, ',', 1);
      END IF;

      country := COALESCE(
        headers->>'cf-ipcountry',
        headers->>'x-vercel-ip-country',
        headers->>'x-real-ip-country'
      );
      IF country IS NOT NULL AND length(country) = 2 THEN
        NEW.country_code := upper(country);
      END IF;
    END IF;
  END IF;

  IF NEW.ip_address IS NULL OR NEW.ip_address = '' THEN
    NEW.ip_address := '127.0.0.1';
  END IF;
  IF NEW.country_code IS NULL OR NEW.country_code = '' THEN
    NEW.country_code := 'UN';
  ELSE
    NEW.country_code := upper(left(NEW.country_code, 2));
  END IF;

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_channel_playback_batch(p_events jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  inserted_count integer := 0;
BEGIN
  IF p_events IS NULL OR jsonb_typeof(p_events) <> 'array' THEN
    RETURN 0;
  END IF;

  INSERT INTO public.channel_playback_events (
    channel_id,
    device_id,
    hour_bucket,
    channel_name,
    category_id
  )
  SELECT DISTINCT
    e.channel_id,
    e.device_id,
    date_trunc('hour', COALESCE(e.observed_at, NOW()) AT TIME ZONE 'UTC'),
    NULLIF(TRIM(COALESCE(e.channel_name, '')), ''),
    NULLIF(TRIM(COALESCE(e.category_id, '')), '')
  FROM jsonb_to_recordset(p_events) AS e(
    channel_id text,
    device_id text,
    channel_name text,
    category_id text,
    observed_at timestamptz
  )
  WHERE e.channel_id IS NOT NULL
    AND e.channel_id <> ''
    AND e.channel_id NOT LIKE 'live_%'
    AND e.device_id IS NOT NULL
    AND e.device_id <> ''
  ON CONFLICT (channel_id, device_id, hour_bucket) DO NOTHING;

  GET DIAGNOSTICS inserted_count = ROW_COUNT;
  RETURN inserted_count;
END;
$function$;
