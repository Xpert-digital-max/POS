-- Apply after timed_service_quantity.sql. All write entrypoints are service-role only.
CREATE TABLE public.table_bill_transfers(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),request_id uuid NOT NULL UNIQUE,
 vendor_id text NOT NULL REFERENCES public.vendors(id),branch_id uuid NOT NULL REFERENCES public.branches(id),
 source_session_id uuid NOT NULL REFERENCES public.table_sessions(id),source_table_id uuid NOT NULL REFERENCES public.restaurant_tables(id),
 target_session_id uuid NOT NULL REFERENCES public.table_sessions(id),target_table_id uuid NOT NULL REFERENCES public.restaurant_tables(id),
 kind text NOT NULL CHECK(kind IN('move','merge')),reason text NOT NULL,actor text NOT NULL,
 expected jsonb NOT NULL,before_data jsonb NOT NULL,result jsonb,state text NOT NULL DEFAULT 'applying' CHECK(state IN('applying','done')),
 transaction_id bigint NOT NULL DEFAULT txid_current(),created_at timestamptz NOT NULL DEFAULT now());
ALTER TABLE public.table_bill_transfers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.table_bill_transfers FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.table_bill_transfers TO service_role;
CREATE INDEX table_bill_transfers_active ON public.table_bill_transfers(transaction_id,target_session_id) WHERE state='applying';
CREATE INDEX table_bill_transfers_scope ON public.table_bill_transfers(vendor_id,branch_id,created_at DESC);

-- A narrow transfer exception: only immutable order location fields can change.
-- The private audit record must be active in this very transaction.
CREATE FUNCTION public.pos_transfer_order_allowed(p_old jsonb,p_new jsonb) RETURNS boolean
LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT current_user IN('service_role','postgres','supabase_admin')
 AND (p_old-ARRAY['table_session_id','table_id'])=(p_new-ARRAY['table_session_id','table_id'])
 AND EXISTS(SELECT 1 FROM public.table_bill_transfers a WHERE a.state='applying' AND a.transaction_id=txid_current()
 AND a.kind='merge' AND a.vendor_id=p_old->>'vendor_id' AND a.source_session_id::text=p_old->>'table_session_id'
 AND a.source_table_id::text=p_old->>'table_id' AND a.target_session_id::text=p_new->>'table_session_id' AND a.target_table_id::text=p_new->>'table_id');
$$;
CREATE FUNCTION public.pos_transfer_saved_rule(p_session uuid,p_key text) RETURNS jsonb
LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT a.before_data->'source'->'discount_eligibility'->p_key FROM public.table_bill_transfers a
 WHERE a.kind='merge' AND a.state='applying' AND a.transaction_id=txid_current() AND a.target_session_id=p_session LIMIT 1;
$$;

