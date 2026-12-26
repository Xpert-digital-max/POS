-- Apply after PR14. Existing paid/closed/pending-transfer bills remain unchanged.
ALTER TABLE public.menu_items ADD COLUMN percent_discount_allowed boolean NOT NULL DEFAULT true;
ALTER TABLE public.categories ADD COLUMN percent_discount_allowed boolean NOT NULL DEFAULT true;
ALTER TABLE public.table_sessions ADD COLUMN percent_discount_eligible_amount numeric,
 ADD COLUMN percent_discount_excluded_amount numeric,ADD COLUMN discount_eligibility jsonb;

CREATE OR REPLACE FUNCTION public.guard_percent_discount_rule() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF current_user NOT IN ('postgres','service_role','supabase_admin') AND
  (CASE WHEN TG_OP='INSERT' THEN NOT NEW.percent_discount_allowed ELSE NEW.percent_discount_allowed IS DISTINCT FROM OLD.percent_discount_allowed END) THEN
  RAISE EXCEPTION 'กรุณากำหนดสิทธิ์ลดเปอร์เซ็นต์ผ่านหน้าเจ้าของร้าน';
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_percent_discount_rule() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER guard_menu_percent_rule BEFORE INSERT OR UPDATE OF percent_discount_allowed ON public.menu_items FOR EACH ROW EXECUTE FUNCTION public.guard_percent_discount_rule();
CREATE TRIGGER guard_category_percent_rule BEFORE INSERT OR UPDATE OF percent_discount_allowed ON public.categories FOR EACH ROW EXECUTE FUNCTION public.guard_percent_discount_rule();
CREATE OR REPLACE FUNCTION public.calculate_table_bill_discount()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE changed boolean; o record; item jsonb; item_index integer; item_key text;
 menu_row record; item_allowed boolean; excluded numeric:=0; rule_snapshot jsonb:='{}'::jsonb; line_amount numeric; previous_rule jsonb;
