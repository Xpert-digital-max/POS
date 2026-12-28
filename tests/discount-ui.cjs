'use strict';
const vm=require('node:vm'),fs=require('node:fs'),assert=require('node:assert/strict');
const src=fs.readFileSync(require('node:path').join(__dirname,'../restaurant-orders.html'),'utf8');
function fn(name){let start=src.indexOf('        function '+name+'(');if(start<0)start=src.indexOf('        async function '+name+'(');let end=src.indexOf('\n        }',start);assert.ok(start>=0&&end>start,name);return src.slice(start,end+10);}
const fields={billDiscountValue:{value:'10'},billDiscountType:{value:'percent'},billDiscountCategory:{value:'สมาชิก'},billDiscountNote:{value:'VIP'}};
let printed='',warning='';const ctx={currentViewingSession:{bill_amount:90,discount_type:'percent',discount_value:10,discount_amount:10,discount_category:'สมาชิก',discount_note:'VIP',session_status:'open',payment_status:'unpaid'},currentViewingTable:{table_name:'A1'},currentTableOrders:[{items:[{name:'อาหาร',qty:1,price:100},{name:'ยกเลิก',qty:1,price:60,status:'rejected'}]}],document:{getElementById:id=>fields[id]},alert:x=>{warning=x;},printHtml80mm:(title,html)=>{printed=html;},cleanSystemPaymentNote:x=>x,console};
vm.createContext(ctx);for(const name of ['billEscape','billDiscountEditable','billDiscountDirty','legacyPrintCustomerBill'])vm.runInContext(fn(name),ctx);
assert.equal(ctx.billDiscountDirty(),false);ctx.legacyPrintCustomerBill();assert.match(printed,/฿100.00/);assert.match(printed,/-฿10.00/);assert.match(printed,/฿90.00/);assert.match(printed,/สมาชิก 10%/);assert.ok(!printed.includes('ยกเลิก'));
ctx.currentTableOrders[0].items.push({name:'ห้ามลดเปอร์เซ็นต์',qty:1,price:100});ctx.currentViewingSession.bill_amount=190;ctx.currentViewingSession.percent_discount_eligible_amount=100;ctx.currentViewingSession.percent_discount_excluded_amount=100;ctx.legacyPrintCustomerBill();assert.match(printed,/ฐานคำนวณลด %/);assert.match(printed,/ยอดห้ามลด %/);assert.match(printed,/฿190.00/);
fields.billDiscountValue.value='20';assert.equal(ctx.billDiscountDirty(),true);printed='';ctx.legacyPrintCustomerBill();assert.equal(printed,'');assert.match(warning,/บันทึก/);
for(const payment_status of ['paid','verified','pending_review','waiting_transfer'])assert.equal(ctx.billDiscountEditable({session_status:'open',payment_status}),false);
assert.equal(ctx.billEscape('<script>"'), '&lt;script&gt;&quot;');
assert.match(src,/!force && billDiscountDirty\(\)/);assert.match(src,/staff_close_bill_snapshot/);
console.log('PASS: receipt gross/discount/net, excluded items, unsaved draft blocks printing, paid states and escaping.');

fields.billDiscountPresets={style:{}};for(const name of ['toggleBillDiscountPresets','selectBillDiscountPercent'])vm.runInContext(fn(name),ctx);for(const n of [10,15,20]){ctx.selectBillDiscountPercent(n);assert.equal(fields.billDiscountType.value,'percent');assert.equal(fields.billDiscountValue.value,String(n));assert.equal(fields.billDiscountPresets.style.display,'flex');}fields.billDiscountType.value='amount';ctx.toggleBillDiscountPresets();assert.equal(fields.billDiscountPresets.style.display,'none');console.log('PASS: 10/15/20 percent presets only fill the draft, and amount mode hides presets.');
