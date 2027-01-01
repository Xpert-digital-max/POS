-- Permit advance start times within the same 06:00 business day. No amount posts until a valid stop.
CREATE OR REPLACE FUNCTION public.pos_start_service_timer(p_vendor text,p_branch uuid,p_session uuid,p_item uuid,p_started timestamptz,p_label text,p_actor text,p_request uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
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
 if p_request is null or p_started is null or (p_started>statement_timestamp() and p_started>=earliest+interval '1 day') or p_started<earliest or length(coalesce(p_label,''))>100 then raise exception 'ตรวจวันและเวลาเริ่ม ล่วงหน้าได้เฉพาะวันขายของบิล (ตัดรอบ 06:00) และห้ามก่อนวันขาย';end if;
 select mi.*,c.id sub_id,main.id main_id,mi.percent_discount_allowed and coalesce(c.percent_discount_allowed,true) allowed into m from public.menu_items mi join public.categories c on c.id=mi.category_id and c.vendor_id=mi.vendor_id join public.main_categories main on main.id=c.main_category_id and main.vendor_id=mi.vendor_id where mi.id=p_item and mi.vendor_id=p_vendor and mi.is_available and main.timed_service;
 if not found or m.price is null or m.price<=0 or m.price::text in('NaN','Infinity','-Infinity') then raise exception 'เลือกรายการในหมวดจับเวลาที่มีราคาต่อชั่วโมงมากกว่า 0';end if;
 insert into public.table_service_timers(vendor_id,branch_id,table_session_id,menu_item_id,category_id,main_category_id,service_name,hourly_rate,percent_allowed,label,started_at,actor,request_id)
 values(p_vendor,p_branch,s.id,m.id,m.sub_id,m.main_id,m.name,m.price,m.allowed,btrim(coalesce(p_label,'')),p_started,p_actor,p_request) returning * into t;
 update public.table_sessions set running_timer_count=running_timer_count+1 where id=s.id;
 return to_jsonb(t)-'request_id';
end $$;

CREATE OR REPLACE FUNCTION public.pos_get_service_timers(p_vendor text,p_branch uuid,p_session uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
declare s public.table_sessions;timers jsonb;items jsonb;earliest timestamptz;
begin
 s:=public.pos_timer_session(p_vendor,p_branch,p_session,false);
 earliest:=((((coalesce(s.opened_at,s.created_at) at time zone 'Asia/Bangkok')-interval '6 hours')::date)+time '06:00') at time zone 'Asia/Bangkok';
 select coalesce(jsonb_agg(to_jsonb(t)-'request_id' order by t.started_at,t.id),'[]'::jsonb) into timers from public.table_service_timers t where t.table_session_id=s.id and t.vendor_id=p_vendor;
 select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'name',m.name,'price',m.price,'category_name',c.name,'main_name',main.name) order by main.name,c.name,m.name),'[]'::jsonb) into items
 from public.menu_items m join public.categories c on c.id=m.category_id and c.vendor_id=m.vendor_id join public.main_categories main on main.id=c.main_category_id and main.vendor_id=m.vendor_id where m.vendor_id=p_vendor and m.is_available and main.timed_service;
 return jsonb_build_object('timers',timers,'items',items,'server_now',statement_timestamp(),'earliest_start_at',earliest,'latest_start_at',greatest(earliest+interval '1 day'-interval '1 second',statement_timestamp()),'session_status',s.session_status,'payment_status',s.payment_status,'running_count',s.running_timer_count);
end $$;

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
   'id','service-start:'||t.id,'service_start_notice',true,'service_scheduled_notice',t.started_at>t.recorded_at,'requested_by',p_actor,'created_at',t.recorded_at,'displayTitle','โต๊ะ '||table_label,'branchName',branch_label,'reference_no',t.id,
   'items',jsonb_build_array(jsonb_build_object('id',t.menu_item_id,'category_id',t.category_id,'name',t.service_name,'qty',t.quantity,'price',t.hourly_rate,
   'option',CASE WHEN t.started_at>t.recorded_at THEN 'กำหนดเริ่ม ' ELSE 'เริ่ม ' END||to_char(t.started_at at time zone 'Asia/Bangkok','DD/MM/YYYY HH24:MI')||' | จำนวน '||t.quantity||' | ราคา '||t.hourly_rate||' บาท/ชั่วโมง/หน่วย','note',t.label))));
  INSERT INTO public.staff_print_requests(vendor_id,branch_id,table_id,table_session_id,member_id,actor_name,kind,snapshot,request_id)
  VALUES(p_vendor,p_branch,s.table_id,s.id,p_member,p_actor,'order_ticket',payload,t.id) RETURNING * INTO j;
 END IF;
 RETURN (to_jsonb(t)-'request_id')||jsonb_build_object('print_request',jsonb_build_object('id',j.id,'state',j.state));
END $$;