BEGIN
 IF TG_OP='UPDATE' AND (OLD.session_status IN ('closed','cancelled','canceled')
    OR OLD.payment_status IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer')) THEN
   IF ROW(NEW.gross_amount,NEW.bill_amount,NEW.discount_type,NEW.discount_value,NEW.discount_category,NEW.discount_note,NEW.discount_amount,NEW.rounding_adjustment,NEW.percent_discount_eligible_amount,NEW.percent_discount_excluded_amount,NEW.discount_eligibility)
      IS DISTINCT FROM ROW(OLD.gross_amount,OLD.bill_amount,OLD.discount_type,OLD.discount_value,OLD.discount_category,OLD.discount_note,OLD.discount_amount,OLD.rounding_adjustment,OLD.percent_discount_eligible_amount,OLD.percent_discount_excluded_amount,OLD.discount_eligibility) THEN
     RAISE EXCEPTION 'บิลปิดแล้วหรืออยู่ระหว่างตรวจเงินโอน ไม่สามารถเปลี่ยนยอดได้';
   END IF;
   -- A cancelled transfer request returning to unpaid becomes mutable again.
   -- Recompute before it can be quoted/closed, and bump its amount revision.
   IF NOT (OLD.payment_status IN ('pending_review','waiting_transfer')
      AND NEW.payment_status NOT IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer')
      AND NEW.session_status NOT IN ('closed','cancelled','canceled')) THEN
     RETURN NEW;
   END IF;
 END IF;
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
     NEW.gross_amount:=NEW.bill_amount+OLD.discount_amount-OLD.rounding_adjustment;
   ELSE
     NEW.gross_amount:=coalesce(NEW.gross_amount,OLD.bill_amount+OLD.discount_amount-OLD.rounding_adjustment,0);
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
 -- Derive percentage eligibility on the server. Client-supplied flags are ignored.
 FOR o IN SELECT id,items,order_status FROM public.table_orders WHERE table_session_id=NEW.id AND vendor_id=NEW.vendor_id ORDER BY id LOOP
  IF lower(coalesce(o.order_status,'')) IN ('cancelled','canceled','rejected') THEN CONTINUE;END IF;
  item_index:=0;
  FOR item IN SELECT value FROM jsonb_array_elements(o.items) LOOP
   item_key:=o.id::text||':'||item_index::text;item_index:=item_index+1;
   IF lower(coalesce(item->>'status','pending')) IN ('rejected','cancelled','canceled') THEN CONTINUE;END IF;
   line_amount:=coalesce((item->>'price')::numeric,0)*coalesce((item->>'qty')::numeric,0);
   IF line_amount<0 OR line_amount::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'ยอดรายการอาหารไม่ถูกต้อง';END IF;
   SELECT m.percent_discount_allowed AND coalesce(c.percent_discount_allowed,true) allowed INTO menu_row
    FROM public.menu_items m LEFT JOIN public.categories c ON c.id=m.category_id AND c.vendor_id=m.vendor_id
    WHERE m.id::text=item->>'id' AND m.vendor_id=NEW.vendor_id;
   IF FOUND THEN item_allowed:=menu_row.allowed;
   ELSE
    previous_rule:=CASE WHEN TG_OP='UPDATE' THEN OLD.discount_eligibility->item_key ELSE NULL END;
    item_allowed:=CASE WHEN previous_rule->>'id' IS NOT DISTINCT FROM item->>'id' AND previous_rule->>'name' IS NOT DISTINCT FROM item->>'name' THEN coalesce((previous_rule->>'allowed')::boolean,true) ELSE true END;
   END IF;
   rule_snapshot:=rule_snapshot||jsonb_build_object(item_key,jsonb_build_object('id',item->>'id','name',item->>'name','allowed',item_allowed));
   IF NOT item_allowed THEN excluded:=excluded+line_amount;END IF;
  END LOOP;
 END LOOP;
 NEW.percent_discount_excluded_amount:=least(NEW.gross_amount,round(excluded,2));
 NEW.percent_discount_eligible_amount:=NEW.gross_amount-NEW.percent_discount_excluded_amount;
 NEW.discount_eligibility:=rule_snapshot;
 NEW.discount_amount:=least(NEW.gross_amount,round(CASE WHEN NEW.discount_type='percent'
   THEN NEW.percent_discount_eligible_amount*NEW.discount_value/100 ELSE NEW.discount_value END,2));
 NEW.bill_amount:=NEW.gross_amount-NEW.discount_amount;
 NEW.rounding_adjustment:=CASE WHEN NEW.discount_amount>0 THEN ceil(NEW.bill_amount)-NEW.bill_amount ELSE 0 END;
 NEW.bill_amount:=NEW.bill_amount+NEW.rounding_adjustment;
 IF TG_OP='UPDATE' THEN
   NEW.discount_revision:=OLD.discount_revision+CASE WHEN changed OR NEW.gross_amount IS DISTINCT FROM OLD.gross_amount OR NEW.bill_amount IS DISTINCT FROM OLD.bill_amount OR NEW.percent_discount_eligible_amount IS DISTINCT FROM OLD.percent_discount_eligible_amount OR NEW.discount_eligibility IS DISTINCT FROM OLD.discount_eligibility THEN 1 ELSE 0 END;
 END IF;
 RETURN NEW;
END; $$;


-- The legacy order trigger updates gross before the new row is visible. Refresh after
-- the row write as well so additions, removals and rejected items use the final items.
CREATE OR REPLACE FUNCTION public.refresh_order_percent_eligibility() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 UPDATE public.table_sessions SET discount_value=discount_value WHERE id=NEW.table_session_id AND vendor_id=NEW.vendor_id
  AND session_status NOT IN ('closed','cancelled','canceled','rejected')
  AND coalesce(payment_status,'unpaid') NOT IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer','credit');
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.refresh_order_percent_eligibility() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER zz_refresh_percent_eligibility AFTER INSERT OR UPDATE OF items,order_status ON public.table_orders FOR EACH ROW EXECUTE FUNCTION public.refresh_order_percent_eligibility();

CREATE OR REPLACE FUNCTION public.owner_set_percent_discount_rule(p_vendor text,p_target text,p_id uuid,p_allowed boolean,p_expected boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE current_allowed boolean; n integer;
BEGIN
 IF p_allowed IS NULL OR p_expected IS NULL OR p_target IS NULL OR p_target NOT IN ('item','category') THEN RAISE EXCEPTION 'ข้อมูลสิทธิ์ส่วนลดไม่ถูกต้อง';END IF;
 -- Match the existing order/checkout lock order: session first, then catalog row.
 PERFORM id FROM public.table_sessions WHERE vendor_id=p_vendor AND session_status NOT IN ('closed','cancelled','canceled','rejected')
  AND coalesce(payment_status,'unpaid') NOT IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer','credit') ORDER BY id FOR UPDATE;
 IF p_target='item' THEN
  SELECT percent_discount_allowed INTO current_allowed FROM public.menu_items WHERE id=p_id AND vendor_id=p_vendor FOR UPDATE;
 ELSE
  SELECT percent_discount_allowed INTO current_allowed FROM public.categories WHERE id=p_id AND vendor_id=p_vendor FOR UPDATE;
 END IF;
 IF NOT FOUND THEN RAISE EXCEPTION 'ไม่พบสินค้าหรือหมวดของร้านนี้';END IF;
 IF current_allowed IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'การตั้งค่าเปลี่ยนแล้ว กรุณาโหลดใหม่';END IF;
 IF p_target='item' THEN UPDATE public.menu_items SET percent_discount_allowed=p_allowed WHERE id=p_id AND vendor_id=p_vendor;
 ELSE UPDATE public.categories SET percent_discount_allowed=p_allowed WHERE id=p_id AND vendor_id=p_vendor;END IF;
 UPDATE public.table_sessions SET discount_value=discount_value WHERE vendor_id=p_vendor AND session_status NOT IN ('closed','cancelled','canceled','rejected')
  AND coalesce(payment_status,'unpaid') NOT IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer','credit');
 GET DIAGNOSTICS n=ROW_COUNT;
 RETURN jsonb_build_object('allowed',p_allowed,'refreshed_bills',n);
END $$;
REVOKE ALL ON FUNCTION public.owner_set_percent_discount_rule(text,text,uuid,boolean,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.owner_set_percent_discount_rule(text,text,uuid,boolean,boolean) TO service_role;

-- Moving an item to another subcategory can also change its effective percentage rule.
CREATE OR REPLACE FUNCTION public.refresh_moved_menu_percent_rule() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF NEW.category_id IS DISTINCT FROM OLD.category_id THEN
  UPDATE public.table_sessions SET discount_value=discount_value WHERE vendor_id=NEW.vendor_id AND session_status NOT IN ('closed','cancelled','canceled','rejected')
   AND coalesce(payment_status,'unpaid') NOT IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer','credit');
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.refresh_moved_menu_percent_rule() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER refresh_moved_menu_percent_rule AFTER UPDATE OF category_id ON public.menu_items FOR EACH ROW EXECUTE FUNCTION public.refresh_moved_menu_percent_rule();
UPDATE public.table_sessions SET discount_value=discount_value WHERE session_status NOT IN ('closed','cancelled','canceled','rejected')
 AND coalesce(payment_status,'unpaid') NOT IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer','credit');
NOTIFY pgrst,'reload schema';
