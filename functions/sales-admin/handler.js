// Caller identity is derived from an owner session or a server-verified cashier branch PIN.
export function createSalesHandler({url,key,fetcher=fetch}) {
 const uuid=v=>typeof v==='string'&&/^[a-f\d]{8}(-[a-f\d]{4}){3}-[a-f\d]{12}$/i.test(v);
 const origins=['https://xpert-digital-max.github.io'];
 return async request=>{
  const origin=request.headers.get('origin'),cors={'Access-Control-Allow-Origin':origins.includes(origin)?origin:origins[0],'Access-Control-Allow-Headers':'apikey,authorization,content-type','Access-Control-Allow-Methods':'POST,OPTIONS','Vary':'Origin'};
  const json=(status,value)=>new Response(JSON.stringify(value),{status,headers:{...cors,'Content-Type':'application/json'}});
  if(origin&&!origins.includes(origin))return json(403,{error:'ORIGIN_NOT_ALLOWED'});
  if(request.method==='OPTIONS')return new Response(null,{status:204,headers:cors});
  if(request.method!=='POST')return json(405,{error:'METHOD_NOT_ALLOWED'});
  if(!url||!key)return json(503,{error:'SERVER_NOT_CONFIGURED'});
  const headers={'apikey':key,'Authorization':'Bearer '+key,'Content-Type':'application/json'};
  async function rest(table,params={},data){const endpoint=new URL(url+'/rest/v1/'+table);for(const [k,v]of Object.entries(params))endpoint.searchParams.set(k,v);const r=await fetcher(endpoint,{method:data===undefined?'GET':'POST',headers,body:data===undefined?undefined:JSON.stringify(data)});const v=await r.json();if(!r.ok)throw Object.assign(Error(v.message||'อ่าน/บันทึกข้อมูลไม่สำเร็จ'),{status:400});return v;}
  async function pages(table,params){const out=[];for(let offset=0;offset<50000;offset+=500){const rows=await rest(table,{...params,order:'id.asc',limit:'500',offset:String(offset)});out.push(...rows);if(rows.length<500)return out;}throw Error('ข้อมูลมากเกินไป กรุณาเลือกช่วงสั้นลง');}
  try{
   const raw=await request.text();if(raw.length>350000)return json(413,{error:'REQUEST_TOO_LARGE'});const b=JSON.parse(raw);
   let vendor,lockedBranch=null,actor,isOwner=false;
   if(uuid(b.owner_token)){
    let v;try{v=await rest('rpc/owner_get_vendor',{}, {p_token:b.owner_token});}catch(e){return json(401,{error:'กรุณาเข้าสู่ระบบเจ้าของร้านใหม่'});}if(!v?.id)return json(401,{error:'กรุณาเข้าสู่ระบบเจ้าของร้านใหม่'});vendor=v.id;actor='owner';isOwner=true;
   }else{
    if(!uuid(b.branch_id)||typeof b.pin!=='string'||!b.pin.length||b.pin.length>100)return json(401,{error:'กรุณาเข้าสู่ระบบแคชเชียร์ใหม่'});
    const rows=await rest('branches',{id:'eq.'+b.branch_id,select:'id,merchant_id,cashier_pin'});const branch=rows[0];
    if(!branch?.cashier_pin||String(branch.cashier_pin)!==b.pin)return json(401,{error:'รหัสพนักงานไม่ถูกต้อง'});
    vendor=branch.merchant_id;lockedBranch=branch.id;actor='cashier';
   }
   const bid=lockedBranch||b.branch_id||null;
   if(bid){if(!uuid(bid))throw Error('เลือกสาขาก่อน');const owned=await rest('branches',{id:'eq.'+bid,merchant_id:'eq.'+vendor,select:'id'});if(!owned.length)return json(403,{error:'ไม่มีสิทธิ์ในสาขานี้'});}
   let result;
   if(b.action==='ledger'){
    if(!/^\d{4}-\d{2}-\d{2}$/.test(b.from)||!/^\d{4}-\d{2}-\d{2}$/.test(b.to)||b.from>b.to||Date.parse(b.to)-Date.parse(b.from)>92*86400000)throw Error('ช่วงวันขายไม่ถูกต้อง');
    const filter={vendor_id:'eq.'+vendor,...(bid?{branch_id:'eq.'+bid}:{})};
    const [receivables,closings]=await Promise.all([pages('table_receivables',{...filter,select:'*'}),pages('table_sales_closings',{...filter,business_day:'gte.'+b.from,'and':`(business_day.lte.${b.to})`,select:'*'})]);
    const payments=await pages('table_receivable_payments',{vendor_id:'eq.'+vendor,received_at:'gte.'+b.from+'T06:00:00+07:00','and':`(received_at.lt.${new Date(Date.parse(b.to+'T00:00:00Z')+86400000).toISOString().slice(0,10)}T06:00:00+07:00)`,select:'*'});
    const allowed=new Set(receivables.map(r=>r.id));result={receivables,closings,payments:payments.filter(p=>allowed.has(p.receivable_id))};
   }else if(b.action==='resolve'){
    if(!bid||!uuid(b.session_id)||!Number.isInteger(b.revision))throw Error('ข้อมูลบิลไม่ถูกต้อง');
    for(const field of ['debtor','contact','reason'])if(String(b[field]||'').length>500)throw Error('ข้อความยาวเกินไป');
    result=await rest('rpc/pos_resolve_bill',{}, {p_vendor:vendor,p_branch:bid,p_session:b.session_id,p_revision:b.revision,p_kind:b.kind,p_debtor:b.debtor||'',p_contact:b.contact||'',p_due:b.due||null,p_reason:b.reason||''});
   }else if(b.action==='close_day'){
    if(!bid||!uuid(b.request_id)||!/^\d{4}-\d{2}-\d{2}$/.test(b.day))throw Error('เลือกสาขาและวันขายหนึ่งวันก่อนปิดรอบ');
    result=await rest('rpc/pos_close_sales_day',{}, {p_vendor:vendor,p_branch:bid,p_day:b.day,p_actor:actor,p_request:b.request_id});
   }else if(b.action==='debtor'){
    if(!bid||!uuid(b.id)||String(b.name||'').length>200||String(b.contact||'').length>200)throw Error('ข้อมูลลูกหนี้ไม่ถูกต้อง');
    result=await rest('rpc/pos_update_debtor',{}, {p_vendor:vendor,p_branch:bid,p_id:b.id,p_name:b.name||'',p_contact:b.contact||'',p_due:b.due||null,p_actor:actor});
   }else if(b.action==='collect'){
    if(!bid||!uuid(b.id)||!uuid(b.request_id)||!Number.isFinite(b.amount))throw Error('ข้อมูลรับชำระไม่ถูกต้อง');
    result=await rest('rpc/pos_collect_receivable',{}, {p_vendor:vendor,p_branch:bid,p_id:b.id,p_amount:b.amount,p_method:b.method,p_actor:actor,p_request:b.request_id});
   }else if(b.action==='legacy_repair'){
    if(!isOwner)return json(403,{error:'เฉพาะเจ้าของร้านเท่านั้น'});
    if(!Array.isArray(b.rows)||b.rows.length>1000||typeof b.allow_credit!=='boolean')throw Error('ข้อมูลตรวจทานไม่ถูกต้อง');
    result=await rest('rpc/pos_repair_legacy_bills',{}, {p_vendor:vendor,p_rows:b.rows,p_allow_credit:b.allow_credit});
   }else return json(400,{error:'UNKNOWN_ACTION'});
   return json(200,{success:true,data:result});
  }catch(e){return json(e.status||400,{error:e instanceof SyntaxError?'ข้อมูลไม่ถูกต้อง':e.message||'ดำเนินการไม่สำเร็จ'});}
 };
}
