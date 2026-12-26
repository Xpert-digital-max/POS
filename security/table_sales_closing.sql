-- Run after table_bill_discounts.sql and catalog_rounding_upgrade.sql.
-- Privileged mutations are invoker RPCs, callable only by the validated sales-admin Edge function.
alter table public.table_sessions add column if not exists reporting_closed_at timestamptz;
alter table public.table_sessions add column if not exists report_close_source text;
alter table public.table_sessions add column if not exists closure_kind text;
alter table public.table_sessions add column if not exists closing_reason text;
create table public.table_sales_closings (
 id uuid primary key default gen_random_uuid(),vendor_id text not null references public.vendors(id),branch_id uuid not null references public.branches(id),
 business_day date not null,closed_at timestamptz not null default now(),actor text not null,snapshot jsonb not null,
 request_id uuid not null unique
);
create table public.table_receivables (
 id uuid primary key default gen_random_uuid(),vendor_id text not null references public.vendors(id),branch_id uuid not null references public.branches(id),
 table_session_id uuid not null unique references public.table_sessions(id),debtor_name text not null,contact text not null default '',due_date date,
 principal numeric(14,2) not null check(principal>0),paid_amount numeric(14,2) not null default 0 check(paid_amount>=0 and paid_amount<=principal),
 created_at timestamptz not null default now(),legacy boolean not null default false,info_history jsonb not null default '[]'::jsonb
);
create table public.table_receivable_payments (
 id uuid primary key default gen_random_uuid(),vendor_id text not null references public.vendors(id),receivable_id uuid not null references public.table_receivables(id),
 amount numeric(14,2) not null check(amount>0),method text not null check(method in('cash','transfer')),received_at timestamptz not null default now(),actor text not null,
 request_id uuid not null unique
);
alter table public.table_sessions add column if not exists sales_closing_id uuid references public.table_sales_closings(id);
create index table_sessions_report_close on public.table_sessions(vendor_id,reporting_closed_at);
create index table_receivables_vendor_branch on public.table_receivables(vendor_id,branch_id);
create index table_sales_closings_vendor_day on public.table_sales_closings(vendor_id,business_day);
alter table public.table_sales_closings enable row level security;
alter table public.table_receivables enable row level security;
alter table public.table_receivable_payments enable row level security;
revoke all on public.table_sales_closings,public.table_receivables,public.table_receivable_payments from public,anon,authenticated;
grant all on public.table_sales_closings,public.table_receivables,public.table_receivable_payments to service_role;

create or replace function public.pos_bill_report_guard() returns trigger language plpgsql security invoker set search_path='' as $$
begin
 if current_user not in('postgres','service_role','supabase_admin') then
  if TG_OP='INSERT' then
   if new.reporting_closed_at is not null or new.closure_kind is not null or new.report_close_source is not null or new.sales_closing_id is not null or coalesce(new.is_eod_closed,false) then raise exception 'Report fields are server managed';end if;
  elsif (new.reporting_closed_at,new.closure_kind,new.report_close_source,new.sales_closing_id,new.closing_reason,new.is_eod_closed) is distinct from
    (old.reporting_closed_at,old.closure_kind,old.report_close_source,old.sales_closing_id,old.closing_reason,old.is_eod_closed) then raise exception 'Report fields are server managed';end if;
 end if;
 if TG_OP='UPDATE' then
  if old.sales_closing_id is not null and (new.session_status,new.payment_status,new.payment_method,new.bill_amount,new.closed_at,new.reporting_closed_at,new.sales_closing_id,new.vendor_id,new.branch_id,new.table_id,new.opened_at,new.created_at) is distinct from
    (old.session_status,old.payment_status,old.payment_method,old.bill_amount,old.closed_at,old.reporting_closed_at,old.sales_closing_id,old.vendor_id,old.branch_id,old.table_id,old.opened_at,old.created_at) then raise exception 'บิลนี้ปิดรอบแล้ว ไม่สามารถเปิดใหม่หรือแก้ยอด';end if;
  if old.payment_status='credit' and (new.payment_status,new.session_status,new.bill_amount) is distinct from (old.payment_status,old.session_status,old.bill_amount) then raise exception 'กรุณารับชำระหนี้ผ่านบัญชีลูกหนี้';end if;
  if old.session_status not in('closed','cancelled','canceled','rejected') and new.session_status in('closed','cancelled','canceled','rejected') then
   new.closed_at=coalesce(new.closed_at,now());
   new.reporting_closed_at=coalesce(new.reporting_closed_at,new.closed_at);
   new.report_close_source=coalesce(new.report_close_source,'actual_close');
   new.closure_kind=coalesce(new.closure_kind,case when new.session_status in('cancelled','canceled','rejected') then 'cancelled' when new.payment_status='credit' then 'credit' else 'sale' end);
  end if;
 end if;
 return new;
