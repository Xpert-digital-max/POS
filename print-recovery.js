(function(root){'use strict';
function needsReview(value){return /previous print outcome uncertain|previous print outcome|job already exists with different content|print timed out|check.+before.+reprint|ไม่ทราบผล|PRINT_UNCERTAIN/i.test(String(value?.message||value||''));}
function explain(value){const message=String(value?.message||value||'');if(/job already exists with different content/i.test(message))return 'รายการหรือเครื่องพิมพ์เปลี่ยนจากงานเดิม กรุณาตรวจใบจริงก่อนพิมพ์ใหม่';if(needsReview(message))return 'ไม่ทราบผลพิมพ์ครั้งก่อน กรุณาตรวจใบจริงแล้วเลือกจัดการด้านล่าง';return message;}
function record(storage,{vendorId,branchId,orderId,action,actor}){const key='npx_print_recovery_v1:'+vendorId+':'+(branchId||'main');let list=[];try{list=JSON.parse(storage.getItem(key)||'[]');if(!Array.isArray(list))list=[];}catch{}list.push({order_id:String(orderId),action,actor:actor||'แคชเชียร์',at:new Date().toISOString()});storage.setItem(key,JSON.stringify(list.slice(-300)));}
function render(host,entries,handlers){
 const document=host?.ownerDocument;if(!document||typeof host.appendChild!=='function')return;
 if(!entries.length)return;
 const panel=document.createElement('div');panel.dataset.printRecovery='true';panel.style.cssText='display:grid;gap:10px;margin-top:12px;white-space:normal;color:#333';
 for(const entry of entries){const row=document.createElement('section');row.dataset.orderId=entry.id;row.style.cssText='border:1px solid #e0a55a;border-radius:8px;background:#fffaf0;padding:12px;overflow-wrap:anywhere';const title=document.createElement('strong');title.textContent=entry.label;row.append(title);const text=document.createElement('p');text.textContent=explain(entry.message);text.style.margin='8px 0';row.append(text);
  const add=(label,action,disabled=false)=>{const b=document.createElement('button');b.type='button';b.textContent=label;b.disabled=disabled||handlers.busy(entry.id);b.style.cssText='padding:10px;margin:4px 8px 4px 0;cursor:pointer';b.onclick=async()=>{if(handlers.busy(entry.id))return;b.disabled=true;try{await action(entry.id);}catch(error){handlers.error(error);}finally{if(b.isConnected)b.disabled=false;}};row.append(b);};
  if(needsReview(entry.message)){add('ใบนี้ออกแล้ว — ยืนยันรับใบ',handlers.confirmPrinted);add('ยังไม่ออก — พิมพ์ใบนี้ใหม่',handlers.reprint,!handlers.hasOrder(entry.id));}
  else add('ลองส่งใบนี้อีกครั้ง',handlers.retry,!handlers.hasOrder(entry.id));
  if(!handlers.hasOrder(entry.id)){const p=document.createElement('p');p.textContent='ออเดอร์นี้ไม่อยู่ในคิวปัจจุบันแล้ว ตรวจใบและประวัติโต๊ะก่อนยืนยัน';p.style.fontSize='14px';row.append(p);}
  panel.append(row);
 }
 const note=document.createElement('small');note.textContent='ยืนยันรับใบจะไม่สั่งพิมพ์ ส่วนพิมพ์ใหม่จะสร้างงานใหม่เฉพาะออเดอร์นั้น หากแยกหลายเครื่องให้ตรวจทุกเครื่องก่อน การจัดการบันทึกเฉพาะคอมนี้';panel.append(note);host.append(panel);
}
root.NPXPrintRecovery={needsReview,explain,record,render};if(typeof module!=='undefined')module.exports=root.NPXPrintRecovery;
})(typeof window!=='undefined'?window:globalThis);
