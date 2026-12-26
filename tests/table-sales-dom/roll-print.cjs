'use strict';
const {JSDOM}=require('jsdom'),fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict');
(async()=>{
 const app=new JSDOM('<div></div>',{runScripts:'outside-only'}),w=app.window;
 for(const f of ['table-sales-core.js','daily-accounting-core.js','table-sales.js'])w.eval(fs.readFileSync(path.join(__dirname,'../..',f),'utf8'));
 const UI=w.NPXTableSales;
 const receipt=new JSDOM('<!doctype html><html><head></head><body><section>เริ่มรายงาน</section><p id="last">รายการสุดท้าย 500</p></body></html>');
 const doc=receipt.window.document;
 Object.defineProperty(doc.body,'scrollHeight',{get:()=>40000});Object.defineProperty(doc.body,'offsetHeight',{get:()=>39995});doc.body.getBoundingClientRect=()=>({height:39990});
 const result=UI.configureRollPage(doc);assert.equal(result.contentHeightPx,40000);assert.equal(result.heightMm,Math.ceil(40000*25.4/96)+8);assert(result.heightMm>10000);assert.match(doc.getElementById('npx-roll-page').textContent,new RegExp('size:80mm '+result.heightMm+'mm'));assert.match(doc.getElementById('npx-roll-page').textContent,/max-height:none!important/);assert(doc.body.textContent.includes('รายการสุดท้าย 500'));assert.equal(doc.body.lastElementChild.id,'npx-report-end');UI.configureRollPage(doc);assert.equal(doc.querySelectorAll('#npx-report-end').length,1);assert.equal(doc.querySelectorAll('#npx-roll-page').length,1);
 let ready,printed=0,focused=0,closed=0,written='';const fontReady=new Promise(r=>ready=r);const fakeDoc={write:html=>written=html,close:()=>closed++,fonts:{ready:fontReady},body:null};const win={document:fakeDoc,focus:()=>focused++,print:()=>printed++};
 const pending=UI.printReportWindow(win,'<html><body>long report</body></html>','pos80');assert.equal(printed,0);assert.equal(closed,1);ready();await pending;assert.equal(printed,1);assert.equal(focused,1);assert(written.includes('long report'));
 const a4=new JSDOM('<body>A4</body>');let a4Printed=0;const a4Win={document:a4.window.document,focus(){},print(){a4Printed++;}};await UI.printReportWindow(a4Win,'<!doctype html><html><head><style>@page{size:A4 landscape}</style></head><body>A4</body></html>','a4');assert.equal(a4Printed,1);assert(!a4Win.document.getElementById('npx-roll-page'));assert(!a4Win.document.getElementById('npx-report-end'));assert.match(a4Win.document.head.textContent,/A4 landscape/);
 receipt.window.close();a4.window.close();app.window.close();console.log('PASS long roll printing: full content height without clamping, one end marker, fonts settle before one print call, A4 pagination retained.');
})().catch(e=>{console.error(e);process.exit(1)});
