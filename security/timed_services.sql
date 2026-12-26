-- Timed services are opt-in per main category. Existing orders are never converted.
ALTER TABLE public.main_categories ADD COLUMN timed_service boolean NOT NULL DEFAULT false;
ALTER TABLE public.table_sessions ADD COLUMN running_timer_count integer NOT NULL DEFAULT 0 CHECK(running_timer_count>=0);
CREATE TABLE public.table_service_timers (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),vendor_id text NOT NULL REFERENCES public.vendors(id) ON DELETE CASCADE,branch_id uuid NOT NULL REFERENCES public.branches(id),
 table_session_id uuid NOT NULL REFERENCES public.table_sessions(id),menu_item_id uuid NOT NULL,category_id uuid,main_category_id uuid,
 service_name text NOT NULL,hourly_rate numeric(14,2) NOT NULL CHECK(hourly_rate>0),percent_allowed boolean NOT NULL,label text NOT NULL DEFAULT '',
 started_at timestamptz NOT NULL,recorded_at timestamptz NOT NULL DEFAULT now(),stopped_at timestamptz,
 elapsed_seconds bigint,billed_hours integer,amount numeric(14,2),state text NOT NULL DEFAULT 'running' CHECK(state IN('running','stopped','cancelled')),
 order_id uuid UNIQUE REFERENCES public.table_orders(id) DEFERRABLE INITIALLY DEFERRED,actor text NOT NULL,stopped_by text,cancelled_at timestamptz,cancel_reason text,
 request_id uuid NOT NULL UNIQUE,history jsonb NOT NULL DEFAULT '[]'::jsonb
);
CREATE INDEX service_timers_vendor_session ON public.table_service_timers(vendor_id,table_session_id,state);
ALTER TABLE public.table_service_timers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.table_service_timers FROM PUBLIC,anon,authenticated;
GRANT ALL ON public.table_service_timers TO service_role;

CREATE FUNCTION public.guard_timed_main_category() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
begin
 if current_user not in('postgres','service_role','supabase_admin') and (case when TG_OP='INSERT' then NEW.timed_service else NEW.timed_service is distinct from OLD.timed_service end) then raise exception 'ตั้งหมวดจับเวลาผ่านหน้าเจ้าของร้าน';end if;
 return NEW;
end $$;
REVOKE ALL ON FUNCTION public.guard_timed_main_category() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER guard_timed_main_category BEFORE INSERT OR UPDATE OF timed_service ON public.main_categories FOR EACH ROW EXECUTE FUNCTION public.guard_timed_main_category();
CREATE FUNCTION public.owner_set_timed_main_category(p_vendor text,p_id uuid,p_enabled boolean,p_expected boolean) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare changed uuid;
begin
 if p_enabled is null or p_expected is null then raise exception 'ข้อมูลการตั้งค่าไม่ถูกต้อง';end if;
 update public.main_categories set timed_service=p_enabled where id=p_id and vendor_id=p_vendor and timed_service=p_expected returning id into changed;
 if changed is null then raise exception 'หมวดเปลี่ยนแล้วหรือไม่ใช่ของร้านนี้ กรุณาโหลดใหม่';end if;
 return jsonb_build_object('id',changed,'timed_service',p_enabled);
end $$;

-- The public session row carries only a protected counter, so customer checkout
-- can be guarded without granting public access to the private timer ledger.
CREATE FUNCTION public.guard_running_service_timers() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
begin
 if TG_OP='INSERT' then
  if NEW.running_timer_count<>0 then raise exception 'จำนวนรายการจับเวลาต้องจัดการโดยระบบ';end if;return NEW;
 end if;
 if TG_OP='DELETE' then
  if OLD.running_timer_count>0 then raise exception 'หยุดหรือยกเลิกบริการจับเวลาก่อนลบโต๊ะ';end if;return OLD;
 end if;
 if NEW.running_timer_count is distinct from OLD.running_timer_count and current_user not in('postgres','service_role','supabase_admin') then raise exception 'จำนวนรายการจับเวลาต้องจัดการโดยระบบ';end if;
 if OLD.running_timer_count>0 and (NEW.session_status in('closed','cancelled','canceled','rejected','payment_pending') or coalesce(NEW.payment_status,'unpaid') not in('unpaid','')) then raise exception 'ยังมีบริการจับเวลาอยู่ กรุณากดหยุดก่อนเช็คบิลหรือปิดโต๊ะ';end if;
 return NEW;
