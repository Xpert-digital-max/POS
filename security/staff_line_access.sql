-- LINE staff accounts are scoped to one merchant and branch; no automatic grants.
ALTER TABLE public.vendors ADD COLUMN staff_line_login_only boolean NOT NULL DEFAULT false;
CREATE TABLE public.vendor_staff_members(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),vendor_id text NOT NULL REFERENCES public.vendors(id),branch_id uuid NOT NULL REFERENCES public.branches(id),
 channel_id text NOT NULL,line_uid text NOT NULL,employee_name text NOT NULL,line_name text NOT NULL DEFAULT '',
 role text NOT NULL CHECK(role IN('cashier','service','kitchen')),permissions jsonb NOT NULL,active boolean NOT NULL DEFAULT true,
 revision integer NOT NULL DEFAULT 0,created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now(),history jsonb NOT NULL DEFAULT '[]',UNIQUE(vendor_id,channel_id,line_uid)
);
CREATE TABLE public.vendor_staff_requests(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),vendor_id text NOT NULL REFERENCES public.vendors(id),channel_id text NOT NULL,line_uid text NOT NULL,line_name text NOT NULL,created_at timestamptz NOT NULL DEFAULT now(),last_seen_at timestamptz NOT NULL DEFAULT now(),UNIQUE(vendor_id,channel_id,line_uid));
CREATE TABLE public.vendor_staff_sessions(token uuid PRIMARY KEY DEFAULT gen_random_uuid(),member_id uuid NOT NULL REFERENCES public.vendor_staff_members(id),created_at timestamptz NOT NULL DEFAULT now(),expires_at timestamptz NOT NULL DEFAULT(now()+interval '12 hours'),revoked_at timestamptz);
CREATE TABLE public.staff_action_log(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),vendor_id text NOT NULL,branch_id uuid,member_id uuid,actor_name text NOT NULL,action text NOT NULL,entity_id uuid,details jsonb NOT NULL DEFAULT '{}',created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.staff_print_requests(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),vendor_id text NOT NULL,branch_id uuid NOT NULL,table_id uuid NOT NULL,table_session_id uuid NOT NULL REFERENCES public.table_sessions(id),
 member_id uuid,actor_name text NOT NULL,kind text NOT NULL CHECK(kind IN('table_qr','check_bill')),snapshot jsonb NOT NULL,
 request_id uuid NOT NULL UNIQUE,state text NOT NULL DEFAULT 'queued' CHECK(state IN('queued','claimed','sent','uncertain')),
 device_id uuid,claim_id uuid,claimed_at timestamptz,finished_at timestamptz,error text,created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.staff_payment_quotes(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),vendor_id text NOT NULL,branch_id uuid NOT NULL,table_session_id uuid NOT NULL REFERENCES public.table_sessions(id),
 member_id uuid,actor_name text NOT NULL,revision integer NOT NULL,amount numeric(14,2) NOT NULL CHECK(amount>0),payment_account jsonb NOT NULL,
 state text NOT NULL DEFAULT 'active' CHECK(state IN('active','pending_review','closed','cancelled')),created_at timestamptz NOT NULL DEFAULT now(),expires_at timestamptz NOT NULL DEFAULT(now()+interval '1 hour')
);
CREATE TABLE public.staff_slip_submissions(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),quote_id uuid NOT NULL REFERENCES public.staff_payment_quotes(id),vendor_id text NOT NULL,branch_id uuid NOT NULL,table_session_id uuid NOT NULL,
 member_id uuid,actor_name text NOT NULL,object_path text NOT NULL UNIQUE,mime text NOT NULL,expected_size integer NOT NULL,request_id uuid NOT NULL UNIQUE,
 mode text NOT NULL CHECK(mode IN('manual','auto')),state text NOT NULL DEFAULT 'uploading' CHECK(state IN('uploading','processing','pending_review','verified','rejected','uncertain')),
 slip_url text,result jsonb,created_at timestamptz NOT NULL DEFAULT now(),submitted_at timestamptz
);
CREATE INDEX staff_sessions_member ON public.vendor_staff_sessions(member_id);
CREATE INDEX staff_print_queue ON public.staff_print_requests(vendor_id,branch_id,state,created_at);
CREATE INDEX staff_slips_session ON public.staff_slip_submissions(vendor_id,table_session_id,created_at);
CREATE INDEX staff_log_session ON public.staff_action_log(vendor_id,entity_id,created_at);
DO $$DECLARE t text;BEGIN
 FOREACH t IN ARRAY ARRAY['vendor_staff_members','vendor_staff_requests','vendor_staff_sessions','staff_action_log','staff_print_requests','staff_payment_quotes','staff_slip_submissions'] LOOP
  EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',t);
  EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC,anon,authenticated',t);
  EXECUTE format('GRANT ALL ON public.%I TO service_role',t);
 END LOOP;
