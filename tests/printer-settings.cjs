'use strict';
const test=require('node:test'),assert=require('node:assert/strict');
const printing=require('../printer-client.js');
test('printer setup loads branches by merchant_id and renders pairing and USB fields',async()=>{
 const labels=[],queries=[];
 function el(tag){return {tag,children:[],style:{},classList:{add(){}},value:'',options:[],appendChild(child){this.children.push(child);if(this.tag==='select'){this.options.push(child);if(this.options.length===1)this.value=child.value;}return child;},insertBefore(child){this.children.push(child);},setAttribute(){},set textContent(v){if(this.tag==='label')labels.push(v);},set innerHTML(v){this.children=[];},get innerHTML(){return '';}};}
 const oldDoc=global.document,oldStore=global.localStorage;
 global.document={createElement:el};global.localStorage={getItem(){return null;}};
 try{
  printing.mountSettings(el('div'),()=>({vendorId:'VENDOR',branchId:'BRANCH',client:{from(table){return{select(){return{async eq(field,value){queries.push({table,field,value});if(table==='branches'){assert.equal(field,'merchant_id');return{data:[{id:'BRANCH',branch_name:'Main'}]};}assert.equal(field,'vendor_id');return{data:[]};}};}};}}}));
  await new Promise(r=>setImmediate(r));
  assert.deepEqual(queries,[{table:'branches',field:'merchant_id',value:'VENDOR'},{table:'categories',field:'vendor_id',value:'VENDOR'}]);
  assert(labels.includes('รหัสจับคู่ (จากหน้าต่าง START-PRINT-BRIDGE.cmd)'));
  assert(labels.includes('ชื่อเครื่อง POS80 USB ใน Windows'));
 }finally{global.document=oldDoc;global.localStorage=oldStore;}
});
