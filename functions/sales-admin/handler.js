// Caller identity is derived from an owner session or a server-verified cashier branch PIN.
export function createSalesHandler({url,key,fetcher=fetch,core=globalThis.NPXTableSalesCore,categories=globalThis.NPXSalesCategories}) {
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
  async function posCategoryBaseline(vendor,branch,day,categoryId){
   if(!core||!categories)throw Error('ระบบตรวจยอดหมวดสินค้ายังไม่พร้อม');const range=core.period(day,day);
   const filter={vendor_id:'eq.'+vendor};
   const [branches,tables,actual,reported,subs,mains,menu]=await Promise.all([
    pages('branches',{merchant_id:'eq.'+vendor,select:'id,branch_name'}),pages('restaurant_tables',{...filter,select:'id,table_name,branch_id'}),
    pages('table_sessions',{...filter,session_status:'eq.closed',closed_at:'gte.'+range.start,and:`(closed_at.lt.${range.end})`,select:'*'}),
    pages('table_sessions',{...filter,session_status:'eq.closed',reporting_closed_at:'gte.'+range.start,and:`(reporting_closed_at.lt.${range.end})`,select:'*'}),
    pages('categories',{...filter,select:'id,name,main_category_id'}),pages('main_categories',{...filter,select:'id,name'}),pages('menu_items',{...filter,select:'id,name,category_id'})]);
   const category=subs.find(c=>c.id===categoryId);if(!category)throw Error('ไม่พบหมวดสินค้าของร้านนี้');
   const data={branches,tables,sessions:[...new Map([...actual,...reported].map(s=>[s.id,s])).values()],range};const before=core.aggregate({...data,branchId:branch});const orders=[];
   for(let i=0;i<before.bills.length;i+=50)orders.push(...await pages('table_orders',{...filter,table_session_id:'in.('+before.bills.slice(i,i+50).map(s=>s.id).join(',')+')',select:'id,table_session_id,items,order_status,subtotal,created_at'}));
   const model=core.aggregate({...data,orders,branchId:branch});model.credits=[];
   const group=categories.group(model,{categories:subs,mainCategories:mains,menuItems:menu});const rows=group.subs.filter(s=>s.id===categoryId);
   const reconciliation_ready=!group.mismatchBills&&!group.mains.some(m=>m.id==='__unassigned'&&m.net>0);
   return{reconciliation_ready,review_note:reconciliation_ready?'':'มีบิล POS ที่รายละเอียดหรือหมวดไม่ครบ ต้องตรวจสอบก่อนใช้ยอดรวมทั้งวัน',category_name:category.name,pos_net_cents:rows.reduce((n,r)=>n+r.net,0),pos_quantity:rows.reduce((n,r)=>n+r.qty,0)};
  }
  try{
   const raw=await request.text();if(raw.length>350000)return json(413,{error:'REQUEST_TOO_LARGE'});const b=JSON.parse(raw);
   let vendor,lockedBranch=null,actor,memberId=null,staffPermissions=null,isOwner=false;
   if(uuid(b.owner_token)){
    let v;try{v=await rest('rpc/owner_get_vendor',{}, {p_token:b.owner_token});}catch(e){return json(401,{error:'กรุณาเข้าสู่ระบบเจ้าของร้านใหม่'});}if(!v?.id)return json(401,{error:'กรุณาเข้าสู่ระบบเจ้าของร้านใหม่'});vendor=v.id;actor='owner';isOwner=true;
   }else{
    const billActions=['bill_transfer_preview','bill_transfer_commit','timer_cancel_bill','reservation_cancel'];
    const permission=billActions.includes(b.action)?'close_tables':['reservation_list','reservation_create'].includes(b.action)?'manage_timers':['service_timers','timer_start','timer_stop','timer_cancel'].includes(b.action)?'manage_timers':['close_day','daily_save','daily_void','resolve','debtor','collect'].includes(b.action)?'close_day':'view_reports';
    if(!uuid(b.staff_token)&&!(uuid(b.branch_id)&&typeof b.pin==='string'&&b.pin.length>0&&b.pin.length<=100))return json(401,{error:'กรุณาเข้าสู่ระบบแคชเชียร์ใหม่'});
    let ctx;try{ctx=await rest('rpc/staff_mobile_dispatch',{}, {p_auth:{staff_token:b.staff_token,branch_id:b.branch_id,cashier_pin:b.pin},p_action:'authorize',p_data:{permission}});}catch(e){return json(401,{error:e.message});}
    if(typeof ctx.vendor_id!=='string'||!uuid(ctx.branch_id)||typeof ctx.actor_name!=='string')return json(401,{error:'เซสชันพนักงานไม่ถูกต้อง'});
    if(billActions.includes(b.action)&&!['owner','cashier'].includes(ctx.role))return json(403,{error:'เฉพาะเจ้าของร้านหรือแคชเชียร์'});
    vendor=ctx.vendor_id;lockedBranch=ctx.branch_id;actor=ctx.actor_name;memberId=ctx.member_id||null;staffPermissions=ctx.permissions||{};
   }
   const bid=lockedBranch||b.branch_id||null;
   if(bid){if(!uuid(bid))throw Error('เลือกสาขาก่อน');const owned=await rest('branches',{id:'eq.'+bid,merchant_id:'eq.'+vendor,select:'id'});if(!owned.length)return json(403,{error:'ไม่มีสิทธิ์ในสาขานี้'});}
   let result;
   if(b.action==='ledger'){
    if(!/^\d{4}-\d{2}-\d{2}$/.test(b.from)||!/^\d{4}-\d{2}-\d{2}$/.test(b.to)||b.from>b.to||Date.parse(b.to)-Date.parse(b.from)>92*86400000)throw Error('ช่วงวันขายไม่ถูกต้อง');
    const filter={vendor_id:'eq.'+vendor,...(bid?{branch_id:'eq.'+bid}:{})};
    const [receivables,closings,entries]=await Promise.all([pages('table_receivables',{...filter,select:'*'}),pages('table_sales_closings',{...filter,business_day:'gte.'+b.from,'and':`(business_day.lte.${b.to})`,select:'*'}),pages('table_daily_entries',{...filter,business_day:'gte.'+b.from,and:`(business_day.lte.${b.to})`,select:'*'})]);
    const payments=await pages('table_receivable_payments',{vendor_id:'eq.'+vendor,received_at:'gte.'+b.from+'T06:00:00+07:00','and':`(received_at.lt.${new Date(Date.parse(b.to+'T00:00:00Z')+86400000).toISOString().slice(0,10)}T06:00:00+07:00)`,select:'*'});
    const allowed=new Set(receivables.map(r=>r.id));result={entries:entries.map(({payload_hash,...e})=>e),receivables,closings,payments:payments.filter(p=>allowed.has(p.receivable_id))};
   }else if(['service_timers','timer_start','timer_stop','timer_cancel'].includes(b.action)){
    if(!bid||!uuid(b.session_id))throw Error('เลือกสาขาและบิลก่อนจัดการเวลา');
    const args={p_vendor:vendor,p_branch:bid,p_session:b.session_id};
    if(b.action==='service_timers')result=await rest('rpc/pos_get_service_timers',{},args);
    else if(b.action==='timer_start'){
     if(!uuid(b.item_id)||!uuid(b.request_id)||typeof b.started_at!=='string'||!Number.isFinite(Date.parse(b.started_at))||String(b.label||'').length>100)throw Error('ตรวจรายการและเวลาเริ่ม');
     if(b.quantity!==undefined&&(!Number.isInteger(b.quantity)||b.quantity<1||b.quantity>999))throw Error('จำนวนต้องเป็นจำนวนเต็มตั้งแต่ 1 ถึง 999');
     result=await rest(b.quantity===undefined?'rpc/pos_start_service_timer':'rpc/pos_start_service_timer_v2',{}, {...args,p_item:b.item_id,p_started:b.started_at,p_label:String(b.label||''),p_actor:actor,p_request:b.request_id,...(b.quantity===undefined?{}:{p_quantity:b.quantity,p_member:memberId})});
    }else{
     if(!uuid(b.timer_id))throw Error('รหัสรายการจับเวลาไม่ถูกต้อง');
     if(b.action==='timer_stop'&&b.stopped_at!==undefined&&(typeof b.stopped_at!=='string'||!Number.isFinite(Date.parse(b.stopped_at))))throw Error('ตรวจวันและเวลาหยุด');
     result=await rest(b.action==='timer_stop'?(b.stopped_at===undefined?'rpc/pos_stop_service_timer':'rpc/pos_stop_service_timer_v2'):'rpc/pos_cancel_service_timer',{}, {...args,p_timer:b.timer_id,p_actor:actor,...(b.action==='timer_stop'&&b.stopped_at!==undefined?{p_finished:b.stopped_at}:{}),...(b.action==='timer_cancel'?{p_reason:String(b.reason||'')}:{} )});
    }
   }else if(['reservation_list','reservation_create','reservation_cancel'].includes(b.action)){
    if(!bid)throw Error('เลือกสาขาก่อน');
    if(b.action==='reservation_list'){
     if(b.table_id!=null&&!uuid(b.table_id))throw Error('เลือกโต๊ะให้ถูกต้อง');
     result=await rest('rpc/pos_list_service_reservations',{}, {p_vendor:vendor,p_branch:bid,p_table:b.table_id||null});
    }else if(b.action==='reservation_create'){
     if(!isOwner&&staffPermissions?.open_tables!==true)return json(403,{error:'ต้องมีสิทธิ์เปิดโต๊ะและจัดการบริการรายชั่วโมงเพื่อจองเวลา'});
     if(!uuid(b.table_id)||!uuid(b.item_id)||!uuid(b.request_id)||!Number.isInteger(b.quantity)||b.quantity<1||b.quantity>999||!Number.isFinite(b.expected_price)||b.expected_price<=0||typeof b.started_at!=='string'||!Number.isFinite(Date.parse(b.started_at))||String(b.label||'').length>200)throw Error('ตรวจข้อมูลการจอง');
     result=await rest('rpc/pos_create_service_reservation',{}, {p_vendor:vendor,p_branch:bid,p_table:b.table_id,p_item:b.item_id,p_start:b.started_at,p_quantity:b.quantity,p_label:String(b.label||''),p_actor:actor,p_member:memberId,p_request:b.request_id,p_expected_rate:b.expected_price});
    }else{
     if(!uuid(b.id)||typeof b.reason!=='string'||!b.reason.trim()||b.reason.length>300)throw Error('ระบุการจองและเหตุผล');
     result=await rest('rpc/pos_cancel_service_reservation',{}, {p_vendor:vendor,p_branch:bid,p_id:b.id,p_actor:actor,p_reason:b.reason});
    }
   }else if(['bill_transfer_preview','bill_transfer_commit','timer_cancel_bill'].includes(b.action)){
    if(!bid||!uuid(b.session_id))throw Error('เลือกสาขาและบิลก่อน');
    if(b.action==='timer_cancel_bill'){
     if(!uuid(b.timer_id)||typeof b.reason!=='string'||!b.reason.trim()||b.reason.length>300)throw Error('ระบุรายการและเหตุผลที่ลบ');
     result=await rest('rpc/pos_cancel_service_timer',{}, {p_vendor:vendor,p_branch:bid,p_session:b.session_id,p_timer:b.timer_id,p_reason:b.reason,p_actor:actor});
    }else{
     if(!uuid(b.target_table_id)||!['move','merge'].includes(b.kind)||(b.kind==='move'&&b.target_session_id!=null)||(b.kind==='merge'&&!uuid(b.target_session_id)))throw Error('เลือกโต๊ะและบิลปลายทาง');
     const args={p_vendor:vendor,p_branch:bid,p_source:b.session_id,p_table:b.target_table_id,p_target:b.target_session_id||null,p_kind:b.kind};
     if(b.action==='bill_transfer_preview')result=await rest('rpc/pos_preview_table_transfer',{},args);
     else{
      if(!uuid(b.request_id)||!b.expected||typeof b.expected!=='object'||Array.isArray(b.expected)||typeof b.reason!=='string'||!b.reason.trim()||b.reason.length>300)throw Error('ตรวจยอดและระบุเหตุผลก่อนยืนยัน');
      result=await rest('rpc/pos_commit_table_transfer',{}, {...args,p_expected:b.expected,p_reason:b.reason,p_actor:actor,p_request:b.request_id});
     }
    }
   }else if(b.action==='manual_quote'){
    if(!bid||!uuid(b.category_id))throw Error('เลือกสาขาและหมวดสินค้าก่อน');result=await posCategoryBaseline(vendor,bid,b.day,b.category_id);
   }else if(b.action==='daily_save'){
    if(!bid||!uuid(b.request_id)||(b.id&&!uuid(b.id))||(b.id&&!Number.isInteger(b.revision))||!b.entry||typeof b.entry!=='object'||!Number.isFinite(b.entry.amount))throw Error('ข้อมูลรายการรายวันไม่ถูกต้อง');
    const entry={};for(const field of ['entry_kind','business_day','category_id','category_name','description','amount','manual_mode','quantity','unit','reference','payment_method','note','change_reason'])if(b.entry[field]!==undefined)entry[field]=b.entry[field];
    if(entry.entry_kind==='manual_sale'){
     if(!uuid(entry.category_id))throw Error('เลือกหมวดสินค้า');const quote=await posCategoryBaseline(vendor,bid,entry.business_day,entry.category_id);
     if(!Number.isSafeInteger(b.expected_pos_net_cents)||b.expected_pos_net_cents!==quote.pos_net_cents)return json(409,{error:'ยอด POS เปลี่ยนแล้ว กรุณากดตรวจยอดก่อนยืนยันอีกครั้ง'});
     if(entry.manual_mode==='daily_target'&&!quote.reconciliation_ready)throw Error(quote.review_note);
     entry.pos_baseline=quote.pos_net_cents/100;entry.baseline_valid=quote.reconciliation_ready;entry.payment_method='cash';
    }else if(entry.entry_kind!=='expense')throw Error('ประเภทข้อมูลไม่ถูกต้อง');
    result=await rest('rpc/pos_save_daily_entry',{}, {p_vendor:vendor,p_branch:bid,p_id:b.id||null,p_revision:b.id?b.revision:null,p_entry:entry,p_actor:actor,p_request:b.request_id});
   }else if(b.action==='daily_void'){
    if(!bid||!uuid(b.id)||!Number.isInteger(b.revision))throw Error('ข้อมูลรายการไม่ถูกต้อง');
    result=await rest('rpc/pos_void_daily_entry',{}, {p_vendor:vendor,p_branch:bid,p_id:b.id,p_revision:b.revision,p_reason:String(b.reason||''),p_actor:actor});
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
