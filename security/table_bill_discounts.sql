ALTER TABLE public.table_sessions
 ADD COLUMN gross_amount numeric,
 ADD COLUMN discount_type text NOT NULL DEFAULT 'amount',
 ADD COLUMN discount_value numeric NOT NULL DEFAULT 0,
 ADD COLUMN discount_amount numeric NOT NULL DEFAULT 0,
 ADD COLUMN discount_category text NOT NULL DEFAULT '',
 ADD COLUMN discount_note text NOT NULL DEFAULT '',
 ADD COLUMN discount_revision integer NOT NULL DEFAULT 0;
-- Existing bills are left untouched. gross_amount is initialized on their next write.
CREATE OR REPLACE FUNCTION public.calculate_table_bill_discount()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE changed boolean;
BEGIN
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
     NEW.gross_amount:=NEW.bill_amount+OLD.discount_amount;
   ELSE
     NEW.gross_amount:=coalesce(NEW.gross_amount,OLD.bill_amount+OLD.discount_amount,0);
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
 NEW.discount_amount:=least(NEW.gross_amount,round(CASE WHEN NEW.discount_type='percent'
   THEN NEW.gross_amount*NEW.discount_value/100 ELSE NEW.discount_value END,2));
 NEW.bill_amount:=NEW.gross_amount-NEW.discount_amount;
 IF TG_OP='UPDATE' THEN
   NEW.discount_revision:=OLD.discount_revision+CASE WHEN changed OR NEW.gross_amount IS DISTINCT FROM OLD.gross_amount THEN 1 ELSE 0 END;
 END IF;
 RETURN NEW;
END; $$;
CREATE TRIGGER trg_calculate_table_bill_discount BEFORE INSERT OR UPDATE ON public.table_sessions
FOR EACH ROW EXECUTE FUNCTION public.calculate_table_bill_discount();

