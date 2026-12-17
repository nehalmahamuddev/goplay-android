-- Migration: cloudflare_cache_purge_triggers (READY TO APPLY ONCE WORKER URL & PURGE_SECRET ARE SET)
-- Uses existing pg_net extension (v0.20.3) to asynchronously notify Cloudflare Worker /internal/purge
-- whenever categories (including m3u_url), app_settings, channels, hero_banners, or announcements change.
-- Zero schema change on existing tables.

CREATE OR REPLACE FUNCTION public.notify_cloudflare_cache_purge()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, vault, net
AS $function$
DECLARE
  worker_url text;
  purge_secret text;
  target_scope text := TG_ARGV[0];
  cat_id text := NULL;
  payload jsonb;
BEGIN
  SELECT decrypted_secret INTO worker_url
  FROM vault.decrypted_secrets
  WHERE name = 'cloudflare_purge_url'
  LIMIT 1;

  SELECT decrypted_secret INTO purge_secret
  FROM vault.decrypted_secrets
  WHERE name = 'cloudflare_purge_secret'
  LIMIT 1;

  IF worker_url IS NULL OR worker_url = '' OR purge_secret IS NULL OR purge_secret = '' THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  IF target_scope = 'categories' THEN
    cat_id := COALESCE(NEW.id, OLD.id);
  END IF;

  payload := jsonb_build_object(
    'scope', target_scope,
    'category_id', cat_id,
    'table', TG_TABLE_NAME,
    'op', TG_OP
  );

  PERFORM net.http_post(
    url := worker_url,
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-purge-secret', purge_secret
    ),
    body := payload
  );

  RETURN COALESCE(NEW, OLD);
EXCEPTION WHEN OTHERS THEN
  -- Never block DB writes if purge webhook fails
  RETURN COALESCE(NEW, OLD);
END;
$function$;

DROP TRIGGER IF EXISTS tr_cf_purge_categories ON public.categories;
CREATE TRIGGER tr_cf_purge_categories
  AFTER INSERT OR UPDATE OR DELETE ON public.categories
  FOR EACH ROW EXECUTE FUNCTION public.notify_cloudflare_cache_purge('categories');

DROP TRIGGER IF EXISTS tr_cf_purge_app_settings ON public.app_settings;
CREATE TRIGGER tr_cf_purge_app_settings
  AFTER INSERT OR UPDATE ON public.app_settings
  FOR EACH ROW EXECUTE FUNCTION public.notify_cloudflare_cache_purge('app_settings');

DROP TRIGGER IF EXISTS tr_cf_purge_channels ON public.channels;
CREATE TRIGGER tr_cf_purge_channels
  AFTER INSERT OR UPDATE OR DELETE ON public.channels
  FOR EACH STATEMENT EXECUTE FUNCTION public.notify_cloudflare_cache_purge('channels');

DROP TRIGGER IF EXISTS tr_cf_purge_hero_banners ON public.hero_banners;
CREATE TRIGGER tr_cf_purge_hero_banners
  AFTER INSERT OR UPDATE OR DELETE ON public.hero_banners
  FOR EACH STATEMENT EXECUTE FUNCTION public.notify_cloudflare_cache_purge('hero_banners');

DROP TRIGGER IF EXISTS tr_cf_purge_announcements ON public.announcements;
CREATE TRIGGER tr_cf_purge_announcements
  AFTER INSERT OR UPDATE OR DELETE ON public.announcements
  FOR EACH STATEMENT EXECUTE FUNCTION public.notify_cloudflare_cache_purge('announcements');
