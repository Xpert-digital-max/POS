-- A regular shopper is never added to the staff approval queue by passive detection.
CREATE FUNCTION public.staff_probe_line(p_vendor text,p_channel text,p_uid text,p_issue boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE m public.vendor_staff_members;
BEGIN
 IF p_channel!~'^[0-9]{5,20}$' OR p_uid!~'^U[0-9a-fA-F]{32}$' THEN RAISE EXCEPTION 'ข้อมูลบัญชี LINE ไม่ถูกต้อง';END IF;
 IF EXISTS(SELECT 1 FROM public.vendors WHERE id=p_vendor AND line_owner_uid=p_uid) THEN RETURN jsonb_build_object('state','owner','vendor_id',p_vendor);END IF;
 SELECT x.* INTO m FROM public.vendor_staff_members x JOIN public.branches b ON b.id=x.branch_id AND b.merchant_id=x.vendor_id
 WHERE x.vendor_id=p_vendor AND x.channel_id=p_channel AND x.line_uid=p_uid AND x.active AND coalesce(b.is_active,true);
 IF NOT FOUND THEN RETURN jsonb_build_object('state','unavailable');END IF;
 IF p_issue THEN RETURN public.staff_exchange_line(p_vendor,p_channel,p_uid,m.line_name);END IF;
 RETURN jsonb_build_object('state','available','vendor_id',m.vendor_id,'branch_id',m.branch_id,'role',m.role,'employee_name',m.employee_name,'permissions',m.permissions);
END $$;
REVOKE ALL ON FUNCTION public.staff_probe_line(text,text,text,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.staff_probe_line(text,text,text,boolean) TO service_role;
NOTIFY pgrst,'reload schema';
