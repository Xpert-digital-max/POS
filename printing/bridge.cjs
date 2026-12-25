'use strict';
const http=require('node:http'),fs=require('node:fs'),path=require('node:path'),os=require('node:os'),crypto=require('node:crypto'),{spawn}=require('node:child_process');
const {timingSafeEqual}=crypto;
function privateIP(ip){const parts=String(ip).split('.');if(parts.length!==4||parts.some(p=>!/^\d{1,3}$/.test(p)||+p>255))return false;const a=parts.map(Number);return a[0]===10||(a[0]===192&&a[1]===168)||(a[0]===172&&a[1]>=16&&a[1]<=31);}
function validateJob(job){
 if(!job||typeof job.jobId!=='string'||job.jobId.length>240||!job.jobId)throw Error('Invalid job ID');
 const d=job.destination;
 if(!d||!['lan','usb'].includes(d.type))throw Error('Invalid destination');
 if(d.type==='lan'&&(!privateIP(d.ip)||!Number.isInteger(d.port)||d.port<1||d.port>65535))throw Error('Invalid printer IP/port');
 if(d.type==='usb'&&(typeof d.name!=='string'||!d.name.trim()||d.name.length>256))throw Error('Select a Windows printer');
 if(typeof job.image!=='string'||job.image.length>3000000||!/^[A-Za-z0-9+/]+={0,2}$/.test(job.image))throw Error('Invalid image');
 const png=Buffer.from(job.image,'base64');
 if(png.length<24||!png.subarray(0,8).equals(Buffer.from([137,80,78,71,13,10,26,10]))||png.toString('ascii',12,16)!=='IHDR')throw Error('PNG required');
 if(![512,576].includes(png.readUInt32BE(16))||png.readUInt32BE(20)<1||png.readUInt32BE(20)>12000)throw Error('Invalid receipt size');
 return {...job,png};
}
function powershell(script,args=[]){return new Promise((resolve,reject)=>{const child=spawn('powershell.exe',['-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',script,...args],{windowsHide:true,shell:false});let stdout='',stderr='';const timer=setTimeout(()=>{child.kill();reject(Error('Print timed out; check the printer before reprinting'));},100000);child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);child.on('error',e=>{clearTimeout(timer);reject(e)});child.on('close',code=>{clearTimeout(timer);if(code!==0)reject(Error(stderr.trim().slice(-600)||'Windows print failed'));else resolve(stdout.trim())});});}
function createBridge({dir,origins,printJob,listPrinters}){
 fs.mkdirSync(dir,{recursive:true});
 const configFile=path.join(dir,'pairing.json'),stateFile=path.join(dir,'jobs.json');
 let config;if(fs.existsSync(configFile))config=JSON.parse(fs.readFileSync(configFile,'utf8'));else{config={token:crypto.randomBytes(32).toString('hex')};fs.writeFileSync(configFile,JSON.stringify(config),{mode:0o600});}
 let jobs={};if(fs.existsSync(stateFile))jobs=JSON.parse(fs.readFileSync(stateFile,'utf8'));
 for(const v of Object.values(jobs))if(v.status==='printing')v.status='uncertain';
 function save(){const temp=stateFile+'.tmp';fs.writeFileSync(temp,JSON.stringify(jobs),{mode:0o600});fs.renameSync(temp,stateFile);}
 save();let serial=Promise.resolve();
 async function doBatch(batch){
   const result=[];
   for(const job of batch){
     const hash=crypto.createHash('sha256').update(JSON.stringify(job.destination)).update(job.png).digest('hex');
     const previous=jobs[job.jobId];
     if(previous){if(previous.hash!==hash)throw Error('Job already exists with different content; use explicit reprint');if(previous.status==='sent'){result.push({jobId:job.jobId,status:'already_sent'});continue;}throw Error('Previous print outcome uncertain. Check paper/printer before manual reprint');}
     jobs[job.jobId]={status:'printing',hash,createdAt:new Date().toISOString()};save();
     try{await printJob(job);jobs[job.jobId].status='sent';save();result.push({jobId:job.jobId,status:'sent'});}
     catch(e){jobs[job.jobId].status='uncertain';save();throw e;}
   }
   return result;
 }
 const server=http.createServer(async(req,res)=>{
   const origin=req.headers.origin;
   if(!origin||!origins.includes(origin)){res.writeHead(403);res.end();return;}
   res.setHeader('Access-Control-Allow-Origin',origin);res.setHeader('Vary','Origin');res.setHeader('Cache-Control','no-store');
   if(req.method==='OPTIONS'){res.setHeader('Access-Control-Allow-Methods','GET, POST, OPTIONS');res.setHeader('Access-Control-Allow-Headers','content-type,x-npx-token');res.setHeader('Access-Control-Allow-Private-Network','true');res.writeHead(204);res.end();return;}
   const given=Buffer.from(String(req.headers['x-npx-token']||'')),expected=Buffer.from(config.token);
   if(given.length!==expected.length||!timingSafeEqual(given,expected)){res.writeHead(401,{'Content-Type':'application/json'});res.end(JSON.stringify({error:'Pairing code incorrect'}));return;}
   function json(status,value){res.writeHead(status,{'Content-Type':'application/json; charset=utf-8'});res.end(JSON.stringify(value));}
   try{
     if(req.method==='GET'&&req.url==='/printers'){json(200,{printers:await listPrinters()});return;}
     if(req.method!=='POST'||req.url!=='/print'){json(404,{error:'Not found'});return;}
     if(!String(req.headers['content-type']).startsWith('application/json')){json(415,{error:'JSON required'});return;}
     const chunks=[];let size=0;
     for await(const chunk of req){size+=chunk.length;if(size>6500000){json(413,{error:'Receipt batch too large'});return;}chunks.push(chunk);}
     const body=JSON.parse(Buffer.concat(chunks).toString('utf8'));
     if(!Array.isArray(body.jobs)||!body.jobs.length||body.jobs.length>2)throw Error('One or two receipts required');
     const batch=body.jobs.map(validateJob); // Reject an invalid batch before printing anything.
     const task=serial.then(()=>doBatch(batch));serial=task.catch(()=>{});
     json(200,{status:'sent',jobs:await task});
   }catch(e){json(400,{error:e.message});}
 });
 return {server,token:config.token};
}
if(require.main===module){
 if(process.platform!=='win32'){console.error('NPX Print Bridge requires Windows.');process.exit(1);}
 const dir=path.join(process.env.LOCALAPPDATA||os.homedir(),'NPXPrintBridge');
 const bridge=createBridge({dir,origins:['https://xpert-digital-max.github.io'],
   listPrinters:async()=>JSON.parse(await powershell(path.join(__dirname,'print.ps1'),['-ListPrinters'])),
   printJob:async job=>{
     const tmp=fs.mkdtempSync(path.join(os.tmpdir(),'npx-print-'));
     try{const image=path.join(tmp,'receipt.png'),jobPath=path.join(tmp,'job.json');fs.writeFileSync(image,job.png);fs.writeFileSync(jobPath,JSON.stringify({imagePath:image,destination:job.destination}));await powershell(path.join(__dirname,'print.ps1'),['-JobPath',jobPath]);}
     finally{fs.rmSync(tmp,{recursive:true,force:true});}
   }
 });
 bridge.server.listen(17849,'127.0.0.1',()=>{
   console.log('NPX PRINT BRIDGE - keep this window open');
   console.log('Pairing code (copy to POS printer settings):\n'+bridge.token);
   console.log('Listening only on 127.0.0.1:17849');
 });
 bridge.server.on('error',e=>{console.error(e.code==='EADDRINUSE'?'NPX Print Bridge is already running.':e.message);process.exit(1)});
}
module.exports={createBridge,validateJob,privateIP};
