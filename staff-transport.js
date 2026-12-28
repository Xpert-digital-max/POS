(function(root){'use strict';
const resources=new Set(['menu_items','categories','restaurant_tables','table_orders','table_sessions','table_service_requests']);
const rpc=new Set(['staff_set_bill_discount','staff_close_bill_snapshot','staff_close_table_session','close_table_session','staff_cancel_empty_table_session','update_table_order_status','cancel_table_order']);
function create(getAuth,baseFetch=root.fetch.bind(root)){
 return async(input,init)=>{const req=new Request(input,init),u=new URL(req.url),prefix=new URL(CONFIG.supabaseUrl).origin;
 const resource=u.pathname.replace(/^\/rest\/v1\//,'');
 if(u.origin!==prefix||!u.pathname.startsWith('/rest/v1/')||req.method==='GET'||req.method==='HEAD'||!(resources.has(resource)||resource.startsWith('rpc/')&&rpc.has(resource.slice(4))))return baseFetch(input,init);
 const action=['menu_items','categories'].includes(resource)?'catalog_mutation':'cashier_mutation',query=Object.fromEntries(u.searchParams),headers=new Headers(req.headers);let body;try{body=JSON.parse(await req.text()||'null');}catch{return new Response(JSON.stringify({message:'ข้อมูลไม่ถูกต้อง',code:'P0001'}),{status:400});}
 const result=await baseFetch(CONFIG.supabaseUrl+'/functions/v1/staff-admin',{method:'POST',headers:{apikey:CONFIG.supabaseKey,'Content-Type':'application/json'},body:JSON.stringify({...getAuth(),action,data:{resource,method:req.method,query,body}}),signal:req.signal});
 let value=await result.json();const outHeaders={'Content-Type':'application/json'};if(!result.ok)return new Response(JSON.stringify({message:value.error||'ไม่มีสิทธิ์ทำรายการ',code:'P0001',details:null,hint:null}),{status:result.status,headers:outHeaders});
 const singular=(headers.get('accept')||'').includes('vnd.pgrst.object');if(singular&&Array.isArray(value)){if(value.length!==1)return new Response(JSON.stringify({message:'ข้อมูลเปลี่ยนแล้ว กรุณาโหลดใหม่',code:'PGRST116',details:null,hint:null}),{status:406,headers:outHeaders});value=value[0];}
 if(!resource.startsWith('rpc/')&&!(headers.get('prefer')||'').includes('return=representation'))return new Response(null,{status:204});
 return new Response(JSON.stringify(value),{status:200,headers:outHeaders});
 };
}
root.NPXStaffTransport={create};
})(typeof window!=='undefined'?window:globalThis);
