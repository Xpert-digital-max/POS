-- Server-owned document identities; no edits to historical bill amounts or statuses.
CREATE TABLE public.pos_document_counters(vendor_id text NOT NULL,branch_id uuid NOT NULL,doc_kind text NOT NULL,doc_date date NOT NULL,last_number bigint NOT NULL CHECK(last_number>0),PRIMARY KEY(vendor_id,branch_id,doc_kind,doc_date));
CREATE TABLE public.pos_document_numbers(doc_kind text NOT NULL,entity_id uuid NOT NULL,vendor_id text NOT NULL,branch_id uuid NOT NULL,doc_date date NOT NULL,serial bigint NOT NULL,document_no text NOT NULL,PRIMARY KEY(doc_kind,entity_id));
ALTER TABLE public.pos_document_counters ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pos_document_numbers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pos_document_counters,public.pos_document_numbers FROM PUBLIC,anon,authenticated;
GRANT ALL ON public.pos_document_counters,public.pos_document_numbers TO service_role;
CREATE FUNCTION public.pos_document_number(p_kind text,p_id uuid,p_vendor text,p_branch uuid,p_at timestamptz) RETURNS text LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE old public.pos_document_numbers;scope uuid;day date;n bigint;result text;counter_kind text;
BEGIN
 IF p_kind NOT IN('order','bill','service_start') OR p_id IS NULL OR nullif(p_vendor,'') IS NULL THEN RAISE EXCEPTION 'ข้อมูลเลขเอกสารไม่ครบ';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('pos-doc:'||p_kind||':'||p_id::text,0));
 SELECT * INTO old FROM public.pos_document_numbers WHERE doc_kind=p_kind AND entity_id=p_id;
 IF FOUND THEN IF old.vendor_id<>p_vendor THEN RAISE EXCEPTION 'เลขเอกสารไม่ตรงร้าน';END IF;RETURN old.document_no;END IF;
 scope:=coalesce(p_branch,(SELECT id FROM public.branches WHERE merchant_id=p_vendor ORDER BY coalesce(branch_name='สาขาหลัก',false) DESC,id LIMIT 1),'00000000-0000-0000-0000-000000000000'::uuid);
 IF NOT EXISTS(SELECT 1 FROM public.branches WHERE id=scope AND merchant_id=p_vendor) AND scope<>'00000000-0000-0000-0000-000000000000'::uuid THEN RAISE EXCEPTION 'เลขเอกสารไม่ตรงสาขาของร้าน';END IF;
 day:=(coalesce(p_at,statement_timestamp()) AT TIME ZONE 'Asia/Bangkok')::date;counter_kind:=CASE WHEN p_kind='bill' THEN 'bill' ELSE 'order' END;
 INSERT INTO public.pos_document_counters VALUES(p_vendor,scope,counter_kind,day,1) ON CONFLICT(vendor_id,branch_id,doc_kind,doc_date) DO UPDATE SET last_number=pos_document_counters.last_number+1 RETURNING last_number INTO n;
 result:=to_char(day,'YYYYMMDD')||'-'||lpad(n::text,greatest(3,length(n::text)),'0');
 INSERT INTO public.pos_document_numbers VALUES(p_kind,p_id,p_vendor,scope,day,n,result);RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.pos_document_number(text,uuid,text,uuid,timestamptz) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pos_document_number(text,uuid,text,uuid,timestamptz) TO service_role;
