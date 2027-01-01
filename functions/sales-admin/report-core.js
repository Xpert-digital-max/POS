(function(root){
'use strict';
const DAY=86400000,SHIFT=3600000; // 07:00 offset minus 06:00 business cutoff
const paidStatuses=new Set(['paid','verified','paid_cash','paid_transfer']);
const terminal=new Set(['cancelled','canceled','rejected']);
function dateValid(value){return /^\d{4}-\d{2}-\d{2}$/.test(value)&&!isNaN(Date.parse(value+'T00:00:00Z'))&&new Date(value+'T00:00:00Z').toISOString().slice(0,10)===value;}
function day(instant=Date.now()){const ms=new Date(instant).getTime();if(!Number.isFinite(ms))throw Error('วันเวลาไม่ถูกต้อง');return new Date(ms+SHIFT).toISOString().slice(0,10);}
function addDays(value,n){if(!dateValid(value))throw Error('วันที่ไม่ถูกต้อง');return new Date(Date.parse(value+'T00:00:00Z')+n*DAY).toISOString().slice(0,10);}
function period(from,to){if(!dateValid(from)||!dateValid(to)||from>to)throw Error('กรุณาเลือกวันที่เริ่มต้นและสิ้นสุดให้ถูกต้อง');const count=(Date.parse(to)-Date.parse(from))/DAY+1;if(count>93)throw Error('เลือกได้ครั้งละไม่เกิน 93 วัน');return{from,to,start:new Date(from+'T06:00:00+07:00').toISOString(),end:new Date(addDays(to,1)+'T06:00:00+07:00').toISOString(),days:count};}
function cents(value){const n=Number(value??0);if(!Number.isFinite(n))throw Error('ข้อมูลยอดเงินไม่ถูกต้อง');return Math.round((n+Number.EPSILON)*100);}
function escape(value){return String(value??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));}
function billRef(id){return 'BILL-'+String(id||'').replace(/-/g,'').toUpperCase();}
function method(s){if(s.payment_status==='credit')return 'credit';if(s.payment_method==='cash'||s.payment_status==='paid_cash')return 'cash';if(s.payment_method==='transfer'||s.payment_status==='paid_transfer')return 'transfer';return 'other';}
function paid(s){return paidStatuses.has(String(s.payment_status||'').toLowerCase());}
function aggregate(input){
 const {sessions=[],open=[],undated=[],orders=[],tables=[],branches=[],branchId='',range}=input;
 const tableMap=new Map(tables.map(t=>[t.id,t]));const main=branches.find(b=>b.branch_name==='สาขาหลัก')||branches[0];
 const branch=s=>s.branch_id||tableMap.get(s.table_id)?.branch_id||main?.id||'legacy';
 const scope=s=>!branchId||branch(s)===branchId;
 const decorate=s=>({...s,reportBranch:branch(s),tableName:tableMap.get(s.table_id)?.table_name||'โต๊ะเดิม/ไม่พบชื่อ',ref:billRef(s.id),net:cents(s.bill_amount),rounding:cents(s.rounding_adjustment),discount:cents(s.discount_amount),gross:s.gross_amount==null?cents(s.bill_amount)+cents(s.discount_amount)-cents(s.rounding_adjustment):cents(s.gross_amount),method:method(s)});
 const stamp=s=>s.reporting_closed_at||s.closed_at;
 const within=s=>stamp(s)&&(!range||(Date.parse(stamp(s))>=Date.parse(range.start)&&Date.parse(stamp(s))<Date.parse(range.end)));
 const inScope=sessions.filter(s=>within(s)&&scope(s)).map(s=>({...decorate(s),reportAt:stamp(s)}));
 const closed=inScope.filter(s=>s.session_status==='closed');
 const cancelled=inScope.filter(s=>['cancelled','canceled','rejected'].includes(s.session_status)&&!['empty','merged'].includes(s.closure_kind));
 const empty=inScope.filter(s=>s.closure_kind==='empty');
 const credits=closed.filter(s=>s.payment_status==='credit');
 const bills=closed.filter(paid),unconfirmed=closed.filter(s=>!paid(s)&&s.payment_status!=='credit');
 const missing=undated.filter(s=>['closed','cancelled','canceled','rejected'].includes(s.session_status)&&!stamp(s)&&scope(s)).map(decorate);
 const active=open.filter(s=>!['closed','cancelled','canceled','rejected'].includes(s.session_status)&&scope(s)).map(decorate);
 const totals={net:0,gross:0,discount:0,rounding:0,count:bills.length,cash:0,transfer:0,other:0,open:0,openCount:active.length,pending:0,pendingCount:0,paidOpen:0,paidOpenCount:0};
 const daily=new Map(),discounts=new Map();
 for(const s of bills){for(const k of ['net','gross','discount','rounding'])totals[k]+=s[k];totals[s.method]+=s.net;const d=day(s.reportAt);const r=daily.get(d)||{day:d,count:0,net:0,cash:0,transfer:0,discount:0};r.count++;r.net+=s.net;r[s.method]=(r[s.method]||0)+s.net;r.discount+=s.discount;daily.set(d,r);if(s.discount>0){const c=s.discount_category||'ไม่ระบุ';const g=discounts.get(c)||{category:c,count:0,amount:0};g.count++;g.amount+=s.discount;discounts.set(c,g);}}
 for(const s of active){totals.open+=s.net;if(paid(s)){totals.paidOpen+=s.net;totals.paidOpenCount++;}else{totals.pending+=s.net;totals.pendingCount++;}}
 for(const s of credits){const d=day(s.reportAt),r=daily.get(d)||{day:d,count:0,net:0,cash:0,transfer:0,discount:0};r.credit=(r.credit||0)+s.net;daily.set(d,r);}
 const billIds=new Set([...bills,...credits].map(s=>s.id)),products=new Map(),detail=new Map();let rejectedQty=0;
 for(const order of orders){if(!billIds.has(order.table_session_id))continue;let items=order.items;if(typeof items==='string')items=JSON.parse(items);if(!Array.isArray(items))throw Error('รูปแบบรายการอาหารไม่ถูกต้อง');const rows=[];for(const item of items){const qty=Number(item.qty||0);if(!Number.isFinite(qty)||qty<0)throw Error('จำนวนอาหารไม่ถูกต้อง');const excluded=terminal.has(String(order.order_status||'').toLowerCase())||terminal.has(String(item.status||'').toLowerCase());const amount=Math.round(cents(item.price)*qty);rows.push({...item,amount,excluded});if(excluded){rejectedQty+=qty;continue;}const key=JSON.stringify([item.id||'',item.name||'ไม่ระบุ']);const p=products.get(key)||{id:item.id||'',name:item.name||'ไม่ระบุ',qty:0,gross:0};p.qty+=qty;p.gross+=amount;products.set(key,p);}const list=detail.get(order.table_session_id)||[];list.push({...order,rows});detail.set(order.table_session_id,list);}
 const days=[];if(range)for(let d=range.from;d<=range.to;d=addDays(d,1))days.push(daily.get(d)||{day:d,count:0,net:0,cash:0,transfer:0,discount:0});else days.push(...daily.values());
 totals.credit=credits.reduce((n,s)=>n+s.net,0);totals.sales=totals.net+totals.credit;totals.creditCount=credits.length;
 return{credits,cancelled,empty,bills:bills.sort((a,b)=>Date.parse(b.reportAt)-Date.parse(a.reportAt)),unconfirmed,undated:missing,active,totals,daily:days,discounts:[...discounts.values()].sort((a,b)=>b.amount-a.amount),products:[...products.values()].sort((a,b)=>b.qty-a.qty||b.gross-a.gross),detail,rejectedQty,branches,mainBranch:main?.id};
}
function csvCell(value){let text=String(value??'');if(/^[\s]*[=+\-@]/.test(text)||/^[\t\r\n]/.test(text))text="'"+text;return '"'+text.replace(/"/g,'""')+'"';}
function csv(rows){return '\uFEFF'+rows.map(r=>r.map(csvCell).join(',')).join('\r\n');}
function whole(n){return Math.ceil(n/100);}
function displayAdjustment(rows,key,total){return whole(total)-rows.reduce((n,r)=>n+whole(r[key]),0);}
const api={whole,displayAdjustment,day,addDays,period,cents,escape,billRef,method,paid,aggregate,csv};root.NPXTableSalesCore=api;if(typeof module!=='undefined')module.exports=api;
})(typeof window!=='undefined'?window:globalThis);
