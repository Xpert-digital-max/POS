-- Phase 2c: server-side billing. Prices, days, quota and commission come from billing_plans (not the browser),
-- and subscription / quota / branch / referral-wallet changes are applied in one DB transaction.
-- Requires phase2b_owner_auth.sql. Safe to run before the new HTML/functions are deployed.

create table if not exists public.billing_plans (
  plan_id text primary key,
  kind text not null check (kind in ('subscription','branch','topup')),
  name text not null,
  days int,
  price numeric not null check (price > 0),
  commission numeric not null default 0,
  quota int not null default 0,
  plan_type text not null,
  slip_check_mode text not null default 'auto',
  is_active boolean not null default true
);
alter table public.billing_plans enable row level security;
revoke all on public.billing_plans from anon, authenticated;

-- Seeded from config.js (pricingPlans, branchPlans, topupPlans). Edit prices here from now on.
insert into public.billing_plans (plan_id, kind, name, days, price, commission, quota, plan_type) values
 ('basic_30','subscription','Basic 30 วัน',30,289,70,0,'basic'),
 ('basic_90','subscription','Basic 90 วัน',90,790,190,0,'basic'),
 ('basic_180','subscription','Basic 180 วัน',180,1490,350,0,'basic'),
 ('pro_30','subscription','Pro 30 วัน',30,389,100,200,'pro'),
 ('pro_90','subscription','Pro 90 วัน',90,1090,270,700,'pro'),
 ('pro_180','subscription','Pro 180 วัน',180,1990,500,1500,'pro'),
 ('rest_30','subscription','Restaurant Pro 30 วัน',30,589,150,150,'restaurant'),
 ('rest_90','subscription','Restaurant Pro 90 วัน',90,1690,420,500,'restaurant'),
 ('rest_180','subscription','Restaurant Pro 180 วัน',180,3190,800,1200,'restaurant'),
 ('branch_30','branch','Branch Add-on 30 วัน',30,289,70,0,'branch'),
 ('branch_90','branch','Branch Add-on 90 วัน',90,790,190,0,'branch'),
 ('branch_180','branch','Branch Add-on 180 วัน',180,1490,350,0,'branch'),
 ('topup_100','topup','Top-up 100 บิล',null,100,0,100,'topup'),
 ('topup_300','topup','Top-up 300 บิล',null,250,0,300,'topup'),
 ('topup_500','topup','Top-up 500 บิล',null,400,0,500,'topup')
on conflict (plan_id) do nothing;

-- One successful slip can only be used once (payment_transactions is empty today, so this cannot conflict).
create unique index if not exists payment_transactions_success_slip_uidx
  on public.payment_transactions (slip_url) where verification_status = 'success';

create or replace function public.apply_billing_payment(
  p_vendor_id text, p_kind text, p_plan_id text, p_branch_id uuid,
  p_slip_url text, p_amount_in_slip numeric, p_raw jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_plan public.billing_plans%rowtype;
  v_vendor public.vendors%rowtype;
  v_branch public.branches%rowtype;
  v_context text;
  v_base timestamptz; v_exp timestamptz;
  v_quota int; v_comm numeric := 0; v_restaurant boolean;
begin
  select * into v_plan from public.billing_plans where plan_id = p_plan_id and kind = p_kind and is_active;
  if not found then raise exception 'PLAN_NOT_FOUND'; end if;

  select * into v_vendor from public.vendors where id = p_vendor_id for update;
  if not found then raise exception 'VENDOR_NOT_FOUND'; end if;

  v_context := case p_kind when 'subscription' then 'SUBSCRIPTION_PAYMENT'
                           when 'topup' then 'QUOTA_TOPUP' else 'BRANCH_SUBSCRIPTION' end;

  if p_kind = 'branch' then
    select * into v_branch from public.branches where id = p_branch_id and merchant_id = p_vendor_id for update;
    if not found then raise exception 'BRANCH_NOT_FOUND'; end if;
  end if;

  begin
    insert into public.payment_transactions
      (vendor_id, branch_id, payment_context, amount_expected, amount_in_slip, slip_url, verification_status, is_duplicate, raw_response)
    values (p_vendor_id, p_branch_id, v_context, v_plan.price, p_amount_in_slip, p_slip_url, 'success', false, p_raw);
  exception when unique_violation then
    raise exception 'SLIP_ALREADY_USED';
  end;

  if p_kind = 'subscription' then
    v_base := greatest(now(), coalesce(v_vendor.subscription_expires_at, now()));
    v_exp := v_base + make_interval(days => v_plan.days);
    v_quota := coalesce(v_vendor.slip_quota, 0) + v_plan.quota;
    v_restaurant := (v_plan.plan_type = 'restaurant');
    update public.vendors set
      subscription_plan = v_plan.plan_id, subscription_days = v_plan.days,
      subscription_expires_at = v_exp, slip_check_mode = v_plan.slip_check_mode,
      is_subscription_active = true, slip_quota = v_quota, restaurant_mode_enabled = v_restaurant
    where id = p_vendor_id;
    if v_vendor.referrer_id is not null and v_plan.commission > 0 then
      v_comm := v_plan.commission;
      update public.vendors set wallet_balance = coalesce(wallet_balance, 0) + v_comm where id = v_vendor.referrer_id;
    end if;
  elsif p_kind = 'topup' then
    v_quota := coalesce(v_vendor.slip_quota, 0) + v_plan.quota;
    update public.vendors set slip_quota = v_quota where id = p_vendor_id;
  else
    v_base := greatest(now(), coalesce(v_branch.subscription_expires_at, now()));
    v_exp := v_base + make_interval(days => v_plan.days);
    update public.branches set subscription_expires_at = v_exp where id = p_branch_id;
  end if;

  return jsonb_build_object('kind', p_kind, 'plan_id', v_plan.plan_id, 'plan_name', v_plan.name,
    'price', v_plan.price, 'expires_at', v_exp, 'slip_quota', v_quota,
    'restaurant_mode_enabled', v_restaurant, 'commission', v_comm);
end $$;

revoke all on function public.apply_billing_payment(text,text,text,uuid,text,numeric,jsonb) from public, anon, authenticated;
grant execute on function public.apply_billing_payment(text,text,text,uuid,text,numeric,jsonb) to service_role;
