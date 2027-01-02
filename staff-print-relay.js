(function(root){'use strict';
const labels={queued:'รอพิมพ์',claimed:'กำลังส่งพิมพ์',sent:'ส่งพิมพ์แล้ว',uncertain:'ไม่ทราบผลพิมพ์ ตรวจเครื่องก่อนสั่งซ้ำ'};
function image(job,width){const s=job.snapshot,c=document.createElement('canvas');c.width=width;const ctx=c.getContext('2d'),lines=[];function wrap(text,size=26,bold=false){ctx.font=(bold?'bold ':'')+size+'px Tahoma,sans-serif';let line='';for(const ch of String(text||'')){if(ch==='\n'||ctx.measureText(line+ch).width>width-40){lines.push({text:line,size,bold});line=ch==='\n'?'':ch;}else line+=ch;}lines.push({text:line,size,bold});}
 wrap(s.store_name,30,true);wrap(job.kind==='table_qr'?'สแกนสั่งอาหาร':'ใบเรียกเก็บเงิน',32,true);wrap('โต๊ะ '+s.table_name,34,true);let qr=null;if(job.kind==='table_qr'){qr=new QRious({value:s.table_token?new URL('table-order.html?'+new URLSearchParams({table_token:s.table_token,session_id:s.session_id}),location.href).href:s.order_url,size:Math.min(360,width-40),level:'M'});wrap('อ้างอิงโต๊ะ '+s.session_id,20);}else{wrap('เลขบิล '+(s.bill_number||s.session_id),28,true);if(Number(s.reprint_count)>0)wrap('พิมพ์ซ้ำ ครั้งที่ '+s.reprint_count,30,true);for(const i of s.items||[]){wrap(i.qty+' × '+i.name+'   '+(Number(i.qty)*Number(i.price)).toFixed(2),28,true);if(i.option)wrap(i.option,24);if(i.note)wrap(i.note,24);}wrap('ยอดก่อนส่วนลด '+Number(s.gross||0).toFixed(2));if(Number(s.discount)>0)wrap('ส่วนลด '+(s.discount_category||'')+'  -'+Number(s.discount).toFixed(2));if(Number(s.rounding)>0)wrap('ปัดยอดขึ้น +'+Number(s.rounding).toFixed(2));wrap('สุทธิ '+Number(s.net).toFixed(2)+' บาท',34,true);wrap('ใบเช็คบิล ไม่ใช่หลักฐานรับเงิน',22);}
 wrap('ผู้สั่งพิมพ์: '+s.requested_by,26,true);wrap(new Date(s.requested_at).toLocaleString('th-TH'),22);wrap('อ้างอิงพิมพ์ '+job.id,19);wrap('---------- จบรายการ ----------',22);
 const height=40+lines.reduce((n,l)=>n+l.size+12,0)+(qr?qr.size+20:0);if(height>12000)throw Error('บิลยาวเกินขนาดที่ตัวช่วยรองรับ ยังไม่ส่งพิมพ์ กรุณาพิมพ์ผ่านหน้ารายงาน');c.height=height;ctx.fillStyle='#fff';ctx.fillRect(0,0,width,height);ctx.fillStyle='#000';let y=20;if(qr){ctx.drawImage(qr.canvas,(width-qr.size)/2,y);y+=qr.size+20;}for(const l of lines){ctx.font=(l.bold?'bold ':'')+l.size+'px Tahoma,sans-serif';ctx.textBaseline='top';ctx.fillText(l.text,20,y);y+=l.size+12;}return c.toDataURL('image/png').split(',')[1];}
function start(getContext){let running=false,stopped=false,device;try{device=localStorage.getItem('npx_staff_print_device');if(!device){device=crypto.randomUUID();localStorage.setItem('npx_staff_print_device',device);}}catch{device=crypto.randomUUID();}
 async function tick(){
  if(running||stopped)return;
  running=true;
  try{
   while(!stopped){
    const c=getContext();if(!c?.vendorId||!c.branchId)return;
    const cfg=NPXPrinting.load(c.vendorId,c.branchId);if(!cfg.enabled||(!cfg.usb&&!NPXPrinting.privateIP(cfg.ip)))return;
    let job;
    try{
     job=(await NPXStaff.call('claim_print',{device_id:device})).job;if(!job)return;
     if(job.vendor_id!==c.vendorId||job.branch_id!==c.branchId)throw Error('สิทธิ์สาขาเปลี่ยนแล้ว กรุณาโหลดหน้าแคชเชียร์ใหม่');
     const result=job.kind==='order_ticket'?await NPXPrinting.printOrder(job.snapshot.order,c):await NPXPrinting.printDocument(job.id,image(job,cfg.width),c);
     if(result?.status!=='sent')throw Error('ยังไม่ยืนยันรับงานพิมพ์ ตรวจเครื่องก่อนสั่งซ้ำ');
     await NPXStaff.call('finish_print',{id:job.id,claim_id:job.claim_id,device_id:device,sent:true});
     root.dispatchEvent(new CustomEvent('npx-staff-prints'));
    }catch(e){
     if(job){try{await NPXStaff.call('finish_print',{id:job.id,claim_id:job.claim_id,device_id:device,sent:false,error:e.message});}catch{}}
     console.warn('Staff print relay:',e.message);return;
    }
    // A completed job frees the next one immediately; idle/error polling stays at four seconds.
   }
  }finally{running=false;}
 }
 const timer=setInterval(tick,4000);tick();return()=>{stopped=true;clearInterval(timer);};
}
async function history(parent,session){parent.replaceChildren();const d=await NPXStaff.call('table_detail',{session_id:session});for(const p of d.prints){const line=document.createElement('p');line.textContent=(p.kind==='check_bill'?'เช็คบิล':p.kind==='order_ticket'?'ใบสั่งอาหาร':'QR')+' • '+p.name+' • '+Number(p.amount||0).toFixed(2)+' บาท • '+labels[p.state]+' • '+new Date(p.created_at).toLocaleString('th-TH');parent.append(line);}for(const s of d.slips){const line=document.createElement('p');line.textContent='สลิป: '+s.actor_name+' • '+(s.state==='verified'?'ตรวจผ่านและปิดโต๊ะแล้ว':s.state==='processing'?'กำลังตรวจสลิป':'รอตรวจรับเงิน');if(s.slip_url){const a=document.createElement('a');a.href=s.slip_url;a.target='_blank';a.rel='noopener';a.textContent=' ดูภาพสลิป';line.append(a);}if(s.result?.msg)line.append(document.createTextNode(' • '+s.result.msg));parent.append(line);}}
async function badges(parent){const rows=await NPXStaff.call('branch_prints');const seen=new Set();for(const p of rows){if(p.kind!=='check_bill'||seen.has(p.table_id))continue;seen.add(p.table_id);const card=parent.querySelector('[data-table-id="'+p.table_id+'"]');if(!card||card.dataset.sessionId!==p.table_session_id)continue;card.querySelector('.staff-print-badge')?.remove();const label=document.createElement('div');label.className='staff-print-badge';label.style.cssText='margin-top:8px;font-size:14px;color:#164f86';label.textContent='เช็คบิล: '+p.actor_name+' • '+labels[p.state];card.append(label);}}
async function browserPrint(kind,session,buildDocument,requestId){
 const popup=window.open('','_blank','width=420,height=720');
 try{const job=await NPXStaff.call('browser_print',{session_id:session,kind,request_id:requestId||crypto.randomUUID()}),s=job.snapshot,E=v=>String(v??'').replace(/[&<>"']/g,ch=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[ch]));
 let content='<div class="ticket80"><h2>'+E(s.store_name)+'</h2><h2>โต๊ะ '+E(s.table_name)+'</h2>';
 if(kind==='table_qr'){const qr=new QRious({value:s.order_url,size:360});content+='<h3>สแกนสั่งอาหาร</h3><img class="qr80" src="'+qr.toDataURL()+'">';}
 else{content+='<h2>ใบเรียกเก็บเงิน</h2><h3>เลขบิล '+E(s.bill_number||s.session_id)+'</h3>'+(Number(s.reprint_count)>0?'<h3>พิมพ์ซ้ำ ครั้งที่ '+E(s.reprint_count)+'</h3>':'');for(const i of s.items||[])content+='<div class="row80"><span>'+E(i.qty)+' × '+E(i.name)+'</span><span>'+E((Number(i.qty)*Number(i.price)).toFixed(2))+'</span></div>'+(i.option?'<div>'+E(i.option)+'</div>':'')+(i.note?'<div>'+E(i.note)+'</div>':'');content+='<p>ยอดก่อนส่วนลด '+E(Number(s.gross).toFixed(2))+'</p><p>ส่วนลด '+E(Number(s.discount||0).toFixed(2))+'</p><h2>สุทธิ '+E(Number(s.net).toFixed(2))+' บาท</h2><p>ใบเช็คบิล ไม่ใช่หลักฐานรับเงิน</p>';}
 content+='<div class="sep"></div><p>ผู้สั่งพิมพ์: '+E(s.requested_by)+'</p><p>'+E(new Date(s.requested_at).toLocaleString('th-TH'))+'</p><p>อ้างอิง '+E(job.id)+'</p><p>---------- จบรายการ ----------</p></div>';
 if(!popup)throw Error('เบราว์เซอร์ปิดกั้นหน้าพิมพ์ กรุณาอนุญาตป๊อปอัปแล้วกดใหม่');popup.document.open();popup.document.write(buildDocument('เช็คบิล / QR',content));popup.document.close();
 }catch(e){popup?.close();throw e;}
}
root.NPXStaffPrintRelay={start,history,badges,image,browserPrint};
})(typeof window!=='undefined'?window:globalThis);