ALTER TABLE public.table_orders ADD COLUMN order_number text;
ALTER TABLE public.table_sessions ADD COLUMN bill_number text;
-- Public customer ordering can invoke these triggers, but cannot access counters or choose numbers.
CREATE FUNCTION public.pos_assign_document_number() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s public.table_sessions;t public.restaurant_tables;scope uuid;
BEGIN
 IF TG_TABLE_NAME='table_orders' THEN
  IF TG_OP='UPDATE' THEN IF NEW.order_number IS DISTINCT FROM OLD.order_number THEN RAISE EXCEPTION 'แก้เลขออเดอร์ไม่ได้';END IF;RETURN NEW;END IF;
  SELECT * INTO s FROM public.table_sessions WHERE id=NEW.table_session_id;
  IF NOT FOUND OR s.vendor_id IS DISTINCT FROM NEW.vendor_id THEN RAISE EXCEPTION 'ออเดอร์ไม่ตรงบิลของร้าน';END IF;
  SELECT * INTO t FROM public.restaurant_tables WHERE id=s.table_id;
  IF t.id IS NULL OR t.vendor_id IS DISTINCT FROM s.vendor_id OR (NEW.branch_id IS NOT NULL AND coalesce(s.branch_id,t.branch_id) IS NOT NULL AND NEW.branch_id IS DISTINCT FROM coalesce(s.branch_id,t.branch_id)) THEN RAISE EXCEPTION 'ออเดอร์ไม่ตรงสาขาของโต๊ะ';END IF;
  scope:=coalesce(NEW.branch_id,s.branch_id,t.branch_id);
  NEW.order_number:=public.pos_document_number('order',NEW.id,NEW.vendor_id,scope,NEW.created_at);
 ELSE
  IF TG_OP='UPDATE' THEN IF NEW.bill_number IS DISTINCT FROM OLD.bill_number THEN RAISE EXCEPTION 'แก้เลขบิลไม่ได้';END IF;RETURN NEW;END IF;
  SELECT * INTO t FROM public.restaurant_tables WHERE id=NEW.table_id;
  IF NOT FOUND OR t.vendor_id IS DISTINCT FROM NEW.vendor_id THEN RAISE EXCEPTION 'บิลไม่ตรงโต๊ะของร้าน';END IF;
  IF NEW.branch_id IS NOT NULL AND t.branch_id IS NOT NULL AND NEW.branch_id IS DISTINCT FROM t.branch_id THEN RAISE EXCEPTION 'บิลไม่ตรงสาขาของโต๊ะ';END IF;
  NEW.bill_number:=public.pos_document_number('bill',NEW.id,NEW.vendor_id,coalesce(NEW.branch_id,t.branch_id),coalesce(NEW.opened_at,NEW.created_at));
 END IF;RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.pos_assign_document_number() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER pos_assign_order_number BEFORE INSERT OR UPDATE OF order_number ON public.table_orders FOR EACH ROW EXECUTE FUNCTION public.pos_assign_document_number();
CREATE TRIGGER pos_assign_bill_number BEFORE INSERT OR UPDATE OF bill_number ON public.table_sessions FOR EACH ROW EXECUTE FUNCTION public.pos_assign_document_number();
-- Assign the immutable number to each print snapshot, including existing open bills.
CREATE FUNCTION public.pos_number_print_snapshot() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s public.table_sessions;t public.restaurant_tables;o public.table_orders;number text;prior integer;payload jsonb;timer_id uuid;
BEGIN
 SELECT * INTO s FROM public.table_sessions WHERE id=NEW.table_session_id;
 IF NOT FOUND OR s.vendor_id IS DISTINCT FROM NEW.vendor_id THEN RAISE EXCEPTION 'ใบพิมพ์ไม่ตรงบิล';END IF;
 SELECT * INTO t FROM public.restaurant_tables WHERE id=s.table_id;
 IF coalesce(s.branch_id,t.branch_id,(SELECT id FROM public.branches WHERE merchant_id=s.vendor_id ORDER BY coalesce(branch_name='สาขาหลัก',false) DESC,id LIMIT 1)) IS DISTINCT FROM NEW.branch_id THEN RAISE EXCEPTION 'ใบพิมพ์ไม่ตรงสาขา';END IF;
 number:=coalesce(s.bill_number,public.pos_document_number('bill',s.id,s.vendor_id,NEW.branch_id,coalesce(s.opened_at,s.created_at)));
 NEW.snapshot:=NEW.snapshot||jsonb_build_object('bill_number',number);
 IF NEW.kind='check_bill' THEN
  PERFORM pg_advisory_xact_lock(hashtextextended('pos-bill-print:'||s.id::text,0));
  SELECT count(*) INTO prior FROM public.staff_print_requests WHERE table_session_id=s.id AND kind='check_bill';
  NEW.snapshot:=NEW.snapshot||jsonb_build_object('print_number',prior+1,'reprint_count',prior);
 ELSIF NEW.kind='order_ticket' THEN
  payload:=NEW.snapshot->'order';
  IF coalesce((payload->>'service_start_notice')::boolean,false) THEN
   timer_id:=replace(payload->>'id','service-start:','')::uuid;
   number:=public.pos_document_number('service_start',timer_id,s.vendor_id,NEW.branch_id,NEW.created_at);
  ELSE
   SELECT * INTO o FROM public.table_orders WHERE id=(payload->>'id')::uuid AND vendor_id=s.vendor_id AND table_session_id=s.id;
   IF NOT FOUND THEN RAISE EXCEPTION 'ใบพิมพ์ไม่ตรงออเดอร์';END IF;
   number:=coalesce(o.order_number,public.pos_document_number('order',o.id,o.vendor_id,NEW.branch_id,o.created_at));
  END IF;
  NEW.snapshot:=jsonb_set(NEW.snapshot,'{order}',payload||jsonb_build_object('order_number',number,'reference_no',number));
 END IF;RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.pos_number_print_snapshot() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER pos_number_print_snapshot BEFORE INSERT ON public.staff_print_requests FOR EACH ROW EXECUTE FUNCTION public.pos_number_print_snapshot();
NOTIFY pgrst,'reload schema';
