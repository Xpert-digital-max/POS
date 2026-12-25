-- Keep existing RLS and callers; execute as the caller, without new privileges.
CREATE OR REPLACE FUNCTION public.sync_table_order_bill_on_update()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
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
    UPDATE public.table_sessions SET bill_amount=greatest(coalesce(bill_amount,0)+v_new_amount-v_old_amount,0)
      WHERE id=v_session.id;
    IF NOT FOUND THEN RAISE EXCEPTION 'ไม่สามารถอัปเดตยอดบิลได้'; END IF;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER trg_sync_table_order_bill
BEFORE UPDATE OF items,order_status ON public.table_orders
FOR EACH ROW EXECUTE FUNCTION public.sync_table_order_bill_on_update();

CREATE OR REPLACE FUNCTION public.cancel_table_order(p_order_id uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_order RECORD;
    v_session RECORD;
    v_new_bill numeric;
BEGIN
    -- Lock Order
    SELECT *
    INTO v_order
    FROM public.table_orders
    WHERE id = p_order_id
    FOR UPDATE;

    IF v_order.id IS NULL THEN
        RETURN json_build_object(
            'success', false,
            'message', 'ไม่พบออเดอร์'
        );
    END IF;

    IF v_order.order_status = 'cancelled' THEN
        RETURN json_build_object(
            'success', false,
            'message', 'ออเดอร์นี้ถูกยกเลิกแล้ว'
        );
    END IF;

    IF v_order.order_status = 'served' THEN
        RETURN json_build_object(
            'success', false,
            'message', 'ออเดอร์ที่เสิร์ฟแล้วไม่สามารถยกเลิกได้'
        );
    END IF;

    -- Lock Session
    SELECT *
    INTO v_session
    FROM public.table_sessions
    WHERE id = v_order.table_session_id
    FOR UPDATE;

    IF v_session.id IS NULL THEN
        RETURN json_build_object(
            'success', false,
            'message', 'ไม่พบ Session ของออเดอร์'
        );
    END IF;

    IF v_session.session_status IN ('closed', 'cancelled') THEN
        RETURN json_build_object(
            'success', false,
            'message', 'Session นี้ปิดแล้ว ไม่สามารถยกเลิกออเดอร์ได้'
        );
    END IF;

    IF v_session.payment_status = 'paid' THEN
        RETURN json_build_object(
            'success', false,
            'message', 'บิลนี้ชำระเงินแล้ว ไม่สามารถยกเลิกออเดอร์ได้'
        );
    END IF;

    -- ยกเลิก Order
    UPDATE public.table_orders
    SET order_status = 'cancelled'
    WHERE id = v_order.id;

    -- The order trigger adjusts the session exactly once in this transaction.
    SELECT bill_amount INTO v_new_bill FROM public.table_sessions WHERE id=v_session.id;

    RETURN json_build_object(
        'success', true,
        'order_id', v_order.id,
        'session_id', v_session.id,
        'order_status', 'cancelled',
        'cancelled_subtotal', v_order.subtotal,
        'bill_amount', v_new_bill
    );
END;
$function$;