end $$;
REVOKE ALL ON FUNCTION public.guard_running_service_timers() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER guard_running_service_timers BEFORE INSERT OR UPDATE OR DELETE ON public.table_sessions FOR EACH ROW EXECUTE FUNCTION public.guard_running_service_timers();

CREATE FUNCTION public.pos_timer_session(p_vendor text,p_branch uuid,p_session uuid,p_lock boolean) RETURNS public.table_sessions LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare s public.table_sessions;main uuid;effective uuid;
begin
 if not exists(select 1 from public.branches where id=p_branch and merchant_id=p_vendor) then raise exception 'ไม่พบสาขาของร้านนี้';end if;
 if p_lock then select * into s from public.table_sessions where id=p_session and vendor_id=p_vendor for update;
 else select * into s from public.table_sessions where id=p_session and vendor_id=p_vendor;end if;
 if s.id is null then raise exception 'ไม่พบบิลของร้านนี้';end if;
 select id into main from public.branches where merchant_id=p_vendor order by coalesce(branch_name='สาขาหลัก',false) desc,id limit 1;
 select coalesce(s.branch_id,t.branch_id,main) into effective from (select 1) q left join public.restaurant_tables t on t.id=s.table_id;
 if effective is distinct from p_branch then raise exception 'บิลคนละสาขา';end if;
 return s;
end $$;
CREATE FUNCTION public.pos_get_service_timers(p_vendor text,p_branch uuid,p_session uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare s public.table_sessions;timers jsonb;items jsonb;earliest timestamptz;
begin
 s:=public.pos_timer_session(p_vendor,p_branch,p_session,false);
 earliest:=((((coalesce(s.opened_at,s.created_at) at time zone 'Asia/Bangkok')-interval '6 hours')::date)+time '06:00') at time zone 'Asia/Bangkok';
 select coalesce(jsonb_agg(to_jsonb(t)-'request_id' order by t.started_at,t.id),'[]'::jsonb) into timers from public.table_service_timers t where t.table_session_id=s.id and t.vendor_id=p_vendor;
 select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'name',m.name,'price',m.price,'category_name',c.name,'main_name',main.name) order by main.name,c.name,m.name),'[]'::jsonb) into items
 from public.menu_items m join public.categories c on c.id=m.category_id and c.vendor_id=m.vendor_id join public.main_categories main on main.id=c.main_category_id and main.vendor_id=m.vendor_id where m.vendor_id=p_vendor and m.is_available and main.timed_service;
 return jsonb_build_object('timers',timers,'items',items,'server_now',statement_timestamp(),'earliest_start_at',earliest,'session_status',s.session_status,'payment_status',s.payment_status,'running_count',s.running_timer_count);
