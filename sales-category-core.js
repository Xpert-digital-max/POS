(function(root){'use strict';
function allocate(total,weights){if(!Number.isSafeInteger(total)||total<0||weights.some(x=>!Number.isSafeInteger(x)||x<0))throw Error('ยอดหมวดสินค้าไม่ถูกต้อง');if(!weights.length)return[];let values=weights;let sum=weights.reduce((a,b)=>a+b,0);if(!Number.isSafeInteger(sum))throw Error('ยอดหมวดสินค้าสูงเกินขอบเขตคำนวณ');if(!sum){values=weights.map(()=>1);sum=values.length;}const denominator=BigInt(sum),big=BigInt(total);const parts=values.map((w,index)=>({index,amount:Number(big*BigInt(w)/denominator),remainder:big*BigInt(w)%denominator}));let remaining=total-parts.reduce((n,x)=>n+x.amount,0);const ranked=[...parts].sort((a,b)=>a.remainder===b.remainder?a.index-b.index:a.remainder>b.remainder?-1:1);for(let i=0;i<remaining;i++)ranked[i].amount++;return parts.map(x=>x.amount);}
function group(model,{mainCategories=[],categories=[],menuItems=[]}={}){
const mainsById=new Map(mainCategories.map(m=>[String(m.id),m])),subsById=new Map(categories.map(c=>[String(c.id),c])),menuById=new Map(menuItems.map(i=>[String(i.id),i]));
const mains=new Map(),subs=new Map(),products=new Map();let mismatchBills=0;
function add(map,key,base,qty,gross,net,method,billId,unknownQty=false){const row=map.get(key)||{...base,qty:0,gross:0,net:0,cash:0,transfer:0,other:0,credit:0,billIds:new Set()};row.unknownQty=Boolean(row.unknownQty||unknownQty);row.qty+=qty;row.gross+=gross;row.net+=net;row[method]+=net;row.billIds.add(billId);map.set(key,row);}
for(const bill of [...model.bills,...(model.credits||[]),...(model.manualSales||[])]){const lines=[];for(const order of model.detail.get(bill.id)||[])for(const [index,item] of (order.rows||[]).entries())if(!item.excluded){const catId=String(item.category_id||menuById.get(String(item.id))?.category_id||'');const cat=subsById.get(catId);const main=mainsById.get(String(cat?.main_category_id||''));lines.push({item,allowed:bill.discount_eligibility?.[order.id+':'+index]?.allowed!==false,weight:item.amount,subId:catId||'__unassigned',subName:cat?.name||(catId?'หมวดย่อยเดิม/ไม่พบชื่อ':'ไม่ระบุหมวดย่อย'),mainId:main?.id||'__unassigned',mainName:main?.name||'ยังไม่จัดหมวดหลัก'});}
 const hasDetails=lines.length>0;
 if(!lines.length)lines.push({item:{name:'บิลที่ไม่มีรายละเอียดอาหาร',qty:0},allowed:true,weight:1,subId:'__missing',subName:'ไม่มีรายละเอียดอาหาร',mainId:'__unassigned',mainName:'ยังไม่จัดหมวดหลัก'});
 const raw=lines.reduce((n,x)=>n+x.weight,0);if(raw!==bill.gross)mismatchBills++;
 if(bill.discount_type==='percent'&&bill.discount_eligibility&&raw<bill.gross&&hasDetails)lines.push({item:{name:'ยอดบิลส่วนที่ไม่มีรายละเอียดอาหาร',qty:0},allowed:true,weight:bill.gross-raw,subId:'__missing',subName:'ไม่มีรายละเอียดอาหาร',mainId:'__unassigned',mainName:'ยังไม่จัดหมวดหลัก'});
 const gross=allocate(bill.gross,lines.map(x=>x.weight));let net;
 if(bill.discount_type==='percent'&&bill.discount_eligibility){
  const eligible=lines.map((x,i)=>x.allowed?gross[i]:0);
  if(bill.discount>eligible.reduce((n,x)=>n+x,0))throw Error('รายละเอียดฐานลดเปอร์เซ็นต์ไม่ตรงยอดบิล กรุณาตรวจสอบบิล');
  const discount=allocate(bill.discount,eligible),rounding=allocate(bill.rounding||0,gross);
  net=gross.map((x,i)=>x-discount[i]+rounding[i]);
  if(net.reduce((n,x)=>n+x,0)!==bill.net)throw Error('ยอดสุทธิไม่ตรงรายละเอียดบิล');
 }else net=allocate(bill.net,lines.map(x=>x.weight));
 lines.forEach((line,i)=>{const qty=Number(line.item.qty||0);const base={mainId:line.mainId,subId:line.subId};add(mains,line.mainId,{id:line.mainId,name:line.mainName,...base},qty,gross[i],net[i],bill.method,bill.id,line.item.unknownQty);const subKey=JSON.stringify([line.mainId,line.subId]);add(subs,subKey,{id:line.subId,name:line.subName,...base},qty,gross[i],net[i],bill.method,bill.id,line.item.unknownQty);const key=JSON.stringify([line.mainId,line.subId,line.item.id||'',line.item.name||'']);add(products,key,{id:key,name:line.item.name||'ไม่ระบุสินค้า',...base},qty,gross[i],net[i],bill.method,bill.id,line.item.unknownQty);});
}
const sorted=map=>[...map.values()].sort((a,b)=>b.net-a.net||a.name.localeCompare(b.name,'th',{numeric:true}));
const result={mains:sorted(mains),subs:sorted(subs),products:sorted(products),mismatchBills};
result.scope=(mainId='',subId='')=>{if(mainId&&!result.mains.some(m=>m.id===mainId))throw Error('ไม่พบหมวดหลักในรายงาน');if(subId&&!result.subs.some(s=>s.id===subId&&s.mainId===mainId))throw Error('ไม่พบหมวดย่อยในหมวดหลักนี้');const rows=!mainId?result.mains:!subId?result.subs.filter(s=>s.mainId===mainId):result.products.filter(p=>p.mainId===mainId&&p.subId===subId);const bills=new Set();const totals={unknownQty:false,qty:0,gross:0,net:0,cash:0,transfer:0,other:0,credit:0,count:0};for(const r of rows){totals.unknownQty=totals.unknownQty||r.unknownQty;for(const k of ['qty','gross','net','cash','transfer','other','credit'])totals[k]+=r[k];for(const id of r.billIds)bills.add(id);}totals.count=bills.size;return{rows,totals,mainId,subId,filtered:Boolean(mainId),level:!mainId?'หมวดหลัก':!subId?'หมวดย่อย':'สินค้า',caption:!mainId?'ทุกหมวดหลัก':result.mains.find(m=>m.id===mainId).name+(subId?' / '+result.subs.find(s=>s.mainId===mainId&&s.id===subId).name:''),note:'ยอดสุทธิกระจายตามสัดส่วนอาหารในแต่ละบิล รวมส่วนลดและการปัดเศษแล้ว • รวมเครดิตแยกจากรับเงินจริง • จัดหมวดตามการตั้งค่าปัจจุบัน'+((model.manualSales||[]).length?' • บิลมือเป็นยอดสุทธิ ไม่ทราบส่วนลดเดิม':'')};};
return result;
}
root.NPXSalesCategories={allocate,group};if(typeof module!=='undefined')module.exports=root.NPXSalesCategories;
})(typeof window!=='undefined'?window:globalThis);
