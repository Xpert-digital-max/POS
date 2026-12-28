CREATE FUNCTION public.staff_table_scope(p_context jsonb,p_table uuid,p_lock boolean DEFAULT false) RETURNS public.restaurant_tables LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE t public.restaurant_tables;main uuid;
BEGIN
 SELECT id INTO main FROM public.branches WHERE merchant_id=p_context->>'vendor_id' ORDER BY coalesce(branch_name='สาขาหลัก',false) DESC,id LIMIT 1;
 IF p_lock THEN SELECT * INTO t FROM public.restaurant_tables WHERE id=p_table AND vendor_id=p_context->>'vendor_id' AND coalesce(branch_id,main)=(p_context->>'branch_id')::uuid FOR UPDATE;
 ELSE SELECT * INTO t FROM public.restaurant_tables WHERE id=p_table AND vendor_id=p_context->>'vendor_id' AND coalesce(branch_id,main)=(p_context->>'branch_id')::uuid;END IF;
 IF NOT FOUND OR NOT t.is_active THEN RAISE EXCEPTION 'ไม่พบโต๊ะของสาขานี้';END IF;RETURN t;
END $$;
CREATE FUNCTION public.staff_log(p_context jsonb,p_action text,p_entity uuid,p_details jsonb DEFAULT '{}') RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN INSERT INTO public.staff_action_log(vendor_id,branch_id,member_id,actor_name,action,entity_id,details)VALUES(p_context->>'vendor_id',(p_context->>'branch_id')::uuid,(p_context->>'member_id')::uuid,p_context->>'actor_name',p_action,p_entity,p_details);END $$;
CREATE FUNCTION public.staff_queue_print(p_context jsonb,p_session uuid,p_kind text,p_request uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE s public.table_sessions;t public.restaurant_tables;j public.staff_print_requests;items jsonb;store_name text;snapshot jsonb;
BEGIN
 IF p_kind NOT IN('table_qr','check_bill') OR p_request IS NULL THEN RAISE EXCEPTION 'คำสั่งพิมพ์ไม่ถูกต้อง';END IF;
 PERFORM public.staff_require(p_context,CASE WHEN p_kind='table_qr' THEN 'print_table_qr' ELSE 'print_bill' END);
 s:=public.pos_timer_session(p_context->>'vendor_id',(p_context->>'branch_id')::uuid,p_session,true);
 t:=public.staff_table_scope(p_context,s.table_id,false);
 SELECT * INTO j FROM public.staff_print_requests WHERE request_id=p_request;
 IF FOUND THEN
  IF j.vendor_id<>s.vendor_id OR j.table_session_id<>s.id OR j.kind<>p_kind OR j.member_id IS DISTINCT FROM (p_context->>'member_id')::uuid THEN RAISE EXCEPTION 'คำขอพิมพ์ซ้ำแต่รายละเอียดต่างกัน';END IF;RETURN to_jsonb(j)-'snapshot';
 END IF;
 IF s.session_status IN('closed','cancelled','canceled','rejected') THEN RAISE EXCEPTION 'โต๊ะนี้ปิดแล้ว';END IF;
 IF p_kind='check_bill' AND s.running_timer_count>0 THEN RAISE EXCEPTION 'หยุดบริการจับเวลาก่อนพิมพ์เช็คบิล';END IF;
 SELECT name INTO store_name FROM public.vendors WHERE id=s.vendor_id;
 SELECT coalesce(jsonb_agg(i ORDER BY o.created_at,o.id),'[]'::jsonb) INTO items FROM public.table_orders o CROSS JOIN LATERAL jsonb_array_elements(o.items) i WHERE o.table_session_id=s.id AND o.vendor_id=s.vendor_id AND lower(coalesce(o.order_status,'')) NOT IN('cancelled','canceled','rejected') AND lower(coalesce(i->>'status','')) NOT IN('cancelled','canceled','rejected');
 snapshot:=jsonb_build_object('store_name',store_name,'table_name',t.table_name,'session_id',s.id,'table_token',t.table_token,'order_url','https://xpert-digital-max.github.io/POS/table-order.html?table_token='||t.table_token||'&session_id='||s.id,'items',items,'gross',coalesce(s.gross_amount,s.bill_amount),'discount',s.discount_amount,'discount_category',s.discount_category,'rounding',s.rounding_adjustment,'net',s.bill_amount,'revision',s.discount_revision,'requested_by',p_context->>'actor_name','requested_at',now(),'kind',p_kind);
 INSERT INTO public.staff_print_requests(vendor_id,branch_id,table_id,table_session_id,member_id,actor_name,kind,snapshot,request_id)VALUES(s.vendor_id,(p_context->>'branch_id')::uuid,t.id,s.id,(p_context->>'member_id')::uuid,p_context->>'actor_name',p_kind,snapshot,p_request) RETURNING * INTO j;
 PERFORM public.staff_log(p_context,'print_requested',s.id,jsonb_build_object('print_id',j.id,'kind',p_kind,'amount',s.bill_amount,'revision',s.discount_revision));
 RETURN to_jsonb(j)-'snapshot';
END $$;
CREATE FUNCTION public.staff_normalize_options(p_raw text) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE groups jsonb;g text;name text;choices text;result jsonb:='[]';
BEGIN
 IF nullif(btrim(p_raw),'') IS NULL THEN RETURN result;END IF;
 BEGIN groups:=p_raw::jsonb;IF jsonb_typeof(groups)='array' THEN RETURN groups;END IF;EXCEPTION WHEN invalid_text_representation THEN NULL;END;
 FOREACH g IN ARRAY string_to_array(p_raw,';') LOOP
  IF btrim(g)='' THEN CONTINUE;END IF;
  IF position(':' IN g)>0 THEN name:=btrim(split_part(g,':',1));choices:=substring(g FROM position(':' IN g)+1);ELSE name:='ตัวเลือกเพิ่มเติม';choices:=g;END IF;
  result:=result||jsonb_build_array(jsonb_build_object('name',name,'type','single','min',1,'max',1,'choices',to_jsonb(string_to_array(choices,','))));
 END LOOP;RETURN result;
END $$;
CREATE FUNCTION public.staff_order_food(p_context jsonb,p_session uuid,p_rows jsonb,p_request uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE s public.table_sessions;row jsonb;m public.menu_items;groups jsonb;g jsonb;selected jsonb;choice jsonb;items jsonb:='[]';qty integer;subtotal numeric:=0;result jsonb;options text;part text;idx integer;ci integer;seen integer[];prior public.staff_action_log;
BEGIN
 PERFORM public.staff_require(p_context,'order_food');
 s:=public.pos_timer_session(p_context->>'vendor_id',(p_context->>'branch_id')::uuid,p_session,true);
 IF s.session_status<>'open' OR coalesce(s.payment_status,'unpaid') NOT IN('unpaid','') THEN RAISE EXCEPTION 'โต๊ะกำลังเช็คบิลหรือปิดแล้ว ไม่สามารถสั่งเพิ่ม';END IF;
 IF jsonb_typeof(p_rows)<>'array' OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 100 OR p_request IS NULL THEN RAISE EXCEPTION 'รายการอาหารไม่ถูกต้อง';END IF;
 SELECT * INTO prior FROM public.staff_action_log WHERE vendor_id=s.vendor_id AND action='staff_order' AND details->>'request_id'=p_request::text LIMIT 1;
 IF FOUND THEN
  IF prior.member_id IS DISTINCT FROM (p_context->>'member_id')::uuid OR prior.entity_id<>s.id OR prior.details->'input' IS DISTINCT FROM p_rows THEN RAISE EXCEPTION 'คำขอซ้ำแต่รายการต่างกัน';END IF;RETURN prior.details->'result';
 END IF;
 FOR row IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
  SELECT * INTO m FROM public.menu_items WHERE id=(row->>'id')::uuid AND vendor_id=s.vendor_id AND is_available AND archived_at IS NULL FOR SHARE;
  IF NOT FOUND OR m.price IS NULL OR m.price<0 OR m.price::text IN('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'เมนูเปลี่ยนหรือปิดขาย กรุณาเลือกใหม่';END IF;
  IF EXISTS(SELECT 1 FROM public.categories c JOIN public.main_categories mc ON mc.id=c.main_category_id WHERE c.id=m.category_id AND mc.timed_service) THEN RAISE EXCEPTION 'บริการรายชั่วโมงต้องใช้หน้าจับเวลา';END IF;
  qty:=(row->>'qty')::integer;IF qty IS NULL OR qty NOT BETWEEN 1 AND 999 OR (row->>'qty')::numeric<>qty OR length(coalesce(row->>'note',''))>300 THEN RAISE EXCEPTION 'จำนวนหรือหมายเหตุไม่ถูกต้อง';END IF;
  groups:=public.staff_normalize_options(m.options);options:='';idx:=0;
  FOR g IN SELECT value FROM jsonb_array_elements(groups) LOOP
   selected:=coalesce(row->'choices'->idx,'[]');IF jsonb_typeof(selected)<>'array' THEN RAISE EXCEPTION 'ตัวเลือกไม่ถูกต้อง';END IF;
   IF jsonb_array_length(selected)<coalesce((g->>'min')::integer,1) OR jsonb_array_length(selected)>(CASE WHEN g->>'type'='multiple' THEN coalesce((g->>'max')::integer,1) ELSE 1 END) THEN RAISE EXCEPTION 'เลือกตัวเลือกให้ครบ: %',g->>'name';END IF;
   seen:='{}';part:='';FOR choice IN SELECT value FROM jsonb_array_elements(selected) LOOP ci:=(choice#>>'{}')::integer;IF ci<0 OR ci>=jsonb_array_length(g->'choices') OR ci=ANY(seen) THEN RAISE EXCEPTION 'ตัวเลือกไม่ถูกต้อง';END IF;seen:=array_append(seen,ci);part:=part||CASE WHEN part='' THEN '' ELSE ', ' END||(g->'choices'->>ci);END LOOP;
   IF part<>'' THEN options:=options||CASE WHEN options='' THEN '' ELSE ' | ' END||coalesce(g->>'name','ตัวเลือก')||': '||part;END IF;idx:=idx+1;
  END LOOP;
  items:=items||jsonb_build_array(jsonb_build_object('id',m.id,'category_id',m.category_id,'name',m.name,'price',m.price,'qty',qty,'option',options,'note',coalesce(row->>'note',''),'ordered_by_staff',p_context->>'actor_name'));
  subtotal:=subtotal+round(m.price*qty,2);
 END LOOP;
 IF subtotal<0 THEN RAISE EXCEPTION 'ยอดอาหารต้องมากกว่า 0';END IF;
 result:=public.add_table_order(s.id,items,subtotal)::jsonb;IF coalesce((result->>'success')::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION '%',result->>'message';END IF;
 PERFORM public.staff_queue_order_print(p_context,(result->>'order_id')::uuid,p_request);
 PERFORM public.staff_log(p_context,'staff_order',s.id,jsonb_build_object('request_id',p_request,'input',p_rows,'result',result));RETURN result;
END $$;
CREATE UNIQUE INDEX staff_order_request_once ON public.staff_action_log(vendor_id,(details->>'request_id')) WHERE action='staff_order';
CREATE FUNCTION public.staff_mobile_dispatch(p_auth jsonb,p_action text,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE c jsonb;vendor text;branch uuid;main uuid;s public.table_sessions;t public.restaurant_tables;result jsonb;j public.staff_print_requests;quote public.staff_payment_quotes;sub public.staff_slip_submissions;payment jsonb;device uuid;claim uuid;kind text;requested uuid;rows jsonb;
BEGIN
 c:=public.staff_auth_context(p_auth);vendor:=c->>'vendor_id';branch:=(c->>'branch_id')::uuid;
 IF p_action='cashier_mutation' THEN RETURN public.staff_cashier_mutation(c,p_data);END IF;
 IF p_action='catalog_mutation' THEN RETURN public.staff_catalog_mutation(c,p_data);END IF;
 IF branch IS NULL THEN RAISE EXCEPTION 'เลือกสาขาก่อน';END IF;
 SELECT id INTO main FROM public.branches WHERE merchant_id=vendor ORDER BY coalesce(branch_name='สาขาหลัก',false) DESC,id LIMIT 1;
 IF p_action='kitchen_orders' THEN
  PERFORM public.staff_require(c,'manage_orders');
  RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id',o.id,'table_session_id',o.table_session_id,'items',o.items,'order_status',o.order_status,'created_at',o.created_at,'table_name',rt.table_name)) FROM public.table_orders o JOIN public.restaurant_tables rt ON rt.id=o.table_id JOIN public.table_sessions ts ON ts.id=o.table_session_id WHERE o.vendor_id=vendor AND coalesce(o.branch_id,rt.branch_id,main)=branch AND ts.session_status NOT IN('closed','cancelled','canceled','rejected') AND o.order_status NOT IN('served','cancelled','canceled','rejected')),'[]'::jsonb);
 ELSIF p_action='authorize' THEN PERFORM public.staff_require(c,p_data->>'permission');RETURN c;
 ELSIF p_action='bootstrap' THEN
  RETURN jsonb_build_object('context',c,'store_name',(SELECT name FROM public.vendors WHERE id=vendor),
   'tables',coalesce((SELECT jsonb_agg(jsonb_build_object('id',rt.id,'name',rt.table_name,'session',CASE WHEN coalesce((c->'permissions'->>'view_bill')::boolean,false) THEN (SELECT to_jsonb(ts) FROM public.table_sessions ts WHERE ts.table_id=rt.id AND ts.vendor_id=vendor AND ts.session_status NOT IN('closed','cancelled','canceled','rejected') ORDER BY ts.opened_at DESC LIMIT 1) ELSE NULL END)) FROM public.restaurant_tables rt WHERE rt.vendor_id=vendor AND rt.is_active AND coalesce(rt.branch_id,main)=branch),'[]'::jsonb),
   'categories',coalesce((SELECT jsonb_agg(jsonb_build_object('id',cat.id,'name',cat.name,'main_category_id',cat.main_category_id,'timed_service',coalesce(mc.timed_service,false))) FROM public.categories cat LEFT JOIN public.main_categories mc ON mc.id=cat.main_category_id WHERE cat.vendor_id=vendor AND cat.archived_at IS NULL),'[]'::jsonb),
   'menu',CASE WHEN coalesce((c->'permissions'->>'order_food')::boolean,false) OR coalesce((c->'permissions'->>'manage_menu')::boolean,false) THEN coalesce((SELECT jsonb_agg(jsonb_build_object('id',mi.id,'name',mi.name,'price',mi.price,'category_id',mi.category_id,'options',public.staff_normalize_options(mi.options),'image_url',mi.image_url))FROM public.menu_items mi WHERE mi.vendor_id=vendor AND mi.is_available AND mi.archived_at IS NULL),'[]'::jsonb) ELSE '[]'::jsonb END);
 ELSIF p_action='open_table' THEN
  PERFORM public.staff_require(c,'open_tables');t:=public.staff_table_scope(c,(p_data->>'table_id')::uuid,true);
  result:=public.open_or_get_table_session(t.table_token)::jsonb;IF coalesce((result->>'success')::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION '%',result->>'message';END IF;
  IF coalesce((c->'permissions'->>'print_table_qr')::boolean,false) THEN result:=result||jsonb_build_object('print_request',public.staff_queue_print(c,(result->>'session_id')::uuid,'table_qr',(p_data->>'request_id')::uuid));END IF;
  PERFORM public.staff_log(c,'table_opened',(result->>'session_id')::uuid,jsonb_build_object('table_id',t.id));RETURN result;
 ELSIF p_action='table_detail' THEN
  PERFORM public.staff_require(c,'view_bill');s:=public.pos_timer_session(vendor,branch,(p_data->>'session_id')::uuid,false);t:=public.staff_table_scope(c,s.table_id,false);
  -- Recover verification workers which ended without a response. Never infer payment success.
  IF EXISTS(SELECT 1 FROM public.staff_slip_submissions WHERE table_session_id=s.id AND state='processing' AND submitted_at<now()-interval '3 minutes') THEN
   s:=public.pos_timer_session(vendor,branch,s.id,true);
   UPDATE public.staff_slip_submissions SET state='pending_review',result=jsonb_build_object('status','failed','msg','ระบบตรวจสลิปไม่ตอบสนอง ให้แคชเชียร์ตรวจรับเงิน') WHERE table_session_id=s.id AND state='processing' AND submitted_at<now()-interval '3 minutes';
   UPDATE public.staff_payment_quotes SET state='pending_review' WHERE table_session_id=s.id AND state='active' AND EXISTS(SELECT 1 FROM public.staff_slip_submissions x WHERE x.quote_id=staff_payment_quotes.id AND x.state='pending_review');
   IF s.session_status='payment_pending' AND s.payment_status='waiting_transfer' THEN UPDATE public.table_sessions SET payment_status='pending_review' WHERE id=s.id RETURNING * INTO s;END IF;
  END IF;
  RETURN jsonb_build_object('session',to_jsonb(s),'table_name',t.table_name,'orders',coalesce((SELECT jsonb_agg(to_jsonb(o) ORDER BY o.created_at) FROM public.table_orders o WHERE o.table_session_id=s.id AND o.vendor_id=vendor),'[]'::jsonb),
   'prints',coalesce((SELECT jsonb_agg(jsonb_build_object('id',r.id,'name',r.actor_name,'kind',r.kind,'state',r.state,'amount',r.snapshot->'net','created_at',r.created_at,'error',r.error) ORDER BY r.created_at DESC) FROM public.staff_print_requests r WHERE r.table_session_id=s.id AND r.vendor_id=vendor),'[]'::jsonb),
   'slips',CASE WHEN c->>'role' IN('owner','cashier') THEN coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.created_at DESC) FROM public.staff_slip_submissions r WHERE r.table_session_id=s.id AND r.vendor_id=vendor),'[]'::jsonb) ELSE coalesce((SELECT jsonb_agg(to_jsonb(r)-'result' ORDER BY r.created_at DESC) FROM public.staff_slip_submissions r WHERE r.table_session_id=s.id AND r.member_id=(c->>'member_id')::uuid),'[]'::jsonb) END);
 ELSIF p_action='order_food' THEN
  RETURN public.staff_order_food(c,(p_data->>'session_id')::uuid,p_data->'items',(p_data->>'request_id')::uuid);
 ELSIF p_action='queue_order_print' THEN
  RETURN public.staff_queue_order_print(c,(p_data->>'order_id')::uuid,(p_data->>'request_id')::uuid);
 ELSIF p_action='queue_print' THEN
  RETURN public.staff_queue_print(c,(p_data->>'session_id')::uuid,p_data->>'kind',(p_data->>'request_id')::uuid);
 ELSIF p_action='browser_print' THEN
  PERFORM public.staff_require(c,'process_print_jobs');result:=public.staff_queue_print(c,(p_data->>'session_id')::uuid,p_data->>'kind',(p_data->>'request_id')::uuid);
  UPDATE public.staff_print_requests SET state='uncertain',error='เปิดหน้าพิมพ์ผ่านเบราว์เซอร์ ตรวจผลที่เครื่องจริง',finished_at=now() WHERE id=(result->>'id')::uuid AND state='queued' RETURNING * INTO j;IF NOT FOUND THEN RAISE EXCEPTION 'คำขอพิมพ์นี้ถูกส่งแล้ว';END IF;RETURN to_jsonb(j);
 ELSIF p_action IN('print_history','branch_prints') THEN
  PERFORM public.staff_require(c,'view_bill');
  IF p_action='print_history' THEN t:=public.staff_table_scope(c,(p_data->>'table_id')::uuid,false);END IF;
  RETURN coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at DESC)FROM(SELECT r.id,r.table_id,r.table_session_id,r.actor_name,r.kind,r.state,r.snapshot->'net' amount,r.snapshot->'revision' revision,r.created_at,r.error FROM public.staff_print_requests r WHERE r.vendor_id=vendor AND r.branch_id=branch AND (p_action='branch_prints' OR r.table_id=t.id) ORDER BY r.created_at DESC LIMIT 100)x),'[]'::jsonb);
 ELSIF p_action='claim_print' THEN
  PERFORM public.staff_require(c,'process_print_jobs');device:=(p_data->>'device_id')::uuid;claim:=gen_random_uuid();IF device IS NULL THEN RAISE EXCEPTION 'ไม่พบรหัสคอมพิมพ์';END IF;
  UPDATE public.staff_print_requests SET state='uncertain',error='ไม่ทราบผลพิมพ์ ตรวจเครื่องก่อนสั่งซ้ำ' WHERE vendor_id=vendor AND branch_id=branch AND state='claimed' AND claimed_at<now()-interval '3 minutes';
  SELECT * INTO j FROM public.staff_print_requests WHERE vendor_id=vendor AND branch_id=branch AND state='queued' ORDER BY created_at,id FOR UPDATE SKIP LOCKED LIMIT 1;
  IF NOT FOUND THEN RETURN jsonb_build_object('job',NULL);END IF;
  UPDATE public.staff_print_requests SET state='claimed',device_id=device,claim_id=claim,claimed_at=now() WHERE id=j.id RETURNING * INTO j;RETURN jsonb_build_object('job',to_jsonb(j));
 ELSIF p_action='finish_print' THEN
  PERFORM public.staff_require(c,'process_print_jobs');
  SELECT * INTO j FROM public.staff_print_requests WHERE id=(p_data->>'id')::uuid AND vendor_id=vendor AND branch_id=branch;
  IF NOT FOUND OR j.claim_id IS DISTINCT FROM (p_data->>'claim_id')::uuid OR j.device_id IS DISTINCT FROM (p_data->>'device_id')::uuid THEN RAISE EXCEPTION 'คิวพิมพ์ไม่ตรงคอม';END IF;
  IF j.state='sent' THEN RETURN jsonb_build_object('success',true);END IF;
  IF j.state<>'claimed' THEN RAISE EXCEPTION 'สถานะพิมพ์เปลี่ยนแล้ว กรุณาตรวจเครื่อง';END IF;
  UPDATE public.staff_print_requests SET state=CASE WHEN coalesce((p_data->>'sent')::boolean,false) THEN 'sent' ELSE 'uncertain' END,finished_at=now(),error=left(p_data->>'error',300) WHERE id=j.id;
  PERFORM public.staff_log(c,'print_delivery',j.table_session_id,jsonb_build_object('print_id',j.id,'sent',p_data->'sent','requested_by',j.actor_name));RETURN jsonb_build_object('success',true);
 ELSIF p_action='prepare_transfer' THEN
  PERFORM public.staff_require(c,'transfer_qr');s:=public.pos_timer_session(vendor,branch,(p_data->>'session_id')::uuid,true);
  IF s.running_timer_count>0 THEN RAISE EXCEPTION 'หยุดบริการจับเวลาก่อนรับชำระ';END IF;
  IF s.session_status NOT IN('open','billing_requested','payment_pending') OR s.payment_status NOT IN('unpaid','waiting_transfer') OR s.bill_amount<=0 THEN RAISE EXCEPTION 'บิลไม่พร้อมรับโอน กรุณาตรวจสถานะกับแคชเชียร์';END IF;
  UPDATE public.staff_payment_quotes SET state='cancelled' WHERE table_session_id=s.id AND state='active' AND expires_at<=now();
  SELECT * INTO quote FROM public.staff_payment_quotes WHERE table_session_id=s.id AND member_id IS NOT DISTINCT FROM (c->>'member_id')::uuid AND state='active' AND expires_at>now() AND revision=s.discount_revision AND amount=s.bill_amount ORDER BY created_at DESC LIMIT 1;
  IF FOUND THEN RETURN to_jsonb(quote);END IF;
  SELECT jsonb_build_object('type',coalesce(payment_type,'promptpay'),'promptpay',promptpay_number,'bank_info',bank_info) INTO payment FROM public.branches WHERE id=branch AND merchant_id=vendor;
  IF payment->>'type' NOT IN('promptpay','bank') OR (payment->>'type'='promptpay' AND length(regexp_replace(coalesce(payment->>'promptpay',''),'[^0-9]','','g')) NOT IN(10,13,15)) OR (payment->>'type'='bank' AND nullif(payment->>'bank_info','') IS NULL) THEN RAISE EXCEPTION 'บัญชีรับเงินสาขายังไม่พร้อม ให้เจ้าของร้านตรวจตั้งค่า';END IF;
  UPDATE public.table_sessions SET session_status='payment_pending',payment_method='transfer',payment_status='waiting_transfer' WHERE id=s.id;
  INSERT INTO public.staff_payment_quotes(vendor_id,branch_id,table_session_id,member_id,actor_name,revision,amount,payment_account)VALUES(vendor,branch,s.id,(c->>'member_id')::uuid,c->>'actor_name',s.discount_revision,s.bill_amount,payment)RETURNING * INTO quote;
  PERFORM public.staff_log(c,'transfer_qr_created',s.id,jsonb_build_object('quote_id',quote.id,'amount',quote.amount));RETURN to_jsonb(quote);
 ELSIF p_action='cancel_transfer' THEN
  PERFORM public.staff_require(c,'transfer_qr');SELECT * INTO quote FROM public.staff_payment_quotes WHERE id=(p_data->>'quote_id')::uuid AND vendor_id=vendor AND branch_id=branch;
  IF NOT FOUND OR quote.member_id IS DISTINCT FROM (c->>'member_id')::uuid THEN RAISE EXCEPTION 'ไม่พบคำขอรับโอนของพนักงานนี้';END IF;
  s:=public.pos_timer_session(vendor,branch,quote.table_session_id,true);
  SELECT * INTO quote FROM public.staff_payment_quotes WHERE id=quote.id FOR UPDATE;
  IF quote.state<>'active' OR EXISTS(SELECT 1 FROM public.staff_slip_submissions WHERE quote_id=quote.id AND state<>'uploading') THEN RAISE EXCEPTION 'ส่งสลิปแล้ว ให้แคชเชียร์ตรวจรายการก่อน';END IF;
  UPDATE public.staff_payment_quotes SET state='cancelled' WHERE id=quote.id;
  IF s.payment_status='waiting_transfer' AND s.session_status<>'closed' AND NOT EXISTS(SELECT 1 FROM public.staff_payment_quotes WHERE table_session_id=s.id AND id<>quote.id AND (state='pending_review' OR state='active' AND expires_at>now())) THEN UPDATE public.table_sessions SET session_status='open',payment_status='unpaid',payment_method=NULL WHERE id=s.id;END IF;
  PERFORM public.staff_log(c,'transfer_cancelled',s.id,jsonb_build_object('quote_id',quote.id));RETURN jsonb_build_object('success',true);
 ELSIF p_action IN('reserve_slip','submit_slip') THEN
  PERFORM public.staff_require(c,'submit_slip');
  IF p_action='reserve_slip' THEN SELECT * INTO quote FROM public.staff_payment_quotes WHERE id=(p_data->>'quote_id')::uuid AND vendor_id=vendor AND branch_id=branch;
  ELSE SELECT * INTO sub FROM public.staff_slip_submissions WHERE id=(p_data->>'submission_id')::uuid AND vendor_id=vendor AND branch_id=branch;IF NOT FOUND OR sub.member_id IS DISTINCT FROM (c->>'member_id')::uuid THEN RAISE EXCEPTION 'ไม่พบรายการแนบสลิป';END IF;IF sub.state<>'uploading' THEN RETURN to_jsonb(sub)||jsonb_build_object('state',CASE WHEN sub.state='processing' THEN 'processing_existing' ELSE sub.state END);END IF;SELECT * INTO quote FROM public.staff_payment_quotes WHERE id=sub.quote_id;END IF;
  IF quote.id IS NULL OR quote.member_id IS DISTINCT FROM (c->>'member_id')::uuid OR quote.expires_at<=now() OR quote.state<>'active' THEN RAISE EXCEPTION 'คำขอรับโอนหมดอายุหรือไม่ตรงพนักงาน';END IF;
  s:=public.pos_timer_session(vendor,branch,quote.table_session_id,true);
  SELECT * INTO quote FROM public.staff_payment_quotes WHERE id=quote.id FOR UPDATE;
  IF quote.state<>'active' OR quote.expires_at<=now() THEN RAISE EXCEPTION 'คำขอรับโอนหมดอายุแล้ว';END IF;
  IF s.payment_status<>'waiting_transfer' OR s.session_status<>'payment_pending' OR s.discount_revision<>quote.revision OR s.bill_amount<>quote.amount THEN RAISE EXCEPTION 'ยอดหรือสถานะบิลเปลี่ยนแล้ว ให้ตรวจยอดกับแคชเชียร์';END IF;
  IF p_action='reserve_slip' THEN
   IF p_data->>'mode' NOT IN('manual','auto') OR p_data->>'mime' NOT IN('image/jpeg','image/png','image/webp') OR (p_data->>'size')::integer NOT BETWEEN 1 AND 4194304 THEN RAISE EXCEPTION 'แนบภาพ JPG PNG หรือ WebP ขนาดไม่เกิน 4 MB';END IF;
   IF p_data->>'mode'='auto' THEN PERFORM public.staff_require(c,'verify_slip');END IF;
   SELECT * INTO sub FROM public.staff_slip_submissions WHERE request_id=(p_data->>'request_id')::uuid;
   IF FOUND THEN IF sub.quote_id<>quote.id OR sub.mode<>p_data->>'mode' OR sub.member_id IS DISTINCT FROM (c->>'member_id')::uuid THEN RAISE EXCEPTION 'คำขอสลิปซ้ำแต่รายละเอียดต่างกัน';END IF;RETURN to_jsonb(sub);END IF;
   INSERT INTO public.staff_slip_submissions(quote_id,vendor_id,branch_id,table_session_id,member_id,actor_name,object_path,mime,expected_size,request_id,mode)
   VALUES(quote.id,vendor,branch,s.id,(c->>'member_id')::uuid,c->>'actor_name','staff-slips/'||gen_random_uuid()||CASE p_data->>'mime' WHEN 'image/png' THEN '.png' WHEN 'image/webp' THEN '.webp' ELSE '.jpg' END,p_data->>'mime',(p_data->>'size')::integer,(p_data->>'request_id')::uuid,p_data->>'mode') RETURNING * INTO sub;RETURN to_jsonb(sub);
  END IF;
  IF sub.state<>'uploading' THEN RETURN to_jsonb(sub)||jsonb_build_object('state',CASE WHEN sub.state='processing' THEN 'processing_existing' ELSE sub.state END);END IF;
  IF sub.mode='auto' THEN PERFORM public.staff_require(c,'verify_slip');END IF;
  UPDATE public.staff_slip_submissions SET state=CASE WHEN mode='auto' THEN 'processing' ELSE 'pending_review' END,submitted_at=now() WHERE id=sub.id RETURNING * INTO sub;
  IF sub.mode='manual' THEN UPDATE public.staff_payment_quotes SET state='pending_review' WHERE id=quote.id;UPDATE public.table_sessions SET payment_status='pending_review' WHERE id=s.id;END IF;
  PERFORM public.staff_log(c,'slip_submitted',s.id,jsonb_build_object('submission_id',sub.id,'quote_id',quote.id,'amount',quote.amount,'mode',sub.mode));RETURN to_jsonb(sub);
 ELSIF p_action='cashier_mutation' THEN
  RETURN public.staff_cashier_mutation(c,p_data);
 END IF;
 RAISE EXCEPTION 'คำสั่งพนักงานไม่ถูกต้อง';
END $$;
CREATE FUNCTION public.staff_slip_intent(p_auth jsonb,p_submission uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE c jsonb;s public.staff_slip_submissions;
BEGIN c:=public.staff_auth_context(p_auth);PERFORM public.staff_require(c,'submit_slip');SELECT * INTO s FROM public.staff_slip_submissions WHERE id=p_submission AND vendor_id=c->>'vendor_id' AND branch_id=(c->>'branch_id')::uuid AND member_id IS NOT DISTINCT FROM (c->>'member_id')::uuid;IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบไฟล์สลิปของพนักงานนี้';END IF;RETURN to_jsonb(s);END $$;
CREATE FUNCTION public.staff_set_slip_url(p_auth jsonb,p_submission uuid,p_url text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE c jsonb;s public.staff_slip_submissions;
BEGIN
 c:=public.staff_auth_context(p_auth);PERFORM public.staff_require(c,'submit_slip');
 SELECT * INTO s FROM public.staff_slip_submissions WHERE id=p_submission AND vendor_id=c->>'vendor_id' AND branch_id=(c->>'branch_id')::uuid AND member_id IS NOT DISTINCT FROM (c->>'member_id')::uuid FOR UPDATE;
 IF NOT FOUND OR p_url NOT LIKE 'https://%/storage/v1/object/public/slip-images/'||s.object_path THEN RAISE EXCEPTION 'ลิงก์สลิปไม่ตรงไฟล์';END IF;
 UPDATE public.staff_slip_submissions SET slip_url=p_url WHERE id=s.id RETURNING * INTO s;RETURN to_jsonb(s);
END $$;
CREATE FUNCTION public.staff_verified_quote_close(p_quote uuid,p_slip_url text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE q public.staff_payment_quotes;s public.table_sessions;r jsonb;c jsonb;sub public.staff_slip_submissions;current_account jsonb;
BEGIN
 SELECT * INTO q FROM public.staff_payment_quotes WHERE id=p_quote;IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบยอดรับโอน';END IF;
 s:=public.pos_timer_session(q.vendor_id,q.branch_id,q.table_session_id,true);
 SELECT * INTO q FROM public.staff_payment_quotes WHERE id=p_quote FOR UPDATE;
 SELECT * INTO sub FROM public.staff_slip_submissions WHERE quote_id=q.id AND slip_url=p_slip_url AND mode='auto' AND state IN('processing','verified') ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบสลิปที่พนักงานส่งตรวจ';END IF;
 IF q.state='closed' AND sub.state='verified' THEN RETURN jsonb_build_object('success',true,'already_closed',true);END IF;
 IF q.member_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.vendor_staff_members WHERE id=q.member_id AND vendor_id=q.vendor_id AND branch_id=q.branch_id AND active AND coalesce((permissions->>'verify_slip')::boolean,false)) THEN RAISE EXCEPTION 'สิทธิ์พนักงานเปลี่ยนแล้ว ให้แคชเชียร์ตรวจสลิป';END IF;
 IF q.state<>'active' OR q.expires_at<=now() OR s.session_status<>'payment_pending' OR s.payment_status<>'waiting_transfer' OR s.bill_amount<>q.amount OR s.discount_revision<>q.revision OR s.running_timer_count>0 THEN RAISE EXCEPTION 'ยอดหรือสถานะบิลเปลี่ยนแล้ว ไม่ปิดโต๊ะอัตโนมัติ';END IF;
 SELECT jsonb_build_object('type',coalesce(payment_type,'promptpay'),'promptpay',promptpay_number,'bank_info',bank_info) INTO current_account FROM public.branches WHERE id=q.branch_id AND merchant_id=q.vendor_id AND coalesce(is_active,true);
 IF current_account IS DISTINCT FROM q.payment_account THEN RAISE EXCEPTION 'บัญชีรับเงินเปลี่ยนแล้ว ให้แคชเชียร์ตรวจสลิป';END IF;
 r:=public.consume_quota_and_close_table(q.vendor_id,q.branch_id,s.id,p_slip_url);
 IF coalesce((r->>'success')::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION '%',coalesce(r->>'message','ปิดโต๊ะหลังตรวจสลิปไม่สำเร็จ');END IF;
 UPDATE public.staff_payment_quotes SET state='closed' WHERE table_session_id=s.id AND state IN('active','pending_review');
 UPDATE public.staff_slip_submissions SET state='verified' WHERE id=sub.id;
 c:=jsonb_build_object('vendor_id',q.vendor_id,'branch_id',q.branch_id,'member_id',q.member_id,'actor_name','ระบบตรวจสลิป (ผู้ส่ง: '||q.actor_name||')');
 PERFORM public.staff_log(c,'verified_transfer_closed',s.id,jsonb_build_object('submission_id',sub.id,'quote_id',q.id,'amount',q.amount,'submitted_by',q.actor_name,'closed_by','slip_verification_system'));
 RETURN r;
END $$;
CREATE FUNCTION public.staff_record_slip_result(p_auth jsonb,p_submission uuid,p_result jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE c jsonb;sub public.staff_slip_submissions;s public.table_sessions;q public.staff_payment_quotes;
BEGIN
 c:=public.staff_auth_context(p_auth);PERFORM public.staff_require(c,'submit_slip');
 SELECT * INTO sub FROM public.staff_slip_submissions WHERE id=p_submission AND vendor_id=c->>'vendor_id' AND branch_id=(c->>'branch_id')::uuid AND member_id IS NOT DISTINCT FROM (c->>'member_id')::uuid;
 IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบรายการสลิป';END IF;
 s:=public.pos_timer_session(sub.vendor_id,sub.branch_id,sub.table_session_id,true);
 SELECT * INTO q FROM public.staff_payment_quotes WHERE id=sub.quote_id FOR UPDATE;
 SELECT * INTO sub FROM public.staff_slip_submissions WHERE id=p_submission FOR UPDATE;
 IF sub.state='verified' THEN UPDATE public.staff_slip_submissions SET result=p_result WHERE id=sub.id RETURNING * INTO sub;RETURN to_jsonb(sub);END IF;
 -- Only the verified server-side close function can mark a submission paid.
 UPDATE public.staff_slip_submissions SET state='pending_review',result=p_result WHERE id=sub.id RETURNING * INTO sub;
 IF s.session_status NOT IN('closed','cancelled','canceled') AND s.payment_status='waiting_transfer' AND s.bill_amount=q.amount AND s.discount_revision=q.revision THEN
  UPDATE public.table_sessions SET payment_status='pending_review' WHERE id=s.id;
  UPDATE public.staff_payment_quotes SET state='pending_review' WHERE id=q.id;
 END IF;
 PERFORM public.staff_log(c,'slip_requires_cashier',s.id,jsonb_build_object('submission_id',sub.id,'verification_status',p_result->>'status','message',left(p_result->>'msg',300)));RETURN to_jsonb(sub);
END $$;