end $$;
CREATE FUNCTION public.pos_start_service_timer(p_vendor text,p_branch uuid,p_session uuid,p_item uuid,p_started timestamptz,p_label text,p_actor text,p_request uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare s public.table_sessions;t public.table_service_timers;m record;earliest timestamptz;
begin
 s:=public.pos_timer_session(p_vendor,p_branch,p_session,true);
 select * into t from public.table_service_timers where request_id=p_request;
 if found then
  if t.vendor_id<>p_vendor or t.branch_id<>p_branch or t.table_session_id<>p_session or t.menu_item_id<>p_item or t.started_at is distinct from p_started or t.label is distinct from btrim(coalesce(p_label,'')) then raise exception 'คำขอซ้ำแต่รายละเอียดต่างกัน กรุณาโหลดรายการล่าสุด';end if;
  return to_jsonb(t)-'request_id';
 end if;
 if s.session_status<>'open' or coalesce(s.payment_status,'unpaid') not in('unpaid','') then raise exception 'บิลไม่พร้อมเริ่มเวลา กรุณายกเลิกคำขอชำระเงินหรือเปิดบิลใหม่';end if;
 earliest:=((((coalesce(s.opened_at,s.created_at) at time zone 'Asia/Bangkok')-interval '6 hours')::date)+time '06:00') at time zone 'Asia/Bangkok';
 if p_request is null or p_started is null or p_started>statement_timestamp() or p_started<earliest or length(coalesce(p_label,''))>100 then raise exception 'ตรวจวันและเวลาเริ่ม ต้องไม่เกินเวลาปัจจุบันหรือก่อนวันขายของบิล';end if;
 select mi.*,c.id sub_id,main.id main_id,mi.percent_discount_allowed and coalesce(c.percent_discount_allowed,true) allowed into m from public.menu_items mi join public.categories c on c.id=mi.category_id and c.vendor_id=mi.vendor_id join public.main_categories main on main.id=c.main_category_id and main.vendor_id=mi.vendor_id where mi.id=p_item and mi.vendor_id=p_vendor and mi.is_available and main.timed_service;
 if not found or m.price is null or m.price<=0 or m.price::text in('NaN','Infinity','-Infinity') then raise exception 'เลือกรายการในหมวดจับเวลาที่มีราคาต่อชั่วโมงมากกว่า 0';end if;
 insert into public.table_service_timers(vendor_id,branch_id,table_session_id,menu_item_id,category_id,main_category_id,service_name,hourly_rate,percent_allowed,label,started_at,actor,request_id)
 values(p_vendor,p_branch,s.id,m.id,m.sub_id,m.main_id,m.name,m.price,m.allowed,btrim(coalesce(p_label,'')),p_started,p_actor,p_request) returning * into t;
 update public.table_sessions set running_timer_count=running_timer_count+1 where id=s.id;
 return to_jsonb(t)-'request_id';
end $$;

-- Only the unique server-reserved timer order can carry a timed-service charge.
CREATE FUNCTION public.guard_timed_service_order() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare item jsonb;old_item jsonb;t public.table_service_timers;hourly boolean;
begin
 if TG_OP='UPDATE' then
  for old_item in select value from jsonb_array_elements(OLD.items) loop
   if nullif(old_item->>'service_timer_id','') is not null then
    select * into t from public.table_service_timers where id=(old_item->>'service_timer_id')::uuid;
    if NEW.items is distinct from OLD.items or NEW.subtotal is distinct from OLD.subtotal or NEW.table_session_id is distinct from OLD.table_session_id or NEW.vendor_id is distinct from OLD.vendor_id
     or (NEW.order_status is distinct from OLD.order_status and not(t.state='cancelled' and NEW.order_status='cancelled')) then raise exception 'จัดการค่าบริการผ่านปุ่มจับเวลา ห้ามแก้จำนวนชั่วโมงในรายการอาหาร';end if;
    return NEW;
   end if;
  end loop;
  if exists(select 1 from jsonb_array_elements(NEW.items) i where nullif(i->>'service_timer_id','') is not null) then raise exception 'ไม่สามารถเปลี่ยนอาหารเป็นค่าจับเวลา';end if;
  return NEW;
 end if;
 for item in select value from jsonb_array_elements(NEW.items) loop
  if nullif(item->>'service_timer_id','') is not null then
   select * into t from public.table_service_timers where id=(item->>'service_timer_id')::uuid;
   if not found or t.state<>'stopped' or t.order_id is distinct from NEW.id or t.vendor_id is distinct from NEW.vendor_id or t.table_session_id is distinct from NEW.table_session_id
    or jsonb_array_length(NEW.items)<>1 or NEW.order_status<>'served' or NEW.subtotal is distinct from t.amount or item->>'id' is distinct from t.menu_item_id::text or (item->>'qty')::numeric is distinct from t.billed_hours or (item->>'price')::numeric is distinct from t.hourly_rate
    or (item->>'service_percent_allowed')::boolean is distinct from t.percent_allowed then raise exception 'ค่าบริการจับเวลาไม่ตรงรายการที่ระบบคำนวณ';end if;
  else
   select coalesce(bool_or(main.timed_service),false) into hourly from public.menu_items m join public.categories c on c.id=m.category_id and c.vendor_id=m.vendor_id join public.main_categories main on main.id=c.main_category_id and main.vendor_id=m.vendor_id where m.vendor_id=NEW.vendor_id and m.id::text=item->>'id';
   if hourly then raise exception 'บริการรายชั่วโมงต้องให้พนักงานใส่เวลาเริ่มและกดหยุดก่อนเช็คบิล';end if;
  end if;
 end loop;
 return NEW;
end $$;
REVOKE ALL ON FUNCTION public.guard_timed_service_order() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER guard_timed_service_order BEFORE INSERT OR UPDATE OF items,order_status,subtotal,table_session_id,vendor_id ON public.table_orders FOR EACH ROW EXECUTE FUNCTION public.guard_timed_service_order();

CREATE FUNCTION public.pos_stop_service_timer(p_vendor text,p_branch uuid,p_session uuid,p_timer uuid,p_actor text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare s public.table_sessions;t public.table_service_timers;finished timestamptz:=statement_timestamp();seconds bigint;hours integer;order_uuid uuid;items jsonb;
begin
 s:=public.pos_timer_session(p_vendor,p_branch,p_session,true);
 select * into t from public.table_service_timers where id=p_timer and vendor_id=p_vendor and table_session_id=s.id for update;
 if not found then raise exception 'ไม่พบบริการของบิลนี้';end if;
 if t.state='stopped' then return to_jsonb(t)-'request_id';end if;
 if t.state<>'running' or s.session_status in('closed','cancelled','canceled','rejected') or coalesce(s.payment_status,'unpaid') not in('unpaid','') then raise exception 'บิลหรือบริการไม่พร้อมหยุด กรุณาโหลดล่าสุด';end if;
 seconds:=greatest(0,floor(extract(epoch from(finished-t.started_at)))::bigint);hours:=greatest(1,ceil(seconds/3600.0)::integer);order_uuid:=gen_random_uuid();
 update public.table_service_timers set stopped_at=finished,elapsed_seconds=seconds,billed_hours=hours,amount=round(hourly_rate*hours,2),state='stopped',order_id=order_uuid,stopped_by=p_actor,
 history=history||jsonb_build_array(jsonb_build_object('at',finished,'action','stop','actor',p_actor)) where id=t.id returning * into t;
 items:=jsonb_build_array(jsonb_build_object('id',t.menu_item_id,'category_id',t.category_id,'name',t.service_name,'price',t.hourly_rate,'qty',t.billed_hours,'unit','ชั่วโมง','status','served','service_timer_id',t.id,'service_percent_allowed',t.percent_allowed,
 'option',coalesce(nullif(t.label,''),'บริการจับเวลา')||' | เริ่ม '||to_char(t.started_at at time zone 'Asia/Bangkok','DD/MM/YYYY HH24:MI')||' - หยุด '||to_char(t.stopped_at at time zone 'Asia/Bangkok','DD/MM/YYYY HH24:MI')||' | ปัดขึ้น '||t.billed_hours||' ชั่วโมง'));
 insert into public.table_orders(id,vendor_id,branch_id,table_session_id,table_id,items,subtotal,order_status,created_at) values(order_uuid,p_vendor,p_branch,s.id,s.table_id,items,t.amount,'served',finished);
 update public.table_sessions set gross_amount=coalesce(gross_amount,bill_amount,0)+t.amount,running_timer_count=running_timer_count-1 where id=s.id;
 return to_jsonb(t)-'request_id';
end $$;
CREATE FUNCTION public.pos_cancel_service_timer(p_vendor text,p_branch uuid,p_session uuid,p_timer uuid,p_reason text,p_actor text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare s public.table_sessions;t public.table_service_timers;was_running boolean;
begin
 s:=public.pos_timer_session(p_vendor,p_branch,p_session,true);
 select * into t from public.table_service_timers where id=p_timer and vendor_id=p_vendor and table_session_id=s.id for update;
 if not found then raise exception 'ไม่พบบริการ';end if;
 if t.state='cancelled' then return to_jsonb(t)-'request_id';end if;
 if s.session_status in('closed','cancelled','canceled','rejected') or coalesce(s.payment_status,'unpaid') not in('unpaid','') then raise exception 'บิลนี้ชำระ/ปิดแล้ว ไม่สามารถยกเลิกค่าบริการ';end if;
 if length(btrim(coalesce(p_reason,''))) not between 1 and 300 then raise exception 'ระบุเหตุผลยกเลิก';end if;
 was_running:=t.state='running';
 update public.table_service_timers set state='cancelled',cancelled_at=statement_timestamp(),cancel_reason=btrim(p_reason),history=history||jsonb_build_array(jsonb_build_object('at',statement_timestamp(),'action','cancel','actor',p_actor,'reason',p_reason)) where id=t.id returning * into t;
 if was_running then update public.table_sessions set running_timer_count=running_timer_count-1 where id=s.id;
 else update public.table_orders set order_status='cancelled' where id=t.order_id;end if;
 return to_jsonb(t)-'request_id';
end $$;
REVOKE ALL ON FUNCTION public.owner_set_timed_main_category(text,uuid,boolean,boolean),public.pos_timer_session(text,uuid,uuid,boolean),public.pos_get_service_timers(text,uuid,uuid),public.pos_start_service_timer(text,uuid,uuid,uuid,timestamptz,text,text,uuid),public.pos_stop_service_timer(text,uuid,uuid,uuid,text),public.pos_cancel_service_timer(text,uuid,uuid,uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.owner_set_timed_main_category(text,uuid,boolean,boolean),public.pos_timer_session(text,uuid,uuid,boolean),public.pos_get_service_timers(text,uuid,uuid),public.pos_start_service_timer(text,uuid,uuid,uuid,timestamptz,text,text,uuid),public.pos_stop_service_timer(text,uuid,uuid,uuid,text),public.pos_cancel_service_timer(text,uuid,uuid,uuid,text,text) TO service_role;

-- Keep the verified service snapshot if its menu is removed before stopping.
CREATE OR REPLACE FUNCTION public.calculate_table_bill_discount()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE changed boolean; o record; item jsonb; item_index integer; item_key text;
 menu_row record; item_allowed boolean; excluded numeric:=0; rule_snapshot jsonb:='{}'::jsonb; line_amount numeric; previous_rule jsonb;
BEGIN
 IF TG_OP='UPDATE' AND (OLD.session_status IN ('closed','cancelled','canceled')
    OR OLD.payment_status IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer')) THEN
   IF ROW(NEW.gross_amount,NEW.bill_amount,NEW.discount_type,NEW.discount_value,NEW.discount_category,NEW.discount_note,NEW.discount_amount,NEW.rounding_adjustment,NEW.percent_discount_eligible_amount,NEW.percent_discount_excluded_amount,NEW.discount_eligibility)
      IS DISTINCT FROM ROW(OLD.gross_amount,OLD.bill_amount,OLD.discount_type,OLD.discount_value,OLD.discount_category,OLD.discount_note,OLD.discount_amount,OLD.rounding_adjustment,OLD.percent_discount_eligible_amount,OLD.percent_discount_excluded_amount,OLD.discount_eligibility) THEN
     RAISE EXCEPTION 'บิลปิดแล้วหรืออยู่ระหว่างตรวจเงินโอน ไม่สามารถเปลี่ยนยอดได้';
   END IF;
   -- A cancelled transfer request returning to unpaid becomes mutable again.
   -- Recompute before it can be quoted/closed, and bump its amount revision.
   IF NOT (OLD.payment_status IN ('pending_review','waiting_transfer')
      AND NEW.payment_status NOT IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer')
      AND NEW.session_status NOT IN ('closed','cancelled','canceled')) THEN
     RETURN NEW;
   END IF;
 END IF;
 IF TG_OP='INSERT' THEN
   IF NEW.gross_amount IS NULL OR NEW.gross_amount=0 THEN NEW.gross_amount:=coalesce(NEW.bill_amount,0); END IF;
   changed:=NEW.discount_value<>0;
 ELSE
   changed := ROW(NEW.discount_type,NEW.discount_value,NEW.discount_category,NEW.discount_note)
     IS DISTINCT FROM ROW(OLD.discount_type,OLD.discount_value,OLD.discount_category,OLD.discount_note);
   IF changed AND (OLD.session_status IN ('closed','cancelled') OR OLD.payment_status IN ('paid','verified','pending_review','waiting_transfer')) THEN
     RAISE EXCEPTION 'บิลปิดแล้วหรืออยู่ระหว่างตรวจเงินโอน ไม่สามารถแก้ส่วนลดได้';
   END IF;
   -- Compatibility for old callers that change bill_amount by an order delta.
   IF NEW.gross_amount IS NOT DISTINCT FROM OLD.gross_amount AND NEW.bill_amount IS DISTINCT FROM OLD.bill_amount THEN
     NEW.gross_amount:=NEW.bill_amount+OLD.discount_amount-OLD.rounding_adjustment;
   ELSE
     NEW.gross_amount:=coalesce(NEW.gross_amount,OLD.bill_amount+OLD.discount_amount-OLD.rounding_adjustment,0);
   END IF;
 END IF;
 IF NEW.gross_amount IS NULL OR NEW.gross_amount<0 OR NEW.gross_amount::text IN ('NaN','Infinity','-Infinity')
   OR NEW.discount_type NOT IN ('amount','percent') OR NEW.discount_value<0
   OR NEW.discount_value::text IN ('NaN','Infinity','-Infinity')
   OR (NEW.discount_type='percent' AND NEW.discount_value>100)
   OR (changed AND NEW.discount_type='amount' AND NEW.discount_value>NEW.gross_amount)
   OR length(NEW.discount_category)>80 OR length(NEW.discount_note)>300
   OR (NEW.discount_value>0 AND btrim(NEW.discount_category)='') THEN
   RAISE EXCEPTION 'ส่วนลดไม่ถูกต้อง: ระบุหมวดและจำนวนไม่เกินยอดบิล หรือเปอร์เซ็นต์ไม่เกิน 100';
 END IF;
 NEW.gross_amount:=round(NEW.gross_amount,2);
 NEW.discount_value:=round(NEW.discount_value,2);
 -- Derive percentage eligibility on the server. Client-supplied flags are ignored.
 FOR o IN SELECT id,items,order_status FROM public.table_orders WHERE table_session_id=NEW.id AND vendor_id=NEW.vendor_id ORDER BY id LOOP
  IF lower(coalesce(o.order_status,'')) IN ('cancelled','canceled','rejected') THEN CONTINUE;END IF;
  item_index:=0;
  FOR item IN SELECT value FROM jsonb_array_elements(o.items) LOOP
   item_key:=o.id::text||':'||item_index::text;item_index:=item_index+1;
   IF lower(coalesce(item->>'status','pending')) IN ('rejected','cancelled','canceled') THEN CONTINUE;END IF;
   line_amount:=coalesce((item->>'price')::numeric,0)*coalesce((item->>'qty')::numeric,0);
   IF line_amount<0 OR line_amount::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'ยอดรายการอาหารไม่ถูกต้อง';END IF;
   SELECT m.percent_discount_allowed AND coalesce(c.percent_discount_allowed,true) allowed INTO menu_row
    FROM public.menu_items m LEFT JOIN public.categories c ON c.id=m.category_id AND c.vendor_id=m.vendor_id
    WHERE m.id::text=item->>'id' AND m.vendor_id=NEW.vendor_id;
   IF FOUND THEN item_allowed:=menu_row.allowed;
   ELSIF nullif(item->>'service_timer_id','') IS NOT NULL THEN item_allowed:=coalesce((item->>'service_percent_allowed')::boolean,false);
   ELSE
    previous_rule:=CASE WHEN TG_OP='UPDATE' THEN OLD.discount_eligibility->item_key ELSE NULL END;
    item_allowed:=CASE WHEN previous_rule->>'id' IS NOT DISTINCT FROM item->>'id' AND previous_rule->>'name' IS NOT DISTINCT FROM item->>'name' THEN coalesce((previous_rule->>'allowed')::boolean,true) ELSE true END;
   END IF;
   rule_snapshot:=rule_snapshot||jsonb_build_object(item_key,jsonb_build_object('id',item->>'id','name',item->>'name','allowed',item_allowed));
   IF NOT item_allowed THEN excluded:=excluded+line_amount;END IF;
  END LOOP;
 END LOOP;
 NEW.percent_discount_excluded_amount:=least(NEW.gross_amount,round(excluded,2));
 NEW.percent_discount_eligible_amount:=NEW.gross_amount-NEW.percent_discount_excluded_amount;
 NEW.discount_eligibility:=rule_snapshot;
 NEW.discount_amount:=least(NEW.gross_amount,round(CASE WHEN NEW.discount_type='percent'
   THEN NEW.percent_discount_eligible_amount*NEW.discount_value/100 ELSE NEW.discount_value END,2));
 NEW.bill_amount:=NEW.gross_amount-NEW.discount_amount;
 NEW.rounding_adjustment:=CASE WHEN NEW.discount_amount>0 THEN ceil(NEW.bill_amount)-NEW.bill_amount ELSE 0 END;
 NEW.bill_amount:=NEW.bill_amount+NEW.rounding_adjustment;
 IF TG_OP='UPDATE' THEN
   NEW.discount_revision:=OLD.discount_revision+CASE WHEN changed OR NEW.gross_amount IS DISTINCT FROM OLD.gross_amount OR NEW.bill_amount IS DISTINCT FROM OLD.bill_amount OR NEW.percent_discount_eligible_amount IS DISTINCT FROM OLD.percent_discount_eligible_amount OR NEW.discount_eligibility IS DISTINCT FROM OLD.discount_eligibility THEN 1 ELSE 0 END;
 END IF;
 RETURN NEW;
END; $$;



NOTIFY pgrst,'reload schema';
