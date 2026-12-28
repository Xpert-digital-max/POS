-- Existing cashier screens retain their mutation shapes; authorization is server-side.
CREATE OR REPLACE FUNCTION public.staff_cashier_mutation(p_context jsonb,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE c jsonb:=p_context;vendor text:=p_context->>'vendor_id';branch uuid:=(p_context->>'branch_id')::uuid;resource text:=p_data->>'resource';method text:=p_data->>'method';q jsonb:=coalesce(p_data->'query','{}');body jsonb:=p_data->'body';ids uuid[];ident uuid;s public.table_sessions;o public.table_orders;t public.restaurant_tables;r jsonb;k text;olditem jsonb;newitem jsonb;nextitems jsonb:='[]';n integer;status text;
BEGIN
 IF resource LIKE 'rpc/%' THEN
  ident:=(body->>'p_session_id')::uuid;
  IF resource IN('rpc/update_table_order_status','rpc/cancel_table_order') THEN
   SELECT * INTO o FROM public.table_orders WHERE id=(body->>'p_order_id')::uuid AND vendor_id=vendor;
   IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบออเดอร์ของร้านนี้';END IF;ident:=o.table_session_id;
  END IF;
  SELECT * INTO s FROM public.table_sessions WHERE id=ident AND vendor_id=vendor;
  IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบบิลของร้านนี้';END IF;
  IF branch IS NULL THEN SELECT coalesce(s.branch_id,rt.branch_id,(SELECT id FROM public.branches WHERE merchant_id=vendor ORDER BY coalesce(branch_name='สาขาหลัก',false) DESC,id LIMIT 1)) INTO branch FROM public.restaurant_tables rt WHERE rt.id=s.table_id; c:=c||jsonb_build_object('branch_id',branch);END IF;
  s:=public.pos_timer_session(vendor,branch,s.id,true);
  IF resource='rpc/staff_close_bill_snapshot' THEN
   PERFORM public.staff_require(c,'close_tables');
   IF body->>'p_payment_method' NOT IN('cash','transfer') THEN RAISE EXCEPTION 'วิธีชำระไม่ถูกต้อง';END IF;
   r:=public.staff_close_bill_snapshot(s.id,vendor,(body->>'p_revision')::integer,body->>'p_payment_method');
   UPDATE public.staff_payment_quotes SET state='closed' WHERE table_session_id=s.id AND state IN('active','pending_review');
   PERFORM public.staff_log(c,'cashier_payment_closed',s.id,jsonb_build_object('method',body->>'p_payment_method','amount',s.bill_amount,'revision',s.discount_revision,'slip_submitters',(SELECT jsonb_agg(jsonb_build_object('id',x.id,'name',x.actor_name,'state',x.state)) FROM public.staff_slip_submissions x WHERE x.table_session_id=s.id)));
  ELSIF resource='rpc/staff_set_bill_discount' THEN
   PERFORM public.staff_require(c,'apply_discount');r:=to_jsonb(public.staff_set_bill_discount(s.id,vendor,(body->>'p_revision')::integer,body->>'p_type',(body->>'p_value')::numeric,body->>'p_category',body->>'p_note'));
   PERFORM public.staff_log(c,'bill_discount_changed',s.id,jsonb_build_object('type',body->>'p_type','value',body->'p_value','revision',s.discount_revision));
  ELSIF resource='rpc/staff_cancel_empty_table_session' THEN
   PERFORM public.staff_require(c,'close_tables');IF s.running_timer_count>0 OR s.session_status='closed' OR EXISTS(SELECT 1 FROM public.table_orders WHERE table_session_id=s.id AND order_status NOT IN('cancelled','canceled','rejected')) THEN RAISE EXCEPTION 'โต๊ะมีรายการหรือปิดแล้ว ไม่สามารถยกเลิกการเปิดโต๊ะ';END IF;
   UPDATE public.table_sessions SET session_status='cancelled',payment_status='unpaid',payment_method=NULL,closed_at=now() WHERE id=s.id;r:=jsonb_build_object('success',true);PERFORM public.staff_log(c,'empty_table_cancelled',s.id,'{}');
  ELSIF resource IN('rpc/update_table_order_status','rpc/cancel_table_order') THEN
   PERFORM public.staff_require(c,CASE WHEN resource='rpc/cancel_table_order' THEN 'close_tables' ELSE 'manage_orders' END);
   status:=CASE WHEN resource='rpc/cancel_table_order' THEN 'cancelled' ELSE body->>'p_new_status' END;
   IF status NOT IN('new','accepted','preparing','ready','served','cancelled') THEN RAISE EXCEPTION 'สถานะอาหารไม่ถูกต้อง';END IF;
   IF s.session_status IN('closed','cancelled','canceled') AND status<>'served' THEN RAISE EXCEPTION 'บิลนี้ปิดแล้ว';END IF;
   UPDATE public.table_orders SET order_status=status WHERE id=o.id;
   PERFORM public.staff_log(c,'order_status_changed',s.id,jsonb_build_object('order_id',o.id,'status',status));r:=jsonb_build_object('success',true);
  ELSE RAISE EXCEPTION 'คำสั่งเก่าไม่รองรับ กรุณาโหลดหน้าใหม่';END IF;RETURN r;
 END IF;
 IF method NOT IN('POST','PATCH','DELETE') THEN RAISE EXCEPTION 'คำสั่งไม่ถูกต้อง';END IF;
 IF q?'vendor_id' AND q->>'vendor_id'<>'eq.'||vendor THEN RAISE EXCEPTION 'ไม่ใช่ข้อมูลของร้านนี้';END IF;
 FOR k IN SELECT jsonb_object_keys(q) LOOP IF k NOT IN('id','vendor_id','select','items','columns','table_session_id') THEN RAISE EXCEPTION 'เงื่อนไขไม่ถูกต้อง';END IF;END LOOP;
 IF q?'table_session_id' AND resource<>'table_orders' THEN RAISE EXCEPTION 'เงื่อนไขบิลใช้ได้เฉพาะรายการอาหาร';END IF;
 IF resource='restaurant_tables' THEN
  PERFORM public.staff_require(c,'manage_tables');
  IF method='POST' THEN
   IF jsonb_typeof(body)='array' AND jsonb_array_length(body)=1 THEN body:=body->0;END IF;
   IF body?'vendor_id' AND body->>'vendor_id'<>vendor THEN RAISE EXCEPTION 'ไม่ใช่ร้านนี้';END IF;
   IF branch IS NULL THEN branch:=nullif(body->>'branch_id','')::uuid;END IF;
   IF branch IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.branches WHERE id=branch AND merchant_id=vendor) THEN RAISE EXCEPTION 'ไม่ใช่สาขานี้';END IF;
   IF length(btrim(body->>'table_name')) NOT BETWEEN 1 AND 100 OR nullif(body->>'table_token','') IS NULL THEN RAISE EXCEPTION 'ตรวจชื่อโต๊ะและ QR';END IF;
   INSERT INTO public.restaurant_tables(vendor_id,branch_id,table_name,table_token,is_active)VALUES(vendor,branch,btrim(body->>'table_name'),body->>'table_token',true)RETURNING * INTO t;
  ELSE
   ids:=public.staff_filter_ids(q);IF cardinality(ids)<>1 THEN RAISE EXCEPTION 'แก้ได้ครั้งละหนึ่งโต๊ะ';END IF;
   SELECT * INTO t FROM public.restaurant_tables WHERE id=ids[1] AND vendor_id=vendor FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบโต๊ะ';END IF;
   IF branch IS NULL THEN branch:=coalesce(t.branch_id,(SELECT id FROM public.branches WHERE merchant_id=vendor ORDER BY coalesce(branch_name='สาขาหลัก',false) DESC,id LIMIT 1));c:=c||jsonb_build_object('branch_id',branch);END IF;
   t:=public.staff_table_scope(c,t.id,true);
   IF method='DELETE' OR body->>'is_active'='false' THEN IF EXISTS(SELECT 1 FROM public.table_sessions WHERE table_id=t.id AND session_status NOT IN('closed','cancelled','canceled','rejected')) THEN RAISE EXCEPTION 'ปิดบิลก่อนลบโต๊ะ';END IF;body:=jsonb_build_object('is_active',false);END IF;
   FOR k IN SELECT jsonb_object_keys(body) LOOP IF k NOT IN('table_name','is_active') THEN RAISE EXCEPTION 'แก้ได้เฉพาะชื่อหรือปิดใช้โต๊ะ';END IF;END LOOP;
   IF body?'table_name' AND length(btrim(body->>'table_name')) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'ตรวจชื่อโต๊ะ';END IF;
   UPDATE public.restaurant_tables SET table_name=coalesce(body->>'table_name',table_name),is_active=coalesce((body->>'is_active')::boolean,is_active) WHERE id=t.id RETURNING * INTO t;
  END IF;
  PERFORM public.staff_log(c,'table_changed',t.id,body);RETURN jsonb_build_array(to_jsonb(t));
 END IF;
 ids:=public.staff_filter_ids(q);IF cardinality(ids)<>1 OR method<>'PATCH' THEN RAISE EXCEPTION 'แก้ได้ครั้งละหนึ่งรายการ';END IF;ident:=ids[1];
 IF resource='table_orders' THEN
  SELECT * INTO o FROM public.table_orders WHERE id=ident AND vendor_id=vendor;
  IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบออเดอร์';END IF;
  IF q?'table_session_id' AND q->>'table_session_id' IS DISTINCT FROM 'eq.'||o.table_session_id::text THEN RETURN '[]'::jsonb;END IF;
  ident:=o.table_session_id;
 ELSIF resource='table_service_requests' THEN
  SELECT table_session_id INTO ident FROM public.table_service_requests WHERE id=ident AND vendor_id=vendor;
 END IF;
 SELECT * INTO s FROM public.table_sessions WHERE id=ident AND vendor_id=vendor;
 IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบบิลของร้านนี้';END IF;
 IF branch IS NULL THEN SELECT coalesce(s.branch_id,rt.branch_id,(SELECT id FROM public.branches WHERE merchant_id=vendor ORDER BY coalesce(branch_name='สาขาหลัก',false) DESC,id LIMIT 1)) INTO branch FROM public.restaurant_tables rt WHERE rt.id=s.table_id;c:=c||jsonb_build_object('branch_id',branch);END IF;
 s:=public.pos_timer_session(vendor,branch,s.id,true);
 IF resource='table_orders' THEN
  PERFORM public.staff_require(c,'manage_orders');SELECT * INTO o FROM public.table_orders WHERE id=o.id FOR UPDATE;
  IF q?'items' AND q->>'items'<>'eq.'||o.items::text THEN
   BEGIN IF substring(q->>'items' FROM 4)::jsonb IS DISTINCT FROM o.items THEN RETURN '[]';END IF;EXCEPTION WHEN invalid_text_representation THEN RAISE EXCEPTION 'รายการเปลี่ยนแล้ว กรุณาโหลดใหม่';END;
  END IF;
  FOR k IN SELECT jsonb_object_keys(body) LOOP IF k NOT IN('items','order_status') THEN RAISE EXCEPTION 'แก้ราคาอาหารผ่านคำสั่งนี้ไม่ได้';END IF;END LOOP;
  IF body?'items' THEN
   IF jsonb_typeof(body->'items')<>'array' OR jsonb_array_length(body->'items')<>jsonb_array_length(o.items) THEN RAISE EXCEPTION 'ห้ามเปลี่ยนรายการหรือจำนวนอาหารผ่านคำสั่งสถานะ';END IF;
   FOR n IN 0..jsonb_array_length(o.items)-1 LOOP
    olditem:=o.items->n;newitem:=body->'items'->n;
    IF (newitem-'status'-'reject_reason') IS DISTINCT FROM (olditem-'status'-'reject_reason') THEN RAISE EXCEPTION 'ราคา จำนวน หรือตัวเลือกอาหารเปลี่ยนแล้ว';END IF;
    status:=lower(coalesce(newitem->>'status','pending'));IF status NOT IN('pending','new','accepted','preparing','done','ready','served','rejected','cancelled','canceled') THEN RAISE EXCEPTION 'สถานะอาหารไม่ถูกต้อง';END IF;
    IF status IN('rejected','cancelled','canceled') AND status IS DISTINCT FROM lower(olditem->>'status') THEN PERFORM public.staff_require(c,'close_tables');END IF;
    nextitems:=nextitems||jsonb_build_array(newitem);
   END LOOP;
  ELSE nextitems:=o.items;END IF;
  status:=coalesce(body->>'order_status',o.order_status);
  IF status NOT IN('pending','new','accepted','preparing','done','ready','served','rejected','cancelled','canceled') THEN RAISE EXCEPTION 'สถานะออเดอร์ไม่ถูกต้อง';END IF;
  IF status IN('rejected','cancelled','canceled') THEN PERFORM public.staff_require(c,'close_tables');END IF;
  IF s.session_status IN('closed','cancelled','canceled') THEN RAISE EXCEPTION 'บิลนี้ปิดแล้ว ให้ล้างรายการผ่านหน้าครัว';END IF;
  UPDATE public.table_orders SET items=nextitems,order_status=status WHERE id=o.id RETURNING to_jsonb(table_orders) INTO r;
 ELSIF resource='table_sessions' THEN
  PERFORM public.staff_require(c,'close_tables');
  FOR k IN SELECT jsonb_object_keys(body) LOOP IF k NOT IN('session_status','payment_status','payment_method') THEN RAISE EXCEPTION 'ห้ามแก้ยอดบิลโดยตรง';END IF;END LOOP;
  IF coalesce(body->>'session_status','open')<>'open' OR coalesce(body->>'payment_status','unpaid')<>'unpaid' OR body->>'payment_method' IS NOT NULL OR s.session_status IN('closed','cancelled','canceled') THEN RAISE EXCEPTION 'รับเงินผ่านปุ่มยืนยันยอดเช็คบิลเท่านั้น';END IF;
  UPDATE public.table_sessions SET session_status='open',payment_status='unpaid',payment_method=NULL WHERE id=s.id RETURNING to_jsonb(table_sessions) INTO r;
  UPDATE public.staff_payment_quotes SET state='cancelled' WHERE table_session_id=s.id AND state IN('active','pending_review');
 ELSIF resource='table_service_requests' THEN
  PERFORM public.staff_require(c,'manage_orders');IF body<>jsonb_build_object('status','completed') THEN RAISE EXCEPTION 'คำสั่งไม่ถูกต้อง';END IF;
  UPDATE public.table_service_requests SET status='completed' WHERE id=ids[1] RETURNING to_jsonb(table_service_requests) INTO r;
 ELSE RAISE EXCEPTION 'คำสั่งไม่รองรับ';END IF;
 PERFORM public.staff_log(c,'cashier_'||resource,s.id,jsonb_build_object('id',ids[1],'fields',(SELECT jsonb_agg(x) FROM jsonb_object_keys(body)x)));RETURN jsonb_build_array(r);
END $$;