CREATE FUNCTION public.pos_preview_table_transfer(p_vendor text,p_branch uuid,p_source uuid,p_table uuid,p_target uuid,p_kind text)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE s public.table_sessions;d public.table_sessions;t public.restaurant_tables;st public.restaurant_tables;main uuid;source_table uuid;gross numeric;discount numeric;net numeric;uncertain integer;
BEGIN
 IF p_kind IS NULL OR p_kind NOT IN('move','merge') OR p_table IS NULL OR p_source IS NULL OR p_branch IS NULL THEN RAISE EXCEPTION 'เลือกการย้ายหรือรวมบิลและโต๊ะปลายทาง';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.branches WHERE id=p_branch AND merchant_id=p_vendor) THEN RAISE EXCEPTION 'ไม่พบสาขาของร้านนี้';END IF;
 SELECT id INTO main FROM public.branches WHERE merchant_id=p_vendor ORDER BY coalesce(branch_name='สาขาหลัก',false) DESC,id LIMIT 1;
 SELECT table_id INTO source_table FROM public.table_sessions WHERE id=p_source AND vendor_id=p_vendor;
 -- Lock tables first in a stable order, matching the open-table function.
 PERFORM 1 FROM public.restaurant_tables WHERE id IN(source_table,p_table) ORDER BY id FOR NO KEY UPDATE;
 SELECT * INTO st FROM public.restaurant_tables WHERE id=source_table AND vendor_id=p_vendor AND coalesce(branch_id,main)=p_branch AND is_active;
 IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบโต๊ะต้นทางในสาขานี้';END IF;
 SELECT * INTO t FROM public.restaurant_tables WHERE id=p_table AND vendor_id=p_vendor AND coalesce(branch_id,main)=p_branch AND is_active;
 IF NOT FOUND OR t.id=st.id THEN RAISE EXCEPTION 'เลือกโต๊ะอื่นในสาขาเดียวกัน';END IF;
 PERFORM 1 FROM public.table_sessions WHERE id IN(p_source,p_target) ORDER BY id FOR UPDATE;
 s:=public.pos_timer_session(p_vendor,p_branch,p_source,false);
 IF s.table_id<>st.id THEN RAISE EXCEPTION 'โต๊ะเปลี่ยนแล้ว กรุณาโหลดล่าสุด';END IF;
 IF s.session_status NOT IN('open','billing_requested') OR coalesce(s.payment_status,'unpaid') NOT IN('unpaid','') OR coalesce(s.is_eod_closed,false) OR s.sales_closing_id IS NOT NULL THEN RAISE EXCEPTION 'บิลต้นทางปิดแล้วหรืออยู่ระหว่างรับเงิน';END IF;
 IF p_kind='move' THEN
  IF p_target IS NOT NULL OR EXISTS(SELECT 1 FROM public.table_sessions WHERE table_id=t.id AND session_status NOT IN('closed','cancelled','canceled','rejected')) THEN RAISE EXCEPTION 'ย้ายได้เฉพาะโต๊ะว่าง ถ้ามีบิลให้เลือก รวมบิล';END IF;
  d:=s;gross:=s.gross_amount;discount:=s.discount_amount;net:=s.bill_amount;
 ELSE
  IF p_target IS NULL OR p_target=p_source THEN RAISE EXCEPTION 'เลือกบิลปลายทางที่จะรวม';END IF;
  d:=public.pos_timer_session(p_vendor,p_branch,p_target,false);
  IF d.table_id<>t.id OR d.session_status NOT IN('open','billing_requested') OR coalesce(d.payment_status,'unpaid') NOT IN('unpaid','') OR coalesce(d.is_eod_closed,false) OR d.sales_closing_id IS NOT NULL THEN RAISE EXCEPTION 'บิลปลายทางไม่พร้อมรวม หรือปิด/กำลังรับเงิน';END IF;
  gross:=s.gross_amount+d.gross_amount;discount:=s.discount_amount+d.discount_amount;net:=CASE WHEN discount>0 THEN ceil(gross-discount) ELSE gross END;
 END IF;
 IF EXISTS(SELECT 1 FROM public.staff_payment_quotes WHERE table_session_id IN(s.id,d.id) AND (state='pending_review' OR state='active' AND expires_at>now())) THEN RAISE EXCEPTION 'ยกเลิก QR รับโอน/ตรวจสลิปของบิลก่อนย้ายหรือรวม';END IF;
 IF EXISTS(SELECT 1 FROM public.staff_print_requests WHERE table_session_id IN(s.id,d.id) AND state IN('queued','claimed')) THEN RAISE EXCEPTION 'ยังมีคิวพิมพ์ รอให้พิมพ์เสร็จก่อนแล้วลองใหม่';END IF;
 SELECT count(*) INTO uncertain FROM public.staff_print_requests WHERE table_session_id IN(s.id,d.id) AND state='uncertain';
 RETURN jsonb_build_object('kind',p_kind,'source_session_id',s.id,'source_table_id',st.id,'source_table_name',st.table_name,'source_revision',s.discount_revision,'source_net',s.bill_amount,'source_gross',s.gross_amount,'source_discount',s.discount_amount,'source_running',s.running_timer_count,
 'target_session_id',d.id,'target_table_id',t.id,'target_table_name',t.table_name,'target_revision',d.discount_revision,'target_net',d.bill_amount,'target_gross',d.gross_amount,'target_discount',d.discount_amount,'target_running',d.running_timer_count,
 'gross',gross,'discount',discount,'net',net,'uncertain_prints',uncertain);
