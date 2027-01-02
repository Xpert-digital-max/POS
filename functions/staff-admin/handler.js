// Every business RPC re-reads current membership and permissions; browser roles are ignored.
export function createStaffHandler({url,key,channelId='2011794866',fetcher=fetch,now=()=>Date.now()}){
 const allowedOrigin='https://xpert-digital-max.github.io';
 return async req=>{
  const cors={'Access-Control-Allow-Origin':allowedOrigin,'Access-Control-Allow-Headers':'content-type,apikey,authorization','Access-Control-Allow-Methods':'POST,OPTIONS','Vary':'Origin'};
  const json=(status,data)=>new Response(JSON.stringify(data),{status,headers:{...cors,'Content-Type':'application/json','Cache-Control':'no-store'}});
  if(req.headers.get('origin')&&req.headers.get('origin')!==allowedOrigin)return json(403,{error:'ORIGIN_NOT_ALLOWED'});
  if(req.method==='OPTIONS')return new Response(null,{status:204,headers:cors});
  if(req.method!=='POST')return json(405,{error:'METHOD_NOT_ALLOWED'});
  if(!url||!key)return json(503,{error:'SERVER_NOT_CONFIGURED'});
  const serverHeaders={apikey:key,Authorization:'Bearer '+key,'Content-Type':'application/json'};
  async function rpc(name,args){const r=await fetcher(url+'/rest/v1/rpc/'+name,{method:'POST',headers:serverHeaders,body:JSON.stringify(args),signal:AbortSignal.timeout(15000)});const value=await r.json();if(!r.ok)throw Error(value.code==='P0001'?value.message:'ทำรายการไม่สำเร็จ กรุณาโหลดข้อมูลใหม่');return value;}
  try{
   const raw=await req.text();if(raw.length>2000000)return json(413,{error:'REQUEST_TOO_LARGE'});const b=JSON.parse(raw);
   const auth={owner_token:b.owner_token,staff_token:b.staff_token,branch_id:b.branch_id,cashier_pin:b.cashier_pin};
   if(b.action==='line_login'||b.action==='staff_probe'){
    if(typeof b.id_token!=='string'||!b.id_token||b.id_token.length>16000||typeof b.vendor_id!=='string'||b.vendor_id.length>80)return json(400,{error:'ตรวจข้อมูล LINE และร้านค้า'});
    const r=await fetcher('https://api.line.me/oauth2/v2.1/verify',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:new URLSearchParams({id_token:b.id_token,client_id:channelId}),redirect:'error',signal:AbortSignal.timeout(10000)});
    if(!r.ok)return json(401,{error:'กรุณาเข้า LINE ใหม่'});const c=await r.json();
    if(c.iss!=='https://access.line.me'||String(c.aud)!==channelId||!/^U[0-9a-f]{32}$/i.test(c.sub||'')||!Number.isFinite(c.exp)||c.exp*1000<=now())return json(401,{error:'กรุณาเข้า LINE ใหม่'});
    if(b.action==='staff_probe')return json(200,{success:true,data:await rpc('staff_probe_line',{p_vendor:b.vendor_id,p_channel:channelId,p_uid:c.sub,p_issue:b.issue_session===true})});
    const result=await rpc('staff_exchange_line',{p_vendor:b.vendor_id,p_channel:channelId,p_uid:c.sub,p_name:String(c.name||'บัญชี LINE').slice(0,100)});return json(200,{success:true,data:result});
   }
   if(b.action==='people'){
    if(typeof b.owner_token!=='string')return json(401,{error:'เฉพาะเจ้าของร้านเท่านั้น'});
    return json(200,{success:true,data:await rpc('staff_manage_people',{p_owner:b.owner_token,p_action:b.operation,p_data:b.data||{},p_channel:channelId})});
   }
   if(b.action==='context')return json(200,{success:true,data:await rpc('staff_auth_context',{p_auth:auth})});
   if(b.action==='logout')return json(200,{success:true,data:await rpc('staff_end_session',{p_token:b.staff_token})});
   const actions=['table_qr_preview','confirm_table_qr','queue_order_print','browser_print','kitchen_orders','bootstrap','table_detail','open_table','order_food','queue_print','print_history','claim_print','finish_print','prepare_transfer','cancel_transfer','reserve_slip','submit_slip','cashier_mutation','catalog_mutation','authorize','branch_prints'];
   if(!actions.includes(b.action))return json(400,{error:'คำสั่งไม่ถูกต้อง'});
   const data=b.data||{};
   if(b.action==='reserve_slip'){
    const result=await rpc('staff_mobile_dispatch',{p_auth:auth,p_action:b.action,p_data:data});
    const sign=await fetcher(url+'/storage/v1/object/upload/sign/slip-images/'+result.object_path.split('/').map(encodeURIComponent).join('/'),{method:'POST',headers:serverHeaders,body:JSON.stringify({upsert:false}),signal:AbortSignal.timeout(15000)});const signed=await sign.json();
    if(!sign.ok||!signed.url)throw Error('เตรียมอัปโหลดสลิปไม่สำเร็จ');const signedUrl=new URL(signed.url,url+'/storage/v1/');const token=signedUrl.searchParams.get('token');if(!token)throw Error('เตรียมอัปโหลดสลิปไม่สำเร็จ');
    return json(200,{success:true,data:{...result,upload_token:token}});
   }
   if(b.action==='submit_slip'){
    const intent=await rpc('staff_slip_intent',{p_auth:auth,p_submission:data.submission_id});
    if(intent.state==='uploading'){
     const image=await fetcher(url+'/storage/v1/object/authenticated/slip-images/'+intent.object_path.split('/').map(encodeURIComponent).join('/'),{headers:{...serverHeaders,Range:'bytes=0-31'},signal:AbortSignal.timeout(15000)});
     if(!image.ok)throw Error('ยังอัปโหลดภาพสลิปไม่ครบ กรุณาลองใหม่');
     const total=Number((image.headers.get('content-range')||'').split('/')[1]||image.headers.get('content-length'));
     const reader=image.body.getReader(),first=await reader.read();await reader.cancel();const bytes=first.value||new Uint8Array();
     const png=bytes[0]===137&&bytes[1]===80&&bytes[2]===78&&bytes[3]===71,jpg=bytes[0]===255&&bytes[1]===216&&bytes[2]===255,webp=String.fromCharCode(...bytes.slice(0,4))==='RIFF'&&String.fromCharCode(...bytes.slice(8,12))==='WEBP';
     if(!Number.isFinite(total)||total<1||total>4194304||!(png||jpg||webp))throw Error('ไฟล์สลิปไม่ใช่ภาพที่รองรับหรือเกิน 4 MB');
    }
    let result=await rpc('staff_mobile_dispatch',{p_auth:auth,p_action:b.action,p_data:data});
    const newlyProcessing=result.state==='processing';
    result=await rpc('staff_set_slip_url',{p_auth:auth,p_submission:result.id,p_url:url+'/storage/v1/object/public/slip-images/'+result.object_path});
    if(intent.state!=='uploading')return json(200,{success:true,data:result});
    if(result.mode!=='auto'||!newlyProcessing)return json(200,{success:true,data:result});
    let verification;
    try{const r=await fetcher(url+'/functions/v1/verify-slip-thunder',{method:'POST',headers:serverHeaders,body:JSON.stringify({session_id:result.table_session_id,slip_url:result.slip_url,staff_quote_id:result.quote_id,payment_context:'RESTAURANT_TABLE_PAYMENT'}),signal:AbortSignal.timeout(110000)});if(!r.ok)throw Error('VERIFY_UNAVAILABLE');verification=await r.json();}catch{verification={status:'failed',msg:'ระบบตรวจสลิปไม่ตอบสนอง ให้แคชเชียร์ตรวจสอบ',debug:{code:'VERIFY_UNAVAILABLE'}};}
    return json(200,{success:true,data:await rpc('staff_record_slip_result',{p_auth:auth,p_submission:result.id,p_result:verification})});
   }
   const result=await rpc('staff_mobile_dispatch',{p_auth:auth,p_action:b.action,p_data:data});
   // Supabase transport expects the existing PostgREST data shape for legacy cashier writes.
   if(['cashier_mutation','catalog_mutation'].includes(b.action))return json(200,result);
   return json(200,{success:true,data:result});
  }catch(e){return json(/ไม่มีสิทธิ์|เฉพาะเจ้าของ|ถูกระงับ|หมดอายุ/.test(e.message)?403:400,{error:e instanceof SyntaxError?'ข้อมูลไม่ถูกต้อง':e.message});}
 };
}
