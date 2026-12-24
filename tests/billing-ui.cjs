const fs=require('fs'),vm=require('vm'),assert=require('assert');
function extract(file,name){const s=fs.readFileSync(file,'utf8');const start=s.search(new RegExp('(?:async )?function '+name+'\\('));assert(start>=0);let end=s.slice(start).search(/\n        (?:async )?function /);return s.slice(start,end<0?undefined:start+end).trim();}
async function run(){
 const writes=[];
 const ctx={VENDOR_ID:'vendor',supabaseClient:{from(table){return {update(data){const call={table,data,filters:[]};writes.push(call);const q={eq(...f){call.filters.push(f);return q},select(){return q},single:async()=>({data:{id:'order'},error:null})};return q}}}}};
 vm.createContext(ctx);vm.runInContext(extract('restaurant-orders.html','saveSimplifiedItems'),ctx);
 const order={id:'order',source:'dine_in',items:[{name:'A',price:50,qty:1}],_storedItems:[{name:'A',price:50,qty:1}]};
 await ctx.saveSimplifiedItems(order,[{...order.items[0],status:'rejected'}]);
 assert.equal(writes[0].data.order_status,'cancelled');assert.deepEqual(JSON.parse(writes[0].filters.find(f=>f[0]==='items')[1]),order._storedItems);
 await ctx.saveSimplifiedItems(order,[{...order.items[0],status:'done'},{name:'B',status:'rejected'}]);
 assert.equal(writes[1].data.order_status,'ready');
 const elements={orderStatusContainer:{innerHTML:''}};
 const ui={sessionData:{id:'session'},document:{getElementById(id){return elements[id]}},supabaseClient:{from(){const q={select(){return q},eq(){return q},order:async()=>({data:[{order_status:'preparing',created_at:new Date().toISOString(),items:[{name:'kept',price:50,qty:2},{name:'rejected',price:60,qty:1,status:'rejected'}]}],error:null})};return q;}}};
 vm.createContext(ui);vm.runInContext(extract('table-order.html','openOrderStatusModal'),ui);
 await ui.openOrderStatusModal(true);assert(elements.orderStatusContainer.innerHTML.includes('฿100</span>'));assert(elements.orderStatusContainer.innerHTML.includes('text-decoration: line-through'));
 console.log('PASS: all rejected cancels order; partial rejection preserves ready; stale-write guard uses raw items; customer total excludes rejected item and shows cancelled history');
}
run().catch(e=>{console.error(e);process.exit(1)});