END $$;

CREATE FUNCTION public.pos_commit_table_transfer(p_vendor text,p_branch uuid,p_source uuid,p_table uuid,p_target uuid,p_kind text,p_expected jsonb,p_reason text,p_actor text,p_request uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE a public.table_bill_transfers;q jsonb;s public.table_sessions;d public.table_sessions;output jsonb;
BEGIN
 IF p_request IS NULL OR length(btrim(coalesce(p_reason,''))) NOT BETWEEN 1 AND 300 OR length(btrim(coalesce(p_actor,''))) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'ระบุเหตุผลและผู้ทำรายการ';END IF;
 -- Serialize retries before reading the audit record, without generating a new bill.
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request::text,0));
 SELECT * INTO a FROM public.table_bill_transfers WHERE request_id=p_request;
 IF FOUND THEN
  IF a.vendor_id IS DISTINCT FROM p_vendor OR a.branch_id IS DISTINCT FROM p_branch OR a.source_session_id IS DISTINCT FROM p_source OR a.target_table_id IS DISTINCT FROM p_table OR a.kind IS DISTINCT FROM p_kind OR a.actor IS DISTINCT FROM p_actor OR a.reason IS DISTINCT FROM btrim(p_reason) OR a.expected IS DISTINCT FROM p_expected OR (p_kind='merge' AND a.target_session_id IS DISTINCT FROM p_target) THEN RAISE EXCEPTION 'คำขอซ้ำแต่ข้อมูลต่างกัน';END IF;
  IF a.state<>'done' THEN RAISE EXCEPTION 'คำขอยังไม่เสร็จ กรุณาตรวจรายการล่าสุด';END IF;RETURN a.result;
 END IF;
 q:=public.pos_preview_table_transfer(p_vendor,p_branch,p_source,p_table,p_target,p_kind);
 IF p_expected IS DISTINCT FROM q THEN RAISE EXCEPTION 'ยอดหรือรายการเปลี่ยนแล้ว กรุณาตรวจยอดใหม่ก่อนยืนยัน';END IF;
 SELECT * INTO s FROM public.table_sessions WHERE id=p_source;SELECT * INTO d FROM public.table_sessions WHERE id=(q->>'target_session_id')::uuid;
 INSERT INTO public.table_bill_transfers(request_id,vendor_id,branch_id,source_session_id,source_table_id,target_session_id,target_table_id,kind,reason,actor,expected,before_data)
 VALUES(p_request,p_vendor,p_branch,s.id,s.table_id,d.id,p_table,p_kind,btrim(p_reason),p_actor,q,jsonb_build_object('source',to_jsonb(s),'target',to_jsonb(d))) RETURNING * INTO a;
 IF p_kind='move' THEN
  UPDATE public.table_sessions SET table_id=p_table,session_status='open' WHERE id=s.id RETURNING * INTO d;
  UPDATE public.table_orders SET table_id=p_table WHERE table_session_id=s.id AND vendor_id=p_vendor;
 ELSE
  UPDATE public.table_service_timers SET table_session_id=d.id,history=history||jsonb_build_array(jsonb_build_object('at',statement_timestamp(),'action','merge','actor',p_actor,'from_session',s.id,'to_session',d.id,'transfer_id',a.id)) WHERE table_session_id=s.id AND vendor_id=p_vendor;
  UPDATE public.table_orders SET table_session_id=d.id,table_id=p_table WHERE table_session_id=s.id AND vendor_id=p_vendor;
  UPDATE public.table_sessions SET gross_amount=(q->>'gross')::numeric,discount_type='amount',discount_value=(q->>'discount')::numeric,
   discount_category=CASE WHEN (q->>'discount')::numeric>0 THEN 'รวมส่วนลดเดิม' ELSE '' END,discount_note=CASE WHEN (q->>'discount')::numeric>0 THEN 'รวมส่วนลดจริงจากบิลเดิมเป็นบาท กรุณาตรวจยอดก่อนรับเงิน' ELSE '' END,
   running_timer_count=s.running_timer_count+d.running_timer_count,session_status='open' WHERE id=d.id RETURNING * INTO d;
  -- Guard requires clearing the running counter before making the source terminal.
  UPDATE public.table_sessions SET running_timer_count=0 WHERE id=s.id;
  UPDATE public.table_sessions SET gross_amount=0,discount_type='amount',discount_value=0,discount_category='',discount_note='',session_status='cancelled',payment_status='unpaid',payment_method=NULL,closed_at=now(),closure_kind='merged',report_close_source='table_merge',closing_reason='รวมบิลไปโต๊ะ '||(q->>'target_table_name') WHERE id=s.id;
 END IF;
 UPDATE public.table_service_requests SET table_id=p_table,table_session_id=d.id WHERE table_session_id=s.id;
 IF p_kind='move' THEN UPDATE public.table_service_timers SET history=history||jsonb_build_array(jsonb_build_object('at',statement_timestamp(),'action','move','actor',p_actor,'from_table',s.table_id,'to_table',p_table,'transfer_id',a.id)) WHERE table_session_id=s.id AND vendor_id=p_vendor;END IF;
 output:=jsonb_build_object('transfer_id',a.id,'session_id',d.id,'table_id',p_table,'net',d.bill_amount,'kind',p_kind);
 UPDATE public.table_bill_transfers SET state='done',result=output WHERE id=a.id;
 RETURN output;
