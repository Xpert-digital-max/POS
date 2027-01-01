-- Cross-day reservations are not sales bills until their scheduled business day.
CREATE TABLE public.service_reservations(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),vendor_id text NOT NULL REFERENCES public.vendors(id),branch_id uuid NOT NULL REFERENCES public.branches(id),table_id uuid NOT NULL REFERENCES public.restaurant_tables(id),
 menu_item_id uuid NOT NULL,category_id uuid NOT NULL,main_category_id uuid NOT NULL,service_name text NOT NULL,hourly_rate numeric(12,2) NOT NULL CHECK(hourly_rate>0),percent_allowed boolean NOT NULL,
 quantity integer NOT NULL CHECK(quantity BETWEEN 1 AND 999),planned_start timestamptz NOT NULL,label text NOT NULL DEFAULT '',actor text NOT NULL,member_id uuid,
 request_id uuid NOT NULL UNIQUE,state text NOT NULL DEFAULT 'booked' CHECK(state IN('booked','activated','cancelled','needs_review')),
 session_id uuid REFERENCES public.table_sessions(id),timer_id uuid UNIQUE REFERENCES public.table_service_timers(id),created_at timestamptz NOT NULL DEFAULT now(),activated_at timestamptz,cancelled_at timestamptz,cancel_reason text,
 last_error text,next_attempt_at timestamptz NOT NULL DEFAULT now(),history jsonb NOT NULL DEFAULT '[]');
ALTER TABLE public.service_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.service_reservations FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.service_reservations TO service_role;
CREATE INDEX service_reservations_due ON public.service_reservations(planned_start,next_attempt_at) WHERE state='booked';
CREATE INDEX service_reservations_scope ON public.service_reservations(vendor_id,branch_id,table_id,planned_start);
CREATE UNIQUE INDEX service_reservations_slot ON public.service_reservations(vendor_id,branch_id,table_id,planned_start) WHERE state IN('booked','activated','needs_review');
ALTER TABLE public.table_service_timers ADD COLUMN reservation_id uuid UNIQUE REFERENCES public.service_reservations(id);