end $$;
revoke all on function public.pos_bill_report_guard() from public,anon,authenticated;
create trigger z_pos_bill_report_guard before insert or update on public.table_sessions for each row execute function public.pos_bill_report_guard();

create or replace function public.pos_bill_delete_guard() returns trigger language plpgsql security invoker set search_path='' as $$
begin
 if old.sales_closing_id is not null or old.payment_status='credit' then raise exception 'บิลปิดรอบ/เครดิตต้องเก็บประวัติ ไม่สามารถลบ';end if;
 return old;
end $$;
revoke all on function public.pos_bill_delete_guard() from public,anon,authenticated;
create trigger z_pos_bill_delete_guard before delete on public.table_sessions for each row execute function public.pos_bill_delete_guard();

create or replace function public.pos_resolve_bill(p_vendor text,p_branch uuid,p_session uuid,p_revision integer,p_kind text,p_debtor text,p_contact text,p_due date,p_reason text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare s public.table_sessions; main uuid; effective uuid;
begin
 select id into main from public.branches where merchant_id=p_vendor order by (branch_name='สาขาหลัก') desc,id limit 1;
 select * into s from public.table_sessions where id=p_session and vendor_id=p_vendor for update;
 if not found then raise exception 'ไม่พบบิล';end if;
 select coalesce(s.branch_id,t.branch_id,main) into effective from (select 1) x left join public.restaurant_tables t on t.id=s.table_id;
 if effective is distinct from p_branch then raise exception 'บิลคนละสาขา';end if;
 if s.session_status in('closed','cancelled','canceled','rejected') or s.sales_closing_id is not null or s.discount_revision<>p_revision or coalesce(s.payment_status,'unpaid') not in('unpaid','') then raise exception 'บิลเปลี่ยนแล้วหรือมีการชำระ/รอตรวจสลิป กรุณาโหลดใหม่';end if;
 if p_kind='credit' then
  if s.bill_amount<=0 or length(trim(coalesce(p_debtor,'')))<1 or length(trim(coalesce(p_contact,'')))<1 or p_due is null then raise exception 'กรอกชื่อลูกหนี้ ช่องทางติดต่อ และวันครบกำหนด';end if;
  insert into public.table_receivables(vendor_id,branch_id,table_session_id,debtor_name,contact,due_date,principal) values(p_vendor,p_branch,s.id,trim(p_debtor),trim(p_contact),p_due,s.bill_amount);
 elsif p_kind='empty' then
  if s.bill_amount<>0 or exists(select 1 from public.table_orders where table_session_id=s.id) then raise exception 'โต๊ะนี้มีรายการอาหาร ให้รับชำระ/เครดิต/ยกเลิกแทน';end if;
 elsif p_kind='cancelled' then
  if length(trim(coalesce(p_reason,'')))<1 then raise exception 'กรอกเหตุผลยกเลิก';end if;
 else raise exception 'ประเภทการปิดไม่ถูกต้อง';end if;
 update public.table_sessions set session_status=case when p_kind='credit' then 'closed' else 'cancelled' end,payment_status=case when p_kind='credit' then 'credit' else payment_status end,
 closure_kind=p_kind,closing_reason=p_reason,closed_at=now(),reporting_closed_at=now(),report_close_source='actual_close' where id=s.id;
 update public.table_service_requests set status='completed' where table_session_id=s.id and status not in('completed','cancelled','rejected');
 return jsonb_build_object('id',s.id,'kind',p_kind);
end $$;

create or replace function public.pos_update_debtor(p_vendor text,p_branch uuid,p_id uuid,p_name text,p_contact text,p_due date,p_actor text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare r public.table_receivables;
begin
 select * into r from public.table_receivables where id=p_id and vendor_id=p_vendor and branch_id=p_branch for update;
 if not found then raise exception 'ไม่พบลูกหนี้';end if;
 if length(trim(coalesce(p_name,''))) not between 1 and 200 or length(trim(coalesce(p_contact,''))) not between 1 and 200 or p_due is null then raise exception 'กรอกชื่อลูกหนี้ ติดต่อ และวันครบกำหนด';end if;
 update public.table_receivables set debtor_name=trim(p_name),contact=trim(p_contact),due_date=p_due,
 info_history=info_history||jsonb_build_array(jsonb_build_object('at',now(),'actor',p_actor,'previous_name',r.debtor_name,'previous_contact',r.contact,'previous_due',r.due_date)) where id=r.id returning * into r;
 return to_jsonb(r);
end $$;
revoke all on function public.pos_update_debtor(text,uuid,uuid,text,text,date,text) from public,anon,authenticated;
grant execute on function public.pos_update_debtor(text,uuid,uuid,text,text,date,text) to service_role;

create or replace function public.pos_collect_receivable(p_vendor text,p_branch uuid,p_id uuid,p_amount numeric,p_method text,p_actor text,p_request uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare r public.table_receivables; previous public.table_receivable_payments;
begin
 select * into r from public.table_receivables where id=p_id and vendor_id=p_vendor and branch_id=p_branch for update;
 if not found then raise exception 'ไม่พบลูกหนี้';end if;
 select * into previous from public.table_receivable_payments where request_id=p_request;
 if found then
  if previous.receivable_id<>p_id or previous.amount<>p_amount or previous.method<>p_method then raise exception 'คำขอซ้ำแต่ข้อมูลต่างกัน';end if;
  return to_jsonb(previous);
 end if;
 if p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) or p_amount>r.principal-r.paid_amount or p_method not in('cash','transfer') then raise exception 'ยอดรับชำระหนี้/วิธีชำระไม่ถูกต้อง';end if;
 insert into public.table_receivable_payments(vendor_id,receivable_id,amount,method,actor,request_id) values(p_vendor,r.id,p_amount,p_method,p_actor,p_request) returning * into previous;
 update public.table_receivables set paid_amount=paid_amount+p_amount where id=r.id;
 return to_jsonb(previous);
end $$;

create or replace function public.pos_close_sales_day(p_vendor text,p_branch uuid,p_day date,p_actor text,p_request uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare main uuid; cutoff timestamptz; pending integer; ids uuid[]; snap jsonb; result public.table_sales_closings;
begin
 if p_day is null or p_day>((now() at time zone 'Asia/Bangkok')-interval '6 hours')::date then raise exception 'ไม่สามารถปิดวันขายล่วงหน้า';end if;
 if not exists(select 1 from public.branches where id=p_branch and merchant_id=p_vendor) then raise exception 'ไม่พบสาขา';end if;
 perform pg_advisory_xact_lock(hashtextextended(p_vendor||p_branch::text,0));
 select * into result from public.table_sales_closings where request_id=p_request;
 if found then
  if result.vendor_id<>p_vendor or result.branch_id<>p_branch or result.business_day<>p_day then raise exception 'คำขอซ้ำแต่ข้อมูลต่างกัน';end if;
  return to_jsonb(result);
 end if;
 select id into main from public.branches where merchant_id=p_vendor order by (branch_name='สาขาหลัก') desc,id limit 1;
 cutoff=least(now(),(p_day+1+time '06:00') at time zone 'Asia/Bangkok');
 -- Lock every existing eligible row, including terminal rows, before checking unresolved states.
 perform s.id from public.table_sessions s left join public.restaurant_tables t on t.id=s.table_id
 where s.vendor_id=p_vendor and coalesce(s.branch_id,t.branch_id,main)=p_branch and coalesce(s.opened_at,s.created_at)<cutoff order by s.id for update of s;
 select count(*) into pending from public.table_sessions s left join public.restaurant_tables t on t.id=s.table_id
 where s.vendor_id=p_vendor and coalesce(s.branch_id,t.branch_id,main)=p_branch and coalesce(s.opened_at,s.created_at)<cutoff
 and (s.session_status not in('closed','cancelled','canceled','rejected') or (s.session_status='closed' and coalesce(s.payment_status,'') not in('paid','verified','paid_cash','paid_transfer','credit')));
 if pending>0 then raise exception 'ยังมี % บิลที่ต้องรับเงิน/ปิดเครดิต/ยกเลิกก่อนปิดวัน',pending;end if;
 if exists(select 1 from public.table_sessions s left join public.restaurant_tables t on t.id=s.table_id where s.vendor_id=p_vendor and coalesce(s.branch_id,t.branch_id,main)=p_branch and coalesce(s.opened_at,s.created_at)<cutoff and coalesce(s.reporting_closed_at,s.closed_at) is null and s.sales_closing_id is null) then raise exception 'มีบิลเก่าไม่มีวันปิด ต้องจัดประวัติก่อนปิดวัน';end if;
 select array_agg(s.id order by s.id),jsonb_build_object('count',count(*),'paid_count',count(*)filter(where s.session_status='closed' and s.payment_status in('paid','verified','paid_cash','paid_transfer')),
 'paid',coalesce(sum(s.bill_amount)filter(where s.session_status='closed' and s.payment_status in('paid','verified','paid_cash','paid_transfer')),0),
 'credit',coalesce(sum(s.bill_amount)filter(where s.closure_kind='credit'),0),'cancelled_count',count(*)filter(where s.session_status in('cancelled','canceled','rejected') and s.closure_kind is distinct from 'empty'),'empty_count',count(*)filter(where s.closure_kind='empty')) into ids,snap
 from public.table_sessions s left join public.restaurant_tables t on t.id=s.table_id where s.vendor_id=p_vendor and coalesce(s.branch_id,t.branch_id,main)=p_branch and s.sales_closing_id is null
 and ((coalesce(s.reporting_closed_at,s.closed_at) at time zone 'Asia/Bangkok')-interval '6 hours')::date=p_day and coalesce(s.reporting_closed_at,s.closed_at)<cutoff;
 if coalesce(array_length(ids,1),0)=0 then raise exception 'ไม่มีบิลใหม่ให้ปิดรอบในวันขายนี้';end if;
 snap=snap||jsonb_build_object('bill_ids',to_jsonb(ids),'cutoff',cutoff);
 insert into public.table_sales_closings(vendor_id,branch_id,business_day,actor,snapshot,request_id) values(p_vendor,p_branch,p_day,p_actor,snap,p_request) returning * into result;
 update public.table_sessions set sales_closing_id=result.id,is_eod_closed=true where id=any(ids);
 return to_jsonb(result);
end $$;

-- One-off owner review workflow; optimistic snapshots prevent repairing a bill that changed after preview.
create or replace function public.pos_repair_legacy_bills(p_vendor text,p_rows jsonb,p_allow_credit boolean)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare x jsonb;s public.table_sessions;main uuid;bid uuid;n integer=0;start_today timestamptz;
begin
 if jsonb_typeof(p_rows)<>'array' or jsonb_array_length(p_rows)>1000 then raise exception 'ข้อมูลตรวจทานไม่ถูกต้อง';end if;
 start_today=((((now() at time zone 'Asia/Bangkok')-interval '6 hours')::date)+time '06:00') at time zone 'Asia/Bangkok';
 select id into main from public.branches where merchant_id=p_vendor order by (branch_name='สาขาหลัก') desc,id limit 1;
 for x in select value from jsonb_array_elements(p_rows) order by value->>'id' loop
  select * into s from public.table_sessions where id=(x->>'id')::uuid and vendor_id=p_vendor for update;
  if not found or coalesce(s.opened_at,s.created_at) is null or coalesce(s.opened_at,s.created_at)>=start_today or s.reporting_closed_at is not null or s.sales_closing_id is not null or s.discount_revision is distinct from (x->>'discount_revision')::int or s.bill_amount is distinct from (x->>'bill_amount')::numeric or s.payment_status is distinct from x->>'payment_status' or s.session_status is distinct from x->>'session_status' then raise exception 'ประวัติบิลเปลี่ยนแล้ว กรุณาตรวจทานใหม่';end if;
  select coalesce(s.branch_id,t.branch_id,main) into bid from (select 1) q left join public.restaurant_tables t on t.id=s.table_id;
  if s.session_status='closed' and s.payment_status in('paid','verified','paid_cash','paid_transfer') and s.closed_at is null then
   update public.table_sessions set reporting_closed_at=coalesce(s.opened_at,s.created_at),report_close_source='legacy_open_date',closure_kind='sale',closing_reason='จัดประวัติ: ไม่ทราบเวลารับเงินจริง อ้างอิงวันเปิดบิล' where id=s.id;
  elsif s.session_status in('cancelled','canceled','rejected') and s.closed_at is null then
   update public.table_sessions set reporting_closed_at=coalesce(s.opened_at,s.created_at),report_close_source='legacy_open_date',closure_kind='cancelled',closing_reason='จัดประวัติ: อ้างอิงวันเปิดบิล' where id=s.id;
  elsif s.session_status not in('closed','cancelled','canceled','rejected') and coalesce(s.payment_status,'unpaid') in('unpaid','') then
   if s.bill_amount>0 then
    if not p_allow_credit then raise exception 'ต้องยืนยันปิดบิลค้างเป็นเครดิตก่อน';end if;
    if bid is null then raise exception 'ไม่พบสาขาของลูกหนี้';end if;
    insert into public.table_receivables(vendor_id,branch_id,table_session_id,debtor_name,principal,legacy) values(p_vendor,bid,s.id,'รอระบุลูกหนี้ — บิลเก่า',s.bill_amount,true);
    update public.table_sessions set session_status='closed',payment_status='credit',closed_at=now(),reporting_closed_at=coalesce(s.opened_at,s.created_at),report_close_source='legacy_open_date',closure_kind='credit',closing_reason='จัดประวัติ: ปิดเครดิตตามวันเปิดบิล ไม่ได้ยืนยันรับเงิน' where id=s.id;
   elsif s.bill_amount=0 and not exists(select 1 from public.table_orders where table_session_id=s.id) then
    update public.table_sessions set session_status='cancelled',closed_at=now(),reporting_closed_at=coalesce(s.opened_at,s.created_at),report_close_source='legacy_open_date',closure_kind='empty',closing_reason='จัดประวัติ: เปิดโต๊ะไม่มีรายการ' where id=s.id;
   else raise exception 'บิลศูนย์มีรายการอาหาร ต้องตรวจทานแยก';end if;
   update public.table_service_requests set status='completed' where table_session_id=s.id and status not in('completed','cancelled','rejected');
  else raise exception 'บิลนี้ไม่เข้าเงื่อนไขจัดประวัติ';end if;
  n=n+1;
 end loop;
 return jsonb_build_object('updated',n);
end $$;
revoke all on function public.pos_resolve_bill(text,uuid,uuid,integer,text,text,text,date,text),public.pos_collect_receivable(text,uuid,uuid,numeric,text,text,uuid),public.pos_close_sales_day(text,uuid,date,text,uuid),public.pos_repair_legacy_bills(text,jsonb,boolean) from public,anon,authenticated;
grant execute on function public.pos_resolve_bill(text,uuid,uuid,integer,text,text,text,date,text),public.pos_collect_receivable(text,uuid,uuid,numeric,text,text,uuid),public.pos_close_sales_day(text,uuid,date,text,uuid),public.pos_repair_legacy_bills(text,jsonb,boolean) to service_role;