END $$;
REVOKE ALL ON FUNCTION public.pos_transfer_order_allowed(jsonb,jsonb),public.pos_transfer_saved_rule(uuid,text),public.pos_preview_table_transfer(text,uuid,uuid,uuid,uuid,text),public.pos_commit_table_transfer(text,uuid,uuid,uuid,uuid,text,jsonb,text,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pos_transfer_order_allowed(jsonb,jsonb),public.pos_transfer_saved_rule(uuid,text),public.pos_preview_table_transfer(text,uuid,uuid,uuid,uuid,text),public.pos_commit_table_transfer(text,uuid,uuid,uuid,uuid,text,jsonb,text,text,uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.guard_timed_service_order() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare item jsonb;old_item jsonb;t public.table_service_timers;hourly boolean;
begin
 if TG_OP='UPDATE' AND NEW.table_session_id IS DISTINCT FROM OLD.table_session_id AND current_user IN('postgres','service_role','supabase_admin') THEN
  IF public.pos_transfer_order_allowed(to_jsonb(OLD),to_jsonb(NEW)) THEN RETURN NEW;END IF;
 END IF;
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
    or jsonb_array_length(NEW.items)<>1 or NEW.order_status<>'served' or NEW.subtotal is distinct from t.amount or item->>'id' is distinct from t.menu_item_id::text or (item->>'qty')::numeric is distinct from t.billed_hours*t.quantity or (item->>'service_quantity')::integer is distinct from t.quantity or (item->>'service_billed_hours')::integer is distinct from t.billed_hours or (item->>'price')::numeric is distinct from t.hourly_rate
    or (item->>'service_percent_allowed')::boolean is distinct from t.percent_allowed then raise exception 'ค่าบริการจับเวลาไม่ตรงรายการที่ระบบคำนวณ';end if;
  else
   select coalesce(bool_or(main.timed_service),false) into hourly from public.menu_items m join public.categories c on c.id=m.category_id and c.vendor_id=m.vendor_id join public.main_categories main on main.id=c.main_category_id and main.vendor_id=m.vendor_id where m.vendor_id=NEW.vendor_id and m.id::text=item->>'id';
   if hourly then raise exception 'บริการรายชั่วโมงต้องให้พนักงานใส่เวลาเริ่มและกดหยุดก่อนเช็คบิล';end if;
  end if;
 end loop;
 return NEW;
end $$;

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
    IF previous_rule IS NULL AND current_user IN('postgres','service_role','supabase_admin') THEN previous_rule:=public.pos_transfer_saved_rule(NEW.id,item_key);END IF;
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
CREATE OR REPLACE FUNCTION public.open_or_get_table_session(p_table_token text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_table RECORD;
    v_session RECORD;
BEGIN
    -- Serialize QR opens with cashier moves/merges.
    PERFORM 1 FROM public.restaurant_tables WHERE table_token=p_table_token FOR NO KEY UPDATE;
    -- หาโต๊ะจาก token
    SELECT
        id,
        vendor_id,
        branch_id,
        table_name,
        is_active
    INTO v_table
    FROM public.restaurant_tables
    WHERE table_token = p_table_token
    LIMIT 1;

    IF v_table.id IS NULL THEN
        RETURN json_build_object(
            'success', false,
            'message', 'ไม่พบโต๊ะนี้'
        );
    END IF;

    IF v_table.is_active IS NOT TRUE THEN
        RETURN json_build_object(
            'success', false,
            'message', 'โต๊ะนี้ถูกปิดใช้งาน'
        );
    END IF;

    -- หา active session เดิม
    SELECT *
    INTO v_session
    FROM public.table_sessions
    WHERE table_id = v_table.id
      AND session_status <> 'closed'
      AND session_status <> 'cancelled'
    ORDER BY opened_at DESC
    LIMIT 1;

    -- ถ้ามี session อยู่แล้ว ให้คืนตัวเดิม
    IF v_session.id IS NOT NULL THEN
        RETURN json_build_object(
            'success', true,
            'created_new', false,
            'table_id', v_table.id,
            'table_name', v_table.table_name,
            'vendor_id', v_table.vendor_id,
            'branch_id', v_table.branch_id,
            'session_id', v_session.id,
            'session_status', v_session.session_status,
            'payment_status', v_session.payment_status,
            'bill_amount', v_session.bill_amount,
            'opened_at', v_session.opened_at
        );
    END IF;

    -- ไม่มี session -> สร้างใหม่
    INSERT INTO public.table_sessions (
        vendor_id,
        branch_id,
        table_id,
        session_status,
        payment_status,
        bill_amount,
        opened_at
    )
    VALUES (
        v_table.vendor_id,
        v_table.branch_id,
        v_table.id,
        'open',
        'unpaid',
        0,
        now()
    )
    RETURNING * INTO v_session;

    RETURN json_build_object(
        'success', true,
        'created_new', true,
        'table_id', v_table.id,
        'table_name', v_table.table_name,
        'vendor_id', v_table.vendor_id,
        'branch_id', v_table.branch_id,
        'session_id', v_session.id,
        'session_status', v_session.session_status,
        'payment_status', v_session.payment_status,
        'bill_amount', v_session.bill_amount,
        'opened_at', v_session.opened_at
    );

EXCEPTION
    WHEN unique_violation THEN
        -- เผื่อมีการสแกนพร้อมกัน 2 ครั้ง
        SELECT *
        INTO v_session
        FROM public.table_sessions
        WHERE table_id = v_table.id
          AND session_status <> 'closed'
          AND session_status <> 'cancelled'
        ORDER BY opened_at DESC
        LIMIT 1;

        RETURN json_build_object(
            'success', true,
            'created_new', false,
            'table_id', v_table.id,
            'table_name', v_table.table_name,
            'vendor_id', v_table.vendor_id,
            'branch_id', v_table.branch_id,
            'session_id', v_session.id,
            'session_status', v_session.session_status,
            'payment_status', v_session.payment_status,
            'bill_amount', v_session.bill_amount,
            'opened_at', v_session.opened_at
        );
END;
$function$