CREATE FUNCTION public.pos_reservation_day_lock(p_vendor text,p_branch uuid,p_day date) RETURNS void LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT pg_advisory_xact_lock(hashtextextended('npx-reservation-day:'||p_vendor||':'||p_branch||':'||p_day,0));
$$;
CREATE FUNCTION public.pos_create_service_reservation(p_vendor text,p_branch uuid,p_table uuid,p_item uuid,p_start timestamptz,p_quantity integer,p_label text,p_actor text,p_member uuid,p_request uuid,p_expected_rate numeric)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE t public.restaurant_tables;r public.service_reservations;m record;day date;
BEGIN
 IF p_request IS NULL OR p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 999 OR length(coalesce(p_label,''))>200 OR length(coalesce(p_actor,'')) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'ตรวจจำนวน หมายเหตุ และผู้บันทึก';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request::text,1));
 SELECT * INTO r FROM public.service_reservations WHERE request_id=p_request;
 IF FOUND THEN
  IF ROW(r.vendor_id,r.branch_id,r.table_id,r.menu_item_id,r.planned_start,r.quantity,r.label,r.actor,r.member_id,r.hourly_rate) IS DISTINCT FROM ROW(p_vendor,p_branch,p_table,p_item,p_start,p_quantity,btrim(coalesce(p_label,'')),p_actor,p_member,p_expected_rate) THEN RAISE EXCEPTION 'คำขอซ้ำแต่ข้อมูลจองต่างกัน';END IF;RETURN to_jsonb(r)-'request_id';
 END IF;
 IF p_start IS NULL OR p_start<=statement_timestamp() OR p_start>statement_timestamp()+interval '365 days' OR extract(second from p_start)<>0 OR mod(extract(minute from p_start)::integer,15)<>0 THEN RAISE EXCEPTION 'เลือกเวลาอนาคตภายใน 365 วัน นาที 00/15/30/45';END IF;
 day:=((p_start at time zone 'Asia/Bangkok')-interval '6 hours')::date;
 PERFORM public.pos_reservation_day_lock(p_vendor,p_branch,day);
 IF EXISTS(SELECT 1 FROM public.table_sales_closings WHERE vendor_id=p_vendor AND branch_id=p_branch AND business_day=day) THEN RAISE EXCEPTION 'วันขายนี้ปิดรอบแล้ว';END IF;
 t:=public.staff_table_scope(jsonb_build_object('vendor_id',p_vendor,'branch_id',p_branch),p_table,true);
 SELECT mi.*,c.id sub_id,main.id main_id,mi.percent_discount_allowed AND coalesce(c.percent_discount_allowed,true) allowed INTO m FROM public.menu_items mi JOIN public.categories c ON c.id=mi.category_id AND c.vendor_id=mi.vendor_id JOIN public.main_categories main ON main.id=c.main_category_id AND main.vendor_id=mi.vendor_id WHERE mi.id=p_item AND mi.vendor_id=p_vendor AND mi.is_available AND main.timed_service;
 IF NOT FOUND OR m.price IS NULL OR m.price<=0 OR m.price::text IN('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'เลือกรายการบริการรายชั่วโมงที่พร้อมขาย';END IF;
 IF m.price IS DISTINCT FROM p_expected_rate THEN RAISE EXCEPTION 'ราคาบริการเปลี่ยนแล้ว กรุณาโหลดรายการและยืนยันราคาใหม่';END IF;
 IF EXISTS(SELECT 1 FROM public.service_reservations WHERE vendor_id=p_vendor AND branch_id=p_branch AND table_id=t.id AND planned_start=p_start AND state IN('booked','activated','needs_review')) THEN RAISE EXCEPTION 'โต๊ะนี้มีจองเวลาเดียวกันแล้ว ให้แก้จำนวนโดยยกเลิกรายการเดิมก่อน';END IF;
 INSERT INTO public.service_reservations(vendor_id,branch_id,table_id,menu_item_id,category_id,main_category_id,service_name,hourly_rate,percent_allowed,quantity,planned_start,label,actor,member_id,request_id,history)
 VALUES(p_vendor,p_branch,t.id,m.id,m.sub_id,m.main_id,m.name,m.price,m.allowed,p_quantity,p_start,btrim(coalesce(p_label,'')),p_actor,p_member,p_request,jsonb_build_array(jsonb_build_object('at',statement_timestamp(),'action','book','actor',p_actor))) RETURNING * INTO r;
 RETURN to_jsonb(r)-'request_id';
END $$;

-- Invoker worker, private to the scheduler/service role. Charges begin at planned_start,
-- not at cron execution time. Each reservation gets its own bill to avoid mixing customers.
CREATE FUNCTION public.pos_activate_due_reservations(p_limit integer DEFAULT 100) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE r public.service_reservations;t public.restaurant_tables;s public.table_sessions;timer public.table_service_timers;payload jsonb;day date;today date;done integer:=0;failed integer:=0;err text;
BEGIN
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'invalid batch size';END IF;
 today:=((statement_timestamp() at time zone 'Asia/Bangkok')-interval '6 hours')::date;
 FOR r IN SELECT * FROM public.service_reservations WHERE state='booked' AND planned_start<=statement_timestamp() AND next_attempt_at<=statement_timestamp() ORDER BY planned_start,id LIMIT p_limit FOR UPDATE SKIP LOCKED LOOP
  BEGIN
   day:=((r.planned_start at time zone 'Asia/Bangkok')-interval '6 hours')::date;
   PERFORM public.pos_reservation_day_lock(r.vendor_id,r.branch_id,day);
   IF day<>today OR EXISTS(SELECT 1 FROM public.table_sales_closings WHERE vendor_id=r.vendor_id AND branch_id=r.branch_id AND business_day=day) THEN
    UPDATE public.service_reservations SET state='needs_review',last_error='เลยวันขายหรือวันขายปิดรอบแล้ว ต้องตรวจสอบรายการจอง ไม่เปิดบิลย้อนหลังอัตโนมัติ' WHERE id=r.id;failed:=failed+1;CONTINUE;
   END IF;
   t:=public.staff_table_scope(jsonb_build_object('vendor_id',r.vendor_id,'branch_id',r.branch_id),r.table_id,true);
   INSERT INTO public.table_sessions(vendor_id,branch_id,table_id,session_status,payment_status,bill_amount,opened_at)
   VALUES(r.vendor_id,r.branch_id,t.id,'open','unpaid',0,r.planned_start) RETURNING * INTO s;
   INSERT INTO public.table_service_timers(vendor_id,branch_id,table_session_id,menu_item_id,category_id,main_category_id,service_name,hourly_rate,percent_allowed,label,quantity,started_at,actor,request_id,reservation_id,history)
   VALUES(r.vendor_id,r.branch_id,s.id,r.menu_item_id,r.category_id,r.main_category_id,r.service_name,r.hourly_rate,r.percent_allowed,r.label,r.quantity,r.planned_start,r.actor,r.id,r.id,jsonb_build_array(jsonb_build_object('at',statement_timestamp(),'action','reservation_auto_start','actor','scheduler','booked_by',r.actor,'planned_start',r.planned_start))) RETURNING * INTO timer;
   UPDATE public.table_sessions SET running_timer_count=running_timer_count+1 WHERE id=s.id;
   payload:=jsonb_build_object('kind','order_ticket','requested_by',r.actor,'requested_at',statement_timestamp(),'net',0,'order',jsonb_build_object('id','service-start:'||timer.id,'service_start_notice',true,'requested_by',r.actor,'created_at',statement_timestamp(),'displayTitle','โต๊ะ '||t.table_name,'branchName',(SELECT branch_name FROM public.branches WHERE id=r.branch_id),'reference_no',timer.id,
    'items',jsonb_build_array(jsonb_build_object('id',r.menu_item_id,'category_id',r.category_id,'name',r.service_name,'qty',r.quantity,'price',r.hourly_rate,'option','เริ่มตามเวลาจอง '||to_char(r.planned_start at time zone 'Asia/Bangkok','DD/MM/YYYY HH24:MI')||' | จำนวน '||r.quantity||' | ราคา '||r.hourly_rate||' บาท/ชั่วโมง/หน่วย','note',r.label))));
   INSERT INTO public.staff_print_requests(vendor_id,branch_id,table_id,table_session_id,member_id,actor_name,kind,snapshot,request_id) VALUES(r.vendor_id,r.branch_id,t.id,s.id,r.member_id,r.actor,'order_ticket',payload,timer.id);
   UPDATE public.service_reservations SET state='activated',session_id=s.id,timer_id=timer.id,activated_at=statement_timestamp(),last_error=NULL,history=history||jsonb_build_array(jsonb_build_object('at',statement_timestamp(),'action','auto_start','actor','scheduler','session_id',s.id,'timer_id',timer.id)) WHERE id=r.id;
   done:=done+1;
  EXCEPTION WHEN OTHERS THEN
   GET STACKED DIAGNOSTICS err=MESSAGE_TEXT;
   UPDATE public.service_reservations SET last_error=left(err,1000),next_attempt_at=statement_timestamp()+interval '1 minute' WHERE id=r.id;failed:=failed+1;
  END;
 END LOOP;
 RETURN jsonb_build_object('started',done,'failed',failed);
END $$;

CREATE FUNCTION public.pos_list_service_reservations(p_vendor text,p_branch uuid,p_table uuid DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE rows jsonb;items jsonb;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.branches WHERE id=p_branch AND merchant_id=p_vendor) THEN RAISE EXCEPTION 'ไม่พบสาขาของร้านนี้';END IF;
 IF p_table IS NOT NULL THEN PERFORM public.staff_table_scope(jsonb_build_object('vendor_id',p_vendor,'branch_id',p_branch),p_table,false);END IF;
 SELECT coalesce(jsonb_agg(x ORDER BY x.planned_start,x.id),'[]') INTO rows FROM(
  SELECT r.id,r.service_name,r.hourly_rate,r.quantity,r.label,r.planned_start,r.actor,r.last_error,r.timer_id,
   coalesce(timer.table_session_id,r.session_id) session_id,CASE WHEN r.state='activated' THEN s.table_id ELSE r.table_id END table_id,r.table_id reserved_table_id,
   CASE WHEN r.state='activated' AND timer.state='cancelled' THEN 'cancelled' WHEN r.state='activated' AND timer.state='stopped' THEN 'finished' ELSE r.state END state,
   timer.amount,rt.table_name
  FROM public.service_reservations r LEFT JOIN public.table_service_timers timer ON timer.id=r.timer_id LEFT JOIN public.table_sessions s ON s.id=timer.table_session_id
  JOIN public.restaurant_tables rt ON rt.id=CASE WHEN r.state='activated' THEN s.table_id ELSE r.table_id END
  WHERE r.vendor_id=p_vendor AND r.branch_id=p_branch AND (p_table IS NULL OR r.table_id=p_table OR s.table_id=p_table)
   AND (r.state IN('booked','needs_review') OR r.state='activated' AND timer.state='running' OR p_table IS NOT NULL AND r.planned_start>statement_timestamp()-interval '7 days')
  ORDER BY r.planned_start,r.id LIMIT 2001
 )x;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',mi.id,'name',mi.name,'price',mi.price) ORDER BY mi.name),'[]') INTO items
 FROM public.menu_items mi JOIN public.categories c ON c.id=mi.category_id AND c.vendor_id=mi.vendor_id JOIN public.main_categories m ON m.id=c.main_category_id AND m.vendor_id=mi.vendor_id WHERE mi.vendor_id=p_vendor AND mi.is_available AND m.timed_service;
 RETURN jsonb_build_object('rows',rows,'items',items,'server_now',statement_timestamp(),'limit_reached',jsonb_array_length(rows)>2000);
END $$;
CREATE FUNCTION public.pos_cancel_service_reservation(p_vendor text,p_branch uuid,p_id uuid,p_actor text,p_reason text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE r public.service_reservations;sid uuid;
BEGIN
 IF length(btrim(coalesce(p_reason,''))) NOT BETWEEN 1 AND 300 THEN RAISE EXCEPTION 'ระบุเหตุผลยกเลิก';END IF;
 SELECT * INTO r FROM public.service_reservations WHERE id=p_id AND vendor_id=p_vendor AND branch_id=p_branch FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบการจองของสาขานี้';END IF;
 IF r.state='cancelled' THEN RETURN to_jsonb(r)-'request_id';END IF;
 IF r.timer_id IS NOT NULL THEN
  SELECT table_session_id INTO sid FROM public.table_service_timers WHERE id=r.timer_id;
  PERFORM public.pos_cancel_service_timer(p_vendor,p_branch,sid,r.timer_id,p_reason,p_actor);
 END IF;
 UPDATE public.service_reservations SET state='cancelled',cancelled_at=statement_timestamp(),cancel_reason=btrim(p_reason),history=history||jsonb_build_array(jsonb_build_object('at',statement_timestamp(),'action','cancel','actor',p_actor,'reason',p_reason)) WHERE id=r.id RETURNING * INTO r;
 RETURN to_jsonb(r)-'request_id';
END $$;

CREATE FUNCTION public.guard_reservation_sales_day_close() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 PERFORM public.pos_reservation_day_lock(NEW.vendor_id,NEW.branch_id,NEW.business_day);
 IF EXISTS(SELECT 1 FROM public.service_reservations r LEFT JOIN public.table_service_timers t ON t.id=r.timer_id LEFT JOIN public.table_sessions s ON s.id=t.table_session_id
 WHERE r.vendor_id=NEW.vendor_id AND r.branch_id=NEW.branch_id AND ((r.planned_start at time zone 'Asia/Bangkok')-interval '6 hours')::date=NEW.business_day
 AND (r.state IN('booked','needs_review') OR r.state='activated' AND (t.state='running' OR s.session_status NOT IN('closed','cancelled','canceled','rejected')))) THEN RAISE EXCEPTION 'ยังมีการจองในวันขายนี้ที่ต้องจัดการเริ่ม/หยุด/ยกเลิกก่อนปิดงานสิ้นวัน';END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER guard_reservation_sales_day_close BEFORE INSERT ON public.table_sales_closings FOR EACH ROW EXECUTE FUNCTION public.guard_reservation_sales_day_close();
REVOKE ALL ON FUNCTION public.pos_reservation_day_lock(text,uuid,date),public.pos_create_service_reservation(text,uuid,uuid,uuid,timestamptz,integer,text,text,uuid,uuid,numeric),public.pos_activate_due_reservations(integer),public.pos_list_service_reservations(text,uuid,uuid),public.pos_cancel_service_reservation(text,uuid,uuid,text,text),public.guard_reservation_sales_day_close() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pos_reservation_day_lock(text,uuid,date),public.pos_create_service_reservation(text,uuid,uuid,uuid,timestamptz,integer,text,text,uuid,uuid,numeric),public.pos_activate_due_reservations(integer),public.pos_list_service_reservations(text,uuid,uuid),public.pos_cancel_service_reservation(text,uuid,uuid,text,text) TO service_role;