END $$;
CREATE FUNCTION public.staff_permission_defaults(p_role text) RETURNS jsonb LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT jsonb_build_object(
 'open_tables',p_role IN('owner','cashier','service'),'print_table_qr',p_role IN('owner','cashier','service'),
 'order_food',p_role IN('owner','cashier','service'),'view_bill',p_role IN('owner','cashier','service'),
 'print_bill',p_role IN('owner','cashier','service'),'transfer_qr',p_role IN('owner','cashier','service'),
 'submit_slip',p_role IN('owner','cashier','service'),'verify_slip',p_role IN('owner','cashier','service'),
 'close_tables',p_role IN('owner','cashier'),'manage_menu',p_role IN('owner','cashier'),
 'manage_orders',p_role IN('owner','cashier','kitchen'),'manage_tables',p_role IN('owner','cashier'),
 'apply_discount',p_role IN('owner','cashier'),'view_reports',p_role IN('owner','cashier'),
 'close_day',p_role IN('owner','cashier'),'manage_timers',p_role IN('owner','cashier'),
 'process_print_jobs',p_role IN('owner','cashier'));
$$;
CREATE FUNCTION public.staff_auth_context(p_auth jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE m public.vendor_staff_members;b public.branches;v jsonb;tok uuid;result jsonb;
BEGIN
 IF nullif(p_auth->>'owner_token','') IS NOT NULL THEN
  v:=public.owner_get_vendor((p_auth->>'owner_token')::uuid);IF nullif(v->>'id','') IS NULL THEN RAISE EXCEPTION 'กรุณาเข้าสู่ระบบเจ้าของร้านใหม่';END IF;
  IF nullif(p_auth->>'branch_id','') IS NOT NULL THEN
   SELECT * INTO b FROM public.branches WHERE id=(p_auth->>'branch_id')::uuid AND merchant_id=v->>'id';IF NOT FOUND THEN RAISE EXCEPTION 'สาขาไม่ตรงร้าน';END IF;
  END IF;
  RETURN jsonb_build_object('vendor_id',v->>'id','branch_id',b.id,'role','owner','actor_name','เจ้าของร้าน / SaaS','permissions',public.staff_permission_defaults('owner'));
 END IF;
 IF nullif(p_auth->>'staff_token','') IS NOT NULL THEN
  tok:=(p_auth->>'staff_token')::uuid;
  SELECT x.* INTO m FROM public.vendor_staff_sessions s JOIN public.vendor_staff_members x ON x.id=s.member_id JOIN public.branches br ON br.id=x.branch_id AND br.merchant_id=x.vendor_id
   WHERE s.token=tok AND s.revoked_at IS NULL AND s.expires_at>now() AND x.active AND coalesce(br.is_active,true);
  IF NOT FOUND THEN RAISE EXCEPTION 'สิทธิ์พนักงานหมดอายุหรือถูกระงับ กรุณาเข้า LINE ใหม่';END IF;
  RETURN jsonb_build_object('vendor_id',m.vendor_id,'branch_id',m.branch_id,'member_id',m.id,'role',m.role,'actor_name',m.employee_name,'line_name',m.line_name,'permissions',m.permissions,'revision',m.revision,'session_expires_at',(SELECT expires_at FROM public.vendor_staff_sessions WHERE token=tok));
 END IF;
 IF nullif(p_auth->>'branch_id','') IS NOT NULL AND nullif(p_auth->>'cashier_pin','') IS NOT NULL THEN
  SELECT * INTO b FROM public.branches WHERE id=(p_auth->>'branch_id')::uuid AND cashier_pin=p_auth->>'cashier_pin' AND coalesce(is_active,true);
  IF FOUND AND NOT EXISTS(SELECT 1 FROM public.vendors WHERE id=b.merchant_id AND staff_line_login_only) THEN
   RETURN jsonb_build_object('vendor_id',b.merchant_id,'branch_id',b.id,'role','cashier','actor_name','แคชเชียร์ PIN','permissions',public.staff_permission_defaults('cashier'));
  END IF;
 END IF;
 RAISE EXCEPTION 'ไม่มีสิทธิ์ กรุณาเข้าสู่ระบบพนักงาน';
END $$;
CREATE FUNCTION public.staff_require(p_context jsonb,p_permission text) RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN IF p_permission IN('close_tables','manage_menu','manage_tables','apply_discount','close_day') AND p_context->>'role' NOT IN('owner','cashier') THEN RAISE EXCEPTION 'เฉพาะแคชเชียร์เท่านั้น';END IF;IF coalesce((p_context->'permissions'->>p_permission)::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION 'ไม่มีสิทธิ์ทำรายการ: %',p_permission;END IF;END $$;
CREATE FUNCTION public.staff_exchange_line(p_vendor text,p_channel text,p_uid text,p_name text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE m public.vendor_staff_members;r public.vendor_staff_requests;s public.vendor_staff_sessions;c jsonb;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.vendors WHERE id=p_vendor) OR p_channel!~'^[0-9]{5,20}$' OR p_uid!~'^U[0-9a-fA-F]{32}$' OR length(p_name)>100 THEN RAISE EXCEPTION 'ข้อมูลบัญชี LINE ไม่ถูกต้อง';END IF;
 SELECT * INTO m FROM public.vendor_staff_members WHERE vendor_id=p_vendor AND channel_id=p_channel AND line_uid=p_uid FOR UPDATE;
 IF NOT FOUND OR NOT m.active THEN
  INSERT INTO public.vendor_staff_requests(vendor_id,channel_id,line_uid,line_name)VALUES(p_vendor,p_channel,p_uid,p_name)
  ON CONFLICT(vendor_id,channel_id,line_uid) DO UPDATE SET line_name=excluded.line_name,last_seen_at=now() RETURNING * INTO r;
  RETURN jsonb_build_object('state','pending','request_id',r.id,'line_name',p_name,'line_uid',p_uid);
 END IF;
 UPDATE public.vendor_staff_members SET line_name=p_name WHERE id=m.id;
 INSERT INTO public.vendor_staff_sessions(member_id)VALUES(m.id)RETURNING * INTO s;
 c:=public.staff_auth_context(jsonb_build_object('staff_token',s.token));
 RETURN jsonb_build_object('state','authenticated','staff_token',s.token,'expires_at',s.expires_at,'context',c);
END $$;
CREATE FUNCTION public.staff_manage_people(p_owner uuid,p_action text,p_data jsonb,p_channel text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE c jsonb;vendor text;m public.vendor_staff_members;old public.vendor_staff_members;request public.vendor_staff_requests;uid text;perms jsonb;role_name text;branch uuid;label text;k text;result jsonb;
BEGIN
 c:=public.staff_auth_context(jsonb_build_object('owner_token',p_owner));vendor:=c->>'vendor_id';
 IF p_action='list' THEN
  RETURN jsonb_build_object('members',coalesce((SELECT jsonb_agg(to_jsonb(x)-'history' ORDER BY x.employee_name)FROM public.vendor_staff_members x WHERE x.vendor_id=vendor),'[]'::jsonb),
   'requests',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.last_seen_at DESC)FROM public.vendor_staff_requests x WHERE x.vendor_id=vendor),'[]'::jsonb),
   'branches',coalesce((SELECT jsonb_agg(jsonb_build_object('id',b.id,'name',b.branch_name))FROM public.branches b WHERE b.merchant_id=vendor),'[]'::jsonb),
   'line_only',(SELECT staff_line_login_only FROM public.vendors WHERE id=vendor));
 ELSIF p_action='line_only' THEN
  IF jsonb_typeof(p_data->'enabled')<>'boolean' THEN RAISE EXCEPTION 'การตั้งค่าไม่ถูกต้อง';END IF;
  IF (p_data->>'enabled')::boolean AND NOT EXISTS(SELECT 1 FROM public.vendor_staff_members WHERE vendor_id=vendor AND active AND role='cashier' AND coalesce((permissions->>'close_tables')::boolean,false)) THEN RAISE EXCEPTION 'เพิ่มแคชเชียร์ LINE ที่มีสิทธิ์รับเงินก่อนเปิดโหมด LINE';END IF;
  UPDATE public.vendors SET staff_line_login_only=(p_data->>'enabled')::boolean WHERE id=vendor;
  INSERT INTO public.staff_action_log(vendor_id,actor_name,action,details)VALUES(vendor,c->>'actor_name','staff_login_mode',p_data);
  RETURN jsonb_build_object('success',true);
 ELSIF p_action='save' THEN
  uid:=p_data->>'line_uid';role_name:=p_data->>'role';branch:=(p_data->>'branch_id')::uuid;label:=btrim(p_data->>'employee_name');
  IF uid IS NULL OR uid!~'^U[0-9a-fA-F]{32}$' OR role_name NOT IN('cashier','service','kitchen') OR label IS NULL OR length(label) NOT BETWEEN 1 AND 100 OR NOT EXISTS(SELECT 1 FROM public.branches WHERE id=branch AND merchant_id=vendor AND coalesce(is_active,true)) THEN RAISE EXCEPTION 'ตรวจชื่อพนักงาน LINE User ID ตำแหน่ง และสาขา';END IF;
  perms:=p_data->'permissions';IF perms IS NULL OR jsonb_typeof(perms)<>'object' THEN RAISE EXCEPTION 'ตรวจสิทธิ์พนักงาน';END IF;
  FOR k IN SELECT jsonb_object_keys(perms) LOOP IF NOT public.staff_permission_defaults('owner')?k OR jsonb_typeof(perms->k)<>'boolean' THEN RAISE EXCEPTION 'สิทธิ์ไม่ถูกต้อง';END IF;END LOOP;
  perms:=public.staff_permission_defaults(role_name)||perms;
  SELECT * INTO old FROM public.vendor_staff_members WHERE vendor_id=vendor AND channel_id=p_channel AND line_uid=uid FOR UPDATE;
  IF FOUND THEN
   IF old.id::text IS DISTINCT FROM p_data->>'id' OR old.revision IS DISTINCT FROM (p_data->>'revision')::integer THEN RAISE EXCEPTION 'ข้อมูลพนักงานเปลี่ยนแล้ว กรุณาโหลดใหม่';END IF;
   UPDATE public.vendor_staff_members SET branch_id=branch,employee_name=label,role=role_name,permissions=perms,active=coalesce((p_data->>'active')::boolean,true),revision=revision+1,updated_at=now(),history=history||jsonb_build_array(jsonb_build_object('at',now(),'by',c->>'actor_name','previous',to_jsonb(old)-'history')) WHERE id=old.id RETURNING * INTO m;
  ELSE
   IF nullif(p_data->>'id','') IS NOT NULL THEN RAISE EXCEPTION 'ไม่พบพนักงานของร้านนี้';END IF;
   INSERT INTO public.vendor_staff_members(vendor_id,branch_id,channel_id,line_uid,employee_name,role,permissions,active)VALUES(vendor,branch,p_channel,uid,label,role_name,perms,coalesce((p_data->>'active')::boolean,true))RETURNING * INTO m;
  END IF;
  INSERT INTO public.staff_action_log(vendor_id,branch_id,member_id,actor_name,action,entity_id,details)VALUES(vendor,branch,m.id,c->>'actor_name','staff_permissions_changed',m.id,jsonb_build_object('role',role_name,'permissions',perms,'active',m.active));
  RETURN to_jsonb(m)-'history';
 END IF;
 RAISE EXCEPTION 'คำสั่งจัดการพนักงานไม่ถูกต้อง';
