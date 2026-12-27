'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('fs');
const mod=import('data:text/javascript;base64,'+Buffer.from(fs.readFileSync(require('path').join(__dirname,'../functions/saas-session/handler.js'))).toString('base64'));
const request=b=>new Request('https://db.test',{method:'POST',headers:{Origin:'https://xpert-digital-max.github.io'},body:JSON.stringify(b)});
const uid='U'+'a'.repeat(32),channel='2011794866',claims={sub:uid,iss:'https://access.line.me',aud:channel,exp:2000,name:'Verified name'};
test('LINE verification rejects invalid tokens/issuer/audience/expiry before issuing any credential',async()=>{
 const{createSaasSessionHandler}=await mod;
 for(const invalid of [null,{...claims,iss:'evil'},{...claims,aud:'OTHER'},{...claims,exp:1},{...claims,sub:'fake'},{...claims,exp:'2000'}]){let rpc=0;const h=createSaasSessionHandler({url:'https://db.test',key:'SECRET',now:()=>1000000,fetcher:async url=>{if(String(url).startsWith('https://api.line.me/'))return Response.json(invalid||{},{status:invalid?200:401});rpc++;return Response.json({});}});assert.equal((await h(request({action:'login',id_token:'IDTOKEN',line_uid:uid,active:true}))).status,401);assert.equal(rpc,0);}
});
test('verified LINE identity alone reaches the service RPC; a new account remains pending',async()=>{
 const{createSaasSessionHandler}=await mod;let rpcArgs;const h=createSaasSessionHandler({url:'https://db.test',key:'SECRET',now:()=>1000000,fetcher:async(url,o)=>{if(String(url).startsWith('https://api.line.me/')){assert.equal(o.body.get('client_id'),channel);assert.equal(o.body.get('id_token'),'IDTOKEN');return Response.json(claims);}rpcArgs=JSON.parse(o.body);assert.equal(o.headers.Authorization,'Bearer SECRET');return Response.json({state:'pending',request_id:'REQUEST'});}});
 const r=await h(request({action:'login',id_token:'IDTOKEN',line_uid:'FORGED',name:'FORGED',active:true}));assert.equal(r.status,200);assert.equal((await r.json()).state,'pending');assert.deepEqual(rpcArgs,{p_channel:channel,p_uid:uid,p_name:'Verified name'});
});
test('resume checks server-side session validity and logout revokes the presented session only',async()=>{
 const{createSaasSessionHandler}=await mod;const calls=[];const h=createSaasSessionHandler({url:'https://db.test',key:'SECRET',fetcher:async(url,o)=>{calls.push({url,args:JSON.parse(o.body)});return Response.json({},{status:String(url).endsWith('saas_line_session_info')?400:200});}});const token='line-session:00000000-0000-4000-8000-000000000001';assert.equal((await h(request({action:'resume',session_token:token}))).status,401);assert.equal((await h(request({action:'logout',session_token:token}))).status,200);assert(calls.at(-1).url.endsWith('saas_revoke_line_session'));assert.deepEqual(calls.at(-1).args,{p_credential:token});assert.equal((await h(request({action:'resume',session_token:'fake'}))).status,400);
});
