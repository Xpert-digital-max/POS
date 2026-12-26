-- Daily sales less daily expenses. No opening balances, deposits or wallet transfers.
CREATE TABLE public.table_daily_entries (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),vendor_id text NOT NULL REFERENCES public.vendors(id),branch_id uuid NOT NULL REFERENCES public.branches(id),
 business_day date NOT NULL,entry_kind text NOT NULL CHECK(entry_kind IN ('expense','manual_sale')),
 category_id uuid REFERENCES public.categories(id) ON DELETE SET NULL,category_name text NOT NULL,
 description text NOT NULL,amount numeric(14,2) NOT NULL CHECK(amount>=0),payment_method text NOT NULL CHECK(payment_method IN ('cash','transfer')),
 manual_mode text CHECK(manual_mode IN ('additional','daily_target')),entered_total numeric(14,2),pos_baseline numeric(14,2),
 quantity numeric(14,3) CHECK(quantity>=0),unit text NOT NULL DEFAULT '',reference text NOT NULL DEFAULT '',note text NOT NULL DEFAULT '',
 revision integer NOT NULL DEFAULT 0,created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now(),actor text NOT NULL,
 voided_at timestamptz,void_reason text,history jsonb NOT NULL DEFAULT '[]'::jsonb,request_id uuid NOT NULL UNIQUE,payload_hash text NOT NULL,
 CHECK((entry_kind='expense' AND amount>0 AND manual_mode IS NULL) OR (entry_kind='manual_sale' AND manual_mode IS NOT NULL AND payment_method='cash'))
);
CREATE INDEX daily_entries_vendor_branch_day ON public.table_daily_entries(vendor_id,branch_id,business_day);
CREATE UNIQUE INDEX daily_entries_target_unique ON public.table_daily_entries(vendor_id,branch_id,business_day,category_id) WHERE entry_kind='manual_sale' AND manual_mode='daily_target' AND voided_at IS NULL;
ALTER TABLE public.table_daily_entries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.table_daily_entries FROM PUBLIC,anon,authenticated;
GRANT ALL ON public.table_daily_entries TO service_role;

