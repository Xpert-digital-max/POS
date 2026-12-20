-- Phase 2a: move the admin PIN out of code (admin.html + 4 DB functions) into a hashed, locked table.
-- Order of operations (admin page is unavailable between steps 2 and 3, so do them back to back):
--   1. Merge this PR so the new admin.html is deployed.
--   2. Run PART A (below) in the Supabase SQL Editor.
--   3. Run PART B immediately, with YOUR OWN new passphrase (12+ characters). Never paste it in chat.
-- Until PART B runs, nobody can pass the admin check (fails closed).

-- ===================== PART A: structure and functions =====================
create table if not exists public.admin_settings (
  id int primary key check (id = 1),
  pin_hash text not null,
  updated_at timestamptz not null default now()
);
alter table public.admin_settings enable row level security;
revoke all on public.admin_settings from anon, authenticated;

-- Internal check. Sleeps on failure to slow guessing. Only the DB functions below call it.
create or replace function public.verify_admin_pin(p_pin text)
returns boolean
language plpgsql security definer
set search_path = public, extensions
as $$
declare v_hash text;
begin
  select pin_hash into v_hash from public.admin_settings where id = 1;
  if p_pin is null or v_hash is null or v_hash <> crypt(p_pin, v_hash) then
    perform pg_sleep(1.5);
    return false;
  end if;
  return true;
end;
$$;
revoke all on function public.verify_admin_pin(text) from public, anon, authenticated;

-- Login check for admin.html.
create or replace function public.admin_check_pin(p_pin text)
returns boolean
language sql security definer
set search_path = public, extensions
as $$ select public.verify_admin_pin(p_pin); $$;
revoke all on function public.admin_check_pin(text) from public;
grant execute on function public.admin_check_pin(text) to anon, authenticated;

-- Replace the hard-coded PIN comparison in the four admin_* functions.
do $mig$
declare r record; v_def text; v_new text;
begin
  for r in
    select p.oid, p.proname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in ('admin_approve_marketing_wallet_topup','admin_reject_marketing_wallet_topup',
                        'admin_complete_affiliate_withdrawal','admin_update_system_payment_account')
  loop
    v_def := pg_get_functiondef(r.oid);
    v_new := replace(v_def, 'p_admin_pin IS DISTINCT FROM ''9999''', 'NOT public.verify_admin_pin(p_admin_pin)');
    if v_new = v_def or v_new like '%9999%' then
      raise exception 'unexpected definition for %, aborting', r.proname;
    end if;
    execute v_new;
  end loop;
end
$mig$;

-- ===================== PART B: set your new admin passphrase =====================
-- Replace CHANGE_ME_12_OR_MORE_CHARS with your own passphrase, run, then do not save the query.
-- insert into public.admin_settings (id, pin_hash)
-- values (1, extensions.crypt('CHANGE_ME_12_OR_MORE_CHARS', extensions.gen_salt('bf')))
-- on conflict (id) do update set pin_hash = excluded.pin_hash, updated_at = now();
