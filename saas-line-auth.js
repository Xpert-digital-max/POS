(function(root){'use strict';
const storageKey='npx_saas_line_session',stateKey='npx_saas_line_state';
const valid=v=>/^line-session:[0-9a-f-]{36}$/i.test(v||'');
async function request(action,data={}){
 const r=await fetch(CONFIG.supabaseUrl+'/functions/v1/saas-session',{method:'POST',headers:{apikey:CONFIG.supabaseKey,'Content-Type':'application/json'},body:JSON.stringify({action,...data}),signal:AbortSignal.timeout(15000)});
 const result=await r.json();if(!r.ok)throw Error(result.error==='SESSION_EXPIRED'?'สิทธิ์หมดอายุ กรุณาเข้า LINE ใหม่':'เข้าสู่ระบบไม่สำเร็จ กรุณาลองใหม่');return result;
}
function start(){const state=crypto.randomUUID();sessionStorage.setItem(stateKey,state);const url=new URL('dashboard.html',location.href);url.searchParams.set('saas_login','1');url.searchParams.set('saas_state',state);location.assign(url.href);}
async function lineLogin(){
 const params=new URLSearchParams(location.search),state=params.get('saas_state');
 document.body.replaceChildren();const box=document.createElement('main');box.style.cssText='max-width:520px;margin:50px auto;padding:24px;font:18px Tahoma,sans-serif;line-height:1.6';document.body.appendChild(box);
 const title=document.createElement('h2');title.textContent='เข้าสู่ NPX SaaS ด้วย LINE';box.appendChild(title);const msg=document.createElement('p');msg.setAttribute('role','status');msg.textContent='กำลังตรวจบัญชี LINE…';box.appendChild(msg);
 try{
  if(!state||state!==sessionStorage.getItem(stateKey))throw Error('กรุณาเริ่มเข้าสู่ระบบจากหน้า SaaS');
  await liff.init({liffId:CONFIG.liffIdDashboard});if(!liff.isLoggedIn()){liff.login({redirectUri:location.href});return;}
  const id_token=liff.getIDToken();if(!id_token)throw Error('ไม่พบสิทธิ์ openid กรุณาเข้า LINE ใหม่');
  const result=await request('login',{id_token});
  if(result.state==='authenticated'&&valid(result.session_token)){
   const target=new URL('admin.html',location.href);target.hash=new URLSearchParams({saas_session:result.session_token,state}).toString();location.replace(target.href);return;
  }
  if(result.state!=='pending'||!result.request_id)throw Error('ไม่สามารถตรวจสิทธิ์ได้');
  msg.textContent='บัญชี LINE นี้ยังไม่มีสิทธิ์ผู้ดูแล SaaS';const name=document.createElement('p');name.textContent='ชื่อบัญชีที่ LINE ยืนยัน: '+result.display_name;box.appendChild(name);
  const help=document.createElement('p');help.textContent='ส่งรหัสคำขอด้านล่างให้ผู้ดูแลตรวจสอบและอนุมัติ ก่อนเข้าจัดการร้านค้า';box.appendChild(help);const code=document.createElement('textarea');code.readOnly=true;code.value=result.request_id;code.style.cssText='width:100%;font:16px monospace';box.appendChild(code);
  const copy=document.createElement('button');copy.textContent='คัดลอกรหัสคำขอ';copy.onclick=async()=>{try{await navigator.clipboard.writeText(result.request_id);copy.textContent='คัดลอกแล้ว';}catch{code.focus();code.select();}};box.appendChild(copy);
 }catch(e){msg.textContent=e.message;}
 const back=document.createElement('a');back.href='admin.html';back.textContent='กลับหน้าผู้ดูแล SaaS';back.style.display='block';box.appendChild(back);
}
async function mountAdmin(onAuthenticated){
 const status=document.getElementById('saasLineStatus');const say=s=>{if(status)status.textContent=s;};
 let token=sessionStorage.getItem(storageKey);const fragment=new URLSearchParams(location.hash.slice(1)),incoming=fragment.get('saas_session');
 if(incoming){history.replaceState(null,'',location.pathname+location.search);const state=fragment.get('state'),expected=sessionStorage.getItem(stateKey);sessionStorage.removeItem(stateKey);if(!state||state!==expected||!valid(incoming)){say('การเข้าสู่ระบบไม่ตรงคำขอ กรุณากดเข้า LINE อีกครั้ง');return;}token=incoming;}
 if(!valid(token))return;
 try{const result=await request('resume',{session_token:token});if(result.state!=='authenticated'||Date.parse(result.expires_at)<=Date.now())throw Error('สิทธิ์หมดอายุ');sessionStorage.setItem(storageKey,token);const text=document.getElementById('saasIdentity');if(text)text.textContent='LINE: '+result.display_name;onAuthenticated(token);setTimeout(()=>{sessionStorage.removeItem(storageKey);location.reload();},Math.min(7200000,Date.parse(result.expires_at)-Date.now()));}
 catch(e){sessionStorage.removeItem(storageKey);say(e.message);}
}
async function signOut(){const token=sessionStorage.getItem(storageKey);try{if(valid(token))await request('logout',{session_token:token});}finally{sessionStorage.removeItem(storageKey);sessionStorage.removeItem(stateKey);location.replace(new URL('admin.html',location.href).href);}}
root.NPXSaasLineAuth={start,lineLogin,mountAdmin,signOut};
})(typeof window!=='undefined'?window:globalThis);
