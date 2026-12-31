(function(){'use strict';
const $=id=>document.getElementById(id),say=s=>$('status').textContent=s;let model,sessionId,quote=null,cart=[],orderRequest=null,busy=false,timerController=null,requestedTableHandled=false,ordering=false;const money=n=>Number(n||0).toLocaleString('th-TH',{minimumFractionDigits:2,maximumFractionDigits:2});const good=i=>!['rejected','cancelled','canceled'].includes(String(i.status||'').toLowerCase());
function el(tag,text,parent){const e=document.createElement(tag);if(text!=null)e.textContent=text;if(parent)parent.append(e);return e;}
function button(text,fn,parent){const b=el('button',text,parent);b.type='button';b.onclick=async()=>{if(busy)return;busy=true;b.disabled=true;try{await fn();}catch(e){say(e.message);alert(e.message);}finally{busy=false;b.disabled=false;}};return b;}
function can(k){return model.context.permissions[k]===true;}
async function load(){model=await NPXStaff.call('bootstrap');$('identity').textContent=model.store_name+' • '+model.context.actor_name+' • '+({cashier:'แคชเชียร์',service:'พนักงานบริการ',kitchen:'ครัว'}[model.context.role]);$('tables').replaceChildren();if(model.context.role==='kitchen'){await kitchen();return;}for(const t of model.tables.sort((a,b)=>a.name.localeCompare(b.name,'th',{numeric:true}))){const card=el('article',null,$('tables'));el('h2','โต๊ะ '+t.name,card);el('p',t.session?'ยอด '+money(t.session.bill_amount)+' บาท':'ว่าง',card);if(t.session&&can('view_bill'))button('ดูรายการ',()=>open(t.session.id),card);else if(can('open_tables'))button('เปิดโต๊ะ + พิมพ์ QR',async()=>{const r=await NPXStaff.call('open_table',{table_id:t.id,request_id:crypto.randomUUID()});say('เปิดโต๊ะแล้ว ส่งคิว QR ไปคอมแคชเชียร์แล้ว');await load();await open(r.session_id);},card);}say('อัปเดต '+new Date().toLocaleTimeString('th-TH'));await openRequestedTable();}
async function openRequestedTable(){
 if(requestedTableHandled)return;requestedTableHandled=true;
 const p=new URLSearchParams(location.search),id=p.get('session_id');if(!id)return;
 if(!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id)||p.get('vid')!==model.context.vendor_id){say('ลิงก์บิลไม่ตรงร้านหรือไม่ถูกต้อง กรุณาเลือกโต๊ะจากผัง');return;}
 if(!can('view_bill')){say('บัญชีนี้ไม่มีสิทธิ์ดูรายการโต๊ะ');return;}
 if(!model.tables.some(t=>t.session?.id===id)){say('บิลนี้ปิดแล้วหรือไม่อยู่ในสาขาที่คุณมีสิทธิ์ กรุณาเลือกโต๊ะจากผัง');return;}
 await open(id,p.get('mode')==='order');
}
async function kitchen(){const rows=await NPXStaff.call('kitchen_orders');for(const o of rows){const card=el('article',null,$('tables'));el('h2','โต๊ะ '+o.table_name,card);for(const i of o.items.filter(good))el('p',i.qty+' × '+i.name+(i.option?' • '+i.option:''),card);button('อาหารพร้อม',async()=>{await NPXStaff.call('cashier_mutation',{resource:'rpc/update_table_order_status',body:{p_order_id:o.id,p_new_status:'ready'}});await load();},card);button('เสิร์ฟแล้ว',async()=>{await NPXStaff.call('cashier_mutation',{resource:'rpc/update_table_order_status',body:{p_order_id:o.id,p_new_status:'served'}});await load();},card);}}
async function open(id,orderMode=false){sessionId=id;cart=[];quote=null;await detail(orderMode);if(!$('detail').open)$('detail').showModal();}
async function detail(orderMode=ordering){
 ordering=Boolean(orderMode);timerController?.destroy();timerController=null;
 const d=await NPXStaff.call('table_detail',{session_id:sessionId}),p=$('contents');p.replaceChildren();$('detail').dataset.view=ordering?'order':'table';$('back').textContent=ordering?'← กลับรายละเอียดโต๊ะ':'← กลับผังโต๊ะ';
 const header=el('header',null,p);header.className='staff-table-heading';el('h2','โต๊ะ '+d.table_name,header);el('p','ยอดบิลปัจจุบัน '+money(d.session.bill_amount)+' บาท',header);
 if(d.session.session_status==='closed'){el('p','รับเงินและปิดโต๊ะแล้ว',p);return;}
 const mutable=d.session.session_status==='open'&&['unpaid',''].includes(d.session.payment_status||'');
 if(!ordering&&mutable&&(can('order_food')||can('manage_timers'))){const start=button('สั่งอาหารลงโต๊ะนี้',()=>detail(true),p);start.className='open-staff-order';}
 const orderHost=el('div',null,p),timerHost=el('section',null,p);
 if(can('manage_timers')){timerController=NPXTimedServices.mount(timerHost,()=>({url:CONFIG.supabaseUrl,key:CONFIG.supabaseKey,branchId:model.context.branch_id,staffToken:NPXStaff.read()?.staff_token,cashierPin:NPXStaff.credentials?.()?.cashier_pin}),async()=>{if($('detail').open)await detail();},ordering?{inlinePicker:true}:{summaryOnly:true});timerController.setSession(sessionId);}else timerHost.hidden=true;
 if(ordering){if(mutable&&(can('order_food')||can('manage_timers')))orderForm(orderHost);else el('p','บิลนี้กำลังเช็คบิล ไม่สามารถสั่งเพิ่มได้',orderHost);return;}
 el('h3','รายการในบิล',p);for(const o of d.orders.filter(o=>!['cancelled','canceled','rejected'].includes(o.order_status)))for(const i of o.items.filter(good))el('p',i.qty+' × '+i.name+' — '+money(Number(i.price)*Number(i.qty))+' บาท'+(i.option?' • '+i.option:'')+(i.note?' • '+i.note:''),p);
 const tools=el('div',null,p);tools.className='staff-table-tools';
 if(can('order_food'))for(const o of d.orders.filter(o=>!['cancelled','canceled','rejected'].includes(o.order_status)))button('ส่งพิมพ์ใบสั่งอาหาร '+String(o.id).slice(-6),async()=>{await NPXStaff.call('queue_order_print',{order_id:o.id,request_id:crypto.randomUUID()});alert('ส่งคิวพิมพ์แล้ว ระบบจะไม่พิมพ์ซ้ำรายการที่ส่งถึงเครื่องแล้ว');await detail();},tools);
 if(can('print_table_qr'))button('พิมพ์ QR สั่งอาหาร',()=>queue('table_qr'),tools);if(can('print_bill'))button('พิมพ์เช็คบิล',()=>queue('check_bill'),tools);
 if(can('transfer_qr'))button('สร้าง QR รับโอน / แนบสลิป',async()=>{quote=await NPXStaff.call('prepare_transfer',{session_id:sessionId});await transfer(p);},tools);
 const history=el('details',null,p);el('summary','ประวัติส่งพิมพ์ / สลิป',history);
 const printNames={queued:'รอคอมแคชเชียร์พิมพ์',claimed:'กำลังส่งพิมพ์',sent:'ส่งพิมพ์แล้ว',uncertain:'ไม่ทราบผล ตรวจเครื่องก่อนสั่งซ้ำ'};
 for(const x of d.prints.slice(0,5))el('p',(x.kind==='check_bill'?'เช็คบิล':x.kind==='order_ticket'?'ใบสั่งอาหาร':'QR')+' • '+x.name+' • '+printNames[x.state]+' • '+new Date(x.created_at).toLocaleString('th-TH'),history);
 for(const slip of d.slips)el('p','สลิปโดย '+slip.actor_name+' • '+({verified:'ตรวจผ่านและปิดโต๊ะแล้ว',pending_review:'รอแคชเชียร์ตรวจรับเงิน',processing:'กำลังตรวจสลิป'}[slip.state]||slip.state),history);
 button('อัปเดตรายการโต๊ะ',()=>detail(false),p);
}
async function queue(kind){await NPXStaff.call('queue_print',{session_id:sessionId,kind,request_id:crypto.randomUUID()});alert('ส่งคิวพิมพ์แล้ว คอมแคชเชียร์ต้องเปิดหน้าพนักงานและตัวช่วยพิมพ์');await detail();}
function orderForm(parent){
 const p=el('section',null,parent);p.className='staff-storefront';
 const top=el('div',null,p);top.className='order-catalog-top';el('h3','เลือกสินค้า / บริการ',top);
 const search=el('input',null,top);search.type='search';search.placeholder='ค้นหาสินค้า';search.setAttribute('aria-label','ค้นหาสินค้า');
 const chips=el('nav',null,top);chips.className='order-categories';chips.setAttribute('aria-label','หมวดสินค้า');let selected='';
 const list=el('div',null,p);list.className='order-products';const basket=el('div',null,p);basket.className='order-basket';basket.hidden=true;
 const status=el('p',null,p);status.setAttribute('role','status');status.className='order-status';
 const bar=el('div',null,p);bar.className='order-cartbar';bar.hidden=!can('order_food');
 const view=button('ตะกร้า',()=>{basket.hidden=!basket.hidden;if(!basket.hidden)basket.scrollIntoView?.({block:'nearest',behavior:'smooth'});},bar);
 const send=button('ส่งอาหารและส่งคิวพิมพ์',async()=>{if(!cart.length)throw Error('เลือกรายการอาหารก่อน');const request_id=orderRequest||(orderRequest=crypto.randomUUID());await NPXStaff.call('order_food',{session_id:sessionId,items:cart,request_id});cart=[];orderRequest=null;await detail();say('ส่งอาหารและคิวพิมพ์แล้ว คอมแคชเชียร์จะพิมพ์ตามหมวดที่ตั้งไว้');},bar);
 const drawCart=()=>{basket.replaceChildren();el('h3','ตะกร้ารายการใหม่',basket);let total=0,count=0;cart.forEach((i,index)=>{const m=model.menu.find(m=>m.id===i.id);total+=Number(m.price)*i.qty;count+=i.qty;const row=el('div',null,basket);row.className='order-basket-row';el('strong',i.qty+' × '+m.name+' • '+money(Number(m.price)*i.qty)+' บาท',row);const selected=(m.options||[]).map((g,n)=>(i.choices[n]||[]).length?g.name+': '+i.choices[n].map(v=>String(g.choices[v])).join(', '):'').filter(Boolean).join(' • ');if(selected)el('small',selected,row);if(i.note)el('small',i.note,row);button('−',()=>{i.qty--;if(i.qty<1)cart.splice(index,1);orderRequest=null;drawCart();},row).setAttribute('aria-label','ลดจำนวน '+m.name);button('+',()=>{if(i.qty<999)i.qty++;orderRequest=null;drawCart();},row).setAttribute('aria-label','เพิ่มจำนวน '+m.name);button('เอาออก',()=>{cart.splice(index,1);orderRequest=null;drawCart();},row);});view.textContent='🛒 '+count+' รายการ • '+money(total)+' บาท';send.disabled=!cart.length;};
 const categories=[{id:'',name:'ทั้งหมด'},...model.categories];for(const c of categories){const b=button(c.name,()=>{selected=c.id;draw();},chips);b.dataset.categoryId=c.id;}
 function draw(){
  timerController?.resetSelection();list.replaceChildren();for(const b of chips.querySelectorAll('button'))b.classList.toggle('active',b.dataset.categoryId===selected);
  const timed=new Set(model.categories.filter(c=>c.timed_service).map(c=>c.id)),term=search.value.trim().toLocaleLowerCase('th');
  const menu=model.menu.filter(m=>(!selected||m.category_id===selected)&&(!term||m.name.toLocaleLowerCase('th').includes(term))&&(can('order_food')||timed.has(m.category_id)));
  if(!menu.length)el('p','ไม่พบสินค้าในหมวดหรือคำค้นนี้',list);
  for(const m of menu){
   const row=el('article',null,list);row.className='order-product';const visual=el('div',null,row);visual.className='order-product-image';const placeholder=el('span','ไม่มีรูป',visual);
   if(m.image_url){try{const u=new URL(m.image_url,location.href);if(['http:','https:'].includes(u.protocol)){const image=el('img',null,visual);image.src=u.href;image.alt=m.name;image.loading='lazy';image.referrerPolicy='no-referrer';placeholder.hidden=true;image.onerror=()=>{image.remove();placeholder.hidden=false;};}}catch{}}
   const body=el('div',null,row);body.className='order-product-body';el('b',m.name,body);el('p',money(m.price)+(timed.has(m.category_id)?' บาท/ชั่วโมง':' บาท'),body).className='order-product-price';
   if(timed.has(m.category_id)){if(can('manage_timers'))button('เลือกเวลาเริ่ม',async()=>{await timerController.selectItem(m.id,row);},body).className='order-timer-add';else el('small','ให้เจ้าของร้านเปิดสิทธิ์ “จัดการบริการรายชั่วโมง”',body);continue;}
   const editor=el('details',null,body);editor.className='order-product-editor';el('summary','จำนวน / ตัวเลือก / หมายเหตุ',editor);
   const label=el('label','จำนวน',editor),qty=el('input',null,label);qty.type='number';qty.min='1';qty.max='999';qty.value='1';qty.setAttribute('aria-label','จำนวน '+m.name);
   const note=el('input',null,editor);note.placeholder='หมายเหตุ';note.maxLength=300;const groups=[];
   for(const g of m.options||[]){const l=el('label',g.name,editor),select=el('select',null,l);select.multiple=g.type==='multiple';if(!select.multiple)select.add(new Option('เลือกตัวเลือก',''));(g.choices||[]).forEach((v,n)=>select.add(new Option(typeof v==='string'?v:String(v),String(n))));groups.push({select,g});}
   const add=()=>{const n=Number(qty.value);if(!Number.isInteger(n)||n<1||n>999)throw Error('ตรวจจำนวนอาหาร');const choices=groups.map(({select,g})=>{const values=Array.from(select.selectedOptions).filter(o=>o.value!=='').map(o=>Number(o.value));const min=g.min??1,max=g.type==='multiple'?(g.max??1):1;if(values.length<min||values.length>max)throw Error('เลือกตัวเลือกให้ครบ: '+g.name);return values;});cart.push({id:m.id,qty:n,note:note.value.trim(),choices});orderRequest=null;drawCart();status.textContent='เพิ่ม '+m.name+' ลงตะกร้าแล้ว';editor.open=false;};
   const plus=button('+',()=>{if(groups.length){editor.open=true;groups[0].select.focus();}else add();},body);plus.className='order-product-add';plus.setAttribute('aria-label','เพิ่ม '+m.name);
   button('เพิ่มลงตะกร้า',add,editor);
  }
 }
 search.oninput=draw;draw();drawCart();
}
function promptpay(id,amount){const raw=String(id).replace(/\D/g,''),tag=(id,v)=>id+String(v.length).padStart(2,'0')+v;let target;if(raw.length===10)target=tag('01','0066'+raw.slice(1));else if(raw.length===13)target=tag('02',raw);else if(raw.length===15)target=tag('03',raw);else throw Error('ตรวจเลขพร้อมเพย์สาขา');let payload='000201010212'+tag('29',tag('00','A000000677010111')+target)+'53037645802TH'+tag('54',Number(amount).toFixed(2))+'6304';let crc=65535;for(const c of payload){crc^=c.charCodeAt(0)<<8;for(let i=0;i<8;i++)crc=(crc&32768?crc<<1^4129:crc<<1)&65535;}return payload+crc.toString(16).toUpperCase().padStart(4,'0');}
async function compress(file){if(!/^image\/(jpeg|png|webp)$/.test(file.type))throw Error('แนบภาพ JPG PNG หรือ WebP');if(file.size<=4194304)return file;const image=await createImageBitmap(file);const c=document.createElement('canvas'),scale=Math.min(1,1800/Math.max(image.width,image.height));c.width=Math.round(image.width*scale);c.height=Math.round(image.height*scale);c.getContext('2d').drawImage(image,0,0,c.width,c.height);image.close();const blob=await new Promise(resolve=>c.toBlob(resolve,'image/jpeg',.85));if(!blob||blob.size>4194304)throw Error('ภาพใหญ่เกิน 4 MB');return blob;}
async function transfer(parent){const p=el('section',null,parent);el('h3','รับโอน '+money(quote.amount)+' บาท',p);el('p','ยอดถูกล็อกแล้ว หากต้องสั่งเพิ่มให้ยกเลิก QR ก่อน',p);if(quote.payment_account.type==='promptpay'){const canvas=el('canvas',null,p);new QRious({element:canvas,value:promptpay(quote.payment_account.promptpay,quote.amount),size:300});el('p','พร้อมเพย์ '+quote.payment_account.promptpay,p);}else el('p',quote.payment_account.bank_info,p);
 if(can('submit_slip')){const input=el('input',null,p);input.type='file';input.accept='image/jpeg,image/png,image/webp';input.capture='environment';const send=async mode=>{if(!input.files[0])throw Error('ถ่ายรูปหรือเลือกสลิปก่อน');const file=await compress(input.files[0]),intent=await NPXStaff.call('reserve_slip',{quote_id:quote.id,request_id:crypto.randomUUID(),mime:file.type,size:file.size,mode});const response=await fetch(CONFIG.supabaseUrl+'/storage/v1/object/upload/sign/slip-images/'+intent.object_path.split('/').map(encodeURIComponent).join('/')+'?token='+encodeURIComponent(intent.upload_token),{method:'PUT',headers:{'Content-Type':file.type,apikey:CONFIG.supabaseKey},body:file});if(!response.ok)throw Error('อัปโหลดสลิปไม่สำเร็จ');const result=await NPXStaff.call('submit_slip',{submission_id:intent.id});alert(result.state==='verified'?'ตรวจผ่าน รับเงินและปิดโต๊ะแล้ว':'ส่งสลิปแล้ว รอแคชเชียร์ตรวจรับเงิน');await detail();await load();};if(can('verify_slip'))button('ตรวจสลิปและปิดโต๊ะเมื่อผ่าน',()=>send('auto'),p);button('ส่งให้แคชเชียร์ตรวจ',()=>send('manual'),p);}
 button('ยกเลิก QR เพื่อสั่งเพิ่ม',async()=>{await NPXStaff.call('cancel_transfer',{quote_id:quote.id});quote=null;await detail();},p);
}
$('detail').addEventListener('close',()=>{timerController?.destroy();timerController=null;});
$('refresh').onclick=()=>load().catch(e=>say(e.message));$('back').onclick=()=>{if(busy)return;if(ordering){if(cart.length&&!confirm('ยังมีสินค้าในตะกร้าที่ยังไม่ส่ง ต้องการกลับรายละเอียดโต๊ะและล้างตะกร้าหรือไม่?'))return;cart=[];orderRequest=null;detail(false).catch(e=>say(e.message));return;}timerController?.destroy();timerController=null;$('detail').close();load().catch(e=>say(e.message));};load().catch(e=>{say(e.message);button('เข้า LINE ใหม่',()=>NPXStaff.start(new URLSearchParams(location.search).get('vid')),$('tables'));});
})();
