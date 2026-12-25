-- A forced, caught exception rolls back every fixture and test write.
DO $$
DECLARE t record; sid uuid; oid uuid; sibling uuid; r json; amount numeric; n integer;
BEGIN
  BEGIN
    SELECT rt.* INTO t FROM public.restaurant_tables rt JOIN public.vendors v ON v.id=rt.vendor_id
      WHERE v.is_subscription_active AND (v.subscription_expires_at IS NULL OR v.subscription_expires_at>now()) LIMIT 1;
    IF t.id IS NULL THEN RAISE EXCEPTION 'No eligible fixture table'; END IF;
    SET LOCAL ROLE anon;
    INSERT INTO public.table_sessions(vendor_id,branch_id,table_id) VALUES(t.vendor_id,t.branch_id,NULL) RETURNING id INTO sid;
    r:=public.add_table_order(sid,'[{"name":"TEST A","price":50,"qty":2},{"name":"TEST B","price":60,"qty":1}]',160);
    IF (r->>'success')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'fixture insert failed: %',r; END IF;
    oid:=(r->>'order_id')::uuid;
    UPDATE public.table_orders SET items=jsonb_set(items,'{1,status}','"rejected"'),order_status='preparing' WHERE id=oid;
    SELECT bill_amount INTO amount FROM public.table_sessions WHERE id=sid;
    IF amount<>100 THEN RAISE EXCEPTION 'partial reject expected 100 got %',amount; END IF;
    UPDATE public.table_orders SET items=items WHERE id=oid;
    SELECT bill_amount INTO amount FROM public.table_sessions WHERE id=sid;
    IF amount<>100 THEN RAISE EXCEPTION 'repeat deducted twice'; END IF;
    r:=public.add_table_order(sid,'[{"name":"SIBLING","price":25,"qty":1}]',25);
    sibling:=(r->>'order_id')::uuid;
    r:=public.cancel_table_order(oid);
    SELECT bill_amount INTO amount FROM public.table_sessions WHERE id=sid;
    IF amount<>25 OR (r->>'success')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'whole cancel double deducted % %',amount,r; END IF;
    r:=public.cancel_table_order(sibling);
    r:=public.add_table_order(sid,'[{"name":"TEST C","price":35,"qty":2}]',70);oid:=(r->>'order_id')::uuid;
    UPDATE public.table_orders SET items=jsonb_set(items,'{0,status}','"rejected"') WHERE id=oid;
    SELECT bill_amount INTO amount FROM public.table_sessions WHERE id=sid;
    SELECT count(*) INTO n FROM public.table_orders WHERE id=oid AND order_status='cancelled';
    IF amount<>0 OR n<>1 THEN RAISE EXCEPTION 'all rejected failed'; END IF;
    r:=public.add_table_order(sid,'[{"name":"TEST D","price":25,"qty":1}]',25);oid:=(r->>'order_id')::uuid;
    r:=public.update_table_order_status(oid,'cancelled');
    SELECT bill_amount INTO amount FROM public.table_sessions WHERE id=sid;
    IF amount<>0 THEN RAISE EXCEPTION 'status RPC cancellation failed'; END IF;
    r:=public.add_table_order(sid,'[{"name":"TEST E","price":40,"qty":1}]',40);oid:=(r->>'order_id')::uuid;
    UPDATE public.table_sessions SET payment_status='verified' WHERE id=sid;
    BEGIN
      UPDATE public.table_orders SET items=jsonb_set(items,'{0,status}','"rejected"') WHERE id=oid;
      RAISE EXCEPTION USING ERRCODE='ZX002',MESSAGE='Paid bill edit was allowed';
    EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
    END;
    RAISE EXCEPTION USING ERRCODE='ZX001',MESSAGE='All billing tests passed; roll back fixtures';
  EXCEPTION WHEN SQLSTATE 'ZX001' THEN NULL;
  END;
END;
$$;
