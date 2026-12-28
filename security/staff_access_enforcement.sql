-- Apply LAST, after the new frontend and Edge Functions are live.
-- Old public financial RPCs must not bypass staff permissions or slip verification.
DO $$DECLARE f record;BEGIN
 FOR f IN SELECT p.oid::regprocedure signature FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.proname IN('staff_set_bill_discount','staff_close_bill_snapshot','staff_close_table_session','close_table_session','staff_cancel_empty_table_session','consume_quota_and_close_table','update_table_order_status','cancel_table_order') LOOP
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC,anon,authenticated',f.signature);
  EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role',f.signature);
 END LOOP;
END $$;
CREATE FUNCTION public.guard_line_staff_writes() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE v text;enabled boolean;
BEGIN
 IF current_user IN('postgres','service_role','supabase_admin') THEN IF TG_OP='DELETE' THEN RETURN OLD;ELSE RETURN NEW;END IF;END IF;
 v:=CASE WHEN TG_OP='DELETE' THEN OLD.vendor_id ELSE NEW.vendor_id END;
 SELECT staff_line_login_only INTO enabled FROM public.vendors WHERE id=v;
 IF TG_TABLE_NAME='table_sessions' THEN
  IF TG_OP<>'UPDATE' THEN RAISE EXCEPTION 'เปิดโต๊ะผ่าน QR หรือระบบพนักงาน';END IF;
  IF NEW.vendor_id IS DISTINCT FROM OLD.vendor_id OR NEW.branch_id IS DISTINCT FROM OLD.branch_id OR NEW.table_id IS DISTINCT FROM OLD.table_id THEN RAISE EXCEPTION 'ไม่อนุญาตให้ย้ายข้อมูลบิล';END IF;
  IF NEW.session_status IS DISTINCT FROM OLD.session_status AND NEW.session_status IN('closed','cancelled','canceled','rejected') OR NEW.payment_status IS DISTINCT FROM OLD.payment_status AND NEW.payment_status IN('paid','verified','paid_cash','paid_transfer','credit') THEN RAISE EXCEPTION 'รับเงินหรือปิดโต๊ะผ่านสิทธิ์แคชเชียร์เท่านั้น';END IF;
  IF OLD.session_status IN('closed','cancelled','canceled','rejected') AND NEW IS DISTINCT FROM OLD THEN RAISE EXCEPTION 'บิลนี้ปิดแล้ว';END IF;
  IF enabled AND (to_jsonb(NEW)-ARRAY['session_status','payment_status','payment_method','updated_at']) IS DISTINCT FROM (to_jsonb(OLD)-ARRAY['session_status','payment_status','payment_method','updated_at']) THEN RAISE EXCEPTION 'แก้ยอดบิลผ่านระบบพนักงานเท่านั้น';END IF;
 ELSE
  IF enabled THEN RAISE EXCEPTION 'ร้านนี้ใช้สิทธิ์พนักงาน LINE กรุณาเข้าสู่ระบบ';END IF;
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD;ELSE RETURN NEW;END IF;
END $$;
CREATE TRIGGER guard_line_staff_sessions BEFORE INSERT OR UPDATE OR DELETE ON public.table_sessions FOR EACH ROW EXECUTE FUNCTION public.guard_line_staff_writes();
CREATE TRIGGER guard_line_staff_menu BEFORE INSERT OR UPDATE OR DELETE ON public.menu_items FOR EACH ROW EXECUTE FUNCTION public.guard_line_staff_writes();
CREATE TRIGGER guard_line_staff_categories BEFORE INSERT OR UPDATE OR DELETE ON public.categories FOR EACH ROW EXECUTE FUNCTION public.guard_line_staff_writes();
CREATE TRIGGER guard_line_staff_main_categories BEFORE INSERT OR UPDATE OR DELETE ON public.main_categories FOR EACH ROW EXECUTE FUNCTION public.guard_line_staff_writes();
CREATE TRIGGER guard_line_staff_tables BEFORE INSERT OR UPDATE OR DELETE ON public.restaurant_tables FOR EACH ROW EXECUTE FUNCTION public.guard_line_staff_writes();
CREATE TRIGGER guard_line_staff_orders BEFORE UPDATE OR DELETE ON public.table_orders FOR EACH ROW EXECUTE FUNCTION public.guard_line_staff_writes();
REVOKE ALL ON FUNCTION public.guard_line_staff_writes() FROM PUBLIC,anon,authenticated;
NOTIFY pgrst,'reload schema';
