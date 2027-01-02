'use strict';
const {JSDOM}=require('jsdom'),fs=require('node:fs'),assert=require('node:assert/strict');
(async()=>{
const app=new JSDOM('<body></body>',{url:'https://xpert-digital-max.github.io/POS/restaurant-orders.html',runScripts:'outside-only'}),w=app.window,drawn=[];
w.HTMLCanvasElement.prototype.getContext=function(){return{font:'',measureText:t=>({width:t.length*10}),fillRect(){},fillText(t){drawn.push({text:t,font:this.font});},drawImage(){}};};w.HTMLCanvasElement.prototype.toDataURL=()=> 'data:image/png;base64,PNG';
w.eval(fs.readFileSync(__dirname+'/../../staff-print-relay.js','utf8'));
const snapshot={store_name:'ร้าน',table_name:'32',session_id:'SESSION',bill_number:'20270102-007',reprint_count:2,items:[{name:'น้ำ',qty:1,price:40,note:'ไม่เย็น'}],gross:40,net:40,requested_by:'ฝ้าย',requested_at:'2027-01-02T12:00Z'};
w.NPXStaffPrintRelay.image({id:'PRINT',kind:'check_bill',snapshot},576);assert(drawn.some(x=>x.text==='เลขบิล 20270102-007'));assert(drawn.some(x=>x.text==='พิมพ์ซ้ำ ครั้งที่ 2'));assert(drawn.some(x=>x.text==='ไม่เย็น'));
drawn.length=0;w.NPXStaffPrintRelay.image({id:'P',kind:'check_bill',snapshot:{...snapshot,reprint_count:0}},576);assert(!drawn.some(x=>x.text.includes('พิมพ์ซ้ำ')));
let html='';w.open=()=>({document:{open(){},write(s){html=s;},close(){}},close(){}});w.NPXStaff={call:async()=>({id:'P',snapshot})};await w.NPXStaffPrintRelay.browserPrint('check_bill','SESSION',(title,s)=>s);assert(html.includes('เลขบิล 20270102-007'));assert(html.includes('พิมพ์ซ้ำ ครั้งที่ 2'));
w.eval(fs.readFileSync(__dirname+'/../../printer-client.js','utf8'));w.localStorage.setItem('npx_print_pairing_token','PAIR');w.localStorage.setItem('npx_printers_v1:V:B',JSON.stringify({enabled:true,usb:'POS80',width:576,fallback:'cashier',routes:{}}));let body;w.fetch=async(u,o)=>{body=JSON.parse(o.body);return{ok:true,json:async()=>({status:'sent'})};};drawn.length=0;
await w.NPXPrinting.printOrder({id:'ORDER',order_number:'20270102-003',displayTitle:'โต๊ะ 32',items:[{name:'ปลาเผา',qty:2,category_id:'C',note:'ไม่เผ็ด',option:'แยกน้ำจิ้ม'}]},{vendorId:'V',branchId:'B'});
assert(drawn.some(x=>x.text==='2 x ปลาเผา'&&x.font==='bold 38px Tahoma, sans-serif'));assert(drawn.some(x=>x.text.includes('20270102-003')));assert(drawn.some(x=>x.text==='หมายเหตุ: ไม่เผ็ด'&&x.font==='bold 30px Tahoma, sans-serif'));assert.equal(body.jobs[0].destination.name,'POS80');assert.equal(w.localStorage.getItem('npx_print_pairing_token'),'PAIR');w.close();console.log('PASS document receipts: bill number and repeat label on raster/browser, first copy clean, larger item/note fonts, order number and printer pairing preserved.');
})().catch(e=>{console.error(e);process.exit(1);});