CREATE OR REPLACE FUNCTION public.pos_save_daily_entry(p_vendor text,p_branch uuid,p_id uuid,p_revision integer,p_entry jsonb,p_actor text,p_request uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
#variable_conflict use_variable
DECLARE r public.table_daily_entries;previous public.table_daily_entries;k text;d date;c uuid;category text;description text;
 value numeric;baseline numeric;actual numeric;mode text;method text;quantity numeric;unit text;ref text;note text;reason text;hash text;
begin
 IF NOT EXISTS(SELECT 1 FROM public.branches WHERE id=p_branch AND merchant_id=p_vendor) THEN RAISE EXCEPTION 'ไม่พบสาขาของร้านนี้';END IF;
 IF p_request IS NULL OR jsonb_typeof(p_entry) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'ข้อมูลไม่ถูกต้อง';END IF;
 hash:=md5(p_entry::text);
 SELECT * INTO previous FROM public.table_daily_entries WHERE request_id=p_request;
 IF FOUND THEN
  IF previous.vendor_id<>p_vendor OR previous.branch_id<>p_branch OR previous.payload_hash<>hash OR (p_id IS NOT NULL AND previous.id<>p_id) THEN RAISE EXCEPTION 'คำขอซ้ำแต่ข้อมูลต่างกัน';END IF;
  RETURN to_jsonb(previous)-'payload_hash';
 END IF;
 k:=p_entry->>'entry_kind';d:=(p_entry->>'business_day')::date;c:=nullif(p_entry->>'category_id','')::uuid;
 description:=btrim(coalesce(p_entry->>'description',''));value:=(p_entry->>'amount')::numeric;
 mode:=p_entry->>'manual_mode';method:=coalesce(p_entry->>'payment_method','cash');quantity:=nullif(p_entry->>'quantity','')::numeric;
 unit:=btrim(coalesce(p_entry->>'unit',''));ref:=btrim(coalesce(p_entry->>'reference',''));note:=btrim(coalesce(p_entry->>'note',''));reason:=btrim(coalesce(p_entry->>'change_reason',''));
 IF k IS NULL OR k NOT IN ('expense','manual_sale') OR d IS NULL OR d>((now() at time zone 'Asia/Bangkok')-interval '6 hours')::date
 OR length(description) NOT BETWEEN 1 AND 300 OR value IS NULL OR value<0 OR value<>round(value,2) OR value::text IN('NaN','Infinity','-Infinity')
 OR method NOT IN('cash','transfer') OR length(unit)>40 OR length(ref)>100 OR length(note)>500
 OR (quantity IS NOT NULL AND (quantity<0 OR quantity<>round(quantity,3) OR quantity::text IN('NaN','Infinity','-Infinity') OR unit='')) THEN RAISE EXCEPTION 'ตรวจวันที่ รายละเอียด จำนวนเงิน และหน่วยสินค้า';END IF;
 IF p_id IS NOT NULL THEN
  SELECT * INTO r FROM public.table_daily_entries WHERE id=p_id AND vendor_id=p_vendor AND branch_id=p_branch FOR UPDATE;
  IF NOT FOUND OR r.voided_at IS NOT NULL OR r.revision IS DISTINCT FROM p_revision THEN RAISE EXCEPTION 'รายการเปลี่ยนแล้ว กรุณาโหลดใหม่';END IF;
  IF r.entry_kind<>k OR r.business_day<>d OR r.category_id IS DISTINCT FROM c THEN RAISE EXCEPTION 'แก้วันที่/หมวดไม่ได้ ให้ยกเลิกรายการเดิมพร้อมเหตุผลแล้วบันทึกใหม่';END IF;
  IF length(reason) NOT BETWEEN 1 AND 300 THEN RAISE EXCEPTION 'ระบุเหตุผลแก้ไข';END IF;
 END IF;
 IF k='expense' THEN
  category:=btrim(coalesce(p_entry->>'category_name',''));IF length(category) NOT BETWEEN 1 AND 80 OR value<=0 OR c IS NOT NULL THEN RAISE EXCEPTION 'ระบุหมวดรายจ่ายและยอดมากกว่า 0';END IF;
  mode:=NULL;baseline:=NULL;actual:=value;quantity:=NULL;unit:='';
 ELSE
  SELECT name INTO category FROM public.categories WHERE id=c AND vendor_id=p_vendor;
  IF NOT FOUND OR mode IS NULL OR mode NOT IN('additional','daily_target') THEN RAISE EXCEPTION 'เลือกหมวดสินค้าของร้านนี้และรูปแบบยอดย้อนหลัง';END IF;
  method:='cash';baseline:=(p_entry->>'pos_baseline')::numeric;
  IF baseline IS NULL OR baseline<0 OR baseline::text IN('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'ต้องตรวจยอด POS ก่อนบันทึก';END IF;
  IF mode='daily_target' AND coalesce((p_entry->>'baseline_valid')::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION 'รายละเอียด POS ยังไม่พร้อมตรวจยอดรวมทั้งวัน';END IF;
  IF mode='daily_target' AND d>=((now() at time zone 'Asia/Bangkok')-interval '6 hours')::date THEN RAISE EXCEPTION 'ยอดรวมทั้งวันใช้ได้เฉพาะวันย้อนหลัง';END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p_vendor||p_branch::text||d::text||c::text,0));
  IF EXISTS(SELECT 1 FROM public.table_daily_entries WHERE vendor_id=p_vendor AND branch_id=p_branch AND business_day=d AND category_id=c AND entry_kind='manual_sale' AND voided_at IS NULL AND id IS DISTINCT FROM p_id AND (mode='daily_target' OR manual_mode='daily_target')) THEN RAISE EXCEPTION 'วัน/หมวดนี้มีรายการย้อนหลังแล้ว ห้ามผสมยอดรวมทั้งวันกับยอดเพิ่ม ให้ตรวจหรือแก้รายการเดิมก่อน';END IF;
  actual:=CASE WHEN mode='daily_target' THEN value-baseline ELSE value END;
  IF actual<0 THEN RAISE EXCEPTION 'ยอดรวมต่ำกว่ายอด POS ที่มี ต้องตรวจสอบก่อน ห้ามลงเป็นรายจ่ายแทน';END IF;
  IF mode='additional' AND actual<=0 THEN RAISE EXCEPTION 'ยอดเพิ่มเติมต้องมากกว่า 0';END IF;
 END IF;
 IF p_id IS NULL THEN
  INSERT INTO public.table_daily_entries(vendor_id,branch_id,business_day,entry_kind,category_id,category_name,description,amount,payment_method,manual_mode,entered_total,pos_baseline,quantity,unit,reference,note,actor,request_id,payload_hash)
  VALUES(p_vendor,p_branch,d,k,c,category,description,actual,method,mode,CASE WHEN k='manual_sale' THEN value END,baseline,quantity,unit,ref,note,p_actor,p_request,hash) RETURNING * INTO r;
 ELSE
  UPDATE public.table_daily_entries SET category_name=category,description=description,amount=actual,payment_method=method,manual_mode=mode,entered_total=CASE WHEN k='manual_sale' THEN value END,pos_baseline=baseline,quantity=quantity,unit=unit,reference=ref,note=note,
   revision=r.revision+1,updated_at=now(),actor=p_actor,payload_hash=hash,
   history=r.history||jsonb_build_array(jsonb_build_object('at',now(),'actor',p_actor,'reason',reason,'previous',to_jsonb(r)-'history'-'payload_hash')) WHERE id=r.id RETURNING * INTO r;
 END IF;
 RETURN to_jsonb(r)-'payload_hash';
end $$;

CREATE OR REPLACE FUNCTION public.pos_void_daily_entry(p_vendor text,p_branch uuid,p_id uuid,p_revision integer,p_reason text,p_actor text)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE r public.table_daily_entries;
begin
 SELECT * INTO r FROM public.table_daily_entries WHERE id=p_id AND vendor_id=p_vendor AND branch_id=p_branch FOR UPDATE;
 IF NOT FOUND OR r.voided_at IS NOT NULL OR r.revision IS DISTINCT FROM p_revision THEN RAISE EXCEPTION 'รายการเปลี่ยนแล้ว กรุณาโหลดใหม่';END IF;
 IF length(btrim(coalesce(p_reason,''))) NOT BETWEEN 1 AND 300 THEN RAISE EXCEPTION 'ระบุเหตุผลยกเลิก';END IF;
 UPDATE public.table_daily_entries SET voided_at=now(),void_reason=btrim(p_reason),revision=r.revision+1,updated_at=now(),actor=p_actor,
 history=r.history||jsonb_build_array(jsonb_build_object('at',now(),'actor',p_actor,'reason',p_reason,'previous',to_jsonb(r)-'history'-'payload_hash')) WHERE id=r.id RETURNING * INTO r;
 RETURN to_jsonb(r)-'payload_hash';
end $$;
REVOKE ALL ON FUNCTION public.pos_save_daily_entry(text,uuid,uuid,integer,jsonb,text,uuid),public.pos_void_daily_entry(text,uuid,uuid,integer,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pos_save_daily_entry(text,uuid,uuid,integer,jsonb,text,uuid),public.pos_void_daily_entry(text,uuid,uuid,integer,text,text) TO service_role;
NOTIFY pgrst,'reload schema';

-- New closing rounds retain an as-of daily summary. Existing rounds stay unchanged.
CREATE OR REPLACE FUNCTION public.capture_daily_accounting_on_close() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE main uuid;pos numeric;manual numeric;expense numeric;entries jsonb;
BEGIN
 SELECT id INTO main FROM public.branches WHERE merchant_id=NEW.vendor_id ORDER BY (branch_name='สาขาหลัก') DESC,id LIMIT 1;
 SELECT coalesce(sum(s.bill_amount),0) INTO pos FROM public.table_sessions s LEFT JOIN public.restaurant_tables t ON t.id=s.table_id
 WHERE s.vendor_id=NEW.vendor_id AND coalesce(s.branch_id,t.branch_id,main)=NEW.branch_id AND s.session_status='closed'
 AND s.payment_status IN('paid','verified','paid_cash','paid_transfer') AND ((coalesce(s.reporting_closed_at,s.closed_at) AT TIME ZONE 'Asia/Bangkok')-interval '6 hours')::date=NEW.business_day;
 SELECT coalesce(sum(amount)FILTER(WHERE entry_kind='manual_sale'),0),coalesce(sum(amount)FILTER(WHERE entry_kind='expense'),0),
 coalesce(jsonb_agg(jsonb_build_object('id',id,'revision',revision,'amount',amount,'kind',entry_kind) ORDER BY id),'[]'::jsonb) INTO manual,expense,entries
 FROM public.table_daily_entries WHERE vendor_id=NEW.vendor_id AND branch_id=NEW.branch_id AND business_day=NEW.business_day AND voided_at IS NULL;
 NEW.snapshot:=NEW.snapshot||jsonb_build_object('daily_accounting',jsonb_build_object('as_of',now(),'received_pos',pos,'manual_sales',manual,'daily_expenses',expense,'remittance',pos+manual-expense,'entries',entries));
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.capture_daily_accounting_on_close() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER capture_daily_accounting_on_close BEFORE INSERT ON public.table_sales_closings FOR EACH ROW EXECUTE FUNCTION public.capture_daily_accounting_on_close();

-- A changed expense or handwritten adjustment can produce a supplemental closing
-- with zero new POS bills, without reopening or re-closing any old bill.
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
 if coalesce(array_length(ids,1),0)=0 then
  if not exists(select 1 from public.table_daily_entries e where e.vendor_id=p_vendor and e.branch_id=p_branch and e.business_day=p_day
   and e.updated_at>coalesce((select max(c.closed_at) from public.table_sales_closings c where c.vendor_id=p_vendor and c.branch_id=p_branch and c.business_day=p_day),'-infinity'::timestamptz)) then
   raise exception 'ไม่มีบิลหรือรายการรายวันใหม่ให้ปิดรอบในวันขายนี้';
  end if;
  ids:=array[]::uuid[];
 end if;
 snap=snap||jsonb_build_object('bill_ids',to_jsonb(ids),'cutoff',cutoff);
 insert into public.table_sales_closings(vendor_id,branch_id,business_day,actor,snapshot,request_id) values(p_vendor,p_branch,p_day,p_actor,snap,p_request) returning * into result;
 update public.table_sessions set sales_closing_id=result.id,is_eod_closed=true where id=any(ids);
 return to_jsonb(result);
end $$;


REVOKE ALL ON FUNCTION public.pos_close_sales_day(text,uuid,date,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pos_close_sales_day(text,uuid,date,text,uuid) TO service_role;
