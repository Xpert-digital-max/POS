-- Phase 2b (stage 1): owner / SaaS-admin sessions and token-checked RPCs.
-- Requires phase2_admin_pin.sql (verify_admin_pin) to be applied first.
-- Safe to run before the HTML is deployed: nothing existing is removed or revoked here.

create table if not exists public.owner_sessions (
  token uuid primary key default gen_random_uuid(),
  vendor_id text not null,
  role text not null check (role in ('owner','saas_admin')),
  line_uid text,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '12 hours'
);
create index if not exists owner_sessions_vendor_idx on public.owner_sessions (vendor_id);
alter table public.owner_sessions enable row level security;
revoke all on public.owner_sessions from anon, authenticated;

create table if not exists public.admin_audit_log (
  id bigint generated always as identity primary key,
  action text not null,
  vendor_id text,
  detail text,
  created_at timestamptz not null default now()
);
alter table public.admin_audit_log enable row level security;
revoke all on public.admin_audit_log from anon, authenticated;

-- Internal: token -> vendor id, or raise.
create or replace function public._owner_session_vendor(p_token uuid)
returns text language plpgsql stable security definer set search_path = public as $$
declare v text;
begin
  select vendor_id into v from public.owner_sessions where token = p_token and expires_at > now();
  if v is null then raise exception 'INVALID_OWNER_SESSION'; end if;
  return v;
end $$;
revoke all on function public._owner_session_vendor(uuid) from public, anon, authenticated;

-- Whole vendor row for the owner's own dashboard (includes line_token, which the owner may edit).
create or replace function public.owner_get_vendor(p_token uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_id text; v_row jsonb;
begin
  v_id := public._owner_session_vendor(p_token);
  select to_jsonb(v) into v_row from public.vendors v where v.id = v_id;
  return v_row;
end $$;

create or replace function public.owner_update_line_settings(p_token uuid, p_line_token text, p_liff_id text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id text;
begin
  v_id := public._owner_session_vendor(p_token);
  update public.vendors set line_token = p_line_token, liff_customer_id = p_liff_id where id = v_id;
  return true;
end $$;

create or replace function public.owner_save_branch_pins(p_token uuid, p_branch_id uuid, p_cashier text, p_kitchen text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_id text; v_c text := nullif(p_cashier,''); v_k text := nullif(p_kitchen,'');
begin
  v_id := public._owner_session_vendor(p_token);
  if v_c is not null and v_c !~ '^[0-9]{4}$' then raise exception 'INVALID_PIN'; end if;
  if v_k is not null and v_k !~ '^[0-9]{4}$' then raise exception 'INVALID_PIN'; end if;
  update public.branches set cashier_pin = v_c, kitchen_pin = v_k
   where id = p_branch_id and merchant_id = v_id;
  if not found then raise exception 'BRANCH_NOT_FOUND'; end if;
  return true;
end $$;

create or replace function public.owner_set_branch_password(p_token uuid, p_branch_id uuid, p_password text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare v_id text;
begin
  v_id := public._owner_session_vendor(p_token);
  if p_password is null or length(p_password) < 4 then raise exception 'PASSWORD_TOO_SHORT'; end if;
  update public.branches set staff_password_hash = crypt(p_password, gen_salt('bf'))
   where id = p_branch_id and merchant_id = v_id;
  if not found then raise exception 'BRANCH_NOT_FOUND'; end if;
  delete from public.branch_staff_sessions where branch_id = p_branch_id;
  return true;
end $$;

-- SaaS admin: open any merchant's back office for 2 hours (audited).
create or replace function public.admin_create_owner_session(p_admin_pin text, p_vendor_id text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_token uuid;
begin
  if not public.verify_admin_pin(p_admin_pin) then raise exception 'INVALID_ADMIN_PIN'; end if;
  if not exists (select 1 from public.vendors where id = p_vendor_id) then raise exception 'VENDOR_NOT_FOUND'; end if;
  insert into public.owner_sessions (vendor_id, role, expires_at)
  values (p_vendor_id, 'saas_admin', now() + interval '2 hours') returning token into v_token;
  insert into public.admin_audit_log (action, vendor_id, detail) values ('open_backoffice', p_vendor_id, 'saas admin session');
  return v_token;
end $$;

-- Browser-callable functions (each one checks its own token / admin PIN).
revoke all on function public.owner_get_vendor(uuid) from public;
revoke all on function public.owner_update_line_settings(uuid,text,text) from public;
revoke all on function public.owner_save_branch_pins(uuid,uuid,text,text) from public;
revoke all on function public.owner_set_branch_password(uuid,uuid,text) from public;
revoke all on function public.admin_create_owner_session(text,text) from public;
grant execute on function public.owner_get_vendor(uuid) to anon, authenticated;
grant execute on function public.owner_update_line_settings(uuid,text,text) to anon, authenticated;
grant execute on function public.owner_save_branch_pins(uuid,uuid,text,text) to anon, authenticated;
grant execute on function public.owner_set_branch_password(uuid,uuid,text) to anon, authenticated;
grant execute on function public.admin_create_owner_session(text,text) to anon, authenticated;