END $$;
CREATE FUNCTION public.guard_staff_login_mode() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF current_user NOT IN('postgres','service_role','supabase_admin') AND (CASE WHEN TG_OP='INSERT' THEN NEW.staff_line_login_only ELSE NEW.staff_line_login_only IS DISTINCT FROM OLD.staff_line_login_only END) THEN RAISE EXCEPTION 'ตั้งสิทธิ์ LINE ผ่านหลังบ้านเจ้าของร้าน';END IF;RETURN NEW;
END $$;
CREATE TRIGGER guard_staff_login_mode BEFORE INSERT OR UPDATE OF staff_line_login_only ON public.vendors FOR EACH ROW EXECUTE FUNCTION public.guard_staff_login_mode();
REVOKE ALL ON FUNCTION public.staff_permission_defaults(text),public.staff_auth_context(jsonb),public.staff_require(jsonb,text),public.staff_exchange_line(text,text,text,text),public.staff_manage_people(uuid,text,jsonb,text),public.guard_staff_login_mode() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.staff_permission_defaults(text),public.staff_auth_context(jsonb),public.staff_require(jsonb,text),public.staff_exchange_line(text,text,text,text),public.staff_manage_people(uuid,text,jsonb,text) TO service_role;
CREATE FUNCTION public.staff_end_session(p_token uuid) RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN UPDATE public.vendor_staff_sessions SET revoked_at=coalesce(revoked_at,now()) WHERE token=p_token;RETURN true;END $$;
REVOKE ALL ON FUNCTION public.staff_end_session(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.staff_end_session(uuid) TO service_role;
