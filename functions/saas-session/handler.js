// LINE identity is verified with LINE before it reaches any private SaaS RPC.
export function createSaasSessionHandler({url,key,channelId='2011794866',fetcher=fetch,now=()=>Date.now()}){
 const origin='https://xpert-digital-max.github.io';
 return async req=>{
  const cors={'Access-Control-Allow-Origin':origin,'Access-Control-Allow-Headers':'content-type,apikey,authorization','Access-Control-Allow-Methods':'POST,OPTIONS','Vary':'Origin'};
  const json=(status,data)=>new Response(JSON.stringify(data),{status,headers:{...cors,'Content-Type':'application/json','Cache-Control':'no-store'}});
  if(req.headers.get('origin')&&req.headers.get('origin')!==origin)return json(403,{error:'ORIGIN_NOT_ALLOWED'});
  if(req.method==='OPTIONS')return new Response(null,{status:204,headers:cors});
  if(req.method!=='POST')return json(405,{error:'METHOD_NOT_ALLOWED'});
  if(!url||!key)return json(503,{error:'SERVER_NOT_CONFIGURED'});
  try{
   const raw=await req.text();if(raw.length>20000)return json(413,{error:'REQUEST_TOO_LARGE'});const b=JSON.parse(raw);
   const rpc=async(name,args)=>{const r=await fetcher(url+'/rest/v1/rpc/'+name,{method:'POST',headers:{apikey:key,Authorization:'Bearer '+key,'Content-Type':'application/json'},body:JSON.stringify(args),signal:AbortSignal.timeout(10000)});if(!r.ok)throw Error('session_failed');return r.json();};
   if(b.action==='login'){
    if(typeof b.id_token!=='string'||!b.id_token||b.id_token.length>16000)return json(400,{error:'MISSING_LINE_ID_TOKEN'});
    const r=await fetcher('https://api.line.me/oauth2/v2.1/verify',{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded'},body:new URLSearchParams({id_token:b.id_token,client_id:channelId}),redirect:'error',signal:AbortSignal.timeout(10000)});
    if(!r.ok)return json(401,{error:'INVALID_LINE_ID_TOKEN'});const claims=await r.json();
    if(claims.iss!=='https://access.line.me'||String(claims.aud)!==channelId||!/^U[0-9a-f]{32}$/i.test(claims.sub||'')||!Number.isFinite(claims.exp)||claims.exp*1000<=now())return json(401,{error:'INVALID_LINE_ID_TOKEN'});
    const data=await rpc('saas_open_line_session',{p_channel:channelId,p_uid:claims.sub,p_name:String(claims.name||'บัญชี LINE').slice(0,100)});
    return json(200,data);
   }
   if(!['resume','logout'].includes(b.action)||typeof b.session_token!=='string'||!/^line-session:[0-9a-f-]{36}$/i.test(b.session_token))return json(400,{error:'INVALID_REQUEST'});
   if(b.action==='logout'){await rpc('saas_revoke_line_session',{p_credential:b.session_token});return json(200,{state:'signed_out'});}
   try{return json(200,await rpc('saas_line_session_info',{p_credential:b.session_token}));}catch{return json(401,{error:'SESSION_EXPIRED'});}
  }catch(e){return json(e instanceof SyntaxError?400:503,{error:e instanceof SyntaxError?'INVALID_JSON':'LOGIN_UNAVAILABLE'});}
 };
}
