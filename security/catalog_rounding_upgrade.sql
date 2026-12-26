-- Paid/closed/in-flight transfer bills are not repriced.
ALTER TABLE public.table_sessions ADD COLUMN rounding_adjustment numeric NOT NULL DEFAULT 0;
CREATE OR REPLACE FUNCTION public.calculate_table_bill_discount()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE changed boolean;
BEGIN
 IF TG_OP='UPDATE' AND (OLD.session_status IN ('closed','cancelled','canceled')
    OR OLD.payment_status IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer')) THEN
   IF ROW(NEW.gross_amount,NEW.bill_amount,NEW.discount_type,NEW.discount_value,NEW.discount_category,NEW.discount_note,NEW.discount_amount,NEW.rounding_adjustment)
      IS DISTINCT FROM ROW(OLD.gross_amount,OLD.bill_amount,OLD.discount_type,OLD.discount_value,OLD.discount_category,OLD.discount_note,OLD.discount_amount,OLD.rounding_adjustment) THEN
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
 NEW.discount_amount:=least(NEW.gross_amount,round(CASE WHEN NEW.discount_type='percent'
   THEN NEW.gross_amount*NEW.discount_value/100 ELSE NEW.discount_value END,2));
 NEW.bill_amount:=NEW.gross_amount-NEW.discount_amount;
 NEW.rounding_adjustment:=CASE WHEN NEW.discount_amount>0 THEN ceil(NEW.bill_amount)-NEW.bill_amount ELSE 0 END;
 NEW.bill_amount:=NEW.bill_amount+NEW.rounding_adjustment;
 IF TG_OP='UPDATE' THEN
   NEW.discount_revision:=OLD.discount_revision+CASE WHEN changed OR NEW.gross_amount IS DISTINCT FROM OLD.gross_amount OR NEW.bill_amount IS DISTINCT FROM OLD.bill_amount THEN 1 ELSE 0 END;
 END IF;
 RETURN NEW;
END; $$;

-- Reprice only mutable unpaid discounted bills; the revision bump rejects old checkout snapshots.
UPDATE public.table_sessions SET discount_value=discount_value
 WHERE session_status NOT IN ('closed','cancelled','canceled')
 AND payment_status NOT IN ('paid','verified','paid_cash','paid_transfer','pending_review','waiting_transfer')
 AND discount_value>0;

CREATE TABLE public.main_categories (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 vendor_id text NOT NULL REFERENCES public.vendors(id) ON DELETE CASCADE,
 name text NOT NULL CHECK(length(btrim(name)) BETWEEN 1 AND 80),
 sort_order integer NOT NULL DEFAULT 0 CHECK(sort_order BETWEEN 0 AND 10000),
 created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(id,vendor_id), UNIQUE(vendor_id,name)
);
ALTER TABLE public.main_categories ENABLE ROW LEVEL SECURITY;
CREATE POLICY catalog_main_public_read ON public.main_categories FOR SELECT TO anon,authenticated USING(true);
REVOKE ALL ON public.main_categories FROM PUBLIC;
GRANT SELECT ON public.main_categories TO anon,authenticated;
GRANT ALL ON public.main_categories TO service_role;
REVOKE INSERT,UPDATE,DELETE ON public.main_categories FROM anon,authenticated;
ALTER TABLE public.categories ADD COLUMN main_category_id uuid;
ALTER TABLE public.categories ADD CONSTRAINT categories_main_same_vendor
 FOREIGN KEY(main_category_id,vendor_id) REFERENCES public.main_categories(id,vendor_id) ON DELETE NO ACTION DEFERRABLE INITIALLY IMMEDIATE;
ALTER TABLE public.categories ADD CONSTRAINT categories_main_requires_vendor CHECK(main_category_id IS NULL OR vendor_id IS NOT NULL);
CREATE INDEX categories_main_vendor_idx ON public.categories(vendor_id,main_category_id);

-- Keep legacy category edits working, but only the validated server endpoint can
-- change the newly introduced parent link. No new anonymous write privilege.
CREATE OR REPLACE FUNCTION public.guard_category_main_assignment()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE changed boolean;
BEGIN
 changed:=CASE WHEN TG_OP='INSERT' THEN NEW.main_category_id IS NOT NULL
   ELSE NEW.main_category_id IS DISTINCT FROM OLD.main_category_id END;
 IF changed AND current_user NOT IN ('postgres','service_role','supabase_admin') THEN
   RAISE EXCEPTION 'กรุณาจัดหมวดหลักผ่านหน้าจัดการของเจ้าของร้าน';
 END IF;
 RETURN NEW;
END; $$;
CREATE TRIGGER trg_guard_category_main BEFORE INSERT OR UPDATE OF main_category_id
 ON public.categories FOR EACH ROW EXECUTE FUNCTION public.guard_category_main_assignment();
NOTIFY pgrst, 'reload schema';
