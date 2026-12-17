-- Phase 1: non-breaking hardening for FoodX-Delivery-POS
-- Checked against the repo: no HTML page reads line_configs, and the table has 0 rows today.
-- Buckets: only images are uploaded (menu photos, payment slips).

-- 1) line_configs: holds LINE channel_access_token. Lock it to the service role only.
alter table public.line_configs enable row level security;
revoke all on public.line_configs from anon, authenticated;

-- 2) Storage: cap size and file type on the two public buckets.
update storage.buckets
set file_size_limit = 5242880,  -- 5 MB
    allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif','image/heic']
where id in ('slip-images','menu-images');

-- ROLLBACK (if something breaks):
-- alter table public.line_configs disable row level security;
-- grant all on public.line_configs to anon, authenticated;
-- update storage.buckets set file_size_limit = null, allowed_mime_types = null
--   where id in ('slip-images','menu-images');
