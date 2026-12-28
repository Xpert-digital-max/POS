// Auth uses the existing opaque owner-session token, verified server-side.
export function createCatalogHandler({url,key,fetcher=fetch}) {
 const origins=['https://xpert-digital-max.github.io'];
 const uuid=v=>typeof v==='string'&&/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v);
 return async function handler(request) {
  const origin=request.headers.get('origin');
  const cors={'Access-Control-Allow-Origin':origins.includes(origin)?origin:origins[0],'Access-Control-Allow-Headers':'apikey,authorization,content-type','Access-Control-Allow-Methods':'POST,OPTIONS','Vary':'Origin'};
  const json=(status,value)=>new Response(JSON.stringify(value),{status,headers:{...cors,'Content-Type':'application/json'}});
  if(origin&&!origins.includes(origin))return json(403,{error:'ORIGIN_NOT_ALLOWED'});
  if(request.method==='OPTIONS')return new Response(null,{status:204,headers:cors});
  if(request.method!=='POST')return json(405,{error:'METHOD_NOT_ALLOWED'});
  if(!url||!key)return json(503,{error:'SERVER_NOT_CONFIGURED'});
  try {
   const raw=await request.text();if(raw.length>16000)return json(413,{error:'REQUEST_TOO_LARGE'});
   const body=JSON.parse(raw);
   if(!uuid(body.owner_token)&&!uuid(body.staff_token)&&!(uuid(body.branch_id)&&typeof body.cashier_pin==='string'))return json(401,{error:'กรุณาเข้าสู่ระบบใหม่'});
   const headers={'apikey':key,'Authorization':'Bearer '+key,'Content-Type':'application/json','Prefer':'return=representation'};
   let vendorId;
   if(uuid(body.owner_token)){
    const auth=await fetcher(url+'/rest/v1/rpc/owner_get_vendor',{method:'POST',headers,body:JSON.stringify({p_token:body.owner_token})});
    const vendor=auth.ok?await auth.json():null;if(!vendor?.id)return json(401,{error:'กรุณาเข้าสู่ระบบเจ้าของร้านใหม่'});vendorId=vendor.id;
   }else{
    const auth=await fetcher(url+'/rest/v1/rpc/staff_mobile_dispatch',{method:'POST',headers,body:JSON.stringify({p_auth:{staff_token:body.staff_token,branch_id:body.branch_id,cashier_pin:body.cashier_pin},p_action:'authorize',p_data:{permission:'manage_menu'}})});
    const ctx=await auth.json();if(!auth.ok)return json(403,{error:ctx.message||'ไม่มีสิทธิ์จัดการเมนู'});vendorId=ctx.vendor_id;
   }
   async function rest(table,params,method='GET',data){
    const endpoint=new URL(url+'/rest/v1/'+table);for(const [k,v]of Object.entries(params))endpoint.searchParams.set(k,v);
    const result=await fetcher(endpoint.toString(),{method,headers,body:data===undefined?undefined:JSON.stringify(data)});
    if(!result.ok){let detail={};try{detail=await result.json();}catch(e){}
     const code=detail.code;throw Object.assign(Error(code==='P0001'?detail.message:code==='23505'?'มีชื่อหมวดนี้แล้ว':code==='23503'?'ต้องย้ายหมวดย่อยออกก่อนลบหมวดหลัก':'บันทึกหมวดไม่สำเร็จ'),{status:code==='23505'||code==='23503'?409:400});}
    return result.status===204?[]:await result.json();
   }
   const own=async(table,id)=>{if(!uuid(id))throw Object.assign(Error('รหัสหมวดไม่ถูกต้อง'),{status:400});const rows=await rest(table,{id:'eq.'+id,vendor_id:'eq.'+vendorId,select:'id'});if(!rows.length)throw Object.assign(Error('ไม่พบหมวดของร้านนี้'),{status:404});};
   let result;
   if(body.action==='create_main'||body.action==='rename_main'){
    const name=String(body.name||'').trim();if(!name||name.length>80)return json(400,{error:'ชื่อหมวดต้องยาว 1–80 ตัวอักษร'});
    if(body.action==='create_main')result=await rest('main_categories',{},'POST',{vendor_id:vendorId,name});
    else{await own('main_categories',body.id);result=await rest('main_categories',{id:'eq.'+body.id,vendor_id:'eq.'+vendorId},'PATCH',{name});}
   }else if(body.action==='delete_main'){
    await own('main_categories',body.id);result=await rest('main_categories',{id:'eq.'+body.id,vendor_id:'eq.'+vendorId},'DELETE');
   }else if(body.action==='set_timed_category'){
    if(!uuid(body.id)||typeof body.enabled!=='boolean'||typeof body.expected!=='boolean')return json(400,{error:'ข้อมูลหมวดจับเวลาไม่ถูกต้อง'});
    result=await rest('rpc/owner_set_timed_main_category',{},'POST',{p_vendor:vendorId,p_id:body.id,p_enabled:body.enabled,p_expected:body.expected});
   }else if(body.action==='set_percent_rule'){
    if(!uuid(body.id)||!['item','category'].includes(body.target)||typeof body.allowed!=='boolean'||typeof body.expected!=='boolean')return json(400,{error:'ข้อมูลสิทธิ์ส่วนลดไม่ถูกต้อง'});
    result=await rest('rpc/owner_set_percent_discount_rule',{},'POST',{p_vendor:vendorId,p_target:body.target,p_id:body.id,p_allowed:body.allowed,p_expected:body.expected});
   }else if(body.action==='assign_sub'){
    await own('categories',body.id);if(body.main_id!==null)await own('main_categories',body.main_id);
    if(body.expected_main_id!==null&&!uuid(body.expected_main_id))return json(400,{error:'ข้อมูลหมวดเดิมไม่ถูกต้อง'});
    result=await rest('categories',{id:'eq.'+body.id,vendor_id:'eq.'+vendorId,main_category_id:body.expected_main_id===null?'is.null':'eq.'+body.expected_main_id},'PATCH',{main_category_id:body.main_id});
    if(!result.length)return json(409,{error:'หมวดนี้มีการเปลี่ยนแปลง กรุณาโหลดใหม่'});
   }else return json(400,{error:'UNKNOWN_ACTION'});
   return json(200,{success:true,data:result});
  }catch(e){return json(e.status||400,{error:e instanceof SyntaxError?'ข้อมูลไม่ถูกต้อง':e.message||'บันทึกไม่สำเร็จ'});}
 };
}
