'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
const C=require('../timed-services.js');
const source=fs.readFileSync(path.join(__dirname,'../functions/sales-admin/handler.js'),'utf8');
const modulePromise=import('data:text/javascript;base64,'+Buffer.from(source).toString('base64'));
const id=n=>`00000000-0000-4000-8000-${String(n).padStart(12,'0')}`;
const req=b=>new Request('https://pos.test',{method:'POST',headers:{Origin:'https://xpert-digital-max.github.io'},body:JSON.stringify(b)});
test('hourly service ceiling, minimum hour and entered Bangkok date/time',()=>{
 const start='2026-12-26T03:00:00Z';
 for(const [seconds,hours]of [[0,1],[3599,1],[3600,1],[3601,2],[4200,2],[7200,2],[7201,3]])assert.deepEqual(C.estimate(start,Date.parse(start)+seconds*1000,120),{seconds,hours,amount:120*hours});
 assert.equal(C.localValue(start),'2026-12-26T10:00');assert.equal(C.startInstant('2026-12-26T10:00'),start.replace('00Z','00.000Z'));assert.throws(()=>C.startInstant('bad'));
});
test('timer endpoints derive merchant, branch, actor and price from verified server context',async()=>{
 const{createSalesHandler}=await modulePromise;const calls=[];
 const h=createSalesHandler({url:'https://db.test',key:'SERVER',fetcher:async(url,o)=>{const u=new URL(url);if(u.pathname.endsWith('/staff_mobile_dispatch'))return JSON.parse(o.body).p_auth.cashier_pin==='wrong'?Response.json({message:'PIN ไม่ถูกต้อง'},{status:403}):Response.json({vendor_id:'OWNED',branch_id:id(1),actor_name:'cashier'});if(u.pathname.endsWith('/branches'))return Response.json([{id:id(1)}]);calls.push({path:u.pathname,args:JSON.parse(o.body)});return Response.json({state:'running'});}});
 const base={branch_id:id(1),pin:'2468',session_id:id(2),vendor_id:'FOREIGN',hourly_rate:1,actor:'admin'};
 for(const action of ['service_timers','timer_start','timer_stop','timer_cancel']){
  const r=await h(req({...base,action,item_id:id(3),request_id:id(4),timer_id:id(5),started_at:'2026-12-26T03:00:00Z',reason:'เริ่มผิด'}));assert.equal(r.status,200);const c=calls.at(-1);assert.equal(c.args.p_vendor,'OWNED');assert.equal(c.args.p_branch,id(1));assert.equal(c.args.p_session,id(2));assert(!JSON.stringify(c.args).includes('FOREIGN'));assert(!('hourly_rate'in c.args));if(action!=='service_timers')assert.equal(c.args.p_actor,'cashier');
 }
 const count=calls.length;assert.equal((await h(req({...base,action:'timer_start',started_at:'bad'}))).status,400);assert.equal(calls.length,count);
 assert.equal((await h(req({...base,pin:'wrong',action:'timer_stop',timer_id:id(5)}))).status,401);assert.equal(calls.length,count);
});
test('timed category mode is owner authenticated and uses compare-and-set RPC',async()=>{
 const{createCatalogHandler}=await import('data:text/javascript;base64,'+Buffer.from(fs.readFileSync(path.join(__dirname,'../functions/catalog-admin/handler.js'),'utf8')).toString('base64'));let args;
 const h=createCatalogHandler({url:'https://db.test',key:'SERVER',fetcher:async(url,o)=>{if(String(url).endsWith('owner_get_vendor'))return Response.json({id:'OWNED'});assert(String(url).endsWith('owner_set_timed_main_category'));args=JSON.parse(o.body);return Response.json({timed_service:true});}});
 assert.equal((await h(req({owner_token:id(9),action:'set_timed_category',id:id(3),enabled:true,expected:false,vendor_id:'FOREIGN'}))).status,200);assert.deepEqual(args,{p_vendor:'OWNED',p_id:id(3),p_enabled:true,p_expected:false});
 assert.equal((await h(req({owner_token:id(9),action:'set_timed_category',id:id(3),enabled:'true',expected:false}))).status,400);
});
test('cashier receipt/settlement and fresh customer checkout wait for running services',async()=>{
 const vm=require('node:vm');
 const staff=fs.readFileSync(path.join(__dirname,'../restaurant-orders.html'),'utf8'),customer=fs.readFileSync(path.join(__dirname,'../table-order.html'),'utf8');
 function fn(src,name){let start=src.indexOf('        function '+name+'(');if(start<0)start=src.indexOf('        async function '+name+'(');const end=src.indexOf('\n        }',start);assert(start>=0&&end>start);return src.slice(start,end+10);}
 let warnings=[];const context={currentViewingSession:{id:id(2),running_timer_count:1},alert:t=>warnings.push(t)};vm.createContext(context);vm.runInContext(fn(staff,'printCustomerBill')+'\n'+fn(staff,'forceCloseTable'),context);context.printCustomerBill();await context.forceCloseTable('cash');assert.equal(warnings.length,2);assert(warnings.every(t=>/หยุด/.test(t)));
 let reads=0,writes=0;const c={cart:[],ensureStoreAvailable:async()=>true,closePaymentModal:()=>{},sessionData:{id:id(2),running_timer_count:0},alert:t=>warnings.push(t),document:{getElementById:()=>({style:{}})},supabaseClient:{from(){return{select(){return this},eq(){return this},single:async()=>{reads++;return{data:{id:id(2),running_timer_count:1}}},update(){writes++;throw Error('unexpected write')}}}}};vm.createContext(c);vm.runInContext(fn(customer,'requestBill')+'\n'+fn(customer,'submitCheckbill'),c);await c.requestBill();c.sessionData.running_timer_count=0;await c.submitCheckbill('cash');assert.equal(reads,2);assert.equal(writes,0);assert.equal(warnings.length,4);
});

