ALTER TABLE public.menu_items ADD COLUMN archived_at timestamptz;
ALTER TABLE public.categories ADD COLUMN archived_at timestamptz;
CREATE FUNCTION public.staff_filter_ids(p_query jsonb) RETURNS uuid[] LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE value text;ids uuid[];
BEGIN
 value:=p_query->>'id';IF value LIKE 'eq.%' THEN ids:=ARRAY[substring(value FROM 4)::uuid];
 ELSIF value LIKE 'in.(%)' THEN ids:=string_to_array(substring(value FROM 5 FOR length(value)-5),',')::uuid[];
 ELSE RAISE EXCEPTION 'ต้องระบุรหัสรายการที่ต้องการแก้';END IF;
 IF cardinality(ids) NOT BETWEEN 1 AND 500 OR array_position(ids,NULL) IS NOT NULL THEN RAISE EXCEPTION 'รหัสรายการไม่ถูกต้อง';END IF;RETURN ids;
END $$;
CREATE FUNCTION public.staff_catalog_mutation(p_context jsonb,p_data jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE resource text:=p_data->>'resource';method text:=p_data->>'method';vendor text:=p_context->>'vendor_id';query jsonb:=coalesce(p_data->'query','{}');payload jsonb:=p_data->'body';rows jsonb;value jsonb;result jsonb:='[]';ids uuid[];m public.menu_items;cat public.categories;v_name text;v_price numeric;v_category uuid;flag boolean;k text;counted integer:=0;
BEGIN
 PERFORM public.staff_require(p_context,'manage_menu');
 IF resource NOT IN('menu_items','categories') OR method NOT IN('POST','PATCH','DELETE') THEN RAISE EXCEPTION 'คำสั่งจัดการเมนูไม่ถูกต้อง';END IF;
 IF query?'vendor_id' AND query->>'vendor_id'<>'eq.'||vendor THEN RAISE EXCEPTION 'ไม่ใช่ข้อมูลของร้านนี้';END IF;
 FOR k IN SELECT jsonb_object_keys(query) LOOP IF k NOT IN('id','vendor_id','select','columns') THEN RAISE EXCEPTION 'เงื่อนไขจัดการเมนูไม่ถูกต้อง';END IF;END LOOP;
 PERFORM id FROM public.table_sessions WHERE vendor_id=vendor AND session_status NOT IN('closed','cancelled','canceled','rejected') ORDER BY id FOR UPDATE;
 IF method='POST' THEN rows:=CASE WHEN jsonb_typeof(payload)='array' THEN payload ELSE jsonb_build_array(payload) END;
  IF jsonb_array_length(rows) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'รายการเมนูมากเกินไป กรุณาแบ่งนำเข้า';END IF;
 ELSE ids:=public.staff_filter_ids(query);
  SELECT count(*) INTO counted FROM (SELECT id FROM public.menu_items WHERE resource='menu_items' AND id=ANY(ids) AND vendor_id=vendor AND archived_at IS NULL UNION ALL SELECT id FROM public.categories WHERE resource='categories' AND id=ANY(ids) AND vendor_id=vendor AND archived_at IS NULL)x;
  IF counted<>cardinality(ids) THEN RAISE EXCEPTION 'ข้อมูลเมนูเปลี่ยนหรือไม่ใช่ของร้านนี้ กรุณาโหลดใหม่';END IF;
  rows:=to_jsonb(ids);
 END IF;
 FOR value IN SELECT v FROM jsonb_array_elements(rows) v LOOP
  IF method='POST' THEN
   IF value?'vendor_id' AND value->>'vendor_id'<>vendor THEN RAISE EXCEPTION 'ข้อมูลเมนูไม่ตรงร้าน';END IF;
   payload:=value;
  ELSE
   IF resource='menu_items' THEN SELECT * INTO m FROM public.menu_items WHERE id=(value#>>'{}')::uuid AND vendor_id=vendor FOR UPDATE;
   ELSE SELECT * INTO cat FROM public.categories WHERE id=(value#>>'{}')::uuid AND vendor_id=vendor FOR UPDATE;END IF;
   payload:=coalesce(p_data->'body','{}');
  END IF;
  IF method='DELETE' THEN
   IF resource='menu_items' THEN UPDATE public.menu_items SET is_available=false,archived_at=now() WHERE id=m.id RETURNING * INTO m;result:=result||jsonb_build_array(to_jsonb(m));
   ELSE
    IF EXISTS(SELECT 1 FROM public.menu_items WHERE category_id=cat.id AND vendor_id=vendor AND archived_at IS NULL) THEN RAISE EXCEPTION 'หมวดนี้ยังมีสินค้า ให้ย้ายหรือลบสินค้าก่อน';END IF;
    UPDATE public.categories SET archived_at=now() WHERE id=cat.id RETURNING * INTO cat;result:=result||jsonb_build_array(to_jsonb(cat));
   END IF;
  ELSE
   FOR k IN SELECT jsonb_object_keys(payload) LOOP IF k NOT IN('vendor_id','name','price','category_id','options','image_url','is_available','percent_discount_allowed','main_category_id') THEN RAISE EXCEPTION 'ข้อมูลเมนูไม่ถูกต้อง: %',k;END IF;END LOOP;
   v_name:=btrim(CASE WHEN payload?'name' OR method='POST' THEN payload->>'name' WHEN resource='menu_items' THEN m.name ELSE cat.name END);
   IF v_name IS NULL OR length(v_name) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'ชื่อเมนูหรือหมวดไม่ถูกต้อง';END IF;
   IF resource='menu_items' THEN
    v_price:=CASE WHEN method='POST' THEN coalesce((payload->>'price')::numeric,0) WHEN payload?'price' THEN (payload->>'price')::numeric ELSE m.price END;
    v_category:=CASE WHEN payload?'category_id' OR method='POST' THEN nullif(payload->>'category_id','')::uuid ELSE m.category_id END;
    IF v_price IS NULL OR v_price<0 OR v_price>10000000 OR v_price::text IN('NaN','Infinity','-Infinity') OR round(v_price,2)<>v_price THEN RAISE EXCEPTION 'ราคาต้องเป็นจำนวนไม่ติดลบและไม่เกินสองตำแหน่ง';END IF;
    IF v_category IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.categories WHERE id=v_category AND vendor_id=vendor AND archived_at IS NULL) THEN RAISE EXCEPTION 'หมวดสินค้าไม่ตรงร้านหรือปิดใช้แล้ว';END IF;
    IF length(coalesce(payload->>'options',''))>30000 OR length(coalesce(payload->>'image_url',''))>2000 THEN RAISE EXCEPTION 'ตัวเลือกหรือรูปภาพยาวเกินไป';END IF;
    IF method='POST' THEN
     INSERT INTO public.menu_items(vendor_id,name,price,category_id,options,image_url,is_available,percent_discount_allowed)VALUES(vendor,v_name,v_price,v_category,payload->>'options',payload->>'image_url',coalesce((payload->>'is_available')::boolean,true),coalesce((payload->>'percent_discount_allowed')::boolean,true))RETURNING * INTO m;
    ELSE
     flag:=m.percent_discount_allowed;
     UPDATE public.menu_items SET name=v_name,price=v_price,category_id=v_category,options=CASE WHEN payload?'options' THEN payload->>'options' ELSE options END,image_url=CASE WHEN payload?'image_url' THEN payload->>'image_url' ELSE image_url END,is_available=CASE WHEN payload?'is_available' THEN (payload->>'is_available')::boolean ELSE is_available END WHERE id=m.id RETURNING * INTO m;
     IF payload?'percent_discount_allowed' OR payload?'category_id' THEN PERFORM public.owner_set_percent_discount_rule(vendor,'item',m.id,coalesce((payload->>'percent_discount_allowed')::boolean,flag),flag);END IF;
    END IF;
    result:=result||jsonb_build_array(to_jsonb(m));
   ELSE
    v_category:=CASE WHEN payload?'main_category_id' OR method='POST' THEN nullif(payload->>'main_category_id','')::uuid ELSE cat.main_category_id END;
    IF v_category IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.main_categories WHERE id=v_category AND vendor_id=vendor) THEN RAISE EXCEPTION 'หมวดหลักไม่ตรงร้าน';END IF;
    IF method='POST' THEN INSERT INTO public.categories(vendor_id,name,main_category_id,percent_discount_allowed)VALUES(vendor,v_name,v_category,coalesce((payload->>'percent_discount_allowed')::boolean,true))RETURNING * INTO cat;
    ELSE
     flag:=cat.percent_discount_allowed;UPDATE public.categories SET name=v_name,main_category_id=v_category WHERE id=cat.id RETURNING * INTO cat;
     IF payload?'percent_discount_allowed' THEN PERFORM public.owner_set_percent_discount_rule(vendor,'category',cat.id,(payload->>'percent_discount_allowed')::boolean,flag);END IF;
    END IF;
    result:=result||jsonb_build_array(to_jsonb(cat));
   END IF;
  END IF;
 END LOOP;
 PERFORM public.staff_log(p_context,'catalog_'||lower(method),NULL,jsonb_build_object('resource',resource,'ids',(SELECT jsonb_agg(x->'id')FROM jsonb_array_elements(result)x)));
 RETURN result;
END $$;
