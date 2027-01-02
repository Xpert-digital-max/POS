(function(){'use strict';
window.NPXStaffQrPreview={create(call,onQueued){
 const attempts=new Map();let current=null;
 function node(tag,text,parent){const n=document.createElement(tag);if(text)n.textContent=text;parent?.append(n);return n;}
 return {async open(session){
  if(current?.open)throw Error('ปิดตัวอย่าง QR เดิมก่อน');
  if(typeof QRious!=='function')throw Error('โหลดตัวสร้าง QR ไม่สำเร็จ กรุณาโหลดหน้าใหม่');
  const d=node('dialog');d.className='staff-qr-preview';d.setAttribute('aria-label','ตัวอย่าง QR สั่งอาหาร');document.body.append(d);current=d;
  const title=node('h2','ตัวอย่าง QR สั่งอาหาร',d),info=node('p','กำลังโหลด QR…',d),visual=node('div',null,d),status=node('p',null,d);status.setAttribute('role','status');
  const confirm=node('button','ยืนยันพิมพ์ QR',d);confirm.type='button';confirm.disabled=true;
  const reload=node('button','โหลด QR ใหม่',d);reload.type='button';reload.hidden=true;
  const close=node('button','ปิดตัวอย่าง',d);close.type='button';
  node('p','ปิดตัวอย่างนี้ไม่ปิดโต๊ะ ลูกค้ายังใช้ QR ที่สแกนแล้วได้',d).className='qr-note';
  let busy=false,preview=null,attempt=attempts.get(session),done=false;
  const dismiss=()=>{if(!busy)d.close();};close.onclick=dismiss;
  d.addEventListener('cancel',e=>{if(busy)e.preventDefault();});d.addEventListener('close',()=>{d.remove();if(current===d)current=null;});d.showModal();
  async function load(){
   confirm.disabled=true;reload.hidden=true;visual.replaceChildren();status.textContent='';
   try{
    const p=await call('table_qr_preview',{session_id:session});
    if(!d.open)return;
    const u=new URL(p.order_url);
    if(u.origin!=='https://xpert-digital-max.github.io'||u.pathname!=='/POS/table-order.html'||u.searchParams.get('session_id')!==session||p.session_id!==session||!p.table_id||!p.table_token||u.searchParams.get('table_token')!==p.table_token||u.hash)throw Error('QR ไม่ตรงกับบิล กรุณาโหลดตัวอย่างใหม่');
    preview=p;title.textContent='โต๊ะ '+p.table_name;info.textContent=(p.store_name||'')+' • บิล '+session.slice(-8);
    const qr=new QRious({value:p.order_url,size:384,padding:20,level:'M'}),image=node('img',null,visual);image.src=qr.toDataURL();image.alt='QR สั่งอาหาร โต๊ะ '+p.table_name;image.width=384;image.height=384;
    node('p','ให้ลูกค้าสแกนจากจอนี้เพื่อดูเมนูและสั่งอาหารได้ทันที',visual);
    if(attempt&&(attempt.expected_order_url!==p.order_url||attempt.expected_table_id!==p.table_id)){
     status.textContent='มีคำขอพิมพ์ก่อนหน้าที่ยังไม่ทราบผล กรุณาตรวจประวัติพิมพ์กับแคชเชียร์ก่อน';return;
    }
    confirm.disabled=false;
   }catch(e){if(!d.open)return;preview=null;visual.replaceChildren();info.textContent='ยังแสดง QR ไม่ได้';status.textContent=e.message;reload.hidden=false;}
  }
  reload.onclick=load;
  confirm.onclick=async()=>{
   if(busy||done||!preview)return;busy=true;confirm.disabled=true;close.disabled=true;reload.hidden=true;
   attempt=attempt||{session_id:session,expected_table_id:preview.table_id,expected_order_url:preview.order_url,request_id:crypto.randomUUID()};attempts.set(session,attempt);
   try{
    const job=await call('confirm_table_qr',attempt);done=true;attempts.delete(session);
    status.textContent=({queued:'ส่งคิวพิมพ์แล้ว รอคอมแคชเชียร์และตัวช่วยพิมพ์',claimed:'กำลังส่งไปเครื่องพิมพ์',sent:'ระบบบันทึกว่าส่งพิมพ์แล้ว',uncertain:'ไม่ทราบผลพิมพ์ กรุณาตรวจเครื่องและกระดาษก่อนสั่งซ้ำ'})[job.state]||'รับคำขอพิมพ์แล้ว ตรวจประวัติที่แคชเชียร์';confirm.textContent='ส่งคำขอแล้ว';
    try{await onQueued?.(session);}catch{status.textContent+=' • โหลดประวัติใหม่ได้จากรายละเอียดโต๊ะ';}
   }catch(e){
    status.textContent=e.message;
    if(e.message.includes('QR เปลี่ยนแล้ว')){attempts.delete(session);attempt=null;preview=null;visual.replaceChildren();reload.hidden=false;}
    else{confirm.textContent='ตรวจคำขอเดิม / ลองยืนยันอีกครั้ง';confirm.disabled=false;}
   }finally{busy=false;close.disabled=false;}
  };
  await load();return d;
 }};
}};
})();
