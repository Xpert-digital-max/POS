(function(root){'use strict';
const C=root.NPXTableSalesCore;
function enrich(model,entries,range){
 const active=(entries||[]).filter(e=>!e.voided_at&&e.business_day>=range.from&&e.business_day<=range.to);
 const expenses=active.filter(e=>e.entry_kind==='expense'),manual=active.filter(e=>e.entry_kind==='manual_sale');
 model.dailyEntries=entries||[];model.expenses=expenses;model.manualSales=[];model.totals.posNet=model.totals.net;
 model.totals.manualNet=0;model.totals.expenses=expenses.reduce((n,e)=>n+C.cents(e.amount),0);
 for(const e of manual){const id='manual:'+e.id,net=C.cents(e.amount),s={id,ref:'MANUAL-'+e.id.replace(/-/g,'').toUpperCase(),net,gross:net,discount:0,rounding:0,method:'cash',reportAt:e.business_day+'T06:00:00+07:00',manual:true,tableName:'สรุปบิลมือ',reportBranch:e.branch_id,source:e};
  model.manualSales.push(s);model.totals.manualNet+=net;
  const item={id:'manual-category:'+e.category_id,name:'สรุปบิลมือ — '+e.category_name+(e.unit?' ('+e.unit+')':''),category_id:e.category_id,qty:e.quantity==null?0:Number(e.quantity),amount:net,excluded:false,manual:true,unknownQty:e.quantity==null};
  model.detail.set(id,[{id,rows:[item]}]);
  let day=model.daily.find(d=>d.day===e.business_day);if(!day){day={day:e.business_day,count:0,net:0,cash:0,transfer:0,discount:0};model.daily.push(day);}day.net+=net;day.cash+=net;day.manualCount=(day.manualCount||0)+1;
 }
 model.totals.net+=model.totals.manualNet;model.totals.cash+=model.totals.manualNet;model.totals.gross+=model.totals.manualNet;model.totals.sales+=model.totals.manualNet;
 model.totals.manualCount=manual.length;model.totals.remittance=model.totals.net-model.totals.expenses;
 model.accountingDays=model.daily.map(d=>{const expense=expenses.filter(e=>e.business_day===d.day).reduce((n,e)=>n+C.cents(e.amount),0);return{...d,expense,remittance:d.net-expense};});
 return model;
}
function qty(row){return row.unknownQty?(row.qty>0?row.qty+' + ไม่ระบุบางส่วน':'ไม่ระบุ'):String(row.qty??0);}
root.NPXDailyAccounting={enrich,qty};if(typeof module!=='undefined')module.exports=root.NPXDailyAccounting;
})(typeof window!=='undefined'?window:globalThis);
