(function(root){'use strict';
const prefix='npx_report_share_v1:';
function messages(text){if(typeof text!=='string'||!text||text.length>20000)throw Error('ข้อความรายงานยาวเกินไป กรุณาคัดลอกเพื่อส่งเอง');const result=[];let part='';for(const ch of text){if(part.length+ch.length>4500){result.push({type:'text',text:part});part='';}part+=ch;}if(part)result.push({type:'text',text:part});if(result.length>5)throw Error('ข้อความเกิน 5 ส่วน');return result;}
function pack(text,storage,now=Date.now(),key=root.crypto.randomUUID()){messages(text);storage.setItem(prefix+key,JSON.stringify({text,expiresAt:now+600000}));return key;}
function unpack(key,storage,now=Date.now()){if(!/^[a-f0-9-]{36}$/i.test(String(key)))throw Error('รหัสรายงานไม่ถูกต้อง');let item;try{item=JSON.parse(storage.getItem(prefix+key)||'null');}catch(e){}if(!item||!Number.isFinite(item.expiresAt)||item.expiresAt<=now){storage.removeItem(prefix+key);throw Error('รายงานหมดอายุ กรุณากลับไปกดส่งจากหน้ารายงานอีกครั้ง');}messages(item.text);return item.text;}
async function share(text){const payload=messages(text);let ready=false;try{ready=Boolean(root.liff&&root.liff.isLoggedIn()&&root.liff.isApiAvailable('shareTargetPicker'));}catch(e){}
 if(ready){const result=await root.liff.shareTargetPicker(payload,{isMultiple:true});return{status:result?'sent':'cancelled'};}
 const storage=root.sessionStorage;const key=pack(text,storage);const url=new URL('dinein-share.html',root.location.href);url.search='';url.hash='';url.searchParams.set('report_key',key);
 // Same-origin trusted LIFF endpoint. Its tab receives a private sessionStorage copy.
 const win=root.open(url.toString(),'_blank');if(!win){storage.removeItem(prefix+key);throw Error('กรุณาอนุญาตเปิดหน้าต่างส่ง LINE หรือใช้ปุ่มคัดลอกรายงาน');}
 const timer=setTimeout(()=>storage.removeItem(prefix+key),60000);if(timer?.unref)timer.unref();return{status:'bridge'};
}
root.NPXReportShare={messages,pack,unpack,share,prefix};if(typeof module!=='undefined')module.exports=root.NPXReportShare;
})(typeof window!=='undefined'?window:globalThis);
