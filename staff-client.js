(function(root){'use strict';
const key='npx_staff_line_session',stateKey='npx_staff_line_state';
const read=()=>{try{return JSON.parse(sessionStorage.getItem(key)||'null');}catch{return null;}};
function credentials(){const s=read();if(s?.staff_token)return{staff_token:s.staff_token};try{const p=JSON.parse(localStorage.getItem('staff_session')||'{}');return{branch_id:p.bid,cashier_pin:p.pin};}catch{return{};}}
async function call(action,data={},auth=credentials()){
 const r=await fetch(CONFIG.supabaseUrl+'/functions/v1/staff-admin',{method:'POST',headers:{apikey:CONFIG.supabaseKey,'Content-Type':'application/json'},body:JSON.stringify({...auth,action,data}),signal:AbortSignal.timeout(action==='submit_slip'?125000:20000)});const v=await r.json();if(!r.ok)throw Error(v.error||'ทำรายการไม่สำเร็จ');return ['cashier_mutation','catalog_mutation'].includes(action)?v:v.data;
}
async function context(){const c=await call('context');const s=read();if(s){s.context=c;sessionStorage.setItem(key,JSON.stringify(s));}return c;}
function destination(c){const u=new URL(c.role==='cashier'?'restaurant-orders.html':'staff-mobile.html',location.href);u.searchParams.set('vid',c.vendor_id);u.searchParams.set('bid',c.branch_id);return u.href;}
function start(vendor){if(!vendor)throw Error('ไม่พบร้านค้า');const state=crypto.randomUUID();sessionStorage.setItem(stateKey,JSON.stringify({state,vendor}));const u=new URL('dashboard.html',location.href);u.searchParams.set('staff_login','1');u.searchParams.set('staff_state',state);u.searchParams.set('staff_vendor',vendor);location.assign(u.href);}
async function lineLogin(){
 document.body.replaceChildren();const box=document.createElement('main');box.style.cssText='max-width:520px;margin:48px auto;padding:24px;font:18px Tahoma;line-height:1.6';document.body.append(box);const title=document.createElement('h2');title.textContent='เข้าสู่ระบบพนักงานด้วย LINE';box.append(title);const msg=document.createElement('p');msg.textContent='กำลังตรวจบัญชี LINE…';box.append(msg);
 try{const p=new URLSearchParams(location.search),saved=JSON.parse(sessionStorage.getItem(stateKey)||'null');if(!saved||saved.state!==p.get('staff_state')||saved.vendor!==p.get('staff_vendor'))throw Error('กรุณาเริ่มจากลิงก์พนักงานที่เจ้าของร้านส่งให้');await liff.init({liffId:CONFIG.liffIdDashboard});if(!liff.isLoggedIn()){liff.login({redirectUri:location.href});return;}const id_token=liff.getIDToken();if(!id_token)throw Error('กรุณาเข้า LINE ใหม่');
 const r=await fetch(CONFIG.supabaseUrl+'/functions/v1/staff-admin',{method:'POST',headers:{apikey:CONFIG.supabaseKey,'Content-Type':'application/json'},body:JSON.stringify({action:'line_login',vendor_id:saved.vendor,id_token})});const v=await r.json();if(!r.ok)throw Error(v.error);const result=v.data;
 if(result.state==='authenticated'){sessionStorage.setItem(key,JSON.stringify(result));sessionStorage.removeItem(stateKey);location.replace(destination(result.context));return;}
 msg.textContent='ส่งคำขอแล้ว ให้เจ้าของร้านอนุมัติใน ตั้งค่า → พนักงาน LINE';const name=document.createElement('p');name.textContent='บัญชี LINE: '+result.line_name;box.append(name);const code=document.createElement('input');code.readOnly=true;code.value=result.line_uid;code.style.width='100%';box.append(code);const b=document.createElement('button');b.textContent='คัดลอก LINE User ID';b.onclick=()=>navigator.clipboard.writeText(code.value);box.append(b);const retry=document.createElement('button');retry.textContent='เจ้าของร้านอนุมัติแล้ว ลองเข้าอีกครั้ง';retry.onclick=()=>location.reload();box.append(retry);
 }catch(e){msg.textContent=e.message;}
}
async function logout(){try{if(read())await call('logout');}finally{const vid=read()?.context?.vendor_id;sessionStorage.removeItem(key);localStorage.removeItem('staff_session');location.assign('staff-login.html?vid='+encodeURIComponent(vid||''));}}
function remember(result){if(result?.state!=='authenticated'||!result.staff_token||!result.context?.vendor_id)throw Error('ไม่พบสิทธิ์พนักงาน');sessionStorage.setItem(key,JSON.stringify(result));}
root.NPXStaff={read,credentials,call,context,start,lineLogin,logout,destination,remember};
})(typeof window!=='undefined'?window:globalThis);
