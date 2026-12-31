-- Add quantity while retaining existing timers and their recorded prices; old rows are one unit.
ALTER TABLE public.table_service_timers ADD COLUMN quantity integer NOT NULL DEFAULT 1 CHECK(quantity BETWEEN 1 AND 999);

CREATE OR REPLACE FUNCTION public.pos_start_service_timer_v2(p_vendor text,p_branch uuid,p_session uuid,p_item uuid,p_started timestamptz,p_label text,p_actor text,p_request uuid,p_quantity integer,p_member uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE s public.table_sessions;t public.table_service_timers;j public.staff_print_requests;result jsonb;prior boolean;table_label text;branch_label text;store_label text;payload jsonb;
BEGIN
 s:=public.pos_timer_session(p_vendor,p_branch,p_session,true);
 IF p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 999 THEN RAISE EXCEPTION 'จำนวนต้องเป็นจำนวนเต็มตั้งแต่ 1 ถึง 999';END IF;
 IF p_started IS NULL OR extract(second from p_started)<>0 OR mod(extract(minute from p_started)::integer,15)<>0 THEN RAISE EXCEPTION 'นาทีเริ่มต้องเป็น 00, 15, 30 หรือ 45';END IF;
 SELECT * INTO t FROM public.table_service_timers WHERE request_id=p_request;prior:=FOUND;
 IF prior AND (t.quantity<>p_quantity OR t.actor IS DISTINCT FROM p_actor) THEN RAISE EXCEPTION 'คำขอซ้ำแต่จำนวนหรือผู้บันทึกต่างกัน';END IF;
 result:=public.pos_start_service_timer(p_vendor,p_branch,p_session,p_item,p_started,p_label,p_actor,p_request);
 IF NOT prior THEN UPDATE public.table_service_timers SET quantity=p_quantity WHERE id=(result->>'id')::uuid;END IF;
 SELECT * INTO t FROM public.table_service_timers WHERE id=(result->>'id')::uuid;
 SELECT * INTO j FROM public.staff_print_requests WHERE request_id=t.id;
 IF FOUND THEN
  IF j.vendor_id<>p_vendor OR j.table_session_id<>s.id OR j.member_id IS DISTINCT FROM p_member OR j.snapshot->'order'->>'id'<>'service-start:'||t.id::text THEN RAISE EXCEPTION 'คำขอพิมพ์เริ่มบริการไม่ตรงรายการเดิม';END IF;
 ELSE
  SELECT table_name INTO table_label FROM public.restaurant_tables WHERE id=s.table_id AND vendor_id=p_vendor;
  IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบโต๊ะของบริการนี้';END IF;
  SELECT branch_name INTO branch_label FROM public.branches WHERE id=p_branch;SELECT name INTO store_label FROM public.vendors WHERE id=p_vendor;
  payload:=jsonb_build_object('kind','order_ticket','requested_by',p_actor,'requested_at',t.recorded_at,'net',0,'order',jsonb_build_object(
   'id','service-start:'||t.id,'service_start_notice',true,'requested_by',p_actor,'created_at',t.recorded_at,'displayTitle','โต๊ะ '||table_label,'branchName',branch_label,'reference_no',t.id,
   'items',jsonb_build_array(jsonb_build_object('id',t.menu_item_id,'category_id',t.category_id,'name',t.service_name,'qty',t.quantity,'price',t.hourly_rate,
   'option','เริ่ม '||to_char(t.started_at at time zone 'Asia/Bangkok','DD/MM/YYYY HH24:MI')||' | จำนวน '||t.quantity||' | ราคา '||t.hourly_rate||' บาท/ชั่วโมง/หน่วย','note',t.label))));
  INSERT INTO public.staff_print_requests(vendor_id,branch_id,table_id,table_session_id,member_id,actor_name,kind,snapshot,request_id)
  VALUES(p_vendor,p_branch,s.table_id,s.id,p_member,p_actor,'order_ticket',payload,t.id) RETURNING * INTO j;
 END IF;
 RETURN (to_jsonb(t)-'request_id')||jsonb_build_object('print_request',jsonb_build_object('id',j.id,'state',j.state));
END $$;

CREATE OR REPLACE FUNCTION public.guard_timed_service_order() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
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
    or jsonb_array_length(NEW.items)<>1 or NEW.order_status<>'served' or NEW.subtotal is distinct from t.amount or item->>'id' is distinct from t.menu_item_id::text or (item->>'qty')::numeric is distinct from t.billed_hours*t.quantity or (item->>'service_quantity')::integer is distinct from t.quantity or (item->>'service_billed_hours')::integer is distinct from t.billed_hours or (item->>'price')::numeric is distinct from t.hourly_rate
    or (item->>'service_percent_allowed')::boolean is distinct from t.percent_allowed then raise exception 'ค่าบริการจับเวลาไม่ตรงรายการที่ระบบคำนวณ';end if;
  else
   select coalesce(bool_or(main.timed_service),false) into hourly from public.menu_items m join public.categories c on c.id=m.category_id and c.vendor_id=m.vendor_id join public.main_categories main on main.id=c.main_category_id and main.vendor_id=m.vendor_id where m.vendor_id=NEW.vendor_id and m.id::text=item->>'id';
   if hourly then raise exception 'บริการรายชั่วโมงต้องให้พนักงานใส่เวลาเริ่มและกดหยุดก่อนเช็คบิล';end if;
  end if;
 end loop;
 return NEW;
end $$;

CREATE OR REPLACE FUNCTION public.pos_stop_service_timer_v2(p_vendor text,p_branch uuid,p_session uuid,p_timer uuid,p_actor text,p_finished timestamptz) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare s public.table_sessions;t public.table_service_timers;finished timestamptz:=coalesce(p_finished,statement_timestamp());seconds bigint;hours integer;order_uuid uuid;items jsonb;
begin
 s:=public.pos_timer_session(p_vendor,p_branch,p_session,true);
 select * into t from public.table_service_timers where id=p_timer and vendor_id=p_vendor and table_session_id=s.id for update;
 if not found then raise exception 'ไม่พบบริการของบิลนี้';end if;
 if t.state='stopped' then if p_finished is not null and p_finished is distinct from t.stopped_at then raise exception 'รายการนี้หยุดแล้ว เวลาหยุดเดิมต่างกัน กรุณาโหลดล่าสุด';end if;return to_jsonb(t)-'request_id';end if;
 if t.state<>'running' or s.session_status in('closed','cancelled','canceled','rejected') or coalesce(s.payment_status,'unpaid') not in('unpaid','') then raise exception 'บิลหรือบริการไม่พร้อมหยุด กรุณาโหลดล่าสุด';end if;
 if finished<t.started_at or finished>statement_timestamp() then raise exception 'เวลาหยุดต้องไม่ก่อนเวลาเริ่มและไม่เกินเวลาปัจจุบัน';end if;
 seconds:=greatest(0,floor(extract(epoch from(finished-t.started_at)))::bigint);hours:=greatest(1,ceil(seconds/3600.0)::integer);order_uuid:=gen_random_uuid();
 update public.table_service_timers set stopped_at=finished,elapsed_seconds=seconds,billed_hours=hours,amount=round(hourly_rate*hours*quantity,2),state='stopped',order_id=order_uuid,stopped_by=p_actor,
 history=history||jsonb_build_array(jsonb_build_object('at',statement_timestamp(),'action','stop','actor',p_actor,'effective_stop',finished,'quantity',t.quantity)) where id=t.id returning * into t;
 items:=jsonb_build_array(jsonb_build_object('id',t.menu_item_id,'category_id',t.category_id,'name',t.service_name,'price',t.hourly_rate,'qty',t.billed_hours*t.quantity,'service_quantity',t.quantity,'service_billed_hours',t.billed_hours,'unit','ชั่วโมง','status','served','service_timer_id',t.id,'service_percent_allowed',t.percent_allowed,
 'option',coalesce(nullif(t.label,''),'บริการจับเวลา')||' | เริ่ม '||to_char(t.started_at at time zone 'Asia/Bangkok','DD/MM/YYYY HH24:MI')||' - หยุด '||to_char(t.stopped_at at time zone 'Asia/Bangkok','DD/MM/YYYY HH24:MI')||' | จำนวน '||t.quantity||' × '||t.billed_hours||' ชั่วโมง'));
 insert into public.table_orders(id,vendor_id,branch_id,table_session_id,table_id,items,subtotal,order_status,created_at) values(order_uuid,p_vendor,p_branch,s.id,s.table_id,items,t.amount,'served',finished);
 update public.table_sessions set gross_amount=coalesce(gross_amount,bill_amount,0)+t.amount,running_timer_count=running_timer_count-1 where id=s.id;
 return to_jsonb(t)-'request_id';
end $$;

-- Existing clients stopping without a supplied time still use server time and the stored quantity.
CREATE OR REPLACE FUNCTION public.pos_stop_service_timer(p_vendor text,p_branch uuid,p_session uuid,p_timer uuid,p_actor text)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT public.pos_stop_service_timer_v2(p_vendor,p_branch,p_session,p_timer,p_actor,NULL);
$$;
REVOKE ALL ON FUNCTION public.pos_start_service_timer_v2(text,uuid,uuid,uuid,timestamptz,text,text,uuid,integer,uuid),public.pos_stop_service_timer_v2(text,uuid,uuid,uuid,text,timestamptz) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pos_start_service_timer_v2(text,uuid,uuid,uuid,timestamptz,text,text,uuid,integer,uuid),public.pos_stop_service_timer_v2(text,uuid,uuid,uuid,text,timestamptz) TO service_role;