CREATE OR REPLACE FUNCTION public.staff_set_bill_discount(p_session_id uuid,p_vendor_id text,p_revision integer,
 p_type text,p_value numeric,p_category text,p_note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE s public.table_sessions%ROWTYPE;
BEGIN
 SELECT * INTO s FROM public.table_sessions WHERE id=p_session_id AND vendor_id=p_vendor_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบบิลหรือไม่มีสิทธิ์'; END IF;
 IF s.discount_revision IS DISTINCT FROM p_revision THEN RAISE EXCEPTION 'บิลมีการเปลี่ยนแปลง กรุณาเปิดบิลใหม่'; END IF;
 IF s.session_status IN ('closed','cancelled') OR s.payment_status IN ('paid','verified','pending_review','waiting_transfer') THEN
   RAISE EXCEPTION 'บิลปิดแล้วหรืออยู่ระหว่างตรวจเงินโอน'; END IF;
 UPDATE public.table_sessions SET discount_type=p_type,discount_value=p_value,
   discount_category=btrim(p_category),discount_note=btrim(p_note)
 WHERE id=s.id RETURNING * INTO s;
 RETURN to_jsonb(s);
END; $$;

CREATE OR REPLACE FUNCTION public.staff_close_bill_snapshot(p_session_id uuid,p_vendor_id text,p_revision integer,p_payment_method text)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE s public.table_sessions%ROWTYPE;
BEGIN
 IF p_payment_method IS NULL OR p_payment_method NOT IN ('cash','transfer') THEN RAISE EXCEPTION 'วิธีชำระเงินไม่ถูกต้อง'; END IF;
 SELECT * INTO s FROM public.table_sessions WHERE id=p_session_id AND vendor_id=p_vendor_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบบิลหรือไม่มีสิทธิ์'; END IF;
 IF s.discount_revision IS DISTINCT FROM p_revision THEN RAISE EXCEPTION 'ยอดบิลหรือส่วนลดเปลี่ยน กรุณาเปิดบิลใหม่ก่อนรับเงิน'; END IF;
 IF s.session_status IN ('closed','cancelled') THEN RAISE EXCEPTION 'บิลนี้ปิดแล้ว'; END IF;
 UPDATE public.table_sessions SET session_status='closed',payment_status='verified',payment_method=p_payment_method,closed_at=now() WHERE id=s.id;
 UPDATE public.table_service_requests SET status='completed' WHERE table_session_id=s.id AND status='pending';
 RETURN jsonb_build_object('success',true,'bill_amount',s.bill_amount);
END; $$;

CREATE OR REPLACE FUNCTION public.add_table_order(p_session_id uuid, p_items jsonb, p_subtotal numeric)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_session RECORD;
    v_order RECORD;
    v_new_bill numeric;
BEGIN
    -- Validate
    IF p_session_id IS NULL THEN
        RETURN json_build_object(
            'success', false,
            'message', 'ไม่พบ Session'
        );
    END IF;

    IF p_items IS NULL
       OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
        RETURN json_build_object(
            'success', false,
            'message', 'ไม่มีรายการอาหาร'
        );
    END IF;

    IF p_subtotal IS NULL OR p_subtotal <= 0 THEN
        RETURN json_build_object(
            'success', false,
            'message', 'ยอดออเดอร์ไม่ถูกต้อง'
        );
    END IF;

    -- Lock Session ป้องกัน 2 ออเดอร์เข้าพร้อมกันแล้ว bill_amount เพี้ยน
    SELECT *
    INTO v_session
    FROM public.table_sessions
    WHERE id = p_session_id
    FOR UPDATE;

    IF v_session.id IS NULL THEN
        RETURN json_build_object(
            'success', false,
            'message', 'ไม่พบ Session นี้'
        );
    END IF;

    IF v_session.session_status IN ('closed', 'cancelled') THEN
        RETURN json_build_object(
            'success', false,
            'message', 'Session นี้ปิดแล้ว ไม่สามารถสั่งเพิ่มได้'
        );
    END IF;

    IF v_session.payment_status = 'paid' THEN
        RETURN json_build_object(
            'success', false,
            'message', 'บิลนี้ชำระเงินแล้ว ไม่สามารถสั่งเพิ่มได้'
        );
    END IF;

    -- สร้าง Order รอบใหม่
    INSERT INTO public.table_orders (
        vendor_id,
        branch_id,
        table_session_id,
        table_id,
        items,
        subtotal,
        order_status,
        created_at
    )
    VALUES (
        v_session.vendor_id,
        v_session.branch_id,
        v_session.id,
        v_session.table_id,
        p_items,
        p_subtotal,
        'new',
        now()
    )
    RETURNING * INTO v_order;

    -- รวมยอดเข้าบิลแบบ Atomic
    UPDATE public.table_sessions
    SET gross_amount = COALESCE(gross_amount, bill_amount, 0) + p_subtotal
    WHERE id = v_session.id
    RETURNING bill_amount INTO v_new_bill;

    RETURN json_build_object(
        'success', true,
        'order_id', v_order.id,
        'session_id', v_session.id,
        'table_id', v_session.table_id,
        'subtotal', v_order.subtotal,
        'bill_amount', v_new_bill,
        'order_status', v_order.order_status,
        'created_at', v_order.created_at
    );
END;
$function$
;

CREATE OR REPLACE FUNCTION public.sync_table_order_bill_on_update()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_session public.table_sessions%ROWTYPE;
  v_items jsonb;
  v_subtotal numeric;
  v_old_amount numeric;
  v_new_amount numeric;
BEGIN
  IF NEW.table_session_id IS DISTINCT FROM OLD.table_session_id
     OR NEW.vendor_id IS DISTINCT FROM OLD.vendor_id THEN
    RAISE EXCEPTION 'ไม่สามารถย้ายออเดอร์ไปบิลหรือร้านอื่นได้';
  END IF;
  SELECT * INTO v_session FROM public.table_sessions
    WHERE id=OLD.table_session_id AND vendor_id=OLD.vendor_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบ Session ของออเดอร์หรือไม่มีสิทธิ์'; END IF;
  IF jsonb_typeof(NEW.items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'รายการอาหารต้องเป็น array';
  END IF;
  IF lower(coalesce(OLD.order_status,'')) IN ('cancelled','canceled','rejected') THEN
    IF NEW.items IS DISTINCT FROM OLD.items OR NEW.order_status IS DISTINCT FROM OLD.order_status THEN
      RAISE EXCEPTION 'ออเดอร์นี้ถูกยกเลิกแล้ว กรุณาเปิดบิลใหม่';
    END IF;
    RETURN NEW;
  END IF;
  SELECT coalesce(jsonb_agg(item),'[]'::jsonb), coalesce(sum(
    coalesce((item->>'price')::numeric,0) * coalesce((item->>'qty')::numeric,0)
  ),0) INTO v_items,v_subtotal FROM jsonb_array_elements(NEW.items) item
  WHERE lower(coalesce(item->>'status','pending')) NOT IN ('rejected','cancelled','canceled');
  IF v_subtotal < 0 THEN RAISE EXCEPTION 'ยอดอาหารไม่ถูกต้อง'; END IF;
  IF jsonb_array_length(v_items)=0 THEN NEW.order_status := 'cancelled'; END IF;
  NEW.subtotal := v_subtotal;
  v_old_amount := coalesce(OLD.subtotal,0);
  v_new_amount := CASE WHEN lower(coalesce(NEW.order_status,'')) IN ('cancelled','canceled','rejected')
    THEN 0 ELSE v_subtotal END;
  IF v_new_amount IS DISTINCT FROM v_old_amount OR NEW.items IS DISTINCT FROM OLD.items THEN
    IF v_session.session_status IN ('closed','cancelled')
       OR v_session.payment_status IN ('paid','verified') THEN
      RAISE EXCEPTION 'บิลนี้ปิดหรือชำระเงินแล้ว ไม่สามารถแก้รายการอาหารได้';
    END IF;
  END IF;
  IF v_new_amount IS DISTINCT FROM v_old_amount THEN
    UPDATE public.table_sessions SET gross_amount=greatest(coalesce(gross_amount,bill_amount,0)+v_new_amount-v_old_amount,0)
      WHERE id=v_session.id;
    IF NOT FOUND THEN RAISE EXCEPTION 'ไม่สามารถอัปเดตยอดบิลได้'; END IF;
  END IF;
  RETURN NEW;
END;
$function$
;