test('LINE service staff timer actions require the individually granted timer permission and use the verified actor',async()=>{
 const {createSalesHandler}=await modulePromise;let granted=false,args,permission;
 const h=createSalesHandler({url:'https://db.test',key:'SERVER',fetcher:async(url,o)=>{const u=new URL(url);if(u.pathname.endsWith('/staff_mobile_dispatch')){const b=JSON.parse(o.body);permission=b.p_data.permission;assert.equal(b.p_auth.staff_token,id(8));return granted?Response.json({vendor_id:'OWNED',branch_id:id(1),actor_name:'Service A'}):Response.json({message:'ไม่มีสิทธิ์ทำรายการ: manage_timers'},{status:403});}if(u.pathname.endsWith('/branches'))return Response.json([{id:id(1)}]);args=JSON.parse(o.body);return Response.json({state:'running'});}});
 const b={action:'timer_start',staff_token:id(8),session_id:id(2),item_id:id(3),request_id:id(4),started_at:'2026-12-31T11:00:00Z',actor:'FORGED',vendor_id:'FOREIGN',label:'เบ็ด 1'};
 assert.equal((await h(req(b))).status,401);assert.equal(permission,'manage_timers');assert.equal(args,undefined);granted=true;assert.equal((await h(req(b))).status,200);assert.equal(args.p_actor,'Service A');assert.equal(args.p_vendor,'OWNED');assert.equal(args.p_branch,id(1));
});

test('quantity and explicit stop time use private v2 RPCs with only the verified actor/member',async()=>{
 const {createSalesHandler}=await modulePromise;const calls=[];
 const h=createSalesHandler({url:'https://db.test',key:'SERVER',fetcher:async(url,o)=>{const u=new URL(url);if(u.pathname.endsWith('/staff_mobile_dispatch'))return Response.json({vendor_id:'V',branch_id:id(1),actor_name:'Cashier',member_id:id(7)});if(u.pathname.endsWith('/branches'))return Response.json([{id:id(1)}]);calls.push({path:u.pathname,b:JSON.parse(o.body)});return Response.json({state:'running'});}});
 const b={action:'timer_start',staff_token:id(8),session_id:id(2),item_id:id(3),request_id:id(4),started_at:'2026-12-31T11:15:00Z',quantity:2,member_id:id(9),actor:'FORGED'};
 assert.equal((await h(req(b))).status,200);assert(calls[0].path.endsWith('pos_start_service_timer_v2'));assert.equal(calls[0].b.p_quantity,2);assert.equal(calls[0].b.p_member,id(7));assert.equal(calls[0].b.p_actor,'Cashier');
 for(const quantity of [0,1.5,1000,null])assert.equal((await h(req({...b,quantity}))).status,400);assert.equal(calls.length,1);
 assert.equal((await h(req({action:'timer_stop',staff_token:id(8),session_id:id(2),timer_id:id(3),stopped_at:'2026-12-31T12:25:00Z'}))).status,200);assert(calls[1].path.endsWith('pos_stop_service_timer_v2'));assert.equal(calls[1].b.p_finished,'2026-12-31T12:25:00Z');
 assert.equal((await h(req({action:'timer_stop',staff_token:id(8),session_id:id(2),timer_id:id(3),stopped_at:'bad'}))).status,400);assert.equal(calls.length,2);
});

test('future estimates remain zero until scheduled start and retain minimum-hour billing at start',()=>{const start='2027-01-01T12:00:00Z';assert.deepEqual(C.estimate(start,'2027-01-01T11:59:59Z',120,2),{seconds:0,hours:0,amount:0});assert.deepEqual(C.estimate(start,start,120,2),{seconds:0,hours:1,amount:240});assert.equal(C.estimate(start,'2027-01-01T13:00:01Z',120,2).amount,480);});
